#!/bin/bash
# Mac windows without a Mac and without a desktop:
#   run.sh          both parts below
#   run.sh vm       the window builds with -Werror, its connection and its keys
#                   (client-test.c), omacvm-mac with a stand-in ssh (command-test.sh)
#                   and the VM step (install-test.sh); needs the libraries of guest/build.sh
#   run.sh mac      what the VM may do on its own Mac, against a real sshd
#                   (access-test.sh); on macOS too, and there also how long a
#                   new picture waits (stream-test.swift) and the size of an
#                   app's display (desk-test.swift)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd -P)
t=$(mktemp -d)
trap 'rm -rf -- "${t:?}"' EXIT
case ${1:-all} in all|vm)
  "$here/../guest/build.sh" "$t" >/dev/null
  rc=0; "$t/omacvm-mac-window" 2>/dev/null || rc=$?
  [[ $rc == 2 ]] || { echo "FAIL omacvm-mac-window without arguments: exit $rc, wanted 2"; exit 1; }
  echo "ok   the window builds with -Werror and checks its arguments"
  # shellcheck disable=SC2046
  cc -O1 -g -Wall -Wextra -Werror -I"$here/../guest" -o "$t/client-test" "$here/client-test.c" "$here/../guest/link.c" "$here/../guest/keys.c" \
    $(pkg-config --cflags --libs libavcodec libavutil xkbcommon)
  "$t/client-test" 2>/dev/null
  "$here/command-test.sh"
  "$here/install-test.sh" ;;
esac
case ${1:-all} in all|mac)
  "$here/access-test.sh"
  if [[ $(uname) == Darwin ]]; then
    swiftc -O -swift-version 5 -parse-as-library -o "$t/stream-test" "$here/stream-test.swift" "$here/../mac/"{Streamer,Source,Wire}.swift
    "$t/stream-test" >/dev/null
    swiftc -swift-version 5 -import-objc-header "$here/../mac/Private.h" -o "$t/desk-test" "$here/desk-test.swift" "$here/../mac/Desk.swift" "$here/../mac/Wire.swift"
    "$t/desk-test"
  fi ;;
esac
