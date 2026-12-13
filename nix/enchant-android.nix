# nix/enchant-android.nix — Cross-compile `libenchant_android.so` (0 external crates)
# for Android `x86_64` (emulator) and `arm64-v8a` (phones), using the pinned
# Android NDK 27 and Rust 1.95.0 overlay.
{ pkgs, sdk, rust-overlay, root ? ../. }:
let
  rustPkgs = pkgs.extend (import rust-overlay);
  rust = rustPkgs.rust-bin.stable."1.95.0".minimal.override {
    targets = [ "x86_64-linux-android" "aarch64-linux-android" ];
  };
  src = pkgs.lib.fileset.toSource {
    inherit root;
    fileset = pkgs.lib.fileset.unions [
      (root + "/runtime/Cargo.toml")
      (root + "/runtime/Cargo.lock")
      (root + "/runtime/build.rs")
      (root + "/enchant-native/src")
      (root + "/packages/datom/native/datom_datalog/Cargo.toml")
      (root + "/packages/datom/native/datom_datalog/src")
      (root + "/packages/datom/native/datom_vector/Cargo.toml")
      (root + "/packages/datom/native/datom_vector/src")
      (root + "/packages/ec/src/ec/compat.ec")
    ];
  };
  ndkBin = "${sdk}/libexec/android-sdk/ndk/27.2.12479018/toolchains/llvm/prebuilt/linux-x86_64/bin";

  compile = abi: target: clang: (import ./bounded-build.nix {
    inherit pkgs;
    memoryMiB = 3072;
    cpuCount = 2;
  }) (pkgs.stdenv.mkDerivation {
    pname = "enchant-android-${abi}";
    version = "0.1.0";
    inherit src;
    nativeBuildInputs = [ rust pkgs.binutils ];
    buildPhase = ''
      export HOME=$TMPDIR/home
      mkdir -p "$HOME"
      export CARGO_TARGET_${pkgs.lib.toUpper (builtins.replaceStrings ["-"] ["_"] target)}_LINKER=${ndkBin}/${clang}
      RUSTFLAGS="-C link-arg=-Wl,-z,max-page-size=16384 -C link-arg=-Wl,-z,common-page-size=16384" cargo build --manifest-path runtime/Cargo.toml --release --offline --lib --target ${target} -j "$NIX_BUILD_CORES"
    '';
    installPhase = ''
      mkdir -p "$out/${abi}"
      install -m644 runtime/target/${target}/release/libenchant_android.so "$out/${abi}/libenchant_android.so"
      ${ndkBin}/llvm-strip --strip-unneeded "$out/${abi}/libenchant_android.so"
      ${ndkBin}/llvm-readelf -h -d "$out/${abi}/libenchant_android.so" > "$out/${abi}/elf.txt"
      sha256sum "$out/${abi}/libenchant_android.so" > "$out/${abi}/sha256.txt"
    '';
    dontFixup = true;
  });

  x86_64 = compile "x86_64" "x86_64-linux-android" "x86_64-linux-android28-clang";
  arm64 = compile "arm64-v8a" "aarch64-linux-android" "aarch64-linux-android28-clang";
in {
  inherit x86_64 arm64;
  bundle = pkgs.linkFarm "enchant-android-libs" [
    { name = "x86_64"; path = x86_64 + "/x86_64"; }
    { name = "arm64-v8a"; path = arm64 + "/arm64-v8a"; }
  ];
}
