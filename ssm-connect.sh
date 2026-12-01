#!/usr/bin/env bash
#
# ssm-connect — connect to EC2 instances over AWS SSM, with aliases, groups,
# file transfer (SCP-over-S3), and self-update.
#
# This script is distributed and self-updated as a SINGLE file (see --update).
# Keep it self-contained: do not split it into sourced libraries, or the
# install/update mechanism breaks.

set -euo pipefail

# ============================================================================
# Configuration
# ============================================================================
readonly AWS_PROFILE="ssm-session-manager"
# Common flags appended to every aws invocation. load_aws_region adds the
# region once the profile exists.
AWS_ARGS=(--profile "$AWS_PROFILE")
AWS_REGION_IN_USE=""

readonly CONFIG_DIR="$HOME/.ssm-connect"
# Settings saved with --config, one key=value per line. Nothing about any one
# AWS account is built in: the region comes from the AWS profile, and --scp
# asks for its bucket the first time it runs.
readonly SETTINGS_FILE="$CONFIG_DIR/config"
readonly SETTING_KEYS=(region scp-bucket scp-user scp-aws-profile)
readonly ALIAS_FILE="$CONFIG_DIR/aliases"
readonly VERSION_FILE="$CONFIG_DIR/version"
readonly CHANGELOG_PATH="$CONFIG_DIR/CHANGELOG.md"
readonly CACHE_DIR="$HOME/.cache/ssm-connect"
readonly USAGE_FILE="$CACHE_DIR/usage"
# The installed copy, wherever it is: install.sh puts it in /opt/homebrew/bin
# on Apple Silicon Macs and /usr/local/bin elsewhere. --update and --uninstall
# act on the one that runs, the first on PATH.
SCRIPT_PATH=$(command -v ssm-connect 2>/dev/null || true)
readonly SCRIPT_PATH="${SCRIPT_PATH:-/usr/local/bin/ssm-connect}"
# --scp settings, filled in by load_scp_settings.
SCP_BUCKET="" SCP_USER="" SCP_HOME="" SCP_AWS_PROFILE=""
# How long to wait (seconds) for the SSM agent to pick up a command before
# giving up. Only the Pending phase is bounded — once the command is running,
# we wait as long as it takes, since a large transfer legitimately can.
readonly SSM_PENDING_TIMEOUT="${SSM_PENDING_TIMEOUT:-600}"
# How long (seconds) the copy may run on the instance before SSM kills it.
# AWS-RunShellScript defaults to 3600, which cuts large transfers short;
# 172800 (48h) is the most the document accepts.
readonly SSM_EXECUTION_TIMEOUT="${SSM_EXECUTION_TIMEOUT:-172800}"
# Oldest session-manager-plugin AWS accepts from 28 May 2027: older ones don't
# SigV4-sign ssmmessages:OpenDataChannel, so the session never opens.
readonly MIN_PLUGIN_VERSION="1.2.764.0"
readonly PLUGIN_DOCS_URL="https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html"

readonly AWS_CRED_FILE="$HOME/.aws/credentials"
readonly AWS_CONFIG_FILE="$HOME/.aws/config"

readonly REPO_RAW_ROOT="https://raw.githubusercontent.com/muhammadsemeer/ssm-connect"
readonly REPO_RAW="$REPO_RAW_ROOT/master"
# master only says which version is latest; the files themselves are fetched
# from that version's tag (_fetch_release_file).
readonly REMOTE_VERSION_URL="$REPO_RAW/version"

# Release files are signed with this SSH key (update-version.sh runs
# ssh-keygen -Y sign), and --update and the completion installers refuse any
# file whose signature doesn't verify. So a push to the repo, or a hijacked
# GitHub account, can't ship code without the private key. To rotate it, add
# the new key as a second line in a release signed with the old one, and drop
# the old line a release later.
readonly RELEASE_SIGNER_ID="ssm-connect-release"
readonly RELEASE_SIG_NAMESPACE="ssm-connect"
readonly RELEASE_SIGNERS='ssm-connect-release namespaces="ssm-connect" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDJ4q1qyATmBdW8RBsWaLEVvCif3dXOWkD7Nl3Is0OsC'

# Per user, not in a shared /tmp, where another account could plant the
# banner text shown here or block writing it.
readonly UPDATE_INFO_FILE="$CACHE_DIR/update-info"
readonly LAST_CHECK_FILE="$CACHE_DIR/last-check"

# Mark the lines ssm-connect adds, with the user's OK, to a shell startup file
# to turn completion on, so --uninstall can find and remove them.
readonly RC_BLOCK_BEGIN="# >>> ssm-connect completion >>>"
readonly RC_BLOCK_END="# <<< ssm-connect completion <<<"

# Colours, populated by setup_colors() once we know whether stdout is a TTY.
C_GRP=""; C_DIM=""; C_HDR=""; C_RESET=""

# ============================================================================
# Output helpers
# ============================================================================
say()  { printf '%s\n' "$*"; }
warn() { printf '[⚠️] %s\n' "$*" >&2; }
die()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

setup_colors() {
  if [[ -t 1 ]]; then
    C_GRP=$'\033[36m'    # cyan — group name
    C_DIM=$'\033[90m'    # gray — ungrouped marker
    C_HDR=$'\033[1m'     # bold — header row
    C_RESET=$'\033[0m'
  fi
}

# ============================================================================
# Runtime setup
# ============================================================================
init_runtime() {
  mkdir -p "$CONFIG_DIR" "$CACHE_DIR"
  touch "$ALIAS_FILE"
  chmod 600 "$ALIAS_FILE"
  setup_colors
}

