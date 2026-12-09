#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Audits installed software on Windows and generates automation files.

.DESCRIPTION
    Scans every install channel a Windows dev box typically uses:
      - winget (uses 'winget export' as the source of truth)
      - Chocolatey
      - Scoop
      - Microsoft Store / AppX (filtered to non-system packages)
      - WSL distros
      - PowerShell modules (Install-Module installs only)
      - .NET SDKs, global npm packages, pip user packages
      - Visual Studio Code extensions
      - Visual Studio editions + workloads (via vswhere)
      - Windows Optional Features (enabled only)
      - Portable tools in a folder you name with -PortableFolder (optional)
      - Add/Remove Programs (anything not already covered by a package manager)

    Produces:
      - install-list-<date>.json: what Install-WindowsSetup.ps1 installs. It holds
        no paths or machine names - this is the file you share.
      - MANUAL-INSTALL-<date>.md: what needs reinstalling by hand. Local report.

    If a scan fails, both files identify what is missing and the script exits 1.
    Windows features use WMI when the DISM query requires elevation.

.PARAMETER OutputDir
    Directory for output files (default: audit-output beside this script)

.PARAMETER PortableFolder
    A folder of portable tools - one subfolder per tool, no installer - to list in
    the manual report, e.g. C:\tools. Not scanned unless you give it.

.PARAMETER ProbeVersions
    For portable tools whose .exe has no version resource, run the console
    executables with --version / -v to ask. Off by default, because it runs them.

.PARAMETER IncludeSystemAppx
    Include system-signed AppX packages (off by default; very noisy).

.PARAMETER ExcludeAddRemove
    Regular expressions; Add/Remove entries whose name matches one are left out of
    the manual list (case-insensitive).

.PARAMETER ExcludeWslDistros
    WSL distros owned by another product, which recreates them - not reinstalled.
    Default: the Docker Desktop, Rancher Desktop and Podman distros.

.EXAMPLE
    ./Audit-WindowsSetup.ps1

.EXAMPLE
    ./Audit-WindowsSetup.ps1 -PortableFolder D:\tools
#>

[CmdletBinding()]
param(
    [string]$OutputDir = "$PSScriptRoot/audit-output",
    [string]$PortableFolder,
    [switch]$ProbeVersions,
    [switch]$IncludeSystemAppx,
    [string[]]$ExcludeAddRemove = @(
        '^Microsoft Visual C\+\+',
        '^(Security )?Update for',
        'Hotfix',
        '\(KB\d+\)'
    ),
    [string[]]$ExcludeWslDistros = @(
        'docker-desktop',
        'docker-desktop-data',
        'rancher-desktop',
        'rancher-desktop-data',
        'podman-machine-default'
    )
)

$ErrorActionPreference = "Continue"

# From bash or zsh, -Name a,b arrives as one string "a,b"; split it.
$ExcludeWslDistros = @($ExcludeWslDistros | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if (-not $IsWindows) {
    Write-Warning "This script is designed for Windows. Running on a non-Windows host will produce empty results for most sources."
}

Write-Host "=== Windows Setup Audit Script ===" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir | Out-Null
}

$timestamp = Get-Date -Format "yyyy-MM-dd"
$installListPath = Join-Path $OutputDir "install-list-$timestamp.json"
$manualInstallPath = Join-Path $OutputDir "MANUAL-INSTALL-$timestamp.md"

function Test-Cmd {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

# JSON for people to edit: each list item on a line of its own, so dropping an item
# is deleting a line. A comma left before the closing ] is fine - pwsh's
# ConvertFrom-Json accepts it.
function ConvertTo-ReviewableJson {
    param($Value, [int]$Indent = 0)
    $pad = '  ' * ($Indent + 1)
    $end = '  ' * $Indent
    if ($Value -is [System.Collections.IDictionary]) {
        $keys = @($Value.Keys)
        if (-not $keys.Count) { return '{}' }
        $props = for ($i = 0; $i -lt $keys.Count; $i++) {
            $key = ConvertTo-Json -InputObject ([string]$keys[$i])
            "$pad${key}: $(ConvertTo-ReviewableJson $Value[$keys[$i]] ($Indent + 1))"
        }
        return "{`n" + ($props -join ",`n") + "`n$end}"
    }
    if ($Value -is [System.Collections.IList]) {
        if (-not $Value.Count) { return '[]' }
        $items = foreach ($item in $Value) { $pad + (ConvertTo-Json -InputObject $item -Compress -Depth 10) }
        return "[`n" + ($items -join ",`n") + "`n$end]"
    }
    return (ConvertTo-Json -InputObject $Value -Compress -Depth 10)
}

function Get-NormalizedToken {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return "" }
    return ($Value.ToLowerInvariant() -replace '[^a-z0-9]', '')
}

