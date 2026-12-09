#!/usr/bin/env pwsh
#Requires -Version 7.0
<#
.SYNOPSIS
    Audits the Git repositories under a folder so they can be re-cloned on another machine.

.DESCRIPTION
    Finds every repository under -SourceDir and writes two files:

    clone-repos-<date>.json
        The clone list: relative path, remotes, checked-out branch and last activity
        for each repository. Carry this to the new machine and pass it to
        Clone-Repos.ps1. It holds no local paths, but it does hold your remote URLs -
        share it the way you would share a list of your repositories.

    REPO-STATUS-<date>.md
        A local report of the work re-cloning would lose: uncommitted changes, commits
        on any local branch that no remote has, stashes, dirty worktrees, and
        repositories with no remote at all. It lists file names and commit messages.
        Read it; do not share it.

    Files matched by .gitignore (.env files, local secrets, build output) are never
    reported and never migrated. Copy those yourself.

    "Unpushed" is judged against the remote-tracking branches from your last fetch.
    Pass -Fetch to refresh them first.

.PARAMETER SourceDir
    Folder to search for repositories. Required.

.PARAMETER OutputDir
    Where to write the output files. Default: audit-output beside this script.

.PARAMETER ActiveWithin
    The activity window Clone-Repos.ps1 uses by default: only repositories with
    activity this recent are cloned, e.g. "30d", "6m", "1y". The person cloning can
    override it. Default "6m"; pass "" to clone everything by default.

.PARAMETER RemoteHosts
    Keep only remotes on these hosts, e.g. "github.com","gitlab.example.com".
    Repositories with no matching remote are left out of the clone list and named
    in the report. Default: keep every remote.

.PARAMETER SkipDirs
    Folder names not to search inside. Default: node_modules.

.PARAMETER Fetch
    Run 'git fetch --all' in each repository before checking for unpushed commits.

.EXAMPLE
    ./Audit-GitRepos.ps1 -SourceDir ~/src

.EXAMPLE
    ./Audit-GitRepos.ps1 -SourceDir ~/src -RemoteHosts github.com -ActiveWithin 1y -Fetch
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$SourceDir,

    [string]$OutputDir = (Join-Path $PSScriptRoot 'audit-output'),

    [AllowEmptyString()]
    [string]$ActiveWithin = '6m',

    [string[]]$RemoteHosts = @(),

    [string[]]$SkipDirs = @('node_modules'),

    [switch]$Fetch
)

$ErrorActionPreference = 'Continue'

# From bash or zsh, -Name a,b arrives as one string "a,b"; split it.
$RemoteHosts = @($RemoteHosts | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$SkipDirs = @($SkipDirs | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

# Most lines of a commit list worth putting in the report for one branch.
$MaxCommitsShown = 20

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

# Runs git in a repository and returns its stdout as non-empty lines. Status lines
# start with a meaningful space, so lines are not trimmed.
function Invoke-Git {
    param([string]$Path, [string[]]$Arguments)
    $out = & git -C $Path @Arguments 2>$null
    $ok = $LASTEXITCODE -eq 0
    $lines = @(($out | Out-String) -split "`r?`n" | Where-Object { $_ -ne '' })
    [pscustomobject]@{ Ok = $ok; Lines = $lines }
}

# Credentials embedded in an https remote (https://user:token@host/...) must not
# reach a file people share.
function Remove-UrlCredentials {
    param([string]$Url)
    return ($Url -replace '^(https?://)[^/@]+@', '$1')
}

function Get-UrlHost {
    param([string]$Url)
    if ($Url -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        try { return ([uri]$Url).Host } catch { return $null }
    }
    # scp-like syntax: [user@]host:path
    if ($Url -match '^(?:[^@/]+@)?([^:/]+):') { return $Matches[1] }
    return $null
}

# A folder holding a .git *directory* is a repository. A .git *file* marks a
# worktree or submodule; worktrees are audited from their main repository, and
# submodules are restored by cloning their parent.
function Find-Repositories {
    param([string]$Root)
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Root)
    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        if (Test-Path -LiteralPath (Join-Path $dir '.git') -PathType Container) { $dir }
        Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -ne '.git' -and
                $SkipDirs -notcontains $_.Name -and
                -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint)   # no symlink loops
            } |
            ForEach-Object { $stack.Push($_.FullName) }
    }
}

