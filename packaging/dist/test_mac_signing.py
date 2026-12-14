import struct
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from mac_signing import layout, prepare, verify


def image(signed=False, version=True, gap=8, code=b"ABCDEFGH"):
    segment = struct.pack("<II56xI4x", 0x19, 152, 1)
    start = 32 + 152 + 16 + gap
    segment += struct.pack("<16s16sQQI28x", b"__text", b"__TEXT", 4096, len(code), start)
    commands = segment + struct.pack("<IIQ", 0x2A, 16, 0) * version
    commands += struct.pack("<IIQ", 0x1D, 16, 0) * signed
    header = struct.pack("<6I8x", 0xFEEDFACF, 0x1000007, 0, 2, 1 + signed + version, len(commands))
    data = bytearray((header + commands).ljust(start + len(code), b"\0"))
    data[start:start + len(code)] = code
    return bytes(data)


class SigningTests(unittest.TestCase):
    def test_overlapping_signature_rejected_even_if_code_appears_unchanged(self):
        with self.assertRaisesRegex(ValueError, "overlaps"):
            layout(image(signed=True))

    def test_reserve_space_and_check_signed_sections(self):
        with TemporaryDirectory() as root:
            source, target = Path(root) / "native", Path(root) / "stage"
            source.write_bytes(image())
            with patch("mac_signing.subprocess.run",
                       side_effect=lambda *args, **kwargs: target.write_bytes(image(version=False))):
                prepare(source, target)
            self.assertEqual(layout(target.read_bytes())[1], 24)
            with self.assertRaises(ValueError):
                verify(source, target)
            target.write_bytes(image(signed=True, version=False))
            verify(source, target)
            target.write_bytes(image(signed=True, version=False, code=b"XBCDEFGH"))
            with self.assertRaises(ValueError):
                verify(source, target)

    def test_preserve_existing_signature_and_sufficient_padding(self):
        with TemporaryDirectory() as root:
            source, target = Path(root) / "native", Path(root) / "stage"
            for data in (image(signed=True, gap=16), image(gap=16)):
                source.write_bytes(data)
                prepare(source, target)
                self.assertEqual(target.read_bytes(), data)


if __name__ == "__main__":
    unittest.main()
