"""Unit tests for analog_notifier.py (the APNs notifier), extracted from install.sh by run.sh.

A device token's APNs environment follows how its build was signed, not which app it is: a
TestFlight copy of app.analog.dev holds a production token. These pin that the notifier learns
the environment from Apple's answer and pushes to the app the phone registered as.
"""
import importlib.util
import json
import os
import tempfile
import unittest
from unittest import mock

import RNS

_spec = importlib.util.spec_from_file_location("analog_notifier", os.environ["ANALOG_NOTIFIER"])
notifier = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(notifier)

PRODUCTION_HOST = "api.push.apple.com"
SANDBOX_HOST = "api.development.push.apple.com"
TOKEN = "ab" * 32


class FakeResponse:
    def __init__(self, status_code, reason=None):
        self.status_code = status_code
        self.text = json.dumps({"reason": reason}) if reason else ""

    def json(self):
        return json.loads(self.text)


class FakeApple:
    """Answers each APNs host with a fixed response and records every request."""

    def __init__(self, answers):
        self.answers = answers
        self.requests = []

    def post(self, url, json=None, headers=None):
        host = url.split("/")[2]
        self.requests.append({"host": host, "token": url.rsplit("/", 1)[-1], "topic": headers["apns-topic"]})
        return self.answers[host]


class NotifierTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        key = os.path.join(self.dir.name, "key.p8")
        with open(key, "w") as f:
            f.write("-----BEGIN PRIVATE KEY-----\n")
        self.tokens_path = os.path.join(self.dir.name, "tokens.json")
        self.conf_path = os.path.join(self.dir.name, "notifier.conf")
        with open(self.conf_path, "w") as f:
            f.write(f"[notifier]\ntoken_db = {self.tokens_path}\ncoalesce_window_seconds = 0\n")
            for env, bundle in (("production", "app.analog.app"), ("sandbox", "app.analog.dev")):
                f.write(f"\n[apns.{env}]\nteam_id = T\nkey_id = K\nbundle_id = {bundle}\nkey_path = {key}\n")
        patches = (mock.patch.dict(os.environ, {}, clear=False),
                   mock.patch.object(notifier.Apns, "_token", lambda self: "jwt"))
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)
        os.environ.pop("CREDENTIALS_DIRECTORY", None)
        self.notifier = notifier.Notifier(self.conf_path)
        self.notifier.reload()

    def tearDown(self):
        self.dir.cleanup()

    def register(self, owner, env, bundle, token=TOKEN, identity="11" * 16):
        self.write_tokens({owner: {"token": token, "env": env, "bundle_id": bundle, "identity": identity}})

    def write_tokens(self, entries):
        with open(self.tokens_path, "w") as f:
            json.dump(entries, f)

    def tokens(self):
        with open(self.tokens_path) as f:
            return json.load(f)

    def answer(self, production, sandbox):
        apple = FakeApple({PRODUCTION_HOST: production, SANDBOX_HOST: sandbox})
        patch = mock.patch.object(notifier.Apns, "_http", lambda self: apple)
        patch.start()
        self.addCleanup(patch.stop)
        return apple


class LearnedEnvironmentTests(NotifierTest):
    def test_testflight_dev_token_is_pushed_through_production(self):
        self.register("aa" * 16, "sandbox", "app.analog.dev")
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(400, "BadDeviceToken"))

        self.notifier.ping("aa" * 16)

        self.assertEqual([r["host"] for r in apple.requests], [SANDBOX_HOST, PRODUCTION_HOST])
        self.assertEqual(apple.requests[1]["topic"], "app.analog.dev")
        self.assertEqual(self.tokens()["aa" * 16]["env"], "production")

    def test_learned_environment_is_used_first_next_time(self):
        self.register("aa" * 16, "sandbox", "app.analog.dev")
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(400, "BadDeviceToken"))
        self.notifier.ping("aa" * 16)
        apple.requests.clear()

        self.notifier.ping("aa" * 16)

        self.assertEqual([r["host"] for r in apple.requests], [PRODUCTION_HOST])

    def test_token_refused_by_both_keeps_its_registration(self):
        self.register("aa" * 16, "sandbox", "app.analog.dev")
        apple = self.answer(production=FakeResponse(400, "BadDeviceToken"),
                            sandbox=FakeResponse(400, "BadDeviceToken"))

        self.notifier.ping("aa" * 16)

        self.assertEqual(len(apple.requests), 2)
        self.assertEqual(self.tokens()["aa" * 16]["env"], "sandbox")

    def test_other_refusals_are_not_retried(self):
        self.register("aa" * 16, "sandbox", "app.analog.dev")
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(400, "DeviceTokenNotForTopic"))

        self.notifier.ping("aa" * 16)

        self.assertEqual([r["host"] for r in apple.requests], [SANDBOX_HOST])

    def test_relay_wake_learns_on_the_relaying_phones_registration(self):
        hop_identity = "22" * 16
        self.write_tokens({
            "bb" * 16: {"token": TOKEN, "env": "sandbox", "bundle_id": "app.analog.dev", "identity": hop_identity},
            "cc" * 16: {"token": "cd" * 32, "env": "production", "bundle_id": "app.analog.app", "identity": "33" * 16},
        })
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(400, "BadDeviceToken"))
        self.notifier.table = mock.Mock(next_hop=lambda h: hop_identity, transport_identity=lambda: b"t")
        self.notifier.pending = {"stored": {"h": "cc" * 16, "attempts": 0, "due": 0}}

        self.notifier.relay_sweep({"stored"})

        self.assertEqual([r["host"] for r in apple.requests], [SANDBOX_HOST, PRODUCTION_HOST])
        self.assertEqual(self.tokens()["bb" * 16]["env"], "production")
        self.assertEqual(self.tokens()["cc" * 16]["env"], "production")


