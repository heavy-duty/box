#!/usr/bin/env bash
# multiuser.sh — the restricted-tier rehearsal (#74): does 'box grant' give a
# plain incus-group user their own boxes, on the hardened boxnet, with no view
# of anyone else's — measured live, from both sides of the socket?
#
#   sudo BOX_MULTIUSER_REHEARSAL=1 bash drill/multiuser.sh --yes
#
# It creates two throwaway system users, grants them the tier through the real
# 'box grant', mints real boxes as them, probes the isolation contract from
# INSIDE those boxes, revokes one user, and deletes everything it made. Root
# only, and opt-in twice (the env gate and the prompt): it edits the group
# database and the daemon's project list, which is nothing to do casually.
#
# Criteria (a)-(f) are issue #74's acceptance gate, kept under their letters;
# (g)-(l) are what the Task-0 findings added: the network CONTRACT is the
# tier's whole point, so it is measured, never assumed.
#
#   a. an incus-group user is auto-confined to their own project
#   b. they can box new / list / exec / snapshot / restore / clone their own box
#   c. they cannot see another user's boxes
#   d. the same box name in two projects does not collide
#   e. they can open a door to their own box with box expose, and nobody else
#      can use it (#324)
#   f. box setup-host / box doctor answer with the honest restricted note
#   g. their boxes ride boxnet and carry the full isolation contract
#   h. the private incusbr-<uid> escape hatch is closed (boxnet is the ONLY network)
#   i. (folded into b: snapshot / restore / clone)
#   k. the grant survives an incus-user restart
#   l. box revoke --purge removes the user's world and touches nobody else's
#   m. a RAW attach to boxnet (no box-profile profile) keeps every network- and
#      host-owned control — the scoped guarantee, measured (#75 review)
#   n. a grant that fails is fail-closed: a fresh user gets no group,
#      pre-existing member warned loudly, re-run converges (#75 review)
#   o. an incus-admin-ONLY member is provisioned for real: the group step
#      opens incus-user's socket, the lazy project appears, and dropping
#      incus-admin lands them in it with no re-grant (#99, #101 review)
#   p. the fleet word 'all' stops at the tier boundary, in BOTH directions: a
#      restricted user's 'box down all' acts on their own box and leaves the
#      other user's RUNNING, an admin's stops the admin's own box in 'default'
#      and reaches into no user-<uid> project, and 'all' is refused as a box
#      name (#179)
#   q. a SERVICE grant (#281): a --system user with no home and no shell is
#      granted, its project is marked a service with managed disks only, a
#      host-path disk is refused from its side, it mints on boxnet, and
#      --service refuses an incus-admin member
#
# ok/no/note return 0 by design — the 'A && ok || no' idiom below is the
# same one drill.sh is built on (and the reason for the SC2015 disable).
# shellcheck disable=SC2015
set -u

YES=0; KEEP=0; MODE=()
DISK=(--disk 5GiB); SHARE=(--disk 20GiB)   # a box, and a grant: both count in full (#340)
for a in "$@"; do
  case "$a" in
    --yes) YES=1 ;;
    --keep) KEEP=1 ;;
    --container) MODE=(--container) ;;   # CI / kvm-less hosts: don't wait on a VM
    *) echo "usage: sudo BOX_MULTIUSER_REHEARSAL=1 bash drill/multiuser.sh [--yes] [--container] [--keep]" >&2; exit 2 ;;
  esac
done

[ "${BOX_MULTIUSER_REHEARSAL:-}" = 1 ] || {
  echo "multiuser.sh: this rehearsal creates system users and edits the group database." >&2
  echo "opt in explicitly:  sudo BOX_MULTIUSER_REHEARSAL=1 bash drill/multiuser.sh --yes" >&2
  exit 2
}
# This host's Incus, whatever root's client has saved (#312). The rehearsal users'
# own project is Incus's choice, so they do not get the variable.
export INCUS_PROJECT=default INCUS_REMOTE=local
# shellcheck source=SCRIPTDIR/interrupt.sh
. "$(dirname "$0")/interrupt.sh"
# shellcheck source=SCRIPTDIR/ask-dns.sh
. "$(dirname "$0")/ask-dns.sh"
runuser() { env -u INCUS_PROJECT runuser "$@"; }

[ "$(id -u)" -eq 0 ] || { echo "multiuser.sh: root only (it creates users and grants tiers)." >&2; exit 1; }
command -v box >/dev/null || { echo "multiuser.sh: no 'box' on PATH — the tier needs the global install (#71): sudo bash install.sh" >&2; exit 1; }
command -v incus >/dev/null || { echo "multiuser.sh: incus is not installed — box setup-host first." >&2; exit 1; }
incus network show boxnet >/dev/null 2>&1 || { echo "multiuser.sh: no boxnet — box setup-host first." >&2; exit 1; }

if [ "$YES" -ne 1 ]; then
  [ -t 0 ] || { echo "multiuser.sh: no terminal to confirm on — pass --yes." >&2; exit 2; }
  printf 'multiuser.sh: create users (boxdrill1 to boxdrill5, boxdrillsvc, boxdrillm, boxdrillo), grant them the tier, mint boxes as them, then delete it all, accounts and homes too? [y/N] '
  read -r reply
  case "$reply" in y|Y|yes|YES|Yes) : ;; *) echo "aborted."; exit 1 ;; esac
fi

# Colour resolved once, and dropped for NO_COLOR (set, any value) or a stdout
# that is not a terminal (#152). This run's verdicts are transcribed into a
# release record — drills/README.md's worked example quotes criterion (m) from
# exactly here — and escape codes in that transcription are noise.
if [ -n "${NO_COLOR+x}" ] || [ ! -t 1 ]; then
  C_G=''; C_R=''; C_Y=''; C_B=''; C_0=''
else
  C_G=$'\033[32m'; C_R=$'\033[31m'; C_Y=$'\033[33m'; C_B=$'\033[1m'; C_0=$'\033[0m'
fi
pass=0; fail=0; findings=(); audit=()
ok()   { printf '  %sPASS%s  %s\n' "$C_G" "$C_0" "$*"; pass=$((pass+1)); }
no()   { printf '  %sFAIL%s  %s\n' "$C_R" "$C_0" "$*"; fail=$((fail+1)); findings+=("FAIL: $*"); }
note() { printf '  %sNOTE%s  %s\n' "$C_Y" "$C_0" "$*"; findings+=("NOTE: $*"); }
inf()  { printf '        %s\n' "$*"; }
phase(){ printf '\n%s══ %s%s\n' "$C_B" "$*" "$C_0"; }
aud()  { audit+=("$*"); }

U1=boxdrill1; U2=boxdrill2
# The admin's OWN box, minted in 'default' by criterion (p) and removed by it.
# Named up here because cleanup() refers to it and this file runs under set -u.
ADMINBOX=drill-admin

# Run as a rehearsal user. runuser resets HOME/USER to the target (we are
# root), and stdin is pinned: an incus with a terminal can go interactive and
# wedge the run forever — the drill's oldest trap, honored here.
as_u() { local u="$1"; shift; runuser -u "$u" -- "$@" </dev/null; }

# No instance of a foreign project in the list, and one that is there refused by
# name. Incus 7 answers the list with an empty one and exit status 0 (#317), so
# what it says is read.
blind_to() {   # blind_to <user> <project> <an instance in it>
  incus info "$3" --project "$2" >/dev/null 2>&1 </dev/null || return 1
  ! as_u "$1" incus list --project "$2" --format csv --columns n 2>/dev/null | grep -q . \
    && ! as_u "$1" incus info "$3" --project "$2" >/dev/null 2>&1
}

# A criterion measured by drill/door.sh, which prints nine verdicts (#324).
doors() {   # doors <criterion> <box> <user> [<tenant>]
  local c="$1" line n=0; shift
  while IFS= read -r line; do
    case "$line" in
      "ok "*) n=$((n + 1)); ok "($c) ${line#ok }" ;;
      "no "*) n=$((n + 1)); no "($c) ${line#no }" ;;
      *) inf "$line" ;;
    esac
  done < <(timeout -k 30 900 bash "$(dirname "$0")/door.sh" "$@" 2>&1 </dev/null)
  [ "$n" -eq 9 ] || no "($c) drill/door.sh gave $n verdicts of 9"
}

# Feed one command to an interactive box entry path without granting it a
# terminal. Both `sudo -i` (box shell) and `bash -l` (box root) read the pipe;
# pinning `exit` keeps a changed shell startup from waiting on runner stdin.
entry_uid_as_u() { # entry_uid_as_u <user> <shell|root> <box> [box flags…]
  local u="$1" verb="$2" b="$3"; shift 3
  printf 'id -u\nexit\n' | runuser -u "$u" -- box "$verb" "$@" "$b" 2>/dev/null \
    | tr -d '\r' | grep -E '^[0-9]+$' | tail -1
}

# Probe a TCP door from INSIDE a box and answer reachable/refused/dropped by
# reading curl's MESSAGE, never its exit code (drill.sh's box_probe, scoped
# down): "refused" means a packet ARRIVED and was answered — which, for an
# isolation probe, is a failure wearing polite clothes. Silence is the pass.
probe_from() {  # probe_from <user> <box> <url>
  local u="$1" b="$2" url="$3" out rc
  out="$(as_u "$u" timeout -k 5 30 incus exec "$b" -- curl -sS -m 15 -o /dev/null "$url" 2>&1)"; rc=$?
  # Silence + success is the only 'reachable': when the OUTER timeout kills a
  # wedged exec (the #26 shape), curl never spoke — empty output with rc 124
  # must not read as an open door.
  case "$rc:$out" in
    0:) echo reachable ;;
    *Connection\ refused*) echo refused ;;
    *) echo dropped ;;
  esac
}

