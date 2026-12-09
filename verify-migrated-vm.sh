#!/bin/bash
# ==============================================================================
# verify-migrated-vm.sh
# Standardized pre-cutover, isolated testboot, and post-cutover verification
# for Ganeti -> Proxmox VE migrated VMs.
#
# Modes:
#   --mode before    Capture guest baseline (SSH if available + L2/L3/L4 probe),
#                    audit systemd predictable NIC naming (ens* trap), save to
#                    remote/migrations/<short>/guest-before.txt
#   --mode testboot  Verify isolated PVE testboot via qm status, ttyS0 serial,
#                    and VGA text buffer (0xb8000), save to testboot-verify.txt
#   --mode after     Verify live guest reachability, ARP MAC match, TCP ports vs
#                    baseline, PVE running state, ZFS ratio, pvesr OK, and
#                    Ganeti ADMIN_down, save to guest-after.txt
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KSSH="${SSH_CMD:-${KSSH:-$(command -v ssh)}}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
GANETI_MASTER="${GANETI_MASTER:-gnt-master}"
PVE_API_NODE="${PVE_API_NODE:-pve1}"
VLAN1_PROBE="${VLAN1_PROBE:-$PVE_API_NODE}"
VLAN21_PROBE="${VLAN21_PROBE:-}"
VLAN60_PROBE="${VLAN60_PROBE:-}"
DHCP_HOST="${DHCP_HOST:-}"
DNS_SUFFIXES="${DNS_SUFFIXES:-}"

INSTANCE=""
MODE="after"
OVERRIDE_IP=""
OVERRIDE_VIA=""
PORTS="22 25 53 80 443 3306 4949 5432 8080 8983"
RUN_PVESR=false
DEBUG=false

usage() {
    cat <<EOF
Usage: $(basename "$0") <instance_fqdn> [options]

Options:
  --mode <before|testboot|after>  Verification mode (default: after)
  --ganeti <host>                 Ganeti master node (default: $GANETI_MASTER)
  --ip <ipv4>                     Override guest IPv4 address
  --via <host>                    Override probe jump host (default: auto by VLAN)
  --ports "22 80 443 ..."         TCP ports to probe (default: "$PORTS")
  --run-pvesr                     Trigger immediate pvesr run before status check
  --debug, -v                     Enable verbose debug logging
  -h, --help                      Show this help
EOF
}

log() {
    local lvl="$1"; shift
    [[ "$lvl" == "DEBUG" && "$DEBUG" != true ]] && return 0
    printf '[%s] [%-5s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$lvl" "$*" >&2
}

die() { log "FATAL" "$*"; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mode)      MODE="$2"; shift 2 ;;
        --ganeti)    GANETI_MASTER="$2"; shift 2 ;;
        --ip)        OVERRIDE_IP="$2"; shift 2 ;;
        --via)       OVERRIDE_VIA="$2"; shift 2 ;;
        --ports)     PORTS="$2"; shift 2 ;;
        --run-pvesr) RUN_PVESR=true; shift ;;
        --debug|-v)  DEBUG=true; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          die "Unknown option: $1" ;;
        *)           [[ -z "$INSTANCE" ]] && INSTANCE="$1" || die "Unexpected arg: $1"; shift ;;
    esac
done

[[ -n "$INSTANCE" ]] || { usage; exit 1; }
[[ -x "$KSSH" ]] || die "SSH binary not executable at: $KSSH"

SHORT="${INSTANCE%%.*}"
WORK_DIR="${SCRIPT_DIR}/remote/migrations/${SHORT}"
mkdir -p "$WORK_DIR"

# Load archived plan.env and lvm-inspect-disk0.txt if present
TARGET_VMID=""
TARGET_NODE=""
REPLICA_NODE=""
GNT_NIC_SPECS_CSV=""
INSPECT_NET_IP=""
INSPECT_NET_IFACES=""

if [[ -f "${WORK_DIR}/plan.env" ]]; then
    # shellcheck disable=SC1090
    source "${WORK_DIR}/plan.env"
    log "DEBUG" "Loaded ${WORK_DIR}/plan.env (VMID=${TARGET_VMID:-?} NODE=${TARGET_NODE:-?})"
fi

if [[ -f "${WORK_DIR}/lvm-inspect-disk0.txt" ]]; then
    while IFS='=' read -r k v; do
        case "$k" in
            INSPECT_NET_IP|INSPECT_NET_IFACES) printf -v "$k" '%s' "$v" ;;
        esac
    done < "${WORK_DIR}/lvm-inspect-disk0.txt"
    log "DEBUG" "Loaded inspect metadata (IP=${INSPECT_NET_IP:-?} IFACES=${INSPECT_NET_IFACES:-?})"
