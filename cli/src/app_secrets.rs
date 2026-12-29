use std::{
    collections::BTreeMap,
    fs::File,
    io::{Read, Write},
    process::{Command, Stdio},
};

use anyhow::{Context, Result, bail, ensure};
use clap::Subcommand;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{Destination, ReleaseTarget, validate_app, validate_digest};
use crate::{aws, checked_output, context, output, verify_account};

#[derive(Subcommand)]
pub enum Action {
    /// Set application secrets using the configured input rules
    Set {
        #[arg(long)]
        app: String,
        /// AWS profile authorized to manage secret values
        #[arg(long)]
        profile: Option<String>,
    },
    /// Publish the current Secrets Manager version without changing its value
    Sync {
        #[arg(long)]
        app: String,
        #[arg(long)]
        profile: Option<String>,
    },
}

#[derive(Deserialize, Serialize)]
pub(super) struct Manifest {
    image_digest: String,
    pub(super) secret_version: String,
}

pub(super) struct Snapshot {
    pub(super) value: Manifest,
    etag: String,
}

fn validate_version(version: &str) -> Result<()> {
    ensure!(
        (32..=64).contains(&version.len())
            && version
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-'),
        "invalid secret version ID"
    );
    Ok(())
}

fn read_object(target: &ReleaseTarget, key: &str) -> Result<Option<(Vec<u8>, Value)>> {
    let file = tempfile::NamedTempFile::new()?;
    let result = output(target.s3("get-object", key).arg(file.path()))?;
    if !result.status.success() {
        let error = String::from_utf8_lossy(&result.stderr);
        if error.contains("(NoSuchKey)") {
            return Ok(None);
        }
        bail!(
            "could not read {key}; check bucket access and permission to distinguish missing objects"
        );
    }
    Ok(Some((
        std::fs::read(file.path())?,
        serde_json::from_slice(&result.stdout)?,
    )))
}

pub(super) fn read_manifest(target: &ReleaseTarget, app: &str) -> Result<Option<Snapshot>> {
    let Some((body, metadata)) = read_object(target, &format!("apps/{app}/deploy.json"))? else {
        return Ok(None);
    };
    let value: Manifest = serde_json::from_slice(&body).context("invalid deployment manifest")?;
    validate_digest(&value.image_digest)?;
    validate_version(&value.secret_version)?;
    let etag = metadata["ETag"]
        .as_str()
        .context("deployment manifest has no ETag")?;
    Ok(Some(Snapshot {
        value,
        etag: etag.to_owned(),
    }))
}

pub(super) fn publish(
    target: &ReleaseTarget,
    app: &str,
    current: Option<&Snapshot>,
    digest: &str,
    version: &str,
) -> Result<()> {
    validate_digest(digest)?;
    validate_version(version)?;
    if current
        .is_some_and(|old| old.value.image_digest == digest && old.value.secret_version == version)
    {
        return Ok(());
    }
    let mut body = tempfile::NamedTempFile::new()?;
    serde_json::to_writer(
        &mut body,
        &Manifest {
            image_digest: digest.to_owned(),
            secret_version: version.to_owned(),
        },
    )?;
    body.flush()?;
    let mut request = target.s3("put-object", &format!("apps/{app}/deploy.json"));
    match current {
        Some(old) => request.args(["--if-match", &old.etag]),
        None => request.args(["--if-none-match", "*"]),
    };
    checked_output(request.arg("--body").arg(body.path()))
        .context("could not publish deployment manifest; re-read state before retrying")?;
    Ok(())
}

fn request(profile: Option<&str>, region: &str, arn: &str, action: &str) -> Command {
    let mut command = aws(profile, region);
    command.args([
        "secretsmanager",
        action,
        "--secret-id",
        arn,
        "--output",
        "json",
    ]);
    command
}

