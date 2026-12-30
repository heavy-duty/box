#!/usr/bin/env bash
# doctor.sh — is this host fit to mint boxes (and to drill), and if not, what
# is wrong? Users reach it as 'box doctor'; the drill runs it directly.
#
#   bash drill/doctor.sh          # report
#   bash drill/doctor.sh --fix    # report, then restore what is missing
#
# --fix has two halves because a host goes wrong in two ways.
#
#   · A RUN LEFT THINGS BEHIND. An aborted drill leaves its boxes (drill,
#     clone, archive, peer, twin, payroll, cbprobe, cbcopy, cbnotours,
#     cbopen, cbcut), and an
#     interrupted multiuser.sh leaves its rehearsal users and their projects.
#     This names them and how to remove them. It deletes no instance: a box
#     with a name of the drill's may be somebody's work (#312).
#   · THE HOST IS MISSING SHIPPED STACK PIECES. boxnet's DNS settings, box's firewall,
#     security.port_isolation on the NIC, a dnsmasq actually serving boxnet.
#     Their ABSENCE is the fault, never their presence, and --fix puts them
#     back.
#
# Either way the host mints boxes on a broken network, and that is not a
# hypothetical. It is how a box came up with no DNS at all
# ("Temporary failure resolving deb.debian.org" in cloud-init), and how a false
# design veto against #16 got posted from a poisoned baseline. A verdict
# measured on a broken baseline is not a verdict, which is why this file exists.
#
# This script is the answer to "what state is the host actually in?" — the
# question that kept getting answered by hand.
#
# ok/no/inf/head_ all return 0, so the 'A && ok "…" || no "…"' idiom this file
# is built on cannot hit the C-may-run-when-A-is-true trap SC2015 warns about
# (same reasoning as drill.sh's ok/no).
# shellcheck disable=SC2015
set -u

FIX=0; PIN=0
case "${1:-}" in
  --fix)     FIX=1 ;;
  --pin-dns) PIN=1 ;;
  "")        ;;
  *) echo "usage: box doctor [--fix | --pin-dns]"; exit 2 ;;
esac

# shellcheck source=SCRIPTDIR/../host/disk.sh
. "$(dirname "$0")/../host/disk.sh"
# shellcheck source=SCRIPTDIR/../host/user-socket.sh
. "$(dirname "$0")/../host/user-socket.sh"
# shellcheck source=SCRIPTDIR/interrupt.sh
. "$(dirname "$0")/interrupt.sh"
# shellcheck source=SCRIPTDIR/ask-dns.sh
. "$(dirname "$0")/ask-dns.sh"

bad=0
# Colour resolved once, and dropped for NO_COLOR (set, any value, per the
# convention) or a stdout that is not a terminal (#152). A doctor report is
# pasted into an issue at least as often as it is read on a terminal, and
# escape codes in that paste are noise nobody asked for.
if [ -n "${NO_COLOR+x}" ] || [ ! -t 1 ]; then
  C_G=''; C_R=''; C_B=''; C_0=''
else
  C_G=$'\033[32m'; C_R=$'\033[31m'; C_B=$'\033[1m'; C_0=$'\033[0m'
fi
ok()   { printf '  %sOK%s    %s\n' "$C_G" "$C_0" "$*"; }
no()   { printf '  %sDIRTY%s %s\n' "$C_R" "$C_0" "$*"; bad=$((bad + 1)); }
inf()  { printf '        %s\n' "$*"; }
head_() { printf '\n%s%s%s\n' "$C_B" "$*" "$C_0"; }

# What --fix will NOT touch, and why. A key the tool refuses to change is a
# STATED refusal, never a silent pass — the same rule the drill's probe floor
# and 'drill-recorded' hold: a check that cannot act says so. The verdict has
# to be reachable, and it was not: a report saying "3 problem(s) — run
# box doctor --fix" where --fix could only reach one sent the operator round a
# loop this tool already knew the end of (#227). Every refusal registers here
# in BOTH modes — whether --fix can reach a key is a property of the host's
# state, not of the flag — and the verdict names each one.
HELD=""
hold() { HELD="$HELD${HELD:+$'\n'}$*"; inf "--fix cannot reach this: $*"; }

# --- The #80 signature: a nested box stack squatting on the gateway ---------
# setup-host run INSIDE a box builds a nested boxnet on the guest's own uplink
# subnet. The measured mechanism, and the two lines this function reads for:
# hold your own gateway's address and the kernel's local table eats packets
# meant for the real gateway (DNS, unicast DHCP renewals); carry two connected
# routes for the uplink subnet and whichever link last has carrier wins — a
# nested bridge gaining carrier blackholes egress instantly. Pure text in,
# findings out (one per line, silence is clean), so test/cli.sh drives it
# against synthetic route tables and the guest probe can feed it routes read
# INSIDE a box. Inputs: `ip -4 route show` and `ip -4 -o addr show` output.
gw_squat_signature() {
  local routes="$1" addrs="$2" gw updev
  gw="$(printf '%s\n' "$routes" | awk '$1 == "default" { for (i = 1; i < NF; i++) if ($i == "via") { print $(i+1); exit } }')"
  updev="$(printf '%s\n' "$routes" | awk '$1 == "default" { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i+1); exit } }')"
  [ -n "$gw" ] || return 0    # no default route: nothing to squat on
  printf '%s\n' "$addrs" | awk -v gw="$gw" '
    { split($4, a, "/")
      if (a[1] == gw) { print "the default gateway " gw " is held as a LOCAL address (on " $2 ") — the kernel delivers packets meant for the gateway to this machine itself"; exit } }'
  printf '%s\n' "$routes" | awk -v updev="$updev" '
    / proto kernel / && $2 == "dev" {
      cnt[$1]++; devs[$1] = devs[$1] (devs[$1] ? ", " : "") $3
      if ($3 == updev) up = $1
    }
    END { if (up != "" && cnt[up] > 1)
      print "duplicate connected routes for the uplink subnet " up " (" devs[up] ") — whichever link last gains carrier wins, and a nested bridge with carrier blackholes egress" }'
}

# The first running box on boxnet, as "<name> <address>".
running_box() {   # running_box <gateway> [<incus list option or filter>...]
  local pfx="${1%.*}."; shift
  incus list "$@" user.box=1 status=running --format csv --columns n4 2>/dev/null </dev/null | tr -d '"' |
    awk -F, -v p="$pfx" 'NF > 1 { n = $1; sub(/^[^,]*,/, "") } index($0, p) == 1 { split($0, a, " "); print n, a[1]; exit }'
}

# --- UFW: box's two rules in it ---------------------------------------------
# A UFW that is on drops what it does not know. setup-host gives it two rules, and a
# 'ufw reset' takes them, as does a UFW that was installed later (#312). Pure text in
# (`ufw status verbose` output), findings out (one per line, silence is agreement) —
# the gw_squat_signature seam, so test/cli.sh drives it against canned tables.
ufw_findings() {
  local status="$1"
  if ! grep -qE '^Default: .*allow \(routed\)' <<<"$status" \
     && ! grep -qE '^Anywhere +ALLOW FWD +Anywhere on boxnet( |$)' <<<"$status"; then
    echo "UFW is active and has no rule that lets boxes out — they have no internet"
  fi
  if ! grep -q '^Default: allow (incoming)' <<<"$status" \
     && ! grep -qE '^Anywhere on boxnet +ALLOW IN +Anywhere( |$)' <<<"$status"; then
    echo "UFW is active and has no rule for what boxes send to the gateway — no DNS, no DHCP, no firewall.d port"
  fi
}

# --- A firewall of the admin's own (#362) --------------------------------------
# A packet has to pass every chain of its hook, so box's rules cannot open what another
# chain drops. These are the chains that drop what they do not know, and do not name boxnet:
# '<family> <table> <chain>' a line, from 'nft list ruleset' on stdin. Not those of UFW and
# Docker, which get box's rules from box. Whether one is why something fails, a caller has to
# see first: a rule may let boxes through without naming their bridge.
closed_chains() {   # closed_chains input|forward
  awk -v hook="$1" '
    /^table /    { fam = $2; tab = $3 }
    /^\tchain /  { chain = $2; drops = here = known = in_ = out = est = 0; last = "" }
    /^\t\t/ {
      if ($0 ~ "type filter hook " hook " ") { here = 1; if (/policy drop;/) drops = 1; next }
      last = $0
      if (/(ufw|DOCKER)-/) known = 1
      if (/iif(name)? .*"boxnet"/) in_ = 1
      if (/oif(name)? .*"boxnet"/) out = 1
      if (/established/) est = 1
    }
    /^\t}/ {
      gsub(/counter packets [0-9]+ bytes [0-9]+ |log (prefix "[^"]*" )?/, "", last)
      if (last ~ /^\t\t(drop|reject( with .*)?)$/) drops = 1
      if (here && drops && !known && (fam == "ip" || fam == "inet") && tab != "box" && tab != "incus" && !(in_ && (hook == "input" || out || est)))
        print fam, tab, chain
      here = 0
    }'
}
blame_chains() {   # blame_chains input|forward <what does not get through>: false when there is none
  local fam tab chain found="" way
  while read -r fam tab chain; do
    [ -n "$fam" ] || continue
    found=1
    no "a firewall that is not box's may drop $2: chain $chain of the nftables table '$fam $tab'"
    # firewalld lets nobody else change its table.
    if [ "$tab" = firewalld ]; then
      inf "fix:  sudo firewall-cmd --permanent --zone=trusted --add-interface=boxnet && sudo firewall-cmd --reload"; continue
    fi
    for way in iifname oifname; do
      [ "$1$way" = inputoifname ] || inf "fix, until the next boot:  sudo nft insert rule $fam $tab $chain $way boxnet accept"
    done
    inf "for good, in the file that makes this chain (/etc/nftables.conf?), above what drops:"
    for way in iifname oifname; do
      [ "$1$way" = inputoifname ] || inf "        $way \"boxnet\" accept"
    done
  done < <(closed_chains "$1" <<<"${rules:-}")
  [ -n "$found" ] || return 1
  inf "that lets boxes do no more than box's own rules do. They get their address back within a minute or two"
}

