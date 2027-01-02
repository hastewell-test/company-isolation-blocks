#!/usr/bin/env bats
# Tests of the machine: its start and end, the wall around what runs inside,
# the folders and the data that it is given, a Docker inside one of its
# containers, a machine inside a machine, and an image cache.

bats_require_minimum_version 1.5.0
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

# Checks that the start refuses arguments with a reason.
refuses() { # $1 = arguments, $2 = reason
  # shellcheck disable=SC2086 # the arguments are a list of words
  run "$MACHINE" start "$PREFIX-wrong" $1
  [ "$status" -ne 0 ]
  [[ "$output" == *"$2"* ]]
}

@test "the start refuses a wrong option before anything starts" {
  set -f
  local pair
  for pair in \
    "--data relative/path|machine: --data needs an absolute path, not 'relative/path'" \
    "--data /missing|machine: the folder '/missing' does not exist" \
    "--hand /etc|machine: --hand needs FROM:TO or FROM:TO:ro with absolute paths, not '/etc'" \
    "--hand /etc:/etc:rw,z|machine: --hand needs FROM:TO or FROM:TO:ro with absolute paths, not '/etc:/etc:rw,z'" \
    "--hand /missing:/work|machine: '/missing' does not exist" \
    "--hide relative|machine: --hide needs an absolute path, not 'relative'" \
    "--hide /work,readonly|machine: the path of --hide holds a comma: '/work,readonly'" \
    "--end-of-options --open nonsense|machine: unknown option '--end-of-options'" \
    "--other value|machine: unknown option '--other'" \
    "--open|machine: --open needs a value"; do
    refuses "${pair%%|*}" "${pair#*|}"
    run docker inspect "$PREFIX-wrong"
    [ "$status" -ne 0 ]
  done
}

