#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

MODE="default"
for arg in "$@"; do
  case "$arg" in
    --fast|--pre-commit) MODE="fast" ;;
    --release)           MODE="release" ;;
    --help|-h)
      cat <<'USAGE'
Usage: ./scripts/check.sh [--fast | --pre-commit | --release]

Gates run:
  --fast / --pre-commit : Hygiene + Privacy + Safety/Architecture + Full swift test
  (default)             : Above + Thread Sanitizer (CoreRegressionTests + SettingsFuzzTests + Cleanup)
  --release             : Above + Release app bundle + codesign verify + headless screenshot smoke
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 64
      ;;
  esac
done

fail() {
  echo "" >&2
  echo "GATE FAILED: $1" >&2
  exit 1
}

step() {
  echo ""
  echo "==> [gate] $1"
}

# Runs ripgrep and fails loudly on BOTH matches (exit 0) AND rg errors (exit >= 2).
# Only exit 1 (no matches) is considered clean.
rg_must_be_empty() {
  local message="$1"
  shift
  local out=""
  local rc=0
  out="$(rg "$@" 2>&1)" || rc=$?
  if (( rc == 0 )); then
    echo "$out" >&2
    fail "$message"
  elif (( rc != 1 )); then
    echo "$out" >&2
    fail "ripgrep error (exit $rc) while checking: $message"
  fi
}

# Collect tracked + staged text files (respects .gitignore; ignores deleted files)
TRACKED_FILES=()
while IFS= read -r f; do
  [[ -f "$f" ]] && TRACKED_FILES+=("$f")
done < <(git ls-files -co --exclude-standard)

# ---------------------------------------------------------------------------
# Gate 1: Forbidden / stray files & merge conflict markers
# ---------------------------------------------------------------------------
step "1/6 Repo hygiene & stray files"

STRAY=$(git ls-files -co --exclude-standard | grep -E '(^|/)\.DS_Store$|\.sqlite(-wal|-shm)?$|\.xcresult$|\.xcarchive$|^dist/|^screenshots/|^DerivedData/' || true)
if [[ -n "$STRAY" ]]; then
  echo "$STRAY" >&2
  fail "Forbidden or build-artifact files found in working tree/index."
fi

