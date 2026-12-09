#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Clones the repositories in a clone list made by Audit-GitRepos.ps1.

.DESCRIPTION
    Recreates the folder layout of the audited machine under -TargetDir, clones
    each repository from its primary remote, adds its other remotes and checks out
    the branch that was checked out on the old machine, if a remote has it.

    By default only repositories inside the clone list's activity window are cloned.

.PARAMETER CloneListPath
    Path to the clone-repos-<date>.json file.

.PARAMETER TargetDir
    Folder to clone into. Required.

.PARAMETER ActiveWithin
    Only clone repositories with activity this recent, e.g. "30d", "3m", "1y".
    Default: the window recorded in the clone list. Pass "" to clone everything.

.PARAMETER RecurseSubmodules
    Clone submodules too.

.PARAMETER Force
    Delete a folder that is already at a repository's path and clone again.
    Asks for confirmation for each folder unless you add -Confirm:$false.

.PARAMETER DryRun
    Show what would be cloned without cloning anything.

.EXAMPLE
    ./Clone-Repos.ps1 -CloneListPath ./clone-repos-2026-01-05.json -TargetDir ~/src -DryRun

.EXAMPLE
    ./Clone-Repos.ps1 -CloneListPath ./clone-repos-2026-01-05.json -TargetDir ~/src -ActiveWithin ""
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [string]$CloneListPath,

    [Parameter(Mandatory)]
    [string]$TargetDir,

    [AllowEmptyString()]
    [string]$ActiveWithin,

    [switch]$RecurseSubmodules,
    [switch]$Force,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

function ConvertTo-Cutoff {
    param([string]$Spec)
    if ([string]::IsNullOrWhiteSpace($Spec)) { return $null }
    if ($Spec -notmatch '^(\d+)([dmy])$') {
        throw "Invalid activity window '$Spec'. Use a form like '30d', '6m' or '1y'."
    }
    $n = [int]$Matches[1]
    switch ($Matches[2]) {
        'd' { (Get-Date).AddDays(-$n) }
        'm' { (Get-Date).AddMonths(-$n) }
        'y' { (Get-Date).AddYears(-$n) }
    }
}

Write-Host "=== Git Repository Clone ===" -ForegroundColor Cyan
Write-Host ""

if (-not (Test-Path -LiteralPath $CloneListPath)) {
    Write-Error "Clone list not found: $CloneListPath"
    exit 1
}
try {
    $cloneData = Get-Content -LiteralPath $CloneListPath -Raw | ConvertFrom-Json
} catch {
    Write-Error "Failed to parse clone list: $_"
    exit 1
}

if (-not $PSBoundParameters.ContainsKey('ActiveWithin')) {
    $ActiveWithin = $cloneData.metadata.active_within
}
try {
    $cutoff = ConvertTo-Cutoff $ActiveWithin
} catch {
    Write-Error $_
    exit 1
}

$TargetDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TargetDir)

Write-Host "Clone list: $CloneListPath (generated $($cloneData.metadata.generated))" -ForegroundColor Gray
Write-Host "Target:     $TargetDir" -ForegroundColor Gray
if ($cutoff) {
    Write-Host "Activity:   only repositories active since $($cutoff.ToString('yyyy-MM-dd'))" -ForegroundColor Cyan
} else {
    Write-Host "Activity:   no filter - cloning everything" -ForegroundColor Cyan
}
if ($DryRun) {
    Write-Host ""
    Write-Host "=== DRY RUN - nothing will be cloned ===" -ForegroundColor Magenta
}
Write-Host ""

$all = @($cloneData.repositories)

$toClone = @($all | Where-Object {
    if (-not $cutoff -or -not $_.lastActivity) { return $true }
    # ConvertFrom-Json already turns ISO dates into DateTime; older pwsh leaves strings.
    $when = $_.lastActivity
    try {
        if ($when -isnot [datetime]) { $when = [DateTimeOffset]::Parse($when).LocalDateTime }
        $when -ge $cutoff
    } catch { $true }
})
# Parents before anything nested inside them: "a" sorts before "a/b".
$toClone = @($toClone | Sort-Object { $_.name })

$stats = [ordered]@{ cloned = 0; skipped = 0; failed = 0; filtered = $all.Count - $toClone.Count }

