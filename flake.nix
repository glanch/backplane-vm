# Backplane (https://github.com/BackplaneWorks/Backplane) isolated in a
# microVM: the hub and every agent it starts run inside a NixOS guest built
# on agent-sandbox-kit; the host only opens the hub's web UI.
#
#   cd ~/hardware            # the workspace: projects + hub state
#   nix run ~/…/backplane-vm # boots the VM, prints a pairing link, opens a shell
#
# See README.md and vm.nix.
{
  description = "Backplane hub in an ephemeral microVM (agent-sandbox-kit)";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";

    # The agent sandbox kit (mkAgentMicroVM), its own repository. Working on
    # the kit locally without pushing:
    #   nix run . --override-input agent-sandbox-kit git+file:///path/to/agent-sandbox-kit
    agent-sandbox-kit.url = "git+ssh://git@github.com/glanch/agent-sandbox-kit";
    agent-sandbox-kit.inputs.nixpkgs.follows = "nixpkgs";

    # Rust builds split into a cached dependencies derivation and the crate
    crane.url = "github:ipetkov/crane";

    # Backplane's source at a release tag. Bump: change the tag here and
    # `backplaneVersion` below, then `nix flake update backplane-src`.
    backplane-src = {
      url = "github:BackplaneWorks/Backplane/v0.16.5";
      flake = false;
    };
  };

  outputs =
    {
      nixpkgs,
      agent-sandbox-kit,
      crane,
      backplane-src,
      ...
    }:
    let
      lib = nixpkgs.lib;
      # Keep in sync with the backplane-src tag (the tag's Cargo.toml may
      # still name the previous version)
      backplaneVersion = "0.16.5";
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = lib.genAttrs systems;

      mkVM =
        system:
        import ./vm.nix {
          kit = agent-sandbox-kit.lib.${system};
          inherit crane backplaneVersion;
          backplaneSrc = backplane-src;
          backplaneRev = backplane-src.rev;

          # Host has 32 threads / 64 GiB; guest RAM stays allocated on the host.
          # The client renders on the CPU (lavapipe), which uses every vCPU.
          vcpu = 16;
          mem = 16384; # MiB

          # Parallel rustc jobs for the hub and client crates (default 4,
          # sized for 16 GiB of RAM; ~4 GiB each):
          buildJobs = 12;
          
          # Host GPU (experimental): built in, used per run with
          # BACKPLANE_VM_GPU=1. gpu = false removes it; gpuDefault = true
          # turns it on unless BACKPLANE_VM_GPU=0.
          # gpu = false;
          # gpuDefault = true;

          # Git identity for the commits the hub makes at the end of turns
          # env = {
          #   GIT_AUTHOR_NAME = "…";
          #   GIT_AUTHOR_EMAIL = "…";
          #   GIT_COMMITTER_NAME = "…";
          #   GIT_COMMITTER_EMAIL = "…";
          # };

          # More agent CLIs / CAD tools on the hub's PATH:
          # extraPackages = pkgs: [ pkgs.codex pkgs.freecad ];
        };

      vms = forAllSystems mkVM;
    in
    {
      # `nix build .#backplane` / `.#backplane-gpui` for the packages alone.
      # The *-deps outputs are crane's compiled dependencies; keep them from
      # being garbage-collected with e.g.
      #   nix build .#backplane-deps .#backplane-gpui-deps .#backplane-voice-deps -o .gcroots/deps
      packages = forAllSystems (system: {
        default = vms.${system}.launcher;
        launcher = vms.${system}.launcher;
        inherit (vms.${system}) backplane backplane-gpui backplane-voice runner;
        solidcraft = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/solidcraft.nix { };
        # Backplane's KiCad fork, prebuilt bundle (x86_64 only)
        backplane-kicad-bin = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/backplane-kicad/bin.nix { };
        backplane-deps = vms.${system}.backplane.cargoArtifacts;
        backplane-gpui-deps = vms.${system}.backplane-gpui.cargoArtifacts;
        backplane-voice-deps = vms.${system}.backplane-voice.cargoArtifacts;
      });

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = lib.getExe vms.${system}.launcher;
        };
      });

      devShells = forAllSystems (system: {
        default = vms.${system}.nixosConfiguration.pkgs.mkShell {
          packages = [ vms.${system}.launcher ];
        };
      });

      nixosConfigurations = lib.mapAttrs' (
        system: vm: lib.nameValuePair "backplane-vm-${system}" vm.nixosConfiguration
      ) vms;
    };
}
