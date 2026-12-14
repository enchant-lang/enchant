(ns compiler.targets.android
  "Android compilation targets supported by the Enchant JNI library.")

(def targets
  {"arm64-v8a" {:triple "aarch64-linux-android" :abi "arm64-v8a"}
   "x86_64" {:triple "x86_64-linux-android" :abi "x86_64"}})

(defn target
  "Resolve an APK ABI before compiling or packaging its native library."
  [abi]
  (or (get targets abi)
      (throw (ex-info (str "Unsupported Android ABI " abi) {:abi abi}))))
