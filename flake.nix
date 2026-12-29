{
  description = "Straylight deployment tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      podmanExportPolicy = builtins.toFile "straylight-podman-policy.json" (builtins.toJSON {
        default = [{ type = "reject"; }];
        transports."containers-storage"."" = [{ type = "insecureAcceptAnything"; }];
      });

      terraformVersion = "1.17.2";
      terraformArchive = pkgs.fetchurl {
        url = "https://releases.hashicorp.com/terraform/${terraformVersion}/terraform_${terraformVersion}_linux_amd64.zip";
        hash = "sha256-5vFrLwsTfuVynKqMTnmjuuTuJhrNGYofz6hYSmKWYFs=";
      };
      terraform = pkgs.runCommand "terraform-${terraformVersion}" {
        nativeBuildInputs = [ pkgs.unzip ];
      } ''
        mkdir -p "$out/bin"
        unzip -p ${terraformArchive} terraform > "$out/bin/terraform"
        chmod 0755 "$out/bin/terraform"
      '';
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        shellHook = ''
          if [ -z "''${CONTAINERS_POLICY_JSON:-}" ] &&
             [ ! -e "''${XDG_CONFIG_HOME:-$HOME/.config}/containers/policy.json" ] &&
             [ ! -e /etc/containers/policy.json ] &&
             [ ! -e /usr/share/containers/policy.json ]; then
            export CONTAINERS_POLICY_JSON="${podmanExportPolicy}"
          fi
        '';

        packages = [
          pkgs.awscli2
          pkgs.cargo
          pkgs.gh
          pkgs.podman
          (pkgs.python3.withPackages (pythonPackages: with pythonPackages; [ argon2-cffi awscrt boto3 ]))
          pkgs.ssm-session-manager-plugin
          pkgs.rustc
          pkgs.rustfmt
          terraform
        ];
      };
    };
}