fn describe(profile: Option<&str>, region: &str, arn: &str) -> Result<Option<String>> {
    let result = checked_output(&mut request(profile, region, arn, "describe-secret"))?;
    let metadata: Value = serde_json::from_slice(&result)?;
    ensure!(
        metadata["ARN"].as_str() == Some(arn) && metadata.get("DeletedDate").is_none(),
        "secret metadata does not match an active app secret"
    );
    let versions = match metadata.get("VersionIdsToStages") {
        Some(versions) => versions
            .as_object()
            .context("invalid secret version metadata")?,
        None => return Ok(None),
    };
    for (version, stages) in versions {
        if stages
            .as_array()
            .context("invalid secret staging labels")?
            .iter()
            .any(|stage| stage == "AWSCURRENT")
        {
            validate_version(version)?;
            return Ok(Some(version.clone()));
        }
    }
    ensure!(
        versions.is_empty(),
        "secret has existing versions without AWSCURRENT; recover the active version before continuing"
    );
    Ok(None)
}

pub(super) fn current_version(target: &ReleaseTarget, arn: &str) -> Result<String> {
    describe(target.profile.as_deref(), &target.region, arn)?
        .context("app secret is empty; initialize it with straylight app secrets set")
}

type Environment = BTreeMap<String, String>;

fn private_prompt(label: &str) -> Result<String> {
    // Turn getpass's fallback to echoed input into an error.
    let result = output(
        Command::new("python3")
            .args([
                "-W",
                "error::Warning",
                "-c",
                "import getpass, sys; sys.stdout.write(getpass.getpass(sys.argv[1]))",
                label,
            ])
            .stderr(Stdio::inherit()),
    )?;
    ensure!(
        result.status.success(),
        "private input requires an interactive terminal"
    );
    let value = String::from_utf8(result.stdout).context("invalid credential encoding")?;
    ensure!(
        !value.is_empty() && !value.contains(['\r', '\n', '\0']),
        "enter a nonempty, single-line credential"
    );
    Ok(value)
}

