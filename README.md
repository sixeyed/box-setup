# box-setup

Find out what moving to a new machine would lose, then put the rest back with the
tools you already have.

On the old machine, an **audit** records what's installed and which Git work isn't
safe anywhere else yet. It writes the results to files you can read and edit. On the
new machine, you restore from those files: with `brew bundle` on a Mac, and with this
repo's install and clone scripts on Windows and for Git.

| | Old machine | You review | New machine |
|---|---|---|---|
| **macOS** apps and tools | `mac/Audit-MacSetup.ps1` | `Brewfile-<date>` | `mac/bootstrap.sh <Brewfile>` |
| **Windows** apps and tools | `windows/Audit-WindowsSetup.ps1` | `install-list-<date>.json` | `windows/Install-WindowsSetup.ps1` |
| **Git** repositories | `git/Audit-GitRepos.ps1` | `clone-repos-<date>.json` | `git/Clone-Repos.ps1` |

The audits need PowerShell 7 (`pwsh`), which runs on macOS, Windows and Linux. The Git
scripts work on all three. App settings and dotfiles are out of scope: use a dotfiles
manager such as [chezmoi](https://www.chezmoi.io/) alongside this.

## Review before you restore

Each audit writes two files into `audit-output/` beside the script:

- **The install file** - a Brewfile, or a JSON list - is what the new machine
  installs from. It lists one package or repository per line. **Read it and delete
  the lines you don't want.** That's the point of doing this, rather than copying
  the whole machine.
- **The report** (`.md`) is the part you'd otherwise only find out about too late:
  apps that need installing by hand and, for Git, work that isn't pushed anywhere.

Editing the install files:

- **Brewfile:** each package has a comment line above it saying what it is. Delete
  the package line, and its comment if you like.
- **JSON lists:** each entry is on one line, so delete the whole line. A comma left
  at the end of the list is fine, because the scripts accept it.

None of the files contain local paths or machine names, except the Git report, which
names files and commit messages. **Keep the Git report to yourself.** The other files
are fine to copy to the new machine any way you like. The Git clone list does contain
your remote URLs, private repositories included.

`audit-output/` is in `.gitignore`, so you can't commit an audit by accident.

## macOS

On the old Mac, with [Homebrew](https://brew.sh) 7 or later and PowerShell installed
(`brew install powershell mas`):

```bash
pwsh mac/Audit-MacSetup.ps1
```

The Brewfile starts from `brew bundle dump`: taps, formulae, casks, App Store apps
(through `mas`), VS Code extensions, and Go, Cargo, uv, npm and Krew packages, each
with a description. The audit then looks at the apps you installed *without*
Homebrew. If a cask installs that exact app, the cask is added in a section of its
own. That means an app of exactly the same name or, for casks that run an installer
package, one whose bundle ID or path the cask names. Everything else goes in the
report as a manual install.

The report starts with anything to sort out before you restore:

- Packages Homebrew has disabled. They're commented out of the Brewfile, because
  `brew bundle install` would fail on them. Deprecated ones stay in, with a note.
- Packages that need a tool the Brewfile doesn't install, such as Cargo packages
  when Rust came from rustup. Install the tool first, or delete those lines.

`brew bundle dump` runs the package tools it finds on the PATH, such as uv, cargo,
go and npm, to list their packages. If one is too old for the options brew passes,
the audit carries on without that tool's packages. It writes both files anyway,
lists what's missing at the top of each and on screen, and exits with code 1. Update
the tool (for example `uv self update`) and audit again. To leave a tool's packages
out on purpose, set brew's variable, for example `HOMEBREW_BUNDLE_DUMP_NO_UV=1`. The
same goes for a missing `mas`.

| Parameter | Use |
|---|---|
| `-ExcludeApps "Microsoft Word,Microsoft Excel"` | Leave apps out of the Brewfile, e.g. ones tied to a licence or a company installer |
| `-SkipCaskDiscovery` | Don't look up casks for apps installed another way. Much faster |
| `-ApplicationsPath` | Scan a folder other than `/Applications` |

On the new Mac, you don't need PowerShell or this repo, only the Brewfile:

```bash
./bootstrap.sh Brewfile-2026-01-05     # installs Homebrew, then the Brewfile
# or, if Homebrew is already there:
brew bundle install --file Brewfile-2026-01-05
```

## Windows

On the old PC:

```powershell
pwsh windows/Audit-WindowsSetup.ps1
```

The install list covers winget, Chocolatey, Scoop, PowerShell modules, global npm
packages, `pip --user` packages, WSL distros and Windows features. The report covers
everything the installer can't do: Store apps, Visual Studio workloads, .NET SDKs,
portable tools, and programs in Add/Remove Programs that no package manager covers.
When the audit isn't sure whether a program is covered, it lists it anyway.
The install list also includes Visual Studio Code extensions when `code` is on
the PATH. Install VS Code and make `code` available before restoring them.

The audit uses WMI to list Windows features when the DISM query needs elevation.
If a scan fails, both files say what's missing and the audit exits with code 1.
Fix the reported problem and audit again before you rely on the install list.
Scoop apps with failed installs are left out and reported. The installer also
shows any warnings saved in the install list. If pip fails with `PYTHONPATH` set,
the audit retries without it and reports the environment problem.

| Parameter | Use |
|---|---|
| `-PortableFolder C:\tools` | List the portable tools in this folder, one subfolder per tool |
| `-ProbeVersions` | For portable tools without a version resource, run them with `--version` to ask. Console programs only, with a time limit |
| `-ExcludeAddRemove` | Regular expressions for Add/Remove entries to leave out. The default drops runtimes and Windows updates |
| `-ExcludeWslDistros` | WSL distros not to reinstall. The default skips Docker Desktop's, Rancher Desktop's and Podman's |
| `-IncludeSystemAppx` | Include system Store packages in the report. There are a lot of them |

Chocolatey and Windows features need an elevated shell, and the Scoop installer
refuses to run in one. So on the new PC, run the install twice:

```powershell
# as Administrator
pwsh windows/Install-WindowsSetup.ps1 -InstallListPath .\install-list-2026-01-05.json -SkipScoop -DryRun
# then as yourself
pwsh windows/Install-WindowsSetup.ps1 -InstallListPath .\install-list-2026-01-05.json -SkipChoco -SkipFeatures -DryRun
```

Drop `-DryRun` when the output looks right. Every channel has a `-Skip...` switch.
WSL distros come back as fresh installs: the files inside them don't move.

## Git repositories

On the old machine, point the audit at the folder your repositories live in:

```bash
pwsh git/Audit-GitRepos.ps1 -SourceDir ~/src -Fetch
```

It finds every repository under that folder. Each one goes in the clone list with its
remotes, checked-out branch and date of last activity. The report lists the work
that re-cloning would lose:

- uncommitted changes
- commits on **any** local branch that no remote has, including branches you never
  pushed
- stashes
- uncommitted changes in linked worktrees, wherever they are
- repositories with no remote at all

Files ignored by `.gitignore` aren't checked, and they won't be on the new machine.
That includes `.env` files and local secrets, so copy what you need yourself.

| Parameter | Use |
|---|---|
| `-SourceDir` | Folder to search. Required |
| `-Fetch` | Run `git fetch --all` first, so "unpushed" is judged against the remotes as they are now |
| `-ActiveWithin 6m` | Default activity window for cloning, e.g. `30d`, `6m`, `1y`. `""` means clone everything. Default `6m` |
| `-RemoteHosts github.com,gitlab.com` | Keep only remotes on these hosts. Repositories with none are left out of the clone list |
| `-SkipDirs` | Folder names not to search inside. Default `node_modules` |

On the new machine, set up your SSH keys or Git credentials, then:

```bash
pwsh git/Clone-Repos.ps1 -CloneListPath ./clone-repos-2026-01-05.json -TargetDir ~/src -DryRun
```

This recreates the same folder layout under `-TargetDir`, adds each repository's
other remotes and checks out the branch you had checked out. It only clones
repositories inside the activity window: pass `-ActiveWithin ""` to clone the rest.
Folders that already exist are skipped. `-Force` replaces them, and asks first for
each one.

## Licence

MIT - see [LICENSE](LICENSE).
