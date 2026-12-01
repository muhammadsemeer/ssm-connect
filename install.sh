#!/usr/bin/env bash
set -euo pipefail

readonly REPO_RAW_ROOT="https://raw.githubusercontent.com/muhammadsemeer/ssm-connect"
readonly REMOTE_VERSION_URL="$REPO_RAW_ROOT/master/version"

# === Output helpers ===
say()  { printf '%s\n' "$*"; }
warn() { printf '[⚠️] %s\n' "$*" >&2; }
die()  { printf '[❌] %s\n' "$*" >&2; exit 1; }

say "[🔧] Installing ssm-connect..."

# === Detect OS and architecture ===
OS="$(uname -s)"
ARCH="$(uname -m)"
IS_MAC=false
IS_LINUX=false
IS_ARCH=false
case "$OS" in
  Darwin) IS_MAC=true ;;
  Linux)
    IS_LINUX=true
    # Arch or a derivative (Manjaro, EndeavourOS, …), by os-release's ID/ID_LIKE.
    if ( . /etc/os-release 2>/dev/null && [[ "${ID:-}" == arch || " ${ID_LIKE:-} " == *" arch "* ]] ); then
      IS_ARCH=true
    fi
    ;;
  *) die "Unsupported OS: $OS" ;;
esac

if $IS_LINUX && [[ "$EUID" -ne 0 ]]; then
  die "Please run this script using: sudo ./install.sh"
fi

# === Sudo user's context ===
DEFAULT_USER=${SUDO_USER:-$(whoami)}
home_of() {
  if command -v getent &>/dev/null; then
    getent passwd "$1" | cut -d: -f6
  elif command -v dscl &>/dev/null; then
    dscl . -read "/Users/$1" NFSHomeDirectory 2>/dev/null | awk '{print $2}'
  fi
}
HOME_DIR=$(home_of "$DEFAULT_USER")
HOME_DIR=${HOME_DIR:-$HOME}
ALIAS_DIR="$HOME_DIR/.ssm-connect"
ALIAS_FILE="$ALIAS_DIR/aliases"
VERSION_FILE="$ALIAS_DIR/version"

# === Choose binary install path ===
if $IS_MAC && [[ "$ARCH" == "arm64" ]]; then
  SCRIPT_PATH="/opt/homebrew/bin/ssm-connect"
else
  SCRIPT_PATH="/usr/local/bin/ssm-connect"
fi

# Downloads go in a directory only this run can write to. On Linux this runs as
# root, and a fixed /tmp path would let another local user swap the files run
# or installed from it.
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

# === Pick the release to install ===
# The latest tagged release, not whatever is on master. Falls back to master
# only while a just-bumped tag is still being pushed.
LATEST=$(curl -fsSL "$REMOTE_VERSION_URL" 2>/dev/null | tr -d '[:space:]') || LATEST=""
RELEASE_RAW="$REPO_RAW_ROOT/master"
if [[ -n "$LATEST" ]] && curl -fsIL "$REPO_RAW_ROOT/v$LATEST/ssm-connect.sh" >/dev/null 2>&1; then
  RELEASE_RAW="$REPO_RAW_ROOT/v$LATEST"
fi

