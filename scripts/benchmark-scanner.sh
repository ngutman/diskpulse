#!/bin/bash
# Opt-in, metadata-only benchmark of the default scan roots, without the app or SQLite.
# Pass a compatible revision to compare its scanner to the working tree in ABBA order.
set -euo pipefail
cd "$(dirname "$0")/.."
warmup=false
if [[ ${1:-} == --warmup ]]; then
    warmup=true
    shift
fi
if [[ $# -gt 1 ]]; then
    echo "Usage: $0 [--warmup] [base-revision]" >&2
    exit 64
fi
if [[ $# == 1 ]]; then
    base=$(git rev-parse --verify --end-of-options "$1^{commit}")
fi
source_dir="$PWD/Sources/DiskPulseCore"
driver="$PWD/scripts/benchmark-scanner.swift"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/dp-benchmark.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

compile_scanner() {
    (cd "$scratch" && swiftc -O -whole-module-optimization -swift-version 6 -target "$(uname -m)-apple-macosx14.0" \
        "$source_dir"/Models/{Protocols,StorageModels}.swift \
        "$source_dir/Classification/DefaultRulePack.swift" "$1" "$driver" -o "$2")
}

compile_scanner "$source_dir/Scanner/FastFileScanner.swift" current
if [[ $# == 1 ]]; then
    git show "$base:Sources/DiskPulseCore/Scanner/FastFileScanner.swift" > "$scratch/FastFileScanner.swift"
    compile_scanner "$scratch/FastFileScanner.swift" baseline
    order=(baseline current current baseline)
else
    order=(current)
fi
run_scan() {
    local binary="$scratch/$1" label="$2"
    # A new process per root keeps peak RSS measurements independent.
    "$binary" "$label" Data /System/Volumes/Data
    if [[ -d /nix ]]; then
        "$binary" "$label" "Nix Store" /nix
    fi
}
if [[ "$warmup" == true ]]; then
    run_scan "${order[0]}" warmup
fi
for build in "${order[@]}"; do
    run_scan "$build" "$build"
done
