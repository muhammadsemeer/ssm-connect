#!/usr/bin/env bash
set -euo pipefail

# Announce a release on Telegram. Builds the message from the matching
# CHANGELOG.md section, shows it for review, and posts it to the channel.
#
# Credentials are NEVER stored in this repo (it's public). They come from the
# environment, or from a credentials file outside the working tree — see
# load_credentials() below.

# === Config ===
readonly GIT_REPO_PATH="$(cd "$(dirname "$0")" && pwd)"
readonly VERSION_FILE="$GIT_REPO_PATH/version"
readonly CHANGELOG_FILE="$GIT_REPO_PATH/CHANGELOG.md"

readonly PROJECT_NAME="SSM Connect"
readonly TELEGRAM_API="https://api.telegram.org"
# Telegram rejects a sendMessage text longer than this (in characters).
readonly TG_TEXT_LIMIT=4096

# Credentials file locations, most specific first.
readonly CRED_FILES=(
  "${SSM_TELEGRAM_ENV:-}"
  "$GIT_REPO_PATH/.telegram.env"
  "$HOME/.config/ssm-connect/release.env"
)

# === Output helpers ===
say()  { printf '%s\n' "$*"; }
warn() { printf '[⚠️] %s\n' "$*" >&2; }
die()  { printf '[❌] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: $0 [version] [options]

Posts a release announcement to Telegram, built from the CHANGELOG.md
section for the given version.

  $0                  Announce the version in ./version
  $0 2.6.0            Announce v2.6.0 explicitly

Options:
  -n, --dry-run       Print the message and exit without sending
  -e, --edit          Open the draft in \$EDITOR before sending
  -f, --file FILE     Send FILE instead of building from the changelog
  -p, --plain         Treat the message as literal text, escaping HTML
                      specials (use with --file for hand-written notes)
  -y, --yes           Skip the confirmation prompt
  -c, --check         Verify credentials and channel access, then exit
      --delete ID     Delete a previously sent message by id
  -h, --help          Show this help

Credentials (required, never read from the repo's tracked files):
  TELEGRAM_BOT_TOKEN  Bot token from @BotFather
  TELEGRAM_CHAT_ID    Target channel/chat id (e.g. -1001234567890)

Set them in the environment, or put them in one of:
$(printf '    %s\n' "${CRED_FILES[@]:1}")
  as KEY=value lines (chmod 600). Point \$SSM_TELEGRAM_ENV at another file to
  override.
EOF
  exit "${1:-1}"
}

# === Argument parsing ===
VERSION_ARG=""
DRY_RUN=false
EDIT=false
ASSUME_YES=false
CHECK_ONLY=false
PLAIN=false
DELETE_ID=""
MESSAGE_FILE=""

while (( $# )); do
  case "$1" in
    -n|--dry-run) DRY_RUN=true ;;
    -e|--edit)    EDIT=true ;;
    -y|--yes)     ASSUME_YES=true ;;
    -c|--check)   CHECK_ONLY=true ;;
    -p|--plain)   PLAIN=true ;;
    --delete)
      [[ -n "${2:-}" ]] || die "--delete needs a message id."
      DELETE_ID="$2"; shift
      ;;
    -f|--file)
      [[ -n "${2:-}" ]] || die "--file needs a path."
      MESSAGE_FILE="$2"; shift
      ;;
    -h|--help)    usage 0 ;;
    -*)           warn "Unknown option: $1"; usage ;;
    *)
      [[ -z "$VERSION_ARG" ]] || die "Unexpected extra argument: $1"
      VERSION_ARG="$1"
      ;;
  esac
  shift
done

