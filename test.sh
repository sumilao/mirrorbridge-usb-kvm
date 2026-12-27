#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
flags=(-swift-version 5 -target "$(uname -m)-apple-macosx14.0" -warnings-as-errors)
clang -O3 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Werror -c Sources/CaptureBridge.m -o .build/test-bridge.o
clang -O3 -fobjc-arc -mmacosx-version-min=14.0 -Wall -Werror Tests/CaptureBridgeTests.m .build/test-bridge.o -framework Foundation -framework CoreMedia -framework CoreVideo -framework AVFoundation -o .build/bridge-tests
.build/bridge-tests
swiftc "${flags[@]}" -import-objc-header Sources/CaptureBridge.h -typecheck Sources/*.swift
swiftc "${flags[@]}" Sources/StreamRecovery.swift Tests/StreamRecoveryTests.swift -o .build/stream-recovery-tests
.build/stream-recovery-tests
swiftc "${flags[@]}" Sources/FrameText.swift Tests/FrameTextTests.swift -o .build/frame-text-tests
.build/frame-text-tests
swiftc "${flags[@]}" Sources/{Wire,Helper}.swift Tests/HelperStatusTests.swift -o .build/helper-status-tests
.build/helper-status-tests
swiftc "${flags[@]}" Sources/Keyboard.swift Tests/KeyboardTests.swift -o .build/keyboard-tests
.build/keyboard-tests
swiftc "${flags[@]}" Sources/Wire.swift Tests/WireTests.swift -o .build/wire-tests
.build/wire-tests
swiftc "${flags[@]}" Sources/{Wire,RelativeMotion}.swift Tests/RelativeMotionTests.swift -o .build/relative-tests
.build/relative-tests
swiftc "${flags[@]}" Sources/{Controller,Wire,SerialPort,PortDiscovery}.swift Tests/LinkTests.swift -o .build/link-tests
.build/link-tests
swiftc "${flags[@]}" Sources/{Wire,RelativeMotion,Helper,Input,Keyboard}.swift Tests/InputTests.swift -o .build/input-tests
.build/input-tests