# require_tools cmd... — abort if any named command is missing.
require_tools() {
  local cmd missing=()
  for cmd in "$@"; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  (( ${#missing[@]} == 0 )) || die "Missing required tool(s): ${missing[*]}"
}

# ============================================================================
# Versioning & self-update
# ============================================================================

# Strip surrounding whitespace/newlines and a leading 'v' from a version string.
_normalize_version() {
  local v="$1"
  v="${v//[$'\t\r\n ']/}"
  echo "${v#v}"
}

# Compare two versions. Echoes 1 if $1 > $2, -1 if $1 < $2, 0 if equal.
_version_cmp() {
  local a b
  a=$(_normalize_version "$1")
  b=$(_normalize_version "$2")
  [[ "$a" == "$b" ]] && { echo 0; return; }

  local IFS=.
  local -a av bv
  av=($a); bv=($b)

  local i max=${#av[@]} x y
  (( ${#bv[@]} > max )) && max=${#bv[@]}
  for ((i = 0; i < max; i++)); do
    x=${av[i]:-0}; x=${x//[^0-9]/}; x=${x:-0}
    y=${bv[i]:-0}; y=${y//[^0-9]/}; y=${y:-0}
    (( 10#$x > 10#$y )) && { echo 1; return; }
    (( 10#$x < 10#$y )) && { echo -1; return; }
  done
  echo 0
}

# Current installed version (normalized), or 0.0.0 if unknown.
_read_local_version() {
  if [[ -f "$VERSION_FILE" ]]; then
    _normalize_version "$(cat "$VERSION_FILE")"
  else
    echo "0.0.0"
  fi
}

# Print the remote version on success (exit 0); print nothing and exit 1 on
# any network/server failure or empty response.
_fetch_remote_version() {
  local remote
  remote=$(curl -fsSL "$REMOTE_VERSION_URL" 2>/dev/null) || return 1
  remote=$(_normalize_version "$remote")
  [[ -n "$remote" ]] || return 1
  echo "$remote"
}

# Verify <file> against its detached SSH signature <sig> and RELEASE_SIGNERS.
_verify_signature() {
  local file="$1" sig="$2" signers rc=0
  command -v ssh-keygen &>/dev/null || { warn "ssh-keygen (OpenSSH) is needed to verify downloads."; return 1; }
  signers=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-signers.XXXXXX")
  printf '%s\n' "$RELEASE_SIGNERS" > "$signers"
  ssh-keygen -Y verify -f "$signers" -I "$RELEASE_SIGNER_ID" -n "$RELEASE_SIG_NAMESPACE" \
    -s "$sig" < "$file" >/dev/null 2>&1 || rc=1
  rm -f "$signers"
  return "$rc"
}

# Download <path> as released in v<version> into <dest>, and fail, saying why,
# unless its signature (<path>.sig in the same release) verifies.
_fetch_release_file() {
  local version="$1" path="$2" dest="$3" sig rc=0
  local url="$REPO_RAW_ROOT/v$version/$path"
  sig=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-sig.XXXXXX")
  if ! curl -fsSL "$url" -o "$dest" || ! curl -fsSL "$url.sig" -o "$sig"; then
    warn "Could not download $path for v$version."
    rc=1
  elif ! _verify_signature "$dest" "$sig"; then
    warn "$path in v$version is not signed by the ssm-connect release key; refusing it."
    rc=1
  fi
  rm -f "$sig"
  return "$rc"
}

# Refresh the update banner file. Returns:
#   0 = update available (banner written)
#   1 = up to date (banner emptied)
#   2 = could not reach server (banner left untouched, no nagging)
check_for_update() {
  local local_version remote_version
  local_version=$(_read_local_version)
  remote_version=$(_fetch_remote_version) || return 2

  if [[ "$(_version_cmp "$remote_version" "$local_version")" == "1" ]]; then
    {
      echo "[⬆️] New version available: $remote_version (current: $local_version)"
      echo "[ℹ️] Run: ssm-connect --update to upgrade."
    } > "$UPDATE_INFO_FILE"
    return 0
  fi

  : > "$UPDATE_INFO_FILE"  # up to date — clear any stale banner
  return 1
}

show_update_info() {
  [[ -s "$UPDATE_INFO_FILE" ]] && cat "$UPDATE_INFO_FILE"
  return 0
}

# Run the update check at most once per calendar day (in the background).
run_daily_update_check() {
  local today rc=0
  today=$(date +%Y-%m-%d)

  if [[ -f "$LAST_CHECK_FILE" && "$(cat "$LAST_CHECK_FILE")" == "$today" ]]; then
    return 0
  fi

  check_for_update || rc=$?
  # Only record the check if we actually reached the server (rc 0 or 1);
  # a transient network failure (rc 2) should be retried on the next run.
  if [[ $rc -ne 2 ]]; then
    echo "$today" > "$LAST_CHECK_FILE"
  fi
}

# Detect the platform's bash-completion directory, or print nothing.
detect_completion_dir() {
  case "$(uname -s)" in
    Darwin)
      # bash-completion@2 lazy-loads command-named files from here. (macOS
      # defaults to zsh; this only applies to bash sessions.)
      command -v brew &>/dev/null \
        && printf '%s\n' "$(brew --prefix)/share/bash-completion/completions"
      ;;
    Linux)
      if [[ -d /etc/bash_completion.d ]]; then
        printf '%s\n' /etc/bash_completion.d
      elif [[ -d /usr/share/bash-completion/completions ]]; then
        printf '%s\n' /usr/share/bash-completion/completions
      fi
      ;;
  esac
  return 0  # empty output means "not found"; never fail (would trip set -e in $(...))
}

# macOS needs the bash-completion@2 package to load ANY completion (its loader
# is what reads our file). Install it if missing so existing users who just
# `--update` get working completion without a manual step.
ensure_macos_completion_deps() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  command -v brew &>/dev/null || return 0
  brew list --formula "bash-completion@2" &>/dev/null && return 0
  say "[📦] Installing bash-completion@2 (required for completion on macOS)..."
  if brew install --quiet "bash-completion@2" >/dev/null 2>&1; then
    say "[✅] Installed bash-completion@2."
  else
    warn "Could not install bash-completion@2 automatically. Run: brew install bash-completion@2"
  fi
}

# Remaining manual step on macOS: brew doesn't wire the loader into your shell.
completion_macos_hint() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  say "[ℹ️] macOS: completion runs in bash (not the default zsh). Ensure ~/.bash_profile sources bash-completion:"
  say '       [[ -r "$(brew --prefix)/etc/profile.d/bash_completion.sh" ]] && . "$(brew --prefix)/etc/profile.d/bash_completion.sh"'
}

install_completion() {
  local completion_dir
  completion_dir=$(detect_completion_dir)
  if [[ -z "$completion_dir" ]]; then
    say "[ℹ️] Could not detect a bash-completion directory; skipping completion install."
    return 0
  fi

  ensure_macos_completion_deps

  # Homebrew dirs are user-owned; Linux system dirs need root. Try without sudo
  # first so we don't create a root-owned dir inside the user's Homebrew tree.
  local sudo_cmd=""
  if ! mkdir -p "$completion_dir" 2>/dev/null; then
    sudo_cmd="sudo"
    $sudo_cmd mkdir -p "$completion_dir" 2>/dev/null || true
  fi
  if [[ -z "$sudo_cmd" && ! -w "$completion_dir" ]]; then
    sudo_cmd="sudo"
  fi

  # Shells source this file, so it is code: fetched from the installed
  # version's release and signature-checked like the script itself.
  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-completion.XXXXXX")
  if _fetch_release_file "$(_read_local_version)" completions/ssm-connect.bash "$tmp" \
    && $sudo_cmd install -m 0644 "$tmp" "$completion_dir/ssm-connect"; then
    say "[✅] Bash completion installed to $completion_dir/ssm-connect"
    say "[ℹ️] Restart your shell or run: source $completion_dir/ssm-connect"
    setup_bash_startup
  else
    say "[ℹ️] Skipped bash completion (download or signature check failed)."
  fi
  rm -f "$tmp"
}

# Detect a zsh site-functions directory (one that's normally on $fpath), or
# print nothing. Never fail (would trip set -u in $(...)).
detect_zsh_completion_dir() {
  case "$(uname -s)" in
    Darwin)
      command -v brew &>/dev/null \
        && printf '%s\n' "$(brew --prefix)/share/zsh/site-functions"
      ;;
    Linux)
      if [[ -d /usr/local/share/zsh/site-functions ]]; then
        printf '%s\n' /usr/local/share/zsh/site-functions
      elif [[ -d /usr/share/zsh/site-functions ]]; then
        printf '%s\n' /usr/share/zsh/site-functions
      fi
      ;;
  esac
  return 0
}

install_zsh_completion() {
  local dir
  dir=$(detect_zsh_completion_dir)
  if [[ -z "$dir" ]]; then
    say "[ℹ️] Could not detect a zsh site-functions directory; skipping zsh completion."
    return 0
  fi

  # Try without sudo first (Homebrew dirs are user-owned); fall back to sudo.
  local sudo_cmd=""
  if ! mkdir -p "$dir" 2>/dev/null; then
    sudo_cmd="sudo"
    $sudo_cmd mkdir -p "$dir" 2>/dev/null || true
  fi
  if [[ -z "$sudo_cmd" && ! -w "$dir" ]]; then
    sudo_cmd="sudo"
  fi

  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-completion.XXXXXX")
  if _fetch_release_file "$(_read_local_version)" completions/ssm-connect.zsh "$tmp" \
    && $sudo_cmd install -m 0644 "$tmp" "$dir/_ssm-connect"; then
    rm -f "$tmp"
    say "[✅] Zsh completion installed to $dir/_ssm-connect"
    setup_zsh_startup "$dir"
  else
    rm -f "$tmp"
    say "[ℹ️] Skipped zsh completion (download or signature check failed)."
  fi
}

# ---- Shell startup files ----------------------------------------------------
# A completion file only loads if the shell's startup file turns completion on.
# When a new terminal wouldn't load ours, offer to add a marked block that
# does. --uninstall removes the block.

# _probe_shell cmd... — run an interactive shell command with no input and
# print what follows "__ssmc " on its output, or nothing if it never got that
# far. It runs the user's startup files, which may start tmux or wait on the
# network, so give up after 10 seconds. Callers pass +m so the shell leaves
# the terminal alone and is safe to stop.
_probe_shell() {
  local out pid i
  out=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-probe.XXXXXX")
  "$@" </dev/null >"$out" 2>/dev/null &
  pid=$!
  for ((i = 0; i < 100; i++)); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -HUP "$pid" 2>/dev/null || true
    sleep 0.2
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
  sed -n 's/^__ssmc //p' "$out" | tail -n 1
  rm -f "$out"
}

# A path as ~/…, for messages.
_tilde() {
  if [[ "$1" == "$HOME"/* ]]; then printf '~/%s\n' "${1#"$HOME"/}"; else printf '%s\n' "$1"; fi
}

# _offer_rc_block file line... — show the lines that turn completion on and,
# if the user agrees, append them to the startup file as a marked block.
_offer_rc_block() {
  local rc="$1" shown reply
  shift
  shown=$(_tilde "$rc")
  if grep -qsF "$RC_BLOCK_BEGIN" "$rc"; then
    say "[ℹ️] $shown already has ssm-connect's completion lines; not adding them again."
    return 0
  fi
  say "[ℹ️] New terminals won't load completion until $shown has:"
  printf '       %s\n' "$@"
  if [[ -t 0 && -t 1 ]]; then
    read -r -p "[❓] Add these lines to $shown now? [Y/n] " reply || reply="n"
    if [[ ! "$reply" =~ ^[Nn] ]]; then
      { printf '\n%s\n' "$RC_BLOCK_BEGIN"; printf '%s\n' "$@" "$RC_BLOCK_END"; } >> "$rc"
      say "[✅] Added them to $shown (--uninstall removes them). Open a new terminal to use completion."
      return 0
    fi
  fi
  say "     Add them yourself, then open a new terminal."
}

# _remove_rc_block file — take ssm-connect's block, and the blank line added
# before it, back out. Rewrites the file with cat > rather than sed -i, so a
# symlinked dotfile stays a symlink.
_remove_rc_block() {
  local rc="$1" tmp
  grep -qsF "$RC_BLOCK_BEGIN" "$rc" || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/ssm-connect-rc.XXXXXX")
  if awk -v b="$RC_BLOCK_BEGIN" -v e="$RC_BLOCK_END" '
      skip     { if ($0 == e) skip = 0; next }
      $0 == b  { skip = 1; if (blank > 0) blank--; next }
      /^$/     { blank++; next }
               { while (blank > 0) { print ""; blank-- } print }
      END      { while (blank > 0) { print ""; blank-- } }
    ' "$rc" > "$tmp"; then
    cat "$tmp" > "$rc"
    say "[✅] Removed ssm-connect's completion lines from $(_tilde "$rc")"
  fi
  rm -f "$tmp"
}

# New zsh terminals load completion from $1 only if it's on $fpath and
# compinit runs. oh-my-zsh and similar frameworks run compinit themselves, so
# ask an interactive zsh instead of reading ~/.zshrc.
setup_zsh_startup() {
  local dir="$1" zsh_bin="zsh" state comps="" idx="" lines=()
  [[ "${SHELL:-}" == */zsh ]] && zsh_bin="$SHELL"
  command -v "$zsh_bin" &>/dev/null || return 0

  state=$(_probe_shell env SSMC_DIR="$dir" "$zsh_bin" +m -ic \
    'print -r -- "__ssmc ${+_comps} ${fpath[(Ie)$SSMC_DIR]}"')
  read -r comps idx <<< "$state" || true
  if [[ -z "$comps" || -z "$idx" ]]; then
    say "[ℹ️] zsh loads it once $dir is on \$fpath and compinit has run."
    say "     Unless ~/.zshrc already runs compinit (oh-my-zsh and similar do), add to it:"
    say "       FPATH=\"$dir:\$FPATH\""
    say "       autoload -Uz compinit && compinit"
    return 0
  fi
  if [[ "$comps" == 1 && "$idx" != 0 ]]; then
    say "[ℹ️] Open a new terminal to use it."
    return 0
  fi
  if [[ "$idx" == 0 ]]; then
    lines+=("FPATH=\"$dir:\$FPATH\"")
  fi
  lines+=("autoload -Uz compinit && compinit")
  _offer_rc_block "${ZDOTDIR:-$HOME}/.zshrc" "${lines[@]}"
}

# On macOS, bash loads completion only through Homebrew's bash-completion@2,
# which the login startup file has to source. Linux distributions load
# bash-completion themselves.
setup_bash_startup() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  command -v brew &>/dev/null || return 0
  local bash_bin="bash" loader state count="" major="" rc f
  [[ "${SHELL:-}" == */bash ]] && bash_bin="$SHELL"
  loader="$(brew --prefix)/etc/profile.d/bash_completion.sh"

  state=$(_probe_shell "$bash_bin" +m -lic \
    'printf "__ssmc %s %s\n" "${#BASH_COMPLETION_VERSINFO[@]}" "${BASH_VERSINFO[0]}"')
  read -r count major <<< "$state" || true
  if [[ -z "$count" || -z "$major" ]]; then
    completion_macos_hint
    return 0
  fi
  if (( count > 0 )); then
    say "[ℹ️] Open a new terminal to use it."
    return 0
  fi
  if (( major < 4 )); then
    say "[ℹ️] $bash_bin is bash $major, and bash-completion needs bash 4.2 or later."
    say "     For completion in bash, install a newer one ('brew install bash') and make it your shell."
    return 0
  fi
  # A login shell reads only the first of these that exists, so add to that
  # one: a new ~/.bash_profile would stop an existing ~/.profile being read.
  rc="$HOME/.bash_profile"
  for f in "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
    if [[ -f "$f" ]]; then rc="$f"; break; fi
  done
  _offer_rc_block "$rc" "[ -r \"$loader\" ] && . \"$loader\""
}

# Install whichever completion matches the user's login shell (used by --update).
install_completion_for_shell() {
  case "${SHELL:-}" in
    */zsh) install_zsh_completion ;;
    *)     install_completion ;;
  esac
}

# Download the new release to temp files and only swap them into place once
# every download has succeeded, so a mid-update failure can't leave a
# half-written binary or a version file that disagrees with the script.
do_update() {
  local new_version="$1"
  local tmp_script tmp_version tmp_changelog
  tmp_script=$(mktemp "${TMPDIR:-/tmp}/ssm-connect.XXXXXX")
  tmp_version=$(mktemp "${TMPDIR:-/tmp}/ssm-version.XXXXXX")
  tmp_changelog=$(mktemp "${TMPDIR:-/tmp}/ssm-changelog.XXXXXX")
  # Clean up temp files when do_update returns, then self-clear: a RETURN trap
  # is global without functrace, so without `trap - RETURN` it would re-fire on
  # the caller's return and hit these now-out-of-scope locals under set -u. The
  # :- guards are extra insurance.
  trap 'rm -f "${tmp_script:-}" "${tmp_version:-}" "${tmp_changelog:-}"; trap - RETURN' RETURN

  # From the release's tag, each file checked against its signature.
  if ! _fetch_release_file "$new_version" ssm-connect.sh "$tmp_script" \
    || ! _fetch_release_file "$new_version" CHANGELOG.md "$tmp_changelog"; then
    warn "No changes were made."
    return 1
  fi
  printf '%s\n' "$new_version" > "$tmp_version"

  if [[ ! -s "$tmp_script" ]]; then
    warn "Downloaded script is empty; aborting."
    return 1
  fi

  # Swap into place. The CLI lives in a root-owned dir; the config files don't.
  sudo install -m 0755 "$tmp_script" "$SCRIPT_PATH"
  install -m 0644 "$tmp_version" "$VERSION_FILE"
  install -m 0644 "$tmp_changelog" "$CHANGELOG_PATH"

  install_completion_for_shell
  say "[✅] ssm-connect updated to version $new_version!"
}

# Print the CHANGELOG section for a given version (macOS/BSD-safe — no GNU
# `head -n -1`). Uses literal substring matching so version dots aren't regex.
print_changelog() {
  local version="$1"
  if [[ ! -f "$CHANGELOG_PATH" ]]; then
    warn "$CHANGELOG_PATH not found"
    return 1
  fi

  say "[ℹ️] What's new in version $version:"
  awk -v header="## [$version]" '
    index($0, header) == 1 { capture = 1; print; next }
    capture && /^## \[/    { exit }
    capture                { print }
  ' "$CHANGELOG_PATH"
}

# ============================================================================
# Alias storage
#
# The alias file is whitespace-delimited: "alias instance-id [group]". All
# lookups/edits match the alias as an exact awk field, so alias names with
# regex/glob metacharacters can't match or delete the wrong line (and we never
# leave sed .bak litter behind).
# ============================================================================

get_instance_id() {
  awk -v a="$1" '$1 == a { print $2; exit }' "$ALIAS_FILE"
}

alias_exists() {
  awk -v a="$1" '$1 == a { found = 1 } END { exit found ? 0 : 1 }' "$ALIAS_FILE"
}

list_group_aliases() {
  awk -v grp="$1" 'NF >= 3 && $3 == grp { print $1, $2, $3 }' "$ALIAS_FILE"
}

# Delete any line whose first field equals the given alias.
remove_alias_line() {
  local tmp
  tmp=$(mktemp)
  awk -v a="$1" '$1 != a' "$ALIAS_FILE" > "$tmp"
  mv "$tmp" "$ALIAS_FILE"
  chmod 600 "$ALIAS_FILE"
}

# Add or replace an alias entry: set_alias <alias> <id> [group]
set_alias() {
  local alias="$1" id="$2" grp="${3:-}"
  remove_alias_line "$alias"
  if [[ -n "$grp" ]]; then
    printf '%s %s %s\n' "$alias" "$id" "$grp" >> "$ALIAS_FILE"
  else
    printf '%s %s\n' "$alias" "$id" >> "$ALIAS_FILE"
  fi
}

# ============================================================================
# Input validation
# ============================================================================

# Alias and group names must be a single whitespace-free token (the alias file
# is whitespace-delimited) and may not look like a flag.
validate_name() {
  local name="$1" kind="$2"
  [[ -n "$name" ]] || die "$kind name is empty."
  case "$name" in
    -*)            die "$kind name may not start with '-': '$name'" ;;
    *[[:space:]]*) die "$kind name may not contain whitespace: '$name'" ;;
  esac
}

# Soft check — warn on a value that doesn't look like an EC2 instance ID, but
# don't block it (lets unusual targets through).
validate_instance_id() {
  [[ "$1" =~ ^i-[0-9a-fA-F]{6,}$ ]] \
    || warn "'$1' doesn't look like an EC2 instance ID (expected i-xxxxxxxx)."
}

# Remote paths are interpolated into a shell command we run on the instance via
# SSM RunShellScript. Restrict them to ordinary path characters so they can't
# break out of the single-quoted argument or the JSON we send.
validate_remote_path() {
  local p="$1" leftover
  [[ -n "$p" ]] || die "Remote path is empty."
  # aws s3 cp on the instance would read it as an option.
  [[ "$p" != -* ]] || die "Remote path may not start with '-': $p"
  # Strip the allowed characters; anything left over is disallowed. Done with
  # tr (not ${p//[...]/}) because a '/' inside a substitution pattern would
  # terminate the pattern early.
  leftover=$(printf '%s' "$p" | tr -d 'A-Za-z0-9/._~+:= -')
  [[ -z "$leftover" ]] || die "Remote path contains unsafe characters ('$leftover') in: $p"
}

# ============================================================================
# AWS SSO / SSM
# ============================================================================
# Does the AWS CLI know about our profile at all?
_profile_exists() {
  aws configure list-profiles 2>/dev/null | grep -q "^$AWS_PROFILE$"
}

# Is an existing profile SSO-based? A 1.x (key-based) profile has neither
# sso_start_url (inline SSO config) nor sso_session (sso-session block).
_profile_has_sso() {
  [[ -n "$(aws configure get sso_start_url --profile "$AWS_PROFILE" 2>/dev/null)" ]] \
    || [[ -n "$(aws configure get sso_session --profile "$AWS_PROFILE" 2>/dev/null)" ]]
}

# Delete our profile's section from ~/.aws/credentials and ~/.aws/config,
# leaving the section that follows it intact.
_remove_profile_sections() {
  if [[ -f "$AWS_CRED_FILE" ]] && grep -q "^\[$AWS_PROFILE\]" "$AWS_CRED_FILE"; then
    sed -i.bak "/^\[$AWS_PROFILE\]/,/^\[/{/^\[$AWS_PROFILE\]/d;/^\[/!d;}" "$AWS_CRED_FILE"
  fi
  if [[ -f "$AWS_CONFIG_FILE" ]] && grep -q "^\[profile $AWS_PROFILE\]" "$AWS_CONFIG_FILE"; then
    sed -i.bak "/^\[profile $AWS_PROFILE\]/,/^\[/{/^\[profile $AWS_PROFILE\]/d;/^\[/!d;}" "$AWS_CONFIG_FILE"
  fi
  rm -f "$AWS_CRED_FILE.bak" "$AWS_CONFIG_FILE.bak" 2>/dev/null || true
}

# 1.x stored static keys under this profile name. Static credentials win over
# SSO config, so they have to go before we (re)run the SSO wizard.
remove_legacy_profile() {
  _profile_exists || return 0
  _profile_has_sso && return 0
  say "[🧹] Detected legacy (non-SSO) profile '$AWS_PROFILE'. Removing..."
  _remove_profile_sections
}

# Launch the interactive AWS SSO wizard for our profile.
run_sso_setup() {
  say "[ℹ️] When the wizard asks:"
  say "       role:           pick the one that gives you Session Manager access"
  say "       default region: the region your instances are in"
  say "       output format:  json"
  aws configure sso --profile "$AWS_PROFILE"
}

# Print a key's value from one [section] of ~/.aws/config, or nothing. Reads
# the file directly: it's offline and fast, and `aws configure get` doesn't
# follow a profile's sso_session into its [sso-session ...] block.
_aws_config_get() {
  local section="$1" key="$2"
  [[ -f "$AWS_CONFIG_FILE" ]] || return 0
  awk -v sec="[$section]" -v key="$key" '
    /^[[:space:]]*\[/ { s = $0; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); in_sec = (s == sec); next }
    in_sec && (i = index($0, "=")) {
      k = substr($0, 1, i - 1); v = substr($0, i + 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", k); gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      if (k == key) { print v; exit }
    }
  ' "$AWS_CONFIG_FILE"
}

# Echo "<account>\t<arn>" for the profile's current session; fail if it has no
# usable credentials.
_caller_identity() {
  aws sts get-caller-identity "${AWS_ARGS[@]}" \
    --query '[Account,Arn]' --output text 2>/dev/null
}

ensure_sso_login() {
  remove_legacy_profile

  if ! _profile_exists; then
    say "[INFO] AWS profile '$AWS_PROFILE' not found. Starting SSO setup..."
    run_sso_setup
  fi
  load_aws_region

  if ! aws sts get-caller-identity "${AWS_ARGS[@]}" >/dev/null 2>&1; then
    say "[🔐] SSO session expired or not signed in. Launching 'aws sso login'..."
    aws sso login --profile "$AWS_PROFILE"
  fi
}

# Read one field (a JMESPath under the invocation) of a single-instance
# invocation; --details adds CommandPlugins with the exit code and captured
# output. Prints nothing if the invocation isn't registered yet, and fails with
# the AWS error on stderr if the call itself fails.
#
# Not get-command-invocation: least-privilege Session Manager roles often
# aren't granted ssm:GetCommandInvocation, and a denied status call reads as
# "never finished".
_ssm_invocation_field() {
  local command_id="$1" instance_id="$2" field="$3" value
  value=$(aws ssm list-command-invocations "${AWS_ARGS[@]}" \
    --command-id "$command_id" --instance-id "$instance_id" --details \
    --query "CommandInvocations[0].$field" --output text) || return 1
  # `--output text` renders a null field as the literal "None".
  [[ "$value" == "None" ]] && return 0
  printf '%s' "$value"
}

# True when a captured stream holds something worth printing.
_has_content() { [[ -n "${1//[[:space:]]/}" ]]; }

# Print the command's own diagnosis of a failure: SSM's status detail, the
# shell exit code, and both captured streams. The remote command is what
# actually failed, so its stderr is the error — the canned setup hints are
# matched against it rather than printed unconditionally.
report_ssm_failure() {
  local command_id="$1" instance_id="$2" status="$3"
  local code="" detail="" output=""

  # Best effort: we're already reporting a failure, so a field we can't read
  # just drops out of the report.
  code=$(_ssm_invocation_field   "$command_id" "$instance_id" 'CommandPlugins[0].ResponseCode') || true
  detail=$(_ssm_invocation_field "$command_id" "$instance_id" 'StatusDetails') || true
  # stdout then stderr (after a "----------ERROR-------" line), cut at 2500 chars.
  output=$(_ssm_invocation_field "$command_id" "$instance_id" 'CommandPlugins[0].Output') || true

  # StatusDetails usually just repeats Status; only add it when it says more.
  [[ "$detail" == "$status" ]] && detail=""
  warn "SSM command failed on $instance_id (status: $status${detail:+, $detail}${code:+, exit code $code})"

  if _has_content "$output"; then
    say "[📄] Output from the instance:"
    printf '%s\n' "$output" | sed 's/^/       /'
  else
    say "[ℹ️] The instance captured no output. Inspect the invocation directly:"
    say "       aws ssm list-command-invocations --command-id $command_id --details \\"
    say "         --instance-id $instance_id --region $AWS_REGION_IN_USE --profile $AWS_PROFILE"
  fi

  # One targeted hint, chosen by what the instance actually reported.
  case "$output" in
    *"command not found"*|*"aws: not found"*|*"unknown user"*)
      say "[💡] The AWS CLI must be installed on the instance, for user '$SCP_USER'."
      say "     Pick another user with: ssm-connect --config scp-user <user>" ;;
    *AccessDenied*|*"Access Denied"*|*Forbidden*)
      say "[💡] The instance's IAM role needs read/write access to the '$SCP_BUCKET' bucket."
      say "     Credentials don't need configuring on the instance; the role is used." ;;
    *"could not be found"*|*"Unable to locate credentials"*)
      if [[ -n "$SCP_AWS_PROFILE" ]]; then
        say "[💡] User '$SCP_USER' on the instance has no '$SCP_AWS_PROFILE' AWS profile."
        say "     To use the instance's IAM role instead: ssm-connect --config scp-aws-profile ''"
      else
        say "[💡] The instance has no IAM role (instance profile) to reach the bucket with."
      fi ;;
    *NoSuchBucket*)
      say "[💡] Bucket '$SCP_BUCKET' doesn't exist. Change it with: ssm-connect --config scp-bucket <bucket>" ;;
    *"Permission denied"*)
      say "[💡] User '$SCP_USER' can't read or write that path on the instance." ;;
    *"No such file or directory"*|*"does not exist"*)
      say "[💡] That path doesn't exist on the instance." ;;
  esac
}

