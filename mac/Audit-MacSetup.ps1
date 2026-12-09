#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Audits the software installed on a Mac so it can be reinstalled on another one.

.DESCRIPTION
    Writes two files:

    Brewfile-<date>
        Everything Homebrew can reinstall: what 'brew bundle dump' records (taps,
        formulae, casks, App Store apps through mas, VS Code extensions, and Go,
        Cargo, uv, npm and Krew packages), plus casks for apps you installed some
        other way. Each package has a comment saying what it is. Review it, delete
        what you don't want, and restore it on the new Mac with
        'brew bundle install --file <Brewfile>'.

    MANUAL-INSTALL-<date>.md
        Apps that need installing by hand, what to sort out before you restore, and
        anything the audit could not record.

    Neither file holds local paths or machine names.

    Apps not installed by Homebrew are checked against Homebrew's casks. A cask is
    only accepted when it installs an app with exactly the same name, or - for casks
    that run an installer package - when its uninstall steps name the app's bundle
    ID or exact path. A near miss is reported as manual rather than installed as the
    wrong thing.

    Packages Homebrew has disabled are commented out of the Brewfile, because
    'brew bundle install' would fail on them.

    When part of the audit fails - one package tool, say - the rest still runs and
    both files are still written. What is missing is listed at the top of both files
    and on screen, and the script exits with code 1.

    Requirements:
      - PowerShell 7
      - Homebrew 7 or later, which writes the description comments by default
      - mas, to record App Store apps (brew install mas)
      - Any package tool that 'brew bundle dump' finds on the PATH must be up to
        date, because brew runs it to list what it installed: uv, cargo, go, npm,
        code (VS Code) and the like. If one is too old, its packages are left out:
        update it (for example 'uv self update') and audit again, or skip it on
        purpose with brew's variable, e.g. HOMEBREW_BUNDLE_DUMP_NO_UV=1.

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

# Apps whose cask name cannot be found by searching for the app's own name. The
# cask must still be shown to install the app before it is used.
$KnownCasks = @{
    'Box'     = 'box-drive'
    'zoom.us' = 'zoom'
}

# What 'brew bundle dump' can record, in Brewfile order. NoVar is the suffix of
# brew's HOMEBREW_BUNDLE_DUMP_NO_* variable; Tool is the command brew runs to list
# the packages; Providers are the Brewfile entries that install that tool.
$DumpTypes = @(
    [pscustomobject]@{ Type = 'tap';     NoVar = 'TAP';    Label = 'taps';               Tool = $null;          Providers = @() }
    [pscustomobject]@{ Type = 'formula'; NoVar = 'BREW';   Label = 'formulae';           Tool = $null;          Providers = @() }
    [pscustomobject]@{ Type = 'cask';    NoVar = 'CASK';   Label = 'casks';              Tool = $null;          Providers = @() }
    [pscustomobject]@{ Type = 'mas';     NoVar = 'MAS';    Label = 'App Store apps';     Tool = 'mas';          Providers = @('brew:mas') }
    [pscustomobject]@{ Type = 'vscode';  NoVar = 'VSCODE'; Label = 'VS Code extensions'; Tool = 'code';         Providers = @('cask:visual-studio-code*', 'cask:cursor', 'cask:vscodium*', 'cask:windsurf*') }
    [pscustomobject]@{ Type = 'go';      NoVar = 'GO';     Label = 'Go packages';        Tool = 'go';           Providers = @('brew:go', 'brew:go@*') }
    [pscustomobject]@{ Type = 'cargo';   NoVar = 'CARGO';  Label = 'Cargo packages';     Tool = 'cargo';        Providers = @('brew:rust', 'brew:rustup') }
    [pscustomobject]@{ Type = 'uv';      NoVar = 'UV';     Label = 'uv tools';           Tool = 'uv';           Providers = @('brew:uv') }
    [pscustomobject]@{ Type = 'npm';     NoVar = 'NPM';    Label = 'npm packages';       Tool = 'npm';          Providers = @('brew:node', 'brew:node@*') }
    [pscustomobject]@{ Type = 'krew';    NoVar = 'KREW';   Label = 'Krew plugins';       Tool = 'kubectl krew'; Providers = @('brew:krew') }
)

