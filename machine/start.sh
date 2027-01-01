#!/bin/sh
# The start program of a machine.
#
# It is the first program of the machine container. It starts as real root
# of the container, prepares what only root can prepare, and then becomes the
# user "rootless" of the image and starts the Docker without root rights.
# Nothing of a job or of Claude runs before it has become that user.
#
# Usage:
#   start.sh [--open PROTOCOL:PORT@ADDRESS]... [--close ADDRESS[/PREFIX]]...
#            [--disk FILE] [--range COUNT] [--cgroup PATH]
#            [--cache REGISTRY=ADDRESS]...
#
#   --open, --close  Passed to the network rule; see network-rule/rule.sh.
#   --disk FILE      The data of the Docker lies in the file system inside
#                    FILE, which is mounted over the data folder.
#   --range COUNT    The user "rootless" gets COUNT subordinate user and
#                    group numbers in place of the 65536 of the image, so that
#                    a machine can run inside it.
#   --cgroup PATH    The control group of this machine, for a machine that
#                    runs inside another machine and sees its control groups
#                    (it is started with --cgroupns=host). PATH lies below
#                    the part that the outer machine hands to its inside.
#   --cache REGISTRY=ADDRESS
#                    The Docker of the machine gets the images of REGISTRY,
#                    such as docker.io, through the image cache at ADDRESS,
#                    such as http://10.1.0.4:5000. The cache must also be
#                    named as an opening.
#
# The network rule must lie at /opt/company-isolation/network-rule/rule.sh.

set -eu

name=machine
rule=/opt/company-isolation/network-rule/rule.sh
user=rootless
data=/home/rootless/.local/share/docker
runtime=/run/user/1000

fail() {
  echo "$name: $*" >&2
  exit 1
}

say() {
  echo "$name: $*"
}

rule_args=""
disk=""
range=""
cgroup=""
caches=""
while [ $# -gt 0 ]; do
  case $1 in
    --open | --close)
      [ $# -ge 2 ] || fail "$1 needs a value"
      # The values are checked by the rule itself. They hold no spaces.
      case $2 in
        *[[:space:]]*) fail "the value of $1 holds a space: '$2'" ;;
      esac
      # The networks inside the machine use 100.64.0.0/10, so an opening there
      # would be hidden by them.
      if [ "$1" = --open ]; then
        case ${2#*@} in
          100.6[4-9].* | 100.[7-9][0-9].* | 100.1[01][0-9].* | 100.12[0-7].*)
            fail "the opening '$2' lies in 100.64.0.0/10, which the networks inside the machine use"
            ;;
        esac
      fi
      rule_args="$rule_args $1 $2"
      shift 2
      ;;
    --disk)
      [ $# -ge 2 ] || fail "--disk needs a value"
      disk=$2
      shift 2
      ;;
    --cache)
      [ $# -ge 2 ] || fail "--cache needs a value"
      printf '%s\n' "$2" | grep -Eq '^[A-Za-z0-9.-]+(:[0-9]+)?=https?://[][A-Za-z0-9.:-]+(/[^[:space:]"]*)?$' ||
        fail "--cache needs REGISTRY=ADDRESS, such as docker.io=http://10.1.0.4:5000, not '$2'"
      caches="$caches $2"
      shift 2
      ;;
    --cgroup)
      [ $# -ge 2 ] || fail "--cgroup needs a value"
      printf '%s\n' "$2" | grep -Eq '^(/[A-Za-z0-9_.-]+)+$' || fail "--cgroup needs a path such as /inside/claude/name, not '$2'"
      cgroup=$2
      shift 2
      ;;
    --range)
      [ $# -ge 2 ] || fail "--range needs a value"
      { printf '%s\n' "$2" | grep -Eq '^[1-9][0-9]{4,8}$' && [ "$2" -ge 65536 ]; } ||
        fail "--range needs a whole number from 65536 to 999999999, not '$2'"
      range=$2
      shift 2
      ;;
    *) fail "unknown argument '$1'" ;;
  esac
done

[ "$(id -u)" = 0 ] || fail "it must start as root of the machine container"
[ -f /sys/fs/cgroup/cgroup.controllers ] ||
  fail "the level below offers no control groups of version 2, which the machine needs"
[ -c /dev/net/tun ] || fail "the level below gives no device /dev/net/tun, which the machine needs"
su "$user" -s /bin/sh -c ': <>/dev/net/tun' 2>/dev/null ||
  fail "the user $user may not open the device /dev/net/tun, which the machine needs"

# The steps below trust what they find, and after the first start the user has
# had its folders in its hands. So a machine starts only once.
started=/etc/machine-has-started
[ ! -e "$started" ] || fail "this machine has run before and does not start again; end it and start a new one"
touch "$started"

# 1. The network rule, before anything else of the machine.
# No word of the list rule_args may become the names of files.
set -f
# shellcheck disable=SC2086 # rule_args is a list of words without spaces
"$rule" $rule_args || fail "the network rule is not in force, so the machine does not start"
set +f

# 2. Ubuntu 24.04 and newer let a user without root rights make a user
# namespace only through a program at a path that Ubuntu names. The public
# image has rootlesskit at another path.
if [ -x /usr/local/bin/rootlesskit ] && [ ! -e /usr/bin/rootlesskit ]; then
  mv /usr/local/bin/rootlesskit /usr/bin/rootlesskit
fi