# Block until an SSM command finishes; report what went wrong if it fails.
wait_for_ssm_command() {
  local command_id="$1" instance_id="$2"
  local status started=false pending_deadline=$(( SECONDS + SSM_PENDING_TIMEOUT ))

  say "[⏳] Waiting for SSM command ($command_id) to complete..."

  while true; do
    # The CLI already retries transient errors, so a failure here is one that
    # stuck (expired SSO session, missing permission). Stop rather than poll a
    # status we can't read.
    status=$(_ssm_invocation_field "$command_id" "$instance_id" 'Status') \
      || die "Could not read the status of SSM command $command_id (see the AWS error above).
    The transfer may still be running on $instance_id."

    case "$status" in
      Success) return 0 ;;
      Failed|Cancelled|TimedOut)
        report_ssm_failure "$command_id" "$instance_id" "$status"
        exit 1
        ;;
      InProgress|Delayed) started=true ;;
    esac

    # A command the agent never picks up would otherwise hang forever. Once it
    # is running we stop counting: a big file may take as long as it takes.
    if ! $started && (( SECONDS >= pending_deadline )); then
      warn "Command is still ${status:-unregistered} after ${SSM_PENDING_TIMEOUT}s on $instance_id"
      say "[💡] The SSM agent on the instance hasn't picked the command up. It's usually"
      say "     stopped, or the instance has dropped out of Systems Manager. Check with:"
      say "       aws ssm describe-instance-information --region $AWS_REGION_IN_USE \\"
      say "         --profile $AWS_PROFILE --filters Key=InstanceIds,Values=$instance_id"
      say "[ℹ️] Raise the wait with: SSM_PENDING_TIMEOUT=1800 ssm-connect --scp ..."
      exit 1
    fi
    sleep 2
  done
}

