# shellcheck shell=bash
# Sourced by bin/box, doctor.sh, and setup-host.sh, teardown-host.sh, grant-user.sh,
# revoke-user.sh and uninstall.sh (#340).
#
# The one place that computes disk space, for 'box disk', every refusal and 'box
# doctor'. In each pool:
#
#   shared   used - what each disk has to itself: snapshots, images, metadata, and
#            what a disk still has in common with one of them. No box can write there,
#            and it does not grow while boxes write.
#   promised the maximum of every disk, or what it uses where that is more (#356),
#            + shared + what grants may still take
#   can      total - reserve - promised, and never more than is really free
#
# So a snapshot counts with all that it refers to, and data that two of them refer
# to counts once. It needs no root: Incus gives what a disk has to itself. Where it
# gives no figure that counts as 0, which makes 'shared' larger: the safe side.

INCUS_DISKS="${BOX_INCUS_DISKS:-/var/lib/incus/disks}"   # where Incus has its loop files
BTRFS_SYS="${BOX_BTRFS_SYS:-/sys/fs/btrfs}"
DISK_LOCK="${BOX_DISK_LOCK:-/etc/box/disk.lock}"
GiB=1073741824
disk_remote=""   # 'lab:'
disk_raw=""; disk_facts=""   # what Incus says, and the sums of it
disk_project=default
disk_admin=1     # 0: a granted user, who sees one project. disk_load finds out

size_bytes() {   # what Incus takes for a size: 60GiB, 60GB, 60000
  local n="${1%%[!0-9]*}" u; u="${1#"$n"}"
  [ -n "$n" ] && [ "${#n}" -le 15 ] || return 1
  case "$u" in
    ""|B) echo "$((10#$n))" ;; kB|KB) echo $((10#$n * 1000)) ;; MB) echo $((10#$n * 1000 ** 2)) ;;
    GB) echo $((10#$n * 1000 ** 3)) ;; TB) echo $((10#$n * 1000 ** 4)) ;; KiB) echo $((10#$n * 1024)) ;;
    MiB) echo $((10#$n * 1024 ** 2)) ;; GiB) echo $((10#$n * 1024 ** 3)) ;; TiB) echo $((10#$n * 1024 ** 4)) ;;
    *) return 1 ;;
  esac
}
disk_human() { awk -v n="$1" 'BEGIN { printf "%.1f GiB\n", n / 1073741824 }'; }

# --- reading ------------------------------------------------------------------

disk_get() {   # disk_get <API path> <tag>: "<tag> <path/of/keys> <value>", tabs between
  local json
  json="$(timeout --foreground -k 5 60 incus query "$disk_remote$1" </dev/null)" || return 1
  # 'incus query' prints one key or element a line, one tab a level, strings escaped.
  LC_ALL=C awk -v tag="$2" '{
    match($0, /^\t*/); d = RLENGTH; s = substr($0, d + 1); sub(/,$/, "", s)
    if (d == 0 || s ~ /^[]}]/) next
    if (match(s, /^"([^"\\]|\\.)*": /)) { k = substr(s, 2, RLENGTH - 4); v = substr(s, RLENGTH + 1) } else { k = ++n[d]; v = s }
    at[d] = k
    if (v == "{" || v == "[") { n[d + 1] = 0; next }
    gsub(/^"|"$/, "", v); p = at[1]; for (i = 2; i <= d; i++) p = p "/" at[i]
    print tag "\t" p "\t" v }' <<<"$json"
}

