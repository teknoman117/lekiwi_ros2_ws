#!/bin/sh
# In the image build: install what the packages in /tmp/manifests need, without test dependencies.
#   install-dependencies "<rosdep keys to skip>"
# rosdep runs apt-get for each dependency, which takes half an hour with emulation. So ask it for
# their names, install them at once, and let rosdep install what is left. That second call also
# fails the build for a dependency that cannot be resolved (hence no "-r").
set -e
deps() {
    rosdep install -y --from-paths /tmp/manifests --ignore-src --rosdistro "$ROS_DISTRO" \
        --dependency-types build --dependency-types buildtool --dependency-types build_export \
        --dependency-types buildtool_export --dependency-types exec "$@"
}
apt-get update
packages=$(deps --skip-keys "$1" --simulate | awk '/apt-get install/ {print $NF}')
[ -z "$packages" ] || apt-get install -y $packages
deps --skip-keys "$1"