# For probes whose PASS is "reachable": one retry. A nested-virt host can
# blow a first TLS handshake on timing alone, and a rehearsal that cries
# broken-egress over that teaches people to ignore it. Isolation probes never
# retry — for them silence is the pass, and silence is not flaky.
probe_up() { # probe_up <user> <box> <url>
  local r; r="$(probe_from "$@")"
  [ "$r" = reachable ] || r="$(probe_from "$@")"
  echo "$r"
}

# A wedged graceful stop must be a named rehearsal failure, not the job's last
# line 30 minutes later. PR #209 bought this bound: the admin half of (p)
# reached `box down all`, then Incus left that client waiting until Actions
# cancelled the whole job at its 40-minute ceiling. Keep box's real exit status
# when it answers; on the timeout, preserve enough state to tell a guest that
# refused shutdown from a daemon operation that wedged, then force-stop only
# as recovery so the remaining criteria and cleanup can still report.
# Recovery stays on raw incus, not `box down --force`, because it runs only after `box down all` exceeded its bound and must not depend on the verb whose failure it survives.
bounded_admin_down() { # bounded_admin_down <box>
  local b="$1" out rc ops guest capture
  capture="$(mktemp)"
  timeout -k 5 60 box down all >"$capture" 2>&1; rc=$?
  out="$(cat "$capture")"
  rm -f "$capture"
  if [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ]; then
    printf '%s\n' "$out"
    return "$rc"
  fi
  ops="$(timeout -k 2 10 incus operation list --format csv 2>&1 || true)"
  guest="$(timeout -k 2 10 incus exec "$b" -- systemctl list-jobs --no-legend 2>&1 || true)"
  printf 'box: admin fleet stop exceeded 60s (rc=%s)\n' "$rc" >&2
  printf 'box: incus operations: %s\n' "${ops:-<no answer>}" >&2
  printf 'box: guest systemd jobs: %s\n' "${guest:-<no answer>}" >&2
  timeout -k 5 30 incus stop "$b" --force >/dev/null 2>&1 || true
  return "$rc"
}

# The hardened network's gateway and prefix, read off the network — never
# hardcoded, because BOX_SUBNET moves the whole subnet now (#80).
boxnet_gw()  { incus network get boxnet ipv4.address 2>/dev/null | cut -d/ -f1; }
boxnet_pfx() { local gw; gw="$(boxnet_gw)"; printf '%s.' "${gw%.*}"; }

# Criterion (p) runs 'box down all' as root, and deletes its own box: neither may
# hit a box that is somebody's (#312).
busy="$(incus list user.box=1 -f csv -c ns)" || { echo "multiuser.sh: Incus does not answer. Nothing was changed." >&2; exit 1; }
busy="$(grep -E ",RUNNING\$|^$ADMINBOX," <<<"$busy" | cut -d, -f1 | paste -sd' ')" || true
if [ -n "$busy" ]; then
  echo "multiuser.sh: the rehearsal stops every box of the default project and deletes $ADMINBOX, and there are: $busy" >&2
  echo "  Nothing was changed. Stop the running ones first (box down <box>), and remove or rename $ADMINBOX." >&2
  exit 1
fi

cleanup() {
  no_interrupt
  rm -rf "$FILES"
  [ "$KEEP" = 1 ] && { echo "(--keep: users and boxes left for inspection)"; return; }
  echo
  echo "── cleanup"
  # (p)'s admin-owned box lives in 'default', which no 'box revoke --purge'
  # below will ever reach. (p) removes it itself; this is the copy that runs
  # when the drill dies before it gets there.
  box rm "$ADMINBOX" --force >/dev/null 2>&1 \
    && echo "  removed the admin's $ADMINBOX (criterion p)"
  systemctl stop boxdrill-svc >/dev/null 2>&1 || true
  incus project delete boxdrill-shared >/dev/null 2>&1 || true
  for u in boxdrillm boxdrillo; do id "$u" >/dev/null 2>&1 && userdel -r "$u" >/dev/null 2>&1; done
  groupdel boxdrillgrp >/dev/null 2>&1 || true
  rm -f /etc/sudoers.d/box-share-boxdrillsvc /etc/box/shares/boxdrillsvc
  for u in "$U1" "$U2" boxdrill3 boxdrill4 boxdrill5 boxdrillsvc; do
    id "$u" >/dev/null 2>&1 || continue
    # A half-failed purge followed by userdel leaves a project owned by
    # nobody — and doctor's leftover check keys on the USER existing. Keep
    # the user when the purge fails, and name what survived.
    if BOX_YES=1 box revoke "$u" --purge >/dev/null 2>&1; then
      userdel -r "$u" >/dev/null 2>&1
      id "$u" >/dev/null 2>&1 && echo "  WARNING: user $u still exists" || echo "  removed $u (tier, boxes, account)"
    else
      echo "  WARNING: purge FAILED for $u — kept the account so 'box doctor' can name it; project user-$(id -u "$u") may survive"
    fi
  done
  # (r)'s grant pool, if the drill died before (r) purged it.
  incus storage delete boxdrillpool >/dev/null 2>&1 && echo "  removed the grant pool boxdrillpool (criterion r)"
}
FILES="$(mktemp -d)"; chmod 1777 "$FILES"   # the files of (x): from two users
trap cleanup EXIT

phase "G. the grant — box grant is the convergence, and it converges"
for u in "$U1" "$U2"; do
  id "$u" >/dev/null 2>&1 || useradd -m -s /bin/bash "$u"
done
# Before any grant: a bare user has NO tier — the socket refuses them. This is
# the baseline that makes everything after it meaningful.
as_u "$U1" incus list >/dev/null 2>&1 \
  && no "(a) $U1 reached the daemon BEFORE any grant — the socket is not confining" \
  || ok "(a) before the grant, $U1 cannot reach the daemon at all"

box grant "$U1" "${SHARE[@]}" >/dev/null 2>&1 && ok "box grant $U1 exits 0" || no "box grant $U1 failed"
box grant "$U2" "${SHARE[@]}" >/dev/null 2>&1 && ok "box grant $U2 exits 0" || no "box grant $U2 failed"
box grant "$U1" >/dev/null 2>&1 && ok "box grant is idempotent (re-run exits 0)" || no "box grant re-run failed"

uid1="$(id -u "$U1")"; uid2="$(id -u "$U2")"
p1="user-$uid1"; p2="user-$uid2"

acc="$(incus project get "$p1" restricted.networks.access 2>/dev/null)"
[ "$acc" = boxnet ] \
  && ok "(h) $p1 is restricted to boxnet and ONLY boxnet" \
  || no "(h) $p1 restricted.networks.access = '$acc' — the unhardened private bridge is still reachable"
aud "h. restricted.networks.access after grant: '$acc' (the private incusbr-$uid1 is unreferenced)"

snaps="$(incus project get "$p1" restricted.snapshots 2>/dev/null)"
[ "$snaps" = allow ] && ok "snapshots allowed in $p1 (the clone workflow exists)" \
                     || no "restricted.snapshots = '$snaps' — box snapshot will refuse"

# The same shape for backups (#70): export rides the backup API, which
# restricted projects block by default exactly like snapshots. A grant that
# missed this key strands every post-upgrade 'box export' at the tier.
bkups="$(incus project get "$p1" restricted.backups 2>/dev/null)"
[ "$bkups" = allow ] && ok "backups allowed in $p1 (box export works at this tier)" \
                     || no "restricted.backups = '$bkups' — box export will refuse"

# incus-user opens the host's graphics cards to every user (#346).
gpus="$(incus project get "$p1" restricted.devices.gpu 2>/dev/null)"
[ "$gpus" = block ] && ok "(h) no graphics card of the host may be attached in $p1" \
                    || no "(h) restricted.devices.gpu = '$gpus' — $U1 can attach the host's graphics cards"

incus --project "$p1" profile device get default eth0 type >/dev/null 2>&1 \
  && no "(h) $p1's default profile still carries the private-bridge eth0" \
  || ok "(h) $p1's default profile places no network — box-profile is the only door"

iso="$(incus --project "$p1" profile device get box-profile eth0 security.port_isolation 2>/dev/null)"
[ "$iso" = true ] && ok "box-profile profile is in $p1, port_isolation true" \
                  || no "box-profile profile in $p1 is wrong (port_isolation='$iso')"

phase "a. confinement — each user lands in their own project, and only theirs"
projects="$(as_u "$U1" incus project list --format csv 2>/dev/null | cut -d, -f1)"
if [ "$(printf '%s\n' "$projects" | grep -c .)" = 1 ] && printf '%s' "$projects" | grep -q "$p1"; then
  ok "(a) $U1 sees exactly one project: their own ($p1)"
else
  no "(a) $U1 sees: $(printf '%s' "$projects" | tr '\n' ' ') — confinement LEAKED, which vetoes the tier"
fi
aud "a. incus-user confines: project list as $U1 = '$(printf '%s' "$projects" | tr '\n' ' ')'"

phase "b. the lifecycle, as a restricted user — new/list/exec/snapshot/restore/clone/rm"
# The mint's narration is kept and shown on failure — a FAIL that names
# nothing is the drill's oldest sin.
mintlog="$(mktemp)"
# 1GiB / 2 cpus: a blank Debian needs no more, and the rehearsal runs TWO
# boxes at once — on a small (or nested) rehearsal host, 2GiB apiece is the
# difference between measuring isolation and measuring swap.
if as_u "$U1" box new --name mine --cpu 2 --memory 1GiB "${MODE[@]}" "${DISK[@]}" >"$mintlog" 2>&1; then
  ok "(b) box new mine — minted"
else
  no "(b) box new failed for $U1 (rc≠0) — its last words:"
  grep -v '^\.*$' "$mintlog" | tail -6 | sed 's/^/        /'
