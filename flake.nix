{
  description = "asciinema server";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pname = "asciinema-server";
        pkgs = nixpkgs.legacyPackages.${system};

        beamPackages = pkgs.beam.packages.erlang_26.extend (
          _: prev: {
            elixir = prev.elixir_1_18;
          }
        );

        nifs = pkgs.rustPlatform.buildRustPackage {
          pname = "${pname}-nifs";
          version = "1.0.0";
          src = ./native;

          cargoLock = {
            lockFile = ./native/Cargo.lock;
          };
        };

        npmDeps = pkgs.buildNpmPackage {
          pname = "${pname}-node-modules";
          version = "1.0.0";
          src = ./assets;
          npmDepsHash = "sha256-cjXs/uLKZI19mzJ7j2RFGjHotNFO1WmGY7vyLC6U8Ow=";
          dontNpmBuild = true;

          installPhase = ''
            mkdir -p $out
            cp -r node_modules $out/
          '';
        };
      in
      {
        packages.default = beamPackages.mixRelease rec {
          inherit pname;
          version = "1.0.0";
          src = ./.;

          mixFodDeps = beamPackages.fetchMixDeps {
            pname = "${pname}-mix-deps";
            inherit src version;
            hash = "sha256-KoG6M1J2x1hzKFyf97YgNPhJrLR/FqGmp85q6VOZc2U=";
          };

          preConfigure = ''
            cat >>config/config.exs <<EOF
            config :asciinema, Asciinema.Vt, skip_compilation?: true
            config :asciinema, Asciinema.Fts, skip_compilation?: true
            config :esbuild, path: "${pkgs.esbuild}/bin/esbuild"
            config :tailwind, path: "${pkgs.tailwindcss_3}/bin/tailwindcss"
            EOF

            mkdir -p priv/native
            cp ${nifs}/lib/libvt.so priv/native/vt.so
            cp ${nifs}/lib/libfts.so priv/native/fts.so
          '';

          preInstall = ''
            ln -sf ${npmDeps}/node_modules assets/node_modules
            mix assets.deploy
          '';

          buildInputs = with pkgs; [
            librsvg
            pngquant
          ];

          removeCookie = false;
        };

        devShells.default = pkgs.mkShell {
          packages =
            with pkgs;
            [
              beamPackages.elixir
              beamPackages.elixir-ls
              nodejs_20
              cargo
              rustc
              rustfmt
              rust-analyzer
              rustPackages.clippy
              shellcheck
            ]
            ++ self.packages.${system}.default.buildInputs
            ++ lib.optional stdenv.isLinux [ inotify-tools ];

          shellHook = ''
            # this allows mix to work on the local directory
            mkdir -p .nix-mix .nix-hex
            export MIX_HOME=$PWD/.nix-mix
            export HEX_HOME=$PWD/.nix-hex

            # make hex from Nixpkgs available
            # `mix local.hex` will install hex into MIX_HOME and should take precedence
            export MIX_PATH="${beamPackages.hex}/lib/erlang/lib/hex/ebin"
            export PATH=$MIX_HOME/bin:$HEX_HOME/bin:$PATH

            # keep shell history in iex
            export ERL_AFLAGS="-kernel shell_history enabled"

            alias serve='iex -S mix phx.server';
          '';
        };

        nixosModules.default =
          {
            config,
            lib,
            pkgs,
            ...
          }:
          let
            cfg = config.services.asciinema-server;
          in
          {
            options.services.asciinema-server = {
              enable = lib.mkEnableOption "asciinema-server";

              # if in nixpkgs
              # package = lib.mkPackageOption pkgs "asciinema-server" { };
              package = lib.mkOption {
                type = lib.types.package;
                default = self.packages.${system}.default;
              };

              port = lib.mkOption {
                type = lib.types.int;
                default = 4000;
              };

              user = lib.mkOption {
                type = lib.types.str;
                default = "asciinema-server";
              };

              group = lib.mkOption {
                type = lib.types.str;
                default = "asciinema-server";
              };

              db = {
                user = lib.mkOption {
                  type = lib.types.str;
                  default = "asciinema-server";
                };

                passwordFile = lib.mkOption {
                  type = lib.types.str;
                  default = null;
                };

                name = lib.mkOption {
                  type = lib.types.str;
                  default = "asciinema-server";
                };

                hostname = lib.mkOption {
                  type = lib.types.str;
                  default = "localhost";
                };

                createLocally = lib.mkOption {
                  type = lib.types.bool;
                  default = false;
                };

                databaseUrl = lib.mkOption {
                  type = lib.types.str;
                  default = null;
                };
              };

              dataDir = lib.mkOption {
                type = lib.types.path;
                default = "/var/lib/asciinema-server";
              };

              secretKeyBase = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };

              # TODO type.range of int or something
              uploadSizeLimit = lib.mkOption {
                type = lib.types.str;
                default = "8000000";
              };
            };

            config = lib.mkIf cfg.enable {
              assertions = [
                {
                  assertion = cfg.db.createLocally -> cfg.db.user == cfg.user && cfg.db.name == cfg.db.user;
                  message = "services.asciinema-server.db.user must be set to ${cfg.user} if services.asciinema-server.db.createLocally is set to true";
                }
                {
                  assertion = cfg.db.createLocally -> cfg.db.passwordFile != null;
                  message = "A passwordFile must be specified if services.asciinema-server.db.createLocally is set to true";
                }
              ];

              # TODO check the correctness of this later
              users.users.${cfg.user} = lib.mkIf (cfg.user != "asciinema-server") {
                isSystemUser = true;
                group = cfg.group;
                home = cfg.dataDir;
                createHome = true;
              };
              users.groups.${cfg.group} = { };

              systemd.services.asciinema-server = {
                wantedBy = [ "multi-user.target" ];
                after = lib.optionals cfg.db.createLocally [ "postgresql.target" ];

                # TODO for postgres, see nixpkgs/keycloak and ngipkgs/mcaptcha
                script = ''
                  export DATABASE_URL="postgres://${cfg.db.user}:$(< ${cfg.db.passwordFile})@${cfg.db.hostname}/${cfg.db.name}"
                  ${cfg.package}/bin/server
                '';

                environment = {
                  PORT = cfg.port;
                  HOME = cfg.dataDir;
                  DATABASE_URL = cfg.databaseUrl;
                  UPLOAD_SIZE_LIMIT = cfg.uploadSizeLimit;
                }
                // lib.optionalAttrs (cfg.secretKeyBase != null) {
                  SECRET_KEY_BASE = cfg.secretKeyBase;
                }
                // lib.optionalAttrs cfg.createLocally {
                };
              };

              # TODO rules -> settings
              systemd.tmpfiles.rules = [
                "d ${cfg.dataDir} 0750 ${cfg.user} ${cfg.user} - -"
              ];

              services.postgresql = lib.mkIf (cfg.db.createLocally && cfg.db.hostname == "localhost") {
                enable = true;
                ensureUsers = [
                  {
                    name = cfg.db.user;
                    ensureDBOwnership = true;
                  }
                ];
                ensureDatabases = [ cfg.db.name ];
              };
            };
          };

        formatter = pkgs.nixfmt-tree;
      }
    )
    // {
      nixosConfigurations.container = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.x86_64-linux.default
          (
            { pkgs, config, ... }:
            {
              boot.isNspawnContainer = true;
              networking.hostName = "asciinema-server";
              networking.firewall.allowedTCPPorts = [
                config.services.asciinema-server.port
                config.services.postgresql.port
              ];
              services.asciinema-server.enable = true;
              services.asciinema-server.secretKeyBase = "2yISEaoQUC1Pd8sHWiJfHpUwwrVHXLFJVIlhtCAAKV5qvBK4QPia0tqQwxWlU8EAAAAAAAAAAAAAAAAAAA";
              services.asciinema-server.db.createLocally = true;
            }
          )
        ];
      };
    };
}
