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


class InitializationError(ValueError):
    """An initialization error whose message is safe to show."""


def initialize(client, secret_arn, vpn_files, password):
    if client.list_secret_version_ids(SecretId=secret_arn)["Versions"]:
        raise InitializationError("The secret already has a value. Refusing to replace persistent authentication keys.")
    try:
        from argon2 import PasswordHasher
    except ImportError:
        raise InitializationError("Python cannot import argon2. Open a fresh ./startdev shell and retry.") from None

    bundle = {}
    for name in VPN_FILES:
        try:
            bundle[name] = (vpn_files / name).read_text()
        except PermissionError:
            raise InitializationError(f"Permission denied reading {name}. Check the staged file's owner and permissions.") from None
        except UnicodeError:
            raise InitializationError(f"{name} is not a text file. Stage the original text file from Easy-RSA or OpenVPN.") from None
        except OSError:
            raise InitializationError(f"Cannot read {name} from the --vpn-files directory.") from None
        if not bundle[name].strip():
            raise InitializationError(f"{name} is empty.")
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
    parts = args.secret_arn.split(":", 5)
    if (
        len(parts) != 6 or parts[0] != "arn" or parts[2] != "secretsmanager"
        or not parts[3] or not parts[5].startswith("secret:")
    ):
        parser.error("--secret-arn must be a Secrets Manager secret ARN")
    try:
        import boto3
        from botocore.exceptions import BotoCoreError, ClientError
    except ImportError:
        raise InitializationError("Python cannot import boto3 or botocore. Open a fresh ./startdev shell and retry.") from None

    password = getpass.getpass("Choose the Authelia owner password (at least 16 characters): ")
    if len(password) < 16 or password != getpass.getpass("Confirm password: "):
        parser.error("passwords must match and contain at least 16 characters")
    try:
        client = boto3.client("secretsmanager", region_name=parts[3])
        initialize(client, args.secret_arn, args.vpn_files, password)
    except ClientError as error:
        # AWS response messages can contain sensitive request details.
        code = error.response["Error"]["Code"]
        if code in {"AccessDenied", "AccessDeniedException", "UnrecognizedClientException", "ExpiredTokenException"}:
            detail = "Check that you are signed in with an admin profile that can write the gateway secret."
        elif code == "ResourceNotFoundException":
            detail = "Check the secret ARN and AWS account."
        else:
            detail = "Check the secret status and your AWS permissions."
        raise InitializationError(f"Secrets Manager rejected the request. {detail}") from None
    except BotoCoreError:
        raise InitializationError("The AWS SDK could not complete the request. Check your AWS login and network access.") from None
    print("Gateway secret initialized. Run ./deploy to configure the gateway.")


if __name__ == "__main__":
    try:
        main()
    except InitializationError as error:
        print(f"Secret initialization stopped. {error}", file=sys.stderr)
        sys.exit(1)
    except Exception:
        # Never include password, PEM, SDK response bodies, or parser context in logs.
        print("Secret initialization stopped. Check file inputs, write permissions, and whether the secret already has a value.", file=sys.stderr)
        sys.exit(1)
