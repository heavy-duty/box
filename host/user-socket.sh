# shellcheck shell=bash
# Who may open incus-user's socket: the users in one list, by uid, and no group (#354).
# The drop-in of incus-user.socket reads the list each time systemd makes the socket.
user_list="${BOX_USER_LIST:-/etc/box/users.acl}"
user_socket="${BOX_USER_SOCKET:-/var/lib/incus/unix.socket.user}"
may_connect() { grep -qxF "u:$1:rw" "$user_list" 2>/dev/null; }
set_connect() (   # set_connect <uid> yes|no: it counts at once
  exec 9<"${user_list%/*}" && flock 9 && : >> "$user_list" &&
    { awk -v u="u:$1:rw" '$0 != u' "$user_list" && { [ "$2" = no ] || echo "u:$1:rw"; }; } > "$user_list.new" &&
    mv "$user_list.new" "$user_list" && sync "$user_list" || exit 1
  [ ! -e "$user_socket" ] || setfacl -b -m g::- -M "$user_list" "$user_socket"
)
# For connections that are open already: what incus-user's certificate for them opens.
user_cert() {   # user_cert <uid> <projects, as JSON>
  local list name fp
  list="$(incus config trust list --format csv --columns nf </dev/null)" || return 1
  while IFS=, read -r name fp _; do
    [ "$name" != "incus-user-$1" ] || incus query -X PATCH "/1.0/certificates/$fp" -d "{\"projects\": $2}" </dev/null || return 1
  done <<<"$list"
}
