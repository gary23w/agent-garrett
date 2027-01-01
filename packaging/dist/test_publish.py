"""Exercise promotion and failure paths entirely offline."""

import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import linux_feeds as feeds
import publish


OLD = "11111111-1111-4111-8111-111111111111"
NEW = "22222222-2222-4222-8222-222222222222"
AUDIT = b"PASS 390 responses, 181733184 bytes and all SHA-256 digests at https://linux.garrettstimpson.ca/\n"


class TransactionTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "evidence").mkdir()
        (self.root / "logs").mkdir()
        self.client = feeds.LinuxFeeds(self.root, self.root, "2.0.0", {"wrangler": "fake"})
        self.live = {"id": "before", "version": OLD}
        self.events = []
        self.client.active = lambda: self.live.copy()
        self.client.heads_match = lambda: self.live["version"] == NEW
        self.client.upload = Mock(return_value=NEW)
        self.client.activate = self.activate
        self.client.check = lambda phase: self.events.append((phase, self.live["version"]))
        self.promote = Mock(side_effect=lambda: self.events.append("publish"))
        self.latest = Mock()
        self.current = self.enterContext(patch.object(feeds, "current_version", return_value=(1, 9, 9)))
        self.enterContext(patch.object(feeds.time, "sleep"))

    def activate(self, version, rollback=False):
        self.events.append(("rollback" if rollback else "deploy", version))
        self.live = {"id": "restored" if rollback else "after", "version": version}

    def run_gate(self, mode="publish"):
        self.client.release(mode, self.promote, self.latest)

    def test_publish_then_activate_and_verify(self):
        self.run_gate()
        self.client.upload.assert_called_once_with(dry_run=False)
        self.assertEqual(self.events, ["publish", ("deploy", NEW), ("verify", NEW)])
        self.assertEqual(self.latest.call_count, 2)
        self.assertEqual(feeds.read(self.root / "evidence/feed-previous.json")["version"], OLD)
        self.assertEqual(feeds.read(self.root / "evidence/feed-current.json")["version"], NEW)

    def test_rerun_verifies_without_redeploying(self):
        self.live["version"] = NEW
        self.run_gate()
        self.client.upload.assert_not_called()
        self.assertEqual(self.events, ["publish", ("verify", NEW)])

    def test_verify_cannot_promote_or_activate(self):
        self.run_gate("verify-live")
        self.client.upload.assert_not_called()
        self.assertEqual(self.events, [("verify", OLD)])

    def test_dry_run_only_rehearses(self):
        self.run_gate("dry-run")
        self.client.upload.assert_called_once_with(dry_run=True)
        self.assertEqual(self.events, [])

    def test_refuse_older_release(self):
        self.current.return_value = (2, 0, 1)
        with self.assertRaisesRegex(RuntimeError, "newer"):
            self.run_gate()
        self.client.upload.assert_not_called()
        self.promote.assert_not_called()

    def test_upload_failure_stops_promotion(self):
        self.client.upload.side_effect = RuntimeError("upload failed")
        with self.assertRaisesRegex(RuntimeError, "upload failed"):
            self.run_gate()
        self.assertEqual(self.events, [])

    def test_failed_promotion_preserves_traffic(self):
        self.promote.side_effect = RuntimeError("release blocked")
        with self.assertRaisesRegex(RuntimeError, "release blocked"):
            self.run_gate()
        self.assertEqual(self.events, [])

    def test_concurrent_change_before_activation(self):
        self.latest.side_effect = lambda: self.live.update(id="another")
        with self.assertRaisesRegex(RuntimeError, "before activation"):
            self.run_gate()
        self.assertEqual(self.events, ["publish"])

    def test_failed_live_test_restores_previous_worker_and_fails(self):
        self.client.check = Mock(side_effect=RuntimeError("wrong ARM package"))
        with self.assertRaisesRegex(RuntimeError, "wrong ARM package"):
            self.run_gate()
        self.assertEqual(self.events[-1], ("rollback", OLD))
        self.assertFalse((self.root / "evidence/feed-current.json").exists())

    def test_partial_deploy_is_rolled_back_if_it_went_live(self):
        def lost_response(version, rollback=False):
            self.activate(version, rollback)
            if not rollback:
                raise RuntimeError("lost response")

        self.client.activate = lost_response
        with self.assertRaisesRegex(RuntimeError, "lost response"):
            self.run_gate()
        self.assertEqual(self.live["version"], OLD)

    def test_stale_metadata_is_not_a_success(self):
        self.client.heads_match = lambda: False
        with self.assertRaisesRegex(RuntimeError, "propagate"):
            self.run_gate()
        self.assertEqual(self.events[-1], ("rollback", OLD))

    def test_mixed_edges_restart_the_streak_without_premature_rollback(self):
        # Initial comparison, then a good edge followed by an old one.
        self.client.heads_match = Mock(side_effect=[False, True, False, True, True, True])
        self.run_gate()
        self.assertEqual(self.client.heads_match.call_count, 6)
        self.assertEqual(self.events, ["publish", ("deploy", NEW), ("verify", NEW)])

    def test_flapping_indexes_cannot_reach_the_client_checks(self):
        self.client.heads_match = Mock(side_effect=[False] + [True, True, False] * 4)
        with self.assertRaisesRegex(RuntimeError, "propagate"):
            self.run_gate()
        self.assertEqual(self.events, ["publish", ("deploy", NEW), ("rollback", OLD)])

    def test_temporary_edge_errors_are_retried(self):
        busy = feeds.HTTPError(feeds.SITE, 503, "unavailable", {}, None)
        self.client.heads_match = Mock(side_effect=[False, True, busy, TimeoutError(), True, True, True])
        self.run_gate()
        self.assertEqual(self.events[-1], ("verify", NEW))

    def test_denied_response_is_fatal(self):
        denied = feeds.HTTPError(feeds.SITE, 403, "denied", {}, None)
        self.client.heads_match = Mock(side_effect=[False, denied])
        with self.assertRaises(feeds.HTTPError):
            self.run_gate()
        self.assertEqual(self.events[-1], ("rollback", OLD))

    def test_deployment_changed_during_propagation_is_left_alone(self):
        with patch.object(feeds.time, "sleep", side_effect=lambda _: self.live.update(version="newer")):
            with self.assertRaisesRegex(RuntimeError, "concurrently"):
                self.run_gate()
        self.assertEqual(self.events, ["publish", ("deploy", NEW)])
        self.assertEqual(self.live["version"], "newer")

    def test_another_deployment_is_never_rolled_back(self):
        self.client.check = lambda _: self.live.update(version="someone else")
        with self.assertRaisesRegex(RuntimeError, "concurrently"):
            self.run_gate()
        self.assertEqual(self.live["version"], "someone else")
        self.assertNotIn(("rollback", OLD), self.events)

    def test_incomplete_client_output_is_rejected_even_on_zero_exit(self):
        client = feeds.LinuxFeeds(self.root, self.root, "2.0.0", {"wrangler": "fake"})
        client.wsl = []

        result = Mock(returncode=0, stdout=AUDIT + b"PASS APT 2.0.0 amd64\n",
                      stderr=b"PASS APT 2.0.0 arm64\n")
        with patch.object(feeds.subprocess, "run", return_value=result), self.assertRaisesRegex(RuntimeError, "APT arm64"):
            client.check("verify")

    def test_diagnostics_cannot_overwrite_client_results(self):
        client = feeds.LinuxFeeds(self.root, self.root, "2.0.0", {"wrangler": "fake"})
        client.wsl = []
        clients = (b"PASS APT 2.0.0 amd64\nPASS APT 2.0.0 arm64\n"
                   b"PASS RPM 2.0.0 x86_64\nPASS RPM 2.0.0 aarch64\n"
                   b"PASS pacman 2.0.0 x86_64\nPASS pacman 2.0.0 aarch64\n"
                   b"PASS Flatpak 2.0.0 x86_64 catalog and signed app commit\n"
                   b"PASS Flatpak 2.0.0 aarch64 catalog and signed app commit\n")
        result = Mock(returncode=0, stdout=AUDIT + clients, stderr=b"diagnostics\n" * 500)
        with patch.object(feeds.subprocess, "run", return_value=result) as run:
            client.check("verify")
            self.assertTrue(run.call_args.kwargs["capture_output"])
            self.assertEqual((self.root / "logs/feed-verify.log").read_bytes(), result.stdout + b"\n" + result.stderr)
            result.stdout = b"PASS 0 responses\n" + clients
            with self.assertRaisesRegex(RuntimeError, "file audit"):
                client.check("verify")
            result.stdout = AUDIT + clients.replace(b"RPM 2.0.0 aarch64", b"RPM 2.0.0 aarch64-extra")
            with self.assertRaisesRegex(RuntimeError, "RPM aarch64"):
                client.check("verify")

    def test_only_use_the_uploaded_workers_structured_id(self):
        result = self.root / "result"
        row = {"type": "version-upload", "worker_name": feeds.WORKER, "version_id": NEW}
        result.write_text('{"type":"wrangler-session"}\n' + json.dumps(row))
        self.assertEqual(feeds.uploaded_version(result), NEW)
        row["worker_name"] = "another"
        result.write_text(json.dumps(row))
        with self.assertRaisesRegex(RuntimeError, "wrong Worker"):
            feeds.uploaded_version(result)

    def test_split_traffic_is_rejected(self):
        with self.assertRaisesRegex(RuntimeError, "split"):
            feeds.deployment({"versions": [{"version_id": OLD, "percentage": 50}]})


