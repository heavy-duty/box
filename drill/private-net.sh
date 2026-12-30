# shellcheck shell=bash
# Sourced by drill.sh and multiuser.sh, for "a box reaches no private
# address": a network behind this host, with a listener in a namespace of its own. A box
# would reach it over the host, as it would the host's LAN. An address where nothing
# answers says nothing about the firewall (#355).

PRIVATE=172.31.255.254
private_net_on() {
  { sudo ip netns add boxdrill && sudo ip link add boxdrill0 type veth peer name eth0 netns boxdrill &&
    sudo ip addr add 172.31.255.253/30 dev boxdrill0 && sudo ip link set boxdrill0 up &&
    sudo ip -n boxdrill addr add "$PRIVATE/30" dev eth0 && sudo ip -n boxdrill link set eth0 up &&
    sudo ip -n boxdrill route add default via 172.31.255.253; } || return 1
  sudo ip netns exec boxdrill timeout 300 python3 -m http.server 80 --directory /usr/share/box >/dev/null 2>&1 &
  curl -s -m 5 --retry 10 --retry-connrefused --retry-delay 1 -o /dev/null "http://$PRIVATE"
}
private_net_off() {   # its listener too
  # shellcheck disable=SC2046  # one word a process
  sudo kill $(sudo ip netns pids boxdrill 2>/dev/null) 2>/dev/null || true
  sudo ip link delete boxdrill0 2>/dev/null || true
  sudo ip netns delete boxdrill 2>/dev/null || true
}
