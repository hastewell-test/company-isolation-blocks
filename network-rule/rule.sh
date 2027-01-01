#!/bin/sh
# The network rule of a machine.
#
# It closes the network of the network namespace it runs in, so that the
# level below and what is near it cannot be reached, and it leaves open the
# internet and the openings that the caller names. It must run as root of
# that namespace, before anything else runs there, so that nobody who comes
# later can change it.
#
# Usage:
#   rule.sh [--open PROTOCOL:PORT@ADDRESS]... [--close ADDRESS[/PREFIX]]...
#
#   --open   Leaves one address and port of the level below open.
#            PROTOCOL is tcp or udp. Example: --open tcp:3128@10.1.0.4
#   --close  Closes one more address or prefix. The rule cannot learn the
#            addresses of the level below by itself, so whoever calls it names
#            every one of them that is not in the special ranges.
#
# What stays open: the loopback device, answers to connections that were
# allowed, the openings, the name servers of /etc/resolv.conf on port 53,
# and every address of the internet. What is closed: the addresses of
# --close, the gateway and the directly connected networks of this
# namespace, and the fixed lists of special addresses below. Nothing from
# outside may connect in, and nothing is forwarded.
#
# It writes only the table "filter" and fails without changing anything
# when a value is wrong. It exits with 0 only when the rule is in force.

set -eu

name=network-rule

fail() {
  echo "$name: $*" >&2
  exit 1
}

# The IPv4 ranges that are never the internet (RFC 6890 and the ranges of
# RFC 1918, 6598 and 5737), and one service address of Microsoft Azure
# (168.63.129.16) that lies outside them.
special_v4="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.88.99.0/24 192.168.0.0/16
198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
168.63.129.16/32"

# The ranges inside 2000::/3, the global IPv6 unicast space, that are not the
# internet or that tunnel to IPv4 (RFC 6890, RFC 3056 and RFC 9637). Every
# IPv6 address outside 2000::/3 is closed as well.
special_v6="2001::/23 2001:db8::/32 2002::/16 3fff::/20"

# A number with a leading zero is refused everywhere, because iptables would
# read it as an octal number.
is_v4_address() {
  printf '%s\n' "$1" | grep -Eq '^((0|[1-9][0-9]{0,2})\.){3}(0|[1-9][0-9]{0,2})$' || return 1
  old_ifs=$IFS
  IFS=.
  # shellcheck disable=SC2086 # the split into four numbers is wanted
  set -- $1
  IFS=$old_ifs
  for octet in "$@"; do
    [ "$octet" -le 255 ] || return 1
  done
}

is_v6_address() {
  printf '%s\n' "$1" | grep -Eiq '^[0-9a-f:]+$' || return 1
  case $1 in
    *:*:*) return 0 ;;
    *) return 1 ;;
  esac
}

is_number() { # $1 = text, $2 = the highest number; the lowest is 1
  printf '%s\n' "$1" | grep -Eq '^[1-9][0-9]{0,4}$' && [ "$1" -le "$2" ]
}

# The openings and closed addresses, one per line: "4 tcp 3128 10.1.0.4"
# and "6 2001:db8::/32".
openings=""
closed=""

add_opening() {
  spec=$1
  case $spec in
    *:*@*) ;;
    *) fail "the opening '$spec' is not in the form PROTOCOL:PORT@ADDRESS" ;;
  esac
  protocol=${spec%%:*}
  rest=${spec#*:}
  port=${rest%%@*}
  address=${rest#*@}
  case $protocol in
    tcp | udp) ;;
    *) fail "the opening '$spec' names the protocol '$protocol'; only tcp and udp are allowed" ;;
  esac
  is_number "$port" 65535 || fail "the opening '$spec' names the port '$port', which is not a number from 1 to 65535"
  if is_v4_address "$address"; then
    family=4
  elif is_v6_address "$address"; then
    family=6
  else
    fail "the opening '$spec' names '$address', which is not one IPv4 or IPv6 address"
  fi
  openings="$openings$family $protocol $port $address
"
}

add_closed() {
  spec=$1
  address=${spec%/*}
  prefix=
  [ "$address" = "$spec" ] || prefix=${spec##*/}
  if is_v4_address "$address"; then
    family=4
    [ -n "$prefix" ] || prefix=32
    is_number "$prefix" 32 || fail "the closed address '$spec' has a prefix that is not 1 to 32"
  elif is_v6_address "$address"; then
    family=6
    [ -n "$prefix" ] || prefix=128
    is_number "$prefix" 128 || fail "the closed address '$spec' has a prefix that is not 1 to 128"
  else
    fail "the closed address '$spec' is not an IPv4 or IPv6 address or prefix"
  fi
  closed="$closed$family $address/$prefix
"
}

while [ $# -gt 0 ]; do
  case $1 in
    --open)
      [ $# -ge 2 ] || fail "--open needs a value"
      add_opening "$2"
      shift 2
      ;;
    --close)
      [ $# -ge 2 ] || fail "--close needs a value"
      add_closed "$2"
      shift 2
      ;;
    *) fail "unknown argument '$1'" ;;
  esac
done

[ "$(id -u)" = 0 ] || fail "it must run as root of the network namespace that it closes"

# One backend for both families: nf_tables when the kernel offers it,
# otherwise the older x_tables. Both write the same rules.
if iptables-nft -w -S >/dev/null 2>&1; then
  backend=nft
elif iptables-legacy -w -S >/dev/null 2>&1; then
  backend=legacy
else
  fail "neither iptables-nft nor iptables-legacy works here, so the network cannot be closed"
