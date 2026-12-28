#!/usr/bin/env bash
# The host's half of 'box gpu'. bin/box does Incus's half, and holds the lock.
#
#   list               the NVIDIA cards, one a line        (needs no root)
#   holders            the instances that have a card      (needs no root)
#   check <address>    say what would stop a claim; changes nothing
#   sound <address>    fail while the host plays sound through the card
#   claim <address>    take the card from the host's driver, and keep it for boxes
#   release <address>  give it back to the host's driver
#   boot               claim every kept card again: box-gpu.service, at each boot
#   install            put that service in place
#
# A kept card is one line in /etc/box/gpus and stays on the driver vfio-pci, also
# while its box is down. Incus alone would give it back to the host at each stop.
#
# A live nvidia driver is never unbound from its card: it waits for its last user
# for ever, and whoever asked hangs with it. 'rmmod' refuses a driver in use.
set -euo pipefail

R="${BOX_GPU_ROOT:-}"   # the tests' fake host
pci="$R/sys/bus/pci"; record="$R/etc/box/gpus"
unit="$R/etc/systemd/system/box-gpu.service"; copy="$R/usr/local/sbin/box-gpu"
PATH="$PATH:/usr/sbin:/sbin"   # rmmod and modprobe, for a root who came by a plain 'su'
trap '' HUP PIPE   # a terminal that closes does not end this in the middle

echo() { builtin echo "$@" || true; }   # ...nor does a message that nobody can read

die() { echo "box: $*" >&2; exit 1; }
put() { printf '%s\n' "$1" | tee "$2" >/dev/null; }

driver_of() { local l; l="$(readlink "$pci/devices/$1/driver")" || return 0; echo "${l##*/}"; }
id_of() { local v d; v="$(cat "$pci/devices/$1/vendor")"; d="$(cat "$pci/devices/$1/device")"; echo "${v#0x}:${d#0x}"; }
kept_id() { [ ! -e "$record" ] || awk -v a="$1" '$1 == a { print $2 }' "$record"; }

cards() {   # the addresses of the NVIDIA cards in this host
  local d
  for d in "$pci"/devices/*; do
    [ -e "$d/class" ] || continue
    case "$(cat "$d/vendor") $(cat "$d/class")" in "0x10de 0x03"*) echo "${d##*/}" ;; esac
  done
}

name_of() {   # "GeForce RTX 4060 Ti", or the numbers where lspci is missing
  local n
  n="$(lspci -s "$1" 2>/dev/null | sed -n 's/.*\[\(.*\)\].*/\1/p')" || n=""
  echo "${n:-NVIDIA $(id_of "$1")}"
}

why_not() {   # why_not <address>: what is in the way of giving it, or nothing
  local a="$1" d="$pci/devices/$1" m others="" id
  id="$(kept_id "$a")"
  [ -e "$d" ] || { echo "it is not in this host any more"; return; }
  [ -z "$id" ] || [ "$id" = "$(id_of "$a")" ] || { echo "another card is in that slot now"; return; }
  # From the card itself. The file 'vendor' is what the kernel read at boot.
  if [ "$(od -An -tx1 -N2 "$d/config" | tr -d ' ')" = ffff ]; then
    echo "it does not answer. Restart the host; if that does not help, switch it off fully"; return
  fi
  if [ ! -e "$d/iommu_group" ]; then
    echo "this host has no IOMMU for it. Turn on VT-d (Intel) or AMD-Vi/IOMMU (AMD) in the BIOS"; return
  fi
  # Incus takes along the card's own functions (sound, USB-C). Anything else in
  # the group could be reached from the box. Bridges are no such device.
  for m in "$d"/iommu_group/devices/*; do
    case "${m##*/} $(cat "$m/class")" in "${a%.*}".*|*" 0x0604"*|*" 0x0600"*) continue ;; esac
    others="$others${others:+, }${m##*/}"
  done
  if [ -n "$others" ]; then echo "it shares its IOMMU group with $others (see: lspci -s ${others%%,*}). Another slot may help"; return; fi
  # A USB controller of the card's own: Incus takes that along as well.
  for m in "${d%.*}".*/usb*/[0-9]*-[1-9]*; do
    [ ! -e "$m" ] || { echo "a USB device is plugged into the card (${m##*/}). Unplug it"; return; }
  done
}

