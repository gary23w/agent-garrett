import importlib.util
from pathlib import Path
import stat
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile

spec = importlib.util.spec_from_file_location("release_content", Path(__file__).with_name("verify-release-content.py"))
content = importlib.util.module_from_spec(spec)
spec.loader.exec_module(content)

spec = importlib.util.spec_from_file_location("smoke_release", Path(__file__).with_name("smoke-release.py"))
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


class NativeArchitecture(unittest.TestCase):
    def test_header_must_match_the_named_platform_even_under_emulation(self):
        for arch, pe, elf, mach in (("x86_64", 0x8664, 62, 0x01000007), ("arm64", 0xAA64, 183, 0x0100000C)):
            headers = {
                "windows": b"MZ".ljust(60, b"\0") + struct.pack("<I4sH", 64, b"PE\0\0", pe),
                "linux": b"\x7fELF\x02\x01".ljust(18, b"\0") + struct.pack("<H", elf),
                "macos": struct.pack("<II", 0xFEEDFACF, mach),
            }
            for system, header in headers.items():
                with self.subTest(system=system, arch=arch), tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / "garrett"
                    path.write_bytes(header.ljust(128, b"\0"))
                    smoke.check_target(path, f"{system}-{arch}")
                    if arch == "x86_64" and system != "macos":
                        smoke.check_target(path, f"{system}-{arch}-avx2")
                    other = "arm64" if arch == "x86_64" else "x86_64"
                    with self.assertRaises(RuntimeError):
                        smoke.check_target(path, f"{system}-{other}")

    def test_malformed_header_cannot_pass_for_a_native_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "garrett.exe"
            for header in (b"", b"MZ", b"MZ".ljust(60, b"\0") + b"\xff" * 4, b"\x7fELF".ljust(64, b"\0")):
                path.write_bytes(header)
                with self.assertRaises(RuntimeError):
                    smoke.check_target(path, "windows-arm64")

    def test_windows_architecture_names(self):
        with patch.object(smoke.platform, "system", return_value="Windows"):
            for machine, expected in (("ARM64", "arm64"), ("AMD64", "x86_64")):
                with patch.object(smoke.platform, "machine", return_value=machine):
                    self.assertEqual(("windows", expected), smoke.host())

    def test_metadata_probe_detects_leaks_even_on_success(self):
        with patch.object(smoke.subprocess, "run") as run:
            run.return_value.returncode = 0
            run.return_value.stdout = "1.0.1\n"
            run.return_value.stderr = "error(DebugAllocator): memory address leaked"
            with self.assertRaisesRegex(RuntimeError, "DebugAllocator"):
                smoke.check_metadata("garrett", "--build-version", "1.0.1")


class BundleContents(unittest.TestCase):
    def make_bundle(self, directory, extra=None, omit=None, symlink=False):
        path = Path(directory) / "bundle.zip"
        root = "agent-garrett-v1.0.1-windows-x86_64/"
        names = {"garrett.exe", "bin/neuron.exe", "LICENSE", "README.txt", "veil-install.txt", "start", "start.cmd"}
        with zipfile.ZipFile(path, "w") as archive:
            for name in sorted(names - {omit}):
                archive.writestr(root + name, b"synthetic fixture")
            if extra:
                archive.writestr(root + extra, b"must not ship")
            if symlink:
                info = zipfile.ZipInfo(root + "link")
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, "README.txt")
        return path

    def test_deliberate_application_files_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            content.verify_bundle(self.make_bundle(tmp))

    def test_source_archive_and_runtime_state_are_rejected(self):
        for extra in ("cloud/runtime-source.tar.gz", "data/settings.json", ".server.key", "../escape"):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as tmp:
                with self.assertRaises(ValueError):
                    content.verify_bundle(self.make_bundle(tmp, extra=extra))

    def test_smoke_extraction_rejects_runtime_state_before_writing_it(self):
        for extra in ("Data/settings.json", ".desktop_key", ".server.key", "store.sqlite-wal"):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as tmp:
                install = Path(tmp) / "install"
                with self.assertRaisesRegex(RuntimeError, "Runtime state"):
                    smoke.extract(self.make_bundle(tmp, extra=extra), install, bundle=True)
                self.assertFalse((install / "agent-garrett-v1.0.1-windows-x86_64" / extra).exists())

    def test_incomplete_installation_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                content.verify_bundle(self.make_bundle(tmp, omit="bin/neuron.exe"))

    def test_symlinks_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                content.verify_bundle(self.make_bundle(tmp, symlink=True))


if __name__ == "__main__":
    unittest.main()
