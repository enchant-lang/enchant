#!/usr/bin/env bash
set -euo pipefail

# Use a scratch directory so a failed comparison leaves the exact input
# and both judgments available to the CI artifact collector.
dir=${1:?supply a fresh output directory}
nanoda=${2:?supply the Nanoda 0.4.17 executable}
mkdir -p "$dir"
fixtures=tests/fixtures/lean
printf '%s  %s\n' 54da540afc53a1b21a0e535646466d6573bb52688bb18559b933e260234a18ab "$fixtures/nestedcompute.ndjson" | sha256sum -c -
printf '%s  %s\n' 13e92e288bec4c531d05794cafcf10c8d6905685e3d36623ccbfec3efe1e97b4 "$fixtures/nestedpairs.ndjson" | sha256sum -c -
printf '%s  %s\n' e370566ff0b61e0e13e72742d6909fd96d6f8de2d39abe994b2101c6490288d1 "$fixtures/garden.ndjson" | sha256sum -c -
printf '%s  %s\n' bfb32d401134121a63e78f18d4b1fffd70c922d5f058dcb91e8ddf19fd71b865 "$fixtures/branch.ndjson" | sha256sum -c -
printf '%s  %s\n' b4f343873de1cf461b3f7228b7f9607a6c652e450007458daa2e310c03a99d05 "$fixtures/diamond.ndjson" | sha256sum -c -
printf '%s  %s\n' e0e8f474f3c82cce1570dc17e3b277c154bfa98daf9e4f2d1ded729425ae9621 "$fixtures/look.ndjson" | sha256sum -c -
printf '%s  %s\n' 7f85a83587a00c6b50546ea1db2e3897b0fc050cbb9acd4311ed11f698df54d0 "$fixtures/largest.ndjson" | sha256sum -c -
printf '%s  %s\n' 142a267d137f953435adb73c40c4164f4430ddee8d4d896aa244c3dc73c2e06a "$fixtures/division.ndjson" | sha256sum -c -
printf '%s  %s\n' c9c92df037763a4fde68521f2d89cbbe579263fd758d8e3202f828647f070463 "$fixtures/project.ndjson" | sha256sum -c -
printf '%s  %s\n' bcf582024523bbde681a0520006ace34793807b2dc71274477ba01552f7e4a5e "$fixtures/wide.ndjson" | sha256sum -c -
printf '%s  %s\n' 3b464ff1e998cb8e83a4468410ed10f83d16413e2e125a639d717f27699561a2 "$fixtures/openprod.ndjson" | sha256sum -c -
printf '%s  %s\n' 1ccabaef5ba12c87bf0922cd2ec536ca509e63834fd4b56cfcb1b2612c64a974 "$fixtures/sparse.ndjson" | sha256sum -c -
printf '%s  %s\n' f03b5322a8a3831f97627a4b0cbb793aee69f6a1309635b086856fcb65fadde8 "$fixtures/universes.ndjson" | sha256sum -c -
printf '%s  %s\n' 657ebfb2c41e9d7418a84e0d1eafe1f3d281f8b716018db934b42783e06b9d18 "$fixtures/offsetbase.ndjson" | sha256sum -c -
unpack() {
  gzip -dc "$fixtures/$1.ndjson.gz" > "$dir/$1.ndjson"
  printf '%s  %s\n' "$2" "$dir/$1.ndjson" | sha256sum -c -
}
unpack notnegone bafa084b2caab63f661a1390329f740af43e053bb2549191d50205c624770578
unpack linear 2d2ded09b28192c327f14d87084f93c088511220cb58612463be25374043d15c
unpack normalize 9a6958d83785a08f86ebd984237cca12ecf2906e2885a500c7f80ddcc71feb5c
unpack hashnode 290f6c12b8faf3adab1c014c72aa75908ef660a4cb7b985f8b382cd064dea0dd
unpack memo a25d24bda46a3a624594d5f2357f030ed9e1a6079cd4e427e9432187c68c632f
unpack ordered aa089d102c358efefd1d7d8a982dbabd9ab3cdcd599ec2b8b75df41bea2ea1a0
unpack rename 425da9ec8c07bdd8cc850738a007ddb482ae6e3365bb9beec22d22e9108f7247
unpack guard 4c792c8475667abfc8bfb2690d6627e30cf1c2e5ca1e03d1c08f9a58f7cd0dd8
unpack head 761757a4b77d91fae1428450936a1eba56b84b78f405864018a7eaf509e95028
unpack congr 43fa7f417de0681e099e7bf85563ace35936b7a27a1afa7d32a32a2c3569bcc3
unpack equations 74b9527e18b335914b36fb97fe3f1e7620704b0300702454262b09fd68e28d75
unpack declared b15eb2e289192f4391ad6c616b3cf6f3729ea6684a84680aeacbfb2af979530f
unpack unique ddb0759c9c2bbe44336e46acd03cd692ae47b1ee2e19b930d7f5173bf4eefc9e
unpack digits c485e214dad8019c348d5570e3153eac52015974ce2c86e0387380caf8978c23
unpack cells c74b42ac4e2363db73bab2583f3b8d9be6d7005009fac1d13fb4b0161331512d
unpack allocator 0c737325099abd5b3ba66671377f9576b1c2c63eba17fa92792f94c1fcfcb6cb
unpack suffix 8aa6e4a96dd1eef8073c922b617262e9e14de30e4aad08372d25763bed6c141c
unpack meter a7cf52169db8555e1cadf7ced02ba4d8c2fd6441b7691a307161d52344d0cd89
unpack batch 2f88c18f60985af5282742f0e334ba79d8ae01081ab9c60ff942b2aa2950b514
unpack typing 3db5f7ee47eb86af3e7e4334c58b9dea789421b6b5f86f9cec674b6d31b6914d
printf '%s  %s\n' 42a17e8faed76b87c6ee48fc9463ff3a71a3828d413576c5aae21865e68d0f01 "$fixtures/holder.ndjson" | sha256sum -c -
unpack tally 401f027cb099da8ad21f3588e75ee6345d19b1f30980be830bf26b482d43e91f
unpack bill abb2cb0f7c18bf955ee18a369afda6d18beec809d3af4b1d1c914546486635ac
unpack price 6ff3b560e82c43ebdff6df6825d2eb19a463912642244170b698618f53a0c6d3
unpack slice 538a076bc2973ee6b3969c6a0f89f4350b23c98c7383c92baa9ee016946f354d
unpack results bf965001f4c7a19d5616be0118631d70ab0a361a6429a25953694273fb79615a
unpack pending 8e11c5a09cbe5dfc5cc7f82ee31046bf9d9914983fdae071ee3ebefc43ef0241
unpack reader 3e3151e7bf3773476db69e918eb1774efc184ebce6c45cdb30e110d6a53b8fea
unpack stack 174fbc812753f2ff87e31dfb9d741e66e5796760eefc4cae4250dbd21eda6cda
unpack edges c785f4941ec6c9e2c72b3091c836e455218929cd8fae90f09ab3272c9c398fa2
unpack erase 173da0a049d3de57a2e15c3fc9b404e84685bd7d1164496bd4db5b0c2b8ad5a5
unpack eta b65de5f37fcf193c84a31dc3c7ce8c4fb18861014afb76e0e46868c47ec05c53
unpack fixed 0f058fd2791f1e8228b7321d1ab8e6a084eff2e7cb939733d57c3568875ec389
unpack scan ef454ef306c29e73a0d765e4c19677192412aaefa6298996a7b98765ba9bd05b
unpack levelnames 86f07fc6e0d2675ab3f53dad47544e1effd1791d405403a2132e60635353a33d
unpack levelplan 829ab6bcb9b41703d6c174edd49106e672574a220cba52ba9d857cd86feb94d9
unpack levelsound d4fa31074c8c88a2cf32c222f52279f77e908cdc512e7854262b494595807e4f
unpack subarray cb45dcf1cdfc3e09ee446a72f2ed37da0a0d9ba1b09c37708d0465e6f3a093f9
unpack itermpost 7ffacce0c881b7151b5426808eea07635886e9e9c4d3a7a62d5c9c7503f568e5
unpack powdiv a2f9af199e3a3cfba300c116646515a0a2cda5e83aac7f82b7cab035410f18fc
unpack sqrt 97b4084931c86e44ca3e6aa6f4cc51705502a717b4dfc58c9788868448deddda
unpack buildlimit a7262e87b1ae38818566c2a6fbf5824f6155482dba0f5e325b96e409d942c855
unpack fork2 0343cd8c3d8379dd01d7b6bb1beec64f7ff808319466d57fc19d6817d2f52817
unpack min64 b908c7140e4efa351946c465fb2de9a0a8df59547156f4422b40d234085d2696
unpack decode2 008cf1d8a82e61e13570d8efe90eddefd3ee446598b868d1c3030a5db82eaabd
unpack encode12 ae62e567a4f7d53798ce051b2c45f1645d7a75d6bc7c1c8f80fe012705a52b4f
unpack add-semiring 870d65626614ff1cf3976c315fb07aa227212c879aeae14fc348dfe8b8b4a162
unpack grind-deep 1158914718a27df0c073c74ef5c7e8d5542e37f77fe12c1212957c164b4dd38f
unpack repr-deep fb7861e9ea645bb604b61f49fb4f05c81930dc64dcc7acb375214958eef285c1
cat "$dir/normalize.ndjson" >"$dir/transfer.ndjson"
gzip -dc "$fixtures/transfer.tail.gz" >>"$dir/transfer.ndjson"
printf '%s  %s\n' 0ac98906ad89d73d6ff1ec3f4a7fa9a7794331183000c143ee9d6076e00557e2 "$dir/transfer.ndjson" | sha256sum -c -
cat "$dir/transfer.ndjson" >"$dir/tree.ndjson"
gzip -dc "$fixtures/tree.tail.gz" >>"$dir/tree.ndjson"
printf '%s  %s\n' e643ed5df0f95aa8495fc0be74ba890217ed1d5591eeb694342a135a89bced0a "$dir/tree.ndjson" | sha256sum -c -
# Each worker owns its audit logs and mutations. Wait for every verdict
# before invoking Nanoda so an incomplete file cannot enter the comparison.
groups=(core algebra strings counterexamples omega subarray typing structures machine family)
pids=()
for group in "${groups[@]}"; do
  if [[ "$group" == machine || "$group" == family ]]; then
    ./bin/ec run "examples/proof/$group.ec" -- "$dir" >"$dir/enchant-$group.log" 2>&1 &
  else
    ./bin/ec run tests/scripts/lean_differential.ec -- "$dir" "$group" >"$dir/enchant-$group.log" 2>&1 &
  fi
  pids+=("$!")
