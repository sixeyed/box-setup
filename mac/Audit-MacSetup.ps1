#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Audits the software installed on a Mac so it can be reinstalled on another one.

.DESCRIPTION
    Writes two files:

    Brewfile-<date>
        Everything Homebrew can reinstall: what 'brew bundle dump --describe' records
        (taps, formulae, casks, App Store apps through mas, VS Code extensions), plus
        casks for apps you installed some other way. Each line has a comment saying
        what it is. Review it, delete what you don't want, and restore it on the new
        Mac with 'brew bundle install --file <Brewfile>'.

    MANUAL-INSTALL-<date>.md
        Apps that need installing by hand, and the ones you excluded.

    Neither file holds paths or machine names.

    Apps not installed by Homebrew are checked against Homebrew's casks. A cask is
    only accepted when it installs an app with exactly the same name, so a near miss
    is reported as manual rather than installed as the wrong thing.

.PARAMETER OutputDir
    Where to write the output files. Default: audit-output beside this script.

.PARAMETER ExcludeApps
    App names (as shown in /Applications, without .app) to keep out of the Brewfile -
    for example apps tied to a licence or a corporate installer. They are listed in
    the manual report instead.

.PARAMETER ApplicationsPath
    Folder to scan for apps. Default: /Applications.

.PARAMETER SkipCaskDiscovery
    Do not look up Homebrew casks for apps installed some other way. Much faster;
    those apps are all reported as manual.

.EXAMPLE
    ./Audit-MacSetup.ps1

.EXAMPLE
    ./Audit-MacSetup.ps1 -ExcludeApps "Microsoft Word","Microsoft Excel"
#>

[CmdletBinding()]
param(
    [string]$OutputDir = (Join-Path $PSScriptRoot 'audit-output'),
    [string[]]$ExcludeApps = @(),
    [string]$ApplicationsPath = '/Applications',
    [switch]$SkipCaskDiscovery
)

$ErrorActionPreference = 'Continue'

