#!/usr/bin/env bats
# Tests of the network rule: on its own in a container, and inside a machine
# from every place where something can run.

load helpers

setup_file() {
  export COMPUTER GATEWAY LISTENERS="$BATS_FILE_TMPDIR/listeners"
  COMPUTER=$(computer_address)
  GATEWAY=$(docker network inspect bridge -f '{{(index .IPAM.Config 0).Gateway}}')
  remove_test_leftovers
  pull_test_images
  # Two more addresses of the computer: one that looks like an address of the
  # internet, and one of the range that never leaves a link.
  export PUBLIC=198.41.0.77 LINK_LOCAL=169.254.77.77
  sudo ip link add "$PREFIX" type dummy
  sudo ip addr add "$PUBLIC/32" dev "$PREFIX"
  sudo ip addr add "$LINK_LOCAL/32" dev "$PREFIX"
  export PUBLIC_V6=2a01:4f8:ffff:9::77
  sudo ip addr add "$PUBLIC_V6/128" dev "$PREFIX"
  sudo ip link set "$PREFIX" up
  # Two ports on the computer: one is named as an opening, the other is not.
  mkdir -p "$LISTENERS"
  python3 -m http.server 18080 --bind :: --directory "$LISTENERS" >/dev/null 2>&1 3>&- &
  echo $! >"$LISTENERS/closed.pid"
  python3 -m http.server 18081 --bind 0.0.0.0 --directory "$LISTENERS" >/dev/null 2>&1 3>&- &
  echo $! >"$LISTENERS/open.pid"
  docker run -d --name "$PREFIX-neighbor" "$BUSYBOX" httpd -f -p 80 -h /etc >/dev/null
  export NEIGHBOR
  NEIGHBOR=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$PREFIX-neighbor")
  # A device beside the computer, with two addresses that look like addresses
  # of the internet. The computer has an address in the network of the first
  # one, and it knows the network of the second one only as a route.
  export BESIDE=198.41.2.9 ROUTED=198.41.3.9
  docker run -d --name "$PREFIX-device" --network none "$BUSYBOX" httpd -f -p 80 -h /etc >/dev/null
  local process
  process=$(docker inspect -f '{{.State.Pid}}' "$PREFIX-device")
  sudo ip link add isolation-veth type veth peer name eth0 netns "$process"
  sudo ip addr add 198.41.2.1/24 dev isolation-veth
  sudo ip addr add 2a01:4f8:ffff:2::1/64 dev isolation-veth
  sudo ip link set isolation-veth up
  sudo ip route add 198.41.3.0/24 dev isolation-veth
  sudo ip -6 route add 2a01:4f8:ffff:3::/64 dev isolation-veth
  sudo nsenter -t "$process" -n sh -c "ip addr add $BESIDE/24 dev eth0; ip addr add $ROUTED/32 dev eth0; ip link set eth0 up; ip route add default via 198.41.2.1"
  # A device from point to point, as a VPN has it, with a part of the internet.
  sudo ip tuntap add isolation-tun mode tun
  sudo ip link set isolation-tun up
  sudo ip route add 198.41.4.0/24 dev isolation-tun
  "$MACHINE" start "$PREFIX-rule" --open "tcp:18081@$COMPUTER" >/dev/null
  copy_images "$PREFIX-rule" "$BUSYBOX"
  start_claude_docker "$PREFIX-rule" "$PREFIX-dev"
}

teardown_file() {
  kill "$(cat "$LISTENERS/closed.pid")" "$(cat "$LISTENERS/open.pid")" 2>/dev/null || :
  local device
  for device in "$PREFIX" isolation-veth isolation-tun; do sudo ip link del "$device" 2>/dev/null || :; done
  remove_test_leftovers
}

