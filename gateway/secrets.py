#!/usr/bin/env python3
"""Read the gateway's single secret using its instance role; write runtime files."""

import grp
import json
import os
from pathlib import Path
import re
import sys
import tempfile


VPN_FILES = ("ca.crt", "server.crt", "server.key", "crl.pem", "tls-crypt.key")
AUTH_SECRETS = {
    "session_secret": "AUTHELIA_SESSION_SECRET",
    "storage_encryption_key": "AUTHELIA_STORAGE_ENCRYPTION_KEY",
    "jwt_secret": "AUTHELIA_IDENTITY_VALIDATION_RESET_PASSWORD_JWT_SECRET",
}


def render_files(bundle, owner_email):
    expected = set(VPN_FILES) | set(AUTH_SECRETS) | {"password_hash"}
    if not isinstance(bundle, dict) or set(bundle) != expected or not all(isinstance(value, str) and value for value in bundle.values()):
        raise ValueError("gateway secret fields do not match the documented schema")
    if not bundle["password_hash"].startswith("$argon2id$"):
        raise ValueError("an Argon2id password hash is required")
    if not all(re.fullmatch(r"[0-9a-f]{64}", bundle[name]) for name in AUTH_SECRETS):
        raise ValueError("authentication secrets must each be 32 random bytes encoded as lowercase hex")
    files = {f"vpn/{name}": (bundle[name].encode(), 0o600 if name.endswith(".key") else 0o644)
             for name in VPN_FILES}
    if owner_email is None:
        return files
    users = {"users": {"owner": {
        "disabled": False, "displayname": "Owner", "email": owner_email,
        "password": bundle["password_hash"],
    }}}
    files["auth/users.yml"] = (json.dumps(users).encode(), 0o640)
    files["auth/secrets.env"] = (
        "".join(f"{variable}={bundle[name]}\n" for name, variable in AUTH_SECRETS.items()).encode(), 0o600
    )
    return files


def install_files(files, runtime, auth_gid):
    changed = {"vpn": False, "auth": False}
    for group, mode, gid in (("vpn", 0o755, 0), ("auth", 0o750, auth_gid)):
        directory = runtime / group
        directory.mkdir(parents=True, exist_ok=True)
        os.chmod(directory, mode)
        os.chown(directory, 0, gid)
    for name, (content, mode) in files.items():
        path = runtime / name
        group = name.split("/")[0]
        changed[group] |= not path.exists() or path.read_bytes() != content
        temporary = None
        try:
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as output:
                temporary = Path(output.name)
                os.fchmod(output.fileno(), mode)
                os.fchown(output.fileno(), 0, auth_gid if group == "auth" else 0)
                output.write(content)
            os.replace(temporary, path)
        finally:
            if temporary and temporary.exists():
                temporary.unlink()
    return changed


def main():
    import boto3

    os.umask(0o077)
    settings = json.loads(Path("/etc/straylight/settings.json").read_text())
    client = boto3.client("secretsmanager", region_name=settings["region"])
    response = client.get_secret_value(SecretId=settings["secret_arn"])
    files = render_files(json.loads(response["SecretString"]), settings["owner_email"])
    changed = install_files(files, Path("/run/straylight"), grp.getgrnam("authelia").gr_gid)
    print(str(changed["vpn"]).lower(), str(changed["auth"]).lower())


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # SDK/JSON/parser exceptions must never echo a secret value into SSM or journals.
        print("Unable to load gateway credentials. Check Secrets Manager permissions and the schema in OPERATIONS.md.", file=sys.stderr)
        sys.exit(1)
