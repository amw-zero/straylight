use std::{
    collections::BTreeMap,
    fs,
    io::{self, Write},
    path::Path,
    process::Command,
};

use anyhow::{Context, Result, bail, ensure};
use clap::Subcommand;
use serde::Deserialize;
use serde_json::Value;

use crate::{
    checked_output,
    context::{self, Outputs, Target},
    interactive, verify_account,
};

#[derive(Subcommand)]
pub enum Action {
    /// Plan or apply the stack
    Deploy {
        /// Show the changes without applying
        #[arg(long)]
        plan: bool,
    },
}

#[derive(Clone, Copy)]
pub enum Stack {
    Bootstrap,
    Gateway,
}

fn credentials(command: &mut Command, target: &Target, profile: &str) {
    command
        .env("AWS_PROFILE", profile)
        .env("AWS_REGION", &target.region)
        .env("AWS_DEFAULT_REGION", &target.region)
        .env("TF_WORKSPACE", "default");
}

fn terraform(dir: &Path, target: &Target, profile: &str) -> Command {
    let mut command = Command::new("terraform");
    command.current_dir(dir);
    credentials(&mut command, target, profile);
    command
}

#[derive(Deserialize)]
struct TerraformOutput {
    value: Value,
}

type TerraformOutputs = BTreeMap<String, TerraformOutput>;

fn read_outputs(dir: &Path, target: &Target, profile: &str) -> Result<TerraformOutputs> {
    let output = checked_output(terraform(dir, target, profile).args(["output", "-json"]))?;
    serde_json::from_slice(&output).context("invalid Terraform output")
}

fn string_output<'a>(outputs: &'a TerraformOutputs, name: &str) -> Result<&'a str> {
    outputs
        .get(name)
        .and_then(|output| output.value.as_str())
        .with_context(|| format!("Terraform state has no {name} output"))
}

#[derive(Debug, PartialEq, Eq)]
struct Backend {
    bucket: String,
    region: String,
}

fn parse_backend(text: &str) -> Result<Backend> {
    let mut fields = BTreeMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') || line.starts_with("//") {
            continue;
        }
        let (key, value) = line
            .split_once('=')
            .context("expected a backend assignment")?;
        let key = key.trim();
        ensure!(
            matches!(key, "bucket" | "region"),
            "unexpected backend setting {key}"
        );
        let value: String =
            serde_json::from_str(value.trim()).context("invalid backend setting")?;
        ensure!(
            fields.insert(key, value).is_none(),
            "duplicate backend setting {key}"
        );
    }
    let bucket = fields
        .remove("bucket")
        .context("backend bucket is missing")?;
    let region = fields
        .remove("region")
        .context("backend region is missing")?;
    context::validate_bucket(&bucket)?;
    context::validate_region(&region)?;
    Ok(Backend { bucket, region })
}

fn checked_boundary(arn: &str, target: &Target, policy: &str) -> Result<String> {
    ensure!(
        arn == format!("arn:aws:iam::{}:policy/{policy}", target.account),
        "bootstrap output {policy} does not belong to context account {}",
        target.account
    );
    Ok(arn.to_owned())
}

fn bootstrap_outputs(root: &Path, target: &Target, outputs: &mut Outputs) -> Result<Backend> {
    let result = read_outputs(
        &root.join("terraform/bootstrap"),
        target,
        &target.bootstrap_profile,
    )?;
    let backend = parse_backend(string_output(&result, "backend_config")?)?;
    ensure!(
        backend.region == target.region,
        "bootstrap state is in {}, but the context expects {}",
        backend.region,
        target.region
    );
    outputs.gateway_boundary = Some(checked_boundary(
        string_output(&result, "gateway_permissions_boundary_arn")?,
        target,
        "straylight-gateway-boundary",
    )?);
    outputs.app_pull_boundary = result
        .get("app_pull_permissions_boundary_arn")
        .map(|_| {
            checked_boundary(
                string_output(&result, "app_pull_permissions_boundary_arn")?,
                target,
                "straylight-app-pull-boundary",
            )
        })
        .transpose()?;
    outputs.state_bucket = Some(backend.bucket.clone());
    Ok(backend)
}

fn ensure_backend(dir: &Path, expected: &Backend) -> Result<()> {
    let path = dir.join("backend.s3.tfbackend");
    match fs::read_to_string(&path) {
        Ok(contents) => {
            ensure!(
                parse_backend(&contents)? == *expected,
                "{} points to a different backend; verify the installation before changing it",
                path.display()
            );
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let mut file = tempfile::NamedTempFile::new_in(dir)?;
            writeln!(
                file,
                "bucket = \"{}\"\nregion = \"{}\"",
                expected.bucket, expected.region
            )?;
            file.persist_noclobber(&path)
                .with_context(|| format!("writing {}", path.display()))?;
        }
        Err(error) => return Err(error).with_context(|| format!("reading {}", path.display())),
    }
    Ok(())
}