# --- box-firewall.service, which everything else waits for (#327, #330) ------
# Asked of systemd alone, so it works while Incus is down, on either tier. exit 1:
# the unit has not done its work, or systemd cannot order it.
firewall_unit() {
  local is f rc=0
  is="$(systemctl is-enabled box-firewall.service 2>/dev/null)" || true
  if [ "$is" != enabled ]; then
    rc=1; no "box-firewall.service is ${is:-not enabled}, so box's firewall is not loaded at a boot, and Incus does not start then"
    inf "fix:  $(case "$is" in masked*) echo "sudo systemctl unmask box-firewall; " ;; esac)sudo systemctl enable --now box-firewall"
  fi
  is="$(systemctl is-active box-firewall.service 2>/dev/null)" || true
  [ "$is" = active ] || { rc=1; no "box-firewall.service is ${is:-not active}: box's firewall did not load"; }
  # It runs before Incus. A drop-in that puts it after Incus makes a cycle, and at a
  # boot systemd then leaves out one of the two.
  if systemctl show -P After box-firewall.service 2>/dev/null | tr ' ' '\n' | grep '^incus' >/dev/null; then
    rc=1
    no "box-firewall.service is ordered after Incus, and has to run before it: at a boot systemd leaves one of the two out"
    for f in $(systemctl show -P DropInPaths box-firewall.service 2>/dev/null); do
      ! grep -qE '^[[:space:]]*After[[:space:]]*=.*incus' "$f" 2>/dev/null ||
        inf "fix:  sudo rm $f; sudo systemctl daemon-reload; sudo systemctl restart box-firewall   (nothing needs it any more)"
    done
  fi
  return "$rc"
}

# --- Where the boxes' root disks actually live (#180) -----------------------
# "My boxes filled the root disk" is a placement question, and answering it
# needed an Incus lesson: the pool declares a driver and, unless setup-host was
# given BOX_STORAGE_SOURCE, no source — so Incus builds it as a loop-backed
# image under its own state directory, on '/'. Pure text in, report lines out
# (the gw_squat_signature seam, so test/cli.sh drives it against canned pool
# config): 'incus storage show <pool>' output in, one line per finding.
#

# The value is read through yaml_scalar and not awk's $2, and that is not
# tidiness: '$2' of "  source: /data/bulk/box pool" is "/data/bulk/box", so
# this section answered "where do my boxes live" with a directory they are not
# in — a wrong answer that looks exactly like a right one (#180, panel round
# 2). Everything after the first ':' is the value, and Incus quotes any value
# plain YAML would mangle, so the quotes come off here: single-quoted is
# literal with '' for a quote, double-quoted needs \" and \\ undone.
yaml_scalar() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  case "$v" in
    "'"*"'") v="${v#\'}"; v="${v%\'}"; v="${v//\'\'/\'}" ;;
    '"'*'"') v="${v#\"}"; v="${v%\"}"; v="${v//\\\"/\"}"; v="${v//\\\\/\\}" ;;
  esac
  printf '%s' "$v"
}

# The scalar for one key of the pool's config. $1 is the key test, so a key
# indented under 'config:' costs nothing; the value is everything past the
# first colon. A bare pair of quotes is YAML's recorded-but-empty, i.e. the key
# is absent — normalised once, in yaml_scalar, for every key rather than for
# the one that happened to need it. (setup-host.sh carries the same pair: these
# two scripts ship and run independently, as bin/box's storage_driver does.)
yaml_value() {
  local key="$1" show="$2" line
  line="$(printf '%s\n' "$show" | awk -v k="$key:" '$1 == k { sub(/^[[:space:]]*[^:]*:/, ""); print; exit }')"
  yaml_scalar "$line"
}

