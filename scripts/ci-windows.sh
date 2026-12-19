#!/usr/bin/env bash
# Runs builds, tests, or commands on a Windows 11 ARM64 UTM VM (or any
# SSH-reachable Windows host) from this Mac.
#
# Usage: scripts/ci-windows.sh [options] build
#        scripts/ci-windows.sh [options] build-test
#        scripts/ci-windows.sh [options] -- <command> [args...]
#        scripts/ci-windows.sh [options] --shell
#        scripts/ci-windows.sh [--vm <name>] --stop-vm
#
#   build             Runs `swift build --target MCP` in the workspace.
#   build-test        Runs `swift build` and `swift test` in the workspace.
#   -- <command>      Any command, run in the workspace, e.g.
#                     `-- swift test --filter OAuthURLValidatorTests`.
#   --shell           Syncs the tree and opens an interactive PowerShell
#                     session in the workspace.
#   --stop-vm         Gracefully stops the UTM VM via `utmctl stop`.
#
#   --vm <name>       UTM VM name (default: $CI_WINDOWS_VM, else mcp-windows).
#   --host <[u@]host> Bypass UTM discovery and connect to an SSH host, IP, or
#                     ~/.ssh/config alias (default: $CI_WINDOWS_HOST).
#   --user <name>     SSH username (default: $CI_WINDOWS_USER).
#   --port <n>        SSH port (default: $CI_WINDOWS_PORT, else SSH default).
#   --workspace <dir> Windows workspace path (default: C:\mcp-ci\<key>, kept
#                     short to avoid Windows path length limits).
#   --source <dir>    Run against another git working tree, e.g. a worktree of
#                     another branch (default: this repository).
#   --clean           Delete <workspace>\.build before syncing and running.
#
# Each run packs tracked files and non-ignored untracked files from --source,
# transfers the archive over SSH via scp, and extracts it with Windows built-in
# tar.exe, replacing earlier workspace files while keeping <workspace>\.build
# intact for incremental SwiftPM builds.
#
# Only one run at a time is allowed per target and workspace (concurrent runs
# fail immediately); locks live under ~/Library/Caches/mcp-swift-sdk-ci/windows/
# (or $XDG_CACHE_HOME).
#
# Environment: CI_WINDOWS_VM, CI_WINDOWS_HOST, CI_WINDOWS_USER, CI_WINDOWS_PORT,
# CI_WINDOWS_WAIT_TIMEOUT (seconds to wait for VM IP/SSH, default: 120),
# CI_WINDOWS_DRY_RUN=1 (print resolved target, workspace, and command without
# connecting).
#
# Needs: UTM (`brew install --cask utm`) with a Windows VM provisioned by
# scripts/ci/deps-windows.ps1, or an SSH-reachable Windows host (--host).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT"
VM="${CI_WINDOWS_VM:-mcp-windows}"
HOST="${CI_WINDOWS_HOST:-}"
SSH_USER="${CI_WINDOWS_USER:-}"
USER_EXPLICIT=0
PORT="${CI_WINDOWS_PORT:-}"
WORKSPACE=""
CLEAN=0
SHELL_MODE=0
COMMAND_MODE=0
STOP_VM=0
WAIT_TIMEOUT="${CI_WINDOWS_WAIT_TIMEOUT:-120}"

info() { printf '\033[0;32m[ci-windows]\033[0m %s\n' "$*"; }
die() { printf '\033[0;31m[ci-windows]\033[0m %s\n' "$*" >&2; exit 2; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --vm | --host | --user | --port | --workspace | --source)
            [[ $# -ge 2 ]] || die "$1 needs a value (see --help)" ;;
    esac
    case "$1" in
        --vm) VM="$2"; shift 2 ;;
        --host) HOST="$2"; shift 2 ;;
        --user) SSH_USER="$2"; USER_EXPLICIT=1; shift 2 ;;
        --port) PORT="$2"; shift 2 ;;
        --workspace) WORKSPACE="$2"; shift 2 ;;
        --source) SOURCE="$2"; shift 2 ;;
        --clean) CLEAN=1; shift ;;
        --shell) SHELL_MODE=1; shift ;;
        --stop-vm) STOP_VM=1; shift ;;
        --) COMMAND_MODE=1; shift; break ;;
        -h | --help) usage; exit 0 ;;
        -*) die "unknown option $1 (see --help)" ;;
        *) break ;;
    esac