# version_lt A B — true if dotted version A is older than B.
version_lt() {
  local IFS=. i x y
  local -a a b
  read -ra a <<<"$1"
  read -ra b <<<"$2"
  for ((i = 0; i < ${#a[@]} || i < ${#b[@]}; i++)); do
    x=${a[i]:-0}; x=${x//[^0-9]/}; x=$((10#${x:-0}))
    y=${b[i]:-0}; y=${y//[^0-9]/}; y=$((10#${y:-0}))
    (( x < y )) && return 0
    (( x > y )) && return 1
  done
  return 1
}

# === Package install helpers ===
install_if_missing_apt() {
  local pkg missing=()
  for pkg in "$@"; do
    dpkg -s "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
  done
  if (( ${#missing[@]} > 0 )); then
    say "[📦] Installing missing packages: ${missing[*]}"
    apt-get update -qq >/dev/null 2>&1
    apt-get install -y "${missing[@]}" >/dev/null 2>&1 || warn "Failed to install one or more packages."
  else
    say "[✅] All required packages are already installed."
  fi
}

install_if_missing_pacman() {
  local pkg missing=()
  for pkg in "$@"; do
    pacman -Q "$pkg" &>/dev/null || missing+=("$pkg")
  done
  if (( ${#missing[@]} > 0 )); then
    say "[📦] Installing missing packages: ${missing[*]}"
    sudo pacman -Sy --noconfirm "${missing[@]}"
  else
    say "[✅] All required packages are already installed."
  fi
}

install_if_missing_brew() {
  local pkg
  for pkg in "$@"; do
    if brew list --formula "$pkg" &>/dev/null; then
      say "[✅] $pkg already installed."
    else
      say "[📦] Installing $pkg..."
      brew install --quiet "$pkg" >/dev/null 2>&1 || warn "Failed to install $pkg"
    fi
  done
}

# === Install system packages ===
if $IS_LINUX; then
  say "[📦] Checking required packages on Linux..."
  if $IS_ARCH; then
    install_if_missing_pacman curl jq fzf unzip git base-devel
  elif command -v apt-get &>/dev/null; then
    install_if_missing_apt curl jq fzf unzip
  else
    warn "No apt-get or pacman here: install curl, jq, fzf and unzip with your package manager."
  fi
elif $IS_MAC; then
  say "[📦] Checking required packages on macOS..."
  command -v brew &>/dev/null || die "Homebrew not found. Please install it from https://brew.sh/"
  install_if_missing_brew curl jq fzf unzip bash-completion@2
fi

# === Install AWS CLI ===
if command -v aws &>/dev/null; then
  say "[✅] AWS CLI already installed."
else
  say "[🌐] Installing AWS CLI..."
  if $IS_LINUX; then
    AWSCLI_ARCH="x86_64"
    [[ "$ARCH" == "aarch64" ]] && AWSCLI_ARCH="aarch64"
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$AWSCLI_ARCH.zip" -o "$TMP_DIR/awscliv2.zip"
    unzip -q -o "$TMP_DIR/awscliv2.zip" -d "$TMP_DIR"
    "$TMP_DIR/aws/install"
  elif $IS_MAC; then
    curl -fsSL "https://awscli.amazonaws.com/AWSCLIV2.pkg" -o "$TMP_DIR/AWSCLIV2.pkg"
    sudo installer -pkg "$TMP_DIR/AWSCLIV2.pkg" -target /
  fi
fi

# === Install Session Manager Plugin ===
# From 28 May 2027 AWS refuses sessions from plugins older than this: they
# don't SigV4-sign ssmmessages:OpenDataChannel. An older install is upgraded.
readonly MIN_PLUGIN_VERSION="1.2.764.0"
readonly PLUGIN_BASE="https://s3.amazonaws.com/session-manager-downloads/plugin/latest"
readonly PLUGIN_DOCS_URL="https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html"
PLUGIN_VERSION=""
if command -v session-manager-plugin &>/dev/null; then
  PLUGIN_VERSION=$(session-manager-plugin --version 2>/dev/null || true)
fi

if [[ -n "$PLUGIN_VERSION" ]] && ! version_lt "$PLUGIN_VERSION" "$MIN_PLUGIN_VERSION"; then
  say "[✅] Session Manager Plugin $PLUGIN_VERSION already installed."
else
  if [[ -n "$PLUGIN_VERSION" ]]; then
    say "[⬆️] Session Manager Plugin $PLUGIN_VERSION is older than $MIN_PLUGIN_VERSION (required by AWS from 28 May 2027). Updating..."
  else
    say "[📦] Installing Session Manager Plugin..."
  fi
  if $IS_LINUX; then
    DEB_DIR="ubuntu_64bit"; RPM_DIR="linux_64bit"
    [[ "$ARCH" == "aarch64" ]] && { DEB_DIR="ubuntu_arm64"; RPM_DIR="linux_arm64"; }
  fi
  if $IS_LINUX && $IS_ARCH; then
    say "[📦] Installing Session Manager Plugin from AUR..."
    BUILD_DIR="$HOME_DIR/.cache/aur/aws-session-manager-plugin"
    rm -rf "$BUILD_DIR"
    sudo -u "$DEFAULT_USER" git clone --depth=1 \
      https://aur.archlinux.org/aws-session-manager-plugin.git "$BUILD_DIR"
    say "[⚙️] Building package as $DEFAULT_USER..."
    sudo -u "$DEFAULT_USER" bash -c "cd '$BUILD_DIR' && makepkg -si --noconfirm"
    rm -rf "$BUILD_DIR"
  elif $IS_LINUX && command -v dpkg &>/dev/null; then
    curl -fsSL "$PLUGIN_BASE/$DEB_DIR/session-manager-plugin.deb" -o "$TMP_DIR/session-manager-plugin.deb"
    dpkg -i "$TMP_DIR/session-manager-plugin.deb"
  elif $IS_LINUX && command -v rpm &>/dev/null; then
    curl -fsSL "$PLUGIN_BASE/$RPM_DIR/session-manager-plugin.rpm" -o "$TMP_DIR/session-manager-plugin.rpm"
    rpm -U --replacepkgs "$TMP_DIR/session-manager-plugin.rpm"
  elif $IS_LINUX; then
    warn "No dpkg or rpm here: install the Session Manager Plugin by hand: $PLUGIN_DOCS_URL"
  elif $IS_MAC; then
    if [[ "$ARCH" == "arm64" ]]; then
      PLUGIN_URL="$PLUGIN_BASE/mac_arm64/session-manager-plugin.pkg"
    else
      PLUGIN_URL="$PLUGIN_BASE/mac/session-manager-plugin.pkg"
    fi
    say "[⬇️] Downloading plugin from: $PLUGIN_URL"
    curl -fsSL "$PLUGIN_URL" -o "$TMP_DIR/session-manager-plugin.pkg"
    say "[⚙️] Installing plugin..."
    sudo installer -pkg "$TMP_DIR/session-manager-plugin.pkg" -target /
    say "[🔗] Linking binary..."
    sudo ln -sf /usr/local/sessionmanagerplugin/bin/session-manager-plugin /usr/local/bin/session-manager-plugin
  fi

  # The AUR package can lag AWS's release, so confirm what actually landed.
  PLUGIN_VERSION=$(session-manager-plugin --version 2>/dev/null || true)
  if [[ -z "$PLUGIN_VERSION" ]] || version_lt "$PLUGIN_VERSION" "$MIN_PLUGIN_VERSION"; then
    warn "Session Manager Plugin is ${PLUGIN_VERSION:-not on PATH}; AWS requires $MIN_PLUGIN_VERSION or later from 28 May 2027."
    warn "Install it by hand: $PLUGIN_DOCS_URL"
  else
    say "[✅] Session Manager Plugin $PLUGIN_VERSION installed."
  fi
fi

# === Install ssm-connect CLI ===
say "[⬇️] Installing ssm-connect ${LATEST:-(latest)} to $SCRIPT_PATH"
curl -fsSL "$RELEASE_RAW/ssm-connect.sh" -o "$TMP_DIR/ssm-connect"
[[ -s "$TMP_DIR/ssm-connect" ]] || die "Downloaded ssm-connect is empty."
sudo mkdir -p "$(dirname "$SCRIPT_PATH")"
sudo install -m 0755 "$TMP_DIR/ssm-connect" "$SCRIPT_PATH"

# Before 2.9.0, --update on Apple Silicon wrote a second copy to /usr/local/bin
# that never ran, because /opt/homebrew/bin comes first on PATH.
if $IS_MAC && [[ "$ARCH" == "arm64" && -f /usr/local/bin/ssm-connect ]]; then
  sudo rm -f /usr/local/bin/ssm-connect
  say "[🧹] Removed the stale copy at /usr/local/bin/ssm-connect."
fi

# === Install bash completion ===
say "[⌨️ ] Installing bash completion..."
COMPLETION_DIR=""
if $IS_MAC; then
  # bash-completion@2 lazy-loads command-named files from here.
  command -v brew &>/dev/null && COMPLETION_DIR="$(brew --prefix)/share/bash-completion/completions"
elif $IS_ARCH; then
  COMPLETION_DIR="/usr/share/bash-completion/completions"
elif $IS_LINUX; then
  if [[ -d /etc/bash_completion.d ]]; then
    COMPLETION_DIR="/etc/bash_completion.d"
  elif [[ -d /usr/share/bash-completion/completions ]]; then
    COMPLETION_DIR="/usr/share/bash-completion/completions"
  fi
fi

if [[ -n "$COMPLETION_DIR" ]]; then
  mkdir -p "$COMPLETION_DIR"
  if curl -fsSL "$RELEASE_RAW/completions/ssm-connect.bash" -o "$COMPLETION_DIR/ssm-connect" 2>/dev/null; then
    say "[✅] Bash completion installed to $COMPLETION_DIR/ssm-connect"
    say "[ℹ️] Restart your shell or run: source $COMPLETION_DIR/ssm-connect"
    if $IS_MAC; then
      say "[ℹ️] macOS: completion runs in bash (not the default zsh). Add to ~/.bash_profile:"
      say '       [[ -r "$(brew --prefix)/etc/profile.d/bash_completion.sh" ]] && . "$(brew --prefix)/etc/profile.d/bash_completion.sh"'
    fi
  else
    say "[ℹ️] Skipped bash completion (download failed)."
  fi
else
  say "[ℹ️] Could not detect a bash-completion directory; skipping completion install."
fi

# === Install zsh completion ===
say "[⌨️ ] Installing zsh completion..."
ZSH_COMPLETION_DIR=""
if $IS_MAC; then
  command -v brew &>/dev/null && ZSH_COMPLETION_DIR="$(brew --prefix)/share/zsh/site-functions"
elif $IS_LINUX; then
  if [[ -d /usr/local/share/zsh/site-functions ]]; then
    ZSH_COMPLETION_DIR="/usr/local/share/zsh/site-functions"
  else
    ZSH_COMPLETION_DIR="/usr/share/zsh/site-functions"
  fi
fi

if [[ -n "$ZSH_COMPLETION_DIR" ]]; then
  mkdir -p "$ZSH_COMPLETION_DIR"
  if curl -fsSL "$RELEASE_RAW/completions/ssm-connect.zsh" -o "$ZSH_COMPLETION_DIR/_ssm-connect" 2>/dev/null; then
    say "[✅] Zsh completion installed to $ZSH_COMPLETION_DIR/_ssm-connect"
    if $IS_MAC; then
      say "[ℹ️] zsh: ensure ~/.zshrc has Homebrew's site-functions on fpath before compinit:"
      say '       FPATH="$(brew --prefix)/share/zsh/site-functions:$FPATH"'
      say "       autoload -Uz compinit && compinit"
    else
      say "[ℹ️] zsh: run 'compinit' or open a new shell to load completion."
    fi
  else
    say "[ℹ️] Skipped zsh completion (download failed)."
  fi
fi

# === Setup alias and version config ===
say "[📁] Setting up config directory at $ALIAS_DIR"
mkdir -p "$ALIAS_DIR"
touch "$ALIAS_FILE"
chmod 700 "$ALIAS_DIR"
chmod 600 "$ALIAS_FILE"

printf '%s\n' "${LATEST:-0.0.0}" > "$VERSION_FILE"
chmod 644 "$VERSION_FILE"

# === Set ownership on Linux ===
# "user:" is the user's own login group, whatever it is named.
if $IS_LINUX && id "$DEFAULT_USER" &>/dev/null; then
  say "[🔧] Adjusting ownership..."
  chown -R "$DEFAULT_USER": "$ALIAS_DIR"
fi

say ""
say "[✅] 'ssm-connect' installed successfully!"
say "[ℹ️] Run: ssm-connect --help"
