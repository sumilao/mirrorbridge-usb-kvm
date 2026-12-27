#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="$PWD/镜桥 KVM.app"
mkdir -p .build "$app/Contents/MacOS" "$app/Contents/Resources"
clang -O3 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Werror -c Sources/CaptureBridge.m -o .build/CaptureBridge.o
swiftc -import-objc-header Sources/CaptureBridge.h .build/CaptureBridge.o -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -O -whole-module-optimization Sources/*.swift -o .build/MirrorKVM
cp .build/MirrorKVM "$app/Contents/MacOS/MirrorKVM.new"
mv -f "$app/Contents/MacOS/MirrorKVM.new" "$app/Contents/MacOS/MirrorKVM"
cp Resources/Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - --identifier local.jingqiao.MirrorKVM "$app"
codesign --verify --strict "$app"
printf '构建完成  %s\n' "$app"