# === Credentials ===
# Fill in whichever of the two values the environment doesn't already provide
# from the first credentials file that exists. The file is parsed, not sourced:
# sourcing it would both run arbitrary code and clobber a value the caller set
# explicitly in the environment (e.g. TELEGRAM_CHAT_ID=... to post elsewhere).
load_credentials() {
  local f line key val
  for f in "${CRED_FILES[@]}"; do
    [[ -n "$f" && -f "$f" ]] || continue

    while IFS= read -r line || [[ -n "$line" ]]; do
      case "$line" in
        ''|[[:space:]]*'#'*|'#'*) continue ;;
        *=*) ;;
        *) continue ;;
      esac
      key="${line%%=*}"; key="${key//[[:space:]]/}"
      val="${line#*=}"
      val="${val#[\"\']}"; val="${val%[\"\']}"

      if [[ "$key" == "TELEGRAM_BOT_TOKEN" && -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
        TELEGRAM_BOT_TOKEN="$val"
      elif [[ "$key" == "TELEGRAM_CHAT_ID" && -z "${TELEGRAM_CHAT_ID:-}" ]]; then
        TELEGRAM_CHAT_ID="$val"
      fi
    done < "$f"
    break
  done

  [[ -n "${TELEGRAM_BOT_TOKEN:-}" ]] || die "TELEGRAM_BOT_TOKEN is not set.
    See: $0 --help"
  [[ -n "${TELEGRAM_CHAT_ID:-}" ]] || die "TELEGRAM_CHAT_ID is not set.
    See: $0 --help"
}

# Call the Telegram Bot API. The token goes in via curl's stdin config so it
# never appears in the process list; POST fields are passed normally.
# Echoes the response body; returns non-zero when the call didn't succeed.
telegram_api() {
  local method="$1"; shift
  local body
  body=$(printf 'url = "%s/bot%s/%s"\n' "$TELEGRAM_API" "$TELEGRAM_BOT_TOKEN" "$method" \
    | curl -sS --config - "$@") || return 1
  printf '%s\n' "$body"
  [[ "$body" == *'"ok":true'* ]]
}

# Pull a human-readable error out of a Telegram API response.
api_error() {
  sed -n 's/.*"description":"\([^"]*\)".*/\1/p' <<<"$1" | head -1
}

# === Message building ===

# Print the raw CHANGELOG body for a version (heading excluded).
extract_release_notes() {
  local version="$1"
  awk -v header="## [$version]" '
    index($0, header) == 1 { capture = 1; next }
    capture && /^## \[/    { exit }
    capture                { print }
  ' "$CHANGELOG_FILE"
}

# Convert one line of changelog markdown to Telegram HTML: escape the HTML
# specials first, then re-introduce tags for code spans, bold and links.
markdown_to_html() {
  sed -e 's/&/\&amp;/g' \
      -e 's/</\&lt;/g' \
      -e 's/>/\&gt;/g' \
      -e 's/`\([^`]*\)`/<code>\1<\/code>/g' \
      -e 's/\*\*\([^*]*\)\*\*/<b>\1<\/b>/g' \
      -e 's/\[\([^]]*\)\](\([^)]*\))/<a href="\2">\1<\/a>/g'
}

# Turn "### Added" style headings into emoji section labels, "- item" into
# bullets, and drop the blank-line noise between them.
format_sections() {
  awk '
    function label(h) {
      if (h == "Added")                    return "✨ Added"
      if (h == "Changed" || h == "Improved") return "🔄 Improved"
      if (h == "Fixed")                    return "🐛 Fixed"
      if (h == "Removed" || h == "Cleanup") return "🧹 Cleanup"
      if (h == "Deprecated")               return "⚠️ Deprecated"
      if (h == "Security")                 return "🔒 Security"
      if (h == "Note" || h == "Notes")     return "📝 Note"
      return "🔸 " h
    }
    /^### / {
      h = substr($0, 5)
      sub(/[ \t\r]+$/, "", h)
      printf "\n<b>%s</b>\n", label(h)
      next
    }
    /^[-*] / { printf "• %s\n", substr($0, 3); next }
    /^[ \t]*$/ { next }
    { print }
  '
}

build_message() {
  local version="$1" notes
  notes=$(extract_release_notes "$version")
  [[ -n "${notes//[[:space:]]/}" ]] \
    || die "No changelog entry for $version in CHANGELOG.md"

  printf '<b>🎉 %s v%s</b>\n' "$PROJECT_NAME" "$version"
  printf '%s\n' "$notes" | markdown_to_html | format_sections
}

# === Determine version ===
if [[ -n "$VERSION_ARG" ]]; then
  VERSION="${VERSION_ARG#v}"
