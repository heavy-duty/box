# shellcheck shell=bash
# Sourced by the scripts that change the host. ^C ends the script, also where the
# command that it hits catches it and only fails, as 'incus stop' does, and the
# script would go on after a failure (#312).
trap 'exit 130' INT
# sudo gives its command a terminal of its own, so a ^C there ends that command and
# is not seen here. Pass it on to all that the terminal would have sent it to.
sudo() {
  local rc=0
  command sudo "$@" || rc=$?
  [ "$rc" -ne 130 ] || kill -INT 0
  return "$rc"
}