fi

# IPv6 must be closed as well whenever this namespace has it.
has_v6=no
[ -d /proc/sys/net/ipv6 ] && has_v6=yes

# The name servers of this namespace. A name server on the loopback device
# needs no opening.
nameservers=$(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf 2>/dev/null || :)

# The gateways and the directly connected networks of this namespace. They
# belong to the level below.
no_routes="the routes of this network namespace cannot be read, so its own networks cannot be closed"
default_routes=$(ip -4 route show default 2>/dev/null) || fail "$no_routes"
link_routes=$(ip -4 route show scope link 2>/dev/null) || fail "$no_routes"
own_v4=$(
  printf '%s\n' "$default_routes" | awk '{ for (i = 1; i < NF; i++) if ($i == "via") print $(i + 1) }'
  printf '%s\n' "$link_routes" | awk '$1 != "default" { print $1 }'
)
own_v6=""
if [ "$has_v6" = yes ]; then
  routes=$(ip -6 route show 2>/dev/null) || fail "$no_routes"
  own_v6=$(
    printf '%s\n' "$routes" | awk '{ for (i = 1; i < NF; i++) if ($i == "via") print $(i + 1) }'
    printf '%s\n' "$routes" | awk '$1 != "default" && $1 !~ /^(fe80|ff)/ && $1 != "::1" && $1 !~ /^(unreachable|anycast|local|multicast|nexthop)$/ { print $1 }'
  )
fi

# Writes the input of iptables-restore for one family to its output.
rules_for() { # $1 = 4 or 6
  family=$1
  if [ "$family" = 4 ]; then
    reject="REJECT --reject-with icmp-admin-prohibited"
    icmp=icmp
  else
    reject="REJECT --reject-with icmp6-adm-prohibited"
    icmp=ipv6-icmp
  fi
  echo "*filter"
  echo ":INPUT DROP [0:0]"
  echo ":FORWARD DROP [0:0]"
  echo ":OUTPUT DROP [0:0]"

  echo "-A INPUT -i lo -j ACCEPT"
  echo "-A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
  if [ "$family" = 6 ]; then
    # Neighbor discovery is needed for any IPv6 traffic on the link.
    for type in router-advertisement neighbor-solicitation neighbor-advertisement; do
      echo "-A INPUT -p ipv6-icmp --icmpv6-type $type -j ACCEPT"
    done
  fi

  echo "-A OUTPUT -o lo -j ACCEPT"
  echo "-A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
  printf '%s' "$openings" | while read -r opening_family protocol port address; do
    [ "$opening_family" = "$family" ] || continue
    echo "-A OUTPUT -d $address -p $protocol --dport $port -j ACCEPT"
  done
  for server in $nameservers; do
    case $server in
      127.* | ::1) continue ;;
    esac
    if { [ "$family" = 4 ] && is_v4_address "$server"; } || { [ "$family" = 6 ] && is_v6_address "$server"; }; then
      echo "-A OUTPUT -d $server -p udp --dport 53 -j ACCEPT"
      echo "-A OUTPUT -d $server -p tcp --dport 53 -j ACCEPT"
    fi
  done
  if [ "$family" = 6 ]; then
    for type in router-solicitation neighbor-solicitation neighbor-advertisement; do
      echo "-A OUTPUT -p ipv6-icmp --icmpv6-type $type -j ACCEPT"
    done
  fi
  printf '%s' "$closed" | while read -r closed_family address; do
    [ "$closed_family" = "$family" ] || continue
    echo "-A OUTPUT -d $address -j $reject"
  done
  if [ "$family" = 4 ]; then
    for address in $own_v4 $special_v4; do
      echo "-A OUTPUT -d $address -j $reject"
    done
    echo "-A OUTPUT -j ACCEPT"
  else
    for address in $own_v6 $special_v6; do
      echo "-A OUTPUT -d $address -j $reject"
    done
    echo "-A OUTPUT -d 2000::/3 -j ACCEPT"
    echo "-A OUTPUT -p $icmp -j $reject"
    echo "-A OUTPUT -j $reject"
  fi
  echo "COMMIT"
}

load() { # $1 = 4 or 6
  if [ "$1" = 4 ]; then tool=iptables; else tool=ip6tables; fi
  rules=$(rules_for "$1")
  printf '%s\n' "$rules" | "$tool-$backend-restore" -w ||
    fail "the rules for IPv$1 were not taken by $tool-$backend-restore"
  # Read the rules back: the three closed policies and every line must be there.
  in_force=$("$tool-$backend-save" -t filter)
  for policy in ":INPUT DROP" ":FORWARD DROP" ":OUTPUT DROP"; do
    printf '%s\n' "$in_force" | grep -q "^$policy " || fail "IPv$1: the policy '$policy' is not in force after loading"
  done
  wanted=$(printf '%s\n' "$rules" | grep -c '^-A ')
  found=$(printf '%s\n' "$in_force" | grep -c '^-A ')
  [ "$wanted" = "$found" ] || fail "IPv$1: $wanted rules were written and $found are in force"
}

# IPv6 first: if it fails, IPv4 is still untouched and the caller stops.
if [ "$has_v6" = yes ]; then
  load 6
elif printf '%s' "$openings" | grep -q '^6 '; then
  fail "an IPv6 opening was named, and this namespace has no IPv6"
fi
load 4

echo "$name: in force with $backend: $(printf '%s' "$openings" | grep -c . || :) openings, $(printf '%s' "$closed" | grep -c . || :) closed addresses named by the caller, IPv6 $has_v6"
