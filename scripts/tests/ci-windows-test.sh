#!/usr/bin/env bash
# Tests scripts/ci-windows.sh: dry-run flag/env resolution, argument
# validation, mocked UTM discovery, scp binary archive transfer, UTF-16LE
# PowerShell command encoding, and atomic per-workspace locking.
# Needs git, tar, iconv, base64; no network or UTM.
#
# Usage: scripts/tests/ci-windows-test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ci-windows.sh"
WORK="$(mktemp -d)"
HOLDER_PID=""
cleanup_test() {
    [[ -n "$HOLDER_PID" ]] && kill -9 "$HOLDER_PID" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup_test EXIT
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

decode_ssh_encoded_cmd() {
    local args="$1" b64
    b64="$(printf '%s' "$args" | sed -E 's/.*-EncodedCommand ([A-Za-z0-9+/=]+).*/\1/')"
    decode_ps_b64 "$b64"
}

field() {
    printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -n 1
}

# Set up a scratch git working tree for --source and tar-transfer tests.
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
expect_exit "leading-dash --host fails" 2 --host -oProxyCommand=evil build
expect_exit "whitespace --host fails" 2 --host "10.0.0.5 extra" build
expect_exit "leading-dash --user fails" 2 --user -oProxyCommand=evil build
expect_exit "at-sign --user fails" 2 --user alice@bob build
expect_exit "leading-dash --vm fails" 2 --vm -bad build
expect_exit "empty --vm fails" 2 --vm "" build
expect_exit "invalid port 0 fails" 2 --port 0 build
expect_exit "leading-zero port 08 fails" 2 --port 08 build
expect_exit "leading-zero port 022 fails" 2 --port 022 build
expect_exit "invalid port 70000 fails" 2 --port 70000 build
expect_exit "non-numeric port fails" 2 --port ssh build
expect_exit "bare drive root workspace fails" 2 --workspace 'C:\' build
expect_exit "double-backslash drive root workspace fails" 2 --workspace 'C:\\' build
expect_exit "triple-backslash drive root workspace fails" 2 --workspace 'C:\\\' build
expect_exit "dot-only segment workspace fails" 2 --workspace 'C:\...' build
expect_exit "trailing-dot segment workspace fails" 2 --workspace 'C:\foo.' build
expect_exit "empty segment workspace fails" 2 --workspace 'C:\a\\b' build
expect_exit "relative traversal workspace fails" 2 --workspace 'C:\mcp\..\other' build
expect_exit "unix path workspace fails" 2 --workspace '/tmp/mcp' build
expect_exit "workspace with spaces fails" 2 --workspace 'C:\my dir' build
mkdir -p "$WORK/not-a-repo"
expect_exit "non-git --source fails" 2 --source "$WORK/not-a-repo" build

rc=0
run_clean_env CI_WINDOWS_DRY_RUN=1 CI_WINDOWS_WAIT_TIMEOUT=0 "$SCRIPT" build >/dev/null 2>&1 || rc=$?
check "CI_WINDOWS_WAIT_TIMEOUT=0 fails" 2 "$rc"
rc=0
run_clean_env CI_WINDOWS_DRY_RUN=1 CI_WINDOWS_WAIT_TIMEOUT=120s "$SCRIPT" build >/dev/null 2>&1 || rc=$?
check "CI_WINDOWS_WAIT_TIMEOUT=120s fails" 2 "$rc"

# MARK: Mocked UTM, nc, scp, and SSH tests

MOCK_BIN="$WORK/bin"
MOCK_LOG="$WORK/mock-log"
mkdir -p "$MOCK_BIN" "$MOCK_LOG"

cat >"$MOCK_BIN/utmctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$MOCK_LOG/utmctl.calls"
case "\$1" in
    status)
        if [[ -f "$MOCK_LOG/utm.missing" ]]; then
            exit 1
        fi
        cat "$MOCK_LOG/vm.state"
        ;;
    start)
        printf 'started\n' >"$MOCK_LOG/vm.state"
        ;;
    stop)
        printf 'stopped\n' >"$MOCK_LOG/vm.state"
        ;;
    ip-address)
        if [[ -f "$MOCK_LOG/utm.noip" ]]; then
            exit 0
        fi
        printf 'fe80::1234\n169.254.1.2\n127.0.0.1\n192.168.64.9\n'
        ;;