fi
rm -f "$mintlog"
as_u "$U1" box list 2>/dev/null | grep -q '^mine ' && ok "(b) box list shows mine" || no "(b) box list does not show mine"
as_u "$U1" box exec mine -- true >/dev/null 2>&1 && ok "(b) box exec mine -- true" || no "(b) box exec failed"

# box creates no users (#291): a fresh box holds root alone, so
# the default entry is root. Make a tenant the way convergence would — as root,
# inside the box, with no sudo — then measure both entry contracts through the
# restricted user's CLI and certificate.
target_user=tenant
as_u "$U1" box exec mine -- useradd -m -s /bin/bash "$target_user" >/dev/null 2>&1 \
  && ok "(b) a tenant is created inside the box as root (the converger's job since #291)" \
  || no "(b) could not create a tenant inside the box as root"
# #169: compare the explicit login-user boundary with sudo -i while the latter
# is still safe (one fixed `env` argv), then exercise the exact silent-success
# multiline shape that sudo -i used to corrupt.
legacy_env="$(as_u "$U1" incus exec mine -- sudo -u "$target_user" -i env \
  | grep -E '^(USER|LOGNAME|SHELL|HOME|PWD|PATH)=' | sort)"
exec_env="$(as_u "$U1" box exec --user "$target_user" mine -- env \
  | grep -E '^(USER|LOGNAME|SHELL|HOME|PWD|PATH)=' | sort)"
[ -n "$exec_env" ] && [ "$exec_env" = "$legacy_env" ] \
  && ok "(b) box exec --user preserves the cross-user login environment (USER/LOGNAME/SHELL/HOME/PWD/PATH)" \
  || {
    no "(b) box exec --user changed the cross-user login environment (#169)"
    diff -u <(printf '%s\n' "$legacy_env") <(printf '%s\n' "$exec_env") | sed 's/^/        /' || true
  }
as_u "$U1" box exec mine -- bash -lc '
  set -o errexit -o nounset -o pipefail
  touch /tmp/box-169-step-one
  touch /tmp/box-169-step-two
' >/dev/null 2>&1 \
  && as_u "$U1" box exec mine -- test -f /tmp/box-169-step-one \
  && as_u "$U1" box exec mine -- test -f /tmp/box-169-step-two \
  && ok "(b) box exec preserves multiline commands, including the silent-success set shape" \
  || no "(b) box exec corrupted a multiline command (#169)"

# #176: operator access never depends on a privilege the tenant holds inside
# the guest. The tenant was made without sudo; prove it holds none.
# shellcheck disable=SC2016 # $1/$u expand in the guest sh, not this rehearsal.
if as_u "$U1" incus exec mine -- sh -c '
  u="$1"
  ! grep -R -E "^${u}[[:space:]]" /etc/sudoers /etc/sudoers.d 2>/dev/null
' sh "$target_user"; then
  ok "(b) box root precondition: $target_user has no sudoers entry"
else
  no "(b) box root precondition FAILED: $target_user has a sudoers entry"
fi
tenant_uid="$(as_u "$U1" incus exec mine -- id -u "$target_user" 2>/dev/null)"
shell_uid="$(entry_uid_as_u "$U1" shell mine)"
[ "$shell_uid" = 0 ] \
  && ok "(b) box shell enters as root by default (uid 0) — #291's entry model" \
  || no "(b) box shell did not enter as root by default (got ${shell_uid:-?})"
user_uid="$(entry_uid_as_u "$U1" shell mine --user "$target_user")"
[ -n "$tenant_uid" ] && [ "$user_uid" = "$tenant_uid" ] && [ "$user_uid" -ne 0 ] \
  && ok "(b) box shell --user $target_user enters as $target_user (uid $user_uid) without tenant sudo" \
  || no "(b) box shell --user $target_user identity wrong (want uid ${tenant_uid:-?}, got ${user_uid:-?})"
hint="$(printf 'exit\n' | runuser -u "$U1" -- box shell mine 2>&1 >/dev/null)"
printf '%s' "$hint" | grep -q "this box has user $target_user (--user $target_user)" \
  && ok "(b) with one regular user, box shell's root entry names it in a hint" \
  || no "(b) box shell gave no one-user hint (stderr: '${hint:-<empty>}')"
as_u "$U1" box shell --user ghost mine >/dev/null 2>&1; grc=$?
[ "$grc" = 2 ] \
  && ok "(b) box shell --user ghost refuses (exit 2), never a root fallback" \
  || no "(b) box shell --user ghost exited $grc — expected a refusal (2)"
root_uid="$(entry_uid_as_u "$U1" root mine)"
[ "$root_uid" = 0 ] \
  && ok "(b) box root enters as uid 0 without tenant sudo" \
  || no "(b) box root did not enter as uid 0 without tenant sudo (got ${root_uid:-?})"
aud "b. entry identities (#291): shell=${shell_uid:-?} (root default), shell --user $target_user=${user_uid:-?}, root=${root_uid:-?}"

as_u "$U1" box info mine 2>/dev/null | grep -qF "$(boxnet_pfx)" \
  && ok "(g) box info shows a boxnet ($(boxnet_pfx)x) address — placed on the hardened network" \
  || no "(g) mine has no boxnet address in box info"
as_u "$U1" box snapshot mine s1 >/dev/null 2>&1 && ok "(b) box snapshot mine s1" || no "(b) snapshot refused"
# --force, and it is the assertion as much as the fix: restore is destructive
# and now asks (#105), so an unattended drill MUST consent explicitly. Without
# the flag this line fails — correctly — because confirm() refuses rather than
# assuming yes when there is no terminal to ask on. Adding --force here is not
# working around the gate; it is the drill proving the gate is real, and that
# the documented non-interactive path through it works on real Incus.
as_u "$U1" box restore mine s1 --force >/dev/null 2>&1 && ok "(b) box restore mine s1 --force (the incus 6 'snapshot restore' spelling, through the #105 gate)" || no "(b) restore failed"
as_u "$U1" box new --name c1 --from mine/s1 >/dev/null 2>&1 && ok "(b) box new --from mine/s1 — the clone workflow" || no "(b) clone failed"
# c1 stays alive through phase g: it is the distinctly-NAMED sibling the
# enumeration probe needs (both users' primaries are 'mine' by design of d).
aud "b. full lifecycle exercised as $U1 through the real CLI"

phase "d. same name, two users — projects mean no collision"
as_u "$U2" box new --name mine --cpu 2 --memory 1GiB "${MODE[@]}" "${DISK[@]}" >/dev/null 2>&1 \
  && ok "(d) $U2 minted their own 'mine' beside $U1's" \
  || no "(d) $U2 could not mint 'mine' — names collide across users"

phase "c. cross-visibility — each sees exactly their own"
n1="$(as_u "$U1" box list 2>/dev/null | grep -c '^mine ')"
n2="$(as_u "$U2" box list 2>/dev/null | grep -c '^mine ')"
[ "$n1" = 1 ] && [ "$n2" = 1 ] \
  && ok "(c) both users see exactly one 'mine' — their own" \
  || no "(c) visibility leaked: $U1 sees $n1, $U2 sees $n2 — vetoes the tier"
blind_to "$U1" "$p2" mine \
  && ok "(c) $U1 sees nothing of $U2's project" \
  || no "(c) $U1 can see into $U2's project"
out="$(printf 'id -u\nexit\n' | runuser -u "$U2" -- box root c1 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "no such box"; then
  ok "(c) $U2 cannot box root $U1's distinctly named box"
else
  no "(c) foreign box root refusal was not proved (rc=$rc, said: $(printf '%s' "$out" | head -1))"
fi
aud "c. cross-user visibility: $U1=$n1 'mine', $U2=$n2 'mine', foreign project listing refused"

phase "p. the fleet word — 'all' stops at the tier boundary"
# #179 gave the lifecycle verbs an 'all' form that acts on every box 'box list'
# prints. That makes it the first verb whose blast radius is a SET, so the
# boundary (c) measures for reading has to be measured again for WRITING: a
# shim can prove box acts on exactly what the daemon showed it, and only a real
# two-user daemon can prove what it shows a restricted caller in the first
# place. Run as $U2, who owns exactly one box, while $U1 owns two.
out="$(as_u "$U2" box down all 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "(p) $U2's 'box down all' succeeded" \
  || no "(p) 'box down all' failed for $U2 (rc=$rc): $(printf '%s' "$out" | head -1)"
[ "$(printf '%s\n' "$out" | grep -c '^box: stopped ')" = 1 ] \
  && ok "(p) it acted on exactly one box — $U2 owns one" \
  || no "(p) 'all' acted on $(printf '%s\n' "$out" | grep -c '^box: stopped ') boxes, $U2 owns 1"
printf '%s' "$out" | grep -q 'c1' \
  && no "(p) $U2's 'all' named $U1's box c1 — the fleet word crossed the tier" \
  || ok "(p) $U1's c1 was never named by $U2's 'all'"
# The measurement that matters is not what box PRINTED but what the daemon
# DID, so both of $U1's boxes are read back from the admin socket.
s1="$(incus --project "$p1" list mine --format csv --columns s 2>/dev/null | head -n1)"
sc1="$(incus --project "$p1" list c1 --format csv --columns s 2>/dev/null | head -n1)"
{ [ "$s1" = RUNNING ] && [ "$sc1" = RUNNING ]; } \
  && ok "(p) $U1's boxes are both still RUNNING — untouched by $U2's 'all'" \
  || no "(p) $U2's 'all' reached $U1's project: mine=$s1 c1=$sc1"
as_u "$U2" box start all >/dev/null 2>&1 \
  && ok "(p) 'box start all' brought $U2's own box back" \
  || no "(p) 'box start all' failed for $U2 — later phases run on a stopped box"
