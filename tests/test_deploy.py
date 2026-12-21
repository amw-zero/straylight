"""Exercise deployment with fake CLIs; never contacts AWS."""

import base64
import gzip
import importlib.machinery
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader("straylight_deploy", str(ROOT / "deploy"))
spec = importlib.util.spec_from_loader(loader.name, loader)
deploy_module = importlib.util.module_from_spec(spec)
loader.exec_module(deploy_module)

FAKE_CLI = r'''
import json, os, pathlib, sys
tool, args = pathlib.Path(sys.argv[0]).name, sys.argv[1:]
with open(os.environ["DEPLOY_TEST_LOG"], "a") as log:
    log.write(json.dumps({"tool": tool, "args": args}) + "\n")
if tool == "terraform" and "output" in args:
    vpn_only = os.environ.get("DEPLOY_TEST_VPN_ONLY")
    if args[-1] == "deployment":
        no_dns = vpn_only or os.environ.get("DEPLOY_TEST_NO_DNS")
        endpoint = "198.51.100.20" if vpn_only else (None if no_dns else "vpn.example.net")
        print(json.dumps({"instance_id": "i-0123456789abcdef0", "region": "us-east-1", "vpn_endpoint": endpoint, "auth_url": None if no_dns else "https://auth.apps.example.net", "secret_arn": "arn:aws:secretsmanager:us-east-1:123456789012:secret:straylight/gateway-ABCDEF"}))
    elif vpn_only:
        print(json.dumps({"openvpn.conf": "test configuration", "settings.json": "{}"}))
    else:
        print(json.dumps({"Caddyfile": "test configuration", "authelia.yml": "test configuration", "settings.json": "{}"}))
elif tool == "aws":
    if "get-secret-value" in args or "batch-get-secret-value" in args:
        sys.exit("Deployment must not read secret values on the laptop")
    if "list-secret-version-ids" in args:
        print(json.dumps({"Versions": [] if os.environ.get("DEPLOY_TEST_EMPTY_SECRET") else [{"VersionId": "seeded"}]}))
    elif "describe-instance-information" in args:
        print('{"InstanceInformationList": [{"PingStatus": "Online"}]}')
    elif "send-command" in args:
        print('{"Command": {"CommandId": "test-command"}}')
    elif "get-command-invocation" in args:
        if os.environ.get("DEPLOY_TEST_FAIL"):
            print('{"Status": "Failed", "StandardOutputContent": "status: error", "StandardErrorContent": "Invalid gateway configuration"}')
        else:
            print(json.dumps({"Status": "Success", "StandardOutputContent": "Gateway configured remotely\n"}))
'''


class DeployTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.work = Path(self.directory.name)
        self.log = self.work / "commands.jsonl"
        tools = self.work / "bin"
        tools.mkdir()
        for name in ("terraform", "aws"):
            path = tools / name
            path.write_text(f"#!{sys.executable}\n" + FAKE_CLI)
            path.chmod(0o755)
        self.environment = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", DEPLOY_TEST_LOG=str(self.log))

    def deploy(self, *arguments, answer="deploy\n"):
        return subprocess.run(
            [sys.executable, ROOT / "deploy", *map(str, arguments)],
            input=answer, text=True, capture_output=True, env=self.environment,
        )

    def commands(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_plan_never_applies_or_connects(self):
        result = self.deploy("--plan")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.commands()
        self.assertEqual(calls[0], {
            "tool": "terraform",
            "args": [f"-chdir={ROOT / 'terraform' / 'straylight'}", "init", "-input=false", "-backend-config=backend.s3.tfbackend"],
        })
        self.assertTrue(all(call["tool"] == "terraform" and "apply" not in call["args"] for call in calls))

    def test_declined_plan_never_applies_or_connects(self):
        result = self.deploy(answer="no\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(all(call["tool"] == "terraform" and "apply" not in call["args"] for call in self.commands()))

    def test_deploy_before_dns_checks_bootstrap_through_ssm(self):
        self.environment["DEPLOY_TEST_NO_DNS"] = "1"
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("finished bootstrapping and is available through SSM", result.stdout)
        calls = self.commands()
        self.assertFalse(any("secretsmanager" in call["args"] or "gateway_configuration" in call["args"] for call in calls))
        command = next(call for call in calls if "send-command" in call["args"])
        parameters = json.loads(command["args"][command["args"].index("--parameters") + 1])
        self.assertEqual(parameters["commands"], [deploy_module.BOOTSTRAP_CHECK])

    def test_deploy_transfers_public_configuration_without_reading_secrets(self):
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.commands()
        self.assertTrue(all(call["tool"] in ("terraform", "aws") for call in calls))
        self.assertFalse(any("get-secret-value" in call["args"] or "batch-get-secret-value" in call["args"] for call in calls))
        command = next(call for call in calls if "send-command" in call["args"])
        parameters = json.loads(command["args"][command["args"].index("--parameters") + 1])
        source = parameters["commands"][0]
        encoded = re.search(r"base64.b64decode\('([^']+)'\)", source).group(1)
        files = json.loads(gzip.decompress(base64.b64decode(encoded)))
        self.assertEqual(set(files), {"Caddyfile", "authelia.yml", "settings.json", "configure.sh"})
        self.assertEqual(parameters["executionTimeout"], ["3600"])
        plan = next(call for call in calls if "plan" in call["args"])
        apply = next(call for call in calls if "apply" in call["args"])
        self.assertEqual(next(arg[5:] for arg in plan["args"] if arg.startswith("-out=")), apply["args"][-1])

    def test_vpn_only_deploy_checks_secret_and_uses_elastic_ip(self):
        self.environment["DEPLOY_TEST_VPN_ONLY"] = "1"
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Configured gateway: 198.51.100.20", result.stdout)
        self.assertNotIn("Authentication portal:", result.stdout)
        calls = self.commands()
        self.assertTrue(any("list-secret-version-ids" in call["args"] for call in calls))
        self.assertTrue(any("gateway_configuration" in call["args"] for call in calls))

    def test_failed_remote_configuration_is_reported(self):
        self.environment["DEPLOY_TEST_FAIL"] = "1"
        result = self.deploy()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("Configured gateway:", result.stdout)
        self.assertIn("status: error", result.stderr)
        self.assertIn("Invalid gateway configuration", result.stderr)

    def test_initial_provisioning_stops_cleanly_before_using_an_empty_secret(self):
        self.environment["DEPLOY_TEST_EMPTY_SECRET"] = "1"
        result = self.deploy()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Configured gateway:", result.stdout)
        self.assertIn("gateway secret is empty", result.stdout)
        self.assertFalse(any("ssm" in call["args"] for call in self.commands()))

    def test_no_local_credential_directory_option(self):
        result = self.deploy("--credentials", self.work)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.commands(), [])

    def test_wait_handles_eventual_consistency_and_pending_commands(self):
        error = subprocess.CalledProcessError(1, ["aws"], stderr="InvocationDoesNotExist")
        replies = iter([error, {"Status": "Pending"}, {"Status": "InProgress"}, {"Status": "Success"}])

        def aws(*args):
            reply = next(replies)
            if isinstance(reply, Exception):
                raise reply
            return json.dumps(reply)

        with patch.object(deploy_module.time, "sleep"), patch("sys.stdout", new_callable=io.StringIO):
            deploy_module.wait_for_command(aws, "command", "instance")

    def test_access_denied_is_not_retried(self):
        def aws(*args):
            raise subprocess.CalledProcessError(1, ["aws"], stderr="AccessDeniedException")

        with patch.object(deploy_module.time, "sleep") as sleep:
            with self.assertRaises(subprocess.CalledProcessError):
                deploy_module.wait_for_command(aws, "command", "instance")
            sleep.assert_not_called()

    def test_configuration_paths_cannot_escape_staging_directory(self):
        for name in ("..", "../file", "/tmp/file"):
            with self.assertRaises(ValueError):
                deploy_module.installation_command({name: "test"})


if __name__ == "__main__":
    unittest.main()