# Installed session-manager-plugin version, or nothing when it isn't on PATH.
_plugin_version() {
  local v
  v=$(session-manager-plugin --version 2>/dev/null) || return 0
  _normalize_version "$v"
}

# True when version $1 is set and older than MIN_PLUGIN_VERSION.
_plugin_too_old() {
  [[ -n "$1" && "$(_version_cmp "$1" "$MIN_PLUGIN_VERSION")" == "-1" ]]
}

# Arch or a derivative (Manjaro, EndeavourOS, …), by os-release's ID/ID_LIKE.
_is_arch_linux() {
  ( . /etc/os-release 2>/dev/null && [[ "${ID:-}" == arch || " ${ID_LIKE:-} " == *" arch "* ]] )
}

# Install AWS's latest session-manager-plugin over whatever is there, the way
# install.sh does: the .pkg on macOS, the AUR package on Arch, the .deb or .rpm
# on other Linux. Repeated here rather than shared, because this file must stay
# self-contained. Returns 1, after saying why, unless the plugin ends up at
# MIN_PLUGIN_VERSION or later.
upgrade_plugin() {
  local base="https://s3.amazonaws.com/session-manager-downloads/plugin/latest"
  local tmp v pkg rc=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/ssm-plugin.XXXXXX")

  case "$(uname -s)" in
    Darwin)
      pkg="mac"
      [[ "$(uname -m)" == "arm64" ]] && pkg="mac_arm64"
      curl -fsSL "$base/$pkg/session-manager-plugin.pkg" -o "$tmp/plugin.pkg" \
        && sudo installer -pkg "$tmp/plugin.pkg" -target / >/dev/null \
        && sudo ln -sf /usr/local/sessionmanagerplugin/bin/session-manager-plugin \
             /usr/local/bin/session-manager-plugin \
        || rc=1
      ;;
    Linux)
      local deb="ubuntu_64bit" rpm="linux_64bit"
      [[ "$(uname -m)" == "aarch64" ]] && { deb="ubuntu_arm64"; rpm="linux_arm64"; }
      if _is_arch_linux; then
        # makepkg builds as you and calls sudo pacman itself.
        git clone -q --depth=1 https://aur.archlinux.org/aws-session-manager-plugin.git "$tmp/aur" \
          && (cd "$tmp/aur" && makepkg -si --noconfirm) \
          || rc=1
      elif command -v dpkg &>/dev/null; then
        curl -fsSL "$base/$deb/session-manager-plugin.deb" -o "$tmp/plugin.deb" \
          && sudo dpkg -i "$tmp/plugin.deb" >/dev/null \
          || rc=1
      elif command -v rpm &>/dev/null; then
        curl -fsSL "$base/$rpm/session-manager-plugin.rpm" -o "$tmp/plugin.rpm" \
          && sudo rpm -U --replacepkgs "$tmp/plugin.rpm" \
          || rc=1
      else
        rc=1
      fi
      ;;
    *) rc=1 ;;
  esac
  rm -rf "$tmp"
  hash -r

  v=$(_plugin_version)
  if (( rc != 0 )); then
    warn "Could not update session-manager-plugin (still ${v:-not installed}). Install it by hand: $PLUGIN_DOCS_URL"
    return 1
  fi
  if [[ -z "$v" ]] || _plugin_too_old "$v"; then
    # The Arch AUR package can lag AWS's release.
    warn "session-manager-plugin is ${v:-not on PATH} after the update, still below $MIN_PLUGIN_VERSION. Install it by hand: $PLUGIN_DOCS_URL"
    return 1
  fi
  say "[✅] session-manager-plugin $v installed."
}