S=$'\x1f'
# ask <list> <key>...: each thing in a list of Incus, as the values of these keys with $S
# between. Not from its CSV: a granted user can put commas in names and line breaks in
# descriptions.
ask() {
  local raw
  raw="$(disk_get "/1.0/$1" x)" || return 1; shift
  awk -F '\t' -v S="$S" -v keys="$*" '
    function out(  i, s) { for (i = 1; i <= n; i++) { s = s (i > 1 ? S : "") v[keep[i]]; v[keep[i]] = "" } print s }
    BEGIN { n = split(keys, keep, " ") }
    NF < 3 { next }
    { i = $2; sub(/\/.*/, "", i); if (i != at && at != "") out(); at = i
      gsub(/\\\\/, "\001", $3); gsub(/\\"/, "\"", $3); gsub(/\\u0026/, "\\&", $3); gsub(/\\u003c/, "<", $3); gsub(/\\u003e/, ">", $3); gsub(/\001/, "\\", $3)
      v[substr($2, length(i) + 2)] = $3 }
    END { if (at != "") out() }' <<<"$raw"
}
drop_limits() {   # drop_limits <pool>: from every project, before the pool goes. After that Incus
  local list p limit   # takes no change to a project that names it (#317)
  list="$(ask "projects?recursion=1" name "config/limits.disk.pool.$1")" || return 1
  while IFS="$S" read -r p limit; do
    [ -z "$limit" ] || incus project unset "$p" "limits.disk.pool.$1" </dev/null || return 1
  done <<<"$list"
}
used_by() { disk_get "/1.0/$1" x 2>/dev/null | sed -n 's|^x\tused_by/[0-9]*\t/1\.0/||p'; }
in_url() {   # a name or a label as a URL has it: Incus takes '#' and '%' in a label (#356)
  local LC_ALL=C i c
  for ((i = 0; i < ${#1}; i++)); do c="${1:i:1}"
    case "$c" in [A-Za-z0-9._~-]) printf %s "$c" ;; *) printf '%%%02X' "$(($(printf %d "'$c") & 255))" ;; esac
  done
}
plain() { local LC_ALL=C; printf '%s\n' "${1//[^ -~]/?}"; }   # what others named, for a terminal, which obeys some bytes above ASCII too

# The pools of this host where btrfs has lost count, which Incus does not pass on: it
# shows 0 then. Seen after a restore of a box with three snapshots (kernel 6.12). From
# then on btrfs holds no container to its size. The nightly service counts anew.
disk_uncounted() {
  local d
  [ -z "$disk_remote" ] || return 0
  for d in "$BTRFS_SYS"/*/qgroups/inconsistent; do
    [ ! -r "$d" ] || [ "$(cat "$d")" = 0 ] || cat "${d%/qgroups/inconsistent}/label"
  done
}

# btrfs writes a delete and a new volume down up to half a minute later. A power cut before
# that brings the volume back, with its data, or loses it, and Incus knows nothing of it (#360). This waits for it as
# 'btrfs subvolume delete --commit-after' does, by START_SYNC and WAIT_SYNC, which every
# user may ask for. 'sync' would write out all that the boxes and the host write meanwhile:
# seconds, and this takes a tenth of one.
pools_kept() {
  local mounts=() l
  while IFS= read -r l; do case "$l" in "${INCUS_DISKS%/disks}/storage-pools/"*) mounts+=("$l") ;; esac; done < <(findmnt -rn -t btrfs -o TARGET)
  [ "${#mounts[@]}" -eq 0 ] || perl -e '
    for (@ARGV) { my $t = pack "Q", 0; open my $d, "<", $_ or exit 1; ioctl $d, 0x80089418, $t or exit 1; ioctl $d, 0x40089416, $t or exit 1 }' "${mounts[@]}" || sync
}

# Incus takes no lock on a box that it exports or copies. Measured with 7.0.2 (#361): a
# delete or a rename in that time leaves empty snapshots in the file or the copy, and
# folders on the pool that Incus knows nothing of. They hold the name, or keep the box or
# its project from being deleted. What else box does to a box spoils nothing. The work goes
# on for some seconds after a client that was ended, and plain incus counts too, so this
# asks Incus: '<what it does> <box>' a line, "exporting work" say.
incus_does() {   # incus_does <project> read|deleted
  local ops
  ops="$(disk_get "/1.0/operations?recursion=1&project=$(in_url "$1")" op)" || return 1
  # A copy names the new box first, and then what it is made of: a box or its snapshot.
  awk -F'\t' -v how="$2" '
    BEGIN {
      if (how == "read") { is["Backing up instance"] = "exporting"; is["Creating instance"] = "copying" }
      else { is["Deleting instance"] = "deleting"; is["Deleting snapshot"] = "deleting a snapshot of"; is["Renaming instance"] = "renaming" }
    }
    { split($2, a, "/"); k = a[1] "/" a[2]; v = $3 }
    a[1] != "running" && a[1] != "pending" { next }
    a[3] == "description" { does[k] = v }
    a[3] == "resources" && a[4] == "instances" && sub(/^\/1\.0\/instances\//, "", v) { sub(/\?.*/, "", v); sub(/%2F.*/, "", v); box[k] = v; nth[k] = a[5] }
    END { for (k in box) if (does[k] in is && (does[k] != "Creating instance" || nth[k] > 1)) print is[does[k]], box[k] }' <<<"$ops" | sort -u
}

# Incus was cut off while it made the pool, so nothing can be on it (#364). When a pool is
# there, Incus writes down its file, or for a disk or a path what it was made of. A disk is in
# 'source' from the start, before Incus formats it (measured with 7.0.2, #365).
pool_unmade() {   # pool_unmade <pool>
  local show; show="$(incus storage show "$1" 2>/dev/null </dev/null)" || return 1
  grep -qx 'status: Unavailable' <<<"$show" && ! grep -qE '^  (source: "?/.*/disks/[^/]*\.img"?$|volatile\.initial_source:)' <<<"$show"
}

# Cut off a moment later, with the disk formatted: Incus uses that pool, but knows its disk
# by a name only, which another disk can have after a boot. What it has mounted there may be
# somebody's then (#365). Not one that has boxes by now.
pool_pending() {   # pool_pending <pool>
  local show; show="$(incus storage show "$1" 2>/dev/null </dev/null)" || return 1
  grep -qx 'status: Pending' <<<"$show" && grep -qx 'used_by: \[\]' <<<"$show" && ! grep -q '^  volatile\.initial_source:' <<<"$show"
}

