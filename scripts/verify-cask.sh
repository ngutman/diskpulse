#!/usr/bin/env bash
set -euo pipefail

REPO="${DISKPULSE_REPO:-ngutman/diskpulse}"
TAP_REPO="${DISKPULSE_TAP_REPO:-ngutman/homebrew-tap}"
TAP_NAME="${DISKPULSE_TAP_NAME:-ngutman/tap}"
CASK_NAME="${DISKPULSE_CASK_NAME:-diskpulse}"

VERSION=""
RUN_BREW=0
RUN_INSTALL=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/verify-cask.sh [version] [options]

Verifies that Casks/diskpulse.rb in ngutman/homebrew-tap matches the published GitHub
Release version, SHA-256 checksum (from SHA256SUMS.txt), and reachable DMG URL.

Options:
  --brew      Also tap ngutman/tap and run `brew audit --cask --strict`
  --install   Also run `brew install --cask` and verify Info.plist version (implies --brew)
  -h, --help  Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --brew)    RUN_BREW=1; shift ;;
    --install) RUN_BREW=1; RUN_INSTALL=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 64
      ;;
    *)
      if [[ -z "$VERSION" ]]; then
        VERSION="${1#v}"
        shift
      else
        echo "Unexpected argument: $1" >&2
        exit 64
      fi
      ;;
  esac
done

fail() {
  echo "ERROR: $1" >&2
  exit 1
}

if [[ -z "$VERSION" ]]; then
  if command -v gh >/dev/null 2>&1; then
    VERSION="$(gh release view --repo "$REPO" --json tagName -q .tagName)"
  else
    VERSION="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
      | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  fi
  VERSION="${VERSION#v}"
fi
[[ -n "$VERSION" ]] || fail "Could not determine release version for $REPO."

DMG_NAME="DiskPulse-${VERSION}-arm64.dmg"
DMG_URL="https://github.com/$REPO/releases/download/v${VERSION}/${DMG_NAME}"
SUMS_URL="https://github.com/$REPO/releases/download/v${VERSION}/SHA256SUMS.txt"

echo "==> Verifying Homebrew cask for DiskPulse v${VERSION}..."

SUMS_CONTENT="$(curl -fsSL "$SUMS_URL")" || fail "Could not fetch $SUMS_URL"
EXPECTED_SHA="$(awk -v file="$DMG_NAME" '$2 == file { print $1; exit }' <<< "$SUMS_CONTENT")"
[[ "$EXPECTED_SHA" =~ ^[0-9a-fA-F]{64}$ ]] || fail "Could not extract valid SHA-256 for $DMG_NAME from SHA256SUMS.txt."

# Prefer GitHub API over raw.githubusercontent.com to avoid CDN cache lag right after a push.
if command -v gh >/dev/null 2>&1; then
  CASK_CONTENT="$(gh api "repos/$TAP_REPO/contents/Casks/${CASK_NAME}.rb" --jq '.content' | base64 -d)"
else
  CASK_CONTENT="$(curl -fsSL "https://raw.githubusercontent.com/$TAP_REPO/main/Casks/${CASK_NAME}.rb?t=$(date +%s)")"
fi

CASK_VERSION="$(sed -n 's/^[[:space:]]*version[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$CASK_CONTENT" | head -n1)"
CASK_SHA="$(sed -n 's/^[[:space:]]*sha256[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$CASK_CONTENT" | head -n1)"

[[ "$CASK_VERSION" == "$VERSION" ]] || fail "Cask version mismatch: tap has '$CASK_VERSION', expected '$VERSION'."
[[ "$CASK_SHA" == "$EXPECTED_SHA" ]] || fail "Cask sha256 mismatch: tap has '$CASK_SHA', expected '$EXPECTED_SHA'."

echo "    version : $CASK_VERSION (matches release v$VERSION)"
echo "    sha256  : $CASK_SHA (matches SHA256SUMS.txt)"

curl -fsSIL -o /dev/null "$DMG_URL" || fail "Release DMG URL is not reachable: $DMG_URL"
echo "    url     : reachable ($DMG_URL)"

if [[ "$RUN_BREW" == "1" ]]; then
  echo "==> Running Homebrew audit..."
  HOMEBREW_NO_AUTO_UPDATE=1 brew tap "$TAP_NAME"
  TAP_DIR="$(brew --repository "$TAP_NAME")"
  if [[ -d "$TAP_DIR/.git" ]]; then
    git -C "$TAP_DIR" pull --ff-only --quiet
  fi
  brew trust "$TAP_NAME" 2>/dev/null || true
  HOMEBREW_NO_AUTO_UPDATE=1 brew audit --cask --strict "$TAP_NAME/$CASK_NAME"
fi

if [[ "$RUN_INSTALL" == "1" ]]; then
  echo "==> Installing cask and verifying app bundle version..."
  HOMEBREW_NO_AUTO_UPDATE=1 brew install --cask "$TAP_NAME/$CASK_NAME"
  INSTALLED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/DiskPulse.app/Contents/Info.plist)"
  [[ "$INSTALLED_VERSION" == "$VERSION" ]] || fail "Installed app version '$INSTALLED_VERSION' != '$VERSION'."
  echo "    installed: DiskPulse.app $INSTALLED_VERSION"
fi

echo "==> Homebrew cask verification passed for DiskPulse v${VERSION}."
