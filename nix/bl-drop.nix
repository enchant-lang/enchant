# The self-contained `bl` drop, built entirely inside nix (no network, no Mix).
#
# It runs the same sequence as .github/workflows/release.yml's linux leg
# (deps -> prepare natives/app -> qualified floor check -> z3 -> self-build), with inputs pinned and fetched
# by nix: hex tarballs (bl.lock digests), crates (Cargo.lock, vendored), the
# pinned z3 zip and explorer's precompiled NIF. The toolchain (OTP 29, Elixir
# 1.20, rustc, gcc) comes from the pinned nixpkgs, so every ELF the drop carries
# is linked against THAT glibc. docs/native-bundler.md, "Nix-built server drop".
#
# Final step: ELF files are rewritten to the FHS loader (/lib64/ld-linux-x86-64.so.2)
# with no RUNPATH, so the drop does not depend on /nix/store paths existing on
# the target. On NixOS that loader is nix-ld's, which resolves libc from the HOST:
# the host's glibc must therefore be >= the drop's symbol floor, which is the point.
# sdkShards > 1 splits library unit compilation across that many producer VMs
# (selfbuild/run-library-child!); sdkShardVerify additionally compiles serially
# and requires identical unit bytes.
{ pkgs, rustPkgs, erlang, elixir, includeDesktop ? false, previousSdk ? null, previousPreparation ? null,
  sdkShards ? 4, sdkShardVerify ? false }:
