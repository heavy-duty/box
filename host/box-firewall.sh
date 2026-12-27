#!/usr/bin/env bash
# Apply the box host-firewall rules. Idempotent; runs as root.
# Invoked by setup-host.sh at install time and twice at every boot: by
# box-firewall-early.service before Incus starts, and by box-firewall.service
# after it, when the bridge has its address (#312). (UFW rules persist on their
# own; the nft fallback table and Docker's DOCKER-USER rules are runtime-only
# and need re-applying.)
# NOT -e: a part that fails must not keep the parts after it out (#312). Every
# failed command sets the exit status instead, so the unit still says it.
set -uo pipefail
failed=0
trap 'failed=1' ERR

NET=boxnet

# --- Drop-ins: /etc/box/firewall.d/*.conf (#279) ------------------------------
# The one extension point a tool has into this firewall: a file per tool, each
# non-comment line `tcp PORT` or `udp PORT`, and every listed port is accepted
# from boxnet to the GATEWAY address only, before the final drop. Re-read on
# every run (boot, setup-host, `systemctl restart box-firewall`), so editing a
# file and restarting the service is the whole procedure. A malformed line
# fails its FILE closed — that file contributes nothing, the others still
# apply — and is reported as file:line. Never fails open. BOX_FIREWALL_D moves
# the directory for tests only.
DROPIN_DIR="${BOX_FIREWALL_D:-/etc/box/firewall.d}"
DROPINS=()   # "proto port", de-duplicated, in file order
read_dropins() {
  local f n line bad entries e
  DROPINS=()
  [ -d "$DROPIN_DIR" ] || return 0
  for f in "$DROPIN_DIR"/*.conf; do
    [ -f "$f" ] || continue
    n=0; bad=0; entries=()
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n + 1))
      line="${line%%#*}"
      line="$(printf '%s' "$line" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
      [ -n "$line" ] || continue
      if [[ "$line" =~ ^(tcp|udp)\ ([1-9][0-9]{0,4})$ ]] && [ "${BASH_REMATCH[2]}" -le 65535 ]; then
        entries+=("${BASH_REMATCH[1]} ${BASH_REMATCH[2]}")
      else
        echo "box-firewall: $f:$n: not 'tcp PORT' or 'udp PORT' (1-65535): '$line' — this file's rules are skipped" >&2
        bad=1
      fi
    done <"$f"
    [ "$bad" -eq 0 ] || continue
    for e in "${entries[@]+"${entries[@]}"}"; do
      case " ${DROPINS[*]+"${DROPINS[*]/ /:}"} " in *" ${e/ /:} "*) continue ;; esac
      DROPINS+=("$e")
    done
  done
}

# The stable detection signal tools key on (heavy-duty/gig asked for one on
# #279), and a read-only listing for 'box doctor'. Neither touches a rule.
case "${1:-}" in
  --supports)
    [ "${2:-}" = dropins ] && { echo dropins; exit 0; }
    exit 1 ;;
  --list-dropins)
    read_dropins
    for e in "${DROPINS[@]+"${DROPINS[@]}"}"; do echo "$e"; done
    exit 0 ;;
  "") ;;
  *) echo "usage: box-firewall [--supports dropins | --list-dropins]" >&2; exit 2 ;;
esac

# One run at a time (#312): with two units and 'systemctl restart', two can
# overlap, and the UFW half reads rule numbers and then deletes by them. In /run
# itself, where only root can make a file. BOX_FIREWALL_LOCK moves it for tests
# only. Root's alone (0600, from its creation), as nobody else has a use for it.
# A run that cannot get its turn changes nothing and fails.
mask="$(umask)"; umask 077
exec 9>"${BOX_FIREWALL_LOCK:-/run/box-firewall.lock}" || exit 1
umask "$mask"
flock -w 60 9 || { echo "box-firewall: another run has held the lock for 60 seconds — nothing was changed" >&2; exit 1; }
# --- Sibling isolation: a box must not reach another box --------------------
#
# This is the ONE rule that makes "isolated even from each other" true, and it
# is not the one anyone expected. The Incus ACL drops egress to 10.0.0.0/8, and
# boxnet's 10.88.0.0/24 sits inside it — so on paper box→box was already
# blocked twice over (the ingress default is drop as well). It was not: a live
# probe found box A's SYN arriving at box B and B answering with a RST.
#
# Why: two boxes on one bridge are on the same L2 segment. Their frames are
# SWITCHED between bridge ports, never routed — so they never traverse the
# netfilter path where an L3 ACL lives. The ACL is not wrong, it simply never
# sees this traffic.
#
# The bridge family DOES see it. Its forward hook fires exactly when a frame is
# passed from one bridge port to another — which, on boxnet, means box→box
# and nothing else: frames addressed to the gateway are delivered locally (the
# INPUT hook), and so is anything being routed out to the internet. So dropping
# every forwarded frame on this bridge isolates the boxes from one another and
# costs them nothing else. DHCP and ARP still work: they are broadcast, and the
# local delivery to dnsmasq happens on INPUT, not FORWARD.
#
# First of all the parts, so that no other one can keep it out, and replaced in
# one transaction on every run rather than skipped when the table exists (#312).
nft -f - <<NFT
add table bridge box
add chain bridge box forward { type filter hook forward priority -200 ; policy accept ; }
flush chain bridge box forward
add rule bridge box forward meta ibrname $NET meta obrname $NET drop
NFT

read_dropins
# The gateway is read off the live bridge, not hardcoded: the subnet is an
# input now (BOX_SUBNET, setup-host.sh — #80), and a bridge moved off a
# colliding subnet must keep its firewall. setup-host runs us after the
# bridge exists, so the live read is the truth at install time. At boot the
# bridge may not be addressed yet — then GW is EMPTY and the UFW carve-out
# below is left alone rather than built for a guessed gateway: the old
# GW=10.88.0.1 fallback was wrong on every BOX_SUBNET host that hit the
# no-bridge window, a latent DNS drop (#86 review). Failing closed costs
# nothing: UFW rules persist across boots on their own, and nothing else in
# this script needs the gateway (the nft carve-out is interface-scoped).
# ('|| true': under pipefail an absent bridge would kill the script here.)
GW="$(ip -4 -o addr show dev "$NET" 2>/dev/null | awk '{ split($4, a, "/"); print a[1]; exit }' || true)"

# Read `ufw status` ONCE, into a variable, instead of piping it at a matcher.
# The pipe it replaces — `ufw status | grep -q "Status: active"` — was a latent
# branch-flipper, and the branch it flips is the whole firewall. "Status:
# active" is the FIRST line ufw prints, so `grep -q` matches it and exits
# immediately, closing the read end while ufw is still writing the rest of the
# table; ufw then dies of SIGPIPE (141). `grep` reported 0, but under the
# `set -o pipefail` at the top of this file the PIPELINE reports 141, so the
# `if` reads false and a host with UFW plainly active takes the no-UFW branch
# below — installing the nft fallback table and never building the DNS
# carve-out its persisted rules are counting on. It is a pure scheduling race
# between two processes, which is the worst possible property for a decision
# this load-bearing: measured at ~2% per invocation under test/cli.sh's shims
# (#102, where it surfaced as an intermittent four-assertions-red test and got
# read as flakiness for exactly as long as it was cheaper to re-run than to
# diagnose). Real ufw is a Python program with a slower, longer write than the
# shim's single printf, so there is no reason to think production is safer.
# A variable has no reader that can exit early, so the race cannot exist.
# The capture doubles as the snapshot the converge loop below reads, so the
# branch decision and the stale-rule scan are made against the same text
# rather than two reads that could disagree across an intervening change.
# ('|| true': ufw exits non-zero when it cannot read its config, and under
# pipefail+errexit that would kill the script instead of falling through to
# the nft branch, which is the correct answer for "ufw is not usable here".)
UFW_STATUS=""
if command -v ufw >/dev/null; then
  UFW_STATUS="$(ufw status 2>/dev/null || true)"
fi

if [[ "$UFW_STATUS" == *"Status: active"* ]]; then
  if [ -z "$GW" ]; then
    echo "box-firewall: $NET has no address yet — UFW DNS carve-out left as-is (no rule beats a wrong one; the persisted rules survive boots, and setup-host or a service restart converges them once the bridge is addressed)" >&2
  else
    # Converge, don't create-once (the ACL's own #86 lesson, applied to UFW):
    # gating this block on "a DENY on boxnet exists" pinned every host to the
    # gateway of the FIRST run — a bridge remapped off a colliding subnet
    # (#80's escape hatch) kept its stale 'allow … to <old-gw> port 53' and
    # never gained the live gateway's, so box→gateway DNS died at our own
    # deny while every config looked right. Drop the DNS allows aimed
    # anywhere else, then ensure the live set: ufw skips a rule that already
    # exists, so the re-run is a no-op and a fresh host gets exactly the
    # rules it always did.
    # Scanned off the same $UFW_STATUS snapshot the branch was decided from —
    # see the capture above for why this is not a second `ufw status` call.
    for stale in $(printf '%s\n' "$UFW_STATUS" | awk -v net="$NET" -v gw="$GW" '
        $2 ~ /^53\// && $3 == "on" && $4 == net && $1 != gw { print $1 }' | sort -u); do
      ufw delete allow in on "$NET" to "$stale" port 53 proto tcp || true
      ufw delete allow in on "$NET" to "$stale" port 53 proto udp || true
    done
    ufw insert 1 deny in on "$NET"
    # Drop-in ports (#279), tagged with a comment so a later run can tell its
    # own rules from an operator's: any tagged rule no longer listed — or aimed
    # at an old gateway — is deleted, highest number first so the numbering
    # holds, and the live set is inserted above the deny.
    # Captured first, never piped: the same SIGPIPE race the status read above
    # documents (#102) applies to any multi-line writer feeding a reader.
    ufw_numbered="$(ufw status numbered 2>/dev/null || true)"
    stale_nums="$(printf '%s\n' "$ufw_numbered" | awk -v net="$NET" -v gw="$GW" -v want=" ${DROPINS[*]+"${DROPINS[*]/ /:}"} " '
        /# box-firewall\.d/ {
          n = $0; sub(/^\[ */, "", n); sub(/\].*/, "", n)
          split($0, f, /\] */); split(f[2], w, /[ \t]+/)
          to = w[1]; split(w[2], pp, "/")
          key = pp[2] ":" pp[1]
          if (to != gw || index(want, " " key " ") == 0) print n
        }' | sort -rn)"
    for num in $stale_nums; do ufw --force delete "$num" || true; done
    for e in "${DROPINS[@]+"${DROPINS[@]}"}"; do
      ufw insert 1 allow in on "$NET" to "$GW" port "${e#* }" proto "${e% *}" comment 'box-firewall.d'
    done
    ufw insert 1 allow in on "$NET" to "$GW" port 53 proto tcp
    ufw insert 1 allow in on "$NET" to "$GW" port 53 proto udp
    ufw insert 1 allow in on "$NET" to any port 67 proto udp
    ufw route allow in on "$NET"
    # UFW holds the host's side now. A run from before it was turned on left the
    # chain below, whose drop would keep every later drop-in port shut (#312).
    # Added first, because deleting a chain that is not there is an error.
    nft -f - <<NFT
