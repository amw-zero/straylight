from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class BuildClientProfileTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.work = Path(directory.name)
        for filename in ("pki/ca.crt", "pki/issued/phone.crt", "pki/private/phone.key", "tls-crypt.key"):
            path = self.work / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"fixture for {path.name}\n", encoding="ascii")

    def build_profile(self, *options):
        result = subprocess.run(
            [
                sys.executable, ROOT / "tools/build-client-profile.py", "phone",
                "--remote", "vpn.example.net", "--server-name", "vpn.example.net",
                *options,
            ],
            cwd=self.work, capture_output=True, text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.work / "phone.ovpn"

    def test_ios_profile_has_split_dns_and_server_verification(self):
        profile = self.build_profile("--apps-domain", "apps.example.net")
        text = profile.read_text(encoding="ascii")
        directives = text.splitlines()
        self.assertIn("route-nopull", directives)
        self.assertIn("route 10.8.0.1 255.255.255.255", directives)
        self.assertIn("dhcp-option DNS 10.8.0.1", directives)
        self.assertIn("dhcp-option DOMAIN apps.example.net", directives)
        self.assertIn("tls-version-min 1.3", directives)
        self.assertIn("remote-cert-tls server", directives)
        self.assertIn("verify-x509-name vpn.example.net name", directives)
        self.assertFalse(any(line.startswith("tls-groups ") for line in directives))
        self.assertIn("<key>\nfixture for phone.key\n</key>", text)
        self.assertEqual(stat.S_IMODE(profile.stat().st_mode), 0o600)

    def test_default_profile_retains_explicit_hybrid_group(self):
        directives = self.build_profile().read_text(encoding="ascii").splitlines()
        self.assertIn("tls-groups X25519MLKEM768", directives)
        self.assertFalse(any(line.startswith("dhcp-option ") for line in directives))
