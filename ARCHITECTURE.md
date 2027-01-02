# Application Gateway

## 1. Goals

- Access web applications from a mobile phone, laptop, or desktop, from any network.
- Require both a trusted device and a separately authenticated user session.
- Keep applications off the public internet; keep application data and identity management under the owner's control.
- Deploy each application independently.
- Favor the smallest comprehensible system over high availability or elaborate automation.
- Use OpenVPN Community Edition with verified hybrid post-quantum key exchange. Do not silently fall back to classical-only key exchange.

## 2. Architecture

```text
 iPhone / laptop
   |  OpenVPN tunnel (mutual TLS, split tunnel)
   |  Internet: UDP 1194 only
   v
 +------------------- Gateway EC2 --------------------+
 | Elastic IP -> OpenVPN -> VPN interface (10.8.0.1)   |
 |                              |                      |
 |                         Caddy :443                  |
 |                         HTTPS / routing             |
 |                              |                      |
 |                 Authelia <-- auth check             |
 |                 local user + MFA                    |
 +------------------------------|----------------------+
                                | Private VPC HTTP
             +------------------+------------------+
             v                  v                  v
       App EC2 A          App EC2 B          App EC2 C
       private IP         private IP         private IP
       app + storage      app + storage      app + storage

 Control path (not in the application request path):
 Browser -> DNS (Route 53)
 Caddy -> Let's Encrypt ACME + Route 53 DNS-01
```

## Example AWS Deployment

| Component                 | Responsibility                                                                |
| ------------------------- | ----------------------------------------------------------------------------- |
| EC2 + VPC                 | One shared gateway and independent private application instances              |
| Elastic IP                | Stable public VPN endpoint                                                    |
| OpenVPN Community Edition | Device identity, encrypted tunnel and restricted network access               |
| Caddy                     | HTTPS termination, virtual-host routing and enforcement of Authelia decisions |
| Authelia                  | Local user authentication, MFA, authorization and sessions                    |
| Route 53                  | Domain registration (or DNS delegation from another registrar) and public DNS |
| Let's Encrypt             | Browser-trusted certificates, issued through DNS-01                           |
| EBS                       | Encrypted persistent storage and snapshots                                    |
| AWS Secrets Manager       | Gateway credentials retrieved directly using the EC2 instance role            |

Do not introduce ALB, CloudFront, Cognito, RDS, Kubernetes, managed NAT gateways, a third-party identity provider, Redis, or mandatory Terraform unless a concrete need arises and the owner agrees.

Use systemd for OpenVPN. Prefer a small Docker Compose configuration for Caddy and Authelia, as agreed. Host-native services are an acceptable alternative if binding to the VPN interface or using the instance role is simpler and safer. Document the choice. Application runtimes are independent.

## 3. Network and DNS

Example values only; choose non-overlapping addresses before deployment.

| Setting | Example |
|---|---|
| Domain | example.net |
| VPN endpoint | vpn.example.net -> gateway Elastic IP |
| VPN subnet | 10.8.0.0/24 |
| Gateway VPN IP | 10.8.0.1 |
| App DNS | Each configured app under apps.example.net resolves to 10.8.0.1 over the VPN |
| Auth portal | auth.apps.example.net -> 10.8.0.1 over the VPN |
| VPC | 10.42.0.0/16 |
| Gateway subnet | 10.42.0.0/24 (internet gateway route) |
| Application subnet | 10.42.1.0/24 (private; no direct internet gateway route) |
| First backend | 10.42.1.15:3000 |

## AWS Network Design

Use one VPC and, initially, one availability zone. Reuse existing suitable networking if it meets the invariants; otherwise create a minimal VPC with a public and private subnet. No public IPv4 or globally routable IPv6 on application instances. Do not expose IPv6 unintentionally.

