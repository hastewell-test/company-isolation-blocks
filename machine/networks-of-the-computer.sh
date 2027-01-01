#!/bin/sh
# Prints the addresses and the networks of the computer, one per line: each
# address with the prefix of its network, and each network that is reached
# on a link without a gateway. It reads the network namespace it runs in, so
# machine.sh runs it in the one of the Docker that starts the machine.
#
# Left out is what the network rule closes anyway: the loopback device and the
# local addresses of each link (fe80::/10 and multicast). Left out is also a
# network on a device from point to point, because a VPN leads parts of the
# whole internet through such a device.

set -eu

ip -o addr show | awk '$4 !~ /^(127\.|::1\/|fe80:)/ { print $4 }'

points=$(ip -o link show | awk '/[<,]POINTOPOINT[,>]/ { sub(/[:@].*/, "", $2); print $2 }')
{
  ip -4 route show
  ip -6 route show
} | awk -v points="$points" '
  BEGIN { split(points, names); for (i in names) is_point[names[i]] = 1 }
  $1 ~ /^[0-9a-f:.]+(\/[0-9]+)?$/ && $1 !~ /^(fe80|ff)/ {
    device = ""
    for (i = 2; i < NF; i++) {
      if ($i == "via") next
      if ($i == "dev") device = $(i + 1)
    }
    if (device != "" && device != "lo" && !(device in is_point)) print $1
  }'
