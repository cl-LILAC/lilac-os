#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE_RAW="${1:-$REPO_DIR/image/minimal/mkosi.output/lilac-init-minimal.raw}"
CL_INIT_BIN="${CL_INIT_BIN:-$REPO_DIR/../lilac-init/build/cl-init}"
TIMEOUT_SECS="${LILAC_BOOT_TIMEOUT:-45}"

if [[ ! -x "$CL_INIT_BIN" ]]; then
  echo "error: cl-init binary missing: $CL_INIT_BIN (run make -C ../lilac-init build-image)" >&2
  exit 1
fi
if [[ ! -f "$IMAGE_RAW" ]]; then
  echo "error: image missing: $IMAGE_RAW (run make -C $REPO_DIR image-minimal)" >&2
  exit 1
fi

TMPDIR="$(mktemp -d)"
CTL_SOCK="$TMPDIR/ctl.sock"
SERIAL_LOG="$TMPDIR/serial.log"
DISK_COPY="$TMPDIR/disk.raw"
QEMU_PID=""

cleanup() {
  if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill -9 "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

# Copy image (reflink if supported) so smoke tests never mutate the built artifact
cp --reflink=auto "$IMAGE_RAW" "$DISK_COPY"

OVMF_CODE=""
for candidate in \
  /usr/share/edk2/x64/OVMF_CODE.4m.fd \
  /usr/share/edk2/x64/OVMF_CODE.fd \
  /usr/share/OVMF/OVMF_CODE_4M.fd \
  /usr/share/OVMF/OVMF_CODE.fd; do
  if [[ -f "$candidate" ]]; then
    OVMF_CODE="$candidate"
    break
  fi
done
if [[ -z "$OVMF_CODE" ]]; then
  echo "error: OVMF UEFI firmware not found" >&2
  exit 1
fi

KVM_ARGS=()
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
  KVM_ARGS=(-enable-kvm -cpu host)
fi

RAM_MB="${LILAC_VM_RAM:-512}"
echo "[smoke] Booting QEMU minimal image (ram=${RAM_MB}M timeout=${TIMEOUT_SECS}s)..."
qemu-system-x86_64 \
  "${KVM_ARGS[@]}" \
  -machine q35 \
  -m "${RAM_MB}M" \
  -smp 2 \
  -nographic \
  -no-reboot \
  -nic user,model=virtio-net-pci \
  -drive "if=pflash,format=raw,readonly=on,file=$OVMF_CODE" \
  -drive "if=virtio,format=raw,file=$DISK_COPY" \
  -serial "file:$SERIAL_LOG" \
  -serial "unix:${CTL_SOCK},server=on,wait=off" \
  >/dev/null 2>&1 &
QEMU_PID=$!

# 1. Wait for PID 1 readiness banner on ttyS0
READY=0
for _ in $(seq 1 $((TIMEOUT_SECS * 5))); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    echo "[smoke] FAIL: QEMU exited prematurely. Serial log:" >&2
    cat "$SERIAL_LOG" >&2 || true
    exit 1
  fi
  if grep -q "LILAC cl-init PID 1 ready" "$SERIAL_LOG" 2>/dev/null && [[ -S "$CTL_SOCK" ]]; then
    READY=1
    break
  fi
  sleep 0.2
done

if [[ "$READY" -ne 1 ]]; then
  echo "[smoke] FAIL: Timed out waiting for PID 1 ready banner. Serial log:" >&2
  cat "$SERIAL_LOG" >&2 || true
  exit 1
fi
echo "[smoke] PASS: PID 1 ready banner observed on ttyS0"

# 2. Ping over ttyS1 serial control bridge
PING_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" ping)"
echo "[smoke] ping -> $PING_OUT"
grep -q ":PID 1" <<<"$PING_OUT"
grep -q ":PID1-P T" <<<"$PING_OUT"
grep -q ":CGROUP2-P T" <<<"$PING_OUT"
grep -q ":UEVENT-P T" <<<"$PING_OUT"
echo "[smoke] PASS: PID 1 verified over ttyS1 control socket (cgroup2 + netlink uevent active)"

# 3. Verify :HEARTBEAT is running with live non-zero byte-0 cgroup2 memory/pids telemetry,
#    and :READINESS-PROVIDER (:notify-fd) + :UNPRIV-WORKER (nobody) came up cleanly
LIST_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" list)"
echo "[smoke] list -> $LIST_OUT"
grep -q ":NAME :HEARTBEAT" <<<"$LIST_OUT"
grep -q ":STATE :RUNNING" <<<"$LIST_OUT"
grep -q ":MEMORY-BYTES [1-9]" <<<"$LIST_OUT"
grep -q ":PIDS [1-9]" <<<"$LIST_OUT"
echo "[smoke] PASS: :HEARTBEAT running with live pre-exec non-zero cgroup2 memory telemetry"

UNPRIV_OK=0
for _ in $(seq 1 30); do
  LOGS_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 50 :subsystem :unpriv-worker))')"
  if grep -q "user=nobody cwd=/tmp" <<<"$LOGS_OUT"; then
    UNPRIV_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$UNPRIV_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: expected :UNPRIV-WORKER to run as nobody in /tmp after :READINESS-PROVIDER" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" list >&2 || true
  exit 1
