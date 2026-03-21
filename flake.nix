{
  description = "Nix flake for pi_agent_rust — high-performance AI coding agent CLI";

  inputs = {
    nixpkgs.url      = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay.url = "github:oxalica/rust-overlay";
    rust-overlay.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, rust-overlay }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];

      forAllSystems = f: builtins.listToAttrs (map (system: {
        name  = system;
        value = f system;
      }) systems);

    in {
      packages = forAllSystems (system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ rust-overlay.overlays.default ];
          };

          piAgent = pkgs.callPackage ./pi-agent.nix {
            inherit (pkgs) lib fetchFromGitHub;
            rust-bin = pkgs.rust-bin;
          };

        in {
          default = piAgent;
          pi      = piAgent;
        }
      );

      overlays.default = final: prev: {
        pi-agent-rust = self.packages.${prev.stdenv.hostPlatform.system}.default;
      };
    };
}
