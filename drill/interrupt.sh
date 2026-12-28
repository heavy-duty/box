# shellcheck shell=bash
# Sourced by the scripts of the drill and by doctor.sh, which call sudo as they go.
# ^C ends the script, also where the command that it hits catches it and only fails,
# as 'incus stop' does, and the script would go on after a failure (#312).
trap 'exit 130' INT
# sudo gives its command a terminal of its own, so a ^C there ends that command and
# is not seen here. Pass it on to all that the terminal would have sent it to.
sudo() {
  local rc=0
  command sudo "$@" || rc=$?
  [ "$rc" -ne 130 ] || kill -INT 0
  return "$rc"
}
# First in a cleanup or rollback, which a second ^C must not end halfway. sudo is
# the plain one from there on: with INT ignored, a 130 is not from a ^C.
no_interrupt() { trap '' INT; unset -f sudo; }
