{
  pkgs,
  rustPkgs ? pkgs,
  root ? ./..,
}:
pkgs.stdenv.mkDerivation {
  pname = "enchant";
  version = (builtins.fromTOML (builtins.readFile (root + "/enchant-native/Cargo.toml"))).package.version;
  src = pkgs.lib.fileset.toSource {
    inherit root;
    fileset = pkgs.lib.fileset.unions [
      (root + "/enchant-native/Cargo.toml")
      (root + "/enchant-native/Cargo.lock")
      (root + "/enchant-native/build.rs")
      (root + "/enchant-native/src")
      (root + "/native/datom_vector")
      (root + "/native/datom_datalog")
      (root + "/src/ec")
      (root + "/src/enchant")
      (root + "/packages/ui/src")
      (root + "/packages/datom/src")
      (root + "/packages/auth/src")
      (root + "/packages/ecvm/src")
      (root + "/priv/boot")
      (root + "/priv/std")
      (root + "/priv/lib")
      (root + "/priv/enchant")
      (root + "/priv/compat")
      (root + "/priv/assets")
      (root + "/scripts/package-enchant")
      (root + "/scripts/qualify-enchant")
      (root + "/LICENSE")
      (root + "/docs/man/man1/ec.1")
    ];
  };
  nativeBuildInputs = [
    rustPkgs.cargo
    rustPkgs.rustc
    pkgs.python3
  ];
  buildPhase = ''
    runHook preBuild
    export HOME="$TMPDIR" CARGO_HOME="$TMPDIR/cargo"
    cargo build --frozen --release --manifest-path enchant-native/Cargo.toml --bin enchant-native
    runHook postBuild
  '';
  installPhase = ''
    runHook preInstall
    bash scripts/package-enchant enchant-native/target/release/enchant-native "$out"
    runHook postInstall
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    bash scripts/qualify-enchant "$out"
    runHook postInstallCheck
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