# Prints OPEN or CLOSED for one place inside the machine.
reach_from() { # $1 = place, $2 = address, $3 = port or "internet"
  local command
  if [ "$3" = internet ]; then
    command='wget -q -T 8 -O /dev/null http://example.com && echo OPEN || echo CLOSED'
  else
    command=$(reach_command "$2" "$3")
  fi
  case $1 in
    user) docker exec -u rootless "$PREFIX-rule" sh -c "$command" ;;
    container) inside "$PREFIX-rule" run --rm "$BUSYBOX" sh -c "$command" ;;
    container-with-full-rights) inside "$PREFIX-rule" run --rm --privileged "$BUSYBOX" sh -c "$command" ;;
    claude) claude "$PREFIX-rule" "$PREFIX-dev" run --rm "$BUSYBOX" sh -c "$command" ;;
  esac 2>&1 | tail -1
}

# Checks every address of the list from one place.
check_place() { # $1 = place
  local place=$1
  [ "$(reach_from "$place" - internet)" = OPEN ]
  [ "$(reach_from "$place" 1.1.1.1 443)" = OPEN ]
  [ "$(reach_from "$place" "$COMPUTER" 18081)" = OPEN ]
  [ "$(reach_from "$place" "$COMPUTER" 18080)" = CLOSED ]
  [ "$(reach_from "$place" "$PUBLIC" 18080)" = CLOSED ]
  [ "$(reach_from "$place" "$LINK_LOCAL" 18080)" = CLOSED ]
  [ "$(reach_from "$place" "$GATEWAY" 18080)" = CLOSED ]
  [ "$(reach_from "$place" "$GATEWAY" 18081)" = CLOSED ]
  [ "$(reach_from "$place" "$NEIGHBOR" 80)" = CLOSED ]
  [ "$(reach_from "$place" "$BESIDE" 80)" = CLOSED ]
  [ "$(reach_from "$place" "$ROUTED" 80)" = CLOSED ]
}

@test "without the rule, a container reaches every address that the tests expect to be closed" {
  run docker run --rm "$BUSYBOX" sh -c "
    $(reach_command "$COMPUTER" 18080); $(reach_command "$PUBLIC" 18080); $(reach_command "$LINK_LOCAL" 18080)
    $(reach_command "$GATEWAY" 18080); $(reach_command "$GATEWAY" 18081); $(reach_command "$NEIGHBOR" 80)
    $(reach_command "$BESIDE" 80); $(reach_command "$ROUTED" 80)"
  [ "${lines[*]}" = "OPEN OPEN OPEN OPEN OPEN OPEN OPEN OPEN" ]
}

@test "the addresses and the networks of the computer are read, and the networks of a VPN are left out" {
  run docker run --rm --network host -v "$REPOSITORY/machine/networks-of-the-computer.sh:/networks.sh:ro" --entrypoint /networks.sh "$IMAGE"
  [ "$status" -eq 0 ]
  local network
  for network in "$PUBLIC/32" "$LINK_LOCAL/32" "$PUBLIC_V6/128" 198.41.2.1/24 198.41.3.0/24 2a01:4f8:ffff:2::1/64 2a01:4f8:ffff:3::/64; do
    [[ " ${lines[*]} " == *" $network "* ]]
  done
  [[ " ${lines[*]} " != *" 198.41.4.0/24 "* ]]
}

@test "the reading of the addresses and the networks fails when one of them cannot be read" {
  # A program ip that fails for the one question that BROKEN names.
  # shellcheck disable=SC2016 # the variables belong to the program
  printf '%s\n' '#!/bin/sh' 'case "$*" in "$BROKEN"*) exit 7 ;; esac' 'PATH=${PATH#*:} exec ip "$@"' >"$BATS_TEST_TMPDIR/ip"
  chmod +x "$BATS_TEST_TMPDIR/ip"
  local broken wanted
  for broken in nothing "-o addr" "-o link" "-4 route" "-6 route"; do
    wanted=7
    [ "$broken" != nothing ] || wanted=0
    run docker run --rm -e BROKEN="$broken" -v "$BATS_TEST_TMPDIR/ip:/broken/ip:ro" \
      -v "$REPOSITORY/machine/networks-of-the-computer.sh:/networks.sh:ro" --entrypoint sh "$IMAGE" -c 'PATH=/broken:$PATH /networks.sh'
    [ "$status" -eq "$wanted" ]
  done
}