done
failed=0
: >"$dir/enchant.log"
for i in "${!pids[@]}"; do
  wait "${pids[$i]}" || failed=1
  cat "$dir/enchant-${groups[$i]}.log" | tee -a "$dir/enchant.log"
done
test "$failed" = 0

positive() {
  local name=$1 config=$2 count=$3 source_dir=${4:-$fixtures}
  "$nanoda" "$fixtures/$config.json" <"$source_dir/$name.ndjson" >"$dir/$name.log" 2>&1
  grep -Fx "Checked $count declarations with no errors" "$dir/$name.log"
}

negative() {
  local name=$1 expected=$2 config=${3:-list} status=0
  "$nanoda" "$fixtures/$config.json" <"$dir/$name.ndjson" >"$dir/$name.log" 2>&1 || status=$?
  # Nanoda reports these judgments through Rust assertions. Never accept
  # a parsing failure, unrelated panic or killed process as a rejection.
  test "$status" = 101
  grep -F 'panicked at src/tc.rs:' "$dir/$name.log"
  grep -Fx "assertion failed: $expected" "$dir/$name.log"
}

./bin/ec run examples/proof/reconstruction.ec -- "$dir" | tee "$dir/reconstruction.log"
printf '%s  %s\n' d736f9693e8654f6b63e77bc5310badc28106a530b2e2c4de63328b0bd90b97d "$dir/modus.ndjson" | sha256sum -c -
./bin/ec run examples/proof/linear.ec -- "$dir" | tee "$dir/linear.log"
printf '%s  %s\n' f0a1b016f6af72846342b30c907c3a35de15183caae619b963946b80b511864d "$dir/transitive.ndjson" | sha256sum -c -
positive transitive transitive 745 "$dir"
negative bad-transitive "self.def_eq(u, v)" transitive
negative bad-weight "self.def_eq(u, v)" transitive
./bin/ec run examples/proof/normalize.ec -- "$dir" | tee "$dir/normalize.log"
printf '%s  %s\n' ecdabb59578dad12a190347594f32b9405d8247cbce593c533fc302d9475b799 "$dir/round.ndjson" | sha256sum -c -
positive round normalize 763 "$dir"
negative bad-round "self.def_eq(u, v)" normalize
./bin/ec run examples/proof/affine.ec -- "$dir" | tee "$dir/affine.log"
printf '%s  %s\n' f1a9db0b6f667fd7eeb664d4edd671fc923324cfd599c012fd987323ee0df85f "$dir/original.ndjson" | sha256sum -c -
positive original normalize 801 "$dir"
negative bad-original "self.def_eq(u, v)" normalize
./bin/ec run examples/proof/live_affine.ec -- "$dir" | tee "$dir/live-affine.log"
printf '%s  %s\n' 0065ea06eee519c6c967feb6316168f9054cf331a331cbac51744978dcdedf4e "$dir/live-bound.ndjson" | sha256sum -c -
positive live-bound normalize 801 "$dir"
printf '%s  %s\n' adf2a98b1a610cee917256872cd7deef09c03e5499569f29d575159f03274a6b "$dir/machine.ndjson" | sha256sum -c -
printf '%s  %s\n' 757221ebc8f3c37fe5a8b132e00eee1223deae4e2a7e2d75f10142515bebd2c8 "$dir/bad-machine.ndjson" | sha256sum -c -
positive machine tree 1944 "$dir"
negative bad-machine "self.def_eq(u, v)" tree
printf '%s  %s\n' b2f1137ad9acc9b4a375fba80f868c81b75ecded109577400791425c2be8f5b6 "$fixtures/program.ndjson" | sha256sum -c -
./bin/ec run examples/proof/program.ec -- "$dir" | tee "$dir/program.log"
printf '%s  %s\n' 32989c89b5742516ade81232572b8fb796dee3b8a9c3107f0a6d69f7d3cdd227 "$dir/restored.ndjson" | sha256sum -c -
positive restored restored 106 "$dir"
negative bad-restored "self.def_eq(u, v)" restored
printf '%s  %s\n' ca35ce8a845558469bc1177ab3afe7bda8a501eeff0a16c4e74846cfb1371d77 "$dir/observed.ndjson" | sha256sum -c -
positive observed observed 106 "$dir"
negative bad-observed "self.def_eq(u, v)" observed
positive modus modus 1 "$dir"
negative bad-modus "self.def_eq(u, v)" modus
positive offset offset 33 "$dir"
negative bad-offset "self.def_eq(u, v)" offset
positive reverse list 41
positive variant list 41 "$dir"
printf '%s  %s\n' 9a1b7d64cfbaf17758c7384e25d2794268516a6aaa636bfd3d2aae4a9e202f3e "$fixtures/fieldless.ndjson" | sha256sum -c -
printf '%s  %s\n' 5e87b6f27c9a83a9fc09d7964d3071e56e867b0238fd48a32ffd3e46a3a9f6a9 "$dir/bad-fieldless.ndjson" | sha256sum -c -
positive fieldless fieldless 12
negative bad-fieldless "self.def_eq(u, v)" fieldless
positive functions functions 60
positive rawle rawle 24
positive poly poly 262
positive largest largest 206
positive sqrt sqrt 1534 "$dir"
positive buildlimit buildlimit 672 "$dir"
positive fork2 fork2 909 "$dir"
positive min64 min64 332 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/min64.ndjson" "$dir/min64-audit.jsonl" "$dir/min64.log" | tee "$dir/min64-inventory.json"
positive wide wide 197
positive nestedcompute nestedcompute 26
negative bad-nestedcompute "self.def_eq(u, v)" nestedcompute
positive nestedpairs nestedpairs 21
negative bad-nestedpairs "self.def_eq(u, v)" nestedpairs
positive look look 4
negative bad-look "self.def_eq(u, v)" look
positive diamond diamond 48
negative bad-diamond "self.def_eq(u, v)" diamond
positive branch branch 49
negative bad-branch "self.def_eq(u, v)" branch
negative bad-field "self.def_eq(u, v)" branch
positive garden garden 26
negative bad-garden "self.def_eq(u, v)" garden
negative swapped-garden "self.def_eq(u, v)" garden
positive openprod openprod 30
positive sparse sparse 144
positive universes universes 2
negative bad-universes "self.def_eq(u, v)" universes
negative bad-sparse "self.def_eq(u, v)" sparse
negative bad-product "self.def_eq(u, v)" openprod
negative bad-wide "self.def_eq(u, v)" wide
./bin/ec run examples/proof/inventory.ec -- "$dir/fork2.ndjson" "$dir/fork2-audit.jsonl" "$dir/fork2.log" | tee "$dir/fork2-inventory.json"
negative bad-fork "self.def_eq(u, v)" fork2
positive notnegone notnegone 616 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/notnegone.ndjson" "$dir/notnegone-audit.jsonl" "$dir/notnegone.log" | tee "$dir/notnegone-inventory.json"
negative wrong-complement "self.def_eq(u, v)" notnegone
printf '%s  %s\n' 30580d86ab0e96a529c8a31e19bc695f2b9ac9f3f6565e0e2746790dc6b37776 "$fixtures/native-list.ndjson" | sha256sum -c -
positive native-list native-list 87
./bin/ec run examples/proof/inventory.ec -- "$fixtures/native-list.ndjson" "$dir/native-list-audit.jsonl" "$dir/native-list.log" | tee "$dir/native-list-inventory.json"
negative bad-native-list "self.def_eq(u, v)" native-list
positive hashnode hashnode 66 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/hashnode.ndjson" "$dir/hashnode-audit.jsonl" "$dir/hashnode.log" | tee "$dir/hashnode-inventory.json"
negative bad-hashnode "self.def_eq(u, v)" hashnode
positive memo memo 134 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/memo.ndjson" "$dir/memo-audit.jsonl" "$dir/memo.log" | tee "$dir/memo-inventory.json"
negative bad-memo "self.def_eq(u, v)" memo
positive ordered ordered 122 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/ordered.ndjson" "$dir/ordered-audit.jsonl" "$dir/ordered.log" | tee "$dir/ordered-inventory.json"
negative bad-ordered "self.def_eq(u, v)" ordered
positive rename rename 598 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/rename.ndjson" "$dir/rename-audit.jsonl" "$dir/rename.log" | tee "$dir/rename-inventory.json"
negative bad-rename "self.def_eq(u, v)" rename
positive guard guard 461 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/guard.ndjson" "$dir/guard-audit.jsonl" "$dir/guard.log" | tee "$dir/guard-inventory.json"
negative bad-guard "self.def_eq(u, v)" guard
positive head head 570 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/head.ndjson" "$dir/head-audit.jsonl" "$dir/head.log" | tee "$dir/head-inventory.json"
negative bad-head "self.def_eq(u, v)" head
positive congr congr 597 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/congr.ndjson" "$dir/congr-audit.jsonl" "$dir/congr.log" | tee "$dir/congr-inventory.json"
negative bad-congr "self.def_eq(u, v)" congr
positive equations equations 658 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/equations.ndjson" "$dir/equations-audit.jsonl" "$dir/equations.log" | tee "$dir/equations-inventory.json"
negative bad-equations "self.def_eq(u, v)" equations
printf '%s  %s\n' ae9dda4f50a1076d6430ecad6bcd0f750bc12d958db9f19b0b7b19b40c58c636 "$dir/token.ndjson" | sha256sum -c -
printf '%s  %s\n' c5cc33c7be2837a7721485e1b5e3dc94d98ce26f8aea2f2587681d9a4e0b7727 "$dir/bad-token.ndjson" | sha256sum -c -
printf '%s  %s\n' 21917be88ba6c76f1a4e9ff95fd72fe07c3e911025c4ef1f8796ff734b5299e4 "$fixtures/rii.ndjson" | sha256sum -c -
printf '%s  %s\n' 066fba3695aa64ca2d2533b535be0eb92bff665d55734a89838106807ee39411 "$dir/range.ndjson" | sha256sum -c -
printf '%s  %s\n' c95a790704c02a7c0bc97a5745682c85b272bcc331da2c017262c2a7b2fb1945 "$dir/bad-range.ndjson" | sha256sum -c -
positive rii rii 3
positive range declared 568 "$dir"
negative bad-range "self.def_eq(u, v)" declared
positive token declared 568 "$dir"
negative bad-token "self.def_eq(u, v)" declared
positive declared declared 567 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/declared.ndjson" "$dir/declared-audit.jsonl" "$dir/declared.log" | tee "$dir/declared-inventory.json"
negative bad-declared "self.def_eq(u, v)" declared
positive unique unique 652 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/unique.ndjson" "$dir/unique-audit.jsonl" "$dir/unique.log" | tee "$dir/unique-inventory.json"
negative bad-unique "self.def_eq(u, v)" unique
negative bad-registry "self.def_eq(u, v)" unique
positive digits digits 386 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/digits.ndjson" "$dir/digits-audit.jsonl" "$dir/digits.log" | tee "$dir/digits-inventory.json"
negative bad-digits "self.def_eq(u, v)" digits
positive cells cells 284 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/cells.ndjson" "$dir/cells-audit.jsonl" "$dir/cells.log" | tee "$dir/cells-inventory.json"
negative bad-cells "self.def_eq(u, v)" cells
positive allocator allocator 203 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/allocator.ndjson" "$dir/allocator-audit.jsonl" "$dir/allocator.log" | tee "$dir/allocator-inventory.json"
negative bad-allocator "self.def_eq(u, v)" allocator
positive suffix suffix 92 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/suffix.ndjson" "$dir/suffix-audit.jsonl" "$dir/suffix.log" | tee "$dir/suffix-inventory.json"
negative bad-suffix "self.def_eq(u, v)" suffix
positive meter meter 606 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/meter.ndjson" "$dir/meter-audit.jsonl" "$dir/meter.log" | tee "$dir/meter-inventory.json"
negative bad-meter "self.def_eq(u, v)" meter
positive batch batch 373 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/batch.ndjson" "$dir/batch-audit.jsonl" "$dir/batch.log" | tee "$dir/batch-inventory.json"
negative bad-batch "self.def_eq(u, v)" batch
positive typing typing 531 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/typing.ndjson" "$dir/typing-audit.jsonl" "$dir/typing.log" | tee "$dir/typing-inventory.json"
negative bad-typing "self.def_eq(u, v)" typing
positive holder holder 5
./bin/ec run examples/proof/inventory.ec -- "$fixtures/holder.ndjson" "$dir/holder-audit.jsonl" "$dir/holder.log" | tee "$dir/holder-inventory.json"
negative bad-holder "self.def_eq(u, v)" holder
negative wrong-holder "self.def_eq(u, v)" holder
positive tally tally 133 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/tally.ndjson" "$dir/tally-audit.jsonl" "$dir/tally.log" | tee "$dir/tally-inventory.json"
negative bad-tally "self.def_eq(u, v)" tally
positive bill bill 135 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/bill.ndjson" "$dir/bill-audit.jsonl" "$dir/bill.log" | tee "$dir/bill-inventory.json"
negative bad-bill "self.def_eq(u, v)" bill
positive price price 194 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/price.ndjson" "$dir/price-audit.jsonl" "$dir/price.log" | tee "$dir/price-inventory.json"
negative bad-price "self.def_eq(u, v)" price
positive slice slice 860 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/slice.ndjson" "$dir/slice-audit.jsonl" "$dir/slice.log" | tee "$dir/slice-inventory.json"
negative bad-slice "self.def_eq(u, v)" slice
positive results results 534 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/results.ndjson" "$dir/results-audit.jsonl" "$dir/results.log" | tee "$dir/results-inventory.json"
negative bad-results "self.def_eq(u, v)" results
positive pending pending 152 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/pending.ndjson" "$dir/pending-audit.jsonl" "$dir/pending.log" | tee "$dir/pending-inventory.json"
negative bad-pending "self.def_eq(u, v)" pending
positive reader reader 122 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/reader.ndjson" "$dir/reader-audit.jsonl" "$dir/reader.log" | tee "$dir/reader-inventory.json"
negative bad-reader "self.def_eq(u, v)" reader
positive stack stack 162 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/stack.ndjson" "$dir/stack-audit.jsonl" "$dir/stack.log" | tee "$dir/stack-inventory.json"
negative bad-stack "self.def_eq(u, v)" stack
positive edges edges 137 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/edges.ndjson" "$dir/edges-audit.jsonl" "$dir/edges.log" | tee "$dir/edges-inventory.json"
negative bad-edges "self.def_eq(u, v)" edges
positive erase erase 666 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/erase.ndjson" "$dir/erase-audit.jsonl" "$dir/erase.log" | tee "$dir/erase-inventory.json"
negative bad-erase "self.def_eq(u, v)" erase
positive eta eta 585 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/eta.ndjson" "$dir/eta-audit.jsonl" "$dir/eta.log" | tee "$dir/eta-inventory.json"
negative bad-eta "self.def_eq(u, v)" eta
positive fixed fixed 158 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/fixed.ndjson" "$dir/fixed-audit.jsonl" "$dir/fixed.log" | tee "$dir/fixed-inventory.json"
negative bad-fixed "self.def_eq(u, v)" fixed
positive scan scan 123 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/scan.ndjson" "$dir/scan-audit.jsonl" "$dir/scan.log" | tee "$dir/scan-inventory.json"
negative bad-scan "self.def_eq(u, v)" scan
negative bad-reuse "self.def_eq(u, v)" scan
positive levelnames levelnames 439 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/levelnames.ndjson" "$dir/levelnames-audit.jsonl" "$dir/levelnames.log" | tee "$dir/levelnames-inventory.json"
negative bad-levelnames "self.def_eq(u, v)" levelnames
./bin/ec run examples/proof/named_bound.ec -- "$dir" | tee "$dir/named-bound.log"
printf '%s  %s\n' 39310606587bc0563c3e50a343026f77131ecbc9664df72d1177f2ff8ed3bc1d "$dir/named-bound.ndjson" | sha256sum -c -
positive named-bound named-bound 440 "$dir"
negative bad-named-bound "self.def_eq(u, v)" named-bound
positive levelplan levelplan 396 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/levelplan.ndjson" "$dir/levelplan-audit.jsonl" "$dir/levelplan.log" | tee "$dir/levelplan-inventory.json"
negative bad-levelplan "self.def_eq(u, v)" levelplan
./bin/ec run examples/proof/partition.ec -- "$dir" | tee "$dir/partition.log"
printf '%s  %s\n' 94bcf393372ea86da74ecb96ccfe3f910264e2fba09efa3bcf979dcea151b085 "$dir/bound.ndjson" | sha256sum -c -
positive bound bound 397 "$dir"
negative bad-bound "self.def_eq(u, v)" bound
positive levelsound levelsound 351 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/levelsound.ndjson" "$dir/levelsound-audit.jsonl" "$dir/levelsound.log" | tee "$dir/levelsound-inventory.json"
negative bad-lookup "self.def_eq(u, v)" levelsound
negative bad-levelsound "self.def_eq(u, v)" levelsound
positive subarray subarray 1637 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/subarray.ndjson" "$dir/subarray-audit.jsonl" "$dir/subarray.log" | tee "$dir/subarray-inventory.json"
negative bad-subarray "self.def_eq(u, v)" subarray
positive itermpost itermpost 515 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/itermpost.ndjson" "$dir/itermpost-audit.jsonl" "$dir/itermpost.log" | tee "$dir/itermpost-inventory.json"
negative bad-itermpost "self.def_eq(u, v)" itermpost
positive powdiv powdiv 1629 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/powdiv.ndjson" "$dir/powdiv-audit.jsonl" "$dir/powdiv.log" | tee "$dir/powdiv-inventory.json"
negative bad-powdiv "self.def_eq(u, v)" powdiv
positive decode2 decode2 1860 "$dir"
positive encode12 encode12 1533 "$dir"
./bin/ec run examples/proof/inventory.ec -- "$dir/encode12.ndjson" "$dir/encode12-audit.jsonl" "$dir/encode12.log" | tee "$dir/encode12-inventory.json"
negative bad-encoder "self.def_eq(u, v)" encode12
./bin/ec run examples/proof/inventory.ec -- "$dir/decode2.ndjson" "$dir/decode2-audit.jsonl" "$dir/decode2.log" | tee "$dir/decode2-inventory.json"
./bin/ec run examples/proof/inventory.ec -- "$dir/buildlimit.ndjson" "$dir/buildlimit-audit.jsonl" "$dir/buildlimit.log" | tee "$dir/buildlimit-inventory.json"
negative bad-limit "self.def_eq(u, v)" buildlimit
positive add-semiring add-semiring 889 "$dir"
negative bad-semiring 'self.def_eq(u, v)' add-semiring
positive grind-deep grind-deep 37 "$dir"
positive repr-deep repr-deep 502 "$dir"
negative deep-wrong 'self.def_eq(u, v)' grind-deep
./bin/ec run examples/proof/inventory.ec -- "$dir/sqrt.ndjson" "$dir/sqrt-audit.jsonl" "$dir/sqrt.log" | tee "$dir/sqrt-inventory.json"
./bin/ec run examples/proof/inventory.ec -- "$fixtures/largest.ndjson" "$dir/largest-audit.jsonl" "$dir/largest.log" | tee "$dir/largest-inventory.json"
negative shifted 'self.def_eq(u, v)' largest
negative badpoly 'self.def_eq(u, v)' poly
negative falsele 'self.def_eq(u, v)' rawle
positive prime prime 695
positive primitives primitives 41
positive division division 192
negative wrong-remainder 'self.def_eq(u, v)' division
negative value 'self.def_eq(u, v)'
negative type 'self.def_eq(u, v)'
negative levelParams 'self.ctx.all_uparams_defined(l, declar_info.uparams)'
negative wrong-number 'self.def_eq(u, v)' truncated

