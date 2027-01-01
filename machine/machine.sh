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
#   --close ADDRESS[/PREFIX] Closes one more address or prefix. The addresses of
#                            this computer and the networks that it is connected
#                            to are always closed.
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
# control groups of version 2, and the device /dev/net/tun. The program "ip"
# must be there, and it must show the addresses of the level below.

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
  command -v ip >/dev/null || fail "the program 'ip' is needed to learn the addresses of this computer, which the machine closes"
  # Each address comes with the prefix of its network, so that the networks that
  # this computer is connected to are closed as well.
  addresses=$(ip -o addr show scope global | awk '{ print $4 }')
  [ -n "$addresses" ] || fail "the program 'ip' shows no address of this computer, so the machine cannot close them"
  options=""
  inside=""
  cgroupns=private
  for address in $addresses; do
    inside="$inside --close $address"
  done
  while [ $# -gt 0 ]; do
    case $1 in
      --data | --disk | --hand | --hide | --open | --close | --range | --cache | --cgroup) ;;
      *) fail "unknown option '$1'" ;;
    esac
    [ $# -ge 2 ] || fail "$1 needs a value"
    option=$1
    value=$2
    shift 2
    case $value in
      *[[:space:]]*) fail "the value of $option holds a space: '$value'" ;;
    esac
    case $option in
      --data)
        check_path "$option" "$value"
        [ -d "$value" ] || fail "the folder '$value' does not exist"
        options="$options -v $value:/home/rootless/.local/share/docker"
        ;;
      --disk)
        check_path "$option" "$value"
        [ -f "$value" ] || fail "the disk file '$value' does not exist"
        options="$options -v $value:/machine-data.img"
        inside="$inside --disk /machine-data.img"
        ;;
      --hand)
        printf '%s\n' "$value" | grep -Eq '^/[^:]*:/[^:]+(:ro)?$' ||
          fail "--hand needs FROM:TO or FROM:TO:ro with absolute paths, not '$value'"
        [ -e "${value%%:*}" ] || fail "'${value%%:*}' does not exist"
        options="$options -v $value"
        ;;
      --hide)
        check_path "$option" "$value"
        case $value in
          *,*) fail "the path of --hide holds a comma: '$value'" ;;
        esac
        options="$options --mount type=tmpfs,dst=$value,tmpfs-mode=0555"
        ;;
      --open | --close | --range | --cache)
        inside="$inside $option $value"
        ;;
      --cgroup)
        inside="$inside $option $value"
        cgroupns=host
        ;;
    esac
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
