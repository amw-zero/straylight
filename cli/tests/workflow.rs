use std::{
    fs,
    io::Read,
    io::Write,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
};

use flate2::read::GzDecoder;
use sha2::{Digest, Sha256};

const ACCOUNT: &str = "123456789012";
const BUCKET: &str = "straylight-app-123456789012-us-east-1";

const TOOL: &str = r#"#!/usr/bin/env python3
from io import BytesIO
from pathlib import Path
import hashlib
import json
import os
import sys
import tarfile

name = Path(sys.argv[0]).name
args = sys.argv[1:]
work = Path(os.environ["TEST_WORK"])
with (work / "calls").open("a") as stream:
    stream.write(json.dumps([name, args]) + "\n")

if name in ("docker", "podman"):
    if args[0] == "build":
        if os.environ.get("TEST_BUILD_FAIL"):
            sys.exit("build failed")
        print("container engine build output")
        sys.exit(0)
    if args[:2] == ["image", "exists"]:
        sys.exit(1)
    if args[:2] == ["image", "inspect"]:
        tag = args[-1]
        if tag.startswith("straylight/"):
            sys.exit("Error response from daemon: No such image")
        print(json.dumps({"Id": "sha256:fixture", "Os": "linux",
            "Architecture": os.environ.get("IMAGE_ARCH", "amd64"),
            "RepoTags": [tag], "Config": {"Cmd": ["/app"]}}))
    elif args[:2] == ["image", "save"]:
        manifest = json.dumps([{"RepoTags": [args[-1]]}]).encode()
        with tarfile.open(fileobj=sys.stdout.buffer, mode="w|") as archive:
            member = tarfile.TarInfo("manifest.json")
            member.size = len(manifest)
            archive.addfile(member, BytesIO(manifest))
elif name == "git":
    assert args == ["rev-parse", "--short", "HEAD"]
    print("d5feeb6")
elif name == "aws":
    if "sts" in args:
        print(os.environ.get("TEST_AWS_ACCOUNT", "123456789012"))
        sys.exit(0)
    if "secretsmanager" in args:
        action = args[args.index("secretsmanager") + 1]
        arn = args[args.index("--secret-id") + 1]
        fixture = work / "secret.json"
        state = json.loads(fixture.read_text()) if fixture.exists() else {
            "current": "a" * 32, "values": {}, "staged": {}
        }
        if action == "describe-secret":
            versions = {state["current"]: ["AWSCURRENT"]} if state["current"] else {}
            print(json.dumps({"ARN": arn, "VersionIdsToStages": versions}))
        elif action == "get-secret-value":
            assert args[args.index("--version-id") + 1] == state["current"]
            print(json.dumps({"VersionId": state["current"], "SecretString": json.dumps(state["values"])}))
        elif action == "put-secret-value":
            assert args[args.index("--secret-string") + 1] == "file:///dev/stdin"
            version = args[args.index("--client-request-token") + 1]
            state["staged"][version] = json.load(sys.stdin)
            if state["current"] is None:
                state["current"] = version
                state["values"] = state["staged"][version]
            print(json.dumps({"VersionId": version}))
        elif action == "update-secret-version-stage":
            stage = args[args.index("--version-stage") + 1]
            if stage == "AWSCURRENT":
                previous = args[args.index("--remove-from-version-id") + 1] if "--remove-from-version-id" in args else None
                assert previous == state["current"]
                version = args[args.index("--move-to-version-id") + 1]
                state["current"] = version
                state["values"] = state["staged"][version]
            else:
                del state["staged"][args[args.index("--remove-from-version-id") + 1]]
        else:
            sys.exit("unexpected secret action")
        fixture.write_text(json.dumps(state))
        sys.exit(0)
    action = args[args.index("s3api") + 1]
    key = args[args.index("--key") + 1]
    path = work / key
    if action == "put-object":
        if "--if-none-match" in args and path.exists():
            sys.exit("PreconditionFailed")
        if "--if-match" in args:
            assert args[args.index("--if-match") + 1] == '"' + hashlib.md5(path.read_bytes()).hexdigest() + '"'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(Path(args[args.index("--body") + 1]).read_bytes())
        print("{}")
    elif action == "head-object":
        if not path.exists():
            sys.exit("NotFound")
        print(json.dumps({"ETag": '"' + hashlib.md5(path.read_bytes()).hexdigest() + '"'}))
    elif action == "get-object":
        if not path.exists():
            sys.exit("(NoSuchKey)")
        Path(args[-1]).write_bytes(path.read_bytes())
        print(json.dumps({"ETag": '"' + hashlib.md5(path.read_bytes()).hexdigest() + '"'}))
