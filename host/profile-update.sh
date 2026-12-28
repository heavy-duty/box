# shellcheck shell=bash
# Sourced by setup-host.sh and grant-user.sh.
#
# Incus updates every instance that uses the profile, and refuses one that is
# busy, say still stopping (#318). Only that is waited out: ten tries, two
# seconds apart. The profile itself is saved even then, so a second try finds
# nothing to change and succeeds: it would hide an instance that failed for
# another reason, and so one such line ends it (doProfileUpdate, Incus 7.0.2).
profile_update() {   # profile_update <project> <the profile's YAML>
  local project="$1" busy='Instance is busy running a "' try err
  for try in 1 2 3 4 5 6 7 8 9 10; do
    if err="$(incus --project "$project" profile edit box-profile 2>&1 <<<"$2")"; then return 0; fi
    if [ "$try" -eq 10 ] || ! grep -qF "$busy" <<<"$err"; then break; fi
    if grep -F ' - Project: ' <<<"$err" | grep -vF "$busy" >/dev/null; then break; fi
    echo "profile: an instance in $project is busy, trying again ($try of 9)" >&2
    sleep 2
  done
  echo "could not update box-profile in $project:" >&2
  printf '%s\n' "$err" >&2
  return 1
}