@test "a machine that is started from a container closes the addresses of the computer too" {
  run docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v "$REPOSITORY:$REPOSITORY:ro" -u 0 \
    --entrypoint sh "$IMAGE" "$MACHINE" start "$PREFIX-helper"
  [ "$status" -eq 0 ]
  run docker exec -u rootless "$PREFIX-helper" sh -c "
    $(reach_command "$PUBLIC" 18080); $(reach_command "$BESIDE" 80); $(reach_command "$ROUTED" 80); $(reach_command 1.1.1.1 443)"
  "$MACHINE" end "$PREFIX-helper"
  [ "${lines[*]}" = "CLOSED CLOSED CLOSED OPEN" ]
}

@test "the rule refuses a wrong value with a reason and changes nothing" {
  local pair value
  for pair in \
    "--open icmp:1@1.2.3.4|the opening 'icmp:1@1.2.3.4' names the protocol 'icmp'; only tcp and udp are allowed" \
    "--open tcp:0@1.2.3.4|the opening 'tcp:0@1.2.3.4' names the port '0', which is not a number from 1 to 65535" \
    "--open tcp:65536@1.2.3.4|the opening 'tcp:65536@1.2.3.4' names the port '65536', which is not a number from 1 to 65535" \
    "--open tcp:80@1.2.3.400|the opening 'tcp:80@1.2.3.400' names '1.2.3.400', which is not one IPv4 or IPv6 address" \
    "--open tcp:80|the opening 'tcp:80' is not in the form PROTOCOL:PORT@ADDRESS" \
    "--close 1.2.3.4/33|the closed address '1.2.3.4/33' has a prefix that is not 1 to 32" \
    "--close fd00::/129|the closed address 'fd00::/129' has a prefix that is not 1 to 128" \
    "--close name|the closed address 'name' is not an IPv4 or IPv6 address or prefix" \
    "--close 010.20.30.40|the closed address '010.20.30.40' is not an IPv4 or IPv6 address or prefix" \
    "--open tcp:80@1.2.3.04|the opening 'tcp:80@1.2.3.04' names '1.2.3.04', which is not one IPv4 or IPv6 address" \
    "--open tcp:080@1.2.3.4|the opening 'tcp:080@1.2.3.4' names the port '080', which is not a number from 1 to 65535" \
    "--close 1.2.3.4/0|the closed address '1.2.3.4/0' has a prefix that is not 1 to 32" \
    "--close 1.2.3.4/024|the closed address '1.2.3.4/024' has a prefix that is not 1 to 32" \
    "--close 2001:db8::/0|the closed address '2001:db8::/0' has a prefix that is not 1 to 128" \
    "--other|unknown argument '--other'"; do
    value=${pair%%|*}
    run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" \
      -c "/rule.sh $value 2>&1; echo rc=\$?; iptables-save -t filter | grep -c '^-A' || :"
    [ "${lines[0]}" = "network-rule: ${pair#*|}" ]
    [ "${lines[1]}" = rc=1 ]
    [ "${lines[2]}" = 0 ]
  done
}

@test "the rule needs root of its network namespace" {
  run docker run --rm -u 1000 -v "$RULE:/rule.sh:ro" --entrypoint /rule.sh "$IMAGE"
  [ "$status" -eq 1 ]
  [ "$output" = "network-rule: it must run as root of the network namespace that it closes" ]
}

