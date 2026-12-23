#!/bin/bash
# Extended Tart macOS Sequoia VM Benchmark Suite:
# 1. Cold-cache + Warm ABBA /System/Volumes/Data scan (fixed 4096-entry bulk buffer + depth-2 work-stealing)
# 2. C-ABI Bridge Overhead (BloodFileScanner over C-ABI vs FastFileScanner on 40k-file APFS corpus)
# 3. Persistence: Blood native bsqlite vs system libsqlite3 (10k writes + 2k upserts + 50 queries, ABBA)
# 4. Live App Idle & FSEvents Burst Endurance (DiskPulse.app Blood vs Swift: idle CPU%/RSS + 2,000-file burst)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_VM="${TART_BASE_VM:-diskpulse-bench-base}"
RUN_VM="diskpulse-ext-bench-$$"
OUT_FILE="${1:-$REPO_ROOT/Experimental/BloodCore/vm-extended-results.txt}"

STAGING=$(mktemp -d "${TMPDIR:-/tmp}/dp-vm-ext.XXXXXXXX")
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

cp "$REPO_ROOT/Experimental/BloodCore/build/blood-bench" "$STAGING/blood-bench"
cp "$REPO_ROOT/Experimental/BloodCore/build/swift-bench" "$STAGING/swift-bench"
cp "$REPO_ROOT/Experimental/BloodSqlBench/build/bsqlite-bench" "$STAGING/bsqlite-bench"
cp "$REPO_ROOT/Experimental/BloodSqlBench/build/swift-sql-bench" "$STAGING/swift-sql-bench"
cp -R "$REPO_ROOT/dist/DiskPulse.app" "$STAGING/DiskPulse.app"

cat > "$STAGING/run-ext-in-vm.sh" <<'GUEST_EOF'
#!/bin/bash
set -euo pipefail

SHARE="/Volumes/My Shared Files/bench"
WORKDIR="$HOME/dp-ext-work"
CORPUS="$WORKDIR/corpus"
OUT="$SHARE/ext-results.txt"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR" "$CORPUS"
cp "$SHARE/blood-bench" "$WORKDIR/blood-bench"
cp "$SHARE/swift-bench" "$WORKDIR/swift-bench"
cp "$SHARE/bsqlite-bench" "$WORKDIR/bsqlite-bench"
cp "$SHARE/swift-sql-bench" "$WORKDIR/swift-sql-bench"
cp -R "$SHARE/DiskPulse.app" "$WORKDIR/DiskPulse.app"
chmod +x "$WORKDIR/blood-bench" "$WORKDIR/swift-bench" "$WORKDIR/bsqlite-bench" "$WORKDIR/swift-sql-bench"
APP_BIN="$WORKDIR/DiskPulse.app/Contents/MacOS/DiskPulse"

{
    echo "=== 1. Real /System/Volumes/Data Scan (Cold First Pass + Warm ABBA, Fixed Buffer + Depth-2 Work-Stealing) ==="
    # First scan right after fresh VM boot = Cold page cache!
    "$WORKDIR/blood-bench" scan blood-cold-first /System/Volumes/Data
    "$WORKDIR/swift-bench" scan swift-warmup /System/Volumes/Data
    "$WORKDIR/blood-bench" scan blood-warm-1a /System/Volumes/Data
    "$WORKDIR/swift-bench" scan swift-warm-1a /System/Volumes/Data
    "$WORKDIR/swift-bench" scan swift-warm-1b /System/Volumes/Data
    "$WORKDIR/blood-bench" scan blood-warm-1b /System/Volumes/Data
    echo ""
} > "$OUT"

# Generate 40k synthetic APFS corpus for C-ABI bridge overhead benchmark
python3 - "$CORPUS" <<'PY_EOF'
import os, sys
root = sys.argv[1]
payload_small = b"D" * 4096
payload_med = b"P" * 16384
for top in range(32):
    top_dir = os.path.join(root, f"area_{top:02d}")
    os.makedirs(top_dir, exist_ok=True)
    for sub in range(25):
        sub_dir = os.path.join(top_dir, f"pkg_{sub:02d}", "src")
        os.makedirs(sub_dir, exist_ok=True)
        for f in range(50):
            with open(os.path.join(sub_dir, f"file_{f:03d}.dat"), "wb") as fh:
                fh.write(payload_med if (f % 10 == 0) else payload_small)
hl_dir = os.path.join(root, "hardlinks")
os.makedirs(hl_dir, exist_ok=True)
for i in range(200):
    os.link(os.path.join(root, f"area_{i % 32:02d}", "pkg_00", "src", "file_000.dat"),
            os.path.join(hl_dir, f"link_{i:03d}.dat"))
