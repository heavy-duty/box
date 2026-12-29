# shellcheck shell=bash
# Sourced by box-incus-update.sh, which restarts Incus, and by uninstall.sh, which ends it.
unit() { systemctl show -P "$1" "$2" 2>/dev/null || true; }

# What a restart of Incus would end, or wait for while no command works: the boxes with
# an open 'box shell', 'box exec' or console, and the tasks, an export say (#350). In
# every project, one a line. No answer is a failure and not "none". The upload before an
# import, of a box, a volume or an image, is no operation, nor is the download of an image
# or of an export that is done: the daemon holds the file open (#355).
running() {
  local ops pid
  ops="$(timeout -k 5 60 incus operation list local: --all-projects --format yaml </dev/null)" || return 1
  # By indentation: what stands under metadata, the session's own command, is deeper.
  awk '
    function done() { if (live && !token) print open ? (name == "" ? "a box that Incus does not name" : name) : (name == "" ? "" : name ": ") what; open = live = token = 0; name = "" }
    /^- /                { done() }
    /^(- |  )[a-z_]+:/   { part = substr($0, 3); sub(/:.*/, "", part) }
    /^(- |  )class: token$/ { token = 1 }   # one to join with can wait for days
    /^(- |  )description: /  { what = $0; sub(/^..description: /, "", what); open = what ~ /^(Executing command|Showing console)$/ }
    /^(- |  )status: (Running|Pending)$/ { live = 1 }
    part == "resources" && /- \/1.0\/instances\// {
      name = $0; sub(/.*\/instances\//, "", name)
      if (sub(/\?project=/, " (project ", name)) name = name ")" }
    END { done() }' <<<"$ops" | sort -u
  pid="$(unit MainPID incus.service)"
  find "${BOX_PROC:-/proc}/${pid:-0}/fd" -regextype posix-extended -lname '/var/lib/incus/*' -printf '%l\n' 2>/dev/null |
    awk '/^\/var\/lib\/incus\/(backups|images|isos)\// { print "the file of an import or export"; exit }' || true
}