class ReleaseTest(unittest.TestCase):
    def test_a_stale_draft_never_replaces_a_newer_latest(self):
        commit = "a" * 40
        draft = publish.Release(publish.LINUX, "v1.1.9", commit, {"id": 7, "assets": {"pkg": "sha256:abc"}})
        responses = [{"object": {"type": "commit", "sha": commit}}, {"draft": True}, {"tag_name": "v1.1.10"}]
        with (patch.object(publish, "api", side_effect=responses), patch.object(draft, "inspect"),
              patch.object(publish, "output") as command, self.assertRaisesRegex(RuntimeError, "newer")):
            draft.promote()
        command.assert_not_called()

    def test_release_evidence_is_required_even_on_retries(self):
        expected = {"id": 7, "assets": {"pkg": "sha256:abc"}}
        release = publish.Release(publish.LINUX, "v2.0.0", "abc", expected)
        asset = {"name": "pkg", "digest": "sha256:abc", "state": "uploaded", "uploader": {"login": publish.OWNER}}
        record = {"id": 7, "target_commitish": "abc", "tag_name": "v2.0.0", "author": {"login": publish.OWNER},
                  "name": "Agent Garrett", "body": "", "draft": False, "prerelease": False, "assets": [asset]}
        release.inspect(record)
        for change in ({"draft": True}, {"prerelease": True}, {"tag_name": "v2.1.0"},
                       {"assets": []}, {"assets": [dict(asset, digest="different")]}):
            with self.subTest(change=change), self.assertRaises(RuntimeError):
                release.inspect({**record, **change})

    def test_publish_has_no_path_around_the_linux_gate(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            evidence = root / "evidence"
            evidence.mkdir()
            (evidence / "publish.txt").write_text("a" * 40)
            feeds.save(evidence / "expected.json", {"file": {"digest": "a", "size": 1}})
            feeds.save(evidence / "draft-verified.json", {"id": 5, "assets": feeds.read(evidence / "expected.json")})
            feeds.save(evidence / "linux-verified.json", {"id": 6, "assets": {"tar": "b"}})
            for key, slug in publish.REPOS.items():
                feeds.save(evidence / f"companion-{key}.json", {"slug": slug, "head": "b" * 40, "parent": "c" * 40})
            with (patch.object(publish, "check_assets"), patch.object(publish, "public_downloads"),
                  patch.object(publish, "check_publisher"), patch.object(publish, "main_target"),
                  patch.object(publish.Release, "preflight"), patch.object(publish.Release, "confirm_latest"),
                  patch.object(publish.Release, "promote", return_value={}) as promote,
                  patch.object(publish, "advance") as advance, patch.object(publish, "LinuxFeeds") as client):
                client.return_value.release.side_effect = RuntimeError("live verification failed")
                with self.assertRaisesRegex(RuntimeError, "verification failed"):
                    publish.publish(root, "publish", root / "checkout", {})
                advance.assert_not_called()
                client.return_value.release.side_effect = lambda mode, run, confirm: (run(), confirm())
                publish.publish(root, "publish", root / "checkout", {})
                self.assertEqual(promote.call_count, 2)
                self.assertEqual([c.args[1] for c in advance.call_args_list],
                                 [publish.LINUX, "scoop-agent-garrett", "homebrew-tap", publish.DESKTOP])


class TagTest(unittest.TestCase):
    def setUp(self):
        self.commit = "a" * 40
        self.tag = "v2.0.0"
        self.release = publish.Release(publish.LINUX, self.tag, self.commit,
                                       {"id": 7, "assets": {"pkg": "sha256:abc"}})
        self.record = {"id": 7, "target_commitish": self.commit, "tag_name": self.tag,
                       "author": {"login": publish.OWNER}, "name": "Agent Garrett", "body": "",
                       "draft": False, "prerelease": False,
                       "assets": [{"name": "pkg", "digest": "sha256:abc", "state": "uploaded",
                                   "uploader": {"login": publish.OWNER}}]}
        self.ref_path = "git/ref/tags/" + self.tag
        self.responses = {self.ref_path: {"object": {"type": "commit", "sha": self.commit}},
                          "releases/7": self.record, "releases/latest": self.record}
        self.api = self.enterContext(patch.object(publish, "api", side_effect=self.respond))
        self.command = self.enterContext(patch.object(publish, "output"))

    def respond(self, repo, path):
        self.assertEqual(repo, publish.LINUX)
        self.assertIn(path, self.responses, "An unexpected request must not reach the provider")
        return self.responses[path]

    def chain(self, count):
        tags = [f"{index + 1:040x}" for index in range(count)]
        self.responses[self.ref_path] = {"object": {"type": "tag", "sha": tags[0]}}
        for index, sha in enumerate(tags):
            target = ({"type": "tag", "sha": tags[index + 1]} if index + 1 < count
                      else {"type": "commit", "sha": self.commit})
            self.responses["git/tags/" + sha] = {"sha": sha, "object": target}
        return tags

    def assert_refused_before_release(self):
        with self.assertRaises(RuntimeError):
            self.release.preflight()
        self.assertFalse(any(call.args[1].startswith("releases/") for call in self.api.call_args_list))
        self.command.assert_not_called()

    def test_lightweight_tag_uses_the_reviewed_commit(self):
        self.assertIs(self.release.preflight(), self.record)
        self.assertEqual([call.args[1] for call in self.api.call_args_list],
                         [self.ref_path, "releases/7", "releases/latest"])
        self.command.assert_not_called()

    def test_annotated_tag_preserves_release_and_asset_checks(self):
        tags = self.chain(1)
        self.assertIs(self.release.preflight(), self.record)
        self.assertEqual([call.args[1] for call in self.api.call_args_list],
                         [self.ref_path, "git/tags/" + tags[0], "releases/7", "releases/latest"])
        self.record["assets"][0]["digest"] = "different"
        with self.assertRaisesRegex(RuntimeError, "release files"):
            self.release.preflight()
        self.command.assert_not_called()

    def test_nested_annotated_tags_reach_only_the_reviewed_commit(self):
        tags = self.chain(3)
        self.assertIs(self.release.preflight(), self.record)
        self.assertEqual([call.args[1] for call in self.api.call_args_list],
                         [self.ref_path] + ["git/tags/" + sha for sha in tags]
                         + ["releases/7", "releases/latest"])
        self.command.assert_not_called()

    def test_wrong_terminal_commit_cannot_inspect_or_promote_a_release(self):
        for count in (0, 1):
            with self.subTest(annotated=count):
                if count:
                    tags = self.chain(count)
                    self.responses["git/tags/" + tags[-1]]["object"]["sha"] = "b" * 40
                else:
                    self.responses[self.ref_path] = {"object": {"type": "commit", "sha": "b" * 40}}
                self.api.reset_mock()
                self.assert_refused_before_release()

    def test_fetched_tag_object_must_match_the_requested_identity(self):
        tags = self.chain(1)
        self.responses["git/tags/" + tags[0]]["sha"] = "b" * 40
        self.assert_refused_before_release()

    def test_a_tag_cycle_is_rejected_before_refetching(self):
        tags = self.chain(2)
        self.responses["git/tags/" + tags[-1]]["object"] = {"type": "tag", "sha": tags[0]}
        self.assert_refused_before_release()
        self.assertEqual([call.args[1] for call in self.api.call_args_list],
                         [self.ref_path] + ["git/tags/" + sha for sha in tags])

    def test_eight_tag_objects_are_allowed(self):
        self.chain(8)
        self.assertIs(self.release.preflight(), self.record)
        self.assertEqual(sum(call.args[1].startswith("git/tags/") for call in self.api.call_args_list), 8)

    def test_a_ninth_tag_object_is_not_requested(self):
        tags = self.chain(9)
        self.assert_refused_before_release()
        self.assertEqual([call.args[1] for call in self.api.call_args_list],
                         [self.ref_path] + ["git/tags/" + sha for sha in tags[:8]])

    def test_malformed_or_unsupported_reference_objects_are_rejected(self):
        for value in (None, [], "tag", {}, {"type": "tree", "sha": self.commit},
                      {"type": "blob", "sha": self.commit}, {"type": "unknown", "sha": self.commit},
                      {"type": "commit", "sha": "../other"}, {"type": "tag", "sha": "b" * 39},
                      {"type": "commit", "sha": None}):
            with self.subTest(value=value):
                self.responses[self.ref_path] = {"object": value}
                self.api.reset_mock()
                self.assert_refused_before_release()

    def test_malformed_reference_responses_are_rejected(self):
        for value in (None, [], "tag", {}):
            with self.subTest(value=value):
                self.responses[self.ref_path] = value
                self.api.reset_mock()
                self.assert_refused_before_release()

    def test_malformed_fetched_tag_responses_are_rejected(self):
        for value in (None, [], "tag", {}, {"sha": "b" * 40},
                      {"sha": "0" * 39 + "1", "object": None}):
            with self.subTest(value=value):
                tags = self.chain(1)
                self.responses["git/tags/" + tags[0]] = value
                self.api.reset_mock()
                self.assert_refused_before_release()


if __name__ == "__main__":
    unittest.main()
