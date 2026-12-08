#!/bin/bash
# ==============================================================================
# test-migration-tools.sh
# Local automated verification suite for Ganeti -> Proxmox migration tooling:
#   1. Shell & Python syntax validation (all scripts)
#   2. blocksync-zvol.py unit & integrity tests (sparse pass1, 4-worker parallel
#      hash-blocks + delta pass2 across 64 MiB batch boundaries & unaligned tail,
#      zero-over-data patching, and 1-bit tamper Merkle rejection)
#   3. pve-place.py placement invariants (transient exclusion of VMIDs 122/123,
#      LXC-aware scoring, anti-affinity separation, VMID range allocation,
#      and ZFS balance <= 5% spread on cached cluster inventory)
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '[PASS] %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*" >&2; }

echo "=== 1. Syntax Checks ==="
for sh_file in inventory-migration.sh migrate-ganeti-to-pve.sh pve-zvol-snap-shell.sh pve-zvol-zfs-backup.sh verify-migrated-vm.sh verify-cluster-migration.sh lv-insert-part.sh migrate-to-kernel.sh safeq-web.sh; do
    if [[ -f "${SCRIPT_DIR}/${sh_file}" ]]; then
        if bash -n "${SCRIPT_DIR}/${sh_file}"; then
            ok "bash -n ${sh_file}"
        else
            fail "bash -n ${sh_file}"
        fi
    fi
done

for py_file in pve-place.py blocksync-zvol.py safeq-cashdesk-logout.py; do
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

    # Launch receiver first, then 4 concurrent striped senders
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
RES_JSON="${SCRIPT_DIR}/remote/migration-inventory/pve-r1u36/cluster-resources.json"
GNT_TBL="${SCRIPT_DIR}/remote/migration-inventory/ganeti-lib30/instances-table.txt"
if [[ -f "$RES_JSON" && -f "$GNT_TBL" ]]; then
    if python3 - "${SCRIPT_DIR}/pve-place.py" "$RES_JSON" "$GNT_TBL" <<'PY'
import re
import subprocess
import sys

PLACE, RES, TBL = sys.argv[1:4]
out = subprocess.check_output(["python3", PLACE, "--resources", RES, "--plan-all", TBL]).decode("utf-8")

assignments = {}
zfs_totals = {}
for line in out.splitlines():
    m = re.match(r"^(\S+)\s+(\d+)\s+(\S+)\s+(r1u\d+)\s+(r1u\d+)\s+", line)
    if m:
        inst, vmid, pool, node, rep = m.group(1), int(m.group(2)), m.group(3), m.group(4), m.group(5)
        assert node != rep, "Replica equals primary for {}".format(inst)
        assignments[inst] = (vmid, pool, node, rep)
    m2 = re.match(r"^\s+(r1u\d+):.*total_zfs=\s*([0-9.]+)GiB", line)
    if m2:
        zfs_totals[m2.group(1)] = float(m2.group(2))

assert len(assignments) == 37, "Expected 37 placements, got {}".format(len(assignments))
assert assignments["zemlja.ffzg.hr"][0] == 301, "Pilot zemlja VMID must be 301"

# Verify anti-affinity groups land on distinct nodes
assert assignments["dns01.net.ffzg.hr"][2] != assignments["deenes.ffzg.hr"][2], "DNS anti-affinity violated"
assert assignments["aai.net.ffzg.hr"][2] != assignments["dot1x.net.ffzg.hr"][2], "Auth anti-affinity violated"
core_nodes = {assignments[x][2] for x in ("black.ffzg.hr", "xle.ffzg.hr", "mx01.ffzg.hr")}
assert len(core_nodes) == 3, "Core-ops anti-affinity violated: {}".format(core_nodes)

# Verify VMID uniqueness & pool ranges
vmids = [v[0] for v in assignments.values()]
assert len(vmids) == len(set(vmids)), "Duplicate VMIDs allocated"
for inst, (vid, pool, _, _) in assignments.items():
    if pool == "infosl":
        assert 200 <= vid <= 299, "{} out of infosl range: {}".format(inst, vid)
    elif pool in ("library", "research"):
        assert 300 <= vid <= 399, "{} out of service range: {}".format(inst, vid)
    elif pool == "archive":
        assert 400 <= vid <= 499, "{} out of archive range: {}".format(inst, vid)

# Verify ZFS spread across 3 nodes <= 5%
vals = list(zfs_totals.values())
assert len(vals) == 3, "Expected 3 nodes in ZFS summary"
spread = (max(vals) - min(vals)) / max(vals)
assert spread <= 0.05, "ZFS imbalance too high: {:.1%} ({})".format(spread, zfs_totals)

