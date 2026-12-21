"""Check runtime secret handling without AWS access or elevated filesystem access."""

import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import runpy
import stat
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch


SOURCE = Path(__file__).resolve().parents[1] / "gateway/secrets.py"
spec = importlib.util.spec_from_file_location("gateway_secrets", SOURCE)
secrets = importlib.util.module_from_spec(spec)
spec.loader.exec_module(secrets)


def bundle():
    return dict(
        {name: f"test content for {name}" for name in secrets.VPN_FILES},
        password_hash="$argon2id$v=19$test",
        session_secret="a" * 64, storage_encryption_key="b" * 64, jwt_secret="c" * 64,
    )


class SecretTests(unittest.TestCase):
    def test_signing_key_is_rejected(self):
        values = bundle()
        values["ca.key"] = "OFFLINE_SIGNING_KEY"
        with self.assertRaises(ValueError) as error:
            secrets.render_files(values, "owner@example.net")
        self.assertNotIn("OFFLINE_SIGNING_KEY", str(error.exception))

    def test_incomplete_bundle_and_unsafe_environment_values_are_rejected(self):
        for change in ({"session_secret": "value\nINJECTED=true"}, {"password_hash": "plaintext"}):
            values = dict(bundle(), **change)
            with self.assertRaises(ValueError):
                secrets.render_files(values, "owner@example.net")
        values = bundle()
        del values["server.key"]
        with self.assertRaises(ValueError):
            secrets.render_files(values, "owner@example.net")

    def test_files_have_restricted_modes_and_idempotent_change_detection(self):
        files = secrets.render_files(bundle(), "owner@example.net")
        environment = files["auth/secrets.env"][0].decode()
        self.assertEqual(len(environment.splitlines()), 3)
        for line in environment.splitlines():
            self.assertRegex(line, r"^AUTHELIA_[A-Z_]+=[a-f0-9]{64}$")
        with tempfile.TemporaryDirectory() as directory, patch.object(secrets.os, "chown"), patch.object(secrets.os, "fchown"):
            runtime = Path(directory)
            self.assertEqual(secrets.install_files(files, runtime, 1234), {"vpn": True, "auth": True})
            self.assertEqual(secrets.install_files(files, runtime, 1234), {"vpn": False, "auth": False})
            self.assertEqual(stat.S_IMODE((runtime / "vpn/server.key").stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE((runtime / "vpn/crl.pem").stat().st_mode), 0o644)
            self.assertEqual(stat.S_IMODE((runtime / "auth/users.yml").stat().st_mode), 0o640)
            self.assertEqual(stat.S_IMODE((runtime / "auth/secrets.env").stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE((runtime / "auth").stat().st_mode), 0o750)
            rotated = dict(bundle(), **{"server.key": "rotated key"})
            self.assertEqual(secrets.install_files(secrets.render_files(rotated, "owner@example.net"), runtime, 1234), {"vpn": True, "auth": False})

    def test_vpn_only_configuration_writes_only_vpn_credentials(self):
        files = secrets.render_files(bundle(), None)
        self.assertEqual(set(files), {f"vpn/{name}" for name in secrets.VPN_FILES})

    def test_sdk_uses_role_credentials_and_reads_only_the_configured_secret(self):
        settings = {"region": "us-east-1", "secret_arn": "arn:secret:test", "owner_email": "owner@example.net"}
        client = Mock()
        client.get_secret_value.return_value = {"SecretString": json.dumps(bundle())}
        sdk = SimpleNamespace(client=Mock(return_value=client))
        with patch.dict(sys.modules, {"boto3": sdk}), patch.object(Path, "read_text", return_value=json.dumps(settings)), \
             patch.object(secrets.grp, "getgrnam", return_value=SimpleNamespace(gr_gid=1234)), \
             patch.object(secrets, "install_files", return_value={"vpn": False, "auth": False}), \
             contextlib.redirect_stdout(io.StringIO()):
            secrets.main()
        sdk.client.assert_called_once_with("secretsmanager", region_name="us-east-1")
        client.get_secret_value.assert_called_once_with(SecretId="arn:secret:test")
        self.assertEqual(len(client.mock_calls), 1)

    def test_exceptions_never_log_secret_values(self):
        sdk = SimpleNamespace(client=Mock(side_effect=RuntimeError("PRIVATE_KEY_MUST_NOT_BE_LOGGED")))
        errors = io.StringIO()
        settings = {"region": "us-east-1"}
        with patch.dict(sys.modules, {"boto3": sdk}), patch.object(Path, "read_text", return_value=json.dumps(settings)), \
             contextlib.redirect_stderr(errors), self.assertRaises(SystemExit) as error:
            runpy.run_path(str(SOURCE), run_name="__main__")
        self.assertEqual(error.exception.code, 1)
        self.assertNotIn("PRIVATE_KEY_MUST_NOT_BE_LOGGED", errors.getvalue())
        self.assertIn("Unable to load gateway credentials", errors.getvalue())


if __name__ == "__main__":
    unittest.main()
