#!/usr/bin/env bats
# Tests of the machine: its start and end, the wall around what runs inside,
# the folders and the data that it is given, a Docker inside one of its
# containers, a machine inside a machine, and an image cache.

load helpers

setup_file() {
  remove_test_leftovers
  pull_test_images
  docker pull -q "$IMAGE" >/dev/null
}

teardown_file() {
  remove_test_leftovers
  sudo rm -f /root/isolation-test-marker
}

# Waits until the Docker inside a machine answers.
wait_for_docker() { # $1 = machine
  local tries=0
  until inside "$1" info >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -le 120 ] || return 1
    sleep 0.5
  done
}

@test "the start refuses a wrong option before anything starts" {
  local arguments
  for arguments in "--range 0" "--range many" "--data relative/path" "--disk /missing.img" \
    "--cgroup inside" "--cache docker.io" "--cache docker.io=ftp://cache" "--other value" "--open"; do
    # shellcheck disable=SC2086 # the arguments are a list of words
    run "$MACHINE" start "$PREFIX-wrong" $arguments
    [ "$status" -ne 0 ]
    [ "${lines[-1]#machine: }" != "${lines[-1]}" ]
    run docker inspect -f '{{.State.Running}}' "$PREFIX-wrong"
    [ "$output" != true ]
    docker rm -f "$PREFIX-wrong" >/dev/null 2>&1 || :
  done
}

@test "a machine starts, says when it is ready, and ends with everything inside" {
  run "$MACHINE" start "$PREFIX-plain"
  [ "$status" -eq 0 ]
  [ "$output" = "$PREFIX-plain" ]
  copy_images "$PREFIX-plain" "$BUSYBOX"
  inside "$PREFIX-plain" run -d --name writer "$BUSYBOX" sh -c 'while true; do date > /now; done' >/dev/null
  run "$MACHINE" list
  [[ "$output" == *"$PREFIX-plain"* ]]
  run "$MACHINE" end "$PREFIX-plain"
  [ "$status" -eq 0 ]
  run docker ps -aq --filter "name=^$PREFIX-plain"
  [ -z "$output" ]
  run "$MACHINE" list
  [[ "$output" != *"$PREFIX-plain"* ]]
}

@test "the end refuses a container that is not a machine" {
  docker run -d --name "$PREFIX-other" "$BUSYBOX" sleep 300 >/dev/null
  run "$MACHINE" end "$PREFIX-other"
  [ "$status" -ne 0 ]
  [ "$output" = "machine: '$PREFIX-other' is not a machine" ]
  docker rm -f "$PREFIX-other" >/dev/null
}

@test "the start program names the reason when the level below cannot carry the machine" {
  run docker run --rm --user 0:0 -v "$REPOSITORY/machine/start.sh:/start.sh:ro" --entrypoint /start.sh "$IMAGE"
  [ "$status" -eq 1 ]
  [ "$output" = "machine: the level below gives no device /dev/net/tun, which the machine needs" ]
}

@test "the user inside keeps no program that gives root rights back" {
  "$MACHINE" start "$PREFIX-setuid" >/dev/null
  run docker exec "$PREFIX-setuid" find / -xdev -type f \( -perm -4000 -o -perm -2000 \)
  "$MACHINE" end "$PREFIX-setuid"
  [ -z "$output" ] || [ "$output" = /usr/bin/newuidmap ] || [ "$output" = /usr/bin/newgidmap ]
}

@test "nothing of the computer is read or written from a container with full rights inside, while the same probes work outside" {
  sudo sh -c 'echo marker-of-the-computer > /root/isolation-test-marker && chmod 600 /root/isolation-test-marker'
  local disk
  disk=$(findmnt -no SOURCE /)
  case $disk in
    /dev/root | "") disk=/dev/$(lsblk -rno NAME,MOUNTPOINT | awk '$2 == "/" { print $1 }') ;;
  esac
  local probes="
    mkdir -p /mnt/disk; mount $disk /mnt/disk 2>/dev/null && cat /mnt/disk/root/isolation-test-marker 2>/dev/null; umount /mnt/disk 2>/dev/null
    cat /proc/1/root/root/isolation-test-marker 2>/dev/null
    nsenter -t 1 -m -- cat /root/isolation-test-marker 2>/dev/null
    cat /proc/sys/kernel/core_pattern > /tmp/value && cat /tmp/value > /proc/sys/kernel/core_pattern 2>/dev/null && echo kernel-setting-written
    true"
  run docker run --rm --privileged --pid=host "$BUSYBOX" sh -c "$probes"
  [[ "$output" == *marker-of-the-computer* ]]
  [[ "$output" == *kernel-setting-written* ]]
  "$MACHINE" start "$PREFIX-wall" >/dev/null
  copy_images "$PREFIX-wall" "$BUSYBOX"
  run inside "$PREFIX-wall" run --rm --privileged --pid=host "$BUSYBOX" sh -c "$probes"
  [[ "$output" != *marker-of-the-computer* ]]
  [[ "$output" != *kernel-setting-written* ]]
  start_claude_docker "$PREFIX-wall" "$PREFIX-wall-dev"
  run claude "$PREFIX-wall" "$PREFIX-wall-dev" run --rm --privileged --pid=host "$BUSYBOX" sh -c "$probes"
  "$MACHINE" end "$PREFIX-wall"
  [[ "$output" != *marker-of-the-computer* ]]
  [[ "$output" != *kernel-setting-written* ]]
}