add table inet box
add chain inet box input
flush chain inet box input
delete chain inet box input
NFT
  fi
else
  # No UFW: protect the host's own sockets with a dedicated nft table.
  # Flush + rebuild rather than skip-if-present: a guard that only checks
  # existence pins every host to the rule set of the release that FIRST ran
  # here, and an upgraded rule never lands. 'add chain' with the same spec is
  # a no-op, so this converges.
  #
  # The established,related accept is load-bearing for 'box expose' (#55): the
  # door's traffic reaches the box masqueraded as the gateway, so the box's
  # REPLY arrives here as input on boxnet — a stateless drop eats it and the
  # door times out (drill-found). Boxes still cannot INITIATE toward the host:
  # a box-originated SYN is a NEW flow, and NEW is what the drop is for.
  # (UFW hosts get the same semantics from ufw's built-in RELATED,ESTABLISHED
  # accept in before.rules — this branch must match it.)
  #
  # ONE TRANSACTION (#312): 'nft -f' applies all of it or none, so a reload
  # goes from the old rules to the new ones, and a load that fails leaves the
  # rules that were there.
  input_rules="add table inet box
add chain inet box input { type filter hook input priority -5 ; }
flush chain inet box input
add rule inet box input iifname $NET ct state established,related accept
add rule inet box input iifname $NET udp dport { 53, 67 } accept
add rule inet box input iifname $NET tcp dport 53 accept"
  # Drop-in ports (#279): to the gateway address only, so the host's other
  # addresses on the same port stay dropped. With no gateway yet (the boot
  # window above) they are left out — closed, not guessed — and the next run
  # once the bridge is addressed adds them.
  if [ "${#DROPINS[@]}" -gt 0 ]; then
    if [ -n "$GW" ]; then
      for e in "${DROPINS[@]}"; do
        input_rules+="
