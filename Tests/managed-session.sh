#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d /private/tmp/gitpick-session-XXXXXXXX)"
trap 'rm -rf "$tmp"' EXIT
out="$PWD/.build/managed/bin"
swiftc -swift-version 5 -parse-as-library -D GITPICK_TESTING -module-cache-path .build/cache \
    Sources/{Models,GitEngine,GitDiagnostics,Library,Workspace,ManagedHTTPS,CredentialBridge,Session}.swift \
    Tests/{FixtureVault,ManagedSessionTests}.swift -o "$out/Session"
env -i PATH=/usr/bin:/bin HOME="$tmp" TMPDIR="$tmp" XDG_CONFIG_HOME="$tmp" \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GITPICK_LIBRARY="$tmp/accounts.json" "$out/Session"
