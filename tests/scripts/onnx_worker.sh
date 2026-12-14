#!/usr/bin/env bash
# A two-float Identity graph, opset 13. No model download or Python ONNX dependency.
set -eu
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
export EC_TEST_MODEL="$dir/id.onnx"
echo 'CAg6OAoQCgF4EgF5IghJZGVudGl0eRICaWRaDwoBeBIKCggIARIECgIIAmIPCgF5EgoKCAgBEgQKAggCQgIQDQ==' | base64 -d >"$EC_TEST_MODEL"
# Cast two pairs of word IDs to float logits. Positive minus negative is [1, 0].
export EC_TEST_LOGITS="$dir/logits.onnx" EC_TEST_WORDS="$dir/words.json"
echo 'CAg6hQEKJAoJaW5wdXRfaWRzEgZsb2dpdHMiBENhc3QqCQoCdG8YAaABAhIEY2FzdFobCglpbnB1dF9pZHMSDgoMCAcSCAoCCAIKAggCWiAKDmF0dGVudGlvbl9tYXNrEg4KDAgHEggKAggCCgIIAmIYCgZsb2dpdHMSDgoMCAESCAoCCAIKAggCQgIQDQ==' | base64 -d >"$EC_TEST_LOGITS"
echo '{"model":{"type":"WordLevel","vocab":{"[UNK]":0,"a":1,"b":2},"unk_token":"[UNK]"}}' >"$EC_TEST_WORDS"
cat >"$dir/test.ec" <<'EC'
(ns probe (:require [compute.model.onnx :as o]))
(def g (o/open-graph {:model-path (ec.sys/env "EC_TEST_MODEL") :force? true :ram-mb 1}))
(assert (:open (o/graph-info g)))
(def result (first (o/run-graph g [{:name "x" :dtype :f32 :shape [2] :data (ec.io.crypto/b64-decode "AACAPwAAAEA=")}])))
(assert (= "y" (:name result)))
(assert (= :f32 (:dtype result)))
(assert (= [2] (:shape result)))
(assert (= "AACAPwAAAEA=" (ec.io.crypto/b64-encode (:data result))))
(o/close-graph g)
(assert (false? (:open (o/graph-info g))))
(def session (o/open-session {:model-path (ec.sys/env "EC_TEST_LOGITS")
                              :tokenizer-path (ec.sys/env "EC_TEST_WORDS")
                              :force? true :ram-mb 1 :activation :raw}))
(assert (= [1.0 0.0] (o/score-pairs session "a" ["b" "a"])))
(o/close-session session)
EC
./bin/ec run "$dir/test.ec"