# 3. No program may give root rights back to the user after the drop. The two
# helpers that write the maps of a user namespace, newuidmap and newgidmap,
# keep their rights, because the image gives them as file capabilities.
find / -xdev -type f \( -perm -4000 -o -perm -2000 \) 2>/dev/null |
  while read -r file; do
    chmod ug-s "$file"
  done

# 4. The data folder. Only its top is handed to the user; what lies in it
# stays as it is.
mkdir -p "$data"
if [ -n "$disk" ]; then
  [ -f "$disk" ] || fail "the disk file '$disk' does not exist inside the machine"
  # Real root sees every user number of the computer under its own number.
  grep -Eq '^ *0 +0 +4294967295$' /proc/self/uid_map ||
    fail "a disk file can be mounted only by real root of the computer, which a machine inside another machine does not have; hand its data in as a folder"
  # The /dev of a container holds only the loop devices that existed when it
  # started, and the kernel makes new ones when they are asked for. So the
  # next free one is asked for, and its device file is made where it is
  # missing. Only root may open it, because the kernel can give the same
  # device to another machine. When that happens, the next one is taken.
  tries=0
  until mount -t ext4 -o loop,discard,nosuid,nodev "$disk" "$data" 2>/dev/null; do
    tries=$((tries + 1))
    [ "$tries" -le 20 ] || fail "the file system inside '$disk' could not be mounted"
    sleep 0.2
    device=$(losetup -f 2>/dev/null) || continue
    if [ ! -e "$device" ]; then
      numbers=$(cat "/sys/block/${device##*/}/dev") || continue
      mknod -m 600 "$device" b "${numbers%:*}" "${numbers#*:}"
    fi
  done
  # The user must not reach the file itself, whoever owns it on the level
  # below, because root mounts again at the next start what lies in it. The loop
  # device keeps the file open, so the mount of the file is only detached.
  umount -l "$disk"
  rm "$disk"
fi
chown "$user:$user" "$data"

# 5. Subordinate user numbers for a machine inside this one.
if [ -n "$range" ]; then
  echo "$user:100000:$range" >/etc/subuid
  echo "$user:100000:$range" >/etc/subgid
fi

# 6. Control groups: a part of the control group of this machine is handed
# to the user, one part for its own Docker and one for a Docker inside one of
# its containers. The part of this machine is "/" of its own control group
# namespace, or the folder that --cgroup names when the machine runs inside
# another machine and sees its control groups. A controller that the level
# below does not let through is named, and the machine starts without it.
base=/sys/fs/cgroup$cgroup
mkdir -p "$base/init"
for process in /proc/[0-9]*; do
  echo "${process#/proc/}" >"$base/init/cgroup.procs" 2>/dev/null || :
done
hand_down() { # $1 = folder of a control group; enables its controllers for its children
  # shellcheck disable=SC2013 # the file holds one line of words
  for controller in $(cat "$1/cgroup.controllers"); do
    tries=0
    # A controller is enabled only while the folder holds no process. A
    # process that joins the folder meanwhile, such as one of docker exec
    # during the start, is moved on to init.
    until echo "+$controller" >"$1/cgroup.subtree_control" 2>/dev/null; do
      tries=$((tries + 1))
      if [ "$tries" -gt 20 ]; then
        say "the control group part '$controller' cannot be handed down below ${1#/sys/fs/cgroup}"
        break
      fi
      for process in $(cat "$1/cgroup.procs"); do
        echo "$process" >"$base/init/cgroup.procs" 2>/dev/null || :
      done
      sleep 0.1
    done
  done
}
hand_down "$base"
mkdir -p "$base/inside/wall" "$base/inside/claude"
hand_down "$base/inside"
hand_down "$base/inside/claude"
say "control group parts for the inside: $(cat "$base/inside/claude/cgroup.controllers")"
chown -R "$user:$user" "$base/inside"
echo $$ >"$base/inside/wall/cgroup.procs"
echo "$cgroup/inside/claude" >/run/machine-cgroup-parent
chmod 644 /run/machine-cgroup-parent

# 7. The settings of its Docker. The network of slirp4netns and the networks
# of its Docker lie in 100.64.0.0/10, which is never an address of the level
# below that an opening names (see the check of --open). An image cache is a
# settings file for its registry.
settings=/home/rootless/.config/docker
mkdir -p "$settings"
cat >"$settings/daemon.json" <<'JSON'
{
  "bip": "100.64.1.1/24",
  "default-address-pools": [{ "base": "100.64.16.0/20", "size": 24 }]
}
JSON
for cache in $caches; do
  registry=${cache%%=*}
  mkdir -p "$settings/certs.d/$registry"
  printf '[host."%s"]\n  capabilities = ["pull", "resolve"]\n' "${cache#*=}" >"$settings/certs.d/$registry/hosts.toml"
done
chown -R "$user:$user" /home/rootless/.config

# 8. Become the user and start its Docker. The environment is built anew, so
# that nothing the caller set changes how rootlesskit closes the network.
mkdir -p "$runtime"
chown "$user:$user" "$runtime"
say "the root part is done; the Docker starts as the user $user"
exec env -i \
  HOME=/home/rootless \
  XDG_RUNTIME_DIR="$runtime" \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns \
  DOCKERD_ROOTLESS_ROOTLESSKIT_FLAGS=--cidr=100.64.0.0/24 \
  su "$user" -s /bin/sh -c "exec dockerd-entrypoint.sh dockerd --host=unix://$runtime/docker.sock"
