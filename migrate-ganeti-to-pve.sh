#!/bin/bash
# ==============================================================================
# migrate-ganeti-to-pve.sh
# Minimized-downtime Ganeti -> Proxmox VE VM migration orchestrator.
#
# Implements the approved plan in GANETI-TO-PROXMOX-PLAN.md:
#   - Usage-aware automatic PVE node & replica placement via pve-place.py
#   - Exact virtio disk, MAC, VLAN (br0002 -> tag=1; brNNNN -> tag=N, firewall=0)
#   - Full Ganeti metadata/user-data preservation in PVE description, pool, tags
#   - 2-pass block transfer (Pass 1 live LVM snapshot -> sparse PVE ZVOL;
#     offline testboot with link_down=1; Pass 2 shutdown -> 4 MiB SHA-256
#     block-delta sync + Merkle verification -> cutover + pvesr replication)
#   - Path A: offline MBR + GRUB conversion on the PVE ZVOL copy (Ganeti LV untouched)
# ==============================================================================

set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KSSH="${KSSH:-$(command -v kssh 2>/dev/null || echo /home/dpavlin/bin/kssh)}"
PLACE_PY="${SCRIPT_DIR}/pve-place.py"
BLOCKSYNC_PY="${SCRIPT_DIR}/blocksync-zvol.py"
LV_INSPECT_SH="${SCRIPT_DIR}/lv-insert-part.sh"

GANETI_MASTER="lib30"
PVE_API_HOST="r1u36"
STORAGE="zfs"
SNAP_SIZE="2G"
REPLICATION_SCHEDULE="*/15"
STREAMS=""
STREAMS_DEFAULT=4

INSTANCE_INPUT=""
PHASE=""
INIT_PVE=false
DRY_RUN=false
SKIP_INSPECT=false
SKIP_REPLICATION=false
FORCE=false
DEBUG=false

# Optional explicit overrides (empty = automatic via pve-place.py)
OVERRIDE_VMID=""
OVERRIDE_NODE=""
OVERRIDE_REPLICA=""
OVERRIDE_POOL=""
OVERRIDE_CPU=""

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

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
Usage:
  $0 --init-pve [--pve <host>] [--debug]
  $0 <instance_name> [OPTIONS]

Options:
  --phase <name>        Migration phase to execute:
                          dry-run        Inspect & print full plan (no remote writes; same as --dry-run)
                          pass1          Live LVM snapshot -> sparse ZVOL + @pass1 + Path-A GRUB
                          testboot       Start PVE VM with link_down=1 for offline boot verification
                          testboot-clean Stop PVE VM and rollback ZVOLs to @pass1
                          cutover        Shutdown Ganeti VM -> delta sync -> SHA-256 verify -> start PVE + pvesr
                          rollback       Stop PVE VM (link_down=1) and restart untouched Ganeti VM
  --dry-run             Shorthand for --phase dry-run (strictly read-only)
  --init-pve            Create PVE pools (infosl, library, research, archive, dept) and tag colors
  --ganeti <host>       Ganeti master node (default: $GANETI_MASTER)
  --pve <host>          Proxmox cluster entry node for API queries (default: $PVE_API_HOST)
  --storage <name>      Target PVE ZFS storage name (default: $STORAGE)
  --vmid <id>           Override auto-allocated VMID
  --node <pve_node>     Override auto-placed primary PVE node
  --replica <pve_node>  Override auto-placed pvesr replica node ('none' to disable)
  --pool <pool>         Override auto-selected PVE pool (infosl|library|research|archive|dept)
  --cpu <type>          Override QEMU CPU type (default: x86-64-v2-AES)
  --snap-size <size>    Ganeti LVM COW snapshot size for Pass 1 (default: $SNAP_SIZE)
  --streams <N>         Parallel SSH streams with strict sequential ZVOL write (default: $STREAMS)
  --skip-inspect        Skip read-only LVM snapshot guest inspection on disk0
  --skip-replication    Skip pvesr ZFS replication setup during cutover
  --force               Allow overwriting existing ZVOLs during pass1
  --debug, -v           Enable verbose debug logging
  --help, -h            Show this help message
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --init-pve)         INIT_PVE=true; shift ;;
        --phase)            PHASE="$2"; shift 2 ;;
        --dry-run)          DRY_RUN=true; PHASE="dry-run"; shift ;;
        --ganeti)           GANETI_MASTER="$2"; shift 2 ;;
        --pve)              PVE_API_HOST="$2"; shift 2 ;;
        --storage)          STORAGE="$2"; shift 2 ;;
        --vmid)             OVERRIDE_VMID="$2"; shift 2 ;;
        --node)             OVERRIDE_NODE="$2"; shift 2 ;;
        --replica)          OVERRIDE_REPLICA="$2"; shift 2 ;;
        --pool)             OVERRIDE_POOL="$2"; shift 2 ;;
        --cpu)              OVERRIDE_CPU="$2"; shift 2 ;;
        --snap-size)        SNAP_SIZE="$2"; shift 2 ;;
        --streams)          STREAMS="$2"; shift 2 ;;
        --skip-inspect)     SKIP_INSPECT=true; shift ;;
        --skip-replication) SKIP_REPLICATION=true; shift ;;
        --force)            FORCE=true; shift ;;
        --debug|-v)         DEBUG=true; shift ;;
        --help|-h)          usage ;;
        -*)                 die "Unknown option: $1" ;;
        *)
            [[ -z "$INSTANCE_INPUT" ]] || die "Unexpected extra positional arg: $1"
            INSTANCE_INPUT="$1"; shift ;;
    esac
done

[[ -x "$KSSH" ]] || die "kssh not executable at: $KSSH"
[[ -x "$PLACE_PY" ]] || die "pve-place.py missing or not executable: $PLACE_PY"
[[ -x "$BLOCKSYNC_PY" ]] || die "blocksync-zvol.py missing or not executable: $BLOCKSYNC_PY"

ssh_run() {
    local host="$1"; shift
    debug "SSH root@${host}: $*"
    "$KSSH" "${SSH_OPTS[@]}" "root@${host}" "$@"
}

# Default to 1 stream on oscar (1GbE LACP layer3+4 avoids 4-stream microburst retransmits)
if [[ -z "$STREAMS" ]]; then
    case "$GANETI_MASTER" in
        r1u28*|r1u30*|r1u32*|oscar*) STREAMS=1 ;;
        *) STREAMS="$STREAMS_DEFAULT" ;;
    esac
fi

# ==============================================================================
# One-time PVE cluster preparation (--init-pve)
# ==============================================================================
init_pve_cluster() {
    log "INFO" "Initializing Proxmox VE pools and tag styles via root@${PVE_API_HOST}..."

    local existing_pools
    existing_pools="$(ssh_run "$PVE_API_HOST" "pvesh get /pools --output-format json" | python3 -c 'import sys,json; print(" ".join(p["poolid"] for p in json.load(sys.stdin)))')"
    debug "Existing PVE pools: ${existing_pools:-none}"

    local pool comment
    for entry in \
        "infosl:Core IT & infosl-managed infrastructure VMs (migrated from Ganeti)" \
        "library:Library, Koha, vbz, rot13.org VMs (migrated from Ganeti)" \
        "research:Departmental & faculty user-owned VMs (migrated from Ganeti)" \
        "archive:Stopped / legacy archival VMs (Ganeti ADMIN_down holds)" \
        "dept:Departmental & application VMs (migrated from oscar Ganeti)"; do
        pool="${entry%%:*}"
        comment="${entry#*:}"
        if [[ " $existing_pools " == *" $pool "* ]]; then
            log "INFO" "  Pool '$pool' already exists."
        else
            log "INFO" "  Creating pool '$pool'..."
            ssh_run "$PVE_API_HOST" "pvesh create /pools --poolid '$pool' --comment '$comment'"
        fi
    done

    # Grant @infosl group PVEVMAdmin on /pool/infosl (if group exists)
    if ssh_run "$PVE_API_HOST" "pvesh get /access/groups/infosl >/dev/null 2>&1"; then
        log "INFO" "  Ensuring ACL: @infosl -> PVEVMAdmin on /pool/infosl"
        ssh_run "$PVE_API_HOST" "pvesh set /access/acl --path /pool/infosl --groups infosl --roles PVEVMAdmin"
    fi

    # Configure tag color map (non-destructive: sets color-map & preserves allowed-tags)
    local color_map="from-ganeti:0066CC:FFFFFF;g-infosl:D9534F:FFFFFF;u-dpavlin:2E7D32:FFFFFF;os-linux:455A64:FFFFFF;os-windows:0078D7:FFFFFF;arch-i386:EF6C00:FFFFFF;path-a-grub:8E24AA:FFFFFF;ha-critical:C62828:FFFFFF;admin-down:757575:FFFFFF"
    log "INFO" "  Configuring PVE cluster tag-style color-map..."
    ssh_run "$PVE_API_HOST" "pvesh set /cluster/options --tag-style 'color-map=${color_map},ordering=config,shape=full'"

    log "INFO" "Verification: PVE pools now configured:"
    ssh_run "$PVE_API_HOST" "pvesh get /pools --output-format json-pretty"
}

if [[ "$INIT_PVE" == true ]]; then
    init_pve_cluster
    [[ -n "$INSTANCE_INPUT" ]] || exit 0
fi

[[ -n "$INSTANCE_INPUT" ]] || usage
[[ -n "$PHASE" ]] || die "Specify --dry-run or --phase <pass1|testboot|testboot-clean|cutover|rollback>"

