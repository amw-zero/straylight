use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    fs::{self, File, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
};

use anyhow::{Context, Result, bail, ensure};
use clap::Subcommand;
use serde::{Deserialize, Serialize};

use crate::{caller_account, infra};

#[derive(Debug, Subcommand)]
pub enum Action {
    /// Register an existing or planned installation
    Add {
        name: String,
        #[arg(long)]
        infra_dir: Option<PathBuf>,
        #[arg(long, default_value = "us-east-1")]
        region: String,
        #[arg(long)]
        account: Option<String>,
        /// Artifact bucket for a release-only context
        #[arg(long)]
        bucket: Option<String>,
        #[arg(long, default_value = "admin")]
        bootstrap_profile: String,
        #[arg(long, default_value = "straylight-operator")]
        deploy_profile: String,
        #[arg(long)]
        release_profile: Option<String>,
    },
    /// List configured contexts
    List,
    /// Select the default context
    Use { name: String },
    /// Show the target and cached Terraform outputs
    Show,
    /// Read outputs from an already deployed installation
    Refresh,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Target {
    pub account: String,
    pub region: String,
    pub infra_dir: Option<PathBuf>,
    pub bootstrap_profile: String,
    pub deploy_profile: String,
    pub release_profile: Option<String>,
    pub bucket: Option<String>,
    #[serde(default)]
    pub outputs: Outputs,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Outputs {
    pub state_bucket: Option<String>,
    pub gateway_boundary: Option<String>,
    pub app_pull_boundary: Option<String>,
    pub app_artifact_bucket: Option<String>,
    pub vpc_id: Option<String>,
    pub private_subnet_id: Option<String>,
    pub gateway_security_group_id: Option<String>,
    pub app_domain: Option<String>,
    #[serde(default)]
    pub app_secret_arns: BTreeMap<String, String>,
    #[serde(default)]
    pub app_secret_inputs: BTreeMap<String, SecretInputs>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SecretInputs {
    pub keys: BTreeSet<String>,
    pub constants: BTreeMap<String, String>,
    pub generated: BTreeSet<String>,
}

impl Target {
    pub fn infrastructure(&self) -> Result<&Path> {
        self.infra_dir
            .as_deref()
            .context("this is a release-only context")
    }

    pub fn artifact_bucket(&self) -> Option<&str> {
        self.bucket
            .as_deref()
            .or(self.outputs.app_artifact_bucket.as_deref())
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Config {
    active: Option<String>,
    contexts: BTreeMap<String, Target>,
}

pub fn directory() -> Result<PathBuf> {
    let base = env::var_os("XDG_CONFIG_HOME")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::var_os("HOME").map(|home| PathBuf::from(home).join(".config")))
        .context("set XDG_CONFIG_HOME or HOME to use Straylight contexts")?;
    Ok(base.join("straylight"))
}

fn load(path: &Path) -> Result<Config> {
    match File::open(path) {
        Ok(file) => {
            serde_json::from_reader(file).with_context(|| format!("reading {}", path.display()))
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Config::default()),
        Err(error) => Err(error).with_context(|| format!("opening {}", path.display())),
    }
}

fn edit<T>(change: impl FnOnce(&mut Config) -> Result<T>) -> Result<T> {
    let dir = directory()?;
    fs::create_dir_all(&dir)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("contexts.lock"))?;
    fs2::FileExt::lock_exclusive(&lock)?;

    let path = dir.join("contexts.json");
    let mut config = load(&path)?;
    let result = change(&mut config)?;
    let mut temporary = tempfile::NamedTempFile::new_in(&dir)?;
    serde_json::to_writer_pretty(&mut temporary, &config)?;
    writeln!(temporary)?;
    temporary.as_file().sync_all()?;
    temporary.persist(path)?;
    Ok(result)
}

pub fn target(selected: Option<&str>) -> Result<Option<(String, Target)>> {
    let config = load(&directory()?.join("contexts.json"))?;
    let Some(name) = selected.or(config.active.as_deref()) else {
        return Ok(None);
    };
    let target = config
        .contexts
        .get(name)
        .with_context(|| format!("unknown context {name}"))?;
    Ok(Some((name.to_owned(), target.clone())))
}

pub fn required_target(selected: Option<&str>) -> Result<(String, Target)> {
    target(selected)?.context("no active context; use straylight context add")
}

pub fn save_outputs(name: &str, outputs: Outputs) -> Result<()> {
    edit(|config| {
        config
            .contexts
            .get_mut(name)
            .context("context disappeared")?
            .outputs = outputs;
        Ok(())
    })
}

pub fn validate_account(account: &str) -> Result<()> {
    ensure!(
        account.len() == 12 && account.bytes().all(|byte| byte.is_ascii_digit()),
        "AWS account must be a 12-digit account ID"
    );
    Ok(())
}

pub fn validate_region(region: &str) -> Result<()> {
    ensure!(
        !region.is_empty()
            && region
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-'),
        "invalid AWS region"
    );
    Ok(())
}

pub fn validate_bucket(bucket: &str) -> Result<()> {
    ensure!(
        (3..=63).contains(&bucket.len())
            && bucket.bytes().all(|byte| byte.is_ascii_lowercase()
                || byte.is_ascii_digit()
                || byte == b'-'
                || byte == b'.'),
        "invalid app artifact bucket name"
    );
    Ok(())
}

pub fn run(action: Action, selected: Option<&str>) -> Result<()> {
    match action {
        Action::Add {
            name,
            infra_dir,
            region,
            account,
            bucket,
            bootstrap_profile,
            deploy_profile,
            release_profile,
        } => {
            ensure!(
                !name.is_empty()
                    && name
                        .bytes()
                        .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'),
                "context name must contain only letters, digits, hyphens, or underscores"
            );
            validate_region(&region)?;
            let infra_dir = infra_dir.map(fs::canonicalize).transpose()?;
            if let Some(dir) = &infra_dir {
                ensure!(
                    dir.join("deploy").is_file()
                        && dir.join("terraform/bootstrap/main.tf").is_file()
                        && dir.join("terraform/straylight/versions.tf").is_file(),
                    "{} is not a Straylight infrastructure checkout",
                    dir.display()
                );
                ensure!(
                    bucket.is_none(),
                    "use context refresh to discover the infrastructure's artifact bucket"
                );
            } else {
                validate_bucket(
                    bucket
                        .as_deref()
                        .context("provide --bucket for a release-only context")?,
                )?;
            }
            let account = match account {
                Some(account) => account,
                None if infra_dir.is_some() => caller_account(Some(&bootstrap_profile), &region)?,
                None => bail!("provide --account for a release-only context"),
            };
            validate_account(&account)?;
            let release_profile =
                release_profile.or_else(|| infra_dir.as_ref().map(|_| deploy_profile.clone()));
            edit(|config| {
                ensure!(
                    !config.contexts.contains_key(&name),
                    "context {name} already exists"
                );
                if let Some(dir) = &infra_dir {
                    ensure!(
                        !config
                            .contexts
                            .values()
                            .any(|target| target.infra_dir.as_ref() == Some(dir)),
                        "this checkout is already assigned to a context; use a separate checkout for each installation"
                    );
                }
                config.contexts.insert(
                    name.clone(),
                    Target {
                        account,
                        region,
                        infra_dir,
                        bootstrap_profile,
                        deploy_profile,
                        release_profile,
                        bucket,
                        outputs: Outputs::default(),
                    },
                );
                if config.active.is_none() {
                    config.active = Some(name.clone());
                }
                Ok(())
            })?;
            println!("Added context {name}");
        }
        Action::List => {
            let config = load(&directory()?.join("contexts.json"))?;
            for (name, target) in config.contexts {
                let active = if config.active.as_ref() == Some(&name) {
                    "*"
                } else {
                    " "
                };
                println!("{active} {name}\t{}\t{}", target.account, target.region);
            }
        }
        Action::Use { name } => {
            edit(|config| {
                ensure!(
                    config.contexts.contains_key(&name),
                    "unknown context {name}"
                );
                config.active = Some(name.clone());
                Ok(())
            })?;
            println!("Active context is {name}");
        }
        Action::Show => {
            let (name, target) = required_target(selected)?;
            println!("Context {name}");
            println!("{}", serde_json::to_string_pretty(&target)?);
        }
        Action::Refresh => {
            let (name, target) = required_target(selected)?;
            infra::refresh(&name, &target)?;
        }
    }
    Ok(())
}
