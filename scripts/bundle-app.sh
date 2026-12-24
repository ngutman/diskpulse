#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="release"
UNIVERSAL="${DISKPULSE_UNIVERSAL:-0}"
NOTARIZE_SIGN="${DISKPULSE_SIGN_TIMESTAMP:-0}"

for arg in "$@"; do
  case "$arg" in
    debug|release) CONFIG="$arg" ;;
    --universal)
      echo "ERROR: Pure Blood staticlib currently supports Apple Silicon (arm64) only." >&2
      exit 64
      ;;
    --notarize-sign) NOTARIZE_SIGN=1 ;;
    --help|-h)
      echo "Usage: ./scripts/bundle-app.sh [debug|release] [--universal] [--notarize-sign]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 64
      ;;
  esac
done

APP_NAME="DiskPulse"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

BLOOD_BIN="${BLOOD_BIN:-$(command -v blood || echo "$HOME/.blood/bin/blood")}"
if [[ ! -x "$BLOOD_BIN" ]]; then
  echo "ERROR: Blood compiler not found (set BLOOD_BIN or install to ~/.blood/bin/blood)." >&2
  exit 1
fi

BLOOD_LIB="$ROOT_DIR/BloodCore/build/libdiskpulse_blood.a"
BLOOD_HDR="$ROOT_DIR/BloodCore/build/diskpulse_blood.h"
NEED_BLOOD_BUILD=0
if [[ "${DISKPULSE_FORCE_BLOOD_REBUILD:-0}" == "1" || ! -f "$BLOOD_LIB" || ! -f "$BLOOD_HDR" ]]; then
  NEED_BLOOD_BUILD=1
elif [[ -n "$(find "$ROOT_DIR/BloodCore" -maxdepth 4 \( -name '*.blood' -o -name 'Blood.toml' \) -newer "$BLOOD_LIB" 2>/dev/null | head -n 1)" ]]; then
  NEED_BLOOD_BUILD=1
fi

if [[ "$NEED_BLOOD_BUILD" == "1" ]]; then
  echo "==> Building BloodCore static library (arm64, release)..."
  (
    cd "$ROOT_DIR/BloodCore"
    mkdir -p build
    "$BLOOD_BIN" build diskpulse_blood --release --emit staticlib --emit-header build/diskpulse_blood.h -o build/libdiskpulse_blood.a
  )
else
  echo "==> BloodCore static library up to date (skipping rebuild)."
fi

ARCH_FLAGS=(--arch arm64)
echo "==> Building $APP_NAME ($CONFIG, arm64)..."

cd "$ROOT_DIR"
swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --product "$APP_NAME"
BIN_DIR="$(swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)"
BIN_PATH="$BIN_DIR/$APP_NAME"

if [[ ! -x "$BIN_PATH" ]]; then
  echo "ERROR: Binary not found at $BIN_PATH" >&2
  exit 1
fi

if [[ "$UNIVERSAL" == "1" ]]; then
  ARCHS="$(lipo -archs "$BIN_PATH")"
  echo "==> Binary architectures: $ARCHS"
  if [[ "$ARCHS" != *"arm64"* || "$ARCHS" != *"x86_64"* ]]; then
    echo "ERROR: Expected universal binary (arm64 + x86_64), got: $ARCHS" >&2
    exit 1
  fi
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS/Info.plist"

# Generate (or reuse cached) Tahoe Glass AppIcon.icns using CoreGraphics + iconutil
CACHED_ICNS="$ROOT_DIR/.build/AppIcon.icns"
if [[ -s "$CACHED_ICNS" && ! "$ROOT_DIR/scripts/bundle-app.sh" -nt "$CACHED_ICNS" ]]; then
  cp "$CACHED_ICNS" "$RES_DIR/AppIcon.icns"
else
  ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET_DIR"

  swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, name) in sizes {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px)

    // Rounded macOS squircle background
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.21, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 1).cgColor
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: s/2, y: s), end: CGPoint(x: s/2, y: 0), options: [])

    // Subtle glass rim highlight
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
    ctx.setLineWidth(max(1, s * 0.015))
    ctx.addPath(bgPath)
    ctx.strokePath()
    ctx.restoreGState()

    // Segmented disk arc + pulse dot (Tahoe Glass palette)
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let radius = s * 0.265
    let lineW = max(2, s * 0.082)
    ctx.setLineWidth(lineW)
    ctx.setLineCap(.round)

    // Base ring track
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.10).cgColor)
    ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()

    // Cool indigo segment
    ctx.setStrokeColor(NSColor(calibratedRed: 0.42, green: 0.61, blue: 0.91, alpha: 1).cgColor)
    ctx.addArc(center: center, radius: radius, startAngle: .pi * 0.35, endAngle: .pi * 1.15, clockwise: false)
    ctx.strokePath()

    // Eucalyptus teal segment
    ctx.setStrokeColor(NSColor(calibratedRed: 0.29, green: 0.66, blue: 0.60, alpha: 1).cgColor)
    ctx.addArc(center: center, radius: radius, startAngle: .pi * 1.32, endAngle: .pi * 1.78, clockwise: false)
    ctx.strokePath()

    // Warm terracotta pulse segment (growth signal)
    ctx.setStrokeColor(NSColor(calibratedRed: 0.90, green: 0.56, blue: 0.32, alpha: 1).cgColor)
    ctx.addArc(center: center, radius: radius, startAngle: -.pi * 0.08, endAngle: .pi * 0.20, clockwise: false)
    ctx.strokePath()

    // Subtle center emerald live dot
    let dotR = s * 0.055
    ctx.setFillColor(NSColor(calibratedRed: 0.29, green: 0.71, blue: 0.55, alpha: 1).cgColor)
    ctx.fillEllipse(in: CGRect(x: center.x - dotR, y: center.y - dotR, width: dotR * 2, height: dotR * 2))

    NSGraphicsContext.restoreGraphicsState()
    if let data = rep.representation(using: .png, properties: [:]) {
        try data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT

  if command -v iconutil >/dev/null 2>&1; then
    mkdir -p "$(dirname "$CACHED_ICNS")"
    TMP_ICNS="$(dirname "$CACHED_ICNS")/AppIcon.tmp.$$.icns"
    iconutil -c icns "$ICONSET_DIR" -o "$TMP_ICNS"
    mv -f "$TMP_ICNS" "$CACHED_ICNS"
    cp "$CACHED_ICNS" "$RES_DIR/AppIcon.icns"
  fi
  rm -rf "$(dirname "$ICONSET_DIR")"
fi

SIGN_IDENTITY="${DISKPULSE_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application:/ { print $2; exit }')"
fi
if [[ -z "$SIGN_IDENTITY" && "$NOTARIZE_SIGN" != "1" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Apple Development:/ { print $2; exit }')"
fi

# Strip Finder/quarantine xattrs before signing so codesign & notarytool never reject them
xattr -cr "$APP_BUNDLE"

if [[ "$NOTARIZE_SIGN" == "1" ]]; then
  if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" != Developer\ ID\ Application:* ]]; then
    echo "ERROR: --notarize-sign requires a 'Developer ID Application' certificate in Keychain." >&2
    exit 1
  fi
  echo "==> Signing $APP_BUNDLE with \"$SIGN_IDENTITY\" (hardened runtime + secure timestamp)..."
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
elif [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing $APP_BUNDLE with \"$SIGN_IDENTITY\" (stable TCC identity)..."
  codesign --force --deep --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "==> Ad-hoc signing $APP_BUNDLE (set DISKPULSE_CODESIGN_IDENTITY for stable TCC approvals)..."
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "==> Done: $APP_BUNDLE"