esac
EOF

cat >"$MOCK_BIN/nc" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$MOCK_LOG/nc.calls"
if [[ -f "$MOCK_LOG/nc.fail" ]]; then
    exit 1
fi
exit 0
EOF

cat >"$MOCK_BIN/scp" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$MOCK_LOG/scp.args"
# Copy the source tar (second-to-last argument) so tests can inspect it.
src=""
prev=""
for arg in "\$@"; do
    src="\$prev"
    prev="\$arg"
done
cp "\$src" "$MOCK_LOG/sync.tar"
exit 0
EOF

cat >"$MOCK_BIN/ssh" <<EOF
#!/usr/bin/env bash
n=0
[[ -f "$MOCK_LOG/ssh.count" ]] && n="\$(cat "$MOCK_LOG/ssh.count")"
n=\$((n + 1))
printf '%s\n' "\$n" >"$MOCK_LOG/ssh.count"
printf '%s\n' "\$*" >"$MOCK_LOG/ssh.\$n.args"
if [[ -f "$MOCK_LOG/ssh.\$n.exit" ]]; then
    exit "\$(cat "$MOCK_LOG/ssh.\$n.exit")"
fi
exit 0
EOF
chmod +x "$MOCK_BIN/utmctl" "$MOCK_BIN/nc" "$MOCK_BIN/scp" "$MOCK_BIN/ssh"

reset_mocks() {
    rm -f "$MOCK_LOG"/utmctl.calls "$MOCK_LOG"/nc.calls "$MOCK_LOG"/scp.args \
        "$MOCK_LOG"/ssh.* "$MOCK_LOG"/sync.tar \
        "$MOCK_LOG"/utm.missing "$MOCK_LOG"/utm.noip "$MOCK_LOG"/nc.fail
    printf 'stopped\n' >"$MOCK_LOG/vm.state"
}

# 1. Stopped UTM VM -> auto-start, IPv4 discovery, scp tar transfer, --clean,
#    ASCII + Unicode single-quote escaping in -- <command>.
reset_mocks
rc=0
curly_arg="OAuth's $(printf '\xe2\x80\x99')Test"
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --user dev --workspace 'C:\mcp-ci\test' --clean \
    -- swift test --filter "$curly_arg" >/dev/null 2>&1 || rc=$?
check "mocked UTM run succeeds" 0 "$rc"
check_contains "utmctl started stopped VM" "start mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"
check "nc probed resolved IPv4 and port 22" "-z -w 2 192.168.64.9 22" "$(cat "$MOCK_LOG/nc.calls")"
check "ssh called twice (sync + run)" "2" "$(cat "$MOCK_LOG/ssh.count")"

scp_args="$(cat "$MOCK_LOG/scp.args")"
check_contains "scp uses private ControlPath under /tmp/mcp-ci-win." "ControlPath=/tmp/mcp-ci-win." "$scp_args"
check_contains "scp uses -- before source and dest" " -- " "$scp_args"
check_contains "scp targets dev@192.168.64.9:.mcp-ci-src-" "dev@192.168.64.9:.mcp-ci-src-" "$scp_args"

tar_list="$(tar -tf "$MOCK_LOG/sync.tar" | sed 's|^\./||' | sort | tr '\n' ' ')"
check_contains "sync tar includes tracked file" "Package.swift" "$tar_list"
check_contains "sync tar includes untracked file" "untracked.txt" "$tar_list"
check_not_contains "sync tar excludes gitignored file" "ignored.log" "$tar_list"
check_not_contains "sync tar excludes unstaged deleted file" "deleted.txt" "$tar_list"

