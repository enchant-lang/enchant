(ns ec.api.session-test
  (:require [credential.session :as s] [credential.store :as store]
            [ec.core.time.clock :as clock]))

(let [dir (str (ec.sys/tmp-dir) "/session-" (ec.sys/pid) "-" (ec.sys/unique-id))
      c (s/open {:service :google :account-id "example" :store (store/store-file dir)
                 :clock (clock/virtual 100000)})
      fresh {:access "owner" :expires-at-ms 200000}
      renew (fn [_]
              ;; Interleave Settings while the provider is resolving.
              (assert (= 2 (:version (s/replace! c 1 fresh))))
              {:ok {:access "slow" :expires-at-ms 200000}})]
  (try
    (assert (= :not-connected (:error (s/access! c))))
    (assert (= 1 (:version (s/replace! c 0 {:access "old" :expires-at-ms 1}))))
    (assert (= :stale-grant (:error (s/access! (assoc c :strategy {:renew! renew})))))
    (assert (= "owner" (get-in (s/access! c) [:ok :access])))
    (clock/advance! (:clock c) 100000)
    (let [next (s/access! (assoc c :strategy {:renew! (fn [_] {:ok {:access "new"}})}))]
      (assert (= "new" (get-in next [:ok :access])))
      (assert (= 3 (s/version c))))
    (finally (ec.io.files/rm-rf dir))))
