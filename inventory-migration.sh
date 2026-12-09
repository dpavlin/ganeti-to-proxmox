#!/bin/bash
# ==============================================================================
# inventory-migration.sh
# Read-only inventory collector for Ganeti -> Proxmox VE migration planning.
#
# Collects and caches local copies under remote/migration-inventory/:
#   - Ganeti cluster, nodes, networks, groups, tags, all instances (--static)
#   - Pilot instance details + read-only LVM snapshot inspection (via lv-insert-part.sh)
#   - Proxmox VE cluster, nodes, storage, pools, existing VMIDs/configs, networking
#   - Interconnect & transfer tool availability on both source and target
#
# Strictly read-only on all remote hosts (exception: temporary read-only LVM
# snapshot during pilot inspection, immediately removed by lv-insert-part.sh).
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KSSH="${SSH_CMD:-${KSSH:-$(command -v ssh)}}"

GANETI_MASTER="${GANETI_MASTER:-gnt-master}"
PVE_HOST="${PVE_HOST:-pve1}"
PILOT_INSTANCE="${PILOT_INSTANCE:-}"
OUT_DIR="${SCRIPT_DIR}/remote/migration-inventory"
SKIP_SNAPSHOT=false
DEBUG=false

log() {
    local level="$1"; shift
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >&2
}

debug() {
    if [[ "$DEBUG" == true ]]; then
        log "DEBUG" "$*"
    fi
}

die() {
    log "FATAL" "$*"
    exit 1
}

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Options:
  --ganeti <host>     Ganeti master hostname (default: $GANETI_MASTER)
  --pve <host>        Proxmox VE host (default: $PVE_HOST)
  --pilot <instance>  Pilot Ganeti instance FQDN/short name (default: $PILOT_INSTANCE)
  --out-dir <path>    Local output directory (default: $OUT_DIR)
  --skip-snapshot     Skip read-only LVM snapshot inspection of pilot disk
  --debug, -v         Enable verbose debug logging
  --help, -h          Show this help message
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ganeti)        GANETI_MASTER="$2"; shift 2 ;;
        --pve)           PVE_HOST="$2"; shift 2 ;;
        --pilot)         PILOT_INSTANCE="$2"; shift 2 ;;
        --out-dir)       OUT_DIR="$2"; shift 2 ;;
        --skip-snapshot) SKIP_SNAPSHOT=true; shift ;;
        --debug|-v)      DEBUG=true; shift ;;
        --help|-h)       usage ;;
        *)               die "Unknown option: $1" ;;
    esac
done

[[ -x "$KSSH" ]] || die "kssh not executable at: $KSSH"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

run_remote_save() {
    local host="$1"
    local outfile="$2"
    local cmd="$3"
    local rc=0

    mkdir -p "$(dirname "$outfile")"
    debug "SSH root@${host} -> ${outfile}: ${cmd}"
    if "$KSSH" "${SSH_OPTS[@]}" "root@${host}" "$cmd" >"$outfile" 2>"${outfile}.err"; then
        rm -f "${outfile}.err"
        debug "  OK ($(wc -l < "$outfile") lines, $(wc -c < "$outfile") bytes)"
    else
        rc=$?
        log "WARN" "Command failed (rc=$rc) on root@${host}: ${cmd} (stderr saved to ${outfile}.err)"
    fi
    return 0
}

TIMESTAMP="$(date '+%Y-%m-%dT%H:%M:%S%z')"
GNT_DIR="${OUT_DIR}/ganeti-${GANETI_MASTER}"
PVE_DIR="${OUT_DIR}/pve-${PVE_HOST}"
PILOT_SHORT="${PILOT_INSTANCE%%.*}"
PILOT_DIR="${OUT_DIR}/pilot-${PILOT_SHORT}"

mkdir -p "$GNT_DIR" "$PVE_DIR" "$PILOT_DIR"

log "INFO" "Starting read-only migration inventory at $TIMESTAMP"
log "INFO" "  Ganeti master:  $GANETI_MASTER -> $GNT_DIR"
log "INFO" "  Proxmox host:   $PVE_HOST -> $PVE_DIR"
log "INFO" "  Pilot instance: $PILOT_INSTANCE -> $PILOT_DIR"