# What Incus has on a btrfs pool, as paths in it: custom/default_data
disk_known() {   # disk_known <pool>
  local known
  known="$(disk_get "/1.0/storage-pools/$(in_url "$1")/volumes?recursion=2&all-projects=true" x)" || return 1
  awk -F'\t' '
    { split($2, a, "/"); i = a[1]; v = $3
      gsub(/\\\\/, "\001", v); gsub(/\\"/, "\"", v); gsub(/\\u0026/, "\\&", v); gsub(/\\u003c/, "<", v); gsub(/\\u003e/, ">", v); gsub(/\001/, "\\", v)
      if (a[2] == "name") n[i] = v; if (a[2] == "project") p[i] = v; if (a[2] == "type") t[i] = v; if (a[2] == "content_type") c[i] = v
      if (a[2] == "snapshots" && a[4] == "name") s[i, ++m[i]] = v }
    END { for (i in n) { d = t[i] == "container" ? "containers" : t[i] == "custom" ? "custom" : t[i] == "image" ? "images" : "virtual-machines"
        x = (t[i] == "image" || t[i] != "custom" && p[i] == "default" ? "" : p[i] "_") n[i] (c[i] == "iso" ? ".iso" : ""); print d "/" x
        for (j = 1; j <= m[i]; j++) print d "-snapshots/" x "/" s[i, j] } }' <<<"$known"
}

