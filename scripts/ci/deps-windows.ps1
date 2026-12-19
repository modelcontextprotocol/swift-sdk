#Requires -RunAsAdministrator
<#
.SYNOPSIS
One-time provisioning for a Windows 11 ARM64 UTM VM (or any Windows dev host)
used with scripts/ci-windows.sh.

.DESCRIPTION
Enables Windows long paths, installs and starts OpenSSH Server (keeping its
default cmd.exe shell so non-interactive SSH calls preserve exact exit codes
and avoid loading PowerShell profiles), installs Git, Visual Studio 2022 Build
Tools (MSVC + Windows 11 SDK), and the Swift Windows toolchain via winget, and
verifies that swift, git, and built-in tar.exe are available on PATH.

.PARAMETER SwiftVersion
Optional exact version to pass to `winget install Swift.Toolchain --version`
(for example, 6.2.4). Defaults to the newest version available in winget.

.PARAMETER AuthorizedKey
Optional single-line OpenSSH public key (for example, the contents of
~/.ssh/id_ed25519.pub copied from the macOS host) to install into
C:\ProgramData\ssh\administrators_authorized_keys with strict SID-based ACLs.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\ci\deps-windows.ps1

.EXAMPLE
powershell -ExecutionPolicy Bypass -File scripts\ci\deps-windows.ps1 -SwiftVersion 6.2.4
#>
[CmdletBinding()]
param(
    [string]$SwiftVersion = '',
    [string]$AuthorizedKey = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RebootRequired = $false

function Write-Info {
    param([string]$Message)
    Write-Host "[deps-windows] $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Warning "[deps-windows] $Message"
}

function Update-SessionPath {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $parts = @()
    if ($machinePath) { $parts += $machinePath }
    if ($userPath) { $parts += $userPath }
    $env:Path = ($parts -join ';')
}

function Install-WingetPackage {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Version = '',
        [string]$Override = ''
    )

    if ($Version -and $Version -notmatch '^[0-9]+(\.[0-9]+){1,3}(-[A-Za-z0-9._-]+)?$') {
        throw "Invalid package version format '$Version' for $Id."
    }

    $wingetArgs = @(
        'install',
        '--id', $Id,
        '--exact',
        '--source', 'winget',
        '--accept-package-agreements',
        '--accept-source-agreements',
        '--silent'
    )
    if ($Version) {
        $wingetArgs += @('--version', $Version)
    }
    if ($Override) {
        $wingetArgs += @('--override', $Override)
    }

    Write-Info "Installing $Id via winget"
    & winget @wingetArgs
    $code = $LASTEXITCODE

    # winget exit codes:
    #   0           = installed successfully
    #   3010        = installed, reboot required (ERROR_SUCCESS_REBOOT_REQUIRED)
    #   -1978335189 = 0x8A15002B (already installed, no applicable upgrade)
    #   -1978335135 = 0x8A150061 (package already installed)
    if ($code -eq 0) {
        return
    }
    if ($code -eq 3010) {
        $script:RebootRequired = $true
        Write-Warn "$Id requested a reboot (exit code 3010)."
        return
    }
    if ($code -eq -1978335189 -or $code -eq -1978335135) {
        if ($Version) {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $listed = (& winget list --id $Id --exact --source winget --accept-source-agreements 2>&1 | Out-String)
                $listExit = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $prevEap
            }
            $verPattern = "(?<![0-9A-Za-z._-])$([regex]::Escape($Version))(?![0-9A-Za-z._-])"
            if ($listExit -ne 0 -or $listed -notmatch $verPattern) {
                throw "$Id is already installed with a different version than requested ($Version). Uninstall the existing version or omit -SwiftVersion."
            }
        }
        Write-Info "$Id is already installed."
        return
    }

    throw "winget install $Id failed with exit code $code"
}

