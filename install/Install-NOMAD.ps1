# Install-NOMAD.ps1 - Windows 11 / Ubuntu 24.04 WSL2 on a selected SSD
# Run in an elevated PowerShell; rerun after a reboot if requested.
# No Windows drives are formatted; no firewall ports are opened.
# Existing WSL distributions and NOMAD data are not removed.
# Uses the official upstream installer and requires internet access.
[CmdletBinding()]
param(
    [ValidatePattern('^[A-Za-z]:?$')]
    [string]$DriveLetter
)
$ErrorActionPreference = 'Stop'
$Distro = 'NOMAD'
$Ubuntu = 'Ubuntu-24.04'
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Open PowerShell as Administrator and run this script again.'
}

function Get-WslPayloadLauncher {
    # No embedded double quotes, so Windows PowerShell 5.1 preserves the command argument.
    # mktemp paths and base64 are whitespace-free. The positional payload is never evaluated.
    return 'f=$(mktemp) || exit 1; printf %s $1 | base64 -d > $f || { rm -f $f; exit 1; }; bash $f; result=$?; rm -f $f; exit $result'
}

function Invoke-WSLScript {
    param([Parameter(Mandatory=$true)][string]$Script)
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Script -replace "`r`n", "`n"))
    $encoded = [Convert]::ToBase64String($bytes)
    # --exec bypasses WSL's default shell, which otherwise expands $f and $? too early.
    # Pass the encoded payload as a separate argument; never pipe stdin because
    # the upstream NOMAD installer needs interactive access for its licence prompt.
    $command = Get-WslPayloadLauncher
    & wsl.exe -d $Distro -u root --exec bash -c $command nomad-installer $encoded
    if ($LASTEXITCODE -ne 0) {
        throw "Ubuntu setup failed (exit $LASTEXITCODE). See the messages above and rerun after resolving the issue."
    }
}


function Get-NomadDistro {
    Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ItemProperty $_.PSPath } |
        Where-Object { $_.DistributionName -eq $Distro } |
        Select-Object -First 1
}
function Get-InstallOutcome {
    param([int]$ExitCode, [bool]$Registered, [bool]$RestartPending)
    if ($ExitCode -eq 3010 -or $RestartPending) { return 'Restart' }
    if ($ExitCode -ne 0) { return 'Failed' }
    if (-not $Registered) { return 'NotRegistered' }
    return 'Ready'
}
function Test-WslConversionRequired {
    param([int]$Version)
    switch ($Version) {
        1 { return $true }
        2 { return $false }
        default { throw "Unexpected WSL version $Version. Run wsl --list --verbose to diagnose." }
    }
}
function Test-FeatureRestartPending {
    foreach ($feature in @('Microsoft-Windows-Subsystem-Linux','VirtualMachinePlatform')) {
        if ((Get-WindowsOptionalFeature -Online -FeatureName $feature).State -ne 'Enabled') { return $true }
    }
    return $false
}

Write-Host '=== Project NOMAD: Windows / M.2 SSD installer v1.5 ===' -ForegroundColor Cyan

# Use a dedicated distro so other Ubuntu installations remain untouched.
$registered = Get-NomadDistro