# ==============================================================================
# Discovery, Backup Capture, and Automatic Placement
# ==============================================================================
resolve_and_plan() {
    log "INFO" "Resolving Ganeti instance '${INSTANCE_INPUT}' on master root@${GANETI_MASTER}..."

    local tmp_info
    tmp_info="$(ssh_run "$GANETI_MASTER" "gnt-instance info --static '$INSTANCE_INPUT'" || true)"
    [[ -n "$tmp_info" ]] || die "Instance '$INSTANCE_INPUT' not found on Ganeti master '$GANETI_MASTER'."

    INSTANCE_FQDN="$(printf '%s\n' "$tmp_info" | awk -F'Instance name: ' '/^- Instance name:/ {print $2; exit}' | awk '{print $1}')"
    SHORT_NAME="${INSTANCE_FQDN%%.*}"
    WORK_DIR="${SCRIPT_DIR}/remote/migrations/${SHORT_NAME}"
    mkdir -p "$WORK_DIR"

    printf '%s\n' "$tmp_info" > "${WORK_DIR}/gnt-instance-info.txt"
    ssh_run "$GANETI_MASTER" "gnt-instance list-tags '$INSTANCE_FQDN'" > "${WORK_DIR}/gnt-instance-tags.txt"
    ssh_run "$GANETI_MASTER" "gnt-instance list --no-headers --separator='|' -o name,status,pnode,snodes,os,oper_vcpus,oper_ram,disk_template,disk.count,disk.sizes,nic.count,nic.macs,nic.links,nic.modes,hv/kernel_path,hv/initrd_path,hv/root_path,hv/cpu_type,tags '$INSTANCE_FQDN'" > "${WORK_DIR}/gnt-instance-row.txt"

    # Fetch live Proxmox cluster resources & replication state for automatic placement
    log "INFO" "Querying live Proxmox cluster state via root@${PVE_API_HOST}..."
    ssh_run "$PVE_API_HOST" "pvesh get /cluster/resources --output-format json-pretty" > "${WORK_DIR}/pve-resources.json"
    ssh_run "$PVE_API_HOST" "pvesh get /cluster/replication --output-format json-pretty 2>/dev/null || echo '[]'" > "${WORK_DIR}/pve-replication.json"

    # Parse Ganeti metadata using Python into shell-safe key=value pairs
    local parsed
    parsed="$(python3 - "${WORK_DIR}/gnt-instance-info.txt" "${WORK_DIR}/gnt-instance-tags.txt" "${WORK_DIR}/gnt-instance-row.txt" <<'PY'
import re, sys, shlex

info_path, tags_path, row_path = sys.argv[1:4]
with open(info_path) as f:
    txt = f.read()
with open(tags_path) as f:
    tags = [l.strip() for l in f if l.strip()]
with open(row_path) as f:
    row = f.read().strip().split("|")

# row: 0=name,1=status,2=pnode,3=snodes,4=os,5=oper_vcpus,6=oper_ram,7=tmpl,8=dcount,9=dsizes,10=ncount,11=macs,12=links,13=modes,14=kpath,15=ipath,16=rpath,17=cputype,18=tags
status = row[1]
pnode = row[2]
snodes = row[3]
os_name = row[4]
disk_sizes = [int(x) for x in row[9].split(",") if x.isdigit()]
nic_macs = [x.upper() for x in row[11].split(",") if x]
nic_links = [x for x in row[12].split(",") if x]
kpath = row[14]
ipath = row[15]
rpath = row[16]
gnt_cpu = row[17]

def rx(pattern, default=""):
    m = re.search(pattern, txt, re.M)
    return m.group(1).strip() if m else default

uuid = rx(r"^\s+UUID:\s+(\S+)")
serial = rx(r"^\s+Serial number:\s+(\S+)")
ctime = rx(r"^\s+Creation time:\s+(.+)")
mtime = rx(r"^\s+Modification time:\s+(.+)")
vcpus = rx(r"^\s+vcpus:\s+(?:default \()?(\d+)", "1")
maxmem = rx(r"^\s+maxmem:\s+(?:default \()?(\d+)", "1024")
minmem = rx(r"^\s+minmem:\s+(?:default \()?(\d+)", maxmem)
img_id = rx(r"^\s+img_id:\s+(\S+)")
os_family = "windows" if ("windows" in img_id.lower() or "windows" in txt.lower() and "OSFAMILY" in txt) else "linux"

# Extract data LVs (ignore _meta)
lvs = [m.group(1) for m in re.finditer(r"^\s+logical_id:\s+(\S+)", txt, re.M) if not m.group(1).endswith("_meta")]

# Map ostype
ostype = "l26"
localtime = "0"
if os_family == "windows":
    localtime = "1"
    if "2k3" in img_id.lower() or "2003" in img_id.lower():
        ostype = "wxp"
    elif "2012" in img_id.lower():
        ostype = "win8"
    else:
        ostype = "win10"

# Pool classification
OSCAR_INFOSL = {
    "syslog", "ovpn.ffzg.hr", "influx", "smokeping.dhcp.ffzg.hr",
    "webmail2", "mudrac2", "ws2", "ws3", "mu", "static", "inf",
    "k-kopirke", "bbbstat",
}
OSCAR_LIBRARY = {"koha.ffzg.hr"}
OSCAR_DEPT = {
    "a1.ffzg.unizg.hr", "a2-on-ssd", "caponeu", "erjecnik",
    "exppsi.dhcp.ffzg.hr", "faust", "hra1-backup", "isvu-potvrde",
    "kappa.ffzg.hr", "kineziologija", "limesurvey", "odin.ffzg.hr",
    "omp.dhcp.ffzg.hr", "praksa", "psi", "scalestat", "seedsproject",
    "vsefer.dhcp.ffzg.hr", "zzl", "zzltest",
}
if status != "running":
    pool = "archive"
elif row[0] in OSCAR_INFOSL or "ganetimgr:group:infosl" in tags:
    pool = "infosl"
elif row[0] in OSCAR_LIBRARY:
    pool = "library"
elif row[0] in OSCAR_DEPT:
    pool = "dept"
elif "ganetimgr:user:dpavlin" in tags:
    pool = "library"
else:
    pool = "research"

# Map tags to PVE syntax [a-z0-9-_+.]
pve_tags = ["from-ganeti"]
for t in tags:
    if t.startswith("ganetimgr:group:"):
        pve_tags.append("g-" + re.sub(r"[^a-z0-9._+-]", "-", t.split(":", 2)[2].lower()))
    elif t.startswith("ganetimgr:user:"):
        pve_tags.append("u-" + re.sub(r"[^a-z0-9._+-]", "-", t.split(":", 2)[2].lower()))
pve_tags.append("os-" + os_family)
if status != "running":
    pve_tags.append("admin-down")
if row[0] in ("dns01.net.ffzg.hr", "deenes.ffzg.hr", "aai.net.ffzg.hr", "dot1x.net.ffzg.hr", "black.ffzg.hr", "xle.ffzg.hr", "mx01.ffzg.hr"):
    pve_tags.append("ha-critical")

# Map bridges -> VLAN tags (br0002 -> tag=1, brNNNN -> tag=int(NNNN))
nic_specs = []
for idx, (mac, br) in enumerate(zip(nic_macs, nic_links)):
    if br == "br0002":
        vlan = 1
    else:
        m = re.match(r"^br0*(\d+)$", br)
        if not m:
            raise SystemExit("Unsupported Ganeti bridge name: {}".format(br))
        vlan = int(m.group(1))
    nic_specs.append("{}|{}|{}".format(idx, mac, vlan))

kv = {
    "GNT_STATUS": status,
    "GNT_PNODE": pnode,
    "GNT_PNODE_SHORT": pnode.split(".")[0],
    "GNT_SNODE": snodes,
    "GNT_OS": os_name,
    "GNT_OS_FAMILY": os_family,
    "GNT_IMG_ID": img_id,
    "GNT_UUID": uuid,
    "GNT_SERIAL": serial,
    "GNT_CTIME": ctime,
    "GNT_MTIME": mtime,
    "GNT_VCPUS": vcpus,
    "GNT_MAXMEM": maxmem,
    "GNT_MINMEM": minmem,
    "GNT_DISK_COUNT": str(len(disk_sizes)),
    "GNT_DISK_SIZES_CSV": ",".join(str(x) for x in disk_sizes),
    "GNT_DISK_TOTAL_MB": str(sum(disk_sizes)),
    "GNT_LVS_CSV": ",".join(lvs),
    "GNT_NIC_COUNT": str(len(nic_specs)),
    "GNT_NIC_SPECS_CSV": ",".join(nic_specs),
    "GNT_KERNEL_PATH": kpath,
    "GNT_INITRD_PATH": ipath,
    "GNT_ROOT_PATH": rpath,
    "GNT_CPU_TYPE": gnt_cpu,
    "GNT_TAGS_CSV": ",".join(tags),
    "PVE_OSTYPE": ostype,
    "PVE_LOCALTIME": localtime,
    "PVE_AUTO_POOL": pool,
    "PVE_BASE_TAGS": ";".join(dict.fromkeys(pve_tags)),
}
for k, v in kv.items():
    print("{}={}".format(k, shlex.quote(v)))
PY
)"
    eval "$parsed"

    # Optional read-only LVM snapshot guest inspection on disk0 (Linux VMs only)
    INSPECT_PART_STATUS="unknown"
    INSPECT_NEWEST_KERNEL="unknown"
    INSPECT_HAS_GRUB_I386="unknown"
    INSPECT_HAS_GRUB_CFG="unknown"
    INSPECT_HAS_INSMOD_MSDOS="unknown"
    INSPECT_OS_PRETTY="unknown"
    INSPECT_FS_USED="unknown"
    INSPECT_FS_PCT="unknown"
    INSPECT_NET_IFACES=""
    NEED_PATH_A="false"
    PATH_A_ACTION="none"
    PVE_NET_PCI_ARGS=""

    if [[ "$GNT_OS_FAMILY" == "linux" && "$SKIP_INSPECT" == false && -f "$LV_INSPECT_SH" ]]; then
        local first_lv="${GNT_LVS_CSV%%,*}"
        if [[ -n "$first_lv" ]]; then
            log "INFO" "Running read-only LVM snapshot inspection on ${GNT_PNODE_SHORT}:/dev/${first_lv}..."
            local dbg_f=""
            [[ "$DEBUG" == true ]] && dbg_f="--debug"
            if cat "$LV_INSPECT_SH" | "$KSSH" "${SSH_OPTS[@]}" "root@${GNT_PNODE_SHORT}" "sh -s -- --dry-run --snap-size ${SNAP_SIZE} ${dbg_f} /dev/${first_lv}" > "${WORK_DIR}/lvm-inspect-disk0.txt" 2> "${WORK_DIR}/lvm-inspect-disk0.err"; then
                rm -f "${WORK_DIR}/lvm-inspect-disk0.err"
            else
                log "WARN" "Snapshot inspection failed (see ${WORK_DIR}/lvm-inspect-disk0.err); continuing with Ganeti metadata."
            fi
        fi
    fi

    if [[ -f "${WORK_DIR}/lvm-inspect-disk0.txt" ]]; then
        while IFS='=' read -r k v; do
            case "$k" in
                INSPECT_PART_STATUS|INSPECT_NEWEST_KERNEL|INSPECT_HAS_GRUB_I386|INSPECT_HAS_GRUB_CFG|INSPECT_HAS_INSMOD_MSDOS|INSPECT_OS_PRETTY|INSPECT_FS_USED|INSPECT_FS_PCT|INSPECT_NET_IFACES)
                    printf -v "$k" '%s' "$v" ;;
            esac
        done < "${WORK_DIR}/lvm-inspect-disk0.txt"
    fi

    # Auto-pin netN PCI slots when guest uses systemd predictable ens<4..9> names
    # (Ganeti QEMU puts net0 at 0x5 -> ens5, whereas Proxmox default is 0x12 -> ens18)
    if [[ "$GNT_OS_FAMILY" == "linux" && -n "$INSPECT_NET_IFACES" ]]; then
        local _ens_slots=() _tok _slot _nidx=0
        IFS=',' read -ra _if_list <<< "$INSPECT_NET_IFACES"
        for _tok in "${_if_list[@]}"; do
            if [[ "$_tok" =~ ^ens([4-9])$ ]]; then
                _ens_slots+=( "${BASH_REMATCH[1]}" )
            fi
        done
        if [[ "${#_ens_slots[@]}" -gt 0 ]]; then
            for _slot in "${_ens_slots[@]}"; do
                PVE_NET_PCI_ARGS+="${PVE_NET_PCI_ARGS:+ }-set device.net${_nidx}.addr=0x$(printf '%x' "$_slot")"
                _nidx=$((_nidx + 1))
            done
            log "INFO" "Detected systemd predictable NIC(s) (${INSPECT_NET_IFACES}); pinning PVE PCI args: ${PVE_NET_PCI_ARGS}"
        fi
    fi

    # Detect Path A need (host-kernel, unpartitioned, or missing grub.cfg)
    # Note: Debian 5/6 (GRUB 1.97/1.98) stores core.img in /boot/grub/core.img
    # rather than /boot/grub/i386-pc/core.img, so do not trigger Path A on VMs
    # already booting an internal kernel with an existing partition table & grub.cfg.
    if [[ "$GNT_OS_FAMILY" == "linux" ]]; then
        if [[ "$INSPECT_PART_STATUS" == "unpartitioned" ]] || [[ "$INSPECT_PART_STATUS" != partitioned* && -n "$GNT_KERNEL_PATH" && "$GNT_ROOT_PATH" == "/dev/vda" ]]; then
            NEED_PATH_A="true"
            PATH_A_ACTION="partition-and-grub"
        elif [[ -n "$GNT_KERNEL_PATH" ]] || [[ "$INSPECT_HAS_GRUB_CFG" == "0" ]]; then
            NEED_PATH_A="true"
            PATH_A_ACTION="grub-only"
        fi
    fi

    # Finalize pool & tags
    TARGET_POOL="${OVERRIDE_POOL:-$PVE_AUTO_POOL}"
    PVE_TAGS="$PVE_BASE_TAGS"
    if [[ "$INSPECT_NEWEST_KERNEL" == *"-686"* ]]; then
        PVE_TAGS="${PVE_TAGS};arch-i386"
    fi
    if [[ "$NEED_PATH_A" == "true" ]]; then
        PVE_TAGS="${PVE_TAGS};path-a-grub"
    fi

    # Check if VM already exists in saved plan or on PVE (for testboot/cutover/rollback reuse!)
    local existing_vmid="" existing_node=""
    read -r existing_vmid existing_node < <(python3 - "${WORK_DIR}/pve-resources.json" "$INSTANCE_FQDN" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    res = json.load(f)
for r in res:
    if r.get("type") == "qemu" and r.get("name") == sys.argv[2]:
        print(r["vmid"], r["node"])
        break
PY
) || true

    # Automatic placement via pve-place.py
    local stopped_flag=""
    [[ "$GNT_STATUS" != "running" ]] && stopped_flag="--stopped"
    local dbg_py=""
    [[ "$DEBUG" == true ]] && dbg_py="--debug"
    local pin_primary="${OVERRIDE_NODE:-$existing_node}"
    local -a pin_args=()
    [[ -n "$pin_primary" ]] && pin_args=(--pin-primary "$pin_primary")

    local place_out
    place_out="$("$PLACE_PY" \
        --resources "${WORK_DIR}/pve-resources.json" \
        --replication "${WORK_DIR}/pve-replication.json" \
        --storage "$STORAGE" \
        --vm "$INSTANCE_FQDN" \
        --vcpus "$GNT_VCPUS" \
        --ram-mb "$GNT_MAXMEM" \
        --disk-mb "$GNT_DISK_TOTAL_MB" \
        --pool "$TARGET_POOL" \
        "${pin_args[@]}" \
        $stopped_flag $dbg_py)"

    local PLACE_VMID="" PLACE_PRIMARY="" PLACE_REPLICA=""
    PLACE_SCORES=""
    eval "$place_out"

    if [[ -n "$existing_vmid" && "$PHASE" != "dry-run" && "$PHASE" != "pass1" ]]; then
        TARGET_VMID="${OVERRIDE_VMID:-$existing_vmid}"
        TARGET_NODE="${OVERRIDE_NODE:-$existing_node}"
    else
        TARGET_VMID="${OVERRIDE_VMID:-${existing_vmid:-$PLACE_VMID}}"
        TARGET_NODE="${OVERRIDE_NODE:-${existing_node:-$PLACE_PRIMARY}}"
    fi

    if [[ "$OVERRIDE_REPLICA" == "none" ]]; then
        REPLICA_NODE=""
    else
        REPLICA_NODE="${OVERRIDE_REPLICA:-$PLACE_REPLICA}"
        if [[ "$REPLICA_NODE" == "$TARGET_NODE" ]]; then
            REPLICA_NODE="$PLACE_PRIMARY"
            [[ "$REPLICA_NODE" == "$TARGET_NODE" ]] && REPLICA_NODE=""
        fi
    fi

    TARGET_CPU="${OVERRIDE_CPU:-x86-64-v2-AES}"
    TARGET_ONBOOT=0
    [[ "$GNT_STATUS" == "running" ]] && TARGET_ONBOOT=1
    TARGET_BALLOON=0
    if [[ "$GNT_MINMEM" -lt "$GNT_MAXMEM" ]]; then
        TARGET_BALLOON="$GNT_MINMEM"
    fi

    # Save resolved plan locally
    cat > "${WORK_DIR}/plan.env" <<EOF
