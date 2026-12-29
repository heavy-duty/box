# shellcheck shell=bash
# Sourced by setup-host.sh and drill/doctor.sh.
#
# A change of a network, tried again while the old DNS service still holds the
# address (#314). Each one makes Incus stop the bridge's dnsmasq and start a new one
# at once; now and then the old socket is not free yet, the new one exits, and Incus
# puts the old settings back. A second later it works. dnsmasq says why in the
# daemon's language, so this goes by Incus's own words, which are never translated.
# Four more tries at most; any other error fails here at once.
# Incus clears the network's firewall rules before it starts dnsmasq and loads them
# after, so a change that ends this way can leave the bridge without them.
network_try() {   # network_try <network> <command...>, stdin from $network_input
  local net="$1" try err; shift
  for try in 1 2 3 4 5; do
    if err="$("$@" 2>&1 <<<"${network_input:-}")"; then return 0; fi
    case "$err" in
      *"The DNS and DHCP service exited prematurely"*) ;;
      *) printf '%s\n' "$err" >&2; return 1 ;;
    esac
    [ "$try" -lt 5 ] || break
    echo "$net: its DNS service did not start, trying again ($try of 4)" >&2
    sleep 1
  done
  printf '%s\n' "$err" >&2
  echo "$net: its NAT rules may be missing until this succeeds: run it again" >&2
  return 1
}
network_set() { network_try "$1" incus network set "$@"; }   # network_set <network> <key=value...>
# The servers in the raw.dnsmasq on stdin. dnsmasq allows spaces around the '=', and a
# comment behind the value.
dns_servers() { sed -nE 's/^[[:space:]]*server[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p'; }