if ($registered) {
    $InstallPath = $registered.BasePath -replace '^\\\\\?\\', ''
    Write-Host "Existing NOMAD WSL storage: $InstallPath"
    if ($DriveLetter -and $InstallPath.Substring(0,1) -ne $DriveLetter.Substring(0,1)) {
        throw 'NOMAD already exists on a different drive. This script will not move or delete an existing installation.'
    }
} else {
    $olderDistro = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ItemProperty $_.PSPath } |
        Where-Object { $_.DistributionName -eq $Ubuntu } |
        Select-Object -First 1
    if ($olderDistro) {
        Write-Host 'Existing Ubuntu-24.04 detected. This installer creates a separate NOMAD distro; it does not migrate prior installations.' -ForegroundColor Yellow
        if ((Read-Host 'Continue with a separate installation? [Y/N]') -notmatch '^[Yy]$') { return }
    }
    $volumes = @(Get-Volume | Where-Object { $_.DriveLetter -and $_.DriveType -eq 'Fixed' -and $_.FileSystem -eq 'NTFS' } |
        ForEach-Object {
            $v = $_
            $disk = Get-Partition -DriveLetter $v.DriveLetter -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue
            [PSCustomObject]@{
                Drive = "$($v.DriveLetter):"
                Label = $v.FileSystemLabel
                Disk = ($disk.FriendlyName -join ', ')
                Bus = ($disk.BusType -join ', ')
                FreeGB = [math]::Round($v.SizeRemaining / 1GB)
                TotalGB = [math]::Round($v.Size / 1GB)
            }
        })
    $volumes | Format-Table -AutoSize | Out-Host
    if (-not $DriveLetter) {
        Write-Host 'Recommended: choose the Solidigm 2 TB NVMe SSD if it has sufficient free space.'
        $DriveLetter = Read-Host 'Enter the drive letter for NOMAD (e.g. D)'
    }
    if ($DriveLetter -notmatch '^[A-Za-z]:?$') { throw 'Enter a valid drive letter.' }
    $letter = $DriveLetter.Substring(0,1).ToUpperInvariant()
    $target = $volumes | Where-Object { $_.Drive -eq "${letter}:" } | Select-Object -First 1
    if (-not $target) { throw 'Select an existing fixed NTFS Windows volume. No disk will be formatted.' }
    if ($target.FreeGB -lt 100) { throw 'Select a drive with at least 100 GB free.' }
    $InstallPath = "${letter}:\NOMAD\Ubuntu"
    Write-Host "Install destination: $InstallPath ($($target.Disk), $($target.FreeGB) GB free)" -ForegroundColor Cyan
    if ((Read-Host 'Proceed with this destination? [Y/N]') -notmatch '^[Yy]$') { return }

    # Install prerequisites explicitly rather than relying on the WSL launcher.
    Write-Host '[1/4] Checking Windows virtualisation features...' -ForegroundColor Cyan
    $needsRestart = $false
    foreach ($feature in @('Microsoft-Windows-Subsystem-Linux','VirtualMachinePlatform')) {
        $state = (Get-WindowsOptionalFeature -Online -FeatureName $feature).State
        if ($state -eq 'EnablePending') {
            $needsRestart = $true
        } elseif ($state -ne 'Enabled') {
            Write-Host "Enabling $feature (this can take several minutes)..."
            & dism.exe /Online /Enable-Feature "/FeatureName:$feature" /All /NoRestart
            if ($LASTEXITCODE -notin @(0,3010)) {
                throw "Could not enable $feature (DISM exit $LASTEXITCODE)."
            }
            $needsRestart = $true
        }
    }
    if ($needsRestart) {
        Write-Host "Windows features enabled. RESTART WINDOWS, then rerun this same script with -DriveLetter $letter." -ForegroundColor Yellow
        return
    }

    Write-Host '[2/4] Checking the WSL application...' -ForegroundColor Cyan
    # Detect the Store or MSI installation without invoking the uninstalled WSL stub.
    $wslPackage = Get-AppxPackage -Name MicrosoftCorporationII.WindowsSubsystemForLinux -ErrorAction SilentlyContinue
    $wslMsi = Test-Path (Join-Path $env:ProgramFiles 'WSL\wsl.exe')
    if (-not $wslPackage -and -not $wslMsi) {
        Write-Host 'Installing Microsoft WSL engine, without a default Ubuntu distribution...'
        & wsl.exe --install --no-distribution --web-download
        $installCode = $LASTEXITCODE
        if ($installCode -notin @(0,3010)) {
            Write-Host 'Trying the standard Microsoft installation route...'
            & wsl.exe --install --no-distribution
            $installCode = $LASTEXITCODE
        }
        if ($installCode -notin @(0,3010)) {
            throw "WSL installation failed (exit $installCode). Check the messages above."
        }
        if ($installCode -eq 3010) {
            Write-Host "Restart Windows and rerun this script with -DriveLetter $letter." -ForegroundColor Yellow
            return
        }
    }
    $help = ((& wsl.exe --help 2>&1) | Out-String) -replace "`0", ''
    if ($help -notmatch '--location' -or $help -notmatch '--name') {
        Write-Host 'Updating WSL to support the selected SSD...'
        & wsl.exe --update --web-download
        if ($LASTEXITCODE -ne 0) { throw 'WSL update failed. Check the Windows output above.' }
        $help = ((& wsl.exe --help 2>&1) | Out-String) -replace "`0", ''
        if ($help -notmatch '--location' -or $help -notmatch '--name') {
            Write-Host "Restart Windows, then rerun this script with -DriveLetter $letter." -ForegroundColor Yellow
            return
        }
    }
    Write-Host '[3/4] Preparing the selected SSD...' -ForegroundColor Cyan
    if (Test-Path $InstallPath) {
        if (Get-ChildItem -LiteralPath $InstallPath -Force | Select-Object -First 1) {
            throw "Destination $InstallPath is not empty. Nothing has been overwritten."
        }
    } else {
        New-Item -ItemType Directory -Path $InstallPath -Force | Out-Null
    }

    Write-Host 'Installing a dedicated Ubuntu distro on the selected SSD...'
    & wsl.exe --install -d $Ubuntu --name $Distro --location $InstallPath --no-launch
    $distroInstallCode = $LASTEXITCODE
    $outcome = Get-InstallOutcome -ExitCode $distroInstallCode -Registered ([bool](Get-NomadDistro)) -RestartPending (Test-FeatureRestartPending)
    switch ($outcome) {
        'Restart' {
            Write-Host "Windows needs a restart. No Ubuntu launch was attempted. Restart and rerun with -DriveLetter $letter." -ForegroundColor Yellow
            return
        }
        'Failed' { throw "Ubuntu installation failed (exit $distroInstallCode). See the WSL output above." }
        'NotRegistered' {
            Write-Host "WSL returned success but NOMAD is not registered yet. Restart Windows and rerun this script. If this repeats, run wsl --status and wsl --list --verbose." -ForegroundColor Yellow
            return
        }
    }
    # The first launch may ask for a Linux username and password.
    Write-Host 'If Ubuntu requests initial setup, create a Linux username/password.'
    & wsl.exe -d $Distro -- true
    if ($LASTEXITCODE -ne 0) { throw 'Initial Ubuntu setup failed. Rerun after completing setup.' }
}