# The INSTANCES named by a 'used_by:' list — one per line, project-qualified
# where Incus qualifies them, nothing at all when none. Text in, names out, so
# test/cli.sh drives it against canned 'incus network show' output (#227).
#
# One read answers "is anything attached?" because Incus computes used_by from
# every instance's EXPANDED devices: a box that reaches boxnet through the
# box-profile profile — which is every box — is listed here by its own name, beside
# the profiles. Reading the profile entries instead would need the names of the
# restricted tier's per-user profile copies, which 'box grant' creates and this
# script has never known. (setup-host.sh carries the same pair as it does of
# yaml_scalar: these two scripts ship and run independently.)
used_by_instances() {
  printf '%s\n' "$1" | awk '
    /^used_by:/ { in_list = 1; next }
    in_list && /^ *- / {
      url = $2
      if (url !~ /^\/1\.0\/instances\//) next
      sub(/^\/1\.0\/instances\//, "", url)
      proj = ""
      if (match(url, /\?project=/)) {
        proj = substr(url, RSTART + 9)
        url  = substr(url, 1, RSTART - 1)
      }
      print (proj == "" ? url : url " (project " proj ")")
      next
    }
    in_list && /^[^[:space:]-]/ { in_list = 0 }
  '
}

# The report. It JUDGES NOTHING — every line here is informational and none of
# them touch the verdict. Where a pool lives is a choice, not a fault, and a
# doctor that called the shipped loop-backed default DIRTY would red every
# stock host on the day it shipped.
pool_findings() {
  local show="$1" drv src ini
  drv="$(yaml_value driver "$show")"
  src="$(yaml_value source "$show")"
  # The pool made from a block device does NOT report that device: btrfs
  # formats it and overwrites 'source' with the new filesystem's UUID, keeping
  # what it was handed in 'volatile.initial_source'. Reporting the UUID alone
  # answers "where do my boxes live" with a string naming no disk on the host.
  ini="$(yaml_value volatile.initial_source "$show")"
  printf 'driver = %s\n' "${drv:-<unreadable>}"
  # The driver decides whether a clone is near-free; it is the same fact
  # bin/box reads before deciding whether to take a mark (#104, #130).
  [ "$drv" = dir ] && printf "'dir' has no copy-on-write — every snapshot and clone is a FULL copy of a box's root\n"
  if [ -z "$src" ]; then
    printf 'source = <none reported> — the pool is placed under Incus own state directory, on the ROOT filesystem\n'
  else
    printf 'source = %s\n' "$src"
    # The recorded-but-empty initial source every loop-backed pool carries is
    # already absence by here: yaml_scalar reads YAML's bare pair of quotes as
    # the empty string, for this key and for 'source' alike.
    # Past tense, and deliberately: this is the path Incus was HANDED at
    # creation, not a claim about what that name points at today. A device name
    # is assigned in enumeration order and can move across a reboot, while the
    # UUID above cannot — setup-host refuses a re-run it cannot bind back to
    # this filesystem for exactly that reason (#180, panel round 3). This
    # function judges nothing and probes nothing, so it says which fact it has.
    if [ -n "$ini" ] && [ "$ini" != "$src" ]; then
      printf 'made from = %s — the path Incus was given when this pool was created; the source above is the filesystem UUID it wrote onto that device\n' "$ini"
      printf 'a device NAME can move between reboots and that UUID cannot, so check with "lsblk -o NAME,UUID" before trusting the name\n'
    fi
    case "$src" in
      /var/lib/incus/*|/var/lib/lxd/*)
        printf 'that is Incus own state directory: every box root device is charged against "/" — "df -h /" is the number that matters\n'
        printf 'a FRESH host places it elsewhere:  BOX_STORAGE_SOURCE=/dev/sdb box setup-host\n'
        printf 'moving a pool that already carries boxes is a migration, not a re-run (issue #180)\n' ;;
    esac
  fi
  return 0
}

# The signature, probed INSIDE a box: its routes, read where they live. A
# poisoned guest looks healthy from every host-side config check — the nested
# bridge and the captured gateway exist only in the guest's kernel.
probe_sig() {
  local b="$1" routes addrs sig line
  routes="$(timeout --foreground -k 5 20 incus exec "$b" -- ip -4 route show </dev/null 2>/dev/null)"
  addrs="$(timeout --foreground -k 5 20 incus exec "$b" -- ip -4 -o addr show </dev/null 2>/dev/null)"
  if [ -z "$routes" ]; then
    inf "could not read routes inside '$b' — the #80 signature was not probed"
    return 0
  fi
  sig="$(gw_squat_signature "$routes" "$addrs")"
  if [ -n "$sig" ]; then
    while IFS= read -r line; do no "inside '$b': $line"; done <<<"$sig"
    inf "a box stack was installed INSIDE this box — its nested bridge claims the"
    inf "box's own uplink subnet, and egress blacks out intermittently (issue #80)."
    inf "fix, inside the box:  sudo incus network set boxnet ipv4.address=10.89.0.1/24"
    inf "      (or remove the nested stack there:  box teardown-host)"
  else
    ok "no #80 signature inside '$b' — nothing is squatting on its gateway"
  fi
}

INCUS_HOLD="${BOX_INCUS_HOLD:-/usr/lib/systemd/system/incus.service.d/box.conf}"   # settable for the tests
command -v incus >/dev/null || { echo "doctor: incus is not installed on this host."; exit 1; }
export INCUS_REMOTE=local   # this host's, whatever the client has saved (#312)

# THIS MACHINE first, both tiers, before anything that needs the daemon: the
# #80 signature is a fact about the kernel's routing tables, not about incus —
# and a poisoned guest is exactly where the daemon answering below may be the
# WRONG (nested) one, judging its own impostor stack clean.
head_ "This machine — is a nested box stack squatting on the gateway? (#80)"
sig="$(gw_squat_signature "$(ip -4 route show 2>/dev/null)" "$(ip -4 -o addr show 2>/dev/null)")"
if [ -n "$sig" ]; then
  while IFS= read -r line; do no "$line"; done <<<"$sig"
  inf "a box stack was built on a machine whose uplink already owns its subnet —"
  inf "run inside a box, that is issue #80: egress blacks out intermittently while"
  inf "everything looks healthy. setup-host picks a free subnet for the nested case,"
  inf "so this stack was pinned onto the uplink."
  inf "fix:  move the nested bridge off the uplink's subnet:"
  inf "        sudo incus network set boxnet ipv4.address=10.89.0.1/24"
  inf "      (or remove the nested stack:  box teardown-host)"
else
  ok "the default gateway is not held locally, and the uplink subnet has one connected route"
fi
timeout --foreground 10 incus list >/dev/null 2>&1 || {
  # An Incus that box holds back (#327) needs none of the commands below. The file is
  # what each start of Incus loads.
  if [ -e "$INCUS_HOLD" ]; then
    head_ "Firewall — Incus starts only once box's rules have loaded (#327)"
    if ! firewall_unit || [ ! -e "${BOX_FIREWALL_RUN:-/run/box}/firewall.nft" ]; then
      echo "doctor: Incus does not answer, and box's firewall is why: no box runs without it."
      echo "  see why:                      systemctl status box-firewall"
      echo "  then, to bring all of it up:  sudo systemctl restart box-firewall"
      exit 1
    fi
    ok "box-firewall.service has loaded box's rules, so this is not why"
  fi
  # From bin/box: then it may be well, and only closed to this user (#358).
  if [ -n "${BOX_NO_ACCESS:-}" ]; then echo "doctor: $BOX_NO_ACCESS"; exit 1; fi
  echo "doctor: the incus daemon is not answering (see issue #26 for recovery):"
  echo "  sudo pkill -9 -f 'incusd shutdown'"
  echo "  sudo systemctl stop incus.service incus.socket"
  echo "  sudo systemctl reset-failed incus.service incus.socket"
  echo "  sudo systemctl start incus.socket incus.service"
  exit 1
}

head_ "Incus — the version box runs on (#317)"
ver="$(timeout 10 incus info </dev/null 2>/dev/null | awk '$1 == "server_version:" { gsub(/"/, "", $2); v = $2 } END { print v }')"
case "$ver" in
  7.0|7.0.*) ok "the Incus server is $ver, the 7.0 LTS" ;;
  *) no "the Incus server is ${ver:-of a version it does not say}, and box runs on 7.0 only"
     inf "fix:  recreate the host as a fresh Debian 13, then box setup-host" ;;
esac

# The tier changes what this doctor can SEE, so it changes what it may JUDGE.
# bin/box exports BOX_TIER; unset means a hand-run, which was always admin.
# A restricted (incus-group) user cannot read the nft tables, the kernel's
# bridge ports, or boxnet's (redacted) config — reporting those as DIRTY
# would blame the host for the reader's own, correct, confinement. They get
# the checks that are theirs: is the tier granted, is the contract in their
# project, do their boxes actually resolve and route.
TIER="${BOX_TIER:-admin}"
# Root needs no sudo, and may have none (#312). Another user without it is told
# below that the rules could not be read.
SUDO="sudo"; [ "$(id -u)" -ne 0 ] || SUDO=""
PATH="$PATH:/usr/sbin:/sbin"   # nft and ufw, for a root who came by a plain 'su'
# Boxes that 'box new' or 'box import' did not finish (#349): one's own, for an admin all.
# A note and no fault, as it may still be at work, and box starts none of them.
unfinished() {
  local rows p n mark as
  rows="$(timeout --foreground -k 5 30 incus list user.box=1 --all-projects --format csv --columns en,user.box.unfinished 2>/dev/null </dev/null)" ||
    { inf "Incus does not say which boxes are not finished"; return; }
  while IFS=, read -r p n mark; do
    [ -n "$mark" ] || continue
    [ "$mark" = import ] || mark=new
    as=""; [ "$TIER" = restricted ] || [ "$p" = default ] || { as="INCUS_PROJECT=$p "; n="$p/$n"; }
    inf "$n is not finished: 'box $mark' is still making it, or was ended too early. If it was:  ${as}box rm ${n##*/}"
  done <<<"$rows"
}

if [ "$TIER" = restricted ]; then
  head_ "Access tier — restricted (a grant: your own boxes, nothing else)"
  inf "the host stack (network, firewall, kernel state) is admin-owned;"
  inf "this doctor judges only what is yours to see"
  if [ "$FIX" = 1 ] || [ "$PIN" = 1 ]; then
    inf "--fix / --pin-dns are admin levers — ignored on this tier"
    FIX=0; PIN=0
  fi

  head_ "Your project — is the tier granted?"
  if incus profile show box-profile >/dev/null 2>&1 </dev/null; then
    ok "the box-profile profile is in your project — 'box new' lands on the hardened boxnet"
    iso="$(incus profile device get box-profile eth0 security.port_isolation </dev/null 2>/dev/null)"
    [ "$iso" = "true" ] \
      && ok "security.port_isolation = true (as shipped)" \
      || no "security.port_isolation is NOT set in your box-profile profile — re-grant refreshes it: ask an admin to re-run 'box grant $(id -un)'"
  else
    no "no box-profile profile in your project — the restricted tier is granted per user"
    inf "fix:  an admin runs:  box grant $(id -un)"
  fi
  if incus network show boxnet >/dev/null 2>&1 </dev/null; then
    ok "boxnet is reachable from your project"
  else
    no "boxnet is not visible from your project — ask an admin to re-run 'box grant $(id -un)'"
  fi

  unfinished

  head_ "Can one of your boxes actually resolve DNS?"
  probe="$(incus list "user.box=1" --format csv --columns nsN 2>/dev/null \
           | awk -F, '$2 == "RUNNING" && $3 != "-1" { print $1; exit }')"
  if [ -n "$probe" ]; then
    inf "probing inside '$probe':"
    if timeout --foreground -k 5 25 incus exec "$probe" -- curl -sS -m 10 -o /dev/null https://1.1.1.1 </dev/null 2>/dev/null; then
      routing=1; ok "reaches 1.1.1.1 by address — egress routing is fine"
    else
      routing=0; no "cannot reach 1.1.1.1 by address — egress routing is broken (an admin problem: box doctor as admin)"
    fi
    if timeout --foreground -k 5 25 incus exec "$probe" -- getent hosts deb.debian.org </dev/null >/dev/null 2>&1; then
      ok "resolves deb.debian.org — DNS works"
      # Egress broken while DNS resolves is #80's fingerprint: an impostor
      # dnsmasq on a captured gateway address answers names happily (it
      # forwards upstream via the default route) while direct IP egress dies.
      [ "$routing" = 0 ] && inf "…egress broken while DNS resolves is #80's fingerprint — the signature probe below answers whether something inside this box squats on its gateway"
    else
      no "CANNOT resolve deb.debian.org — an admin problem (the resolver pin lives on the host): box doctor as admin"
    fi
    # The server tells all boxes the same, so one's own is enough to see it (#347). Incus
    # shows boxnet's config to admins only, so the address comes from the bridge.
    gw="$(ip -4 -o addr show dev boxnet 2>/dev/null | awk '{ sub(/\/.*/, "", $4); print $4; exit }')"
    read -r _ ip <<<"$(running_box "$gw" "name=$probe")"
    said="$(dns_tells "$probe" "$ip" "$gw" timeout --foreground -k 5 40 incus exec "$probe" --)"
    case $? in
      0) ok "boxnet's DNS server does not tell the name or the address of '$probe'" ;;
      1) no "boxnet's DNS server TELLS every box the names and addresses of the others: $said"
         inf "an admin problem:  box doctor  as admin says why" ;;
      *) no "boxnet's DNS server was NOT asked for the names of boxes: '$probe' has no address yet, or gets no answer for a public name either" ;;
    esac
    probe_sig "$probe"
  else
    inf "no running box to probe with (mint one: box new --name work)"
  fi

  head_ "Verdict"
  if [ "$bad" -eq 0 ]; then
    printf '  %sclean%s — your tier is granted and your boxes are fit.\n\n' "$C_G" "$C_0"
    exit 0
  fi
  printf '  %s%s problem(s)%s — see the fixes above (most need an admin).\n\n' "$C_R" "$bad" "$C_0"
  exit 1
fi

# A FRESH host (no boxnet) is not a DIRTY one. Everything below that would
# scream about a missing piece must first ask: missing from a stack, or never
# set up? setup-host creates all of it, and the drill runs setup-host itself —
# a bare host went 84/84 green minutes after this doctor called it unfit.
FRESH=0; live=""
export INCUS_PROJECT=default   # not in the restricted tier above, which has its own

# shellcheck source=SCRIPTDIR/../host/network-set.sh
. "$(dirname "$0")/../host/network-set.sh"