elif name == "terraform" and args == ["output", "-json"]:
    if Path.cwd().name == "bootstrap":
        print(json.dumps({
            "backend_config": {"value": 'bucket = "straylight-tfstate-test"\nregion = "us-east-1"\n'},
            "gateway_permissions_boundary_arn": {"value": "arn:aws:iam::123456789012:policy/straylight-gateway-boundary"},
            "app_pull_permissions_boundary_arn": {"value": "arn:aws:iam::123456789012:policy/straylight-app-pull-boundary"},
        }))
    else:
        print(json.dumps({
            "app_artifact_bucket": {"value": "straylight-app-123456789012-us-east-1"},
            "app_secret_arns": {"value": {"accounts-dash": "arn:aws:secretsmanager:us-east-1:123456789012:secret:straylight/apps/accounts-dash-abcdef"}},
            "app_secret_inputs": {"value": {"accounts-dash": {
                "keys": ["PLAID_ENV", "PLAID_CLIENT_ID", "PLAID_SECRET", "TOKEN_ENCRYPTION_KEY"],
                "constants": {"PLAID_ENV": "sandbox"},
                "generated": ["TOKEN_ENCRYPTION_KEY"]
            }}},
            "deployment": {"value": {"region": "us-east-1", "secret_arn": "do-not-cache"}},
        }))
"#;

struct Workspace {
    directory: tempfile::TempDir,
}

impl Workspace {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let bin = directory.path().join("bin");
        fs::create_dir(&bin).unwrap();
        for program in ["aws", "docker", "git", "podman", "terraform"] {
            let command = bin.join(program);
            fs::write(&command, TOOL).unwrap();
            fs::set_permissions(command, fs::Permissions::from_mode(0o755)).unwrap();
        }
        Self { directory }
    }

    fn path(&self) -> &Path {
        self.directory.path()
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_straylight"));
        let path = std::env::join_paths(
            std::iter::once(self.path().join("bin"))
                .chain(std::env::split_paths(&std::env::var_os("PATH").unwrap())),
        )
        .unwrap();
        command
            .args(args)
            .current_dir(self.path())
            .env("PATH", path)
            .env("TEST_WORK", self.path())
            .env("XDG_CONFIG_HOME", self.path().join("config"));
        command
    }

    fn checked(&self, args: &[&str]) -> String {
        let result = self.command(args).output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        String::from_utf8(result.stdout).unwrap()
    }

    fn output_text(output: Output) -> String {
        assert!(!output.status.success());
        String::from_utf8(output.stderr).unwrap()
    }

    fn calls(&self) -> String {
        fs::read_to_string(self.path().join("calls")).unwrap()
    }

    fn infrastructure(&self) -> PathBuf {
        let dir = self.path().join("infra");
        fs::create_dir_all(dir.join("terraform/bootstrap")).unwrap();
        fs::create_dir_all(dir.join("terraform/straylight")).unwrap();
        fs::write(dir.join("terraform/bootstrap/main.tf"), "").unwrap();
        fs::write(dir.join("terraform/straylight/versions.tf"), "").unwrap();
        fs::write(dir.join("deploy"), TOOL).unwrap();
        fs::set_permissions(dir.join("deploy"), fs::Permissions::from_mode(0o755)).unwrap();
        dir
    }
}

