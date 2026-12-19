#!/usr/bin/env bash
# Tests scripts/ci-windows.sh: dry-run flag/env resolution, argument
# validation, mocked UTM discovery, UTF-16LE PowerShell command encoding,
# incremental tar streaming, and per-workspace locking.
# Needs git, tar, iconv, base64; no network or UTM.
#
# Usage: scripts/tests/ci-windows-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ci-windows.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0

check() {
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "ok   $name"
    else
        echo "FAIL $name: expected '$expected', got '$actual'"
        FAILED=1
    fi
}

check_contains() {
    local name="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "ok   $name"
    else
        echo "FAIL $name: expected output to contain '$needle', got: $haystack"
        FAILED=1
    fi
}

check_not_contains() {
    local name="$1" needle="$2" haystack="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "ok   $name"
    else
        echo "FAIL $name: expected output NOT to contain '$needle', got: $haystack"
        FAILED=1
    fi
}

run_clean_env() {
    env -u CI_WINDOWS_VM -u CI_WINDOWS_HOST -u CI_WINDOWS_USER \
        -u CI_WINDOWS_PORT -u CI_WINDOWS_DRY_RUN -u CI_WINDOWS_WAIT_TIMEOUT \
        XDG_CACHE_HOME="$WORK/cache" "$@"
}

decode_ps_b64() {
    # Portable base64 decode on macOS (-D) and GNU coreutils (-d).
    if printf 'aA==' | base64 -d >/dev/null 2>&1; then
        printf '%s' "$1" | base64 -d | iconv -f UTF-16LE -t UTF-8
    else
        printf '%s' "$1" | base64 -D | iconv -f UTF-16LE -t UTF-8
    fi
}

field() {
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1
}

# Set up a scratch git working tree for --source and tar-streaming tests.
REPO="$WORK/wt-sample"
mkdir -p "$REPO"
g() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
        GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com \
        GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com \
        git -C "$REPO" "$@"
}
g init --quiet --initial-branch=main
printf 'ignored.log\n' >"$REPO/.gitignore"
printf '// Package\n' >"$REPO/Package.swift"
printf 'to be deleted\n' >"$REPO/deleted.txt"
g add .gitignore Package.swift deleted.txt
g commit --quiet -m "initial"
printf 'untracked file\n' >"$REPO/untracked.txt"
printf 'should be ignored\n' >"$REPO/ignored.log"
rm "$REPO/deleted.txt"
REPO_REAL="$(git -C "$REPO" rev-parse --show-toplevel)"

# MARK: Dry-run tests

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" build)"
check "dry-run build target" "utm:mcp-windows" "$(field "$out" target)"
check "dry-run build port" "default" "$(field "$out" port)"
check "dry-run build mode" "build" "$(field "$out" mode)"
check "dry-run build command" "swift build --target MCP" "$(field "$out" command)"
check "dry-run build clean" "0" "$(field "$out" clean)"
check_contains "dry-run build workspace prefix" 'C:\mcp-ci\' "$(field "$out" workspace)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" build-test)"
check "dry-run build-test mode" "build-test" "$(field "$out" mode)"
check "dry-run build-test command" "swift build && swift test" "$(field "$out" command)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" -- swift test --filter OAuthURLValidatorTests)"
check "dry-run -- command mode" "command" "$(field "$out" mode)"
check "dry-run -- command display" "swift test --filter OAuthURLValidatorTests" "$(field "$out" command)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" --shell)"
check "dry-run --shell mode" "shell" "$(field "$out" mode)"
check "dry-run --shell command" "powershell.exe" "$(field "$out" command)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" --host win@10.0.0.5 --port 2222 --workspace 'C:\w\mcp\' --clean build)"
check "dry-run --host user@host" "win@10.0.0.5" "$(field "$out" target)"
check "dry-run --port" "2222" "$(field "$out" port)"
check "dry-run --workspace trims trailing backslash" 'C:\w\mcp' "$(field "$out" workspace)"
check "dry-run --clean" "1" "$(field "$out" clean)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" --host 10.0.0.5 --user dev build)"
check "dry-run --host + --user" "dev@10.0.0.5" "$(field "$out" target)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" --source "$REPO" --vm win-arm64 build)"
check "dry-run --vm" "utm:win-arm64" "$(field "$out" target)"
check "dry-run --source resolves toplevel" "$REPO_REAL" "$(field "$out" source)"
check_contains "dry-run --source workspace includes basename" 'C:\mcp-ci\wt-sample-' "$(field "$out" workspace)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 CI_WINDOWS_HOST=win-box CI_WINDOWS_USER=alice CI_WINDOWS_PORT=2200 "$SCRIPT" build)"
check "dry-run env host+user" "alice@win-box" "$(field "$out" target)"
check "dry-run env port" "2200" "$(field "$out" port)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 CI_WINDOWS_USER=alice "$SCRIPT" --host bob@win-box build)"
check "dry-run --host user@ overrides env CI_WINDOWS_USER" "bob@win-box" "$(field "$out" target)"

