#!/bin/bash
# Lets a VM on this Mac open this Mac's simulators (feature mac-windows), over ssh
# with a key of its own that can only run the helper: no shell, no files, no
# forwarding, and only from this Mac's own VM networks. omacvm apply runs it.
#   access.sh on ID DIR    for the VM ID (a word), and into DIR what the VM needs:
#                          an ssh config, the key and this Mac's host key
#   access.sh off [ID]     takes it back again, without ID for every VM
#   access.sh status ID    on | off
# Exit 3: this Mac can't do it. It has no Xcode, or its Remote Login is off.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
keys="$HOME/Library/Application Support/omacvm/vm-keys"
allowed=$HOME/.ssh/authorized_keys
tag=omacvm-mac-windows

# authorized_keys without our line for a VM, or without any of ours.
others() { grep -v " $tag:${1:-[0-9a-z]*}\$" "$allowed" || true; }

# The file may be a link to one in the person's dotfiles, which stays one.
put() {
  local to
  to=$(readlink -f "$allowed")
  cat >"$to.omacvm"
  chmod 600 "$to.omacvm"
  mv -f "$to.omacvm" "$to"
}

off() {
  if [[ -f $allowed ]] && grep -q " $tag:${1:-[0-9a-z]*}\$" "$allowed"; then others "${1:-}" | put; fi
  if [[ -n ${1:-} ]]; then rm -f "$keys/$1.$tag" "$keys/$1.$tag.pub"
  else rm -f "$keys"/*."$tag" "$keys"/*."$tag.pub"; fi
}

case ${1:-} in
  on)
    id=${2:?ID} out=${3:?DIR} key=$keys/$2.$tag
    if ! xcrun --find simctl >/dev/null 2>&1; then
      off "$id"
      echo "this Mac has no Xcode, which brings the simulators" >&2
      exit 3
    fi
    # From the ssh server itself, as it makes its keys when somebody connects first.
    host=$(ssh-keyscan -T 5 -t ed25519 127.0.0.1 2>/dev/null | sed -n 's/^127\.0\.0\.1 ssh-ed25519 /ssh-ed25519 /p' | head -n 1)
    if [[ -z $host ]]; then
      off "$id"
      echo "Remote Login is off on this Mac (System Settings, General, Sharing)" >&2
      exit 3
    fi
    # In the command, sshd ends the line's quotes at a ", and the shell its own at a '.
    case $here in *[\"\'\\]*) echo "OmacVM is in a folder with a quote in its name: $here" >&2; exit 1 ;; esac
    if [[ ! -s $key ]]; then
      mkdir -p "$keys"
      chmod 700 "$keys"
      ssh-keygen -q -t ed25519 -N "" -C "$tag:$id" -f "$key"
    fi
    line="restrict,from=\"127.0.0.1,::1,192.168.77.*\",command=\"/bin/bash '$here/serve' --only\" $(cut -d' ' -f1,2 "$key.pub") $tag:$id"
    if ! grep -qxF -- "$line" "$allowed" 2>/dev/null; then
      (umask 077; mkdir -p "${allowed%/*}"; [[ -e $allowed ]] || : >"$allowed")
      { others "$id"; printf '%s\n' "$line"; } | put
    fi
    cat "$key" >"$out/key"
    printf 'omacvm-this-mac %s\n' "$host" >"$out/known_hosts"
    cat >"$out/config" <<EOF
Host omacvm-this-mac
  User "$(id -un)"
  HostKeyAlias omacvm-this-mac
  UserKnownHostsFile /etc/omacvm/mac-windows/known_hosts
  StrictHostKeyChecking yes
  IdentityFile /etc/omacvm/mac-windows/key
  IdentitiesOnly yes
EOF
    ;;
  off) off "${2:-}" ;;
  status) if grep -qs " $tag:${2:?ID}\$" "$allowed"; then echo on; else echo off; fi ;;
  *) sed -n '2,10s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
