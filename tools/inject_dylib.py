#!/usr/bin/env python3
"""Inject an LC_LOAD_DYLIB load command into a 64-bit Mach-O executable."""

import struct
import sys

LC_LOAD_DYLIB = 0xC
LC_SEGMENT_64 = 0x19
MH_MAGIC_64 = 0xFEEDFACF


def inject_load_dylib(path: str, dylib_path: str) -> None:
    with open(path, "rb") as f:
        data = bytearray(f.read())

    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != MH_MAGIC_64:
        raise RuntimeError(f"Unsupported Mach-O magic: {hex(magic)} (expected 64-bit Mach-O)")

    header_size = 32
    cmds_end = header_size + sizeofcmds

    off = header_size
    first_sect_off = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == LC_SEGMENT_64:
            segname = data[off + 8 : off + 24].split(b"\x00", 1)[0].decode("ascii", "ignore")
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            if segname == "__TEXT" and nsects > 0:
                sect_off = struct.unpack_from("<I", data, off + 72 + 48)[0]
                if first_sect_off is None or sect_off < first_sect_off:
                    first_sect_off = sect_off
        elif cmd == LC_LOAD_DYLIB:
            name_off = struct.unpack_from("<I", data, off + 8)[0]
            name = data[off + name_off : off + cmdsize].split(b"\x00", 1)[0].decode("utf-8", "ignore")
            if name == dylib_path:
                print(f"LC_LOAD_DYLIB already present: {dylib_path}")
                return
        off += cmdsize

    name_bytes = dylib_path.encode("utf-8") + b"\x00"
    raw_size = 24 + len(name_bytes)
    cmdsize = (raw_size + 7) & ~7

    if first_sect_off is None or cmds_end + cmdsize > first_sect_off:
        raise RuntimeError(
            f"Insufficient Mach-O header padding: cmds_end={cmds_end}, needed={cmdsize}, first_sect_off={first_sect_off}"
        )

    if any(b != 0 for b in data[cmds_end : cmds_end + cmdsize]):
        raise RuntimeError("Non-zero bytes found in Mach-O header padding; aborting")

    cmd_bytes = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x00010000, 0x00010000)
    cmd_bytes += name_bytes.ljust(cmdsize - 24, b"\x00")

    data[cmds_end : cmds_end + cmdsize] = cmd_bytes
    struct.pack_into("<II", data, 16, ncmds + 1, sizeofcmds + cmdsize)

    with open(path, "wb") as f:
        f.write(data)
    print(f"Injected LC_LOAD_DYLIB {dylib_path} ({cmdsize} bytes) at offset {cmds_end}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <mach-o-binary> <dylib-install-name>", file=sys.stderr)
        sys.exit(2)
    inject_load_dylib(sys.argv[1], sys.argv[2])