let
  inherit (pkgs) lib;

  sources = import ./producer-sources.nix { inherit lib; };
  # A development SDK (scripts/dev-sdk, N4d) is never a predecessor: its
  # library and compiler records are its base's, not its own.
  previousMetadata = if previousSdk == null then null else
    let metadata = builtins.fromJSON (builtins.unsafeDiscardStringContext
      (builtins.readFile (previousSdk + "/artifact.json")));
    in if metadata ? dev
      then throw "development SDK ${toString previousSdk} cannot be a preparation predecessor; use its base ${metadata.dev.base}"
      else metadata;
  previousPlatform = if previousMetadata == null then null else
    builtins.fromJSON (builtins.unsafeDiscardStringContext
      (builtins.readFile (builtins.storePath previousMetadata.platform + "/platform.json")));

  # ── hex libraries, exactly the digests bl.lock names ─────────────────────────
  lockLines = lib.filter (l: lib.hasPrefix "[:dep " l) (lib.splitString "\n" (builtins.readFile ../bl.lock));
  hexDeps = map
    (l:
      let m = builtins.match "[[]:dep ([^ ]+) ([^ ]+) ([0-9a-f]+) hex[]]" l; in
      assert m != null;
      rec {
        name = builtins.elemAt m 0;
        vsn = builtins.elemAt m 1;
        sha = builtins.elemAt m 2;
        tarball = pkgs.fetchurl {
          url = "https://repo.hex.pm/tarballs/${name}-${vsn}.tar";
          sha256 = sha;
        };
      })
    lockLines;
  # the store layout `bl deps` reads: <name>-<vsn>-<sha8>/ + .hex-sha
  hexStore = pkgs.runCommand "bl-hex-store" { } ''
    mkdir -p $out
    ${lib.concatMapStringsSep "\n" (d: ''
      d=$out/${d.name}-${d.vsn}-${builtins.substring 0 8 d.sha}
      t=$(mktemp -d)
      mkdir -p $d
      tar -xf ${d.tarball} -C $t
      tar -xzf $t/contents.tar.gz -C $d
      printf %s ${d.sha} > $d/.hex-sha
      rm -rf $t
    '') hexDeps}
  '';

  # Shared with the automatic checkout prerequisites and command executor.
  drop-tools = import ./drop-tools.nix { inherit pkgs; };
  nativeCrates = nativeProducts.names;

  # 2. Independent verified native products, also consumed by interactive builds.
  nativeProducts = import ./native-products.nix { inherit pkgs includeDesktop; };
  natives = nativeProducts.bundle;
  buildPlatform = import ./artifact-platform.nix { inherit pkgs; commandExecutor = drop-tools; };
  buildCheckout = import ./checkout-platform.nix {
    inherit pkgs erlang elixir;
    executor = drop-tools;
    inherit includeDesktop;
    nativeProducts = nativeProducts.products;
  };
  compilerNatives = { names = [ "lazy_memo" ]; bundle = import ./native-bundle.nix {
    inherit pkgs;
    products = { inherit (nativeProducts.products) lazy_memo; };
  }; };
  compilerPlatform = import ./checkout-platform.nix {
    inherit pkgs erlang elixir;
    executor = drop-tools;
    nativeProducts = { inherit (nativeProducts.products) lazy_memo; };
    includeRecipes = false;
  };

  # ── pinned binary assets ─────────────────────────────────────────────────────
  z3 = pkgs.fetchurl {
    url = "https://github.com/Z3Prover/z3/releases/download/z3-4.16.0/z3-4.16.0-x64-glibc-2.39.zip";
    sha256 = "7288c49a5bd6dbafd7b0b0d1f65956b91672da24b08f09242919af159be3418e";
  };
  z3Runtime = import ./z3-runtime.nix { inherit pkgs; archive = z3; };
  formalWorker = import ./formal-worker.nix { inherit pkgs; };
  # explorer's polars NIF (rustler_precompiled), the non-legacy-CPU build; its
  # sha256 is the one explorer's own checksum file pins. glibc floor 2.35.
  explorerNif = pkgs.fetchurl {
    url = "https://github.com/elixir-explorer/explorer/releases/download/v0.12.0/libexplorer-v0.12.0-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz";
    sha256 = "4315e0dcc03fdd48e4861c5ea02ccf3e65a0a7a2646fad0c57367d1c6eb68114";
  };

  # The SDK's terminal seam is also a Rustler precompiled dependency. Seed its
  # locked-package checksum explicitly: an ordinary derivation must not need
  # Rustler to reach GitHub during `bl deps compile`.
  ratatuiNif = pkgs.fetchurl {
    url = "https://github.com/mcass19/ex_ratatui/releases/download/v0.13.0/libex_ratatui-v0.13.0-nif-2.17-x86_64-unknown-linux-gnu.so.tar.gz";
    sha256 = "95a23a060aadc58adea3fefd724dc7bb8ad4aead3152fac0ee62f130fe510320";
  };

  # The checkout, as the build needs it. wry_webview (gtk/webkit, desktop only)
  # is left out of server products; the managed checkout SDK includes it.
  cleanDirectory = directory: omitted:
    lib.fileset.difference directory
      (lib.fileset.unions (map (name: lib.fileset.maybeMissing (directory + "/${name}")) omitted));
  srcFiles = lib.fileset.unions [
      ../bin
      (cleanDirectory ../priv [ "native" "z3" "formal" ".bl" "codegen.sources" "precompiled.term" "sdk-code.term" ])
      ../env.bl ../bl.lock
      ../scripts/prepare-release.bl
      ../scripts/produce-sdk.bl
      ../scripts/restore-producer.exs
      ../scripts/retain-producer.bl
      ../scripts/qualify-artifact-generation
      ../scripts/demo-artifact-production
      ../scripts/check-source-floor
      ../scripts/check-execution-history
      ../nix/android-native-contract.py
      ../tests/scripts/artifact-generation.bl
      (lib.fileset.unions (map (crate:
        cleanDirectory (../native + "/${crate}") [ "target" ".git" ".bl" ]) nativeCrates))
      (cleanDirectory ../packages/logic/native/formal_worker [ "target" ".git" ".bl" ])
      ../tools/drop/src ../tools/drop/Cargo.toml ../tools/drop/Cargo.lock
    ];
  src = lib.fileset.toSource { root = ../.; fileset = srcFiles; };
  # The producer checks prepared natives against their crate sources, but no
  # library byte comes from an optional crate: the library identity names the
  # producer tree without them (lazy_memo stays, as it does in libraryInputs).
  optionalCrates = builtins.filter (crate: crate != "lazy_memo") nativeCrates;
  librarySrc = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.difference srcFiles
      (lib.fileset.unions (map (crate: lib.fileset.maybeMissing (../native + "/${crate}")) optionalCrates));
  };

  setupTree = ''
      export HOME=$TMPDIR/home XDG_CACHE_HOME=$TMPDIR/home/.cache
      export BL_DAEMON=off LANG=C.UTF-8 ELIXIR_ERL_OPTIONS="+fnu"
      export BL_NATIVE_PROVIDER=nix BL_PREPARED_NATIVES=${natives}
      export BL_ARTIFACT_PLATFORM=${buildPlatform} BL_BIN=${drop-tools}/bin/drop-launcher
      export BL_CHECKOUT_PLATFORM=${buildCheckout}
      export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH=$TMPDIR/rp-cache
      export EXPLORER_USE_LEGACY_ARTIFACTS=false
      mkdir -p $HOME $XDG_CACHE_HOME/beam_lisp $RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH

      cp ${explorerNif} $RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/libexplorer-v0.12.0-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz
      cp ${ratatuiNif} $RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/libex_ratatui-v0.13.0-nif-2.17-x86_64-unknown-linux-gnu.so.tar.gz
      cp -r ${hexStore} $XDG_CACHE_HOME/beam_lisp/lib
      chmod -R u+w $XDG_CACHE_HOME/beam_lisp/lib

      # the writable working copy bin/bl builds inside (it links .bl/ + build/ into the tree)
      cp -r $src $TMPDIR/tree && chmod -R u+w $TMPDIR/tree
      cd $TMPDIR/tree
      # The closed Nix recipe bootstraps its producers directly. Ordinary
      # checkout entry instead selects the completed immutable SDK.
      cp bin/bl-producer bin/bl
      patchShebangs bin

      # the one native the boot itself needs (see release.yml "Bootstrap the native crates")
      mkdir -p priv/native
      for crate in ${toString nativeCrates}; do
        install -m755 ${natives}/$crate.so priv/native/$crate.so
      done
      mkdir -p packages/ui/android
      ${pkgs.python3}/bin/python3 nix/android-native-contract.py --root "$PWD" > packages/ui/android/native-contract.json

  '';
  workerFor = trace: import ./bounded-build.nix {
    inherit pkgs trace;
    memoryMiB = 6144;
    diskMiB = 32768;
    cpuCount = 4;
    commandManager = true;
  };
  worker = workerFor false;
  producerTools = [ erlang elixir pkgs.patchelf pkgs.binutils pkgs.unzip pkgs.git pkgs.gnutar pkgs.gzip pkgs.findutils ];
  # A layered image links its unit store to its library; read the library's own
  # directory, since the archive refuses links.
  previousUnits = if previousMetadata == null then null else
    builtins.storePath (previousMetadata.library or previousMetadata.image or (toString previousSdk))
      + "/unit-store";
  previousUnitArchive = if previousUnits != null
      && builtins.pathExists (previousUnits + "/unit-index.json")
    then import ./sdk-unit-archive.nix { inherit pkgs; units = previousUnits; }
    else null;

  producer = if previousUnits != null && builtins.pathExists (previousUnits + "/producer/unit-index.json")
    then import ./producer-product.nix { inherit pkgs; directory = previousUnits + "/producer"; }
    else null;

  dependencies = worker (pkgs.runCommand "beam-lisp-dependencies-1" {
    nativeBuildInputs = producerTools;
  } ''
    export HOME=$TMPDIR/home XDG_CACHE_HOME=$TMPDIR/home/.cache BL_DAEMON=off
    export LANG=C.UTF-8 ELIXIR_ERL_OPTIONS='+S 4:4 +SDcpu 2:2 +SDio 1:1'
    export BL_ROOT=/build/dependency-tool/lib/beam_lisp-0.1.0
    export BL_DEPENDENCY_SOURCE=${sources.dependencies}
    export BL_DEPENDENCY_NATIVE=${nativeProducts.products.lazy_memo}/lib/lazy_memo.so
    export RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH=$TMPDIR/rp-cache
    export EXPLORER_USE_LEGACY_ARTIFACTS=false
    mkdir -p "$HOME" "$XDG_CACHE_HOME/beam_lisp" "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH"
    cp ${explorerNif} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/libexplorer-v0.12.0-nif-2.15-x86_64-unknown-linux-gnu.so.tar.gz"
    cp ${ratatuiNif} "$RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH/libex_ratatui-v0.13.0-nif-2.17-x86_64-unknown-linux-gnu.so.tar.gz"
    cp -a ${hexStore} "$XDG_CACHE_HOME/beam_lisp/lib"
    chmod -R u+w "$XDG_CACHE_HOME/beam_lisp/lib"
    mkdir -p "$BL_ROOT"
    cd "$BL_ROOT"
    ${elixir}/bin/elixir ${../scripts/produce-dependencies.exs}
    mkdir -p "$out"
    cp -aL --no-preserve=ownership "$XDG_CACHE_HOME/beam_lisp/ebin" "$out/ebin"
  '');
  compiler = import ./compiler-product.nix {
    inherit previousPreparation;
    inherit pkgs erlang elixir dependencies;
    src = sources.compiler;
    checkoutPlatform = compilerPlatform;
    nativeProducts = compilerNatives;
    previousCompiler = if previousMetadata == null then null else builtins.storePath previousMetadata.compiler;
    previousSource = if previousMetadata == null then null else builtins.storePath previousMetadata.source;
    cacheCompatible = previousPlatform != null
      && previousPlatform.erlang == toString erlang
      && previousPlatform.elixir == toString elixir
      && previousMetadata.dependencies == toString dependencies;
  };

  # 3. Retain the native image. Portable ELF retargeting is an independent
  # requested product; ordinary SDK selection never forces it.
  native-image = workerFor true (pkgs.stdenv.mkDerivation {
    pname = "beam-lisp-sdk-library";
    version = "0.1.0";
    inherit src;
    nativeBuildInputs = producerTools;
    dontConfigure = true;
    dontFixup = true; # the drop is one opaque file

    buildPhase = ''
      sdk_phase_start() {
        sdk_phase_label=$1
        sdk_phase_started=$(date +%s%N)
      }
      sdk_phase_end() {
        local elapsed=$(( ($(date +%s%N) - sdk_phase_started) / 1000 ))
        printf 'SDK-SHELL-PHASE {"stage":"%s","elapsed-us":%s}\n' "$sdk_phase_label" "$elapsed"
      }
      sdk_phase_start setup
    '' + setupTree + ''
      sdk_phase_end
      runHook preBuild
      rm -rf "$XDG_CACHE_HOME/beam_lisp/ebin"
      cp -a --no-preserve=ownership ${dependencies}/ebin "$XDG_CACHE_HOME/beam_lisp/ebin"
      rm -rf priv/bootstrap/seed build .bl/lib/beam_lisp-0.1.0
      mkdir -p priv/bootstrap/seed build
      cp -a --no-preserve=ownership ${compiler}/seed/. priv/bootstrap/seed/
      # This worker already has the complete qualified floor. Host-only staging
      # would leave boot namespaces absent and trigger a second boot compiler.
      cp -a --no-preserve=ownership ${compiler}/seed/. build/
      # pinned z3, laid out as `bl install z3` leaves it
      mkdir -p priv/z3/bin
      cp ${z3Runtime}/bin/z3 ${z3Runtime}/bin/libz3.so priv/z3/bin/
      cp ${z3Runtime}/LICENSE.txt priv/z3/
      echo 7288c49a5bd6dbafd7b0b0d1f65956b91672da24b08f09242919af159be3418e > priv/z3/.fetched
      cp -a --no-preserve=ownership ${formalWorker} priv/formal
      chmod -R u+w priv/formal
      ${pkgs.python3}/bin/python3 - <<'FORMAL'
      import hashlib, json
      from pathlib import Path
      path = Path('priv/formal/artifact.json')
      original = path.read_bytes()
      metadata = json.loads(original)
      metadata.update(packaging='nix', producer_descriptor_sha256=hashlib.sha256(original).hexdigest(),
          z3=dict(path='../z3/bin/libz3.so', version='4.16.0',
                  sha256=hashlib.sha256(Path('priv/z3/bin/libz3.so').read_bytes()).hexdigest()))
      path.write_text(json.dumps(metadata, sort_keys=True) + '\n')
      FORMAL

      # The native SDK keeps its Nix-linked launcher.
      cp ${drop-tools}/bin/drop $TMPDIR/drop

      export BL_PRODUCTION_LAUNCHER=${drop-tools}/bin/drop-launcher
      export BL_PRODUCTION_PACKER=$TMPDIR/drop
      export BL_PRODUCTION_PAYLOAD=$TMPDIR/payload
      export BL_PRODUCTION_UNIT_STORE=$TMPDIR/unit-store
      ${lib.optionalString (previousUnitArchive != null) ''
        sdk_phase_start materialize-previous-units
        mkdir -p "$TMPDIR/previous-units"
        tar -xzf ${previousUnitArchive}/units.tar.gz -C "$TMPDIR/previous-units"
        export BL_PREVIOUS_UNIT_STORE="$TMPDIR/previous-units"
        # Parser frames are content/generation checked by the ordinary reader.
        # Seed parent startup as well as the later library child.
        if [ -d "$BL_PREVIOUS_UNIT_STORE/source-parts/parts" ]; then
          cp -a --no-preserve=ownership "$BL_PREVIOUS_UNIT_STORE/source-parts/parts" priv/parts
        fi
        sdk_phase_end
      ''}
      ${lib.optionalString (producer != null) ''
        sdk_phase_start materialize-producer
        mkdir -p "$TMPDIR/producer"
        tar -xzf ${producer}/producer.tar.gz -C "$TMPDIR/producer"
        export BL_PRODUCTION_CACHE="$TMPDIR/producer"
        sdk_phase_end
      ''}
      # Preparation, floor validation and assembly share one producer VM.
      sdk_phase_start producer
      export BL_SDK_SHARDS=${toString sdkShards}
      ${lib.optionalString sdkShardVerify "export BL_SDK_SHARD_VERIFY=1"}
      ./bin/bl --cold run scripts/produce-sdk.bl
      sdk_phase_end

      sdk_phase_start copy-sdk-library
      chmod -R u+w $TMPDIR/payload
      # The library only: nix/sdk-join.nix installs the natives, packs the
      # drop and writes the launchers, so a native edit never reruns this.
      mkdir -p "$out"
      cp -a --no-preserve=ownership "$TMPDIR/unit-store" "$out/unit-store"
      cp -a --reflink=auto --no-preserve=ownership "$TMPDIR/payload" "$out/payload"
      printf '%s\n' '${builtins.toJSON { version = 1; kind = "sdk-library"; inherit libraryIdentity; }}' > "$out/library.json"
      sdk_phase_end
      runHook postBuild
    '';

    installPhase = "true";
  });
  # SDK bytes depend on their producer inputs; command/coordinator recipes are
  # selection data. Provider-only edits can select the same qualified payload.
  #
  # The library (payload and unit store) depends on the mandatory lazy_memo
  # native only: units key on its build identity, and no library byte records
  # an optional native host. Its identity names lazy_memo, not the native set,
  # so a native edit reuses the previous library and reruns only the join.
  libraryInputs = {
    source = toString librarySrc;
    compiler = toString compiler;
    dependencies = toString dependencies;
    lazyMemo = toString nativeProducts.products.lazy_memo;
    executor = toString drop-tools;
    erlang = toString erlang;
    elixir = toString elixir;
    z3 = toString z3Runtime;
    formalWorker = toString formalWorker;
    explorer = toString explorerNif;
    terminal = toString ratatuiNif;
    toolchain = toString pkgs.path;
    recipe = builtins.readFile ./bl-drop.nix;
    unitArchive = builtins.readFile ./sdk-unit-archive.nix;
    producerRecipe = builtins.readFile ./producer-product.nix;
    worker = builtins.readFile ./bounded-build.nix;
  };
  libraryIdentity = builtins.hashString "sha256" (builtins.toJSON libraryInputs);
  assemblyIdentity = builtins.hashString "sha256" (builtins.toJSON (libraryInputs // {
    natives = toString natives;
    join = builtins.readFile ./sdk-join.nix;
  }));
  reuseAssembly = previousMetadata != null
    && (previousMetadata.assemblyIdentity or null) == assemblyIdentity;
  reuseLibrary = previousMetadata != null && previousMetadata ? library
    && (previousMetadata.libraryIdentity or null) == libraryIdentity;
  library = if reuseLibrary then builtins.storePath previousMetadata.library else native-image;
  joined = import ./sdk-join.nix {
    inherit pkgs library natives nativeCrates drop-tools buildCheckout coordinator
      compiler dependencies formalWorker src libraryIdentity;
  };
  image = if reuseAssembly then builtins.storePath previousMetadata.image else joined;
  portable = import ./portable-product.nix { inherit pkgs image; tools = drop-tools; };
  coordinator = import ./coordinator-runtime.nix {
    inherit pkgs;
    # The control plane boots a matching, already qualified runtime. Submitting
    # a target compiler build must never require building that target first.
    compiler = if previousMetadata == null then compiler else builtins.storePath previousMetadata.compiler;
    dependencies = if previousMetadata == null then dependencies else builtins.storePath previousMetadata.dependencies;
    source = if previousMetadata == null then src else builtins.storePath previousMetadata.source;
    # Extract data only: retain neither the predecessor's full image closure
    # nor a dependency on the target SDK. Missing/different generations parse.
    sourceParts = if previousMetadata == null then null else
      let parts = builtins.storePath previousMetadata.image + "/image/priv/parts";
      in if builtins.pathExists parts then builtins.path {
        path = parts;
        name = "beam-lisp-coordinator-parts";
      } else null;
    platform = buildCheckout;
  };
  selection = import ./sdk-selection.nix {
    inherit pkgs coordinator image assemblyIdentity;
    platform = buildCheckout;
  };
in
{ inherit drop-tools natives dependencies compiler coordinator producer;
  bl-drop = portable;
  sdk = selection;
  sdk-image = image;
}
