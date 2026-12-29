# Application secrets for Straylight

Status — proposed implementation. The first consumer is Accounts Dash using Plaid Sandbox.

## Goal

Let a private container host retrieve its own AWS Secrets Manager secret through the existing Squid CONNECT proxy. Deliver credentials when creating a container. Reuse the five-minute systemd release check for image and credential changes. Keep the existing S3 gateway endpoint, private subnet routes and gateway authentication policy.

The owner approved replacing the empty Accounts Dash instance once. Routine image promotions and credential updates must preserve the instance, root volume and SQLite database. Keep SSM for app hosts, new interface endpoints, NAT, automatic rotation events and a second updater service outside this change.

## Deployment contract

For opted-in apps, make `apps/<app>/deploy.json` in the existing artifact bucket the authoritative desired state. Example with illustrative values only

```json
{
  "image_digest": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "secret_version": "12345678-1234-1234-1234-123456789abc"
}
```

Use the lowercase SHA-256 of the existing compressed archive and the exact Secrets Manager VersionId. Derive the secret ARN, bucket, app name and region from trusted deployment configuration. Manifest writers cannot choose the secret ARN or supply shell arguments. Validate both fields before use. Never store secret values in S3, Terraform, user data, CLI arguments, context files, Docker labels or logs.

Keep `deploy.sha256` and the local environment file workflow for apps without managed secrets. Preserve their rendered user data byte-for-byte where possible. Check the plan for unintended replacements because `user_data_replace_on_change` is enabled.

## Implementation

### 1. Provision the secret and network path

- In `terraform/straylight/variables.tf`, add `secrets = optional(bool, false)` to application objects. Require a container app and a configured gateway proxy path. Enable it for `accounts-dash` while retaining `https_egress_hosts = ["sandbox.plaid.com"]`. Update the example and the Plaid section of `OPERATIONS.md`.
- Create one recoverable secret named `<stack>/apps/<app>` per enabled app. Terraform owns metadata only. Export the per-app ARN map through `outputs.tf` and the infrastructure context refresh in `cli/src/infra.rs` and `context.rs`. Default missing cached fields safely and require refreshed configuration for managed operations.
- In `terraform/bootstrap/application-access.tf`, extend the app role boundary to allow `secretsmanager:GetSecretValue` only for the matching principal tag `StraylightApp` and app secret ARN pattern. In the main stack, grant each enabled EC2 role read access to its exact ARN. Keep the S3 endpoint condition confined to artifact reads. Grant the deployment identity only required app-secret metadata operations. Use a trusted provisioning profile for reading and writing values, defaulting to the context bootstrap profile. Keep release-only identities away from secret values.
- In `network.tf` and `main.tf`, include secret-enabled apps in the proxy source groups even with no other HTTPS hosts. Union the exact regional hostname `secretsmanager.<region>.amazonaws.com` into their Squid destination lists. Keep CONNECT restricted to port 443, private destination denial and end-to-end TLS verification. Squid identifies the host by source IP, so the container can also reach that hostname. Enforce authorization with IAM and preserve IMDSv2 hop limit 1. Verify containers cannot obtain the host role.
- Scope `HTTPS_PROXY` to the host's Secrets Manager call and set `NO_PROXY=169.254.169.254` for instance credentials. Keep S3 downloads on the existing endpoint. Preserve the container's Plaid proxy settings. The gateway needs no app-secret read permission.

### 2. Add private entry and safe publication

- Implement `straylight app secrets set --app accounts-dash` in the Rust CLI. Reuse app-name, context and AWS account checks. Display the target account, region and app before prompting. Use hidden terminal input and a protected input stream to AWS. Suppress sensitive subprocess errors. Keep the general mechanism reusable for other apps.
- For Accounts Dash, store one JSON object with `PLAID_ENV=sandbox`, `PLAID_CLIENT_ID`, `PLAID_SECRET` and `TOKEN_ENCRYPTION_KEY`. Prompt for the client ID and Sandbox secret. Generate the key from 32 cryptographically random bytes encoded as 64 hex characters only on confirmed first initialization. Preserve it on edits. Stop on read errors, malformed existing values or missing keys in existing secrets. Never silently generate a replacement key. Accounts Dash uses it to decrypt linked-account tokens in SQLite.
- Serialize initialization and overlapping edits or use version preconditions so two writers cannot publish different initial keys or overwrite newer credentials. Obtain the new VersionId from the successful write. Skip identical writes. If no image has been promoted yet, save the secret and explain how to promote the first image.
- Share manifest publication between `secrets set` and `app promote` in `cli/src/app.rs`. Secret changes preserve the selected image. Image promotions verify the archive and preserve the selected secret version. For first publication import the existing `deploy.sha256` digest when available. Use conditional S3 writes with If-None-Match on creation and If-Match against the ETag from the same read on update. Stop on conflicts and re-read before retrying. Never blindly overwrite either field.
- Provide `straylight app secrets sync --app accounts-dash` to publish the current secret version without rewriting it. Use this after console edits or a successful secret write followed by an S3 failure. Report partial success clearly. Keep the old manifest usable until publication succeeds. Handle missing legacy pointers explicitly, including S3 access-denied responses. Ensure release-only promotion reads an existing managed manifest before considering legacy behavior. Upgrade all publishers during migration.