Gateway security group: public inbound UDP 1194 only. No public SSH, HTTP, HTTPS, DNS or container management ports. Gateway host firewall: accept DNS, HTTPS and optionally administrative SSH on the VPN interface only; deny client-to-client traffic and VPN-to-VPC forwarding. Do not push a default route or the full VPC CIDR to VPN clients; route only the gateway VPN address (or narrowly necessary VPN subnet). The proxy itself has VPC access.

Application security group: allow the application's HTTP port only from the gateway security group; no broad VPC CIDR ingress. If SSH is necessary, allow it from the gateway security group and use SSH ProxyJump with private keys held on the administrator's device. No forwarded VPN route to backends. Disable unnecessary app-to-app ingress. Restrict egress as practical without breaking updates, time sync, DNS or intended application functionality.

Container apps that call external APIs can opt into the gateway's private HTTPS CONNECT proxy. Security groups grant access per application, and Squid allows each app's private IP to CONNECT only to its configured destination names on TCP 443. The app validates the upstream TLS connection end to end. The private route table has no internet default route. Accounts Dash uses this path to reach Plaid Sandbox and keeps SQLite in a bind-mounted directory on its encrypted EC2 root volume.

### Container release delivery

Each app has its own repo for source, tests, and its Docker build. The Straylight stack owns the private compute, network policy, DNS, and authenticated Caddy route. App releases update containers on an existing Docker host. The base AMI supplies the runtime and is reused across app releases.

The publisher uploads a compressed Docker image archive to a dedicated S3 artifact bucket. The object's name contains its SHA-256 digest, and the publisher uses a conditional upload to prevent overwriting that key. The publisher then updates a small per-app release manifest containing that digest. The host reads the manifest, downloads the selected archive, verifies its checksum, and loads it before switching containers. Rollback selects a retained digest in the manifest. Keep the digest in each release record so rollback works without S3 object versioning. Application data requires its own persistent storage and recovery plan.

The artifact bucket blocks public access and uses encryption at rest. It is separate from the Terraform state bucket. App hosts reach it over an S3 gateway endpoint on the private route table and use read-only instance roles scoped to their own app prefix. Publisher permissions are scoped to the app artifacts. The private subnet has no default internet route.

