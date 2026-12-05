#!/usr/bin/env python3
"""
blocksync-zvol.py - Zero-dependency pipelined sparse block streamer & SHA-256 delta sync.

Compatible with Python 3.5+ (Debian 9 Ganeti nodes and Debian 12 Proxmox hosts).

Modes:
  send-sparse <src> [--stripe k/N]
      Stream non-zero chunks of <src> (or stripe k of N where block_idx % N == k)
      to stdout with async reader/writer pipelining + Merkle SHA-256 trailer.
  recv-sparse <dst>
      Receive single sparse stream from stdin into <dst> (pipelined) + verify Merkle.
  recv-sparse-multi <dst> <fifo0> [<fifo1> ...]
      Read N concurrent striped streams in parallel threads (parallel SSH + parallel
      SHA-256 verification) and write blocks 0, 1, 2, ... in 100% STRICT SEQUENTIAL
      ORDER to <dst> so ZFS ZVOL allocations remain contiguous with zero interleaving.
  hash-blocks <dst>
      Output per-block SHA-256 manifest of <dst> to stdout (4-thread parallel).
  send-delta <src> <manifest>
      Compare <src> against <manifest>; stream ONLY changed chunks + final Merkle.
  recv-delta <dst> <manifest>
      Patch changed chunks from stdin into <dst>, fsync, and verify final Merkle.

Wire frame format (binary, big-endian):
  Header:  b'BSZV0001' (8B) | total_size (Q, 8B) | block_size (I, 4B)
  Chunk:   offset (Q, 8B)   | length (I, 4B)     | payload (length B)
  Trailer: offset=0xFFFFFFFFFFFFFFFF (Q, 8B) | length=32 (I, 4B) | merkle_root (32B)
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import queue
import struct
import sys
import threading
import time

MAGIC_STREAM = b"BSZV0001"
MAGIC_HASHES = b"BSHM0001"
EOF_OFFSET = 0xFFFFFFFFFFFFFFFF
DEFAULT_BLOCK_SIZE = 4 * 1024 * 1024  # 4 MiB
DEFAULT_WORKERS = 4
BATCH_BLOCKS = 16  # 64 MiB batch for parallel SHA-256


def log(msg):
    sys.stderr.write("[blocksync] {}\n".format(msg))
    sys.stderr.flush()


def get_size(fd):
    return os.lseek(fd, 0, os.SEEK_END)


def read_exact(stream, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = stream.read(n - len(buf))
        if not chunk:
            raise EOFError("Unexpected EOF after {}/{} bytes".format(len(buf), n))
        buf.extend(chunk)
    return bytes(buf)


def is_all_zero(data, zero_ref):
    if len(data) == len(zero_ref):
        return data == zero_ref
    return data == (b"\x00" * len(data))


def read_block(fd, src_path, offset, to_read):
    data = os.read(fd, to_read)
    while len(data) < to_read:
        more = os.read(fd, to_read - len(data))
        if not more:
            raise EOFError("Short read on {} at offset {}".format(src_path, offset))
        data += more
    return data


def write_all(fd, offset, data):
    os.lseek(fd, offset, os.SEEK_SET)
    written = 0
    length = len(data)
    while written < length:
        w = os.write(fd, data[written:])
        if w <= 0:
            raise IOError("Short write at offset {}".format(offset + written))
        written += w


def sha256_bytes(data):
    return hashlib.sha256(data).digest()


def parse_stripe(stripe_str):
    if not stripe_str:
        return 0, 1
    parts = stripe_str.split("/")
    if len(parts) != 2:
        raise ValueError("Invalid --stripe format (expected k/N): {}".format(stripe_str))
    k, n = int(parts[0]), int(parts[1])
    if n < 1 or k < 0 or k >= n:
        raise ValueError("Invalid stripe bounds: {}/{}".format(k, n))
    return k, n


def send_sparse(src_path, block_size, workers=DEFAULT_WORKERS, stripe_k=0, stripe_n=1, debug=False):
    """Stream non-zero blocks (for stripe k of N) with async reader->writer pipelining."""
    t0 = time.time()
    fd = os.open(src_path, os.O_RDONLY)
    try:
        total_size = get_size(fd)
        num_blocks = (total_size + block_size - 1) // block_size
        out = sys.stdout.buffer
        out.write(struct.pack(">8sQI", MAGIC_STREAM, total_size, block_size))
        out.flush()

        zero_ref = b"\x00" * block_size
        zero_hash = hashlib.sha256(zero_ref).digest()
        merkle = hashlib.sha256()

        # Bounded queue decouples disk read + parallel SHA-256 from stdout/SSH write
        q = queue.Queue(maxsize=4)
        err_box = [None]

        def producer():
            try:
                def analyze(item):
                    off, data = item
                    if is_all_zero(data, zero_ref):
                        bh = zero_hash if len(data) == block_size else sha256_bytes(data)
                        return (off, None, bh)
                    return (off, data, sha256_bytes(data))

                # For striped mode, use fewer threads per process since N processes run concurrently
                eff_workers = max(1, workers if stripe_n == 1 else max(1, workers // 2))
                batch_sz = BATCH_BLOCKS if stripe_n == 1 else 4
                idx = stripe_k
                with ThreadPoolExecutor(max_workers=eff_workers) as pool:
                    while idx < num_blocks:
                        batch = []
                        for _ in range(batch_sz):
                            if idx >= num_blocks:
                                break
                            off = idx * block_size
                            to_read = min(block_size, total_size - off)
                            os.lseek(fd, off, os.SEEK_SET)
                            data = read_block(fd, src_path, off, to_read)
                            batch.append((off, data))
                            idx += stripe_n
                        results = list(pool.map(analyze, batch))
                        q.put(results)
            except Exception as e:
                err_box[0] = e
            finally:
                q.put(None)

        t = threading.Thread(target=producer, daemon=True)
        t.start()

        blocks_total = 0
        blocks_sent = 0
        blocks_zero = 0
        bytes_sent = 0

        while True:
            results = q.get()
            if results is None:
                break
            for off, data, bh in results:
                blocks_total += 1
                merkle.update(bh)
                if data is None:
                    blocks_zero += 1
                else:
                    blocks_sent += 1
                    bytes_sent += len(data)
                    out.write(struct.pack(">QI", off, len(data)))
                    out.write(data)
                if debug and stripe_k == 0 and (blocks_total % (256 // max(1, min(stripe_n, 4))) == 0):
                    elapsed = max(time.time() - t0, 0.001)
                    approx_scanned = min(off + block_size, total_size)
                    log("send-sparse[{}/{}] progress: {:.1f}/{:.1f} GiB ({:.1f} MiB/s agg)".format(
                        stripe_k, stripe_n, approx_scanned / (1024.0 ** 3),
                        total_size / (1024.0 ** 3), (approx_scanned / (1024.0 ** 2)) / elapsed))

        t.join()
        if err_box[0] is not None:
            raise err_box[0]

        root = merkle.digest()
        out.write(struct.pack(">QI", EOF_OFFSET, len(root)))
        out.write(root)
        out.flush()

        elapsed = max(time.time() - t0, 0.001)
        log("send-sparse[{}/{}] DONE: blocks={} (sent={} zero={}) wire={:.1f}MiB elapsed={:.1f}s ({:.1f}MiB/s stripe) merkle={}".format(
            stripe_k, stripe_n, blocks_total, blocks_sent, blocks_zero,
            bytes_sent / (1024.0 ** 2), elapsed, (bytes_sent / (1024.0 ** 2)) / elapsed,
            root.hex()))
    finally:
        os.close(fd)


def recv_sparse(dst_path, debug=False):
    """Receive single sparse stream with async stdin reader -> sequential ZVOL writer."""
    t0 = time.time()
    inp = sys.stdin.buffer
    hdr = read_exact(inp, 20)
    magic, total_size, block_size = struct.unpack(">8sQI", hdr)
    if magic != MAGIC_STREAM:
        raise ValueError("Invalid stream magic: {!r}".format(magic))

    fd = os.open(dst_path, os.O_RDWR)
    try:
        dst_size = get_size(fd)
        if dst_size != total_size:
            raise ValueError("Destination size {} != source size {}".format(dst_size, total_size))

        num_blocks = (total_size + block_size - 1) // block_size
        zero_hash = hashlib.sha256(b"\x00" * block_size).digest()
        block_hashes = [zero_hash] * num_blocks
        rem = total_size % block_size
        if rem != 0:
            block_hashes[-1] = hashlib.sha256(b"\x00" * rem).digest()

        q = queue.Queue(maxsize=8)
        err_box = [None]
        expected_root_box = [None]

        def reader():
            try:
                while True:
                    chdr = read_exact(inp, 12)
                    offset, length = struct.unpack(">QI", chdr)
                    if offset == EOF_OFFSET:
                        expected_root_box[0] = read_exact(inp, length)
                        break
                    if offset % block_size != 0 or offset + length > total_size:
                        raise ValueError("Invalid chunk bounds: offset={} len={} total={}".format(
                            offset, length, total_size))
                    data = read_exact(inp, length)
                    bh = sha256_bytes(data)
                    q.put((offset, data, bh))
            except Exception as e:
                err_box[0] = e
            finally:
                q.put(None)

        t = threading.Thread(target=reader, daemon=True)
        t.start()

        blocks_written = 0
        bytes_written = 0
        while True:
            item = q.get()
            if item is None:
                break
            offset, data, bh = item
            write_all(fd, offset, data)
            block_hashes[offset // block_size] = bh
            blocks_written += 1
            bytes_written += len(data)
            if debug and (blocks_written % 256 == 0):
                elapsed = max(time.time() - t0, 0.001)
                log("recv-sparse progress: written {} blocks ({:.1f} GiB, {:.1f} MiB/s)".format(
                    blocks_written, bytes_written / (1024.0 ** 3),
                    (bytes_written / (1024.0 ** 2)) / elapsed))

        t.join()
        if err_box[0] is not None:
            raise err_box[0]

        os.fsync(fd)
        merkle = hashlib.sha256()
        for bh in block_hashes:
            merkle.update(bh)
        actual_root = merkle.digest()
        if actual_root != expected_root_box[0]:
            raise ValueError("MERKLE MISMATCH: expected={} actual={}".format(
                expected_root_box[0].hex(), actual_root.hex()))

        elapsed = max(time.time() - t0, 0.001)
        log("recv-sparse DONE: VERIFIED merkle={} written={} blocks ({:.1f}MiB) elapsed={:.1f}s ({:.1f}MiB/s)".format(
            actual_root.hex(), blocks_written, bytes_written / (1024.0 ** 2),
            elapsed, (total_size / (1024.0 ** 2)) / elapsed))
    finally:
        os.close(fd)


def recv_sparse_multi(dst_path, fifo_paths, debug=False):
    """
    Read N striped streams concurrently (N parallel reader+SHA256 threads) and write
    blocks 0, 1, 2, ..., num_blocks-1 strictly sequentially to dst_path.
    Guarantees zero out-of-order ZFS ZVOL interleaving while saturating N SSH streams.
    """
    t0 = time.time()
    n = len(fifo_paths)
    if n < 1:
        raise ValueError("At least one input FIFO/file is required")

    queues = [queue.Queue(maxsize=4) for _ in range(n)]
    headers = [None] * n
    header_ready = [threading.Event() for _ in range(n)]
    expected_roots = [None] * n
    errors = [None] * n

    def stripe_reader(k, path):
        try:
            with open(path, "rb", buffering=1024 * 1024) as f:
                hdr = read_exact(f, 20)
                magic, total_size, block_size = struct.unpack(">8sQI", hdr)
                if magic != MAGIC_STREAM:
                    raise ValueError("Stripe {}: invalid magic {!r}".format(k, magic))
                headers[k] = (total_size, block_size)
                header_ready[k].set()

                while True:
                    chdr = read_exact(f, 12)
                    offset, length = struct.unpack(">QI", chdr)
                    if offset == EOF_OFFSET:
                        expected_roots[k] = read_exact(f, length)
                        break
                    if offset % block_size != 0 or offset + length > total_size:
                        raise ValueError("Stripe {}: invalid bounds offset={} len={}".format(k, offset, length))
                    idx = offset // block_size
                    if idx % n != k:
                        raise ValueError("Stripe {}: received out-of-stripe block idx={}".format(k, idx))
                    data = read_exact(f, length)
                    bh = sha256_bytes(data)
                    queues[k].put((idx, offset, data, bh))
        except Exception as e:
            errors[k] = e
            header_ready[k].set()
        finally:
            queues[k].put(None)

    threads = []
    for k, path in enumerate(fifo_paths):
        t = threading.Thread(target=stripe_reader, args=(k, path), daemon=True)
        t.start()
        threads.append(t)

    # Wait for all headers and confirm identical total_size & block_size
    for k in range(n):
        header_ready[k].wait()
        if errors[k] is not None:
            raise errors[k]
    total_size, block_size = headers[0]
    for k in range(1, n):
        if headers[k] != (total_size, block_size):
            raise ValueError("Stripe {} header {} != stripe 0 header {}".format(k, headers[k], headers[0]))

    fd = os.open(dst_path, os.O_RDWR)
    try:
        dst_size = get_size(fd)
        if dst_size != total_size:
            raise ValueError("Destination size {} != source size {}".format(dst_size, total_size))

        num_blocks = (total_size + block_size - 1) // block_size
        zero_hash = hashlib.sha256(b"\x00" * block_size).digest()
        rem = total_size % block_size
        tail_zero_hash = hashlib.sha256(b"\x00" * rem).digest() if rem != 0 else zero_hash

        stripe_merkles = [hashlib.sha256() for _ in range(n)]
        full_merkle = hashlib.sha256()
        # Lookahead slot per stripe: holds next non-zero block tuple (idx, offset, data, bh) or None (EOF)
        pending = [queues[k].get() for k in range(n)]

        blocks_written = 0
        bytes_written = 0

        # STRICT SEQUENTIAL WRITE LOOP: idx = 0, 1, 2, ..., num_blocks - 1
        for idx in range(num_blocks):
            k = idx % n
            item = pending[k]
            if item is not None and item[0] == idx:
                _, offset, data, bh = item
                write_all(fd, offset, data)
                stripe_merkles[k].update(bh)
                full_merkle.update(bh)
                blocks_written += 1
                bytes_written += len(data)
                pending[k] = queues[k].get()
            else:
                # Zero block skipped by sender (preserves ZFS sparse allocation)
                bh = tail_zero_hash if idx == (num_blocks - 1) else zero_hash
                stripe_merkles[k].update(bh)
                full_merkle.update(bh)

            if debug and ((idx + 1) % 256 == 0):
                elapsed = max(time.time() - t0, 0.001)
                done_bytes = min((idx + 1) * block_size, total_size)
                log("recv-sparse-multi[{}x] progress: {:.1f}/{:.1f} GiB (written {:.1f} GiB, {:.1f} MiB/s)".format(
                    n, done_bytes / (1024.0 ** 3), total_size / (1024.0 ** 3),
                    bytes_written / (1024.0 ** 3), (done_bytes / (1024.0 ** 2)) / elapsed))

        for t in threads:
            t.join()
        for k in range(n):
            if errors[k] is not None:
                raise errors[k]
            if pending[k] is not None:
                raise ValueError("Stripe {}: unexpected trailing block {}".format(k, pending[k][0]))

        os.fsync(fd)

        # Verify every stripe's Merkle SHA-256 independently
        for k in range(n):
            actual = stripe_merkles[k].digest()
            if actual != expected_roots[k]:
                raise ValueError("STRIPE {} MERKLE MISMATCH: expected={} actual={}".format(
                    k, expected_roots[k].hex(), actual.hex()))

        elapsed = max(time.time() - t0, 0.001)
        log("recv-sparse-multi[{}x] DONE: ALL {} STRIPES VERIFIED full_merkle={} written={} blocks ({:.1f}MiB) elapsed={:.1f}s ({:.1f}MiB/s)".format(
            n, n, full_merkle.digest().hex(), blocks_written, bytes_written / (1024.0 ** 2),
            elapsed, (total_size / (1024.0 ** 2)) / elapsed))
    finally:
        os.close(fd)


def hash_blocks(dev_path, block_size, workers=DEFAULT_WORKERS, debug=False):
    t0 = time.time()
    fd = os.open(dev_path, os.O_RDONLY)
    try:
        total_size = get_size(fd)
        os.lseek(fd, 0, os.SEEK_SET)

        out = sys.stdout.buffer
        out.write(struct.pack(">8sQI", MAGIC_HASHES, total_size, block_size))

        offset = 0
        count = 0
        with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
            while offset < total_size:
                batch = []
                for _ in range(BATCH_BLOCKS):
                    if offset >= total_size:
                        break
                    to_read = min(block_size, total_size - offset)
                    batch.append(read_block(fd, dev_path, offset, to_read))
                    offset += to_read
                for bh in pool.map(sha256_bytes, batch):
                    out.write(bh)
                    count += 1
                    if debug and (count % 512 == 0):
                        log("hash-blocks progress: {:.1f}/{:.1f} GiB".format(
                            min(count * block_size, total_size) / (1024.0 ** 3),
                            total_size / (1024.0 ** 3)))

        out.flush()
        elapsed = max(time.time() - t0, 0.001)
        log("hash-blocks DONE: size={}B blocks={} workers={} elapsed={:.1f}s ({:.1f}MiB/s)".format(
            total_size, count, workers, elapsed, (total_size / (1024.0 ** 2)) / elapsed))
    finally:
        os.close(fd)


def load_hash_manifest(path):
    with open(path, "rb") as f:
        hdr = f.read(20)
        if len(hdr) != 20:
            raise ValueError("Truncated hash manifest: {}".format(path))
        magic, total_size, block_size = struct.unpack(">8sQI", hdr)
        if magic != MAGIC_HASHES:
            raise ValueError("Invalid hash manifest magic: {!r}".format(magic))
        num_blocks = (total_size + block_size - 1) // block_size
        raw = f.read()
        if len(raw) != num_blocks * 32:
            raise ValueError("Manifest hash count mismatch: got {}B expected {}B".format(
                len(raw), num_blocks * 32))
        hashes = [raw[i * 32:(i + 1) * 32] for i in range(num_blocks)]
    return total_size, block_size, hashes


def send_delta(src_path, manifest_path, workers=DEFAULT_WORKERS, debug=False):
    t0 = time.time()
    m_size, block_size, dst_hashes = load_hash_manifest(manifest_path)

    fd = os.open(src_path, os.O_RDONLY)
    try:
        total_size = get_size(fd)
        if total_size != m_size:
            raise ValueError("Source size {} != manifest size {}".format(total_size, m_size))
        os.lseek(fd, 0, os.SEEK_SET)

        out = sys.stdout.buffer
        out.write(struct.pack(">8sQI", MAGIC_STREAM, total_size, block_size))

        merkle = hashlib.sha256()
        offset = 0
        idx = 0
        blocks_dirty = 0
        bytes_dirty = 0

        def hash_item(item):
            off, bidx, data = item
            return (off, bidx, data, sha256_bytes(data))

        with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
            while offset < total_size:
                batch = []
                for _ in range(BATCH_BLOCKS):
                    if offset >= total_size:
                        break
                    to_read = min(block_size, total_size - offset)
                    data = read_block(fd, src_path, offset, to_read)
                    batch.append((offset, idx, data))
                    offset += len(data)
                    idx += 1

                for off, bidx, data, bh in pool.map(hash_item, batch):
                    merkle.update(bh)
                    if bh != dst_hashes[bidx]:
                        blocks_dirty += 1
                        bytes_dirty += len(data)
                        out.write(struct.pack(">QI", off, len(data)))
                        out.write(data)
                    if debug and ((bidx + 1) % 512 == 0):
                        log("send-delta progress: {:.1f}/{:.1f} GiB (dirty={:.1f} MiB)".format(
                            min((bidx + 1) * block_size, total_size) / (1024.0 ** 3),
                            total_size / (1024.0 ** 3),
                            bytes_dirty / (1024.0 ** 2)))

        root = merkle.digest()
        out.write(struct.pack(">QI", EOF_OFFSET, len(root)))
        out.write(root)
        out.flush()

        elapsed = max(time.time() - t0, 0.001)
        log("send-delta DONE: total={} blocks dirty={} ({:.1f}MiB) workers={} elapsed={:.1f}s ({:.1f}MiB/s scan) merkle={}".format(
            idx, blocks_dirty, bytes_dirty / (1024.0 ** 2), workers, elapsed,
            (total_size / (1024.0 ** 2)) / elapsed, root.hex()))
    finally:
        os.close(fd)


def recv_delta(dst_path, manifest_path, debug=False):
    t0 = time.time()
    m_size, m_bsize, block_hashes = load_hash_manifest(manifest_path)

    inp = sys.stdin.buffer
    hdr = read_exact(inp, 20)
    magic, total_size, block_size = struct.unpack(">8sQI", hdr)
    if magic != MAGIC_STREAM:
        raise ValueError("Invalid stream magic: {!r}".format(magic))
    if total_size != m_size or block_size != m_bsize:
        raise ValueError("Stream header ({}, {}) != manifest ({}, {})".format(
            total_size, block_size, m_size, m_bsize))

    fd = os.open(dst_path, os.O_RDWR)
    try:
        dst_size = get_size(fd)
        if dst_size != total_size:
            raise ValueError("Destination size {} != source size {}".format(dst_size, total_size))

        blocks_patched = 0
        bytes_patched = 0
        while True:
            chdr = read_exact(inp, 12)
            offset, length = struct.unpack(">QI", chdr)
            if offset == EOF_OFFSET:
                expected_root = read_exact(inp, length)
                break
            if offset % block_size != 0 or offset + length > total_size:
                raise ValueError("Invalid chunk bounds: offset={} len={}".format(offset, length))
            data = read_exact(inp, length)
            write_all(fd, offset, data)
            idx = offset // block_size
            block_hashes[idx] = sha256_bytes(data)
            blocks_patched += 1
            bytes_patched += length
            if debug and (blocks_patched % 128 == 0):
                log("recv-delta progress: patched {} blocks ({:.1f} MiB)".format(
                    blocks_patched, bytes_patched / (1024.0 ** 2)))

        os.fsync(fd)
        merkle = hashlib.sha256()
        for bh in block_hashes:
            merkle.update(bh)
        actual_root = merkle.digest()
        if actual_root != expected_root:
            raise ValueError("MERKLE MISMATCH: expected={} actual={}".format(
                expected_root.hex(), actual_root.hex()))

        elapsed = max(time.time() - t0, 0.001)
        log("recv-delta DONE: VERIFIED merkle={} patched={} blocks ({:.1f}MiB) elapsed={:.1f}s".format(
            actual_root.hex(), blocks_patched, bytes_patched / (1024.0 ** 2), elapsed))
    finally:
        os.close(fd)


def main():
    ap = argparse.ArgumentParser(description="Pipelined sparse block streamer & SHA-256 delta sync")
    ap.add_argument("--block-size", type=int, default=DEFAULT_BLOCK_SIZE,
                    help="Block size in bytes (default: 4194304 = 4 MiB)")
    ap.add_argument("--workers", type=int, default=DEFAULT_WORKERS,
                    help="Parallel SHA-256 hashing threads (default: 4)")
    ap.add_argument("--debug", "-v", action="store_true")
    sub = ap.add_subparsers(dest="mode")
    sub.required = True

    p1 = sub.add_parser("send-sparse")
    p1.add_argument("src")
    p1.add_argument("--stripe", default="", help="Optional stripe slice k/N (e.g. 0/4)")

    p2 = sub.add_parser("recv-sparse")
    p2.add_argument("dst")

    p2m = sub.add_parser("recv-sparse-multi")
    p2m.add_argument("dst")
    p2m.add_argument("inputs", nargs="+", help="Ordered FIFO/file paths for stripes 0..N-1")

    p3 = sub.add_parser("hash-blocks")
    p3.add_argument("dev")

    p4 = sub.add_parser("send-delta")
    p4.add_argument("src")
    p4.add_argument("manifest")

    p5 = sub.add_parser("recv-delta")
    p5.add_argument("dst")
    p5.add_argument("manifest")

    args = ap.parse_args()
    if args.mode == "send-sparse":
        k, n = parse_stripe(args.stripe)
        send_sparse(args.src, args.block_size, args.workers, k, n, args.debug)
    elif args.mode == "recv-sparse":
        recv_sparse(args.dst, args.debug)
    elif args.mode == "recv-sparse-multi":
        recv_sparse_multi(args.dst, args.inputs, args.debug)
    elif args.mode == "hash-blocks":
        hash_blocks(args.dev, args.block_size, args.workers, args.debug)
    elif args.mode == "send-delta":
        send_delta(args.src, args.manifest, args.workers, args.debug)
    elif args.mode == "recv-delta":
        recv_delta(args.dst, args.manifest, args.debug)


if __name__ == "__main__":
    main()
