(ns ec.compat.slurp-spit-test
  (:require [clojure.test :refer [deftest is testing run-ns-report]]))

;; Verify pure-Enchant universal Clojure-compatible `slurp` & `spit`,
;; plus open `Slurpable` / `Spittable` protocols in `core` (`clojure.core`).

(defn- make-tmp-dir []
  (let [dir (str (ec.sys/tmp-dir) "/ec-slurp-spit-" (ec.sys/pid) "-" (ec.sys/unique-id))]
    (ec.io.files/mkdir-p dir)
    dir))

(defn- catch-ex [f]
  (try
    (f)
    nil
    (catch e e)))

(defrecord MemBuf [state]
  Slurpable
  (slurp-from [_ _] @state)
  Spittable
  (spit-to [_ content opts]
    (if (:append opts)
      (swap! state str content)
      (reset! state (str content)))
    nil))

(deftest local-file-roundtrip-and-append
  (let [dir (make-tmp-dir)
        f (str dir "/hello.txt")]
    (try
      (is (nil? (spit f "hello")))
      (is (= "hello" (slurp f)))
      (is (= "hello" (clojure.core/slurp f)))
      (is (nil? (clojure.core/spit f " world" :append true)))
      (is (= "hello world" (slurp f)))
      (is (nil? (spit f "reset" :append false)))
      (is (= "reset" (slurp f)))
      ;; Non-string content coerced via str, matching Clojure
      (is (nil? (spit f 42)))
      (is (= "42" (slurp f)))
      (is (nil? (spit f nil)))
      (is (= "" (slurp f)))
      (is (nil? (spit f {:k 1})))
      (is (= "{:k 1}" (slurp f)))
      (finally
        (ec.io.files/rm-rf dir)))))

(deftest file-uris-and-percent-decoding
  (let [dir (make-tmp-dir)
        plain (str dir "/plain.txt")
        special (str dir "/bar+baz quxíd.txt")
        special-uri (str "file://" dir "/bar+baz%20qux%c3%add.txt")]
    (try
      (spit (str "file://" plain) "via-file-uri")
      (is (= "via-file-uri" (slurp plain)))
      (is (= "via-file-uri" (slurp (str "file://" plain))))
      (is (= "via-file-uri" (slurp (str "file://localhost" plain))))
      (spit (str "file:" plain) "+more" :append true)
      (is (= "via-file-uri+more" (slurp (str "file:" plain))))
      ;; Percent-decoding preserves literal `+` and decodes `%20` and UTF-8 bytes
      (spit special-uri "unicode-path-ok")
      (is (= "unicode-path-ok" (slurp special)))
      (is (= "unicode-path-ok" (slurp special-uri)))
      (finally
        (ec.io.files/rm-rf dir)))))

