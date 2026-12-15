# Process and reactive checks that can run without a browser or physical GPU.
{ pkgs, enchant }:
let
  tests = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../bin/ec ../tests/ec/runtime ../tests/ec/reactive
    ];
  };
in pkgs.runCommand "datom-runtime" {} ''
  set -eo pipefail
  export HOME="$TMPDIR" ENCHANT_NATIVE_BIN=${enchant}/bin/enchant-native
  cp -r ${enchant}/share/enchant-native/. ${tests}/. .
  chmod -R u+w .
  patchShebangs bin/ec
  ./bin/ec test \
    tests/ec/runtime/{distributed_cluster,distributed_time_travel,self_healing_immune,auto_placement_and_federated_gpu,gpu_daemon_and_sharded_cluster}_test.ec \
    tests/ec/reactive/{local_first_sync,dbsp_and_choreography,unified_image_dbsp_lens}_test.ec \
    tests/ec/runtime/{gpu_live_dom_and_mpk_daemon,mpk_gpu_zero_copy,table_take}_test.ec | tee "$out"
''
