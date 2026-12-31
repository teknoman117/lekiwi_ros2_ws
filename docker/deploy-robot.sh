#!/bin/bash
# Build the robot's image (arm64) on this computer and install it on the robot, over ssh.
# Starts and stops nothing on the robot: the last lines say how.
#
#   docker/deploy-robot.sh user@robot               # build, send, install
#   docker/deploy-robot.sh --build                  # only build
#   docker/deploy-robot.sh --image TAG user@robot   # install an image built before (a rollback)
#
#   --engine docker|podman   what builds here (default: podman if installed)
#   --dir DIR                where the compose files and docker/.env go on the robot (default
#                            lekiwi, in the home)
#   --port PORT              of the registry (below), if 5000 is taken
#
# The robot needs podman, or docker and a user with the ids 1000:1000.
#
# The image goes through a registry that runs on this computer, on 127.0.0.1 only and only while it
# is needed, and that the robot reaches through the ssh connection. So the robot downloads only the
# layers that it does not have: after the first time, the workspace's.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { sed -n '2,/^set -e/{/^#/s/^# \{0,1\}//p}' "$0" >&2; exit 2; }
build=1 send=1 tag= robot= engine= dir=lekiwi port=5000
while (($#)); do
    case $1 in
        --build) send=0 ;;
        --image) build=0; tag=${2:?--image needs a tag}; shift ;;
        --engine) engine=${2:?--engine needs docker or podman}; shift ;;
        --dir) dir=${2:?--dir needs a directory}; shift ;;
        --port) port=${2:?--port needs a number}; shift ;;
        -*) usage ;;
        *) [[ -z $robot ]] || usage; robot=$1 ;;
    esac
    shift
done
[[ $send == 0 || -n $robot ]] || usage
[[ $build == 1 || $send == 1 ]] || usage
[[ -n $engine ]] || engine=$(command -v podman >/dev/null && echo podman || echo docker)
[[ $engine == docker || $engine == podman ]] || { echo "--engine $engine: use docker or podman" >&2; exit 2; }
repo=localhost:$port/lekiwi-robot
tls=(); [[ $engine == podman ]] && tls=(--tls-verify=false)

# The program that runs arm64 programs here, for the build. It must be registered with the flag F:
# the containers do not have it.
run=()
if [[ $build == 1 && $(uname -m) != aarch64 ]]; then
    entry=/proc/sys/fs/binfmt_misc/qemu-aarch64
    if ! grep -qs '^flags:.*F' "$entry"; then
        qemu=$(command -v qemu-aarch64-static || command -v qemu-aarch64 || true)
        if [[ $engine == podman && -n $qemu && $(id -u) != 0 ]] \
                && podman unshare mount -t binfmt_misc none /proc/sys/fs/binfmt_misc 2>/dev/null; then
            # Rootless podman can register it for this user's containers only, without root (Linux
            # 6.7). It lasts as long as podman's namespace: until a reboot, or podman system migrate.
            run=(podman unshare bash -c '
                cd "$1"; shift
                mount -t binfmt_misc none /proc/sys/fs/binfmt_misc
                magic="\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00"
                mask="\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff"
                [[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]] \
                    || printf "%s" ":qemu-aarch64:M::$magic:$mask:$0:OCF" \
                        > /proc/sys/fs/binfmt_misc/register || exit 1
                exec "$@"' "$qemu" "$PWD")
        else
            echo "error: this computer does not run arm64 containers: no $entry with the flag F." >&2
            echo "Install qemu's user emulation (statically linked) and register it with that flag:" >&2
            echo "  Debian, Ubuntu: apt install qemu-user-static binfmt-support" >&2
            echo "  Gentoo: QEMU_BINFMT_FLAGS=OCF in /etc/conf.d/qemu-binfmt, rc-service qemu-binfmt start" >&2
            exit 1
        fi
    fi
fi

if [[ $build == 1 ]]; then
    # The commit, and the time if anything in the image is not committed (also in the submodules)
    tag=$(git rev-parse --short=10 HEAD)
    if [[ -n $(git status --porcelain -- src third_party docker colcon.meta) ]]; then
        tag+=-dirty-$(date +%Y%m%d-%H%M%S)
    fi
    echo "== building $repo:$tag with $engine"
    "${run[@]}" "$engine" build --platform linux/arm64 -f docker/Dockerfile --target robot \
        --label org.opencontainers.image.revision="$tag" -t "$repo:$tag" .
    echo "== checking it"
    "${run[@]}" "$engine" run --rm --platform linux/arm64 "$repo:$tag" bash -c '
        [[ $(uname -m) == aarch64 ]] || { echo "not an arm64 image" >&2; exit 1; }
        for p in manipulator waveshare_servos lekiwi_teleop ldlidar_stl_ros2; do
            ros2 pkg prefix $p > /dev/null || { echo "$p is missing" >&2; exit 1; }
        done
        for c in arducam_tof_ros2::TofNode pico_lsm6ds3_ros2::ImuDriver; do
            ros2 component types | grep -q "$c" || { echo "$c is missing" >&2; exit 1; }
        done'
fi
[[ $send == 1 ]] || { echo "built $repo:$tag"; exit 0; }
"$engine" image inspect "$repo:$tag" >/dev/null 2>&1 || { echo "error: no image $repo:$tag here" >&2; exit 1; }

echo "== sending it to $robot"
registry=lekiwi-registry-$$
trap '"$engine" rm -f "$registry" >/dev/null 2>&1 || true' EXIT
"$engine" run -d --rm --name "$registry" -p "127.0.0.1:$port:5000" \
    -v lekiwi-registry:/var/lib/registry docker.io/library/registry:3 >/dev/null
for _ in {1..50}; do curl -fs "http://127.0.0.1:$port/v2/" >/dev/null && break; sleep 0.2; done
"$engine" push "${tls[@]}" "$repo:$tag"
# -R: the robot's 127.0.0.1:$port is this computer's registry, while the command runs
ssh -o ExitOnForwardFailure=yes -R "127.0.0.1:$port:127.0.0.1:$port" "$robot" bash -s -- "$repo:$tag" <<'ROBOT'
set -e
if command -v podman >/dev/null; then podman pull --tls-verify=false "$1"; else docker pull "$1"; fi
ROBOT

echo "== installing the compose files in $robot:$dir"
# Not docker/.env: it is this computer's
(cd docker && tar -cf - configure.sh .env.example compose.robot*.yaml) \
    | ssh "$robot" "mkdir -p '$dir/docker' && tar -C '$dir/docker' -xf -"
ssh "$robot" "cd '$dir' && docker/configure.sh --role robot --robot-image '$repo:$tag'"
cat <<EOF

Installed. Nothing was started or stopped: a running mode keeps its old image until it is started
again. On the robot, with the arm clear:
  cd $dir
  podman-compose -f docker/compose.robot.yaml up -d        # or another mode's file; or docker compose
EOF
