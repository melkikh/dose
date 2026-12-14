#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
mkdir -p .build/module-cache
zstd_prefix="$(./build-zstd.sh)"
swiftc -import-objc-header "$zstd_prefix/include/zstd.h" "$zstd_prefix/lib/libzstd.a" -swift-version 5 -O -parse-as-library -module-cache-path "$PWD/.build/module-cache" Sources/Core.swift Sources/ClaudeDesktop.swift Sources/Providers.swift Sources/Harnesses.swift Sources/CodexRefresh.swift Tests/CoreTests.swift -o .build/core-tests
.build/core-tests
