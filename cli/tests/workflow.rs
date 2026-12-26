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
elif name == "aws":
    if "sts" in args:
        print(os.environ.get("TEST_AWS_ACCOUNT", "123456789012"))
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
        Path(args[-1]).write_bytes(path.read_bytes())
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
        for program in ["aws", "docker", "podman", "terraform"] {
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
    assert!(!calls.contains("terraform"));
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
