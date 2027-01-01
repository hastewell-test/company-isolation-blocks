# shellcheck disable=SC2034 # the test files that load this file use these variables
# Shared helpers of the tests. The tests run on a Linux computer whose
# Docker may start containers with full rights, such as a runner of GitHub.

REPOSITORY=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
MACHINE="$REPOSITORY/machine/machine.sh"
RULE="$REPOSITORY/network-rule/rule.sh"
SOCKET=unix:///run/user/1000/docker.sock
IMAGE=docker:29.10.2-dind-rootless@sha256:e56c5ebc87cf108b571f65b11955793eeeda593c7ef40565e368a222c28f9ad9
# The images of the tests, each by its tag and the digest that the tag must have.
BUSYBOX=busybox:1.37
CURL=curlimages/curl:8.17.0
REGISTRY=registry:3
UBUNTU=ubuntu:24.04
PINNED="$BUSYBOX@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
$CURL@sha256:935d9100e9ba842cdb060de42472c7ca90cfe9a7c96e4dacb55e79e560b3ff40
$REGISTRY@sha256:b16f50434f3fc0f545c4b340b166b0d80f229c027859729bff1407396d006586
$UBUNTU@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09"
# Every container and network of the tests carries this prefix.
PREFIX=isolation-test

# Pulls the images of the tests by their digests and gives each its tag, so
# that it can be copied into a machine by name.
pull_test_images() {
  local pinned
  for pinned in $PINNED; do
    docker pull -q "$pinned" >/dev/null
    docker tag "$pinned" "${pinned%@*}"
  done
}

# The address of the computer on its own network.
computer_address() {
  ip -4 route get 1.1.1.1 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1) }'
}

# Runs a program in the container of a machine. A machine inside another one is
# named OUTER/INNER.
in_machine() { # $1 = machine, the rest = the program and its arguments
  local machine=$1
  shift
  case $machine in
    */*) inside "${machine%%/*}" exec -i "${machine#*/}" "$@" ;;
    *) docker exec -i "$machine" "$@" ;;
  esac
}

# Runs the docker command of the Docker inside a machine.
inside() { # $1 = machine, the rest = arguments of docker
  local machine=$1
  shift
  in_machine "$machine" env DOCKER_HOST="$SOCKET" docker "$@"
}

# Copies images from the Docker of the computer into the Docker of a machine.
copy_images() { # $1 = machine, the rest = images
  local machine=$1
  shift
  docker save "$@" | inside "$machine" load >/dev/null
}

# Starts a dev container in a machine with Claude's own Docker inside, in the
# way that the README describes for a Docker inside a container of the machine.
start_claude_docker() { # $1 = machine, $2 = name of the dev container, the rest = more options of docker run
  local machine=$1 dev=$2 parent
  shift 2
  parent=$(in_machine "$machine" cat /run/machine-cgroup-parent)
  copy_images "$machine" "$UBUNTU"
  inside "$machine" run -d --name "$dev" --privileged --cgroupns=host \
    --mount type=volume,src="$dev-data",dst=/var/lib/docker --tmpfs /run/machine:exec \
    -v /usr/local/bin:/opt/machine/bin:ro -v /lib:/opt/machine/lib:ro -v /usr/lib:/opt/machine/usr/lib:ro \
    -v /usr/sbin:/opt/machine/usr/sbin:ro -v /opt/company-isolation/docker-for-a-container:/opt/machine/shim:ro \
    -v /etc/ssl/certs:/etc/ssl/certs:ro "$@" "$UBUNTU" sleep infinity >/dev/null
  inside "$machine" exec -d "$dev" /bin/sh -c "export PATH=/opt/machine/bin:/opt/machine/shim; exec dockerd --pidfile /run/machine/docker.pid --exec-root /run/machine/docker --cgroup-parent=$parent --bip 100.96.1.1/24 --default-address-pool base=100.96.16.0/20,size=24 >/run/machine/dockerd.log 2>&1"
  local tries=0
  until inside "$machine" exec "$dev" /opt/machine/bin/docker info >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -le 60 ] || return 1
    sleep 0.5
  done
  docker save "$BUSYBOX" "$CURL" | inside "$machine" exec -i "$dev" /opt/machine/bin/docker load >/dev/null
}

# Runs the docker command of Claude's own Docker in a dev container of a machine.
claude() { # $1 = machine, $2 = dev container, the rest = arguments of docker
  local machine=$1 dev=$2
  shift 2
  inside "$machine" exec -i "$dev" /opt/machine/bin/docker "$@"
}

# Prints OPEN or CLOSED for a TCP connection to an address and port.
reach_command() { # $1 = address, $2 = port
  echo "nc -z -w 3 $1 $2 && echo OPEN || echo CLOSED"
}

# Removes every container and network that a test left.
remove_test_leftovers() {
  local container network
  for container in $(docker ps -aq --filter "name=^$PREFIX"); do
    docker rm -f -v "$container" >/dev/null 2>&1 || :
  done
  for network in $(docker network ls -q --filter "name=^$PREFIX"); do
    docker network rm "$network" >/dev/null 2>&1 || :
  done
}
