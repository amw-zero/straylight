mod app;
mod context;
mod infra;

use std::process::{Command, Output};

use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(version, about = "Manage Straylight infrastructure and app releases")]
struct Cli {
    /// Use this context instead of the active one
    #[arg(long, global = true)]
    context: Option<String>,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Select or inspect an installation
    Context {
        #[command(subcommand)]
        command: context::Action,
    },
    /// Manage the state bucket and deployment IAM
    Bootstrap {
        #[command(subcommand)]
        command: infra::Action,
    },
    /// Manage the gateway and app infrastructure
    Gateway {
        #[command(subcommand)]
        command: infra::Action,
    },
    /// Check, publish, and promote app releases
    App {
        #[command(subcommand)]
        command: app::Action,
    },
}

fn execute() -> Result<()> {
    let Cli { context, command } = Cli::parse();
    let selected = context.as_deref();
    match command {
        Commands::Context { command } => context::run(command, selected),
        Commands::Bootstrap { command } => infra::run(infra::Stack::Bootstrap, command, selected),
        Commands::Gateway { command } => infra::run(infra::Stack::Gateway, command, selected),
        Commands::App { command } => app::run(command, selected),
    }
}

fn main() {
    if let Err(error) = execute() {
        eprintln!("straylight: {error:#}");
        std::process::exit(1);
    }
}

pub(crate) fn output(command: &mut Command) -> Result<Output> {
    let program = command.get_program().to_string_lossy().into_owned();
    command
        .output()
        .with_context(|| format!("could not run {program}"))
}

pub(crate) fn checked_output(command: &mut Command) -> Result<Vec<u8>> {
    let program = command.get_program().to_string_lossy().into_owned();
    checked_result(output(command)?, &program)
}

pub(crate) fn checked_result(result: Output, operation: &str) -> Result<Vec<u8>> {
    if !result.status.success() {
        let message = String::from_utf8_lossy(&result.stderr);
        bail!("{operation} failed ({}): {}", result.status, message.trim());
    }
    Ok(result.stdout)
}

pub(crate) fn interactive(command: &mut Command) -> Result<()> {
    let program = command.get_program().to_string_lossy().into_owned();
    let status = command
        .status()
        .with_context(|| format!("could not run {program}"))?;
    if !status.success() {
        bail!("{program} failed ({status})");
    }
    Ok(())
}

pub(crate) fn aws(profile: Option<&str>, region: &str) -> Command {
    let mut command = Command::new("aws");
    command
        .args(["--region", region, "--no-cli-pager", "--no-cli-auto-prompt"])
        .env("AWS_PAGER", "")
        .env("AWS_CLI_AUTO_PROMPT", "off");
    if let Some(profile) = profile {
        command.args(["--profile", profile]);
    }
    command
}

pub(crate) fn caller_account(profile: Option<&str>, region: &str) -> Result<String> {
    let result = checked_output(aws(profile, region).args([
        "sts",
        "get-caller-identity",
        "--query",
        "Account",
        "--output",
        "text",
    ]))?;
    let account = String::from_utf8(result)?.trim().to_owned();
    context::validate_account(&account)?;
    Ok(account)
}

pub(crate) fn verify_account(profile: Option<&str>, region: &str, expected: &str) -> Result<()> {
    let actual = caller_account(profile, region)?;
    if actual != expected {
        bail!("AWS caller is in account {actual}, but the context expects {expected}");
    }
    Ok(())
}
