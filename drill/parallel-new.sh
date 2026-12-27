#!/usr/bin/env bash
# parallel-new.sh — does every box come up when several are made at once (#317)?
#
#   bash drill/parallel-new.sh                # 5 rounds of 4 VMs
#   bash drill/parallel-new.sh 10 6           # 10 rounds of 6
#   bash drill/parallel-new.sh 2 3 --container
#
# A new VM reboots itself once on its first boot, and Incus 7.0.x can still lose
# that reboot (#307). Run this on a host before trusting it with an Incus it has
# not had. Exit 0 means that every box came up. A box that needed box's own
# second start did come up; those are counted beside the verdict.
# The boxes are called cbpar-<round>-<n>, and are removed after each round.
set -uo pipefail

usage() { echo "usage: parallel-new.sh [<rounds> [<boxes at once>]] [--container]" >&2; exit 2; }
extra=() counts=()
for a in "$@"; do
  case "$a" in
    --container) extra=(--container) ;;
    *[!0-9]*|""|0*) usage ;;
    *) counts+=("$a") ;;
  esac
done
[ "${#counts[@]}" -le 2 ] || usage
rounds="${counts[0]:-5}"; width="${counts[1]:-4}"

have="$(incus list --format csv --columns n </dev/null)" || { echo "parallel-new: cannot read the list of instances" >&2; exit 2; }
if grep -q '^cbpar-' <<<"$have"; then
  echo "parallel-new: boxes of an earlier run are still here. Remove them first (box rm):" >&2
  grep '^cbpar-' <<<"$have" >&2
  exit 2
fi

logs="$(mktemp -d)" || exit 2
clear_round() {   # clear_round <round>
  local n
  for n in $(seq 1 "$width"); do box rm "cbpar-$1-$n" --force </dev/null >/dev/null 2>&1; done
}
trap 'kill $(jobs -p) 2>/dev/null; clear_round "$r"; exit 130' INT TERM

up=0 again=0
for r in $(seq 1 "$rounds"); do
  t0=$SECONDS pids=()
  for n in $(seq 1 "$width"); do
    box new --name "cbpar-$r-$n" --cpu 1 --memory 1GiB "${extra[@]}" >"$logs/$r-$n" 2>&1 </dev/null &
    pids+=($!)
  done
  ok=0
  for n in $(seq 1 "$width"); do
    if wait "${pids[n-1]}"; then
      ok=$((ok + 1))
    else
      echo "cbpar-$r-$n did NOT come up:"
      tail -n 15 "$logs/$r-$n" | sed 's/^/    /'
    fi
    ! grep -q 'Starting it once more (#307)' "$logs/$r-$n" || again=$((again + 1))
  done
  up=$((up + ok))
  echo "round $r: $ok of $width came up ($((SECONDS - t0))s)"
  clear_round "$r"
done

total=$((rounds * width))
echo "parallel-new: $up of $total came up; $again needed box's second start (#307)"
if [ "$up" -ne "$total" ]; then echo "logs: $logs"; exit 1; fi
rm -rf "$logs"
