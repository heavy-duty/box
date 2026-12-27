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
# What teardown-host.sh does NOT cover, this does: instances the drill names
# but never tagged, instances of either tag generation, cached images, and
# (opt-in) the storage pool. teardown is the polite uninstall; this is the
# reset button for the staging server.
#
# NOT 'set -e': on a wipe, a step that finds nothing to remove is success,
# not failure. Every removal states what it did; silence is never trusted
# (the exit-code lesson, again).
#
# The file is one long 'removal && say "did X" || say "X failed"'. say always
# returns 0, so the C-may-run-when-A-is-true trap SC2015 warns about cannot fire
# here (same reasoning as drill.sh's ok/no).
# shellcheck disable=SC2015
set -u

YES=0; PURGE_STORAGE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1; shift ;;
    --purge-storage) PURGE_STORAGE=1; shift ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "wipe: unknown option: $1" >&2; exit 2 ;;
  esac
done

say()  { printf 'wipe: %s\n' "$*"; }

# The same choice as setup-host's: root needs no sudo, and a host whose root has
# a password may have none. Made before anything is deleted (#312).
if [ "$(id -u)" -eq 0 ]; then
  SUDO=""
elif command -v sudo >/dev/null 2>&1; then
  SUDO="sudo"
else
  echo "wipe: needs root, and 'sudo' was not found. Nothing was removed." >&2
  echo "       re-run this as root: $0" >&2
  exit 1
fi
PATH="$PATH:/usr/sbin:/sbin"   # nft and ufw, for a root who came by a plain 'su'

read_projects() {
  local inventory
  if ! inventory="$(timeout -k 5 30 incus project list --format csv --columns n </dev/null 2>/dev/null)" \
    || [ -z "$inventory" ]; then
    say "project inventory FAILED — cannot wipe or verify every project"
    return 1
  fi
  projects="$inventory"
}

if [ "$YES" -ne 1 ]; then
  cat <<EOF
This wipes EVERY trace of box/claudebox from this host ($(hostname)):
  · every instance tagged user.box=1 or user.claudebox=1
  · every instance the drill has ever named (drill, clone, archive, peer,
    twin, payroll, cbprobe, cbcopy, cbnotours, tpl)
  · networks boxnet + claudenet, ACLs box-isolate + claude-isolate
  · profiles box-profile + box-net + claude-dev
  · firewall units, scripts and nft tables of BOTH name generations
$( [ "$PURGE_STORAGE" = 1 ] && echo "  · the 'default' storage pool AND its cached images (--purge-storage)" \
                            || echo "  · (cached images are KEPT — the next mint stays fast; --purge-storage removes them with the pool)" )
Uncommitted work inside any box is LOST. Only do this on a drill host.
EOF
  [ -t 0 ] || { echo "wipe: no TTY to confirm on — pass --yes if you mean it." >&2; exit 2; }
  printf 'Continue? [y/N] '
  read -r reply
  case "$reply" in y|Y|yes) ;; *) echo "stopped."; exit 1 ;; esac
fi

# As in teardown-host: a sudo that refuses is found out before the boxes are
# gone, and an Incus that never answers does not hold the run up (#312).
$SUDO true || { say "root is needed, and sudo refused. Nothing was removed."; exit 1; }
has_incus=""; ! command -v incus >/dev/null || has_incus=1
incus() { timeout -k 5 120 incus "$@" </dev/null; }

[ -n "$has_incus" ] || { say "incus is not installed — nothing box-shaped can exist; only firewall crumbs checked."; }

if [ -n "$has_incus" ]; then
  read_projects || exit 1
  # --- instances: both tags, then every name the drill has ever used --------
  # One delete at a time — a multi-name 'incus delete' aborts at the first
  # missing name (drill trap 5).
  for project in $projects; do
    for tag in "user.box=1" "user.claudebox=1"; do
      for i in $(incus --project "$project" list "$tag" -f csv -c n 2>/dev/null); do
        timeout -k 5 60 incus --project "$project" delete -f "$i" >/dev/null 2>&1 \
          && say "deleted instance $i ($tag, project $project)" || say "instance $i in $project: delete FAILED — look at it by hand"
      done
    done
    for n in drill clone archive peer twin payroll cbprobe cbcopy cbnotours tpl; do
      incus --project "$project" info "$n" >/dev/null 2>&1 || continue
      timeout -k 5 60 incus --project "$project" delete -f "$n" >/dev/null 2>&1 \
        && say "deleted untagged drill instance $n (project $project)" || say "instance $n in $project: delete FAILED — look at it by hand"
    done
  done

  # --- profiles, networks, ACLs — both generations ---------------------------
  # Profiles are project-local. The old current-project-only loop left a
  # user-1001/box-net behind, which kept the shared boxnet bridge in use and
  # made wipe report a state it had no mechanism to clear (#263).
  for project in $projects; do
    for p in box-profile box-net claude-dev; do
      incus --project "$project" profile delete "$p" >/dev/null 2>&1 \
        && say "deleted profile $p (project $project)"
    done
  done
  for net in boxnet claudenet; do
    incus --project default network delete "$net" >/dev/null 2>&1 && say "deleted network $net"
  done
  for acl in box-isolate claude-isolate; do
    incus --project default network acl delete "$acl" >/dev/null 2>&1 && say "deleted ACL $acl"
  done

  # --- cached images: NOT wiped by default -----------------------------------
  # An image is upstream's artifact, content-addressed by fingerprint — not a
  # drill artifact. Deleting it buys zero cleanliness and costs the next mint
  # a full re-download. It only goes when the pool it lives in goes.
  if [ "$PURGE_STORAGE" = 1 ]; then
    # --- the pool (opt-in): lets setup-host's bootstrap run for real ---------
    # Images live in the pool and block its deletion — they go first.
    for f in $(incus image list -f csv -c f 2>/dev/null); do
      incus image delete "$f" >/dev/null 2>&1 && say "deleted image $f"
    done
    incus profile device remove default root >/dev/null 2>&1 && say "removed default profile's root device"
    if incus storage delete default >/dev/null 2>&1; then
      say "deleted storage pool 'default' — setup-host will rebuild it (btrfs where it can)"
    else
      incus storage show default >/dev/null 2>&1 \
        && say "pool 'default' NOT deleted — something still uses it: incus storage volume list default" \
        || say "no 'default' pool existed"
    fi
  fi