fi

# Resolve primary NIC MAC & VLAN from GNT_NIC_SPECS_CSV (format: idx|mac|vlan,...)
PRIMARY_MAC=""
PRIMARY_VLAN=""
if [[ -n "${GNT_NIC_SPECS_CSV:-}" ]]; then
    first_nic="${GNT_NIC_SPECS_CSV%%,*}"
    IFS='|' read -r _ PRIMARY_MAC PRIMARY_VLAN <<< "$first_nic"
    PRIMARY_MAC="${PRIMARY_MAC,,}"
fi

# Resolve guest IP: prefer explicit --ip, then static INSPECT_NET_IP, then MAC-matched ARP
# (avoids hitting a proxy/CNAME when DNS differs from the VM's DHCP IP),
# then optional DHCP_HOST leases, then DNS lookup.
GUEST_IP="${OVERRIDE_IP:-}"
if [[ -z "$GUEST_IP" && -n "$INSPECT_NET_IP" && "$INSPECT_NET_IP" != "unknown" ]]; then
    GUEST_IP="$INSPECT_NET_IP"
fi
if [[ -z "$GUEST_IP" && -n "$PRIMARY_MAC" ]]; then
    GUEST_IP="$("$KSSH" "${SSH_OPTS[@]}" "root@${VLAN1_PROBE}" "ip -4 neigh show | awk 'tolower(\$5)==\"${PRIMARY_MAC}\" {print \$1; exit}'" 2>/dev/null || true)"
fi
if [[ -z "$GUEST_IP" && -n "$PRIMARY_MAC" && -n "$DHCP_HOST" ]]; then
    GUEST_IP="$("$KSSH" "${SSH_OPTS[@]}" "root@${DHCP_HOST}" "ip -4 neigh show | awk 'tolower(\$5)==\"${PRIMARY_MAC}\" {print \$1; exit}'" 2>/dev/null || true)"
fi
if [[ -z "$GUEST_IP" && -n "$PRIMARY_MAC" && -n "$DHCP_HOST" ]]; then
    GUEST_IP="$("$KSSH" "${SSH_OPTS[@]}" "root@${DHCP_HOST}" "awk -v mac='${PRIMARY_MAC}' '/^lease /{ip=\$2} /hardware ethernet/{m=tolower(\$3); sub(/;/,\"\",m); if(m==mac) last=ip} END{if(last) print last}' /var/lib/dhcp/dhcpd.leases 2>/dev/null" 2>/dev/null || true)"
fi
if [[ -z "$GUEST_IP" ]]; then
    dns_cands=("${INSTANCE}")
    for sfx in $DNS_SUFFIXES; do
        dns_cands+=("${INSTANCE}.${sfx}")
    done
    for cand in "${dns_cands[@]}"; do
        GUEST_IP="$("$KSSH" "${SSH_OPTS[@]}" "root@${VLAN1_PROBE}" "getent ahostsv4 '${cand}' 2>/dev/null | awk '{print \$1; exit}'" 2>/dev/null || true)"
        [[ -n "$GUEST_IP" ]] && break
    done
fi

# Select probe host by VLAN (falls back to VLAN1_PROBE if VLAN-specific probe unset)
PROBE_HOST="${OVERRIDE_VIA:-}"
if [[ -z "$PROBE_HOST" ]]; then
    if [[ "$PRIMARY_VLAN" == "21" && -n "$VLAN21_PROBE" ]]; then
        PROBE_HOST="$VLAN21_PROBE"
    elif [[ "$PRIMARY_VLAN" == "60" && -n "$VLAN60_PROBE" ]]; then
        PROBE_HOST="$VLAN60_PROBE"
    else
        PROBE_HOST="$VLAN1_PROBE"
    fi
fi

log "INFO" "Verify ${INSTANCE} (mode=${MODE} vmid=${TARGET_VMID:-?} node=${TARGET_NODE:-?} ip=${GUEST_IP:-unknown} mac=${PRIMARY_MAC:-?} vlan=${PRIMARY_VLAN:-?} probe=${PROBE_HOST})"

