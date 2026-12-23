#!/bin/bash
# Reproducible Swift vs Blood benchmark suite on an ephemeral Apple Silicon macOS Tart VM.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_VM="${TART_BASE_VM:-diskpulse-bench-base}"
RUN_VM="diskpulse-bench-run-$$"
CPUS="${VM_CPUS:-4}"
MEM_MB="${VM_MEM_MB:-8192}"
OUT_FILE="${1:-$REPO_ROOT/Experimental/BloodCore/vm-benchmark-results.txt}"

BLOOD_BENCH="$REPO_ROOT/Experimental/BloodCore/build/blood-bench"
SWIFT_BENCH="$REPO_ROOT/Experimental/BloodCore/build/swift-bench"
APP_BUNDLE="$REPO_ROOT/dist/DiskPulse.app"

if [[ ! -x "$BLOOD_BENCH" || ! -x "$SWIFT_BENCH" || ! -d "$APP_BUNDLE" ]]; then
    echo "Missing build artifacts. Build blood-bench, swift-bench, and dist/DiskPulse.app first." >&2
    exit 1
fi

STAGING=$(mktemp -d "${TMPDIR:-/tmp}/dp-vm-stage.XXXXXXXX")
VM_PID=""
cleanup() {
    if [[ -n "$VM_PID" ]]; then
        tart stop "$RUN_VM" >/dev/null 2>&1 || true
        wait "$VM_PID" >/dev/null 2>&1 || true
    fi
    tart delete "$RUN_VM" >/dev/null 2>&1 || true
    rm -rf "$STAGING"
}
trap cleanup EXIT

cp "$BLOOD_BENCH" "$STAGING/blood-bench"
cp "$SWIFT_BENCH" "$STAGING/swift-bench"
cp -R "$APP_BUNDLE" "$STAGING/DiskPulse.app"

cat > "$STAGING/run-inside-vm.sh" <<'GUEST_EOF'
#!/bin/bash
set -euo pipefail

SHARE="/Volumes/My Shared Files/bench"
WORKDIR="$HOME/dp-bench-work"
CORPUS="$WORKDIR/corpus"
OUT="$SHARE/results.txt"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR" "$CORPUS"
cp "$SHARE/blood-bench" "$WORKDIR/blood-bench"
cp "$SHARE/swift-bench" "$WORKDIR/swift-bench"
chmod +x "$WORKDIR/blood-bench" "$WORKDIR/swift-bench"

{
    echo "=== VM Environment ==="
    sw_vers
    echo "Arch: $(uname -m)"
    echo "CPUs: $(sysctl -n hw.ncpu)"
    echo "MemoryBytes: $(sysctl -n hw.memsize)"
    echo "BinarySizes:"
    ls -lh "$WORKDIR/blood-bench" "$WORKDIR/swift-bench"
    echo ""
} > "$OUT"

echo "==> Generating deterministic synthetic APFS corpus (40,000 files, hard links, sparse files, chmod 000)..."
python3 - "$CORPUS" <<'PY_EOF'
import os, sys

root = sys.argv[1]
payload_small = b"D" * 4096
payload_med = b"P" * 16384

# 32 top-level directories x 25 subdirs x 50 files = 40,000 regular files
for top in range(32):
    top_dir = os.path.join(root, f"area_{top:02d}")
    os.makedirs(top_dir, exist_ok=True)
    for sub in range(25):
        sub_dir = os.path.join(top_dir, f"pkg_{sub:02d}", "src")
        os.makedirs(sub_dir, exist_ok=True)
        for f in range(50):
            p = os.path.join(sub_dir, f"file_{f:03d}.dat")
            with open(p, "wb") as fh:
                fh.write(payload_med if (f % 10 == 0) else payload_small)

# Add 200 hard links across distinct top-level directories
hl_dir = os.path.join(root, "hardlinks")
os.makedirs(hl_dir, exist_ok=True)
for i in range(200):
    src = os.path.join(root, f"area_{i % 32:02d}", "pkg_00", "src", "file_000.dat")
    os.link(src, os.path.join(hl_dir, f"link_{i:03d}.dat"))

# Add 4 sparse files (128 MiB logical, 4 KiB allocated)
sparse_dir = os.path.join(root, "sparse")
os.makedirs(sparse_dir, exist_ok=True)
for i in range(4):
    sp = os.path.join(sparse_dir, f"disk_{i}.raw")
    with open(sp, "wb") as fh:
        fh.write(b"S" * 4096)
        fh.truncate(128 * 1024 * 1024)