# How to get each tool onto the new Mac when the Brewfile doesn't install it.
$ToolHints = @{
    cargo = 'Install Rust first (https://rustup.rs).'
    uv    = 'Install uv first (brew install uv, or https://docs.astral.sh/uv/).'
    go    = 'Install Go first (brew install go).'
    npm   = 'Install Node.js first (brew install node).'
    krew  = 'Install Krew first (brew install krew).'
    vscode = 'Install VS Code first (brew install --cask visual-studio-code).'
}

$problems = [System.Collections.Generic.List[string]]::new()   # failed: the output is incomplete
$skipped  = [System.Collections.Generic.List[string]]::new()   # left out on purpose
$restoreNotes = [System.Collections.Generic.List[string]]::new()   # to sort out before restoring

function Test-Cmd {
    param([string]$Name)
    return $null -ne (Get-Command $Name -ErrorAction SilentlyContinue)
}

function Get-Lines {
    param($Output)
    return @(($Output | Out-String) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

# Keeps local paths out of the output files.
function Hide-Home {
    param([string]$Text)
    if ($HOME) { $Text = $Text.Replace($HOME, '~') }
    return $Text
}

# Brew's error from a failed command, without its auto-update chatter.
function Get-BrewError {
    param($Output)
    [string[]]$lines = @(Get-Lines $Output)
    $start = [array]::FindIndex($lines, [Predicate[string]] { param($l) $l -match '^Error:' })
    $err = if ($start -ge 0) { $lines[$start..($lines.Count - 1)] } else { $lines | Select-Object -Last 3 }
    $text = Hide-Home ((@($err) | Select-Object -First 3) -join ' ')
    if ($text -notmatch '[.!?]$') { $text += '.' }
    return $text
}

# Every value of an uninstall stanza key, flattened to strings.
function Get-StanzaValues {
    param($Value)
    return @($Value | ForEach-Object { $_ } | ForEach-Object { $_ } | Where-Object { $_ -is [string] })
}

# App bundle names (e.g. "Docker.app") that a cask installs as app artifacts.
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

# Whether a cask installs this exact app. Casks that run an installer package don't
# list the app, but their uninstall steps name its path, its bundle ID or a package
# ID made from its name - any of which is exact enough.
function Test-CaskInstallsApp {
    param($Cask, [string]$AppFile, [string]$BundleId)
    if ((Get-CaskApps $Cask) -contains $AppFile) { return $true }
    $appPath = "$($ApplicationsPath.TrimEnd('/'))/$AppFile"
    $pkgSuffix = '.' + ($AppFile -replace ' ', '_')
    foreach ($artifact in $Cask.artifacts) {
        foreach ($step in @($artifact.uninstall)) {
            if (-not $step) { continue }
            if ((Get-StanzaValues $step.delete) -contains $appPath) { return $true }
            $pkgIds = Get-StanzaValues $step.pkgutil
            if ($pkgIds | Where-Object { $_.EndsWith($pkgSuffix, 'OrdinalIgnoreCase') }) { return $true }
            if ($BundleId) {
                $ids = @(Get-StanzaValues $step.quit) + @(Get-StanzaValues $step.signal) + $pkgIds
                if ($ids -contains $BundleId) { return $true }
            }
        }
    }
    return $false
}

function Get-DisabledText {
    param($Package)
    $why = if ($Package.disable_reason) { " ($($Package.disable_reason -replace '_', ' '))" } else { '' }
    return "disabled in Homebrew$why"
}

function Get-DeprecatedText {
    param($Package)
    $why = if ($Package.deprecation_reason) { " ($($Package.deprecation_reason -replace '_', ' '))" } else { '' }
    return "deprecated in Homebrew$why, so it may stop installing"
}

Write-Host "=== Mac Setup Audit ===" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# Homebrew
# ---------------------------------------------------------------------------
$caskForApp = @{}      # "Docker.app" -> "docker-desktop", for installed casks
$installedCasks = @()
$pkgInfo = @{}         # "brew:git" / "cask:firefox" -> brew's JSON, for installed packages
$brewInstalled = Test-Cmd brew

if ($brewInstalled) {
    Write-Host "Scanning Homebrew..." -ForegroundColor Yellow
    $out = brew info --installed --json=v2 2>&1
    $json = @($out | Where-Object { $_ -is [string] }) -join "`n"
    if ($LASTEXITCODE -eq 0 -and $json.Trim()) {
        $info = $json | ConvertFrom-Json
        foreach ($f in $info.formulae) {
            $pkgInfo["brew:$($f.name)"] = $f
            $pkgInfo["brew:$($f.full_name)"] = $f
        }
        $installedCasks = @($info.casks)
        foreach ($c in $installedCasks) {
            $pkgInfo["cask:$($c.token)"] = $c
            $pkgInfo["cask:$($c.full_token)"] = $c
            foreach ($app in (Get-CaskApps $c)) { $caskForApp[$app] = $c.full_token }
        }
        Write-Host "  ✓ $($info.formulae.Count) formulae and $($installedCasks.Count) casks installed" -ForegroundColor Green
    } else {
        $problems.Add("Homebrew's package details: $(Get-BrewError $out). Disabled packages are not marked, and apps installed by casks may be listed as manual.")
        Write-Host "  ✗ Couldn't read Homebrew's package details" -ForegroundColor Red
    }
} else {
    $problems.Add('Homebrew is not installed, so there is no Brewfile and every app is listed for manual install. Install it from https://brew.sh and audit again.')
    Write-Host "  ✗ Homebrew not installed - no Brewfile; apps will be listed for manual install" -ForegroundColor Red
}

# ---------------------------------------------------------------------------
# Mac App Store
# ---------------------------------------------------------------------------
$masApps = @()
$masNames = @()
$hasMas = Test-Cmd mas
if ($hasMas) {
    Write-Host "Scanning Mac App Store apps..." -ForegroundColor Yellow
    $out = mas list 2>&1
    if ($LASTEXITCODE -eq 0) {
        foreach ($line in (Get-Lines ($out | Where-Object { $_ -is [string] }))) {
            # Newer mas versions right-align the ID, so allow leading space.
            if ($line -match '^\s*(\d+)\s+(.+?)\s+\(([^)]*)\)\s*$') {
                $masApps += [pscustomobject]@{ id = $Matches[1]; name = $Matches[2].Trim() }
            }
        }
        # All of them, excluded or not, so the scan below knows where they came from.
        $masNames = @($masApps | ForEach-Object name)
        $masApps = @($masApps | Where-Object { $ExcludeApps -notcontains $_.name })
        Write-Host "  ✓ $($masApps.Count) App Store apps" -ForegroundColor Green
    } else {
        $hasMas = $false
        $problems.Add("App Store apps: 'mas list' failed ($(Hide-Home ((Get-Lines $out) -join ' '))). They are not in the Brewfile and may be listed as manual. Update mas (brew upgrade mas) and audit again.")
        Write-Host "  ✗ mas list failed" -ForegroundColor Red
    }
} else {
    $problems.Add("App Store apps: mas is not installed, so they are not in the Brewfile and are listed as manual or Apple apps. Run 'brew install mas' and audit again.")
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

$discovered = @()
$manual = @()
$excluded = @()
$apple = @()

foreach ($app in $apps) {
    # BaseName keeps the extension on a folder, so strip .app by hand.
    $appName = $app.Name -replace '\.app$', ''

    # Uninstallers come with the app they remove.
    if ($appName -match '^Uninstall\b|Uninstaller$') { continue }
    if ($masNames -contains $appName) { continue }   # installed from the App Store

    $bundleId = $null
    try {
        $out = & /usr/bin/defaults read (Join-Path $app.FullName 'Contents/Info') CFBundleIdentifier 2>$null
        if ($LASTEXITCODE -eq 0) { $bundleId = ($out | Out-String).Trim() }
    } catch {}

    # Installed by a cask - by an app artifact, or by an installer package.
    if (-not $caskForApp.ContainsKey($app.Name)) {
        $owner = $installedCasks | Where-Object { Test-CaskInstallsApp $_ $app.Name $bundleId } | Select-Object -First 1
        if ($owner) { $caskForApp[$app.Name] = $owner.full_token }
    }
    if ($caskForApp.ContainsKey($app.Name)) { continue }

    # Apps in a vendor folder are named with it, which is not a local path.
    $folder = Split-Path ([IO.Path]::GetRelativePath($ApplicationsPath, $app.FullName)) -Parent
    $info = [pscustomobject]@{ name = $appName; bundle_id = $bundleId; folder = $folder; note = $null }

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
        # A cask named exactly after the app first, ahead of suites and bundles.
        $candidates = @($candidates | Select-Object -Unique | Sort-Object -Stable { $terms -notcontains $_ } | Select-Object -First 10)
    }

    # Accept a cask only if it installs this exact app.
    $match = $null
    if ($candidates.Count) {
        $json = brew info --cask --json=v2 @candidates 2>$null | Out-String
        if ($json.Trim()) {
            $match = ($json | ConvertFrom-Json).casks |
                Where-Object { Test-CaskInstallsApp $_ $app.Name $bundleId } | Select-Object -First 1
        }
    }

    if (-not $match) {
        $manual += $info
    } elseif ($match.installed) {
        # Installed by Homebrew after all, so already in the dump.
        $caskForApp[$app.Name] = $match.full_token
    } elseif ($match.disabled) {
        Write-Host "    ✗ $($match.full_token) is $(Get-DisabledText $match)" -ForegroundColor DarkYellow
        $info.note = "Cask ``$($match.full_token)`` would install it, but it is $(Get-DisabledText $match)."
        $manual += $info
    } else {
        Write-Host "    ✓ $($match.full_token)" -ForegroundColor Green
        $discovered += [pscustomobject]@{ app = $appName; cask = $match.full_token; package = $match }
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

    # Casks whose app was excluded with -ExcludeApps.
    $excludedCasks = @($caskForApp.GetEnumerator() |
        Where-Object { $ExcludeApps -contains ($_.Key -replace '\.app$', '') } |
        ForEach-Object Value)

    # One dump per package type, so a tool that fails costs only its own packages.
    # Types this Homebrew doesn't know are skipped - unless the help itself failed,
    # in which case each dump is tried and its own failure reported.
    $dumpHelp = brew bundle dump --help 2>&1 | Out-String
    $helpOk = $LASTEXITCODE -eq 0 -and $dumpHelp -match '--formula'
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $DumpTypes) {
        if ($helpOk -and $dumpHelp -notmatch "--$($t.Type)\b") { continue }
        if ([Environment]::GetEnvironmentVariable("HOMEBREW_BUNDLE_DUMP_NO_$($t.NoVar)")) {
            $skipped.Add("$($t.Label): HOMEBREW_BUNDLE_DUMP_NO_$($t.NoVar) is set.")
            Write-Host "  - $($t.Label): skipped, HOMEBREW_BUNDLE_DUMP_NO_$($t.NoVar) is set" -ForegroundColor DarkGray
            continue
        }
        if ($t.Type -eq 'mas' -and -not $hasMas) { continue }   # already reported

        $typePath = "$brewfilePath.$($t.Type)"
        $out = brew bundle dump --force --file $typePath "--$($t.Type)" 2>&1
        if ($LASTEXITCODE -ne 0) {
            $fix = if ($t.Tool) {
                "Update $($t.Tool) and audit again, or set HOMEBREW_BUNDLE_DUMP_NO_$($t.NoVar)=1 to leave them out on purpose."
            } else { 'Run brew doctor, fix what it reports, and audit again.' }
            $problems.Add("$($t.Label): $(Get-BrewError $out) $fix")
            Write-Host "  ✗ $($t.Label): brew bundle dump failed" -ForegroundColor Red
            Remove-Item $typePath -ErrorAction SilentlyContinue
            continue
        }
        if (-not (Test-Path $typePath)) { continue }

        # Description comments sit on the line above their package.
        $pending = @()
        foreach ($line in (Get-Content $typePath)) {
            if ($line -match '^\s*#') { $pending += $line; continue }
            if (-not $line.Trim()) { continue }
            $kind = $null; $name = $null
            if ($line -match '^(\w+) "([^"]+)"') { $kind = $Matches[1]; $name = $Matches[2] }
            $entries.Add([pscustomobject]@{ type = $t.Type; kind = $kind; name = $name; comments = $pending; line = $line })
            $pending = @()
        }
        Remove-Item $typePath -ErrorAction SilentlyContinue
    }

    # Drop excluded apps, and mark packages Homebrew no longer installs.
    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($e in $entries) {
        if (($e.kind -eq 'cask' -and $excludedCasks -contains $e.name) -or
            ($e.kind -eq 'mas' -and $ExcludeApps -contains $e.name)) {
            $excluded += [pscustomobject]@{ name = "$($e.name) (removed from the Brewfile)" }
            continue
        }
        $e | Add-Member disabled $false
        $pkg = $pkgInfo["$($e.kind):$($e.name)"]
        if ($pkg -and $pkg.disabled) {
            $e.disabled = $true
            $restoreNotes.Add("``$($e.line)`` is $(Get-DisabledText $pkg), so it is commented out of the Brewfile. Find another way to install it, or do without.")
        } elseif ($pkg -and $pkg.deprecated) {
            $e.comments += "# Note: $(Get-DeprecatedText $pkg)."
            $restoreNotes.Add("``$($e.line)`` is $(Get-DeprecatedText $pkg).")
        }
        $kept.Add($e)
    }

    # Packages that need a tool the Brewfile doesn't install.
    $inBrewfile = @($kept | Where-Object { -not $_.disabled -and $_.kind -in 'brew', 'cask' } | ForEach-Object { "$($_.kind):$($_.name)" }) +
                  @($discovered | ForEach-Object { "cask:$($_.cask)" })
    $needsTool = @{}
    foreach ($t in $DumpTypes | Where-Object { $_.Providers.Count -and $_.Type -ne 'mas' }) {
        $n = @($kept | Where-Object type -eq $t.Type).Count
        if (-not $n) { continue }
        $provided = $inBrewfile | Where-Object { $p = $_; $t.Providers | Where-Object { $p -like $_ } }
        if ($provided) { continue }
        $needsTool[$t.Type] = $ToolHints[$t.Type]
        $restoreNotes.Add("$($t.Label) ($n) need ``$($t.Tool)``, which this Brewfile doesn't install. $($ToolHints[$t.Type]) Otherwise brew bundle install fails on them.")
    }

    $bf = [System.Collections.Generic.List[string]]::new()
    $bf.Add("# Brewfile made by box-setup on $timestamp, from a Mac running macOS $osVersion.")
    $bf.Add('#')
    $bf.Add('# Review it before you use it. Each package has a comment above it saying what it')
    $bf.Add("# is: delete the package's line (and its comment) for anything you don't want.")
    $bf.Add('# Then, on the new Mac:')
    $bf.Add('#')
    $bf.Add('#   brew bundle install --file <this file>')
    $bf.Add('#')
    $bf.Add('# Sign in to the App Store first if there are "mas" lines. The manual report from')
    $bf.Add('# the same audit says what else to sort out first.')
    if ($problems.Count -or $skipped.Count) {
        $bf.Add('#')
        $bf.Add('# INCOMPLETE - not recorded in this file:')
        foreach ($p in @($problems) + @($skipped)) { $bf.Add("#   - $($p -replace "`r?`n", ' ')") }
    }
    $bf.Add('')

    $hasMasFormula = [bool]($kept | Where-Object { $_.kind -eq 'brew' -and $_.name -eq 'mas' })
    $lastType = $null
    foreach ($e in $kept) {
        if ($e.type -ne $lastType) {
            $lastType = $e.type
            if ($e.type -eq 'mas' -and -not $hasMasFormula) {
                # brew bundle needs the mas CLI to install App Store apps.
                $bf.Add('# Mac App Store command-line interface')
                $bf.Add('brew "mas"')
                $counts.brew++
                $hasMasFormula = $true
            }
            if ($needsTool.ContainsKey($e.type)) {
                $bf.Add("# These need $(($DumpTypes | Where-Object Type -eq $e.type).Tool), which this file doesn't install. $($needsTool[$e.type])")
            }
        }
        if ($e.disabled) {
            $bf.AddRange([string[]]@($e.comments))
            $bf.Add("# $(Get-DisabledText $pkgInfo["$($e.kind):$($e.name)"]) - brew bundle install would fail on it:")
            $bf.Add("# $($e.line)")
            continue
        }
        $bf.AddRange([string[]]@($e.comments))
        $bf.Add($e.line)
        if ($counts.Contains($e.kind)) { $counts[$e.kind]++ } else { $counts.other++ }
    }

    if ($discovered.Count) {
        $bf.Add('')
        $bf.Add('# Apps that were installed on this Mac without Homebrew, but that Homebrew can')
        $bf.Add('# install. Check the license terms if you bought any of these elsewhere.')
        foreach ($d in ($discovered | Sort-Object cask -Unique)) {
            $bf.Add("# $($d.app)")
            if ($d.package.deprecated) {
                $bf.Add("# Note: $(Get-DeprecatedText $d.package).")
                $restoreNotes.Add("``cask `"$($d.cask)`"`` is $(Get-DeprecatedText $d.package).")
            }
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
if ($problems.Count -or $skipped.Count) {
    $md.Add('## Not recorded by this audit')
    $md.Add('')
    if ($problems.Count) {
        $md.Add('Parts of the audit failed. The rest is in the Brewfile and this report, but these are missing. Fix them and audit again:')
        $md.Add('')
        $problems | ForEach-Object { $md.Add("- $_") }
        $md.Add('')
    }
    if ($skipped.Count) {
        $md.Add('Left out on purpose:')
        $md.Add('')
        $skipped | ForEach-Object { $md.Add("- $_") }
        $md.Add('')
    }
}
if ($restoreNotes.Count) {
    $md.Add('## Before you run brew bundle install')
    $md.Add('')
    $restoreNotes | ForEach-Object { $md.Add("- $_") }
    $md.Add('')
}
$md.Add('## Apps to install by hand')
$md.Add('')
if ($manual.Count) {
    $md.Add('Found in the Applications folder but not installed by Homebrew or the App Store, and with no Homebrew cask that installs the same app.')
    $md.Add('')
    $md.Add('| App | Bundle ID | Notes |')
    $md.Add('| --- | --- | --- |')
    $manual | Sort-Object name | ForEach-Object {
        $id = if ($_.bundle_id) { "``$($_.bundle_id)``" } else { '' }
        $notes = @()
        if ($_.folder) { $notes += "In the ``$($_.folder)`` folder." }
        if ($_.note)   { $notes += $_.note }
        $md.Add("| $($_.name) | $id | $($notes -join ' ') |")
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
        $(if ($hasMas) { 'These were not in `mas list`, so check the App Store for any you need.' }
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
    if ($counts.other) { Write-Host "  Other entries:   $($counts.other) (VS Code extensions, Cargo, uv, npm packages and the like)" -ForegroundColor Gray }
}
Write-Host "  Manual installs: $($manual.Count)" -ForegroundColor $(if ($manual.Count) { 'Yellow' } else { 'Green' })
Write-Host ""
if ($brewInstalled) {
    Write-Host "  Brewfile:      $brewfilePath" -ForegroundColor Green
}
Write-Host "  Manual report: $manualPath" -ForegroundColor Gray
Write-Host ""
if ($restoreNotes.Count) {
    Write-Host "Before you restore:" -ForegroundColor Yellow
    $restoreNotes | ForEach-Object { Write-Host "  - $($_ -replace '`', '')" -ForegroundColor Yellow }
    Write-Host ""
}
if ($skipped.Count) {
    Write-Host "Left out on purpose:" -ForegroundColor DarkGray
    $skipped | ForEach-Object { Write-Host "  - $_" -ForegroundColor DarkGray }
    Write-Host ""
}
if ($problems.Count) {
    Write-Host "INCOMPLETE - the audit couldn't record:" -ForegroundColor Red
    $problems | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
    Write-Host ""
    Write-Host "Both files were written with everything else. Fix the above and audit again." -ForegroundColor Red
    Write-Host ""
    exit 1
}
Write-Host "Review both, delete what you don't want, and take them to the new Mac." -ForegroundColor White
Write-Host ""
