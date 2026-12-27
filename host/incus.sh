# shellcheck shell=bash
# Sourced by teardown-host.sh, revoke-user.sh and drill/wipe.sh, which delete.
#
# Incus is asked in its default project, whatever the client has saved, and never
# for ever (#312).
export INCUS_PROJECT=default
incus() { timeout -k 5 120 incus "$@" </dev/null; }