function Install-AuthorizedKey {
    param([Parameter(Mandatory = $true)][string]$PublicKey)

    if ($PublicKey -match '[\r\n]') {
        throw 'AuthorizedKey must be a single line with no CR/LF characters.'
    }

    $trimmed = $PublicKey.Trim()
    $keyPattern = '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)\s+[A-Za-z0-9+/]+=*(\s+\S.*)?$'
    if ($trimmed -notmatch $keyPattern) {
        throw 'AuthorizedKey does not look like a valid OpenSSH public key line.'
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $sshDir = Join-Path $env:ProgramData 'ssh'
    $authFile = Join-Path $sshDir 'administrators_authorized_keys'
    New-Item -ItemType Directory -Force -Path $sshDir | Out-Null
    if (-not (Test-Path -LiteralPath $authFile)) {
        [System.IO.File]::WriteAllText($authFile, '', $utf8NoBom)
    }

    $existing = Get-Content -LiteralPath $authFile -ErrorAction SilentlyContinue
    if ($existing -notcontains $trimmed) {
        $raw = [System.IO.File]::ReadAllText($authFile)
        $prefix = if ($raw.Length -gt 0 -and -not $raw.EndsWith("`n")) { "`r`n" } else { '' }
        [System.IO.File]::AppendAllText($authFile, "$prefix$trimmed`r`n", $utf8NoBom)
    }

    # Windows OpenSSH requires strict ACLs on administrators_authorized_keys:
    # reset pre-existing ACEs, disable inheritance, and grant only Administrators
    # (*S-1-5-32-544) and SYSTEM (*S-1-5-18) using locale-independent SIDs.
    $icacls = Join-Path $env:SystemRoot 'System32\icacls.exe'
    & $icacls $authFile /reset | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls /reset failed for $authFile with exit code $LASTEXITCODE"
    }
    & $icacls $authFile /inheritance:r /grant:r '*S-1-5-32-544:F' /grant:r '*S-1-5-18:F' | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "icacls /grant failed for $authFile with exit code $LASTEXITCODE"
    }
    Write-Info "Installed SSH public key in $authFile"
}

if ($SwiftVersion -and $SwiftVersion -notmatch '^[0-9]+(\.[0-9]+){1,3}(-[A-Za-z0-9._-]+)?$') {
    throw "Invalid -SwiftVersion '$SwiftVersion' (expected e.g. 6.2.4)."
}

# 1. Enable Windows long paths so SwiftPM .build trees do not hit MAX_PATH.
Write-Info 'Enabling Windows long paths'
$fsKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
New-ItemProperty -Path $fsKey -Name 'LongPathsEnabled' -Value 1 -PropertyType DWord -Force | Out-Null

# 2. Install and start Windows OpenSSH Server (leave DefaultShell as cmd.exe so
#    non-interactive commands preserve exact exit codes and skip user profiles;
#    scripts/ci-windows.sh invokes powershell.exe explicitly when needed).
Write-Info 'Configuring OpenSSH Server'
$sshCap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if (-not $sshCap) {
    throw 'OpenSSH.Server Windows capability was not found on this host.'
}
if ($sshCap.State -ne 'Installed') {
    Write-Info "Installing capability $($sshCap.Name)"
    $capResult = Add-WindowsCapability -Online -Name $sshCap.Name
    if ($capResult.RestartNeeded) {
        $script:RebootRequired = $true
        Write-Warn "$($sshCap.Name) requested a reboot."
    }
}

Set-Service -Name 'sshd' -StartupType Automatic
$sshd = Get-Service -Name 'sshd'
if ($sshd.Status -eq 'Running') {
    Restart-Service -Name 'sshd'
} else {
    Start-Service -Name 'sshd'
}

