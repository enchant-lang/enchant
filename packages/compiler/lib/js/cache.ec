; Checked ANF reuse for the certified finite lexical profile. Full linking and
; actor/native audits still run; arbitrary macros retain the ordinary compiler.
; Experimental opt-in: measured disk validation currently costs more than direct
; compilation for the finite lexical profile. Do not tax normal builds.
(ns js.cache (:require [vm.shared :as shared]))
(def FORMAT "bl-js-checked-anf-2")
(defn- digest [value]
 (Base/encode16 (crypto/hash :sha256 value) (list (tuple :case :lower))))
(defn- portable? [value depth]
 (and (< depth 128)
  (cond
   (ec.core.types/tuple? value) (every? (fn [v] (portable? v (inc depth))) (ec.core.collections.tuple/to-list value))
   (ec.core.types/list? value) (every? (fn [v] (portable? v (inc depth))) value)
   (ec.core.types/map? value) (every? (fn [pair] (and (portable? (elem pair 0) (inc depth)) (portable? (elem pair 1) (inc depth)))) (maps/to_list value))
   :else (or (number? value) (string? value) (ec.core.types/atom? value)))))
(defn key-for [prepared options]
 (when (and (:cache-eligible? prepared) (not (:check-node options))
            (= "on" (System/get_env "BL_JS_CACHE")))
  (let [source (:source prepared)]
   (when (shared/shareable-source? source)
    (when-let [authority (BeamLisp.AOT/local_package_authority)]
     (digest (ec.data.bytes/term-encode [FORMAT (:path prepared) source authority
               (BeamLisp.AOTCache/compiler_key)
               (BeamLisp.Loader/namespace_context (:ns prepared))])))))))
(defn- path-for [key]
 (str (or (System/get_env "XDG_CACHE_HOME") (str (System/get_env "HOME") "/.cache"))
      "/beam_lisp/js-anf/" FORMAT "/" key ".term"))
(defn reset-stats! [] (Process/put :bl_js_anf_cache {:hits 0 :misses 0 :declined 0}) :ok)
(defn stats [] (or (Process/get :bl_js_anf_cache) {:hits 0 :misses 0 :declined 0}))
(defn note! [kind] (Process/put :bl_js_anf_cache (update (stats) kind inc)) :ok)
(defn fetch [key]
 (when key
  (try
   (let [path (path-for key) size (:size (File/stat! path))]
    (when (and (> size 2) (< size 8388608))
     (let [bytes (File/read! path)]
      ;; Our writer never compresses; decline compressed external-term bombs.
      (when (and (< (ec.str/byte-size bytes) 8388608) (not= 80 (binary/at bytes 1)))
       (let [envelope (BeamLisp.Env/decode_data_term! bytes (list :safe)) product (:product envelope)]
        (when (and (= FORMAT (:format envelope)) (= key (:key envelope))
                   (map? product) (vector? (:defs product)) (string? (:ns product))
                   (portable? product 0)
                   (= (:sha256 envelope) (digest (ec.data.bytes/term-encode product)))) product))))))
   (catch _ nil))))
(defn store! [key product]
 (when (and key (portable? product 0))
  (let [path (path-for key) stage (str path "." (System/pid) "-" (System/unique_integer (list :positive)))
        bytes (ec.data.bytes/term-encode {:format FORMAT :key key :product product
                                     :sha256 (digest (ec.data.bytes/term-encode product))})]
   (when (< (ec.str/byte-size bytes) 8388608)
    (try
     (File/mkdir_p! (Path/dirname path))
     (File/write! stage bytes)
     (File/rename! stage path)
     (catch _ nil)
     (finally (File/rm stage))))))
 product)
