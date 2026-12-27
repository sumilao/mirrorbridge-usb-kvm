#!/bin/bash
# Optional macOS cross-language regression tests. Offline, no Windows APIs or USB access.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
if [[ -x .build/dev/rt/dotnet && -f .build/dev/compiler/tasks/netcore/bincore/csc.dll ]]; then
    runtime=".build/dev/rt/dotnet"
    compiler=".build/dev/compiler/tasks/netcore/bincore/csc.dll"
elif command -v dotnet >/dev/null; then
    runtime=dotnet
    compiler="$(dotnet --list-sdks | awk '/^8\./ {gsub(/[][]/,"",$2); print $2 "/" $1 "/Roslyn/bincore/csc.dll"}' | tail -1)"
else
    echo '可选的跨平台测试需要 .NET 8 SDK。' >&2
    exit 1
fi
version="$("$runtime" --list-runtimes | awk '/^Microsoft.NETCore.App 8\./ {print $2}' | tail -1)"
directory="$("$runtime" --list-runtimes | awk '/^Microsoft.NETCore.App 8\./ {gsub(/[][]/,"",$3); print $3 "/" $2}' | tail -1)"
if [[ -z "$version" || ! -f "$compiler" || ! -d "$directory" ]]; then
    echo '找不到 .NET 8 运行环境或 C# 编译器。' >&2
    exit 1
fi
refs=()
for file in "$directory"/*.dll; do refs+=("-r:$file"); done
config=.build/helper-tests.runtimeconfig.json
printf '{"runtimeOptions":{"tfm":"net8.0","framework":{"name":"Microsoft.NETCore.App","version":"%s"}}}\n' "$version" > "$config"
for name in HelperSessionTests TargetScreenTests ProtocolPeer; do
    "$runtime" "$compiler" -nologo -noconfig -nostdlib -langversion:5 -target:exe -optimize+ \
        "${refs[@]}" -out:".build/$name.dll" Windows/Session.cs Windows/TargetScreen.cs Tests/OfflineSystemEvents.cs "Tests/$name.cs"
    if [[ "$name" != ProtocolPeer ]]; then
        "$runtime" exec --runtimeconfig "$config" ".build/$name.dll"
    fi
done
swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -warnings-as-errors \
    Sources/{Wire,Controller,PortDiscovery,SerialPort,Helper}.swift Tests/ProtocolPeer.swift -o .build/protocol-peer
.build/protocol-peer | "$runtime" exec --runtimeconfig "$config" .build/ProtocolPeer.dll | .build/protocol-peer verify