#[test]
fn uploads_and_promotes_without_touching_infrastructure() {
    let work = Workspace::new();
    work.checked(&[
        "context",
        "add",
        "release",
        "--account",
        ACCOUNT,
        "--bucket",
        BUCKET,
    ]);
    let upload = ["app", "upload", "--app", "notes", "--image", "notes:local"];
    let digest = work.checked(&upload);
    let digest = digest.trim();
    let prefix = work.path().join("apps/notes");
    let archive = fs::read(prefix.join(format!("releases/{digest}.tar.gz"))).unwrap();
    assert_eq!(format!("{:x}", Sha256::digest(&archive)), digest);
    let mut image = Vec::new();
    GzDecoder::new(archive.as_slice())
        .read_to_end(&mut image)
        .unwrap();
    assert!(
        image
            .windows(b"straylight/notes:release".len())
            .any(|bytes| bytes == b"straylight/notes:release")
    );
    assert!(!prefix.join("deploy.sha256").exists());
    assert_eq!(work.checked(&upload).trim(), digest);

    let promote = ["app", "promote", "--app", "notes", "--digest", digest];
    work.checked(&promote);
    work.checked(&promote);
    assert_eq!(
        fs::read_to_string(prefix.join("deploy.sha256"))
            .unwrap()
            .trim(),
        digest
    );
    let calls = work.calls();
    assert!(calls.contains("--expected-bucket-owner"));
    assert!(calls.contains("--if-match"));
    assert!(!calls.contains("\"build\""));
    assert!(!calls.contains("terraform"));
}

