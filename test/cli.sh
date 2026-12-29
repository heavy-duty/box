#!/usr/bin/env bash
# Dependency-free CLI assertions for box. Run: bash test/cli.sh
#
# Runnable by a NON-root user with NO Incus installed — that is the whole point.
# Anything that needs a real incus daemon (every lifecycle command) is proven the
# way rig proves its root-only paths: source the pure function and drive it against
# a fixture, or grep the load-bearing line so a deleted guard cannot ship green.
# Deliberately no `set -e` — the harness asserts on failing commands.
set -u
# BOX_YES is this family's documented automation switch, so an operator's CI
# wrapper may well export it. Checks that drive a destructive script for real
# would then take the CONSENT arm instead of the refusal they are asserting —
# turning this suite into `box uninstall --purge-host` on the host it runs on.
# Individual call sites use `env -u BOX_YES`; this is the belt to that braces,
# so the header's "runnable anywhere" promise cannot be broken by one export.
unset BOX_YES
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# No check here looks at this machine's own cards: 'box gpu' and what asks for a
# card before a start see an empty host, but for the section that builds one.
BOX_GPU_ROOT="$(mktemp -d)" || exit 1; export BOX_GPU_ROOT
PASS=0 FAIL=0
# Nor may a check that forgets its stubs reach the sudo of this machine (#331).
SAFE="$(mktemp -d)"
printf '#!/bin/sh\necho "sudo: not in this suite: $*" >&2\nexit 1\n' > "$SAFE/sudo"; chmod +x "$SAFE/sudo"
PATH="$SAFE:$PATH"

# check <desc> <want_exit> <want_substr> <cmd...>
# Runs cmd, asserts exit code and (if non-empty) that combined output
# contains want_substr.
check() {
  local desc="$1" want="$2" substr="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -ne "$want" ]; then
    echo "FAIL: $desc — exit $rc, wanted $want"
    printf '%s\n' "$out" | sed 's/^/    /'
    FAIL=$((FAIL + 1)); return
  fi
  if [ -n "$substr" ] && ! printf '%s' "$out" | grep -qF -e "$substr"; then
    echo "FAIL: $desc — output missing '$substr'"
    printf '%s\n' "$out" | sed 's/^/    /'
    FAIL=$((FAIL + 1)); return
  fi
  echo "ok: $desc"; PASS=$((PASS + 1))
}

BOX="$ROOT/bin/box"

# What Incus says about disks (#340), for every incus stub that sources this. 'box'
# asks before it makes anything. Sizes in GiB:
#   DISK_POOLS   <pool>=<total>[=<used>] ...            (default=1000)
#   DISK_BOXES   <box>=<size or ->[=<used>[=<snapshots>[=VM]]] ...   on 'default';
#                without it the names that the checks use, of 20 each
#   DISK_VOLS    <pool>/<disk>=<size>[=<box>[=hand]] ...   for VMs when DISK_VM is set
#   DISK_SNAP    the extra disks, <pool>/<disk>, that a snapshot of a box had
#   DISK_USER    <project>=<its limits.disk>: the caller sees only that one
#   DISK_GRANTS  <project>=<its limits.disk> ...
#   DISK_CONFIG  <project>=<key>=<value> ...: more of what a project has set
#   DISK_DEAD    no answer
#   DISK_AWAY    <pool>, which is not available
#   DISK_FAILS   how often a list of volumes fails, as while a box is deleted
#   DISK_MUTE    no answer about a snapshot
#   DISK_OLD     like DISK_BOXES: what a snapshot says of the boxes
export DISK_STUB; DISK_STUB="$(mktemp)"
cat > "$DISK_STUB" <<'STUB'
disk_stub() {   # 9: not a question about disks, so the stub's own
  local at="${2#*:}" v p n u s mine IFS=' '
  at="${at%%#*}"   # as a server sees it (#356)
  [ "${1:-}" = query ] || return 9
  local some="work=20 src=20 rm=20 w=20 w1=20 w2=20 w3=20 w5=20 w9=20 late=20"
  field() { cut -d= -f"$1" <<<"$2="; }
  b() { awk -v n="$1" 'BEGIN { printf "%.0f", n * 1073741824 }'; }
  mine="$(field 1 "${DISK_USER:-default}")"
  devices() {   # devices <box> <tabs> [<its extra disks>]
    local v t="$2" d list="${3-}"
    [ $# -gt 2 ] || for v in ${DISK_VOLS:-}; do [[ ",$(field 3 "$v")," != *",$1,"* ]] || list+=" $(field 1 "$v")"; done
    printf '%s"expanded_devices": {\n' "$t"
    for v in $list; do d="${v#*/}"; printf '%s\t"%s": {\n%s\t\t"pool": "%s",\n%s\t\t"source": "%s",\n%s\t\t"type": "disk"\n%s\t},\n' "$t" "$d" "$t" "${v%%/*}" "$t" "$d" "$t" "$t"; done
    for v in ${DISK_BOXES-$some}; do
      [ "$(field 1 "$v")" = "$1" ] || continue
      printf '%s\t"root": {\n%s\t\t"path": "/",\n%s\t\t"pool": "default",\n' "$t" "$t" "$t"
      [ "$(field 2 "$v")" = - ] || printf '%s\t\t"size": "%sGiB",\n' "$t" "$(field 2 "$v")"
      printf '%s\t\t"type": "disk"\n%s\t}\n' "$t" "$t"
    done
    printf '%s}\n' "$t"
  }
  case "$at" in
    "/1.0/storage-pools?recursion=1") echo '['
      for v in ${DISK_POOLS:-default=1000}; do printf '\t{\n\t\t"driver": "btrfs",\n\t\t"name": "%s",\n\t\t"status": "%s"\n\t},\n' "$(field 1 "$v")" "$([ "$(field 1 "$v")" = "${DISK_AWAY:-}" ] && echo Unavailable || echo Created)"; done; echo ']' ;;
    "/1.0/projects?recursion=1") echo '['
      for v in ${DISK_USER:-default ${DISK_GRANTS:-}}; do
        printf '\t{\n\t\t"config": {\n'; [ -z "$(field 2 "$v")" ] || printf '\t\t\t"limits.disk": "%sGiB",\n' "$(field 2 "$v")"
        for n in ${DISK_CONFIG:-}; do [ "$(field 1 "$n")" != "$(field 1 "$v")" ] || printf '\t\t\t"%s": "%s",\n' "$(field 2 "$n")" "$(field 3 "$n")"; done
        printf '\t\t\t"user.x": "1"\n\t\t},\n\t\t"name": "%s"\n\t},\n' "$(field 1 "$v")"; done; echo ']' ;;
    "/1.0/instances?"*) echo '['
      for v in ${DISK_BOXES-$some}; do
        printf '\t{\n\t\t"expanded_config": {\n\t\t\t"user.box": "1"\n\t\t},\n'; devices "$(field 1 "$v")" $'\t\t'
        printf '\t\t"name": "%s",\n\t\t"project": "%s",\n\t\t"status": "%s"\n\t},\n' "$(field 1 "$v")" "$mine" "${DISK_STATE:-Running}"; done; echo ']' ;;
    /1.0/instances/*/snapshots\?*) echo '[]' ;;
    /1.0/instances/*/snapshots/*\?project=*) [ -z "${DISK_MUTE:-}" ] || { rm -f "$DISK_STUB.$$"; echo "Error: no answer" >&2; exit 1; }; echo '{'; v="${at#/1.0/instances/}"; DISK_BOXES="${DISK_OLD:-${DISK_BOXES-$some}}"; devices "${v%%/*}" $'\t' "${DISK_SNAP:-}"; echo '}' ;;
    /1.0/instances/*\?project=*) case "$at" in */logs/*|*recursion*) return 9 ;; esac
      echo '{'; v="${at#/1.0/instances/}"; devices "${v%%\?*}" $'\t'; echo '}' ;;
    /1.0/storage-pools/*/resources) p="${at#/1.0/storage-pools/}"; p="${p%%/*}"
      for v in ${DISK_POOLS:-default=1000}; do [ "$(field 1 "$v")" != "$p" ] || { u="$(field 3 "$v")"; printf '{\n\t"space": {\n\t\t"total": %s,\n\t\t"used": %s\n\t}\n}\n' "$(b "$(field 2 "$v")")" "$(b "${u:-1}")"; }; done ;;
    /1.0/storage-pools/*/volumes?*) p="${at#/1.0/storage-pools/}"; p="${p%%/*}"
      if [ -n "${DISK_FAILS:-}" ]; then echo >>"$DISK_STUB.n"
        if [ "$(wc -l <"$DISK_STUB.n")" -le "$DISK_FAILS" ]; then rm -f "$DISK_STUB.$$"; echo "Error: ${DISK_ERROR:-Failed to fetch instance \"z\" in project \"default\": Instance not found}" >&2; exit 1; fi
      fi; echo '['
      [ "$p" != default ] || for v in ${DISK_BOXES-$some}; do
        s=""; for n in $(seq "$(field 4 "$v" | grep . || echo 0)"); do s+=$'\n\t\t\t{\n\t\t\t\t"name": "s'"$n"$'"\n\t\t\t},'; done
        printf '\t{\n\t\t"content_type": "filesystem",\n\t\t"name": "%s",\n\t\t"project": "%s",\n\t\t"snapshots": [%s\n\t\t],\n\t\t"state": {\n\t\t\t"usage": {\n\t\t\t\t"used": %s\n\t\t\t}\n\t\t},\n\t\t"type": "%s"\n\t},\n' \
          "$(field 1 "$v")" "$mine" "$s" "$(b "$(field 3 "$v" | grep . || echo 0)")" "$([ "$(field 5 "$v")" = VM ] && echo virtual-machine || echo container)"; done
      for v in ${DISK_VOLS:-}; do n="$(field 1 "$v")"; [ "${n%%/*}" = "$p" ] || continue
        printf '\t{\n\t\t"config": {\n\t\t\t"size": "%s"%s\n\t\t},\n\t\t"content_type": "%s",\n\t\t"name": "%s",\n\t\t"project": "%s",\n\t\t"state": {\n\t\t\t"usage": {\n\t\t\t\t"total": 1\n\t\t\t}\n\t\t},\n\t\t"type": "custom"\n\t},\n' \
          "$(b "$(field 2 "$v")")" "$([ "$(field 4 "$v")" = hand ] || printf ',\n\t\t\t"user.box.disk": "1"')" "$([ -n "${DISK_VM:-}" ] && echo block || echo filesystem)" "${n#*/}" "$mine"; done
      echo ']' ;;
    *) return 9 ;;
  esac
}
if [ "${1:-}" = query ]; then
  disk_stub "$@" > "$DISK_STUB.$$"; case $? in 9) rm -f "$DISK_STUB.$$" ;; *) said="$(cat "$DISK_STUB.$$")"; rm -f "$DISK_STUB.$$"; [ -z "${DISK_DEAD:-}" ] || exit 1; printf '%s\n' "$said"; exit 0 ;; esac
fi
STUB
# The host's file system for df: its size and what is free, in GiB.
DISK_DF="$(mktemp)"; cat > "$DISK_DF" <<'STUB'
#!/usr/bin/env bash
read -r s f <<<"${FAKE_HOST:-500 400}"; G=1073741824
printf 'head\n%s %s %s /\n' $((s * G)) $(((s - f) * G)) $((f * G))
STUB
chmod +x "$DISK_DF"
# No check here looks at this machine's own pools.
export BOX_BTRFS_SYS=/nonexistent BOX_INCUS_DISKS=/nonexistent/disks BOX_DISK_LOCK; BOX_DISK_LOCK="$(mktemp)"

# ---------------------------------------------------------------------------
# The CLI contract: dispatch, help, usage errors. No incus needed — these all
# resolve before any daemon call. Exit codes are box's own (0 ok / 1 wrong /
# 2 you-asked-wrong), read straight from bin/box and confirmed by running it.
# ---------------------------------------------------------------------------
# box with no args is 'help' (cmd="${1:-help}"), which prints the general usage
# and exits 0 — NOT rig's exit-2 bare-usage. Assert box's actual contract.
check "no args → general help, exit 0"        0 "USAGE"            "$BOX"
check "no args help names the command form"   0 "box <command>"   "$BOX"
check "--help exits 0"                         0 "USAGE"            "$BOX" --help
check "-h exits 0"                             0 "USAGE"            "$BOX" -h
check "help exits 0"                           0 "USAGE"            "$BOX" help
check "help <command> → that command's usage"  0 "usage: box new"  "$BOX" help new
check "--version exits 0"                       0 "box"             "$BOX" --version
# Unknown command is a usage error (2), and it says so — the suggester may add a
# 'did you mean', but the stem is stable.
check "unknown command exits 2"                2 "unknown command" "$BOX" frobnicate
check "unknown command points at help"         2 "box help"        "$BOX" zzzzzz
# Options before the command are the classic mistake; box names the fix.
check "option before command exits 2"          2 "options come after the command" "$BOX" --json list
# A missing required positional is a usage error carrying that command's synopsis.
check "new without --name exits 2"             2 "usage: box new"    "$BOX" new
check "shell without a box exits 2"            2 "usage: box shell"  "$BOX" shell
check "root without a box exits 2"             2 "usage: box root"   "$BOX" root
check "checkup without a box exits 2"          2 "usage: box checkup" "$BOX" checkup
check "restore without arg2 needs a box first" 2 "usage: box restore" "$BOX" restore
# An unknown flag is refused, not swallowed as a positional (the --labl bug).
check "unknown flag on list exits 2"           2 "unknown option"   "$BOX" list --nope
# A flag that needs a value and gets none.
check "--name with no value exits 2"           2 "--name needs a value" "$BOX" new --name
check "new: --from refuses --autostart (the source's boot demands ride along)" 2 \
  "drop --autostart/--require-vm" "$BOX" new --name copy --from work --autostart
check "new: --user is refused — box creates no users (#291)" 2 \
  "--user is for 'box shell', 'box exec' and 'box cp' (got it on 'new')" "$BOX" new --name work --user claude
check "new: --from keeps named sizes on the fresh-mint side (#159)" 2 \
  "explicit --cpu/--memory/--disk overrides, not --size" \
  "$BOX" new --name copy --from work --size medium
check "new: an unknown named size is refused (#159)" 2 \
  "--size must be small, medium, or large" "$BOX" new --name work --size huge
check "help new: publishes the large size row (#159)" 0 "large       8    16GiB  120GiB" \
  "$BOX" help new

# ---------------------------------------------------------------------------
# box checkup — the guest-side fitness report (#258). doctor remains the host
# report; this path enters one named guest as root and only reads state.
# ---------------------------------------------------------------------------
check "help checkup: asks whether one guest is fit" 0 "guest is fit" "$BOX" help checkup
check "help checkup: documents its finding exit status" 0 "exits 0" "$BOX" help checkup
checkup_row() {
  local row; row="$(grep -F '"checkup^' "$BOX")"
  case "$row" in *"fn:cmd_checkup"*) printf checkup ;; *) return 1 ;; esac
}
check "checkup: is a separate command from doctor" 0 "checkup" checkup_row
check "checkup: current mints carry a seed generation" 0 "user.box.seed" \
  grep -F 'user.box.seed=' "$BOX"
check "checkup: mints are the seed/3 generation (#290, #291)" 0 "seed/3" \
  grep -F 'seed_generation=seed/3' "$BOX"

CHECKUP="$ROOT/guest/checkup.sh"
check "checkup: guest probe exists" 0 "" test -f "$CHECKUP"
check "checkup: guest probe is valid bash" 0 "" bash -n "$CHECKUP"
check "checkup: OOM history covers every retained boot, not only journalctl -k" 0 \
  "_TRANSPORT=kernel" grep -F '_TRANSPORT=kernel' "$CHECKUP"
check "checkup: guest probe contains no mutation command" 1 "" \
  grep -nE '(^|[;&|[:space:]])(touch|mkdir|rm|mv|cp|install|truncate|mount|swapon|swapoff|systemctl|sed -i)([;&|[:space:]]|$)|(^|[[:space:]])>[^&]' "$CHECKUP"
checkup_host_mutates() {
  awk '/^cmd_checkup\(\) \{/,/^\}/' "$BOX" \
    | grep -qE 'incus (config set|config unset|file push)'
}
check "checkup: host wrapper does not change instance config" 1 "" checkup_host_mutates

CKWORK="$(mktemp -d)"
CKSHIM="$CKWORK/shim"; mkdir -p "$CKSHIM"
cat > "$CKSHIM/free" <<'SHIM'
#!/usr/bin/env bash
[ "${FAKE_FREE_RC:-0}" -eq 0 ] || { printf '%s\n' "${FAKE_FREE_ERROR:-free failed}" >&2; exit "${FAKE_FREE_RC}"; }
printf 'Mem: %s 0 0 0 0 %s\nSwap: %s 0 %s\n' \
  "${FAKE_MEM_TOTAL:?}" "${FAKE_MEM_AVAILABLE:?}" \
  "${FAKE_SWAP_TOTAL:-0}" "${FAKE_SWAP_TOTAL:-0}"
SHIM
cat > "$CKSHIM/df" <<'SHIM'
#!/usr/bin/env bash
[ "${FAKE_DF_RC:-0}" -eq 0 ] || { printf '%s\n' "${FAKE_DF_ERROR:-df failed}" >&2; exit "${FAKE_DF_RC}"; }
printf '1B-blocks Avail Use%%\n%s %s %s\n' \
  "${FAKE_DISK_TOTAL:?}" "${FAKE_DISK_AVAILABLE:?}" "${FAKE_DISK_USED:?}"
SHIM
cat > "$CKSHIM/findmnt" <<'SHIM'
#!/usr/bin/env bash
[ "${FAKE_FINDMNT_RC:-0}" -eq 0 ] || { printf '%s\n' "${FAKE_FINDMNT_ERROR:-}" >&2; exit "${FAKE_FINDMNT_RC}"; }
printf '%s %s %s\n' "${FAKE_TMP_FSTYPE:?}" "${FAKE_TMP_SIZE:?}" "${FAKE_TMP_OPTIONS:-rw}"
SHIM
cat > "$CKSHIM/journalctl" <<'SHIM'
#!/usr/bin/env bash
[ "${FAKE_JOURNAL_RC:-0}" -eq 0 ] || { printf '%s\n' "${FAKE_JOURNAL_ERROR:-permission denied}" >&2; exit "${FAKE_JOURNAL_RC}"; }
printf '%s' "${FAKE_JOURNAL_OUTPUT:-}"
SHIM
cat > "$CKSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
case "$1" in
  config)
    case "${*: -1}" in
      user.box) printf '1\n' ;;
      user.box.seed) printf 'seed/3\n' ;;
      limits.memory.swap) printf 'allowed\n' ;;
    esac ;;
  list) printf 'virtual-machine\n' ;;
  exec)
    while [ "$1" != -- ]; do shift; done
    shift
    exec "$@" ;;
  *) exit 1 ;;
esac
SHIM
chmod +x "$CKSHIM"/*

run_checkup() { # run_checkup <vm|container> <seed> [swap-policy]
  env PATH="$CKSHIM:$PATH" \
    FAKE_MEM_TOTAL="${FAKE_MEM_TOTAL:-4294967296}" \
    FAKE_MEM_AVAILABLE="${FAKE_MEM_AVAILABLE:-2147483648}" \
    FAKE_SWAP_TOTAL="${FAKE_SWAP_TOTAL:-0}" \
    FAKE_FREE_RC="${FAKE_FREE_RC:-0}" \
    FAKE_DISK_TOTAL="${FAKE_DISK_TOTAL:-42949672960}" \
    FAKE_DISK_AVAILABLE="${FAKE_DISK_AVAILABLE:-8589934592}" \
    FAKE_DISK_USED="${FAKE_DISK_USED:-80%}" \
    FAKE_DF_RC="${FAKE_DF_RC:-0}" \
    FAKE_TMP_FSTYPE="${FAKE_TMP_FSTYPE:-tmpfs}" \
    FAKE_TMP_SIZE="${FAKE_TMP_SIZE:-2147483648}" \
    FAKE_TMP_OPTIONS="${FAKE_TMP_OPTIONS:-rw,nosuid,nodev}" \
    FAKE_FINDMNT_RC="${FAKE_FINDMNT_RC:-0}" \
    FAKE_JOURNAL_RC="${FAKE_JOURNAL_RC:-0}" \
    FAKE_JOURNAL_OUTPUT="${FAKE_JOURNAL_OUTPUT:-}" \
    FAKE_JOURNAL_ERROR="${FAKE_JOURNAL_ERROR:-}" \
    bash "$CHECKUP" "$@"
}

run_checkup_command() {
  env PATH="$CKSHIM:$PATH" \
    FAKE_MEM_TOTAL=4294967296 FAKE_MEM_AVAILABLE=2147483648 \
    FAKE_SWAP_TOTAL=4294967296 \
    FAKE_DISK_TOTAL=42949672960 FAKE_DISK_AVAILABLE=8589934592 \
    FAKE_DISK_USED=80% FAKE_TMP_FSTYPE=tmpfs FAKE_TMP_SIZE=1073741824 \
    FAKE_TMP_OPTIONS=rw,nosuid,nodev FAKE_JOURNAL_RC=0 \
    "$BOX" checkup fixture
}
check "checkup: full CLI resolves the box and streams the guest probe" 0 \
  "8.0 GiB available of 40.0 GiB" run_checkup_command

check "checkup: a VM of an unknown seed is told to remint" 1 "" \
  run_checkup vm unknown
check "checkup: reports disk headroom as numbers" 1 "8.0 GiB available of 40.0 GiB" \
  run_checkup vm unknown
check "checkup: reports memory headroom as numbers" 1 "2.0 GiB available of 4.0 GiB" \
  run_checkup vm unknown
check "checkup: an empty readable kernel journal is explicitly clean" 1 "no OOM kill logged" \
  run_checkup vm unknown

checkup_unknown_seed_finds_only_seed() {
  local out rc=0
  out="$(FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=4294967296 \
    run_checkup vm unknown)" || rc=$?
  [ "$rc" -eq 1 ] \
    && grep -q '^SEED.*unknown' <<<"$out" \
    && ! grep -q '^FIX' <<<"$out"
}
check "checkup: an otherwise-clean unknown seed is a finding" 0 "" \
  checkup_unknown_seed_finds_only_seed

checkup_with_swap() {
  local out; out="$(FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=4294967296 run_checkup vm seed/3)" || return 1
  ! grep -q '^NOTE' <<<"$out" && grep -q "4.0 GiB" <<<"$out" && grep -q "1.0 GiB" <<<"$out"
}
check "checkup: a VM with swap gets no note" 0 "" checkup_with_swap
# box lays no swap (#290), so a VM with none is a NOTE, never a FIX.
checkup_seed3_no_swap() {
  local out rc=0
  out="$(FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=0 run_checkup vm seed/3)" || rc=$?
  [ "$rc" -eq 0 ] && grep -q '^NOTE.*lays no swap' <<<"$out" && ! grep -q '^FIX' <<<"$out"
}
check "checkup: a seed/3 VM with no swap is a note, not a fault (#290)" 0 "" checkup_seed3_no_swap
checkup_container() { FAKE_TMP_SIZE=1073741824 run_checkup container seed/3 allowed; }
check "checkup: container swap is host-managed, never a missing-swap fault" 0 "host-managed" \
  checkup_container
checkup_container_no_vm_fault() {
  local out; out="$(checkup_container)"
  ! grep -q "missing swap" <<<"$out"
}
check "checkup: container with no swap has no VM swap finding" 0 "" \
  checkup_container_no_vm_fault
checkup_unmounted_tmp_continues() {
  local out rc=0
  out="$(FAKE_FINDMNT_RC=1 FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=4294967296 \
    run_checkup vm seed/3)" || rc=$?
  [ "$rc" -eq 1 ] \
    && grep -q "TMP.*could not determine /tmp's mount" <<<"$out" \
    && grep -q '^SWAP.*4.0 GiB total' <<<"$out" \
    && grep -q '^OOM.*no OOM kill logged' <<<"$out"
}
check "checkup: an unmounted /tmp is explicit and later checks still run" 0 "" \
  checkup_unmounted_tmp_continues

checkup_unreadable_metrics_continue() {
  local out rc=0
  out="$(FAKE_DF_RC=1 FAKE_FREE_RC=1 FAKE_TMP_SIZE=1073741824 \
    run_checkup container seed/3 allowed)" || rc=$?
  [ "$rc" -eq 1 ] \
    && grep -q '^DISK.*could not determine disk headroom' <<<"$out" \
    && grep -q '^MEMORY.*could not determine memory headroom' <<<"$out" \
    && grep -q '^SWAP.*host-managed' <<<"$out" \
    && grep -q '^OOM.*no OOM kill logged' <<<"$out"
}
check "checkup: unreadable headroom is explicit and later checks still run" 0 "" \
  checkup_unreadable_metrics_continue

checkup_unreadable_journal() {
  FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=4294967296 \
    FAKE_JOURNAL_RC=1 FAKE_JOURNAL_ERROR="permission denied" run_checkup vm seed/3
}
check "checkup: unreadable OOM history is not reported clean" 1 "could not read kernel journal" \
  checkup_unreadable_journal
checkup_unreadable_not_clean() {
  local out; out="$(checkup_unreadable_journal 2>&1 || true)"
  ! grep -q "no OOM kill logged" <<<"$out"
}
check "checkup: unreadable OOM history does not claim none" 0 "" \
  checkup_unreadable_not_clean

checkup_permission_words_are_data() {
  FAKE_TMP_SIZE=1073741824 FAKE_SWAP_TOTAL=4294967296 \
    FAKE_JOURNAL_OUTPUT="kernel audit: permission denied to pid 7" run_checkup vm seed/3
}
check "checkup: readable journal content does not impersonate a read failure" 0 \
  "no OOM kill logged" checkup_permission_words_are_data

rm -rf "$CKWORK"

# ---------------------------------------------------------------------------
# box exec — preserve command argv across the login-environment boundary
# (#169). `sudo -i <command...>` joins argv into one shell string; its escaped
# newline becomes a continuation, so a multi-line body can fuse into a
# different valid command and still return 0. Drive cmd_exec through a fake
# incus boundary that validates the wrapper shape and then executes it. This
# test therefore fails against the old -i implementation before trusting the
# marker files.
# ---------------------------------------------------------------------------
EXECFN="$(mktemp)"
awk '/^(session|incus_run|incus_stayed|cmd_exec)\(\) \{/,/^\}/' "$BOX" > "$EXECFN"
check "box exec: cmd_exec extracted (guards the grep)" 0 "exec \"\$@\"" cat "$EXECFN"
check "box exec: extracted function is valid bash" 0 "" bash -n "$EXECFN"
check "box exec: command argv never rides sudo -i" 1 "" grep -q -- ' -i ' "$EXECFN"
check "box exec: --user enters through runuser, never guest sudo (#291 review)" 1 "" grep -q 'sudo' "$EXECFN"

exec_fixture() { # exec_fixture <command> [arg...]
  bash -c '
    set -e
    . "$0"
    require_guest_user() { guest_shell=/bin/bash; }
    # Strict: an && chain does not abort under set -e, so a mismatch must exit
    # explicitly or the fixture passes by running the payload anyway.
    incus() {
      if ! { [ "$1" = exec ] && [ "$2" = fixture ] && [ "$3" = -- ]; }; then echo "BAD WRAPPER: $*" >&2; exit 9; fi
      shift 3
      if ! { [ "$1" = runuser ] && [ "$2" = -u ] && [ "$3" = fixture-user ] && [ "$4" = -- ] && [ "$5" = env ] && [ "$6" = SHELL=/bin/bash ]; }; then echo "BAD WRAPPER: $*" >&2; exit 9; fi
      shift 6
      "$@"
    }
    inst=fixture; user=fixture-user remote="" INCUS_RUN=/nonexistent
    args=(fixture "$@")
    cmd_exec
  ' "$EXECFN" "$@"
}
# The ROOT path (#291's default): no sudo at all, the same argv-preserving
# bash -lc wrapper, straight through incus exec.
exec_root_fixture() {
  bash -c '
    set -e
    . "$0"
    incus() {
      if ! { [ "$1" = exec ] && [ "$2" = fixture ] && [ "$3" = -- ] && [ "$4" = bash ] && [ "$5" = -lc ]; }; then echo "BAD WRAPPER: $*" >&2; exit 9; fi
      shift 3
      "$@"
    }
    inst=fixture; user="" remote="" INCUS_RUN=/nonexistent
    args=(fixture "$@")
    cmd_exec
  ' "$EXECFN" "$@"
}

EXEC_STATE="$(mktemp -d)"
exec_body="set -euo pipefail
touch '$EXEC_STATE/step-one'
touch '$EXEC_STATE/step-two'"
check "box exec: silent-success multiline body executes each statement" 0 "" \
  exec_fixture bash -lc "$exec_body"
check "box exec: multiline step one was not fused into set argv" 0 "" \
  test -f "$EXEC_STATE/step-one"
check "box exec: multiline step two was not fused into set argv" 0 "" \
  test -f "$EXEC_STATE/step-two"
check "box exec: plain argv remains separate" 0 "one argument" \
  exec_fixture printf '%s\n' "one argument"
rm -f "$EXEC_STATE"/step-*
check "box exec (root default, #291): a multiline body executes each statement" 0 "" \
  exec_root_fixture bash -lc "$exec_body"
check "box exec (root default): step one ran" 0 "" test -f "$EXEC_STATE/step-one"
check "box exec (root default): step two ran" 0 "" test -f "$EXEC_STATE/step-two"
check "box exec (root default): plain argv remains separate" 0 "one argument" \
  exec_root_fixture printf '%s\n' "one argument"
rm -rf "$EXEC_STATE"
rm -f "$EXECFN"

# --- Incus goes away under a session (#337) ----------------------------------
# FAKE_MEANWHILE is what happens to Incus before its client ends with FAKE_RC. The
# link is systemd's id of the service's run; 'pid' is what a remote answers.
IR="$(mktemp -d)"
cat > "$IR/incus" <<'SHIM'
#!/usr/bin/env bash
case "$*" in
  "config get --expanded "*) echo 1 ;;
  "exec lab:work -- true") [ ! -e "$IR/stopping" ] || { echo "Error: Incus is shutting down" >&2; exit 1; } ;;
  "exec "*"getent passwd"*) echo "ann:x:1000:1000::/home/ann:/bin/bash" ;;
  "exec "*"echo d; else echo f"*) echo "${FAKE_KIND:-f}" ;;
  "list "*"--columns t") echo CONTAINER ;;
  "config get "*|"file push "*) ;;
  "exec "*)
    case "${FAKE_MEANWHILE:-}" in
      restart) ln -sfn two "$IR/run"; echo 2 > "$IR/pid" ;;
      stop) printf 'deactivating\nactive\n' > "$IR/stopping" ;;
      shutdown) printf 'active\ndeactivating\n' > "$IR/stopping" ;;
    esac
    if [ -n "${FAKE_CAT:-}" ]; then cat; fi
    exit "${FAKE_RC:-0}" ;;
  "query lab:/1.0") printf '{\n\t"server_pid": %s,\n}\n' "$(cat "$IR/pid")" ;;
esac
SHIM
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\necho "$*" >> "$IR/asked"\nif [ -e "$IR/stopping" ]; then cat "$IR/stopping"; exit 3; fi\nprintf "active\\nactive\\n"\n' > "$IR/systemctl"
chmod +x "$IR/incus" "$IR/systemctl"
sed "s|^INCUS_RUN=.*|INCUS_RUN=$IR/run|; s|\$root/guest|$ROOT/guest|; s|^\. \"\$root/host/disk.sh\"|. \"$ROOT/host/disk.sh\"|" "$BOX" > "$IR/box"; chmod +x "$IR/box"
under() {   # under [VAR=val ...] -- <box args...>
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$IR/stopping" "$IR/asked"; ln -sfn one "$IR/run"; echo 1 > "$IR/pid"
  env IR="$IR" PATH="$IR:$PATH" "${e[@]+"${e[@]}"}" "$IR/box" "$@" 2>&1
}
for how in restart stop; do
  for c in "exec work -- job" "exec --user ann work -- job" "shell work" "shell --user ann work" "root work" "exec --remote lab work -- job"; do
    # shellcheck disable=SC2086  # words of a command line
    check "box $c: a $how of Incus is no success (#337)" 119 "may still be running in work" under FAKE_MEANWHILE=$how -- $c
  done
done
check "box exec: ...nor is a shutdown of the host, where Incus itself still runs (#337)" 119 "may still be running" \
  under FAKE_MEANWHILE=shutdown -- exec work -- job
check "box exec: ...nor the command's 1, which Incus's client gives after a crash (#337)" 119 "may still be running" \
  under FAKE_MEANWHILE=restart FAKE_RC=1 -- exec work -- job
check "box exec: a status that only the command can have is kept (#337)" 7 "" under FAKE_MEANWHILE=restart FAKE_RC=7 -- exec work -- job
quiet() { local o rc=0; o="$(under "$@")" || rc=$?; [ -z "$o" ] || echo "SAID: $o"; return "$rc"; }
check "box exec: 0 stays 0 while Incus stays (#337)" 0 "" quiet -- exec work -- job
check "box exec: ...and 1 stays 1 (#337)" 1 "" quiet FAKE_RC=1 -- exec work -- job
check "box exec --remote: ...there too (#337)" 0 "" quiet -- exec --remote lab work -- job
under FAKE_RC=7 -- exec work -- job
check "box exec: another status costs no question (#337)" 1 "" test -e "$IR/asked"
exec_bytes() { head -c 300000 /dev/urandom > "$IR/in"; under FAKE_CAT=1 -- exec work -- job < "$IR/in" > "$IR/out"; cmp "$IR/in" "$IR/out"; }
check "box exec: stdin and stdout stay the command's, byte for byte (#337)" 0 "" exec_bytes
check "help: names 119 (#337)" 0 "119 " "$BOX" help
# The same for what box itself runs in a box (#349). tar's stream can end between two
# files, and is a whole one then.
mkdir "$IR/src" "$IR/dst"; echo a > "$IR/src/f"; tar -C "$IR" -cf "$IR/whole.tar" src
for how in restart stop shutdown; do
  check "box cp: a $how of Incus under a copy out is no success (#349)" 1 "nothing was copied" \
    under FAKE_MEANWHILE=$how FAKE_KIND=d FAKE_CAT=1 -- cp work:src "$IR/dst/new" < "$IR/whole.tar"
  check "box cp: ...nothing is there (#349)" 1 "" test -e "$IR/dst/new"
  check "box cp: ...nor under a copy in (#349)" 1 "The copy may not be whole." under FAKE_MEANWHILE=$how FAKE_KIND=d -- cp "$IR/src" work:/srv
  check "box cp --tar-in: ...nor under the half of box --as (#349)" 1 "What arrived in work is not known" under FAKE_MEANWHILE=$how -- cp --tar-in work:/srv/x
  check "box checkup: a $how of Incus is no clean report (#349)" 119 "How the command ended is not known" under FAKE_MEANWHILE=$how -- checkup work
done
check "box cp: an Incus that stays changes nothing (#349)" 0 "copied $IR/src → work:/srv/src" under FAKE_KIND=d -- cp "$IR/src" work:/srv
check "box checkup: ...nor there (#349)" 0 "" quiet -- checkup work
rm -rf "$IR"

# ---------------------------------------------------------------------------
# A shim `id` on PATH: a canned uid and group output.
# ---------------------------------------------------------------------------
SHIMDIR="$(mktemp -d)"
# incus-user's socket, for those who may open it (#354). By default nobody may.
export BOX_USER_SOCKET=/nonexistent/socket; OPEN="$SHIMDIR/open"; : > "$OPEN"
cat > "$SHIMDIR/id" <<'SHIM'
#!/usr/bin/env bash
# Fake `id`: -u prints $FAKE_UID, -nG prints $FAKE_GROUPS.
case "${1:-}" in
  -u)  [ -z "${2:-}" ] || { printf '%s\n' "${FAKE_ID:-${FAKE_UID:-1000}}"; exit; }   # somebody else's
       printf '%s\n' "${FAKE_UID:-1000}" ;;
  -nG) printf '%s\n' "${FAKE_GROUPS:-}" ;;
  -nu) exec /usr/bin/id "$@" ;;
  *)   exit 0 ;;
esac
SHIM
chmod +x "$SHIMDIR/id"
# A PATH for a host without sudo (#312): everything in /usr/bin but that.
NOSUDO="$(mktemp -d)"; ln -s /usr/bin/* "$NOSUDO"; rm -f "$NOSUDO/sudo" "$NOSUDO/incus"
# What root changes the host with, as stubs: each hands itself to the 'root' beside it.
root_cmds() { local d="$1" c; shift
  for c; do printf '#!/bin/sh\nexec "%s/root" %s "$@"\n' "$d" "$c" > "$d/$c"; chmod +x "$d/$c"; done; }

# ---------------------------------------------------------------------------
# The seed. The
# box.env parse is proven against the REAL allowlist: load_seed is
# extracted from bin/box and DRIVEN — the same
# source-the-pure-function trick box_tier gets
# below — so an unknown key, a missing BOX_IMAGE/BOX_USER, or a line that is
# not KEY="value" fails HERE, not at mint time on a host.
# ---------------------------------------------------------------------------
TPLFN="$(mktemp)"
awk '/^load_seed\(\) \{/,/^\}/' "$ROOT/bin/box" > "$TPLFN"
check "load_seed: extracted from bin/box (guards the awk)" 0 "unknown key" cat "$TPLFN"
check "load_seed: the extracted function is valid bash"    0 "" bash -n "$TPLFN"

# tpl <root> [autostart require_vm] — run the real parser against
# <root>/seed/box.env (#288: box has one seed), print what it resolved. $0
# carries the extracted-function file into the subshell.
tpl() {
  root="$1" autostart="${2:-0}" require_vm="${3:-0}" bash -c '
    die() { echo "box: $*" >&2; exit 1; }
    . "$0"; load_seed
    printf "IMAGE=%s REQUIRE_VM=%s AUTOSTART=%s\n" \
      "$T_IMAGE" "$T_REQUIRE_VM" "$T_AUTOSTART"
  ' "$TPLFN"
}

# The allowlist itself is load-bearing: the seed must not be able to grow a
# network key, and the required keys must still be required. Fixture-driven,
# against a throwaway root — exactly the dies a green parse cannot prove.
EVILROOT="$(mktemp -d)"; mkdir -p "$EVILROOT/seed"
printf 'BOX_IMAGE="images:debian/13/cloud"\nBOX_NETWORK="lan"\n' \
  > "$EVILROOT/seed/box.env"
check "load_seed: an unknown key dies (the seed never grows a network)" 1 "unknown key" \
  tpl "$EVILROOT"
printf 'BOX_DESCRIPTION="x"\n' > "$EVILROOT/seed/box.env"
check "load_seed: a missing BOX_IMAGE dies" 1 "required" tpl "$EVILROOT"
printf 'BOX_IMAGE="images:debian/13/cloud"\nBOX_USER="dev"\n' > "$EVILROOT/seed/box.env"
check "load_seed: BOX_USER is refused by name — box creates no users (#291)" 1 "unknown key 'BOX_USER'" tpl "$EVILROOT"
rm -rf "$EVILROOT/seed"; check "load_seed: a missing seed says to install box again" 1 "install box again ('box help updates'" tpl "$EVILROOT"
mkdir -p "$EVILROOT/seed"
# The boot demands as FLAGS (#288): --autostart and --require-vm.
printf 'BOX_IMAGE="images:debian/13/cloud"\n' > "$EVILROOT/seed/box.env"
check "load_seed: --autostart and --require-vm surface as the boot demands (#288)" \
  0 "REQUIRE_VM=1 AUTOSTART=1" tpl "$EVILROOT" 1 1
check "load_seed: ...and only with the flags" \
  0 "REQUIRE_VM= AUTOSTART=" tpl "$EVILROOT"
# BOX_BOOTSTRAP_ROLE (#81) named the role box auto-ran after mint. #214 cut the
# hook it fed, so the key is no longer in the allowlist and a box.env carrying
# it now dies BY NAME at parse time.
printf 'BOX_IMAGE="images:debian/13/cloud"\nBOX_BOOTSTRAP_ROLE="claude"\n' \
  > "$EVILROOT/seed/box.env"
check "load_seed: BOX_BOOTSTRAP_ROLE is refused by name (#214)" \
  1 "unknown key 'BOX_BOOTSTRAP_ROLE'" tpl "$EVILROOT"
check "load_seed: ...and the refusal says the seed does not converge (#214)" \
  1 "none for convergence" tpl "$EVILROOT"
rm -rf "$EVILROOT"

# ---------------------------------------------------------------------------
# THE STRONG FORM (#214). box provisions and manages VMs, and it does not
# converge them, so bin/box and seed/ name the converger nowhere they ACT.
# A line is a comment when its first non-blank character is '#'; every other
# line is checked whole. By word: 'origin' and 'right' hold the three letters.
strongform() { grep -vE '^[[:space:]]*#' "$1"; }   # <file> — without its comments
# Called from THIS shell, never through 'bash -c': a helper that is not
# exported comes back 127 from a child, and 127 is a non-zero exit — which is
# what an absence assertion wants, so the guard would pass by not existing.
sf_names_converger() { strongform "$1" | grep -qwE 'rig'; }
sf_names_pin()       { strongform "$1" | grep -qE 'RIG_REPO|RIG_REF'; }
check "strong form: no acting line in bin/box names the converger (#214)" 1 "" \
  sf_names_converger "$ROOT/bin/box"
check "strong form: bin/box names no pin variable where it acts (#214)" 1 "" \
  sf_names_pin "$ROOT/bin/box"
for f in "$ROOT"/seed/box.env "$ROOT"/seed/user-data.yaml; do
  rel="seed/$(basename "$f")"
  check "strong form: $rel names the converger nowhere at all (#214)" 1 "" \
    grep -qwE 'rig|RIG_REPO|RIG_REF' "$f"
done
# The guard must FAIL where it is supposed to. Drive it against a fixture that
# names the converger on an acting line: a guard nobody has watched go red is
# a guard asserting nothing.
SFPROBE="$(mktemp)"
printf '# a comment naming rig is fine\necho "rig bootstrap claude-box"\n' > "$SFPROBE"
check "strong form: the guard reds on an acting line (the guard's own test)" 0 "" \
  sf_names_converger "$SFPROBE"
# A word boundary, not a substring: 'origin=mint' and 'the right side' both
# carry the three letters, and a substring guard would red the whole file for
# saying either.
printf 'echo "user.box.origin=mint  # the right side to fail on"\n' > "$SFPROBE"
check "strong form: ...and does not red 'origin' or 'right' (the boundary)" 1 "" \
  sf_names_converger "$SFPROBE"
rm -f "$SFPROBE"

# THE PRE-CUT TREE, not a fixture. The three tests above prove the helper can
# match a line someone invented for it; the issue's test plan asks for the
# exact guard driven against the ACTUAL tree this PR cut, and observed RED
# there. The difference is not pedantry: a guard tuned to its own fixture is
# the failure this repo keeps refusing, and only the real tree can show the
# guard would have caught the thing it was written for.
#
# The pre-cut commit is LOCATED, never named. A hard-coded SHA rots the moment
# the branch rebases, and a SKIP on "SHA not found" is a guard that silently
# stops guarding — so this walks back from HEAD and asks the guard itself which
# ancestor is the pre-cut one. Unreachable history is a FAILURE and not a skip;
# CI checks out at fetch-depth 0 for exactly this class of check.
sf_precut_ancestor() {
  local c out="$1"
  while read -r c; do
    git -C "$ROOT" show "$c:bin/box" > "$out" 2>/dev/null || continue
    if grep -q '^rig_ref()' "$out"; then printf '%s' "$c"; return 0; fi
  done < <(git -C "$ROOT" rev-list --max-count=500 HEAD 2>/dev/null)
  return 1
}
SFPRE="$(mktemp)"
SFPRECOMMIT="$(sf_precut_ancestor "$SFPRE" || true)"
if [ -n "$SFPRECOMMIT" ]; then
  check "strong form: the guard reds on the real pre-cut tree (${SFPRECOMMIT:0:7}) (#214)" 0 "" \
    sf_names_converger "$SFPRE"
  check "strong form: ...and the pin guard reds on that same tree" 0 "" \
    sf_names_pin "$SFPRE"
  # The other half of a negative control: the same two helpers, same shell,
  # green at HEAD. Red-there-and-green-here is the pair that means something;
  # either alone is satisfied by a guard that is simply broken.
  check "strong form: ...and both are green at HEAD (the control's other half)" 1 "" \
    sf_names_converger "$ROOT/bin/box"
else
  check "strong form: a pre-cut ancestor is reachable to drive the guard against" 0 \
    "" false
fi
rm -f "$SFPRE"

# ---------------------------------------------------------------------------
# THE CORPUS, not one fragment (#214 §5, amended by triage 2026-08-22).
#
# changelog.d/ is assembled WHOLE into a release's section, so the unit that
# reaches the tag is the DIRECTORY and not the file this PR adds. A fragment
# already sitting here announcing what this cut removes ships alongside the
# fragment announcing the removal, however carefully the new one is worded —
# and a record that reports a fact the tree no longer has is the #153 defect
# class, in the one directory whose entire output is the release notes.
#
# So the rule is the corpus: no surviving fragment announces --role, a pin, a
# converger, or a seed set that does not exist. Every tracked file is swept;
# exceptions consumed by a release disappear with the files that carried them.
# A future fragment that needs an exception must earn and exercise it then.
#
# The pattern is the acceptance criterion's, verbatim and case-insensitive, so
# what the suite enforces and what the panel greps cannot drift apart.
CL_PATTERN='\brig\b|RIG_RE(PO|F)|--role|agent (box|boxes|seed|seeds|template|templates)|blank template'
cl_announces_removed() {          # <file>
  grep -qEi "$CL_PATTERN" "$1"
}
# Every tracked file in the directory, not a *.md glob: the criterion greps
# changelog.d/ whole, and README.md and shape assemble into nothing but are
# read by the same people.
#
# The walk is 'git ls-files', so it asserts over TRACKED files and a checkout
# without git would hand it an empty list — and an absence sweep over an empty
# list passes by having nothing to look at, which is the exact failure mode the
# sweep is written to avoid. So the walk proves it reached something before it
# sweeps. The directory furniture survives every release cut by design, so it
# is the era-free proof that the walk reached the corpus.
CL_TRACKED="$(git -C "$ROOT" ls-files changelog.d 2>/dev/null)"
cl_walk_reaches() { printf '%s\n' "$CL_TRACKED" | grep -qxF "$1"; }
check "corpus: the walk reaches README.md — an empty walk sweeps nothing (#214, #271)" 0 "" \
  cl_walk_reaches changelog.d/README.md
check "corpus: ...and shape, the directory's second permanent anchor (#271)" 0 "" \
  cl_walk_reaches changelog.d/shape
#
# ---- the two trees this block runs on (#222 D6) ---------------------------
#
# A release cut CONSUMES every fragment, so no control may key liveness or
# content to a fragment from one release. The permanent furniture proves the
# walk on either arm; a cut tree proves its assembled section structurally.
#
# The branch is derived from the TREE and from nothing else: the fragments'
# absence, and the assembled section's presence. Not an environment variable,
# not a --release argument, not a VERSION read. A control the builder of a
# release can switch off is not a control, and the whole reason this block is
# in the cut's own diff is that the cut must not be able to buy its way past
# it.
#
# 'shape' and README.md are the directory's furniture and survive the
# consumption by design (they are what changelog-armed refuses a tree
# without), so they are not fragments and do not keep the ordinary path alive.
CL_FRAGMENTS="$(printf '%s\n' "$CL_TRACKED" \
  | grep -vxF -e changelog.d/README.md -e changelog.d/shape -e '')"
# The section is located structurally — the top '## ' heading and everything
# under it — so nothing here reads a version out of VERSION or matches one by
# name.
cl_release_heading() { grep -m1 '^## ' "$ROOT/CHANGELOG.md"; }
cl_release_section() { awk '/^## /{n++; if (n>1) exit; next} n==1' "$ROOT/CHANGELOG.md"; }
cl_release_section_is_stamped() {
  cl_release_heading \
    | grep -qE '^## [0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)? — [0-9]{4}-[0-9]{2}-[0-9]{2}$'
}
cl_release_section_has_entries() { cl_release_section | grep -q '^- '; }
if [ -z "$CL_FRAGMENTS" ]; then
  # ---- the release tree: exercised by the cut PR itself -------------------
  # This is the liveness guarantee moved, not dropped. On the ordinary tree
  # the 'git ls-files' walk proves the sweep reached something before it swept
  # an empty directory; here the directory IS empty by design, so the proof
  # moves to the artefact the fragments became. A missing, unstamped or empty
  # section reds — which is the whole point, because an absence sweep that
  # reaches nothing must red rather than pass.
  check "corpus/release: CHANGELOG.md's top section is a stamped release heading (#214, #222)" 0 "" \
    cl_release_section_is_stamped
  check "corpus/release: ...and it is not empty — a section that assembled nothing reds" 0 "" \
    cl_release_section_has_entries
fi
while read -r rel; do
  [ -n "$rel" ] || continue
  check "corpus: $rel announces nothing this release removes (#214)" 1 "" \
    cl_announces_removed "$ROOT/$rel"
done <<< "$CL_TRACKED"
# The guard's own test, on the two shapes it exists to tell apart: a stale
# SUBJECT — true in substance, naming a seed set #209 collapsed — and the same
# claim repaired onto the tree that exists. The repair is the ruling's, D1
# restated: the hygiene four fragments called an agent-box property is now
# every ordinary box's, which is why 'Agent boxes' → 'Every ordinary box' and
# not 'Agent boxes' → 'Tenant boxes'.
CLPROBE="$(mktemp)"
printf -- '- Agent boxes cap /tmp at a fixed 1GiB (#178).\n' > "$CLPROBE"
check "corpus: the guard reds on a stale subject (the guard's own test)" 0 "" \
  cl_announces_removed "$CLPROBE"
printf -- '- Every ordinary box caps /tmp at a fixed 1GiB (#178).\n' > "$CLPROBE"
check "corpus: ...and passes the repaired line" 1 "" \
  cl_announces_removed "$CLPROBE"
# A word boundary here too, and it matters more than in bin/box: 'rigid' and
# 'origin' are both ordinary changelog English.
printf -- '- A rigid schema, checked at origin, for the right reasons.\n' > "$CLPROBE"
check "corpus: ...and does not red 'rigid', 'origin' or 'right' (the boundary)" 1 "" \
  cl_announces_removed "$CLPROBE"
rm -f "$CLPROBE"
# The real pre-amendment fragment, not a fixture — the same negative control
# the strong form gets, and for the same reason: a guard tuned to a line
# someone invented for it has not shown it would have caught the line that was
# actually there. 177.md is the one with content to remove rather than a
# subject to repair, so it is the one worth driving. The ancestor is the strong
# form's located pre-cut commit; an unreachable one FAILS above and is not
# re-diagnosed here.
if [ -n "$SFPRECOMMIT" ]; then
  CLPRE="$(mktemp)"
  git -C "$ROOT" show "$SFPRECOMMIT:changelog.d/177.md" > "$CLPRE" 2>/dev/null || true
  check "corpus: the guard reds on the real pre-amendment 177.md (${SFPRECOMMIT:0:7}) (#214)" 0 "" \
    cl_announces_removed "$CLPRE"
  # This half reads git history and is indifferent to the cut, so it is
  # unchanged. The green direction is the unconditional repaired-line fixture
  # above; keying it to the consumed 177.md path made the next fragment red.
  rm -f "$CLPRE"
fi

# ---------------------------------------------------------------------------
# THE CLAIM, not the word (#214). The strong form above matches 'rig' — so it
# is blind BY CONSTRUCTION to the sentence that survived it:
#
#   box — trust-less, network-isolated Incus VMs with Claude Code, creds-free.
#
# That line names no converger and no pin, and it stood in bin/box's header and
# in the FIRST line of 'box --help' through a sweep that went green. It makes
# the one claim #214 falsifies — that a mint lands an agent on the box — and it
# is the copy an operator reaches without opening a file. So the claim gets its
# own guard, in the surface the claim is made in: everything 'box --help' and
# 'box help <verb>' print, for every verb the help itself lists.
#
# Driven, not read. The help is rendered from the CMDS table at runtime, so a
# text guard over bin/box would be asserting the source of the output instead
# of the output; this runs the real thing and greps what an operator sees.
#
# The rule is word-bounded 'claude|codex|grok', case-insensitively: in this
# surface a bare product name is only ever the claim.
#
# One live place this guard does NOT reach, deliberately: 'box export's warning that the
# tarball holds 'agent logins (Claude, Codex, Grok)' — which describes what an
# operator's own converge may have left on the disk, and stays true precisely
# because box no longer decides what is there.
help_verbs() {  # the verbs the help lists, out of the help itself
  bash "$1" --help | awk '/^COMMANDS$/{c=1;next} c && /^[A-Z]/{c=0} c && /^  [a-z]/{print $1}'
}
help_surface() {  # <box> — every line box prints when asked what it is
  local v
  bash "$1" --help || return 1
  for v in $(help_verbs "$1"); do bash "$1" help "$v" || return 1; done
}
help_sells_an_agent()   { help_surface "$1" 2>&1 | grep -qwiE 'claude|codex|grok'; }
header_sells_an_agent() { sed -n '2p' "$1"       | grep -qwiE 'claude|codex|grok'; }
check "help surface: box's own help sells no agent it does not install (#214)" 1 "" \
  help_sells_an_agent "$BOX"
# An absence assertion over an EMPTY surface passes by having nothing to look
# at, so prove the surface is the whole of it: 'usage: box exec' is printed by
# a per-verb help and by nothing else, so it is red if the verb walk breaks.
check "help surface: ...over every verb's help and not just the banner" 0 \
  "usage: box exec" help_surface "$BOX"
# The header repeats the same sentence one line above the shebang, where no
# invocation reaches it. Same claim, same guard, read as text.
check "help surface: ...and neither does bin/box's header line (#214)" 1 "" \
  header_sells_an_agent "$BOX"
# The negative control, and it is the real pre-cut tree rather than a fixture —
# located by the strong form's own walk, so this cannot rot into a hard-coded
# SHA. An old bin/box renders its help from its own CMDS table and needs
# nothing of the tree around it, so it can be run from a temp path: what comes
# out is exactly what that release printed. Red there, green at HEAD.
if [ -n "$SFPRECOMMIT" ]; then
  SFPREBOX="$(mktemp)"; git -C "$ROOT" show "$SFPRECOMMIT:bin/box" > "$SFPREBOX"
  check "help surface: the guard reds on the real pre-cut help (${SFPRECOMMIT:0:7}) (#214)" 0 "" \
    help_sells_an_agent "$SFPREBOX"
  check "help surface: ...and on that tree's header line too" 0 "" \
    header_sells_an_agent "$SFPREBOX"
  rm -f "$SFPREBOX"
fi
# ---------------------------------------------------------------------------
# THE PAGES AN OPERATOR IS SENT TO (#214). Three rounds of this PR have ended
# the same way: the mechanism cut complete, and one more prose surface still
# selling the box the cut stops minting. Round 1 was CONTRIBUTING.md, round 2
# bin/box's header and the first line of 'box --help', round 3
# docs/box-recipe.md — a file this diff does not otherwise touch, linked by
# name from README.md's lede, in the paragraph right after the new cold-start
# promise. Each was invisible to the guards above BY CONSTRUCTION: the strong
# form reads bin/box and templates/, and the help guard drives the help. A
# fourth round of the same finding is a guard nobody wrote, so here it is.
#
# The set is the CLAIM, not the pages the last three rounds happened to land
# on — bounding it to those four would be this issue's own defect written into
# the fixture built to end it. It is every operator-facing page this repo
# ships: the README, the contributor's page, the file every agent entering the
# repo reads first, both design pages, and the drill's two. The last of those
# are not padding — drill/README.md and drills/README.md are pages round 1
# swept BY HAND for retired agent and role claims, so leaving them out holds
# two already-failed surfaces with nothing but somebody's memory.
#
# Three exclusions, and they stay a comment only because the list is explicit;
# if this ever becomes a glob they have to be enforced in code. docs/plans/ is
# out — dated design records, true of the day they were written, the same
# "history is correct as history" rule that excepts 159.md's one clause in the
# corpus sweep above. .ceremony/ is out as vendored from another repo.
# CHANGELOG.md and drills/0.9.*.md are out as released history, which this cut
# does not reach back into.
#
# Two rules, because the defect had two shapes.
DOC_PAGES="README.md CONTRIBUTING.md AGENTS.md docs/box-recipe.md docs/box-design.md"
DOC_PAGES="$DOC_PAGES drill/README.md drills/README.md"
#
# RULE 0 — EVERY PAGE IN THE CORPUS EXISTS.
#
# Both rules below are ABSENCE assertions: they pass when nothing matches. A
# path that is missing or misspelled matches nothing, so grep exits 1 and awk
# exits 1 and both rules go green on a file that was never read. That makes the
# corpus silently shrinkable — rename a page and its guard evaporates with it,
# reporting ok. This is the same defect the two guards in the commit above had,
# so the corpus asserts itself first and the absence rules mean something.
for rel in $DOC_PAGES; do
  check "docs: $rel is in the corpus and exists to be read (#214)" 0 "" \
    test -f "$ROOT/$rel"
done
#
# RULE 1 — NO PAGE CLAIMS A BOX SHIPS OR HAS AN AGENT AS A PROPERTY OF THE MINT.
#
# The criterion names two verbs and the first draft of this guard built one.
# 'Ships' is what a mint DELIVERS; 'has' is what a mint LEAVES BEHIND, and the
# second is the same claim in the tense an operator actually reads it in — 'a
# freshly minted box has a coding agent', 'every box comes with one', 'the
# template includes one'. All four of those stayed green against the ships-only
# pattern, so the fourth arm below is the criterion's other half.
#
# The retired seed names are in the pattern: after #209 collapsed those four
# directories, 'claude-box' in these pages is a box template that does not
# exist. With exactly one exception — where 'rig bootstrap' LEADS it,
# '<name>-box' is a RIG ROLE and the text is the four-step path this release
# documents. That is the boundary doing the work: the same token, told apart by
# whose noun it is. The prefix is INSIDE the pattern, so the exemption reads the
# match rather than the line it sits on; filtering whole lines first (which this
# did) drops any honest-looking line entirely, and a false claim sharing a line
# with the documented converge went with it.
#
# The file is folded to one line before matching, because prose wraps and the
# sentence that failed round 3 wrapped between 'agent already' and 'installed'.
#
# Two boundaries the arms are shaped around, both of them lines triage ruled
# STANDING and neither of them exempted by name:
#
#   - 'gets' is not a verb here, on purpose. What a box SHIPS or HAS is a claim
#     about the mint; what a CONVERGED box GETS is a claim about that box's
#     state, which is still true and is how box-design.md:143 states it, four
#     lines above 'box does not write that file and never did'.
#   - the ownership arm binds its object TO the verb — determiner, one optional
#     adjective, then the noun — rather than merely near it. 'A box the operator
#     HAS CONVERGED WITH a coding agent' (box-recipe.md:33) puts a participle
#     where the determiner must be, so it does not match, and neither does any
#     other sentence whose agent arrives by a verb of its own.
#
# 'agents?([^-A-Za-z]|$)' and not '\bagent\b': a hyphen is a word boundary, so
# '\bagent\b' matches inside 'agent-context' and would have reded both of the
# sentences above for naming the FILE a converged box gets.
DOC_PATTERN='(rig[ \t]+bootstrap[ \t]+)?\b(claude|codex|grok|kimi)-box\b|whichever template you minted'
DOC_PATTERN="$DOC_PATTERN"'|\bagent\b[^.]{0,40}already installed|already installed[^.]{0,40}\bagent\b'
DOC_PATTERN="$DOC_PATTERN"'|\b(box|boxes|mint|mints|minted|seed|seeds|template|templates)\b[^.]{0,40}\b(ships?|each ship)\b[^.]{0,40}\bagents?\b'
DOC_PATTERN="$DOC_PATTERN"'|\b(box|boxes|mint|mints|minted|seed|seeds|template|templates)\b[^.]{0,60}'
DOC_PATTERN="$DOC_PATTERN"'\b(has|have|comes? with|includes?|carries|carry|brings?|arrives? with|ships? with|minted[ \t]+with|leaves?[^.]{0,20} with)'
DOC_PATTERN="$DOC_PATTERN"'[ \t]+(an?|one|the|its|your|another)?[ \t]*([A-Za-z]+[ \t]+)?agents?([^-A-Za-z]|$)'
#
# The one exemption left, and it reads the MATCH and never the line: the
# documented converge, anchored so it has to LEAD the match.
DOC_EXEMPT='^rig[ \t]+bootstrap'
#
# DENIAL IS NOT AN EXEMPTION ANY MORE — it is blanked from the text BEFORE the
# claim arms ever read it, and that is the round-6 fix. Denial is what most of
# this corpus says about agents, so a pattern this broad has to hear it; the
# question is only when. Read afterwards it cuts both ways at once and has to be
# stopped from cutting the wrong one, and two rounds running it was caught
# cutting the wrong one anyway:
#
#   round 5, the TRAILING denial. ERE matching is leftmost-LONGEST, so the ships
#   arm ran its window on to the LAST 'agent' it could reach and swallowed the
#   denial in between:
#     The box ships an agent and no agent token.
#     match [box ships an agent and no agent] -> exempt -> green
#   Answered by truncating the match at its FIRST 'agent'...
#
#   round 6, the LEADING denial, which that truncation left standing and in one
#   sense created: with the first noun deciding, a denial that PRECEDES the
#   claim takes the claim away with the discarded tail:
#     A box with no agent token still ships a coding agent.
#     match truncated to [box with no agent] -> exempt -> green
#
# Both are the same bug: a denial of one noun deciding another noun's claim. No
# ordering of a post-hoc exemption fixes that, because the exemption is reading
# a window that contains two nouns and can only vote once. Blanked first, the
# denied noun is not there to be matched, every 'agents?' the arms can still see
# is one nothing denies, and the arms decide on their own merits:
#
#   A box with [denied] token still ships a coding agent.   -> reds, correctly
#   A box ships an agent and [denied] token.                -> reds, correctly
#   A box ships a thin seed and no credentials, [denied].   -> greens, correctly
#
# README.md's creds-free line greens because it makes no surviving claim, not
# because a window was too narrow (round 4) and not because a truncation landed
# on the right noun (round 5). The exemption stopped cutting one way only by
# ceasing to be a cut.
DOC_DENIAL='\b(no|not|never|neither|nor|without)[ \t]+([a-z]+[ \t]+){0,2}agents?\b'
doc_sells_a_minted_agent() {  # <file>
  tr '\n' ' ' < "$1" | sed -E "s/$DOC_DENIAL/[denied]/gI" \
    | grep -oEi "$DOC_PATTERN" \
    | grep -qvEi "$DOC_EXEMPT"
}
for rel in $DOC_PAGES; do
  check "docs: $rel claims no agent a mint does not land (#214)" 1 "" \
    doc_sells_a_minted_agent "$ROOT/$rel"
done
#
# RULE 2 — NO RUNNABLE FLOW MINTS A BOX AND THEN RUNS AN AGENT ON IT.
#
# The sharper half, and it survived rule 1 in the very file that failed round
# 3: a fenced block reading 'box new' / 'box shell' / 'git clone' / 'claude'
# makes no claim in prose at all, and ends by invoking a binary that is not on
# the box — the same shape as the Quick start's 'gh auth login', which three
# reviewers took as blocking in round 1. A block that mints and invokes an
# agent must converge in between. The discriminator is the FIRST WORD of the
# line, which is what makes it cheap and exact: 'claude' alone is an
# invocation, 'rig bootstrap claude-box' is the converge that earns it.
#
# The converge arm names the CONVERGER'S installer and not any installer. A
# bare 'install\.sh' counted box's own — the line at README.md:44 that puts box
# on the HOST — so a block that curled box's installer, minted, and then ran
# 'claude' passed on a convergence that never happened. Nothing in the corpus
# sits in that hole today; the four-step path's installer is rig's and still
# counts.
doc_flow_skips_the_converge() {  # <file>
  awk '
    /^```/ {
      if (inb) {
        if (mint && agent && !conv)
          { bad = 1; print FILENAME ": a block mints a box, then invokes an agent, and never converges it" }
        inb = 0; mint = 0; agent = 0; conv = 0
      } else inb = 1
      next
    }
    inb {
      if ($0  ~ /box[ \t]+new/)                       mint  = 1
      if ($1  ~ /^(claude|codex|grok|kimi)$/)         agent = 1
      if ($0  ~ /rig[ \t]+bootstrap|rig\/[^ ]*install\.sh/) conv = 1
    }
    END { exit(bad ? 0 : 1) }
  ' "$1"
}
for rel in $DOC_PAGES; do
  check "docs: $rel runs no agent on a box it just minted blank (#214)" 1 "" \
    doc_flow_skips_the_converge "$ROOT/$rel"
done
#
# RULE 3 — NO PAGE CALLS A BOX'S AGENT "THE BOX'S".
#
# §4's amendment binds three shapes and the two rules above implement two. The
# third — 'may call a box's agent "the box's"' — was caught by hand at da6eb05,
# by a triage grep, on a clause that stood twice in README.md and once here.
# The possessive is the whole defect: an agent an operator installed is the
# OPERATOR'S, running in a box that box does not own, and calling it the box's
# is how the retired promise survives a sweep of every sentence that names a
# mint. A hand-grep somebody remembers is what this guard exists to replace, so
# it gets a rule at the same cost as the other two. Widening, and §4 permits it.
DOC_OWNS="\\bbox['’]?s\\b[^.]{0,20}\\b(coding[ \\t]+)?agents?([^-A-Za-z]|\$)"
doc_calls_the_agent_the_box_s() {  # <file>
  tr '\n' ' ' < "$1" | grep -qEi "$DOC_OWNS"
}
for rel in $DOC_PAGES; do
  check "docs: $rel calls no agent the box's (#214)" 1 "" \
    doc_calls_the_agent_the_box_s "$ROOT/$rel"
done
#
# RULE 4 — A RUNNABLE CONVERGE PINS THE TREE, NOT JUST THE INSTALLER.
#
# §4 spells the canonical replacement as 'curl … rig/<ref>/install.sh |
# RIG_REPO=heavy-duty/rig RIG_REF=<ref> bash' and binds the README to teach it
# verbatim. The recipe abbreviated it to '| bash' and the page three lines
# below still called <ref> "a rig release you pin there" — which is the defect:
# the <ref> in the URL pins WHICH COPY of install.sh executes, and that
# installer reads REF="${RIG_REF:-}" and resolves an unset value through the
# latest-release channel. So the abbreviated line downloads an old release's
# installer and then installs whatever is newest, and the page's own pin claim
# is false. An operator who pinned deliberately gets an unpinned box, silently.
#
# Rules 1-3 could not see it: it makes no claim about a mint, invokes no agent,
# and owns no agent. It is a claim about the CONVERGE, which is the other half
# of what this cut moved to the operator — so if box no longer converges, the
# one thing box's docs still owe is a converge line that does what it says.
#
# Scoped to rig's installer BY REPO and not by exemption: box's own installer
# (README.md:44 and :55-57) pins with BOX_REF and is a different contract, and
# 'rig/' simply is not in its URL. bin/box joins the corpus here because
# refuse_role prints this same command and is the surface an operator hits
# without reading a page at all; changelog.d/214.md teaches it too but is
# consumed at release, so guarding a file that legitimately disappears would
# make this rule the silent-skip the corpus rule 0 exists to prevent.
#
# Read on the MATCH and not the line — N1's lesson from the round above, and
# here it also does the wrapping: the canonical form wraps with a trailing '\'
# in a page and with '\\" >&2' inside bin/box's echo, and folding the file to
# one line makes both of those the same window instead of two special cases.
#
# ...and the match is ANCHORED ON THE PIPE, which is the same lesson one rule
# further on and the thing 'read the match' does not buy by itself. The claim
# this rule makes is that the pin rides the pipe the curl FEEDS; a window of
# 'somewhere in the next 120 characters' of a file folded to one line is a
# different and weaker claim, because the window crosses fences, sentences and
# paragraphs freely:
#
#   curl … rig/<ref>/install.sh | bash
#   Set RIG_REPO=heavy-duty/rig RIG_REF=0.3.0 in your environment first.
#   -> green: an unpinned converge laundered by a sentence ABOUT the pin
#
# So the pin must follow the pipe with nothing but whitespace between, and the
# window before the pipe cannot cross one ('[^|]'). The pipe group is OPTIONAL
# rather than required, and that is deliberate: made mandatory, a converge that
# never pipes at all -- 'curl … rig/<ref>/install.sh > /tmp/i.sh' -- emits no
# match, the inverted grep reads empty input, and the rule reports green on a
# line carrying no pin whatsoever. Optional, that line matches without a pipe,
# finds no pin, and reds. A guard must not go quiet on the shape it never
# anticipated; both halves of this rule are the same rule 0 lesson.
PIN_PAGES="$DOC_PAGES bin/box"
doc_curls_rig_without_the_pin() {  # <file>
  tr '\n' ' ' < "$1" \
    | grep -oE 'rig/[^ ]*install\.sh[^|]{0,80}(\|[ \t]*[^|]{0,60})?' \
    | grep -qvE '\|[ \t]*RIG_REPO=[^ ]+[ \t]+RIG_REF='
}
for rel in $PIN_PAGES; do
  check "docs: $rel is in the pin corpus and exists to be read (#214)" 0 "" \
    test -f "$ROOT/$rel"
  check "docs: $rel pins the rig tree and not just the installer (#214)" 1 "" \
    doc_curls_rig_without_the_pin "$ROOT/$rel"
done
# The negative control, and it is the real pre-cut docs/box-recipe.md rather
# than a fixture — the same standard rounds 1 and 2 set for the strong form and
# the corpus sweep. That file is untouched by this branch until this round, so
# the located pre-cut ancestor carries exactly the page that shipped: red on
# both rules there, green on both here.
if [ -n "$SFPRECOMMIT" ]; then
  DOCPRE="$(mktemp)"
  git -C "$ROOT" show "$SFPRECOMMIT:docs/box-recipe.md" > "$DOCPRE" 2>/dev/null || true
  check "docs: rule 1 reds on the real pre-cut box-recipe.md (${SFPRECOMMIT:0:7}) (#214)" 0 "" \
    doc_sells_a_minted_agent "$DOCPRE"
  check "docs: rule 2 reds on that same page's four-line flow (the sharper half)" 0 \
    "never converges it" doc_flow_skips_the_converge "$DOCPRE"
  # Rule 3's control is the real pre-cut README.md, which carried the clause
  # twice — :26 and :799 — and is the page triage's hand-grep caught it on.
  git -C "$ROOT" show "$SFPRECOMMIT:README.md" > "$DOCPRE" 2>/dev/null || true
  check "docs: rule 3 reds on the real pre-cut README.md's \"the box's coding agent\"" 0 "" \
    doc_calls_the_agent_the_box_s "$DOCPRE"
  rm -f "$DOCPRE"
fi
# ...and the boundary, which is where a pattern this broad earns its keep. Every
# one of these is honest: a rig role in the documented converge, two agent-context
# paths, the 'gets'
# sentence rule 1 must not touch, the 'has converged with' sentence the
# ownership arm must not touch, and the creds-free line, which is a DENIAL that
# names both a mint verb and the noun.
DOCPROBE="$(mktemp)"
{ printf 'rig bootstrap claude-box --user dev\n'
  printf 'the file at ~/.claude/CLAUDE.md, or ~/.codex/AGENTS.md\n'
  printf 'A box with a coding agent on it gets a global agent-context file.\n'
  printf 'A box the operator has converged with a coding agent gets a context file.\n'
  printf 'A box ships with a thin seed and no credentials — no agent token, nothing.\n'; } > "$DOCPROBE"
check "docs: ...and the rig role and the agent-context paths pass (the boundary)" 1 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# The guard's own test on the claim it exists for, in every shape it has been
# made in, so a green sweep above is a sweep that would have gone red. The four
# 'has' shapes are the mutations round 4 drove against the ships-only pattern
# and watched stay green; each is its own probe, so a narrowing of the arm shows
# up as a named failure rather than one check that used to pass for two reasons.
printf 'The claude-box template ships a CLI agent, so a fresh box has one.\n' > "$DOCPROBE"
check "docs: rule 1 reds on the claim itself (the guard's own test)" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'box mints VMs with a coding agent already\ninstalled — nothing to do.\n' > "$DOCPROBE"
check "docs: ...including across the line wrap the round-3 sentence had" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'A freshly minted box has a coding agent.\n' > "$DOCPROBE"
check "docs: rule 1 reds on 'has' — the criterion's other verb (#214)" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'Every box comes with a coding agent.\n' > "$DOCPROBE"
check "docs: ...and on 'comes with'" 0 "" doc_sells_a_minted_agent "$DOCPROBE"
printf 'A mint leaves the box with a coding agent.\n' > "$DOCPROBE"
check "docs: ...and on 'leaves the box with'" 0 "" doc_sells_a_minted_agent "$DOCPROBE"
printf 'The template includes a coding agent.\n' > "$DOCPROBE"
check "docs: ...and on 'includes'" 0 "" doc_sells_a_minted_agent "$DOCPROBE"
# Denial launders nothing, in either position, and these are the probes that
# say so. A negation that is the AGENT'S makes the sentence honest; a negation
# of something else standing beside a live claim does not, wherever it stands.
# Every one of these was green on some earlier head of this branch, which is
# why each is written out rather than folded into one case.
printf 'A box ships a coding agent, and no credentials.\n' > "$DOCPROBE"
check "docs: ...and a denial beside the claim does not launder it" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# TRAILING, the round-5 shape: a denial of the SAME noun after the claim and
# inside the arm's reach, so leftmost-longest ran the match on to it and the
# exemption dropped the claim with it.
printf 'The box ships an agent and no agent token.\n' > "$DOCPROBE"
check "docs: ...and a trailing denial of the same noun does not launder it either" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'A minted box ships a coding agent; there is no agent token.\n' > "$DOCPROBE"
check "docs: ...including across a semicolon, which is not a sentence end here" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# LEADING, the round-6 shape, and the one the truncation that answered the two
# above could not reach: with the FIRST noun deciding, a denial placed before
# the claim took the claim away with the discarded tail. Blanking the denial
# first is what reds these; a post-hoc exemption cannot, whichever noun it is
# pointed at, because the window holds two nouns and votes once.
printf 'A box with no agent token still ships a coding agent.\n' > "$DOCPROBE"
check "docs: ...and a LEADING denial does not launder the claim after it (#214)" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'With no agent token and no PAT, a minted box has a coding agent.\n' > "$DOCPROBE"
check "docs: ...including two leading denials in front of the 'has' arm" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# ...and the boundary that keeps the blanking honest in the other direction: a
# sentence whose ONLY agent noun is the denied one still greens, because after
# the blanking there is no claim left for the arms to find. This is
# README.md's creds-free line reduced to its shape, and it passes on its merits
# rather than on a window width or a truncation landing well.
printf 'A box ships with a thin seed and no credentials — no agent token, nothing.\n' > "$DOCPROBE"
check "docs: ...and a sentence whose only agent noun is denied still passes" 1 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# The subject alternation knows the noun this PR's own prose adopted. 'Seed' is
# what README.md:265 calls what a mint lands, so a guard blind to the word is
# blind to the page's own vocabulary -- and these three matched NOTHING, which
# is a different failure from matching and being exempted.
printf 'The tenant seed includes a coding agent.\n' > "$DOCPROBE"
check "docs: rule 1 reds on 'seed', the noun the page itself uses (#214)" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
printf 'The seed carries a coding agent.\n' > "$DOCPROBE"
check "docs: ...and on 'the seed carries'" 0 "" doc_sells_a_minted_agent "$DOCPROBE"
printf 'A fresh box is minted with a coding agent.\n' > "$DOCPROBE"
check "docs: ...and on the passive 'is minted with'" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# ...and the boundary the widening had to keep: README.md:265's own sentence,
# whose subject IS 'seed' and whose verb IS 'carries', and which is honest
# because its object is a tenant user. Binding the object to the verb is what
# keeps it green; if the arm ever drifts back to "noun near verb", this reds.
printf 'The seed carries a tenant user, a fixed 1GiB /tmp, swap and chrony.\n' > "$DOCPROBE"
check "docs: ...and passes the real 'seed carries' sentence, whose object is not an agent" 1 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# Rule 1's converge boundary is now anchored to the match, so a false claim
# sharing a line with the documented converge no longer leaves with it — the
# hole the old whole-line 'grep -v' had.
printf 'rig bootstrap claude-box --user dev, because the claude-box template ships an agent.\n' \
  > "$DOCPROBE"
check "docs: ...and a claim sharing a line with 'rig bootstrap' still reds (the match, not the line)" 0 "" \
  doc_sells_a_minted_agent "$DOCPROBE"
# Rule 3, both ways: the retired possessive, and the two shapes that must pass —
# the agent an operator converged, named as theirs, and the box's own files.
printf "a runbook that the box's coding agent reads and acts on\n" > "$DOCPROBE"
check "docs: rule 3 reds on \"the box's coding agent\"" 0 "" \
  doc_calls_the_agent_the_box_s "$DOCPROBE"
printf "the coding agent you converged onto the box reads the box's .box/ runbook\n" > "$DOCPROBE"
check "docs: ...and passes the converged agent named as the operator's" 1 "" \
  doc_calls_the_agent_the_box_s "$DOCPROBE"
printf '%s\n' '```' 'box new' 'box shell' 'claude   # brings the project up' '```' > "$DOCPROBE"
check "docs: rule 2 reds on a mint-then-agent block" 0 "never converges it" \
  doc_flow_skips_the_converge "$DOCPROBE"
printf '%s\n' '```' 'box new' 'box root work' 'rig bootstrap claude-box' 'box shell' 'claude' '```' \
  > "$DOCPROBE"
check "docs: ...and passes the same block with the converge in it" 1 "" \
  doc_flow_skips_the_converge "$DOCPROBE"
printf '%s\n' '```' 'box new' 'box shell' 'git clone <repo>' '```' > "$DOCPROBE"
check "docs: ...and does not red a block that mints without invoking an agent" 1 "" \
  doc_flow_skips_the_converge "$DOCPROBE"
# ...and the converge is the CONVERGER'S installer. Box's own puts box on the
# host and converges nothing, so a block carrying it is not excused; rig's is
# the four-step path's third line and still is.
printf '%s\n' '```' 'curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | bash' \
  'box new' 'box shell' 'claude' '```' > "$DOCPROBE"
check "docs: rule 2 reds on a block whose only installer is box's own" 0 "never converges it" \
  doc_flow_skips_the_converge "$DOCPROBE"
printf '%s\n' '```' 'curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/main/install.sh | bash' \
  'box new' 'box shell' 'claude' '```' > "$DOCPROBE"
check "docs: ...and passes the same block with rig's installer in it" 1 "" \
  doc_flow_skips_the_converge "$DOCPROBE"
# Rule 4, both ways, starting with the literal the whole control is anchored on:
# docs/box-recipe.md:45 exactly as it stood at 8dcf19c, the line round 5 blocked
# on. It is written once, here, and every assertion below refers to THIS string
# rather than retyping it, so the fixture and the control cannot drift apart.
DOC_PRE_FIX_CONVERGE='curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/<ref>/install.sh | bash'
printf '%s\n' "$DOC_PRE_FIX_CONVERGE" > "$DOCPROBE"
check "docs: rule 4 reds on a converge that pins the installer but not the tree (#214)" 0 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
# Double-quoted with '\\' rather than single-quoted with a trailing '\': the
# byte wanted is one literal backslash at end of line, and writing it inside
# single quotes reads to shellcheck as a botched quote escape (SC1003).
printf '%s\n' "curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/<ref>/install.sh \\" \
  '  | RIG_REPO=heavy-duty/rig RIG_REF=<ref> bash' > "$DOCPROBE"
check "docs: ...and passes the canonical form, wrapped as the README wraps it" 1 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
# ...and bin/box's wrap, which is a backslash inside an echo's quotes and not a
# shell continuation at all. Folding the file to one line is what makes these
# the same case; a line-oriented rule would have to special-case it, and a rule
# with a special case per surface is a rule that misses the next surface.
printf '%s\n' '  echo "  curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/<ref>/install.sh \\" >&2' \
  '  echo "    | RIG_REPO=heavy-duty/rig RIG_REF=<ref> bash" >&2' > "$DOCPROBE"
check "docs: ...and passes bin/box's echo-wrapped copy of the same command" 1 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
# ...and box's own installer is out by REPO. It pins with BOX_REF, it is a
# different contract, and 'rig/' is not in its URL -- so the rule never sees it
# and needs no exemption to say so. An exemption would be the thing that later
# gets widened; a scope cannot be.
printf '%s\n' 'curl -fsSL https://raw.githubusercontent.com/heavy-duty/box/main/install.sh | bash' \
  'curl -fsSL .../install.sh | BOX_REF=0.6.0 bash' > "$DOCPROBE"
check "docs: ...and never fires on box's own installer, which pins with BOX_REF" 1 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
# ...and the two shapes the pipe anchor exists for. The first is the round-6
# probe: the defect line with a sentence ABOUT the pin after it, which the
# 120-char window read as a pin and reported green. Written from the same
# DOC_PRE_FIX_CONVERGE literal as every other assertion here, so it cannot
# drift away from the line it is supposed to be.
printf '%s\n' "$DOC_PRE_FIX_CONVERGE" \
  'Set RIG_REPO=heavy-duty/rig RIG_REF=0.3.0 in your environment first.' > "$DOCPROBE"
check "docs: rule 4 reds on an unpinned converge laundered by a sentence about the pin (#214)" 0 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
# The second is what makes the pipe group optional rather than required: a
# converge that never pipes carries no pin either, and a rule that emits no
# match on it would report green on the loudest possible miss.
printf '%s\n' 'curl -fsSL https://raw.githubusercontent.com/heavy-duty/rig/<ref>/install.sh > /tmp/i.sh' \
  > "$DOCPROBE"
check "docs: ...and on a converge that pipes nowhere at all, so the anchor cannot go quiet" 0 "" \
  doc_curls_rig_without_the_pin "$DOCPROBE"
rm -f "$DOCPROBE"

# RULE 4'S NEGATIVE CONTROL, and it is a real page rather than a fixture.
#
# §4's 2026-08-22 amendment asks for "the same guard run against the real
# pre-cut docs/box-recipe.md". That object does not exist, and the measurement
# is the answer rather than an argument: at the pre-cut ancestor the whole tree
# carries ONE file matching 'rig/[^ ]*install.sh' -- test/cli.sh's pin group,
# which this branch deletes -- box's own three installer curls pin with BOX_REF
# and are out by repo, and templates/tenant/user-data.yaml:133 already piped
# through RIG_REPO="@RIG_REPO@" RIG_REF="@RIG_REF@". The repo has only ever
# taught the pinned form. The unpinned line was introduced by THIS branch's own
# prose at da6eb05, when the command moved from a seed box substitutes into a
# page an operator copies, so no pre-cut object can red this rule.
#
# The criterion's STANDARD is satisfiable where its object is not, and the
# standard is what the other rules actually meet: a real file, located and
# never hard-coded, red there and green here, loud rather than skipped. So the
# control MUTATES the live pages -- fold the continuation, strip the pin off
# the pipe -- and drives the guard at the result. Not a walk to 8dcf19c's blob,
# which would be more literal and worse: rules 0-3 walk to a commit on
# permanent history, while 8dcf19c is this branch's own, so that control's
# survival would depend on how a human merges, and a walk that finds nothing
# must fail loudly -- a red main for a history reason. A mutation has no
# history dependency in either direction.
doc_unpin_the_converge() {  # <file> -> the same page with rig's pin abbreviated off
  awk '
    hold != "" {                                  # the pipe under a folded curl
      sub(/^[ \t]*/, ""); sub(/RIG_REPO=[^ ]+[ \t]+RIG_REF=[^ ]+[ \t]+/, "")
      print hold " " $0; hold = ""; next
    }
    /rig\/[^ ]*install\.sh/ && /\\[ \t]*$/ {      # a page wrap: join it first
      hold = $0; sub(/[ \t]*\\[ \t]*$/, "", hold); next
    }
    /rig\/[^ ]*install\.sh/ { sub(/RIG_REPO=[^ ]+[ \t]+RIG_REF=[^ ]+[ \t]+/, "") }
    { print }
    END { if (hold != "") print hold }
  ' "$1"
}
# The mutation corpus is NAMED, not discovered, and every member is asserted to
# carry a converge before it is mutated -- rule 0's lesson: a page that silently
# drops out of a data-driven list takes its own control with it. These are the
# two PIN_PAGES entries that curl rig's installer at HEAD; the others make
# no converge claim, which the loop above already proves by reading them.
DOCMUT="$(mktemp)"
for rel in README.md docs/box-recipe.md; do
  check "docs: $rel carries a rig converge for the control to mutate (#214)" 0 "" \
    grep -qE 'rig/[^ ]*install\.sh' "$ROOT/$rel"
  doc_unpin_the_converge "$ROOT/$rel" > "$DOCMUT"
  # The half that stops this becoming a fixture with extra steps: if the
  # canonical form is ever reshaped past the mutation's reach, this reds rather
  # than quietly no-opping into a control that asserts nothing.
  check "docs: ...and the control's mutation actually bites $rel" 1 "" \
    cmp -s "$ROOT/$rel" "$DOCMUT"
  check "docs: rule 4 reds on the real $rel with its pin abbreviated away (#214)" 0 "" \
    doc_curls_rig_without_the_pin "$DOCMUT"
done
# ...and the assertion that earns the word REAL: on the two prose pages the
# mutation does not merely produce something the guard dislikes, it reproduces
# docs/box-recipe.md:45 at 8dcf19c byte for byte -- the exact line round 5
# blocked on, derived mechanically from the live page.
for rel in README.md docs/box-recipe.md; do
  doc_unpin_the_converge "$ROOT/$rel" > "$DOCMUT"
  check "docs: ...and $rel's abbreviation is the round-5 line byte for byte" 0 "" \
    grep -qxF -e "$DOC_PRE_FIX_CONVERGE" "$DOCMUT"
done
rm -f "$DOCMUT"

# ---------------------------------------------------------------------------
# render_userdata (#81, #214) — the seed's ONE substitution, and after the cut
# @BOX_USER@ is the whole of it. What used to live here was the pin group: a
# shim curl serving canned releases/latest redirects, the default-is-latest
# assertions, the hostile-value gates. All of it went with the pin. What
# replaces it is the opposite assertion, and it is the sharper one: the pin
# tokens are INERT TEXT now, the pin environment changes nothing, and a mint
# makes no network request at all — so a box mints on a host that cannot reach
# github.com, which the pin probe had quietly taken away.
# ---------------------------------------------------------------------------
# A curl that cannot be called without saying so. Every invocation is logged
# and every invocation fails: 'no network call' is then proven twice over, by
# an empty log and by a render that did not die.
NETSHIM="$(mktemp -d)"
NETLOG="$(mktemp)"
cat > "$NETSHIM/curl" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FAKE_CURL_LOG:-/dev/null}"
exit 77
SHIM
chmod +x "$NETSHIM/curl"

RUFN="$(mktemp)"
awk '/^render_userdata\(\) \{/,/^\}/' "$ROOT/bin/box" > "$RUFN"
check "render_userdata: extracted from bin/box (guards the awk)" 0 "awk" cat "$RUFN"
check "render_userdata: substitutes nothing since #291 (no @BOX_USER@ arm)" 1 "" grep -q '@BOX_USER@' "$RUFN"
check "render_userdata: the extracted function is valid bash" 0 "" bash -n "$RUFN"

SEED="$(mktemp)"
printf '#cloud-config\nusers:\n  - name: "@BOX_USER@"\nruncmd:\n  - curl -fsSL https://raw.githubusercontent.com/@RIG_REPO@/@RIG_REF@/install.sh | RIG_REPO="@RIG_REPO@" RIG_REF="@RIG_REF@" bash\n' > "$SEED"
SEEDFILE="$SEED"
# shellcheck disable=SC2016  # $0/$1 expand in the child shell, by design
rud() { # rud [VAR=val ...] — render the fixture seed through the real function
  : > "$NETLOG"
  env T_USER=fixture FAKE_CURL_LOG="$NETLOG" PATH="$NETSHIM:$PATH" "$@" \
      bash -c 'die() { echo "box: $*" >&2; exit 1; }; . "$0"; render_userdata "$1"' "$RUFN" "$SEEDFILE"
}
check "render_userdata: a @BOX_USER@ token is inert text now (#291)" 0 \
  'name: "@BOX_USER@"' rud T_USER=custom
# The token is INERT TEXT (#214). A test that still expected resolution here
# would be asserting the thing this release removed, so what is asserted is
# that the seed comes out carrying its own bytes.
check "render_userdata: @RIG_REPO@ renders into itself — the token is inert (#214)" 0 \
  '@RIG_REPO@/@RIG_REF@/install.sh' rud
check "render_userdata: ...and RIG_REF in the environment does not touch it (#214)" 0 \
  '@RIG_REPO@/@RIG_REF@/install.sh' rud RIG_REF=main
check "render_userdata: ...nor does a pinned release (#214)" 0 \
  '@RIG_REPO@/@RIG_REF@/install.sh' rud RIG_REF=0.3.0
check "render_userdata: ...nor does an overridden repo (#214)" 0 \
  '@RIG_REPO@/@RIG_REF@/install.sh' rud RIG_REPO=you/rig
# The pin environment produces no warning either: box has no standing to
# comment on a variable that is now somebody else's (#214).
rud_is_silent() { local out; out="$(rud "$@" 2>&1 >/dev/null)"; [ -z "$out" ]; }
check "render_userdata: a set pin says nothing on stderr (#214)" 0 "" \
  rud_is_silent RIG_REF=main RIG_REPO=you/rig
# A value that used to DIE on the host — the tokens landed inside a runcmd
# shell line, so a smuggled quote had to be refused before it reached the YAML
# — now cannot die, because nothing reads it. The seed renders, untouched.
HOSTILE="$(mktemp)"
printf '#cloud-config\npackages:\n  - tmux\n' > "$HOSTILE"
rud_hostile() { SEEDFILE="$HOSTILE" rud 'RIG_REPO=evil"; rm -rf /; "/rig'; }
check "render_userdata: a hostile pin value cannot die on the host any more (#214)" 0 \
  'packages:' rud_hostile
rm -f "$HOSTILE"
check "render_userdata: the render makes NO network call (#214)" 1 "" \
  grep -q . "$NETLOG"

# The one seed renders into ONE measured shape (#214): the agent-class hygiene,
# unconditionally. Drive it through the real renderer, then make every
# assertion against what cloud-init receives rather than against source.
SEEDLOG="$(mktemp)"
SEEDFILE="$ROOT/seed/user-data.yaml"
rud T_USER=dev > "$SEEDLOG"
check "render_userdata: the tenant render makes no network call either (#214)" 1 "" \
  grep -q . "$NETLOG"
check "render_userdata: no sentinel survives into cloud-init (#159, #214)" 1 "" \
  grep -q '^# box-.*-only-' "$SEEDLOG"
check "render_userdata: source-only comments do not inflate Incus user-data (#159, #209)" 1 "" \
  sed '1d' "$SEEDLOG" | grep -qE '^[[:space:]]*#'
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "render_userdata: the payload stays below one 4KiB overflow page (#209)" 0 "" \
  bash -c '[ "$(wc -c < "$1")" -lt 4096 ]' _ "$SEEDLOG"
check "render_userdata: no token survives the render (#214)" 1 "" \
  grep -qE '@(RIG|BOX)_' "$SEEDLOG"
# The six rows of the seed's one hygiene (#214 section 2), each asserted
# against the RENDERED payload — the thing cloud-init is handed.
check "tenant seed: the tenant has no sudoers entry (#177)" 1 "" \
  grep -qE '^[[:space:]]*sudo:' "$SEEDLOG"
check "tenant seed: shellcheck is convergence now, not seed (#290)" 1 "" \
  grep -qE '^[[:space:]]*-[[:space:]]+shellcheck$' "$SEEDLOG"
check "tenant seed: python3-venv is convergence now, not seed (#290)" 1 "" \
  grep -qE '^[[:space:]]*-[[:space:]]+python3-venv$' "$SEEDLOG"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "tenant seed: packages are exactly curl, ca-certificates, chrony (#290)" 0 "curl ca-certificates chrony" \
  bash -c 'awk "/^packages:/{p=1;next} p&&/^[^ ]/{p=0} p&&/^  - /{print \$2}" "$1" | tr "\n" " " | sed "s/ \$//"' _ "$SEEDLOG"
check "tenant seed: /tmp is capped at a FIXED 1GiB (#178)" 0 "" \
  grep -q 'size=1G' "$SEEDLOG"
check "tenant seed: lays no swapfile — swap is convergence (#290, #253 D9)" 1 "" \
  grep -q '/swapfile' "$SEEDLOG"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "tenant seed: chrony and its makestep drop-in ship (#174)" 0 "" \
  bash -c 'grep -q "box-makestep.conf" "$1" && grep -qE "^[[:space:]]*-[[:space:]]+chrony$" "$1"' _ "$SEEDLOG"
# An unprivileged container may not set the clock, and Debian's own condition lets chrony
# try. Written before the package comes, which starts it (#343).
# shellcheck disable=SC2016  # expands in the child shell or stub
check "tenant seed: chrony does not start in a container (#343)" 0 "" \
  bash -c 'grep -A 4 -F "path: /etc/systemd/system/chrony.service.d/box.conf" "$1" | tr -s " \n" " " | grep -qF "[Unit] ConditionVirtualization=!container"' _ "$SEEDLOG"
check "tenant seed: ...and the package starts it elsewhere, not the seed (#174, #343)" 1 "" grep -qE 'systemctl (enable|start) chrony' "$SEEDLOG"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "tenant seed: curl and ca-certificates ship (#214)" 0 "" \
  bash -c 'for pkg in curl ca-certificates; do
             grep -qE "^[[:space:]]*-[[:space:]]+$pkg\$" "$1" || exit 1; done' _ "$SEEDLOG"
check "tenant seed: package_update is on — the seed installs packages (#214)" 0 "" \
  grep -qE '^package_update: true$' "$SEEDLOG"
# The one default spelled in two files. bin/box needs a user before
# load_template has read one, so BOX_USER cannot be the single source — which
# makes 'they agree' something to assert rather than to hope.
# shellcheck disable=SC2016  # $1/$2 expand in the child shell, by design
check "seed: names no BOX_USER (#291)" 1 "" grep -q '^BOX_USER=' "$ROOT/seed/box.env"
# shellcheck disable=SC2016  # a literal in the target file
check "bin/box: has no default tenant user any more (#291)" 1 "" grep -qF 'user="${user:-dev}"' "$ROOT/bin/box"
check "tenant seed: the rendered payload says users: [] — no default user either (#291)" 0 "" grep -qxF 'users: []' "$SEEDLOG"
check "tenant seed: ...and lists no user entry at all" 1 "" grep -qE '^[[:space:]]*-[[:space:]]+name:' "$SEEDLOG"
rm -f "$RUFN" "$SEED"

# YAML well-formedness needs python3 + pyyaml; the CI runner has both. Skip
# gracefully (never silently) where they are missing.
HAVE_YAML=0
command -v python3 >/dev/null 2>&1 && python3 -c 'import yaml' 2>/dev/null && HAVE_YAML=1
if [ "$HAVE_YAML" = 1 ]; then
  check "tenant seed: the rendered payload is well-formed YAML (#159)" 0 "" \
    python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$SEEDLOG"
else
  echo "skip: rendered payload YAML well-formedness (no python3+pyyaml here; CI has both)"
fi

# One seed since #288; the loop shape is kept so a second seed directory, if
# one ever came back, would have to pass the same checks.
# shellcheck disable=SC2043  # one seed today; the loop keeps a second one honest
for d in "$ROOT"/seed/; do
  t=seed
  # The parse itself asserts the allowlist AND the required keys (the driven
  # function dies without BOX_IMAGE/BOX_USER); the greps pin both keys to the
  # FILE, so neither can quietly become an inherited default.
  check "template '$t': box.env parses against the real allowlist" 0 "IMAGE=images:" tpl "$ROOT"
  check "template '$t': box.env sets BOX_IMAGE" 0 "" grep -q '^BOX_IMAGE=' "$d/box.env"
  check "template '$t': box.env sets no BOX_USER (#291)"  1 "" grep -q '^BOX_USER='  "$d/box.env"
  # cloud-init is passed to Incus verbatim (modulo @BOX_USER@, the one
  # substitution left after #214), so it must exist, declare itself, and be
  # well-formed — a mint is far too late to learn about a typo.
  check "template '$t': user-data.yaml exists" 0 "" test -f "$d/user-data.yaml"
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': user-data.yaml begins with #cloud-config" 0 "" \
    bash -c 'head -1 "$1" | grep -qx "#cloud-config"' _ "$d/user-data.yaml"
  if [ "$HAVE_YAML" = 1 ]; then
    check "template '$t': user-data.yaml is well-formed YAML" 0 "" \
      python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$d/user-data.yaml"
  else
    echo "skip: template '$t' YAML well-formedness (no python3+pyyaml here; CI has both)"
  fi
  # #177: the tenant is UNPRIVILEGED, and the default is no sudoers entry at
  # all. Root was never the confidentiality boundary — the agent runs AS the
  # tenant — but it forecloses every in-guest control one might later add and
  # lets a box rewrite the evidence of its own contents; the operator path is
  # 'box root', which authorizes host-side and needs no sudoers entry (#176).
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': the tenant has NO sudoers entry (#177)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qE "^[[:space:]]*sudo:"' _ "$d/user-data.yaml"
  # #177 decision 6: where a seed keeps sudo it is ALL or nothing. A partial
  # allowlist ('NOPASSWD: /usr/bin/apt-get') reintroduces most of the risk —
  # apt alone installs a package that owns the box — while feeling safer,
  # which is the worst combination. So the only permitted value is the full
  # one, in any template, and the grep runs over EFFECTIVE lines because the
  # comments above it name the shape they refuse.
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': a sudoers entry is ALL or nothing (#177)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -E "^[[:space:]]*sudo:" \
               | grep -qvE "^[[:space:]]*sudo: \"ALL=\(ALL\) NOPASSWD:ALL\"$"' _ "$d/user-data.yaml"
  # The half of the seed's user block that #177 did NOT change: no password
  # login, in every template. Dropping sudo while leaving the account
  # unlocked would trade one door for another.
  # 'users: []', never an absent key: absent means cloud-init's distro default
  # user (debian, passwordless sudo) — found on real Incus by the rehearsal.
  check "template '$t': creates no users at all, not even the distro default (#291)" 0 "" \
    grep -qxF 'users: []' "$d/user-data.yaml"
  # #289: 'box tmux' went with the package (#253 D7(a)); the seed carries none.
  check "template '$t': installs no tmux (#289)" 1 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+tmux$' "$d/user-data.yaml"
  # #174: host suspend can leave a guest hours adrift. Every discovered
  # template therefore installs chrony, gives it an unlimited post-start
  # step window. Debian's package enables and starts it.
  check "template '$t': installs chrony (#174)" 0 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+chrony$' "$d/user-data.yaml"
  check "template '$t': writes the chrony step drop-in (#174)" 0 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+path:[[:space:]]+/etc/chrony/conf\.d/box-makestep\.conf$' "$d/user-data.yaml"
  check "template '$t': permits steps after every update (#174)" 0 "" \
    grep -qE '^[[:space:]]+makestep[[:space:]]+1\.0[[:space:]]+-1$' "$d/user-data.yaml"
  check "template '$t': chrony is not for a container (#343)" 0 "" \
    grep -qE '^[[:space:]]+ConditionVirtualization=!container$' "$d/user-data.yaml"
  # #178: /tmp is RAM and systemd's stock tmp.mount sizes it at 50% of it, so
  # scratch and the agent's working set compete for the same BOX_MEMORY — and
  # raising that line raises the scratch ceiling with it, which is why the cap
  # has to be a fixed figure and not a smaller share. Measured live: a
  # claude-box at 8GiB carried a 3.9GB /tmp, and heavy-duty/incubator#214 lost
  # a test suite to ENOSPC on it against scratch left by earlier sessions.
  check "template '$t': writes the /tmp size drop-in (#178)" 0 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+path:[[:space:]]+/etc/systemd/system/tmp\.mount\.d/box-size\.conf$' "$d/user-data.yaml"
  check "template '$t': caps /tmp at a fixed 1GiB (#178)" 0 "" \
    grep -qE '^[[:space:]]+Options=.*,size=1G,' "$d/user-data.yaml"
  # The cap is DECOUPLED from BOX_MEMORY, which is the whole of #178: a
  # percentage here would restore the coupling while looking like a fix.
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': the /tmp cap is a figure, not a share of BOX_MEMORY (#178)" 1 "" \
    bash -c 'grep -E "^[[:space:]]+Options=" "$1" | grep -q "size=[0-9]*%"' _ "$d/user-data.yaml"
  # A systemd drop-in REPLACES Options= rather than merging into it, so a
  # rewrite that forgets a flag silently unhardens /tmp — mode=1777 is what
  # makes it a shared scratch directory at all, and nosuid/nodev are the
  # reason a world-writable one is safe. Asserted per flag, so a later size
  # change touches only the check above.
  for o in mode=1777 strictatime nosuid nodev nr_inodes=1m; do
    check "template '$t': the /tmp drop-in keeps stock '$o' (Options= is replaced, #178)" 0 "" \
      grep -qE "^[[:space:]]+Options=(.*,)?$o(,|\$)" "$d/user-data.yaml"
  done
  # The drop-in is read at the next boot; the remount is what makes the cap
  # true on the mint boot, and it resizes a live tmpfs in place rather than
  # unmounting /tmp out from under cloud-init.
  check "template '$t': applies the /tmp cap on the mint boot too (#178)" 0 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+test "\$\(findmnt -no FSTYPE /tmp\)" != tmpfs \|\| mount -o remount,size=1G /tmp$' "$d/user-data.yaml"
  # #208: the cap above is a SIZE decision and nothing reclaims what it
  # bounds. Debian's stock age is TEN DAYS and its daily cleaner was
  # measured evicting nothing while 2.8GB of earlier sessions' scratch sat
  # inside the window, so the seed states its own age. Three greps, because
  # the three halves fail independently: the file, the /tmp age, and the
  # /var/tmp restatement. There is deliberately no mint-boot counterpart to
  # the remount above — the age is read by the next timer firing, and a box
  # minted an hour ago has nothing to clean.
  check "template '$t': writes the tmpfiles age drop-in (#208)" 0 "" \
    grep -qE '^[[:space:]]*-[[:space:]]+path:[[:space:]]+/etc/tmpfiles\.d/tmp\.conf$' "$d/user-data.yaml"
  # Pinned to 1d exactly: it is derived from the 1GiB cap against a 672MB
  # observed peak and a daily cleaner, so a revert to Debian's 10d — or any
  # other figure — reds here rather than silently restoring the defect.
  check "template '$t': evicts /tmp scratch at 1d, not Debian's 10d (#208)" 0 "" \
    grep -qE '^[[:space:]]+q[[:space:]]+/tmp[[:space:]]+1777[[:space:]]+root[[:space:]]+root[[:space:]]+1d$' "$d/user-data.yaml"
  # systemd-tmpfiles reads the FIRST file of a name across its search path
  # and /etc/tmpfiles.d outranks /usr/lib/tmpfiles.d, so the drop-in MASKS
  # Debian's file rather than merging with it. A drop-in naming only /tmp
  # therefore removes /var/tmp's cleanup on every box, with no error
  # message anywhere — the silent regression this check exists for (#208).
  check "template '$t': restates /var/tmp at its stock 30d — the file MASKS Debian's (#208)" 0 "" \
    grep -qE '^[[:space:]]+q[[:space:]]+/var/tmp[[:space:]]+1777[[:space:]]+root[[:space:]]+root[[:space:]]+30d$' "$d/user-data.yaml"
  # #290: the swapfile left the seed (#253 D9) — convergence lays it.
  check "template '$t': provisions no swapfile (#290)" 1 "" \
    grep -qF "/swapfile" "$d/user-data.yaml"
  # The /tmp fact still belongs next to the line that causes it (#178 D3).
  # shellcheck disable=SC2016
  check "template '$t': box.env states the /tmp shape it causes (#178)" 0 "" \
    bash -c 'grep -qE "^#.*/tmp" "$1" && grep -qF "#178" "$1"' _ "$d/box.env"
  # A dedicated seed duplicates BOX_USER into cloud-init. box's own tenant seed
  # instead carries exactly the token render_userdata replaces at mint.
  if [ "$t" = seed ]; then
    check "seed: cloud-init carries no tenant user token (#291)" 1 "" \
      grep -q '@BOX_USER@' "$d/user-data.yaml"
  else
    tuser="$(tpl "$ROOT" "$t" | sed -n 's/.*USER=\([^ ]*\).*/\1/p')"
    check "template '$t': user-data.yaml creates BOX_USER ('$tuser')" 0 "" \
      grep -qE "^[[:space:]]*-[[:space:]]+name:[[:space:]]+$tuser\$" "$d/user-data.yaml"
  fi

  # ------------------------------------------------------------------------
  # The thin-template contract (#81, #214). It used to have two halves: a seed
  # that named a role had to preinstall the converger carrying both pin tokens,
  # on the installer URL and on the installer's own env. box installs nothing
  # into a guest now, so that half inverts — NO seed carries an installer line,
  # and the assertion is its absence.
  #
  # curl and ca-certificates stay, and their reason changed rather than
  # vanished: they carry the OPERATOR's installer, whose first line is a
  # 'curl … | bash' run inside the box. A seed that dropped them would break
  # the path this release replaced the mint hook with — so the packages are
  # required and the install LINE is refused, which is a narrower assertion
  # than "no curl" and the only one that is true.
  # ------------------------------------------------------------------------
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': the seed installs no converger (#214)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -q "install.sh"' _ "$d/user-data.yaml"
  # shellcheck disable=SC2016
  check "template '$t': ...and pipes nothing into a shell at all (#214)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qE "\\| *(HOME=[^ ]* )?(bash|sh)\\b"' _ "$d/user-data.yaml"
  for pkg in curl ca-certificates; do
    check "template '$t': keeps '$pkg' for the operator's installer (#214)" 0 "" \
      grep -qE "^[[:space:]]*-[[:space:]]+$pkg\$" "$d/user-data.yaml"
  done
  # ------------------------------------------------------------------------
  # THE ABSENCE — no tenant content in ANY template, ever again. What a box
  # becomes is converged inside it by its operator (#214); a template that
  # grows an agent CLI, docker, node, a tailnet join or a context-file heredoc
  # is the regression this suite exists to refuse. Greps run over EFFECTIVE
  # cloud-init lines (comments may name what they refuse — #69's idiom), and
  # they fail CLOSED: the want-exit is 1, so re-adding any of it goes red.
  # ------------------------------------------------------------------------
  # shellcheck disable=SC2016  # $1 expands in the child shell, by design
  check "template '$t': no agent CLI install (not box's job, #214)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qiE "claude\.ai|x\.ai|@openai|npm|nodesource|nodejs"' _ "$d/user-data.yaml"
  # shellcheck disable=SC2016
  check "template '$t': no docker (not box's job, #214)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qi docker' _ "$d/user-data.yaml"
  # shellcheck disable=SC2016
  check "template '$t': nothing that joins or admits (no tailscale/authkey/ssh)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qiE "tailscale|authkey|ssh"' _ "$d/user-data.yaml"
  # shellcheck disable=SC2016
  check "template '$t': no context file (box does not write one, #80, #214)" 1 "" \
    bash -c 'grep -v "^[[:space:]]*#" "$1" | grep -qiE "CLAUDE\.md|AGENTS\.md"' _ "$d/user-data.yaml"
done

# box's one tenant seed carries the unprivileged tool floor unconditionally
# (#214): there is no second shape and no role that could select one.
for p in python3-venv shellcheck; do
  check "seed: '$p' is not in it — a role installs it (#290)" 1 "" \
    grep -qE "^[[:space:]]*-[[:space:]]+$p\$" "$ROOT/seed/user-data.yaml"
done
rm -f "$TPLFN" "$SEEDLOG"

# shellcheck disable=SC2016  # bin/box's
check "new: boot.autostart is stamped under the T_AUTOSTART guard" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep -F "finished \"\$instance\"" | grep -q "T_AUTOSTART.*echo true"'

# What a box is made as, with KVM on the host and without, wherever this runs (#68, #175, #351).
PICKFN="$(mktemp)"
sed -n '/^pick_mode() {/,/^}/p; /^die() {/p; /^usage_error() {/p' "$ROOT/bin/box" > "$PICKFN"
# shellcheck disable=SC2016  # expands in the child shell
mode_of() {   # mode_of <auto|vm|container> <remote> <has kvm: yes|no> [<--require-vm: 1>]
  bash -c '. "$0"; mode="$1" remote="$2" kvm="$3" T_REQUIRE_VM="${4:-}"; host_has_kvm() { [ "$kvm" = yes ]; }; pick_mode' "$PICKFN" "$@" 2>&1
}
mode_lines() { mode_of "$@" | wc -l; }
check "mode: a VM where there is KVM (#175)" 0 "vm" mode_of auto "" yes
check "mode: ...and on a remote, whatever is here (#175)" 0 "vm" mode_of auto lab: no
check "mode: no KVM is a refusal, with the ways out (#175, #351)" 1 "no /dev/kvm. Turn on virtualization here, or use --remote. Or take --container" mode_of auto "" no
check "mode: ...and nothing is said beside it (#351)" 0 "1" mode_lines auto "" no
check "mode: --container is taken without KVM (#175)" 0 "container" mode_of container "" no
check "mode: --vm is Incus's to judge (#175)" 0 "vm" mode_of vm "" no
check "mode: --require-vm refuses --container with KVM (#68, #288)" 2 "--require-vm refuses container mode" mode_of container "" yes 1
check "mode: ...and without (#68, #288)" 2 "--require-vm refuses container mode" mode_of container "" no 1
mode_hard() { mode_of auto "" no 1 | grep -- --container; }
check "mode: --require-vm without KVM is not told of --container (#68, #351)" 1 "" mode_hard
check "mode: ...and refused (#68)" 1 "no /dev/kvm" mode_of auto "" no 1
rm -f "$PICKFN"

# The seed still reaches Incus through render_userdata and not through a raw
# cat, and a mint emits no convergence exec at all (#214).
check "new: cloud-init user-data goes through render_userdata" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep -F "cloud-init.user-data" | grep -q "render_userdata"'
check "new: no mint path execs a converger in the guest (#214)" 1 "" bash -c '
  grep -E "^[[:space:]]*[^#]" "'"$ROOT"'/bin/box" | grep "incus exec" | grep -qw "rig"'
# The launch phase, narrated and time-boxed (#93) — grepped the way the other
# mint-path guards are (a daemon-free run cannot mint). Twice in the
# 2026-07-19 release drill the child 'incus launch' wedged silently before
# the create was even accepted, once for 56 minutes. The narration must order
# BEFORE the launch call (a wedge after the line is visible at a glance; a
# wedge before it is the old silent hang), the call itself must sit under
# 'bounded' with the BOX_LAUNCH_TIMEOUT override and pinned stdin (RUNS.md
# trap 13: bare 'timeout N' cannot kill an incus call that owns a TTY), and
# the budget's failure must be LOUD — no server-side operation, the measured
# retry-succeeds hint, and the doctor as the next move.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "new: the launch narration orders before incus launch (#93)" 0 "" bash -c '
  fn="$(awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  say="$(printf "%s\n" "$fn" | grep -n "launching instance" | head -1 | cut -d: -f1)"
  run="$(printf "%s\n" "$fn" | grep -n "bounded .*incus launch" | head -1 | cut -d: -f1)"
  [ -n "$say" ] && [ -n "$run" ] && [ "$say" -lt "$run" ]'
check "new: incus launch is time-boxed on the budget" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep "bounded" | grep "budget" | grep -q "incus launch"'
check "new: the budget is BOX_LAUNCH_TIMEOUT, default 600s (the BOX_CPU knob shape)" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep "budget=" | grep -q "BOX_LAUNCH_TIMEOUT:-600"'
check "new: the launch pins stdin (RUNS.md trap 13)" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep -F "extra[@]" | grep -qF "</dev/null"'
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "new: BOX_LAUNCH_TIMEOUT is documented in box help new" 0 "" bash -c '
  "'"$ROOT"'/bin/box" help new | grep "BOX_LAUNCH_TIMEOUT" | grep -q 600'
# ---------------------------------------------------------------------------
# The 'pristine' mark (#104). The whole feature is a MOMENT: the guest after
# cloud-init and before anything converges it. Get the position wrong by one
# step and the mark is a lie — a 'pristine' taken after a convergence run is a
# converged box wearing the wrong label, and nothing at runtime would ever say
# so. Since #214 box hands the box over at exactly this point, so the mark is
# the LAST thing a fresh mint does rather than the second to last. So the position is pinned by line
# order, the way the other mint-path guards are (a daemon-free run cannot
# mint), and the policy half is DRIVEN against a stubbed incus.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "pristine: the mark is taken in the fresh-mint branch" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "snapshot_pristine \"\$instance\""'
# AFTER cloud-init: before it, the guest is mid-install and the mark is not
# pristine Debian, it is a half-provisioned one.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "pristine: the mark orders AFTER the cloud-init wait" 0 "" bash -c '
  fn="$(awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  wait="$(printf "%s\n" "$fn" | grep -n "cloud-init status --wait" | head -1 | cut -d: -f1)"
  snap="$(printf "%s\n" "$fn" | grep -n "snapshot_pristine " | head -1 | cut -d: -f1)"
  [ -n "$wait" ] && [ -n "$snap" ] && [ "$wait" -lt "$snap" ]'
# The mark used to have to order BEFORE the convergence hook — the assertion
# the whole of #104 rested on. There is no hook to order against since #214, so
# what replaces it is the fact that produced that ordering: nothing in the
# fresh-mint branch touches the guest AFTER the mark. A step added below it
# would converge the box and leave 'pristine' describing a state that no longer
# existed when it was taken, which is exactly the lie the ordering prevented.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "pristine: nothing touches the guest after the mark (#104, #214)" 0 "" bash -c '
  fn="$(awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  snap="$(printf "%s\n" "$fn" | grep -n "snapshot_pristine " | head -1 | cut -d: -f1)"
  after="$(printf "%s\n" "$fn" | tail -n "+$((snap + 1))" | grep -c "incus exec")"
  [ -n "$snap" ] && [ "$after" -eq 0 ]'
# Unconditional, and now unconditionally so: there is no role to gate it on,
# and "box restore <box> pristine" means one thing on every box box mints.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "pristine: the mark is gated on nothing at all (#104, #214)" 1 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" \
    | grep -B4 "snapshot_pristine " | grep -qE "^[[:space:]]*if \["'

# THE CLONE TRAP. --from starts from a disk the source has used, so the
# pristine moment never happens on that path. A mark taken there would be
# "whatever the source was" — converged, worked-in — wearing a label that
# promises pristine Debian, which is strictly worse than no mark. Pin the
# ABSENCE: extract the clone branch alone (up to its 'else') and assert
# nothing in it takes the mark.
CLONEBR="$(mktemp)"
awk '/if \[ -n "\$from" \]; then/,/^  else$/' "$ROOT/bin/box" > "$CLONEBR"
check "pristine: the clone branch extracted from bin/box (guards the awk)" 0 "incus copy" cat "$CLONEBR"
check "pristine: a --from clone takes NO mark of its own (the correctness trap)" 1 "" \
  grep -q "snapshot_pristine" "$CLONEBR"
check "pristine: nothing on the clone path creates a snapshot at all" 1 "" \
  grep -q "incus snapshot create" "$CLONEBR"
# Inheritance is the other half of the decision, and it must be SAID: a clone
# of a box carries the source's snapshots (a real pristine among them), a
# clone of a snapshot carries none. Silence there sends the operator to
# 'box info' to find out which world they are in.
check "pristine: the clone narrates whether a pristine rode along" 0 "" \
  grep -q "no 'pristine' mark here" "$CLONEBR"
# ...and it reads the snapshot list CAPTURE-FIRST (#124's class). Piping a
# multi-line incus writer into an early-exit reader lets the reader close the
# pipe, SIGPIPE incus, and hand pipefail a 141 — which on THIS line reads as
# "no pristine" and narrates the wrong inheritance shape on a clone that has
# one. Pin the shape, not the instance spelling: no 'incus snapshot list'
# feeding grep/head/sed/awk/read directly.
check "pristine: the clone's inheritance read is capture-first, not a piped early-exit reader" 1 "" \
  grep -Eq 'incus snapshot list[^|]*\| *(grep|head|sed|awk|read)' "$CLONEBR"
rm -f "$CLONEBR"

# The policy half, DRIVEN not grepped: extract storage_driver +
# snapshot_pristine and run them against a stubbed incus, so every branch is
# actually executed on a host with no daemon.
PRISFN="$(mktemp)"
awk '/^storage_driver\(\) \{/,/^\}/;/^snapshot_mark\(\) \{/,/^\}/;/^snapshot_pristine\(\) \{/,/^\}/' "$ROOT/bin/box" > "$PRISFN"
# Their 'incus' is a shell function below, which the real 'timeout' cannot run.
# shellcheck disable=SC2016  # expands where the file is sourced
echo 'bounded() { shift; "$@"; }' >> "$PRISFN"
check "pristine: the functions extracted from bin/box (guards the awk)" 0 "BOX_SNAPSHOT_PRISTINE" cat "$PRISFN"
check "pristine: the extracted functions are valid bash" 0 "" bash -n "$PRISFN"

# storage_driver's probes must survive a REFUSAL, and not by accident. Today
# command substitution strips errexit, so a failing probe falls through to the
# fallback; add 'shopt -s inherit_errexit' to bin/box — the robustness tweak
# #107 describes sailing through review — and under pipefail that same refusal
# becomes a fatal abort mid-mint, inside the function whose contract is NEVER
# fatal. Drive it with inherit_errexit ON and a tier that refuses both probes:
# the function must return empty (the unreadable-pool case) and the caller
# must still be alive afterwards.
driver_under_inherit_errexit() {
  # shellcheck disable=SC2016  # the body is the stub's source, expanded by the
  # inner bash, never by this shell.
  env PRISFN="$PRISFN" bash -c '
    set -euo pipefail
    shopt -s inherit_errexit
    incus() {
      case "$*" in
        "profile device get box-profile root pool") printf "boxpool\n" ;;
        *) printf "incus: not authorized\n" >&2; return 1 ;;
      esac
    }
    . "$PRISFN"
    d="$(storage_driver)"
    printf "SURVIVED driver=[%s]\n" "$d"
  ' 2>&1
}
check "pristine: a refused storage probe is an answer, not a fatal (survives inherit_errexit)" 0 "SURVIVED driver=[]" \
  driver_under_inherit_errexit

# pris <driver> [env...] — drive snapshot_pristine against a fake pool of
# <driver>. 'none' makes both probes answer nothing (the unreadable-pool
# case). Every incus call the function can make is stubbed and echoed, so the
# assertions read the real control flow, not a mock's opinion of it.
pris() { # pris <driver> <instance> [VAR=VAL...]
  local driver="$1" instance="$2"; shift 2
  # shellcheck disable=SC2016  # the body is the stub's source, expanded by the
  # inner bash from the environment 'env' sets up — never by this shell.
  env "$@" DRIVER="$driver" INSTANCE="$instance" PRISFN="$PRISFN" bash -c '
    incus() {
      case "$*" in
        "profile device get box-profile root pool") printf "boxpool\n" ;;
        "storage show boxpool")
          [ "$DRIVER" = none ] && return 1
          printf "name: boxpool\ndriver: %s\n" "$DRIVER" ;;
        "storage list --format csv")
          [ "$DRIVER" = none ] && return 1
          printf "boxpool,%s,,0,CREATED\n" "$DRIVER" ;;
        "snapshot create inst-x pristine") printf "STUB: snapshot created\n" ;;
        "snapshot create fail-x pristine") printf "STUB: incus refused\n" >&2; return 1 ;;
        *) printf "STUB: unexpected incus call: %s\n" "$*" >&2; return 1 ;;
      esac
    }
    . "$PRISFN"
    disk_snapshot() { incus snapshot create "$1" "$2"; }
    snapshot_pristine "$INSTANCE" boxname
  ' 2>&1
}
# The absence assertions need a command 'check' can run, not a pipeline.
pris_took_mark() { pris "$@" | grep -q "STUB: snapshot created"; }
check "pristine: btrfs (the designed backend) takes the mark" 0 "STUB: snapshot created" \
  pris btrfs inst-x
check "pristine: btrfs names the restore command for the operator" 0 "box restore boxname pristine" \
  pris btrfs inst-x
# The 'dir' fallback (host/setup-host.sh:294) has no CoW: the mark would be a
# full multi-GB copy of the root on EVERY mint. Skip — and LOUDLY, naming the
# by-hand command, because a silent skip teaches an operator to expect a mark
# that is not there.
check "pristine: a 'dir' pool SKIPS the mark (no CoW — it would be a full copy)" 0 "NOT taking" \
  pris dir inst-x
check "pristine: the dir skip is loud and names the by-hand command" 0 "box snapshot boxname pristine" \
  pris dir inst-x
check "pristine: the dir skip never reaches incus snapshot create" 1 "" \
  pris_took_mark dir inst-x
# Neither probe answers (an unusual host, or a tier that cannot read the
# pool). The two mistakes are not symmetric — a mark taken on 'dir' wastes
# disk the operator can see and delete, a mark NOT taken is the moment gone
# for good. So proceed, and say what was assumed.
check "pristine: an unreadable pool takes the mark anyway (the asymmetry)" 0 "STUB: snapshot created" \
  pris none inst-x
check "pristine: ...and says what it assumed rather than pretending it knew" 0 "could not read the storage driver" \
  pris none inst-x
# The escape hatch is an environment knob (the BOX_LAUNCH_TIMEOUT shape), not
# another flag on 'new'.
check "pristine: BOX_SNAPSHOT_PRISTINE=0 skips it anywhere" 0 "BOX_SNAPSHOT_PRISTINE=0" \
  pris btrfs inst-x BOX_SNAPSHOT_PRISTINE=0
check "pristine: the opt-out never reaches incus snapshot create" 1 "" \
  pris_took_mark btrfs inst-x BOX_SNAPSHOT_PRISTINE=0
# A failed snapshot must NOT fail the mint. The mark is an undo, not the
# mint's product: a mint that worked must not be failed by a checkpoint that
# didn't.
check "pristine: a failed snapshot warns and returns 0 (never fails a good mint)" 0 "WARNING" \
  pris btrfs fail-x

# The durability caveat, pinned in the help text: a snapshot dies with its
# box, so nothing box says may let anyone read 'pristine' as a backup (#104's
# closing note; 'box export' is the durable path).
check "pristine: 'box help snapshot' refuses to sell snapshots as backups" 0 "not a backup" \
  bash -c '"'"$ROOT"'/bin/box" help snapshot'
check "pristine: 'box help restore' documents the mark and its off-box blind spot" 0 "off-box" \
  bash -c '"'"$ROOT"'/bin/box" help restore'
check "pristine: 'box help new' documents the mark and the opt-out" 0 "BOX_SNAPSHOT_PRISTINE" \
  bash -c '"'"$ROOT"'/bin/box" help new'

# One auto-mark policy and the explicit snapshot verb are the only two create
# sites. A second automatic mark would make this count three.
check "pristine: exactly one way to take a snapshot — 'incus snapshot create' once in bin/box (#340)" 0 "1" \
  bash -c 'grep -c "incus snapshot create" "'"$ROOT"'/bin/box"'

# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "rollback: cmd_new offers no restore it cannot promise (#104, #214)" 1 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "box restore .* pristine. is still there"'
rm -f "$PRISFN"

# ---------------------------------------------------------------------------
# The restricted tier (#74). box_tier() is the decision the whole tier hangs
# on, so it is DRIVEN, not grepped: extracted from bin/box, sourced, and run
# against a shim id for every case — including the one that bites (a user in
# BOTH groups is admin: membership wins at the socket, and the function must
# not substring-match 'incus' inside 'incus-admin').
# ---------------------------------------------------------------------------
TIERFN="$(mktemp)"
awk '/^box_tier\(\) \{/,/^\}/' "$ROOT/bin/box" > "$TIERFN"
check "box_tier: extracted from bin/box (guards the awk)" 0 "incus-admin" cat "$TIERFN"
check "box_tier: the extracted function is valid bash"    0 "" bash -n "$TIERFN"

tier() { # tier <uid> <groups...>
  local uid="$1"; shift
  FAKE_UID="$uid" FAKE_GROUPS="$*" PATH="$SHIMDIR:$PATH" \
    bash -c "set -euo pipefail; . '$TIERFN'; box_tier"   # as bin/box runs
}
check "box_tier: uid 0 → admin"                    0 "admin"      tier 0
check "box_tier: incus-admin → admin"              0 "admin"      tier 1000 "users incus-admin"
BOX_USER_SOCKET="$OPEN" check "box_tier: may open incus-user's socket → restricted (#354)" 0 "restricted" tier 1000 "users"
check "box_tier: the group 'incus' alone → none (#354)" 0 "none"  tier 1000 "users incus"
BOX_USER_SOCKET="$OPEN" check "box_tier: a granted admin → admin (membership wins at the socket)" \
                                                    0 "admin"      tier 1000 "users incus-admin"
check "box_tier: neither → none"                   0 "none"       tier 1000 "users dialout"
# More than a pipe holds: the reader stopped at the match and the answer was lost.
check "box_tier: incus-admin among thousands of groups → admin" 0 "admin" tier 1000 "incus-admin $(seq -s ' ' 20000)"
rm -f "$TIERFN"

# The scripts that change the host become root once, and before anything else (#331).
AR="$(mktemp -d)"
cat > "$AR/sudo" <<'SHIM'
#!/bin/sh
printf 'sudo'; printf ' [%s]' "$@"; echo
[ -z "${REFUSES:-}" ] || { echo "sudo: a password is required"; exit 1; }
SHIM
chmod +x "$AR/sudo"
for c in incus systemctl; do printf '#!/bin/sh\necho "called before root: %s $*"\n' "$c" > "$AR/$c"; chmod +x "$AR/$c"; done
as_user() {   # as_user <script> [VAR=val ...] -- <args...>: all that it does, where sudo runs nothing
  local f="$1" e=(); shift; while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  env FAKE_UID=1000 FAKE_GROUPS=users PATH="$AR:$SHIMDIR:$NOSUDO" "${e[@]+"${e[@]}"}" bash "$ROOT/host/$f" "$@" </dev/null 2>&1; }
as_user_is() { local want="$1" got; shift; got="$(as_user "$@")"; [ "$got" = "$want" ] || { echo "$got"; return 1; }; }
SUDOS='sudo [-H] [--preserve-env=BOX_SUBNET,BOX_DNS,BOX_STORAGE_SOURCE,BOX_STORAGE_SIZE] [--] [bash]'
for c in "setup-host.sh" "teardown-host.sh --yes" "grant-user.sh --service --cpu 2 gig" "revoke-user.sh gig --purge" "uninstall.sh --dry-run"; do
  # shellcheck disable=SC2086  # words of a command line
  set -- $c; f="$1"; shift
  words="$(printf ' [%s]' "$ROOT/host/$f" "$@")"
  check "$f: starts itself once as root, with the same arguments (#331)" 0 "" as_user_is "$SUDOS$words" "$f" -- "$@"
  check "$f: ...and a sudo that refuses ends it (#331)" 1 "a password is required" as_user "$f" REFUSES=1 -- "$@"
  mv "$AR/sudo" "$AR/away"
  check "$f: ...as does none, which is said (#312, #331)" 1 "needs root, and 'sudo' was not found. Nothing was changed. Run it as root: bash $ROOT/host/$f" as_user "$f" -- "$@"
  mv "$AR/away" "$AR/sudo"
done
for c in "teardown-host.sh" "revoke-user.sh gig" "uninstall.sh"; do
  # shellcheck disable=SC2086  # words of a command line
  set -- $c; f="$1"; shift
  check "$f: BOX_YES goes along as an argument (#331)" 0 "[$ROOT/host/$f] [--yes]" as_user "$f" BOX_YES=1 -- "$@"
done
check "revoke: --yes is a yes too (#331)" 0 "[--yes] [gig] [--purge] [--yes]" as_user revoke-user.sh -- gig --purge --yes
# What it is as root: the PATH of a plain 'su' gets the sbin directories, and a umask
# that sudo keeps does not reach the files of the host.
# shellcheck disable=SC2016  # expands in the child shell
as_root_is() { env FAKE_UID=0 PATH="$SHIMDIR:$NOSUDO" bash -c 'umask 077; . "$1"; as_root me; umask; echo "$PATH:"' _ "$ROOT/host/as-root.sh"; }
check "as_root: goes on where it is root already (#331)" 0 ":/usr/local/sbin:/usr/sbin:/sbin:" as_root_is
check "as_root: ...with a umask that others can read (#331)" 0 "0022" as_root_is
# The restricted tier has nothing to do where a host is set up. Where it is not, saying
# so would be a first run that does nothing and succeeds (#63).
# shellcheck disable=SC2016  # expands in the child shell or stub
printf '#!/bin/sh\n[ -z "${NOLINK:-}" ]\n' > "$AR/ip"; chmod +x "$AR/ip"
check "setup-host: a restricted user has nothing to do (#74)" 0 "Nothing for you to do here" as_user setup-host.sh BOX_USER_SOCKET="$OPEN" --
check "setup-host: ...but on a host that is not set up yet, sudo decides (#63, #331)" 1 "a password is required" \
  as_user setup-host.sh BOX_USER_SOCKET="$OPEN" NOLINK=1 REFUSES=1 --
check "setup-host: ...as for an admin who was granted, too (#331)" 0 "sudo [-H]" as_user setup-host.sh BOX_USER_SOCKET="$OPEN" FAKE_GROUPS="users incus-admin" --
rm -rf "$AR"

# The tier scripts parse and refuse bad usage without a daemon — drive them.
check "grant: no argument is a usage error"      2 "usage: box grant"  bash "$ROOT/host/grant-user.sh"
check "grant: a flag is not a user"              2 "usage: box grant"  bash "$ROOT/host/grant-user.sh" --frob
check "grant: --service alone is a usage error"  2 "usage: box grant [--service [--share"  bash "$ROOT/host/grant-user.sh" --service
check "grant: two users is a usage error"        2 "usage: box grant"  bash "$ROOT/host/grant-user.sh" a b
check "help grant documents --service (#281)"    0 "box grant --service gig" "$BOX" help grant
check "help grant: a service gets managed disks only" 0 "restricted.devices.disk=managed" "$BOX" help grant
check "help grant: before the grant a service is refused (#354)" 0 "Before the grant that socket refuses it" "$BOX" help grant
check "revoke: no argument is a usage error"     2 "usage: box revoke" bash "$ROOT/host/revoke-user.sh"
check "revoke: two users is a usage error"       2 "usage: box revoke" bash "$ROOT/host/revoke-user.sh" a b
check "box grant with no user exits 2 (via the CLI table)"  2 "usage: box grant"  "$BOX" grant
check "box revoke with no user exits 2 (via the CLI table)" 2 "usage: box revoke" "$BOX" revoke
check "help grant names the hardened network" 0 "boxnet" "$BOX" help grant
check "help revoke names --purge"             0 "purge"  "$BOX" help revoke

# The help is the PRE-RUN CONTRACT: an operator reads it to decide whether to
# run the command at all, so it must not promise a mutation that will not
# happen (or deny one that will). Round 1 of #101 changed what grant/revoke
# mutate for an incus-admin member and left this prose describing the
# superseded design — these pins are why that cannot happen silently again.
# Both directions: the current sentence must be present, and the superseded
# one must be gone.
check "help grant: an admin member is provisioned too, not refused" \
  0 "is provisioned too, not refused" "$BOX" help grant
check "help revoke: a bare revoke of a granted admin member is 'partial:'" \
  0 "partial:" "$BOX" help revoke
check "help grant no longer calls the admin group step a no-op" 0 "" \
  bash -c '! "'"$BOX"'" help grant | grep -q "reported no-op"'
check "help revoke no longer claims there is no membership to drop" 0 "" \
  bash -c '! "'"$BOX"'" help revoke | grep -q "no membership to drop"'

# Load-bearing lines a daemon-free run cannot exercise — grepped so a deleted
# guard cannot ship green (the house test discipline).
# cmd_new refuses before minting when the placement contract is absent, and
# the message is tier-aware (a restricted user is sent to 'box grant', not
# to setup-host they cannot run). The pre-flight lives in require_stack()
# since #70 gave it a second caller (import lands on the same contract), so
# assert both halves: the helper holds the probe, and cmd_new calls it.
check "require_stack: probes the box-profile profile" 0 "" bash -c '
  awk "/^require_stack\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "incus profile show box-profile"'
check "require_stack: the restricted fix names box grant" 0 "" bash -c '
  awk "/^require_stack\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "box grant"'
check "new: pre-flights the stack (require_stack)" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "require_stack"'
# grant converges to boxnet and ONLY boxnet — "boxnet,incusbr" would keep the
# unhardened private bridge one --network flag away (the #74 measured hole).
check "grant: narrows access to boxnet alone" 0 "" \
  grep -qE 'restricted\.networks\.access=boxnet($| )' "$ROOT/host/grant-user.sh"
check "grant: never grants the private bridge" 1 "" \
  grep -qE 'networks\.access[^#]*incusbr' "$ROOT/host/grant-user.sh"
check "grant: allows snapshots (the clone workflow)" 0 "" \
  grep -qF 'restricted.snapshots=allow' "$ROOT/host/grant-user.sh"
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "grant: installs the SHIPPED profile into the project" 0 "" \
  grep -qE '^profile_update .*"\$here/profiles/box-profile.yaml"' "$ROOT/host/grant-user.sh"
check "grant: unpins the private-bridge eth0 from the default profile" 0 "" \
  grep -qF 'profile device remove default eth0' "$ROOT/host/grant-user.sh"
check "grant: an incus-admin member is provisioned, not refused (#99)" 1 "" \
  grep -qF 'there is nothing tighter to grant' "$ROOT/host/grant-user.sh"
# --service (#281): the three differences from a person's grant, and the
# refusal that keeps the fence honest.
check "grant --service: pins managed disks (no host paths)" 0 "" \
  grep -qE 'restricted\.devices\.disk=managed' "$ROOT/host/grant-user.sh"
check "grant --service: marks the project a service grant" 0 "" \
  grep -qE 'user\.box\.service=true' "$ROOT/host/grant-user.sh"
check "grant --service: refuses an incus-admin member" 0 "" \
  grep -qF 'which no grant can fence' "$ROOT/host/grant-user.sh"
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "grant: user-side calls run with a throwaway HOME (#281)" 0 "" \
  grep -qF 'HOME="$tmp_home" INCUS_CONF="$tmp_home/incus"' "$ROOT/host/grant-user.sh"
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "grant: the touch's stderr is kept, not swallowed (#281)" 0 "" \
  grep -qF 'the touch as $user said' "$ROOT/host/grant-user.sh"
check "grant: the old swallowing touch is gone" 1 "" \
  grep -qF 'incus project list >/dev/null 2>&1 || true' "$ROOT/host/grant-user.sh"
check "grant: the throwaway home is removed on every exit" 0 "" \
  grep -qF "trap 'trap \"\" INT; cleanup_home; cleanup_share_tmp; failed' EXIT" "$ROOT/host/grant-user.sh"
# What gets past file modes writes there, so a link of the user's must have no way in (#354).
check "grant: ...and stays root's" 1 "" grep chown "$ROOT/host/grant-user.sh"

# --- grant, driven (#282, #283): a stubbed host --------------------------------
# A fake root host: id/getent/setfacl/systemctl/timeout and
# an incus whose storage and project config live in files under $GS/state. Every
# mutating call lands in $GS/log, so the pool and caps logic is asserted on what
# it DID, not on what the file says.
GS="$(mktemp -d)"; mkdir -p "$GS/bin" "$GS/state" "$GS/dir"; : >"$GS/dir/unix.socket.user"
export BOX_USER_SOCKET="$GS/dir/unix.socket.user" BOX_USER_LIST="$GS/dir/users.acl"
gs_stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$GS/bin/$1"; chmod +x "$GS/bin/$1"; }
# The stubs are single-quoted scripts: their $-expressions expand when they RUN.
# shellcheck disable=SC2016
{
gs_stub id 'case "$*" in
  "-u") echo 0 ;; "-u svc"|"-g svc") echo 1500 ;; "-nG svc") cat "$GS/state/groups" 2>/dev/null || echo svc ;;
  *) echo "fake id: $*" >&2; exit 2 ;; esac'
gs_stub getent '[ "$2" = svc ]'
gs_stub setfacl 'echo "setfacl $*" >>"$GS/log"'
gs_stub systemctl 'exit 0'
gs_stub timeout 'while [[ "$1" = -* || "$1" =~ ^[0-9]+$ ]]; do shift; done; exec "$@"'
gs_stub sleep 'echo "sleep $*" >>"$GS/log"'
gs_stub setpriv 'echo "setpriv $*" >>"$GS/log"; while [ "$1" != -- ]; do shift; done; shift; exec "$@"'
gs_stub incus '[ -z "${LABLOG:-}" ] || echo "${INCUS_REMOTE:-} ${INCUS_PROJECT:-}" >> "$LABLOG"
st="$GS/state"; log() { echo "incus $*" >>"$GS/log"; }
if [ "$1" = query ] && [ "$2" != -X ]; then
  DISK_POOLS="${GS_POOLS:-default=1000}"; for f in "$st"/pool-*.size; do [ ! -e "$f" ] || { n="${f##*/pool-}"; DISK_POOLS+=" ${n%.size}=$(tr -dc 0-9 <"$f")"; }; done
  DISK_GRANTS="user-1500=$(sed "s/GiB//" "$st/proj.limits.disk" 2>/dev/null)"; DISK_BOXES="${DISK_BOXES-}"
  [ "$*" != "${GS_NOREAD:-}" ] || exit 1
  . "$DISK_STUB"
fi
p=""; if [ "$1" = --project ]; then p="$2"; shift 2; fi
# Incus looks at every profile of the project whenever one changes (#317).
may() { local a; a="$(cat "$st/proj.restricted.storage-pools.access" 2>/dev/null)"; [ -z "$a" ] || case ",$a," in *",$1,"*) ;; *) echo "Error: Storage pool \"$1\" is not accessible from this project" >&2; exit 1 ;; esac; }
case "$*" in
  "network show boxnet") exit 0 ;;
  "project list") exit 0 ;;
  "config trust list --format csv --columns nf") echo "other,ff00"; echo "incus-user-1500,ab12" ;;
  "query -X PATCH "*) log "$*" ;;
  "project show default") printf "config:\n  limits.disk.pool.gone: \"5\"\nname: default\n" ;;
  "project edit default") [ -z "${GS_NOWALL:-}" ] || { echo "Error: work has no size" >&2; exit 1; }; cat >"$GS/default" ;;
  "project show user-1500") echo "config:"; for f in "$st"/proj.*; do [ ! -e "$f" ] || echo "  ${f##*/proj.}: \"$(cat "$f")\""; done; echo "description: ${GS_MADE:-User restricted project for \"svc\" (1500)}"; echo "name: user-1500" ;;
  "project edit user-1500") rm -f "$st"/proj.*; sed -n "s/^  \([^:]*\): \"\(.*\)\"$/\1 \2/p" | while read -r k v; do echo "$v" >"$st/proj.$k"; done; log "$*" ;;
  "profile device get default eth0 type") exit 1 ;;
  "profile device get default root pool") cat "$st/root" 2>/dev/null || echo default ;;
  "profile device get box-profile root pool") cat "$st/broot" 2>/dev/null || exit 1 ;;
  "project set user-1500 restricted.storage-pools.access="*)   # no list without a pool that a profile roots on
    for r in "$(cat "$st/root" 2>/dev/null || echo default)" $(cat "$st/broot" 2>/dev/null); do
      case ",${4#*=}," in *",$r,"*) ;; *) echo "Error: Storage pool \"$r\" is not accessible from this project" >&2; exit 1 ;; esac
    done ;;&
  "profile device set default root pool="*) may "${6#pool=}"; log "--project $p $*"; echo "${6#pool=}" >"$st/root" ;;
  "profile show box-profile") exit 0 ;;
  "profile edit box-profile")
    log "--project $p $*"; cat >"$GS/profile"; echo "fed $(cksum <"$GS/profile")" >>"$GS/log"
    r="$(sed -n "s/^    pool: //p" "$GS/profile")"
    may "$r"; may "$(cat "$st/root" 2>/dev/null || echo default)"; echo "$r" >"$st/broot"
    # GS_TIMES: how often it is refused, with GS_REASON.
    [ "$(grep -c " profile edit " "$GS/log")" -le "${GS_TIMES:-0}" ] || exit 0
    printf "Error: The following instances failed to update (profile change still saved):\n%b\n" "$GS_REASON" >&2; exit 1 ;;
  "storage show default") printf "driver: btrfs\nused_by:\n  - /1.0/images/a?project=user-1500\n  - /1.0/profiles/default?project=user-1500\n  - /1.0/instances/other?project=user-15001\n%b" "${GS_ON_DEFAULT:-}" ;;
  "storage show "*) [ -e "$st/pool-$3" ] || exit 1; echo "driver: $(cat "$st/pool-$3")" ;;
  "storage get "*) cat "$st/pool-$3.$4" 2>/dev/null; exit 0 ;;
  "storage create "*) [ -z "${GS_CREATE_FAIL:-}" ] || { echo "Error: no space"; exit 1; }
    echo btrfs >"$st/pool-$3"; echo "${5#size=}" >"$st/pool-$3.size"; echo "${7#user.box.grant=}" >"$st/pool-$3.user.box.grant"; log "$*" ;;
  "storage set "*) echo "$5" >"$st/pool-$3.$4"; log "$*" ;;
  "$GS_NOREAD") echo "Error: connection refused" >&2; exit 1 ;;
  "project get user-1500 "*) cat "$st/proj.$4" 2>/dev/null; exit 0 ;;
  "project set user-1500 "*|"project unset user-1500 "*)
    # Incus takes no change while a limit names a pool that is not there (#335).
    for f in "$st"/proj.limits.disk.pool.*; do
      n="${f##*.pool.}"; [ ! -e "$f" ] || [ "$n" = default ] || [ -e "$st/pool-$n" ] || { echo "Error: Invalid project configuration key \"limits.disk.pool.$n\"" >&2; exit 1; }
    done ;;&
  "project set user-1500 limits.memory=1GiB") echo "Error: uses more than that" >&2; exit 1 ;;
  "project set "*) echo "${4#*=}" >"$st/proj.${4%%=*}"; log "$*" ;;
  "project unset "*) rm -f "$st/proj.$4"; log "$*" ;;
  *) echo "STUB: unexpected incus ${p:+--project $p }$*" >&2; exit 3 ;;
esac'
}
cp "$DISK_DF" "$GS/bin/df"
# With a limit for disk from an earlier grant: the first one has to say it (#340).
gs_reset() { rm -rf "$GS/state" "$GS/log" "$BOX_USER_LIST"; mkdir -p "$GS/state"; : >"$GS/log"; echo 300GiB >"$GS/state/proj.limits.disk"; }
gs_grant() { env PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" "$@"; }
gs_log() { cat "$GS/log"; }
# The access comes last (#350): what ends a grant before, a kill -9 too, leaves the user
# with no access. Cut at an early call of incus, one in the middle, and the last.
mkdir "$GS/int"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/bash\nn=$(($(cat "$GS/calls" 2>/dev/null || echo 0) + 1)); echo "$n" >"$GS/calls"\n[ "$n" != "$GS_CUT" ] || { kill -%s 0; exit 1; }\nexec "$GS/bin/incus" "$@"\n' '"$GS_SIG"' > "$GS/int/incus"
chmod +x "$GS/int/incus"
gs_cut() { rm -f "$GS/calls"; env --default-signal=INT setsid -w env PATH="$GS/int:$GS/bin:$PATH" GS="$GS" GS_SIG="$1" GS_CUT="$2" bash "$ROOT/host/grant-user.sh" --service --pool gig --pool-size 200GiB svc; }
gs_reset
check "grant: ^C half way says that it gave no access (#312, #350)" 130 "this gave svc no access" gs_cut INT 12
gs_reset; gs_cut INT 0 >/dev/null 2>&1; gs_calls="$(cat "$GS/calls")"
gs_killed() {   # the socket is closed to the user, and the same command finishes it
  local n; [ "$gs_calls" -gt 30 ] || return 1
  for n in 5 "$((gs_calls / 2))" "$gs_calls"; do
    gs_reset; gs_cut KILL "$n" >/dev/null 2>&1
    ! grep -h . "$BOX_USER_LIST" 2>/dev/null || { echo "call $n"; return 1; }
  done
  gs_grant --service --pool gig --pool-size 200GiB svc && cat "$BOX_USER_LIST"
}
check "grant: a kill leaves the socket closed to the user (#350)" 0 "u:1500:rw" gs_killed
gs_reset; gs_grant --service svc >/dev/null 2>&1
check "grant: the socket opens as the last thing, to the users of the list alone (#350, #354)" 0 "setfacl -b -m g::- -M $BOX_USER_LIST $BOX_USER_SOCKET" tail -n 1 "$GS/log"
check "grant: ...so only the first contact gets past its mode, in no group (#350, #354)" 0 "setpriv --reuid=1500 --regid=1500 --clear-groups --inh-caps=+dac_override --ambient-caps=+dac_override -- env" gs_log
check "grant: gives their certificate back what a revoke took (#354)" 0 "" grep -qxF 'incus query -X PATCH /1.0/certificates/ab12 -d {"projects": ["user-1500"]}' "$GS/log"
gs_reset; printf 'u:15:rw\nu:1500:rw\nu:15001:rw\n' >"$BOX_USER_LIST"; gs_grant --service svc >/dev/null 2>&1
check "grant: again changes nothing for others, and nothing twice (#354)" 0 "u:15:rw,u:15001:rw,u:1500:rw" paste -sd, "$BOX_USER_LIST"
# shellcheck disable=SC2016  # expands in the child shell or stub
gs_stub systemctl '[ "$1" = enable ] && [ -e "$BOX_USER_LIST" ]'; gs_reset
check "grant: brings back a socket that fails for want of the list (#354)" 0 "granted:" gs_grant --service svc
gs_stub systemctl 'exit 0'; gs_reset
check "grant: a uid that somebody else had stops it (#354)" 1 "was made for 'old'" env GS_MADE='User restricted project for "old" (1500)' bash -c "$(declare -f gs_grant); GS='$GS' ROOT='$ROOT' gs_grant --service svc"
check "grant: ...before anything is changed (#354)" 1 "" grep . "$GS/log"
check "grant: ...but not a project with words of an admin's (#354)" 0 "granted:" env GS_MADE=runners bash -c "$(declare -f gs_grant); GS='$GS' ROOT='$ROOT' gs_grant --service svc"
gs_stub setfacl 'exit 1'
check "grant: a socket that does not open is no grant (#354)" 1 "did not open for svc" gs_grant --service svc
# shellcheck disable=SC2016  # expands in the child shell or stub
gs_stub setfacl 'echo "setfacl $*" >>"$GS/log"'

# The scripts that change or delete act on this host's Incus, also where the client
# has another default remote (#312). The stubs write what they are asked with.
LABLOG="$(mktemp)"
here_only() {   # here_only <command...>: it asked Incus, and never another host's
  : >"$LABLOG"; ( export INCUS_REMOTE=lab LABLOG; "$@" ) >/dev/null 2>&1
  [ -s "$LABLOG" ] && ! grep -v '^local ' "$LABLOG"
}
gs_reset
check "grant: with another default remote, asks this host (#312)" 0 "" here_only gs_grant --service svc
# shellcheck disable=SC2016  # expands in the child shell
check "grant: ...in the default project, but not as the user, whose own Incus picks (#312)" 0 "2" bash -c 'sort -u "$1" | grep -c .' _ "$LABLOG"
gs_reset
check "grant --pool: creates the btrfs pool, marks it, confines and roots the project" 0 "pool: created gig (200GiB btrfs loop file) for svc" \
  gs_grant --service --pool gig --pool-size 200GiB svc
check "grant --pool: the pool is created at the asked size" 0 "storage create gig btrfs size=200GiB" gs_log
check "grant --pool: the pool is marked as this user's" 0 "user.box.grant=svc" gs_log
check "grant --pool: every other pool is closed, by the name of the one that is not (#348)" 0 "gig" cat "$GS/state/proj.restricted.storage-pools.access"
gs_access() { sed -n 's/.*restricted.storage-pools.access=//p' "$GS/log" | paste -sd' '; }
gs_access_is() { [ "$(gs_access)" = "$1" ] || { gs_access; return 1; }; }
check "grant --pool: ...which the profiles have to leave first (#348)" 0 "" gs_access_is "gig,default gig"
check "grant --pool: the project's default profile moves to the pool too (#317)" 0 "profile device set default root pool=gig" gs_log
check "grant --pool: no pool gets a limit, which would outlive it (#335, #348)" 1 "" grep -q "limits.disk.pool" "$GS/log"
check "grant --pool: limits.disk is the pool size less its reserve — Incus enforces per-pool limits only under it (#340)" 0 "project set user-1500 limits.disk=204010946560" gs_log
check "grant --pool: the project carries the pool marker" 0 "project set user-1500 user.box.pool=gig" gs_log
gs_pool() { grep -E '^ +pool:' "$GS/profile"; [ "$(grep -c ' profile edit ' "$GS/log")" = 1 ]; }   # what the ONE edit was fed
check "grant --pool: box-profile roots on the grant pool, in one edit (#318)" 0 "    pool: gig" gs_pool
: >"$GS/log"
check "grant: a re-run without --pool keeps the profile's root on the grant pool" 0 "rooted on gig" gs_grant --service svc
check "grant: the re-run's one edit has the grant pool too (#318)" 0 "    pool: gig" gs_pool
check "grant: the re-run creates no pool" 1 "" grep -q "storage create" "$GS/log"
rm "$GS/state/proj.restricted.storage-pools.access"
check "grant: a plain re-run confines a project that is not (#282 T2, #348)" 0 "confined to gig" gs_grant --service svc
check "grant: ...by name (#348)" 0 "gig" cat "$GS/state/proj.restricted.storage-pools.access"

: >"$GS/log"
check "grant --pool: re-run adopts the user's own pool" 0 "pool: gig already exists (200GiB, btrfs, svc's)" \
  gs_grant --service --pool gig --pool-size 100GiB svc
check "grant --pool: a move to a second pool (#317)" 0 "confined to gig2" gs_grant --service --pool gig2 --pool-size 100GiB svc
check "grant --pool: ...which closes the first (#348)" 0 "" test "$(cat "$GS/state/proj.restricted.storage-pools.access")" = gig2
echo gig >"$GS/state/proj.user.box.pool"; echo gig,gig2 >"$GS/state/proj.restricted.storage-pools.access"; echo gig >"$GS/state/broot"
check "grant: a move that was cut off half way is finished by the next run (#348)" 0 "confined to gig " gs_grant --service svc
check "grant: ...with one pool left (#348)" 0 "" test "$(cat "$GS/state/proj.restricted.storage-pools.access")" = gig
gs_grant --service --pool gig2 --pool-size 100GiB svc >/dev/null 2>&1
check "grant: the admin's own limits follow, without one for a pool that is gone (#348)" 0 "  limits.disk.pool.default:" cat "$GS/default"
check "grant: ...really without (#348)" 1 "" grep gone "$GS/default"
check "grant: ...and where Incus does not take them, it says so and the grant stands (#348)" 0 "WARNING: Incus did not take the disk limits of the default project (see: box doctor): Error: work has no size" \
  env GS_NOWALL=1 PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service svc
check "grant --pool: ...and back to the first (#317)" 0 "confined to gig " gs_grant --service --pool gig --pool-size 100GiB svc
rm "$GS/state"/pool-gig2*
check "grant --pool: an undersized pool is refused" 1 "smaller than 300GiB" gs_grant --service --pool gig --pool-size 300GiB svc
echo zfs >"$GS/state/pool-gig"
check "grant --pool: a non-btrfs pool is refused" 1 "is zfs, not btrfs" gs_grant --service --pool gig --pool-size 100GiB svc
echo btrfs >"$GS/state/pool-gig"; echo other >"$GS/state/pool-gig.user.box.grant"
check "grant --pool: someone else's pool is refused" 1 "is not svc's grant pool (user.box.grant=other)" gs_grant --service --pool gig --pool-size 100GiB svc
gs_reset; echo btrfs >"$GS/state/pool-shared"; echo 1TiB >"$GS/state/pool-shared.size"
check "grant --pool: a pool box did not make is refused" 1 "user.box.grant=unset" gs_grant --service --pool shared --pool-size 100GiB svc
for on in instances/work profiles/gig storage-pools/default/volumes/custom/cache; do
  gs_reset
  check "grant --pool: refuses while the project still has $on on another pool (#317)" 1 "    $on" \
    env GS_ON_DEFAULT="  - /1.0/$on?project=user-1500\n" PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service --pool gig --pool-size 2GiB svc
  check "grant --pool: ...with no pool made, and none marked (#317)" 1 "" grep -E "storage create|user.box.pool" "$GS/log"
done
gs_reset
check "grant --pool: a failed create says why" 1 "could not create pool 'gig': Error: no space" \
  env GS_CREATE_FAIL=1 PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service --pool gig --pool-size 2GiB svc
check "grant --pool without --pool-size is a usage error" 2 "--pool and --pool-size go together" gs_grant --pool gig svc
check "grant --pool default is refused" 2 "the host's shared pool" gs_grant --pool default --pool-size 2GiB svc
gs_reset; gs_grant --service --pool gig --pool-size 200GiB svc >/dev/null 2>&1
echo 0 >"$GS/state/proj.limits.disk.pool.old"; echo 0 >"$GS/state/proj.limits.disk.pool.older"
check "grant: limits on pools that were deleted by hand do not stop the next grant (#335)" 0 "the limits of old, older went" gs_grant --service svc
echo 5GiB >"$GS/state/proj.limits.disk.pool.default"
check "grant: ...nor the ones that are left (#335)" 0 "confined to gig" gs_grant --service svc
gs_limits() { (cd "$GS/state" && echo proj.limits.disk.pool.*) | grep -v 'pool\.old'; }
check "grant: ...they are gone, and the others are not (#335)" 0 "proj.limits.disk.pool.default" gs_limits
echo elsewhere,gone >"$GS/state/proj.restricted.storage-pools.access"; echo gig >"$GS/state/root"
sed -i 's/.*/gig/' "$GS/state/broot"
check "grant: nor does a list of pools that are gone (#348)" 0 "confined to gig" gs_grant --service svc
check "grant --pool with a bad name is refused" 2 "lower-case name" gs_grant --pool 'Gig;x' --pool-size 2GiB svc
check "grant --pool-size must be a size" 2 "a size like 200GiB" gs_grant --pool gig --pool-size lots svc
check "grant --pool needs a value" 2 "--pool needs a value" gs_grant --pool --pool-size 2GiB svc
gs_reset
check "grant caps: sets limits.memory, limits.cpu, limits.instances" 0 "caps: limits.instances=6" \
  gs_grant --service --memory 16GiB --cpu 6 --instances 6 svc
check "grant caps: memory" 0 "project set user-1500 limits.memory=16GiB" gs_log
check "grant caps: cpu" 0 "project set user-1500 limits.cpu=6" gs_log
: >"$GS/log"
check "grant caps: none unsets" 0 "caps: limits.cpu unset" gs_grant --service --cpu none svc
check "grant caps: none is an unset, not a set" 0 "project unset user-1500 limits.cpu" gs_log
check "grant caps: a cap below use is refused with the reason" 1 "Incus refuses a cap below what the project already uses" \
  gs_grant --service --memory 1GiB svc
check "grant caps: --cpu must be a whole number" 2 "--cpu must be a whole number" gs_grant --cpu 2.5 svc
check "grant caps: --instances must be a whole number" 2 "--instances must be a whole number" gs_grant --instances 0 svc
check "grant caps: --memory must be a size" 2 "--memory must be a size" gs_grant --memory 16G svc
# --- a grant's share of the disk (#340) ---
gs_none() { ! grep -vE '^incus (project (show|get)|storage (get|list))' "$GS/log"; }   # nothing was changed
gs_reset; rm "$GS/state/proj.limits.disk"
check "grant: the first one has to say how much disk (#340)" 2 "--disk 200GiB, of the pool 'default'" gs_grant svc
check "grant: ...and changes nothing without (#340)" 0 "" gs_none
check "grant --disk: more than the pool can promise (#340)" 1 "pool 'default' cannot promise 960.0 GiB to svc: 949.0 GiB are left" gs_grant --disk 960GiB svc
check "grant --disk: ...changes nothing (#340)" 0 "" gs_none
check "grant --disk with --pool is a usage error (#340)" 2 "Take one" gs_grant --disk 5GiB --pool gig --pool-size 5GiB svc
check "grant --disk must be a size (#340)" 2 "--disk must be a size" gs_grant --disk lots svc
check "grant --disk: an Incus that does not answer (#340)" 1 "does not say how much disk" env DISK_DEAD=1 PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --disk 5GiB svc
check "grant --disk: ...changes nothing (#340)" 0 "" gs_none
check "grant --pool: more than the host can give (#340)" 1 "60GiB does not fit on this host: it can give 30.0 GiB and keep its reserve. Nothing was changed" \
  env FAKE_HOST="500 80" PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --pool gig --pool-size 60GiB svc
check "grant --pool: ...makes none (#340)" 0 "" gs_none
check "grant --pool: one too small to hold anything (#340)" 2 "2GiB or more" gs_grant --pool gig --pool-size 1GiB svc
check "grant --disk: the share is the project's limit (#340)" 0 "boxes and disks may take 200GiB" gs_grant --disk 200GiB svc
check "grant --disk: ...as Incus has it (#340)" 0 "project set user-1500 limits.disk=214748364800" gs_log
check "grant --disk: ...on the pool default (#340)" 0 "confined to default" gs_grant svc
check "grant: a plain re-run keeps it (#340)" 0 "214748364800" cat "$GS/state/proj.limits.disk"
echo 200GiB >"$GS/state/proj.limits.disk"
check "grant --disk: what the user has already counts as theirs (#340)" 0 "may take 900GiB" gs_grant --disk 900GiB svc
echo 900GiB >"$GS/state/proj.limits.disk"; echo gig >"$GS/state/proj.user.box.pool"
check "grant --disk: not for one with a pool of its own (#340)" 1 "has a pool of its own, 'gig'" gs_grant --disk 5GiB svc
# --share / --unshare (#287): sudoers drop-in validated before it lands, the
# world-readable share record, the warning, and the refusals.
mkdir -p "$GS/sudoers.d" "$GS/shares"; : >"$GS/box"; chmod +x "$GS/box"
# shellcheck disable=SC2016  # the $-strings expand in the child shell or stub, by design
gs_stub visudo '[ -z "${GS_VISUDO_FAIL:-}" ] || exit 1; grep -q "^%[a-z_][a-z0-9_-]* ALL=([a-z_][a-z0-9_-]*) NOPASSWD: /" "$2"'
# shellcheck disable=SC2016  # the $-strings expand in the child shell or stub, by design
gs_stub getent 'case "$1 $2" in "passwd svc"|"group staging") exit 0 ;; *) exit 2 ;; esac'
gs_share() { env BOX_SHARE_BIN="$GS/box" BOX_SHARE_DIR="$GS/shares" BOX_SUDOERS_D="$GS/sudoers.d" PATH="$GS/bin:$PATH" GS="$GS" GS_VISUDO_FAIL="${GS_VISUDO_FAIL:-}" bash "$ROOT/host/grant-user.sh" "$@"; }
gs_reset
check "grant --share: lets the group act as the service" 0 "share: 'staging' may act as svc" gs_share --service --share staging svc
check "grant --share: the sudoers rule allows box only, as the service, for the group" 0 "%staging ALL=(svc) NOPASSWD: $GS/box" cat "$GS/sudoers.d/box-share-svc"
# A root who came by a plain 'su' has no sbin directory in PATH (#312).
# shellcheck disable=SC2016  # the $-strings expand in the stub
gs_stub visudo 'echo "$PATH:" >"$GS/path"'
env BOX_SHARE_BIN="$GS/box" BOX_SHARE_DIR="$GS/shares" BOX_SUDOERS_D="$GS/sudoers.d" PATH="$GS/bin:$NOSUDO" GS="$GS" bash "$ROOT/host/grant-user.sh" --service --share staging svc >/dev/null 2>&1
check "grant: finds visudo from a PATH without sbin (#312)" 0 "" grep -q ':/usr/sbin:' "$GS/path"
# shellcheck disable=SC2016  # the $-strings expand in the child shell or stub, by design
gs_stub visudo '[ -z "${GS_VISUDO_FAIL:-}" ] || exit 1; grep -q "^%[a-z_][a-z0-9_-]* ALL=([a-z_][a-z0-9_-]*) NOPASSWD: /" "$2"'
check "grant --share: the rule is 0440" 0 "440" stat -c %a "$GS/sudoers.d/box-share-svc"
check "grant --share: the share record names the group" 0 "staging" cat "$GS/shares/svc"
check "grant --share: no temp rule is left behind" 1 "" test -e "$GS/sudoers.d/.box-share-svc.tmp"
check "grant --share: SHOUTS the credential blast radius" 0 "holds EVERYTHING put inside svc's boxes" gs_share --service --share staging svc
# shellcheck disable=SC2016  # the $-strings expand in the child shell or stub, by design
check "grant: a re-run without --share keeps the share" 0 "" bash -c 'env BOX_SHARE_BIN="'"$GS"'/box" BOX_SHARE_DIR="'"$GS"'/shares" BOX_SUDOERS_D="'"$GS"'/sudoers.d" PATH="'"$GS"'/bin:$PATH" GS="'"$GS"'" bash "'"$ROOT"'/host/grant-user.sh" --service svc >/dev/null 2>&1; test -e "'"$GS"'/sudoers.d/box-share-svc"'
check "grant --unshare removes the rule and the record" 0 "no longer shared" gs_share --service --unshare svc
check "grant --unshare: the rule is gone" 1 "" test -e "$GS/sudoers.d/box-share-svc"
check "grant --share: a missing group is refused" 1 "no such group: nobodies" gs_share --service --share nobodies svc
check "grant --share: refused when visudo rejects the rule, writing nothing" 1 "did not validate" env GS_VISUDO_FAIL=1 bash -c "$(declare -f gs_share); GS='$GS' ROOT='$ROOT'; gs_share --service --share staging svc"
# shellcheck disable=SC2016  # the $-strings expand in the child shell or stub, by design
check "grant --share: ...and no rule file exists after the refusal" 1 "" bash -c 'test -e "$1" || test -e "$2"' _ "$GS/sudoers.d/box-share-svc" "$GS/sudoers.d/.box-share-svc.tmp"
check "grant --share without --service is refused" 2 "for service grants" gs_share --share staging svc
# Both checks come before the first change (#318).
gs_untouched() { : >"$GS/log"; "$@" >/dev/null 2>&1; [ ! -s "$GS/log" ] || { cat "$GS/log"; return 1; }; }
check "grant --share: a missing group is refused before anything changes (#318)" 0 "" gs_untouched gs_share --service --share nobodies --cpu 2 svc
check "grant --share: ...and so is a missing global install (#318)" 0 "" gs_untouched \
  env BOX_SHARE_BIN="$GS/nope" BOX_SHARE_DIR="$GS/shares" BOX_SUDOERS_D="$GS/sudoers.d" PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service --share staging --cpu 2 svc
check "grant --share with --unshare is refused" 2 "together make no sense" gs_share --service --share staging --unshare svc
check "grant --share: refused without a global install" 1 "is not there. Every member runs that one, so install box again" \
  env BOX_SHARE_BIN="$GS/nope" BOX_SHARE_DIR="$GS/shares" BOX_SUDOERS_D="$GS/sudoers.d" PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service --share staging svc

# A grant that fails after the share was asked for (#318): what stood before the
# run still stands, to the inode; nothing stood, nothing is left.
gs_busy=' - Project: user-1500, Instance: web: Failed to create instance update operation: Instance is busy running a "stop" operation'
gs_other=' - Project: user-1500, Instance: db: Cannot update key'
gs_files() { (cd "$GS" && find shares sudoers.d -type f -printf '%p %i %m %u %g %s %T@\n' -exec cat {} + | sort); }
gs_same() { [ "$(gs_files)" = "$1" ] || { diff <(printf '%s\n' "$1") <(gs_files); return 1; }; }
gs_count() { grep -cF -- "$1" "$GS/log"; }
gs_refuse() { # gs_refuse <times> <reason> <grant arguments...>
  local GS_TIMES="$1" GS_REASON="$2"; shift 2
  export GS_TIMES GS_REASON; : >"$GS/log"; gs_share "$@"
}
# shellcheck disable=SC2016  # the $-strings expand in the stub, by design
gs_stub getent 'case "$1 $2" in "passwd svc"|"group staging"|"group ops") exit 0 ;; *) exit 2 ;; esac'
gs_reset
check "grant --share: a failed profile update fails the grant (#318)" 1 "Cannot update key" gs_refuse 99 "$gs_other" --service --share staging svc
check "grant --share: ...and leaves nothing behind where no share stood (#318)" 0 "" gs_same ""
check "grant --share: any other error is not retried (#318)" 0 "1" gs_count "profile edit box-profile"
gs_share --service --share staging svc >/dev/null 2>&1
gs_before="$(gs_files)"
check "grant --share: a share stands before the next runs (guards the harness)" 0 "%staging ALL=(svc)" printf '%s\n' "$gs_before"
check "grant --share: the same share, and a failed profile update (#318)" 1 "Cannot update key" gs_refuse 99 "$gs_other" --service --share staging svc
check "grant --share: ...the share that stood is untouched (#318)" 0 "" gs_same "$gs_before"
check "grant --share: another group, and a failed profile update (#318)" 1 "Cannot update key" gs_refuse 99 "$gs_other" --service --share ops svc
check "grant --share: ...the first group's share is untouched (#318)" 0 "" gs_same "$gs_before"
check "grant --share: another group, and a rule visudo rejects (#318)" 1 "did not validate" env GS_VISUDO_FAIL=1 bash -c "$(declare -f gs_share); GS='$GS' ROOT='$ROOT'; gs_share --service --share ops svc"
check "grant --share: ...the first group's share is untouched there too (#318)" 0 "" gs_same "$gs_before"
# A busy instance is waited out, and nothing else is.
check "grant: busy twice, then the grant goes through (#318)" 0 "granted:" gs_refuse 2 "$gs_busy" --service --share ops svc
check "grant: ...on the third try (#318)" 0 "3" gs_count "profile edit box-profile"
check "grant: ...each try fed the whole profile (#318)" 0 "3" gs_count "fed $(cksum <"$ROOT/profiles/box-profile.yaml")"
check "grant --share: ...and the new group has the share (#318)" 0 "%ops ALL=(svc)" gs_files
gs_before="$(gs_files)"
check "grant: busy for good fails with Incus's reason (#318)" 1 'Instance is busy running a "stop" operation' gs_refuse 99 "$gs_busy" --service --share staging svc
check "grant: ...after ten tries (#318)" 0 "10" gs_count "profile edit box-profile"
check "grant: ...with nine waits of two seconds (#318)" 0 "9" gs_count "sleep 2"
check "grant --share: ...the share that stood is untouched (#318)" 0 "" gs_same "$gs_before"
check "grant: one busy instance and one that failed otherwise is no wait (#318)" 1 "Cannot update key" gs_refuse 99 "$gs_busy\n$gs_other" --service svc
check "grant: ...after one try (#318)" 0 "1" gs_count "profile edit box-profile"
gs_share --service --pool gig --pool-size 2GiB svc >/dev/null 2>&1
check "grant --pool: a failed profile update (#318)" 1 "Cannot update key" gs_refuse 99 "$gs_other" --service svc
check "grant --pool: ...has not fed the shared pool to the profile (#318)" 0 "    pool: gig" gs_pool
for k in "project get user-1500 user.box.pool" "query /1.0/storage-pools?recursion=1"; do
  check "grant: a pool that cannot be read is not 'no pool': '$k' (#312)" 1 "$([ "$k" = "query /1.0/storage-pools?recursion=1" ] && echo FAILED || echo "Nothing was changed")" env GS_NOREAD="$k" PATH="$GS/bin:$PATH" GS="$GS" bash "$ROOT/host/grant-user.sh" --service svc
  check "grant: ...the tenant stays on its own: '$k' (#312)" 0 "    pool: gig" gs_pool
done
gs_share --service --share staging svc >/dev/null 2>&1
check "grant --unshare: a grant that fails at a cap (#318)" 1 "could not set limits.memory" gs_share --service --unshare --memory 1GiB svc
check "grant --unshare: ...has still taken the share away (#318)" 0 "" gs_same ""

# box --as NAME (#287): the re-exec through sudo, never a prompt, and the two
# refusals — a share the caller is not in (naming the group), and no share.
AS="$(mktemp -d)"; mkdir -p "$AS/bin" "$AS/shares"
# shellcheck disable=SC2016  # stub body expands when it runs
printf '#!/usr/bin/env bash\necho "sudo $*" >>"%s/log"\ncase "$*" in *" -l "*) [ -n "${AS_ALLOWED:-}" ] ;; *) exit 0 ;; esac\n' "$AS" >"$AS/bin/sudo"
chmod +x "$AS/bin/sudo"
asbox() { env PATH="$AS/bin:$PATH" BOX_SHARE_BIN=/usr/bin/box BOX_SHARE_DIR="$AS/shares" "$BOX" "$@"; }
: >"$AS/log"
check "box --as: a member re-runs the command as the tenant" 0 "" env AS_ALLOWED=1 bash -c "$(declare -f asbox); AS='$AS' BOX='$BOX'; asbox --as stage list"
check "box --as: ...through sudo -n, as the tenant, with its home, running box only" 0 "sudo -n -u stage -H -- /usr/bin/box list" cat "$AS/log"
echo staging >"$AS/shares/stage"
check "box --as: a non-member is refused (exit 2), told which group to join" 2 "shared with the group 'staging'" asbox --as stage list
check "box --as: no share at all says so" 2 "is not a shared tenant on this host" asbox --as other list
check "box --as: a bad tenant name is a usage error" 2 "--as needs a tenant name" asbox --as 'Bad;x' list
check "box --as: never prompts (sudo is always -n)" 1 "" grep -vq -- "sudo -n " "$AS/log"
rm -rf "$AS"
# No writable home (#281, #287): a private, unpredictable INCUS_CONF for the
# run — never a fixed per-uid name a local user could squat or share — and it
# is gone afterwards.
# shellcheck disable=SC2016  # a literal in the target file
check "box: with no writable home, INCUS_CONF is a per-run mktemp dir" 0 "" \
  grep -qF 'mktemp -d "${TMPDIR:-/tmp}/box-incus.XXXXXXXX"' "$BOX"
# shellcheck disable=SC2016  # the $-strings expand in the child shell, by design
check "box: ...and the run leaves nothing behind" 0 "[]" \
  env HOME=/nonexistent TMPDIR="$(mktemp -d)" bash -c '"$1" help >/dev/null; printf "[%s]" "$(ls -A "$TMPDIR")"' _ "$BOX"
# Acting AS a shared tenant (#287, review round): a member reached this through
# sudo, so only the box surface runs — never the incus escape hatch (an editor
# is a host shell as the tenant; file push/pull reads its files), export/import
# or the host verbs.
SA="$(mktemp -d)"; : >"$SA/$(id -un)"
sabox() { env SUDO_USER=boxmember BOX_SHARE_DIR="$SA" "$BOX" "$@"; }
check "--as: a member cannot reach 'box incus' (an editor is a host shell)" 2 "not available to a shared tenant's members" \
  sabox incus work -- config edit {}
check "--as: ...nor export to a host path as the tenant" 2 "not available" sabox export work /tmp/x.tar.gz
check "--as: ...nor import from one" 2 "not available" sabox import /tmp/x.tar.gz
check "--as: ...nor the host verbs" 2 "not available" sabox grant someone
check "--as: the box surface itself still runs (help)" 0 "USAGE" sabox help
check "--as: an ordinary sudo user who is not a shared tenant is untouched" 0 "USAGE" \
  env SUDO_USER=boxmember BOX_SHARE_DIR="$(mktemp -d)" "$BOX" help
rm -rf "$SA"
# The CLI layer (#282, #283): 'box grant'/'box revoke' hand every argument to
# their script verbatim. box's own --memory/--cpu/--force must not be parsed
# out first — the rehearsal on real Incus found 'box grant --memory 3GiB'
# landing with no cap, because box had eaten the flag.
PT="$(mktemp -d)"; mkdir -p "$PT/bin" "$PT/host"; cp "$ROOT/host/disk.sh" "$PT/host/"; cp "$ROOT/bin/box" "$PT/bin/box"; cp "$ROOT/VERSION" "$PT/VERSION"
printf '#!/usr/bin/env bash\necho "SCRIPT-ARGS: $*"\n' >"$PT/host/grant-user.sh"
printf '#!/usr/bin/env bash\necho "SCRIPT-ARGS: $*"\n' >"$PT/host/revoke-user.sh"
check "box grant passes --memory/--cpu/--instances through verbatim (#283)" 0 \
  "SCRIPT-ARGS: --service gig --memory 16GiB --cpu 6 --instances 6 --name x gig" \
  bash "$PT/bin/box" grant --service gig --memory 16GiB --cpu 6 --instances 6 --name x gig
check "box revoke passes --force through verbatim (#285)" 0 "SCRIPT-ARGS: gig --force" \
  bash "$PT/bin/box" revoke gig --force
check "box grant --help is still box's help" 0 "--pool NAME --pool-size SIZE gives the grant" \
  bash "$PT/bin/box" grant --help
rm -rf "$PT"
# check_grant_caps (#283, ruled 2026-11-22: fail loudly): a plain 'box new'
# whose defaults exceed the grant's caps refuses BEFORE minting and names the
# sizes that fit; a resource the caller chose is never second-guessed.
CLFN="$(mktemp)"
awk '/^size_bytes\(\) \{/,/^\}/; /^check_grant_caps\(\) \{/,/^\}/' "$ROOT/host/disk.sh" "$BOX" > "$CLFN"
# shellcheck disable=SC2016  # $-strings expand in the child shell, by design
capcheck() { env "$@" bash -c '
  . "$0"
  usage_error() { echo "box: $*" >&2; exit 2; }
  box_tier() { echo restricted; }
  id() { echo 1500; }
  incus() { case "$*" in
      "project get user-1500 limits.cpu") echo "${CAP_CPU:-}" ;;
      "project get user-1500 limits.memory") echo "${CAP_MEM:-}" ;;
      "project get user-1500 limits.disk") echo "${CAP_DISK:-}" ;;
    esac; }
  T_CPU=2 T_MEMORY=2GiB T_DISK=20GiB name=web
  check_grant_caps
  printf "MINT CPU=%s MEM=%s DISK=%s\n" "$T_CPU" "$T_MEMORY" "$T_DISK"' "$CLFN"; }
check "caps: defaults above the caps refuse (exit 2), naming every one" 2 "your grant caps cpu 1 (default 2), memory 1GiB (default 2GiB), disk 3GiB in total (default root 20GiB)" \
  capcheck CAP_CPU=1 CAP_MEM=1GiB CAP_DISK=3GiB cpu= memory= disk= size=
check "caps: ...and print the line that fits, leaving disk room for images" 2 "box new --name web --cpu 1 --memory 1GiB --disk <less than 3GiB>" \
  capcheck CAP_CPU=1 CAP_MEM=1GiB CAP_DISK=3GiB cpu= memory= disk= size=
check "caps: a disk budget EQUAL to the default root refuses too (images count)" 2 "disk 20GiB in total" \
  capcheck CAP_DISK=20GiB cpu= memory= disk= size=
caps_never_mint() { ! capcheck CAP_CPU=1 cpu= memory= disk= size= 2>&1 | grep -q MINT; }
check "caps: ...and never mint anything adjusted" 0 "" caps_never_mint
check "caps: caps above the defaults pass untouched" 0 "MINT CPU=2 MEM=2GiB DISK=20GiB" \
  capcheck CAP_CPU=8 CAP_MEM=16GiB CAP_DISK=200GiB cpu= memory= disk= size=
check "caps: sizes the caller chose are left for Incus to judge" 0 "MINT CPU=2 MEM=2GiB DISK=20GiB" \
  capcheck CAP_CPU=1 CAP_MEM=1GiB CAP_DISK=3GiB cpu=2 memory=2GiB disk=20GiB size=
check "caps: no caps, no refusal" 0 "MINT CPU=2" capcheck cpu= memory= disk= size=
check "caps: clamping is gone — nothing adjusts a size behind the caller's back" 1 "" grep -q 'clamp_to_grant_caps' "$BOX"
# shellcheck disable=SC2016  # $-strings expand in the child shell, by design
check "new: cmd_new checks the caps after load_seed" 0 "" bash -c '
  awk "/^cmd_new\(\) \{/,/^\}/" "$1" | grep -A1 "^    load_seed$" | grep -q "check_grant_caps"' _ "$BOX"
rm -f "$CLFN"
check "help grant documents --pool and the caps" 0 "--pool NAME --pool-size SIZE gives the grant a storage pool" "$BOX" help grant
rm -rf "$GS"

# --- revoke of a SERVICE grant, driven (#285) --------------------------------
RS="$(mktemp -d)"; mkdir -p "$RS/bin" "$RS/state"; : >"$RS/socket"
export BOX_USER_SOCKET="$RS/socket" BOX_USER_LIST="$RS/users.acl"
rs_stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$RS/bin/$1"; chmod +x "$RS/bin/$1"; }
# shellcheck disable=SC2016  # stub bodies expand when they run
{
rs_stub id 'case "$*" in "-u") echo 0 ;; "-u svc") echo 1500 ;; "-nG svc") echo svc ;; *) exit 2 ;; esac'
rs_stub getent '[ "$2" = svc ]'
rs_stub setfacl 'echo "closed" >>"$RS/log"'
rs_stub pgrep '[ -e "$RS/state/alive" ]'
rs_stub systemctl 'echo "systemctl $*" >>"$RS/log"'
rs_stub ps 'cat "$RS/state/units" 2>/dev/null; exit 0'
rs_stub incus '[ -z "${LABLOG:-}" ] || echo "${INCUS_REMOTE:-} ${INCUS_PROJECT:-}" >> "$LABLOG"
st="$RS/state"; log() { echo "incus $*" >>"$RS/log"; }
p=""; if [ "$1" = --project ]; then p="$2"; shift 2; fi
# state/hang never answers; state/dies holds a call, and from it on none is answered.
[ ! -e "$st/hang" ] || exec /usr/bin/sleep 5
[ ! -e "$st/dies" ] || [ "$*" != "$(cat "$st/dies")" ] || : >"$st/down"
[ ! -e "$st/down" ] || { echo "Error: connection refused" >&2; exit 1; }
[ -z "${DISK_GRANTS:-}" ] || . "$DISK_STUB"
case "$*" in
  "project list -f csv -c n") echo "default (current)"; [ -e "$st/project-gone" ] || echo user-1500; echo user-1600 ;;
  "query /1.0/projects?recursion=1") printf "[\n\t{\n\t\t\"name\": \"default\"\n\t},\n\t{\n\t\t\"config\": {\n\t\t\t\"limits.disk.pool.gig\": \"0\"\n\t\t},\n\t\t\"name\": \"%s\"\n\t}\n]\n" "$(cat "$st/other" 2>/dev/null || echo user-1600)" ;;
  "query /1.0/storage-pools?recursion=1") printf "[\n\t{\n\t\t\"name\": \"big, slow\"\n\t}"
    [ -e "$st/pool-gone" ] || printf ",\n\t{\n\t\t\"config\": {\n\t\t\t\"user.box.grant\": \"%s\"\n\t\t},\n\t\t\"name\": \"gig\"\n\t}" "$(cat "$st/pool-owner" 2>/dev/null)"; printf "\n]\n" ;;
  "project unset "*" limits.disk.pool.gig") log "$*" ;;
  "network list -f csv") echo "eth0,physical,NO,,,,0,"; [ ! -e "$st/bridge" ] || echo "incusbr-1500,bridge,YES,,,,0,CREATED" ;;
  "project get user-1500 user.box.service") cat "$st/service" 2>/dev/null; exit 0 ;;
  "project get user-1500 user.box.pool") cat "$st/pool" 2>/dev/null; exit 0 ;;
  "storage get gig user.box.grant") cat "$st/pool-owner" 2>/dev/null; exit 0 ;;
  "storage show gig") printf "name: gig\nused_by:\n  - /1.0/instances/r1?project=user-1500\n%s\nstatus: Created\n" "$(cat "$st/foreign" 2>/dev/null)" ;;
  "storage delete gig") log "$*"; : >"$st/pool-gone" ;;
  "list --format csv --columns n") echo r1 ;;
  "storage volume delete "*) log "--project $p $*" ;;
  "query --wait -X DELETE /1.0/projects/user-1500?force=1") log "$*"; : >"$st/project-gone" ;;
  "network delete "*) exit 1 ;;
  "config trust list --format csv --columns nf") [ ! -e "$st/cert" ] || printf "other,ff00\nincus-user-1500,ab12\n" ;;
  "query -X PATCH "*) log "$*" ;;
  *) echo "STUB: unexpected incus ${p:+--project $p }$*" >&2; exit 3 ;;
esac'
}
# shellcheck disable=SC2016  # expands in the child shell or stub
rs_stub timeout 'shift 4; exec /usr/bin/timeout 1 "$@"'   # a hang ends soon here
rs_reset() { rm -rf "$RS/state" "$RS/log"; mkdir -p "$RS/state"; : >"$RS/log"; echo true >"$RS/state/service"; echo gig >"$RS/state/pool"; echo svc >"$RS/state/pool-owner"; printf 'u:15:rw\nu:1500:rw\n' >"$BOX_USER_LIST"; }
rs_revoke() { env PATH="$RS/bin:$PATH" RS="$RS" BOX_YES=1 bash "$ROOT/host/revoke-user.sh" "$@"; }
rs_log() { cat "$RS/log"; }
only_15() { [ "$(cat "$BOX_USER_LIST")" = u:15:rw ]; }

# ^C (#312): a signal to the whole group, as a terminal sends it, during a call
# that takes it for itself and exits 1, as Incus's client does for some. The
# script has to end there, and to start nothing more.
INTSHIM="$(mktemp -d)"
cat > "$INTSHIM/incus" <<'SHIM'
#!/bin/bash
"$INT_NEXT/incus" "$@"; rc=$?
case "$*" in *"$INT_AT"*) trap 'kill $!; exit 1' INT; /bin/sleep 30 & echo "$*" >> "$INT_LOG"; wait ;; *) [ ! -s "$INT_LOG" ] || echo "$*" >> "$INT_LOG" ;; esac
exit "$rc"
SHIM
sed 's|"$INT_NEXT/incus"|"$INT_NEXT/${0##*/}"|; s|case "$\*"|case "${0##*/} $*"|' "$INTSHIM/incus" > "$INTSHIM/systemctl"; cp "$INTSHIM/systemctl" "$INTSHIM/ufw"
printf '#!/bin/sh\nexec /usr/bin/timeout "$@"\n' > "$INTSHIM/timeout"
chmod +x "$INTSHIM"/*
int_at() {   # int_at <the call> <dir of the next incus> <command...>: how it ended, and the calls from there on
  local rc=0 p i; export INT_AT="$1" INT_NEXT="$2" INT_LOG="$INTSHIM/log"; shift 2; : > "$INT_LOG"
  env --default-signal=INT setsid "$@" </dev/null >/dev/null 2>&1 & p=$!
  for i in {1..300}; do [ ! -s "$INT_LOG" ] || break; /bin/sleep 0.1; done
  kill -INT -- "-$p"
  wait "$p" || rc=$?
  echo "exit $rc, calls: $(wc -l < "$INT_LOG")"
}
rs_reset
check "revoke --purge: ^C ends it at the first delete (#312)" 0 "exit 130, calls: 1" \
  int_at "-X DELETE" "$RS/bin" env PATH="$INTSHIM:$RS/bin:$PATH" RS="$RS" BOX_YES=1 bash "$ROOT/host/revoke-user.sh" svc --purge
rs_reset
check "revoke --purge: with another default remote, deletes on this host (#312)" 0 "" here_only rs_revoke svc --purge
rs_reset; printf 'garm.service\nuser@1500.service\n' >"$RS/state/units"
check "revoke: refuses a service whose unit still runs, naming it" 1 "garm.service" rs_revoke svc
check "revoke: the refusal says to stop it first" 1 "stop them first, so it drains" rs_revoke svc
# shellcheck disable=SC2016  # the $-strings expand in the child shell, by design
check "revoke: the user's own systemd manager is not the service" 1 "" bash -c 'env PATH="'"$RS"'/bin:$PATH" RS="'"$RS"'" bash "'"$ROOT"'/host/revoke-user.sh" svc 2>&1 | grep -q "  user@"'
check "revoke: the running-unit refusal comes first, even with --purge --purge-pool" 1 "garm.service" rs_revoke svc --purge --purge-pool
check "revoke: --force revokes anyway, loudly" 0 "WARNING: --force" rs_revoke svc --force
rs_reset
check "revoke --purge: an extra disk is named before (#340)" 0 "this deletes the disk data too: 7.0 GiB, on pool default" \
  env DISK_GRANTS="user-1500=30" DISK_USER="user-1500=30" DISK_BOXES= DISK_VOLS="default/data=7" bash -c "$(declare -f rs_revoke); RS='$RS' ROOT='$ROOT'; rs_revoke svc --purge"
rs_reset
check "revoke --purge: ...whose name does nothing to the terminal (#332)" 0 "the disk d??2J too" \
  env DISK_GRANTS="user-1500=30" DISK_USER="user-1500=30" DISK_BOXES= DISK_VOLS=$'default/d\302\2332J=7' bash -c "$(declare -f rs_revoke); RS='$RS' ROOT='$ROOT'; rs_revoke svc --purge"
rs_reset
check "revoke --purge: names what goes, and keeps the pool" 0 "deleting user-1500 and all that is in it, with the boxes r1" rs_revoke svc --purge
# One by one a delete stops at what a granted user can make: a box with delete
# protection, a bucket, a volume 'a,b', one that the default profile has (#332).
check "revoke --purge: Incus deletes the project with all in it, whatever its user made (#332)" 0 "closed,incus query --wait -X DELETE /1.0/projects/user-1500?force=1" \
  paste -sd, "$RS/log"
check "revoke --purge: the pool survives a plain purge" 1 "" grep -q "storage delete gig" "$RS/log"
rs_reset
check "revoke --purge --purge-pool deletes the grant pool" 0 "purge: grant pool gig removed" rs_revoke svc --purge --purge-pool
# shellcheck disable=SC2016  # expands in the child shell
check "revoke --purge-pool: ...after every limit on it, which would block those projects (#317)" 0 "incus project unset user-1600 limits.disk.pool.gig incus storage delete gig" \
  bash -c 'grep -E "project unset|storage delete" "$1" | paste -sd" "' _ "$RS/log"
rs_reset; echo 'lab,x' >"$RS/state/other"; rs_revoke svc --purge --purge-pool >/dev/null 2>&1
check "revoke --purge-pool: ...also in a project with a comma in its name (#332)" 0 "incus project unset lab,x limits.disk.pool.gig" rs_log
# Under the lock of the box commands: one of them sets the limit of the default project anew.
rs_locked() {
  local rc=0; rs_reset; exec 7<"$BOX_DISK_LOCK"; flock 7
  # shellcheck disable=SC2030
  timeout 6 env PATH="$RS/bin:$PATH" RS="$RS" BOX_YES=1 bash "$ROOT/host/revoke-user.sh" svc --purge --purge-pool </dev/null 7<&- || rc=$?
  exec 7<&-; ! grep -E "project unset|storage delete" "$RS/log" || return 1; return "$rc"
}
check "revoke --purge-pool: ...and not while a box command sets one (#348)" 124 "waiting for another box command" rs_locked
rs_reset; printf '  - /1.0/images/abc123\n  - /1.0/images/abc123?project=user-1002\n' >"$RS/state/foreign"
check "revoke --purge-pool: image caches on the pool are not 'foreign' (rehearsal finding)" 0 "purge: grant pool gig removed" \
  rs_revoke svc --purge --purge-pool
check "revoke --purge-pool: ...the image cache volume is dropped before the pool" 0 "storage volume delete gig image/abc123" rs_log
rs_reset; echo "  - /1.0/instances/other?project=user-1600" >"$RS/state/foreign"
check "revoke --purge-pool: refused while the pool is shared, before anything is purged" 1 "used outside user-1500" rs_revoke svc --purge --purge-pool
check "revoke --purge-pool: the refusal deleted nothing" 1 "" grep -q "delete" "$RS/log"
rs_reset; echo other >"$RS/state/pool-owner"
check "revoke --purge-pool: someone else's pool is never deleted" 1 "is not svc's grant pool" rs_revoke svc --purge --purge-pool
# A PERSON's grant can own a pool too (#282): --purge-pool works for it (#285).
rs_reset; : >"$RS/state/service"
check "revoke --purge-pool works for a person's pooled grant too" 0 "purge: grant pool gig removed" rs_revoke svc --purge --purge-pool
# The pool is found by its own marker, so a purge that lost the project and
# then failed on the pool can be finished by a re-run.
rs_reset; : >"$RS/state/project-gone"; : >"$RS/state/pool"
check "revoke: a re-run after the project is gone still finds and removes the grant pool" 0 "purge: grant pool gig removed" rs_revoke svc --purge --purge-pool
# What Incus does not say is not a "no" (#312): a purge said that all was gone,
# with an Incus that was down and all of it still there.
for k in down hang; do
  rs_reset; : >"$RS/state/$k"; printf 'garm.service\n' >"$RS/state/units"
  check "revoke --purge: an Incus that does not answer ends it: $k (#312)" 1 "Nothing was purged" rs_revoke svc --purge
  check "revoke --purge: ...before anything is changed: $k (#312)" 1 "" grep . "$RS/log"
  check "revoke: ...without --purge the access still ends: $k (#312)" 0 "revoked: svc no longer has" rs_revoke svc
  check "revoke: ...really, and nobody else's: $k (#312, #354)" 0 "" only_15
  check "revoke: ...at the socket: $k (#354)" 0 "closed" rs_log
  check "revoke: ...and what was not looked at is said: $k (#312)" 0 "did not look whether svc is a service" rs_revoke svc
done
rs_dies() { rs_reset; echo "$1" >"$RS/state/dies"; rs_revoke svc --purge --purge-pool; }
for k in "project get user-1500 user.box.service" "project get user-1500 user.box.pool" "storage get gig user.box.grant" "storage show gig"; do
  check "revoke --purge: an Incus that stops at '$k' (#312)" 1 "Nothing was purged" rs_dies "$k"
  check "revoke --purge: ...with nothing changed: '$k' (#312)" 1 "" grep . "$RS/log"
done
for k in "list --format csv --columns n" "query --wait -X DELETE /1.0/projects/user-1500?force=1" "storage delete gig" "config trust list --format csv --columns nf" "network list -f csv"; do
  check "revoke --purge: an Incus that stops at '$k' is not a purge (#312)" 1 "NOT complete: run the same command again" rs_dies "$k"
  rm "$RS/state/down" "$RS/state/dies"
  check "revoke --purge: ...and the second run gets to the end: '$k' (#312)" 0 "everything the tier created is gone" rs_revoke svc --purge --purge-pool
done
rs_reset; : >"$RS/state/bridge"
check "revoke --purge: a bridge that stays is named (#312)" 1 "still present: incusbr-1500" rs_revoke svc --purge
check "revoke --purge: ...and --force is no error in a second run (#312)" 1 "still present: incusbr-1500" rs_revoke svc --purge --force
check "revoke: --purge-pool without --purge is a usage error" 2 "--purge-pool goes with --purge" rs_revoke svc --purge-pool
rs_reset; mkdir -p "$RS/sudoers.d" "$RS/shares"; echo rule >"$RS/sudoers.d/box-share-svc"; echo staging >"$RS/shares/svc"
check "revoke: a shared tenant's sudoers rule and record go with the revoke (#287)" 0 "share: removed" \
  env BOX_SUDOERS_D="$RS/sudoers.d" BOX_SHARE_DIR="$RS/shares" PATH="$RS/bin:$PATH" RS="$RS" bash "$ROOT/host/revoke-user.sh" svc
check "revoke: ...the rule file is gone" 1 "" test -e "$RS/sudoers.d/box-share-svc"
rs_reset; : >"$RS/state/cert"; : >"$RS/state/alive"
check "revoke: a command that runs in a box is said to go on (#354)" 0 "goes on until it ends" rs_revoke svc
check "revoke: the socket is closed to them, and to nobody else (#354)" 0 "" only_15
check "revoke: ...and their certificate opens nothing for a connection from before (#354)" 0 'closed,incus query -X PATCH /1.0/certificates/ab12 -d {"projects": []}' paste -sd, "$RS/log"
rs_stub setfacl 'exit 1'; rs_reset
check "revoke: a socket that does not close is no revoke (#354)" 1 "svc still has access. Nothing was changed" rs_revoke svc --purge
check "revoke: ...and nothing is deleted (#354)" 1 "" grep . "$RS/log"
check "revoke: ...nor is the list changed (#354)" 0 "u:1500:rw" cat "$BOX_USER_LIST"
# shellcheck disable=SC2016  # expands in the child shell or stub
rs_stub setfacl 'case "$*" in *-M*) exit 1 ;; esac; echo "setfacl $*" >>"$RS/log"'; rs_reset; echo 'u:rubbish' >>"$BOX_USER_LIST"
check "revoke: works with a list that setfacl does not take (#354)" 0 "revoked: svc" rs_revoke svc
check "revoke: ...the user goes off the socket by themselves (#354)" 0 "setfacl -x u:1500 $BOX_USER_SOCKET" rs_log
rs_reset; rm "$BOX_USER_LIST"; mkdir "$BOX_USER_LIST"
check "revoke: a list that cannot be written is said, with what holds (#354)" 1 "closed to svc now, but $BOX_USER_LIST could not be written" rs_revoke svc
rmdir "$BOX_USER_LIST"; rs_reset
check "revoke: the way back for a service has --service (#354)" 0 "'box grant --service svc' restores access" rs_revoke svc
# shellcheck disable=SC2016  # expands in the child shell or stub
rs_stub setfacl 'echo "closed" >>"$RS/log"'
rs_reset; mkdir "$RS/sudoers.d/box-share-svc"; echo staging >"$RS/shares/svc"   # a rule that rm refuses
check "revoke: a share rule that cannot be removed fails the revoke (#318)" 1 "" \
  env BOX_SUDOERS_D="$RS/sudoers.d" BOX_SHARE_DIR="$RS/shares" PATH="$RS/bin:$PATH" RS="$RS" bash "$ROOT/host/revoke-user.sh" svc
check "revoke: ...and keeps the record, so that the next one tries again (#318)" 0 "staging" cat "$RS/shares/svc"
rs_reset; : >"$RS/state/service"; : >"$RS/state/pool"
check "revoke: --force on a person's grant is refused" 2 "for service grants" rs_revoke svc --force
printf 'something.service\n' >"$RS/state/units"
check "revoke: a person's grant ignores running units (unchanged)" 0 "revoked: svc no longer has the restricted tier" rs_revoke svc
rm -rf "$RS"
export BOX_USER_SOCKET=/nonexistent/socket; unset BOX_USER_LIST
check "revoke --purge: restarts incus-user after removing a uid's state (it caches it; rehearsal finding)" 0 "" \
  grep -qF 'systemctl stop incus-user.service' "$ROOT/host/revoke-user.sh"
check "revoke --purge: ...the service, never the socket" 1 "" grep -qF 'stop incus-user.socket' "$ROOT/host/revoke-user.sh"
check "revoke: the purge asserts the certificate's absence too" 0 "" \
  bash -c 'awk "/Assert absence/,0" "'"$ROOT"'/host/revoke-user.sh" | grep -q "config trust list"'
# The scoped guarantee (raw --network boxnet) is measured, not prose:
check "rehearsal: measures the raw boxnet attach (criterion m)" 0 "" \
  grep -qF -- '--network boxnet' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "rehearsal: injects grant failures (criterion n)" 0 "" \
  grep -qF 'grant-user.sh" "$U3"' "$ROOT/drill/multiuser.sh"
# Criterion o is the real-Incus half of #101: the shim cannot model an EACCES
# on the user socket, so the admin-only grant is measured where the socket is
# a real one. Pinned so it cannot quietly leave the rehearsal.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "rehearsal: grants an incus-admin-ONLY member on real Incus (criterion o)" 0 "" \
  grep -qF 'usermod -aG incus-admin "$U5"' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # ditto
check "rehearsal: ...and opens the user socket as them, not just the daemon" 0 "" \
  grep -qF 'INCUS_SOCKET="$sock"' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "revoke: purge removes the trust-store certificate" 0 "" \
  grep -qF 'config trust remove' "$ROOT/host/revoke-user.sh"

# ---------------------------------------------------------------------------
# #99: an incus-admin member is PROVISIONED, not refused. The distinction the
# old refusal missed is permission (theirs already, and
# stronger) versus provisioning (the user-<uid> project, the boxnet narrowing,
# snapshots, backups, the box-profile profile — theirs not at all). Grepping the
# new prose would prove only that the prose exists, so both tier scripts are
# DRIVEN end to end under shims, the same seam setup-host is driven through:
# every incus and root call is logged, and the assertions are made against
# those logs — what the run did, not what the source says it would do.
# ---------------------------------------------------------------------------
GSHIM="$(mktemp -d)"; W99="$(mktemp -d)"
cat > "$GSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the driven grant/revoke: logs every call, answers the
# existence probes from FAKE_*, and models the two state changes the scripts
# depend on — the project appearing after the incus-user touch, and
# disappearing after a purge deletes it.
[ -n "${FAKE_INCUS_LOG:-}" ] && printf 'incus %s\n' "$*" >> "$FAKE_INCUS_LOG"
case "$*" in *"profile edit"*) cat >/dev/null ;; esac
case "$*" in
  "network show boxnet")  [ -n "${FAKE_HAVE_BOXNET:-}" ] || { echo "Error: daemon is down" >&2; exit 1; } ;;
  "project list -f csv -c n")
    echo "default (current)"; [ -e "$FAKE_STATE/deleted" ] || [ -z "${FAKE_HAVE_PROJECT:-}" ] || echo user-1000 ;;
  "project show "*)
    [ -e "$FAKE_STATE/deleted" ] && exit 1
    if [ -n "${FAKE_PROJECT_LAZY:-}" ]; then
      # Lazy creation: absent on the first look, present afterwards — i.e.
      # the touch worked. n counts the looks this run has taken.
      n=0; [ -e "$FAKE_STATE/looks" ] && n="$(cat "$FAKE_STATE/looks")"
      printf '%s\n' "$((n + 1))" > "$FAKE_STATE/looks"
      [ "$n" -ge 1 ] || exit 1
    else
      [ -n "${FAKE_HAVE_PROJECT:-}" ] || exit 1
    fi ;;
  "query --wait -X DELETE "*) : > "$FAKE_STATE/deleted" ;;
  *"restricted.networks.access"*)
    [ -z "${FAKE_FAIL_NARROW:-}" ] || { echo 'Instance "old" is on incusbr-1000' >&2; exit 1; } ;;
  *"network show "*) exit 1 ;;   # the private bridge: never there in these runs
esac
exit 0
SHIM
cat > "$GSHIM/root" <<'SHIM'
#!/bin/sh
echo "$*" >> "$FAKE_ROOT_LOG"
SHIM
chmod +x "$GSHIM/root"; root_cmds "$GSHIM" setfacl setpriv
printf '#!/usr/bin/env bash\nexit 0\n'                > "$GSHIM/getent"
printf '#!/usr/bin/env bash\nexit 0\n'                > "$GSHIM/systemctl"
printf '#!/usr/bin/env bash\nexit 1\n'                > "$GSHIM/pgrep"
chmod +x "$GSHIM/incus" "$GSHIM/getent" "$GSHIM/systemctl" "$GSHIM/pgrep"

mkdir -p "$W99/incusdir"; : > "$W99/incusdir/unix.socket.user"

rungrant() { # rungrant <groups> <state-dir> [VAR=val ...] — the real grant, shimmed
  local groups="$1" state="$2"; shift 2
  mkdir -p "$state"
  env FAKE_UID=0 FAKE_ID=1000 FAKE_GROUPS="$groups" FAKE_STATE="$state" \
      FAKE_HAVE_BOXNET=1 FAKE_PROJECT_LAZY=1 BOX_USER_SOCKET="$W99/incusdir/unix.socket.user" BOX_USER_LIST="$state/users.acl" \
      FAKE_INCUS_LOG="$state/incus.log" FAKE_ROOT_LOG="$state/root.log" \
      PATH="$GSHIM:$SHIMDIR:$PATH" "$@" bash "$ROOT/host/grant-user.sh" --disk 200GiB dev1
}

check "grant: says why Incus does not show boxnet (#312)" 1 "Error: daemon is down" rungrant "users incus-admin" "$W99/down" FAKE_HAVE_BOXNET=
# --- the admin member: full convergence, no group change, honest caveat -----
A="$W99/admin"
check "grant: an incus-admin member CONVERGES (exit 0, no refusal)" 0 "granted:" \
  rungrant "users incus-admin" "$A"
check "grant: ...the caveat calls it a default placement, not a confinement" 0 "DEFAULT PLACEMENT" \
  rungrant "users incus-admin" "$W99/a3"
check "grant: ...and names the group that has to go for it to bind" 0 "gpasswd -d dev1 incus-admin" \
  rungrant "users incus-admin" "$W99/a4"
# The logs: what the run actually did to the machine.
# Without it their own client takes EACCES the day incus-admin goes (#101).
check "grant: the user socket opens to the admin member too (#101, #354)" 0 "u:1000:rw" cat "$A/users.acl"
check "grant: their project is still narrowed to boxnet" 0 "" \
  grep -qF 'project set user-1000 restricted.networks.access=boxnet' "$A/incus.log"
check "grant: their project still gets snapshots" 0 "" \
  grep -qF 'project set user-1000 restricted.snapshots=allow' "$A/incus.log"
check "grant: their project still gets backups" 0 "" \
  grep -qF 'project set user-1000 restricted.backups=allow' "$A/incus.log"
check "grant: their project may attach no graphics card (#346)" 0 "" \
  grep -qF 'project set user-1000 restricted.devices.gpu=block' "$A/incus.log"
check "grant: box-profile is still installed INTO their project" 0 "" \
  grep -qF -- '--project user-1000 profile edit box-profile' "$A/incus.log"
# The socket pin (#99's teeth): incus's client takes the DAEMON socket when it
# is writable, and only falls back to unix.socket.user when it is not — so for
# an incus-admin member an unpinned touch never reaches incus-user at all, and
# the project it was supposed to create never appears.
check "grant: the touch is pinned at incus-user's socket (the admin socket would win)" 0 "" \
  grep -qF "INCUS_SOCKET=$W99/incusdir/unix.socket.user" "$A/root.log"
check "grant: the user-side proof names their project (an unqualified show proves nothing)" 0 "" \
  grep -qF -- '--project user-1000 profile show box-profile' "$A/root.log"

# --- the restricted user ----------------------------------------------------
R="$W99/restricted"
check "grant: a plain user may open the socket, without a new login (#354)" 0 "It counts at once" \
  rungrant "users" "$R"
check "grant: ...really (#354)" 0 "u:1000:rw" cat "$R/users.acl"

# --- the failure path: the access comes last, so there is nothing to take back --
F="$W99/failed"
check "grant: a failed grant for an admin member exits 1" 1 "FAILED" \
  rungrant "users incus-admin" "$F" FAKE_FAIL_NARROW=1
check "grant: ...and says what they keep all the same" 1 "keeps full access through that:  gpasswd -d dev1 incus-admin" \
  rungrant "users incus-admin" "$W99/f2" FAKE_FAIL_NARROW=1
check "grant: ...and the socket stays closed (#350)" 1 "" test -s "$F/users.acl"
mkdir "$W99/f3"; echo u:1000:rw > "$W99/f3/users.acl"
check "grant: the access of an earlier grant stays when a new one fails, and is named" 1 "still holding the access of an earlier grant" \
  rungrant "users" "$W99/f3" FAKE_FAIL_NARROW=1
check "grant: ...really" 0 "u:1000:rw" cat "$W99/f3/users.acl"

# --- revoke, the mirror: it cannot take what it never gave ------------------
# BOX_YES=1 throughout: --purge is destructive and refuses without a terminal
# to confirm on, and this suite has none. It changes nothing for a bare revoke.
runrevoke() { # runrevoke <granted|not> <state-dir> [script args...]: of an admin member
  local groups="users incus-admin" granted="$1" state="$2"; shift 2
  mkdir -p "$state"; : > "$state/users.acl"; [ "$granted" = not ] || echo u:1000:rw > "$state/users.acl"
  env FAKE_UID=0 FAKE_ID=1000 FAKE_GROUPS="$groups" FAKE_STATE="$state" BOX_YES=1 \
      BOX_USER_SOCKET="$W99/incusdir/unix.socket.user" BOX_USER_LIST="$state/users.acl" \
      FAKE_HAVE_PROJECT=1 FAKE_INCUS_LOG="$state/incus.log" FAKE_ROOT_LOG="$state/root.log" \
      PATH="$GSHIM:$SHIMDIR:$PATH" bash "$ROOT/host/revoke-user.sh" dev1 "$@"
}
# A granted admin member has access to take back, and the result is still no lockout:
# 'incus-admin' holds the daemon and is not this script's to remove.
GRANTED=granted
V="$W99/revoke"
check "revoke: a bare revoke of a granted admin member is 'partial', not 'revoked'" 0 "partial:" \
  runrevoke "$GRANTED" "$V"
check "revoke: ...and refuses to call it a lockout" 0 "is NOT locked out" \
  runrevoke "$GRANTED" "$W99/v2"
check "revoke: ...naming the group that would actually lock them out" 0 "gpasswd -d dev1 incus-admin" \
  runrevoke "$GRANTED" "$W99/v3"
check "revoke: ...having closed the socket to them (#354)" 1 "" test -s "$V/users.acl"
# An admin member who was never granted: nothing to take, and it still says so
# rather than reporting a revocation it did not perform.
N="$W99/revoke-ungranted"
check "revoke: an UNgranted admin member is still a named no-op" 0 "no-op:" \
  runrevoke not "$N"
check "revoke: ...saying their access is incus-admin's" 0 "keeps FULL access" \
  runrevoke not "$W99/n2"
P="$W99/purge"
check "revoke --purge: still unmakes the provisioning" 0 "purged:" \
  runrevoke "$GRANTED" "$P" --purge
check "revoke --purge: ...and refuses to call an admin member 'out'" 0 "is NOT out" \
  runrevoke "$GRANTED" "$W99/p2" --purge
check "revoke --purge: ...the project really was deleted (the log, not the summary)" 0 "" \
  grep -qF -- '-X DELETE /1.0/projects/user-1000?force=1' "$P/incus.log"
rm -rf "$GSHIM" "$W99"
# dnsmasq-base (#280): Incus needs it to serve boxnet. nftables: the firewall (#327).
for p in dnsmasq-base nftables acl 'incus (>= 7.0)' 'incus (<< 7.1~)'; do
  check "package: brings $p (#280, #332)" 0 "" grep -qxF "$p" <(sed -n 's/^Depends: //p' "$ROOT/deb/DEBIAN/control" | sed 's/, /\n/g')
done
check "setup-host: enables incus-user.socket for the tier" 0 "" \
  grep -qF 'incus-user.socket' "$ROOT/host/setup-host.sh"
check "doctor: honors BOX_TIER" 0 "" \
  grep -qF 'BOX_TIER' "$ROOT/drill/doctor.sh"
check "box exports BOX_TIER to the doctor" 0 "" \
  grep -qF 'export BOX_TIER' "$ROOT/bin/box"
# 'box restore' must speak incus 6 ('snapshot restore'); bare 'incus restore'
# does not exist and the verb was broken for everyone until #74's rehearsal hit it.
check "restore: dispatches 'incus snapshot restore'" 0 "" \
  grep -qF '^incus:snapshot restore^' "$ROOT/bin/box"

# ---------------------------------------------------------------------------
# The confirm gate (#105) — DRIVEN, not grepped.
#
# Until #105 the only coverage restore had was the two argument-validation
# checks above: neither ever reached dispatch, so the verb spent four releases
# handing a running box straight to 'incus snapshot restore' with no prompt
# and no --force, and nothing in this suite could have noticed. Both halves of
# the gate are now exercised against a fake incus that logs what it was asked
# to do — refusing must leave the log EMPTY (an assertion about an absence is
# the only way to prove a gate held), and --force must produce the restore.
#
# Stdin is closed on every run on purpose: confirm() branches on '[ -t 0 ]',
# and a suite run from a terminal would otherwise inherit one and sit there
# waiting for a human to type 'y'.
# ---------------------------------------------------------------------------
CSHIM="$(mktemp -d)"; CWORK="$(mktemp -d)"
cat > "$CSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the destructive-path drive. Logs every call, and answers the
# one probe resolve_box makes so a box called 'work' exists and is ours.
[ -n "${FAKE_INCUS_LOG:-}" ] && printf 'incus %s\n' "$*" >> "$FAKE_INCUS_LOG"
case "$*" in
  "config get "*" user.box.unfinished") echo "${FAKE_MARK:-}"; exit 0 ;;
  "config get work user.box"|"config get --expanded work user.box") echo 1 ;;
  "--debug monitor "*) echo "Connected to the websocket"; exec /bin/sleep 30 ;;
  "list "*"--columns s,user.box,user.box.id") echo RUNNING,1, ;;
  "list ^work\$ --format csv --columns n,volatile.uuid") echo work,u-1 ;;
  "exec work -- bash -l")
    if [ "${FAKE_ROOT_STOPPED:-0}" = 1 ]; then
      echo "Error: Instance is not running" >&2
      exit 1
    fi ;;
  # The guest's passwd for the entry model (#291): FAKE_GUEST_USERS is a
  # space-separated list of regular users the box "has".
  "exec work -- getent passwd")
    uid=1000; for u in ${FAKE_GUEST_USERS:-}; do echo "$u:x:$uid:$uid::/home/$u:/bin/bash"; uid=$((uid+1)); done
    echo "root:x:0:0:root:/root:/bin/bash" ;;
  "exec work -- getent passwd "*)
    [ -z "${FAKE_EXEC_DOWN:-}" ] || { echo "Error: Instance is not running" >&2; exit 1; }
    want="${*: -1}"; for u in ${FAKE_GUEST_USERS:-}; do [ "$u" = "$want" ] && { echo "$u:x:1000:1000::/home/$u:/bin/bash"; exit 0; }; done; exit 2 ;;
  "config get "*)             exit 1 ;;
esac
exit 0
SHIM
chmod +x "$CSHIM/incus"

runbox() {  # runbox <logfile> <args...> — the real box, shimmed, no TTY
  local log="$1" rc; shift
  : > "$log"
  # Output is kept in <log>.out as well as replayed, so a check can assert on
  # what the run PRINTED after the fact — check() swallows the output of a run
  # it passes, and the "the prompt does not say 'delete'" assertion is exactly
  # that: a claim about text from a run that already passed on its exit code.
  env FAKE_INCUS_LOG="$log" PATH="$CSHIM:$PATH" "$BOX" "$@" </dev/null >"$log.out" 2>&1
  rc=$?
  cat "$log.out"
  return "$rc"
}

# --- root: a named host-authorized path that never depends on guest sudo ----
ROOTLOG="$CWORK/root.log"
check "root: help explains Incus-socket authorization" 0 "Authorization comes from the host's" \
  "$BOX" help root
check "root: help says guest sudo is not required" 0 "does not use or require sudo" \
  "$BOX" help root
check "root: dispatches a root login shell" 0 "" runbox "$ROOTLOG" root work
check "root: reaches Incus directly as root, without guest sudo" 0 "" \
  grep -qFx 'incus exec work -- bash -l' "$ROOTLOG"
check "root: a nonexistent box fails through the shared box guard" 1 "no such box" \
  runbox "$CWORK/root-missing.log" root missing
root_stopped() { FAKE_ROOT_STOPPED=1 runbox "$CWORK/root-stopped.log" root work; }
check "root: a stopped box preserves Incus's failure" 1 "Instance is not running" \
  root_stopped
# The entry model (#291, amended 2026-11-22): root by default, --user opt-in
# and refusing, never a fallback; a hint when exactly one regular user exists.
SHLOG="$CWORK/shell.log"
check "shell: enters as root by default (#291)" 0 "" runbox "$SHLOG" shell work
check "shell: ...as a root login shell, no sudo" 0 "" grep -qFx 'incus exec work -- bash -l' "$SHLOG"
check "shell: ...and no guest sudo at all" 1 "" grep -q 'sudo' "$SHLOG"
shell_one_user() { FAKE_GUEST_USERS=claude runbox "$SHLOG" shell work; }
check "shell: with exactly one regular user, a hint names it — never a switch" 0 \
  "entering as root; this box has user claude (--user claude)" shell_one_user
check "shell: ...and it still entered as root" 0 "" grep -qFx 'incus exec work -- bash -l' "$SHLOG"
shell_two_users_no_hint() { ! FAKE_GUEST_USERS="claude ops" runbox "$SHLOG" shell work | grep -q "entering as root"; }
check "shell: two regular users, no hint" 0 "" shell_two_users_no_hint
shell_as_claude() { FAKE_GUEST_USERS=claude runbox "$SHLOG" shell --user claude work; }
check "shell --user claude enters as claude" 0 "" shell_as_claude
check "shell --user: ...through a login shell as that user, via runuser (no guest sudo needed)" 0 "" grep -qFx 'incus exec work -- runuser -l claude' "$SHLOG"
shell_as_ghost() { FAKE_GUEST_USERS="claude ops" runbox "$SHLOG" shell --user ghost work; }
check "shell --user ghost refuses (exit 2), naming who exists" 2 "no user 'ghost' in work — it has: claude ops" shell_as_ghost
check "shell --user ghost: ...and never fell back to root" 1 "" grep -q 'bash -l' "$SHLOG"
shell_as_ghost_empty() { runbox "$SHLOG" shell --user ghost work; }
check "shell --user on a root-only box says box creates no users" 2 "it has no users but root" shell_as_ghost_empty
exec_as_ghost() { runbox "$SHLOG" exec --user ghost work -- id -u; }
check "exec --user ghost refuses too, never running as root" 2 "no user 'ghost' in work" exec_as_ghost
check "exec --user ghost: ...nothing ran" 1 "" grep -q 'bash -lc' "$SHLOG"
exec_root() { runbox "$SHLOG" exec work -- id -u; }
check "exec runs as root by default (#291)" 0 "" exec_root
check "exec: ...with no sudo in the way" 0 "" grep -qF 'incus exec work -- bash -lc cd ~ && exec "$@" _ id -u' "$SHLOG"
shell_zero_users_no_hint() { ! runbox "$SHLOG" shell work | grep -q "entering as root"; }
check "shell: a root-only box prints no hint" 0 "" shell_zero_users_no_hint
user_down() { FAKE_EXEC_DOWN=1 runbox "$SHLOG" shell --user claude work; }
# The real require_guest_user's passwd parse: shell field, empty field, nologin.
RGFN="$(mktemp)"; awk '/^require_guest_user\(\) \{/,/^\}/; /^box_regular_users\(\) \{/,/^\}/' "$BOX" > "$RGFN"
# shellcheck disable=SC2016  # expands in the child shell
rgshell() { PWLINE="$1" bash -c '. "$0"; usage_error(){ exit 2; }; incus(){ echo "client warning: x:y" >&2; printf "%s\n" "$PWLINE"; }; require_guest_user i b u; echo "SH=$guest_shell"' "$RGFN"; }
check "--user: the login shell comes from the passwd line, not from stderr noise" 0 "SH=/bin/zsh" rgshell "u:x:1000:1000::/home/u:/bin/zsh"
check "--user: an empty shell field becomes /bin/sh" 0 "SH=/bin/sh" rgshell "u:x:1000:1000::/home/u:"
check "--user: a nologin shell becomes /bin/sh, never \$SHELL=nologin" 0 "SH=/bin/sh" rgshell "u:x:1000:1000::/home/u:/usr/sbin/nologin"
rm -f "$RGFN"
check "shell --user on a box whose agent is down says so (exit 1), not 'no such user'" 1 "could not look up user 'claude' in work (is it running?)" user_down
# --- box cp (#278, amended for #291) ----------------------------------------
# A fake incus that knows one box 'work', one untagged instance 'vm', a guest
# user 'ops' whose home is NOT /home/ops (/srv/ops, uid 1500, gid 1600), and
# answers the directory probe from FAKE_REMOTE_DIRS. Every call is logged; a
# pull sends what it was asked for, so the host side can be checked.
CPSHIM="$(mktemp -d)"; CPW="$(mktemp -d)"
cat > "$CPSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
printf 'incus' >> "$FAKE_INCUS_LOG"; printf ' [%s]' "$@" >> "$FAKE_INCUS_LOG"; echo >> "$FAKE_INCUS_LOG"
case "$*" in
  "config get --expanded work user.box"|"config get work user.box") echo 1; exit 0 ;;
  "config get "*) exit 1 ;;
  "exec work -- getent passwd ops") echo "ops:x:1500:1600:Ops:/srv/ops:/bin/bash"; exit 0 ;;
  "exec work -- getent passwd") echo "root:x:0:0:root:/root:/bin/bash"; echo "ops:x:1500:1600:Ops:/srv/ops:/bin/bash"; exit 0 ;;
  "exec work -- getent passwd "*) exit 2 ;;
  "exec work -- sh -c top="*) echo "${*: -1}/.box-cp.TEST"; [ -z "${FAKE_MADE:-}" ] || echo "$FAKE_MADE"; exit 0 ;;
  "exec work -- sh -c mv"*) exit 0 ;;
  "exec work -- sh -c [ -e "*)   # a pull: the path as a tar stream
    [ -z "${FAKE_PULL_FAIL:-}" ] || { echo "Error: not found" >&2; exit 1; }
    n="${*: -1}"; n="${n##*/}"; t="$(mktemp -d)"; echo pulled > "$t/$n"
    for d in ${FAKE_REMOTE_DIRS:-}; do [ "$d" != "${*: -1}" ] || { rm "$t/$n"; mkdir "$t/$n"; echo x > "$t/$n/inner"; }; done
    tar -C "$t" -cf - -- "$n"; rm -rf "$t"; exit 0 ;;
  "exec work -- sh -c "*)
    [ -z "${FAKE_CP_DOWN:-}" ] || { echo "Error: Instance is not running" >&2; exit 1; }
    for d in ${FAKE_REMOTE_DIRS:-}; do [ "$d" = "${*: -1}" ] && { echo d; exit 0; }; done; echo f; exit 0 ;;
  "file pull "*) [ -z "${FAKE_PULL_FAIL:-}" ] || { echo "Error: not found" >&2; exit 1; } ;;&
  "file pull -- "*"/big.bin /dev/stdout") head -c 300000 /dev/zero; exit "${FAKE_CP_RC:-0}" ;;
  "file pull -- "*" /dev/stdout") echo pulled; exit 0 ;;
  "file push "*" -- - work/root/big.bin") echo "$(wc -c) bytes" >"$FAKE_PUSH_COPY"; exit 0 ;;
  "file push "*" -- - work/root/cut.bin") head -c 10 >/dev/null; echo "Error: no space" >&2; exit 1 ;;
  "file push "*" -- - "*) cat > "$FAKE_PUSH_COPY"; exit 0 ;;
  "file push "*) [ -z "${FAKE_PUSH_COPY:-}" ] || { a=("$@"); cp -- "${a[-2]}" "$FAKE_PUSH_COPY"; }; exit 0 ;;
esac
exit 0
SHIM
chmod +x "$CPSHIM/incus"
cpbox() {  # cpbox <log> <args...> — the real box, cp shim, from $CPW
  local log="$1"; shift; : > "$log"
  (cd "$CPW" && env FAKE_INCUS_LOG="$log" PATH="$CPSHIM:$PATH" "$BOX" "$@" </dev/null)
}
CPL="$CPW/cp.log"; echo hi > "$CPW/notes.md"; mkdir -p "$CPW/dist/sub"; echo y > "$CPW/dist/sub/f"
echo s > "$CPW/my notes.md"
check "cp: help names the verb and its grammar" 0 "usage: box cp [--user <user>] <src> <dst>" "$BOX" help cp
# shellcheck disable=SC2016  # expands in the child shell
check "cp: listed in box help" 0 "" bash -c '"$1" help | grep -qE "^  cp +Copy"' _ "$BOX"
check "cp: host → box, a file into root's home (#291 root default)" 0 "copied notes.md → work:/root/notes.md" cpbox "$CPL" cp notes.md work:
check "cp: ...through incus file push, owned root:root, parents created" 0 "" \
  grep -qFx 'incus [file] [push] [-p] [--uid] [0] [--gid] [0] [--] [notes.md] [work/root/notes.md]' "$CPL"
check "cp: ...and no SSH, no exec cat" 1 "" grep -qE 'ssh|\[cat\]' "$CPL"
# '-' is stdin/stdout for one file (#278), and the ONLY host side a shared
# tenant's member gets (#287): their own shell opens the file, as them.
cpin() {  # cpin <log> <stdin-text> <args...>
  local log="$1" txt="$2"; shift 2; : > "$log"
  (cd "$CPW" && printf '%s' "$txt" | env FAKE_INCUS_LOG="$log" FAKE_PUSH_COPY="$CPW/pushed" PATH="$CPSHIM:$PATH" "$BOX" "$@")
}
check "cp: stdin → a box file, as root" 0 "copied stdin → work:/root/in.txt" cpin "$CPL" "from-stdin" cp - work:in.txt
check "cp: ...the bytes pushed are stdin's" 0 "from-stdin" cat "$CPW/pushed"
check "cp: ...owned root:root, mode 0644, parents created" 0 "" \
  grep -qFx 'incus [file] [push] [-p] [--uid] [0] [--gid] [0] [--mode] [0644] [--] [-] [work/root/in.txt]' "$CPL"
check "cp --user: stdin → a file of that user" 0 "copied stdin → work:/srv/ops/in.txt" cpin "$CPL" x cp --user ops - work:in.txt
check "cp --user: ...owned by ops's uid and primary gid" 0 "" \
  grep -qF '[--uid] [1500] [--gid] [1600] [--mode] [0644] [--] [-] [work/srv/ops/in.txt]' "$CPL"
# No file may grow past 100 KiB here, so a copy kept on the way fails (#328).
cpbig() {
  local box=(env FAKE_INCUS_LOG="$CPL" FAKE_PUSH_COPY="$CPW/pushed" PATH="$CPSHIM:$PATH" "$BOX")
  if [ "$1" = in ]; then (ulimit -f 100; head -c 300000 /dev/zero | "${box[@]}" cp - work:big.bin)
  else (ulimit -f 100; "${box[@]}" cp work:big.bin - | wc -c; exit "${PIPESTATUS[0]}"); fi
}
check "cp: a big stdin is streamed, not kept on the host (#328)" 0 "copied stdin" cpbig in
check "cp: ...and arrives whole" 0 "300000 bytes" cat "$CPW/pushed"
check "cp: a big box file → stdout is streamed too (#328)" 0 "300000" cpbig out
cpbroken() { FAKE_CP_RC=1 cpbig out; }
check "cp: a pull that breaks off after some bytes is an error (#328)" 1 "300000" cpbroken
cp_down() { local rc=0; FAKE_CP_DOWN=1 cpbox "$CPL" cp "$@" || rc=$?; ! grep -q '^incus \[file\]' "$CPL" || echo "TRIED ALL THE SAME"; return "$rc"; }
cp_down_stops() { ! cp_down "$@" 2>&1 | grep 'TRIED'; }
for a in "- work:in.txt" "work:in.txt -" "notes.md work:" "dist work:"; do
  # shellcheck disable=SC2086  # two words
  check "cp: from or to a box that is down, an error: $a (#335)" 1 "could not reach work to copy" cp_down $a
  # shellcheck disable=SC2086
  check "cp: ...and it stops there: $a (#335)" 0 "" cp_down_stops $a
done
check "cp: a push that breaks off is an error, with Incus's reason (#328)" 1 "box: Error: no space" cpin "$CPL" "$(head -c 5000 /dev/zero | tr '\0' x)" cp - work:cut.bin
check "cp: ...and says that the file may be short" 1 "work:/root/cut.bin may be missing or cut short" cpin "$CPL" xx cp - work:cut.bin
check "cp: stdin refuses a directory target (no name to land under)" 2 "name the remote FILE" \
  env FAKE_REMOTE_DIRS=/root/proj bash -c "$(declare -f cpin); CPW='$CPW' CPSHIM='$CPSHIM' BOX='$BOX' cpin '$CPL' x cp - work:proj"
cpout() { (cd "$CPW" && env FAKE_INCUS_LOG="$CPL" PATH="$CPSHIM:$PATH" "$BOX" "$@" 2>/dev/null); }
check "cp: a box file → stdout, the message on stderr" 0 "pulled" cpout cp work:out.txt -
check "cp: stdout refuses a directory" 2 "stdout carries one file" \
  env FAKE_REMOTE_DIRS=/root/proj bash -c "$(declare -f cpin); CPW='$CPW' CPSHIM='$CPSHIM' BOX='$BOX' cpin '$CPL' '' cp work:proj -"
CPSA="$(mktemp -d)"; : >"$CPSA/$(id -un)"
cpas() { (cd "$CPW" && env SUDO_USER=boxmember BOX_SHARE_DIR="$CPSA" FAKE_INCUS_LOG="$CPL" FAKE_PUSH_COPY="$CPW/pushed" PATH="$CPSHIM:$PATH" "$BOX" "$@"); }
check "cp --as: the service's half never names a host path for a member (#287)" 2 "never names a host path" \
  cpas cp notes.md work:
check "cp --as: ...and nothing reached incus" 1 "" grep -q 'file' "$CPL"
check "cp --as: ...nor a pull onto a host path" 2 "never names a host path" cpas cp work:out.txt ./out.txt
check "cp --as: stdin is allowed — the member's shell opened the file" 0 "copied stdin" \
  bash -c "$(declare -f cpas); CPW='$CPW' CPSA='$CPSA' CPL='$CPL' CPSHIM='$CPSHIM' BOX='$BOX'; printf member-bytes | cpas cp - work:in.txt"
check "cp --as: stdout is allowed" 0 "pulled" \
  bash -c "$(declare -f cpas); CPW='$CPW' CPSA='$CPSA' CPL='$CPL' CPSHIM='$CPSHIM' BOX='$BOX'; cpas cp work:out.txt - 2>/dev/null"
rm -rf "$CPSA"

# 'box --as NAME cp' end to end (#278): the MEMBER's half tars or untars the
# host side before sudo; the service's half sees only a stream. Driven with a
# fake sudo (re-enters box as the "service" with SUDO_USER set) and a fake
# incus that runs the guest scripts for real against a fake root.
AC="$(mktemp -d)"; mkdir -p "$AC/bin" "$AC/root/root" "$AC/root/srv/ops" "$AC/shares" "$AC/host"
: > "$AC/shares/$(id -un)"
cat > "$AC/bin/sudo" <<SHIM
#!/usr/bin/env bash
for a; do [ "\$a" = -l ] && exit 0; done
while [ "\$1" != -- ]; do shift; done; shift
exec env SUDO_USER=boxmember BOX_SHARE_DIR="$AC/shares" "\$@"
SHIM
cat > "$AC/bin/chown" <<'SHIM'
#!/bin/sh
exit 0
SHIM
cat > "$AC/bin/incus" <<SHIM
#!/usr/bin/env bash
case "\$*" in
  "config get --expanded work user.box"|"config get work user.box") echo 1; exit 0 ;;
  "config get "*) exit 1 ;;
  "exec work -- getent passwd ops") echo "ops:x:1500:1600:Ops:/srv/ops:/bin/bash"; exit 0 ;;
  "exec work -- getent passwd "*) exit 2 ;;
  "exec work -- sh -c "*)
    shift 5; script="\$1"; shift 2
    first="\$1"; shift; case "\$first" in /*) first="$AC/root\$first" ;; esac
    exec sh -c "\$script" sh "\$first" "\$@" ;;
esac
exit 0
SHIM
chmod +x "$AC/bin/"*
acp() { (cd "$AC/host" && env PATH="$AC/bin:$PATH" BOX_SHARE_BIN="$BOX" BOX_SHARE_DIR="$AC/shares" "$BOX" --as svc cp "$@"); }
echo hello > "$AC/host/notes.md"; mkdir -p "$AC/host/dist/sub"; echo y > "$AC/host/dist/sub/f"
check "cp --as: a member pushes a host FILE with the plain grammar" 0 "" acp notes.md work:
check "cp --as: ...and it lands in /root" 0 "hello" cat "$AC/root/root/notes.md"
check "cp --as: a member pushes a DIRECTORY, recursively" 0 "" acp dist work:proj/dist
check "cp --as: ...a missing path becomes the tree (scp's rule)" 0 "y" cat "$AC/root/root/proj/dist/sub/f"
check "cp --as: ...and onto an existing directory it lands inside" 0 "y" \
  bash -c "$(declare -f acp); AC='$AC' BOX='$BOX'; mkdir -p '$AC/root/root/into'; acp dist work:into >/dev/null && cat '$AC/root/root/into/dist/sub/f'"
check "cp --as: --user lands in the user's home" 0 "hello" \
  bash -c "$(declare -f acp); AC='$AC' BOX='$BOX'; acp --user ops notes.md work: >/dev/null && cat '$AC/root/srv/ops/notes.md'"
check "cp --as: a member pulls a FILE into a host directory" 0 "copied work:notes.md" \
  bash -c "$(declare -f acp); AC='$AC' BOX='$BOX'; mkdir -p '$AC/host/back'; acp work:notes.md back"
check "cp --as: ...with the bytes intact" 0 "hello" cat "$AC/host/back/notes.md"
check "cp --as: a member pulls a DIRECTORY onto a missing path" 0 "y" \
  bash -c "$(declare -f acp); AC='$AC' BOX='$BOX'; acp work:proj/dist got >/dev/null && cat '$AC/host/got/sub/f'"
check "cp --as: ...and leaves no private temp dir behind" 0 "[]" bash -c "printf '[%s]' \"\$(ls -A '$AC/host' | grep '^\.box-cp')\""
# A box is untrusted: a stream that would land outside the copy is refused,
# and nothing is written to the destination.
mkdir -p "$AC/root/root/evil"; ln -s /etc "$AC/root/root/evil/escape"
check "cp --as: an archive with a symlink pointing outside the tree is refused" 1 "could point outside the copied tree" \
  acp work:evil evilout
check "cp --as: ...and nothing reached the destination" 1 "" test -e "$AC/host/evilout"
# Lists longer than a pipe holds, so that a reader that stops early ends the
# writer every time: the bad links were accepted, the 5000 files ended in 141.
mkdir -p "$AC/root/root/links" "$AC/root/root/files"
for i in {1..60}; do ln -s "/etc/$(printf '%04000d' "$i" | sed 's/.\{100\}/&\//g')x" "$AC/root/root/links/$i"; done
(cd "$AC/root/root/files" && printf '%040d\0' {1..5000} | xargs -0 touch)
check "cp --as: many symlinks pointing outside are refused like one" 1 "could point outside the copied tree" \
  acp work:links linksout
check "cp --as: ...and nothing reached the destination" 1 "" test -e "$AC/host/linksout"
check "cp --as: a big folder that the service refuses is its refusal, not tar's (#318)" 2 "'~name' paths are not expanded" \
  acp "$AC/root/root/files" "work:~x/y"
echo s > "$AC/host/secret"; chmod 000 "$AC/host/secret"
check "cp --as: a host file that cannot be read is exit 1, and named (#318)" 1 "box: could not read secret" acp secret work:
# Cut off in the middle of a write, tar does not die of SIGPIPE: it ends with 2.
cat > "$AC/bin/tar" <<'SHIM'
#!/bin/sh
[ -z "${TAR_CUT:-}" ] || [ "$1" != -C ] || { echo "tar: -: Wrote only 4096 of 10240 bytes" >&2; exit 2; }
exec /usr/bin/tar "$@"
SHIM
chmod +x "$AC/bin/tar"
cutcp() { local o rc=0; o="$(TAR_CUT=1 acp notes.md "work:~x/y" 2>&1)" || rc=$?; echo "$o"; [[ "$o" != *"could not read"* ]] || return 99; return "$rc"; }
check "cp --as: ...also when tar is cut off in a write (#318)" 2 "'~name' paths are not expanded" cutcp
mkdir -p "$AC/host/part"; echo s > "$AC/host/part/secret"; chmod 000 "$AC/host/part/secret"
check "cp --as: a folder with a file that cannot be read is exit 1 (#318)" 1 "box: could not read all of part" acp part work:
check "cp --as: a path that the box does not have is exit 1, not wait-ready's 3 (#318)" 1 "no such path in the box" acp work:nowhere .
check "cp --as: a folder with 5000 files arrives" 0 "copied work:files" acp work:files filesout
check "cp --as: ...whole" 0 "5000" bash -c "ls '$AC/host/filesout' | wc -l"

# What a box can put in a stream of its own making.
cat > "$AC/mktar.py" <<'PY'
import io, sys, tarfile
out, kind = sys.argv[1:]
D, F, L = tarfile.DIRTYPE, tarfile.REGTYPE, tarfile.SYMTYPE
top = [("e", D, "", 0o755)]
abc = top + [("e/a", D, "", 0o755), ("e/a/b", D, "", 0o755), ("e/a/b/up", L, "../..", 0o777), ("e/f", F, "", 0o644)]
# As long as a link's target can be, and longer than a path that starts at /.
deep = "/".join(["d" * 200] * 20 + ["d" * 60])
folders = ["e/" + deep[:i] for i in range(len(deep)) if deep[i] == "/"] + ["e/" + deep]
sent = {
    "hidden": top + [("e/d", D, "", 0), ("e/d/l", L, "/etc", 0o777)],
    "newline": top + [("e/l", L, "ok\n/../../x", 0o777)],
    "asked": top + [("e/l", L, "../e/f", 0o777), ("e/f", F, "", 0o644)],
    "via": top + [("e/a", D, "", 0o755), ("e/a/b", D, "", 0o755), ("e/s", L, "a/b", 0o777), ("e/a/l", L, "../s/../../../x", 0o777)],
    "top": [("e", L, "notes.md", 0o777)],
    "bytes": top + [("e/l", L, "\udcff/../../x", 0o777)],
    "long": top + [(d, D, "", 0o755) for d in folders] + [("e/" + deep + "/e", L, "/etc/hostname", 0o777), ("e/l", L, deep + "/e", 0o777)],
    "closedlink": top + [("e/d", D, "", 0o400), ("e/d/e", L, "/etc/hostname", 0o777), ("e/l", L, "d/e", 0o777)],
    "chain": abc + [("e/l", L, "a/b/up/a/b/up/f", 0o777)],
    "chainout": abc + [("e/l", L, "a/b/up/../../notes.md", 0o777)],
    "label": [("e", b"V", "", 0)],
    "two": top + [("e2", F, "", 0o644)],
    "up": [("e/../../landed", F, "", 0o644)],
    "fifo": top + [("e/f", tarfile.FIFOTYPE, "", 0o644)],
    "setuid": top + [("e/s", F, "", 0o6755)],
    "through": top + [("e/l", L, "../../..", 0o777), ("e/l/landed", F, "", 0o644)],
    "hardlink": top + [("e/h", tarfile.LNKTYPE, "../../notes.md", 0o644)],
    "renamed": [(".bashrc", F, "", 0o644)],
    "toplink": [("notes.md", L, ".bashrc", 0o777)],
    "accent": [("informe-ñ.txt", F, "", 0o644)],
    "closed": [("e", D, "", 0o500), ("e/f", F, "", 0o644)],
    "readonly": [("e", D, "", 0o755), ("e/d", D, "", 0o500), ("e/d/f", F, "", 0o400), ("e/l", L, "/etc", 0o777)],
}
with tarfile.open(out, "w") as t:
    for name, kind_, link, mode in sent[kind]:
        i = tarfile.TarInfo(name)
        i.type, i.linkname, i.mode = kind_, link, mode
        t.addfile(i, io.BytesIO())
PY
cat > "$AC/bin/evilsudo" <<SHIM
#!/usr/bin/env bash
for a; do [ "\$a" = -l ] && exit 0; done
if [ -n "\${HANG:-}" ]; then ls -A "$AC/host" > "$AC/during"; exec sleep 60; fi
exec cat "$AC/evil.tar"
SHIM
mkdir "$AC/evilbin"; mv "$AC/bin/evilsudo" "$AC/evilbin/sudo"; chmod +x "$AC/evilbin/sudo"
evilcp() { # evilcp <kind> <box side> <host side>
  python3 -I "$AC/mktar.py" "$AC/evil.tar" "$1" && (cd "$AC/host" && umask 022 && env PATH="$AC/evilbin:$PATH" \
    BOX_SHARE_BIN="$BOX" BOX_SHARE_DIR="$AC/shares" "$BOX" --as svc cp "$2" "$3")
}
check "cp --as: a link hidden in a directory that cannot be read is refused" 1 "could not read all of it" evilcp hidden work:e out1
check "cp --as: a link target with a newline before the .. is refused" 1 "could point outside" evilcp newline work:e out1
check "cp --as: a link target that is not text is refused"      1 "could point outside" evilcp bytes work:e out1
check "cp --as: a fifo is refused"                              1 "a device, a fifo or a socket" evilcp fifo work:e out1
check "cp --as: a file sent through an earlier link is refused" 1 "could not unpack" evilcp through work:e out1
check "cp --as: a hard link to a file outside is refused"       1 "could not unpack" evilcp hardlink work:e out1
check "cp --as: a name nobody asked for does not land in a directory" 1 "it holds .bashrc, not notes.md" \
  evilcp renamed work:notes.md .
check "cp --as: a symlink as the entry itself is refused in a directory" 1 "notes.md is a symlink in the box" \
  evilcp toplink work:notes.md .
check "cp --as: ...and under a new name" 1 "notes.md is a symlink in the box" evilcp toplink work:notes.md out1
check "cp --as: ...the member's own notes.md is untouched" 0 "hello" cat "$AC/host/notes.md"
accentcp() { LC_ALL=C evilcp accent work:informe-ñ.txt .; }
check "cp --as: a name with an ñ arrives in LC_ALL=C" 0 "copied" accentcp
check "cp --as: ...under that name" 0 "" test -f "$AC/host/informe-ñ.txt"
check "cp --as: a read-only directory arrives" 0 "copied" evilcp closed work:e closed
check "cp --as: ...whole, and still read-only" 0 "[500]" stat -c '[%a]' "$AC/host/closed" "$AC/host/closed/f"
check "cp --as: a refused read-only tree is cleaned up too"     1 "could point outside" evilcp readonly work:e out1
check "cp --as: ...nothing of all these landed" 1 "" \
  bash -c "ls -A '$AC/host' | grep -E '^(out1|landed|\.bashrc|\.box-cp)'"
check "cp --as: a link out of the tree and back in by its own name is refused" 1 "could point outside" evilcp asked work:e out1
check "cp --as: a link that leaves by way of another link is refused" 1 "could point outside" evilcp via work:e out1
check "cp --as: a symlink by itself is refused, as it would point at a neighbour" 1 "is a symlink in the box" evilcp top work:e out1
check "cp --as: ...none of these landed either" 1 "" test -e "$AC/host/out1" -o -L "$AC/host/out1"
# A link is judged by its text: what it leads to can be closed to box, or too
# long for it, and not for the one who opens the copy.
for k in long closedlink chainout; do
  check "cp --as: a link that box itself cannot follow is refused ($k)" 1 "refusing the archive" evilcp "$k" work:e "out-$k"
  check "cp --as: ...and does not land ($k)" 1 "" test -e "$AC/host/out-$k"
done
check "cp --as: a link through another one that climbs inside the tree arrives" 0 "copied" evilcp chain work:e outchain
check "cp --as: ...and leads to the file in it" 0 "" test "$AC/host/outchain/l" -ef "$AC/host/outchain/f"
check "cp --as: an archive with no entry is refused" 1 "no single top entry" evilcp label work:e outlabel
check "cp --as: ...so is one with two" 1 "no single top entry" evilcp two work:e outlabel
check "cp --as: ...and a name that climbs" 1 "could not unpack" evilcp up work:e outlabel
check "cp --as: ...none of them landed" 1 "" bash -c "ls -A '$AC/host' '$AC' | grep -E '^(outlabel|landed)'"
check "cp --as: a setuid file arrives" 0 "" evilcp setuid work:e out2
check "cp --as: ...without the bit" 0 "[755]" stat -c '[%a]' "$AC/host/out2/s"
(cd "$AC/host" && HANG=1 PATH="$AC/evilbin:$PATH" BOX_SHARE_BIN="$BOX" BOX_SHARE_DIR="$AC/shares" \
  timeout -s INT 3 "$BOX" --as svc cp work:e out3 >/dev/null 2>&1)
check "cp --as: ^C comes while the private temp dir is there" 0 ".box-cp." cat "$AC/during"
check "cp --as: ...and takes it away" 1 "" bash -c "ls -A '$AC/host' | grep '^\.box-cp'"

# Plain 'box cp' out of a box: the same stream and the same checks (#334). The
# 'file pull' here recreates every link as it is, as Incus does.
cat > "$AC/pull" <<SHIM
#!/usr/bin/env bash
case "\$*" in
  "exec work -- sh -c if "*) ;;
  "exec work -- sh -c "*) [ -z "\${EVIL:-}" ] || { cat "$AC/evil.tar"; exit "\${EVIL_RC:-0}"; } ;;
  "file pull -r -- "*) exec cp -r --no-preserve=mode -P -- "$AC/root/\${4#work/}" "\$5" ;;
  "file pull -- "*) exec cp -P -- "$AC/root/\${3#work/}" "\$4" ;;
esac
exec "$AC/bin/incus" "\$@"
SHIM
mkdir "$AC/plain"; mv "$AC/pull" "$AC/plain/incus"; chmod +x "$AC/plain/incus"
pcp() { (cd "$AC/host" && umask 022 && env PATH="$AC/plain:$PATH" "$BOX" cp "$@"); }
evilpcp() { python3 -I "$AC/mktar.py" "$AC/evil.tar" "$1" && EVIL=1 pcp "$2" "$3"; }
G="$AC/root/root"; mkdir -p "$G/app/bin" "$G/app/lib" "$G/ro"
echo run > "$G/app/lib/run"; ln -s ../lib/run "$G/app/bin/run"; ln -s lib/run "$G/app/first"
ln -s /etc/hostname "$G/link"; echo ro > "$G/ro/f"; chmod 500 "$G/ro"; echo c > "$G/café"
check "cp: a folder with a link to outside is refused" 1 "could point outside the copied tree: evil/escape -> /etc" pcp work:evil plain1
check "cp: ...also into a directory that is there" 1 "could point outside" pcp work:evil back
check "cp: ...and nothing of it landed" 1 "" bash -c "ls -A '$AC/host' '$AC/host/back' | grep -E 'plain1|evil|box-cp'"
check "cp: links that stay in the folder arrive, with .. in them too" 0 "copied work:/root/app" pcp work:app app1
check "cp: ...and lead where they led" 0 "run" cat "$AC/host/app1/bin/run"
check "cp: a symlink by itself is refused, and box says what to name" 1 "is a symlink in the box" pcp work:link got2
check "cp: ...and no link is left on the host" 1 "" bash -c "ls -A '$AC/host' | grep -xE 'got2|link'"
check "cp: a read-only folder arrives" 0 "copied work:/root/ro" pcp work:ro ro1
check "cp: ...with what is in it" 0 "ro" cat "$AC/host/ro1/f"
c_locale() { LC_ALL=C pcp work:café back; }
check "cp: a name that is not ASCII arrives in the C locale" 0 "copied" c_locale
check "cp: ...under that name" 0 "c" cat "$AC/host/back/café"
check "cp: a file replaces the one that is there" 0 "hello" bash -c "$(declare -f pcp); AC='$AC' BOX='$BOX'; echo old > '$AC/host/old'; pcp work:notes.md old >/dev/null && cat '$AC/host/old'"
check "cp: ...and not what a link of that name points to" 0 "mine" bash -c "$(declare -f pcp); AC='$AC' BOX='$BOX'
  cd '$AC/host' && echo mine > victim && ln -s victim planted && pcp work:notes.md planted >/dev/null && cat victim"
check "cp: a folder onto a folder of that name is refused" 1 "already exists as a directory" pcp work:evil "$AC/root/root"
check "cp: a pipe as the destination is refused, not replaced" 1 "is not a file" bash -c "$(declare -f pcp); AC='$AC' BOX='$BOX'
  mkfifo '$AC/host/pipe' && pcp work:notes.md pipe"
check "cp: a path that is not in the box says so" 1 "no such path in the box: " pcp work:nothing got2
cp_quiet() { pcp work:nothing got2 2>&1 | grep -c 'tar:\|unpack'; }
check "cp: ...and nothing about an archive" 1 "0" cp_quiet
# The box's half fails without a word: after a whole archive, and before any.
cp_mute() { EVIL_RC=137 evilpcp chain work:e mute1; }
check "cp: a half that fails in silence is said" 1 "box: the copy ended early, nothing was copied" cp_mute
check "cp: ...and that is true" 1 "" test -e "$AC/host/mute1"
cp_empty() { : > "$AC/evil.tar"; EVIL=1 EVIL_RC=137 pcp work:e mute1; }
check "cp: ...also when nothing came" 1 "box: the copy ended early, nothing was copied" cp_empty
mkdir "$AC/host/closed2"; echo old > "$AC/host/closed2/f"; chmod 500 "$AC/host/closed2"
check "cp: a folder that cannot be written to is said in box's words" 1 "box: cannot write in closed2" pcp work:notes.md closed2/f
mkdir -p "$AC/host/-dash"
check "cp: a folder that begins with a dash" 0 "" bash -c "$(declare -f pcp); AC='$AC' BOX='$BOX'
  pcp -- work:notes.md -dash/x >/dev/null && test -f '$AC/host/-dash/x'"
mkdir "$AC/host/foo_bar:baz"
check "cp: a host path with a colon is no other host" 0 "hello" bash -c "$(declare -f pcp); AC='$AC' BOX='$BOX'
  pcp work:notes.md foo_bar:baz/x >/dev/null && cat '$AC/host/foo_bar:baz/x'"
# The host's disk is full: tar stops reading, and cuts the box's half off.
mkdir "$AC/full"
cat > "$AC/full/tar" <<SHIM
#!/bin/sh
[ "\$1" != -x ] || { head -c 512 >/dev/null; echo "tar: f: Cannot write: No space left on device" >&2; exit 2; }
exec $(command -v tar) "\$@"
SHIM
chmod +x "$AC/full/tar"
cp_full() { PATH="$AC/full:$PATH" pcp work:files full1; }
check "cp: a full disk is named, and nothing lands" 1 "No space left on device" cp_full
check "cp: ...as a failure of the unpacking" 1 "box: could not unpack what the box sent" cp_full
cp_env() { mkdir -p "$AC/mine"; tmp="$AC/mine" own_conf="$AC/mine" pcp work:nothing got2 >/dev/null 2>&1; test -d "$AC/mine"; }
check "cp: a 'tmp' in the caller's environment is not taken for box's own" 0 "" cp_env
for k in hidden newline bytes fifo through hardlink asked via top readonly long closedlink chainout label two up; do
  check "cp: a made-up stream is refused as with --as ($k)" 1 "" evilpcp "$k" work:e out4
done
check "cp: a name nobody asked for does not land in a directory" 1 "it holds .bashrc, not notes.md" evilpcp renamed work:notes.md .
check "cp: ...and none of them left anything" 1 "" bash -c "ls -A '$AC/host' | grep -E '^(out4|landed|\.bashrc|\.box-cp)'"
# A log that grows while tar reads it: tar says so and exits 1.
mkdir "$AC/busy"
# shellcheck disable=SC2016  # the $-words are the script's
printf '#!/bin/sh\n%s "$@"; [ "$1" != -cf ] || exit 1\n' "$(command -v tar)" > "$AC/busy/tar"; chmod +x "$AC/busy/tar"
growing() { PATH="$AC/busy:$PATH" pcp work:notes.md grew; }
check "cp: a file that changes while it is read arrives" 0 "copied" growing
chmod -R u+rwx "$AC"
rm -rf "$AC"
check "cp: a relative remote path resolves against /root" 0 "work:/root/a/b.md" cpbox "$CPL" cp notes.md work:a/b.md
check "cp: a ~/ remote path resolves against /root, never the host's \$HOME" 0 "work:/root/x.md" cpbox "$CPL" cp notes.md 'work:~/x.md'
check "cp: ...the host's \$HOME is nowhere in the call" 1 "" grep -qF "$HOME/" "$CPL"
check "cp: an absolute remote path is kept" 0 "work:/etc/app.conf" cpbox "$CPL" cp notes.md work:/etc/app.conf
cp_into_dir() { FAKE_REMOTE_DIRS=/root/proj cpbox "$CPL" cp notes.md work:proj; }
check "cp: a file onto an existing remote directory lands inside it" 0 "work:/root/proj/notes.md" cp_into_dir
check "cp: a path with spaces is one argument both sides" 0 "work:/root/my dir/my notes.md" cpbox "$CPL" cp "my notes.md" "work:my dir/"
check "cp: ...passed whole to incus" 0 "" grep -qF '[my notes.md] [work/root/my dir/my notes.md]' "$CPL"
check "cp --user: resolves against the guest's passwd home, not /home/ops" 0 "work:/srv/ops/notes.md" cpbox "$CPL" cp --user ops notes.md work:
check "cp --user: ...owned by ops's uid and primary gid" 0 "" \
  grep -qFx 'incus [file] [push] [-p] [--uid] [1500] [--gid] [1600] [--] [notes.md] [work/srv/ops/notes.md]' "$CPL"
check "cp --user: ...~ is the user's home too" 0 "work:/srv/ops/.cfg" cpbox "$CPL" cp --user ops notes.md 'work:~/.cfg'
check "cp --user ghost: refused (exit 2), never a root fallback" 2 "no user 'ghost' in work" cpbox "$CPL" cp --user ghost notes.md work:
check "cp --user ghost: ...nothing was copied" 1 "" grep -qE '\[file\]|chown' "$CPL"
check "cp: a ~name remote path is refused, not guessed" 2 "'~name' paths are not expanded" cpbox "$CPL" cp notes.md 'work:~ops/x'
cpdir_new() { cpbox "$CPL" cp --user ops dist work:proj/dist; }
check "cp: a directory recursively onto a missing path named for it" 0 "work:/srv/ops/proj/dist" cpdir_new
check "cp: ...pushed into a private dir under its parent, then moved" 0 "" grep -qF "[file] [push] [-r] [--] [$(cd "$CPW/dist" && pwd)] [work/srv/ops/proj/.box-cp.TEST/]" "$CPL"
check "cp: ...then the tree is chowned to ops (push -r keeps host owners)" 0 "" \
  grep -qFx 'incus [exec] [work] [--] [chown] [-R] [-h] [--] [1500:1600] [/srv/ops/proj/dist]' "$CPL"
cpdir_made() { FAKE_MADE=/srv/ops/proj cpbox "$CPL" cp --user ops dist work:proj/dist; }
check "cp: a --user directory copy chowns the parents it created (#303)" 0 "" \
  bash -c "$(declare -f cpbox cpdir_made); CPW='$CPW' CPSHIM='$CPSHIM' BOX='$BOX' CPL='$CPL'; cpdir_made >/dev/null && grep -qF '[chown] [-R] [-h] [--] [1500:1600] [/srv/ops/proj]' '$CPL'"
cpdir_in() { FAKE_REMOTE_DIRS=/root/proj cpbox "$CPL" cp dist/ work:proj; }
check "cp: a directory onto an existing remote directory lands inside, as root" 0 "work:/root/proj/dist" cpdir_in
check "cp: ...chowned 0:0" 0 "" grep -qF '[chown] [-R] [-h] [--] [0:0] [/root/proj/dist]' "$CPL"
check "cp: a directory onto a missing path with another name BECOMES it, as scp (#303)" 0 "copied dist → work:/root/other" cpbox "$CPL" cp dist work:other
check "cp: ...pushed into a private dir beside the target, not into the target" 0 "" \
  grep -qF '[file] [push] [-r] [--] ['"$CPW"'/dist] [work/root/.box-cp.TEST/]' "$CPL"
# shellcheck disable=SC2016  # the $1/$2/$3 are a literal guest script
check "cp: ...then moved into place and the private dir removed" 0 "" \
  grep -qF '[mv -- "$1/$2" "$3" && rmdir -- "$1"] [sh] [/root/.box-cp.TEST] [dist] [/root/other]' "$CPL"
check "cp: ...and owned by the entry user" 0 "" grep -qF '[chown] [-R] [-h] [--] [0:0] [/root/other]' "$CPL"
check "cp: box → host, a file" 0 "copied work:/root/out.log → got.log" cpbox "$CPL" cp work:out.log got.log
check "cp: ...and never through incus file pull, which follows links" 1 "" grep -qF '[file] [pull]' "$CPL"
check "cp: ...and it landed" 0 "pulled" cat "$CPW/got.log"
mkdir -p "$CPW/into"
check "cp: box → host into an existing directory" 0 "into/report.pdf" cpbox "$CPL" cp work:/tmp/report.pdf into/
pull_dir() { FAKE_REMOTE_DIRS=/root/tree cpbox "$CPL" cp work:tree back; }
check "cp: box → host, a directory onto a missing path becomes it" 0 "copied work:/root/tree → back" pull_dir
# shellcheck disable=SC2016  # expands in the child shell
check "cp: ...the tree is at the named path, no temp dir left" 0 "x" bash -c 'cat "$1/back/inner" && ! ls -A "$1" | grep -q box-cp' _ "$CPW"
pull_fail() { FAKE_REMOTE_DIRS=/root/tree FAKE_PULL_FAIL=1 cpbox "$CPL" cp work:tree back2; }
check "cp: a failed pull says Incus's reason, and leaves no temp dir" 1 "Error: not found" pull_fail
# shellcheck disable=SC2016  # expands in the child shell
check "cp: ...nothing left behind" 1 "" bash -c 'ls -A "$1" | grep -qE "box-cp|back2"' _ "$CPW"
check "cp --user: pulling resolves ~ against the user's home" 0 "work:/srv/ops/f.txt" cpbox "$CPL" cp --user ops 'work:~/f.txt' f.txt
check "cp: two remote sides refused (exit 2)" 2 "both sides name a box" cpbox "$CPL" cp work:a work:b
check "cp: zero remote sides refused (exit 2)" 2 "neither side names a box" cpbox "$CPL" cp a b
check "cp: ...a colon after a slash is a host path, as with scp" 2 "neither side names a box" cpbox "$CPL" cp ./a:b /x/c:d
check "cp: ...and incus was never called" 1 "" grep -q incus "$CPL"
check "cp: an empty path refused (exit 2)" 2 "an empty path" cpbox "$CPL" cp "" work:
check "cp: one argument refused with the usage" 2 "usage: box cp" cpbox "$CPL" cp notes.md
check "cp: an untagged instance is refused like every verb" 1 "no such box: vm" cpbox "$CPL" cp notes.md vm:
check "cp: ...nothing was pushed to it" 1 "" grep -q '\[file\]' "$CPL"
check "cp: a missing host source fails before incus file" 1 "no such file on the host" cpbox "$CPL" cp nope work:
check "cp: --as members may use it (#287 allow-list)" 0 "" grep -qE '^    new\|.*\|cp\|' "$BOX"
CPSA="$(mktemp -d)"; : >"$CPSA/$(id -un)"
check "cp: --as: a shared tenant's member reaches cp (refused only for its grammar)" 2 "neither side names a box" \
  env SUDO_USER=boxmember BOX_SHARE_DIR="$CPSA" "$BOX" cp a b
rm -rf "$CPSHIM" "$CPW" "$CPSA"
check "--user with an empty value is refused, never a root entry (#291 review)" 2 "--user needs a value" "$BOX" exec --user "" work -- id -u
check "box root --user is refused, pointing at box shell --user" 2 "box shell --user claude <box>" "$BOX" root --user claude work
check "--user on another verb is refused, not ignored" 2 "--user is for 'box shell', 'box exec' and 'box cp'" "$BOX" info --user claude work
check "--autostart on a verb other than new is refused" 2 "are 'box new' flags" "$BOX" import --autostart x.tar.gz
check "root: live rehearsal proves the tenant holds no sudoers entry" 0 "" \
  grep -qF 'box root precondition:' "$ROOT/drill/multiuser.sh"
check "root: live rehearsal measures the root default, --user and root entries (#291)" 0 "" \
  grep -qF 'entry identities (#291)' "$ROOT/drill/multiuser.sh"
check "root: live rehearsal refuses a foreign root shell" 0 "" \
  grep -qF 'cannot box root' "$ROOT/drill/multiuser.sh"

# --- restore: the gate refuses, and nothing is destroyed --------------------
RLOG="$CWORK/restore.log"
check "restore: refuses without --force when there is no terminal (#105)" \
  2 "refusing to roll work back to snapshot 'authed'" \
  runbox "$RLOG" restore work authed
# The exact no-TTY wording, pinned. This is the regression test for the CI
# failure this PR produced: the multi-user rehearsal drives restore unattended
# on real Incus, took this refusal, and recorded '(b) restore failed' — a
# 40-minute job catching what a 15-second suite should have. box refuses
# rather than assuming consent, and it says which of the two ways out applies.
check "restore: ...and the refusal names the missing terminal, not a bad usage (#105)" \
  2 "no terminal to confirm on" \
  runbox "$CWORK/r-tty.log" restore work authed
# The load-bearing assertion: the refusal actually PREVENTED the rollback.
# 'grep -q' on an absence, so an empty log passes and a logged restore fails.
check "restore: ...and the refusal reached incus with no restore (#105)" 1 "" \
  grep -qF 'snapshot restore' "$RLOG"
# The prompt must name the SNAPSHOT and the loss, not rm's wording. This is
# the entire point of making the prompt row-driven: adding the 'confirm' token
# alone would have asked the operator to confirm deleting the box.
check "restore: the prompt names what is lost, not a deletion (#105)" \
  2 "discard everything in the box since it was taken" \
  runbox "$CWORK/r2.log" restore work authed
check "restore: the prompt does NOT offer to delete the box (#105)" 1 "" \
  grep -qF 'delete work' "$CWORK/r2.log.out"

# --- restore: --force is the way through, and it still restores -------------
FLOG="$CWORK/force.log"
check "restore --force: skips the prompt and restores (#105)" 0 "restored work to authed" \
  runbox "$FLOG" restore work authed --force
check "restore --force: ...and incus was really asked for the rollback (#105)" 0 "" \
  grep -qF 'incus snapshot restore work authed' "$FLOG"

# --- rm: its wording is unchanged, and its gate still holds -----------------
# #105 moved the prompt out of the dispatch line and into the rows. rm's text
# was the string that lived there, so it is pinned verbatim: a refactor that
# rewords the ONE verb that already asked correctly is a regression.
MLOG="$CWORK/rm.log"
check "rm: still refuses without --force, in its own words (#105 refactor)" \
  2 "refusing to delete work and all its snapshots" \
  runbox "$MLOG" rm work
check "rm: ...and nothing was deleted" 1 "" grep -qF 'delete' "$MLOG"
check "rm --force: still deletes" 0 "removed work" runbox "$CWORK/rmf.log" rm work --force
check "rm --force: ...via 'incus delete -f'" 0 "" \
  grep -qF 'incus delete -f work' "$CWORK/rmf.log"

# --- rm while Incus is still starting the box (#307) ------------------------
# The stub refuses the first FAKE_REFUSE deletes the way Incus does, and lists
# the box until a delete went through (or until FAKE_GONE_AFTER tries). From the
# FAKE_REMADE_AFTER'th try on, another program's new box has the name.
RDIR="$(mktemp -d)"
cat > "$RDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$RSTATE/log"
case "$*" in
  "config get --expanded "*" user.box") echo 1 ;;
  "delete -f "*)
    n=$(( $(cat "$RSTATE/tries") + 1 )); echo "$n" > "$RSTATE/tries"
    [ "$n" -lt "${FAKE_GONE_AFTER:-999}" ] || : > "$RSTATE/gone"
    if [ "$n" -le "${FAKE_REFUSE:-0}" ]; then
      echo "Error: ${FAKE_REASON:-Instance is busy running a \"start\" operation}" >&2; exit 1
    fi
    : > "$RSTATE/gone" ;;
  list*) n="$(cat "$RSTATE/tries")"
         if [ "$n" -gt 0 ] && [ "${FAKE_LIST_BLINKS:-0}" -ge "$(grep -c '^list' "$RSTATE/log")" ]; then exit 1; fi
         [ "${FAKE_LIST_DEAD:-999}" -gt "$n" ] || { echo "Error: no daemon here" >&2; exit 1; }
         if [ -n "${FAKE_REMOTE:-}" ]; then [ "$2" = "$FAKE_REMOTE" ] || exit 0; shift; fi
         [ "$2" = "^work\$" ] || exit 0
         if [ "$n" -ge "${FAKE_REMADE_AFTER:-999}" ]; then echo work,uuid-2
         elif [ ! -e "$RSTATE/gone" ]; then echo work,uuid-1; fi ;;
esac
exit 0
SHIM
# The bound is driven on a copy of box whose 30 seconds are one.
sed 's/SECONDS + 30/SECONDS + 1/; '"s|^\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$RDIR/box"; chmod +x "$RDIR/box"
cat > "$RDIR/sleep" <<'SHIM'
#!/usr/bin/env bash
exec /bin/sleep 0.05
SHIM
chmod +x "$RDIR/incus" "$RDIR/sleep"
rms() {   # rms [VAR=val ...] -- <args...>
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$RDIR/gone"; echo 0 > "$RDIR/tries"; : > "$RDIR/log"
  env PATH="$RDIR:$PATH" RSTATE="$RDIR" "${e[@]+"${e[@]}"}" "$BOX" rm "$@" </dev/null 2>&1
}
check "rm: a delete refused while the box starts is tried again (#307)" 0 "removed work" \
  rms FAKE_REFUSE=2 -- work --force
check "rm: ...three tries, the third went through (#307)" 0 "" grep -qx 3 "$RDIR/tries"
rm_notes() { rms FAKE_REFUSE=3 -- work --force | grep -c 'incus said .*busy running.*trying again'; }
check "rm: ...and the first refusal is said, once (#307)" 0 "1" rm_notes
rm_short() { echo 0 > "$RDIR/tries"; rm -f "$RDIR/gone"
  timeout 2 env PATH="$RDIR:$PATH" RSTATE="$RDIR" FAKE_REFUSE=99999 "$BOX" rm work --force </dev/null 2>&1; }
check "rm: ...at once, so a caller with a shorter limit has the reason (#307)" 124 "busy running" rm_short
check "rm: a failed try after which the box is gone is a success, and says what was seen (#307)" 0 "there is no work any more: it was removed or renamed" \
  rms FAKE_REFUSE=9 FAKE_GONE_AFTER=1 -- work --force
check "rm: ...after that one try (#307)" 0 "" grep -qx 1 "$RDIR/tries"
check "rm: a refusal waiting cannot change fails at once, with the reason (#307)" 1 "Instance has delete protection enabled" \
  rms FAKE_REFUSE=99 FAKE_REASON="Instance has delete protection enabled" -- work --force
check "rm: ...one try (#307)" 0 "" grep -qx 1 "$RDIR/tries"
check "rm: a box that is never removed fails within the bound, naming the last error (#307)" 1 \
  "busy running" timeout 20 env PATH="$RDIR:$PATH" RSTATE="$RDIR" FAKE_REFUSE=99999 "$RDIR/box" rm work --force
check "rm: ...a bound of 30 seconds, which the copy above really shortened (#307)" 1 "" cmp -s "$BOX" "$RDIR/box"
check "rm: an unreadable list is no proof that a refused delete worked (#307)" 1 "has delete protection" \
  rms FAKE_REFUSE=99 FAKE_LIST_DEAD=1 FAKE_REASON="Instance has delete protection enabled" -- work --force
echo 0 > "$RDIR/tries"; rm -f "$RDIR/gone"
check "rm: ...nor a reason to delete again without knowing what (#307)" 1 "busy running" \
  env PATH="$RDIR:$PATH" RSTATE="$RDIR" FAKE_REFUSE=99999 FAKE_LIST_DEAD=1 "$RDIR/box" rm work --force
check "rm: ...one try (#307)" 0 "" grep -qx 1 "$RDIR/tries"
rm_blink() { rms FAKE_REFUSE=1 FAKE_LIST_BLINKS=4 -- work --force; }
check "rm: a daemon that restarts meanwhile is waited for (#307)" 0 "removed work" rm_blink
check "rm: ...and does not fail a delete Incus reported done (#307)" 0 "removed work" \
  rms FAKE_LIST_DEAD=1 -- work --force
check "rm: a first list that cannot be read gives Incus's reason (#307)" 1 "Error: no daemon here" \
  rms FAKE_LIST_DEAD=0 -- work --force
check "rm: a list that cannot be read at all removes nothing (#307)" 1 "nothing was removed" \
  rms FAKE_LIST_DEAD=0 -- work --force
check "rm: ...no try (#307)" 0 "" grep -qx 0 "$RDIR/tries"
check "rm: a new box that took the name after the delete is left alone (#307)" 0 "removed work" \
  rms FAKE_REMADE_AFTER=1 -- work --force
check "rm: ...one try (#307)" 0 "" grep -qx 1 "$RDIR/tries"
check "rm: ...also when the delete was refused first (#307)" 0 "the name work belongs to another box now" \
  rms FAKE_REFUSE=99 FAKE_REMADE_AFTER=1 -- work --force
check "rm: ...one try there too (#307)" 0 "" grep -qx 1 "$RDIR/tries"
check "rm --remote: the list is read on that remote, not here (#307)" 1 "has delete protection" \
  rms FAKE_REMOTE=lab: FAKE_REFUSE=99 FAKE_REASON="Instance has delete protection enabled" -- work --force --remote lab
check "rm: a box that the list never had is no absence but an error (#307)" 1 "no such box: work" \
  rms FAKE_REMOTE=elsewhere: -- work --force
check "rm: ...and nothing was deleted (#307)" 0 "" grep -qx 0 "$RDIR/tries"
for c in "rm work/authed --force" "snapshot rm work/authed x" "wait-ready work/authed" "info work/authed --json"; do
  # shellcheck disable=SC2086  # words of a command line
  check "a snapshot's name is refused, and the two ways out are named: box $c (#307)" 2 "name the box alone, or to delete the snapshot: box snapshot rm <box> <label>" "$BOX" $c
done
mkdir "$RDIR/down"; printf '#!/bin/sh\necho "Error: no daemon" >&2\nexit 1\n' > "$RDIR/down/incus"; chmod +x "$RDIR/down/incus"
# shellcheck disable=SC2016  # expands in the stub
mkdir "$RDIR/down/lab"; printf '#!/bin/sh\n[ "$*" = "list lab: --format csv --columns n" ]\n' > "$RDIR/down/lab/incus"; chmod +x "$RDIR/down/lab/incus"
for c in "rm work --force" "info work" "snapshot rm work authed --force" "down work" "export work" "restore work authed --force"; do
  # shellcheck disable=SC2086  # words of a command line
  check "an Incus that does not answer is not a missing box: box $c (#307)" 1 "the incus daemon is not answering" \
    env PATH="$RDIR/down:$PATH" "$BOX" $c
done
BOX_USER_SOCKET="$OPEN" check "list: ...also to a granted user (#354)" 1 "the incus daemon is not answering" env FAKE_GROUPS=users PATH="$RDIR/down:$SHIMDIR:$PATH" "$BOX" list
: > "$SHIMDIR/shut"; chmod 000 "$SHIMDIR/shut"
BOX_USER_SOCKET="$SHIMDIR/shut" check "list: a user without a grant is told so (#354)" 1 "you have no access to boxes on this host. An admin gives it: box grant" env FAKE_GROUPS=users PATH="$RDIR/down:$SHIMDIR:$PATH" "$BOX" list
check "list: an Incus that does not answer is said, too (#327)" 1 "the incus daemon is not answering" env PATH="$RDIR/down:$PATH" "$BOX" list
check "snapshot rm: one word with an Incus that does not answer is no usage error (#308)" 1 "the incus daemon is not answering" \
  env PATH="$RDIR/down:$PATH" "$BOX" snapshot rm work
check "...and Incus's own line is in the message, as for a mistyped --remote (#307)" 1 "not answering (Error: no daemon) — diagnose it" \
  env PATH="$RDIR/down:$PATH" "$BOX" info work --remote nope
check "...and with a --remote it is that remote that is asked (#307)" 1 "no such box: work" \
  env PATH="$RDIR/down/lab:$PATH" "$BOX" info work --remote lab
for c in "rm lab:work --force" "snapshot rm lab:work x" "wait-ready lab:work" "info lab:work --json"; do
  # shellcheck disable=SC2086  # words of a command line
  check "a remote in the name is refused, pointing to --remote: box $c (#307)" 2 "add: --remote lab" "$BOX" $c
done
check "rm: Incus's reason is the last line it wrote, not a warning before it (#307)" 0 'incus said "Error: busy"' \
  rms FAKE_REFUSE=1 FAKE_REASON=$'a warning\nError: busy' -- work --force
check "rm: a second name is refused, never deleted unchecked (#307)" 2 "takes one box" rms -- work other --force
check "rm: ...and nothing was deleted (#307)" 0 "" grep -qx 0 "$RDIR/tries"
rm -rf "$RDIR"

# --- wait-ready (#310) ------------------------------------------------------
# The stub's agent is up from the FAKE_AGENT_AFTER'th look at the state on; until then
# the box is in FAKE_STATE. Its stream tells of the box every 0.1 seconds, or with
# FAKE_EVENT_AT once, that many seconds after its start (#339). It answers
# is-system-running from FAKE_SYSTEM, a word a call, the last one staying.
WRDIR="$(mktemp -d)"
cat > "$WRDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$WRLOG"
case "$*" in
  "config get "*" user.box.unfinished") echo "${FAKE_MARK:-}"; exit 0 ;;
  "config get --expanded work user.box")
    if [ -n "${FAKE_INCUS_HANGS:-}" ]; then exec sleep 30; fi
    [ -z "${FAKE_REFUSED:-}" ] || exit 1
    echo "${FAKE_TAG-1}" ;;
  "--debug monitor --type=lifecycle --format json")
    [ "$(grep -c '^--debug' "$WRLOG")" -gt "${FAKE_REFUSED:-0}" ] || { echo "Error: no $(printf '\033')[1mdaemon"; exit 1; }
    [ -z "${FAKE_MONITOR_HANGS:-}" ] || exec sleep 30
    echo $$ >> "$WRLOG.monitors"
    echo "level=debug msg=\"${FAKE_CONNECTED:-Connected to the websocket}: ws://unix.socket/1.0/events\""
    said() { echo "{\"metadata\":{\"action\":\"instance-$1\",\"name\":\"$2\",\"source\":\"/1.0/instances/$2\"}}"; }
    if [ -n "${FAKE_EVENT_AT:-}" ]; then
      said agent-started work2; said exec work
      /bin/sleep "$FAKE_EVENT_AT"; : > "$WRLOG.up"; [ -n "${FAKE_NO_EVENT:-}" ] || said agent-started work; exec sleep 30
    fi
    while /bin/sleep 0.1; do said agent-started work; done ;;
  "list ^work$ --format csv --columns s,user.box,user.box.id")
    if [ -n "${FAKE_INCUS_HANGS:-}" ]; then exec sleep 30; fi
    [ -z "${FAKE_WARNS:-}" ] || { trap 'echo "Warning: old client" >&2' EXIT; }
    /bin/sleep "${FAKE_LIST_SLOW:-0}"
    [ -z "${FAKE_ABSENT:-}" ] || exit 0
    if [ "$(grep -c 'user.box.id$' "$WRLOG")" -ge "${FAKE_AGENT_AFTER:-1}" ]; then echo "RUNNING,${FAKE_TAG-1},"; exit; fi
    case "${FAKE_STATE:-RUNNING}" in
      GONE) [ "$(grep -c 'user.box.id$' "$WRLOG")" -gt 1 ] || echo RUNNING,1, ;;
      DEAD) printf 'a warning\nError: no \033[1mdaemon\n' >&2; exit 1 ;; HANG) echo $$ >> "$WRLOG.pids"; exec sleep 30 ;;
      *) echo "${FAKE_STATE:-RUNNING},${FAKE_TAG-1}," ;; esac ;;
  "list "*) echo "${FAKE_STATE:-RUNNING}" ;;
  "file pull work/etc/passwd /dev/stdout")
    n="$(grep -c '^file pull' "$WRLOG")"
    if [ "$n" -le "${FAKE_AGENT_HANGS:-0}" ]; then echo $$ >> "$WRLOG.pids"; exec sleep 30; fi
    { [ -z "${FAKE_EVENT_AT:-}" ] || [ -e "$WRLOG.up" ]; } && [ "$(grep -c 'user.box.id$' "$WRLOG")" -ge "${FAKE_AGENT_AFTER:-1}" ] ||
      { off="VM agent isn't currently running"; echo "Error: Failed getting instance SFTP connection: ${FAKE_PULL_SAYS:-$off}" >&2; exit 1; } ;;
  "exec work -- systemctl is-system-running --wait")
    # shellcheck disable=SC2206
    w=(${FAKE_SYSTEM:-running}); n="$(grep -c is-system-running "$WRLOG")"
    [ "$n" -le "${#w[@]}" ] || n="${#w[@]}"; w="${w[$((n - 1))]}"
    [ "$w" != CUT ] || exit 1
    if [ "$w" = MUTE ]; then echo $$ >> "$WRLOG.pids"; exec sleep 30; fi
    if [ "$w" = HANG ]; then echo starting; echo $$ >> "$WRLOG.pids"; exec sleep 30; fi
    echo "$w"; [ "$w" = running ] ;;
esac
SHIM
chmod +x "$WRDIR/incus"
# shellcheck disable=SC2016  # bin/box's
sed 's/rest=$((30 - /rest=$((1 - /; s/left < 15 ? left : 15/left < 5 ? left : 5/; s/bounded 15 /bounded 4 /; '"s|^\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$WRDIR/box"; chmod +x "$WRDIR/box"
wready() {   # wready [VAR=val ...] -- [flags]
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  : > "$WRDIR/log"; rm -f "$WRDIR/log.up"
  env PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" "${e[@]+"${e[@]}"}" "$WRDIR/box" wait-ready work "$@" </dev/null 2>&1
}
wr_lacks() { ! grep -q -- "$1" "$WRDIR/log"; }
check "wait-ready: a box that takes exec is ready (#310)" 0 "ready: work" wready --
check "wait-ready: ...and its boot was not asked about (#310)" 0 "" wr_lacks is-system-running
check "wait-ready: one whose agent answers later is waited for (#310)" 0 "ready: work" wready FAKE_AGENT_AFTER=3 --
check "wait-ready: ...asked until then (#310)" 0 "3" grep -c 'user.box.id$' "$WRDIR/log"
check "wait-ready: ...and never with an exec, which can crash Incus (#339)" 0 "" wr_lacks '^exec'
wr_event() { local t=$SECONDS; wready FAKE_EVENT_AT=3 -- --timeout 20 && [ $((SECONDS - t)) -le 8 ]; }
check "wait-ready: an agent that starts is heard of, not asked for (#339)" 0 "ready: work" wr_event
check "wait-ready: ...one look before the event and one after it, whatever else happens (#339)" 0 "2" grep -c 'user.box.id$' "$WRDIR/log"
check "wait-ready: ...on one stream (#339)" 0 "1" grep -c '^--debug monitor' "$WRDIR/log"
wr_missed() { local t=$SECONDS; wready FAKE_EVENT_AT=3 FAKE_NO_EVENT=1 FAKE_PULL_SAYS="connection reset by peer" -- --timeout 40 && [ $((SECONDS - t)) -le 12 ]; }
wr_order() { grep -m2 -oE '^(--debug|list)' "$WRDIR/log" | paste -sd,; }
check "wait-ready: ...that stands before the first look (#339)" 0 "--debug,list" wr_order
wr_monitors() {   # what is left of the streams a moment later
  local p i n; for i in {1..30}; do
    n=0; while read -r p; do if kill -0 "$p" 2>/dev/null; then n=$((n + 1)); fi; done < "$WRDIR/log.monitors"
    [ "$n" -gt 0 ] || break; /bin/sleep 0.1
  done; [ -s "$WRDIR/log.monitors" ] || n="0, but none was opened"; echo "left $n;"
}
check "wait-ready: ...which is gone with box (#339)" 0 "left 0;" wr_monitors
wr_kill9() {
  local p; : > "$WRDIR/log.monitors"; : > "$WRDIR/log"; rm -f "$WRDIR/log.up"
  env PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" FAKE_EVENT_AT=20 "$WRDIR/box" wait-ready work </dev/null >/dev/null 2>&1 & p=$!
  for _ in {1..100}; do ! grep -q '^file' "$WRDIR/log" || break; /bin/sleep 0.1; done
  kill -9 "$p"; wait "$p" 2>/dev/null; wr_monitors
}
check "wait-ready: ...also after a kill -9 (#339)" 0 "left 0;" wr_kill9
check "wait-ready: a stream that words its first line differently is used all the same, later (#339)" 0 "ready: work" \
  wready FAKE_CONNECTED=Subscribed FAKE_EVENT_AT=7 -- --timeout 20
check "wait-ready: ...the same stream (#339)" 0 "1" grep -c '^--debug monitor' "$WRDIR/log"
check "wait-ready: an agent whose stop Incus missed has no event when it starts, and is found all the same (#339)" 0 "ready: work" wr_missed
check "wait-ready: an Incus whose stream hangs is exit 3 in time (#339)" 3 "within 2 seconds (Incus did not answer)" \
  wready FAKE_MONITOR_HANGS=1 -- --timeout 2
check "wait-ready: one call that hangs is given up, and the next one answers (#310)" 0 "ready: work" wready FAKE_AGENT_HANGS=1 -- --timeout 20
check "wait-ready: ...within the time that was asked for, when that is shorter (#310)" 3 "within 2 seconds" wready FAKE_AGENT_HANGS=9 -- --timeout 2
check "wait-ready: time running out is exit 3 (#310)" 3 "not ready within 1 seconds" wready FAKE_AGENT_AFTER=99 -- --timeout 1
check "wait-ready: a box that is stopped is exit 4 (#310)" 4 "is not running" wready FAKE_AGENT_AFTER=99 FAKE_STATE=STOPPED --
check "wait-ready: ...so is one that an error has paused, with what to do (#339)" 4 "Make room there (what holds it: box disk), then: box incus work -- resume {}" \
  wready FAKE_AGENT_AFTER=99 FAKE_STATE=ERROR --
check "wait-ready: ...and it was not started (#310)" 0 "" wr_lacks '^start'
check "wait-ready: a box still stopped when a short time runs out is 3, and the message says so (#310)" 3 "within 3 seconds (it is stopped or failed)" \
  env PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" FAKE_AGENT_AFTER=99999 FAKE_STATE=STOPPED "$BOX" wait-ready work --timeout 3
wr_slow() { wready FAKE_AGENT_AFTER=99 -- --timeout 1 | grep -c 'stopped or failed'; }
check "wait-ready: ...and does not say it of a slow one (#310)" 1 "0" wr_slow
wr_late() { local t=$SECONDS; wready FAKE_LIST_SLOW=3 FAKE_AGENT_HANGS=9 -- --timeout 5 || true; [ $((SECONDS - t)) -le 8 ]; }
check "wait-ready: a first list that takes long counts against --timeout (#310)" 0 "within 5 seconds" wr_late
check "wait-ready: a warning beside the list is not its answer (#310)" 0 "ready: work" wready FAKE_WARNS=1 --
check "wait-ready: a moment of STOPPED is no verdict (#310)" 0 "ready: work" wready FAKE_AGENT_AFTER=2 FAKE_STATE=STOPPED --
check "wait-ready: ...30 seconds of it are, which the copy above shortened (#310)" 1 "" cmp -s "$BOX" "$WRDIR/box"
mkdir "$WRDIR/r"; cat > "$WRDIR/r/incus" <<'SHIM'
#!/bin/sh
case "$*" in
  "config get "*" user.box.unfinished") echo "${FAKE_MARK:-}"; exit 0 ;;
  '--debug monitor lab: '*) echo "Connected to the websocket"; exec sleep 30 ;;
  'list lab: ^work$ '*) echo STOPPED,1, ;;
  "exec "*) exit 1 ;;
  "config get "*) echo 1 ;;
esac
SHIM
chmod +x "$WRDIR/r/incus"
check "wait-ready --remote: a box stopped there is exit 4 too (#310)" 4 "is not running" \
  env PATH="$WRDIR/r:$PATH" "$WRDIR/box" wait-ready work --remote lab --timeout 5
check "wait-ready --booted: waits for the guest's systemd (#310)" 0 "ready: work" wready -- --booted
check "wait-ready --booted: ...inside the guest, in one call (#310)" 0 "1" grep -c 'is-system-running --wait' "$WRDIR/log"
check "wait-ready --booted: a degraded system has booted, and is named (#310)" 0 "some of its units failed" \
  wready FAKE_SYSTEM=degraded -- --booted
check "wait-ready --booted: a guest that reboots meanwhile is waited for again (#310)" 0 "ready: work" \
  wready FAKE_SYSTEM="CUT running" -- --booted
wr_nobus() { local t=$SECONDS; wready FAKE_EVENT_AT=0 FAKE_SYSTEM="CUT running" -- --booted --timeout 40 && [ $((SECONDS - t)) -le 10 ]; }
check "wait-ready --booted: ...soon, where no event comes: a container's systemd that is not up yet (#339)" 0 "ready: work" wr_nobus
check "wait-ready --booted: a system that never gets there is exit 3, with its word (#310)" 3 "its system says: maintenance" \
  wready FAKE_SYSTEM=maintenance -- --booted --timeout 3
wr_word() { wready FAKE_SYSTEM="$1" -- --booted --timeout 3; }
check "wait-ready --booted: only a short word of the guest's answer is printed (#310)" 3 "its system says: mmainten)" \
  wr_word $'\033[1mMAINmainten'
wr_long() { local o; o="$(wr_word "$(printf 'a%.0s' {1..5000})")"; [ "${#o}" -lt 200 ]; }
check "wait-ready --booted: ...however long that is (#310)" 0 "" wr_long
wr_left() {   # the calls still alive once box has given its answer
  local p n=0; : > "$WRDIR/log.pids"
  wready FAKE_SYSTEM="$1" -- --booted --timeout 4
  while read -r p; do if kill -0 "$p" 2>/dev/null; then n=$((n + 1)); kill "$p"; fi; done < "$WRDIR/log.pids"
  echo "asked $(wc -l < "$WRDIR/log.pids"), left $n"
}
check "wait-ready --booted: a guest that answers and hangs is not waited for longer (#310)" 0 "its system says: starting" wr_left HANG
check "wait-ready --booted: ...and leaves no call behind (#310)" 0 "asked 1, left 0" wr_left HANG
# Each call of the wait is held open in turn, and box's process group is stopped
# meanwhile: box ends at once, with the signal's status, and its call with it.
wr_stopped() {   # wr_stopped <signal> [VAR=val ...] -- [flags]
  local sig="$1" p i n=0 rc=0 t; shift
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  : > "$WRDIR/log"; : > "$WRDIR/log.pids"
  # The caller reads box's stderr to its end: a call left behind must not hold it.
  rm -f "$WRDIR/err"; mkfifo "$WRDIR/err"; cat "$WRDIR/err" >/dev/null & local reader=$!
  # A script's background job ignores INT, which a job in a terminal does not.
  setsid env --default-signal=INT PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" "${e[@]+"${e[@]}"}" \
    "$WRDIR/box" wait-ready work --timeout 25 "$@" </dev/null >/dev/null 2>"$WRDIR/err" & p=$!
  for i in {1..100}; do [ ! -s "$WRDIR/log.pids" ] || break; /bin/sleep 0.1; done
  t=$SECONDS; kill -s "$sig" -- "${WR_ALONE--}$p"; wait "$p" || rc=$?; wait "$reader"
  [ $((SECONDS - t)) -lt 10 ] || echo "box took $((SECONDS - t)) seconds"
  for i in {1..50}; do   # the call has a moment to go
    n=0; while read -r p; do if kill -0 "$p" 2>/dev/null; then n=$((n + 1)); fi; done < "$WRDIR/log.pids"
    [ "$n" -gt 0 ] || break; /bin/sleep 0.1
  done
  echo "asked $(wc -l < "$WRDIR/log.pids"), exit $rc, left $n"
}
check "wait-ready: ^C ends it and its call to the guest (#310)" 0 "asked 1, exit 130, left 0" wr_stopped INT FAKE_AGENT_HANGS=1 --
check "wait-ready: ...so does the caller's TERM (#310)" 0 "asked 1, exit 143, left 0" wr_stopped TERM FAKE_AGENT_HANGS=1 --
check "wait-ready: ...and a terminal that closes (#310)" 0 "asked 1, exit 129, left 0" wr_stopped HUP FAKE_AGENT_HANGS=1 --
wr_alone() {   # and the caller, who reads stderr to its end, is free as fast
  local o; o="$(WR_ALONE="" wr_stopped TERM "$@")"; echo "$o"; [[ "$o" != *"box took"* ]]
}
check "wait-ready: TERM to box alone ends it as fast (#310)" 0 "exit 143" wr_alone FAKE_AGENT_HANGS=1 --
check "wait-ready --booted: ...and there too (#310)" 0 "exit 143" wr_alone FAKE_SYSTEM=MUTE -- --booted
check "wait-ready --booted: ^C ends the call that waits for the boot (#310)" 0 "asked 1, exit 130, left 0" \
  wr_stopped INT FAKE_SYSTEM=MUTE -- --booted
check "wait-ready --booted: ...so does TERM (#310)" 0 "asked 1, exit 143, left 0" wr_stopped TERM FAKE_SYSTEM=MUTE -- --booted
wr_bounded() {   # an Incus that never answers, against --timeout 2: 'timeout' would give 124
  : > "$WRDIR/log"
  timeout 20 env PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" "$@" "$WRDIR/box" wait-ready work --timeout 2 </dev/null 2>&1
}
check "wait-ready: an Incus that hangs on the first question is exit 3 in time (#310)" 3 "within 2 seconds (Incus did not answer: box: 'incus list' was ended" \
  wr_bounded FAKE_INCUS_HANGS=1
check "wait-ready: ...so is one that hangs on the state (#310)" 3 "within 2 seconds (Incus did not answer: box: 'incus list' was ended" \
  wr_bounded FAKE_AGENT_AFTER=99999 FAKE_STATE=HANG
check "wait-ready: an Incus that fails is named at the end, with its last line (#310)" 3 "(Incus did not answer: Error: no [1mdaemon)" \
  wr_bounded FAKE_AGENT_AFTER=99999 FAKE_STATE=DEAD
check "wait-ready: a box that is deleted meanwhile is exit 1, as at the start (#310)" 1 "there is no box called work any more" \
  wr_bounded FAKE_AGENT_AFTER=99999 FAKE_STATE=GONE
check "wait-ready: TERM ends the call for the state too (#310)" 0 "asked 1, exit 143, left 0" \
  wr_stopped TERM FAKE_AGENT_AFTER=99999 FAKE_STATE=HANG --
mkdir "$WRDIR/l" "$WRDIR/none"; LONG="$(printf 'a%.0s' {1..63})"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\ncase "$*" in *monitor*) echo "Connected to the websocket"; exec sleep 9 ;; *"^%s$ "*) echo RUNNING,1, ;; esac\n' "$LONG" > "$WRDIR/l/incus"; chmod +x "$WRDIR/l/incus"
check "wait-ready: a name of 63 characters, Incus's longest, is found (#310)" 0 "ready: $LONG" \
  env PATH="$WRDIR/l:$PATH" "$BOX" wait-ready "$LONG" --timeout 3
ln -s /usr/bin/* "$WRDIR/none/"; rm -f "$WRDIR/none/incus"
check "wait-ready: no incus command ends it at once (#310)" 1 "there is no incus command here" \
  timeout 15 env PATH="$WRDIR/none" "$BOX" wait-ready work
check "wait-ready: somebody else's instance is refused (#310)" 1 "no such box: work" wready FAKE_TAG= --
check "wait-ready: ...and a name that the list does not have (#310)" 1 "no such box: work" wready FAKE_ABSENT=1 --
check "wait-ready: an Incus that refuses the connection first is waited for (#310)" 0 "ready: work" wready FAKE_REFUSED=2 --
check "wait-ready: ...and one that never takes it is exit 3, not 'no such box' (#310)" 3 "(Incus did not answer: Error: no [1mdaemon)" \
  wready FAKE_REFUSED=999 -- --timeout 2
check "wait-ready: an empty --timeout is refused (#310)" 2 "--timeout needs a value" wready -- --timeout ""
check "wait-ready: no name is a usage error (#310)" 2 "usage: box wait-ready" "$BOX" wait-ready
check "wait-ready: --timeout wants seconds (#310)" 2 "whole seconds" wready -- --timeout 5m
check "wait-ready: ...at least one (#310)" 2 "whole seconds" wready -- --timeout 0
check "wait-ready: a second name is a usage error (#310)" 2 "usage: box wait-ready" wready -- other
check "wait-ready: its flags are refused elsewhere (#310)" 2 "'box wait-ready' flags" "$BOX" list --booted
check "help: names wait-ready's exit statuses (#310)" 0 "3, 4  'box wait-ready', and the wait of start" "$BOX" help
check "help: ...and its flags (#310)" 0 "--timeout <seconds>" "$BOX" help

# --- start, restart and restore wait (#336) ---------------------------------
started() {   # started [VAR=val ...] -- <box args...>
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  : > "$WRDIR/log"
  env PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" "${e[@]+"${e[@]}"}" "$WRDIR/box" "$@" </dev/null 2>&1
}
asked() { grep -c 'user.box.id$' "$WRDIR/log"; }
for c in "start work" "restart work" "restore work s1 --force"; do
  was=RUNNING; [ "$c" != "start work" ] || was=STOPPED
  # shellcheck disable=SC2086  # words of a command line
  check "$c: returns when box exec works (#336)" 0 "ready: work" started FAKE_AGENT_AFTER=2 FAKE_STATE=$was -- $c
  check "$c: ...asked until then (#336)" 0 "2" asked
  # shellcheck disable=SC2086
  check "$c --no-wait: returns at once (#336)" 0 "ed work" started FAKE_AGENT_AFTER=99 FAKE_STATE=$was -- $c --no-wait
  check "$c --no-wait: ...and asks nothing (#336)" 1 "0" asked
done
check "start: a box that stops again is exit 4 (#336)" 4 "the start itself worked, and work is left as it is. To wait again: box wait-ready work" \
  started FAKE_AGENT_AFTER=99 FAKE_STATE=STOPPED -- start work
check "start --remote: ...and the hint names the remote (#336)" 4 "To wait again: box wait-ready work --remote lab" \
  env PATH="$WRDIR/r:$PATH" "$WRDIR/box" start work --remote lab
check "restore: a box that was stopped stays so, and is not waited for (#336)" 0 "restored work" \
  started FAKE_AGENT_AFTER=99 FAKE_STATE=STOPPED -- restore work s1 --force
check "restore: ...not one call (#336)" 1 "0" asked
check "--no-wait is refused elsewhere (#336)" 2 "--no-wait is for" "$BOX" down work --no-wait
check "help: ...and is named (#336)" 0 "--no-wait" "$BOX" help
start_ctrl_c() {   # ^C while box waits: the group is stopped, as a terminal does it
  local p rc=0; : > "$WRDIR/log"; : > "$WRDIR/log.pids"
  setsid env --default-signal=INT PATH="$WRDIR:$PATH" WRLOG="$WRDIR/log" FAKE_AGENT_HANGS=1 FAKE_STATE=STOPPED \
    "$WRDIR/box" start work </dev/null >"$WRDIR/out" 2>&1 & p=$!
  for _ in {1..100}; do [ ! -s "$WRDIR/log.pids" ] || break; /bin/sleep 0.1; done
  kill -s INT -- "-$p"; wait "$p" || rc=$?
  cat "$WRDIR/out"; return "$rc"
}
check "start: ^C ends the wait, and it was said before that the box is started (#336)" 130 "box: started work" start_ctrl_c

# --- what was cut off (#349) ------------------------------------------------
check "start: a box that runs already is a success, and waited for (#349)" 0 "box: work is already running." started -- start work
check "start: ...Incus is not asked to start it (#349)" 1 "" grep '^start ' "$WRDIR/log"
for c in "start work" "restart work" "restore work s1 --force" "snapshot work a" "snapshot rm work a" "export work $WRDIR/x"; do
  # shellcheck disable=SC2086  # words of a command line
  check "$c: a box that is not finished is refused, with the way out (#349)" 1 "work is not finished: 'box import' is still making it, or was ended too early. If it was, remove it: box rm work" \
    started FAKE_MARK=import FAKE_STATE=STOPPED -- $c
  check "$c: ...and nothing is done to it (#349)" 1 "" grep -E '^(start|restart|snapshot|export) ' "$WRDIR/log"
done
check "start --remote: ...and there too (#349)" 1 "'box new' is still making it, or was ended too early. If it was, remove it: box rm work --remote lab" \
  env FAKE_MARK=clone PATH="$WRDIR/r:$PATH" "$WRDIR/box" start work --remote lab
# A restore that was cut off left the box stopped, with a note of its last start.
cat > "$WRDIR/restore" <<'SHIM'
#!/usr/bin/env bash
case "$*" in
  "list ^work$ --format csv --columns s,l") echo "${FAKE_STATE:-RUNNING},2026/12/29 04:31 UTC"; exit ;;
  "config get work user.box.restoring") echo "${FAKE_NOTE:-}"; exit ;;
  "snapshot restore "*) echo "$*" >> "$WRLOG"; exit "${FAKE_RESTORE_RC:-0}" ;;
esac
exec "$WRDIR/incus" "$@"
SHIM
mkdir "$WRDIR/again"; mv "$WRDIR/restore" "$WRDIR/again/incus"; chmod +x "$WRDIR/again/incus"
# shellcheck disable=SC2317,SC2329  # check calls it
again() { started PATH="$WRDIR/again:$WRDIR:$PATH" WRDIR="$WRDIR" "$@" -- restore work s1 --force; }
check "restore: a running box notes when it was started (#349)" 0 "restored work" again
check "restore: ...before Incus is asked (#349)" 0 "" awk '/^config set work user.box.restoring=2026\/12\/29 04:31 UTC/ { n = NR } /^snapshot restore/ { r = NR } END { exit !(n && r && n < r) }' "$WRDIR/log"
check "restore: ...and is not started by box: Incus does that (#349)" 1 "" grep '^start ' "$WRDIR/log"
check "restore: the one after a cut starts the box again (#349)" 0 "ran before a restore that was cut off, so it is started" again FAKE_STATE=STOPPED FAKE_NOTE="2026/12/29 04:31 UTC"
check "restore: ...really (#349)" 0 "start work" grep '^start ' "$WRDIR/log"
check "restore: a box that was started since, and stopped, stays so (#349)" 0 "box: work is stopped. To start it: box start work" again FAKE_STATE=STOPPED FAKE_NOTE="2026/12/28 10:00 UTC"
check "restore: ...really (#349)" 1 "" grep '^start ' "$WRDIR/log"
check "restore: one that fails while the box runs on takes its note back (#349)" 1 "" again FAKE_RESTORE_RC=1
check "restore: ...really (#349)" 0 "" grep -q '^config unset work user.box.restoring' "$WRDIR/log"
rm -rf "$WRDIR"

# --- a stop that the guest can hear, and nobody else's stdin (#338) -----------
# The stub writes down each call, with '< pipe' where it got the caller's stdin.
HS="$(mktemp -d)"
cat > "$HS/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
in=""; [ "$(readlink "/proc/$$/fd/0")" != "$(cat "$HS/pipe" 2>/dev/null)" ] || in=" < pipe"
printf '%s\n' "$*$in" >> "$HS/log"
case "$*" in
  "config get --expanded "*) echo 1 ;;
  "--debug monitor "*) echo "Connected to the websocket"; exec sleep 30 ;;
  "file pull "*) [ -z "${FAKE_MUTE:-}" ] ;;
  "list "*"--columns s,user.box,user.box.id") echo "RUNNING,1," ;;
  "list "*"--columns t") echo "${FAKE_TYPE:-VIRTUAL-MACHINE}" ;;
  "list "*"--columns s") echo "${FAKE_STATE:-RUNNING}" ;;
  "list "*"--columns nstS,user.box.unfinished") printf 'one,RUNNING,VIRTUAL-MACHINE,0\ntwo,RUNNING,VIRTUAL-MACHINE,0\n' ;;
  "list "*volatile.uuid) echo "work,u1" ;;
  "exec "*"getent passwd"*) echo "ann:x:1000:1000::/home/ann:/bin/bash" ;;
  "exec "*"echo d; else echo f"*) echo f ;;
  "exec "*mktemp*) echo /root/.box-cp.x ;;
  "exec "*"cloud-init status --wait"*) echo 0 ;;
esac
SHIM
chmod +x "$HS/incus"
hears() {   # hears [VAR=val ...] -- <box args...>: box, then the calls that matter in their order
  local e=() rc=0; while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$HS/log" "$HS/pipe"
  env HS="$HS" PATH="$HS:$PATH" "${e[@]+"${e[@]}"}" "$BOX" "$@" </dev/null >/dev/null 2>&1 || rc=$?
  grep -oE '^(stop|restart|exec [a-z:]+ -- (true|systemctl)).*' "$HS/log" | paste -sd,; return "$rc"
}
is_just() { local want="$1" got; shift; got="$("$@")"; echo "$got"; [ "$got" = "$want" ]; }
LOGIND="systemctl start systemd-logind.service"
check "down: a VM's login service is up before the button is pressed (#338)" 0 "" is_just "exec work -- $LOGIND,stop work" hears -- down work
check "restart: ...there too (#338)" 0 "exec work -- $LOGIND,restart work" hears -- restart work --no-wait
check "down all: ...for each box (#338)" 0 "exec one -- $LOGIND,stop one,exec two -- $LOGIND,stop two" hears -- down all
check "down --remote: ...on that remote (#338)" 0 "exec lab:work -- $LOGIND,stop lab:work" hears -- down work --remote lab
check "down: a guest that does not answer is stopped as it is, without an exec (#338, #339)" 0 "" is_just "stop work" hears FAKE_MUTE=1 -- down work
check "down --force: asks nothing of the guest (#338)" 0 "" is_just "stop --force work" hears -- down work --force
check "down all --force: ...neither (#338)" 0 "" is_just "stop --force one,stop --force two" hears -- down all --force
check "down: ...nor of a container (#338)" 0 "" is_just "stop work" hears FAKE_TYPE=CONTAINER -- down work

got_stdin() {   # got_stdin <box args...>: the calls that got the caller's stdin, an open pipe
  rm -f "$HS/log" "$HS/fifo"; mkfifo "$HS/fifo"
  ( exec 0<>"$HS/fifo"; readlink "/proc/self/fd/0" > "$HS/pipe"
    env HS="$HS" PATH="$HS:$PATH" timeout 60 "$BOX" "$@" >/dev/null 2>&1 ) || true
  [ -s "$HS/log" ] || echo "NO CALL"
  sed -n 's/ < pipe$//p' "$HS/log"
}
# Every verb of the table is here: one that takes no input, or one that passes it on.
NO_INPUT="new list info checkup snapshot restore export import rename down start restart wait-ready rm socket gpu help"
TAKES_INPUT="exec shell root cp incus expose disk doctor setup-host updates teardown-host grant revoke uninstall"
all_verbs() { sed -n '/^CMDS=(/,/^)/s/^  "\([a-z-]*\)^.*/\1/p' "$BOX" | sort | paste -sd' '; }
# shellcheck disable=SC2086  # two lists of words
check "stdin: this test knows every verb (#338)" 0 "" is_just "$(printf '%s\n' $NO_INPUT $TAKES_INPUT | sort | paste -sd' ')" all_verbs
takes_input() { sed -n '/^# The caller.s stdin is for/,/^esac/s/^  \([a-z|-]*\)) ;;$/\1/p' "$BOX" | tr '|' ' '; }
check "stdin: ...and box passes it on for these alone (#338)" 0 "" is_just "$TAKES_INPUT" takes_input
for c in "new --name w --container" "new --name w --from work" "list" "info work" "checkup work" "snapshot work a" "snapshot rm work a --force" \
         "restore work a --force" "rename work w" "down work" "down all" "start work" "start all" "restart work" "wait-ready work" "rm work --force" \
         "socket work --remove"; do
  # shellcheck disable=SC2086  # words of a command line
  check "stdin: no call of 'box $c' gets it (#338)" 0 "" is_just "" got_stdin $c
done
check "stdin: ...nor of 'box export' (#338)" 0 "" is_just "" env FAKE_STATE=STOPPED bash -c "$(declare -f got_stdin); HS='$HS' BOX='$BOX'; got_stdin export work '$HS/x'"
check "stdin: 'box exec' gives it to the command alone (#338)" 0 "" is_just "exec work -- runuser -u ann -- env SHELL=/bin/bash bash -lc cd ~ && exec \"\$@\" _ job" got_stdin exec --user ann work -- job
check "stdin: ...'box shell' too (#338)" 0 "" is_just "exec work -- bash -l" got_stdin shell work
check "stdin: ...'box incus' too (#338)" 0 "" is_just "config show work" got_stdin incus work -- config show
echo x > "$HS/f"; mkdir "$HS/d"
for c in "cp $HS/f work:f" "cp $HS/d work:d" "cp work:f $HS/g" "cp work:f -"; do
  # shellcheck disable=SC2086
  check "stdin: ...and no call of 'box ${c//$HS\//}' (#338)" 0 "" is_just "" got_stdin $c
done
check "stdin: 'box cp -' gives it to the push (#338)" 0 "file push" got_stdin cp - work:f
rm -rf "$HS"

# A 'timeout' for the front of PATH that makes every limit of box one second, and
# five for the disk figures, whose stub does some work (#340).
quick_limits() {   # quick_limits <directory>
  mkdir -p "$1"
  # shellcheck disable=SC2016  # expands in the stub
  printf '#!/bin/bash\n[ "$1" != --foreground ] || { l=1; [ "$6" != query ] || l=5; set -- --foreground -k 5 $l "${@:5}"; }\nexec /usr/bin/timeout "$@"\n' > "$1/timeout"
  chmod +x "$1/timeout"
}

# --- expose (#324): a private door over 'incus exec' --------------------------
# Incus's client is a stub that runs the command here instead of in a box; the
# listener, the relay and the server are the real ones.
DR="$(mktemp -d)"; mkdir -p "$DR/bin" "$DR/run" "$DR/shares" "$DR/none"
cat > "$DR/bin/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" | head -1 >> "$DR/log"
case "$*" in
  "config get --expanded "*" user.box") echo 1 ;;
  "list "*"columns s") echo RUNNING ;;
  "exec "*) [ -z "${FAKE_NO_EXEC:-}" ] || { echo "Error: no agent" >&2; exit 1; }
    [ ! -e "$DR/slow" ] || { echo + >> "$DR/slow"; sleep 0.3; echo - >> "$DR/slow"; }
    while [ "$1" != -- ]; do shift; done; shift; exec "$@" ;;
esac
SHIM
# The tenant's half: box as somebody whom sudo has started.
cat > "$DR/bin/sudo" <<'SHIM'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "$DR/log"
case "$*" in *" -l "*) exit 0 ;; esac
while [ "$1" != -- ]; do shift; done; shift 2
SUDO_USER=boxmember BOX_SHARE_DIR="$DR/shares" exec "$BOX" "$@"
SHIM
chmod +x "$DR/bin/incus" "$DR/bin/sudo"; : > "$DR/shares/$(id -un)"
# A server that sends everything back, and "end" once the client has finished.
cat > "$DR/server" <<'PERL'
use IO::Socket::INET; $SIG{CHLD} = "IGNORE"; $| = 1;
my $l = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 50) or die;
my $free = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => 0, Listen => 1) or die;   # a port nobody has
print $l->sockport, " ", $free->sockport, "\n"; close $free; close STDOUT;
while (my $c = $l->accept) { next if fork; my $b; while (sysread($c, $b, 65536)) { syswrite($c, $b) } syswrite($c, "end"); exit }
PERL
# client <socket or port>: stdin there, what comes back to stdout. With HOLD it
# keeps the connection open, and says how that ended.
cat > "$DR/client" <<'PERL'
use IO::Socket::UNIX; use IO::Socket::INET; my $b;
my $s = $ARGV[0] =~ /^\d+$/ ? IO::Socket::INET->new("127.0.0.1:$ARGV[0]") : IO::Socket::UNIX->new($ARGV[0]);
$s or do { print "no door\n"; exit 1 };
if ($ENV{HOLD}) { syswrite($s, "x"); sysread($s, $b, 1); open my $f, ">", $ENV{HOLD}; close $f; print sysread($s, $b, 1) ? "more\n" : "cut\n"; exit }
if (!fork) { while (sysread(STDIN, $b, 65536)) { my $o = 0; $o += syswrite($s, $b, length($b) - $o, $o) while $o < length $b } shutdown($s, 1); exit }
while (sysread($s, $b, 65536)) { syswrite(STDOUT, $b) }
PERL
perl "$DR/server" > "$DR/port" & DRSRV=$!
for _ in $(seq 100); do [ ! -s "$DR/port" ] || break; sleep 0.05; done
read -r DP DF < "$DR/port" || true; DS="$DR/run/box/work-$DP.sock"
DRENV=(env DR="$DR" BOX="$BOX" BOX_SHARE_DIR="$DR/none" XDG_RUNTIME_DIR="$DR/run" PATH="$DR/bin:$PATH")
drenv() { "${DRENV[@]}" "$@"; }
# door <arguments of box>: opens one, in $DRPID, and returns when it is open.
door() {
  : > "$DR/log"; : > "$DR/said"
  "${DRENV[@]}" "$BOX" "$@" > "$DR/said" 2>&1 </dev/null & DRPID=$!   # no function, or that is what a signal ends
  for _ in $(seq 200); do ! grep -q 'until Ctrl-C' "$DR/said" || break; kill -0 "$DRPID" 2>/dev/null || break; sleep 0.05; done
  sleep 0.2
}
shut() { kill "-${1:-TERM}" "$DRPID" 2>/dev/null; wait "$DRPID" 2>/dev/null; DRRC=$?; }
no_door() {   # no_door: within three seconds nothing of a door runs any more
  local _; for _ in $(seq 30); do pgrep -f "[A]F_INET, pack_sockaddr_in.* $DP\$" >/dev/null || pgrep -f "socket-activate.*$DR" >/dev/null || return 0; sleep 0.1; done
  pgrep -af "[A]F_INET|socket-activate"; return 1
}
head -c 3000000 /dev/urandom > "$DR/data"
cp "$DR/data" "$DR/want"; printf end >> "$DR/want"
echoed() { perl "$DR/client" "$1" < "$DR/data" | cmp - "$DR/want"; }
many() { local i p=(); for i in $(seq 12); do echoed "$1" & p+=($!); done; for i in "${p[@]}"; do wait "$i" || return 1; done; }
asleep() {   # what of a door runs on its own in one idle second: each time that a process wakes counts as a switch
  local p b=(); switches() { awk '/^voluntary/ { print $2 }' "/proc/$1/status" 2>/dev/null; }
  sleep 0.5; for p in $(pgrep -g "$(ps -o pgid= -p "$DRPID" | tr -d ' ')" 2>/dev/null); do
    { tr '\0' ' ' < "/proc/$p/environ"; } 2>/dev/null | grep -qF "DR=$DR" && b[p]="$(switches "$p")"; done
  [ "${#b[@]}" -ge 3 ] || { echo "found only ${#b[@]} processes"; return 1; }
  sleep 2.2; local out=""; for p in "${!b[@]}"; do [ "$(switches "$p")" = "${b[p]}" ] || out+="$(tr '\0' ' ' < "/proc/$p/cmdline") "; done
  echo "[$out]"
}
held() {   # held <signal>: what a client with an open connection sees when box gets it
  rm -f "$DR/holds"; HOLD="$DR/holds" perl "$DR/client" "$DS" > "$DR/held" & local c=$!
  for _ in $(seq 100); do [ ! -e "$DR/holds" ] || break; sleep 0.05; done
  shut "$1"; wait "$c"
}
for who in own tenant; do
  as=(); [ "$who" = own ] || as=(--as stage)
  door "${as[@]}" expose work "$DP"
  check "expose, $who: prints the ssh line (#324)" 0 "ssh -L $DP:$DS $(id -un)@" cat "$DR/said"
  check "expose, $who: the socket is its caller's alone (#324)" 0 "700 600" echo "$(stat -c %a "$DR/run/box" "$DS" | paste -sd' ')"
  check "expose, $who: a server on 127.0.0.1 is reached, and binary data and a half-closed end come through (#324)" 0 "" echoed "$DS"
  check "expose, $who: ...on twelve connections at once (#324)" 0 "" many "$DS"
  : > "$DR/slow"
  check "expose, $who: ...and when a start takes long (#324)" 0 "" many "$DS"
  # shellcheck disable=SC2016  # awk's
  check "expose, $who: ...with four that start at once, and no more (#324)" 0 "[4]" \
    awk '{ n += ($1 == "+") ? 1 : -1; if (n > m) m = n } END { print "[" m "]" }' "$DR/slow"
  rm "$DR/slow"
  [ "$who" = own ] || check "expose, $who: ...by one sudo for all of them (#324)" 0 "1" grep -c -- --door-serve "$DR/log"
  check "expose, $who: a second door to the port is refused (#324)" 1 "you have a door to port $DP of work open already" drenv "$BOX" "${as[@]}" expose work "$DP"
  check "expose, $who: ...and the first one still works (#324)" 0 "" echoed "$DS"
  check "expose, $who: Incus is asked and entered, and nothing is changed (#324)" 1 "" grep -vE '^(sudo |config get |list |exec work -T -- perl )' "$DR/log"
  held KILL
  check "expose, $who: kill -9 cuts the open connections (#324)" 0 "cut" cat "$DR/held"
  check "expose, $who: ...and nothing runs on (#324)" 0 "" no_door
  door "${as[@]}" expose work "$DP"
  # Debian's tail sleeps. That of Ubuntu 26.04, where CI runs this, is another
  # program and looks once a second: box does not run there.
  if [[ "$(tail --version 2>/dev/null)" == *"GNU coreutils"* ]]; then
    check "expose, $who: nothing of an open door looks at a clock (#324)" 0 "[]" asleep
  else echo "skip: expose, $who: nothing of an open door looks at a clock: no GNU tail here (#324)"; fi
  check "expose, $who: the socket that it left does not block the next door (#324)" 0 "" echoed "$DS"
  held TERM
  check "expose, $who: a TERM cuts them too (#324)" 0 "cut" cat "$DR/held"
  check "expose, $who: ...and is what box ends with (#324)" 0 "[143]" echo "[$DRRC]"
  check "expose, $who: ...leaving no file (#324)" 0 "[]" echo "[$(ls -A "$DR/run/box")]"
  check "expose, $who: ...and no process (#324)" 0 "" no_door
  door "${as[@]}" expose work "$DP" --tcp "$DF"
  check "expose --tcp, $who: says who can reach it (#324)" 0 "WARNING: every user of this host can reach it" cat "$DR/said"
  check "expose --tcp, $who: works on the host's port (#324)" 0 "" echoed "$DF"
  check "expose --tcp, $who: a port that is taken is an error (#324)" 1 "could not listen on 127.0.0.1:$DF" drenv "$BOX" "${as[@]}" expose work "$DP" --tcp "$DF"
  shut
done
dr_pipe() { drenv timeout 10 "$BOX" expose work "$DP" 2>&1 </dev/null | sed -n '3q'; echo "${PIPESTATUS[0]}"; }
check "expose: ends when nobody reads what it says, as after a lost ssh session (#324)" 1 "" grep -x 124 <(dr_pipe)
door expose work "$DP"; dr2=$DRPID; door expose work "$DF"
check "expose: another port of the box at the same time (#324)" 0 "" test -S "$DR/run/box/work-$DF.sock"
dr_refused() { perl "$DR/client" "$DR/run/box/work-$DF.sock" </dev/null; sleep 0.3; cat "$DR/said"; }
check "expose: a port where nothing listens is said when the door opens (#324)" 0 "nothing listens on port $DF in work yet" cat "$DR/said"
check "expose: ...and at each connection (#324)" 0 "nothing listens on port $DF in the box" \
  dr_refused
shut; DRPID=$dr2; shut
dr_nologin() { drenv env XDG_RUNTIME_DIR="$DR/nowhere" PATH="$DR/id:$DR/bin:$PATH" timeout 2 "$BOX" expose work "$DP"; }
mkdir "$DR/id"; printf '#!/bin/sh\n[ "$*" != -u ] || { echo 987654; exit; }\nexec /usr/bin/id "$@"\n' > "$DR/id/id"; chmod +x "$DR/id/id"
check "expose: without a login session the socket is in a directory of its own (#324)" 124 "box: /tmp/box-expose." dr_nologin
check "expose: ...which goes with the door (#324)" 1 "" compgen -G "/tmp/box-expose.*/work-$DP.*"
dr_noexec() { FAKE_NO_EXEC=1 drenv "$BOX" expose work "$DP"; }
check "expose: a box that cannot be entered is an error (#324)" 1 "Error: no agent" dr_noexec
for a in "--list" "--remove 3000"; do   # shellcheck disable=SC2086  # words
  check "expose $a is gone (#324)" 2 "unknown option: ${a%% *}" drenv "$BOX" expose work $a
done
check "expose: ...and so is the host port as a third word (#324)" 2 "usage: box expose <box> <port> [--tcp <host-port>]" drenv "$BOX" expose work 3000 8080
for a in 0 65536 http 08; do check "expose: '$a' is no port (#324)" 2 "a port is a number from 1 to 65535" drenv "$BOX" expose work "$a"; done
check "--tcp: on another command is refused (#324)" 2 "--tcp is a 'box expose' flag" drenv "$BOX" info work --tcp 80
check "expose: a snapshot's name is no box (#324)" 2 "is a snapshot, not a box" drenv "$BOX" expose work/a 3000
dr_astenant() { SUDO_USER=boxmember BOX_SHARE_DIR="$DR/shares" "$BOX" expose work 3000; }
check "expose: the tenant itself opens no door (#324)" 2 "not available to a shared tenant's members" dr_astenant
kill "$DRSRV"; wait "$DRSRV" 2>/dev/null; rm -rf "$DR"

# --- a box is looked up by its whole name (#309) ----------------------------
# As Incus does it: a bare word is the beginning of a name, '^' and '$' bound it,
# and what stands before a ':' is a remote. 'work' is stopped, 'work2' runs.
PXDIR="$(mktemp -d)"
cat > "$PXDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$PXDIR/log"
case "$*" in
  "config get --expanded "*" user.box")
    [ "$(grep -c 'user.box$' "$PXDIR/log")" -gt "${FAKE_TAG_BLINKS:-0}" ] || exit 1
    echo 1 ;;
  "config device get "*) exit 1 ;;
  "list user."*) [[ "$*" != *user.box=1* ]] || printf 'work,STOPPED,CONTAINER,0\nwork2,RUNNING,CONTAINER,0\n' ;;
  "list "*)
    f="$2"; case "$f" in lab:) f="$3" ;; *:*) echo "Error: no such remote" >&2; exit 1 ;; esac
    [ -z "${FAKE_LIST_HANGS:-}" ] || /bin/sleep 6
    [ -z "${FAKE_LIST_FAILS:-}" ] || exit 1
    for b in work:STOPPED: "work2:RUNNING:10.1.2.4 (eth0)"; do
      IFS=: read -r n s a <<<"$b"; [[ "$n" =~ ^${f#^} ]] || continue
      case "$*" in *"columns 4") echo "$a" ;; *"columns s") echo "$s" ;; *"columns t") echo CONTAINER ;; *n,volatile.uuid) echo "$n,u-$n" ;; esac
    done ;;
esac
SHIM
chmod +x "$PXDIR/incus"
quick_limits "$PXDIR/quick"
px() { : > "$PXDIR/log"; env PXDIR="$PXDIR" PATH="$PXDIR:$PATH" "$BOX" "$@" </dev/null 2>&1; }
px_ip() { px info work | grep '^IPV4'; }
check "info: a stopped box does not show the address of one whose name begins the same (#309)" 0 "IPV4       -" px_ip
check "expose: nor is a door opened to that one (#309)" 1 "work is STOPPED — start it: box start work" px expose work 3000
px_mute() { FAKE_LIST_FAILS=1 px expose work 3000; }
check "expose: a list that fails is Incus not answering, not a stopped box (#309)" 1 "the incus daemon is not answering" px_mute
px_blink() { FAKE_TAG_BLINKS=1 px info work; }
check "a box whose tag could not be read once is asked for again (#307)" 0 "STATE      STOPPED" px_blink
check "checkup --remote: the type is read on that remote (#309)" 0 "" px checkup work --remote lab
px_hung() { PATH="$PXDIR/quick:$PATH" FAKE_LIST_HANGS=1 px rm work --force; }
check "rm: a list that hangs is ended, and nothing is removed (#307)" 1 "could not read work from Incus" px_hung
# shellcheck disable=SC2016  # a literal in bin/box
check "bin/box: no lookup by a bare name is left (#309)" 1 "" \
  grep -nE 'incus list "?\$(1|i|n|inst|instance|target|box|name)\b' "$BOX"
rm -rf "$PXDIR"

# --- one unix socket of the host for a container box (#309) -----------------
SKDIR="$(cd "$(mktemp -d)" && pwd -P)"
cat > "$SKDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$SKDIR/log"
dev() { [ -z "$1" ] || printf '  host-socket:\n    bind: instance\n    connect: unix:%s\n    listen: unix:%s\n    type: proxy\n' "${1%:*}" "${1#*:}"; }
case "$*" in
  "config get --expanded "*" user.box") echo 1 ;;
  "config device list "*) [ -z "${FAKE_HAS:-}" ] || echo host-socket ;;
  "config device add "*) [ -z "${FAKE_REFUSES:-}" ] || { echo "Error: Proxy devices are forbidden" >&2; exit 1; } ;;
  "config device remove "*) [ -z "${FAKE_REFUSES:-}" ] || { echo "Error: not now" >&2; exit 1; } ;;
  "config show "*/dead) echo "Error: no such snapshot" >&2; exit 1 ;;
  "config show "*/*) echo devices:; dev "${FAKE_SNAP:-}"; echo 'name: s' ;;
  "config show "*) printf 'config:\n  connect: no\ndevices:\n  other:\n    connect: tcp:x\n'; dev "${FAKE_HAS:-}"; echo 'name: work' ;;
  "exec work -- sh -c "*) [ -n "${FAKE_TAKEN:-}" ] || echo free; exit "${FAKE_CUT_RC:-0}" ;;
  "list --all-projects "*) [ -z "${FAKE_LIST_FAILS:-}" ] || exit 1; printf 'idle,default,\n%s\n' "${FAKE_OTHERS:-}" ;;
  "--debug monitor "*) echo "Connected to the websocket"; exec /bin/sleep 30 ;;
  "list "*"--columns s,user.box,user.box.id") echo RUNNING,1, ;;
  "list "*"columns t") echo "${FAKE_TYPE-CONTAINER}" ;;
  "list "*"columns s") echo "${FAKE_STATE-RUNNING}" ;;
  "list user."*) [[ "$*" != *user.box=1* ]] || echo work,RUNNING,CONTAINER,0 ;;
esac
SHIM
chmod +x "$SKDIR/incus"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SKDIR/s"
ln -s "$SKDIR" "$SKDIR/link"; : > "$SKDIR/file"
sk() { : > "$SKDIR/log"; env SKDIR="$SKDIR" PATH="$SKDIR:$PATH" "$BOX" "$@" </dev/null 2>&1; }
sk_add() { sk socket work "${1:-$SKDIR/s:/srv/c.sock}"; }
sk_with() { local v="$1"; shift; env "$v" bash -c "$(declare -f sk); \"\$@\"" _ sk "$@"; }
export SKDIR BOX
sk_asked() { grep -E '^(config device (add|remove)|snapshot) ' "$SKDIR/log"; }
check "socket: a container gets one (#309)" 0 "/srv/c.sock in work → $SKDIR/s" sk_add
check "socket: ...for every program in it, and the relay is no more than the socket's owner (#309)" 0 \
  "config device add work host-socket proxy bind=instance listen=unix:/srv/c.sock connect=unix:$SKDIR/s mode=0666 security.uid=$(id -u) security.gid=$(id -g)" sk_asked
check "socket: a VM is sent to vsock (#309)" 1 "over vsock" sk_with FAKE_TYPE=VIRTUAL-MACHINE socket work "$SKDIR/s:/srv/c.sock"
check "socket: a type that cannot be read is no container (#309)" 1 "could not read the type" sk_with FAKE_TYPE= socket work "$SKDIR/s:/srv/c.sock"
check "socket: a stopped box is refused (#309)" 1 "box start work" sk_with FAKE_STATE=STOPPED socket work "$SKDIR/s:/srv/c.sock"
check "socket: ...and nothing was added (#309)" 1 "" sk_asked
check "socket: another box's is refused, by name (#309)" 1 "is the socket of old (project p2) already" sk_with FAKE_OTHERS="old,unix:$SKDIR/s,p2" socket work "$SKDIR/s:/srv/c.sock"
check "socket: ...and nothing was added (#309)" 1 "" sk_asked
check "socket: ...also in a project with a comma in its name (#332)" 1 "is the socket of old (project" sk_with FAKE_OTHERS="old,unix:$SKDIR/s,\"a,b\"" socket work "$SKDIR/s:/srv/c.sock"
check "socket: ...one with a longer path is not that one (#309)" 0 "in work" sk_with FAKE_OTHERS="old,unix:$SKDIR/s2,p2" socket work "$SKDIR/s:/srv/c.sock"
check "socket: ...and a list that fails is no list without it (#309)" 1 "could not read which boxes" sk_with FAKE_LIST_FAILS=1 socket work "$SKDIR/s:/srv/c.sock"
check "socket: one for each box (#309)" 1 "has a host socket already" sk_with FAKE_HAS=/a:/b socket work "$SKDIR/s:/srv/c.sock"
check "socket: something else at the path in the box is left alone (#309)" 1 "something else at /srv/c.sock" sk_with FAKE_TAKEN=1 socket work "$SKDIR/s:/srv/c.sock"
check "socket: ...and nothing was added (#309)" 1 "" sk_asked
check "socket: a host path that is no socket (#309)" 1 "is no socket" sk_add "$SKDIR/file:/srv/c.sock"
check "socket: ...or goes through a symlink, with the real one named (#309)" 1 "name $SKDIR/s" sk_add "$SKDIR/link/s:/srv/c.sock"
for p in "$SKDIR/s" "$SKDIR/s:" "s:/srv/c" "$SKDIR/s:srv/c" "$SKDIR/s:/srv/../c" "$SKDIR/s:/srv/." "$SKDIR/./s:/srv/c" "$SKDIR//s:/srv/c" "$SKDIR/s:/srv/c/" "$SKDIR/s:/srv/a*" "$SKDIR/s:/srv/a b" "$SKDIR/s:/srv/c:1" $'/a:/srv/c\n/x'; do
  check "socket: '${p#"$SKDIR"}' is refused (#309)" 2 "two full paths" sk_add "$p"
done
for p in /run/c /var/run/c /tmp/c /dev/c; do
  check "socket: $p in the box would be hidden at a start (#309)" 2 "at every start" sk_add "$SKDIR/s:$p"
done
check "socket: a name with dots is a path like any other (#309)" 0 "/srv/..c/.d in work" sk_add "$SKDIR/s:/srv/..c/.d"
mkdir "$SKDIR/tier"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\n[ "$1" = -u ] && echo 1000 || echo ann\n' > "$SKDIR/tier/id"; chmod +x "$SKDIR/tier/id"
BOX_USER_SOCKET="$OPEN" check "socket: the restricted tier is refused (#309)" 1 "ask an incus-admin" sk_with PATH="$SKDIR/tier:$PATH" socket work "$SKDIR/s:/srv/c.sock"
check "socket: what Incus says is shown (#309)" 1 "Proxy devices are forbidden" sk_with FAKE_REFUSES=1 socket work "$SKDIR/s:/srv/c.sock"
check "socket: not over --remote (#309)" 1 "run 'box socket' there" sk socket work "$SKDIR/s:/srv/c.sock" --remote lab
check "socket: no path is a usage error (#309)" 2 "usage: box socket" sk socket work
check "socket --remove (#309)" 0 "has no host socket any more" sk_with FAKE_HAS=/a:/b socket work --remove
check "socket --remove: ...the device goes (#309)" 0 "config device remove work host-socket" sk_asked
check "socket --remove: without one (#309)" 1 "work has no host socket" sk socket work --remove
sk_stays() { FAKE_REFUSES=1 sk_with FAKE_HAS=/a:/b socket work --remove; }
check "socket --remove: one that stays is an error (#309)" 1 "could not be removed" sk_stays
check "info: shows the socket (#309)" 0 "SOCKET     /a/s → /srv/c.sock" sk_with FAKE_HAS=/a/s:/srv/c.sock info work
# A snapshot that came with a clone or an import has the socket of another box.
check "restore: a snapshot's socket that the box does not have is refused (#309)" 1 "box socket work /a:/b" sk_with FAKE_SNAP=/a:/b restore work s --force
check "restore: ...with a way that needs no socket on this host (#309)" 1 "box new --name <new> --from work/s" sk_with FAKE_SNAP=/a:/b restore work s --force
check "restore: ...and nothing was restored (#309)" 1 "" sk_asked
sk_same() { FAKE_HAS="$1" sk_with FAKE_SNAP=/a:/b restore work s --force; }
check "restore: ...one of another path too (#309)" 1 "does not have now" sk_same /c:/b
check "restore: the box's own socket is no obstacle (#309)" 0 "restored work to s" sk_same /a:/b
check "restore: nor is a snapshot without one (#309)" 0 "restored work to s" sk_with FAKE_HAS=/a:/b restore work s --force
check "restore: a snapshot that cannot be read is not restored (#309)" 1 "could not read snapshot 'dead'" sk restore work dead --force
export -n SKDIR BOX
rm -rf "$SKDIR"

# --- the CID is a field callers may rely on (#309) --------------------------
VSDIR="$(mktemp -d)"
cat > "$VSDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
case "$*" in
  "config get --expanded work user.box") echo 1 ;;
  # Incus takes a bare word as the beginning of a name.
  "list work --format json") echo '[{"name":"work","config":{"user.box.id":"b-1","volatile.vsock_id":"3735928559"}},{"name":"work2"}]' ;;
  "list ^work$ --format json") echo '[{"name":"work","config":{"user.box.id":"b-1","volatile.vsock_id":"3735928559"}}]' ;;
esac
SHIM
chmod +x "$VSDIR/incus"
check "info --json: carries the VM's vsock CID beside the box id (#309)" 0 '"user.box.id":"b-1","volatile.vsock_id":"3735928559"' \
  env PATH="$VSDIR:$PATH" "$BOX" info work --json
info_others() { env PATH="$VSDIR:$PATH" "$BOX" info work --json | grep -c work2; }
check "info --json: ...and no other box whose name begins the same (#309)" 1 "0" info_others
rm -rf "$VSDIR"

# --- Incus 7: the remote is an argument of its own (#317) -------------------
# 'incus list lab:work' answers with nothing and exit 0 there. One helper knows.
# shellcheck disable=SC2016  # literals of the shipped scripts
check "incus list: no shipped script puts a name or a remote in one argument (#317)" 1 "" \
  bash -c 'cd "$1" && grep -nE "incus list \"?(\\\$[a-z0-9]|\^)" bin/box host/*.sh drill/*.sh | grep -vE "\\\$tag|\\{target}"' _ "$ROOT"
LODIR="$(mktemp -d)"; awk '/^exact_list\(\) \{/,/^\}/' "$BOX" > "$LODIR/fn"
lone() { bash -c 'bounded() { shift 2; printf "[%s]" "$@"; }; . "$1"; shift; exact_list "$@"' _ "$LODIR/fn" "$@"; }
# shellcheck disable=SC2016  # the $ is the filter's
check "exact_list: a name alone (#317)" 0 '[list][^work$][--format][csv][--columns][s]' lone work s
# shellcheck disable=SC2016
check "exact_list: a name on a remote (#317)" 0 '[list][lab:][^work$][--format][csv][--columns][s]' lone lab:work s
rm -rf "$LODIR"

# --- Incus 7: an export onto a file that is there needs Incus's --force (#317)
EXDIR="$(mktemp -d)"; export EXDIR
cat > "$EXDIR/incus" <<'SHIM'
#!/usr/bin/env bash
case "$*" in
  "config get --expanded work user.box") echo 1 ;;
  "list "*) echo STOPPED ;;
  "export "*) if [ -e "$3" ] && [[ " $* " != *" --force "* ]]; then echo "Error: Target path \"$3\" already exists" >&2; exit 1; fi
              if [ -n "${FAKE_HALF:-}" ]; then echo half > "$3"; : > "$EXDIR/half"; [ -z "${FAKE_HANGS:-}" ] || exec sleep 30; exit 1; fi
              echo "$3 new" > "$EXDIR/target"; echo new > "$3" ;;
esac
SHIM
chmod +x "$EXDIR/incus"; echo old > "$EXDIR/a.tar.gz"
exwork() { env PATH="$EXDIR:$PATH" "$BOX" export work "$@"; }
check "export: a file that is there is refused (#317)" 1 "already exists" exwork "$EXDIR/a.tar.gz"
check "export --force: replaces it (#317)" 0 "exported work" exwork "$EXDIR/a.tar.gz" --force
check "export --force: ...really (#317)" 0 "new" cat "$EXDIR/a.tar.gz"
# An export that fails, or is ended, halfway (#349).
export FAKE_HALF=1; echo old > "$EXDIR/a.tar.gz"; chmod 600 "$EXDIR/a.tar.gz"
check "export --force: one that breaks off is a failure (#349)" 1 "" exwork "$EXDIR/a.tar.gz" --force
check "export --force: ...and the old file is whole (#349)" 0 "old" cat "$EXDIR/a.tar.gz"
check "export: ...a new one does not get its name (#349)" 1 "" exwork "$EXDIR/b.tar.gz"
ex_left() { find "$EXDIR" -name 'b.tar.gz*' -o -name '*.part.*' | grep .; }
check "export: ...and leaves nothing (#349)" 1 "" ex_left
ex_signal() {   # ex_signal <signal>: it comes when half of the file is there
  local p rc=0; rm -f "$EXDIR/half"
  setsid env --default-signal=INT FAKE_HANGS=1 PATH="$EXDIR:$PATH" "$BOX" export work "$EXDIR/a.tar.gz" --force </dev/null >/dev/null 2>&1 & p=$!
  for _ in {1..100}; do [ ! -e "$EXDIR/half" ] || break; sleep 0.1; done
  [ "$1" != KILL ] || cat "$EXDIR"/a.tar.gz.part.*/a.tar.gz
  kill -s "$1" -- "-$p"; wait "$p" 2>/dev/null || rc=$?; cat "$EXDIR/a.tar.gz"; return "$rc"
}
check "export: ^C keeps the old file (#349)" 130 "old" ex_signal INT
check "export: ...so does a lost connection (#349)" 129 "old" ex_signal HUP
check "export: ...and both leave nothing (#349)" 1 "" ex_left
check "export: kill -9 leaves a folder that says what it is (#349)" 137 "half" ex_signal KILL
check "export: ...and the old file (#349)" 0 "old" cat "$EXDIR/a.tar.gz"
rm -rf "$EXDIR"/*.part.*; unset FAKE_HALF
ex_then() { env PATH="$EXDIR:$PATH" "$BOX" export work "$1" --force </dev/null >/dev/null 2>&1; "${@:2}"; }   # ex_then <file> <command...>
check "export --force: the new file is as closed as the old one (#349)" 0 "600" ex_then "$EXDIR/a.tar.gz" stat -c %a "$EXDIR/a.tar.gz"
ln -s a.tar.gz "$EXDIR/link"
check "export --force: a symlink stays one (#349)" 0 "symbolic link" ex_then "$EXDIR/link" stat -c %F "$EXDIR/link"
check "export --force: what is no file is written to as it is (#349)" 0 "/dev/null new" ex_then /dev/null cat "$EXDIR/target"
# An Incus that takes the call and never answers (#349).
printf '#!/bin/sh\ncase "$*" in *user.box.unfinished*|*"--format json") exec sleep 30 ;; "config get --expanded "*) echo 1 ;; esac\n' > "$EXDIR/incus"
sed "s/bounded 30 incus list/bounded 1 incus list/; s|^\\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$EXDIR/box"; chmod +x "$EXDIR/box"
for c in "list" "list --json" "info work" "info work --json" "start all" "down all"; do
  # shellcheck disable=SC2086  # words of a command line
  check "$c: ends when Incus hangs (#349)" 1 "the incus daemon is not answering" timeout -k 1 9 env PATH="$EXDIR:$PATH" "$EXDIR/box" $c
done
rm -rf "$EXDIR"

# --- drill/parallel-new.sh: several at once, and all of them (#317) ---------
PNDIR="$(mktemp -d)"
# shellcheck disable=SC2016  # expands in the child shell
printf '#!/bin/sh\necho "${FAKE_LEFT:-other}"\n' > "$PNDIR/incus"
cat > "$PNDIR/box" <<'SHIM'
#!/usr/bin/env bash
echo "$*" >> "$PNLOG"
[ "$1" = new ] || exit 0
[ "$3" != "${FAKE_AGAIN:-}" ] || echo "box: $3 stopped. Starting it once more (#307)."
[ "$3" != "${FAKE_DEAD_BOX:-}" ] || { echo "box: instance not running"; exit 1; }
SHIM
chmod +x "$PNDIR/incus" "$PNDIR/box"
pnew() { : > "$PNDIR/log"; env PATH="$PNDIR:$PATH" PNLOG="$PNDIR/log" TMPDIR="$PNDIR" "$@"; }
PN="$ROOT/drill/parallel-new.sh"
check "parallel-new: all came up (#317)" 0 "6 of 6 came up; 0 needed" pnew bash "$PN" 2 3
check "parallel-new: ...by six mints (#317)" 0 "6" grep -c '^new' "$PNDIR/log"
check "parallel-new: ...all removed again (#317)" 0 "6" grep -c '^rm' "$PNDIR/log"
check "parallel-new: twenty, when nothing is said (#317)" 0 "20 of 20" pnew bash "$PN"
check "parallel-new: one that does not come up is a failure (#317)" 1 "5 of 6 came up" pnew FAKE_DEAD_BOX=cbpar-2-3 bash "$PN" 2 3
check "parallel-new: ...with what box said (#317)" 1 "instance not running" pnew FAKE_DEAD_BOX=cbpar-2-3 bash "$PN" 2 3
check "parallel-new: box's second start is counted, not failed (#317)" 0 "6 of 6 came up; 1 needed" pnew FAKE_AGAIN=cbpar-1-2 bash "$PN" 2 3
check "parallel-new: boxes of an earlier run stop it (#317)" 2 "Remove them first" pnew FAKE_LEFT=cbpar-1-1 bash "$PN" 2 3
check "parallel-new: ...and none is removed (#317)" 1 "" grep -q . "$PNDIR/log"
check "parallel-new: a count of zero is a usage error (#317)" 2 "usage:" pnew bash "$PN" 0
rm -rf "$PNDIR"

# --- snapshot rm (#308) -----------------------------------------------------
SDIR="$(mktemp -d)"
cat > "$SDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$SLOG"
case "$*" in
  "config get --expanded work user.box"|"config get --expanded rm user.box") echo 1 ;;
  "snapshot list work --format csv --columns n")
    [ -z "${FAKE_LIST_DEAD:-}" ] || { echo "Error: no daemon" >&2; exit 1; }
    printf 'pristine\nauthed\nauthed-2\n"a,b"\n"say""hi"""\n" x"\n' ;;
esac
SHIM
chmod +x "$SDIR/incus"
snap() { : > "$SDIR/log"; env PATH="$SDIR:$PATH" SLOG="$SDIR/log" "$BOX" snapshot "$@" </dev/null 2>&1; }
snap_deleted() { grep '^snapshot delete' "$SDIR/log"; }
check "snapshot rm: deletes one snapshot, asking nothing (#308)" 0 "deleted snapshot authed of work" snap rm work authed
check "snapshot rm: ...that one (#308)" 0 "" grep -qxF 'snapshot delete work authed' "$SDIR/log"
check "snapshot rm: a label the box does not have is refused (#308)" 1 "no snapshot 'auth'" snap rm work auth
check "snapshot rm: ...a part of a label is no match (#308)" 1 "" snap_deleted
check "snapshot rm --force: ...and a success with --force (#308)" 0 "nothing to delete" snap rm work gone --force
check "snapshot rm --force: ...with no call to delete (#308)" 1 "" snap_deleted
check "snapshot rm: a label that the list puts in quotes is found (#308)" 0 "deleted snapshot a,b of work" snap rm work a,b
check "snapshot rm: ...and one with quotes of its own (#308)" 0 'deleted snapshot say"hi" of work' snap rm work 'say"hi"'
check "snapshot rm --force: ...and one that begins with a space (#308)" 0 'deleted snapshot  x of work' snap rm work " x" --force
check "snapshot rm: 'pristine' needs --force (#308)" 2 "without --force" snap rm work pristine
check "snapshot rm: ...and stayed (#308)" 1 "" snap_deleted
check "snapshot rm --force: 'pristine' goes (#308)" 0 "deleted snapshot pristine" snap rm work pristine --force
unread_snaps() { export FAKE_LIST_DEAD=1; snap rm work gone --force; local rc=$?; unset FAKE_LIST_DEAD; return $rc; }
check "snapshot rm --force: an unreadable list is not 'already gone' (#308)" 1 "could not read" unread_snaps
check "snapshot rm: somebody else's instance is refused (#308)" 1 "no such box: vm" snap rm vm authed
check "snapshot rm: ...untouched (#308)" 1 "" snap_deleted
check "snapshot rm: a fourth word is a usage error (#308)" 2 "usage: box snapshot rm" snap rm work a b
check "snapshot: a box called 'rm' is still snapshotted (#308)" 0 "l1" snap rm l1
check "snapshot: ...under that label (#308)" 0 "" grep -qxF 'snapshot create rm l1' "$SDIR/log"
check "snapshot: the ordinary form is unchanged (#308)" 0 "l1" snap work l1
no_rm_box() { sed -i 's/|"config get --expanded rm user.box"//' "$SDIR/incus"; snap "$@"; }
check "snapshot rm: a forgotten label is a usage error, with no box called 'rm' (#308)" 2 "usage: box snapshot rm" no_rm_box rm work
check "snapshot rm: ...so is a forgotten box (#308)" 2 "usage: box snapshot rm" no_rm_box rm
check "snapshot rm: ...and no snapshot was made (#308)" 1 "" grep '^snapshot create' "$SDIR/log"
rm -rf "$SDIR"

# --- the table invariant: a confirm row must carry its own words ------------
# Fail-closed on the shape itself, so a future 'confirm' row cannot ship with
# an empty prompt field and inherit whatever the dispatch happens to say.
# shellcheck disable=SC2016  # $3/$7/$1 are awk's fields, not the shell's
check "table: every 'confirm' row supplies a prompt (#105)" 0 "" \
  awk -F'^' '
    /^CMDS=\(/ { in_t = 1; next }
    in_t && /^\)/ { exit }
    in_t && /^  "/ && $3 ~ /(^|,)confirm(,|$)/ {
      seen = 1
      if (NF < 7) { print "row for " $1 " is marked confirm with no prompt field"; bad = 1; next }
      p = $7; sub(/"$/, "", p)
      if (p == "") { print "row for " $1 " has an empty confirm prompt"; bad = 1 }
    }
    END { if (!seen) { print "no confirm rows found — the pin is not reading the table"; bad = 1 }
          exit (bad ? 1 : 0) }
  ' "$ROOT/bin/box"
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "dispatch: the confirm prompt comes from the row, not a constant (#105)" 0 "" \
  grep -qF 'confirm "$(fill "$cnf" "$inst")"' "$ROOT/bin/box"
# The rehearsal drives restore unattended on real Incus, so it must consent
# EXPLICITLY — the gate is only real if the one automated caller had to change.
# Pinned here because the rehearsal itself needs a daemon and this suite has none.
check "rehearsal: the unattended restore passes --force (#105)" 0 "" \
  grep -qF 'box restore mine s1 --force' "$ROOT/drill/multiuser.sh"
# --- the three answers a human can give — DRIVEN ON A REAL PTY (#111) -------
# Everything above stops at the no-TTY refusal, because confirm() branches on
# '[ -t 0 ]' and this suite has no terminal. So the interactive half — 'y',
# 'n', and Ctrl-D — had never been executed here at all, which is precisely
# how #111 survived: an unguarded 'read' returns non-zero on EOF, 'set -e'
# ends the run before the 'case', and the abort happens in total silence.
#
# 'script' from util-linux gives the child a pty, so box takes the interactive
# branch for real and reads the answer we write to the master side. This does
# NOT hang a suite run from a terminal: script's own stdin is a file or
# /dev/null on every run below, never the developer's tty, so the answer (or
# the EOF) is always already waiting.
if command -v script >/dev/null 2>&1 && script --version 2>/dev/null | grep -q util-linux; then
  PWORK="$(mktemp -d)"; PLOG="$PWORK/pty.log"
  printf 'y\n' > "$PWORK/yes"; printf 'n\n' > "$PWORK/no"
  # Invoked through a file so 'script -c' needs no quoting of its own; the log
  # path and the shim PATH ride the environment script hands to the child.
  cat > "$PWORK/run" <<RUNNER
#!/usr/bin/env bash
exec env PATH="$CSHIM:\$PATH" "$BOX" rm work
RUNNER
  chmod +x "$PWORK/run"
  ptybox() {  # ptybox <answers-file> — 'box rm work' on a pty, answered
    : > "$PLOG"
    FAKE_INCUS_LOG="$PLOG" script -qec "$PWORK/run" /dev/null < "$1"
  }
  # The load-bearing assertion is the MESSAGE, not the exit code: before the
  # fix Ctrl-D also exited 1, just without ever saying why. Asserting on the
  # code alone would pass against the bug.
  check "rm: Ctrl-D at the prompt aborts OUT LOUD, not in silence (#111)" \
    1 "aborted." ptybox /dev/null
  check "rm: ...and the Ctrl-D abort really deleted nothing (#111)" 1 "" \
    grep -qF 'incus delete' "$PLOG"
  check "rm: 'n' at the prompt aborts (#111)" 1 "aborted." ptybox "$PWORK/no"
  check "rm: ...and 'n' really deleted nothing (#111)" 1 "" \
    grep -qF 'incus delete' "$PLOG"
  # The accept path, so the pty rig is proven to be able to reach the work —
  # three checks that can only ever refuse would pass against a box that
  # refuses everything.
  check "rm: 'y' at the prompt goes through (#111)" 0 "removed work" \
    ptybox "$PWORK/yes"
  check "rm: ...and 'y' really reached 'incus delete -f' (#111)" 0 "" \
    grep -qF 'incus delete -f work' "$PLOG"
  rm -rf "$PWORK"
else
  echo "skip: the interactive confirm answers (no util-linux 'script' here; CI has it)"
fi

# --- the sweep: no prompt-shaped 'read' under 'set -e' may go unguarded (#111)
# The pty checks above prove the two 'bin/box' gates. This proves the CLASS,
# repo-wide, and it exists because the class is exactly what the first pass at
# #111 missed: 'host/revoke-user.sh' and 'host/teardown-host.sh' carried the
# identical defect and survived, because nothing here was looking for the shape.
#
# The shape: a 'read' at the start of a statement, fed from the script's own
# stdin (so a human, or an EOF), inside a file that turns on errexit. On EOF
# 'read' returns non-zero and 'set -e' ends the run BEFORE the 'case' that was
# going to name the abort — the tool goes mute at the moment it asked.
#
# What is deliberately NOT flagged, because it is not the shape:
#   · 'while IFS= read -r' loops — fed by a redirect at 'done', and a non-zero
#     read is how the loop is supposed to end;
#   · '<<<' herestring reads — fed from a string, never from a human;
#   · files without errexit ('drill/wipe.sh', 'drill/drill.sh',
#     'drill/multiuser.sh' run under 'set -u' only, wipe.sh documents why), where
#     EOF simply falls through to the '*)' arm and aborts out loud on its own.
# A guard is any '||' on the read's own line: '|| die', '|| reply=""',
# '|| { echo …; exit 1; }' — the spelling is each script's to choose, the
# guard is not.
eof_guard_sweep() {
  local f n line bad=0 files
  # dotglob alongside globstar for the same reason CI's shellcheck step carries
  # it (#116): globstar descends, but a glob does not MATCH a dot-prefixed name,
  # so this sweep skipped '.github/scripts/*.sh' — the release path — exactly as
  # the linter did. Those three set errexit, so they are in scope for this class
  # by construction; today none of them reads at all, which is why widening the
  # set is a no-op on current code rather than a bug fix.
  files="$(cd "$ROOT" && shopt -s globstar dotglob && printf '%s\n' bin/* ./**/*.sh | sed 's|^\./||' | sort -u)"
  while IFS= read -r f; do
    [ -f "$ROOT/$f" ] || continue
    grep -qE '^[[:space:]]*set[[:space:]]+-[a-zA-Z]*e' "$ROOT/$f" || continue
    while IFS=: read -r n line; do
      case "$line" in
        *'<<<'*) continue ;;   # herestring, not a prompt
        *'||'*)  continue ;;   # guarded — the whole point
      esac
      echo "$f:$n: prompt-shaped 'read' under 'set -e' with no '||' guard:$line"
      bad=1
    done < <(grep -nE '^[[:space:]]*(IFS=[^[:space:]]+[[:space:]]+)?read([[:space:]]|$)' "$ROOT/$f")
  done <<<"$files"
  return "$bad"
}
check "no prompt-shaped 'read' under 'set -e' goes unguarded, repo-wide (#111)" \
  0 "" eof_guard_sweep

rm -rf "$CSHIM" "$CWORK"

# ---------------------------------------------------------------------------
# export / import (#70) — a box's state that survives the box and the host.
# Usage errors and the pure pre-incus refusals are DRIVEN; every daemon-gated
# invariant is grep-guarded or line-order-asserted (fail-closed: an empty
# grep is a FAIL, so a deleted guard cannot ship green).
# ---------------------------------------------------------------------------
check "export without a box exits 2"           2 "usage: box export" "$BOX" export
NOBOXES="$(mktemp -d)"; ln -s /bin/true "$NOBOXES/incus"   # an Incus that answers, and has no boxes
check "export of an unknown box exits 1"       1 "no such box"       env PATH="$NOBOXES:$PATH" "$BOX" export nosuchbox
rm -rf "$NOBOXES"
check "import without a file exits 2"          2 "usage: box import" "$BOX" import
check "import of a missing file exits 1"       1 "no such file"      "$BOX" import /nope/nothing.tar.gz
check "import --name with no value exits 2"    2 "--name needs a value" "$BOX" import x.tar.gz --name
# A file that is not an export artifact is named as such, before any incus
# call — pure (tar + awk), so it is driven, not grepped.
NOTATARBALL="$(mktemp)"; echo "not a tarball" > "$NOTATARBALL"
check "import: a non-artifact file is refused" 1 "not an incus/box export" "$BOX" import "$NOTATARBALL"
rm -f "$NOTATARBALL"
check "help export names the credential risk"  0 "CREDENTIAL"        "$BOX" help export
check "help import names the re-stamping"      0 "user.box=1"        "$BOX" help import
# Export refuses a running box — require_stopped fires BEFORE incus export
# (line order inside cmd_export, fail-closed on either grep missing).
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "export: requires the box stopped, before exporting" 0 "" bash -c '
  fn="$(awk "/^cmd_export\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  guard="$(printf "%s\n" "$fn" | grep -n "require_stopped" | head -1 | cut -d: -f1)"
  run="$(printf "%s\n" "$fn" | grep -n "incus export" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] && [ -n "$run" ] && [ "$guard" -lt "$run" ]'
# Snapshots ride along by default; --instance-only is the explicit opt-out.
check "export: snapshots included unless --instance-only" 0 "" bash -c '
  awk "/^cmd_export\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q -- "--instance-only"'
# The credential SHOUT (#70's scrub-or-shout decision: box shouts).
check "export: shouts that the file is a credential" 0 "" bash -c '
  awk "/^cmd_export\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "treat the file itself as a credential"'
# Import re-stamps the boundary tag onto the current stack.
check "import: re-stamps user.box=1" 0 "" bash -c '
  awk "/^cmd_import\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "user.box=1"'
# The name-collision guard fires BEFORE incus import — the resolve_box
# boundary from the other side: never occupy an existing instance's name.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "import: the collision guard precedes the import" 0 "" bash -c '
  fn="$(awk "/^cmd_import\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  guard="$(printf "%s\n" "$fn" | grep -n "already exists" | head -1 | cut -d: -f1)"
  run="$(printf "%s\n" "$fn" | grep -n "incus import" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] && [ -n "$run" ] && [ "$guard" -lt "$run" ]'
# Import lands on the placement contract: same pre-flight as a mint.
check "import: pre-flights the stack (require_stack)" 0 "" bash -c '
  awk "/^cmd_import\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -q "require_stack"'
# The artifact's MAC comes back verbatim, and a re-import beside a sibling
# collides at start (measured live: "MAC address already defined on another
# NIC") — the hwaddr unset must precede the start. Line order, fail-closed.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "import: regenerates the NIC MAC before the start" 0 "" bash -c '
  fn="$(awk "/^cmd_import\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  mac="$(printf "%s\n" "$fn" | grep -n "hwaddr" | head -1 | cut -d: -f1)"
  start="$(printf "%s\n" "$fn" | grep -n "incus start" | head -1 | cut -d: -f1)"
  [ -n "$mac" ] && [ -n "$start" ] && [ "$mac" -lt "$start" ]'
# reset_identity runs AFTER the imported box is started — the clone trust
# boundary (machine-id → DHCP lease), line-order-asserted, fail-closed.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "import: reset_identity follows the start" 0 "" bash -c '
  fn="$(awk "/^cmd_import\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  start="$(printf "%s\n" "$fn" | grep -n "incus start" | head -1 | cut -d: -f1)"
  reset="$(printf "%s\n" "$fn" | grep -n "reset_identity" | head -1 | cut -d: -f1)"
  [ -n "$start" ] && [ -n "$reset" ] && [ "$start" -lt "$reset" ]'
# The restricted tier can export: grant converges restricted.backups (the
# backup API is what 'incus export' rides; blocked by default — #70).
check "grant: allows backups (the export workflow)" 0 "" \
  grep -qF 'restricted.backups=allow' "$ROOT/host/grant-user.sh"

# ---------------------------------------------------------------------------
# The mint stamp (#103) — DRIVEN on both halves, write and read.
#
# There is no host-side per-box store: the Incus instance config IS the
# database, so the only proof that a fact survives the mint is the argument
# list box hands 'incus launch'. A fake incus logs every call verbatim and
# answers just enough for cmd_new and cmd_info to run to completion with no
# daemon anywhere — the same trick the confirm-gate drive uses above.
#
# The read half matters as much as the write half: a tool can make a box with
# none of these keys (#284). 'incus config get' on an
# unset key prints EMPTY and exits 0 (audit B4), so "no stamp" and "daemon
# said no" arrive identically — 'box info' must render both as a box with
# blanks, never as an error.
# ---------------------------------------------------------------------------
MSHIM="$(mktemp -d)"; MWORK="$(mktemp -d)"
cat > "$MSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the mint-stamp drive. Knobs, all optional:
#   FAKE_BASE_IMAGE  what 'config get <i> volatile.base_image' resolves to;
#                    empty = incus does not know it (the degraded mint)
#   FAKE_CFG         a file of "<key> <value>" lines answering 'config get'
#   FAKE_ROW         the csv row 'list --columns nstS,user.box.unfinished' returns
#   FAKE_TYPE        what 'list --columns t' returns — the instance type the
#                    #171 disk refusal branches on; empty = incus did not say
#   FAKE_SHOW        what 'config show <ref>' returns — the source's devices,
#                    which decide whether --disk can ride the copy (#171)
#   FAKE_SHOW_RC     the STATUS 'config show' exits with, default 0. Separate
#                    from FAKE_SHOW because the pair that matters is stdout
#                    that looks fine and a status that does not: a read box
#                    must not believe (#171 D2, review round 1)
#   FAKE_ROOT_SIZE   what 'config device get <i> root size' returns; empty =
#                    no per-instance root override (the container answer)
#   FAKE_SNAPS       the csv 'snapshot list <i>' returns for the COPIED
#                    instance — the two clone paths' one observable difference
#                    in what incus hands back (#266): copying an instance
#                    carries its snapshots, copying a snapshot carries none
# The launch carries a whole cloud-init seed, so the call is logged with its
# newlines flattened — an assertion about "the launch line" must see one line.
printf 'incus %s\n' "$*" | tr '\n' ' ' >> "$FAKE_INCUS_LOG"
printf '\n' >> "$FAKE_INCUS_LOG"
# Where a clone comes from is a box (#356). 'box info' has its own say, and no log.
case "$FAKE_INCUS_LOG:$*" in
  /dev/null:*) ;;
  *:"config get --expanded "*work" user.box") echo 1; exit ;;
esac
case "$*" in
  snapshot\ create\ *\ pristine)
    if [ "${FAKE_PRISTINE_FAIL:-0}" = 1 ]; then
      echo "incus: snapshot refused" >&2
      exit 1
    fi ;;
  *volatile.base_image) printf '%s\n' "${FAKE_BASE_IMAGE-}" ;;
  # The id this run gave the box, or with FAKE_TAKEN that of somebody else's.
  "config get "*" user.box.id")
    if [ -n "${FAKE_TAKEN:-}" ] && [ "$(grep -c 'config get .* user.box.id' "$FAKE_INCUS_LOG")" -ge "$FAKE_TAKEN" ]; then
      echo 11111111-2222-4333-8444-555555555555
    elif grep -q 'user\.box\.id=' "$FAKE_INCUS_LOG"; then
      grep -o 'user\.box\.id=[0-9a-f-]*' "$FAKE_INCUS_LOG" | tail -n1 | cut -d= -f2
    elif [ -n "${FAKE_CFG:-}" ]; then sed -n 's/^user\.box\.id //p' "$FAKE_CFG"; fi ;;
  # Both 'config get <i> <key>' and its --expanded form (#171 reads what the
  # instance will RUN with, profiles included) — the key is the last word
  # either way, so one arm answers both.
  # FAKE_CFG_EXPANDED, when set, adds keys only the --expanded view carries —
  # a profile's user.box (#284).
  "config get "*)
    [ -n "${FAKE_CFG:-}" ] || exit 0
    key="$*"; key="${key##* }"
    hit="$(awk -v k="$key" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "$FAKE_CFG")"
    if [ -z "$hit" ] && [ -n "${FAKE_CFG_EXPANDED:-}" ] && [[ "$*" == *--expanded* ]]; then
      hit="$(awk -v k="$key" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "$FAKE_CFG_EXPANDED")"
    fi
    [ -z "$hit" ] || printf '%s\n' "$hit" ;;
  "snapshot list "*)     printf '%s' "${FAKE_SNAPS-}" ;;
  # A clone's machine-id (#311): the metadata a template can be put in, and a
  # guest that has the id it was given unless FAKE_OLD_ID is set.
  "config metadata show "*)    [ -z "${FAKE_IDSTATE:-}" ] || echo 'templates: {}' ;;
  "config metadata edit "*)    cat >/dev/null ;;   # unread, box's printf dies of SIGPIPE
  "config template create "*)  [ -z "${FAKE_IDSTATE:-}" ] || cat > "$FAKE_IDSTATE" ;;
  # A wait that is cut off brings no word (#349): so the first FAKE_CUTS times.
  "exec "*"cloud-init status --wait"*)
    [ "$(grep -c 'cloud-init status --wait' "$FAKE_INCUS_LOG")" -le "${FAKE_CUTS:-0}" ] || echo "${FAKE_CLOUD_RC:-0}" ;;
  "exec "*systemd-machine-id-setup*) [ -n "${FAKE_RESET_CUT:-}" ] || echo ok ;;
  "exec "*" /run/box-identity-not-booted")
    [ -z "${FAKE_ID_HANGS:-}" ] || /bin/sleep 6
    [ -n "${FAKE_IDSTATE:-}" ] && [ -z "${FAKE_OLD_ID:-}" ] && [[ "$*" == *" _ $(cat "$FAKE_IDSTATE") /run/"* ]] && echo ok ;
    exit ;;
  "config device "*" work root size="*) [ -z "${FAKE_BIG_DISK:-}" ] || { echo "Error: Block volumes cannot be shrunk" >&2; exit 1; } ;;
  "config device list "*)
    [ -z "${FAKE_DEVICES_DEAD:-}" ] || { echo "Error: no devices today" >&2; exit 1; }
    printf '%s\n' "${FAKE_DEVICES-}" ;;
  "config device get "*) printf '%s\n' "${FAKE_ROOT_SIZE-}" ;;
  "config show "*)       printf '%s\n' "${FAKE_SHOW-}"; exit "${FAKE_SHOW_RC:-0}" ;;
  *"--columns nstS,user.box.unfinished") printf '%s\n' "${FAKE_ROW-}" ;;
  "--debug monitor "*) echo "Connected to the websocket"; exec /bin/sleep 30 ;;
  *"--columns s,user.box,user.box.id") echo RUNNING,1, ;;
  *"--columns t")    printf '%s\n' "${FAKE_TYPE-}" ;;
  *"--columns 4")    echo '10.1.2.3 (enp5s0)' ;;
esac
exit 0
SHIM
chmod +x "$MSHIM/incus"

export FAKE_BASE_IMAGE=deadbeefcafe0123456789   # what the alias resolves to
# The mint drive carries the same failing, logging shim curl the
# render_userdata drive does. It used to serve canned releases/latest redirects
# because a mint resolved a pin off the network (#150); since #214 a mint
# resolves nothing, so the shim's job inverted — every call is logged and every
# call fails, and $log.curl staying empty is how "a mint makes no network
# request" becomes an assertion instead of a claim.
# The one host fact box_id() reads (#181), made to fail on demand: a shim 'cat'
# that refuses ONLY the kernel's uuid file and execs the real one for every
# other path. A blanket refusal would break box_version() — which reads VERSION
# through cat — and fail the mint for a reason that is not the one under test.
# Prepended to PATH via SHIM_PREFIX, so the degraded runs share every other
# knob with the ordinary ones.
NOUUID="$(mktemp -d)"
cat > "$NOUUID/cat" <<'SHIM'
#!/usr/bin/env bash
[ "${1:-}" = /proc/sys/kernel/random/uuid ] && exit 1
for real in /bin/cat /usr/bin/cat; do [ -x "$real" ] && exec "$real" "$@"; done
exit 127
SHIM
chmod +x "$NOUUID/cat"

mintbox() {  # mintbox <logfile> <args...> — the real box, shimmed, no TTY
  local log="$1"; shift
  : > "$log"; : > "$log.curl"
  env FAKE_INCUS_LOG="$log" FAKE_CURL_LOG="$log.curl" \
      PATH="${SHIM_PREFIX:+$SHIM_PREFIX:}$MSHIM:$NETSHIM:$PATH" \
      "$BOX" "$@" </dev/null >"$log.out" 2>&1
  local rc=$?
  cat "$log.out"
  return "$rc"
}
# The launch line, isolated: every assertion below is about ONE incus call, and
# grepping the whole log would let a key stamped by some other call pass.
launchline() { grep -m1 '^incus launch ' "$1"; }
# launch_has/restamp_has <log> <ere> — a matcher per surface, so the ABSENCE
# assertions (a key that must not be stamped) are a plain non-zero exit rather
# than a nest of quoting.
launch_has()  { launchline "$1" | grep -qE "$2"; }
restamp_has() { grep '^incus copy ' "$1" | grep -qE "$2"; }

# --- a launch that overruns its budget: whose instance is that? (#93, #307) --
# The launch hangs. FAKE_THERE says what Incus has under the name by then: ours
# (the id off the launch line), other (somebody else's), noid, none, or dead.
LATE="$(mktemp -d)"
cat > "$LATE/incus" <<'SHIM'
#!/usr/bin/env bash
case "$1 $2 $FAKE_THERE" in
  "launch "*" unstarted") grep -o 'user\.box\.id=[0-9a-f-]*' <<<"$*" | cut -d= -f2 > "$LATE/id"; echo "Error: no room to start it" >&2; exit 1 ;;
  "launch "*) grep -o 'user\.box\.id=[0-9a-f-]*' <<<"$*" | cut -d= -f2 > "$LATE/id"; exec /bin/sleep 20 ;;
  "config get dead"|"list "*" dead"|"info "*" dead"|"config get none"|"info "*" none") exit 1 ;;
  "config get ours"|"config get unstarted") [ "$4" != user.box.id ] || cat "$LATE/id"; exit ;;
  "config get other") [ "$4" != user.box.id ] || echo 11111111-2222-4333-8444-555555555555; exit ;;
  "list "*" none") exit ;;
  "list "*) echo late; exit ;;
  "delete "*) [ -z "${FAKE_STUCK:-}" ] || { echo "$*" >> "$FAKE_INCUS_LOG"; exit 1; } ;;
esac
exec "$MSHIM/incus" "$@"
SHIM
chmod +x "$LATE/incus"
export LATE MSHIM
late() { FAKE_THERE="$1" BOX_LAUNCH_TIMEOUT=1 SHIM_PREFIX="$LATE${2:+:$2}" mintbox "$MWORK/late.log" new --name late --container; }
late_deleted() { late "$@" >/dev/null; grep -c '^incus delete' "$MWORK/late.log"; }
check "launch overrun: what this run made is removed, and a retry is right (#93)" 1 "retry the same command" late ours
check "launch overrun: ...removed once (#93)" 0 "1" late_deleted ours
late_stuck() { FAKE_STUCK=1 late ours; }
check "launch overrun: ...and if it cannot be, box says so (#307)" 1 "Remove it, then retry: box rm late" late_stuck
check "launch overrun: somebody else's box of that name is left alone (#307)" 1 "that this run did not make, and it was left alone" late other
check "launch overrun: ...nothing was deleted (#307)" 1 "0" late_deleted other
check "launch overrun: one without an id is left alone too (#307)" 1 "cannot tell whether this run made it" late noid
check "launch overrun: ...nothing was deleted (#307)" 1 "0" late_deleted noid
check "launch overrun: with no id of its own, box cannot tell either (#307)" 1 "cannot tell whether this run made it" late other "$NOUUID"
check "launch overrun: ...nothing was deleted (#307)" 1 "0" late_deleted other "$NOUUID"
check "launch overrun: an Incus that does not answer is said to be that (#307)" 1 "does not say whether there is an instance 'late'" late dead
check "launch overrun: ...nothing was deleted (#307)" 1 "0" late_deleted dead
check "launch: a box that was made and did not start is named, with the way out (#335)" 1 "Remove it: box rm late" late unstarted
check "launch overrun: no instance is the wedge, and a retry is right (#93)" 1 "retry the same command" late none
check "launch overrun: ...told as such (#93)" 0 "there is no instance 'late'" cat "$MWORK/late.log.out"
check "launch overrun: ...and with the doctor as the next move (#93)" 0 "box doctor" cat "$MWORK/late.log.out"
check "launch overrun: ...nothing was deleted (#307)" 1 "0" late_deleted none
rm -rf "$LATE"

# --- the write half: a fresh mint ------------------------------------------
MLOG="$MWORK/mint.log"
check "mint: a shimmed 'box new' runs to completion" 0 "ready" \
  mintbox "$MLOG" new --name w1 --container
# shellcheck disable=SC2016  # $1 expands in the child shell, by design.
check "mint: a fresh mint creates exactly one snapshot (#213)" 0 "1" \
  bash -c 'grep -c "^incus snapshot create " "$1"' _ "$MLOG"
check "mint: that sole automatic snapshot is pristine (#213)" 0 "" \
  grep -qE '^incus snapshot create w1 pristine *$' "$MLOG"

# --- cut off in the middle (#349) --------------------------------------------
CUTLOG="$MWORK/cut.log"
# shellcheck disable=SC2317,SC2329  # check calls it
order() {   # order <log> <ere>...: a line for each, in this order
  local log="$1" at=0 n; shift
  for p; do n="$(grep -nE -e "$p" "$log" | cut -d: -f1 | awk -v at="$at" '$1 > at { print; exit }')"; [ -n "$n" ] || { echo "missing: $p"; return 1; }; at="$n"; done
}
check "mint: the box is marked, and does not start with the host, from its first moment (#349)" 0 "" \
  launch_has "$MLOG" ' --config user\.box\.unfinished=new --config boot\.autostart=false'
check "mint: ...until cloud-init is done, and before the snapshot, which would bring the mark back (#349)" 0 "" \
  order "$MLOG" 'cloud-init status --wait' '^incus config set w1 user\.box\.unfinished= boot\.autostart= $' '^incus snapshot create w1 pristine'
mint_starts() { mintbox "$CUTLOG" new --name w1 --container --autostart >/dev/null; order "$CUTLOG" 'config set w1 user\.box\.unfinished= boot\.autostart=true $' '^incus snapshot create'; }
check "mint: --autostart comes then (#349)" 0 "" mint_starts
mint_cut() { FAKE_CUTS=1 mintbox "$CUTLOG" new --name w1 --container; }
check "mint: a wait for cloud-init that is cut off is no success, and is made again (#349)" 0 "was cut off, as when Incus restarts. Asking again" mint_cut
check "mint: ...and the box is handed over only then (#349)" 0 "" \
  order "$CUTLOG" 'cloud-init status --wait' 'cloud-init status --wait' 'user\.box\.unfinished= ' '^incus snapshot create'
mkdir "$MWORK/quick"
# shellcheck disable=SC2016  # bin/box's
sed 's/ events_open 15 || next_event "$instance" 30/ :/; '"s|^\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|; s|\$root/seed|$ROOT/seed|" "$BOX" > "$MWORK/quick/box"; chmod +x "$MWORK/quick/box"
mint_mute() { FAKE_CUTS=99 BOX="$MWORK/quick/box" mintbox "$CUTLOG" new --name w1 --container; }
check "mint: one that never brings an answer ends, and says that (#349)" 1 "could not see whether cloud-init is done in w1, so refusing to hand it over. Remove it: box rm w1" mint_mute
check "mint: ...with no snapshot, and the mark stays (#349)" 1 "" grep -E 'snapshot create|unfinished= ' "$CUTLOG"
mint_fails() { FAKE_CLOUD_RC=1 mintbox "$CUTLOG" new --name w1 --container; }
check "mint: a cloud-init that failed is that, and not a cut (#349)" 1 "cloud-init FAILED in w1" mint_fails
check "mint: ...it is asked once (#349)" 0 "1" grep -c 'cloud-init status --wait' "$CUTLOG"
check "mint: ...with no snapshot, and the mark stays (#349)" 1 "" grep -E 'snapshot create|unfinished= ' "$CUTLOG"
echo 'user.box.unfinished clone' > "$MWORK/taken.cfg"
mkdir "$MWORK/taken"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\ncase "$1" in copy|launch) echo "Error: Instance already exists" >&2; exit 1 ;; esac\nexec "%s/incus" "$@"\n' "$MSHIM" > "$MWORK/taken/incus"; chmod +x "$MWORK/taken/incus"
# shellcheck disable=SC2317,SC2329  # check calls it
cut_taken() { FAKE_CFG="$MWORK/taken.cfg" SHIM_PREFIX="$MWORK/taken" mintbox "$CUTLOG" new --name w1 "$@"; }
check "mint: a name that such a box has is said to be that (#349)" 1 "w1 is not finished: 'box new' is still making it, or was ended too early. If it was, remove it: box rm w1" cut_taken --container
mint_from() { cut_taken --from work; }
check "clone: a source that is not finished is refused (#349)" 1 "work is not finished" mint_from
check "clone: ...before the copy (#349)" 1 "" grep '^incus copy' "$CUTLOG"

PRISTINE_OFF_LOG="$MWORK/pristine-off.log"
BOX_SNAPSHOT_PRISTINE=0 \
  mintbox "$PRISTINE_OFF_LOG" new --name pristine-off --container >/dev/null 2>&1
check "mint: BOX_SNAPSHOT_PRISTINE=0 still suppresses the sole mark (#213)" 1 "" \
  grep -q '^incus snapshot create ' "$PRISTINE_OFF_LOG"

PRISTINE_FAIL_LOG="$MWORK/pristine-fail.log"
pristine_failure_mint() {
  FAKE_PRISTINE_FAIL=1 \
    mintbox "$PRISTINE_FAIL_LOG" new --name pristine-fail --container
}
check "mint: a refused pristine snapshot still leaves the mint successful (#104, #213)" 0 "ready" \
  pristine_failure_mint
check "mint: the refused pristine snapshot remains a loud warning (#104, #213)" 0 "WARNING" \
  pristine_failure_mint
# Each key on its own check: a single grep for the whole block would go green
# on a partial stamp, and "which fact was dropped" is the useful failure.
check "mint: stamps the schema — the stamp's SHAPE, not the box version (#103)" \
  0 "user.box.schema=1" launchline "$MLOG"
check "mint: ...and no other" 1 "" launch_has "$MLOG" 'user\.box\.schema=[^1]'
check "mint: stamps the box version that minted it (#103)" \
  0 "user.box.version=$(cat "$ROOT/VERSION")" launchline "$MLOG"
check "mint: stamps the base image ALIAS asked for (#103)" \
  0 "user.box.image=images:debian/13/cloud" launchline "$MLOG"
check "mint: stamps the mode it minted as (#103)" \
  0 "user.box.mode=container" launchline "$MLOG"
# The demand, not just the outcome: TYPE already says CT afterwards, but only
# the mint knew whether a container was ASKED for or fallen back into.
check "mint: stamps the mode that was ASKED, not only the outcome (#103)" \
  0 "user.box.mode.asked=container" launchline "$MLOG"
check "mint: execs no converger in the guest (#214)" 1 "" \
  grep -q '^incus exec .* bootstrap' "$MLOG"
check "mint: the default path takes the small cpu row (#159)" 0 "" \
  launch_has "$MLOG" 'limits\.cpu=2'
check "mint: the default path takes the small memory row (#159)" 0 "" \
  launch_has "$MLOG" 'limits\.memory=2GiB'
check "mint: cloud-init creates no user (#291)" 1 "" \
  launch_has "$MLOG" 'name: "'
# The shim curl fails every call, so a probe would both log a line and take the
# mint down with it.
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "mint: makes NO network request of its own (#214)" 0 "0" \
  bash -c 'grep -c . "$1" || true' _ "$MLOG.curl"
check "mint: stamps the origin (#103)" 0 "user.box.origin=mint" launchline "$MLOG"
check "mint: launches ON the box-profile profile — the placement contract (#229)" 0 "" \
  launch_has "$MLOG" ' --profile box-profile( |$)'
for k in schema version image mode created origin; do
  check "mint: stamps user.box.$k (#103, #214)" 0 "" \
    launch_has "$MLOG" "user\.box\.$k="
done

# A server box (#288): VM only, autostart, medium — through the same mint path
# every box takes.
RVLOG="$MWORK/require-vm-container.log"
check "mint: --require-vm --container is refused when driven (#68, #288)" 2 "--require-vm refuses container mode" \
  mintbox "$RVLOG" new --name rv --require-vm --container
check "mint: ...and nothing was launched" 1 "" grep -q 'incus launch' "$RVLOG"
STAGINGLOG="$MWORK/staging.log"
mintbox "$STAGINGLOG" new --name staging --size medium --autostart --require-vm >/dev/null 2>&1
check "mint staging: --autostart stamps the server autostart demand (#68, #288)" 0 "" \
  grep -qE '^incus config set staging .*boot\.autostart=true' "$STAGINGLOG"
check "mint staging: --require-vm launches as a VM (#68, #288)" 0 "" \
  launch_has "$STAGINGLOG" ' --vm '
check "mint staging: --size medium keeps its 60GiB VM root device (#68, #288)" 0 "" \
  launch_has "$STAGINGLOG" 'root,size=60GiB'
check "mint staging: disables VM secure boot (#159)" 0 "" \
  launch_has "$STAGINGLOG" 'security\.secureboot=false'
# The dedicated seed converges NOTHING at mint (#214) — the whole server
# posture is operator-run now, exactly as its tailnet join always was.
check "mint staging: execs no converger of its own (#214)" 1 "" \
  grep -qE '^incus exec staging .* bootstrap' "$STAGINGLOG"
check "mint staging: renders no installer line into its seed (#214)" 1 "" \
  launch_has "$STAGINGLOG" 'install\.sh'
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "mint staging: makes no network request either (#214)" 0 "0" \
  bash -c 'grep -c . "$1" || true' _ "$STAGINGLOG.curl"

# The public size table and its two higher precedence rungs, driven through a
# real shimmed mint. VM mode makes the disk device visible on the launch argv.
MEDIUMLOG="$MWORK/medium-size.log"
mintbox "$MEDIUMLOG" new --name medium --size medium --vm >/dev/null 2>&1
check "mint size: medium resolves to 4 cpu (#159)" 0 "" \
  launch_has "$MEDIUMLOG" 'limits\.cpu=4'
check "mint size: medium resolves to 8GiB memory (#159)" 0 "" \
  launch_has "$MEDIUMLOG" 'limits\.memory=8GiB'
check "mint size: medium resolves to a 60GiB disk (#159)" 0 "" \
  launch_has "$MEDIUMLOG" 'root,size=60GiB'
LARGELOG="$MWORK/large-size.log"
mintbox "$LARGELOG" new --name large --size large --vm >/dev/null 2>&1
check "mint size: large resolves to 8 cpu (#159)" 0 "" \
  launch_has "$LARGELOG" 'limits\.cpu=8'
check "mint size: large resolves to 16GiB memory (#159)" 0 "" \
  launch_has "$LARGELOG" 'limits\.memory=16GiB'
check "mint size: large resolves to a 120GiB disk (#159)" 0 "" \
  launch_has "$LARGELOG" 'root,size=120GiB'
FLAGBEATS="$MWORK/flag-beats-size.log"
mintbox "$FLAGBEATS" new --name flagbeats \
  --size medium --cpu 2 --container >/dev/null 2>&1
check "mint size: --cpu beats --size medium (#159)" 0 "" \
  launch_has "$FLAGBEATS" 'limits\.cpu=2'
ENVBEATS="$MWORK/env-beats-size.log"
BOX_CPU=1 mintbox "$ENVBEATS" new --name envbeats \
  --size medium --container >/dev/null 2>&1
check "mint size: BOX_CPU beats --size medium (#159)" 0 "" \
  launch_has "$ENVBEATS" 'limits\.cpu=1'

# box creates no users since 0.11.0 (#291): --user on new refuses before any
# daemon call, so nothing is launched.
USERLOG="$MWORK/user-override.log"
mintbox "$USERLOG" new --name ada --user ada --container >/dev/null 2>&1
check "mint: --user launches nothing — it is refused (#291)" 1 "" grep -q 'incus launch' "$USERLOG"
# The pin environment is INERT at the mint, not merely at the renderer: box
# reads neither variable, so neither reaches the seed, the stamp or the network.
PINENVLOG="$MWORK/pin-env.log"
RIG_REPO=you/rig RIG_REF=0.3.0 \
  mintbox "$PINENVLOG" new --name pinned --container >/dev/null 2>&1
check "mint: a set pin changes nothing about the seed (#214)" 1 "" \
  launch_has "$PINENVLOG" 'you/rig|0\.3\.0'
check "mint: a set pin stamps nothing (#214)" 1 "" \
  launch_has "$PINENVLOG" 'user\.box\.rig'
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "mint: a set pin probes nothing (#214)" 0 "0" \
  bash -c 'grep -c . "$1" || true' _ "$PINENVLOG.curl"
check "mint: a set pin warns about nothing (#214)" 1 "" \
  grep -qiE 'RIG_RE(PO|F)' "$PINENVLOG.out"

# --- the identity (#181) ----------------------------------------------------
# The SHAPE, not merely the presence: a hostname, the box's own name or a
# counter would all satisfy a bare "is set", and none of them is stable across
# the rename this key exists for. The assertion is stricter than box_id()'s own
# parser on purpose — the parser accepts any well-formed UUID because its job
# is to refuse garbage, while what the kernel actually hands out is a v4, and
# a source that quietly stopped being one is worth a red.
check "mint: stamps a stable identity — a v4 UUID (#181)" 0 "" \
  launch_has "$MLOG" 'user\.box\.id=[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'
# Drawn on the HOST, and the function that draws it never speaks to a guest.
# That is the whole argument against /etc/machine-id: a guest-side identity is
# unreadable while the box is stopped, absent until first boot, and writable by
# the agents the box runs.
check "mint: the id comes from the host kernel (#181)" 0 "" \
  grep -qF '/proc/sys/kernel/random/uuid' "$ROOT/bin/box"
box_id_never_asks_the_guest() {
  ! awk '/^box_id\(\) \{/,/^\}/' "$ROOT/bin/box" | grep -q 'incus'
}
check "mint: ...and box_id() never asks the box for it (#181)" 0 "" \
  box_id_never_asks_the_guest
# An id every box shares is not an identity. Two mints, two ids.
MLOG2="$MWORK/mint2.log"
check "mint: a second mint runs to completion" 0 "ready" \
  mintbox "$MLOG2" new --name w1b --container
stamped_id() { launchline "$1" | grep -oE 'user\.box\.id=[0-9a-f-]+' | head -1 | cut -d= -f2; }
mint_ids_differ() {
  local a b; a="$(stamped_id "$1")"; b="$(stamped_id "$2")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ]
}
check "mint: two boxes minted on one host get DIFFERENT ids (#181)" 0 "" \
  mint_ids_differ "$MLOG" "$MLOG2"
# A host that cannot answer gets no id — never a dead mint over a metadata
# key, and never an empty 'user.box.id=' that a config grep would find. This is
# the same absence every box minted before #181 carries, and every reader
# already tolerates it.
export SHIM_PREFIX="$NOUUID"
NOIDLOG="$MWORK/noid.log"
check "mint: a host with no UUID source still mints (#181)" 0 "ready" \
  mintbox "$NOIDLOG" new --name w7 --container
check "mint: ...and says out loud that this box has no stable id (#181)" 0 "no stable id" \
  mintbox "$NOIDLOG" new --name w7 --container
check "mint: ...stamping no id at all, rather than an empty key (#181)" 1 "" \
  launch_has "$NOIDLOG" 'user\.box\.id'
unset SHIM_PREFIX
# The timestamp's SHAPE, so a local-time or seconds-since-epoch spelling fails
# here: UTC ISO 8601, which is the only form that sorts and travels.
check "mint: stamps the mint time as UTC ISO 8601 (#103)" 0 "" \
  launch_has "$MLOG" 'user\.box\.created=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
# The existing three keys are UNTOUCHED — the stamp extends the namespace, it
# does not rewrite it, and box_user()/the login hint read two of them.
check "mint: the pre-existing boundary tag still rides the same line" \
  0 "user.box=1" launchline "$MLOG"
check "mint: no longer stamps a template — there is none (#288)" \
  1 "" launch_has "$MLOG" 'user\.box\.template='
check "mint: ...while the launch line itself was read (the absence is real)" \
  0 "user.box=1" launchline "$MLOG"
check "mint: the user stamp is gone (#291)" \
  1 "" launch_has "$MLOG" 'user\.box\.user='
# Deliberately NOT stamped. limits.* already hold cpu/memory and a duplicate
# drifts the first time someone edits a limit by hand; a container's disk does
# not exist (its root rides the pool); and the tier is a fact about whoever is
# ASKING. Absence assertions, so a well-meant addition has to argue here first.
check "mint: does NOT duplicate cpu into the user.box namespace (#103)" 1 "" \
  launch_has "$MLOG" 'user\.box\.cpu'
check "mint: does NOT duplicate memory into the user.box namespace (#103)" 1 "" \
  launch_has "$MLOG" 'user\.box\.memory'
check "mint: does NOT stamp a disk — a container's does not exist (#103)" 1 "" \
  launch_has "$MLOG" 'user\.box\.disk'
check "mint: does NOT stamp the tier — it describes the asker, not the box (#103)" 1 "" \
  launch_has "$MLOG" 'user\.box\.tier'

# --- the resolved fingerprint: the alias is not a reproducible fact ---------
# $T_IMAGE is an unpinned alias on a moving remote. Incus resolves it during
# the launch and records what it landed on; box reads that back and pins it.
check "mint: pins the RESOLVED image fingerprint after the launch (#103)" 0 "" \
  grep -qF "config set w1 user.box.image.fingerprint=$FAKE_BASE_IMAGE" "$MLOG"
# shellcheck disable=SC2016  # expands in the child shell
check "mint: ...only once the agent has answered, or a VM may reboot without end (#317)" 0 "" bash -c '
  a="$(grep -n "file pull w1/" "$1" | head -1 | cut -d: -f1)"; s="$(grep -n "config set w1 user.box.image" "$1" | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$s" ] && [ "$a" -lt "$s" ]' _ "$MLOG"
check "mint: ...and it is a SECOND call, not something the launch could know" 1 "" \
  launch_has "$MLOG" 'image\.fingerprint'
# shellcheck disable=SC2016  # expands in the child shell
check "mint: the stream of events is closed while cloud-init runs (#339)" 0 "" bash -c '
  c="$(grep -nxE " +events_close .*" "$1" | cut -d: -f1)"; w="$(grep -n "cloud-init status --wait >&2" "$1" | cut -d: -f1)"
  for c in $c; do [ "$c" -ge "$w" ] || [ "$w" -ge $((c + 40)) ] || exit 0; done; exit 1' _ "$BOX"
# The load-bearing half of that design: a box that exists and boots must never
# be failed over a provenance field. With no fingerprint to be had, the mint
# still succeeds and the alias stands alone as the honest partial answer.
NOFP="$MWORK/nofp.log"
FAKE_BASE_IMAGE=""   # exported above; incus does not know what the alias resolved to
check "mint: an unknowable fingerprint does not fail the mint (#103)" 0 "ready" \
  mintbox "$NOFP" new --name w4 --container
check "mint: ...and it stamped no empty fingerprint key either (#103)" 1 "" \
  grep -q 'image.fingerprint' "$NOFP"
FAKE_BASE_IMAGE=deadbeefcafe0123456789

# THE MINT WITH NO NETWORK, end to end (#214): the shim curl fails every call.
OFFLINE="$MWORK/offline.log"
check "mint: a mint with the network down still succeeds (#214)" 0 "ready" \
  mintbox "$OFFLINE" new --name offline --container
check "mint: ...having launched a box, not died before the launch (#214)" 0 "" \
  grep -q '^incus launch ' "$OFFLINE"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "mint: ...and having asked the network nothing (#214)" 0 "0" \
  bash -c 'grep -c . "$1" || true' _ "$OFFLINE.curl"

# --- the clone: the sharpest edge of the whole stamp ------------------------
# 'incus copy' carries every user.* key forward (audit B2) — which is what
# makes a clone know its image for free, and is exactly why the stamp
# cannot ride along untouched. An inherited stamp does not go stale, it goes
# FALSE: the clone would claim a mint time it was not present for, by a box
# version that never saw it.
CLONELOG="$MWORK/clone.log"
check "clone: a shimmed 'box new --from' runs to completion" 0 "cloned" \
  mintbox "$CLONELOG" new --name w2 --from work/authed
check "clone: re-stamps the origin as a clone, not a mint (#103)" 0 "" \
  grep -qF 'user.box.origin=clone' "$CLONELOG"
# shellcheck disable=SC2016  # awk's fields
check "clone: gets its machine-id template before its first start (#311)" 0 "" \
  awk '/^incus config metadata show w2/ { t = NR } /^incus start w2/ && !s { s = NR } END { exit !(t && s && t < s) }' "$CLONELOG"
# Driven to the end, for what cmd_new does with the answer (#311): restarted
# only when the guest does not have the id it was given.
IDCLONE="$MWORK/id-clone.log"
idclone() { FAKE_IDSTATE="$MWORK/id" mintbox "$IDCLONE" new --name w2 --from work/authed; }
idclone_old() { FAKE_OLD_ID=1 idclone; }
check "clone: a guest that has its new machine-id is handed over (#311)" 0 "taken at its first boot" idclone
check "clone: ...without a restart (#311)" 1 "" grep '^incus restart' "$IDCLONE"
check "clone: a guest that kept its source's is reset (#311)" 0 "giving the instance its own identity" idclone_old
check "clone: ...by a restart (#311)" 0 "" grep -q '^incus restart -f w2' "$IDCLONE"
mint_taken() { FAKE_TAKEN=1 mintbox "$MWORK/taken.log" new --name w9 --container; }
check "mint: somebody else's box of that name is not handed over" 1 "It was left alone" mint_taken
# Another program took the name before the handover (1), or before the reset (2).
idclone_taken() { FAKE_TAKEN=1 idclone; }
idclone_taken_old() { FAKE_TAKEN=2 idclone_old; }
check "clone: somebody else's box of that name is not handed over" 1 "It was left alone" idclone_taken
check "clone: ...and gets no new machine-id" 1 "" grep '^incus exec w2 -- sh' "$IDCLONE"
check "clone: ...nor a restart for one" 1 "It was left alone" idclone_taken_old
check "clone: ...no restart at all" 1 "" grep '^incus restart' "$IDCLONE"
IDQUICK="$(mktemp -d)"; quick_limits "$IDQUICK"
idclone_hung() { FAKE_ID_HANGS=1 SHIM_PREFIX="$IDQUICK" idclone; }
check "clone: a guest that hangs when asked for its id is reset, not waited for (#311)" 0 "giving the instance its own identity" idclone_hung
# The rest between the copy and the handover (#307).
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/bash\n[[ "$*" != ${FAKE_HANGS_ON}* ]] || { /bin/sleep 6; exit 0; }\nexec "%s/incus" "$@"\n' "$MSHIM" > "$IDQUICK/incus"; chmod +x "$IDQUICK/incus"
hung_on() { FAKE_HANGS_ON="$1" SHIM_PREFIX="$IDQUICK" idclone; }
hung_reset() { FAKE_OLD_ID=1 hung_on "restart -f"; }
check "clone: a start that never returns is ended, and said (#307)" 1 "'incus start' was ended" hung_on "start w2"
check "clone: ...and the box that is left is named, with the way out" 1 "Remove it: box rm w2" hung_on "start w2"
check "clone: ...so is a config call (#307)" 1 "'incus config' was ended" hung_on "config set w2"
check "clone: ...and the restart of the reset (#307)" 1 "'incus restart' was ended" hung_reset
rm "$IDQUICK/timeout"
# ^C on a terminal, and a signal to the whole group without one, end box and the
# Incus call at once (#307). The call hangs; 'own' takes the signal for itself
# and exits 1, as Incus's client does for some of its calls.
cat > "$IDQUICK/incus" <<'SHIM'
#!/bin/bash
. "$DISK_STUB"
if [[ "$*" = ${FAKE_HANGS_ON}* ]]; then
  echo $$ >> "$FAKE_PIDS"
  [ -z "${FAKE_OWN:-}" ] || { trap 'kill $!; exit 1' INT; /bin/sleep 30 & wait; }
  exec /bin/sleep 30
fi
exec "$MSHIM/incus" "$@"
SHIM
CCPIDS="$MWORK/cc.pids"
cat > "$MWORK/cc" <<RUNNER
#!/usr/bin/env bash
exec env --default-signal=INT MSHIM="$MSHIM" FAKE_PIDS="$CCPIDS" FAKE_IDSTATE="$MWORK/id" FAKE_INCUS_LOG="$MWORK/cc.log" \
  PATH="$IDQUICK:$MSHIM:$NETSHIM:\$PATH" "$BOX" new --name w2 "\$@"
RUNNER
chmod +x "$MWORK/cc"
cc_begun() { local i; for i in {1..100}; do [ ! -s "$CCPIDS" ] || return 0; /bin/sleep 0.1; done; }
cc_left() {   # calls still alive a moment later
  local p i n=0
  for i in {1..20}; do
    n=0; while read -r p; do if kill -0 "$p" 2>/dev/null; then n=$((n + 1)); fi; done < "$CCPIDS"
    [ "$n" -gt 0 ] || break; /bin/sleep 0.1
  done
  while read -r p; do kill "$p" 2>/dev/null; done < "$CCPIDS"
  echo "exit $1, left $n"
}
on_pty() {   # on_pty <the call that hangs> <args of new...>
  local rc=0; export FAKE_HANGS_ON="$1"; shift; : > "$CCPIDS"
  { cc_begun; printf '\003'; /bin/sleep 2; } | timeout 12 script -qec "$MWORK/cc $*" /dev/null >/dev/null 2>&1 || rc=$?
  cc_left "$rc"
}
on_group() {   # on_group <signal> <the call that hangs> <args of new...>
  local rc=0 p sig="$1"; export FAKE_HANGS_ON="$2"; shift 2; : > "$CCPIDS"
  setsid "$MWORK/cc" "$@" </dev/null >/dev/null 2>&1 & p=$!
  cc_begun; kill -s "$sig" -- "-$p"; wait "$p" || rc=$?
  cc_left "$rc"
}
if command -v script >/dev/null 2>&1 && script --version 2>/dev/null | grep -q util-linux; then
  check "^C ends box new and the launch (#307)" 0 "exit 130, left 0" on_pty launch --container
  check "^C ...a start (#307)" 0 "exit 130, left 0" on_pty "start w2" --from work/authed
  check "^C ...a call whose failure box would shrug off (#307)" 0 "exit 130, left 0" on_pty "exec w2 -- sh -c PYTHONUNBUFFERED=1" --container
  cc_own() { FAKE_OWN=1 on_pty "$@"; }
  check "^C ...also where the client takes it for itself (#307)" 0 "exit 130, left 0" cc_own "exec w2 -- sh -c PYTHONUNBUFFERED=1" --container
fi
check "INT to the group ends box new and its call (#307)" 0 "exit 130, left 0" on_group INT "start w2" --from work/authed
check "TERM ...too (#307)" 0 "exit 143, left 0" on_group TERM "start w2" --from work/authed
check "HUP ...too (#307)" 0 "exit 129, left 0" on_group HUP "start w2" --from work/authed
unset FAKE_HANGS_ON
rm -rf "$IDQUICK"
# Read off the source, so that a new call cannot come in without a limit: what is
# left is the check for the name, the copy, the import and the wait for cloud-init.
unlimited() {
  awk '/^(exact_list|still_ours|start_again|seed_arrived|wait_agent|reset_identity|template_identity|identity_took|storage_driver|refuse_foreign_config|snapshot_mark|narrate_resources|keep_qemu_logs|agent_forensics|cmd_new|cmd_import|await_box|guest_answers)\(\) \{/ { on = 1 }
       /^\}/ { on = 0 }
       on && !/^ *#/ && !/(echo|die|agent_forensics) .*incus/ && /(^|[ (])incus [a-z]/ && !/bounded [^ ]+ incus / { sub(/^ +/, ""); print }' "$BOX"
}
unlimited_count() { unlimited | wc -l; }
limits_missing() { unlimited | grep -vE '^(incus copy |if incus config show |incus import |\{ said="\$\(incus exec .*cloud-init status --wait )'; }
check "new, import: every other call on the way to the handover has a limit (#307)" 1 "" limits_missing
check "new, import: ...and those four are the ones the source has (#307)" 0 "4" unlimited_count
# A fixed address stays with the source (#311).
DEVLOG="$MWORK/devices.log"
clonedevs() { FAKE_DEVICES="$1" mintbox "$DEVLOG" new --name w2 --from work/authed "${@:2}"; }
before_start() {   # before_start <log> <the call, whole>
  awk -v c="incus $2 " '$0 == c { c_at = NR } /^incus start / && !s { s = NR } END { exit !(c_at && s && c_at < s) }' "$1"
}
check "clone: with a fixed address of its source's (#311)" 0 "cloned" clonedevs $'data\neth0\nroot'
check "clone: ...that goes before the first start (#311)" 0 "" before_start "$DEVLOG" "config device unset w2 eth0 ipv4.address"
check "clone: ...and the devices stay (#311)" 1 "" grep 'config device remove' "$DEVLOG"
check "clone: without an eth0 of its own nothing is changed (#311)" 0 "cloned" clonedevs ""
check "clone: ...no device is touched (#311)" 1 "" grep -E 'config device (remove|unset)' "$DEVLOG"
check "clone --remote: the address goes on that remote (#311)" 0 "cloned" clonedevs eth0 --remote lab
check "clone: ...that one (#311)" 0 "" before_start "$DEVLOG" "config device unset lab:w2 eth0 ipv4.address"
clonedevs_dead() { FAKE_DEVICES_DEAD=1 clonedevs ""; }
check "clone: devices that cannot be read end it (#311)" 1 "Error: no devices today" clonedevs_dead
check "clone: ...before the start (#311)" 1 "" grep '^incus start' "$DEVLOG"
check "clone: the host socket stays with its source (#309)" 0 "box: not taken along: host-socket" clonedevs $'host-socket\nroot'
check "clone: ...before the first start (#309)" 0 "" before_start "$DEVLOG" "config device remove w2 -- host-socket"
check "clone: says how to wait for cloud-init, which runs again (#311, #320)" 0 "box wait-ready w2 --booted" idclone
# A box that needed the extra start, driven to the end (#307). Incus reads
# STOPPED until that start; then box's own look into the guest runs for real,
# with $MWORK/seed as the guest's seed directory. 'sleep' is a no-op.
LOST="$(mktemp -d)"
printf '#!/bin/sh\nexit 0\n' > "$LOST/sleep"
cat > "$LOST/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
up() { [ "$(grep -cE '^incus start (lab:)?w5' "$FAKE_INCUS_LOG")" -ge "$FAKE_UP_AT" ]; }
a="$*"; a="${a/lab: /}"   # an argument of its own for a list, else before the name
case "${a/lab:/}" in
  "list ^w5$ "*"--columns s") if up; then echo RUNNING; else echo STOPPED; fi; exit ;;
  "list ^w5$ "*"--columns s,user"*) if up; then echo RUNNING,1,; else echo STOPPED,1,; fi; exit ;;
  "file pull w5/etc/passwd "*) up; exit ;;
  "exec w5 -- "*"cloud-init status --wait"*) echo "${FAKE_CLOUD_RC:-0}"; exit ;;
  "exec w5 -- sh -c "*nocloud-net*)
    printf 'seed looked for\n' >> "$FAKE_INCUS_LOG"
    [ "$(grep -c '^seed looked for' "$FAKE_INCUS_LOG")" -gt "${FAKE_MUTE:-0}" ] || exit 1
    shift 5; s="$1"; shift
    exec sh -c "${s//\/var\/lib\/cloud\/seed\/nocloud-net/$SEED}" "$@" ;;
esac
exec "$MSHIM/incus" "$@"
SHIM
chmod +x "$LOST/incus" "$LOST/sleep"
# A copy of box whose 30 seconds of STOPPED are one.
mkdir -p "$LOST/tree/bin"; for f in "$ROOT"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$LOST/tree/"; done
# shellcheck disable=SC2016  # bin/box's
sed 's/rest=$((30 - /rest=$((1 - /' "$BOX" > "$LOST/tree/bin/box"; chmod +x "$LOST/tree/bin/box"
lost() {   # lost <the extra start's number> <name in the seed, or none> <args of new...>
  local at="$1" seed="$2"; shift 2
  rm -rf "$MWORK/seed"; mkdir "$MWORK/seed"
  if [ "$seed" != none ]; then
    printf 'instance-id: %s\nlocal-hostname: %s\n' "$seed" "$seed" > "$MWORK/seed/meta-data"
    echo '#cloud-config' > "$MWORK/seed/user-data"
  fi
  [ -z "${NO_USERDATA:-}" ] || : > "$MWORK/seed/user-data"
  TMPDIR="$MWORK" MSHIM="$MSHIM" SEED="$MWORK/seed" FAKE_UP_AT="$at" SHIM_PREFIX="$LOST" BOX="$LOST/tree/bin/box" FAKE_IDSTATE="$MWORK/id" \
    mintbox "$MWORK/lost.log" new --name w5 "$@"
}
lost_said() { grep -qF -- "$1" "$MWORK/lost.log"; }
check "mint: a box that lost its first boot after the seed arrived is handed over (#307)" 0 "ready" lost 1 w5 --container
check "mint: ...and the seed was looked for (#307)" 0 "" lost_said "seed looked for"
check "mint: one that stopped before the seed arrived is not (#307)" 1 "the box is incomplete" lost 1 none --container
check "mint: ...the evidence is kept (#307)" 0 "" grep -qF "forensics kept in" "$MWORK/lost.log.out"
check "mint: ...and nothing of it is called pristine (#307)" 1 "" lost_said "snapshot create"
lost_half() { NO_USERDATA=1 lost 1 w5 --container; }
check "mint: ...so is one whose user-data is empty (#307)" 1 "the box is incomplete" lost_half
lost_mute() { FAKE_MUTE="$1" lost 1 w5 --container; }
check "mint: a look into the guest that fails is no missing seed, and is made again (#307)" 0 "ready" lost_mute 2
check "mint: ...three times, then box says that it could not look (#307)" 1 "box could not look for its cloud-init seed" lost_mute 99
check "mint: ...and does not call the box incomplete (#307)" 1 "" grep -qF "the box is incomplete" "$MWORK/lost.log.out"
check "mint: ...three looks, no more (#307)" 0 "3" grep -c "^seed looked for" "$MWORK/lost.log"
lost_far() { FAKE_SNAPS="pristine,x" lost 2 "$1" --from work/authed --remote lab; }
check "clone --remote: the hint to wait names the remote (#311)" 0 "box wait-ready w5 --booted --remote lab" lost_far w5
check "clone --remote: ...so does the one to clone the snapshot (#311)" 0 "box new --name <new> --from w5/pristine --remote lab" lost_far w5
check "clone --remote: ...and the one to remove a box that is refused (#307)" 1 "(box rm w5 --remote lab)" lost_far work
mint_far() { lost 1 w5 --container --remote lab; }
mint_far_fails() { FAKE_CLOUD_RC=1 mint_far; }
check "mint --remote: so does the hint to enter it" 0 "box shell w5 --remote lab" mint_far
check "mint --remote: ...the one to restore it" 0 "box restore w5 pristine --remote lab" mint_far
check "mint --remote: ...the one to look at it when it is incomplete" 1 "box incus w5 --remote lab -- exec {}" mint_far_fails
check "mint --remote: ...and the one to remove it then" 1 "box rm w5 --remote lab" mint_far_fails
# Read off the source, so that a new hint cannot leave it out. An import has no
# --remote, and a usage line is not a command to copy.
# shellcheck disable=SC2016  # the $-words are bin/box's
hints_without_remote() {   # not 'box socket', which has no --remote
  sed '/^cmd_socket() {/,/^}/s/.*//' "$BOX" | grep -nE "(echo|die|usage_error) .*box ([a-z-]+ )+(--from )?[$](box|name|2|[{](args|1|inst))|see 'box list'" | grep -vF -e '$at_remote' -e '"usage: '
}
check "every hint that names a box names its remote" 1 "" hints_without_remote
check "clone: one that has its own seed after the extra start is handed over (#307)" 0 "cloned" lost 2 w5 --from work/authed
check "clone: one that still has its source's is not (#307)" 1 "the box is incomplete" lost 2 work --from work/authed
check "mint: without an extra start nobody looks for the seed (#307)" 1 "" grep -q nocloud-net "$MLOG"
rm -rf "$LOST"
check "clone: names the source it was taken from — one hop (#103)" 0 "" \
  grep -qF 'user.box.origin.from=work/authed' "$CLONELOG"
check "clone: re-stamps the box version that made THIS instance (#103)" 0 "" \
  grep -qF "user.box.version=$(cat "$ROOT/VERSION")" "$CLONELOG"
check "clone: re-stamps a fresh created time (#103)" 0 "" \
  grep -qE 'user\.box\.created=[0-9]{4}-[0-9]{2}-[0-9]{2}T' "$CLONELOG"
# The other half of the decision, and the reason it is a decision at all: the
# LINEAGE key, the image, is left alone on purpose: the clone's disk genuinely
# came from it.
check "clone: does NOT re-stamp the image — the disk really came from it (#103)" 1 "" \
  restamp_has "$CLONELOG" 'user\.box\.image'
# The third column, and the one review found: 'mode.asked' is neither lineage
# nor re-stampable. It is a mint-event fact whose asker was the SOURCE's
# operator, and a clone refuses --vm/--container, so nobody was asked anything
# here. It is CLEARED — there is no true value to give it.
check "clone: clears the inherited mode.asked — nobody asked THIS box (#103)" 0 "" \
  restamp_has "$CLONELOG" ' -c user\.box\.mode\.asked= '
# In the copy itself: a clone is never observable, however box ends, wearing its
# source's provenance (#103, #349).
check "clone: ...and nothing of the stamp comes after the copy (#349)" 1 "" \
  grep -E 'config (set|unset) .*user\.box\.(id|origin|created|version|mode)' "$CLONELOG"

check "clone: is marked, and does not start with the host, in the copy itself (#349)" 0 "" \
  restamp_has "$CLONELOG" ' -c user\.box\.unfinished=clone -c boot\.autostart=false '
clone_starts() { FAKE_CFG="$MWORK/starts.cfg" mintbox "$CUTLOG" new --name w2 --from work/authed >/dev/null; order "$CUTLOG" '^incus copy ' '^incus start w2' 'config set w2 user\.box\.unfinished= boot\.autostart=true '; }
echo 'boot.autostart true' > "$MWORK/starts.cfg"
check "clone: at the end it takes that from its source, and the mark goes (#349)" 0 "" clone_starts
clone_unreset() { FAKE_RESET_CUT=1 FAKE_OLD_ID=1 mintbox "$CUTLOG" new --name w2 --from work/authed; }
check "clone: a new identity that the guest did not confirm is none (#349)" 1 "could not reset the clone's machine-id" clone_unreset
check "clone: ...the mark stays (#349)" 1 "" grep 'unfinished= ' "$CUTLOG"

# The identity is the sharpest case of the sharpest edge (#181). Every OTHER
# inherited key is either lineage that stays true or a fact box re-stamps;
# an inherited id is a clone asserting it IS its source, to every reader that
# trusts the id to mean one box.
check "clone: re-stamps a fresh id — a clone is a different box (#181)" 0 "" \
  restamp_has "$CLONELOG" 'user\.box\.id=[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'
restamp_id() { grep '^incus copy ' "$1" | grep -oE 'user\.box\.id=[0-9a-f-]+' | head -1 | cut -d= -f2; }
clone_id_is_its_own() {
  local c m; c="$(restamp_id "$CLONELOG")"; m="$(stamped_id "$MLOG")"
  [ -n "$c" ] && [ "$c" != "$m" ]
}
check "clone: ...and not a constant this build hands every box (#181)" 0 "" \
  clone_id_is_its_own
# The degraded clone is the one case where doing nothing is wrong. No id can be
# drawn, and 'incus copy' has already carried the source's in — so it is UNSET,
# the same call mode.asked gets, for a stronger reason: a false identity is
# worse than none.
export SHIM_PREFIX="$NOUUID"
NOIDCLONE="$MWORK/noid-clone.log"
check "clone: a host with no UUID source still clones (#181)" 0 "cloned" \
  mintbox "$NOIDCLONE" new --name w8 --from work/authed
check "clone: ...and UNSETS the id it inherited from the source (#181)" 0 "" \
  restamp_has "$NOIDCLONE" ' -c user\.box\.id= '
check "clone: ...and says out loud that this clone has no stable id (#181)" 0 "no stable id" \
  mintbox "$NOIDCLONE" new --name w8 --from work/authed
unset SHIM_PREFIX

# --- a clone's SIZING: the flags that ride the copy, and the silent case ----
# Two halves of one defect (#171). The flags were refused on --from on #57's
# premise that honouring them meant a post-hoc resize; they do not — 'incus
# copy' takes -c/-d and the root override is applied before the volume is
# created, so nothing is ever resized. And the refusal only ever fired if the
# flags were PASSED: drop them and the box came up sized by its source or its
# template with nothing saying what that size was — true of the fresh mint as
# much as the clone, which is why D6 narrates both.
#
# What box prints is DRIVEN, never matched. The issue's own proposed message
# read 'box incus <box> -- config set limits.cpu 2', which cmd_incus turns
# into 'incus config set limits.cpu 2 <inst>' — the instance in the value's
# place, because it is appended when no {} appears. A text assertion would
# have shipped that verbatim.
#
# A source with its own root device, which is what box's VM mints produce.
LOCALROOT="$MWORK/localroot.yaml"
cat > "$LOCALROOT" <<'YAML'
architecture: x86_64
config:
  limits.cpu: "4"
  limits.memory: 8GiB
devices:
  root:
    path: /
    pool: default
    size: 60GiB
    type: disk
name: work
YAML
# ...and one whose root comes from the profile: the case copy.go cannot serve.
PROFROOT="$MWORK/profroot.yaml"
cat > "$PROFROOT" <<'YAML'
architecture: x86_64
config:
  limits.cpu: "4"
devices:
  eth0:
    name: eth0
    type: nic
name: work
YAML

copyline() { grep -m1 '^incus copy ' "$1"; }
SIZELOG="$MWORK/size.log"
FAKE_SHOW="$(cat "$LOCALROOT")"; export FAKE_SHOW
check "clone sizing: --from WITH the size flags now mints (#171 D1)" 0 "cloned" \
  mintbox "$SIZELOG" new --name w9 --from work --cpu 2 --memory 4GiB --disk 20GiB
# The whole mechanism on one line: the override rides the copy, so the volume
# is created at the size asked for. A second call fixing it up afterwards would
# be the post-hoc resize #57 ruled out, and is not this.
check "clone sizing: the cpu override rides the copy (#171 D1)" 0 "-c limits.cpu=2" \
  copyline "$SIZELOG"
check "clone sizing: the memory override rides the copy (#171 D1)" 0 "-c limits.memory=4GiB" \
  copyline "$SIZELOG"
check "clone sizing: the root size rides it as a DEVICE override (#171 D1)" \
  0 "-d root,size=20GiB" copyline "$SIZELOG"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: ...in ONE copy call, not a copy and a fix-up (#171 D1)" 0 "1" \
  bash -c 'grep -c "^incus copy " "$1"' _ "$SIZELOG"
check "clone sizing: ...and nothing resizes it afterwards (#57, #171 D1)" 1 "" \
  grep -qE '^incus config (device )?set w[0-9]* .*(limits\.|size)' "$SIZELOG"
# -s beside -d root,size= silently DROPS the sizing: applyStoragePool's
# fallback rebuilds the root device as {type, path, pool} and discards the
# size. box passes no pool flag today and this is what stops one arriving.
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: the copy argv never carries -s/--storage (#171 D2)" 1 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -qE " (-s|--storage) "' _ "$SIZELOG"
# Only a flag actually passed contributes an argument.
SIZELOG2="$MWORK/size-cpu.log"
check "clone sizing: one flag, one override (#171 D1)" 0 "cloned" \
  mintbox "$SIZELOG2" new --name w9 --from work --cpu 2
check "clone sizing: ...the cpu override is there (#171 D1)" 0 "-c limits.cpu=2" \
  copyline "$SIZELOG2"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: ...and no memory the caller never asked for (#171 D1)" 1 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -qF "limits.memory"' _ "$SIZELOG2"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: ...and no root device the caller never asked for (#171 D1)" 1 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -qF "root,size"' _ "$SIZELOG2"
# A plain clone is untouched by all of it: no flags, no sizes.
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: a flagless clone passes no sizes at all (#171 D1)" 1 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -qE " (-c limits|-d )"' _ "$CLONELOG"
# The clone's own seed (#320): on the copy, so the first start has it. The log has
# spaces for its line ends.
clone_seed() { copyline "$1" | sed 's/.*cloud-init\.user-data=//; s/ -c .*//; s/ *$//'; }
check "clone: gets a seed that only says that there are no users (#320)" 0 "" \
  test "$(clone_seed "$CLONELOG")" = '#cloud-config users: []'
check "clone: ...also with the size flags (#320)" 0 "" \
  test "$(clone_seed "$SIZELOG")" = '#cloud-config users: []'
check "mint: a box from the plain image still installs its packages (#320)" 0 "package_update: true" launchline "$MLOG"

# The pre-flight (D2). incus's copy.go does not merge a -d override onto a
# profile-inherited device the way create.go does — it installs the override AS
# the device, so a profile-rooted source would be copied with a root of 'size'
# and nothing else: no type, no path, not a root disk at all.
check "clone sizing: box reads the source's OWN devices (#171 D2)" 0 "" \
  grep -qE '^incus config show work *$' "$SIZELOG"
check "clone sizing: ...never --expanded, which folds the profile back in (#171 D2)" 1 "" \
  grep -qF 'config show --expanded' "$SIZELOG"
# D3: die BEFORE the copy. Not a warning-and-proceed — the caller asked for a
# 20GiB clone, and handing them the source's size with a note beside it is the
# silent wrong-sizing this issue opened on.
SIZELOG3="$MWORK/size-profroot.log"
FAKE_SHOW="$(cat "$PROFROOT")"; export FAKE_SHOW
check "clone sizing: a profile-rooted VM source DIES, exit 1 (#171 D3)" \
  1 "no root device of its own" \
  mintbox "$SIZELOG3" new --name w9 --from work --cpu 2 --disk 20GiB
# Asserted on the shim's record, not on the message: a message that says
# nothing was created, while the copy ran, is the failure mode #160 named.
check "clone sizing: ...and NO copy ran at all (#171 D3)" 1 "" \
  grep -q '^incus copy ' "$SIZELOG3"
check "clone sizing: ...it says nothing was created (#171 D3)" \
  0 "NOTHING WAS CREATED" cat "$SIZELOG3.out"
check "clone sizing: ...and that --cpu/--memory went nowhere either (#171 D3)" \
  0 "were not applied" cat "$SIZELOG3.out"
check "clone sizing: ...names the condition it refused on (#171 D3)" \
  0 "comes from a profile" cat "$SIZELOG3.out"
check "clone sizing: ...and offers the two measured routes (#171 D3)" \
  0 "drop --disk" cat "$SIZELOG3.out"
check "clone sizing: ...the second being a fresh mint (#171 D3)" \
  0 "mint fresh with --disk" cat "$SIZELOG3.out"
# The house rule, asserted the way #160's wall asserts it: ANCHORED. A line
# that begins 'incus ' or 'box ' reads as a command to run, and the verb that
# would fix the source is triage's inference off the copy.go divergence — a
# route nobody here has watched work. Naming a mechanism mid-sentence is fine;
# the anchor is exactly what draws that line.
no_command_lines() {   # no_command_lines <output-file>
  ! sed 's/^box: *//' "$1" | grep -qE '^(incus|box) '
}
check "clone sizing: the refusal prints NO runnable line, anchored (#171 D3)" 0 "" \
  no_command_lines "$SIZELOG3.out"
# ...and specifically not the override verb, which is the one it must not hand
# out however it is phrased.
check "clone sizing: ...and never the unwatched override verb (#171 D3)" 1 "" \
  grep -qF 'config device override' "$SIZELOG3.out"
# Not forceable, unlike #160's wall: --force cannot buy a device that is not a
# root disk, so there is no door through this one.
SIZELOG4="$MWORK/size-forced.log"
check "clone sizing: --force does NOT buy past it (#171 D3)" \
  1 "no root device of its own" \
  mintbox "$SIZELOG4" new --name w9 --from work --disk 20GiB --force
check "clone sizing: ...and forced or not, no copy ran (#171 D3)" 1 "" \
  grep -q '^incus copy ' "$SIZELOG4"
# D4: a container has a size like a VM since #340.
SIZELOG5="$MWORK/size-ct.log"
export FAKE_TYPE=CONTAINER
FAKE_SHOW="$(cat "$LOCALROOT")" check "clone sizing: a container's size rides the copy like a VM's (#340)" \
  0 "ready" mintbox "$SIZELOG5" new --name w9 --from work --cpu 2 --disk 20GiB
check "clone sizing: ...the copy really ran (#171 D4)" 0 "" \
  grep -q '^incus copy ' "$SIZELOG5"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone sizing: ...with the size (#340)" 0 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -qF "root,size"' _ "$SIZELOG5"
check "clone sizing: ...while --cpu still rides it (#171 D4)" 0 "-c limits.cpu=2" \
  copyline "$SIZELOG5"
unset FAKE_TYPE
# Fail CLOSED on an unreadable source: no answer is not a yes. A false negative
# costs a refusal and a rerun; a false positive writes a non-root-disk device
# onto a fresh clone.
SIZELOG6="$MWORK/size-blind.log"
export FAKE_SHOW=""
check "clone sizing: an unreadable source refuses rather than guessing (#171 D2)" \
  1 "could not be read" \
  mintbox "$SIZELOG6" new --name w9 --from work --disk 20GiB
check "clone sizing: ...and no copy ran on the blind read either (#171 D2)" 1 "" \
  grep -q '^incus copy ' "$SIZELOG6"
# The one the pre-flight is FOR, and the one an earlier cut of this branch got
# wrong: stdout that parses as a local root device, and a STATUS that says the
# read failed. 'config show || true' discards the status and then believes the
# bytes — which attaches -d root,size= to a copy from a source box never
# actually read, the exact false positive D2 exists to prevent. The stanza here
# is the GOOD one, so nothing but the status can be what refuses it.
SIZELOG8="$MWORK/size-readfail.log"
FAKE_SHOW="$(cat "$LOCALROOT")"; export FAKE_SHOW
export FAKE_SHOW_RC=1
check "clone sizing: a FAILED read refuses, however good its stdout looked (#171 D2)" \
  1 "could not be read" \
  mintbox "$SIZELOG8" new --name w9 --from work --cpu 2 --disk 20GiB
check "clone sizing: ...and NO copy ran at all (#171 D2)" 1 "" \
  grep -q '^incus copy ' "$SIZELOG8"
# Belt and braces on the thing that actually breaks: the argv, not the prose.
# A helper that failed open would put this on the copy line.
check "clone sizing: ...so no -d rode a copy box never read (#171 D2)" 1 "" \
  grep -qF 'root,size=20GiB' "$SIZELOG8"
unset FAKE_SHOW_RC
# The cause line is the ONE thing that varies between the two refusals, and it
# varies because box knows the difference. A profile is what box saw; it is not
# what box says when it saw nothing.
check "clone sizing: an unread source is not blamed on a profile (#171 D3)" 1 "" \
  grep -qF 'comes from a profile' "$SIZELOG8.out"
check "clone sizing: ...and the profile-rooted source still is (#171 D3)" 0 \
  "comes from a profile" cat "$SIZELOG3.out"
# Everything else D3 was ruled to carry is identical on both arms — the
# situation is identical, only the cause differs.
check "clone sizing: ...the unread arm still says nothing was created (#171 D3)" \
  0 "NOTHING WAS CREATED" cat "$SIZELOG8.out"
check "clone sizing: ...still offers the two measured routes (#171 D3)" \
  0 "drop --disk" cat "$SIZELOG8.out"
check "clone sizing: ...and still prints no runnable line, anchored (#171 D3)" 0 "" \
  no_command_lines "$SIZELOG8.out"
export FAKE_SHOW=""
# ...while the flags with no precondition are untouched by any of it.
SIZELOG7="$MWORK/size-nodisk.log"
mintbox "$SIZELOG7" new --name w9 --from work --cpu 2 >/dev/null 2>&1 || true
check "clone sizing: ...and -c needs no pre-flight to ride the copy (#171 D2)" \
  0 "-c limits.cpu=2" copyline "$SIZELOG7"
unset FAKE_SHOW

# D6 — BOTH branches narrate, from the same helper, read off the daemon. The
# issue argued the clone was silent where the mint spoke; the mint speaks no
# more than the clone does, so ruling the clone alone would have left the same
# asymmetry pointing the other way.
SIZECFG="$MWORK/clone-sized.cfg"
cat > "$SIZECFG" <<'CFG'
user.box 1
limits.cpu 6
limits.memory 12GiB
CFG
SIZEDCLONE="$MWORK/sized-clone.log"
export FAKE_CFG="$SIZECFG" FAKE_ROOT_SIZE=80GiB
check "clone: narrates the resources it actually carries (#171 D6)" \
  0 "resources, read back from incus: cpu=6 mem=12GiB disk=80GiB" \
  mintbox "$SIZEDCLONE" new --name w10 --from work/authed
# The mint half of D6, which is the part the issue's false comparison hid.
SIZEDMINT="$MWORK/sized-mint.log"
check "mint: narrates them too, from the same helper (#171 D6)" \
  0 "resources, read back from incus: cpu=6 mem=12GiB disk=80GiB" \
  mintbox "$SIZEDMINT" new --name w14 --container
# One helper, one call site, after the branches rejoin — so the parity is
# structural and a third way of minting cannot ship silent about its sizing.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "mint: the narration is ONE call, after the branches rejoin (#171 D6)" 0 "" bash -c '
  fn="$(awk "/^cmd_new\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  [ "$(printf "%s\n" "$fn" | grep -c "narrate_resources ")" -eq 1 ]'
# --expanded, because the question is what the instance will RUN with: a
# profile added by hand is as real as box's own per-instance stamp, and a bare
# 'config get' would report only the override.
check "clone: reads the limits with --expanded, not just the override (#171 D6)" 0 "" \
  grep -qF 'incus config get --expanded w10 limits.cpu' "$SIZEDCLONE"
# The root size is a DEVICE key, not a config one — its absence is how the
# container case answers, so it must never be read off limits.*.
check "clone: reads the root size as a device key (#171 D6)" 0 "" \
  grep -qE '^incus config device get w10 root size *$' "$SIZEDCLONE"
unset FAKE_ROOT_SIZE
# No per-instance root override — the container answer — prints no disk figure
# rather than inventing one from the pool or from a template it never loaded.
CTCLONE="$MWORK/ct-clone.log"
check "clone: no root override → the figures it HAS, and no disk guess (#171 D6)" \
  0 "resources, read back from incus: cpu=6 mem=12GiB" \
  mintbox "$CTCLONE" new --name w11 --from work/authed
check "clone: ...and says nothing at all about a disk (#171 D6)" 1 "" \
  grep -qF 'disk=' "$CTCLONE.out"
unset FAKE_CFG
# The fully degraded read: incus answers none of the three. Silence here is
# indistinguishable from the bug this line exists to fix, so it says so and
# names the verb that has the whole config.
check "clone: an unreadable read-back says so rather than going quiet (#171 D6)" \
  0 "incus reported no resource figures" \
  mintbox "$MWORK/blind-clone.log" new --name w12 --from work/authed
check "mint: ...and the mint path degrades the same way (#171 D6)" \
  0 "incus reported no resource figures" \
  mintbox "$MWORK/blind-mint.log" new --name w15 --container

# D5 — the post-copy handle, where box does print one, carries what incus
# actually does. 'box new --help' is that place now: the D3 refusal prints no
# command at all, so the handle lives here and nowhere else.
check "new --help: says explicit resource flags work on --from (#171 D1)" 0 \
  "explicit --cpu/--memory/--disk flags" "$BOX" help new
check "new --help: ...that they ride the copy rather than resize (#171 D1)" 0 \
  "no resize, no restart" "$BOX" help new
check "new --help: ...and carries --disk's precondition (#171 D2)" 0 \
  "a root device of its own" "$BOX" help new
check "new --help: the disk handle demands a stopped box (#171 D5)" 0 \
  "STOP THE BOX" "$BOX" help new
check "new --help: ...and names the pools that defer the quota (#171 D5)" 0 \
  "'dir' or 'btrfs'" "$BOX" help new
check "new --help: ...and that no local driver shrinks a root (#171 D7)" 0 \
  "will shrink one" "$BOX" help new
# Every 'box incus' line box prints, RUN back through cmd_incus — the help's
# three handles and the narration's one. This is the assertion the issue's own
# proposal fails, and it fails the day cmd_incus's substitution changes.
HINTCFG="$MWORK/hints.cfg"; printf 'user.box 1\n' > "$HINTCFG"
HINTLOG="$MWORK/hints.log"
run_printed_hints() {  # run_printed_hints <output-file> <incus-log>
  local line
  : > "$2"
  # Capture first, THEN read (#124's class) — and it is box's own printed
  # words being word-split here, never anything a caller supplied.
  grep -oE 'box incus .*' "$1" > "$MWORK/hints.txt" || true
  while IFS= read -r line; do
    local words; read -r -a words <<<"$line"
    env FAKE_INCUS_LOG="$2" FAKE_CFG="$HINTCFG" \
        PATH="$MSHIM:$NETSHIM:$PATH" "$BOX" "${words[@]:1}" </dev/null >/dev/null 2>&1
  done < "$MWORK/hints.txt"
}
"$BOX" help new > "$MWORK/help-new.out" 2>&1
run_printed_hints "$MWORK/help-new.out" "$HINTLOG"
# Position, not presence: 'config set <inst> limits.cpu=4' is the contract, and
# 'config set limits.cpu=4 <inst>' is the bug the issue's message would have
# shipped. '<box>' is the help's own placeholder and resolves like any name.
check "new --help: the printed cpu handle RUNS, instance first (#171 D5)" 0 "" \
  grep -qE '^incus config set <box> limits\.cpu=4 *$' "$HINTLOG"
check "new --help: the memory handle lands the same way (#171 D5)" 0 "" \
  grep -qE '^incus config set <box> limits\.memory=8GiB *$' "$HINTLOG"
check "new --help: and the root device handle too (#171 D5)" 0 "" \
  grep -qE '^incus config device set <box> root size=60GiB *$' "$HINTLOG"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "new --help: ...those three and no fourth (#171 D5)" 0 "3" \
  bash -c 'grep -cE "^incus config (set|device set) " "$1"' _ "$HINTLOG"
# The narration's own handle, driven the same way.
NARRHINT="$MWORK/narr-hints.log"
export FAKE_CFG="$SIZECFG"
mintbox "$MWORK/hint-clone.log" new --name w16 --from work/authed >/dev/null 2>&1 || true
unset FAKE_CFG
run_printed_hints "$MWORK/hint-clone.log.out" "$NARRHINT"
check "clone: the narration's own handle RUNS, instance first (#171 D5)" 0 "" \
  grep -qE '^incus config set w16 limits\.cpu=<n> *$' "$NARRHINT"

# ---------------------------------------------------------------------------
# THE TWO CLONE PATHS, TOLD APART (#266)
#
# The 0.10.0 cut drill cloned a stopped, renamed box's explicit 'authed'
# snapshot twice and lost both to the agent wait, while an ordinary clone of a
# running blank box stayed green in the same run. Nothing in this suite reaches
# a KVM guest, so what is provable here is not the guest's behaviour: it is
# that the two paths ARE two paths in box's own argv, stamp and narration. That
# matters twice over — a later change cannot quietly merge them, and a failure
# record can name WHICH of the two produced the box it is describing, which is
# the thing #266's records could not do.
# ---------------------------------------------------------------------------
SNAPCLONE="$MWORK/snap-clone.log"
INSTCLONE="$MWORK/inst-clone.log"
check "clone paths: a snapshot-derived clone runs to completion (#266)" 0 "cloned" \
  mintbox "$SNAPCLONE" new --name s1 --from work/authed
check "clone paths: a running-source clone runs to completion (#266)" 0 "cloned" \
  mintbox "$INSTCLONE" new --name s2 --from work
# The copy argv is the fork itself. One ref names the snapshot; the other must
# name the bare instance, and must never reach for a snapshot nobody asked for.
check "clone paths: the snapshot path copies <instance>/<snapshot> (#266)" \
  0 "incus copy work/authed s1" copyline "$SNAPCLONE"
check "clone paths: the instance path copies the bare instance (#266)" \
  0 "incus copy work s2" copyline "$INSTCLONE"
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone paths: ...and names no snapshot the caller never gave it (#266)" 1 "" \
  bash -c 'grep -m1 "^incus copy " "$1" | grep -q "work/"' _ "$INSTCLONE"
# The stamp is the fork made durable, and it is what agent_forensics reads back
# off a failed clone: origin.from carries a '/' for a snapshot source and none
# for an instance one, so a bundle can name the shape without asking anything.
check "clone paths: the snapshot path stamps the snapshot it used (#266)" 0 "" \
  restamp_has "$SNAPCLONE" 'user\.box\.origin\.from=work/authed'
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone paths: the instance path stamps the instance, with no '/' (#266)" 0 "" \
  bash -c 'grep "^incus copy " "$1" | grep -qE "user\.box\.origin\.from=work([[:space:]]|$)"' _ "$INSTCLONE"
# Both paths reach the same 'incus start' and the same wait — the boundary the
# drill lost both clones at. If one path ever stops passing through it, the
# forensics this issue bought stop covering half the surface they were built for.
# shellcheck disable=SC2016  # $1 expands in the child shell, by design
check "clone paths: both reach the start that precedes the agent wait (#266)" 0 "" \
  bash -c 'grep -q "^incus start s1 " "$1" && grep -q "^incus start s2 " "$2"' _ "$SNAPCLONE" "$INSTCLONE"
# The narration is the fork an operator actually reads, and the shim answers
# 'snapshot list' with what incus really hands back in each case: copying an
# INSTANCE carries the source's snapshots, copying a SNAPSHOT carries none.
# Both are honest, they are different, and each path has to say its own (#104).
export FAKE_SNAPS='pristine,2026-08-30 11:02 UTC,NO,NO
'
check "clone paths: a running-source clone inherits the snapshots, and says so (#266)" \
  0 "it inherited the source's snapshots, 'pristine' among them" \
  mintbox "$INSTCLONE" new --name s2 --from work
check "clone paths: ...and says to clone one, not to restore it here (#311)" 0 "box new --name <new> --from s2/pristine" \
  mintbox "$INSTCLONE" new --name s2 --from work
export FAKE_SNAPS=''
check "clone paths: a snapshot-derived clone has none, and says THAT instead (#266)" \
  0 "no 'pristine' mark here" \
  mintbox "$SNAPCLONE" new --name s1 --from work/authed
unset FAKE_SNAPS

# ---------------------------------------------------------------------------
# THE FORENSIC BUNDLE (#266)
#
# Driven, not asserted on the source. The whole defect was a failure that
# printed something true-looking and useless — "(last non-blank lines: none)"
# for two clones whose consoles nobody could prove were ever read — so the only
# proof that matters is the text box actually emits. wait_agent's ten minutes
# cannot be driven, but the function that writes the record can: lifted out of
# bin/box the way the line-order checks lift cmd_import, and run against a stub
# incus that answers exactly as the drill's host did.
# ---------------------------------------------------------------------------
FSHIM="$(mktemp -d)"
cat > "$FSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the forensics drive. Knobs, all optional:
#   FAKE_CONSOLE_RC   the status 'console --show-log' exits with (default 0)
#   FAKE_CONSOLE      what it writes to stdout — default empty, which is the
#                     drill's own observation and the case under test
#   FAKE_CONSOLE_ERR  what it writes to stderr, i.e. incus's own refusal
#   FAKE_INSTLOG      what 'info --show-log' returns (the host side)
#   FAKE_CONFIG       what 'config show --expanded' returns
#   FAKE_CONFIG_ERR   what it writes to stderr, with FAKE_CONFIG_RC its status
case "$*" in
  console\ *--show-log*)
    printf '%s' "${FAKE_CONSOLE-}"
    printf '%s' "${FAKE_CONSOLE_ERR-}" >&2
    exit "${FAKE_CONSOLE_RC:-0}" ;;
  info\ *--show-log*) printf '%s' "${FAKE_INSTLOG-}" ;;
  config\ show\ *)
    printf '%s' "${FAKE_CONFIG-}"
    printf '%s' "${FAKE_CONFIG_ERR-}" >&2
    exit "${FAKE_CONFIG_RC:-0}" ;;
  info\ *)            printf 'Name: %s\nStatus: STOPPED\n' "${2-}" ;;
  # qemu's own logs (#307), as the API serves them: by project, per file.
  "project get-current") echo "${FAKE_PROJECT:-default}" ;;
  "query /1.0/instances/"*"/logs/qemu.log?project=${FAKE_PROJECT:-default}")
    printf '%s' "${FAKE_QEMULOG-}" ;;
  query\ *) echo "Error: not found" >&2; exit 1 ;;
esac
exit 0
SHIM
chmod +x "$FSHIM/incus"
# The real function, evaluated out of the real file — so a rewrite of either
# helper is driven here rather than described. 'set -euo pipefail' is bin/box's
# own header and is load-bearing to one of the cases below: the empty-console
# tail used to end the run inside the diagnostic, and a drive under laxer
# options could not have caught it.
#
# The bundle's root is TMPDIR, so the drive gets its own and the tests can hand
# the function a root it cannot use. Nothing here knows the bundle's NAME: it is
# mktemp-fresh per attempt (#266 round 1), so every assertion about its contents
# goes through bundle_of, which reads the path back out of box's own report —
# exactly as drill's finding does.
FTMP="$(mktemp -d)"
forensics() {   # forensics <instance> [bundle-root] — agent_forensics, out of bin/box
  # shellcheck disable=SC2016  # $1/$2 expand in the child shell, by design
  env PATH="$FSHIM:$PATH" TMPDIR="${2-$FTMP}" bash -c '
    set -euo pipefail
    at_remote=""
    die() { echo "box: $*" >&2; exit 1; }
    eval "$(awk "/^bounded\(\) \{/,/^\}/" "$1")"
    eval "$(awk "/^strip_ansi\(\) \{/,/^\}/" "$1")"
    eval "$(awk "/^forensic_line\(\) \{/,/^\}/" "$1")"
    eval "$(awk "/^client_project\(\) \{/,/^\}/" "$1")"
    eval "$(awk "/^keep_qemu_logs\(\) \{/,/^\}/" "$1"; awk "/^in_url\(\) \{/,/^\}/" "${1%/bin/box}/host/disk.sh")"
    eval "$(awk "/^agent_forensics\(\) \{/,/^\}/" "$1")"
    agent_forensics "$2" "the finding this bundle was opened for." ${STILL:-}
  ' _ "$BOX" "$1" 2>&1
}
bundle_of() {   # bundle_of <instance> — drive it, and echo the bundle it reports
  forensics "$1" | sed -n 's/^box: forensics kept in \([^ ]*\) .*/\1/p' | tail -1
}
check "forensics: the bundle outlives the box, and says so (#266)" 0 \
  "they stay when the box is gone:" forensics f307
F1=f266empty F2=f266read F3=f266guest
# THE DEFECT ITSELF. An empty console must not silence the report of the empty
# console: before #266 the 'grep -v | tail | sed' exited 1 on a blank file,
# pipefail made that the pipeline's status, and set -e ended the run there —
# after the "(last non-blank lines:)" header and before every conclusion box
# had to offer. The exit status is the assertion.
export FAKE_CONSOLE='' FAKE_CONSOLE_RC=0 FAKE_CONSOLE_ERR='' FAKE_INSTLOG='' FAKE_CONFIG=''
check "forensics: an empty console does not kill the run reporting it (#266)" \
  0 "the finding this bundle was opened for." forensics "$F1"
check "forensics: ...and it reaches the state file, which is what is left (#266)" \
  0 "state.txt is what is left" forensics "$F1"
# WHICH empty it is — the distinction the drill's two records could not draw.
# Half one: incus refused, so the blank file is box's failure to look.
export FAKE_CONSOLE_RC=1 FAKE_CONSOLE_ERR='Error: Instance is not running'
check "forensics: a console that could not be READ says so (#266)" \
  0 "THE CONSOLE COULD NOT BE READ" forensics "$F2"
check "forensics: ...quoting incus's own refusal rather than a blank tail (#266)" \
  0 "Instance is not running" forensics "$F2"
# And when it fails SILENTLY — 'timeout' killing it leaves status 124 and no
# stderr at all — the report still runs to its end. This is the exact shape
# that used to die inside the diagnostic: a tail over a file with no lines in
# it, exiting 1 under pipefail with set -e watching. Drop the guard on that
# tail and this pair reds while every other case here stays green.
export FAKE_CONSOLE_RC=124 FAKE_CONSOLE_ERR=''
check "forensics: a console capture that fails SILENTLY still reports (#266)" \
  0 "exited 124" forensics "$F2"
check "forensics: ...reaching its conclusion rather than dying in the tail (#266)" \
  0 "state.txt is what is left" forensics "$F2"
# Half two: incus answered, and the answer was nothing. A different finding,
# with a different next step, and it must never be worded like the first.
export FAKE_CONSOLE_RC=0 FAKE_CONSOLE_ERR='' \
  FAKE_INSTLOG='Error: Failed to start device "vsock": address already in use'
check "forensics: a guest that wrote nothing is a finding of its own (#266)" \
  0 "THE GUEST WROTE NOTHING" forensics "$F3"
check "forensics: ...and the host-side log is where it sends the reader (#266)" \
  0 'Failed to start device "vsock"' forensics "$F3"
forensics_says() { forensics "$1" | grep -qF -e "$2"; }
check "forensics: ...never calling incus's silence a read failure (#266)" 1 "" \
  forensics_says "$F3" "COULD NOT BE READ"
# The bundle is FILES, because the caller tears the box down: a tail on a
# terminal nobody kept is how #266 came to be reconstructed from four lines.
bundle_has() { local d; d="$(bundle_of "$1")"; [ -n "$d" ] && [ -s "$d/$2" ]; }
check "forensics: the host-side log is kept on disk (#266)" 0 "" bundle_has "$F3" instance.log
export FAKE_CONFIG='config:
  user.box.origin.from: work/authed
'
check "forensics: the expanded config is kept — volatile keys and all (#266)" 0 "" \
  bundle_has "$F3" config.yaml
check "forensics: 'incus info' is kept beside it (#266)" 0 "" bundle_has "$F3" state.txt
env_forensics() { STILL="$1" forensics "$2"; }
stopped_hint() { forensics "$1" | grep wait-ready; }
export FAKE_CONSOLE=$'Loading Linux 6.12 ...\nLoading initial ramdisk ...\n\n'
check "forensics: a guest that may still be booting is not called hung (#266)" 0 "box:   box wait-ready " env_forensics running "$F3"
check "forensics: ...and nobody is sent to use a box that box had not finished (#266)" 0 "remove it, and make it again" env_forensics running "$F3"
check "forensics: ...but one that stopped is not said to be booting (#266)" 1 "" stopped_hint "$F3"
export FAKE_CONSOLE=$'Loading initial ramdisk ...\nKernel panic\n'
check "forensics: ...but one that said more is not called booting (#266)" 1 "" forensics_says "$F3" "wait-ready"
export FAKE_CONFIG=''
# The console still gets read and still gets triaged — the pre-existing image
# diagnoses ride the same bundle rather than being replaced by it. And nothing
# raw ever reaches a terminal: the escapes are stripped on the way to the file.
export FAKE_CONSOLE=$'\x1b[1m\x1b[37mLoading\x1b[0m\nFailed to decompress kernel\n'
check "forensics: a console that DID answer is tailed (#266)" \
  0 "console, last non-blank lines" forensics "$F2"
check "forensics: ...and the image triage still fires off it (#266)" \
  0 "THE KERNEL WOULD NOT DECOMPRESS" forensics "$F2"
# Byte-counted rather than pattern-matched: 'grep -P' is a GNU extension and
# this suite's header promises it runs anywhere. The file is clean exactly when
# stripping it to printable ASCII, tab and newline removes nothing.
console_is_clean() {
  local d f; d="$(bundle_of "$1")" || return 1
  [ -n "$d" ] || return 1
  f="$d/console.log"
  [ "$(wc -c <"$f")" -eq "$(LC_ALL=C tr -cd '\11\12\40-\176' <"$f" | wc -c)" ]
}
check "forensics: the kept console carries no escape bytes at all (#266)" 0 "" \
  console_is_clean "$F2"
# ---------------------------------------------------------------------------
# The bundle's OWNERSHIP (#266 round 1): two tenants of the restricted tier may
# each hold a box called 'work', and they share one sticky /var/tmp.
# ---------------------------------------------------------------------------
export FAKE_CONSOLE='' FAKE_CONSOLE_RC=0 FAKE_CONSOLE_ERR='' FAKE_INSTLOG='' FAKE_CONFIG=''
# Fresh per attempt, and never at a name anyone could have prepared. Two drives
# of the same box must not land in one directory: a bundle shared between
# attempts is how an EARLIER failure's evidence gets read as this one's.
bundle_is_fresh() {
  local a b; a="$(bundle_of "$1")"; b="$(bundle_of "$1")"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" != "$b" ]
}
check "forensics: every attempt gets its own bundle, at no guessable name (#266)" \
  0 "" bundle_is_fresh "$F1"
# A reboot empties /tmp, so the default is /var/tmp (#329).
default_bundle() {
  local d; d="$(forensics "$1" '' | sed -n 's/^box: forensics kept in \([^ ]*\) .*/\1/p' | tail -1)"
  # shellcheck disable=SC2012  # as below
  [[ "$d" == /var/tmp/box-forensics-"$1".?????? ]] && [ "$(ls -ld "$d" | cut -c1-10)" = "drwx------" ] && rm -r "$d"
}
check "forensics: kept in /var/tmp, private, where a reboot leaves them (#329)" 0 "" default_bundle "$F1"
# PRIVATE TO ITS OWNER. The expanded config carries the tenant's
# rendered cloud-init.user-data; under the ordinary umask 0002 a plain directory
# is 0775, readable across exactly the boundary the restricted tier
# exists to enforce. Read with ls -ld, not stat: 'stat -c' is a GNU flag and
# this suite's header promises it runs anywhere.
bundle_is_private() {   # under the umask that measured 0775/0664 on the old one
  ( umask 0002
    local d; d="$(bundle_of "$1")" || return 1
    # shellcheck disable=SC2012  # 'stat -c' is a GNU flag; the mode column of
    # 'ls -ld' is the portable read, and the path is a mktemp name, not a glob.
    [ -n "$d" ] && [ "$(ls -ld "$d" | cut -c1-10)" = "drwx------" ] )
}
check "forensics: the bundle is readable by its owner and nobody else (#266)" \
  0 "" bundle_is_private "$F1"
# NEVER FATAL, on the one path that used to be. With the bundle unreachable the
# old code's fallback ': >$clog' could not open it either, and set -e ended the
# run inside the diagnostic — the same four-line record #266 opened on, from a
# different cause. The exit status is the assertion; a file where the root
# should be fails identically for root and non-root, so the case is the same
# case on every runner.
: > "$FTMP/not-a-dir"
check "forensics: an unusable bundle root does not kill the run (#266)" \
  0 "NO FORENSICS COULD BE KEPT" forensics "$F1" "$FTMP/not-a-dir"
check "forensics: ...and it sends the reader to the live guest instead (#266)" \
  0 "incus console $F1 --show-log" forensics "$F1" "$FTMP/not-a-dir"
forensics_says_in() { forensics "$1" "$2" | grep -qF -e "$3"; }
check "forensics: ...and claims no bundle it could not write (#266)" 1 "" \
  forensics_says_in "$F1" "$FTMP/not-a-dir" "forensics kept in"
# CLAIM ONLY WHAT WAS CAPTURED. A line naming a file that holds nothing is the
# same false record as the bundle that reported four captures into a directory
# it could not write. An empty capture is reported as empty, with the reason
# where there is one.
check "forensics: a capture that produced nothing is reported as missing (#266)" \
  0 "not captured — 'incus info --show-log'" forensics "$F1"
export FAKE_CONFIG_RC=1 FAKE_CONFIG_ERR='Error: Instance not found'
check "forensics: ...and a capture that FAILED is reported with its reason (#266)" \
  0 "not captured — the expanded config, volatile keys and all: Error: Instance not found" \
  forensics "$F1"
unset FAKE_CONFIG_RC FAKE_CONFIG_ERR
export FAKE_INSTLOG='qemu: the host side said this'
check "forensics: ...while a capture that succeeded is named by its path (#266)" \
  0 "instance.log   'incus info --show-log'" forensics "$F1"
# qemu's own log (#307): kept as a file, in a tenant's project too, and a log
# that is not there is neither kept nor named.
export FAKE_QEMULOG='qemu-system-x86_64: terminating on signal 15' FAKE_PROJECT=user-1000
check "forensics: qemu.log is kept, asked for in the caller's own project (#307)" 0 "" \
  bundle_has "$F1" qemu.log
check "forensics: ...and named in the report (#307)" 0 "/qemu.log   qemu's own" forensics "$F1"
check "forensics: ...while a log Incus does not have is not claimed (#307)" 1 "" \
  forensics_says "$F1" "qemu.early.log"
unset FAKE_QEMULOG FAKE_PROJECT
in_project() { INCUS_PROJECT=lab-2 FAKE_PROJECT=lab-2 forensics f307p; }
sed -i 's/"project get-current") echo .*/"project get-current") echo default ;;/' "$FSHIM/incus"
FAKE_QEMULOG='signal 15' in_project >"$FTMP/p.out"
check "forensics: qemu's logs are asked for in INCUS_PROJECT, which get-current ignores (#307)" 0 "signal 15" \
  cat "$(sed -n 's/^box: forensics kept in \([^ ]*\) .*/\1/p' "$FTMP/p.out" | tail -1)/qemu.log"
unset FAKE_CONSOLE FAKE_CONSOLE_RC FAKE_CONSOLE_ERR FAKE_INSTLOG FAKE_CONFIG
rm -rf "$FTMP" "$FSHIM"
# Both exits from the wait produce a bundle, and the early one exists at all.
# Line-order and call-site assertions, fail-closed: the timeout path is five
# minutes of sleeps and cannot be driven, so its wiring is pinned on the source.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "wait_agent: every way out leaves a bundle (#266)" 0 "3" bash -c '
  awk "/^wait_agent\(\) \{/,/^\}/" "'"$ROOT"'/bin/box" | grep -c "agent_forensics "'
# Fails OPEN, and that is the load-bearing half: this check can cut a wait
# short, so a daemon that hiccups for one poll must never end a boot that was
# going to succeed. Only a state incus actually named ends it.
# shellcheck disable=SC2016  # the $-strings are literals inside bash -c
check "start_again: an unreadable state is not a stopped instance (#266)" 0 "" bash -c '
  fn="$(awk "/^instance_is_running\(\) \{/,/^\}/" "'"$ROOT"'/bin/box")"
  printf "%s\n" "$fn" | grep -qE "^ +STOPPED\) return 1" &&
  printf "%s\n" "$fn" | grep -qE "\*\)\s+return 0"'
# ---------------------------------------------------------------------------
# A clone's identity at its first boot (#311), driven against a stub that keeps
# the metadata, renders the templates on 'start' as Incus does for a copy, and
# runs the guest half in a scratch root. FAKE_NO_REBOOT leaves the mark in
# place: a guest that did not boot again since.
# ---------------------------------------------------------------------------
IDIR="$(mktemp -d)"
cat > "$IDIR/incus" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ISTATE/log"
case "$*" in
  "config metadata show c") [ -z "${FAKE_NO_META:-}" ] || exit 1; cat "$ISTATE/meta" ;;
  "config metadata edit c") cat > "$ISTATE/meta" ;;
  "config template create c "*) cat > "$ISTATE/tpl" ;;
  "exec c -- sh -c "*) shift 5
    script="${1//\/etc\//$ISTATE/etc/}"; script="${script//\/var\//$ISTATE/var/}"
    exec sh -c "$script" _ "$3" "$ISTATE$4" ;;
esac
SHIM
chmod +x "$IDIR/incus"
IDMETA='architecture: x86_64
creation_date: 1
expiry_date: 0
properties:
  os: Debian
templates:
  /etc/hostname:
    when:
    - create
    - copy
    create_only: false
    template: hostname.tpl
    properties: {}'
identity() {   # identity <metadata> <guest: takes|keeps|unbooted> [VAR=val ...]
  local meta="$1" guest="$2"; shift 2
  mkdir -p "$IDIR/etc" "$IDIR/run"; rm -f "$IDIR/run/"* "$IDIR/tpl"; : > "$IDIR/log"
  printf '%s\n' "$meta" > "$IDIR/meta"; echo 0123456789abcdef0123456789abcdef > "$IDIR/etc/machine-id"
  # shellcheck disable=SC2016  # expands in the child shell, by design
  env PATH="$IDIR:$PATH" ISTATE="$IDIR" GUEST="$guest" "$@" bash -c '
    set -euo pipefail
    eval "$(grep -E "^(IDENTITY_TPL|IDENTITY_MARK|new_machine_id)=" "$1")"
    for f in bounded box_id template_identity identity_took; do
      eval "$(awk "/^$f\(\) \{/,/^\}/" "$1")"
    done
    template_identity c || true
    if [ "$GUEST" != keeps ] && [ -e "$ISTATE/tpl" ]; then cp "$ISTATE/tpl" "$ISTATE/etc/machine-id"; fi
    if [ "$GUEST" = unbooted ]; then : > "$ISTATE$IDENTITY_MARK"; fi
    if identity_took c; then echo TOOK; else echo RESET; fi' _ "$BOX" 2>&1
}
check "clone identity: a guest that booted with the new machine-id needs no restart (#311)" 0 "TOOK" \
  identity "$IDMETA" takes
check "clone identity: ...the id is 32 hex digits (#311)" 0 "" grep -qE '^[0-9a-f]{32}$' "$IDIR/tpl"
check "clone identity: ...applied on a copy, to /etc/machine-id (#311)" 0 "    - copy" \
  grep -A2 '^  /etc/machine-id:$' "$IDIR/meta"
check "clone identity: ...with the image's own templates kept (#311)" 0 "template: hostname.tpl" cat "$IDIR/meta"
# shellcheck disable=SC2016  # expands in the child shell
check "clone identity: ...the template is there before the metadata names it (#311)" 0 "" \
  awk '/template create/ { t = NR } /metadata edit/ { m = NR } END { exit !(t && m && t < m) }' "$IDIR/log"
check "clone identity: a guest still on its source's id is reset the long way (#311)" 0 "RESET" \
  identity "$IDMETA" keeps
check "clone identity: ...so is one that did not boot since the id was written (#311)" 0 "RESET" \
  identity "$IDMETA" unbooted
check "clone identity: ...and one whose metadata cannot be read (#311)" 0 "RESET" \
  identity "$IDMETA" takes FAKE_NO_META=1
check "clone identity: metadata with no templates gets the entry (#311)" 0 "TOOK" \
  identity $'architecture: x86_64\ntemplates: {}' takes
check "clone identity: metadata of another shape is left alone (#311)" 0 "RESET" \
  identity $'architecture: x86_64' takes
check "clone identity: ...no edit was made (#311)" 1 "" grep -q 'metadata edit' "$IDIR/log"
again() {   # a clone of a clone: the metadata already carries both entries
  identity "$IDMETA" takes >/dev/null; local m; m="$(cat "$IDIR/meta")"
  identity "$m" takes; grep -cE '^  (/etc/machine-id|/run/box-identity-not-booted|/etc/hostname):$' "$IDIR/meta"
}
check "clone identity: a clone of a clone has each entry once (#311)" 0 $'TOOK\n3' again
rm -rf "$IDIR"
# shellcheck disable=SC2016  # the $-strings are literals in bin/box
check "clone identity: the reset restarts outright, after a sync (#311)" 0 "" bash -c '
  fn="$(awk "/^reset_identity\(\) \{/,/^\}/" "$1")"
  grep -A2 -- "bounded 60 incus exec .* -- sync" <<<"$fn" | grep -qF "incus restart -f" && ! grep -q "restart --timeout" <<<"$fn"' _ "$BOX"
# ---------------------------------------------------------------------------
# One STOPPED is not the end (#307), driven: the real wait_agent against a stub
# whose state is a script, and whose stream tells of it all the time. Each 'list' takes the next word of FAKE_STATES (the
# last one repeats), 'start' switches to FAKE_AFTER_START, and the agent answers
# once the state read last is RUNNING, at the FAKE_ANSWERS'th try since the start. The 30
# seconds of STOPPED are two here.
# ---------------------------------------------------------------------------
WDIR="$(mktemp -d)"
cat > "$WDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
printf '%s\n' "$*" >> "$WSTATE/log"
case "$1" in
  list) [[ "$*" == "list ${FAKE_FILTER:-^work\$} --"* ]] || exit 0   # another name, or a remote nobody has
        if [ -n "${FAKE_LIST_HANGS:-}" ]; then /bin/sleep 6; echo "sat out" >> "$WSTATE/log"; exit 1; fi
        read -r now rest < "$WSTATE/states" || now=""
        [ -z "$rest" ] || echo "$rest" > "$WSTATE/states"
        echo "$now" > "$WSTATE/now"; echo "$now,1,$(cat "$WSTATE/id")" ;;
  --debug) echo "Connected to the websocket"
        while /bin/sleep 0.1; do echo '"action":"instance-agent-started","source":"/1.0/instances/work"'; done ;;
  config) [ "$(grep -c '^config ' "$WSTATE/log")" -gt "${FAKE_ID_BLINKS:-0}" ] || exit 1
          cat "$WSTATE/id" ;;
  start) [ -z "${FAKE_START_FAILS:-}" ] || { echo "Error: no" >&2; exit 1; }
         echo "${FAKE_AFTER_START:-RUNNING}" > "$WSTATE/states"; echo 0 > "$WSTATE/execs" ;;
  file) n=$(( $(cat "$WSTATE/execs") + 1 )); echo "$n" > "$WSTATE/execs"
        if [ "$n" -le "${FAKE_HANGS:-0}" ]; then /bin/sleep 6 2>/dev/null; echo "sat out" >> "$WSTATE/log"; exit 1; fi
        [ -n "${FAKE_ANSWERS:-}" ] && [ "$n" -ge "$FAKE_ANSWERS" ] && [ "$(cat "$WSTATE/now")" = RUNNING ] ;;
esac
SHIM
chmod +x "$WDIR/incus"
waits() {   # waits "<states>" [VAR=val ...] — wait_agent, out of bin/box
  local st="$1"; shift
  mkdir -p "$WDIR/s"; : > "$WDIR/s/log"; echo "${THERE-b-1}" > "$WDIR/s/id"; echo "$st" > "$WDIR/s/states"; echo NONE > "$WDIR/s/now"; echo 0 > "$WDIR/s/execs"
  # shellcheck disable=SC2016  # expands in the child shell, by design
  env PATH="$WDIR:$PATH" WSTATE="$WDIR/s" "$@" bash -c '
    set -euo pipefail
    die() { echo "box: $*" >&2; exit 1; }
    agent_forensics() { echo "FORENSICS: $2${3:+ [$3]}" >&2; echo FORENSICS >> "$WSTATE/log"; }
    events="" started_again=0 made_id=b-1 remote="${REMOTE:-}" at_remote="${REMOTE:+ --remote ${REMOTE%:}}"
    for f in still_ours in_error exact_list exact_state bounded instance_is_running start_again wait_agent last_line_of_list guest_answers events_open events_close next_event await_box; do
      eval "$(awk "/^$f\(\) \{/,/^\}/" "$1" | sed "s/bounded 15 /bounded 1 /; s/left < 15 ? left : 15/1/; s/rest=\$((30 - /rest=\$((2 - /; s/\"\$n\" 600/\"\$n\" ${FAKE_MINUTES:-600}/")"
    done
    wait_agent "${NAME:-work}"
    echo ANSWERED' _ "$BOX" 2>&1
}
starts_made() { grep -c '^start ' "$WDIR/s/log"; }
check "wait_agent: a box that reads STOPPED once and then runs is waited for (#307)" 0 "ANSWERED" \
  waits "STOPPED RUNNING" FAKE_ANSWERS=1
check "wait_agent: ...with no extra start and no forensics (#307)" 1 "" \
  grep -qE '^start |FORENSICS' "$WDIR/s/log"
check "wait_agent: one that reads STOPPED for most of 30 seconds is too (#307)" 0 "ANSWERED" \
  waits "$(printf 'STOPPED %.0s' {1..5})RUNNING" FAKE_ANSWERS=1
check "wait_agent: ...with no extra start (#307)" 1 "0" starts_made
check "wait_agent: the extra start gets ten minutes of its own (#307)" 0 "ANSWERED" waits "STOPPED" FAKE_ANSWERS=20
check "wait_agent: a call that hangs is ended, and the next one answers (#307)" 0 "ANSWERED" \
  waits "RUNNING" FAKE_HANGS=1 FAKE_ANSWERS=2
check "wait_agent: ...not sat out (#307)" 1 "" grep -q "sat out" "$WDIR/s/log"
check "wait_agent: a list that hangs is ended too, and is no verdict (#307)" 1 "did not answer within 10 minutes (Incus did not answer: box: 'incus list' was ended" \
  waits "RUNNING" FAKE_LIST_HANGS=1 FAKE_MINUTES=3
check "wait_agent: ...not sat out (#307)" 1 "" grep -q "sat out" "$WDIR/s/log"
check "wait_agent: calls that all hang end with the ten minutes, here 3 seconds (#307)" 1 "did not answer within 10 minutes" \
  waits "RUNNING" FAKE_HANGS=6 FAKE_MINUTES=3
check "wait_agent: ...not after 300 of them (#307)" 0 "" awk '/^file / { n++ } END { exit !(n >= 2 && n <= 5) }' "$WDIR/s/log"
check "wait_agent: a box on a remote is looked up on that remote (#307)" 0 "ANSWERED" \
  waits "STOPPED" FAKE_ANSWERS=1 NAME=lab:work FAKE_FILTER='lab: ^work$'
check "wait_agent: a box that stays STOPPED is started once more, and answers (#307)" 0 "ANSWERED" \
  waits "STOPPED" FAKE_ANSWERS=1
check "wait_agent: ...once (#307)" 0 "1" starts_made
# shellcheck disable=SC2016  # awk's fields
check "wait_agent: ...with the evidence taken before that start (#307)" 0 "" \
  awk '/FORENSICS/ && !f { f = NR } /^start / && !s { s = NR } END { exit !(f && s && f < s) }' "$WDIR/s/log"
check "wait_agent: one that stops again fails in the words it always had (#307)" 1 \
  "work stopped while box waited for its agent" waits "STOPPED" FAKE_AFTER_START=STOPPED
check "wait_agent: ...the last line too (#307)" 1 "box: instance not running" \
  waits "STOPPED" FAKE_AFTER_START=STOPPED
check "wait_agent: ...after ONE extra start, never a second (#307)" 0 "1" starts_made
check "wait_agent: an extra start that Incus refuses fails the same way (#307)" 1 \
  "stopped while box waited for its agent" waits "STOPPED" FAKE_START_FAILS=1
check "wait_agent: a box in ERROR is paused, not stopped (#339)" 1 "box: Incus has work in state ERROR" waits "ERROR"
check "wait_agent: ...so it gets no start (#339)" 1 "0" starts_made
# Another program removed the box meanwhile and made one of the same name.
taken() { THERE="$1" waits "STOPPED" FAKE_ANSWERS=1; }
check "wait_agent: somebody else's box of that name is not started" 1 "It was left alone. Look at it: box info work" taken b-2
check "wait_agent: ...no start at all" 1 "0" starts_made
check "wait_agent: nor when Incus names no id" 1 "It was left alone" taken ""
check "wait_agent: ...no start at all" 1 "0" starts_made
blink_start() { waits "STOPPED" FAKE_ANSWERS=1 FAKE_ID_BLINKS=1; }
check "wait_agent: nothing is started when Incus does not say the id" 1 "It was left alone" blink_start
taken_up() { THERE=b-2 waits "RUNNING" FAKE_ANSWERS=1 REMOTE=lab: NAME=lab:work FAKE_FILTER='lab: ^work$'; }
check "wait_agent: one that runs is not handed over" 1 "box info work --remote lab" taken_up
rm -rf "$WDIR"
# Only a box this run made may get that start: every caller sits in new, import
# or reset_identity, and start_again has the one caller.
# shellcheck disable=SC2016  # awk's fields
check "wait_agent: its callers are the ones that made the box (#307)" 0 \
  "cmd_import cmd_new reset_identity" bash -c '
  awk "/^[a-z_]+\(\) \{/ { f = \$1; sub(/\(\)/, \"\", f) } /^ +wait_agent \"/ && f != \"wait_agent\" { print f }" \
    "'"$ROOT"'/bin/box" | sort -u | paste -sd" " -'
# The drill's half of the same rule (#266). A bundle in /tmp that no finding
# names is evidence only for whoever is still sitting at that terminal, and the
# finding is what the emitted drills/<version>.md keeps — so the path rides the
# finding. Driven out of drill.sh, not asserted on it.
#
# And it reads the path out of THIS mint's log rather than testing a fixed name
# (#266 round 1): a name-existence test hands a leftover bundle to whichever
# failure comes next, including one that died before box ever wrote forensics.
drill_evidence() {   # drill_evidence <log-body> — mint_evidence, out of drill.sh
  # shellcheck disable=SC2016  # $1..$3 expand in the child shell, by design
  bash -c '
    set -u
    eval "$(awk "/^mint_evidence\(\) \{/,/^\}/" "$1")"
    printf "log-line-one\n%s\nlog-line-two\n" "$2" > "$3/mint-evidence.log"
    mint_evidence "$3/mint-evidence.log"
  ' _ "$ROOT/drill/drill.sh" "$1" "$MWORK"
}
drill_evidence_says() { drill_evidence "$1" | grep -qF -e "$2"; }
DBUNDLE="$MWORK/box-forensics-d266.aBcDeF"
check "drill: a failed-clone finding still tails the log it always did (#266)" \
  0 "log-line-two" drill_evidence ""
check "drill: ...and invents no bundle when the mint left none (#266)" 1 "" \
  drill_evidence_says "" "forensics kept:"
mkdir -p "$DBUNDLE"
check "drill: ...but NAMES the bundle in the finding when there is one (#266)" \
  0 "forensics kept: $DBUNDLE" \
  drill_evidence "box: forensics kept in $DBUNDLE — they stay when the box is gone:"
# And a path that has since been cleaned away is not offered either: the log
# said it, the disk disagrees, and the disk wins.
check "drill: a bundle named by the log but gone from disk is not offered (#266)" 1 "" \
  drill_evidence_says \
  "box: forensics kept in $MWORK/box-forensics-d266.deleted — they stay when the box is gone:" \
  "forensics kept:"
rm -rf "$DBUNDLE"
# Both clone findings carry it. The sibling peer clone failed the same way in
# the same run, and a record naming one bundle and not the other is half a
# record — which is the shape of #266's own evidence.
# shellcheck disable=SC2016  # the $-string is a literal inside bash -c
check "drill: BOTH clone findings carry the evidence line (#266)" 0 "2" bash -c '
  grep -c "mint_evidence /tmp/mint-" "'"$ROOT"'/drill/drill.sh"'

# --- the read half: 'box info' surfaces it ---------------------------------
# A stamp nothing can read is not done. cmd_info printed NAME/STATE/TYPE/IPV4
# and surfaced none of the keys that already existed.
STAMPED="$MWORK/stamped.cfg"
cat > "$STAMPED" <<'CFG'
user.box 1
user.box.schema 1
user.box.created 2026-07-19T14:22:07Z
user.box.version 0.8.0
user.box.image images:debian/13/cloud
user.box.image.fingerprint 8a2f1c9d4e5b6a7c8d9e
user.box.mode vm
user.box.mode.asked auto
user.box.origin mint
CFG
infobox() {  # infobox <cfg-file> — 'box info work' against a canned config
  env FAKE_INCUS_LOG=/dev/null FAKE_CFG="$1" FAKE_ROW='work,RUNNING,VIRTUAL-MACHINE,0' \
    PATH="$MSHIM:$PATH" "$BOX" info work </dev/null 2>&1
}
# A tool's instance, tagged by its profile and never stamped (#284): it
# resolves as a box, and info says where it came from instead of calling it old.
PROFILE_ONLY="$(mktemp)"; : >"$PROFILE_ONLY"
PROFILE_TAG="$(mktemp)"; echo "user.box 1" >"$PROFILE_TAG"
# shellcheck disable=SC2016  # the $-strings expand in the child shell, by design
check "info: an instance tagged only by profile resolves as a box (#284)" \
  0 "minted outside box new" env FAKE_CFG_EXPANDED="$PROFILE_TAG" bash -c 'infobox_x() { env FAKE_INCUS_LOG=/dev/null FAKE_CFG="$1" FAKE_ROW="work,RUNNING,VIRTUAL-MACHINE,0" PATH="'"$MSHIM"':$PATH" "'"$BOX"'" info work </dev/null 2>&1; }; infobox_x "'"$PROFILE_ONLY"'"'
check "info: an instance with no user.box on either level is not a box (#284)" \
  1 "no such box: work" infobox "$PROFILE_ONLY"
rm -f "$PROFILE_ONLY" "$PROFILE_TAG"
check "info: surfaces the mint time and the box that minted it (#103)" \
  0 "MINTED     2026-07-19T14:22:07Z by box 0.8.0" infobox "$STAMPED"
check "info: surfaces the image alias AND what it resolved to (#103)" \
  0 "IMAGE      images:debian/13/cloud @ 8a2f1c9d4e5b" infobox "$STAMPED"
check "info: surfaces the origin (#103)" 0 "ORIGIN     mint" infobox "$STAMPED"

# The identity reads back in the HEADER, not in the provenance block (#181).
# The block below answers how this box came to BE; the id answers which box it
# IS — the fact the NAME line only appears to carry, since a rename moves the
# name and leaves the id exactly where it was.
IDCFG="$MWORK/identified.cfg"
{ cat "$STAMPED"; echo 'user.box.id 3f2504e0-4f89-41d3-9a0c-0305e82c3301'; } > "$IDCFG"
check "info: surfaces the id (#181)" \
  0 "ID         3f2504e0-4f89-41d3-9a0c-0305e82c3301" infobox "$IDCFG"
# Adjacency is the point: NAME and ID are one statement of identity, and an id
# printed below the mint block would read as one more provenance field.
id_follows_name() {
  local out; out="$(infobox "$1")"
  [ "$(printf '%s\n' "$out" | grep -cE '^(NAME|ID)')" -eq 2 ] &&
  [ "$(printf '%s\n' "$out" | grep -nE '^ID' | head -1 | cut -d: -f1)" -eq 2 ]
}
check "info: ...directly under NAME, which is the alias it outlives (#181)" 0 "" \
  id_follows_name "$IDCFG"
check "info: ...and the state block it always printed is untouched (#181)" \
  0 "IPV4       10.1.2.3" infobox "$IDCFG"
# Still the box it always was: the new block is additive, above the snapshots.
check "info: still prints the state block it always did" 0 "IPV4       10.1.2.3" infobox "$STAMPED"

# A clone reads back as a clone, naming its source. Modelled on what the
# --from branch actually leaves behind: origin re-stamped, mode.asked cleared.
CLONECFG="$MWORK/clone.cfg"
{ grep -v -e '^user.box.origin ' -e '^user.box.mode.asked ' "$STAMPED"
  echo 'user.box.origin clone'
  echo 'user.box.origin.from work/authed'; } > "$CLONECFG"
check "info: a clone says so, and names the box it came from (#103)" \
  0 "ORIGIN     clone of work/authed" infobox "$CLONECFG"
# ...and stays silent about a demand nobody made of it. The MODE line is gated
# on 'asked' precisely so absence renders as silence rather than as a guess;
# TYPE above still reports VM off the instance type, so nothing is lost.
info_has_mode() { infobox "$1" | grep -q '^MODE'; }
info_snaps() { FAKE_SNAPS="$1" bash -c "$(declare -f infobox | sed 's/MACHINE,0/MACHINE,2/'); MSHIM='$MSHIM' BOX='$BOX'; infobox '$STAMPED'"; }
check "info: a snapshot's name goes into the command to copy" 0 "--from work/authed" info_snaps $'2026/01/01,authed\n2026/01/01,b\n'
check "info: ...but none with shell text, out of a stranger's file" 0 "--from work/b" info_snaps $'2026/01/01,a;reboot\n2026/01/01,b\n'
check "info: ...and one with a comma is one name (#332)" 0 "  a,b           2026/01/01" info_snaps $'2026/01/01,"a,b"\n'
info_esc() { info_snaps $'2026/01/01,a\033]0;x\007\n' | od -An -c | grep -c '033\|007'; }
check "info: ...and escape codes are not printed" 1 "0" info_esc
check "info: a clone prints no MODE line — nobody asked IT anything (#103)" 1 "" \
  info_has_mode "$CLONECFG"
check "info: ...while TYPE still reports what it actually is (#103)" \
  0 "TYPE       VM" infobox "$CLONECFG"
# The mint keeps its MODE line — there, the operator really was asked.
check "info: a MINT still surfaces what was asked for (#103)" \
  0 "MODE       vm (asked: auto)" infobox "$STAMPED"

# --- a box without a stamp ---------------------------------------------------
# A tool made it (#284). It must still render, exit 0, and say plainly that the
# mint was not recorded rather than inventing one or erroring out.
UNSTAMPED="$MWORK/unstamped.cfg"; printf 'user.box 1\n' > "$UNSTAMPED"
check "info: a box with NO stamp at all still renders, exit 0 (#103)" \
  0 "NAME       work" infobox "$UNSTAMPED"
check "info: ...and says the mint was not recorded, rather than inventing one" \
  0 "minted outside box new" infobox "$UNSTAMPED"
info_has() { infobox "$1" | grep -qE "$2"; }
check "info: ...and prints no half-empty IMAGE/ORIGIN lines for keys it lacks" 1 "" \
  info_has "$UNSTAMPED" '^(IMAGE|ORIGIN|MODE) '
# Nothing synthesises an id at read
# time: an id a reader invents is not stable, which is the whole point of
# having one. Absence renders as silence, the same rule the block above keeps.
check "info: a box without an id prints no ID line (#181)" 1 "" \
  info_has "$UNSTAMPED" '^ID '
check "info: ...and neither does a stamped one (#181)" 1 "" \
  info_has "$STAMPED" '^ID '
check "info: ...while the box itself still renders, exit 0 (#181)" \
  0 "NAME       work" infobox "$STAMPED"
# 'list' is the human table and stays four narrow columns: a full UUID would
# dominate it, and the audience that wants an id is reading --json or 'info'.
# Driven, not asserted on the source — the fixture carries an id and the table
# must simply never show one.
listbox() {  # listbox <cfg-file> — 'box list' against a canned config
  env FAKE_INCUS_LOG=/dev/null FAKE_CFG="$1" FAKE_ROW='work,RUNNING,VIRTUAL-MACHINE,0' \
    PATH="$MSHIM:$PATH" "$BOX" list </dev/null 2>&1
}
list_has_id() { listbox "$1" | grep -qE '(^|[[:space:]])ID([[:space:]]|$)|[0-9a-f]{8}-[0-9a-f]{4}-'; }
check "list: still prints the box it always did (#181)" 0 "work" listbox "$IDCFG"
check "list: ...and never the id — that is what --json and 'info' are for (#181)" 1 "" \
  list_has_id "$IDCFG"
# Its user can set what box reads from a box, with line breaks (#332).
FORGED="$(mktemp)"; printf 'user.box 1\nuser.box.created 2026-07-19T14:22:07Z\nuser.box.image debian\nuser.box.image STATE\n' > "$FORGED"
list_forged() { env FAKE_INCUS_LOG=/dev/null FAKE_ROW=$'work,RUNNING,CONTAINER,0,"x\nfake,RUNNING,CONTAINER,0,"' PATH="$MSHIM:$PATH" "$BOX" list </dev/null 2>&1 | grep -c '^fake'; }
check "list: a value with line breaks adds no box (#332)" 1 "0" list_forged
check "info: ...and no line (#332)" 0 "IMAGE      debian STATE" infobox "$FORGED"
rm -f "$FORGED"
# A snapshot and a restore are the SAME box, so neither writes the key. cmd_new
# and cmd_import are the only minting doors, and only they re-stamp.
snapshot_leaves_id_alone() {
  ! awk '/^cmd_snapshot\(\) \{/,/^\}/' "$ROOT/bin/box" | grep -q 'user\.box\.id'
}
check "snapshot: leaves the id alone — a snapshot is the same box (#181)" 0 "" \
  snapshot_leaves_id_alone
# 'restore' is a table row straight to 'incus snapshot restore', so there is no
# function to inspect: what proves it is that the row has no re-stamp in it.
check "restore: is a passthrough row, so it cannot rewrite the id (#181)" 0 "" \
  bash -c 'grep -F "\"restore^" "'"$ROOT"'/bin/box" | grep -qv "user.box.id"'

# --- a schema from the future is not a broken box --------------------------
# A box outlives the release that minted it, so an OLDER box will one day read
# a NEWER box's stamp. It shows what it understands and says so; refusing to
# describe a box a later release minted perfectly well is the wrong answer.
FUTURE="$MWORK/future.cfg"
{ grep -v '^user.box.schema ' "$STAMPED"; echo 'user.box.schema 99'; } > "$FUTURE"
check "info: an unrecognised (newer) schema is noted, not refused (#103)" \
  0 "NOTE" infobox "$FUTURE"
check "info: ...and it still shows every key it DOES understand (#103)" \
  0 "MINTED     2026-07-19T14:22:07Z" infobox "$FUTURE"
check "info: ...and it still exits 0 — a future box is not a broken box (#103)" \
  0 "ORIGIN" infobox "$FUTURE"
# A non-integer schema lands on the same side: noted, never fatal under set -e.
GARBAGE="$MWORK/garbage.cfg"
{ grep -v '^user.box.schema ' "$STAMPED"; echo 'user.box.schema not-a-number'; } > "$GARBAGE"
check "info: a non-integer schema is noted, not fatal (#103)" 0 "NOTE" infobox "$GARBAGE"

# VERSION has ONE reader in bin/box — box_version() — and both 'box --version'
# and the mint stamp go through it. A second 'cat $root/VERSION' is how the two
# would eventually disagree about what minted a box.
# shellcheck disable=SC2016  # '$root' is bin/box's variable, matched literally
one_version_reader() {
  [ "$(grep -cF 'cat "$root/VERSION"' "$ROOT/bin/box")" -eq 1 ]
}
check "the tree's VERSION has a single reader, box_version() (#103)" 0 "" \
  one_version_reader

# ---------------------------------------------------------------------------
# The import event (#131) — DRIVEN, on both halves, like the mint stamp above.
#
# An imported box keeps the artifact's mint stamp verbatim: the mint time, the
# box version, the image and the origin belong to the originating host and
# survive the trip on purpose (#129). What was missing is any record that the
# trip HAPPENED — and the obvious fix, 'origin=import', is the wrong one: it
# would overwrite whether the thing was a mint or a clone before it was
# exported, and leave 'origin.from' naming a lineage nothing explains. So the
# import takes its own keys, and the assertions that matter most here are the
# ABSENCE ones: every key the artifact carried must come out the far side
# untouched.
#
# The write half needs its own shim, because cmd_import reads 'incus config
# show <target>' as the name-collision guard and must see the name FREE — the
# opposite answer from the one the mint shim gives.
ISHIM="$(mktemp -d)"; IWORK="$(mktemp -d)"
cat > "$ISHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the import drive. FAKE_CFG answers 'config get' with a file
# of "<key> <value>" lines — it stands in for the config that rode inside the
# artifact and that 'incus import' has just restored.
printf 'incus %s\n' "$*" | tr '\n' ' ' >> "$FAKE_INCUS_LOG"
printf '\n' >> "$FAKE_INCUS_LOG"
case "$*" in
  "profile show box-profile")
    [ "${FAKE_STACK_PRESENT:-1}" = 1 ] || exit 1 ;;
  # The import boundary, and it is a REFUSAL and not a formality (#229 round 4).
  # incus resolves every name in the artifact's profile list before it creates
  # the instance — createFromBackup -> internalImportFromBackup
  # (cmd/incusd/instances_post.go:859) -> tx.GetProfiles
  # (cmd/incusd/api_internal.go:840-847) -> GetProfilesIfEnabled, which returns
  # on the first name GetProfile cannot find (internal/server/db/cluster/
  # profiles.go:111-116, mapper :389-391 ErrNotFound). So an artifact naming a
  # profile this host lacks never reaches bin/box's re-home comparison at all.
  # FAKE_HOST_PROFILES is what this host has; FAKE_ART_PROFILES is what the
  # artifact asks for. A shim that imported unconditionally is what let 1805
  # green tests miss the boundary, so it models the refusal now.
  "import "*)
    for _p in ${FAKE_ART_PROFILES:-box-profile}; do
      case " ${FAKE_HOST_PROFILES:-box-profile} " in
        *" $_p "*) ;;
        *) echo "Error: Failed importing backup: Failed loading profiles ($_p) for instance: Profile not found" >&2
           exit 1 ;;
      esac
    done
    [ -z "${FAKE_IMPORT_ENDS:-}" ] || exit "$FAKE_IMPORT_ENDS" ;;
  "--debug monitor "*) echo "Connected to the websocket"; exec /bin/sleep 30 ;;
  "list "*"--columns s,user.box,user.box.id") echo RUNNING,1, ;;
  "list "*"--columns n") [ -z "${FAKE_LIST_DEAD:-}" ] || exit 1; echo "${FAKE_LEFT:-}" ;;
  "config device "*" work root size="*) [ -z "${FAKE_BIG_DISK:-}" ] || { echo "Error: Block volumes cannot be shrunk" >&2; exit 1; } ;;
  "config device list "*)
    [ -z "${FAKE_DEVICES_DEAD:-}" ] || { echo "Error: no devices today" >&2; exit 1; }
    printf '%s\n' "${FAKE_DEVICES-}" ;;
  "project get-current") echo "${FAKE_PROJECT:-default}" ;;
  "exec "*systemd-machine-id-setup*) [ -n "${FAKE_RESET_CUT:-}" ] || echo ok ;;
  # What a restricted project does (#351).
  "project get user-1000 restricted") echo true ;;
  "config set "*volatile.*)
    [[ "${FAKE_PROJECT:-}" != user-* ]] || { echo 'Error: Changing "volatile.uuid" on container "work" in project "user-1000" is forbidden' >&2; exit 1; } ;;
  # Nothing exists under that name: the collision guard passes. The same call
  # enumerates volatile hwaddrs later, where an empty answer is also correct.
  "config show "*)
    grep -q '^incus import ' "$FAKE_INCUS_LOG" || exit 1
    [ -z "${FAKE_VOLATILE:-}" ] || printf 'config:\n  volatile.eth0.hwaddr: 00:16:3e:2f:11:aa\n  volatile.vsock_id: "77"\n' ;;
  # The id this run gave the box, or with FAKE_TAKEN that of somebody else's.
  "config get "*" user.box.id")
    if [ -n "${FAKE_TAKEN:-}" ] && [ "$(grep -c 'config get .* user.box.id' "$FAKE_INCUS_LOG")" -ge "$FAKE_TAKEN" ]; then
      echo 11111111-2222-4333-8444-555555555555
    else grep -o 'user\.box\.id=[0-9a-f-]*' "$FAKE_INCUS_LOG" | tail -n1 | cut -d= -f2; fi ;;
  "config get "*)
    [ -n "${FAKE_CFG:-}" ] || exit 0
    key="$*"; key="${key##* }"
    awk -v k="$key" '$1 == k { $1 = ""; sub(/^ /, ""); print }' "$FAKE_CFG" ;;
  # What Incus made of the file, in the client's own layout.
  "query /1.0/instances/"*) [ -z "${FAKE_QUERY_HANGS:-}" ] || exec sleep 20; cat "${FAKE_INSTANCE:-$PLAIN_INSTANCE}" ;;
  "delete "*) [ -z "${FAKE_DELETE_FAILS:-}" ] || { echo "Error: Instance has delete protection enabled" >&2; exit 1; } ;;
  # The profile list the artifact rode in with. Default: already on the
  # contract, so no re-home. FAKE_ART_PROFILES drives the artifacts that are
  # not — which is how a pre-rename export is tested without new code (#229).
  # The quoting is the shim's, not the caller's: incus quotes a CSV cell, and
  # bin/box strips those quotes on the way in. Keeping them here means the
  # variable holds a bare profile name, the way an artifact names one.
  *"--columns P") printf '"%s"\n' "${FAKE_ART_PROFILES:-box-profile}" ;;
esac
exit 0
SHIM
chmod +x "$ISHIM/incus"
# instance_json <container|virtual-machine> <python that changes i, s1 or s2>: an
# instance as 'incus query' prints it, with all that box and Incus put on one, and
# two snapshots like it. The layout is that of the real client 7.0.2.
instance_json() {
  python3 -I - "$@" <<'PY'
import copy, json, sys
kind, change = sys.argv[1:]
uuid = "8f4a1c22-0000-4000-8000-000000000000"
ids = json.dumps([{"Isuid": u, "Isgid": not u, "Hostid": 1000000, "Nsid": 0, "Maprange": 1000000000} for u in (True, False)], separators=(",", ":"))
config = {
    "user.box": "1", "user.box.id": uuid, 'user.note "x": {': "a\nraw.lxc: b", "image.os": "Debian",
    "limits.cpu": "4", "limits.memory": "8GiB", "boot.autostart": "true",
    "cloud-init.user-data": '#cloud-config\n\t"raw.lxc": "x",\n',
    "volatile.base_image": "ab", "volatile.uuid": uuid, "volatile.uuid.generation": uuid,
    "volatile.cloud-init.instance-id": uuid, "volatile.last_state.power": "STOPPED", "volatile.last_state.ready": "false",
    "volatile.apply_template": "copy", "volatile.eth0.hwaddr": "10:66:6a:00:00:01", "volatile.eth0.host_name": "veth1",
}
config.update({
    "security.nesting": "true", "volatile.idmap.base": "0", "volatile.idmap.current": ids, "volatile.idmap.next": ids,
    "volatile.last_state.idmap": "[]", "volatile.eth0.name": "eth0",
} if kind == "container" else {
    "security.secureboot": "false", "volatile.vsock_id": "77", "volatile.apply_nvram": "true",
    "volatile.vm.needs_reset": "true", "volatile.vm.rtc_offset": "0", "volatile.vm.rtc_adjustment": "0", "volatile.root.io.bus": "virtio-scsi",
    "volatile.last_state.agent": "started",
})
nic = {"type": "nic", "network": "boxnet", "name": "eth0", "security.port_isolation": "true"}
devices = {"root": {"type": "disk", "path": "/", "pool": "default", "size": "20GiB"}}
socket = {"type": "proxy", "bind": "instance", "connect": "unix:/run/crew/work.sock", "listen": "unix:/srv/crew.sock",
          "mode": "0666", "security.uid": "1000", "security.gid": "1000"}
if kind == "container": devices["host-socket"] = socket
s1, s2 = ({"name": n, "config": dict(config), "devices": copy.deepcopy(devices), "profiles": ["box-profile"],
           "expanded_config": {"raw.lxc": "of a profile"}, "stateful": False, "size": 0} for n in ("pristine", "authed"))
i = {"architecture": "x86_64", "backups": None, "config": config, "devices": devices, "ephemeral": False,
     "expanded_config": {"raw.lxc": "of a profile"}, "expanded_devices": {"x": {"type": "disk", "source": "/"}},
     "name": "work", "profiles": ["box-profile"], "snapshots": [s1, s2],
     "state": {"disk": None, "network": {"lo": {"config": {"raw.lxc": "no"}}}}, "status": "Stopped", "type": kind}
exec(change)
print(json.dumps(i, indent="\t", sort_keys=True, ensure_ascii=False))
PY
}
export PLAIN_INSTANCE="$IWORK/plain.json"
instance_json container "" > "$PLAIN_INSTANCE"

# One realistic index writer. Incus marshals the instance beneath config;
# profile definitions are a sibling of the instance-use list and deliberately
# carry the same names so indentation-blind parsing fails visibly.
write_import_index() {  # write_import_index <path> <container|instance> <used> [defined]
  local path="$1" record_key="$2" used="$3" defined="${4:-$3}"
  {
    echo 'name: work'
    echo 'backend: dir'
    echo 'pool: default'
    echo 'optimized: false'
    echo "type: ${INDEX_TYPE:-container}"
    echo 'config:'
    printf '  %s:\n' "$record_key"
    echo '    architecture: x86_64'
    echo '    config:'
    echo '      image.os: Debian'
    echo '      limits.cpu: "4"'
    echo '      volatile.base_image: 5b1f9d0c4a'
    echo '      volatile.cloud-init.instance-id: 3d0b7e11'
    echo '      volatile.eth0.hwaddr: 00:16:3e:2f:11:aa'
    echo '      volatile.last_state.power: RUNNING'
    echo '      volatile.uuid: 8f4a1c22-0000-4000-8000-000000000000'
    echo '      volatile.uuid.generation: 8f4a1c22-0000-4000-8000-000000000000'
    echo '    profiles:'
    local profile
    for profile in $used; do printf '      - %s\n' "$profile"; done
    echo '    devices:'
    echo '      root:'
    echo '        path: /'
    echo '        pool: default'
    echo '        size: 20GiB'
    echo '        type: disk'
    echo '  profiles:'
    for profile in $defined; do printf '  - name: %s\n' "$profile"; done
  } > "$path"
}

# A real tarball, because cmd_import reads the instance name out of the
# artifact with tar before incus is ever called — a stub cannot fake that.
# Keep this name-only artifact untouched: #160 uses it to prove that no
# readable config degrades to the old path instead of guessing.
ARTIFACT="$IWORK/work-20260718T120000Z.tar.gz"
mkdir -p "$IWORK/backup" && printf 'name: work\n' > "$IWORK/backup/index.yaml"
tar -czf "$ARTIFACT" -C "$IWORK" backup/index.yaml

# Profile cases mutate only this independent realistic artifact.
PROFILE_ARTIFACT="$IWORK/profile-work.tar.gz"
PROFILE_INDEX="$IWORK/profile-index.yaml"
mkdir -p "$IWORK/profile-art/backup"

# importbox <logfile> <cfg-file|""> [artifact-profiles] [host-profiles]
# The last two default to a same-release artifact landing on a converged host,
# which is every caller but #229's pair below. They are arguments and not an
# exported-in-a-subshell idiom because two callers overriding them that way is
# what SC2030/SC2031 are for, and CI's shellcheck is not advisory here.
importbox() {  # the real box, shimmed
  local log="$1" cfg="$2" art="${3:-box-profile}" host="${4:-box-profile}"
  local stack="${5:-1}"
  local flags=()
  if [ "$#" -gt 5 ]; then shift 5; flags=("$@"); fi
  [ "${INDEX_TYPE:-container}" != container ] || flags+=(--container)
  : > "$log"
  write_import_index "$PROFILE_INDEX" container "$art"
  cp "$PROFILE_INDEX" "$IWORK/profile-art/backup/index.yaml"
  tar -czf "$PROFILE_ARTIFACT" -C "$IWORK/profile-art" backup/index.yaml
  env FAKE_INCUS_LOG="$log" FAKE_CFG="$cfg" \
    FAKE_ART_PROFILES="$art" FAKE_HOST_PROFILES="$host" \
    FAKE_STACK_PRESENT="$stack" \
    PATH="${SHIM_PREFIX:+$SHIM_PREFIX:}$ISHIM:$PATH" \
    "$BOX" import "$PROFILE_ARTIFACT" "${flags[@]}" </dev/null >"$log.out" 2>&1
  local rc=$?
  cat "$log.out"
  return "$rc"
}
# One matcher per surface, so an absence assertion is a plain non-zero exit.
# 'config set' is the ONLY call that can write a key, so grepping it is what
# separates "box stamped this" from "the artifact carried it".
import_set() { grep -F 'config set' "$1" | grep -qE "$2"; }

# --- the first trip ---------------------------------------------------------
# The artifact of a box that was MINTED elsewhere and never imported before.
# The id it carried is a fixed, obviously-fake one so the re-mint below can be
# asserted by INEQUALITY: a drawn id that happened to equal the artifact's is
# the one way "re-minted" and "carried through" look alike (#181).
MINTED_ART="$IWORK/minted.cfg"
cat > "$MINTED_ART" <<'CFG'
user.box 1
user.box.schema 1
user.box.created 2026-06-01T10:00:00Z
user.box.version 0.7.0
user.box.origin mint
user.box.id 11111111-1111-4111-8111-111111111111
CFG
ILOG="$IWORK/import.log"
check "import: a shimmed 'box import' runs to completion (#131)" 0 "imported work" \
  importbox "$ILOG" "$MINTED_ART"
import_taken() { FAKE_TAKEN=1 importbox "$IWORK/taken.log" "$MINTED_ART"; }
check "import: somebody else's box of that name is not handed over" 1 "It was left alone" import_taken
check "import: records WHEN the box landed here, UTC ISO 8601 (#131)" 0 "" \
  import_set "$ILOG" 'user\.box\.imported\.last=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
check "import: records WHICH box version performed the import (#131)" 0 "" \
  import_set "$ILOG" "user\\.box\\.imported\\.last\\.by=$(cat "$ROOT/VERSION")"
check "import: pins the FIRST trip as its own key (birth pair, rig#61) (#131)" 0 "" \
  import_set "$ILOG" 'user\.box\.imported=[0-9]{4}-'
check "import: ...with the box version that made it (#131)" 0 "" \
  import_set "$ILOG" "user\\.box\\.imported\\.by=$(cat "$ROOT/VERSION")"
check "import: counts the trip — the first one is 1 (#131)" 0 "" \
  import_set "$ILOG" 'user\.box\.imported\.count=1'

# --- cut off in the middle (#349) --------------------------------------------
check "import: the call that makes the box marks it, and it does not start with the host (#349)" 0 "" \
  grep -qE '^incus import .* work -c user\.box=1 -c user\.box\.id=[0-9a-f-]+ -c user\.box\.unfinished=import -c boot\.autostart=false *$' "$ILOG"
check "import: ...until it is checked and has its own identity (#349)" 0 "" \
  awk '/^incus query .1.0.instances.work/ { q = NR } /^incus exec work .*machine-id-setup/ { m = NR } /config set work user.box.unfinished= boot.autostart= / { f = NR } END { exit !(q && m && f && q < m && m < f) }' "$ILOG"
import_starts() {   # import_starts <line of the box> <line of its snapshot>
  local d="$IWORK/starts"; mkdir -p "$d/backup"
  write_import_index "$d/all" container box-profile
  { sed "/^      image.os/i\\      $1" "$d/all" | sed "/^    profiles:/i\\    expanded_config:\n      $2"; printf '  snapshots:\n  - name: s\n    config:\n      %s\n' "$2"; } > "$d/backup/index.yaml"
  tar -czf "$d/a.tar.gz" -C "$d" backup/index.yaml; : > "$d/log"
  env FAKE_INCUS_LOG="$d/log" PATH="$ISHIM:$PATH" "$BOX" import "$d/a.tar.gz" --container </dev/null >/dev/null 2>&1
  grep -o 'unfinished= .*' "$d/log"
}
check "import: what the file says about autostart comes then (#349)" 0 "boot.autostart=true" import_starts 'boot.autostart: "true"' 'boot.autostart: "false"'
import_quiet() { echo "[$(import_starts 'limits.memory: 1GiB' 'boot.autostart: "true"')]"; }
check "import: ...of the box, not of a snapshot or a profile (#349)" 0 "[unfinished= boot.autostart= ]" import_quiet
import_unreset() { FAKE_RESET_CUT=1 importbox "$IWORK/unreset.log" "$MINTED_ART"; }
check "import: a new identity that the guest did not confirm is none (#349)" 1 "could not reset" import_unreset
check "import: ...the mark stays (#349)" 1 "" grep 'unfinished= ' "$IWORK/unreset.log"

# --- the absence assertions: this is the whole point of the issue -----------
# 'origin=import' is the road not taken. 'origin' says how the instance came
# into BEING — mint or clone — and the import is a third, orthogonal fact.
check "import: does NOT overwrite origin — an import is not a coming-into-being (#131)" 1 "" \
  import_set "$ILOG" 'user\.box\.origin='

# The identity is the ONE stamp key this path rewrites (#181), and it is not an
# exception to "the artifact's truth survives": an id is not a fact about the
# artifact but about a box on a host, and the box this one was exported from
# may still be running — quite possibly on this same host, which is what the
# MAC regeneration already exists to survive. Importing is minting.
check "import: re-mints the id — importing is minting (#181)" 0 "" \
  grep -qE '^incus import .* -c user\.box\.id=[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}' "$ILOG"
check "import: ...so the artifact's id does not survive the trip (#181)" 1 "" \
  grep -qE 'user\.box\.id=11111111-1111-4111-8111-111111111111' "$ILOG"
# A VM's new machine-id is derived from volatile.uuid, which Incus restores as it
# was (#311): without a new one, an import beside its source shares its lease.
UUIDRE='[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'
uuid_of() { grep -oE "$2=$UUIDRE" "$1" | head -1 | cut -d= -f2; }
import_uuids() {   # the generation follows the uuid, and neither is the box id
  local u g b; u="$(uuid_of "$1" ' volatile\.uuid')"; g="$(uuid_of "$1" 'volatile\.uuid\.generation')"; b="$(uuid_of "$1" 'user\.box\.id')"
  [ -n "$u" ] && [ "$u" = "$g" ] && [ "$u" != "$b" ]
}
check "import: draws a new volatile.uuid, before the start (#311)" 0 "" \
  awk '/config set .* volatile\.uuid=/ && !u { u = NR } /^incus start / && !s { s = NR } END { exit !(u && s && u < s) }' "$ILOG"
check "import: ...for the VM generation too, and not the box id (#311)" 0 "" import_uuids "$ILOG"
FAKE_VOLATILE=1 importbox "$IWORK/volatile.log" "$MINTED_ART" >/dev/null 2>&1
check "import: the source's vsock CID goes (#309)" 0 "" grep -q '^incus config unset work volatile.vsock_id' "$IWORK/volatile.log"
check "import: ...and its MAC (#309)" 0 "" grep -q '^incus config unset work volatile.eth0.hwaddr' "$IWORK/volatile.log"
import_devices() {
  FAKE_VOLATILE=1 FAKE_DEVICES=$'host-socket\nroot' importbox "$IWORK/devices.log" "$MINTED_ART"
}
check "import: the host socket stays behind, and is named (#309)" 0 "box: not taken along: host-socket" import_devices
import_devices_order() {   # Incus refuses the change while the source's MAC is there
  awk '/config unset work volatile.eth0.hwaddr/ { m = NR } /config device remove work -- host-socket $/ { d = NR }
       /^incus start / { s = NR } END { exit !(m && d && s && m < d && d < s) }' "$IWORK/devices.log"
}
check "import: ...after the source's MAC and before the start (#311)" 0 "" import_devices_order
# A config that cannot be read is no config without them.
mkdir "$IWORK/mute"; cat > "$IWORK/mute/incus" <<SHIM
#!/bin/sh
[ "\$1 \$2" != "config show" ] || { echo "Error: no config today" >&2; exit 1; }
exec "$ISHIM/incus" "\$@"
SHIM
chmod +x "$IWORK/mute/incus"
import_mute() { SHIM_PREFIX="$IWORK/mute" importbox "$IWORK/mute.log" "$MINTED_ART"; }
check "import: a config that cannot be read ends it, with Incus's reason (#309)" 1 "Error: no config today" import_mute
check "import: ...before the start (#309)" 1 "" grep '^incus start' "$IWORK/mute.log"
# It is in the import itself (#351), so an imported
# box is never observable wearing the identity of the box it came from.
import_id_precedes_start() {
  local s t
  s="$(grep -n '^incus import .*user.box.id=' "$1" | head -1 | cut -d: -f1)"
  t="$(grep -n '^incus start ' "$1" | head -1 | cut -d: -f1)"
  [ -n "$s" ] && [ -n "$t" ] && [ "$s" -lt "$t" ]
}
check "import: the re-mint precedes the start (#181)" 0 "" \
  import_id_precedes_start "$ILOG"
# Degraded, and the same call the clone makes: the artifact's id rode in
# unchallenged, and an id two live boxes share is worse than an id one lacks.
export SHIM_PREFIX="$NOUUID"
NOIDIMP="$IWORK/noid-import.log"
check "import: a host with no UUID source still imports (#181)" 0 "imported work" \
  importbox "$NOIDIMP" "$MINTED_ART"
check "import: ...and unsets the id the artifact carried (#181)" 0 "" \
  grep -qF 'config unset work user.box.id' "$NOIDIMP"
check "import: ...rather than letting two boxes wear one id (#181)" 1 "" \
  import_set "$NOIDIMP" 'user\.box\.id='
check "import: ...and says out loud that this box has no stable id (#181)" 0 "no stable id" \
  importbox "$NOIDIMP" "$MINTED_ART"
unset SHIM_PREFIX
check "import: does NOT restamp the mint time — it is the origin host's (#131)" 1 "" \
  import_set "$ILOG" 'user\.box\.created='
check "import: does NOT restamp the box version that MINTED it (#131)" 1 "" \
  import_set "$ILOG" 'user\.box\.version='
check "import: does NOT restamp the image the artifact was built on (#131)" 1 "" \
  import_set "$ILOG" 'user\.box\.image'
# Adding a key is not a breaking change (#103's schema contract), so the schema
# does not move — and is not written here at all: stamping schema=1 onto a
# stampless artifact would claim a mint stamp shape it does not have.
check "import: does NOT touch user.box.schema — adding a key is not breaking (#131)" 1 "" \
  import_set "$ILOG" 'user\.box\.schema'
# Before the start, like the clone re-stamp: an imported box is never
# observable without the record of how it got here. Fail-closed — a missing
# line makes the arithmetic fail, not pass.
import_stamp_precedes_start() {
  local set start
  set="$(grep -n 'config set .* user.box.imported.last=' "$1" | head -1 | cut -d: -f1)"
  start="$(grep -n '^incus start ' "$1" | head -1 | cut -d: -f1)"
  [ -n "$set" ] && [ -n "$start" ] && [ "$set" -lt "$start" ]
}
check "import: the import stamp precedes the start (#131)" 0 "" \
  import_stamp_precedes_start "$ILOG"

# --- a CLONE that was exported and re-imported ------------------------------
# The case that makes 'origin=import' indefensible: it would come back
# claiming to be an import, with nothing left saying it was ever a clone and
# an origin.from pointing at a lineage no key explains.
CLONE_ART="$IWORK/clone-artifact.cfg"
{ grep -v '^user.box.origin ' "$MINTED_ART"
  echo 'user.box.origin clone'
  echo 'user.box.origin.from work/authed'; } > "$CLONE_ART"
CLOG="$IWORK/clone-import.log"
check "import: an exported CLONE imports cleanly (#131)" 0 "imported work" \
  importbox "$CLOG" "$CLONE_ART"
check "import: ...and is still a clone afterwards — origin untouched (#131)" 1 "" \
  import_set "$CLOG" 'user\.box\.origin='
check "import: ...and still names the box it was cloned from (#131)" 1 "" \
  import_set "$CLOG" 'user\.box\.origin\.from'
check "import: ...while still recording that the trip happened (#131)" 0 "" \
  import_set "$CLOG" 'user\.box\.imported\.last='

# --- the second trip: first-wins, last-wins, and a count --------------------
# The artifact of a box that has already been imported twice. Last-wins alone
# would erase the evidence of the first trip, which is the same mistake
# 'origin=import' makes one level up.
TWICE="$IWORK/twice.cfg"
{ cat "$MINTED_ART"
  echo 'user.box.imported 2026-06-15T08:00:00Z'
  echo 'user.box.imported.by 0.7.0'
  echo 'user.box.imported.last 2026-07-01T09:00:00Z'
  echo 'user.box.imported.last.by 0.8.0'
  echo 'user.box.imported.count 2'; } > "$TWICE"
RLOG="$IWORK/reimport.log"
check "re-import: an already-imported artifact imports again (#131)" 0 "imported work" \
  importbox "$RLOG" "$TWICE"
check "re-import: the FIRST trip is pinned, never rewritten (#131)" 1 "" \
  import_set "$RLOG" 'user\.box\.imported=[0-9]'
check "re-import: ...nor is the version that made it (#131)" 1 "" \
  import_set "$RLOG" 'user\.box\.imported\.by='
check "re-import: the LATEST trip IS refreshed (#131)" 0 "" \
  import_set "$RLOG" 'user\.box\.imported\.last=[0-9]{4}-'
check "re-import: ...by this box version (#131)" 0 "" \
  import_set "$RLOG" "user\\.box\\.imported\\.last\\.by=$(cat "$ROOT/VERSION")"
check "re-import: the count advances 2 → 3 (#131)" 0 "" \
  import_set "$RLOG" 'user\.box\.imported\.count=3'
# A count that is not an integer (hand-edited config, a foreign key) must not
# fail an import that has already happened — arithmetic under 'set -e' would.
BADN="$IWORK/badcount.cfg"
{ cat "$MINTED_ART"; echo 'user.box.imported.count not-a-number'; } > "$BADN"
BLOG="$IWORK/badcount.log"
check "re-import: a non-integer count does not fail the import (#131)" 0 "imported work" \
  importbox "$BLOG" "$BADN"
check "re-import: ...it restarts the count rather than inventing a total (#131)" 0 "" \
  import_set "$BLOG" 'user\.box\.imported\.count=1'
# A leading zero is the hole the non-integer fixture CANNOT catch: '08' passes
# an -eq guard (test parses decimal) and then dies in arithmetic, which reads
# it as octal. That abort would land after the physical 'incus import' and
# before the stamp, the placement fix and the start — the exact window the
# degrade-never-die contract exists to protect. A zero-padded count is not
# exotic either: it is what any external tool that formats numbers writes.
ZEROPAD="$IWORK/zeropad.cfg"
{ cat "$MINTED_ART"; echo 'user.box.imported.count 08'; } > "$ZEROPAD"
ZLOG="$IWORK/zeropad.log"
check "re-import: a zero-padded count does not fail the import (#131)" 0 "imported work" \
  importbox "$ZLOG" "$ZEROPAD"
# Counted as decimal 8, not degraded to 0 and not read as octal: '08' is a
# real previous total, so the honest next value is 9.
check "re-import: ...and counts it as decimal, so 08 advances to 9 (#131)" 0 "" \
  import_set "$ZLOG" 'user\.box\.imported\.count=9'

# --- an artifact with no stamp at all ----------------------------------------
# A hand-rolled 'incus export' of an unmanaged VM.
# It must import cleanly, get the boundary tag, get the import record — and NOT
# acquire a fabricated mint, which is what 'not recorded' exists to say.
LLOG="$IWORK/stampless-import.log"
check "import: an artifact with NO stamp imports cleanly (#131)" 0 "imported work" \
  importbox "$LLOG" /dev/null
check "import: ...it still gets the boundary tag (importing is minting) (#131)" 0 "" \
  grep -qE '^incus import .* -c user\.box=1 ' "$LLOG"
check "import: ...and the import record (#131)" 0 "" \
  import_set "$LLOG" 'user\.box\.imported\.last='
check "import: ...but NO invented mint time (#131)" 1 "" \
  import_set "$LLOG" 'user\.box\.created='
check "import: ...and no invented mint version either (#131)" 1 "" \
  import_set "$LLOG" 'user\.box\.version='

# A granted user, and a file of any name.
RESTRICTED="$(mktemp -d)"
cat > "$RESTRICTED/id" <<'SHIM'
#!/usr/bin/env bash
# A non-root user NOT in 'incus-admin': with the socket open, box_tier()'s restricted arm.
case "${1:-}" in
  -u)  echo 1000 ;;
  -nG) echo "boxuser" ;;
  -un) echo boxuser ;;
  *)   echo "uid=1000(boxuser) gid=1000(boxuser) groups=1000(boxuser)" ;;
esac
SHIM
chmod +x "$RESTRICTED/id"

importfile() {  # importfile <logfile> <artifact> [flags...] — the real box, shimmed
  local log="$1" art="$2"; shift 2
  : > "$log"
  env FAKE_INCUS_LOG="$log" FAKE_CFG="" \
    PATH="${SHIM_PREFIX:+$SHIM_PREFIX:}$ISHIM:$PATH" \
    "$BOX" import "$art" --container "$@" </dev/null >"$log.out" 2>&1
  local rc=$?
  cat "$log.out"
  return "$rc"
}

# --- the read half: 'box info' must not let the mint be misread -------------
# The whole hazard: MINTED carries a time that is deliberately NOT this host's,
# and a reader who meets it alone will take it for one. The IMPORTED line sits
# directly under it and states the only thing box actually knows — the
# ORDERING. It does not claim another host: a box can be exported and
# re-imported onto the SAME host (#66's upgrade advice), and nothing records
# which host minted it.
IMPCFG="$MWORK/imported.cfg"
{ cat "$STAMPED"
  echo 'user.box.imported 2026-07-20T09:14:03Z'
  echo 'user.box.imported.by 0.8.1'
  echo 'user.box.imported.last 2026-07-20T09:14:03Z'
  echo 'user.box.imported.last.by 0.8.1'
  echo 'user.box.imported.count 1'; } > "$IMPCFG"
check "info: surfaces when the box arrived, and by which box (#131)" \
  0 "IMPORTED   2026-07-20T09:14:03Z by box 0.8.1" infobox "$IMPCFG"
check "info: ...and says the mint above is NOT this arrival (#131)" \
  0 "the mint above predates it" infobox "$IMPCFG"
check "info: ...while the artifact's mint time still reads unchanged (#131)" \
  0 "MINTED     2026-07-19T14:22:07Z by box 0.8.0" infobox "$IMPCFG"
# It must not invent a location for the mint — box has no record of one.
check "info: ...and never claims the mint happened on another host (#131)" 1 "" \
  info_has "$IMPCFG" 'another host|elsewhere|remote host'
# A single trip prints ONE line: both pairs hold the same values and a
# 'first was...' continuation would be noise.
check "info: a single import prints no redundant 'first was' line (#131)" 1 "" \
  info_has "$IMPCFG" 'the first was'

# A box that made the trip more than once shows both ends and the count.
IMPCFG2="$MWORK/imported-twice.cfg"
{ cat "$STAMPED"
  echo 'user.box.imported 2026-06-15T08:00:00Z'
  echo 'user.box.imported.by 0.7.0'
  echo 'user.box.imported.last 2026-07-20T09:14:03Z'
  echo 'user.box.imported.last.by 0.8.1'
  echo 'user.box.imported.count 3'; } > "$IMPCFG2"
check "info: a repeat traveller shows the latest trip (#131)" \
  0 "IMPORTED   2026-07-20T09:14:03Z by box 0.8.1" infobox "$IMPCFG2"
check "info: ...and the first one, with the count (#131)" \
  0 "import 3 — the first was 2026-06-15T08:00:00Z by box 0.7.0" infobox "$IMPCFG2"

# An imported CLONE reads as a clone that also travelled — the two facts sit
# side by side, neither having eaten the other.
IMPCLONE="$MWORK/imported-clone.cfg"
# mode.asked is dropped, not merely unasserted: since #129 the clone path
# clears it (nobody asked THIS box anything), so a fixture built from the mint
# shape that kept the key would describe a box the clone path cannot produce.
# No assertion here reads it — which is exactly why it would rot unnoticed.
{ grep -v '^user.box.origin ' "$IMPCFG" | grep -v '^user.box.mode.asked '
  echo 'user.box.origin clone'
  echo 'user.box.origin.from work/authed'; } > "$IMPCLONE"
check "info: an imported clone is still a clone (#131)" \
  0 "ORIGIN     clone of work/authed" infobox "$IMPCLONE"
check "info: ...and still says it was imported (#131)" 0 "IMPORTED" infobox "$IMPCLONE"

# A box that was never imported says nothing at all — no empty IMPORTED line,
# the same rule every other key in the block follows.
check "info: a never-imported box prints no IMPORTED line (#131)" 1 "" \
  info_has "$STAMPED" '^IMPORTED'
# And a box with no stamp whatsoever still reads as 'not recorded'.
check "info: a stampless box still says the mint was not recorded (#131)" \
  0 "minted outside box new" infobox "$UNSTAMPED"
check "info: ...and prints no IMPORTED line for a key it does not have (#131)" 1 "" \
  info_has "$UNSTAMPED" '^IMPORTED'

check "help import: names the import record it writes (#131)" 0 "import EVENT" \
  "$BOX" help import
check "help import: says the mint stamp is NOT rewritten (#131)" 0 "does not overwrite" \
  "$BOX" help import
# The help is where an operator meets the id, and 'rename' is where they need
# it: the verb's own text is what says the name is an alias and the id is not.
check "help rename: says the id follows the box (#181)" 0 "user.box.id" \
  "$BOX" help rename
check "help info: says the id outlives a rename (#181)" 0 "outlives a rename" \
  "$BOX" help info
check "help import: names the fresh id it draws (#181)" 0 "fresh box id" \
  "$BOX" help import

# A profile this host does not have: Incus's own error is the right answer.
UNKNOWNLOG="$IWORK/unknown-profile.log"
check "import: an unknown profile still gets incus's own error (#241 D5)" 1 \
  "Failed loading profiles (other-profile) for instance" \
  importbox "$UNKNOWNLOG" "$MINTED_ART" other-profile box-profile
REHOME="$IWORK/rehome.log"
check "import: an artifact on another profile is re-homed" 0 \
  "re-homed onto the box-profile profile" \
  importbox "$REHOME" "$MINTED_ART" other-profile "box-profile other-profile"
check "import: ...really" 0 "" grep -qF 'profile assign work box-profile' "$REHOME"
# The other side of the same branch: an artifact already on the contract is
# left alone, so 're-home' is a response to a mismatch and not something every
# import does.
check "import: an artifact already on the contract is not re-homed" 1 "" \
  grep -qF 'profile assign' "$ILOG"

# --- what the file configures on the host's side ----------------------------
# Judged on what Incus made, before the first start. The file's own list is
# plain in all of these: Incus takes the settings from another one.
CLOG="$IWORK/foreign.log"
carries() {   # carries <python that changes the instance> [container|virtual-machine]
  instance_json "${2:-container}" "$1" > "$IWORK/instance.json"
  INDEX_TYPE="${2:-container}" FAKE_INSTANCE="$IWORK/instance.json" importbox "$CLOG" ""
}
calls() { grep -cE "^incus ($1) " "$CLOG" || true; }
check "import: a container with all that box and Incus write comes in" 0 "imported work" carries ""
check "import: ...and a VM" 0 "imported work" carries "" virtual-machine
check "import: ...one without snapshots or devices of its own" 0 "imported work" carries "i['snapshots'] = None; i['devices'] = {}"
check "import: ...one whose root disk has no size of its own" 0 "imported work" carries "del devices['root']['size']"
again="config.update({'user.box.imported': 'x', 'user.box.imported.count': '1', 'user.box.imported.last.by': '0.11.0'})"
check "import: a box that was imported comes in again" 0 "imported work" carries "$again"
# A granted user's: judged in their own project.
granted() { instance_json virtual-machine "$1" > "$IWORK/instance.json"
            BOX_USER_SOCKET="$OPEN" SHIM_PREFIX="$RESTRICTED" INDEX_TYPE=virtual-machine FAKE_PROJECT=user-1000 FAKE_INSTANCE="$IWORK/instance.json" \
              importbox "$CLOG" ""; }
check "import: a granted user's box comes in (#351)" 0 "imported work" granted ""
check "import: ...read in their project" 0 "" grep -q '^incus query /1.0/instances/work?recursion=1&project=user-1000 ' "$CLOG"
check "import: ...and is refused like any other" 1 "device data: " granted "devices['data'] = {'type': 'disk', 'source': '/', 'path': '/host'}"
check "import: ...and removed, by the id that this run gave it (#351)" 0 "" grep -qx 'incus delete work ' "$CLOG"
check "import: a setting that box does not write is refused by name" 1 "  config raw.lxc" \
  carries "config['raw.lxc'] = 'lxc.hook.pre-start=/x'; config['security.privileged'] = 'true'"
check "import: ...all of them" 0 "  config security.privileged" cat "$CLOG.out"
check "import: ...it was not started, nor changed" 0 "0" calls "start|config set|profile assign"
check "import: ...and is removed again, without force" 0 "" grep -qx 'incus delete work ' "$CLOG"
check "import: a volatile key that Incus does not stamp on a box is refused" 1 "config volatile.container.oci" \
  carries "config['volatile.container.oci'] = 'true'"
check "import: a host socket that is more than box writes is refused" 1 "device host-socket: " carries "devices['host-socket']['bind'] = 'host'"
check "import: ...so is one under another name" 1 "device sock: " carries "devices['sock'] = socket"
check "import: a host folder is refused, with what it is" 1 "device data: path=/host source=/ type=disk" \
  carries "devices['data'] = {'type': 'disk', 'source': '/', 'path': '/host'}"
check "import: ...or as the root disk" 1 "device root: " carries "devices['root']['source'] = '/'"
check "import: a proxy into the host is refused, as the old doors of 'box expose' were (#324)" 1 "device expose-3000: " \
  carries "devices['expose-3000'] = {'type': 'proxy', 'bind': 'host', 'nat': 'true', 'listen': 'tcp:127.0.0.1:3000', 'connect': 'tcp:0.0.0.0:3000'}"
check "import: an eth0 beside the profile's is refused" 1 "device eth0: " carries "devices['eth0'] = nic"
check "import: ...so is a second NIC" 1 "device eth1: " carries "devices['eth1'] = nic"
check "import: a setting in a snapshot is refused, and which" 1 "snapshot authed: config raw.qemu" \
  carries "s2['config']['raw.qemu'] = '-x'" virtual-machine
check "import: ...so is a device there" 1 "snapshot pristine: device data: " carries "s1['devices']['data'] = {'type': 'disk', 'source': '/'}"
check "import: ...and a profile that is not box's" 1 "snapshot authed: profile default" carries "s2['profiles'] = ['box-profile', 'default']"
check "import: ...one that is ours is no reason" 1 "" grep -q 'profile box-profile' "$CLOG.out"
check "import: control characters in a name are not printed" 1 "config oci.31mx" carries "config['oci.\x9b31mx'] = '1'"
# shellcheck disable=SC2016  # $1 expands in the child shell
check "import: ...no byte of them" 1 "" bash -c 'LC_ALL=C grep -v "—" "$1" | LC_ALL=C grep -q "[^[:print:]]"' _ "$CLOG.out"
# Only what this run made is removed, and only when that costs nobody a disk.
other_id() { FAKE_TAKEN=1 carries "config['raw.lxc'] = 'x'"; }
check "import: a refused instance that is not of this run is left alone" 1 "cannot tell whether 'work' is what it imported" other_id
check "import: ...no delete" 0 "0" calls delete
check "import: a disk that goes with its instance is not deleted" 1 "'dependent' disks" \
  carries "devices['d'] = {'type': 'disk', 'pool': 'default', 'source': 'mine', 'path': '/d', 'dependent': 'true'}"
check "import: ...no delete" 0 "0" calls delete
undeletable() { FAKE_DELETE_FAILS=1 carries "config['security.protection.delete'] = 'true'"; }
check "import: one that cannot be removed is said to be there" 1 "Remove it: incus delete work" undeletable
printf '{}\n' > "$IWORK/none.json"
unreadable() { FAKE_INSTANCE="$1" importbox "$CLOG" ""; }
check "import: what cannot be read is not started" 1 "so it was not started" unreadable "$IWORK/none.json"
check "import: ...nor when Incus gives no answer" 1 "so it was not started" unreadable "$IWORK/missing.json"
check "import: ...no start at all" 0 "0" calls start
calls_after_plain() { carries "" >/dev/null; calls "config set work limits"; }
# shellcheck disable=SC2329  # check runs it
sized() { carries "" virtual-machine >/dev/null; [ "$(grep -o 'root size=.*' "$CLOG" | paste -sd' ' | tr -s ' ')" = "root size=21474836480 root size=20GiB " ]; }
forced() { instance_json container "config['raw.lxc'] = 'x'" > "$IWORK/instance.json"
           FAKE_INSTANCE="$IWORK/instance.json" importbox "$CLOG" "" box-profile box-profile 1 --force; }
# What has to be there (#356).
check "import: a box without limits gets those of box new, and it is said (#356)" 0 "gets what box new gives: limits.cpu=2 limits.memory=2GiB" carries "del config['limits.cpu']; del config['limits.memory']"
check "import: ...before it starts (#356)" 0 "" awk '/config set work limits.cpu=2 limits.memory=2GiB/ { s = NR } /^incus start / { exit !s }' "$CLOG"
check "import: ...only the one that is missing (#356)" 0 "gives: limits.memory=2GiB" carries "del config['limits.memory']"
check "import: ...nothing where both are there (#356)" 0 "0" calls_after_plain
check "import: a snapshot without a limit is refused (#356)" 1 "snapshot authed: no limits.memory" carries "del s2['config']['limits.memory']"
check "import: another type than the file says is refused (#356)" 1 "type virtual-machine, and the file says container" carries "i['type'] = 'virtual-machine'"
shrinks() { FAKE_BIG_DISK=1 carries "" "$1"; }
check "import: a VM with a larger disk than the file says is refused (#356)" 1 "not of the size that the file says, 20GiB" shrinks virtual-machine
# shellcheck disable=SC2016  # expands in the child shell
check "import: ...not started, and removed again (#356)" 0 "" bash -c '! grep "^incus start" "$1" && grep -qx "incus delete work " "$1"' _ "$CLOG"
check "import: ...one of the right size keeps it as written (#356)" 0 "" sized
check "import: a box that goes when it stops is refused" 1 "  ephemeral: true" carries "i['ephemeral'] = True"
check "import: ...and one that would start from saved memory" 1 "snapshot authed: stateful: true" carries "s2['stateful'] = True"
# The name in the file. Incus reads the one at the top level.
named_art() { printf '%b' "$1"'optimized: false\ntype: container\nconfig:\n  container:\n    devices:\n      root:\n        size: 20GiB\n' > "$IWORK/profile-art/backup/index.yaml"; tar -czf "$IWORK/named.tar.gz" -C "$IWORK/profile-art" backup/index.yaml; }
decoy() { named_art 'x-note:\n  name: decoy\nname: evil\npool: default\n'
          instance_json container "config['raw.lxc'] = 'x'" > "$IWORK/instance.json"
          FAKE_INSTANCE="$IWORK/instance.json" importfile "$CLOG" "$IWORK/named.tar.gz"; }
check "import: a second 'name:' in the file does not lead box to another box" 1 "config raw.lxc" decoy
check "import: ...the one that Incus makes is the one that is read" 0 "" grep -q '^incus query /1.0/instances/evil?' "$CLOG"
check "import: ...and box names it to Incus itself" 0 "" grep -q '^incus import .*named.tar.gz evil ' "$CLOG"
for n in 'a\033]0;x\007' '-x' '../x' 'a b' "$(printf 'a%.0s' {1..64})"; do
  named_art "name: $n\n"
  check "import: a name that is none is refused (${n:0:12})" 1 "is not a name for a box" importfile "$CLOG" "$IWORK/named.tar.gz"
  # shellcheck disable=SC2016  # $1 expands in the child shell
  check "import: ...before Incus has it, and printed harmlessly (${n:0:12})" 1 "" bash -c 'grep "^incus import" "$1" || LC_ALL=C grep -v "—" "$1.out" | LC_ALL=C grep "[^[:print:]]"' _ "$CLOG"
done
named_art 'name: "on"\n'
check "import: a name that YAML has to quote" 0 "imported on" importfile "$CLOG" "$IWORK/named.tar.gz"
mv "$IWORK/named.tar.gz" "$IWORK/a:b.tar.gz"
colon() { (cd "$IWORK" && importfile "$CLOG" a:b.tar.gz); }
named_art 'name: 2nd-box\n'
check "import: a name that begins with a digit" 0 "imported 2nd-box" importfile "$CLOG" "$IWORK/named.tar.gz"
rm "$IWORK/named.tar.gz"
# In a tree whose host scripts only say that they ran: without the refusal the
# real ones would start on the machine under test.
RTREE="$(mktemp -d)"; cp -r "$ROOT/bin" "$ROOT/VERSION" "$RTREE/"; mkdir "$RTREE/host" "$RTREE/drill"; cp "$ROOT/host/disk.sh" "$RTREE/host/"
for f in host/setup-host.sh host/teardown-host.sh host/grant-user.sh host/revoke-user.sh host/box-incus-update.sh drill/doctor.sh; do
  printf '#!/bin/sh\necho ran\n' > "$RTREE/$f"; chmod +x "$RTREE/$f"
done
for c in import gpu doctor setup-host updates teardown-host grant revoke uninstall; do
  check "$c: --remote is refused, as it acts on this host (#335)" 2 "'box $c' acts on the host it runs on" \
    env PATH="$SHIMDIR:$PATH" "$RTREE/bin/box" "$c" --remote lab nothere
done
check "import: a file with a colon in its name" 0 "imported on" colon
# Ended between the import and the check. bash may see the end of the query before its
# own signal, and then it is a check that failed (1). Either way box says what to do.
cut_short() { FAKE_QUERY_HANGS=1 importbox "$CLOG" "" & local p=$! i
  for i in {1..50}; do grep -q '^incus query' "$CLOG" && break; sleep 0.1; done
  pkill -TERM -f "$BOX import $PROFILE_ARTIFACT"; wait "$p"; case $? in 1|143) return 1 ;; esac; return 0; }
check "import: one that is ended before the check says what to do" 1 "emove it: " cut_short
import_whole() { importbox "$CLOG" "" | grep -c "ended before"; }
check "import: ...one that went through does not" 1 "0" import_whole
incus_refuses() { importbox "$CLOG" "" gone box-profile | grep -c "ended before"; }
check "import: ...nor one that Incus refused" 1 "0" incus_refuses
# Incus's client fails, and Incus may finish: it has the name, says nothing, or
# the client was killed while Incus still unpacks.
import_left() { FAKE_IMPORT_ENDS="$1" FAKE_LEFT="$2" FAKE_LIST_DEAD="${3:-}" importbox "$CLOG" ""; }
check "import: a failed one that left a 'work' says so" 1 "ended before 'work' was checked" import_left 1 work
check "import: ...and how to see whether it is this one, before it is removed" 1 "If 'box list' says that work is not finished, remove it: box rm work" import_left 1 work
check "import: ...so does one where Incus does not answer" 1 "ended before 'work' was checked" import_left 1 "" 1
check "import: ...and one whose client was killed" 1 "ended before 'work' was checked" import_left 137 ""
check "import: --force does not skip this" 1 "config raw.lxc" forced
escapes() { printf 'user.box.origin mint\033]0;x\007\n' > "$IWORK/esc.cfg"; box_cfg_of "$IWORK/esc.cfg"; }
box_cfg_of() { (eval "$(sed -n '/^strip_ansi()/,/^}/p;/^box_cfg()/p;/^bounded()/,/^}/p' "$BOX")"; FAKE_INCUS_LOG=/dev/null FAKE_CFG="$1" PATH="$ISHIM:$PATH" box_cfg work user.box.origin | od -An -c); }
# shellcheck disable=SC2016  # $1 expands in the child shell
check "info: a value from a file is shown without control characters" 0 "" bash -c 'grep -q "m   i   n   t" <<<"$1" && ! grep -q "033" <<<"$1"' _ "$(escapes)"
rm -rf "$ISHIM" "$IWORK"

rm -rf "$MSHIM" "$MWORK"

# The rehearsal itself stays runnable: syntax-checked here, run on real hosts.
check "multiuser.sh is valid bash" 0 "" bash -n "$ROOT/drill/multiuser.sh"
check "multiuser.sh refuses without the env gate" 2 "opt in" \
  bash "$ROOT/drill/multiuser.sh" --yes
check "grant-user.sh is valid bash"  0 "" bash -n "$ROOT/host/grant-user.sh"
check "revoke-user.sh is valid bash" 0 "" bash -n "$ROOT/host/revoke-user.sh"
check "teardown-host.sh is valid bash" 0 "" bash -n "$ROOT/host/teardown-host.sh"

# ---------------------------------------------------------------------------
# Revoke leaves NOTHING (the grant/revoke cleanliness pass). The gap this
# closes: --purge removed /var/lib/incus/users/<uid> but never RE-CHECKED it —
# the one path its own absence assert did not cover.
# ---------------------------------------------------------------------------
check "revoke: purge removes the incus-user state directory" 0 "" \
  grep -qF '/var/lib/incus/users/' "$ROOT/host/revoke-user.sh"
check "revoke: the absence assert covers the incus-user state too" 0 "" \
  bash -c 'awk "/Assert absence/,0" "'"$ROOT"'/host/revoke-user.sh" | grep -q "/var/lib/incus/users/"'

# ---------------------------------------------------------------------------
# The #80 guard and BOX_SUBNET. setup-host run inside a box used to build a
# nested boxnet on the guest's own uplink subnet — captured gateway, duplicate
# routes, intermittent egress blackouts. The guard's two pure functions are
# extracted and DRIVEN (a shim ip serves canned route tables, the same seam as
# the shim id), and then the WHOLE script is driven end to end under shims:
# the refusal paths must exit 1 having touched nothing (the incus/root shims
# log every call, and the log must not exist), the converge path must still
# run, and BOX_SUBNET must plumb through to every derived value.
# ---------------------------------------------------------------------------
cat > "$SHIMDIR/ip" <<'SHIM'
#!/usr/bin/env bash
# Fake `ip`: canned tables for the #80 guard and signature — just the reads
# setup-host and doctor make. Specific patterns first: case takes the first hit.
case "$*" in
  "-4 -o addr show dev boxnet") printf '%s\n' "${FAKE_IP4_BOXNET:-}" ;;
  "-4 route show default")      printf '%s\n' "${FAKE_IP4_DEFAULT:-}" ;;
  "-4 route show")              printf '%s\n' "${FAKE_IP4_ROUTES:-}" ;;
  "-4 -o addr show")            printf '%s\n' "${FAKE_IP4_ADDRS:-}" ;;
esac
exit 0
SHIM
chmod +x "$SHIMDIR/ip"

# The route tables, verbatim from issue #80's capture (the poisoned guest) and
# from the states around it.
D_INBOX='default via 10.88.0.1 dev enp5s0 proto dhcp src 10.88.0.202 metric 1024'
D_LAN='default via 192.168.1.1 dev eno1 proto dhcp metric 100'
A_GUEST='2: enp5s0    inet 10.88.0.202/24 metric 1024 brd 10.88.0.255 scope global dynamic enp5s0'
A_HOSTSTACK='2: eno1    inet 192.168.1.50/24 brd 192.168.1.255 scope global dynamic eno1
5: boxnet    inet 10.88.0.1/24 scope global boxnet'
A_FOREIGN='2: eno1    inet 192.168.1.50/24 brd 192.168.1.255 scope global dynamic eno1
3: virbr7    inet 10.88.0.7/24 brd 10.88.0.255 scope global virbr7'

SUBFN="$(mktemp)"
awk '/^valid_subnet\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$SUBFN"
check "valid_subnet: extracted from setup-host.sh (guards the awk)" 0 "return 1" cat "$SUBFN"
check "valid_subnet: the extracted function is valid bash" 0 "" bash -n "$SUBFN"
vsub() { bash -c ". '$SUBFN'; valid_subnet \"\$1\"" _ "$1"; }
check "valid_subnet: the default is valid"                 0 "" vsub 10.88.0.0/24
check "valid_subnet: the documented escape hatch is valid" 0 "" vsub 10.89.0.0/24
check "valid_subnet: any a.b.c.0/24 is valid"              0 "" vsub 192.168.7.0/24
check "valid_subnet: not-a-/24 is refused"                 1 "" vsub 10.88.0.0/16
check "valid_subnet: a nonzero host octet is refused"      1 "" vsub 10.88.0.5/24
check "valid_subnet: an octet past 255 is refused"         1 "" vsub 300.88.0.0/24
check "valid_subnet: a bare address is refused"            1 "" vsub 10.88.0.0
check "valid_subnet: garbage is refused"                   1 "" vsub banana
check "valid_subnet: an empty value is refused"            1 "" vsub ""
rm -f "$SUBFN"

CLMFN="$(mktemp)"
awk '/^subnet_claimant\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$CLMFN"
check "subnet_claimant: extracted from setup-host.sh (guards the awk)" 0 "DEFAULT GATEWAY" cat "$CLMFN"
check "subnet_claimant: the extracted function is valid bash" 0 "" bash -n "$CLMFN"
claim() { # claim <subnet> <default-route> <addrs>
  FAKE_IP4_DEFAULT="$2" FAKE_IP4_ADDRS="$3" PATH="$SHIMDIR:$PATH" \
    bash -c ". '$CLMFN'; subnet_claimant \"\$1\"" _ "$1"
}
check "claimant: the default gateway inside the target is the smoking gun" \
  0 "DEFAULT GATEWAY" claim 10.88.0.0/24 "$D_INBOX" "$A_GUEST"
check "claimant: a foreign interface inside the target is named" \
  0 "virbr7" claim 10.88.0.0/24 "$D_LAN" "$A_FOREIGN"
check "claimant: boxnet's own prior claim is the converge path — CLEAN" \
  1 "" claim 10.88.0.0/24 "$D_LAN" "$A_HOSTSTACK"
check "claimant: a free subnet is clean" \
  1 "" claim 10.89.0.0/24 "$D_LAN" "$A_HOSTSTACK"
check "claimant: 10.8.0.0/24 does not prefix-match 10.88.x (the dot terminates)" \
  1 "" claim 10.8.0.0/24 "$D_INBOX" "$A_GUEST"
rm -f "$CLMFN"

# --- choose_subnet: the four-case decision, driven case by case -------------
# 1 explicit pin: honored or refused, never overridden. 2 no pin + bridge:
# converge to the bridge (the bridge IS the pin) — the scan never runs with a
# bridge present. 3 no pin, no bridge, default free: default. 4 default
# claimed: scan 10.89…10.127, first free wins, loudly; refuse when all claimed.
PICKFN="$(mktemp)"
awk '/^(valid_subnet|subnet_claimant|choose_subnet)\(\) \{/,/^\}/' \
  "$ROOT/host/setup-host.sh" > "$PICKFN"
check "choose_subnet: extracted with its helpers (guards the awk)" 0 "auto-picked" cat "$PICKFN"
check "choose_subnet: subnet_claimant came along" 0 "DEFAULT GATEWAY" cat "$PICKFN"
check "choose_subnet: the extracted functions are valid bash" 0 "" bash -n "$PICKFN"
pick() { # pick <pin> <default-route> <addrs> [boxnet-addr]
  FAKE_IP4_DEFAULT="$2" FAKE_IP4_ADDRS="$3" FAKE_IP4_BOXNET="${4:-}" PATH="$SHIMDIR:$PATH" \
    bash -c ". '$PICKFN'; choose_subnet \"\$1\"" _ "$1"
}
pickout()   { pick "$@" 2>/dev/null; }          # stdout only: the choice itself
pickquiet() { [ -z "$(pick "$@" 2>&1 >/dev/null)" ]; }  # stderr must be EMPTY
picknoscan(){ ! pick "$@" 2>&1 | grep -qF auto-picked; }

# The bridge lines and the both-claimed / all-claimed address tables.
B_88='5: boxnet    inet 10.88.0.1/24 scope global boxnet'
B_89='5: boxnet    inet 10.89.0.1/24 scope global boxnet'
A_TWOCLAIM="$A_GUEST
3: virbr7    inet 10.89.0.7/24 brd 10.89.0.255 scope global virbr7"
A_ALLCLAIM="$(for b in $(seq 88 127); do
  printf '%d: virbr%d    inet 10.%d.0.7/24 brd 10.%d.0.255 scope global virbr%d\n' \
    "$((b - 85))" "$((b - 87))" "$b" "$b" "$((b - 87))"
done)"

# Case 1 — the pin. Refusals identical in spirit to the pre-autopick gate.
check "pick: pinned + gw-in-subnet REFUSES, names issue #80" \
  1 "issue #80" pick 10.88.0.0/24 "$D_INBOX" "$A_GUEST"
check "pick: pinned + foreign interface REFUSES, names it" \
  1 "virbr7" pick 10.88.0.0/24 "$D_LAN" "$A_FOREIGN"
check "pick: a pinned refusal still names BOX_SUBNET" \
  1 "BOX_SUBNET" pick 10.88.0.0/24 "$D_INBOX" "$A_GUEST"
check "pick: pinned against a disagreeing bridge REFUSES (never re-addresses)" \
  1 "never re-addresses" pick 10.88.0.0/24 "$D_LAN" "$A_HOSTSTACK" "$B_89"
check "pick: a garbage pin is refused by name" \
  1 "not a sane subnet" pick banana "$D_LAN" "$A_HOSTSTACK"
check "pick: a pin that clears the gate is used verbatim" \
  0 "10.89.0.0/24" pickout 10.89.0.0/24 "$D_INBOX" "$A_GUEST"
check "pick: ...silently — a pin is the operator talking, not us" \
  0 "" pickquiet 10.89.0.0/24 "$D_INBOX" "$A_GUEST"

# Case 2 — no pin, a bridge: converge to ITS subnet. No refusal, no scan —
# even when the default is claimed (THIS machine: nested stack, uplink on
# 10.88, bridge remapped to 10.89 — the #80 workaround host, bare re-run).
check "pick: bridge present converges to the bridge's own subnet" \
  0 "10.89.0.0/24" pickout "" "$D_INBOX" "$A_GUEST
$B_89" "$B_89"
check "pick: ...announcing the convergence (an off-default bridge is worth a line)" \
  0 "converging" pick "" "$D_INBOX" "$A_GUEST
$B_89" "$B_89"
check "pick: ...and the scan never ran (case 2 precedes case 4)" \
  0 "" picknoscan "" "$D_INBOX" "$A_GUEST
$B_89" "$B_89"
check "pick: bridge on the DEFAULT subnet converges silently (plain re-run)" \
  0 "" pickquiet "" "$D_LAN" "$A_HOSTSTACK" "$B_88"
check "pick: ...to the default" \
  0 "10.88.0.0/24" pickout "" "$D_LAN" "$A_HOSTSTACK" "$B_88"
# The poisoned state (#80 verbatim: bridge AND uplink both on 10.88) must not
# converge — rebuilding there re-arms the blackouts. Refuse, name the fix.
check "pick: a bridge on a FOREIGN-claimed subnet refuses (the poisoned state)" \
  1 "poisoned" pick "" "$D_INBOX" "$A_GUEST
$B_88" "$B_88"
check "pick: ...naming the bridge move as the fix" \
  1 "ipv4.address" pick "" "$D_INBOX" "$A_GUEST
$B_88" "$B_88"

# Case 3 — no pin, no bridge, default free: the default, silently.
check "pick: a free default host gets 10.88.0.0/24" \
  0 "10.88.0.0/24" pickout "" "$D_LAN" ""
check "pick: ...with no announcement" 0 "" pickquiet "" "$D_LAN" ""

# Case 4 — no pin, no bridge, default claimed: the nested case. First free
# candidate wins, the announcement names the claimant and the pin.
check "pick: default claimed by the gateway auto-picks 10.89.0.0/24" \
  0 "10.89.0.0/24" pickout "" "$D_INBOX" "$A_GUEST"
check "pick: ...saying so loudly" \
  0 "auto-picked 10.89.0.0/24" pick "" "$D_INBOX" "$A_GUEST"
check "pick: ...naming WHY (the machine's own gateway = inside a box)" \
  0 "DEFAULT GATEWAY" pick "" "$D_INBOX" "$A_GUEST"
check "pick: ...and how to pin it for scripts" \
  0 "BOX_SUBNET=10.89.0.0/24" pick "" "$D_INBOX" "$A_GUEST"
check "pick: default AND 10.89 claimed skips to 10.90.0.0/24" \
  0 "10.90.0.0/24" pickout "" "$D_INBOX" "$A_TWOCLAIM"
check "pick: every candidate claimed → the old refusal" \
  1 "refusing to build boxnet" pick "" "$D_LAN" "$A_ALLCLAIM"
check "pick: ...naming the end of the scan range" \
  1 "10.127.0.0/24" pick "" "$D_LAN" "$A_ALLCLAIM"
check "pick: ...and BOX_SUBNET as the way out" \
  1 "BOX_SUBNET" pick "" "$D_LAN" "$A_ALLCLAIM"
rm -f "$PICKFN"

# --- the whole script, driven: refuse-before-mutation, converge, plumb-through
SETUPSHIM="$(mktemp -d)"
cat > "$SETUPSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
[ -z "${LABLOG:-}" ] || echo "${INCUS_REMOTE:-} ${INCUS_PROJECT:-}" >> "$LABLOG"
. "$DISK_STUB"
# Fake incus for the driven setup-host: records every call (and, for the
# stdin verbs, the stdin) to $FAKE_INCUS_LOG, answers the existence probes
# from FAKE_HAVE_*, and never goes near a daemon.
[ -n "${FAKE_INCUS_LOG:-}" ] && printf 'incus %s\n' "$*" >> "$FAKE_INCUS_LOG"
case "$*" in
  *"admin init --preseed"*|*"profile edit"*)
    said="$(cat)"; [ -z "${FAKE_INCUS_LOG:-}" ] || sed 's/^/  | /' <<<"$said" >> "$FAKE_INCUS_LOG" ;;
esac
proj=default
if [ "${1:-}" = --project ]; then proj="$2"; shift 2; fi
case "$*" in
  "info local:")                  [ "${FAKE_INCUS_VERSION:-7.0.2}" != none ] && [ ! -e "${FAKE_HELD:-/nonexistent}" ] && [ ! -e "${FAKE_DEAF:-/nonexistent}" ] || exit 1
                                  printf 'environment:\n  server: incus\n  server_version: %s\n' "${FAKE_INCUS_VERSION:-7.0.2}" ;;
  "storage show default")         [ -n "${FAKE_HAVE_STORAGE:-}" ] || exit 1 ;;
  # The live pool's placement (#180): FAKE_POOL_SOURCE unset answers the way a
  # pool whose source was never recorded does — an empty line, not a refusal.
  "storage get default source")   printf '%s\n' "${FAKE_POOL_SOURCE:-}" ;;
  # ...and the source Incus was HANDED, which for a block device is not the one
  # above: btrfs formats the device and overwrites 'source' with the new
  # filesystem's UUID. Unset answers as a 'dir' pool does — this key absent.
  "storage get default volatile.initial_source")
                                  printf '%s\n' "${FAKE_POOL_INITIAL_SOURCE:-}" ;;
  *"admin init --preseed"*)       [ -z "${FAKE_PRESEED_FAIL:-}" ] || [[ "$said" != *storage_pools* ]] || exit 1 ;;
  # 'show' answers with the network's yaml, which is where used_by lives — the
  # read that decides whether ipv4.address may be converged at all (#227). An
  # existence probe that wants no body just leaves FAKE_BOXNET_SHOW unset.
  "network show boxnet")          [ -n "${FAKE_HAVE_BOXNET:-}" ]  || exit 1
                                  printf '%s\n' "${FAKE_BOXNET_SHOW:-}" ;;
  "network get boxnet ipv4.address") printf '%s\n' "${FAKE_BOXNET_IPV4:-}" ;;
  "network get boxnet raw.dnsmasq") printf '%s\n' "${FAKE_BOXNET_DNS:-}" ;;
  "profile edit box-profile")
    if [ -n "${FAKE_BUSY:-}" ] && [ ! -e "$FAKE_BUSY" ]; then
      : > "$FAKE_BUSY"; echo 'Error: Instance is busy running a "stop" operation' >&2; exit 1
    fi ;;
  "profile show box-profile")         [ -n "${FAKE_HAVE_PROFILE:-}" ] || exit 1 ;;
esac
exit 0
SHIM
cat > "$SETUPSHIM/root" <<'SHIM'
#!/usr/bin/env bash
# What root would do: logs to $FAKE_ROOT_LOG and does nothing — the driven
# setup-host must never mutate the machine running this suite.
case "$*" in
  "systemctl is-enabled "*) exit 1 ;;
  "systemctl is-active --quiet box-uninstall") [ -n "${FAKE_UNINSTALL:-}" ]; exit ;;
esac
[ -n "${FAKE_ROOT_LOG:-}" ] && printf '%s\n' "$*" >> "$FAKE_ROOT_LOG"
[ -z "${FAKE_ROOT_FAIL:-}" ] || case "$*" in *"$FAKE_ROOT_FAIL"*) exit 1 ;; esac
case "$*" in
  # FAKE_FLUSHED names a file that stands for "Incus's nft rules are gone", which only
  # a restart of Incus mends (#312); FAKE_HELD one for "box's rules did not load, so
  # Incus is down", which a restart of box's firewall mends (#327).
  "nft list chain inet incus pstrt.boxnet") echo "$PATH:" > "${FAKE_PATH_LOG:-/dev/null}"; [ ! -e "${FAKE_FLUSHED:-/nonexistent}" ] || exit 1 ;;
  "systemctl restart box-firewall.service") /usr/bin/rm -f "${FAKE_HELD:-/nonexistent}" ;;
  "ufw status") [ -z "${FAKE_UFW_ON:-}" ] || echo "Status: active" ;;
  "stat -L -c %s %b "*) echo "${FAKE_POOL_FILE:-0 0}" ;;
  "stat -L -c %s "*) echo "${FAKE_POOL_FILE:-0 0}" | cut -d' ' -f1 ;;
  "systemctl restart incus.socket incus.service") /usr/bin/rm -f "${FAKE_DEAF:-/nonexistent}" ;;
  "systemctl restart incus") [ -n "${FAKE_RACE_LOST:-}" ] || /usr/bin/rm -f "${FAKE_FLUSHED:-/nonexistent}" ;;
esac
exit 0
SHIM
cat > "$SETUPSHIM/lsblk" <<'SHIM'
#!/usr/bin/env bash
# Fake lsblk: what filesystem UUID does the requested path hold RIGHT NOW
# (#180, panel round 3)? FAKE_DEV_UUID answers for the device named in
# FAKE_DEV_UUID_FOR (default /dev/sdb); every other path, and an unset
# FAKE_DEV_UUID, exit non-zero with no output — the way lsblk answers for a
# path that is not a block device. Without this shim the matcher could not be
# contradicted, which is how the class it guards survived two rounds.
[ -n "${FAKE_INCUS_LOG:-}" ] && printf 'lsblk %s\n' "$*" >> "$FAKE_INCUS_LOG"
dev="${*: -1}"
[ -n "${FAKE_DEV_UUID:-}" ] || exit 32
[ "$dev" = "${FAKE_DEV_UUID_FOR:-/dev/sdb}" ] || exit 32
printf '%s\n' "$FAKE_DEV_UUID"
SHIM
cp "$DISK_DF" "$SETUPSHIM/df"
chmod +x "$SETUPSHIM/incus" "$SETUPSHIM/root" "$SETUPSHIM/lsblk"
SETUPCMDS=(install rm usermod nft systemctl apt-get apt-mark box-firewall stat fallocate btrfs); root_cmds "$SETUPSHIM" "${SETUPCMDS[@]}"
echo accounts-done > "$SETUPSHIM/record"   # a host that has its record
export BOX_VAR="$SETUPSHIM/var" BOX_RUN="$SETUPSHIM"

runsetup() { # runsetup [VAR=val ...] — the real setup-host, under shims
  env FAKE_UID=0 FAKE_GROUPS="users incus-admin" SUDO_USER= BOX_HOST_RECORD="$SETUPSHIM/record" \
      PATH="$SETUPSHIM:$SHIMDIR:$PATH" "$@" bash "$ROOT/host/setup-host.sh"
}

W80="$(mktemp -d)"
READY=(FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET='5: boxnet    inet 10.88.0.1/24 scope global boxnet'
       FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1)
check "setup-host: says that the one who ran it was added to the group, by name (#331)" 0 "added ann to incus-admin" \
  runsetup "${READY[@]}" SUDO_USER=ann FAKE_GROUPS=users FAKE_ROOT_LOG="$W80/ann.log"
check "setup-host: ...really, and never root (#331)" 0 "usermod -aG incus-admin ann" grep '^usermod' "$W80/ann.log"
for u in "SUDO_USER=" "SUDO_USER=root"; do
  check "setup-host: root by itself completes (#331): $u" 0 "Host ready" runsetup "${READY[@]}" $u FAKE_GROUPS=root FAKE_ROOT_LOG="$W80/$u.log"
  check "setup-host: ...and gets no group (#331): $u" 1 "" grep '^usermod' "$W80/$u.log"
done
# Refusal 1: an EXPLICIT pin on the subnet the default gateway sits inside —
# the inside of a box, and the operator said 10.88 out loud. A pin is never
# silently overridden, so this refuses exactly as it did pre-autopick.
check "setup-host: a pinned gw-claimed subnet REFUSES and names issue #80" 1 "issue #80" \
  runsetup BOX_SUBNET=10.88.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W80/g1.log" FAKE_ROOT_LOG="$W80/s1.log"
check "setup-host: ...naming BOX_SUBNET as the way out" 1 "BOX_SUBNET" \
  runsetup BOX_SUBNET=10.88.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: the refusal made NO incus call (refuse precedes mutation)" 1 "" \
  test -e "$W80/g1.log"
check "setup-host: the refusal changed nothing either" 1 "" \
  test -e "$W80/s1.log"
# Refusal 2: a pin on a subnet a foreign interface owns an address inside.
check "setup-host: a pinned foreign-claimed subnet REFUSES" 1 "virbr7" \
  runsetup BOX_SUBNET=10.88.0.0/24 FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_FOREIGN"
# Refusal 3: garbage BOX_SUBNET dies at the gate.
check "setup-host: a garbage BOX_SUBNET is refused by name" 1 "not a sane subnet" \
  runsetup BOX_SUBNET=banana
check "setup-host: a /16 BOX_SUBNET is refused" 1 "not a sane subnet" \
  runsetup BOX_SUBNET=10.88.0.0/16
# Refusal 4: an existing bridge on ANOTHER subnet is never re-addressed.
check "setup-host: a bridge on another subnet refuses (converge, don't re-address)" \
  1 "never re-addresses" \
  runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" \
           FAKE_IP4_BOXNET='5: boxnet    inet 10.89.0.1/24 scope global boxnet' \
           BOX_SUBNET=10.88.0.0/24
# The legitimate re-run: boxnet itself owns the subnet — setup-host converges.
check "setup-host: a prior boxnet claiming the subnet CONVERGES (no false positive)" \
  0 "Host ready" \
  runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" \
           FAKE_IP4_BOXNET='5: boxnet    inet 10.88.0.1/24 scope global boxnet' \
           FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1
# BOX_SUBNET plumbs through: a fresh build on 10.89.0.0/24 must derive EVERY
# value from it — the bridge address, and the drill's and doctor's reads of that.
check "setup-host: BOX_SUBNET drives a fresh build to completion" 0 "Host ready" \
  runsetup BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W80/g2.log" FAKE_ROOT_LOG="$W80/s2.log"
check "setup-host: ...the bridge derives from BOX_SUBNET" 0 "" \
  grep -qxF '  |     ipv4.address: 10.89.0.1/24' "$W80/g2.log"
# The nested case with ZERO flags — #80's tables, no pin, no bridge: the
# auto-pick must land the whole build on 10.89, announced, and every derived
# value must follow the pick, not the default.
check "setup-host: nested with no flags auto-picks and completes" 0 "Host ready" \
  runsetup FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W80/g3.log" FAKE_ROOT_LOG="$W80/s3.log"
check "setup-host: ...announcing the auto-pick" 0 "auto-picked 10.89.0.0/24" \
  runsetup FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...the bridge follows the pick" 0 "" \
  grep -qxF '  |     ipv4.address: 10.89.0.1/24' "$W80/g3.log"
# Each write of the network restarts its DNS service, and can meet #314.
boxnet_writes() { grep -cE '^  \| - name: boxnet|network (set|create|edit) boxnet' "$1"; }
check "setup-host: ...in one write of boxnet, whatever it holds (#330)" 0 "1" boxnet_writes "$W80/g3.log"

# --- network_set: the old dnsmasq still holds the address (#314) ------------
NSDIR="$(mktemp -d)"
cat > "$NSDIR/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
echo "$*" >> "$NSLOG"
[ "$(wc -l < "$NSLOG")" -gt "${FAKE_REFUSE:-0}" ] || { echo "Error: ${FAKE_REASON:-The DNS and DHCP service exited prematurely: exit status 2 (\"dnsmasq: fallo al crear socket de escucha para 10.88.0.1: La dirección ya se está usando\")}" >&2; exit 1; }
SHIM
printf '#!/bin/sh\nexit 0\n' > "$NSDIR/sleep"; chmod +x "$NSDIR/incus" "$NSDIR/sleep"
nset() {   # nset [VAR=val ...]
  : > "$NSDIR/log"
  # shellcheck disable=SC2016  # expands in the child shell, by design
  env PATH="$NSDIR:$PATH" NSLOG="$NSDIR/log" "$@" \
    bash -c 'set -euo pipefail; . "$1"; network_set boxnet dns.mode=none a="b c"; echo SET' _ "$ROOT/host/network-set.sh" 2>&1
}
nset_calls() { wc -l < "$NSDIR/log" | tr -d ' '; }
check "network_set: a DNS service that did not start is tried again, in any language (#314)" 0 "SET" nset FAKE_REFUSE=2
check "network_set: ...until it goes through (#314)" 0 "3" nset_calls
check "network_set: ...with the same arguments (#314)" 0 "3" grep -cxF 'network set boxnet dns.mode=none a=b c' "$NSDIR/log"
check "network_set: it gives up, with Incus's reason (#314)" 1 "fallo al crear socket" nset FAKE_REFUSE=99
check "network_set: ...after five tries (#314)" 0 "5" nset_calls
check "network_set: ...and says what is missing until it succeeds (#314)" 1 "NAT rules may be missing" nset FAKE_REFUSE=99
check "network_set: any other error fails at once (#314)" 1 "Unsupported" nset FAKE_REFUSE=99 FAKE_REASON=Unsupported
check "network_set: ...after one try (#314)" 0 "1" nset_calls
nset_other() { nset FAKE_REFUSE=99 FAKE_REASON=Unsupported | grep -q "may be missing"; }
check "network_set: ...and says nothing of the rules, which it did not touch (#314)" 1 "" nset_other
# shellcheck disable=SC2016  # expands in the child shell, by design
ntry() { : > "$NSDIR/log"; env PATH="$NSDIR:$PATH" NSLOG="$NSDIR/log" FAKE_REFUSE=1 \
  bash -c '. "$1"; network_input="a: 1"; f() { incus preseed && cat; }; network_try boxnet f >&2; g() { [ "$(cat)" = "a: 1" ]; }; network_try boxnet g && echo SAME' _ "$ROOT/host/network-set.sh" 2>&1; }
check "network_try: each try gets the same input (#330)" 0 "SAME" ntry
check "network_try: ...and a preseed is tried again as a set is (#314)" 0 "2" nset_calls
rm -rf "$NSDIR"
# EVERY such call: a line that runs 'incus network set' itself, and is neither
# the helper nor a hint printed for a reader, is one that can still fail so.
# shellcheck disable=SC2016  # expands in the child shell
check "network_set: setup-host and doctor call nothing else (#314)" 1 "" bash -c '
  grep -nE "incus network set" "$1/host/setup-host.sh" "$1/drill/doctor.sh" \
    | grep -vE ":[0-9]+:( *#| *(echo|inf|hold) )"' _ "$ROOT"
check "setup-host: nor does the preseed of boxnet go past it (#330)" 0 "network_try boxnet incus admin init --preseed" \
  grep -E '^[^#]*boxnet.*--preseed' "$ROOT/host/setup-host.sh"

# --- used_by_instances: is anything ATTACHED to the bridge? (#227) ----------
# The read that decides whether setup-host may converge ipv4.address, and
# whether doctor's --fix may. Pure text in, names out — the valid_subnet seam,
# driven against canned 'incus network show' output.
UBFN="$(mktemp)"
awk '/^used_by_instances\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$UBFN"
check "used_by_instances: extracted from setup-host.sh (guards the awk)" 0 "used_by" cat "$UBFN"
check "used_by_instances: the extracted function is valid bash" 0 "" bash -n "$UBFN"
# doctor.sh carries the same function, as it carries yaml_scalar. The two
# scripts ship and run independently, so the copies are diffed rather than
# trusted — a drift here makes the two tools disagree about whether a bridge
# may be renumbered, which is the one question they must not disagree on.
UBFN2="$(mktemp)"
awk '/^used_by_instances\(\) \{/,/^\}/' "$ROOT/drill/doctor.sh" > "$UBFN2"
check "used_by_instances: doctor.sh carries it too" 0 "used_by" cat "$UBFN2"
check "used_by_instances: the two copies are byte-identical" 0 "" cmp -s "$UBFN" "$UBFN2"
rm -f "$UBFN2"

ub()          { bash -c ". '$UBFN'; used_by_instances \"\$1\"" _ "$1"; }
ubempty()     { [ -z "$(ub "$1")" ]; }
ubis()        { [ "$(ub "$1")" = "$2" ]; }
ubcount()     { [ "$(ub "$1" | wc -l)" -eq "$2" ]; }
ubnoprofile() { ! ub "$1" | grep -q box-profile; }

# The measured 2026-08-27 shape: three profile entries, no instance. The
# restricted tier's per-user profile copies are why the bridge cannot simply be
# deleted and rebuilt — and they are NOT instances, so they do not block a
# converge.
UB_PROFILES='config:
  ipv4.address: 10.88.0.1/24
name: boxnet
used_by:
  - /1.0/profiles/box-profile
  - /1.0/profiles/box-profile?project=user-1000
  - /1.0/profiles/box-profile?project=user-1001
managed: true'
UB_ATTACHED='name: boxnet
used_by:
  - /1.0/instances/work
  - /1.0/profiles/box-profile
  - /1.0/instances/scratch?project=user-1000
managed: true'
check "used_by_instances: profiles alone are not an attachment" 0 "" ubempty "$UB_PROFILES"
check "used_by_instances: an empty list is not an attachment" 0 "" ubempty 'name: boxnet
used_by: []
managed: true'
check "used_by_instances: no used_by key at all is not an attachment" 0 "" \
  ubempty 'name: boxnet
managed: true'
check "used_by_instances: nothing at all in is nothing out" 0 "" ubempty ""
check "used_by_instances: an attached instance is named" 0 "work" ub "$UB_ATTACHED"
check "used_by_instances: ...project-qualified where Incus qualifies it" 0 \
  "scratch (project user-1000)" ub "$UB_ATTACHED"
check "used_by_instances: ...and the profile beside them is not reported as one" 0 "" \
  ubnoprofile "$UB_ATTACHED"
check "used_by_instances: ...two instances in, two lines out" 0 "" ubcount "$UB_ATTACHED" 2
# A list that ENDS is a list that ends: a later top-level key with its own
# entries must not read as more of used_by.
check "used_by_instances: a later list does not leak into the answer" 0 "" ubis 'used_by:
  - /1.0/instances/work
locations:
  - /1.0/instances/not-a-user' work
rm -f "$UBFN"

# --- boxnet's contract keys are CONVERGED, not written once (#227) ----------
# The create arguments used to be the only place the keys were ever written, so a drifted bridge was detected by every
# tool here and repaired by none. Driven through the same shims as the #80
# cases above: an existing bridge must come out at contract.
W227="$(mktemp -d)"
# Nothing attached: every key converges, and the bridge is not re-created.
check "setup-host: an existing boxnet is converged, not left alone" 0 "Host ready" \
  runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$B_88" \
           FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           FAKE_BOXNET_SHOW="$UB_PROFILES" FAKE_INCUS_LOG="$W227/drift.log"
boxnet_keys() { awk '/^  \| - name: boxnet/ { p = 1 } !/^  \|/ { p = 0 } p' "$1" | sed 's/^  | //'; }
BOXNET_REST="    ipv4.nat: \"true\"
    ipv6.address: none
    dns.mode: none
    raw.dnsmasq: |-
      no-resolv
      dhcp-ignore-names
      no-hosts
      no-ident
      server=1.1.1.1
      server=8.8.8.8"
check "setup-host: ...every key of the contract, in one preseed (#33, #227, #330)" 0 "" test "$(boxnet_keys "$W227/drift.log")" = "- name: boxnet
  type: bridge
  config:
    ipv4.address: 10.88.0.1/24
$BOXNET_REST"
if python3 -c 'import yaml' 2>/dev/null; then
  boxnet_dns() { boxnet_keys "$1" | python3 -c 'import sys, yaml; print(repr(yaml.safe_load(sys.stdin)[0]["config"]["raw.dnsmasq"]))'; }
  runsetup FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_IP4_BOXNET="$B_88" BOX_DNS="9.9.9.9 1.0.0.1" FAKE_INCUS_LOG="$W227/dns.log" >/dev/null 2>&1
  check "setup-host: ...with the servers of BOX_DNS, as YAML has them (#33)" 0 "'no-resolv\ndhcp-ignore-names\nno-hosts\nno-ident\nserver=9.9.9.9\nserver=1.0.0.1'" boxnet_dns "$W227/dns.log"
fi
# The next run keeps them (#355).
keepsdns() { rm -f "$W227/keep.log"; runsetup FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_IP4_BOXNET="$B_88" FAKE_BOXNET_DNS="${FAKE_BOXNET_DNS-$'no-resolv\nserver=9.9.9.9\nserver=/lan/10.0.0.1'}" FAKE_INCUS_LOG="$W227/keep.log" "$@"; }
kept_dns() { boxnet_keys "$W227/keep.log" | sed -n 's/^ *server=//p' | paste -sd' '; }
check "setup-host: without BOX_DNS boxnet keeps its DNS servers, and that is said (#355)" 0 "keeps its DNS servers: 9.9.9.9 /lan/10.0.0.1" keepsdns
check "setup-host: ...really (#355)" 0 "" test "$(kept_dns)" = "9.9.9.9 /lan/10.0.0.1"
keepsdns BOX_DNS="1.1.1.1 8.8.8.8" >/dev/null 2>&1
check "setup-host: ...and BOX_DNS goes back to the defaults (#355)" 0 "" test "$(kept_dns)" = "1.1.1.1 8.8.8.8"
check "help setup-host: says how (#355)" 0 'BOX_DNS="1.1.1.1 8.8.8.8" box setup-host' "$BOX" help setup-host
check "setup-host: ...saying so, with the value it replaced" 0 "converges <unset> -> 10.88.0.1/24" \
  runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$B_88" \
           FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           FAKE_BOXNET_SHOW="$UB_PROFILES"

# Idempotence: the second run hands Incus the same preseed, which changes nothing.
runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$B_88" \
         FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
         FAKE_BOXNET_SHOW="$UB_ATTACHED" FAKE_BOXNET_IPV4=10.88.0.1/24 \
         FAKE_INCUS_LOG="$W227/again.log" >"$W227/again.out" 2>&1
check "setup-host: a second run asks for the same network (idempotence)" 0 "" \
  test "$(boxnet_keys "$W227/again.log")" = "$(boxnet_keys "$W227/drift.log")"
check "setup-host: ...and says nothing about its address" 1 "" grep -F 'ipv4.address' "$W227/again.out"

# Attached: the renumber is refused, out loud, and the run still succeeds. A
# tool that silently renumbers a running fleet is worse than one that will not.
RUNATT=(runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$B_88"
        FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1
        FAKE_BOXNET_SHOW="$UB_ATTACHED")
check "setup-host: a drifted ipv4.address with boxes attached still exits 0" 0 "Host ready" \
  "${RUNATT[@]}" FAKE_INCUS_LOG="$W227/att.log"
check "setup-host: ...having left the address out, and set the other keys anyway" 0 "" test "$(boxnet_keys "$W227/att.log")" = "- name: boxnet
  type: bridge
  config:
    # ipv4.address: left as it is
$BOXNET_REST"
check "setup-host: ...naming the drift" 0 "boxnet's ipv4.address is <unset>" "${RUNATT[@]}"
check "setup-host: ...naming what is attached" 0 "work" "${RUNATT[@]}"
check "setup-host: ...including the one in another project" 0 "scratch (project user-1000)" \
  "${RUNATT[@]}"
check "setup-host: ...and the exact command that converges it once they are down" 0 \
  "incus network set boxnet ipv4.address=10.88.0.1/24" "${RUNATT[@]}"
check "setup-host: ...restated at the end, where it has not scrolled away" 0 \
  "is still <unset>" "${RUNATT[@]}"

# A 'show' that answers nothing is not an empty used_by list: the safe reply to
# "may I renumber?" under ignorance is no, and it is said out loud.
RUNBLIND=(runsetup FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$B_88"
          FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1)
check "setup-host: an unreadable 'network show' does not read as 'nothing attached'" 0 \
  "what is attached to the bridge is unknown" "${RUNBLIND[@]}" FAKE_INCUS_LOG="$W227/blind.log"
check "setup-host: ...so the address is left alone" 1 "" \
  grep -qF ' ipv4.address: 10' "$W227/blind.log"
check "setup-host: ...and the run still completes" 0 "Host ready" "${RUNBLIND[@]}"

# --- a complete run ----------------------------------------------------------
W313="$(mktemp -d)"
check "setup-host: completes (#313)" 0 "Host ready" runsetup "${READY[@]}" FAKE_ROOT_LOG="$W313/done" FAKE_INCUS_LOG="$W313/done.incus"
check "setup-host: loads the firewall again, as the package tells nobody when it did not load (#332)" 0 "" grep -qxF "systemctl restart box-firewall.service" "$W313/done"
check "setup-host: brings no package and no unit (#332)" 1 "" grep -E '^apt|^systemctl (enable|daemon).*box-|/etc/(systemd|apt)' "$W313/done"
# While this is there the package refuses to go.
check "setup-host: leaves the mark that box's package looks at (#332)" 0 "" grep -qxF "install -D -m 644 /dev/null $BOX_VAR/lib/box/stack" "$W313/done"
in_order() {   # in_order <log> <line...>: they stand there in this order, the first of each
  local f="$1" at last=0 l; shift
  for l; do at="$(grep -nm1 -- "$l" "$f" | cut -d: -f1)"; [ "${at:-0}" -gt "$last" ] || { echo "not in order: $l (${at:-missing})"; return 1; }; last="$at"; done
}
check "setup-host: loads the firewall before it asks Incus for anything (#327)" 0 "" \
  in_order "$W313/done" 'systemctl restart box-firewall.service' 'systemctl enable --now incus-user.socket'
: > "$W313/held"
check "setup-host: brings back an Incus that box's firewall held (#327)" 0 "Host ready" \
  runsetup "${READY[@]}" FAKE_HELD="$W313/held" FAKE_ROOT_LOG="$W313/heldlog"
for v in 6.0.4 7.1 none; do
  check "setup-host: refuses a server that is not 7.0: $v (#317)" 1 "box needs an Incus 7.0 server" runsetup "${READY[@]}" FAKE_INCUS_VERSION="$v" FAKE_INCUS_LOG="$W313/old"
  check "setup-host: ...before it writes to it: $v (#317)" 1 "" grep -E 'preseed|edit|set' "$W313/old"
done
touch "$W313/deaf"
check "setup-host: an Incus that does not answer is restarted once (#332)" 0 "Host ready" runsetup "${READY[@]}" FAKE_DEAF="$W313/deaf" FAKE_ROOT_LOG="$W313/deaf.log"
check "setup-host: ...its socket too, which an older one left deaf (#332)" 0 "1" grep -c '^systemctl restart incus.socket incus.service$' "$W313/deaf.log"
two_setups() { : > "$W313/two"; (flock 9; sleep 1; echo first >> "$W313/two") 9>"$SETUPSHIM/box-setup.lock" & sleep 0.3
  runsetup "${READY[@]}" >/dev/null 2>&1; echo second >> "$W313/two"; wait; paste -sd' ' "$W313/two"; }
check "setup-host: a second one at the same time waits for the first (#332)" 0 "first second" two_setups
check "setup-host: does not begin beside an uninstall (#332)" 1 "is at work on this host" runsetup "${READY[@]}" FAKE_UNINSTALL=1 FAKE_ROOT_LOG="$W313/un"
check "setup-host: ...and changes nothing (#332)" 1 "" test -e "$W313/un"
check "setup-host: takes 7.0 as Incus writes a bare one (#317)" 0 "incus: server 7.0" runsetup "${READY[@]}" FAKE_INCUS_VERSION='"7.0"'
check "setup-host: a host that install.sh did not set up is told that there is no record (#321)" 0 "does not work here" \
  runsetup "${READY[@]}" BOX_HOST_RECORD="$W313/norecord"
check "setup-host: ...and gets none (#321)" 1 "" test -e "$W313/norecord"
# UFW gets its two rules once, whether it is on or off (#330).
mkdir "$W313/ufw"; ln -s "$SETUPSHIM/root" "$W313/ufw/root"; root_cmds "$W313/ufw" ufw
withufw() { runsetup "${READY[@]}" "$@" PATH="$SETUPSHIM:$SHIMDIR:$W313/ufw:$PATH"; }
check "setup-host: a host with UFW completes (#330)" 0 "Host ready" withufw FAKE_ROOT_LOG="$W313/ufwlog"
check "setup-host: ...with two rules in it, without an address (#80, #330)" 0 \
  "ufw prepend allow in on boxnet comment box,ufw route allow in on boxnet comment box" \
  paste -sd, <(grep "^ufw " "$W313/ufwlog")
check "setup-host: a UFW that is off and refuses them is said (#330)" 0 "UFW did not take box's two rules" withufw FAKE_ROOT_FAIL="ufw route"
check "setup-host: ...and one that is active ends it (#330)" 1 "UFW did not take box's two rules" withufw FAKE_ROOT_FAIL="ufw route" FAKE_UFW_ON=1
check "setup-host: gives a Docker that runs box's rules at once (#330)" 0 "" grep -qxF "box-firewall --docker" "$W313/done"
check "setup-host: with another default remote, sets up this host (#312)" 0 "" here_only runsetup "${READY[@]}"
check "setup-host: waits for a box that is busy when it updates box-profile (#318)" 0 "Host ready" \
  runsetup "${READY[@]}" FAKE_BUSY="$W313/busy" FAKE_INCUS_LOG="$W313/busylog"
check "setup-host: ...with a second try (#318)" 0 "2" grep -c 'profile edit box-profile' "$W313/busylog"
check "setup-host: makes no ACL, and no rule by hand (#330)" 1 "" grep -E ' acl |security\.acls|nft (-f|add|insert)' "$W313/done" "$W313/done.incus"
: > "$W313/flushed"
check "setup-host: Incus's nft rules gone from under boxnet are repaired (#312)" 0 "restarting it to load them again" \
  runsetup "${READY[@]}" FAKE_FLUSHED="$W313/flushed" FAKE_ROOT_LOG="$W313/flush"
check "setup-host: ...by one restart of Incus (#312)" 0 "1" grep -cxF 'systemctl restart incus' "$W313/flush"
runsetup "${READY[@]}" FAKE_PATH_LOG="$W313/path" PATH="$SETUPSHIM:$SHIMDIR:$NOSUDO" >/dev/null 2>&1
check "setup-host: ...found also from a PATH without sbin (#312)" 0 "" grep -q ':/usr/sbin:' "$W313/path"
nft_race() { : > "$W313/flushed"; runsetup "${READY[@]}" FAKE_FLUSHED="$W313/flushed" FAKE_RACE_LOST=1 FAKE_INCUS_LOG="$W313/race"; }
check "setup-host: ...and a boxnet that does not come up with it ends the run, with what to do (#314)" 1 "Wait for that, then run: box setup-host" nft_race
check "setup-host: ...before the network is touched (#314)" 1 "" grep -q 'preseed' "$W313/race"
rm -f "$W313/flushed"
check "setup-host: ...and none where they are there (#312)" 1 "" grep -q 'restart incus' "$W313/done"
nofw() { runsetup "${READY[@]}" FAKE_ROOT_FAIL="systemctl restart box-firewall"; }
check "setup-host: a firewall that could not be applied is a failure (#313)" 1 "the host firewall could not be applied" nofw
notready() { local o; o="$(nofw 2>&1)"; ! grep -q "Host ready" <<<"$o"; }
check "setup-host: ...and the host is not called ready (#313)" 0 "" notready
rm -rf "$W313"

# What host setup writes down for 'box uninstall --everything' (#321). What was there
# before apt brought Incus is in the record by then: see test/release.sh.
REC="$(mktemp -d)"
recsetup() { rm -f "$REC/log"; runsetup BOX_HOST_RECORD="$REC/record" FAKE_IP4_DEFAULT="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_ROOT_LOG="$REC/log" "$@"; }
printf '%s\n' 'format 1' 'package incus' accounts-done > "$REC/record"
check "setup-host: goes through with a record (#321)" 0 "Host ready" recsetup SUDO_USER=ann FAKE_GROUPS=users
for k in 'package incus' 'incus-init pool' 'incus-init profile' 'enabled incus-user.socket' 'group ann incus-admin'; do
  check "setup-host: ...that has: $k (#321)" 0 "" grep -qx "$k" "$REC/record"
done
cp "$REC/record" "$REC/first"
recsetup > /dev/null; check "setup-host: ...a second run changes nothing in it (#321)" 0 "" cmp "$REC/first" "$REC/record"
printf '%s\n' 'format 1' incus-was-here > "$REC/record"; recsetup FAKE_HAVE_STORAGE=1 > /dev/null
check "setup-host: the pool of an Incus that was there is not box's (#321)" 1 "" grep incus-init "$REC/record"
rm -rf "$REC"

W317="$(mktemp -d)"
SYSD="$ROOT/deb/usr/lib/systemd/system"
# The guard for running boxes, driven: the stop command of the drop-in.
stops() { local d="$W317/stop"; mkdir -p "$d"
  printf '#!/bin/sh\necho %s\n' "$1" > "$d/systemctl"; printf '#!/bin/sh\necho SHUTDOWN\n' > "$d/shutdown"; chmod +x "$d"/*
  PATH="$d:$PATH" sh -c "$(sed -n "s/^ExecStop=\/bin\/sh -c '\(.*\)'\$/\1/p" "$SYSD/incus-startup.service.d/box.conf" | sed "s#/usr/libexec/incus/#$d/#")"; }
for st in running degraded starting; do
  check "incus-startup: an update on a host that is $st leaves the boxes up (#317)" 1 "" grep -q SHUTDOWN <(stops $st)
done
for st in stopping maintenance ""; do
  check "incus-startup: a host that is '${st:-unknown}' shuts its boxes down (#317)" 0 "SHUTDOWN" stops "$st"
done
check "incus-startup: ...and it replaces Debian's own command (#317)" 0 "" grep -qxF 'ExecStop=' "$SYSD/incus-startup.service.d/box.conf"
# 'box updates' and the service that runs the same script, driven (#323).
U="$W317/updates"; mkdir "$U"
cat > "$U/systemctl" <<'SHIM'
#!/bin/sh
echo "systemctl $*" >> "$U/log"
case "$*" in
  is-enabled*) echo "${ENABLED:-enabled}" ;;
  is-active*) echo "${ACTIVE:-active}" ;;
  *" SubState "*) echo "${SUBSTATE:-dead}" ;;
  *" Result "*) echo "${RESULT:-success}" ;;
  *" NextElapse"*) echo "Tue 2026-12-29 05:12:00 UTC" ;;
  "show -P MainPID incus.service") echo 6161 ;;
  *" ActiveState box-updates-now.service") echo "${BYHAND:-inactive}" ;;
esac
SHIM
# Runs what it is given, into the file that it is given, as the unit would.
cat > "$U/systemd-run" <<'SHIM'
#!/usr/bin/env bash
echo "systemd-run $*" >> "$U/log"
while [ "$1" != bash ]; do case "$1" in StandardOutput=append:*) out="${1#*:}" ;; esac; shift; done
exec "$@" >> "$out" 2>&1
SHIM
# The host has 7.0.2-1; apt has $NEW, if anything.
# shellcheck disable=SC2016  # expands in the stubs
HANGS='case "${HANG:+$*}" in ?*) case " $* " in *"$HANG"*) echo $$ > "$U/hung"; exec /bin/sleep 30 ;; esac ;; esac'
# shellcheck disable=SC2016
{ printf '#!/bin/sh\necho "apt-get $*" >> "$U/log"\n%s\n' "$HANGS"; cat <<'SHIM'
case "$*" in
  *" update") exit "${UPDATE:-0}" ;;
  *" -s "*) [ -z "${NEW:-}" ] || printf 'Inst incus-base [7.0.2-1] (9 x [amd64])\nInst incus [7.0.2-1] (%s Debian:13 [amd64])\nConf incus (%s x)\n' "$NEW" "$NEW" ;;
  *" --download-only "*) exit "${DOWNLOAD:-0}" ;;
  *) [ -z "${SLOW:-}" ] || { kill -TERM "$PPID"; sleep 0.3; }
     [ "${INSTALL:-0}" = 0 ] || exit "$INSTALL"; echo "$NEW" > "$U/version"; echo installed >> "$U/log" ;;
esac
SHIM
} > "$U/apt-get"
# shellcheck disable=SC2016  # expands in the stubs
{
printf '#!/bin/sh\ncat "$U/version"\n' > "$U/dpkg-query"
printf '#!/bin/sh\necho "sleep $*" >> "$U/log"\n[ -z "${SHORT:-}" ] || rm -f "$U/ops"\n[ -z "${MOVES:-}" ] || sed -i "s/\\*:2/*:22/" "$U/ss.out"\n' > "$U/sleep"
printf '#!/bin/sh\n[ "$*" != "-o pid=,args= --ppid 6161" ] || cat "$U/ps.out" 2>/dev/null\n' > "$U/ps"
printf '#!/bin/sh\ncat "$U/ss.out" 2>/dev/null\n' > "$U/ss"
printf '#!/bin/sh\necho "incus $*" >> "$U/log"\n[ -z "${MUTE:-}" ] || exit 1\ncat "$U/ops" 2>/dev/null || echo "[]"\n' > "$U/incus"
printf '#!/bin/sh\necho "sudo $*" >> "$U/log"\n' > "$U/sudo"
printf '#!/bin/sh\necho "${FAKE_UID:-0}"\n' > "$U/id"
}
chmod +x "$U"/*
fresh323() { rm -f "$U/ops" "$U/state"; echo 7.0.2-1 > "$U/version"; : > "$U/log"; }
upd() { local v=(); while [[ "${1:-}" == *=* ]]; do v+=("$1"); shift; done; : > "$U/log"
  env U="$U" BOX_RUN="$U" BOX_PROC="$U/proc" BOX_INCUS_RUN="$U/incus-run" BOX_UPDATE_STATE="$U/state" PATH="$U:$PATH" "${v[@]}" bash "$BOX" updates "$@" 2>&1; }
op() {   # op <description> <status> <instance> [<word of the command>], as Incus 7.0.2 prints it
  printf -- '- id: ed147255\n  class: websocket\n  description: %s\n  status: %s\n  status_code: 103\n  resources:\n    instances:\n      - /1.0/instances/%s\n  metadata:\n    command:\n      - bash\n      - %s\n  may_cancel: true\n  err: ""\n' "$1" "$2" "$3" "${4:--l}"; }
did() { grep -qx installed "$U/log"; }
kept() { ! did; }

# The nightly count (#340).
fresh323; mkdir -p "$U/sys/u/qgroups" "$U/pools/p"; echo p > "$U/sys/u/label"; echo 1 > "$U/sys/u/qgroups/inconsistent"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\necho "btrfs $*" >> "$U/log"\n%s\n' "$HANGS" > "$U/btrfs"; chmod +x "$U/btrfs"
upd BOX_BTRFS_SYS="$U/sys" BOX_POOLS="$U/pools" now >/dev/null
check "updates: a pool where btrfs lost count is counted anew, once what is deleted is gone (#340)" 0 "" \
  test "$(grep '^btrfs' "$U/log" | paste -sd' ')" = "btrfs subvolume sync $U/pools/p btrfs quota rescan -w $U/pools/p"
# A stop comes in the middle of each of these: it ends at once, and with it what it ran (#355).
stop_during() {   # stop_during <what hangs>
  : > "$U/log"; rm -f "$U/hung"; mkfifo "$U/hung"
  env U="$U" HANG="$1" NEW=7.0.3-1 BOX_RUN="$U" BOX_UPDATE_STATE="$U/state" BOX_BTRFS_SYS="$U/sys" BOX_POOLS="$U/pools" PATH="$U:$PATH" timeout 40 bash "$ROOT/host/box-incus-update.sh" install >/dev/null 2>&1 & local main=$! child s=$SECONDS
  read -r child < "$U/hung" || true; kill -TERM "$(pgrep -P "$main")"; wait "$main"; echo "rc $?"
  [ $((SECONDS - s)) -lt 15 ] || echo late
  for _ in 1 2 3 4 5; do kill -0 "$child" 2>/dev/null || break; /bin/sleep 0.2; done
  ! kill -0 "$child" 2>/dev/null || echo "still runs"; sed -n 's/^last [0-9]* //p' "$U/state"; }
for k in "subvolume sync" "quota rescan" " update" "--download-only"; do
  check "updates: a stop ends at once what is no install yet: $k (#355)" 0 "" test "$(stop_during "$k")" = "rc 143
stopped before an install"
done
fresh323
# shellcheck disable=SC2016
check "updates: the count has a time limit (#355)" 0 "" grep -q 'timeout 1800 btrfs quota rescan' "$ROOT/host/box-incus-update.sh"
echo 0 > "$U/sys/u/qgroups/inconsistent"; upd BOX_BTRFS_SYS="$U/sys" BOX_POOLS="$U/pools" now >/dev/null
check "updates: ...and no other (#340)" 1 "" grep '^btrfs' "$U/log"
fresh323; check "updates: 'now' does the work in a unit of its own, so that a lost ssh session ends nothing (#332)" 0 "is installed" upd NEW=7.0.3-1 now
for o in --wait --unit=box-updates-now.service "KillMode=process" "TimeoutStopSec=900" "/host/box-incus-update.sh install\$"; do
  check "updates: ...with $o (#332)" 0 "" grep -qE -- "^systemd-run .*$o" "$U/log"
done
check "updates: ...and dpkg's output goes to a file, not to the caller (#332)" 0 "" grep -qE 'StandardOutput=append:[^ ]*/box-updates\.[^ ]+ .*StandardError=append:[^ ]*/box-updates' "$U/log"
fresh323; check "updates: one 'now' at a time (#332)" 1 "is running already" upd NEW=7.0.3-1 BYHAND=active now
check "updates: ...and nothing is installed (#332)" 0 "" kept

fresh323; check "updates: nothing new (#323)" 0 "Incus 7.0.2-1 is the newest build" upd now
check "updates: ...is remembered (#323)" 0 "nothing new" upd
check "updates: ...and no session is asked for (#323)" 1 "" grep -q '^incus' <(upd now; cat "$U/log")
fresh323; check "updates: a new build is installed when no session is open (#323)" 0 "Incus 7.0.3-1 is installed" upd NEW=7.0.3-1 now
check "updates: ...only Incus, and nothing is removed (#317)" 0 "" grep -qE 'install -y --no-remove --only-upgrade incus$' "$U/log"
order() { grep -oE ' update$|--download-only|operation list local: --all-projects|^installed$' "$U/log" | uniq | paste -sd' ' | xargs; }
check "updates: ...downloaded first, then the look, then the install (#323)" 0 \
  "update --download-only operation list local: --all-projects installed operation list local: --all-projects" order
check "updates: ...and an earlier failure is over (#323)" 0 "" grep -q 'systemctl reset-failed box-incus-update.service' "$U/log"
check "updates: ...and it is remembered (#323)" 0 "installed 7.0.3-1" upd
for o in "Executing command" "Showing console"; do for st in Running Pending; do
  fresh323; op "$o" $st 'ci?project=user-1001' > "$U/ops"
  check "updates: a session makes a build wait: $o, $st (#323)" 3 "ci (project user-1001)" upd NEW=7.0.3-1 now
  check "updates: ...really (#323)" 0 "" kept
done; done
check "updates: ...which is no failure (#323)" 1 "" grep -q problem <(upd)
check "updates: ...and shows as a build that waits (#323)" 0 "waiting:  7.0.3-1, since 20" upd
check "updates: --force installs all the same (#323)" 0 "is installed" upd NEW=7.0.3-1 now --force
check "updates: ...without asking who is there (#323)" 0 "1" grep -c '^incus' "$U/log"
check "updates: ...and nothing waits any more (#323)" 1 "" grep -q waiting <(upd)
fresh323; { op "Executing command" Running web; op "Executing command" Running 'ci?project=lab'; op "Executing command" Running web; } > "$U/ops"
check "updates: every box with a session is named, once (#323)" 0 "ci (project lab) web" bash -c 'grep "^  " | xargs' < <(upd NEW=7.0.3-1 now)
fresh323; { op "Executing command" Success web; op "Snapshotting instance" Running web $'|-\n        x\n        description: Executing command\n        status: Running'; } > "$U/ops"
check "updates: a task makes it wait too, and its words are no session (#350)" 3 "  web: Snapshotting instance" upd NEW=7.0.3-1 now
for o in "Backing up instance" "Restoring backup" "Creating instance"; do
  fresh323; op "$o" Running 'ci?project=lab' | sed 's/websocket/task/' > "$U/ops"
  check "updates: ...$o (#350)" 3 "ci (project lab): $o" upd NEW=7.0.3-1 now
  check "updates: ...really (#350)" 0 "" kept
done
fresh323; op "Downloading image" Running x | sed 's/websocket/task/; /resources:/,/instances\/x/d' > "$U/ops"
check "updates: ...also one of no box (#350)" 3 "  Downloading image" upd NEW=7.0.3-1 now
fresh323; { op "Backing up instance" Success web; op "Executing command" Success web; op "Executing token" Running web | sed 's/websocket/token/'; } > "$U/ops"
check "updates: what has ended, and a token that waits to be used, are none (#323, #350)" 0 "is installed" upd NEW=7.0.3-1 now
fresh323; op "Executing command" Running web > "$U/ops"
check "updates: a short call of box's own does not cost a night (#323)" 0 "is installed" upd NEW=7.0.3-1 SHORT=1 now
# File copies, which Incus has no operation for (#355). As ps and ss print them of Incus 7.0.2.
copying() {   # copying <pid of the box> | vm <local port> <pid of the owner> [<state>]
  if [ "$1" = vm ]; then printf 'v_str %s 0 0 *:%s 2458646663:8443 users:(("incusd",pid=%s,fd=7))\n' "${4:-ESTAB}" "$2" "$3" >> "$U/ss.out"
  else echo "  13481 /usr/libexec/incus/incusd forkfile -- 3 4 5 $1" >> "$U/ps.out"; fi; }
mkdir -p "$U/proc/11451" "$U/proc/11452" "$U/incus-run/user-1001_vm1"
echo '0::/lxc.payload.c/init.scope' > "$U/proc/11451/cgroup"; echo '0::/lxc.payload.user-1001_ci/init.scope' > "$U/proc/11452/cgroup"
echo 'guest-cid = "2458646663"' > "$U/incus-run/user-1001_vm1/qemu.conf"
idle() { rm -f "$U/ps.out" "$U/ss.out"; printf '%s\n' '   6300 /usr/libexec/incus/incusd forkproxy -- 1 2' > "$U/ps.out"
  echo 'v_str LISTEN 0 0 2:2930274305 *:* users:(("incusd",pid=6161,fd=24))' > "$U/ss.out"; }
while IFS='|' read -r who what; do
  # shellcheck disable=SC2086  # words
  { fresh323; idle; copying $who; }
  check "updates: a copy of files makes a build wait: $what (#355)" 3 "  $what: a file copy" upd NEW=7.0.3-1 now
  check "updates: ...really: $what (#355)" 0 "" kept
done <<'E'
11451|c
11452|ci (project user-1001)
-1|a stopped box, or a volume
vm 2930274325 6161|vm1 (project user-1001)
E
for who in "vm 2930274305 6161" "vm 2930274325 77" "vm 2930274325 6161 CLOSING"; do
  # shellcheck disable=SC2086  # words
  { fresh323; idle; copying $who; }
  check "updates: ...not what a VM opened itself, another program's, or a closed one: $who (#355)" 0 "is installed" upd NEW=7.0.3-1 now
done
fresh323; idle; copying vm 2930274325 6161
check "updates: ...nor what short sessions in a VM leave, a new one at each look (#355)" 0 "is installed" upd NEW=7.0.3-1 MOVES=1 now
fresh323; idle; copying vm 2930274325 6161; op "Executing command" Running 'vm1?project=user-1001' > "$U/ops"
check "updates: ...and an open session in a VM is named as one alone (#355)" 1 "" grep "file copy" <(upd NEW=7.0.3-1 now)
rm -f "$U/ps.out" "$U/ss.out"
fresh323; check "updates: an Incus that does not answer is not 'no sessions' (#323)" 1 "does not say what runs" upd NEW=7.0.3-1 MUTE=1 now
check "updates: ...nothing is installed (#323)" 0 "" kept
check "updates: ...and that is a failure (#323)" 0 "problem: the last Incus update failed" upd
fresh323; check "updates: a source that fails is a failure (#317)" 100 "could not read every package source" upd UPDATE=100 NEW=7.0.3-1 now
check "updates: ...but Incus is updated all the same (#317)" 0 "" did
check "updates: ...and the problem named is the source, not Incus (#323)" 0 "could not read every package source: installed 7.0.3-1" upd
check "updates: ...once, though the unit failed too (#323)" 0 "1" grep -c '^problem' <(upd RESULT=exit-code)
fresh323; op "Executing command" Running web > "$U/ops"
check "updates: ...with a session open it waits like any other night (#323)" 3 "web" upd UPDATE=100 NEW=7.0.3-1 now
check "updates: ...and the source is still a problem (#323)" 0 "could not read every package source: Incus 7.0.3-1 waits" upd
for v in DOWNLOAD INSTALL; do
  fresh323; check "updates: an install that fails is a failure: $v (#317)" 100 "" upd $v=100 NEW=7.0.3-1 now
  check "updates: ...also after a boot, when systemd has forgotten it: $v (#323)" 0 "problem: the last Incus update failed" upd
done
fresh323; check "updates: a stop lets a running install finish (#323)" 0 "is installed" upd NEW=7.0.3-1 SLOW=1 now
wait323() { echo "waiting $(( $(date +%s) - $1 * 86400 - 60 )) 7.0.3-1" > "$U/state"; }
fresh323; wait323 6; check "updates: six days of waiting are no problem (#323)" 1 "" grep -q problem <(upd)
wait323 7; check "updates: seven are (#323)" 0 "problem: Incus 7.0.3-1 has waited 7 days" upd
op "Executing command" Running web > "$U/ops"; upd NEW=7.0.4-1 now >/dev/null
check "updates: ...and a newer build does not start them anew (#323)" 0 "problem: Incus 7.0.4-1 has waited 7 days" upd
check "updates: ...but off is a choice, and no problem (#323)" 1 "" grep -q problem <(upd ENABLED=disabled ACTIVE=inactive RESULT=exit-code)
check "updates: ...named as one (#323)" 0 "off, by choice" upd ENABLED=disabled ACTIVE=inactive
echo 7.0.4-1 > "$U/version"; check "updates: a build that came in another way does not wait (#323)" 1 "" grep -qE 'waiting|problem' <(upd)
fresh323; check "updates: off (#323)" 0 "Incus updates are off" upd off
check "updates: ...turns the timer off (#323)" 0 "" grep -qx 'systemctl disable --now box-incus-update.timer' "$U/log"
check "updates: ...and touches no running update (#323)" 1 "" grep -q 'systemctl stop' "$U/log"
upd SUBSTATE=auto-restart off >/dev/null; check "updates: ...but ends the retries of a failed one (#323)" 0 "" grep -qx 'systemctl stop box-incus-update.service' "$U/log"
check "updates: on (#323)" 0 "Incus updates are on" upd on
check "updates: ...turns the timer on (#323)" 0 "" grep -qx 'systemctl enable --now box-incus-update.timer' "$U/log"
for v in on off now; do
  check "updates: $v asks for root (#323)" 0 "" upd FAKE_UID=1000 $v
  check "updates: ...through sudo, with nothing done before: $v (#323)" 0 "sudo -- bash $ROOT/host/box-incus-update.sh $v" cat "$U/log"
  check "updates: $v on a host without the timer says to install box again (#323)" 1 "Install box again" upd ENABLED=not-found $v
done
upd FAKE_UID=1000 now --force >/dev/null; check "updates: ...--force goes along (#323)" 0 "now --force" cat "$U/log"
check "updates: anybody may look (#323)" 0 "updates:  on" upd FAKE_UID=1000 show
for a in "maybe" "on --force" "now --forse" "now now"; do
  # shellcheck disable=SC2086  # words
  check "updates: refuses '$a' (#323)" 2 "usage: box updates" upd $a
done
check "updates: the service runs the same script, and the same verb as 'now' (#323)" 0 "" grep -qx 'ExecStart=/usr/share/box/host/box-incus-update.sh install' "$SYSD/box-incus-update.service"
check "updates: ...and a night that waits is no failure to it (#323)" 0 "" grep -qx 'SuccessExitStatus=3' "$SYSD/box-incus-update.service"
check "updates: ...nor does a broken source mean tries without end (#323)" 0 "" grep -qx 'StartLimitBurst=4' "$SYSD/box-incus-update.service"
# shellcheck disable=SC2016  # expands in the child shell
check "pin: the five Incus packages, 7.0 only (#317)" 0 "" bash -c '
  grep -qxF "Package: incus incus-agent incus-base incus-client incus-extra" "$1" && grep -qxF "Pin: version 7.0.*" "$1" && grep -qxF "Pin-Priority: 990" "$1"' _ "$ROOT/deb/etc/apt/preferences.d/box-incus.pref"
rm -rf "$W317"

# --- Where the pool LIVES (#180) -------------------------------------------
# pool_block is pure — driver and source in, the preseed's storage block out —
# so it is extracted and driven, the valid_subnet seam. The unset case is
# compared BYTE-FOR-BYTE against the block that shipped before the knob
# existed: "the pool is byte-for-byte the pool created today" is the issue's
# own named regression, and a substring match would not prove it.
W180="$(mktemp -d)"
POOLFN="$(mktemp)"
awk '/^pool_block\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$POOLFN"
check "pool_block: extracted from setup-host.sh (guards the awk)" 0 "storage_pools" cat "$POOLFN"
check "pool_block: the extracted function is valid bash" 0 "" bash -n "$POOLFN"
pblock() { bash -c ". '$POOLFN'; pool_block \"\$1\" \"\$2\"" _ "$1" "${2:-}"; }
printf 'storage_pools:\n- name: default\n  driver: btrfs\n' > "$W180/pre180.yaml"
pblock btrfs "" > "$W180/unset.yaml"
check "pool_block: with no source, byte-for-byte the pre-#180 block" 0 "" \
  cmp -s "$W180/pre180.yaml" "$W180/unset.yaml"
check "pool_block: a source is emitted verbatim" 0 "    source: '/dev/sdb'" pblock btrfs /dev/sdb
check "pool_block: ...and the driver line is untouched beside it" 0 "  driver: btrfs" pblock btrfs /dev/sdb
# shellcheck disable=SC2016  # the $() runs in the inner bash, not this one
check "pool_block: ...in the config of the pool, where Incus takes it (#316)" 0 "" bash -c '
  . "'"$POOLFN"'"; [ "$(pool_block btrfs /dev/sdb | tail -2)" = "  config:"$'"'"'\n'"'"'"    source: '"'"'/dev/sdb'"'"'" ]'
# AC6: a dir pool is a DRIVER decision and placement is not — a host that
# cannot do btrfs still places its pool where it was told to.
check "pool_block: a dir pool carries the source too" 0 "    source: '/data/bulk/incus'" \
  pblock dir /data/bulk/incus
check "pool_block: ...and is still the dir driver" 0 "  driver: dir" pblock dir /data/bulk/incus

# "Verbatim" is a claim about the value INCUS PARSES, not about the bytes on
# the line, and a substring check cannot tell the two apart. A plain YAML
# scalar ends at ' #' — so '/data/bulk/a #archive', a legal directory name and
# a legal Incus source, used to reach the daemon as '/data/bulk/a' and the pool
# was built somewhere nobody named, silently: the very defect #180 exists to
# close, arriving through the front door (panel round 2).
#
# Held from both sides. First WITHOUT a parser, so a runner missing pyyaml
# still fails on the regression rather than skipping it: the emitted source
# must be a QUOTED scalar, which is exactly what makes the value survive.
# shellcheck disable=SC2016  # the $() runs in the inner bash, not this one
check "pool_block: the source is emitted as a QUOTED yaml scalar" 0 "" bash -c '
  . "'"$POOLFN"'"; [ "$(pool_block btrfs "/data/bulk/a #archive" | tail -1)" \
     = "    source: '"'"'/data/bulk/a #archive'"'"'" ]'
check "pool_block: ...so the comment marker is inside the quotes, not opening one" 0 "" bash -c '
  . "'"$POOLFN"'"; pool_block btrfs "/data/bulk/a #archive" | tail -1 | grep -qE "^    source: .*archive.$"'
# shellcheck disable=SC2016  # the $() runs in the inner bash, not this one
check "pool_block: a quote in the source is doubled, as yaml escapes it" 0 "" bash -c '
  . "'"$POOLFN"'"; [ "$(pool_block btrfs "/data/o'"'"'brien" | tail -1)" \
     = "    source: '"'"'/data/o'"'"''"'"'brien'"'"'" ]'
# What Incus takes, not what box meant to write (#316): it reads the preseed with
# UnmarshalStrict, so one field its structs do not have refuses the document.
# These are the structs' fields in Incus 6.0.4 (shared/api: InitPreseed,
# StoragePoolsPost, NetworksPost and ProfilesPost, each with its Put half).
PRESEED_OK="$W180/preseed-ok.py"
cat > "$PRESEED_OK" <<'PY'
import sys, yaml
FIELDS = {
    "storage_pools": {"name", "driver", "description", "config"},
    "networks": {"name", "type", "description", "config", "project"},
    "profiles": {"name", "description", "config", "devices", "project"},
}
TOP = set(FIELDS) | {"config", "storage_volumes", "projects", "cluster"}
doc = yaml.safe_load(sys.stdin)
bad = ["field %s not found in the preseed" % k for k in sorted(set(doc) - TOP)]
def strings(where, m):   # a Go map[string]string: scalars only
    for k, v in (m or {}).items():
        if isinstance(v, (dict, list)):
            bad.append("%s.%s is not a plain value" % (where, k))
for kind, fields in FIELDS.items():
    for item in doc.get(kind, []):
        bad += ["field %s not found in %s" % (k, kind) for k in sorted(set(item) - fields)]
        strings(kind + ".config", item.get("config"))
        for name, dev in (item.get("devices") or {}).items():
            strings("device " + name, dev)
if "storage_pools" not in doc:
    bad.append("no storage pool")
print("\n".join(bad) or "Incus takes it")
sys.exit(bool(bad))
PY
handed() {   # handed <incus-log> — the preseed as setup-host sent it, whole
  awk '/^incus admin init --preseed/ { f = 1; next } f && /^  \| / { sub(/^  \| /, ""); print; next } f { exit }' "$1"
}
incus_takes() { "$@" | python3 "$PRESEED_OK"; }
if [ "$HAVE_YAML" = 1 ]; then
  check "preseed: the judge refuses a source beside the driver, as Incus does (#316)" 1 "field source not found in storage_pools" \
    incus_takes printf 'storage_pools:\n- name: default\n  driver: btrfs\n  source: /dev/sdb\n'
  check "pool_block: Incus takes a pool with a source (#316)" 0 "Incus takes it" incus_takes pblock btrfs /dev/sdb
  check "pool_block: ...one on the dir driver (#316)" 0 "Incus takes it" incus_takes pblock dir /data/bulk/incus
  check "pool_block: ...and one without (#316)" 0 "Incus takes it" incus_takes pblock btrfs
else
  echo "skip: what Incus takes of the preseed (no python3+pyyaml here; CI has both)"
fi
# ...then WITH one, which is the assertion that actually means it: parse the
# block Incus is handed and compare the source it would read against the value
# the operator set. Every shape a plain scalar mangles, round-tripped.
if [ "$HAVE_YAML" = 1 ]; then
  roundtrip() { # roundtrip <value> — emitted, parsed, compared
    bash -c '. "'"$POOLFN"'"; pool_block btrfs "$1" > "$2"' _ "$1" "$W180/rt.yaml" \
      && python3 -c '
import sys, yaml
want = sys.argv[1]
got = yaml.safe_load(open(sys.argv[2]))["storage_pools"][0]["config"]["source"]
if got != want:
    print("parsed %r, wanted %r" % (got, want)); sys.exit(1)
' "$1" "$W180/rt.yaml"
  }
  check "pool_block: a source containing ' #' round-trips through a yaml parser" 0 "" \
    roundtrip '/data/bulk/a #archive'
  check "pool_block: ...and one containing a space" 0 "" roundtrip '/data/bulk/box pool'
  check "pool_block: ...and one containing a quote" 0 "" roundtrip "/data/o'brien/pool"
  check "pool_block: ...and one containing ': ', which used to break the preseed" 0 "" \
    roundtrip '/data/bulk/a: b'
  check "pool_block: ...and the documented block device, unchanged by any of it" 0 "" \
    roundtrip /dev/sdb
  # The preseed as a WHOLE still parses with the source quoted — the block is
  # spliced into a larger document, and a broken scalar there fails the run.
  check "pool_block: the block is well-formed yaml on its own" 0 "" bash -c '
    . "'"$POOLFN"'"; pool_block btrfs "/data/bulk/a #archive" > "'"$W180"'/whole.yaml"
    python3 -c "import sys, yaml; yaml.safe_load(open(sys.argv[1]))" "'"$W180"'/whole.yaml"'
else
  echo "skip: pool_block yaml round-trip (no python3+pyyaml here; CI has both)"
fi

# The other half of verbatim: reading one back. yaml_scalar is pure — a 'key:'
# line's value in, the value YAML means out — so it is extracted and driven
# like every other seam here. awk's $2 answered "/data/bulk/box" for a pool on
# "/data/bulk/box pool", which is a wrong answer that looks like a right one.
YSFN="$(mktemp)"
awk '/^yaml_scalar\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$YSFN"
awk '/^yaml_value\(\) \{/,/^\}/'  "$ROOT/host/setup-host.sh" >> "$YSFN"
check "yaml_scalar: extracted from setup-host.sh (guards the awk)" 0 "printf" cat "$YSFN"
check "yaml_scalar: the extracted functions are valid bash" 0 "" bash -n "$YSFN"
ys() { bash -c ". '$YSFN'; yaml_scalar \"\$1\"; echo" _ "$1"; }
yv() { bash -c ". '$YSFN'; yaml_value \"\$1\" \"\$2\"; echo" _ "$1" "$2"; }
check "yaml_scalar: a plain scalar is itself" 0 "/dev/sdb" ys " /dev/sdb"
check "yaml_scalar: a plain scalar keeps its spaces" 0 "/data/bulk/box pool" ys " /data/bulk/box pool"
check "yaml_scalar: a single-quoted scalar loses only its quotes" 0 "/data/bulk/a #archive" \
  ys " '/data/bulk/a #archive'"
check "yaml_scalar: a doubled quote inside one is a single quote" 0 "/data/o'brien" \
  ys " '/data/o''brien'"
check "yaml_scalar: a double-quoted scalar is unescaped too" 0 '/data/a"b' ys ' "/data/a\"b"'
# shellcheck disable=SC2016  # the $() runs in the inner bash, not this one
check "yaml_scalar: trailing whitespace is yaml's, not the value's" 0 "" bash -c '
  . "'"$YSFN"'"; [ "$(yaml_scalar "  /dev/sdb   ")" = "/dev/sdb" ]'
# The recorded-but-empty value every loop-backed pool carries, in both
# spellings: absence, not a source named '""'. One normalisation, every key.
# shellcheck disable=SC2016  # the $() runs in the inner bash, not this one
check "yaml_scalar: a bare pair of quotes is absence" 0 "" bash -c '
  . "'"$YSFN"'"; [ -z "$(yaml_scalar "\"\"")" ] && [ -z "$(yaml_scalar "'"''"'")" ]'
check "yaml_scalar: a lone quote is not a quoted scalar" 0 "'" ys "'"
check "yaml_value: reads the value past the first colon, whole" 0 "/data/bulk/a #archive" \
  yv source "config:
  source: '/data/bulk/a #archive'"
check "yaml_value: ...and a value containing a colon survives it" 0 "/data/a: b" \
  yv source "config:
  source: '/data/a: b'"
check "yaml_value: a key it cannot find reads as absent" 0 "" \
  yv volatile.initial_source "config:
  source: /dev/sdb"
check "yaml_value: the driver comes off the same read" 0 "btrfs" \
  yv driver "name: default
driver: btrfs"
rm -f "$YSFN"

# The re-run's match test, pure (requested, live, initial → exit status), and
# driven directly rather than only through the shim — because the shim is
# exactly what hid this. Handed a BLOCK DEVICE, Incus's btrfs driver records
# what it was given in volatile.initial_source, formats the device, and then
# overwrites 'source' with the new filesystem's UUID (lxc/incus@90429bf,
# driver_btrfs.go). So the live source of the DOCUMENTED form is a bare UUID
# forever after, and a match test reading only 'source' refuses every re-run of
# a pool it had just placed correctly.
# The identity probe itself, pure-ish: two tools, either of which answers, and
# NOTHING is not an answer. lsblk first because it needs no privilege — a
# non-root run must not be silently identity-blind — and blkid behind it
# because that is the read Incus itself does to fill 'source'. The fallback is
# driven here rather than only through the end-to-end shim, which uses the
# primary: an untested fallback is a fallback that works until it is needed.
UUIDFN="$(mktemp)"
awk '/^dev_fs_uuid\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$UUIDFN"
check "dev_fs_uuid: extracted from setup-host.sh (guards the awk)" 0 "lsblk" cat "$UUIDFN"
check "dev_fs_uuid: the extracted function is valid bash" 0 "" bash -n "$UUIDFN"
UUIDSHIM="$(mktemp -d)"
mkdir -p "$UUIDSHIM/both" "$UUIDSHIM/none"
cat > "$UUIDSHIM/both/lsblk" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_LSBLK_UUID:-}"
SHIM
cat > "$UUIDSHIM/both/blkid" <<'SHIM'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_BLKID_UUID:-}"
SHIM
cat > "$UUIDSHIM/driver" <<'SHIM'
#!/usr/bin/env bash
# dev_fs_uuid, run with no privilege escalation and a PATH holding only what
# the caller put there. Prints the answer and nothing else. PATH is set HERE
# rather than through env, so 'no tools at all' does not also mean 'no bash'.
PATH="$1"
. "$2"
dev_fs_uuid /dev/sdb
echo
SHIM
chmod +x "$UUIDSHIM/both/lsblk" "$UUIDSHIM/both/blkid" "$UUIDSHIM/driver"
devuuid() { # devuuid <PATH> [VAR=val ...] — dev_fs_uuid under a chosen PATH
  local p="$1"; shift
  env "$@" bash "$UUIDSHIM/driver" "$p" "$UUIDFN"
}
# The shim dir comes FIRST, so the shims win wherever a real lsblk or blkid
# also exists; the rest of PATH is there only so their '#!/usr/bin/env bash'
# can find a bash.
check "dev_fs_uuid: lsblk answers when it can, without any privilege" 0 "u-from-lsblk" \
  devuuid "$UUIDSHIM/both:/usr/bin:/bin" FAKE_LSBLK_UUID=u-from-lsblk FAKE_BLKID_UUID=u-from-blkid
check "dev_fs_uuid: ...and blkid answers when lsblk says nothing" 0 "u-from-blkid" \
  devuuid "$UUIDSHIM/both:/usr/bin:/bin" FAKE_LSBLK_UUID= FAKE_BLKID_UUID=u-from-blkid
check "dev_fs_uuid: with neither tool present the answer is NOTHING, not a guess" 0 "" \
  devuuid "$UUIDSHIM/none"
rm -rf "$UUIDSHIM"; rm -f "$UUIDFN"

PLACEDFN="$(mktemp)"
awk '/^pool_placed_at\(\) \{/,/^\}/' "$ROOT/host/setup-host.sh" > "$PLACEDFN"
check "pool_placed_at: extracted from setup-host.sh (guards the awk)" 0 "initial" cat "$PLACEDFN"
check "pool_placed_at: the extracted function is valid bash" 0 "" bash -n "$PLACEDFN"
placed() { bash -c ". '$PLACEDFN'; pool_placed_at \"\$1\" \"\$2\" \"\$3\" \"\$4\"" _ "$1" "${2:-}" "${3:-}" "${4:-}"; }
UUID=4ff9b8f1-6e6a-4d0f-9a3c-0d1f2e3a4b5c
UUID_B=0e1d2c3b-4a59-4687-b1a2-c3d4e5f60718
# The regression round 1 found: same device, same request, second run — the
# fourth argument being what /dev/sdb resolves to NOW, which on the honest
# re-run is the filesystem Incus wrote onto it.
check "pool_placed_at: a UUID live source MATCHES the device it was made from" \
  0 "" placed /dev/sdb "$UUID" /dev/sdb "$UUID"
check "pool_placed_at: ...and a DIFFERENT device still does not" \
  1 "" placed /dev/sdc "$UUID" /dev/sdb "$UUID"
# The regression round 3 found, and the reason the fourth argument exists: an
# initial source is a STRING RECORDED AT CREATION, not a claim about what that
# name points at today. Enumeration reuses /dev/sdb for another disk; the pool
# is still on the first one; the documented identical invocation used to say
# "already placed there" about a disk it is not on.
check "pool_placed_at: the device NAME moved — same string, different disk — refuses" \
  2 "" placed /dev/sdb "$UUID" /dev/sdb "$UUID_B"
check "pool_placed_at: ...and the same name still on the same disk re-runs clean" \
  0 "" placed /dev/sdb "$UUID" /dev/sdb "$UUID"
# Fail CLOSED where identity cannot be established at all: the device is gone,
# it is not a block device, or the host has neither lsblk nor blkid. Silence
# there would be the same silence one layer down.
check "pool_placed_at: a request whose identity cannot be read refuses" \
  2 "" placed /dev/sdb "$UUID" /dev/sdb ""
# ...and it is a distinct refusal from "placed somewhere else entirely",
# because they are distinct facts and the way out of each one differs.
check "pool_placed_at: that refusal is NOT the placed-elsewhere one" \
  1 "" placed /dev/sdb /var/lib/incus/disks/default.img "" ""
# Where Incus mangled nothing, identity is not consulted and nothing changes:
# live 'source' is the path itself, so the string IS the current fact. Every
# 'dir' pool and every mounted-path source lands here.
check "pool_placed_at: a path-shaped live source never needs a device identity" \
  0 "" placed /data/bulk/incus /var/lib/incus/x /data/bulk/incus ""
# The 'dir' driver sets no initial source and mangles nothing: the fall back to
# live 'source' is the only correct read there, not a courtesy for old pools.
check "pool_placed_at: with no initial source, live source decides" \
  0 "" placed /data/bulk/incus /data/bulk/incus ""
check "pool_placed_at: ...and decides against a pool placed elsewhere" \
  1 "" placed /dev/sdb /var/lib/incus/disks/default.img ""
check "pool_placed_at: the path shape, where Incus mangles nothing, matches on both" \
  0 "" placed /data/bulk/incus /data/bulk/incus /data/bulk/incus
# A trailing slash is not a mismatch — on either source.
check "pool_placed_at: a trailing slash on the request is not a mismatch" \
  0 "" placed /data/bulk/incus/ /data/bulk/incus ""
check "pool_placed_at: ...nor one on the initial source" \
  0 "" placed /data/bulk/incus /var/lib/incus/x /data/bulk/incus/
# Fail closed: nothing requested, or nothing known, is never a match.
check "pool_placed_at: an empty request never matches" 1 "" placed "" /dev/sdb /dev/sdb
check "pool_placed_at: a pool that reports nothing at all never matches" \
  1 "" placed /dev/sdb "" ""
# An initial source must not match ACROSS pools: it is read, not assumed.
check "pool_placed_at: a loop-backed pool does not match a requested device" \
  1 "" placed /dev/sdb /var/lib/incus/disks/default.img ""

# Driven, end to end under the shims. A fresh host that sets nothing must send
# a preseed with no source: key at all — anything else changes an upgraded
# host's pool.
check "setup-host: a fresh host with no BOX_STORAGE_SOURCE completes" 0 "Host ready" \
  runsetup BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W180/p1.log"
check "setup-host: ...and its preseed carries NO source: key" 1 "" \
  grep -qE '^  \| +source:' "$W180/p1.log"
check "setup-host: ...while the storage block is the one that always shipped" 0 "" \
  grep -qF '  | - name: default' "$W180/p1.log"
check "setup-host: a fresh host places the pool where BOX_STORAGE_SOURCE says" 0 "Host ready" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/p2.log"
check "setup-host: ...the preseed carrying it verbatim" 0 "" \
  grep -qF "  |     source: '/dev/sdb'" "$W180/p2.log"
# ...and the shape a plain scalar silently truncated, driven all the way to the
# preseed's stdin: the pool must be asked for at the path the operator typed,
# not at the prefix before its comment marker.
check "setup-host: a source containing ' #' reaches the preseed whole" 0 "Host ready" \
  runsetup "BOX_STORAGE_SOURCE=/data/bulk/a #archive" BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/p10.log"
check "setup-host: ...quoted, so yaml does not read the rest as a comment" 0 "" \
  grep -qF "  |     source: '/data/bulk/a #archive'" "$W180/p10.log"
if [ "$HAVE_YAML" = 1 ]; then
  check "setup-host: Incus takes the whole preseed, with a source (#316)" 0 "Incus takes it" incus_takes handed "$W180/p2.log"
  check "setup-host: ...and without (#316)" 0 "Incus takes it" incus_takes handed "$W180/p1.log"
  # The preseed as the daemon receives it: the shim logs every stdin verb's
  # input under its own call line with a '  | ' prefix, so take the block that
  # follows the preseed call, strip the prefix, and parse what Incus was handed.
  # shellcheck disable=SC2016  # $1/$2 are the inner bash's positional args
  check "setup-host: ...and the preseed Incus was handed parses to that source" 0 "" bash -c '
    awk "/^incus admin init --preseed/ { f = 1; next }
         f && /^  \\| / { sub(/^  \\| /, \"\"); print; next }
         f { exit }" "$1" > "$2"
    [ -s "$2" ] || { echo "no preseed block found in $1"; exit 1; }
    python3 -c "
import sys, yaml
got = yaml.safe_load(open(sys.argv[1]))[\"storage_pools\"][0][\"config\"][\"source\"]
want = \"/data/bulk/a #archive\"
if got != want:
    print(\"preseed carried %r, wanted %r\" % (got, want)); sys.exit(1)
" "$2"' _ "$W180/p10.log" "$W180/p10.yaml"
else
  echo "skip: setup-host preseed yaml parse (no python3+pyyaml here; CI has both)"
fi
# D3, the defect: the pool is created once, so a re-run cannot move it. It used
# to skip in silence; now it names both sources and dies.
check "setup-host: an existing pool placed ELSEWHERE refuses" 1 "already exists somewhere else" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/var/lib/incus/storage-pools/default \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W180/p3.log"
check "setup-host: ...naming the LIVE source" 1 "live:      /var/lib/incus/storage-pools/default" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/var/lib/incus/storage-pools/default \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...and the REQUESTED one" 1 "requested: /dev/sdb" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/var/lib/incus/storage-pools/default \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...pointing at the migration it is NOT (D4)" 1 "that is a migration, not a re-run" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/var/lib/incus/storage-pools/default \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...and the refusal never reached a preseed" 1 "" \
  grep -q 'admin init' "$W180/p3.log"
check "setup-host: ...nor the bridge it would have built after it" 1 "" \
  grep -q 'network create' "$W180/p3.log"
# The pool exists and IS where it was asked to be: an ordinary clean re-run.
check "setup-host: an existing pool that MATCHES re-runs clean" 0 "Host ready" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 FAKE_POOL_SOURCE=/dev/sdb \
           FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...saying the pool is already placed there" 0 "already placed there" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 FAKE_POOL_SOURCE=/dev/sdb \
           FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: a trailing slash is not a mismatch" 0 "Host ready" \
  runsetup BOX_STORAGE_SOURCE=/data/bulk/incus/ FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/data/bulk/incus FAKE_HAVE_BOXNET=1 \
           FAKE_HAVE_PROFILE=1 BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# The BLOCK-DEVICE re-run, end to end: the shape the docs recommend, on the
# second run. Incus reports the filesystem UUID it wrote onto /dev/sdb as the
# live source and keeps the device in volatile.initial_source, so this used to
# refuse to re-run against the pool it had itself just placed.
# FAKE_DEV_UUID is what /dev/sdb resolves to NOW: on the honest re-run that is
# the filesystem Incus wrote onto it, which is what makes the recorded initial
# source proof rather than a hopeful string (panel round 3). Overridable, so
# the moved-name and unreadable shapes drive the same path.
runblockdev() { # runblockdev <requested> [extra=val ...]
  local want="$1"; shift
  runsetup "BOX_STORAGE_SOURCE=$want" FAKE_HAVE_STORAGE=1 \
           "FAKE_POOL_SOURCE=$UUID" FAKE_POOL_INITIAL_SOURCE=/dev/sdb \
           "FAKE_DEV_UUID=$UUID" \
           FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" \
           FAKE_IP4_ADDRS="$A_GUEST" "$@"
}
check "setup-host: a block-device pool re-runs clean against the SAME device" \
  0 "Host ready" runblockdev /dev/sdb FAKE_INCUS_LOG="$W180/p8.log"
check "setup-host: ...saying the pool is already placed there" \
  0 "already placed there" runblockdev /dev/sdb
check "setup-host: ...naming the DEVICE the operator gave, not the UUID" \
  0 "source = /dev/sdb" runblockdev /dev/sdb
check "setup-host: ...with the UUID Incus records named beside it" \
  0 "Incus records it as '$UUID'" runblockdev /dev/sdb
check "setup-host: ...having actually asked for the initial source" 0 "" \
  grep -qF 'storage get default volatile.initial_source' "$W180/p8.log"
check "setup-host: ...and having actually PROBED the device's identity" 0 "" \
  grep -qF 'lsblk --nodeps -rno UUID -- /dev/sdb' "$W180/p8.log"
# The round-3 regression, end to end: the operator types the same command on
# the same host, and /dev/sdb is a different disk than the one the pool is on.
# 'already placed there' would be a lie with a success exit code.
check "setup-host: a block-device pool refuses when the NAME moved to another disk" \
  1 "does not name the disk the pool is on now" \
  runblockdev /dev/sdb "FAKE_DEV_UUID=$UUID_B" FAKE_INCUS_LOG="$W180/p11.log"
check "setup-host: ...naming the filesystem the pool actually is on" \
  1 "live:      $UUID" runblockdev /dev/sdb "FAKE_DEV_UUID=$UUID_B"
check "setup-host: ...and what that path holds instead" \
  1 "now holds: $UUID_B" runblockdev /dev/sdb "FAKE_DEV_UUID=$UUID_B"
check "setup-host: ...saying why a device name is not an identity" \
  1 "assigned in enumeration order" runblockdev /dev/sdb "FAKE_DEV_UUID=$UUID_B"
check "setup-host: ...and how to find the disk that does hold it" \
  1 "lsblk -o NAME,UUID" runblockdev /dev/sdb "FAKE_DEV_UUID=$UUID_B"
check "setup-host: ...that refusal reaching no preseed" 1 "" \
  grep -q 'admin init' "$W180/p11.log"
check "setup-host: ...nor the bridge it would have built after it" 1 "" \
  grep -q 'network create' "$W180/p11.log"
# Fail closed, not open: no device, not a block device, or no lsblk/blkid to
# ask. The old code called that a match; it is the absence of an answer.
check "setup-host: a device whose identity cannot be read refuses too" \
  1 "does not name the disk the pool is on now" \
  runblockdev /dev/sdb FAKE_DEV_UUID= FAKE_INCUS_LOG="$W180/p12.log"
check "setup-host: ...saying that is what happened, not that it mismatched" \
  1 "holds no filesystem this run could read" runblockdev /dev/sdb FAKE_DEV_UUID=
check "setup-host: ...and offering the unset way out" \
  1 "unset BOX_STORAGE_SOURCE" runblockdev /dev/sdb FAKE_DEV_UUID=
check "setup-host: ...that refusal reaching no preseed either" 1 "" \
  grep -q 'admin init' "$W180/p12.log"
# The path shapes are untouched by any of it: where live 'source' is a path,
# Incus mangled nothing, and no device identity is consulted or needed.
check "setup-host: a path-source re-run never probes a device identity" 0 "Host ready" \
  runsetup BOX_STORAGE_SOURCE=/data/bulk/incus FAKE_HAVE_STORAGE=1 \
           FAKE_POOL_SOURCE=/data/bulk/incus FAKE_POOL_INITIAL_SOURCE=/data/bulk/incus \
           FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# The FRESH run reports the same way, and this is the run where it matters
# most: the operator has just typed /dev/sdb, and btrfs has just written a
# filesystem UUID over 'source'. Answering with the UUID alone names no disk
# on the host — it was the last line still doing so.
check "setup-host: a fresh placed host reports the DEVICE, not the UUID it became" \
  0 "source = /dev/sdb" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb BOX_SUBNET=10.89.0.0/24 \
           "FAKE_POOL_SOURCE=$UUID" FAKE_POOL_INITIAL_SOURCE=/dev/sdb \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...with the UUID Incus wrote named beside it" \
  0 "Incus records it as '$UUID'" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb BOX_SUBNET=10.89.0.0/24 \
           "FAKE_POOL_SOURCE=$UUID" FAKE_POOL_INITIAL_SOURCE=/dev/sdb \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# ...and where Incus mangled nothing — every dir pool, every path source — it
# is the one line it always was, with no parenthetical to explain.
check "setup-host: a fresh path-source host reports that path plainly" \
  0 "source = /data/bulk/incus" \
  runsetup BOX_STORAGE_SOURCE=/data/bulk/incus BOX_SUBNET=10.89.0.0/24 \
           FAKE_POOL_SOURCE=/data/bulk/incus FAKE_IP4_DEFAULT="$D_INBOX" \
           FAKE_IP4_ADDRS="$A_GUEST"
# shellcheck disable=SC2016  # $PATH and $@ belong to the inner bash
check "setup-host: ...saying nothing about a UUID it does not have" 1 "" bash -c '
  runsetup() { env FAKE_UID=0 SUDO_USER= BOX_HOST_RECORD="$SETUPSHIM/record" FAKE_GROUPS="users incus-admin" \
      PATH="'"$SETUPSHIM:$SHIMDIR"':$PATH" "$@" bash "'"$ROOT"'/host/setup-host.sh"; }
  runsetup BOX_STORAGE_SOURCE=/data/bulk/incus BOX_SUBNET=10.89.0.0/24 \
           FAKE_POOL_SOURCE=/data/bulk/incus FAKE_IP4_DEFAULT="'"$D_INBOX"'" \
           FAKE_IP4_ADDRS="'"$A_GUEST"'" 2>&1 | grep -q "Incus records it as"'
check "setup-host: ...and it reached the rest of the run, not a refusal" 0 "" \
  grep -q 'network show boxnet' "$W180/p8.log"
# ...and it is a READ of that key, not an assumption: another device still
# refuses, and the refusal names the disk rather than only the UUID.
check "setup-host: a block-device pool still refuses a DIFFERENT device" \
  1 "already exists somewhere else" runblockdev /dev/sdc FAKE_INCUS_LOG="$W180/p9.log"
check "setup-host: ...naming the device it was made from" 1 "made from: /dev/sdb" \
  runblockdev /dev/sdc
check "setup-host: ...and saying why the live source is not a path" \
  1 "records the new filesystem's UUID" runblockdev /dev/sdc
check "setup-host: ...that refusal reaching no preseed either" 1 "" \
  grep -q 'admin init' "$W180/p9.log"
# Fail closed: a live pool whose source cannot be read cannot be proven to
# match, and proceeding would be the silence this whole change removes.
check "setup-host: an existing pool with no readable source refuses" 1 "reports NO source at all" \
  runsetup BOX_STORAGE_SOURCE=/dev/sdb FAKE_HAVE_STORAGE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# An unset variable on an existing pool is today's behaviour exactly: no read,
# no refusal, nothing said.
check "setup-host: with the variable unset an existing pool is not judged at all" 0 "Host ready" \
  runsetup FAKE_HAVE_STORAGE=1 FAKE_HAVE_BOXNET=1 FAKE_HAVE_PROFILE=1 \
           BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" \
           FAKE_INCUS_LOG="$W180/p4.log"
check "setup-host: ...not even reading the live source" 1 "" \
  grep -q 'storage get default volatile' "$W180/p4.log"
# --- the size of the pool (#340) ---
sized() { runsetup BOX_SUBNET=10.89.0.0/24 FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/sized.log" "$@"; }
check "setup-host: the pool is what the host can give (#340)" 0 "Host ready" sized
check "setup-host: ...free less the reserve (#340)" 0 'size: "375809638400"' cat "$W180/sized.log"
check "setup-host: ...mounted so that it keeps its space (#340)" 0 "btrfs.mount_options: user_subvol_rm_allowed,nodiscard" cat "$W180/sized.log"
check "setup-host: BOX_STORAGE_SIZE (#340)" 0 "Host ready" sized BOX_STORAGE_SIZE=60GiB
check "setup-host: ...is the pool's size (#340)" 0 'size: "64424509440"' cat "$W180/sized.log"
rm -f "$W180/sized.log"
check "setup-host: more than the host can give (#340)" 1 "You asked for 90GiB" sized BOX_STORAGE_SIZE=90GiB FAKE_HOST="200 100"
check "setup-host: ...is refused before anything is changed (#340)" 1 "" test -e "$W180/sized.log"
check "setup-host: a host with no room for a pool (#340)" 1 "Nothing was changed" sized FAKE_HOST="40 22"
mkdir -p "$W180/inc/disks"   # as Incus's package leaves it
check "setup-host: ...also with Incus there and no pool in it yet (#332)" 1 "Nothing was changed" sized FAKE_HOST="40 22" BOX_INCUS_DISKS="$W180/inc/disks"
check "setup-host: BOX_STORAGE_SIZE with BOX_STORAGE_SOURCE (#340)" 1 "so take one. Nothing was changed" sized BOX_STORAGE_SIZE=60GiB BOX_STORAGE_SOURCE=/dev/sdb
check "setup-host: a BOX_STORAGE_SIZE that is no size (#340)" 1 "must be a size such as 200GiB" sized BOX_STORAGE_SIZE=lots
check "setup-host: ...or for a pool that is there with another (#340)" 1 "is there already" sized BOX_STORAGE_SIZE=60GiB FAKE_HAVE_STORAGE=1
# The value dies at the gate, before anything is touched: a relative path would
# be resolved by the DAEMON, somewhere nobody named.
check "setup-host: a relative BOX_STORAGE_SOURCE is refused by name" 1 "must be an absolute path" \
  runsetup BOX_STORAGE_SOURCE=bulk/incus BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/p5.log"
check "setup-host: ...having made no incus call at all" 1 "" test -e "$W180/p5.log"
# The one shape quoting cannot carry: YAML FOLDS a line break inside a quoted
# scalar to a space, so '/data/a<newline>b' would reach the daemon as
# '/data/a b'. That is the #180 defect through a third door, and the gate
# refuses it rather than mangling it (panel round 3). This is not the gate
# second-guessing a placement Incus would accept — it is declining to transmit
# a value it would transmit WRONG.
check "setup-host: a newline in BOX_STORAGE_SOURCE is refused by name" 1 "control character" \
  runsetup "BOX_STORAGE_SOURCE=$(printf '/data/a\nb')" BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/p13.log"
check "setup-host: ...saying WHY, in terms of what yaml would do to it" \
  1 "folds a line break inside one to a space" \
  runsetup "BOX_STORAGE_SOURCE=$(printf '/data/a\nb')" BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
check "setup-host: ...and having made no incus call at all" 1 "" test -e "$W180/p13.log"
check "setup-host: a tab is the same class and refused the same way" 1 "control character" \
  runsetup "BOX_STORAGE_SOURCE=$(printf '/data/a\tb')" BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# ...and every shape that IS carried verbatim still passes the gate: the
# refusal is one class wide, not a general tightening of what a source may be.
check "setup-host: a space, a quote and a ' #' still pass the gate untouched" 0 "Host ready" \
  runsetup "BOX_STORAGE_SOURCE=/data/o'brien/a #archive b" BOX_SUBNET=10.89.0.0/24 \
           FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST"
# A pool that cannot be made ends the setup: a 'dir' pool holds no box to its size (#351).
preseed_fails() { runsetup FAKE_PRESEED_FAIL=1 BOX_SUBNET=10.89.0.0/24 \
  FAKE_IP4_DEFAULT="$D_INBOX" FAKE_IP4_ADDRS="$A_GUEST" FAKE_INCUS_LOG="$W180/$1.log" "${@:2}"; }
check "setup-host: a pool that Incus cannot make ends it (#351)" 1 "Incus could not make its storage pool and network, and says why above" preseed_fails p7
check "setup-host: ...so does one with BOX_STORAGE_SOURCE (#180)" 1 "could not make its storage pool" preseed_fails p6 BOX_STORAGE_SOURCE=/dev/sdb
check "setup-host: ...no other pool is made instead (#351)" 1 "" grep -q 'admin init --minimal' "$W180/p6.log" "$W180/p7.log"
rm -f "$POOLFN" "$PLACEDFN"
rm -rf "$W180"

# ---------------------------------------------------------------------------
rm -rf "$W80" "$SETUPSHIM"; unset BOX_OS_RELEASE

# The decision must be the FIRST effective act — before the firewall is
# loaded, the usermod, every call of Incus. Line order, fail-closed on either grep missing.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "setup-host: the subnet decision precedes the first mutation" 0 "" bash -c '
  guard="$(grep -n "^BOX_SUBNET=\"\$(choose_subnet " "'"$ROOT"'/host/setup-host.sh" | head -1 | cut -d: -f1)"
  mut="$(grep -n "^if ! systemctl restart box-firewall" "'"$ROOT"'/host/setup-host.sh" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] && [ -n "$mut" ] && [ "$guard" -lt "$mut" ]'
# The placement gate says "Nothing was changed" too, and that is only true
# above the first change. Held by line order, like the one
# above it.
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "setup-host: the placement gate precedes the first mutation too (#180)" 0 "" bash -c '
  guard="$(grep -n "^case \"\$BOX_STORAGE_SOURCE\" in" "'"$ROOT"'/host/setup-host.sh" | head -1 | cut -d: -f1)"
  mut="$(grep -n "^if ! systemctl restart box-firewall" "'"$ROOT"'/host/setup-host.sh" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] && [ -n "$mut" ] && [ "$guard" -lt "$mut" ]'
# The drill's probes derive the prefix from the network — a
# BOX_SUBNET host must not fail its own rehearsals.
check "drill: derives the boxnet prefix from the network" 0 "" \
  grep -qF 'network get boxnet ipv4.address' "$ROOT/drill/drill.sh"
check "multiuser: derives the boxnet prefix from the network" 0 "" \
  grep -qF 'network get boxnet ipv4.address' "$ROOT/drill/multiuser.sh"

# Both ask the gateway itself for another box, and not the box's own resolver (#347).
# The server here tells what FAKE_DNS lists, as '<question> <answer>' lines.
DNT="$(mktemp -d)"
printf '#!/bin/sh\nshift; exec "$@"\n' > "$DNT/unshare"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\n[ -z "${FAKE_NO_MOUNT:-}" ] || exit 32\ncat "$2" > "%s/conf"\n' "$DNT" > "$DNT/mount"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\n[ "$1 $2 $3" = "-s dns hosts" ] || { echo "10.88.0.9 $2"; exit; }\nprintf "%%s\\n" "$FAKE_DNS" | grep "^$4 " || exit 2\n' > "$DNT/getent"
chmod +x "$DNT"/*
# shellcheck disable=SC2016  # expands in the child shell
tells() { env PATH="$DNT:$PATH" FAKE_DNS="$1" "${@:2}" bash -c '. "$1"; dns_tells peer 10.88.0.17 10.88.0.1 env A=1' _ "$ROOT/drill/ask-dns.sh"; }
D_PUB=$'\ndeb.debian.org 151.101.2.132'
check "dns_tells: a server that says nothing of the box (#347)" 0 "" tells "$D_PUB"
check "dns_tells: ...is the gateway, and nothing is added to the names (#347)" 0 "nameserver 10.88.0.1 search ." paste -sd' ' "$DNT/conf"
check "dns_tells: one that tells the address (#347)" 1 "peer 10.88.0.17" tells "peer 10.88.0.17$D_PUB"
check "dns_tells: ...under .incus (#347)" 1 "peer.incus 10.88.0.17" tells "peer.incus 10.88.0.17$D_PUB"
check "dns_tells: ...or only the name (#347)" 1 "10.88.0.17 peer" tells "10.88.0.17 peer$D_PUB"
check "dns_tells: another address is not the box's (#347)" 0 "" tells "peer 10.88.0.176$D_PUB"
check "dns_tells: silence proves nothing where a public name gets no answer either (#347)" 2 "" tells ""
check "dns_tells: ...nor where the question cannot be asked (#347)" 2 "" tells "$D_PUB" FAKE_NO_MOUNT=1
# shellcheck disable=SC2016  # expands in the child shell
verdicts() { awk '/^ *said="\$\(dns_tells/ { p = 1 } p { print } /^ *esac$/ { p = 0 }' "$ROOT/drill/$1" > "$DNT/part"
  RC="$2" bash -c 'ok() { echo PASS; }; no() { echo FAIL; }; aud() { :; }; boxnet_gw() { :; }; dns_tells() { return "$RC"; }; . "$1"' _ "$DNT/part" | paste -sd' '; }
for v in "0 PASS" "1 FAIL" "2 FAIL"; do
  check "drill: ...one verdict, for an answer of $v (#347)" 0 "" test "$(verdicts drill.sh "${v% *}")" = "${v#* }"
  check "multiuser: ...one for each of its two probes, for $v (#347)" 0 "" test "$(verdicts multiuser.sh "${v% *}")" = "${v#* } ${v#* }"
done
rm -rf "$DNT"

# #300: the skew trial runs inside the guest against its MONOTONIC clock, so no
# agent read rides across the clock step. Driven here with a fake clock: 'date'
# keeps an offset, 'sleep' advances uptime, and a fake chrony steps the offset
# back to zero after CONVERGE_AFTER sleeps (0 = never).
SKT="$(mktemp -d)"
awk '/^#!\/bin\/sh$/{f=1;next} /^SKEW$/{f=0} f' "$ROOT/drill/drill.sh" \
  | sed "s|/proc/uptime|$SKT/uptime|; s|/var/tmp/|$SKT/|g" > "$SKT/skew.sh"
mkdir -p "$SKT/bin"
cat > "$SKT/bin/date" <<'FAKE'
#!/bin/sh
o=$(cat "$SKT/off"); base=1700000000; u=$(cut -d. -f1 "$SKT/uptime")
case "$1" in
  -s) [ -n "${SKEW_REFUSE:-}" ] && exit 1
      case "$2" in "+3 hours") echo 10800 > "$SKT/off";; "-3 hours") echo -10800 > "$SKT/off";; @*) echo 0 > "$SKT/off";; esac ;;
  +%s) echo $((base + u + o)) ;;
esac
FAKE
cat > "$SKT/bin/sleep" <<'FAKE'
#!/bin/sh
u=$(cut -d. -f1 "$SKT/uptime"); echo "$((u + $1)).00 0" > "$SKT/uptime"
n=$(( $(cat "$SKT/n") + 1 )); echo "$n" > "$SKT/n"
[ "${CONVERGE_AFTER:-0}" -gt 0 ] && [ "$n" -ge "$CONVERGE_AFTER" ] && echo 0 > "$SKT/off"
exit 0
FAKE
cat > "$SKT/bin/chronyc" <<'FAKE'
#!/bin/sh
case "$*" in
  "-n tracking") printf 'Reference ID    : C0A80001 (192.168.0.1)\nSystem time     : 10800.0 seconds fast of NTP time\nLeap status     : Normal\n' ;;
  "-n sources") printf '^* 192.168.0.1   2   6   377   12   +3h[+3h] +/- 10ms\n' ;;
esac
FAKE
chmod +x "$SKT/bin/date" "$SKT/bin/sleep" "$SKT/bin/chronyc"
skew_sim() {  # skew_sim <sign> → the verdict file's contents
  echo "100.00 0" > "$SKT/uptime"; echo 0 > "$SKT/off"; echo 0 > "$SKT/n"
  env SKT="$SKT" PATH="$SKT/bin:$PATH" sh "$SKT/skew.sh" "$1"; cat "$SKT/box-skew$1"
}
check "skew trial: +3h stepped back by chrony converges, measured on the monotonic clock (#300)" 0 "converged:6" \
  env CONVERGE_AFTER=3 bash -c "$(declare -f skew_sim); SKT='$SKT' skew_sim +3"
check "skew trial: -3h converges too (#300)" 0 "converged:4" \
  env CONVERGE_AFTER=2 bash -c "$(declare -f skew_sim); SKT='$SKT' skew_sim -3"
check "skew trial: no makestep is a timeout, and the clock is put back (#300)" 0 "timeout" \
  env CONVERGE_AFTER=0 bash -c "$(declare -f skew_sim); SKT='$SKT' skew_sim +3; [ \"\$(cat '$SKT/off')\" = 0 ]"
check "skew trial: ...and a timeout carries chrony's own view (#303)" 0 "System time : 10800.0 seconds fast" \
  env CONVERGE_AFTER=0 bash -c "$(declare -f skew_sim); SKT='$SKT' skew_sim +3"
check "skew trial: the window is 300s, not 120s (#303)" 0 "" \
  bash -c "$(declare -f skew_sim); SKT='$SKT'; CONVERGE_AFTER=140 skew_sim +3 | grep -qx 'converged:280'"
check "skew trial: a refused date -s is 'notlanded' (#300)" 0 "notlanded" \
  env SKEW_REFUSE=1 bash -c "$(declare -f skew_sim); SKT='$SKT' skew_sim +3"
check "drill: the clock probes run after every agent probe in G (#300)" 0 "" \
  awk '/^phase G/{g=1} g && /box checkup archive/{ck=NR} g && /skew_trial archive/{sk=NR} /^phase C/{exit} END{exit !(ck && sk && sk > ck)}' "$ROOT/drill/drill.sh"
rm -rf "$SKT"
# #295: no wait on a drill box is swallowed — a timeout is a finding, never
# a silent cascade of blind FAILs.
check "drill: no wait_box has its failure thrown away (#295)" 1 "" \
  grep -qE 'wait_box [a-z]+ >/dev/null 2>&1 *($|;)' "$ROOT/drill/drill.sh"
# #296: the drop-in probe waits for its listener and says which layer refused.
check "drill: the drop-in probe waits for its listener on the host (#296)" 0 "" \
  grep -qF 'dhost=yes; break' "$ROOT/drill/drill.sh"

# #293: the drill's up-front sudo check accepts passwordless root even when
# 'sudo -v' would prompt (a NOPASSWD user who is also in %sudo). The check line
# is lifted out of the drill and run against a fake sudo.
SUDOFAKE="$(mktemp -d)"
SUDOLINE="$(grep -E '^ *sudo -n true .*\|\| sudo -v \|\|' "$ROOT/drill/drill.sh")"
sudo_fake() {  # $1: exit code for 'sudo -n true', $2: for 'sudo -v'
  printf '#!/bin/sh\ncase "$*" in "-n true") exit %s;; "-v") exit %s;; esac\nexit 9\n' "$1" "$2" > "$SUDOFAKE/sudo"
  chmod +x "$SUDOFAKE/sudo"
}
sudo_fake 0 1
check "drill sudo check: NOPASSWD passes where sudo -v would prompt (#293)" 0 "" \
  env PATH="$SUDOFAKE:$PATH" bash -c "$SUDOLINE"
sudo_fake 1 0
check "drill sudo check: falls back to sudo -v for an interactive operator (#293)" 0 "" \
  env PATH="$SUDOFAKE:$PATH" bash -c "$SUDOLINE"
sudo_fake 1 1
check "drill sudo check: refuses loudly when neither works (#293)" 1 "drill: need sudo" \
  env PATH="$SUDOFAKE:$PATH" bash -c "$SUDOLINE"
rm -rf "$SUDOFAKE"

# ---------------------------------------------------------------------------
# The doctor's #80 signature. gw_squat_signature is pure text → findings, so
# it is extracted and driven against synthetic route tables — including the
# EXACT poisoned state from the issue, the workaround state (bridge remapped:
# clean), and a healthy host running the stack (clean).
# ---------------------------------------------------------------------------
SIGFN="$(mktemp)"
awk '/^gw_squat_signature\(\) \{/,/^\}/' "$ROOT/drill/doctor.sh" > "$SIGFN"
check "gw_squat_signature: extracted from doctor.sh (guards the awk)" 0 "default" cat "$SIGFN"
check "gw_squat_signature: the extracted function is valid bash" 0 "" bash -n "$SIGFN"
sig()   { bash -c ". '$SIGFN'; gw_squat_signature \"\$1\" \"\$2\"" _ "$1" "$2"; }
nosig() { [ -z "$(sig "$1" "$2")" ]; }

# The poisoned guest, verbatim from #80: gateway held locally AND duplicated
# connected routes for the uplink subnet.
R_POISON="$D_INBOX
10.88.0.0/24 dev boxnet proto kernel scope link src 10.88.0.1 linkdown
10.88.0.0/24 dev enp5s0 proto kernel scope link src 10.88.0.202 metric 1024
10.88.0.1 dev enp5s0 proto dhcp scope link src 10.88.0.202 metric 1024"
A_POISON="$A_GUEST
17: boxnet    inet 10.88.0.1/24 scope global boxnet"
check "signature: poisoned guest — the gateway is held as a LOCAL address" \
  0 "held as a LOCAL address" sig "$R_POISON" "$A_POISON"
check "signature: poisoned guest — duplicate connected routes for the uplink" \
  0 "duplicate connected routes" sig "$R_POISON" "$A_POISON"
# The workaround state (#80's fix: bridge remapped off the uplink subnet) —
# both signature lines must be ABSENT.
R_REMAP="$D_INBOX
10.88.0.0/24 dev enp5s0 proto kernel scope link src 10.88.0.202 metric 1024
10.88.0.1 dev enp5s0 proto dhcp scope link src 10.88.0.202 metric 1024
10.89.0.0/24 dev boxnet proto kernel scope link src 10.89.0.1 linkdown"
A_REMAP="$A_GUEST
17: boxnet    inet 10.89.0.1/24 scope global boxnet"
check "signature: the remapped-bridge workaround is CLEAN" 0 "" nosig "$R_REMAP" "$A_REMAP"
# A healthy HOST running the stack: boxnet legitimately owns its subnet, and
# the uplink is elsewhere — clean, or every host would cry wolf.
R_HOST="$D_LAN
192.168.1.0/24 dev eno1 proto kernel scope link src 192.168.1.50
10.88.0.0/24 dev boxnet proto kernel scope link src 10.88.0.1"
check "signature: a healthy host running the stack is CLEAN" 0 "" nosig "$R_HOST" "$A_HOSTSTACK"
check "signature: no default route → nothing to judge (clean)" 0 "" \
  nosig "10.88.0.0/24 dev boxnet proto kernel scope link src 10.88.0.1" "$A_HOSTSTACK"
# Each line fires on its own: a captured gateway without duplicate routes...
R_GWONLY="$D_INBOX
10.88.0.0/24 dev enp5s0 proto kernel scope link src 10.88.0.202 metric 1024"
check "signature: a captured gateway alone still fires" \
  0 "held as a LOCAL address" sig "$R_GWONLY" "$A_POISON"
# ...and duplicate routes without the gateway captured (nested bridge on .5).
A_DUPONLY="$A_GUEST
17: boxnet    inet 10.88.0.5/24 scope global boxnet"
check "signature: duplicate routes alone still fire" \
  0 "duplicate connected routes" sig "$R_POISON" "$A_DUPONLY"
rm -f "$SIGFN"

# ---------------------------------------------------------------------------
# The doctor's placement report (#180). pool_findings is the same seam: pure
# 'incus storage show' text in, report lines out, driven against canned pool
# config. The question it exists to answer without an Incus lesson is "my
# boxes filled the root disk" — so the loop-backed default must be RECOGNISED
# and named, and a placed pool must not carry that warning.
# ---------------------------------------------------------------------------
PFFN="$(mktemp)"
# The two readers come with it: pool_findings reads its scalars through them,
# and extracting the report without them would drive a function this file
# assembled rather than the one doctor.sh ships.
awk '/^yaml_scalar\(\) \{/,/^\}/'   "$ROOT/drill/doctor.sh" > "$PFFN"
awk '/^yaml_value\(\) \{/,/^\}/'    "$ROOT/drill/doctor.sh" >> "$PFFN"
awk '/^pool_findings\(\) \{/,/^\}/' "$ROOT/drill/doctor.sh" >> "$PFFN"
check "pool_findings: extracted from doctor.sh (guards the awk)" 0 "driver = " cat "$PFFN"
check "pool_findings: the extracted function is valid bash" 0 "" bash -n "$PFFN"
pf() { bash -c ". '$PFFN'; pool_findings \"\$1\"" _ "$1"; }

# What a stock host looks like today: btrfs, and a source Incus chose itself
# inside its own state directory — i.e. on '/'.
P_LOOP="name: default
driver: btrfs
status: Created
config:
  size: 30GiB
  source: /var/lib/incus/storage-pools/default"
# What #180 buys: the pool on a disk of its own.
P_DEV="name: default
driver: btrfs
config:
  source: /dev/sdb"
# A pool that reports no source at all, on the driver with no CoW.
P_BARE="name: default
driver: dir
config: {}"
# What #180 buys AS INCUS ACTUALLY RECORDS IT: handed /dev/sdb, the btrfs
# driver formats the disk and replaces 'source' with the new filesystem's UUID,
# keeping the device in volatile.initial_source. A doctor that printed only the
# UUID would answer "where do my boxes live" with a string naming no disk.
P_UUID="name: default
driver: btrfs
config:
  size: 60GiB
  source: 4ff9b8f1-6e6a-4d0f-9a3c-0d1f2e3a4b5c
  volatile.initial_source: /dev/sdb"
check "pool_findings: the driver is reported" 0 "driver = btrfs" pf "$P_LOOP"
check "pool_findings: ...and so is the source" \
  0 "source = /var/lib/incus/storage-pools/default" pf "$P_LOOP"
check "pool_findings: the loop-backed default is named as the ROOT filesystem" \
  0 "charged against" pf "$P_LOOP"
check "pool_findings: ...and the way out is a FRESH host, not a re-run" \
  0 "BOX_STORAGE_SOURCE=/dev/sdb box setup-host" pf "$P_LOOP"
check "pool_findings: ...saying so, because a re-run cannot move a pool" \
  0 "migration, not a re-run" pf "$P_LOOP"
check "pool_findings: a placed pool reports its device" 0 "source = /dev/sdb" pf "$P_DEV"
check "pool_findings: ...and carries no root-disk warning" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "'"$P_DEV"'" | grep -q "charged against"'
check "pool_findings: a pool with no source at all is still reported" \
  0 "source = <none reported>" pf "$P_BARE"
check "pool_findings: ...and named as the root filesystem too" 0 "ROOT filesystem" pf "$P_BARE"
check "pool_findings: dir is named as the driver with no copy-on-write" \
  0 "no copy-on-write" pf "$P_BARE"
check "pool_findings: btrfs is not" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "'"$P_LOOP"'" | grep -q "copy-on-write"'
check "pool_findings: an unreadable pool says so rather than inventing a driver" \
  0 "driver = <unreadable>" pf ""
# The block-device pool as Incus really reports it: the UUID is what 'source'
# says, and the device it was built on is named beside it.
check "pool_findings: a UUID source is reported as the source Incus holds" \
  0 "source = 4ff9b8f1-6e6a-4d0f-9a3c-0d1f2e3a4b5c" pf "$P_UUID"
check "pool_findings: ...with the DEVICE it was made from named too" \
  0 "made from = /dev/sdb" pf "$P_UUID"
check "pool_findings: ...saying which of the two is the filesystem UUID" \
  0 "the source above is the filesystem UUID" pf "$P_UUID"
# ...in the PAST tense, and that is the point rather than the grammar: this
# function probes nothing, so 'made from' is the path Incus was HANDED at
# creation and not a claim about what that name points at today. setup-host
# refuses a re-run it cannot bind back to this filesystem for exactly that
# reason; the report says which fact it has instead of borrowing the other
# one (#180, panel round 3).
check "pool_findings: ...as the path Incus was GIVEN, not a claim about today" \
  0 "the path Incus was given when this pool was created" pf "$P_UUID"
check "pool_findings: ...warning that a device name can move and a UUID cannot" \
  0 "can move between reboots" pf "$P_UUID"
check "pool_findings: ...and naming the command that settles it" \
  0 "lsblk -o NAME,UUID" pf "$P_UUID"
# The caveat belongs to the two-fact case only: a pool whose source Incus kept
# has no second name to be confused about.
check "pool_findings: a pool Incus did not mangle gets no device-name caveat" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "'"$P_DEV"'" | grep -q "can move between reboots"'
check "pool_findings: ...and carrying no root-disk warning" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "'"$P_UUID"'" | grep -q "charged against"'
# It is a report of a DIFFERENCE, not an echo: where Incus kept the path it was
# given (every dir pool, every path source, and a block device whose by-uuid
# symlink never appeared), there is no second line to read.
check "pool_findings: a source Incus did not mangle gets no 'made from' line" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "name: default
driver: btrfs
config:
  source: /data/bulk/incus
  volatile.initial_source: /data/bulk/incus" | grep -q "made from"'
check "pool_findings: ...and neither does a pool with no initial source at all" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "'"$P_DEV"'" | grep -q "made from"'
# A loop-backed pool carries the key RECORDED AND EMPTY, which YAML renders as
# a bare pair of quotes. That is absence, not a device named '"'"'""'"'"'.
check "pool_findings: an empty initial source is absence, not a device" 1 "" bash -c '
  . "'"$PFFN"'"; pool_findings "name: default
driver: btrfs
config:
  source: /var/lib/incus/disks/default.img
  volatile.initial_source: \"\"" | grep -q "made from"'
check "pool_findings: ...and the root-disk warning still fires under it" 0 "charged against" \
  pf "name: default
driver: btrfs
config:
  source: /var/lib/incus/disks/default.img
  volatile.initial_source: \"\""
# AC5 on a source with a space in it. This section exists to answer "my boxes
# filled the root disk" with a path the operator can act on, and reading the
# line with awk's $2 answered it with a DIFFERENT path — '/data/bulk/box' for a
# pool on '/data/bulk/box pool' — which is worse than not answering, because
# nothing about it looks wrong. Both shapes Incus emits: plain for a space,
# quoted once the value contains ' #'.
P_SPACE="name: default
driver: btrfs
config:
  source: /data/bulk/box pool"
P_HASH="name: default
driver: btrfs
config:
  source: '/data/bulk/a #archive'"
check "pool_findings: a source containing a space is reported WHOLE" \
  0 "source = /data/bulk/box pool" pf "$P_SPACE"
check "pool_findings: a quoted source is reported without its quotes" \
  0 "source = /data/bulk/a #archive" pf "$P_HASH"
check "pool_findings: ...and neither is mistaken for the root filesystem" 1 "" bash -c '
  . "'"$PFFN"'"; { pool_findings "'"$P_SPACE"'"; pool_findings "'"$P_HASH"'"; } | grep -q "charged against"'
# The device a quoted-and-mangled pool was made from is read the same way: this
# is the line that names the disk, so truncating it names the wrong disk.
check "pool_findings: a quoted initial source names the whole device" \
  0 "made from = /dev/disk/by-id/scsi-0QEMU disk2" pf "name: default
driver: btrfs
config:
  source: 4ff9b8f1-6e6a-4d0f-9a3c-0d1f2e3a4b5c
  volatile.initial_source: '/dev/disk/by-id/scsi-0QEMU disk2'"
rm -f "$PFFN"

# The wiring, and the judgement inside it: the pool is read off the profile
# that PLACES every box, and the whole section is informational. Placement is
# a choice, not a fault — a DIRTY line here would red every stock host on the
# day it shipped, and the verdict is what the drill reads.
check "doctor: the pool is read off the box-profile profile, not guessed" 0 "" \
  grep -qF 'incus profile device get box-profile root pool' "$ROOT/drill/doctor.sh"
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "doctor: the placement section reports through pool_findings" 0 "" \
  grep -qF 'pool_findings "$POOL_SHOW"' "$ROOT/drill/doctor.sh"
check "doctor: the placement section judges nothing (no DIRTY line in it)" 1 "" bash -c '
  awk "/^head_ \"Storage pool/,/^# --- Disk space/" "'"$ROOT"'/drill/doctor.sh" | grep -qE "^ *no \""'
# The 'df' line measures the pool's own filesystem, so it reads the source the
# same way the report does: '$2' of "  source: /data/bulk/box pool" is
# "/data/bulk/box", and '[ -d ]' on that either says nothing or measures a
# DIFFERENT filesystem and labels it this pool's.
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "doctor: the df line reads the source through yaml_value too" 0 "" \
  grep -qF 'src="$(yaml_value source "$POOL_SHOW")"' "$ROOT/drill/doctor.sh"
# A drift guard on all five reads: nothing in either script may go back to
# taking a source line's second FIELD, which is what threw half of a path away.
#
# Widened from a pattern that required the KEY and 'print $2' to be ADJACENT.
# That one was narrower than its own name: it missed 'awk "/^  source:/ {print
# $2}"' and 'grep "^  source:" | awk "{print $2}"' (@claude-bot-andresmgsl,
# panel round 3). The offered widening was a BARE 'print $2' over both files,
# on the grounds that neither has another one — but doctor.sh has the resolv.conf
# nameserver read, and a guard that reds
# on unrelated correct code gets deleted rather than obeyed. So: the key and
# 'print $2' on one LINE, in any order and any distance apart, which catches
# every spelling named and neither innocent one. A read split across two lines
# is out of a grep's reach and is not claimed here.
# shellcheck disable=SC2016  # the $2 is the pattern being searched FOR
check "the source is never read as awk's second field again (#180)" 1 "" \
  grep -nE 'source.*print[[:space:]]*\$2' "$ROOT/drill/doctor.sh" "$ROOT/host/setup-host.sh"
# ...and a guard is only worth its name if it can see those spellings, so hold
# it against them rather than trusting the regex by eye. The first two are the
# ones the narrow pattern let through; the third is the one it caught.
DRIFTF="$(mktemp)"
cat > "$DRIFTF" <<'DRIFT'
awk '/^  source:/ {print $2}' "$show"
grep '^  source:' <<<"$show" | awk '{print $2}'
awk -v k=source: '$1 == k { print $2 }' <<<"$show"
DRIFT
# shellcheck disable=SC2016  # the $2 is the pattern being searched FOR
driftcount() { grep -cE 'source.*print[[:space:]]*\$2' "$1"; }
check "...and that guard catches all three spellings, not just the adjacent one" \
  0 "3" driftcount "$DRIFTF"
# ...while leaving doctor.sh's unrelated second-field read alone, which is
# why the pattern is not the bare one.
# shellcheck disable=SC2016  # the $2 is the pattern being searched FOR
check "...and does not red on the reads that are nothing to do with a source" \
  0 "" grep -qE 'nameserver.*print[[:space:]]*\$2' "$ROOT/drill/doctor.sh"
rm -f "$DRIFTF"

# The wiring: the signature is judged on THIS machine before any daemon call
# (the daemon answering could be the nested impostor), probed INSIDE boxes on
# both tiers, and the egress-broken-DNS-fine split names the fingerprint.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "doctor: this machine's signature precedes the daemon checks" 0 "" bash -c '
  sig="$(grep -n "is a nested box stack squatting" "'"$ROOT"'/drill/doctor.sh" | head -1 | cut -d: -f1)"
  daemon="$(grep -n "timeout --foreground 10 incus list" "'"$ROOT"'/drill/doctor.sh" | head -1 | cut -d: -f1)"
  [ -n "$sig" ] && [ -n "$daemon" ] && [ "$sig" -lt "$daemon" ]'
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "doctor: the signature is probed inside boxes on BOTH tiers" 0 "" bash -c '
  [ "$(grep -c "probe_sig \"\$probe\"" "'"$ROOT"'/drill/doctor.sh")" -eq 2 ]'
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "doctor: the egress-broken-DNS-fine fingerprint is named on both tiers" 0 "" bash -c '
  [ "$(grep -c "fingerprint" "'"$ROOT"'/drill/doctor.sh")" -ge 2 ]'

# ---------------------------------------------------------------------------
# The phase-D phantom, retired from the third file that carried it (#197).
# Phase D stopped rehearsing the #16 hardening when the hardening shipped —
# drill.sh's phase D is a block of `inf` lines with no `incus` call of any
# kind — so doctor's header and two of its findings were blaming a mechanism
# that does not exist, in the file bin/box points five other failure paths at.
# These two cases pin the false claims OUT.
check "doctor: the header does not claim the drill mutates the host" 1 "" \
  grep -qF 'MUTATES the host in phase D' "$ROOT/drill/doctor.sh"
check "doctor: no finding blames phase D for a mutation" 1 "" \
  grep -qE 'phase D left this behind|survived phase D' "$ROOT/drill/doctor.sh"
# ...and these pin the BEHAVIOUR in. #197 moves prose only, so every one of
# them passes BEFORE the rewrite as well as after — which is what makes the two
# cases above safe to write, a rewrite that quietly dropped a --fix branch
# reddening here. Nothing asserts the header's new wording: a text match on a
# comment the same change writes proves only that the change agrees with
# itself, and the reader needs the two claims out and these five in.
check "doctor: --fix still restores dns.mode=none" 0 "" \
  grep -qF 'network_set boxnet dns.mode=none' "$ROOT/drill/doctor.sh"
# The #16 incident is the file's best argument for running it at all, and D2
# re-attributes it to the fault rather than deleting it with the phase. Carried
# prose, not new, so this case passes on both sides of the rewrite too.
check "doctor: the #16 incident survives the re-attribution" 0 "" \
  grep -qF 'Temporary failure resolving deb.debian.org' "$ROOT/drill/doctor.sh"
# D6: doctor has no --help and gained none. A bad argument is still one line
# and exit 2, resolved before any daemon call — so this runs anywhere.
check "doctor: a bad argument still exits 2 with the one-line usage" 2 "usage: box doctor" \
  bash "$ROOT/drill/doctor.sh" --nonsense

# ---------------------------------------------------------------------------
# The doctor's boxnet keys, and whether its VERDICT is reachable (#227). The
# whole script is DRIVEN under shims — the setup-host and box-firewall seam —
# because the claim under test is about the verdict a host gets, and no grep
# can hold that: "3 problem(s), run --fix" where --fix could only reach one is
# advice that sends the operator round a loop the tool already knew the end of.
#
# The incus shim is STATEFUL on purpose: 'network set' writes the key and
# 'network get' reads it back, so --fix followed by a fresh run is the same
# measurement an operator makes, not a claim about what --fix logged.
# ---------------------------------------------------------------------------
DOCSHIM="$(mktemp -d)"
DOCSTATE="$(mktemp -d)"
cat > "$DOCSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
[ -z "${LABLOG:-}" ] || echo "${INCUS_REMOTE:-} ${INCUS_PROJECT:-}" >> "$LABLOG"
# Fake incus for the driven doctor: a healthy host except for boxnet's keys,
# which live in $FAKE_NET_STATE as one file per key so a 'set' is visible to
# the next 'get'. Everything else answers the way a clean stack does.
key_file() { printf '%s/%s' "$FAKE_NET_STATE" "$(printf '%s' "$1" | tr / _)"; }
# FAKE_DOC_HOST: "down" is an Incus that does not answer, "bare" one without box's stack.
case "${FAKE_DOC_HOST:-} $*" in
  down*|"bare network show boxnet"|"bare profile show box-profile") exit 1 ;;
esac
case "$1 $2" in
  "network get")
    [ "${BOX_TIER:-}" != restricted ] || exit 0   # as Incus 7.0 does (#347)
    f="$(key_file "$4")"; [ -f "$f" ] && cat "$f"; exit 0 ;;
  "network set")
    [ -z "${FAKE_DOC_SET_FAIL:-}" ] || { printf '%b\n' "$FAKE_DOC_SET_FAIL" >&2; exit 1; }
    shift 3
    for kv; do printf '%s' "${kv#*=}" > "$(key_file "${kv%%=*}")"; done
    exit 0 ;;
esac
case "$*" in
  "project get default limits.disk.pool."*) echo "${FAKE_WALL-1}" ;;
  "storage get default source") echo "${FAKE_POOL_SOURCE:-}" ;;
  "storage get default btrfs.mount_options") echo "${FAKE_POOL_MOUNT:-user_subvol_rm_allowed,nodiscard}" ;;
  "info") printf 'environment:\n  server_version: %s\n' "${FAKE_INCUS_VERSION-7.0.2}" ;;
  "network show boxnet")  printf '%s\n' "${FAKE_BOXNET_SHOW:-}" ;;
  # FAKE_DOC_NO_PROFILE is the restricted tier's project WITHOUT the contract.
  "profile show box-profile") [ -z "${FAKE_DOC_NO_PROFILE:-}" ] || exit 1 ;;
  "profile device get box-profile eth0 security.port_isolation") printf 'true\n' ;;
  "profile device get box-profile root pool")                    printf 'default\n' ;;
  "storage show default") printf 'config: {}\ndriver: dir\nname: default\n' ;;
  "config show "*)        [[ " ${FAKE_DOC_LEFT:-} " == *" $3 "* ]] || exit 1 ;;   # instances with a name of the drill's
  "config get archive user.box") echo 1 ;;
  "delete "*)             echo "$*" >> "$FAKE_NET_STATE/deleted" ;;
  # FAKE_DOC_BOX is a running box, as "<name>,<address> (eth0)" (#347).
  "list "*"user.box=1 status=running --format csv --columns n4") printf '%s\n' "${FAKE_DOC_BOX:-}" ;;
  "project list --format csv --columns n") printf '%b' "${FAKE_DOC_PROJECTS:-}" ;;
  "project show user-1001") echo "description: User restricted project for \"${FAKE_DOC_OWNER:-ann}\" (1001)" ;;
  "list user.box=1 --all-projects --format csv --columns en,user.box.unfinished") printf '%s\n' "${FAKE_DOC_HALF:-}" ;;
  "list user.box=1 --format csv --columns nsN") [ -z "${FAKE_DOC_BOX:-}" ] || echo "${FAKE_DOC_BOX%%,*},RUNNING,20" ;;
  "exec "*" -- unshare -m "*) exec "$(dirname "$0")/dns" ;;
  "list"|"list "*)        ;;          # daemon answers; no instances to probe
esac
exit 0
SHIM
# The gateway's DNS server, asked about that box: FAKE_DOC_DNS=tells, or =dead.
cat > "$DOCSHIM/dns" <<'SHIM'
#!/bin/sh
case "${FAKE_DOC_DNS:-}" in tells) echo '10.88.0.176     alpha' ;; dead) exit 2 ;; esac
SHIM
cat > "$DOCSHIM/pgrep" <<'SHIM'
#!/usr/bin/env bash
# A dnsmasq IS serving boxnet: that check is not what these cases are about,
# and a real pgrep here would put a fourth problem in every verdict below.
exit 0
SHIM
cat > "$DOCSHIM/sudo" <<'SHIM'
#!/usr/bin/env bash
# nft table present (exit 0), 'bridge -d link show' empty (no attached taps),
# ufw absent from its own answer. The doctor must never touch this machine.
[ "$*" != "bridge -d link show" ] || printf '%b' "${FAKE_DOC_PORTS:-}"
[ "$*" != "ufw status verbose" ] || printf '%s\n' "${FAKE_DOC_UFW:-Status: inactive}"
[ "$1" != stat ] || echo "${FAKE_POOL_FILE:-0 0}"
# The nft rules (#312). FAKE_DOC_CHAINS=none is a host where Incus's were flushed;
# =unreadable is a reader without root.
if [ "$*" = "nft list ruleset" ]; then
  [ "${FAKE_DOC_CHAINS:-}" != unreadable ] || { echo "Operation not permitted (you must be root)" >&2; exit 1; }
  [ "${FAKE_DOC_CHAINS:-}" = none ] || printf 'table inet incus {\n\tchain pstrt.boxnet {\n\t}\n}\n'
fi
# box's own tables: what box would load, and, in a namespace, what it is handed. The
# live ones are the same, but for what FAKE_DOC_LIVE does to them: a sed script, or "gone".
case "$*" in
  "unshare -m sh -c "*) exec "$(dirname "$0")/dns" ;;
  "unshare -n sh -c nft -f - && nft list table bridge box && nft list table inet box") [ -z "${FAKE_DOC_NONS:-}" ] || { echo "unshare: refused" >&2; exit 1; }; cat ;;
  "sh -c nft list table bridge box && nft list table inet box")
    [ "${FAKE_DOC_LIVE:-}" != gone ] || exit 1
    BOX_FIREWALL_D="${FAKE_DOC_LIVE_D:-${BOX_FIREWALL_D:-/nonexistent}}" bash "$BOX_FIREWALL_BIN" --print 2>/dev/null | sed "${FAKE_DOC_LIVE:-}" ;;
esac
exit 0
SHIM
mkdir "$DOCSHIM/run"; : > "$DOCSHIM/run/firewall.nft"
printf '#!/bin/sh\nexit 1\n' > "$DOCSHIM/ufw"   # there; what it says comes through sudo
cat > "$DOCSHIM/systemctl" <<'SHIM'
#!/bin/sh
# Every unit is enabled and active, and none has failed, but for the one state named in
# FAKE_DOC_UNIT, as "<is-enabled|is-active|show> <unit> <what systemctl prints>".
case "$1 $2 $3 $4" in
  "show -P After box-firewall.service") echo "sysinit.target nftables.service ${FAKE_DOC_AFTER:-ufw.service}"; exit ;;
  "show -P DropInPaths box-firewall.service") echo "${FAKE_DOC_DROPINS:-}"; exit ;;
esac
[ "$1 $2 $3" != "show -P Result" ] || set -- show "$4"
set -- "$1" "$2" ${FAKE_DOC_UNIT:-}
if [ "$1 $2" = "${3:-} ${4:-}" ]; then echo "$5"; [ "$1" != show ] || exit 0; exit 3; fi
case "$1" in is-enabled) echo enabled ;; is-active) echo active ;; show) echo success ;; esac
SHIM
chmod +x "$DOCSHIM/dns" "$DOCSHIM/ufw" "$DOCSHIM/incus" "$DOCSHIM/pgrep" "$DOCSHIM/sudo" "$DOCSHIM/systemctl"

rundoctor() { # rundoctor <state-dir> [--fix] — the real doctor, under shims
  local state="$1"; shift
  env BOX_UPDATE_STATE="${BOX_UPDATE_STATE:-/nonexistent}" BOX_FIREWALL_BIN="$ROOT/host/box-firewall.sh" \
      BOX_FIREWALL_D="${BOX_FIREWALL_D:-/nonexistent}" BOX_INCUS_HOLD="${BOX_INCUS_HOLD:-$DOCSHIM/incus}" BOX_FIREWALL_RUN="${BOX_FIREWALL_RUN:-$DOCSHIM/run}" FAKE_NET_STATE="$state" FAKE_BOXNET_SHOW="${DOC_SHOW:-}" \
      FAKE_IP4_ROUTES="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" \
      FAKE_IP4_BOXNET="${DOC_LIVE-5: boxnet    inet 10.88.0.1/24 scope global boxnet}" \
      NO_COLOR=1 FAKE_UID=1000 PATH="$DOCSHIM:$SHIMDIR:$PATH" \
      bash "$ROOT/drill/doctor.sh" "$@"
}
drifted() { # drifted <dir> — the host measured on 2026-08-27, restored
  rm -rf "$1"; mkdir -p "$1"
  printf 'no-resolv\ndhcp-ignore-names\nno-hosts\nno-ident\nserver=1.1.1.1' > "$1/raw.dnsmasq"   # the resolver IS pinned
  printf '2001:db8::1/64'           > "$1/ipv6.address"  # …and these three are not
}
# The operator's own measurement: --fix, then look again. Every assertion about
# what --fix achieved is made on the SECOND run, never on what the first logged.
docfixed()  { rundoctor "$1" --fix >/dev/null 2>&1; rundoctor "$1"; }
dockey()    { rundoctor "$1" --fix >/dev/null 2>&1; [ "$(cat "$1/$2" 2>/dev/null)" = "$3" ]; }
dounwritten() { rundoctor "$1" --fix >/dev/null 2>&1; [ ! -f "$1/$2" ]; }
docnohold() { ! rundoctor "$1" | grep -qF -e "--fix cannot reach" -e "need the boxes down"; }
# A bridge that is up but holds no address: DOC_LIVE empty, in a subshell so
# the emptiness cannot leak into the next case.
docnolive() { ( DOC_LIVE=""; rundoctor "$@" ); }
docnolive_unwritten() { ( DOC_LIVE=""; rundoctor "$1" --fix >/dev/null 2>&1 ); [ ! -f "$1/ipv4.address" ]; }

# The measured state, verbatim: dns.mode unset, ipv4.address empty, ipv6 set.
# Nothing is attached — the used_by that host reported held profiles only.
DOC_SHOW="$UB_PROFILES"
D1="$DOCSTATE/measured"; drifted "$D1"
check "doctor: the 2026-08-27 host state is 3 problems, as measured" 1 "3 problem(s)" \
  rundoctor "$D1"
check "doctor: ...and a bridge table without its rule is one more (#312)" 1 "4 problem(s)" \
  env FAKE_DOC_LIVE='/ibrname/d' bash -c "$(declare -f rundoctor); $(declare -p ROOT DOCSHIM SHIMDIR D_LAN A_HOSTSTACK DOC_SHOW); rundoctor '$D1'"
# The rest of the firewall section, by what the doctor says and answers (#312).
DFW="$DOCSTATE/fw"; mkdir -p "$DFW"; printf '10.88.0.1/24' > "$DFW/ipv4.address"
printf 'none' > "$DFW/ipv6.address"; printf 'none' > "$DFW/dns.mode"; printf 'no-resolv\ndhcp-ignore-names\nno-hosts\nno-ident\nserver=1.1.1.1' > "$DFW/raw.dnsmasq"
# shellcheck disable=SC2163  # the arguments are assignments
docfw() { ( export "$@"; rundoctor "$DFW" ); }   # docfw VAR=val
# The DNS server itself is asked about a running box (#347).
D_BOX="FAKE_DOC_BOX=alpha,10.88.0.176 (eth0)"
mkdir "$DOCSTATE/dns"; cp "$DFW"/* "$DOCSTATE/dns"; printf 'no-resolv\nserver=9.9.9.9' > "$DOCSTATE/dns/raw.dnsmasq"
docdnsfix() { rundoctor "$DOCSTATE/dns" "$@"; }
docdnsold() { ( export FAKE_DOC_BOX="${D_BOX#*=}" FAKE_DOC_DNS=tells; docdnsfix "$@" ); }
check "doctor: a DNS server that tells no name of a running box is fine (#347)" 0 "OK    boxnet's DNS server does not tell the name or the address of a box (asked for alpha, 10.88.0.176)" docfw "$D_BOX"
check "doctor: ...and one that tells is a problem, with the settings right (#347)" 1 "DIRTY boxnet's DNS server TELLS every box the names and addresses of the others: 10.88.0.176" docfw "$D_BOX" FAKE_DOC_DNS=tells
check "doctor: ...saying why it can be (#347)" 1 "a lease from before it keeps its name until it ends" docfw "$D_BOX" FAKE_DOC_DNS=tells
check "doctor: ...one (#347)" 1 "1 problem(s)" docfw "$D_BOX" FAKE_DOC_DNS=tells
check "doctor: ...with the setting missing, box setup-host is the fix (#347)" 1 "fix:  re-run:  box setup-host" docdnsold
check "doctor: ...on the restricted tier, an admin (#347)" 1 "an admin problem:  box doctor" docfw "$D_BOX" FAKE_DOC_DNS=tells BOX_TIER=restricted
check "doctor: ...where silence is fine too (#347)" 0 "OK    boxnet's DNS server does not tell the name or the address of 'alpha'" docfw "$D_BOX" BOX_TIER=restricted
for t in admin restricted; do
  check "doctor: a DNS server that answers nothing proves nothing: $t (#347)" 1 "DIRTY boxnet's DNS server was NOT asked" docfw "$D_BOX" FAKE_DOC_DNS=dead BOX_TIER=$t
done
check "doctor: with no box running, it says that only the configuration was read (#347)" 0 "no box is running, so the server was NOT asked" docfw A=1
check "doctor: a missing dhcp-ignore-names is a problem also with no box running (#347)" 1 "DIRTY raw.dnsmasq lacks dhcp-ignore-names no-hosts no-ident" docdnsfix
docdnsfix --fix >/dev/null 2>&1
check "doctor: ...which --fix repairs (#347)" 0 "clean" docdnsfix
check "doctor: ...keeping the resolvers (#347)" 0 "" test "$(cat "$DOCSTATE/dns/raw.dnsmasq")" = $'no-resolv\nserver=9.9.9.9\ndhcp-ignore-names\nno-hosts\nno-ident'
cp -r "$DFW" "$DOCSTATE/pin"; ( FAKE_DOC_UNIT="" rundoctor "$DOCSTATE/pin" --pin-dns ) >/dev/null 2>&1
check "doctor: --pin-dns does not open it again (#347)" 0 "3" grep -cxE 'dhcp-ignore-names|no-hosts|no-ident' "$DOCSTATE/pin/raw.dnsmasq"
PORT_ON='5: veth1: <UP> master boxnet state forwarding\n    hairpin off isolated on\n' PORT_OFF='6: tap2: <UP> master boxnet state forwarding\n    hairpin off isolated off\n'
check "doctor: bridge ports that are all isolated pass" 0 "the bridge ports are ISOLATED" docfw FAKE_DOC_PORTS="$PORT_ON$PORT_ON"
check "doctor: one that is not is a problem, beside one that is (#335)" 1 "not every bridge port is isolated" docfw FAKE_DOC_PORTS="$PORT_ON$PORT_OFF"
mkdir "$DOCSTATE/users"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\n[ "$1 $2" = "passwd boxdrillsvc" ] || [ "$1 $2" = "passwd boxdrill5" ]\n' > "$DOCSTATE/users/getent"; chmod +x "$DOCSTATE/users/getent"
docusers() { DOCSHIM="$DOCSTATE/users:$DOCSHIM" docfw FAKE_DOC_UNIT= | grep -c 'leftover rehearsal user'; }
check "doctor: every user that a drill made and left is found (#335)" 0 "2" docusers
check "doctor: with another default remote, looks at this host (#312)" 0 "" here_only docfw FAKE_DOC_UNIT=
for a in "" --fix; do
  docleft() { FAKE_DOC_LEFT="archive payroll" rundoctor "$DFW" ${a:+"$a"}; }
  check "doctor $a: a box with a name of the drill's is no fault (#312)" 0 "clean" docleft
  check "doctor $a: ...it is named, with how to remove it (#312)" 0 "archive has a name that the drill uses. If the drill left it: box rm archive" docleft
  check "doctor $a: ...and so is one that box did not make (#312)" 0 "If the drill left it: incus delete local:payroll" docleft
  check "doctor $a: ...and none is deleted (#312)" 1 "" test -e "$DFW/deleted"
done
# What 'box new' and 'box import' did not finish (#349).
half() { docfw FAKE_DOC_HALF=$'default,web,clone\nuser-1000,web,import\ndefault,done,' "$@"; }
check "doctor: a box that is not finished is named, with how to remove it (#351)" 0 "web is not finished: 'box new' is still making it, or was ended too early. If it was:  box rm web" half
check "doctor: ...one of another project too (#351)" 0 "user-1000/web is not finished: 'box import' is still making it, or was ended too early. If it was:  INCUS_PROJECT=user-1000 box rm web" half
check "doctor: ...and is no fault (#351)" 0 "clean" half
half_own() { half FAKE_DOC_HALF=user-1000,web,import BOX_TIER=restricted; }
check "doctor: ...a granted user sees their own (#351)" 0 "If it was:  box rm web" half_own
half_done() { half | grep -c "is not finished"; }
check "doctor: ...and a finished one is not named (#351)" 0 "2" half_done
check "doctor: with both units up and Incus's rules loaded, the host is clean (#312)" 0 "clean" docfw FAKE_DOC_UNIT=
check "doctor: ...and says that Incus's rules are (#312)" 0 "OK    Incus's NAT rules for boxnet are loaded" docfw FAKE_DOC_UNIT=
check "doctor: ...and that box's own are, all of them (#330)" 0 "OK    box's rules are loaded, all of them" docfw FAKE_DOC_UNIT=
check "doctor: box's tables gone are a problem (#312, #330)" 1 "DIRTY box's nft tables are MISSING" docfw FAKE_DOC_LIVE=gone
check "doctor: ...one, with the fix (#330)" 1 "1 problem(s)" docfw FAKE_DOC_LIVE=gone
# Whatever is not there, or is there and should not be: nothing else on the host would
# hold in its place (#330).
for k in '/ibrname/d' '/10.0.0.0/d' '/^    drop$/d' '/chain output/,/^  }/d' 's/, 100.64.0.0.10//' 's/tcp dport 53 accept/&\n    tcp dport 22 accept/'; do
  check "doctor: live rules that are not box's are a problem: $k (#330)" 1 "DIRTY the live rules are not the ones box would load" docfw FAKE_DOC_LIVE="$k"
  check "doctor: ...one problem: $k (#330)" 1 "1 problem(s)" docfw FAKE_DOC_LIVE="$k"
done
check "doctor: ...and it shows them (#330)" 1 "<     tcp dport 22 accept" docfw FAKE_DOC_LIVE='s/tcp dport 53 accept/&\n    tcp dport 22 accept/'
check "doctor: rules that it cannot compare are not called good (#330)" 1 "the live ones were NOT checked" docfw FAKE_DOC_NONS=1
check "doctor: ...and it says why (#330)" 1 "unshare: refused" docfw FAKE_DOC_NONS=1
# Whom incus-user's socket lets in (#354): ann 1001 and bob 1002 have a project, cas none.
mkdir "$DFW/acl"
cat > "$DFW/acl/getfacl" <<'SHIM'
#!/bin/sh
printf "user::rw-\n$FAKE_ACL"
SHIM
cat > "$DFW/acl/getent" <<'SHIM'
#!/bin/sh
case "$1 $2" in "passwd 1001") echo ann:x ;; "passwd 1002") echo bob:x ;; "passwd 1003") echo cas:x ;; "group incus") echo "incus:x:987:$FAKE_HAND" ;; *) exit 2 ;; esac
SHIM
# shellcheck disable=SC2016  # expands in the child shell or stub
printf '#!/bin/sh\ncase "$*" in *" -m "*) ;; *) echo "Usage: setfacl" >&2; exit 2 ;; esac   # an empty list alone\n[ -z "$FAKE_BAD" ] || { echo "$FAKE_BAD" >&2; exit 1; }\n' > "$DFW/acl/setfacl"
chmod +x "$DFW/acl"/*
docacl() {   # docacl <the socket's ACL> <uids in the list> [VAR=val...]: that section
  local acl="$1" u; : > "$DFW/acl/list"; for u in $2; do echo "u:$u:rw" >> "$DFW/acl/list"; done; shift 2
  docfw PATH="$DFW/acl:$PATH" BOX_USER_LIST="$DFW/acl/list" FAKE_ACL="$acl" FAKE_DOC_PROJECTS='default\nuser-1001\nuser-1002\n' "$@" | sed -n "/^Access to/,/^\$/p"
}
SHUT='group::---\nmask::rw-\nother::---\n'
check "doctor: a granted user (#354)" 0 "OK    ann, by a grant" docacl "user:1001:rw-\n$SHUT" 1001
# shellcheck disable=SC2016  # expands in the child shell or stub
check "doctor: ...is no problem (#354)" 1 "" bash -c 'grep DIRTY <<<"$1"' _ "$(docacl "user:1001:rw-\n$SHUT" 1001)"
check "doctor: nothing where nobody was granted (#354)" 0 "" test -z "$(docacl "$SHUT" "")"
check "doctor: a revoked user whom the socket lets in (#354)" 0 "DIRTY the socket lets bob in, who is revoked" docacl "user:1001:rw-\nuser:1002:rw-\n$SHUT" 1001
check "doctor: a granted one whom it refuses (#354)" 0 "DIRTY bob is granted, but the socket refuses them" docacl "user:1001:rw-\n$SHUT" "1001 1002"
check "doctor: one with access and no project (#354)" 0 "DIRTY cas has access and no project" docacl "user:1003:rw-\n$SHUT" 1003
check "doctor: access that waits for the next account (#354)" 0 "DIRTY uid 1004 has access and no account" docacl "user:1004:rw-\n$SHUT" 1004
check "doctor: a socket with Incus's own mode (#354)" 0 "DIRTY a whole group may open the socket" docacl 'group::rw-\nother::---\n' ""
check "doctor: who is in the group 'incus' by hand (#354)" 0 "opens nothing on a host with box: dan" docacl "$SHUT" "" FAKE_HAND=dan FAKE_ID=1009
check "doctor: an account with the uid of an earlier one (#354)" 0 "DIRTY ann has the access and the boxes of 'old'" docacl "user:1001:rw-\n$SHUT" 1001 FAKE_DOC_OWNER=old
check "doctor: a line in the list that is not box's, by its number (#354)" 0 "2:u:bob:rw" docacl "user:1001:rw-\n$SHUT" "1001 bob"
check "doctor: ...with the file (#354)" 0 "DIRTY $DFW/acl/list has a line that is not box's" docacl "user:1001:rw-\n$SHUT" "1001 bob"
check "doctor: ...also a number that is no uid, which setfacl makes another one of (#354)" 0 "1:u:99999999999:rw" docacl "$SHUT" 99999999999
check "doctor: ...and one that only setfacl knows to be wrong (#354)" 0 "Invalid argument in line 1" docacl "$SHUT" 1001 FAKE_BAD="Invalid argument in line 1"
check "doctor: ...before it says to restart the socket (#354)" 0 "the list first, as above" docacl "$SHUT" "1001 bob"
check "doctor: a socket that is down (#354)" 0 "DIRTY incus-user.socket is not running" docacl "$SHUT" 1001 FAKE_DOC_UNIT="is-active --quiet failed"
mkdir "$DFW/d" "$DFW/old" "$DFW/bad"; echo 'tcp 9997' > "$DFW/d/a.conf"; printf 'tcp 1\nfoo\n' > "$DFW/bad/crew.conf"
check "doctor: lists the drop-in ports (#279)" 0 "listed, for boxes at the gateway only: tcp 9997" docfw BOX_FIREWALL_D="$DFW/d"
check "doctor: ...and one that is only in its file is a problem (#312)" 1 ">     tcp dport 9997 accept" docfw BOX_FIREWALL_D="$DFW/d" FAKE_DOC_LIVE_D="$DFW/old"
check "doctor: ...and so is one that is open and in no file any more (#330)" 1 "<     tcp dport 9997 accept" docfw BOX_FIREWALL_D="$DFW/old" FAKE_DOC_LIVE_D="$DFW/d"
check "doctor: a malformed file is named, by its line (#279, #330)" 1 "DIRTY $DFW/bad/crew.conf:2: not 'tcp PORT'" docfw BOX_FIREWALL_D="$DFW/bad"
check "doctor: ...once, and the rules are not called wrong for it (#330)" 1 "1 problem(s)" docfw BOX_FIREWALL_D="$DFW/bad"
# What keeps Incus down (#327), and a drop-in that makes systemd leave the firewall out
# of a boot (#330).
check "doctor: an Incus that would start without the rules is a problem (#327)" 1 "/nonexistent is missing, so Incus would start boxes also without box's rules" docfw BOX_INCUS_HOLD=/nonexistent
printf '[Unit]\nWants=incus.service\nAfter=incus.service\n' > "$DFW/order.conf"; printf '[Unit]\nDescription=not incus\n' > "$DFW/other.conf"
docorder() { docfw FAKE_DOC_AFTER="incus.service" FAKE_DOC_DROPINS="$DFW/other.conf $DFW/order.conf"; }
check "doctor: a drop-in that orders the firewall after Incus is a problem (#330)" 1 "DIRTY box-firewall.service is ordered after Incus" docorder
check "doctor: ...named, with what to do (#330)" 1 "fix:  sudo rm $DFW/order.conf;" docorder
docother() { docorder | grep -F "$DFW/other.conf"; }
check "doctor: ...and no other one is (#330)" 1 "" docother
docpin() { ( export FAKE_DOC_SET_FAIL='Error: Failed starting: The DNS and DHCP service exited prematurely\nsecond line'; DOC_SHOW="$UB_PROFILES"; rundoctor "$DFW" --pin-dns ); }
check "doctor: --pin-dns gives Incus's own reason when it fails (#314)" 1 "Error: Failed starting" docpin
check "doctor: ...all of it (#314)" 1 "second line" docpin
check "doctor: a firewall that failed is a problem (#312)" 1 "DIRTY box-firewall.service is failed" docfw "FAKE_DOC_UNIT=is-active box-firewall.service failed"
check "doctor: ...one that is not active too (#312)" 1 "DIRTY box-firewall.service is inactive" docfw "FAKE_DOC_UNIT=is-active box-firewall.service inactive"
check "doctor: ...and one that is not enabled (#312)" 1 "DIRTY box-firewall.service is disabled" docfw "FAKE_DOC_UNIT=is-enabled box-firewall.service disabled"
check "doctor: ...one problem each (#312)" 1 "1 problem(s)" docfw "FAKE_DOC_UNIT=is-active box-firewall.service failed"
check "doctor: Incus's rules gone from under boxnet are a problem (#312)" 1 "DIRTY Incus's rules for boxnet are MISSING" docfw FAKE_DOC_CHAINS=none
check "doctor: ...and the remedy is named (#312)" 1 "sudo systemctl restart incus" docfw FAKE_DOC_CHAINS=none
check "doctor: nft rules that cannot be read are said to be so (#312)" 1 "DIRTY cannot read the nft rules" docfw FAKE_DOC_CHAINS=unreadable
check "doctor: ...once, as one problem (#312)" 1 "1 problem(s)" docfw FAKE_DOC_CHAINS=unreadable
# root on a host without sudo (#312): nft and ufw answer it as they do sudo.
docroot() { ( D="$DFW/nosudo"; mkdir -p "$D"; cp "$DOCSHIM"/* "$D"; mv "$D/sudo" "$D/answer"
  # shellcheck disable=SC2016  # expands in the stub
  for c in nft ufw bridge sh unshare; do printf '#!/bin/sh\nexec "${0%%/*}/answer" %s "$@"\n' "$c" > "$D/$c"; chmod +x "$D/$c"; done
  export FAKE_NET_STATE="$DFW" FAKE_BOXNET_SHOW="$UB_PROFILES" FAKE_IP4_ROUTES="$D_LAN" FAKE_IP4_ADDRS="$A_HOSTSTACK" FAKE_IP4_BOXNET="$DOC_LIVE88"
  env NO_COLOR=1 FAKE_UID=0 PATH="$D:$SHIMDIR:$NOSUDO" BOX_FIREWALL_BIN="$ROOT/host/box-firewall.sh" BOX_INCUS_HOLD="$D/incus" BOX_FIREWALL_D=/nonexistent BOX_FIREWALL_RUN="$DOCSHIM/run" "$@" bash "$ROOT/drill/doctor.sh" ); }
DOC_LIVE88="5: boxnet    inet 10.88.0.1/24 scope global boxnet"
check "doctor: root without sudo reads a healthy host as one (#312)" 0 "box's rules are loaded, all of them" docroot
check "doctor: ...and checks its UFW (#312)" 1 "no rule for what boxes send to the gateway" docroot FAKE_DOC_UFW=$'Status: active\nDefault: deny (incoming), allow (outgoing), deny (routed)\n'
docfw_unread() { docfw FAKE_DOC_CHAINS=unreadable | grep -F MISSING; }
check "doctor: ...and nothing is called missing (#312)" 1 "" docfw_unread
D_UFW=$'Status: active\nLogging: on (low)\nDefault: deny (incoming), allow (outgoing), deny (routed)\n'
check "doctor: a UFW without box's rules drops the boxes' DNS (#312)" 1 "no rule for what boxes send to the gateway" docfw FAKE_DOC_UFW="$D_UFW"
check "doctor: ...and keeps them off the internet (#312)" 1 "no rule that lets boxes out" docfw FAKE_DOC_UFW="$D_UFW"
check "doctor: ...and the remedy is named (#330)" 1 "fix:  box setup-host" docfw FAKE_DOC_UFW="$D_UFW"
D_UFW_ON="${D_UFW}Anywhere on boxnet         ALLOW IN    Anywhere                   # box"$'\n'"Anywhere                   ALLOW FWD   Anywhere on boxnet         # box"$'\n'
check "doctor: ...and one with them is fine (#330)" 0 "UFW lets through what box's own rules let through" docfw FAKE_DOC_UFW="$D_UFW_ON"
docfw_down() { ( export FAKE_DOC_CHAINS=none; DOC_LIVE=""; rundoctor "$DFW" ) | grep -qF "MISSING"; }
check "doctor: ...nor while boxnet is not up (#312)" 1 "" docfw_down
# Each state that a whole host can be in, to its last line (#312). A teardown leaves
# firewall.d there, empty or with somebody's ports.
D_BARE="$DOCSTATE/bare"; mkdir -p "$D_BARE/empty"
docstate() { ( export "FAKE_DOC_HOST=$1" "BOX_FIREWALL_D=$2" "FAKE_DOC_UFW=${3:-}"; [ "$1" != bare ] || DOC_LIVE=""; rundoctor "${4:-$D_BARE}" ); }
for u in "" "$D_UFW"; do
  check "doctor: a host without a stack is fresh${u:+, with UFW} (#312)" 0 "fresh — no box stack" docstate bare "$D_BARE/none" "$u"
  check "doctor: ...and with an empty firewall.d${u:+, with UFW} (#312)" 0 "fresh — no box stack" docstate bare "$D_BARE/empty" "$u"
  check "doctor: ...and with a port in it${u:+, with UFW} (#312)" 0 "fresh — no box stack" docstate bare "$DFW/d" "$u"
done
check "doctor: ...which is listed (#312)" 0 "at the gateway only: tcp 9997" docstate bare "$DFW/d"
check "doctor: a host with its stack is clean (#312)" 0 "clean" docstate "" "$D_BARE/empty" "" "$DFW"
check "doctor: an Incus that does not answer is said to (#312)" 1 "the incus daemon is not answering" docstate down "$DFW/d"
# Down because box holds it (#327): the commands for a daemon that hangs do not help.
# shellcheck disable=SC2163  # its arguments are assignments
dochold() { ( export "$@"; docstate down "$DFW/d" ); }
for k in "FAKE_DOC_UNIT=is-active box-firewall.service failed" BOX_FIREWALL_RUN=/nonexistent; do
  check "doctor: an Incus that box holds back is told apart: $k (#327)" 1 "box's firewall is why" dochold "$k"
  check "doctor: ...with the one command: $k (#327)" 1 "sudo systemctl restart box-firewall" dochold "$k"
  dochold_pkill() { dochold "$k" | grep pkill; }
  check "doctor: ...and not those of #26: $k (#327)" 1 "" dochold_pkill
done
check "doctor: ...on the restricted tier too (#327)" 1 "box's firewall is why" dochold BOX_TIER=restricted BOX_FIREWALL_RUN=/nonexistent
check "doctor: ...and one that box does not hold back still gets those (#26, #327)" 1 "sudo pkill -9 -f 'incusd shutdown'" dochold A=1
docnoincus() { env NO_COLOR=1 PATH="$SHIMDIR:$NOSUDO" bash "$ROOT/drill/doctor.sh"; }
check "doctor: a host without Incus is told so (#312)" 1 "incus is not installed" docnoincus
check "doctor: ...ipv4.address is JUDGED now, not just printed" 1 "DIRTY ipv4.address = <unset>" \
  rundoctor "$D1"
check "doctor: ...naming what an unrecorded address costs" 1 "silently passes" rundoctor "$D1"
check "doctor: ...ipv6 is still caught" 1 "IPv6 is on, and the isolation contract says off" rundoctor "$D1"
check "doctor: ...and with nothing held, --fix is offered for some of the lines" 1 \
  "Some of them this does:  box doctor --fix" rundoctor "$D1"
check "doctor: ...no line claims --fix cannot reach a key" 0 "" docnohold "$D1"
# The acceptance criterion in one line: --fix on that state, then a fresh run.
drifted "$D1"
check "doctor: --fix reduces the measured state to zero" 0 "clean" docfixed "$D1"
drifted "$D1"
check "doctor: ...having converged ipv4.address to the address the bridge holds" 0 \
  "ipv4.address = 10.88.0.1/24" docfixed "$D1"
drifted "$D1"
check "doctor: ...and ipv6.address to none" 0 "ipv6.address = none" docfixed "$D1"
drifted "$D1"
# The key probe C6 reads, left at the value it reads for — the failure that
# motivated the issue, observable without a full drill run.
check "doctor: ...so 'incus network get boxnet ipv6.address' answers C6 correctly" 0 "" \
  dockey "$D1" ipv6.address none

# Disk space (#340).
docdisk() { env "$@" bash -c "$(declare -f rundoctor); $(declare -p ROOT DOCSHIM SHIMDIR D_LAN A_HOSTSTACK); rundoctor '$DFW'" | sed -n '/^Disk space/,/^$/p'; }
PF="BOX_INCUS_DISKS=/nonexistent/disks FAKE_POOL_SOURCE=/nonexistent/disks/default.img"
check "doctor: disk space in order (#340)" 0 "OK    no pool has promised more than it has" docdisk A=1
check "doctor: more promised than there is, with both numbers (#340)" 0 "DIRTY pool default has 40.0 GiB, and 44.0 GiB is promised" docdisk DISK_POOLS="default=40=4" DISK_BOXES="work=20 web=20"
check "doctor: ...and where to look (#340)" 0 "Who holds it:  box disk" docdisk DISK_POOLS="default=40=4" DISK_BOXES="work=20 web=20"
check "doctor: a pool that is getting full, in the words of 'box disk' (#340)" 0 "warning: pool default is getting full: 85.0 GiB of 100.0 GiB used" docdisk DISK_POOLS="default=100=85" DISK_BOXES="work=20=20"
check "doctor: ...is no fault (#340)" 0 "OK    no pool has promised more" docdisk DISK_POOLS="default=100=85" DISK_BOXES="work=20=20"
check "doctor: a limit that Incus lacks (#340)" 0 "DIRTY Incus has no limit for pool default" docdisk FAKE_WALL=
# shellcheck disable=SC2086  # two assignments
check "doctor: a pool's file that is reserved (#340)" 0 "OK    no pool has promised more" docdisk $PF FAKE_POOL_FILE="1073741824 2097152"
# shellcheck disable=SC2086
check "doctor: ...and one that is not, in full (#340)" 0 "DIRTY the file of pool default is not reserved in full: 0.5 GiB are missing" docdisk $PF FAKE_POOL_FILE="1073741824 1048576"
# shellcheck disable=SC2086
check "doctor: ...or would lose it (#340)" 0 "DIRTY pool default gives the space of deleted data back" docdisk $PF FAKE_POOL_FILE="1073741824 2097152" FAKE_POOL_MOUNT=user_subvol_rm_allowed
check "doctor: a pool that is not available is a fault (#350)" 0 "DIRTY pool default is not available: Incus does not find its file or its disk" docdisk DISK_AWAY=default
check "doctor: ...with what brings it back (#350)" 0 "fix:  bring its file or its disk back" docdisk DISK_AWAY=default
check "doctor: ...and no OK beside it (#350)" 1 "" grep "OK    no pool" <(docdisk DISK_AWAY=default)
check "doctor: no lock file (#340)" 0 "DIRTY /nonexistent/lock is missing" docdisk BOX_DISK_LOCK=/nonexistent/lock
# Who may use which pool (#348).
A348="DISK_GRANTS=user-4000000001=30 user-4000000002=30"; P348="DISK_POOLS=default=100=5 p2=50=5"
K1=user-4000000001=restricted.storage-pools.access K2=user-4000000002=restricted.storage-pools.access O2=user-4000000002=user.box.pool=p2
check "doctor: every granted user on their own pool (#348)" 0 "OK    every granted user is kept to their own pool" docdisk "$A348" "$P348" DISK_CONFIG="$K1=default $K2=p2 $O2"
check "doctor: one who may use somebody else's (#348)" 0 "DIRTY user-4000000001 may use pool p2, which is not theirs" docdisk "$A348" "$P348" DISK_CONFIG="$K1=default,p2 $K2=p2 $O2"
check "doctor: one who may use them all (#348)" 0 "DIRTY user-4000000002 may use every pool" docdisk "$A348" "$P348" DISK_CONFIG="$K1=default $O2"
check "doctor: a limit for a pool that is gone (#335, #348)" 0 "DIRTY project default names pool p3, which is gone" docdisk "$A348" "$P348" DISK_CONFIG="$K1=default $K2=p2 $O2 default=limits.disk.pool.p3=5GiB"
check "doctor: ...and what takes it away (#348)" 0 "fix:  box setup-host" docdisk DISK_CONFIG="default=limits.disk.pool.p3=5GiB"
check "doctor: figures that Incus does not give (#340)" 0 "DIRTY Incus does not say how much disk there is" docdisk DISK_DEAD=1

# Attached: --fix must NOT renumber, and must say which key it left and why —
# the doctor's version of a declared skip. The verdict has to distinguish the
# two classes, because they need different next moves: one is a flag, the
# other is stopping the boxes.
DOC_SHOW="$UB_ATTACHED"
D2="$DOCSTATE/attached"; drifted "$D2"
check "doctor: --fix leaves ipv4.address alone while boxes are attached" 1 "2 instance(s) attached" \
  rundoctor "$D2" --fix
check "doctor: ...naming it as the key --fix cannot reach" 1 "--fix cannot reach this: ipv4.address" \
  rundoctor "$D2" --fix
check "doctor: ...and the verdict counts it apart from the rest" 1 \
  "1 of them need the boxes down first" rundoctor "$D2" --fix
check "doctor: ...the state is genuinely unchanged, so the count only drops by two" 1 \
  "1 problem(s)" docfixed "$D2"
drifted "$D2"
check "doctor: ...while the safe keys were fixed anyway" 0 "" dockey "$D2" ipv6.address none
drifted "$D2"
check "doctor: ...and the address was not written" 0 "" dounwritten "$D2" ipv4.address
# The refusal is a property of the HOST, not of the flag: a plain report must
# name it too, or the operator reaches for --fix to find out.
drifted "$D2"
check "doctor: the refusal is stated without --fix as well" 1 "need the boxes down first" \
  rundoctor "$D2"

# The bridge with no address at all: there is nothing to converge TO, and the
# doctor never decides a subnet — choose_subnet does, in setup-host (D3).
DOC_SHOW="$UB_PROFILES"
D3="$DOCSTATE/noaddr"; drifted "$D3"
check "doctor: with no live bridge address, --fix refuses and says who decides" 1 \
  "'box setup-host' decides the subnet" docnolive "$D3" --fix
check "doctor: ...and invents no address of its own" 0 "" docnolive_unwritten "$D3"

# The same ignorance rule setup-host holds: a 'show' that answers nothing is
# not an empty used_by list, and --fix may not renumber on it.
DOC_SHOW=""
D5="$DOCSTATE/blind"; drifted "$D5"
check "doctor: an unreadable 'network show' holds the key rather than renumbering" 1 \
  "what is attached is unknown" rundoctor "$D5" --fix
check "doctor: ...and writes nothing" 0 "" dounwritten "$D5" ipv4.address

# A bridge whose config and kernel disagree — the other half of the check.
DOC_SHOW="$UB_PROFILES"
D4="$DOCSTATE/disagree"; drifted "$D4"
printf '10.89.0.1/24' > "$D4/ipv4.address"
check "doctor: config and kernel disagreeing about the gateway is a finding" 1 \
  "but the bridge holds 10.88.0.1/24" rundoctor "$D4"
check "doctor: ...and --fix converges the config to the kernel" 0 "" \
  dockey "$D4" ipv4.address 10.88.0.1/24

D229="$DOCSTATE/versions"; drifted "$D229"; rundoctor "$D229" --fix >/dev/null 2>&1
docver() { ( export FAKE_INCUS_VERSION="$1"; shift; "$@" "$D229" ) }
check "doctor: names the version of the Incus server (#317)" 0 "the Incus server is 7.0.2, the 7.0 LTS" docver 7.0.2 rundoctor
for v in 6.0.4 7.1.0 70.0; do
  check "doctor: Incus $v is a problem (#317)" 1 "the Incus server is $v, and box runs on 7.0 only" docver "$v" rundoctor
done
check "doctor: ...and so is one that does not say (#317)" 1 "of a version it does not say" docver "" rundoctor
docverres() { ( export BOX_TIER=restricted; docver 6.0.4 rundoctor ) }
check "doctor: ...also on the restricted tier (#317)" 1 "the Incus server is 6.0.4" docverres
docunit() { ( export FAKE_DOC_UNIT="$1"; rundoctor "$D229" ) }
check "doctor: Incus's nightly update is on (#317)" 0 "OK    updates:  on" rundoctor "$D229"
docoff() { docunit "is-enabled box-incus-update.timer disabled"; }
check "doctor: ...and off by 'box updates off' is a choice, no problem (#323)" 0 "updates:  off, by choice" docoff
docupdate() { ( echo "$1" > "$D229/updates"; export BOX_UPDATE_STATE="$D229/updates"; rundoctor "$D229" ) }
check "doctor: a build that has waited 7 days is a problem, with what to do (#323)" 1 "fix: box updates now" docupdate "waiting 1700000000 99.0"
check "doctor: ...one (#323)" 1 "1 problem(s)" docupdate "waiting 1700000000 99.0"
check "doctor: a failed update is one also after a boot (#323)" 1 "DIRTY the last Incus update failed" docupdate "last 1700000000 failed"
check "doctor: ...and a source of somebody else's is named as that (#323)" 1 "DIRTY the last Incus update could not read every package source" \
  docupdate "last 1700000000 failed to read a package source (nothing new)"
check "doctor: a timer that is on and does not run is a problem (#317)" 1 "so Incus gets no updates" docunit "is-active box-incus-update.timer inactive"
check "doctor: ...and so is an update that failed (#317)" 1 "the last Incus update failed" \
  docunit "show box-incus-update.service exit-code"
docres()    { ( BOX_TIER=restricted; export BOX_TIER; rundoctor "$D229" ) }
docresfix() { ( BOX_TIER=restricted; export BOX_TIER; rundoctor "$D229" --fix ) }
docresnone() { ( BOX_TIER=restricted FAKE_DOC_NO_PROFILE=1
                 export BOX_TIER FAKE_DOC_NO_PROFILE
                 rundoctor "$D229" ) }
check "doctor restricted: a granted project reports the contract (#229)" 0 \
  "the box-profile profile is in your project" docres
check "doctor restricted: ...and that host is clean on this tier" 0 "clean" docres
check "doctor restricted: ...with the admin levers named as admin's, not run" 0 \
  "admin levers — ignored on this tier" docresfix
check "doctor restricted: no profile at all is the ungranted case (#229)" 1 \
  "no box-profile profile in your project" docresnone
check "doctor restricted: ...and THAT one is fixed by a re-grant" 1 \
  "box grant" docresnone
unset DOC_SHOW

# ---------------------------------------------------------------------------
# box-firewall, DRIVEN under shims (the setup-host seam): one file with every rule,
# checked, put in place and loaded, as a whole or not at all (#330, #327).
# ---------------------------------------------------------------------------
FWSHIM="$(mktemp -d)"; WFW="$(mktemp -d)"
cat > "$FWSHIM/nft" <<'SHIM'
#!/usr/bin/env bash
# Fake nft: logs its calls, and keeps what was loaded last in $FAKE_NFT_LOG.rules. It
# refuses, whole, a file in which FAKE_NFT_FAIL stands.
echo "nft $*" >> "$FAKE_NFT_LOG"
f="${*: -1}"; [ -r "$f" ] || { echo "no such file: $f" >&2; exit 1; }
[ -z "${FAKE_NFT_FAIL:-}" ] || ! grep -qF "$FAKE_NFT_FAIL" "$f" || { echo "Error: syntax error" >&2; exit 1; }
[ "$1" = -c ] || cp "$f" "$FAKE_NFT_LOG.rules"
SHIM
cat > "$FWSHIM/iptables" <<'SHIM'
#!/usr/bin/env bash
# Fake iptables: FAKE_DOCKER_USER is the file with the rules of DOCKER-USER; without
# it there is no such chain.
[ "$1" = -w ] && shift || { echo "without -w" >&2; exit 4; }
case "$*" in
  "-n -L DOCKER-USER") [ -e "${FAKE_DOCKER_USER:-/nonexistent}" ] ;;
  "-C "*) grep -qxF -- "${*:2}" "$FAKE_DOCKER_USER" ;;
  "-I "*) [ -z "${FAKE_DOCKER_FAIL:-}" ] && echo "${*:2}" >> "$FAKE_DOCKER_USER" ;;
esac
SHIM
# shellcheck disable=SC2016  # expands in the shim
printf '#!/bin/sh\necho "ufw $*" >> "$FAKE_NFT_LOG"\n' > "$FWSHIM/ufw"
chmod +x "$FWSHIM/nft" "$FWSHIM/iptables" "$FWSHIM/ufw"

FWD="$WFW/dropins"; mkdir -p "$FWD"
runfw() {   # runfw <name of this run> [VAR=val ...] [-- args]: the real box-firewall, under shims
  local n="$1" vars=(); shift
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
  [ "$#" -eq 0 ] || shift
  rm -f "$WFW/$n" "$WFW/$n.rules"
  env PATH="$FWSHIM:$SHIMDIR:$PATH" BOX_FIREWALL_D="$FWD" BOX_FIREWALL_RUN="$WFW/run" FAKE_NFT_LOG="$WFW/$n" \
    "${vars[@]}" bash "$ROOT/host/box-firewall.sh" "$@" 2>&1
}
fwrules() { env BOX_FIREWALL_D="$1" bash "$ROOT/host/box-firewall.sh" --print; }

check "box-firewall: loads its rules (#330)" 0 "" runfw plain
# The whole of it, so that no line can go or change without a look at this.
cat > "$WFW/want" <<'NFT'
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
NFT
check "box-firewall: ...these and no others (#16, #279, #312, #330)" 0 "" diff "$WFW/want" "$WFW/plain.rules"
check "box-firewall: ...left where Incus loads them from (#327)" 0 "" cmp "$WFW/plain.rules" "$WFW/run/firewall.nft"
fwsteps() { sed "s|$WFW/run/||g; s/nft\.[0-9]*\$/nft.new/" "$WFW/$1" | paste -sd,; }
check "box-firewall: ...checked first, and then loaded from there in one call (#312, #327)" 0 "nft -c -f firewall.nft.new,nft -f firewall.nft" fwsteps plain
check "box-firewall: ...and nothing else is done, to UFW or Docker (#330)" 0 "2" grep -c . "$WFW/plain"
check "box-firewall: the drop-in of Incus loads that same file (#327)" 0 "/usr/sbin/nft -f /run/box/firewall.nft" cat "$SYSD/incus.service.d/box.conf"
# Where the kernel lets us: nft itself, in a network namespace of its own.
if command -v nft >/dev/null 2>&1 && unshare -rn nft list tables >/dev/null 2>&1; then
  # shellcheck disable=SC2016  # expands in the child shell
  nft_twice() { unshare -rn sh -c 'nft -f "$1" && nft add rule inet box input tcp dport 22 accept && nft -f "$1" && nft list ruleset' _ "$WFW/plain.rules"; }
  check "nft takes the rules, without the bridge, and once more over themselves (#312, #330)" 0 "fib daddr . iif type != local drop" nft_twice
  nft_left() { nft_twice | grep 'dport 22'; }
  check "nft: ...which leaves nothing of what was there (#330)" 1 "" nft_left
else
  echo "skip: nft in a network namespace is not to be had here (#330)"
fi

# --- Drop-ins in /etc/box/firewall.d (#279) ----------------------------------
printf 'tcp 9997\n# a comment\n\n  udp \t 5353   # trailing comment\r\ntcp 9997\n' >"$FWD/a-gig.conf"
printf 'tcp 8080' >"$FWD/b-mirror.conf"
check "box-firewall: drop-ins apply (#279)" 0 "" runfw drop
check "box-firewall: ...each port once, in file order, after the drop of all that is not the gateway's (#279)" 0 "" \
  diff <(sed 's/^    tcp dport 53 accept$/&\n    tcp dport 9997 accept\n    udp dport 5353 accept\n    tcp dport 8080 accept/' "$WFW/want") "$WFW/drop.rules"
printf 'tcp 7000\ntcp 99999\n' >"$FWD/c-bad.conf"; ln -s /nonexistent "$FWD/d-gone.conf"; mkdir "$FWD/e-dir.conf"
check "box-firewall: a malformed line is reported as file:line, and is no failure (#279, #330)" 0 "c-bad.conf:2: not 'tcp PORT' or 'udp PORT'" runfw bad
check "box-firewall: ...its file contributes nothing, and the others all they have (#279)" 0 "" cmp "$WFW/bad.rules" "$WFW/drop.rules"
for f in d-gone e-dir; do
  check "box-firewall: a file that cannot be read is named too: $f (#330)" 0 "$f.conf: cannot be read, so its ports stay closed" runfw unread
done
rm -r "$FWD"/[cde]-*
for badline in 'tcp 0' 'tcp 08080' 'sctp 80' 'tcp 80 81' 'tcp' 'tcp -1' 'tcp 65536' 'tcp 80 accept' 'tcp 1; drop' 'include "x"'; do
  printf '%s\n' "$badline" >"$FWD/z.conf"
  check "box-firewall --list-dropins: '$badline' is refused" 0 "z.conf:1:" \
    env BOX_FIREWALL_D="$FWD" bash "$ROOT/host/box-firewall.sh" --list-dropins
done
rm -f "$FWD/z.conf"
check "box-firewall: without firewall.d the rules are the same as with an empty one (#279)" 0 "" cmp <(fwrules "$WFW/none") "$WFW/want"

# --- rules that do not load (#327) --------------------------------------------
cp "$WFW/plain.rules" "$WFW/run/firewall.nft"
check "box-firewall: rules that nft refuses fail the run (#312)" 1 "syntax error" runfw refused FAKE_NFT_FAIL="dport 8080"
check "box-firewall: ...and the last good ones are loaded again, as a flush may be why it runs (#327)" 0 "" cmp "$WFW/refused.rules" "$WFW/plain.rules"
check "box-firewall: ...which it says (#327)" 1 "The last good ones are in place" runfw refused FAKE_NFT_FAIL="dport 8080"
check "box-firewall: ...and they stay in the file, for a start of Incus (#327)" 0 "" cmp "$WFW/plain.rules" "$WFW/run/firewall.nft"
check "box-firewall: ...with nothing else left there (#327)" 0 "firewall.nft" ls -A "$WFW/run"
check "box-firewall: ...one file (#327)" 0 "1" grep -c . <(ls -A "$WFW/run")
check "box-firewall: at a boot there are none, and it says what that means (#327)" 1 "so Incus starts no box until they do" \
  runfw boot BOX_FIREWALL_RUN="$WFW/fresh" FAKE_NFT_FAIL="boxnet"
check "box-firewall: ...and leaves no file for Incus to start with (#327)" 0 "" test ! -e "$WFW/fresh/firewall.nft"

# --- Docker (#330) --------------------------------------------------------------
check "box-firewall --docker: a host without Docker is no failure" 0 "" runfw docker -- --docker
: > "$WFW/user"
check "box-firewall --docker: puts box's two rules in" 0 "" runfw docker FAKE_DOCKER_USER="$WFW/user" -- --docker
check "box-firewall --docker: ...once, however often it runs" 0 "" runfw docker FAKE_DOCKER_USER="$WFW/user" -- --docker
check "box-firewall --docker: ...these" 0 "DOCKER-USER -i boxnet -j ACCEPT,DOCKER-USER -o boxnet -j ACCEPT" paste -sd, "$WFW/user"
check "box-firewall --docker: ...two" 0 "2" grep -c . "$WFW/user"
: > "$WFW/user"
check "box-firewall --docker: a rule that is refused is a failure" 1 "" runfw docker FAKE_DOCKER_USER="$WFW/user" FAKE_DOCKER_FAIL=1 -- --docker

check "box-firewall --supports dropins answers yes" 0 "dropins" bash "$ROOT/host/box-firewall.sh" --supports dropins
check "box-firewall --supports something-else answers no" 1 "" bash "$ROOT/host/box-firewall.sh" --supports frob
check "box-firewall --list-dropins prints the effective ports" 0 "tcp 8080" env BOX_FIREWALL_D="$FWD" bash "$ROOT/host/box-firewall.sh" --list-dropins
check "box-firewall: an unknown flag is a usage error" 2 "usage: box-firewall" bash "$ROOT/host/box-firewall.sh" --frob

# --- the unit and the drop-ins --------------------------------------------------
unit_has() {   # unit_has <file in host/> <section> <line>: systemd ignores a line in another section
  awk -v s="[$2]" -v l="$3" '/^\[/ { in_s = ($0 == s) } in_s && $0 == l { f = 1 } END { exit !f }' "$SYSD/$1"
}
check "unit_has: a line in another section does not count (#312)" 1 "" unit_has box-firewall.service Service "StartLimitIntervalSec=0"
check "box-firewall.service: runs before Incus (#312)" 0 "" unit_has box-firewall.service Unit "Before=incus.service incus-startup.service"
check "box-firewall.service: ...and after what replaces rules when it starts (#312)" 0 "" unit_has box-firewall.service Unit "After=nftables.service ufw.service"
# With a socket in its order, a drop-in with After=incus.service kept sockets.target,
# and so sshd, from ever being reached.
check "box-firewall.service: nothing that the whole boot waits for waits for it (#330)" 1 "" \
  grep -E '^(Before=.*(\.socket|\.target)|DefaultDependencies=)' "$SYSD/box-firewall.service"
check "box-firewall.service: its restart brings back the Incus and the boxes that it held (#327)" 0 "" unit_has box-firewall.service Service \
  "ExecStartPost=-/usr/bin/systemctl --no-block start incus.service incus-startup.service incus-user.socket"
check "box-firewall.service: ...not before their failures are reset, which would fail incus.socket again (#327)" 1 "" \
  grep -E '^Wants=' "$SYSD/box-firewall.service"
check "box-firewall.service: ...but after it (#327)" 0 "reset-failed,start" \
  sh -c "sed -nE 's/^ExecStartPost=.*(reset-failed|start) .*/\\1/p' '$SYSD/box-firewall.service' | paste -sd,"
check "box-firewall.service: ...also right after refused starts of Incus (#327)" 0 "" unit_has box-firewall.service Service \
  "ExecStartPost=-/usr/bin/systemctl reset-failed incus.service incus.socket incus-startup.service incus-user.service incus-user.socket"
check "box-firewall.service: keeps the file for Incus through a restart (#327)" 0 "" unit_has box-firewall.service Service "RuntimeDirectoryPreserve=yes"
check "box-firewall.service: is never refused for running often (#312)" 0 "" unit_has box-firewall.service Unit "StartLimitIntervalSec=0"
check "box-firewall.service, incus drop-in: neither requires the other, nor does Incus want the firewall (#312, #327)" 1 "" \
  grep -E '^(Requires|BindsTo|Requisite)=|^Wants=.*box-firewall' "$SYSD/box-firewall.service" "$SYSD/incus.service.d/box.conf"
# shellcheck disable=SC2016  # expands in the child shell or stub
check "incus-user drop-in: a group opens nothing, and the list is set with each start of the socket (#354)" 0 "[Socket],SocketMode=0600,ExecStartPost=/usr/bin/setfacl -m g::- -M /etc/box/users.acl /var/lib/incus/unix.socket.user" \
  bash -c 'grep -v "^#" "$1" | paste -sd,' _ "$SYSD/incus-user.socket.d/box.conf"
check "incus drop-in: a VM killed for lack of memory leaves Incus alone (#342)" 0 "" unit_has incus.service.d/box.conf Service "OOMPolicy=continue"
check "docker drop-in: box's rules come back with each start of Docker (#330)" 0 "" unit_has docker.service.d/box.conf Service "ExecStartPost=-/usr/sbin/box-firewall --docker"
# nftables.service calls it whenever it has removed every rule: also when it is turned
# on for the first time, or stopped, which the unit itself cannot see.
for when in ExecStartPost ExecReload ExecStopPost; do
  check "nftables drop-in: box's rules are loaded again on $when, and nftables does not wait (#312)" 0 "" \
    unit_has nftables.service.d/box.conf Service "$when=-/usr/bin/systemctl --no-block restart box-firewall.service"
done
if command -v systemd-analyze >/dev/null 2>&1; then
  UV="$(mktemp -d)"
  # The script is not installed here, and a missing ExecStart is all this changes.
  sed 's#^ExecStart=.*#ExecStart=/bin/true#' "$SYSD/box-firewall.service" > "$UV/box-firewall.service"
  for u in nftables incus docker; do
    mkdir "$UV/$u.service.d"; printf '[Service]\nType=oneshot\nExecStart=/bin/true\n' > "$UV/$u.service"
    sed 's#=-/usr/sbin/box-firewall#=-/bin/true#' "$SYSD/$u.service.d/box.conf" > "$UV/$u.service.d/box.conf"
  done
  units_verify() { systemd-analyze verify "$UV"/*.service 2>&1 | grep -F "$UV"; }
  check "systemd takes every line of the unit and the drop-ins (#312)" 1 "" units_verify
  printf '[Service]\nWantedBy=multi-user.target\n' >> "$UV/box-firewall.service"
  check "...and names one in the wrong section (guards the check) (#312)" 0 "Unknown key" units_verify
  rm -rf "$UV"
else
  echo "skip: no systemd-analyze here to verify the units with (#312)"
fi
STD="$(mktemp -d)"
# The drill's own look at the stack, driven: the table with no rule in it is not one.
awk '/^  missing=""$/ { p = 1 } /^  if \[ -n "\$missing" \]; then$/ { p = 0 } p' "$ROOT/drill/drill.sh" > "$STD/phase-i"
# shellcheck disable=SC2016  # expands in the child shell
drill_missing() { bash -c 'incus() { :; }; sudo() { printf "chain forward {\ntype filter hook forward priority -200;\n%s\n}\n" "$R"; }
  R="$2"; . "$1"; echo "missing:$missing"' _ "$STD/phase-i" "$1"; }
check "drill: a stack whose tables have no drop is incomplete (#312)" 0 "missing: nft-box-to-box-drop nft-private-networks-drop" drill_missing ''
check "drill: ...and one with them is not (#312, #330)" 0 "" test "$(drill_missing 'meta ibrname "boxnet" meta obrname "boxnet" drop
iifname "boxnet" ip daddr { 10.0.0.0/8 } drop')" = missing:
# ...and what it says of an install.sh that ends in 3.
awk '/^  BOX_INSTALL_SOURCE="\$deb" bash/,/^  }$/' "$ROOT/drill/drill.sh" > "$STD/install"
# shellcheck disable=SC2016  # expands in the child shell
drill_install() { printf 'exit %s\n' "$1" > "$STD/install.sh"; deb=x CHECKOUT="$STD" bash -c '. "$1"; echo went on' _ "$STD/install"; }
check "drill: install.sh's exit 3 is a host setup that did not finish (#313)" 1 "host setup did not finish" drill_install 3
check "drill: ...any other failure is the install's (#313)" 1 "install failed" drill_install 1
check "drill: ...and 0 goes on (#313)" 0 "went on" drill_install 0
rm -rf "$STD" "$FWSHIM" "$WFW"

# UFW's own table, as doctor reads it: pure text → findings, the gw_squat_signature
# seam, extracted and driven against canned tables.
UFWFN="$(mktemp)"
awk '/^ufw_findings\(\) \{/,/^\}/' "$ROOT/drill/doctor.sh" > "$UFWFN"
check "ufw_findings: extracted from doctor.sh (guards the awk)" 0 "no DNS, no DHCP" cat "$UFWFN"
ufwsig()   { bash -c ". '$UFWFN'; ufw_findings \"\$1\"" _ "$1"; }
ufwsigs()  { ufwsig "$1" | grep -c .; }
U_NONE='Status: active
Default: deny (incoming), allow (outgoing), deny (routed)

22/tcp                     ALLOW IN    Anywhere'
U_IN='Anywhere on boxnet         ALLOW IN    Anywhere                   # box'
U_OUT='Anywhere                   ALLOW FWD   Anywhere on boxnet         # box'
check "ufw findings: box's two rules are all it needs (#330)" 0 "" test "$(ufwsig "$U_NONE"$'\n'"$U_IN"$'\n'"$U_OUT")" = ""
check "ufw findings: a UFW without them is two findings (#312)" 0 "2" ufwsigs "$U_NONE"
check "ufw findings: ...one without the way in, one (#312)" 0 "no DNS, no DHCP" ufwsig "$U_NONE"$'\n'"$U_OUT"
check "ufw findings: ...one without the way out, one (#312)" 0 "no internet" ufwsig "$U_NONE"$'\n'"$U_IN"
for k in "${U_IN/boxnet /boxnet9}"$'\n'"${U_OUT/boxnet /boxnet9}" "${U_IN/ALLOW/DENY }"$'\n'"${U_OUT/ALLOW/DENY }" "${U_IN/ Anywhere / 10.0.0.9 }"; do
  check "ufw findings: ...rules for another bridge, that deny, or for one address do not count: ${k%%  *} (#312)" 0 "2" ufwsigs "$U_NONE"$'\n'"$k"
done
check "ufw findings: ...nor does it miss them where the defaults allow (#312)" 0 "" test "$(ufwsig "${U_NONE/deny (incoming), allow (outgoing), deny/allow (incoming), allow (outgoing), allow}")" = ""
rm -f "$UFWFN"

# ---------------------------------------------------------------------------
# The drill's probe ledger (#153). drill.sh counted what it RAN and never how
# much it SHOULD have run, so a skipped phase reported a clean sweep — and that
# number is transcribed into drills/<version>.md as the evidence a release was
# proven. The ledger is a self-contained block in drill.sh precisely so it can
# be extracted and DRIVEN here: the drill itself needs real hardware, but the
# arithmetic that decides "this run was short" must not.
# ---------------------------------------------------------------------------
LEDGERFN="$(mktemp)"
awk '/^# >>> probe ledger/,/^# <<< probe ledger/' "$ROOT/drill/drill.sh" > "$LEDGERFN"
check "probe ledger: extracted from drill.sh (guards the awk)" 0 "PHASE_EXPECT" cat "$LEDGERFN"
check "probe ledger: the extracted block is valid bash" 0 "" bash -n "$LEDGERFN"

# Drive the block for real. `findings` is the one thing it assumes from the
# script around it, so the harness supplies it, exactly as the drill does.
led() { bash -c "set -u; findings=(); . '$LEDGERFN'; $1"; }
# A complete run: every phase emits what it declared.
FULL='PHASE_RAN=([I]=1 [A]=9 [B]=44 [G]=17 [C]=14 [E]=11 [X]=2 [D]=0 [T]=1)'

# shellcheck disable=SC2016  # the snippet is evaluated by led(), not here
check "probe ledger: the declared total is 99" 0 "[99]" led 'printf "[%s]" "$(ledger_declared)"'
# The number CONTRIBUTING and drills/README.md have quoted all along with
# nothing checking it. If a phase gains probes, both move together or this reds.
check "probe ledger: ...which is the contract CONTRIBUTING states" 0 "" \
  grep -qF '99-probe' "$ROOT/CONTRIBUTING.md"
# The README quotes the total too, and it was the ONE copy nothing checked —
# so it sat at "84 checks, 84 passing" through a cut that moved every other
# copy to 81. Driven off ledger_declared() like the rest, rather than a
# literal, so the next phase change moves it or reds here (#214).
#
# The DENOMINATOR is what drifted and the denominator is what is pinned. The
# numerator is a RESULT: drills/README.md's own worked example reads 80/81, so
# a guard demanding N-of-N would forbid the README from ever reporting a run
# that had a failure — asserting a thing this repo does not believe. It is
# still bounded: an integer, and never more than the ledger declares, because
# a run cannot pass more probes than exist (#214).
readme_quotes_the_total() {  # [<file>] — README.md unless a fixture says else
  ( set -u
    # shellcheck disable=SC2034  # skipped() appends to it; the block assumes it
    findings=()
    # shellcheck disable=SC1090  # the extracted ledger, written above
    . "$LEDGERFN"
    local f="${1:-$ROOT/README.md}" n pair d q c
    n="$(ledger_declared)"
    # Exactly one total, asserted before the one is read. The extraction below
    # takes 'head -1', so a SECOND '**N checks, N passing**' anywhere in the
    # file would go unchecked behind the first — a guard that silently reads
    # one of two copies is the same shape as an absence sweep over an empty
    # list, and the drift this exists for started with a copy nothing read.
    c="$(grep -cE '\*\*[0-9]+ checks, [0-9]+ passing\*\*' "$f")"
    # Both numbers out in one pass, split by parameter expansion rather than by
    # 'read': a bare 'read' under 'set -e' is what #111's repo-wide sweep
    # forbids, and it is right to — no match here must be a reported failure,
    # never a silent exit.
    pair="$(sed -n \
      "s/.*\*\*\([0-9]\{1,\}\) checks, \([0-9]\{1,\}\) passing\*\*.*/\1 \2/p" "$f" | head -1)"
    d="${pair%% *}"; q="${pair##* }"
    [ -n "$pair" ] \
      || { echo "$f quotes no '**N checks, N passing**' total at all"; exit 1; }
    [ "$c" = 1 ] \
      || { echo "$f quotes $c totals; only the first is checked"; exit 1; }
    [ "$d" = "$n" ] \
      || { echo "$f advertises $d checks; the ledger declares $n"; exit 1; }
    [ "$q" -le "$n" ] \
      || { echo "$f claims $q passing out of $n — more probes than exist"; exit 1; } )
}
check "probe ledger: ...and the total the README advertises (#214)" 0 "" \
  readme_quotes_the_total
# The guard's own test, on the axis the round moved it: the denominator is
# pinned and the numerator is free, so a run that HAD a failure is reportable.
RQPROBE="$(mktemp)"
printf 'currently **99 checks, 98 passing**\n' > "$RQPROBE"
check "probe ledger: ...and a run with a failure is still quotable, 98/99" 0 "" \
  readme_quotes_the_total "$RQPROBE"
printf 'currently **84 checks, 84 passing**\n' > "$RQPROBE"
check "probe ledger: ...while the drift that started this, 84/84, reds" 1 "advertises 84" \
  readme_quotes_the_total "$RQPROBE"
printf 'currently **99 checks, 101 passing**\n' > "$RQPROBE"
check "probe ledger: ...and so does passing more probes than exist" 1 "more probes than exist" \
  readme_quotes_the_total "$RQPROBE"
# The second copy, which 'head -1' would have read straight past: the first
# total is correct here and the guard must still red.
printf 'currently **99 checks, 98 passing**\nand elsewhere **84 checks, 84 passing**\n' > "$RQPROBE"
check "probe ledger: ...and a second total nothing would have read reds too" 1 "quotes 2 totals" \
  readme_quotes_the_total "$RQPROBE"
rm -f "$RQPROBE"

check "probe ledger: a complete run is short in nothing" 0 "[]" \
  led "$FULL; printf '[%s]' \"\$(ledger_short)\""
check "probe ledger: a complete run's floor is the declared total" 0 "[99]" \
  led "$FULL; printf '[%s]' \"\$(ledger_expected)\""

# THE regression. A phase that never executed used to be invisible: the pass
# count simply ended lower and exit 0 vouched for it.
check "probe ledger: a phase that never ran is named, not silently dropped" 0 "C(0/14)" \
  led "$FULL; PHASE_RAN[C]=0; printf '[%s]' \"\$(ledger_short)\""
check "probe ledger: ...and one missing probe inside a phase is named too" 0 "B(43/44)" \
  led "$FULL; PHASE_RAN[B]=43; printf '[%s]' \"\$(ledger_short)\""

# A floor, not an equality: adding a probe must not red the commit that adds it.
check "probe ledger: overshooting a phase is not a shortfall" 0 "[]" \
  led "$FULL; PHASE_RAN[B]=60; printf '[%s]' \"\$(ledger_short)\""

# A declared skip is honest — it lowers the expectation by exactly its probes
# and says so. The whole point is that the floor is never tuned down silently.
check "probe ledger: a declared skip lowers the floor by its probes" 0 "[85]" \
  led "$FULL; skipped C 14 'no isolation stack'; PHASE_RAN[C]=0; printf '[%s]' \"\$(ledger_expected)\""
check "probe ledger: ...so a declared skip is not a shortfall" 0 "[]" \
  led "$FULL; skipped C 14 'no isolation stack'; PHASE_RAN[C]=0; printf '[%s]' \"\$(ledger_short)\""
check "probe ledger: ...and it prints a SKIP line the record can carry" 0 "SKIP" \
  led "skipped C 14 'no isolation stack'"
check "probe ledger: ...which lands in findings, not only on the terminal" 0 "SKIP: no isolation stack" \
  led "skipped C 14 'no isolation stack' >/dev/null; printf '%s\n' \"\${findings[@]}\""
# An UNdeclared skip is still a shortfall. This is the line between the two.
check "probe ledger: an undeclared skip of the same phase still reds" 0 "C(0/14)" \
  led "$FULL; PHASE_RAN[C]=0; printf '[%s]' \"\$(ledger_short)\""

# DRILL_EXPECT raises the floor for an operator who knows the table is behind.
check "probe ledger: DRILL_EXPECT overrides the total floor" 0 "[104]" \
  led "DRILL_EXPECT=104; $FULL; printf '[%s]' \"\$(ledger_expected)\""

# ok/no must keep returning 0 — the file's SC2015 disable at the top rests on it.
check "probe ledger: tally returns 0 so ok/no still do" 0 "[0][0]" \
  led "PHASE=A; tally; printf '[%s]' \$?; PHASE=-; tally; printf '[%s]' \$?"
# A verdict emitted outside any ledgered phase means the table has drifted.
check "probe ledger: an unattributed verdict is surfaced, not swallowed" 0 "unattributed" \
  led "PHASE=-; tally; ledger_line"
check "probe ledger: the per-phase line is what a single total cannot say" 0 "B 44/44" \
  led "$FULL; ledger_line"

# The wiring, so the ledger cannot be left correct-but-unused.
ledger_keys_agree() {
  ( set -u
    # shellcheck disable=SC2034  # skipped() appends to it; the block assumes it
    findings=()
    # shellcheck disable=SC1090  # the extracted block, written just above
    . "$LEDGERFN"
    local k
    while read -r k; do
      [ "$k" = "-" ] && continue
      [ -n "${PHASE_EXPECT[$k]:-}" ] || { echo "phase header uses an undeclared key: $k"; exit 1; }
    done < <(grep -oE '^[[:space:]]*phase [A-Za-z-]+ ' "$ROOT/drill/drill.sh" | awk '{print $2}')
    for k in "${PHASE_ORDER[@]}"; do
      grep -qE "^[[:space:]]*phase $k " "$ROOT/drill/drill.sh" \
        || { echo "declared in the table but no phase opens it: $k"; exit 1; }
    done )
}
check "drill: the ledger's keys and the script's phase headers agree" 0 "" ledger_keys_agree
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "drill: the summary fails a short run instead of reporting a clean sweep" 0 "" \
  grep -qF 'no "the drill ran SHORT:' "$ROOT/drill/drill.sh"
# shellcheck disable=SC2016  # ditto
check "drill: the summary prints the denominator the record transcribes" 0 "" \
  grep -qF '%s/%s passed, %s failed' "$ROOT/drill/drill.sh"
# The two skips an operator meets most often. Either one silently short-counting
# is how a floor gets "tuned down to the weakest run" instead of held.
check "drill: a KVM-less host declares the VM probe it did not run" 0 "" \
  grep -qF 'skipped B 1 "no /dev/kvm' "$ROOT/drill/drill.sh"
check "drill: --keep-boxes declares the teardown probe it did not run" 0 "" \
  grep -qF 'skipped T 1 "--keep-boxes' "$ROOT/drill/drill.sh"

# A typo'd DRILL_EXPECT used to reach the arithmetic and leak a bash
# 'unbound variable' line into the summary. It failed safe; it did not explain.
check "probe ledger: a non-numeric DRILL_EXPECT is refused, and named" 2 \
  "DRILL_EXPECT must be a whole number, got: abc" \
  led "DRILL_EXPECT=abc; ledger_check_expect"
check "probe ledger: ...while a numeric one is accepted" 0 "" \
  led "DRILL_EXPECT=90; ledger_check_expect"
check "probe ledger: ...and an unset one is not an error" 0 "" led "ledger_check_expect"
# Refusing early is the whole point: an operator who typo'd it must find out
# before the drill starts formatting a host, not in the summary forty minutes on.
expect_guard_runs_first() {
  local guard first
  guard="$(grep -n '^ledger_check_expect || exit 2$' "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] || { echo "the DRILL_EXPECT guard is defined but never called"; return 1; }
  first="$(grep -nE '^[[:space:]]*phase [A-Za-z-]+ ' "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
  [ "$guard" -lt "$first" ] || { echo "the guard runs at $guard, after the first phase at $first"; return 1; }
}
check "drill: the DRILL_EXPECT guard is called, and before the first phase" 0 "" \
  expect_guard_runs_first

# ---------------------------------------------------------------------------
# The exit path, EXECUTED (#153). Everything above proves the ledger's
# arithmetic and that the summary's lines are written. Neither proves the drill
# LEAVES non-zero when it ran short — and an exit status is the whole of #153's
# central criterion, so grep is not evidence for it: replacing the final
# `[ "$fail" -eq 0 ]` with unconditional success passed every check above.
#
# So compose the four extracted blocks — verdicts, ledger, record, summary —
# into the runnable skeleton of a drill that has finished, and run it. The exit
# status asserted below is the real one, produced by the real gate. The record
# block is composed in even where a scenario emits no record (#152): the point
# of the skeleton is that it is the script's actual tail, and a tail assembled
# from three of its four blocks is a different tail.
# ---------------------------------------------------------------------------
VERDFN="$(mktemp)"; SUMFN="$(mktemp)"; RECFN="$(mktemp)"
awk '/^# >>> drill verdicts/,/^# <<< drill verdicts/' "$ROOT/drill/drill.sh" > "$VERDFN"
awk '/^# >>> ledger summary/,/^# <<< ledger summary/' "$ROOT/drill/drill.sh" > "$SUMFN"
awk '/^# >>> drill record/,/^# <<< drill record/'     "$ROOT/drill/drill.sh" > "$RECFN"
check "drill summary: the verdict helpers extract (guards the awk)" 0 "pass=\$((pass + 1))" \
  cat "$VERDFN"
check "drill summary: the summary extracts (guards the awk)" 0 "the drill ran SHORT:" cat "$SUMFN"
# The gate must be INSIDE the extracted window, or the scenarios below run an
# exit path that is not the script's. This is what stops the hole reopening by
# the gate simply moving out from under the marker.
# shellcheck disable=SC2016  # a literal in the target file
check "drill summary: ...with the exit gate inside the window, not below it" 0 "" \
  grep -qF '[ "$fail" -eq 0 ]' "$SUMFN"

# Run the composed skeleton. $1 is the state a finished drill would be in.
# RECORD empty is a drill run without --emit-record, which is still the common
# case; the scenarios that DO emit one set it, further down.
run_summary() {
  # The settings the block documents itself as assuming, and no more: a skeleton
  # that supplied extras would prove the tail runs on a state the script never
  # produces. CHECKOUT and BOX_SHARE joined RECORD and KEEP when the tree
  # stopped being a repo/ref pair and the install root stopped being a
  # hard-coded $HOME path (#225); TREE_DIRTY joined them when the tree's
  # dirtiness stopped being re-read at summary time and became a fact the
  # preflight latched and the re-exec carried here (round 2, #225) — which is
  # exactly why the summary can no longer derive it and must be handed it.
  # CHECKOUT and BOX_SHARE are placeholders and neither is read: RECORD is
  # empty, so nothing in these scenarios collects a record. The scenarios that
  # DO emit one, further down, pass real fixtures.
  bash -c "set -u; . '$VERDFN'; . '$LEDGERFN'; . '$RECFN'
    RECORD=''; CHECKOUT=/nonexistent/checkout; BOX_SHARE=/nonexistent/install; KEEP=0
    TREE_DIRTY=0
    $1; . '$SUMFN'"
}
summary_lacks() {   # 0 when the composed run does NOT say $1
  local needle="$1"; shift
  ! run_summary "$1" 2>&1 | grep -qF -e "$needle"
}
COMPLETE="$FULL; pass=99; fail=0"

check "drill summary: a complete run reports 99/99 and EXITS 0" 0 "99/99 passed, 0 failed" \
  run_summary "$COMPLETE"

# THE regression, end to end. Phase C never executed: 62 verdicts, none of them
# failing, and the drill used to leave here 0 with "62 passed, 0 failed" on the
# line an operator transcribes into drills/<version>.md as proof.
check "drill summary: a phase that never ran EXITS NON-ZERO" 1 "the drill ran SHORT:" \
  run_summary "$COMPLETE; PHASE_RAN[C]=0; pass=85"
check "drill summary: ...naming the short phase, against the full denominator" 1 \
  "short in: C(0/14)" run_summary "$COMPLETE; PHASE_RAN[C]=0; pass=85"
check "drill summary: ...and the record carries 85/99, not a clean 85" 1 \
  "85/99 passed, 1 failed" run_summary "$COMPLETE; PHASE_RAN[C]=0; pass=85"
# The verdict names both roads to a short phase, not just the commoner one.
check "drill summary: ...and does not diagnose 'never ran' as the only cause" 1 \
  "or failed before emitting the rest" run_summary "$COMPLETE; PHASE_RAN[C]=0; pass=85"

# A DECLARED skip is the line between honest and tuned-down: same 62 verdicts,
# but the run said which nine it was not going to emit, and why.
check "drill summary: a declared skip lowers the floor and EXITS 0" 0 \
  "85/85 passed, 0 failed" \
  run_summary "$COMPLETE; skipped C 14 'no isolation stack'; PHASE_RAN[C]=0; pass=85"
check "drill summary: ...and the SKIP survives into the findings block" 0 \
  "SKIP: no isolation stack" \
  run_summary "$COMPLETE; skipped C 14 'no isolation stack'; PHASE_RAN[C]=0; pass=85"

# The other road to non-zero: nothing short, one thing genuinely failed. Both
# roads have to work, and the second must not be reported as the first.
check "drill summary: a complete run with one real FAIL EXITS NON-ZERO" 1 \
  "98/99 passed, 1 failed" run_summary "$COMPLETE; pass=98; fail=1"
check "drill summary: ...and is not mislabelled as a short run" 0 "" \
  summary_lacks "the drill ran SHORT:" "$COMPLETE; pass=98; fail=1"

# ---------------------------------------------------------------------------
# The record emitter (#152). drills/README.md asks a record for six things and
# drill.sh printed none of them in that shape, so every record was retyped by
# hand out of coloured terminal output at the end of a forty-minute run — and
# two fields (the shared run ID, the wall clock) did not exist to retype.
#
# Same doctrine as the ledger above it: the emitter is a self-contained block
# precisely so the SHAPE of a record can be driven on a host with no Incus, no
# drill and no network. record_collect() touches the world; record_write()
# touches nothing but the REC_* set, which is what makes it assertable here.
# ---------------------------------------------------------------------------
check "drill record: extracted from drill.sh (guards the awk)" 0 "record_write" cat "$RECFN"
check "drill record: the extracted block is valid bash" 0 "" bash -n "$RECFN"

RECWORK="$(mktemp -d)"; RECOUT="$RECWORK/emitted.md"
# The block assumes the verdict helpers and the ledger, and nothing else — so
# the harness supplies exactly those, exactly as the drill does.
rec() { bash -c "set -u; . '$VERDFN'; . '$LEDGERFN'; . '$RECFN'; $1"; }

# Two fixtures, because record_collect now takes both halves of what a record
# describes: the CHECKOUT it drilled and the INSTALL ROOT the tree landed in
# (#225). Neither is inferred from the environment any more — the checkout used
# to be a repo/ref pair off the command line and the install root a hard-coded
# $HOME path, and each was wrong for a case that actually happened.
RECGIT="$RECWORK/checkout"
git init -q "$RECGIT"
git -C "$RECGIT" symbolic-ref HEAD refs/heads/trunk
git -C "$RECGIT" config user.email drill@example.invalid
git -C "$RECGIT" config user.name drill
git -C "$RECGIT" config commit.gpgsign false
git -C "$RECGIT" remote add origin https://github.com/heavy-duty/box.git
: > "$RECGIT/tracked"
git -C "$RECGIT" add tracked
git -C "$RECGIT" commit -q -m 'the commit a record names'
# Read with git, asserted against the function: the criterion is that the two
# agree, so writing the SHA here by hand would assert the fixture and not the
# measurement.
RECGITSHA="$(git -C "$RECGIT" rev-parse --short=7 HEAD)"
RECGITREF="$(git -C "$RECGIT" rev-parse --abbrev-ref HEAD)"

RECNOTGIT="$RECWORK/not-a-checkout"; mkdir -p "$RECNOTGIT"
RECINST="$RECWORK/install-root"; mkdir -p "$RECINST"
printf '9.9.9\n' > "$RECINST/VERSION"

check "drill record: the version is read from the install root it is given" 0 \
  "[9.9.9]" rec "printf '[%s]' \"\$(record_version '$RECINST')\""
check "drill record: ...and an install root with no tree is 'unknown', not blank" 0 \
  "[unknown]" rec "printf '[%s]' \"\$(record_version '$RECWORK/nothing-here')\""

# --- the run ID, which had no mechanism at all before this ------------------
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: the default run ID is drill-<version>-<date>-01" 0 \
  "[drill-9.9.9-20260721-01]" rec 'printf "[%s]" "$(record_run_id 9.9.9 20260721)"'
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...and record_collect derives it from the collected date" 0 \
  "[drill-9.9.9-20260721-01]" \
  rec "REC_VERSION=9.9.9; REC_DATE=2026-07-21; record_collect '$RECGIT' '$RECINST' 0 0; printf '[%s]' \"\$REC_RUN_ID\""
# An ID passed in is the release set's shared one and must survive collection
# untouched — three repos reconciling on it is the entire reason it exists.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...but a pinned run ID is never regenerated" 0 "[drill-shared-42]" \
  rec "REC_RUN_ID=drill-shared-42; REC_VERSION=9.9.9; REC_DATE=2026-07-21; record_collect '$RECGIT' '$RECINST' 0 0; printf '[%s]' \"\$REC_RUN_ID\""

# --- the wall clock, the other field that did not exist ---------------------
# drills/README.md's worked example writes "41 minutes wall clock"; 2460s is it.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: seconds become the phrase the worked example uses" 0 \
  "[41 minutes wall clock]" rec 'printf "[%s]" "$(record_wallclock 2460)"'
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...rounded to the nearest minute, not truncated" 0 "[42 minutes" \
  rec 'printf "[%s]" "$(record_wallclock 2490)"'
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...and a sub-minute run is not '0 minutes'" 0 "[under a minute" \
  rec 'printf "[%s]" "$(record_wallclock 30)"'
# An unmeasured clock says so. Guessing here would put a fabricated duration in
# the one artifact whose whole job is to be believed months later.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: an unmeasured clock is stated, never guessed" 0 \
  "[wall clock not measured]" rec 'printf "[%s]" "$(record_wallclock "")"'
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...and neither is a mangled one" 0 "[wall clock not measured]" \
  rec 'printf "[%s]" "$(record_wallclock abc)"'

# --- the three fields, MEASURED off the checkout (#225) ---------------------
# record_sha() and two shims lived here: a fake git answering `ls-remote` and a
# fake curl answering the commits API, with a peeled-ref fixture for annotated
# tags. All of it existed because the drill installed over the network and knew
# its subject only as a repo/ref pair somebody typed — so the pair had to be
# expanded by a REMOTE, and every branch of that expansion described what had
# been requested rather than what ran. The subject is the checkout now and the
# three fields are read off it, so the fixture is a REAL git repository: what is
# under test is git's own answer, and a shim inventing one would prove nothing
# about a tree.
check "drill tree: the SHA is what 'git rev-parse HEAD' says in that checkout" 0 \
  "[$RECGITSHA]" rec "printf '[%s]' \"\$(record_tree_sha '$RECGIT')\""
check "drill tree: the ref is what 'git rev-parse --abbrev-ref HEAD' says" 0 \
  "[$RECGITREF]" rec "printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
check "drill tree: ...which is the branch, not a default anybody guessed" 0 "[trunk]" \
  rec "printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
# A release candidate is most often drilled from a detached HEAD (`git checkout
# <tag>`), where --abbrev-ref answers the literal string HEAD. 'HEAD' names no
# tree to a reader six months later; the word for it does, and the SHA beside it
# is the fact that carries there anyway.
check "drill tree: a detached HEAD is named as one, never recorded as 'HEAD'" 0 \
  "[detached]" rec "git -C '$RECGIT' checkout -q --detach >/dev/null 2>&1
                    printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
check "drill tree: ...and the SHA is unchanged by the detach" 0 "[$RECGITSHA]" \
  rec "printf '[%s]' \"\$(record_tree_sha '$RECGIT')\""
# A candidate is detached ONTO something. drills/README.md's release procedure
# is `git checkout release/0.10.0` then drill, and that tag is the name the
# retired --ref flag used to be handed — so the record keeps saying it rather
# than falling back to the word for having no name at all (round 1, #225).
git -C "$RECGIT" tag v0.0.1-drilltest
check "drill tree: a detached HEAD exactly on a tag records the TAG" 0 \
  "[v0.0.1-drilltest]" \
  rec "printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
# Only an EXACT match. `describe` would happily answer "two commits past the
# tag" for a tree that is not the tag, and a record that blurs the two is worse
# than one that admits the tree has no name.
check "drill tree: ...but a commit PAST the tag is 'detached', not the tag" 0 \
  "[detached]" \
  rec "git -C '$RECGIT' commit -q --allow-empty -m past >/dev/null 2>&1
       printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
git -C "$RECGIT" tag -d v0.0.1-drilltest >/dev/null
git -C "$RECGIT" checkout -q trunk
# A BRANCH still wins outright: --abbrev-ref answers, and no tag is consulted.
git -C "$RECGIT" tag v0.0.2-drilltest
check "drill tree: a branch checkout still records the branch, tag or no tag" 0 \
  "[trunk]" rec "printf '[%s]' \"\$(record_tree_ref '$RECGIT')\""
git -C "$RECGIT" tag -d v0.0.2-drilltest >/dev/null

# The repository, off origin. The record has always carried owner/repo, so the
# four URL shapes git hands out reduce to it and old records stay comparable.
# A FORK is the case this was measured on: the 0.10.0 candidate lived on
# andriujoseba/box, and a record that could not say so is the defect.
check "drill tree: an https origin becomes owner/repo" 0 "[heavy-duty/box]" \
  rec "printf '[%s]' \"\$(record_tree_repo '$RECGIT')\""
recrepo() {   # recrepo <url> → what that origin is recorded as
  git -C "$RECGIT" remote set-url origin "$1"
  rec "printf '[%s]' \"\$(record_tree_repo '$RECGIT')\""
}
check "drill tree: ...and so does an https origin with no .git suffix" 0 \
  "[heavy-duty/box]" recrepo https://github.com/heavy-duty/box
check "drill tree: ...and an scp-style ssh remote, which is how a fork is cloned" 0 \
  "[andriujoseba/box]" recrepo git@github.com:andriujoseba/box.git
check "drill tree: ...and an ssh:// URL" 0 "[andriujoseba/box]" \
  recrepo ssh://git@github.com/andriujoseba/box.git
# USERINFO. A clone made by CI or a credential helper carries user[:token]@ in
# front of the host, and it is still GitHub. A version of this that prefix-
# matched whole URLs classified these as private hosts and wrote them VERBATIM
# into drills/<version>.md — a committed file — so a token in an origin URL
# became a token in git history. None of the four shapes above carries userinfo,
# which is exactly why none of them caught it (round 1, #225).
check "drill tree: an https origin with a user still reduces to owner/repo" 0 \
  "[heavy-duty/box]" recrepo https://someuser@github.com/heavy-duty/box.git
check "drill tree: ...and one carrying a TOKEN, which is the leak" 0 \
  "[heavy-duty/box]" \
  recrepo https://x-access-token:ghp_notarealtoken@github.com/heavy-duty/box.git
check "drill tree: ...and an scp-style remote whose user is not 'git'" 0 \
  "[andriujoseba/box]" recrepo someuser@github.com:andriujoseba/box.git
check "drill tree: ...and an ssh:// URL with no user at all" 0 \
  "[andriujoseba/box]" recrepo ssh://github.com/andriujoseba/box.git
# The property is not "no github.com credential reaches a record", it is that NO
# credential does: a private host's URL is carried verbatim, and verbatim used to
# include the token. So the verbatim arm is rebuilt from the URL's own parts —
# scheme, host, path, everything the record wants — minus the userinfo.
norecred() {   # norecred <url> <secret> — 0 when <secret> is NOT in the field
  local out; out="$(recrepo "$1")"
  case "$out" in
    *"$2"*) echo "the record field carries the credential: $out"; return 1 ;;
  esac
  printf '%s' "$out"
}
check "drill tree: a private host keeps its scheme, host and path" 0 \
  "[https://git.example.invalid/mirrors/box.git]" \
  norecred https://ci:s3cr3t@git.example.invalid/mirrors/box.git s3cr3t
check "drill tree: ...and a GitHub token cannot reach the field either" 0 "" \
  norecred https://x-access-token:ghp_notarealtoken@github.com/heavy-duty/box.git \
  ghp_notarealtoken
# Anything that is not GitHub is carried VERBATIM. Mangling a path or a private
# host into owner/repo would put a repository in the record that does not exist.
check "drill tree: a non-GitHub remote is recorded verbatim, not mangled" 0 \
  "[/srv/mirrors/box.git]" recrepo /srv/mirrors/box.git
check "drill tree: ...and so is an ssh:// one on a private host" 0 \
  "[ssh://git.example.invalid/mirrors/box.git]" \
  recrepo ssh://git@git.example.invalid/mirrors/box.git
# The host is matched case-INSENSITIVELY, hostnames being case-insensitive: a
# `GitHub.com` origin is the same host, and carrying it verbatim would put a
# record beside its siblings that no longer compares with them (round 2, #225).
check "drill tree: the host match ignores case, as hostnames do" 0 \
  "[heavy-duty/box]" recrepo https://GitHub.com/heavy-duty/box.git
check "drill tree: ...and that does not loosen the exact-host match" 0 \
  "[https://github.com.evil.invalid/heavy-duty/box.git]" \
  recrepo https://github.com.evil.invalid/heavy-duty/box.git
# A trailing slash after the suffix. '.git' was stripped first and found nothing
# at the end to strip, so the record carried 'heavy-duty/box.git' — the slash
# comes off first now (round 2, #225).
check "drill tree: a trailing slash after '.git' does not survive into the field" 0 \
  "[heavy-duty/box]" recrepo https://github.com/heavy-duty/box.git/
# A GitHub URL with NO PATH reduces to nothing, and nothing is not a reduction:
# an empty field in a record reads as a formatting slip rather than a fact, and
# this function's other absence ('no origin remote') is a stated one. So it
# falls to the verbatim arm like any other URL that does not reduce — and is
# credential-stripped there exactly the same way (round 2, #225).
check "drill tree: a pathless GitHub origin is never an empty field" 0 \
  "[https://github.com]" recrepo https://github.com
check "drill tree: ...and its credential does not survive the fallback" 0 "" \
  norecred https://someuser:pw123@github.com pw123
git -C "$RECGIT" remote set-url origin https://github.com/heavy-duty/box.git
# No origin at all is stated rather than left blank: a blank field in a record
# reads as a formatting slip, and this one is a fact about the checkout.
RECNOORIGIN="$RECWORK/no-origin"
git init -q "$RECNOORIGIN"
check "drill tree: a checkout with no origin says so" 0 "[no origin remote]" \
  rec "printf '[%s]' \"\$(record_tree_repo '$RECNOORIGIN')\""

# --- dirty, the one new failure mode co-location introduces (D5, #225) ------
# Exit 0 means DIRTY, so the caller reads the function as the question it asks.
check "drill tree: a clean checkout is not dirty" 1 "" \
  rec "record_tree_dirty '$RECGIT'"
check "drill tree: a modified tracked file is dirty, and is NAMED" 0 " tracked" \
  rec "printf x >> '$RECGIT/tracked'; record_tree_dirty '$RECGIT'"
git -C "$RECGIT" checkout -q -- tracked
# An untracked file counts. install.sh copies the whole tree, so it is in the
# box that ran, and it is not in the commit the record names either — which is
# the entire test, and the one a --porcelain reading limited to tracked files
# would fail.
check "drill tree: an untracked file is dirty too — install.sh ships it" 0 "stray" \
  rec "touch '$RECGIT/stray'; record_tree_dirty '$RECGIT'"
rm -f "$RECGIT/stray"
check "drill tree: ...and the checkout is clean again once it is gone" 1 "" \
  rec "record_tree_dirty '$RECGIT'"

# --- a tree git cannot read ------------------------------------------------
# Every function above has a soft answer for one, and each of those is a record
# that says less than it appears to. record_tree_is_git is what the preflight
# asks first so the soft answers are never reached in a real run.
check "drill tree: a directory that is not a checkout is not one" 1 "" \
  rec "record_tree_is_git '$RECNOTGIT'"
check "drill tree: ...and the real checkout is" 0 "" \
  rec "record_tree_is_git '$RECGIT'"
check "drill tree: an unreadable tree's SHA is 'unresolved', never blank" 0 \
  "[unresolved]" rec "printf '[%s]' \"\$(record_tree_sha '$RECNOTGIT')\""

# --- the path guard, which runs BEFORE the host is formatted ----------------
check "drill record: no --emit-record is not an error" 0 "" rec 'record_check_path ""'
check "drill record: a writable path is accepted" 0 "" rec "record_check_path '$RECWORK/new.md'"
check "drill record: a missing directory is refused, and named" 2 "no such directory" \
  rec "record_check_path '$RECWORK/nope/rec.md'"
# THE guard that matters. The emitted file is a skeleton the operator writes
# prose into, and that edited file is the release evidence the gate reads. A
# second run pointed at it would eat exactly the judgement calls that make it
# evidence — so it does not get to, and it finds out at startup rather than
# forty minutes in.
printf 'a hand-edited record\n' > "$RECWORK/taken.md"
check "drill record: an existing record is never overwritten" 2 "already exists" \
  rec "record_check_path '$RECWORK/taken.md'"
check "drill record: ...and the refusal says why that matters" 2 "destroys the judgement" \
  rec "record_check_path '$RECWORK/taken.md'"
: > "$RECWORK/empty.md"
check "drill record: ...while an empty file is not a record and may be used" 0 "" \
  rec "record_check_path '$RECWORK/empty.md'"

# --- one candidate ref, and no pin to read off a stamp ----------------------
# What lived here was the converger pin: read off the mint's own stamp (#150,
# #103) because the environment could no longer answer, driven against a shim
# incus, and carried into the reproduce-prefix. #214 removed the installation,
# the stamp and the variable, so the assertions invert — the record names box's
# ref alone, and reaches for nothing else.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: collects no converger repo (#214)" 0 "[]" \
  rec "record_collect '$RECGIT' '$RECINST' 0 0; printf '[%s]' \"\${REC_RIG_REPO:-}\""
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: collects no converger ref (#214)" 0 "[]" \
  rec "record_collect '$RECGIT' '$RECINST' 0 0; printf '[%s]' \"\${REC_RIG_REF:-}\""
# The pin environment cannot reach the record either. It used to be the first
# fallback record_collect consulted; a run that still honoured it would put a
# variable box never read into the reproduction of a run that never used it.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: a set pin in the environment is not collected (#214)" 0 "[]" \
  rec "export RIG_REPO=you/rig RIG_REF=topic; record_collect '$RECGIT' '$RECINST' 0 0; printf '[%s%s]' \"\${REC_RIG_REPO:-}\" \"\${REC_RIG_REF:-}\""
# The invocation still has to reproduce the run, so the flags and DRILL_EXPECT
# stay; what leaves is the pin, because a prefix naming a variable box does not
# read would claim a dependency box does not have.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: the invocation carries no converger pin (#214)" 0 \
  "bash drill/drill.sh" \
  rec "export RIG_REF=topic; record_collect '$RECGIT' '$RECINST' 0 0; printf '%s' \"\$REC_INVOCATION\""
INVF="$(mktemp)"
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
rec "export RIG_REPO=you/rig RIG_REF=topic; record_collect '$RECGIT' '$RECINST' 0 0; printf '%s' \"\$REC_INVOCATION\"" > "$INVF" 2>/dev/null
check "drill record: ...not even one set in the environment (#214)" 1 "" \
  grep -qE 'RIG_RE(PO|F)=' "$INVF"
check "drill record: ...and 'unresolved' is never put in a command line (#150)" 1 "" \
  grep -q unresolved "$INVF"
# DRILL_EXPECT is the one env pin left, and it must have survived the removal
# of the two beside it.
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: DRILL_EXPECT still reaches the invocation (#153)" 0 \
  "DRILL_EXPECT=90 bash drill/drill.sh" \
  rec "export DRILL_EXPECT=90; record_collect '$RECGIT' '$RECINST' 0 0; printf '%s' \"\$REC_INVOCATION\""
rm -f "$INVF"
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: ...and --keep-boxes, which changes what was drilled" 0 "--keep-boxes" \
  rec "record_collect '$RECGIT' '$RECINST' 1 0; printf '%s' \"\$REC_INVOCATION\""

# --- what record_collect MEASURES (D4, #225) --------------------------------
# The three fields the issue exists for, end to end: not the readers in
# isolation, but what a collection off a real checkout actually puts in the
# REC_* set. These used to be $1 and $2 echoed back — the record described the
# arguments the run was given, which is the property drills/README.md says makes
# a record prove nothing later.
collected() {   # collected <field> [snippet] [tree-dirty] → that field, off the fixture
  rec "${2:-}
       record_collect '$RECGIT' '$RECINST' 0 ${3:-0}
       printf '[%s]' \"\$$1\""
}
check "drill record: the collected SHA is the checkout's HEAD" 0 "[$RECGITSHA]" \
  collected REC_TREE_SHA
check "drill record: the collected ref is the checkout's branch" 0 "[$RECGITREF]" \
  collected REC_TREE_REF
check "drill record: the collected repo is the checkout's origin" 0 "[heavy-duty/box]" \
  collected REC_TREE_REPO
# Every field stays pinnable, which is what lets this suite drive record_write
# on a host with no drill: collection fills only what is not already set.
check "drill record: a pinned field is still never overwritten by collection" 0 \
  "[pinned/repo]" collected REC_TREE_REPO 'REC_TREE_REPO=pinned/repo;'

# The dirty stamp, and the whole price of --allow-dirty. A record naming a
# commit that is not what ran is the same untruth this issue closes, so the
# field that names it stops naming a branch anybody can check out.
#
# The fact arrives as an ARGUMENT now and is not re-read here (round 2, #225):
# collection runs at the end of a forty-minute drill and the tree it can see by
# then is not the one that was installed. The fixture is still dirtied, because
# the SHA the stamp is built from is read off it — what moved is WHO measured
# the dirtiness, and that measurement is driven against the latch below.
dirty_collected() {   # dirty_collected <field> → that field, off a DIRTY fixture
  printf 'uncommitted\n' >> "$RECGIT/tracked"
  collected "$1" '' 1
  git -C "$RECGIT" checkout -q -- tracked
}
check "drill record: a dirty checkout stamps the ref field '-dirty'" 0 \
  "[$RECGITSHA-dirty]" dirty_collected REC_TREE_REF
check "drill record: ...and the SHA beside it is still the commit it diverged from" 0 \
  "[$RECGITSHA]" dirty_collected REC_TREE_SHA
# ...and the invocation says so too, for the reason --keep-boxes is in it: both
# change what was drilled. Read off the TREE and not off the flag, like every
# other field here.
check "drill record: ...and the reproducing command carries --allow-dirty" 0 \
  "--allow-dirty" dirty_collected REC_INVOCATION
clean_invocation_is_dirty() { collected REC_INVOCATION | grep -q -- --allow-dirty; }
check "drill record: a clean checkout's command carries no --allow-dirty" 1 "" \
  clean_invocation_is_dirty

# THE TRANSITION (round 2, #225). The fixture below is CLEAN at this moment and
# the latched fact says the tree was dirty when install.sh copied it — which is
# what a run looks like when the operator stashes or commits during the forty
# minutes. Collection used to re-ask git here and believe the answer, so the
# record named a clean branch, dropped --allow-dirty from the line that claims
# to reproduce the run, and described a checkout nobody had installed. The two
# checks below fail on that version and pass on this one; the suite covered
# dirty-at-collection and clean-at-collection but never the step between them.
check "drill record: a tree cleaned MID-DRILL still stamps what was installed" 0 \
  "[$RECGITSHA-dirty]" collected REC_TREE_REF '' 1
check "drill record: ...and its reproducing command still carries --allow-dirty" 0 \
  "--allow-dirty" collected REC_INVOCATION '' 1
# ...and the converse, so the fix is a carried FACT and not a stamp welded on:
# a tree dirtied after the install was measured clean records a clean ref.
dirtied_after_install() {   # <field> → that field for a tree dirtied mid-drill
  printf 'uncommitted\n' >> "$RECGIT/tracked"
  collected "$1" '' 0
  git -C "$RECGIT" checkout -q -- tracked
}
check "drill record: a tree dirtied AFTER the install records the clean ref" 0 \
  "[$RECGITREF]" dirtied_after_install REC_TREE_REF

# --- the record itself ------------------------------------------------------
# A finished drill, pinned so every field is assertable. record_collect fills
# only what is not already set, which is what lets a test pin the world away.
RECSTATE="PHASE_RAN=([I]=1 [A]=9 [B]=44 [G]=17 [C]=14 [E]=11 [X]=2 [D]=0 [M]=10 [T]=1)
REC_VERSION=9.9.9; REC_DATE=2026-07-21; REC_HOST='bare Debian 13, Incus 6.0.2'
REC_RUN_ID=drill-9.9.9-20260721-01; REC_TREE_SHA=abc1234
REC_TREE_REF=release/9.9.9; REC_TREE_REPO=heavy-duty/box
REC_ELAPSED=2460; record_collect '$RECGIT' '$RECINST' 0 0"
emit() {   # emit <state> → the record that state produces, on stdout
  rm -f "$RECOUT"
  rec "$RECSTATE; $1; record_write '$RECOUT'" >/dev/null 2>&1
  cat "$RECOUT" 2>/dev/null
}
CLEAN='pass=99; fail=0'

# drills/README.md:34-42 asks for six things. One check each, because a record
# missing one of them is the hand-transcription this replaces, reintroduced.
check "drill record: names the version, as the filename must match" 0 \
  "# Release drill — 9.9.9" emit "$CLEAN"
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: carries the run ID the sibling repos reconcile on" 0 \
  '**Run ID:** `drill-9.9.9-20260721-01`' emit "$CLEAN"
check "drill record: names the host — 'real hardware' is the claim" 0 \
  "**Host:** bare Debian 13, Incus 6.0.2" emit "$CLEAN"
check "drill record: dates the run" 0 "**Date:** 2026-07-21" emit "$CLEAN"
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill record: pins box's candidate ref TO A SHA" 0 \
  'box `release/9.9.9` @ `abc1234`' emit "$CLEAN"
# ...and box's is the ONLY candidate ref the record names now (#214). The
# second row said which converger the mint had installed; box installs none, so
# a row there would be a combination nobody drilled being claimed as one.
# Called from THIS shell: emit() is not exported, and a 127 from a child would
# satisfy an absence assertion by never having run. Counted rather than
# absence-grepped, because box's own row has the same shape as the one that
# left — an absence assertion here would have to exclude 'box' by name and
# would then go green on any THIRD row somebody adds.
record_ref_rows() { emit "$1" | grep -cE '^  - [a-z]+ `'; }
check "drill record: names exactly ONE candidate ref — box's (#214)" 0 "1" \
  record_ref_rows "$CLEAN"
check "drill record: says what ran, as a command that reproduces it" 0 \
  'bash drill/drill.sh' emit "$CLEAN"
# ...and the command names no tree, which is the point rather than an omission:
# the tree is the checkout, so the reproduction is the quickstart's own two
# lines run from the commit the field above names. A --repo/--ref pair here
# described what had been REQUESTED and could differ from what ran (#225).
record_invocation_names_a_tree() { emit "$1" | grep -qE '^`.*--(repo|ref) '; }
check "drill record: ...and names no repo or ref in it, there being none to get wrong" \
  1 "" record_invocation_names_a_tree "$CLEAN"
check "drill record: gives the numbers and the wall clock" 0 \
  "**99/99 passed, 0 failed.** 41 minutes wall clock." emit "$CLEAN"
check "drill record: carries the per-phase ledger a single total cannot say" 0 \
  "B 44/44" emit "$CLEAN"
check "drill record: states the floor and the table's total as two facts" 0 \
  "Probe floor: 99 expected this run; the table declares 99." emit "$CLEAN"
# DRILL_EXPECT can raise the floor above the table, and the record must not read
# that as an error — the operator is deliberately demanding more than the table.
check "drill record: ...which stays readable when DRILL_EXPECT raises the floor" 0 \
  "Probe floor: 100 expected this run; the table declares 99." \
  emit "DRILL_EXPECT=100; $CLEAN"
# The record is pasted into a file and read months later. Escape codes in it are
# the peculiar thing this issue found: every script emitted ANSI unconditionally.
# Emitted here rather than read from the check above, so the assertion owns the
# file it grades and a reordering cannot quietly grade a stale one.
emit "$CLEAN; no 'a coloured failure' >/dev/null" >/dev/null
check "drill record: contains no ANSI, whatever the terminal was" 1 "" \
  grep -q $'\033' "$RECOUT"

# THE thing the harness must not do. A generated file that reads like a finished
# one invites exactly the transcription-free confidence the last two waivers
# were written under, so it says what it is — in rendered text, not an HTML
# comment nobody sees.
check "drill record: says out loud that it is a draft, not a record" 0 \
  "Draft — a generated skeleton" emit "$CLEAN"
check "drill record: ...and says the judgement is the operator's to write" 0 \
  "a judgement it must not fabricate" emit "$CLEAN"

# THE #153 regression, in the artifact #153 exists to protect. A run that emitted
# 62 of 71 and failed none is not "62/62 passed" — and the record is precisely
# where that fraction used to get written down as proof a release was drilled.
check "drill record: a short run's denominator is the FLOOR, not what ran" 0 \
  "**85/99 passed" emit "pass=85; fail=0; PHASE_RAN[C]=0"
check "drill record: ...and the short phase is named in it" 0 "C 0/14" \
  emit "pass=85; fail=0; PHASE_RAN[C]=0"
# A DECLARED skip is the honest half: the floor moves, and the record says which
# probes were not expected and why — recorded as skipped, never as passing.
check "drill record: a declared skip lowers the record's denominator" 0 \
  "**85/85 passed" emit "pass=85; fail=0; PHASE_RAN[C]=0; skipped C 14 'no isolation stack' >/dev/null"
check "drill record: ...and the skip is recorded AS a skip, beside the failures" 0 \
  "- SKIP: no isolation stack" \
  emit "pass=85; fail=0; PHASE_RAN[C]=0; skipped C 14 'no isolation stack' >/dev/null"
check "drill record: ...and the waived probes are visible in the ledger line" 0 \
  "14 waived by declared skips" \
  emit "pass=85; fail=0; PHASE_RAN[C]=0; skipped C 14 'no isolation stack' >/dev/null"
check "drill record: failures land in it verbatim, uncoloured" 0 "- FAIL: the boundary held open" \
  emit "pass=86; fail=1; no 'the boundary held open' >/dev/null"
check "drill record: a clean run says so rather than leaving a bare heading" 0 \
  "Nothing to report" emit "$CLEAN"

# The audit answers, in the record rather than only on a terminal (#154). They
# were printed under a header telling a human to paste them into an issue that
# has since closed, in a repo that has been renamed — the last field still being
# retyped out of coloured output, which is the defect this emitter exists to end.
check "drill record: the audit answers land in it, not only on the terminal" 0 \
  "- A3 sibling: BLOCKED — tcp dropped" \
  emit "$CLEAN; aud 'A3 sibling: BLOCKED — tcp dropped'"
check "drill record: ...under their own heading, because they are measurements" 0 \
  "## Audit answers" emit "$CLEAN; aud 'A6 ipv6: none, as contract requires'"
# The reason they are not folded into `findings`: a real run always has audit
# answers, so folding them would retire the clean-run line entirely — a record
# could never again say plainly that nothing was wrong.
check "drill record: ...and a clean run with answers still reports nothing wrong" 0 \
  "Nothing to report" emit "$CLEAN; aud 'A6 ipv6: none, as contract requires'"
# A run with no answers grows no empty heading. Emitted here rather than read
# from a check above, so the assertion owns the file it grades.
emit "$CLEAN" >/dev/null
check "drill record: a run with no audit answers grows no empty section" 1 "" \
  grep -q '## Audit answers' "$RECOUT"

# --- the emitter on the real exit path --------------------------------------
# Everything above drives record_write directly. None of it proves the DRILL
# emits, or that emitting cannot disturb the exit status #153 made load-bearing.
# So run the composed skeleton — the script's actual tail — with a record path.
run_emit() {   # run_emit <state> — EXIT STATUS is the drill's own
  rm -f "$RECOUT"
  bash -c "set -u; . '$VERDFN'; . '$LEDGERFN'; . '$RECFN'
    RECORD='$RECOUT'; CHECKOUT='$RECGIT'; BOX_SHARE='$RECINST'; KEEP=0
    TREE_DIRTY=0
    RUN_ID=drill-9.9.9-20260721-01
    $RECSTATE; $1
    . '$SUMFN'"
}
check "drill emit: a clean run writes the record and still EXITS 0" 0 \
  "record written:" run_emit "$CLEAN"
check "drill emit: ...and the file on disk is the record" 0 "**99/99 passed, 0 failed.**" \
  cat "$RECOUT"
check "drill emit: ...pinned to the run ID the drill announced at install time" 0 \
  "drill-9.9.9-20260721-01" cat "$RECOUT"
check "drill emit: ...and the operator is told it is a skeleton to edit" 0 \
  "it is a SKELETON" run_emit "$CLEAN"
# The terminal block has the same reader, so the two agree about where an audit
# answer goes (#154).
check "drill emit: the terminal audit block is headed for the record" 0 \
  "Isolation audit answers" run_emit "$CLEAN; aud 'A6 ipv6: none, as contract requires'"
check "drill: ...and no phase header sends the operator to the closed audit" 1 "" \
  grep -qF 'phase - "#15 audit answers' "$ROOT/drill/drill.sh"

# The record is written AFTER the shortfall verdict, so it carries it. Emitting
# before that `no` fires would put a clean sweep in the record on a short run,
# which is the defect #153 closed.
check "drill emit: a short run EXITS NON-ZERO with a record written" 1 \
  "record written:" run_emit "pass=85; fail=0; PHASE_RAN[C]=0"
check "drill emit: ...and the record it wrote carries the shortfall, not a sweep" 0 \
  "FAIL: the drill ran SHORT:" cat "$RECOUT"
check "drill emit: ...against the full denominator, 85/99" 0 "**85/99 passed" cat "$RECOUT"
check "drill emit: a short run has no unattributed summary probe" 1 "" \
  grep -q 'unattributed' "$RECOUT"
short_ledgers_agree() {
  local out terminal emitted
  out="$(run_emit 'pass=85; fail=0; PHASE_RAN[C]=0')"
  terminal="$(printf '%s\n' "$out" | grep '^  probes')"
  # shellcheck disable=SC2016
  emitted="$(sed -n '/^```$/,/^```$/p' "$RECOUT" | grep '^  probes')"
  [ "$terminal" = "$emitted" ]
}
check "drill emit: terminal and emitted ledgers agree on a short run" 0 "" \
  short_ledgers_agree

# A record that cannot be written must not be able to turn a clean drill red:
# the exit status is the floor's verdict on the DRILL, and a full disk has no
# opinion about whether the trust boundary held. It must not be silent either.
check "drill emit: an unwritable path cannot change the drill's verdict" 0 "FAILED to write" \
  bash -c "set -u; . '$VERDFN'; . '$LEDGERFN'; . '$RECFN'
    RECORD='$RECWORK/gone/rec.md'; CHECKOUT='$RECGIT'; BOX_SHARE='$RECINST'
    KEEP=0; TREE_DIRTY=0; RUN_ID=x
    $RECSTATE; $CLEAN
    . '$SUMFN'"
# ...and no --emit-record writes nothing at all, which is still the common run.
check "drill emit: without --emit-record nothing is written" 0 "" \
  bash -c "rm -f '$RECOUT'; . '$VERDFN'; . '$LEDGERFN'; . '$RECFN'
    RECORD=''; CHECKOUT='$RECGIT'; BOX_SHARE='$RECINST'; KEEP=0; TREE_DIRTY=0
    $RECSTATE; $CLEAN; . '$SUMFN' >/dev/null; [ ! -e '$RECOUT' ]"

# --- the wiring, so the emitter cannot be left correct-but-unreachable ------
# The path guard must run before the first phase, for the same reason the
# DRILL_EXPECT guard does: an operator who typo'd it, or who pointed it at a
# record they already wrote, must find out before the host gets formatted.
record_guard_runs_first() {
  local guard first
  # shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
  guard="$(grep -n '^record_check_path "\$RECORD" || exit 2$' "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
  [ -n "$guard" ] || { echo "the record path guard is defined but never called"; return 1; }
  first="$(grep -nE '^[[:space:]]*phase [A-Za-z-]+ ' "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
  [ "$guard" -lt "$first" ] || { echo "the guard runs at $guard, after the first phase at $first"; return 1; }
}
check "drill: the record path guard is called, and before the first phase" 0 "" \
  record_guard_runs_first
# shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
check "drill: the run ID is announced during the run, not only at the end" 0 \
  'inf "run ID: $RUN_ID' grep -F 'run ID:' "$ROOT/drill/drill.sh"

# --- the preflight, EXECUTED (#225) -----------------------------------------
# Three refusals, and a refusal nothing has ever run is a guess about what the
# script does. All three are extracted and driven, the uid ones against canned
# uids rather than a real root — a suite that needed root to prove the root
# branch would prove it on no host anybody runs it on.
PREFN="$(mktemp)"
awk '/^# >>> drill preflight/,/^# <<< drill preflight/' "$ROOT/drill/drill.sh" > "$PREFN"
check "drill preflight: extracted from drill.sh (guards the awk)" 0 "preflight_uid" \
  cat "$PREFN"
check "drill preflight: the extracted block is valid bash" 0 "" bash -n "$PREFN"
# It leans on the record block's tree readers, so it is composed the way the
# script composes it and never in isolation.
pre() { bash -c "set -u; . '$RECFN'; . '$PREFN'; $1"; }

# The root refusal. "Either completes or refuses with a message about the uid" —
# and it refuses, because no phase below has ever been run as root: the sg
# re-exec, the sudo calls and the tier box reports for uid 0 all assume the
# ordinary operator account. What must never happen again is the third option,
# a FATAL about a stale script.
check "drill preflight: a non-root uid proceeds" 0 "" pre "preflight_uid 1000"
check "drill preflight: root is refused" 2 "REFUSING to run as root" \
  pre "preflight_uid 0"
check "drill preflight: ...and the refusal is about the uid, by name" 2 "uid 0" \
  pre "preflight_uid 0"
check "drill preflight: ...and says what to run instead" 2 "NOT under sudo" \
  pre "preflight_uid 0"
# THE text that must be unreachable from a root invocation. It is gone from the
# script outright, so it cannot be reached from any invocation.
check "drill preflight: the stale-script diagnosis is gone from drill.sh" 1 "" \
  grep -qF 'probably STALE' "$ROOT/drill/drill.sh"

# The dirty refusal, against the same real fixture the record fields use.
check "drill preflight: a clean checkout proceeds" 0 "" \
  pre "preflight_tree '$RECGIT' 0"
check "drill preflight: a dirty one is refused" 2 "REFUSING to drill a dirty worktree" \
  pre "printf x >> '$RECGIT/tracked'; preflight_tree '$RECGIT' 0"
# Naming the paths is the whole of the message's usefulness: "something is
# dirty" sends the operator to git status, and the refusal already ran it.
check "drill preflight: ...naming the dirty paths" 2 "tracked" \
  pre "preflight_tree '$RECGIT' 0"
check "drill preflight: ...and pointing at the escape hatch" 2 "allow-dirty" \
  pre "preflight_tree '$RECGIT' 0"
# --allow-dirty proceeds, and says what it costs. It is not a silent override:
# the record it produces cannot be reproduced, and the operator is told so
# before the forty minutes rather than after.
check "drill preflight: --allow-dirty proceeds" 0 "" \
  pre "preflight_tree '$RECGIT' 1"
check "drill preflight: ...and warns that the record will be stamped" 0 "'-dirty'" \
  pre "preflight_tree '$RECGIT' 1"
git -C "$RECGIT" checkout -q -- tracked
# A tree git cannot read is refused too. Everything downstream has a soft answer
# for one — 'unresolved', 'no origin remote', not-dirty — and a run that reached
# them would emit a record quietly saying less than it appears to.
check "drill preflight: a tree that is not a checkout is refused" 2 "not a git checkout" \
  pre "preflight_tree '$RECNOTGIT' 0"
check "drill preflight: ...and --allow-dirty does not override that" 2 \
  "not a git checkout" pre "preflight_tree '$RECNOTGIT' 1"
check "drill preflight: ...and the refusal prints the two lines that DO work" 2 \
  "git clone https://github.com/heavy-duty/box" pre "preflight_tree '$RECNOTGIT' 0"

# --- the latch: the tree is measured ONCE, before anything is installed -------
# install.sh copies the checkout in stage 1 and the record is written forty
# minutes later, so every field describing the tree has exactly one moment at
# which it is true. It used to be re-read at summary time, which is a reading of
# a tree that is no longer the one in the box (round 2, #225).
#
# Composed the way the script composes it: the latch is in the preflight block
# and the readers it uses are in the record block, and the five settings it
# fills are declared by the settings block, so the harness seeds them empty the
# way a stage-1 start does.
latch() {   # latch <snippet> → the latched state after that snippet
  bash -c "set -u; . '$RECFN'; . '$PREFN'
    TREE_DIRTY=''; TREE_DIRTY_PATHS=''
    REC_TREE_REPO=''; REC_TREE_REF=''; REC_TREE_SHA=''; TREE_IDENT=''
    $1"
}
latched() {   # latched <field> [snippet] → that field after latching the fixture
  latch "${2:-}
    tree_ident_latch '$RECGIT'
    printf '[%s]' \"\$$1\""
}
check "drill latch: a clean tree latches dirty=0" 0 "[0]" latched TREE_DIRTY
check "drill latch: ...and the record's ref field is the branch" 0 "[$RECGITREF]" \
  latched REC_TREE_REF
check "drill latch: ...and the SHA and repo are the checkout's" 0 \
  "[$RECGITSHA][heavy-duty/box]" \
  latch "tree_ident_latch '$RECGIT'
         printf '[%s][%s]' \"\$REC_TREE_SHA\" \"\$REC_TREE_REPO\""
check "drill latch: a dirty tree latches dirty=1" 0 "[1]" \
  latched TREE_DIRTY "printf 'uncommitted\n' >> '$RECGIT/tracked'"
check "drill latch: ...and stamps the ref field, off the tree and not off a flag" 0 \
  "[$RECGITSHA-dirty]" \
  latched REC_TREE_REF "printf 'uncommitted\n' >> '$RECGIT/tracked'"
# The PATHS are latched with the flag because the NOTE that names them is raised
# on the far side of the sg re-exec, where git can no longer be asked for them.
check "drill latch: ...and the dirty paths are carried, not re-derived later" 0 \
  "tracked" latched TREE_DIRTY_PATHS "printf 'uncommitted\n' >> '$RECGIT/tracked'"
git -C "$RECGIT" checkout -q -- tracked
check "drill latch: a clean tree carries no paths" 0 "[]" latched TREE_DIRTY_PATHS

# THE latch, which is the whole point: an answer already in hand is stage 1's
# measurement arriving over the re-exec, and re-answering it in stage 2 is the
# defect. A second call must change nothing, even against a tree that has since
# been cleaned — that is the run codex reproduced, one function call wide.
check "drill latch: a second call does not re-answer a tree that has changed" 0 \
  "[1]" \
  latch "printf 'uncommitted\n' >> '$RECGIT/tracked'
         tree_ident_latch '$RECGIT'
         git -C '$RECGIT' checkout -q -- tracked
         tree_ident_latch '$RECGIT'
         printf '[%s]' \"\$TREE_DIRTY\""
check "drill latch: ...and the stamped ref it latched survives the second call" 0 \
  "[$RECGITSHA-dirty]" \
  latch "printf 'uncommitted\n' >> '$RECGIT/tracked'
         tree_ident_latch '$RECGIT'
         git -C '$RECGIT' checkout -q -- tracked
         tree_ident_latch '$RECGIT'
         printf '[%s]' \"\$REC_TREE_REF\""
# ...end to end, through record_collect, which is where the defect was VISIBLE:
# dirty at install, clean at collection, and the record still describes the tree
# that ran. This is codex's reproduction as a check.
check "drill latch: a run cleaned mid-drill records what was installed" 0 \
  "[$RECGITSHA-dirty][bash drill/drill.sh --allow-dirty]" \
  latch "printf 'uncommitted\n' >> '$RECGIT/tracked'
         tree_ident_latch '$RECGIT'
         git -C '$RECGIT' checkout -q -- tracked
         record_collect '$RECGIT' '$RECINST' 0 \"\$TREE_DIRTY\"
         printf '[%s][%s]' \"\$REC_TREE_REF\" \"\$REC_INVOCATION\""
git -C "$RECGIT" checkout -q -- tracked
# A COMMIT mid-drill moves the SHA the same way a stash moves the dirty flag,
# and the record must not follow it either: the tree that was installed is the
# one that ran, whatever HEAD says forty minutes on.
check "drill latch: a commit mid-drill does not move the recorded SHA" 0 \
  "[$RECGITSHA]" \
  latch "tree_ident_latch '$RECGIT'
         git -C '$RECGIT' commit -q --allow-empty -m 'mid-drill' >/dev/null 2>&1
         record_collect '$RECGIT' '$RECINST' 0 \"\$TREE_DIRTY\"
         printf '[%s]' \"\$REC_TREE_SHA\""
# That check commits into the shared fixture, so the fixture goes back to the
# commit every assertion above and below it names.
git -C "$RECGIT" reset -q --hard "$RECGITSHA"

# --- the window between the measurement and the copy (round 3, #225) ---------
# The latch above fixes WHEN the tree is read. It does not fix the tree: the
# latch runs before the consent prompt and install.sh copies minutes later, and
# in between the checkout is an ordinary directory. Everything the latch protects
# the record from at summary time can happen inside that window instead, and
# stage 2's re-run of the preflight does not see it — --allow-dirty waves a newly
# dirty tree through, a commit or a switch leaves a CLEAN tree it passes with
# nothing to say, and a rewrite inside an already-dirty path moves no path list.
#
# So the window is guarded by a witness rather than by a path list, and these
# drive it through the same extracted blocks the script runs.
window() {   # window <snippet> → the guard's verdict after that snippet
  latch "tree_ident_latch '$RECGIT'
         $1
         tree_ident_verify '$RECGIT' 'in the window'"
}
check "drill window: a tree that did not move passes" 0 "" window ':'
# The negative that keeps the guard from being a tripwire on ordinary work: the
# window CLOSES at the copy. What the operator does after it is their business,
# and the record already describes what was taken.
check "drill window: ...and the digest of an unmoved tree is stable" 0 "[same]" \
  latch "a=\"\$(record_tree_ident '$RECGIT')\"
         b=\"\$(record_tree_ident '$RECGIT')\"
         [ \"\$a\" = \"\$b\" ] && printf '[same]'"

# codex's case, driven: clean at the latch, a non-bin/box path appears before the
# copy. Under --allow-dirty stage 2's preflight has nothing to say about it, so
# this guard is the only thing between that tree and a record calling it clean.
check "drill window: a file appearing after the latch is refused" 1 \
  "changed in the window" window "touch '$RECGIT/after-latch'"
# The fixture is shared, and a file left behind would be latched by the next
# check rather than appearing after it — which is a pass for the wrong reason.
rm -f "$RECGIT/after-latch"
check "drill window: ...and the refusal names the tree the record would have named" 1 \
  "$RECGITSHA" window "touch '$RECGIT/after-latch'"
rm -f "$RECGIT/after-latch"
# A commit and a switch both leave a tree the preflight is happy with, which is
# why neither is caught anywhere else. The record would name the tree from
# before the move while the box holds the tree from after it.
check "drill window: a commit after the latch is refused" 1 "changed in the window" \
  window "git -C '$RECGIT' commit -q --allow-empty -m 'in-window' >/dev/null 2>&1"
git -C "$RECGIT" reset -q --hard "$RECGITSHA"
check "drill window: a branch switch after the latch is refused" 1 "changed in the window" \
  window "git -C '$RECGIT' switch -q -c in-window-branch >/dev/null 2>&1"
git -C "$RECGIT" switch -q "$RECGITREF" >/dev/null 2>&1
git -C "$RECGIT" branch -q -D in-window-branch >/dev/null 2>&1
# THE case a path list cannot see, and the reason the witness is a digest of the
# content rather than of `git status`: the tree is dirty before the latch and
# dirty after it, in the same path, and the bytes install.sh copies are not the
# bytes that were measured.
printf 'first\n' >> "$RECGIT/tracked"
check "drill window: a rewrite inside an already-dirty path is refused" 1 \
  "changed in the window" window "printf 'second\n' >> '$RECGIT/tracked'"
# ...and that case is invisible to the path list, which is the whole point: the
# check above would not exist if record_tree_dirty could answer it.
check "drill window: ...which the dirty PATH LIST cannot see" 0 "[same]" \
  latch "a=\"\$(record_tree_dirty '$RECGIT')\"
         printf 'second\n' >> '$RECGIT/tracked'
         b=\"\$(record_tree_dirty '$RECGIT')\"
         [ \"\$a\" = \"\$b\" ] && printf '[same]'"
git -C "$RECGIT" checkout -q -- tracked
# The same blindness, one path-class over: an untracked file's CONTENT can be
# rewritten between the latch and the copy without --porcelain moving either,
# and install.sh copies untracked files like every other byte in the tree.
touch "$RECGIT/stray-in-window"
check "drill window: a rewrite inside an already-untracked file is refused" 1 \
  "changed in the window" window "printf 'now with content\n' > '$RECGIT/stray-in-window'"
rm -f "$RECGIT/stray-in-window"
# A path CLEANED in the window moves the record the other way — the run would
# install a clean tree under a '-dirty' stamp naming paths that are no longer
# there — and is refused for the same reason.
check "drill window: a path cleaned after the latch is refused" 1 \
  "changed in the window" \
  latch "printf 'uncommitted\n' >> '$RECGIT/tracked'
         tree_ident_latch '$RECGIT'
         git -C '$RECGIT' checkout -q -- tracked
         tree_ident_verify '$RECGIT' 'in the window'"
git -C "$RECGIT" checkout -q -- tracked
# An unlatched witness is the guard disabled by silence, which is the one way a
# check like this fails without ever printing anything. It fails like a mismatch.
check "drill window: an empty witness is a FATAL, not a pass" 1 \
  "never latched" latch "tree_ident_verify '$RECGIT' 'in the window'"

# --- and the wiring, because the latch can be correct and still bypassed -----
# Everything above drives functions. The consumers that matter are on the
# script's own path — the summary's record_collect call and the dirty-tree NOTE
# raised at the top of stage 2 — and neither is inside an extracted block, so
# what is asserted about them is WHERE THEY READ FROM. The rule is one line
# long: after the drill has re-exec'd into the group, install.sh has already
# copied the checkout, so no acting line past that point may ask git about the
# tree again. That is the defect as a property rather than as a scenario, and
# it is what stops the NOTE quietly going back to a live `git status` (round 2,
# #225).
#
# It names EVERY reader, not just the one round 2 was about. The property is
# "nothing past the re-exec asks git about the tree", and spelling it as one
# function's name made it "nothing past the re-exec asks git about the tree's
# DIRTINESS" — a re-added record_tree_sha there would have gone straight past it
# (round 3, #225). Each of the five asks git the same question about the same
# subject and each is wrong in the same place.
no_tree_read_after_reexec() {
  ( set -u
    local rex line
    rex="$(grep -nE '^[[:space:]]*reexec_in_group[[:space:]]*$' "$ROOT/drill/drill.sh" \
           | head -1 | cut -d: -f1)"
    [ -n "$rex" ] || { echo "the re-exec is never called"; exit 1; }
    while IFS=: read -r line _; do
      [ -z "$line" ] && continue
      [ "$line" -gt "$rex" ] \
        && { echo "line $line re-reads the tree after the re-exec at $rex"; exit 1; }
    done < <(grep -nE '^[^#]*record_tree_(dirty|sha|ref|repo|ident)' "$ROOT/drill/drill.sh")
    exit 0 )
}
check "drill latch: nothing past the re-exec asks git about the tree again" 0 "" \
  no_tree_read_after_reexec
# ...and the guard is not vacuous: the reads that DO exist are the preflight's
# refusal and the latch, both of which run before anything is installed.
check "drill latch: ...and the reads that remain are the two before the install" 0 "2" \
  bash -c "grep -cE '^[^#]*record_tree_dirty \"\\\$1\"' '$ROOT/drill/drill.sh'"

# The window guard has the same shape of hole: it can be perfectly correct and
# never called, or called on one side of the install only. Both of its calls are
# on the script's own path, so what is asserted is that they BRACKET the install
# — one before it, where a refusal costs nothing, one after the copy, which is
# the half no earlier check can reach (round 3, #225).
guard_brackets_install() {
  # shellcheck disable=SC2016  # the install line is literal text in drill.sh
  ( set -u
    local ins pre post
    ins="$(grep -nF 'BOX_INSTALL_SOURCE="$deb" bash "$CHECKOUT/install.sh"' \
           "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
    [ -n "$ins" ] || { echo "the install is never run"; exit 1; }
    pre="$(grep -nE '^[^#]*tree_ident_verify .* \|\| exit 1' "$ROOT/drill/drill.sh" \
           | awk -F: -v i="$ins" '$1 < i' | wc -l)"
    post="$(grep -nE '^[^#]*tree_ident_verify .* \|\| exit 1' "$ROOT/drill/drill.sh" \
            | awk -F: -v i="$ins" '$1 > i' | wc -l)"
    [ "$pre" -ge 1 ] || { echo "nothing verifies the tree before the install"; exit 1; }
    [ "$post" -ge 1 ] || { echo "nothing verifies the tree after the copy"; exit 1; }
    exit 0 )
}
check "drill window: the guard brackets the install, before it and after it" 0 "" \
  guard_brackets_install
# ...and it refuses rather than reports. A guard whose exit is dropped prints a
# FATAL into a log nobody reads and drills on, which is the failure it exists to
# prevent, wearing the message it would have printed.
check "drill window: ...and both calls exit rather than warn" 0 "2" \
  bash -c "grep -cE '^[^#]*tree_ident_verify \"\\\$CHECKOUT\" .* \\|\\| exit 1' '$ROOT/drill/drill.sh'"
# The install phase's own header is the first thing in the log that says which
# tree this run drilled, and it used to read the SHA live — so it could name a
# different commit than the record does, from a line printed seconds before the
# copy (round 3, #225). It prints the latched field, like every other consumer.
# shellcheck disable=SC2016  # the header is literal text in drill.sh
check "drill window: the install header names the latched SHA, not a live read" 0 \
  'phase - "Installing box from this checkout ($CHECKOUT @ $REC_TREE_SHA)"' \
  grep -F 'Installing box from this checkout' "$ROOT/drill/drill.sh"
# The witness deliberately does NOT cross the re-exec: past the copy the tree is
# free to move, so a second stage holding it could only refuse something legal.
check "drill window: the witness does not cross the re-exec" 1 "" \
  grep -qE 'DRILL_TREE_IDENT' "$ROOT/drill/drill.sh"
# --- the bytes that landed (round 4, #225) -----------------------------------
# Two equal endpoints do not make a constant interval: a change made and undone while the
# package is built is in it, and both guards above see nothing. The same tree gives the
# same package, so the drill builds it again and compares, and dpkg answers for the files.
PAYWORK="$RECWORK/payload"; mkdir -p "$PAYWORK/bin" "$PAYWORK/a" "$PAYWORK/b"
pay() { PATH="$PAYWORK/bin:$PATH" bash -c "set -u; . '$RECFN'; . '$PREFN'; $1"; }
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\necho "$*" > "%s/asked"\nprintf "%%s" "${VERIFY:-}"\nexit "${VERIFY_RC:-0}"\n' "$PAYWORK" > "$PAYWORK/bin/sudo"; chmod +x "$PAYWORK/bin/sudo"
mk_git_tree() {   # mk_git_tree <dir> [<ignore pattern>] — the parts that a package is built from, committed
  mkdir -p "$1"; cp -R "$ROOT"/{bin,deb,dist,guest,host,profiles,seed,VERSION,LICENSE,README.md} "$1/"
  mkdir "$1/drill"; cp "$ROOT"/drill/{ask-dns,doctor,interrupt}.sh "$1/drill/"
  [ -z "${2:-}" ] || printf '%s\n' "$2" > "$1/.gitignore"
  git -C "$1" init -q -b main; git -C "$1" config user.email drill@example.invalid; git -C "$1" config user.name drill
  git -C "$1" add -A; git -C "$1" commit -q -m tree
}
PAYSRC="$PAYWORK/src"; mk_git_tree "$PAYSRC"
PAYDEB="$(bash "$PAYSRC/dist/build-deb.sh" "$PAYWORK/a" "local:$PAYSRC")"
check "drill payload: the package of this checkout, installed whole, is fine" 0 "" pay "payload_attest '$PAYSRC' '$PAYDEB'"
check "drill payload: ...which dpkg is asked about" 0 "dpkg --verify box" cat "$PAYWORK/asked"
check "drill payload: a file that dpkg finds changed is a failure, by name" 1 "??5?????? /usr/share/box/bin/box" \
  pay "VERIFY='??5?????? /usr/share/box/bin/box' VERIFY_RC=1 payload_attest '$PAYSRC' '$PAYDEB'"
check "drill payload: ...as is a box that dpkg does not know" 1 "not those of box's package" pay "VERIFY_RC=1 payload_attest '$PAYSRC' '$PAYDEB'"
# codex's reproduction: an edit during the build, undone before the second guard looks.
printf 'x\n' >> "$PAYSRC/seed/box.env"
PAYABA="$(bash "$PAYSRC/dist/build-deb.sh" "$PAYWORK/b" "local:$PAYSRC")"
git -C "$PAYSRC" checkout -q -- seed/box.env
check "drill payload: an edit that was undone again is caught" 1 "not the one this checkout gives" pay "payload_attest '$PAYSRC' '$PAYABA'"

# --- the files git hides and install.sh copies (round 4, #225) ---------------
# The package takes whole directories, so an ignored file in one is installed like a
# tracked one while `git status` reports a clean tree. The gap is proved by a real
# build before anything is asserted about the refusal.
PAYIGN="$PAYWORK/ignored"; mk_git_tree "$PAYIGN" 'secrets.env'
printf 'TOKEN=hunter2\n' > "$PAYIGN/secrets.env"; cp "$PAYIGN/secrets.env" "$PAYIGN/host/"
dpkg-deb -x "$(bash "$PAYIGN/dist/build-deb.sh" "$PAYWORK/b")" "$PAYWORK/ignored-root"; rm "$PAYIGN/host/secrets.env"
check "drill ignored: install.sh really does copy an ignored file into the box" 0 \
  "TOKEN=hunter2" cat "$PAYWORK/ignored-root/usr/share/box/host/secrets.env"
# ...and git says the tree is clean, which is why every reader in the record
# block was blind to it: the two subjects disagreed, and the copy is the one
# that gets drilled.
check "drill ignored: ...while the dirty path list calls that tree clean" 1 "" \
  pay "record_tree_dirty '$PAYIGN'"
check "drill ignored: the reader lists it, in git's own '!!' notation" 0 \
  "!! secrets.env" pay "record_tree_ignored '$PAYIGN'"
# So the drill refuses it, and the refusal is about what is actually there: a
# 'dirty worktree' headline would send the operator to the one reader that
# cannot see the file.
check "drill ignored: a tree carrying one is refused" 2 \
  "REFUSING to drill a tree git is not showing you" \
  pay "preflight_tree '$PAYIGN' 0"
check "drill ignored: ...naming the path" 2 "!! secrets.env" \
  pay "preflight_tree '$PAYIGN' 0"
check "drill ignored: ...and saying it would be installed" 2 \
  "copied into the box" pay "preflight_tree '$PAYIGN' 0"
check "drill ignored: ...and pointing at the escape hatch" 2 "allow-dirty" \
  pay "preflight_tree '$PAYIGN' 0"
check "drill ignored: --allow-dirty drills it, and says what it will install" 0 \
  "!! secrets.env" pay "preflight_tree '$PAYIGN' 1"
# A tree that is BOTH dirty and carrying one names both lists. The first version
# of this returned on the dirty list and never mentioned the second, which is
# the half that can be a secrets file.
check "drill ignored: a tree that is both dirty and ignoring names both" 2 \
  "!! secrets.env" \
  pay "printf 'edit\n' >> '$PAYIGN/README.md'; preflight_tree '$PAYIGN' 0"
check "drill ignored: ...and the dirty path with it" 2 "README.md" \
  pay "preflight_tree '$PAYIGN' 0"
git -C "$PAYIGN" checkout -q -- README.md
# The latch treats it as dirtiness, because that is what it is: the tree in the
# box is not the commit, so the record's ref field cannot claim to be either.
payign_latch() {   # payign_latch <field> [snippet]
  bash -c "set -u; . '$RECFN'; . '$PREFN'
    TREE_DIRTY=''; TREE_DIRTY_PATHS=''
    REC_TREE_REPO=''; REC_TREE_REF=''; REC_TREE_SHA=''; TREE_IDENT=''
    ${2:-}
    tree_ident_latch '$PAYIGN'
    printf '[%s]' \"\$$1\""
}
PAYIGNSHA="$(git -C "$PAYIGN" rev-parse --short=7 HEAD)"
check "drill ignored: the latch calls that tree dirty" 0 "[1]" payign_latch TREE_DIRTY
check "drill ignored: ...so the record's ref field is stamped" 0 "[$PAYIGNSHA-dirty]" \
  payign_latch REC_TREE_REF
check "drill ignored: ...and the NOTE's paths carry it, marked" 0 "!! secrets.env" \
  payign_latch TREE_DIRTY_PATHS
# ...and the witness digests its CONTENT, so a secrets file rewritten between the
# measurement and the copy moves the guard exactly like a tracked file does.
check "drill ignored: a rewrite inside an ignored file moves the witness" 1 \
  "changed in the window" \
  bash -c "set -u; . '$RECFN'; . '$PREFN'
    TREE_DIRTY=''; TREE_DIRTY_PATHS=''
    REC_TREE_REPO=''; REC_TREE_REF=''; REC_TREE_SHA=''; TREE_IDENT=''
    tree_ident_latch '$PAYIGN'
    printf 'TOKEN=rotated\n' > '$PAYIGN/secrets.env'
    tree_ident_verify '$PAYIGN' 'in the window'"
check "drill ignored: ...which the dirty path list still cannot see" 1 "" \
  pay "record_tree_dirty '$PAYIGN'"
# The cap. Ignored trees can be thousands of files where dirty ones rarely are,
# and TREE_DIRTY_PATHS crosses the sg re-exec as an environment variable — an
# exposure this round introduces, so it bounds it. What is capped is the LIST;
# what is not capped is anything the record's meaning depends on.
printf 'TOKEN=hunter2\n' > "$PAYIGN/secrets.env"
printf 'secrets.env\nignored/\n' > "$PAYIGN/.gitignore"
git -C "$PAYIGN" add .gitignore
git -C "$PAYIGN" commit -q -m 'ignore a directory too'
mkdir -p "$PAYIGN/ignored"
for i in $(seq 1 25); do printf 'x\n' > "$PAYIGN/ignored/f$i"; done
check "drill ignored: a refusal says how many it is not printing" 2 "…and 6 more" \
  pay "preflight_tree '$PAYIGN' 0"
# ...and PRINTS twenty. The trailer alone is not the assertion: a printer that
# lists all 26 and then says '…and 6 more' satisfies the check above and caps
# nothing, which is exactly what the mutation that survived this check did.
ignored_lines() {   # <how> → '[n]', the '!!' lines a refusal or the latch shows
  local n
  case "$1" in
    refusal) n="$(pay "preflight_tree '$PAYIGN' 0" 2>&1 | grep -c '^    !!')" ;;
    carried) n="$(payign_latch TREE_DIRTY_PATHS 2>&1 | grep -c '!! ')" ;;
  esac
  printf '[%s]' "$n"
}
check "drill ignored: ...and prints exactly TREE_PATHS_MAX of them" 0 "[20]" \
  ignored_lines refusal
check "drill ignored: ...and the carried list is capped the same way" 0 "…and 6 more" \
  payign_latch TREE_DIRTY_PATHS
check "drill ignored: ...to exactly TREE_PATHS_MAX paths, not 26" 0 "[20]" \
  ignored_lines carried
# The measurement is over all of them: capping the list must not cap the fact.
check "drill ignored: ...while the tree is still dirty on the 26th" 0 "[1]" \
  payign_latch TREE_DIRTY
check "drill ignored: ...and the witness still moves on a file past the cap" 1 \
  "changed in the window" \
  bash -c "set -u; . '$RECFN'; . '$PREFN'
    TREE_DIRTY=''; TREE_DIRTY_PATHS=''
    REC_TREE_REPO=''; REC_TREE_REF=''; REC_TREE_SHA=''; TREE_IDENT=''
    tree_ident_latch '$PAYIGN'
    printf 'moved\n' > '$PAYIGN/ignored/f25'
    tree_ident_verify '$PAYIGN' 'in the window'"
rm -rf "$PAYIGN/ignored"

# The wiring, the same shape the window guards get: the attestation can be
# perfect and never called, or called and its verdict dropped.
attest_follows_install() {
  # shellcheck disable=SC2016  # both patterns are literal text in drill.sh
  ( set -u
    local ins att
    ins="$(grep -nF 'BOX_INSTALL_SOURCE="$deb" bash "$CHECKOUT/install.sh"' \
           "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
    att="$(grep -nF 'payload_attest "$CHECKOUT" "$deb" || exit 1' \
           "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
    [ -n "$att" ] || { echo "the payload is never attested, or the verdict is dropped"; exit 1; }
    [ "$att" -gt "$ins" ] || { echo "the attestation at $att runs before the install at $ins"; exit 1; } )
}
check "drill payload: the attestation runs after the install, and exits" 0 "" \
  attest_follows_install
# All three run before the consent prompt and before the first phase, for the
# reason the record-path guard does: an operator who cannot run this must find
# out in the first second, not in the summary forty minutes on.
# The guard names are matched with grep -F on the whole call, so the assertion
# is that the LINE exists rather than that a fragment of it does — a call whose
# `|| exit 2` was dropped would satisfy a looser pattern while refusing nothing.
# shellcheck disable=SC2016  # every one of these is literal text in drill.sh
PREFLIGHT_CALLS=(
  'preflight_uid "$(id -u)" || exit 2'
  'preflight_tree "$CHECKOUT" "$ALLOW_DIRTY" || exit 2'
)
preflight_runs_first() {
  ( set -u
    local first g line
    first="$(grep -nE '^[[:space:]]*phase [A-Za-z-]+ ' "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
    for g in "${PREFLIGHT_CALLS[@]}"; do
      line="$(grep -nF -- "$g" "$ROOT/drill/drill.sh" | head -1 | cut -d: -f1)"
      [ -n "$line" ] || { echo "preflight guard is defined but never called: $g"; exit 1; }
      [ "$line" -lt "$first" ] \
        || { echo "$g runs at $line, after the first phase at $first"; exit 1; }
    done )
}
check "drill preflight: both guards are called, and before the first phase" 0 "" \
  preflight_runs_first

# --- the sg re-exec, EXECUTED ------------------------------------------------
# The drill re-execs itself into the incus-admin group, and --in-group carries no
# arguments through, so every setting the second stage needs crosses as
# environment — the clock especially: $SECONDS in the shell that finishes
# measures the time since the exec, not the drill's.
#
# This was two greps for `DRILL_RECORD=` and `DRILL_T0=` in the exec line. A grep
# proves a string is present; it cannot see that `sg -c` hands its argument to a
# SHELL, so the values on that line were shell SOURCE. An apostrophe in a record
# path — legal, and constrained by no option here — closed the quotes and the
# remainder reparsed as a command, 127, forty minutes into a run whose startup
# guard had already blessed the path. So the block is extracted and RUN, against
# shadow's real `sg` argument shape and a second stage that reports what arrived.
REEXECFN="$(mktemp)"
awk '/^# >>> group re-exec/,/^# <<< group re-exec/' "$ROOT/drill/drill.sh" > "$REEXECFN"
check "drill re-exec: extracted from drill.sh (guards the awk)" 0 "sg incus-admin" \
  cat "$REEXECFN"
check "drill re-exec: the extracted block is valid bash" 0 "" bash -n "$REEXECFN"

REXWORK="$(mktemp -d)"
cat > "$REXWORK/sg" <<'SHIM'
#!/bin/sh
# Fake sg, in shadow's shape: `sg <group> -c <string>`, string handed to a shell
# (newgrp.c: execl(shell, prog, "-c", command)). Deliberately /bin/sh, not bash:
# the drill does not get to choose which shell /etc/passwd names.
[ "$1" = incus-admin ] || { echo "sg: wrong group: $1" >&2; exit 2; }
[ "$2" = -c ] || { echo "sg: expected -c, got: $2" >&2; exit 2; }
exec /bin/sh -c "$3"
SHIM
cat > "$REXWORK/stage2.sh" <<'SHIM'
#!/usr/bin/env bash
# The second stage, reduced to "say what you were handed". Delimited, so a value
# that lost or gained a character is visible rather than merely different.
printf 'argv=[%s] record=[%s] runid=[%s] dirty=[%s] keep=[%s] t0=[%s] ingroup=[%s] project=[%s]\n' \
  "${1:-}" "$DRILL_RECORD" "$DRILL_RUN_ID" "$DRILL_ALLOW_DIRTY" \
  "$DRILL_KEEP" "$DRILL_T0" "$IN_GROUP" "$INCUS_PROJECT"
# The latched tree, which stage 2 cannot re-measure: by the time it runs, the
# checkout has been installed and may have moved underneath the drill.
printf 'tree=[%s] paths=[%s] repo=[%s] ref=[%s] sha=[%s]\n' \
  "$DRILL_TREE_DIRTY" "$(printf '%s' "$DRILL_TREE_DIRTY_PATHS" | tr '\n' ';')" \
  "$DRILL_TREE_REPO" "$DRILL_TREE_REF" "$DRILL_TREE_SHA"
SHIM
chmod +x "$REXWORK/sg" "$REXWORK/stage2.sh"

reexec() {   # reexec <record> <run-id> <allow-dirty> → what stage 2 received
  # The hostile values arrive as POSITIONAL ARGUMENTS, never interpolated into
  # this snippet: a test that spliced them into its own bash -c would be making
  # the mistake it is here to catch.
  PATH="$REXWORK:$PATH" bash -c "set -u
    . '$REEXECFN'
    OWNS=0; KEEP=0; DRILL_T0=1750000000; export INCUS_PROJECT=default
    SELF='$REXWORK/stage2.sh'
    TREE_DIRTY=1; TREE_DIRTY_PATHS=' M tracked'
    REC_TREE_REPO=heavy-duty/box; REC_TREE_REF=abc1234-dirty; REC_TREE_SHA=abc1234
    RECORD=\$1; RUN_ID=\$2; ALLOW_DIRTY=\$3
    reexec_in_group" _ "$1" "$2" "$3"
}

check "drill re-exec: the settings arrive on the far side at all" 0 \
  "record=[drills/0.10.0.md] runid=[drill-0.10.0-20260819-01] dirty=[0]" \
  reexec drills/0.10.0.md drill-0.10.0-20260819-01 0
check "drill re-exec: ...and --in-group is what the second stage is told it is" 0 \
  "argv=[--in-group] " reexec drills/0.10.0.md drill-0.10.0-20260819-01 0
# --allow-dirty has to cross, because stage 2 re-runs the same refusal: a pin
# that did not arrive would refuse the tree stage 1 was told to drill anyway,
# which is how --keep-boxes was inert for a whole stage before #152.
check "drill re-exec: --allow-dirty crosses, or stage 2 refuses what stage 1 allowed" 0 \
  "dirty=[1]" reexec '' '' 1
# The clock is the field that cannot be recovered on the far side if it is lost:
# the record's wall clock is measured from it.
check "drill re-exec: the clock crosses, because \$SECONDS restarts here" 0 \
  "t0=[1750000000]" reexec '' '' 0
# The LATCHED TREE crosses for the same reason the clock does, and one more: it
# cannot be re-measured on the far side at all. install.sh has already copied
# the checkout by then, so a stage 2 that asked git again would answer about a
# tree the drill is no longer running — the record then names a commit anyone
# can check out and that is not what ran (round 2, #225).
check "drill re-exec: the latched dirty flag crosses, or stage 2 re-measures it" 0 \
  "tree=[1]" reexec '' '' 1
check "drill re-exec: ...and the dirty PATHS, which the far side cannot re-derive" 0 \
  "paths=[ M tracked]" reexec '' '' 1
check "drill re-exec: ...and the three tree fields the record carries" 0 \
  "repo=[heavy-duty/box] ref=[abc1234-dirty] sha=[abc1234]" reexec '' '' 1
check "drill re-exec: ...and so does IN_GROUP, or the second stage re-execs forever" 0 \
  "ingroup=[1]" reexec '' '' 0
check "drill re-exec: the pinned default project reaches the second stage" 0 \
  "project=[default]" reexec '' '' 0

# THE boundary. An apostrophe is legal in a Unix pathname and in a run ID, and
# this is the reproduction that was reported: the old line exited 127 here.
check "drill re-exec: an apostrophe in the record path survives verbatim" 0 \
  "record=[/tmp/release's record.md]" \
  reexec "/tmp/release's record.md" "run's-id" 0
check "drill re-exec: ...and one in the run ID, which constrains nothing either" 0 \
  "runid=[run's-id]" reexec "/tmp/release's record.md" "run's-id" 0
# Not just a crash: the same hole executes whatever it is handed. A value that
# reaches the far side INTACT is a value that was never parsed on the way. The
# vector used to be --ref, which is gone (#225); the record path is the free
# text that remains, and it is the value the reported incident carried anyway.
# shellcheck disable=SC2016  # the $( ) is the LITERAL text being asserted on
check "drill re-exec: a command substitution crosses as text, not as a command" 0 \
  'record=[$(touch '"$REXWORK"'/pwned)]' \
  reexec "\$(touch $REXWORK/pwned)" '' 0
check "drill re-exec: ...and nothing it named was executed" 1 "" test -e "$REXWORK/pwned"
check "drill re-exec: a semicolon is a character in a path, not a statement" 0 \
  "record=[/tmp/r.md; echo owned]" reexec '/tmp/r.md; echo owned' '' 0
# The path to the script itself is interpolated by nobody either — SELF is
# readlink's answer, and a drill checked out under a directory with a space in it
# is not an exotic host.
SPACED="$REXWORK/a dir/it's here"; mkdir -p "$SPACED"
cp "$REXWORK/stage2.sh" "$SPACED/stage2.sh"
check "drill re-exec: the drill's own path may contain a space and an apostrophe" 0 \
  "argv=[--in-group]" \
  bash -c "PATH='$REXWORK':\$PATH; set -u
    . '$REEXECFN'
    OWNS=0; KEEP=0; ALLOW_DIRTY=0; DRILL_T0=1; RECORD=; RUN_ID=; export INCUS_PROJECT=default
    TREE_DIRTY=0; TREE_DIRTY_PATHS=
    REC_TREE_REPO=; REC_TREE_REF=; REC_TREE_SHA=
    SELF=\$1
    reexec_in_group" _ "$SPACED/stage2.sh"

# --- the settings the re-exec carries, resolved ------------------------------
# The far side of the exec re-runs this block, so what the second stage BELIEVES
# is whatever these lines make of the environment it was handed. Extracted and
# driven with the environment emptied, so a default that only looks right
# because the outer shell happened to export something is visible.
SETFN="$(mktemp)"
awk '/^# >>> drill settings/,/^# <<< drill settings/' "$ROOT/drill/drill.sh" > "$SETFN"
check "drill settings: extracted from drill.sh (guards the awk)" 0 "--emit-record" \
  cat "$SETFN"
check "drill settings: the extracted block is valid bash" 0 "" bash -n "$SETFN"
check "drill settings: pins Incus to default without switching saved config" 0 \
  "export INCUS_PROJECT=default" grep -F 'export INCUS_PROJECT=default' "$SETFN"
settings() {   # settings <env-assignment...> -- <argv...> → the resolved settings
  # Seeded rather than empty: "${env[@]}" on an empty array is an unbound
  # variable under this file's set -u on bash before 4.4.
  local env=(_DRILL_SETTINGS_TEST=1)
  while [ "$1" != -- ]; do env+=("$1"); shift; done; shift
  # shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
  env -i PATH="$PATH" "${env[@]}" bash -c '. "$0"
    printf "keep=[%s] record=[%s] runid=[%s] dirty=[%s] checkout=[%s]\n" \
      "$KEEP" "$RECORD" "$RUN_ID" "$ALLOW_DIRTY" "$CHECKOUT"
    printf "tree=[%s] paths=[%s] repo=[%s] ref=[%s] sha=[%s]\n" \
      "$TREE_DIRTY" "$TREE_DIRTY_PATHS" \
      "$REC_TREE_REPO" "$REC_TREE_REF" "$REC_TREE_SHA"' "$SETFN" "$@"
}
check "drill settings: DRILL_RECORD and DRILL_RUN_ID cross the exec" 0 \
  "record=[/tmp/r.md] runid=[rid-01]" \
  settings DRILL_RECORD=/tmp/r.md DRILL_RUN_ID=rid-01 --
check "drill settings: ...and the flags win where both are given" 0 \
  "record=[/tmp/flag.md] runid=[flag-01]" \
  settings DRILL_RECORD=/tmp/env.md DRILL_RUN_ID=env-01 -- \
    --emit-record /tmp/flag.md --run-id flag-01
# The two settings that replaced them (#225). --allow-dirty is off unless it is
# asked for, and it crosses the sg re-exec as DRILL_ALLOW_DIRTY because stage 2
# re-runs the refusal it waives.
check "drill settings: --allow-dirty is off when nothing asks for it" 0 "dirty=[0]" \
  settings --
check "drill settings: ...and on when the flag is given" 0 "dirty=[1]" \
  settings -- --allow-dirty
check "drill settings: ...and DRILL_ALLOW_DIRTY is how it crosses the re-exec" 0 \
  "dirty=[1]" settings DRILL_ALLOW_DIRTY=1 --
# The latched tree is a MEASUREMENT and not a flag, so there is no way to ask
# for it on a command line: it arrives from the environment or it has not been
# taken yet. Empty is exactly that — 'not yet latched', which is how stage 1
# starts — and it is what makes the latch's own guard work (round 2, #225).
check "drill settings: an unlatched tree is empty, never a default of 'clean'" 0 \
  "tree=[] paths=[] repo=[] ref=[] sha=[]" settings --
check "drill settings: ...and --allow-dirty does not latch anything by itself" 0 \
  "tree=[]" settings -- --allow-dirty
check "drill settings: the latched tree crosses the re-exec, all five of it" 0 \
  "tree=[1] paths=[ M tracked] repo=[you/box] ref=[abc1234-dirty] sha=[abc1234]" \
  settings DRILL_TREE_DIRTY=1 'DRILL_TREE_DIRTY_PATHS= M tracked' \
    DRILL_TREE_REPO=you/box DRILL_TREE_REF=abc1234-dirty DRILL_TREE_SHA=abc1234 --
# The checkout is derived from the SCRIPT'S OWN PATH and never from $PWD, so
# the block is planted where drill.sh actually lives — <root>/drill/drill.sh —
# and sourced from somewhere else entirely. A resolver reading $PWD would answer
# with the directory the check happens to run in, which is the whole failure.
SETREPO="$(mktemp -d)/a repo"; mkdir -p "$SETREPO/drill"
cp "$SETFN" "$SETREPO/drill/drill.sh"
checkout_of() {   # what the settings block resolves as the checkout, from /
  # shellcheck disable=SC2016  # the snippet is evaluated by the child shell, not here
  ( cd / && env -i PATH="$PATH" HOME=/home/tester bash -c '. "$0"
      printf "checkout=[%s]\n" "$CHECKOUT"' "$1" )
}
check "drill settings: the checkout is the script's own parent, not \$PWD" 0 \
  "checkout=[$SETREPO]" checkout_of "$SETREPO/drill/drill.sh"
# ...and a path with a space in it is not exotic — the drill's own re-exec test
# has carried that case since #152.
check "drill settings: ...and survives a space in the checkout's path" 0 "a repo]" \
  checkout_of "$SETREPO/drill/drill.sh"
# There is no flag and no environment variable that can point the run at another
# tree. Asserted on the parsing block itself, because "there is no such flag" is
# a claim about what the case statement does NOT contain.
check "drill settings: --repo is not an option any more" 1 "" \
  grep -qE -- '--repo\)' "$SETFN"
check "drill settings: ...and neither is --ref" 1 "" \
  grep -qE -- '--ref\)' "$SETFN"
check "drill settings: ...and --repo is rejected like any other unknown option" 2 \
  "unknown option" bash "$ROOT/drill/drill.sh" --repo heavy-duty/box
check "drill settings: ...and so is --ref, which is the flag the docs used to use" 2 \
  "unknown option" bash "$ROOT/drill/drill.sh" --ref main
check "drill settings: --keep-boxes is read from the command line" 0 "keep=[1]" \
  settings -- --keep-boxes
check "drill settings: ...and is off when nothing asks for it" 0 "keep=[0]" settings --

# THE half that was broken. KEEP crossed the exec as a bare `KEEP=` and the
# settings line then reset it to 0 before anything could read it, so
# --keep-boxes was inert for the whole of the stage that runs the teardown phase
# and writes the record. The record's invocation field is the first thing to
# depend on it (#152), and a field that cannot be true is the hand-transcription
# problem in a new place.
check "drill settings: ...and DRILL_KEEP is how it crosses the re-exec" 0 "keep=[1]" \
  settings DRILL_KEEP=1 --
# A bare KEEP in an operator's environment is not a request to change what the
# drill asserts — the pin is DRILL_KEEP, like every other one.
check "drill settings: a stray KEEP in the environment is not the flag" 0 "keep=[0]" \
  settings KEEP=1 --

# The colour guard. Capturing this output is itself the regression: before #152
# every verdict carried escape codes into whatever file it was piped to, and the
# record was then transcribed past them. `grep -q ESC` exits 1 on a clean line.
verdicts_have_ansi() {   # 0 when the emitted verdicts still carry escape codes
  env "$@" bash -c "set -u; . '$VERDFN'; ok x; no y; note z; phase A B; skipped() { :; }" \
    | grep -q "$(printf '\033')"
}
check "drill colour: a captured verdict carries no ANSI" 1 "" verdicts_have_ansi
check "drill colour: ...nor does one under NO_COLOR" 1 "" verdicts_have_ansi NO_COLOR=1
# NO_COLOR's convention is that being SET is the signal, empty included — the
# reading that trips implementations testing for a non-empty value.
check "drill colour: ...including an empty NO_COLOR, per the convention" 1 "" \
  verdicts_have_ansi NO_COLOR=
check "drill colour: doctor.sh honours it too" 0 "" \
  grep -qF 'NO_COLOR+x' "$ROOT/drill/doctor.sh"
check "drill colour: multiuser.sh honours it too" 0 "" \
  grep -qF 'NO_COLOR+x' "$ROOT/drill/multiuser.sh"

# ...and the three checks above cannot tell the two halves of the guard apart.
# They pipe into grep, so stdout is never a terminal and `[ ! -t 1 ]` satisfies
# all three on its own: deleting the NO_COLOR clause left the suite fully green.
# A pty is what makes the distinction real — ANSI PRESENT on a terminal is the
# other half, and nothing asserted it either.
pty_verdicts() {   # pty_verdicts <env...> — the verdicts, on a real terminal
  env "$@" script -qec \
    "bash -c 'set -u; . \"$VERDFN\"; ok x; no y; note z; phase A B'" /dev/null
}
pty_has_ansi() { pty_verdicts "$@" | grep -q "$(printf '\033')"; }
# Every case PINS the variable — the baseline unsets it, the other two set it.
# Inheriting it is what a suite must not do here: NO_COLOR=1 is a valid thing
# for a developer or a review host to have set, and a baseline that inherits it
# asserts "ANSI is present" while being told to suppress ANSI. It then fails in
# precisely the environment whose behaviour it exists to test, and the green it
# gives anywhere else is a fact about the caller's shell, not about the guard.
if command -v script >/dev/null 2>&1 && pty_verdicts -u NO_COLOR >/dev/null 2>&1; then
  check "drill colour: on a real terminal the verdicts ARE coloured" 0 "" \
    pty_has_ansi -u NO_COLOR
  check "drill colour: ...and NO_COLOR alone turns them off, terminal or not" 1 "" \
    pty_has_ansi NO_COLOR=1
  # The empty case is the one implementations get wrong, and the only one the
  # tty test cannot stand in for.
  check "drill colour: ...including an empty NO_COLOR, on a terminal" 1 "" \
    pty_has_ansi NO_COLOR=
else
  # Recorded as a skip rather than passed silently — the #153 discipline, applied
  # to this file. script(1) is util-linux and present on the CI runner.
  echo "SKIP: drill colour: the pty checks need script(1); not usable here"
fi

# The help window is a line range into this file's own header, so a line added
# above it silently truncates the help. #153 moved it once already.
check "drill help: names --emit-record" 0 "--emit-record" bash "$ROOT/drill/drill.sh" --help
check "drill help: names the run ID" 0 "--run-id" bash "$ROOT/drill/drill.sh" --help
check "drill help: names NO_COLOR" 0 "NO_COLOR" bash "$ROOT/drill/drill.sh" --help
# ...and still covers the phase list rather than ending mid-sentence — the WHOLE
# list now. It used to stop on "C. Isolation baseline" while the block ran to M,
# so a tool asked directly for its phases answered with a truncated list of a
# list that was itself wrong (#154). Driven against the LEDGER's keys and not a
# fixed string: the two drifted apart for two releases because nothing compared
# them, and a phase added without a header line reds here now.
help_names_every_phase() {
  ( set -u
    # shellcheck disable=SC2034  # skipped() appends to it; the block assumes it
    findings=()
    # shellcheck disable=SC1090  # the extracted ledger, written above
    . "$LEDGERFN"
    local out k
    out="$(bash "$ROOT/drill/drill.sh" --help)" || { echo "--help failed"; exit 1; }
    for k in "${PHASE_ORDER[@]}"; do
      printf '%s\n' "$out" | grep -qE "^ *$k\. " \
        || { echo "--help does not name ledgered phase $k"; exit 1; }
    done )
}
check "drill help: it names every phase the ledger declares" 0 "" help_names_every_phase
# ...and by its NUMBER, not only by its key. The check above compared the two
# lists of phase LETTERS, so --help could state a per-phase count that the
# ledger contradicted and stay green — which is what happened: #214 moved B
# from 51 to 45 and the header kept printing [51], so the drill answered one
# number when asked directly and asserted another when it ran. Every phase's
# bracketed integer is compared, not just the one that drifted, because the
# next drift will be somewhere else. The count trails its phase's block, which
# is one line for B and four for D, so it is read as "the last [N] before the
# next phase opens".
help_counts_match_ledger() {
  ( set -u
    # shellcheck disable=SC2034  # skipped() appends to it; the block assumes it
    findings=()
    # shellcheck disable=SC1090  # the extracted ledger, written above
    . "$LEDGERFN"
    local out k n
    out="$(bash "$ROOT/drill/drill.sh" --help)" || { echo "--help failed"; exit 1; }
    for k in "${PHASE_ORDER[@]}"; do
      n="$(printf '%s\n' "$out" | awk -v k="$k" '
        $0 ~ "^ *"k"\\. "                                   { inb = 1 }
        inb && $0 ~ "^ *[A-Z]\\. " && $0 !~ "^ *"k"\\. "     { inb = 0 }
        inb && match($0, /\[[0-9]+\]/) { v = substr($0, RSTART + 1, RLENGTH - 2) }
        END { print v }')"
      [ -n "$n" ] || { echo "--help states no probe count for phase $k"; exit 1; }
      [ "$n" = "${PHASE_EXPECT[$k]}" ] \
        || { echo "phase $k: --help says [$n], the ledger declares [${PHASE_EXPECT[$k]}]"; exit 1; }
    done )
}
check "drill help: ...and every phase's COUNT matches the ledger's (#214)" 0 "" \
  help_counts_match_ledger
check "drill help: ...including the last one, so the window is not short again" 0 \
  "T. Teardown" bash "$ROOT/drill/drill.sh" --help
check "drill help: ...and the window reaches the line after the list" 0 \
  "Exit 0 = every check passed" bash "$ROOT/drill/drill.sh" --help
check "drill: an unknown option is still a usage error" 2 "unknown option" \
  bash "$ROOT/drill/drill.sh" --frobnicate
# The help must not NAME the two retired flags, not even in the sentence saying
# they are retired: the header block is what the tool answers with when asked
# directly, so a flag named there is a flag an operator will try (#225). The
# incident that bought the removal is kept in the settings block's comment,
# which is code and not the help window.
help_names_a_tree_flag() { bash "$ROOT/drill/drill.sh" --help | grep -qE -- '--repo|--ref'; }
check "drill help: names neither --repo nor --ref (#225)" 1 "" help_names_a_tree_flag
# The window is quoted in two docs as a literal range, beside an instruction to
# keep it in step with the script — so a stale copy is not a stale fact, it is a
# stale instruction, and the editor who obeys it truncates the help again. The
# checks above prove the window COVERS the list; this one proves the docs quote
# the range that produced it. Read out of the '-h|--help' line rather than
# written here twice, or this check is the third copy that can drift.
docs_quote_the_help_window() {
  ( set -u
    local range doc
    range="$(sed -n "s/.*-h|--help) *sed -n '\([0-9]*,[0-9]*p\)'.*/\1/p" \
      "$ROOT/drill/drill.sh")"
    [ -n "$range" ] \
      || { echo "could not read the help window range out of drill/drill.sh"; exit 1; }
    for doc in drill/README.md CONTRIBUTING.md; do
      grep -qF "sed -n '$range'" "$ROOT/$doc" \
        || { echo "$doc does not quote the help window the script runs, $range"; exit 1; }
    done )
}
check "drill help: the docs quote the window range the script actually runs" 0 "" \
  docs_quote_the_help_window

# The drill's own README is documentation of a MEASURED thing, so it is checked
# against the measurement rather than read. It described four phases while the
# script printed eight for two releases, and two of them went undocumented the whole time, because nothing here
# compared the file to the ledger (#154).
readme_names_every_phase() {
  ( set -u
    # shellcheck disable=SC2034  # skipped() appends to it; the block assumes it
    findings=()
    # shellcheck disable=SC1090  # the extracted ledger, written above
    . "$LEDGERFN"
    local k
    for k in "${PHASE_ORDER[@]}"; do
      grep -qE "^\| \*\*$k\*\* \|" "$ROOT/drill/README.md" \
        || { echo "drill/README.md does not document ledgered phase $k"; exit 1; }
      # ...and with the phase's own probe count, which is the number an operator
      # reads a shortfall against. Two places to update is the point: a phase
      # that gains a probe moves the table, the README and CONTRIBUTING's total.
      grep -qE "^\| \*\*$k\*\* \|.*\| ${PHASE_EXPECT[$k]} \|" "$ROOT/drill/README.md" \
        || { echo "drill/README.md gives phase $k a count other than ${PHASE_EXPECT[$k]}"; exit 1; }
    done
    grep -qF "$(ledger_declared) probes" "$ROOT/drill/README.md" \
      || { echo "drill/README.md does not quote the table's own total, $(ledger_declared)"; exit 1; } )
}
check "drill/README: documents every ledgered phase, with its probe count" 0 "" \
  readme_names_every_phase
# The warning that cost the most to leave standing: on a script whose header
# says run it on a machine you can format, it spent an operator's caution on
# mutations phase D stopped making when the hardening shipped. Both halves are
# checked — the README says so plainly, and no line the drill PRINTS says
# otherwise. Grepped past the comments on purpose: the ones preserving this
# incident quote the old warning, and a comment is not an answer to anybody.
check "drill/README: says plainly that a run leaves no D-phase mutations" 0 "" \
  grep -qF 'no D-phase mutations' "$ROOT/drill/README.md"
check "drill: no line it PRINTS still promises D-phase residue on the host" 1 "" \
  bash -c "grep -vE '^[[:space:]]*#' '$ROOT/drill/drill.sh' | grep -q 'still applied'"
# Two lines were retired, and 'still applied' only pins one of them. The other
# was "(plus, unless re-run: dns.mode=none and NIC filtering from the D phase)"
# on the closing summary, which carries none of that string — so re-introducing
# THAT half stayed green while the check above read as though it covered both.
# So: no line the drill PRINTS calls the phase by that name at all. Matched
# case-sensitively on the "D phase"/"D-phase" shape rather than on "phase D",
# because the ledger call `phase D "D. The isolation contract, stated"` is a
# printed line and a correct one; it is the phase's own heading, not a claim
# about residue. The header states the positive version and is a comment, past
# this grep for the reason the check above gives.
check "drill: ...nor the closing line's version of the same promise" 1 "" \
  bash -c "grep -vE '^[[:space:]]*#' '$ROOT/drill/drill.sh' | grep -qE 'D[- ]phase'"

# The gate reads drills/<version>.md, so the emitter's own documentation lives
# beside the record format it produces.
check "drills/README documents the emitter" 0 "" grep -qF -- '--emit-record' "$ROOT/drills/README.md"
check "drills/README documents the audit-answers section the emitter writes" 0 "" \
  grep -qF '## Audit answers' "$ROOT/drills/README.md"
check "drills/README says the emitted record is a starting point" 0 "" \
  grep -qiF 'skeleton' "$ROOT/drills/README.md"
check "drills/README says where the shared run ID comes from" 0 "" \
  grep -qF -- '--run-id' "$ROOT/drills/README.md"

# Every extracted block and every scratch directory, including the two blocks
# and the fake-`sg` tree added in round 2 — a stray directory on /tmp holding an
# executable called `sg` is a worse leftover than a stray file.
rm -rf "$RECWORK" "$REXWORK"
rm -f "$LEDGERFN" "$VERDFN" "$SUMFN" "$RECFN" "$REEXECFN" "$SETFN"

# The docs keep the new promises.
check "help setup-host names BOX_SUBNET" 0 "BOX_SUBNET" "$BOX" help setup-host
check "help setup-host names BOX_STORAGE_SIZE (#340)" 0 "BOX_STORAGE_SIZE=200GiB box setup-host" "$BOX" help setup-host
check "help setup-host names the refusal" 0 "REFUSES" "$BOX" help setup-host
check "help doctor names the #80 signature" 0 "#80" "$BOX" help doctor
check "README documents BOX_SUBNET" 0 "" grep -qF 'BOX_SUBNET' "$ROOT/README.md"

check "teardown-host: honors --yes/BOX_YES (CI runs it unattended)" 0 "" \
  grep -qF 'BOX_YES' "$ROOT/host/teardown-host.sh"
check "teardown-host: points at box uninstall when done" 0 "" \
  grep -qF "box uninstall --everything" "$ROOT/host/teardown-host.sh"
check "teardown-host: --purge-incus is gone, and says what does it now (#332)" 2 "box uninstall --everything" bash "$ROOT/host/teardown-host.sh" --purge-incus
# ...and the other side of that contract (#113): consent NOT given and no
# terminal to ask on is a usage error, not a mute 'aborted'. Driven for real —
# the gate sits above the first 'incus' call, so a daemon-free run reaches it.
check "teardown-host: refuses without a TTY and names the override (#113)" 2 \
  "--yes (or BOX_YES=1) means yes" env -u BOX_YES FAKE_UID=0 PATH="$SHIMDIR:$NOSUDO" bash "$ROOT/host/teardown-host.sh" </dev/null

# #102's race, pinned as a CLASS rather than at the one site that had it
# (#107). A daemon-free run cannot exercise a UFW teardown, so the shape is
# pinned instead: nowhere under host/, drill/, or bin/box may a known
# multi-line writer be piped into a line reader. `Status: active` is ufw's
# FIRST line, so the
# reader matches, closes the pipe, ufw takes SIGPIPE, and the pipeline
# yields 141 — under pipefail the branch silently reads false and the whole
# firewall block is skipped on a host the operator was told is clean.
#
# Swept, not per-file, because absence of pipefail is what made drill/wipe.sh
# survive the same shape: a file is only ever one `set -o pipefail` — the kind
# of robustness tweak that sails through review — from being #102 again. The
# sweep closes the class, so a new host/ or drill/ script — or a new bin/box
# site — inherits the pin for free instead of being one more site someone has
# to remember. bin/box joined the sweep after #134 removed its existing class.
# Comment lines are stripped before matching: each fix's own commentary quotes
# the racing shape to explain it, and a pin that cannot tell prose from code
# would fail on the very comment documenting why it exists.
#
# BOTH halves of the matcher are alternations, and both were widened in #124:
#
#   · READERS. Pinning `| grep` guarded the instance spelling, not the class.
#     `head -n1`, `sed -n '1p;q'` and `awk '/x/ {print; exit}'` all close the
#     pipe early and produce the identical wrong answer under pipefail. The
#     alternation is deliberately NOT restricted to the early-exit spellings
#     (`grep -q` but not `grep -c`, `sed …q` but not `sed s///`): telling
#     those apart by regex is exactly the kind of precision that rots, and
#     the house idiom is to capture first anyway — all six `ufw status` sites
#     in the tree already do. Banning the pipe outright costs nothing real
#     and cannot be defeated by a spelling nobody enumerated.
#
#   · WRITERS. Enumerated, not generalised. `incus config trust list` joins
#     `ufw status` because host/revoke-user.sh used it as a leftover-detection
#     condition under `set -euo pipefail` (#124). bin/box adds its multi-line
#     `incus` writers, `boxes_csv`, and the export metadata reader (#134). A
#     generic "no multi-line writer feeds a reader" matcher is unwritable here:
#     ~150 legitimate `| grep` sites exist across host/ and drill/, nearly all
#     reading an already-captured string back out of `printf '%s\n' "$var"`.
#     So the sweep claims exactly what it can check — THESE writers are never
#     piped — and grows one named writer at a time.
# shellcheck disable=SC2016  # "$1" is the subshell's positional, passed below
check "no multi-line writer is piped into a line reader under host/, drill/, or bin/box" 0 "" \
  bash -c 'bad=""
    for f in "$1"/host/*.sh "$1"/drill/*.sh "$1"/bin/box; do
      if [ "$f" = "$1/bin/box" ]; then
        writers="ufw status|incus [^|]*|boxes_csv|tar -xOf"
      else
        writers="ufw status|incus config trust list"
      fi
      awk '\''
        /^[[:space:]]*#/ { next }
        {
          line = $0
          if (logical != "") logical = logical line
          else logical = line
          if (line ~ /\\[[:space:]]*$/) {
            sub(/\\[[:space:]]*$/, "", logical)
            next
          }
          print logical
          logical = ""
        }
        END { if (logical != "") print logical }
      '\'' "$f" \
        | grep -qE "($writers)[^|]*\| *(grep|head|sed|awk|read)" \
        && bad="$bad ${f#"$1"/}"
    done
    [ -z "$bad" ] || { printf "racing reads in:%s\n" "$bad"; exit 1; }' \
    _ "$ROOT"

# The same race with bash's printf, which writes line by line, and with 'id',
# whose groups can outgrow one write: a user in many groups read as not in
# 'incus'. For these two only the readers that stop early are banned (#315).
# shellcheck disable=SC2016  # expands in the child
check "no printf or id is piped into a reader that stops early, in bin/box, install.sh and host/" 0 "" \
  bash -c 'bad="$(grep -hE "(printf|id -nG)[^|]*\| *(tr [^|]*\| *)?(head|grep +-[a-zA-Z]*[qm])" \
      "$1/bin/box" "$1/install.sh" "$1"/host/*.sh | grep -v "^ *#" || true)"
    [ -z "$bad" ] || { printf "%s\n" "$bad"; exit 1; }' _ "$ROOT"

# What teardown-host takes out of UFW, driven against a ufw that is off, whose rules
# only 'show added' lists (#312). Every other command is swallowed.
UFWDEL="$(mktemp -d)"
cat > "$UFWDEL/ufw" <<'SHIM'
#!/usr/bin/env bash
case "$*" in
  "show added") echo "Added user rules (see 'ufw status' for running firewall):"; cat "$UFW_RULES" ;;
  status*) echo "Status: inactive" ;;
  *) [ -z "${UFW_REFUSES:-}" ] || exit 1
     want="$*"; want="${want/route delete/route}"; want="ufw ${want#delete }"
     while IFS= read -r l; do [ "${l//\'/}" = "$want" ] || printf '%s\n' "$l"; done < "$UFW_RULES" > "$UFW_RULES.new"
     mv "$UFW_RULES.new" "$UFW_RULES" ;;
esac
SHIM
chmod +x "$UFWDEL/ufw"
cat > "$UFWDEL/kept" <<'RULES'
ufw allow 22/tcp comment 'not on boxnet at all'
ufw allow in on boxnet9 to any port 9
RULES
{ cat "$UFWDEL/kept"; printf '%s\n' "ufw allow in on boxnet to 10.88.0.1 port 9997 proto tcp comment 'box-firewall.d'" \
    'ufw deny in on boxnet' 'ufw route allow in on boxnet' 'ufw deny in on boxnet from 10.0.0.0/8'; } > "$UFWDEL/rules"
sed -n '/^ufw_rules() {/,/^done/p' "$ROOT/host/teardown-host.sh" > "$UFWDEL/part"
# shellcheck disable=SC2016,SC2120  # expands in the child shell; one caller passes a variable
ufwdel() { env PATH="$UFWDEL:$PATH" UFW_RULES="$UFWDEL/rules" "$@" bash -c 'set -euo pipefail; . "$1"' _ "$UFWDEL/part" 2>&1; }
check "teardown-host: names each UFW rule that it deletes (#312)" 0 "UFW: ufw delete deny in on boxnet from 10.0.0.0/8" ufwdel UFW_REFUSES=1
check "teardown-host: a rule that UFW keeps is reported (#312)" 0 "sudo ufw route delete allow in on boxnet" ufwdel UFW_REFUSES=1
# shellcheck disable=SC2119
ufwdel >/dev/null
check "teardown-host: takes box's rules out of a UFW that is off, and no other (#312)" 0 "" cmp "$UFWDEL/kept" "$UFWDEL/rules"
rm -rf "$UFWDEL"

# teardown-host, driven: every command it could change the host with is a stub.
TDW="$(mktemp -d)"
cat > "$TDW/incus" <<'SHIM'
#!/usr/bin/env bash
[ -z "${LABLOG:-}" ] || echo "${INCUS_REMOTE:-} ${INCUS_PROJECT:-}" >> "$LABLOG"
echo "incus $*" >> "$TD_LOG"
p=default; [ "$1" != --project ] || { p="$2"; shift 2; }   # drill/wipe.sh names one
# TD_DEAD never answers, TD_HANG neither and takes its time, TD_DIES stops with
# the first delete of a profile, TD_STOPS after teardown-host.
[ -z "${TD_HANG:-}" ] || sleep 3
[ -z "${TD_DEAD:-}${TD_HANG:-}" ] || exit 1
[ -z "${TD_DIES:-}" ] || ! grep -q '^incus profile delete' "$TD_LOG" || exit 1
[ -z "${TD_STOPS:-}" ] || ! grep -q '^iptables ' "$TD_LOG" || exit 1
there() { [ -n "${TD_KEEP:-}" ] || ! grep -qx 'incus network delete boxnet' "$TD_LOG"; }
case "$*" in
  "project list -f csv -c n") echo "${TD_PROJECT:-default (current)}"
    [ "$(grep -c '^incus project list' "$TD_LOG")" != "${TD_PARTIAL_AT:-0}" ] || exit 1 ;;
  "network list -f csv") echo 'eth0,physical,NO,,,,0,'; ! there || echo 'boxnet,bridge,YES,10.88.0.1/24,none,,2,CREATED' ;;
  "network show boxnet")
    there || exit 1
    printf 'used_by:\n  - /1.0/profiles/box-profile\n'
    grep -q '^incus.* delete -f mine' "$TD_LOG" || printf '  - /1.0/instances/mine\n'
    [ -z "${TD_USES:-}" ] || printf '  - /1.0/%s\n' "$TD_USES"
    [ -z "${TD_GRANT:-}" ] || printf '  - /1.0/instances/web?project=user-0\n  - /1.0/profiles/box-profile?project=user-0\n'
    [ -z "${TD_LAB:-}" ] || printf '  - /1.0/instances/web?project=root\n'
    [ -z "${TD_GONE:-}" ] || printf '  - /1.0/profiles/box-profile?project=user-%s\n' "$TD_GONE" ;;
  "profile show box-profile")
    printf 'devices:\n  eth0:\n    network: boxnet\nused_by:\n'
    grep -q '^incus.* delete -f mine' "$TD_LOG" || printf '  - /1.0/instances/mine\n'
    [ -z "${TD_ON_PROFILE:-}" ] || printf '  - /1.0/%s\n' "$TD_ON_PROFILE" ;;
  "profile list -f csv") echo 'default,,0'; [ -z "${TD_PROFILE:-}" ] || [ "$p" != "${TD_PROFILE_IN:-default}" ] || echo 'box-profile,,1' ;;
  "query /1.0/profiles?recursion=1") printf '[\n\t{\n\t\t"description": "two\\nboxnet,lines",\n\t\t"name": "%s"\n\t}\n]\n' "$([ "${TD_PROFILE_IN:-default}" != default ] || echo "${TD_PROFILE:+box-profile}")" ;;
  "query /1.0/networks?recursion=1") printf '[\n\t{\n\t\t"name": "%s"\n\t}\n]\n' "$(! there || echo boxnet)" ;;
  "project show default") printf 'config:\n  features.images: "true"\n  limits.disk: "9"\n  limits.disk.pool.default: "5"\n' ;;
  "project edit default") cat > "$TD_LOG.project" ;;
  "project show "*) [ -n "${TD_NONAME:-}" ] || echo 'description: User restricted project for "gig" (4000000001)' ;;
  "list user.box=1 "*) [ -z "${TD_NOLIST:-}" ] || exit 1; [ "$p" != default ] || grep -q '^incus.* delete -f mine' "$TD_LOG" || echo mine ;;
  "info twin") [ "$p" = "${TD_TWIN:-}" ] && ! grep -q '^incus.* delete -f twin' "$TD_LOG" ;;
  "info "*) exit 1 ;;
  "delete -f twin") [ -z "${TD_TWINSTAYS:-}" ] ;;
  "list -f csv -c n") [ "$p" != "${TD_TWIN:-}" ] || { [ -z "${TD_TWINSTAYS:-}" ] && grep -q '^incus.* delete -f twin' "$TD_LOG"; } || echo twin ;;
  "storage delete default") [ -z "${TD_POOL:-}" ] ;;
esac
SHIM
# shellcheck disable=SC2016  # expands in the child shell
printf '#!/bin/sh\necho "sudo $*" >> "$TD_LOG"\n[ -z "${TD_NORIGHT:-}" ]\n' > "$TDW/sudo"
printf '#!/bin/sh\nshift 4; exec /usr/bin/timeout 1 "$@"\n' > "$TDW/timeout"   # a hang ends soon here
# shellcheck disable=SC2016  # expands in the child shell
printf '#!/bin/sh\n[ -n "${TD_LINK:-}" ]\n' > "$TDW/ip"
chmod +x "$TDW/incus" "$TDW/sudo" "$TDW/ip" "$TDW/timeout"
# Never the real ones: a run of this suite as root would delete them.
mkdir "$TDW/sudoers.d" "$TDW/shares"; export BOX_SUDOERS_D="$TDW/sudoers.d" BOX_SHARE_DIR="$TDW/shares"
# As root, on a host without sudo (#312): what changes the host is a stub that logs.
TDR="$TDW/nosudo"; mkdir "$TDR"; cp "$TDW/incus" "$TDW/ip" "$TDW/timeout" "$TDR"
cat > "$TDR/nft" <<'SHIM'
#!/bin/sh
echo "${0##*/} $*" >> "$TD_LOG"
case "${0##*/} $*" in
  "ufw show added") [ -z "${TD_BADUFW:-}" ] || exit 1; [ -n "${TD_NOUFW:-}" ] || { [ -z "${TD_KEEPUFW:-}" ] && grep -q '^ufw delete' "$TD_LOG"; } || echo "ufw allow in on boxnet to any port 9 comment 'a b'" ;;
esac
SHIM
chmod +x "$TDR/nft"
for k in systemctl rm rmdir find ufw iptables docker apt-get; do ln -s nft "$TDR/$k"; done
nosudo() { local u="$1" f="$2"; shift 2; : > "$TDW/log"; env TD_LOG="$TDW/log" FAKE_UID="$u" PATH="$TDR:$SHIMDIR:$NOSUDO" "$@" bash "$ROOT/$f" --yes ${TDARG:+"$TDARG"} 2>&1; }
teardown() { nosudo 0 host/teardown-host.sh "$@"; }
check "teardown-host: a granted user's box refuses it, with the command (#312)" 1 "user-0   (box revoke root --purge)" teardown TD_GRANT=1
check "teardown-host: ...or, for an account that is gone, the two that work (#312)" 1 \
  "sudo useradd -M -u 4000000001 gig; box revoke gig --purge)" teardown TD_GONE=4000000001
check "teardown-host: ...also where Incus has no name for it (#312)" 1 \
  "sudo useradd -M -u 4000000001 <its old name>; box revoke" teardown TD_GONE=4000000001 TD_NONAME=1
check "teardown-host: ...before anything is removed (#312)" 1 "" grep -vE '^incus .*(list|show)( |$)' "$TDW/log"
# Nor is the admin's own to lose: named, with box's boxes still there (#312).
for k in TD_USES=instances/web TD_USES=instances/mine2 TD_USES=profiles/lab TD_USES=profiles/box-profile2 TD_USES=networks/vlan5 TD_ON_PROFILE=instances/web; do
  check "teardown-host: what is not box's refuses it, by name (#312): $k" 1 "  ${k#*=}   (not of box: take those off" teardown "$k"
  check "teardown-host: ...before anything is removed (#312): $k" 1 "" grep -vE '^incus .*(list|show)( |$)' "$TDW/log"
done
refused() { grep -c "^  " "$TDW/refused"; }
teardown TD_USES=instances/web TD_GRANT=1 > "$TDW/refused"
check "teardown-host: ...beside a granted user's project, and nothing of box's own (#312)" 0 "2" refused
check "teardown-host: deletes box's boxes (#312)" 0 "Teardown complete" teardown A=1
td_deleted() { sed -n 's/^incus delete -f //p' "$TDW/log" | paste -sd' '; }
check "teardown-host: ...really (#312)" 0 "" test "$(td_deleted)" = mine
check "teardown-host: box's disk limits go, and nothing else of the project (#340)" 0 "" test "$(cat "$TDW/log.project")" = $'config:\n  features.images: "true"'
for k in TD_KEEP TD_LINK; do
  check "teardown-host: a boxnet that stays ends it (#312): $k" 1 "its firewall was left in place" teardown $k=1
  check "teardown-host: ...with the firewall still there (#312): $k" 1 "" grep -v '^incus ' "$TDW/log"
done
teardown TD_LAB=1 > "$TDW/lab"
check "teardown-host: a project that box grant did not make is only named (#312)" 0 "" grep -qx '  project root' "$TDW/lab"
# What Incus does not say is not a "no" (#312).
for k in TD_DEAD=1 TD_HANG=1 TD_NOLIST=1 TD_PROJECT=user-1000; do
  check "teardown-host: an Incus that does not answer, or not to this user, ends it (#312): $k" 1 "Nothing was removed" teardown $k
  check "teardown-host: ...before anything is removed (#312): $k" 1 "" grep -vE '^incus .*(list|show)( |$)' "$TDW/log"
done
check "teardown-host: an Incus that stops answering keeps the firewall (#312)" 1 "firewall was left in place" teardown TD_DIES=1
check "teardown-host: ...all of it (#312)" 1 "" grep -v '^incus ' "$TDW/log"
check "teardown-host: a profile that stays is named (#312)" 1 "Incus still has: box-profile" teardown TD_PROFILE=1
check "teardown-host: goes through where the admin's boxes are all there is (#312)" 0 "Teardown complete" teardown TD_NONE=1
check "teardown-host: ...and leaves box's package, its firewall and Incus as they are (#332)" 1 "" grep -E '^(nft|systemctl|apt-get) ' "$TDW/log"
# Docker changes the same tables; without -w a call that meets it just fails.
check "teardown-host, box-firewall: iptables waits for its lock (#312)" 1 "" \
  grep -nE '^[^#]*iptables -[^w]' "$ROOT/host/teardown-host.sh" "$ROOT/host/box-firewall.sh"
share_order() { sed -n "s|^find $TDW/sudoers.d -maxdepth 1 ( -name box-share-\* -o -name .box-share-\*.tmp ) -delete$|rule|p; s|^rm -rf -- $TDW/shares$|record|p" "$TDW/log" | paste -sd' '; }
check "teardown-host: ...the shares of box grant, the rule first (#318)" 0 "rule record" share_order
stack_left() { mkdir -p "$TDW/var/lib/box"; : > "$TDW/var/lib/box/stack"; BOX_VAR="$TDW/var" nosudo 0 host/teardown-host.sh "$@" >/dev/null; grep -qx "rm -f $TDW/var/lib/box/stack" "$TDW/log"; }
stack_order() { grep '^rm -f ' "$TDW/log" | tail -n 2 | head -n 1; }
check "teardown-host: ...and the mark that keeps box's package on the host (#332)" 0 "" stack_left
check "teardown-host: ...the locks of 'box disk' and 'box gpu' go before it (#332)" 0 "rm -f $BOX_DISK_LOCK $BOX_GPU_ROOT/etc/box/gpu.lock" stack_order
check "teardown-host: ...not when something of box is left (#332)" 1 "" stack_left TD_PROFILE=1
check "teardown-host: root without sudo gets to the end (#312)" 0 "Teardown complete" nosudo 0 host/teardown-host.sh
for k in 'ufw delete allow in on boxnet to any port 9 comment a b' 'iptables -w -D DOCKER-USER -i boxnet -j ACCEPT'; do
  check "teardown-host: ...with: $k (#312)" 0 "" grep -qxF "$k" "$TDW/log"
done
check "teardown-host: is not complete with a UFW rule left (#312)" 1 "still there: UFW rules" nosudo 0 host/teardown-host.sh TD_KEEPUFW=1
check "teardown-host: ...or with rules of UFW that cannot be read (#312)" 1 "cannot read UFW's rules" nosudo 0 host/teardown-host.sh TD_BADUFW=1
check "teardown-host: with another default remote, deletes on this host (#312)" 0 "" here_only teardown
mv "$TDR/incus" "$TDW/away"
check "teardown-host: goes through where Incus is gone already (#312)" 0 "Teardown complete" teardown
check "teardown-host: ...but not from under a bridge that is still up (#312)" 1 "sudo ip link delete boxnet" teardown TD_LINK=1
mv "$TDW/away" "$TDR/incus"
check "teardown-host: a user without sudo is told so (#312)" 1 "Run it as root" nosudo 1000 host/teardown-host.sh
check "teardown-host: ...before anything is touched (#312)" 0 "" test ! -s "$TDW/log"
# drill/wipe.sh, driven with the same stubs, over a daemon with three projects.
P3=$'default (current)\nuser-1000\nuser-1001'
wipe() { nosudo 0 drill/wipe.sh TD_PROJECT="$P3" "$@"; }
wiped() { grep -qxF "$1" "$TDW/log"; }
check "wipe: names a granted user's project, which stays (#312)" 0 "box revoke <user with uid 1001> --purge" wipe
check "wipe: a three-project daemon finishes clean" 0 "clean — no instance" wipe TD_TWIN=user-1001
# A profile in ANY project holds the shared network (#263).
for project in default user-1000 user-1001; do
  check "wipe: deletes box-profile from $project" 0 "" wiped "incus --project $project profile delete box-profile"
done
check "wipe: never deletes an unrelated profile" 1 "" grep -q 'profile delete default' "$TDW/log"
check "wipe: deletes an untagged box of the drill in another project" 0 "" wiped "incus --project user-1001 delete -f twin"
# shellcheck disable=SC2016
check "wipe: deletes profiles before the shared network" 0 "" bash -c '
  p="$(grep -n -- "--project user-1001 profile delete box-profile" "$1" | cut -d: -f1)"; n="$(grep -n "^incus network delete boxnet" "$1" | cut -d: -f1)"
  [ -n "$p" ] && [ -n "$n" ] && [ "$p" -lt "$n" ]' _ "$TDW/log"
for k in 'incus network delete boxnet' 'ufw delete allow in on boxnet to any port 9 comment a b'; do
  check "wipe: ...and has teardown-host do the rest: $k" 0 "" wiped "$k"
done
wipe_unclean() { local o rc; o="$(wipe "$@")"; rc=$?; echo "$o"; [ "$rc" = 1 ] && ! grep -q "clean — " <<<"${o//NOT clean — }"; }
check "wipe: a teardown-host that refuses is passed on (#312)" 0 "NOT clean — teardown-host.sh" wipe_unclean TD_LAB=1
check "wipe: ...also for a container of the admin's own (#312)" 0 "deleted before it is gone" wipe_unclean TD_USES=instances/web
check "wipe: ...with the firewall still there (#312)" 1 "" grep -E '^(nft|systemctl) ' "$TDW/log"
check "wipe: a box that stays is not clean" 0 "still present: twin@user-1000" wipe_unclean TD_TWIN=user-1000 TD_TWINSTAYS=1
check "wipe: ...nor a profile in another project" 0 "still present: box-profile@user-1001" wipe_unclean TD_PROFILE=1 TD_PROFILE_IN=user-1001
check "wipe: a partial project list ends it, before a delete" 0 "project inventory FAILED" wipe_unclean TD_PARTIAL_AT=1
check "wipe: ...and says how to see why (#312)" 0 "or not to you (see: incus project list)" wipe_unclean TD_PARTIAL_AT=1
check "wipe: ...really" 1 "" grep delete "$TDW/log"
check "wipe: ...and one at the verdict is not clean" 0 "project inventory FAILED" wipe_unclean TD_PARTIAL_AT=3
check "wipe: an Incus that stops answering is not clean (#312)" 0 "NOT clean" wipe_unclean TD_DIES=1
check "wipe: ...nor one that stops after the teardown (#312)" 0 "project inventory FAILED" wipe_unclean TD_STOPS=1
check "wipe: does not wait for an Incus that never answers (#312)" 0 "project inventory FAILED" wipe_unclean TD_HANG=1
wipe_pool() { TDARG=--purge-storage wipe_unclean TD_POOL=1; }
check "wipe: --purge-storage with a pool that stays is not clean" 0 "still present: pool:default" wipe_pool
for u in "" TD_NORIGHT=1; do
  wipe_user() { : > "$TDW/log"; env TD_LOG="$TDW/log" FAKE_UID=1000 PATH="${u:+$TDW:}$TDR:$SHIMDIR:$NOSUDO" ${u:+"$u"} bash "$ROOT/drill/wipe.sh" --yes 2>&1; }
  check "wipe: a user whose sudo is ${u:-not there} is told first (#312)" 1 "Nothing was removed" wipe_user
  check "wipe: ...before Incus is asked (#312): ${u:-none}" 1 "" grep incus "$TDW/log"
done
mv "$TDR/incus" "$TDW/away"
check "wipe: works on a host without Incus" 0 "clean — Incus is not installed" nosudo 0 drill/wipe.sh
check "wipe: ...taking box's rules in UFW" 0 "" wiped 'ufw delete allow in on boxnet to any port 9 comment a b'
mv "$TDW/away" "$TDR/incus"
wipe_asks() { : > "$TDW/log"; env TD_LOG="$TDW/log" TD_PROJECT="$P3" TD_TWIN=user-1001 FAKE_UID=0 PATH="$TDR:$SHIMDIR:$NOSUDO" bash "$ROOT/drill/wipe.sh" </dev/null; }
check "wipe: asks with the names that it deletes, and not without a terminal (#312)" 2 "default mine (a box)" wipe_asks
check "wipe: ...also what only has a name of the drill's (#312)" 2 "user-1001 twin (NOT a box" wipe_asks
check "wipe: ...before it deletes one (#312)" 1 "" grep delete "$TDW/log"
check "wipe: with another default remote, deletes on this host (#312)" 0 "" here_only wipe
# The drill deletes what box installed and what the run made, and nothing else (#312).
mkdir -p "$TDW/dc/bin" "$TDW/dc/path"
sed -n '/^  # >>> drill claims/,/^  # <<< drill claims/p' "$ROOT/drill/drill.sh" > "$TDW/dc/part"
sed -n '/^DRILL_NAMES=/p' "$ROOT/drill/drill.sh" > "$TDW/dc/names"
sed -n '/^# Criterion (p) runs/,/^fi$/p' "$ROOT/drill/multiuser.sh" > "$TDW/dc/multi"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\n[ -z "$DC_DOWN" ] || exit 1\nprintf "$DC_LIST"\n' > "$TDW/dc/path/incus"
printf '#!/bin/sh\nexec "$@"\n' > "$TDW/dc/path/sudo"; chmod +x "$TDW/dc/path"/*
# shellcheck disable=SC2016  # expands in the child shell
claims() { env DC_DOWN= DC_LIST= ADMINBOX=drill-admin PATH="$TDW/dc/path:$PATH" "$@" \
  bash -c 'set -u; . "$1/names"; . "$1/${PART:-part}"; echo through' _ "$TDW/dc" 2>&1; }
check "drill: starts beside boxes with other names (#312)" 0 "through" claims DC_LIST='web\nmy-archive\n'
check "drill: does not start where a box has a name that it deletes (#312)" 1 "uses and deletes: archive tpl" claims DC_LIST='web\ntpl\narchive\n'
check "drill: ...nor where Incus does not say (#312)" 1 "Nothing was changed" claims DC_DOWN=1
check "multiuser: starts beside stopped boxes (#312)" 0 "through" claims PART=multi DC_LIST='web,STOPPED\n'
check "multiuser: does not start where it would stop a box (#312)" 1 "there are: web" claims PART=multi DC_LIST='web,RUNNING\nold,STOPPED\n'
check "multiuser: ...or delete one (#312)" 1 "there are: drill-admin" claims PART=multi DC_LIST='drill-admin,STOPPED\n'
for f in drill multiuser; do
  check "$f: pins this host's Incus (#312)" 0 "" grep -qx 'export INCUS_PROJECT=default INCUS_REMOTE=local' "$ROOT/drill/$f.sh"
done
rm -f "$LABLOG"
# The drill's note that host setup has nftables to install (#313): UFW does not
# count, and an nft in a sbin directory does. That directory is $1 here.
drill_nonft() {
  mkdir -p "$TDW/$1" "$TDW/empty"; [ "$1" = ufw ] || : > "$TDW/$1/nft"; : > "$TDW/$1/ufw"; chmod +x "$TDW/$1"/*
  sed -n '/^  fw_absent_pre=0$/,/^  fi$/p' "$ROOT/drill/drill.sh" | sed "s|/usr/sbin:/sbin|$TDW/$1|" > "$TDW/part"
  # shellcheck disable=SC2016  # expands in the child shell
  "$BASH" -c 'PATH="$2:$3"; . "$1"; echo "absent=$fw_absent_pre"' _ "$TDW/part" "$TDW/empty" "$([ "$1" != ufw ] || echo "$TDW/ufw")"
}
# What runs beside the drill, such as a 'box new &', ends with it.
# shellcheck disable=SC2016  # expands in the child shell
drill_bg() { bash -c 'set -u; no_interrupt() { :; }; eval "$(sed -n "/^drill_restore() {/,/^}/p" "$1")"; trap drill_restore EXIT
  sleep 60 >/dev/null 2>&1 & echo "$!"' _ "$ROOT/drill/drill.sh"; }
drill_bg_left() { local p; p="$(drill_bg)"; [ -n "$p" ] && timeout 20 tail --pid="$p" -f /dev/null; }
check "drill: what it runs in the background ends with it (#335)" 0 "" drill_bg_left
check "drill: a host with UFW and no nft has none (#313)" 0 "absent=1" drill_nonft ufw
check "drill: ...and one whose nft is in sbin has it (#313)" 0 "absent=0" drill_nonft sbin
int_td() {   # int_td <the call> <script>
  : > "$TDW/log"
  int_at "$1" "$TDR" env TD_LOG="$TDW/log" TD_PROJECT="$P3" FAKE_UID=0 PATH="$INTSHIM:$TDR:$SHIMDIR:$NOSUDO" bash "$ROOT/$2" --yes
}
check "teardown-host: ^C ends it at the first delete (#312)" 0 "exit 130, calls: 1" int_td "delete -f" host/teardown-host.sh
check "teardown-host: ...at one whose failure it would shrug off (#312)" 0 "exit 130, calls: 1" int_td "delete box-profile" host/teardown-host.sh
check "teardown-host: ...and at a command of UFW (#312)" 0 "exit 130, calls: 1" int_td "ufw delete" host/teardown-host.sh
check "wipe: ^C ends it at the first delete (#312)" 0 "exit 130, calls: 1" int_td "delete -f" drill/wipe.sh
check "wipe: ...and in teardown-host (#312)" 0 "exit 130, calls: 1" int_td "ufw delete" drill/wipe.sh
# The scripts of the drill call sudo as they go. Its command has a terminal of its own:
# of that ^C only sudo itself dies.
# shellcheck disable=SC2016  # expands in the stub and in the child shell
printf '#!/bin/bash\nkill -INT $$\n' > "$TDW/sudo"
# shellcheck disable=SC2016
drill_int() { env --default-signal=INT setsid -w env PATH="$TDW:$PATH" bash -c '. "$1"; sudo x || true; echo went on' _ "$ROOT/drill/interrupt.sh"; }
check "drill: a ^C at a command of sudo's ends the script (#312)" 130 "" drill_int
unset BOX_SUDOERS_D BOX_SHARE_DIR
rm -rf "$TDW" "$INTSHIM"

# ---------------------------------------------------------------------------
# box uninstall --everything (#321), driven over a host made of files: every
# command that reads or changes the host is a stub on them. The scripts it calls,
# revoke-user.sh and teardown-host.sh, have their own tests and are stubs here too.
# ---------------------------------------------------------------------------
UE="$(mktemp -d)"; mkdir "$UE/bin" "$UE/host"
cp "$ROOT"/host/{uninstall,record,incus,as-root,gpu,disk}.sh "$UE/host/"
cat > "$UE/host/revoke-user.sh" <<'SHIM'
echo "revoke $* BOX_YES=${BOX_YES:-}" >> "$UE/log"
[ -z "${UE_NOREVOKE:-}" ] || exit 1
sed -i '/^user-/d' "$UE/h/projects" "$UE/h/profiles" "$UE/h/instances" "$UE/h/volumes"
sed -i '/,incusbr-1000,/d' "$UE/h/networks"
SHIM
cat > "$UE/host/teardown-host.sh" <<'SHIM'
echo "teardown $* ${BOX_EVERYTHING:-}" >> "$UE/log"
[ -z "${UE_NOTEARDOWN:-}" ] || exit 1
sed -i '/^default,[^,]*,1,/d' "$UE/h/instances"; sed -i '/,box-profile$/d' "$UE/h/profiles"; sed -i '/,boxnet,/d' "$UE/h/networks"
rm -f "$UE/h/boxnet-used"
[ -z "${UE_LATE:-}" ] || echo "${UE_LATE#* }" >> "$UE/h/${UE_LATE%% *}"   # a second admin, meanwhile
SHIM
cat > "$UE/bin/incus" <<'SHIM'
#!/usr/bin/env bash
# Lists are JSON, as 'incus query' prints it. In the files here a ; is a comma of a name.
h="$UE/h"; [ -z "${UE_DEAD:-}" ] && [ ! -e "$h/no-incus" ] && [ -e "${INCUS_SOCKET:-$h/var/lib/incus/unix.socket}" ] || { echo "Error: The incus daemon doesn't appear to be started" >&2; exit 1; }
[ "$1" = query ] || set -- "${@//,/;}"
list() {   # list <file> <key of field 1> <key of field 2>...: stdin or a file of rows
  local f="$1"; shift
  awk -F, -v keys="$*" 'BEGIN { n = split(keys, k, " "); print "[" } NF { if (r++) print "\t},"; print "\t{\n\t\t\"description\": \"two\\nlines,of it\","
    for (i = 1; i <= n; i++) if (k[i] != "-" && $i != "") { v = $i; gsub(/;/, ",", v); if (v == "YES" || v == "yes") v = "true"; else if (v == "NO" || v == "no") v = "false"; else v = "\"" v "\""
      if (split(k[i], s, "/") == 2) print "\t\t\"" s[1] "\": {\n\t\t\t\"" s[2] "\": " v "\n\t\t},"; else print "\t\t\"" k[i] "\": " v "," } }
    END { if (r) print "\t}"; print "]" }' "$f"
}
db() { [ -z "${UE_DB:-}" ] || printf '%s\n' "$@"; }
used() { printf '{\n\t"used_by": [\n'; sed -n 's/^ *- \(.*\)/\t\t"\1",/p'; printf '\t]\n}\n'; }
p=default; [ "$1" != --project ] || { p="$2"; shift 2; }
gone() { grep -q "$1" "$h/$2" || { echo "Error: not found" >&2; exit 1; }; echo "incus $p: $3" >> "$UE/log"; sed -i "/$1/d" "$h/$2"; }
case "$*" in
  "query /1.0/projects?"*) sed 's/^user-.*/&,boxnet/' "$h/projects" | list - name config/restricted.networks.access ;;
  "query /1.0/profiles?"*) list "$h/profiles" project name ;;
  "query /1.0/storage-pools?"*) sed 's/$/,btrfs/; s/^\(bulk,.*\),btrfs/\1,dir/' "$h/pools" | list - name config/user.box.grant driver ;;
  "query /1.0/storage-pools/"*/resources) printf '{\n\t"space": {\n\t\t"used": 4096\n\t}\n}\n' ;;
  "query /1.0/storage-pools/"*/buckets*) list /dev/null ;;
  "query /1.0/storage-pools/"*/volumes*) o="${2#*pools/}"; grep ",${o%%/*}\$" "$h/volumes" | sed 's/\(,custom,data\),.*/\1,x,1,5368709120/' | list - project type name - config/user.box.disk config/size ;;
  "query /1.0/storage-pools/default") printf '%s\n' '  - /1.0/profiles/default' "${UE_POOLUSED:+  - /1.0/$UE_POOLUSED}" | used ;;
  "query /1.0/instances?"*) list "$h/instances" project name expanded_config/user.box type ;;
  "query /1.0/networks?"*) list "$h/networks" project name type managed ;;
  "query /1.0/networks/boxnet") cat "$h/boxnet-used" 2>/dev/null | used ;;
  "query /1.0/images?"*) list "$h/images" project fingerprint cached ;;
  "query /1.0/certificates?"*) { echo incus-user-4000000001,f00; db 'lap;\"top,f01'; } | list - name fingerprint ;;
  "query /1.0/network-acls?"*) db default,web-only user-1000,theirs | list - project name ;;
  "query /1.0/network-zones?"*) db default,lan.example | list - project name ;;
  "query /1.0/network-address-sets?"*) db default,office | list - project name ;;
  "query /1.0/network-integrations?"*) db ovn | list - name ;;
  "query /1.0") if [ -z "${UE_DB:-}" ]; then printf '{\n\t"config": {}\n}\n'; else printf '{\n\t"config": {\n\t\t"core.https_address": ":8443"\n\t}\n}\n'; fi ;;
  "project get "*" user.box.service") echo "${UE_SERVICE:-}" ;;
  "project get "*" user.box.pool") echo "${UE_POOL:-}" ;;
  "query --wait -X DELETE /1.0/projects/"*) n="${5#/1.0/projects/}"; n="${n%\?force=1}"; n="${n//%2C/;}"; gone "^$n\$" projects "project $n"
    sed -i "/^$n,/d" "$h/instances" "$h/profiles" "$h/volumes" "$h/images" ;;
  "profile device list default") cat "$h/devices" ;;
  "profile device remove default "*) gone "^$5\$" devices "device $5" ;;
  "profile delete "*) gone "^$p,$3\$" profiles "profile $3" ;;
  "storage show default") grep -q '^default,' "$h/pools" || exit 1; printf '%s\n' 'driver: btrfs' '  - /1.0/profiles/default' "${UE_POOLUSED:+  - /1.0/$UE_POOLUSED}" ;;
  "storage delete "*) [ -z "${UE_POOLSTAYS:-}" ] || exit 1; gone "^$3," pools "pool $3"
    [ -z "${UE_LATER:-}" ] || echo "${UE_LATER#* }" >> "$h/${UE_LATER%% *}" ;;
  "storage volume delete "*) gone "^$p,custom,$5,$4\$" volumes "volume $4/$5" ;;
  "delete -f "*) gone "^$p,$3," instances "instance $3" ;;
  "network show "*) grep -q "^$p,$3," "$h/networks" ;;
  "network delete "*) gone "^$p,$3," networks "network $3" ;;
  "image delete "*) gone "^$p,$3," images "image $3" ;;
  "config trust remove "*) echo "incus: cert $4" >> "$UE/log" ;;
  *) exit 1 ;;
esac
SHIM
cat > "$UE/bin/stub" <<'SHIM'
#!/usr/bin/env bash
h="$UE/h"; me="${0##*/}"
# What is not there any more after a purge of $@, by "<package> <needs> [recommends]"
# lines: whatever needs one of them, and then all that nothing asked for needs.
gone() { awk -v purged=" $* " -v rec="$rec" -v marks="$marks" '
    FILENAME ~ /packages$/ { has[$1]; next }
    FILENAME ~ /needs$/ { if ($3 == "" || rec) { n++; a[n] = $1; b[n] = $2 }; next }
    FILENAME == marks { if ($1 == "auto") auto[$2]; else { delete auto[$2]; manual[$2] }; next }
    { manual[$1] }
    END { for (p in has) if (index(purged, " " p " ")) out[p]
          do { more = 0; for (i = 1; i <= n; i++) if (a[i] in has && b[i] in out && !(a[i] in out)) { out[a[i]]; more = 1 } } while (more)
          for (p in manual) if (p in has && !(p in out) && !(p in auto)) keep[p]
          do { more = 0; for (i = 1; i <= n; i++) if (a[i] in keep && b[i] in has && !(b[i] in keep)) { keep[b[i]]; more = 1 } } while (more)
          for (p in has) if (!(p in keep)) print p }' "$h/packages" "$h/needs" ${marks:+"$marks"} "$h/manual"; }
hook=""; sim=""; marks=""; rec=1; while [[ "$me" = apt-* && "${1:-}" = -* ]]; do
  case "$1 ${2:-}" in "-s "*) sim=1; shift ;;
    "-o Dir::State::extended_states="*) marks="${2#*=}"; shift 2 ;;
    "-o APT::AutoRemove::RecommendsImportant=false") rec=""; shift 2 ;;
    "-o DPkg::Pre-Install-Pkgs::="*) hook="${2#*::=}"; shift 2 ;;
    "-o "*) shift 2 ;; *) break ;; esac; done
case "$me" in
  apt-get)
    case "$sim $*" in
      " check") exit "${UE_CHECK:-0}" ;;
      "1 purge --auto-remove "*) [ -z "${UE_APTBROKEN:-}" ] || exit 100; shift 2; gone "$@" | sed 's/$/ [1]/; s/^/Purg /' ;;
      "1 autoremove") gone | sed 's/$/ [1]/; s/^/Remv /' ;;
      " purge -y "*|" remove -y "*) echo "$1 ${*:3}" >> "$UE/log"; [ -z "${UE_NOPURGE:-}" ] || exit 100; verb="$1"; shift 2
        for p in "$@" ${UE_NEEDS:-}; do echo "$p 1 < - **REMOVE**"; done | sh -c "$hook" || exit 100
        for p; do if [ "$verb" = remove ]; then sed -i "s/^$p .*/$p 1 config-files/" "$h/packages"; else sed -i "/^$p /d" "$h/packages"; fi; [ "$p" != incus-base ] || { : > "$h/no-incus"; rm -rf "$h/var/lib/incus"; }; [ "$p" != box ] || rm -f "$h/bin/box"; done
        [ ! -e "$h/no-incus" ] || grep -q '^incus-client ' "$h/packages" || rm -rf "$UE/h/bin/incus" ;;
      *) echo "apt-get $*" >> "$UE/stray"; exit 1 ;;
    esac ;;
  apt-mark)
    if [ "$1" = showmanual ]; then awk 'NR == FNR { auto[$2] = $1 == "auto"; next } !auto[$1] { m[$1] } END { for (p in auto) if (!auto[p]) m[p]; for (p in m) print p }' "${marks:-/dev/null}" "$h/manual"
    elif [ "$1" = showhold ]; then printf '%s\n' ${UE_HOLD:-}
    elif [ -n "$marks" ]; then for p in "${@:2}"; do echo "$1 $p"; done >> "$marks"
    else echo "apt-mark $*" >> "$UE/log"; fi ;;
  apt-cache) for p in incus incus-base; do printf '%s\nReverse Depends:\n' "$p"; awk -v p="$p" '$2 == p { print "  " $1 }' "$h/needs"; done ;;
  dpkg-query) rc=0; f="$3"; shift 3
      case "$f" in *Conffiles*) for p; do echo "$p"; sed -n "s/^$p / /p" "$h/conffiles" 2>/dev/null; done; exit ;; esac
      case "$f" in *Provides*) while read -r p _; do printf 'installed\t%s\t\t%s\n' "$p" "$(awk -v p="$p" '$1 == p { printf "%s,", $2 }' "$h/needs")"; done < "$h/packages"; exit ;; esac
      for p; do s="$(sed -n "s/^$p //p" "$h/packages")"; [ -n "$s" ] || { rc=1; continue; }
      case "$f $s" in *Status*config-files) echo "$p config-files" ;; *Status*) echo "$p installed" ;; *) echo "$p ${s%% *}" ;; esac; done; exit "$rc" ;;
  dpkg) [ "$1" = --audit ] || echo "dpkg $*" >> "$UE/log" ;;
  systemctl)
    case "$*" in
      "is-active --quiet box-uninstall") [ -n "${UE_RUNNING:-}" ] ;;
      "show -P MainPID box-uninstall") echo 0 ;;
      "is-enabled "*) [ -e "$h/enabled" ] ;;
      "disable --now "*) rm -f "$h/enabled" ;;
      "stop "*) echo "systemctl $*" >> "$UE/log"
        if [[ "$*" = *incus.socket* ]]; then [ ! -e "$h/var/lib/incus/unix.socket" ] || echo "its door is open" >> "$UE/log"; [ -z "${UE_LAST:-}" ] || mkdir -p "$UE_LAST"; fi; [ -z "${UE_NOSTOP:-}" ] ;;
      "start "*) echo "systemctl start" >> "$UE/log" ;;
      "cat "*) [ ! -e "$h/no-incus" ] ;;   # the units of what a purge took
      "reset-failed "*) echo "systemctl $*" >> "$UE/log" ;;
    esac ;;
  systemd-run) echo "unit $*" >> "$UE/log"; [ -z "${UE_NOUNIT:-}" ] || exit 1
    while [ "$1" != bash ]; do shift; done; "$@" > "$UE/run/log" 2>&1; exit 0 ;;
  id) case "$1" in -u) echo "${FAKE_UID:-0}" ;; -nu) [ "$2" = 1000 ] && echo ann ;; -nG) awk -F: -v u="$2" '$4 == u { print $1 }' "$h/etc/group" ;; esac ;;
  gpasswd) echo "gpasswd $*" >> "$UE/log"; sed -i "s/^\($3:.*:\)$2\$/\1/" "$h/etc/group" ;;
  userdel) sed -i "/^$1:/d" "$h/etc/passwd" ;;
  groupdel) [ -n "${UE_NOGROUPDEL:-}" ] || sed -i "/^$1:/d" "$h/etc/group" ;;
  sleep) ;;
  nft) case "$*" in *"list ruleset") cat "$h/nft" ;; *) exit 1 ;; esac ;;
  iptables-save|ip6tables-save) ;;
  rm|rmdir|mkdir)   # the real one, and never outside this test
    for p; do case "$p" in -*|--|0700|"$UE"/*) ;; *) echo "$me $*" >> "$UE/stray"; exit 1 ;; esac; done
    exec "/usr/bin/$me" "$@" ;;
  *) echo "$me $*" >> "$UE/log"; exit 1 ;;   # ip, umount, ufw, iptables
esac
SHIM
chmod +x "$UE/bin/incus" "$UE/bin/stub"
for k in apt-get apt-mark apt-cache dpkg-query dpkg systemctl systemd-run id gpasswd userdel groupdel nft iptables-save ip6tables-save rm rmdir mkdir ip umount ufw iptables sleep box; do ln -s stub "$UE/bin/$k"; done
ue_host() {   # a host as box leaves it, with one box and one granted user
  rm -rf "$UE/h" "$UE/run" "$UE/log" "$UE/stray"; mkdir -p "$UE/h/etc/box/firewall.d" "$UE/h/bin" "$UE/h/var/lib/apt" "$UE/h/var/lib/incus" "$UE/h/sys/net/ipv4/conf/all" "$UE/h/sys/net/ipv6/conf/all"
  cp -P "$UE/bin/"* "$UE/h/bin/"; : > "$UE/log"; : > "$UE/h/var/lib/incus/unix.socket"
  ( cd "$UE/h" || exit
    printf '%s\n' default user-1000 > projects
    printf '%s\n' default,default default,box-profile user-1000,default user-1000,box-profile > profiles
    printf '%s\n' root eth0 > devices
    echo default, > pools
    printf '%s\n' default,one,1, user-1000,anns,1, > instances
    printf '%s\n' default,boxnet,bridge,YES,x default,incusbr0,bridge,YES,x default,incusbr-1000,bridge,YES,x default,ens3,physical,NO, > networks
    echo default,aaa,yes > images
    : > volumes; : > nft; : > var/lib/apt/extended_states
    printf '%s\n' 'box incus' 'incus incus-base' 'incus incus-client' 'incus lxcfs' 'incus libnew' > needs
    printf '%s\n' 'box 1' 'incus 1' 'incus-base 100' 'incus-client 10' 'lxcfs 5' 'libnew 7' 'theirs 9' > packages
    printf '%s\n' box theirs > manual
    echo 1 > sys/net/ipv4/ip_forward; echo 0 > sys/net/ipv4/conf/all/accept_redirects
    echo 1 > sys/net/ipv6/conf/all/forwarding; echo 2 > sys/net/ipv6/conf/all/accept_ra
    printf 'root:x:0:0:::\ndnsmasq:x:999:65534:::\n' > etc/passwd
    printf 'root:x:0:\nincus-admin:x:986:ann\nincus:x:987:\n' > etc/group
    printf 'ann:100000:65536\nroot:1000000:1000000000\n' | tee etc/subuid > etc/subgid
    echo 'tcp 9' > etc/box/firewall.d/gig.conf
    printf '%s\n' 'format 1' 'sysctl net/ipv4/ip_forward 0' 'sysctl net/ipv4/conf/all/accept_redirects 1' \
      'sysctl net/ipv6/conf/all/forwarding 0' 'sysctl net/ipv6/conf/all/accept_ra 1' had-user\ root had-group\ root \
      'made-subid subuid' 'made-subid subgid' 'package box' 'package incus' 'package incus-base' 'package incus-client' 'package lxcfs' 'package libnew' \
      'package never-came' 'made-user dnsmasq' 'made-group incus' 'made-group incus-admin' accounts-done 'group ann incus-admin' 'had-package theirs' apt-began > etc/box/host-record )
}
ue() {   # ue [VAR=val ...] -- <args>
  local e=(); while [ "$#" -gt 0 ] && [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  env UE="$UE" TMPDIR="$UE" BOX_HOST_RECORD="$UE/h/etc/box/host-record" BOX_ETC="$UE/h/etc" BOX_VAR="$UE/h/var" BOX_PROC_SYS="$UE/h/sys" \
    BOX_UNINSTALL_RUN="$UE/run" BOX_RUN="$UE" PATH="$UE/h/bin:$NOSUDO" ${e[@]+"${e[@]}"} \
    bash "$UE/host/uninstall.sh" "$@" </dev/null 2>&1
}
fresh() { ue_host; ue "$@"; }
ue_sum() { ( cd "$UE/h" && find . -type f -print0 | sort -z | xargs -0 sha256sum ); }
ue_log() { grep -qE -- "$1" "$UE/log"; }
ue_not() { ! grep -qE -- "$1" "$UE/log"; }
UE_JSON='import json,sys; d=json.load(sys.stdin); e=d[sys.argv[1]]; assert all(sorted(x)==["bytes","kind","name","project","what","why"] for x in e); print(*sorted("%(kind)s:%(name)s:%(project)s:%(bytes)s" % x for x in e), sep="\n")'
ue_json() { local l="$1"; shift; ue "$@" -- --dry-run --json | python3 -c "$UE_JSON" "$l"; }

# The record is what it goes by (#321).
ue_host; rm "$UE/h/etc/box/host-record"; ue_sum > "$UE/before"
check "uninstall --everything: a host without a record is refused (#321)" 1 "no record of what box changed" ue -- --yes
ue_sum > "$UE/after"; check "uninstall --everything: ...and not changed (#321)" 0 "" cmp "$UE/before" "$UE/after"
ue_host; sed -i 's/^format 1$/format 2/' "$UE/h/etc/box/host-record"
check "uninstall --everything: ...nor one with a record of another format (#321)" 1 "not in a format" ue -- --yes
check "uninstall --everything: needs root (#321)" 1 "needs root" fresh FAKE_UID=1000 -- --yes

# The list, and nothing but the list.
ue_host; ue_sum > "$UE/before"
check "uninstall --everything: --dry-run says that nothing was changed (#321)" 0 "Nothing was changed" ue -- --dry-run --yes
ue_sum > "$UE/after"; check "uninstall --everything: ...and that is so (#321)" 0 "" cmp "$UE/before" "$UE/after"
check "uninstall --everything: ...with no unit, stop or start (#321)" 0 "" test ! -s "$UE/log"
ue_json items > "$UE/list"
for k in instance:one:default:None instance:anns:user-1000:None grant:ann:user-1000:None pool:default:None:4096 image:aaa:default:None package:incus-base:None:102400 \
         network:incusbr-1000:default:None "membership:ann incus-admin:None:None" user:dnsmasq:None:None group:incus:None:None sysctl:net/ipv4/ip_forward=1:None:None \
         "file:$UE/h/etc/box/firewall.d/gig.conf:None:None" subuid:root:1000000:1000000000:None:None; do
  check "uninstall --everything: --json lists ${k/"$UE"/} (#321)" 0 "" grep -qx "$k" "$UE/list"
done
check "uninstall --everything: --json alone is a usage error (#321)" 2 "goes with --dry-run" fresh -- --json --yes
check "uninstall --everything: a package that was here before is not in it (#321)" 1 "" grep theirs "$UE/list"

# Consent.
check "uninstall --everything: without a terminal it needs --yes (#321)" 2 "BOX_YES=1) means yes" fresh --
check "uninstall --everything: ...and removes nothing (#321)" 0 "" ue_not '^(unit|revoke|teardown|purge)'
check "uninstall --everything: BOX_YES is a yes too (#321)" 0 "box is gone from this host" fresh BOX_YES=1 --

# The whole way.
check "uninstall --everything: takes it all (#321)" 0 "box is gone from this host" fresh -- --yes
check "uninstall --everything: ...touching nothing outside (#321)" 0 "" test ! -e "$UE/stray"
check "uninstall --everything: ...in a unit of one name, so that a lost session ends nothing (#321)" 0 "" ue_log '^unit .*--unit=box-uninstall '
check "uninstall --everything: ...from a copy that no package owns, and a power cut leaves (#321, #332)" 0 "" ue_log "^unit .* $UE/h/var/lib/box-uninstall/uninstall.sh --work"
check "uninstall --everything: ...which goes too, at the end (#332)" 1 "" test -e "$UE/h/var/lib/box-uninstall"
ue_order() { sed -nE 's/^(revoke|teardown|purge) .*/\1/p; s/^incus default: pool default$/pool/p; s/^systemctl stop .*incus\.service.*/stop/p' "$UE/log" | paste -sd' '; }
check "uninstall --everything: ...users, boxes, pool, Incus, packages (#321)" 0 "revoke teardown pool stop purge" ue_order
check "uninstall --everything: ...the user with --purge and a yes (#321)" 0 "" ue_log '^revoke ann --purge BOX_YES=1$'
check "uninstall --everything: ...lxcfs stopped, which its package leaves running (#321)" 0 "" ue_log '^systemctl stop lxcfs'
# Its stop is a failure to systemd, and the host would stay "degraded" for good.
ue_after() { [ "$(grep -nE "$2" "$UE/log" | cut -d: -f1 | tail -n 1)" -gt "$(grep -nE "$1" "$UE/log" | cut -d: -f1 | tail -n 1)" ]; }
check "uninstall --everything: ...and its failure forgotten, after the purge (#332)" 0 "" ue_after '^purge ' '^systemctl reset-failed lxcfs.service$'
check "uninstall --everything: ...and that of box's own units (#332)" 0 "" ue_after '^purge ' '^systemctl reset-failed box-firewall.service$'
check "uninstall --everything: ...the recorded packages that are there, and no other (#321)" 0 "" ue_log '^purge box incus incus-base incus-client libnew lxcfs$'
check "uninstall --everything: ...what was there before stays (#321)" 0 "theirs 9" cat "$UE/h/packages"
# shellcheck disable=SC2016
check "uninstall --everything: ...the accounts (#321)" 0 "" bash -c '[ "$(cat "$1/passwd" "$1/group" "$1/subuid")" = "$(printf "root:x:0:0:::\nroot:x:0:\nann:100000:65536")" ]' _ "$UE/h/etc"
# shellcheck disable=SC2016
check "uninstall --everything: ...forwarding is off again (#321)" 0 "0 0 1 1" bash -c 'cd "$1/net" && cat ipv4/ip_forward ipv6/conf/all/forwarding ipv6/conf/all/accept_ra ipv4/conf/all/accept_redirects | paste -sd" "' _ "$UE/h/sys"
# shellcheck disable=SC2016
check "uninstall --everything: ...the record (#321)" 1 "" test -e "$UE/h/etc/box"

# An update of Incus that is at work (#323): systemd ends it, and waits for its install.
# shellcheck disable=SC2016  # the $ is sed's
check "uninstall --everything: stops the updates, the nightly one and one by hand, before anything goes (#321, #332)" 0 "stop revoke" bash -c '
  sed -nE "s/^systemctl stop box-incus-update.timer box-incus-update.service box-updates-now.service$/stop/p; s/^(revoke) .*/\1/p" "$1" | paste -sd" "' _ "$UE/log"
ue_host; check "uninstall --everything: ...and removes nothing when that does not end (#321)" 1 "still at work. Nothing was removed" ue UE_NOSTOP=1 -- --yes
check "uninstall --everything: ...really (#321)" 0 "" ue_not '^(revoke|teardown|purge)'

# A setup that was cut short before it noted the accounts.
ue_host; sed -i '/^accounts-done$/d; /^made-user/d; /^made-group/d' "$UE/h/etc/box/host-record"
mkdir -p "$UE/h/var/lib/dpkg/info"; echo 'adduser --system dnsmasq; groupadd incus; groupadd incus-admin' > "$UE/h/var/lib/dpkg/info/incus-base.postinst"
echo 'svc:x:998:998:::' >> "$UE/h/etc/passwd"
check "uninstall --everything: a host whose setup was cut short is cleaned too (#321)" 0 "box is gone from this host" ue -- --yes
# shellcheck disable=SC2016
check "uninstall --everything: ...of the accounts that its packages make, and no other new one (#321)" 0 "root svc root" \
  bash -c 'cut -d: -f1 "$1/passwd" "$1/group" | paste -sd" "' _ "$UE/h/etc"

# An extra disk of 'box disk give' is box's own (#340).
ue_host; echo default,custom,data,default >> "$UE/h/volumes"
ue_json items > "$UE/list"
check "uninstall --everything: an extra disk is box's own (#340)" 0 "" grep -q '^volume:default/data:default' "$UE/list"
check "uninstall --everything: ...so nothing else has to be said (#340)" 0 "box is gone from this host" ue -- --yes
check "uninstall --everything: ...and it is deleted (#340)" 0 "" ue_log "^incus default: volume default/data\$"

# What box did not make.
own_things() { ue_host; ( cd "$UE/h" && echo lab >> projects && printf '%s\n' default,db,, lab,web,, >> instances && echo default,custom,photos,default >> volumes && echo default,bbb,no >> images && echo default,labnet,bridge,YES,x >> networks && echo default,mine >> profiles && echo bulk, >> pools ); }
# ...and has in its Incus's database alone (#332).
ue_host; ue_json others UE_DB=1 > "$UE/list"
check "uninstall --everything: ...ACLs, zones, address sets, integrations, certificates, server settings; not box's and not a granted user's (#332)" 0 \
  "certificate:lap,\"top:None:None,network-acl:web-only:default:None,network-address-set:office:default:None,network-integration:ovn:None:None,network-zone:lan.example:default:None,setting:core.https_address:None:None" paste -sd, "$UE/list"
check "uninstall --everything: ...they end it too (#332)" 3 "network-acl web-only" ue UE_DB=1 -- --yes
check "uninstall --everything: ...before anything is removed (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
check "uninstall --everything: ...but not where Incus stays (#332)" 0 "box is gone from this host" ue UE_DB=1 -- --yes --keep-incus
ue_host; check "uninstall --everything: ...and go with Incus after that yes (#332)" 0 "box is gone from this host" ue UE_DB=1 -- --yes --delete-others
for a in "-- --yes" "BOX_YES=1 --"; do
  own_things
  # shellcheck disable=SC2086
  check "uninstall --everything: what box did not make ends it: $a (#321)" 3 "--delete-others" ue $a
  check "uninstall --everything: ...before anything is removed: $a (#321)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
done
ue_json others > "$UE/list"
for k in project:lab:None instance:db:default instance:web:lab volume:default/photos:default image:bbb:default network:labnet:default profile:mine:default pool:bulk:None; do
  check "uninstall --everything: ...by name: $k (#321)" 0 "" grep -q "^$k" "$UE/list"
done
check "uninstall --everything: --delete-others is the yes to that (#321)" 0 "box is gone from this host" ue -- --yes --delete-others
for k in "project lab" "instance db" "volume default/photos" "image bbb" "network labnet" "profile mine" "pool bulk"; do
  check "uninstall --everything: ...and deletes the $k (#321)" 0 "" ue_log "^incus default: $k\$"
done

# Somebody makes something in Incus while it runs: without --delete-others that stays (#332).
stays_there() { [ "$1" = 3 ] && grep -qF "$2" "$UE/out" && ! grep -q "Nothing was removed" "$UE/out"; }
ue_late() {   # ue_late <what> <when> <VAR=val> <line that names it> <what is gone> [<option>]
  ue_host; ue "$3" -- --yes ${6:+"$6"} > "$UE/out"; rc=$?
  check "uninstall --everything: $1, made $2, ends it by name (#332)" 0 "" stays_there "$rc" "$4"
  check "uninstall --everything: ...says what is gone: $1, $2 (#332)" 0 "Gone already: $5." cat "$UE/out"
  check "uninstall --everything: ...and how to go on: $1, $2 (#332)" 0 "To go on after that: sudo box uninstall --everything" cat "$UE/out"
  check "uninstall --everything: ...and Incus stays, for all: $1, $2 (#332)" 0 "" test -e "$UE/h/var/lib/incus/unix.socket" -a ! -e "$UE/h/no-incus"
}
ue_late "a volume" "while the boxes go" "UE_LATE=volumes default,custom,precious,default" "volume default/precious" "granted users; boxes and their network"
check "uninstall --everything: ...which is not deleted (#332)" 0 "precious" cat "$UE/h/volumes"
check "uninstall --everything: ...with --delete-others it is (#332)" 0 "box is gone from this host" fresh "UE_LATE=volumes default,custom,precious,default" -- --yes --delete-others
ue_late "an image" "while the boxes go" "UE_LATE=images default,ccc,no" "image ccc" "granted users; boxes and their network"
ue_late "a project" "after the last delete" "UE_LATER=projects lab" "project lab" "granted users; boxes and their network; Incus: images, pool, bridge"
check "uninstall --everything: ...and no package goes (#332)" 0 "" ue_not '^purge'
fresh -- --yes >/dev/null; check "uninstall --everything: nobody else gets into Incus after the last look (#332)" 0 "" ue_not '^its door is open'
ue_host; check "uninstall --everything: what a last request left on the disk stays too (#332)" 1 "it stays: $UE/h/var/lib/incus/storage-pools/new" ue UE_LAST="$UE/h/var/lib/incus/storage-pools/new" -- --yes
check "uninstall --everything: ...with Incus and its packages (#332)" 0 "" ue_not '^purge'
check "uninstall --everything: ...and the next run asks Incus again (#332)" 1 "" test -e "$UE/h/var/lib/box-uninstall/packages"
ue_host; check "uninstall --everything: a package that came meanwhile and needs one of box's ends it (#332)" 1 "box did not bring podman" ue UE_NEEDS=podman -- --yes
check "uninstall --everything: ...so none goes (#332)" 0 "incus-base 100" cat "$UE/h/packages"

# Names with a comma or a quote, and a description with a line break (#332).
ue_host; ( cd "$UE/h" && echo 'lab;x' >> projects && echo 'default,custom,a;b,default' >> volumes && echo 'default,p;two' >> profiles )
ue_json others > "$UE/list"
check "uninstall --everything: names with a comma are one name (#332)" 0 "profile:p,two:default:None project:lab,x:None:None volume:default/a,b:default:None" paste -sd" " "$UE/list"
check "uninstall --everything: ...and go by it, after that yes (#332)" 0 "box is gone from this host" ue -- --yes --delete-others
# A granted user can rename their box-profile, and put bytes in names that a terminal obeys.
ue_host; sed -i 's/^user-1000,box-profile$/user-1000,mine/' "$UE/h/profiles"; printf 'user-1000,custom,a\302\2332Jb,default\n' >> "$UE/h/volumes"
check "uninstall --everything: a granted user is one, whatever they call their profiles (#332)" 0 "" is_just "" ue_json others
check "uninstall --everything: ...and their names do nothing to the terminal (#332)" 0 "volume default/a??2Jb (project user-1000)" ue -- --dry-run

# A record that was cut off, and an account that was there under a name of box's.
ue_host; sed -i '/^package incus$/,$d' "$UE/h/etc/box/host-record"
check "uninstall --everything: a record that was cut off is refused (#332)" 1 "is not whole" ue -- --yes
check "uninstall --everything: ...before anything is removed: record (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
ue_host; sed -i '/^made-user/d; s/^accounts-done$/had-user dnsmasq\naccounts-done/' "$UE/h/etc/box/host-record"; ue -- --yes >/dev/null
check "uninstall --everything: an account that was there under such a name stays (#332)" 0 "dnsmasq" cat "$UE/h/etc/passwd"

# Beside an install or a host setup: it waits, and they do not begin.
busy() { ue_host; ( exec 9>"$UE/box-$1.lock"; flock 9; timeout 30 sh -c "until grep -q ^unit \"$UE/log\"; do sleep 0.1; done"; sleep 1; echo "$1 ended" >> "$UE/log" ) & sleep 0.3; ue -- --yes; wait; }
for k in install setup; do
  check "uninstall --everything: waits for one that is at work: $k (#332)" 0 "This waits for it" busy $k
  check "uninstall --everything: ...before it removes anything: $k (#332)" 0 "" ue_after "^$k ended" '^teardown'
done

# Packages that others need, or that somebody wants now (#332).
for k in incus box; do
  ue_host; check "uninstall --everything: a hold on $k ends it, by its true name (#332)" 1 "told to hold $k, so that cannot go. Nothing was removed. Take that back first: sudo apt-mark unhold $k" ue UE_HOLD=$k -- --yes
done
ue_host; echo 'theirs libnew' >> "$UE/h/needs"
check "uninstall --everything: a package that another needs stays, and is named (#321)" 0 "package libnew: something else needs it" ue -- --yes
check "uninstall --everything: ...the rest goes (#321)" 0 "" ue_log '^purge box incus incus-base incus-client lxcfs$'
ue_host; echo 'theirs libnew recommends' >> "$UE/h/needs"; ue -- --yes >/dev/null
check "uninstall --everything: ...one that is only recommended by what was here before goes (#332)" 0 "" ue_log '^purge .* libnew '
ue_host; printf '%s\n' 'podman 9' 'common 1' >> "$UE/h/packages"; echo podman >> "$UE/h/manual"; printf '%s\n' 'podman common' 'common libnew recommends' >> "$UE/h/needs"
check "uninstall --everything: ...but not when a package that came since uses it, by name (#332)" 0 "package libnew: podman stays, and uses it" ue -- --yes
check "uninstall --everything: ...really (#332)" 0 "" ue_log '^purge box incus incus-base incus-client lxcfs$'
ue_host; echo libnew >> "$UE/h/manual"
check "uninstall --everything: ...one that was asked for by name since stays (#321)" 0 "package libnew: something else needs it, or somebody asked apt" ue -- --yes
ue_host; printf '%s\n' incus incus-client >> "$UE/h/manual"; ue -- --yes >/dev/null
check "uninstall --everything: ...but not Incus, which a refused 'apt remove incus' marks so (#332)" 0 "" ue_log '^purge box incus incus-base'
check "uninstall --everything: ...nor a part of it (#355)" 0 "" ue_log '^purge .* incus-client '
# What box brought and somebody has made their own since (#355).
nft_host() {   # box's nftables, as Debian leaves it: its unit off, its file as it came
  local i="$UE/h/var/lib/dpkg/info" u="$UE/h/etc/systemd/system/multi-user.target.wants"
  ue_host; mkdir -p "$i" "$u"; echo 'flush ruleset' > "$UE/h/etc/nftables.conf"
  printf '%s\n' 'nftables 3' 'libnft 2' >> "$UE/h/packages"; printf '%s\n' 'box nftables' 'nftables libnft' >> "$UE/h/needs"
  printf '%s\n' 'package nftables' 'package libnft' >> "$UE/h/etc/box/host-record"
  echo "nftables $UE/h/etc/nftables.conf $(md5sum < "$UE/h/etc/nftables.conf" | cut -d' ' -f1)" > "$UE/h/conffiles"
  echo "nftables /etc/gone.conf 00000000000000000000000000000000" >> "$UE/h/conffiles"
  echo /usr/lib/systemd/system/nftables.service > "$i/nftables.list"; echo /usr/lib/systemd/system/lxcfs.service > "$i/lxcfs.list"
  echo /usr/lib/systemd/system/libnft@.service > "$i/libnft:amd64.list"; echo "deb-systemd-helper debian-installed 'libnft@.service'" > "$i/libnft:amd64.postinst"
  printf '%s\n' "if deb-systemd-helper debian-installed 'nftables.service'; then" "if deb-systemd-helper --quiet was-enabled 'nftables.service'; then" > "$i/nftables.postinst"
  echo "if deb-systemd-helper --quiet was-enabled 'lxcfs.service'; then" > "$i/lxcfs.postinst"
  ln -s /usr/lib/systemd/system/lxcfs.service "$u/"
  printf 'table inet box {\n}\ntable inet incus {\n}\n# Warning: table ip nat is managed by iptables-nft, do not touch!\ntable ip nat {\n}\n' > "$UE/h/nft"
}
own_unit() { ln -s /usr/lib/systemd/system/nftables.service "$UE/h/etc/systemd/system/multi-user.target.wants/"; }
own_instance() { ln -s /usr/lib/systemd/system/libnft@.service "$UE/h/etc/systemd/system/multi-user.target.wants/libnft@lan.service"; }
own_file() { echo 'table inet filter {}' >> "$UE/h/etc/nftables.conf"; }
own_rules() { printf 'table inet filter {\n}\n' >> "$UE/h/nft"; }
nft_host; ue -- --yes > /dev/null
check "uninstall --everything: a package as Debian leaves it goes: units, files, rules of iptables (#355)" 0 "" ue_log '^purge box incus incus-base incus-client libnew libnft lxcfs nftables$'
while read -r k why; do
  nft_host; "own_$k"; ue -- --yes > "$UE/out"
  check "uninstall --everything: ...one that somebody made their own stays, and it says why: $k (#355)" 0 "package nftables: $why" cat "$UE/out"
  check "uninstall --everything: ...with what it needs: $k (#355)" 0 "package libnft: nftables stays, and uses it" cat "$UE/out"
  # shellcheck disable=SC2016  # sed's own
  check "uninstall --everything: ...also in its last words: $k (#355)" 0 "package nftables: $why" sed -n '/^== accounts/,$p' "$UE/out"
  check "uninstall --everything: ...the rest goes: $k (#355)" 0 "" ue_log '^purge box incus incus-base incus-client libnew lxcfs$'
  check "uninstall --everything: ...and no autoremove takes it later: $k (#355)" 0 "" ue_after '^apt-mark manual nftables' '^purge '
done <<'E'
unit somebody turned nftables.service on
file somebody changed
rules this host has nftables rules that are not box's
E
nft_host; own_instance
check "uninstall --everything: ...likewise an instance of a unit (#355)" 0 "package libnft: somebody turned libnft@lan.service on" ue -- --yes
nft_host; own_unit; echo 'enabled nftables.service' >> "$UE/h/etc/box/host-record"; ue -- --yes > /dev/null
check "uninstall --everything: ...but not for a unit that box turned on (#355)" 0 "" ue_log '^purge .* nftables$'
nft_host; own_unit; ue -- --yes --keep-incus > /dev/null
check "uninstall --keep-incus: ...asked for by name there too (#355)" 0 "" ue_after '^apt-mark manual .*nftables' '^remove box$'
nft_host; own_unit; ue UE_DEAD=1 -- --yes > /dev/null
check "uninstall --everything: ...and where Incus does not answer (#355)" 0 "" ue_after '^apt-mark manual .*nftables' '^purge '
ue_host; echo 'nft 2' >> "$UE/h/packages"; printf '%s\n' 'box nft' 'theirs nft recommends' >> "$UE/h/needs"; ue -- --yes >/dev/null
check "uninstall --everything: what was there before box stays, though apt would take it (#332)" 0 "nft 2" cat "$UE/h/packages"
ue_host; echo 'theirs incus' >> "$UE/h/needs"
check "uninstall --everything: a package that needs Incus ends it, by name (#332)" 1 "another package needs it: theirs. Nothing was removed" ue -- --yes
check "uninstall --everything: ...before anything is removed (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
ue_host; echo 'extra 3' >> "$UE/h/packages"; echo 'incus extra' >> "$UE/h/needs"; ue -- --yes >/dev/null
check "uninstall --everything: what an update brought goes too (#321)" 0 "" ue_log '^purge .*extra'
ue_host; echo 'dusty 3' >> "$UE/h/packages"; ue -- --yes >/dev/null
check "uninstall --everything: ...not what is of no use to anybody already (#321)" 0 "dusty" cat "$UE/h/packages"
ue_host; echo 'orphan extra' >> "$UE/h/etc/box/host-record"; echo 'extra 3' >> "$UE/h/packages"; echo 'incus extra' >> "$UE/h/needs"; ue -- --yes >/dev/null
check "uninstall --everything: ...nor what was so before box (#321)" 0 "" ue_not '^purge .*extra'
check "uninstall --everything: an apt that cannot tell ends it (#321)" 1 "apt cannot say" fresh UE_APTBROKEN=1 -- --yes
check "uninstall --everything: ...with no file left in TMPDIR (#332)" 1 "" test -n "$(find "$UE" -mindepth 1 -maxdepth 1 -name 'tmp.*')"
check "uninstall --everything: ...before anything is removed: apt (#321)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'

# Kernel settings that something else wants.
ue_host; printf 'table ip nat {\n\tchain POSTROUTING {\n\t\tmasquerade\n\t}\n}\n' > "$UE/h/nft"
check "uninstall --everything: forwarding stays on where something else has NAT rules (#321)" 0 "sysctl net/ipv4/ip_forward=1: this host forwards IPv4" ue -- --yes
# shellcheck disable=SC2016
check "uninstall --everything: ...that family alone (#321)" 0 "1 0" bash -c 'cd "$1/net" && cat ipv4/ip_forward ipv6/conf/all/forwarding | paste -sd" "' _ "$UE/h/sys"
ue_host; printf 'table inet incus {\n\tchain x {\n\t\tmasquerade\n\t}\n}\n' > "$UE/h/nft"
check "uninstall --everything: ...the rules of Incus are not something else (#321)" 0 "sysctl:net/ipv4/ip_forward=1" ue_json items
ue_host; mkdir "$UE/h/etc/sysctl.d"; echo 'net.ipv4.ip_forward = 1' > "$UE/h/etc/sysctl.d/router.conf"
check "uninstall --everything: ...or where a sysctl file asks for it (#321)" 0 "sysctl:net/ipv4/ip_forward=1" ue_json keep
ue_host; echo 5 > "$UE/h/sys/net/ipv6/conf/all/accept_ra"
# shellcheck disable=SC2016
check "uninstall --everything: a value that Incus does not set is somebody else's (#321)" 1 "" bash -c 'grep -q accept_ra <<<"$1"' _ "$(ue_json items)"

# An Incus that was here before: its daemon, or the data of one (#332).
was_here() { ue_host; ( cd "$UE/h" && sed -i '/^box incus$/!d' needs && printf '%s\n' 'incus incus-base' 'incus-base incus-client' 'incus-base lxcfs' 'box btr' 'box dnsmasq-base' >> needs &&
  printf '%s\n' 'btr 1' 'btrfs-progs 1' 'dnsmasq-base 1' >> packages && printf '%s\n' 'box btrfs-progs' >> needs && sed -i '/^libnew/d' packages && sed -i '/^package incus-\|^package lib\|^package lxcfs\|^made-\|^sysctl/d; s/^format 1$/format 1\nincus-was-here\nhad-package incus-base\nhad-package incus-client\nhad-package lxcfs\npackage btr\npackage btrfs-progs\npackage dnsmasq-base\nenabled incus-user.socket/' etc/box/host-record &&
  : > enabled && sed -i '/incusbr0/d' networks && echo default,db,, >> instances && echo lab >> projects ); }
rec_add() { echo "$1" >> "$UE/h/etc/box/host-record"; }
was_here
check "uninstall --everything: an Incus that was here before box stays, with what is in it (#321)" 0 "incus incus: it was here before box" ue -- --yes
check "uninstall --everything: ...pool and instance (#321)" 0 "" ue_not '^systemctl stop .*incus\.service|pool default|instance db|project lab'
check "uninstall --everything: ...its packages and what its btrfs pool needs, and the rest that box brought goes (#321, #332)" 0 "" ue_log '^purge box btr dnsmasq-base incus$'
check "uninstall --everything: ...no failure of a unit that stays is forgotten (#332)" 0 "" ue_not 'reset-failed (lxcfs|incus)'
check "uninstall --everything: ...the unit that box turned on is off again (#321)" 0 "" test ! -e "$UE/h/enabled"
# What is in that Incus now may need what box brought.
was_here; echo default,vm,,virtual-machine >> "$UE/h/instances"; echo default,mynet,bridge,YES,x >> "$UE/h/networks"; ue -- --yes > /dev/null
check "uninstall --everything: ...not what a VM and a bridge in it need (#332)" 0 "" ue_log '^purge box btr$'
check "uninstall --everything: ...which apt is told (#332)" 0 "" ue_after '^apt-mark manual .*btrfs-progs.*dnsmasq-base' '^purge '
was_here; printf '  - /1.0/instances/db\n  - /1.0/instances/one\n  - /1.0/profiles/box-profile\n' > "$UE/h/boxnet-used"
check "uninstall --everything: ...but not what is on box's network (#321)" 3 "instance db (project default): uses box's network" ue -- --yes
was_here; rec_add 'incus-init pool'
ue -- --yes >/dev/null; check "uninstall --everything: ...the pool that box gave it goes (#321)" 0 "" ue_log '^incus default: pool default$'
for k in instances/theirs=instance\ theirs 'storage-pools/default/volumes/custom/photos=volume default/photos' 'images/bbb?project=lab=image bbb'; do
  was_here; rec_add 'incus-init pool'; echo lab,bbb,no >> "$UE/h/images"
  check "uninstall --everything: ...not when others use it, by name: ${k##*=} (#321, #332)" 3 "  ${k##*=} (project" ue UE_POOLUSED="${k%=*}" -- --yes
  check "uninstall --everything: ...before anything is removed: ${k##*=} (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
done
# Its data was here, and box brought the daemon: the purge of that would delete it.
data_was() { ue_host; sed -i 's/^format 1$/format 1\nincus-was-here/' "$UE/h/etc/box/host-record"; echo default,db,, >> "$UE/h/instances"; mkdir -p "$UE/h/var/lib/incus/database"; }
data_was; check "uninstall --everything: an Incus whose data was here stays, with the daemon that box brought (#332)" 0 "incus incus: its data was here before box" ue -- --yes
check "uninstall --everything: ...really (#332)" 0 "" ue_not '^purge|^remove .*incus|pool |instance '
# Only the client was here: the daemon is box's, and what is in it is asked about.
client_was() { ue_host; ( cd "$UE/h" && echo incus-client >> manual && sed -i '/^package incus-client/d' etc/box/host-record && echo 'had-package incus-client' >> etc/box/host-record && echo default,db,, >> instances && echo own, >> pools ); }
client_was; check "uninstall --everything: where only the client was here, nothing in Incus goes without a yes (#332)" 3 "instance db" ue -- --yes
check "uninstall --everything: ...nor is anything else removed (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
check "uninstall --everything: ...and with that yes all goes (#332)" 0 "box is gone from this host" ue -- --yes --delete-others
check "uninstall --everything: ...but the client (#332)" 0 "" ue_log '^purge box incus incus-base libnew lxcfs$'

# --keep-incus: box's own things go, and the Incus that box installed goes on.
own_things; mkdir -p "$UE/h/etc/apt/preferences.d"; : > "$UE/h/etc/apt/preferences.d/box-incus.pref"
ue -- --dry-run --keep-incus > "$UE/out"
check "uninstall --keep-incus: what box did not make is no reason to refuse (#321)" 1 "" grep "Not made by box" "$UE/out"
check "uninstall --keep-incus: leaves Incus (#321)" 0 "incus incus: --keep-incus" ue -- --yes --keep-incus
check "uninstall --keep-incus: ...with its packages, pool, bridge, profile and images (#321)" 0 "" ue_not '^systemctl stop .*incus\.service|^purge|^remove .*incus|pool |device |image |network incusbr0'
# shellcheck disable=SC2016
check "uninstall --keep-incus: ...its accounts and forwarding (#321)" 0 "1" bash -c 'grep -q ^incus: "$1/etc/group" && cat "$1/sys/net/ipv4/ip_forward"' _ "$UE/h"
check "uninstall --keep-incus: ...its apt pin (#321)" 0 "" test -e "$UE/h/etc/apt/preferences.d/box-incus.pref"
check "uninstall --keep-incus: ...as box is removed, and not purged (#332)" 0 "" ue_log '^remove box$'
check "uninstall --keep-incus: ...and apt told that Incus is wanted, before that (#332)" 0 "" ue_after '^apt-mark manual .*incus' '^remove box$'
# shellcheck disable=SC2016
check "uninstall --keep-incus: ...but no user of box, membership or box (#321)" 0 "" bash -c 'grep -q "^revoke ann" "$1/log" && grep -q "^gpasswd -d ann incus-admin" "$1/log" && grep -q "^box 1 config-files" "$1/h/packages" && [ ! -e "$1/h/etc/box" ]' _ "$UE"

# An Incus that does not answer.
dead() { ue_host; mkdir -p "$UE/h/var/lib/incus/database"; ue UE_DEAD=1 "$@"; }
check "uninstall --everything: an Incus that does not answer is not guessed at (#321)" 3 "it does not answer" dead -- --yes
check "uninstall --everything: ...nothing is removed (#321)" 0 "" ue_not '^(unit|revoke|teardown|purge)'
check "uninstall --everything: ...one that never ran has nothing in it (#321)" 0 "box is gone from this host" fresh UE_DEAD=1 -- --yes
was_here; check "uninstall --everything: ...one that was here before box is left alone (#321)" 1 "Nothing was removed" ue UE_DEAD=1 -- --yes --delete-others

# Halfway, and again.
# shellcheck disable=SC2016
for k in UE_NOREVOKE UE_NOTEARDOWN UE_NOSTOP UE_NOPURGE UE_POOLSTAYS; do
  ue_host; ue $k=1 -- --yes > "$UE/out"; rc=$?
  check "uninstall --everything: a step that fails is exit 1: $k (#321)" 0 "" test "$rc" -eq 1
  check "uninstall --everything: ...box and its record stay: $k (#321)" 0 "" bash -c 'test -e "$1/etc/box/host-record" && grep -q "^box " "$1/packages"' _ "$UE/h"
  check "uninstall --everything: ...and a second run ends it: $k (#321)" 0 "box is gone from this host" ue -- --yes
done
ue_host; check "uninstall --everything: names what is left (#321)" 1 "  group incus" ue UE_NOGROUPDEL=1 -- --yes
# box and its record are gone by then, and with them the command. The copy has both.
ue_on() { env UE="$UE" TMPDIR="$UE" BOX_ETC="$UE/h/etc" BOX_VAR="$UE/h/var" BOX_PROC_SYS="$UE/h/sys" BOX_UNINSTALL_RUN="$UE/run" BOX_RUN="$UE" PATH="$UE/h/bin:$NOSUDO" bash "$UE/h/var/lib/box-uninstall/uninstall.sh" "$@" 2>&1; }
check "uninstall --everything: ...and how to go on without box (#332)" 0 "sudo bash $UE/h/var/lib/box-uninstall/uninstall.sh --work" cat "$UE/run/log"
check "uninstall --everything: ...which ends it (#332)" 0 "box is gone from this host" ue_on --work
check "uninstall --everything: ...really (#332)" 1 "" grep incus "$UE/h/etc/group"
# A power cut in the purge: some packages are gone, box among them.
ue_host; ue UE_NOPURGE=1 -- --yes >/dev/null; sed -i '/^box /d; /^incus /d; /^lxcfs/d' "$UE/h/packages"; rm -r "$UE/h/etc/box"; : > "$UE/log"
check "uninstall --everything: goes on after a power cut in the purge (#332)" 0 "box is gone from this host" ue_on --work
check "uninstall --everything: ...with the packages that are left (#332)" 0 "" ue_log '^purge incus-base incus-client libnew$'
ue_host; ue UE_NOPURGE=1 -- --yes >/dev/null
check "uninstall --everything: an Incus that stays after all is started again (#321)" 0 "systemctl start" tail -n 1 "$UE/log"
ue_host; rm -f "$UE/h/bin/incus"; : > "$UE/h/no-incus"; sed -i /^incus-client/d "$UE/h/packages"
mkdir -p "$UE/h/var/lib/incus/database"
check "uninstall --everything: where Incus's command is gone nobody can say what is in it (#332)" 3 "its command is gone" ue -- --yes
check "uninstall --everything: ...so nothing is removed (#332)" 0 "" ue_not '^(unit|revoke|teardown|purge|incus)'
rm -r "$UE/h/var/lib/incus"
check "uninstall --everything: goes on where Incus's client is gone already (#321)" 0 "box is gone from this host" ue -- --yes
fresh -- --yes >/dev/null; check "uninstall --everything: a dpkg that is whole is left alone (#332)" 0 "" ue_not '^dpkg'
fresh UE_CHECK=100 -- --yes >/dev/null; check "uninstall --everything: ...one that was cut short is mended first, once apt has waited for the lock (#332)" 0 "" ue_after '^dpkg .*--configure -a$' '^purge '
# Two that agree at the same time: the second waits, and does not empty the copy of the first (#355).
two_starts() { ue_host; exec 8>"$UE/box-uninstall.lock"; flock 8; ( ue -- --yes; echo "rc $?" ) 8>&- > "$UE/out" &
  timeout 60 sh -c "until grep -q ^Goes: '$UE/out'; do sleep 0.1; done"; sleep 1
  grep -q '^unit' "$UE/log" && echo "did not wait"; mkdir -p "$UE/h/var/lib/box-uninstall"; echo first > "$UE/h/var/lib/box-uninstall/packages"; rm "$UE/h/etc/box/host-record"; exec 8>&-; wait
  cat "$UE/out"; echo "the copy: $(cat "$UE/h/var/lib/box-uninstall/packages")"; ! grep -q '^unit' "$UE/log" || echo "began"; }
check "uninstall --everything: two at the same moment go one after the other (#355)" 0 "another one has ended meanwhile" two_starts
check "uninstall --everything: ...and the copy of the first is whole (#355)" 0 "the copy: first" two_starts
check "uninstall --everything: ...as the second begins nothing (#355)" 1 "" grep -E "did not wait|began" <(two_starts)
client_was; sed -i '/^default,db,,$/d' "$UE/h/instances"; sed -i '/^own,$/d' "$UE/h/pools"; ue -- --yes > "$UE/out"
check "uninstall --everything: a client that stays is not asked about an Incus that is gone (#355)" 1 "" grep "Error: The incus daemon" "$UE/out"
check "uninstall --everything: ...really, as its command is there (#355)" 0 "" test -e "$UE/h/bin/incus"
ue_host; mkdir "$UE/run"; echo "so far" > "$UE/run/log"; echo 7 > "$UE/run/exit"
check "uninstall --everything: while one runs, a second follows it and ends as it does (#321)" 7 "so far" ue UE_RUNNING=1 -- --yes
check "uninstall --everything: ...and starts nothing (#321)" 0 "" test ! -s "$UE/log"

# The door in bin/box.
for a in "" --all --purge-host 0.12.0 "--everything --force"; do
  # shellcheck disable=SC2086  # words
  check "uninstall: '$a' is refused, with what there is (#332)" 2 "uninstall" "$BOX" uninstall $a
done
check "uninstall: ...and box alone is apt's to remove (#332)" 2 "sudo apt purge box" "$BOX" uninstall
for v in versions use; do check "box $v is gone, with the versions side by side (#332)" 2 "" "$BOX" "$v"; done
for k in --everything --dry-run --json --yes --delete-others --keep-incus; do
  check "help uninstall: names $k (#321)" 0 "$k" "$BOX" help uninstall
done
rm -rf "$UE"

# Same other-direction pin for the non-ufw writer the sweep now names: the
# --purge leftover assert must match a captured trust store, so the sweep
# cannot be satisfied by deleting the assert instead of fixing it. That assert
# is the last thing standing between "purge INCOMPLETE" and a silent claim of
# success on a host that still trusts the revoked user's certificate.
# shellcheck disable=SC2016  # the $-strings are literals in the target file
check "revoke-user: the purge leftover assert reads a captured trust store" 0 "" \
  grep -qF 'trust_csv="$(incus config trust list' "$ROOT/host/revoke-user.sh"
# shellcheck disable=SC2016  # ditto
check "revoke-user: the cert leftover check matches the capture, not a pipe" 0 "" \
  grep -qF '"$trust_csv" == *$' "$ROOT/host/revoke-user.sh"
# ---------------------------------------------------------------------------
# 'restart', and 'all' — the fleet word on the lifecycle verbs (#179)
# ---------------------------------------------------------------------------
# Driven end to end under a shim incus, because the whole of this feature is
# what box CALLS: which boxes it enumerates, in what order it keeps going, and
# what status it leaves behind. A grep would pin none of that.
FSHIM="$(mktemp -d)"; FWORK="$(mktemp -d)"
cat > "$FSHIM/incus" <<'SHIM'
#!/usr/bin/env bash
. "$DISK_STUB"
# Fake incus for the fleet drive (#179).
#   FAKE_BOXES   space-separated names 'incus list' reports as box-tagged
#   FAKE_FAIL    space-separated names whose lifecycle call fails, as incus
#                fails: non-zero, with a reason on stderr
#   FAKE_STATES  space-separated name=STATE pairs; anything unlisted is RUNNING
#   FAKE_DEAD    non-empty: 'incus list' fails the way a daemon that is not
#                answering fails — non-zero, a reason on stderr, nothing on
#                stdout. Not the same thing as reporting no boxes.
printf 'incus %s\n' "$*" >> "$FAKE_INCUS_LOG"
state_of() {   # $1 = box name
  for kv in ${FAKE_STATES:-}; do
    if [ "${kv%%=*}" = "$1" ]; then printf '%s' "${kv#*=}"; return; fi
  done
  printf 'RUNNING'
}
inst_of() {   # the first non-flag argument after the subcommand.
  # A positional read of "$2" was enough while every lifecycle call was
  # 'incus <sub> <box>'. 'box down --force' makes it 'incus stop --force
  # <box>' (#236), and a shim that took the flag for the instance would
  # answer RUNNING for a box named '--force' and never fail an injected
  # failure again — every mixed-state assertion below would pass for a build
  # that had stopped reading the state at all.
  local a; shift
  for a in "$@"; do
    case "$a" in -*) ;; *) printf '%s' "$a"; return ;; esac
  done
}
case "${1:-}" in
  --debug) echo "Connected to the websocket"; exec /bin/sleep 30 ;;
  list)
    if [ -n "${FAKE_DEAD:-}" ]; then
      echo "Error: The incus daemon doesn't appear to be started" >&2
      exit 1
    fi
    case "$*" in
      *--columns\ s,user*) echo RUNNING,1, ;;   # await_box's look (#339)
      *--columns\ s*)
        # exact_state()'s read, which the 'stopped' precondition goes through.
        # A different --columns spelling from boxes_csv()'s 'nstS', so the two
        # reads cannot be confused for one another here either.
        b="${2#^}"; state_of "${b%\$}"; echo ;;
      *--columns\ n,volatile.uuid*)   # rm's look for the box (#307)
        for b in ${FAKE_BOXES:-}; do
          [ "$2" != "^$b\$" ] || echo "$b,u-$b"
        done ;;
      *user.box=1*)
        for b in ${FAKE_BOXES:-}; do
          printf '%s,%s,CONTAINER,0,%s\n' "$b" "$(state_of "$b")" "$([ "$b" != "${FAKE_CUT:-}" ] || echo new)"
        done ;;
    esac
    exit 0 ;;
  file)   # FAKE_MUTE: names that never answer (#336)
    case " ${FAKE_MUTE:-} " in *" ${3%%/*} "*) exit 1 ;; esac
    exit 0 ;;
  config)
    # resolve_box()'s boundary read, for the single-box path.
    # Read --expanded since #284; the flag is skipped so both spellings answer.
    if [ "${2:-}" = get ]; then
      shift 2; [ "${1:-}" != --expanded ] || shift
      for b in ${FAKE_BOXES:-}; do
        if [ "$b" = "${1:-}" ] && [ "${2:-}" = user.box ]; then echo 1; exit 0; fi
        if [ "$b" = "${FAKE_CUT:-}" ] && [ "$b" = "${1:-}" ] && [ "${2:-}" = user.box.unfinished ]; then echo new; exit 0; fi
      done
    fi
    exit 0 ;;
  restart|stop|start)
    inst="$(inst_of "$@")"
    for f in ${FAKE_FAIL:-}; do
      if [ "$f" = "$inst" ]; then
        echo "Error: The instance \"$inst\" is busy" >&2
        exit 1
      fi
    done
    # Incus's own already-in-state refusals, reproduced verbatim, because a
    # shim that cheerfully succeeds on them would let the mixed-state
    # assertions below pass for a build that never looked at the state. These
    # are what lxc/incus returns: restartCommon() and the !IsRunning() /
    # isRunningStatusCode() guards in the lxc driver. Note the third: 'restart'
    # on a stopped instance does NOT start it, it errors.
    case "$1:$(state_of "$inst")" in
      stop:STOPPED)    echo "Error: The instance is already stopped" >&2; exit 1 ;;
      start:RUNNING)   echo "Error: The container is already running" >&2; exit 1 ;;
      restart:STOPPED) echo "Error: The instance is already stopped" >&2; exit 1 ;;
    esac
    exit 0 ;;
esac
exit 0
SHIM
chmod +x "$FSHIM/incus"

FLOG="$FWORK/fleet.log"
FLEET_STATES=""
fleetbox() {   # fleetbox <boxes> <failing> <box args...> — the real box, shimmed
  local boxes="$1" failing="$2"; shift 2
  : > "$FLOG"
  env FAKE_INCUS_LOG="$FLOG" FAKE_BOXES="$boxes" FAKE_FAIL="$failing" \
    FAKE_STATES="$FLEET_STATES" PATH="$FSHIM:$PATH" "$BOX" "$@" </dev/null 2>&1
}
# The same box, against a daemon that does not answer at all. Deliberately a
# separate helper rather than a FAKE_BOXES value: "the daemon said no boxes"
# and "the daemon said nothing" are the two states this round is about telling
# apart, and they should not share a spelling in the drive either.
deadbox() {   # deadbox <box args...>
  : > "$FLOG"
  env FAKE_INCUS_LOG="$FLOG" FAKE_BOXES="one two" FAKE_FAIL="" FAKE_DEAD=1 \
    PATH="$FSHIM:$PATH" "$BOX" "$@" </dev/null 2>&1
}
# An absence assertion, as a non-zero exit: 'check' matches a substring's
# presence, so "it does NOT say the D6 line" needs the grep to be the command.
dead_says_empty() { deadbox "$@" | grep -q 'nothing to'; }
# The same, with a mixed-state daemon: <name=STATE ...> first, anything
# unlisted is RUNNING. Set-then-clear rather than a `VAR=x fn` prefix, whose
# persistence past the call is a bash-version question I would rather not ask.
mixedbox() {   # mixedbox <states> <boxes> <failing> <box args...>
  local states="$1" rc; shift
  FLEET_STATES="$states"; fleetbox "$@"; rc=$?; FLEET_STATES=""; return "$rc"
}
# What box actually asked the daemon to do, one line per lifecycle call.
acted_on() { grep -cE "^incus (restart|stop|start) $1( |\$)" "$FLOG"; }
fleet_calls() { grep -cE "^incus $1 " "$FLOG"; }
# Helpers rather than 'sh -c': the quoting a sh -c needs to carry $ILOG into a
# subshell is exactly the SC2016 the sweep reds, and a function reads better.
run_fleet_src() { sed -n '/^run_fleet()/,/^}/p' "$ROOT/bin/box"; }
run_fleet_has() { run_fleet_src | grep -qF "$1"; }
run_fleet_matches() { run_fleet_src | grep -qE "$1"; }
# Absence assertions, as a non-zero exit: 'check' matches a substring's
# presence, so "is NOT refused" needs the grep to be the command under test.
new_says_reserved() { "$BOX" new --name "$1" 2>&1 | grep -q reserved; }
# The first of the two calls inside cmd_new must be the reserved-word guard.
guard_precedes_stack() {
  sed -n '/^cmd_new()/,/^}/p' "$ROOT/bin/box" \
    | grep -o 'refuse_fleet_word\|require_stack' \
    | head -1 | grep -q refuse_fleet_word
}
# The same contract for the table door: the 'newname' precondition has to run
# ahead of the 'box' one, because resolving the first positional is a daemon
# round trip and whether 'all' is a legal new name does not depend on it. Line
# numbers rather than a first-match grep: the two markers are on different
# lines, and asking which comes first is the whole assertion.
newname_precedes_resolve() {
  local g r
  g="$(grep -n '\*,newname,\*)' "$ROOT/bin/box" | head -1 | cut -d: -f1)"
  r="$(grep -n 'fleet.*inst=.*resolve_box' "$ROOT/bin/box" | head -1 | cut -d: -f1)"
  [ -n "$g" ] && [ -n "$r" ] && [ "$g" -lt "$r" ]
}

# --- a box that is not finished (#349), and one in state ERROR ---------------
cutbox() { env FAKE_CUT=two FAKE_INCUS_LOG="$FLOG" FAKE_BOXES="one two" FAKE_STATES="one=STOPPED two=STOPPED" PATH="$FSHIM:$PATH" "$BOX" "$@" </dev/null 2>&1; }
check "list: a box that is not finished is named, with the way out (#349)" 0 "two is not finished: 'box new' is still making it, or was ended too early. If it was, remove it: box rm two" cutbox list
check "list: ...beside the table, which stays as it was (#349)" 0 "two   STOPPED  CT    0" cutbox list
check "info: ...there too (#349)" 0 "UNFINISHED two is not finished" cutbox info two
: > "$FLOG"
check "start all: it is left out, and that is no failure (#349)" 0 "left out: two is not finished" cutbox start all --no-wait
check "start all: ...the other is started (#349)" 0 "1" acted_on one
check "start all: ...and it is not (#349)" 1 "0" acted_on two
for c in down restart; do
  check "$c: a VM in state ERROR, and the way out of it (#349)" 1 "box incus work -- resume {}" mixedbox "work=ERROR" "work" "work" $c work
  check "$c all: ...there too (#349)" 1 "box incus work -- resume {}" mixedbox "work=ERROR" "work" "work" $c all
done
check "down: ...or without its plug (#349)" 1 "box down work --force" mixedbox "work=ERROR" "work" "work" down work
down_quiet() { fleetbox work work down work | grep resume; }
check "down: another failure has nothing about that (#349)" 1 "" down_quiet

# --- D1: restart is one incus call, not down-then-start ---------------------
check "restart: one box restarts" 0 "restarted work" \
  fleetbox "work" "" restart work
check "restart: it is a single 'incus restart'" 0 "1" \
  acted_on work
check "restart: no 'stop' rides along — this is not down-then-start" 1 "" \
  grep -qE '^incus stop ' "$FLOG"
check "restart: the verb is in the table, so help renders it" 0 "usage: box restart" \
  "$BOX" help restart

# --- D3: 'all' is exactly what 'box list' prints for this caller ------------
# The tier boundary itself is Incus's — a restricted user's client is scoped to
# user-<uid> and an admin's to default, and no shim can model that refusal.
# What IS box's to get right, and what this drives, is that 'all' enumerates
# through boxes_csv() and builds no second path around the boundary: box acts
# on exactly the set the daemon showed it, no more.
check "all: acts on every box the daemon reports" 0 "restarted one" \
  fleetbox "one two three" "" restart all
check "all: ...and that is all three of them" 0 "3" \
  fleet_calls restart
check "all: the third box is named too" 0 "restarted three" \
  fleetbox "one two three" "" restart all
check "all: a box the daemon did NOT report is never touched" 1 "" \
  grep -qE '^incus restart other' "$FLOG"
# Structural, and load-bearing: the fleet set MUST come from boxes_csv(), the
# same reader 'box list' prints from. A second enumeration would be a second
# implementation of the tier boundary, which is how one of them gets a hole.
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "all: the fleet is read through the 'box list' source, not a second list" 0 "" \
  run_fleet_has 'rows="$(boxes_csv)"'
check "all: run_fleet enumerates nothing else" 1 "" \
  run_fleet_matches 'incus list|--columns'

# The restricted-tier read and the admin read, each seeing only its own side —
# the assertion the test plan calls the one that must fail before the guard is
# right. Same box, same verb; the only difference is what the daemon answers.
check "all (restricted): acts on the caller's own box" 0 "stopped dev1-work" \
  fleetbox "dev1-work" "" down all
check "all (restricted): touches no admin box" 1 "" \
  grep -qE '^incus stop admin-' "$FLOG"
check "all (admin): acts on the admin's box" 0 "stopped admin-ci" \
  fleetbox "admin-ci" "" down all
check "all (admin): touches nothing in a restricted project" 1 "" \
  grep -qE '^incus stop dev1-' "$FLOG"

# --- D4: one failure does not abort the rest, and the status aggregates -----
# All three are STOPPED here, so 'start' genuinely has work to do on each and
# the only non-zero in the block is the injected failure — not a box that was
# already where it was asked to be.
check "all: a failing box does not stop the others (exit is aggregate)" 1 "started one" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "two" start all
# Exit 1 throughout this block: the aggregate status is the point, so every
# case here asserts the failing status AND the work that happened anyway.
check "all: ...the box after the failure still acted" 1 "started three" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "two" start all
check "all: ...the failure is named" 1 "two FAILED" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "two" start all
check "all: ...with incus's own reason, never swallowed" 1 "is busy" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "two" start all
check "all: ...and the run says how many of each" 1 "2 of 3 succeeded, 1 failed" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "two" start all
check "all: every box was attempted despite the failure" 0 "3" \
  fleet_calls start
check "all: all three succeeding exits 0" 0 "started three" \
  mixedbox "one=STOPPED two=STOPPED three=STOPPED" "one two three" "" start all

# --- the mixed-state fleet: already-there is not a failure ------------------
# A fleet is mixed-state in the ordinary case, and Incus errors when an
# instance is already in the state you asked for. Without this, 'down all' reds
# whenever one box was already down — which unmeasures D4's exit status and
# leaves the issue's first test-plan line unmet. The shim above answers exactly
# as Incus does, so every assertion here reds if run_fleet() stops reading the
# state column.
check "mixed: 'down all' stops the running box" 0 "stopped one" \
  mixedbox "two=STOPPED" "one two" "" down all
check "mixed: ...names the already-stopped one as the success it is" 0 "two is already stopped" \
  mixedbox "two=STOPPED" "one two" "" down all
check "mixed: ...and calls incus for the one box that needed it" 0 "1" \
  fleet_calls stop
check "mixed: ...never for the box that was already there" 1 "" \
  grep -qE '^incus stop two( |$)' "$FLOG"
check "mixed: 'start all' names the already-running box" 0 "one is already running" \
  mixedbox "two=STOPPED" "one two" "" start all
check "mixed: ...and starts only the stopped one" 0 "started two" \
  mixedbox "two=STOPPED" "one two" "" start all
check "mixed: ...one call, not two" 0 "1" fleet_calls start

# --- 'all' waits once every box is started (#336) ---------------------------
FBOX="$FWORK/box"; sed 's/SECONDS + 300/SECONDS + 3/; s/ : 15))/ : 2))/; s/"${2:-300}" 1/"${2:-3}" 1/; s/rest=$((30 - /rest=$((1 - /; '"s|^\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$FBOX"; chmod +x "$FBOX"
waitbox() {   # waitbox <mute> <boxes> <failing> <box args...>
  local mute="$1"; shift; FAKE_MUTE="$mute" BOX="$FBOX" fleetbox "$@"
}
check "restart all: each box is waited for, and has its line (#336)" 0 "ready: two" fleetbox "one two" "" restart all
# shellcheck disable=SC2016  # $1 is bash -c's
check "restart all: ...once all are started (#336)" 0 "incus restart one,incus restart two,incus file pull one/etc/passwd /dev/stdout,incus file pull two/etc/passwd /dev/stdout" \
  bash -c 'grep -E "^incus (restart|file) " "$1" | paste -sd,' _ "$FLOG"
check "restart all: ...on one stream (#339)" 0 "1" grep -c '^incus --debug monitor' "$FLOG"
check "restart all --no-wait: asks none (#336)" 0 "restarted two" fleetbox "one two" "" restart all --no-wait
check "restart all --no-wait: ...really (#336)" 1 "0" fleet_calls file
check "restart all: a box that never answers is exit 3 (#336)" 3 "one was not ready within 300 seconds" waitbox one "one two" "" restart all
check "restart all: ...is counted (#336)" 3 "1 of 2 succeeded, 1 failed" waitbox one "one two" "" restart all
check "restart all: ...and the next one still has time to answer (#336)" 3 "ready: two" waitbox one "one two" "" restart all
check "restart all: one that did not start is exit 1, whatever the others do (#336)" 1 "1 of 3 succeeded, 2 failed" \
  waitbox one "one two three" "two" restart all
check "restart all: ...and is not waited for (#336)" 1 "" grep -q '^incus file pull two' "$FLOG"
check "down all: waits for nothing (#336)" 0 "stopped two" fleetbox "one two" "" down all
check "down all: ...really (#336)" 1 "0" fleet_calls exec

# The issue's test plan, line one: two boxes up, one down — 'restart all'
# reports three outcomes and leaves all three running.
check "mixed: 'restart all' restarts the running boxes" 0 "restarted one" \
  mixedbox "three=STOPPED" "one two three" "" restart all
check "mixed: ...and the second of them" 0 "restarted two" \
  mixedbox "three=STOPPED" "one two three" "" restart all
check "mixed: ...and STARTS the stopped one rather than erroring on it" 0 "started three — it was stopped" \
  mixedbox "three=STOPPED" "one two three" "" restart all
check "mixed: ...through a single 'incus start', which is not down-then-start (D1)" 0 "1" \
  fleet_calls start
check "mixed: ...with no 'stop' anywhere in the run" 1 "" \
  grep -qE '^incus stop ' "$FLOG"
check "mixed: ...two restarts and one start, three boxes, three outcomes" 0 "2" \
  fleet_calls restart

# The aggregate status still means what D4 says it means: a real failure beside
# a no-op box is still non-zero, and the no-op is still reported.
check "mixed: a real failure beside an already-stopped box still exits non-zero" 1 "two FAILED" \
  mixedbox "three=STOPPED" "one two three" "two" down all
check "mixed: ...and the already-stopped box is still reported" 1 "three is already stopped" \
  mixedbox "three=STOPPED" "one two three" "two" down all
check "mixed: ...counted as one of the successes, not skipped from the tally" 1 "2 of 3 succeeded, 1 failed" \
  mixedbox "three=STOPPED" "one two three" "two" down all

# Only the three pairs that are guaranteed to error are handled. Anything else
# goes to Incus and Incus decides — this is a refusal to make two doomed calls,
# not a state machine that has to know every state Incus will ever have.
check "mixed: an unmodelled state passes straight through to incus" 0 "stopped one" \
  mixedbox "one=FROZEN" "one" "" down all
check "mixed: ...as a real call, not a skip" 0 "1" fleet_calls stop

# require_stopped() has accepted three spellings of STOPPED in this file since
# long before the fleet word existed, so the state match does not trust Incus's
# current casing habit either.
check "mixed: the state match is case-insensitive, as require_stopped's is" 0 "two is already stopped" \
  mixedbox "two=stopped" "one two" "" down all
check "mixed: ...and it still calls incus for the box that needed it" 0 "stopped one" \
  mixedbox "two=stopped" "one two" "" down all

# --- D5: no prompt on the fleet forms, and 'rm' has no 'all' ----------------
# No TTY here, so a confirm() would exit 2 with "refusing to ... without
# --force" — which is exactly how this asserts the absence of a prompt.
check "all: 'down all' does not prompt" 0 "stopped one" \
  fleetbox "one two" "" down all
check "all: 'restart all' does not prompt" 0 "restarted one" \
  fleetbox "one two" "" restart all
check "rm has no fleet form: 'all' is resolved as an ordinary name" 1 "no such box: all" \
  fleetbox "one two" "" rm all --force
check "rm has no fleet form: it deleted nothing" 1 "" \
  grep -qE '^incus delete' "$FLOG"
check "rm's row carries no 'fleet' token" 1 "" \
  grep -qE '^  "rm\^[^^]*\^[^^]*fleet' "$ROOT/bin/box"

# --- the fleet form takes nothing after the word ----------------------------
# The single-box path forwards everything after the name to incus. The fleet
# path cannot — "this flag once" and "this flag to each of six boxes" are
# different acts — so it refuses instead of dropping the word in silence, which
# is the one outcome the operator has no way to notice.
check "all: a trailing word is a usage error, not a silent drop" 2 "takes nothing else" \
  fleetbox "one two" "" down all extra
check "all: ...and it names the word it refused" 2 "'extra'" \
  fleetbox "one two" "" down all extra
check "all: ...having touched no box" 1 "" grep -qE '^incus stop ' "$FLOG"
# The reachable spelling of a flag: box rejects an unknown --flag at parse
# time, so anything flag-shaped arrives after '--'. It is refused on the fleet
# form too, rather than being forwarded to every box or dropped.
check "all: a flag passed through '--' is refused as well" 2 "takes nothing else" \
  fleetbox "one two" "" down all -- --force
check "all: the single-box path still forwards its extras" 0 "stopped one" \
  fleetbox "one" "" down one extra
check "all: ...to incus, exactly as before" 0 "" \
  grep -qE '^incus stop one extra$' "$FLOG"

# --- D6: 'all' over zero boxes is success with a message --------------------
check "all: no boxes at all exits 0" 0 "nothing to restart" \
  fleetbox "" "" restart all
check "all: no boxes — and it called no lifecycle verb" 1 "" \
  grep -qE '^incus restart ' "$FLOG"
check "all: 'down all' on an empty host says so too" 0 "nothing to down" \
  fleetbox "" "" down all

# --- ...and a daemon that never answered is NOT an empty host ---------------
# The other side of D6, and the one that has to be told apart from it: an empty
# 'rows' means "no boxes" only if the question was asked and answered. A daemon
# that refused leaves it empty too, and reporting THAT as D6 makes 'box start
# all || alert' pass a run in which nothing happened at all — #179's own
# motivating scenario, a fleet start fired before incusd is up. run_fleet reads
# boxes_csv's status explicitly, because the '|| exit $?' call site suppresses
# errexit through the whole function body.
check "dead daemon: 'down all' does not claim the host is empty, and exits non-zero" 1 "not answering" \
  deadbox down all
check "dead daemon: ...having called no lifecycle verb" 1 "" \
  grep -qE '^incus (stop|start|restart) ' "$FLOG"
check "dead daemon: ...never reporting it as D6's empty fleet" 1 "" \
  dead_says_empty down all
check "dead daemon: 'start all' says the same thing" 1 "not answering" \
  deadbox start all
check "dead daemon: 'restart all' too" 1 "not answering" \
  deadbox restart all
# The message is require_stack()'s, so the two doors say one thing about a
# daemon that is not there — and it names the diagnosis rather than the fault.
check "dead daemon: it points at the same diagnosis require_stack does" 1 "box doctor" \
  deadbox down all
# require_stack() no-ops under --remote, so it could not have caught this one
# even if the fleet path reached it. The status read is what does.
check "dead daemon: an unreachable --remote is caught as well" 1 "not answering" \
  deadbox down all --remote lab
# The contrast, on the same shim: with the daemon answering, the empty fleet is
# still D6's success. Without this the fix could be "always die", which would
# red D6 rather than distinguish it.
check "dead daemon: an ANSWERING daemon with no boxes is still D6" 0 "nothing to down" \
  fleetbox "" "" down all

# --- D2: 'all' is reserved, refused at every door that SETS a name ----------
# No shim needed: the refusal lands before any daemon call, which is itself
# the point — a name box will never mint cannot depend on a reachable daemon.
check "new --name all is refused" 1 "reserved" \
  "$BOX" new --name all
check "new --name all names the fleet word" 1 "fleet word" \
  "$BOX" new --name all
# This whole suite runs with no incus on PATH, so the refusal above already
# happened without a daemon. Pinned structurally as well, because the ORDER is
# the contract: a name box will never mint must not depend on a reachable host.
check "new: the reserved word is refused before require_stack" 0 "" \
  guard_precedes_stack
# The other direction: the guard catches its one word and nothing else, so it
# cannot be satisfied by refusing every mint.
check "the reserved word itself is caught" 0 "" new_says_reserved all
check "an ordinary name is not refused by the reserved-word guard" 1 "" \
  new_says_reserved allocated
check "a name merely CONTAINING the word is not refused" 1 "" \
  new_says_reserved install-all
# A real tarball, because cmd_import reads the embedded instance name with tar
# before any of this is reached — and the refusal must land after that read,
# since the artifact's OWN name is a door too when no --name overrides it.
FART="$FWORK/work-20260820T120000Z.tar.gz"
mkdir -p "$FWORK/backup" && printf 'name: work\n' > "$FWORK/backup/index.yaml"
tar -czf "$FART" -C "$FWORK" backup/index.yaml
import_says_reserved() {   # extra args, e.g. --name all
  env FAKE_INCUS_LOG="$FLOG" FAKE_BOXES="" FAKE_FAIL="" PATH="$FSHIM:$PATH" \
    "$BOX" import "$FART" "$@" </dev/null 2>&1 | grep -q reserved
}
check "import --name all is refused too — import mints a name as well" 1 "reserved" \
  fleetbox "" "" import "$FART" --name all
check "import --name all refuses before the daemon is asked to import" 1 "" \
  grep -qE '^incus import' "$FLOG"
# The other direction, so the guard cannot be satisfied by refusing every
# import: the same artifact under its own embedded name gets past the word.
check "import --name all: the guard is what refused it" 0 "" \
  import_says_reserved --name all
check "import under an ordinary name is not caught by the guard" 1 "" \
  import_says_reserved

# --- ...including 'rename', which sets a name through a ROW -----------------
# The third door, and the one that shipped unguarded: 'new' and 'import' are
# function actions with a call site to put the guard in, while 'rename' is a
# table row whose second positional went straight to 'incus rename'. A box
# renamed to 'all' is unreachable by all three lifecycle verbs, which is the
# collision D2 exists to prevent — so the reserved word has to be refused where
# the name is SET, not only where a box is first minted.
renamebox() {   # renamebox <new-name> — a stopped 'work', shimmed
  mixedbox "work=STOPPED" "work" "" rename work "$@"
}
check "rename to 'all' is refused — a rename sets a name too" 1 "reserved" \
  renamebox all
check "rename to 'all' names the fleet word" 1 "fleet word" \
  renamebox all
# The assertion that fails at the head this was found on: the message alone
# would pass for a build that refused after the daemon had already renamed it.
check "rename to 'all': the daemon is never asked to rename" 1 "" \
  grep -qE '^incus rename ' "$FLOG"
# The other direction, so the guard cannot be satisfied by refusing every
# rename: an ordinary target still reaches Incus and still reports.
check "an ordinary rename target still reaches incus" 0 "renamed work to archive" \
  renamebox archive
check "...as a real 'incus rename' call" 0 "1" \
  fleet_calls rename
# ...and the identity rides straight through it, which is the whole of #181:
# 'rename' moves the NAME and touches no config, so a box that was renamed is
# still provably the same box. Asserted on the drive rather than on the source,
# because what matters is that no call was made.
check "rename: the id is never written, so it survives the rename (#181)" 1 "" \
  grep -qE 'config (set|unset) .*user\.box\.id' "$FLOG"
# Same contract as the mint doors, and the reason the token runs ahead of the
# 'box' precondition: refusing a name box will never carry must not depend on a
# reachable daemon. This suite runs with no incus on PATH, so the bare call is
# the probe, and the order is pinned structurally beside it.
check "rename to 'all' is refused with no daemon at all" 1 "reserved" \
  "$BOX" rename work all
check "rename: the reserved word is refused before the box is resolved" 0 "" \
  newname_precedes_resolve
# '--' ends box's own option parsing and the rest becomes positionals, so the
# word arrives as args[1] either way and there is no escape spelling. Driven
# because "the guard reads the parsed positional, not the command line" is the
# reason, and a reader should not have to take it on trust.
check "rename to 'all' after '--' is refused as well" 1 "reserved" \
  "$BOX" rename work -- all
# The token is on 'rename' alone: 'restore' also takes a second positional, but
# it is a snapshot label and no box ends up carrying it.
check "restore's snapshot label is not caught — a different namespace" 0 "restored work to all" \
  mixedbox "work=STOPPED" "work" "" restore work all --force

# ---------------------------------------------------------------------------
# 'box down --force' — the power button, with the boundary still on (#236)
# ---------------------------------------------------------------------------
# Driven on the same shim, because the whole of this feature is what box CALLS.
# Every assertion here that matters is on the call log: "the flag reached
# incus" and "the flag did NOT reach incus" are the two facts, and only the log
# holds either. The log line is the shim's "$*", so the exact argv is visible.

# Absence assertions, as non-zero exits: 'check' matches a substring's
# presence, so "the call carried no --force" needs the grep to be the command.
log_has_force() { grep -qE -- '--force' "$FLOG"; }
# D4's order, pinned the way newname_precedes_resolve pins the mint door's: the
# tag check lives in the 'box' precondition and must run BEFORE dispatch reads
# 'forceable', or a forced call could reach incus for an instance box never
# resolved. Line numbers rather than a first-match grep — which comes first is
# the whole assertion, and a run in which the check refused cannot show it.
boundary_precedes_forceable() {
  local r f
  r="$(grep -n 'inst=.*resolve_box' "$ROOT/bin/box" | head -1 | cut -d: -f1)"
  f="$(grep -n '\*,forceable,\*)' "$ROOT/bin/box" | head -1 | cut -d: -f1)"
  [ -n "$r" ] && [ -n "$f" ] && [ "$r" -lt "$f" ]
}
start_help_has_force() { "$BOX" help start | grep -qF -- '--force'; }
# One 'down' entry in the general help, and one 'down' row in the table. D3 is
# about the SURFACE: a force variant that arrived as a second verb would show
# up in exactly these two places.
down_help_entries() { "$BOX" help | grep -cE '^ +down +'; }
down_table_rows()   { grep -cE '^  "down\^' "$ROOT/bin/box"; }
# Every verb the table declares — verbs() reads the same first field, so the
# table is the honest source and needs no daemon to read.
table_verbs()       { grep -oE '^  "[a-z-]+\^' "$ROOT/bin/box" | tr -d ' "^'; }
verb_named_force()  { table_verbs | grep -q force; }
# The two readings of --force cannot share a row: 'confirm' reads it as
# skip-the-prompt, 'forceable' as a flag to incus. Dispatch dies rather than
# pick a winner, and no row asks it to.
row_is_both() {
  grep -oE '^  "[a-z-]+\^[^^]*\^[^^]*\^' "$ROOT/bin/box" \
    | grep -E 'forceable' | grep -q 'confirm'
}
# The graceful refusal and the forceful one are ONE message, not two that
# happen to share a stem — D4 is that forcing changes nothing about the check.
same_refusal() {
  local g f
  g="$(fleetbox "one" "" down other 2>&1)"
  f="$(fleetbox "one" "" down other --force 2>&1)"
  [ "$g" = "$f" ]
}

# --- D1: the default does not move ------------------------------------------
# The first line of the test plan, and the one worth the most: a build that
# force-stopped by default would pass every other assertion in this block.
check "down: plain 'down' is still graceful" 0 "stopped one" \
  fleetbox "one" "" down one
check "down: ...and the call carries no --force at all" 1 "" log_has_force
check "down: ...it is exactly 'incus stop <box>', byte for byte" 0 "" \
  grep -qxF 'incus stop one' "$FLOG"

# --- D1: --force reaches incus as incus's own flag --------------------------
check "down --force: the box stops" 0 "stopped one" \
  fleetbox "one" "" down one --force
check "down --force: ...as 'incus stop --force <box>'" 0 "" \
  grep -qxF 'incus stop --force one' "$FLOG"
check "down -f: the short spelling forces too" 0 "stopped one" \
  fleetbox "one" "" down one -f
check "down -f: ...as the same call" 0 "" \
  grep -qxF 'incus stop --force one' "$FLOG"

# --- D4: the boundary holds under force -------------------------------------
# The half 'box incus <box> -- stop --force' loses, and the main reason this
# belongs in box. --force skips the politeness, never the tag check.
check "down --force: an instance box did not tag is refused" 1 "no such box: other" \
  fleetbox "one" "" down other --force
check "down --force: ...and the daemon is never asked to stop it" 1 "" \
  grep -qE '^incus stop ' "$FLOG"
check "down: the graceful path refuses the same instance" 1 "no such box: other" \
  fleetbox "one" "" down other
check "down --force: the refusal is the SAME message, not a second one" 0 "" \
  same_refusal
# The order is the contract: resolve_box() runs in the 'box' precondition,
# which is ahead of where 'forceable' is read. Structural, because "the check
# ran first" is not visible in a run where the check refused.
check "down --force: the boundary is resolved before --force is read" 0 "" \
  boundary_precedes_forceable

# --- D3: one verb, one row, one flag ----------------------------------------
check "down --force: 'box help' shows exactly one 'down' entry" 0 "1" \
  down_help_entries
check "down --force: the table carries exactly one 'down' row" 0 "1" \
  down_table_rows
check "down --force: no verb is named for the flag" 1 "" verb_named_force
check "down --force: 'down-force' is not a command" 2 "unknown command" \
  "$BOX" down-force
check "down --force: the synopsis names the flag" 0 "usage: box down <box>|all [--force]" \
  "$BOX" help down

# --- D-out: no timeout, no silent escalation --------------------------------
# A graceful stop that FAILS is not retried with the power button. This is the
# property crew#486's D1 exists to protect, and it is driven rather than
# grepped: an injected failure is exactly the moment an escalation would fire.
check "down: a failing graceful stop exits non-zero" 1 "" \
  fleetbox "one" "one" down one
check "down: ...it is NOT retried with --force" 1 "" log_has_force
check "down: ...and exactly one call was made" 0 "1" fleet_calls stop

# --- D-out: 'start' and 'restart' are untouched -----------------------------
# They share the lifecycle shape and neither carries the token, so --force is
# the inert positional-less flag it has always been on them — not a second
# meaning quietly acquired.
check "start --force: passes no flag to incus" 0 "started one" \
  mixedbox "one=STOPPED" "one" "" start one --force
check "start --force: ...the call is a plain 'incus start'" 0 "" \
  grep -qxF 'incus start one' "$FLOG"
check "restart --force: likewise" 0 "restarted one" \
  fleetbox "one" "" restart one --force
check "restart --force: ...a plain 'incus restart'" 0 "" \
  grep -qxF 'incus restart one' "$FLOG"
check "start: its help does not advertise a flag it does not take" 1 "" \
  start_help_has_force

# --- the 'confirm' rows keep the OTHER reading of --force -------------------
# One flag, two readings, and they must not leak into each other: 'rm --force'
# is still skip-the-prompt and its incus call is unchanged.
check "rm --force: still means skip-the-prompt" 0 "removed one" \
  mixedbox "one=STOPPED" "one" "" rm one --force
check "rm --force: ...and its call is unchanged" 0 "" \
  grep -qxF 'incus delete -f one' "$FLOG"
check "restore --force: passes no --force to incus either" 0 "restored work to snap" \
  mixedbox "work=STOPPED" "work" "" restore work snap --force
check "restore --force: ...its call is unchanged" 0 "" \
  grep -qxF 'incus snapshot restore work snap' "$FLOG"
check "the table has no row that is both forceable and confirm" 1 "" row_is_both
check "...and dispatch refuses one that is, rather than picking a winner" 0 "" \
  grep -qF 'marked both forceable and confirm' "$ROOT/bin/box"

# --- the fleet form forces too ----------------------------------------------
check "down all --force: the fleet stops" 0 "stopped one" \
  fleetbox "one two" "" down all --force
check "down all --force: ...the first box forcefully" 0 "" \
  grep -qxF 'incus stop --force one' "$FLOG"
check "down all --force: ...and the second too" 0 "" \
  grep -qxF 'incus stop --force two' "$FLOG"
check "down all: without the flag the fleet is graceful" 0 "stopped one" \
  fleetbox "one two" "" down all
check "down all: ...with no --force anywhere in the run" 1 "" log_has_force
# The flag is kept OFF $sub for this: fleet_op() matches on the bare
# subcommand, so 'stop --force' would miss the stop:STOPPED pair and hand an
# already-stopped box to incus, which errors. A box already down needs no
# power button, and #179's mixed-state contract survives the flag intact.
check "down all --force: an already-stopped box is still the skip it was" 0 "two is already stopped" \
  mixedbox "two=STOPPED" "one two" "" down all --force
check "down all --force: ...incus is never called for it, forced or not" 1 "" \
  grep -qE '^incus stop( --force)? two( |$)' "$FLOG"
check "down all --force: ...while the running one IS forced" 0 "" \
  grep -qxF 'incus stop --force one' "$FLOG"
check "down all --force: the run still exits 0" 0 "stopped one" \
  mixedbox "two=STOPPED" "one two" "" down all --force
# The tier boundary is the fleet's, drawn by boxes_csv(), and the flag does not
# widen it: a forced 'all' reaches exactly the boxes a graceful one does.
check "down all --force (restricted): acts on the caller's own box" 0 "stopped dev1-work" \
  fleetbox "dev1-work" "" down all --force
check "down all --force: ...and touches no admin box" 1 "" \
  grep -qE '^incus stop --force admin-' "$FLOG"

# --- the documentation names it where the operator will look ----------------
check "down --force: the global --force line names 'down' (bin/box:195)" 0 \
  "a box that will not stop gracefully (down)" "$BOX" help
check "down --force: 'box help down' says the unflushed state is lost" 0 \
  "NOT FLUSHED TO DISK IS LOST" "$BOX" help down
check "down --force: ...that box never escalates on its own" 0 \
  "never escalates on its own" "$BOX" help down
check "down --force: ...and that the boundary still holds under it" 0 \
  "politeness, never the check" "$BOX" help down
check "down --force: the README command reference names the flag" 0 "" \
  grep -qF 'box down <box>|all [--force]' "$ROOT/README.md"
check "down --force: ...and the README says the guest's unflushed state is lost" 0 "" \
  grep -qF 'Anything the' "$ROOT/README.md"
rm -rf "$FSHIM" "$FWORK"

# --- the real-daemon half, pinned so it cannot be deleted quietly -----------
# The shim above proves box acts on exactly the set the daemon showed it. What
# that set IS for a restricted caller is Incus's answer, and only the two-user
# rehearsal on a real daemon asks it. These greps are the same guard the other
# multiuser criteria carry here: a probe removed from the rehearsal reds this
# suite instead of silently reducing what CI measures.
check "multiuser: criterion (p) drives the fleet word" 0 "" \
  grep -qF 'box down all' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "multiuser: (p) reads the other user's boxes back from the admin socket" 0 "" \
  grep -qF 'untouched by $U2' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) restores its own box so later phases keep their premise" 0 "" \
  grep -qF 'box start all' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) proves the reserved name on a real daemon" 0 "" \
  grep -qF 'box new --name all' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) waits for the lease it disturbed, so (g) measures rather than skips" 0 "" \
  grep -qF 'took its boxnet lease back' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) measures the admin direction too" 0 "" \
  grep -qF "reached no restricted project" "$ROOT/drill/multiuser.sh"
# ...and measures it on something. Every other mint in that file belongs to a
# rehearsal user, so without a box of the admin's own root's 'all' enumerates
# zero and the "reached no restricted project" assertion above passes for a
# build with no run_fleet() at all — the absence of an action wearing a green
# tick. These two pin the mint and the positive half that needs it.
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "multiuser: (p) mints a box of the ADMIN's own, so that direction acts on something" 0 "" \
  grep -qF 'box new --name "$ADMINBOX"' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) asserts the admin's 'all' stopped the admin's own box" 0 "" \
  grep -qF "stopped the admin's own box" "$ROOT/drill/multiuser.sh"
# #209 reached this exact call and then left Actions with no verdict for 30
# minutes, until the job ceiling cancelled every later criterion. The real
# daemon still decides pass/fail; this bound makes a wedged client a named
# failure and keeps the cleanup/reporting path reachable.
check "multiuser: (p) time-boxes the admin fleet stop below the job ceiling" 0 "" \
  grep -qF 'timeout -k 5 60 box down all' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "multiuser: (p) captures the bounded stop without a descendant-held pipe" 0 "" \
  grep -qF 'box down all >"$capture" 2>&1' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) records daemon operations when that stop wedges" 0 "" \
  grep -qF 'incus operation list --format csv' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) records the daemon journal after a prompt stop failure" 0 "" \
  grep -qF "journalctl -u incus.service --since '-2 minutes'" "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the $-string is a literal in the target file
check "multiuser: (p) force-stops only as post-failure recovery" 0 "" \
  grep -qF 'incus stop "$b" --force' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # the backtick strings are literal target-file prose
check "multiuser: (p) explains why recovery deliberately stays on raw incus" 0 "" \
  grep -qF 'Recovery stays on raw incus, not `box down --force`, because it runs only after `box down all` exceeded its bound and must not depend on the verb whose failure it survives.' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) prints the captured wedge evidence before exiting" 0 "" \
  grep -qF "printf '%s\\n' \"\$admin_down\"" "$ROOT/drill/multiuser.sh"
check "multiuser: (p) does not re-wedge in cleanup after that evidence" 0 "" \
  grep -qF 'KEEP=1' "$ROOT/drill/multiuser.sh"
# shellcheck disable=SC2016  # ditto
check "multiuser: (p) cleans that box up rather than leaving it for later phases" 0 "" \
  grep -qF 'box rm "$ADMINBOX" --force' "$ROOT/drill/multiuser.sh"
check "multiuser: (p) is documented in the criteria list" 0 "" \
  grep -qF 'p. the fleet word' "$ROOT/drill/multiuser.sh"

# --- the three help texts mention the fleet form ----------------------------
for v in start down restart; do
  check "box help $v mentions the 'all' form" 0 "all" "$BOX" help "$v"
  check "box help $v shows it in the synopsis" 0 "<box>|all" "$BOX" help "$v"
  # The mixed-state leniency belongs to the fleet form only — D1 asked for a
  # passthrough row and that is what 'box restart <box>' is. The paragraph
  # saying "'restart all' starts a stopped box" sits three lines above, so the
  # difference is named where it is read rather than left to be discovered.
  check "box help $v says the single-box restart is not that lenient" 0 "still errors on a box that" \
    "$BOX" help "$v"
done

# ---------------------------------------------------------------------------
# The two files that name the review panel name one panel (#198). The roster
# dropped a fourth account on 2026-08-19 in .github/labels.conf — the file the
# state machine reads — and CONTRIBUTING.md, the file a contributor reads to
# learn what a handoff owes, kept it. Nothing broke at runtime and nothing here
# noticed, because nothing here compared the two. That is what this block is:
# the correction alone buys one correct day.
#
# Driven through file arguments and not against the repo's own copies alone,
# because "they agree today" is exactly what the stale pair also looked like
# from one side. The fixtures below break the agreement in each direction and
# require a red, and two more require a red for an extraction that reads
# nothing — a comparison of two empty sets passes, and would pass for a
# renamed heading or a deleted panel= line.
# ---------------------------------------------------------------------------
PANELWORK="$(mktemp -d)"

# Both extractors emit one account per line, in file order. Order is preserved
# rather than sorted here so the same two functions serve the set comparison
# and the order check below.
conf_panel() {   # conf_panel <labels.conf>
  sed -n 's/^panel=//p' "$1" | tr ' ' '\n' | sed '/^$/d'
}
# The doc's roster is the bulleted list under '## Review panel', bounded at the
# next heading. Both bounds carry weight. The bullet form is what keeps prose
# out: 'dan-claude-bot' is backticked INSIDE this section and is explicitly not
# a member, so an extractor reading every backtick reads triage onto the panel.
# The heading bound is what keeps the rest of the file out.
doc_panel() {   # doc_panel <CONTRIBUTING.md>
  # shellcheck disable=SC2016  # the backticks are markdown in the file being read
  sed -n '/^## Review panel$/,/^## /p' "$1" \
    | sed -n 's/^- `\([A-Za-z0-9._-]*\)`$/\1/p'
}
# panel_rosters_agree [<labels.conf> [<CONTRIBUTING.md>]] — the repo's own by
# default. Names the symmetric difference in both directions, so the message
# says which file is missing whom rather than that a comparison failed.
panel_rosters_agree() {
  ( set -u
    conf="${1:-$ROOT/.github/labels.conf}"; doc="${2:-$ROOT/CONTRIBUTING.md}"
    in_conf="$(conf_panel "$conf" | sort -u)"
    in_doc="$(doc_panel "$doc" | sort -u)"
    [ -n "$in_conf" ] || { echo "no panel= names read out of $conf"; exit 1; }
    [ -n "$in_doc" ] || { echo "no panel bullets read out of $doc's ## Review panel"; exit 1; }
    only_doc="$(comm -13 <(printf '%s\n' "$in_conf") <(printf '%s\n' "$in_doc") | tr '\n' ' ')"
    only_conf="$(comm -23 <(printf '%s\n' "$in_conf") <(printf '%s\n' "$in_doc") | tr '\n' ' ')"
    if [ -n "${only_doc% }" ] || [ -n "${only_conf% }" ]; then
      echo "the two rosters disagree:"
      [ -n "${only_doc% }" ] && echo "  listed in $doc, absent from $conf: ${only_doc% }"
      [ -n "${only_conf% }" ] && echo "  listed in $conf, absent from $doc: ${only_conf% }"
      exit 1
    fi
    exit 0 )
}
check "panel: the two rosters name the same set of accounts" 0 "" panel_rosters_agree
# ...and in one order, which is the other half of what the doc promises a
# reader: a list matching as a set but shuffled still reads as a different
# panel to the person comparing it against a review request.
panel_rosters_share_an_order() {
  ( set -u
    conf="$(conf_panel "$ROOT/.github/labels.conf" | tr '\n' ' ')"
    doc="$(doc_panel "$ROOT/CONTRIBUTING.md" | tr '\n' ' ')"
    [ "$conf" = "$doc" ] \
      || { echo "labels.conf lists [${conf% }]; CONTRIBUTING.md lists [${doc% }]"; exit 1; } )
}
check "panel: ...in the same order labels.conf uses" 0 "" panel_rosters_share_an_order

# --- the extraction is bounded ---------------------------------------------
# The case most likely to be got wrong, asserted directly rather than left to
# be implied by the sets happening to match: dan-claude-bot is triage, is named
# in this very section, and is never a reviewer.
doc_panel_omits_triage() {
  ( set -u
    doc_panel "$ROOT/CONTRIBUTING.md" | grep -qx 'dan-claude-bot' \
      && { echo "dan-claude-bot was read as a panel member; it is prose in the section, not a bullet"; exit 1; }
    exit 0 )
}
check "panel: dan-claude-bot is in the section and is NOT read as a member" 0 "" \
  doc_panel_omits_triage
# The heading bound, proven the same way: a bullet of the same shape in a later
# section is not the panel, so adding one must not move the roster.
awk '{ print } END { print ""; print "## Later"; print ""; print "- `grok-bot-andresmgsl`" }' \
  "$ROOT/CONTRIBUTING.md" > "$PANELWORK/later.md"
check "panel: a same-shaped bullet in a LATER section is not read as a member" 0 "" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/later.md"

# --- and it fails, in both directions --------------------------------------
# The fix reverted: CONTRIBUTING.md as it stood at 362ec8d, four names against
# labels.conf's three.
awk '{ print } /^- `codex-bot-andresmgsl`$/ { print "- `grok-bot-andresmgsl`" }' \
  "$ROOT/CONTRIBUTING.md" > "$PANELWORK/reverted.md"
check "panel: the fix reverted in CONTRIBUTING.md reds" 1 "grok-bot-andresmgsl" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/reverted.md"
check "panel: ...saying which file the extra name is absent from" 1 "absent from $ROOT/.github/labels.conf" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/reverted.md"
# The same break made on the other file. Worth naming what this does and does
# not prove: a name removed from labels.conf lands in the SAME direction as the
# revert above — the doc holds a name the conf does not — and only shows the
# comparison is not pinned to one hard-coded file. The genuine other direction
# is the case below it.
sed 's/ kimi-bot-andresmgsl//' "$ROOT/.github/labels.conf" > "$PANELWORK/short.conf"
check "panel: a name dropped from labels.conf reds too" 1 "kimi-bot-andresmgsl" \
  panel_rosters_agree "$PANELWORK/short.conf" "$ROOT/CONTRIBUTING.md"
# The other direction: labels.conf names somebody CONTRIBUTING.md does not, so
# a contributor reads a shorter panel than the one their PR will be handed to.
# Without this the guard could be one-way and still pass everything above.
# shellcheck disable=SC2016  # ditto — a markdown bullet, not a command substitution
grep -v '^- `kimi-bot-andresmgsl`$' "$ROOT/CONTRIBUTING.md" > "$PANELWORK/thin.md"
check "panel: a name missing from CONTRIBUTING.md reds — the other direction" 1 "kimi-bot-andresmgsl" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/thin.md"
check "panel: ...saying which file that one is absent from" 1 "absent from $PANELWORK/thin.md" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/thin.md"

# --- an extraction that reads nothing is a failure, not an agreement --------
# Two empty sets are equal. So the heading a reader could rename in good faith,
# and the line a labels edit could drop, each have to be a red of their own.
sed 's/^## Review panel$/## Who reviews/' "$ROOT/CONTRIBUTING.md" > "$PANELWORK/noheading.md"
check "panel: a renamed section is a red, not two empty sets agreeing" 1 "no panel bullets" \
  panel_rosters_agree "$ROOT/.github/labels.conf" "$PANELWORK/noheading.md"
grep -v '^panel=' "$ROOT/.github/labels.conf" > "$PANELWORK/nopanel.conf"
check "panel: a labels.conf with no panel= line is a red as well" 1 "no panel= names" \
  panel_rosters_agree "$PANELWORK/nopanel.conf" "$ROOT/CONTRIBUTING.md"
rm -rf "$PANELWORK"

# ---------------------------------------------------------------------------
# The scope labels are described in THREE files, and they describe one set of
# scopes (#275). .ceremony/LABELS.md names two of them — .github/labels.conf,
# the definitions the state machine writes to GitHub, and CONTRIBUTING.md, the
# list a contributor reads — and the path map the labeler job actually reads,
# .github/labeler.yml, is a third it does not name because it is machinery
# rather than definition. At 1fcd1b0 the three described three different sets.
#
# This is the block above's failure mode with one more file in it: two
# documents drifted apart because nothing compared them. So the guard is the
# same guard — extract, compare, name the symmetric difference in every
# direction, and make an extraction that reads nothing a red of its own rather
# than two empty sets agreeing.
#
# WHAT IT CATCHES, stated exactly, because the honest bound is part of the
# spec (#275 D2): the scope NAMES. A scope minted into one of the three files
# and forgotten in the other two reds here, which is the class a future scope
# mint hits. It does NOT compare a glob to a prose description — nothing can —
# so it would not have caught any of the three drifts that motivated it. Those
# were fixed by hand in this diff, and the pins further down are pins on three
# named strings, not a comparator.
# ---------------------------------------------------------------------------
SCOPEWORK="$(mktemp -d)"

# Three extractors, one per file, each emitting one scope name per line in
# file order. Each is anchored to the shape its own file uses, so that a
# reader of the OTHER shape — a `scope:` mentioned in labeler.yml's header
# comment, a backticked scope name in CONTRIBUTING's prose — is not read as a
# member. That is the same bound doc_panel above carries for dan-claude-bot.
yml_scopes() {   # yml_scopes <labeler.yml>
  sed -n 's/^"\(scope:[A-Za-z0-9-]*\)":$/\1/p' "$1"
}
conf_scopes() {  # conf_scopes <labels.conf>
  sed -n 's/^\(scope:[A-Za-z0-9-]*\)|.*$/\1/p' "$1"
}
# Bounded at the next heading like doc_panel, and for the same reason: a
# same-shaped bullet in a later section is not the scope list.
doc_scopes() {   # doc_scopes <CONTRIBUTING.md>
  # shellcheck disable=SC2016  # the backticks are markdown in the file being read
  sed -n '/^## Scope labels$/,/^## /p' "$1" \
    | sed -n 's/^- `\(scope:[A-Za-z0-9-]*\)` —.*$/\1/p'
}

# scope_name_sets_agree [<labeler.yml> [<labels.conf> [<CONTRIBUTING.md>]]] —
# the repo's own by default. Three sets means six ordered directions, and all
# six are reported: with two files "they disagree" leaves only one question,
# with three it leaves three, so the message has to say which file is missing
# which name from which.
scope_name_sets_agree() {
  ( set -u
    yml="${1:-$ROOT/.github/labeler.yml}"
    conf="${2:-$ROOT/.github/labels.conf}"
    doc="${3:-$ROOT/CONTRIBUTING.md}"
    in_yml="$(yml_scopes "$yml" | sort -u)"
    in_conf="$(conf_scopes "$conf" | sort -u)"
    in_doc="$(doc_scopes "$doc" | sort -u)"
    [ -n "$in_yml" ]  || { echo "no scope keys read out of $yml"; exit 1; }
    [ -n "$in_conf" ] || { echo "no scope rows read out of $conf"; exit 1; }
    [ -n "$in_doc" ]  || { echo "no scope bullets read out of $doc's ## Scope labels"; exit 1; }
    bad=0
    # Every ordered pair of the three, which is the six directions. `$yml`,
    # `$conf` and `$doc` hold the file names and `$in_*` the sets, so one
    # indirection over the same three keys reaches both.
    for a in yml conf doc; do
      for b in yml conf doc; do
        [ "$a" = "$b" ] && continue
        a_set="in_$a"; b_set="in_$b"
        only_a="$(comm -23 <(printf '%s\n' "${!a_set}") <(printf '%s\n' "${!b_set}") | tr '\n' ' ')"
        if [ -n "${only_a% }" ]; then
          [ "$bad" -eq 0 ] && echo "the three scope maps disagree:"
          echo "  listed in ${!a}, absent from ${!b}: ${only_a% }"
          bad=1
        fi
      done
    done
    exit "$bad" )
}
check "scope: the three files name the same set of scopes" 0 "" scope_name_sets_agree
# Six in, six out (#275 D3). Asserted as a count rather than left implied by
# the agreement above, which a diff retiring one scope from all three files
# would pass.
scope_counts() {   # scope_counts — "<yml> <conf> <doc>" scope counts
  ( set -u
    n() { sort -u | grep -c . ; }
    printf '%s %s %s\n' \
      "$(yml_scopes  "$ROOT/.github/labeler.yml" | n)" \
      "$(conf_scopes "$ROOT/.github/labels.conf" | n)" \
      "$(doc_scopes  "$ROOT/CONTRIBUTING.md"     | n)" )
}
check "scope: there are six of them, in every file" 0 "6 6 6" scope_counts

# --- the extraction is bounded ---------------------------------------------
# CONTRIBUTING's heading bound, proven as the panel block proves its own: a
# bullet of the scope shape in a later section is not a scope.
awk '{ print } END { print ""; print "## Later"; print ""; print "- `scope:zzz` — not a scope" }' \
  "$ROOT/CONTRIBUTING.md" > "$SCOPEWORK/later.md"
check "scope: a same-shaped bullet in a LATER section is not read as a scope" 0 "" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$ROOT/.github/labels.conf" "$SCOPEWORK/later.md"
# labeler.yml's own header comment says the word `scope:*`; the key anchor is
# what keeps it out. Asserted directly rather than left to the sets happening
# to match, exactly as doc_panel_omits_triage is.
yml_scopes_omit_the_header() {
  ( set -u
    yml_scopes "$ROOT/.github/labeler.yml" | grep '[*]' \
      && { echo "labeler.yml's header prose was read as a scope name"; exit 1; }
    exit 0 )
}
check "scope: labeler.yml's header comment is not read as a scope" 0 "" \
  yml_scopes_omit_the_header

# --- and it fails, in all six directions ------------------------------------
# One extra scope in one file is absent from the other two, so each fixture
# below carries two of the six directions and the three carry all six. Each is
# asserted by its exact message, so a guard that reported only "they disagree"
# would pass none of them.
awk '{ print } END { print "\"scope:zzz\":"; print "  - changed-files:"; print "      - any-glob-to-any-file: [\"zzz/**\"]" }' \
  "$ROOT/.github/labeler.yml" > "$SCOPEWORK/extra.yml"
check "scope: a scope in labeler.yml alone reds — absent from labels.conf" 1 \
  "listed in $SCOPEWORK/extra.yml, absent from $ROOT/.github/labels.conf: scope:zzz" \
  scope_name_sets_agree "$SCOPEWORK/extra.yml" "$ROOT/.github/labels.conf" "$ROOT/CONTRIBUTING.md"
check "scope: ...and absent from CONTRIBUTING.md — the second direction" 1 \
  "listed in $SCOPEWORK/extra.yml, absent from $ROOT/CONTRIBUTING.md: scope:zzz" \
  scope_name_sets_agree "$SCOPEWORK/extra.yml" "$ROOT/.github/labels.conf" "$ROOT/CONTRIBUTING.md"
awk '{ print } END { print "scope:zzz|C5DEF5|not a scope" }' \
  "$ROOT/.github/labels.conf" > "$SCOPEWORK/extra.conf"
check "scope: a scope in labels.conf alone reds — absent from labeler.yml" 1 \
  "listed in $SCOPEWORK/extra.conf, absent from $ROOT/.github/labeler.yml: scope:zzz" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$SCOPEWORK/extra.conf" "$ROOT/CONTRIBUTING.md"
check "scope: ...and absent from CONTRIBUTING.md — the fourth direction" 1 \
  "listed in $SCOPEWORK/extra.conf, absent from $ROOT/CONTRIBUTING.md: scope:zzz" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$SCOPEWORK/extra.conf" "$ROOT/CONTRIBUTING.md"
# The bullet goes INSIDE the section this time, which is what makes it a
# disagreement rather than the bounded-extraction case above.
awk '{ print } /^- `scope:drill`/ { print "- `scope:zzz` — not a scope" }' \
  "$ROOT/CONTRIBUTING.md" > "$SCOPEWORK/extra.md"
check "scope: a scope in CONTRIBUTING.md alone reds — absent from labeler.yml" 1 \
  "listed in $SCOPEWORK/extra.md, absent from $ROOT/.github/labeler.yml: scope:zzz" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$ROOT/.github/labels.conf" "$SCOPEWORK/extra.md"
check "scope: ...and absent from labels.conf — the sixth direction" 1 \
  "listed in $SCOPEWORK/extra.md, absent from $ROOT/.github/labels.conf: scope:zzz" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$ROOT/.github/labels.conf" "$SCOPEWORK/extra.md"
# A scope DELETED from one file lands in directions the three fixtures above
# already cover — the other two files hold a name this one does not. It is
# here because it is the shape a real edit takes (a scope retired from
# labels.conf and left in the map), and because it proves the comparison is
# not pinned to the repo's own copies in any of the three positions.
grep -v '^scope:host|' "$ROOT/.github/labels.conf" > "$SCOPEWORK/short.conf"
check "scope: a scope dropped from labels.conf reds too" 1 "scope:host" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$SCOPEWORK/short.conf" "$ROOT/CONTRIBUTING.md"

# --- an extraction that reads nothing is a failure, not an agreement --------
# Three empty sets are equal, so each file's "read nothing" is its own red:
# a renamed heading, a labels edit that drops the rows, a map rewritten in a
# shape the anchor does not match.
sed 's/^## Scope labels$/## Areas/' "$ROOT/CONTRIBUTING.md" > "$SCOPEWORK/noheading.md"
check "scope: a renamed section is a red, not three empty sets agreeing" 1 "no scope bullets" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$ROOT/.github/labels.conf" "$SCOPEWORK/noheading.md"
grep -v '^scope:' "$ROOT/.github/labels.conf" > "$SCOPEWORK/noscopes.conf"
check "scope: a labels.conf with no scope rows is a red as well" 1 "no scope rows" \
  scope_name_sets_agree "$ROOT/.github/labeler.yml" "$SCOPEWORK/noscopes.conf" "$ROOT/CONTRIBUTING.md"
sed 's/^"scope:/"area:/' "$ROOT/.github/labeler.yml" > "$SCOPEWORK/renamed.yml"
check "scope: a labeler.yml naming no scope keys is a red as well" 1 "no scope keys" \
  scope_name_sets_agree "$SCOPEWORK/renamed.yml" "$ROOT/.github/labels.conf" "$ROOT/CONTRIBUTING.md"

# ---------------------------------------------------------------------------
# What the name-set guard above cannot see: which PATHS a scope attaches to.
# That is where all three of #275's drifts lived, and it is not a comparison
# any check can make — a glob and an English sentence are not comparable. What
# IS checkable is the glob half on its own: given labeler.yml, which scopes
# does a one-path diff land? So the three cases the issue names are asserted
# as derivations rather than asserted in prose.
#
# scope_of reimplements one narrow slice of actions/labeler, which is only
# honest if the slice is pinned. Two pins do that: every matcher key in the
# file is `any-glob-to-any-file` (the ANY semantics this assumes), and every
# glob is either an exact path or a `<dir>/**` prefix (the only two forms this
# matches). A file that grows a third shape reds on those pins instead of
# being silently mismatched here.
# ---------------------------------------------------------------------------
labeler_matchers_are_any_to_any() {   # [<labeler.yml>]
  ( set -u
    other="$(grep -E '^[[:space:]]*-[[:space:]]*[a-z-]+-glob-to-[a-z-]+:' \
               "${1:-$ROOT/.github/labeler.yml}" | grep -v 'any-glob-to-any-file:')"
    [ -z "$other" ] \
      || { echo "a matcher other than any-glob-to-any-file:"; printf '%s\n' "$other"; exit 1; }
    exit 0 )
}
check "scope: every matcher in labeler.yml is any-glob-to-any-file" 0 "" \
  labeler_matchers_are_any_to_any

# labeler_globs <labeler.yml> — "<scope> <glob>" per line. The scope key is the
# only quoted string on its own line; every glob lives on a line carrying the
# list's `[`, in either of the two layouts the file uses (inline, or wrapped
# onto the next line).
labeler_globs() {
  awk '
    /^"scope:[A-Za-z0-9-]*":$/ { scope = $0; gsub(/^"|":$/, "", scope); next }
    /\[/ {
      line = $0
      while (match(line, /"[^"]+"/)) {
        printf "%s %s\n", scope, substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "$1"
}
glob_matches() {   # glob_matches <glob> <path>
  case "$1" in
    */'**')  case "$2" in "${1%/**}"/*) return 0 ;; esac; return 1 ;;
    *)       [ "$1" = "$2" ] ;;
  esac
}
labeler_globs_are_a_shape_this_matches() {   # [<labeler.yml>]
  ( set -u
    bad=0
    while read -r _scope glob; do
      case "$glob" in
        */'**')                     ;;   # a directory prefix
        *'*'*|*'?'*|*'['*|*'{'*)
          echo "glob '$glob' is neither an exact path nor a <dir>/** prefix"; bad=1 ;;
        *)                          ;;   # an exact path
      esac
    done <<EOF
$(labeler_globs "${1:-$ROOT/.github/labeler.yml}")
EOF
    exit "$bad" )
}
check "scope: every glob is an exact path or a <dir>/** prefix" 0 "" \
  labeler_globs_are_a_shape_this_matches
sed 's#"drill/\*\*"#"drill/*.sh"#' "$ROOT/.github/labeler.yml" > "$SCOPEWORK/oddglob.yml"
check "scope: ...and a glob outside that subset reds rather than being mismatched" 1 \
  "neither an exact path nor a <dir>/** prefix" \
  labeler_globs_are_a_shape_this_matches "$SCOPEWORK/oddglob.yml"

scope_of() {   # scope_of <path> [<labeler.yml>]
  ( set -u
    path="$1"
    while read -r scope glob; do
      glob_matches "$glob" "$path" && echo "$scope"
    done <<EOF
$(labeler_globs "${2:-$ROOT/.github/labeler.yml}")
EOF
  ) | sort -u
}
scope_of_is() {   # scope_of_is <labeler.yml> <path> [<expected scope>...]
  ( set -u
    yml="$1"; path="$2"; shift 2
    want=""
    if [ "$#" -gt 0 ]; then want="$(printf '%s\n' "$@" | sort -u | tr '\n' ' ')"; fi
    got="$(scope_of "$path" "$yml" | tr '\n' ' ')"
    [ "${got% }" = "${want% }" ] \
      || { echo "a $path-only diff lands [${got% }]; expected [${want% }]"; exit 1; }
    exit 0 )
}
LABELER="$ROOT/.github/labeler.yml"
# The three cases #275 names, each a one-path diff landing the scope its
# definitions name. drills/0.11.0.md is the one worth showing rather than
# asserting: it is the shape every release window produces (#253) and it
# landed NO scope at all before this change.
check "scope: a drills/*.md-only diff lands scope:drill" 0 "" \
  scope_of_is "$LABELER" drills/0.11.0.md scope:drill
check "scope: a test/cli.sh-only diff lands scope:cli" 0 "" \
  scope_of_is "$LABELER" test/cli.sh scope:cli
check "scope: a profiles/*-only diff lands scope:templates" 0 "" \
  scope_of_is "$LABELER" profiles/box-profile.yaml scope:templates
# ...and the change narrows nothing (#275 D1's rule and its test plan's
# must-pass): every attachment that stood before this diff still stands.
check "scope: bin/box still lands scope:cli" 0 "" \
  scope_of_is "$LABELER" bin/box scope:cli
check "scope: drill/ — the rehearsal machinery — still lands scope:drill" 0 "" \
  scope_of_is "$LABELER" drill/doctor.sh scope:drill
check "scope: seed/ lands scope:templates (#288)" 0 "" \
  scope_of_is "$LABELER" seed/user-data.yaml scope:templates
check "scope: install.sh still lands scope:installer" 0 "" \
  scope_of_is "$LABELER" install.sh scope:installer
check "scope: host/ still lands scope:host" 0 "" \
  scope_of_is "$LABELER" host/setup-host.sh scope:host
# Two scopes on one path is not a collision to fix: drill/multiuser.sh is
# globbed by both and always has been. Pinned so that a later narrowing of
# either glob has to argue with a check.
check "scope: host/grant-user.sh lands scope:tiers and scope:host" 0 "" \
  scope_of_is "$LABELER" host/grant-user.sh scope:host scope:tiers
check "scope: drill/multiuser.sh lands scope:tiers and scope:drill" 0 "" \
  scope_of_is "$LABELER" drill/multiuser.sh scope:drill scope:tiers
# A path no scope claims lands nothing, which is what makes the two reds below
# mean what they say rather than being satisfied by a matcher that matches
# everything.
check "scope: an unclaimed path lands no scope" 0 "" \
  scope_of_is "$LABELER" README.md

# --- and the two globs this diff moved are reds if they are reverted --------
sed 's#\["drill/\*\*", "drills/\*\*"\]#["drill/**"]#' "$LABELER" > "$SCOPEWORK/nodrills.yml"
check "scope: labeler.yml without drills/** leaves a drill record unlabelled" 1 \
  "lands []" scope_of_is "$SCOPEWORK/nodrills.yml" drills/0.11.0.md scope:drill
sed 's#\["bin/\*\*", "test/cli.sh"\]#["bin/**"]#' "$LABELER" > "$SCOPEWORK/nocli.yml"
check "scope: labeler.yml without test/cli.sh leaves a harness diff unlabelled" 1 \
  "lands []" scope_of_is "$SCOPEWORK/nocli.yml" test/cli.sh scope:cli

# ---------------------------------------------------------------------------
# The definitions' half of the same three cases. These are PINS ON THREE NAMED
# STRINGS and nothing more: they red if this diff's descriptions are reverted
# to the ones that disagreed with the map, and they say nothing at all about
# any scope row that moves next. The general comparison is the one D2 rules
# out — a glob against an English sentence — so what is written here is the
# repo's grep-the-load-bearing-line idiom, at the three lines this issue moved.
# ---------------------------------------------------------------------------
conf_desc() {   # conf_desc <labels.conf> <scope>
  awk -F'|' -v s="$2" '$1 == s { print $3 }' "$1"
}
doc_desc() {    # doc_desc <CONTRIBUTING.md> <scope>
  sed -n '/^## Scope labels$/,/^## /p' "$1" \
    | sed -n "s/^- \`$2\` — //p"
}
scope_definitions_name_their_surfaces() {   # [<labels.conf> [<CONTRIBUTING.md>]]
  ( set -u
    conf="${1:-$ROOT/.github/labels.conf}"; doc="${2:-$ROOT/CONTRIBUTING.md}"
    bad=0
    while IFS='|' read -r scope where needle; do
      [ -n "$scope" ] || continue
      case "$where" in
        conf) file="$conf"; have="$(conf_desc "$conf" "$scope")" ;;
        *)    file="$doc";  have="$(doc_desc "$doc" "$scope")"   ;;
      esac
      case "$have" in
        *"$needle"*) ;;
        *) echo "$file's $scope description does not name '$needle': [$have]"; bad=1 ;;
      esac
    done <<'ROWS'
scope:cli|conf|test/cli.sh
scope:cli|doc|test/cli.sh
scope:drill|conf|drills/
scope:drill|doc|drills/
scope:templates|conf|profiles/
scope:templates|doc|profile
ROWS
    exit "$bad" )
}
check "scope: both definitions of the three moved scopes name their surfaces" 0 "" \
  scope_definitions_name_their_surfaces
# Reverted in each file, one case per direction the issue's table named.
sed 's#^scope:cli|C5DEF5|.*$#scope:cli|C5DEF5|bin/box — the command surface#' \
  "$ROOT/.github/labels.conf" > "$SCOPEWORK/oldcli.conf"
check "scope: labels.conf saying scope:cli is bin/box alone reds" 1 "does not name 'test/cli.sh'" \
  scope_definitions_name_their_surfaces "$SCOPEWORK/oldcli.conf" "$ROOT/CONTRIBUTING.md"
# shellcheck disable=SC2016  # ditto — a markdown bullet, not a command substitution
sed 's#^- `scope:cli` — .*$#- `scope:cli` — `bin/box`, the command surface#' \
  "$ROOT/CONTRIBUTING.md" > "$SCOPEWORK/oldcli.md"
check "scope: ...and CONTRIBUTING.md saying it reds too — the other file" 1 "does not name 'test/cli.sh'" \
  scope_definitions_name_their_surfaces "$ROOT/.github/labels.conf" "$SCOPEWORK/oldcli.md"
sed 's#^scope:drill|C5DEF5|.*$#scope:drill|C5DEF5|drill/ — rehearsals, doctor, RUNS.md#' \
  "$ROOT/.github/labels.conf" > "$SCOPEWORK/olddrill.conf"
check "scope: labels.conf saying scope:drill is drill/ alone reds" 1 "does not name 'drills/'" \
  scope_definitions_name_their_surfaces "$SCOPEWORK/olddrill.conf" "$ROOT/CONTRIBUTING.md"
# shellcheck disable=SC2016  # ditto
sed 's#^- `scope:drill` — .*$#- `scope:drill` — rehearsals, doctor, and run evidence#' \
  "$ROOT/CONTRIBUTING.md" > "$SCOPEWORK/olddrill.md"
check "scope: ...and CONTRIBUTING.md leaving the two directories unnamed reds" 1 "does not name 'drills/'" \
  scope_definitions_name_their_surfaces "$ROOT/.github/labels.conf" "$SCOPEWORK/olddrill.md"
sed 's#^scope:templates|C5DEF5|.*$#scope:templates|C5DEF5|templates/ — the box seeds#' \
  "$ROOT/.github/labels.conf" > "$SCOPEWORK/oldtpl.conf"
check "scope: labels.conf omitting profiles/ from scope:templates reds" 1 "does not name 'profiles/'" \
  scope_definitions_name_their_surfaces "$SCOPEWORK/oldtpl.conf" "$ROOT/CONTRIBUTING.md"
# Every scope description still fits GitHub's 100-character cap, which is not
# decoration: the labels bootstrap aborted on the `operator` row at 106 on
# 2026-08-29, and this diff lengthens three of these six.
scope_descriptions_fit_githubs_cap() {   # [<labels.conf>]
  awk -F'|' '
    /^scope:/ && length($3) > 100 { printf "%s: %d chars\n", $1, length($3); bad = 1 }
    END { exit bad ? 1 : 0 }' "${1:-$ROOT/.github/labels.conf}"
}
check "scope: every description fits GitHub's 100-char cap" 0 "" \
  scope_descriptions_fit_githubs_cap
rm -rf "$SCOPEWORK"

# ---------------------------------------------------------------------------
# Disk space (#340): no more is promised than there is. Driven over a stub of
# Incus's own answers (DISK_STUB), with every change that box asks for in a log.
# ---------------------------------------------------------------------------
DK="$(mktemp -d)"; mkdir "$DK/bin"; cp "$DISK_DF" "$DK/bin/df"
cat > "$DK/bin/incus" <<'SHIM'
#!/usr/bin/env bash
[ ! -e "$DK/gave" ] || . "$DK/gave"   # what 'config device add' did
. "$DISK_STUB"
case "$*" in
  "--debug monitor "*) echo 'level=debug msg="Connected to the websocket: ws://unix.socket/1.0/events"'; exec sleep 30 ;;
  "project get-current") echo "${DISK_USER:-default}" | cut -d= -f1; exit ;;
  "project show default") printf 'config:\n  features.images: "true"\n  limits.disk.pool.gone: "5"\n  limits.disk.pool.p2: "42"\ndescription: ""\n'; exit ;;
  "project edit default") cat > "$DK/project"; exit "${DK_EDIT_RC:-0}" ;;
  "config get --expanded plain user.box") exit ;;
  "config get "*" user.box") echo 1; exit ;;
  "config device list "*) printf 'eth0\nroot\n'; exit ;;
  "config device get work data source") [ -n "${DK_ADD_HALF:-}" ]; exit ;;
  "config show old") exit 1 ;;
  "config show "*) printf 'devices:\n  root:\n    path: /\n    pool: default\n    type: disk\n'; exit ;;
  "profile device get box-profile root pool") echo default; exit ;;
  "list "*"-c s"*|"list "*"columns s"*) echo "${DISK_STATE:-RUNNING}" | tr a-z A-Z; exit ;;
  "list "*"-c n"*|"list "*"columns n"*) for b in ${DISK_BOXES:-}; do echo "${b%%=*}"; done; exit ;;
  "list "*"-c t"*|"list "*"columns t"*) echo CONTAINER; exit ;;
  "start "*) [ -z "${DK_GONE:-}" ] || ln -sfn two "$DK/run"
             [ -z "${DK_START_FAIL:-}" ] || { echo "Error: no" >&2; exit 1; } ;;
  "config device add"*) [ -z "${DK_ADD_FAIL:-}" ] || { echo "$*" >> "$DK/log"; echo "Error: no" >&2; exit 1; }
    left=""; for v in ${DISK_VOLS:-}; do [ "${v%%=*}" = "${7#pool=}/${8#source=}" ] || left+=" $v"; done
    printf 'DISK_VOLS=%q\n' "$left ${7#pool=}/${8#source=}=5=$4${DK_RACE:+,$DK_RACE}" > "$DK/gave" ;;
  "config "*" get "*|"config get "*|"list "*|"info "*|"storage show "*|"storage list"*|"profile show "*|"network show "*|"snapshot list"*|"exec "*) exit 0 ;;
esac
echo "$*" >> "$DK/log"
SHIM
cat > "$DK/bin/id" <<'SHIM'
#!/usr/bin/env bash
case "$*" in -nG*) echo "${DK_GROUPS:-users incus-admin}" ;; *) exec /usr/bin/id "$@" ;; esac
SHIM
chmod +x "$DK/bin/"*
dk() {   # dk [VAR=val ...] -- <box args...>
  local e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  rm -f "$DK/log" "$DK/project" "$DK/gave"; : > "$DK/log"
  env DK="$DK" PATH="$DK/bin:$PATH" DISK_POOLS="default=100=10" DISK_BOXES="work=20=4 web=30=2=2" "${e[@]+"${e[@]}"}" "$BOX" "$@" </dev/null 2>&1
}
dk_did() { cat "$DK/log"; }
dk_nothing() { [ ! -s "$DK/log" ] || { cat "$DK/log"; return 1; }; }
dk_line() { local l; l="$(grep -E "$1" <<<"$(shift; dk "$@")")" || return 1; tr -s ' ' <<<"$l"; }
dk_refuses() {   # dk_refuses <description> <exit> <what it says> [VAR=val ...] -- <box args...>: and changes nothing
  local d="$1" rc="$2" say="$3"; shift 3
  check "$d (#340)" "$rc" "$say" dk "$@"; check "$d: nothing was changed (#340)" 0 "" dk_nothing
}

# 100 total, 5 reserve, 50 promised to two boxes, 10 - 4 - 2 = 4 shared: 41 left.
check "disk: what can be promised (#340)" 0 "default 100.0 GiB 10.0 GiB 90.0 GiB 54.0 GiB 5.0 GiB 41.0 GiB" dk_line ^default -- disk
check "disk: the box with the most comes first (#340)" 0 "web root default running 2.0 GiB 30.0 GiB" dk_line ^web -- disk
check "disk: what no box has to itself has a line (#340)" 0 "(snapshots, images, shared) default 4.0 GiB 4.0 GiB" dk_line '^\(snap' -- disk
check "disk: the host's own file system (#340)" 0 "/ 500.0 GiB 100.0 GiB 400.0 GiB 50.0 GiB" dk_line '^/' -- disk
check "disk: a disk without a limit is said to be that (#340)" 0 "4.0 GiB no limit" dk_line ^work DISK_BOXES="work=-=4" -- disk
check "disk: ...and warned of (#340)" 0 "has 1 disk(s) without a limit" dk DISK_BOXES="work=-=4" -- disk
# A disk that nothing holds to its size (#356): web uses 45 of 30, so 100 - 5 - (20 + 45) - 1.
check "disk: one that uses more than its maximum counts with what it uses (#356)" 0 "default 100.0 GiB 50.0 GiB 50.0 GiB 66.0 GiB 5.0 GiB 29.0 GiB" dk_line ^default DISK_POOLS="default=100=50" DISK_BOXES="work=20=4 web=30=45" -- disk
check "disk: ...its maximum is shown as it is (#356)" 0 "45.0 GiB 30.0 GiB" dk_line ^web DISK_POOLS="default=100=50" DISK_BOXES="work=20=4 web=30=45" -- disk
check "disk: ...and it is named (#356)" 0 "warning: web uses 45.0 GiB, and its maximum is 30.0 GiB" dk DISK_POOLS="default=100=50" DISK_BOXES="work=20=4 web=30=45" -- disk
check "disk: ...not for a few blocks (#356)" 1 "" grep "its maximum is" <(dk DISK_BOXES="work=20=21" -- disk)
check "disk: ...a granted user gets nothing more after it (#356)" 1 "w asks for 1.0 GiB, and 0.0 GiB can still be promised" dk DK_GROUPS="users incus" DISK_USER="user-1500=40" DISK_POOLS="default=100=50" DISK_BOXES="web=30=45" -- new --name w --container --disk 1GiB
dk_big_wall() { dk DISK_POOLS="default=100=50" DISK_BOXES="work=20=4 web=30=45" -- snapshot work a >/dev/null; grep pool.default "$DK/project"; }
check "disk: ...Incus adds up maximums, so its limit is those and what is left (#356)" 0 '"80530636800"' dk_big_wall
check "disk: a grant counts in full before it is used (#340)" 0 "default 100.0 GiB 10.0 GiB 90.0 GiB 84.0 GiB 5.0 GiB 11.0 GiB" dk_line ^default DISK_GRANTS="user-1500=30" -- disk
check "disk: no more than is really free, whoever took it (#340)" 0 "default 100.0 GiB 60.0 GiB 40.0 GiB 60.0 GiB 5.0 GiB 35.0 GiB" dk_line ^default DISK_POOLS="default=100=60" DISK_BOXES= -- disk
check "disk: promised more than there is (#340)" 0 "PROBLEM: pool default has 40.0 GiB, and 54.0 GiB is promised" dk DISK_POOLS="default=40=10" -- disk
check "disk: an extra disk with nobody (#340)" 0 "(nobody) data default 0.0 GiB 7.0 GiB" dk_line nobody DISK_VOLS="default/data=7" -- disk
check "disk: a box with an extra disk has a line for both (#340)" 0 "work running 4.0 GiB 27.0 GiB" dk_line ^work DISK_VOLS="default/data=7=work" -- disk
check "disk: a volume that box did not make is said to be by hand (#340)" 0 "x (by hand)" dk DISK_VOLS="default/x=7==hand" -- disk
check "disk: a granted user sees their own, and not what is promised (#340)" 0 "default 100.0 GiB 10.0 GiB 90.0 GiB not visible to you 5.0 GiB 10.0 GiB" dk_line ^default DK_GROUPS=users DISK_USER="user-1500=30" DISK_BOXES="work=20=4" -- disk
dk_own() { ! dk_line ^p2 DK_GROUPS=users DISK_USER="user-1500=30" DISK_POOLS="default=100=10 p2=50=5" "$@" -- disk; }
check "disk: ...nor a pool that their grant does not name (#348)" 0 "" dk_own DISK_CONFIG=user-1500=restricted.storage-pools.access=default
check "disk: ...which is there without the list (#348)" 1 "" dk_own
check "disk: ...nor the host (#340)" 1 "" dk_line ^HOST DK_GROUPS=users DISK_USER="user-1500=30" -- disk
dk_json() { dk "$@" -- disk --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); p=d["pools"][0]; print(p.get("can_be_promised"), p.get("promised"), len(d["disks"]), *[w["level"] for w in d["warnings"]], p.get("away", ""))'; }
check "disk --json: bytes (#340)" 0 "44023414784 57982058496 2" dk_json
check "disk --json: is valid with a warning too, and null for what is not known (#340)" 0 "None 1 note" dk_json DK_GROUPS=users DISK_USER="user-1500=30" DISK_BOXES="work=20=4" DISK_POOLS="default=100=90"
# What a program gets of a pool that cannot be read (#351).
dk_away() { dk DISK_POOLS="default=100=10 p2=50=5" DISK_AWAY=p2 -- disk --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print([p for p in d["pools"] if "away" in p], [w["level"] for w in d["warnings"]], [p["pool"] for p in d["pools"] if "total" in p])'; }
check "disk --json: a pool without figures is there, with the reason (#351)" 0 "[{'pool': 'p2', 'away': 'is not available: Incus does not find its file or its disk'}] ['bad'] ['default']" dk_away
# shellcheck disable=SC2016  # expands in the child shell
check "disk --json: ...whatever Incus says of it (#351)" 0 'no "x" \y' bash -c 'eval "$(sed -n "/^disk_json() {/,/^}/p" "$1")"; disk_hosts() { :; }; disk_verdict() { :; }
  disk_facts="$2"; disk_json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"pools\"][0][\"away\"])"' _ "$BOX" $'away\tp2\tno "x" \\y'
mkdir -p "$DK/sys/u/qgroups"; echo default > "$DK/sys/u/label"; echo 1 > "$DK/sys/u/qgroups/inconsistent"
check "disk: where btrfs lost count nothing is made up (#340)" 0 "work root default running unknown 20.0 GiB" dk_line ^work BOX_BTRFS_SYS="$DK/sys" -- disk
check "disk: ...all of it counts as shared, the safe side (#340)" 0 "60.0 GiB 5.0 GiB 35.0 GiB" dk_line ^default BOX_BTRFS_SYS="$DK/sys" -- disk
check "disk: ...and that sizes do not hold then is said, with the way out (#340)" 0 "a container can write more than its size" dk BOX_BTRFS_SYS="$DK/sys" -- disk
check "disk: ...which is no alarm (#340)" 1 "" grep PROBLEM <(dk BOX_BTRFS_SYS="$DK/sys" DISK_POOLS="default=60=30" -- disk)
check "new: ...but a refusal, with the way out (#340)" 1 "sudo btrfs quota rescan -w" dk BOX_BTRFS_SYS="$DK/sys" DISK_POOLS="default=60=30" -- new --name w --container --disk 5GiB
check "info: has the disk of that box (#340)" 0 "web root default running 2.0 GiB 30.0 GiB" dk_line ^web -- info web
check "info: ...and no other's (#340)" 1 "" dk_line ^work -- info web

# --- the refusals ---
dk_refuses "new: more than is left" 1 "w asks for 50.0 GiB, and 41.0 GiB can still be promised. Nothing was made" -- new --name w --container --disk 50GiB
check "new: ...names who holds the most, and where to look (#340)" 1 "web: 30.0 GiB, work: 20.0 GiB" dk -- new --name w --container --disk 50GiB
check "new: a VM's state beside its disk counts (#340)" 1 "w asks for 41.5 GiB" dk BOX_FORCE_KVM=1 -- new --name w --vm --disk 41GiB
check "new: ...and what holds the most does nothing to the terminal (#332)" 1 "d2J (with nobody): 30.0 GiB" dk DISK_VOLS=$'default/d\302\2332J=30' -- new --name w --container --disk 50GiB
dk_refuses "new: something that is no size" 2 "not a size for a disk: '5XB'" -- new --name w --container --disk 5XB
dk_refuses "new: figures that cannot be read" 1 "does not say how much disk there is, so nothing was made" DISK_DEAD=1 -- new --name w --container --disk 5GiB
dk_refuses "new --from: a clone counts in full" 1 "w asks for 30.0 GiB, and 22.0 GiB can still be promised" DISK_POOLS="default=80=10" -- new --name w --from web/s1
dk_refuses "new --from: a snapshot counts with its own size (#350)" 1 "w asks for 50.0 GiB, and 22.0 GiB can still be promised" DISK_POOLS="default=80=10" DISK_OLD="web=50" -- new --name w --from web/s1
dk_old() { dk DISK_POOLS="default=80=10" DISK_OLD="web=5" -- new --name w --from web/s1; dk_did; }
check "new --from: ...also when that is less than the box has today (#350)" 0 "copy web/s1 w" dk_old

# A list of volumes that fails, and a pool that is not there (#350).
dk_fails() { rm -f "$DISK_STUB.n"; dk DISK_FAILS="$2" DISK_ERROR="$1" -- snapshot work a; echo "asked $(wc -l <"$DISK_STUB.n")"; grep "snapshot create" "$DK/log" || echo "none made"; }
check "disk: a list that fails while a box is deleted is asked for again (#350)" 0 "snapshot create work a" dk_fails "" 3
check "disk: ...ten times, and then the reason is said (#350)" 0 "pool 'default' gives no figures: Error: Failed to fetch instance" dk_fails "" 999
check "disk: ...and nothing is made (#350)" 0 "none made" dk_fails "" 999
check "disk: ...any other failure is not asked again (#350)" 0 "asked 1" dk_fails "disk on fire" 999
AWAY="is not available: Incus does not find its file or its disk"
dk_refuses "new: a pool that is not available" 1 "pool 'default' $AWAY" DISK_AWAY=default -- new --name w --container --disk 5GiB
dk_refuses "new --from: ...is the reason, and not that there is no such box" 1 "web is out of reach: pool 'default' $AWAY" DISK_AWAY=default -- new --name w --from web/s1
dk_refuses "snapshot: ..." 1 "pool 'default' $AWAY" DISK_AWAY=default -- snapshot work a
dk_refuses "disk give: ..." 1 "pool 'default' $AWAY" DISK_AWAY=default -- disk give work data --size 5GiB
dk_refuses "disk rm: ..." 1 "there is no disk 'data', but pool p2 $AWAY" DISK_AWAY=p2 DISK_POOLS="default=100 p2=50" DISK_VOLS="p2/data=7" -- disk rm data --force
check "disk: a pool that is not available is a problem (#350)" 0 "PROBLEM: pool default $AWAY" dk DISK_AWAY=default -- disk
check "disk: ...and has no figures, which would be the host's (#350)" 1 "" dk_line ^default DISK_AWAY=default -- disk
check "disk: ...the others have theirs (#350)" 0 "default 100.0 GiB" dk_line ^default DISK_AWAY=p2 DISK_POOLS="default=100=10 p2=50=5" -- disk
dk_wall() { dk "$@" -- snapshot work a >/dev/null; grep limits "$DK/project"; }
check "disk: Incus's limit on a pool without figures stays (#350)" 0 '  limits.disk.pool.p2: "42"' dk_wall DISK_AWAY=p2 DISK_POOLS="default=100=10 p2=50=5"
check "disk: ...and one on a pool that is gone does not (#350)" 1 "" grep -E "p2|gone" <(dk_wall DISK_POOLS="default=100=10")
# A command that holds the lock and does not go on. 'flock' says at once what it says in ten minutes.
sleep 300 & held=$!; kill -STOP "$held"; mkdir "$DK/held"
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/sh\necho "flock $1 $2" >>"$DK/flocks"\nexit 1\n' >"$DK/held/flock"; chmod +x "$DK/held/flock"
dk_held() { echo "$held" >"$BOX_DISK_LOCK"; dk PATH="$DK/held:$DK/bin:$PATH" -- new --name w --container --disk 5GiB; }
check "lock: a wait names who holds it (#350)" 1 "10 minutes at most: process $held, $(id -un) " dk_held
check "lock: ...and that it was stopped with ^Z (#350)" 1 "It is stopped (^Z)" dk_held
check "lock: ...and ends (#350)" 1 "it did not end in 10 minutes, so nothing was made: process $held" dk_held
check "lock: ...after ten minutes (#350)" 0 "flock -w 600" cat "$DK/flocks"
check "lock: ...with nothing made (#350)" 0 "" dk_nothing
kill -KILL "$held"; wait "$held" 2>/dev/null || true
dk -- snapshot work a >/dev/null
check "lock: the holder is the command itself (#350)" 1 "" grep -x "$held" "$BOX_DISK_LOCK"
dk_refuses "new --from: a source without a size" 1 "work has no size" DISK_BOXES="work=-=4" -- new --name w --from work
dk_art() {   # dk_art <snapshots>: an export of a box of 15GiB
  mkdir -p "$DK/art/backup"; { printf 'name: old\nbackend: btrfs\npool: default\nsnapshots:\n'; for n in $1; do echo "    - $n"; done
    printf 'optimized: false\ntype: container\nconfig:\n  container:\n    devices:\n      root:\n        path: /\n        size: 15GiB\n        type: disk\n'; } > "$DK/art/backup/index.yaml"
  tar -czf "$DK/art.tar.gz" -C "$DK/art" backup/index.yaml; }
dk_art ""
dk_refuses "import: more than is left, twice as Incus counts it" 1 "the file asks for 15.0 GiB, and Incus wants twice that free" DISK_POOLS="default=80=10" -- import "$DK/art.tar.gz" --container
dk_index() { dk_art ""; sed -i "$1" "$DK/art/backup/index.yaml"; tar -czf "$DK/art.tar.gz" -C "$DK/art" backup/index.yaml; }
for e in 's/^optimized: false/optimized: true/' '/^optimized:/d' 's/^optimized: false/&\noptimized: true/' 's/^optimized: false/&\n---\noptimized: true/'; do
  dk_index "$e"
  dk_refuses "import: a file in the pool's own form ($e)" 1 "without --optimized-storage" -- import "$DK/art.tar.gz" --container
done
dk_index '/size:/d'
dk_refuses "import: a file that gives its disk no size" 1 "does not say how large its disk may be" -- import "$DK/art.tar.gz" --container
dk_art ""
dk_refuses "import: a container has to be asked for" 1 "box import $DK/art.tar.gz --container" -- import "$DK/art.tar.gz"
dk_index 's/^type: container/type: virtual-machine/'
dk_refuses "import: ...and a VM does not become one" 2 "holds a VM, and stays one" -- import "$DK/art.tar.gz" --container
dk_art "pristine a"
dk_refuses "import: with its snapshots" 1 "each of its 2 snapshot(s) can hold as much, 45.0 GiB together" -- import "$DK/art.tar.gz" --container
dk_refuses "snapshot: what it keeps, and what the box can write anew" 1 "a snapshot keeps all that work has now, 15.0 GiB" DISK_POOLS="default=60=20" DISK_BOXES="work=20=15 web=20" -- snapshot work a
check "snapshot: one that fits is made (#340)" 0 "snapshot create work a" bash -c "$(declare -f dk dk_did); DK='$DK' BOX='$BOX'; dk -- snapshot work a >/dev/null; dk_did"
check "snapshot: ...with Incus's own limit set before (#340)" 0 'limits.disk.pool.default: "93415538688"' cat "$DK/project"
check "snapshot: ...and a limit on a pool that is gone dropped (#340)" 1 "" grep -q pool.gone "$DK/project"
check "snapshot: an extra disk is said not to be in it (#340)" 0 "this one is without: data" dk DISK_VOLS="default/data=7=work" -- snapshot work a
dk_refuses "restore: a snapshot from before an extra disk" 1 "work has the extra disks: data. In 's1' it had: none" DISK_VOLS="default/data=7=work" -- restore work s1 --force
dk_refuses "restore: a snapshot with a disk that the box gave away" 1 "work has the extra disks: none. In 's1' it had: data" DISK_SNAP=default/data -- restore work s1 --force
dk_refuses "restore: ...also when its label has a '#'" 1 "In 's1#2' it had: data" DISK_SNAP=default/data -- restore work 's1#2' --force
dk_refuses "restore: a snapshot that cannot be read is not taken for one without disks" 1 "work was not restored" DISK_MUTE=1 -- restore work s1 --force
dk_refuses "new --from: ...nor for a clone" 1 "it is not known which extra disks work/s1 has" DISK_MUTE=1 -- new --name w --from work/s1
dk_refuses "new --from: an instance that is no box" 1 "no such box: plain" DISK_BOXES="work=20 plain=20" -- new --name w --from plain
in_url_of() { (. "$ROOT/host/disk.sh"; in_url "$1"); }
check "a label goes into an API path as a URL has it (#356)" 0 "v1%232%25a%2Fb%C3%A9_~.-" in_url_of 'v1#2%a/bé_~.-'
# shellcheck disable=SC2016  # the text that is looked for
check "...no name or label is put there as it is (#356)" 1 "" grep -nE '(query|disk_get|at=|json=).*/1\.0/(instances|storage-pools|projects)/\$[^(]' "$ROOT/bin/box" "$ROOT/host/disk.sh" "$ROOT/host/gpu.sh"
check "restore: with the same extra disks it goes through (#340)" 0 "restored work to s1" dk DISK_VOLS="default/data=7=work" DISK_SNAP=default/data -- restore work s1 --force --no-wait
dk_refuses "export: a box with an extra disk" 1 "First: box disk take data" DISK_STATE=Stopped DISK_VOLS="default/data=7=work" -- export work "$DK/x.tar.gz"
check "rm: names the extra disks that are left (#340)" 0 "with nobody now, and keep their data: data" dk DISK_VOLS="default/data=7=work" -- rm work --force

# --- the warning ---
check "warning: from 85% on (#340)" 0 "box: warning: pool default is getting full: 85.0 GiB of 100.0 GiB used" dk DISK_STATE=Stopped DISK_POOLS="default=100=85" DISK_BOXES="work=20=20 web=30=60" -- start work --no-wait
check "warning: ...the command has done its work (#340)" 0 "start work" dk_did
no_warning() { ! grep "warning" <<<"$(dk "$@")"; }
check "warning: not below (#340)" 0 "" no_warning DISK_POOLS="default=100=84" DISK_BOXES="work=20=20 web=30=60" -- start work --no-wait
dk_no_hint() {
  local o rc=0
  sed "s|^INCUS_RUN=.*|INCUS_RUN=$DK/run|; s|^\\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$DK/gone"; chmod +x "$DK/gone"; ln -sfn one "$DK/run"
  o="$(BOX="$DK/gone" dk DISK_STATE=Stopped DISK_BOXES="work=20=20" DK_START_FAIL=1 DK_GONE=1 -- start work --no-wait)" || rc=$?
  echo "$rc $o"; [ "$rc" -eq 1 ] && [[ "$o" != *"may be full"* ]]
}
check "start: a container that is full does not start, and box says why (#340)" 1 "the disk of work may be full" dk DISK_STATE=Stopped DISK_BOXES="work=20=20" DK_START_FAIL=1 -- start work --no-wait
check "start: ...but not when it was Incus that went away (#349)" 0 "Error: no" dk_no_hint
# shellcheck disable=SC2016  # bin/box's
sed 's/rest=$((30 - /rest=$((1 - /; '"s|^\. .\$root/host/disk.sh.|. $ROOT/host/disk.sh|" "$BOX" > "$DK/box"; chmod +x "$DK/box"
dk_error() { BOX="$DK/box" dk DISK_POOLS="default=100=85" DISK_BOXES="work=20=20 web=30=60" DISK_STATE="ERROR,1," -- start work; }
check "warning: also when the start ends in state ERROR, as a full pool makes it (#340)" 4 "warning: pool default is getting full" dk_error
check "start: ...with the way out, which names box disk (#339, #340)" 4 "what holds it: box disk" dk_error
check "warning: 'box disk' has the same words (#340)" 0 "box: warning: pool default is getting full: 85.0 GiB of 100.0 GiB used" dk DISK_POOLS="default=100=85" DISK_BOXES="work=20=20 web=30=60" -- disk
check "warning: a host that has what setup-host leaves it (#340)" 0 "" no_warning FAKE_HOST="100 20" -- start work --no-wait
check "warning: a host with less than half of that (#340)" 0 "the host is getting full: 9.0 GiB free of 100.0 GiB" dk FAKE_HOST="100 9" -- start work --no-wait
check "warning: ...is no business of a granted user (#340)" 0 "" no_warning DK_GROUPS=users DISK_USER="user-1500=30" FAKE_HOST="100 9" -- start work --no-wait
check "warning: figures that cannot be read stop nothing (#340)" 0 "" no_warning DISK_DEAD=1 -- start work --no-wait

check "incus: a new size is judged by what is free now (#340)" 0 "config device set work root size=60GiB" dk -- incus work -- config device set {} root size=60GiB
check "incus: ...so Incus's limit is set before (#340)" 0 'limits.disk.pool.default: "97710505984"' cat "$DK/project"

# --- extra disks ---
dk_refuses "disk give: a new one needs a size" 2 "say how large: box disk give work data --size 100GiB" -- disk give work data
dk_refuses "disk give: two pools and none named" 1 "there is more than one pool" DISK_POOLS="default=100 fast=50" -- disk give work data --size 5GiB
check "disk give: ...lists them with what is left (#340)" 1 "fast   46.5 GiB can be promised" dk DISK_POOLS="default=100 fast=50" -- disk give work data --size 5GiB
dk_refuses "disk give: a pool that is not there" 1 "there is no pool 'nope'" -- disk give work data --size 5GiB --pool nope
dk_refuses "disk give: more than is left" 1 "data asks for 42.0 GiB, and 41.0 GiB can still be promised" -- disk give work data --size 42GiB
dk_refuses "disk give: a device that every box has" 2 "is a device that every box has" -- disk give work eth0 --size 5GiB
dk_refuses "disk give: a name for no disk" 2 "not a name for a disk" -- disk give work 'A/b' --size 5GiB
dk_refuses "disk give: a volume that box did not make" 1 "box did not make the disk 'x'" DISK_VOLS="default/x=7==hand" -- disk give work x
dk_refuses "disk give: a VM's disk to a container" 1 "data is a disk for a VM, and work is a container" DISK_VM=1 DISK_VOLS="default/data=7" -- disk give work data
dk_refuses "disk give: --size for one that is there" 1 "--size is for a new one" DISK_VOLS="default/data=7" -- disk give work data --size 9GiB
dk_refuses "disk give: another box has it, and runs" 1 "web has data and is running; nothing was changed" DISK_VOLS="default/data=7=web" -- disk give work data
check "disk give: a new one, marked as box's, at its own path (#340)" 0 "work has the disk data, at /mnt/data" dk -- disk give work data --size 5GiB
check "disk give: ...made with its size (#340)" 0 "storage volume create default data --type=filesystem size=5368709120 user.box.disk=1" dk_did
check "disk give: ...and given (#340)" 0 "config device add work data disk pool=default source=data path=/mnt/data" dk_did
check "disk give: one that Incus does not attach is said so (#340)" 1 "The new disk was deleted again" dk DK_ADD_FAIL=1 -- disk give work data --size 5GiB
check "disk give: ...and it was (#340)" 0 "storage volume delete default data" dk_did
check "disk give: ...or that it is on record all the same (#340)" 1 "work has it on record: box disk take data" dk DK_ADD_FAIL=1 DK_ADD_HALF=1 -- disk give work data --size 5GiB
check "disk give: ...then it stays (#340)" 1 "" grep "volume delete" "$DK/log"
check "disk give --restart: from the box that has it (#340)" 0 "work has the disk data" dk DISK_VOLS="default/data=7=web" -- disk give work data --restart
# shellcheck disable=SC2016  # $1 expands in the child shell
check "disk give --restart: ...stopped, without it, started, then given (#340)" 0 "stop web --timeout 300 config device remove web data start web config device add work data disk pool=default source=data path=/mnt/data" bash -c 'paste -sd" " "$1"' _ "$DK/log"
check "disk give: from a box that is stopped, without --restart (#340)" 0 "work has the disk data" dk DISK_STATE=Stopped DISK_VOLS="default/data=7=web" -- disk give work data
check "disk give: another gives it at the same time: taken off again (#356)" 1 "so work does not get it" dk DK_RACE=web DISK_VOLS="default/data=7" -- disk give work data
check "disk give: ...off this box alone (#356)" 0 "config device remove work data" dk_did
dk_locked() { dk PATH="$DK/held:$DK/bin:$PATH" "$@"; cat "$DK/log"; }
for c in "disk give work data" "disk take data" "incus work -- config device set {} root size=30GiB"; do
  # shellcheck disable=SC2086  # words of a command line
  check "lock: '${c%% --*}' waits for it (#356)" 0 "nothing was made" dk_locked DISK_STATE=Stopped DISK_VOLS="default/data=7=web" -- $c
  # shellcheck disable=SC2086
  check "lock: ...and does nothing without it (#356)" 0 "" dk_nothing
done
dk_refuses "disk take: from a running box" 1 "box disk take data --restart" DISK_VOLS="default/data=7=web" -- disk take data
check "disk take: from a stopped one (#340)" 0 "keeps its data" dk DISK_STATE=Stopped DISK_VOLS="default/data=7=web" -- disk take data
check "disk take: ...is one call (#340)" 0 "config device remove web data" dk_did
dk_refuses "disk rm: one that a box has" 1 "web has data. Nothing was deleted" DISK_VOLS="default/data=7=web" -- disk rm data --force
dk_refuses "disk rm: asks first" 2 "without --force" DISK_VOLS="default/data=7" -- disk rm data
dk_refuses "disk rm: one that is not there" 1 "there is no disk 'data'" -- disk rm data --force
check "disk rm: with nobody (#340)" 0 "deleted the disk data" dk DISK_VOLS="default/data=7" -- disk rm data --force
check "disk rm: ...is one call (#340)" 0 "storage volume delete default data" dk_did
for a in "disk frob" "disk give work" "disk --size 5GiB" "disk rm x --restart" "disk take x --force" "disk take x --json" "list --pool x" "start work --restart"; do
  # shellcheck disable=SC2086  # words of a command line
  dk_refuses "box $a is a usage error" 2 "" -- $a
done

# --- host/disk.sh: the pool's file ---
# shellcheck disable=SC2016  # expands in the stubs
pool_file() {   # pool_file <function> <size and blocks of the file> <size and free of the host>
  printf '#!/bin/sh\ncase "$*" in "storage get p source") echo "$BOX_INCUS_DISKS/p.img" ;; "storage get p btrfs.mount_options") echo "${MOUNT:-user_subvol_rm_allowed,nodiscard}" ;; *) echo "incus $*" ;; esac\n' > "$DK/bin2/incus"
  root_cmds "$DK/bin2" stat find fallocate btrfs
  printf '#!/bin/sh\ncase "$1" in stat) [ "$4" = %%s ] && echo "${FILE%%%% *}" || echo "$FILE" ;; find) echo "$FILE" ;; *) echo "$*" ;; esac\n' > "$DK/bin2/root"
  chmod +x "$DK/bin2/"*
  FILE="$2" FAKE_HOST="$3" PATH="$DK/bin2:$DK/bin:$PATH" bash -c 'set -euo pipefail; . "$1"; "$2" p' _ "$ROOT/host/disk.sh" "$1"
}
mkdir "$DK/bin2"
check "pool: the file is reserved in full (#340)" 0 "fallocate -l 53687091200 /nonexistent/disks/p.img" pool_file pool_reserve "53687091200 0" "500 400"
no_fallocate() { ! grep fallocate <<<"$(pool_file "$@" 2>&1)"; }
check "pool: not where the host would lose its reserve (#340)" 1 "needs 50.0 GiB more on the host, which can give 30.0 GiB" pool_file pool_reserve "53687091200 0" "500 80"
check "pool: ...and df is asked before, so nothing was filled (#340)" 0 "" no_fallocate pool_reserve "53687091200 0" "500 80"
check "pool: what Incus wrote since the size was chosen does not stop it (#340)" 0 "fallocate -l 53687091200" pool_file pool_reserve "53687091200 0" "500 99"
check "pool: nothing to do for one that is (#340)" 0 "" no_fallocate pool_reserve "53687091200 104857600" "500 10"
check "pool: a mount that would give the space back is changed (#340)" 0 "incus storage set p btrfs.mount_options=user_subvol_rm_allowed,nodiscard" env MOUNT=user_subvol_rm_allowed bash -c "$(declare -f pool_file); DK='$DK' ROOT='$ROOT'; pool_file pool_reserve '53687091200 104857600' '500 400'"

rm -rf "$DK"

# ---------------------------------------------------------------------------
# One pin, everywhere this repository writes it (#219). ceremony's docs-sync
# reads the ref from the single `uses:` line in release.yml and verifies
# `.ceremony/` against that one line. Nothing reads the other eleven callers,
# the prose comment beside sha-pinned, or the two documents that state the pin
# in words — and sha-pinned is not the backstop it looks like, because
# references owned by this repository's own owner are exempt from it by design
# (that exemption is written out at ci.yml's comment). So a bump that moves
# eleven callers of twelve is green on every check this repo runs, and the
# twelfth goes on invoking an older guard until somebody reads the file.
#
# Driven through a root argument rather than against this tree alone, because
# "they all agree today" is exactly what a mixed pin also looks like from the
# side that moved. The fixtures below break the agreement at each KIND of site
# and require a red, and three more require a red for an extraction that reads
# nothing — a comparison over an empty set of sites passes trivially, and would
# pass just as well for a renamed workflow directory or a deleted sentence.
#
# `changelog.d/` is deliberately not a site. A fragment is the published prose
# for what its own issue did: changelog.d/168.md says governance moved to a
# ceremony pinned at 0.7.4, and under #168 it did. Rewriting it to match the
# current pin would make it misreport the issue it is named for.
# ---------------------------------------------------------------------------
PINWORK="$(mktemp -d)"

# The pin itself, read exactly as docs-sync reads it: a real `uses:` key on the
# release caller. A commented-out one does not count, which is why the shape is
# anchored rather than grepped loose.
ceremony_pin() {   # ceremony_pin <release.yml>
  grep -E '^[[:space:]]*(-[[:space:]]*)?uses:[[:space:]]*heavy-duty/ceremony/\.github/workflows/release\.yml@' "$1" \
    | sed -E 's/^.*@//; s/[[:space:]#].*$//'
}

# The pin is written three ways, so there are three extractors, each emitting
# "file:line ref". Splitting them is what lets each one's empty result be its
# own red below: one combined extractor that reads two shapes and misses the
# third still returns a non-empty set.
#
#   1. `@<ref>` — every `uses:` line, and the comment beside sha-pinned that
#      names the pin in prose to explain the owner exemption.
sites_at_ref() {   # sites_at_ref <file>...
  grep -nHoE 'heavy-duty/ceremony[A-Za-z0-9./_-]*@[A-Za-z0-9._-]+' "$@" \
    | sed -E 's/^(.*):([0-9]+):.*@([A-Za-z0-9._-]+)$/\1:\2 \3/'
}
#   2. a /blob/ or /tree/ URL into the pinned tree — CONTRIBUTING.md's link to
#      ceremony's README, drills/README.md's link to the drill-recorded action.
#      These are the sites that keep resolving after a bump and quietly show a
#      reader the old file, which is worse than a broken link.
sites_url_ref() {   # sites_url_ref <file>...
  grep -nHoE 'heavy-duty/ceremony/(blob|tree)/[A-Za-z0-9._-]+/' "$@" \
    | sed -E 's#^(.*):([0-9]+):.*/(blob|tree)/([A-Za-z0-9._-]+)/$#\1:\2 \4#'
}
#   3. the sentence in CONTRIBUTING.md that states the pin in words. Matched on
#      its own wording, so rephrasing the sentence reds as a site that reads
#      nothing rather than silently leaving the number unchecked.
sites_prose_ref() {   # sites_prose_ref <file>...
  # shellcheck disable=SC2016  # the backticks are markdown in the file being read
  grep -nHoE 'pins the shared machinery and doctrine at `[A-Za-z0-9._-]+`' "$@" \
    | sed -E 's/^(.*):([0-9]+):.*`([A-Za-z0-9._-]+)`$/\1:\2 \3/'
}

# ceremony_pin_is_one_pin [<root>] [<expected uses: count>] — this tree by
# default. Names every site that disagrees with its file and line, so the
# message says where the stale pin is rather than that a comparison failed.
#
# The count is asserted and not inferred. Twelve is this repository's callers
# as of #219; a thirteenth is a deliberate edit to this number, and that is the
# point — without it, an added caller could ship at any ref at all as long as
# the twelve already here agreed with each other.
ceremony_pin_is_one_pin() {
  ( set -u
    root="${1:-$ROOT}"; want_uses="${2:-12}"
    rel="$root/.github/workflows/release.yml"
    [ -f "$rel" ] || { echo "no $rel — the one pin lives there"; exit 1; }
    pins="$(ceremony_pin "$rel")"
    n_pins="$(printf '%s\n' "$pins" | awk 'NF { n++ } END { print n + 0 }')"
    [ "$n_pins" -eq 1 ] || {
      echo "expected exactly one ceremony pin line in $rel, read $n_pins —"
      echo "  docs-sync never guesses a ref and neither does this check"
      exit 1
    }
    pin="$pins"

    files=()
    for f in "$root"/.github/workflows/*.yml "$root/CONTRIBUTING.md" "$root/drills/README.md"; do
      [ -f "$f" ] && files+=("$f")
    done
    [ "${#files[@]}" -gt 0 ] || { echo "no pin-carrying files found under $root"; exit 1; }

    at="$(sites_at_ref "${files[@]}")"
    url="$(sites_url_ref "${files[@]}")"
    prose="$(sites_prose_ref "${files[@]}")"
    [ -n "$at" ]    || { echo "no 'heavy-duty/ceremony...@<ref>' sites read under $root"; exit 1; }
    [ -n "$url" ]   || { echo "no ceremony /blob/ or /tree/ URL sites read under $root"; exit 1; }
    [ -n "$prose" ] || { echo "no prose pin sentence read under $root's CONTRIBUTING.md"; exit 1; }

    uses="$(grep -hE '^[[:space:]]*(-[[:space:]]*)?uses:[[:space:]]*heavy-duty/ceremony' \
      "${files[@]}" | awk 'END { print NR + 0 }')"
    [ "$uses" -eq "$want_uses" ] || {
      echo "expected $want_uses ceremony 'uses:' references under $root, found $uses —"
      echo "  a caller added or removed is a deliberate edit to that number"
      exit 1
    }

    stale="$(printf '%s\n%s\n%s\n' "$at" "$url" "$prose" \
      | awk -v p="$pin" 'NF && $2 != p { print "  " $1 " reads " $2 }')"
    [ -z "$stale" ] || {
      echo "the ceremony pin is mixed: $rel pins $pin, and"
      printf '%s\n' "$stale"
      exit 1
    }
    exit 0 )
}
check "pin: every ceremony reference in the tree reads the one pin" 0 "" ceremony_pin_is_one_pin
# The count, asserted from the other side too: the check is not passing because
# it read nothing and compared nothing.
check "pin: ...and there are twelve of them, counted not assumed" 1 "found 12" \
  ceremony_pin_is_one_pin "$ROOT" 11

# --- and it fails, at every kind of site ------------------------------------
# A tree of copies, broken one way at a time. Each fixture is one reference
# left behind at the previous pin — the exact shape of the bump that moves
# eleven of twelve.
mkpintree() {   # mkpintree <name> — a copy of every pin-carrying file
  local d="$PINWORK/$1"
  mkdir -p "$d/.github/workflows" "$d/drills"
  cp "$ROOT"/.github/workflows/*.yml "$d/.github/workflows/"
  cp "$ROOT/CONTRIBUTING.md" "$d/"
  cp "$ROOT/drills/README.md" "$d/drills/"
  printf '%s\n' "$d"
}

previous_pin=0.7.6

# only_line <file> <fixed-string> — the single line number it sits on, for the
# two checks below that assert the message names a file AND a line. The number
# is READ off the fixture and never written here: which line ci.yml puts a
# reference on is a coordinate, and a coordinate written into a check is a
# measurement that the next correct edit above it invalidates. These two read
# `157` and `150` until #224 added the guard block's comment and moved both,
# breaking a check whose subject that edit did not touch. A non-unique match
# reds rather than silently weakening the assertion to a bare `ci.yml:`.
only_line() {
  local hits n
  hits="$(grep -nF -e "$2" "$1" | cut -d: -f1)"
  n="$(printf '%s\n' "$hits" | grep -c .)"
  if [ "$n" -ne 1 ]; then
    echo "fixture: '$2' is on $n lines of $1, wanted exactly 1" >&2
    printf 'NO-UNIQUE-LINE'
    return 1
  fi
  printf '%s' "$hits"
}

MIXED="$(mkpintree mixed)"
sed -i "s|actions/sha-pinned@0\\.7\\.7|actions/sha-pinned@$previous_pin|" "$MIXED/.github/workflows/ci.yml"
check "pin: one caller left at the old ref reds" 1 "reads $previous_pin" ceremony_pin_is_one_pin "$MIXED"
check "pin: ...naming the file and line it is on" 1 \
  "ci.yml:$(only_line "$MIXED/.github/workflows/ci.yml" "actions/sha-pinned@$previous_pin")" \
  ceremony_pin_is_one_pin "$MIXED"

# The comment beside sha-pinned. It is the one site that names the pin in prose
# inside a workflow, and no guard reads a comment — so if this fixture passed,
# the file explaining the owner exemption would go on citing the ref the
# exemption no longer applies to.
STALECOMMENT="$(mkpintree stalecomment)"
sed -i "s|# heavy-duty/ceremony@0\\.7\\.7|# heavy-duty/ceremony@$previous_pin|" "$STALECOMMENT/.github/workflows/ci.yml"
check "pin: the prose comment left behind reds" 1 \
  "ci.yml:$(only_line "$STALECOMMENT/.github/workflows/ci.yml" "# heavy-duty/ceremony@$previous_pin")" \
  ceremony_pin_is_one_pin "$STALECOMMENT"

# The sentence a contributor reads to learn what this repo is governed by.
STALEDOC="$(mkpintree staledoc)"
# shellcheck disable=SC2016  # the backticks are markdown in the file being edited
sed -i 's|doctrine at `0\.7\.7`|doctrine at `0.7.6`|' "$STALEDOC/CONTRIBUTING.md"
check "pin: CONTRIBUTING.md's stated pin left behind reds" 1 "CONTRIBUTING.md" \
  ceremony_pin_is_one_pin "$STALEDOC"

# A URL into the old tree still resolves, so this is the failure with no
# symptom at all: the link works and shows the reader the wrong file.
STALELINK="$(mkpintree stalelink)"
sed -i 's|ceremony/tree/0\.7\.7/actions|ceremony/tree/0.7.6/actions|' "$STALELINK/drills/README.md"
check "pin: a /tree/ link into the old ref reds" 1 "drills/README.md" \
  ceremony_pin_is_one_pin "$STALELINK"
STALEBLOB="$(mkpintree staleblob)"
sed -i 's|ceremony/blob/0\.7\.7/README|ceremony/blob/0.7.6/README|' "$STALEBLOB/CONTRIBUTING.md"
check "pin: a /blob/ link into the old ref reds — the other URL shape" 1 "reads 0.7.6" \
  ceremony_pin_is_one_pin "$STALEBLOB"

# A thirteenth caller, at the right ref. Every site agrees, so only the count
# catches it — which is what the count is for.
THIRTEEN="$(mkpintree thirteen)"
sed -i 's|\(^ *\)uses: heavy-duty/ceremony/actions/sha-pinned@0\.7\.7|&\n\1uses: heavy-duty/ceremony/actions/nonesuch@0.7.7|' \
  "$THIRTEEN/.github/workflows/ci.yml"
check "pin: a thirteenth caller at the right ref still reds" 1 "found 13" \
  ceremony_pin_is_one_pin "$THIRTEEN"

# --- an extraction that reads nothing is a failure, not an agreement --------
# Three shapes, three ways to read nothing. Each has to be its own red, or the
# guard quietly narrows to the sites that happen to survive an edit.
NOPIN="$(mkpintree nopin)"
sed -i 's|^\( *\)uses: heavy-duty/ceremony/\.github/workflows/release\.yml@|\1# uses: heavy-duty/ceremony/.github/workflows/release.yml@|' \
  "$NOPIN/.github/workflows/release.yml"
check "pin: a commented-out release pin is a red, not a ref" 1 "exactly one ceremony pin line" \
  ceremony_pin_is_one_pin "$NOPIN"

NOPROSE="$(mkpintree noprose)"
sed -i 's|^Box pins the shared machinery and doctrine at .*|Box follows the shared machinery and doctrine.|' \
  "$NOPROSE/CONTRIBUTING.md"
check "pin: a rephrased CONTRIBUTING.md sentence is a red, not a pass" 1 "no prose pin sentence" \
  ceremony_pin_is_one_pin "$NOPROSE"

NOURL="$(mkpintree nourl)"
sed -i 's|https://github.com/heavy-duty/ceremony/blob/[A-Za-z0-9._-]*/README.md|https://github.com/heavy-duty/ceremony|' \
  "$NOURL/CONTRIBUTING.md"
sed -i 's|https://github.com/heavy-duty/ceremony/tree/[A-Za-z0-9._-]*/actions/drill-recorded|https://github.com/heavy-duty/ceremony|' \
  "$NOURL/drills/README.md"
check "pin: no versioned URL left anywhere is a red as well" 1 "no ceremony /blob/ or /tree/ URL sites" \
  ceremony_pin_is_one_pin "$NOURL"
rm -rf "$PINWORK"

# ---------------------------------------------------------------------------
# box gpu, driven on a host that is made of files: sysfs, the modules, Incus and
# its boxes. Nothing here can reach the real one: the tree under test is a copy
# whose scripts end without a fake host, and each command that changes a host is
# a stub, which acts on the files as the kernel, systemd and Incus do. A driver
# unbound while it is live, and a card started in two boxes, go to $GH/crimes.
# ---------------------------------------------------------------------------
GW="$(mktemp -d)"; GT="$GW/tree"; GB="$GW/bin"; GH="$GW/host"
mkdir -p "$GT/bin" "$GB"
cp "$ROOT/VERSION" "$GT/"; cp -r "$ROOT/host" "$ROOT/drill" "$GT/"
# shellcheck disable=SC2016  # the scripts' own text
for f in bin/box host/gpu.sh host/teardown-host.sh drill/doctor.sh; do
  sed 's|${BOX_GPU_ROOT:-}|${BOX_GPU_ROOT:?no fake host}|g' "$ROOT/$f" > "$GT/$f"
done
chmod +x "$GT/bin/box"
cat > "$GB/lib" <<'SHIM'
# What every stub knows: the kernel's side of the fake host.
set -u
R="$BOX_GPU_ROOT"; pci="$R/sys/bus/pci"; vt="$R/sys/class/vtconsole"
driver() { local l; l="$(readlink "$pci/devices/$1/driver")" && echo "${l##*/}"; }
bind_to() {   # a driver and the nodes that it makes; none with ''
  local d="$pci/devices/$1"
  rm -rf "$d/driver" "$d/sound" "$d/drm"
  [ -n "$2" ] || return 0
  mkdir -p "$pci/drivers/$2"; ln -s "$pci/drivers/$2" "$d/driver"
  case "$2 $1" in
    snd_hda_intel*)
      mkdir -p "$pci/drivers/$2/module" "$d/sound/card1/controlC1"; [ -e "$pci/drivers/$2/module/refcnt" ] || echo 0 > "$pci/drivers/$2/module/refcnt"
      echo 116:7 > "$d/sound/card1/controlC1/dev" ;;
    nvidia*08:00.0) mkdir -p "$d/drm/card0"; echo 226:0 > "$d/drm/card0/dev" ;;
    nvidia*) mkdir -p "$d/drm/card1"; echo 226:1 > "$d/drm/card1/dev" ;;
  esac
}
probe() {
  local a="$1" o; o="$(cat "$pci/devices/$a/driver_override")"
  [ ! -e "$pci/devices/$a/driver" ] || return 0
  if [ "$o" = vfio-pci ]; then [ ! -d "$R/sys/module/vfio_pci" ] || [ -n "${FAKE_NO_VFIO:-}" ] || bind_to "$a" vfio-pci
  elif [ "$o" = "(null)" ]; then
    case "$(cat "$pci/devices/$a/vendor") $(cat "$pci/devices/$a/class")" in
      "0x10de 0x0403"*) bind_to "$a" snd_hda_intel ;;
      "0x10de 0x03"*) if [ -n "${FAKE_IDS:-}" ]; then bind_to "$a" vfio-pci; elif [ -d "$R/sys/module/nvidia" ]; then bind_to "$a" nvidia; fi ;;
    esac
  fi
}
nvidias() { grep -l '^0x0300' "$pci"/devices/*/class | sed 's|/class$||; s|.*/||' | while read -r a; do [ "$(cat "$pci/devices/$a/vendor")" != 0x10de ] || echo "$a"; done; }
# Every change of the host is a step. FAKE_CUT="<n> <signal>" cuts the n-th off
# right after it, for the whole process group: KILL as a power cut, INT as ^C.
step() {
  local n
  echo x >> "$R/steps"; n="$(grep -c x "$R/steps")"
  [ "$n" != "${FAKE_CUT%% *}" ] || { : > "$R/was-cut"; kill -s "${FAKE_CUT##* }" 0; sleep 5; }
}
FAKE_CUT="${FAKE_CUT:-none}"
SHIM
cat > "$GB/kernel" <<'SHIM'
#!/usr/bin/env bash
# rmmod, modprobe, systemctl, lspci, stat, and tee as the way every write into sysfs goes.
. "${0%/*}/lib"; me="${0##*/}"
case "$me" in lspci|tee|stat|chgrp) ;; *) echo "$me $*" >> "$R/log" ;; esac
case "$me" in
  tee)
    v="$(cat)"; echo "${1#"$R"} <- $v" >> "$R/log"
    case "$1" in
      */driver_override) echo "${v:-(null)}" > "$1" ;;
      */drivers_probe) probe "$v" ;;
      */vfio-pci/unbind) bind_to "$v" "" ;;
      */vtconsole/*/bind) echo "$v" > "$1" ;;
      */unbind) echo "live unbind of $v from $(driver "$v")" >> "$R/crimes" ;;
      *) echo "a write to $1" >> "$R/crimes" ;;
    esac; step ;;
  rmmod)
    [ "${FAKE_BUSY:-}" != "$1" ] || { echo "rmmod: ERROR: Module $1 is in use" >&2; exit 1; }
    # The text console, where the driver draws it, holds that.
    if [ "$1" = nvidia_drm ] && [ -e "$R/fbdev" ]; then
      [ "$(cat "$vt/vtcon1/bind")" = 0 ] || { echo "rmmod: ERROR: Module $1 is in use" >&2; exit 1; }
      rm -r "$vt/vtcon1"
    fi
    rmdir "$R/sys/module/$1"
    case "$1" in nvidia|nouveau) for a in $(nvidias); do [ "$(driver "$a")" != "$1" ] || bind_to "$a" ""; done ;; esac
    # Something loads the driver again at once, as udev or nvidia-smi would.
    [ "$1" != nvidia ] || [ -z "${FAKE_RELOAD:-}" ] || { mkdir "$R/sys/module/nvidia"; for a in $(nvidias); do probe "$a"; done; }
    step ;;
  modprobe)
    case "${*: -1}" in
      vfio-pci) [ -z "${FAKE_NO_VFIO:-}" ] || exit 1; mkdir -p "$R/sys/module/vfio_pci" ;;
      nvidia*|pci:v000010DE*)
        [ -e "$R/has-nvidia" ] || exit 1
        mkdir -p "$R/sys/module/nvidia"
        case "${*: -1}" in nvidia?*) m="${*: -1}"; mkdir -p "$R/sys/module/${m//-/_}"; [ "$m" != nvidia-drm ] || mkdir -p "$R/sys/module/nvidia_modeset" ;; esac
        for a in $(nvidias); do probe "$a"; done
        if [ -e "$R/fbdev" ] && [ -d "$R/sys/module/nvidia_drm" ] && [ ! -d "$vt/vtcon1" ]; then
          mkdir "$vt/vtcon1"; echo "(M) frame buffer device" > "$vt/vtcon1/name"; echo 1 > "$vt/vtcon1/bind"
        fi ;;
    esac; step ;;
  systemctl)
    [ "$1" != -q ] || shift
    case "$1 ${*: -1}" in
      "is-active nvidia-persistenced"|"is-enabled nvidia-persistenced") [ -e "$R/persistenced" ] && { [ "$1" = is-enabled ] || [ -e "$R/proc/700" ]; } ;;
      "show nvidia-persistenced") echo 700 ;;
      "stop nvidia-persistenced") rm -rf "$R/proc/700"; step ;;
      "start nvidia-persistenced") mkdir -p "$R/proc/700/fd"; echo nvidia-persiste > "$R/proc/700/comm"; ln -sfn /dev/nvidia0 "$R/proc/700/fd/5"; step ;;
      "cat display-manager") [ -e "$R/dm" ] ;;
      "is-active display-manager") grep -qsx on "$R/dm" ;;
      "is-enabled box-gpu.service") if [ -e "$R/enabled" ]; then echo enabled; else echo not-found; exit 1; fi ;;
    esac ;;
  sync) ;;
  chgrp) echo "$1" > "$R/lock-group" ;;
  stat)   # of open files: the device behind the name, or a plain file that is called so
    for f in "${@:4}"; do
      n="$(readlink "$f")"; t="character special file"; c="${f%/fd/*}"
      [ ! -e "$c/plain" ] || { t="regular file"; n=""; }
      case "$n" in
        /dev/nvidiactl) n=195:255 ;; /dev/nvidia*) n=195:0 ;; /dev/dri/card*) n="226:${n#/dev/dri/card}" ;; /dev/fb0) n=29:0 ;;
        /dev/snd/controlC1) n=116:7 ;; /dev/vfio/*) n="243:${n#/dev/vfio/}" ;; *) n=0:0 ;;
      esac
      echo "$t|$n|$f"
    done ;;
  lspci) case "$2" in *08:00.0) n="AD106 [GeForce RTX 4060 Ti]" ;; *) n="GA106 [GeForce RTX 3060]" ;; esac; echo "${2#0000:} VGA compatible controller: NVIDIA Corporation $n (rev a1)" ;;
esac
SHIM
chmod +x "$GB/kernel"
for f in tee rmmod modprobe systemctl lspci stat sync chgrp; do ln -s kernel "$GB/$f"; done
# shellcheck disable=SC2016  # expands in the stub
printf '#!/bin/bash\necho "sudo $*" >> "$BOX_GPU_ROOT/log"\n[ -z "${FAKE_NO_SUDO:-}" ] || exit 1\n[ "$1" != -H ] || shift\nFAKE_UID=0 exec "$@"\n' > "$GB/sudo"
cat > "$GB/incus" <<'SHIM'
#!/usr/bin/env bash
# An Incus whose instances are directories: type, status, project, box, noted (the
# driver it found at the start), devices/<name> with a key=value a line, sorted,
# and snaps/<label>/<device> alike. profile names the one it has beside 'default':
# profiles/<name>/<device>, in its project. A granted user sees their project alone.
# FAKE_USER="<n> <what>": before the n-th call the user of user-1001 does that.
. "${0%/*}/lib"
own=""; case "$FAKE_UID $FAKE_GROUPS" in "0 "*|*incus-admin*) ;; *) own="user-$FAKE_UID" ;; esac
P="${INCUS_PROJECT:-${own:-default}}"; I="$R/inst"
[ "${1:-}" != --project ] || { P="$2"; shift 2; }
[ "$P" = default ] || I="$R/proj/$P/inst"   # with $R/proj/<project>/gpu: allow or block
echo "incus $*$([ "$P" = default ] || echo " in $P")" >> "$R/log"
[ -z "$own" ] || [ "$P" = "$own" ] || { echo "Error: Certificate is restricted" >&2; exit 1; }
if [ -n "${FAKE_USER:-}" ]; then
  echo x >> "$R/calls"
  [ "$(grep -c x "$R/calls")" != "${FAKE_USER%% *}" ] || ( w="${FAKE_USER#* }"; export FAKE_USER="" FAKE_CUT=none FAKE_UID=1001 FAKE_GROUPS=incus INCUS_PROJECT=user-1001; gpu_as() { "$0" "$@" >> "$R/user" 2>&1 && echo "did: $*" >> "$R/user"; }
    dev="gpu gputype=physical pci=0000:08:00.0"; was="$(<"$R/crimes")"   # what the user breaks is not box's doing
    # shellcheck disable=SC2086  # words
    case "$w" in
      copy) gpu_as copy dev evil ;;
      add) gpu_as config device add two gpu $dev ;;
      other-name) gpu_as config device add two mine $dev ;;
      add+start) gpu_as config device add two gpu $dev && gpu_as start two ;;
      profile) gpu_as profile device add used gpu $dev ;;
      unused-profile) gpu_as profile device add free gpu $dev ;;
      rename) gpu_as rename dev dev9 ;;
      start) gpu_as start dev ;;
      stop) gpu_as stop dev ;;
      delete) gpu_as delete dev ;;
      remove) gpu_as config device remove dev gpu ;;
      restore) gpu_as snapshot restore dev old ;;
    esac; printf '%s' "$was" > "$R/crimes" )
fi
[ -z "${FAKE_DEAD:-}" ] || { echo "Error: no daemon here" >&2; exit 1; }
case "$*" in ${FAKE_FAILS:-nothing}) echo "Error: refused by the test" >&2; exit 1 ;; esac
devs() {   # devs <instance's directory>: its own devices' files, and its profile's
  local f p; p="${1%/inst/*}/profiles/$(cat "$1/profile" 2>/dev/null)"
  for f in "$1"/devices/*; do [ ! -e "$f" ] || echo "$f"; done
  for f in "$p"/*; do [ ! -f "$f" ] || [ -e "$1/devices/${f##*/}" ] || echo "$f"; done
}
card_in() { devs "$1" | while read -r f; do sed -n 's/^pci=//p' "$f"; done; }
card_of() { card_in "$I/$1"; }
closed() { [ "$P" != default ] && [ "$(cat "$R/proj/$P/gpu")" != allow ]; }
no_gpu() { echo "Error: Failed checking if $1 allowed: Invalid device \"$2\" on $3 of project \"$P\": GPU devices are forbidden" >&2; exit 1; }
to() { bind_to "$1" ""; echo "${2:-(null)}" > "$pci/devices/$1/driver_override"; probe "$1"; }   # as DeviceDriverOverride
up() {
  local a o; a="$(card_of "$1")"
  if [ -n "$a" ]; then
    [ -e "$pci/devices/$a" ] || { echo "Error: Failed to detect requested GPU device" >&2; exit 1; }
    case "$(driver "$a")" in nvidia|nouveau) echo "start of $1 unbinds a live $(driver "$a")" >> "$R/crimes" ;; esac
    for o in "$R"/inst/* "$R"/proj/*/inst/*; do [ ! -e "$o" ] || [ "$o" = "$I/$1" ] || [ "$(cat "$o/status")" = Stopped ] || [ "$(card_in "$o")" != "$a" ] || echo "$1 and ${o##*/} run with $a" >> "$R/crimes"; done
    [ ! -e "${a:+$pci/devices/${a%.*}.1/sound}" ] || ! grep -qs . "$R/sound-open" || echo "start of $1 waits for the sound" >> "$R/crimes"
    mkdir -p "$R/sys/module/vfio_pci"
    driver "$a" > "$I/$1/noted"; to "$a" vfio-pci; [ ! -e "$pci/devices/${a%.*}.1" ] || to "${a%.*}.1" vfio-pci
    mkdir -p "$R/proc/9$$/fd"; echo qemu-system-x86 > "$R/proc/9$$/comm"; ln -s /dev/vfio/14 "$R/proc/9$$/fd/9"; echo "9$$" > "$I/$1/pid"
  fi
  echo Running > "$I/$1/status"
}
down() {
  local a; a="$(card_of "$1")"
  if [ -n "$a" ] && [ -e "$I/$1/pid" ]; then rm -r "$R/proc/$(cat "$I/$1/pid")" "$I/$1/pid"; to "$a" "$(cat "$I/$1/noted")"; [ ! -e "$pci/devices/${a%.*}.1" ] || to "${a%.*}.1" ""; fi
  echo Stopped > "$I/$1/status"
}
stopped() { [ "$(cat "$I/$1/status")" = Stopped ] || { echo "Error: The instance is running" >&2; exit 1; }; }
yaml() { local f; echo "architecture: x86_64"; echo "devices:"; for f; do [ -e "$f" ] || continue; echo "  ${f##*/}:"; sed 's/^/    /; s/=/: /' "$f"; done; echo "ephemeral: false"; }
json() {   # without a process of its own for each file: this is asked often
  local i f a v c c2 k p file
  echo "["; c=""
  for i in "$R"/inst/* "$R"/proj/*/inst/*; do
    [ -e "$i" ] || continue
    [ -z "$own" ] || [ "$(<"$i/project")" = "$own" ] || continue
    [ -z "$c" ] || printf '\t},\n'; c=1
    printf '\t{\n\t\t"architecture": "x86_64",\n\t\t"config": {},\n\t\t"devices": {'
    c2=""; for f in "$i"/devices/*; do printf '%s\n\t\t\t"%s": {\n\t\t\t\t"type": "x"\n\t\t\t}' "$c2" "${f##*/}"; c2=","; done
    printf '\n\t\t},\n\t\t"expanded_config": {\n\t\t\t"limits.memory": "4GiB"'
    [ ! -s "$i/box" ] || printf ',\n\t\t\t"user.box": "1"'
    printf '\n\t\t},\n\t\t"expanded_devices": {'
    c2=""; p=none; [ ! -e "$i/profile" ] || p="$(<"$i/profile")"
    for file in "$i"/devices/* "${i%/inst/*}/profiles/$p"/*; do
      f="${file##*/}"; [ -f "$file" ] || continue
      [ "$file" = "$i/devices/$f" ] || [ ! -e "$i/devices/$f" ] || continue
      printf '%s\n\t\t\t"%s": {' "$c2" "$f"; c2=","; k=""
      while IFS='=' read -r a v; do printf '%s\n\t\t\t\t"%s": "%s"' "$k" "$a" "$v"; k=","; done < "$file"
      printf '\n\t\t\t}'
    done
    printf '\n\t\t},\n\t\t"name": "%s",\n\t\t"project": "%s",\n\t\t"status": "%s",\n\t\t"type": "%s"\n' "${i##*/}" "$(<"$i/project")" "$(<"$i/status")" "$(<"$i/type")"
  done
  [ -z "$c" ] || printf '\t}\n'; echo "]"
}
a=(); for n; do [ "$n" = local: ] || a+=("${n#local:}"); done; set -- "${a[@]}"
case "$*" in
  "query /1.0/instances?recursion=1&all-projects=true") json ;;
  "query /1.0/instances/"*"?project="*)   # of one, or of a snapshot of it
    p="${2##*project=}"; n="${2#/1.0/instances/}"; n="${n%%\?*}"; i="$R/inst/${n%%/*}"; [ "$p" = default ] || i="$R/proj/$p/inst/${n%%/*}"
    [ -e "$i" ] || { echo "Error: Instance not found" >&2; exit 1; }
    c=""; printf '{\n\t"expanded_devices": {'
    while read -r f; do
      [ -f "$f" ] || continue
      printf '%s\n\t\t"%s": {' "$c" "${f##*/}"; c=","; k=""
      while IFS='=' read -r a v; do printf '%s\n\t\t\t"%s": "%s"' "$k" "$a" "$v"; k=","; done < "$f"
      printf '\n\t\t}'
    done < <(case "$n" in */snapshots/*) printf '%s\n' "$i/snaps/${n##*/}"/* ;; *) devs "$i" ;; esac)
    printf '\n\t}\n}\n' ;;
  "query /1.0/storage-pools"*|"query /1.0/projects?"*)   # DISK_VOLS names the extra disks
    DISK_BOXES="$(for i in "$I"/*; do echo "${i##*/}=20=1=0=VM"; done | paste -sd' ')"; set +u; . "$DISK_STUB" ;;
  "project show default") printf 'config:\n  features.images: "true"\n' ;;
  "project edit default") cat > /dev/null ;;
  "--debug monitor "*) echo 'msg="Connected to the websocket"'; exec sleep 30 ;;
  "project get-current") echo "$P" ;;
  "project list "*) echo "default (current)"; ls "$R/proj" 2>/dev/null || : ;;
  "project get "*" restricted.devices.gpu") cat "$R/proj/$3/gpu" ;;
  "project set "*" restricted.devices.gpu="*)
    P="$3"; w='update of project'; v="${4#*=}"
    if [ "$v" = block ]; then
      for i in "$R/proj/$3/inst/"*; do for f in $(devs "$i"); do ! grep -qx type=gpu "$f" || no_gpu "$w" "${f##*/}" "virtual-machine \"${i##*/}\""; done; done
      for f in "$R/proj/$3/profiles/"*/*; do [ ! -e "$f" ] || { i="${f%/*}"; no_gpu "$w" "${f##*/}" "profile \"${i##*/}\""; }; done
    fi
    echo "$v" > "$R/proj/$3/gpu"; step ;;
  "config get --expanded "*" user.box") [ -e "$I/$4" ] && cat "$I/$4/box" ;;
  "config get --expanded "*" limits.memory") echo "${FAKE_MEMORY:-4GiB}" ;;
  "config get "*) ;;
  "config show --expanded "*/*) d="$I/${4%%/*}/snaps/${4#*/}"; [ -e "$d" ] || { echo "Error: Instance snapshot not found" >&2; exit 1; }; yaml "$d"/* ;;
  # shellcheck disable=SC2046  # one word for each file
  "config show --expanded "*) [ -e "$I/$4" ] || exit 1; yaml $(devs "$I/$4") ;;
  "config device list "*) ls "$I/$4/devices" ;;
  "config device get "*) sed -n "s/^$6=//p" "$I/$4/devices/$5" ;;
  "config device remove "*) stopped "$4"; shift 4; [ "$1" != -- ] || shift; n="${a[3]}"; for d; do rm "$I/$n/devices/$d" || exit 1; done; step ;;
  "profile device add "*)
    ! closed || no_gpu "profile update" "$5" "profile \"$4\""
    n="$R${own:+/proj/$own}/profiles/$4"; mkdir -p "$n"; t="$6"; n="$n/$5"; shift 6; { printf '%s\n' "$@"; echo "type=$t"; } | sort > "$n" ;;
  "rename "*) stopped "$2"; mv "$I/$2" "$I/$3" ;;
  "export "*) : > "$3" ;;
  "config device add "*)
    [ -e "$I/$4" ] || { echo "Error: Instance not found" >&2; exit 1; }
    [ ! -e "$I/$4/devices/$5" ] || { echo "Error: The device already exists" >&2; exit 1; }
    ! closed || no_gpu "instance update" "$5" "virtual-machine \"$4\""
    stopped "$4"; n="$4/devices/$5"; t="$6"; shift 6; { printf '%s\n' "$@"; echo "type=$t"; } | sort > "$I/$n"; step ;;
  "list user.box=1 "*) for i in "$I"/*; do echo "${i##*/},$(tr '[:lower:]' '[:upper:]' < "$i/status"),VIRTUAL-MACHINE,0"; done ;;
  "list ^"*)
    n="${2#^}"; n="${n%\$}"; [ -e "$I/$n" ] || exit 0
    case "${*: -1}" in s) tr '[:lower:]' '[:upper:]' < "$I/$n/status" ;; t) tr '[:lower:]' '[:upper:]' < "$I/$n/type" ;; n,volatile.uuid) echo "$n,u-$n" ;;
      s,user.box,user.box.id) echo "$(tr '[:lower:]' '[:upper:]' < "$I/$n/status"),1," ;; *) echo "$n" ;; esac ;;
  "stop "*) down "$2"; step ;;
  "start "*) up "$2"; step ;;
  "restart "*) down "$2"; up "$2" ;;
  "snapshot list "*) ls "$I/$3/snaps" 2>/dev/null ;;
  "snapshot restore "*)
    # As 7.0 does.
    ! closed || ! grep -qsx type=gpu "$I/$3/snaps/$4/"* || no_gpu "snapshot restore" gpu "virtual-machine \"$3\""
    stopped "$3"; rm -rf "$I/$3/devices"; cp -r "$I/$3/snaps/$4" "$I/$3/devices"; step ;;
  "copy "*)
    s="$I/${2%%/*}"; d="$s/devices"; case "$2" in */*) d="$s/snaps/${2#*/}" ;; esac
    [ -e "$d" ] || { echo "Error: Instance not found" >&2; exit 1; }
    n="$I/$3"; m=" ${*:4} "
    for f in "$d"/*; do
      [[ "$m" == *" -d ${f##*/},type=none "* ]] || ! grep -qx type=gpu "$f" || ! closed || no_gpu "instance creation" "${f##*/}" "virtual-machine \"$3\""
    done
    mkdir -p "$n/snaps"; cp -r "$s"/{type,project,box} "$n/"; cp "$s/profile" "$n/" 2>/dev/null; cp -r "$d" "$n/devices"; echo Stopped > "$n/status"
    shift 3
    while [ $# -gt 0 ]; do case "$2" in *,type=none) echo type=none > "$n/devices/${2%,*}" ;; esac; shift 2; done; step ;;
  "delete -f "*) down "$3"; rm -r "${I:?}/$3" ;;
  "delete "*) stopped "$2"; rm -r "${I:?}/$2" ;;
esac
SHIM
chmod +x "$GB/sudo" "$GB/incus"
gpu_dev() {   # gpu_dev <address> <class> <vendor> <device> <group> <driver, or ''>
  local d="$GH/sys/bus/pci/devices/$1"; mkdir -p "$d" "$GH/sys/groups/$5/devices"
  echo "$2" > "$d/class"; echo "$3" > "$d/vendor"; echo "$4" > "$d/device"; echo "(null)" > "$d/driver_override"
  echo "pci:v000010DEd0000${4#0x}" > "$d/modalias"
  printf '\336\020' > "$d/config"; ln -s "$GH/sys/groups/$5" "$d/iommu_group"; ln -s "$d" "$GH/sys/groups/$5/devices/$1"
  [ -z "$6" ] || BOX_GPU_ROOT="$GH" bash -c '. "$1/lib"; bind_to "$2" "$3"' _ "$GB" "$1" "$6"
}
gpu_box() {   # gpu_box <name> <status> [<type>] [<granted project>]
  local d="$GH${4:+/proj/$4}/inst/$1"
  mkdir -p "$d/devices" "$d/snaps"; [ -z "${4:-}" ] || [ -e "$GH/proj/$4/gpu" ] || echo block > "$GH/proj/$4/gpu"
  echo "$2" > "$d/status"; echo "${3:-virtual-machine}" > "$d/type"; echo "${4:-default}" > "$d/project"; echo 1 > "$d/box"
  printf 'path=/\npool=default\nsize=20GiB\ntype=disk\n' > "$d/devices/root"
}
# A headless host: one 4060 Ti with its sound, the driver loaded, its daemon on.
gpu_host_new() {
  local m
  chmod -R u+w "$GH" 2>/dev/null; rm -rf "$GH"; mkdir -p "$GH/etc/box" "$GH/var/lib/box" "$GH/proc" "$GH/sys/module" "$GH/inst" "$GH/sys/class/vfio/14" "$GH/sys/class/vfio/20" "$GH/sys/class/vtconsole/vtcon0"
  : > "$GH/etc/box/gpu.lock"; : > "$GH/var/lib/box/stack"; : > "$GH/enabled"; echo "(S) dummy device" > "$GH/sys/class/vtconsole/vtcon0/name"; echo 0 > "$GH/sys/class/vtconsole/vtcon0/bind"
  echo 243:14 > "$GH/sys/class/vfio/14/dev"; echo 243:20 > "$GH/sys/class/vfio/20/dev"
  printf 'Character devices:\n  1 mem\n195 nvidia\n195 nvidiactl\n510 nvidia-uvm\n' > "$GH/proc/devices"
  gpu_dev 0000:00:01.0 0x060400 0x8086 0x1901 14 pcieport
  gpu_dev 0000:08:00.0 0x030000 0x10de 0x2803 14 nvidia
  gpu_dev 0000:08:00.1 0x040300 0x10de 0x22bd 14 snd_hda_intel
  gpu_dev 0000:00:02.0 0x030000 0x8086 0x3e92 2 i915
  for m in nvidia nvidia_uvm nvidia_drm nvidia_modeset; do mkdir "$GH/sys/module/$m"; done
  : > "$GH/has-nvidia"; : > "$GH/persistenced"; : > "$GH/log"; : > "$GH/crimes"
  gpu_user 700 nvidia-persiste /dev/nvidia0
  gpu_box lab Stopped; gpu_box work Stopped
}
gpu_console() { : > "$GH/fbdev"; mkdir "$GH/sys/class/vtconsole/vtcon1"; echo "(M) frame buffer device" > "$GH/sys/class/vtconsole/vtcon1/name"; echo 1 > "$GH/sys/class/vtconsole/vtcon1/bind"; }
gpu_sound() {   # gpu_sound on|off: a program of the host with the card's sound open
  if [ "$1" = on ]; then gpu_user 70 pipewire /dev/snd/controlC1; echo x > "$GH/sound-open"; echo 1; else rm -r "$GH/proc/70" "$GH/sound-open"; echo 0; fi > "$GH/sys/bus/pci/drivers/snd_hda_intel/module/refcnt"
}
gpu_user() { mkdir -p "$GH/proc/$1/fd"; echo "$2" > "$GH/proc/$1/comm"; ln -s "$3" "$GH/proc/$1/fd/5"; }
gpu_env() { env BOX_USER_SOCKET="$OPEN" BOX_GPU_ROOT="$GH" FAKE_UID="${UID_NOW-1000}" FAKE_GROUPS="${GROUPS_NOW-incus-admin}" PATH="$GB:$SHIMDIR:$NOSUDO" NO_COLOR=1 "$@" </dev/null; }
# The waits have checks of their own, and this Incus has no guest that answers.
g() { : > "$GH/log"; case " $* " in " start "*|" restart "*|" restore "*|" gpu "*" --restart "*) set -- "$@" --no-wait ;; esac; gpu_env "$GT/bin/box" "$@"; }
gq() { g "$@" >/dev/null 2>&1; }
gpu_state() {   # <the card's driver> <override> <kept?> <who has the device>
  local d="$GH/sys/bus/pci/devices/${1:-0000:08:00.0}" l
  l="$(readlink "$d/driver")"
  echo "${l##*/} $(cat "$d/driver_override") $(grep -hc "^${d##*/} " "$GH/etc/box/gpus" /dev/null 2>/dev/null | head -1) $(grep -l "^pci=${d##*/}" "$GH"/inst/*/devices/* "$GH"/proj/*/inst/*/devices/* 2>/dev/null | sed "s|$GH/inst/||; s|$GH/proj/||; s|/inst/|/|; s|/devices/|:|" | paste -sd' ')"
}
gpu_order() { grep -oE "^($1)" "$GH/log" | paste -sd'>'; }
# Before the first change: no write, no rmmod, nothing stopped, no device moved.
gpu_untouched() { ! grep -E '<-|^(rmmod|modprobe|incus (stop|start|config device (add|remove)))|^systemctl (stop|enable)' "$GH/log"; }

# The harness first: without a fake host nothing under test runs at all.
check "gpu tests: gpu.sh does not run without a fake host" 1 "no fake host" env -u BOX_GPU_ROOT bash "$GT/host/gpu.sh" list
check "gpu tests: ...nor does box gpu" 1 "no fake host" env -u BOX_GPU_ROOT PATH="$GB:$SHIMDIR:$NOSUDO" "$GT/bin/box" gpu
# shellcheck disable=SC2016  # expands in there
check "gpu tests: gpu.sh names no path of a host but under that root" 1 "" \
  grep -nE '(^|[^R}A-Za-z.])/(sys|proc|etc)/' <(grep -vE '^ *#|die |echo "' "$ROOT/host/gpu.sh" | sed 's|"$R"/||g')
gpu_stubbed() { local c; for c in tee rmmod modprobe systemctl sudo incus; do [ "$(PATH="$GB:$NOSUDO" bash -c "command -v $c")" = "$GB/$c" ] || return 1; done; }
check "gpu tests: what changes a host is a stub" 0 "" gpu_stubbed

gpu_host_new
check "gpu: lists the card, with the host" 0 "08:00.0   GeForce RTX 4060 Ti         host               can be given" g gpu
# shellcheck disable=SC2016  # expands in there
check "gpu: ...and no card of another make" 1 "" bash -c 'grep 00:02 <<<"$1"' _ "$(g gpu)"
check "gpu: ...changing nothing" 0 "" gpu_untouched
check "gpu give: a stopped box gets the card" 0 "work has the card 08:00.0. It keeps it until: box gpu take" g gpu give work
check "gpu give: ...from vfio-pci, kept, in one box" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
check "gpu give: ...the override before the driver goes, the box last" 0 \
  "/sys/bus/pci/devices/0000:08:00.0/driver_override <- vfio-pci>rmmod nvidia>modprobe vfio-pci>/sys/bus/pci/drivers_probe <- 0000:08:00.0>incus config device add" \
  gpu_order '/sys.*|rmmod nvidia$|modprobe vfio-pci|incus config device add'
check "gpu give: ...the device in the one form that box knows" 0 "" grep -qx 'incus config device add local:work gpu gpu gputype=physical pci=0000:08:00.0' "$GH/log"
check "gpu give: ...with a record for the boot service, which is the package's (#332)" 0 "0000:08:00.0 10de:2803" cat "$GH/etc/box/gpus"
check "gpu give: ...the box is not started, it was not running" 1 "" grep -q '^incus start' "$GH/log"
check "gpu give: again, and it says so" 0 "work has the card 08:00.0 already" g gpu give work 08:00.0
check "gpu give: ...changing nothing" 0 "" gpu_untouched
check "gpu: ...lists it with the box" 0 "work               stopped" g gpu
check "gpu: start of the box with its card" 0 "started work" g start work
check "gpu: ...the card is where it was" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
gq down work
check "gpu: the card stays kept while the box is down" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
gq start work; gq start lab
check "gpu give: from a running box it takes --restart" 1 "running now: lab work" g gpu give lab
check "gpu give: ...and gives the command" 1 "box gpu give lab 08:00.0 --restart" g gpu give lab
check "gpu give: ...changing nothing" 0 "" gpu_untouched
check "gpu give --restart: moves it" 0 "lab has the card 08:00.0" g gpu give lab --restart
check "gpu give --restart: ...off the old box before it is on the new" 0 \
  "incus stop local:lab>incus stop local:work>incus config device remove local:work>incus config device add local:lab>incus start local:lab>incus start local:work" \
  gpu_order 'incus (stop|start|config device (add|remove)) local:[a-z]+'
check "gpu give --restart: ...without force" 1 "" grep -E 'stop.*(--force|-f)' "$GH/log"
check "gpu give --restart: ...and lab has it" 0 "vfio-pci vfio-pci 1 lab:gpu" gpu_state
check "gpu take: of a running box takes --restart" 1 "box gpu take 08:00.0 --restart" g gpu take
check "gpu take: ...changing nothing" 0 "" gpu_untouched
check "gpu take --restart: the host has it again" 0 "the host has 08:00.0 again, with the driver nvidia" g gpu take --restart
check "gpu take: ...no override, no record, no box" 0 "nvidia (null) 0 " gpu_state
check "gpu take: ...the device off the box before the host gets the card" 0 "incus config device remove>/sys/bus/pci/drivers/vfio-pci/unbind <- 0000:08:00.0" \
  gpu_order 'incus config device remove|/sys/bus/pci/drivers.*unbind.*'
check "gpu take: ...the box runs again" 0 "Running" cat "$GH/inst/lab/status"
check "gpu take: ...and at boot nothing runs any more" 1 "" test -e "$GH/etc/box/gpus"
check "gpu take: once more, and it says so" 0 "the host has all its cards already" g gpu take
check "gpu take: ...by name too" 0 "the host has 08:00.0 already" g gpu take 08:00.0
check "gpu give --restart: ...and waits for them, as 'box start' does" 0 "ready: lab" gpu_env "$GT/bin/box" gpu give lab --restart
gq gpu take --restart
gpu_box dev Running virtual-machine user-1001; gq gpu give lab --restart
check "gpu give --restart: boxes of two projects, and it waits for both" 0 "ready: dev" gpu_env "$GT/bin/box" gpu give user-1001/dev --restart
# shellcheck disable=SC2016  # expands in there
check "gpu give --restart: ...with the events of each one's own" 0 "2 1" bash -c 'echo "$(grep -c "^incus --debug monitor" "$1") $(grep -c "^incus --debug monitor.* in user-1001$" "$1")"' _ "$GH/log"
gq gpu take --restart
check "gpu: no live driver was unbound, no card in two boxes" 1 "" grep . "$GH/crimes"

# ---------------------------------------------------------------------------
# box gpu, and a host that uses its card: that keeps it, as it was.
# ---------------------------------------------------------------------------
gpu_host_new; gpu_user 1234 Xorg /dev/nvidia0; gpu_user 2211 ollama /dev/nvidiactl; gpu_user 9 cat /dev/null
check "gpu give: a host that uses the card is told who does" 1 "Xorg (1234), ollama (2211)" g gpu give work
check "gpu give: ...changing nothing, the daemon runs" 0 "" gpu_untouched
rm -r "$GH/proc/1234" "$GH/proc/2211"
for m in nvidia_uvm nvidia; do
  check "gpu give: a user that comes in between: rmmod refuses $m" 1 "Module $m is in use" gpu_env FAKE_BUSY=$m "$GT/bin/box" gpu give work
  check "gpu give: ...and everything is back: $m" 0 "nvidia (null) 0 " gpu_state
  # shellcheck disable=SC2016  # expands in there
  check "gpu give: ...the modules and the daemon: $m" 0 "4" bash -c 'grep -q "^systemctl start nvidia-persistenced" "$1/log" && ls "$1/sys/module" | grep -c nvidia' _ "$GH"
done
gpu_host_new
check "gpu give: no vfio-pci, and the host has its card again" 1 "vfio-pci could not be loaded" gpu_env FAKE_NO_VFIO=1 "$GT/bin/box" gpu give work
check "gpu give: ...really" 0 "nvidia (null) 0 " gpu_state
check "gpu give: a driver that comes back at once does not get the card" 0 "work has the card" gpu_env FAKE_RELOAD=1 "$GT/bin/box" gpu give work
check "gpu give: ...really" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
gpu_host_new; rm "$GH/sys/bus/pci/devices/0000:08:00.0/driver" "$GH/has-nvidia" "$GH/persistenced"; rm -r "$GH"/sys/module/nvidia* "$GH/proc/700"
check "gpu give: a host without the driver" 0 "work has the card" g gpu give work
check "gpu take: ...and back" 0 "It has no driver for it" g gpu take
gpu_nouveau() { gpu_host_new; rm -r "$GH"/sys/module/nvidia* "$GH/has-nvidia" "$GH/persistenced" "$GH/proc/700"; mkdir "$GH/sys/module/nouveau"; ln -sfn "$GH/sys/bus/pci/drivers/nouveau" "$GH/sys/bus/pci/devices/0000:08:00.0/driver"; }
gpu_nouveau
check "gpu give: nouveau goes by rmmod too" 0 "work has the card" g gpu give work
check "gpu give: ...really" 0 "" grep -qx 'rmmod nouveau' "$GH/log"

# The text console on the card (fbdev): box lets go of it, and brings it back.
gpu_vt() { cat "$GH/sys/class/vtconsole/vtcon1/bind"; }
gpu_host_new; gpu_console
check "gpu give: the host's text console is on the card" 0 "work has the card" g gpu give work
check "gpu give: ...it let go after the last check, before rmmod" 0 "/sys/class/vtconsole/vtcon1/bind <- 0>rmmod nvidia_drm" gpu_order '/sys/class/vtc.* <- 0|rmmod nvidia_drm'
check "gpu take: ...and it is back" 0 "again, with the driver nvidia" g gpu take
check "gpu take: ...really" 0 1 gpu_vt
check "gpu give: a driver in use after that: refused" 1 "Module nvidia_modeset is in use" gpu_env FAKE_BUSY=nvidia_modeset "$GT/bin/box" gpu give work
check "gpu give: ...with the console back" 0 1 gpu_vt
check "gpu give: ...and one that does not let go of the console at all" 1 "Module nvidia_drm is in use" gpu_env FAKE_BUSY=nvidia_drm "$GT/bin/box" gpu give work
check "gpu give: ...with it back" 0 1 gpu_vt
echo on > "$GH/dm"; gpu_user 1234 Xorg /dev/nvidia0; gpu_user 1240 gnome-shell /dev/dri/card0; gpu_user 1250 plymouthd /dev/fb0
mkdir -p "$GH/sys/bus/pci/devices/0000:08:00.0/graphics/fb0"; echo 29:0 > "$GH/sys/bus/pci/devices/0000:08:00.0/graphics/fb0/dev"
check "gpu give: a desktop: its programs are named" 1 "Xorg (1234), gnome-shell (1240), plymouthd (1250)" g gpu give work
check "gpu give: ...and the line that ends it" 1 "box:   sudo systemctl stop display-manager" g gpu give work
check "gpu give: ...changing nothing" 0 "" gpu_untouched
rm -r "$GH/proc/1234" "$GH/proc/1240" "$GH/proc/1250"; echo off > "$GH/dm"; gq gpu give work
check "gpu take: ...and afterwards the line that starts it" 0 "sudo systemctl start display-manager" g gpu take
echo 1 > "$GH/sys/bus/pci/devices/0000:08:00.0/boot_vga"
check "gpu give: the host's own screen is said before" 0 "It stays dark until 'box gpu take'" g gpu give work

# What refuses a card before anything is touched.
gpu_host_new; gpu_dev 0000:09:00.0 0x010601 0x1b21 0x0612 14 ahci
check "gpu give: a stranger in the IOMMU group" 1 "shares its IOMMU group with 0000:09:00.0" g gpu give work
gpu_host_new; rm "$GH/sys/bus/pci/devices/0000:08:00.0/iommu_group"
check "gpu give: no IOMMU" 1 "Turn on VT-d" g gpu give work
gpu_host_new; printf '\377\377' > "$GH/sys/bus/pci/devices/0000:08:00.0/config"
check "gpu give: a dead card" 1 "does not answer" g gpu give work
check "gpu give: ...changing nothing" 0 "" gpu_untouched
gpu_host_new; gpu_box ct Stopped container
check "gpu give: a container" 1 "Give it to a VM box" g gpu give ct
check "gpu give: no such box" 1 "no such box: nix" g gpu give nix
check "gpu give: a card that is not there" 2 "no NVIDIA card '09:00.0'" g gpu give work 09:00.0
check "gpu give: ...nor is a pattern one" 2 "no NVIDIA card" g gpu give work '..:00.0'
check "gpu: --remote" 2 "takes no --remote" g gpu give work --remote lab
check "gpu: --force" 2 "never pulls the plug" g gpu take --force
check "gpu: an unknown word" 2 "usage: box gpu [give" g gpu move work
check "gpu: a word too many" 2 "usage: box gpu [give" g gpu take 08:00.0 work
check "gpu: --restart elsewhere" 2 "is for 'box disk' and 'box gpu'" g list --restart
GROUPS_NOW=incus
check "gpu: a granted user without sudo" 1 "needs root, by sudo. Nothing was changed" gpu_env FAKE_NO_SUDO=1 "$GT/bin/box" gpu
check "gpu: ...with it" 0 "can be given" g gpu
unset GROUPS_NOW
check "gpu: an Incus that does not answer" 1 "not answering" gpu_env FAKE_DEAD=1 "$GT/bin/box" gpu
check "gpu give: a sudo that refuses" 1 "needs root, by sudo. Nothing was changed" gpu_env FAKE_NO_SUDO=1 "$GT/bin/box" gpu give work
gq gpu give work
exec 8<"$GH/etc/box/gpu.lock"; flock 8
printf '#!/bin/sh\nexit 1\n' > "$GB/flock"; chmod +x "$GB/flock"   # the ten seconds are over
check "gpu take: another one at work" 1 "another box command is busy with a card" g gpu take
cp -r "$GH/inst/work/devices" "$GH/inst/work/snaps/with"; mkdir "$GH/inst/lab/snaps/bare"
check "gpu: ...nor does a restore beside it" 1 "another box command is busy" g restore work with --force
check "gpu: ...one without a card does not wait" 0 "restored lab to bare" g restore lab bare --force
rm "$GB/flock"; exec 8<&-
rm "$GH/etc/box/gpu.lock"
check "gpu give: makes the lock file" 0 "lab has the card" g gpu give lab
# shellcheck disable=SC2016  # expands in there
check "gpu give: ...for root and Incus's admins" 0 "640 incus-admin" bash -c 'echo "$(stat -c %a "$1/etc/box/gpu.lock") $(cat "$1/lock-group")"' _ "$GH"
rm "$GH/var/lib/box/stack"   # /etc/box comes with the package (#332)
check "gpu give: a host that is not set up" 1 "run box setup-host" g gpu give lab
gpu_host_new
# shellcheck disable=SC2016  # expands in there
check "gpu give: a terminal that is gone does not end it halfway" 0 "" bash -c '"$@" > /dev/full 2>&1' _ env BOX_GPU_ROOT="$GH" FAKE_UID=1000 FAKE_GROUPS=incus-admin PATH="$GB:$SHIMDIR:$NOSUDO" "$GT/bin/box" gpu give work
check "gpu give: ...really" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state

# Interrupted or failed halfway: nobody has it, and the same command goes on.
gpu_host_new; gq gpu give work; gq start work
check "gpu give: Incus does not take the device: the box left stopped is named" 1 "stopped and not started again: work" gpu_env FAKE_FAILS='config device add *' "$GT/bin/box" gpu give lab --restart
check "gpu give: ...the box that it stopped is stopped" 0 Stopped cat "$GH/inst/work/status"
check "gpu give: ...with nobody, still kept" 0 "vfio-pci vfio-pci 1 " gpu_state
check "gpu: ...listed so" 0 "nobody             back to the host: box gpu take 08:00.0" g gpu
check "gpu give: ...the same command goes on" 0 "lab has the card" g gpu give lab
gq start lab
check "gpu give: a box that does not stop keeps its card" 1 "did not stop, so 08:00.0 stays where it is" gpu_env FAKE_FAILS='stop *' "$GT/bin/box" gpu give work --restart
check "gpu give: ...really" 0 "vfio-pci vfio-pci 1 lab:gpu" gpu_state
check "gpu take: vfio-pci that does not let go of it" 1 "vfio-pci took 0000:08:00.0 again" gpu_env FAKE_IDS=1 "$GT/bin/box" gpu take --restart
# shellcheck disable=SC2016  # expands in there
check "gpu take: ...names the box that it left stopped" 1 "stopped and not started again: lab" bash -c 'cat "$1"; exit 1' _ <(gq gpu give lab; gq start lab; gpu_env FAKE_IDS=1 "$GT/bin/box" gpu take --restart 2>&1)
check "gpu: nothing hung in all of this" 1 "" grep . "$GH/crimes"
gq gpu give lab; gq start work; echo Error > "$GH/inst/lab/status"
check "gpu give: a VM that Incus paused after an error: with the way out" 1 "sudo incus --project default resume lab" g gpu give work --restart
check "gpu give: ...no other box was stopped for it" 0 "" gpu_untouched
check "gpu take: ...likewise" 1 "lab in state ERROR" g gpu take --restart

gpu_host_new; gq start work
check "gpu give: from the host, and the box does not stop" 1 "work did not stop, so 08:00.0 stays where it is" gpu_env FAKE_FAILS='stop *' "$GT/bin/box" gpu give work --restart
check "gpu give: ...the host still has it" 0 "nvidia (null) 0 " gpu_state
check "gpu give: ...the box stops, and the host does not let go: started again" 1 "starting work" gpu_env FAKE_BUSY=nvidia "$GT/bin/box" gpu give work --restart
check "gpu give: ...really" 0 Running cat "$GH/inst/work/status"

# Who uses it is seen by the number of the device, and said without control codes.
gpu_host_new; gpu_user 66 evil /dev/nvidia0; : > "$GH/proc/66/plain"; gpu_user 67 evil /dev/vfio/14; : > "$GH/proc/67/plain"
check "gpu give: a plain file with the name of the card is no user" 0 "work has the card" g gpu give work
check "gpu take: ...nor of vfio" 0 "again, with" g gpu take
gpu_user 68 x /dev/nvidia0; printf 'a\033[2J, b (1)\n' > "$GH/proc/68/comm"
check "gpu give: a name with control codes and commas" 1 "share: a2Jb1 (68)" g gpu give work

# The sound of the card: Incus takes it from its driver, live, at each start.
gpu_host_new; gpu_sound on
check "gpu give: sound in use" 1 "sound output of 0000:08:00.0 is in use by pipewire (70)" g gpu give work
check "gpu give: ...changing nothing" 0 "" gpu_untouched
gpu_sound off; gq gpu give work
check "gpu: start with the sound free" 0 "started work" g start work
gq down work; gpu_sound on
check "gpu: start with it in use" 1 "is in use by pipewire (70)" g start work
check "gpu: ...Incus is not asked" 1 "" grep -q '^incus start' "$GH/log"
gpu_host_new; mkdir -p "$GH/sys/bus/pci/devices/0000:08:00.2/usb5/5-0:1.0" "$GH/sys/bus/pci/devices/0000:08:00.2/usb5/5-1"
check "gpu give: a USB device plugged into the card" 1 "a USB device is plugged into the card (5-1)" g gpu give work
rmdir "$GH/sys/bus/pci/devices/0000:08:00.2/usb5/5-1"
check "gpu give: ...none" 0 "work has the card" g gpu give work
check "gpu: nothing hung in all of this" 1 "" grep . "$GH/crimes"

# ---------------------------------------------------------------------------
# box gpu, cut off after each step, by a power cut or ^C: never in two boxes, listed as it
# is, and 'take' and 'give' both go on from there. Each case has a host of its own.
# ---------------------------------------------------------------------------
gpu_begin() {   # gpu_begin <case>: a host where <case> begins; sets does
  gpu_host_new; gpu_console; gpu_dev 0000:0b:00.0 0x030000 0x10de 0x2504 20 nvidia
  does=(gpu give work 08:00.0 --restart --no-wait)
  case "$1" in
    host) gq start work ;;
    move) gq gpu give lab 08:00.0; gq start lab; gq start work ;;
    take) gq gpu give lab 08:00.0; gq start lab; does=(gpu take --restart --no-wait) ;;
    grant)
      gpu_box lab Running virtual-machine user-1001; gpu_box work Running virtual-machine user-1002
      gq gpu give user-1001/lab 08:00.0 --restart; does=(gpu give user-1002/work 08:00.0 --restart --no-wait) ;;
    stay) gq gpu give work 08:00.0; mkdir "$GH/inst/work/snaps/s"; cp "$GH/inst/work/devices/"* "$GH/inst/work/snaps/s/"; does=(restore work s --force --no-wait) ;;
  esac
  rm -f "$GH/steps" "$GH/was-cut"; : > "$GH/log"
}
gpu_good() {   # gpu_good <state>: what the end must be, whatever was in between
  [ "$(gpu_state)" = "$1" ] || { echo "the card: '$(gpu_state)', wanted '$1'"; return 1; }
  [ "$(gpu_state 0000:0b:00.0)" = "nvidia (null) 0 " ] || { echo "the other card: $(gpu_state 0000:0b:00.0)"; return 1; }
  if [ ! -d "$GH/sys/module/nvidia_drm" ] || [ "$(cat "$GH/sys/class/vtconsole/vtcon1/bind")" != 1 ]; then echo "no text console"; return 1; fi
  [ ! -s "$GH/crimes" ] || { cat "$GH/crimes"; return 1; }
  # Open for the project that has the card, and for no other.
  local p; for p in "$GH"/proj/*; do
    [ ! -e "$p" ] || [ "$(cat "$p/gpu")" = "$(grep -qs '^type=gpu' "$p"/inst/*/devices/* && echo allow || echo block)" ] || { echo "${p##*/} is $(cat "$p/gpu")"; return 1; }
  done
}
gpu_cut() {   # gpu_cut <case> <signal> <step> <then: take or give>: 9 when there is no such step
  local GH="$GW/cut-$1-$2-$3-$4" does out to=work
  [ "$1" != grant ] || to=user-1002/work
  gpu_begin "$1"
  gpu_env --default-signal=INT FAKE_CUT="$3 $2" setsid -w "$GT/bin/box" "${does[@]}" >"$GH/said" 2>&1
  [ -e "$GH/was-cut" ] || { rm -rf "$GH"; return 9; }
  case "$(gpu_state)" in *:*:*) echo "in two boxes: $(gpu_state)"; return 1 ;; esac
  out="$(g gpu 2>&1)" || { echo "list: $out"; return 1; }
  case "$(gpu_state) $(grep '^08' <<<"$out")" in
    "nvidia (null) 0  "*"can be given") ;;
    *"can be given"*) echo "list says '$out' of $(gpu_state)"; return 1 ;;
  esac
  if [ "$4" = take ]; then
    { out="$(g gpu take 08:00.0 --restart 2>&1)" && gpu_good "nvidia (null) 0 "; } || { echo "take: $out"; return 1; }
  else
    { out="$(g gpu give "$to" 08:00.0 --restart 2>&1)" && gpu_good "vfio-pci vfio-pci 1 $to:gpu"; } || { echo "give: $out"; return 1; }
  fi
  rm -rf "$GH"
}
gpu_cuts() {   # gpu_cuts <case> <signal>: every step there is, four at once; the count of steps when all are well
  local n=0 rc bad="$GW/bad-$1-$2" end="$GW/end-$1-$2" k t
  # 'take' after one half of the steps and 'give' after the other; with the other
  # signal it is the other way round.
  while [ ! -e "$end" ]; do
    for k in 1 2 3 4; do
      n=$((n + 1)); t=take
      [ $(((n + ${#2}) % 2)) -eq 0 ] || t=give
      ( rc=0; out="$(gpu_cut "$1" "$2" "$n" "$t")" || rc=$?
        case "$rc" in 0) ;; 9) : > "$end" ;; *) echo "after step $n, then $t: $out" >> "$bad" ;; esac ) &
    done
    wait
    [ "$n" -lt 60 ] || break
  done
  [ ! -e "$bad" ] || { cat "$bad"; return 1; }
  echo "$n steps"; [ "$n" -gt 1 ]
}
for k in "host KILL" "take KILL" "stay KILL" "grant KILL" "host INT" "move INT"; do
  check "gpu: cut off anywhere ($k)" 0 " steps" gpu_cuts "${k% *}" "${k#* }"
done

# ---------------------------------------------------------------------------
# box gpu, more than one card, and a boot of the host.
# ---------------------------------------------------------------------------
# Two cards share the driver.
two_cards() { gpu_host_new; gpu_dev 0000:0b:00.0 0x030000 0x10de 0x2504 20 nvidia; }
two_cards
check "gpu give: two cards, name one" 2 "more than one card: 08:00.0 0b:00.0. Name one, as in: box gpu give work 08:00.0" g gpu give work
check "gpu give: one of two" 0 "work has the card 0b:00.0" g gpu give work 0B:00.0
check "gpu give: ...that one" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state 0000:0b:00.0
check "gpu give: ...the other has its driver again" 0 "nvidia (null) 0 " gpu_state
check "gpu give: ...and the daemon" 0 "" grep -q '^systemctl start nvidia-persistenced' "$GH/log"
check "gpu give: a second one for the same box" 1 "work has the card 0b:00.0 already" g gpu give work 08:00.0
check "gpu give: without a name it is the one it has" 0 "work has the card 0b:00.0 already" g gpu give work
check "gpu give: the second to the second" 0 "lab has the card 08:00.0" g gpu give lab 08:00.0
check "gpu take: two given, name one" 2 "Name one, as in: box gpu take 08:00.0" g gpu take
check "gpu take: one of them" 0 "the host has 0b:00.0 again" g gpu take 0b:00.0
check "gpu take: ...the other stays on record" 0 "0000:08:00.0 " cat "$GH/etc/box/gpus"
two_cards; gpu_user 50 weston /dev/dri/card1; gpu_user 51 mutter /dev/dri/card2
check "gpu give: a user of the other card counts, one of another make does not" 1 "all its cards of that make share: weston (50)" g gpu give work 08:00.0

# The host starts again: the service before the drivers, then after them.
gpu_boot() { : > "$GH/log"; gpu_env bash "$GT/host/gpu.sh" boot 2>&1; }
gpu_reboot() {   # sysfs as the kernel makes it: no driver, no override, no module
  local d; for d in "$GH"/sys/bus/pci/devices/*; do rm -rf "$d/driver" "$d/drm" "$d/sound"; echo "(null)" > "$d/driver_override"; done
  rm -rf "$GH"/sys/module/* "$GH"/proc/[0-9]*
}
two_cards; gq gpu give work 08:00.0
gpu_reboot
check "gpu boot: claims the kept card" 0 "" gpu_boot
gpu_env modprobe nvidia-drm
check "gpu boot: ...before the host's driver comes" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
check "gpu boot: ...which has the other" 0 "nvidia (null) 0 " gpu_state 0000:0b:00.0
gq gpu give lab 0b:00.0; gpu_reboot; gpu_env modprobe nvidia-drm
check "gpu boot: where the driver was first, both are claimed" 0 "" gpu_boot
check "gpu boot: ...the first" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
check "gpu boot: ...and the second" 0 "vfio-pci vfio-pci 1 lab:gpu" gpu_state 0000:0b:00.0
gpu_reboot; gpu_env modprobe nvidia-drm; echo 0x9999 > "$GH/sys/bus/pci/devices/0000:0b:00.0/device"
check "gpu boot: another card in the slot is left alone, and it fails" 1 "another card is in that slot now" gpu_boot
check "gpu boot: ...its neighbour is claimed all the same" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
check "gpu boot: ...and it has the host's driver" 0 "nvidia (null) 1 lab:gpu" gpu_state 0000:0b:00.0
check "gpu boot.service: before the host's drivers are loaded" 0 "" \
  grep -q '^Before=systemd-modules-load.service systemd-udev-trigger.service sysinit.target' "$ROOT/deb/usr/lib/systemd/system/box-gpu.service"
check "gpu boot.service: runs only where a card is kept (#332)" 0 "" grep -qx 'ConditionFileNotEmpty=/etc/box/gpus' "$ROOT/deb/usr/lib/systemd/system/box-gpu.service"

# The service did not run: Incus would now unbind the live driver.
gpu_host_new; gq gpu give work; gpu_reboot; gpu_env modprobe nvidia-drm
check "gpu: start is refused with the host's driver on the card" 1 "Put it right: box gpu give work 08:00.0" g start work
check "gpu: ...Incus is not asked" 1 "" grep -q '^incus start' "$GH/log"
check "gpu: ...restart too" 1 "Incus could hang the host" g restart work
check "gpu: ...start all starts the others" 1 "started lab" g start all
check "gpu: ...listed" 0 "not kept for it: box gpu give work 08:00.0" g gpu
check "gpu: ...an Incus that does not say what the box has: not started" 1 "cannot see whether work has a card" gpu_env FAKE_FAILS='config show *' "$GT/bin/box" start work --no-wait
printf 'address=0000:03:00.0\ntype=pci\n' > "$GH/inst/work/devices/audio"
check "gpu: ...nor with another PCI device listed before the card" 1 "Put it right" g start work
rm "$GH/inst/work/devices/audio"
check "gpu give: ...and puts it right" 0 "work has the card" g gpu give work
check "gpu: ...so that it starts" 0 "started work" g start work
rm -rf "$GH/sys/bus/pci/devices/0000:08:00.0"; echo Stopped > "$GH/inst/work/status"
check "gpu: start with a card that is gone: take, not give" 1 "it is not in this host any more. Put it right: box gpu take 08:00.0" g start work
check "gpu: a given card that is gone is listed" 0 "it is not in this host any more" g gpu
check "gpu take: ...and forgotten on request" 0 "no longer kept for boxes" g gpu take
check "gpu take: ...the box is free of it" 0 "root" ls "$GH/inst/work/devices"
check "gpu: a host without a card" 1 "no NVIDIA card" g gpu
check "gpu: ...starts a box without asking about cards" 0 "started work" g start work
check "gpu: ...really" 1 "" grep -E 'config show|all-projects' "$GH/log"
check "gpu: nothing hung in all of this either" 1 "" grep . "$GH/crimes"

# A card given by hand is shown, and not touched.
by_hand() { gpu_host_new; printf '%s\n' "${@:3}" > "$GH/inst/$1/devices/$2"; }
by_hand work mygpu pci=0000:08:00.0 type=gpu
check "gpu: a card given by hand is listed as that" 0 "given by hand (device 'mygpu', project default); work is stopped, the card's driver is nvidia" g gpu
check "gpu give: ...is refused, with the commands" 1 "incus --project default config device remove work mygpu" g gpu give lab
check "gpu give: ...and what comes after" 1 "then run this again" g gpu give lab
check "gpu give: ...also to the box that has it" 1 "config device remove work mygpu" g gpu give work
check "gpu take: ...too" 1 "config device remove work mygpu" g gpu take 08:00.0
check "gpu: ...changing nothing" 0 "" gpu_untouched
for k in "address=0000:08:00.1 type=pci" "address=08:00.0 type=pci" "id=1 type=gpu" "type=gpu" "gputype=physical pci=08:00.0 type=gpu"; do
  # shellcheck disable=SC2086  # one word a line
  by_hand work gpu $k
  check "gpu give: refused by any other form: $k" 1 "config device remove work gpu" g gpu give lab
done
by_hand work amd gputype=physical type=gpu vendorid=1002
check "gpu give: a card of another make is none of its business" 0 "lab has the card" g gpu give lab
by_hand work net address=0000:03:00.0 type=pci
check "gpu give: another PCI device is none of its business" 0 "work has the card" g gpu give work
by_hand work gpu gputype=physical pci=0000:08:00.0 type=gpu; : > "$GH/inst/work/box"
check "gpu give: an instance that is no box" 1 "config device remove work gpu" g gpu give lab
by_hand work gpu gputype=physical pci=0000:08:00.0 type=gpu; gpu_env incus start work; : > "$GH/crimes"
check "gpu give: box's own form by hand, running: taken over with a restart" 1 "box gpu give work 08:00.0 --restart" g gpu give work
check "gpu: ...restart of it alone is refused" 1 "box gpu give work 08:00.0 --restart" g restart work
check "gpu give --restart: ...taken over" 0 "work has the card" g gpu give work --restart
check "gpu give --restart: ...kept from now on" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
gq down work
check "gpu give --restart: ...over a stop" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
cp "$GH/inst/work/devices/gpu" "$GH/inst/lab/devices/gpu"
check "gpu: a card in two boxes is said" 0 "lab,work           more than one has it" g gpu
gq start work
check "gpu: ...the second is not started" 1 "so has work, which is running" g start lab
check "gpu give: ...the stopped one of the two: --restart, for the one that runs" 1 "box gpu give lab 08:00.0 --restart" g gpu give lab
check "gpu take: ...likewise" 1 "work has 08:00.0 and is running" g gpu take
gq down work
check "gpu give: ...both stopped, it leaves the one that is named" 0 "lab has 08:00.0 no more" g gpu give work
check "gpu give: ...really" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
cp "$GH/inst/work/devices/gpu" "$GH/inst/lab/devices/gpu"
check "gpu take: ...it takes it off both" 0 "work has 08:00.0 no more" g gpu take
check "gpu take: ...really" 0 "nvidia (null) 0 " gpu_state
check "gpu: ...and none was" 1 "" grep . "$GH/crimes"

# ---------------------------------------------------------------------------
# box gpu, the other commands: a card stays with the box that has it.
gpu_host_new; gq gpu give work; mkdir -p "$GH/inst/work/snaps/with" "$GH/inst/work/snaps/bare" "$GH/inst/lab/snaps/with"
cp "$GH/inst/work/devices/"* "$GH/inst/work/snaps/with/"; cp "$GH/inst/work/devices/"* "$GH/inst/lab/snaps/with/"; cp "$GH/inst/work/devices/root" "$GH/inst/work/snaps/bare/"
check "restore: a snapshot without the card that the box has" 1 "Take it off first, restore, and give it again" g restore work bare --force
check "restore: ...a snapshot with a card that the box does not have" 1 "box new --name <new> --from lab/with" g restore lab with --force
check "restore: ...changing nothing" 1 "" grep 'snapshot restore' "$GH/log"
check "restore: the same card in both" 0 "restored work to with" g restore work with --force
check "restore: ...really" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
gq start work; gq start lab
check "restore: a running box with a card is stopped first" 1 "box down work" g restore work with --force
check "restore: ...a snapshot that is not there is Incus's to refuse" 1 "Instance snapshot not found" g restore lab nix --force
check "rm: a running box with a card is stopped first" 1 "box down work" g rm work --force
check "rm: ...or when Incus does not say whether it has one" 1 "nothing was removed" gpu_env FAKE_FAILS='config show *' "$GT/bin/box" rm work --force
check "rm: ...it is still there" 0 "Running" cat "$GH/inst/work/status"
# shellcheck disable=SC2016  # expands in there
check "export: a box with a card" 1 "work has a graphics card or PCI device, and 'box import' would refuse the file" bash -c '"$@"' _ env BOX_GPU_ROOT="$GH" FAKE_UID=1000 FAKE_GROUPS=incus-admin PATH="$GB:$SHIMDIR:$NOSUDO" bash -c '"$1" down work >/dev/null; "$1" export work "$2"' _ "$GT/bin/box" "$GW/x.tar.gz"
check "export: ...names the way" 1 "box gpu take" g export work "$GW/x.tar.gz"
gq down lab
# With an extra disk (#340) beside the card, both are named at once.
printf 'pool=default\nsource=data\ntype=disk\n' > "$GH/inst/work/devices/data"
check "export: a card and an extra disk: the card" 1 "work has a graphics card or PCI device" g export work "$GW/x.tar.gz"
check "export: ...and the disk" 1 "work has an extra disk" g export work "$GW/x.tar.gz"
check "restore: a card and an extra disk that the snapshot has not: the card" 1 "work has another graphics card or PCI device now" g restore work bare --force
check "restore: ...and the disk" 1 "work has the extra disks: data" g restore work bare --force
check "restore: ...changing nothing" 1 "" grep 'snapshot restore' "$GH/log"
g_disk() { DISK_VM=1 DISK_VOLS="default/data=10" g "$@"; }
check "info: names the card" 0 "CARD       0000:08:00.0" g_disk info work
check "info: ...and the disk" 0 "data" g_disk info work
gq start work
check "disk take: a box with a card is stopped and started again" 0 "data is with nobody now" g_disk disk take data --restart
check "disk take: ...gently, the disk off in between" 0 "incus stop work --timeout 300>incus config device remove work data>incus start work" gpu_order 'incus (stop|start|config device remove) .*'
printf 'pool=default\nsource=data\ntype=disk\n' > "$GH/inst/work/devices/data"
echo x > "$GH/etc/box/was"; mv "$GH/etc/box/gpus" "$GH/etc/box/was"
check "disk take: a card that box start would refuse: refused before the stop" 1 "Nothing was changed" g_disk disk take data --restart
check "disk take: ...changing nothing" 0 "" gpu_untouched
mv "$GH/etc/box/was" "$GH/etc/box/gpus"; gq down work
check "export: a snapshot with a card" 1 "these snapshots of lab have a graphics card or PCI device, and 'box import' would refuse the file: with" g export lab "$GW/x.tar.gz"
check "export: ...goes without the snapshots" 0 "exported lab" g export lab "$GW/x.tar.gz" --instance-only
# The parts of 'box new --from' that deal with the card.
# shellcheck disable=SC2016  # the script's own text
{ echo 'remote=""'; grep -E '^(GPU_ROOT|GPU_LOCK|SOCKET_DEV)=' "$BOX"
  echo '. "$1/host/disk.sh"; masked=(); size=""; disk_for_clone() { :; }'
  sed -n '/^bounded() {/,/^}/p; /^client_project() {/,/^}/p; /^gpu_used() {/,/^}/p; /^hardware_of() {/,/^}/p; /^extra_disks() {/,/^}/p; /^leave_devices() {/,/^}/p' "$BOX"
  echo 'die() { echo "box: $*" >&2; exit 1; }; one() { copyargs=()'
  sed -n '/^    local d hardware disks$/,/^    incus copy/p; /^    leave_devices "$instance"/p' "$BOX"; echo '}; one'; } > "$GW/clone"
gpu_clone() { gpu_env srcref="$1" src="$1" snap="" instance=copy bash "$GW/clone" "$GT"; }
check "clone: leaves the card and an extra disk with their box, and says so" 0 "not taken along: data gpu" gpu_clone work
check "clone: ...the copy itself was made without" 0 "" grep -q '^incus copy .*-d gpu,type=none -d data,type=none' "$GH/log"
check "clone: ...it has neither" 0 "root" ls "$GH/inst/copy/devices"
check "clone: ...really" 0 "vfio-pci vfio-pci 1 work:gpu" gpu_state
rm -r "$GH/inst/copy"
check "clone: ...of a snapshot too" 0 "not taken along: gpu" gpu_clone lab/with
rm -r "$GH/inst/copy"
cp -r "$GH/inst/work" "$GH/was"
check "rm: says whose the card is now" 0 "its card 08:00.0 is with nobody now. Back to the host: box gpu take 08:00.0" g rm work --force
cp -r "$GH/was" "$GH/inst/work"
check "rm: ...and an extra disk" 0 "its extra disks are with nobody now, and keep their data: data" g rm work --force
check "rm: ...it is not cut off by force" 1 "" grep -q 'delete -f' "$GH/log"
# shellcheck disable=SC2016  # expands in there
check "rm: ...of a box without a card nothing is said" 1 "" bash -c 'grep card <<<"$1"' _ "$(g rm lab --force)"

# ---------------------------------------------------------------------------
# box gpu, and the boxes of granted users: each in a project of its own.
# ---------------------------------------------------------------------------
gpu_granted() { gpu_host_new; gpu_box dev Stopped virtual-machine user-1001; gpu_box two Stopped virtual-machine user-1001; gpu_box dev Stopped virtual-machine user-1002; gpu_box ci Stopped virtual-machine user-1002; }
gpu_may() { local p; for p in "$GH"/proj/*; do echo "${p##*/}=$(cat "$p/gpu")"; done | paste -sd' '; }
g_as() { local UID_NOW="$1"; shift; GROUPS_NOW=incus FAKE_NO_SUDO=1 g "$@"; }
gpu_granted; GROUPS_NOW=incus; UID_NOW=1001
check "gpu give: a granted user with sudo names their own box as ever" 0 "box: two has the card 08:00.0" g gpu give two
check "gpu give: ...in their project" 0 "vfio-pci vfio-pci 1 user-1001/two:gpu" gpu_state
check "gpu give: ...which may have cards now, and no other" 0 "user-1001=allow user-1002=block" gpu_may
check "gpu give: ...opened before the device, after the claim" 0 "/sys/bus/pci/drivers_probe>incus project set>incus config device add" gpu_order '/sys/bus/pci/drivers_probe|incus project set|incus config device add'
check "gpu: ...listed as they know it" 0 " two                stopped" g gpu
check "gpu give: somebody else's box is not taken by its name alone" 1 "box:   box gpu give user-1002/ci" g gpu give ci --restart
check "gpu give: ...changing nothing" 0 "" gpu_untouched
check "gpu give: ...what is on two sides is their own" 0 "box: dev has the card" g gpu give dev
check "gpu give: ...really" 0 "vfio-pci vfio-pci 1 user-1001/dev:gpu" gpu_state
unset GROUPS_NOW UID_NOW
check "gpu: an admin sees whose it is" 0 "user-1001/dev      stopped" g gpu
check "gpu give: ...what that opens is said" 0 "the user of user-1002 can attach any graphics card of this host" g gpu give user-1002/ci
check "gpu give: ...a move between projects closes the one that it leaves" 0 "user-1001=block user-1002=allow" gpu_may
gq gpu give user-1001/two
check "gpu give: ...closed before the other gets it" 0 "incus config device remove>incus project set local:user-1002 restricted.devices.gpu=block>incus project set local:user-1001 restricted.devices.gpu=allow>incus config device add" \
  gpu_order 'incus (config device (add|remove)|project set [^ ]* restricted.devices.gpu=[a-z]+)'
check "gpu give: a bare name is no other project's box, for an admin too" 1 "box:   box gpu give user-1001/dev" g gpu give dev
check "gpu give: ...every one is named" 1 "box:   box gpu give user-1002/dev" g gpu give dev
check "gpu give: ...changing nothing" 0 "" gpu_untouched
check "gpu give: ...said which" 0 "user-1001/two has 08:00.0 no more" g gpu give user-1001/dev
gpu_box ci Stopped
check "gpu give: ...with one of that name of their own, it is that" 0 "box: ci has the card" g gpu give ci
check "gpu give: ...no granted project may then" 0 "user-1001=block user-1002=block" gpu_may
check "gpu give: ...and back" 0 "user-1001/dev has the card" g gpu give user-1001/dev
check "gpu: the user starts it" 0 "started dev" g_as 1001 start dev
check "gpu: ...restarts it" 0 "restarted dev" g_as 1001 restart dev
check "gpu: ...cannot take the card" 1 "Nothing was changed" g_as 1001 gpu take --restart
check "gpu: ...nor give it" 1 "Nothing was changed" g_as 1001 gpu give two --restart
check "gpu: ...rm of it, running: stopped first" 1 "box down dev" g_as 1001 rm dev --force
check "gpu take: of a granted user's box" 0 "user-1001 can attach no graphics card any more" g gpu take --restart
check "gpu take: ...really" 0 "user-1001=block user-1002=block" gpu_may
check "gpu take: ...the box runs again" 0 Running cat "$GH/proj/user-1001/inst/dev/status"
gq gpu give user-1001/two; mkdir "$GH/proj/user-1001/inst/two/snaps/old"; cp "$GH/proj/user-1001/inst/two/devices/"* "$GH/proj/user-1001/inst/two/snaps/old/"
check "gpu: the user restores a snapshot of the time with the card" 0 "restored two to old" g_as 1001 restore two old --force
gq gpu take
check "gpu: ...its restore is refused after that" 1 "Nothing was changed" g_as 1001 restore two old --force
gq gpu give user-1001/two; gpu_reboot; gpu_env modprobe nvidia-drm
check "gpu: the user's start with the host's driver on the card" 1 "it is not kept for it" g_as 1001 start two
gq gpu give user-1001/two; g_as 1001 start two >/dev/null; g_as 1001 down two >/dev/null; gpu_sound on
check "gpu: ...and with a sound device open, without root to see whose" 1 "Who can use sudo sees which" g_as 1001 start two
gpu_sound off
check "gpu: ...and with none: no root needed" 0 "started two" g_as 1001 start two
g_as 1001 down two >/dev/null
gpu_box two Stopped virtual-machine user-1002; cp "$GH/proj/user-1001/inst/two/devices/gpu" "$GH/proj/user-1002/inst/two/devices/"; g_as 1001 start two >/dev/null
check "gpu: start of a box with a card that another project's box of that name runs with" 1 "so has user-1001/two, which is running" env INCUS_PROJECT=user-1002 BOX_GPU_ROOT="$GH" FAKE_UID=1000 FAKE_GROUPS=incus-admin PATH="$GB:$SHIMDIR:$NOSUDO" "$GT/bin/box" start two --no-wait
rm -r "$GH/proj/user-1002/inst/two"; g_as 1001 down two >/dev/null; rm -r "$GH/proj/user-1001/inst/two"
check "doctor: a project that is still open after its box went" 1 "user-1001 may attach any graphics card of this host, and none of its boxes has one" gpu_env bash "$GT/drill/doctor.sh"
check "gpu take: ...is closed by the next command" 0 "user-1001 can attach no graphics card any more" g gpu take
echo allow > "$GH/proj/user-1002/gpu"
check "gpu take: ...also when the host has the card already" 0 "user-1002 can attach no graphics card any more" g gpu take
gq gpu give user-1001/dev --restart
# shellcheck disable=SC2016  # expands in there
gpu_revoke() { sed -n '/^if .*gpu.lock" \] && has_project; then/,/^fi/p' "$ROOT/host/revoke-user.sh" > "$GT/host/revoke-part.sh"; gpu_env bash -c 'purge=1; project=$2; has_project() { :; }; . "$1"; echo went on' "$GT/host/x" "$GT/host/revoke-part.sh" "$1"; }
check "revoke --purge: a box with a card" 1 "dev in user-1001 has a graphics card or PCI device" gpu_revoke user-1001
check "revoke --purge: ...of another project does not count" 0 "went on" gpu_revoke user-1002
# shellcheck disable=SC2016  # expands in there
gpu_grant() { sed -n '/^if err=.*restricted.devices.gpu=block/,/^fi/p' "$ROOT/host/grant-user.sh" > "$GT/host/grant-part.sh"; gpu_env bash -c 'set -e; user=u; project=$2; here=$3; . "$1"' _ "$GT/host/grant-part.sh" "$1" "$GT"; }
check "grant: with a card in the project it says what stays open" 0 "u can attach any graphics card of this host" gpu_grant user-1001
check "grant: ...and leaves it" 0 "user-1001=allow" gpu_may
echo allow > "$GH/proj/user-1002/gpu"
printf 'gputype=physical\npci=0000:0b:00.0\ntype=gpu\n' > "$GH/proj/user-1002/inst/dev/devices/mine"
check "grant: a card that box did not give is in the way: it fails and names it (#346)" 1 'Invalid device "mine" on virtual-machine "dev"' gpu_grant user-1002
check "doctor: ...and names the project (#346)" 1 "user-1002 may attach any graphics card of this host, and none of its boxes has one of 'box gpu'" gpu_env bash "$GT/drill/doctor.sh"
# shellcheck disable=SC2016  # expands in there
check "doctor: ...not the one with a card of 'box gpu' (#346)" 1 "" bash -c 'grep "user-1001 may attach" <<<"$1"' _ "$(gpu_env bash "$GT/drill/doctor.sh" 2>&1)"
rm "$GH/proj/user-1002/inst/dev/devices/mine"
check "grant: closes what incus-user opened" 0 "none may be attached" gpu_grant user-1002
check "grant: ...really" 0 "user-1002=block" gpu_may
# shellcheck disable=SC2016  # expands in there
check "grant: an Incus that does not answer ends it" 1 "could not close the graphics cards" gpu_env FAKE_DEAD=1 bash -c 'set -e; user=u; project=user-1002; here=$2; . "$1"' _ "$GT/host/grant-part.sh" "$GT"
check "gpu: nothing hung in all of this" 1 "" grep . "$GH/crimes"

# What is in the way of closing a project is named, and the card stays with nobody.
gpu_granted; gq gpu give user-1001/dev; as_user_does() { gpu_env FAKE_UID=1001 FAKE_GROUPS=incus "$GB/incus" "$@"; }
as_user_does profile device add free gpu gpu gputype=physical pci=0000:08:00.0
check "gpu take: a profile with a card is named" 1 'profile "free"' g gpu take
check "gpu take: ...and the card is with nobody" 0 "vfio-pci vfio-pci 1 " gpu_state
rm -r "$GH/proj/user-1001/profiles"
check "gpu take: ...with that gone it goes on" 0 "the host has 08:00.0 again" g gpu take
check "gpu take: ...and all is closed" 0 "user-1001=block user-1002=block" gpu_may
mkdir -p "$GH/profiles/cards"; printf 'gputype=physical\npci=0000:08:00.0\ntype=gpu\n' > "$GH/profiles/cards/gpu"; echo cards > "$GH/inst/lab/profile"
check "gpu: a card from a profile is not box's" 0 "given by hand" g gpu
check "gpu take: ...and left alone, with the way" 1 "profile device remove <one of its profiles> gpu" g gpu take
check "gpu: ...at a start it counts" 1 "it is not kept for it" g start lab
echo Running > "$GH/inst/lab/status"
check "rm: a card from a profile counts as well" 1 "box down lab" g rm lab --force
gpu_granted; printf 'path=/x\ntype=disk\n' > "$GH/proj/user-1001/inst/dev/devices/gpu"
check "gpu give: another device of that name is seen before a box stops" 1 "has another device that is called 'gpu'" g gpu give user-1001/dev --restart
check "gpu give: ...changing nothing" 0 "" gpu_untouched
rm "$GH/proj/user-1001/inst/dev/devices/gpu"
check "gpu give: Incus refuses the device" 1 "nobody has 08:00.0 now" gpu_env FAKE_FAILS='config device add *' "$GT/bin/box" gpu give user-1001/dev
check "gpu give: ...the project is closed again" 0 "user-1001=block user-1002=block" gpu_may
gq gpu give user-1001/dev; mkdir "$GH/proj/user-1001/inst/dev/snaps/old"; cp "$GH/proj/user-1001/inst/dev/devices/"* "$GH/proj/user-1001/inst/dev/snaps/old/"; gq gpu take
UID_NOW=1001 GROUPS_NOW=incus
check "clone: a granted user keeps the data of such a snapshot, without the card" 0 "not taken along: gpu" gpu_clone dev/old
unset UID_NOW GROUPS_NOW
# shellcheck disable=SC2016  # expands in there
check "clone: ...really, in a project that is closed" 0 "root user-1001=block user-1002=block" bash -c 'echo $(ls "$1") "$2"' _ "$GH/proj/user-1001/inst/copy/devices" "$(gpu_may)"
check "restore: ...in place it is refused, and that way is named" 1 "box new --name <new> --from dev/old" g_as 1001 restore dev old --force
check "gpu tests: ...so it is by Incus itself, as the project is closed" 1 "GPU devices are forbidden" as_user_does snapshot restore dev old
rm "$GH/proj/user-1001/inst/dev/devices/"*; printf 'gputype=physical\npci=0000:08:00.0\ntype=gpu\n' > "$GH/proj/user-1001/inst/dev/devices/x;reboot|1"
check "gpu: a device's name is no part of a command that is shown (#332)" 1 "config device remove dev x?reboot?1" g gpu take
# shellcheck disable=SC2016  # expands in there
check "gpu tests: a granted user sees no other project" 1 "" bash -c 'grep user-1002 <<<"$1"' _ "$(as_user_does query "local:/1.0/instances?recursion=1&all-projects=true")"

# ---------------------------------------------------------------------------
# box gpu, while the user of a granted project acts: at each call that box makes to
# Incus, in a run of its own. No run may report success with the card in a second
# box, or with a project open that has no card.
# ---------------------------------------------------------------------------
gpu_before() {   # gpu_before <flow>: the host where it begins; every run gets a copy
  local GH="$GW/before-$1"
  gpu_granted; echo used > "$GH/proj/user-1001/inst/two/profile"; echo Running > "$GH/proj/user-1001/inst/dev/status"
  case "$1" in
    from) gq gpu give user-1002/ci ;;
    take|move|same)
      gq gpu give user-1001/dev --restart
      mkdir "$GH/proj/user-1001/inst/dev/snaps/old"; cp "$GH/proj/user-1001/inst/dev/devices/"* "$GH/proj/user-1001/inst/dev/snaps/old/" ;;
  esac
}
gpu_beside() {   # gpu_beside <flow> <what> <n>: 0 with one word, 1 with what is wrong, 9 when box made fewer calls
  local GH="$GW/user-$1-${2//+/-}-$3" was="$GW/before-$1" does to="" rc=0 has p out l
  cp -a "$was" "$GH"
  while read -r l p; do ln -sfn "$GH${p#"$was"}" "$l"; done < <(find "$GH" -lname "$was/*" -printf '%p %l\n')
  case "$1" in
    give|from) does=(give user-1001/dev); to=user-1001/dev ;;
    take) does=(take) ;;
    move) does=(give user-1002/ci); to=user-1002/ci ;;
    same) does=(give user-1001/two); to=user-1001/two ;;
  esac
  : > "$GH/crimes"; : > "$GH/calls"
  out="$(gpu_env FAKE_USER="$3 $2" "$GT/bin/box" gpu "${does[@]}" --restart --no-wait 2>&1)" || rc=$?
  [ "$(grep -c x "$GH/calls")" -ge "$3" ] || { rm -rf "$GH"; return 9; }
  has="$(gpu_env bash "$GT/host/gpu.sh" holders | awk -F'|' '$7 == "0000:08:00.0" { print $1 "/" $2 }' | paste -sd' ')"
  if [ "$rc" -eq 0 ]; then
    [ "$has" = "$to" ] || { echo "call $3: success, and the card is in: ${has:-none}"; return 1; }
    for p in "$GH"/proj/*; do
      [ "$(cat "$p/gpu")" = block ] || [[ "$to" == "${p##*/}/"* ]] || { echo "call $3: success, and ${p##*/} is open"; return 1; }
    done
  elif [ -n "$has" ] && [ "$(gpu_state | cut -d' ' -f1)" = nvidia ]; then echo "call $3: refused, with the host's driver on the card of $has"; return 1; fi
  [ ! -s "$GH/crimes" ] || { echo "call $3: $(cat "$GH/crimes")"; return 1; }
  if ! grep -qs '^did' "$GH/user"; then echo no; elif [ "$rc" -eq 0 ]; then echo fine; else echo refused; fi
  [ -z "${GPU_SAYS:-}" ] || printf '%s\n' "== $1 $2 $3 rc $rc" "$out" >> "$GPU_SAYS"
  rm -rf "$GH"
}
gpu_sweep() {   # gpu_sweep <flow> <what>: every call there is, four at once
  local n=0 k o="$GW/sweep-$1-${2//+/-}" end="$GW/last-$1-${2//+/-}"
  : > "$o"; [ -e "$GW/before-$1" ] || gpu_before "$1"
  while [ ! -e "$end" ]; do
    for k in 1 2 3 4; do
      n=$((n + 1)); ( rc=0; w="$(gpu_beside "$1" "$2" "$n")" || rc=$?; case "$rc" in 0) echo "$w" >> "$o" ;; 9) : > "$end" ;; *) echo "BAD $w" >> "$o" ;; esac ) &
    done; wait
    [ "$n" -lt 80 ] || break
  done
  ! grep BAD "$o" || return 1
  echo "$1, $2: $(grep -c . "$o") calls: $(grep -c no "$o") times Incus did not let the user, $(grep -c refused "$o") times box said so, $(grep -c fine "$o") times it came out right"
}
for k in "take copy" "move other-name" "same copy" "take profile"; do
  # shellcheck disable=SC2086  # two words
  check "gpu: the user acts beside it ($k)" 0 " times box said so" gpu_sweep $k
done

# doctor, teardown, uninstall.
gpu_doctor() { ( gpu_env bash "$GT/drill/doctor.sh" 2>&1 | sed -n '/^Graphics cards/,/^$/p' ); }
gpu_host_new
# shellcheck disable=SC2016  # expands in there
check "doctor: says nothing of cards where none is given" 1 "" bash -c 'grep . <<<"$1"' _ "$(gpu_doctor)"
gq gpu give work
check "doctor: a kept card" 0 "OK    0000:08:00.0 is kept for boxes (now: work)" gpu_doctor
mv "$GH/etc/box/gpus" "$GH/etc/box/was"; mv "$GH/inst/work/devices/gpu" "$GH/dev-was"
check "doctor: ...one left between the two" 0 "was left between the host and a box" gpu_doctor
mv "$GH/etc/box/was" "$GH/etc/box/gpus"; mv "$GH/dev-was" "$GH/inst/work/devices/gpu"; rm "$GH/enabled"
check "doctor: ...without its service" 0 "DIRTY box-gpu.service is not-found" gpu_doctor
cp "$GH/inst/work/devices/gpu" "$GH/inst/lab/devices/gpu"
check "doctor: ...in two boxes" 0 "DIRTY 0000:08:00.0 is in more than one box: lab work" gpu_doctor
rm "$GH/inst/lab/devices/gpu" "$GH/sys/bus/pci/devices/0000:08:00.0/iommu_group"
check "doctor: ...without an IOMMU" 0 "DIRTY 0000:08:00.0 was given to boxes, but this host has no IOMMU" gpu_doctor
gpu_host_new; gq gpu give work; gpu_reboot; gpu_env modprobe nvidia-drm
check "doctor: ...with the host's driver" 0 "its driver is nvidia: starting a box with it could hang the host" gpu_doctor
mkdir -p "$GH/sys/module/vfio_iommu_type1/parameters"; echo Y > "$GH/sys/module/vfio_iommu_type1/parameters/allow_unsafe_interrupts"
check "doctor: ...with unsafe interrupts" 0 "allow_unsafe_interrupts is on" gpu_doctor
rm -r "$GH/sys/bus/pci/devices/0000:08:00.0"
check "doctor: ...gone" 0 "but it is not in this host any more" gpu_doctor
: > "$GH/log"
# Of what removes a host only the refusal itself is run here, never the rest.
gpu_refusal() {   # gpu_refusal <file> <a pattern of its first line>
  sed -n "/$2/,/^fi/p" "$ROOT/$1" > "$GT/host/refusal.sh"
  [ -s "$GT/host/refusal.sh" ] || return 9
  # shellcheck disable=SC2016  # expands in there
  gpu_env here="$GT/host" bash -c 'fail() { echo "$1"; exit 1; }; . "$0"; echo went on' "$GT/host/refusal.sh"
}
gpu_first() {   # gpu_first <file> <pattern> <pattern>: the one stands before the other
  local a b; a="$(grep -nm1 -- "$2" "$ROOT/$1")" && b="$(grep -nm1 -- "$3" "$ROOT/$1")" && [ "${a%%:*}" -lt "${b%%:*}" ]
}
# shellcheck disable=SC2016  # expands in there
check "teardown-host: a card that is still given is taken back first" 1 "  box gpu take 0000:08:00.0" gpu_refusal host/teardown-host.sh '^cards='
# shellcheck disable=SC2016  # expands in there
check "teardown-host: ...before anything is removed" 0 "" gpu_first host/teardown-host.sh '^cards=' '^ *incus delete\|^rm -'
check "uninstall --everything: a card that is still given is taken back first" 1 "  box gpu take 0000:08:00.0" gpu_refusal host/uninstall.sh '^cards='
check "uninstall --everything: ...before anything is looked at" 0 "" gpu_first host/uninstall.sh '^cards=' '^read_incus()'
echo 'exit 1' > "$GT/host/gpu.was"; mv "$GT/host/gpu.sh" "$GT/host/gpu.keep"; mv "$GT/host/gpu.was" "$GT/host/gpu.sh"
check "uninstall --everything: ...nor is a card that nobody can see left behind (#332)" 1 "cannot see whether" gpu_refusal host/uninstall.sh '^cards='
mv "$GT/host/gpu.keep" "$GT/host/gpu.sh"; rm "$GH/etc/box/gpus"
# shellcheck disable=SC2016  # expands in there
check "teardown-host: ...none given, and it goes on" 0 "went on" gpu_refusal host/teardown-host.sh '^cards='
check "uninstall --everything: ...likewise" 0 "went on" gpu_refusal host/uninstall.sh '^cards='
gpu_host_new; gq gpu give work; rm "$GH/etc/box/gpus"   # as a give or take that was cut off leaves it
check "uninstall --everything: a card halfway counts too (#332)" 1 "  box gpu take 0000:08:00.0" gpu_refusal host/uninstall.sh '^cards='
rm "$GH/etc/box/gpu.lock"
check "uninstall --everything: ...but one that its owner put there does not (#332)" 0 "went on" gpu_refusal host/uninstall.sh '^cards='

# A host with a card where nobody has used 'box gpu' (#344): the other commands ask
# nothing about cards, of Incus or of the host, and leave everything as it is.
gpu_unused() {   # gpu_unused <log pattern that must not be there> <command...>
  local want="$1" was; shift
  was="$(find "$GH/etc" "$GH/usr" "$GH/sys" -printf '%p %l %s %T@\n' 2>/dev/null | sort)"
  g "$@" || { echo "rc $?"; return 1; }
  ! grep -E "$want" "$GH/log" || return 1
  [ "$was" = "$(find "$GH/etc" "$GH/usr" "$GH/sys" -printf '%p %l %s %T@\n' 2>/dev/null | sort)" ] || { echo "files changed"; return 1; }
}
gpu_host_new; rm "$GH/etc/box/gpu.lock"; mv "$GT/host/gpu.sh" "$GT/host/gpu.was"
# shellcheck disable=SC2016  # expands in there
echo 'echo "gpu.sh was run" >> "$BOX_GPU_ROOT/log"; exit 1' > "$GT/host/gpu.sh"
mkdir "$GH/inst/lab/snaps/s"; cp "$GH/inst/lab/devices/root" "$GH/inst/lab/snaps/s/"
asks='config show --expanded|gpu\.sh|\.gpu|gpu |^sudo|^rmmod|^modprobe|^systemctl|<-'
for k in "start lab" "restart lab" "start all" "restart all" "info lab" "list" "down all" "restore lab s --force" "export lab $GW/unused.tar.gz" "rm lab --force"; do
  # shellcheck disable=SC2086  # words
  check "gpu unused: box ${k%% /*}: nothing about cards" 0 "" gpu_unused "$asks" $k
done
check "gpu unused: rm goes as ever" 0 "" grep -qx 'incus delete -f lab' "$GH/log"
gpu_clone_unused() { : > "$GH/log"; gpu_clone work && grep -q '^incus copy' "$GH/log" && ! grep -E 'config show --expanded|type=none|gpu' "$GH/log"; }
check "gpu unused: a clone: nothing about cards" 0 "" gpu_clone_unused
gpu_box dev Stopped virtual-machine user-1001; echo allow > "$GH/proj/user-1001/gpu"
check "gpu unused: grant closes the cards all the same (#346)" 0 "none may be attached" gpu_grant user-1001
check "gpu unused: ...really" 0 "user-1001=block" gpu_may
check "gpu unused: revoke --purge asks nothing" 0 "went on" gpu_revoke user-1001
: > "$GH/log"
check "gpu unused: doctor says nothing of cards" 1 "" grep -iE 'graphics|gpu' <(gpu_env bash "$GT/drill/doctor.sh" 2>&1)
# shellcheck disable=SC2016  # expands in there
check "gpu unused: ...and only for what the grant closes" 1 "" bash -c 'grep gpu "$1" | grep -v "project get user-1001 restricted.devices.gpu"' _ "$GH/log"
mv "$GT/host/gpu.was" "$GT/host/gpu.sh"
echo allow > "$GH/proj/user-1001/gpu"
check "gpu unused: doctor names a granted project that is open (#346)" 1 "user-1001 may attach any graphics card of this host" gpu_env bash "$GT/drill/doctor.sh"
gpu_box dev Running virtual-machine user-1001; printf 'gputype=physical\npci=0000:08:00.0\ntype=gpu\n' > "$GH/proj/user-1001/inst/dev/devices/mine"
check "gpu unused: ...also where its user has attached one (#346)" 1 "user-1001 may attach any graphics card of this host" gpu_env bash "$GT/drill/doctor.sh"
rm "$GH/proj/user-1001/inst/dev/devices/mine"
check "gpu unused: the list makes no file" 0 "" gpu_unused 'sudo|<-|rmmod|modprobe' gpu
# shellcheck disable=SC2016  # expands in there
check "import: a card is refused, in box's own form too" 0 "device gpu: gputype=physical pci=0000:08:00.0 type=gpu" bash -c '
  eval "$(sed -n "/^foreign_config() {/,/^}/p; /^strip_ansi() {/,/^}/p" "$1")"
  printf "{\n\t\"config\": {},\n\t\"devices\": {\n\t\t\"gpu\": {\n\t\t\t\"gputype\": \"physical\",\n\t\t\t\"pci\": \"0000:08:00.0\",\n\t\t\t\"type\": \"gpu\"\n\t\t}\n\t}\n}\n" | foreign_config' _ "$BOX"
rm -rf "$GW"

echo "---"
echo "$PASS passed, $FAIL failed"
# shellcheck disable=SC2031  # that PATH was the subshell's
rm -rf "$SHIMDIR" "$NOSUDO" "$BOX_GPU_ROOT"
[ "$FAIL" -eq 0 ]
