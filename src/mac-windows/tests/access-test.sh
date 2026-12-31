#!/bin/bash
# What a VM may do on its own Mac (mac/access.sh, mac/serve): its key in
# authorized_keys, and what a real sshd then lets it do. The helper is a stand-in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(cd "$(mktemp -d)" && pwd -P)
sshd="" open=""
trap '[[ -z $sshd ]] || kill "$sshd"; [[ -z $open ]] || kill "$open" 2>/dev/null || true; rm -rf -- "${t:?}"' EXIT
fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }

mkdir -p "$t"/{bin,home,out,out2,dotfiles} "$t/copy"
# As omacvm apply does: from a copy that is gone when it ends.
A() { cp -R "$here/../mac" "$t/copy/mac"; local rc=0; "$t/copy/mac/access.sh" "$@" || rc=$?; rm -rf -- "${t:?}/copy/mac"; return $rc; }
export HOME=$t/home PATH=$t/bin:$PATH
port=$((20000 + RANDOM % 20000))
printf '#!/bin/bash\n[[ ! -e "%s/no-xcode" ]]\n' "$t" | tee "$t/bin/xcrun" >"$t/bin/xcode-select"
real=$(command -v ssh-keyscan)
printf '#!/bin/bash\n"%s" -p %s "$@" | sed "s/^\\[127.0.0.1\\]:%s /127.0.0.1 /"; exit "${PIPESTATUS[0]}"\n' "$real" "$port" "$port" >"$t/bin/ssh-keyscan"
command -v shasum >/dev/null || printf '#!/bin/bash\nexec sha256sum\n' >"$t/bin/shasum"
chmod +x "$t"/bin/*
support="$HOME/Library/Application Support/omacvm"
# Two VMs, and one of OmacVM Test with the first one's name.
vm1=$support/vm-keys/aa1 vm2=$support/vm-keys/bb2 test1=$support-test/vm-keys/aa1

rc=0; why=$(A on "$vm1" "$t/out" 2>&1) || rc=$?
expect "Remote Login off: says so, and no key goes in" "3 Remote Login is off on this Mac (System Settings, General, Sharing) none" \
  "$rc $why $(cat "$HOME/.ssh/authorized_keys" 2>/dev/null || echo none)"

ssh-keygen -q -t ed25519 -N "" -f "$t/hostkey"
cat >"$t/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $t/hostkey
AuthorizedKeysFile $HOME/.ssh/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
PidFile none
SetEnv PATH=$PATH HOME=$HOME
EOF
[[ $(uname) != Linux || -d /run/sshd ]] || mkdir /run/sshd 2>/dev/null || sudo mkdir /run/sshd
# OpenSSH 9.8 and newer shut out an address after a few refused logins, as some here are.
! /usr/sbin/sshd -t -f "$t/sshd_config" -o PerSourcePenalties=no 2>/dev/null || echo "PerSourcePenalties no" >>"$t/sshd_config"
/usr/sbin/sshd -D -e -f "$t/sshd_config" 2>"$t/sshd.log" & sshd=$!
for _ in {1..50}; do [[ -n $(ssh-keyscan 127.0.0.1 2>/dev/null) ]] && break; sleep 0.1; done

# The person's own keys, in a file that is a link and has no newline at its end.
mkdir -p "$HOME/.ssh"
printf 'ssh-ed25519 AAAAmine me@home\nssh-rsa AAAAold work' >"$t/dotfiles/keys"
ln -s "$t/dotfiles/keys" "$HOME/.ssh/authorized_keys"
A on "$vm1" "$t/out"; A on "$vm2" "$t/out2"; A on "$test1" "$t/out2"
lines() { cut -c1-40 "$HOME/.ssh/authorized_keys" | cut -d, -f1; }
expect "one line for each VM, after the person's own" "ssh-ed25519 AAAAmine me@home
ssh-rsa AAAAold work
restrict
restrict
restrict" "$(lines)"
expect "the link stays a link" "$t/dotfiles/keys" "$(readlink "$HOME/.ssh/authorized_keys")"
sum=$(cksum <"$t/dotfiles/keys"); A on "$vm1" "$t/out"
expect "again: nothing changes" "$sum" "$(cksum <"$t/dotfiles/keys")"
expect "status" "on off" "$(A status "$vm1") $(A status "$support/vm-keys/cc3")"

# As the VM: its three files, and a port of ours in place of 22.
sed -i.bak "s#/etc/omacvm/mac-windows/#$t/out/#" "$t/out/config"; chmod 600 "$t/out/key"
vm() { ssh -T -F "$t/out/config" -o HostName=127.0.0.1 -o Port="$port" -o BatchMode=yes omacvm-this-mac "$@" 2>&1; }
# The helper, as if serve had built it.
cd "$support/mac-windows"
digest=$(LC_ALL=C; cat ./*.swift ./*.h build.sh Info.plist | shasum -a 256 | cut -c1-16)
cd "$t"
helper="$HOME/Library/Caches/org.omacvm.mac-windows/$digest/OmacVM Mac Windows.app/Contents/MacOS"
mkdir -p "$helper"
printf '#!/bin/bash\nprintf "<%%s>" "$@"\n[[ $1 != simulator ]] || while read -r _; do :; done\n' >"$helper/omacvm-mac-window"; chmod +x "$helper/omacvm-mac-window"
expect "the VM runs the helper" "<simulators>" "$(vm "/bin/bash Library/Caches/org.omacvm.mac-windows/source-1/serve 1 simulators")"
expect "nothing in its words reaches a shell" "<create><\$(id)><;><id><*>" "$(vm '/bin/bash x/serve 1 create $(id) ; id *')"
# What the VM copies to another Mac keeps its date, and that may be old.
copied=$HOME/Library/Caches/org.omacvm.mac-windows/source-1
cp -R "$here/../mac" "$copied"
printf '#!/bin/bash\nto="$1/OmacVM Mac Windows.app/Contents/MacOS"; mkdir -p "$to"\nprintf "#!/bin/bash\\necho built\\n" >"$to/omacvm-mac-window"; chmod +x "$to/omacvm-mac-window"\n' >"$copied/build.sh"
touch -t 202001010000 "$copied"
expect "the first build on another Mac keeps an old source folder" "built yes" "$("$copied/serve" 1 simulators 2>/dev/null) $([[ -x $copied/serve ]] && echo yes || echo no)"
old="mac-windows: The Mac and the VM have different versions of OmacVM. Update both."
expect "another version: says so" "$old" "$(vm "/bin/bash x/serve 9 simulators")"
expect "any other command: nothing runs" "$old $old" "$(vm id) $(vm "cat /etc/passwd")"
for asked in "leave x inf" "app Safari" "apps" "session /tmp/x y" ""; do
  expect "only what the VM needs, so not [${asked%% *}]" "mac-windows: A VM can't ask its own Mac for that." "$(vm "/bin/bash x/serve 1 $asked")"
done
# An app's window for a VM on another Mac. macOS keeps an answer with the app's path.
place="$HOME/Library/Caches/org.omacvm.mac-windows/OmacVM Mac Windows.app/Contents/MacOS/omacvm-mac-window"
serve() { bash "$support/mac-windows/serve" 1 app "Text Edit" 2>&1; }
expect "an app's window" "<app><Text Edit>" "$(serve)"
expect "it runs from its own place" yes "$(cmp -s "$helper/omacvm-mac-window" "$place" && echo yes)"
echo "# newer" >>"$helper/omacvm-mac-window"
expect "a newer one takes the same place" "<app><Text Edit> yes" "$(serve) $(cmp -s "$helper/omacvm-mac-window" "$place" && echo yes)"
expect "and nothing is left over" "" "$(ls "$HOME/Library/Caches/org.omacvm.mac-windows" | grep '^new\.')"
expect "no command: no shell" "$old" "$(vm </dev/null)"
expect "no files" "no" "$(sftp -F "$t/out/config" -o HostName=127.0.0.1 -o Port="$port" -b - omacvm-this-mac <<<ls >/dev/null 2>&1 && echo yes || echo no)"
forward=$(vm -o ExitOnForwardFailure=yes -R 0:127.0.0.1:1 "/bin/bash x/serve 1 simulators" || true)
expect "no forwarding" "yes" "$([[ $forward == *"forwarding failed"* && $forward != *"<simulators>"* ]] && echo yes || echo "$forward")"
cp "$t/out/known_hosts" "$t/known_hosts"
ssh-keygen -q -t ed25519 -N "" -f "$t/other"
echo "omacvm-this-mac $(cut -d' ' -f1,2 "$t/other.pub")" >"$t/out/known_hosts"
expect "never another Mac in its place" "yes" "$([[ $(vm "/bin/bash x/serve 1 simulators") == *"verification failed"* ]] && echo yes || echo no)"
cp "$t/known_hosts" "$t/out/known_hosts"

# A window that is open, and a connection that can start more without its key.
mkfifo "$t/hold"; exec 7<>"$t/hold"
vm -o ControlMaster=yes -o ControlPath="$t/shared" "/bin/bash x/serve 1 simulator A" <"$t/hold" >"$t/open" & open=$!
for _ in {1..50}; do [[ -s $t/open ]] && break; sleep 0.1; done
again() { ssh -T -F "$t/out/config" -o ControlPath="$t/shared" -o BatchMode=yes omacvm-this-mac "/bin/bash x/serve 1 simulators" 2>&1; }
expect "a second window over one connection" "<simulator><A> <simulators>" "$(cat "$t/open") $(again)"
sed -i.bak '/:omacvm-aa1$/d' "$t/dotfiles/keys"
expect "a connection from before asks after its key went: refused" "mac-windows: This VM no longer has access to this Mac's simulators." "$(again)"
A on "$vm1" "$t/out"; sed -i.bak "s#/etc/omacvm/mac-windows/#$t/out/#" "$t/out/config"

rm -rf -- "${helper%/"$digest"/*}" # the window's helper runs on without it
A off "$vm1"
for _ in {1..50}; do kill -0 "$open" 2>/dev/null || break; sleep 0.1; done
expect "off: an open window loses its connection" "ended" "$(kill -0 "$open" 2>/dev/null && echo open || echo ended)"
# One that is still building its helper.
A on "$vm1" "$t/out"; sed -i.bak "s#/etc/omacvm/mac-windows/#$t/out/#" "$t/out/config"
printf '#!/bin/bash\n: >"%s/builds"\nsleep 20\n' "$t" >"$support/mac-windows/build.sh"
vm "/bin/bash x/serve 1 simulator A" <"$t/hold" >/dev/null & open=$!
for _ in {1..50}; do [[ -e $t/builds ]] && break; sleep 0.1; done
A off "$vm1"
for _ in {1..50}; do kill -0 "$open" 2>/dev/null || break; sleep 0.1; done
expect "off: one that is about to open too" "yes ended" "$([[ -e $t/builds ]] && echo yes) $(kill -0 "$open" 2>/dev/null && echo open || echo ended)"
exec 7>&-
expect "off: only this VM's line goes" "2 0 1 1" "$(grep -c '^ssh-' "$t/dotfiles/keys") $(grep -c ':omacvm-aa1$' "$t/dotfiles/keys" || true) $(grep -c ':omacvm-bb2$' "$t/dotfiles/keys") $(grep -c ':omacvm-test-aa1$' "$t/dotfiles/keys")"
expect "and its key is refused" "yes" "$([[ $(vm id) == *"Permission denied"* ]] && echo yes || echo no)"
touch "$t/no-xcode"; rc=0; why=$(A on "$vm2" "$t/out2" 2>&1) || rc=$?
expect "no Xcode any more: says so, and the key goes" "3 this Mac has no Xcode, which brings the simulators off" "$rc $why $(A status "$vm2")"
expect "the last VM off: the helper's source goes too" "no" "$([[ -e $support/mac-windows ]] && echo yes || echo no)"
rm "$t/no-xcode"; A on "$vm2" "$t/out2"
if [[ $(id -u) != 0 ]]; then
  chmod 200 "$t/dotfiles/keys"; rc=0; A off "$vm2" 2>/dev/null || rc=$?; chmod 600 "$t/dotfiles/keys"
  expect "authorized_keys that can't be read: stays as it is" "1 2 2" "$rc $(grep -c '^ssh-' "$t/dotfiles/keys") $(grep -c '^restrict' "$t/dotfiles/keys")"
  chmod 200 "$t/dotfiles/keys"; rc=0; A off "$support/vm-keys/omacvm-cc3" 2>/dev/null || rc=$?; chmod 600 "$t/dotfiles/keys"
  expect "and that is no error for a VM that never had a key" 0 "$rc"
fi
A off
expect "off for every VM: the file is as it was" "ssh-ed25519 AAAAmine me@home
ssh-rsa AAAAold work" "$(cat "$t/dotfiles/keys")"
expect "and nothing else is left" "" "$(find "$support" "$support-test" -type f)$(find "$support" "$support-test" -name mac-windows)"
exit $fail
