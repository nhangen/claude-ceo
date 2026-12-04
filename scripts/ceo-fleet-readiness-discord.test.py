import datetime
import hashlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import call, patch

SPEC = importlib.util.spec_from_file_location("fleet_discord", Path(__file__).with_name("ceo-fleet-readiness-discord.py"))


class DeliveryTests(unittest.TestCase):
    def test_retained_failure_preserves_current_causes_through_publication_and_delivery(self):
        reporter = self.module.REPORT
        identity = "mac:trust-state"
        alert = self.root / "CEO/alerts/fleet-readiness-test.md"
        transitions = (
            ("fail", "collector-unsupported", "check-failed", True),
            ("unknown", "probe-timeout", "probe-timeout", True),
            ("unknown", "ssh-authentication", "ssh-authentication", True),
            ("unknown", "collector-unsupported", "collector-unsupported", True),
            ("not-required", None, None, True),
            ("pass", None, None, False),
        )
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            for check, supplied_code, expected_code, retained in transitions:
                with self.subTest(check=check, reason=supplied_code):
                    report = {
                        "schema_version": 1, "read_only": True,
                        "checked_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        "status": "pass" if check == "pass" else "fail" if check == "fail" else "unknown",
                        "failures": [identity] if check == "fail" else [],
                        "unknown": [identity] if check == "unknown" else [],
                        "machines": [{"id": "mac", "checks": {"trust-state": check}}],
                        "finding_details": {identity: {"code": supplied_code}} if supplied_code else {},
                    }
                    reporter.publish(report, {}, self.root, "test", None)
                    state = reporter.read_state(alert, "test")
                    self.assertEqual(state["active_failures"], [identity] if retained else [])
                    self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
                    ack = json.loads(self.ack.read_text())
                    self.assertEqual(ack["failures"], [identity] if retained else [])
                    self.assertEqual(ack["warnings"], [])
                    embed = json.loads(post.call_args.args[0].data)["embeds"][0]
                    description = embed["description"]
                    self.assertEqual(description.count(identity), int(retained))
                    self.assertIn("unverified/warning checks: 0.", description)
                    info_count = int(check == "unknown" and expected_code == "collector-unsupported")
                    self.assertIn(f"Informational coverage/skipped checks remain in the dashboard: {info_count}.", description)
                    if retained and check != "fail":
                        self.assertIn(f"retained failure: {identity}: previously verified; current evidence inconclusive.", description)
                        self.assertEqual(ack["retained_failures"], [identity])
                    elif check == "pass":
                        self.assertEqual(embed["title"], "Fleet readiness: recovered (test)")
                    else:
                        self.assertIn(f"\nfailure: {identity}:", description)
                    if expected_code:
                        self.assertEqual(state["finding_details"][identity]["code"], expected_code)
                        self.assertEqual(ack["reason_codes"][identity], expected_code)
                        self.assertIn(state["finding_details"][identity]["summary"], description)
                    self.assertFalse(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
        self.assertEqual(post.call_count, len(transitions))

    def test_legacy_overlap_ack_posts_one_corrected_payload_then_recovery(self):
        retained = "ml3:olla"
        warning = "ml2:reachability"
        informational = "ml2:trust-state"
        state = {
            "active_failures": [retained], "observed_failures": [],
            "unknown": [warning, informational, retained],
            "finding_details": {
                retained: {"code": "evidence-missing"},
                warning: {"code": "probe-timeout"},
                informational: {"code": "collector-unsupported"},
            },
        }
        legacy = {"failures": [retained], "warnings": [warning, retained],
                  "reason_codes": {retained: "evidence-missing", warning: "probe-timeout"}}
        fingerprint = hashlib.sha256(json.dumps(legacy, sort_keys=True).encode()).hexdigest()
        self.ack.write_text(json.dumps({**legacy, "schema_version": 1, "host": "test",
                                       "fingerprint": fingerprint, "delivered_at": "2026-12-03T12:00:00Z",
                                       "discord_message_id": "1234", "discord_channel_id": "5678"}))
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            description = json.loads(post.call_args.args[0].data)["embeds"][0]["description"]
            self.assertIn("Unresolved failed checks: 1; unverified/warning checks: 1.", description)
            self.assertIn("Informational coverage/skipped checks remain in the dashboard: 1.", description)
            self.assertIn(f"\nwarning: {warning}:", description)
            self.assertEqual(description.count(retained), 1)
            self.assertNotIn(informational, description)
            ack = json.loads(self.ack.read_text())
            self.assertNotEqual(ack["fingerprint"], fingerprint)
            self.assertEqual(ack["warnings"], [warning])
            self.assertFalse(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            self.assertTrue(self.deliver())
            self.assertEqual(json.loads(post.call_args.args[0].data)["embeds"][0]["title"],
                             "Fleet readiness: recovered (test)")
        self.assertEqual(post.call_count, 2)

    def test_malformed_observed_failures_is_rejected_before_delivery(self):
        state = {"active_failures": ["ml3:olla"], "observed_failures": "ml3:olla", "unknown": ["ml3:olla"]}
        with patch.object(self.module, "urlopen") as post:
            with self.assertRaises(ValueError):
                self.module.deliver(state, "test", self.ack, self.pending, self.webhook)
        post.assert_not_called()
        self.assertFalse(self.ack.exists())

    def test_supported_reason_explains_warning_and_deduplicates_repeat(self):
        state = {"active_failures": [], "unknown": ["ml2:ml2:reachability"], "finding_details": {"ml2:ml2:reachability": {"code": "probe-timeout"}}}
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            payload = json.loads(post.call_args.args[0].data)
            self.assertIn("time budget", payload["embeds"][0]["description"])
            self.assertFalse(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
        self.assertEqual(post.call_count, 1)

    def test_informational_gap_stays_in_state_without_initial_discord_warning(self):
        state = {"active_failures": [], "unknown": ["gpu:trust-state"], "finding_details": {"gpu:trust-state": {"code": "collector-unsupported"}}}
        with patch.object(self.module, "urlopen") as post:
            self.assertFalse(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
        post.assert_not_called()
        state["active_failures"] = ["gpu:trust-state"]
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            description = json.loads(post.call_args.args[0].data)["embeds"][0]["description"]
        self.assertEqual(post.call_count, 1)
        self.assertIn("retained failure: gpu:trust-state: previously verified; current evidence inconclusive.", description)
        self.assertEqual(json.loads(self.ack.read_text())["retained_failures"], ["gpu:trust-state"])

    def test_execution_failure_state_without_observed_failures_renders_plain_failure(self):
        state = {"active_failures": ["monitor:collector-report-execution"], "unknown": ["monitor:current-readiness-unverified"]}
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            description = json.loads(post.call_args.args[0].data)["embeds"][0]["description"]
        self.assertIn("\nfailure: monitor:collector-report-execution:", description)
        self.assertNotIn("retained failure", description)
        self.assertNotIn("retained_failures", json.loads(self.ack.read_text()))

    def test_rows_render_exit_code_and_missing_detail_fallback(self):
        state = {"active_failures": ["gpu:api"], "observed_failures": ["gpu:api"], "unknown": ["ml2:ml2:reachability"], "finding_details": {"gpu:api": {"code": "check-failed", "exit_code": 0}}}
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.module.deliver(state, "test", self.ack, self.pending, self.webhook))
            description = json.loads(post.call_args.args[0].data)["embeds"][0]["description"]
        self.assertRegex(description, r"\nfailure: gpu:api: [^\n]+\. Exit code: 0\. Next:")
        self.assertIn("\nwarning: ml2:ml2:reachability: collector provided no reason; inspect the detailed report.", description)

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.module = importlib.util.module_from_spec(SPEC)
        SPEC.loader.exec_module(self.module)
        self.ack = self.root / "ack.json"
        self.pending = self.root / "pending.json"
        self.webhook = "https://discord.com/api/webhooks/123/secret-test-value"

    def tearDown(self):
        self.directory.cleanup()

    def response(self):
        result = io.BytesIO(b'{"id":"1234","channel_id":"5678"}')
        result.status = 200
        return result

    def deliver(self, failures=None, warnings=None):
        return self.module.deliver({"active_failures": failures or [], "unknown": warnings or []}, "test", self.ack, self.pending, self.webhook)

    def test_initial_warning_is_sent_unchanged_is_quiet_recovery_is_sent(self):
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.assertTrue(self.deliver(warnings=["gpu:trust-state"]))
            self.assertFalse(self.deliver(warnings=["gpu:trust-state"]))
            self.assertTrue(self.deliver())
        self.assertEqual(post.call_count, 2)
        self.assertEqual(json.loads(self.ack.read_text())["discord_message_id"], "1234")
        self.assertNotIn("secret-test-value", self.ack.read_text())
        self.assertNotIn("secret-test-value", self.pending.read_text())

    def test_failed_delivery_retains_ack_and_retries_same_transition(self):
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()):
            self.deliver(warnings=["gpu:trust-state"])
        previous = self.ack.read_text()
        with patch.object(self.module, "urlopen", side_effect=OSError("secret-test-value")) as post, patch.object(self.module.time, "sleep") as sleep:
            with self.assertRaises(self.module.DeliveryError):
                self.deliver(failures=["gpu:api"])
        self.assertEqual(post.call_count, 3)
        self.assertEqual(sleep.call_args_list, [call(1), call(2)])
        self.assertEqual(self.ack.read_text(), previous)
        self.assertNotIn("secret-test-value", self.pending.read_text())
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()):
            self.assertTrue(self.deliver(failures=["gpu:api"]))

    def test_transient_failure_retries_and_acknowledges_valid_receipt(self):
        with patch.object(self.module, "urlopen", side_effect=[OSError("temporary"), self.response()]) as post, patch.object(self.module.time, "sleep") as sleep:
            self.assertTrue(self.deliver(failures=["gpu:api"]))
        self.assertEqual(post.call_count, 2)
        self.assertEqual(sleep.call_args_list, [call(1)])
        acknowledgment = json.loads(self.ack.read_text())
        self.assertEqual(acknowledgment["failures"], ["gpu:api"])
        self.assertEqual(acknowledgment["discord_message_id"], "1234")
        self.assertEqual(acknowledgment["discord_channel_id"], "5678")
        with patch.object(self.module, "urlopen") as post:
            self.assertFalse(self.deliver(failures=["gpu:api"]))
        post.assert_not_called()

    def test_http_error_or_missing_receipt_cannot_acknowledge(self):
        for status, body in ((500, b'{}'), (200, b'{}'), (204, b''), (200, b'[]'), (200, b'null'), (200, b'{"id":123,"channel_id":"5678"}')):
            with self.subTest(status=status, body=body):
                def response(*args, **kwargs):
                    value = io.BytesIO(body)
                    value.status = status
                    return value
                with patch.object(self.module, "urlopen", side_effect=response), patch.object(self.module.time, "sleep"):
                    with self.assertRaises(self.module.DeliveryError):
                        self.deliver(warnings=["gpu:trust-state"])
                self.assertFalse(self.ack.exists())

    def test_invalid_persisted_ack_cannot_suppress_delivery(self):
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()):
            self.deliver(warnings=["gpu:trust-state"])
        original = json.loads(self.ack.read_text())
        for key, value in (("schema_version", 2), ("discord_message_id", None), ("delivered_at", "invalid")):
            self.ack.write_text(json.dumps({**original, key: value}))
            with self.assertRaises((ValueError, TypeError)):
                self.deliver(warnings=["gpu:trust-state"])

    def test_post_receipt_write_failure_leaves_transition_unacknowledged(self):
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()), patch.object(self.module, "atomic_write", side_effect=[None, OSError("disk")]):
            with self.assertRaises(OSError):
                self.deliver(failures=["gpu:api"])
        self.assertFalse(self.ack.exists())

    def test_empty_initial_state_is_quiet_and_mentions_are_disabled(self):
        with patch.object(self.module, "urlopen") as post:
            self.assertFalse(self.deliver())
        post.assert_not_called()
        with patch.object(self.module, "urlopen", side_effect=lambda *a, **k: self.response()) as post:
            self.deliver(failures=["gpu:api"])
        request = post.call_args.args[0]
        self.assertEqual(json.loads(request.data)["allowed_mentions"], {"parse": []})
        self.assertEqual(post.call_args.kwargs["timeout"], 10)


if __name__ == "__main__":
    unittest.main()