fn random_hex() -> Result<String> {
    let mut bytes = [0u8; 32];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

fn read_value(profile: &str, region: &str, arn: &str, version: &str) -> Result<Environment> {
    let result = output(
        request(Some(profile), region, arn, "get-secret-value").args(["--version-id", version]),
    )?;
    ensure!(
        result.status.success(),
        "could not read the existing app secret"
    );
    let response: Value = serde_json::from_slice(&result.stdout)
        .ok()
        .context("invalid secret response")?;
    ensure!(
        response["VersionId"].as_str() == Some(version),
        "secret version mismatch"
    );
    let value = response["SecretString"]
        .as_str()
        .context("expected a JSON app secret")?;
    serde_json::from_str(value)
        .ok()
        .context("invalid JSON app secret")
}

fn write_value(
    profile: &str,
    region: &str,
    arn: &str,
    previous: Option<&str>,
    values: &Environment,
) -> Result<String> {
    let version = random_hex()?;
    let stage = format!("straylight-{version}");
    let payload = serde_json::to_vec(values)?;
    let mut child = request(Some(profile), region, arn, "put-secret-value")
        .args([
            "--client-request-token",
            &version,
            "--version-stages",
            &stage,
            "--secret-string",
            "file:///dev/stdin",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let sent = child
        .stdin
        .take()
        .context("secret input pipe unavailable")?
        .write_all(&payload);
    let result = child.wait_with_output()?;
    ensure!(
        sent.is_ok() && result.status.success(),
        "could not stage the app secret"
    );
    let response: Value = serde_json::from_slice(&result.stdout)
        .ok()
        .context("invalid write response")?;
    ensure!(
        response["VersionId"].as_str() == Some(&version),
        "unexpected written secret version"
    );

    let mut activate = request(Some(profile), region, arn, "update-secret-version-stage");
    activate.args([
        "--version-stage",
        "AWSCURRENT",
        "--move-to-version-id",
        &version,
    ]);
    if let Some(previous) = previous {
        activate.args(["--remove-from-version-id", previous]);
    }
    let activation = output(&mut activate);
    // Secrets Manager can mark the first version current during PutSecretValue.
    // Reconcile ambiguous or rejected stage moves against the live version.
    let activated = activation.is_ok_and(|result| result.status.success())
        || describe(Some(profile), region, arn)
            .is_ok_and(|current| current.as_deref() == Some(version.as_str()));
    // Leave the first staged version recoverable if activation failed without an existing key.
    if activated || previous.is_some() {
        let cleanup = output(
            request(Some(profile), region, arn, "update-secret-version-stage").args([
                "--version-stage",
                &stage,
                "--remove-from-version-id",
                &version,
            ]),
        );
        if !cleanup.is_ok_and(|result| result.status.success()) {
            eprintln!("Staging label {stage} needs cleanup in Secrets Manager");
        }
    }
    ensure!(
        activated,
        "could not activate app secret version {version}; check AWSCURRENT before retrying"
    );
    Ok(version)
}

pub(super) fn run(action: Action, selected: Option<&str>) -> Result<()> {
    let (app, profile, set) = match action {
        Action::Set { app, profile } => (app, profile, true),
        Action::Sync { app, profile } => (app, profile, false),
    };
    validate_app(&app)?;
    let (_, configured) = context::required_target(selected)?;
    let arn = configured
        .outputs
        .app_secret_arns
        .get(&app)
        .context("app has no managed secret in this context; deploy and refresh the context")?;
    let profile = profile.as_deref().unwrap_or(&configured.bootstrap_profile);
    verify_account(Some(profile), &configured.region, &configured.account)?;
    let target = ReleaseTarget::resolve(
        Destination {
            bucket: None,
            region: None,
            profile: None,
        },
        selected,
    )?;
    let current = read_manifest(&target, &app)?;
    let digest = match &current {
        Some(manifest) => Some(manifest.value.image_digest.clone()),
        None => read_object(&target, &format!("apps/{app}/deploy.sha256"))?
            .map(|(body, _)| -> Result<String> {
                let digest = String::from_utf8(body)?.trim().to_owned();
                validate_digest(&digest)?;
                Ok(digest)
            })
            .transpose()?,
    };

    let region = &configured.region;
    let previous = describe(Some(profile), region, arn)?;
    let version = if set {
        let existing = previous
            .as_deref()
            .map(|version| read_value(profile, region, arn, version))
            .transpose()?;
        let inputs = configured.outputs.app_secret_inputs.get(&app).context(
            "app secret input rules are missing; apply the gateway stack and refresh the context",
        )?;
        if let Some(values) = &existing {
            ensure!(
                values.keys().all(|key| inputs.keys.contains(key)),
                "existing secret contains fields absent from the configured input rules"
            );
        }
        eprintln!(
            "Enter secret values for {app} in AWS account {} ({region})",
            configured.account
        );
        let mut values = Environment::new();
        for name in &inputs.keys {
            let value = if let Some(value) = inputs.constants.get(name) {
                value.clone()
            } else if inputs.generated.contains(name) {
                match &existing {
                    Some(values) => values
                        .get(name)
                        .filter(|value| {
                            value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
                        })
                        .with_context(|| {
                            format!("existing secret has no valid generated value for {name}")
                        })?
                        .clone(),
                    None => random_hex()?,
                }
            } else {
                private_prompt(&format!("{name}: "))?
            };
            values.insert(name.clone(), value);
        }
        if existing.as_ref() == Some(&values) {
            previous.context("existing secret has no version")?
        } else {
            write_value(profile, region, arn, previous.as_deref(), &values)?
        }
    } else {
        previous.context("app secret is empty")?
    };

    if let Some(digest) = digest {
        checked_output(&mut target.s3("head-object", &format!("apps/{app}/releases/{digest}.tar.gz")))
            .context("secret is available in Secrets Manager; verify the image archive and run app secrets sync")?;
        publish(&target, &app, current.as_ref(), &digest, &version).context(
            "secret is available in Secrets Manager; run app secrets sync to retry publication",
        )?;
        println!("Published secret version {version} for {app}");
    } else {
        println!(
            "Secret version {version} is ready for {app}; promote the first image to deploy it"
        );
    }
    Ok(())
}
