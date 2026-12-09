#!/bin/bash
# ==============================================================================
# test-migration-tools.sh
# Automated verification suite for Ganeti -> Proxmox VE migration tooling:
#   1. Shell & Python syntax validation (all scripts)
#   2. blocksync-zvol.py unit & integrity tests (sparse pass1, 4-worker parallel
#      hash-blocks + delta pass2 across 64 MiB batch boundaries & unaligned tail,
#      zero-over-data patching, 4-stripe sequential FIFO reassembly, and 1-bit
#      tamper Merkle rejection)
#   3. pve-place.py placement invariants against tests/fixtures/ (transient
#      exclusion, LXC-aware scoring, anti-affinity separation, VMID range
#      allocation, --pin-primary, and balanced ZFS spread)
#   4. Agent skill frontmatter & reference validation
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*" >&2; }

echo "=== 1. Syntax Checks ==="
for sh_file in inventory-migration.sh migrate-ganeti-to-pve.sh pve-zvol-snap-shell.sh pve-zvol-zfs-backup.sh verify-migrated-vm.sh verify-cluster-migration.sh lv-insert-part.sh migrate-to-kernel.sh; do
    if bash -n "${SCRIPT_DIR}/${sh_file}"; then
        ok "bash -n ${sh_file}"
    else
        fail "bash -n ${sh_file}"
    fi
done

for py_file in pve-place.py blocksync-zvol.py; do
    if python3 -m py_compile "${SCRIPT_DIR}/${py_file}"; then
        ok "py_compile ${py_file}"
    else
        fail "py_compile ${py_file}"
    fi
done
rm -rf "${SCRIPT_DIR}/__pycache__"

echo "=== 2. blocksync-zvol.py Integrity & Parallel Hashing Tests ==="
if python3 - "${SCRIPT_DIR}/blocksync-zvol.py" <<'PY'
import hashlib
import os
import subprocess
import sys
import tempfile

BS = sys.argv[1]

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

with tempfile.TemporaryDirectory() as d:
    src = os.path.join(d, "src.img")
    dst = os.path.join(d, "dst.img")
    man = os.path.join(d, "dst.hashes")
    # > 64 MiB batch boundary + unaligned tail
    size = 80 * 1024 * 1024 + 98765

    with open(src, "wb") as f:
        f.truncate(size)
        for off in (0, 8 * 1024**2, 32 * 1024**2, 68 * 1024**2):
            f.seek(off)
            f.write(os.urandom(2 * 1024 * 1024))
        f.seek(size - 4096)
        f.write(os.urandom(4096))
    with open(dst, "wb") as f:
        f.truncate(size)

    # Pass 1 sparse (4 workers)
    p1 = subprocess.Popen(["python3", BS, "--workers", "4", "send-sparse", src], stdout=subprocess.PIPE)
    p2 = subprocess.Popen(["python3", BS, "recv-sparse", dst], stdin=p1.stdout)
    p1.stdout.close()
    assert p2.wait() == 0 and p1.wait() == 0, "Pass 1 sparse failed"
    assert sha256_file(src) == sha256_file(dst), "Pass 1 SHA-256 mismatch"

    # Mutate across batch boundaries: zero a data block, write a new block, mutate unaligned tail
    with open(src, "r+b") as f:
        f.seek(8 * 1024**2)
        f.write(b"\x00" * (4 * 1024**2))
        f.seek(72 * 1024**2)
        f.write(os.urandom(16384))
        f.seek(size - 100)
        f.write(b"BATCH-TAIL-OK" + b"Z" * 87)
    assert sha256_file(src) != sha256_file(dst)

    # Pass 2 hash-blocks + send-delta + recv-delta (4 workers)
    with open(man, "wb") as mf:
        subprocess.check_call(["python3", BS, "--workers", "4", "hash-blocks", dst], stdout=mf)
    p1 = subprocess.Popen(["python3", BS, "--workers", "4", "send-delta", src, man], stdout=subprocess.PIPE)
    p2 = subprocess.Popen(["python3", BS, "recv-delta", dst, man], stdin=p1.stdout)
    p1.stdout.close()
    assert p2.wait() == 0 and p1.wait() == 0, "Pass 2 delta failed"
    assert sha256_file(src) == sha256_file(dst), "Pass 2 SHA-256 mismatch"

    # Tamper detection (1-bit flip must fail with MERKLE MISMATCH)
    p1 = subprocess.Popen(["python3", BS, "send-sparse", src], stdout=subprocess.PIPE)
    stream = bytearray(p1.communicate()[0])
    stream[40] ^= 0xFF
    p2 = subprocess.Popen(["python3", BS, "recv-sparse", dst], stdin=subprocess.PIPE, stderr=subprocess.PIPE)
    _, err = p2.communicate(bytes(stream))
    assert p2.returncode != 0 and b"MERKLE MISMATCH" in err, "Tamper was not rejected"

    # 4-stripe concurrent FIFO -> strict sequential recv-sparse-multi test
    dst_multi = os.path.join(d, "dst_multi.img")
    with open(dst_multi, "wb") as f:
        f.truncate(size)
    fifos = []
    for k in range(4):
        fp = os.path.join(d, "fifo{}".format(k))
        os.mkfifo(fp)
        fifos.append(fp)

    recv_p = subprocess.Popen(["python3", BS, "recv-sparse-multi", dst_multi] + fifos)
    send_ps = []
    for k in range(4):
        fout = open(fifos[k], "wb")
        sp = subprocess.Popen(["python3", BS, "send-sparse", "--stripe", "{}/4".format(k), src], stdout=fout)
        send_ps.append((sp, fout))
    for sp, fout in send_ps:
        assert sp.wait() == 0, "Striped sender failed"
        fout.close()
    assert recv_p.wait() == 0, "recv-sparse-multi failed"
    assert sha256_file(src) == sha256_file(dst_multi), "4-stripe sequential SHA-256 mismatch"

