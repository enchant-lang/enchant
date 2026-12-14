{
  description = "Enchant native compiler, libraries and development tools";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/6510408d147d8c5e6d76043e899e9251756f6a75";
    nixpkgs-rust.follows = "nixpkgs";
  };
  outputs = { self, nixpkgs, nixpkgs-rust }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      rustPkgs = nixpkgs-rust.legacyPackages.${system};
      enchant = pkgs.stdenv.mkDerivation {
        pname = "enchant";
        version = (builtins.fromTOML (builtins.readFile ./enchant-native/Cargo.toml)).package.version;
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            ./enchant-native/Cargo.toml ./enchant-native/Cargo.lock
            ./enchant-native/build.rs ./enchant-native/src
            ./native/datom_vector ./native/datom_datalog
            ./src/ec ./src/enchant ./packages/ui/src ./packages/datom/src ./packages/auth/src ./packages/ecvm/src
            ./priv/boot ./priv/build/source-graph.bl ./priv/std ./priv/lib ./priv/enchant ./priv/compat ./priv/assets
            ./scripts/package-enchant ./scripts/qualify-enchant ./LICENSE ./docs/man/man1/ec.1
          ];
        };
        nativeBuildInputs = [ rustPkgs.cargo rustPkgs.rustc pkgs.python3 ];
        buildPhase = ''
          export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo"
          cargo build --frozen --release --manifest-path enchant-native/Cargo.toml --bin enchant-native
        '';
        installPhase = ''
          bash scripts/package-enchant enchant-native/target/release/enchant-native "$out"
        '';
        doInstallCheck = true;
        installCheckPhase = ''
          bash scripts/qualify-enchant "$out"
        '';
      };
    in {
      packages.${system} = {
        default = enchant;
        inherit enchant;
        datom-qualification = import ./nix/datom-qualification.nix { inherit pkgs enchant; };
        datom-live = import ./nix/datom-qualification.nix { inherit pkgs enchant; sparse = false; };
        datom-session = pkgs.runCommand "datom-session" { } ''
          set -eo pipefail
          export HOME="$TMPDIR" ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
          mkdir checkout "$out"
          cd checkout
          cp -r ${enchant}/share/enchant-native/. .
          cp ${./env.ec} env.ec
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
        artifact-platform = import ./nix/artifact-platform.nix { inherit pkgs; };
        command-executor = import ./nix/command-executor.nix { inherit pkgs; };
      };
      checks.${system}.native = enchant;

      devShells.${system} = {
        connections = pkgs.mkShell {
          packages = [ pkgs.zenity pkgs.fontconfig pkgs.xdg-utils ];
        };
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

      };
    };
}
