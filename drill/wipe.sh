#!/usr/bin/env bash
# wipe.sh — scorched earth for drill hosts. Remove EVERY trace of box and of
# pre-0.4.0 claudebox, so the next drill run starts from a truly bare host and
# its verdict means something.
#
#   bash drill/wipe.sh                   # asks first; KEEPS cached images (an
#                                        # image is upstream's artifact — wiping
#                                        # it buys nothing but a re-download)
#   bash drill/wipe.sh --yes             # no prompt
#   bash drill/wipe.sh --purge-storage   # also delete the 'default' storage
#                                        # pool (and the images inside it), so
#                                        # setup-host exercises its bootstrap (#29)
#
# It runs host/teardown-host.sh, and does what that does not: boxes and box's
# profiles in EVERY project, instances the drill names but never tagged, and
# (opt-in) the storage pool with its images.
#
# NOT 'set -e': on a wipe, a step that finds nothing to remove is success,
# not failure. Every removal states what it did; silence is never trusted
# (the exit-code lesson, again).
#
# The file is one long 'removal && say "did X" || say "X failed"'. say always
# returns 0, so the C-may-run-when-A-is-true trap SC2015 warns about cannot fire
# here (same reasoning as drill.sh's ok/no).
# shellcheck disable=SC2015
set -uo pipefail

YES=0; PURGE_STORAGE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1; shift ;;
    --purge-storage) PURGE_STORAGE=1; shift ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "wipe: unknown option: $1" >&2; exit 2 ;;
  esac
done

NAMES="drill clone archive peer twin payroll cbprobe cbcopy cbnotours cbopen cbcut cbhost cbreach tpl codex grok"   # every one the drill has ever used
PROFILES="box-profile box-net claude-dev"

say()  { printf 'wipe: %s\n' "$*"; }

# shellcheck source=SCRIPTDIR/../host/interrupt.sh
. "$(dirname "$0")/../host/interrupt.sh"

# teardown-host.sh needs root. Found out here, before the boxes are gone (#312).
[ "$(id -u)" -eq 0 ] || sudo true || { say "root is needed, and sudo refused or is not there. Nothing was removed."; exit 1; }

has_incus=""; ! command -v incus >/dev/null || has_incus=1
# shellcheck source=SCRIPTDIR/../host/incus.sh
. "$(dirname "$0")/../host/incus.sh"

read_projects() {   # without the " (current)" that Incus puts behind one
  projects="$(incus project list -f csv -c n 2>/dev/null | sed 's/ .*//')" && [ -n "$projects" ] && return 0
  say "project inventory FAILED — Incus does not answer, or not to you (see: incus project list), so this cannot wipe or verify every project"
  return 1
}

# What goes is named before the question, and nothing else goes (#312): an instance
# with a name of the drill's may be somebody's own.
found=""   # "<project> <instance> <why>" a line
if [ -n "$has_incus" ]; then
  read_projects || exit 1
  for project in $projects; do
    tagged="$(incus --project "$project" list user.box=1 -f csv -c n && incus --project "$project" list user.claudebox=1 -f csv -c n)" \
      && all="$(incus --project "$project" list -f csv -c n)" \
      || { say "cannot list the instances of project $project. Nothing was removed."; exit 1; }
    tagged="$(sort -u <<<"$tagged")"
    for i in $tagged; do found+="$project $i (a box)"$'\n'; done
    for n in $NAMES; do
      if grep -qxF "$n" <<<"$all" && ! grep -qxF "$n" <<<"$tagged"; then
        found+="$project $n (NOT a box: it only has a name of the drill's)"$'\n'
      fi
    done
  done
fi

cat <<EOF
This wipes EVERY trace of box/claudebox from this host ($(hostname)), in every project:
  · these instances, by project and name:
$(sed '/./!d; s/^/      /' <<<"${found:-none}")
  · networks boxnet + claudenet, ACLs box-isolate + claude-isolate
  · profiles $PROFILES
  · firewall units, scripts and nft tables of BOTH name generations
