(ns calibre.ecosystem-test
  (:require [clojure.string :as str]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.formats.plumber :as plumber]
            [calibre.jobs :as jobs]
            [calibre.ecosystem.plugins :as plugins]
            [calibre.ecosystem.news :as news]
            [calibre.ecosystem.ai :as ai]
            [calibre.devices.driver :as dev]))

(defn- assert-eq! [label actual expected]
  (when (not= actual expected)
    (throw (str "FAIL " label ": expected " (pr-str expected) " got " (pr-str actual)))))

(let [tmp (str "/tmp/ec-calibre-eco-test-" (ec.sys/pid) "-" (ec.sys/unique-id))
      dev-dir (str tmp "/kobo-mnt")
      l (store/open-library! :memory {:name "Eco Test"})]
  (try
    ;; 1. Supervised Jobs
    (let [jm (jobs/create-job-manager)
          j  (jobs/run-job! jm "Convert Book"
                            (fn [rep!]
                              (rep! 0.5 "Halfway")
                              {:bytes 1234}))]
      (assert-eq! "job completed" (:status j) :done)
      (assert-eq! "job progress 1.0" (:progress j) 1.0)
      (assert-eq! "job log recorded" (count (:log j)) 1))

    ;; 2. Capability-Sandboxed Plugins (`ec.realm/run-isolated`!)
    (let [reg (plugins/create-registry)
          _ (plugins/register-plugin! reg {:name "Title Normalizer"
                                           :category :metadata-reader
                                           :code "(assoc input :title (clojure.string/upper-case (:title input)))"
                                           :caps {:fs-roots [] :net false :cmd false}})
          _ (plugins/register-plugin! reg {:name "Rogue Shell Plugin"
                                           :category :interface-action
                                           :code "(ec.sys/cmd \"true\" [])"
                                           :caps {:fs-roots [] :net false :cmd false}})
          r-ok  (plugins/run-sandboxed-plugin! reg "Title Normalizer" {:title "neuromancer"})
          r-bad (plugins/run-sandboxed-plugin! reg "Rogue Shell Plugin" {})]
      (assert-eq! "pure sandboxed plugin succeeds" (get-in r-ok [:value :title]) "NEUROMANCER")
      (assert-eq! "sandboxed plugin denies shell cmd via TenantCaps" (:ok r-bad) false)
      (assert (str/includes? (:error r-bad) "capability-denied") "error reports capability-denied"))

    ;; 3. News Recipe Engine (RSS -> OEB -> EPUB3 -> Library + FTS!)
    (let [sample-rss "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>Tech Daily</title><item><title>Datom Reaches v2</title><link>https://example.com/1</link><description><![CDATA[<p>Bitemporal databases are thriving.</p>]]></description></item><item><title>Wayland GPU Shaders</title><link>https://example.com/2</link><description>Zero-copy rendering on Linux.</description></item></channel></rss>"
          nr (news/fetch-recipe-to-library! l {:title "Tech Daily"
                                               :feeds [{:section "Tech" :xml sample-rss}]})]
      (assert-eq! "news recipe ok" (:ok nr) true)
      (assert-eq! "news recipe 2 articles" (:articles nr) 2)
      (assert-eq! "news edition indexed into FTS" (count (lib/fts-search l "bitemporal")) 1))

    ;; 4. AI Companion (Spoiler-Safe RAG + SVG Cover + CYOA + Store Search + OpenLibrary parser)
    (let [b (first (lib/list-books l))
          rag (ai/discuss-book l (:id b) "bitemporal databases" {:max-pos-frac 0.5})
          svg (ai/generate-cover-svg b)
          cy0 (ai/start-cyoa b)
          cy1 (ai/step-cyoa cy0 "Explore the archives")
          stores (ai/search-stores "Ursula Le Guin" {:drm-free? true})
          ol (ai/parse-openlibrary-response "{\"docs\":[{\"title\":\"Earthsea\",\"author_name\":[\"Ursula K. Le Guin\"],\"isbn\":[\"9780547773742\"]}]}")]
      (assert-eq! "spoiler-safe RAG ok" (:ok rag) true)
      (assert (str/includes? (:answer rag) "Tech Daily") "RAG grounds answer in book")
      (assert (str/includes? svg "<svg") "AI/procedural cover SVG generated")
      (assert-eq! "CYOA stepped to turn 2" (:turn cy1) 2)
      (assert (>= (count stores) 5) "DRM-free store search populated")
      (assert-eq! "OpenLibrary parser title" (:title (first ol)) "Earthsea"))

    ;; 5. Device Driver (Kobo folder device, plugboard, match, collections, SMTP MIME)
    (let [b (first (lib/list-books l))
          d (dev/connect-folder-device! dev-dir {:kind :kobo :name "My Kobo Libra" :plugboard {:title "[NEWS] {title}"}})
          s (dev/send-to-device! l d [(:id b)])
          m (dev/match-device-books l d)
          k (dev/sync-kobo-collections! d)
          mail (dev/build-smtp-message {:from "me@home.local" :to "kindle@kindle.com" :filename "news.epub" :attachment-bytes "EPUB"})]
      (assert-eq! "device sent 1 book" (:sent s) 1)
      (assert-eq! "plugboard applied on device" (get (first (:books s)) "title") "[NEWS] Tech Daily")
      (assert-eq! "device book matched to library" (get (first m) "in_library") true)
      (assert (>= (:collections k) 1) "Kobo collections synced")
      (assert (str/includes? mail "Content-Transfer-Encoding: base64") "SMTP MIME attachment valid"))
    (println "ALL calibre.ecosystem & devices tests passed!")
    :ok
    (finally
      (ec.io.files/rm-rf tmp))))
