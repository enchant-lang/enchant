(ns ^:native ec.io.slurp
  "Universal protocol-driven I/O (`slurp`, `spit`, URI/encoding codecs, and
   `Slurpable` / `Spittable` built-in implementations).")

(defn- io-percent-decode
  "Percent-decode a URI path/payload without turning `+` into a space."
  [s]
  (ec.http/url-decode (ec.str/replace s "+" "%2B")))

(defn- io-normalize-encoding
  "Normalize an encoding name to a canonical keyword, or throw on unknown."
  [enc]
  (if (nil? enc)
    :utf-8
    (let [u (ec.str/upcase (str enc))]
      (cond
        (or (= u "UTF-8") (= u "UTF8")) :utf-8
        (or (= u "US-ASCII") (= u "ASCII")) :us-ascii
        (or (= u "ISO-8859-1") (= u "ISO8859-1") (= u "LATIN1") (= u "LATIN-1")) :iso-8859-1
        (= u "UTF-16") :utf-16
        (= u "UTF-16BE") :utf-16be
        (= u "UTF-16LE") :utf-16le
        :else (throw (ex-info (str "Unsupported encoding: " enc)
                              {:kind :io/unsupported-encoding :encoding enc}))))))

(defn- io-parse-opts
  "Parse trailing `slurp`/`spit` options into a map. When `allow-legacy-enc?`
   is true, a single string argument `(slurp f \"UTF-8\")` maps to
   `{:encoding \"UTF-8\"}`, matching Clojure's deprecated 2-arity."
  [opts allow-legacy-enc?]
  (cond
    (empty? opts) {}
    (and allow-legacy-enc? (= 1 (count opts)) (string? (first opts)))
    {:encoding (first opts)}
    (odd? (count opts))
    (throw (ex-info (str "No value supplied for key: " (last opts))
                    {:kind :io/invalid-options :opts (vec opts)}))
    :else
    (apply hash-map opts)))

(defn- io-decode-utf16
  "Decode a sequence of bytes in UTF-16 / UTF-16BE / UTF-16LE into a string.
   Unpaired surrogates and any trailing odd byte emit U+FFFD."
  [byte-seq mode]
  (let [bs (vec byte-seq)
        n (count bs)
        [be? start]
        (cond
          (= mode :utf-16be) [true 0]
          (= mode :utf-16le) [false 0]
          (and (>= n 2) (= (nth bs 0) 0xFE) (= (nth bs 1) 0xFF)) [true 2]
          (and (>= n 2) (= (nth bs 0) 0xFF) (= (nth bs 1) 0xFE)) [false 2]
          :else [true 0])]
    (loop [i start cps []]
      (cond
        (>= i n)
        (ec.str/from-unicode cps)

        ;; Odd trailing byte -> U+FFFD
        (= (+ i 1) n)
        (ec.str/from-unicode (conj cps 0xFFFD))

        :else
        (let [b0 (nth bs i)
              b1 (nth bs (+ i 1))
              u (if be?
                  (bit-or (bit-shift-left b0 8) b1)
                  (bit-or (bit-shift-left b1 8) b0))]
          (cond
            ;; High surrogate
            (and (>= u 0xD800) (<= u 0xDBFF))
            (if (< (+ i 3) n)
              (let [b2 (nth bs (+ i 2))
                    b3 (nth bs (+ i 3))
                    lo (if be?
                         (bit-or (bit-shift-left b2 8) b3)
                         (bit-or (bit-shift-left b3 8) b2))]
                (if (and (>= lo 0xDC00) (<= lo 0xDFFF))
                  (let [cp (+ 0x10000
                              (bit-shift-left (- u 0xD800) 10)
                              (- lo 0xDC00))]
                    (recur (+ i 4) (conj cps cp)))
                  (recur (+ i 2) (conj cps 0xFFFD))))
              (recur (+ i 2) (conj cps 0xFFFD)))

            ;; Unpaired low surrogate -> U+FFFD
            (and (>= u 0xDC00) (<= u 0xDFFF))
            (recur (+ i 2) (conj cps 0xFFFD))

            :else
            (recur (+ i 2) (conj cps u))))))))

