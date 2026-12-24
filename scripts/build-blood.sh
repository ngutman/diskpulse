#!/usr/bin/env bash
set -euo pipefail

BLOOD_BIN="${BLOOD_BIN:-$(command -v blood || echo "$HOME/.blood/bin/blood")}"
cd "$(dirname "$0")/../BloodCore"
if [[ ! -x "$BLOOD_BIN" ]]; then
  echo "Blood compiler not found. See Build from Source in README.md." >&2
  exit 1
fi

# Resolve the package pin from inside BloodCore, including on older launchers.
compiler="$("$BLOOD_BIN" --version)"
echo "$compiler"
if [[ "${1:-}" == "--test" ]]; then
  "$BLOOD_BIN" check
  "$BLOOD_BIN" test
fi

lib=build/libdiskpulse_blood.a
header=build/diskpulse_blood.h
stamp=build/inputs.sha256
inputs="$({
  echo "$compiler"
  find src csrc -type f -print0 | xargs -0 shasum -a 256 | LC_ALL=C sort
  shasum -a 256 package.blood ../scripts/build-blood.sh
} | shasum -a 256)"

if [[ "${DISKPULSE_FORCE_BLOOD_REBUILD:-0}" == 1 || ! -s "$lib" || ! -s "$header" || ! -f "$stamp" || "$(<"$stamp")" != "$inputs" ]]; then
  mkdir -p build
  "$BLOOD_BIN" build diskpulse_blood --release --emit staticlib --emit-header "$header" -o "$lib"
  echo "$inputs" > "$stamp"
fi

# Swift imports the checked-in header, so an ABI change needs an explicit review.
diff -u ../Sources/DiskPulseBloodC/diskpulse_blood.h "$header"