PY_EOF

{
    echo "=== 2. C-ABI Bridge Overhead (BloodFileScanner over C-ABI vs FastFileScanner, 40,200 files) ==="
    "$APP_BIN" --bench-cabi "$CORPUS"
    echo ""

    echo "=== 3. Persistence Benchmark: Blood bsqlite vs System libsqlite3 (10k writes + 2k upserts + 50 queries, ABBA) ==="
    for round in 1 2; do
        rm -f "$WORKDIR/sql-s${round}a.db" "$WORKDIR/sql-b${round}a.db" "$WORKDIR/sql-b${round}b.db" "$WORKDIR/sql-s${round}b.db"
        "$WORKDIR/swift-sql-bench" "$WORKDIR/sql-s${round}a.db"
        "$WORKDIR/bsqlite-bench" "$WORKDIR/sql-b${round}a.db"
        "$WORKDIR/bsqlite-bench" "$WORKDIR/sql-b${round}b.db"
        "$WORKDIR/swift-sql-bench" "$WORKDIR/sql-s${round}b.db"
    done
    echo ""

    echo "=== 4. Live App Idle & FSEvents 2,000-File Burst Endurance (Blood vs Swift) ==="
} >> "$OUT"

measure_live_app() {
    local flag="$1"
    local tag="$2"
    rm -rf "$HOME/Library/Application Support/DiskPulse" "$HOME/Downloads/dp-burst"
    mkdir -p "$HOME/Downloads/dp-burst"

    "$APP_BIN" $flag >/tmp/dp-endure-$tag.log 2>&1 &
    local pid=$!
    # Wait 12s for initial scan to settle into idle
    sleep 12
    local idle_sample
    idle_sample=$(ps -p "$pid" -o pcpu,rss | tail -n 1 | awk '{printf "idle_cpu=%s%% idle_rss=%.1fMiB", $1, $2/1024.0}')

    # Wait 10s more to confirm settled idle CPU
    sleep 10
    local settled_sample
    settled_sample=$(ps -p "$pid" -o pcpu,rss | tail -n 1 | awk '{printf "settled_cpu=%s%% settled_rss=%.1fMiB", $1, $2/1024.0}')

    # Trigger 2,000-file burst in ~/Downloads/dp-burst
    python3 - "$HOME/Downloads/dp-burst" <<'BURST_PY'
import os, sys
d = sys.argv[1]
for i in range(2000):
    with open(os.path.join(d, f"b_{i:04d}.tmp"), "wb") as f:
        f.write(b"Z" * 4096)
BURST_PY
    sleep 5
    local burst_sample
    burst_sample=$(ps -p "$pid" -o pcpu,rss | tail -n 1 | awk '{printf "post_burst_cpu=%s%% post_burst_rss=%.1fMiB", $1, $2/1024.0}')

    kill -TERM "$pid" 2>/dev/null || true
    sleep 2
    kill -9 "$pid" 2>/dev/null || true
    rm -rf "$HOME/Downloads/dp-burst"
    echo "live-$tag $idle_sample $settled_sample $burst_sample" >> "$OUT"
}

measure_live_app "" "blood"
measure_live_app "--engine=swift" "swift"

rm -rf "$WORKDIR"
echo "VM_EXT_DONE"
GUEST_EOF
chmod +x "$STAGING/run-ext-in-vm.sh"

echo "==> Cloning $BASE_VM -> $RUN_VM (4 vCPU, 8 GiB RAM)..."
tart clone "$BASE_VM" "$RUN_VM"
tart set "$RUN_VM" --cpu 4 --memory 8192

echo "==> Booting ephemeral macOS Sequoia VM..."
tart run "$RUN_VM" --no-graphics --dir="bench:$STAGING" >/dev/null 2>&1 &
VM_PID=$!

VM_IP=""
for _ in $(seq 1 60); do
    VM_IP=$(tart ip "$RUN_VM" 2>/dev/null || true)
    [[ -n "$VM_IP" ]] && break
    sleep 2
done
[[ -n "$VM_IP" ]] || { echo "Timed out waiting for VM IP" >&2; exit 1; }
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
    ssh_run "echo SSH_READY" >/dev/null 2>&1 && break
    sleep 2
done

echo "==> Running extended VM benchmark suite..."
ssh_run "bash '/Volumes/My Shared Files/bench/run-ext-in-vm.sh'"

cp "$STAGING/ext-results.txt" "$OUT_FILE"
cat "$OUT_FILE"
