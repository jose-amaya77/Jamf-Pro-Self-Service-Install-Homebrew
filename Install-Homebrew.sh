#!/bin/bash
# Jamf Pro Self Service: run as root; install Homebrew for the console user.
# Requires Apple Silicon, macOS 15+, and access to Apple's Software Update
# servers and Homebrew's GitHub/download endpoints. Installs missing CLT.
# No Jamf parameters required. Output is captured in the Jamf policy log.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

log() { printf '[Homebrew] %s\n' "$*"; }
fail() { log "ERROR: $*" >&2; exit 1; }

[[ "$EUID" -eq 0 ]] || fail 'Run through a Jamf policy as root.'
[[ "$(/usr/bin/uname -m)" == arm64 ]] || fail 'This script requires native Apple Silicon execution; do not run under Rosetta.'
osVersion=$(/usr/bin/sw_vers -productVersion)
[[ "${osVersion%%.*}" -ge 15 ]] || fail 'macOS 15 or newer is required.'

# Query the active GUI session, not whoami (which would return root).
consoleUser=$(/usr/sbin/scutil <<< 'show State:/Users/ConsoleUser' |
        /usr/bin/awk '/Name :/ {print $3; exit}')
case "$consoleUser" in
        ''|root|loginwindow|_mbsetupuser|_* ) fail 'No eligible logged-in console user.' ;;
esac
consoleUID=$(/usr/bin/id -u "$consoleUser")
[[ "$consoleUID" -ge 501 ]] || fail 'Console account is not a regular user.'
consoleGroup=$(/usr/bin/id -gn "$consoleUser")
log "Target account: $consoleUser (UID $consoleUID)"

# Root invokes sudo only to change identity. Homebrew itself gets no sudo.
# A login environment also avoids inheriting Jamf's working directory/HOME.
runAsUser() {
        /usr/bin/sudo -n -i -u "$consoleUser" /usr/bin/env \
                NONINTERACTIVE=1 HOMEBREW_NO_SUDO=1 "$@"
}

prefix=/opt/homebrew
brew="$prefix/bin/brew"
lockDir=/private/var/run/com.local.homebrew-selfservice.lock
/bin/mkdir "$lockDir" 2>/dev/null || fail "Another run may be active: $lockDir"
tempDir=''
cltPlaceholder=/private/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
createdCLTPlaceholder=0
cleanup() {
        if [[ "$createdCLTPlaceholder" -eq 1 ]]; then
                /bin/rm -f "$cltPlaceholder"
        fi
        [[ -z "$tempDir" ]] || /bin/rm -rf "$tempDir"
        /bin/rmdir "$lockDir" 2>/dev/null || true
}
trap cleanup EXIT

# Never silently reassign another user's installation or follow a prefix link.
[[ ! -L "$prefix" ]] || fail "$prefix is a symlink; review it manually."
if [[ -e "$prefix" ]]; then
        [[ -d "$prefix" ]] || fail "$prefix is not a directory."
        [[ "$(/usr/bin/stat -f '%u' "$prefix")" == "$consoleUID" ]] ||
                fail "$prefix belongs to another account; review ownership before proceeding."
fi