$fwRule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
if (-not $fwRule) {
    Write-Info 'Creating inbound firewall rule for OpenSSH Server (TCP 22)'
    New-NetFirewallRule `
        -Name 'OpenSSH-Server-In-TCP' `
        -DisplayName 'OpenSSH Server (sshd)' `
        -Enabled True `
        -Direction Inbound `
        -Protocol TCP `
        -Action Allow `
        -LocalPort 22 | Out-Null
} elseif ($fwRule.Enabled -ne 'True') {
    Write-Info 'Enabling inbound firewall rule OpenSSH-Server-In-TCP'
    Enable-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' | Out-Null
}

if ($AuthorizedKey) {
    Install-AuthorizedKey -PublicKey $AuthorizedKey
}

# 3. Install build prerequisites via winget.
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'winget is not installed or not on PATH. Install App Installer from Microsoft Store and re-run.'
}

Install-WingetPackage -Id 'Git.Git'

# Install Visual Studio 2022 Build Tools before Swift.Toolchain so Swift's
# installer detects the Windows 11 SDK and deploys its modulemaps automatically.
$arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$vsComponents = @(
    '--wait',
    '--passive',
    '--norestart',
    '--add', 'Microsoft.VisualStudio.Workload.VCTools',
    '--includeRecommended'
)
if ($arch -eq 'ARM64') {
    $vsComponents += @('--add', 'Microsoft.VisualStudio.Component.VC.Tools.ARM64')
} else {
    $vsComponents += @('--add', 'Microsoft.VisualStudio.Component.VC.Tools.x86.x64')
}
Install-WingetPackage `
    -Id 'Microsoft.VisualStudio.2022.BuildTools' `
    -Override ($vsComponents -join ' ')

Install-WingetPackage -Id 'Swift.Toolchain' -Version $SwiftVersion

# 4. Refresh PATH, configure Git long paths, and verify required tools.
Update-SessionPath

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'git was not found on PATH after installation. Open a new shell or reboot and verify `git --version`.'
}
& git config --system core.longpaths true
if ($LASTEXITCODE -ne 0) {
    throw "git config --system core.longpaths true failed with exit code $LASTEXITCODE"
}

Write-Info 'Verifying toolchain, git, and tar.exe'
$tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
if (-not (Test-Path -LiteralPath $tarExe)) {
    throw "Built-in tar.exe was not found at $tarExe"
}
& $tarExe --version
if ($LASTEXITCODE -ne 0) {
    throw "tar.exe verification failed with exit code $LASTEXITCODE"
}

& git --version
if ($LASTEXITCODE -ne 0) {
    throw "git --version failed with exit code $LASTEXITCODE"
}

if (-not (Get-Command swift -ErrorAction SilentlyContinue)) {
    throw 'swift was not found on PATH after installation. Open a new shell or reboot and verify `swift --version`.'
}
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $swiftVersionOutput = (& swift --version 2>&1 | Out-String)
    $swiftExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $prevEap
}
if ($swiftExit -ne 0) {
    throw "swift --version failed with exit code $swiftExit"
}
Write-Host $swiftVersionOutput.TrimEnd()
if ($SwiftVersion -and $swiftVersionOutput -notmatch "(?<![0-9A-Za-z._-])$([regex]::Escape($SwiftVersion))(?![0-9A-Za-z._-])") {
    throw "Installed Swift version does not match requested -SwiftVersion '$SwiftVersion'."
}

# 5. Print connection details and SSH authorized_keys instructions.
$ips = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object {
        $_.IPAddress -notlike '127.*' -and
        $_.IPAddress -notlike '169.254.*'
    } |
    Select-Object -ExpandProperty IPAddress

Write-Host ''
Write-Info "Provisioning complete ($arch, user: $env:USERNAME)."
if ($ips) {
    Write-Info "IPv4 address(es): $($ips -join ', ')"
}

if (-not $AuthorizedKey) {
    Write-Host @'

Next step: authorize your macOS host SSH public key (~/.ssh/id_ed25519.pub).

If your Windows account is in the local Administrators group (default on a
new Windows 11 VM), run these commands in an elevated PowerShell prompt:

  $key = '<paste contents of macOS ~/.ssh/id_ed25519.pub>'
  $auth = 'C:\ProgramData\ssh\administrators_authorized_keys'
  New-Item -ItemType Directory -Force -Path (Split-Path $auth) | Out-Null
  Add-Content -LiteralPath $auth -Value $key -Encoding ascii
  & "$env:SystemRoot\System32\icacls.exe" $auth /reset
  & "$env:SystemRoot\System32\icacls.exe" $auth /inheritance:r /grant:r '*S-1-5-32-544:F' /grant:r '*S-1-5-18:F'

For a standard (non-administrator) account instead:

  $key = '<paste contents of macOS ~/.ssh/id_ed25519.pub>'
  $auth = "$env:USERPROFILE\.ssh\authorized_keys"
  New-Item -ItemType Directory -Force -Path (Split-Path $auth) | Out-Null
  Add-Content -LiteralPath $auth -Value $key -Encoding ascii
'@
}

if ($script:RebootRequired) {
    Write-Warn 'One or more installers requested a reboot. Restart the VM before running builds.'
}
