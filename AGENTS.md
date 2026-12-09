# Agent guide

This repo audits a machine before a move and restores it on the new one. Read
`README.md` first: it is the user's documentation and the source of truth for how
each script is run. This file is what an agent needs on top of that.

## Running an audit for someone

"Run the audit" means the one command for the platform you are on, from the README:

| Platform | Command | Writes to |
|---|---|---|
| macOS | `pwsh mac/Audit-MacSetup.ps1` | `mac/audit-output/` |
| Windows | `pwsh windows/Audit-WindowsSetup.ps1` | `windows/audit-output/` |
| Git repos | `pwsh git/Audit-GitRepos.ps1 -SourceDir <folder>` | `git/audit-output/` |

- The Git audit is separate. Run it only when asked, and ask which folder to scan.
  Don't add `-Fetch` unless the user asks: it changes their repositories'
  remote-tracking refs.
- Never run the restore side (`bootstrap.sh`, `brew bundle install`,
  `Install-WindowsSetup.ps1`, `Clone-Repos.ps1`) without being asked. It installs
  software. The Windows and Git restore scripts have `-DryRun`: use it first.
- The Mac audit takes about a minute with cask discovery. `-SkipCaskDiscovery` takes
  seconds and is fine for checking that the script runs, but not for the user's real
  output.
- Exit code 1 from an audit usually means it is **incomplete, not failed**. Both
  files are still written. The top of each file, and the end of the console output,
  say what's missing and how to fix it. Relay that to the user. Don't just retry.
- Check the output, not just the exit code: read the Brewfile or JSON and the `.md`
  report, and look for entries that seem wrong (a cask for the wrong app, a
  duplicate, a package that can't install).

## Mac audit: things that have gone wrong before

- `brew bundle dump` runs every package tool it finds on the PATH (uv, cargo, go,
  npm, `code`, krew, mas) to list their packages. A tool too old for the options
  brew passes makes that dump fail. The audit dumps one type at a time, so only
  that type is lost and reported. The fix is on the user's machine: update the tool
  (e.g. `uv self update`), or skip it with `HOMEBREW_BUNDLE_DUMP_NO_<TYPE>=1`. Ask
  before you upgrade the user's tools.
- Homebrew 7 removed `brew bundle dump --describe`: descriptions are the default.
- Homebrew disables casks (e.g. `skype`, `keepassx`). `brew bundle install` fails on
  them, so the audit comments them out. Watch for this when Homebrew changes.
- Casks that run a `.pkg` installer have no `app` artifact. The audit matches them
  through their `uninstall` steps (`delete` path, `quit`/`signal`/`pkgutil` bundle
  ID, or a `pkgutil` ID ending in the app's name). Package receipts from `pkgutil
  --file-info` are not reliable: self-updating apps replace them.
- When several casks match, the one named exactly after the app wins, e.g.
  `microsoft-onenote`, not the `microsoft-office` suite.

## Privacy

- `audit-output/` is in `.gitignore`. Never commit it, and don't paste its contents
  anywhere outside the conversation.
- The Brewfile, the install lists, the clone list and the Mac/Windows reports must not
  contain local paths or machine names. Home paths in error text are replaced with
  `~` (`Hide-Home` in the Mac audit). Keep it that way when you add output.
- The Git report (`REPO-STATUS-*.md`) names files and commit messages: it stays
  local.

## Changing the scripts

- PowerShell 7 (`#Requires -Version 7.0`), except `mac/bootstrap.sh`, which runs on
  a new Mac before PowerShell is there.
- Each script's comment-based help (`.DESCRIPTION`, `.PARAMETER`) and the README
  describe the same behaviour. Update both together.
- Parse-check after editing:
  `pwsh -NoProfile -c '$e=$null; [System.Management.Automation.Language.Parser]::ParseFile("<script>",[ref]$null,[ref]$e) | Out-Null; $e'`
- Test with `-OutputDir` pointing at a temporary folder, so the user's real output is
  left alone. Set `HOMEBREW_NO_AUTO_UPDATE=1` to keep brew quiet and quick.
- To test failure handling on the Mac:
  - an old tool: put a fake script first on the PATH that exits 2, e.g. a `uv` that
    prints `error: unexpected argument` to stderr
  - a missing `mas`: take `/opt/homebrew/bin` off the PATH and add a folder with a
    **wrapper** `brew` script (`exec /opt/homebrew/bin/brew "$@"`). A symlinked
    `brew` breaks Homebrew's prefix detection.
- To check a Brewfile parses without installing anything:
  `brew bundle list --all --file <Brewfile>`
- The Windows scripts can only be run as a whole on Windows. On a Mac, parse-check
  them, and test single sections: cut a section out of the script (from its
  `Write-Host "Scanning ..."` line to the next `# ----` divider), define `Test-Cmd`
  and `Add-AuditWarning`, and run it with fake `npm`, `wsl` or `winget` scripts on the
  PATH. A fake `wsl` must write UTF-16LE (pipe through `iconv -t UTF-16LE`), as the
  real one does.

## Windows audit: things that have gone wrong before

- Scan failures go through `Add-AuditWarning`. They are saved as `audit_warnings` in
  the install list, which the installer shows before it starts, and the audit exits 1.
- Some tools exit non-zero but still give usable output. Keep that output and add a
  warning; don't throw it away:
  - `npm list -g` exits 1 when it finds dependency problems
  - `winget export` can fail after writing part of the list
  - `wsl --list` exits non-zero when no distros are installed, which isn't a failure
- winget can be disabled by Group Policy. The audit says so; only an administrator
  can fix it.
- Chocolatey 1.x needs `--local-only` to list local packages; 2.x doesn't accept it.
- Write in the README's style: plain, direct, second person, short sentences.
