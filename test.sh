#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build/cache
flags=(-swift-version 5 -parse-as-library -module-cache-path .build/cache)
swiftc "${flags[@]}" Sources/IDEASettings.swift Tests/IDEASettingsTests.swift -o .build/IDEASettingsTests
.build/IDEASettingsTests
swiftc "${flags[@]}" Sources/{IDEASettings,IDEAHelper}.swift Tests/IDEAHelperTests.swift -o .build/IDEAHelperTests
.build/IDEAHelperTests
core=(Sources/{Models,GitEngine,GitDiagnostics,Library,Workspace,ManagedHTTPS,CredentialBridge,HTTPSVault}.swift)
for suite in GitEngineTests LibraryTests; do
    swiftc "${flags[@]}" "${core[@]}" "Tests/$suite.swift" -o ".build/$suite"
    ".build/$suite"
done
swiftc "${flags[@]}" Sources/KeyTools.swift Tests/KeyToolsTests.swift -o .build/KeyToolsTests
.build/KeyToolsTests
swiftc "${flags[@]}" "${core[@]}" Tools/GitPickCLI.swift -o .build/gitpick
Tests/cli.sh "$PWD/.build/gitpick"
swiftc "${flags[@]}" "${core[@]}" Sources/Session.swift Tests/SessionTests.swift -o .build/SessionTests
.build/SessionTests
# Same deployment target as build.sh, so an API newer than macOS 14 fails here first.
swiftc "${flags[@]}" -target "$(uname -m)-apple-macosx14.0" -typecheck Sources/*.swift
swiftc "${flags[@]}" -D GITPICK_VAULT_TESTS Sources/{Models,HTTPSVault,TokenGuide}.swift Tests/HTTPSVaultTests.swift -o .build/HTTPSVaultTests
.build/HTTPSVaultTests
Tests/build-managed.sh
Tests/managed-session.sh
if [[ "${GITPICK_TEST_HTTPS:-0}" = 1 ]]; then
    /usr/bin/python3 Tests/managed-push.py "$PWD/.build/managed/bin/gitpick"
fi
