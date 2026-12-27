# shellcheck shell=bash
# Sourced by setup-host.sh and drill/doctor.sh.
#
# 'incus network set', tried again while the old DNS service still holds the
# address (#314). Each set makes Incus stop the bridge's dnsmasq and start a new
# one at once; now and then the old socket is not free yet, the new one exits,
# and Incus puts the old settings back. A second later it works. dnsmasq says why
# in the daemon's language, so this goes by Incus's own words, which are never
# translated. Four more tries at most; any other error fails here at once.
# Incus clears the network's firewall rules before it starts dnsmasq and loads
# them after, so a set that ends this way can leave the bridge without them.
network_set() {   # network_set <network> <key=value...>
  local try err
  for try in 1 2 3 4 5; do
    if err="$(incus network set "$@" 2>&1)"; then return 0; fi
    case "$err" in
      *"The DNS and DHCP service exited prematurely"*) ;;
      *) printf '%s\n' "$err" >&2; return 1 ;;
    esac
    [ "$try" -lt 5 ] || break
    echo "$1: its DNS service did not start, trying again ($try of 4)" >&2
    sleep 1
  done
  printf '%s\n' "$err" >&2
  echo "$1: its NAT and ACL rules may be missing until this succeeds: run it again" >&2
  return 1
}
