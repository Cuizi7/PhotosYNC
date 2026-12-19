#!/bin/zsh -f
set -euo pipefail
umask 077
tool="${0:A:h}"
repo="${tool:h:h}"
if (( $# < 1 || $# > 2 )); then
  print -u2 '用法  repair.command 本机核对清单目录 [--preview | --verify | --apply-129 | --resume]'
  exit 64
fi
mkdir -p "$repo/work"
build=$(/usr/bin/mktemp -d "$repo/work/edited-copy-build.XXXXXXXX")
/usr/bin/xcrun swiftc -target "$(/usr/bin/uname -m)-apple-macosx13.0" -swift-version 5 -parse-as-library \
  "$repo"/Sources/Sync/*.swift "$repo/Sources/Mac/PhotoKitLibrary.swift" \
  "$tool"/Core/*.swift "$tool"/*.swift \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$tool/Info.plist" \
  -o "$build/EditedCopyRepair"
exec "$build/EditedCopyRepair" "$@"