head_ "Network — boxnet"
if incus network show boxnet >/dev/null 2>&1; then
  # SHIPPED, so its ABSENCE is the problem, not its presence. It is only half of what
  # keeps a box from enumerating its siblings: the server itself is asked below (#347).
  dns="$(incus network get boxnet dns.mode 2>/dev/null)"
  if [ "$dns" = none ]; then
    ok "dns.mode = none — Incus makes no DNS names for boxes"
  else
    no "dns.mode = ${dns:-<unset>} — a box can RESOLVE its siblings' names and addresses"
    inf "fix:  re-run:  box setup-host"
    [ "$FIX" = 1 ] && { network_set boxnet dns.mode=none && inf "set: dns.mode=none"; }
  fi
  # ipv4.address was PRINTED here and never judged, in a section whose whole
  # job is to judge — so a bridge that had lost the key read as a clean line.
  # It is not cosmetic: drill.sh's boxnet_gw reads this key, and an empty one makes
  # it skip silently rather than fail. The contract is that the key agrees
  # with the address the bridge actually holds — the same address choose_subnet
  # reads (#227).
  #
  # The doctor never DECIDES a subnet: converging means writing back the
  # address the bridge is already on. Deciding is choose_subnet's, in
  # setup-host, and it stays there.
  ipv4="$(incus network get boxnet ipv4.address 2>/dev/null)"
  live="$(ip -4 -o addr show dev boxnet 2>/dev/null | awk '{ print $4; exit }')"
  # A 'show' that answers nothing is not an empty used_by list — the bridge
  # described itself one line ago, so silence here is the daemon, not the
  # fleet, and the safe reply to "may I renumber?" under ignorance is no.
  boxnet_show="$(incus network show boxnet 2>/dev/null)"
  attached="$(used_by_instances "$boxnet_show")"
  if [ -n "$ipv4" ] && { [ -z "$live" ] || [ "$ipv4" = "$live" ]; }; then
    ok "ipv4.address = $ipv4 — what the bridge holds"
  else
    if [ -z "$ipv4" ]; then
      no "ipv4.address = <unset> — nothing records the bridge's address, so every check derived from it silently passes"
    else
      no "ipv4.address = $ipv4 but the bridge holds $live — the config and the kernel disagree about the gateway"
    fi
    inf "fix:  re-run:  box setup-host   (it converges this key now, #227)"
    # Writing it RENUMBERS the bridge, so it is the one key here that is not
    # unconditionally safe: every attached box holds a lease on the old subnet.
    # A tool that silently renumbers a running fleet is worse than one that
    # will not — so refuse, out loud, and let the operator choose the moment.
    if [ -z "$boxnet_show" ]; then
      hold "ipv4.address — 'incus network show boxnet' answered nothing, so what is attached is unknown; check the daemon, then re-run --fix"
    elif [ -n "$attached" ]; then
      hold "ipv4.address — $(printf '%s\n' "$attached" | wc -l | tr -d ' ') instance(s) attached to boxnet and writing this key renumbers the bridge; stop them, then re-run --fix"
      inf "attached: $(printf '%s\n' "$attached" | tr '\n' ' ')"
    elif [ -z "$live" ]; then
      hold "ipv4.address — the bridge holds no address here, so there is nothing to converge it TO; 'box setup-host' decides the subnet, this tool never does"
    elif [ "$FIX" = 1 ]; then
      network_set boxnet ipv4.address="$live" \
        && inf "set: ipv4.address=$live (the address the bridge already holds)"
    fi
  fi
  # Incus reports the network as "Created" whether or not anything is actually
  # SERVING it. Kill the daemon uncleanly (a wedge, an OOM, a SIGKILL) and it
  # can come back without respawning this network's dnsmasq — the bridge is up,
  # the config is perfect, and every box minted afterwards gets NO DHCP lease,
  # so it dies deep inside cloud-init with "Temporary failure resolving
  # deb.debian.org". Two cold mints and an hour of hunting went into learning
  # that Incus's own status does not cover this. Ask the process table instead.
  if pgrep -af 'dnsmasq.*--interface=boxnet' >/dev/null 2>&1; then
    ok "a dnsmasq is serving boxnet (DHCP + DNS)"
  else
    no "NO dnsmasq is serving boxnet — the bridge is up and incus says 'Created', but nothing hands out leases"
    inf "every box minted now gets no address, no DNS, and dies in cloud-init"
    inf "fix:  sudo systemctl restart incus   (boxes keep running; open sessions of granted users end)"
    inf "      (if it does not come back:  box teardown-host, which deletes all boxes, then  box setup-host)"
    [ "$FIX" = 1 ] && {
      inf "restarting incus to respawn it…"
      $SUDO systemctl restart incus || true   # returns once Incus is ready
      pgrep -af 'dnsmasq.*--interface=boxnet' >/dev/null 2>&1 \
        && inf "reverted: dnsmasq is serving boxnet again" \
        || inf "STILL missing — box teardown-host, which deletes all boxes, and then box setup-host make the network anew"
    }
  fi
  # What the running server says, and not only what is set (#347). Any box of any user does.
  raw="$(incus network get boxnet raw.dnsmasq 2>/dev/null)"
  lacks=""; for o in dhcp-ignore-names no-hosts no-ident; do grep -qx "$o" <<<"$raw" || lacks="$lacks $o"; done
  told=""; read -r t_name t_ip <<<"$(running_box "${live%/*}" --all-projects)"
  if [ -n "$t_ip" ]; then
    # shellcheck disable=SC2086  # SUDO is a word or none
    said="$(dns_tells "$t_name" "$t_ip" "${live%/*}" timeout --foreground -k 5 40 $SUDO)"; told=$?
  fi
  if [ "$told" = 1 ]; then
    no "boxnet's DNS server TELLS every box the names and addresses of the others: $said"
    [[ "$lacks" == *dhcp-ignore-names* ]] || inf "dhcp-ignore-names is set, but a lease from before it keeps its name until it ends, also when it is renewed"
  elif [ -n "$lacks" ]; then
    no "raw.dnsmasq lacks$lacks — boxnet's DNS server can tell a box about other boxes or this host"
  elif [ "$told" = 0 ]; then
    ok "boxnet's DNS server does not tell the name or the address of a box (asked for $t_name, $t_ip)"
  elif [ "$told" = 2 ]; then
    no "boxnet's DNS server was NOT asked for the names of boxes: no answer for a public name either"
  else
    ok "raw.dnsmasq has dhcp-ignore-names, so boxnet's DNS server should tell no box's name"
    inf "that is the configuration: no box is running, so the server was NOT asked"
  fi
  if [ -n "$lacks" ]; then
    inf "fix:  re-run:  box setup-host"
    [ "$FIX" = 1 ] && { network_set boxnet raw.dnsmasq="$raw${lacks// /$'\n'}" && inf "set in raw.dnsmasq:$lacks"; }
  fi
  # Unlike ipv4.address this one is unconditionally safe to write — it does not
  # depend on the operator's subnet choice and setting it strands no lease — so
  # --fix has an arm here. It had none, and that was the gap that made the
  # verdict unreachable on the 2026-08-27 host: probe C6 reads exactly this key
  # and would have recorded "ipv6: ENABLED and uncovered" against the release.
  ipv6="$(incus network get boxnet ipv6.address 2>/dev/null)"
  if [ "$ipv6" = none ]; then
    ok "ipv6.address = none (the isolation contract)"
  else
    no "ipv6.address = ${ipv6:-<unset>} — IPv6 is on, and the isolation contract says off"
    inf "fix:  re-run:  box setup-host   (it converges this key now, #227)"
    [ "$FIX" = 1 ] && { network_set boxnet ipv6.address=none && inf "set: ipv6.address=none"; }
  fi
elif nets="$(incus network list -f csv 2>/dev/null)" && ! grep -q '^boxnet,' <<<"$nets"; then
  FRESH=1
  inf "boxnet does not exist (a fresh host — 'box setup-host' will create it)"
else   # a failed read is not a fresh host (#312)
  no "cannot read boxnet, so it was NOT checked (see why: incus network show boxnet)"
fi

head_ "Firewall — box's own rules (nothing else keeps boxes off this host and private networks)"
# Read through the installed firewall itself, so that the doctor and the firewall
# cannot disagree about what should be there.
FW_BIN="${BOX_FIREWALL_BIN:-/usr/sbin/box-firewall}"   # settable for the tests
[ -x "$FW_BIN" ] || FW_BIN="$(dirname "$0")/../host/box-firewall.sh"
fw_err="$(mktemp)"
own_tables='nft list table bridge box && nft list table inet box'
if [ "$FRESH" = 1 ]; then
  inf "not loaded yet (a fresh host — 'box setup-host' loads it)"
elif ! rules="$($SUDO nft list ruleset 2>/dev/null)"; then
  no "cannot read the nft rules, so the firewall was NOT checked (run this as root, or where sudo works)"
else
  is="$($SUDO sh -c "$own_tables" 2>/dev/null)" || is=""
  # What box would load, listed by nft in a network namespace of its own, where it
  # touches nothing: the same words for the same rules. Both sides of the pipe append
  # to $fw_err, or one would empty it under the other.
  want="$(bash "$FW_BIN" --print 2>>"$fw_err" | $SUDO unshare -n sh -c "nft -f - && $own_tables" 2>>"$fw_err")" || want=""
  if [ -z "$is" ]; then
    no "box's nft tables are MISSING — boxes reach this host and the private networks behind it, and those reach them"
    inf "fix:  sudo systemctl restart box-firewall"
  elif [ -z "$want" ]; then
    no "cannot tell which rules box would load, so the live ones were NOT checked"
    while IFS= read -r line; do inf "$line"; done <"$fw_err"
  elif [ "$is" != "$want" ]; then
    no "the live rules are not the ones box would load (<: live, >: box's) — a file in firewall.d not applied yet, or a rule changed by hand"
    while IFS= read -r line; do inf "$line"; done < <(diff <(echo "$is") <(echo "$want") | grep '^[<>]' | head -n 20)
    inf "fix:  sudo systemctl restart box-firewall"
  else
    ok "box's rules are loaded, all of them and as box would load them"
  fi

  # Incus's own rules: NAT. It loads them when it starts and not again, so whatever
  # removes every rule on the host, as a restart of nftables does, takes them for
  # good. The chain is there from when boxnet starts, with or without a box on it.
  if [ -z "$live" ]; then
    :
  elif grep -qF 'chain pstrt.boxnet {' <<<"$rules"; then
    ok "Incus's NAT rules for boxnet are loaded"
  else
    no "Incus's rules for boxnet are MISSING — no NAT, so boxes have no internet"
    inf "fix:  sudo systemctl restart incus   (boxes keep running; open sessions of granted users end)"
    inf "      still missing after that:  box setup-host"
  fi
  if [ "$(cat "${BOX_PROC_SYS:-/proc/sys}/net/ipv4/conf/boxnet/forwarding" 2>/dev/null)" = 0 ]; then
    no_forward=1
    no "this host does not forward IPv4 from boxnet, so boxes have no internet"
    inf "fix:  sudo sysctl -w net.ipv4.ip_forward=1   (0 again after a boot: a file in /etc/sysctl.d or /etc/sysctl.conf says so)"
  fi
fi

if [ "$FRESH" = 0 ]; then
  firewall_unit && ok "box-firewall.service is enabled and active, and runs before Incus" ||
    inf "see:  systemctl status box-firewall ; box setup-host puts the unit back"
  if [ -e "$INCUS_HOLD" ]; then ok "Incus does not start without box's rules (#327)"
  else
    no "$INCUS_HOLD is missing, so Incus would start boxes also without box's rules (#327)"
    inf "fix:  install box again ('box help updates' has the command)"
  fi
fi

# Of no matter until box leaves this host, and then nobody can make it any more (#362).
if [ "$FRESH" = 0 ]; then
  record="${BOX_HOST_RECORD:-/etc/box/host-record}"; why=""
  if [ ! -e "$record" ]; then why="is not there: box's installer did not set this host up, or it was deleted"
  elif ! grep -qx 'format 1' "$record" 2>/dev/null || ! grep -qx apt-began "$record"; then why="is empty or damaged"; fi
  if [ -n "$why" ]; then
    head_ "The record of what box changed on this host"
    inf "$record $why. So 'box uninstall --everything' will refuse"
    inf "A copy from a backup of this host helps. Else, once the boxes are gone (box teardown-host), box alone goes with:  sudo apt purge box"
  fi
fi

if [ "$FRESH" = 0 ]; then
  head_ "Incus — its nightly update within 7.0 (#317, #323)"
  # What 'box updates' says, so that the two cannot disagree. Off is a choice there.
  updates="$(bash "$(dirname "$0")/../host/box-incus-update.sh" show)" && [ -n "$updates" ] ||
    no "cannot read the state of the updates of Incus (see why: box updates)"
  while IFS= read -r line; do
    case "$line" in
      "problem: "*) no "${line#problem: }" ;;
      "updates:  on"*) ok "$line" ;;
      ?*) inf "$line" ;;
    esac
  done <<<"$updates"
fi

if command -v ufw >/dev/null 2>&1; then
  head_ "Firewall — UFW beside box's rules"
  ufw_out="$($SUDO ufw status verbose 2>/dev/null)" || [ "$FRESH" = 1 ] ||
    no "cannot read UFW's rules, so they were NOT checked (see why: sudo ufw status)"
  if [ "$FRESH" = 1 ] || ! grep -q "Status: active" <<<"$ufw_out"; then
    inf "nothing to check: UFW is not active, or box is not set up"
  elif findings="$(ufw_findings "$ufw_out")"; [ -n "$findings" ]; then
    while IFS= read -r line; do no "$line"; done <<<"$findings"
    inf "UFW was installed or reset since host setup"
    inf "fix:  box setup-host"
  else
    ok "UFW lets through what box's own rules let through"
  fi
fi

# Drop-ins (#279): what other tools opened on the gateway. Whether they are live is
# judged with all of box's rules, above. A tool's port is that tool's business; a
# malformed file is reported (it opens nothing).
if [ -d "${BOX_FIREWALL_D:-/etc/box/firewall.d}" ]; then
  head_ "Firewall — drop-in ports (${BOX_FIREWALL_D:-/etc/box/firewall.d})"
  dropin_list="$(bash "$FW_BIN" --list-dropins 2>"$fw_err" || true)"
  if [ -n "$dropin_list" ]; then
    inf "listed, for boxes at the gateway only: $(tr '\n' ',' <<<"$dropin_list" | sed 's/,$//; s/,/, /g')"
  else
    inf "no drop-in ports"
  fi
  while IFS= read -r line; do [ -z "$line" ] || no "${line#box-firewall: }"; done <"$fw_err"
fi
rm -f "$fw_err"

# box-profile is the placement contract.
PROFILES=""
incus profile show box-profile >/dev/null 2>&1 && PROFILES="box-profile"
head_ "Profile — the NIC is the isolation contract"
if [ -n "$PROFILES" ]; then
  for p in $PROFILES; do
    iso="$(incus profile device get "$p" eth0 security.port_isolation 2>/dev/null)"
    if [ "$iso" = "true" ]; then
      ok "$p: security.port_isolation = true — boxes cannot reach each other at L2"
    else
      no "$p: security.port_isolation is NOT set — BOXES CAN REACH EACH OTHER"
      inf "two boxes on one bridge are on the same L2 segment, so their frames are"
      inf "switched and never routed. The nft bridge rule is the other thing that stops them."
      inf "fix:  re-run:  box setup-host"
    fi
    # NEITHER filter is in the shipped stack, so any value here is a fault —
    # and the fault is that it is set, not how it got set. setup-host sets
    # neither, and security.ipv4_filtering was MEASURED to break the box's
    # networking outright (dockerd comes up but cannot pull or run a
    # container); drill.sh's isolation-contract record carries it as VETOED.
    for k in security.mac_filtering security.ipv4_filtering; do
      v="$(incus profile device get "$p" eth0 "$k" 2>/dev/null)"
      if [ -z "$v" ]; then
        ok "$p: $k unset (as shipped)"
      else
        no "$p: $k = $v  ← NOT SHIPPED — setup-host sets neither NIC filter, and ipv4_filtering is recorded VETOED. A box can fail to get on the network at all."
        [ "$FIX" = 1 ] && { incus profile device unset "$p" eth0 "$k" && inf "reverted: $k unset"; }
      fi
    done
  done
  inf "resources are per-box (stamped at mint; BOX_CPU/BOX_MEMORY override)"
elif [ "$FRESH" = 1 ]; then
  inf "box-profile does not exist (a fresh host — 'box setup-host' will create it)"
else
  no "box-profile is missing or cannot be read, so it was NOT checked"
  inf "fix:  box setup-host"
fi

# The pool is read off the profile that PLACES every box (profiles/box-profile.yaml
# hardcodes root's pool), not guessed from the name setup-host creates — the
# same read bin/box's storage_driver makes before taking a mark.
head_ "Storage pool — the disk every box's root device rides on"
POOL="$(incus profile device get box-profile root pool 2>/dev/null)"
[ -n "$POOL" ] || POOL=default
POOL_SHOW="$(incus storage show "$POOL" 2>/dev/null)"
if [ -n "$POOL_SHOW" ]; then
  inf "pool '$POOL'"
  while IFS= read -r line; do inf "$line"; done <<<"$(pool_findings "$POOL_SHOW")"
  # The config is a claim; the filesystem is the fact — and "how full is it"
  # is half of what anyone asking this question wants. Only for a directory
  # source: 'df' on a raw block device Incus owns outright answers nothing.
  #
  # Through yaml_value for the same reason the report is: read with awk's $2, a
  # pool on '/data/bulk/box pool' asks '[ -d /data/bulk/box ]' — and either
  # says nothing at all, or measures a DIFFERENT filesystem and labels it this
  # pool's.
  src="$(yaml_value source "$POOL_SHOW")"
  if [ -n "$src" ] && [ -d "$src" ]; then
    inf "$(df -h "$src" 2>/dev/null | awk 'NR == 2 { print "df " $6 ": " $2 " total, " $3 " used, " $4 " free (" $5 ") on " $1 }')"
  fi
elif [ "$FRESH" = 1 ]; then
  inf "no pool yet (a fresh host — 'box setup-host' creates it; BOX_STORAGE_SOURCE decides where)"
else
  inf "cannot read the storage pool '$POOL' from here"
fi

# Incus deletes a volume that is gone, but not while an empty folder is in its place, which
# it makes itself, at a start of the box say (#362).
lost_fix() {   # lost_fix <pool> <path in it>
  local kind="${2%%/*}" name="${2#*/}" project=default label="" path="$at/$2" who way
  case "$kind" in *-snapshots) label="${name#*/}"; name="${name%%/*}"; kind="${kind%-snapshots}" ;; esac
  # The project stands in front, and has no '_' in its name.
  if [ "$kind" != images ] && [[ "$name" = *_* ]]; then project="${name%%_*}"; name="${name#*_}"; fi
  case "$kind" in
    custom) name="${name%.iso}"; way="incus storage volume ${label:+snapshot }delete $1 $(printf %q "$name")" ;;
    images) way="incus storage volume delete $1 image/$name" ;;   # the image stays, and is unpacked again
    *) way="incus ${label:+snapshot }delete $name" ;;
  esac
  [ -z "$label" ] || way="$way $(printf %q "$label")"
  [ "$project" = default ] || way="${way/#incus /incus --project $project }"
  ! $SUDO test -e "$path" </dev/null 2>/dev/null || way="sudo rmdir $(printf %q "$path") && $way"
  if [ "$kind$label" = custom ]; then
    who="$(awk -F'\t' -v p="$1" -v g="$project" -v d="$name" '$1 == "disk" && $2 == p && $3 == g && $8 == d && $9 != "root" { print $4; exit }' <<<"$disk_facts")"
    [ -z "$who" ] || inf "fix:  $([ "$project" = default ] || echo "INCUS_PROJECT=$project ")box disk take $name   ($who has it), and then:"
  fi
  inf "fix:  $way"
}