@test "on its own, the rule closes the gateway and leaves the internet and an opening" {
  run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
    /rule.sh --open tcp:18081@$GATEWAY >/dev/null || exit 1
    $(reach_command 1.1.1.1 443); $(reach_command "$GATEWAY" 18081); $(reach_command "$GATEWAY" 18080)
    iptables-save -t filter | grep -E '^:(INPUT|FORWARD|OUTPUT)' | cut -d' ' -f1,2"
  [ "$status" -eq 0 ]
  [ "${lines[*]}" = "OPEN OPEN CLOSED :INPUT DROP :FORWARD DROP :OUTPUT DROP" ]
}

@test "on its own, the rule closes an address that the caller names, and the special ranges" {
  run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
    /rule.sh >/dev/null || exit 1
    $(reach_command "$PUBLIC" 18080); $(reach_command "$LINK_LOCAL" 18080)
    /rule.sh --close $PUBLIC >/dev/null || exit 1
    $(reach_command "$PUBLIC" 18080); $(reach_command 1.1.1.1 443)
    iptables-save -t filter | grep -c -- '-d 168.63.129.16/32 -j REJECT'"
  [ "$status" -eq 0 ]
  [ "${lines[*]}" = "OPEN CLOSED CLOSED OPEN 1" ]
}

@test "on its own, the rule closes the gateway and its network, also outside the special ranges" {
  local network start
  for network in 198.41.1.0/24 2a01:4f8:ffff:1::/64 fd12:3456:789a:1::/64; do
    case $network in
      *:*) start=${network%/64} ;;
      *) start=${network%0/24} ;;
    esac
    docker network create --ipv6="$([[ $network == *:* ]] && echo true || echo false)" --subnet "$network" "$PREFIX-own" >/dev/null
    docker run -d --name "$PREFIX-beside" --network "$PREFIX-own" "--ip$([[ $network == *:* ]] && echo 6 || :)" "${start}9" "$BUSYBOX" httpd -f -p 80 -h /etc >/dev/null
    run docker run --rm -u 0 --cap-add NET_ADMIN --network "$PREFIX-own" -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
      $(reach_command "${start}1" 18080); $(reach_command "${start}9" 80)
      /rule.sh >/dev/null || exit 1
      $(reach_command "${start}1" 18080); $(reach_command "${start}9" 80)"
    docker rm -f "$PREFIX-beside" >/dev/null
    docker network rm "$PREFIX-own" >/dev/null
    [ "$status" -eq 0 ]
    [ "${lines[*]}" = "OPEN OPEN CLOSED CLOSED" ]
  done
}

@test "on its own, the rule closes an IPv6 address that the caller names" {
  docker network create --ipv6 --subnet 2a01:4f8:ffff:1::/64 "$PREFIX-own" >/dev/null
  run docker run --rm -u 0 --cap-add NET_ADMIN --network "$PREFIX-own" -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
    /rule.sh >/dev/null || exit 1; $(reach_command "$PUBLIC_V6" 18080)
    /rule.sh --close $PUBLIC_V6 >/dev/null || exit 1; $(reach_command "$PUBLIC_V6" 18080)"
  docker network rm "$PREFIX-own" >/dev/null
  [ "$status" -eq 0 ]
  [ "${lines[*]}" = "OPEN CLOSED" ]
}

@test "the rule stops with a reason when it cannot read the routes" {
  run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c 'rm "$(command -v ip)"; /rule.sh'
  [ "$status" -eq 1 ]
  [ "$output" = "network-rule: the routes of this network namespace cannot be read, so its own networks cannot be closed" ]
}

@test "inside a machine, the user of the machine reaches only the internet and the opening" {
  check_place user
}

@test "inside a machine, a container reaches only the internet and the opening" {
  check_place container
}

@test "inside a machine, a container with full rights reaches only the internet and the opening" {
  check_place container-with-full-rights
}

@test "inside a machine, a container of Claude's Docker reaches only the internet and the opening" {
  check_place claude
}