function Get-RelativeName {
    param([string]$Path)
    $rel = [IO.Path]::GetRelativePath($SourceDir, $Path)
    # Forward slashes so a list made on Windows restores on macOS/Linux and back.
    return ($rel -replace '\\', '/')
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

function Get-DirtyLines {
    param([string]$Path)
    $status = Invoke-Git $Path @('status', '--porcelain')
    return @($status.Lines | Where-Object { $_ -notmatch '(^|/)(\.DS_Store|Thumbs\.db)"?$' })
}

# ---------------------------------------------------------------------------

try {
    $cutoff = ConvertTo-Cutoff $ActiveWithin
} catch {
    Write-Error $_
    exit 1
}

$SourceDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SourceDir)
if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
    Write-Error "Source directory not found: $SourceDir"
    exit 1
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Error "git is not on the PATH."
    exit 1
}

Write-Host "=== Git Repository Audit ===" -ForegroundColor Cyan
Write-Host "Scanning: $SourceDir" -ForegroundColor Yellow
if ($RemoteHosts.Count -gt 0) {
    Write-Host "Keeping remotes on: $($RemoteHosts -join ', ')" -ForegroundColor Yellow
}
Write-Host ""

$repoPaths = @(Find-Repositories $SourceDir | Sort-Object)
Write-Host "Found $($repoPaths.Count) repositories" -ForegroundColor Green
Write-Host ""

$repos = [System.Collections.Generic.List[object]]::new()

foreach ($repoPath in $repoPaths) {
    $name = Get-RelativeName $repoPath
    Write-Host "Analyzing: $name" -ForegroundColor White

    if ($Fetch) {
        $null = Invoke-Git $repoPath @('fetch', '--all', '--quiet')
    }

    # Remotes, filtered by host and stripped of credentials.
    $remotes = [ordered]@{}
    $allRemoteNames = @((Invoke-Git $repoPath @('remote')).Lines | ForEach-Object { $_.Trim() })
    foreach ($remoteName in $allRemoteNames) {
        $url = (Invoke-Git $repoPath @('remote', 'get-url', $remoteName)).Lines | Select-Object -First 1
        if (-not $url) { continue }
        if ($RemoteHosts.Count -gt 0 -and $RemoteHosts -notcontains (Get-UrlHost $url)) { continue }
        $remotes[$remoteName] = Remove-UrlCredentials $url
    }
    $primaryRemote = if ($remotes.Contains('origin')) { 'origin' } elseif ($remotes.Count -gt 0) { @($remotes.Keys)[0] } else { $null }

    $branch = (Invoke-Git $repoPath @('symbolic-ref', '--short', '-q', 'HEAD')).Lines | Select-Object -First 1

    $dirty = Get-DirtyLines $repoPath

    # Commits on any local branch that none of the kept remotes has. This covers
    # branches that were never pushed, which have no upstream to compare with.
    $unpushed = @()
    if ($remotes.Count -gt 0) {
        $notRemotes = @($remotes.Keys | ForEach-Object { "--remotes=$_" })
        $localBranches = (Invoke-Git $repoPath @('for-each-ref', '--format=%(refname:short)', 'refs/heads')).Lines
        foreach ($b in $localBranches) {
            $commits = (Invoke-Git $repoPath (@('log', '--oneline', '-n', "$($MaxCommitsShown + 1)", "refs/heads/$b", '--not') + $notRemotes)).Lines
            if ($commits.Count -gt 0) {
                $unpushed += [pscustomobject]@{ branch = $b; commits = $commits }
            }
        }
    }

    $stashCount = (Invoke-Git $repoPath @('stash', 'list')).Lines.Count

    # Worktrees can live anywhere, not only under SourceDir, so ask git for them.
    $dirtyWorktrees = @()
    $wtLines = (Invoke-Git $repoPath @('worktree', 'list', '--porcelain')).Lines
    $wtPaths = @($wtLines | Where-Object { $_ -like 'worktree *' } | ForEach-Object { $_.Substring(9) } | Select-Object -Skip 1)
    foreach ($wt in $wtPaths) {
        if (-not (Test-Path -LiteralPath $wt)) { continue }
        $wtDirty = Get-DirtyLines $wt
        if ($wtDirty.Count -gt 0) {
            $wtBranch = (Invoke-Git $wt @('symbolic-ref', '--short', '-q', 'HEAD')).Lines | Select-Object -First 1
            $dirtyWorktrees += [pscustomobject]@{ path = $wt; branch = $wtBranch; files = $wtDirty }
        }
    }

    # Last activity: the newest commit on any local branch, or the newest change
    # still sitting in the working tree, whichever is later.
    $lastActivity = $null
    $newestCommit = (Invoke-Git $repoPath @('for-each-ref', '--sort=-committerdate', '--count=1', '--format=%(committerdate:iso-strict)', 'refs/heads')).Lines | Select-Object -First 1
    if ($newestCommit) {
        try { $lastActivity = [DateTimeOffset]::Parse($newestCommit).LocalDateTime } catch {}
    }
    foreach ($line in $dirty) {
        $file = $line.Substring(3).Trim('"')
        if ($file -match ' -> ') { $file = ($file -split ' -> ')[-1] }
        $full = Join-Path $repoPath $file
        if (Test-Path -LiteralPath $full) {
            $mtime = (Get-Item -LiteralPath $full -Force).LastWriteTime
            if (-not $lastActivity -or $mtime -gt $lastActivity) { $lastActivity = $mtime }
        }
    }

    $repo = [pscustomobject]@{
        name           = $name
        path           = $repoPath
        hasAnyRemote   = $allRemoteNames.Count -gt 0
        remotes        = $remotes
        primaryRemote  = $primaryRemote
        branch         = $branch
        lastActivity   = $lastActivity
        dirty          = $dirty
        unpushed       = $unpushed
        stashCount     = $stashCount
        dirtyWorktrees = $dirtyWorktrees
    }
    $repo | Add-Member -NotePropertyName hasIssues -NotePropertyValue (
        $dirty.Count -gt 0 -or $unpushed.Count -gt 0 -or $stashCount -gt 0 -or
        $dirtyWorktrees.Count -gt 0 -or -not $repo.hasAnyRemote)
    $repo | Add-Member -NotePropertyName isActive -NotePropertyValue (
        -not $cutoff -or -not $lastActivity -or $lastActivity -ge $cutoff)
    $repos.Add($repo)

    if (-not $repo.hasAnyRemote) {
        Write-Host "  ✗ No remote - this repository exists only on this machine" -ForegroundColor Red
    } elseif (-not $primaryRemote) {
        Write-Host "  - No remote on the selected hosts - left out of the clone list" -ForegroundColor DarkGray
    }
    if ($dirty.Count)          { Write-Host "  ⚠ Uncommitted changes: $($dirty.Count) files" -ForegroundColor Yellow }
    foreach ($u in $unpushed)  { Write-Host "  ⚠ Unpushed commits on $($u.branch)" -ForegroundColor Yellow }
    if ($stashCount)           { Write-Host "  ⚠ Stashes: $stashCount" -ForegroundColor Yellow }
    foreach ($w in $dirtyWorktrees) { Write-Host "  ⚠ Dirty worktree: $($w.path)" -ForegroundColor Yellow }
    if (-not $repo.hasIssues)  { Write-Host "  ✓ Clean ($(if ($branch) { $branch } else { 'detached HEAD' }))" -ForegroundColor Gray }
}