fi
echo "[smoke] PASS: :READINESS-PROVIDER (:notify-fd) gated :UNPRIV-WORKER (user=nobody cwd=/tmp)"

# 4. Trigger :CRASH-DEMO, verify pending fault, resolve via :DISABLE-SERVICE
"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :start-service :args (:name :crash-demo))' >/dev/null
FAULT_ID=""
for _ in $(seq 1 30); do
  FAULTS_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" faults)"
  if grep -q ":SERVICE :CRASH-DEMO" <<<"$FAULTS_OUT"; then
    FAULT_ID="$(sed -n 's/.*:ID \([0-9][0-9]*\).*/\1/p' <<<"$FAULTS_OUT" | head -n1)"
    break
  fi
  sleep 0.2
done
if [[ -z "$FAULT_ID" ]]; then
  echo "[smoke] FAIL: expected pending fault for :CRASH-DEMO" >&2
  exit 1
fi
echo "[smoke] PASS: :CRASH-DEMO entered pending fault id=$FAULT_ID"

RESOLVE_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" "(:op :invoke-restart :args (:fault-id $FAULT_ID :restart :disable-service))")"
grep -q ":STATE :DISABLED" <<<"$RESOLVE_OUT"
echo "[smoke] PASS: resolved fault $FAULT_ID via :DISABLE-SERVICE"

# 4b. Pillar 2: Activate broken trial generation gen-bad -> prove autonomous rollback to gen-good
"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :activate-generation :args (:slot :demo-app :id "gen-bad" :trial t :max-trial-failures 2))' >/dev/null
ROLLBACK_OK=0
for _ in $(seq 1 40); do
  GENS_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :list-generations :args (:slot :demo-app))' | tr '\n' ' ')"
  SVC_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :gen-demo))' | tr '\n' ' ')"
  if grep -q ':ID "gen-bad".*:STATUS :UNHEALTHY' <<<"$GENS_OUT" && \
     grep -q ':STATE :RUNNING' <<<"$SVC_OUT" && \
     grep -q ':ACTIVE-GENERATION "gen-good"' <<<"$SVC_OUT"; then
    ROLLBACK_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$ROLLBACK_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: expected autonomous rollback from gen-bad to gen-good" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" generations >&2 || true
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :gen-demo))' >&2 || true
  exit 1
fi
echo "[smoke] PASS: Pillar 2 autonomous rollback recovered :GEN-DEMO from gen-bad -> gen-good"

# 4c. Phase 3: Verify holistic structured logger (:LILAC-LOGD) ingested /dev/kmsg + generation rollback
#     + app log submissions, and survives a clean restart without losing persisted logs
LOGD_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :lilac-logd))' | tr '\n' ' ')"
grep -q ':STATE :RUNNING' <<<"$LOGD_SVC"
grep -q ':READY-P T' <<<"$LOGD_SVC"
echo "[smoke] PASS: :LILAC-LOGD running and signaled ready via :notify-fd"

"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :start-service :args (:name :logd-probe))' >/dev/null
LOGD_PROBE_OK=0
for _ in $(seq 1 40); do
  PROBE_LOGS="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 50 :subsystem :logd-probe))' | tr '\n' ' ')"
  if grep -q 'KMSG=.*:SOURCE :KERNEL' <<<"$PROBE_LOGS" && \
     grep -q 'GENLOG=.*:SOURCE :GENERATION' <<<"$PROBE_LOGS" && \
     grep -q 'STATS=.*:SEGMENTS [1-9]' <<<"$PROBE_LOGS"; then
    LOGD_PROBE_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$LOGD_PROBE_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: :LOGD-PROBE did not observe kernel/generation/persisted logs in lilac-logd" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 50 :subsystem :logd-probe))' >&2 || true
  exit 1
