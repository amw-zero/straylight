#!/bin/bash
# Runs as root through SSM. The directory contains public configuration only.
set -euo pipefail
umask 077
cd "$1"

install -m 600 secrets.py /opt/straylight/secrets.py
install -m 644 settings.json /etc/straylight/settings.json
install -m 644 secrets.service /etc/systemd/system/straylight-secrets.service
systemctl daemon-reload
if systemctl is-active --quiet straylight-secrets; then
  secret_changes=$(python3 /opt/straylight/secrets.py)
  read -r vpn_secret_changed auth_secret_changed <<< "$secret_changes"
else
  systemctl start straylight-secrets
  vpn_secret_changed=true
  auth_secret_changed=true
fi

# Validate candidate configuration before replacing live files.
if [ -f Caddyfile ]; then
  /usr/local/bin/caddy validate --config "$PWD/Caddyfile" --adapter caddyfile
  (
    set -a
    . /run/straylight/auth/secrets.env
    set +a
    /usr/local/bin/authelia config validate --config "$PWD/authelia.yml"
  )
fi
if [ -f dnsmasq.conf ]; then
  if [ ! -x /usr/sbin/dnsmasq ]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=5 update
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=5 install -y --no-install-recommends dnsmasq-base
  fi
  /usr/sbin/dnsmasq --test --conf-file="$PWD/dnsmasq.conf"
fi
/usr/local/sbin/openvpn --config "$PWD/openvpn.conf" --show-groups >/dev/null
nft -c -f firewall.nft

update_file() {
  local source=$1 target=$2 mode=$3 group=$4
  if ! cmp -s "$source" "$target"; then
    changed=true
  fi
  install -o root -g "$group" -m "$mode" "$source" "$target.next"
  mv -f "$target.next" "$target"
}

if [ -f app-proxy.conf ]; then
  if [ ! -x /usr/sbin/squid ]; then
    systemctl mask squid.service
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=5 update
    apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=5 install -y --no-install-recommends squid
  fi
  /usr/sbin/squid -k parse -f "$PWD/app-proxy.conf"
  changed=false
  update_file app-proxy.conf /etc/squid/squid.conf 644 root
  touch /etc/straylight/app-proxy-managed
  systemctl unmask squid.service
  systemctl enable squid.service
  if "$changed"; then
    systemctl restart squid.service
  else
    systemctl start squid.service
  fi
elif [ -f /etc/straylight/app-proxy-managed ]; then
  systemctl disable --now squid.service
fi

changed=$vpn_secret_changed
update_file openvpn.conf /etc/openvpn/server/server.conf 600 root
update_file openvpn.service /etc/systemd/system/straylight-openvpn.service 644 root
vpn_changed=$changed

update_file firewall.nft /etc/nftables.conf 600 root
nft -f /etc/nftables.conf
systemctl daemon-reload

if "$vpn_changed"; then
  systemctl restart straylight-openvpn
else
  systemctl start straylight-openvpn
fi

for attempt in {1..30}; do
  if ip -4 address show dev tun0 2>/dev/null | grep -Fq 'inet 10.8.0.1/24'; then
    break
  fi
  sleep 1
done
ip -4 address show dev tun0 | grep -Fq 'inet 10.8.0.1/24'
systemctl is-active --quiet straylight-openvpn
systemctl enable straylight-secrets straylight-openvpn

if [ -f dnsmasq.conf ]; then
  changed=false
  update_file dnsmasq.conf /etc/straylight/dnsmasq.conf 644 root
  update_file dns.service /etc/systemd/system/straylight-dns.service 644 root
  systemctl daemon-reload
  if "$changed"; then
    systemctl restart straylight-dns
  else
    systemctl start straylight-dns
  fi
  systemctl is-active --quiet straylight-dns
  systemctl enable straylight-dns
elif [ -f /etc/systemd/system/straylight-dns.service ]; then
  systemctl disable --now straylight-dns
fi

if [ ! -f Caddyfile ]; then
  systemctl disable --now straylight-caddy straylight-authelia
  exit 0
fi

changed=$auth_secret_changed
update_file authelia.yml /etc/authelia/configuration.yml 640 authelia
update_file authelia.service /etc/systemd/system/straylight-authelia.service 644 root
auth_changed=$changed

changed=$vpn_changed
update_file caddy.service /etc/systemd/system/straylight-caddy.service 644 root
caddy_restart=$changed
changed=false
if [ -f /etc/caddy/Caddyfile ] && ! cmp -s Caddyfile /etc/caddy/Caddyfile; then
  cp -p /etc/caddy/Caddyfile /etc/caddy/Caddyfile.previous
fi
update_file Caddyfile /etc/caddy/Caddyfile 640 caddy
caddy_changed=$changed
systemctl daemon-reload

if "$auth_changed"; then
  systemctl restart straylight-authelia
else
  systemctl start straylight-authelia
fi
if "$caddy_restart"; then
  systemctl restart straylight-caddy
elif "$caddy_changed"; then
  systemctl reload-or-restart straylight-caddy
else
  systemctl start straylight-caddy
fi
for service in straylight-caddy straylight-authelia; do
  systemctl is-active --quiet "$service"
done
curl --fail --silent --show-error --retry 10 --retry-connrefused --retry-delay 1 \
  --max-time 5 http://127.0.0.1:9091/api/health >/dev/null
systemctl enable straylight-caddy straylight-authelia