(defn- io-encode-utf16
  "Encode a string into raw UTF-16 / UTF-16BE / UTF-16LE bytes."
  [s mode]
  (let [be? (not= mode :utf-16le)
        emit-u16 (fn [acc u]
                   (let [hi (bit-and (bit-shift-right u 8) 0xFF)
                         lo (bit-and u 0xFF)]
                     (if be?
                       (conj (conj acc hi) lo)
                       (conj (conj acc lo) hi))))
        init (if (= mode :utf-16) [0xFE 0xFF] [])]
    (ec.data.bytes/from-iolist
      (reduce (fn [acc cp]
                (if (<= cp 0xFFFF)
                  (emit-u16 acc cp)
                  (let [v (- cp 0x10000)
                        hi (+ 0xD800 (bit-shift-right v 10))
                        lo (+ 0xDC00 (bit-and v 0x3FF))]
                    (emit-u16 (emit-u16 acc hi) lo))))
              init
              (ec.str/codepoints s)))))

(defn- io-raw->byte-list
  "Return a list of raw unsigned byte values from either `#bytes` or a string."
  [raw]
  (if (nil? raw)
    '()
    (ec.data.bytes/to-list
      (if (= (type raw) :string)
        (ec.data.bytes/from-iolist [raw])
        raw))))

(defn- io-decode-bytes
  "Decode raw bytes (or string) into a string using `encoding` (default UTF-8)."
  [raw encoding]
  (let [mode (io-normalize-encoding encoding)]
    (case mode
      :utf-8
      (cond
        (nil? raw) ""
        (= (type raw) :string) raw
        :else (ec.data.bytes/utf8 raw))
      :us-ascii
      (ec.str/from-unicode
        (map (fn [b] (if (< b 128) b 0xFFFD))
             (io-raw->byte-list raw)))
      :iso-8859-1
      (ec.str/from-unicode (io-raw->byte-list raw))
      (io-decode-utf16 (io-raw->byte-list raw) mode))))

(defn- io-encode-string
  "Encode string `s` for writing using `encoding` (default UTF-8)."
  [s encoding]
  (let [mode (io-normalize-encoding encoding)]
    (case mode
      :utf-8 s
      :us-ascii
      (ec.data.bytes/from-iolist
        (map (fn [cp] (if (< cp 128) cp 63)) (ec.str/codepoints s)))
      :iso-8859-1
      (ec.data.bytes/from-iolist
        (map (fn [cp] (if (<= cp 255) cp 63)) (ec.str/codepoints s)))
      (io-encode-utf16 s mode))))

(defn- io-transcode-string
  "Validate `:encoding` and apply lossy character mapping when an explicit
   non-UTF-8 encoding is requested on an already-string source/sink."
  [s encoding]
  (let [mode (io-normalize-encoding encoding)]
    (if (= mode :utf-8)
      s
      (io-decode-bytes (io-encode-string s encoding) encoding))))

(defn- io-valid-scheme-chars?
  "True when `s` matches RFC 3986 scheme syntax: ALPHA *(ALPHA / DIGIT / '+' / '-' / '.')."
  [s]
  (let [cps (ec.str/codepoints s)]
    (and (seq cps)
         (let [c0 (first cps)]
           (and (>= c0 97) (<= c0 122)))
         (every? (fn [c]
                   (or (and (>= c 97) (<= c 122))
                       (and (>= c 48) (<= c 57))
                       (= c 43) (= c 45) (= c 46)))
                 cps))))

(defn- io-scheme-lower
  "Return the lowercase URI scheme keyword of `s` when it is one of
   `:http`, `:https`, `:file`, `:data`, or `:other-url` (valid RFC 3986
   `scheme://`), else nil."
  [s]
  (let [lc (ec.str/downcase s)]
    (cond
      (ec.str/starts-with? lc "http://") :http
      (ec.str/starts-with? lc "https://") :https
      (ec.str/starts-with? lc "file:") :file
      (ec.str/starts-with? lc "data:") :data
      :else
      (let [sep (ec.str/index-of lc "://")]
        (when (and (some? sep) (> sep 0) (< sep 24)
                   (io-valid-scheme-chars? (ec.str/subs lc 0 sep)))
          :other-url)))))