for f in "${TRACKED_FILES[@]}"; do
  case "$f" in
    docs/assets/*|Resources/*) continue ;;
  esac
  size=$(stat -f%z "$f" 2>/dev/null || echo 0)
  if (( size > 2097152 )); then
    fail "Oversized non-asset file ($size bytes): $f"
  fi
done

CONFLICTS=$(git grep -n -I -E '^(<{7}|={7}|>{7})( |$)' -- ':!scripts/check.sh' || true)
if [[ -n "$CONFLICTS" ]]; then
  echo "$CONFLICTS" >&2
  fail "Unresolved Git conflict markers found."
fi

./scripts/changelog.sh check || fail "CHANGELOG.md validation failed."

# ---------------------------------------------------------------------------
# Gate 2: Public-repo privacy & secret leak checks
# ---------------------------------------------------------------------------
step "2/6 Privacy & secret hygiene"

SCAN_PATHS=(Sources Tests Resources scripts docs README.md ARCHITECTURE.md AGENTS.md CHANGELOG.md .githooks .github)
EXISTING_SCAN_PATHS=()
for p in "${SCAN_PATHS[@]}"; do
  [[ -e "$p" ]] && EXISTING_SCAN_PATHS+=("$p")
done

# 2a. Check current OS username is never hardcoded in tracked files
CURRENT_USER="$(id -un)"
case "$CURRENT_USER" in
  root|user|demo|alice|bob|runner|ubuntu|admin|mac) ;;
  *)
    if (( ${#CURRENT_USER} >= 3 )); then
      rg_must_be_empty "Local username leaked in tracked files." \
        -n -i --fixed-strings -- "$CURRENT_USER" "${EXISTING_SCAN_PATHS[@]}"
    fi
    ;;
esac

# 2b. Check for hardcoded /Users/<real-name>/ outside allowlisted placeholders
rg_must_be_empty "Non-placeholder /Users/<name>/ path found. Use ~/ or /Users/demo/." \
  -n -P --glob '!scripts/check.sh' -- \
  '/Users/(?!(demo|alice|bob|fuzzuser|someone|another-user|username|user|you|<[^>]+>|\$\{|\[\^)[/A-Za-z0-9._-]*)[A-Za-z0-9._-]+/' \
  "${EXISTING_SCAN_PATHS[@]}"

# 2c. Personal emails, signing Team IDs, and secret tokens
rg_must_be_empty "Personal email, signing Team ID, or secret token detected." \
  -n -i --glob '!scripts/check.sh' -e \
  '(@gmail\.com|@yahoo\.com|@icloud\.com|@hotmail\.com|Developer ID Application:.*\([A-Z0-9]{10}\)|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----)' \
  "${EXISTING_SCAN_PATHS[@]}"

# 2d. Ensure git author email isn't an accidental personal consumer email
GIT_EMAIL="$(git config user.email || true)"
if [[ -z "${DISKPULSE_ALLOW_PERSONAL_EMAIL:-}" && "$GIT_EMAIL" =~ @(gmail|yahoo|icloud|hotmail)\.com$ ]]; then
  fail "git user.email is set to a personal address ($GIT_EMAIL). Configure your GitHub noreply email in this repo."
fi

# ---------------------------------------------------------------------------
# Gate 3: Opt-in cleanup, zero-network, no debug cruft, clean layer boundaries
# ---------------------------------------------------------------------------
step "3/6 Opt-in cleanup, zero-network & architecture boundaries"

rg_must_be_empty "Disallowed network or destructive filesystem API found in Sources/." \
  -n -e '\b(URLSession|NWConnection|CFStreamCreatePair|removeItem|trashItem|unlink|rmdir|removefile|rename|renameat|moveItem|replaceItemAt|replaceItem|recycle|exchangedata|truncate|ftruncate)\b' Sources

# Only the opt-in executor may move files or remove its verified private entries.
CLEANUP_EXECUTOR=Sources/DiskPulseCore/Engine/CleanupExecutor.swift
rg_must_be_empty "Cleanup operations must stay inside CleanupExecutor." \
  -n --glob "!$CLEANUP_EXECUTOR" -e '\b(unlinkat|renameatx_np|renamex_np|removeat)\b' Sources
rg_must_be_empty "Only AppViewModel may create the live cleanup executor." \
  -n --glob '!Sources/DiskPulse/App/AppViewModel.swift' -e 'CleanupExecutor\s*\(' Sources
rg_must_be_empty "Unexpected removal target in cleanup executor." \
  -n -P '\bunlinkat\b(?!\(holding\.fd, name, flags\)|\(source\.fd, folder, AT_REMOVEDIR\)|\(dirFD, entry, entryFlags\))' "$CLEANUP_EXECUTOR"

rg_must_be_empty "Stray print()/debugPrint() found in Sources/. Use DiagnosticsRecorder / gated os.Logger." \
  -n -e '(^|[^A-Za-z0-9_])(print|debugPrint)\s*\(' Sources

rg_must_be_empty "Sources/DiskPulseCore must stay UI-free (no SwiftUI/AppKit imports)." \
  -n -e '^import (SwiftUI|AppKit)\b' Sources/DiskPulseCore

# ---------------------------------------------------------------------------
# Gate 4: Full Swift build & test suite
# ---------------------------------------------------------------------------
step "4/6 BloodCore and Swift tests"
./Tests/Scripts/build-blood.sh
./scripts/build-blood.sh --test
swift test --parallel

# ---------------------------------------------------------------------------
# Gate 5 & 6: Thread Sanitizer + Release bundle/screenshot smoke
# In --release mode, Gate 5 (.build/tsan-check) and Gate 6 (.build/ release)
# use disjoint scratch/build trees and run concurrently.
# ---------------------------------------------------------------------------
run_tsan_gate() {
  local tsan_scratch="$ROOT_DIR/.build/tsan-check"
  swift test --sanitize=thread --parallel --scratch-path "$tsan_scratch" --filter \
    'CoreRegressionTests|Cleanup|SettingsFuzzTests/testRapidSettingsToggleOrderingRaceFuzz|SettingsFuzzTests/testBombadilStatefulSettingsAndCoordinatorFuzz'
}

run_release_gate() {
  ./scripts/bundle-app.sh release
  codesign --verify --deep --strict ./dist/DiskPulse.app

  local shot_dir
  shot_dir="$(mktemp -d)"
  trap 'rm -rf "$shot_dir"' RETURN
  ./dist/DiskPulse.app/Contents/MacOS/DiskPulse --render-screenshots "$shot_dir"
  local shot_count
  shot_count="$(find "$shot_dir" -maxdepth 1 -name '*.png' | wc -l | tr -d ' ')"
  for shot in 09-cleanup-dark 10-cleanup-light 11-cleanup-confirmation 12-explore-cleanup; do
    [[ -s "$shot_dir/$shot.png" ]] || fail "Missing $shot.png"
  done
  if (( shot_count < 12 )); then
    fail "Expected at least 12 rendered screenshots, got $shot_count."
  fi
  echo "    Verified $shot_count rendered 2x screenshots."
}

if [[ "$MODE" == "release" ]]; then
  step "5/6 + 6/6 Thread Sanitizer & Release bundle/screenshot smoke (parallel)"
  TSAN_LOG="$(mktemp)"
  REL_LOG="$(mktemp)"
  trap 'rm -f "$TSAN_LOG" "$REL_LOG"' EXIT
  run_tsan_gate >"$TSAN_LOG" 2>&1 &
  TSAN_PID=$!
  run_release_gate >"$REL_LOG" 2>&1 &
  REL_PID=$!
  TSAN_RC=0
  REL_RC=0
  wait "$TSAN_PID" || TSAN_RC=$?
  wait "$REL_PID" || REL_RC=$?
  echo "--- [gate 5/6] Thread Sanitizer ---"
  cat "$TSAN_LOG"
  echo "--- [gate 6/6] Release bundle & screenshots ---"
  cat "$REL_LOG"
  (( TSAN_RC == 0 )) || fail "Thread Sanitizer gate failed (exit $TSAN_RC)."
  (( REL_RC == 0 )) || fail "Release bundle gate failed (exit $REL_RC)."
elif [[ "$MODE" == "default" ]]; then
  step "5/6 Thread Sanitizer (CoreRegressionTests + SettingsFuzzTests + Cleanup)"
  run_tsan_gate
  echo ""
  echo "==> [gate] 6/6 Release bundle smoke skipped (pass --release for full bundle verification)"
else
  echo ""
  echo "==> [gate] 5/6 Thread Sanitizer skipped (--fast / --pre-commit)"
  echo ""
  echo "==> [gate] 6/6 Release bundle smoke skipped (pass --release for full bundle verification)"
fi

echo ""
echo "ALL GATES PASSED ($MODE)."
