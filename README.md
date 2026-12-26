# Straylight

A private application gateway for personal web applications on AWS. Access requires a trusted device certificate and a separate user login with MFA.

```text
Device → OpenVPN → Caddy → private application EC2 instances
                     ↕
                  Authelia
```

Only the VPN port is public. Caddy serves HTTPS over the VPN, checks every application request with Authelia, and routes it to a private backend. Applications need no authentication integration. Wildcard DNS and Let's Encrypt certificates cover the application namespace.

Terraform creates one VPC, public/private subnets in one availability zone, a gateway with an Elastic IP, and independently managed application instances. Native systemd services avoid container networking and let Caddy use the EC2 role directly. Storage is encrypted; private applications have no internet route. There is no high availability.

Defaults target one owner: a `t3.micro` gateway and one `t3.nano` demo application, roughly $18–19/month before domain and usage charges. Each application's size is configurable.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and [OPERATIONS.md](OPERATIONS.md) for setup, recovery, and acceptance checks.

On x86-64 Linux with Nix installed, enter the deployment shell from the repository root.

```sh
./startdev
```

The shell supplies Rust, Python 3, AWS CLI v2, the Session Manager plugin, and GitHub CLI (`gh`) from the nixpkgs revision pinned in `flake.lock`. It installs the prebuilt Terraform release pinned by version and checksum in `flake.nix`. `startdev` loads the two flake files from a temporary directory so Nix can use them without opening the SHA-256 Git checkout.

Install the Straylight CLI with `cargo install --path cli --locked` and make sure `$HOME/.cargo/bin` is on your PATH. Use a [named context](OPERATIONS.md#straylight-cli) to run `straylight bootstrap deploy`, `straylight gateway deploy`, and `straylight app check`, `upload`, or `promote` from any repo. The CLI uses the same gateway deployment path as `./deploy`.

Supply a Debian 13 amd64 AMI. [Run bootstrap and configure the scoped operator](OPERATIONS.md#bootstrap-terraform-state), then fill in `terraform/straylight/terraform.tfvars` using the example in that directory. You can [test the gateway through SSM](OPERATIONS.md#test-the-gateway-before-dns) before setting up a public Route 53 hosted zone.

```sh
./build-gateway
aws login --profile straylight-operator
export AWS_PROFILE=straylight-operator
./deploy --plan
./deploy
```

The script shows a plan, asks before applying, and installs public configuration through SSM. The gateway retrieves credentials directly from AWS Secrets Manager using its EC2 role, and loads them into protected runtime files. Deployment needs no SSH key, local secret directory, or Session Manager plugin. Secret values stay out of Terraform state and deployment commands.

When you [enable the domain](OPERATIONS.md#enable-the-domain), initialize the gateway secret once in a trusted environment such as AWS CloudShell, then rerun `./deploy`. Device import and MFA enrollment are manual. Hybrid post-quantum key exchange is enforced; actual device compatibility must pass the acceptance checks before use. No infrastructure has been deployed or device compatibility verified.

`./build-gateway` uses the build flake in `gateway/nix/` to build Caddy with its Route 53 module for Debian amd64. Keep a secure backup of the bootstrap stack's local state.