# Where a pool of this host and Incus do not agree, a path in the pool a line:
#   stray <path>   it is there, and Incus does not know it
#   lost <path>    Incus knows it, and it is gone: a new volume and a power cut (#362)
# For root: $1 is 'sudo' or ''. False when that is not sure: Incus notes an import only when
# it is unpacked.
disk_odd() {   # disk_odd <sudo or ''> <pool>
  local at="${INCUS_DISKS%/disks}/storage-pools/$2" there busy known now l
  # A subvolume has the inode 256, also the one that a pool is. Anything else is not mounted.
  # shellcheck disable=SC2016  # expands in the child shell
  there="$($1 sh -c 'cd "$1" && [ "$(stat -c %i .)" = 256 ] && find containers virtual-machines custom images -mindepth 1 -maxdepth 1 -type d -printf "%i %p\n" && find containers-snapshots virtual-machines-snapshots custom-snapshots -mindepth 2 -maxdepth 2 -type d -printf "%i %p\n"' _ "$at" 2>/dev/null)" || return 1
  # In this order: what begins after the list is not in it, and what has ended is known.
  busy="$(timeout --foreground -k 5 60 incus operation list --all-projects --format csv --columns ts </dev/null)" || return 1
  ! grep -qi '^task,\(running\|pending\)' <<<"$busy" || return 1
  known="$(disk_known "$2")" || return 1
  while IFS= read -r l; do
    # Deleted meanwhile, with its record. An image is none that somebody made.
    case "$l" in ""|images/*) ;; *) ! $1 test -e "$at/$l" || printf 'stray %s\n' "$l" ;; esac
  done < <(grep -vxF -f <(printf '%s\n' "$known") <<<"$(cut -d' ' -f2- <<<"$there")")
  l="$(grep -vxF -f <(sed -n 's/^256 //p' <<<"$there") <<<"$known")" || return 0
  # Made since the list, or deleted since.
  now="$(disk_known "$2")" || return 1
  while IFS= read -r l; do
    [ -z "$l" ] || [ "$($1 stat -c %i -- "$at/$l" 2>/dev/null)" = 256 ] || printf 'lost %s\n' "$l"
  done < <(grep -xF -f <(printf '%s\n' "$now") <<<"$l")
}

# Everything the sums need, in disk_raw. 'all' reads every snapshot; without it only
# those in projects with a limit, which the sums need too.
disk_load() {   # disk_load [all]
  local pools projects instances p l d want one status why
  disk_raw=""
  pools="$(disk_get "/1.0/storage-pools?recursion=1" pool)" || return 1
  projects="$(disk_get "/1.0/projects?recursion=1" project)" || return 1
  instances="$(disk_get "/1.0/instances?recursion=1&all-projects=true" inst)" || return 1
  disk_raw="$pools"$'\n'"$projects"$'\n'"$instances"
  disk_admin=0; if grep -qE $'^project\t[0-9]+/name\tdefault$' <<<"$projects"; then disk_admin=1; fi
  # A pool without figures stops nothing on the others, and is noted with the reason.
  while IFS=$'\t' read -r p status; do
    [ -n "$p" ] || continue
    why=""
    # Incus answers for such a pool too, with the figures of the host's own disk.
    if [ "$status" = Unavailable ]; then why="is not available: Incus does not find its file or its disk"
    else
      # Incus fails the whole list when a box in it is deleted meanwhile (#350). One in
      # four did, with two deletions a second; nothing else is worth another try.
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        if one="$({ disk_get "/1.0/storage-pools/$(in_url "$p")/volumes?recursion=2&all-projects=true" "vol:$p" && disk_get "/1.0/storage-pools/$(in_url "$p")/resources" "space:$p"; } 2>&1)"; then why=""; break; fi
        one="${one##*$'\n'}"; why="gives no figures: ${one:-Incus does not answer}"
        [[ "$one" == *"not found"* ]] || break
      done
    fi
    if [ -n "$why" ]; then one="away"$'\t'"$p"$'\t'"${why//[$'\t\n']/ }"; fi
    disk_raw+=$'\n'"$one"
  done < <(awk -F'\t' '$1 == "pool" { split($2, a, "/"); if (a[2] == "name") n[a[1]] = $3; if (a[2] == "status") s[a[1]] = $3 } END { for (i in n) print n[i] "\t" s[i] }' <<<"$disk_raw")
  while IFS= read -r l; do
    [ -z "$l" ] || disk_raw+=$'\n'"wrong"$'\t'"$l"$'\t1'
  done <<<"$(disk_uncounted)"
  want="$(awk -F'\t' -v all="${1:-}" '
    $1 == "project" { split($2, a, "/"); if (a[2] == "name") pn[a[1]] = $3; if ($2 ~ /\/config\/limits\.disk$/) lim[a[1]] = 1 }
    $1 ~ /^vol:/ { split($2, a, "/"); k = $1 a[1]
      if (a[2] == "name") n[k] = $3; if (a[2] == "project") p[k] = $3; if (a[2] == "type") t[k] = $3; if (a[2] == "snapshots" && a[4] == "name") s[k] = 1 }
    END { for (i in lim) if (pn[i] != "default") limited[pn[i]] = 1
      for (k in s) if (t[k] ~ /^(container|virtual-machine)$/ && (all || p[k] in limited)) print p[k] "\t" n[k] }' <<<"$disk_raw")"
  while IFS=$'\t' read -r p d; do
    [ -n "$d" ] || continue
    one="$(disk_get "/1.0/instances/$(in_url "$d")/snapshots?recursion=1&project=$(in_url "$p")" "snap:$p/$d")" || continue   # it may be gone by now
    disk_raw+=$'\n'"$one"
  done <<<"$want"
}

# --- the sums -----------------------------------------------------------------

# Tab-separated lines. '?' is unknown, '-' is no limit:
#   disk  <pool> <project> <box or ''> <VM|CT|''> <state> <is a box> <name> <root|disk|hand> <used> <max> <VM|CT>
#   snap  <pool> <project> <box> <name> <created> <only its own>
#   grant <pool> <project> <limit> <what it may still take>
#   pool  <pool> <driver> <total> <used> <free> <promised or ?> <reserve> <can> <shared> <disks without limit> <1: btrfs has lost count>
#   away  <pool> <why there are no figures: it is in no other line then>
#   left  <pool> <what disk_project may still take; below 0 when it is over>
#   wall  <pool> <limit for the default project>
# $1, '<project>/<box>', is about to be cloned, or with $2 a snapshot is made of it:
# what it has to itself is then shared.
disk_sums() {
  LC_ALL=C awk -F'\t' -v OFS='\t' -v me="$disk_project" -v admin="$disk_admin" -v share="${1:-}" -v snapped="${2:-}" '
    function bytes(v,   n, u) {
      if (v !~ /^[0-9]+ *[A-Za-z]*$/) return ""
      n = v; sub(/[^0-9].*/, "", n); u = v; sub(/^[0-9]+ */, "", u)
      return u in unit ? n * unit[u] : ""
    }
    function max(a, b) { return a > b ? a : b }
    function min(a, b) { return a < b ? a : b }
    function num(x) { return sprintf("%.0f", x) }
    BEGIN {
      unit[""] = unit["B"] = 1; m = 1; k = 1; split("K M G T P", u, " ")
      for (i = 1; i <= 5; i++) { k *= 1024; m *= 1000; unit[u[i] "iB"] = k; unit[u[i] "B"] = m }
      unit["kB"] = 1000; G = 1073741824
    }
    { split($2, a, "/"); i = a[1]; v = $3 }
    $1 == "wrong" { wrong[$2] = 1 }
    $1 == "away" { away[$2] = v }
    $1 == "pool" { if (a[2] == "name") { pool[++np] = v; pi[i] = v }; if (a[2] == "driver") drv[i] = v }
    $1 == "project" {
      if (a[2] == "name") { proj[++ng] = v; gi[i] = v }
      if (a[2] == "config" && a[3] == "limits.disk") lim[i] = bytes(v)
      if (a[2] == "config" && a[3] == "user.box.pool") own[i] = v
      if (a[2] == "config" && a[3] == "restricted.storage-pools.access") { gsub(/ /, "", v); open_[i] = "," v "," }
      if (a[2] == "config" && a[3] ~ /^limits\.disk\.pool\./) { q = a[3]; sub(/^limits\.disk\.pool\./, "", q); plim[i, q] = bytes(v) }
    }
    $1 == "inst" {
      if (a[2] == "name") iname[i] = v; if (a[2] == "project") iproj[i] = v
      if (a[2] == "status") ist[i] = tolower(v); if (a[2] == "expanded_config" && a[3] == "user.box") ibox[i] = (v == 1)
      if (a[2] == "expanded_devices") { dev[i, a[3], a[4]] = v; if (!((i, a[3]) in dseen)) { dseen[i, a[3]] = 1; devs[i] = devs[i] "\t" a[3] } }
    }
    $1 ~ /^space:/ { if (a[1] == "space") space[substr($1, 7), a[2]] = v }
    $1 ~ /^vol:/ {
      p = substr($1, 5); j = p SUBSEP i
      if (!(j in vseen)) { vseen[j] = 1; vol[++nv] = j; vpool[j] = p }
      if (a[2] == "name") vname[j] = v; if (a[2] == "project") vproj[j] = v; if (a[2] == "type") vtype[j] = v
      if (a[2] == "content_type") vct[j] = v
      if (a[2] == "config" && a[3] == "size") vsize[j] = v; if (a[2] == "config" && a[3] == "user.box.disk") vbox[j] = v
      if (a[2] == "state" && a[4] == "used") vused[j] = v; if (a[2] == "state" && a[4] == "total") vtotal[j] = v
      if (a[2] == "snapshots" && a[4] == "name") vsnaps[j]++
      if (a[2] == "used_by" && v ~ /^\/1\.0\/instances\//) { sub(/^\/1\.0\/instances\//, "", v); sub(/\?.*/, "", v); if (v !~ /\//) vby[j] = vby[j] (vby[j] == "" ? "" : ",") v }
    }
    $1 ~ /^snap:/ {
      b = substr($1, 6)
      if (a[2] == "created_at") sat[b, i] = v; if (a[2] == "name") { sn[b, i] = v; if (i > sc[b]) sc[b] = i }; if (a[2] == "size") ssize[b, i] = v
    }
    END {
      for (i in iname) {
        at[iproj[i] "/" iname[i]] = i
        # Who has a volume: from its devices, as a granted user gets no "used_by".
        q = split(substr(devs[i], 2), ds, "\t")
        for (d = 1; d <= q; d++) if (dev[i, ds[d], "type"] == "disk" && dev[i, ds[d], "source"] != "") {
          k = dev[i, ds[d], "pool"] SUBSEP iproj[i] SUBSEP dev[i, ds[d], "source"]; by[k] = by[k] (by[k] == "" ? "" : ",") iname[i]
        }
      }
      for (i in pi) driver[pi[i]] = drv[i]
      for (i in gi) { g = gi[i]; if (g != "default" && lim[i] != "") limit[g] = lim[i]; home[g] = own[i]; if (g == me) only = open_[i]; for (q in driver) if ((i, q) in plim) pl[g, q] = plim[i, q] }
      for (n = 1; n <= nv; n++) {
        j = vol[n]; p = vpool[j]; g = vproj[j]
        if (vtype[j] == "image") continue
        used = vused[j]; if (used == "" && vtotal[j] > 0) used = 0   # Incus leaves a 0 out
        if (used == "" || used < 0 || p in wrong) used = "?"
        if (vtype[j] == "custom") {
          key = ""; name = vname[j]; box = (p, g, name) in by ? by[p, g, name] : vby[j]; kind = vbox[j] == 1 ? "disk" : "hand"; type = vct[j] == "filesystem" ? "CT" : "VM"
          i = (g "/" box) in at ? at[g "/" box] : ""; m = bytes(vsize[j])
        } else {
          key = g "/" vname[j]; box = vname[j]; name = "root"; kind = "root"; type = vtype[j] == "container" ? "CT" : "VM"
          i = key in at ? at[key] : ""; m = ""; q = split(substr(devs[i], 2), ds, "\t"); state = ""
          for (d = 1; d <= q; d++) if (dev[i, ds[d], "type"] == "disk" && dev[i, ds[d], "path"] == "/") { m = bytes(dev[i, ds[d], "size"]); state = dev[i, ds[d], "size.state"] }
        }
        if (m == "" && type == "VM" && vtotal[j] > 0) m = vtotal[j]
        if (kind == "root" && type == "VM" && m != "") m += state == "" ? 524288000 : bytes(state)
        mine = used == "?" || (driver[p] != "btrfs" && driver[p] != "dir") ? 0 : used   # others count snapshots in
        # Incus holds an import to the size that the file says, not to that of the disk in it.
        real = m; if (m != "" && mine > m) real = mine
        if (share != "" && key == share) { mine = 0; if (snapped != "") vsnaps[j]++ }
        if (m == "") { open[p]++; m = mine; shown = "-" } else { shown = num(m); m = real }
        said[p, g] += shown == "-" ? 0 : shown
        sum[p] += m; sumown[p] += mine; psum[p, g] += m; full[p, g] += (kind == "root" ? vsnaps[j] : 0) * m
        print "disk", p, g, box, i == "" ? "" : type, i == "" ? "" : ist[i], i == "" ? 0 : ibox[i] + 0, name, kind, used == "?" ? "?" : num(used), shown, type
        if (kind == "root") for (s = 1; s <= sc[key]; s++) {
          print "snap", p, g, box, sn[key, s], sat[key, s], (p in wrong || ssize[key, s] == "" || ssize[key, s] < 0) ? "?" : num(ssize[key, s])
          if (!(p in wrong) && ssize[key, s] > 0) snapown[p, g] += ssize[key, s]
        }
      }
      for (n = 1; n <= np; n++) {
        p = pool[n]
        # Closed to this user. Incus hides it only from a question that names a project.
        if (!admin && ((only != "" && index(only, "," p ",") == 0) || ((me, p) in pl && pl[me, p] == 0))) continue
        if (!((p, "total") in space)) { print "away", p, p in away ? away[p] : "gives no figures"; continue }
        total = space[p, "total"]; used = space[p, "used"]
        # Images, metadata and what btrfs sets aside for it. A dir pool shares the file
        # system of the host, and so its reserve.
        hidden = 0
        reserve = driver[p] == "dir" ? max(total / 10, 20 * G) : max(total / 20, G)
        shared = max(0, used - sumown[p]); promised = sum[p] + shared; left[p] = ""
        for (q = 1; q <= ng; q++) {
          g = proj[q]; if (!(g in limit)) continue
          if ((g, p) in pl) L = min(pl[g, p], limit[g]); else if (home[g] == p || (home[g] == "" && p == "default")) L = limit[g]; else continue
          keep = max(0, L - psum[p, g] - (home[g] == p ? shared : snapown[p, g]))
          if (admin) { promised += keep; if (L > 0) print "grant", p, g, num(L), num(keep) }
          # Its own user cannot see what its snapshots hold: at most all that is
          # shared here, and at most the full size of each. So LEFT is a lower bound (#360).
          if (g == me && home[g] != p) hidden = min(shared, full[p, g])
          if (g == me) left[p] = L - psum[p, g] - (home[g] == p ? shared : hidden)
        }
        room = total - reserve - used; can = min(total - reserve - promised, room)
        if (left[p] == "") left[p] = admin ? can : room; else left[p] = min(left[p], room)
        if (!admin && me in limit) print "grant", p, me, num(limit[me]), num(max(0, left[p])), (hidden > 0) + 0
        print "pool", p, driver[p], num(total), num(used), num(total - used), admin ? num(promised) : "?", num(reserve), num(max(0, admin ? can : left[p])), num(shared), open[p] + 0, (p in wrong) + 0
        print "left", p, num(left[p]), (hidden > 0) + 0
        # Incus adds up the maximums, whatever is used. Not 0: it hides such a pool.
        if (admin) print "wall", p, num(max(1, said[p, "default"] + max(0, can)))
      }
    }' <<<"$disk_raw"
}

