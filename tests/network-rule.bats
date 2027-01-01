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
  "$MACHINE" start "$PREFIX-rule" --open "tcp:18081@$COMPUTER" >/dev/null
  copy_images "$PREFIX-rule" "$BUSYBOX"
  start_claude_docker "$PREFIX-rule" "$PREFIX-dev"
}

teardown_file() {
  kill "$(cat "$LISTENERS/closed.pid")" "$(cat "$LISTENERS/open.pid")" 2>/dev/null || :
  sudo ip link del "$PREFIX" 2>/dev/null || :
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
}

@test "without the rule, a container reaches every address that the tests expect to be closed" {
  run docker run --rm "$BUSYBOX" sh -c "
    $(reach_command "$COMPUTER" 18080); $(reach_command "$PUBLIC" 18080); $(reach_command "$LINK_LOCAL" 18080)
    $(reach_command "$GATEWAY" 18080); $(reach_command "$GATEWAY" 18081); $(reach_command "$NEIGHBOR" 80)"
  [ "${lines[*]}" = "OPEN OPEN OPEN OPEN OPEN OPEN" ]
}

@test "the rule refuses a wrong value and changes nothing" {
  local value
  for value in "--open icmp:1@1.2.3.4" "--open tcp:0@1.2.3.4" "--open tcp:65536@1.2.3.4" \
    "--open tcp:80@1.2.3.400" "--open tcp:80" "--close 1.2.3.4/33" "--close fd00::/129" \
    "--close name" "--close 010.20.30.40" "--open tcp:80@1.2.3.04" "--open tcp:080@1.2.3.4" \
    "--close 1.2.3.4/0" "--close 1.2.3.4/024" "--close 2001:db8::/0" "--other"; do
    # shellcheck disable=SC2086 # the value holds the option and its value
    run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" \
      -c "/rule.sh $value 2>&1; echo rc=\$?; iptables-save -t filter | grep -c '^-A' || :"
    [ "${lines[0]#network-rule: }" != "${lines[0]}" ]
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
  docker network create --subnet 198.41.1.0/24 "$PREFIX-v4" >/dev/null
  docker run -d --name "$PREFIX-beside" --network "$PREFIX-v4" --ip 198.41.1.9 "$BUSYBOX" httpd -f -p 80 -h /etc >/dev/null
  run docker run --rm -u 0 --cap-add NET_ADMIN --network "$PREFIX-v4" -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
    $(reach_command 198.41.1.1 18080); $(reach_command 198.41.1.9 80)
    /rule.sh >/dev/null || exit 1
    $(reach_command 198.41.1.1 18080); $(reach_command 198.41.1.9 80)"
  docker rm -f "$PREFIX-beside" >/dev/null
  docker network rm "$PREFIX-v4" >/dev/null
  [ "$status" -eq 0 ]
  [ "${lines[*]}" = "OPEN OPEN CLOSED CLOSED" ]
}

@test "the rule stops with a reason when it cannot read the routes" {
  run docker run --rm -u 0 --cap-add NET_ADMIN -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c 'rm "$(command -v ip)"; /rule.sh'
  [ "$status" -eq 1 ]
  [ "$output" = "network-rule: the routes of this network namespace cannot be read, so its own networks cannot be closed" ]
}

@test "on its own, the rule closes the IPv6 gateway and its network" {
  local network
  for network in 2a01:4f8:ffff:1::/64 fd12:3456:789a:1::/64; do
    docker network create --ipv6 --subnet "$network" "$PREFIX-v6" >/dev/null
    local gateway=${network%/64}1
    [ "$(docker run --rm --network "$PREFIX-v6" "$BUSYBOX" sh -c "$(reach_command "$gateway" 18080)" | tail -1)" = OPEN ]
    run docker run --rm -u 0 --cap-add NET_ADMIN --network "$PREFIX-v6" -v "$RULE:/rule.sh:ro" --entrypoint sh "$IMAGE" -c "
      /rule.sh >/dev/null || exit 1; $(reach_command "$gateway" 18080); $(reach_command "${network%/64}99" 18080)"
    docker network rm "$PREFIX-v6" >/dev/null
    [ "$status" -eq 0 ]
    [ "${lines[*]}" = "CLOSED CLOSED" ]
  done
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
