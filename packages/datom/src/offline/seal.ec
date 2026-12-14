;; A sealed filesystem target is still not an application activation permit.
;; The root coordinator must verify its content-bound READY before publication.
(ns datom.offline.seal
 (:require [datom.offline.manifest :as manifest] [datom.offline.layout :as l]
           [datom.store.fjall]))
(defn- result! [value]
 (when (and (ec.core.types/tuple? value) (= 2 (ec.core.collections.tuple/size value)) (= :error (elem value 0)))
  (l/refuse! :offline-sealed-publication-refused)) value)
(defn target!
 "Require every declared engine closed, pin its flock, then permanently seal
  this job's target against native file writes and scoped engine opens."
 [scope spec]
 (BeamLisp.Env/assert_native_framework_execution!)
 (manifest/validate! spec)
 (result! (BeamLisp.Native.Datom.StoreFjall/fjall_offline_seal
            (:handle scope) (to-list (mapv :path (:stores spec))))))
(defn adopt!
 "Pin an existing published root AND its closed stores for independent
  reconciliation. No engine opens and no release/reacquire gap before sync."
 [scope published spec]
 (BeamLisp.Env/assert_native_framework_execution!)
 (manifest/validate! spec)
 (result! (BeamLisp.Native.Datom.StoreFjall/fjall_offline_adopt
            (:handle scope) (:handle published) (to-list (mapv :path (:stores spec))))))
(defn release!
 "Release held claims after publication/reconciliation. Accepted work cannot
  be released early; the job's target remains sealed until the job closes."
 [sealed]
 (BeamLisp.Env/assert_native_framework_execution!)
 (result! (BeamLisp.Native.Datom.StoreFjall/fjall_offline_release sealed)))
(defn metadata!
 "Create/reconcile only READY.json and .bl-generation while data stays sealed.
  Existing different bytes refuse; published metadata cannot be changed."
 [sealed ready generation]
 (BeamLisp.Env/assert_native_framework_execution!)
 (result! (BeamLisp.Native.Datom.StoreFjall/fjall_offline_metadata sealed ready generation)))
(defn publish!
 "Publish to a distinct sibling of the job, without overwriting. The native
  worker owns the seal through completion even if its BEAM caller dies. A
  timeout is an uncertain outcome: retain custody and reconcile the same path."
 [sealed destination]
 (BeamLisp.Env/assert_native_framework_execution!)
 (let [tag (ec.system.process/make-ref)
       accepted (result! (BeamLisp.Native.Datom.StoreFjall/fjall_offline_publish
                           sealed destination (ec.system.process/self) tag))]
  (when-not (= :accepted accepted) (l/refuse! :offline-sealed-publication-refused))
  (receive [reply-tag value] :when (= reply-tag tag)
   (result! value)
   (after 300000 (l/refuse! :offline-publication-uncertain)))))
