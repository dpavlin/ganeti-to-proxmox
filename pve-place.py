#!/usr/bin/env python3
"""
pve-place.py - Usage-aware automatic Proxmox VE placement & VMID allocator.

Balances migrated Ganeti VMs across online PVE nodes while:
  1. Excluding transient retiring nested Ganeti hosts (VMIDs 122, 123) from
     steady-state scoring so the cluster ends balanced after Wave 5.
  2. Still enforcing hard live RAM & ZFS headroom guards on current host load.
  3. Handling unconstrained LXC containers (e.g. maxcpu == host cores) via
     actual cgroup utilization instead of nominal ceilings.
  4. Enforcing anti-affinity groups for paired critical services.
  5. Accounting for both primary disks and pvesr ZFS replica footprints.
  6. Allocating deterministic non-colliding VMIDs by functional range:
       200-299: Core infra (infosl pool)
       300-399: Library / Research services (zemlja.ffzg.hr = 301)
       400-499: Archived / ADMIN_down holds
       500-599: Departmental / application VMs (dept pool)
"""

import argparse
import json
import os
import shutil
import subprocess
import sys

TRANSIENT_VMIDS = set()
ANTI_AFFINITY = {}
PINNED_VMIDS = {}

VMID_RANGES = {
    "infosl": (200, 299),
    "library": (300, 399),
    "research": (300, 399),
    "archive": (400, 499),
    "dept": (500, 599),
    "default": (200, 299),
}


def load_placement_config(config_path):
    """Load optional JSON overrides for transient_vmids, anti_affinity, pinned_vmids, vmid_ranges."""
    global TRANSIENT_VMIDS, ANTI_AFFINITY, PINNED_VMIDS, VMID_RANGES
    if not config_path:
        return
    with open(config_path) as f:
        cfg = json.load(f)
    if "transient_vmids" in cfg:
        TRANSIENT_VMIDS = {int(v) for v in cfg["transient_vmids"]}
    if "anti_affinity" in cfg:
        ANTI_AFFINITY = dict(cfg["anti_affinity"])
    if "pinned_vmids" in cfg:
        PINNED_VMIDS = {k: int(v) for k, v in cfg["pinned_vmids"].items()}
    if "vmid_ranges" in cfg:
        VMID_RANGES = {k: (int(v[0]), int(v[1])) for k, v in cfg["vmid_ranges"].items()}


def log(level, msg, debug_enabled=False):
    if level == "DEBUG" and not debug_enabled:
        return
    sys.stderr.write("[pve-place] [{}] {}\n".format(level, msg))


def fetch_pve_json(pve_host, endpoint, kssh_path, debug_enabled=False):
    cmd = [
        kssh_path, "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
        "root@{}".format(pve_host),
        "pvesh get {} --output-format json".format(endpoint),
    ]
    log("DEBUG", "Exec: {}".format(" ".join(cmd)), debug_enabled)
    out = subprocess.check_output(cmd, stderr=subprocess.PIPE)
    return json.loads(out.decode("utf-8"))