$auditWarnings = [System.Collections.Generic.List[string]]::new()
function Add-AuditWarning {
    param([string]$Message)
    $auditWarnings.Add($Message)
    Write-Host "  ✗ $Message" -ForegroundColor Red
}

# ---------------------------------------------------------------------------
# winget
# ---------------------------------------------------------------------------
Write-Host "Scanning winget..." -ForegroundColor Yellow
$wingetPackages = @()
if (Test-Cmd winget) {
    try {
        $wingetExport = New-TemporaryFile
        $wingetOutput = @(winget export --output $wingetExport.FullName --accept-source-agreements --include-versions 2>&1)
        $wingetExit = $LASTEXITCODE
        # A failed export can still have written a usable list, so read it either way.
        $exportJson = $null
        if ((Get-Item -LiteralPath $wingetExport.FullName).Length -gt 0) {
            $exportJson = Get-Content -Path $wingetExport.FullName -Raw | ConvertFrom-Json
        }
        $hasList = $exportJson -and $exportJson.PSObject.Properties['Sources']
        if ($wingetExit -ne 0) {
            $reason = if (($wingetOutput -join ' ') -match 'Group Policy') {
                ' Windows Package Manager is disabled by Group Policy; ask your administrator.'
            } else { ' Check winget export and its sources, then run the audit again.' }
            $kept = if ($hasList) { ' The packages it did export are in the list.' } else { '' }
            Add-AuditWarning "winget export failed (exit $wingetExit).$kept$reason"
        } elseif (-not $hasList) {
            throw 'winget export did not produce a valid package list'
        }
        if ($hasList) {
            foreach ($source in $exportJson.Sources) {
                foreach ($pkg in $source.Packages) {
                    $wingetPackages += [pscustomobject]@{
                        id      = $pkg.PackageIdentifier
                        version = $pkg.Version
                        source  = $source.SourceDetails.Name
                    }
                }
            }
            Write-Host "  ✓ Found $($wingetPackages.Count) winget packages" -ForegroundColor Green
        }
    } catch {
        Add-AuditWarning 'winget export could not be read. Check winget and run the audit again.'
    } finally {
        if ($wingetExport) { Remove-Item -LiteralPath $wingetExport.FullName -ErrorAction SilentlyContinue }
    }
} else {
    Write-Host "  ⚠ winget not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Chocolatey
# ---------------------------------------------------------------------------
Write-Host "Scanning Chocolatey..." -ForegroundColor Yellow
$chocoPackages = @()
if (Test-Cmd choco) {
    try {
        $chocoVersion = @(choco --version 2>&1)
        if ($LASTEXITCODE -ne 0 -or ($chocoVersion -join ' ') -notmatch '^\s*(\d+)\.') {
            throw 'Cannot determine Chocolatey version'
        }
        $localArgs = @(if ([int]$Matches[1] -lt 2) { '--local-only' })
        $chocoOutput = choco list @localArgs --limit-output 2>&1
        if ($LASTEXITCODE -eq 0) {
            foreach ($line in ($chocoOutput -split "`n" | Where-Object { $_ })) {
                $parts = $line -split '\|'
                if ($parts.Count -ge 2) {
                    $chocoPackages += [pscustomobject]@{
                        id      = $parts[0].Trim()
                        version = $parts[1].Trim()
                    }
                }
            }
            Write-Host "  ✓ Found $(@($chocoPackages | Where-Object { $_.id -ne 'chocolatey' }).Count) Chocolatey packages" -ForegroundColor Green
        } else {
            Add-AuditWarning "Chocolatey inventory failed (exit $LASTEXITCODE). Check choco list and run the audit again."
        }
    } catch {
        Add-AuditWarning 'Chocolatey inventory failed. Check choco and run the audit again.'
    }
    # Drop chocolatey itself - the install script bootstraps it
    $chocoPackages = $chocoPackages | Where-Object { $_.id -ne 'chocolatey' }
} else {
    Write-Host "  ⚠ choco not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Scoop
# ---------------------------------------------------------------------------
Write-Host "Scanning Scoop..." -ForegroundColor Yellow
$scoopExportRaw = $null
if (Test-Cmd scoop) {
    try {
        $scoopOutput = scoop export 2>&1
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($scoopOutput)) {
            # scoop export emits JSON in newer versions; older versions emit plain text
            try {
                $scoopExportRaw = $scoopOutput -join "`n" | ConvertFrom-Json
                $failedApps = @($scoopExportRaw.apps | Where-Object { $_.Info -match 'install failed' })
                if ($failedApps.Count) {
                    $names = ($failedApps | ForEach-Object { $_.Name }) -join ', '
                    $scoopExportRaw.apps = @($scoopExportRaw.apps | Where-Object { $_.Info -notmatch 'install failed' })
                    Add-AuditWarning "Scoop reported failed installs ($names). They were excluded; repair or remove them and audit again."
                }
                $appCount = if ($scoopExportRaw.apps) { $scoopExportRaw.apps.Count } else { 0 }
                Write-Host "  ✓ Found $appCount Scoop apps (JSON export)" -ForegroundColor Green
            } catch {
                # Plain-text fallback: store raw lines
                $scoopExportRaw = @{ raw = $scoopOutput }
                Write-Host "  ✓ Captured Scoop export (plain text)" -ForegroundColor Green
            }
        } else {
            Add-AuditWarning "Scoop export failed or was empty (exit $LASTEXITCODE). Check scoop and run the audit again."
        }
    } catch {
        Add-AuditWarning 'Scoop export failed. Check scoop and run the audit again.'
    }
} else {
    Write-Host "  ⚠ scoop not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# AppX / Microsoft Store
# ---------------------------------------------------------------------------
Write-Host "Scanning AppX / Microsoft Store..." -ForegroundColor Yellow
$appxPackages = @()
if (Test-Cmd Get-AppxPackage) {
    try {
        $appx = Get-AppxPackage -ErrorAction Stop
        if (-not $IncludeSystemAppx) {
            $appx = $appx | Where-Object {
                $_.SignatureKind -ne 'System' -and
                $_.IsFramework -ne $true -and
                $_.Publisher -notmatch 'CN=Microsoft Windows' -and
                $_.Name -notmatch '^(Microsoft\.(WindowsStore|DesktopAppInstaller|VCLibs|UI\.Xaml|NET\.))'
            }
        }
        foreach ($pkg in ($appx | Sort-Object Name, Version -Unique)) {
            $appxPackages += [pscustomobject]@{
                name              = $pkg.Name
                packageFamilyName = $pkg.PackageFamilyName
                version           = $pkg.Version.ToString()
                publisher         = $pkg.Publisher
            }
        }
        Write-Host "  ✓ Found $($appxPackages.Count) AppX packages (filtered)" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'AppX inventory failed. Check Get-AppxPackage and run the audit again.'
    }
} else {
    Write-Host "  ⚠ Get-AppxPackage not available - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# WSL
# ---------------------------------------------------------------------------
Write-Host "Scanning WSL distros..." -ForegroundColor Yellow
$wslDistros = @()
if (Test-Cmd wsl) {
    try {
        # wsl outputs UTF-16; capture and re-encode
        $prevEncoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [System.Text.Encoding]::Unicode
            $wslOutput = & wsl --list --verbose 2>&1
        } finally {
            [Console]::OutputEncoding = $prevEncoding
        }
        if ($LASTEXITCODE -ne 0) {
            # With no distros installed, wsl --list exits non-zero.
            if ((($wslOutput | Out-String) -replace "`0", '') -match 'no installed distributions') { $wslOutput = @() }
            else { throw 'wsl --list failed' }
        }

        $lines = ($wslOutput | Out-String) -split "`r?`n" | Where-Object { $_.Trim() }
        # Skip header line
        for ($i = 1; $i -lt $lines.Count; $i++) {
            $line = $lines[$i] -replace "`0", ""
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            # Format: "* Ubuntu  Running  2"
            $clean = $line.TrimStart('*').Trim()
            $parts = $clean -split '\s+'
            if ($parts.Count -ge 1 -and $parts[0] -and $ExcludeWslDistros -notcontains $parts[0]) {
                $wslDistros += [pscustomobject]@{
                    name     = $parts[0]
                    state    = if ($parts.Count -ge 2) { $parts[1] } else { $null }
                    version  = if ($parts.Count -ge 3) { [int]$parts[2] } else { $null }
                    isDefault = $line.StartsWith('*')
                }
            }
        }
        Write-Host "  ✓ Found $($wslDistros.Count) WSL distros" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'WSL inventory failed. Check wsl --list --verbose and run the audit again.'
    }
} else {
    Write-Host "  ⚠ wsl not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# PowerShell modules
# ---------------------------------------------------------------------------
Write-Host "Scanning PowerShell modules..." -ForegroundColor Yellow
$psModules = @()
try {
    $modules = Get-InstalledModule -ErrorAction Stop
    foreach ($m in $modules) {
        $psModules += [pscustomobject]@{
            name       = $m.Name
            version    = $m.Version.ToString()
            repository = $m.Repository
        }
    }
    Write-Host "  ✓ Found $($psModules.Count) installed PowerShell modules" -ForegroundColor Green
} catch {
    Add-AuditWarning 'PowerShell module inventory failed. Check Get-InstalledModule and run the audit again.'
}

# ---------------------------------------------------------------------------
# .NET SDKs
# ---------------------------------------------------------------------------
Write-Host "Scanning .NET SDKs..." -ForegroundColor Yellow
$dotnetSdks = @()
if (Test-Cmd dotnet) {
    try {
        $sdkLines = dotnet --list-sdks 2>&1
        if ($LASTEXITCODE -eq 0) {
            foreach ($line in ($sdkLines -split "`n" | Where-Object { $_ })) {
                if ($line -match '^(\S+)\s+\[(.+)\]$') {
                    $dotnetSdks += [pscustomobject]@{
                        version = $Matches[1]
                    }
                }
            }
            Write-Host "  ✓ Found $($dotnetSdks.Count) .NET SDKs" -ForegroundColor Green
        } else { Add-AuditWarning ".NET SDK inventory failed (exit $LASTEXITCODE). Check dotnet --list-sdks." }
    } catch {
        Add-AuditWarning '.NET SDK inventory failed. Check dotnet --list-sdks.'
    }
} else {
    Write-Host "  ⚠ dotnet not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Global npm packages
# ---------------------------------------------------------------------------
Write-Host "Scanning global npm packages..." -ForegroundColor Yellow
$npmPackages = @()
if (Test-Cmd npm) {
    try {
        $npmJson = npm list -g --depth=0 --json 2>$null | Out-String
        $npmExit = $LASTEXITCODE
        # npm exits 1 when it finds dependency problems, but still prints the list.
        if ($npmExit -ne 0 -and -not $npmJson.Trim()) { throw 'npm list failed' }
        if ($npmJson.Trim()) {
            $npmData = $npmJson | ConvertFrom-Json
            if ($npmExit -ne 0) {
                Add-AuditWarning "npm reported problems with global packages (exit $npmExit). They are listed anyway; run npm list -g --depth=0 to see the problems."
            }
            if ($npmData.dependencies) {
                foreach ($prop in $npmData.dependencies.PSObject.Properties) {
                    $npmPackages += [pscustomobject]@{
                        name    = $prop.Name
                        version = $prop.Value.version
                    }
                }
            }
        }
        Write-Host "  ✓ Found $($npmPackages.Count) global npm packages" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'Global npm inventory failed. Check npm list -g --depth=0 and run the audit again.'
    }
} else {
    Write-Host "  ⚠ npm not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# pip user packages
# ---------------------------------------------------------------------------
Write-Host "Scanning pip user packages..." -ForegroundColor Yellow
$pipPackages = @()
$pipCmd = if (Test-Cmd pip) { 'pip' } elseif (Test-Cmd pip3) { 'pip3' } else { $null }
if ($pipCmd) {
    try {
        $pipJson = & $pipCmd list --user --format json 2>$null | Out-String
        if ($LASTEXITCODE -ne 0 -and $env:PYTHONPATH) {
            $pythonPath = $env:PYTHONPATH
            try {
                Remove-Item Env:PYTHONPATH
                $pipJson = & $pipCmd list --user --format json 2>$null | Out-String
                if ($LASTEXITCODE -eq 0) {
                    Add-AuditWarning 'pip failed with PYTHONPATH set. Its user packages were listed without PYTHONPATH; check your Python environment.'
                }
            } finally {
                $env:PYTHONPATH = $pythonPath
            }
        }
        if ($LASTEXITCODE -ne 0) { throw 'pip list failed' }
        if ($pipJson) {
            $pipData = $pipJson | ConvertFrom-Json
            foreach ($p in $pipData) {
                $pipPackages += [pscustomobject]@{
                    name    = $p.name
                    version = $p.version
                }
            }
        }
        Write-Host "  ✓ Found $($pipPackages.Count) pip --user packages" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'pip user inventory failed. Check pip list --user and run the audit again.'
    }
} else {
    Write-Host "  ⚠ pip not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Visual Studio Code extensions
# ---------------------------------------------------------------------------
Write-Host "Scanning Visual Studio Code extensions..." -ForegroundColor Yellow
$codeExtensions = @()
if (Test-Cmd code) {
    try {
        $codeOutput = @(code --list-extensions 2>&1)
        if ($LASTEXITCODE -ne 0) { throw 'code --list-extensions failed' }
        $codeExtensions = @($codeOutput | Where-Object { $_ -is [string] -and $_.Trim() } | Sort-Object -Unique)
        Write-Host "  ✓ Found $($codeExtensions.Count) Visual Studio Code extensions" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'Visual Studio Code extension inventory failed. Check code --list-extensions and run the audit again.'
    }
} else {
    Write-Host "  ⚠ code not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Visual Studio (via vswhere)
# ---------------------------------------------------------------------------
Write-Host "Scanning Visual Studio installations..." -ForegroundColor Yellow
$vsInstalls = @()
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
if (Test-Path $vswhere) {
    try {
        $vsJson = & $vswhere -all -prerelease -format json -include packages 2>$null | Out-String
        if ($LASTEXITCODE -ne 0) { throw 'vswhere failed' }
        if ($vsJson) {
            $instances = $vsJson | ConvertFrom-Json
            foreach ($vs in $instances) {
                $workloads = @()
                if ($vs.packages) {
                    $workloads = $vs.packages |
                        Where-Object { $_.type -eq 'Workload' } |
                        ForEach-Object { $_.id }
                }
                $vsInstalls += [pscustomobject]@{
                    productId    = $vs.productId
                    channelId    = $vs.channelId
                    displayName  = $vs.displayName
                    version      = $vs.installationVersion
                    workloads    = $workloads
                }
            }
        }
        Write-Host "  ✓ Found $($vsInstalls.Count) Visual Studio installations" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'Visual Studio inventory failed. Check vswhere and run the audit again.'
    }
} else {
    Write-Host "  ⚠ vswhere not found - skipping" -ForegroundColor Yellow
}

# ---------------------------------------------------------------------------
# Windows Optional Features
# ---------------------------------------------------------------------------
Write-Host "Scanning Windows Optional Features..." -ForegroundColor Yellow
$windowsFeatures = @()
try {
    $features = Get-WindowsOptionalFeature -Online -ErrorAction Stop |
        Where-Object { $_.State -eq 'Enabled' }
    foreach ($f in $features) {
        $windowsFeatures += $f.FeatureName
    }
    Write-Host "  ✓ Found $($windowsFeatures.Count) enabled Windows features" -ForegroundColor Green
} catch {
    try {
        $features = @(Get-CimInstance -ClassName Win32_OptionalFeature -ErrorAction Stop)
        if (-not $features.Count -or @($features | Where-Object { $_.InstallState -notin 1, 2, 3 }).Count) {
            throw 'Optional feature state is unavailable'
        }
        $windowsFeatures = @($features | Where-Object InstallState -eq 1 | ForEach-Object Name)
        Write-Host "  ✓ Found $($windowsFeatures.Count) enabled Windows features (WMI)" -ForegroundColor Green
    } catch {
        Add-AuditWarning 'Windows features could not be inventoried. Run the audit in an elevated shell.'
    }
}

# ---------------------------------------------------------------------------
# Portable tools (only when -PortableFolder is given)
# ---------------------------------------------------------------------------

# Subsystem 3 in the PE header is a console program. GUI programs (2) would open
# windows if we ran them to ask for a version.
function Test-ConsoleExe {
    param([string]$Path)
    try {
        $fs = [IO.File]::OpenRead($Path)
        try {
            $br = [IO.BinaryReader]::new($fs)
            $fs.Position = 0x3C
            $peOffset = $br.ReadInt32()
            # "PE\0\0" (4) + COFF header (20) + Subsystem at 68 in the optional header
            $fs.Position = $peOffset + 4 + 20 + 68
            return $br.ReadUInt16() -eq 3
        } finally { $fs.Dispose() }
    } catch { return $false }
}

# Runs an executable with one argument, no stdin and a time limit, and returns the
# first line it prints - or $null if it fails, hangs or prints nothing.
function Get-FirstOutputLine {
    param([string]$Exe, [string]$Argument, [int]$TimeoutMs = 5000)
    try {
        $psi = [Diagnostics.ProcessStartInfo]::new($Exe, $Argument)
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $proc = [Diagnostics.Process]::Start($psi)
        $proc.StandardInput.Close()
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $null = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill($true) } catch {}
            return $null
        }
        if ($proc.ExitCode -ne 0) { return $null }
        return ($stdout.Result -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    } catch { return $null }
}

$portableTools = @()
if ($PortableFolder) {
    Write-Host "Scanning portable tools in $PortableFolder..." -ForegroundColor Yellow
    if (Test-Path -LiteralPath $PortableFolder) {
        foreach ($folder in (Get-ChildItem -LiteralPath $PortableFolder -Directory -ErrorAction SilentlyContinue)) {
            $entry = [ordered]@{
                name        = $folder.Name
                executable  = $null
                version     = $null
                versionFrom = $null
            }

            # The .exe named like its folder, or else the first one at the top level.
            $exes = @(Get-ChildItem -LiteralPath $folder.FullName -Filter *.exe -File -ErrorAction SilentlyContinue)
            if ($exes.Count) {
                $exe = $exes | Where-Object { $_.BaseName -ieq $folder.Name } | Select-Object -First 1
                if (-not $exe) { $exe = $exes[0] }
                $entry.executable = $exe.Name

                $fileVersion = $exe.VersionInfo.ProductVersion
                if (-not $fileVersion) { $fileVersion = $exe.VersionInfo.FileVersion }
                if ($fileVersion) {
                    $entry.version = $fileVersion.Trim()
                    $entry.versionFrom = 'fileversion'
                } elseif ($ProbeVersions -and (Test-ConsoleExe $exe.FullName)) {
                    foreach ($flag in @('--version', '-v')) {
                        $line = Get-FirstOutputLine $exe.FullName $flag
                        if ($line -and $line -notmatch 'usage|unknown|invalid') {
                            $entry.version = $line.Trim()
                            $entry.versionFrom = $flag
                            break
                        }
                    }
                }
            }
            $portableTools += [pscustomobject]$entry
        }
        Write-Host "  ✓ Found $($portableTools.Count) portable tools" -ForegroundColor Green
    } else {
        Add-AuditWarning 'The requested portable tools folder does not exist. Check -PortableFolder and audit again.'
    }
}

# ---------------------------------------------------------------------------
# Add/Remove Programs (uninstall registry)
# ---------------------------------------------------------------------------
Write-Host "Scanning Add/Remove Programs..." -ForegroundColor Yellow
$addRemoveAll = @()
$uninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
)
foreach ($root in $uninstallRoots) {
    if (-not (Test-Path $root)) { continue }
    Get-ChildItem $root -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $props = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
            if ($props -and $props.DisplayName -and -not $props.SystemComponent -and -not $props.ParentKeyName) {
                # Name, publisher and version only: install and uninstall paths
                # describe this machine and have no use on the next one.
                $addRemoveAll += [pscustomobject]@{
                    displayName    = $props.DisplayName
                    publisher      = $props.Publisher
                    displayVersion = $props.DisplayVersion
                }
            }
        } catch {}
    }
}

# Names a package manager already covers, normalised to lowercase letters and
# digits. Both the whole id and its last segment count, so winget's
# "Microsoft.VisualStudioCode" covers "Microsoft Visual Studio Code" and
# "Visual Studio Code". A vendor prefix never counts by itself - otherwise one
# Microsoft Store app would hide every Microsoft program.
$covered = [System.Collections.Generic.HashSet[string]]::new()
function Add-Covered {
    param([string]$Id)
    if (-not $Id) { return }
    foreach ($part in @($Id, ($Id -split '\.')[-1])) {
        $n = Get-NormalizedToken $part
        if ($n) { [void]$covered.Add($n) }
    }
}
foreach ($pkg in $wingetPackages) { Add-Covered $pkg.id }
foreach ($pkg in $chocoPackages)  { Add-Covered $pkg.id }
if ($scoopExportRaw -and $scoopExportRaw.apps) {
    foreach ($a in $scoopExportRaw.apps) { Add-Covered $a.Name }
}
foreach ($pkg in $appxPackages) { Add-Covered $pkg.name }

# An entry is covered when its name equals a covered token, or contains one of six
# characters or more ("Docker Desktop 4.30" contains "dockerdesktop"). Shorter
# tokens must match exactly, so choco's "git" does not hide "GitHub Desktop".
# When in doubt the entry stays in the manual list: a spare line in a report costs
# less than an app nobody reinstalls.
$manualAddRemove = @()
foreach ($entry in $addRemoveAll) {
    if (@($ExcludeAddRemove | Where-Object { $entry.displayName -match $_ }).Count) { continue }

    $normalizedName = Get-NormalizedToken $entry.displayName
    $matched = $covered.Contains($normalizedName)
    if (-not $matched) {
        foreach ($token in $covered) {
            if ($token.Length -ge 6 -and $normalizedName.Contains($token)) { $matched = $true; break }
        }
    }
    if (-not $matched) {
        $manualAddRemove += $entry
    }
}
Write-Host "  ✓ Found $($addRemoveAll.Count) Add/Remove entries ($($manualAddRemove.Count) not covered by package managers)" -ForegroundColor Green

# ---------------------------------------------------------------------------
# Build manifest
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "Generating install list..." -ForegroundColor Yellow

# Only what Install-WindowsSetup.ps1 installs. Store apps, Visual Studio, .NET
# SDKs, portable tools and Add/Remove leftovers go in the manual report instead.
# Lists are sorted and written one item per line, for reviewing and deleting.
$scoopForList = $null
if ($scoopExportRaw.apps -or $scoopExportRaw.buckets) {
    $scoopForList = [ordered]@{
        buckets = @($scoopExportRaw.buckets | Sort-Object Name)
        apps    = @($scoopExportRaw.apps | Sort-Object Name)
    }
} elseif ($scoopExportRaw) {
    $scoopForList = $scoopExportRaw
}

$manifest = [ordered]@{
    about = 'Made by box-setup windows/Audit-WindowsSetup.ps1. One package per line: delete the line of any you do not want, then pass this file to Install-WindowsSetup.ps1 (try -DryRun first). Things to install by hand are in the MANUAL-INSTALL report made alongside it.'
    metadata = [ordered]@{
        generated  = (Get-Date -Format 'yyyy-MM-dd')
        os_version = [Environment]::OSVersion.VersionString
    }
    audit_warnings     = @($auditWarnings)
    winget             = @($wingetPackages | Sort-Object id)
    choco              = @($chocoPackages | Sort-Object id)
    scoop              = $scoopForList
    powershell_modules = @($psModules | Sort-Object name)
    npm_global         = @($npmPackages | Sort-Object name)
    pip_user           = @($pipPackages | Sort-Object name)
    vscode_extensions  = @($codeExtensions)
    wsl                = @($wslDistros | ForEach-Object { [ordered]@{ name = $_.name; version = $_.version; isDefault = $_.isDefault } })
    windows_features   = @($windowsFeatures | Sort-Object)
}

ConvertTo-ReviewableJson $manifest | Set-Content -Path $installListPath -Encoding UTF8 -ErrorAction Stop
Write-Host "  ✓ Saved to: $installListPath" -ForegroundColor Green

# ---------------------------------------------------------------------------
# MANUAL-INSTALL.md
# ---------------------------------------------------------------------------
Write-Host "Generating manual-install document..." -ForegroundColor Yellow

$md = @"
# Windows Manual Install

Generated: $timestamp

The install script automates winget, Chocolatey, Scoop, WSL, PowerShell modules,
global npm/pip packages, Visual Studio Code extensions, and Windows Optional
Features. The items below need human attention on the new machine.

"@

if ($auditWarnings.Count) {
    $md += "`n## Audit incomplete`n`n"
    foreach ($warning in $auditWarnings) { $md += "- $warning`n" }
    $md += "`n"
}

if ($manualAddRemove.Count -gt 0) {
    $md += @"

## Add/Remove Programs (no package manager match)

These were detected via the Windows uninstall registry but were not matched to
winget, Chocolatey, Scoop, or AppX. They may have been installed directly, or
the audit may not have matched them. Check for a package before reinstalling.

| Display Name | Publisher | Version |
| --- | --- | --- |
"@
    foreach ($entry in ($manualAddRemove | Sort-Object displayName)) {
        $name = ($entry.displayName -replace '\|', '\|')
        $pub  = (($entry.publisher) -replace '\|', '\|')
        $ver  = (($entry.displayVersion) -replace '\|', '\|')
        $md += "`n| $name | $pub | $ver |"
    }
    $md += "`n"
}

if ($portableTools.Count -gt 0) {
    $md += @"

## Portable tools

These tools have no installer or package manager. Copy the folder over from the
old machine, or download each tool again from its release page.

| Folder | Executable | Version | Source |
| --- | --- | --- | --- |
"@
    foreach ($app in ($portableTools | Sort-Object name)) {
        $md += "`n| $($app.name) | $($app.executable) | $($app.version) | $($app.versionFrom) |"
    }
    $md += "`n"
}

if ($vsInstalls.Count -gt 0) {
    $md += @"

## Visual Studio installations

Reinstall via the Visual Studio Installer using the workload IDs below
(or pass them to ``vs_installer.exe modify --add``).

"@
    foreach ($vs in $vsInstalls) {
        $md += "`n### $($vs.displayName) $($vs.version)`n"
        $md += "`n- Product ID: ``$($vs.productId)```n"
        $md += "- Channel ID: ``$($vs.channelId)```n"
        if ($vs.workloads -and $vs.workloads.Count -gt 0) {
            $md += "- Workloads:`n"
            foreach ($w in $vs.workloads) { $md += "  - ``$w```n" }
        }
    }
}

if ($appxPackages.Count -gt 0) {
    $md += @"

## Microsoft Store apps (AppX)

The install script does not reinstall Store apps. Either install via winget
(``winget install --id <id>``) or open the Store and search by name.

"@
    foreach ($pkg in ($appxPackages | Sort-Object name)) {
        $md += "- $($pkg.name) ($($pkg.version))`n"
    }
}

if ($dotnetSdks.Count -gt 0) {
    $md += @"

## .NET SDKs

Install the ones you still need with winget, e.g.
``winget install Microsoft.DotNet.SDK.8``.

"@
    foreach ($sdk in ($dotnetSdks | Sort-Object { [version]($_.version -replace '-.*$', '') })) {
        $md += "- $($sdk.version)`n"
    }
}

if ($wslDistros.Count -gt 0) {
    $md += @"

## WSL distros

The install script will run ``wsl --install -d <name>`` for each entry, which
provisions a fresh distro. **User data inside each distro is not migrated** —
back up files from each distro's home directory separately.

"@
    foreach ($d in $wslDistros) {
        $md += "- $($d.name) (WSL $($d.version))`n"
    }
}

Set-Content -Path $manualInstallPath -Value $md -Encoding UTF8 -ErrorAction Stop
Write-Host "  ✓ Saved to: $manualInstallPath" -ForegroundColor Green

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
Write-Host ""
if ($auditWarnings.Count) {
    Write-Host "=== Audit Incomplete ===" -ForegroundColor Yellow
} else {
    Write-Host "=== Audit Complete ===" -ForegroundColor Cyan
}
Write-Host ""
Write-Host "Install list (share this): $installListPath" -ForegroundColor White
Write-Host "Manual list (keep local):  $manualInstallPath" -ForegroundColor White
Write-Host ""
Write-Host "Counts:" -ForegroundColor White
Write-Host "  winget packages:        $($wingetPackages.Count)" -ForegroundColor Gray
Write-Host "  Chocolatey packages:    $($chocoPackages.Count)" -ForegroundColor Gray
Write-Host "  Scoop apps:             $(if ($scoopExportRaw.apps) { $scoopExportRaw.apps.Count } else { 0 })" -ForegroundColor Gray
Write-Host "  AppX packages:          $($appxPackages.Count)" -ForegroundColor Gray
Write-Host "  WSL distros:            $($wslDistros.Count)" -ForegroundColor Gray
Write-Host "  PowerShell modules:     $($psModules.Count)" -ForegroundColor Gray
Write-Host "  .NET SDKs:              $($dotnetSdks.Count)" -ForegroundColor Gray
Write-Host "  npm global packages:    $($npmPackages.Count)" -ForegroundColor Gray
Write-Host "  pip --user packages:    $($pipPackages.Count)" -ForegroundColor Gray
Write-Host "  VS Code extensions:     $($codeExtensions.Count)" -ForegroundColor Gray
Write-Host "  Visual Studio installs: $($vsInstalls.Count)" -ForegroundColor Gray
Write-Host "  Windows features:       $($windowsFeatures.Count)" -ForegroundColor Gray
Write-Host "  Portable tools:         $($portableTools.Count)" -ForegroundColor Gray
Write-Host "  Manual Add/Remove:      $($manualAddRemove.Count)" -ForegroundColor Gray
if ($auditWarnings.Count) {
    Write-Host "`nAudit incomplete:" -ForegroundColor Red
    foreach ($warning in $auditWarnings) { Write-Host "  - $warning" -ForegroundColor Yellow }
    exit 1
}