# 'all' is reserved precisely because it is a fleet word, and the refusal must
# hold on a real daemon and not only in the unit drive.
as_u "$U2" box new --name all >/dev/null 2>&1 \
  && no "(p) a box named 'all' was minted — the fleet word is unreachable now" \
  || ok "(p) 'box new --name all' refused on a real daemon"
# The other direction, and the one an admin gets wrong by having more power
# rather than less: root's 'all' is scoped to the shared 'default' project, so
# it must not reach into any user-<uid> project.
#
# This needs a box of the admin's own, and the reason is the whole point of the
# probe. Every other mint in this file runs as $U1, $U2 or $U5, so root's
# 'box list' is empty — and an admin's 'all' over zero boxes enumerates nothing,
# prints "no boxes", and leaves both user projects RUNNING for the trivial
# reason that it did nothing at all. That assertion would pass with run_fleet()
# deleted. It is the ABSENCE of an action, not a scoped one, and the claim this
# criterion makes is that the action was scoped. So mint one in 'default' and
# require it to be the box that stopped.
if box new --name "$ADMINBOX" --cpu 2 --memory 1GiB "${MODE[@]}" "${DISK[@]}" >/dev/null 2>&1; then
  ok "(p) the admin owns a box in 'default' — the admin direction has something to act ON"
else
  no "(p) the admin's own box could not be minted — the admin direction would measure nothing"
fi
blind_to "$U1" default "$ADMINBOX" \
  && ok "(a) $U1 sees nothing of the default project, where the admin's box is" \
  || no "(a) $U1 can see into the DEFAULT project — admin boxes are visible"
admin_down="$(bounded_admin_down "$ADMINBOX" 2>&1)"; admin_down_rc=$?
if [ "$admin_down_rc" -eq 124 ] || [ "$admin_down_rc" -eq 137 ]; then
  no "(p) the admin's 'box down all' wedged"
  printf '%s\n' "$admin_down"
  # The client is gone but the server-side stop operation can keep every
  # cleanup mutation waiting behind its lock. This runner is disposable; do
  # not turn a complete diagnostic into the same cancelled signal in cleanup.
  KEEP=1
  exit 1
elif [ "$admin_down_rc" -ne 0 ]; then
  no "(p) the admin's 'box down all' failed"
  printf '%s\n' "$admin_down"
  printf '%s\n' "box: incus service journal after the failed stop:" >&2
  journalctl -u incus.service --since '-2 minutes' --no-pager -n 200 >&2 || true
  # A failed stop can leave the daemon serialising later reads behind the
  # server-side operation. Preserve the complete reason above and stop here:
  # probing that damaged state hid Incus's answer behind a second 30-minute
  # wedge on PR #209's first corrective head.
  KEEP=1
  exit 1
fi
aa="$(incus --project default list "$ADMINBOX" --format csv --columns s 2>/dev/null | head -n1)"
a1="$(incus --project "$p1" list mine --format csv --columns s 2>/dev/null | head -n1)"
ac1="$(incus --project "$p1" list c1 --format csv --columns s 2>/dev/null | head -n1)"
a2="$(incus --project "$p2" list mine --format csv --columns s 2>/dev/null | head -n1)"
# Two halves of one claim, asserted apart so a failure says which half broke:
# the admin's 'all' DID act on the admin's own box, and it did NOT act on
# anyone else's. Neither alone is the criterion — the first without the second
# is a hole in the boundary, the second without the first is the vacuum above.
[ "$aa" = STOPPED ] \
  && ok "(p) the admin's 'box down all' stopped the admin's own box" \
  || no "(p) the admin's 'all' did not act on the admin's own box (state=${aa:-<none>}) — the direction is unmeasured"
{ [ "$a1" = RUNNING ] && [ "$ac1" = RUNNING ] && [ "$a2" = RUNNING ]; } \
  && ok "(p) ...and reached no restricted project" \
  || no "(p) the admin's 'all' crossed into a user project: $U1 mine=$a1 c1=$ac1, $U2 mine=$a2"
# Two files for (x) while it is there: the box as it is, and with a folder of this host.
box export "$ADMINBOX" "$FILES/admin" --instance-only >/dev/null 2>&1
incus config device add "$ADMINBOX" hostdir disk source=/etc path=/host >/dev/null 2>&1
box export "$ADMINBOX" "$FILES/hostdir" --instance-only >/dev/null 2>&1
chmod a+r "$FILES"/* 2>/dev/null
# Removed here rather than left to cleanup: later phases measure a host whose
# 'default' project is empty, and this box is (p)'s scaffolding, not a fixture.
# The trap keeps a copy of this removal for an early exit.
box rm "$ADMINBOX" --force >/dev/null 2>&1 || true
# (p) is what stopped and restarted $U2's box, and (g) reads that box's address
# on its second line. A container that has just started has not necessarily
# taken a boxnet lease yet — and an EMPTY address does not red (g). It falls
# into the "no ip for $U2's box — sibling probe skipped" note, silently
# dropping a measurement drill/README.md names as part of what (g) proves.
# $U1's box has a clone mint between its own restart and (g); $U2's would have
# nothing at all. So (p) does not end until the lease it disturbed is back, and
# it says so out loud if it never comes rather than leaving (g) to skip.
ip_u2=""
for _ in $(seq 1 30); do
  ip_u2="$(incus --project "$p2" list mine --format csv --columns 4 2>/dev/null | tr -d '"' | sed 's/ (.*//' | grep . | head -n1)"
  [ -n "$ip_u2" ] && break
  sleep 2
done
case "$ip_u2" in
  "$(boxnet_pfx)"*) ok "(p) $U2's box took its boxnet lease back after 'start all' — (g) measures rather than skips" ;;
  "")               no "(p) $U2's box never took a lease after 'start all' — (g)'s sibling probe would skip, UNMEASURED" ;;
  *)                no "(p) $U2's box came back on '$ip_u2', which is not boxnet" ;;
esac

aud "p. fleet word: $U2's 'all' acted on 1 box, $U1's mine/c1 stayed RUNNING; the admin's 'all' stopped its own $ADMINBOX (=$aa) and left every user-<uid> box RUNNING; 'all' refused as a name"

phase "g. the isolation contract, measured from INSIDE the boxes"
ip1="$(incus --project "$p1" list mine --format csv --columns 4 2>/dev/null | tr -d '"' | sed 's/ (.*//' | head -n1)"
ip2="$(incus --project "$p2" list mine --format csv --columns 4 2>/dev/null | tr -d '"' | sed 's/ (.*//' | head -n1)"
inf "$U1's mine: ${ip1:-<no ip>}   $U2's mine: ${ip2:-<no ip>}"
case "$ip1" in "$(boxnet_pfx)"*) ok "(g) $U1's box holds a boxnet lease" ;; *) no "(g) $U1's box is NOT on boxnet: '$ip1'" ;; esac

r="$(probe_up "$U1" mine https://1.1.1.1)"
[ "$r" = reachable ] && ok "(g) egress to the public internet works (curl 1.1.1.1: $r)" || no "(g) public egress broken: $r"
as_u "$U1" timeout -k 5 20 incus exec mine -- getent hosts deb.debian.org >/dev/null 2>&1 \
  && ok "(g) public DNS resolves (via the pinned resolver)" || no "(g) DNS broken inside the box"

r="$(probe_from "$U1" mine "http://$(boxnet_gw):22")"
[ "$r" = dropped ] && ok "(g) box → host is dropped (gateway :22: $r)" || no "(g) box can reach the HOST: $r"
r="$(probe_from "$U1" mine "http://192.168.0.1")"
[ "$r" = dropped ] && ok "(g) box → RFC1918 is dropped ($r)" || no "(g) box reaches private space: $r"

if [ -n "$ip2" ]; then
  r="$(probe_from "$U1" mine "http://$ip2:9")"
  [ "$r" = dropped ] && ok "(g) $U1's box → $U2's box is DROPPED (cross-user sibling isolation)" \
                     || no "(g) cross-user box→box answered ($r) — a packet crossed the user boundary"
  aud "g. cross-user sibling probe $ip1 → $ip2: $r (silence is the pass; 'refused' would mean arrival)"
else
  note "(g) no ip for $U2's box — sibling probe skipped"
fi

# Enumeration is probed with a SIBLING's name, never the box's own — a box
# always resolves itself from /etc/hosts (cloud-init writes it), and reading
# that as a gateway leak was this rehearsal's first false FAIL. c1 (U1's
# clone, still alive) is the distinctly-named instance; U2's box asks, and asks the
# gateway itself: its own resolver hid the leak (#347).
ip_c1="$(incus --project "$p1" list c1 --format csv --columns 4 2>/dev/null | tr -d '"' | sed 's/ (.*//' | head -n1)"
said="$(dns_tells c1 "$ip_c1" "$(boxnet_gw)" as_u "$U2" timeout -k 5 40 incus exec mine --)"
case $? in
  0) ok "(g) the gateway tells $U2's box neither the address nor the name of $U1's c1" ;;
  1) no "(g) the gateway TELLS a box the names and addresses of its siblings: $said" ;;
  *) no "(g) the gateway was not asked for a sibling's name, or answers nothing — UNMEASURED" ;;
esac
as_u "$U1" box rm c1 --force >/dev/null 2>&1 && ok "(b) box rm c1" || no "(b) rm failed"
v6="$(as_u "$U1" timeout -k 5 20 incus exec mine -- sh -c 'ip -6 addr show dev eth0 scope global 2>/dev/null' 2>/dev/null)"
[ -z "$v6" ] && ok "(g) no global IPv6 inside the box (the IPv4-only contract)" \
             || no "(g) the box holds a global IPv6 address — an uncovered egress path"

