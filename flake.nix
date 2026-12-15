{
  description = "Enchant native compiler, libraries and development tools";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/6510408d147d8c5e6d76043e899e9251756f6a75";
    nixpkgs-rust.follows = "nixpkgs";
  };
  outputs = { self, nixpkgs, nixpkgs-rust }:
    let
      supportedSystems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
      release = builtins.fromJSON (builtins.readFile ./nix/release.json);
    in
    {
      packages = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          rustPkgs = nixpkgs-rust.legacyPackages.${system};
          kernel = pkgs.stdenv.mkDerivation {
            pname = "enchant-kernel";
            version = (builtins.fromTOML (builtins.readFile ./runtime/kernel/Cargo.toml)).package.version;
            src = pkgs.lib.fileset.toSource {
              root = ./.;
              fileset = pkgs.lib.fileset.unions [
                ./runtime/kernel/Cargo.toml ./runtime/kernel/Cargo.lock ./runtime/kernel/lib.rs
                ./runtime/src/arithmetic.rs ./runtime/src/numeric.rs ./runtime/src/value.rs
                ./runtime/src/value/ownership.rs ./runtime/src/vm.rs
              ];
            };
            nativeBuildInputs = [ rustPkgs.cargo rustPkgs.rustc ];
            buildPhase = ''
              export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo"
              cd runtime/kernel
              cargo build --frozen --release
            '';
            doCheck = true;
            checkPhase = "cargo test --frozen --release";
            installPhase = "install -Dm644 target/release/libenchant_kernel.rlib $out/lib/libenchant_kernel.rlib";
          };
          enchant = import ./nix/enchant.nix {
            inherit pkgs rustPkgs;
            root = ./.;
          };
        in
        {
          default = enchant;
          inherit enchant kernel;
        }
        // pkgs.lib.optionalAttrs (release.binaries ? ${system}) {
          enchant-bin = import ./nix/enchant-bin.nix { inherit pkgs; };
        }
        // pkgs.lib.optionalAttrs (system == "x86_64-linux") {
          datom-qualification = import ./nix/datom-qualification.nix { inherit pkgs enchant; };
          datom-live = import ./nix/datom-qualification.nix { inherit pkgs enchant; sparse = false; };
          datom-session = pkgs.runCommand "datom-session" { } ''
            set -eo pipefail
            export HOME="$TMPDIR" ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
            mkdir checkout "$out"
            cd checkout
            cp -r ${enchant}/share/enchant-native/. .
            mkdir -p bin examples/datom-live
            cp ${./bin/ec} bin/ec
            cp ${./examples/datom-live/session-history.ec} examples/datom-live/session-history.ec
            chmod -R u+w .
            patchShebangs bin/ec
            DATOM_SESSION=extended timeout 2400 ./bin/ec run examples/datom-live/session-history.ec | tee "$out/report"
          '';
          datom-rolling = self.packages.${system}.datom-live.overrideAttrs (_: {
            name = "datom-rolling";
            DATOM_ROLLING = "extended";
          });
          datom-runtime = import ./nix/datom-runtime.nix { inherit pkgs enchant; };
          datom-publisher-power = import ./nix/datom-publisher-crash.nix { inherit pkgs enchant; };
          datom-full-disk = import ./nix/datom-space-check.nix { inherit pkgs enchant; };
          datom-peers = import ./nix/datom-peers.nix { inherit pkgs enchant; };
          datom-relay = import ./nix/datom-relay.nix { inherit pkgs; };
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          artifact-platform = import ./nix/artifact-platform.nix { inherit pkgs; };
          command-executor = import ./nix/command-executor.nix { inherit pkgs; };
        }
      );

      apps = forAllSystems (system:
        let
          ecApp = {
            type = "app";
            program = "${self.packages.${system}.enchant}/bin/ec";
            meta.description = "Enchant native CLI (ec)";
          };
        in
        {
          default = ecApp;
          ec = ecApp;
        }
      );

      overlays.default = final: prev:
        let
          system = prev.stdenv.hostPlatform.system;
          pkgsForSystem = self.packages.${system};
        in
        {
          enchant = pkgsForSystem.enchant;
        }
        // prev.lib.optionalAttrs (pkgsForSystem ? enchant-bin) {
          enchant-bin = pkgsForSystem.enchant-bin;
        };

      checks = forAllSystems (system: {
        kernel = self.packages.${system}.kernel;
        native = self.packages.${system}.enchant;
      });

      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          rustPkgs = nixpkgs-rust.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              rustPkgs.cargo
              rustPkgs.rustc
              rustPkgs.rustfmt
              rustPkgs.clippy
              pkgs.pkg-config
              pkgs.python3
            ];
            shellHook = ''
              if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
                if [ "$(git config --local --get core.hooksPath 2>/dev/null || true)" != ".githooks" ]; then
                  git config --local core.hooksPath .githooks
                fi
              fi
            '';
          };
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          connections = pkgs.mkShell {
            packages = [ pkgs.zenity pkgs.fontconfig pkgs.xdg-utils ];
          };
        }
      );
    };
}