fi

# Whatever still holds boxnet may be running: its firewall stays (#312). An Incus
# that stopped answering has not said that boxnet is gone.
if [ -n "$has_incus" ] && ! timeout -k 5 30 incus --project default network list -f csv >/dev/null 2>&1; then
  say "NOT clean — Incus does not answer, so box's firewall was left in place"
  exit 1
fi
if incus --project default network show boxnet >/dev/null 2>&1 || ip link show boxnet >/dev/null 2>&1; then
  say "NOT clean — boxnet could not be deleted, so its firewall was left in place: incus network show boxnet"
  exit 1
fi

# --- firewall: units, scripts, nft tables, UFW and Docker crumbs -------------
for unit in box-firewall-early box-firewall claudebox-firewall; do
  $SUDO systemctl disable --now "$unit.service" >/dev/null 2>&1 && say "disabled $unit.service"
  $SUDO rm -f "/etc/systemd/system/$unit.service" "/usr/local/sbin/$unit"
done
$SUDO rm -f /etc/systemd/system/nftables.service.d/box.conf /run/box-firewall.lock
$SUDO rmdir /etc/systemd/system/nftables.service.d 2>/dev/null   # not when it holds others' files
$SUDO systemctl daemon-reload
for t in "inet box" "bridge box" "inet claudebox" "bridge claudebox"; do
  # shellcheck disable=SC2086 # the table spec is two words by design
  $SUDO nft delete table $t >/dev/null 2>&1 && say "deleted nft table $t"
done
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
  # xargs, for the quotes UFW prints around a comment.
  xargs $SUDO ufw <<<"$rule" >/dev/null && say "UFW: $rule"
done <<<"$(ufw_rules)"
if command -v docker >/dev/null; then
  for net in boxnet claudenet; do
    $SUDO iptables -D DOCKER-USER -i "$net" -j ACCEPT 2>/dev/null && say "removed DOCKER-USER -i $net"
    $SUDO iptables -D DOCKER-USER -o "$net" -j ACCEPT 2>/dev/null && say "removed DOCKER-USER -o $net"
  done
fi

# --- verdict: assert the ABSENCE, don't trust the removals' exit codes -------
left=""
if [ -n "$has_incus" ]; then
  read_projects || exit 1
  for project in $projects; do
    for tag in "user.box=1" "user.claudebox=1"; do
      [ -n "$(incus --project "$project" list "$tag" -f csv -c n 2>/dev/null)" ] && left="$left instances($tag@$project)"
    done
    for p in box-profile box-net claude-dev; do
      incus --project "$project" profile show "$p" >/dev/null 2>&1 && left="$left $p@$project"
    done
  done
  for net in boxnet claudenet; do incus --project default network show "$net" >/dev/null 2>&1 && left="$left $net"; done
fi
# Rules that cannot be read are not gone.
if ! command -v nft >/dev/null; then
  :
elif tables="$($SUDO nft list tables 2>/dev/null)"; then
  for t in "inet box" "bridge box" "inet claudebox" "bridge claudebox"; do
    grep -qxF "table $t" <<<"$tables" && left="$left nft:${t// /-}"
  done
else
  left="$left nft(cannot be read)"
fi
if ! rules="$(ufw_rules)"; then left="$left ufw(cannot be read)"
elif [ -n "$rules" ]; then left="$left ufw-rules"; fi
if [ -n "$left" ]; then
  say "NOT clean — still present:$left"
  exit 1
fi
say "clean — no trace of box or claudebox remains. The drill will rebuild everything."