# When the plugin is older than MIN_PLUGIN_VERSION, say so and, on a terminal,
# offer to update it there and then. Never stops what runs next: until 28 May
# 2027 an older plugin still connects. A missing plugin is left to the AWS CLI,
# whose own error already names it.
check_plugin_version() {
  local v reply=""
  v=$(_plugin_version)
  _plugin_too_old "$v" || return 0

  warn "session-manager-plugin $v is too old: from 28 May 2027 AWS refuses sessions from versions below $MIN_PLUGIN_VERSION."
  if [[ -t 0 && -t 1 ]]; then
    read -r -p "[❓] Update it now? It needs sudo. [Y/n] " reply || reply="n"
    if [[ ! "$reply" =~ ^[Nn] ]]; then
      upgrade_plugin || true
      return 0
    fi
  fi
  say "[💡] Update it any time with: ssm-connect --update-plugin"
}

start_session() {
  local name="$1" instance_id="$2"
  check_plugin_version
  say "[🔌] Connecting to '$name' ($instance_id)..."
  aws ssm start-session --target "$instance_id" "${AWS_ARGS[@]}"
}

# ============================================================================
# Commands
# ============================================================================
cmd_help() {
cat <<EOF
Usage:
  ssm-connect                     Launch interactive instance selector
  ssm-connect <alias>             Connect directly to instance using alias
  ssm-connect <group>             Pick from instances under a group

  ssm-connect --add-alias    -a <alias> <id> [group]
                                     Add or update an alias (optional group)
  ssm-connect --remove-alias -r <alias>
                                     Remove an alias
  ssm-connect --list-aliases -l      List all aliases (sectioned by group)
  ssm-connect --set-group <alias> <group>
                                     Set or change the group of an existing alias
  ssm-connect --unset-group <alias>
                                     Remove the group from an existing alias
  ssm-connect --scp <source> <destination>
                                     Copy files via SSM/S3. Use alias:path for remote.
                                     Upload:   ssm-connect --scp local.txt alias:/remote/path
                                     Download: ssm-connect --scp alias:/remote/file.txt local/
  ssm-connect --configure-sso        Set up, or re-run, AWS SSO for profile
                                     '$AWS_PROFILE' (fix a wrong role/region)
  ssm-connect --config [<key> [<value>]]
                                     Show settings, or set one ('' clears it).
                                     Keys: ${SETTING_KEYS[*]}
  ssm-connect --check-update         Check for updates
  ssm-connect --update               Update to the latest version
  ssm-connect --update-plugin        Install AWS's latest session-manager-plugin
                                     (AWS needs $MIN_PLUGIN_VERSION or later from 28 May 2027)
  ssm-connect --install-bash-completion
                                     Install bash completion for ssm-connect
  ssm-connect --install-zsh-completion
                                     Install zsh completion for ssm-connect
  ssm-connect --whats-new            Show what's new in the latest version
  ssm-connect --version              Show the installed version
  ssm-connect --info                 Show current settings (AWS/SSO profile, timeouts)
  ssm-connect --uninstall            Uninstall ssm-connect
  ssm-connect --help         -h      Show this help
EOF
}

cmd_add_alias() {
  (( $# >= 2 && $# <= 3 )) || die "Usage: ssm-connect -a <alias> <instance-id> [group]"
  local alias="$1" id="$2" grp="${3:-}"
  validate_name "$alias" "Alias"
  [[ -n "$grp" ]] && validate_name "$grp" "Group"
  validate_instance_id "$id"

  set_alias "$alias" "$id" "$grp"
  if [[ -n "$grp" ]]; then
    say "[✅] Alias '$alias' → '$id' (group: $grp) added."
  else
    say "[✅] Alias '$alias' → '$id' added."
  fi
}

cmd_remove_alias() {
  (( $# == 1 )) || die "Usage: ssm-connect -r <alias>"
  local alias="$1"
  if alias_exists "$alias"; then
    remove_alias_line "$alias"
    say "[🗑️] Alias '$alias' removed."
  else
    warn "Alias '$alias' not found."
  fi
}

cmd_set_group() {
  (( $# == 2 )) || die "Usage: ssm-connect --set-group <alias> <group>"
  local alias="$1" grp="$2" id
  validate_name "$grp" "Group"
  id=$(get_instance_id "$alias")
  [[ -n "$id" ]] || die "Alias '$alias' not found."
  set_alias "$alias" "$id" "$grp"
  say "[✅] Alias '$alias' added to group '$grp'."
}

cmd_unset_group() {
  (( $# == 1 )) || die "Usage: ssm-connect --unset-group <alias>"
  local alias="$1" id
  id=$(get_instance_id "$alias")
  [[ -n "$id" ]] || die "Alias '$alias' not found."
  set_alias "$alias" "$id"
  say "[✅] Alias '$alias' group cleared."
}

cmd_list_aliases() {
  if [[ ! -s "$ALIAS_FILE" ]]; then
    say "[📭] No aliases found."
    return 0
  fi
  say "[📋] Current aliases:"
  awk '
    NF >= 3 { print $3 "\t" $1 "\t" $2; next }
            { print "~\t" $1 "\t" $2 }
  ' "$ALIAS_FILE" \
    | sort -t $'\t' -k1,1 -k2,2 \
    | awk -F'\t' -v c_grp="$C_GRP" -v c_hdr="$C_HDR" -v c_dim="$C_DIM" -v c_reset="$C_RESET" '
        {
          if ($1 != prev) {
            if (NR > 1) print ""
            if ($1 == "~") print c_dim "ungrouped" c_reset
            else print c_hdr c_grp $1 c_reset
            prev = $1
          }
          printf "  %s\t%s\n", $2, $3
        }
      ' \
    | column -t -s $'\t'
}

cmd_version() {
  if [[ -f "$VERSION_FILE" ]]; then
    say "[ℹ️] Current version: $(_read_local_version)"
  else
    warn "Version file not found. Please run: ssm-connect --update"
  fi
}

# "120" → "120s (2m)", "172800" → "172800s (48h)"; non-numbers pass through.
_fmt_seconds() {
  local s="$1"
  [[ "$s" =~ ^[0-9]+$ ]] || { printf '%s' "$s"; return; }
  if   (( s >= 3600 && s % 3600 == 0 )); then printf '%ss (%sh)' "$s" $(( s / 3600 ))
  elif (( s >= 60 && s % 60 == 0 ));     then printf '%ss (%sm)' "$s" $(( s / 60 ))
  else printf '%ss' "$s"
  fi
}

cmd_info() {
  local row='  %-18s %s\n' env_row='  %-18s %-15s %s\n'
  local profile="profile $AWS_PROFILE" session start_url sso_region

  # SSO settings live either in an [sso-session] block the profile points to,
  # or (older CLI setups) inline in the profile itself.
  session=$(_aws_config_get "$profile" sso_session)
  if [[ -n "$session" ]]; then
    start_url=$(_aws_config_get "sso-session $session" sso_start_url)
    sso_region=$(_aws_config_get "sso-session $session" sso_region)
  else
    start_url=$(_aws_config_get "$profile" sso_start_url)
    sso_region=$(_aws_config_get "$profile" sso_region)
  fi

  say "[ℹ️] ssm-connect $(_read_local_version)"
  printf "$row"     "AWS profile"     "$AWS_PROFILE"
  _setting_lookup region
  printf "$row"     "AWS region"      "${SETTING_VALUE:-not set} ${C_DIM}($SETTING_FROM)${C_RESET}"
  if [[ -z "$session$start_url" ]]; then
    printf "$row"   "SSO"             "not configured (run: ssm-connect --configure-sso)"
  else
    [[ -n "$session" ]] && printf "$row" "SSO session" "$session"
    printf "$row"   "SSO start URL"   "${start_url:--}"
    printf "$row"   "SSO region"      "${sso_region:--}"
    printf "$row"   "SSO account"     "$(_aws_config_get "$profile" sso_account_id)"
    printf "$row"   "SSO role"        "$(_aws_config_get "$profile" sso_role_name)"
  fi
  _setting_lookup scp-bucket
  printf "$row"     "SCP bucket"      "${SETTING_VALUE:-not set} ${C_DIM}($SETTING_FROM)${C_RESET}"
  _setting_lookup scp-user
  printf "$row"     "SCP user"        "$SETTING_VALUE ${C_DIM}($SETTING_FROM)${C_RESET}"
  _setting_lookup scp-aws-profile
  printf "$row"     "SCP AWS profile" "${SETTING_VALUE:-none (uses the instance IAM role)} ${C_DIM}($SETTING_FROM)${C_RESET}"
  printf "$env_row" "SCP pickup wait" "$(_fmt_seconds "$SSM_PENDING_TIMEOUT")" \
    "${C_DIM}set with SSM_PENDING_TIMEOUT${C_RESET}"
  printf "$env_row" "SCP run limit"   "$(_fmt_seconds "$SSM_EXECUTION_TIMEOUT")" \
    "${C_DIM}set with SSM_EXECUTION_TIMEOUT${C_RESET}"
  printf "$row"     "Settings file"   "$SETTINGS_FILE"
  printf "$row"     "Alias file"      "$ALIAS_FILE"
  printf "$row"     "Install path"    "$SCRIPT_PATH"
}

# ----------------------------------------------------------------------------
# Settings (--config)
# ----------------------------------------------------------------------------
# Each setting can also come from an environment variable, which wins over
# what --config saved.
_setting_env() {
  case "$1" in
    region)          printf '%s\n' SSM_CONNECT_REGION ;;
    scp-bucket)      printf '%s\n' SSM_CONNECT_SCP_BUCKET ;;
    scp-user)        printf '%s\n' SSM_CONNECT_SCP_USER ;;
    scp-aws-profile) printf '%s\n' SSM_CONNECT_SCP_AWS_PROFILE ;;
  esac
}

# What a setting means, for --config.
_setting_help() {
  case "$1" in
    region)          printf '%s\n' "AWS region of your instances (default: the AWS profile's region)" ;;
    scp-bucket)      printf '%s\n' "S3 bucket --scp stages files in (asked for on first use)" ;;
    scp-user)        printf '%s\n' "user on the instance that runs the copy and owns the files; ~ is its home" ;;
    scp-aws-profile) printf '%s\n' "AWS profile that user's CLI uses for the bucket (default: the instance's IAM role)" ;;
  esac
}

