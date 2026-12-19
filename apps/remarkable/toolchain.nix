# Rust with prebuilt musl standard libraries for the reMarkable CPU families,
# armv7 (reMarkable 1 and 2), aarch64 (Paper Pro), and x86-64 (emulator).
# Static musl binaries need no reMarkable SDK. Used by apps/remarkable/build.ec.
let
  fenix = (builtins.getFlake
    "github:nix-community/fenix/02f06fe6040dc6b54603cb2fbb0eba6313248683").packages.x86_64-linux;
in fenix.combine [
  fenix.stable.cargo
  fenix.stable.rustc
  fenix.targets.armv7-unknown-linux-musleabihf.stable.rust-std
  fenix.targets.aarch64-unknown-linux-musl.stable.rust-std
  fenix.targets.x86_64-unknown-linux-musl.stable.rust-std
]
