(ns calibre.demo
  "Rich synthetic library seeder for Enchant Calibre demos & live Tailnet previews.
   Creates realistic multi-chapter EPUB3 & PDF books, typographic SVG covers,
   hierarchical tags, series, ratings, category notes, highlights, bookmarks,
   virtual libraries, saved searches, and full-text + semantic RAG indexes."
  (:require [calibre.db.library :as lib]
            [calibre.formats.plumber :as plumber]
            [calibre.formats.oeb :as oeb]
            [calibre.ecosystem.ai :as ai]))

(def synthetic-catalog
  [{:title "The Left Hand of Darkness"
    :authors ["Ursula K. Le Guin"]
    :tags ["SciFi" "SciFi.Classic" "Hugo" "Anthropology"]
    :series "Hainish Cycle" :series-index 4.0
    :publisher "Ace Books" :rating 10 :pages 304 :pubdate "1969-03-01"
    :identifiers {"isbn" "9780441478125"}
    :comments "<p>Envoy Genly Ai arrives on the frozen world of Gethen (Winter) to invite Karhide and Orgoreyn into the Ekumen.</p>"
    :md "# The Left Hand of Darkness\n\n## Chapter 1: A Parade in Erhenrang\n\nI'll make my report as if I told a story, for I was taught as a child on my homeworld that Truth is a matter of the imagination.\n\nIn Erhenrang the keystone of the great arch was set in place as snow began to drift across the river.\n\n## Chapter 2: The Place Inside the Blizzard\n\nAcross the Gobrin Ice, survival depended on trust between two strangers from different worlds.\n\nLight is the left hand of darkness, and darkness the right hand of light.\n"}
   {:title "The Dispossessed"
    :authors ["Ursula K. Le Guin"]
    :tags ["SciFi" "SciFi.Classic" "Philosophy" "Hugo"]
    :series "Hainish Cycle" :series-index 5.0
    :publisher "Harper & Row" :rating 10 :pages 387 :pubdate "1974-05-01"
    :identifiers {"isbn" "9780060512750"}
    :comments "<p>Physicist Shevek leaves the arid anarchist moon Anarres for lush, capitalist Urras to unify the General Temporal Theory.</p>"
    :md "# The Dispossessed\n\n## Chapter 1: The Wall\n\nThere was a wall. It did not look important. Like all walls it was ambiguous, two-faced.\n\n## Chapter 2: Temporal Physics\n\nSimultaneity and sequence are two aspects of time; the ansible will bind the stars together.\n"}
   {:title "Dune"
    :authors ["Frank Herbert"]
    :tags ["SciFi" "SciFi.Epic" "Ecology" "Hugo"]
    :series "Dune Chronicles" :series-index 1.0
    :publisher "Chilton Books" :rating 10 :pages 688 :pubdate "1965-08-01"
    :identifiers {"isbn" "9780441172719"}
    :comments "<p>On desert planet Arrakis, young Paul Atreides navigates imperial intrigue, Fremen ecology, and the spice melange.</p>"
    :md "# Dune\n\n## Chapter 1: Caladan to Arrakis\n\nA beginning is the time for taking the most delicate care that the balances are correct.\n\n## Chapter 2: The Deep Desert\n\nThe sandworms guard the spice melange; water discipline is the first law of the Fremen sietch.\n"}
   {:title "Dune Messiah"
    :authors ["Frank Herbert"]
    :tags ["SciFi" "SciFi.Epic" "Politics"]
    :series "Dune Chronicles" :series-index 2.0
    :publisher "Putnam" :rating 8 :pages 331 :pubdate "1969-10-15"
    :identifiers {"isbn" "9780441172696"}
    :comments "<p>Twelve years into his reign, Emperor Paul Muad'Dib confronts prescience and conspiracy in Arrakeen.</p>"
    :md "# Dune Messiah\n\n## Chapter 1: The Keep\n\nPrescience is a trap built of its own certainty.\n\n## Chapter 2: Stone Burner\n\nEven an emperor walks the narrow road carved by vision.\n"}
   {:title "Solaris"
    :authors ["Stanislaw Lem"]
    :tags ["SciFi" "SciFi.Classic" "FirstContact"]
    :series "Lem Works" :series-index 1.0
    :publisher "Walker & Co." :rating 10 :pages 204 :pubdate "1961-01-01"
    :identifiers {"isbn" "9780156027601"}
    :comments "<p>Psychologist Kris Kelvin arrives aboard an orbital research station above an enigmatic planetary ocean.</p>"
    :md "# Solaris\n\n## Chapter 1: The Arrival\n\nThe capsule descended through twin suns toward the silver-red expanse of the Solarist ocean.\n\n## Chapter 2: The Symmetriads\n\nVast crystalline architectures rose from the plasma sea, defying every human taxonomy.\n"}
   {:title "Roadside Picnic"
    :authors ["Arkady Strugatsky" "Boris Strugatsky"]
    :tags ["SciFi" "SciFi.Classic" "Mystery"]
    :publisher "Macmillan" :rating 10 :pages 224 :pubdate "1972-01-01"
    :identifiers {"isbn" "9781613743416"}
    :comments "<p>Stalker Redrick Schuhart ventures into the hazardous Harmont Zone in search of alien artifacts left behind like roadside litter.</p>"
    :md "# Roadside Picnic\n\n## Chapter 1: Harmont\n\nEmpty batteries, full empties, and shimmering cobwebs lined the edge of the Zone.\n\n## Chapter 2: The Golden Sphere\n\nHappiness for everybody, free, and no one will go away unsatisfied.\n"}
   {:title "Structure and Interpretation of Computer Programs"
    :authors ["Harold Abelson" "Gerald Jay Sussman"]
    :tags ["Technical" "Technical.CS" "Lisp" "Classic"]
    :publisher "MIT Press" :rating 10 :pages 657 :pubdate "1996-07-25"
    :identifiers {"isbn" "9780262510875"}
    :comments "<p>The classic introduction to procedural abstraction, data abstraction, metalinguistic evaluators, and register machines.</p>"
    :md "# SICP\n\n## Chapter 1: Building Abstractions with Procedures\n\nPrograms must be written for people to read, and only incidentally for machines to execute.\n\n## Chapter 2: Metalinguistic Abstraction\n\nThe evaluator, which determines the meaning of expressions in a programming language, is just another program.\n"}
   {:title "Designing Data-Intensive Applications"
    :authors ["Martin Kleppmann"]
    :tags ["Technical" "Technical.Distributed" "Databases"]
    :publisher "O'Reilly Media" :rating 10 :pages 616 :pubdate "2017-03-16"
    :identifiers {"isbn" "9781449373320"}
    :comments "<p>Deep dive into storage engines, LSM-trees, replication, consensus, stream processing, and bitemporal event logs.</p>"
    :md "# Designing Data-Intensive Applications\n\n## Chapter 1: Reliable, Scalable, Maintainable\n\nData systems unite databases, caches, search indexes, and stream processors under one log.\n\n## Chapter 2: Stream Processing and Materialized Views\n\nMaintaining derived views incrementally from immutable transaction deltas turns queries into live projections.\n"}
   {:title "The Art of Smalltalk & Living Systems"
    :authors ["Adele Goldberg" "Alan Kay"]
    :tags ["Technical" "Technical.CS" "REPL" "UI"]
    :publisher "Addison-Wesley" :rating 10 :pages 412 :pubdate "1983-05-01"
    :identifiers {"isbn" "9780201113716"}
    :comments "<p>Exploring moldable inspectors, live object realms, message passing, and zero-restart interactive programming.</p>"
    :md "# Living Systems\n\n## Chapter 1: Objects All the Way Down\n\nA personal dynamic medium should remain inspectable and malleable while running.\n\n## Chapter 2: Moldable Inspection\n\nEvery value deserves a tailored view when examined inside the live environment.\n"}
   {:title "Invisible Cities"
    :authors ["Italo Calvino"]
    :tags ["Fiction" "Fiction.Literary" "Architecture" "Philosophy"]
    :publisher "Harcourt" :rating 10 :pages 165 :pubdate "1972-11-01"
    :identifiers {"isbn" "9780156453806"}
    :comments "<p>Marco Polo describes fifty-five impossible cities of memory, desire, signs, and mirrors to aging emperor Kublai Khan.</p>"
    :md "# Invisible Cities\n\n## Chapter 1: Cities & Memory\n\nLeaving there and proceeding for three days toward the east, you reach Diomira, a city with sixty silver domes.\n\n## Chapter 2: Cities & Eyes\n\nEach city mirrors the longing of the traveler who gazes upon its spires.\n"}
   {:title "Meditations"
    :authors ["Marcus Aurelius"]
    :tags ["Philosophy" "Classic" "Stoicism"]
    :publisher "Modern Library" :rating 8 :pages 192 :pubdate "0180-01-01"
    :identifiers {"isbn" "9780812968255"}
    :comments "<p>Private philosophical notes written on campaign along the Danube frontier on clarity, duty, and impermanence.</p>"
    :md "# Meditations\n\n## Book I: Debts and Lessons\n\nFrom my grandfather Verus I learned good morals and the government of my temper.\n\n## Book IV: The Inner Citadel\n\nThe impediment to action advances action. What stands in the way becomes the way.\n"}
   {:title "The Enchanted Wayland & Datom Field Guide"
    :authors ["Enchant Calibre Team"]
    :tags ["Technical" "Enchant" "Guide"]
    :series "Enchant Manuals" :series-index 1.0
    :publisher "Enchant Press" :rating 10 :pages 148 :pubdate "2026-12-18"
    :identifiers {"uri" "https://enchant.local/calibre"}
    :comments "<p>How Enchant Calibre unifies Datom DFile storage, DBSP incremental Tag Browsers, Multiverse checkpoints, and portable UI.</p>"
    :md "# Enchant Calibre Field Guide\n\n## Chapter 1: A File Is a Fact\n\nEvery EPUB, PDF, and cover image lives as an immutable content-addressed DFile in Datom -- zero filesystem drift.\n\n## Chapter 2: O(Delta) Views and Sandboxed Plugins\n\nTag Browser counts update via DBSP deltas while community plugins run in capability-isolated realms.\n"}])