INSTANCE_FQDN='$INSTANCE_FQDN'
SHORT_NAME='$SHORT_NAME'
GNT_STATUS='$GNT_STATUS'
GNT_PNODE='$GNT_PNODE'
GNT_PNODE_SHORT='$GNT_PNODE_SHORT'
GNT_SNODE='$GNT_SNODE'
GNT_UUID='$GNT_UUID'
GNT_OS='$GNT_OS'
GNT_OS_FAMILY='$GNT_OS_FAMILY'
GNT_VCPUS='$GNT_VCPUS'
GNT_MAXMEM='$GNT_MAXMEM'
GNT_MINMEM='$GNT_MINMEM'
GNT_DISK_COUNT='$GNT_DISK_COUNT'
GNT_DISK_SIZES_CSV='$GNT_DISK_SIZES_CSV'
GNT_DISK_TOTAL_MB='$GNT_DISK_TOTAL_MB'
GNT_LVS_CSV='$GNT_LVS_CSV'
GNT_NIC_COUNT='$GNT_NIC_COUNT'
GNT_NIC_SPECS_CSV='$GNT_NIC_SPECS_CSV'
TARGET_VMID='$TARGET_VMID'
TARGET_NODE='$TARGET_NODE'
REPLICA_NODE='$REPLICA_NODE'
TARGET_POOL='$TARGET_POOL'
TARGET_CPU='$TARGET_CPU'
TARGET_ONBOOT='$TARGET_ONBOOT'
TARGET_BALLOON='$TARGET_BALLOON'
PVE_OSTYPE='$PVE_OSTYPE'
PVE_LOCALTIME='$PVE_LOCALTIME'
PVE_TAGS='$PVE_TAGS'
NEED_PATH_A='$NEED_PATH_A'
PATH_A_ACTION='$PATH_A_ACTION'
PLACE_SCORES='$PLACE_SCORES'
EOF
}

build_description() {
    local cluster_fqdn="cluster.gnt.ffzg.hr"
    case "$GANETI_MASTER" in
        r1u28*|r1u30*|r1u32*|oscar*) cluster_fqdn="oscar.gnt.ffzg.hr" ;;
    esac
    cat <<EOF