phase "x. a box out to a file and in again, as a granted user (#351)"
# Every file has volatile.* keys, which a restricted project forbids. That Incus takes
# them out by itself, and does not refuse the file, is what box relies on.
as_u "$U1" box down mine >/dev/null 2>&1
as_u "$U1" box export mine "$FILES/own" --instance-only >/dev/null 2>&1
as_u "$U1" box start mine >/dev/null 2>&1
uuid_in() { tar -xOf "$FILES/$1" backup/index.yaml 2>/dev/null | awk '$1 == "volatile.uuid:" { print $2; exit }'; }
for f in own admin; do
  was=""; now=""
  if out="$(as_u "$U1" incus import "$FILES/$f" back 2>&1)" && was="$(uuid_in "$f")" && [ -n "$was" ] \
     && now="$(incus --project "$p1" config get back volatile.uuid)" && [ "$now" != "$was" ]; then
    ok "(x) Incus takes the file ($f), and not its volatile.uuid"
  else
    no "(x) Incus and the file ($f), uuid in it '${was:-none}', then '${now:-none}': $(tail -n 1 <<<"$out")"
  fi
  as_u "$U1" incus delete back >/dev/null 2>&1
  if out="$(as_u "$U1" box import "$FILES/$f" --name back 2>&1)" && as_u "$U1" box exec back -- true >/dev/null 2>&1; then
    ok "(x) box import brings it in ($f), and it runs"
  else
    no "(x) box import ($f): $(tail -n 2 <<<"$out" | tr '\n' ' ')"
  fi
  as_u "$U1" box rm back --force >/dev/null 2>&1
done
out="$(as_u "$U1" box import "$FILES/hostdir" --name back 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && grep -q hostdir <<<"$out" && [ -z "$(incus --project "$p1" list '^back$' --format csv --columns n)" ] \
  && ok "(x) a file with a folder of this host is refused, and nothing is left" \
  || no "(x) a file with a folder of this host: rc=$rc, $(tail -n 2 <<<"$out" | tr '\n' ' ')"
aud "x. import as a restricted user: their own file, an admin's, and one with a host folder, which is refused"

phase "h. the escape hatches, tried and refused"
# Each probe asserts more than a nonzero exit — an image hiccup or a name
# collision also exits nonzero, and reading that as "the escape is closed"
# is a false verdict wearing a green light (the drill has relearned this
# enough times to earn a rule). For the attach, the incus ERROR WORDING
# drifts between releases (MU-4), so the assertion is the OUTCOME: nothing may end up running
# on the private bridge, and the refusal line is printed as evidence.
out="$(as_u "$U1" incus launch images:debian/13 esc --network "incusbr-$uid1" 2>&1)"; rc=$?
st="$(incus --project "$p1" list esc --format csv --columns s 2>/dev/null | head -n1)"
if [ "$rc" -eq 0 ] || [ "$st" = RUNNING ]; then
  no "(h) the private-bridge attach was NOT refused (rc=$rc, esc state: ${st:-none}):"
  printf '%s\n' "$out" | tail -3 | sed 's/^/        /'
else
  ok "(h) attaching the private incusbr-$uid1 is refused (rc=$rc, nothing running on it)"
  inf "refusal: $(printf '%s\n' "$out" | grep -m1 -i 'error' || printf '%s\n' "$out" | tail -1)"
fi
as_u "$U1" incus delete -f esc >/dev/null 2>&1
out="$(as_u "$U1" incus project set "$p1" restricted.networks.access "boxnet,incusbr-$uid1" 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi 'restricted'; then
  ok "(h) a restricted certificate cannot widen its own project"
else
  no "(h) project-widen attempt: rc=$rc, said: $(printf '%s' "$out" | head -1)"
fi
# Incus asks the project before it looks for a card, so a host without one will do.
out="$(as_u "$U1" incus config device add mine card gpu 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qi 'forbidden'; then
  ok "(h) a graphics card is refused by plain incus (#346)"
else
  no "(h) graphics card attempt: rc=$rc, said: $(printf '%s' "$out" | head -1)"
  as_u "$U1" incus config device remove mine card >/dev/null 2>&1
fi
out="$(as_u "$U1" incus network set boxnet dns.mode=managed 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -qiE 'permission|restricted'; then
  ok "(h) boxnet's config refuses a restricted certificate"
else
  no "(h) boxnet edit attempt: rc=$rc, said: $(printf '%s' "$out" | head -1)"
fi

phase "m. a raw attach to boxnet — the scoped guarantee, measured"
# A restricted user CAN 'incus launch --network boxnet' without the box-profile
# profile: boxnet must be in restricted.networks.access for the profile to
# work at all, and Incus has no allow-via-profile-only lever. What the raw
# NIC loses is per-NIC security.port_isolation — the deliberately redundant
# L2 twin of the host-owned nft bridge drop. Everything else binds to the
# NETWORK (its DNS settings, resolver pin) or the HOST (box's nft tables), so the
# contract's claim for raw attachments is "every control except the
# redundant per-NIC layer" — and a claim is a measurement here, not prose.
# Same image the blank template mints (the /cloud variant): the plain image
# has no DHCP client, so its raw instance holds NO lease — and against a
# dead NIC every negative probe below "passes" vacuously while the contract
# goes unmeasured. Caught on this criterion's first run (MU-5).
# In container mode the raw instance gets security.nesting=true, as every box
# container does: Debian 13's systemd stalls without it in an unprivileged
# container (no D-Bus, networkd stuck 'activating', so no DHCP) — measured on
# the CI runner. The probe is about NETWORK-level controls, not nesting.
# The raw launch is ALWAYS a container (no --vm), whatever MODE box uses.
rawextra=(-c security.nesting=true)
rawout="$(as_u "$U1" incus launch images:debian/13/cloud esc2 --network boxnet "${rawextra[@]}" 2>&1)"; rawrc=$?
if [ "$rawrc" -ne 0 ]; then
  # Incus 7.0.2 permits a restricted cert a raw --network reference to an
  # allowed network. A refusal is not a
  # broken probe — it is the STRONGEST of the three resolutions (prevention):
  # on such a daemon the bypass this criterion measures cannot be expressed at
  # all. Anything else (an image error, a name collision) is a broken probe and
  # says so with its log.
  if printf '%s' "$rawout" | grep -qiE 'permission|not allowed|restricted'; then
    ok "(m) raw attach to boxnet is REFUSED outright by this incus — prevention, the strongest resolution"
    inf "refusal: $(printf '%s\n' "$rawout" | grep -m1 -i 'error' || printf '%s\n' "$rawout" | tail -1)"
    aud "m. this incus version refuses raw --network for restricted certs; where permitted (7.0.2) the raw NIC keeps every network- and host-owned control — both worlds measured"
  else
    no "(m) raw attach failed for a reason that is neither refusal nor success — unmeasured:"
    printf '%s\n' "$rawout" | tail -3 | sed 's/^/        /'
  fi
else
  ok "(m) raw attach to boxnet launches (expected: the network must be usable for the profile to work)"
  ip_raw=""
  # 180s, not 90: a raw instance runs cloud-init with no seed of box's, and on
  # the CI runner it was still 'running' at 90s with no lease yet.
  for _ in $(seq 1 90); do
    ip_raw="$(incus --project "$p1" list esc2 --format csv --columns 4 2>/dev/null | tr -d '"' | sed 's/ (.*//' | grep . | head -n1)"
    [ -n "$ip_raw" ] && as_u "$U1" timeout -k 5 15 incus exec esc2 -- true >/dev/null 2>&1 && break
    sleep 2
  done
  inf "raw instance esc2: ${ip_raw:-<no ip>}"
  if [ -z "$ip_raw" ]; then
    # Without an address the negative probes below would all pass vacuously
    # — a dead NIC drops everything, including the truth.
    no "(m) the raw instance never got a boxnet lease — the scoped guarantee went UNMEASURED"
    # Hand over the evidence instead of making the next reader re-derive it:
    # what the guest sees, what cloud-init did, and the NIC Incus gave it.
    inf "evidence (esc2):"
    { timeout -k 5 60 incus --project "$p1" exec esc2 -- sh -c 'ip -o addr 2>&1; echo ---; cloud-init status --long 2>&1 | head -8; echo ---; ls /etc/systemd/network /etc/netplan 2>&1; echo ---; timeout 10 networkctl status eth0 --no-pager 2>&1 | head -12; echo ---; systemctl is-active systemd-networkd 2>&1; echo ---; journalctl -b --no-pager 2>/dev/null | grep -iE "dhcp|networkd|eth0|lease" | tail -8' 2>&1
      echo ---; incus --project "$p1" config show esc2 --expanded 2>&1 | sed -n '/^devices:/,/^[a-z]/p'
      echo ---; incus network list-leases boxnet 2>&1 | tail -6; } </dev/null | head -60 | sed 's/^/          /'

  else
    r="$(probe_up "$U1" esc2 https://1.1.1.1)"
    [ "$r" = reachable ] && ok "(m) raw NIC: public egress works ($r)" || no "(m) raw NIC: egress broken: $r"
    r="$(probe_from "$U1" esc2 "http://192.168.0.1")"
    [ "$r" = dropped ] && ok "(m) raw NIC: RFC1918 still dropped (the host firewall binds to boxnet, not the profile)" \
                       || no "(m) raw NIC: reaches private space ($r) — the host firewall did not cover a raw attach"
    if [ -n "$ip2" ]; then
      r="$(probe_from "$U1" esc2 "http://$ip2:9")"
      [ "$r" = dropped ] && ok "(m) raw → another user's box is DROPPED (the nft drop is host-owned)" \
                         || no "(m) raw instance reached a sibling ($r) — the host drop did not cover it"
    fi
    r="$(probe_from "$U2" mine "http://$ip_raw:9")"
    [ "$r" = dropped ] && ok "(m) another user's box → raw is DROPPED (both directions hold)" \
                       || no "(m) a sibling reached the raw instance ($r)"
    said="$(dns_tells mine "${ip2:-$ip1}" "$(boxnet_gw)" as_u "$U1" timeout -k 5 40 incus exec esc2 --)"
    case $? in
      0) ok "(m) raw NIC: name enumeration still blocked (boxnet's DNS settings are the network's)" ;;
      1) no "(m) raw NIC can enumerate instance names: $said" ;;
      *) no "(m) raw NIC: the gateway was not asked for a name, or answers nothing — UNMEASURED" ;;
    esac
  fi
  as_u "$U1" incus delete -f esc2 >/dev/null 2>&1
  aud "m. raw boxnet attach keeps box's nft tables + boxnet's DNS settings (measured); loses only per-NIC port_isolation — the scoped guarantee in box-design.md"