# ---------------------------------------------------------------------------
# Clone list - the shareable file
# ---------------------------------------------------------------------------
if (-not (Test-Path $OutputDir)) {
    New-Item -ItemType Directory -Path $OutputDir | Out-Null
}
$timestamp = Get-Date -Format 'yyyy-MM-dd'
$cloneListPath = Join-Path $OutputDir "clone-repos-$timestamp.json"
$statusPath = Join-Path $OutputDir "REPO-STATUS-$timestamp.md"

$cloneable = @($repos | Where-Object { $_.primaryRemote })

$cloneData = [ordered]@{
    about = 'Made by box-setup git/Audit-GitRepos.ps1. One repository per line: delete the line of any you do not want, then pass this file to Clone-Repos.ps1. Repositories with no activity since active_within are skipped unless you clone with -ActiveWithin "".'
    metadata = [ordered]@{
        generated     = (Get-Date -Format 'yyyy-MM-dd')
        active_within = $ActiveWithin
    }
    repositories = @($cloneable | ForEach-Object {
        [ordered]@{
            name           = $_.name
            branch         = $_.branch
            lastActivity   = if ($_.lastActivity) { $_.lastActivity.ToString('yyyy-MM-dd') } else { $null }
            primary_remote = $_.primaryRemote
            remotes        = $_.remotes
        }
    })
}
ConvertTo-ReviewableJson $cloneData | Set-Content -Path $cloneListPath -Encoding UTF8

# ---------------------------------------------------------------------------
# Status report - local only
# ---------------------------------------------------------------------------
$fence = '```'
$md = [System.Collections.Generic.List[string]]::new()