#[test]
fn builds_local_images_and_builds_before_uploading_by_default() {
    let work = Workspace::new();
    assert_eq!(
        work.checked(&["app", "build", "--app", "notes", "--tag", "notes:custom"])
            .trim(),
        "notes:custom"
    );
    assert_eq!(
        work.calls().trim(),
        r#"["docker", ["build", "--platform", "linux/amd64", "--tag", "notes:custom", "."]]"#
    );

    let upload = [
        "app", "upload", "--app", "notes", "--engine", "podman", "--bucket", BUCKET,
    ];
    let failed = work
        .command(&upload)
        .env("TEST_BUILD_FAIL", "1")
        .output()
        .unwrap();
    assert!(Workspace::output_text(failed).contains("build for notes:d5feeb6 failed"));
    assert!(!work.path().join("apps/notes").exists());

    let digest = work.checked(&upload);
    let digest = digest.trim();
    let prefix = work.path().join("apps/notes");
    let archive = fs::read(prefix.join(format!("releases/{digest}.tar.gz"))).unwrap();
    assert_eq!(format!("{:x}", Sha256::digest(&archive)), digest);
    assert!(!prefix.join("deploy.sha256").exists());
    let calls = work.calls();
    let build = calls
        .rfind(
            r#"["podman", ["build", "--platform", "linux/amd64", "--tag", "notes:d5feeb6", "."]]"#,
        )
        .unwrap();
    let export = calls.find(r#"["podman", ["image", "save""#).unwrap();
    assert!(build < export);
}

#[test]
fn managed_secret_sync_migrates_legacy_pointer_and_promote_keeps_version() {
    let work = Workspace::new();
    let infrastructure = work.infrastructure();
    work.checked(&[
        "context",
        "add",
        "home",
        "--account",
        ACCOUNT,
        "--infra-dir",
        infrastructure.to_str().unwrap(),
    ]);
    fs::write(
        infrastructure.join("terraform/straylight/backend.s3.tfbackend"),
        "bucket = \"straylight-tfstate-test\"\nregion = \"us-east-1\"\n",
    )
    .unwrap();
    work.checked(&["context", "refresh"]);
    let prefix = work.path().join("apps/accounts-dash");
    fs::create_dir_all(prefix.join("releases")).unwrap();
    let original = "b".repeat(64);
    let replacement = "c".repeat(64);
    for digest in [&original, &replacement] {
        fs::write(prefix.join(format!("releases/{digest}.tar.gz")), "").unwrap();
    }
    fs::write(prefix.join("deploy.sha256"), &original).unwrap();

    let manifest = || -> serde_json::Value {
        serde_json::from_slice(&fs::read(prefix.join("deploy.json")).unwrap()).unwrap()
    };
    work.checked(&["app", "secrets", "sync", "--app", "accounts-dash"]);
    assert_eq!(manifest()["image_digest"], original);
    assert_eq!(manifest()["secret_version"], "a".repeat(32));

    work.checked(&[
        "app",
        "promote",
        "--app",
        "accounts-dash",
        "--digest",
        &replacement,
    ]);
    assert_eq!(manifest()["image_digest"], replacement);
    assert_eq!(manifest()["secret_version"], "a".repeat(32));
    assert_eq!(
        fs::read_to_string(prefix.join("deploy.sha256")).unwrap(),
        original
    );
    assert!(!work.calls().contains("get-secret-value"));
}

#[test]
fn setting_plaid_credentials_preserves_the_key_and_keeps_values_out_of_arguments() {
    let work = Workspace::new();
    let infrastructure = work.infrastructure();
    work.checked(&[
        "context",
        "add",
        "home",
        "--account",
        ACCOUNT,
        "--infra-dir",
        infrastructure.to_str().unwrap(),
    ]);
    fs::write(
        infrastructure.join("terraform/straylight/backend.s3.tfbackend"),
        "bucket = \"straylight-tfstate-test\"\nregion = \"us-east-1\"\n",
    )
    .unwrap();
    work.checked(&["context", "refresh"]);
    let fixture = work.path().join("secret.json");
    fs::write(&fixture, r#"{"current":null,"values":{},"staged":{}}"#).unwrap();
    let prompt = work.path().join("bin/python3");
    fs::write(
        &prompt,
        r#"#!/bin/sh
case "$1" in
    -W) printf '%s' "$TEST_PLAID_VALUE" ;;
    *) exec /usr/bin/python3 "$@" ;;
esac
"#,
    )
    .unwrap();
    fs::set_permissions(&prompt, fs::Permissions::from_mode(0o755)).unwrap();

    let set = |value| {
        let result = work
            .command(&["app", "secrets", "set", "--app", "accounts-dash"])
            .env("TEST_PLAID_VALUE", value)
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        assert!(!String::from_utf8_lossy(&result.stdout).contains(value));
        assert!(!String::from_utf8_lossy(&result.stderr).contains(value));
        serde_json::from_slice::<serde_json::Value>(&fs::read(&fixture).unwrap()).unwrap()
    };

    let initial = set("initial-fixture-value");
    let updated = set("updated-fixture-value");
    assert_eq!(updated["values"]["PLAID_SECRET"], "updated-fixture-value");
    let key = initial["values"]["TOKEN_ENCRYPTION_KEY"].as_str().unwrap();
    assert_eq!(key.len(), 64);
    assert_eq!(updated["values"]["TOKEN_ENCRYPTION_KEY"], key);
    assert_eq!(set("updated-fixture-value")["current"], updated["current"]);
    assert!(!work.calls().contains("fixture-value"));
    assert!(!work.calls().contains(key));
}

#[test]
fn podman_upload_uses_a_docker_archive_and_preserves_the_source_tag() {
    let work = Workspace::new();
    work.checked(&[
        "app",
        "check",
        "--engine",
        "podman",
        "--image",
        "notes:local",
    ]);
    let digest = work.checked(&[
        "app",
        "upload",
        "--app",
        "notes",
        "--engine",
        "podman",
        "--image",
        "notes:local",
        "--bucket",
        BUCKET,
    ]);
    let archive = fs::read(
        work.path()
            .join(format!("apps/notes/releases/{}.tar.gz", digest.trim())),
    )
    .unwrap();
    let mut image = Vec::new();
    GzDecoder::new(archive.as_slice())
        .read_to_end(&mut image)
        .unwrap();
    let tag = b"docker.io/straylight/notes:release";
    assert!(image.windows(tag.len()).any(|bytes| bytes == tag));
    let calls = work.calls();
    assert!(calls.contains("\"--format\", \"docker-archive\""));
    assert!(
        calls.contains(
            "\"untag\", \"--\", \"sha256:fixture\", \"docker.io/straylight/notes:release\""
        )
    );
    assert!(!calls.contains("\"docker\""));
}

