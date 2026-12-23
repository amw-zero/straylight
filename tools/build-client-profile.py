import argparse
import os
from pathlib import Path
import re
import tempfile


def main():
    parser = argparse.ArgumentParser(description="Build a self-contained OpenVPN client profile from existing credentials.")
    parser.add_argument("device_name", help="Device name passed to Easy-RSA")
    parser.add_argument("--remote", required=True, help="VPN hostname or Elastic IP")
    parser.add_argument("--server-name", required=True, help="Name on the VPN server certificate")
    parser.add_argument("--apps-domain", help="Generate an iOS profile with split DNS for this app domain")
    args = parser.parse_args()

    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", args.device_name):
        parser.error("invalid device name")
    for value in (args.remote, args.server_name):
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]*", value):
            parser.error("remote and server name must be hostnames or IPv4 addresses")
    if args.apps_domain is not None:
        label = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
        if len(args.apps_domain) > 253 or not re.fullmatch(rf"{label}(?:\.{label})+", args.apps_domain):
            parser.error("--apps-domain must be a fully qualified domain name without a trailing dot")

    template = Path(__file__).resolve().parents[1] / "gateway/client.ovpn.example"
    credentials = {
        "ca": Path("pki/ca.crt"),
        "cert": Path(f"pki/issued/{args.device_name}.crt"),
        "key": Path(f"pki/private/{args.device_name}.key"),
        "tls-crypt": Path("tls-crypt.key"),
    }
    output = Path(f"{args.device_name}.ovpn")
    try:
        replacements = {
            "remote": f"remote {args.remote} 1194",
            "verify-x509-name": f"verify-x509-name {args.server_name} name",
        }
        for directive, path in credentials.items():
            contents = path.read_text(encoding="ascii").rstrip("\n")
            if not contents:
                parser.error(f"{path} is empty")
            replacements[directive] = f"<{directive}>\n{contents}\n</{directive}>"

        lines = template.read_text(encoding="ascii").splitlines()
        if args.apps_domain is not None:
            # OpenVPN Connect 3.7.4 offers the hybrid group by default but
            # can reject it when set explicitly. The gateway requires it.
            lines = [line for line in lines if not line.startswith("tls-groups ")]
            lines.extend([
                "",
                "dhcp-option DNS 10.8.0.1",
                f"dhcp-option DOMAIN {args.apps_domain}",
            ])
        profile = "\n".join(replacements.get(line.partition(" ")[0], line) for line in lines)

        # Publish the complete profile with private permissions and no overwrite.
        with tempfile.NamedTemporaryFile(mode="w", encoding="ascii", dir=output.parent) as temporary:
            temporary.write(profile + "\n")
            temporary.flush()
            os.link(temporary.name, output)
    except FileExistsError:
        parser.exit(1, f"{output} already exists. Move it aside before generating a new profile.\n")
    except (OSError, UnicodeError) as error:
        parser.exit(1, f"Could not build profile: {error}\n")

    print(f"Created {output}")


if __name__ == "__main__":
    main()
