#!/usr/bin/env bash
# Reverse everything host/setup-host.sh created: all boxes, the boxnet network,
# the box-profile profile, and box's rules in UFW and Docker. The package stays, with
# its firewall and Incus, and can be removed after this (#332).
# Usage: ./host/teardown-host.sh [--yes]
#   --yes   skip the confirmation (BOX_YES=1 does the same), for automation
set -euo pipefail

yes=0
for arg in "$@"; do
  case "$arg" in
    --purge-incus) echo "teardown-host: --purge-incus is gone, as box's package needs Incus. All of it goes with: box uninstall --everything" >&2; exit 2 ;;
    --yes|-y) yes=1 ;;
    *) echo "teardown-host: unknown option: $arg" >&2; exit 2 ;;
  esac
done
[ -n "${BOX_YES:-}" ] && yes=1

# shellcheck source=SCRIPTDIR/as-root.sh
. "$(dirname "$0")/as-root.sh"
as_root "$0" ${BOX_YES:+--yes} "$@"
# shellcheck source=SCRIPTDIR/record.sh
. "$(dirname "$0")/record.sh"
[ -n "${BOX_EVERYTHING:-}" ] || no_uninstall   # which calls this one itself

echo "This removes ALL boxes (uncommitted work in them is lost), the"
echo "boxnet network and the box-profile profile. box itself and Incus stay."
if [ "$yes" -eq 1 ]; then
  echo "(confirmed non-interactively: --yes/BOX_YES)"
else
  # No terminal to ask on, and no consent given: refuse and say how to proceed,
  # rather than fall into 'read', hit instant EOF and abort with nothing but
  # "aborted" (#113). This must stay BELOW the --yes/BOX_YES arm above — the
  # order is the contract: consent given non-interactively still runs headless
  # (CI's uninstall drill depends on it), consent NOT given without a terminal is a usage error, exit 2, the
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
# Not beside a host setup, and not while the question stands. The uninstall has this lock.
if [ -z "${BOX_EVERYTHING:-}" ]; then
  exec {setup_lock}>"${BOX_RUN:-/run}/box-setup.lock"
  flock -n "$setup_lock" || { echo "A host setup is at work. This waits for it."; flock "$setup_lock"; }
fi
has_incus=""; ! command -v incus >/dev/null || has_incus=1
[ "${BOX_EVERYTHING:-}" != gone ] || has_incus=""   # the uninstall has purged it, and the client was here before (#363)
# What Incus does not say is not a "no": boxes that a broken Incus still has come
# back with it, so box's firewall stays until Incus says they are gone.
# shellcheck source=SCRIPTDIR/incus.sh
. "$(dirname "$0")/incus.sh"
# shellcheck source=SCRIPTDIR/disk.sh
. "$(dirname "$0")/disk.sh"
# shellcheck source=SCRIPTDIR/running.sh
. "$(dirname "$0")/running.sh"
no_answer="Incus does not answer, or not to you (see: incus project list)"