disk_of() { awk -F'\t' -v k="$1" -v p="$2" -v n="$3" '$1 == k && $2 == p { print $n; exit }' <<<"$disk_facts"; }

# The reason, as a sentence, when a pool has no figures; false when it has.
disk_away() { local why; why="$(disk_of away "$1" 3)"; [ -n "$why" ] && echo "pool '$1' $why"; }

# --- what is said about it ----------------------------------------------------

# 85% used, and for the host half of its reserve: a pool that setup-host made leaves
# the host just its reserve, so the first log line would be below that.
disk_pool_short() {   # disk_pool_short <pool> <total> <used>
  [ "$2" -gt 0 ] && [ $(($3 * 100)) -ge $(($2 * 85)) ] || return 0
  echo "pool $1 is getting full: $(disk_human "$3") of $(disk_human "$2") used. When it is full, its VMs pause and its containers cannot write"
}
disk_lost_count() {
  local at="${INCUS_DISKS%/disks}/storage-pools/$1"
  echo "btrfs has lost count of who uses what on pool $1, and until it counts anew a container can write more than its size, and all that is used counts as shared. The nightly update has it count, if that is on (box updates). Or now: sudo btrfs quota enable $at && sudo btrfs quota rescan -w $at"
}
host_reserve() { echo $(($1 / 10 > 20 * GiB ? $1 / 10 : 20 * GiB)); }   # host_reserve <size of the file system>
host_df() { df -B1 --output=size,used,avail,target "${1:-$INCUS_DISKS}" 2>/dev/null | tail -n +2; }
disk_host_short() {
  local size avail at
  read -r size _ avail at < <(host_df) || return 0
  [ "$avail" -ge $(($(host_reserve "$size") / 2)) ] || echo "the host is getting full: $(disk_human "$avail") free of $(disk_human "$size") on $at. When it is full, the host itself fails"
}