fn gateway_outputs(dir: &Path, target: &Target, outputs: &mut Outputs) -> Result<()> {
    let result = read_outputs(dir, target, &target.deploy_profile)?;
    if result.is_empty() {
        return Ok(());
    }
    if let Some(deployment) = result.get("deployment") {
        ensure!(
            deployment.value["region"].as_str() == Some(&target.region),
            "gateway state region does not match the context"
        );
    }
    if let Some(network) = result.get("app_network") {
        ensure!(
            network.value["account_id"].as_str() == Some(&target.account),
            "gateway state account does not match the context"
        );
        outputs.vpc_id = network.value["vpc_id"].as_str().map(str::to_owned);
        outputs.private_subnet_id = network.value["private_subnet_id"]
            .as_str()
            .map(str::to_owned);
        outputs.gateway_security_group_id = network.value["gateway_security_group_id"]
            .as_str()
            .map(str::to_owned);
        outputs.app_domain = network.value["app_domain"].as_str().map(str::to_owned);
    } else if let Some(url) = result
        .get("deployment")
        .and_then(|output| output.value["auth_url"].as_str())
    {
        outputs.app_domain = url.strip_prefix("https://auth.").map(str::to_owned);
    }
    if let Some(secrets) = result.get("app_secret_arns") {
        outputs.app_secret_arns = serde_json::from_value(secrets.value.clone())
            .context("invalid app secret ARN map in Terraform output")?;
    }
    if let Some(inputs) = result.get("app_secret_inputs") {
        outputs.app_secret_inputs = serde_json::from_value(inputs.value.clone())
            .context("invalid app secret inputs in Terraform output")?;
    }
    if result.contains_key("app_artifact_bucket") {
        let bucket = string_output(&result, "app_artifact_bucket")?;
        context::validate_bucket(bucket)?;
        outputs.app_artifact_bucket = Some(bucket.to_owned());
    }
    Ok(())
}

pub fn refresh(name: &str, target: &Target) -> Result<()> {
    let root = target.infrastructure()?;
    let mut outputs = Outputs::default();
    let backend = bootstrap_outputs(root, target, &mut outputs)?;
    let gateway = root.join("terraform/straylight");
    let configured = gateway.join("backend.s3.tfbackend").try_exists()?;
    if configured {
        verify_account(
            Some(&target.deploy_profile),
            &target.region,
            &target.account,
        )?;
        ensure_backend(&gateway, &backend)?;
        gateway_outputs(&gateway, target, &mut outputs)?;
    }
    context::save_outputs(name, outputs)?;
    if configured {
        println!("Refreshed Terraform outputs for {name}");
    } else {
        println!(
            "Refreshed bootstrap outputs for {name}; the gateway backend is not configured yet"
        );
    }
    Ok(())
}

fn deploy_bootstrap(name: &str, target: &Target, plan_only: bool) -> Result<()> {
    let root = target.infrastructure()?;
    let dir = root.join("terraform/bootstrap");
    let profile = &target.bootstrap_profile;
    verify_account(Some(profile), &target.region, &target.account)?;
    let mut outputs = target.outputs.clone();
    if dir.join("terraform.tfstate").try_exists()? {
        let backend = bootstrap_outputs(root, target, &mut outputs)?;
        let gateway = root.join("terraform/straylight");
        if gateway.join("backend.s3.tfbackend").try_exists()? {
            ensure_backend(&gateway, &backend)?;
        }
    }
    interactive(terraform(&dir, target, profile).args(["init", "-input=false"]))?;
    let temporary = tempfile::tempdir()?;
    let saved_plan = temporary.path().join("bootstrap.tfplan");
    interactive(
        terraform(&dir, target, profile)
            .args([
                "plan",
                "-input=false",
                &format!("-var=aws_region={}", target.region),
                "-out",
            ])
            .arg(&saved_plan),
    )?;
    if plan_only {
        return Ok(());
    }
    print!("Type deploy to apply this bootstrap plan: ");
    io::stdout().flush()?;
    let mut answer = String::new();
    io::stdin().read_line(&mut answer)?;
    if answer.trim() != "deploy" {
        println!("Bootstrap deployment cancelled.");
        return Ok(());
    }
    interactive(
        terraform(&dir, target, profile)
            .args(["apply", "-input=false"])
            .arg(saved_plan),
    )?;
    let backend = bootstrap_outputs(root, target, &mut outputs)?;
    ensure_backend(&root.join("terraform/straylight"), &backend)?;
    context::save_outputs(name, outputs)?;
    println!("Saved bootstrap outputs for {name}");
    Ok(())
}

fn deploy_gateway(name: &str, target: &Target, plan_only: bool) -> Result<()> {
    let root = target.infrastructure()?;
    verify_account(
        Some(&target.deploy_profile),
        &target.region,
        &target.account,
    )?;
    let mut outputs = target.outputs.clone();
    let backend = bootstrap_outputs(root, target, &mut outputs)?;
    let dir = root.join("terraform/straylight");
    ensure_backend(&dir, &backend)?;

    let mut deploy = Command::new(root.join("deploy"));
    deploy.current_dir(root);
    credentials(&mut deploy, target, &target.deploy_profile);
    for (key, value) in [
        ("aws_region", Some(backend.region.as_str())),
        ("gateway_artifact_bucket", Some(backend.bucket.as_str())),
        (
            "gateway_permissions_boundary_arn",
            outputs.gateway_boundary.as_deref(),
        ),
        (
            "app_pull_permissions_boundary_arn",
            outputs.app_pull_boundary.as_deref(),
        ),
    ] {
        if let Some(value) = value {
            deploy.args(["--terraform-var", &format!("{key}={value}")]);
        }
    }
    if plan_only {
        deploy.arg("--plan");
    }
    interactive(&mut deploy)?;
    if !plan_only {
        gateway_outputs(&dir, target, &mut outputs)?;
        context::save_outputs(name, outputs)?;
    }
    Ok(())
}

pub fn run(stack: Stack, Action::Deploy { plan }: Action, selected: Option<&str>) -> Result<()> {
    let (name, target) = context::required_target(selected)?;
    if target.infra_dir.is_none() {
        bail!("context {name} has no infrastructure checkout");
    }
    println!(
        "Context {name} · AWS account {} · {}",
        target.account, target.region
    );
    match stack {
        Stack::Bootstrap => deploy_bootstrap(&name, &target, plan),
        Stack::Gateway => deploy_gateway(&name, &target, plan),
    }
}
