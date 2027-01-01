"""Offline release tests. No production signatures, pushes, or deployment calls."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch, Mock

import automatic as auto
import release_assets as assets
import release_plan as plan
import publish
from linux_feeds import digest

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / "packaging/dist"
OLD = json.loads((DIST / "inputs.json").read_text())["version"]
NEW = OLD.rsplit(".", 1)[0] + "." + str(int(OLD.rsplit(".", 1)[-1]) + 1)
SOURCE = "e" * 40


class ReleaseEvents(unittest.TestCase):
    def test_numeric_order_ignores_non_release_tags(self):
        tags = {n: SOURCE for n in ("v1.1.100", "v1.1.77-rc", "v1.1.99", "v01.1.78", "v2.0.0", "check")}
        self.assertEqual(plan.next_tag(tags, "1.1.77"), ("1.1.99", SOURCE))
        self.assertIsNone(plan.next_tag(tags, "2.0.0"))

    def test_no_approval_from_pull_requests_or_other_users(self):
        tag = "v" + NEW
        event = dict(type="CreateEvent", payload=dict(ref_type="tag", ref=tag), actor=dict(login="other"))
        self.assertFalse(plan.owner_signal(tag, [event], None, publish.OWNER))
        event["actor"]["login"] = publish.OWNER
        self.assertTrue(plan.owner_signal(tag, [event], None, publish.OWNER))
        event["type"] = "PullRequestEvent"
        self.assertFalse(plan.owner_signal(tag, [event], None, publish.OWNER))
        draft = dict(author=event["actor"], tag_name=tag, prerelease=True)
        self.assertFalse(plan.owner_signal(tag, [], draft, publish.OWNER))
        draft["prerelease"] = False
        self.assertTrue(plan.owner_signal(tag, [], draft, publish.OWNER))

    def test_pending_ref_must_be_identical_on_retry(self):
        job = dict(version=NEW, source=SOURCE)
        tag = "v" + NEW
        self.assertEqual(plan.next_tag({tag: SOURCE, "v20.0.0": "a" * 40}, OLD, job), (NEW, SOURCE))
        for tags in ({}, {tag: "b" * 40}):
            with self.assertRaises(RuntimeError):
                plan.next_tag(tags, OLD, job)

    def test_fallback_requires_owner_push_on_main_and_no_other_writers(self):
        user = dict(login=publish.OWNER, permissions=dict(push=True))
        event = dict(ref="refs/heads/main", actor=user, activity_type="pr_merge", after=SOURCE)
        self.assertTrue(plan.owner_revision(SOURCE, publish.OWNER, [user], [event]))
        for diff in (dict(after="f"*40), dict(actor=None), dict(ref="refs/heads/topic"), dict(activity_type="force_push")):
            self.assertFalse(plan.owner_revision(SOURCE, publish.OWNER, [user], [{**event, **diff}]))
        other = dict(user, login="another")
        self.assertFalse(plan.owner_revision(SOURCE, publish.OWNER, [user, other], [event]))

    def test_branch_label_cannot_hide_a_tag_change(self):
        target = publish.Release(publish.DESKTOP, "v"+NEW, SOURCE, dict(id=1, assets={}))
        data = dict(id=1, tag_name="v"+NEW, target_commitish="main", author=dict(login=publish.OWNER),
                    prerelease=False, draft=False, assets=[], name=NEW, body="")
        with patch.object(publish, "tag_commit", return_value="a"*40):
            with self.assertRaisesRegex(RuntimeError, "Unexpected release for"):
                target.inspect(data)

    def test_only_add_missing_uploads(self):
        name = "install.sh"
        asset = dict(name=name, state="uploaded", size=38, digest="sha256:" + "a"*64,
                     uploader=dict(login=publish.OWNER))
        release = dict(tag_name="v"+NEW, target_commitish=SOURCE, author=dict(login=publish.OWNER),
                       assets=[asset], name=NEW, body="", prerelease=False)
        files = {name: dict(size=38, digest=asset["digest"]), "install.ps1": {}}
        self.assertEqual(files.keys() - auto.uploaded(release, "v"+NEW, SOURCE, files), {"install.ps1"})
        for change in (dict(size=37), dict(state="starter"), dict(digest="sha256:" + "b"*64),
                       dict(uploader=dict(login="other")), dict(name="unexpected.zip")):
            with self.assertRaises(RuntimeError):
                auto.uploaded(dict(release, assets=[{**asset, **change}]), "v"+NEW, SOURCE, files)

    def test_failed_upload_cannot_promote(self):
        host = Mock()
        host.d = host.e = Path(".")
        host.job = {"source": SOURCE, "parents": {}}
        host.v, host.source = NEW, SOURCE
        with (patch.object(auto, "check_publisher"), patch.object(auto, "tag_commit", return_value=SOURCE),
              patch.object(auto, "read", return_value={"head": SOURCE, "files": {}, "parent": "a"*40}),
              patch.object(auto, "check_assets"), patch.object(auto, "git", return_value=""),
              patch.object(auto, "main_local", return_value=SOURCE), patch.object(publish, "main_target"),
              patch.object(auto, "upload", side_effect=[None, RuntimeError("interrupted")]),
              patch.object(publish, "publish") as promote):
            with self.assertRaisesRegex(RuntimeError, "interrupted"):
                auto.run(host, {})
            promote.assert_not_called()

    def test_both_uploads_and_dry_run_precede_publication(self):
        with TemporaryDirectory() as d:
            host = Mock()
            host.d = host.e = host.checkout = Path(d)
            host.job = {"source": SOURCE, "parents": {}}
            host.v, host.source = NEW, SOURCE
            steps = []
            def phase(name, fn):
                steps.append(name)
                fn()
            host.phase.side_effect = phase
            with (patch.object(auto, "check_publisher"), patch.object(auto, "tag_commit", return_value=SOURCE),
                  patch.object(auto, "checkout"), patch.object(auto, "compile_metadata"),
                  patch.object(auto, "prepare_commits"), patch.object(auto, "git", return_value=""),
                  patch.object(auto, "read", return_value={"head": SOURCE, "files": {}, "parent": "a"*40}),
                  patch.object(auto, "check_assets", side_effect=lambda *_: steps.append("verify")),
                  patch.object(auto, "main_local", return_value=SOURCE), patch.object(publish, "main_target"),
                  patch.object(auto, "upload", side_effect=lambda b, repo: steps.append(repo)),
                  patch.object(publish, "ROOT"), patch.object(publish, "DIST"),
                  patch.object(publish, "publish", side_effect=lambda d, mode, path, tools: steps.append(mode))):
                auto.run(host, {})
            self.assertEqual(steps, ["checkout", "source", "linux-toolchain", "compile", "bundles",
                "native", "flatpak", "test", "signed", "indexes", "manifests", "commits", "verify",
                publish.LINUX, publish.DESKTOP, "dry-run", "publish", "published"])
            host.live.assert_called_once_with()


class SignedInputs(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.d = d = Path(temp.name)
        self.a = a = d / "assets"
        a.mkdir()
        previous = {}
        for name in ("checksums.txt", "script-checksums.txt"):
            for n, h in assets.parse_sums((DIST / name).read_bytes()).items():
                previous[n] = dict(digest="sha256:" + h)
        code = (DIST / "check-links.py").read_text(encoding="utf-8")
        import re
        for n, h in re.findall(r'"(SHA256SUMS[^"]+)": "([a-f0-9]{64})"', code):
            previous[n] = dict(digest="sha256:" + h)
        (d / "previous").mkdir()
        (d / "previous/install.sh").write_bytes((ROOT / "scripts/install.sh").read_bytes())
        wanted, extra = assets.inventory(NEW)
        for n in (wanted | extra) - {"install.sh", "install.ps1", f"install-previous-v{NEW}.sh"}:
            (a / n).write_bytes(n.encode())
        extension = json.loads((ROOT / "extension/manifest.json").read_text())["version"]
        (a / f"agent-garrett-browser-link-{extension}.zip").write_bytes(b"test extension")
        (a / "agent-garrett-linux.asc").write_bytes((ROOT / "docs/agent-garrett-linux.asc").read_bytes())
        for platform in assets.PLATFORMS:
            required = [f"agent-garrett-v{NEW}-{platform}.zip",
                        f"agent-garrett-update-v{NEW}-{platform}-app",
                        f"agent-garrett-update-v{NEW}-{platform}-neuron"]
            plan.put(a / f"SHA256SUMS-{platform}.txt", plan.sum_text(a, required))
        self.previous = previous
        self.short = f"SHA256SUMS-packages-v{NEW}.txt"

    def generate(self):
        # Stub the private signer. Real signature verification is a separate integration test.
        def fake(p):
            Path(str(p)+".asc").write_bytes(("fixture " + digest(p)).encode())
        self.files = plan.manifests(ROOT, self.d / "stage", self.a, self.previous, NEW, OLD, fake)
        self.full = assets.parse_sums((self.a / assets.FULL).read_bytes())
        self.packages = assets.parse_sums((self.a / self.short).read_bytes())

    def test_removed_installer_fails_before_signing(self):
        for name in (f"agent-garrett_{NEW}_amd64.deb", f"Agent-Garrett-{NEW}-windows-arm64-setup.exe",
                     f"Agent-Garrett-{NEW}-universal-macos.zip"):
            with self.subTest(name=name):
                file = self.a / name
                file.unlink()
                signer = Mock()
                with self.assertRaises(RuntimeError):
                    plan.manifests(ROOT, self.d / "stage", self.a, self.previous, NEW, OLD, signer)
                signer.assert_not_called()
                file.write_bytes(b"restored")

    def test_both_signed_lists_must_be_complete(self):
        self.generate()
        self.assertEqual(len(self.packages), 28)
        self.assertIn(self.short + ".asc", self.full)
        self.assertEqual(set(self.full), set(self.files) - {assets.FULL, assets.FULL + ".asc"})
        for rows in (self.packages, self.full):
            k = next(iter(rows))
            h = rows.pop(k)
            with self.assertRaises(RuntimeError):
                assets.validate(NEW, self.files, self.full, self.packages)
            rows[k] = h

    def test_stale_platform_checksum_fails_before_signing(self):
        (self.a / f"agent-garrett-v{NEW}-linux-x86_64.zip").write_bytes(b"changed")
        signer = Mock()
        with self.assertRaisesRegex(RuntimeError, "Platform checksums disagree"):
            plan.manifests(ROOT, self.d / "stage", self.a, self.previous, NEW, OLD, signer)
        signer.assert_not_called()

    def test_replaced_x64_zip_rejected_even_if_platform_list_is_replaced(self):
        self.generate()
        for platform in ("windows-x86_64", "linux-x86_64"):
            name = f"agent-garrett-v{NEW}-{platform}.zip"
            files = dict(self.files)
            files[name] = dict(digest="sha256:" + "b" * 64)
            with self.assertRaisesRegex(RuntimeError, "Signed hash differs"):
                assets.validate(NEW, files, self.full, self.packages)

    def test_invalid_paths_duplicates_or_bad_hashes(self):
        for n in ("../build", "subdir/path", "a\n" + "a"*64 + "  a", "foo bar", ""):
            with self.assertRaises(RuntimeError):
                assets.parse_sums(("a"*64 + "  " + n + "\n").encode())

    def test_next_page_scripts_and_recipes_agree(self):
        self.generate()
        stage = self.d / "stage"
        for n in plan.BUILT:
            plan.put(stage / "packaging/dist" / n, NEW)
        plan.put(stage / "scripts/install.ps1", (ROOT / "scripts/install.ps1").read_text(encoding="utf-8"))
        plan.metadata(ROOT, stage, self.files, self.previous, NEW, OLD, "2030-01-02")
        import shutil
        for rel in ("docs/agent-garrett-linux.asc", "docs/meshtor.html", "docs/meshtor-setup.zip",
                    "docs/copy-command.js", "docs/downloads.css", "docs/color-mode.js", "docs/digital-storm.js"):
            shutil.copyfile(ROOT / rel, stage / rel)
        plan.put(stage / "build.zig.zon", '.version = "' + NEW + '"')
        for n in ("agent-garrett.png", "fonts/Geist-Regular.woff2"):
            plan.put(stage / "docs" / n, "fixture")
        fixture = dict(tag_name="v"+NEW, draft=False, prerelease=False,
                       assets=[dict(name=n, state="uploaded", **a) for n, a in self.files.items()])
        subprocess.run([sys.executable, stage / "packaging/dist/check-links.py"], check=True,
                       input=json.dumps(fixture).encode())
        self.assertIn(NEW, (stage / "docs/index.html").read_text(encoding="utf-8"))
        self.assertIn("v" + OLD + "-linux-x86_64)", (self.a / "install.sh").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
