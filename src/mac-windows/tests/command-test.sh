#!/bin/bash
# omacvm-mac with stand-ins for ssh, the window, Hyprland and Omarchy's menu. The
# stand-in ssh runs what it gets in a home folder of its own, as the Mac would.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
mkdir -p "$t"/{bin,home,mac,share/mac,own}
export HOME=$t/home XDG_CONFIG_HOME=$t/home/.config XDG_STATE_HOME=$t/home/.state PATH=$t/bin:$PATH T=$t
export OMACVM_MAC_SHARE=$t/share OMACVM_MAC_WINDOW=$t/bin/window OMACVM_MAC_OWN=$t/own
M=$here/../guest/omacvm-mac

cat >"$t/bin/ssh" <<'EOF'
#!/bin/bash
while [[ $1 == -* ]]; do
  case $1 in -T) shift ;; *) echo "$1 $2" >>"$T/ssh-options"; shift 2 ;; esac
done
host=$1 command=$2
case $host in
  asleep) echo "ssh: connect to host asleep port 22: Connection timed out" >&2; exit 255 ;;
  stranger) echo "user@stranger: Permission denied (publickey)." >&2; exit 255 ;;
  nowhere) echo "ssh: Could not resolve hostname nowhere: Name or service not known" >&2; exit 255 ;;
esac
[[ ! -t 0 ]] || read -r _ # as ssh does
cd "$T/mac" && exec /bin/bash -c "${command//\/usr\/bin\/tar/tar}"
EOF
# The helper: answers from a file, and logs what it was asked.
cat >"$t/share/mac/serve" <<'EOF'
#!/bin/bash
echo "$*" >>"$T/served"
case $2 in
  simulators) if [[ -e $T/broken ]]; then echo "mac-windows: This Mac has no Xcode, which brings the simulators." >&2; exit 1; fi; cat "$T/list" ;;
  create) echo NEW-UDID ;;
  apps) echo '[{"id":"com.apple.Safari","name":"Safari"},{"id":"com.example.it","name":"Dave'"'"'s App; $(touch /tmp/no)"}]' ;;
esac
EOF
cat >"$t/list" <<'EOF'
[{"udid":"AAAA-1","name":"iPhone 17","system":"iOS 27.3","type":"iPhone 17","booted":true,"width":1206,"height":2622,"scale":3},
 {"udid":"BBBB-2","name":"iPhone 17","system":"iOS 27.3","type":"iPhone 17","booted":false,"width":1206,"height":2622,"scale":3},
 {"udid":"CCCC-3","name":"Dave's iPad; $(touch /tmp/no)","system":"iPadOS 27.3","type":"iPad mini (A20 Pro)","booted":false,"width":1488,"height":2266,"scale":2},
 {"name":"iPhone Air","system":"iOS 27.3","type":"iPhone Air","booted":false,"width":1260,"height":2736,"scale":3}]