if [[ ! -x "$brew" ]]; then
        tempDir=$(/usr/bin/mktemp -d /private/tmp/homebrew-selfservice.XXXXXX)

        # xcrun resolves the real Git instead of Apple's installer stub.
        gitPath=$(/usr/bin/xcrun --find git 2>/dev/null) || gitPath=''
        if [[ -z "$gitPath" || "$gitPath" == /usr/bin/git || ! -x "$gitPath" ]]; then
                cltDir=/Library/Developer/CommandLineTools
                if [[ -x "$cltDir/usr/bin/git" ]] && "$cltDir/usr/bin/git" --version >/dev/null 2>&1; then
                        log 'Selecting existing Command Line Tools.'
                        /usr/bin/xcode-select --switch "$cltDir"
                else
                        log 'Looking for Command Line Tools through Apple Software Update.'
                        # Homebrew uses this marker to request on-demand CLT updates.
                        # Only remove the marker on exit if this run created it.
                        if [[ ! -e "$cltPlaceholder" && ! -L "$cltPlaceholder" ]]; then
                                (set -o noclobber; : > "$cltPlaceholder") ||
                                        fail 'Could not create the Command Line Tools update marker.'
                                createdCLTPlaceholder=1
                        fi
                        if ! LC_ALL=C /usr/sbin/softwareupdate --list > "$tempDir/softwareupdate.txt" 2>&1; then
                                /bin/cat "$tempDir/softwareupdate.txt"
                                fail 'Apple Software Update could not list available updates.'
                        fi
                        # Select the newest CLT label offered as compatible with this Mac.
                        cltLabel=$(/usr/bin/awk '
                                /^[[:space:]]*\*/ && /Command Line Tools/ {
                                        sub(/^[[:space:]]*\*[[:space:]]*(Label:[[:space:]]*)?/, "")
                                        sub(/[[:space:]]+$/, "")
                                        print
                                }' "$tempDir/softwareupdate.txt" | /usr/bin/sort -V | /usr/bin/tail -n 1)
                        if [[ -z "$cltLabel" ]]; then
                                /bin/cat "$tempDir/softwareupdate.txt"
                                fail 'Apple offered no Command Line Tools update. Deploy a compatible CLT package through Jamf, then rerun.'
                        fi
                        log "Installing $cltLabel as root. This may take several minutes."
                        /usr/sbin/softwareupdate --install "$cltLabel" --verbose ||
                                fail 'Command Line Tools installation failed.'
                        [[ -x "$cltDir/usr/bin/git" ]] ||
                                fail 'Software Update finished, but Command Line Tools Git is missing.'
                        /usr/bin/xcode-select --switch "$cltDir"
                fi
                gitPath=$(/usr/bin/xcrun --find git 2>/dev/null) ||
                        fail 'Git could not be located after configuring Command Line Tools.'
        fi
        [[ "$gitPath" != /usr/bin/git && -x "$gitPath" ]] ||
                fail 'A usable developer-tools Git is required.'
        runAsUser "$gitPath" --version ||
                fail 'Git is not usable by the target user. Check developer tools and any pending Xcode license agreement.'

        installer="$tempDir/install.sh"
        log 'Downloading the official Homebrew shell installer.'
        /usr/bin/curl --fail --silent --show-error --location \
                --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 30 \
                --max-time 300 --output "$installer" \
                https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh
        /bin/bash -n "$installer"

        # Provision only Homebrew's dedicated prefix; do not recursively chown /opt.
        if [[ ! -d "$prefix" ]]; then
                /usr/bin/install -d -o "$consoleUser" -g "$consoleGroup" -m 0755 "$prefix"
        fi
        [[ "$(/usr/bin/stat -f '%Su' /dev/console)" == "$consoleUser" ]] ||
                fail 'Console user changed; run the policy again.'
        log "Installing into $prefix as $consoleUser."
        # Root opens the protected download; bash reads it after switching users.
        runAsUser /bin/bash -s -- < "$installer"
else
        log 'Existing Homebrew found; checking it as the owning user.'
fi

[[ -x "$brew" ]] || fail 'Installer completed without creating brew.'
runAsUser "$brew" --version

# Add PATH setup once, as the user, for the account's configured login shell.
runAsUser /bin/bash -s -- <<'USER_SETUP'
set -euo pipefail
cd "$HOME"
case "${SHELL:-/bin/zsh}" in
        */zsh) profile="$HOME/.zprofile" ;;
        */bash)
                profile="$HOME/.bash_profile"
                if [[ ! -e "$profile" ]]; then
                        if [[ -e "$HOME/.bash_login" ]]; then
                                profile="$HOME/.bash_login"
                        elif [[ -e "$HOME/.profile" ]]; then
                                profile="$HOME/.profile"
                        fi
                fi
                ;;
        *) printf '[Homebrew] Configure PATH manually for shell %s.\n' "$SHELL"; exit 0 ;;
esac
line='eval "$(/opt/homebrew/bin/brew shellenv)"'
if ! /usr/bin/grep -Fqx "$line" "$profile" 2>/dev/null; then
        printf '\n# Homebrew\n%s\n' "$line" >> "$profile"
fi
USER_SETUP

log "Homebrew is ready for $consoleUser. Open a new Terminal window to use brew."
