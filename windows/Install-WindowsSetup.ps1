#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Automates software installation on Windows from audit file.

.DESCRIPTION
    Reads an install-list-<date>.json made by Audit-WindowsSetup.ps1 (after you have
    reviewed it and deleted what you do not want) and:
      - Bootstraps Chocolatey and Scoop if missing
      - Installs winget packages (winget import semantics)
      - Installs Chocolatey packages
      - Installs Scoop apps + buckets
      - Installs PowerShell modules (Install-Module installs only)
      - Installs global npm packages and pip --user packages
      - Installs Visual Studio Code extensions
      - Provisions WSL distros (data NOT migrated)
      - Enables Windows Optional Features (admin required)

    Visual Studio, AppX/Store apps, portable tools and unmatched Add/Remove
    entries are listed for manual handling - see MANUAL-INSTALL-<date>.md.
    Any incomplete-audit warnings in the install list are shown before installing.

    Chocolatey and Windows features need an elevated shell; the Scoop installer
    refuses to run in one. On a new machine run this twice: once as Administrator
    with -SkipScoop, then once as yourself with -SkipChoco -SkipFeatures.

.PARAMETER InstallListPath
    Path to the install-list-<date>.json file.

.PARAMETER DryRun
    Show what would be installed without making changes.

.PARAMETER SkipWinget
.PARAMETER SkipChoco
.PARAMETER SkipScoop
.PARAMETER SkipPSModules
.PARAMETER SkipNpm
.PARAMETER SkipPip
.PARAMETER SkipVSCode
.PARAMETER SkipWsl
.PARAMETER SkipFeatures

.EXAMPLE
    ./Install-WindowsSetup.ps1 -InstallListPath ./install-list-2026-05-08.json -SkipScoop   # elevated
    ./Install-WindowsSetup.ps1 -InstallListPath ./install-list-2026-05-08.json -SkipChoco -SkipFeatures

.EXAMPLE
    ./Install-WindowsSetup.ps1 -InstallListPath ./install-list-2026-05-08.json -DryRun
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$InstallListPath,

    [switch]$DryRun,
    [switch]$SkipWinget,
    [switch]$SkipChoco,
    [switch]$SkipScoop,
    [switch]$SkipPSModules,
    [switch]$SkipNpm,
    [switch]$SkipPip,
    [switch]$SkipVSCode,
    [switch]$SkipWsl,
    [switch]$SkipFeatures
)

$ErrorActionPreference = "Continue"

if (-not $IsWindows) {
    Write-Warning "This script is designed for Windows."
}

Write-Host "=== Windows Setup Installation Script ===" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path $InstallListPath)) {
    Write-Error "Install list not found: $InstallListPath"
    exit 1
}

Write-Host "Loading install list from: $InstallListPath" -ForegroundColor Yellow
try {
    $installList = Get-Content -Path $InstallListPath -Raw | ConvertFrom-Json
} catch {
    Write-Error "Failed to parse install list: $_"
    exit 1
}

Write-Host "✓ Install list loaded" -ForegroundColor Green
Write-Host "  Audited on: $($installList.metadata.os_version)" -ForegroundColor Gray
Write-Host "  Generated: $($installList.metadata.generated)" -ForegroundColor Gray
Write-Host ""

if ($installList.audit_warnings) {
    Write-Host "⚠ This audit was incomplete:" -ForegroundColor Yellow
    foreach ($warning in $installList.audit_warnings) { Write-Host "  - $warning" -ForegroundColor Yellow }
    Write-Host ""
}

if ($DryRun) {
    Write-Host "=== DRY RUN MODE - No changes will be made ===" -ForegroundColor Magenta
    Write-Host ""
}