EOF
printf '#!/bin/bash\nprintf "%%s|" "$@" >>"$T/windows"; echo >>"$T/windows"\n' >"$t/bin/window"
printf '#!/bin/bash\nshift 2; exec "$@"\n' >"$t/bin/systemd-cat"
printf '#!/bin/bash\nif [[ $1 == clients ]]; then cat "$T/clients"; else echo "$*" >>"$T/hyprctl"; fi\n' >"$t/bin/hyprctl"
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >"$T/menu"; [[ -s $T/pick ]] && cat "$T/pick"\n' >"$t/bin/omarchy-menu-select"
printf '#!/bin/bash\necho macmini\n' >"$t/bin/omarchy-menu-input"
printf '#!/bin/bash\necho "${*: -1}" >>"$T/notes"\n' >"$t/bin/omarchy-notification-send"
printf '#!/bin/bash\ncat >"$T/clipboard"\n' >"$t/bin/wl-copy"
chmod +x "$t"/bin/* "$t/share/mac/serve"
echo '[]' >"$t/clients"

fail=0
expect() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: wanted [$2], got [$3]"; fail=1; fi; }
# What it says with a menu around it, as here it has no terminal.
says() { rm -f "$t/notes"; "$M" "$@" >/dev/null 2>&1 || true; cat "$t/notes" 2>/dev/null || true; }
wait_for() { for _ in {1..50}; do [[ -s $1 ]] && return; sleep 0.05; done; }

expect "no Mac: says how to name one" "No Mac is set up yet. Run omacvm-mac use HOST to pick one." "$(says open simulator)"
expect "no answer: says why that may be" "asleep does not answer. It may be asleep, or its Remote Login is off." "$(says use asleep)"
expect "a login that is refused" "stranger does not let this VM in. Check that this works in a terminal: ssh stranger" "$(says use stranger)"
expect "a name that ssh does not know" "There is no Mac called nowhere. Check ~/.ssh/config, or name another one: omacvm-mac use HOST" "$(says use nowhere)"
expect "a Mac that did not answer is not kept" "" "$(ls "$XDG_CONFIG_HOME/omacvm/mac-windows" 2>/dev/null)"
expect "the first use copies the helper over" "Preparing macmini. This can take up to a minute.
Using macmini for Mac windows." "$(says use macmini)"
expect "the copy is complete" "serve" "$(ls "$t/mac/Library/Caches/org.omacvm.mac-windows/"source-*)"
expect "a second use doesn't copy" "Using macmini for Mac windows." "$(says use macmini)"
expect "ssh never asks and never waits long" "1" "$(grep -c 'BatchMode=yes' <(sort -u "$t/ssh-options"))"

expect "the list: name, system, and what tells twins apart" "iPhone 17 iOS 27.3, running, AAAA
iPhone 17 iOS 27.3, BBBB
Dave's iPad; \$(touch /tmp/no) iPadOS 27.3
iPhone Air iOS 27.3" "$("$M" simulators | tr -s ' ')"

expect "in a terminal it answers too" "3 0" "$(rc=0; script -qec "timeout --foreground -k 1 10 $M simulators" /dev/null </dev/null >"$t/terminal" || rc=$?; echo "$(grep -c iOS "$t/terminal") $rc")"

"$M" open simulator iphone air
wait_for "$t/windows"
expect "a type without a device gets one, and the window knows its shape" \
  "--title|iPhone Air|--shape|1260x2736@3|--corner|0.14|--touch|1|--mac|macmini|$(readlink -f "$M")|macmini|simulator|NEW-UDID|" "$(cat "$t/windows")"
expect "what the Mac gets is safe for a shell" "1 create iPhone%20Air" "$(grep create "$t/served")"

rm "$t/windows"; printf 'AAAA-1\n' >"$XDG_STATE_HOME/omacvm/mac-windows-last"
"$M" open simulator
wait_for "$t/windows"
expect "without a name: the last one" "AAAA-1" "$(tail -n 1 "$t/windows" | awk -F'|' '{ print $(NF - 1) }')"

# A second window for the same simulator: a process that has its UDID, and Hyprland that knows it.
bash -c 'exec -a "window macmini simulator AAAA-1 " sleep 60' & other=$!
printf '[{"class":"omacvm-simulator","pid":%s,"address":"0xabc"}]' "$other" >"$t/clients"
rm "$t/windows"
"$M" open simulator AAAA-1; sleep 0.3
expect "open already: comes to the front, no second window" "dispatch hl.dsp.focus({ window = \"address:0xabc\" }) none" \
  "$(cat "$t/hyprctl") $(cat "$t/windows" 2>/dev/null || echo none)"
kill "$other"; echo '[]' >"$t/clients"

printf 'Dave'"'"'s iPad; $(touch /tmp/no)\tiPadOS 27.3' >"$t/pick"
"$M" choose simulator
wait_for "$t/windows"
expect "chosen from the menu, a title is only a title" "Dave's iPad; \$(touch /tmp/no)|--shape|1488x2266@2|--corner|0.02" "$(cut -d'|' -f2-6 "$t/windows")"
rm -f "$t/pick" "$t/windows"
"$M" choose simulator; sleep 0.3
expect "nothing chosen: no window" "none" "$(cat "$t/windows" 2>/dev/null || echo none)"
rm -r "$XDG_CONFIG_HOME/omacvm"; printf 'iPhone 17\tiOS 27.3, BBBB' >"$t/pick"
"$M" choose simulator
wait_for "$t/windows"
expect "from the launcher without a Mac: asks for it, then opens" "macmini BBBB-2" "$(awk -F'|' '{ print $10, $(NF - 1) }' "$t/windows")"
expect "and asks the Mac for its list only once" 1 "$(tail -n 1 "$t/served" | grep -c simulators)"

expect "a name that isn't there" "macmini has no simulator \"iPhone 3G\". Run omacvm-mac simulators to see the list." "$(says open simulator "iPhone 3G")"
touch "$t/broken"
expect "what the helper says reaches the person" "macmini: This Mac has no Xcode, which brings the simulators." "$(says simulators)"
rm "$t/broken"

# The apps of the Mac, beside its simulators.
expect "the apps: only their names" "Safari
Dave's App; \$(touch /tmp/no)" "$("$M" apps | sed 's/ *$//')"
rm -f "$t/windows"; "$M" open app safari; wait_for "$t/windows"
expect "an app: the whole window, with a pointer" "--title|Safari|--shape|2560x1600@2|--corner|0|--touch|0|--mac|macmini|$(readlink -f "$M")|macmini|app|com.apple.Safari|" "$(cat "$t/windows")"
rm "$t/windows"; "$M" open app; wait_for "$t/windows"
expect "without a name: the last app, and the last simulator stays" "com.apple.Safari BBBB-2" \
  "$(awk -F'|' '{ print $(NF - 1) }' "$t/windows") $(cat "$XDG_STATE_HOME/omacvm/mac-windows-last")"
printf 'Dave'"'"'s App; $(touch /tmp/no)' >"$t/pick"; rm "$t/windows"
"$M" choose app; wait_for "$t/windows"
expect "an app from the menu" "com.example.it" "$(awk -F'|' '{ print $(NF - 1) }' "$t/windows")"
bash -c 'exec -a "window mini app com.apple.Safari " sleep 60' & other=$!
printf '[{"class":"omacvm-mac-app","pid":%s,"address":"0xdef"}]' "$other" >"$t/clients"; rm "$t/windows"
"$M" open app safari; wait_for "$t/windows"
expect "the same app of another Mac is another window" "macmini" "$(awk -F'|' '{ print $(NF - 3) }' "$t/windows")"
kill "$other"; echo '[]' >"$t/clients"
expect "a window connects to its own Mac again" "ssh: connect to host asleep port 22: Connection timed out" "$("$M" --connect asleep app com.apple.Safari 2>&1 || true)"
expect "an app that isn't there" "macmini has no app \"Pages\". Run omacvm-mac apps to see the list." "$(says open app Pages)"

expect "use this without a way in" "This VM's Mac is not set up for simulators. Make sure Xcode is installed and Remote Login is on. Then run omacvm apply on the Mac." "$(says use this)"
expect "and the Mac from before stays" macmini "$(cat "$XDG_CONFIG_HOME/omacvm/mac-windows/host")"
printf 'Host omacvm-this-mac\n' >"$t/own/config"; : >"$t/ssh-options"
expect "the VM's own Mac" "Using simulators from this VM's Mac." "$(says use this)"
expect "the apps of the VM's own Mac stay there" "Apps on the Mac running this VM stay there. Run omacvm-mac use HOST to pick another Mac." "$(says open app Safari)"
"$M" simulators >/dev/null
says use macmini >/dev/null; : >"$t/ssh-options"; says use macmini >/dev/null
expect "another Mac again: nothing of that stays" "" "$(grep -E -- '^-F|HostName' "$t/ssh-options" || true)"
rm "$XDG_CONFIG_HOME/omacvm/mac-windows/host"; "$M" simulators >/dev/null
expect "it is asked with the VM's own key, over the VM's link" "-F $t/own/config HostName" "$(grep -- '^-F' "$t/ssh-options") $(grep -o HostName "$t/ssh-options")"

for _ in 1 2 3; do echo "-----PNG-----" | OMARCHY_SCREENSHOT_DIR=$t/pictures "$M" --save "iPhone 17 (Dave's)" & done; wait
expect "screenshots go where Omarchy's go, and none replaces another" "3 iphone-17-dave-s" \
  "$(find "$t/pictures" -name '*.png' | wc -l | tr -d ' ') $(ls "$t/pictures" | sed -E 's/^screenshot-[0-9-]+_[0-9]{2}-[0-9]{2}-[0-9]{2}-//; s/(-2)*\.png$//' | sort -u)"
rc=0; "$M" nonsense >/dev/null 2>&1 || rc=$?
expect "something else: the usage" 2 "$rc"
exit $fail
