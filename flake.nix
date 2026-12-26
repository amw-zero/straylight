{
  description = "Straylight deployment tools";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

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
        packages = [
          pkgs.awscli2
          pkgs.cargo
          pkgs.gh
          (pkgs.python3.withPackages (pythonPackages: with pythonPackages; [ argon2-cffi awscrt boto3 ]))
          pkgs.ssm-session-manager-plugin
          pkgs.rustc
          pkgs.rustfmt
          terraform
        ];
      };
    };
}
