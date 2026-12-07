{
  description = "ClaudeOS - NixOS configuration optimized for Claude Code workflow";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-hardware.url = "github:nixos/nixos-hardware";

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    claude-desktop-linux = {
      url = "github:heytcass/claude-desktop-linux-flake";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    stylix = {
      url = "github:danth/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # NixOS/nixpkgs ground truth for agents: options, packages, home-manager/
    # darwin options, NixOS Wiki, noogle, NixHub version history — as MCP tools.
    # Pinned as an input (updated by the weekly auto-update lane) instead of
    # `nix run github:...` so MCP server startup needs no network or eval.
    mcp-nixos.url = "github:utensils/mcp-nixos";
  };

  outputs =
    {
      self,
      nixpkgs,
      home-manager,
      nixos-hardware,
      sops-nix,
      disko,
      stylix,
      treefmt-nix,
      ...
    }@inputs:
    let
      lib = import ./lib { inherit (nixpkgs) lib; };
      specialArgs = { inherit inputs; };
      commonHardwareModules = [
        home-manager.nixosModules.home-manager
        sops-nix.nixosModules.sops
        disko.nixosModules.disko
        stylix.nixosModules.stylix
        inputs.nix-index-database.nixosModules.nix-index
        # Trace every generation back to its commit (absent attr on dirty trees)
        { system.configurationRevision = self.shortRev or "dirty"; }
      ];

      # Per-host deltas: name → nixos-hardware module. Everything else is
      # shared; hosts/<name>/ holds the rest. A host added here is also
      # registered in `checks` automatically.
      hosts = {
        # Testbed for the ClaudeOS return — see hosts/transporter/default.nix
        transporter = nixos-hardware.nixosModules.dell-latitude-7280;
        gti = nixos-hardware.nixosModules.dell-xps-13-9370;
      };
    in
    {
      nixosConfigurations = builtins.mapAttrs (
        hostname: hardwareModule:
        lib.mkSystem {
          inherit hostname specialArgs;
          system = "x86_64-linux";
          user = "tom";
          hardwareModules = commonHardwareModules ++ [ hardwareModule ];
          modules = [ ./hosts/${hostname} ];
        }
      ) hosts;

      # The shared baseline, re-exported for discoverability. Its real home is
      # the inputless subflake at modules/shared (see its README).
      nixosModules.shared = ./modules/shared;

      # VM tests that need /dev/kvm. Deliberately `packages`, not `checks`:
      # `nix flake check` builds every check, and a NixOS test without KVM
      # crawls. Run with `nix build .#wifi-undock-test -L`.
      packages.x86_64-linux.wifi-undock-test = nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest ./tests/wifi-undock.nix;

      # The userborn/ntpd-rs crossover on an installed machine: Perl
      # generation with an imperative password, live switch, cold boot,
      # rollback. sops-nix is passed in for its module and its published
      # test key. Run with `nix build .#rust-foundation-test -L`.
      packages.x86_64-linux.rust-foundation-test =
        nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest
          {
            imports = [ ./tests/rust-foundation.nix ];
            _module.args = { inherit sops-nix; };
          };

      # The proof claude-os.impermanence has to pass before it is enabled
      # anywhere (docs/IMPERMANENCE.md). It formats a disk with the real
      # disko layout, hence the disko module.
      # Run with `nix build .#impermanence-test -L`.
      packages.x86_64-linux.impermanence-test = nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest {
        imports = [ ./tests/impermanence.nix ];
        defaults.imports = [ disko.nixosModules.disko ];
      };

      # Validate host configurations with `nix flake check`, plus a headless
      # stand-in that imports only modules/shared — the shape of a consumer
      # this repo can't see (no home-manager, Stylix, or specialArgs).
      checks.x86_64-linux =
        builtins.mapAttrs (_: host: host.config.system.build.toplevel) self.nixosConfigurations
        // {
          shared-headless =
            (nixpkgs.lib.nixosSystem {
              modules = [
                ./modules/shared
                ./tests/shared-headless.nix
              ];
            }).config.system.build.toplevel;
        };

      # Formatter for `nix fmt` (treefmt-nix handles directory traversal).
      # statix/deadnix ride along so one command formats AND lints — the
      # same tools the validator agent runs, now enforced mechanically
      # (nix fmt -- --ci in validate.yml fails on any of the three).
      formatter.x86_64-linux =
        (treefmt-nix.lib.evalModule nixpkgs.legacyPackages.x86_64-linux {
          projectRootFile = "flake.nix";
          programs.nixfmt.enable = true;
          programs.statix.enable = true;
          programs.deadnix.enable = true;
        }).config.build.wrapper;

      # Nix dev tools are installed system-wide (modules/common/system.nix)
      # No devShell needed — this is a NixOS machine
    };
}
