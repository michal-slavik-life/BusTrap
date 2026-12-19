#!/usr/bin/env python3
"""Extract the device firmware from your own Vector driver installation.

The firmware belongs to Vector Informatik and is not part of this project.
This tool reads it out of the Windows driver files that come with the official
Vector Driver Setup, so the bridges can load it into the device at runtime.

Usage:
    vector-fw-extract.py vn1640a <path>/vn1640.sys  <outdir>
    vector-fw-extract.py vn7610  <path>/vn7610.sys  <outdir>
    vector-fw-extract.py vn7600  <path>/VN7600.sys  <outdir>
    vector-fw-extract.py list    <file.sys>                 # show all containers

VN1640A and VN7610 drivers hold firmware containers (magic 22 0A C7 FE, 0x38-byte
header, payload size at +0x18, version at +0x2C). The VN7600 driver holds an
S-record block ("VnFirmware"). Images known to work are picked by SHA-256; with
another driver version the tool falls back to the newest main image and asks you
to try the FPGA candidates (see docs/firmware.md).
"""
import hashlib
import os
import struct
import sys

MAGIC = b"\x22\x0a\xc7\xfe"

# Tested with Vector Driver Setup 26.41 (VN1640A rev. 0x1071, VN7610) and the VN7600 driver.
KNOWN = {
    "572578d334756994f7cfba35a658840eca369d7eb687279a231bc21806fece41": ("vn1640a", "main_fw.bin"),
    "ce9288f4bdef69a75c8e4301fddbdaf5ee316b5199a53a919bb1984fec6b547f": ("vn1640a", "fpga.bin"),
    "7199c2f371b086e32059246f49e351114a327f5c8660f6bfc33827852feaa828": ("vn7610", "vn7610_main_fw.bin"),
    "f685019061ae2e261ec9e612a70f6b23e6d82a1c5462a363e145a27acec18e45": ("vn7610", "vn7610_fpga.bin"),
    "2cf721af0321cf8ac70849b19d7a732e476830e129cbfea10f755dc3bde1ecc4": ("vn7600", "vn7600_fwblock.bin"),
}


def containers(data):
    i = data.find(MAGIC)
    while i >= 0:
        if i + 0x38 <= len(data):
            size = struct.unpack_from("<I", data, i + 0x18)[0]
            if 0 < size <= len(data) - i - 0x38:
                blob = data[i:i + 0x38 + size]
                ver = data[i + 0x2C:i + 0x30]
                yield i, blob, f"{ver[3]}.{ver[2]}.{ver[0]}"
        i = data.find(MAGIC, i + 4)


def srecord_block(data):
    start = data.find(b"S00F0000566E4669726D77617265")  # S0 record "VnFirmware"
    if start < 0:
        return None
    end = data.find(b"\nS7", start)
    if end < 0:
        return None
    end = data.find(b"\n", end + 1) + 1
    return data[start:end]


def sha(b):
    return hashlib.sha256(b).hexdigest()


def write(outdir, name, blob):
    os.makedirs(outdir, exist_ok=True)
    path = os.path.join(outdir, name)
    with open(path, "wb") as f:
        f.write(blob)
    print(f"  {path} ({len(blob)} bytes)")


def main(argv):
    if len(argv) < 3:
        print(__doc__)
        return 2
    mode, src = argv[1], argv[2]
    data = open(src, "rb").read()

    if mode == "list":
        for off, blob, ver in containers(data):
            tag = KNOWN.get(sha(blob), ("", ""))[1]
            print(f"0x{off:08x}  {len(blob):8d} B  version {ver:10s} {tag}")
        blk = srecord_block(data)
        if blk:
            print(f"S-record block {len(blk)} B {KNOWN.get(sha(blk), ('', ''))[1]}")
        return 0

    if len(argv) < 4:
        print(__doc__)
        return 2
    outdir = argv[3]

    if mode == "vn7600":
        blk = srecord_block(data)
        if not blk:
            print("no VnFirmware S-record block found in this file", file=sys.stderr)
            return 1
        if sha(blk) not in KNOWN:
            print("note: unknown VN7600 firmware version, not tested with vn7600d")
        write(outdir, "vn7600_fwblock.bin", blk)
        return 0

    if mode not in ("vn1640a", "vn7610"):
        print(f"unknown device '{mode}'", file=sys.stderr)
        return 2

    found = {}
    rest = []
    for off, blob, ver in containers(data):
        dev, name = KNOWN.get(sha(blob), (None, None))
        if dev == mode:
            found[name] = blob
        else:
            rest.append((off, blob, ver))
    if len(found) == 2:
        print(f"{mode}: known working images found")
        for name, blob in found.items():
            write(outdir, name, blob)
        return 0

    print(f"{mode}: this driver version is not in the tested list.")
    print("All containers are written as sys_<offset>.bin. The main firmware is usually the")
    print("one around 0.4-0.7 MB; try the FPGA candidates with the bridge (docs/firmware.md).")
    for off, blob, ver in rest:
        write(outdir, f"sys_{off:x}.bin", blob)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