# 1: kept for boxes. half: not recorded, but no driver other than vfio-pci may take it.
kept() {
  if [ -n "$(kept_id "$1")" ]; then echo 1
  elif grep -qsx vfio-pci "$pci/devices/$1/driver_override"; then echo half; fi
}
# The card's sound devices, where somebody has one open. The driver counts that,
# together with its other cards, and every user can read it: 'box start' runs
# without root, and most hosts play nothing.
sound_nodes() {
  local f
  for f in "$pci/devices/${1%.*}".*; do
    [ "$(cat "$f/driver/module/refcnt" 2>/dev/null || true)" = 0 ] || cat "$f"/sound/card*/*/dev 2>/dev/null || true
  done
}

# address|model|driver|1 or half, see kept|1 when the host's screen is on it|1 when its sound may be in use|what is in the way
list() {
  local a gone
  gone="$( [ ! -e "$record" ] || awk '{ print $1 }' "$record")"
  while read -r a; do
    [ -n "$a" ] || continue
    if [ ! -e "$pci/devices/$a" ]; then echo "$a|?||1|||$(why_not "$a")"; continue; fi
    echo "$a|$(name_of "$a")|$(driver_of "$a")|$(kept "$a")|$(grep -x 1 "$pci/devices/$a/boot_vga" 2>/dev/null || true)|$([ -z "$(sound_nodes "$a")" ] || echo 1)|$(why_not "$a")"
  done <<<"$({ cards; echo "$gone"; } | sort -u)"
}

# Every instance on this host with a device of type gpu or pci, by whatever hand,
# a line each, and every other box once, with nothing after its fifth field:
# project|name|type|status|1 for a box|device type|address|1 when it is as 'box gpu give' adds it|device name|1 when a profile has it
# The layout of 'incus query' is as in foreign_config of bin/box.
holders() {
  local json
  json="$(timeout --foreground -k 5 15 incus query "local:/1.0/instances?recursion=1&all-projects=true" </dev/null)" || return 1
  LC_ALL=C awk '
    {
      match($0, /^\t*/); d = RLENGTH; s = substr($0, d + 1); sub(/,$/, "", s)
      if (d == 1 && s == "{") { n = 0; box = ""; split("", its); next }
      if (d == 1 && s == "}") {
        shown = 0
        for (i = 1; i <= n; i++) {
          if (type[i] != "gpu" && type[i] != "pci") continue
          if (type[i] == "gpu" && addr[i] == "" && vendor[i] != "" && vendor[i] != "10de") continue
          a = tolower(addr[i]); if (length(a) == 7) a = "0000:" a
          own = (its[dev[i]] && box && at_type == "virtual-machine" && dev[i] == "gpu" && props[i] == " gputype=physical pci=" a " type=gpu") ? 1 : ""
          print project "|" name "|" at_type "|" status "|" box "|" type[i] "|" a "|" own "|" dev[i] "|" (its[dev[i]] ? "" : 1)
          shown = 1
        }
        if (box && !shown) print project "|" name "|" at_type "|" status "|1|||||"
        next
      }
      if (!match(s, /^"([^"\\]|\\.)*": /)) next
      k = substr(s, 2, RLENGTH - 4); v = substr(s, RLENGTH + 1); gsub(/^"|"$/, "", v); at[d] = k
      if (d == 2 && k == "project") project = v
      if (d == 2 && k == "name") name = v
      if (d == 2 && k == "type") at_type = v
      if (d == 2 && k == "status") status = v
      if (d == 3 && at[2] == "expanded_config" && k == "user.box" && v == "1") box = 1
      if (d == 3 && at[2] == "devices") its[k] = 1
      if (d == 3 && at[2] == "expanded_devices") { dev[++n] = k; type[n] = addr[n] = props[n] = vendor[n] = "" }
      if (d == 4 && at[2] == "expanded_devices") {
        props[n] = props[n] " " k "=" v
        if (k == "type") type[n] = v
        if (k == "pci" || k == "address") addr[n] = v
        if (k == "vendorid") vendor[n] = tolower(v)
      }
    }' <<<"$json"
}

