# shellcheck shell=bash
# Sourced by teardown-host.sh, revoke-user.sh, uninstall.sh and drill/wipe.sh, which delete.
#
# This host's Incus is asked, in its default project, whatever the client has saved,
# and never for ever (#312).
export INCUS_PROJECT=default INCUS_REMOTE=local
# In the foreground, or ^C would reach the script and not the call.
incus() { timeout --foreground -k 5 120 incus "$@" </dev/null; }
# With all that is in it. Many large boxes take their time. 'project delete --force' asks on
# a terminal.
delete_project() { timeout --foreground -k 5 900 incus query --wait -X DELETE "/1.0/projects/$1?force=1" </dev/null; }   # delete_project <name as in a URL>
