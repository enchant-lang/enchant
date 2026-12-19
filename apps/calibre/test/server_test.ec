(ns calibre.server-test
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.formats.plumber :as plumber]
            [calibre.server.auth :as srv-auth]
            [calibre.server.http :as srv]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(let [l (store/open-library! :memory {:name "Server Test Library"})
      epub-r (plumber/convert-bytes :md :epub "# Deep Space\n\n## Ch 1\n\nNavigating hyperspace beacons.\n")
      b1 (lib/add-book! l {:title "Deep Space" :authors ["Iain M. Banks"] :tags ["SciFi" "Culture"] :rating 10}
                        {:formats {"EPUB" (:bytes epub-r)} :cover "COVER1"})
      b2 (lib/add-book! l {:title "Children's Fables" :authors ["Aesop"] :tags ["Kids"] :rating 8}
                        {:formats {"EPUB" (:bytes epub-r)}})
      _ (lib/index-book-text! l (:id b1) "EPUB" "Navigating hyperspace beacons across the Culture.")
      _ (lib/set-virtual-library! l "KidsOnly" "tags:=Kids")
      auth-st (srv-auth/create-auth-store {:require-auth? true})
      _ (srv-auth/add-user! auth-st {:username "admin" :password "secret" :write? true :virtual-library nil})
      _ (srv-auth/add-user! auth-st {:username "kid" :password "kids123" :write? false :virtual-library "KidsOnly"})
      admin-tok (srv-auth/issue-token auth-st (srv-auth/verify-credentials auth-st "admin" "secret"))
      kid-tok   (srv-auth/issue-token auth-st (srv-auth/verify-credentials auth-st "kid" "kids123"))
      handle (srv/start-server! l {:host "127.0.0.1" :port 0 :auth auth-st})
      base (str "http://127.0.0.1:" (:port handle))]
  (try
    ;; 1. Unauthenticated blocked with 401
    (let [r0 (ec.http/request {:method "GET" :url (str base "/ajax/search") :timeout-ms 3000})]
      (assert-eq! "unauthenticated returns 401" (:status r0) 401))

    ;; 2. Admin sees all 2 books; Kid user sees ONLY 1 book (Virtual Library RLS!)
    (let [r-adm (ec.http/request {:method "GET" :url (str base "/ajax/search") :headers {"Authorization" (str "Bearer " admin-tok)} :timeout-ms 3000})
          r-kid (ec.http/request {:method "GET" :url (str base "/ajax/search") :headers {"Authorization" (str "Bearer " kid-tok)} :timeout-ms 3000})
          r-kid-b1 (ec.http/request {:method "GET" :url (str base "/ajax/book/" (:id b1)) :headers {"Authorization" (str "Bearer " kid-tok)} :timeout-ms 3000})]
      (assert-eq! "admin sees 2 books" (get (ec.data.json/decode (:body r-adm)) "total_num") 2)
      (assert-eq! "kid RLS sees only 1 book" (get (ec.data.json/decode (:body r-kid)) "total_num") 1)
      (assert-eq! "kid cannot fetch restricted book directly" (:status r-kid-b1) 404))

    ;; 3. OPDS 1.2 Atom root + acquisition feed + PWA HTML + Book Manifest
    (let [r-opds (ec.http/request {:method "GET" :url (str base "/opds/navcatalog/newest") :headers {"Authorization" (str "Bearer " admin-tok)} :timeout-ms 3000})
          r-spa  (ec.http/request {:method "GET" :url (str base "/") :headers {"Authorization" (str "Bearer " admin-tok)} :timeout-ms 3000})
          r-man  (ec.http/request {:method "GET" :url (str base "/book-manifest/" (:id b1) "/EPUB") :headers {"Authorization" (str "Bearer " admin-tok)} :timeout-ms 3000})
          man-j  (ec.data.json/decode (:body r-man))]
      (assert (str/includes? (:body r-opds) "http://opds-spec.org/acquisition") "OPDS acquisition links present")
      (assert (str/includes? (:body r-spa) "Enchant Calibre") "Web Reader SPA served")
      (assert-eq! "book manifest spine count" (count (get man-j "spine")) 1))

    ;; 4. FTS, Last-Read Sync, Annotations, Remote Conversion, and KOReader Sync!
    (let [r-fts (ec.http/request {:method "GET" :url (str base "/fts/search?query=hyperspace") :headers {"Authorization" (str "Bearer " admin-tok)} :timeout-ms 3000})
          r-lrp (ec.http/request {:method "POST" :url (str base "/book-set-last-read-position/default/" (:id b1) "/EPUB")
                                  :headers {"Authorization" (str "Bearer " admin-tok) "Content-Type" "application/json"}
                                  :body (ec.data.json/encode {"cfi" "epubcfi(/6/2!/4/2)" "pos_frac" 0.42}) :timeout-ms 3000})
          r-conv (ec.http/request {:method "POST" :url (str base "/conversion/start/" (:id b1))
                                   :headers {"Authorization" (str "Bearer " admin-tok) "Content-Type" "application/json"}
                                   :body (ec.data.json/encode {"input_fmt" "EPUB" "output_fmt" "PDF"}) :timeout-ms 5000})
          r-ko1 (ec.http/request {:method "POST" :url (str base "/kosync/users/create")
                                  :headers {"Content-Type" "application/json"}
                                  :body (ec.data.json/encode {"username" "ko1" "password" "khash"}) :timeout-ms 3000})
          r-ko2 (ec.http/request {:method "PUT" :url (str base "/kosync/syncs/progress")
                                  :headers {"Content-Type" "application/json" "x-auth-user" "ko1" "x-auth-key" "khash"}
                                  :body (ec.data.json/encode {"document" (str (:id b1)) "progress" "p42" "percentage" 0.77 "device" "kobo"}) :timeout-ms 3000})
          r-ko3 (ec.http/request {:method "GET" :url (str base "/kosync/syncs/progress/" (:id b1))
                                  :headers {"x-auth-user" "ko1" "x-auth-key" "khash"} :timeout-ms 3000})]
      (assert-eq! "FTS HTTP finds hyperspace" (get (ec.data.json/decode (:body r-fts)) "count") 1)
      (assert-eq! "last-read sync ok" (:status r-lrp) 200)
      (assert-eq! "remote conversion EPUB->PDF ok" (:status r-conv) 200)
      (assert (some #{"PDF"} (:formats (lib/get-book l (:id b1)))) "converted PDF stored as DFile in library")
      (assert-eq! "kosync user created" (:status r-ko1) 201)
      (assert-eq! "kosync PUT ok" (:status r-ko2) 200)
      (assert-eq! "kosync GET mirrors percentage" (get (ec.data.json/decode (:body r-ko3)) "percentage") 0.77))
    (println "ALL calibre.server tests passed!")
    :ok
    (finally
      (srv/stop-server! handle))))
