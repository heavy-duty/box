#!/usr/bin/env bash
# Reverse everything host/setup-host.sh created — and everything its pre-0.4.0
# ancestor created, so one teardown cleans a host of any generation: all boxes
# (both tags), the boxnet/claudenet networks + ACLs, the
# box-profile/box-net/claude-dev profiles, and both generations of firewall
# units and nft tables. The box-net line is there for one release (#229 D7):
# a host torn down after an interrupted upgrade — the rename half-applied —
# must be left with nothing, and it comes out in the release after this one.
# Usage: ./host/teardown-host.sh [--purge-incus] [--yes]
#   --purge-incus  also apt-purge Incus itself (skipped if instances,
#                  volumes or buckets still exist on this host)
#   --yes          skip the confirmation (BOX_YES=1 does the same) — for
#                  automation: CI's uninstall drill and 'box uninstall
#                  --purge-host' run this unattended
set -euo pipefail

purge=false; yes=0
for arg in "$@"; do
  case "$arg" in
    --purge-incus) purge=true ;;
    --yes|-y) yes=1 ;;
    *) echo "teardown-host: unknown option: $arg" >&2; exit 2 ;;
  esac
done
[ -n "${BOX_YES:-}" ] && yes=1

# The same choice as setup-host's: root needs no sudo, and a host whose root has
# a password may have none. Made before anything is deleted (#312).
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "teardown-host: needs root, and 'sudo' was not found. Nothing was removed." >&2
  echo "       re-run this as root: $0" >&2
  exit 1
fi
PATH="$PATH:/usr/sbin:/sbin"   # nft and ufw, for a root who came by a plain 'su'
# shellcheck source=SCRIPTDIR/interrupt.sh
. "$(dirname "$0")/interrupt.sh"

echo "This removes ALL boxes (uncommitted work in them is lost), the"
echo "boxnet/claudenet networks, ACLs, profiles, and the box firewall rules"
echo "(both current and pre-0.4.0 names)."
$purge && echo "Incus itself will also be uninstalled, with all that it still has: images, networks, profiles, settings (--purge-incus)."
if [ "$yes" -eq 1 ]; then
  echo "(confirmed non-interactively: --yes/BOX_YES)"
else
  # No terminal to ask on, and no consent given: refuse and say how to proceed,
  # rather than fall into 'read', hit instant EOF and abort with nothing but
  # "aborted" (#113). This must stay BELOW the --yes/BOX_YES arm above — the
  # order is the contract: consent given non-interactively still runs headless
  # (CI's uninstall drill and 'box uninstall --purge-host --force' depend on
  # it), consent NOT given without a terminal is a usage error, exit 2, the
  # same shape as host/revoke-user.sh and install.sh. It also lands before the
  # first 'incus' call below, so the refusal needs no daemon.
  if [ ! -t 0 ]; then
    echo "teardown-host: refusing to run without a terminal to confirm on. --yes (or BOX_YES=1) means yes." >&2
    exit 2
  fi
  # EOF (Ctrl-D) refuses, out loud: unguarded, errexit would end the run on
  # this line and the 'aborted' below would never print (#111).
  read -rp "Continue? [y/N] " a || { echo "aborted"; exit 1; }
  case "$a" in y|Y) ;; *) echo "aborted"; exit 1 ;; esac
fi

fail() { echo "teardown-host: $1" >&2; exit 1; }
has_incus=""; ! command -v incus >/dev/null || has_incus=1
# What Incus does not say is not a "no": boxes that a broken Incus still has come
# back with it, so box's firewall stays until Incus says they are gone.
# shellcheck source=SCRIPTDIR/incus.sh
. "$(dirname "$0")/incus.sh"
apt_get() { $SUDO env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "$@"; }
no_answer="Incus does not answer, or not to you (see: incus project list)"