$entry = Get-NomadDistro
if (-not $entry) { throw 'NOMAD WSL registration was not found. Rerun after restarting Windows.' }
$actual = $entry.BasePath -replace '^\\\\\?\\', ''
if ($actual.TrimEnd('\') -ne $InstallPath.TrimEnd('\')) {
    throw "WSL registered the distro at $actual rather than $InstallPath. Setup stopped before installing Docker."
}
if (Test-FeatureRestartPending) {
    Write-Host 'WSL Windows features are not fully enabled. Restart Windows and rerun.' -ForegroundColor Yellow
    return
}
Write-Host 'Checking WSL2...'
$version = [int]$entry.Version
if (Test-WslConversionRequired -Version $version) {
    Write-Host 'Converting NOMAD from WSL1 to WSL2...'
    & wsl.exe --set-version $Distro 2
    $conversionCode = $LASTEXITCODE
    $entry = Get-NomadDistro
    if (-not $entry -or [int]$entry.Version -ne 2) {
        throw "Could not configure Ubuntu for WSL2 (exit $conversionCode). Run wsl --list --verbose and check the output."
    }
}
Write-Host 'NOMAD is already using WSL2; no further conversion needed.' -ForegroundColor Green

Write-Host 'Configuring systemd and shared mounts...'
Invoke-WSLScript @'
set -euo pipefail
python3 - <<'PY'
from pathlib import Path
import configparser, shutil, sys
p = Path('/etc/wsl.conf')
c = configparser.ConfigParser(interpolation=None)
if p.exists():
    c.read(p)
if not c.has_section('boot'):
    c.add_section('boot')
existing = c.get('boot', 'command', fallback='').strip().strip('"')
required = 'mount --make-rshared /'
if existing and required not in existing:
    sys.exit('Existing custom [boot] command detected. Preserve it and add mount --make-rshared / manually, then rerun.')
if c.get('boot','systemd',fallback='').lower() == 'true' and required in existing:
    print('WSL boot configuration already correct.')
else:
    if p.exists():
        backup = p.with_name('wsl.conf.nomad-backup')
        if not backup.exists():
            shutil.copy2(p, backup)
    c.set('boot','systemd','true')
    c.set('boot','command','"' + (existing or required) + '"')
    with p.open('w') as f:
        c.write(f)
    print('WSL boot configuration saved.')
PY
'@

# Restart only the selected distro; do not interrupt other WSL instances.
& wsl.exe --terminate $Distro
if ($LASTEXITCODE -ne 0) { throw 'Could not restart Ubuntu.' }

Write-Host '[4/4] Installing Docker and NOMAD...' -ForegroundColor Cyan
Invoke-WSLScript @'
set -euo pipefail

if ! systemctl show-environment >/dev/null 2>&1; then
    echo "systemd is unavailable. Update WSL (wsl --update in PowerShell), then rerun." >&2
    exit 1
fi
if command -v snap >/dev/null && snap list docker >/dev/null 2>&1; then
    echo "Snap Docker detected. Remove or migrate it first; NOMAD needs native Docker Engine." >&2
    exit 1
fi
if command -v docker >/dev/null && ! systemctl cat docker.service >/dev/null 2>&1; then
    echo "A non-native Docker installation was detected. Disable Docker Desktop WSL integration for NOMAD, then rerun." >&2
    exit 1
fi
apt-get update
apt-get install -y curl ca-certificates

if ! command -v docker >/dev/null; then
    tmp=$(mktemp)
    curl -fsSL https://get.docker.com -o "$tmp"
    sh "$tmp"
    rm -f "$tmp"
fi
systemctl enable --now docker
docker compose version
docker info >/dev/null
docker_root=$(docker info --format '{{.DockerRootDir}}')
if [[ "$(findmnt -n -o FSTYPE -T "$docker_root")" != ext4 ]]; then
    echo "Docker data is not on the Ubuntu ext4 disk; refusing to install on an unintended drive." >&2
    exit 1
fi

if [[ -f /opt/project-nomad/compose.yml ]]; then
    echo "NOMAD installation detected. Starting existing containers without reinstalling..."
    if [[ -f /opt/project-nomad/start_nomad.sh ]]; then
        bash /opt/project-nomad/start_nomad.sh
    else
        docker compose -p project-nomad -f /opt/project-nomad/compose.yml up -d
    fi
else
    tmpdir=$(mktemp -d)
    cd "$tmpdir"
    curl -fsSL https://raw.githubusercontent.com/Crosstalk-Solutions/project-nomad/refs/heads/main/install/install_nomad.sh -o install_nomad.sh
    echo "Running the official installer. Review and accept its licence prompt."
    bash install_nomad.sh
fi

docker ps --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
if command -v nvidia-smi >/dev/null; then
    echo "Detected NVIDIA GPU:"
    nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || true
elif [[ -x /usr/lib/wsl/lib/nvidia-smi ]]; then
    /usr/lib/wsl/lib/nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || true
else
    echo "NVIDIA GPU is not visible in WSL. Update the NVIDIA Windows driver if needed."
fi
'@

Write-Host 'Opening NOMAD in your Windows browser. Complete its setup wizard.' -ForegroundColor Green
Start-Process 'http://localhost:8080'
Write-Host 'Install the AI Assistant and select a model from the Command Center.'
Write-Host "NOMAD virtual disk and application data are stored under: $InstallPath"
Write-Host 'After a Windows restart, run wsl -d NOMAD or rerun this script to start NOMAD.'
