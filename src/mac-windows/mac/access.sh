#!/bin/bash
# Lets a VM on this Mac open this Mac's simulators (feature mac-windows), over ssh
# with a key of its own that can only run the helper: no shell, no files, no
# forwarding, and only from this Mac's own VM networks. omacvm apply runs it.
#   access.sh on KEY DIR   for the VM whose control key is KEY (vm_key_file), and into
#                          DIR what the VM needs: an ssh config, the key and this
#                          Mac's host key
#   access.sh off [KEY]    takes it back again, without KEY for every VM
#   access.sh status KEY   on | off
# Exit 3: this Mac can't do it. It has no Xcode, or its Remote Login is off.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
allowed=$HOME/.ssh/authorized_keys

# Our own files are beside the VM's other keys, and the name in authorized_keys has the
# folder too, as OmacVM Test has VMs of the same names.
vm=${2:-} key=$vm.mac-windows support=${vm%/vm-keys/*}
line_of="omacvm-mac-windows:${vm:+${support##*/}-${vm##*/}}"

# has: whether our line for the VM is there, or any of ours without a VM.
if [[ -n $vm ]]; then ours=" $line_of\$"; else ours=" ${line_of}[0-9a-z-]*\$"; fi
has() { grep -qs -- "$ours" "$allowed"; }

# write [LINE]: authorized_keys without our line for the VM, and LINE at its end. The
# file may be a link to one in the person's dotfiles, which stays one. The new one has
# a name of its own, as another VM's apply may write at the same time.
write() {
  local to new
  to=$(readlink -f "$allowed")
  new=$(mktemp "$to.XXXXXX")
  grep -v -- "$ours" "$allowed" >"$new" || (( $? == 1 ))
  [[ -z ${1:-} ]] || printf '%s\n' "$1" >>"$new"
  mv -f "$new" "$to"
}

# hang_up: ends the connections that a simulator uses now, as sshd looks at a key only
# once, and those of the VM that serve still prepares. A window that may still open its
# simulator connects again by itself.
hang_up() {
  local pid cache
  # Its helpers run on when somebody deletes the folder.
  cache=$(cd "$HOME/Library/Caches" 2>/dev/null && pwd -P)/org.omacvm.mac-windows || return 0
  for pid in $(ps -axww -o pid=,args= | cache=$cache line=$line_of LC_ALL=C awk '
      index($0, ENVIRON["cache"] "/") && /omacvm-mac-window simulator / || index($0, "serve --only " ENVIRON["line"]) { print $1 }'); do
    while pid=$(ps -o ppid= -p "$pid" | tr -d ' ') && (( ${pid:-0} > 1 )); do
      case $(ps -o args= -p "$pid") in sshd*) kill "$pid" 2>/dev/null || true; break ;; esac
    done
  done
}

readable() { [[ ! -e $allowed || -r $allowed ]] || { echo "$allowed can't be read" >&2; exit 1; }; }

off() {
  local keys=("$key") one
  [[ -n $vm ]] || keys=("$HOME/Library/Application Support"/omacvm{,-test}/vm-keys/*.mac-windows)
  # A VM that never had a key has no line either.
  for one in "${keys[@]}"; do [[ ! -e $one ]] || readable; done
  if has; then
    write
    hang_up
  fi
  if [[ -n $vm ]]; then
    rm -f "$key" "$key.pub"
    [[ -n $(ls "$support"/vm-keys/*.mac-windows 2>/dev/null) ]] || rm -rf -- "${support:?}/mac-windows"
  else
    for support in "$HOME/Library/Application Support"/{omacvm,omacvm-test}; do
      rm -f "$support"/vm-keys/*.mac-windows{,.pub}
      rm -rf -- "${support:?}/mac-windows"
    done
  fi
}

cannot() { off; echo "$1" >&2; exit 3; }

case ${1:-} in
  on)
    : "${vm:?KEY}"
    out=${3:?DIR}
    readable
    # xcode-select first, as xcrun without the Command Line Tools opens a dialog.
    { xcode-select -p && xcrun --find simctl; } >/dev/null 2>&1 || cannot "this Mac has no Xcode, which brings the simulators"
    # From the ssh server itself, as it makes its keys when somebody connects first.
    host=$(ssh-keyscan -T 5 -t ed25519 127.0.0.1 2>/dev/null | sed -n 's/^127\.0\.0\.1 ssh-ed25519 /ssh-ed25519 /p' | head -n 1) || host=""
    [[ -n $host ]] || cannot "Remote Login is off on this Mac (System Settings, General, Sharing)"
    # In the command, sshd ends the line's quotes at a ", and the shell its own at a '.
    case $support in *[\"\'\\]*) echo "a folder with a quote in its name: $support" >&2; exit 1 ;; esac
    # A copy that stays: apply runs from one that goes when it ends.
    mkdir -p "$support/vm-keys"
    chmod 700 "$support/vm-keys"
    rm -rf -- "${support:?}/mac-windows.new"
    cp -R "$here" "$support/mac-windows.new"
    rm -rf -- "${support:?}/mac-windows"
    mv "$support/mac-windows.new" "$support/mac-windows"
    [[ -s $key ]] || ssh-keygen -q -t ed25519 -N "" -C "$line_of" -f "$key"
    line="restrict,from=\"127.0.0.1,::1,192.168.77.*\",command=\"/bin/bash '$support/mac-windows/serve' --only $line_of\" $(cut -d' ' -f1,2 "$key.pub") $line_of"
    if ! grep -qsxF -- "$line" "$allowed"; then
      (umask 077; mkdir -p "${allowed%/*}"; [[ -e $allowed ]] || : >"$allowed")
      write "$line"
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
  off) off ;;
  status) : "${vm:?KEY}"; if has; then echo on; else echo off; fi ;;
  *) sed -n '2,11s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