PASS=0
FAIL=0
WARN=0
ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$*"; }
bad()  { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
warn() { WARN=$((WARN + 1)); printf '[WARN] %s\n' "$*"; }

# ------------------------------------------------------------------------------
# Helper: probe guest via SSH (if key works) + L2/L3/L4 from PROBE_HOST
# ------------------------------------------------------------------------------
probe_guest() {
    local outfile="$1"
    local ssh_target="${INSTANCE}"
    [[ -n "$GUEST_IP" && "$PROBE_HOST" == "$VLAN1_PROBE" ]] && ssh_target="${INSTANCE}"

    {
        echo "=== VERIFY ${INSTANCE} (${MODE}) @ $(date '+%Y-%m-%d %H:%M:%S %z') ==="
        echo "GUEST_IP=${GUEST_IP:-unknown}"
        echo "EXPECTED_MAC=${PRIMARY_MAC:-unknown}"
        echo "PROBE_HOST=${PROBE_HOST}"

        # Direct SSH guest inspection (only for VLAN 1 directly reachable hosts)
        if [[ "$PROBE_HOST" == "$VLAN1_PROBE" ]]; then
            local ssh_out=""
            if ssh_out="$("$KSSH" -o BatchMode=yes -o ConnectTimeout=5 "root@${ssh_target}" \
                "hostname -f; uname -a; uptime; echo '--- IP ---'; ip -br link 2>/dev/null || ip link; ip -br addr 2>/dev/null || ip addr; ip route; echo '--- DF ---'; df -hT -x tmpfs -x devtmpfs; echo '--- FAILED UNITS ---'; systemctl --failed --no-pager 2>/dev/null || true; echo '--- LISTEN ---'; ss -tulnp 2>/dev/null || netstat -tulnp 2>/dev/null || true" 2>/dev/null)"; then
                echo "--- SSH GUEST INSPECTION ---"
                printf '%s\n' "$ssh_out"
            else
                echo "--- SSH GUEST INSPECTION ---"
                echo "SSH_UNAVAILABLE (key/auth or non-root access)"
            fi
        fi

        # Network probe from PROBE_HOST
        if [[ -n "$GUEST_IP" ]]; then
            echo "--- L2/L3/L4 PROBE FROM ${PROBE_HOST} ---"
            "$KSSH" "${SSH_OPTS[@]}" "root@${PROBE_HOST}" \
                "IP='${GUEST_IP}'; ping -c 3 -W 2 \"\$IP\" || true; echo '--- ARP ---'; ip neigh show \"\$IP\" || true; echo '--- PORTS ---'; for p in ${PORTS}; do timeout 2 bash -c \"</dev/tcp/\$IP/\$p\" 2>/dev/null && echo \"PORT \$p OPEN\"; done; echo '--- SSH BANNER ---'; timeout 3 nc -w 2 \"\$IP\" 22 </dev/null 2>/dev/null || true; echo '--- HTTP HEAD ---'; printf 'HEAD / HTTP/1.0\r\nHost: ${INSTANCE}\r\n\r\n' | timeout 3 nc -w 2 \"\$IP\" 80 2>/dev/null | head -n 10 || true" || true
        else
            echo "NO_GUEST_IP_RESOLVED"
        fi
    } | tee "$outfile"
}

# ==============================================================================
# MODE: before
# ==============================================================================
if [[ "$MODE" == "before" ]]; then
    OUT="${WORK_DIR}/guest-before.txt"
    probe_guest "$OUT"

    # Interface naming trap audit (ens* without .link pin)
    if [[ "$INSPECT_NET_IFACES" == *ens* || "$INSPECT_NET_IFACES" == *enp* ]]; then
        warn "Predictable NIC name detected (${INSPECT_NET_IFACES}) — verify 50-virtio-kernel-names.link or pin MAC->${INSPECT_NET_IFACES} before cutover!"
    elif [[ -n "$INSPECT_NET_IFACES" ]]; then
        ok "Interface name uses eth* (${INSPECT_NET_IFACES})"
    fi

    if grep -qE '(^|[^0-9])0% packet loss' "$OUT"; then
        ok "ICMP reachable at ${GUEST_IP}"
    else
        warn "ICMP packet loss or unreachable at ${GUEST_IP:-unknown}"
    fi

    if [[ -n "$PRIMARY_MAC" ]] && awk '/^--- ARP ---/{f=1;next}/^---/{f=0}f' "$OUT" | grep -qi "$PRIMARY_MAC"; then
        ok "ARP MAC matches Ganeti (${PRIMARY_MAC})"
    elif [[ -n "$PRIMARY_MAC" ]]; then
        warn "Expected MAC ${PRIMARY_MAC} not observed in ARP table"
    fi

    echo "Baseline saved: ${OUT}"
    exit 0
fi

# ==============================================================================
# MODE: testboot
# ==============================================================================
if [[ "$MODE" == "testboot" ]]; then
    [[ -n "$TARGET_VMID" && -n "$TARGET_NODE" ]] || die "VMID/Node missing; run pass1 or dry-run first"
    OUT="${WORK_DIR}/testboot-verify.txt"

    log "INFO" "Inspecting isolated testboot VMID ${TARGET_VMID} on ${TARGET_NODE}..."
    "$KSSH" "${SSH_OPTS[@]}" "root@${TARGET_NODE}" \
        "echo '=== QM STATUS ==='; qm status '${TARGET_VMID}' --verbose | grep -E '^(status|cpus|diskread|diskwrite|mem|uptime)'; echo '=== SERIAL (ttyS0) ==='; (sleep 0.2; printf '\r\n'; sleep 1) | timeout 3 socat - UNIX-CONNECT:/var/run/qemu-server/${TARGET_VMID}.serial0 2>/dev/null || true; echo ''; echo '=== VGA (0xb8000) ==='; pvesh create /nodes/${TARGET_NODE}/qemu/${TARGET_VMID}/monitor --command 'pmemsave 0xb8000 4000 \"/tmp/vga-${TARGET_VMID}.bin\"' >/dev/null 2>&1 && python3 -c 'd=open(\"/tmp/vga-${TARGET_VMID}.bin\",\"rb\").read(); print(chr(10).join(l for l in (\"\".join(chr(d[(r*80+c)*2]) if 32<=d[(r*80+c)*2]<127 else \" \" for c in range(80)).rstrip() for r in range(25)) if l))'; rm -f '/tmp/vga-${TARGET_VMID}.bin'" \
        | tee "$OUT"

    if grep -q '^status: running' "$OUT"; then
        ok "VMID ${TARGET_VMID} is running on ${TARGET_NODE}"
    else
        bad "VMID ${TARGET_VMID} is NOT running"
    fi

    if grep -qiE 'login:|EXT[34]-fs|systemd|syslog|Raise network|Starting |A start job is running|Job [^ ]+/start running|Debian GNU/Linux|Ubuntu ' "$OUT"; then
        ok "Guest OS boot confirmed on serial/VGA console"
    else
        bad "No guest OS boot confirmation on serial/VGA console (check ${OUT})"
    fi

    echo "Summary: PASS=${PASS} WARN=${WARN} FAIL=${FAIL} (log: ${OUT})"
    [[ "$FAIL" -eq 0 ]]
    exit $?
fi

# ==============================================================================
# MODE: after
# ==============================================================================
if [[ "$MODE" == "after" ]]; then
    [[ -n "$TARGET_VMID" && -n "$TARGET_NODE" ]] || die "VMID/Node missing; check ${WORK_DIR}/plan.env"
    OUT="${WORK_DIR}/guest-after.txt"
    probe_guest "$OUT"

    # 1. ICMP reachability
    if [[ -n "$GUEST_IP" ]]; then
        if grep -qE '(^|[^0-9])0% packet loss' "$OUT"; then
            ok "ICMP reachable at ${GUEST_IP} (0% loss)"
        else
            bad "ICMP check failed for ${GUEST_IP}"
        fi
    else
        bad "No guest IP resolved for ICMP check (pass --ip <ipv4> or check DHCP/DNS)"
    fi

    # 2. ARP MAC verification (only inspect the --- ARP --- section, never EXPECTED_MAC header)
    if [[ -n "$PRIMARY_MAC" ]]; then
        if awk '/^--- ARP ---/{f=1;next}/^---/{f=0}f' "$OUT" | grep -qi "$PRIMARY_MAC"; then
            ok "ARP MAC matches Ganeti (${PRIMARY_MAC})"
        elif [[ -n "$GUEST_IP" ]]; then
            bad "ARP MAC mismatch or FAILED (expected ${PRIMARY_MAC})"
        else
            bad "ARP MAC check could not run (no guest IP resolved)"
        fi
    fi

    # 3. Compare open TCP ports against guest-before.txt
    if [[ -f "${WORK_DIR}/guest-before.txt" ]]; then
        before_ports="$(grep -oE '^PORT [0-9]+ OPEN' "${WORK_DIR}/guest-before.txt" | sort -u || true)"
        after_ports="$(grep -oE '^PORT [0-9]+ OPEN' "$OUT" | sort -u || true)"
        missing_ports="$(comm -23 <(printf '%s\n' "$before_ports") <(printf '%s\n' "$after_ports") | sed '/^$/d' || true)"
        if [[ -z "$missing_ports" ]]; then
            ok "All baseline TCP ports open ($(echo "$after_ports" | awk '{print $2}' | tr '\n' ' ' | sed 's/ $//'))"
        else
            warn "Ports open before cutover but closed now: $(echo "$missing_ports" | tr '\n' ' ')"
        fi
    fi

    # 4. PVE VM running + tap RX packets + ZFS usage + pvesr replication
    pve_chk="$("$KSSH" "${SSH_OPTS[@]}" "root@${TARGET_NODE}" \
        "qm status '${TARGET_VMID}'; echo '--- TAP ---'; for t in /sys/class/net/tap${TARGET_VMID}i*; do [ -e \"\$t\" ] && echo \"\$(basename \"\$t\") rx=\$(cat \"\$t/statistics/rx_packets\") tx=\$(cat \"\$t/statistics/tx_packets\")\"; done; echo '--- ZFS ---'; zfs list -H -o name,used,refer,volsize,compressratio -r zfs | grep 'vm-${TARGET_VMID}-'; echo '--- PVESR ---'; $([[ "$RUN_PVESR" == true ]] && echo "pvesr run --id '${TARGET_VMID}-0' || true; for i in \$(seq 120); do pvesr status | grep -qE '^${TARGET_VMID}-0 .*SYNCING' || break; echo '[wait] ${TARGET_VMID}-0 SYNCING (initial/large sync), polling 10s' >&2; sleep 10; done;") pvesr status | grep -E '^JobID|^${TARGET_VMID}-0 ' || true")"
    printf '\n=== PVE HOST CHECK (%s) ===\n%s\n' "$TARGET_NODE" "$pve_chk" | tee -a "$OUT"

    if printf '%s\n' "$pve_chk" | grep -q '^status: running'; then
        ok "PVE VMID ${TARGET_VMID} is running on ${TARGET_NODE}"
    else
        bad "PVE VMID ${TARGET_VMID} is NOT running on ${TARGET_NODE}"
    fi

    tap0_rx="$(printf '%s\n' "$pve_chk" | awk '/^tap[0-9]+i0 /{sub(/^rx=/,"",$2); print $2; exit}')"
    if [[ -n "$tap0_rx" && "$tap0_rx" -gt 0 ]]; then
        ok "Guest NIC tap${TARGET_VMID}i0 active (rx_packets=${tap0_rx})"
    elif [[ -n "$tap0_rx" ]]; then
        bad "Guest NIC tap${TARGET_VMID}i0 sent 0 packets (check ens5/PCI slot or guest network!)"
    fi

    if printf '%s\n' "$pve_chk" | grep -qE "^${TARGET_VMID}-0[[:space:]].*[[:space:]]0[[:space:]]+OK"; then
        ok "pvesr job ${TARGET_VMID}-0 is OK (FailCount=0)"
    elif [[ "$RUN_PVESR" == true ]]; then
        bad "pvesr job ${TARGET_VMID}-0 not OK after --run-pvesr"
    elif printf '%s\n' "$pve_chk" | grep -qE "^${TARGET_VMID}-0[[:space:]]"; then
        warn "pvesr job ${TARGET_VMID}-0 exists (pending first sync or non-OK — check with --run-pvesr)"
    else
        bad "pvesr job ${TARGET_VMID}-0 missing on ${TARGET_NODE}"
    fi

    # 5. Ganeti ADMIN_down (no split-brain)
    gnt_st="$("$KSSH" "${SSH_OPTS[@]}" "root@${GANETI_MASTER}" "gnt-instance list --no-headers -o status '${INSTANCE}'" 2>/dev/null | tr -d '[:space:]')"
    printf 'GANETI_STATUS=%s\n' "$gnt_st" >> "$OUT"
    if [[ "$gnt_st" == "ADMIN_down" ]]; then
        ok "Ganeti instance ${INSTANCE} is ADMIN_down (rollback ready, no split-brain)"
    else
        bad "Ganeti instance ${INSTANCE} status is '${gnt_st}' (expected ADMIN_down)"
    fi

    echo "=============================================================================="
    echo "VERIFY ${INSTANCE}: PASS=${PASS} WARN=${WARN} FAIL=${FAIL} (log: ${OUT})"
    echo "=============================================================================="
    [[ "$FAIL" -eq 0 ]]
    exit $?
fi

die "Invalid --mode: ${MODE} (expected before, testboot, or after)"
