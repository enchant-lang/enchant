{ pkgs, rustPkgs ? pkgs, root ? ./.. }:
pkgs.stdenv.mkDerivation {
  pname = "enchant";
  version = (builtins.fromTOML (builtins.readFile ../runtime/Cargo.toml)).package.version;
  src = pkgs.lib.fileset.toSource {
    inherit root;
    fileset = pkgs.lib.fileset.unions [
      ../runtime/Cargo.toml ../runtime/Cargo.lock
      ../runtime/build.rs ../runtime/src
      ../packages ../tools/smell/packages.ec ../tools/mcp/src/ec.ec
      ../runtime/bootstrap ../apps/editor ../apps/cli ../apps/mobile
      ../env.ec ../tests/ec/runtime/package_boundaries_test.ec ../scripts/distribution.ec ../scripts/package-enchant ../scripts/qualify-enchant ../LICENSE ../docs/man/man1/ec.1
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
  meta = {
    description = "Enchant native compiler, runtime, and development tools";
    homepage = "https://github.com/enchant-lang/enchant";
    license = pkgs.lib.licenses.epl20;
    mainProgram = "ec";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
  };
}
