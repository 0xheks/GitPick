#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/managed/bin"
mkdir -p .build/cache "$out"
flags=(-swift-version 5 -parse-as-library -D GITPICK_TESTING -module-cache-path .build/cache)
core=(Sources/{Models,GitEngine,GitDiagnostics,Library,Workspace,ManagedHTTPS,CredentialBridge}.swift Tests/FixtureVault.swift)
swiftc "${flags[@]}" "${core[@]}" Tools/CredentialHelper.swift -o "$out/git-credential-gitpick"
swiftc "${flags[@]}" "${core[@]}" Tools/GitPickCLI.swift -o "$out/gitpick"