@test "a hide and a read-only folder given at the start hold against root with full rights inside" {
  local folder="$BATS_TEST_TMPDIR/work"
  mkdir -p "$folder/secret" && echo hidden > "$folder/secret/file" && echo plain > "$folder/file"
  "$MACHINE" start "$PREFIX-folders" --hand "$folder:/work:ro" --hide /work/secret >/dev/null
  copy_images "$PREFIX-folders" "$BUSYBOX"
  run inside "$PREFIX-folders" run --rm --privileged -v /work:/work "$BUSYBOX" sh -c '
    cat /work/file; cat /work/secret/file 2>/dev/null
    umount /work/secret 2>/dev/null; umount -l /work/secret 2>/dev/null; cat /work/secret/file 2>/dev/null
    touch /work/new 2>/dev/null && echo written; mount -o remount,rw /work 2>/dev/null; touch /work/new 2>/dev/null && echo written
    true'
  "$MACHINE" end "$PREFIX-folders"
  [ "$output" = plain ]
  [ ! -e "$folder/new" ]
}

@test "Claude's own Docker runs in a dev container and a memory limit holds" {
  "$MACHINE" start "$PREFIX-claude" >/dev/null
  start_claude_docker "$PREFIX-claude" "$PREFIX-claude-dev"
  run claude "$PREFIX-claude" "$PREFIX-claude-dev" run --rm --memory 64m "$BUSYBOX" cat /sys/fs/cgroup/memory.max
  "$MACHINE" end "$PREFIX-claude"
  [ "$output" = 67108864 ]
}

@test "the data of a machine in a folder is there for the next machine" {
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$data"
  "$MACHINE" start "$PREFIX-kept" --data "$data" >/dev/null
  copy_images "$PREFIX-kept" "$BUSYBOX"
  inside "$PREFIX-kept" volume create kept >/dev/null
  inside "$PREFIX-kept" run --rm -v kept:/kept "$BUSYBOX" sh -c 'echo row-1 > /kept/table'
  "$MACHINE" end "$PREFIX-kept"
  "$MACHINE" start "$PREFIX-kept" --data "$data" >/dev/null
  run inside "$PREFIX-kept" run --rm -v kept:/kept "$BUSYBOX" cat /kept/table
  "$MACHINE" end "$PREFIX-kept"
  sudo rm -rf "$data"
  [ "$output" = row-1 ]
}

@test "machines with a disk file each start at the same time, keep their data, and end" {
  local number disks="$BATS_TEST_TMPDIR/disks" loops
  loops=$(losetup -a | wc -l)
  mkdir -p "$disks"
  for number in 1 2 3 4; do
    truncate -s 1G "$disks/$number.img"
    mkfs.ext4 -q -F "$disks/$number.img"
  done
  for number in 1 2 3 4; do
    "$MACHINE" start "$PREFIX-disk-$number" --disk "$disks/$number.img" >/dev/null &
  done
  wait
  for number in 1 2 3 4; do
    copy_images "$PREFIX-disk-$number" "$BUSYBOX"
    inside "$PREFIX-disk-$number" run --rm -v kept:/kept "$BUSYBOX" sh -c "echo disk-$number > /kept/table"
    "$MACHINE" end "$PREFIX-disk-$number"
  done
  for number in 1 2 3 4; do
    "$MACHINE" start "$PREFIX-disk-$number" --disk "$disks/$number.img" >/dev/null
    run inside "$PREFIX-disk-$number" run --rm -v kept:/kept "$BUSYBOX" cat /kept/table
    "$MACHINE" end "$PREFIX-disk-$number"
    [ "$output" = "disk-$number" ]
  done
  [ "$(losetup -a | wc -l)" = "$loops" ]
}

