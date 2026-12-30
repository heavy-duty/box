# shellcheck shell=bash
# Sourced by box-incus-update.sh, which restarts Incus, by uninstall.sh, which ends it, and
# by revoke-user.sh and teardown-host.sh, for how_to_end.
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

# How to end an export or import that Incus is at work on, as a sentence without its full stop.
# Incus cannot cancel one: 'incus export <box> - | sleep 9999' lasts for as long as its
# client does, and some seconds more (measured with 7.0.2, #364). A granted user is locked
# out before this, and all they run can go. Anybody else has a session here to lose, so of
# them only the clients are named, by their numbers.
how_to_end() {   # how_to_end <a granted user, or - for anybody else>...
  local who way="" skip=" " list
  for who; do
    # One in incus-admin is an admin, whatever else they were given.
    if [ "$who" = - ] || [ "$who" = root ] || [[ " $(id -nG "$who" 2>/dev/null) " == *" incus-admin "* ]]; then continue; fi
    skip+="$who "; way+="${way:+; }sudo pkill -KILL -u $who   (it ends all that $who runs)"
  done
  if [ "$(wc -w <<<"$skip")" -lt "$#" ]; then
    list="$(ps -eo pid=,user:32=,args= | LC_ALL=C awk -v skip="$skip" '
      $3 !~ /^(.*\/)?incus$/ || index(skip, " " $2 " ") { next }
      { pid = $1; user = $2; for (i = 4; $i ~ /^-/; i++) if ($i == "--project") i++
        if ($i == "storage") i += 2
        if ($i !~ /^(export|import)$/) next
        sub(/^ *[0-9]+ +[^ ]+ +/, ""); gsub(/[^ -~]/, "?")
        printf "%ssudo kill %s   (%s: %s)", (n++ ? "; " : ""), pid, user, substr($0, 1, 60) }')"
    way+="${way:+; }${list:-of an admin no such client runs on this host now, so it is on another one, or has just ended}"
  fi
  echo "An export or import lasts for as long as its client, and Incus cannot cancel it. What ends the client: $way"
}