# --- Disk space (#340): the same sums and the same words as 'box disk' --------
if [ -n "$POOL_SHOW" ]; then
  head_ "Disk space — what is promised, and what there is (box disk)"
  if disk_load ""; then
    disk_facts="$(disk_sums "")"; disk_bad=$bad
    while read -r kind text; do
      case "$kind" in
        bad) no "$text"
          case "$text" in
            *"is promised") inf "new space is refused until that is less. Who holds it:  box disk" ;;
            *"not available"*)
              p="${text#pool }"; p="${p%% *}"
              if ! pool_unmade "$p"; then inf "fix:  bring its file or its disk back. Incus looks for it once a minute"
              else
                inf "Incus was cut off while it made it, so nothing is on it"
                gp="$(incus storage get "$p" user.box.grant 2>/dev/null </dev/null)"
                g_user="$(getent passwd "${gp#user-}" 2>/dev/null | cut -d: -f1)"
                if [ -n "$gp" ] && [ -n "$g_user" ]; then
                  [ "$(incus project get "$gp" user.box.service 2>/dev/null </dev/null)" != true ] || g_user="--service $g_user"
                  inf "fix:  box grant $g_user --pool $p --pool-size $(incus storage get "$p" size 2>/dev/null </dev/null)"
                elif [ "$p" = default ]; then
                  src="$(incus storage get default source 2>/dev/null </dev/null)"
                  inf "fix:  ${src:+BOX_STORAGE_SOURCE=$(printf %q "$src") }box setup-host${src:+   (a disk can have another name after a boot: lsblk)}"
                else inf "fix:  sudo incus storage delete $p"; fi
              fi ;;
          esac ;;
        note) inf "warning: $text. See:  box disk" ;;
      esac
    done <<<"$(disk_verdict)"
    if pool_pending default; then
      no "Incus was cut off while it made the pool 'default', and did not finish it: after a boot it can take another disk for it"
      inf "fix:  box setup-host   (it says what to look at, and the commands)"
    fi
    if [ "$disk_admin" -eq 1 ]; then
      while IFS= read -r p; do
        # A limit that is missing: Incus then takes whatever plain incus asks for.
        if [ -z "$(incus project get default "limits.disk.pool.$p" 2>/dev/null </dev/null)" ]; then
          no "Incus has no limit for pool $p in the default project, so what is made with plain incus is not checked"
          if [ "$FIX" != 1 ]; then inf "fix:  box doctor --fix"
          elif err="$(disk_lock 2>&1 && disk_load "" && disk_facts="$(disk_sums "")" && disk_wall 2>&1)"; then inf "set: limits.disk.pool.$p"
          else
            grep -v '^$' <<<"$err" | while IFS= read -r line; do inf "$line"; done
            inf "fix:  give a size to what has none, then box doctor --fix"
          fi
        fi
        # Only root sees the file. A sudo that asks would stop this here.
        if [ -n "$SUDO" ] && ! $SUDO -n true 2>/dev/null; then inf "$p: is its file reserved on the host? Only root can see that"; continue; fi
        # A box that was removed just before a power cut comes back like this (#360).
        if [ "$(disk_of pool "$p" 3)" != btrfs ]; then :
        elif odd="$(disk_odd "$SUDO" "$p")"; then
          at="${INCUS_DISKS%/disks}/storage-pools/$p"
          strays="$(sed -n 's/^stray //p' <<<"$odd")"; lost="$(sed -n 's/^lost //p' <<<"$odd")"
          if [ -n "$strays" ]; then
            no "pool $p holds what Incus does not know, with the data and the logins that are in it: $(plain "$(paste -sd' ' <<<"$strays")")"
            inf "most often what was removed just before a power cut, or by plain incus while it was exported or copied. Its name cannot be used again before it is deleted, for ever:"
            # Not every btrfs has -R, which an attempt to use the name again makes necessary.
            recursive=""; case "$(btrfs subvolume delete --help 2>&1)" in *--recursive*) recursive="-R " ;; esac
            while IFS= read -r line; do
              line="$at/$line"
              # Not always a subvolume: a snapshot that was deleted while Incus read it leaves
              # an empty folder, and a try to use the name again puts one into it (#361).
              case "$($SUDO stat -c %i -- "$line" 2>/dev/null)" in
                ''|256) inf "fix:  sudo btrfs subvolume delete -c $recursive$(printf %q "$line")" ;;
                *) $SUDO find "$line" -mindepth 1 -maxdepth 1 -inum 256 2>/dev/null </dev/null | while IFS= read -r in; do
                     inf "fix:  sudo btrfs subvolume delete -c $recursive$(printf %q "$in")"
                   done
                   inf "fix:  sudo rmdir $(printf %q "$line")" ;;
              esac
            done <<<"$strays"
          fi
          if [ -n "$lost" ]; then
            no "pool $p does not have what Incus has on record: $(plain "$(paste -sd' ' <<<"$lost")")"
            inf "most often a disk that was made just before a power cut. What was in it is gone. This deletes what is left of it, so that it can be made again:"
            while IFS= read -r line; do lost_fix "$p" "$line"; done <<<"$lost"
          fi
        else inf "$p: not looked for what Incus does not know, as Incus is at work on something or does not answer"
        fi
        missing="$(pool_missing "$p")" || { inf "$p: could not read its file"; continue; }
        [ -n "$missing" ] || continue   # a disk of its own, or a directory
        file="$(incus storage get "$p" source </dev/null)"
        if [ "$missing" -gt 0 ]; then
          no "the file of pool $p is not reserved in full: $(disk_human "$missing") are missing, so the pool can fill the host's disk"
          if [ "$p" = default ]; then inf "fix:  box setup-host"
          elif [ "$missing" -gt "$(($(host_room) + missing))" ]; then inf "the host has no room for that and its own reserve. Make room first"
          else inf "fix:  sudo fallocate -l $($SUDO stat -L -c %s "$file") $file"
          fi
        fi
        case ",$(incus storage get "$p" btrfs.mount_options </dev/null)," in *,nodiscard,*) ;; *)
          no "pool $p gives the space of deleted data back to the host, and so loses what is reserved for it"
          inf "fix:  incus storage set $p btrfs.mount_options=$POOL_MOUNT" ;;
        esac
      done < <(awk -F'\t' '$1 == "pool" { print $2 }' <<<"$disk_facts")
      [ -e "$DISK_LOCK" ] || { no "$DISK_LOCK is missing: two box commands at once can promise the same space"; inf "fix:  box setup-host"; }
    fi
    [ "$bad" -ne "$disk_bad" ] || ok "no pool has promised more than it has"
    if [ "$disk_admin" -eq 1 ]; then
      disk_bad=$bad
      while IFS=$'\t' read -r kind gp p; do
        [ -n "$kind" ] || continue
        g_user=""; case "$gp" in user-*) g_user="$(getent passwd "${gp#user-}" 2>/dev/null | cut -d: -f1)" ;; esac
        case "$kind,$p" in
          open,'*') no "${g_user:-$gp} may use every pool, also one that is made for somebody else" ;;
          open,*) no "${g_user:-$gp} may use pool $p, which is not theirs" ;;
          gone,*) no "project $gp names pool $p, which is gone. Incus can refuse every change of a project like that" ;;
        esac
        if [ -n "$g_user" ]; then
          [ "$(incus project get "$gp" user.box.service 2>/dev/null </dev/null)" != true ] || g_user="--service $g_user"
          # A grant that was cut off before that asks for one (#364).
          [ -n "$(incus project get "$gp" limits.disk 2>/dev/null </dev/null)$(incus project get "$gp" user.box.pool 2>/dev/null </dev/null)" ] || g_user="$g_user --disk <size>   (or --pool <name> --pool-size <size>)"
          inf "fix:  box grant $g_user"
        elif [ "$gp" = default ]; then inf "fix:  box setup-host"
        else inf "fix:  take pool $p out of its configuration:  incus project edit $gp"
        fi
      done <<<"$(disk_access)"
      [ "$bad" -ne "$disk_bad" ] || ok "every granted user is kept to their own pool"
    fi
  else
    no "Incus does not say how much disk there is, and box makes nothing new then"
  fi
