"""Check native Mac payloads before and after signing the universal application."""
from pathlib import Path
import shutil
import struct
import subprocess
import sys

LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D
LC_SOURCE_VERSION = 0x2A
SIGNATURE_COMMAND_SIZE = 16


def layout(data):
    """Read the file-backed sections of one little-endian 64-bit Mach-O executable."""
    magic, cpu, _, kind, count, length = struct.unpack_from("<6I", data)
    end = 32 + length
    if magic != 0xFEEDFACF or kind != 2 or end > len(data):
        raise ValueError("Expected a thin Mach-O executable")
    offset = 32
    sections = {}
    signature = empty_version = False
    for _ in range(count):
        cmd, size = struct.unpack_from("<II", data, offset)
        if size < 8 or size % 8 or offset + size > end:
            raise ValueError("Invalid Mach-O load command")
        if cmd == LC_CODE_SIGNATURE:
            signature = True
        elif cmd == LC_SOURCE_VERSION and size == 16:
            empty_version = struct.unpack_from("<Q", data, offset + 8)[0] == 0
        elif cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            if size != 72 + nsects * 80:
                raise ValueError("Invalid segment size")
            for i in range(nsects):
                at = offset + 72 + i * 80
                name, segment, address, n, pos = struct.unpack_from("<16s16sQQI", data, at)
                flags = struct.unpack_from("<I", data, at + 64)[0]
                if not n or flags & 0xFF in (1, 0xC, 0x12):  # zero-fill sections
                    continue
                if pos < end or pos + n > len(data):
                    raise ValueError("Mach-O section overlaps load commands or exceeds the file")
                sections[(pos, address, segment.rstrip(b"\0"), name.rstrip(b"\0"))] = data[pos:pos + n]
        offset += size
    if offset != end or not any(key[2:] == (b"__TEXT", b"__text") for key in sections):
        raise ValueError("Missing Mach-O code or invalid load commands")
    padding = min(key[0] for key in sections) - end
    return (cpu, sections), padding, signature, empty_version


def prepare(source, target):
    payload, padding, signed, empty_version = layout(source.read_bytes())
    if signed or padding >= SIGNATURE_COMMAND_SIZE:
        shutil.copyfile(source, target)
        return
    # The Intel Zig build can have just eight spare bytes. Apple codesign can
    # overwrite the beginning of __text when it adds a 16-byte signature command.
    if not empty_version:
        raise ValueError("Rebuild with more Mach-O header padding before signing")
    subprocess.run(["xcrun", "vtool", "-remove-source-version", "-output", str(target), str(source)],
                   check=True)
    updated, padding, _, _ = layout(target.read_bytes())
    if payload != updated or padding < SIGNATURE_COMMAND_SIZE:
        raise ValueError("Could not reserve signature space without changing the native payload")


def verify(source, target):
    original = layout(source.read_bytes())[0]
    actual, _, signed, _ = layout(target.read_bytes())
    if not signed or original != actual:
        raise ValueError(f"Missing signature or changed native sections in {target}")


if __name__ == "__main__":
    action, source, target = sys.argv[1:]
    {"prepare": prepare, "verify": verify}[action](Path(source), Path(target))