@test "the start program refuses a wrong value with a reason" {
  set -f
  local pair
  for pair in \
    "--range 0|machine: --range needs a whole number from 65536 to 999999999, not '0'" \
    "--range many|machine: --range needs a whole number from 65536 to 999999999, not 'many'" \
    "--range 1000|machine: --range needs a whole number from 65536 to 999999999, not '1000'" \
    "--range 1000000000|machine: --range needs a whole number from 65536 to 999999999, not '1000000000'" \
    "--cgroup inside|machine: --cgroup needs a path such as /inside/claude/name, not 'inside'" \
    "--cache docker.io|machine: --cache needs REGISTRY=ADDRESS" \
    "--cache docker.io=ftp://cache|machine: --cache needs REGISTRY=ADDRESS" \
    "--open *|network-rule: the opening '*' is not in the form PROTOCOL:PORT@ADDRESS"; do
    refuses "${pair%%|*}" "${pair#*|}"
    docker rm -f -v "$PREFIX-wrong" >/dev/null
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

@test "the start program names the reason when the user may not open the tunnel device" {
  run docker run --rm --privileged --cgroupns=private --user 0:0 -v "$REPOSITORY/machine/start.sh:/start.sh:ro" \
    --entrypoint sh "$IMAGE" -c 'chmod 600 /dev/net/tun; exec /start.sh'
  [ "$status" -eq 1 ]
  [ "$output" = "machine: the user rootless may not open the device /dev/net/tun, which the machine needs" ]
}

@test "the user inside keeps no program that gives root rights back" {
  "$MACHINE" start "$PREFIX-setuid" >/dev/null
  run docker exec "$PREFIX-setuid" find / -xdev -type f \( -perm -4000 -o -perm -2000 \)
  "$MACHINE" end "$PREFIX-setuid"
  [ -z "$output" ]
}

@test "nothing of the computer is read or written from a container with full rights inside, while the same probes work outside" {
  sudo sh -c 'echo marker-of-the-computer > /root/isolation-test-marker && chmod 600 /root/isolation-test-marker'
  local disk
  disk=$(readlink -f "/dev/block/$(mountpoint -d /)")
  local probes="
    mkdir -p /mnt/disk; mount $disk /mnt/disk 2>/dev/null && cat /mnt/disk/root/isolation-test-marker 2>/dev/null && echo read-from-the-disk; umount /mnt/disk 2>/dev/null
    cat /proc/1/root/root/isolation-test-marker 2>/dev/null && echo read-through-process-1
    nsenter -t 1 -m -- cat /root/isolation-test-marker 2>/dev/null && echo read-with-nsenter
    cat /proc/sys/kernel/core_pattern > /tmp/value && cat /tmp/value > /proc/sys/kernel/core_pattern 2>/dev/null && echo kernel-setting-written
    true"
  run docker run --rm --privileged --pid=host "$BUSYBOX" sh -c "$probes"
  local answer
  for answer in read-from-the-disk read-through-process-1 read-with-nsenter kernel-setting-written; do
    [[ "$output" == *"$answer"* ]]
  done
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

# Tries three calls of the kernel that the machine refuses: a socket to the
# hypervisor, the keys of a user, and the ring for input and output, which
# could make a socket too. The socket is tried twice, because the kernel
# ignores the upper half of the number that names its kind. Prints one word
# for each. A filter answers with the error 38 (no such call) or 1 (not
# allowed); the kernel answers with others.
try_refused_calls() { # the arguments = the command that runs a program in the place
  # shellcheck disable=SC2016 # the variables belong to Perl
  "$@" perl -e '
    my ($keyctl, $socket) = `uname -m` =~ /x86_64/ ? (250, 41) : (219, 198);
    print syscall($socket, 40, 1, 0) >= 0 ? "made" : "refused";
    print syscall($socket, 40 + 2 ** 32, 1, 0) >= 0 ? " made" : " refused";
    print syscall($keyctl, 0, -4, 1) > 0 ? " made" : " refused";
    syscall(425, 0, 0);
    print $! == 38 || $! == 1 ? " refused" : " made";'
}

@test "the sockets to the hypervisor and the keys of the computer are out of reach inside, while the same calls work outside" {
  run try_refused_calls docker run --rm --privileged "$UBUNTU"
  [ "$output" = "made made made made" ]
  "$MACHINE" start "$PREFIX-calls" >/dev/null
  start_claude_docker "$PREFIX-calls" "$PREFIX-calls-dev"
  docker save "$UBUNTU" | claude "$PREFIX-calls" "$PREFIX-calls-dev" load >/dev/null
  # Every program inside inherits the filter, also the user of the machine.
  run docker exec -u rootless "$PREFIX-calls" grep '^Seccomp:' /proc/self/status
  [ "$output" = "$(printf 'Seccomp:\t2')" ]
  run try_refused_calls inside "$PREFIX-calls" run --rm "$UBUNTU"
  [ "$output" = "refused refused refused refused" ]
  run try_refused_calls inside "$PREFIX-calls" run --rm --privileged --pid=host "$UBUNTU"
  [ "$output" = "refused refused refused refused" ]
  run try_refused_calls claude "$PREFIX-calls" "$PREFIX-calls-dev" run --rm --privileged "$UBUNTU"
  [ "$output" = "refused refused refused refused" ]
  "$MACHINE" end "$PREFIX-calls"
}

@test "a machine that has run before does not start again" {
  "$MACHINE" start "$PREFIX-again" >/dev/null
  docker stop "$PREFIX-again" >/dev/null
  docker start "$PREFIX-again" >/dev/null
  run timeout 15 docker wait "$PREFIX-again"
  local log
  log=$(docker logs --tail 1 "$PREFIX-again" 2>&1)
  "$MACHINE" end "$PREFIX-again"
  [ "$output" = 1 ]
  [ "$log" = "machine: this machine has run before and does not start again; end it and start a new one" ]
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

@test "a Docker starts in a container without programs for it, and it does what a Docker on a computer does" {
  "$MACHINE" start "$PREFIX-bare" >/dev/null
  start_docker_in_a_container "$PREFIX-bare" bare "$BUSYBOX"
  # Nothing but the path of the container finds the program, its plugins and the certificates.
  run -0 inside "$PREFIX-bare" exec bare docker buildx version
  run -0 inside "$PREFIX-bare" exec bare docker compose version
  run -0 inside "$PREFIX-bare" exec bare docker pull -q "${PINNED%%$'\n'*}"
  # A container hands a mount to others only when the mounts are shared.
  run -0 inside "$PREFIX-bare" exec bare docker run --rm -v /home:/home:shared "$BUSYBOX" true
  inside "$PREFIX-bare" exec bare docker run -d --name long "$BUSYBOX" sleep 1000 >/dev/null
  run -0 inside "$PREFIX-bare" exec bare docker top long
  "$MACHINE" end "$PREFIX-bare"
  [[ "$output" == *"sleep 1000"* ]]
}

@test "the Docker in a container builds from the address of a git repository" {
  "$MACHINE" start "$PREFIX-address" >/dev/null
  start_docker_in_a_container "$PREFIX-address" with-git "$GIT"
  run inside "$PREFIX-address" exec with-git docker build --tag built \
    "https://github.com/docker-library/hello-world.git#522bcd2faf422c60b9d20e64d7cd6d56600aec97:amd64"
  local from_address=$output status_from_address=$status
  "$MACHINE" end "$PREFIX-address"
  echo "$from_address"
  [ "$status_from_address" = 0 ]
}

@test "a machine runs in the Docker of a container of another machine, with the control group parts for its inside" {
  "$MACHINE" start "$PREFIX-outermost" --range 465536 --hand "$REPOSITORY:/repository:ro" >/dev/null
  start_docker_in_a_container "$PREFIX-outermost" computer "$UBUNTU" -v /repository:/repository:ro
  docker save "$IMAGE" | claude "$PREFIX-outermost" computer load >/dev/null
  inside "$PREFIX-outermost" exec computer sh /repository/machine/machine.sh start innermost
  docker save "$BUSYBOX" | inside "$PREFIX-outermost" exec -i computer docker exec -i -e DOCKER_HOST="$SOCKET" innermost docker load
  run -0 inside "$PREFIX-outermost" exec computer docker exec -e DOCKER_HOST="$SOCKET" innermost docker run --rm "$BUSYBOX" echo ran
  [ "$output" = ran ]
  run inside "$PREFIX-outermost" exec computer docker logs innermost
  "$MACHINE" end "$PREFIX-outermost"
  [[ "$output" == *"control group parts for the inside: "*memory* ]]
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

# Starts a machine named "inner" inside the machine OUTER, with its data in
# the folder "chain/data" of the volume "work" of the outer machine.
start_inner_machine() { # $1 = outer machine
  local parent work
  parent=$(docker exec "$1" cat /run/machine-cgroup-parent)
  work=$(inside "$1" volume inspect work -f '{{.Mountpoint}}')
  docker exec -e DOCKER_HOST="$SOCKET" "$1" sh /repository/machine/machine.sh start inner --cgroup "$parent/inner" --data "$work/chain/data"
}

@test "a machine runs inside a machine, with Claude's Docker and a memory limit" {
  "$MACHINE" start "$PREFIX-outer" --range 465536 --hand "$REPOSITORY:/repository:ro" >/dev/null
  copy_images "$PREFIX-outer" "$BUSYBOX" "$UBUNTU"
  inside "$PREFIX-outer" run --rm -v work:/work "$BUSYBOX" mkdir -p /work/chain/data
  run start_inner_machine "$PREFIX-outer"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = inner ]
  run inside "$PREFIX-outer" logs inner
  [[ "$output" == *"control group parts for the inside: "*memory* ]]
  copy_images "$PREFIX-outer/inner" "$BUSYBOX"
  run inside "$PREFIX-outer/inner" run --rm "$BUSYBOX" echo ran
  [ "$output" = ran ]
  start_claude_docker "$PREFIX-outer/inner" dev
  run claude "$PREFIX-outer/inner" dev run --rm --memory 64m "$BUSYBOX" cat /sys/fs/cgroup/memory.max
  [ "$output" = 67108864 ]
  "$MACHINE" end "$PREFIX-outer"
  run docker ps -aq --filter "name=^$PREFIX-outer"
  [ -z "$output" ]
}

@test "a container of a machine inside a machine is the same in the next one, and its data is deleted with the folder that holds it" {
  # Every file with its kind, rights, owner, size, time, links and checksum,
  # without the places that Docker mounts anew at each start.
  # shellcheck disable=SC2016 # the variable belongs to the shell of the container
  local folder="$BATS_TEST_TMPDIR" list='
    cd / && mounted="( -path ./proc -o -path ./sys -o -path ./dev -o -path ./etc/resolv.conf -o -path ./etc/hosts -o -path ./etc/hostname ) -prune"
    set -f
    find . -xdev $mounted -o -printf "%y %m %U:%G %s %T@ %n %p %l\n" | sort -k7
    find . -xdev $mounted -o -type f -exec sha256sum {} + | sort -k2'
  "$MACHINE" start "$PREFIX-chain" --range 465536 --hand "$REPOSITORY:/repository:ro" >/dev/null
  copy_images "$PREFIX-chain" "$BUSYBOX"
  inside "$PREFIX-chain" run --rm -v work:/work "$BUSYBOX" sh -c 'mkdir -p /work/chain/data && chown -R 1001:1001 /work/chain'
  start_inner_machine "$PREFIX-chain" >/dev/null
  copy_images "$PREFIX-chain/inner" "$UBUNTU"
  inside "$PREFIX-chain/inner" run -d --name dev "$UBUNTU" sleep infinity >/dev/null
  inside "$PREFIX-chain/inner" exec dev sh -c '
    useradd -m claude && echo note >/home/claude/note && chown claude:claude /home/claude/note && chmod 640 /home/claude/note
    ln /home/claude/note /home/claude/hard; ln -s note /home/claude/soft; cp /bin/cat /usr/local/bin/cat; chmod 4755 /usr/local/bin/cat; rm /etc/legal'
  inside "$PREFIX-chain/inner" exec dev sh -c "$list" >"$folder/before"
  inside "$PREFIX-chain" rm -f inner >/dev/null
  start_inner_machine "$PREFIX-chain" >/dev/null
  inside "$PREFIX-chain/inner" start dev >/dev/null
  inside "$PREFIX-chain/inner" exec dev sh -c "$list" >"$folder/after"
  [ "$(grep -c /home/claude/hard "$folder/before")" = 2 ]
  diff "$folder/before" "$folder/after"
  inside "$PREFIX-chain" rm -f inner >/dev/null
  run inside "$PREFIX-chain" run --rm -v work:/work "$BUSYBOX" sh -c 'rm -rf /work/chain && ls /work'
  "$MACHINE" end "$PREFIX-chain"
  [ "$status" -eq 0 ]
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

@test "the image: only the two programs that write the maps of a user namespace carry file capabilities" {
  "$MACHINE" start "$PREFIX-capabilities" >/dev/null
  local root
  root=/proc/$(docker inspect -f '{{.State.Pid}}' "$PREFIX-capabilities")/root
  run sudo sh -c "find $root/ -xdev -type f -exec getcap {} + | sed 's|^$root/||; s| .*||' | sort"
  "$MACHINE" end "$PREFIX-capabilities"
  [ "${lines[*]}" = "usr/bin/newgidmap usr/bin/newuidmap" ]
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
  run inside "$PREFIX-helper" exec "$PREFIX-helper-dev" /opt/machine/docker-for-a-container/iptables -V
  "$MACHINE" end "$PREFIX-helper"
  [ "$output" = "iptables v1.8.13 (nf_tables)" ]
}
