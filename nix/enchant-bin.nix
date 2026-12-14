{
  pkgs,
  releaseFile ? ./release.json,
  release ? builtins.fromJSON (builtins.readFile releaseFile),
  qualifyScript ? ../scripts/qualify-enchant,
  boundaries ? ../tests/ec/runtime/package_boundaries_test.ec,
}:
let
  system = pkgs.stdenv.hostPlatform.system;
  artifact =
    release.binaries.${system}
      or (throw "enchant-bin has no published binary in nix/release.json for ${system}");
  version =
    if release.version != null then
      release.version
    else if release.tag != null then
      pkgs.lib.removePrefix "v" release.tag
    else
      "0.0.0";
in
pkgs.stdenv.mkDerivation {
  pname = "enchant-bin";
  inherit version;

  src = pkgs.fetchurl {
    url = artifact.url;
    hash = artifact.hash;
  };

  sourceRoot = "enchant";

  nativeBuildInputs = pkgs.lib.optionals pkgs.stdenv.isLinux [
    pkgs.autoPatchelfHook
  ];

  buildInputs = pkgs.lib.optionals pkgs.stdenv.isLinux [
    pkgs.stdenv.cc.cc.lib
  ];

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -a . "$out/"
    runHook postInstall
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [ pkgs.python3 ];
  installCheckPhase = ''
    runHook preInstallCheck
    mkdir -p scripts tests/ec/runtime
    cp ${qualifyScript} scripts/qualify-enchant
    cp ${boundaries} tests/ec/runtime/package_boundaries_test.ec
    bash scripts/qualify-enchant "$out"
    runHook postInstallCheck
  '';

  meta = {
    description = "Enchant native compiler, runtime, and development tools (prebuilt release binary)";
    homepage = "https://github.com/enchant-lang/enchant";
    license = pkgs.lib.licenses.epl20;
    mainProgram = "ec";
    platforms = builtins.attrNames release.binaries;
    sourceProvenance = [ pkgs.lib.sourceTypes.binaryNativeCode ];
  };
}