fi

# Config is a claim; the bridge port is the fact. Incus can accept
# security.port_isolation and the kernel can still have 'isolated off' on the
# tap — and then boxes reach each other while every config says they cannot.
# Ask the kernel.
head_ "Bridge ports — the KERNEL's view (config is a claim; this is the fact)"
BRIDGE=""
for c in bridge /usr/sbin/bridge /sbin/bridge; do
  $SUDO "$c" -V >/dev/null 2>&1 && { BRIDGE="$c"; break; }
done
if [ -n "$BRIDGE" ]; then
  ports="$($SUDO "$BRIDGE" -d link show 2>/dev/null | grep -A1 'master boxnet')"
  if [ -z "$ports" ]; then
    inf "no instance is attached to boxnet right now (mint a box to check the taps)"
  else
    printf '%s\n' "$ports" | sed 's/^/        /'
    if grep -q 'isolated on' <<<"$ports" && ! grep -q 'isolated off' <<<"$ports"; then
      ok "the bridge ports are ISOLATED — boxes cannot exchange frames at L2"
    else
      no "not every bridge port is isolated ('isolated off') — BOXES CAN REACH EACH OTHER"
      inf "security.port_isolation in the profile is a claim; this line is the fact."
      inf "if the profile says true and the kernel says off, the flag is not being"
      inf "applied to VM taps and the isolation needs a different mechanism."
    fi
  fi
else
  inf "'bridge' (iproute2) not found — cannot read the kernel's view"
fi

head_ "Instances"
left="$(incus list --format csv --columns ns 2>/dev/null)"
[ -z "$left" ] && inf "(none)" || printf '        %s\n' "$left"
unfinished
for b in drill clone archive peer twin payroll cbprobe cbcopy cbnotours cbopen cbcut cbhost cbreach tpl tripct tripback codex grok; do
  incus config show "$b" >/dev/null 2>&1 || continue
  rm_b="box rm $b"; [ "$(incus config get "$b" user.box 2>/dev/null)" = 1 ] || rm_b="incus delete local:$b"
  inf "$b has a name that the drill uses. If the drill left it: $rm_b"