fi
echo "[smoke] PASS: :LILAC-LOGD ingested /dev/kmsg + generation rollback + app logs into /var/log/lilac"

# Restart :LILAC-LOGD cleanly and ensure PID 1 keeps supervising it
"$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :restart-service :args (:name :lilac-logd))' >/dev/null
LOGD_RESTART_OK=0
for _ in $(seq 1 30); do
  LOGD_AFTER="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :lilac-logd))' | tr '\n' ' ')"
  if grep -q ':STATE :RUNNING' <<<"$LOGD_AFTER" && grep -q ':READY-P T' <<<"$LOGD_AFTER"; then
    LOGD_RESTART_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$LOGD_RESTART_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: :LILAC-LOGD did not come back ready after restart" >&2
  exit 1
fi
echo "[smoke] PASS: :LILAC-LOGD restarted cleanly while PID 1 stayed unaffected"

# 4c. Verify consolidated :LILAC-HOSTD + live DHCP + lilac-ctl composite CLI
HOSTD_OK=0
for _ in $(seq 1 100); do
  HOSTD_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :lilac-hostd))' | tr '\n' ' ')"
  if grep -q ':STATE :RUNNING' <<<"$HOSTD_SVC" && grep -q ':READY-P T' <<<"$HOSTD_SVC"; then
    HOSTD_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$HOSTD_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: :LILAC-HOSTD did not reach :RUNNING + :READY-P T!" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :lilac-hostd))' >&2 || true
  exit 1
fi
echo "[smoke] PASS: :LILAC-HOSTD running and signaled ready via :notify-fd"

CTL_OK=0
for attempt in $(seq 1 12); do
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :start-service :args (:name :ctl-probe))' >/dev/null 2>&1 || true
  for _ in $(seq 1 25); do
    CTL_LOGS="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :ctl-probe))' | tr '\n' ' ')"
    if grep -q 'CTL_STATUS=' <<<"$CTL_LOGS" \
       && grep -q '10\.0\.2\.15' <<<"$CTL_LOGS" \
       && grep -q '10\.0\.2\.2' <<<"$CTL_LOGS" \
       && grep -q '10\.0\.2\.3' <<<"$CTL_LOGS" \
       && grep -q 'CTL_PROV=' <<<"$CTL_LOGS"; then
      CTL_OK=1
      break
    fi
    CTL_SVC="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :inspect-object :args (:kind :service :name :ctl-probe))' | tr '\n' ' ')"
    if grep -q ':STATE :STOPPED' <<<"$CTL_SVC"; then
      break
    fi
    sleep 0.2
  done
  if [[ "$CTL_OK" -eq 1 ]]; then
    break
  fi
  sleep 1
done
if [[ "$CTL_OK" -ne 1 ]]; then
  echo "[smoke] FAIL: :CTL-PROBE did not observe live DHCP (10.0.2.15 / gw 10.0.2.2 / dns 10.0.2.3) via lilac-ctl!" >&2
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :ctl-probe))' >&2 || true
  "$CL_INIT_BIN" --ctl "$CTL_SOCK" '(:op :recent-logs :args (:limit 40 :subsystem :lilac-hostd))' >&2 || true
  exit 1
fi
echo "[smoke] PASS: lilac-ctl + lilac-hostd verified live QEMU DHCP (10.0.2.15/24, gw 10.0.2.2, dns 10.0.2.3)"

# 5. Clean poweroff via serial control bridge -> verify QEMU exits cleanly without kernel panic
PWR_OUT="$("$CL_INIT_BIN" --ctl "$CTL_SOCK" poweroff)"
echo "[smoke] poweroff -> $PWR_OUT"
grep -q ":ACTION :POWEROFF" <<<"$PWR_OUT"

EXITED=0
for _ in $(seq 1 50); do
  if ! kill -0 "$QEMU_PID" 2>/dev/null; then
    EXITED=1
    break
  fi
  sleep 0.2
done

if [[ "$EXITED" -ne 1 ]]; then
  echo "[smoke] FAIL: QEMU did not power off cleanly within 10s" >&2
  cat "$SERIAL_LOG" >&2 || true
  exit 1
fi

wait "$QEMU_PID"
QEMU_PID=""

if grep -qi "Kernel panic" "$SERIAL_LOG"; then
  echo "[smoke] FAIL: Kernel panic detected in serial log!" >&2
  cat "$SERIAL_LOG" >&2
  exit 1
fi

echo "[smoke] PASS: Clean PID 1 poweroff with zero kernel panics!"
echo "--- ttyS0 boot log (tail) ---"
tail -n 25 "$SERIAL_LOG"
