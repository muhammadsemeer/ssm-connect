#!/usr/bin/env bash
set -euo pipefail

# === Config ===
readonly GIT_REPO_PATH="$(cd "$(dirname "$0")" && pwd)"
readonly GIT_VERSION_FILE="$GIT_REPO_PATH/version"

# === Output helpers ===
say()  { printf '%s\n' "$*"; }
warn() { printf '[⚠️] %s\n' "$*" >&2; }
die()  { printf '[⚠️] %s\n' "$*" >&2; exit 1; }

usage() {
  echo "Usage: $0 [patch|minor|major] [--dry-run]"
  exit 1
}

# === Argument parsing ===
(( $# >= 1 && $# <= 2 )) || usage
BUMP_TYPE="$1"
case "$BUMP_TYPE" in
  patch|minor|major) ;;
  *) usage ;;
esac

DRY_RUN=false
[[ "${2:-}" == "--dry-run" ]] && DRY_RUN=true

# === Ensure on master branch ===
CURRENT_BRANCH=$(git -C "$GIT_REPO_PATH" rev-parse --abbrev-ref HEAD)
[[ "$CURRENT_BRANCH" == "master" ]] \
  || die "You are not on the master branch. Current branch: $CURRENT_BRANCH"

# === Read current version from file ===
if [[ -f "$GIT_VERSION_FILE" ]]; then
  CURRENT_VERSION=$(<"$GIT_VERSION_FILE")
  CURRENT_VERSION="${CURRENT_VERSION//[[:space:]]/}"
else
  say "[ℹ️] No version file found. Assuming 0.0.0"
  CURRENT_VERSION="0.0.0"
fi

IFS='.' read -r MAJOR MINOR PATCH <<< "$CURRENT_VERSION"
MAJOR=${MAJOR:-0}; MINOR=${MINOR:-0}; PATCH=${PATCH:-0}

case "$BUMP_TYPE" in
  patch) PATCH=$((PATCH + 1)) ;;
  minor) MINOR=$((MINOR + 1)); PATCH=0 ;;
  major) MAJOR=$((MAJOR + 1)); MINOR=0; PATCH=0 ;;
esac

NEW_VERSION="${MAJOR}.${MINOR}.${PATCH}"
TAG_NAME="v$NEW_VERSION"

say "[🚧] Bumping version: $CURRENT_VERSION → $NEW_VERSION"

if $DRY_RUN; then
  say "[🔍] Dry-run mode is ON. No files will be written."
  say "[🧪] Would bump version file to $NEW_VERSION and create tag $TAG_NAME"
  exit 0
fi

# === Signing setup ===
# ssm-connect --update and its completion installers refuse any file whose
# signature doesn't verify against RELEASE_SIGNERS in ssm-connect.sh, so every
# file they download is signed here, with the matching private key.
readonly SIGNING_KEY="${SSM_CONNECT_SIGNING_KEY:-$HOME/.ssh/github_personal}"
readonly SIGNED_FILES=(ssm-connect.sh CHANGELOG.md completions/ssm-connect.bash completions/ssm-connect.zsh)

cd "$GIT_REPO_PATH"
command -v ssh-keygen >/dev/null || die "ssh-keygen (OpenSSH) is needed to sign the release."
[[ -f "$SIGNING_KEY" ]] || die "Signing key $SIGNING_KEY not found. Set SSM_CONNECT_SIGNING_KEY."
# A signature covers the working tree, but only the commit is released.
git diff --quiet HEAD -- "${SIGNED_FILES[@]}" \
  || die "Commit your changes to ${SIGNED_FILES[*]} first; the release signs them as committed."

# The public key(s) clients trust, as an allowed_signers file.
SIGNERS_FILE=$(mktemp)
AGENT_STARTED=false
cleanup() {
  rm -f "$SIGNERS_FILE"
  if $AGENT_STARTED; then ssh-agent -k >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
awk "
  /^readonly RELEASE_SIGNERS='/ { f = 1; sub(/^readonly RELEASE_SIGNERS='/, \"\") }
  f { if (sub(/'\$/, \"\")) { print; exit } print }
" ssm-connect.sh > "$SIGNERS_FILE"
[[ -s "$SIGNERS_FILE" ]] || die "Could not read RELEASE_SIGNERS from ssm-connect.sh."

# === File updates ===
echo "$NEW_VERSION" > "$GIT_VERSION_FILE"
say "[✅] Updated version file."

# === Sign the release ===
# A throwaway agent holds the key, so its passphrase is asked for once.
say "[🔏] Signing ${SIGNED_FILES[*]} with $SIGNING_KEY..."
# Put back the version file and any signatures from the last release.
undo_bump() {
  local s
  git checkout -q -- version
  for s in "${SIGNED_FILES[@]/%/.sig}"; do
    git checkout -q -- "$s" 2>/dev/null || rm -f "$s"
  done
}
eval "$(ssh-agent -s)" >/dev/null
AGENT_STARTED=true
if ! ssh-add -q "$SIGNING_KEY"; then
  undo_bump
  die "Could not load the signing key; the version was not bumped."
fi
# Given the public half, ssh-keygen signs through the agent.
SIGN_WITH="$SIGNING_KEY"
[[ -f "$SIGNING_KEY.pub" ]] && SIGN_WITH="$SIGNING_KEY.pub"
for f in "${SIGNED_FILES[@]}"; do
  rm -f "$f.sig"
  if ! ssh-keygen -q -Y sign -f "$SIGN_WITH" -n ssm-connect "$f" \
    || ! ssh-keygen -Y verify -f "$SIGNERS_FILE" -I ssm-connect-release -n ssm-connect \
         -s "$f.sig" < "$f" >/dev/null 2>&1; then
    undo_bump
    die "Signing $f failed, or $SIGNING_KEY isn't a key in RELEASE_SIGNERS (ssm-connect.sh). Nothing was committed."
  fi
done
say "[✅] Signed and verified."

# === Git commit, tag & push ===
git add version "${SIGNED_FILES[@]/%/.sig}"
git commit -m "chore: bump version to $NEW_VERSION"

if git rev-parse "$TAG_NAME" >/dev/null 2>&1; then
  warn "Tag $TAG_NAME already exists. Skipping tag creation."
else
  git tag -a "$TAG_NAME" -m "Release $TAG_NAME"
  say "[🏷️] Created git tag: $TAG_NAME"
fi

read -rp "[🔄] Do you want to push the changes to GitHub? (y/n): " push_choice
if [[ "$push_choice" == "y" ]]; then
  git push origin master
  git push origin "$TAG_NAME"
  say "[🚀] Version and tag $TAG_NAME pushed to GitHub."
else
  say "[ℹ️] Skipping push to GitHub."
fi
