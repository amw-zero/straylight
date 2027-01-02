# Operations

This is an initial single-owner deployment. The gateway runs native OpenVPN, Caddy, and Authelia under systemd. Caddy uses IMDSv2 instance-role credentials for DNS-01. The same instance role can read exactly one Secrets Manager secret; container app hosts use read-only roles scoped to their release artifacts. SSM handles deployment and emergency administration. VPN addressing is fixed at `10.8.0.0/24`.

## Straylight CLI

From the Straylight checkout, enter `./startdev` and install the Rust CLI with `cargo install --path cli --locked`. Add `$HOME/.cargo/bin` to your PATH. The Nix shell supplies Rust, Terraform, and an AWS CLI with browser-login support. App builds, checks, and uploads use Docker by default. Pass `--engine podman` to use Podman.

The development shell includes Podman. If the machine has no Podman image policy, the shell supplies the local-image export policy defined in `flake.nix`. The fallback permits local image exports and rejects registry pulls. Podman honors an existing user or system policy or an explicit `CONTAINERS_POLICY_JSON` setting. [Podman image policy](https://github.com/podman-container-tools/container-libs/blob/main/image/docs/containers-policy.json.5.md)

Register a context for each installation. Use the checkout with its local bootstrap state. Use separate checkouts for separate installations. The CLI can discover the AWS account from the bootstrap profile, or you can provide `--account` explicitly.

```sh
straylight context add home --infra-dir "$HOME/code/straylight" --region us-east-1
straylight context use home
straylight context refresh
straylight context show
```

Use `context refresh` to adopt an existing installation or refresh outputs after applying Terraform directly. For a new installation, run `bootstrap deploy` first. The context stores profile names and selected infrastructure outputs in `$XDG_CONFIG_HOME/straylight/contexts.json`, which defaults to `~/.config/straylight/contexts.json`. Terraform retains ownership of infrastructure state. Network outputs become available after applying a Straylight revision that exports them.

```sh
straylight bootstrap deploy --plan
straylight bootstrap deploy
straylight gateway deploy --plan
straylight gateway deploy
```

The CLI defaults to `admin` for bootstrap and `straylight-operator` for gateway deploys and releases. Use `--bootstrap-profile`, `--deploy-profile`, or `--release-profile` when adding a context to change those defaults. Use `--context NAME` to select a context for one invocation. Both deploy commands show the exact plan and require confirmation before applying. The first bootstrap deploy writes the main-stack backend settings. If a backend file already exists, the CLI checks that it matches the bootstrap output. Run `./build-gateway` in a fresh infrastructure checkout before the first gateway plan. You can also run `./deploy` directly.

## Bootstrap Terraform state

The bootstrap stack is in `terraform/bootstrap/`. The infrastructure that `./deploy` manages is in `terraform/straylight/`.

Use your existing `admin` profile for bootstrap and future changes to the bootstrap stack. Bootstrap creates the S3 state bucket, the scoped `straylight-operator` IAM user, and its deployment policies. Once you enable that user's console access and MFA, use the `straylight-operator` profile for Terraform plans and deployments.

From the repository root, enter `./startdev` or use Terraform 1.15 or later and AWS CLI v2.32 or later for browser sign-in. Bootstrap defaults to `us-east-1`. Set `aws_region` in `terraform/bootstrap/terraform.tfvars` if you use another region. If the public Route 53 zone already exists, add its ID as `deployment_hosted_zone_id`.

```hcl
# Optional settings
# aws_region                = "us-east-1"
# deployment_hosted_zone_id = "Z_REPLACE_WITH_EXISTING_PUBLIC_ZONE"
```

Use the same region for both stacks and the same hosted zone when you enable DNS. Keep the main stack's default `name = "straylight"` with these IAM policies. If the bucket already exists from an earlier bootstrap, run this in the checkout that holds its bootstrap state.

```sh
aws login --profile admin
aws sts get-caller-identity --profile admin
```

Confirm the AWS account and admin ARN, then initialize the stack and review the plan at the apply prompt.

```sh
AWS_PROFILE=admin terraform -chdir=terraform/bootstrap init
AWS_PROFILE=admin terraform -chdir=terraform/bootstrap apply
```

After the apply succeeds, generate the backend settings and print the gateway permissions boundary ARN.

```sh
terraform -chdir=terraform/bootstrap output -raw backend_config > terraform/straylight/backend.s3.tfbackend
terraform -chdir=terraform/bootstrap output -raw gateway_permissions_boundary_arn
```

The bucket has a generated name, blocks public access, enables versioning and server-side encryption, and is protected against Terraform destroy. Securely back up the local `terraform/bootstrap/terraform.tfstate` outside Git. It tracks the bucket and deployment IAM resources.

Save or copy `terraform/straylight/backend.s3.tfbackend` to each checkout used for deployment. It contains the bucket name and region and is ignored by Git. `./deploy` loads it during `terraform init`. Terraform stores Straylight's state at `straylight/terraform.tfstate` and uses `straylight/terraform.tfstate.tflock` for locking. AWS recommends waiting 15 minutes after versioning is first enabled before writing objects. [S3 versioning guidance](https://docs.aws.amazon.com/AmazonS3/latest/userguide/manage-versioning-examples.html)

For the default Terraform workspace, the deploy identity needs `s3:ListBucket` on the bucket, `s3:GetObject` and `s3:PutObject` on the state and lock objects, and `s3:DeleteObject` on the lock object. The scoped operator receives these permissions on the bootstrap bucket and the two objects. Bucket management stays with the bootstrap administrator. [Terraform S3 backend permissions](https://developer.hashicorp.com/terraform/language/backend/s3#s3-bucket-permissions)

If Straylight already has local infrastructure state, back it up securely and run the following as admin from the checkout that holds it. Confirm the migration prompt before using `./deploy`. [Terraform backend initialization](https://developer.hashicorp.com/terraform/cli/commands/init#backend-initialization)

```sh
AWS_PROFILE=admin terraform -chdir=terraform/straylight init -migrate-state -backend-config=backend.s3.tfbackend
AWS_PROFILE=admin terraform -chdir=terraform/straylight state list
```

## Configure the scoped deployment user

While signed in as admin, go to **IAM → Users → straylight-operator → Security credentials** and enable console access. Then sign in as the operator and enroll MFA. Run these commands with your deployment region and approve the browser sign-in as `straylight-operator`.

```sh
aws configure set region us-east-1 --profile straylight-operator
aws login --profile straylight-operator
aws sts get-caller-identity --profile straylight-operator
```

Confirm that the caller is `user/straylight-operator` in the intended account. If `terraform/straylight/terraform.tfvars` is missing, copy it from `terraform/straylight/terraform.tfvars.example`. Set `gateway_permissions_boundary_arn` in that file to the ARN printed by bootstrap. The boundary limits the IAM role Terraform can create and pass to EC2. Reserve the `/straylight/` IAM path and `Project=straylight` EC2 tag for this deployment. To adopt scoped access on an already deployed stack, review and apply the IAM path change as admin before switching identities. Changing the path replaces the gateway IAM role and instance profile.

The operator can manage the project's EC2 infrastructure and two Route 53 A records, work with the gateway secret's metadata, and run the AWS shell command document on the tagged gateway. EC2 discovery and Elastic IP association calls are regional permissions. Shell access to the gateway means the operator can access its runtime credentials. Keep secret initialization under the separate trusted identity described below.

## Prepare and provision

Choose an AWS account and region and check that both CIDRs avoid your networks. Select and verify a Debian 13 **amd64** AMI from a trusted publisher in that region. It must include cloud-init, Python 3, and the `admin` user. Pin its ID in `terraform/straylight/terraform.tfvars`. Custom app AMIs must have their runtime and packages installed before launch.

The default deployment creates two EC2 instances (`t3.micro` gateway with 1 GiB RAM and `t3.nano` demo with 512 MiB RAM), 28 GiB of encrypted gp3 root storage, one Elastic IP, two DNS records, networking, a gateway IAM role, and one Secrets Manager secret container. These are starting sizes for one owner and a minimal demo; measure memory and VPN throughput after deployment, and size real applications independently. No SSH key pair is needed by default. Check current regional EC2, public IPv4, EBS, Route 53, Secrets Manager, data-transfer, and CPU-credit prices before applying; retained volumes and any manual snapshots also cost money. Obtain approval for the exact saved plan and cost estimate before any live change, as required by [the architecture](ARCHITECTURE.md).

At 730 hours/month in `us-east-1`, the base estimate is about **$18.20/month**. It includes $7.59 gateway compute, $3.80 demo compute, $2.24 storage, $3.65 public IPv4, $0.50 for an existing standard hosted zone, and $0.40 for one secret. The S3 gateway endpoint has no hourly fee. Domain registration, API/DNS queries, artifact storage and requests, traffic, CPU-credit overages, and backups are additional. [EC2 pricing](https://aws.amazon.com/ec2/instance-types/t3/) · [EBS pricing](https://aws.amazon.com/ebs/pricing/) · [IPv4 pricing](https://aws.amazon.com/vpc/pricing/) · [DNS pricing](https://aws.amazon.com/route53/pricing/) · [Secrets Manager pricing](https://aws.amazon.com/secrets-manager/pricing/) · [S3 pricing](https://aws.amazon.com/s3/pricing/)

For routine deployment, use the `straylight-operator` profile for the scoped operator. Both Terraform and AWS CLI honor `AWS_PROFILE`. Renew the browser sign-in when it expires, then verify the caller before deploying.

Set `gateway_artifact_bucket` in `terraform/straylight/terraform.tfvars` to the bucket named in `backend.s3.tfbackend`. If you already ran bootstrap before Caddy artifact support was added, use the `admin` profile to review and apply the bootstrap IAM changes first. The updated policies let the operator manage Caddy artifacts and let the instance read its own artifact.

Run `./build-gateway` from the repository root before planning on a new checkout and after changing the build flake or lock file under `gateway/nix/`. The build requires Nix on an x86-64 Linux builder and uses a separate lock file from the dev shell. It produces `.build/gateway/bin/caddy`. Terraform uploads the binary to the private bootstrap bucket under a SHA-256-based key during apply.

```sh
./build-gateway
export AWS_PROFILE=straylight-operator
aws sts get-caller-identity
./deploy --plan
./deploy
```

`./deploy` initializes and validates Terraform, shows a saved plan, and asks you to type `deploy` before applying it. With DNS configured, deployment stops with initialization instructions if the secret is empty. Populate the secret once as described below, then rerun `./deploy`. Later runs wait for SSM and cloud-init, send public configuration through Run Command, and ask the gateway to read its own secret. Caddy reloads for route changes. Services restart when their configuration or credentials change, and VPN restarts disconnect clients. `--plan` stops after planning.

The deploy identity needs Terraform provisioning permissions, Secrets Manager `ListSecretVersionIds` metadata access, and SSM `DescribeInstanceInformation`, `SendCommand`, and `GetCommandInvocation` on this gateway and the `AWS-RunShellScript` document. Restrict `iam:PassRole` to the gateway role. It does not need to read secret values for routine deployment. The separate initialization identity needs `ListSecretVersionIds` and `PutSecretValue` on this one secret. The gateway role has only `GetSecretValue` for that secret and cannot create/change secret versions. No static AWS access keys are installed. Device profile import, WebAuthn enrollment, and real-device acceptance checks remain manual.

Terraform manages the secret's metadata and policy, never a `secret_version` or decrypted secret data source. Saved plans are temporary and contain public configuration, not secret values. AWS login creates a temporary authenticated session on the machine where it runs. Application instances have no public IP, IPv6 allocation, default internet route, or general egress.

Gateway bootstrap downloads Caddy **2.11.9** with Route 53 module **1.6.3** using the instance role. It checks the SHA-256 checksum before installing the binary. It builds OpenVPN **2.7.10** against Debian's OpenSSL **3.5+** and installs Authelia **4.39.28** and SSM Agent **3.3.6133.0** from checksum-verified releases. The OpenVPN build runs with limited concurrency and 2 GiB of temporary swap on the encrypted root volume. The swap is removed when bootstrap exits. Review advisories before deploying or upgrading these pinned versions. The Debian package repository supplies OS security patches.

An existing gateway keeps its original cloud-init configuration. If its first boot failed during the old Caddy compile, review a replacement plan after applying the bootstrap IAM changes and building the binary.

```sh
TF_CLI_ARGS_plan='-replace=aws_instance.gateway' AWS_PROFILE=straylight-operator ./deploy --plan
```

To apply that replacement after review, run the same command without `--plan`. Replacement interrupts gateway access. Back up any data you need from the existing instance first.

### Test the gateway before DNS

Leave `hosted_zone_id`, `acme_email`, and `vpn_test_client_cidr` unset in `terraform/straylight/terraform.tfvars`. Run `./deploy` with `AWS_PROFILE=straylight-operator`. It provisions the gateway and private applications, then checks via SSM that cloud-init completed. VPN ingress stays closed and the VPN, proxy, and authentication services wait for site configuration. The gateway uses outbound internet access for package downloads and SSM. [SSM network requirements](https://docs.aws.amazon.com/systems-manager/latest/userguide/setup-create-vpc.html)

Use the instance ID printed by `./deploy` to start a Session Manager shell as admin, either in the AWS console or from `./startdev`. To test gateway-to-app connectivity, get the demo application's private IP from Terraform and request its HTTP service from that session. [AWS Session Manager](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager.html)

```sh
aws ssm start-session --profile admin --region us-east-1 --target i-GATEWAY
```

```sh
AWS_PROFILE=straylight-operator terraform -chdir=terraform/straylight output -json applications
```

```sh
curl --fail --show-error http://DEMO_PRIVATE_IP:3000/
```

### Test OpenVPN before DNS

1. Follow [One-time secret initialization and gateway certificate](#one-time-secret-initialization-and-gateway-certificate), then [Provisioning a New Client](#provisioning-a-new-client) for the test device. Use the intended VPN server name on the gateway certificate even if its DNS record does not exist yet. The same secret also contains the credentials Authelia uses later.
2. Set `vpn_test_client_cidr` in `terraform/straylight/terraform.tfvars` to the test device's public IPv4 address with `/32`. Leave `hosted_zone_id` and `acme_email` unset. Review `AWS_PROFILE=straylight-operator ./deploy --plan` and apply with `AWS_PROFILE=straylight-operator ./deploy`. On an existing gateway, the plan should open only UDP `1194` to that address. Deployment starts OpenVPN and keeps Caddy and Authelia inactive.
3. Get the Elastic IP with `AWS_PROFILE=straylight-operator terraform -chdir=terraform/straylight output -raw gateway_public_ip`. In the device profile, use `remote GATEWAY_ELASTIC_IP 1194` and set `verify-x509-name` to the exact name on the gateway certificate.
4. Connect from the test device. For the OpenVPN CLI, follow [Connect from a Debian laptop](#connect-from-a-debian-laptop). Confirm the client receives a `10.8.0.x` address. In a gateway Session Manager shell, run `sudo cat /run/straylight-openvpn/status` and check that the device certificate name appears. Verify the negotiated TLS group on the real client as described in the acceptance checks. The firewall drops ICMP and the VPN routes only to the gateway, so test the demo app separately through SSM until HTTPS is configured.

Remove `vpn_test_client_cidr` and redeploy to close pre-DNS ingress when the test is complete. If you enable DNS, you can keep the setting to continue limiting VPN ingress to the test address.

### Enable the domain

1. Create or choose a public Route 53 hosted zone and delegate the domain to its nameservers.
2. Set `deployment_hosted_zone_id` in `terraform/bootstrap/terraform.tfvars` and reapply bootstrap as `admin` to grant access to that zone.
3. Set the same ID as `hosted_zone_id` and set `acme_email` in `terraform/straylight/terraform.tfvars`. Run `./deploy --plan` as `straylight-operator`. The plan should add DNS records and the gateway's DNS permissions while keeping the existing gateway. If `vpn_test_client_cidr` is unset, VPN ingress allows clients from any IPv4 address. Apply with `./deploy`. If prompted, initialize the gateway secret and rerun `./deploy`.

For emergency access, open a Session Manager shell from the AWS console or from `./startdev`, which supplies the Session Manager plugin.

```sh
aws ssm start-session --profile admin --target i-GATEWAY
```

Run these checks inside the gateway session.

```sh
sudo cloud-init status --wait
sudo test -f /opt/straylight/bootstrap-complete
sudo journalctl -u cloud-final --no-pager
```

The first successful site configuration enables the gateway services for reboot. `straylight-secrets.service` loads credentials before OpenVPN and Authelia on each boot; startup fails closed if AWS access or the secret is unavailable. A running gateway uses its loaded credentials rather than calling Secrets Manager for each request. Runtime files live under `/run/straylight`, on the OS's volatile runtime filesystem: VPN private keys and the auth environment are `0600`, the user database is `0640 root:authelia`, and the public CRL is readable by the unprivileged OpenVPN worker. The unit keeps this directory available for the lifetime of the services. Caddy certificate storage and the Authelia database remain on encrypted EBS. Never paste secret values into Run Command parameters or shell commands; the retrieval helper suppresses sensitive error details in logs.

## One-time secret initialization and gateway certificate

On a separate trusted machine, outside this repository, use a maintained Easy-RSA installation and OpenVPN CLI. Keep the CA signing key encrypted and offline. Replace `vpn.example.net` in the `build-server-full` command below with the VPN server name you want on the certificate. Use that same name in the client's `verify-x509-name` setting, including when testing against the Elastic IP before DNS is ready.

```sh
export EASYRSA_PKI="$PWD/pki"
export EASYRSA_ALGO=rsa
export EASYRSA_KEY_SIZE=3072
easyrsa init-pki
easyrsa build-ca
EASYRSA_CERT_EXPIRE=365 easyrsa build-server-full vpn.example.net nopass
EASYRSA_CRL_DAYS=30 easyrsa gen-crl
openvpn --genkey secret tls-crypt.key
```

Keep the signing key on encrypted offline media, separate from your laptop's normal disk and from the gateway. On the trusted machine, run the following from the directory containing both `pki/` and `tls-crypt.key`. Use the same server name you passed to `build-server-full`. This creates a separate directory containing just the five issued gateway files.

```sh
server_name=vpn.example.net
gateway_files=$(mktemp -d "$PWD/gateway-files.XXXXXXXX")
install -m 600 pki/ca.crt "$gateway_files/ca.crt"
install -m 600 "pki/issued/$server_name.crt" "$gateway_files/server.crt"
install -m 600 "pki/private/$server_name.key" "$gateway_files/server.key"
install -m 600 pki/crl.pem "$gateway_files/crl.pem"
install -m 600 tls-crypt.key "$gateway_files/tls-crypt.key"
printf '%s\n' "$gateway_files"
```

Never put `ca.key` in the gateway's secret or upload it to the gateway.

Initialize the secret from the repository root in a trusted provisioning environment using your administrative AWS session. The `./startdev` shell includes the Python dependencies for the helper. In another environment, install `argon2-cffi` and `boto3[crt]` if you are using an `aws login` profile. Point `--vpn-files` to the absolute path of the directory with the five staged files. The helper prompts for your owner password without echo, hashes it with Argon2id (64 MiB memory, three iterations), generates persistent random authentication keys, and writes directly to Secrets Manager. It refuses to overwrite an existing secret.

```sh
AWS_PROFILE=admin python3 tools/initialize-secret.py \
  --secret-arn arn:aws:secretsmanager:REGION:ACCOUNT:secret:straylight/gateway-SUFFIX \
  --vpn-files /path/to/issued-server-files
```

Use the secret ARN printed by `./deploy` when you first enable the VPN, or read it with `AWS_PROFILE=straylight-operator terraform -chdir=terraform/straylight output -json deployment`. Remove temporary uploaded server-file copies from the provisioning environment after successful initialization. Keep your normal password in your password manager; only its hash is stored in the secret. No Vault server, permanent laptop secret directory, or local SSH key is needed. Rerun `./deploy` to finish gateway configuration.

The secret's JSON schema is the five VPN file names above plus `password_hash`, `session_secret`, `storage_encryption_key`, and `jwt_secret`. The final three values must each be 32 cryptographically random bytes encoded as 64 lowercase hexadecimal characters. The helper creates these automatically. Do not regenerate `storage_encryption_key` while retaining the Authelia database: it encrypts authenticator registrations and other stored state. Updates to VPN credentials must preserve all authentication fields. The gateway rejects unexpected fields, including `ca.key`.

## Provisioning a New Client

Issue one certificate and private key per device. On the trusted CA machine, run this from the same directory where you created the existing `pki/`. Choose a unique name for the device, such as `phone` or `laptop`, and set a passphrase when Easy-RSA prompts for one.

```sh
export EASYRSA_PKI="$PWD/pki"
export EASYRSA_ALGO=rsa
export EASYRSA_KEY_SIZE=3072
device_name=laptop
EASYRSA_CERT_EXPIRE=90 easyrsa build-client-full "$device_name"
```

From the same directory containing `pki/` and `tls-crypt.key`, run the profile builder from the Straylight checkout. For an iPhone or iPad, use the [iOS generation command](#split-dns-on-mobile-clients) below. For a laptop, use this command. Replace `/path/to/straylight` with the checkout path and `vpn.example.net` with the name on the gateway certificate. For a [pre-DNS test](#test-openvpn-before-dns), use the gateway's Elastic IP for `--remote` and keep `--server-name` set to the certificate name.

```sh
python3 /path/to/straylight/tools/build-client-profile.py "$device_name" \
  --remote vpn.example.net --server-name vpn.example.net
```

The builder embeds the CA certificate, device certificate, device key, and shared `tls-crypt.key` in `<device_name>.ovpn`. Transfer that one file over a trusted channel and import it on the device. Store recovery copies encrypted. If the client key has a passphrase, OpenVPN still needs it to connect. Confirm the device can connect and appears in the OpenVPN status.

Configure and verify app DNS using [Linux with NetworkManager](#split-dns-on-linux-with-networkmanager) or [Mobile clients](#split-dns-on-mobile-clients).

The gateway already trusts certificates issued by this CA, so enrolling a client requires no Secrets Manager update or gateway redeploy. If VPN ingress is limited by `vpn_test_client_cidr`, the device must connect from that allowed public IP.

Renew device certificates before 90 days, the server before 365 days, and the CRL **before 30 days**. To revoke a lost device, use `easyrsa revoke phone`, generate a fresh CRL, update only `crl.pem` in the existing Secrets Manager JSON value from your trusted provisioning environment, and run `./deploy`. Preserve the other fields. The script restarts OpenVPN and Caddy when VPN credentials change; this terminates all current VPN sessions, including the revoked device. Test that it cannot reconnect. A missing or expired CRL is an outage to repair, never a reason to disable revocation checks.

### Connect from a Debian laptop

On the laptop, point the installed OpenVPN CLI at the generated profile. Adjust the path if you saved it elsewhere.

```sh
sudo /usr/sbin/openvpn --config "$HOME/vpn_creds/laptop.ovpn"
```

If prompted, enter the passphrase for the laptop's private key. Wait for `Initialization Sequence Completed` and keep the terminal open. In a second terminal, run `ip route get 10.8.0.1` and check that the route uses the VPN tunnel interface with a `10.8.0.x` source address. Press `Ctrl+C` in the OpenVPN terminal to disconnect.

### Split DNS on Linux with NetworkManager

The NetworkManager setup below applies the DNS rule when you connect the VPN and removes it when you disconnect. Replace `apps.example.net` with your app domain, such as `apps.straylightzero.net`.

1. Disconnect the command-line OpenVPN session. On Debian, install the OpenVPN plugin and the dnsmasq binary if needed.

   ```sh
   sudo apt install network-manager-openvpn dnsmasq-base
   ```

2. If NetworkManager already uses `dnsmasq` or `systemd-resolved`, keep that backend. On a Debian desktop using plain `/etc/resolv.conf`, enable NetworkManager's dnsmasq backend. Restarting NetworkManager can briefly interrupt the network connection.

   ```sh
   printf '[main]\ndns=dnsmasq\n' | sudo tee /etc/NetworkManager/conf.d/90-straylight-split-dns.conf
   sudo systemctl restart NetworkManager
   ```

3. Import the existing profile once. If you already imported it, skip the import command and use the existing connection name. Set `vpn_connection` below to the name printed by `nmcli` and `apps_domain` to your app domain. The `~` marks it as a DNS routing domain. The default internet route stays on the normal connection.

   ```sh
   nmcli connection import type openvpn file "$HOME/vpn_creds/laptop.ovpn"
   vpn_connection=laptop
   apps_domain=apps.example.net
   nmcli connection modify "$vpn_connection" \
     ipv4.routes 10.8.0.1/32 ipv4.ignore-auto-routes yes ipv6.ignore-auto-routes yes \
     ipv4.dns 10.8.0.1 ipv4.dns-search "~$apps_domain" \
     ipv4.ignore-auto-dns yes ipv6.ignore-auto-dns yes \
     ipv4.never-default yes ipv6.never-default yes
   ```

4. If the client private key is passphrase-protected, set NetworkManager to ask for its passphrase each time. This also fixes activation failing with `No valid secrets` when the prompt is missing.

   ```sh
   nmcli connection modify "$vpn_connection" +vpn.data cert-pass-flags=2
   ```

   Activate the connection. At the **Certificate password** prompt, enter the PEM passphrase for this device's private key.

   ```sh
   nmcli --ask connection up "$vpn_connection"
   ```

5. Check the gateway's OpenVPN logs for the negotiated TLS group before using the imported connection. Debian's NetworkManager OpenVPN importer can omit the profile's `tls-groups` directive, and the gateway enforces the required group. Follow [Acceptance evidence](#acceptance-evidence) to verify it. Run `getent ahostsv4 "demo.$apps_domain"` and check for `10.8.0.1`. With a production certificate, open `https://demo.apps.example.net/` using your domain and confirm the redirect to Authelia. Verify that ordinary sites still resolve. Run `nmcli connection down "$vpn_connection"` and confirm the private app is unreachable after disconnecting.

If the app fails to resolve while connected, query `10.8.0.1` directly with `dig @10.8.0.1 "demo.$apps_domain" A`. If that query fails, check `sudo journalctl -u straylight-dns -n 50 --no-pager` on the gateway. If that query works, check the laptop's NetworkManager DNS backend and routing domain. On a laptop with an active VPN, the direct query tests the gateway independently of the laptop's resolver configuration.

### Split DNS on mobile clients

Use OpenVPN Connect for iOS 3.7.4 or later for hybrid TLS key exchange. Issue a device certificate as described in [Provisioning a New Client](#provisioning-a-new-client). From the same directory containing `pki/` and `tls-crypt.key`, use `--apps-domain` to generate an iOS profile. Use your device name and deployment domains. If the device already has a certificate and key, reuse them. Move the old `.ovpn` file aside before running the builder, which protects existing files from being overwritten.

```sh
python3 /path/to/straylight/tools/build-client-profile.py phone \
  --remote vpn.example.net --server-name vpn.example.net \
  --apps-domain apps.example.net
```

The generated profile sends app DNS queries to `10.8.0.1` and leaves other queries on the device's normal resolver. It uses OpenSSL's default TLS group list to avoid the `SSL_CTX_set1_groups failed` error in OpenVPN Connect 3.7.4. The gateway requires `X25519MLKEM768` for every connection. [iOS release notes](https://openvpn.net/connect-docs/ios-release-notes/) · [Split DNS on iOS](https://openvpn.net/connect-docs/dns-servers-mobile-behavior/)

Transfer the profile over a trusted channel and import it using **Add → File** in OpenVPN Connect. If replacing an earlier import, disconnect and select the new import to reconnect. Enter the device key's passphrase when prompted.

#### Verify the iOS connection

If `vpn_test_client_cidr` is set, start on Wi-Fi whose public IPv4 matches that setting. Test cellular separately once its source IP is allowed. Verify the negotiated TLS group as described in [Acceptance evidence](#acceptance-evidence) and check that the iOS client log shows `10.8.0.1` and the app domain in its DNS settings. The public wildcard can make a browser test pass even when split DNS is inactive. In Safari, open the demo URL and an ordinary public site. Disconnect and confirm the demo becomes unreachable. Validate other mobile clients separately.

## Local user and MFA

The initialization helper creates the single `owner` user's Argon2id password hash and three persistent auth secrets in Secrets Manager. On boot/deploy, the gateway generates `/run/straylight/auth/users.yml` and `/run/straylight/auth/secrets.env` from that secret; these runtime files disappear on reboot and are fetched again. The owner email comes from `acme_email`. No password or hash is a Terraform input. Preserve the same storage encryption key when restoring SQLite.

`./deploy` starts the configured services and checks their status and Authelia's health endpoint. Check journals if it reports an error. Certificate issuance is asynchronous. Access initially uses the Let's Encrypt **staging** directory, whose certificates browsers do not trust. Inspect issuance with a diagnostic client first. Change `acme_directory` to the production URL below and rerun `./deploy`. Verify production browser trust before entering real credentials.

```hcl
acme_directory = "https://acme-v02.api.letsencrypt.org/directory"
```

Connect the VPN and visit `https://auth.apps.example.net`. Log in with the local password, then register a WebAuthn authenticator with user verification. This is password **plus** WebAuthn MFA. Register a second authenticator and keep it separately. TOTP and remember-me are disabled. Idle timeout is 15 minutes; absolute lifetime is eight hours. Sessions are in memory and restart logs users out; encrypted SQLite persists authenticator registrations.

For initial enrollment and recovery, the single-owner setup writes identity-verification notifications to `/var/lib/authelia/notifications.txt`, readable only by the Authelia user/root. Read the current enrollment link/code through a trusted administrative session, use it only in the expected auth portal, then remove the file. No email is sent. Authelia recommends another notifier for general production use; this local procedure deliberately requires administrative access and must be verified before storing real data. Web password reset is disabled: update only `password_hash` in Secrets Manager using a trusted provisioning environment, then run `./deploy`; leave persistent encryption keys unchanged. For a lost authenticator, use the second registered device; if both are lost, use the version-matched `authelia storage user webauthn --help` administrative removal commands, then reenroll through the same controlled notification procedure. Do not edit SQLite tables directly or weaken the two-factor policy.

## Application changes and updates

Each app gets a separate security group allowing its HTTP port only from the gateway group. Backends have no gateway secret or DNS-write access. Backends must not trust client-supplied identity headers through another ingress path. All apps under this cookie domain must be owner-trusted and implement their own CSRF protections.

### Add a container app from its own repo

The app repo owns its Dockerfile, tests, and versioned images. Straylight owns the private host, release delivery, DNS, and the authenticated route. The app should listen on all container interfaces and use its assigned HTTPS URL for redirects and absolute links. This procedure is for a stateless HTTP app. Arrange persistent storage and test its restore before deploying a stateful app. Updating the container discards its writable layer.

1. For an existing installation, plan and apply the bootstrap IAM updates as `admin` using [Bootstrap Terraform state](#bootstrap-terraform-state). In `terraform/straylight/terraform.tfvars`, set `app_pull_permissions_boundary_arn` to the bootstrap output of the same name. Review `AWS_PROFILE=straylight-operator ./deploy --plan` and deploy the main stack to create the dedicated artifact bucket and its S3 gateway endpoint. The endpoint has no hourly fee. [S3 gateway endpoints](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html)
2. Refresh the [CLI context](#straylight-cli) to pick up the app artifact bucket. For CI, give the app's publisher an identity scoped to its own `apps/<name>/` prefix. CI can register a release-only context with `straylight context add NAME --account ACCOUNT_ID --region AWS_REGION --bucket BUCKET`. The AWS credential chain still determines its credentials. You can also supply `--bucket`, `--region`, and `--profile` on individual release commands.
3. From the app repo, use the app name that you will add to Straylight Terraform. By default, upload builds a `linux/amd64` image from the current directory, tags it as `<app>:<short HEAD commit>`, and prints the uploaded archive's SHA-256 digest. The build uses the working tree, including any local changes. Promote selects that digest for the host to deploy.

   ```bash
   digest=$(straylight app upload --app notes)
   straylight app promote --app notes --digest "$digest"
   ```

   To build and check an image before uploading, use `straylight app build --app notes`, which prints the local image tag. Pass that tag to `straylight app check --image "$tag"` and `straylight app upload --app notes --image "$tag"`. You can use `app build --tag` to choose a custom tag or pass any compatible prebuilt image to `app upload --image`.

   For an HTTP smoke test, make `curlimages/curl:8.17.0` available locally and add `--smoke --port 8080 --health-path /health` to the check command, adjusting the port and path for the app. The check starts the image on an internal Docker network. Use `--env-file` with disposable settings for apps that require configuration to start. Upload preserves existing archives and never updates the release pointer. Record the digest with the app release for rollback.

4. Select a pinned x86-64 host AMI with Docker, AWS CLI, systemd, and cloud-init already installed. One option is the standard Amazon ECS-optimized Amazon Linux 2023 AMI, which can run the Docker workload without an ECS cluster. Look up the current recommended ID with `aws ssm get-parameter --profile admin --region us-east-1 --name /aws/service/ecs/optimized-ami/amazon-linux-2023/recommended/image_id --query Parameter.Value --output text`. Pin the returned ID and use at least the AMI's root snapshot size. The instance has no internet route to install packages on boot. [AWS AMI lookup](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/retrieve-ecs-optimized_AMI.html)
5. Add the app alongside the demo in `applications` in the Straylight `.tfvars` file. Use the app's container port for `container_port` and the desired port on the private host for `port`.

   ```hcl
   applications = {
     demo = {}
     notes = {
       ami_id         = "ami-REPLACE_WITH_DOCKER_HOST_IMAGE"
       instance_type  = "t3.micro"
       volume_size    = 30
       port           = 8080
       container_port = 8080
     }
   }
   ```
6. Review `straylight gateway deploy --plan` and deploy with `straylight gateway deploy`. On the VPN, open the app URL and confirm that signing in through Authelia reaches the app. Verify the demo still works. Remove `demo` from the map in a separate apply once the new app is ready. Its root volume is retained.

To release a new version, repeat the archive upload and digest publication. The host checks the release manifest every five minutes, verifies and loads the selected archive, and replaces the container if the digest changes. The app can briefly be unavailable during the restart. To roll back, publish the previous archive's SHA-256 digest to the same `deploy.sha256` object. Retain the archives you need for rollback. If the app fails to start, the host's journal for `straylight-app-update.service` and `docker logs straylight-app` are available through the optional administrative SSH path below.

### Run an app with a separate data volume

Set `data_volume_size` to the desired gp3 size in GiB and set `data_owner_uid` to the UID that owns the data. The gateway stack creates an encrypted EBS volume in the app subnet's Availability Zone. The host requires that volume before starting Docker and bind-mounts its ext4 filesystem into the container at `/data`. Terraform protects the volume from planned destruction and detaches it from the stopped host before attaching it to its replacement.

Prepare a new data volume once, outside the Straylight deploy. Get its ID from the `app_data_volume_ids` Terraform output, confirm the exact device and that the volume is new and empty, then create an ext4 filesystem on the whole device using a host with administrative access. If using a separate maintenance host, move the volume back to the app host after initialization. Straylight mounts the existing filesystem on startup and keeps Docker stopped if it cannot identify or mount it. If a previously used disk fails the check, inspect it or restore from backup before returning it to service. [AWS EBS format and mount guide](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-using-volumes.html)

Personal Finance uses 10 GiB for PostgreSQL at `/data/postgres`. Rails connects over a local Unix socket, and the Straylight VPN and authentication route reaches only its web server. Apply the bootstrap IAM update before the gateway stack. After applying, initialize `straylight app secrets set --app personal-finance` to generate its Rails signing key, then promote the app image. Keep the PostgreSQL major version stable across image releases until a database upgrade is planned.

Check that a test record survives an image redeploy and a replacement host attaching the same volume. See [the roadmap](ROADMAP.md) for the separate backup and restore work.

### Access a private container host through Session Manager

Set `ssm_access = true` for the app and use an AMI with SSM Agent 3.3.40.0 or newer. Apply the bootstrap permissions boundary update before applying the gateway stack. The agent uses the existing gateway proxy to reach the regional `ssm` and `ssmmessages` endpoints. After the gateway deploy finishes updating the proxy, wait for the host to show as online in Systems Manager. Use an administrative AWS identity with `ssm:StartSession` access to that instance. Session access can grant host administrator privileges, including access to the app's data. [AWS SSM Agent proxy settings](https://docs.aws.amazon.com/systems-manager/latest/userguide/configure-proxy-ssm-agent.html)

### Run Accounts Dash with Plaid Sandbox

Add this entry inside `applications`. Use the pinned Docker-host AMI from the previous section, and confirm its root snapshot fits the requested volume size.

```hcl
accounts-dash = {
  ami_id             = "ami-REPLACE_WITH_DOCKER_HOST_IMAGE"
  instance_type      = "t3.micro"
  volume_size        = 30
  port               = 4000
  container_port     = 4000
  data_owner_uid     = 1000
  data_volume_size   = 10
  https_egress_hosts = ["sandbox.plaid.com"]
  secrets            = true
  secret_env         = ["PLAID_ENV", "PLAID_CLIENT_ID", "PLAID_SECRET", "TOKEN_ENCRYPTION_KEY"]
  secret_constants   = { PLAID_ENV = "sandbox" }
  secret_generated   = ["TOKEN_ENCRYPTION_KEY"]
}
```

Accounts Dash stores its SQLite database at `/data/accounts.db`. The dedicated encrypted volume keeps that path available across host replacements. Follow [the data volume setup](#run-an-app-with-a-separate-data-volume) to initialize a new volume before starting the app.

For an existing deployment whose database is on the root disk, prepare a consistent copy of the recovered SQLite database before enabling `data_volume_size`. The gateway apply replaces the app host and attaches its new data volume. Restore `accounts.db` with UID `1000` on the prepared volume before starting Accounts Dash. If preparing the volume on the app host, stop `straylight-app-update.timer` and wait for any active update to finish before formatting and restoring the database. Start the updater after the restore. Keep the existing token encryption key in Secrets Manager so the restored Plaid links remain usable. Verify the database opens and that the linked institutions appear, then keep the same volume attached for subsequent deployments.

For rollback during the migration, retain the source disk and its snapshot. To recover from a root disk snapshot, create a temporary volume from it and copy a consistent SQLite database onto the dedicated app volume. After the migration, snapshot the dedicated data volume with SQLite writes paused. Restore to a new volume and verify it before switching the app over. [AWS EBS snapshot guidance](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-creating-snapshot.html)

On the gateway, deployment configures a private Squid listener with a separate destination allowlist per app. Only opted-in app security groups can connect. Accounts Dash sends its HTTPS requests through the listener, which permits CONNECT to `sandbox.plaid.com:443`. The app subnet keeps its existing private routes. [Plaid API environments and TLS](https://plaid.com/docs/api/)

Apply the bootstrap IAM update first. Review and apply the gateway plan, then refresh the CLI context. Enabling managed secrets changes the application's first-boot script and replaces an existing host.

From an interactive terminal in the Straylight development shell, use the context's bootstrap profile for Secrets Manager and its release profile for S3.

```bash
straylight context refresh
straylight app secrets set --app accounts-dash
```

The command prompts for the Plaid Sandbox credentials and creates the token encryption key at initialization. It preserves that key when updating credentials. Keep the key with the database backup so linked-account tokens remain readable after a restore. Secrets Manager holds the values, and the S3 deployment manifest holds the image digest and secret version ID. The host fetches the pinned version over the gateway's HTTPS proxy when it creates the container. Docker retains environment values in its metadata, where administrators with Docker access can read them.

If an image was already promoted, the first secret publication carries forward its digest. Otherwise, promote an image after setting the secret. Allow one release-check interval for startup. Use `straylight app secrets sync --app accounts-dash` after changing values in the AWS console or if the secret write succeeded but manifest publication failed. When editing in the console, preserve the entire JSON object and the existing encryption key. If an interrupted first write left a staged version with no `AWSCURRENT`, inspect the version in Secrets Manager and move `AWSCURRENT` to the intended version before syncing. Remove leftover Straylight staging labels once the active version has been confirmed.

For any opted-in application, `straylight app secrets set --app NAME` prompts privately for the declared `secret_env` keys. Put public settings such as environment names in `secret_constants`. List keys that need a one-time random 32-byte value in `secret_generated`. Straylight preserves those values on later edits. Keep actual credentials out of Terraform. You can also enter the complete JSON object directly in Secrets Manager and run `straylight app secrets sync --app NAME`. Update release publishers to use the manifest-aware CLI before migrating an existing app.

From the app host, verify the boundary using the gateway's private address from the deployment:

```sh
proxy=http://GATEWAY_PRIVATE_IP:3128
curl --max-time 10 --proxy "$proxy" -sS -o /dev/null -w '%{http_connect} %{http_code}\n' https://sandbox.plaid.com/
curl --max-time 10 --proxy "$proxy" -sS -o /dev/null -w '%{http_connect}\n' https://example.com/
curl --max-time 5 --noproxy '*' -sS -o /dev/null https://sandbox.plaid.com/
```

Expect a CONNECT status of 200 for Plaid, a CONNECT status of 403 for the unrelated host, and a connection failure for the direct request. The Plaid root path need only return an HTTP response. Then open `accounts-dash.apps.<domain>` on the VPN and use a Plaid Sandbox test institution to verify linking and transaction sync.

### Move Accounts Dash to Plaid Production

Confirm Production access for Transactions in the Plaid Dashboard before switching. Use `secret_constants = { PLAID_ENV = "production" }` and allow `production.plaid.com` in `https_egress_hosts`. The host updater validates the pinned secret against the configured public environment and the expected keys. Review the deployment plan for an app host replacement when applying changed user data. Keep the Sandbox database for rollback and prepare a separate Production database. Plaid Items are tied to their environment. [Plaid API environments](https://plaid.com/docs/api/)

After deploying, run `straylight app secrets set --app accounts-dash` and enter the Production client ID and secret privately. Keep the existing token encryption key. The existing image can be used for the initial desktop test. After the host's next release check, open Accounts Dash over the VPN and link one intended Production institution. Confirm transaction sync before linking other accounts. Check Plaid Dashboard requirements for the institution, particularly for mobile OAuth redirects. [Plaid launch checklist](https://plaid.com/docs/launch-checklist/)

### Deploy an app from a prepared AMI

Add an entry to `applications`, setting its prepared AMI, port, storage, and optional offline-compatible user data. Entries using the base AMI run the disposable demo unless custom user data is supplied. A custom AMI starts its preinstalled services. Plan/apply updates that app independently.

User data is **initial bootstrap only**; Terraform deliberately ignores later changes to gateway user data so application changes do not replace or reboot the shared gateway. After adding/replacing an app, or changing gateway configuration/ACME settings, run:

```sh
./deploy
```

The script installs routes using the current backend IPs and keeps `/etc/caddy/Caddyfile.previous` for rollback. The gateway deploy grants Caddy access to the DNS-01 TXT record for each configured app. The wildcard DNS record points app hostnames at the gateway. Backends intentionally cannot download packages. Build replacement AMIs on an internet-connected build machine, verify them, and change only the app's `ami_id`; restore persistent data before routing traffic. If direct artifact transfer becomes necessary, explicitly configure the optional `ssh_public_key` and use SSH ProxyJump through the VPN gateway with administrator-held keys and no agent forwarding. Only then are backend SSH rules/key pairs created. SSH is not a deployment prerequisite. Do not add NAT or enable IP forwarding for updates.

Gateway binary upgrades are explicit maintenance: review version pins/checksums and upstream changes, back up persistent state, test a replacement in isolation, and restore state before switching the Elastic IP. `./deploy` applies current gateway configuration and units; changes to the build installer/binary versions require a deliberate rebuild. Use `terraform -chdir=terraform/straylight plan -replace=aws_instance.gateway` for a reviewed rebuild, then reprovision/restore credentials and state. Avoid rerunning the installer against live state without a maintenance window. Recheck the hybrid negotiation and negative paths after any VPN/TLS/client upgrade.

## Testing without public HTTP availability

Rehearse gateway changes on a separate deployment before applying them to the live gateway. This is especially useful for AMI, cloud-init, package, firewall, and backend connectivity changes that could interrupt access.

1. Use a separate AWS test account and checkout. Run bootstrap there to get a separate state bucket and scoped operator. Use test-only AWS profiles and confirm that the caller identity and `terraform/straylight/backend.s3.tfbackend` both point to the test environment before planning. Use test data and credentials.
2. Check out the candidate revision and follow [Test the gateway before DNS](#test-the-gateway-before-dns). Leave the hosted zone unset. Plan and apply against the test backend, then use SSM to check cloud-init, system logs, and HTTP connectivity from the gateway to the private apps. For installer or binary changes, test on a fresh test gateway because Terraform ignores user-data changes on an existing instance.
3. For changes to VPN, Caddy, Authelia, or certificate issuance, continue the rehearsal with a dedicated test domain and test credentials over the VPN. The pre-DNS SSM check covers provisioning and private connectivity. The test domain lets you also exercise TLS, MFA, and VPN access without opening public HTTP or HTTPS ingress.
4. After the rehearsal passes, switch to the production checkout and profile. Review a fresh production plan and check specifically for gateway replacement or service restarts before applying.

## Backup, restore, and rollback

Known disk state is `/etc/openvpn/server` and `/etc/authelia` (public configuration), `/var/lib/authelia`, `/var/lib/caddy`, and each app's data directory (demo: `/srv/demo`). Secrets Manager holds the persistent credential value; `/run/straylight` contains only runtime copies and is not a backup target. Keep the CA and backup authenticators separately. Root EBS volumes are encrypted and retained on termination, including `terraform destroy`; record volume IDs before changes. Retained volumes require manual cleanup after verified recovery. Removing an app removes its network access and instance but keeps its volume.

Snapshot schedules and retention are intentionally pending owner approval. Before real data, approve a schedule/retention and perform an isolated restore. Stop writes (including Authelia) or use application-supported database backups before snapshots. Preserve access to the secret version matching the Authelia database, especially its storage encryption key. EBS snapshots of these encrypted volumes remain encrypted. Restrict snapshot access and do not make them public. Terraform destruction schedules the secret for deletion with a 30-day recovery window; recover it before that window expires if needed. That recovery window is not an independent backup. Snapshots do not preserve offline CA or device recovery material.

For recovery, use the console's SSM terminal first. If the agent/OS fails, stop the gateway, attach its retained root volume to a controlled recovery instance in the same availability zone, and repair/copy its disk state. Rebuild using the pinned AMI/configuration, restore persistent directories with correct ownership, retain the same Secrets Manager value, and run `./deploy`. Runtime credentials are fetched again rather than copied from a laptop. Check EIP association and `vpn` DNS. Run the acceptance tests against restored test data before serving real apps. Terraform provisions infrastructure, not automatic data recovery.

Rollback a bad route change by restoring the previous Caddyfile and reloading. Roll back an app with its previous AMI and restored data, then refresh routes. After an unsuccessful initial deployment, review `terraform -chdir=terraform/straylight plan -destroy` before cleanup; an existing hosted zone is never destroyed. Preserve volumes until recovery is proven, then explicitly delete unwanted volumes/snapshots. The gateway is a single point of failure.

## Acceptance evidence

`python3 -m unittest discover -s tests` checks the deployment workflow using fake CLIs, secret redaction/permissions, initialization safeguards, and failure handling. To run the mocked Terraform tests in a fresh checkout, run `terraform -chdir=terraform/straylight init -backend=false` followed by `terraform -chdir=terraform/straylight test`. The tests check network constraints, encrypted storage, a second app, CIDR overlap rejection, and deployment without SSH keys. Local syntax checks do not establish AWS or device behavior. Every live acceptance ID in [ARCHITECTURE.md](ARCHITECTURE.md) is currently **PENDING**:

| IDs | Required evidence after approved provisioning |
| --- | --- |
| N1, A4 | Inspect SGs/routes/public addresses; from authorized external devices test public TCP 22/80/443 and app ports fail. From an unrelated app/VPC host, backend HTTP must fail. |
| N2 | Test trusted, untrusted, missing, wrong-server-name, expired, and revoked certificates, including disconnection of an active revoked device. |
| N3 | Record exact OpenVPN/client/OpenSSL builds, initial and rekey negotiated TLS group, and AES-256-GCM. Test each actual iOS/desktop device; force a classical-only client (`tls-groups X25519`) and require rejection. |
| N4 | Inspect client routes/public IP; test other clients, backend private IPs, metadata, gateway VPC IP, ports 9091/2019, and arbitrary forwarding are inaccessible over the tunnel. |
| T1 | Test DNS on real Wi-Fi/cellular, production certificate trust, staging issuance and renewal without opening TCP 80/443. |
| A1–A3 | Test no-session, password-only, MFA, logout, idle/absolute expiry, SSO across two apps, altered cookies, unknown hosts, spoofed headers, alternate IP/ports, and Authelia outage. Protected content must never appear on denial. |
| O1–O3 | Inspect `ss -lntup`, `nft list ruleset`, systemd/journals; reboot; restore encrypted test data; add a second app and perform an offline update. |

For N3, the configured `tls-groups X25519MLKEM768` allowlist and `openssl list -tls-groups -tls1_3` establish only configuration/support. OpenVPN's `--show-groups` lists legacy EC groups and omits the hybrid group. Save actual connection logs (`journalctl -u straylight-openvpn`) showing the negotiated group, including after `reneg-sec` rekey. If this build does not report the group, use reliable handshake diagnostics and document how it was observed. A generic cipher list is insufficient. If any required device fails or the group cannot be observed, **stop onboarding** and report the blocker; no classical fallback is permitted. A successful hybrid exchange does not make classical certificate authentication post-quantum.

Record sanitized PASS/FAIL/PENDING evidence per architecture ID without cookies, enrollment codes, private keys, or full client profiles.

## References

- [OpenVPN Community 2.7 manual](https://openvpn.net/community-docs/community-articles/openvpn-2-7-manual/) and [pinned server release](https://github.com/OpenVPN/openvpn/releases/tag/v2.7.10).
- [Caddy forward-auth integration](https://www.authelia.com/integration/proxies/caddy/) and [Route 53 plugin](https://github.com/caddy-dns/route53).
- [Authelia WebAuthn](https://www.authelia.com/configuration/second-factor/webauthn/), [session semantics](https://www.authelia.com/configuration/session/introduction/), and [filesystem notifier limitations](https://www.authelia.com/configuration/notifications/file/).
- [AWS SSM on Debian](https://docs.aws.amazon.com/systems-manager/latest/userguide/agent-install-deb.html).
- [Temporary AWS credentials with Terraform](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/security.html), [Secrets Manager role permissions](https://docs.aws.amazon.com/secretsmanager/latest/userguide/auth-and-access_iam-policies.html), and [secret encryption](https://docs.aws.amazon.com/secretsmanager/latest/userguide/security-encryption.html).
