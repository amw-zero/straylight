use std::{
    env,
    fs::{self, File, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use anyhow::{Context, Result, ensure};
use clap::{Args, Subcommand, ValueEnum};
use flate2::{Compression, GzBuilder};
use serde::Deserialize;
use sha2::{Digest, Sha256};

use crate::{aws, checked_output, checked_result, context, output, verify_account};

#[path = "app_secrets.rs"]
mod secrets;

#[derive(Subcommand)]
pub enum Action {
    /// Build a linux/amd64 image from the current directory and print its tag
    Build {
        #[arg(long)]
        app: String,
        /// Override the default <app>:<short HEAD commit> tag
        #[arg(long)]
        tag: Option<String>,
        /// Local container engine
        #[arg(long, value_enum, default_value = "docker")]
        engine: Engine,
    },
    /// Check an image locally, with an optional isolated HTTP smoke test
    Check {
        #[arg(long)]
        image: String,
        /// Local container engine
        #[arg(long, value_enum, default_value = "docker")]
        engine: Engine,
        #[arg(long)]
        smoke: bool,
        #[arg(long, requires = "smoke")]
        port: Option<u16>,
        #[arg(long, default_value = "/")]
        health_path: String,
        /// Provide disposable runtime settings to the test container
        #[arg(long, requires = "smoke")]
        env_file: Option<PathBuf>,
        /// A local image that contains curl
        #[arg(long, default_value = "curlimages/curl:8.17.0")]
        probe_image: String,
    },
    /// Build and upload an image archive, then print its digest
    Upload {
        #[arg(long)]
        app: String,
        /// Upload this existing local image and skip the build
        #[arg(long)]
        image: Option<String>,
        /// Local container engine
        #[arg(long, value_enum, default_value = "docker")]
        engine: Engine,
        #[command(flatten)]
        destination: Destination,
    },
    /// Manage Secrets Manager values and their deployed versions
    Secrets {
        #[command(subcommand)]
        command: secrets::Action,
    },
    /// Select a previously uploaded digest for the app to run
    Promote {
        #[arg(long)]
        app: String,
        #[arg(long)]
        digest: String,
        #[command(flatten)]
        destination: Destination,
    },
}

#[derive(Clone, Copy, ValueEnum)]
pub enum Engine {
    Docker,
    Podman,
}

impl Engine {
    fn program(self) -> &'static str {
        match self {
            Self::Docker => "docker",
            Self::Podman => "podman",
        }
    }

    fn command(self) -> Command {
        Command::new(self.program())
    }
}

#[derive(Args)]
pub struct Destination {
    /// Override the release bucket from the context
    #[arg(long)]
    bucket: Option<String>,
    #[arg(long)]
    region: Option<String>,
    /// AWS profile for release operations
    #[arg(long)]
    profile: Option<String>,
}

struct ReleaseTarget {
    bucket: String,
    region: String,
    profile: Option<String>,
    account: Option<String>,
}

impl ReleaseTarget {
    fn resolve(options: Destination, selected: Option<&str>) -> Result<Self> {
        let configured = context::target(selected)?.map(|(_, target)| target);
        let bucket = options
            .bucket
            .or_else(|| configured.as_ref()?.artifact_bucket().map(str::to_owned))
            .context("no app artifact bucket; refresh the context or pass --bucket")?;
        let region = options
            .region
            .or_else(|| configured.as_ref().map(|target| target.region.clone()))
            .or_else(|| env::var("AWS_REGION").ok())
            .or_else(|| env::var("AWS_DEFAULT_REGION").ok())
            .unwrap_or_else(|| "us-east-1".to_owned());
        context::validate_bucket(&bucket)?;
        context::validate_region(&region)?;
        let profile = options
            .profile
            .or_else(|| configured.as_ref()?.release_profile.clone());
        let account = configured.map(|target| target.account);
        if let Some(account) = &account {
            verify_account(profile.as_deref(), &region, account)?;
        }
        Ok(Self {
            bucket,
            region,
            profile,
            account,
        })
    }

    fn s3(&self, action: &str, key: &str) -> Command {
        let mut command = aws(self.profile.as_deref(), &self.region);
        command.args([
            "s3api",
            action,
            "--bucket",
            &self.bucket,
            "--key",
            key,
            "--output",
            "json",
        ]);
        if let Some(account) = &self.account {
            command.args(["--expected-bucket-owner", account]);
        }
        command
    }
}

fn validate_app(app: &str) -> Result<()> {
    ensure!(
        !app.is_empty()
            && app.len() <= 63
            && app != "auth"
            && app.as_bytes()[0].is_ascii_lowercase()
            && app
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-'),
        "app name must be a lowercase DNS label other than auth"
    );
    Ok(())
}

fn validate_digest(digest: &str) -> Result<()> {
    ensure!(
        digest.len() == 64
            && digest
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)),
        "digest must be a lowercase SHA-256 checksum"
    );
    Ok(())
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Image {
    id: String,
    os: String,
    architecture: String,
    repo_tags: Option<Vec<String>>,
    config: ImageConfig,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct ImageConfig {
    entrypoint: Option<Vec<String>>,
    cmd: Option<Vec<String>>,
}

fn inspect_image(engine: Engine, image: &str) -> Result<Image> {
    let result = checked_output(engine.command().args([
        "image",
        "inspect",
        "--format",
        "{{json .}}",
        "--",
        image,
    ]))?;
    serde_json::from_slice(&result)
        .with_context(|| format!("invalid {} image metadata", engine.program()))
}

fn compatible_image(engine: Engine, image: &str) -> Result<Image> {
    let result = inspect_image(engine, image)?;
    ensure!(
        result.os == "linux" && result.architecture == "amd64",
        "expected a linux/amd64 image, got {}/{}",
        result.os,
        result.architecture
    );
    ensure!(
        [&result.config.entrypoint, &result.config.cmd]
            .iter()
            .any(|command| command
                .as_ref()
                .is_some_and(|parts| !parts.is_empty() && !parts[0].is_empty())),
        "image has no startup command"
    );
    Ok(result)
}

fn build_image(engine: Engine, app: &str, tag: Option<String>) -> Result<String> {
    let tag = match tag {
        Some(tag) => tag,
        None => {
            let commit = checked_output(Command::new("git").args(["rev-parse", "--short", "HEAD"]))
                .context("could not determine the build tag from Git HEAD; use app build --tag for a custom tag")?;
            format!("{app}:{}", std::str::from_utf8(&commit)?.trim())
        }
    };
    let status = engine
        .command()
        .args(["build", "--platform", "linux/amd64", "--tag", &tag, "."])
        .stdout(Stdio::from(io::stderr()))
        .status()
        .with_context(|| format!("could not start {} build for {tag}", engine.program()))?;
    ensure!(
        status.success(),
        "{} build for {tag} failed ({status})",
        engine.program()
    );
    Ok(tag)
}

struct SmokeResources {
    engine: Engine,
    network: String,
    container: Option<String>,
}

impl Drop for SmokeResources {
    fn drop(&mut self) {
        if let Some(container) = &self.container {
            let _ = self.engine.command().args(["rm", "-f", container]).output();
        }
        let _ = self
            .engine
            .command()
            .args(["network", "rm", &self.network])
            .output();
    }
}

fn smoke(
    engine: Engine,
    image_id: &str,
    port: u16,
    health_path: &str,
    settings: Option<&Path>,
    probe_image: &str,
) -> Result<()> {
    ensure!(port > 0, "smoke test port must be between 1 and 65535");
    ensure!(
        health_path.starts_with('/') && !health_path.chars().any(char::is_control),
        "health path must start with / and contain no control characters"
    );
    inspect_image(engine, probe_image).with_context(|| {
        format!("make the curl probe image {probe_image} available locally first")
    })?;
    let token = tempfile::Builder::new()
        .prefix("straylight-smoke-")
        .tempdir()?;
    let network = token
        .path()
        .file_name()
        .and_then(|name| name.to_str())
        .context("could not name smoke test network")?
        .to_owned();
    checked_output(
        engine
            .command()
            .args(["network", "create", "--internal", &network]),
    )?;
    let mut resources = SmokeResources {
        engine,
        network,
        container: None,
    };

    let name = format!("{}-app", resources.network);
    let mut start = engine.command();
    start.args([
        "run",
        "--detach",
        "--pull=never",
        "--name",
        &name,
        "--network",
        &resources.network,
        "--network-alias",
        "app",
    ]);
    if let Some(settings) = settings {
        start.arg("--env-file").arg(settings);
    }
    resources.container = Some(name);
    checked_output(start.args(["--", image_id]))?;

    let url = format!("http://app:{port}{health_path}");
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let result = output(engine.command().args([
            "run",
            "--rm",
            "--pull=never",
            "--network",
            &resources.network,
            "--entrypoint",
            "curl",
            "--",
            probe_image,
            "--fail",
            "--silent",
            "--show-error",
            "--output",
            "/dev/null",
            "--max-time",
            "2",
            &url,
        ]))?;
        if result.status.success() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            checked_result(result, "isolated HTTP smoke test")?;
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn sha256(path: &Path) -> Result<String> {
    let mut digest = Sha256::new();
    io::copy(&mut File::open(path)?, &mut digest)?;
    Ok(format!("{:x}", digest.finalize()))
}

fn export_image(engine: Engine, tag: &str, archive: &File) -> Result<()> {
    let mut command = engine.command();
    command.args(["image", "save"]);
    if matches!(engine, Engine::Podman) {
        command.args(["--quiet", "--format", "docker-archive"]);
    }
    let mut child = command
        .args(["--", tag])
        .stdout(Stdio::piped())
        .spawn()
        .with_context(|| format!("starting {} image save", engine.program()))?;
    let mut gzip = GzBuilder::new()
        .mtime(0)
        .write(archive, Compression::default());
    let mut stdout = child
        .stdout
        .take()
        .context("image export pipe is unavailable")?;
    let compressed = io::copy(&mut stdout, &mut gzip).and_then(|_| gzip.finish());
    if compressed.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    compressed.context("compressing image archive")?;
    ensure!(
        status.success(),
        "{} image save failed ({status})",
        engine.program()
    );
    Ok(())
}

fn previous_release(engine: Engine, tag: &str) -> Result<Option<String>> {
    if matches!(engine, Engine::Podman) {
        let result = output(engine.command().args(["image", "exists", "--", tag]))?;
        if result.status.code() == Some(1) {
            return Ok(None);
        }
        checked_result(result, "podman image exists")?;
    }
    match inspect_image(engine, tag) {
        Ok(previous) => Ok(Some(previous.id)),
        Err(error)
            if matches!(engine, Engine::Docker)
                && format!("{error:#}").contains("No such image") =>
        {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}

fn build_archive(engine: Engine, app: &str, image: &Image, archive: &File) -> Result<()> {
    let directory = context::directory()?;
    fs::create_dir_all(&directory)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(directory.join(format!("image-{app}.lock")))?;
    fs2::FileExt::lock_exclusive(&lock)?;

    let tag = match engine {
        Engine::Docker => format!("straylight/{app}:release"),
        Engine::Podman => format!("docker.io/straylight/{app}:release"),
    };
    let previous = previous_release(engine, &tag)?;
    if previous.as_deref() == Some(&image.id) {
        return export_image(engine, &tag, archive);
    }
    ensure!(
        image
            .repo_tags
            .as_ref()
            .is_some_and(|tags| !tags.is_empty()),
        "tag the local image before uploading so its source tag can be preserved"
    );
    checked_output(
        engine
            .command()
            .args(["image", "tag", "--", &image.id, &tag]),
    )?;
    let exported = export_image(engine, &tag, archive);
    if let Some(previous) = previous {
        checked_output(
            engine
                .command()
                .args(["image", "tag", "--", &previous, &tag]),
        )
        .context("restoring the previous local release tag")?;
    } else {
        let mut cleanup = engine.command();
        match engine {
            Engine::Docker => cleanup.args(["image", "rm", "--", &tag]),
            Engine::Podman => cleanup.args(["image", "untag", "--", &image.id, &tag]),
        };
        checked_output(&mut cleanup).context("removing the temporary local release tag")?;
    }
    exported
}

fn precondition_failed(result: &std::process::Output) -> bool {
    !result.status.success()
        && String::from_utf8_lossy(&result.stderr).contains("PreconditionFailed")
}

fn upload(engine: Engine, app: &str, image: &str, target: &ReleaseTarget) -> Result<()> {
    let image = compatible_image(engine, image)?;
    let archive = tempfile::NamedTempFile::new()?;
    build_archive(engine, app, &image, archive.as_file())?;
    ensure!(
        archive.as_file().metadata()?.len() <= 5_000_000_000,
        "compressed archive is too large for a single conditional S3 upload"
    );
    let digest = sha256(archive.path())?;
    let key = format!("apps/{app}/releases/{digest}.tar.gz");
    let sent = output(
        target
            .s3("put-object", &key)
            .args(["--if-none-match", "*", "--body"])
            .arg(archive.path()),
    )?;
    if precondition_failed(&sent) {
        let existing = tempfile::NamedTempFile::new()?;
        checked_output(target.s3("get-object", &key).arg(existing.path()))?;
        ensure!(
            sha256(existing.path())? == digest,
            "existing archive does not match its digest"
        );
    } else {
        checked_result(sent, "uploading the release archive")?;
    }
    println!("{digest}");
    Ok(())
}

fn promote(app: &str, digest: &str, target: &ReleaseTarget, secret: Option<&str>) -> Result<()> {
    let archive = format!("apps/{app}/releases/{digest}.tar.gz");
    checked_output(&mut target.s3("head-object", &archive))
        .context("could not verify that the release archive is accessible")?;
    let current = secrets::read_manifest(target, app)?;
    if current.is_some() || secret.is_some() {
        let version = match &current {
            Some(manifest) => manifest.value.secret_version.clone(),
            None => secrets::current_version(target, secret.context("missing app secret ARN")?)?,
        };
        secrets::publish(target, app, current.as_ref(), digest, &version)?;
        println!("Selected {digest} for {app} with secret version {version}");
        return Ok(());
    }
    let mut pointer = tempfile::NamedTempFile::new()?;
    writeln!(pointer, "{digest}")?;
    pointer.flush()?;
    let key = format!("apps/{app}/deploy.sha256");
    let created = output(
        target
            .s3("put-object", &key)
            .args(["--if-none-match", "*", "--body"])
            .arg(pointer.path()),
    )?;
    if precondition_failed(&created) {
        let current = checked_output(&mut target.s3("head-object", &key))?;
        let info: serde_json::Value = serde_json::from_slice(&current)?;
        let etag = info["ETag"]
            .as_str()
            .context("release pointer has no ETag")?;
        checked_output(
            target
                .s3("put-object", &key)
                .args(["--if-match", etag, "--body"])
                .arg(pointer.path()),
        )
        .context("could not update the release pointer; check for a concurrent promotion")?;
    } else {
        checked_result(created, "creating the release pointer")?;
    }
    println!(
        "Selected {digest} for {app} in {}; the app host picks it up on its next check",
        target.bucket
    );
    Ok(())
}

pub fn run(action: Action, selected: Option<&str>) -> Result<()> {
    match action {
        Action::Secrets { command } => secrets::run(command, selected)?,
        Action::Build { app, tag, engine } => {
            validate_app(&app)?;
            println!("{}", build_image(engine, &app, tag)?);
        }
        Action::Check {
            image,
            engine,
            smoke: run_smoke,
            port,
            health_path,
            env_file,
            probe_image,
        } => {
            let image = compatible_image(engine, &image)?;
            if run_smoke {
                smoke(
                    engine,
                    &image.id,
                    port.context("--smoke requires --port")?,
                    &health_path,
                    env_file.as_deref(),
                    &probe_image,
                )?;
                println!("Isolated HTTP smoke test passed");
            } else {
                println!("Image metadata passed (linux/amd64 with a startup command)");
            }
        }
        Action::Upload {
            app,
            image,
            engine,
            destination,
        } => {
            validate_app(&app)?;
            let target = ReleaseTarget::resolve(destination, selected)?;
            let image = match image {
                Some(image) => image,
                None => build_image(engine, &app, None)?,
            };
            upload(engine, &app, &image, &target)?;
        }
        Action::Promote {
            app,
            digest,
            destination,
        } => {
            validate_app(&app)?;
            validate_digest(&digest)?;
            let configured = context::target(selected)?;
            let secret = configured
                .as_ref()
                .and_then(|(_, target)| target.outputs.app_secret_arns.get(&app));
            promote(
                &app,
                &digest,
                &ReleaseTarget::resolve(destination, selected)?,
                secret.map(String::as_str),
            )?;
        }
    }
    Ok(())
}