def load_cluster_state(resources, replications, storage_name="zfs",
                       transient_vmids=None, debug_enabled=False):
    if transient_vmids is None:
        transient_vmids = TRANSIENT_VMIDS

    nodes = {}
    used_vmids = set()
    existing_names = {}
    vm_disk_by_id = {}

    for r in resources:
        if r.get("type") == "node" and r.get("status") == "online":
            nodes[r["node"]] = {
                "maxcpu": int(r.get("maxcpu", 1)),
                "maxmem": int(r.get("maxmem", 1)),
                "live_mem": int(r.get("mem", 0)),
                "live_cpu": float(r.get("cpu", 0.0)),
                "zfs_max": 0,
                "zfs_used": 0,
                "eff_vcpus": 0.0,
                "eff_ram": 0.0,
                "prov_disk": 0,
                "rep_disk": 0,
                "running_count": 0,
                "live_running_ram": 0,
                "vms": [],
            }

    for r in resources:
        if r.get("type") == "storage" and r.get("storage") == storage_name:
            nname = r.get("node")
            if nname in nodes:
                nodes[nname]["zfs_max"] = int(r.get("maxdisk", 0))
                nodes[nname]["zfs_used"] = int(r.get("disk", 0))

    for r in resources:
        if r.get("type") in ("qemu", "lxc"):
            vmid = int(r["vmid"])
            used_vmids.add(vmid)
            name = r.get("name", str(vmid))
            nname = r.get("node")
            existing_names[name] = (vmid, nname)
            vm_disk_by_id[vmid] = int(r.get("maxdisk", 0))

            if nname not in nodes:
                continue
            n = nodes[nname]
            is_running = (r.get("status") == "running")

            if is_running:
                if r["type"] == "lxc":
                    n["live_running_ram"] += int(r.get("mem", 0))
                else:
                    n["live_running_ram"] += int(r.get("maxmem", 0))

            if vmid in transient_vmids:
                log("DEBUG", "Excluding transient VMID {} ({}) on {} from steady-state score".format(
                    vmid, name, nname), debug_enabled)
                continue

            n["prov_disk"] += int(r.get("maxdisk", 0))
            if is_running:
                maxcpu = int(r.get("maxcpu", 1))
                maxmem = int(r.get("maxmem", 0))
                mem = int(r.get("mem", 0))
                cpu = float(r.get("cpu", 0.0))

                if r["type"] == "lxc":
                    if maxcpu >= n["maxcpu"]:
                        ecpu = max(1.0, cpu * maxcpu)
                    else:
                        ecpu = float(maxcpu)
                    eram = float(max(mem * 2, 512 * 1024 * 1024))
                else:
                    ecpu = 0.6 * maxcpu + 0.4 * (cpu * maxcpu)
                    eram = 0.6 * maxmem + 0.4 * mem

                n["eff_vcpus"] += ecpu
                n["eff_ram"] += eram
                n["running_count"] += 1
                n["vms"].append(name)

    # Account for existing pvesr ZFS replication jobs
    for rep in (replications or []):
        target = rep.get("target")
        guest = rep.get("guest")
        if target in nodes and guest is not None:
            g_id = int(guest)
            if g_id not in transient_vmids:
                nodes[target]["rep_disk"] += vm_disk_by_id.get(g_id, 0)

    return nodes, used_vmids, existing_names


def classify_pool(tags_list, status):
    if status != "running":
        return "archive"
    if "ganetimgr:group:infosl" in tags_list:
        return "infosl"
    if "ganetimgr:user:dpavlin" in tags_list:
        return "library"
    return "research"


def allocate_vmid(inst_name, pool, used_vmids):
    if inst_name in PINNED_VMIDS:
        vid = PINNED_VMIDS[inst_name]
        if vid not in used_vmids:
            return vid
    lo, hi = VMID_RANGES.get(pool, (300, 399))
    # Start at lo+1 (201, 301, 401) for clean readability
    for candidate in range(lo + 1, hi + 1):
        if candidate not in used_vmids and candidate not in PINNED_VMIDS.values():
            return candidate
    raise RuntimeError("No free VMID in range {}-{} for pool {}".format(lo, hi, pool))


def select_nodes(nodes, inst_name, vcpus, ram_mb, disk_mb, is_running=True,
                 debug_enabled=False, pin_primary=None):
    ram_bytes = int(ram_mb) * 1024 * 1024
    disk_bytes = int(disk_mb) * 1024 * 1024
    add_cpu = 0.75 * vcpus if is_running else 0.0
    add_ram = 0.75 * ram_bytes if is_running else 0.0
    aa_group = ANTI_AFFINITY.get(inst_name)

    scored = []
    for nname, n in sorted(nodes.items()):
        if n["zfs_max"] <= 0:
            log("WARN", "Node {} has no active zfs storage; skipping".format(nname))
            continue

        # Hard live headroom guards (protect currently running nodes incl. glib28/glib30)
        if is_running and (n["live_running_ram"] + ram_bytes) > 0.85 * n["maxmem"]:
            log("WARN", "Node {} skipped: live RAM headroom >85%".format(nname))
            continue
        if (n["zfs_used"] + disk_bytes) > 0.85 * n["zfs_max"]:
            log("WARN", "Node {} skipped: live ZFS headroom >85%".format(nname))
            continue

        ram_r = (n["eff_ram"] + add_ram) / float(n["maxmem"])
        cpu_r = (n["eff_vcpus"] + add_cpu) / float(n["maxcpu"])
        disk_r = (n["prov_disk"] + n["rep_disk"] + disk_bytes) / float(n["zfs_max"])
        cnt_r = (n["running_count"] + (1 if is_running else 0)) / 50.0

        aa_pen = 0.0
        if aa_group:
            for existing in n["vms"]:
                if ANTI_AFFINITY.get(existing) == aa_group:
                    aa_pen = 10.0
                    break

        score = 0.40 * ram_r + 0.30 * cpu_r + 0.20 * disk_r + 0.10 * cnt_r + aa_pen
        log("DEBUG", "  candidate {} score={:.4f} (ram={:.3f} cpu={:.3f} disk={:.3f} cnt={:.3f} aa={:.1f})".format(
            nname, score, ram_r, cpu_r, disk_r, cnt_r, aa_pen), debug_enabled)
        scored.append((score, nname))

    if not scored:
        raise RuntimeError("No eligible PVE node with sufficient live RAM/ZFS headroom")

    scored.sort()
    if pin_primary and pin_primary in nodes:
        primary = pin_primary
        log("DEBUG", "  pinned primary={} (best scored was {})".format(primary, scored[0][1]), debug_enabled)
    else:
        primary = scored[0][1]

    # Pick replication partner: remaining online node with lowest total ZFS ratio
    rep_scored = []
    for nname, n in sorted(nodes.items()):
        if nname == primary or n["zfs_max"] <= 0:
            continue
        if (n["zfs_used"] + disk_bytes) > 0.90 * n["zfs_max"]:
            continue
        rep_r = (n["prov_disk"] + n["rep_disk"] + disk_bytes) / float(n["zfs_max"])
        rep_scored.append((rep_r, nname))
    rep_scored.sort()
    replica = rep_scored[0][1] if rep_scored else ""

    return primary, replica, scored