# ==============================================================================
# 1. Ganeti cluster inventory
# ==============================================================================
log "INFO" "Collecting Ganeti cluster metadata from root@${GANETI_MASTER}..."

run_remote_save "$GANETI_MASTER" "${GNT_DIR}/master.txt" \
    "gnt-cluster getmaster"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/cluster-info.txt" \
    "gnt-cluster info"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/cluster-tags.txt" \
    "gnt-cluster list-tags"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/groups.txt" \
    "gnt-group list -o name,node_cnt,pinst_cnt,alloc_policy,tags"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/networks.txt" \
    "gnt-network list -o name,network,gateway,network6,gateway6,mac_prefix,group_list,inst_cnt,tags 2>&1 || true"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/nodes.txt" \
    "gnt-node list --separator='|' -o name,pinst_cnt,sinst_cnt,mfree,mtotal,dfree,dtotal,ctotal,master,drained,offline,group,tags"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/instances-table.txt" \
    "gnt-instance list --separator='|' -o name,status,pnode,snodes,os,oper_vcpus,oper_ram,disk_template,disk.count,disk.sizes,nic.count,nic.macs,nic.links,nic.modes,hv/kernel_path,hv/initrd_path,hv/root_path,hv/disk_type,hv/nic_type,hv/cpu_type,hv/serial_console,hv/serial_speed,tags"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/instances-info-all.txt" \
    "gnt-instance info --static --all"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/config-extra-paths.txt" \
    "ls -la /srv /srv/gnt-info /etc/ganeti /var/lib/ganeti 2>&1 || true"
run_remote_save "$GANETI_MASTER" "${GNT_DIR}/master-net.txt" \
    "hostname -f; uname -a; ip -br link; echo '--- ADDR ---'; ip -br addr; echo '--- ROUTE ---'; ip route; echo '--- BRIDGES ---'; brctl show 2>/dev/null || bridge link 2>/dev/null || true; echo '--- SPEEDS ---'; for i in /sys/class/net/*; do n=\$(basename \$i); [ -r \$i/speed ] && echo \"\$n: \$(cat \$i/speed 2>/dev/null || echo n/a)Mb/s mtu=\$(cat \$i/mtu 2>/dev/null)\"; done"

# Inspect /var/lib/ganeti/config.data for any custom metadata/tags/user fields (read-only Python via stdin)
debug "SSH root@${GANETI_MASTER} -> ${GNT_DIR}/config-userdata-summary.txt (python3 stdin)"
"$KSSH" "${SSH_OPTS[@]}" "root@${GANETI_MASTER}" "python3 -" <<'PYEOF' >"${GNT_DIR}/config-userdata-summary.txt" 2>"${GNT_DIR}/config-userdata-summary.txt.err" || true
import json
with open("/var/lib/ganeti/config.data") as f:
    cfg = json.load(f)
print("cluster_name:", cfg.get("cluster", {}).get("cluster_name"))
print("cluster_tags:", cfg.get("cluster", {}).get("tags"))
print("instances_count:", len(cfg.get("instances", {})))
tag_set = set()
osparams_used = []
osparams_priv_used = []
custom_beparams = set()
custom_hvparams = set()
hv_overrides = {}
be_overrides = {}
disk_names = []
nic_names = []
inst_keys = set()
for uuid, inst in sorted(cfg.get("instances", {}).items(), key=lambda x: x[1].get("name", "")):
    inst_keys.update(inst.keys())
    name = inst.get("name")
    for t in inst.get("tags", []):
        tag_set.add(t)
    if inst.get("osparams"):
        osparams_used.append((name, inst["osparams"]))
    if inst.get("osparams_private"):
        osparams_priv_used.append((name, list(inst["osparams_private"].keys())))
    for k, v in inst.get("beparams", {}).items():
        custom_beparams.add(k)
        be_overrides.setdefault(k, []).append((name, v))
    for k, v in inst.get("hvparams", {}).items():
        custom_hvparams.add(k)
        hv_overrides.setdefault(k, []).append((name, v))
    for n in inst.get("nics", []):
        if n.get("name"):
            nic_names.append((name, n.get("name"), n.get("mac")))
