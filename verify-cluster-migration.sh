#!/bin/bash
# ==============================================================================
# verify-cluster-migration.sh
# Fleet-wide verification for Ganeti -> Proxmox VE migrated VMs:
#   1. Split-brain check: every PVE VM tagged 'from-ganeti' is ADMIN_down on Ganeti
#   2. Replication health: pvesr FailCount == 0 & State == OK on r1u34/r1u36/r1u38
#   3. PVE host hygiene: zero leftover zamd ZFS snapshots, clones, mounts, or loops
#   4. zamd daily backup check: pve-<vmid>.conf archived, @<DATE> ZFS snapshot
#      present, zero rsync errors in /zamd/log/rsync/<fqdn>/<DATE>, zpool health
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KSSH="${SSH_CMD:-${KSSH:-$(command -v ssh)}}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
GANETI_MASTER="${GANETI_MASTER:-gnt-master}"
PVE_API_NODE="${PVE_API_NODE:-pve1}"
read -r -a PVE_NODES <<< "${PVE_NODES_LIST:-pve1 pve2 pve3}"
ZAMD_HOST="${ZAMD_HOST:-${BACKUP_HOST:-backup-zfs}}"

CHECK_DATE="$(date '+%Y-%m-%d')"
SAVE=false
SKIP_ZAMD=false
DEBUG=false

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --date YYYY-MM-DD   Date to verify in zamd snapshots/logs (default: today ${CHECK_DATE})
  --skip-zamd         Skip zamd backup checks (PVE + Ganeti + pvesr only)
  --save              Save report to remote/cluster-verify-<date>.txt
  --debug, -v         Enable verbose debug logging
  -h, --help          Show this help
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
        --date)      CHECK_DATE="$2"; shift 2 ;;
        --skip-zamd) SKIP_ZAMD=true; shift ;;
        --save)      SAVE=true; shift ;;
        --debug|-v)  DEBUG=true; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           die "Unknown option: $1" ;;
    esac
done

[[ -x "$KSSH" ]] || die "SSH binary not executable at: $KSSH"

