#!/usr/bin/env python3
"""
blocksync-zvol.py - Zero-dependency sparse block streamer & SHA-256 delta sync.

Compatible with Python 3.5+ (Debian 9 Ganeti nodes and Debian 12 Proxmox hosts).

Modes:
  send-sparse <src>            Stream non-zero chunks of <src> to stdout + Merkle root.
  recv-sparse <dst>            Receive sparse stream from stdin into <dst> + verify.
  hash-blocks <dst>            Output per-block SHA-256 manifest of <dst> to stdout.
  send-delta <src> <hashes>    Compare <src> against <hashes> manifest; stream ONLY
                               changed chunks to stdout + final Merkle root.
  recv-delta <dst> <hashes>    Patch changed chunks from stdin into <dst>, update
                               manifest, fsync, and verify final Merkle root.

Wire frame format (binary, big-endian):
  Header:  b'BSZV0001' (8B) | total_size (Q, 8B) | block_size (I, 4B)
  Chunk:   offset (Q, 8B)   | length (I, 4B)     | payload (length B)
  Trailer: offset=0xFFFFFFFFFFFFFFFF (Q, 8B) | length=32 (I, 4B) | merkle_root (32B)

Integrity guarantee:
  merkle_root = SHA-256(concat(SHA-256(block_0), SHA-256(block_1), ..., SHA-256(block_N)))
  Verified automatically at the end of both Pass 1 (sparse) and Pass 2 (delta).
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import struct
import sys
import time

MAGIC_STREAM = b"BSZV0001"
MAGIC_HASHES = b"BSHM0001"
EOF_OFFSET = 0xFFFFFFFFFFFFFFFF
DEFAULT_BLOCK_SIZE = 4 * 1024 * 1024  # 4 MiB
DEFAULT_WORKERS = 4
BATCH_BLOCKS = 16  # 64 MiB batch per sequential read + parallel hash cycle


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


def sha256_bytes(data):
    return hashlib.sha256(data).digest()


def send_sparse(src_path, block_size, workers=DEFAULT_WORKERS, debug=False):
    t0 = time.time()
    fd = os.open(src_path, os.O_RDONLY)
    try:
        total_size = get_size(fd)
        os.lseek(fd, 0, os.SEEK_SET)

        out = sys.stdout.buffer
        out.write(struct.pack(">8sQI", MAGIC_STREAM, total_size, block_size))

        zero_ref = b"\x00" * block_size
        zero_hash = hashlib.sha256(zero_ref).digest()
        merkle = hashlib.sha256()

        offset = 0
        blocks_total = 0
        blocks_sent = 0
        blocks_zero = 0
        bytes_sent = 0

        def analyze_block(item):
            off, data = item
            if is_all_zero(data, zero_ref):
                bh = zero_hash if len(data) == block_size else sha256_bytes(data)
                return (off, None, bh)
            return (off, data, sha256_bytes(data))

        with ThreadPoolExecutor(max_workers=max(1, workers)) as pool:
            while offset < total_size:
                batch = []
                for _ in range(BATCH_BLOCKS):
                    if offset >= total_size:
                        break
                    to_read = min(block_size, total_size - offset)
                    data = read_block(fd, src_path, offset, to_read)
                    batch.append((offset, data))
                    offset += len(data)

                results = list(pool.map(analyze_block, batch))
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
                    if debug and (blocks_total % 256 == 0):
                        elapsed = max(time.time() - t0, 0.001)
                        log("send-sparse progress: {:.1f}/{:.1f} GiB (sent {:.1f} GiB, {:.1f} MiB/s read)".format(
                            (off + (len(data) if data is not None else block_size)) / (1024.0 ** 3),
                            total_size / (1024.0 ** 3),
                            bytes_sent / (1024.0 ** 3),
                            (blocks_total * block_size / (1024.0 ** 2)) / elapsed))

        root = merkle.digest()
        out.write(struct.pack(">QI", EOF_OFFSET, len(root)))
        out.write(root)
        out.flush()

        elapsed = max(time.time() - t0, 0.001)
        log("send-sparse DONE: size={}B blocks={} (sent={} zero={}) wire={:.1f}MiB elapsed={:.1f}s ({:.1f}MiB/s) merkle={}".format(
            total_size, blocks_total, blocks_sent, blocks_zero,
            bytes_sent / (1024.0 ** 2), elapsed, (total_size / (1024.0 ** 2)) / elapsed,
            root.hex()))
    finally:
        os.close(fd)


def recv_sparse(dst_path, debug=False):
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
        # Fix hash of partial tail block if total_size is not a multiple of block_size
        rem = total_size % block_size
        if rem != 0:
            block_hashes[-1] = hashlib.sha256(b"\x00" * rem).digest()

        blocks_written = 0
        bytes_written = 0

        while True:
            chdr = read_exact(inp, 12)
            offset, length = struct.unpack(">QI", chdr)
            if offset == EOF_OFFSET:
                expected_root = read_exact(inp, length)
                break
            if offset % block_size != 0 or offset + length > total_size:
                raise ValueError("Invalid chunk bounds: offset={} len={} total={}".format(
                    offset, length, total_size))
            data = read_exact(inp, length)
            os.lseek(fd, offset, os.SEEK_SET)
            written = 0
            while written < length:
                w = os.write(fd, data[written:])
                if w <= 0:
                    raise IOError("Short write at offset {}".format(offset + written))
                written += w
            idx = offset // block_size
            block_hashes[idx] = hashlib.sha256(data).digest()
            blocks_written += 1
            bytes_written += length
            if debug and (blocks_written % 256 == 0):
                log("recv-sparse progress: written {} blocks ({:.1f} GiB)".format(
                    blocks_written, bytes_written / (1024.0 ** 3)))

        os.fsync(fd)
        merkle = hashlib.sha256()
        for bh in block_hashes:
            merkle.update(bh)
        actual_root = merkle.digest()
        if actual_root != expected_root:
            raise ValueError("MERKLE MISMATCH: expected={} actual={}".format(
                expected_root.hex(), actual_root.hex()))

        elapsed = max(time.time() - t0, 0.001)
        log("recv-sparse DONE: VERIFIED merkle={} written={} blocks ({:.1f}MiB) elapsed={:.1f}s".format(
            actual_root.hex(), blocks_written, bytes_written / (1024.0 ** 2), elapsed))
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
            os.lseek(fd, offset, os.SEEK_SET)
            written = 0
            while written < length:
                w = os.write(fd, data[written:])
                if w <= 0:
                    raise IOError("Short write at offset {}".format(offset + written))
                written += w
            idx = offset // block_size
            block_hashes[idx] = hashlib.sha256(data).digest()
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
    ap = argparse.ArgumentParser(description="Sparse block streamer & SHA-256 delta sync")
    ap.add_argument("--block-size", type=int, default=DEFAULT_BLOCK_SIZE,
                    help="Block size in bytes (default: 4194304 = 4 MiB)")
    ap.add_argument("--workers", type=int, default=DEFAULT_WORKERS,
                    help="Parallel SHA-256 hashing threads (default: 4)")
    ap.add_argument("--debug", "-v", action="store_true")
    sub = ap.add_subparsers(dest="mode")
    sub.required = True

    p1 = sub.add_parser("send-sparse")
    p1.add_argument("src")

    p2 = sub.add_parser("recv-sparse")
    p2.add_argument("dst")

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
        send_sparse(args.src, args.block_size, args.workers, args.debug)
    elif args.mode == "recv-sparse":
        recv_sparse(args.dst, args.debug)
    elif args.mode == "hash-blocks":
        hash_blocks(args.dev, args.block_size, args.workers, args.debug)
    elif args.mode == "send-delta":
        send_delta(args.src, args.manifest, args.workers, args.debug)
    elif args.mode == "recv-delta":
        recv_delta(args.dst, args.manifest, args.debug)


if __name__ == "__main__":
    main()