# _setting_valid key value — values go into AWS CLI arguments and into shell
# commands run as root on instances, so only plain names are accepted.
_setting_valid() {
  case "$1" in
    region)          [[ "$2" =~ ^[a-z]{2}(-[a-z]+)+-[0-9]+$ ]] ;;
    scp-bucket)      [[ "$2" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] ;;
    scp-user)        [[ "$2" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] ;;
    scp-aws-profile) [[ "$2" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] ;;
    *)               return 1 ;;
  esac
}

# The value --config saved for a key, or nothing. The last line for a key wins.
_setting_get() {
  [[ -f "$SETTINGS_FILE" ]] || return 0
  awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' \
    "$SETTINGS_FILE"
}

# _setting_set key value — save a setting, or remove it when value is empty.
_setting_set() {
  local key="$1" value="$2" tmp
  mkdir -p "$CONFIG_DIR"
  tmp=$(mktemp "$CONFIG_DIR/.config.XXXXXX")
  if [[ -f "$SETTINGS_FILE" ]]; then
    grep -v "^$key=" "$SETTINGS_FILE" > "$tmp" || true
  fi
  if [[ -n "$value" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$SETTINGS_FILE"
}

# _setting_lookup key — set SETTING_VALUE, and SETTING_FROM to where it came
# from: its environment variable, then --config, then the default.
SETTING_VALUE="" SETTING_FROM=""
_setting_lookup() {
  local key="$1" env
  env=$(_setting_env "$key")
  SETTING_VALUE="${!env:-}" SETTING_FROM="\$$env"
  if [[ -z "$SETTING_VALUE" ]]; then
    SETTING_VALUE=$(_setting_get "$key") SETTING_FROM="--config"
  fi
  if [[ -z "$SETTING_VALUE" ]]; then
    case "$key" in
      region)
        SETTING_VALUE=$(_aws_config_get "profile $AWS_PROFILE" region)
        SETTING_FROM="AWS profile '$AWS_PROFILE'" ;;
      scp-user)
        SETTING_VALUE="ubuntu" SETTING_FROM="default" ;;
    esac
  fi
  [[ -n "$SETTING_VALUE" ]] || SETTING_FROM="not set"
}

# _setting key — print a setting's value, refusing one that isn't valid.
_setting() {
  _setting_lookup "$1"
  if [[ -n "$SETTING_VALUE" ]] && ! _setting_valid "$1" "$SETTING_VALUE"; then
    die "Invalid $1 '$SETTING_VALUE' (from $SETTING_FROM). Fix it with: ssm-connect --config $1 <value>"
  fi
  printf '%s\n' "$SETTING_VALUE"
}

# Settle the region every aws call uses: --config region, else the AWS
# profile's own region (the SSO wizard sets it), else AWS_REGION. Runs once
# the profile exists.
load_aws_region() {
  local region
  region=$(_setting region) || exit 1
  region="${region:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}"
  [[ -n "$region" ]] || die "No AWS region set. Set the region your instances are in with:
    ssm-connect --config region <region>     (e.g. us-east-1)"
  AWS_REGION_IN_USE="$region"
  AWS_ARGS=(--region "$region" --profile "$AWS_PROFILE")
}

# Fill in the --scp settings. The bucket has no default: ask for it once and
# save it, or say how to set it when there's no one to ask.
load_scp_settings() {
  SCP_BUCKET=$(_setting scp-bucket) || exit 1
  SCP_USER=$(_setting scp-user) || exit 1
  SCP_AWS_PROFILE=$(_setting scp-aws-profile) || exit 1
  if [[ "$SCP_USER" == root ]]; then SCP_HOME="/root"; else SCP_HOME="/home/$SCP_USER"; fi

  [[ -n "$SCP_BUCKET" ]] && return 0
  [[ -t 0 && -t 1 ]] \
    || die "No S3 bucket set for --scp. Set one with: ssm-connect --config scp-bucket <bucket>"
  say "[ℹ️] --scp copies files through an S3 bucket that you and your instances can both read and write."
  read -r -p "[❓] Bucket name (ask whoever set up your AWS access): " SCP_BUCKET || SCP_BUCKET=""
  _setting_valid scp-bucket "$SCP_BUCKET" || die "'$SCP_BUCKET' isn't a valid S3 bucket name."
  _setting_set scp-bucket "$SCP_BUCKET"
  say "[✅] Saved. Change it later with: ssm-connect --config scp-bucket <bucket>"
}

cmd_config() {
  local key
  case $# in
    0)
      for key in "${SETTING_KEYS[@]}"; do
        _setting_lookup "$key"
        printf '  %-16s %-24s %s\n' "$key" "${SETTING_VALUE:--}" "${C_DIM}($SETTING_FROM)${C_RESET}"
        printf '  %-16s %s\n' "" "${C_DIM}$(_setting_help "$key")${C_RESET}"
      done
      say ""
      say "Set one with: ssm-connect --config <key> <value>   (clear it with '')"
      ;;
    1)
      [[ -n "$(_setting_env "$1")" ]] || die "Unknown setting '$1'. Settings: ${SETTING_KEYS[*]}"
      _setting "$1"
      ;;
    2)
      key="$1"
      [[ -n "$(_setting_env "$key")" ]] || die "Unknown setting '$key'. Settings: ${SETTING_KEYS[*]}"
      if [[ -n "$2" ]] && ! _setting_valid "$key" "$2"; then
        die "'$2' isn't a valid $key."
      fi
      _setting_set "$key" "$2"
      if [[ -n "$2" ]]; then say "[✅] $key = $2"; else say "[✅] Cleared $key."; fi
      ;;
    *)
      die "Usage: ssm-connect --config [<key> [<value>]]"
      ;;
  esac
}

cmd_whats_new() {
  print_changelog "$(_read_local_version)"
}

cmd_check_update() {
  # Force a fresh, synchronous check and report the outcome clearly.
  local rc=0
  check_for_update || rc=$?
  case $rc in
    0) show_update_info ;;
    1) say "[✅] ssm-connect is up to date (version $(_read_local_version))." ;;
    2) warn "Could not check for updates (network or server unreachable)." ;;
  esac
}

cmd_install_completion() {
  install_completion
}