if (-not $DryRun -and -not (Test-Path -LiteralPath $TargetDir)) {
    New-Item -ItemType Directory -Path $TargetDir | Out-Null
}

$i = 0
foreach ($repo in $toClone) {
    $i++
    $repoPath = Join-Path $TargetDir $repo.name
    $primary = $repo.primary_remote
    $url = $repo.remotes.$primary
    $others = @($repo.remotes.PSObject.Properties | Where-Object Name -ne $primary)

    Write-Host "[$i/$($toClone.Count)] $($repo.name)" -ForegroundColor White
    Write-Host "  $primary`: $url" -ForegroundColor Gray

    if (-not $url) {
        Write-Host "  ✗ No URL for remote '$primary' in the clone list" -ForegroundColor Red
        $stats.failed++
        continue
    }

    $exists = (Test-Path -LiteralPath $repoPath) -and
        @(Get-ChildItem -LiteralPath $repoPath -Force -ErrorAction SilentlyContinue).Count -gt 0

    if ($DryRun) {
        if ($exists -and -not $Force) {
            Write-Host "  [DRY RUN] Already exists - would skip" -ForegroundColor Magenta
        } else {
            Write-Host "  [DRY RUN] Would clone to $repoPath$(if ($exists) { ' (replacing the existing folder)' })" -ForegroundColor Magenta
            if ($others.Count) { Write-Host "  [DRY RUN] Would add remotes: $($others.Name -join ', ')" -ForegroundColor Magenta }
            if ($repo.branch)  { Write-Host "  [DRY RUN] Would check out $($repo.branch)" -ForegroundColor Magenta }
        }
        continue
    }

    if ($exists) {
        if ($Force -and $PSCmdlet.ShouldProcess($repoPath, 'Delete the existing folder and clone again')) {
            Remove-Item -LiteralPath $repoPath -Recurse -Force
        } else {
            Write-Host "  ✓ Already exists - skipping" -ForegroundColor Gray
            $stats.skipped++
            continue
        }
    }

    $cloneArgs = @('clone', '--origin', $primary)
    if ($RecurseSubmodules) { $cloneArgs += '--recurse-submodules' }
    $output = & git @cloneArgs $url $repoPath 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  ✗ Clone failed" -ForegroundColor Red
        Write-Host "    $($output -join "`n    ")" -ForegroundColor DarkGray
        $stats.failed++
        continue
    }

    foreach ($r in $others) {
        $null = & git -C $repoPath remote add $r.Name $r.Value 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  + remote $($r.Name)" -ForegroundColor Gray
        } else {
            Write-Host "  ⚠ Could not add remote $($r.Name)" -ForegroundColor Yellow
        }
    }

    if ($repo.branch) {
        $current = & git -C $repoPath symbolic-ref --short -q HEAD 2>$null
        if ($current -ne $repo.branch) {
            $null = & git -C $repoPath rev-parse --verify --quiet "refs/remotes/$primary/$($repo.branch)" 2>$null
            if ($LASTEXITCODE -eq 0) {
                $output = & git -C $repoPath switch --track "$primary/$($repo.branch)" 2>&1
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "  ✓ Checked out $($repo.branch)" -ForegroundColor Green
                } else {
                    Write-Host "  ⚠ Could not check out $($repo.branch): $output" -ForegroundColor Yellow
                }
            } else {
                Write-Host "  ⚠ $($repo.branch) is not on $primary - it was never pushed; staying on $current" -ForegroundColor Yellow
            }
        }
    }

    Write-Host "  ✓ Cloned" -ForegroundColor Green
    $stats.cloned++
}

Write-Host ""
Write-Host "=== Clone Complete ===" -ForegroundColor Cyan
if ($DryRun) {
    Write-Host "  Would clone: $($toClone.Count) of $($all.Count)" -ForegroundColor Magenta
} else {
    Write-Host "  Cloned:  $($stats.cloned)" -ForegroundColor Green
    Write-Host "  Skipped: $($stats.skipped) (already there)" -ForegroundColor Gray
    Write-Host "  Failed:  $($stats.failed)" -ForegroundColor $(if ($stats.failed) { 'Red' } else { 'Gray' })
}
if ($stats.filtered) {
    Write-Host "  Outside the activity window: $($stats.filtered) (-ActiveWithin `"`" clones them)" -ForegroundColor Yellow
}
Write-Host ""