print("instance_object_keys:", sorted(inst_keys))
print("unique_instance_tags:", sorted(tag_set))
print("instances_with_osparams:", osparams_used)
print("instances_with_osparams_private_keys:", osparams_priv_used)
print("custom_beparams_keys:", sorted(custom_beparams))
print("custom_hvparams_keys:", sorted(custom_hvparams))
print("named_nics:", nic_names)
disks = cfg.get("disks", {})
for duuid, d in disks.items():
    if d.get("name"):
        disk_names.append((duuid, d.get("name"), d.get("dev_type")))
print("named_disks:", disk_names[:20])
print("\n--- HVPARAMS OVERRIDES ---")
for k in sorted(hv_overrides):
    print("  {}: {}".format(k, hv_overrides[k]))
print("\n--- BEPARAMS OVERRIDES ---")
for k in sorted(be_overrides):
    print("  {}: {}".format(k, be_overrides[k]))
PYEOF
if [[ ! -s "${GNT_DIR}/config-userdata-summary.txt.err" ]]; then
    rm -f "${GNT_DIR}/config-userdata-summary.txt.err"
fi

# ==============================================================================
# 2. Pilot instance inventory
# ==============================================================================
log "INFO" "Collecting pilot instance metadata for '${PILOT_INSTANCE}'..."

run_remote_save "$GANETI_MASTER" "${PILOT_DIR}/gnt-instance-info.txt" \
    "gnt-instance info ${PILOT_INSTANCE}"
run_remote_save "$GANETI_MASTER" "${PILOT_DIR}/gnt-instance-tags.txt" \
    "gnt-instance list-tags ${PILOT_INSTANCE}"

# Extract pilot primary node & LVs
PILOT_PNODE="$(awk -F'primary: ' '/primary:/ {print $2; exit}' "${PILOT_DIR}/gnt-instance-info.txt" | awk '{print $1}')"
PILOT_PNODE_SHORT="${PILOT_PNODE%%.*}"
PILOT_LVS="$(awk -F'logical_id: ' '/logical_id:/ {print $2}' "${PILOT_DIR}/gnt-instance-info.txt" | awk '{print $1}' | grep -v '_meta$' || true)"

log "INFO" "Pilot primary node: ${PILOT_PNODE:-UNKNOWN} (${PILOT_PNODE_SHORT:-UNKNOWN})"
debug "Pilot data LVs: ${PILOT_LVS//$'\n'/, }"

if [[ -n "$PILOT_PNODE_SHORT" ]]; then
    run_remote_save "$PILOT_PNODE_SHORT" "${PILOT_DIR}/pnode-sysinfo.txt" \
        "hostname -f; uname -a; kvm --version 2>/dev/null | head -n 1 || true; vgs; echo '--- LVS ---'; lvs -o vg_name,lv_name,lv_size,lv_attr,data_percent; echo '--- TOOLS ---'; for t in qemu-img dd pv zstd lz4 gzip pigz mbuffer rsync socat nbd-server qemu-nbd sfdisk parted kpartx losetup e2fsck resize2fs ssh; do printf '%-12s %s\n' \"\$t\" \"\$(command -v \$t || echo MISSING)\"; done; echo '--- NET ---'; ip -br addr; for i in /sys/class/net/*; do n=\$(basename \$i); [ -r \$i/speed ] && echo \"\$n: \$(cat \$i/speed 2>/dev/null || echo n/a)Mb/s mtu=\$(cat \$i/mtu 2>/dev/null)\"; done; echo '--- ROUTE_TO_PVE ---'; getent hosts ${PVE_HOST} ${PVE_HOST}.ffzg.hr 2>/dev/null || true"

    # Check DNS/route from primary node to PVE host
    run_remote_save "$PILOT_PNODE_SHORT" "${PILOT_DIR}/pnode-route-to-pve.txt" \
        "pve_ip=\$(getent ahostsv4 ${PVE_HOST} ${PVE_HOST}.ffzg.hr 2>/dev/null | awk '{print \$1; exit}'); echo \"pve_ip=\$pve_ip\"; [ -n \"\$pve_ip\" ] && ip route get \"\$pve_ip\" || echo 'unresolved'"

    # Run read-only LVM snapshot inspection on disk0 via lv-insert-part.sh
    if [[ "$SKIP_SNAPSHOT" == false ]]; then
        FIRST_LV="$(echo "$PILOT_LVS" | head -n 1)"
        if [[ -n "$FIRST_LV" && -f "${SCRIPT_DIR}/lv-insert-part.sh" ]]; then
            log "INFO" "Running read-only LVM snapshot inspection on ${PILOT_PNODE_SHORT}:/dev/${FIRST_LV}..."
            local_dbg=""
            [[ "$DEBUG" == true ]] && local_dbg="--debug"
            if cat "${SCRIPT_DIR}/lv-insert-part.sh" | "$KSSH" "${SSH_OPTS[@]}" "root@${PILOT_PNODE_SHORT}" "sh -s -- --dry-run --snap-size 2G ${local_dbg} /dev/${FIRST_LV}" >"${PILOT_DIR}/lvm-inspect-disk0.txt" 2>"${PILOT_DIR}/lvm-inspect-disk0.err"; then
                log "INFO" "Pilot disk0 snapshot inspection succeeded."
            else
                log "WARN" "Pilot disk0 snapshot inspection returned non-zero (see ${PILOT_DIR}/lvm-inspect-disk0.err)"
            fi
        fi
    fi
