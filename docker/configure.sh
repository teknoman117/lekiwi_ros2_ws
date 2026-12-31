#!/bin/bash
# Write docker/.env for this machine: the user and group ids the containers need, the devices,
# and (workstation) the robot's address. Values already in docker/.env are kept, except the ones
# detected from this machine. Rerun after plugging in different hardware, or after logging in
# again (the X authority file can move).
#
#   docker/configure.sh --role robot
#   docker/configure.sh --role workstation --robot-ip 10.10.0.212
#
# Every setting of .env.example is an option, and is kept for the next time:
#   docker/configure.sh --role robot --marker-mode planar --limp true
set -euo pipefail

usage() {
    echo "usage: $0 --role robot|workstation [--<setting> <value>]..." >&2
    echo "settings: those of $(dirname "$0")/.env.example, e.g. --robot-ip for ROBOT_IP" >&2
    exit 2
}
role=
options=()
while (($#)); do
    [[ $1 == --* ]] || usage
    (($# > 1)) || { echo "error: $1 needs a value" >&2; usage; }
    if [[ $1 == --role ]]; then role=$2; else options+=("$1" "$2"); fi
    shift 2
done
[[ $role == robot || $role == workstation ]] || usage
cd "$(dirname "$0")"
env_file=.env

declare -A value given
order=()
set_value() {   # set_value NAME VALUE: always, but for the settings given as options
    [[ ! -v given[$1] ]] || return 0
    [[ -v value[$1] ]] || order+=("$1")
    value[$1]=$2
}
set_default() { # set_default NAME VALUE: unless already set in .env
    if [[ ! -v value[$1] || -z ${value[$1]} ]]; then
        set_value "$1" "$2"
    fi
}
gid_of() { # the group of the first existing path, else the named group's id, else empty
    local path
    for path in "${@:2}"; do
        [[ -e $path ]] && { stat -L -c %g "$path"; return; }
    done
    getent group "$1" | cut -d: -f3 || true
}

# keep what is already in .env
if [[ -f $env_file ]]; then
    while IFS='=' read -r key val; do
        [[ $key =~ ^[A-Z_][A-Z0-9_]*$ ]] && set_value "$key" "${val%%#*}"
    done < "$env_file"
    for key in "${!value[@]}"; do value[$key]=$(echo "${value[$key]}" | xargs); done
fi

# the options: --robot-ip sets ROBOT_IP
for ((i = 0; i < ${#options[@]}; i += 2)); do
    key=${options[i]#--}; key=${key//-/_}; key=${key^^}
    if ! grep -q "^$key=" .env.example; then
        echo "error: ${options[i]}: not a setting of $PWD/.env.example" >&2
        exit 2
    fi
    set_value "$key" "${options[i + 1]}"
    given[$key]=1
done

# docker: the images are built for this user's ids. Rootless podman: root in the container is this
# user, whatever the ids in the image, so an image built elsewhere fits (deploy-robot.sh).
if [[ $role == robot ]] && ! command -v docker >/dev/null && command -v podman >/dev/null; then
    set_value HOST_UID 1000
    set_value HOST_GID 1000
    set_value CONTAINER_USER root
    firmware=unmask=/sys/firmware
else
    set_value HOST_UID "$(id -u)"
    set_value HOST_GID "$(id -g)"
    set_value CONTAINER_USER lekiwi
    firmware=systempaths=unconfined
fi
set_default ROS_DOMAIN_ID 0
set_default DISCOVERY_PORT 11811
input_gid=$(gid_of input /dev/input/js0 /dev/input/js1)
set_value INPUT_GID "${input_gid:-$(id -g)}"
set_default JOY_DEVICE 0
set_default JOY_DEADZONE 0.166

if [[ $role == robot ]]; then
    serial=${value[SERIAL_DEVICE]:-}
    if [[ -z $serial ]]; then
        serial=$(ls /dev/serial/by-id/* 2>/dev/null | head -n 1 || true)
        serial=${serial:-/dev/ttyACM0}
    fi
    set_value SERIAL_DEVICE "$serial"
    serial_gid=$(gid_of dialout "$serial")
    set_value SERIAL_GID "${serial_gid:-20}"
    set_default ROBOT_IMAGE lekiwi:robot
    set_default USE_MOCK_HARDWARE false
    set_default LIMP false
    set_default MARKER_MODE free
    set_default MARKER_SPEED 0.08
    set_default ROBOT_JOY false
    # Arducam's SDK reads the Pi's model there; no other machine has it
    [[ -e /sys/firmware/devicetree/base/model ]] || firmware=label=disable
    set_value FIRMWARE_OPT "$firmware"
    video_gid=$(gid_of video /dev/video0)
    set_value VIDEO_GID "${video_gid:-44}"
    set_default NAV_MAP /maps/apartment
    set_default MAPS_DIR ../maps
    mkdir -p "${value[MAPS_DIR]}"   # owned by this user, which the container runs as
    [[ -e $serial ]] || echo "warning: $serial does not exist (give --serial-device)" >&2
    # the LD19 lidar: the driver's udev rule creates /dev/ldlidar
    if [[ -e /dev/ldlidar ]]; then
        set_value LIDAR_GID "$(stat -L -c %g /dev/ldlidar)"
    else
        set_default LIDAR_GID "${value[SERIAL_GID]}"
        echo "note: /dev/ldlidar does not exist (lidar unplugged, or the udev rule missing)" >&2
    fi
else
    set_default ROBOT_IP ""
    set_default COMPOSE_PROFILES workstation   # compose.workstation.yaml's default mode
    set_default WORKSTATION_RVIZ true
    set_default WORKSTATION_JOY true
    video_gid=$(gid_of video /dev/dri/card0 /dev/dri/card1)
    render_gid=$(gid_of render /dev/dri/renderD128)
    set_value VIDEO_GID "${video_gid:-$(id -g)}"
    set_value RENDER_GID "${render_gid:-$(id -g)}"
    xauth=${XAUTHORITY:-$HOME/.Xauthority}
    [[ -f $xauth ]] && set_value XAUTHORITY_FILE "$xauth" || set_value XAUTHORITY_FILE ""
    [[ -n ${value[ROBOT_IP]} ]] || echo "note: ROBOT_IP is not set; give --robot-ip, or set it in $PWD/$env_file" >&2
fi

# the Pico + LSM6DS3 IMU (the imu profiles; the robot's or the workstation's, wherever it is
# plugged in): the first one plugged in, unless set
imu=${value[IMU_DEVICE]:-}
if [[ -z $imu ]]; then
    imu=$(ls /dev/input/by-id/*LSM6DS3*-event-* 2>/dev/null | head -n 1 || true)
fi
set_value IMU_DEVICE "$imu"
[[ -n $imu ]] || echo "note: no LSM6DS3 IMU found (IMU_DEVICE empty: the imu profiles find it when plugged in)" >&2

# Compose rejects repeated ids in group_add: replace a repeat with an unused id
unique_groups() {
    local seen=() spare=(65534 65533 65532) key gid
    for key in "$@"; do
        gid=${value[$key]}
        if [[ " ${seen[*]} " == *" $gid "* ]]; then
            gid=${spare[0]}; spare=("${spare[@]:1}")
            set_value "$key" "$gid"
        fi
        seen+=("$gid")
    done
}
if [[ $role == robot ]]; then
    unique_groups SERIAL_GID INPUT_GID LIDAR_GID VIDEO_GID
else
    unique_groups VIDEO_GID RENDER_GID INPUT_GID
fi

{
    echo "# written by configure.sh ($role) on $(hostname); see .env.example"
    for key in "${order[@]}"; do echo "$key=${value[$key]}"; done
} > "$env_file"
echo "wrote $PWD/$env_file:"
grep -v '^#' "$env_file"