# A card given to a box is the operator's to take back, at a moment of their
# choosing: it loads the host's driver. Left here, no box would be there to do it.
cards="$(bash "$(dirname "$0")/gpu.sh" left)" || fail "cannot see whether this host still keeps a card for boxes. Nothing was removed."
if [ -n "$cards" ]; then
  # The second is for an Incus that is gone or broken: it asks nothing of it.
  fail "this host still keeps a card for boxes. Take it back first:
  box gpu take ${cards//$'\n'/$'\n'  box gpu take }
       If Incus does not answer: sudo bash $(cd "$(dirname "$0")" && pwd)/gpu.sh release <that address>. Nothing was removed."
fi

if [ -n "$has_incus" ]; then
  projects="$(incus project list -f csv -c n 2>/dev/null)" || projects=""
  grep -qE '^default( |$)' <<<"$projects" || fail "$no_answer. Nothing was removed."

  # By the same filter as 'box list': a tag from a profile makes a box too (#284).
  boxes="$(incus list user.box=1 -f csv -c n)" || fail "$no_answer. Nothing was removed."

  # What else is on boxnet is not this script's to delete: a granted user's boxes
  # and profile, or an instance, profile or network of the admin's own. Nor is an
  # instance that uses box-profile with a NIC of its own. Refused here, before
  # anything is gone (#312).
  nets="$(incus network list -f csv)" || fail "$no_answer. Nothing was removed."
  used=""
  if grep -q '^boxnet,' <<<"$nets"; then
    used="$(incus network show boxnet)" || fail "$no_answer. Nothing was removed."
  fi
  used+=$'\n'"$(incus profile show box-profile 2>/dev/null || true)"
  # Incus writes "?project=" behind everything that is not in the default project.
  others="$(sed -n 's|^ *- /1\.0/||p' <<<"$used" | grep -v '?' | sort -u | grep -vxF \
    -e networks/boxnet -e profiles/box-profile -e "instances/${boxes//$'\n'/$'\n'instances/}")" || true
  granted="$(sed -n 's|^ *- /1\.0/.*[?&]project=||p' <<<"$used" | sort -u)"
  if [ -n "$granted$others" ]; then
    echo "teardown-host: these still use boxnet or box-profile, so nothing was removed:" >&2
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

if [ -n "$has_incus" ]; then
  # Incus would lose track of snapshots, and then it cannot delete the box (#362).
  does="$(incus_does default read)" || fail "$no_answer. Nothing was removed."
  [ -z "$does" ] || fail "Incus is ${does//$'\n'/, }. Run this again when that has ended (see: incus operation list). Nothing was removed.$([[ "$does" != *exporting* ]] || echo $'\n'"       $(how_to_end -).")"
  # One delete at a time: a multi-name 'incus delete' aborts at the first missing
  # name.
  for i in $boxes; do
    echo "deleting instance $i"
    incus delete -f "$i" || fail "instance $i was not deleted, so box's firewall was left in place."
  done

  incus profile delete box-profile 2>/dev/null || true
  incus network delete boxnet 2>/dev/null || true
  # box's limits for the disks of the default project (#340): without box nobody keeps
  # them right, and they refuse every disk without a size.
  # Under the lock, as another box command may be writing them (#359).
  disk_lock || fail "the limits for the disks are still there. Run this again."
  have="$(incus project show default 2>/dev/null </dev/null)" || have=""
  ! grep -q '^  limits\.disk' <<<"$have" || timeout --foreground -k 5 120 incus project edit default <<<"$(grep -v '^  limits\.disk[.:]' <<<"$have")" \
    || fail "Incus keeps box's limits.disk on its default project. Run this again."
  disk_unlock

  # The verdict on those deletes. Whatever still holds boxnet may be running: its
  # firewall stays (#312).
  now="$(ask "profiles?recursion=1" name && ask "networks?recursion=1" name)" \
    || fail "$no_answer. box's firewall was left in place."
  left="$(grep -xE 'box-profile|boxnet' <<<"$now" | paste -sd' ')" || true
  [ -z "$left" ] || fail "Incus still has: $left. Something uses it, so its firewall was left in place.
       See what ('used_by'), remove that, then run this again: incus network show boxnet
       If that says 'managed: false', the bridge is left from an Incus that is gone: sudo ip link delete boxnet"
fi
! ip link show boxnet >/dev/null 2>&1 || fail "the bridge boxnet is still up, so its firewall was left in place.
       If Incus is gone, remove it, then run this again: sudo ip link delete boxnet"

# What 'box grant --share' wrote: with boxnet gone no tenant has a box left to
# share. The rule before the record, as in box revoke (#318).
sudoers_d="${BOX_SUDOERS_D:-/etc/sudoers.d}"; share_dir="${BOX_SHARE_DIR:-/etc/box/shares}"
[ ! -d "$sudoers_d" ] || find "$sudoers_d" -maxdepth 1 '(' -name 'box-share-*' -o -name '.box-share-*.tmp' ')' -delete
[ ! -d "$share_dir" ] || rm -rf -- "$share_dir"

# UFW's rules on boxnet, as 'ufw show added' has them: it lists the rules
# of a UFW that is off too, and those come back when it is turned on. Each is
# deleted by its own text, which UFW takes on or off. Captured, not piped (#102).
ufw_rules() {
  local added
  command -v ufw >/dev/null || return 0
  added="$(ufw show added 2>/dev/null)" || return 1
  sed -nE "/^ufw [^']* on boxnet( |\$)/{s/^ufw /delete /;s/^delete route /route delete /;p}" <<<"$added"
}
while IFS= read -r rule; do
  [ -n "$rule" ] || continue
  echo "UFW: ufw $rule"
  # xargs, for the quotes UFW prints around a comment.
  readarray -t words <<<"$(xargs printf '%s\n' <<<"$rule")"
  ufw "${words[@]}" </dev/null || echo "NOTE: a UFW rule is still there. Remove it: sudo ufw $rule" >&2
done <<<"$(ufw_rules)"
if command -v docker >/dev/null; then
  iptables -w -D DOCKER-USER -i boxnet -j ACCEPT 2>/dev/null || true
  iptables -w -D DOCKER-USER -o boxnet -j ACCEPT 2>/dev/null || true
fi

# "Complete" is said of what is seen to be gone.
left=""
rules="$(ufw_rules)" || fail "cannot read UFW's rules (ufw show added), so box's may still be there. Run this again."
[ -z "$rules" ] || left="${left:+$left, }UFW rules on box's bridge"
[ -z "$left" ] || fail "still there: $left. Remove that, then run this again."

rm -f "${BOX_DISK_LOCK:-/etc/box/disk.lock}" "${BOX_GPU_ROOT:-}/etc/box/gpu.lock"
rm -f "${BOX_VAR:-/var}/lib/box/stack"   # now the package can be removed
[ -z "${BOX_EVERYTHING:-}" ] || exit 0
if [ -n "$has_incus" ] && disk_load "" && disks="$(disk_sums "")"; then
  disks="$(awk -F'\t' '$1 == "disk" && $3 == "default" && $9 == "disk" { printf "%s%s", (n++ ? ", " : ""), $8 }' <<<"$disks")"
  [ -z "$disks" ] || echo "The extra disks stay, with their data: $disks (see: box disk)"
fi
echo "Teardown complete. box itself, its firewall and Incus are still installed. They go with: box uninstall --everything"
echo "box alone goes with: sudo apt purge box. After it 'sudo apt autoremove --purge' takes an Incus that came with box, and all that is in it. To keep that Incus, and its updates: sudo box uninstall --everything --keep-incus"