fi

phase "e. a door to their own box, with no admin (#324)"
doors e mine "$U1"
aud "e. box expose as a restricted user: measured by drill/door.sh"

phase "f. the honest refusals — setup-host, doctor"
out="$(as_u "$U1" box setup-host 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "restricted tier" \
  && ok "(f) box setup-host: the honest note, exit 0" \
  || no "(f) box setup-host as $U1: rc=$rc"
out="$(as_u "$U1" box doctor 2>&1)"; rc=$?
printf '%s' "$out" | grep -q "Access tier — restricted" \
  && ok "(f) box doctor answers at the restricted tier (rc=$rc)" \
  || no "(f) box doctor did not honor the tier (rc=$rc)"
aud "f. setup-host and doctor answer honestly at the tier"

phase "k. the grant survives an incus-user restart (the re-sync question, #74)"
systemctl restart incus-user.socket 2>/dev/null
sleep 1
as_u "$U1" box list 2>/dev/null | grep -q '^mine ' \
  && ok "(k) after restarting incus-user, $U1 still reaches their boxes" \
  || no "(k) the restart broke $U1's access"
acc="$(incus project get "$p1" restricted.networks.access 2>/dev/null)"
[ "$acc" = boxnet ] && ok "(k) restricted.networks.access is still boxnet — nothing re-widened" \
                    || no "(k) the restart rewrote network access to '$acc'"
aud "k. incus-user re-sync: convergence intact (matches its source: setup runs only at project creation)"

phase "l. revoke — one user out, the other untouched"
# Revocation's hard case is a user who is LOGGED IN: groups are read at
# login, so a held session keeps the socket — and after a purge it could
# touch incus-user and recreate the project with stock, unhardened defaults.
# Hold a session open across the purge and demand it dies with the tier.
runuser -u "$U2" -- sleep 300 </dev/null >/dev/null 2>&1 &
sleep 1
BOX_YES=1 box revoke "$U2" --purge >/dev/null 2>&1 && ok "(l) box revoke $U2 --purge exits 0" || no "(l) revoke failed"
pgrep -u "$U2" >/dev/null 2>&1 \
  && no "(l) $U2 still has live processes after the purge — a stale session could recreate their project, unhardened" \
  || ok "(l) the purge terminated $U2's held session (no stale-group path back in)"
as_u "$U2" incus list >/dev/null 2>&1 \
  && no "(l) $U2 still reaches the daemon after revoke" \
  || ok "(l) $U2 is locked out"
incus project show "$p2" >/dev/null 2>&1 \
  && no "(l) $U2's project survived the purge" \
  || ok "(l) $U2's project, boxes and bridge are gone"
st="$(incus --project "$p1" list mine --format csv --columns s 2>/dev/null | head -n1)"
[ "$st" = RUNNING ] && ok "(l) $U1's box is untouched and RUNNING through it all" \
                    || no "(l) $U1's box state after $U2's purge: '$st'"
aud "l. revoke --purge is scoped: $U2 erased, $U1 unmoved"

phase "n. a grant that fails is fail-closed — injected, both flavors"
U3=boxdrill3; U4=boxdrill4
BOXROOT="$(dirname "$(dirname "$(readlink -f "$(command -v box)")")")"

# Flavor 1: a FRESH user, fault injected at the LAST mutation (the profile
# edit), after every earlier one has landed. The contract: nonzero exit, no
# group, which comes last (#350), and a clean re-run
# converges the partial state (which is what makes re-run-to-repair real).
useradd -m -s /bin/bash "$U3" 2>/dev/null
badroot="$(mktemp -d)"
cp -r "$BOXROOT/." "$badroot/"
echo 'devices: {' > "$badroot/profiles/box-profile.yaml"   # yaml that cannot load
out="$(bash "$badroot/host/grant-user.sh" "$U3" "${SHARE[@]}" 2>&1)"; rc=$?
rm -rf "$badroot"
if [ "$rc" -ne 0 ] && ! id -nG "$U3" | tr ' ' '\n' | grep -qx incus; then
  ok "(n) fresh-user grant failed at the last mutation → the user is not in the group (rc=$rc)"
else
  no "(n) injected failure: rc=$rc, in-group=$(id -nG "$U3" | tr ' ' '\n' | grep -cx incus) — not fail-closed:"
  printf '%s\n' "$out" | tail -3 | sed 's/^/        /'
fi
printf '%s' "$out" | grep -q "gave them no access" \
  && ok "(n) ...and is told that this gave no access" \
  || no "(n) the message does not say that this gave no access"
box grant "$U3" "${SHARE[@]}" >/dev/null 2>&1 \
  && ok "(n) a clean re-run converges the partial state left by the failure" \
  || no "(n) re-run after injected failure did NOT converge"

# Flavor 2: a PRE-EXISTING member (hand-added before box, the review's named
# scenario) with an instance parked on the private bridge by an
# instance-local NIC — narrowing must fail, the grant must fail LOUDLY
# saying they retain socket access, and must NOT strip the membership this
# run did not add. Unblock, re-run, converge.
useradd -m -s /bin/bash "$U4" 2>/dev/null
usermod -aG incus "$U4"
as_u "$U4" incus project list >/dev/null 2>&1   # materialize their project
# Stage the blocker with an INSTANCE-LOCAL NIC, the shape that actually
# blocks narrowing (a profile-inherited NIC is detached by grant's own
# eth0 removal — no conflict). An Incus may refuse a raw --network flag to a
# restricted cert (see criterion m); 'device override' lifts their own stock
# profile NIC into the instance — their instance, their config, always permitted —
# same resulting state.
stage="$(as_u "$U4" incus launch images:debian/13 blocker 2>&1)"; stagerc=$?
[ "$stagerc" -eq 0 ] && { stage="$(as_u "$U4" incus config device override blocker eth0 2>&1)"; stagerc=$?; }
if [ "$stagerc" -eq 0 ]; then
  out="$(box grant "$U4" --disk 11GiB 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "still holding socket access"; then
    ok "(n) blocked narrowing fails LOUDLY, naming the retained access (rc=$rc)"
  else
    no "(n) blocked narrowing: rc=$rc — the loud contract is missing:"
    printf '%s\n' "$out" | tail -3 | sed 's/^/        /'
  fi
  id -nG "$U4" | tr ' ' '\n' | grep -qx incus \
    && ok "(n) the pre-existing membership was NOT stripped by the failed re-grant" \
    || no "(n) the failed grant stripped a membership it did not add"
  as_u "$U4" incus delete -f blocker >/dev/null 2>&1
  box grant "$U4" --disk 11GiB >/dev/null 2>&1 \
    && ok "(n) unblocked re-run converges" \
    || no "(n) re-run after unblocking failed"
else
  no "(n) could not stage the private-bridge blocker — the blocked-narrowing contract went unmeasured:"
  printf '%s\n' "$stage" | tail -3 | sed 's/^/        /'
fi
aud "n. fail-closed injections: a fresh user gets no group; pre-existing member warned, not stripped; re-runs converge"

phase "o. an incus-admin-ONLY member — #99's canonical user, on real Incus"
# The case the shim suite structurally cannot reach: the fake 'incus' in
# test/cli.sh ignores INCUS_SOCKET and file permissions, so a grant that could
# never connect() still logged a clean run there. This is the same path over
# the real daemon, where the socket is a real file with a real owning group.
#
# The blocker it exists to catch (#101 review): incus-user's socket is
# /var/lib/incus/unix.socket.user, group 'incus', mode 0660. incus-admin opens
# the ADMIN socket and not that one, so an incus-admin-only member without an
# 'incus' membership takes EACCES on grant's pinned touch — swallowed by its
# '|| true' — no project is created, and the grant dies blaming a perfectly
# healthy incus-user. Every assertion below is dead under that implementation.
U5=boxdrill5
useradd -m -s /bin/bash "$U5" 2>/dev/null
usermod -aG incus-admin "$U5"
gpasswd -d "$U5" incus >/dev/null 2>&1 || true   # stage the ONLY, exactly
uid5="$(id -u "$U5")"; p5="user-$uid5"
id -nG "$U5" | tr ' ' '\n' | grep -qx incus \
  && no "(o) $U5 is already in 'incus' — the admin-ONLY precondition is not staged, so this phase proves nothing" \
  || ok "(o) $U5 staged in 'incus-admin' only (the precondition the blocker needed)"

out="$(box grant "$U5" --disk 5GiB 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "(o) box grant converges an incus-admin-only member (rc=0)"
else
  no "(o) box grant FAILED for the admin-only member (rc=$rc) — #99 is still closed:"
  printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
id -nG "$U5" | tr ' ' '\n' | grep -qx incus \
  && ok "(o) the grant put them in 'incus' — the group that owns unix.socket.user" \
  || no "(o) still not in 'incus': the pinned touch cannot connect() to incus-user's socket"
incus project show "$p5" >/dev/null 2>&1 \
  && ok "(o) $p5 exists — the lazy touch really reached incus-user AS them" \
  || no "(o) $p5 was never created — the touch never reached incus-user (the EACCES this phase is for)"