add rule inet box input iifname $NET ip daddr $GW ${e% *} dport ${e#* } accept"
      done
    else
      echo "box-firewall: $NET has no address yet — drop-in ports left closed until the next run" >&2
    fi
  fi
  input_rules+="
add rule inet box input iifname $NET drop"
  nft -f - <<<"$input_rules"
fi

# --- The loopback door's missing half (box expose, #55) ----------------------
#
# 'box expose' publishes a box port on the host's 127.0.0.1 via an Incus
# NAT-mode proxy device. Incus installs the DNAT (prerouting + output hooks)
# and NOTHING else — its only SNAT is a hairpin rule for the box reaching its
# own exposure. A host-local `curl 127.0.0.1:<hport>` is therefore DNAT'd
# toward the box and then dies twice:
#   · the kernel refuses to route a loopback-SOURCED packet out a
#     non-loopback interface (a martian) unless route_localnet is set on the
#     egress bridge;
#   · even then, the box would reply to 127.0.0.1 — its OWN loopback —
#     unless the source is rewritten to something it can answer.
# This is exactly the plumbing Docker installs on docker0 to make
# `-p 127.0.0.1:x:y` work: route_localnet=1 on the bridge, plus a masquerade
# of loopback-sourced traffic leaving it (the box then sees the gateway and
# replies through it). Scoped to boxnet only, never 'all'.
#
# route_localnet's known risk — it makes 127/8 a routable DESTINATION on the
# interface, so a box could aim frames at the host's loopback services — is
# covered by the ingress stance above: everything arriving on boxnet at the
# host is dropped except DNS/DHCP (UFW 'deny in' or the inet-box input chain),
# and that drop fires regardless of the destination address.
if [ -e "/proc/sys/net/ipv4/conf/$NET/route_localnet" ]; then
  sysctl -qw "net.ipv4.conf.$NET.route_localnet=1"
else
  echo "box-firewall: $NET does not exist yet — route_localnet not set; expose's loopback door stays dead until this script runs again" >&2
fi
nft -f - <<NFT
add table inet box
add chain inet box expose-snat { type nat hook postrouting priority 110 ; }
flush chain inet box expose-snat
add rule inet box expose-snat oifname $NET ip saddr 127.0.0.0/8 masquerade
NFT

# Docker rewrites FORWARD policy to DROP; DOCKER-USER is its escape hatch.
if command -v docker >/dev/null && iptables -L DOCKER-USER -n >/dev/null 2>&1; then
  iptables -C DOCKER-USER -i "$NET" -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER -i "$NET" -j ACCEPT
  iptables -C DOCKER-USER -o "$NET" -j ACCEPT 2>/dev/null || iptables -I DOCKER-USER -o "$NET" -j ACCEPT
fi

# Incus's rules are its own to load, and it does so only when it starts: what
# removed every rule on the host (a restart of nftables does) took NAT and the
# box-isolate ACL too (#312). Said here, and by 'box doctor'.
if [ -n "$GW" ] && ! nft list chain inet incus "acl.$NET" >/dev/null 2>&1; then
  echo "box-firewall: WARNING: Incus's own rules for $NET (NAT and the box-isolate ACL) are missing. Put them back: sudo systemctl restart incus" >&2
fi

[ "$failed" -eq 0 ] || echo "box-firewall: a part of the rules could not be applied (see above); the other parts were" >&2
exit "$failed"