# From bash or zsh, -Name a,b arrives as one string "a,b"; split it.
$ExcludeApps = @($ExcludeApps | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

# Apps whose cask name cannot be found by searching for the app's own name.
$KnownCasks = @{
    'Box'                     = 'box-drive'
    'zoom.us'                 = 'zoom'
    'Microsoft Teams classic' = 'microsoft-teams'
}

function Test-Cmd {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-Lines {
    param($Output)
    return @(($Output | Out-String) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# App bundle names (e.g. "Docker.app") that each cask installs, from brew's JSON.
function Get-CaskApps {
    param($Cask)
    $names = @()
    foreach ($artifact in $Cask.artifacts) {
        if (-not $artifact.app) { continue }
        foreach ($entry in $artifact.app) {
            if ($entry -is [string]) { $names += Split-Path $entry -Leaf }
            elseif ($entry.target)   { $names += Split-Path $entry.target -Leaf }
        }
    }
    return $names
}

Write-Host "=== Mac Setup Audit ===" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# Homebrew
# ---------------------------------------------------------------------------
$caskForApp = @{}   # "Docker.app" -> "docker-desktop", for installed casks
$brewInstalled = Test-Cmd brew

if ($brewInstalled) {
    Write-Host "Scanning Homebrew..." -ForegroundColor Yellow

    # Which app each installed cask put in /Applications, so those apps are not
    # looked up again. brew bundle dump records the casks themselves.
    $json = brew info --cask --installed --json=v2 2>$null | Out-String
    if ($LASTEXITCODE -eq 0 -and $json.Trim()) {
        foreach ($c in ($json | ConvertFrom-Json).casks) {
            foreach ($app in (Get-CaskApps $c)) { $caskForApp[$app] = $c.full_token }
        }
    }
    Write-Host "  ✓ $($caskForApp.Count) apps installed by casks" -ForegroundColor Green
} else {
    Write-Host "  ✗ Homebrew not installed - no Brewfile; apps will be listed for manual install" -ForegroundColor Red
}

# ---------------------------------------------------------------------------
# Mac App Store
# ---------------------------------------------------------------------------
$masApps = @()
if (Test-Cmd mas) {
    Write-Host "Scanning Mac App Store apps..." -ForegroundColor Yellow
    $out = mas list 2>$null
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in (Get-Lines $out)) {
            # Newer mas versions right-align the ID, so allow leading space.
            if ($line -match '^\s*(\d+)\s+(.+?)\s+\(([^)]*)\)\s*$') {
                $masApps += [pscustomobject]@{ id = $Matches[1]; name = $Matches[2].Trim() }
            }
        }
    }
    $masApps = @($masApps | Where-Object { $ExcludeApps -notcontains $_.name })
    Write-Host "  ✓ $($masApps.Count) App Store apps" -ForegroundColor Green
} else {
    Write-Host "  ✗ mas not installed (brew install mas) - App Store apps will be reported as manual" -ForegroundColor Red
}

# ---------------------------------------------------------------------------
# /Applications
# ---------------------------------------------------------------------------
Write-Host "Scanning $ApplicationsPath..." -ForegroundColor Yellow
$appDirs = @(Get-ChildItem -LiteralPath $ApplicationsPath -Directory -ErrorAction SilentlyContinue)
# Top-level apps, plus apps one folder down (vendor folders like "DaVinci Resolve/").
$apps = @($appDirs | Where-Object { $_.Name -like '*.app' })
$apps += @($appDirs | Where-Object { $_.Name -notlike '*.app' } | ForEach-Object {
    Get-ChildItem -LiteralPath $_.FullName -Directory -Filter '*.app' -ErrorAction SilentlyContinue
})
Write-Host "  ✓ $($apps.Count) apps" -ForegroundColor Green

$masNames = @($masApps | ForEach-Object name)
$discovered = @()
$manual = @()
$excluded = @()
$apple = @()

foreach ($app in $apps) {
    # BaseName keeps the extension on a folder, so strip .app by hand.
    $appName = $app.Name -replace '\.app$', ''

    if ($caskForApp.ContainsKey($app.Name)) { continue }   # installed by a cask
    if ($masNames -contains $appName)       { continue }   # installed from the App Store

    $bundleId = $null
    try {
        $out = & /usr/bin/defaults read (Join-Path $app.FullName 'Contents/Info') CFBundleIdentifier 2>$null
        if ($LASTEXITCODE -eq 0) { $bundleId = ($out | Out-String).Trim() }
    } catch {}
    $info = [pscustomobject]@{ name = $appName; bundle_id = $bundleId; path = $app.FullName }

    if ($ExcludeApps -contains $appName) { $excluded += $info; continue }

    # Apple's own apps ship with macOS or come from the App Store.
    if ($bundleId -like 'com.apple.*') { $apple += $info; continue }

    if (-not $brewInstalled -or $SkipCaskDiscovery) { $manual += $info; continue }

    Write-Host "  Looking for a cask for '$appName'..." -ForegroundColor Gray
    $candidates = @()
    if ($KnownCasks.ContainsKey($appName)) {
        $candidates = @($KnownCasks[$appName])
    } else {
        $terms = @(($appName.ToLower() -replace '\s+', '-'), ($appName.ToLower() -replace '\s+', '')) | Select-Object -Unique
        foreach ($term in $terms) {
            $candidates += Get-Lines (brew search --cask $term 2>$null) | Where-Object { $_ -match '^[a-z0-9]' -and $_ -notlike 'font-*' }
        }
        $candidates = @($candidates | Select-Object -Unique | Select-Object -First 10)
    }

    # Accept a cask only if it installs this exact app.
    $match = $null
    if ($candidates.Count) {
        $json = brew info --cask --json=v2 @candidates 2>$null | Out-String
        if ($json.Trim()) {
            foreach ($c in ($json | ConvertFrom-Json).casks) {
                if ((Get-CaskApps $c) -contains $app.Name) { $match = $c.full_token; break }
            }
        }
    }

    if ($match) {
        Write-Host "    ✓ $match" -ForegroundColor Green
        $discovered += [pscustomobject]@{ app = $appName; cask = $match }
    } else {
        $manual += $info
    }
}

# ---------------------------------------------------------------------------
# Brewfile
# ---------------------------------------------------------------------------
if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir | Out-Null
}
$timestamp = Get-Date -Format 'yyyy-MM-dd'
$brewfilePath = Join-Path $OutputDir "Brewfile-$timestamp"
$manualPath = Join-Path $OutputDir "MANUAL-INSTALL-$timestamp.md"
$osVersion = if (Test-Cmd sw_vers) { (sw_vers -productVersion | Out-String).Trim() } else { 'unknown' }
$counts = [ordered]@{ tap = 0; brew = 0; cask = 0; mas = 0; other = 0 }

if ($brewInstalled) {
    Write-Host "Writing Brewfile..." -ForegroundColor Yellow
    $dumpPath = "$brewfilePath.dump"
    $dumpOutput = brew bundle dump --describe --force --file $dumpPath 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ✗ brew bundle dump failed: $dumpOutput" -ForegroundColor Red
        exit 1
    }

    # Casks whose app was excluded with -ExcludeApps.
    $excludedCasks = @($caskForApp.GetEnumerator() |
        Where-Object { $ExcludeApps -contains ($_.Key -replace '\.app$', '') } |
        ForEach-Object Value)

    $bf = [System.Collections.Generic.List[string]]::new()
    $bf.Add("# Brewfile made by box-setup on $timestamp, from a Mac running macOS $osVersion.")
    $bf.Add('#')
    $bf.Add('# Review it before you use it. Each package has a comment above it saying what it')
    $bf.Add("# is: delete the package's line (and its comment) for anything you don't want.")
    $bf.Add('# Then, on the new Mac:')
    $bf.Add('#')
    $bf.Add('#   brew bundle install --file <this file>')
    $bf.Add('#')
    $bf.Add('# Sign in to the App Store first if there are "mas" lines.')
    $bf.Add('')

    # Comments from --describe sit on the line above their package, so they are
    # held back and only written if the package is kept.
    $pending = [System.Collections.Generic.List[string]]::new()
    $hasMasFormula = (Get-Content $dumpPath) -match '^brew "mas"'
    foreach ($line in (Get-Content $dumpPath)) {
        if ($line -match '^\s*#') { $pending.Add($line); continue }
        $drop = ($line -match '^cask "([^"]+)"' -and $excludedCasks -contains $Matches[1]) -or
                ($line -match '^mas "([^"]+)"' -and $ExcludeApps -contains $Matches[1])
        if ($drop) {
            $excluded += [pscustomobject]@{ name = "$($line -replace '^(\w+) "([^"]+)".*$', '$2') (removed from the Brewfile)" }
        } else {
            if ($line -match '^mas ' -and -not $hasMasFormula) {
                # brew bundle needs the mas CLI to install App Store apps.
                $bf.Add('# Mac App Store command-line interface')
                $bf.Add('brew "mas"')
                $counts.brew++
                $hasMasFormula = $true
            }
            $bf.AddRange($pending)
            $bf.Add($line)
            $type = ($line -split '\s', 2)[0]
            if ($counts.Contains($type)) { $counts[$type]++ } elseif ($line.Trim()) { $counts.other++ }
        }
        $pending.Clear()
    }
    Remove-Item $dumpPath -ErrorAction SilentlyContinue

    if ($discovered.Count) {
        $bf.Add('')
        $bf.Add('# Apps that were installed on this Mac without Homebrew, but that Homebrew can')
        $bf.Add('# install. Check the license terms if you bought any of these elsewhere.')
        foreach ($d in ($discovered | Sort-Object cask -Unique)) {
            $bf.Add("# $($d.app)")
            $bf.Add("cask `"$($d.cask)`"")
            $counts.cask++
        }
    }

    $bf -join "`n" | Set-Content -Path $brewfilePath -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Manual report
# ---------------------------------------------------------------------------
$md = [System.Collections.Generic.List[string]]::new()
$md.Add('# Manual Installation')
$md.Add('')
$md.Add("Generated: $timestamp")
$md.Add('')
$md.Add('## Apps to install by hand')
$md.Add('')
if ($manual.Count) {
    $md.Add('Found in the Applications folder but not installed by Homebrew or the App Store, and with no Homebrew cask that installs the same app.')
    $md.Add('')
    $md.Add('| App | Bundle ID | Path |')
    $md.Add('| --- | --- | --- |')
    $manual | Sort-Object name | ForEach-Object {
        $id = if ($_.bundle_id) { "``$($_.bundle_id)``" } else { '' }
        $md.Add("| $($_.name) | $id | ``$($_.path)`` |")
    }
} else {
    $md.Add('None.')
}
$md.Add('')
if ($excluded.Count) {
    $md.Add('## Excluded with -ExcludeApps')
    $md.Add('')
    $excluded | Sort-Object name | ForEach-Object { $md.Add("- $($_.name)") }
    $md.Add('')
}
if ($apple.Count) {
    $md.Add('## Apple apps')
    $md.Add('')
    $md.Add('Shipped with macOS or installed from the App Store. ' +
        $(if (Test-Cmd mas) { 'These were not in `mas list`, so check the App Store for any you need.' }
          else { 'Install `mas` and audit again to have App Store apps reinstalled automatically.' }))
    $md.Add('')
    $apple | Sort-Object name | ForEach-Object { $md.Add("- $($_.name)") }
    $md.Add('')
}
$md -join "`n" | Set-Content -Path $manualPath -Encoding UTF8

Write-Host ""
Write-Host "=== Audit Complete ===" -ForegroundColor Cyan
if ($brewInstalled) {
    Write-Host "  Taps:            $($counts.tap)" -ForegroundColor Gray
    Write-Host "  Formulae:        $($counts.brew)" -ForegroundColor Gray
    Write-Host "  Casks:           $($counts.cask) ($($discovered.Count) for apps installed another way)" -ForegroundColor Gray
    Write-Host "  App Store apps:  $($counts.mas)" -ForegroundColor Gray
    if ($counts.other) { Write-Host "  Other entries:   $($counts.other) (VS Code extensions and the like)" -ForegroundColor Gray }
}
Write-Host "  Manual installs: $($manual.Count)" -ForegroundColor $(if ($manual.Count) { 'Yellow' } else { 'Green' })
Write-Host ""
if ($brewInstalled) {
    Write-Host "  Brewfile:      $brewfilePath" -ForegroundColor Green
}
Write-Host "  Manual report: $manualPath" -ForegroundColor Gray
Write-Host ""
Write-Host "Review both, delete what you don't want, and take them to the new Mac." -ForegroundColor White
Write-Host ""
