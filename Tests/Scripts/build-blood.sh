#!/usr/bin/env bash
# Exercise cache invalidation without changing the real checkout or toolchain.
set -euo pipefail
cd "$(dirname "$0")/../.."
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture"/{scripts,BloodCore/{src,csrc},Sources/DiskPulseBloodC}
cp scripts/build-blood.sh "$fixture/scripts/"
cd "$fixture"
echo package > BloodCore/package.blood
echo source > BloodCore/src/core.blood
echo shim > BloodCore/csrc/shim.h
echo header > Sources/DiskPulseBloodC/diskpulse_blood.h
export BLOOD_BIN="$fixture/blood"
cat > "$BLOOD_BIN" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$1" in
  --version) echo "blood ${VERSION:-1}" ;;
  build)
    echo build >> build/libdiskpulse_blood.a
    echo header > build/diskpulse_blood.h ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$BLOOD_BIN"
unset DISKPULSE_FORCE_BLOOD_REBUILD
export VERSION=1
expect_builds() {
  ./scripts/build-blood.sh >/dev/null
  [[ "$(wc -l < BloodCore/build/libdiskpulse_blood.a)" -eq "$1" ]]
}
expect_builds 1
expect_builds 1
echo changed > BloodCore/csrc/shim.h
expect_builds 2
VERSION=2
expect_builds 3
echo changed > Sources/DiskPulseBloodC/diskpulse_blood.h
if ./scripts/build-blood.sh >/dev/null; then
  echo "Expected a header mismatch to fail" >&2
  exit 1
fi