(defn- io-file-uri->path
  "Convert a local `file:` / `file:///` / `file://localhost/` URI into a local
   path. Rejects non-localhost authorities per RFC 8089."
  [uri]
  (let [lc (ec.str/downcase uri)
        raw (cond
              (ec.str/starts-with? lc "file:///")
              (ec.str/subs uri 7)

              (ec.str/starts-with? lc "file://localhost/")
              (ec.str/subs uri 16)

              (ec.str/starts-with? lc "file://")
              (let [rest-s (ec.str/subs uri 7)
                    slash (ec.str/index-of rest-s "/")
                    auth (ec.str/downcase (if (some? slash) (ec.str/subs rest-s 0 slash) rest-s))]
                (if (or (= auth "") (= auth "localhost"))
                  (if (some? slash) (ec.str/subs rest-s slash) "/")
                  (throw (ex-info (str "Unsupported non-local file URI authority: " auth)
                                  {:kind :io/unsupported-file-authority
                                   :uri uri
                                   :authority auth}))))

              :else
              (ec.str/subs uri 5))]
    (io-percent-decode raw)))

(defn- io-read-data-uri
  "Decode a `data:[mediatype][;base64],<payload>` URI into a string."
  [uri encoding]
  (let [_ (io-normalize-encoding encoding)
        rest-s (ec.str/subs uri 5)
        comma (ec.str/index-of rest-s ",")]
    (when (nil? comma)
      (throw (ex-info (str "Malformed data URI: " uri)
                      {:kind :io/invalid-uri :uri uri})))
    (let [meta-s (ec.str/downcase (ec.str/subs rest-s 0 comma))
          payload (ec.str/subs rest-s (+ comma 1))]
      (if (ec.str/ends-with? meta-s ";base64")
        (io-decode-bytes (ec.io.crypto/b64-decode payload) encoding)
        (let [decoded (io-percent-decode payload)]
          (if (some? encoding)
            (io-decode-bytes decoded encoding)
            decoded))))))

(defn- io-header-ci
  "Case-insensitive HTTP header lookup."
  [headers target]
  (let [want (ec.str/downcase target)]
    (some (fn [[k v]]
            (when (= want (ec.str/downcase (str k))) v))
          headers)))

(defn- io-url-origin
  "Extract normalized `[scheme host port]` origin from an `http://` or `https://` URL."
  [u]
  (let [lc (ec.str/downcase u)
        sep (ec.str/index-of lc "://")]
    (when (some? sep)
      (let [scheme (ec.str/subs lc 0 sep)
            after (ec.str/subs lc (+ sep 3))
            slash (ec.str/index-of after "/")
            qmark (ec.str/index-of after "?")
            end (cond
                  (and (some? slash) (some? qmark)) (min slash qmark)
                  (some? slash) slash
                  (some? qmark) qmark
                  :else (count after))
            auth (ec.str/subs after 0 end)
            at (ec.str/last-index-of auth "@")
            hostport (if (some? at) (ec.str/subs auth (+ at 1)) auth)
            default-port (if (= scheme "https") "443" "80")]
        (if (ec.str/starts-with? hostport "[")
          (let [rb (ec.str/index-of hostport "]")
                host (if (some? rb) (ec.str/subs hostport 0 (+ rb 1)) hostport)
                rest-p (if (and (some? rb) (< (+ rb 1) (count hostport))
                                (= ":" (ec.str/subs hostport (+ rb 1) (+ rb 2))))
                         (ec.str/subs hostport (+ rb 2))
                         default-port)]
            [scheme host rest-p])
          (let [colon (ec.str/last-index-of hostport ":")]
            (if (some? colon)
              [scheme (ec.str/subs hostport 0 colon) (ec.str/subs hostport (+ colon 1))]
              [scheme hostport default-port])))))))