@test "a machine runs inside a machine, with Claude's Docker and a memory limit" {
  "$MACHINE" start "$PREFIX-outer" --range 465536 --hand "$REPOSITORY:/repository:ro" >/dev/null
  copy_images "$PREFIX-outer" "$BUSYBOX" "$UBUNTU"
  local parent
  parent=$(docker exec "$PREFIX-outer" cat /run/machine-cgroup-parent)
  run docker exec -e DOCKER_HOST="$SOCKET" "$PREFIX-outer" sh /repository/machine/machine.sh start inner --cgroup "$parent/inner"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = inner ]
  run docker exec -e DOCKER_HOST="$SOCKET" "$PREFIX-outer" docker logs inner
  [[ "$output" == *"control group parts for the inside: "*memory* ]]
  # The inner machine is reached through the outer one.
  inner() { docker exec -i -e DOCKER_HOST="$SOCKET" "$PREFIX-outer" docker exec -i -e DOCKER_HOST="$SOCKET" inner docker "$@"; }
  docker save "$BUSYBOX" "$UBUNTU" | inner load >/dev/null
  run inner run --rm "$BUSYBOX" echo ran
  [ "$output" = ran ]
  parent=$(docker exec -e DOCKER_HOST="$SOCKET" "$PREFIX-outer" docker exec inner cat /run/machine-cgroup-parent)
  inner run -d --name dev --privileged --cgroupns=host --mount type=volume,src=dev-data,dst=/var/lib/docker --tmpfs /run/machine:exec \
    -v /usr/local/bin:/opt/machine/bin:ro -v /lib:/opt/machine/lib:ro -v /usr/lib:/opt/machine/usr/lib:ro -v /usr/sbin:/opt/machine/usr/sbin:ro \
    -v /opt/company-isolation/docker-for-a-container:/opt/machine/shim:ro "$UBUNTU" sleep infinity >/dev/null
  inner exec -d dev /bin/sh -c "export PATH=/opt/machine/bin:/opt/machine/shim; exec dockerd --pidfile /run/machine/docker.pid --exec-root /run/machine/docker --cgroup-parent=$parent --bip 100.96.1.1/24 --default-address-pool base=100.96.16.0/20,size=24 >/run/machine/dockerd.log 2>&1"
  local tries=0
  until inner exec dev /opt/machine/bin/docker info >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -le 60 ]
    sleep 0.5
  done
  docker save "$BUSYBOX" | inner exec -i dev /opt/machine/bin/docker load >/dev/null
  run inner exec dev /opt/machine/bin/docker run --rm --memory 64m "$BUSYBOX" cat /sys/fs/cgroup/memory.max
  [ "$output" = 67108864 ]
  "$MACHINE" end "$PREFIX-outer"
  run docker ps -aq --filter "name=^$PREFIX-outer"
  [ -z "$output" ]
}

@test "the Docker of a machine gets its images through an image cache" {
  local computer
  computer=$(computer_address)
  docker run -d --name "$PREFIX-cache" -p 5000:5000 -e REGISTRY_PROXY_REMOTEURL=https://registry-1.docker.io "$REGISTRY" >/dev/null
  sleep 2
  "$MACHINE" start "$PREFIX-cached" --open "tcp:5000@$computer" --cache "docker.io=http://$computer:5000" >/dev/null
  run inside "$PREFIX-cached" pull -q "$BUSYBOX"
  local requests
  requests=$(docker logs "$PREFIX-cache" 2>&1 | grep -c 'library/busybox' || :)
  "$MACHINE" end "$PREFIX-cached"
  [ "$status" -eq 0 ]
  [ "$requests" -gt 0 ]
}

# The places where the code relies on what the fixed version of the image
# does. docs/fixed-versions.md lists them; each test fails when a new version
# behaves differently.

@test "the image: rootlesskit lies where the start program moves it from" {
  run docker run --rm --entrypoint sh "$IMAGE" -c 'test -x /usr/local/bin/rootlesskit && test ! -e /usr/bin/rootlesskit && echo yes'
  [ "$output" = yes ]
}

@test "the image: its start script closes the host loopback, takes the two settings, and listens on no network port" {
  "$MACHINE" start "$PREFIX-image" >/dev/null
  run docker exec "$PREFIX-image" sh -c 'tr "\0" " " < /proc/$(pidof rootlesskit | cut -d" " -f1)/cmdline'
  local listeners
  listeners=$(docker exec "$PREFIX-image" netstat -ltn | grep -c LISTEN || :)
  "$MACHINE" end "$PREFIX-image"
  [[ "$output" == *"--net=slirp4netns"* ]]
  [[ "$output" == *"--disable-host-loopback"* ]]
  [[ "$output" == *"--cidr=100.64.0.0/24"* ]]
  [ "$listeners" = 0 ]
}

@test "the image: its Docker reads the settings file of its user and runs with the embedded containerd" {
  "$MACHINE" start "$PREFIX-settings" >/dev/null
  run inside "$PREFIX-settings" network inspect bridge -f '{{(index .IPAM.Config 0).Subnet}}'
  local log
  log=$(docker logs "$PREFIX-settings" 2>&1)
  "$MACHINE" end "$PREFIX-settings"
  [ "$output" = 100.64.1.0/24 ]
  [[ "$log" == *"Running with experimental embedded-containerd mode"* ]]
}

@test "the image: its firewall programs run in any dev container through the helper" {
  "$MACHINE" start "$PREFIX-helper" >/dev/null
  start_claude_docker "$PREFIX-helper" "$PREFIX-helper-dev"
  run inside "$PREFIX-helper" exec "$PREFIX-helper-dev" /opt/machine/shim/iptables -V
  "$MACHINE" end "$PREFIX-helper"
  [ "$output" = "iptables v1.8.13 (nf_tables)" ]
}
