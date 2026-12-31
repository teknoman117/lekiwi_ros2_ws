# syntax=docker/dockerfile:1
#
# LeKiwi images, for amd64 and arm64 (ros:jazzy-ros-base is published for both). Built with docker
# or podman, on the machine that runs them or, for the robot, on a workstation with emulation
# (deploy-robot.sh). Build context: the workspace root (lekiwi_ros2_ws), with the submodules
# checked out. Targets:
#
#   robot        everything that runs on the robot: the servo driver and controllers, MoveIt,
#                the teleop nodes, the sensor drivers (with Arducam's ToF SDK), and the Fast DDS
#                discovery server. No GUI.
#   workstation  RViz (MoveIt panel, arm marker), the joystick driver, and the IMU driver and
#                its validation (pico_lsm6ds3_ros2, the imu profile).
#
# The compose files in this directory build and run them.
#
# RUN uses /bin/sh (hence "." for source): podman's default image format has no SHELL.

ARG ROS_DISTRO=jazzy

# --- common base: a user matching the host, the entrypoint --------------------------------------
# The full name: podman has no default registry
FROM docker.io/library/ros:${ROS_DISTRO}-ros-base AS base
ARG HOST_UID=1000
ARG HOST_GID=1000
ENV DEBIAN_FRONTEND=noninteractive \
    WORKSPACE=/opt/lekiwi_ws

# The image's 'ubuntu' user (uid 1000) is replaced by 'lekiwi' with the host's uid and gid, so
# files and sockets shared with the host (X11, devices) have matching owners.
RUN if id -u ubuntu >/dev/null 2>&1; then userdel -r ubuntu; fi \
    && if ! getent group "${HOST_GID}" >/dev/null; then groupadd -g "${HOST_GID}" lekiwi; fi \
    && useradd -m -s /bin/bash -u "${HOST_UID}" -g "${HOST_GID}" -G dialout,video lekiwi

RUN apt-get update && rosdep update --rosdistro "${ROS_DISTRO}" && rm -rf /var/lib/apt/lists/*

COPY docker/install-dependencies.sh /usr/local/bin/install-dependencies
COPY docker/entrypoint.sh /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
CMD ["bash"]

# --- package manifests only, so dependency layers survive source changes -----------------------
FROM base AS manifests
# third_party: repositories whose ROS packages are symlinked into src/ (see third_party/README.md)
COPY third_party /tmp/third_party
COPY src /tmp/src
RUN mkdir -p /tmp/manifests \
    && cd /tmp/src \
    && find -L . -name package.xml -not -path '*/test/*' -exec cp --parents {} /tmp/manifests \;

# --- robot ---------------------------------------------------------------------------------------
FROM base AS robot-deps
# The manifests stay out of src/: there, src/ gets symlinks that must not meet directories.
COPY --from=manifests /tmp/manifests /tmp/manifests
# All packages, without the GUI-only dependencies and without test dependencies. No '-r': a
# dependency that cannot be resolved fails the build. (ament_python: Arducam's package.xml lists
# the build type as a build tool; it is not a rosdep key. rviz_default_plugins, rviz_imu_plugin:
# pico_lsm6ds3_ros2's validation.launch.py, which runs on the workstation.)
RUN install-dependencies "rviz2 rviz_default_plugins rviz_imu_plugin moveit_ros_visualization joint_state_publisher_gui ament_python" \
    && rm -rf /var/lib/apt/lists/* /tmp/manifests
# Arducam's ToF SDK, which rosdep does not know. Without it arducam_tof_ros2 is built without its
# node. Both packages: the SDK needs the second one to load, but does not declare it.
RUN curl -fsSL --compressed https://arducam.github.io/arducam_ppa/KEY.gpg \
        -o /usr/share/keyrings/arducam-keyring.asc \
    && echo "deb [signed-by=/usr/share/keyrings/arducam-keyring.asc] https://arducam.github.io/arducam_ppa linux main" \
        > /etc/apt/sources.list.d/arducam.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends arducam-tof-sdk-dev arducam-config-parser-dev \
    && rm -rf /var/lib/apt/lists/*

FROM robot-deps AS robot-build
RUN apt-get update && apt-get install -y --no-install-recommends ccache \
    && rm -rf /var/lib/apt/lists/*
COPY third_party ${WORKSPACE}/third_party
# colcon.meta: per-package build settings (e.g. a compile fix for ldlidar_stl_ros2)
COPY colcon.meta ${WORKSPACE}/colcon.meta
COPY src ${WORKSPACE}/src
# One package at a time, with a job for each 2 GB of free memory: a Pi would run out of it. ccache is
# kept between builds: compiling with emulation is slow.
RUN --mount=type=cache,target=/root/.cache/ccache \
    export CMAKE_C_COMPILER_LAUNCHER=ccache CMAKE_CXX_COMPILER_LAUNCHER=ccache \
    && jobs=$(awk -v n="$(nproc)" '/^MemAvailable/ {j = int($2 / 2e6); print (j < 1 ? 1 : j > n ? n : j)}' /proc/meminfo) \
    && echo "$jobs jobs" && export MAKEFLAGS=-j$jobs \
    && cd ${WORKSPACE} \
    && . /opt/ros/${ROS_DISTRO}/setup.sh \
    && colcon build --executor sequential --cmake-args -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF

# Only the result, in one layer: an update of the workspace is a small download for the robot
FROM robot-deps AS robot
COPY --from=robot-build ${WORKSPACE}/install ${WORKSPACE}/install
USER lekiwi
WORKDIR /home/lekiwi

# --- workstation ---------------------------------------------------------------------------------
FROM base AS workstation-deps
COPY --from=manifests /tmp/manifests /tmp/manifests
# What RViz needs: the robot models, the meshes, the MoveIt configs (RViz's MotionPlanning panel
# loads the SRDF and the IK plugin) and the launch files, for every package in the workspace
# (so a package like manipulator, my own robot, is included). Not the servo driver (and colcon ignores it and the
# teleop nodes, which run on the robot).
RUN install-dependencies "waveshare_servos ament_python" \
    && rm -rf /var/lib/apt/lists/* /tmp/manifests

FROM workstation-deps AS workstation
COPY third_party ${WORKSPACE}/third_party
# colcon.meta: per-package build settings (e.g. a compile fix for ldlidar_stl_ros2)
COPY colcon.meta ${WORKSPACE}/colcon.meta
COPY src ${WORKSPACE}/src
RUN cd ${WORKSPACE} \
    && . /opt/ros/${ROS_DISTRO}/setup.sh \
    && colcon build --cmake-args -DBUILD_TESTING=OFF \
        --packages-ignore waveshare_servos lekiwi_teleop \
    && rm -rf build log
USER lekiwi
WORKDIR /home/lekiwi