sync_args="$(cat "$MOCK_LOG/ssh.1.args")"
check_contains "sync ssh passes -- before target" " -- dev@192.168.64.9 " "$sync_args"
sync_ps="$(decode_ssh_encoded_cmd "$sync_args")"
check_contains "sync script checks workspace marker" ".mcp-ci-workspace" "$sync_ps"
check_contains "sync script verifies powershell process identity before taskkill" "ProcessName -eq 'powershell'" "$sync_ps"
check_contains "sync script guards StartTime access before taskkill" '$start = $proc.StartTime' "$sync_ps"
check_contains "sync script compares guarded StartTime before taskkill" '$start.ToFileTimeUtc() -eq $oldStart' "$sync_ps"
check_contains "sync script removes .build via Test-Path on --clean" 'if (Test-Path -LiteralPath $buildDir)' "$sync_ps"
check_not_contains "sync script --clean does not silence Remove-Item errors" 'Remove-Item -LiteralPath $buildDir -Recurse -Force -ErrorAction SilentlyContinue' "$sync_ps"
check_contains "sync script preserves .build and marker during sweep" '$_.Name -ne' "$sync_ps"
check_contains "sync script extracts uploaded tar file with System32 tar.exe" '& $tarExe -C $ws -xf $tmpTar' "$sync_ps"
check_not_contains "sync script does not read binary tar from stdin" '-xf -' "$sync_ps"
check_contains "sync script cleans up temp tar in finally" 'finally {' "$sync_ps"

run_args="$(cat "$MOCK_LOG/ssh.2.args")"
check_contains "run ssh passes -- before target" " -- dev@192.168.64.9 " "$run_args"
run_ps="$(decode_ssh_encoded_cmd "$run_args")"
check_contains "run script sets location to workspace" '$ws = '\''C:\mcp-ci\test'\''' "$run_ps"
check_contains "run script writes remote pid and StartTime" 'StartTime.ToFileTimeUtc()' "$run_ps"
expected_quoted="'OAuth''s $(printf '\xe2\x80\x99\xe2\x80\x99')Test'"
check_contains "run script escapes ASCII and Unicode single quotes" "$expected_quoted" "$run_ps"
check_contains "run script propagates exit code" 'exit $rc' "$run_ps"

# 2. Non---clean build-test with custom --port 2222 against already-started UTM VM.
reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --port 2222 --workspace 'C:\mcp-ci\inc' build-test >/dev/null 2>&1 || rc=$?
check "non-clean build-test on started VM succeeds" 0 "$rc"
check_not_contains "started VM does not call utmctl start" "start mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"
check "nc probes custom port 2222" "-z -w 2 192.168.64.9 2222" "$(cat "$MOCK_LOG/nc.calls")"
check_contains "scp passes -P 2222" "-P 2222" "$(cat "$MOCK_LOG/scp.args")"
check_contains "ssh passes -p 2222" "-p 2222" "$(cat "$MOCK_LOG/ssh.1.args")"

inc_sync_ps="$(decode_ssh_encoded_cmd "$(cat "$MOCK_LOG/ssh.1.args")")"
check_not_contains "non-clean sync does not remove .build" '$buildDir' "$inc_sync_ps"

bt_run_ps="$(decode_ssh_encoded_cmd "$(cat "$MOCK_LOG/ssh.2.args")")"
check_contains "build-test invokes swift build" '& swift build' "$bt_run_ps"
check_contains "build-test gates swift test on swift build exit code" 'if ($rc -eq 0)' "$bt_run_ps"
check_contains "build-test invokes swift test" '& swift test' "$bt_run_ps"

# 3. Remote exit code propagation on --host (no utmctl calls).
reset_mocks
printf '42\n' >"$MOCK_LOG/ssh.2.exit"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "remote non-zero exit status is propagated" 42 "$rc"
check "utmctl is not called when --host is given" "0" "$( [[ -f "$MOCK_LOG/utmctl.calls" ]] && echo 1 || echo 0 )"

# 4. Sync failure aborts before second ssh call.
reset_mocks
printf '7\n' >"$MOCK_LOG/ssh.1.exit"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "sync failure propagates non-zero exit code" 7 "$rc"
check "sync failure aborts before running command" "1" "$(cat "$MOCK_LOG/ssh.count")"

# 5. --shell uses ssh -t, --, and -NoExit.
reset_mocks
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@10.0.0.9 --source "$REPO" --workspace 'C:\mcp-ci\test' --shell >/dev/null 2>&1 || rc=$?
check "--shell exits cleanly" 0 "$rc"
shell_args="$(cat "$MOCK_LOG/ssh.2.args")"
check_contains "--shell passes -t to ssh" "-t " "$shell_args"
check_contains "--shell passes -- before target" " -- dev@10.0.0.9 " "$shell_args"
check_contains "--shell passes -NoExit to powershell" "-NoExit" "$shell_args"

