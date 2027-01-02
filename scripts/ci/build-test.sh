#!/usr/bin/env bash
# CI job: build the package, run the unit tests, and run the hello example
# over stdio. Arguments go to `swift test` (CI may pass --xunit-output).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

ci_step "swift --version"
swift --version
ci_step "swift build"
swift build -v
ci_step "swift test $*"
swift test "$@"
ci_step "HelloClient -> HelloServer (stdio)"
BIN="$(swift build --show-bin-path)"
"$BIN/HelloClient" "$BIN/HelloServer"
ci_step "MCPAppsExample (in-process)"
"$BIN/MCPAppsExample"
ci_step "TasksExample (in-process)"
"$BIN/TasksExample"
ci_step "ResourcesExample (in-process)"
"$BIN/ResourcesExample"
ci_step "swift build --disable-default-traits (server and test products)"
swift build --disable-default-traits --target MCP
swift build --disable-default-traits --product HelloServer
swift build --disable-default-traits --product HTTPServerExample
swift build --disable-default-traits --product mcp-everything-server
swift build --disable-default-traits --product mcp-swift-sdkPackageTests
ci_step "swift test --skip-build --disable-default-traits"
swift test --skip-build --disable-default-traits
if [[ "$(uname -s)" == Linux ]]; then
    ci_step "Linux ldd check (no FoundationNetworking or libcurl with --disable-default-traits)"
    NO_HTTP_BIN="$(swift build --disable-default-traits --show-bin-path)"
    for binary in HelloServer HTTPServerExample mcp-everything-server; do
        echo "ldd $NO_HTTP_BIN/$binary"
        LDD_OUTPUT="$(ldd "$NO_HTTP_BIN/$binary")"
        printf '%s\n' "$LDD_OUTPUT"
        if grep -qiE 'FoundationNetworking|libcurl' <<< "$LDD_OUTPUT"; then
            echo "error: $binary unexpectedly links FoundationNetworking or libcurl when HTTPClient is disabled" >&2
            exit 1
        fi
    done
fi