run_audit() {
    local PASS=0 FAIL=0 WARN=0
    ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$*"; }
    bad()  { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
    warn() { WARN=$((WARN + 1)); printf '[WARN] %s\n' "$*"; }

    echo "=============================================================================="
    echo " CLUSTER MIGRATION & BACKUP VERIFICATION @ $(date '+%Y-%m-%d %H:%M:%S %z')"
    echo " Target Backup Date: ${CHECK_DATE}"
    echo "=============================================================================="

    # 1. Fetch PVE cluster resources & Ganeti instance status
    local tmp_pve tmp_gnt
    tmp_pve="$(mktemp)"
    tmp_gnt="$(mktemp)"
    trap 'rm -f "$tmp_pve" "$tmp_gnt"' RETURN

    log "DEBUG" "Fetching PVE /cluster/resources from ${PVE_API_NODE}..."
    "$KSSH" "${SSH_OPTS[@]}" "root@${PVE_API_NODE}" "pvesh get /cluster/resources --output-format json" > "$tmp_pve"

    log "DEBUG" "Fetching Ganeti status from ${GANETI_MASTER}..."
    "$KSSH" "${SSH_OPTS[@]}" "root@${GANETI_MASTER}" "gnt-instance list --no-headers --separator='|' -o name,status,pnode" > "$tmp_gnt"

    echo ""
    echo "=== 1. Migrated VMs & Split-Brain Check ==="
    local migrated_list
    migrated_list="$(python3 - "$tmp_pve" "$tmp_gnt" <<'PY'
import json, sys

with open(sys.argv[1]) as f:
    res = json.load(f)
gnt = {}
with open(sys.argv[2]) as f:
    for line in f:
        line = line.strip()
        if not line:
            continue
        name, status, pnode = line.split("|", 2)
        gnt[name] = (status, pnode)

migrated = []
for r in res:
    if r.get("type") != "qemu":
        continue
    tags = set((r.get("tags") or "").split(";"))
    if "from-ganeti" in tags:
        migrated.append(r)

migrated.sort(key=lambda x: x["vmid"])
print("{:<5} {:<24} {:<6} {:<9} {:<10} {:<11} {}".format(
    "VMID", "INSTANCE", "NODE", "POOL", "PVE_STATE", "GNT_STATE", "CHECK"))
print("-" * 82)
for m in migrated:
    vmid = m["vmid"]
    name = m["name"]
    node = m["node"]
    pool = m.get("pool", "-")
    pve_st = m["status"]
    gnt_st = gnt.get(name, ("MISSING", "-"))[0]
    tags = set((m.get("tags") or "").split(";"))
    is_win = "os-windows" in tags
    is_arch = (pool == "archive" or "admin-down" in tags)
    if pve_st == "running" and gnt_st == "running":
        chk = "SPLIT_BRAIN"
    elif not is_arch and pve_st != "running":
        chk = "PVE_STOPPED"
    elif gnt_st not in ("ADMIN_down", "MISSING"):
        chk = "GNT_NOT_DOWN"
    else:
        chk = "OK"
    print("{:<5} {:<24} {:<6} {:<9} {:<10} {:<11} {}  #META|{}|{}|{}|{}".format(
        vmid, name, node, pool, pve_st, gnt_st, chk, vmid, name, node, "win" if is_win else "linux"))

remaining = sum(1 for n, (st, _) in gnt.items() if st == "running")
print("SUMMARY|migrated={}|gnt_still_running={}".format(len(migrated), remaining))
PY
)"
    printf '%s\n' "$migrated_list" | sed 's/  #META|.*//' | grep -v '^SUMMARY|'

    local summary_line
    summary_line="$(printf '%s\n' "$migrated_list" | grep '^SUMMARY|' || true)"
    echo "Progress: ${summary_line#SUMMARY|}"

    if printf '%s\n' "$migrated_list" | grep -qE 'SPLIT_BRAIN|GNT_NOT_DOWN'; then
        bad "Split-brain or active Ganeti instance detected for migrated VM!"
    else
        ok "Zero split-brain across all migrated VMs"
    fi

    if printf '%s\n' "$migrated_list" | grep -q 'PVE_STOPPED'; then
        warn "One or more non-archive migrated VMs are stopped on Proxmox"
    else
        ok "All non-archive migrated VMs are running on Proxmox"
    fi

    # 2. Proxmox host hygiene & pvesr replication status
    echo ""
    echo "=== 2. Proxmox Host Hygiene & pvesr Replication ==="
    local pvesr_all=""
    for node in "${PVE_NODES[@]}"; do
        log "DEBUG" "Checking ${node} hygiene and pvesr..."
        local nout
        nout="$("$KSSH" "${SSH_OPTS[@]}" "root@${node}" \
            "Z=\$(zfs list -t all 2>/dev/null | grep -i zamd || true); M=\$(mount | grep -i zamd || true); L=\$(losetup -a | grep -i zamd || true); echo \"ZFS=\${Z:-CLEAN}\"; echo \"MNT=\${M:-CLEAN}\"; echo \"LOOP=\${L:-CLEAN}\"; echo '---PVESR---'; pvesr status 2>/dev/null || true")"
        local zst mst lst
        zst="$(printf '%s\n' "$nout" | grep '^ZFS=' | head -n1)"
        mst="$(printf '%s\n' "$nout" | grep '^MNT=' | head -n1)"
        lst="$(printf '%s\n' "$nout" | grep '^LOOP=' | head -n1)"
        if [[ "$zst" == "ZFS=CLEAN" && "$mst" == "MNT=CLEAN" && "$lst" == "LOOP=CLEAN" ]]; then
            ok "${node}: ZFS/MNT/LOOP clean (zero zamd leftovers)"
        else
            bad "${node}: leftover zamd resource (${zst} | ${mst} | ${lst})"
        fi
        local npvesr
        npvesr="$(printf '%s\n' "$nout" | sed -n '/^---PVESR---$/,$p' | tail -n +2)"
        if [[ -n "$npvesr" ]]; then
            echo "  [${node} pvesr]"
            printf '%s\n' "$npvesr" | sed 's/^/    /'
            pvesr_all+=$'\n'"$npvesr"
        fi
    done

    # Check every migrated VM has an OK pvesr job
    while IFS='|' read -r _ vmid name node os_kind; do
        [[ -n "$vmid" ]] || continue
        if printf '%s\n' "$pvesr_all" | grep -qE "^${vmid}-0[[:space:]].*[[:space:]]0[[:space:]]+OK"; then
            ok "pvesr ${vmid}-0 (${name}) OK (FailCount=0)"
        elif printf '%s\n' "$pvesr_all" | grep -qE "^${vmid}-0[[:space:]]"; then
            warn "pvesr ${vmid}-0 (${name}) non-OK or syncing"
        else
            bad "pvesr ${vmid}-0 (${name}) missing"
        fi
    done < <(printf '%s\n' "$migrated_list" | grep -oE '#META\|.*')

    # 3. zamd daily backup check
    if [[ "$SKIP_ZAMD" != true ]]; then
        echo ""
        echo "=== 3. zamd Daily Backup Check (${CHECK_DATE}) ==="
        local linux_vms=""
        while IFS='|' read -r _ vmid name node os_kind; do
            [[ "$os_kind" == "linux" ]] && linux_vms+="${vmid}:${name} "
        done < <(printf '%s\n' "$migrated_list" | grep -oE '#META\|.*')

        local zamd_out
        zamd_out="$("$KSSH" "${SSH_OPTS[@]}" "root@${ZAMD_HOST}" "sh -s" <<ZEOF