if [ -n "$has_incus" ]; then
  projects="$(incus project list -f csv -c n 2>/dev/null)" || projects=""
  grep -qE '^default( |$)' <<<"$projects" || fail "$no_answer. Nothing was removed."

  # Both tag generations, by the same filter as 'box list': a tag from a profile
  # makes a box too (#284).
  boxes="$(incus list user.box=1 -f csv -c n && incus list user.claudebox=1 -f csv -c n)" \
    || fail "$no_answer. Nothing was removed."
  boxes="$(sort -u <<<"$boxes")"

  # What else is on boxnet is not this script's to delete: a granted user's boxes
  # and profile, or an instance, profile or network of the admin's own. Nor is an
  # instance that uses box-profile with a NIC of its own. Refused here, before
  # anything is gone (#312).
  nets="$(incus network list -f csv)" || fail "$no_answer. Nothing was removed."
  used=""
  if grep -q '^boxnet,' <<<"$nets"; then
    used="$(incus network show boxnet)" || fail "$no_answer. Nothing was removed."
  fi
  used+=$'\n'"$(incus network acl show box-isolate 2>/dev/null || true)"   # another network can use it
  used+=$'\n'"$(incus profile show box-profile 2>/dev/null || true)"
  # Incus writes "?project=" behind everything that is not in the default project.
  others="$(sed -n 's|^ *- /1\.0/||p' <<<"$used" | grep -v '?' | sort -u | grep -vxF \
    -e networks/boxnet -e profiles/box-profile -e profiles/box-net -e profiles/claude-dev -e "instances/${boxes//$'\n'/$'\n'instances/}")" || true
  granted="$(sed -n 's|^ *- /1\.0/.*[?&]project=||p' <<<"$used" | sort -u)"
  if [ -n "$granted$others" ]; then
    echo "teardown-host: these still use boxnet, its ACL box-isolate or box-profile, so nothing was removed:" >&2
    awk 'NF { print "  " $0 "   (not of box: take those off it, or delete it)" }' <<<"$others" >&2
    for p in $granted; do
      if ! [[ "$p" =~ ^user-[0-9]+$ ]]; then
        echo "  project $p" >&2   # not one that box grant made
      elif name="$(id -nu "${p#user-}" 2>/dev/null)"; then
        echo "  project $p   (box revoke $name --purge)" >&2
      else
        # incus-user keeps the account's name in the project's description.
        name="$(incus project show "$p" 2>/dev/null | sed -n 's/^description: .* for "\(.*\)" (.*/\1/p' || true)"; name="${name:-<its old name>}"
        echo "  project $p   (its account is gone, and revoke needs it: sudo useradd -M -u ${p#user-} $name; box revoke $name --purge)" >&2
      fi
    done
    exit 1
  fi
fi

# A sudo that refuses is found out here, not after the boxes are gone.
$SUDO true || fail "root is needed, and sudo refused. Nothing was removed."

if [ -n "$has_incus" ]; then
  # One delete at a time: a multi-name 'incus delete' aborts at the first missing
  # name.
  for i in $boxes; do
    echo "deleting instance $i"
    incus delete -f "$i" || fail "instance $i was not deleted, so box's firewall was left in place."
  done

  incus profile delete box-profile 2>/dev/null || true
  incus profile delete box-net 2>/dev/null || true       # pre-0.10.0 name (#229)
  incus profile delete claude-dev 2>/dev/null || true    # legacy, pre-0.4.0
  incus network delete boxnet 2>/dev/null || true
  incus network delete claudenet 2>/dev/null || true     # legacy, pre-0.4.0
  incus network acl delete box-isolate 2>/dev/null || true
  incus network acl delete claude-isolate 2>/dev/null || true   # legacy

  # The verdict on those deletes. Whatever still holds boxnet may be running: its
  # firewall stays (#312).
  now="$(incus profile list -f csv && incus network list -f csv && incus network acl list -f csv)" \
    || fail "$no_answer. box's firewall was left in place."
  left="$(cut -d, -f1 <<<"$now" | grep -xE 'box-profile|box-net|claude-dev|boxnet|claudenet|box-isolate|claude-isolate' | paste -sd' ')" || true
  [ -z "$left" ] || fail "Incus still has: $left. Something uses it, so its firewall was left in place.
       See what ('used_by'), remove that, then run this again: incus network show boxnet
       If that says 'managed: false', the bridge is left from an Incus that is gone: sudo ip link delete boxnet"
fi
! ip link show boxnet >/dev/null 2>&1 || fail "the bridge boxnet is still up, so its firewall was left in place.
       If Incus is gone, remove it, then run this again: sudo ip link delete boxnet"

# Boot-persistence units — both generations — and what keeps Incus on 7.0 and
# updated: the timer with its service, script and state (#323), the drop-in, the
# apt source and the pin (#317).
incus_files="/usr/local/sbin/box-incus-update /var/lib/box/incus-update
  /etc/systemd/system/box-incus-update.service /etc/systemd/system/box-incus-update.timer
  /etc/systemd/system/incus-startup.service.d/box.conf
  /etc/apt/sources.list.d/box-backports.sources /etc/apt/preferences.d/box-incus.pref"
# BOX_EVERYTHING is from uninstall.sh, which takes Incus and box's tree after this, or
# keeps Incus with its updates (#321).
[ "${BOX_EVERYTHING:-}" != incus-kept ] || incus_files="${incus_files%%/etc/apt/*}"
$SUDO systemctl disable --now box-incus-update.timer 2>/dev/null || true
$SUDO systemctl disable --now box-firewall-early.service 2>/dev/null || true
$SUDO systemctl disable --now box-firewall.service 2>/dev/null || true
$SUDO systemctl disable --now claudebox-firewall.service 2>/dev/null || true
# shellcheck disable=SC2086  # a list of paths, none with a space
$SUDO rm -f $incus_files \
           /etc/systemd/system/box-firewall.service /usr/local/sbin/box-firewall \
           /etc/systemd/system/box-firewall-early.service /run/box-firewall.lock \
           /etc/systemd/system/nftables.service.d/box.conf \
           /etc/systemd/system/claudebox-firewall.service /usr/local/sbin/claudebox-firewall
$SUDO rmdir /etc/systemd/system/nftables.service.d /etc/systemd/system/incus-startup.service.d /var/lib/box 2>/dev/null || true   # not when it holds others' files
$SUDO systemctl daemon-reload

# What 'box grant --share' wrote: with boxnet gone no tenant has a box left to
# share. The rule before the record, as in box revoke (#318).
sudoers_d="${BOX_SUDOERS_D:-/etc/sudoers.d}"; share_dir="${BOX_SHARE_DIR:-/etc/box/shares}"
[ ! -d "$sudoers_d" ] || $SUDO find "$sudoers_d" -maxdepth 1 '(' -name 'box-share-*' -o -name '.box-share-*.tmp' ')' -delete
[ ! -d "$share_dir" ] || $SUDO rm -rf -- "$share_dir"

# UFW's rules on either bridge, as 'ufw show added' has them: it lists the rules
# of a UFW that is off too, and those come back when it is turned on. Each is
# deleted by its own text, which UFW takes on or off. Captured, not piped (#102).
ufw_rules() {
  local added
  command -v ufw >/dev/null || return 0
  added="$($SUDO ufw show added 2>/dev/null)" || return 1
  sed -nE "/^ufw [^']* on (boxnet|claudenet)( |\$)/{s/^ufw /delete /;s/^delete route /route delete /;p}" <<<"$added"
}
while IFS= read -r rule; do
  [ -n "$rule" ] || continue
  echo "UFW: ufw $rule"
  # xargs, for the quotes UFW prints around a comment.
  readarray -t words <<<"$(xargs printf '%s\n' <<<"$rule")"
  $SUDO ufw "${words[@]}" </dev/null || echo "NOTE: a UFW rule is still there. Remove it: sudo ufw $rule" >&2
done <<<"$(ufw_rules)"
$SUDO nft delete table inet box 2>/dev/null || true
$SUDO nft delete table bridge box 2>/dev/null || true
$SUDO nft delete table inet claudebox 2>/dev/null || true      # legacy
$SUDO nft delete table bridge claudebox 2>/dev/null || true    # legacy
if command -v docker >/dev/null; then
  for net in boxnet claudenet; do
    $SUDO iptables -w -D DOCKER-USER -i "$net" -j ACCEPT 2>/dev/null || true
    $SUDO iptables -w -D DOCKER-USER -o "$net" -j ACCEPT 2>/dev/null || true
  done
fi

# "Complete" is said of what is seen to be gone.
left=""
if command -v nft >/dev/null; then
  tables="$($SUDO nft list tables)" || fail "cannot read the nft rules, so box's may still be there. Run this again."
  left="$(grep -xE 'table (inet|bridge) (box|claudebox)' <<<"$tables" | paste -sd' ')" || true
fi
rules="$(ufw_rules)" || fail "cannot read UFW's rules (ufw show added), so box's may still be there. Run this again."
[ -z "$rules" ] || left="${left:+$left, }UFW rules on box's bridge"
for f in $incus_files; do [ ! -e "$f" ] || left="${left:+$left, }$f"; done
[ -z "$left" ] || fail "still there: $left. Remove that, then run this again."

if $purge && [ -n "$has_incus" ]; then
  # In every project, volumes and buckets too: a purge deletes /var/lib/incus (#312).
  volumes=""; read_all=1
  others="$(incus list --all-projects -f csv -c n)" && pools="$(incus storage list -f csv -c n)" || read_all=""
  for pool in ${read_all:+$pools}; do
    list="$(incus storage volume list "$pool" --all-projects -f csv -c tn)" || { read_all=""; break; }
    buckets="$(incus storage bucket list "$pool" --all-projects -f csv -c n)" || { read_all=""; break; }
    volumes+="$(sed -n "s|^custom,|$pool/|p" <<<"$list") $(sed -n "s|.|$pool/&|p" <<<"$buckets") "
  done
  volumes="$(xargs <<<"$volumes")"
  if [ -z "$read_all" ]; then
    echo "NOTE: could not read which instances, volumes and buckets remain on this host — leaving Incus installed."
  elif [ -n "$others" ]; then
    echo "NOTE: $(wc -l <<<"$others") non-box instance(s) remain on this host, in all projects — leaving Incus installed."
  elif [ -n "$volumes" ]; then
    echo "NOTE: storage volumes or buckets remain on this host, and removing Incus would delete them — leaving Incus installed: $volumes"
  else
    # Debian's 'incus' is a metapackage: the data goes with incus-base, whose removal
    # leaves the daemon running and skips what is mounted. So stop it first: that
    # unmounts the pools (#312).
    # Whatever ends this halfway, the next run needs an Incus that answers.
    trap 'no_interrupt; $SUDO systemctl start incus.socket incus-user.socket 2>/dev/null || true' EXIT
    $SUDO systemctl stop incus-startup.service incus-user.service incus-user.socket incus.service incus.socket ||
      fail "box is gone from this host, but Incus did not stop, so it stays installed. Run this again."
    # The client too: a run after this one would take it for an Incus that is broken.
    apt_get purge -y incus incus-base incus-client ||
      fail "box is gone from this host, but Incus was not uninstalled: apt says why above. Run this again. Where Incus no longer answers: sudo apt-get purge incus incus-base incus-client"
    trap - EXIT
    apt_get autoremove -y || echo "NOTE: Incus is uninstalled, but not all that came with it. Remove that: sudo apt-get autoremove"
    has_incus=""
  fi
fi
[ -z "$has_incus" ] || [[ "${BOX_EVERYTHING:-}" = incus-@(goes|kept) ]] || echo "Incus stays, and nothing updates it now: box's daily update went with its apt source and pin (#317)."

[ -z "${BOX_EVERYTHING:-}" ] || exit 0
echo "Teardown complete. (The box install tree itself remains — 'box uninstall' removes it, with a zero-residue check.)"