done

[[ "$WAIT_TIMEOUT" =~ ^[1-9][0-9]*$ ]] ||
    die "invalid CI_WINDOWS_WAIT_TIMEOUT '$WAIT_TIMEOUT' (expected positive integer seconds)"

if [[ -n "$PORT" ]]; then
    [[ "$PORT" =~ ^[1-9][0-9]*$ && "$PORT" -le 65535 ]] ||
        die "invalid --port $PORT (expected 1-65535)"
fi

[[ -n "$VM" && "$VM" != -* ]] ||
    die "invalid --vm '$VM' (must be non-empty and not start with '-')"

if [[ -n "$HOST" ]]; then
    [[ "$HOST" != -* && ! "$HOST" =~ [[:space:]] ]] ||
        die "invalid --host '$HOST' (must not start with '-' or contain whitespace)"
    if [[ "$HOST" == *@* ]]; then
        if [[ $USER_EXPLICIT -eq 1 ]]; then
            die "--user cannot be combined with a user@host value in --host ($HOST)"
        fi
        host_user="${HOST%%@*}"
        host_part="${HOST#*@}"
        [[ -n "$host_user" && "$host_user" != -* && -n "$host_part" && "$host_part" != -* && "$host_part" != *@* ]] ||
            die "invalid --host '$HOST' (expected [user@]host)"
        SSH_USER=""
    fi
fi

if [[ -n "$SSH_USER" ]]; then
    [[ "$SSH_USER" != -* && "$SSH_USER" != *@* && ! "$SSH_USER" =~ [[:space:]] ]] ||
        die "invalid --user '$SSH_USER' (must not start with '-', contain '@', or contain whitespace)"
fi