function Add-RepoSection {
    param($Repo)
    $md.Add("### $($Repo.name)")
    $md.Add('')
    $md.Add("- **Path:** ``$($Repo.path)``")
    $md.Add("- **Branch:** ``$(if ($Repo.branch) { $Repo.branch } else { 'detached HEAD' })``")
    foreach ($k in $Repo.remotes.Keys) { $md.Add("- **Remote ${k}:** ``$($Repo.remotes[$k])``") }
    if (-not $Repo.hasAnyRemote) {
        $md.Add('- **No remote.** This repository exists only on this machine. Push it somewhere or copy it.')
    }
    if ($Repo.stashCount) { $md.Add("- **Stashes:** $($Repo.stashCount) - stashes are never pushed") }
    $md.Add('')
    if ($Repo.dirty.Count) {
        $md.Add('#### Uncommitted changes'); $md.Add('')
        $md.Add($fence); $Repo.dirty | ForEach-Object { $md.Add($_) }; $md.Add($fence); $md.Add('')
    }
    foreach ($u in $Repo.unpushed) {
        $md.Add("#### Commits on ``$($u.branch)`` that no remote has"); $md.Add('')
        $md.Add($fence)
        $u.commits | Select-Object -First $MaxCommitsShown | ForEach-Object { $md.Add($_) }
        if ($u.commits.Count -gt $MaxCommitsShown) { $md.Add('... and more') }
        $md.Add($fence); $md.Add('')
    }
    foreach ($w in $Repo.dirtyWorktrees) {
        $md.Add("#### Worktree ``$($w.path)`` ($($w.branch)) has uncommitted changes"); $md.Add('')
        $md.Add($fence); $w.files | ForEach-Object { $md.Add($_) }; $md.Add($fence); $md.Add('')
    }
}

$withIssues = @($repos | Where-Object hasIssues)
$active     = @($withIssues | Where-Object isActive)
$inactive   = @($withIssues | Where-Object { -not $_.isActive })
$filtered   = @($repos | Where-Object { $_.hasAnyRemote -and -not $_.primaryRemote })

$md.Add('# Git Repository Status')
$md.Add('')
$md.Add("Generated: $timestamp  ")
$md.Add("Scanned: ``$SourceDir``  ")
$md.Add("Activity window: $(if ($ActiveWithin) { $ActiveWithin } else { 'none - everything is cloned' })")
$md.Add('')
$md.Add('This report names files and commit messages. Keep it local; share only the clone list.')
$md.Add('')
$md.Add('## Summary')
$md.Add('')
$md.Add("- Repositories found: $($repos.Count)")
$md.Add("- In the clone list: $($cloneable.Count)")
$md.Add("- With work that re-cloning would lose: $($withIssues.Count) ($($active.Count) active, $($inactive.Count) inactive)")
$md.Add("- With no remote at all: $(@($repos | Where-Object { -not $_.hasAnyRemote }).Count)")
if ($RemoteHosts.Count -gt 0) { $md.Add("- Left out, no remote on $($RemoteHosts -join ', '): $($filtered.Count)") }
$md.Add('')
$md.Add('Files ignored by `.gitignore` - `.env` files, local secrets, build output - are not checked and will not be on the new machine. Copy what you need by hand.')
$md.Add('')

if ($active.Count) {
    $md.Add('## Active repositories with unsaved work')
    $md.Add('')
    $md.Add('Inside the activity window. Commit and push - or copy - before you migrate.')
    $md.Add('')
    $active | ForEach-Object { Add-RepoSection $_ }
}
if ($inactive.Count) {
    $md.Add('## Inactive repositories with unsaved work')
    $md.Add('')
    $md.Add('Outside the activity window, so not cloned by default (`-ActiveWithin ""` clones them).')
    $md.Add('')
    $inactive | ForEach-Object { Add-RepoSection $_ }
}
if ($filtered.Count) {
    $md.Add('## Left out by the host filter')
    $md.Add('')
    $filtered | ForEach-Object { $md.Add("- $($_.name)") }
    $md.Add('')
}
if (-not $withIssues.Count) {
    $md.Add('## All repositories are clean')
    $md.Add('')
}

$md -join "`n" | Set-Content -Path $statusPath -Encoding UTF8

Write-Host ""
Write-Host "=== Audit Complete ===" -ForegroundColor Cyan
Write-Host "  Repositories found:        $($repos.Count)" -ForegroundColor Gray
Write-Host "  In the clone list:         $($cloneable.Count)" -ForegroundColor Gray
Write-Host "  With unsaved work:         $($withIssues.Count)" -ForegroundColor $(if ($withIssues.Count) { 'Yellow' } else { 'Green' })
Write-Host ""
Write-Host "  Clone list (share this): $cloneListPath" -ForegroundColor Green
Write-Host "  Status (keep local):     $statusPath" -ForegroundColor $(if ($withIssues.Count) { 'Yellow' } else { 'Gray' })
Write-Host ""