class RetireTests(NotifierTest):
    def test_dead_token_drops_its_registration(self):
        self.register("aa" * 16, "production", "app.analog.app")
        self.answer(production=FakeResponse(410, "Unregistered"), sandbox=FakeResponse(200))

        self.notifier.ping("aa" * 16)

        self.assertNotIn("aa" * 16, self.tokens())

    def test_dead_relay_token_drops_the_relaying_phones_registration(self):
        hop_identity = "22" * 16
        self.write_tokens({
            "bb" * 16: {"token": TOKEN, "env": "production", "bundle_id": "app.analog.app", "identity": hop_identity},
            "cc" * 16: {"token": "cd" * 32, "env": "production", "bundle_id": "app.analog.app", "identity": "33" * 16},
        })
        self.answer(production=FakeResponse(410, "Unregistered"), sandbox=FakeResponse(200))
        self.notifier.table = mock.Mock(next_hop=lambda h: hop_identity, transport_identity=lambda: b"t")
        self.notifier.pending = {"stored": {"h": "cc" * 16, "attempts": 0, "due": 0}}

        self.notifier.relay_sweep({"stored"})

        self.assertNotIn("bb" * 16, self.tokens())
        self.assertIn("cc" * 16, self.tokens())


class TopicTests(NotifierTest):
    def test_topic_is_the_app_the_phone_registered_as(self):
        self.register("aa" * 16, "production", "app.analog.dev")
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(200))

        self.notifier.ping("aa" * 16)

        self.assertEqual(apple.requests[0]["topic"], "app.analog.dev")

    def test_registration_without_a_bundle_uses_its_profiles(self):
        self.write_tokens({"aa" * 16: TOKEN})
        apple = self.answer(production=FakeResponse(200), sandbox=FakeResponse(200))

        self.notifier.ping("aa" * 16)

        self.assertEqual(apple.requests[0]["topic"], "app.analog.app")


class RegistrationTests(NotifierTest):
    def setUp(self):
        super().setUp()
        # Registrar.__init__ starts Reticulum; handle() needs only the config and RNS.
        self.registrar = object.__new__(notifier.Registrar)
        self.registrar.RNS = RNS
        self.registrar.cp = notifier.load_config(self.conf_path)
        self.identity = RNS.Identity()
        self.owner = RNS.Destination.hash_from_name_and_identity("lxmf.delivery", self.identity).hex()

    def handle(self, token, bundle="app.analog.dev"):
        return self.registrar.handle(json.dumps({"apns_token": token, "bundle_id": bundle}).encode(), self.identity)

    def test_same_token_keeps_the_learned_environment(self):
        self.register(self.owner, "production", "app.analog.dev", identity=self.identity.hash.hex())

        result = self.handle(TOKEN)

        self.assertEqual(self.tokens()[self.owner]["env"], "production")
        self.assertFalse(result["changed"])

    def test_new_token_starts_from_its_bundles_environment(self):
        self.register(self.owner, "production", "app.analog.dev", identity=self.identity.hash.hex())

        self.handle("ef" * 32)

        self.assertEqual(self.tokens()[self.owner]["env"], "sandbox")


if __name__ == "__main__":
    unittest.main()