# The extension may assume canonical arithmetic. Record disagreements
# on modified definitions separately from required joint rejections.
extension_negative() {
  local name=$1 config=$2 count=$3 status=0
  "$nanoda" "$fixtures/$config.json" <"$dir/$name.ndjson" >"$dir/$name.log" 2>&1 || status=$?
  if [[ "$status" = 0 ]]; then
    grep -Fxq "Checked $count declarations with no errors" "$dir/$name.log"
    echo "::warning::Nanoda accepted $name with its natural-number extension. Enchant rejected it."
  else
    test "$status" = 101
    grep -F 'panicked at src/tc.rs:' "$dir/$name.log"
    grep -Fx 'assertion failed: self.def_eq(u, v)' "$dir/$name.log"
  fi
}
extension_negative projection-sub truncated 31
extension_negative projection-div division 192
extension_negative projection-mod division 192
extension_negative missing-increment division 192

# Constructor-only controls check the same changes without relying on
# the reference checker's assumptions about primitive names.
./bin/ec run tests/scripts/lean_unary.ec -- "$dir" | tee "$dir/unary.log"
printf '%s  %s\n' \
  5f3e4ce064625ba5e2f6db43cdcea4e147297166569ab8f2d3bf338932224b00 "$dir/unary-truncated.ndjson" \
  4d58af30e2f957576fbc259e94668555b925d39eb07f0671cb246fa0eb620c6c "$dir/unary-projection-sub.ndjson" \
  0d267d73352e71dbe8ddc0441400a971c78dd4db1b9914ec0ea7e1a3e7e6f2c1 "$dir/unary-division.ndjson" \
  e9508c005e77b7afe01fa157e42cb6099cdeb7012fda0894d14d37ac89f09782 "$dir/unary-projection-div.ndjson" \
  9ca03d69123c3cdb423df8c71c34739d7719e7b2b298a5d529b41ceda6897b0b "$dir/unary-projection-mod.ndjson" \
  40c103d58e7faf6cf90afb3b314e46696beb0e91c9904fe06e4c250018ea4dca "$dir/unary-missing-increment.ndjson" | sha256sum -c -
positive unary-truncated unary 31 "$dir"
positive unary-division unary 192 "$dir"
negative unary-projection-sub "self.def_eq(u, v)" unary
negative unary-projection-div "self.def_eq(u, v)" unary
negative unary-projection-mod "self.def_eq(u, v)" unary
negative unary-missing-increment "self.def_eq(u, v)" unary

status=0
"$nanoda" "$fixtures/missing.json" <"$fixtures/missing.ndjson" >"$dir/missing.log" 2>&1 || status=$?
test "$status" = 1
grep -Fx 'Error: export file declares unpermitted axiom "sorryAx"' "$dir/missing.log"

positive project project 10
for name in project-81 project-88; do
  status=0
  "$nanoda" "$fixtures/project.json" <"$dir/$name.ndjson" >"$dir/$name.log" 2>&1 || status=$?
  test "$status" = 101
  grep -F 'panicked at src/tc.rs:' "$dir/$name.log"
  grep -Fx 'infer_proj prop' "$dir/$name.log"
done