#[test]
fn image_check_rejects_incompatible_architecture_and_cleans_up_smoke_test() {
    let work = Workspace::new();
    let check = ["app", "check", "--image", "notes:local"];
    assert!(
        Workspace::output_text(
            work.command(&check)
                .env("IMAGE_ARCH", "arm64")
                .output()
                .unwrap()
        )
        .contains("expected a linux/amd64 image")
    );
    work.checked(&check);
    work.checked(&[
        "app",
        "check",
        "--image",
        "notes:local",
        "--smoke",
        "--port",
        "3000",
    ]);
    let calls = work.calls();
    assert!(calls.contains("--internal"));
    assert!(calls.contains("http://app:3000/"));
    assert!(calls.contains("\"rm\", \"-f\""));
    assert!(calls.contains("\"network\", \"rm\""));
    assert!(!calls.contains("\"aws\""));
}

#[test]
fn existing_checkout_can_be_adopted_and_gateway_plan_keeps_review_flow() {
    let work = Workspace::new();
    let infra = work.infrastructure();
    let main = infra.join("terraform/straylight");
    fs::write(
        main.join("backend.s3.tfbackend"),
        "bucket = \"straylight-tfstate-test\"\nregion = \"us-east-1\"\n",
    )
    .unwrap();
    work.checked(&[
        "context",
        "add",
        "home",
        "--infra-dir",
        infra.to_str().unwrap(),
        "--account",
        ACCOUNT,
    ]);
    work.checked(&["context", "refresh"]);
    let context = work.checked(&["context", "show"]);
    assert!(context.contains(BUCKET));
    assert!(!context.contains("do-not-cache"));
    work.checked(&["gateway", "deploy", "--plan"]);
    let calls = work.calls();
    assert!(calls.contains("\"deploy\""));
    assert!(calls.contains("\"--plan\""));
    assert!(calls.contains("gateway_artifact_bucket=straylight-tfstate-test"));

    let wrong_account = work
        .command(&["gateway", "deploy", "--plan"])
        .env("TEST_AWS_ACCOUNT", "000000000000")
        .output()
        .unwrap();
    assert!(Workspace::output_text(wrong_account).contains("context expects 123456789012"));
}

#[test]
fn bootstrap_previews_then_applies_the_reviewed_plan() {
    let work = Workspace::new();
    let infra = work.infrastructure();
    let main = infra.join("terraform/straylight");
    work.checked(&[
        "context",
        "add",
        "home",
        "--infra-dir",
        infra.to_str().unwrap(),
        "--account",
        ACCOUNT,
    ]);

    work.checked(&["bootstrap", "deploy", "--plan"]);
    assert!(!work.calls().contains("\"apply\""));
    assert!(!main.join("backend.s3.tfbackend").exists());

    let mut child = work
        .command(&["bootstrap", "deploy"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"deploy\n").unwrap();
    let result = child.wait_with_output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let calls = work.calls();
    let mut terraform = calls
        .lines()
        .map(|line| serde_json::from_str::<(String, Vec<String>)>(line).unwrap())
        .filter(|(tool, _)| tool == "terraform")
        .map(|(_, args)| args);
    let plan = terraform.nth(3).unwrap();
    let apply = terraform.next().unwrap();
    assert_eq!(plan[0], "plan");
    assert_eq!(apply[0], "apply");
    assert_eq!(plan.last(), apply.last());
    let backend = fs::read_to_string(main.join("backend.s3.tfbackend")).unwrap();
    assert!(backend.contains("straylight-tfstate-test"));
}
