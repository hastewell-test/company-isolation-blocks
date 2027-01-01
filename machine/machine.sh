#!/bin/sh
# Starts, ends and finds machines on the Docker of the level below.
#
# A machine is one container that holds a Docker without root rights. What
# runs inside it cannot reach the level below, and its network is closed by
# the network rule, except for the internet and the openings that the caller
# names.
#
# Usage:
#   machine.sh start NAME [OPTION]...
#   machine.sh end NAME
#   machine.sh list
#
# Options of "start":
#   --data FOLDER            The data of its Docker lies in FOLDER of the level
#                            below and is kept when the machine ends.
#   --disk FILE              The data of its Docker lies in the file system
#                            inside FILE of the level below.
#   --hand FROM:TO[:ro]      Hands the folder FROM of the level below into the
#                            machine at TO, read-only with ":ro".
#   --hide TO                Hides the folder TO inside the machine behind an
#                            empty one. A hide or a read-only given here holds
#                            against everything inside the machine.
#   --open PROTOCOL:PORT@ADDRESS
#                            Leaves one address and port of the level below
#                            open; see network-rule/rule.sh.
#   --close ADDRESS[/PREFIX] Closes one more address or prefix. The addresses
#                            and the networks that the computer has at the start
#                            are always closed; see networks-of-the-computer.sh.
#   --range COUNT            Gives the machine COUNT subordinate user numbers in
#                            place of 65536, so that a machine can run inside it.
#   --cache REGISTRY=ADDRESS The Docker inside gets the images of REGISTRY
#                            through the image cache at ADDRESS; see
#                            machine/start.sh. Name the cache as an opening too.
#   --cgroup PATH            For a machine inside another machine: the control
#                            group of the new machine, below the part that the
#                            outer machine hands to its inside, which is named
#                            in /run/machine-cgroup-parent of the outer machine.
#
# "start" prints the name when the Docker inside is ready. The Docker inside
# is reached with:
#   docker exec -e DOCKER_HOST=unix:///run/user/1000/docker.sock NAME docker ...
#
# The machine needs a Docker that may start a container with full rights,
# control groups of version 2, and the device /dev/net/tun.

set -eu

name=machine
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/.." && pwd)
image=docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9
label=company-isolation.machine
socket=unix:///run/user/1000/docker.sock

fail() {
  echo "$name: $*" >&2
  exit 1
}

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2
  exit 2
}

# Checks a name of a container: letters, digits, '_', '.' and '-'.
check_name() {
  printf '%s\n' "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$' ||
    fail "'$1' is not a name that Docker accepts for a container"
}

# A path must be absolute, because Docker takes a relative one as the name of
# a volume.
check_path() { # $1 = option, $2 = path
  case $2 in
    /*) ;;
    *) fail "$1 needs an absolute path, not '$2'" ;;
  esac
}

start() {
  [ $# -ge 1 ] || usage
  machine=$1
  shift
  check_name "$machine"
  for argument in "$@"; do
    case $argument in
      "" | *[[:space:]]*) fail "an argument is empty or holds a space: '$argument'" ;;
    esac
  done
  options=""
  inside=""
  cgroupns=private
  while [ $# -gt 0 ]; do
    case $1 in
      --data)
        [ $# -ge 2 ] || fail "$1 needs a value"
        check_path "$1" "$2"
        [ -d "$2" ] || fail "the folder '$2' does not exist"
        options="$options -v $2:/home/rootless/.local/share/docker"
        shift 2
        ;;
      --disk)
        [ $# -ge 2 ] || fail "$1 needs a value"
        check_path "$1" "$2"
        [ -f "$2" ] || fail "the disk file '$2' does not exist"
        options="$options -v $2:/machine-data.img"
        inside="$inside --disk /machine-data.img"
        shift 2
        ;;
      --hand)
        [ $# -ge 2 ] || fail "$1 needs a value"
        printf '%s\n' "$2" | grep -Eq '^/[^:]*:/[^:]+(:ro)?$' ||
          fail "--hand needs FROM:TO or FROM:TO:ro with absolute paths, not '$2'"
        [ -e "${2%%:*}" ] || fail "'${2%%:*}' does not exist"
        options="$options -v $2"
        shift 2
        ;;
      --hide)
        [ $# -ge 2 ] || fail "$1 needs a value"
        check_path "$1" "$2"
        case $2 in
          *,*) fail "the path of --hide holds a comma: '$2'" ;;
        esac
        options="$options --mount type=tmpfs,dst=$2,tmpfs-mode=0555"
        shift 2
        ;;
      --open | --close | --range | --cache)
        [ $# -ge 2 ] || fail "$1 needs a value"
        inside="$inside $1 $2"
        shift 2
        ;;
      --cgroup)
        [ $# -ge 2 ] || fail "$1 needs a value"
        inside="$inside $1 $2"
        cgroupns=host
        shift 2
        ;;
      *) fail "unknown option '$1'" ;;
    esac
  done

  # The addresses are read in the network of the Docker and not here, because
  # this program may run in a container with a network of its own.
  networks=$(docker run --rm --network host -v "$top/machine/networks-of-the-computer.sh:/networks.sh:ro" --entrypoint /networks.sh "$image") ||
    fail "the addresses of the computer cannot be read, so the machine cannot close them"
  for network in $networks; do
    inside="$inside --close $network"
  done

  # The machine is started with full rights, because the Docker inside needs
  # them to hand out namespaces and control groups. These rights count only
  # inside the machine. Full rights alone would also switch off the filter of
  # Docker for the calls to the kernel, so the machine gets a filter of its
  # own, which docs/how-it-works.md explains. The programs of this repository
  # are handed in read-only.
  # The lists options and inside hold words without spaces, and no word of
  # them may become the names of files.
  set -f
  # shellcheck disable=SC2086 # the split into words is wanted
  docker run -d --name "$machine" --label "$label=1" \
    --privileged --security-opt "seccomp=$top/machine/system-calls.json" \
    --cgroupns="$cgroupns" --user 0:0 \
    -v "$top/machine/start.sh:/opt/company-isolation/machine/start.sh:ro" \
    -v "$top/network-rule/rule.sh:/opt/company-isolation/network-rule/rule.sh:ro" \
    -v "$top/machine/docker-for-a-container:/opt/company-isolation/docker-for-a-container:ro" \
    $options \
    --entrypoint /opt/company-isolation/machine/start.sh \
    "$image" $inside >/dev/null

  tries=0
  while ! docker exec -e DOCKER_HOST="$socket" "$machine" docker info >/dev/null 2>&1; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$machine" 2>/dev/null)" != true ]; then
      docker logs "$machine" >&2 2>&1 || :
      fail "the machine '$machine' stopped during its start; its container is kept so that it can be looked at"
    fi
    tries=$((tries + 1))
    [ "$tries" -le 120 ] || fail "the Docker of the machine '$machine' was not ready after 60 seconds"
    sleep 0.5
  done
  echo "$machine"
}

end() {
  [ $# -eq 1 ] || usage
  check_name "$1"
  [ "$(docker inspect -f "{{index .Config.Labels \"$label\"}}" "$1" 2>/dev/null)" = 1 ] ||
    fail "'$1' is not a machine"
  docker rm -f -v "$1" >/dev/null
}

list() {
  [ $# -eq 0 ] || usage
  docker ps -a --filter "label=$label=1" --format '{{.Names}}\t{{.Status}}'
}

[ $# -ge 1 ] || usage
command=$1
shift
case $command in
  start) start "$@" ;;
  end) end "$@" ;;
  list) list "$@" ;;
  *) usage ;;
esac