# 6. UTM transitional states and error paths.
reset_mocks
printf 'starting\n' >"$MOCK_LOG/vm.state"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "transitional starting VM succeeds without calling start" 0 "$rc"
check_not_contains "starting VM does not call utmctl start" "start mcp-windows" "$(cat "$MOCK_LOG/utmctl.calls")"

reset_mocks
printf 'stopping\n' >"$MOCK_LOG/vm.state"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "transitional stopping VM fails cleanly" 2 "$rc"

reset_mocks
: >"$MOCK_LOG/utm.missing"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "unknown UTM VM fails cleanly on build" 2 "$rc"

rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" --stop-vm >/dev/null 2>&1 || rc=$?
check "unknown UTM VM fails cleanly on --stop-vm" 2 "$rc"

reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
: >"$MOCK_LOG/utm.noip"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" CI_WINDOWS_WAIT_TIMEOUT=1 "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "IP discovery timeout fails cleanly" 2 "$rc"

reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
: >"$MOCK_LOG/nc.fail"
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" CI_WINDOWS_WAIT_TIMEOUT=1 "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\test' build >/dev/null 2>&1 || rc=$?
check "SSH readiness timeout fails cleanly" 2 "$rc"

# 7. --stop-vm stops running VM and no-ops when already stopped or stopping.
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

# 8. Kernel flock per-workspace locking: normalized lock key collides across
#    UTM and --host (with case-folded workspace), and SIGKILL releases the lock.
sha256_short() {
    if command -v shasum >/dev/null 2>&1; then
        printf '%s' "$1" | shasum -a 256 | cut -c1-8
    else
        printf '%s' "$1" | sha256sum | cut -c1-8
    fi
}
LOCK_KEY="$(sha256_short '192.168.64.9:22|c:\mcp-ci\locktest')"
LOCKS_DIR="$WORK/cache/mcp-swift-sdk-ci/windows/locks"
LOCK_PATH="$LOCKS_DIR/$LOCK_KEY.lock"

reset_mocks
printf 'started\n' >"$MOCK_LOG/vm.state"
mkdir -p "$LOCKS_DIR"
LOCK_READY="$WORK/lock.ready"
rm -f "$LOCK_READY"
perl -MFcntl=:flock -e '
    open(my $fh, "+>>", $ARGV[0]) or die $!;
    flock($fh, LOCK_EX | LOCK_NB) or die "flock failed";
    seek($fh, 0, 0); truncate($fh, 0);
    print $fh "$$\n";
    select((select($fh), $| = 1)[0]);
    open(my $r, ">", $ARGV[1]) or die $!;
    close($r);
    sleep 60;
' "$LOCK_PATH" "$LOCK_READY" &
HOLDER_PID=$!
lock_deadline=$((SECONDS + 10))
while [[ ! -f "$LOCK_READY" ]]; do
    if ! kill -0 "$HOLDER_PID" 2>/dev/null || [[ $SECONDS -ge $lock_deadline ]]; then
        echo "FAIL lock holder did not become ready"
        exit 1
    fi
    sleep 0.05
done

rc=0
err_out="$(run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@192.168.64.9 --port 22 --source "$REPO" --workspace 'C:\MCP-CI\LOCKTEST' build 2>&1)" || rc=$?
check "live flock rejects --host run with normalized lock key" 2 "$rc"
check_contains "live lock error names holder pid" "is busy (run $HOLDER_PID)" "$err_out"

rc=0
err_out="$(run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --source "$REPO" --workspace 'C:\mcp-ci\locktest' build 2>&1)" || rc=$?
check "live flock also rejects UTM run against same resolved IP and workspace" 2 "$rc"
check_contains "UTM lock error names holder pid" "is busy (run $HOLDER_PID)" "$err_out"

# SIGKILL the holder: kernel automatically releases flock without stale lock state.
kill -9 "$HOLDER_PID" 2>/dev/null || true
wait "$HOLDER_PID" 2>/dev/null || true
HOLDER_PID=""
reset_mocks
rc=0
run_clean_env PATH="$MOCK_BIN:$PATH" "$SCRIPT" \
    --host dev@192.168.64.9 --source "$REPO" --workspace 'C:\mcp-ci\locktest' build >/dev/null 2>&1 || rc=$?
check "SIGKILL releases kernel flock so next run succeeds" 0 "$rc"

exit "$FAILED"