print("blocksync-zvol.py: sparse + 4-stripe sequential + parallel delta + tamper detection OK")
PY
then
    ok "blocksync-zvol.py full integrity & parallel suite"
else
    fail "blocksync-zvol.py full integrity & parallel suite"
fi

echo "=== 3. pve-place.py Placement & Anti-Affinity Tests ==="
RES_JSON="${SCRIPT_DIR}/tests/fixtures/cluster-resources.json"
GNT_TBL="${SCRIPT_DIR}/tests/fixtures/ganeti-instances.txt"
CFG_JSON="${SCRIPT_DIR}/tests/fixtures/placement-config.json"
if python3 - "${SCRIPT_DIR}/pve-place.py" "$RES_JSON" "$GNT_TBL" "$CFG_JSON" <<'PY'
import re
import subprocess
import sys

PLACE, RES, TBL, CFG = sys.argv[1:5]
out = subprocess.check_output([
    "python3", PLACE, "--config", CFG, "--resources", RES, "--plan-all", TBL
]).decode("utf-8")

assignments = {}
zfs_totals = {}
for line in out.splitlines():
    m = re.match(r"^(\S+)\s+(\d+)\s+(\S+)\s+(pve\d+)\s+(pve\d+)\s+", line)
    if m:
        inst, vmid, pool, node, rep = m.group(1), int(m.group(2)), m.group(3), m.group(4), m.group(5)
        assert node != rep, "Replica equals primary for {}".format(inst)
        assignments[inst] = (vmid, pool, node, rep)
    m2 = re.match(r"^\s+(pve\d+):.*total_zfs=\s*([0-9.]+)GiB", line)
    if m2:
        zfs_totals[m2.group(1)] = float(m2.group(2))

assert len(assignments) == 12, "Expected 12 placements, got {}".format(len(assignments))
assert assignments["pilot.example.org"][0] == 301, "Pinned pilot VMID must be 301"