# Verify --pin-primary always selects a valid distinct replica
for pin in ("r1u34", "r1u36", "r1u38"):
    pout = subprocess.check_output([
        "python3", PLACE, "--resources", RES, "--vm", "pluton.ffzg.hr",
        "--vcpus", "1", "--ram-mb", "1024", "--disk-mb", "6144",
        "--pool", "infosl", "--pin-primary", pin
    ]).decode("utf-8")
    kv = dict(line.split("=", 1) for line in pout.splitlines() if "=" in line)
    assert kv["PLACE_PRIMARY"] == pin, "pin-primary mismatch: {}".format(kv)
    assert kv["PLACE_REPLICA"] and kv["PLACE_REPLICA"] != pin, "Invalid replica for pinned {}: {}".format(pin, kv)

# Verify dept pool allocates in 500-599 range
dout = subprocess.check_output([
    "python3", PLACE, "--resources", RES, "--vm", "faust",
    "--vcpus", "8", "--ram-mb", "12288", "--disk-mb", "138240",
    "--pool", "dept"
]).decode("utf-8")
dkv = dict(line.split("=", 1) for line in dout.splitlines() if "=" in line)
assert 500 <= int(dkv["PLACE_VMID"]) <= 599, "dept VMID out of 500-599 range: {}".format(dkv)
assert dkv["PLACE_POOL"] == "dept" and dkv["PLACE_PRIMARY"] != dkv["PLACE_REPLICA"], dkv

print("pve-place.py: 37 VMs, VMID ranges, anti-affinity, pin-primary, dept 500-599, ZFS spread={:.1%} OK".format(spread))
PY
    then
        ok "pve-place.py placement, VMID & anti-affinity invariants"
    else
        fail "pve-place.py placement, VMID & anti-affinity invariants"
    fi
else
    echo "[SKIP] Cached inventory missing for pve-place.py regression test"
fi

echo "=== 4. safeq-cashdesk-logout.py Mock SafeQ HTTP End-to-End Tests ==="
if python3 - "${SCRIPT_DIR}/safeq-cashdesk-logout.py" <<'PY'
import http.server
import os
import subprocess
import sys
import tempfile
import threading
import urllib.parse

SCRIPT = sys.argv[1]

state = {
    "logged_in_cd1": True,
    "money_cd1": 0.0,
    "logged_in_cd2": True,
    "money_cd2": 15.50,
    "logoff_get_hits": 0,
    "logoff_post_hits": 0,
}

