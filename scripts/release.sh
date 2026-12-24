#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

VERSION=""
NOTARY_PROFILE="${DISKPULSE_NOTARY_PROFILE:-diskpulse-notary}"
NOTARY_KEYCHAIN="${DISKPULSE_NOTARY_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"
SKIP_NOTARIZE=0
SKIP_GATES=0
ALLOW_DIRTY=0
DRY_RUN=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/release.sh <version> [options]

Validates CHANGELOG.md and Resources/Info.plist for <version>, builds an Apple Silicon
(arm64) DiskPulse.app powered by BloodCore, signs with Developer ID + hardened runtime +
secure timestamp, notarizes & staples via Apple notarytool, packages .dmg + .zip, and
generates SHA256SUMS.txt + RELEASE_NOTES.md in dist/release/.

Options:
  --notary-profile <name>  Keychain profile for xcrun notarytool (default: diskpulse-notary)
  --dry-run                Validate Info.plist, CHANGELOG.md, and gates, preview release
                           notes, and exit without signing/notarizing or writing artifacts
  --skip-notarize          Skip Apple notarization & stapling (signed only)
  --skip-gates             Skip ./scripts/check.sh (only when already verified)
  --allow-dirty            Allow uncommitted changes in working tree
  -h, --help               Show this help
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --notary-profile)
      NOTARY_PROFILE="${2:-}"
      shift 2
      ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --skip-notarize) SKIP_NOTARIZE=1; shift ;;
    --skip-gates)    SKIP_GATES=1; shift ;;
    --allow-dirty)   ALLOW_DIRTY=1; shift ;;
    -h|--help)       usage; exit 0 ;;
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

if [[ -z "$VERSION" ]]; then
  VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
fi

PLIST_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
if [[ "$VERSION" != "$PLIST_VERSION" ]]; then
  echo "ERROR: Requested version ($VERSION) does not match Resources/Info.plist ($PLIST_VERSION)." >&2
  echo "Hint: Run './scripts/changelog.sh release $VERSION' to update CHANGELOG.md and Info.plist first." >&2
  exit 1
fi

echo "==> Validating CHANGELOG.md for version $VERSION..."
./scripts/changelog.sh check --version "$VERSION"

if [[ "$ALLOW_DIRTY" != "1" && -n "$(git status --porcelain)" ]]; then
  echo "ERROR: Working tree is dirty. Commit or stash changes first (or pass --allow-dirty)." >&2
  exit 1
fi

if [[ "$SKIP_GATES" != "1" ]]; then
  echo "==> Running full verification gates..."
  ./scripts/check.sh
fi

if [[ "$DRY_RUN" == "1" ]]; then
  echo ""
  echo "==> Dry run succeeded for DiskPulse v$VERSION. Release notes preview:"
  echo "-------------------------------------------------------------------"
  ./scripts/changelog.sh read "$VERSION"
  echo "-------------------------------------------------------------------"
  exit 0
fi

SIGN_IDENTITY="${DISKPULSE_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
fi
if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" != Developer\ ID\ Application:* ]]; then
  echo "ERROR: Release packaging requires a 'Developer ID Application' certificate in Keychain." >&2
  exit 1
fi

echo "==> Building Apple Silicon DiskPulse $VERSION (arm64)..."
./scripts/bundle-app.sh release --notarize-sign
codesign --verify --deep --strict --verbose=2 dist/DiskPulse.app

RELEASE_DIR="$ROOT_DIR/dist/release"
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

ZIP_NAME="DiskPulse-${VERSION}-arm64.zip"
DMG_NAME="DiskPulse-${VERSION}-arm64.dmg"
ZIP_PATH="$RELEASE_DIR/$ZIP_NAME"
DMG_PATH="$RELEASE_DIR/$DMG_NAME"

NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE")
if [[ -n "$NOTARY_KEYCHAIN" && -f "$NOTARY_KEYCHAIN" ]]; then
  NOTARY_ARGS+=(--keychain "$NOTARY_KEYCHAIN")
fi

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  echo "==> Packaging app zip for notarization..."
  ditto -c -k --keepParent dist/DiskPulse.app "$ZIP_PATH"

  echo "==> Submitting app to Apple Notary service (profile: $NOTARY_PROFILE)..."
  xcrun notarytool submit "$ZIP_PATH" "${NOTARY_ARGS[@]}" --wait

  echo "==> Stapling notarization ticket to DiskPulse.app..."
  xcrun stapler staple dist/DiskPulse.app
  xcrun stapler validate dist/DiskPulse.app

  echo "==> Re-packaging stapled DiskPulse.app into $ZIP_NAME..."
  rm -f "$ZIP_PATH"
  ditto -c -k --keepParent dist/DiskPulse.app "$ZIP_PATH"
else
  echo "==> Skipping notarization (--skip-notarize). Packaging $ZIP_NAME..."
  ditto -c -k --keepParent dist/DiskPulse.app "$ZIP_PATH"
fi

echo "==> Creating $DMG_NAME..."
DMG_STAGE="$(mktemp -d)"
trap 'rm -rf "$DMG_STAGE"' EXIT
cp -R dist/DiskPulse.app "$DMG_STAGE/DiskPulse.app"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "DiskPulse $VERSION" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH"

echo "==> Signing $DMG_NAME..."
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"

if [[ "$SKIP_NOTARIZE" != "1" ]]; then
  echo "==> Submitting $DMG_NAME to Apple Notary service..."
  xcrun notarytool submit "$DMG_PATH" "${NOTARY_ARGS[@]}" --wait

  echo "==> Stapling notarization ticket to $DMG_NAME..."
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"

  echo "==> Verifying Gatekeeper acceptance (spctl)..."
  spctl --assess --type execute --verbose=2 dist/DiskPulse.app
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_PATH"
fi

echo "==> Generating SHA256SUMS.txt and RELEASE_NOTES.md..."
(
  cd "$RELEASE_DIR"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

{
  ./scripts/changelog.sh read "$VERSION"
  echo ""
  echo "### Checksums (SHA-256)"
  echo '```'
  cat "$RELEASE_DIR/SHA256SUMS.txt"
  echo '```'
} > "$RELEASE_DIR/RELEASE_NOTES.md"

echo ""
echo "==> Release artifacts ready in $RELEASE_DIR:"
ls -lh "$RELEASE_DIR"
echo ""
cat "$RELEASE_DIR/SHA256SUMS.txt"
echo ""
echo "==> Next: tag and publish the GitHub Release:"
echo "    git tag -a v${VERSION} -m \"Release v${VERSION}\" && git push origin v${VERSION}"
echo "    gh release create v${VERSION} \"$DMG_PATH\" \"$ZIP_PATH\" \"$RELEASE_DIR/SHA256SUMS.txt\" --title \"DiskPulse v${VERSION}\" --notes-file \"$RELEASE_DIR/RELEASE_NOTES.md\""