The S3 gateway endpoint has no hourly charge. Full archives require more disk space and transfer per release than layer-based pulls. Scanning and release validation belong in the app pipeline. Revisit registry-based delivery if release frequency or image size makes archive delivery cumbersome. [S3 gateway endpoints](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html) · [Docker image archives](https://docs.docker.com/reference/cli/docker/image/save/)

Prepare base AMIs and app build artifacts on an internet-connected build machine. The administrative jump host can support manual recovery or updates for hosts that use prepared AMIs. Review the scope and cost of any additional outbound access before enabling it.

### Split DNS

Use split DNS for `apps.example.net`. The public wildcard address record returns `10.8.0.1`, which some network resolvers filter as DNS rebinding protection. Connected clients send only queries for `apps.example.net` to `10.8.0.1` through OpenVPN. Other queries use the client's usual resolver, including `vpn.example.net` before the tunnel connects.

The gateway runs a dedicated dnsmasq instance bound to `10.8.0.1`. It serves local records for Authelia and the applications configured in Terraform, with no upstream servers. The host firewall permits TCP and UDP port 53 on `tun0` for that address. Linux desktop clients use a per-connection routing domain in NetworkManager.

Keep the public VPN address record and the public ACME DNS-01 challenge path. Caddy checks ACME TXT propagation through the VPC resolver. Retain the public app wildcard address record during client migration and remove it after confirming split DNS on the supported devices. Test browser access on Wi-Fi and cellular, including disconnect behavior.

## 4. Device authentication: OpenVPN

- Use a supported Community Edition server build and maintained clients. No Access Server licensing dependency.
- Create a dedicated private CA offline (e.g. Easy-RSA or equivalent); keep the CA signing key off the gateway and out of source control. This CA is distinct from Let's Encrypt.
- Issue a unique client certificate/key per device, plus a server certificate. Require mutual certificate authentication, verify server identity and certificate purpose, and enforce client certificate purpose.
- Use current recommended authenticated data ciphers (prefer AES-256-GCM if supported), TLS 1.3 where verified, no compression, and tls-crypt or tls-crypt-v2 where client-compatible. Document certificate validity, renewal and revocation via CRL, including terminating existing sessions when revoking a device.
- Securely transfer the client profiles, which may contain private keys. Do not store live profiles in Git or logs; prefer device-protected keys when feasible.
- Split tunnel only the gateway VPN IP. Disable client-to-client access and unauthorized forwarding.

### Post-quantum compatibility gate

Hybrid key exchange (e.g. X25519MLKEM768) is a requirement, not an assumption about a product name. Verify the precise OpenVPN Community Edition version, TLS backend, OpenSSL version/provider, server options and versions of the actual iOS and desktop clients. OpenVPN 2.7 and OpenSSL 3.5+ are candidates, not a guarantee.

Verify the negotiated TLS group on real connections with supported logs or reliable handshake diagnostics. Configure a server-side allowlist using the supported Community Edition option (investigate tls-groups); test both initial connection and relevant renegotiation/rekey behavior. Demonstrate that a classical-only client is rejected. Do not copy Access Server-specific settings into Community Edition, or use a generic TLS cipher listing as proof of the negotiated group.

Record evidence: versions, TLS backend, configured groups, negotiated group, data cipher, client outcomes, fallback rejection. If any required device cannot negotiate the required group or the negotiation cannot be verified, stop and report the blocker. Only an explicitly approved exception may relax this requirement; document its consequences.

Hybrid key exchange addresses harvest-now-decrypt-later risk for tunnel traffic, assuming correct implementation. Classical VPN certificates and browser certificates do not thereby become post-quantum authentication; this is not a claim that the entire system is quantum safe.

## 5. HTTPS, routing and authentication

Caddy listens on the VPN-facing address for HTTPS. Its administrative API is local-only. Do not open public ports 80/443 for certificates. With Docker, explicitly bind published ports to the VPN address, account for Docker's firewall behavior, and verify actual listener exposure after reboot.

Build or obtain a version-pinned Caddy binary/image containing the compatible Route 53 DNS provider module. Use Let's Encrypt ACME DNS-01 validation for a single-name certificate for each app and the auth portal. Separate certificates prevent HTTP/2 connection coalescing across these hostnames. Persist Caddy certificate/key storage with restrictive file permissions. Test ACME staging before production. Restrict the Caddy AWS instance role to the required hosted-zone record reads and ACME TXT record changes (plus necessary discovery/change-status permissions); prefer IMDSv2 and temporary role credentials over static keys. Verify plugin credential access, including from its container if used. Do not grant application instances DNS-write permissions or access to the gateway's metadata endpoint.

Caddy sends an authorization subrequest to Authelia using its documented forward-auth integration. Authelia listens on a private internal endpoint; its portal is available through Caddy at `auth.apps.example.net`, without recursively authenticating the login page. All application hosts must use a shared, fail-closed authenticated route policy. Unknown hosts must not reach an application. Reject or overwrite spoofable identity and forwarding headers; do not trust arbitrary proxies. Do not expose direct backend routes.

Authelia: one locally managed user, strong password hash (Argon2id where supported), SQLite storage, persistent local session/config secrets, and MFA. Prefer WebAuthn/passkey-compatible MFA with device verification; confirm the actual release supports the desired login flow. Do not assume passwordless login simply because WebAuthn is available. Use a second authenticator or recovery process. No public registration, external identity provider, or independent per-app login. Avoid mail infrastructure unless required; provision/reset the owner through an explicitly documented supported mechanism. Configure a shared secure session cookie for `apps.example.net`, HTTPS-only and appropriately scoped. Choose finite idle/absolute session lifetimes (proposed: 15 min idle, 8 h absolute, remember-me disabled; verify semantics). Test logout, expiration and SSO. Because sibling apps share an authentication boundary, deploy only owner-trusted apps under this cookie domain, protect session secrets, and avoid unsafe cross-origin assumptions. Apps performing state-changing actions still need suitable CSRF protections.

Example intent, not a complete runnable Caddyfile:

```caddyfile
notes.apps.example.net {
    import authenticated
    reverse_proxy 10.42.1.15:3000
}
```

Define the shared snippet once using the official version-matched Caddy/Authelia integration. Configure TLS and bind constraints separately. Validate actual configuration, including when auth is unavailable.

### Browser request

1. DNS resolves the application name to the gateway VPN IP.
2. OpenVPN authenticates the device before providing private connectivity.
3. Browser negotiates HTTPS with Caddy using a publicly trusted certificate.
4. Caddy asks Authelia to authorize the request. An unauthenticated browser is directed to the auth portal; after login and MFA it receives a session cookie.
5. Browser retries. Caddy forwards only authorized requests to the selected private EC2 backend. The response returns through the same path.

Applications use ordinary HTTP and need not integrate with Authelia. DNS and ACME are not in the normal application data path (DNS is used for name resolution). TLS terminates on the gateway; backend HTTP within the VPC is a deliberate simplicity trade-off. If the data sensitivity warrants backend TLS, discuss it first. No public cloud provider is removed from the trust boundary: AWS hosts the workloads.

## 6. Deployment and operations

- Start with one gateway and one disposable minimal HTTP application; demonstrate end-to-end behavior before onboarding real data.
- Encrypt all EBS volumes and snapshots. Keep app data and gateway persistent state in known directories/volumes; protect secrets with restrictive permissions. Do not log tokens, cookies or private keys.
- Keep configuration in version control; keep real credentials, profiles, state, and private keys outside it. Pin supported versions and provide a deliberate upgrade procedure.
- Deployment uses SSM Run Command for public configuration. The gateway reads one Secrets Manager secret using its EC2 role and stages credentials under `/run/straylight`; deployment requires no local secret directory or SSH key. Terraform manages only secret metadata and IAM permissions, never secret values. Keep the offline CA signing key separate from the gateway secret. Initial secret population and device enrollment are explicit one-time operations; routine deployment uses short-lived AWS credentials and `./deploy`.
- Use AWS account MFA, least-privilege IAM and a budget alert if approved. Document emergency gateway access without opening public SSH (e.g. explicitly configured SSM or EC2 recovery); SSM is optional, not required solely for routine access.
- Schedule EBS snapshots once approved, with defined retention. For live databases, choose app-consistent backup procedures as necessary; a snapshot is not automatically an application-consistent backup. Keep offline CA/authenticator recovery material separately. Prove restore, not merely snapshot creation.
- Adding an application: deploy another private EC2 instance, attach the appropriate security group, update the Caddy host route, validate and reload. Wildcard DNS/TLS and existing auth policy should require no changes. Document backend address changes after instance replacement.
- No HA initially. The gateway is a single point of failure. Provide a short rebuild/restore runbook.

## 7. Security invariants and acceptance tests

Tests should demonstrate the negative path, not just successful login. An unexecuted test is pending, not passed. Never scan infrastructure outside the owner's authorized scope.

| ID | Invariant / acceptance test | Evidence |
|---|---|---|
| N1 | From a device outside the VPN, public gateway TCP 22/80/443 and backend application ports are unreachable; infrastructure inspection shows only UDP 1194 public ingress and no public backend addresses. | SG, routes, listener inspection; external connection tests |
| N2 | Valid device profile connects; missing/untrusted/revoked client certificates fail; server identity mismatch fails; an already connected revoked device loses access. | VPN logs, connection outcomes, CRL and session termination |
| N3 | Hybrid PQ group negotiated by actual iOS and desktop clients; classical-only negotiation fails. | Version/build matrix and handshake evidence |
| N4 | VPN client can reach Caddy but cannot reach apps by private IP/port, internal auth port, admin API, metadata endpoint or another VPN client; ordinary internet traffic does not traverse the tunnel. | Negative connection tests, routes, public IP comparison |
| T1 | Safari/desktop browser trusts HTTPS without custom root install or warning. Each app and the auth portal serve certificates valid only for their own hostname. Renewal works without public HTTP ingress. | Browser checks, certificate inspection, ACME staging/renewal evidence |
| A1 | Trusted VPN device without a user session cannot fetch app content; correct login alone is insufficient when MFA is required; password + MFA grants access. | HTTP/browser results against app root and protected API/static paths |
| A2 | Expired, altered or logged-out session is denied; valid session works across a second configured app. | Cookie/session tests |
| A3 | Authelia down or returns a non-allow response -> application inaccessible; unknown host, spoofed forwarded/identity headers, alternate ports and IP requests cannot bypass policy. | Negative tests; backend request logs |
| A4 | Each backend application port accepts connections only from gateway SG, not another application instance, VPN clients or arbitrary VPC hosts. | SG inspection and authorized negative connection tests |
| O1 | Restart/reboot preserves routing, firewall policy, certs, auth storage and expected behavior; gateway recovery procedure documented. | Reboot and health checks |
| O2 | All persistent EBS volumes and snapshots encrypted; restore a test dataset plus required configuration/session state to an isolated instance, proving recoverability. | Storage settings and restore evidence |
| O3 | A second test application can be onboarded without auth code, VPN changes, or a new DNS record; deployment and OS update procedure works without a public backend endpoint. | Config diff and deployment test |

Run local configuration syntax checks and tests first; perform AWS/device tests only after approval and provisioning. Capture sanitized evidence and report PASS/FAIL/PENDING for each ID.

## 8. Unresolved decisions / approval gates

| Decision | Default proposal | Resolution needed |
|---|---|---|
| Domain, account and region | Owner-selected domain; one nearby AWS region | Confirm before purchase/provisioning |
| CIDRs and existing VPC | Example ranges above | Check existing VPC, home and common mobile networks |
| Compute | Small supported gateway instance, encrypted EBS; size apps independently | Confirm OS, architecture, storage and budget |
| VPN PQ | Enforce compatible hybrid group | Verify actual server build and devices; blocker otherwise |
| MFA / recovery | WebAuthn MFA, backup authenticator; local reset | Confirm preferred flow and device behavior |
| Proxy runtime | Compose with safe bindings, or host services if simpler | Choose with rationale; verify DNS plugin role access |
| Private app updates | Offline artifact transfer through gateway | Confirm feasible update process or approve egress |
| Backups | EBS snapshots, app-consistent backups as needed | Approve retention, schedule, costs; test restore |
| Backend TLS | HTTP in restricted VPC | Reconsider for sensitive applications |
| Emergency admin | VPN SSH + documented recovery | Confirm SSM or alternate controlled recovery |

No AWS resources have been provisioned. Before any live change, present the exact resources, estimated costs (including public IPv4, DNS, data transfer, storage and snapshots), plan, rollback and any remaining risks to the owner. Obtain explicit approval.

## 9. Implementation references

Verify version-matched official documentation when implementing. These references are starting points, not evidence that compatibility or deployment tests passed.

- OpenVPN Community 2.7 manual: https://openvpn.net/community-docs/community-articles/openvpn-2-7-manual/
- OpenVPN PQ status (includes commercial products; distinguish them from Community Edition): https://blog.openvpn.net/ai-threat-to-encryption-post-quantum
- iOS client: https://openvpn.net/connect-docs/connect-for-ios/
- Caddy wildcard patterns: https://caddyserver.com/docs/caddyfile/patterns
- Route 53 Caddy module: https://github.com/caddy-dns/route53
- Authelia Caddy integration: https://www.authelia.com/integration/proxies/caddy/
- Authelia docs: https://www.authelia.com/
- AWS subnets: https://docs.aws.amazon.com/vpc/latest/userguide/configure-subnets.html
- Let's Encrypt challenge types: https://letsencrypt.org/docs/challenge-types/