fi

# ==============================================================================
# 3. Proxmox VE cluster inventory
# ==============================================================================
log "INFO" "Collecting Proxmox VE cluster metadata from root@${PVE_HOST}..."

run_remote_save "$PVE_HOST" "${PVE_DIR}/pveversion.txt" \
    "hostname -f; uname -a; pveversion -v"
run_remote_save "$PVE_HOST" "${PVE_DIR}/pvecm-status.txt" \
    "pvecm status 2>&1 || true; echo '--- NODES ---'; pvecm nodes 2>&1 || true"
run_remote_save "$PVE_HOST" "${PVE_DIR}/cluster-status.json" \
    "pvesh get /cluster/status --output-format json-pretty"
run_remote_save "$PVE_HOST" "${PVE_DIR}/cluster-nodes.json" \
    "pvesh get /nodes --output-format json-pretty"
run_remote_save "$PVE_HOST" "${PVE_DIR}/cluster-resources.json" \
    "pvesh get /cluster/resources --output-format json-pretty"
run_remote_save "$PVE_HOST" "${PVE_DIR}/cluster-options.json" \
    "pvesh get /cluster/options --output-format json-pretty"
run_remote_save "$PVE_HOST" "${PVE_DIR}/pools.json" \
    "pvesh get /pools --output-format json-pretty"
run_remote_save "$PVE_HOST" "${PVE_DIR}/access-users-groups.txt" \
    "echo '--- USERS ---'; pvesh get /access/users --output-format json-pretty; echo '--- GROUPS ---'; pvesh get /access/groups --output-format json-pretty; echo '--- REPLICATION ---'; pvesh get /cluster/replication --output-format json-pretty 2>&1 || true; echo '--- HA ---'; pvesh get /cluster/ha/resources --output-format json-pretty 2>&1 || true"
run_remote_save "$PVE_HOST" "${PVE_DIR}/all-vm-summary.txt" \
    "for f in /etc/pve/nodes/*/qemu-server/*.conf; do [ -f \"\$f\" ] || continue; echo \"=== \$f ===\"; grep -E '^(name|cores|sockets|memory|bios|cpu|machine|scsihw|boot|serial0|tags|onboot|agent|description|net[0-9]+|virtio[0-9]+|scsi[0-9]+|ide[0-9]+):' \"\$f\" || true; done"
run_remote_save "$PVE_HOST" "${PVE_DIR}/storage-status.txt" \
    "pvesm status"
run_remote_save "$PVE_HOST" "${PVE_DIR}/storage.cfg" \
    "cat /etc/pve/storage.cfg"