cmd_update() {
  # Do our own version check rather than trusting the background flag, so
  # --update is correct even on a fresh shell where the flag doesn't exist.
  local local_version remote_version rc=0
  local_version=$(_read_local_version)
  remote_version=$(_fetch_remote_version) || rc=$?
  if [[ $rc -ne 0 ]]; then
    die "Could not reach the update server. Please try again later."
  fi

  if [[ "$(_version_cmp "$remote_version" "$local_version")" != "1" ]]; then
    say "[✅] ssm-connect is already up to date (version $local_version)."
    : > "$UPDATE_INFO_FILE"
    check_plugin_version
    return 0
  fi

  say "[⬇️] Updating ssm-connect $local_version → $remote_version..."
  do_update "$remote_version" || exit 1
  : > "$UPDATE_INFO_FILE"
  print_changelog "$remote_version"
  # Runs this (the old) version's check, already in memory. Users updating from
  # before 2.8.0 have none; their first connect makes the offer instead.
  check_plugin_version
  # do_update just replaced this script file on disk. Exit from memory now so
  # bash never returns to the top level and re-reads the (now longer) file,
  # which would execute misaligned trailing bytes.
  exit 0
}

cmd_update_plugin() {
  require_tools curl
  local v
  v=$(_plugin_version)
  say "[⬇️] Updating session-manager-plugin ${v:-(not installed)} to AWS's latest release (needs sudo)..."
  upgrade_plugin || exit 1
}

cmd_uninstall() {
  say "[🗑️] Uninstalling ssm-connect..."

  # Remove CLI: the running copy, and any other one install.sh or an older
  # --update put in the standard places (both can exist on Apple Silicon).
  local p removed=false
  for p in "$SCRIPT_PATH" /usr/local/bin/ssm-connect /opt/homebrew/bin/ssm-connect; do
    [[ -f "$p" ]] || continue
    sudo rm -f "$p"
    say "[✅] Removed CLI: $p"
    removed=true
  done
  $removed || say "[ℹ️] CLI script not found at $SCRIPT_PATH"

  # Remove bash completion
  local comp_dir
  comp_dir=$(detect_completion_dir)
  if [[ -n "$comp_dir" && -f "$comp_dir/ssm-connect" ]]; then
    local sudo_cmd=""
    [[ -w "$comp_dir" ]] || sudo_cmd="sudo"
    $sudo_cmd rm -f "$comp_dir/ssm-connect"
    say "[✅] Removed bash completion: $comp_dir/ssm-connect"
  fi

  # Remove zsh completion
  local zsh_dir
  zsh_dir=$(detect_zsh_completion_dir)
  if [[ -n "$zsh_dir" && -f "$zsh_dir/_ssm-connect" ]]; then
    local zsudo=""
    [[ -w "$zsh_dir" ]] || zsudo="sudo"
    $zsudo rm -f "$zsh_dir/_ssm-connect"
    say "[✅] Removed zsh completion: $zsh_dir/_ssm-connect"
  fi

  # Remove the completion lines we added to shell startup files
  local rc
  for rc in "${ZDOTDIR:-$HOME}/.zshrc" "$HOME/.bash_profile" "$HOME/.bash_login" "$HOME/.profile"; do
    _remove_rc_block "$rc"
  done

  # Remove config and cache
  if [[ -d "$CONFIG_DIR" ]]; then
    rm -rf "$CONFIG_DIR"
    say "[✅] Removed config dir: $CONFIG_DIR"
  else
    say "[ℹ️] Config directory not found: $CONFIG_DIR"
  fi
  rm -rf "$CACHE_DIR"

  # Remove only this profile's sections: the [sso-session] block and every
  # other profile stay intact.
  if grep -qs "^\[$AWS_PROFILE\]" "$AWS_CRED_FILE" \
    || grep -qs "^\[profile $AWS_PROFILE\]" "$AWS_CONFIG_FILE"; then
    _remove_profile_sections
    say "[✅] Removed AWS profile '$AWS_PROFILE' (other profiles untouched)."
  fi

  say "[🧹] Uninstall complete."
}

