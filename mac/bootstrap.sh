#!/bin/bash
#
# Sets up a new Mac from a Brewfile made by Audit-MacSetup.ps1: installs Homebrew
# if it is missing, then everything in the Brewfile.
#
#   ./bootstrap.sh                 # just install Homebrew
#   ./bootstrap.sh Brewfile-2026-01-05
#
# Safe to run again: Homebrew skips what is already installed.
#
set -euo pipefail

brewfile="${1:-}"
if [[ -n "$brewfile" && ! -f "$brewfile" ]]; then
    echo "Brewfile not found: $brewfile" >&2
    exit 1
fi

if command -v brew &> /dev/null; then
    echo "✓ Homebrew already installed"
else
    echo "Installing Homebrew..."
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

    # The installer does not change this shell's PATH.
    if [[ -x /opt/homebrew/bin/brew ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    else
        eval "$(/usr/local/bin/brew shellenv)"
    fi
    echo "✓ Homebrew installed"
    echo "  Add Homebrew to your shell profile as the installer suggests above,"
    echo "  or new terminals will not find brew."
fi

if [[ -z "$brewfile" ]]; then
    echo ""
    echo "Next: brew bundle install --file <Brewfile>"
    exit 0
fi

if grep -q '^mas ' "$brewfile"; then
    echo ""
    echo "This Brewfile installs App Store apps: sign in to the App Store before going on."
    read -r -p "Press Enter when you're signed in (Ctrl+C to stop)... "
fi

echo ""
echo "Installing from $brewfile..."
# brew bundle carries on past a package that fails and lists the failures at the end.
brew bundle install --file "$brewfile"
