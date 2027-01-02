#!/bin/sh
# Starts a Docker inside a container of the machine and stays in front of it.
#
# It runs as root of that container, in any container that has a shell at
# /bin/sh and the basic commands. The README says how the container is started. The Docker is the one
# of the machine image, so it does not depend on what the container holds.
#
# Usage:
#   start.sh [OPTION OF DOCKERD]...
#
# The Docker listens at /var/run/docker.sock. A container without a program
# "docker" gets the one of the machine image, with its plugins.

set -eu

name=docker-for-a-container
image=/opt/machine
state=/run/machine

say() {
  echo "$name: $*" >&2
}

# 1. Control groups. The container sees its own part as the whole. A part can
# be divided only while it holds no process itself, so every process moves into
# a part of its own first. Docker's own start script for a Docker in a
# container does the same.
groups=/sys/fs/cgroup
mkdir -p "$groups/init"
# shellcheck disable=SC2013 # the file holds one line of words
controllers=$(for controller in $(cat "$groups/cgroup.controllers"); do printf '+%s ' "$controller"; done)
seconds_since_the_boot() {
  read -r uptime _ </proc/uptime
  echo "${uptime%%.*}"
}
last_second=$(($(seconds_since_the_boot) + 30))
# All are handed down in one step, after the processes have moved. A process can
# join in between, such as one of docker exec, and then the step fails as a whole.
until while read -r process; do echo "$process" 2>/dev/null >"$groups/init/cgroup.procs" || :; done <"$groups/cgroup.procs" &&
  echo "$controllers" 2>/dev/null >"$groups/cgroup.subtree_control"; do
  [ "$(seconds_since_the_boot)" -le "$last_second" ] || {
    say "the control groups '$controllers' cannot be handed down"
    exit 1
  }
done

# 2. Mounts of this container are shared, as on an ordinary computer, so that
# a container can hand a mount to another one.
mount --make-rshared / || say "the mounts cannot be shared"

# 3. The Docker finds only the programs of the machine image. Of two programs
# that this image does not have in a usable form, the ones of the container
# are used, when it has them: git for a build from the address of a repository,
# and ps for "docker top".
mkdir -p "$state/programs"
for program in git ps; do
  if path=$(command -v "$program"); then
    printf '#!/bin/sh\nPATH=%s exec %s "$@"\n' "'$PATH'" "'$path'" >"$state/programs/$program"
    chmod 755 "$state/programs/$program"
  fi
done

# 4. The program "docker" for the people and programs in the container.
if ! command -v docker >/dev/null; then
  mkdir -p /usr/local/bin /usr/local/libexec/docker
  ln -sfn "$image/usr/local/bin/docker" /usr/local/bin/docker
  ln -sfn "$image/usr/local/libexec/docker/cli-plugins" /usr/local/libexec/docker/cli-plugins
fi

# 5. The Docker. Its networks lie in 100.64.0.0/10, outside the part that the
# machine uses for itself. The certificates of the machine image count beside
# those of the container, which can have none.
mkdir -p /var/run
export SSL_CERT_DIR="/etc/ssl/certs:/etc/pki/tls/certs:$image/certs"
export PATH="$image/usr/local/bin:$image/docker-for-a-container:$state/programs"
exec dockerd \
  --pidfile "$state/docker.pid" \
  --exec-root "$state/docker" \
  --bip 100.96.1.1/24 \
  --default-address-pool base=100.96.16.0/20,size=24 \
  "$@"
