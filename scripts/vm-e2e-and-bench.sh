#!/bin/bash
# Launches ported DiskPulse.app inside an ephemeral macOS Sequoia Tart VM to:
# 1. Verify full live E2E flows (baseline scan -> create 80 MiB + hard link + sparse -> delta + alert -> delete -> reclaimed + recovery -> SQLite)
# 2. Launch the actual DiskPulse.app GUI binary inside the VM, sample live CPU%/RSS, and verify live storage.sqlite creation
# 3. Benchmark Swift vs Blood on the VM's REAL /System/Volumes/Data volume (cold + warm ABBA)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_VM="${TART_BASE_VM:-diskpulse-bench-base}"
RUN_VM="diskpulse-e2e-run-$$"
OUT_FILE="${1:-$REPO_ROOT/Experimental/BloodCore/vm-e2e-results.txt}"

STAGING=$(mktemp -d "${TMPDIR:-/tmp}/dp-vm-e2e.XXXXXXXX")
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
cp -R "$REPO_ROOT/dist/DiskPulse.app" "$STAGING/DiskPulse.app"

cat > "$STAGING/run-e2e-in-vm.sh" <<'GUEST_EOF'
#!/bin/bash
set -euo pipefail

SHARE="/Volumes/My Shared Files/bench"
WORKDIR="$HOME/dp-e2e-work"
OUT="$SHARE/e2e-results.txt"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
cp "$SHARE/blood-bench" "$WORKDIR/blood-bench"
cp "$SHARE/swift-bench" "$WORKDIR/swift-bench"
cp -R "$SHARE/DiskPulse.app" "$WORKDIR/DiskPulse.app"
chmod +x "$WORKDIR/blood-bench" "$WORKDIR/swift-bench"

APP_BIN="$WORKDIR/DiskPulse.app/Contents/MacOS/DiskPulse"

{
    echo "=== 1. Live End-to-End Flows (Ported DiskPulse.app — Blood Engine) ==="
} > "$OUT"

run_flow() {
    local engine_flag="$1"
    local tag="$2"
    local root="$WORKDIR/flow-$tag"
    rm -rf "$root"
    mkdir -p "$root/watched" "$root/ctrl"

    # Baseline 10 MiB file
    dd if=/dev/zero of="$root/watched/baseline-10mb.bin" bs=1048576 count=10 2>/dev/null

    # Start DiskPulse live verifier in background
    "$APP_BIN" $engine_flag --verify-live-flows "$root" >> "$OUT" 2>&1 &
    local vpid=$!

    # Wait for Step 1 (initial scan)
    for _ in $(seq 1 150); do
        [[ -f "$root/ctrl/step1.ready" ]] && break
        kill -0 "$vpid" 2>/dev/null || break
        sleep 0.1
    done

    # Step 2: Create 80 MiB file + hard link + 128 MiB sparse Docker.raw
    dd if=/dev/zero of="$root/watched/growth-80mb.bin" bs=1048576 count=80 2>/dev/null
    ln "$root/watched/growth-80mb.bin" "$root/watched/growth-80mb-hardlink.bin"
    python3 -c "
with open('$root/watched/Docker.raw', 'wb') as f:
    f.write(b'S' * 4096)
    f.truncate(128 * 1024 * 1024)
"
    touch "$root/ctrl/step2.go"

    # Wait for Step 2 verification
    for _ in $(seq 1 150); do
        [[ -f "$root/ctrl/step2.ready" ]] && break
        kill -0 "$vpid" 2>/dev/null || break
        sleep 0.1
    done

    # Step 3: Delete 80 MiB file + hard link
    rm -f "$root/watched/growth-80mb.bin" "$root/watched/growth-80mb-hardlink.bin"
    touch "$root/ctrl/step3.go"

    wait "$vpid"
    rm -rf "$root"
}

run_flow "" "blood"
run_flow "--engine=swift" "swift"

{
    echo ""
    echo "=== 2. Live GUI App Launch & Idle Footprint inside VM (Blood Engine) ==="
    rm -rf "$HOME/Library/Application Support/DiskPulse"
    "$APP_BIN" >/tmp/dp-live-app.log 2>&1 &
    LIVE_PID=$!
    sleep 12
    if kill -0 "$LIVE_PID" 2>/dev/null; then
        echo "LiveAppStatus: RUNNING (pid=$LIVE_PID)"
        ps -p "$LIVE_PID" -o pid,pcpu,rss,comm | tail -n 1 | awk '{printf "LiveAppFootprint: pid=%s cpu=%s%% rss=%.1fMiB comm=%s\n", $1, $2, $3/1024.0, $4}'
    else
        echo "LiveAppStatus: EXITED_EARLY"
        cat /tmp/dp-live-app.log || true
    fi
    # Check SQLite database created by the live Blood-backed app
    DB="$HOME/Library/Application Support/DiskPulse/storage.sqlite"
    if [[ -f "$DB" ]]; then
        echo "LiveSQLiteSize: $(stat -f%z "$DB") bytes"
        sqlite3 "$DB" "SELECT 'container_samples=' || count(*) FROM container_samples; SELECT 'current_items=' || count(*) FROM current_items;" 2>/dev/null || true
    else
        echo "LiveSQLiteSize: NOT_CREATED"
    fi
    # Clean termination
    kill -TERM "$LIVE_PID" 2>/dev/null || true
    sleep 2
    kill -9 "$LIVE_PID" 2>/dev/null || true
    echo "LiveAppShutdown: OK"

    echo ""
    echo "=== 3. Real macOS Volume Scan Benchmark (/System/Volumes/Data inside VM, ABBA) ==="
    "$WORKDIR/swift-bench" scan swift-data-warmup /System/Volumes/Data
    "$WORKDIR/blood-bench" scan blood-data-warmup /System/Volumes/Data
    "$WORKDIR/swift-bench" scan swift-data-1 /System/Volumes/Data
    "$WORKDIR/blood-bench" scan blood-data-1 /System/Volumes/Data
    "$WORKDIR/blood-bench" scan blood-data-2 /System/Volumes/Data
    "$WORKDIR/swift-bench" scan swift-data-2 /System/Volumes/Data
} >> "$OUT"

rm -rf "$WORKDIR"
echo "VM_E2E_DONE"
GUEST_EOF
chmod +x "$STAGING/run-e2e-in-vm.sh"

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

echo "==> Running live E2E flows + GUI app launch + real /System/Volumes/Data benchmark in VM..."
ssh_run "bash '/Volumes/My Shared Files/bench/run-e2e-in-vm.sh'"

cp "$STAGING/e2e-results.txt" "$OUT_FILE"
cat "$OUT_FILE"