out="$(run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" --vm win-arm64 --stop-vm)"
check "dry-run --stop-vm action" "stop-vm" "$(field "$out" action)"
check "dry-run --stop-vm vm" "win-arm64" "$(field "$out" vm)"

# MARK: Validation error tests

expect_exit() {
    local name="$1" expected="$2"
    shift 2
    local rc=0
    run_clean_env CI_WINDOWS_DRY_RUN=1 "$SCRIPT" "$@" >/dev/null 2>&1 || rc=$?
    check "$name" "$expected" "$rc"
}

expect_exit "no arguments fails" 2
expect_exit "unknown command fails" 2 bogus
expect_exit "build with extra args fails" 2 build extra
expect_exit "--shell with -- command fails" 2 --shell -- echo hi
expect_exit "--stop-vm with build fails" 2 --stop-vm build
expect_exit "--user with user@host fails" 2 --host bob@10.0.0.5 --user alice build
expect_exit "invalid port 0 fails" 2 --port 0 build
expect_exit "invalid port 70000 fails" 2 --port 70000 build
expect_exit "non-numeric port fails" 2 --port ssh build
expect_exit "bare drive root workspace fails" 2 --workspace 'C:\' build
expect_exit "relative traversal workspace fails" 2 --workspace 'C:\mcp\..\other' build
expect_exit "unix path workspace fails" 2 --workspace '/tmp/mcp' build
expect_exit "workspace with spaces fails" 2 --workspace 'C:\my dir' build
mkdir -p "$WORK/not-a-repo"
expect_exit "non-git --source fails" 2 --source "$WORK/not-a-repo" build

# MARK: Mocked UTM, nc, and SSH tests

MOCK_BIN="$WORK/bin"
MOCK_LOG="$WORK/mock-log"
mkdir -p "$MOCK_BIN" "$MOCK_LOG"

cat >"$MOCK_BIN/utmctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$MOCK_LOG/utmctl.calls"
case "\$1" in
    status)
        cat "$MOCK_LOG/vm.state"
        ;;
    start)
        printf 'started\n' >"$MOCK_LOG/vm.state"
        ;;
    stop)
        printf 'stopped\n' >"$MOCK_LOG/vm.state"
        ;;
    ip-address)
        printf 'fe80::1234\n169.254.1.2\n127.0.0.1\n192.168.64.9\n'
        ;;
esac
EOF

cat >"$MOCK_BIN/nc" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$MOCK_LOG/nc.calls"
exit 0
EOF

cat >"$MOCK_BIN/ssh" <<EOF
#!/usr/bin/env bash
n=0
[[ -f "$MOCK_LOG/ssh.count" ]] && n="\$(cat "$MOCK_LOG/ssh.count")"
n=\$((n + 1))
printf '%s\n' "\$n" >"$MOCK_LOG/ssh.count"
printf '%s\n' "\$*" >"$MOCK_LOG/ssh.\$n.args"
if [[ \$n -eq 1 ]]; then
    cat >"$MOCK_LOG/sync.tar"
fi
if [[ -f "$MOCK_LOG/ssh.exit" && \$n -eq 2 ]]; then
    exit "\$(cat "$MOCK_LOG/ssh.exit")"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/utmctl" "$MOCK_BIN/nc" "$MOCK_BIN/ssh"

reset_mocks() {
    rm -f "$MOCK_LOG"/utmctl.calls "$MOCK_LOG"/nc.calls "$MOCK_LOG"/ssh.* "$MOCK_LOG"/sync.tar
    printf 'stopped\n' >"$MOCK_LOG/vm.state"
}

# 1. Stopped UTM VM -> auto-start, IPv4 discovery, tar sync, custom command with single quote.
reset_mocks
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --user dev --workspace 'C:\mcp-ci\test' --clean \
    -- swift test --filter "OAuth's Test" >/dev/null 2>&1 || rc=$?
check "mocked UTM run succeeds" 0 "$rc"
check_contains "utmctl started stopped VM" "start mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"
check "nc probed resolved IPv4 and port 22" "-z -w 2 192.168.64.9 22" "$(cat "$MOCK_LOG/nc.calls")"
check "ssh called twice (sync + run)" "2" "$(cat "$MOCK_LOG/ssh.count")"

