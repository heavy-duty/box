# shellcheck shell=bash
# Sourced by the scripts that change the host (#331).
#
# as_root <script> <args...>: goes on when this is root, and else starts the script
# again as root, once, through sudo. So nothing is changed when sudo refuses. Of the
# environment only what is named here goes along; a yes goes as an argument.
as_root() {
  if [ "$(id -u)" -ne 0 ]; then
    command -v sudo >/dev/null ||
      { echo "box: this needs root, and 'sudo' was not found. Nothing was changed. Run it as root: bash $*" >&2; exit 1; }
    exec sudo -H --preserve-env=BOX_SUBNET,BOX_DNS,BOX_STORAGE_SOURCE,BOX_STORAGE_SIZE -- bash "$@"
  fi
  export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"   # for a root who came by a plain 'su'
  umask 022   # sudo keeps a stricter one
  client_conf
  # Also where the command that a ^C hits only fails, and the script would go on (#312).
  trap 'exit 130' INT
}

# A power cut soon after the first command of the Incus client leaves its settings empty, and
# then it refuses every command. It writes them anew where there are none (#362). One that
# is empty this moment may be another client's that is about to write (#363).
client_conf() {
  local conf="${INCUS_CONF:-${HOME:-/root}/.config/incus}/config.yml"
  [ ! -f "$conf" ] || [ -s "$conf" ] || find "$conf" -empty ! -newermt '5 seconds ago' -delete
}