done
# An interrupted multiuser.sh leaves its users (and their projects) behind —
# and nothing else on this host will ever mention them. Its own cleanup is
# 'box revoke --purge + userdel'; say so rather than absorbing them silently.
for u in boxdrill1 boxdrill2 boxdrill3 boxdrill4 boxdrill5 boxdrillsvc boxdrillm boxdrillo; do
  if getent passwd "$u" >/dev/null 2>&1; then
    no "leftover rehearsal user: $u (an interrupted drill of box)"
    inf "fix:  sudo BOX_YES=1 box revoke $u --purge && sudo userdel -r $u"
  fi
done

# --- Grants: what each granted project holds (#282, #283, #287) -------------
# Informational: a grant's pool fill, its caps and current use, whether it is
# a service and whom it is shared with. An admin reads every project; nothing
# here is a finding unless a grant pool is missing.
grants="$(incus project list --format csv --columns n 2>/dev/null | sed 's/ (current)$//' | grep '^user-' || true)"
gpu_sh="$(dirname "$0")/../host/gpu.sh"
gpu_held=""; gpu_cards=""
if [ -e "${BOX_GPU_ROOT:-}/etc/box/gpu.lock" ]; then   # not where 'box gpu' was never used
  gpu_held="$(bash "$gpu_sh" holders 2>/dev/null)"
  gpu_cards="$(bash "$gpu_sh" list 2>/dev/null)"
fi
if [ -n "$grants" ]; then
  head_ "Grants"
  share_dir="${BOX_SHARE_DIR:-/etc/box/shares}"
  while IFS= read -r gp; do
    [ -n "$gp" ] || continue
    g_uid="${gp#user-}"; g_user="$(getent passwd "$g_uid" 2>/dev/null | cut -d: -f1)"
    g_svc="$(incus project get "$gp" user.box.service 2>/dev/null || true)"
    g_pool="$(incus project get "$gp" user.box.pool 2>/dev/null || true)"
    line="$gp (${g_user:-uid $g_uid}$([ "$g_svc" = true ] && echo ", service"))"
    caps=""
    for k in memory cpu instances; do
      v="$(incus project get "$gp" "limits.$k" 2>/dev/null || true)"
      [ -z "$v" ] || caps="$caps${caps:+, }$k $v"
    done
    inf "$line"
    may_connect "$g_uid" || inf "  no access: revoked, or the grant did not finish (box grant)"
    if [ -n "$caps" ]; then
      inf "  caps: $caps"
      # Current use beside the caps (#283): incus's own resource table.
      while IFS= read -r urow; do inf "    $urow"; done < <(incus project info "$gp" 2>/dev/null \
        | awk -F'|' 'NF>3 && $2 ~ /[A-Z]/ { gsub(/^ +| +$/,"",$2); gsub(/^ +| +$/,"",$3); gsub(/^ +| +$/,"",$4); if ($2 != "RESOURCE") printf "%s: %s used of %s\n", tolower($2), $4, $3 }')
    fi
    if [ -n "$g_pool" ]; then
      if away="$(disk_away "$g_pool")"; then inf "  $away"
      elif pinfo="$(incus storage info "$g_pool" 2>/dev/null)"; then
        used="$(awk -F': ' '/space used:/{print $2; exit}' <<<"$pinfo")"
        total="$(awk -F': ' '/total space:/{print $2; exit}' <<<"$pinfo")"
        inf "  pool: $g_pool — ${used:-?} of ${total:-?} used"
      else
        no "$gp's grant pool $g_pool is missing — re-run: box grant ${g_user:-<user>}$([ "$g_svc" = true ] && echo " --service") --pool $g_pool --pool-size <size>"
      fi
    fi
    # Open is right only where 'box gpu' gave a card (#346).
    if [ "$(incus project get "$gp" restricted.devices.gpu 2>/dev/null || true)" = allow ]; then
      if ! g_held="$(bash "$gpu_sh" holders 2>/dev/null)"; then no "Incus does not say which boxes have a graphics card, and $gp may attach them"
      elif grep -qE "^$gp\|([^|]*\|){6}1\|" <<<"$g_held"; then inf "  graphics cards: may attach any of this host, as long as an instance of it has one"
      else
        no "$gp may attach any graphics card of this host, and none of its boxes has one of 'box gpu'"
        inf "fix:  incus project set $gp restricted.devices.gpu=block   (Incus names a device that is in the way)"
      fi
    fi
    if [ -n "$g_user" ] && [ -e "$share_dir/$g_user" ]; then
      inf "  shared with group: $(cat "$share_dir/$g_user") (box --as $g_user)"
    fi
  done <<<"$grants"
fi

# --- Whom incus-user's socket lets in: those of the list, each with a project (#354) ---
if acl="$(getfacl -cnEp "$user_socket" 2>/dev/null)" || [ -s "$user_list" ] || { [ "$FRESH" = 0 ] && [ ! -e "$user_list" ]; }; then
  in_acl="$(sed -n 's/^user:\([0-9][0-9]*\):.*w.*/\1/p' <<<"$acl")"
  in_list="$(sed -n 's/^u:\([0-9]*\):rw$/\1/p' "$user_list" 2>/dev/null)"
  hand=""
  for u in $(getent group incus | cut -d: -f4 | tr , ' '); do
    may_connect "$(id -u "$u" 2>/dev/null)" || hand="$hand $u"
  done
  odd="$(grep -nvE '^(u:[0-9]{1,10}:rw|#.*|)$' "$user_list" 2>/dev/null)"
  [ -n "$odd" ] || [ ! -e "$user_list" ] || odd="$(setfacl --test -m g::- -M "$user_list" / 2>&1 >/dev/null)"
  gone=""; [ -e "$user_list" ] || gone=1
  [ -z "$in_acl$in_list$hand$odd$gone" ] && ! grep -qE '^(group|other):.*w' <<<"$acl" || head_ "Access to incus-user's socket"
  anew="fix:  sudo systemctl restart incus-user.socket   (it ends open sessions of granted users)"
  if [ -n "$odd" ]; then
    no "$user_list has a line that is not box's. With one that setfacl does not take, the next start of incus-user.socket locks every granted user out:"
    while IFS= read -r u; do inf "  $u"; done <<<"$odd"
    inf "fix:  take it out of that file, then: sudo systemctl restart incus-user.socket"
    anew="fix:  the list first, as above"
  fi
  if [ -n "$gone" ]; then
    no "$user_list is missing, and incus-user.socket does not start without it, so no granted user gets in"
    inf "fix:  sudo touch $user_list && sudo systemctl restart incus-user.socket"
    [ -z "$grants" ] || inf "      then, for each of these who is to have access:  box grant <user>"
    while IFS= read -r gp; do
      g_user="$(getent passwd "${gp#user-}" | cut -d: -f1)"
      [ -z "$gp" ] || inf "        ${g_user:-uid ${gp#user-}, with no account}$([ "$(incus project get "$gp" user.box.service 2>/dev/null </dev/null)" != true ] || echo "   (box grant --service)")"
    done <<<"$grants"
    anew="fix:  the list first, as above"
  fi
  if [ -n "$in_list" ] && ! systemctl is-active --quiet incus-user.socket; then
    no "incus-user.socket is not running, so no granted user gets in"; inf "$anew"
  fi
  if grep -qE '^(group|other):.*w' <<<"$acl"; then
    no "a whole group may open the socket, also with what a revoked user kept: box's drop-in does not count"; inf "$anew"
  fi
  while IFS= read -r g_uid; do
    [ -n "$g_uid" ] || continue
    g_user="$(getent passwd "$g_uid" | cut -d: -f1)"
    if ! grep -qx "$g_uid" <<<"$in_list"; then no "the socket lets ${g_user:-uid $g_uid} in, who is revoked or was never granted"; inf "$anew"
    elif ! grep -qx "$g_uid" <<<"$in_acl"; then no "${g_user:-uid $g_uid} is granted, but the socket refuses them"; inf "$anew"
    elif [ -z "$g_user" ]; then
      no "uid $g_uid has access and no account: the next account with that uid gets it"
      inf "fix:  sudo sed -i '/^u:$g_uid:rw\$/d' $user_list && sudo systemctl restart incus-user.socket"
    elif ! grep -qx "user-$g_uid" <<<"$grants"; then
      no "$g_user has access and no project, and Incus would make one without box's limits"; inf "fix:  box revoke $g_user"
    elif owner="$(incus project show "user-$g_uid" 2>/dev/null </dev/null | made_for)" && [ -n "$owner" ] && [ "$owner" != "$g_user" ]; then
      no "$g_user has the access and the boxes of '$owner', who had uid $g_uid before"
      inf "fix:  box revoke $g_user   (then 'box grant $g_user' says what to do with the project)"
    else ok "$g_user, by a grant"; fi
  done <<<"$(sort -u <<<"$in_acl"$'\n'"$in_list")"
  [ -z "$hand" ] || inf "in the group 'incus', which opens nothing on a host with box:$hand   (box grant <user>)"
fi

# --- Cards of 'box gpu': said only where one is kept, or a box has one -------
if grep -qE '^[^|]*\|[^|]*\|[^|]*\|1\|' <<<"$gpu_cards" || grep -q '|half|' <<<"$gpu_cards" || grep -qE '^([^|]*\|){5}gpu\|' <<<"$gpu_held"; then
  head_ "Graphics cards"
  while IFS='|' read -r g_card _ g_driver g_kept _ _ g_why; do
    g_with="$(awk -F'|' -v slot="${g_card%.*}." 'index($7, slot) == 1 { print ($1 == "default" ? "" : $1 "/") $2 }' <<<"$gpu_held" | paste -sd' ')"
    case "$g_with" in *' '*)
      no "$g_card is in more than one box: $g_with. Started together, one loses it or the host hangs"
      inf "fix:  box gpu give <box> ${g_card#0000:}   (it takes the card off the others)" ;;
    esac
    if [ "$g_kept" = half ] && [ -z "$g_with" ]; then
      no "$g_card was left between the host and a box"; inf "fix:  box gpu take ${g_card#0000:}"
    elif [ "$g_kept" != 1 ]; then
      [ -z "$g_with" ] || inf "$g_card is in $g_with by hand: Incus gives it to the host at each stop (box gpu)"
    elif [ -n "$g_why" ]; then no "$g_card was given to boxes, but $g_why"
    elif [ "$g_driver" != vfio-pci ]; then
      no "$g_card was given to boxes, but its driver is ${g_driver:-none}: starting a box with it could hang the host"
      inf "see:  systemctl status box-gpu"
      inf "fix:  box gpu give ${g_with:-<box>} ${g_card#0000:}   (or: box gpu take ${g_card#0000:})"
    else ok "$g_card is kept for boxes (now: ${g_with:-none})"; fi
  done <<<"$gpu_cards"
  if grep -qE '^[^|]*\|[^|]*\|[^|]*\|1\|' <<<"$gpu_cards"; then
    is="$(systemctl is-enabled box-gpu.service 2>/dev/null)" || true
    [ "$is" = enabled ] || { no "box-gpu.service is ${is:-not enabled}, so the host's driver gets the card at the next boot"; inf "fix:  sudo systemctl enable box-gpu"; }
    if grep -qsx Y "${BOX_GPU_ROOT:-}/sys/module/vfio_iommu_type1/parameters/allow_unsafe_interrupts"; then
      no "vfio_iommu_type1.allow_unsafe_interrupts is on: a box with a card could send the host interrupts"
    fi
  fi