(defn seed-synthetic-library!
  "Populate `library` with 12 rich synthetic books (real EPUB3 + PDF formats,
   SVG covers, FTS + semantic chunks, virtual libraries, saved searches, notes,
   and sample highlights/bookmarks) when empty."
  [library]
  (when (empty? (lib/all-book-ids library))
    (let [created (atom [])]
      (doseq [[idx spec] (map-indexed vector synthetic-catalog)]
        (let [ep (plumber/convert-bytes :md :epub (:md spec)
                                        {:metadata-override (dissoc spec :md)
                                         :smarten-punctuation? true})
              ;; Generate real PDF for technical books + first 4 classics
              make-pdf? (or (< idx 4) (some #{"Technical"} (:tags spec)))
              pf (when make-pdf? (plumber/convert-bytes :epub :pdf (:bytes ep)))
              svg (ai/generate-cover-svg spec {:hue (mod (* (inc idx) 37) 360)})
              fmts (cond-> {"EPUB" (:bytes ep)} pf (assoc "PDF" (:bytes pf)))
              b (lib/add-book! library (dissoc spec :md)
                               {:formats fmts :cover svg :cover-mime "image/svg+xml"})
              oeb-bk (oeb/extract-text-and-chunks
                      (oeb/make-book {:meta spec
                                      :spine [{:id "ch1" :href "text/ch1.xhtml" :title (:title spec) :html (:md spec)}]}))]
          (lib/index-book-text! library (:id b) "EPUB" (:md spec) (:chunks oeb-bk))
          (swap! created conj b)))
      ;; Seed Virtual Libraries, Saved Searches, Category Notes, Highlights & Bookmarks
      (lib/set-virtual-library! library "Sci-Fi & Speculative" "tags:SciFi")
      (lib/set-virtual-library! library "Technical & CS" "tags:Technical")
      (lib/set-virtual-library! library "PDF Ready" "formats:PDF")
      (lib/set-saved-search! library "Five-Star Classics" "rating:>=5 and tags:Classic")
      (lib/set-saved-search! library "Hainish Books" "series:\"Hainish Cycle\"")
      (lib/set-note! library :authors "Ursula K. Le Guin"
                     "<p><strong>Ursula K. Le Guin (1929–2018)</strong> — Master of anthropological science fiction and Taoist speculative philosophy. Winner of 8 Hugo and 6 Nebula awards.</p>")
      (lib/set-note! library :tags "SciFi.Classic"
                     "<p>Foundational 20th-century speculative works that shaped modern literary science fiction.</p>")
      (when-let [b1 (first @created)]
        (lib/upsert-annotation! library {:book-id (:id b1) :format "EPUB" :user "local" :type :highlight
                                         :data {:highlighted-text "Light is the left hand of darkness, and darkness the right hand of light."
                                                :notes "Central Gethenian epigraph on duality" :chapter 1}})
        (lib/upsert-annotation! library {:book-id (:id b1) :format "EPUB" :user "local" :type :bookmark
                                         :data {:title "Crossing the Gobrin Ice" :chapter 1}})
        (lib/set-last-read! library {:book-id (:id b1) :format "EPUB" :user "local" :device "web" :cfi "ch:1" :pos-frac 0.5}))))
  library)
