#!/bin/bash
set -euo pipefail
umask 077
cd /opt/straylight
. /etc/os-release
test "$ID" = debian && test "$VERSION_ID" = 13
test "$(dpkg --print-architecture)" = amd64

# Source builds need more memory than normal single-user operation. This file
# lives on encrypted EBS and is removed when bootstrap exits.
build_swap=$(mktemp /var/tmp/straylight-build.XXXXXX)
trap 'swapoff "$build_swap"; rm -f "$build_swap"' EXIT
fallocate -l 2G "$build_swap"
chmod 600 "$build_swap"
mkswap "$build_swap"
swapon "$build_swap"

export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=5 update
apt-get -o Acquire::Retries=5 install -y --no-install-recommends \
  ca-certificates curl nftables openssh-server openssl python3 python3-boto3 iproute2 \
  build-essential pkg-config libssl-dev liblz4-dev liblzo2-dev \
  libcap-ng-dev libnl-genl-3-dev

install -m 600 firewall.nft /etc/nftables.conf
cat > /etc/sysctl.d/90-straylight.conf <<'SYSCTL'
net.ipv4.ip_forward=0
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
SYSCTL
sysctl --system
systemctl enable --now nftables

# Provisioning/recovery channel; no public SSH is opened.
curl -fsSL --retry 5 https://s3.us-east-1.amazonaws.com/amazon-ssm-us-east-1/3.3.6133.0/debian_amd64/amazon-ssm-agent.deb -o ssm.deb
echo '6da87f5aa34fd3258b3b56a88801c0909c728269e132381c9c88d51460b30f7e  ssm.deb' | sha256sum -c -
dpkg -i ssm.deb
systemctl enable --now amazon-ssm-agent

# Debian 13 supplies maintained OpenSSL 3.5; do not build against older TLS.
dpkg --compare-versions "$(pkg-config --modversion openssl)" ge 3.5
curl -fsSL --retry 5 https://github.com/OpenVPN/openvpn/releases/download/v2.7.10/openvpn-2.7.10.tar.gz -o openvpn.tar.gz
echo '0584613ade97a5ab67bf3e7b99feaaf6a70d50f8a2600a66cc32ed2458d64d63  openvpn.tar.gz' | sha256sum -c -
tar -xzf openvpn.tar.gz
(
  cd openvpn-2.7.10
  ./configure --disable-dco --disable-plugin-auth-pam --disable-systemd
  make -j1
  make install
)
openssl list -tls-groups -tls1_3 | grep -F X25519MLKEM768

# Install the Nix-built binary using the gateway's instance role.
python3 - <<'PY'
import hashlib
import json
from pathlib import Path
import tempfile

import boto3

artifact = json.loads(Path("caddy-artifact.json").read_text())
destination = Path("/usr/local/bin/caddy")
s3 = boto3.client("s3", region_name=artifact["region"])
with tempfile.TemporaryDirectory(prefix=".caddy-", dir=destination.parent) as directory:
    binary = Path(directory) / destination.name
    s3.download_file(artifact["bucket"], artifact["key"], str(binary))
    with binary.open("rb") as handle:
        checksum = hashlib.file_digest(handle, "sha256").hexdigest()
    if checksum != artifact["sha256"]:
        raise SystemExit("Caddy binary does not match the deployment SHA-256 checksum")
    binary.chmod(0o755)
    binary.replace(destination)
PY
/usr/local/bin/caddy list-modules | grep -Fx 'dns.providers.route53'

curl -fsSL --retry 5 https://github.com/authelia/authelia/releases/download/v4.39.28/authelia-v4.39.28-linux-amd64.tar.gz -o authelia.tar.gz
echo 'e8ad9ff965cbf3b93138945e13cb4b7874c999c254772b2bb77952863177699c  authelia.tar.gz' | sha256sum -c -
mkdir -p authelia-bin
tar -xzf authelia.tar.gz -C authelia-bin
install -m 755 authelia-bin/authelia /usr/local/bin/authelia

id caddy >/dev/null 2>&1 || useradd --system --home-dir /var/lib/caddy --shell /usr/sbin/nologin caddy
id authelia >/dev/null 2>&1 || useradd --system --home-dir /var/lib/authelia --shell /usr/sbin/nologin authelia
install -d -m 755 /etc/openvpn/server
install -d -m 750 -o root -g caddy /etc/caddy
install -d -m 750 -o root -g authelia /etc/authelia
install -d -m 755 /etc/straylight
install -d -m 700 -o caddy -g caddy /var/lib/caddy
install -d -m 700 -o authelia -g authelia /var/lib/authelia
install -m 600 openvpn.conf /etc/openvpn/server/server.conf

install -m 644 openvpn.service /etc/systemd/system/straylight-openvpn.service
install -m 644 caddy.service /etc/systemd/system/straylight-caddy.service
install -m 644 authelia.service /etc/systemd/system/straylight-authelia.service
install -m 644 secrets.service /etc/systemd/system/straylight-secrets.service
cat > /etc/ssh/sshd_config.d/10-straylight.conf <<'SSH'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
AllowAgentForwarding no
AllowTcpForwarding local
GatewayPorts no
SSH
sshd -t
systemctl restart ssh
systemctl daemon-reload
touch /opt/straylight/bootstrap-complete
# ./deploy installs the site configuration and enables services after DNS setup.