def apply_virtual_placement(nodes, inst_name, primary, replica, vcpus, ram_mb,
                            disk_mb, is_running):
    ram_bytes = int(ram_mb) * 1024 * 1024
    disk_bytes = int(disk_mb) * 1024 * 1024
    n = nodes[primary]
    if is_running:
        n["eff_vcpus"] += 0.75 * vcpus
        n["eff_ram"] += 0.75 * ram_bytes
        n["running_count"] += 1
        n["live_running_ram"] += ram_bytes
    n["prov_disk"] += disk_bytes
    n["vms"].append(inst_name)
    if replica and replica in nodes:
        nodes[replica]["rep_disk"] += disk_bytes


def main():
    ap = argparse.ArgumentParser(description="Usage-aware Proxmox VE placement & VMID allocator")
    ap.add_argument("--pve-host", help="Query live Proxmox cluster via ssh root@<host>")
    ap.add_argument("--kssh", "--ssh", dest="kssh",
                    default=os.environ.get("SSH_CMD") or os.environ.get("KSSH") or shutil.which("ssh") or "ssh",
                    help="SSH binary (default: $SSH_CMD, $KSSH, or ssh)")
    ap.add_argument("--config", default=os.environ.get("PVE_PLACE_CONFIG", ""),
                    help="Optional JSON placement config (anti_affinity, transient_vmids, pinned_vmids, vmid_ranges)")
    ap.add_argument("--resources", help="Cached cluster-resources.json path")
    ap.add_argument("--replication", help="Optional cached replication.json path")
    ap.add_argument("--storage", default="zfs", help="Target PVE ZFS storage name (default: zfs)")
    ap.add_argument("--debug", "-v", action="store_true")

    # Single-VM placement mode
    ap.add_argument("--vm", help="Target Ganeti instance FQDN")
    ap.add_argument("--vcpus", type=int, default=1)
    ap.add_argument("--ram-mb", type=int, default=1024)
    ap.add_argument("--disk-mb", type=int, default=10240)
    ap.add_argument("--pool", default="research", help="Target Proxmox resource pool (default: research)")
    ap.add_argument("--stopped", action="store_true", help="Instance is ADMIN_down")
    ap.add_argument("--pin-primary", help="Pin primary node (e.g. existing VM node) when selecting replica")

    # Batch simulation mode
    ap.add_argument("--plan-all", help="Simulate placement for all instances in ganeti instances-table.txt")

    args = ap.parse_args()
    if args.config:
        load_placement_config(args.config)
    if args.pool not in VMID_RANGES:
        ap.error("Unknown --pool '{}' (configured ranges: {})".format(args.pool, ", ".join(sorted(VMID_RANGES))))

    if args.resources:
        with open(args.resources) as f:
            resources = json.load(f)
        replications = []
        if args.replication and os.path.exists(args.replication):
            with open(args.replication) as f:
                replications = json.load(f)
    elif args.pve_host:
        resources = fetch_pve_json(args.pve_host, "/cluster/resources", args.kssh, args.debug)
        try:
            replications = fetch_pve_json(args.pve_host, "/cluster/replication", args.kssh, args.debug)
        except Exception:
            replications = []
    else:
        ap.error("Specify either --resources <json> or --pve-host <host>")

    nodes, used_vmids, existing_names = load_cluster_state(
        resources, replications, storage_name=args.storage, debug_enabled=args.debug
    )

    if args.plan_all:
        with open(args.plan_all) as f:
            lines = [l.rstrip("\n") for l in f if l.strip()]
        hdr = lines[0].split("|")
        rows = [dict(zip(hdr, l.split("|"))) for l in lines[1:]]
        # Pinned pilot VMs first, then alphabetical
        rows.sort(key=lambda r: (0 if r["Instance"] in PINNED_VMIDS else 1, r["Instance"]))

        print("{:<24} {:>4} {:<8} {:<6} {:<6} {:>4} {:>7} {:>8}  {}".format(
            "INSTANCE", "VMID", "POOL", "NODE", "REP", "vCPU", "RAM_MiB", "DISK_GiB", "STATUS"))
        print("-" * 92)
        for r in rows:
            name = r["Instance"]
            if name in existing_names:
                vid, node = existing_names[name]
                print("{:<24} {:>4} {:<8} {:<6} {:<6} {:>4} {:>7} {:>8}  ALREADY_ON_PVE".format(
                    name, vid, "-", node, "-", "-", "-", "-"))
                continue
            is_running = (r["Status"] == "running")
            vcpus = int(r["VCPUs"]) if r["VCPUs"].isdigit() else 0
            ram_mb = int(r["Memory"]) if r["Memory"].isdigit() else 0
            disk_mb = sum(int(x) for x in r["Disk_sizes"].split(",") if x.isdigit())
            tags = [t for t in r.get("Tags", "").split(",") if t]
            pool = classify_pool(tags, r["Status"])
            vmid = allocate_vmid(name, pool, used_vmids)
            used_vmids.add(vmid)
            primary, replica, _ = select_nodes(
                nodes, name, vcpus, ram_mb, disk_mb, is_running, args.debug
            )
            apply_virtual_placement(nodes, name, primary, replica, vcpus, ram_mb, disk_mb, is_running)
            print("{:<24} {:>4} {:<8} {:<6} {:<6} {:>4} {:>7} {:>8.1f}  {}".format(
                name, vmid, pool, primary, replica, vcpus, ram_mb, disk_mb / 1024.0, r["Status"]))

        print("\n=== PROJECTED POST-MIGRATION BALANCE (EXCLUDING TRANSIENT VMIDS {}) ===".format(
            sorted(TRANSIENT_VMIDS) if TRANSIENT_VMIDS else "none"))
        for nname, n in sorted(nodes.items()):
            print("  {}: running={:2d}  eff_vcpu={:5.1f}/{:<2d}  eff_ram={:5.1f}/{:.0f}GiB  "
                  "pri_disk={:6.1f}GiB  rep_disk={:6.1f}GiB  total_zfs={:6.1f}GiB".format(
                      nname, n["running_count"], n["eff_vcpus"], n["maxcpu"],
                      n["eff_ram"] / (1024.0 ** 3), n["maxmem"] / (1024.0 ** 3),
                      n["prov_disk"] / (1024.0 ** 3), n["rep_disk"] / (1024.0 ** 3),
                      (n["prov_disk"] + n["rep_disk"]) / (1024.0 ** 3)))
        return

    if not args.vm:
        ap.error("Specify either --vm <instance> or --plan-all <instances-table.txt>")

    if args.vm in existing_names:
        vid, node = existing_names[args.vm]
        log("WARN", "Instance {} already exists on PVE as VMID {} on {}".format(args.vm, vid, node))

    vmid = allocate_vmid(args.vm, args.pool, used_vmids)
    primary, replica, scored = select_nodes(
        nodes, args.vm, args.vcpus, args.ram_mb, args.disk_mb,
        is_running=(not args.stopped), debug_enabled=args.debug,
        pin_primary=args.pin_primary
    )
    score_str = ",".join("{}:{:.4f}".format(n, s) for s, n in scored)
    print("PLACE_VMID={}".format(vmid))
    print("PLACE_PRIMARY={}".format(primary))
    print("PLACE_REPLICA={}".format(replica))
    print("PLACE_POOL={}".format(args.pool))
    print("PLACE_SCORES={}".format(score_str))


if __name__ == "__main__":
    main()
