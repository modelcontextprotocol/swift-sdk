#!/usr/bin/env bash
# Typechecks every Swift code listing under Sources/MCP/MCP.docc/Resources/
# against the built MCP (and SwiftNIO) modules without adding tutorial targets
# to Package.swift.
#
# Usage: bash scripts/verify-tutorials.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

RES="$ROOT/Sources/MCP/MCP.docc/Resources"

# Ensure MCP and the SwiftNIO dependencies used by http-server-main.swift are built.
swift build --target MCP --target HTTPServerExample >/dev/null
BIN="$(swift build --show-bin-path)"

FLAGS=(-typecheck -swift-version 6 -I "$BIN")
if [[ -d "$BIN/Modules" ]]; then
    FLAGS+=(-I "$BIN/Modules")
fi

# Include C modulemaps from SwiftPM checkouts and generated build directories
# (e.g. CYaml, CSystem, CNIO*) so swiftc resolves transitive C modules on both
# macOS (Swift Build / Xcode) and Linux (SwiftPM classic build).
SEEN_MODULES=()
add_modulemap() {
    local map="$1"
    local key parent
    key="$(basename "$map" .modulemap)"
    if [[ "$key" == "module" ]]; then
        parent="$(basename "$(dirname "$map")")"
        if [[ "$parent" == "include" ]]; then
            key="$(basename "$(dirname "$(dirname "$map")")")"
        else
            key="${parent%.build}"
        fi
    fi
    local existing
    for existing in "${SEEN_MODULES[@]+"${SEEN_MODULES[@]}"}"; do
        [[ "$existing" == "$key" ]] && return 0
    done
    SEEN_MODULES+=("$key")
    FLAGS+=(-I "$(dirname "$map")" -Xcc "-fmodule-map-file=$map")
}

while IFS= read -r map; do
    add_modulemap "$map"
done < <(
    find "$BIN" -maxdepth 2 -path "$BIN/CNIO*.build/module.modulemap" 2>/dev/null | sort
    find "$ROOT/.build" \
        \( -path '*/checkouts/*' -name 'module.modulemap' ! -path '*/Benchmarks/*' \) \
        -o \( -path '*/GeneratedModuleMaps/CNIO*.modulemap' \) \
        | sort
)

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# http-server-main.swift refers readers to Examples/http-server/main.swift for HTTPHandler.
cat > "$TMP_DIR/HTTPHandlerStub.swift" <<'EOF'
@preconcurrency import NIOCore
@preconcurrency import NIOHTTP1

final class HTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    init(router: Router) {}
}
EOF

# Top-level statements in multi-file Swift modules must live in a file named main.swift.
ln -s "$RES/http-server-main.swift" "$TMP_DIR/main.swift"

CHECKED_FILE="$TMP_DIR/checked.txt"
: > "$CHECKED_FILE"

check_group() {
    local label="$1"
    shift
    local paths=()
    local f
    for f in "$@"; do
        if [[ "$f" == /* ]]; then
            paths+=("$f")
        else
            paths+=("$RES/$f")
            echo "$f" >> "$CHECKED_FILE"
        fi
    done
    echo "  [typecheck] $label"
    swiftc "${FLAGS[@]}" "${paths[@]}"
}

# 1. Write Your First Tool
check_group "tool-server-01" tool-server-01.swift
check_group "tool-server-02" tool-server-02.swift
check_group "tool-test-01" tool-test-01.swift

# 2. Stdio Server & Client
check_group "stdio-server-01" stdio-server-01.swift
check_group "stdio-server-02" stdio-server-02.swift
check_group "stdio-client-01" stdio-client-01.swift
check_group "stdio-client-02" stdio-client-02.swift
check_group "stdio-client-03" stdio-client-03.swift

# 3. HTTP Server, Prompts & Skills
check_group "http-server-01" http-server-01.swift
check_group "http-server-02" http-server-02.swift
check_group "http-server-03" http-server-03.swift
check_group "http-router-01" http-server-03.swift http-router-01.swift
check_group "http-router-02" http-server-03.swift http-router-02.swift
check_group "http-server-main" http-server-03.swift http-router-02.swift "$TMP_DIR/HTTPHandlerStub.swift" "$TMP_DIR/main.swift"
echo "http-server-main.swift" >> "$CHECKED_FILE"
check_group "http-client-01" http-client-01.swift
check_group "http-client-02" http-client-02.swift
check_group "http-client-03" http-client-03.swift

# 4. Foundation Models Integration
check_group "fm-models-01" fm-models-01.swift
check_group "fm-tools-01" fm-models-01.swift fm-tools-01.swift
check_group "fm-server-01" fm-models-01.swift fm-tools-01.swift fm-server-01.swift
check_group "fm-server-02" fm-models-01.swift fm-tools-01.swift fm-server-01.swift fm-server-02.swift
check_group "fm-client-01" fm-models-01.swift fm-tools-01.swift fm-server-01.swift fm-client-01.swift

# 5. MCP Apps
check_group "apps-server-01" apps-server-01.swift
check_group "apps-server-02" apps-server-02.swift
check_group "apps-client-01" apps-server-02.swift apps-client-01.swift
check_group "apps-client-02" apps-server-02.swift apps-client-02.swift

# 6. Long-Running Tasks
check_group "tasks-server-01" tasks-server-01.swift
check_group "tasks-server-02" tasks-server-02.swift
check_group "tasks-client-01" tasks-server-02.swift tasks-client-01.swift
check_group "tasks-client-02" tasks-server-02.swift tasks-client-02.swift

# 7. Live Resources & Subscriptions
check_group "resources-server-01" resources-server-01.swift
check_group "resources-server-02" resources-server-02.swift
check_group "resources-client-01" resources-server-02.swift resources-client-01.swift
check_group "resources-client-02" resources-server-02.swift resources-client-02.swift

# 8. XPC Server & Client
check_group "xpc-server-01" xpc-server-01.swift
check_group "xpc-server-02" xpc-server-01.swift xpc-server-02.swift
check_group "xpc-client-01" xpc-server-01.swift xpc-client-01.swift
check_group "xpc-client-02" xpc-client-02.swift
check_group "xpc-service-01" xpc-server-01.swift xpc-service-01.swift

# Ensure every *.swift listing in Sources/MCP/MCP.docc/Resources/ was checked.
missing=0
while IFS= read -r path; do
    name="$(basename "$path")"
    if ! grep -Fxq "$name" "$CHECKED_FILE"; then
        echo "verify-tutorials.sh: unchecked tutorial Swift listing: $name" >&2
        missing=1
    fi
done < <(find "$RES" -maxdepth 1 -name '*.swift' | sort)

if [[ "$missing" -ne 0 ]]; then
    exit 1
fi

count="$(sort -u "$CHECKED_FILE" | wc -l | tr -d ' ')"
echo "All $count tutorial Swift listings typechecked cleanly."