# The socket, directly: the connect() that used to fail, measured as them.
# Resolved by incus's own directory rule, not hardcoded.
sockdir=/var/lib/incus; [ -e /run/incus/unix.socket ] && sockdir=/run/incus
as_u "$U5" env INCUS_SOCKET="$sockdir/unix.socket.user" incus --project "$p5" profile show box-profile >/dev/null 2>&1 \
  && ok "(o) they can open unix.socket.user and read $p5's box-profile profile" \
  || no "(o) EACCES/unreachable on $sockdir/unix.socket.user — the #101 blocker is back"
acc5="$(incus project get "$p5" restricted.networks.access 2>/dev/null)"
[ "$acc5" = boxnet ] \
  && ok "(o) $p5 is narrowed to boxnet like any other granted project" \
  || no "(o) $p5 restricted.networks.access = '$acc5' — the admin-only grant converged half a project"

# Grant's own closing promise, measured: "gpasswd -d <user> incus-admin (no
# re-grant needed; the project is ready)". True only because they were left in
# 'incus' — under the old no-op this drop left them in NEITHER group, box_tier
# 'none', and a ready project they could not open. So drop it and look.
gpasswd -d "$U5" incus-admin >/dev/null 2>&1
projects5="$(as_u "$U5" incus project list --format csv 2>/dev/null | cut -d, -f1)"
if [ "$(printf '%s\n' "$projects5" | grep -c .)" = 1 ] && printf '%s' "$projects5" | grep -q "$p5"; then
  ok "(o) dropping incus-admin lands them in $p5 with NO re-grant — the promise holds"
else
  no "(o) after dropping incus-admin they see: '$(printf '%s' "$projects5" | tr '\n' ' ')' — grant's no-re-grant promise is false"
fi
aud "o. incus-admin-only grant: in-'incus'=$(id -nG "$U5" 2>/dev/null | tr ' ' '\n' | grep -cx incus), project '$p5' access='$acc5', post-drop projects='$(printf '%s' "$projects5" | tr '\n' ' ')'"

phase "q. a service grant — no home, managed disks, fenced like a person (#281)"
# A real service account: --system, no home, no login shell. A person's grant
# died on it (the CLI wants ~/.config/incus before it connects, and the
# swallowed touch blamed incus-user); --service gives the touch a throwaway
# HOME and pins what a service must never do.
US=boxdrillsvc
useradd --system --no-create-home --shell /usr/bin/false "$US" 2>/dev/null
uids="$(id -u "$US")"; ps_="user-$uids"
[ ! -d "$(getent passwd "$US" | cut -d: -f6)" ] \
  && ok "(q) $US has no home directory (the precondition this phase is for)" \
  || note "(q) $US has a home after all — the no-home path is not exercised"
out="$(box grant --service "$US" --disk 10GiB 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "(q) box grant --service converges a homeless --system user (rc=0)"
else
  no "(q) box grant --service FAILED (rc=$rc):"
  printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
printf '%s' "$out" | grep -q "NOW start (or restart) the service" \
  && ok "(q) the grant states the grant-then-start contract" \
  || no "(q) the grant never told the operator to start the service after it"
[ "$(incus project get "$ps_" user.box.service 2>/dev/null)" = true ] \
  && ok "(q) $ps_ is marked user.box.service=true" \
  || no "(q) $ps_ carries no service marker"
[ "$(incus project get "$ps_" restricted.devices.disk 2>/dev/null)" = managed ] \
  && ok "(q) $ps_ allows managed disks only" \
  || no "(q) $ps_ restricted.devices.disk = '$(incus project get "$ps_" restricted.devices.disk 2>/dev/null)'"
[ "$(incus project get "$ps_" restricted.networks.access 2>/dev/null)" = boxnet ] \
  && ok "(q) $ps_ is narrowed to boxnet like any granted project" \
  || no "(q) $ps_ is not boxnet-only"
# From the service's own side of the socket, the way a daemon would reach it.
svch="$(mktemp -d)"; chown "$US" "$svch"
# No INCUS_SOCKET pin: a pinned socket asks about 'default' unless --project
# is given (box itself passes none). Unpinned, the client falls back to
# incus-user's socket and its own project — exactly what a real daemon does.
as_svc() { runuser -u "$US" -- env HOME="$svch" INCUS_CONF="$svch/incus" "$@" </dev/null; }
as_svc incus --project "$ps_" profile show box-profile >/dev/null 2>&1 \
  && ok "(q) the service reads its own box-profile over unix.socket.user" \
  || no "(q) the service cannot reach $ps_ over unix.socket.user"
# The path incus-user's DEFAULT would allow (the user's recorded home), so only
# restricted.devices.disk=managed refuses it — /etc would be refused anyway.
svchome="$(getent passwd "$US" | cut -d: -f6)"
mkdir -p "$svchome"
if as_svc incus --project "$ps_" profile create drill-hostpath >/dev/null 2>&1; then
  as_svc incus --project "$ps_" profile device add drill-hostpath leak disk source="$svchome" path=/mnt/home >/dev/null 2>&1 \
    && no "(q) the service attached its HOME ($svchome) — managed-only is not enforced" \
    || ok "(q) a host-path disk is refused from the service's side, even under its own home"
  as_svc incus --project "$ps_" profile delete drill-hostpath >/dev/null 2>&1
else
  no "(q) the service could not create a profile in its own project — the host-path probe proves nothing"
fi
rmdir "$svchome" 2>/dev/null
# Minting through box itself, as the service: the same 'box new' a person
# runs, honoring this drill's container mode.
if as_svc box new --name drill-svc "${MODE[@]}" "${DISK[@]}" >/dev/null 2>&1; then
  ok "(q) the service mints a box on boxnet through its grant (box new)"
  as_svc box rm drill-svc --force >/dev/null 2>&1
else
  no "(q) the service could not 'box new' in its granted project"
fi
rm -rf "$svch"
# --service refuses an incus-admin member: nothing could fence it.
usermod -aG incus-admin "$US"
out="$(box grant --service "$US" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "which no grant can fence" \
  && ok "(q) --service refuses an incus-admin member, by name" \
  || no "(q) --service granted an incus-admin member (rc=$rc) — a fence that binds nothing"
gpasswd -d "$US" incus-admin >/dev/null 2>&1
aud "q. service grant: project '$ps_' service=$(incus project get "$ps_" user.box.service 2>/dev/null) disk=$(incus project get "$ps_" restricted.devices.disk 2>/dev/null) access=$(incus project get "$ps_" restricted.networks.access 2>/dev/null)"

phase "r. a grant's pool and caps, and revoking a service (#282, #283, #285)"
POOL=boxdrillpool
out="$(box grant --service "$US" --pool "$POOL" --pool-size 3GiB --memory 3GiB --cpu 2 --instances 3 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "(r) the grant converges a pool and caps (rc=0)"
else
  no "(r) box grant --pool/caps FAILED (rc=$rc):"; printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
[ "$(incus storage get "$POOL" user.box.grant 2>/dev/null)" = "$US" ] \
  && ok "(r) $POOL exists and is marked $US's grant pool" \
  || no "(r) $POOL carries no user.box.grant=$US"
acc="$(incus project get "$ps_" restricted.storage-pools.access 2>/dev/null)"
[ "$acc" = "$POOL" ] && ok "(r) $ps_ may use $POOL and no other pool" || no "(r) $ps_ restricted.storage-pools.access = '$acc', wanted $POOL"
# $U1 was granted before this pool was there (#348).
as_u "$U1" incus storage volume create "$POOL" drill-steal size=8MiB >/dev/null 2>&1 \
  && no "(r) $U1 made a volume on $POOL, which is not theirs" \
  || ok "(r) $U1, granted before $POOL was made, cannot use it"
as_u "$U1" box disk 2>/dev/null | grep -qw "$POOL" && no "(r) box disk offers $POOL to $U1" || ok "(r) box disk does not offer $POOL to $U1"
for kv in "memory 3GiB" "cpu 2" "instances 3"; do
  [ "$(incus project get "$ps_" "limits.${kv% *}" 2>/dev/null)" = "${kv#* }" ] \
    && ok "(r) $ps_ limits.${kv% *} = ${kv#* }" \
    || no "(r) $ps_ limits.${kv% *} = '$(incus project get "$ps_" "limits.${kv% *}" 2>/dev/null)', wanted ${kv#* }"
done
svch="$(mktemp -d)"; chown "$US" "$svch"
as_svc incus --project "$ps_" storage volume create default drill-vol size=8MiB >/dev/null 2>&1 \
  && no "(r) the service created a volume on 'default' — the pool confinement does not bind" \
  || ok "(r) a volume on 'default' is refused from the service's side"
as_svc incus --project "$ps_" storage volume create "$POOL" drill-vol size=8MiB >/dev/null 2>&1 \
  && ok "(r) a volume on its own pool works" \
  || no "(r) the service could not create a volume on its own pool $POOL"
# #283 (ruled: fail loudly): a plain 'box new' whose defaults exceed the caps
# refuses before minting, naming the sizes that fit; sized to fit, it mints.
pout="$(as_svc box new --name drill-pool "${MODE[@]}" 2>&1)"; prc=$?
if [ "$prc" -eq 2 ] && printf '%s' "$pout" | grep -q -- '--disk <less than'; then
  ok "(r) a plain box new over the caps refuses before minting, naming the sizes that fit"
else
  no "(r) a plain box new over the caps did not refuse cleanly (rc=$prc):"; printf '%s\n' "$pout" | tail -3 | sed 's/^/        /'
fi
# A VM root needs more than the 3GiB budget can hold beside its image; the
# pool mint is measured in container mode (CI's), skipped honestly otherwise.
if [ "${MODE[*]:-}" != "--container" ]; then
  note "(r) the fitting pool mint runs in container mode only (a VM image + root exceed the 3GiB test budget)"
