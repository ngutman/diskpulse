#!/bin/bash
# Metadata-only Blood scanner benchmark on the default scan roots.
set -euo pipefail
cd "$(dirname "$0")/.."

BLOOD_BIN="${BLOOD_BIN:-$HOME/.blood/bin/blood}"
(cd BloodCore && mkdir -p build && "$BLOOD_BIN" build diskpulse_blood.bench.main --release -o build/blood-bench)

./BloodCore/build/blood-bench scan data /System/Volumes/Data
if [[ -d /nix ]]; then
    ./BloodCore/build/blood-bench scan nix /nix
fi