$( [ "$PURGE_STORAGE" = 1 ] && echo "  · the 'default' storage pool AND every image of the default project, your own ones too (--purge-storage)" \
                            || echo "  · (cached images are KEPT — the next mint stays fast; --purge-storage removes them with the pool)" )
Uncommitted work inside any of them is LOST. Only do this on a drill host.
EOF
if [ "$YES" -ne 1 ]; then
  [ -t 0 ] || { echo "wipe: no TTY to confirm on — pass --yes if you mean it." >&2; exit 2; }
  printf 'Continue? [y/N] '
  read -r reply
  case "$reply" in y|Y|yes) ;; *) echo "stopped."; exit 1 ;; esac
fi

if [ -n "$has_incus" ]; then
  # One delete at a time — a multi-name 'incus delete' aborts at the first
  # missing name (drill trap 5).
  while read -r project i _; do
    [ -n "$i" ] || continue
    incus --project "$project" delete -f "$i" >/dev/null 2>&1 \
      && say "deleted instance $i (project $project)" || say "instance $i in $project: delete FAILED — look at it by hand"
  done <<<"$found"
  for project in $projects; do
    # Profiles are project-local, and one in any project keeps the shared boxnet
    # in use (#263).
    for p in $PROFILES; do
      incus --project "$project" profile delete "$p" >/dev/null 2>&1 \
        && say "deleted profile $p (project $project)"
    done
  done
fi

bash "$(dirname "$0")/../host/teardown-host.sh" --yes \
  || { say "NOT clean — teardown-host.sh stopped, see above. What this script deleted before it is gone"; exit 1; }

[ -n "$has_incus" ] || { say "clean — Incus is not installed, so no box can exist"; exit 0; }

left=""
# An image is upstream's artifact, content-addressed by fingerprint — not a drill
# artifact. Deleting it buys zero cleanliness and costs the next mint a full
# re-download. It only goes when the pool it lives in goes, and before it: it
# blocks the pool's deletion.
if [ "$PURGE_STORAGE" = 1 ]; then
  for f in $(incus image list -f csv -c f 2>/dev/null); do
    incus image delete "$f" >/dev/null 2>&1 && say "deleted image $f"
  done
  incus profile device remove default root >/dev/null 2>&1 && say "removed default profile's root device"
  if incus storage delete default >/dev/null 2>&1; then
    say "deleted storage pool 'default' — setup-host will rebuild it (btrfs where it can)"
  elif incus storage show default >/dev/null 2>&1; then
    say "pool 'default' NOT deleted — something still uses it: incus storage volume list default"
    left=" pool:default"
  else
    say "no 'default' pool existed"
  fi
fi

# --- verdict: assert the ABSENCE, don't trust the removals' exit codes -------
# Of what only this script removes: teardown-host.sh has looked at the rest. A
# project that cannot be read is not clean.
read_projects || exit 1
for project in $projects; do
  [[ "$project" != user-* ]] || say "granted project $project stays: box revoke <user with uid ${project#user-}> --purge"
  tagged="$(incus --project "$project" list user.box=1 -f csv -c n && incus --project "$project" list user.claudebox=1 -f csv -c n)" \
    && names="$(incus --project "$project" list -f csv -c n && incus --project "$project" profile list -f csv | cut -d, -f1)" \
    || { left="$left $project(cannot be read)"; continue; }
  for n in $tagged; do left="$left $n@$project"; done
  for n in $NAMES $PROFILES; do
    ! grep -qxF -- "$n" <<<"$names" || left="$left $n@$project"
  done
done
if [ -n "$left" ]; then
  say "NOT clean — still present:$left"
  exit 1
fi
say "clean — no instance, profile, network, ACL, nftables table or UFW rule of box or claudebox is left. The drill will rebuild them."
