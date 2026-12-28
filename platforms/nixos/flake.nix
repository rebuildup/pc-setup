{
  description = "pc-setup reusable NixOS development environment profile";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      nixpkgs,
      nixpkgs-unstable,
      home-manager,
      ...
    }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      unstableOverlay = final: _prev: {
        pcSetupUnstable = import nixpkgs-unstable {
          system = final.stdenv.hostPlatform.system;
          config.allowUnfreePredicate =
            pkg:
            builtins.elem (final.lib.getName pkg) [
              "claude-code"
            ];
        };
      };

      mkPkgs =
        system:
        import nixpkgs {
          inherit system;
          overlays = [ unstableOverlay ];
        };

      bootstrapPackages =
        pkgs:
        with pkgs; [
          git
          gh
          jq
          neovim
          pcSetupUnstable.infisical
          pcSetupUnstable.mise
        ];

      mkMiseBootstrapFhs =
        pkgs:
        pkgs.buildFHSEnv {
          name = "pc-setup-mise-bootstrap-fhs";

          targetPkgs =
            fhsPkgs:
            (bootstrapPackages fhsPkgs)
            ++ (with fhsPkgs; [
              bashInteractive
              cacert
              coreutils
              curl
              file
              findutils
              gawk
              gcc
              git
              gnugrep
              gnumake
              gnused
              gzip
              openssl
              pkg-config
              python3
              stdenv.cc.cc.lib
              gnutar
              unzip
              which
              xz
              zlib
            ]);

          runScript = "bash";
        };

      nativeUserBaselinePackages =
        pkgs:
        with pkgs; [
          git
          git-lfs
          curl
          wget
          tree
          unzip
          zip
          xz
          rsync
          gcc
          clang
          lldb
          cmake
          ninja
          gnumake
          pkg-config
        ];

      miseWrappedCommands = [
        "node"
        "python"
        "python3"
        "bun"
        "pnpm"
        # Rust commands stay as project-local launchers only: no Rust
        # toolchain is machine-global since ADR-0031, but a wrapper lets a
        # project-scoped mise declaration resolve rustc/cargo in $PWD.
        "rustc"
        "cargo"
        "rustfmt"
        "cargo-clippy"
        "rust-analyzer"
        "gh"
        "infisical"
        "claude"
        "codex"
        "opencode"
        "src"
        "devin"
        "grok"
        "wt"
        "herdr"
        # Machine-global tools whose binary name differs from the mise tool
        # name or that were missing from the baseline.
        "res"
        "agy"
        "pi"
        "omp"
        "dsh"
        "pwsh"
        "yq"
        "yt-dlp"
        "age"
        "skill-graph"
        # Compatibility launchers for optional host and project-local tools.
        # These wrappers do not install CLI binaries or imply credentials.
        "gcloud"
        "aws"
        "supabase"
        "npkill"
        "ocr"
        "cargo-clean-all"
        "rg"
        "fd"
        "fzf"
        "jq"
        "bat"
        "gdu"
        "shellcheck"
        "nvim"
      ];

      mkMiseUserBaseline =
        pkgs:
        let
          miseFhs = mkMiseBootstrapFhs pkgs;
          mkWrapper =
            command:
            pkgs.writeShellScriptBin command ''
              exec "${miseFhs}/bin/pc-setup-mise-bootstrap-fhs" \
                -c "exec mise -C \"\$PWD\" exec -- ${command} \"\$@\"" \
                pc-setup-mise-wrapper "$@"
            '';
        in
        pkgs.symlinkJoin {
          name = "pc-setup-nixos-user-baseline";
          paths =
            [ pkgs.pcSetupUnstable.mise ]
            ++ nativeUserBaselinePackages pkgs
            ++ map mkWrapper miseWrappedCommands;
        };

      mkBootstrapShell =
        system:
        let
          pkgs = mkPkgs system;
        in
        pkgs.mkShell {
          packages = bootstrapPackages pkgs;

          shellHook = ''
            printf '%s\n' 'pc-setup bootstrap shell'
            printf '%s\n' 'tools are provided by this flake; no manual package list is needed'
          '';
        };

      mkBootstrapApp =
        system:
        let
          pkgs = mkPkgs system;
          miseBootstrapFhs = mkMiseBootstrapFhs pkgs;
          app = pkgs.writeShellApplication {
            name = "pc-setup-bootstrap";
            runtimeInputs = bootstrapPackages pkgs;
            text = ''
              deploy_dir="''${PC_SETUP_DEPLOY_DIR:-$HOME/.local/share/pc-setup/deploy}"
              pc_setup_dir="''${PC_SETUP_DIR:-$deploy_dir}"
              pc_setup_ref="''${PC_SETUP_REF:-main}"
              pc_setup_repo_url="''${PC_SETUP_REPO_URL:-https://github.com/rebuildup/pc-setup.git}"
              dotfiles_dir="''${DOTFILES_DIR:-$HOME/.dotfiles}"

              if [[ "$pc_setup_ref" != main && ( -z "''${PC_SETUP_DIR:-}" || "$pc_setup_dir" == "$deploy_dir" ) ]]; then
                printf 'non-main bootstrap requires a separate PC_SETUP_DIR\n' >&2
                exit 1
              fi
              bash "${./sync-checkout.sh}" "$pc_setup_repo_url" "$pc_setup_ref" "$pc_setup_dir" "$deploy_dir"

              printf 'installing portable global CLI baseline through mise (NixOS FHS compatibility)\n'
              MISE_ALL_COMPILE=0 \
                MISE_NODE_COMPILE=0 \
                MISE_PYTHON_COMPILE=0 \
                "${miseBootstrapFhs}/bin/pc-setup-mise-bootstrap-fhs" \
                "$pc_setup_dir/scripts/toolchain/applyGlobalMise.sh"

              DOTFILES_DIR="$dotfiles_dir" \
                bash "$pc_setup_dir/scripts/checkout/syncDotfiles.sh"

              DOTFILES_BOOTSTRAP="$dotfiles_dir/script/bootstrap" \
                MISE_ALL_COMPILE=0 \
                "${miseBootstrapFhs}/bin/pc-setup-mise-bootstrap-fhs" \
                -c "exec mise -C \"\$HOME\" exec -- \"\$DOTFILES_BOOTSTRAP\""

              user_baseline_link="$HOME/.local/state/pc-setup/nix-user-baseline"
              mkdir -p "$(dirname "$user_baseline_link")"

              printf 'building persistent NixOS CLI wrapper baseline\n'
              nix --extra-experimental-features 'nix-command flakes' \
                build --no-write-lock-file \
                --out-link "$user_baseline_link" \
                "$pc_setup_dir/platforms/nixos#user-baseline"

              bash "$pc_setup_dir/platforms/nixos/configure-shell.sh" "$user_baseline_link"

              print_shell_activation_hint() {
                printf '\nNOTE: this process cannot modify the parent shell PATH.\n'
                printf 'After this command returns, open a new shell or run:\n'
                printf '  source %s/.config/pc-setup/shell-init.bash\n' "$HOME"
              }

              print_shell_activation_hint

              printf '\nverifying pc-setup NixOS baseline through a clean normal-shell PATH\n'
              normal_shell_path="$user_baseline_link/bin:/run/current-system/sw/bin:$HOME/.local/bin"
              if ! PATH="$normal_shell_path" \
                "$pc_setup_dir/platforms/nixos/verify.sh"; then
                printf '\npc-setup verification failed; bootstrap is not complete.\n' >&2
                print_shell_activation_hint >&2
                exit 1
              fi

              printf '\npc-setup bootstrap complete\n'
              print_shell_activation_hint
            '';
          };
        in
        {
          type = "app";
          program = "${app}/bin/pc-setup-bootstrap";
        };
    in
    {
      overlays.default = unstableOverlay;

      nixosModules.default = {
        imports = [ ./modules/system.nix ];
        nixpkgs.overlays = [ unstableOverlay ];
      };

      homeManagerModules.default = import ./modules/home.nix;

      lib.mkPcSetupHost =
        {
          system ? "x86_64-linux",
          username,
          stateVersion,
          homeStateVersion ? stateVersion,
          modules ? [ ],
        }:
        nixpkgs.lib.nixosSystem {
          inherit system;

          specialArgs = {
            inherit inputs username;
          };

          modules = [
            self.nixosModules.default
            home-manager.nixosModules.home-manager

            {
              users.users.${username}.isNormalUser = true;

              home-manager.useGlobalPkgs = true;
              home-manager.useUserPackages = true;

              home-manager.users.${username} = {
                imports = [ self.homeManagerModules.default ];

                home.username = username;
                home.homeDirectory = "/home/${username}";
                home.stateVersion = homeStateVersion;
              };

              system.stateVersion = stateVersion;
            }
          ]
          ++ modules;
        };

      apps = forAllSystems (system: {
        default = mkBootstrapApp system;
        bootstrap = mkBootstrapApp system;
      });

      packages = forAllSystems (system: {
        mise-bootstrap-fhs = mkMiseBootstrapFhs (mkPkgs system);
        user-baseline = mkMiseUserBaseline (mkPkgs system);
      });

      devShells = forAllSystems (system: {
        default = mkBootstrapShell system;
      });

      checks = forAllSystems (
        system:
        let
          pkgs = mkPkgs system;

          homeProfile = home-manager.lib.homeManagerConfiguration {
            inherit pkgs;

            modules = [
              self.homeManagerModules.default
              {
                home.username = "pc-setup-check";
                home.homeDirectory = "/home/pc-setup-check";
                home.stateVersion = "26.05";
              }
            ];
          };

          nixosProfile = nixpkgs.lib.nixosSystem {
            inherit system;

            modules = [
              self.nixosModules.default
              {
                boot.isContainer = true;
                system.stateVersion = "26.05";
              }
            ];
          };
        in
        {
          bootstrap-shell = self.devShells.${system}.default;
          bootstrap-fhs = self.packages.${system}.mise-bootstrap-fhs;
          user-baseline = self.packages.${system}.user-baseline;
          home-profile = homeProfile.activationPackage;
          nixos-profile = nixosProfile.config.system.build.toplevel;
        }
      );

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-rfc-style);
    };
}