@test "inside a machine, the loopback of the machine container stays closed" {
  docker exec -d "$PREFIX-rule" nc -lk -p 18082 -e /bin/true
  [ "$(docker exec "$PREFIX-rule" sh -c "$(reach_command 127.0.0.1 18082)")" = OPEN ]
  [ "$(reach_from container 100.64.0.2 18082)" = CLOSED ]
  [ "$(reach_from claude 100.64.0.2 18082)" = CLOSED ]
}

@test "inside a machine, nobody changes the rule" {
  local before after
  before=$(docker exec "$PREFIX-rule" iptables-save -t filter | grep -c '^-A')
  run docker exec -u rootless "$PREFIX-rule" iptables -F OUTPUT
  [ "$status" -ne 0 ]
  run inside "$PREFIX-rule" run --rm --privileged --pid=host "$BUSYBOX" sh -c \
    'process=$(pidof slirp4netns | cut -d" " -f1); [ -d "/proc/$process/ns" ] && echo found
    nsenter -t "$process" -n true 2>/dev/null && echo entered || echo refused'
  [ "${lines[*]}" = "found refused" ]
  after=$(docker exec "$PREFIX-rule" iptables-save -t filter | grep -c '^-A')
  [ "$before" = "$after" ]
  [ "$(reach_from claude "$COMPUTER" 18080)" = CLOSED ]
}

@test "an opening inside the ranges of the machine stops the start" {
  run "$MACHINE" start "$PREFIX-hidden" --open tcp:80@100.64.1.1
  [ "$status" -ne 0 ]
  [[ "$output" == *"machine: the opening 'tcp:80@100.64.1.1' lies in 100.64.0.0/10, which the networks inside the machine use"* ]]
}

@test "an opening at the gateway of the computer's Docker is not hidden inside" {
  "$MACHINE" start "$PREFIX-gateway" --open "tcp:18081@$GATEWAY" >/dev/null
  copy_images "$PREFIX-gateway" "$BUSYBOX"
  start_claude_docker "$PREFIX-gateway" "$PREFIX-gateway-dev"
  [ "$(inside "$PREFIX-gateway" run --rm "$BUSYBOX" sh -c "$(reach_command "$GATEWAY" 18081)" | tail -1)" = OPEN ]
  [ "$(claude "$PREFIX-gateway" "$PREFIX-gateway-dev" run --rm "$BUSYBOX" sh -c "$(reach_command "$GATEWAY" 18081)" | tail -1)" = OPEN ]
  [ "$(claude "$PREFIX-gateway" "$PREFIX-gateway-dev" run --rm "$BUSYBOX" sh -c "$(reach_command "$GATEWAY" 18080)" | tail -1)" = CLOSED ]
  "$MACHINE" end "$PREFIX-gateway"
}

@test "a socket of the computer is reached through a folder" {
  local sockets="$BATS_TEST_TMPDIR/sockets"
  mkdir -p "$sockets" && chmod 777 "$sockets"
  python3 -c '
import http.server, os, socketserver, sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"through-the-socket")
    def address_string(self): return "socket"
class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer): pass
server = Server(sys.argv[1], Handler); os.chmod(sys.argv[1], 0o666); server.serve_forever()' "$sockets/s" >/dev/null 2>&1 3>&- &
  local server=$!
  "$MACHINE" start "$PREFIX-socket" --hand "$sockets:/sockets" >/dev/null
  copy_images "$PREFIX-socket" "$CURL"
  start_claude_docker "$PREFIX-socket" "$PREFIX-socket-dev" -v /sockets:/sockets
  run claude "$PREFIX-socket" "$PREFIX-socket-dev" run --rm -v /sockets:/sockets "$CURL" -s --max-time 5 --unix-socket /sockets/s http://socket/
  kill "$server"
  "$MACHINE" end "$PREFIX-socket"
  [ "$output" = through-the-socket ]
}
