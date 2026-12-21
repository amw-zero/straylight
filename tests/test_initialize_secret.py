import importlib.util
import json
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


SOURCE = Path(__file__).resolve().parents[1] / "tools/initialize-secret.py"
spec = importlib.util.spec_from_file_location("initialize_secret", SOURCE)
initializer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(initializer)


class InitializeSecretTests(unittest.TestCase):
    def test_existing_authentication_keys_cannot_be_overwritten(self):
        client = Mock()
        client.list_secret_version_ids.return_value = {"Versions": [{"VersionId": "existing"}]}
        with self.assertRaises(ValueError):
            initializer.initialize(client, "arn:test", Path("missing"), "unused")
        client.put_secret_value.assert_not_called()

    def test_only_gateway_server_credentials_are_stored(self):
        client = Mock()
        client.list_secret_version_ids.return_value = {"Versions": []}
        hasher = Mock()
        hasher.hash.return_value = "$argon2id$v=19$test"
        argon2 = SimpleNamespace(PasswordHasher=Mock(return_value=hasher))
        with tempfile.TemporaryDirectory() as directory, patch.dict("sys.modules", {"argon2": argon2}):
            files = Path(directory)
            for name in initializer.VPN_FILES:
                (files / name).write_text(f"dummy {name}")
            (files / "ca.key").write_text("OFFLINE_SIGNING_KEY")
            initializer.initialize(client, "arn:test", files, "test password")
        stored = json.loads(client.put_secret_value.call_args.kwargs["SecretString"])
        self.assertNotIn("ca.key", stored)
        self.assertNotIn("OFFLINE_SIGNING_KEY", json.dumps(stored))
        self.assertNotIn("test password", json.dumps(stored))
        self.assertEqual(len({stored[name] for name in initializer.AUTH_SECRETS}), 3)

    def test_empty_gateway_file_has_a_safe_error_and_is_never_uploaded(self):
        client = Mock()
        client.list_secret_version_ids.return_value = {"Versions": []}
        argon2 = SimpleNamespace(PasswordHasher=Mock())
        with tempfile.TemporaryDirectory() as directory, patch.dict("sys.modules", {"argon2": argon2}):
            files = Path(directory)
            (files / "ca.crt").touch()
            with self.assertRaisesRegex(initializer.InitializationError, r"^ca\.crt is empty\.$"):
                initializer.initialize(client, "arn:test", files, "test password")
        client.put_secret_value.assert_not_called()

    def test_missing_aws_sdk_is_reported_before_prompting_for_password(self):
        arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:test"
        with tempfile.TemporaryDirectory() as directory:
            files = Path(directory)
            for name in initializer.VPN_FILES:
                (files / name).touch()
            arguments = [str(SOURCE), "--secret-arn", arn, "--vpn-files", directory]
            with (
                patch("sys.argv", arguments),
                patch("sys.stdin.isatty", return_value=True),
                patch.dict("sys.modules", {"boto3": None}),
                patch("getpass.getpass") as prompt,
            ):
                with self.assertRaisesRegex(initializer.InitializationError, r"Open a fresh \./startdev shell"):
                    initializer.main()
            prompt.assert_not_called()


if __name__ == "__main__":
    unittest.main()