else
  [[ -f "$VERSION_FILE" ]] || die "No version file at $VERSION_FILE"
  VERSION=$(<"$VERSION_FILE")
fi
VERSION="${VERSION//[[:space:]]/}"
[[ -n "$VERSION" ]] || die "Could not determine a version to announce."

load_credentials

# === Delete a previously sent message ===
if [[ -n "$DELETE_ID" ]]; then
  [[ "$DELETE_ID" =~ ^[0-9]+$ ]] || die "Message id must be numeric: $DELETE_ID"
  response=$(telegram_api deleteMessage \
    --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
    -d "message_id=$DELETE_ID") \
    || die "Could not delete message $DELETE_ID: $(api_error "$response")"
  say "[🗑️] Deleted message $DELETE_ID from $TELEGRAM_CHAT_ID."
  exit 0
fi

# === Credentials/channel check ===
if $CHECK_ONLY; then
  response=$(telegram_api getMe) \
    || die "Bot token rejected: $(api_error "$response")"
  say "[✅] Bot: $(sed -n 's/.*"username":"\([^"]*\)".*/@\1/p' <<<"$response" | head -1)"

  response=$(telegram_api getChat --data-urlencode "chat_id=$TELEGRAM_CHAT_ID") \
    || die "Cannot access chat $TELEGRAM_CHAT_ID: $(api_error "$response")
    Add the bot to the channel as an administrator with 'Post messages'."
  say "[✅] Chat: $(sed -n 's/.*"title":"\([^"]*\)".*/\1/p' <<<"$response" | head -1) ($TELEGRAM_CHAT_ID)"
  exit 0
fi

# === Compose ===
if [[ -n "$MESSAGE_FILE" ]]; then
  [[ -f "$MESSAGE_FILE" ]] || die "Message file not found: $MESSAGE_FILE"
  MESSAGE=$(<"$MESSAGE_FILE")
else
  MESSAGE=$(build_message "$VERSION")
fi

# Literal text mode: escape the HTML specials so hand-written notes can't be
# mangled by, or rejected as, malformed markup.
if $PLAIN; then
  MESSAGE=$(printf '%s\n' "$MESSAGE" \
    | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
fi

if $EDIT; then
  draft=$(mktemp "${TMPDIR:-/tmp}/ssm-release-note.XXXXXX")
  trap 'rm -f "${draft:-}"' EXIT
  printf '%s\n' "$MESSAGE" > "$draft"
  "${EDITOR:-vi}" "$draft"
  MESSAGE=$(<"$draft")
  [[ -n "${MESSAGE//[[:space:]]/}" ]] || die "Draft is empty; nothing sent."
fi

if (( ${#MESSAGE} > TG_TEXT_LIMIT )); then
  warn "Message is ${#MESSAGE} chars; Telegram allows $TG_TEXT_LIMIT. Truncating."
  MESSAGE="${MESSAGE:0:$((TG_TEXT_LIMIT - 2))}…"
fi

# === Preview ===
say ""
say "[📋] Telegram announcement"
say "    Chat: $TELEGRAM_CHAT_ID"
say "    Message:"
printf '%s\n' "$MESSAGE" | sed 's/^/      /'
say ""

if $DRY_RUN; then
  say "[🔍] Dry run — nothing was sent."
  exit 0
fi

if ! $ASSUME_YES; then
  read -rp "Send this to Telegram? (y/n): " confirm
  if [[ "$confirm" != "y" ]]; then
    say "[ℹ️] Aborted."
    exit 0
  fi
fi

# === Send ===
response=$(telegram_api sendMessage \
  --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
  --data-urlencode "text=$MESSAGE" \
  -d "parse_mode=HTML" \
  -d "link_preview_options={\"is_disabled\":true}") \
  || die "Telegram rejected the message: $(api_error "$response")"

# Report the message id: it's the only handle for deleting a mistaken post
# (bots can delete their own messages for up to 48 hours).
MSG_ID=$(sed -n 's/.*"message_id":\([0-9]*\).*/\1/p' <<<"$response" | head -1)
say "[🚀] Announced v$VERSION on Telegram (message ${MSG_ID:-?})."
say "[ℹ️] To remove it: $0 --delete ${MSG_ID:-<id>}"