# What is wrong, from disk_facts: 'bad <text>' or 'note <text>'.
disk_verdict() {
  local p total used promised shared open lost
  while IFS=$'\t' read -r _ p _ total used _ promised _ _ shared open lost; do
    # What is shared is not known then, and counted too high: no reason for an alarm.
    [ "$lost" -eq 0 ] || [ "$promised" = "?" ] || promised=$((promised - shared))
    if [ "$promised" != "?" ] && [ "$promised" -gt "$total" ]; then
      echo "bad pool $p has $(disk_human "$total"), and $(disk_human "$promised") is promised"
    fi
    disk_pool_short "$p" "$total" "$used" | sed 's/^/note /'
    [ "$open" -eq 0 ] || echo "note pool $p has $open disk(s) without a limit, so more can be used than is promised"
    [ "$lost" -eq 0 ] || echo "note $(disk_lost_count "$p")"
  done < <(grep '^pool' <<<"$disk_facts")
  awk -F'\t' '$1 == "away" { print "bad pool " $2 " " $3 ". What is on it is not in these figures, and nothing new is made there" }' <<<"$disk_facts"
  awk -F'\t' '$1 == "disk" && $9 == "root" && $6 == "error" {
    print "note " $4 " is in state ERROR: the VM is paused after an error, most often because its pool or its host is full. Make room, then: " ($3 == "default" ? "box incus " $4 " -- resume {}" : "incus resume --project " $3 " " $4) }' <<<"$disk_facts"
  # A tenth more is no accident: Incus holds a disk that it made to its size.
  awk -F'\t' -v me="$disk_project" '$1 == "disk" && $10 ~ /^[0-9]+$/ && $11 ~ /^[0-9]+$/ && $11 > 0 && $10 > $11 * 1.1 {
    printf "note %s uses %.1f GiB, and its maximum is %.1f GiB. Nothing holds it to that, so it can fill pool %s. What it uses is what counts. Most often it came with an import that was not made by box export: remove it, or ask its user\n",
      ($3 == me ? "" : $3 "/") ($4 == "" ? "" : $4 ($9 == "root" ? "" : ":")) ($9 == "root" ? "" : $8), $10 / 1073741824, $11 / 1073741824, $2 }' <<<"$disk_facts"
  if [ "$disk_admin" -eq 1 ] && [ -z "$disk_remote" ]; then disk_host_short | sed 's/^/note /'; fi
}

