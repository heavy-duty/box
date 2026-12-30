#!/usr/bin/env bash
# box's host firewall (#330): the rules that keep boxes off this host, off private
# networks and off each other. Nothing else on the host does that, so without them
# Incus does not start (#327, its drop-in incus.service.d/box.conf).
#
# box-firewall.service runs this before Incus starts, and again for every restart
# of nftables. No rule needs the bridge or its address, so once is enough (#312).
# The rules go into one file, which nft takes as a whole or not at all: it replaces
# box's two tables in one step, and leaves the connections of the boxes alone.
# Incus loads that same file itself before each of its starts.
set -uo pipefail
RUN="${BOX_FIREWALL_RUN:-/run/box}"                    # settable for the tests
DROPIN_DIR="${BOX_FIREWALL_D:-/etc/box/firewall.d}"    # likewise

# /etc/box/firewall.d/*.conf (#279): a file per tool, each line 'tcp PORT' or 'udp
# PORT'. Prints those ports, each once. A file with any other line opens nothing and
# is named, and the others count: it never keeps the rules from loading.
dropins() {
  local f n line bad lines entries
  shopt -s nullglob
  for f in "$DROPIN_DIR"/*.conf; do
    if ! [ -f "$f" ] || ! mapfile -t lines <"$f"; then
      echo "box-firewall: $f: cannot be read, so its ports stay closed" >&2
      continue
    fi
    n=0; bad=""; entries=()
    for line in ${lines[@]+"${lines[@]}"}; do
      n=$((n + 1))
      line="${line%%#*}"
      read -r line <<<"${line//[[:space:]]/ }"
      [ -n "$line" ] || continue
      if [[ "$line" =~ ^(tcp|udp)\ +([1-9][0-9]{0,4})$ ]] && [ "${BASH_REMATCH[2]}" -le 65535 ]; then
        entries+=("${BASH_REMATCH[1]} ${BASH_REMATCH[2]}")
      else
        echo "box-firewall: $f:$n: not 'tcp PORT' or 'udp PORT' (1-65535): '$line' — this file's rules are skipped" >&2
        bad=1
      fi
    done
    [ -n "$bad" ] || [ "${#entries[@]}" -eq 0 ] || printf '%s\n' "${entries[@]}"
  done | awk '!seen[$0]++'
}

rules() {
  # Two boxes on one bridge are on one L2 segment: their frames are switched, not
  # routed, and only the bridge family sees them (#16). What a box sends to the
  # gateway or beyond it is not forwarded from port to port, so this drops nothing
  # else.
  #
  # input: at the bridge's own address, which the kernel looks up for each packet,
  # DNS, DHCP and the listed ports. No reply is accepted: the host opens no
  # connection to a box, and one that a box opened while these rules were gone must
  # not outlive their return (#312). The private ranges in forward stand before the
  # replies for the same reason.
  #
  # output: from this host into a box go replies and DHCP only.
  #
  # IPv6 is off on the bridge. Should somebody turn it on, it opens nothing.
  cat <<'EOF_RULES'
table bridge box
delete table bridge box
table bridge box {
  chain forward {
    type filter hook forward priority -200; policy accept;
    meta ibrname "boxnet" meta obrname "boxnet" drop
  }
}
table inet box
delete table inet box
table inet box {
  chain input {
    type filter hook input priority -5; policy accept;
    iifname != "boxnet" accept
    meta nfproto ipv6 drop
    fib daddr . iif type broadcast udp dport 67 accept
    fib daddr . iif type != local drop
    udp dport { 53, 67 } accept
    tcp dport 53 accept
EOF_RULES
  dropins | sed 's/\(.*\) \(.*\)/    \1 dport \2 accept/'
  cat <<'EOF_RULES'
    drop
  }
  chain forward {
    type filter hook forward priority -5; policy accept;
    iifname "boxnet" meta nfproto ipv6 drop
    iifname "boxnet" ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } drop
    oifname "boxnet" ct state established,related ct direction reply accept
    oifname "boxnet" drop
  }
  chain output {
    type filter hook output priority -5; policy accept;
    oifname != "boxnet" accept
    ct state established,related ct direction reply accept
    udp sport 67 udp dport 68 accept
    drop
  }
}
EOF_RULES
}

# Docker drops what it does not know in FORWARD. DOCKER-USER is where it lets others
# in, and it keeps what stands there. docker.service.d/box.conf runs this at each of its starts.
docker_rules() {
  local dir
  iptables -w -n -L DOCKER-USER >/dev/null 2>&1 || return 0
  for dir in -i -o; do
    iptables -w -C DOCKER-USER "$dir" boxnet -j ACCEPT 2>/dev/null ||
      iptables -w -I DOCKER-USER "$dir" boxnet -j ACCEPT || return 1
  done
}

load() {
  local new="$RUN/firewall.nft.$$"
  mkdir -p "$RUN" || return 1
  if rules >"$new" && nft -c -f "$new" && mv "$new" "$RUN/firewall.nft" && nft -f "$RUN/firewall.nft"; then
    return 0
  fi
  rm -f "$new"
  # A flush may be why this runs: boxes that are up need the last good rules.
  if [ -e "$RUN/firewall.nft" ] && nft -f "$RUN/firewall.nft"; then
    echo "box-firewall: the new rules did not load. The last good ones are in place" >&2
  else
    echo "box-firewall: box's rules did not load, so Incus starts no box until they do" >&2
  fi
  return 1
}

# --supports is what tools ask for before they write a drop-in (#279).
case "$*" in
  "") load ;;
  "--supports dropins") echo dropins ;;
  "--supports "*|--supports) exit 1 ;;
  --list-dropins) dropins ;;
  --print) rules ;;
  --docker) docker_rules ;;
  *) echo "usage: box-firewall [--supports dropins | --list-dropins | --print | --docker]" >&2; exit 2 ;;
esac