(deftest encodings-and-legacy-arity
  (let [dir (make-tmp-dir)
        f (str dir "/enc.bin")
        unicode-sample "aé≪😃"]
    (try
      (testing "UTF-8, UTF-16, UTF-16BE, UTF-16LE roundtrip including surrogate pairs"
        (doseq [enc ["UTF-8" "UTF-16" "UTF-16BE" "UTF-16LE" "utf-8" "utf-16be"]]
          (spit f unicode-sample :encoding enc)
          (is (= unicode-sample (slurp f :encoding enc)))))

      (testing "Clojure legacy 2-arity (slurp f encoding)"
        (spit f unicode-sample :encoding "UTF-16")
        (is (= unicode-sample (slurp f "UTF-16"))))

      (testing "ISO-8859-1 and UTF-16BE exact byte layout"
        (spit f "é" :encoding "ISO-8859-1")
        (spit f "é" :encoding "UTF-16BE" :append true)
        (let [raw (ec.io.files/read f)]
          (is (= [233 0 233] (vec (ec.data.bytes/to-list raw))))))

      (testing "US-ASCII replaces non-ASCII on encode"
        (spit f "hié!" :encoding "US-ASCII")
        (is (= "hi?!" (slurp f :encoding "US-ASCII"))))

      (testing "Unknown encoding throws :io/unsupported-encoding"
        (let [e1 (catch-ex #(spit f "x" :encoding "NOPE-9"))
              e2 (catch-ex #(slurp f :encoding "NOPE-9"))]
          (is (= :io/unsupported-encoding (:kind (ex-data e1))))
          (is (= :io/unsupported-encoding (:kind (ex-data e2))))))
      (finally
        (ec.io.files/rm-rf dir)))))

(deftest http-urls-headers-redirects-and-errors
  (let [srv (ec.http/serve!
              "127.0.0.1" 0
              (fn [req]
                (let [p (:path req)]
                  (cond
                    (= p "/hello")
                    {:status 200 :resp-body "hello-from-http"}

                    (= p "/echo-header")
                    {:status 200
                     :resp-body (or (get (:headers req) "x-test")
                                    (get (:headers req) "X-Test")
                                    "missing")}

                    (= p "/redir-rel")
                    {:status 302
                     :resp-headers {"Location" "/hello"}
                     :resp-body ""}

                    (= p "/redir-loop")
                    {:status 302
                     :resp-headers {"Location" "/redir-loop"}
                     :resp-body ""}

                    (= p "/missing")
                    {:status 404 :resp-body "not found"}

                    :else
                    {:status 200 :resp-body "ok"}))))
        base (str "http://127.0.0.1:" (:port srv))]
    (try
      (is (= "hello-from-http" (slurp (str base "/hello"))))
      (is (= "enchant-ok"
             (slurp (str base "/echo-header")
                    :headers {"X-Test" "enchant-ok"}
                    :timeout-ms 5000)))
      (is (= "hello-from-http" (slurp (str base "/redir-rel"))))
      (is (= "hello-from-http" (slurp {:url (str base "/hello")})))
      (let [e-loop (catch-ex #(slurp (str base "/redir-loop") :max-redirects 2))
            e-404 (catch-ex #(slurp (str base "/missing")))
            e-spit (catch-ex #(spit (str base "/hello") "nope"))]
        (is (= :io/too-many-redirects (:kind (ex-data e-loop))))
        (is (= :io/http-error (:kind (ex-data e-404))))
        (is (= 404 (:status (ex-data e-404))))
        (is (= :io/non-file-url (:kind (ex-data e-spit))))
        (is (= (str "Can not write to non-file URL <" base "/hello>")
               (ex-message e-spit))))
      (finally
        (ec.http/stop! (:id srv))))))

(deftest data-uris-raw-bytes-and-handles
  (let [dir (make-tmp-dir)
        f (str dir "/handle.txt")
        captured (atom nil)]
    (try
      ;; data: URIs (base64 + percent-encoded)
      (is (= "hello" (slurp "data:text/plain;base64,aGVsbG8=")))
      (is (= "hi+there world" (slurp "data:text/plain,hi+there%20world")))
      (is (= :io/invalid-uri (:kind (ex-data (catch-ex #(slurp "data:missing-comma"))))))

      ;; Raw bytes directly and via {:bytes ...}
      (let [latin1-bytes (ec.data.bytes/from-iolist [233 65])]
        (is (= "éA" (slurp latin1-bytes :encoding "ISO-8859-1")))
        (is (= "éA" (slurp {:bytes latin1-bytes} :encoding "ISO-8859-1"))))

      ;; Structured handles: {:path}, {:file}, {:content}, {:read}, {:write}
      (is (= "mem-val" (slurp {:content "mem-val"})))
      (is (= "fn-val:UTF-8" (slurp {:read (fn [o] (str "fn-val:" (:encoding o)))} :encoding "UTF-8")))
      (is (nil? (spit {:write (fn [c o] (reset! captured [c (:append o)]))} "written" :append true)))
      (is (= ["written" true] @captured))
      (spit {:path f} "via-path-map")
      (is (= "via-path-map" (slurp {:file f})))
      (spit {:file f} "!" :append true)
      (is (= "via-path-map!" (slurp {:path f})))
      (finally
        (ec.io.files/rm-rf dir)))))

(deftest protocol-and-metadata-extensibility
  (let [buf (->MemBuf (atom ""))]
    (is (nil? (spit buf "alpha")))
    (is (= "alpha" (slurp buf)))
    (is (nil? (spit buf "-beta" :append true)))
    (is (= "alpha-beta" (slurp buf))))

  (let [sink-val (atom nil)
        meta-io (with-meta {:tag :custom}
                  {`slurp-from (fn [this opts] (str (:tag this) ":" (:encoding opts)))
                   `spit-to (fn [this c opts] (reset! sink-val [(:tag this) c (:append opts)]) nil)})]
    (is (= ":custom:UTF-8" (slurp meta-io :encoding "UTF-8")))
    (is (nil? (spit meta-io "payload" :append true)))
    (is (= [:custom "payload" true] @sink-val))))

(deftest error-contracts-and-invalid-inputs
  (let [e-nil-r (catch-ex #(slurp nil))
        e-nil-w (catch-ex #(spit nil "x"))
        e-odd-r (catch-ex #(slurp "/tmp/x" :encoding))
        e-odd-w (catch-ex #(spit "/tmp/x" "y" :append))
        e-bad-r (catch-ex #(slurp {:unrelated 1}))
        e-bad-w (catch-ex #(spit 123 "y"))
        e-weird (catch-ex #(slurp "whitespace = #'\\s+'"))]
    (is (= "Cannot open a reader on nil" (ex-message e-nil-r)))
    (is (= "Cannot open a writer on nil" (ex-message e-nil-w)))
    (is (= "No value supplied for key: :encoding" (ex-message e-odd-r)))
    (is (= "No value supplied for key: :append" (ex-message e-odd-w)))
    (is (= :io/invalid-source (:kind (ex-data e-bad-r))))
    (is (= :io/invalid-sink (:kind (ex-data e-bad-w))))
    (is (some? e-weird))))

(deftest review-security-and-edge-cases
  (testing "Unknown URL schemes are rejected consistently by both slurp and spit"
    (let [e-r (catch-ex #(slurp "ftp://example.com/file.txt"))
          e-w (catch-ex #(spit "ftp://example.com/file.txt" "nope"))]
      (is (= :io/unsupported-scheme (:kind (ex-data e-r))))
      (is (= :io/non-file-url (:kind (ex-data e-w))))))

  (testing "Non-localhost file:// URI authorities are rejected per RFC 8089"
    (let [e-r (catch-ex #(slurp "file://remote.example/etc/hosts"))
          e-w (catch-ex #(spit "file://remote.example/tmp/out.txt" "x"))]
      (is (= :io/unsupported-file-authority (:kind (ex-data e-r))))
      (is (= :io/unsupported-file-authority (:kind (ex-data e-w))))))

  (testing "UTF-16 decoding replaces unpaired surrogates and trailing odd byte with U+FFFD"
    ;; Unpaired high surrogate (0xD800) followed by 'A' (0x0041)
    (let [b-hi (ec.data.bytes/from-iolist [0xD8 0x00 0x00 0x41])
          ;; Unpaired low surrogate (0xDC00) followed by 'B' (0x0042)
          b-lo (ec.data.bytes/from-iolist [0xDC 0x00 0x00 0x42])
          ;; Valid 'A' followed by single trailing odd byte
          b-odd (ec.data.bytes/from-iolist [0x00 0x41 0x99])]
      (is (= [0xFFFD 0x41] (vec (ec.str/codepoints (slurp b-hi :encoding "UTF-16BE")))))
      (is (= [0xFFFD 0x42] (vec (ec.str/codepoints (slurp b-lo :encoding "UTF-16BE")))))
      (is (= [0x41 0xFFFD] (vec (ec.str/codepoints (slurp b-odd :encoding "UTF-16BE")))))))

  (testing ":encoding is validated and honored on {:content ...} and :stdout"
    (is (= "hi?" (slurp {:content "hié"} :encoding "US-ASCII")))
    (is (= :io/unsupported-encoding
           (:kind (ex-data (catch-ex #(slurp {:content "hi"} :encoding "BOGUS"))))))
    (is (= :io/unsupported-encoding
           (:kind (ex-data (catch-ex #(spit :stdout "hi" :encoding "BOGUS")))))))

  (testing "Cross-origin HTTP redirects strip Authorization & Cookie headers"
    (let [target-headers (atom nil)
          srv-target (ec.http/serve!
                       "127.0.0.1" 0
                       (fn [req]
                         (reset! target-headers (:headers req))
                         {:status 200 :resp-body "secret-free"}))
          target-url (str "http://127.0.0.1:" (:port srv-target) "/dest")
          srv-origin (ec.http/serve!
                       "127.0.0.1" 0
                       (fn [req]
                         (if (= "/bounce" (:path req))
                           {:status 302
                            :resp-headers {"Location" target-url}
                            :resp-body ""}
                           {:status 200
                            :resp-body (ec.data.bytes/from-iolist [233 65])})))]
      (try
        ;; Cross-origin (different port!) redirect must strip Authorization & Cookie, keep X-Safe
        (is (= "secret-free"
               (slurp (str "http://127.0.0.1:" (:port srv-origin) "/bounce")
                      :headers {"Authorization" "Bearer top-secret"
                                "Cookie" "sid=1234"
                                "X-Safe" "keep-me"})))
        (let [hdrs (into {} (map (fn [[k v]] [(ec.str/downcase (str k)) v]) @target-headers))]
          (is (nil? (get hdrs "authorization")))
          (is (nil? (get hdrs "cookie")))
          (is (= "keep-me" (get hdrs "x-safe"))))
        ;; Non-UTF-8 HTTP response body decodes cleanly with :encoding "ISO-8859-1"
        (is (= "éA" (slurp (str "http://127.0.0.1:" (:port srv-origin) "/latin1")
                           :encoding "ISO-8859-1")))
        (finally
          (ec.http/stop! (:id srv-origin))
          (ec.http/stop! (:id srv-target)))))))

(let [r (run-ns-report "ec.compat.slurp-spit-test")]
  (println (str "__EC_TEST_DETAIL__\t"
                (count (:passed r)) " deftests, "
                (:assertions r) " asserts"))
  (when (seq (:failed r))
    (println "FAILED:" (:failed r) (:failure-details r)))
  (assert (= 0 (count (:failed r))))
  (assert (= 8 (count (:passed r)))))

:ok