# Add 2 permission-limited directories
for i in range(2):
    restricted = os.path.join(root, f"restricted_{i}")
    os.makedirs(restricted, exist_ok=True)
    with open(os.path.join(restricted, "secret.dat"), "wb") as fh:
        fh.write(b"X" * 4096)
    os.chmod(restricted, 0o000)

print("Corpus generated successfully.")
PY_EOF

{
    echo "=== 1. Parallel APFS Scanner Benchmark (40,204 files, ABBA x2) ==="
    "$WORKDIR/swift-bench" scan swift-warmup "$CORPUS"
    "$WORKDIR/blood-bench" scan blood-warmup "$CORPUS"
    for round in 1 2; do
        "$WORKDIR/swift-bench" scan "swift-r${round}a" "$CORPUS"
        "$WORKDIR/blood-bench" scan "blood-r${round}a" "$CORPUS"
        "$WORKDIR/blood-bench" scan "blood-r${round}b" "$CORPUS"
        "$WORKDIR/swift-bench" scan "swift-r${round}b" "$CORPUS"
    done
    echo ""

    echo "=== 2. Rule Engine Benchmark (100,000 classifications, ABBA x2) ==="
    for round in 1 2; do
        "$WORKDIR/swift-bench" rules
        "$WORKDIR/blood-bench" rules
        "$WORKDIR/blood-bench" rules
        "$WORKDIR/swift-bench" rules
    done
    echo ""

    echo "=== 3. Delta Engine Benchmark (50 x 2,000 items, ABBA x2) ==="
    for round in 1 2; do
        "$WORKDIR/swift-bench" deltas
        "$WORKDIR/blood-bench" deltas
        "$WORKDIR/blood-bench" deltas
        "$WORKDIR/swift-bench" deltas
    done
    echo ""

    echo "=== 4. Bundled App Verification inside VM ==="
    cp -R "$SHARE/DiskPulse.app" "$WORKDIR/DiskPulse.app"
    "$WORKDIR/DiskPulse.app/Contents/MacOS/DiskPulse" --engine-info
    "$WORKDIR/DiskPulse.app/Contents/MacOS/DiskPulse" --engine=swift --engine-info
    "$WORKDIR/DiskPulse.app/Contents/MacOS/DiskPulse" --render-screenshots "$WORKDIR/screens"
    echo "RenderedScreenshots: $(ls -1 "$WORKDIR/screens"/*.png | wc -l | tr -d ' ')"
} >> "$OUT"

# Restore permissions so cleanup succeeds cleanly
chmod 755 "$CORPUS"/restricted_* 2>/dev/null || true
rm -rf "$WORKDIR"
echo "VM_BENCHMARK_DONE"
GUEST_EOF
chmod +x "$STAGING/run-inside-vm.sh"

echo "==> Cloning $BASE_VM -> $RUN_VM (${CPUS} vCPU, ${MEM_MB} MiB RAM)..."
tart clone "$BASE_VM" "$RUN_VM"
tart set "$RUN_VM" --cpu "$CPUS" --memory "$MEM_MB"

echo "==> Booting ephemeral macOS VM..."
tart run "$RUN_VM" --no-graphics --dir="bench:$STAGING" >/dev/null 2>&1 &
VM_PID=$!

echo "==> Waiting for VM IP..."
VM_IP=""
for _ in $(seq 1 60); do
    VM_IP=$(tart ip "$RUN_VM" 2>/dev/null || true)
    if [[ -n "$VM_IP" ]]; then
        break
    fi
    sleep 2
done
if [[ -z "$VM_IP" ]]; then
    echo "Timed out waiting for VM IP" >&2
    exit 1
fi
echo "==> VM IP: $VM_IP — waiting for SSH..."

ssh_run() {
    local cmd="$1"
    expect -c "
        set timeout 600
        log_user 1
        spawn ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 admin@$VM_IP {$cmd}
        expect {
            \"*assword:*\" { send \"admin\r\"; exp_continue }
            eof
        }
        catch wait result
        exit [lindex \$result 3]
    "
}

for _ in $(seq 1 30); do
    if ssh_run "echo SSH_READY" >/dev/null 2>&1; then
        break
    fi
    sleep 2
done

echo "==> Running benchmark suite inside macOS Sequoia VM..."
ssh_run "bash '/Volumes/My Shared Files/bench/run-inside-vm.sh'"

cp "$STAGING/results.txt" "$OUT_FILE"
echo "==> Saved VM benchmark results to $OUT_FILE"
cat "$OUT_FILE"
