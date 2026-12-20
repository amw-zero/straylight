{
  description = "Straylight Caddy build for Debian amd64";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      caddy = pkgs.caddy.withPlugins {
        plugins = [ "github.com/caddy-dns/route53@v1.6.3" ];
        hash = "sha256-3Y62ef07f3MjLjtdYSZqWCMNyPmOYeEW9tb9+PfrjVQ=";
      };
    in
    {
      packages.${system}.default = caddy.overrideAttrs (previous: {
        env = previous.env // { CGO_ENABLED = "0"; };
      });
    };
}