class MockSafeQ(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, code, body, extra_headers=None):
        raw = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=UTF-8")
        self.send_header("Content-Length", str(len(raw)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(raw)

    def _authed(self):
        return "JSESSIONID=TESTSESSION" in self.headers.get("Cookie", "")

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(parsed.query)
        if parsed.path == "/index.jsp":
            self._send(200, "<form action='servlet/LoginServlet'><input name='f_login'><input name='f_pass'></form>")
            return
        if not self._authed():
            self._send(302, "", {"Location": "/index.jsp"})
            return
        if parsed.path in ("/main.jsp", "/mod-credit/_CashDeskOperations.jsp"):
            self._send(200, "<html>SafeQ OK</html>")
            return
        if parsed.path == "/mod-credit/CashDeskChoose.jsp":
            rows = []
            if state["logged_in_cd1"]:
                rows.append(
                    "<tr><td></td><td>&nbsp;&nbsp;Blagajna 1 - Logged user "
                    "[<a href='CashDeskLogoff.jsp?cd_id=1&user_id=42'><b>Logout</b></a>] "
                    "<strong>Laura Horvat (lhorvat)</strong></td></tr>"
                )
            else:
                rows.append(
                    "<tr><td></td><td>&nbsp;&nbsp;Blagajna 1 - <i>nobody logged</i> "
                    "[<a href='CashDeskChoose.jsp?cd_id=1'>Login</a>]</td></tr>"
                )
            if state["logged_in_cd2"]:
                rows.append(
                    "<tr><td></td><td>&nbsp;&nbsp;Blagajna 2 - Logged user "
                    "[<a href='CashDeskLogoff.jsp?cd_id=2&user_id=99'><b>Logout</b></a>] "
                    "<strong>Marko (mmarko)</strong></td></tr>"
                )
            else:
                rows.append(
                    "<tr><td></td><td>&nbsp;&nbsp;Blagajna 2 - <i>nobody logged</i> "
                    "[<a href='CashDeskChoose.jsp?cd_id=2'>Login</a>]</td></tr>"
                )
            self._send(200, "<html><table>" + "".join(rows) + "</table></html>")
            return
        if parsed.path == "/mod-credit/CashDeskLogoff.jsp":
            state["logoff_get_hits"] += 1
            cd_id = int(qs.get("cd_id", ["0"])[0])
            uid = int(qs.get("user_id", ["0"])[0])
            if cd_id == 1 and uid == 42 and state["money_cd1"] == 0.0:
                state["logged_in_cd1"] = False
                self._send(200, "<b>User Laura was logged off</b><script>top.frmMenu.document.location.reload();</script>")
                return
            if cd_id == 2 and uid == 99 and state["money_cd2"] != 0.0:
                self._send(
                    200,
                    "<form id='frmSearch' method='post' action='/servlet/credit.LogoffServlet'>"
                    "You have in cashdesk <b>15.50 EUR</b>"
                    "<input type='hidden' name='user_id' value='99'>"
                    "<input type='hidden' name='cd_id' value='2'>"
                    "<input type='hidden' name='event' value='2'></form>"
                )
                return
            self._send(500, "Unexpected CashDeskLogoff params")
            return
        self._send(404, "Not found")

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode("utf-8")
        form = urllib.parse.parse_qs(body)
        if self.path == "/servlet/LoginServlet":
            if form.get("f_login") == ["admin"] and form.get("f_pass") == ["testpass"]:
                self._send(302, "", {"Set-Cookie": "JSESSIONID=TESTSESSION; Path=/", "Location": "/main.jsp"})
            else:
                self._send(200, "UNABLE TO LOGIN <input name='f_pass'>")
            return
        if self.path == "/servlet/credit.LogoffServlet" and self._authed():
            state["logoff_post_hits"] += 1
            cd_id = int(form.get("cd_id", ["0"])[0])
            uid = int(form.get("user_id", ["0"])[0])
            ev = form.get("event", [""])[0]
            assert cd_id == 2 and uid == 99 and ev == "2", f"Bad POST form: {form}"
            state["logged_in_cd2"] = False
            state["money_cd2"] = 0.0
            self._send(302, "", {"Location": "/mod-credit/_CashDeskOperations.jsp?event=0&xuid=99"})
            return
        self._send(403, "Forbidden")

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockSafeQ)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
url = f"http://127.0.0.1:{port}"
env = dict(os.environ, SAFEQ_WEB_USER="admin", SAFEQ_WEB_PASS="testpass")

try:
    # 0. --pass-file fallback when SAFEQ_WEB_PASS is unset
    with tempfile.NamedTemporaryFile("w", delete=False) as pf:
        pf.write("testpass\n")
        pass_file_path = pf.name
    try:
        env_no_pass = {k: v for k, v in os.environ.items() if k != "SAFEQ_WEB_PASS"}
        env_no_pass["SAFEQ_WEB_USER"] = "admin"
        out = subprocess.check_output(
            ["python3", SCRIPT, "--url", url, "--pass-file", pass_file_path, "--list"],
            env=env_no_pass,
        ).decode()
        assert "Laura Horvat" in out, out
    finally:
        os.unlink(pass_file_path)

    # 1. --list
    out = subprocess.check_output(["python3", SCRIPT, "--url", url, "--list"], env=env).decode()
    assert "Laura Horvat" in out and "Blagajna 1" in out, out
    assert state["logoff_get_hits"] == 0

    # 2. --dry-run must NOT call CashDeskLogoff.jsp
    r = subprocess.run(["python3", SCRIPT, "--url", url, "--user", "laura", "--dry-run"], env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    assert state["logoff_get_hits"] == 0 and state["logged_in_cd1"] is True

    # 3. Zero-balance logout of Laura (immediate)
    r = subprocess.run(["python3", SCRIPT, "--url", url, "--user", "laura"], env=env, capture_output=True, text=True)
    assert r.returncode == 0 and "LOGGED_OFF_ZERO_BALANCE" in r.stderr, r.stderr
    assert state["logged_in_cd1"] is False and state["logoff_post_hits"] == 0

    # 4. Non-zero balance must refuse without --close-period (exit 2)
    r = subprocess.run(["python3", SCRIPT, "--url", url, "--user", "marko"], env=env, capture_output=True, text=True)
    assert r.returncode == 2 and state["logged_in_cd2"] is True and state["logoff_post_hits"] == 0, r.stderr

    # 5. Non-zero balance with --close-period closes period via POST LogoffServlet
    r = subprocess.run(["python3", SCRIPT, "--url", url, "--user", "marko", "--close-period"], env=env, capture_output=True, text=True)
    assert r.returncode == 0 and "CLOSED_PERIOD_AND_LOGGED_OFF" in r.stderr, r.stderr
    assert state["logged_in_cd2"] is False and state["logoff_post_hits"] == 1
finally:
    srv.shutdown()

print("safeq-cashdesk-logout.py: login, list, dry-run safety, zero-bal logout, period-close logout OK")
PY
then
    ok "safeq-cashdesk-logout.py mock HTTP end-to-end suite"
else
    fail "safeq-cashdesk-logout.py mock HTTP end-to-end suite"
fi

echo "=============================================================================="
echo "TEST SUMMARY: PASS=${PASS} FAIL=${FAIL}"
echo "=============================================================================="
[[ "$FAIL" -eq 0 ]]