# (Re)run the AWS SSO wizard for our profile. Connecting already sets the
# profile up on first use; this exposes the same flow on demand, so a profile
# pinned to the wrong role, region or start URL can be fixed without
# hand-editing ~/.aws/config.
cmd_configure_sso() {
  (( $# == 0 )) || die "Usage: ssm-connect --configure-sso"
  require_tools aws

  remove_legacy_profile

  if _profile_exists; then
    say "[🔁] Reconfiguring AWS profile '$AWS_PROFILE'."
    say "[ℹ️] Press ENTER at a prompt to keep its current value."
  else
    say "[🆕] Setting up AWS profile '$AWS_PROFILE'."
  fi

  run_sso_setup || die "SSO setup did not complete."
  _profile_exists || die "Profile '$AWS_PROFILE' is still not configured."
  load_aws_region

  # Sign in if the wizard didn't leave a usable session behind, then report who
  # we actually are — that makes a wrong-role setup obvious here rather than as
  # an access error on the next connect.
  local ident
  if ! ident=$(_caller_identity); then
    say "[🔐] Signing in..."
    aws sso login --profile "$AWS_PROFILE"
    ident=$(_caller_identity) || die "Signed in, but profile '$AWS_PROFILE' can't call AWS. Re-run --configure-sso and pick the role that gives you Session Manager access."
  fi

  say "[✅] SSO configured for profile '$AWS_PROFILE'."
  say "     Account:  $(awk '{print $1}' <<<"$ident")"
  say "     Identity: $(awk '{print $2}' <<<"$ident")"
  say "     Region:   $AWS_REGION_IN_USE"
  say "[ℹ️] Run 'ssm-connect' to pick an instance, or 'ssm-connect <alias>' to connect directly."
}

# Lowercase hex from <bytes> random bytes.
_random_hex() {
  od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
}

_sha256() {
  if command -v sha256sum &>/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi \
    | awk '{print $1}'
}

# The S3 object an --scp transfer is staged in, until it's removed. Removed on
# exit too, so a failed or interrupted transfer doesn't leave a copy behind.
SCP_STAGED=""
_scp_cleanup() {
  [[ -n "$SCP_STAGED" ]] || return 0
  aws s3 rm "$SCP_STAGED" "${AWS_ARGS[@]}" >/dev/null 2>&1 \
    || warn "Could not remove the staged copy $SCP_STAGED; delete it manually."
  SCP_STAGED=""
}

# Run shell lines on an instance as root through AWS-RunShellScript, and print
# the command id. jq builds the parameters, so the lines need no escaping for
# the AWS CLI; anything interpolated into them must already be safe for sh.
_scp_send_command() {
  local instance_id="$1" comment="$2" params command_id
  shift 2
  params=$(jq -cn --arg timeout "$SSM_EXECUTION_TIMEOUT" \
    '{commands: $ARGS.positional, executionTimeout: [$timeout]}' --args "$@")
  command_id=$(aws ssm send-command "${AWS_ARGS[@]}" \
    --instance-ids "$instance_id" \
    --document-name "AWS-RunShellScript" \
    --comment "$comment" \
    --parameters "$params" \
    --query "Command.CommandId" --output text) \
    || die "Could not start the SSM command on $instance_id (see the AWS error above).
    The instance must be online and registered with Systems Manager."
  [[ -n "$command_id" && "$command_id" != "None" ]] \
    || die "Systems Manager returned no command id for $instance_id."
  printf '%s\n' "$command_id"
}

cmd_scp() {
  (( $# == 2 )) || {
    warn "Usage: ssm-connect --scp <source> <destination>"
    say  "         Use alias:path for remote, e.g.:"
    say  "           Upload:   ssm-connect --scp local.txt myserver:~/"
    say  "           Download: ssm-connect --scp myserver:~/file.txt ./"
    exit 1
  }
  require_tools aws jq
  load_scp_settings

  local source="$1" destination="$2"
  local scp_alias remote_path local_path direction

  if [[ "$source" == *:* ]]; then
    scp_alias="${source%%:*}"; remote_path="${source#*:}"
    local_path="$destination"; direction="download"
  elif [[ "$destination" == *:* ]]; then
    scp_alias="${destination%%:*}"; remote_path="${destination#*:}"
    local_path="$source"; direction="upload"
  else
    die "One of source or destination must be a remote path in alias:path format."
  fi

  # Finish building the remote path before validating it: it goes into a shell
  # command run as root on the instance, and an upload into a directory takes
  # the local file's name, which must pass the same check.
  case "$remote_path" in
    "~")   remote_path="$SCP_HOME" ;;
    "~/"*) remote_path="$SCP_HOME/${remote_path#"~/"}" ;;
  esac
  if [[ "$direction" == "upload" ]]; then
    [[ -f "$local_path" ]] || die "Local file '$local_path' not found."
    [[ "$remote_path" == */ ]] && remote_path="${remote_path}$(basename "$local_path")"
  fi
  validate_remote_path "$remote_path"

  local instance_id
  instance_id=$(get_instance_id "$scp_alias")
  [[ -n "$instance_id" ]] || die "Alias '$scp_alias' not found."

  ensure_sso_login

  # 128 random bits: the bucket is shared with every instance role that ships
  # files, so a staged copy's name must not be guessable. The checksum, taken
  # where the file starts and checked where it lands, catches one altered in
  # S3 anyway.
  local tmp_s3 command_id sha
  tmp_s3="s3://$SCP_BUCKET/ssm-tmp-$(_random_hex 16)"
  trap _scp_cleanup EXIT

  # The copy runs on the instance as $SCP_USER, with the instance's IAM role
  # unless scp-aws-profile names a profile. Both passed _setting_valid, so
  # they're safe inside these single quotes.
  local as_user="sudo -u '$SCP_USER'" profile_arg=""
  [[ -n "$SCP_AWS_PROFILE" ]] && profile_arg=" --profile='$SCP_AWS_PROFILE'"

  if [[ "$direction" == "upload" ]]; then
    sha=$(_sha256 "$local_path")

    say "[📤] Uploading local file to S3..."
    SCP_STAGED="$tmp_s3"
    aws s3 cp "$local_path" "$tmp_s3" "${AWS_ARGS[@]}" \
      || die "Could not stage '$local_path' in s3://$SCP_BUCKET (see the AWS error above)."

    # Lands beside the destination and is renamed over it only once the
    # checksum matches, so an altered copy never reaches the destination.
    local part="$remote_path.ssm-connect-$(_random_hex 4)"
    say "[📦] Triggering SSM command to copy from S3 to instance..."
    command_id=$(_scp_send_command "$instance_id" "ssm-connect scp upload" \
      "set -e" \
      "if [ -d '$remote_path' ]; then echo '$remote_path is a directory: end the destination with / to copy into it' >&2; exit 1; fi" \
      "$as_user aws s3 cp '$tmp_s3' '$part'$profile_arg --only-show-errors" \
      "if ! echo '$sha  $part' | sha256sum -c --status; then rm -f '$part'; echo 'Checksum mismatch: the staged copy changed in S3, so $remote_path was not written.' >&2; exit 1; fi" \
      "$as_user mv -f '$part' '$remote_path'")

    wait_for_ssm_command "$command_id" "$instance_id"
    _scp_cleanup
    say "[✅] Upload complete."
  else
    # Append the remote basename when downloading into a directory.
    if [[ -d "$local_path" || "$local_path" == */ ]]; then
      local_path="${local_path%/}/$(basename "$remote_path")"
    fi

    say "[📦] Triggering SSM command to upload from instance to S3..."
    SCP_STAGED="$tmp_s3"
    command_id=$(_scp_send_command "$instance_id" "ssm-connect scp download" \
      "set -e" \
      "$as_user aws s3 cp '$remote_path' '$tmp_s3'$profile_arg --only-show-errors" \
      "sha256sum '$remote_path'")

    wait_for_ssm_command "$command_id" "$instance_id"
    sha=$(_ssm_invocation_field "$command_id" "$instance_id" 'CommandPlugins[0].Output' \
      | grep -oE '[0-9a-f]{64}' | head -n1) || true
    [[ -n "$sha" ]] || die "The instance didn't report the file's checksum, so the download can't be verified."

    say "[📥] Downloading file from S3..."
    aws s3 cp "$tmp_s3" "$local_path" "${AWS_ARGS[@]}" \
      || die "The instance staged the file, but downloading it from $tmp_s3 failed (see the AWS error above)."
    if [[ "$(_sha256 "$local_path")" != "$sha" ]]; then
      rm -f "$local_path"
      die "Checksum mismatch: the staged copy changed in S3. Removed '$local_path'."
    fi

    say "[🧹] Cleaning up S3..."
    _scp_cleanup
    say "[✅] Download complete."
  fi

  say "[✅] SCP operation completed successfully!"
}

# ----------------------------------------------------------------------------
# Connecting (default action when no flag is given)
# ----------------------------------------------------------------------------

# Bump the usage counter and last-used timestamp for an alias.
record_usage() {
  local name="$1" now tmp
  now=$(date +%s)
  tmp="$USAGE_FILE.tmp"
  awk -F'\t' -v a="$name" -v t="$now" '
    $1 == a { print $1 "\t" $2 + 1 "\t" t; found = 1; next }
            { print }
    END     { if (!found) print a "\t1\t" t }
  ' "$USAGE_FILE" > "$tmp"
  mv "$tmp" "$USAGE_FILE"
}

# Connect to a single alias, or fall back to an fzf picker over a group.
connect_direct() {
  local name="$1" instance_id
  instance_id=$(get_instance_id "$name")

  if [[ -z "$instance_id" ]]; then
    # The argument might be a group name instead of an alias.
    local group_list
    group_list=$(list_group_aliases "$name")
    [[ -n "$group_list" ]] || die "No alias or group named '$name' found in $ALIAS_FILE"

    local count display selected
    count=$(printf '%s\n' "$group_list" | wc -l | tr -d ' ')
    say "[🔍] Group '$name' — $count instance(s):"

    display=$({
      printf "ALIAS\tINSTANCE\n"
      printf '%s\n' "$group_list" | awk '{ printf "%s\t%s\n", $1, $2 }' | sort
    } | column -t -s $'\t')

    selected=$(printf '%s\n' "$display" \
      | fzf --ansi --header-lines=1 --color=header:bold --prompt="$name › ")
    [[ -n "$selected" ]] || { say "[⚠️] No instance selected."; return 0; }

    name=$(awk '{print $1}' <<<"$selected")
    instance_id=$(get_instance_id "$name")
  fi

  start_session "$name" "$instance_id"
}

# Interactive picker over all aliases, sorted by group then recent usage.
connect_interactive() {
  if [[ ! -s "$ALIAS_FILE" ]]; then
    say "[📭] No aliases found. Use: ssm-connect --add-alias <alias> <id>"
    return 0
  fi

  mkdir -p "$(dirname "$USAGE_FILE")"
  touch "$USAGE_FILE"
  say "[🔍] Selecting instance interactively..."

  local has_groups sorted_rows display selected name instance_id
  has_groups=$(awk 'NF >= 3 { print 1; exit }' "$ALIAS_FILE")

  # Merge usage data (keyed by alias) and sort by group then recency. Match on
  # FILENAME, not the NR==FNR idiom, which misfires when the usage file is empty
  # (then the alias file's first line would be swallowed as usage data).
  sorted_rows=$(awk -F'\t' -v usage="$USAGE_FILE" '
    FILENAME == usage { count[$1] = $2 + 0; lastused[$1] = $3 + 0; next }
    {
      n = split($0, f, /[ \t]+/)
      a = f[1]; id = f[2]; grp = (n >= 3) ? f[3] : ""
      c = (a in count)    ? count[a]    : 0
      l = (a in lastused) ? lastused[a] : 0
      sort_grp = (grp == "") ? "~" : grp   # ungrouped sorts last
      print sort_grp "\t" l "\t" c "\t" a "\t" id "\t" grp
    }
  ' "$USAGE_FILE" "$ALIAS_FILE" | sort -t $'\t' -k1,1 -k2,2nr -k3,3nr)

  if [[ "$has_groups" == "1" ]]; then
    display=$({
      printf "ALIAS\tINSTANCE\tGROUP\n"
      printf '%s\n' "$sorted_rows" | awk -F'\t' \
        -v c_grp="$C_GRP" -v c_dim="$C_DIM" -v c_reset="$C_RESET" '
        {
          grp = ($6 == "") ? (c_dim "—" c_reset) : (c_grp $6 c_reset)
          printf "%s\t%s\t%s\n", $4, $5, grp
        }'
    } | column -t -s $'\t')
  else
    display=$({
      printf "ALIAS\tINSTANCE\n"
      printf '%s\n' "$sorted_rows" | awk -F'\t' '{ printf "%s\t%s\n", $4, $5 }'
    } | column -t -s $'\t')
  fi

  selected=$(printf '%s\n' "$display" \
    | fzf --ansi --header-lines=1 --color=header:bold --prompt="Select instance: ")
  [[ -n "$selected" ]] || { say "[⚠️] No instance selected."; return 0; }

  name=$(awk '{print $1}' <<<"$selected")
  instance_id=$(get_instance_id "$name")

  record_usage "$name"
  start_session "$name" "$instance_id"
  say "[✅] Session ended."
}

cmd_connect() {
  require_tools aws fzf
  ensure_sso_login
  if (( $# == 1 )); then
    connect_direct "$1"
  else
    connect_interactive
  fi
}

# ============================================================================
# Entry point
# ============================================================================
main() {
  init_runtime

  # Daily, in the background, check for a newer release and stash a banner;
  # show the previous run's banner now without ever blocking on the network.
  run_daily_update_check >/dev/null 2>&1 &
  show_update_info

  case "${1:-}" in
    --help|-h)                 cmd_help ;;
    --add-alias|-a)            shift; cmd_add_alias "$@" ;;
    --remove-alias|-r)         shift; cmd_remove_alias "$@" ;;
    --set-group)               shift; cmd_set_group "$@" ;;
    --unset-group)             shift; cmd_unset_group "$@" ;;
    --list-aliases|-l)         cmd_list_aliases ;;
    --version)                 cmd_version ;;
    --info)                    cmd_info ;;
    --whats-new)               cmd_whats_new ;;
    --configure-sso)           shift; cmd_configure_sso "$@" ;;
    --config)                  shift; cmd_config "$@" ;;
    --check-update)            cmd_check_update ;;
    --install-bash-completion) cmd_install_completion ;;
    --install-zsh-completion)  install_zsh_completion ;;
    --update)                  cmd_update ;;
    --update-plugin)           cmd_update_plugin ;;
    --uninstall)               cmd_uninstall ;;
    --scp)                     shift; cmd_scp "$@" ;;
    --*|-*)                    warn "Unknown option: ${1:-}"; cmd_help; exit 1 ;;
    *)                         cmd_connect "$@" ;;
  esac
}

main "$@"
