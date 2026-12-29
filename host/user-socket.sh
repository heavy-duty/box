# shellcheck shell=bash
# Who may open incus-user's socket: the users in one list, by uid, and no group (#354).
# The drop-in of incus-user.socket reads the list each time systemd makes the socket.
user_list="${BOX_USER_LIST:-/etc/box/users.acl}"
user_socket="${BOX_USER_SOCKET:-/var/lib/incus/unix.socket.user}"
may_connect() { grep -qxF "u:$1:rw" "$user_list" 2>/dev/null; }
# Who an incus-user project was made for, from its 'incus project show'. An account that
# came later can have the same uid.
made_for() { sed -n 's/^description: .*User restricted project for "\([^"]*\)" (.*/\1/p'; }
# It counts at once. A user is taken off the socket by themselves, whatever else is in the
# list. False: 1, the socket is as it was; 2, only the list is wrong.
set_connect() (   # set_connect <uid> yes|no
  exec 9<"${user_list%/*}" && flock 9 || exit 1
  [ "$2" = yes ] || [ ! -e "$user_socket" ] || setfacl -x "u:$1" "$user_socket" || exit 1
  : >> "$user_list" &&
    { awk -v u="u:$1:rw" '$0 != u' "$user_list" && { [ "$2" = no ] || echo "u:$1:rw"; }; } > "$user_list.new" &&
    sync "$user_list.new" && mv "$user_list.new" "$user_list" && sync "${user_list%/*}" || exit 2
  [ "$2" = no ] || [ ! -e "$user_socket" ] || setfacl -b -m g::- -M "$user_list" "$user_socket"
)
# For connections that are open already: what incus-user's certificate for them opens.
user_cert() {   # user_cert <uid> <projects, as JSON>
  local list name fp
  list="$(incus config trust list --format csv --columns nf </dev/null)" || return 1
  while IFS=, read -r name fp _; do
    [ "$name" != "incus-user-$1" ] || incus query -X PATCH "/1.0/certificates/$fp" -d "{\"projects\": $2}" </dev/null || return 1
  done <<<"$list"
}
# 'box grant --share' goes by the account's name, for sudo. With no account of that name any
# more (usermod -l) both files go, or the next one of that name would be shared (#357).
dead_shares() {
  local f name rc
  for f in "${BOX_SHARE_DIR:-/etc/box/shares}"/*; do
    [ -e "$f" ] || continue
    name="${f##*/}"; rc=0; getent passwd "$name" >/dev/null || rc=$?
    [ "$rc" -eq 2 ] || continue   # 2 is "not found"
    rm -f -- "${BOX_SUDOERS_D:-/etc/sudoers.d}/box-share-$name"
    rm -f -- "$f"
    echo "share: that of $name is removed, as there is no such account any more. Under a new name: box grant --service <name> --share <group>"
  done
}