zpool list -H -o name,alloc,free,cap,frag,health
echo '---CLUSTER_ERRS---'
errs=""
for f in /zamd/log/rsync/*/${CHECK_DATE}; do
    [ -f "\$f" ] || continue
    if tail -n 3 "\$f" | grep -q 'rsync error:'; then
        errs="\${errs}\${f} "
    fi
done
echo "\${errs:-NONE}"
echo '---PER_VM---'
for pair in ${linux_vms}; do
    vid=\${pair%%:*}
    h=\${pair#*:}
    if ! zfs list -H -o name "zamd/cluster/\${h}/0" >/dev/null 2>&1; then
        echo "VM|\${vid}|\${h}|N/A|NO_DATASET|0|0"
        continue
    fi
    conf=\$(test -f "/zamd/cluster/\${h}/pve-\${vid}.conf" && echo YES || echo NO)
    snap=\$(zfs list -H -t snapshot -o name "zamd/cluster/\${h}/0@${CHECK_DATE}" >/dev/null 2>&1 && echo YES || echo NO)
    err=0
    if [ -f "/zamd/log/rsync/\${h}/${CHECK_DATE}" ] && tail -n 3 "/zamd/log/rsync/\${h}/${CHECK_DATE}" | grep -q 'rsync error:'; then
        err=1
    fi
    rx=\$(grep -oE 'received [0-9]+ bytes' "/zamd/log/rsync/\${h}/${CHECK_DATE}" 2>/dev/null | tail -n1 | awk '{print \$2}' || true)
    echo "VM|\${vid}|\${h}|\${conf}|\${snap}|\${err}|\${rx:-0}"
done
ZEOF
)"
        local zpool_line
        zpool_line="$(printf '%s\n' "$zamd_out" | head -n1)"
        echo "zamd zpool: ${zpool_line}"

        local err_files
        err_files="$(printf '%s\n' "$zamd_out" | sed -n '/^---CLUSTER_ERRS---$/,/^---PER_VM---$/p' | grep -v '^---')"
        if [[ "$err_files" == "NONE" ]]; then
            ok "Zero rsync errors across all cluster logs for ${CHECK_DATE}"
        else
            warn "Cluster rsync errors on ${CHECK_DATE}: $(echo "$err_files" | tr '\n' ' ')"
        fi

        printf '%-5s %-24s %-9s %-10s %-6s %s\n' "VMID" "INSTANCE" "PVE_CONF" "SNAP_${CHECK_DATE}" "ERRS" "RX_BYTES"
        printf '%s\n' "------------------------------------------------------------------------------"
        while IFS='|' read -r _ vid h conf snap err rx; do
            printf '%-5s %-24s %-9s %-10s %-6s %s\n' "$vid" "$h" "$conf" "$snap" "$err" "$rx"
            if [[ "$snap" == "NO_DATASET" ]]; then
                warn "zamd ${h} (${vid}): not configured in zamd/cluster (skipped)"
            elif [[ "$conf" == "YES" && "$snap" == "YES" && "$err" == "0" ]]; then
                ok "zamd ${h} (${vid}): conf+snap OK (rx=${rx}B)"
            elif [[ "$snap" == "YES" && "$err" == "0" ]]; then
                warn "zamd ${h} (${vid}): snapshot OK, pve-${vid}.conf pending next cron run (migrated after cron)"
            else
                bad "zamd ${h} (${vid}): backup incomplete (conf=${conf} snap=${snap} err=${err})"
            fi
        done < <(printf '%s\n' "$zamd_out" | grep '^VM|')
    fi

    echo ""
    echo "=============================================================================="
    echo "CLUSTER AUDIT SUMMARY: PASS=${PASS} WARN=${WARN} FAIL=${FAIL}"
    echo "=============================================================================="
    [[ "$FAIL" -eq 0 ]]
}

if [[ "$SAVE" == true ]]; then
    OUT_FILE="${SCRIPT_DIR}/remote/cluster-verify-${CHECK_DATE}.txt"
    mkdir -p "${SCRIPT_DIR}/remote"
    run_audit | tee "$OUT_FILE"
    rc=${PIPESTATUS[0]}
    echo "Report archived: ${OUT_FILE}"
    exit "$rc"
else
    run_audit
fi