Migrated from Ganeti cluster \`${cluster_fqdn}\`
- **Original FQDN:** \`${INSTANCE_FQDN}\`
- **Ganeti UUID:** \`${GNT_UUID}\` (serial \`${GNT_SERIAL}\`)
- **Created / Modified:** \`${GNT_CTIME}\` / \`${GNT_MTIME}\`
- **Original Nodes:** primary \`${GNT_PNODE}\`, secondary \`${GNT_SNODE}\`
- **Original OS:** \`${GNT_OS}\`${GNT_IMG_ID:+ (img_id: \`${GNT_IMG_ID}\`)}${INSPECT_OS_PRETTY:+ | guest: \`${INSPECT_OS_PRETTY}\`}
- **Original Disks (MiB):** \`${GNT_DISK_SIZES_CSV}\` (\`${GNT_LVS_CSV}\`)
- **Original Ganeti Tags:** \`${GNT_TAGS_CSV:-none}\`
- **Original Hypervisor:** kernel=\`${GNT_KERNEL_PATH:-vm-internal}\` root=\`${GNT_ROOT_PATH}\` cpu=\`${GNT_CPU_TYPE:-default}\`
- **Path A Conversion:** \`${PATH_A_ACTION}\`
- **Migration Timestamp:** \`$(date '+%Y-%m-%dT%H:%M:%S%z')\`
EOF
}

print_plan_summary() {
    echo "=============================================================================="
    echo " GANETI -> PROXMOX MIGRATION PLAN (${PHASE})"
    echo "=============================================================================="
    echo " Source Instance:   ${INSTANCE_FQDN} (${GNT_STATUS})"
    echo " Ganeti Nodes:      primary=${GNT_PNODE} | secondary=${GNT_SNODE}"
    echo " Target PVE VM:     VMID=${TARGET_VMID} on ${TARGET_NODE} (pvesr replica: ${REPLICA_NODE:-none})"
    echo " Placement Scores:  ${PLACE_SCORES}"
    echo " Pool & Tags:       pool=${TARGET_POOL} | tags=${PVE_TAGS}"
    echo " Compute:           vcpus=${GNT_VCPUS} | memory=${GNT_MAXMEM} MiB (balloon=${TARGET_BALLOON} MiB) | cpu=${TARGET_CPU}"
    echo " OS & Boot:         ostype=${PVE_OSTYPE} | bios=seabios | localtime=${PVE_LOCALTIME} | onboot=${TARGET_ONBOOT}"
    echo " Guest Snapshot:    os='${INSPECT_OS_PRETTY}' | kernel='${INSPECT_NEWEST_KERNEL}' | part='${INSPECT_PART_STATUS}' | used=${INSPECT_FS_USED} (${INSPECT_FS_PCT})"
    echo " Path A Action:     ${PATH_A_ACTION} (NEED_PATH_A=${NEED_PATH_A})"
    echo " Disks (${GNT_DISK_COUNT}, total ${GNT_DISK_TOTAL_MB} MiB):"
    IFS=',' read -ra _dsizes <<< "$GNT_DISK_SIZES_CSV"
    IFS=',' read -ra _lvs <<< "$GNT_LVS_CSV"
    for i in "${!_dsizes[@]}"; do
        echo "   virtio${i}: ${STORAGE}:vm-${TARGET_VMID}-disk-${i} (${_dsizes[$i]}M, iothread=1,discard=on) <- /dev/${_lvs[$i]}"
    done
    echo " NICs (${GNT_NIC_COUNT}, firewall=0):"
    IFS=',' read -ra _nics <<< "$GNT_NIC_SPECS_CSV"
    for spec in "${_nics[@]}"; do
        IFS='|' read -r nidx nmac nvlan <<< "$spec"
        echo "   net${nidx}: virtio=${nmac},bridge=vmbr0,tag=${nvlan},firewall=0"
    done
    echo " Local Archive:     ${WORK_DIR}"
    echo "=============================================================================="
}

# ==============================================================================
# Path A: Offline MBR + GRUB conversion on PVE ZVOL (leaves Ganeti LV untouched)
# ==============================================================================
run_path_a_on_zvol() {
    local zvol_name="vm-${TARGET_VMID}-disk-0"
    local zvol_ds="${STORAGE}/${zvol_name}"
    local zvol_dev="/dev/zvol/${zvol_ds}"

    log "INFO" "Running Path A (${PATH_A_ACTION}) on ${TARGET_NODE}:${zvol_dev}..."
    ssh_run "$TARGET_NODE" "zfs destroy '${zvol_ds}@pre-grub' 2>/dev/null || true; zfs snapshot '${zvol_ds}@pre-grub'"

    # Pre-stage Ganeti host kernel/initrd onto target PVE node if Ganeti booted
    # with an external kernel_path (used only if guest /boot lacks vmlinuz-*).
    local host_boot_stage="/tmp/mig-host-boot-${TARGET_VMID}"
    ssh_run "$TARGET_NODE" "rm -rf '${host_boot_stage}'"
    if [[ -n "$GNT_KERNEL_PATH" ]]; then
        local k_real i_real k_base i_base
        k_real="$(ssh_run "$GNT_PNODE_SHORT" "readlink -f '${GNT_KERNEL_PATH}' 2>/dev/null || echo '${GNT_KERNEL_PATH}'")"
        k_base="$(basename "$k_real")"
        mkdir -p "${WORK_DIR}/host-boot"
        if [[ ! -s "${WORK_DIR}/host-boot/${k_base}" ]]; then
            log "DEBUG" "Caching Ganeti host kernel ${GNT_PNODE_SHORT}:${k_real} -> ${WORK_DIR}/host-boot/${k_base}"
            ssh_run "$GNT_PNODE_SHORT" "cat '${k_real}'" > "${WORK_DIR}/host-boot/${k_base}"
        fi
        ssh_run "$TARGET_NODE" "mkdir -p '${host_boot_stage}' && cat > '${host_boot_stage}/${k_base}'" < "${WORK_DIR}/host-boot/${k_base}"
        if [[ -n "$GNT_INITRD_PATH" ]]; then
            i_real="$(ssh_run "$GNT_PNODE_SHORT" "readlink -f '${GNT_INITRD_PATH}' 2>/dev/null || echo '${GNT_INITRD_PATH}'")"
            i_base="$(basename "$i_real")"
            if [[ ! -s "${WORK_DIR}/host-boot/${i_base}" ]]; then
                log "DEBUG" "Caching Ganeti host initrd ${GNT_PNODE_SHORT}:${i_real} -> ${WORK_DIR}/host-boot/${i_base}"
                ssh_run "$GNT_PNODE_SHORT" "cat '${i_real}'" > "${WORK_DIR}/host-boot/${i_base}"
            fi
            ssh_run "$TARGET_NODE" "cat > '${host_boot_stage}/${i_base}'" < "${WORK_DIR}/host-boot/${i_base}"
        fi
    fi

    # Shared remote helper snippet: installs GRUB via guest chroot if available,
    # otherwise falls back to Proxmox host grub-install.real (--target=i386-pc)
    # and generates a clean serial+VGA /boot/grub/grub.cfg.
    local grub_install_snippet
    read -r -d '' grub_install_snippet <<'GRUB_EOF' || true
install_grub_on_mnt() {
    local mnt="$1"
    local loop_dev="$2"
    local stage_dir="$3"

    # Populate /boot with staged Ganeti host kernel if guest has no vmlinuz-*
    # or only has an ancient 2.6.* kernel while Ganeti booted a newer host kernel.
    local need_stage_kernel=0
    if ! ls "$mnt"/boot/vmlinuz-* >/dev/null 2>&1; then
        need_stage_kernel=1
    elif [ -d "$stage_dir" ] && ls "$stage_dir"/vmlinuz-* >/dev/null 2>&1; then
        local guest_newest
        guest_newest="$(basename "$(ls -1v "$mnt"/boot/vmlinuz-* | tail -n 1)")"
        case "$guest_newest" in
            vmlinuz-2.*) need_stage_kernel=1 ;;
        esac
    fi
    if [ "$need_stage_kernel" -eq 1 ]; then
        if [ -d "$stage_dir" ] && ls "$stage_dir"/vmlinuz-* >/dev/null 2>&1; then
            echo "[path-a] Copying staged Ganeti host kernel/initrd into guest /boot..."
            mkdir -p "$mnt/boot"
            cp -av "$stage_dir"/* "$mnt/boot/"
        else
            echo "[path-a] FATAL: No bootable vmlinuz-* found in guest /boot and no staged host kernel!" >&2
            return 1
        fi
    fi

    local use_guest_grub=0
    if [ -x "$mnt/usr/sbin/grub-install" ] && [ -x "$mnt/usr/sbin/update-grub" ]; then
        if chroot "$mnt" /usr/sbin/grub-install --version 2>&1 | grep -qE 'GRUB\) 2\.'; then
            use_guest_grub=1
        else
            echo "[path-a] Guest grub-install is legacy GRUB 0.9x/1.9x; using Proxmox host grub-install.real (2.06) instead..."
        fi
    fi

    # Preserve legacy eth0/eth1 naming when guest /etc/network/interfaces expects eth*
    # (switching from Ganeti host kernel 3.16 to Debian 9+/12 kernel 4.9+/6.1+ would
    # otherwise rename eth0 -> ens18 under systemd predictable naming).
    local extra_kargs=""
    if grep -qhE '^\s*(auto|allow-hotplug|iface)\s+eth[0-9]+' "$mnt/etc/network/interfaces" "$mnt/etc/network/interfaces.d/"* 2>/dev/null; then
        extra_kargs="net.ifnames=0 biosdevname=0"
        echo "[path-a] Guest expects eth* interface names -> adding '${extra_kargs}' to GRUB cmdline"
        if [ -f "$mnt/etc/default/grub" ] && ! grep -q 'net.ifnames=0' "$mnt/etc/default/grub"; then
            echo 'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX net.ifnames=0 biosdevname=0"' >> "$mnt/etc/default/grub"
        fi
    fi

    if [ "$use_guest_grub" -eq 1 ]; then
        echo "[path-a] Using guest chroot grub-install + update-grub..."
        mount --bind /dev "$mnt/dev"
        mount --bind /dev/pts "$mnt/dev/pts"
        mount --bind /proc "$mnt/proc"
        mount --bind /sys "$mnt/sys"
        [ -d "$mnt/run" ] && mount --bind /run "$mnt/run"

        if chroot "$mnt" /usr/sbin/grub-install --help 2>&1 | grep -q -- '--target'; then
            chroot "$mnt" /usr/sbin/grub-install --target=i386-pc "$loop_dev"
        else
            chroot "$mnt" /usr/sbin/grub-install --no-floppy "$loop_dev"
        fi
        rm -f "$mnt/boot/grub/device.map"
        chroot "$mnt" /usr/bin/env GRUB_DISABLE_OS_PROBER=true /usr/sbin/update-grub

        # Old Debian 8 chroot grub-probe can miss loop0p1 partition table and omit part_msdos
        if [ -f "$mnt/boot/grub/i386-pc/core.img" ] && ! grep -q 'insmod part_msdos' "$mnt/boot/grub/grub.cfg"; then
            echo "[path-a] Guest chroot update-grub omitted 'insmod part_msdos' (old grub-probe on loop device); falling back to Proxmox host grub-install.real (2.06)..."
            use_guest_grub=0
        fi
    fi

    if [ "$use_guest_grub" -eq 0 ]; then
        echo "[path-a] Using Proxmox host grub-install.real (i386-pc)..."
        local grub_bin="/usr/sbin/grub-install.real"
        [ -x "$grub_bin" ] || grub_bin="/usr/sbin/grub-install"
        mkdir -p "$mnt/boot/grub"
        rm -f "$mnt/boot/grub/device.map"
        if ! "$grub_bin" --target=i386-pc --boot-directory="$mnt/boot" --recheck "$loop_dev"; then
            echo "[path-a] Retrying host grub-install with --force (small MBR gap)..."
            "$grub_bin" --target=i386-pc --boot-directory="$mnt/boot" --recheck --force "$loop_dev"
        fi

        local root_uuid vmlinuz_path vmlinuz_base kver initrd_base=""
        root_uuid="$(blkid -s UUID -o value "${loop_dev}p1")"
        vmlinuz_path="$(ls -1v "$mnt"/boot/vmlinuz-* | tail -n 1)"
        vmlinuz_base="$(basename "$vmlinuz_path")"
        kver="${vmlinuz_base#vmlinuz-}"
        if [ -f "$mnt/boot/initrd.img-${kver}" ]; then
            initrd_base="initrd.img-${kver}"
        elif ls "$mnt"/boot/initrd.img-* >/dev/null 2>&1; then
            initrd_base="$(basename "$(ls -1v "$mnt"/boot/initrd.img-* | tail -n 1)")"
        fi

        echo "[path-a] Generating /boot/grub/grub.cfg (UUID=${root_uuid} kernel=${vmlinuz_base} initrd=${initrd_base:-none})..."
        {
            echo "serial --unit=0 --speed=38400 --word=8 --parity=no --stop=1"
            echo "terminal_input console serial"
            echo "terminal_output console serial"
            echo "set default=0"
            echo "set timeout=3"
            echo ""
            echo "menuentry 'Debian GNU/Linux (${kver})' {"
            echo "    insmod part_msdos"
            echo "    insmod ext2"
            echo "    search --no-floppy --fs-uuid --set=root ${root_uuid}"
            echo "    linux /boot/${vmlinuz_base} root=UUID=${root_uuid} ro console=tty0 console=ttyS0,38400${extra_kargs:+ ${extra_kargs}}"
            if [ -n "$initrd_base" ]; then
                echo "    initrd /boot/${initrd_base}"
            fi
            echo "}"
        } > "$mnt/boot/grub/grub.cfg"
    fi

    if [ -f "$mnt/boot/grub/i386-pc/core.img" ]; then
        grep -q 'insmod part_msdos' "$mnt/boot/grub/grub.cfg"
    else
        test -f "$mnt/boot/grub/core.img"
    fi
    grep -q 'vmlinuz-' "$mnt/boot/grub/grub.cfg"
}
GRUB_EOF

    if [[ "$PATH_A_ACTION" == "partition-and-grub" ]]; then
        local grow_gb=0 fs_pct_num=0
        fs_pct_num="${INSPECT_FS_PCT%\%}"
        if [[ "$fs_pct_num" =~ ^[0-9]+$ && "$fs_pct_num" -ge 95 ]]; then
            grow_gb=3
            log "INFO" "Source root filesystem is ${INSPECT_FS_PCT} full -> auto-expanding PVE ZVOL ${zvol_ds} by +${grow_gb}G before partition-and-grub..."
        fi
        log "INFO" "Injecting 1 MiB MBR partition table on ZVOL ${zvol_ds} using ZFS clone copy..."
        ssh_run "$TARGET_NODE" "bash -se" <<EOF
set -euo pipefail
ZVOL_DS='${zvol_ds}'
ZVOL_DEV='${zvol_dev}'
CLONE_DS='${zvol_ds}-migsrc'
CLONE_DEV="/dev/zvol/\${CLONE_DS}"
STAGE_DIR='${host_boot_stage}'
MNT_SRC="/tmp/mig-src-${TARGET_VMID}-\$\$"
MNT_DST="/tmp/mig-dst-${TARGET_VMID}-\$\$"
LOOP_DEV=""
GROW_GB='${grow_gb}'
VMID='${TARGET_VMID}'

cleanup() {
    set +e
    umount "\$MNT_DST/run" "\$MNT_DST/sys" "\$MNT_DST/proc" "\$MNT_DST/dev/pts" "\$MNT_DST/dev" 2>/dev/null
    umount "\$MNT_DST" "\$MNT_SRC" 2>/dev/null
    rmdir "\$MNT_DST" "\$MNT_SRC" 2>/dev/null
    [ -n "\$LOOP_DEV" ] && losetup -d "\$LOOP_DEV" 2>/dev/null
    zfs destroy "\$CLONE_DS" 2>/dev/null
    rm -rf "\$STAGE_DIR" 2>/dev/null
}
trap cleanup EXIT

${grub_install_snippet}

zfs destroy "\$CLONE_DS" 2>/dev/null || true
zfs clone "\${ZVOL_DS}@pre-grub" "\$CLONE_DS"
udevadm settle || sleep 2

UUID=\$(blkid -s UUID -o value "\$CLONE_DEV")
LABEL=\$(blkid -s LABEL -o value "\$CLONE_DEV" || true)
echo "[path-a] Source ext4 UUID=\$UUID LABEL=\${LABEL:-none}"

# If source filesystem is >=95% full, expand target ZVOL before partitioning so rsync has headroom
if [ "\$GROW_GB" -gt 0 ]; then
    cur_b=\$(zfs get -Hp -o value volsize "\$ZVOL_DS")
    new_b=\$((cur_b + GROW_GB * 1073741824))
    echo "[path-a] Expanding \$ZVOL_DS volsize: \${cur_b} -> \${new_b} bytes (+\${GROW_GB}G)"
    zfs set "volsize=\${new_b}" "\$ZVOL_DS"
    udevadm settle || sleep 2
fi

# Wipe legacy raw filesystem superblock so GRUB embeds cleanly without blocklists,
# then write MBR partition starting at sector 2048 (1 MiB)
wipefs -a "\$ZVOL_DEV" 2>/dev/null || dd if=/dev/zero of="\$ZVOL_DEV" bs=1M count=2 conv=notrunc status=none
echo '2048,,L,*' | sfdisk --force "\$ZVOL_DEV"
LOOP_DEV=\$(losetup -f -P --show "\$ZVOL_DEV")
for i in 1 2 3 4 5; do [ -b "\${LOOP_DEV}p1" ] && break; sleep 1; done
[ -b "\${LOOP_DEV}p1" ]

MKFS_ARGS=(-F -O '^metadata_csum,^orphan_file,^64bit' -U "\$UUID")
[ -n "\$LABEL" ] && MKFS_ARGS+=(-L "\$LABEL")
mkfs.ext4 "\${MKFS_ARGS[@]}" "\${LOOP_DEV}p1"

mkdir -p "\$MNT_SRC" "\$MNT_DST"
# Replay journal & repair any pre-existing ext4 metadata errors on the disposable ZFS clone
# (leaves @pass1/@pre-grub and source Ganeti LV 100% untouched; exit >= 4 is fatal)
fsck_rc=0
e2fsck -f -y "\$CLONE_DEV" || fsck_rc=\$?
if [ "\$fsck_rc" -ge 4 ]; then
    echo "[path-a] FATAL: e2fsck failed on clone \$CLONE_DEV (rc=\$fsck_rc)" >&2
    exit "\$fsck_rc"
fi
mount -o ro "\$CLONE_DEV" "\$MNT_SRC"
mount "\${LOOP_DEV}p1" "\$MNT_DST"
rsync -aHAX --numeric-ids "\$MNT_SRC/" "\$MNT_DST/"
umount "\$MNT_SRC"

# Fix /dev/vda -> /dev/vda1 in fstab, and align LABEL=root if fstab expects it
sed -i -E 's|^/dev/vda([[:space:]]+)|/dev/vda1\1|' "\$MNT_DST/etc/fstab"
if [ -z "\$LABEL" ] && grep -qE '^LABEL=root[[:space:]]' "\$MNT_DST/etc/fstab" 2>/dev/null; then
    tune2fs -L root "\${LOOP_DEV}p1"
fi

install_grub_on_mnt "\$MNT_DST" "\$LOOP_DEV" "\$STAGE_DIR"
sync
echo "[path-a] Partition + GRUB install VERIFIED on \$ZVOL_DEV"
EOF
        if [[ "$grow_gb" -gt 0 ]]; then
            ssh_run "$TARGET_NODE" "qm rescan --vmid '${TARGET_VMID}' >/dev/null 2>&1 || true"
        fi
    else
        log "INFO" "Installing GRUB into MBR on partitioned ZVOL ${zvol_dev}..."
        ssh_run "$TARGET_NODE" "bash -se" <<EOF
set -euo pipefail
ZVOL_DEV='${zvol_dev}'
STAGE_DIR='${host_boot_stage}'
MNT="/tmp/mig-grub-${TARGET_VMID}-\$\$"
LOOP_DEV=""

cleanup() {
    set +e
    umount "\$MNT/run" "\$MNT/sys" "\$MNT/proc" "\$MNT/dev/pts" "\$MNT/dev" 2>/dev/null
    umount "\$MNT" 2>/dev/null
    rmdir "\$MNT" 2>/dev/null
    [ -n "\$LOOP_DEV" ] && losetup -d "\$LOOP_DEV" 2>/dev/null
    rm -rf "\$STAGE_DIR" 2>/dev/null
}
trap cleanup EXIT

${grub_install_snippet}

LOOP_DEV=\$(losetup -f -P --show "\$ZVOL_DEV")
for i in 1 2 3 4 5; do [ -b "\${LOOP_DEV}p1" ] && break; sleep 1; done
[ -b "\${LOOP_DEV}p1" ]

mkdir -p "\$MNT"
mount "\${LOOP_DEV}p1" "\$MNT"
install_grub_on_mnt "\$MNT" "\$LOOP_DEV" "\$STAGE_DIR"
sync
echo "[path-a] GRUB install VERIFIED on \$ZVOL_DEV"
EOF
    fi
}

# ==============================================================================
# Direct Server-to-Server Encrypted Stream over Port 22 (ZERO workstation bandwidth!)
# Pushes from src_host -> dst_host:22 (avoids Ganeti PUBLIC_IN --hitcount 4 rate
# limit on br0002; PUBLIC_OUT allows unlimited outbound TCP/22 to PVE hosts).
# Uses a 1-time ephemeral ed25519 key restricted by:
#   from="<src_ip>",no-pty,...,command="<exact recv_cmd>"
# immediately revoked from dst_host authorized_keys on completion/failure.
# ==============================================================================
stream_direct_ssh() {
    local src_host="$1"
    local dst_host="$2"
    local send_cmd="$3"
    local recv_cmd="$4"

    local src_ip dst_ip
    src_ip="$(ssh_run "$src_host" "ip -4 -o addr show dev br0002 2>/dev/null | awk '{split(\$4,a,\"/\"); print a[1]; exit}'")"
    dst_ip="$(ssh_run "$dst_host" "ip -4 -o addr show dev vmbr0 2>/dev/null | awk '{split(\$4,a,\"/\"); print a[1]; exit}'")"
    [[ -n "$src_ip" && -n "$dst_ip" ]] || { log "ERROR" "Could not resolve direct 10GbE IPs (src=${src_ip:-?} dst=${dst_ip:-?})"; return 1; }

    local tag="MIG-EPHEMERAL-${TARGET_VMID}-$$"
    local key_remote="/tmp/mig-key-${TARGET_VMID}-$$"

    log "INFO" "Direct 10GbE SSH push (port 22, aes128-gcm): ${src_host} (${src_ip}) -> ${dst_host} (${dst_ip}) [0 bytes via workstation]"

    # Generate 1-time ephemeral ed25519 key on src_host
    local pubkey
    pubkey="$(ssh_run "$src_host" "rm -f '${key_remote}' '${key_remote}.pub'; ssh-keygen -q -t ed25519 -N '' -C '${tag}' -f '${key_remote}' && cat '${key_remote}.pub'")"
    [[ -n "$pubkey" ]] || { log "ERROR" "Failed to generate ephemeral SSH key on ${src_host}"; return 1; }

    # Authorize strictly on dst_host for this single src_ip + single forced recv command
    local auth_line="from=\"${src_ip}\",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty,command=\"${recv_cmd}\" ${pubkey}"
    printf '%s\n' "$auth_line" | ssh_run "$dst_host" "mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"

    # Push directly from src_host -> dst_ip over 10GbE
    local rc=0
    if ! ssh_run "$src_host" "set -o pipefail; ${send_cmd} | ssh -i '${key_remote}' -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -c aes128-gcm@openssh.com 'root@${dst_ip}'"; then
        rc=1
    fi

    # Immediately revoke ephemeral key on dst_host and delete private key on src_host
    ssh_run "$dst_host" "{ grep -vF '${tag}' /root/.ssh/authorized_keys || true; } > /root/.ssh/authorized_keys.tmp && mv /root/.ssh/authorized_keys.tmp /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys" || true
    ssh_run "$src_host" "rm -f '${key_remote}' '${key_remote}.pub'" || true

    if [[ "$rc" -ne 0 ]]; then
        log "ERROR" "Direct 10GbE SSH push failed (rc=${rc})"
        return 1
    fi
    return 0
}

# ==============================================================================
# Multi-Stream Direct 10GbE Push with 100% Strictly Sequential ZVOL Writes
# Pushes N parallel aes128-gcm SSH stripes from src_host -> dst_host:22 (zero
# PUBLIC_IN rate-limit hits) into N FIFOs on dst_host, where a single
# recv-sparse-multi process writes blocks 0, 1, 2, ... strictly sequentially to
# the target ZVOL (ZERO ZFS ZVOL fragmentation).
# ==============================================================================
stream_direct_ssh_sparse() {
    local src_host="$1"
    local dst_host="$2"
    local src_dev="$3"
    local dst_dev="$4"
    local size_mb="$5"
    local dbg_bs="$6"

    local n_streams="$STREAMS"
    if [[ "$n_streams" -le 1 || "$size_mb" -lt 4096 ]]; then
        stream_direct_ssh "$src_host" "$dst_host" \
            "python3 /tmp/blocksync-zvol.py ${dbg_bs} send-sparse '${src_dev}'" \
            "python3 /tmp/blocksync-zvol.py ${dbg_bs} recv-sparse '${dst_dev}'"
        return $?
    fi

    local src_ip dst_ip
    src_ip="$(ssh_run "$src_host" "ip -4 -o addr show dev br0002 2>/dev/null | awk '{split(\$4,a,\"/\"); print a[1]; exit}'")"
    dst_ip="$(ssh_run "$dst_host" "ip -4 -o addr show dev vmbr0 2>/dev/null | awk '{split(\$4,a,\"/\"); print a[1]; exit}'")"
    [[ -n "$src_ip" && -n "$dst_ip" ]] || { log "ERROR" "Could not resolve direct 10GbE IPs"; return 1; }

    local tag="MIG-EPHEMERAL-${TARGET_VMID}-$$"
    local key_prefix="/tmp/mig-key-${TARGET_VMID}-$$"
    local fifo_dir="/tmp/mig-fifo-${TARGET_VMID}-$$"
    local recv_log="/tmp/mig-recv-${TARGET_VMID}-$$.log"
    local recv_rc_file="/tmp/mig-recv-${TARGET_VMID}-$$.rc"

    log "INFO" "Direct 10GbE ${n_streams}x-SSH sequential-write push: ${src_host} (${src_ip}) -> ${dst_host} (${dst_ip}) [0 bytes via workstation, 0 ZVOL fragmentation]"

    # Create FIFOs and launch detached recv-sparse-multi on dst_host
    ssh_run "$dst_host" "bash -se" <<EOF
set -euo pipefail
rm -rf '${fifo_dir}' '${recv_log}' '${recv_rc_file}'
mkdir -p '${fifo_dir}'
FIFOS=()
for (( k=0; k<${n_streams}; k++ )); do
    mkfifo "${fifo_dir}/s\${k}"
    FIFOS+=("${fifo_dir}/s\${k}")
done
nohup bash -c 'python3 /tmp/blocksync-zvol.py ${dbg_bs} recv-sparse-multi "${dst_dev}" ${fifo_dir}/s*; echo \$? > "${recv_rc_file}"' >'${recv_log}' 2>&1 </dev/null &
EOF

    # Generate N ephemeral keys on src_host and authorize forced FIFO writers on dst_host
    local auth_lines="" k pubkey
    for (( k=0; k<n_streams; k++ )); do
        pubkey="$(ssh_run "$src_host" "rm -f '${key_prefix}-s${k}' '${key_prefix}-s${k}.pub'; ssh-keygen -q -t ed25519 -N '' -C '${tag}-s${k}' -f '${key_prefix}-s${k}' && cat '${key_prefix}-s${k}.pub'")"
        [[ -n "$pubkey" ]] || { log "ERROR" "Keygen failed for stripe ${k}"; return 1; }
        auth_lines+="from=\"${src_ip}\",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty,command=\"cat > ${fifo_dir}/s${k}\" ${pubkey}"$'\n'
    done
    printf '%s' "$auth_lines" | ssh_run "$dst_host" "mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"

    # Push N parallel striped streams directly from src_host -> dst_ip:22
    local send_rc=0
    if ! ssh_run "$src_host" "bash -se" <<EOF
set -euo pipefail
PIDS=()
for (( k=0; k<${n_streams}; k++ )); do
    (
        set -o pipefail
        python3 /tmp/blocksync-zvol.py ${dbg_bs} send-sparse --stripe "\${k}/${n_streams}" '${src_dev}' \
          | ssh -i "${key_prefix}-s\${k}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -c aes128-gcm@openssh.com "root@${dst_ip}"
    ) &
    PIDS+=(\$!)
done
RC=0
for p in "\${PIDS[@]}"; do
    wait "\$p" || RC=1
done
exit \$RC
EOF
    then
        send_rc=1
    fi

    # Wait for recv-sparse-multi to finish fsync + verify all N stripe Merkles
    local recv_rc=1
    recv_rc="$(ssh_run "$dst_host" "for i in \$(seq 1 120); do [ -f '${recv_rc_file}' ] && break; sleep 0.5; done; cat '${recv_log}' >&2; cat '${recv_rc_file}' 2>/dev/null || echo 1")"

    # Revoke ephemeral keys & cleanup temp files on both hosts
    ssh_run "$dst_host" "{ grep -vF '${tag}' /root/.ssh/authorized_keys || true; } > /root/.ssh/authorized_keys.tmp && mv /root/.ssh/authorized_keys.tmp /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys && rm -rf '${fifo_dir}' '${recv_log}' '${recv_rc_file}'" || true
    ssh_run "$src_host" "rm -f '${key_prefix}'-s*" || true

    if [[ "$send_rc" -ne 0 || "$recv_rc" -ne 0 ]]; then
        log "ERROR" "Direct 10GbE ${n_streams}x-SSH push failed (send_rc=${send_rc}, recv_rc=${recv_rc})"
        return 1
    fi
    return 0
}

# ==============================================================================
# Phase: pass1 (Live LVM snapshot -> sparse PVE ZVOL, zero VM downtime)
# ==============================================================================
phase_pass1() {
    log "INFO" "=== PHASE PASS1: ${INSTANCE_FQDN} -> VMID ${TARGET_VMID} on ${TARGET_NODE} (ZERO DOWNTIME) ==="

    # Check if VMID already exists on target node
    if ssh_run "$TARGET_NODE" "qm status ${TARGET_VMID} >/dev/null 2>&1"; then
        if [[ "$FORCE" != true ]]; then
            die "VMID ${TARGET_VMID} already exists on ${TARGET_NODE}. Use --force to reuse/overwrite or run --phase cutover."
        fi
        log "WARN" "VMID ${TARGET_VMID} already exists (--force set); ensuring it is stopped..."
        ssh_run "$TARGET_NODE" "qm stop ${TARGET_VMID} 2>/dev/null || true"
    else
        log "INFO" "Creating VM shell ${TARGET_VMID} (${INSTANCE_FQDN}) on ${TARGET_NODE} with NICs link_down=1..."
        local qm_args=(
            qm create "$TARGET_VMID"
            --name "$INSTANCE_FQDN"
            --pool "$TARGET_POOL"
            --ostype "$PVE_OSTYPE"
            --bios seabios
            --cpu "$TARGET_CPU"
            --sockets 1
            --cores "$GNT_VCPUS"
            --memory "$GNT_MAXMEM"
            --balloon "$TARGET_BALLOON"
            --serial0 socket
            --vga std
            --onboot 0
            --localtime "$PVE_LOCALTIME"
            --tags "$PVE_TAGS"
        )

        IFS=',' read -ra _nics <<< "$GNT_NIC_SPECS_CSV"
        for spec in "${_nics[@]}"; do
            IFS='|' read -r nidx nmac nvlan <<< "$spec"
            qm_args+=( "--net${nidx}" "virtio=${nmac},bridge=vmbr0,tag=${nvlan},firewall=0,link_down=1" )
        done
        if [[ -n "$PVE_NET_PCI_ARGS" ]]; then
            qm_args+=( "--args" "$PVE_NET_PCI_ARGS" )
        fi

        debug "Exec on ${TARGET_NODE}: ${qm_args[*]}"
        ssh_run "$TARGET_NODE" "$(printf '%q ' "${qm_args[@]}")"

        # Set Markdown description safely via stdin -> temp file
        build_description | ssh_run "$TARGET_NODE" "desc=\$(cat); qm set ${TARGET_VMID} --description \"\$desc\""
    fi

    # Allocate ZVOLs & stream each disk from a temporary read-only LVM snapshot
    IFS=',' read -ra _dsizes <<< "$GNT_DISK_SIZES_CSV"
    IFS=',' read -ra _lvs <<< "$GNT_LVS_CSV"
    local dbg_bs=""
    [[ "$DEBUG" == true ]] && dbg_bs="--debug"

    for i in "${!_dsizes[@]}"; do
        local size_mb="${_dsizes[$i]}"
        local lv_rel="${_lvs[$i]}"
        local vg_name="${lv_rel%%/*}"
        local src_lv="/dev/${lv_rel}"
        local snap_name="mig_${SHORT_NAME}_d${i}"
        local snap_dev="/dev/${vg_name}/${snap_name}"
        local zvol_name="vm-${TARGET_VMID}-disk-${i}"
        local zvol_ds="${STORAGE}/${zvol_name}"
        local zvol_dev="/dev/zvol/${zvol_ds}"

        log "INFO" "Disk ${i}: allocating ${STORAGE}:${zvol_name} (${size_mb}M) on ${TARGET_NODE}..."
        if ssh_run "$TARGET_NODE" "zfs list -H '${zvol_ds}' >/dev/null 2>&1"; then
            log "WARN" "ZVOL ${zvol_ds} already exists; recreating cleanly (--force)..."
            ssh_run "$TARGET_NODE" "qm set ${TARGET_VMID} --delete virtio${i} 2>/dev/null || true; zfs destroy -r '${zvol_ds}'"
        fi
        ssh_run "$TARGET_NODE" "pvesm alloc '${STORAGE}' '${TARGET_VMID}' '${zvol_name}' '${size_mb}M'"
        ssh_run "$TARGET_NODE" "qm set '${TARGET_VMID}' --virtio${i} '${STORAGE}:${zvol_name},iothread=1,discard=on'"
        ssh_run "$TARGET_NODE" "udevadm settle 2>/dev/null || sleep 1; test -b '${zvol_dev}'"

        local read_dev="$src_lv"
        local created_snap=false
        if [[ "$GNT_STATUS" == "running" ]]; then
            log "INFO" "Disk ${i}: creating temporary read-only LVM snapshot ${snap_dev} (${SNAP_SIZE}) on ${GNT_PNODE_SHORT}..."
            ssh_run "$GNT_PNODE_SHORT" "lvremove -f '${snap_dev}' 2>/dev/null || true; lvcreate -s -p r -L '${SNAP_SIZE}' -n '${snap_name}' '${src_lv}'"
            read_dev="$snap_dev"
            created_snap=true
        else
            log "INFO" "Disk ${i}: source is ${GNT_STATUS}; reading stopped LV ${src_lv} directly (no LVM snapshot needed)."
        fi

        log "INFO" "Disk ${i}: streaming sparse blocks directly ${GNT_PNODE_SHORT}:${read_dev} -> ${TARGET_NODE}:${zvol_dev}..."
        local bs_rc=0
        cat "$BLOCKSYNC_PY" | ssh_run "$GNT_PNODE_SHORT" "cat > /tmp/blocksync-zvol.py && chmod +x /tmp/blocksync-zvol.py"
        cat "$BLOCKSYNC_PY" | ssh_run "$TARGET_NODE" "cat > /tmp/blocksync-zvol.py && chmod +x /tmp/blocksync-zvol.py"

        if ! stream_direct_ssh_sparse "$GNT_PNODE_SHORT" "$TARGET_NODE" \
            "$read_dev" "$zvol_dev" "$size_mb" "$dbg_bs"; then
            bs_rc=1
        fi

        if [[ "$created_snap" == true ]]; then
            log "INFO" "Disk ${i}: removing temporary LVM snapshot ${snap_dev} on ${GNT_PNODE_SHORT}..."
            ssh_run "$GNT_PNODE_SHORT" "lvremove -f '${snap_dev}'"
        fi
        [[ "$bs_rc" -eq 0 ]] || die "Pass 1 sparse transfer failed for disk ${i}"

        log "INFO" "Disk ${i}: creating ZFS snapshot ${zvol_ds}@pass1..."
        ssh_run "$TARGET_NODE" "zfs snapshot '${zvol_ds}@pass1'"
    done

    ssh_run "$TARGET_NODE" "qm set '${TARGET_VMID}' --boot 'order=virtio0'"

    # Fallback inspection on PVE ZVOL (kernel 6.8 supports modern ext4 features like orphan_file
    # that older Debian 9 Ganeti nodes cannot mount) -> catches ens5/ens6 before testboot/cutover
    if [[ "$GNT_OS_FAMILY" == "linux" && "$INSPECT_OS_PRETTY" == "unknown" ]]; then
        log "INFO" "Ganeti snapshot inspect unavailable; running read-only fallback inspect on ${TARGET_NODE}:/dev/zvol/${STORAGE}/vm-${TARGET_VMID}-disk-0..."
        local pve_insp=""
        pve_insp="$(ssh_run "$TARGET_NODE" "bash -se" <<EOF || true
set -euo pipefail
dev="/dev/zvol/${STORAGE}/vm-${TARGET_VMID}-disk-0"
part="\${dev}-part1"
[ -b "\$part" ] || part="\$dev"
mnt="\$(mktemp -d /tmp/pve-insp-${TARGET_VMID}.XXXXXX)"
cleanup() { umount "\$mnt" 2>/dev/null || true; rmdir "\$mnt" 2>/dev/null || true; }
trap cleanup EXIT
if mount -o ro,noload "\$part" "\$mnt" 2>/dev/null || mount -o ro "\$part" "\$mnt" 2>/dev/null; then
    os_p="\$(awk -F= '/^PRETTY_NAME=/{gsub(/\"/,\"\",\$2); print \$2; exit}' "\$mnt/etc/os-release" 2>/dev/null || echo unknown)"
    ifaces="\$(grep -hE '^\s*(auto|allow-hotplug|iface)\s+(eth|ens|enp)[0-9]+' "\$mnt/etc/network/interfaces" "\$mnt/etc/network/interfaces.d/"* 2>/dev/null | awk '{print \$2}' | grep -E '^(eth|ens|enp)[0-9]+$' | awk '!seen[\$0]++' | paste -sd, - || true)"
    ip4="\$(grep -hE '^\s*address\s+[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "\$mnt/etc/network/interfaces" "\$mnt/etc/network/interfaces.d/"* 2>/dev/null | awk '{split(\$2,a,\"/\"); print a[1]; exit}' || true)"
    printf 'INSPECT_OS_PRETTY=%s\nINSPECT_NET_IFACES=%s\nINSPECT_NET_IP=%s\n' "\${os_p:-unknown}" "\${ifaces:-}" "\${ip4:-unknown}"
fi
EOF
)"
        if [[ -n "$pve_insp" ]]; then
            printf '%s\n' "$pve_insp" > "${WORK_DIR}/lvm-inspect-disk0.txt"
            while IFS='=' read -r k v; do
                case "$k" in
                    INSPECT_OS_PRETTY|INSPECT_NET_IFACES) printf -v "$k" '%s' "$v" ;;
                esac
            done <<< "$pve_insp"
            if [[ -z "$PVE_NET_PCI_ARGS" && -n "$INSPECT_NET_IFACES" ]]; then
                local _ens_slots=() _tok _slot _nidx=0
                IFS=',' read -ra _if_list <<< "$INSPECT_NET_IFACES"
                for _tok in "${_if_list[@]}"; do
                    [[ "$_tok" =~ ^ens([4-9])$ ]] && _ens_slots+=( "${BASH_REMATCH[1]}" )
                done
                if [[ "${#_ens_slots[@]}" -gt 0 ]]; then
                    for _slot in "${_ens_slots[@]}"; do
                        PVE_NET_PCI_ARGS+="${PVE_NET_PCI_ARGS:+ }-set device.net${_nidx}.addr=0x$(printf '%x' "$_slot")"
                        _nidx=$((_nidx + 1))
                    done
                    log "INFO" "Fallback inspect detected (${INSPECT_NET_IFACES}); applying PVE PCI args: ${PVE_NET_PCI_ARGS}"
                    ssh_run "$TARGET_NODE" "qm set '${TARGET_VMID}' --args '${PVE_NET_PCI_ARGS}'"
                fi
            fi
        else
            die "Both Ganeti and Proxmox ZVOL fallback inspection failed for Linux guest ${INSTANCE_FQDN}; refusing to proceed without OS/NIC inspection."
        fi
    fi

    if [[ "$NEED_PATH_A" == "true" ]]; then
        run_path_a_on_zvol
    fi

    ssh_run "$TARGET_NODE" "qm config '${TARGET_VMID}'" > "${WORK_DIR}/qm-config.pass1.txt"
    log "INFO" "PASS1 COMPLETE for ${INSTANCE_FQDN} (VMID ${TARGET_VMID} on ${TARGET_NODE})."
    log "INFO" "Next step (zero downtime): $0 ${INSTANCE_FQDN} --phase testboot"
}

# ==============================================================================
# Phase: testboot / testboot-clean (Isolated boot verification with link_down=1)
# ==============================================================================
phase_testboot() {
    log "INFO" "=== PHASE TESTBOOT: VMID ${TARGET_VMID} on ${TARGET_NODE} (ISOLATED, link_down=1) ==="

    # HARD SAFETY CHECK: Refuse to start if ANY NIC lacks link_down=1 while Ganeti VM is running
    local cfg bad_nics
    cfg="$(ssh_run "$TARGET_NODE" "qm config '${TARGET_VMID}'")"
    bad_nics="$(printf '%s\n' "$cfg" | grep -E '^net[0-9]+:' | grep -v 'link_down=1' || true)"
    if [[ -n "$bad_nics" ]]; then
        die "SAFETY ABORT: NIC(s) without link_down=1 detected during testboot:\n${bad_nics}"
    fi

    ssh_run "$TARGET_NODE" "qm start '${TARGET_VMID}' --timeout 120"
    log "INFO" "VMID ${TARGET_VMID} started in isolated mode (all NICs link_down=1)."
    log "INFO" "Inspect boot console: kssh root@${TARGET_NODE} -t 'qm terminal ${TARGET_VMID}'"
    log "INFO" "When verified, run:   $0 ${INSTANCE_FQDN} --phase testboot-clean"
}

phase_testboot_clean() {
    log "INFO" "=== PHASE TESTBOOT-CLEAN: stopping VMID ${TARGET_VMID} and rolling back to @pass1 ==="
    ssh_run "$TARGET_NODE" "qm stop '${TARGET_VMID}' 2>/dev/null || true"

    IFS=',' read -ra _dsizes <<< "$GNT_DISK_SIZES_CSV"
    for i in "${!_dsizes[@]}"; do
        local zvol_ds="${STORAGE}/vm-${TARGET_VMID}-disk-${i}"
        log "INFO" "Rolling back ${zvol_ds} -> @pass1..."
        ssh_run "$TARGET_NODE" "zfs rollback -r '${zvol_ds}@pass1'"
    done
    log "INFO" "Rollback to @pass1 complete. Ready for: $0 ${INSTANCE_FQDN} --phase cutover"
}

# ==============================================================================
# Phase: cutover (Shutdown Ganeti VM -> delta sync -> verify -> start PVE + pvesr)
# ==============================================================================
phase_cutover() {
    log "INFO" "=== PHASE CUTOVER: ${INSTANCE_FQDN} -> VMID ${TARGET_VMID} on ${TARGET_NODE} ==="

    # Ensure PVE VM is stopped and ZVOLs are rolled back to clean @pass1 before delta sync
    ssh_run "$TARGET_NODE" "qm stop '${TARGET_VMID}' 2>/dev/null || true"
    IFS=',' read -ra _dsizes <<< "$GNT_DISK_SIZES_CSV"
    IFS=',' read -ra _lvs <<< "$GNT_LVS_CSV"
    for i in "${!_dsizes[@]}"; do
        local zvol_ds="${STORAGE}/vm-${TARGET_VMID}-disk-${i}"
        local size_mb="${_dsizes[$i]}"
        local exp_b=$(( size_mb * 1048576 ))
        ssh_run "$TARGET_NODE" "zfs list -t snapshot '${zvol_ds}@pass1' >/dev/null 2>&1" \
            || die "Missing ${zvol_ds}@pass1 — run --phase pass1 first."
        ssh_run "$TARGET_NODE" "zfs rollback -r '${zvol_ds}@pass1' && cur_b=\$(zfs get -Hp -o value volsize '${zvol_ds}') && { [ \"\$cur_b\" -eq '${exp_b}' ] || zfs set volsize='${exp_b}' '${zvol_ds}'; }"
    done

    # START DOWNTIME WINDOW (skip redundant delta sync if instance was already ADMIN_down)
    local t_down_start t_down_end downtime_s
    t_down_start="$(date +%s)"

    if [[ "$GNT_STATUS" == "running" ]]; then
        # Deploy blocksync-zvol.py to both ends before shutdown to minimize downtime
        cat "$BLOCKSYNC_PY" | ssh_run "$GNT_PNODE_SHORT" "cat > /tmp/blocksync-zvol.py && chmod +x /tmp/blocksync-zvol.py"
        cat "$BLOCKSYNC_PY" | ssh_run "$TARGET_NODE" "cat > /tmp/blocksync-zvol.py && chmod +x /tmp/blocksync-zvol.py"

        # Pre-compute target @pass1 block hash manifests BEFORE stopping Ganeti VM (ZERO downtime!)
        local dbg_bs=""
        [[ "$DEBUG" == true ]] && dbg_bs="--debug"
        for i in "${!_dsizes[@]}"; do
            local zvol_dev="/dev/zvol/${STORAGE}/vm-${TARGET_VMID}-disk-${i}"
            local man_local="${WORK_DIR}/disk${i}.pass1.hashes"
            log "INFO" "Pre-hashing PVE ZVOL disk ${i} (VM still running on Ganeti)..."
            "$KSSH" "${SSH_OPTS[@]}" "root@${TARGET_NODE}" "python3 /tmp/blocksync-zvol.py ${dbg_bs} hash-blocks '${zvol_dev}'" > "$man_local"
            cat "$man_local" | ssh_run "$GNT_PNODE_SHORT" "cat > /tmp/mig-${TARGET_VMID}-d${i}.hashes"
            cat "$man_local" | ssh_run "$TARGET_NODE" "cat > /tmp/mig-${TARGET_VMID}-d${i}.hashes"
        done

        t_down_start="$(date +%s)"
        log "INFO" "Shutting down Ganeti instance ${INSTANCE_FQDN} cleanly (timeout 120s)..."
        ssh_run "$GANETI_MASTER" "gnt-instance shutdown --timeout=120 '${INSTANCE_FQDN}'"
        local cur_state
        cur_state="$(ssh_run "$GANETI_MASTER" "gnt-instance list --no-headers -o status '${INSTANCE_FQDN}'" | tr -d ' \r\n')"
        [[ "$cur_state" == "ADMIN_down" ]] || die "Ganeti instance did not reach ADMIN_down (status=$cur_state); aborting cutover!"

        # Pass 2 delta sync + Merkle SHA-256 verification for every disk
        for i in "${!_dsizes[@]}"; do
            local src_lv="/dev/${_lvs[$i]}"
            local zvol_ds="${STORAGE}/vm-${TARGET_VMID}-disk-${i}"
            local zvol_dev="/dev/zvol/${zvol_ds}"
            local man_remote="/tmp/mig-${TARGET_VMID}-d${i}.hashes"

            log "INFO" "Disk ${i}: running direct 10GbE 4 MiB SHA-256 delta sync ${GNT_PNODE_SHORT}:${src_lv} -> ${TARGET_NODE}:${zvol_dev}..."
            stream_direct_ssh "$GNT_PNODE_SHORT" "$TARGET_NODE" \
                "python3 /tmp/blocksync-zvol.py ${dbg_bs} send-delta '${src_lv}' '${man_remote}'" \
                "python3 /tmp/blocksync-zvol.py ${dbg_bs} recv-delta '${zvol_dev}' '${man_remote}'"

            ssh_run "$GNT_PNODE_SHORT" "rm -f '${man_remote}'"
            ssh_run "$TARGET_NODE" "rm -f '${man_remote}'"
        done
    else
        log "INFO" "Ganeti instance ${INSTANCE_FQDN} is ${GNT_STATUS}; @pass1 is already an exact cold copy (skipping Pass-2 delta sync)."
    fi

    # Apply Path A on freshly synced ZVOL if required
    if [[ "$NEED_PATH_A" == "true" ]]; then
        run_path_a_on_zvol
    fi

    # Snapshot cutover state on PVE
    for i in "${!_dsizes[@]}"; do
        local zvol_ds="${STORAGE}/vm-${TARGET_VMID}-disk-${i}"
        ssh_run "$TARGET_NODE" "zfs destroy '${zvol_ds}@cutover' 2>/dev/null || true; zfs snapshot '${zvol_ds}@cutover'"
    done

    # Enable NICs (link_down=0) and set final onboot
    local net_set_args=( qm set "$TARGET_VMID" --onboot "$TARGET_ONBOOT" )
    IFS=',' read -ra _nics <<< "$GNT_NIC_SPECS_CSV"
    for spec in "${_nics[@]}"; do
        IFS='|' read -r nidx nmac nvlan <<< "$spec"
        net_set_args+=( "--net${nidx}" "virtio=${nmac},bridge=vmbr0,tag=${nvlan},firewall=0" )
    done
    ssh_run "$TARGET_NODE" "$(printf '%q ' "${net_set_args[@]}")"

    if [[ "$GNT_STATUS" == "running" ]]; then
        log "INFO" "Starting VMID ${TARGET_VMID} (${INSTANCE_FQDN}) on ${TARGET_NODE}..."
        ssh_run "$TARGET_NODE" "qm start '${TARGET_VMID}' --timeout 120"
    fi

    t_down_end="$(date +%s)"
    downtime_s=$(( t_down_end - t_down_start ))
    log "INFO" "CUTOVER COMPLETE: measured VM downtime = ${downtime_s}s"

    # Configure pvesr ZFS replication
    if [[ "$SKIP_REPLICATION" == false && -n "$REPLICA_NODE" ]]; then
        log "INFO" "Configuring pvesr ZFS replication: ${TARGET_VMID}-0 -> ${REPLICA_NODE} (${REPLICATION_SCHEDULE})..."
        ssh_run "$TARGET_NODE" "pvesr list 2>/dev/null | grep -q '^${TARGET_VMID}-0 ' || pvesr create-local-job '${TARGET_VMID}-0' '${REPLICA_NODE}' --schedule '${REPLICATION_SCHEDULE}'"
    fi

    # Verification capture
    ssh_run "$TARGET_NODE" "qm config '${TARGET_VMID}'" > "${WORK_DIR}/qm-config.after.txt"
    ssh_run "$TARGET_NODE" "qm status '${TARGET_VMID}'" | tee "${WORK_DIR}/qm-status.after.txt"
    log "INFO" "Rollback remains instantly available via: $0 ${INSTANCE_FQDN} --phase rollback"
}

# ==============================================================================
# Phase: rollback (Stop PVE VM + link_down=1, restart untouched Ganeti VM)
# ==============================================================================
phase_rollback() {
    log "WARN" "=== PHASE ROLLBACK: stopping PVE VMID ${TARGET_VMID} on ${TARGET_NODE}, restarting ${INSTANCE_FQDN} on Ganeti ==="
    ssh_run "$TARGET_NODE" "qm stop '${TARGET_VMID}' 2>/dev/null || true"
    local net_down_args=( qm set "$TARGET_VMID" --onboot 0 )
    IFS=',' read -ra _nics <<< "$GNT_NIC_SPECS_CSV"
    for spec in "${_nics[@]}"; do
        IFS='|' read -r nidx nmac nvlan <<< "$spec"
        net_down_args+=( "--net${nidx}" "virtio=${nmac},bridge=vmbr0,tag=${nvlan},firewall=0,link_down=1" )
    done
    ssh_run "$TARGET_NODE" "$(printf '%q ' "${net_down_args[@]}")"
    ssh_run "$GANETI_MASTER" "gnt-instance start '${INSTANCE_FQDN}'"
    ssh_run "$GANETI_MASTER" "gnt-instance list -o name,status,pnode '${INSTANCE_FQDN}'"
    log "INFO" "Rollback complete: ${INSTANCE_FQDN} is running on Ganeti again."
}

# ==============================================================================
# Main Dispatch
# ==============================================================================
resolve_and_plan
print_plan_summary

case "$PHASE" in
    dry-run)
        log "INFO" "DRY-RUN complete. No changes made on Ganeti or Proxmox."
        ;;
    pass1)
        phase_pass1
        ;;
    testboot)
        phase_testboot
        ;;
    testboot-clean)
        phase_testboot_clean
        ;;
    cutover)
        phase_cutover
        ;;
    rollback)
        phase_rollback
        ;;
    *)
        die "Unknown phase: $PHASE (expected dry-run|pass1|testboot|testboot-clean|cutover|rollback)"
        ;;
esac