# open_by <major:minor or major:*>...: the processes that have such a device open,
# "Xorg (1234), nvtop (99)". By number: in a container any file can have the name.
open_by() {
  local p
  [ $# -gt 0 ] || return 0
  { find "$R"/proc/[0-9]*/fd -lname '/dev/*' -exec stat -L -c '%F|%Hr:%Lr|%n' {} + 2>/dev/null || true; } \
    | awk -F'|' -v want="$*" '
        BEGIN { n = split(want, w, " "); for (i = 1; i <= n; i++) wanted[w[i]] }
        $1 == "character special file" {
          major = $2; sub(/:.*/, ":*", major)
          if (($2 in wanted) || (major in wanted)) { sub(/\/fd\/[0-9]+$/, "", $3); sub(/.*\//, "", $3); print $3 }
        }' | sort -un \
    | while read -r p; do
        # A process names itself, and this goes to an admin's terminal.
        echo "$(tr -cd 'A-Za-z0-9._:/+@-' 2>/dev/null <"$R/proc/$p/comm" || true) ($p)"
      done | paste -sd, | sed 's/,/, /g'
}

host_users() {   # who uses the host's driver, on any NVIDIA card: they share it
  local a want
  want="$(awk '$2 ~ /^nvidia/ { print $1 ":*" }' "$R/proc/devices")"
  for a in $(cards); do want="$want $(cat "$pci/devices/$a"/drm/*/dev "$pci/devices/$a"/graphics/*/dev 2>/dev/null || true)"; done
  # shellcheck disable=SC2086  # one word for each number
  open_by $want
}

vfio_users() {   # vfio_users <address>: a box, as a rule
  local g; g="$(readlink "$pci/devices/$1/iommu_group")" || return 0
  # shellcheck disable=SC2046  # none where the group has no node
  open_by $(cat "$R/sys/class/vfio/${g##*/}/dev" 2>/dev/null || true)
}

# Incus takes the card's sound from the host's driver at every start of the box,
# and that driver waits for its last user as NVIDIA's does.
sound() {
  local nodes users
  nodes="$(sound_nodes "$1")"
  # shellcheck disable=SC2086  # one word for each number
  users="$(open_by $nodes)"
  [ -z "$users" ] || die "the sound output of $1 is in use by $users. Stop them, then run this again. For a desktop's sound server, as its user: systemctl --user stop pipewire.socket pipewire-pulse.socket pipewire wireplumber"
}

# The kernel's text console holds NVIDIA's driver, or nouveau, where that draws
# it. 0 lets go of the screen, 1 takes it again. The driver's return does so too,
# but not where it never left, and not for a second card.
console() {   # console <0|1>
  local c
  for c in "$R"/sys/class/vtconsole/*; do
    ! grep -qs 'frame buffer device' "$c/name" || put "$1" "$c/bind" 2>/dev/null || true
  done
}

# The driver that a boot would load for a card, blacklists respected. It takes
# every card of its kind that has none.
host_driver() {   # host_driver <address>
  modprobe -q -b "$(cat "$pci/devices/$1/modalias")" || true
  [ ! -d "$R/sys/module/nvidia" ] || modprobe -q nvidia-drm || true
  if [ "$(driver_of "$1")" = nvidia ] && systemctl -q is-enabled nvidia-persistenced 2>/dev/null; then
    systemctl start --no-block nvidia-persistenced || true   # at boot it would wait for this very service
  fi
}

to_host() {   # to_host <address> <module...>. vfio-pci waits for its user too: the callers made sure of none
  local a="$1" m; shift
  put "" "$pci/devices/$a/driver_override" || true
  [ "$(driver_of "$a")" != vfio-pci ] || put "$a" "$pci/drivers/vfio-pci/unbind" || true
  for m; do modprobe -q "$m" || true; done
  [ -e "$pci/devices/$a/driver" ] || put "$a" "$pci/drivers_probe" || true
}

# All that can be in the way, before anything is changed.
daemon=""
check() {
  local a="$1" why users
  why="$(why_not "$a")"
  [ -z "$why" ] || die "$a cannot be given: $why"
  case "$(driver_of "$a")" in
    vfio-pci|"") ;;
    nouveau|nvidia)
      # This service is the one user that box stops itself.
      ! systemctl -q is-active nvidia-persistenced || daemon="$(systemctl show -P MainPID nvidia-persistenced)"
      users="$(host_users)"
      [ -z "$daemon" ] || users="$(sed -E "s/[^ ]* \($daemon\)(, )?//; s/, \$//" <<<"$users")"
      [ -z "$users" ] || in_use "$users" ;;
    *) die "$a has the driver '$(driver_of "$a")', which box does not know, so it was left alone" ;;
  esac
  sound "$a"
}
in_use() {   # in_use <users>
  echo "box: the host is using its graphics driver, which all its cards of that make share: $1" >&2
  if systemctl -q is-active display-manager; then
    echo "box: If its desktop is among them: the line below ends that, with all its programs, and the screen goes" >&2
    echo "box: dark. So do it over SSH from another machine, and then give the card again:" >&2
    echo "box:   sudo systemctl stop display-manager" >&2
    die "nothing was changed"
  fi
  die "stop them, then run this again. Nothing was changed"
}

others() {   # the NVIDIA cards that the host's driver may have
  local o
  for o in $(cards); do grep -qx vfio-pci "$pci/devices/$o/driver_override" || echo "$o"; done
}

# From the host's driver to vfio-pci, or everything back as it was.
removed=(); doing=""
put_back() {
  [ -n "$doing" ] || return 0
  trap '' INT TERM
  to_host "$doing" "${removed[@]}"
  [ -e "$pci/devices/$doing/driver" ] || host_driver "$doing"
  console 1
  [ -z "$daemon" ] || systemctl start nvidia-persistenced || true
}
bind() {
  local a="$1" d="$pci/devices/$1" driver users m said
  check "$a"
  driver="$(driver_of "$a")"
  if [ "$driver" = vfio-pci ]; then put vfio-pci "$d/driver_override"; return 0; fi
  doing="$a"; trap put_back EXIT; trap 'exit 130' INT; trap 'exit 143' TERM
  # First of all: from here on no driver but vfio-pci takes this card, whoever
  # loads one between the next steps. The driver that has it now is not touched.
  put vfio-pci "$d/driver_override"
  [ -z "$daemon" ] || systemctl stop nvidia-persistenced
  if [ -n "$driver" ]; then
    console 0
    for m in $([ "$driver" = nouveau ] && echo nouveau || echo nvidia_uvm nvidia_drm nvidia_modeset nvidia_peermem nvidia); do
      [ -d "$R/sys/module/$m" ] || continue
      removed=("$m" "${removed[@]}")   # before it goes: ^C may come right after
      said="$(rmmod "$m" 2>&1)" || { users="$(host_users)"; die "the host does not let go of its driver: ${said:-rmmod $m failed}${users:+ (open by: $users)}. Everything is put back"; }
    done
    [ ! -e "$d/driver" ] || die "$a still has the driver $driver after rmmod. Everything is put back"
  fi
  modprobe vfio-pci || die "the driver vfio-pci could not be loaded, so the card stays with the host"
  put "$a" "$pci/drivers_probe"
  [ "$(driver_of "$a")" = vfio-pci ] || die "vfio-pci did not take $a, so it stays with the host"
  # The host's other cards get what was taken from them.
  if [ "${#removed[@]}" -gt 0 ] && [ -n "$(others)" ]; then
    for m in "${removed[@]}"; do modprobe -q "$m" || true; done
    [ -z "$daemon" ] || systemctl start nvidia-persistenced || true
  fi
  [ -z "$driver" ] || console 1
}
# The service runs a copy, because the install tree can go or change its version.
put_service() {
  local here; here="$(dirname "$0")"
  install -D -m 755 "$0" "$copy"
  install -D -m 644 "$here/box-gpu.service" "$unit"
  systemctl daemon-reload
  systemctl enable --quiet box-gpu.service
}

write_record() {   # write_record <address> [<id>]: without an id its line goes
  local new; new="$({ [ ! -e "$record" ] || awk -v a="$1" '$1 != a' "$record"; [ -z "${2:-}" ] || echo "$1 $2"; } | sort)"
  install -d -m 755 "${record%/*}"
  if [ -n "$new" ]; then printf '%s\n' "$new" > "$record.new"; chmod 644 "$record.new"; mv "$record.new" "$record"
  else rm -f "$record"; fi
}

claim() {
  local users o
  if [ "$(driver_of "$1")" = vfio-pci ]; then
    users="$(vfio_users "$1")"
    [ -z "$users" ] || die "$1 is in use by $users. Nothing was changed"
  fi
  bind "$1"
  # Also what an earlier give, cut off, had taken from them. Not in 'bind', which
  # the boot runs: there it is not their turn yet.
  o="$(others)"
  [ -z "$o" ] || { host_driver "${o%%$'\n'*}"; console 1; }
  put_service
  write_record "$1" "$(id_of "$1")"
  # Before the box gets the device: after a power cut it would have that, and the
  # host's driver the card.
  sync "$record" "${record%/*}" "$copy" "${copy%/*}" "$unit" "${unit%/*}" "${unit%/*}/sysinit.target.wants" || true
}

release() {
  local a="$1" d="$pci/devices/$1" users
  trap '' INT TERM   # a few steps, and halfway is no good place
  if [ -e "$d" ]; then
    if [ "$(driver_of "$a")" = vfio-pci ]; then
      users="$(vfio_users "$a")"
      [ -z "$users" ] || die "$a is in use by $users, so the host cannot have it yet. Stop that, then run this again"
    fi
    to_host "$a"
    host_driver "$a"
    console 1
    [ "$(driver_of "$a")" != vfio-pci ] \
      || die "vfio-pci took $a again. Something else on this host asks for that: look for 'vfio' in /proc/cmdline, /etc/modprobe.d and /etc/driverctl.d"
  fi
  write_record "$a"
  if [ ! -e "$record" ] && [ -e "$unit" ]; then
    systemctl disable --quiet box-gpu.service
    rm -f "$unit" "$copy"
    systemctl daemon-reload
  fi
}

boot() {
  local line lines=() rc=0
  [ ! -e "$record" ] || mapfile -t lines < "$record"
  # All of them first: loading the driver for one card would bind it to the next.
  for line in "${lines[@]}"; do
    [ -n "$(why_not "${line%% *}")" ] || put vfio-pci "$pci/devices/${line%% *}/driver_override"
  done
  # Each in a process of its own, so that one that fails keeps no other back.
  for line in "${lines[@]}"; do bash "$0" bind "${line%% *}" </dev/null || rc=1; done
  return "$rc"
}

case "${1:-}" in
  list|holders|boot) "$1" ;;
  install) put_service ;;
  bind|check|sound|claim|release)
    [[ "${2:-}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] || die "gpu.sh $1: not the address of a card: '${2:-}'"
    "$1" "$2"
    doing="" ;;   # done: nothing to put back at the exit
  *) echo "usage: gpu.sh list|holders|check <address>|sound <address>|claim <address>|release <address>|boot|install" >&2; exit 2 ;;
esac