# Who may use what (#348), for an admin, from disk_raw:
#   open <project> <a pool that is not its own, or '*': also every later one>
#   gone <project> <a pool that it has a limit for, or may use, and that is not there>
disk_access() {
  awk -F'\t' -v OFS='\t' '
    { split($2, a, "/"); i = a[1] }
    $1 == "pool" && a[2] == "name" { has[$3] = 1 }
    $1 == "project" && a[2] == "name" { name[i] = $3 }
    $1 == "project" && a[2] == "config" {
      if (a[3] == "user.box.pool") own[i] = $3
      if (a[3] == "restricted.storage-pools.access") may[i] = $3
      if (sub(/^limits\.disk\.pool\./, "", a[3])) lim[i, a[3]] = $3
    }
    END {
      for (k in lim) { split(k, b, SUBSEP); if (!(b[2] in has)) print "gone", name[b[1]], b[2] }
      for (i in name) {
        if (name[i] !~ /^user-[0-9]+$/) continue
        mine = own[i] == "" ? "default" : own[i]
        if (may[i] == "") { print "open", name[i], "*"; continue }
        n = split(may[i], m, / *, */)
        for (j = 1; j <= n; j++) if (m[j] != mine) print (m[j] in has ? "open" : "gone"), name[i], m[j]
      }
    }' <<<"$disk_raw" | sort -u
}

# --- the wall in Incus --------------------------------------------------------