elif out="$(as_svc box new --name drill-pool "${MODE[@]}" --disk 1GiB 2>&1)"; then
  rp="$(as_svc incus --project "$ps_" config device get drill-pool root pool 2>/dev/null \
        || as_svc incus --project "$ps_" profile device get box-profile root pool 2>/dev/null)"
  [ "$rp" = "$POOL" ] && ok "(r) box new as the service lands on $POOL" || no "(r) box new landed on '$rp', not $POOL"
  as_svc box rm drill-pool --force >/dev/null 2>&1
else
  no "(r) box new as a capped, pooled service failed:"; printf '%s\n' "$out" | tail -5 | sed 's/^/        /'
fi
as_svc incus --project "$ps_" profile create drill-tool >/dev/null 2>&1
# A unit running AS the service: revoke must refuse and name it.
systemd-run --quiet --uid="$US" --unit=boxdrill-svc sleep 600 >/dev/null 2>&1
out="$(BOX_YES=1 box revoke "$US" --purge --purge-pool 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "boxdrill-svc.service"; then
  ok "(r) revoke refuses while boxdrill-svc.service runs as the service, by name"
else
  no "(r) revoke did not refuse under a running unit (rc=$rc):"; printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
systemctl stop boxdrill-svc >/dev/null 2>&1
out="$(BOX_YES=1 box revoke "$US" --purge --purge-pool 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then
  ok "(r) stopped, the service revokes with --purge --purge-pool (a tool profile and a custom volume inside)"
else
  no "(r) revoke --purge --purge-pool FAILED (rc=$rc):"; printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
incus project show "$ps_" >/dev/null 2>&1 && no "(r) $ps_ survived the purge" || ok "(r) $ps_ is gone"
incus storage show "$POOL" >/dev/null 2>&1 && no "(r) $POOL survived --purge-pool" || ok "(r) $POOL is gone"
incus project list -f csv -c n | sed 's/ (current)$//' | while IFS= read -r pr; do incus project show "$pr" </dev/null; done | grep -w "$POOL" \
  && no "(r) a project still names $POOL" || ok "(r) no project names $POOL any more"
rm -rf "$svch"
aud "r. pool+caps: pool=$POOL, revoke under a unit rc refused, purge-pool leaves nothing"

phase "s. can a granted user reach a SECOND project? (#253 member 2, measured)"
# The whole price of a shared-project design turned on this, and it was read
# from documentation. Measured here on the real daemon: a hand-made project
# with a profile in it, read by a granted user over incus-user's socket.
if out="$(box grant --service "$US" --disk 10GiB 2>&1)"; then
  ok "(s) the service is re-granted after its purge (the precondition for this measurement)"
else
  no "(s) re-granting the service after its purge FAILED — the measurement below would be vacuous:"
  printf '%s\n' "$out" | tail -4 | sed 's/^/        /'
fi
svch="$(mktemp -d)"; chown "$US" "$svch"
incus project create boxdrill-shared >/dev/null 2>&1
incus --project boxdrill-shared profile create drill-secret >/dev/null 2>&1
sout="$(as_svc incus --project boxdrill-shared profile list --format csv 2>&1)"; src=$?
if printf '%s' "$sout" | grep -q drill-secret; then
  no "(s) a granted user READ another project's profile — incus-user does not confine projects"
  second_project="readable"
elif [ "$src" -ne 0 ]; then
  ok "(s) a second project is HARD-REFUSED to a granted user (rc=$src: $(printf '%s' "$sout" | grep -v 'first time running Incus' | tail -1))"
  second_project="hard-refused"
else
  ok "(s) a second project answers a granted user with its OWN project's view, never the other's"
  second_project="silently-scoped"
fi
# The admins' own project too: a granted service must not see 'default'.
dout="$(as_svc incus --project default list --format csv -c n 2>&1)"; drc=$?
if [ "$drc" -ne 0 ] || [ -z "$dout" ]; then
  ok "(s) the 'default' project is closed to a granted user too (rc=$drc)"
else
  no "(s) a granted user LISTED the default project: $(printf '%s' "$dout" | head -3 | tr '\n' ' ')"
fi
incus project delete boxdrill-shared >/dev/null 2>&1 || { incus --project boxdrill-shared profile delete drill-secret >/dev/null 2>&1; incus project delete boxdrill-shared >/dev/null 2>&1; }
aud "s. second project to a granted user: $second_project (rc=$src) — docs/plans/multi-owner-boxes.md cites this"

phase "t. a shared tenant — a group acts as a service through box --as (#287)"
if [ ! -x /usr/bin/box ]; then
  note "(t) box is not installed globally (/usr/bin/box) — sharing needs it; phase skipped"
else
  groupadd boxdrillgrp 2>/dev/null
  useradd -m boxdrillm 2>/dev/null; useradd -m boxdrillo 2>/dev/null
  usermod -aG boxdrillgrp boxdrillm
  out="$(box grant --service "$US" --share boxdrillgrp 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "holds EVERYTHING"; then
    ok "(t) --share converges and SHOUTS the credential blast radius"
  else
    no "(t) --share failed or never warned (rc=$rc):"; printf '%s\n' "$out" | tail -6 | sed 's/^/        /'
  fi
  visudo -cf "/etc/sudoers.d/box-share-$US" >/dev/null 2>&1 \
    && ok "(t) the sudoers rule validates" || no "(t) the sudoers rule does not validate"
  if out="$(runuser -u boxdrillm -- box --as "$US" list 2>&1)"; then
    ok "(t) a group member acts as the tenant (box --as $US list)"
  else
    no "(t) a group member could not 'box --as $US list':"; printf '%s\n' "$out" | tail -5 | sed 's/^/        /'
  fi
  if out="$(runuser -u boxdrillm -- box --as "$US" new --name drill-shared "${MODE[@]}" --cpu 1 --memory 1GiB --disk 1GiB 2>&1)"; then
    incus --project "$ps_" list --format csv -c n 2>/dev/null | grep -qx drill-shared \
      && ok "(t) a member's box lands in the tenant's project $ps_" \
      || no "(t) the member's box is not in $ps_"
    # box cp as a member (#278): the plain grammar, a directory each way. The
    # member's box reads and writes the host side as the MEMBER; the tenant
    # sees only a tar stream.
    mh="$(getent passwd boxdrillm | cut -d: -f6)"
    mkdir -p "$mh/cpd/sub"; echo member-bytes > "$mh/cpd/sub/f"; chown -R boxdrillm: "$mh/cpd"
    if runuser -u boxdrillm -- sh -c "cd '$mh' && box --as '$US' cp cpd drill-shared:cpd" >/dev/null 2>&1 \
       && [ "$(incus --project "$ps_" exec drill-shared -- cat /root/cpd/sub/f 2>/dev/null)" = member-bytes ]; then
      ok "(t) a member pushes a directory with plain 'box --as $US cp' (#278)"
    else no "(t) a member could not push a directory with 'box --as $US cp'"; fi
    if runuser -u boxdrillm -- sh -c "cd '$mh' && box --as '$US' cp drill-shared:cpd back" >/dev/null 2>&1 \
       && [ "$(cat "$mh/back/sub/f" 2>/dev/null)" = member-bytes ] && [ "$(stat -c %U "$mh/back/sub/f" 2>/dev/null)" = boxdrillm ]; then
      ok "(t) a member pulls it back, owned by the member, not the tenant (#278)"
    else no "(t) a member's pull did not land member-owned in their home"; fi
    # A door as a member (#324): the socket is the member's, never the group's.
    doors t drill-shared boxdrillm "$US"
    out="$(runuser -u boxdrillo -- box --as "$US" expose drill-shared 3000 2>&1)"; rc=$?
    [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "boxdrillgrp" \
      && ok "(t) an outsider opens no door to the tenant's box (#324)" \
      || no "(t) an outsider's box expose: rc=$rc, said: $(printf '%s' "$out" | head -1)"
    runuser -u boxdrillm -- box --as "$US" rm drill-shared --force >/dev/null 2>&1
  else
    no "(t) a group member could not mint as the tenant:"; printf '%s\n' "$out" | tail -5 | sed 's/^/        /'
  fi
  out="$(runuser -u boxdrillo -- box --as "$US" list 2>&1)"; rc=$?
  [ "$rc" -eq 2 ] && printf '%s' "$out" | grep -q "boxdrillgrp" \
    && ok "(t) an outsider is refused (exit 2), told the group to join" \
    || no "(t) an outsider was not refused properly (rc=$rc)"
  runuser -u boxdrillm -- sudo -n -u "$US" /bin/sh -c true >/dev/null 2>&1 \
    && no "(t) a member got a SHELL as the tenant — the rule is wider than box" \
    || ok "(t) a member gets box as the tenant, never a shell"
  box grant --service "$US" --unshare >/dev/null 2>&1
  [ ! -e "/etc/sudoers.d/box-share-$US" ] && ok "(t) --unshare removes the rule" || no "(t) --unshare left the rule"
  userdel -r boxdrillm >/dev/null 2>&1; userdel -r boxdrillo >/dev/null 2>&1; groupdel boxdrillgrp >/dev/null 2>&1
fi
rm -rf "$svch"
aud "t. shared tenant via box --as: $([ -x /usr/bin/box ] && echo measured || echo skipped-no-global-install)"

echo
echo "════════════════════════════════════════════"
echo "  $pass passed, $fail failed"
if [ "${#findings[@]}" -gt 0 ]; then
  echo; printf '  %s\n' "${findings[@]}"
fi
echo
echo "  #74 audit answers:"
printf '   · %s\n' "${audit[@]}"
echo
[ "$fail" -eq 0 ] && echo "  VERDICT: the restricted tier HOLDS — grant/confine/isolate/revoke, measured." \
                  || echo "  VERDICT: the tier does NOT hold — see the findings."
[ "$fail" -eq 0 ]