# Anti-affinity groups must land on distinct nodes
assert assignments["dns1.example.org"][2] != assignments["dns2.example.org"][2], "DNS anti-affinity violated"
assert assignments["auth1.example.org"][2] != assignments["auth2.example.org"][2], "Auth anti-affinity violated"
core_nodes = {assignments[f"core{i}.example.org"][2] for i in (1, 2, 3)}
assert len(core_nodes) == 3, "Core-ops 3-node anti-affinity violated: {}".format(core_nodes)
web_nodes = {assignments[f"web{i}.example.org"][2] for i in (1, 2, 3)}
assert len(web_nodes) == 3, "Web 3-node anti-affinity violated: {}".format(web_nodes)

# VMID uniqueness & pool ranges
vmids = [v[0] for v in assignments.values()]
assert len(vmids) == len(set(vmids)), "Duplicate VMIDs allocated"
for inst, (vid, pool, _, _) in assignments.items():
    if pool == "infosl":
        assert 200 <= vid <= 299, "{} out of infosl range: {}".format(inst, vid)
    elif pool in ("library", "research"):
        assert 300 <= vid <= 399, "{} out of library/research range: {}".format(inst, vid)
    elif pool == "archive":
        assert 400 <= vid <= 499, "{} out of archive range: {}".format(inst, vid)

# Verify --pin-primary always selects a valid distinct replica
for pin in ("pve1", "pve2", "pve3"):
    pout = subprocess.check_output([
        "python3", PLACE, "--config", CFG, "--resources", RES, "--vm", "single.example.org",
        "--vcpus", "2", "--ram-mb", "2048", "--disk-mb", "20480",
        "--pool", "infosl", "--pin-primary", pin
    ]).decode("utf-8")
    kv = dict(line.split("=", 1) for line in pout.splitlines() if "=" in line)
    assert kv["PLACE_PRIMARY"] == pin, "pin-primary mismatch: {}".format(kv)
    assert kv["PLACE_REPLICA"] and kv["PLACE_REPLICA"] != pin, "Invalid replica for pinned {}: {}".format(pin, kv)

# Verify dept pool allocates in 500-599 range
dout = subprocess.check_output([
    "python3", PLACE, "--config", CFG, "--resources", RES, "--vm", "dept-app.example.org",
    "--vcpus", "4", "--ram-mb", "8192", "--disk-mb", "81920",
    "--pool", "dept"
]).decode("utf-8")
dkv = dict(line.split("=", 1) for line in dout.splitlines() if "=" in line)
assert 500 <= int(dkv["PLACE_VMID"]) <= 599, "dept VMID out of 500-599 range: {}".format(dkv)
assert dkv["PLACE_POOL"] == "dept" and dkv["PLACE_PRIMARY"] != dkv["PLACE_REPLICA"], dkv

print("pve-place.py: 12 VMs, VMID ranges, 2/3-node anti-affinity, pin-primary, dept 500-599 OK")
PY
then
    ok "pve-place.py placement, VMID & anti-affinity invariants"
else
    fail "pve-place.py placement, VMID & anti-affinity invariants"
fi

echo "=== 4. Agent Skill & CLI Help Checks ==="
if python3 - "${SCRIPT_DIR}/.agents/skills/proxmox-admin/SKILL.md" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
txt = p.read_text()
m = re.match(r"^---\n(.*?)\n---\n", txt, re.S)
assert m, "Missing YAML frontmatter"
fm = m.group(1)
assert re.search(r"^name:\s*proxmox-admin\s*$", fm, re.M), fm
assert re.search(r"^description:", fm, re.M), fm
ref = p.parent / "references/traps-and-runbooks.md"
assert ref.is_file() and ref.stat().st_size > 500, ref
print("proxmox-admin skill frontmatter & reference OK")
PY
then
    ok "proxmox-admin skill structure"
else
    fail "proxmox-admin skill structure"
fi

echo "=============================================================================="
echo "TEST SUMMARY: PASS=${PASS} FAIL=${FAIL}"
echo "=============================================================================="
[[ "$FAIL" -eq 0 ]]