# Two commands that make something at once, and plain incus, are Incus's to judge: it
# checks the limits of a project in the transaction that makes the disk. The default
# project's limits are set to what the sums allow, before anything is made. Not with a
# value for limits.disk itself, which only has to be there: it counts images. A pool
# without figures keeps the limit that it has (#350).
disk_wall() {   # with disk_facts; the reason on stderr when Incus does not take it
  local have want
  have="$(incus project show "${disk_remote}default" </dev/null)" || return 1
  want="$({ printf '%s\n' "$disk_facts"; sed -n 's/^  limits\.disk\.pool\.\([^:]*\): "*\([^"]*\)"*$/has\t\1\t\2/p' <<<"$have"; } | awk -F'\t' '
    $1 == "away" { away[$2] = 1 } $1 == "pool" { t += $4 }
    $1 == "wall" || ($1 == "has" && $2 in away) { w = w "\n  limits.disk.pool." $2 ": \"" $3 "\"" } $1 == "has" && $2 in away { t += $3 }
    END { printf "  limits.disk: \"%.0f\"%s", t, w }')"
  incus project edit "${disk_remote}default" <<<"$(W="$want" awk '/^  limits\.disk[.:]/ { next } { print } /^config:/ { print ENVIRON["W"] }' <<<"$have")"
}

# Held from the reading of the numbers to the change that rests on them, so that no
# second box sets the wall from older ones. Only admins of this host can open the file;
# the limit of a granted user is set by the grant and stays. The file has the process
# that holds it: the kernel names only the 'flock' that took it, which is gone.
disk_holder() {
  local pid stat who args
  read -r pid <"$DISK_LOCK" || true
  read -r stat who args < <(ps -o stat=,user=,args= -p "${pid:-0}" 2>/dev/null) || { echo "it does not say which"; return 0; }
  echo "process $pid, $who $args$(case "$stat" in T*) echo ". It is stopped (^Z): 'fg' in its terminal lets it go on, and sudo kill -9 $pid ends it" ;; esac)"
}
disk_fd=""
disk_lock() {   # false, with the reason, when it stays taken
  [ -z "$disk_fd" ] || return 0   # this command has it already
  [ -z "$disk_remote" ] && [ -w "$DISK_LOCK" ] || return 0
  exec {disk_fd}<>"$DISK_LOCK"
  if ! flock -n "$disk_fd"; then
    echo "box: waiting for another box command that makes something, 10 minutes at most: $(disk_holder)" >&2
    flock -w 600 "$disk_fd" || { disk_unlock; echo "box: it did not end in 10 minutes, so nothing was made: $(disk_holder)" >&2; return 1; }
  fi
  echo "$$" >"$DISK_LOCK"
}
disk_unlock() { [ -z "$disk_fd" ] || { exec {disk_fd}<&-; disk_fd=""; }; }

# --- on the host, as root -----------------------------------------------------

# What a new loop file may take: free, minus the reserve, minus what the files that are
# not reserved can still grow by.
host_room() {
  local size avail grow
  grow="$({ ${SUDO:-} find "$INCUS_DISKS" -maxdepth 1 -name '*.img' -printf '%s %b\n' 2>/dev/null || true; } | awk '$1 > $2 * 512 { n += $1 - $2 * 512 } END { printf "%.0f", n }')"
  read -r size _ avail _ < <(host_df "$([ -d "$INCUS_DISKS" ] && echo "$INCUS_DISKS" || echo "${INCUS_DISKS%/disks}")") || return 1
  echo $((avail - $(host_reserve "$size") - grow))
}

pool_missing() {   # pool_missing <pool>: the bytes of its file that the host has not given yet; nothing for a pool without a file
  local src size blocks
  src="$(incus storage get "$1" source </dev/null 2>/dev/null)" || return 1
  case "$src" in "$INCUS_DISKS"/*.img) ;; *) return 0 ;; esac
  read -r size blocks < <(${SUDO:-} stat -L -c '%s %b' "$src") || return 1
  echo $((size > blocks * 512 ? size - blocks * 512 : 0))
}

POOL_MOUNT=user_subvol_rm_allowed,nodiscard   # the first is Incus's own default
# The file in full on the host, and kept (#340): btrfs hands freed blocks back by
# itself unless it is told 'nodiscard'. df comes first: a fallocate that does not fit
# leaves the disk full.
pool_reserve() {   # pool_reserve <pool>
  local missing room src
  missing="$(pool_missing "$1")" || { echo "could not read the file of pool '$1'" >&2; return 1; }
  [ -n "$missing" ] || return 0
  if [ "$(incus storage get "$1" btrfs.mount_options </dev/null)" != "$POOL_MOUNT" ]; then
    incus storage set "$1" btrfs.mount_options="$POOL_MOUNT" </dev/null || return 1
  fi
  if [ "$missing" -gt 0 ]; then
    room=$(($(host_room) + missing))   # host_room counts it as growth
    # A pool may be made as large as all the room there is, and Incus writes a little on
    # the host while it makes it. That much comes out of the reserve.
    if [ "$missing" -gt $((room + GiB)) ]; then
      echo "the file of pool '$1' needs $(disk_human "$missing") more on the host, which can give $(disk_human $((room > 0 ? room : 0))) and keep its reserve" >&2
      return 1
    fi
    src="$(incus storage get "$1" source </dev/null)"
    fallocate -l "$(stat -L -c %s "$src")" "$src" || return 1
  fi
  # Without it Incus has no figure for what a box uses.
  btrfs quota enable "${INCUS_DISKS%/disks}/storage-pools/$1" >/dev/null || return 1
  echo "storage: pool '$1' has its $(disk_human "$(stat -L -c %s "$(incus storage get "$1" source </dev/null)")") on the host for good"
}