if [[ $STOP_VM -eq 1 ]]; then
    [[ $SHELL_MODE -eq 0 && $COMMAND_MODE -eq 0 && $# -eq 0 ]] ||
        die "--stop-vm cannot be combined with --shell or a command"
else
    [[ $SHELL_MODE -eq 0 || $COMMAND_MODE -eq 0 ]] || die "--shell and -- <command> do not go together"
    if [[ $COMMAND_MODE -eq 1 ]]; then
        [[ $# -gt 0 ]] || die "-- requires a command"
    elif [[ $SHELL_MODE -eq 1 ]]; then
        [[ $# -eq 0 ]] || die "--shell does not take a command"
    else
        [[ $# -gt 0 ]] || { usage; exit 2; }
    fi
fi

sha256_short() {
    if command -v shasum >/dev/null 2>&1; then
        printf '%s' "$1" | shasum -a 256 | cut -c1-8
    else
        printf '%s' "$1" | sha256sum | cut -c1-8
    fi
}

trim_ws() {
    printf '%s' "$1" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//'
}

ps_quote() {
    local s="$1" q
    for q in "'" $'\xe2\x80\x98' $'\xe2\x80\x99' $'\xe2\x80\x9a' $'\xe2\x80\x9b'; do
        s="${s//"$q"/$q$q}"
    done
    printf "'%s'" "$s"
}

ps_encode() {
    printf '%s' "$1" | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n'
}

find_utmctl() {
    if command -v utmctl >/dev/null 2>&1; then
        command -v utmctl
    elif [[ -x /Applications/UTM.app/Contents/MacOS/utmctl ]]; then
        echo /Applications/UTM.app/Contents/MacOS/utmctl
    elif [[ -x "$HOME/Applications/UTM.app/Contents/MacOS/utmctl" ]]; then
        echo "$HOME/Applications/UTM.app/Contents/MacOS/utmctl"
    else
        return 1
    fi
}

extract_ipv4() {
    awk '
        /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $0 !~ /^127\./ && $0 !~ /^169\.254\./ {
            print; exit
        }
    '
}

# MARK: Stop VM

if [[ $STOP_VM -eq 1 ]]; then
    if [[ -n "${CI_WINDOWS_DRY_RUN:-}" ]]; then
        printf 'action=stop-vm\n'
        printf 'vm=%s\n' "$VM"
        exit 0
    fi
    UTMCTL="$(find_utmctl)" || die "utmctl not found: install UTM (brew install --cask utm)"
    vm_status="$("$UTMCTL" status "$VM" 2>/dev/null)" ||
        die "UTM VM '$VM' not found (check \`utmctl list\` or pass --vm <name>)"
    vm_status="$(trim_ws "$vm_status")"
    case "$vm_status" in
        stopped)
            info "UTM VM $VM is already stopped"
            exit 0 ;;
        stopping)
            info "UTM VM $VM is already stopping"
            exit 0 ;;
    esac
    info "stopping UTM VM $VM"
    "$UTMCTL" stop "$VM"
    exit 0
fi

# MARK: Source, Workspace, and Command

if [[ "$SOURCE" != "$ROOT" ]]; then
    SOURCE="$(git -C "$SOURCE" rev-parse --show-toplevel 2>/dev/null)" ||
        die "--source: not a git working tree"
fi

if [[ -z "$WORKSPACE" ]]; then
    base="$(basename "$SOURCE" | tr -c 'A-Za-z0-9._-' '-' | sed -E 's/^-+//; s/-+$//' | cut -c1-20)"
    [[ -n "$base" ]] || base="repo"
    if [[ "$SOURCE" == "$ROOT" ]]; then
        WS_KEY="$base"
    else
        WS_KEY="${base}-$(sha256_short "$SOURCE")"
    fi
    WORKSPACE="C:\\mcp-ci\\$WS_KEY"
else
    # Strip trailing backslashes; a bare drive root becomes 'C:' and fails below.
    while [[ "$WORKSPACE" == *\\ ]]; do
        WORKSPACE="${WORKSPACE%\\}"
    done
    [[ "$WORKSPACE" =~ ^[A-Za-z]:(\\[A-Za-z0-9._-]+)+$ ]] ||
        die "invalid --workspace $WORKSPACE (expected e.g. C:\\mcp-ci\\swift-sdk)"
    case "\\$WORKSPACE\\" in
        *.\\*) die "invalid --workspace $WORKSPACE (must not contain relative or trailing-dot segments)" ;;
    esac
fi

MODE=""
COMMAND_DISPLAY=""
REMOTE_PS=""
WS_QUOTED="$(ps_quote "$WORKSPACE")"

wrap_remote_ps() {
    local body="$1"
    printf '%s\n' \
        "\$ErrorActionPreference = 'Stop'" \
        "\$ws = $WS_QUOTED" \
        "\$pidFile = Join-Path \$ws '.mcp-ci-pid'" \
        "Set-Content -LiteralPath \$pidFile -Value \"\$PID|\$((Get-Process -Id \$PID).StartTime.ToFileTimeUtc())\" -Encoding ascii" \
        "\$rc = 0" \
        "try {" \
        "    Set-Location -LiteralPath \$ws" \
        "    \$ErrorActionPreference = 'Continue'" \
        "$body" \
        "} finally {" \
        "    Remove-Item -LiteralPath \$pidFile -Force -ErrorAction SilentlyContinue" \
        "}" \
        "exit \$rc"
}

if [[ $SHELL_MODE -eq 1 ]]; then
    MODE="shell"
    COMMAND_DISPLAY="powershell.exe"
    REMOTE_PS="Set-Location -LiteralPath $WS_QUOTED"
elif [[ $COMMAND_MODE -eq 1 ]]; then
    MODE="command"
    PS_CALL="&"
    DISPLAY_PARTS=()
    for arg in "$@"; do
        PS_CALL+=" $(ps_quote "$arg")"
        DISPLAY_PARTS+=("$(printf '%q' "$arg")")
    done
    COMMAND_DISPLAY="${DISPLAY_PARTS[*]}"
    REMOTE_PS="$(wrap_remote_ps "    \$LASTEXITCODE = 0
    $PS_CALL
    if (-not \$? -and \$LASTEXITCODE -eq 0) { \$rc = 1 } else { \$rc = \$LASTEXITCODE }")"
else
    case "$1" in
        build)
            [[ $# -eq 1 ]] || die "build takes no extra arguments (use -- <command> for custom commands)"
            MODE="build"
            COMMAND_DISPLAY="swift build --target MCP"
            REMOTE_PS="$(wrap_remote_ps "    \$LASTEXITCODE = 0
    & swift build --target MCP
    if (-not \$? -and \$LASTEXITCODE -eq 0) { \$rc = 1 } else { \$rc = \$LASTEXITCODE }")"
            ;;
        build-test)
            [[ $# -eq 1 ]] || die "build-test takes no extra arguments (use -- <command> for custom commands)"
            MODE="build-test"
            COMMAND_DISPLAY="swift build && swift test"
            REMOTE_PS="$(wrap_remote_ps "    \$LASTEXITCODE = 0
    & swift build
    if (-not \$? -and \$LASTEXITCODE -eq 0) { \$rc = 1 } else { \$rc = \$LASTEXITCODE }
    if (\$rc -eq 0) {
        \$LASTEXITCODE = 0
        & swift test
        if (-not \$? -and \$LASTEXITCODE -eq 0) { \$rc = 1 } else { \$rc = \$LASTEXITCODE }
    }")"
            ;;
        *)
            die "unknown command '$1' (expected build, build-test, --shell, or -- <command>)"
            ;;
    esac
fi

if [[ -n "${CI_WINDOWS_DRY_RUN:-}" ]]; then
    if [[ -n "$HOST" ]]; then
        DRY_TARGET="${SSH_USER:+$SSH_USER@}$HOST"
    else
        DRY_TARGET="${SSH_USER:+$SSH_USER@}utm:$VM"
    fi
    printf 'target=%s\n' "$DRY_TARGET"
    printf 'port=%s\n' "${PORT:-default}"
    printf 'source=%s\n' "$SOURCE"
    printf 'workspace=%s\n' "$WORKSPACE"
    printf 'clean=%s\n' "$CLEAN"
    printf 'mode=%s\n' "$MODE"
    printf 'command=%s\n' "$COMMAND_DISPLAY"
    exit 0
fi

# MARK: Target Resolution

command -v ssh >/dev/null 2>&1 || die "ssh not found"
command -v scp >/dev/null 2>&1 || die "scp not found"
command -v perl >/dev/null 2>&1 || die "perl not found"

SSH_TARGET=""
LOCK_HOST=""
if [[ -n "$HOST" ]]; then
    SSH_TARGET="${SSH_USER:+$SSH_USER@}$HOST"
    LOCK_HOST="${HOST#*@}"
else
    UTMCTL="$(find_utmctl)" ||
        die "utmctl not found: install UTM (brew install --cask utm), or pass --host <user@host>"
    vm_status="$("$UTMCTL" status "$VM" 2>/dev/null)" ||
        die "UTM VM '$VM' not found (check \`utmctl list\` or pass --vm <name> / --host <host>)"
    vm_status="$(trim_ws "$vm_status")"
    case "$vm_status" in
        started) ;;
        stopped | paused)
            info "starting UTM VM $VM (current status: $vm_status)"
            "$UTMCTL" start "$VM" ;;
        starting | resuming)
            info "waiting for UTM VM $VM (current status: $vm_status)" ;;
        stopping | pausing)
            die "UTM VM '$VM' is currently $vm_status; wait for it to finish and retry" ;;
        *)
            die "unexpected status '$vm_status' for UTM VM '$VM'" ;;
    esac

    deadline=$((SECONDS + WAIT_TIMEOUT))
    VM_IP=""
    while true; do
        VM_IP="$("$UTMCTL" ip-address "$VM" 2>/dev/null | extract_ipv4 || true)"
        [[ -n "$VM_IP" ]] && break
        [[ $SECONDS -ge $deadline ]] && break
        sleep 2
    done
    [[ -n "$VM_IP" ]] ||
        die "timed out waiting for IP address of UTM VM '$VM' (ensure SPICE Guest Tools / QEMU Guest Agent are installed, or pass --host <ip>)"

    probe_port="${PORT:-22}"
    if command -v nc >/dev/null 2>&1; then
        info "waiting for SSH on $VM_IP:$probe_port"
        ssh_ready=0
        while true; do
            if nc -z -w 2 "$VM_IP" "$probe_port" >/dev/null 2>&1; then
                ssh_ready=1
                break
            fi
            [[ $SECONDS -ge $deadline ]] && break
            sleep 2
        done
        [[ $ssh_ready -eq 1 ]] ||
            die "timed out waiting for SSH on $VM_IP:$probe_port (verify sshd and firewall rules from scripts/ci/deps-windows.ps1)"
    fi

    SSH_TARGET="${SSH_USER:+$SSH_USER@}$VM_IP"
    LOCK_HOST="$VM_IP"
fi

# MARK: Lock & SSH Multiplexing

# Key the lock on normalized resolved address, effective port, and case-folded
# Windows workspace path so UTM and --host runs against the same target collide.
LOCK_TARGET="$(printf '%s' "$LOCK_HOST" | tr '[:upper:]' '[:lower:]'):${PORT:-22}"
LOCK_WS="$(printf '%s' "$WORKSPACE" | tr '[:upper:]' '[:lower:]')"
CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/Library/Caches}/mcp-swift-sdk-ci"
LOCKS_DIR="$CACHE_ROOT/windows/locks"
mkdir -p "$LOCKS_DIR"
LOCK_PATH="$LOCKS_DIR/$(sha256_short "${LOCK_TARGET}|${LOCK_WS}").lock"
LOCKED=0
CTRL_ACTIVE=0
REMOTE_RUNNING=0
SSH_PID=""
WORK="$(mktemp -d /tmp/mcp-ci-win.XXXXXX)"
CTRL_SOCK="$WORK/s"

