#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
cache="$PWD/.build/cache"
mkdir -p "$cache"
stage="$(mktemp -d "$PWD/.build/build.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/GitPick.app"
app="$bundle/Contents"
mkdir -p "$app/MacOS" "$app/Resources" "$app/Helpers"
flags=(-swift-version 5 -O -whole-module-optimization -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$cache" -parse-as-library)
swiftc "${flags[@]}" Sources/*.swift -o "$app/MacOS/GitPick"
core=(Sources/{Models,GitEngine,GitDiagnostics,Library,Workspace,ManagedHTTPS,CredentialBridge,HTTPSVault}.swift)
swiftc "${flags[@]}" "${core[@]}" Tools/CredentialHelper.swift -o "$app/Helpers/git-credential-gitpick"
swiftc "${flags[@]}" "${core[@]}" Tools/GitPickCLI.swift -o "$app/Helpers/gitpick"
swift -module-cache-path "$cache" Tools/MakeIcon.swift "$stage/icons"
cp "$stage/icons/AppIcon.icns" "$app/Resources/"
cp Tools/Info.plist "$app/"
codesign --force --sign - --identifier dev.gitpick.mac.credential "$app/Helpers/git-credential-gitpick"
codesign --force --sign - --identifier dev.gitpick.mac.cli "$app/Helpers/gitpick"
codesign --force --sign - --identifier dev.gitpick.mac "$bundle"
codesign --verify --deep --strict "$bundle"
if [[ -e GitPick.app ]]; then
    mv GitPick.app "$stage/previous.app"
    mv "$bundle" . || { mv "$stage/previous.app" GitPick.app; exit 1; }
else
    mv "$bundle" .
fi
echo "已生成 $PWD/GitPick.app 和 $PWD/gitpick"