fi

# --- the box's DNS comes from the HOST's resolver. See issue #33. -----------
head_ "Host resolver — a box's DNS is forwarded through this"
hostns="$(grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ')"
inf "/etc/resolv.conf: ${hostns:-<none>}"
raw="$(incus network get boxnet raw.dnsmasq 2>/dev/null | tr '\n' ';')"
if [[ "$raw" == *no-resolv* ]]; then
  ok "boxnet has a pinned resolver (raw.dnsmasq: $raw)"
  inf "boxes do NOT inherit the host's resolver — good (issue #33)"
elif [ "$FRESH" = 1 ]; then
  # No boxnet, so there is nothing to pin YET. A VPN resolver on the host is
  # worth naming, but it is a fact about the host, not a fault in a stack
  # that does not exist — setup-host pins around it at creation.
  if printf '%s' "$hostns" | grep -qE '(^| )100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'; then
    inf "the host resolves via a CGNAT/Tailscale resolver ($hostns) — noted, not a fault:"
    inf "setup-host pins the box resolver to public upstreams, so boxes will not inherit it (issue #33)"
  else
    inf "no boxnet yet — 'box setup-host' pins its resolver at creation"
  fi
else
  # 100.64.0.0/10 is CGNAT — which is exactly Tailscale's range.
  if printf '%s' "$hostns" | grep -qE '(^| )100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'; then
    no "the host resolves via a CGNAT/Tailscale resolver ($hostns), and boxes INHERIT it — see issue #33"
    inf "· box DNS breaks whenever the tailnet's resolver does (this is what kills cold mints)"
    inf "· and tailnet names RESOLVE from inside a box, though box's firewall blocks connecting to them"
    inf "fix:  re-run:  box setup-host  (it pins the resolver)"
    inf "      or quick-test the pin alone:  box doctor --pin-dns"
  else
    inf "boxes inherit the host's resolver (unpinned — 'box setup-host' pins it)"
  fi
fi

if [ "$PIN" = 1 ]; then
  head_ "Pinning boxnet's resolver (issue #33)"
  # The servers of BOX_DNS stay (#359).
  if err="$(incus network get boxnet raw.dnsmasq 2>&1)" \
     && { mapfile -t dns < <(dns_servers <<<"$err"); [ "${#dns[@]}" -gt 0 ] || dns=(1.1.1.1 8.8.8.8); } \
     && err="$(network_set boxnet raw.dnsmasq="$(printf 'no-resolv\ndhcp-ignore-names\nno-hosts\nno-ident\n'; printf 'server=%s\n' "${dns[@]}")" 2>&1)"; then
    ok "set raw.dnsmasq: no-resolv + ${dns[*]} — dnsmasq now ignores /etc/resolv.conf"
    inf "a box's DNS no longer depends on the host's VPN state, and MagicDNS is out of the path"
    inf "now make a box. If it resolves names, this was the fault"
  else
    no "incus rejected raw.dnsmasq:"
    while IFS= read -r line; do inf "$line"; done <<<"$err"
    inf "please report this: https://github.com/heavy-duty/box/issues"
  fi
fi

head_ "Can a box actually resolve DNS?"
# Any box will do — the drill's names are not the only boxes on a host.
# Not a VM that has -1 processes: its agent is not up, so it cannot be asked (#339).
probe="$(incus list "user.box=1" --format csv --columns nsN 2>/dev/null \
         | awk -F, '$2 == "RUNNING" && $3 != "-1" { print $1; exit }')"
if [ -n "$probe" ] && [ "$FIX" != 1 ]; then
  # Stdin MUST be pinned to /dev/null: with a TTY on stdin, 'incus exec' goes
  # interactive and puts the terminal in raw mode — the probe hangs forever,
  # timeout's TERM never takes (hence -k), and ^C is forwarded INTO the box
  # instead of killing the script. The drill learned this in #22; same rule here.
  inf "probing inside '$probe' — this separates DNS from routing, which is the whole question:"
  inf "its resolv.conf: $(timeout --foreground -k 5 20 incus exec "$probe" -- sh -c 'grep -m2 nameserver /etc/resolv.conf' </dev/null 2>/dev/null | tr '\n' ' ')"

  # Routing is probed by ADDRESS against the public internet, NOT by pinging
  # the gateway: box-firewall.sh drops everything from a box to the host
  # except DNS/DHCP, so ICMP to 10.88.0.1 fails BY DESIGN on a healthy host.
  # A gateway ping here is a check that can only ever lie.
  if timeout --foreground -k 5 25 incus exec "$probe" -- curl -sS -m 10 -o /dev/null https://1.1.1.1 </dev/null 2>/dev/null; then
    routing=1; ok "reaches 1.1.1.1 by address — egress routing is fine"
  else
    routing=0; no "cannot reach 1.1.1.1 by address — egress routing is broken (this is not DNS)"
  fi

  if timeout --foreground -k 5 25 incus exec "$probe" -- getent hosts deb.debian.org </dev/null >/dev/null 2>&1; then
    ok "resolves deb.debian.org — DNS works"
    # The OTHER split from the one below: egress broken while DNS resolves is
    # #80's fingerprint — an impostor dnsmasq on a captured gateway address
    # keeps answering names (it forwards upstream via the default route)
    # while direct IP egress dies. The signature probe underneath answers it.
    if [ "$routing" = 0 ] && [ -z "${no_forward:-}" ] && ! blame_chains forward "what boxes send to the internet"; then
      inf "…egress broken while DNS resolves is #80's fingerprint — see the signature probe below"
    fi
  else
    no "CANNOT resolve deb.debian.org — this is exactly what kills cloud-init on every cold mint"
    # Egress by address was probed above. If it worked, the fault is purely
    # name resolution — i.e. the forwarder, i.e. issue #33.
    # First what can be seen in the rules (#362).
    if blame_chains input "the DNS and DHCP of boxes"; then
      # A rule that lets boxes in need not name boxnet, so it may be the forwarder all the same (#363).
      if [ "$routing" = 1 ]; then
        inf "if that is not it, the fault is the forwarder the box inherits from the host — issue #33."
        inf "test that fix:  box doctor --pin-dns   then make a box"
      else blame_chains forward "what boxes send to the internet" || true; fi
    elif [ "$routing" = 1 ]; then
      inf "…but it CAN reach 1.1.1.1 by address. So egress works and only NAME RESOLUTION is broken:"
      inf "the fault is the forwarder the box inherits from the host — issue #33."
      inf "test the fix:  box doctor --pin-dns   then make a box"
    elif ! blame_chains forward "what boxes send to the internet"; then
      inf "…and it cannot reach 1.1.1.1 by address either — so egress itself is broken, not just DNS."
    fi
  fi

  probe_sig "$probe"
else
  inf "no box to probe with (mint one, or run without --fix after a run)"
fi

head_ "Verdict"
if [ "$bad" -eq 0 ]; then
  if [ "$FRESH" = 1 ]; then
    printf '  %sfresh%s — no box stack on this host yet, and nothing dirty either.\n' "$C_G" "$C_0"
    printf '  run:  box setup-host\n\n'
  else
    printf '  %sclean%s — this host is fit to mint boxes.\n\n' "$C_G" "$C_0"
  fi
  exit 0
fi
printf '  %s%s problem(s)%s — this host is NOT fit to mint boxes.\n' "$C_R" "$bad" "$C_0"
# The verdict's advice has to be reachable (#227). Where --fix cannot reach a
# finding, say which one and why here rather than offering a command that
# leaves the count where it was: the two classes need different next moves —
# one is a flag, the other is stopping the boxes (or an operator).
if [ -n "$HELD" ]; then
  printf '  %s of them need the boxes down first — --fix will not touch:\n' \
    "$(printf '%s\n' "$HELD" | wc -l | tr -d ' ')"
  while IFS= read -r held_line; do printf '    · %s\n' "$held_line"; done <<<"$HELD"
fi
if [ "$FIX" = 1 ]; then
  if [ -n "$HELD" ]; then
    printf '  fixed what could be fixed; the line(s) above are yours to time.\n\n'
  else
    printf '  reverted what could be reverted; re-run doctor to confirm.\n\n'
  fi
else
  if [ -n "$HELD" ]; then
    printf '  the rest: most lines above name their fix. Some of them this does:  box doctor --fix\n\n'
  else
    printf '  most lines above name their fix. Some of them this does:  box doctor --fix\n\n'
  fi
fi
exit 1