(def ^:private sensitive-redirect-headers
  #{"authorization" "cookie" "proxy-authorization"})

(defn- io-strip-sensitive-headers
  "Remove credentials/cookies from `headers` when crossing origins or schemes."
  [headers]
  (when (map? headers)
    (reduce-kv (fn [acc k v]
                 (if (contains? sensitive-redirect-headers (ec.str/downcase (str k)))
                   acc
                   (assoc acc k v)))
               {}
               headers)))

(defn- io-resolve-redirect
  "Resolve an HTTP `Location` header against current URL `base`."
  [base loc]
  (let [lc (ec.str/downcase loc)]
    (cond
      (or (ec.str/starts-with? lc "http://") (ec.str/starts-with? lc "https://"))
      loc
      (ec.str/starts-with? loc "//")
      (let [colon (ec.str/index-of base ":")]
        (str (ec.str/subs base 0 (+ colon 1)) loc))
      :else
      (let [scheme-end (+ (ec.str/index-of base "://") 3)
            after-scheme (ec.str/subs base scheme-end)
            rel-slash (ec.str/index-of after-scheme "/")
            origin (if (some? rel-slash)
                     (ec.str/subs base 0 (+ scheme-end rel-slash))
                     base)]
        (if (ec.str/starts-with? loc "/")
          (str origin loc)
          (let [last-slash (ec.str/last-index-of base "/")]
            (if (and (some? last-slash) (>= last-slash scheme-end))
              (str (ec.str/subs base 0 (+ last-slash 1)) loc)
              (str origin "/" loc))))))))

(defn- io-http-slurp
  "Fetch an `http://` or `https://` URL via `ec.http/request`, following
   301/302/303/307/308 redirects up to `:max-redirects` (default 5).
   Strips sensitive headers (`Authorization`, `Cookie`, `Proxy-Authorization`)
   on cross-origin redirects and refuses HTTPS->HTTP downgrades unless
   `:allow-downgrade? true`."
  [url opts]
  (let [max-redir (get opts :max-redirects 5)
        enc (get opts :encoding)
        _ (io-normalize-encoding enc)
        allow-downgrade? (boolean (:allow-downgrade? opts))
        r0 {:method "GET"}
        r1 (if (some? (:timeout-ms opts)) (assoc r0 :timeout-ms (:timeout-ms opts)) r0)
        base-req (if (contains? opts :verify-peer)
                   (assoc r1 :verify-peer (:verify-peer opts))
                   r1)]
    (loop [u url hdrs (:headers opts) hops 0]
      (let [req (cond-> (assoc base-req :url u)
                  (seq hdrs) (assoc :headers hdrs))
            resp (ec.http/request req)
            status (:status resp)
            loc (io-header-ci (:headers resp) "location")]
        (cond
          (and (some? loc)
               (or (= status 301) (= status 302) (= status 303)
                   (= status 307) (= status 308)))
          (if (>= hops max-redir)
            (throw (ex-info (str "Too many redirects (" hops ") slurping " url)
                            {:kind :io/too-many-redirects :url u :hops hops}))
            (let [next-url (io-resolve-redirect u loc)
                  cur-orig (io-url-origin u)
                  next-orig (io-url-origin next-url)
                  downgrade? (and (= "https" (first cur-orig))
                                  (= "http" (first next-orig)))
                  cross-origin? (not= cur-orig next-orig)]
              (when (and downgrade? (not allow-downgrade?))
                (throw (ex-info (str "Refusing HTTPS to HTTP redirect from " u " to " next-url)
                                {:kind :io/insecure-redirect
                                 :from u
                                 :to next-url})))
              (let [next-hdrs (if (or cross-origin? downgrade?)
                                (io-strip-sensitive-headers hdrs)
                                hdrs)]
                (recur next-url next-hdrs (+ hops 1)))))

          (and (integer? status) (>= status 400))
          (throw (ex-info (str "HTTP " status " slurping " u)
                          {:kind :io/http-error :status status :url u
                           :headers (:headers resp) :body (:body resp)}))

          :else
          (io-decode-bytes (:body resp) enc))))))

(defn- io-read-stdin [encoding]
  (let [raw (loop [lines []]
              (let [line (ec.io/read-line)]
                (if (or (nil? line) (= line :eof))
                  (ec.str/join "\n" lines)
                  (recur (conj lines line)))))]
    (io-transcode-string raw encoding)))

(extend-protocol Slurpable
  nil
  (slurp-from [_ _]
    (throw (ex-info "Cannot open a reader on nil"
                    {:kind :io/invalid-source :source nil})))

  String
  (slurp-from [s opts]
    (let [scheme (io-scheme-lower s)
          enc (get opts :encoding)]
      (case scheme
        :http (io-http-slurp s opts)
        :https (io-http-slurp s opts)
        :data (io-read-data-uri s enc)
        :file (io-decode-bytes (ec.io.files/read (io-file-uri->path s)) enc)
        :other-url
        (throw (ex-info (str "Unsupported URL scheme in <" s ">")
                        {:kind :io/unsupported-scheme :url s}))
        (io-decode-bytes (ec.io.files/read s) enc))))

  Object
  (slurp-from [x opts]
    (let [enc (get opts :encoding)]
      (cond
        (= x :stdin)
        (io-read-stdin enc)

        (and (ec.core.types/binary? x) (not= (type x) :string))
        (io-decode-bytes x enc)

        (map? x)
        (cond
          (fn? (:read x))
          ((:read x) opts)

          (contains? x :content)
          (io-transcode-string (str (:content x)) enc)

          (contains? x :bytes)
          (io-decode-bytes (:bytes x) enc)

          (some? (:url x))
          (slurp-from (:url x)
                      (merge (select-keys x [:headers :timeout-ms :verify-peer
                                             :encoding :max-redirects :allow-downgrade?])
                             opts))

          (some? (:uri x))
          (slurp-from (:uri x)
                      (merge (select-keys x [:headers :timeout-ms :verify-peer
                                             :encoding :max-redirects :allow-downgrade?])
                             opts))

          (some? (:path x))
          (slurp-from (:path x) opts)

          (some? (:file x))
          (slurp-from (:file x) opts)

          :else
          (throw (ex-info (str "Cannot open a reader on " (pr-str x))
                          {:kind :io/invalid-source :source x})))

        :else
        (throw (ex-info (str "Cannot open a reader on " (pr-str x))
                        {:kind :io/invalid-source :source x}))))))

(extend-protocol Spittable
  nil
  (spit-to [_ _ _]
    (throw (ex-info "Cannot open a writer on nil"
                    {:kind :io/invalid-sink :sink nil})))

  String
  (spit-to [s content opts]
    (let [scheme (io-scheme-lower s)]
      (cond
        (or (= scheme :http) (= scheme :https) (= scheme :data) (= scheme :other-url))
        (throw (ex-info (str "Can not write to non-file URL <" s ">")
                        {:kind :io/non-file-url :url s}))

        :else
        (let [path (if (= scheme :file) (io-file-uri->path s) s)
              enc (get opts :encoding)
              payload (if (and (nil? enc)
                               (ec.core.types/binary? content)
                               (not= (type content) :string))
                        content
                        (io-encode-string (str content) enc))]
          (if (:append opts)
            (ec.io.files/append path payload)
            (ec.io.files/write path payload))
          nil))))

  Object
  (spit-to [x content opts]
    (let [enc (get opts :encoding)]
      (cond
        (= x :stdout)
        (do (ec.sys/write-out (io-transcode-string (str content) enc)) nil)

        (= x :stderr)
        (do (ec.sys/write-err (io-transcode-string (str content) enc)) nil)

        (map? x)
        (cond
          (fn? (:write x))
          (do ((:write x) content opts) nil)

          (some? (:path x))
          (spit-to (:path x) content opts)

          (some? (:file x))
          (spit-to (:file x) content opts)

          (some? (:uri x))
          (spit-to (:uri x) content opts)

          (some? (:url x))
          (spit-to (:url x) content opts)

          :else
          (throw (ex-info (str "Cannot open a writer on " (pr-str x))
                          {:kind :io/invalid-sink :sink x})))

        :else
        (throw (ex-info (str "Cannot open a writer on " (pr-str x))
                        {:kind :io/invalid-sink :sink x}))))))

(defn slurp
  "Opens a reader on `f` and reads all its contents, returning a string.

   Universal across local file paths, `file:` / `http:` / `https:` / `data:`
   URIs, `:stdin`, raw bytes, structured handles (`{:path ...}`, `{:file ...}`,
   `{:url ...}`, `{:uri ...}`, `{:content ...}`, `{:bytes ...}`, `{:read fn}`),
   and any custom type or metadata-extended value implementing `Slurpable`."
  [f & opts]
  (slurp-from f (io-parse-opts opts true)))

(defn spit
  "Opposite of `slurp`. Writes `content` (coerced to string via `str`, or
   raw bytes when no `:encoding` is set) to `f`, returning `nil`.

   Universal across local file paths, `file:` URIs, `:stdout`, `:stderr`,
   structured handles (`{:path ...}`, `{:file ...}`, `{:uri ...}`,
   `{:write fn}`), and any custom type or metadata-extended value implementing
   `Spittable`."
  [f content & opts]
  (spit-to f content (io-parse-opts opts false))
  nil)