tar_list="$(tar -tf "$MOCK_LOG/sync.tar" | sed 's|^\./||' | sort | tr '\n' ' ')"
check_contains "sync tar includes tracked file" "Package.swift" "$tar_list"
check_contains "sync tar includes untracked file" "untracked.txt" "$tar_list"
check_not_contains "sync tar excludes gitignored file" "ignored.log" "$tar_list"
check_not_contains "sync tar excludes unstaged deleted file" "deleted.txt" "$tar_list"

sync_args="$(cat "$MOCK_LOG/ssh.1.args")"
check_contains "sync ssh targets dev@192.168.64.9" "dev@192.168.64.9" "$sync_args"
sync_b64="$(printf '%s' "$sync_args" | sed -E 's/.*-EncodedCommand ([A-Za-z0-9+/=]+).*/\1/')"
sync_ps="$(decode_ps_b64 "$sync_b64")"
check_contains "sync script removes .build on --clean" "Join-Path \$ws '.build'" "$sync_ps"
check_contains "sync script preserves .build during sweep" '$_.Name -ne' "$sync_ps"
check_contains "sync script uses built-in System32 tar.exe" 'System32\tar.exe' "$sync_ps"

run_args="$(cat "$MOCK_LOG/ssh.2.args")"
run_b64="$(printf '%s' "$run_args" | sed -E 's/.*-EncodedCommand ([A-Za-z0-9+/=]+).*/\1/')"
run_ps="$(decode_ps_b64 "$run_b64")"
check_contains "run script sets location to workspace" "Set-Location -LiteralPath 'C:\mcp-ci\test'" "$run_ps"
check_contains "run script escapes single quote in arg" "'OAuth''s Test'" "$run_ps"
check_contains "run script propagates LASTEXITCODE" 'exit $LASTEXITCODE' "$run_ps"

# 2. Exit code propagation from remote command.
reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
printf '42\n' >"$MOCK_LOG/ssh.exit"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "remote non-zero exit status is propagated" 42 "$rc"
check "utmctl is not called when --host is given" "0" "$( [[ -f "$MOCK_LOG/utmctl.calls" ]] && echo 1 || echo 0 )"

# 3. --shell uses ssh -t and -NoExit.
reset_mocks
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\test' --shell >/dev/null 2>&1 || rc=$?
check "--shell exits cleanly" 0 "$rc"
shell_args="$(cat "$MOCK_LOG/ssh.2.args")"
check_contains "--shell passes -t to ssh" "-t " "$shell_args"
check_contains "--shell passes -NoExit to powershell" "-NoExit" "$shell_args"

# 4. --stop-vm stops running VM and no-ops when already stopped.
reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" --stop-vm >/dev/null 2>&1 || rc=$?
check "--stop-vm succeeds on running VM" 0 "$rc"
check_contains "--stop-vm calls utmctl stop" "stop mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"
check "VM state is now stopped" "stopped" "$(cat "$MOCK_LOG/vm.state")"

rm -f "$MOCK_LOG/utmctl.calls"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" --stop-vm >/dev/null 2>&1 || rc=$?
check "--stop-vm succeeds on already-stopped VM" 0 "$rc"
check_not_contains "--stop-vm skips stop when already stopped" "stop mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"

# 5. Per-workspace locking: live holder blocks; stale PID is reclaimed.
sha256_short() {
    if command -v shasum >/dev/null 2>&1; then
        printf '%s' "$1" | shasum -a 256 | cut -c1-8
    else
        printf '%s' "$1" | sha256sum | cut -c1-8
    fi
}
LOCK_KEY="$(sha256_short 'host:dev@10.0.0.9|C:\mcp-ci\locktest')"
LOCK_DIR="$WORK/cache/mcp-swift-sdk-ci/windows/locks/$LOCK_KEY"

reset_mocks
mkdir -p "$LOCK_DIR"
printf '%s\n' "$$" >"$LOCK_DIR/pid"
rc=0
err_out="$(run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\locktest' build 2>&1)" || rc=$?
check "live lock rejects concurrent run" 2 "$rc"
check_contains "live lock error mentions busy" "is busy" "$err_out"
check "live lock directory preserved" "1" "$( [[ -d "$LOCK_DIR" ]] && echo 1 || echo 0 )"

# Stale lock (PID of an already-exited subshell).
(exit 0) &
dead_pid=$!
wait "$dead_pid"
printf '%s\n' "$dead_pid" >"$LOCK_DIR/pid"
reset_mocks
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\locktest' build >/dev/null 2>&1 || rc=$?
check "stale lock is reclaimed and run succeeds" 0 "$rc"
check "lock directory cleaned up on exit" "0" "$( [[ -d "$LOCK_DIR" ]] && echo 1 || echo 0 )"

exit "$FAILED"