SSH_OPTS=(
    -o "ControlMaster=auto"
    -o "ControlPath=$CTRL_SOCK"
    -o "ControlPersist=60"
    -o "ServerAliveInterval=15"
    -o "ServerAliveCountMax=3"
)
SCP_OPTS=("${SSH_OPTS[@]}")
if [[ -n "$PORT" ]]; then
    SSH_OPTS+=(-p "$PORT")
    SCP_OPTS+=(-P "$PORT")
fi

stop_remote_run() {
    local stop_ps stop_b64
    stop_ps="\$pidFile = Join-Path $WS_QUOTED '.mcp-ci-pid'
if (Test-Path -LiteralPath \$pidFile) {
    \$line = (Get-Content -LiteralPath \$pidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (\$line -and \$line.Trim() -match '^([1-9][0-9]*)\\|([0-9]+)\$') {
        \$oldPid = [int]\$Matches[1]
        \$oldStart = [int64]\$Matches[2]
        if (\$oldPid -ne \$PID) {
            \$proc = Get-Process -Id \$oldPid -ErrorAction SilentlyContinue
            if (\$proc -and \$proc.ProcessName -eq 'powershell') {
                try {
                    \$start = \$proc.StartTime
                    if (\$start -and \$start.ToFileTimeUtc() -eq \$oldStart) {
                        & (Join-Path \$env:SystemRoot 'System32\\taskkill.exe') /T /F /PID \$oldPid 2>\$null | Out-Null
                    }
                } catch {
                }
            }
        }
    }
    Remove-Item -LiteralPath \$pidFile -Force -ErrorAction SilentlyContinue
}"
    stop_b64="$(ps_encode "$stop_ps")"
    ssh -n -o ConnectTimeout=5 "${SSH_OPTS[@]}" -- "$SSH_TARGET" \
        "powershell.exe -NoProfile -NonInteractive -EncodedCommand $stop_b64" 9>&- >/dev/null 2>&1 || true
}

cleanup() {
    if [[ $REMOTE_RUNNING -eq 1 ]]; then
        [[ -n "$SSH_PID" ]] && kill "$SSH_PID" 2>/dev/null || true
        stop_remote_run
    fi
    if [[ $CTRL_ACTIVE -eq 1 && -S "$CTRL_SOCK" ]]; then
        ssh -o "ControlPath=$CTRL_SOCK" -O exit -- "$SSH_TARGET" 9>&- >/dev/null 2>&1 || true
    fi
    if [[ $LOCKED -eq 1 ]]; then
        exec 9>&-
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Acquire an atomic, kernel-managed exclusive flock on FD 9 (never unlinked, so
# there is no TOCTOU window and the kernel releases it automatically on SIGKILL).
exec 9>>"$LOCK_PATH"
if ! perl -MFcntl=:flock -e '
    open(my $fh, "+<&=", 9) or exit 2;
    flock($fh, LOCK_EX | LOCK_NB) or exit 1;
    seek($fh, 0, 0) or exit 2;
    truncate($fh, 0) or exit 2;
    print $fh "$ARGV[0]\n" or exit 2;
' "$$"; then
    owner="$(head -n 1 "$LOCK_PATH" 2>/dev/null || true)"
    exec 9>&-
    if [[ "$owner" =~ ^[1-9][0-9]*$ ]]; then
        die "workspace $WORKSPACE on $LOCK_TARGET is busy (run $owner)"
    fi
    die "workspace $WORKSPACE on $LOCK_TARGET is busy"
fi
LOCKED=1

# MARK: Sync

REMOTE_TAR=".mcp-ci-src-$$.tar"
REMOTE_TAR_QUOTED="$(ps_quote "$REMOTE_TAR")"

CLEAN_PS=""
if [[ $CLEAN -eq 1 ]]; then
    CLEAN_PS="    \$buildDir = Join-Path \$ws '.build'
    if (Test-Path -LiteralPath \$buildDir) {
        Remove-Item -LiteralPath \$buildDir -Recurse -Force
    }"
fi

SYNC_PS="\$ErrorActionPreference = 'Stop'
\$ws = $WS_QUOTED
\$tmpTar = Join-Path \$env:USERPROFILE $REMOTE_TAR_QUOTED
\$rc = 0
try {
    \$marker = Join-Path \$ws '.mcp-ci-workspace'
    if (Test-Path -LiteralPath \$ws) {
        \$existing = @(Get-ChildItem -LiteralPath \$ws -Force)
        if (\$existing.Count -gt 0 -and -not (Test-Path -LiteralPath \$marker)) {
            throw \"Refusing to wipe non-empty directory '\$ws' without .mcp-ci-workspace marker.\"
        }
    } else {
        New-Item -ItemType Directory -Force -Path \$ws | Out-Null
    }
    \$pidFile = Join-Path \$ws '.mcp-ci-pid'
    if (Test-Path -LiteralPath \$pidFile) {
        \$line = (Get-Content -LiteralPath \$pidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
        if (\$line -and \$line.Trim() -match '^([1-9][0-9]*)\\|([0-9]+)\$') {
            \$oldPid = [int]\$Matches[1]
            \$oldStart = [int64]\$Matches[2]
            if (\$oldPid -ne \$PID) {
                \$proc = Get-Process -Id \$oldPid -ErrorAction SilentlyContinue
                if (\$proc -and \$proc.ProcessName -eq 'powershell') {
                    try {
                        \$start = \$proc.StartTime
                        if (\$start -and \$start.ToFileTimeUtc() -eq \$oldStart) {
                            \$ErrorActionPreference = 'Continue'
                            & (Join-Path \$env:SystemRoot 'System32\\taskkill.exe') /T /F /PID \$oldPid 2>\$null | Out-Null
                        }
                    } catch {
                    } finally {
                        \$ErrorActionPreference = 'Stop'
                    }
                }
            }
        }
        Remove-Item -LiteralPath \$pidFile -Force -ErrorAction SilentlyContinue
    }
    if (-not (Test-Path -LiteralPath \$marker)) {
        New-Item -ItemType File -Force -Path \$marker | Out-Null
    }
$CLEAN_PS
    Get-ChildItem -LiteralPath \$ws -Force | Where-Object { \$_.Name -ne '.build' -and \$_.Name -ne '.mcp-ci-workspace' } | Remove-Item -Recurse -Force
    \$tarExe = Join-Path \$env:SystemRoot 'System32\\tar.exe'
    \$ErrorActionPreference = 'Continue'
    \$LASTEXITCODE = 0
    & \$tarExe -C \$ws -xf \$tmpTar
    if (-not \$? -and \$LASTEXITCODE -eq 0) { \$rc = 1 } else { \$rc = \$LASTEXITCODE }
} finally {
    if (Test-Path -LiteralPath \$tmpTar) {
        Remove-Item -LiteralPath \$tmpTar -Force -ErrorAction SilentlyContinue
    }
}
exit \$rc"
SYNC_B64="$(ps_encode "$SYNC_PS")"

pack_source() {
    local tar_args=(--null -T - -cf -)
    if [[ "$(uname -s)" == Darwin ]]; then
        tar_args=(--null --no-xattrs --no-mac-metadata -T - -cf -)
    fi
    (cd "$SOURCE" && git ls-files -z -co --exclude-standard |
        while IFS= read -r -d '' f; do
            if [[ -e "$f" ]]; then printf '%s\0' "$f"; fi
        done |
        COPYFILE_DISABLE=1 tar "${tar_args[@]}")
}

format_scp_dest() {
    local target="$1" path="$2" user="" host="$1"
    if [[ "$target" == *@* ]]; then
        user="${target%%@*}@"
        host="${target#*@}"
    fi
    if [[ "$host" == *:* && "$host" != \[*\] ]]; then
        host="[$host]"
    fi
    printf '%s%s:%s' "$user" "$host" "$path"
}

clean_note=""
[[ $CLEAN -eq 1 ]] && clean_note=" (clean)"
info "target $SSH_TARGET, workspace $WORKSPACE$clean_note"
start=$SECONDS
CTRL_ACTIVE=1
info "syncing $SOURCE"
pack_source >"$WORK/src.tar"
scp -q "${SCP_OPTS[@]}" -- "$WORK/src.tar" "$(format_scp_dest "$SSH_TARGET" "$REMOTE_TAR")" 9>&-
ssh -n "${SSH_OPTS[@]}" -- "$SSH_TARGET" \
    "powershell.exe -NoProfile -NonInteractive -EncodedCommand $SYNC_B64" 9>&-

# MARK: Run

REMOTE_B64="$(ps_encode "$REMOTE_PS")"
status=0
if [[ $SHELL_MODE -eq 1 ]]; then
    ssh -t "${SSH_OPTS[@]}" -- "$SSH_TARGET" \
        "powershell.exe -NoProfile -NoExit -EncodedCommand $REMOTE_B64" 9>&- || status=$?
    exit $status
fi

info "running: $COMMAND_DISPLAY"
REMOTE_RUNNING=1
# Run in the background so Bash executes INT/TERM traps immediately during wait
# and cleanup() can terminate the remote Windows process tree before exiting.
ssh -n "${SSH_OPTS[@]}" -- "$SSH_TARGET" \
    "powershell.exe -NoProfile -NonInteractive -EncodedCommand $REMOTE_B64" 9>&- &
SSH_PID=$!
wait "$SSH_PID" || status=$?
REMOTE_RUNNING=0
info "finished with exit status $status ($((SECONDS - start))s)"
exit $status
