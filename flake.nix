{
  description = "Enchant native compiler, libraries and development tools";
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/6510408d147d8c5e6d76043e899e9251756f6a75";
    nixpkgs-rust.follows = "nixpkgs";
  };
  outputs = { self, nixpkgs, nixpkgs-rust }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          rustPkgs = nixpkgs-rust.legacyPackages.${system};
        in f { inherit system pkgs rustPkgs; });
      mkKernel = { pkgs, rustPkgs }:
        pkgs.stdenv.mkDerivation {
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
      mkEnchant = { pkgs, rustPkgs }:
        pkgs.stdenv.mkDerivation {
          pname = "enchant";
          version = (builtins.fromTOML (builtins.readFile ./runtime/Cargo.toml)).package.version;
          src = pkgs.lib.fileset.toSource {
            root = ./.;
            fileset = pkgs.lib.fileset.unions [
              ./runtime/Cargo.toml ./runtime/Cargo.lock
              ./runtime/build.rs ./runtime/src
              ./packages ./tools/smell/packages.ec ./tools/mcp/src/ec.ec
              ./runtime/bootstrap ./apps/editor ./apps/cli ./apps/mobile
              ./env.ec ./tests/ec/runtime/package_boundaries_test.ec ./scripts/distribution.ec ./scripts/package-enchant ./scripts/qualify-enchant ./LICENSE ./docs/man/man1/ec.1
            ];
          };
          nativeBuildInputs = [ rustPkgs.cargo rustPkgs.rustc pkgs.python3 ];
          buildPhase = ''
            export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo"
            cargo build --frozen --release --manifest-path runtime/Cargo.toml --bin enchant-native
          '';
          installPhase = ''
            bash scripts/package-enchant runtime/target/release/enchant-native "$out"
          '';
          doInstallCheck = true;
          installCheckPhase = ''
            bash scripts/qualify-enchant "$out"
          '';
        };
    in {
      packages = forAllSystems ({ pkgs, rustPkgs, ... }:
        let
          kernel = mkKernel { inherit pkgs rustPkgs; };
          enchant = mkEnchant { inherit pkgs rustPkgs; };
        in {
          default = enchant;
          inherit enchant kernel;
        } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          artifact-platform = import ./nix/artifact-platform.nix { inherit pkgs; };
          command-executor = import ./nix/command-executor.nix { inherit pkgs; };
        });

      checks = forAllSystems ({ system, ... }: {
        native = self.packages.${system}.enchant;
        kernel = self.packages.${system}.kernel;
      });

      devShells = forAllSystems ({ pkgs, rustPkgs, ... }:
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
        } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          connections = pkgs.mkShell {
            packages = [ pkgs.zenity pkgs.fontconfig pkgs.xdg-utils ];
          };
        });
    };
}
