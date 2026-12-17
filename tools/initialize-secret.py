#!/usr/bin/env python3
"""Initialize gateway credentials once from a trusted provisioning environment."""

import argparse
import getpass
import json
from pathlib import Path
import secrets
import sys
import uuid


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from gateway.secrets import AUTH_SECRETS, VPN_FILES, render_files


def initialize(client, secret_arn, vpn_files, password):
    if client.list_secret_version_ids(SecretId=secret_arn)["Versions"]:
        raise ValueError("The secret already has a value. Refusing to replace persistent authentication keys.")
    from argon2 import PasswordHasher

    bundle = {name: (vpn_files / name).read_text() for name in VPN_FILES}
    bundle["password_hash"] = PasswordHasher(time_cost=3, memory_cost=65536, parallelism=1).hash(password)
    bundle.update({name: secrets.token_hex(32) for name in AUTH_SECRETS})
    render_files(bundle, "owner@example.net")  # Validate before storing; no runtime files are written here.
    client.put_secret_value(
        SecretId=secret_arn, SecretString=json.dumps(bundle),
        ClientRequestToken=str(uuid.uuid5(uuid.NAMESPACE_URL, secret_arn)),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--secret-arn", required=True)
    parser.add_argument("--vpn-files", required=True, type=Path, help="trusted directory containing the five issued VPN server files")
    args = parser.parse_args()
    if not sys.stdin.isatty():
        parser.error("run in an interactive terminal so the password can be entered without echo")
    for name in VPN_FILES:
        if not (args.vpn_files / name).is_file():
            parser.error(f"missing VPN file: {name}")
    password = getpass.getpass("Choose the Authelia owner password (at least 16 characters): ")
    if len(password) < 16 or password != getpass.getpass("Confirm password: "):
        parser.error("passwords must match and contain at least 16 characters")
    import boto3

    region = args.secret_arn.split(":")[3]
    initialize(boto3.client("secretsmanager", region_name=region), args.secret_arn, args.vpn_files, password)
    print("Gateway secret initialized. Run ./deploy to configure the gateway.")


if __name__ == "__main__":
    try:
        main()
    except Exception:
        # Never include password, PEM, SDK response bodies, or parser context in logs.
        print("Secret initialization stopped. Check file inputs, write permissions, and whether the secret already has a value.", file=sys.stderr)
        sys.exit(1)