### 3. Extend the existing host updater

- In `app/container.sh.tftpl`, use the managed manifest only for opted-in hosts. Keep the existing timer. Compare both fields with container labels, including `com.straylight.release` and a new secret version label. When both match, preserve the current stopped-container recovery behavior and skip Secrets Manager. Docker's existing restart policy handles normal reboots with the last applied environment.
- When creating or replacing a container, fetch the pinned version with `GetSecretValue` and verify the returned version. Parse JSON without shell evaluation. Restrict environment names to the configured application schema, reject invalid values including newlines and NULs, and protect deployment-owned variables such as `HTTPS_PROXY` and `APP_ORIGIN`. Validate the Accounts Dash key and Sandbox environment before startup.
- Use a root-only temporary environment file under `/run` with mode 0600 and cleanup on every exit. Pass it via Docker `--env-file`. Docker retains the container environment in its metadata, visible to privileged host users. Document this limitation. Keep values out of tracing, journals and diagnostics.
- Stage and verify all inputs before stopping the old container. Reuse the local image for credential-only changes when available. Preserve archive checksum and tag verification, data mount, origin and proxy options. Keep the previous container until the new one passes a bounded startup check. Restore the previous container on failure, including early process exit. Make interrupted updates recoverable. On missing configuration or fetch failure, keep the running container and retry on the next timer tick. An uninitialized host must wait for a complete manifest.

## Verification

- Extend `terraform/straylight/tests/gateway.tftest.hcl` for enabled, disabled and secrets-only proxy cases, isolation between two apps, exact ARNs, unchanged private routes and no secret values in user data. Validate both stacks and run mocked Terraform tests.
- Extend `cli/tests/workflow.rs` with fake AWS calls for initialization, key preservation, legacy migration, image-only and secret-only changes, concurrent writes, failed reads, interrupted publication and sync. Check that dummy values never appear in output, argv or cached context.
- Exercise the rendered updater with fake AWS and Docker commands. Verify unchanged polls make zero secret reads, missing or invalid inputs preserve the running app, failed starts roll back, temporary files disappear and the same data mount survives updates. Run the existing Python and Rust suites.

## First rollout

1. Record the current instance, volume and promoted digest. Review and apply bootstrap IAM changes first. Stage secret metadata and permissions before host replacement if practical. Otherwise allow the new host to wait for initialization and expect a temporary outage.
2. Review the gateway plan. Only the empty Accounts Dash host is approved for replacement. Retain its old disk. Apply through the normal gateway deploy so Squid and Caddy receive the new private IP. Refresh the CLI context and use the updated CLI.
3. Have the owner run `straylight app secrets set --app accounts-dash` privately. Confirm the manifest references the existing promoted digest. Allow one timer interval plus startup time. If publication failed, run `straylight app secrets sync --app accounts-dash`.
4. Check HTTP from the gateway, then sign in over the VPN at https://accounts-dash.apps.straylightzero.net. Verify Plaid Sandbox linking and transaction sync. Confirm unrelated destinations, other apps' secrets and gateway credentials remain inaccessible.
5. Test a credential update and image promotion independently. Confirm the instance and volume IDs stay fixed, linked tokens still decrypt and unchanged polls leave the container running. Record the last working digest and version ID for rollback. Restore a known-good pair with a conditional manifest update while that version remains available. Preserve the encryption key through database restores.

## References

- [ECS startup injection and redeployment](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html)
- [AWS CLI proxy configuration on EC2](https://docs.aws.amazon.com/cli/latest/userguide/cli-configure-proxy.html)
- [Secrets Manager GetSecretValue](https://docs.aws.amazon.com/secretsmanager/latest/apireference/API_GetSecretValue.html)