function Test-Cmd {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Test-IsAdmin {
    if (-not $IsWindows) { return $false }
    $id = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    return ([System.Security.Principal.WindowsPrincipal]::new($id)).IsInRole(
        [System.Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

# ---------------------------------------------------------------------------
# Bootstrap package managers
# ---------------------------------------------------------------------------
if (-not $SkipChoco -and -not (Test-Cmd choco) -and -not $DryRun) {
    if ($installList.choco -and $installList.choco.Count -gt 0) {
        Write-Host "Installing Chocolatey..." -ForegroundColor Yellow
        if (-not (Test-IsAdmin)) {
            Write-Host "  ⚠ Chocolatey install requires admin - skipping bootstrap" -ForegroundColor Yellow
        } else {
            try {
                Set-ExecutionPolicy Bypass -Scope Process -Force
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
                Invoke-Expression ((New-Object System.Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))
                $env:Path = [System.Environment]::GetEnvironmentVariable("Path","Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path","User")
                Write-Host "  ✓ Chocolatey installed" -ForegroundColor Green
            } catch {
                Write-Host "  ✗ Chocolatey install failed: $_" -ForegroundColor Red
            }
        }
    }
}

if (-not $SkipScoop -and -not (Test-Cmd scoop) -and -not $DryRun) {
    if ($installList.scoop) {
        if (Test-IsAdmin) {
            Write-Host "⚠ Scoop will not install from an elevated shell - run this again as yourself with -SkipChoco -SkipFeatures" -ForegroundColor Yellow
        } else {
            Write-Host "Installing Scoop..." -ForegroundColor Yellow
            try {
                Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
                Invoke-RestMethod -Uri https://get.scoop.sh | Invoke-Expression
                Write-Host "  ✓ Scoop installed" -ForegroundColor Green
            } catch {
                Write-Host "  ✗ Scoop install failed: $_" -ForegroundColor Red
            }
        }
    }
}

# ---------------------------------------------------------------------------
# winget
# ---------------------------------------------------------------------------
if (-not $SkipWinget -and $installList.winget -and $installList.winget.Count -gt 0) {
    Write-Host "=== Installing winget Packages ===" -ForegroundColor Cyan
    Write-Host "Found $($installList.winget.Count) winget packages" -ForegroundColor Gray
    Write-Host ""

    if (-not (Test-Cmd winget)) {
        Write-Host "✗ winget not found - install App Installer from the Microsoft Store" -ForegroundColor Red
    } else {
        foreach ($pkg in $installList.winget) {
            Write-Host "  • $($pkg.id)" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: winget install --id $($pkg.id) --silent --accept-package-agreements --accept-source-agreements" -ForegroundColor Magenta
                continue
            }

            # winget's exit code says whether it found the package; its table
            # output truncates long IDs, so matching the text is unreliable.
            $sourceArgs = if ($pkg.source) { @('--source', $pkg.source) } else { @() }
            $null = winget list --id $pkg.id --exact @sourceArgs --accept-source-agreements 2>$null
            if ($LASTEXITCODE -eq 0) {
                Write-Host "    ✓ Already installed" -ForegroundColor Gray
            } else {
                try {
                    $output = winget install --id $pkg.id --exact @sourceArgs --silent --accept-package-agreements --accept-source-agreements 2>&1
                    if ($LASTEXITCODE -eq 0) {
                        Write-Host "    ✓ Installed" -ForegroundColor Green
                    } else {
                        Write-Host "    ✗ Failed (exit $LASTEXITCODE)" -ForegroundColor Red
                        Write-Host "    Output: $output" -ForegroundColor DarkGray
                    }
                } catch {
                    Write-Host "    ✗ Error: $_" -ForegroundColor Red
                }
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Chocolatey
# ---------------------------------------------------------------------------
if (-not $SkipChoco -and $installList.choco -and $installList.choco.Count -gt 0) {
    Write-Host "=== Installing Chocolatey Packages ===" -ForegroundColor Cyan
    Write-Host "Found $($installList.choco.Count) Chocolatey packages" -ForegroundColor Gray
    Write-Host ""

    if (-not (Test-Cmd choco)) {
        Write-Host "✗ choco not found - skipping" -ForegroundColor Red
    } else {
        $chocoVersion = @(choco --version 2>&1)
        if ($LASTEXITCODE -ne 0 -or ($chocoVersion -join ' ') -notmatch '^\s*(\d+)\.') {
            Write-Host "✗ Cannot determine Chocolatey version - skipping" -ForegroundColor Red
            $chocoListArgs = $null
        } else {
            $chocoListArgs = if ([int]$Matches[1] -lt 2) { @('--local-only', '--limit-output') } else { @('--limit-output') }
        }
        foreach ($pkg in $installList.choco) {
            if (-not $chocoListArgs) { break }
            Write-Host "  • $($pkg.id)" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: choco install $($pkg.id) -y" -ForegroundColor Magenta
                continue
            }

            $installed = choco list @chocoListArgs 2>$null | Select-String -Pattern "^$([regex]::Escape($pkg.id))\|" -Quiet
            if ($LASTEXITCODE -ne 0) {
                Write-Host "    ✗ Could not check installed Chocolatey packages (exit $LASTEXITCODE) - stopping this channel" -ForegroundColor Red
                break
            }
            if ($installed) {
                Write-Host "    ✓ Already installed" -ForegroundColor Gray
            } else {
                try {
                    $output = choco install $pkg.id -y --no-progress 2>&1
                    if ($LASTEXITCODE -eq 0) {
                        Write-Host "    ✓ Installed" -ForegroundColor Green
                    } else {
                        Write-Host "    ✗ Failed (exit $LASTEXITCODE)" -ForegroundColor Red
                        Write-Host "    Output: $output" -ForegroundColor DarkGray
                    }
                } catch {
                    Write-Host "    ✗ Error: $_" -ForegroundColor Red
                }
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Scoop
# ---------------------------------------------------------------------------
if (-not $SkipScoop -and $installList.scoop) {
    Write-Host "=== Installing Scoop Apps ===" -ForegroundColor Cyan
    Write-Host ""

    if (-not (Test-Cmd scoop)) {
        Write-Host "✗ scoop not found - skipping" -ForegroundColor Red
    } else {
        # If we captured a JSON export, use 'scoop import' against a temp file
        if ($installList.scoop.apps -or $installList.scoop.buckets) {
            if ($DryRun) {
                Write-Host "[DRY RUN] Would run: scoop import <temp file>" -ForegroundColor Magenta
            } else {
                $tmp = New-TemporaryFile
                try {
                    $installList.scoop | ConvertTo-Json -Depth 10 | Set-Content -Path $tmp.FullName -Encoding UTF8
                    & scoop import $tmp.FullName
                    if ($LASTEXITCODE -eq 0) {
                        Write-Host "  ✓ scoop import complete" -ForegroundColor Green
                    } else {
                        Write-Host "  ✗ scoop import exited $LASTEXITCODE" -ForegroundColor Red
                    }
                } finally {
                    Remove-Item $tmp.FullName -ErrorAction SilentlyContinue
                }
            }
        } elseif ($installList.scoop.raw) {
            Write-Host "  Plain-text scoop export captured - install manually:" -ForegroundColor Yellow
            $installList.scoop.raw | ForEach-Object { Write-Host "    $_" -ForegroundColor Gray }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# PowerShell modules
# ---------------------------------------------------------------------------
if (-not $SkipPSModules -and $installList.powershell_modules -and $installList.powershell_modules.Count -gt 0) {
    Write-Host "=== Installing PowerShell Modules ===" -ForegroundColor Cyan
    Write-Host "Found $($installList.powershell_modules.Count) modules" -ForegroundColor Gray
    Write-Host ""

    foreach ($m in $installList.powershell_modules) {
        Write-Host "  • $($m.name) ($($m.version))" -ForegroundColor White
        if ($DryRun) {
            Write-Host "    [DRY RUN] Would run: Install-Module -Name $($m.name) -Force -AllowClobber" -ForegroundColor Magenta
            continue
        }

        $installed = Get-InstalledModule -Name $m.name -ErrorAction SilentlyContinue
        if ($installed) {
            Write-Host "    ✓ Already installed" -ForegroundColor Gray
        } else {
            try {
                Install-Module -Name $m.name -Force -AllowClobber -Scope CurrentUser -ErrorAction Stop
                Write-Host "    ✓ Installed" -ForegroundColor Green
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Global npm packages
# ---------------------------------------------------------------------------
if (-not $SkipNpm -and $installList.npm_global -and $installList.npm_global.Count -gt 0) {
    Write-Host "=== Installing Global npm Packages ===" -ForegroundColor Cyan
    Write-Host ""

    if (-not (Test-Cmd npm)) {
        Write-Host "✗ npm not found - install Node.js first" -ForegroundColor Red
    } else {
        # npm and corepack come with Node.js itself.
        foreach ($p in @($installList.npm_global | Where-Object { $_.name -notin 'npm', 'corepack' })) {
            Write-Host "  • $($p.name)" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: npm install -g $($p.name)" -ForegroundColor Magenta
                continue
            }
            try {
                npm install -g $p.name 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "    ✓ Installed" -ForegroundColor Green
                } else {
                    Write-Host "    ✗ Failed (exit $LASTEXITCODE)" -ForegroundColor Red
                }
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# pip --user packages
# ---------------------------------------------------------------------------
if (-not $SkipPip -and $installList.pip_user -and $installList.pip_user.Count -gt 0) {
    Write-Host "=== Installing pip --user Packages ===" -ForegroundColor Cyan
    Write-Host ""

    $pipCmd = if (Test-Cmd pip) { 'pip' } elseif (Test-Cmd pip3) { 'pip3' } else { $null }
    if (-not $pipCmd) {
        Write-Host "✗ pip not found - install Python first" -ForegroundColor Red
    } else {
        foreach ($p in $installList.pip_user) {
            Write-Host "  • $($p.name)" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: $pipCmd install --user $($p.name)" -ForegroundColor Magenta
                continue
            }
            try {
                & $pipCmd install --user $p.name 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "    ✓ Installed" -ForegroundColor Green
                } else {
                    Write-Host "    ✗ Failed (exit $LASTEXITCODE)" -ForegroundColor Red
                }
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Visual Studio Code extensions
# ---------------------------------------------------------------------------
if (-not $SkipVSCode -and $installList.vscode_extensions -and $installList.vscode_extensions.Count -gt 0) {
    Write-Host "=== Installing Visual Studio Code Extensions ===" -ForegroundColor Cyan
    Write-Host ""

    if (-not (Test-Cmd code)) {
        Write-Host "✗ code not found - install Visual Studio Code and add it to PATH first" -ForegroundColor Red
    } else {
        foreach ($extension in $installList.vscode_extensions) {
            Write-Host "  • $extension" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: code --install-extension $extension" -ForegroundColor Magenta
                continue
            }
            try {
                $output = @(code --install-extension $extension 2>&1)
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "    ✓ Installed" -ForegroundColor Green
                } else {
                    Write-Host "    ✗ Failed (exit $LASTEXITCODE): $output" -ForegroundColor Red
                }
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# WSL
# ---------------------------------------------------------------------------
if (-not $SkipWsl -and $installList.wsl -and $installList.wsl.Count -gt 0) {
    Write-Host "=== Provisioning WSL Distros ===" -ForegroundColor Cyan
    Write-Host "User data is NOT migrated - distros are provisioned fresh" -ForegroundColor Yellow
    Write-Host ""

    if (-not (Test-Cmd wsl)) {
        Write-Host "✗ wsl not found - enable the WSL Windows feature first" -ForegroundColor Red
    } else {
        foreach ($d in $installList.wsl) {
            Write-Host "  • $($d.name) (WSL $($d.version))" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: wsl --install -d $($d.name)" -ForegroundColor Magenta
                continue
            }
            try {
                & wsl --install -d $d.name --no-launch 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "    ✓ Provisioned (launch the distro to finish setup)" -ForegroundColor Green
                } else {
                    Write-Host "    ✗ Failed (exit $LASTEXITCODE) - distro may already exist" -ForegroundColor Yellow
                }
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Windows Optional Features
# ---------------------------------------------------------------------------
if (-not $SkipFeatures -and $installList.windows_features -and $installList.windows_features.Count -gt 0) {
    Write-Host "=== Enabling Windows Optional Features ===" -ForegroundColor Cyan
    Write-Host "Found $($installList.windows_features.Count) features (admin required)" -ForegroundColor Gray
    Write-Host ""

    if (-not (Test-IsAdmin) -and -not $DryRun) {
        Write-Host "✗ Not running as admin - skipping feature enablement" -ForegroundColor Red
    } else {
        foreach ($f in $installList.windows_features) {
            Write-Host "  • $f" -ForegroundColor White
            if ($DryRun) {
                Write-Host "    [DRY RUN] Would run: Enable-WindowsOptionalFeature -Online -FeatureName $f -All -NoRestart" -ForegroundColor Magenta
                continue
            }
            try {
                $current = Get-WindowsOptionalFeature -Online -FeatureName $f -ErrorAction SilentlyContinue
                if ($current -and $current.State -eq 'Enabled') {
                    Write-Host "    ✓ Already enabled" -ForegroundColor Gray
                } else {
                    Enable-WindowsOptionalFeature -Online -FeatureName $f -All -NoRestart -ErrorAction Stop | Out-Null
                    Write-Host "    ✓ Enabled" -ForegroundColor Green
                }
            } catch {
                Write-Host "    ✗ Error: $_" -ForegroundColor Red
            }
        }
    }
    Write-Host ""
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
Write-Host "=== Installation Complete ===" -ForegroundColor Cyan
Write-Host ""

if ($DryRun) {
    Write-Host "This was a dry run. No changes were made." -ForegroundColor Magenta
    Write-Host "Run without -DryRun to perform actual installation." -ForegroundColor Yellow
} else {
    Write-Host "Manual handling still required for:" -ForegroundColor Yellow
    Write-Host "  - Visual Studio installations (see MANUAL-INSTALL-*.md)" -ForegroundColor Gray
    Write-Host "  - Microsoft Store / AppX apps" -ForegroundColor Gray
    Write-Host "  - Portable tools" -ForegroundColor Gray
    Write-Host "  - Add/Remove entries with no package-manager match" -ForegroundColor Gray
    Write-Host "  - .NET SDKs (use winget Microsoft.DotNet.SDK.<major> as needed)" -ForegroundColor Gray
    Write-Host ""
    Write-Host "A reboot is recommended if Windows features were enabled or WSL was newly installed." -ForegroundColor Yellow
}