run_remote_save "$PVE_HOST" "${PVE_DIR}/storage-details.txt" \
    "echo '--- DF ---'; df -hT; echo '--- VGS/LVS ---'; vgs 2>/dev/null || true; lvs -o vg_name,lv_name,lv_size,lv_attr,data_percent 2>/dev/null | head -n 60 || true; echo '--- ZPOOL ---'; zpool list -v 2>/dev/null || true; echo '--- ZFS ---'; zfs list -o name,used,avail,refer,mountpoint,compression,volblocksize 2>/dev/null | head -n 60 || true; echo '--- CEPH ---'; ceph df 2>/dev/null || true"
run_remote_save "$PVE_HOST" "${PVE_DIR}/network.txt" \
    "echo '--- /etc/network/interfaces ---'; cat /etc/network/interfaces; echo '--- IP LINK ---'; ip -br link; echo '--- IP ADDR ---'; ip -br addr; echo '--- IP ROUTE ---'; ip route; echo '--- BRIDGE VLAN ---'; bridge vlan show 2>/dev/null || true; echo '--- SPEEDS ---'; for i in /sys/class/net/*; do n=\$(basename \$i); [ -r \$i/speed ] && echo \"\$n: \$(cat \$i/speed 2>/dev/null || echo n/a)Mb/s mtu=\$(cat \$i/mtu 2>/dev/null)\"; done"
run_remote_save "$PVE_HOST" "${PVE_DIR}/sdn.txt" \
    "pvesh get /cluster/sdn/zones --output-format json-pretty 2>&1 || true; echo '--- VNETS ---'; pvesh get /cluster/sdn/vnets --output-format json-pretty 2>&1 || true"
run_remote_save "$PVE_HOST" "${PVE_DIR}/qm-pct-list.txt" \
    "echo '--- QM ---'; qm list; echo '--- PCT ---'; pct list"
run_remote_save "$PVE_HOST" "${PVE_DIR}/sample-vm-configs.txt" \
    "for f in \$(ls /etc/pve/nodes/*/qemu-server/*.conf 2>/dev/null | head -n 10); do echo \"=== \$f ===\"; grep -Ev '^(cipassword|sshkeys):' \"\$f\"; done"
run_remote_save "$PVE_HOST" "${PVE_DIR}/tools.txt" \
    "for t in qm pvesm pvesh qemu-img qemu-nbd nbd-client dd pv zstd lz4 gzip pigz mbuffer rsync socat sfdisk parted kpartx losetup e2fsck resize2fs grub-install guestfish virt-customize ssh; do printf '%-16s %s\n' \"\$t\" \"\$(command -v \$t || echo MISSING)\"; done"
run_remote_save "$PVE_HOST" "${PVE_DIR}/route-to-ganeti.txt" \
    "for h in ${GANETI_MASTER} ${PILOT_PNODE_SHORT}; do [ -z \"\$h\" ] && continue; ip=\$(getent ahostsv4 \$h \$h.gnt.ffzg.hr \$h.ffzg.hr 2>/dev/null | awk '{print \$1; exit}'); echo \"=== \$h (\$ip) ===\"; [ -n \"\$ip\" ] && ip route get \"\$ip\" || echo unresolved; done"

# ==============================================================================
# 4. Local verification summary
# ==============================================================================
log "INFO" "Inventory complete. Verification summary:"
{
    echo "Timestamp:      $TIMESTAMP"
    echo "Ganeti master:  $GANETI_MASTER ($(tr -d '\r\n' < "${GNT_DIR}/master.txt" 2>/dev/null || echo unknown))"
    echo "Ganeti nodes:   $(grep -c '|' "${GNT_DIR}/nodes.txt" 2>/dev/null || echo 0) (minus header)"
    echo "Ganeti VMs:     $(($(wc -l < "${GNT_DIR}/instances-table.txt" 2>/dev/null || echo 1) - 1))"
    echo "Pilot primary:  ${PILOT_PNODE:-unknown}"
    echo "PVE host:       $PVE_HOST"
    echo "PVE version:    $(grep '^pve-manager:' "${PVE_DIR}/pveversion.txt" 2>/dev/null || head -n 3 "${PVE_DIR}/pveversion.txt" | tr '\n' ' ')"
    echo "Output dir:     $OUT_DIR"
    echo "Files captured: $(find "$OUT_DIR" -type f | wc -l)"
} | tee "${OUT_DIR}/SUMMARY.txt"
