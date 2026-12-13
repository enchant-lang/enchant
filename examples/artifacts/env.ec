{:name "artifact-showcase"
 :paths ["src"]
 :tasks {:showcase {:run "showcase.bl" :doc "prepare an immutable native library and call its answer"}}
 :env {"BL_NATIVE_PROVIDER" "nix"}
 :build {:native ["runtime/extensions/*"]}}
