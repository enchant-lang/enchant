;; els.ec — Fast, modern `ls` replacement written in pure Enchant (`ec`).
;;
;; Run via:
;;   ./els [OPTIONS] [PATHS...]
;;   ec run els.ec -- [OPTIONS] [PATHS...]

(ns els
  (:require [clojure.string :as str]))

(def VERSION "0.1.0")

;; ============================================================================
;; ANSI Colors & Styling
;; ============================================================================

(def C-RESET   "\u001b[0m")
(def C-BOLD    "\u001b[1m")
(def C-DIM     "\u001b[2m")
(def C-UNDER   "\u001b[4m")
(def C-RED     "\u001b[31m")
(def C-GREEN   "\u001b[32m")
(def C-YELLOW  "\u001b[33m")
(def C-BLUE    "\u001b[34m")
(def C-MAGENTA "\u001b[35m")
(def C-CYAN    "\u001b[36m")
(def C-WHITE   "\u001b[37m")
(def C-BRED    "\u001b[1;31m")
(def C-BGREEN  "\u001b[1;32m")
(def C-BYELLOW "\u001b[1;33m")
(def C-BBLUE   "\u001b[1;34m")
(def C-BMAG    "\u001b[1;35m")
(def C-BCYAN   "\u001b[1;36m")
(def C-PURPLE  "\u001b[38;5;177m")
(def C-ORANGE  "\u001b[38;5;208m")
(def C-GRAY    "\u001b[38;5;244m")

(def ARCHIVE-EXTS
  #{"tar" "gz" "tgz" "bz2" "xz" "zst" "zip" "7z" "rar" "deb" "rpm" "lz4" "lzma" "cab"})

(def MEDIA-EXTS
  #{"png" "jpg" "jpeg" "gif" "svg" "webp" "ico" "bmp" "avif" "tiff"
    "mp4" "mkv" "webm" "mov" "avi" "mp3" "wav" "flac" "ogg" "m4a" "opus"})

(def DOC-EXTS
  #{"md" "org" "txt" "pdf" "rst" "adoc" "doc" "docx" "epub" "man"})

(def ENCHANT-EXTS
  #{"ec" "bl" "ecimg" "ecidx"})

(def CODE-EXTS
  #{"rs" "py" "js" "ts" "tsx" "jsx" "go" "c" "h" "cpp" "hpp" "cc" "zig"
    "clj" "cljs" "cljc" "edn" "ex" "exs" "erl" "hrl" "hs" "ml" "mli"
    "nix" "sh" "bash" "zsh" "fish" "lua" "rb" "java" "kt" "scala" "sql"
    "toml" "yaml" "yml" "json" "css" "scss" "html" "xml" "Makefile"})

(defn paint [color? code s]
  (if (and color? code (not= code ""))
    (str code s C-RESET)
    (str s)))

;; ============================================================================
;; String & Numeric Helpers
;; ============================================================================

(defn parse-int [s]
  (when (some? s)
    (let [res (ec.str/parse-int (ec.str/trim (str s)))]
      (when (and (not= res :error) (= (second res) ""))
        (first res)))))

(defn repeat-str [n s]
  (if (<= n 0)
    ""
    (apply str (repeat n s))))

(defn write-iolist! [iolist]
  (ec.sys/write-iolist iolist))

(def PAD2-VEC
  ["00" "01" "02" "03" "04" "05" "06" "07" "08" "09"
   "10" "11" "12" "13" "14" "15" "16" "17" "18" "19"
   "20" "21" "22" "23" "24" "25" "26" "27" "28" "29"
   "30" "31" "32" "33" "34" "35" "36" "37" "38" "39"
   "40" "41" "42" "43" "44" "45" "46" "47" "48" "49"
   "50" "51" "52" "53" "54" "55" "56" "57" "58" "59"])

(def DAY-SP-VEC
  [" 0" " 1" " 2" " 3" " 4" " 5" " 6" " 7" " 8" " 9"
   "10" "11" "12" "13" "14" "15" "16" "17" "18" "19"
   "20" "21" "22" "23" "24" "25" "26" "27" "28" "29"
   "30" "31"])

(defn pad2 [n]
  (if (and (>= n 0) (< n 60))
    (nth PAD2-VEC n)
    (if (< n 10) (str "0" n) (str n))))

(defn day-sp [d]
  (if (and (>= d 0) (< d 32))
    (nth DAY-SP-VEC d)
    (str d)))

(defn dir-prefix [dir]
  (cond
    (= dir "") ""
    (= dir "/") "/"
    (ec.str/ends-with? dir "/") dir
    :else (str dir "/")))

(defn pad4 [n]
  (cond
    (< n 10)   (str "000" n)
    (< n 100)  (str "00" n)
    (< n 1000) (str "0" n)
    :else      (str n)))

(def SPACES-VEC
  ["" " " "  " "   " "    " "     " "      " "       "
   "        " "         " "          " "           " "            "])

(defn spaces-str [n]
  (cond
    (<= n 0) ""
    (< n 13) (nth SPACES-VEC n)
    :else (repeat-str n " ")))

(defn safe-ls [dir]
  (try [:ok (ec.io.files/ls dir)] (catch e [:error (str e)])))

(defn safe-read-lines [path]
  (try (ec.io.files/read-lines path) (catch e nil)))

(defn safe-cmd [prog args opts]
  (try (ec.sys/cmd prog args opts) (catch e ["" -1])))

(defn pad-left [s width]
  (let [s (str s)
        len (ec.str/length s)]
    (if (< len width)
      (str (spaces-str (- width len)) s)
      s)))

(defn pad-right [s width]
  (let [s (str s)
        len (ec.str/length s)]
    (if (< len width)
      (str s (spaces-str (- width len)))
      s)))

(defn pad-right-vis [s vis-len width]
  (if (< vis-len width)
    (str s (spaces-str (- width vis-len)))
    s))

(defn pad-left-vis [s vis-len width]
  (if (< vis-len width)
    (str (spaces-str (- width vis-len)) s)
    s))

(defn join-path [dir name]
  (cond
    (= dir "") name
    (= dir "/") (str "/" name)
    (ec.str/ends-with? dir "/") (str dir name)
    :else (str dir "/" name)))

(defn basename [path]
  (let [trimmed (if (and (> (ec.str/length path) 1) (ec.str/ends-with? path "/"))
                  (loop [s path]
                    (if (and (> (ec.str/length s) 1) (ec.str/ends-with? s "/"))
                      (recur (ec.str/subs s 0 (dec (ec.str/length s))))
                      s))
                  path)
        idx (ec.str/last-index-of trimmed "/")]
    (if (nil? idx)
      trimmed
      (if (= trimmed "/")
        "/"
        (ec.str/subs trimmed (inc idx))))))

(defn file-extension [name]
  (let [idx (ec.str/last-index-of name ".")]
    (when (and (some? idx) (> idx 0) (< idx (dec (ec.str/length name))))
      (ec.str/downcase (ec.str/subs name (inc idx))))))

(defn eprintln [& parts]
  (ec.sys/write-err (str (apply str parts) "\n")))

;; ============================================================================
;; Help & CLI Argument Parsing
;; ============================================================================

(def HELP-TEXT
  (str
    "els " VERSION " — Enchant ls replacement\n"
    "\n"
    "USAGE:\n"
    "    els [OPTIONS] [PATHS...]\n"
    "\n"
    "DISPLAY OPTIONS:\n"
    "    -1, --oneline                 List one file per line\n"
    "    -C                            List entries in columns (default on TTY)\n"
    "    -x                            List entries in rows across columns\n"
    "    -l, --long                    Use a long listing format\n"
    "    -g                            Like -l, but do not list owner\n"
    "    -o                            Like -l, but do not list group\n"
    "    -h, --human-readable          Print human-readable sizes (e.g., 4.0K, 1.2M)\n"
    "    -H, --header                  Add a header row to long format\n"
    "    -n, --numeric-uid-gid         Like -l, but list numeric user and group IDs\n"
    "    -F, --classify                Append indicator (*/=@|) to entries\n"
    "    -p                            Append / indicator to directories\n"
    "    -T, --tree                    Recurse into directories as a tree\n"
    "        --level=N, --depth=N      Limit depth of --tree or -R recursion\n"
    "        --icons[=MODE]            Show icons (unicode [default] or emoji)\n"
    "        --no-icons                Disable icons\n"
    "        --git                     Show git status column in long/tree view\n"
    "        --total                   Show item count and total size summary\n"
    "        --json                    Output structured JSON\n"
    "        --color[=WHEN]            Colorize output: auto, always, never\n"
    "        --full-time               Show full ISO timestamp in long format\n"
    "        --time-style=STYLE        Timestamp style: default, iso, long-iso, full-iso\n"
    "\n"
    "FILTERING & TRAVERSAL:\n"
    "    -a, --all                     Do not ignore entries starting with . (includes . and ..)\n"
    "    -A, --almost-all              Do not list implied . and ..\n"
    "    -d, --directory               List directories themselves, not their contents\n"
    "    -L, --dereference             Follow symbolic links\n"
    "    -R, --recursive               List subdirectories recursively\n"
    "\n"
    "SORTING:\n"
    "    -S                            Sort by file size, largest first\n"
    "    -t                            Sort by modification time, newest first\n"
    "    -X                            Sort alphabetically by entry extension\n"
    "    -U                            Do not sort; list in directory order\n"
    "    -r, --reverse                 Reverse order while sorting\n"
    "        --sort=WORD               Sort by: name, size, time, extension, none\n"
    "        --group-directories-first Group directories before files (--dirs-first)\n"
    "\n"
    "MISC:\n"
    "        --help                    Display this help and exit\n"
    "        --version                 Output version information and exit\n"))

(def DEFAULT-OPTS
  {:all false
   :almost-all false
   :layout nil        ;; nil (auto), :long, :oneline, :columns, :across
   :show-owner true
   :show-group true
   :human false
   :header false
   :numeric-ids false
   :classify false
   :slash-dirs false
   :directory false
   :dereference false
   :recursive false
   :tree false
   :max-depth nil
   :icons nil         ;; nil, :unicode, :emoji
   :git false
   :total false
   :json false
   :color :auto       ;; :auto, :always, :never
   :time-style :default
   :sort :name        ;; :name, :size, :time, :extension, :none
   :reverse false
   :dirs-first false
   :help false
   :version false
   :paths []})

(defn apply-short-flag [opts ch]
  (cond
    (= ch "a") (assoc opts :all true :almost-all false)
    (= ch "A") (assoc opts :almost-all true :all false)
    (= ch "l") (assoc opts :layout :long)
    (= ch "g") (assoc opts :layout :long :show-owner false)
    (= ch "o") (assoc opts :layout :long :show-group false)
    (= ch "n") (assoc opts :layout :long :numeric-ids true)
    (= ch "1") (assoc opts :layout :oneline)
    (= ch "C") (assoc opts :layout :columns)
    (= ch "x") (assoc opts :layout :across)
    (= ch "h") (assoc opts :human true)
    (= ch "H") (assoc opts :header true)
    (= ch "F") (assoc opts :classify true)
    (= ch "p") (assoc opts :slash-dirs true)
    (= ch "d") (assoc opts :directory true)
    (= ch "L") (assoc opts :dereference true)
    (= ch "R") (assoc opts :recursive true)
    (= ch "T") (assoc opts :tree true)
    (= ch "S") (assoc opts :sort :size)
    (= ch "t") (assoc opts :sort :time)
    (= ch "X") (assoc opts :sort :extension)
    (= ch "U") (assoc opts :sort :none)
    (= ch "r") (assoc opts :reverse true)
    :else
    (do
      (eprintln "els: invalid option -- '" ch "'")
      (eprintln "Try 'els --help' for more information.")
      (ec.sys/exit 2))))

(def COLOR-MODES
  {"always" :always "yes" :always "force" :always
   "never" :never "no" :never "none" :never
   "auto" :auto "tty" :auto})

(defn parse-color-mode [v]
  (let [m (get COLOR-MODES v)]
    (if (some? m)
      m
      (do
        (eprintln "els: invalid argument '" v "' for '--color'")
        (ec.sys/exit 2)))))

(def SORT-MODES
  {"name" :name "size" :size "time" :time
   "extension" :extension "ext" :extension "none" :none})

(defn parse-sort-mode [v]
  (let [m (get SORT-MODES v)]
    (if (some? m)
      m
      (do
        (eprintln "els: invalid argument '" v "' for '--sort'")
        (ec.sys/exit 2)))))

(def TIME-STYLES
  {"default" :default "iso" :iso "long-iso" :long-iso "full-iso" :full-iso})

(defn parse-time-style [v]
  (let [m (get TIME-STYLES v)]
    (if (some? m)
      m
      (do
        (eprintln "els: invalid argument '" v "' for '--time-style'")
        (ec.sys/exit 2)))))

(defn parse-icons-mode [v]
  (cond
    (or (= v "unicode") (= v "always") (= v "auto")) :unicode
    (= v "emoji") :emoji
    (or (= v "never") (= v "none")) nil
    :else
    (do
      (eprintln "els: invalid argument '" v "' for '--icons'")
      (ec.sys/exit 2))))

(defn parse-depth-val [flag v]
  (let [n (parse-int v)]
    (if (and (some? n) (>= n 1))
      n
      (do
        (eprintln "els: invalid depth '" v "' for '" flag "'")
        (ec.sys/exit 2)))))

(defn parse-args [argv]
  (loop [args (vec argv)
         opts DEFAULT-OPTS
         end-opts? false]
    (if (empty? args)
      (let [paths (:paths opts)]
        (assoc opts :paths (if (empty? paths) ["."] paths)))
      (let [a (first args)
            more (subvec args 1)]
        (cond
          end-opts?
          (recur more (update opts :paths conj a) true)

          (= a "--")
          (recur more opts true)

          (ec.str/starts-with? a "--")
          (let [eq-idx (ec.str/index-of a "=")
                flag (if eq-idx (ec.str/subs a 0 eq-idx) a)
                val (when eq-idx (ec.str/subs a (inc eq-idx)))]
            (cond
              (= flag "--help")      (recur more (assoc opts :help true) false)
              (= flag "--version")   (recur more (assoc opts :version true) false)
              (= flag "--all")       (recur more (assoc opts :all true :almost-all false) false)
              (= flag "--almost-all") (recur more (assoc opts :almost-all true :all false) false)
              (= flag "--long")      (recur more (assoc opts :layout :long) false)
              (= flag "--oneline")   (recur more (assoc opts :layout :oneline) false)
              (= flag "--human-readable") (recur more (assoc opts :human true) false)
              (= flag "--header")    (recur more (assoc opts :header true) false)
              (= flag "--numeric-uid-gid") (recur more (assoc opts :layout :long :numeric-ids true) false)
              (= flag "--classify")  (recur more (assoc opts :classify true) false)
              (= flag "--directory") (recur more (assoc opts :directory true) false)
              (= flag "--dereference") (recur more (assoc opts :dereference true) false)
              (= flag "--recursive") (recur more (assoc opts :recursive true) false)
              (= flag "--tree")      (recur more (assoc opts :tree true) false)
              (= flag "--reverse")   (recur more (assoc opts :reverse true) false)
              (= flag "--git")       (recur more (assoc opts :git true) false)
              (= flag "--total")     (recur more (assoc opts :total true) false)
              (= flag "--json")      (recur more (assoc opts :json true) false)
              (= flag "--full-time") (recur more (assoc opts :layout :long :time-style :full-iso) false)
              (or (= flag "--group-directories-first") (= flag "--dirs-first"))
              (recur more (assoc opts :dirs-first true) false)
              (= flag "--no-icons")  (recur more (assoc opts :icons nil) false)
              (= flag "--icons")
              (recur more (assoc opts :icons (if val (parse-icons-mode val) :unicode)) false)
              (= flag "--color")
              (recur more (assoc opts :color (if val (parse-color-mode val) :always)) false)
              (= flag "--sort")
              (if val
                (recur more (assoc opts :sort (parse-sort-mode val)) false)
                (if (seq more)
                  (recur (subvec more 1) (assoc opts :sort (parse-sort-mode (first more))) false)
                  (do (eprintln "els: option '--sort' requires an argument") (ec.sys/exit 2))))
              (= flag "--time-style")
              (if val
                (recur more (assoc opts :time-style (parse-time-style val)) false)
                (if (seq more)
                  (recur (subvec more 1) (assoc opts :time-style (parse-time-style (first more))) false)
                  (do (eprintln "els: option '--time-style' requires an argument") (ec.sys/exit 2))))
              (or (= flag "--level") (= flag "--depth"))
              (if val
                (recur more (assoc opts :max-depth (parse-depth-val flag val)) false)
                (if (seq more)
                  (recur (subvec more 1) (assoc opts :max-depth (parse-depth-val flag (first more))) false)
                  (do (eprintln "els: option '" flag "' requires an argument") (ec.sys/exit 2))))
              :else
              (do
                (eprintln "els: unrecognized option '" a "'")
                (eprintln "Try 'els --help' for more information.")
                (ec.sys/exit 2))))

          (and (ec.str/starts-with? a "-") (> (ec.str/length a) 1))
          (let [chars (ec.str/graphemes (ec.str/subs a 1))
                next-opts (reduce apply-short-flag opts chars)]
            (recur more next-opts false))

          :else
          (recur more (update opts :paths conj a) false))))))

;; ============================================================================
;; System Tables (/etc/passwd, /etc/group) & Terminal Detection
;; ============================================================================

(defn load-id-table [path]
  (let [lines (safe-read-lines path)]
    (if (nil? lines)
      {}
      (let [n (count lines)]
        (loop [i 0 acc {}]
          (if (>= i n)
            acc
            (let [parts (ec.str/split (ec.str/trim (nth lines i)) ":")]
              (if (>= (count parts) 3)
                (let [id (parse-int (nth parts 2))]
                  (if (some? id)
                    (recur (inc i) (assoc acc id (nth parts 0)))
                    (recur (inc i) acc)))
                (recur (inc i) acc)))))))))

(defn resolve-color? [opts]
  (let [cm (:color opts)]
    (cond
      (= cm :always) true
      (= cm :never)  false
      :else
      (let [force-c (ec.sys/env "CLICOLOR_FORCE")
            no-c    (ec.sys/env "NO_COLOR")]
        (cond
          (and (some? force-c) (not= force-c "") (not= force-c "0")) true
          (some? no-c) false
          :else (ec.tty/isatty?))))))

(defn terminal-width []
  (let [env-cols (parse-int (ec.sys/env "COLUMNS"))]
    (if (and (some? env-cols) (> env-cols 0))
      env-cols
      (let [sz (ec.tty/size)
            cols (:cols sz)]
        (if (and (some? cols) (> cols 0)) cols 80)))))

;; ============================================================================
;; Metadata, Mode, Size & Time Formatting
;; ============================================================================

(defn mode->ftype [mode]
  (let [fmt (bit-and mode 61440)] ;; 0o170000
    (cond
      (= fmt 32768) :regular  ;; 0o100000 (most common first!)
      (= fmt 16384) :dir      ;; 0o040000
      (= fmt 40960) :symlink  ;; 0o120000
      (= fmt 24576) :block    ;; 0o060000
      (= fmt 8192)  :char     ;; 0o020000
      (= fmt 4096)  :fifo     ;; 0o010000
      (= fmt 49152) :socket   ;; 0o140000
      :else         :other)))

(defn ftype-char [ftype]
  (cond
    (= ftype :regular) "-"
    (= ftype :dir)     "d"
    (= ftype :symlink) "l"
    (= ftype :block)   "b"
    (= ftype :char)    "c"
    (= ftype :fifo)    "p"
    (= ftype :socket)  "s"
    :else              "-"))

(def COMMON-MODES
  {33261 "-rwxr-xr-x" ;; 0o100755
   41471 "lrwxrwxrwx" ;; 0o120777
   33188 "-rw-r--r--" ;; 0o100644
   16877 "drwxr-xr-x" ;; 0o040755
   33277 "-rwxrwxr-x" ;; 0o100775
   33204 "-rw-rw-r--" ;; 0o100664
   16893 "drwxrwxr-x" ;; 0o040775
   33152 "-rw-------" ;; 0o100600
   16832 "drwx------" ;; 0o040700
   33216 "-rwx------" ;; 0o100700
   33060 "-r--r--r--" ;; 0o100444
   33024 "-r--------" ;; 0o100400
   17407 "drwxrwxrwt" ;; 0o041777
   17389 "drwxr-xr-t" ;; 0o041755
   33279 "-rwxrwxrwx" ;; 0o100777
   16895 "drwxrwxrwx" ;; 0o040777
   })

(defn mode->perm-string-slow [mode]
  (let [ft (ftype-char (mode->ftype mode))
        ur (if (not= 0 (bit-and mode 256)) "r" "-")
        uw (if (not= 0 (bit-and mode 128)) "w" "-")
        ux (let [suid (not= 0 (bit-and mode 2048))
                 ex   (not= 0 (bit-and mode 64))]
             (if suid (if ex "s" "S") (if ex "x" "-")))
        gr (if (not= 0 (bit-and mode 32)) "r" "-")
        gw (if (not= 0 (bit-and mode 16)) "w" "-")
        gx (let [sgid (not= 0 (bit-and mode 1024))
                 ex   (not= 0 (bit-and mode 8))]
             (if sgid (if ex "s" "S") (if ex "x" "-")))
        or_ (if (not= 0 (bit-and mode 4)) "r" "-")
        ow (if (not= 0 (bit-and mode 2)) "w" "-")
        ox (let [stk (not= 0 (bit-and mode 512))
                 ex  (not= 0 (bit-and mode 1))]
             (if stk (if ex "t" "T") (if ex "x" "-")))]
    (str ft ur uw ux gr gw gx or_ ow ox)))

(defn mode->perm-string [mode]
  (or (get COMMON-MODES mode) (mode->perm-string-slow mode)))

(def PERM-CHAR-COLOR
  {"r" C-YELLOW "w" C-RED "x" C-GREEN
   "s" C-BGREEN "S" C-BRED "t" C-BCYAN "T" C-BRED})

(def FT-CHAR-COLOR
  {"d" C-BBLUE "l" C-CYAN "b" C-BYELLOW "c" C-BYELLOW "p" C-YELLOW "s" C-MAGENTA})

(defn colorize-perm [color? perm]
  (if-not color?
    perm
    (let [cs (ec.str/graphemes perm)
          ft (nth cs 0)
          ft-col (get FT-CHAR-COLOR ft C-DIM)
          n (count cs)]
      (loop [i 1 acc (paint true ft-col ft)]
        (if (>= i n)
          acc
          (let [c (nth cs i)
                col (get PERM-CHAR-COLOR c C-DIM)]
            (recur (inc i) (str acc (paint true col c)))))))))

(defn format-one-decimal [num denom]
  (if (= denom 0)
    "0"
    (let [tenths (quot (+ (* num 10) (quot denom 2)) denom)
          whole (quot tenths 10)
          frac (rem tenths 10)]
      (if (>= whole 10)
        (str whole)
        (str whole "." frac)))))

(defn format-size-raw [size human?]
  (if-not human?
    (str size)
    (cond
      (< size 1024)           (str size "B")
      (< size 1048576)        (str (format-one-decimal size 1024) "K")
      (< size 1073741824)     (str (format-one-decimal size 1048576) "M")
      (< size 1099511627776)  (str (format-one-decimal size 1073741824) "G")
      :else                   (str (format-one-decimal size 1099511627776) "T"))))

(defn size-color [size]
  (cond
    (< size 1024)       C-GREEN
    (< size 1048576)    C-BGREEN
    (< size 1073741824) C-YELLOW
    :else               C-BRED))

(def MONTH-NAMES
  ["Jan" "Feb" "Mar" "Apr" "May" "Jun" "Jul" "Aug" "Sep" "Oct" "Nov" "Dec"])

(defn time-width-for [time-style]
  (cond
    (= time-style :default)  12
    (= time-style :full-iso) 19
    (= time-style :long-iso) 16
    :else                    11))

(defn format-time [mtime now-s time-style]
  (let [[st dt] (ec.core.time/from-unix mtime :second)]
    (if (not= st :ok)
      "            "
      (let [yr (:year dt)
            mo (:month dt)
            dy (:day dt)
            hr (:hour dt)
            mi (:minute dt)
            sc (:second dt)
            mon-str (nth MONTH-NAMES (max 0 (min 11 (dec mo))))
            dsp (day-sp dy)
            recent? (and (>= mtime (- now-s 15552000)) (<= mtime (+ now-s 3600)))]
        (cond
          (= time-style :default)
          (if recent?
            (str mon-str " " dsp " " (pad2 hr) ":" (pad2 mi))
            (str mon-str " " dsp "  " (pad4 yr)))

          (= time-style :full-iso)
          (str (pad4 yr) "-" (pad2 mo) "-" (pad2 dy) " " (pad2 hr) ":" (pad2 mi) ":" (pad2 sc))

          (= time-style :long-iso)
          (str (pad4 yr) "-" (pad2 mo) "-" (pad2 dy) " " (pad2 hr) ":" (pad2 mi))

          :else ;; :iso
          (if recent?
            (str (pad2 mo) "-" (pad2 dy) " " (pad2 hr) ":" (pad2 mi))
            (str (pad4 yr) "-" (pad2 mo) "-" (pad2 dy) " ")))))))

;; ============================================================================
;; Entry Construction (stat/lstat + symlink inspection)
;; ============================================================================

(defn stat-entry [path name opts]
  (let [res (if (:dereference opts)
              (ec.io.files/stat path)
              (ec.io.files/lstat path))]
    (if (= (first res) :error)
      {:error (second res) :path path :name name}
      (let [m (second res)
            mode (:mode m)
            ftype (mode->ftype mode)
            exec? (and (= ftype :regular) (not= 0 (bit-and mode 73)))
            is-link? (= ftype :symlink)
            link-target (when (and is-link? (:need-link-target? opts))
                          (let [rl (ec.io.files/read-link path)]
                            (when (= (first rl) :ok) (second rl))))
            target-stat (when (and is-link? (:check-links? opts))
                          (ec.io.files/stat path))
            broken-link? (and is-link? (some? target-stat) (= (first target-stat) :error))
            link-is-dir? (and is-link?
                              (some? target-stat)
                              (= (first target-stat) :ok)
                              (= (:type (second target-stat)) :directory))
            ext (when (or (:need-ext? opts) (= (:sort opts) :extension))
                  (file-extension name))]
        {:name name
         :path path
         :size (:size m)
         :mode mode
         :perm (if (:need-perm? opts) (mode->perm-string mode) nil)
         :ftype ftype
         :mtime (:mtime m)
         :ctime (:ctime m)
         :uid (:uid m)
         :gid (:gid m)
         :exec? exec?
         :link-target link-target
         :broken-link? broken-link?
         :link-is-dir? link-is-dir?
         :ext ext}))))

;; ============================================================================
;; Entry Styling: Colors, Indicators, Icons
;; ============================================================================

(defn entry-color [e]
  (let [ft (:ftype e)
        ext (:ext e)]
    (cond
      (= ft :dir)     C-BBLUE
      (:broken-link? e) C-BRED
      (= ft :symlink) C-BCYAN
      (= ft :fifo)    C-YELLOW
      (= ft :socket)  C-BMAG
      (or (= ft :block) (= ft :char)) C-BYELLOW
      (:exec? e)      C-BGREEN
      (contains? ENCHANT-EXTS ext) C-PURPLE
      (contains? ARCHIVE-EXTS ext) C-RED
      (contains? MEDIA-EXTS ext)   C-MAGENTA
      (contains? DOC-EXTS ext)     C-CYAN
      (ec.str/starts-with? (:name e) ".") C-GRAY
      :else           nil)))

(defn entry-indicator [e opts]
  (cond
    (:classify opts)
    (let [ft (:ftype e)]
      (cond
        (= ft :dir)     "/"
        (= ft :symlink) "@"
        (= ft :fifo)    "|"
        (= ft :socket)  "="
        (:exec? e)      "*"
        :else           ""))

    (:slash-dirs opts)
    (if (or (= (:ftype e) :dir) (:link-is-dir? e)) "/" "")

    :else ""))

(defn entry-icon [e opts]
  (let [mode (:icons opts)
        ft (:ftype e)
        ext (:ext e)]
    (cond
      (nil? mode) ["" 0]

      (= mode :emoji)
      (let [ic (cond
                 (= ft :dir)     "📁"
                 (:broken-link? e) "💥"
                 (= ft :symlink) "🔗"
                 (:exec? e)      "⚡"
                 (contains? ENCHANT-EXTS ext) "✨"
                 (contains? ARCHIVE-EXTS ext) "📦"
                 (contains? MEDIA-EXTS ext)   "🖼️"
                 (contains? DOC-EXTS ext)     "📝"
                 (contains? CODE-EXTS ext)    "💻"
                 :else           "📄")]
        [(str ic " ") 3])

      :else ;; :unicode (safe single-width glyphs)
      (let [ic (cond
                 (= ft :dir)     "▸"
                 (:broken-link? e) "✗"
                 (= ft :symlink) "→"
                 (:exec? e)      "★"
                 (contains? ENCHANT-EXTS ext) "✦"
                 (contains? ARCHIVE-EXTS ext) "◆"
                 (contains? MEDIA-EXTS ext)   "◈"
                 (contains? DOC-EXTS ext)     "≡"
                 (contains? CODE-EXTS ext)    "◇"
                 :else           "·")]
        [(str ic " ") 2]))))

;; Returns [rendered-string visual-width]
(defn render-entry-name [e opts color? show-link-target?]
  (if (and (not color?) (nil? (:icons opts)) (not (:classify opts)) (not (:slash-dirs opts)))
    (let [name-s (:name e)]
      (if (and show-link-target? (= (:ftype e) :symlink) (some? (:link-target e)))
        (let [tgt (:link-target e)]
          [(str name-s " -> " tgt) (+ (ec.str/length name-s) 4 (ec.str/length tgt))])
        [name-s (ec.str/length name-s)]))
    (let [[icon icon-w] (entry-icon e opts)
          ind (entry-indicator e opts)
          col (entry-color e)
          name-s (:name e)
          colored-icon (if (and color? (> icon-w 0)) (paint true (or col C-DIM) icon) icon)
          colored-name (paint color? col name-s)
          ind-str (if (= ind "") "" (paint color? C-DIM ind))
          base-str (str colored-icon colored-name ind-str)
          base-w (+ icon-w (ec.str/length name-s) (ec.str/length ind))]
      (if (and show-link-target? (= (:ftype e) :symlink) (some? (:link-target e)))
        (let [tgt (:link-target e)
              arrow (paint color? C-DIM " -> ")
              tgt-col (cond
                        (:broken-link? e) C-BRED
                        (:link-is-dir? e) C-BBLUE
                        :else C-CYAN)
              tgt-str (paint color? tgt-col tgt)]
          [(str base-str arrow tgt-str) (+ base-w 4 (ec.str/length tgt))])
        [base-str base-w]))))

;; ============================================================================
;; Git Status Integration (--git)
;; ============================================================================

(defn mark-parent-dirs [root rel m]
  (loop [p rel acc m]
    (let [sl (ec.str/last-index-of p "/")]
      (if (nil? sl)
        acc
        (let [parent (ec.str/subs p 0 sl)
              pabs (join-path root parent)]
          (recur parent
                 (if (contains? acc pabs) acc (assoc acc pabs " M"))))))))

(defn load-git-status [dir]
  (let [[top-out top-code] (safe-cmd "git" ["rev-parse" "--show-toplevel"] {:cd dir})]
    (if (not= top-code 0)
      nil
      (let [root (ec.str/trim top-out)
            [st-out st-code] (safe-cmd "git" ["status" "--porcelain" "-uall"] {:cd root})]
        (if (not= st-code 0)
          nil
          (let [lines (ec.str/split st-out "\n")
                n (count lines)
                status-map
                (loop [i 0 acc {}]
                  (if (>= i n)
                    acc
                    (let [line (nth lines i)]
                      (if (< (ec.str/length line) 4)
                        (recur (inc i) acc)
                        (let [xy (ec.str/subs line 0 2)
                              raw-path (ec.str/subs line 3)
                              arrow (ec.str/index-of raw-path " -> ")
                              rel (if arrow (ec.str/subs raw-path (+ arrow 4)) raw-path)
                              rel (if (and (ec.str/starts-with? rel "\"")
                                           (ec.str/ends-with? rel "\""))
                                    (ec.str/subs rel 1 (dec (ec.str/length rel)))
                                    rel)
                              abs (join-path root rel)
                              acc1 (assoc acc abs xy)]
                          (recur (inc i) (mark-parent-dirs root rel acc1)))))))]
            {:root root :statuses status-map}))))))

(defn git-code-for [git-info path]
  (if (nil? git-info)
    "--"
    (let [abs (ec.io.files/expand-path path)
          st (get (:statuses git-info) abs)]
      (if (nil? st) "--" st))))

(defn colorize-git-ch [c staged?]
  (cond
    (= c " ") (paint true C-DIM "-")
    (= c "?") (paint true C-RED "?")
    (= c "!") (paint true C-GRAY "!")
    (= c "M") (paint true (if staged? C-GREEN C-YELLOW) "M")
    (= c "A") (paint true C-BGREEN "A")
    (= c "D") (paint true C-BRED "D")
    (= c "R") (paint true C-CYAN "R")
    (= c "U") (paint true C-BMAG "U")
    :else     (paint true C-YELLOW c)))

(defn colorize-git-code [color? code]
  (if-not color?
    code
    (if (= code "--")
      (paint true C-DIM "--")
      (str (colorize-git-ch (ec.str/subs code 0 1) true)
           (colorize-git-ch (ec.str/subs code 1 2) false)))))

;; ============================================================================
;; Sorting
;; ============================================================================

(defn partition-dirs-first [entries rev?]
  (let [n (count entries)]
    (loop [i 0 dirs [] files []]
      (if (>= i n)
        (if rev?
          (into (vec (reverse dirs)) (reverse files))
          (into dirs files))
        (let [e (nth entries i)]
          (if (= (:ftype e) :dir)
            (recur (inc i) (conj dirs e) files)
            (recur (inc i) dirs (conj files e))))))))

(defn sort-entries [opts entries]
  (if (<= (count entries) 1)
    (vec entries)
    (let [s (:sort opts)
          rev? (:reverse opts)
          sorted
          (cond
            (= s :none)
            (vec entries)

            (and (= s :name) (:presorted? opts))
            (vec entries)

            (= s :size)
            (sort-by :size > entries)

            (= s :time)
            (sort-by :mtime > entries)

            (= s :extension)
            (sort-by (fn [e] [(or (:ext e) "") (ec.str/downcase (:name e)) (:name e)]) entries)

            :else
            (sort-by (fn [e] [(ec.str/downcase (:name e)) (:name e)]) entries))
          final (if rev? (vec (reverse sorted)) sorted)]
      (if (:dirs-first opts)
        (partition-dirs-first final false)
        final))))

;; ============================================================================
;; Directory Reading
;; ============================================================================

(defn filter-dir-names [raw-names opts]
  (let [filtered (if (or (:all opts) (:almost-all opts))
                   raw-names
                   (filterv (fn [nm] (not (ec.str/starts-with? nm "."))) raw-names))]
    (if (:all opts)
      (into ["." ".."] filtered)
      filtered)))

(defn read-dir-entries [dir opts]
  (let [all? (or (:all opts) (:almost-all opts))
        res (ec.io.files/ls-stat dir {:dereference (:dereference opts)
                                :read-links (:need-link-target? opts)
                                :check-links (:check-links? opts)
                                :all all?
                                :include-dots (:all opts)})]
    (if (= (first res) :error)
      res
      (let [raw (second res)
            pfx (dir-prefix dir)
            need-perm? (:need-perm? opts)
            need-ext? (or (:need-ext? opts) (= (:sort opts) :extension))
            entries (mapv (fn [m]
                            (let [nm (:name m)
                                  mode (:mode m)
                                  ftype (mode->ftype mode)]
                              {:name nm
                               :path (str pfx nm)
                               :size (:size m)
                               :mode mode
                               :perm (if need-perm? (mode->perm-string mode) nil)
                               :ftype ftype
                               :mtime (:mtime m)
                               :ctime (:ctime m)
                               :uid (:uid m)
                               :gid (:gid m)
                               :exec? (and (= ftype :regular) (not= 0 (bit-and mode 73)))
                               :link-target (:link-target m)
                               :broken-link? (:broken-link m)
                               :link-is-dir? (:link-is-dir m)
                               :ext (if need-ext? (file-extension nm) nil)}))
                          raw)]
        [:ok (sort-entries (assoc opts :presorted? true) entries)]))))

;; ============================================================================
;; Renderers: Oneline, Multi-Column Grid, Long, Tree, JSON
;; ============================================================================

(defn effective-layout [opts tty?]
  (or (:layout opts)
      (if tty? :columns :oneline)))

(defn render-oneline [entries opts color?]
  (when (seq entries)
    (write-iolist!
      (mapv (fn [e]
              (let [[s _] (render-entry-name e opts color? false)]
                [s "\n"]))
            entries))))

(defn calc-col-width [widths n ncols nrows c across?]
  (if across?
    (loop [r 0 m 0]
      (if (>= r nrows)
        m
        (let [idx (+ (* r ncols) c)]
          (if (< idx n)
            (recur (inc r) (max m (nth widths idx)))
            m))))
    (let [start (* c nrows)
          end (min n (+ start nrows))]
      (loop [idx start m 0]
        (if (>= idx end)
          m
          (recur (inc idx) (max m (nth widths idx))))))))

(defn fit-grid-columns [widths term-w across?]
  (let [n (count widths)
        gap 2]
    (if (<= n 1)
      [1 (if (= n 1) [(first widths)] [])]
      (let [max-cols (min n (max 1 (quot (+ term-w gap) (+ 1 gap))))]
        (loop [ncols max-cols]
          (if (<= ncols 1)
            [1 [(reduce max 0 widths)]]
            (let [nrows (if (not= ncols 0) (quot (+ n ncols -1) ncols) n)
                  col-widths
                  (filterv
                    (fn [w] (> w 0))
                    (mapv
                      (fn [c] (calc-col-width widths n ncols nrows c across?))
                      (range ncols)))
                  used-n (count col-widths)
                  total-w (+ (reduce + 0 col-widths) (* gap (max 0 (dec used-n))))]
              (if (<= total-w term-w)
                [(max 1 used-n) col-widths]
                (recur (dec ncols))))))))))

(defn render-grid-pairs [rendered term-w across?]
  (when (seq rendered)
    (let [n (count rendered)
          widths (mapv second rendered)
          [raw-ncols col-widths] (fit-grid-columns widths term-w across?)
          ncols (if (> raw-ncols 0) raw-ncols 1)
          nrows (if (not= ncols 0) (quot (+ n ncols -1) ncols) n)
          out
          (mapv
            (fn [r]
              (let [cells
                    (mapv
                      (fn [c]
                        (let [idx (if across?
                                    (+ (* r ncols) c)
                                    (+ (* c nrows) r))]
                          (if (>= idx n)
                            ""
                            (let [[s w] (nth rendered idx)
                                  last-in-row? (if across?
                                                 (or (= c (dec ncols)) (>= (inc idx) n))
                                                 (or (= c (dec ncols)) (>= (+ (* (inc c) nrows) r) n)))]
                              (if last-in-row?
                                s
                                [s (spaces-str (- (+ (nth col-widths c) 2) w))])))))
                      (range ncols))]
                [cells "\n"]))
            (range nrows))]
      (write-iolist! out))))

(defn render-grid [entries opts color? term-w across?]
  (when (seq entries)
    (render-grid-pairs
      (mapv (fn [e] (render-entry-name e opts color? false)) entries)
      term-w
      across?)))

(defn render-long-rows [rows opts color? ctx]
  (let [users (:users ctx)
        groups (:groups ctx)
        now-s (:now-s ctx)
        git-info (:git-info ctx)
        show-owner? (:show-owner opts)
        show-group? (:show-group opts)
        show-git? (:git opts)
        num-ids? (:numeric-ids opts)
        human? (:human opts)
        header? (:header opts)
        tstyle (:time-style opts)
        plain-name? (and (not color?) (nil? (:icons opts)) (not (:classify opts)) (not (:slash-dirs opts)))
        prepared
        (mapv
          (fn [row]
            (let [entry (:entry row)
                  sz-str (format-size-raw (:size entry) human?)
                  u-str (if show-owner?
                          (if num-ids?
                            (str (:uid entry))
                            (get users (:uid entry) (str (:uid entry))))
                          "")
                  g-str (if show-group?
                          (if num-ids?
                            (str (:gid entry))
                            (get groups (:gid entry) (str (:gid entry))))
                          "")
                  t-str (format-time (:mtime entry) now-s tstyle)
                  git-str (when show-git? (git-code-for git-info (:path entry)))
                  nm-str (if plain-name?
                           (if (and (= (:ftype entry) :symlink) (some? (:link-target entry)))
                             (str (:name entry) " -> " (:link-target entry))
                             (:name entry))
                           (first (render-entry-name entry opts color? true)))]
              [entry
               (or (:prefix row) "")
               (or (:perm entry) (mode->perm-string (:mode entry)))
               sz-str (ec.str/length sz-str)
               u-str (ec.str/length u-str)
               g-str (ec.str/length g-str)
               t-str
               git-str
               nm-str]))
          rows)
        n (count prepared)
        [sz-w u-w g-w]
        (loop [i 0 sw (if header? 4 1) uw (if header? 4 1) gw (if header? 5 1)]
          (if (>= i n)
            [sw uw gw]
            (let [r (nth prepared i)]
              (recur (inc i)
                     (max sw (nth r 4))
                     (max uw (nth r 6))
                     (max gw (nth r 8))))))
        t-w (max (if header? 13 1) (time-width-for tstyle))
        t-pad (spaces-str (- t-w (time-width-for tstyle)))
        perm-pad (if header? " " "")
        git-pad  (if header? "  " " ")
        hdr-part (if (and header? (> n 0))
                   [(paint color? (str C-UNDER C-DIM)
                           (str (pad-right "Permissions" 11) " "
                                (pad-left "Size" sz-w) " "
                                (when show-owner? (str (pad-right "User" u-w) " "))
                                (when show-group? (str (pad-right "Group" g-w) " "))
                                (pad-right "Date Modified" t-w) " "
                                (when show-git? "Git ")
                                "Name"))
                    "\n"]
                   "")
        _fast-done
        (when (and (> n 0) (not color?) (not header?) (not show-git?))
          (let [b (ec.buf/new (* n 96))]
            (loop [i 0]
              (if (>= i n)
                (do (ec.sys/write-out (ec.buf/freeze b)) true)
                (let [r (nth prepared i)
                      pfx (nth r 1)
                      perm (nth r 2)
                      sz-str (nth r 3)
                      sz-len (nth r 4)
                      u-str (nth r 5)
                      u-len (nth r 6)
                      g-str (nth r 7)
                      g-len (nth r 8)
                      t-str (nth r 9)
                      nm-str (nth r 11)]
                  (ec.buf/push! b perm)
                  (ec.buf/push-u8! b 32)
                  (when (> sz-w sz-len) (ec.buf/push! b (spaces-str (- sz-w sz-len))))
                  (ec.buf/push! b sz-str)
                  (ec.buf/push-u8! b 32)
                  (when show-owner?
                    (ec.buf/push! b u-str)
                    (when (> u-w u-len) (ec.buf/push! b (spaces-str (- u-w u-len))))
                    (ec.buf/push-u8! b 32))
                  (when show-group?
                    (ec.buf/push! b g-str)
                    (when (> g-w g-len) (ec.buf/push! b (spaces-str (- g-w g-len))))
                    (ec.buf/push-u8! b 32))
                  (ec.buf/push! b t-str)
                  (ec.buf/push! b t-pad)
                  (ec.buf/push-u8! b 32)
                  (when (not= pfx "") (ec.buf/push! b pfx))
                  (ec.buf/push! b nm-str)
                  (ec.buf/push-u8! b 10)
                  (recur (inc i)))))))
        body
        (when-not _fast-done
          (mapv
          (fn [r]
            (let [e (nth r 0)
                  pfx (nth r 1)
                  perm (nth r 2)
                  sz-str (nth r 3)
                  sz-len (nth r 4)
                  u-str (nth r 5)
                  u-len (nth r 6)
                  g-str (nth r 7)
                  g-len (nth r 8)
                  t-str (nth r 9)
                  git-str (nth r 10)
                  nm-str (nth r 11)
                  perm-s (if color? (colorize-perm true perm) perm)
                  sz-s (if color?
                         (let [sp (str (spaces-str (- sz-w sz-len)) sz-str)]
                           (if (= (:ftype e) :dir)
                             (paint true C-DIM sp)
                             (paint true (size-color (:size e)) sp)))
                         [(spaces-str (- sz-w sz-len)) sz-str])
                  u-part (if show-owner?
                           (if color?
                             [(paint true C-YELLOW (str u-str (spaces-str (- u-w u-len)))) " "]
                             [u-str (spaces-str (- u-w u-len)) " "])
                           "")
                  g-part (if show-group?
                           (if color?
                             [(paint true C-DIM (str g-str (spaces-str (- g-w g-len)))) " "]
                             [g-str (spaces-str (- g-w g-len)) " "])
                           "")
                  t-part (if color?
                           (paint true C-BLUE (str t-str t-pad))
                           [t-str t-pad])
                  git-part (if show-git?
                             [(if color? (colorize-git-code true git-str) git-str) git-pad]
                             "")
                  pfx-part (if (= pfx "") "" (if color? (paint true C-DIM pfx) pfx))]
              [perm-s perm-pad " " sz-s " " u-part g-part t-part " " git-part pfx-part nm-str "\n"]))
          prepared))]
    (when (and (> n 0) (not _fast-done))
      (write-iolist! [hdr-part body]))))

(defn- int-width [n]
  (cond
    (< n 10) 1
    (< n 100) 2
    (< n 1000) 3
    (< n 10000) 4
    (< n 100000) 5
    (< n 1000000) 6
    (< n 10000000) 7
    (< n 100000000) 8
    (< n 1000000000) 9
    :else (ec.str/length (str n))))

(defn render-long [entries opts color? ctx]
  (let [entries (if (vector? entries) entries (vec entries))
        n (count entries)
        header? (:header opts)
        show-git? (:git opts)
        human? (:human opts)
        plain-name? (and (not color?) (nil? (:icons opts)) (not (:classify opts)) (not (:slash-dirs opts)))]
    (if (and (> n 0) (not color?) (not header?) (not show-git?) plain-name?)
      ;; Zero-alloc linear ByteBuf fast path: bypasses {:entry :prefix} & 12-elem prepared vectors,
      ;; memoizes mode->perm and minute-bucket->time-str, and formats sizes via fmt_i64_stack!
      (let [users (:users ctx)
            groups (:groups ctx)
            now-s (:now-s ctx)
            show-owner? (:show-owner opts)
            show-group? (:show-group opts)
            num-ids? (:numeric-ids opts)
            tstyle (:time-style opts)
            sec-prec? (= tstyle :full-iso)
            recent-lo (- now-s 15552000)
            recent-hi (+ now-s 3600)
            ;; Pass 1: compute column widths [sz-w u-w g-w] with zero per-row allocations
            [sz-w u-w g-w]
            (loop [i 0 sw 1 uw 1 gw 1]
              (if (>= i n)
                [sw uw gw]
                (let [e (nth entries i)
                      sl (if human?
                           (ec.str/length (format-size-raw (:size e) true))
                           (int-width (:size e)))
                      ul (if show-owner?
                           (let [uid (:uid e)
                                 us (if num-ids? (str uid) (get users uid (str uid)))]
                             (ec.str/length us))
                           0)
                      gl (if show-group?
                           (let [gid (:gid e)
                                 gs (if num-ids? (str gid) (get groups gid (str gid)))]
                             (ec.str/length gs))
                           0)]
                  (recur (inc i) (max sw sl) (max uw ul) (max gw gl)))))
            b (ec.buf/new (* n 96))]
        ;; Pass 2: single linear ByteBuf write with mode & minute-bucket memoization
        (loop [i 0 perm-cache {} time-cache {}]
          (if (>= i n)
            (ec.sys/write-out (ec.buf/freeze b))
            (let [e (nth entries i)
                  m (:mode e)
                  p0 (or (:perm e) (get perm-cache m))
                  perm (or p0 (mode->perm-string m))
                  perm-cache2 (if p0 perm-cache (assoc perm-cache m perm))
                  sz (:size e)
                  mt (:mtime e)
                  tk (if sec-prec?
                       mt
                       (let [rec (if (and (>= mt recent-lo) (<= mt recent-hi)) 1 0)]
                         (+ (* (quot mt 60) 2) rec)))
                  t0 (get time-cache tk)
                  t-str (or t0 (format-time mt now-s tstyle))
                  time-cache2 (if t0 time-cache (assoc time-cache tk t-str))]
              (ec.buf/push! b perm)
              (ec.buf/push-u8! b 32)
              (if human?
                (let [ss (format-size-raw sz true)
                      sl (ec.str/length ss)]
                  (when (> sz-w sl) (ec.buf/push! b (spaces-str (- sz-w sl))))
                  (ec.buf/push! b ss))
                (let [sl (int-width sz)]
                  (when (> sz-w sl) (ec.buf/push! b (spaces-str (- sz-w sl))))
                  (ec.buf/push! b sz)))
              (ec.buf/push-u8! b 32)
              (when show-owner?
                (let [uid (:uid e)
                      us (if num-ids? (str uid) (get users uid (str uid)))
                      ul (ec.str/length us)]
                  (ec.buf/push! b us)
                  (when (> u-w ul) (ec.buf/push! b (spaces-str (- u-w ul))))
                  (ec.buf/push-u8! b 32)))
              (when show-group?
                (let [gid (:gid e)
                      gs (if num-ids? (str gid) (get groups gid (str gid)))
                      gl (ec.str/length gs)]
                  (ec.buf/push! b gs)
                  (when (> g-w gl) (ec.buf/push! b (spaces-str (- g-w gl))))
                  (ec.buf/push-u8! b 32)))
              (ec.buf/push! b t-str)
              (ec.buf/push-u8! b 32)
              (ec.buf/push! b (:name e))
              (when (and (= (:ftype e) :symlink) (some? (:link-target e)))
                (ec.buf/push! b " -> ")
                (ec.buf/push! b (:link-target e)))
              (ec.buf/push-u8! b 10)
              (recur (inc i) perm-cache2 time-cache2)))))
      (render-long-rows (mapv (fn [e] {:entry e :prefix ""}) entries) opts color? ctx))))

(defn print-summary [entries opts color?]
  (when (:total opts)
    (let [n (count entries)
          ndirs (reduce (fn [c e] (if (= (:ftype e) :dir) (inc c) c)) 0 entries)
          nfiles (- n ndirs)
          tot-bytes (reduce (fn [s e] (+ s (:size e))) 0 entries)
          sz-str (format-size-raw tot-bytes true)]
      (println (paint color? C-DIM
                 (str "total " n " items (" ndirs " dirs, " nfiles " files), " sz-str))))))

;; ============================================================================
;; ============================================================================
;; Tree Traversal (--tree / -T) — Pure error count return (zero mutable atoms!)
;; ============================================================================

(defn collect-tree-rows [dir opts depth prefix-stack]
  (let [max-d (:max-depth opts)]
    (if (and (some? max-d) (> depth max-d))
      [[] 0]
      (let [[st res] (read-dir-entries dir opts)]
        (if (= st :error)
          (do
            (eprintln "els: cannot open directory '" dir "': " res)
            [[] 1])
          (let [entries (filterv (fn [e] (and (not= (:name e) ".") (not= (:name e) ".."))) res)
                total (count entries)]
            (loop [i 0 acc [] errs 0]
              (if (>= i total)
                [acc errs]
                (let [e (nth entries i)
                      last? (= i (dec total))
                      branch (if last? "└── " "├── ")
                      pfx (str (apply str prefix-stack) branch)
                      acc1 (conj acc {:entry e :prefix pfx})
                      can-descend? (and (= (:ftype e) :dir)
                                        (or (nil? max-d) (< depth max-d)))]
                  (if can-descend?
                    (let [next-stack (conj prefix-stack (if last? "    " "│   "))
                          [sub-rows sub-errs] (collect-tree-rows (:path e) opts (inc depth) next-stack)]
                      (recur (inc i) (into acc1 sub-rows) (+ errs sub-errs)))
                    (recur (inc i) acc1 errs)))))))))))

(defn render-tree [root-path opts color? ctx]
  (let [root-e (stat-entry root-path root-path opts)]
    (if (:error root-e)
      (do
        (eprintln "els: cannot access '" root-path "': " (:error root-e))
        1)
      (let [long? (= (:layout opts) :long)
            git-info (when (:git opts) (load-git-status (if (= (:ftype root-e) :dir) root-path ".")))
            ctx2 (assoc ctx :git-info git-info)]
        (if (not= (:ftype root-e) :dir)
          (do
            (if long?
              (render-long [root-e] opts color? ctx2)
              (let [[s _] (render-entry-name root-e opts color? true)]
                (println s)))
            0)
          (let [[rows errs] (collect-tree-rows root-path opts 1 [])]
            (if long?
              (do
                (render-long-rows (into [{:entry root-e :prefix ""}] rows) opts color? ctx2)
                (print-summary (mapv :entry rows) opts color?))
              (do
                (let [[rs _] (render-entry-name root-e opts color? false)]
                  (println rs))
                (let [out (mapv (fn [row]
                                  (let [entry (:entry row)
                                        prefix (:prefix row)
                                        [ns _] (render-entry-name entry opts color? true)
                                        git-s (if (:git opts)
                                                [(colorize-git-code color? (git-code-for git-info (:path entry))) " "]
                                                "")]
                                    [git-s (paint color? C-DIM prefix) ns "\n"]))
                                rows)]
                  (when (seq out) (write-iolist! out)))
                (print-summary (mapv :entry rows) opts color?)))
            errs))))))

;; ============================================================================
;; JSON Output (--json)
;; ============================================================================

(defn entry->json-map [e ctx git-info]
  (let [base {:name (:name e)
              :path (:path e)
              :type (name (:ftype e))
              :size (:size e)
              :mode (:mode e)
              :permissions (:perm e)
              :mtime (:mtime e)
              :ctime (:ctime e)
              :uid (:uid e)
              :gid (:gid e)
              :user (get (:users ctx) (:uid e) (str (:uid e)))
              :group (get (:groups ctx) (:gid e) (str (:gid e)))
              :executable (:exec? e)}
        m1 (if (= (:ftype e) :symlink)
             (assoc base :link_target (:link-target e) :broken_link (:broken-link? e))
             base)
        m2 (if git-info
             (assoc m1 :git_status (git-code-for git-info (:path e)))
             m1)]
    m2))

(defn collect-json-for-dir [dir opts ctx depth]
  (let [[st res] (read-dir-entries dir opts)]
    (if (= st :error)
      (do
        (eprintln "els: cannot open directory '" dir "': " res)
        [[] 1])
      (let [git-info (when (:git opts) (load-git-status dir))
            max-d (:max-depth opts)
            n (count res)]
        (loop [i 0 acc [] errs 0]
          (if (>= i n)
            [acc errs]
            (let [e (nth res i)
                  m (entry->json-map e ctx git-info)]
              (if (and (or (:recursive opts) (:tree opts))
                       (= (:ftype e) :dir)
                       (not= (:name e) ".")
                       (not= (:name e) "..")
                       (or (nil? max-d) (< depth max-d)))
                (let [[children sub-errs] (collect-json-for-dir (:path e) opts ctx (inc depth))]
                  (recur (inc i) (conj acc (assoc m :children children)) (+ errs sub-errs)))
                (recur (inc i) (conj acc m) errs)))))))))

;; ============================================================================
;; Directory Listing & Recursive Traversal
;; ============================================================================

(defn render-layout [layout entries opts color? term-w ctx]
  (cond
    (= layout :long)    (render-long entries opts color? ctx)
    (= layout :columns) (render-grid entries opts color? term-w false)
    (= layout :across)  (render-grid entries opts color? term-w true)
    :else               (render-oneline entries opts color?)))

(defn list-directory-fast [dir opts layout term-w]
  (let [[st raw-names] (safe-ls dir)]
    (if (= st :error)
      (do
        (eprintln "els: cannot open directory '" dir "': " raw-names)
        1)
      (let [raw (filter-dir-names raw-names opts)
            names (if (:reverse opts) (vec (reverse raw)) raw)]
        (when (seq names)
          (cond
            (= layout :columns)
            (render-grid-pairs (mapv (fn [nm] [nm (ec.str/length nm)]) names) term-w false)

            (= layout :across)
            (render-grid-pairs (mapv (fn [nm] [nm (ec.str/length nm)]) names) term-w true)

            :else ;; :oneline
            (let [n (count names)
                  b (ec.buf/new (* n 32))]
              (loop [i 0]
                (if (>= i n)
                  (ec.sys/write-out (ec.buf/freeze b))
                  (do
                    (ec.buf/push! b (nth names i))
                    (ec.buf/push-u8! b 10)
                    (recur (inc i))))))))
        0))))

(defn list-directory [dir opts color? tty? term-w ctx show-header? depth]
  (when show-header?
    (println (str (paint color? C-BOLD dir) ":")))
  (let [layout (effective-layout opts tty?)
        can-fast? (and (not= layout :long)
                       (not color?)
                       (not (:classify opts))
                       (not (:slash-dirs opts))
                       (not (:dirs-first opts))
                       (nil? (:icons opts))
                       (not (:recursive opts))
                       (not (:total opts))
                       (not (:git opts))
                       (or (= (:sort opts) :name) (= (:sort opts) :none)))]
    (if can-fast?
      (list-directory-fast dir opts layout term-w)
      (let [[st entries] (read-dir-entries dir opts)]
        (if (= st :error)
          (do
            (eprintln "els: cannot open directory '" dir "': " entries)
            1)
          (let [git-info (when (:git opts) (load-git-status dir))
                ctx2 (assoc ctx :git-info git-info)]
            (render-layout layout entries opts color? term-w ctx2)
            (print-summary entries opts color?)
            (if (:recursive opts)
              (let [max-d (:max-depth opts)]
                (if (or (nil? max-d) (< depth max-d))
                  (let [subdirs (filterv (fn [e]
                                           (and (= (:ftype e) :dir)
                                                (not= (:name e) ".")
                                                (not= (:name e) "..")))
                                         entries)
                        ns (count subdirs)]
                    (loop [i 0 errs 0]
                      (if (>= i ns)
                        errs
                        (do
                          (println "")
                          (recur (inc i)
                                 (+ errs (list-directory (:path (nth subdirs i)) opts color? tty? term-w ctx true (inc depth))))))))
                  0))
              0)))))))

;; ============================================================================
;; Main Entrypoint
;; ============================================================================

(defn main []
  (let [raw-opts (parse-args (ec.sys/argv))]
    (when (:help raw-opts)
      (ec.sys/write-out HELP-TEXT)
      (ec.sys/exit 0))
    (when (:version raw-opts)
      (println (str "els " VERSION " (Enchant native)"))
      (ec.sys/exit 0))

    (let [tty? (ec.tty/isatty?)
          color? (resolve-color? raw-opts)
          layout (effective-layout raw-opts tty?)
          long? (= layout :long)
          json? (:json raw-opts)
          opts (assoc raw-opts
                      :need-link-target? (or long? (:tree raw-opts) json?)
                      :check-links? (or color? (:slash-dirs raw-opts) json?)
                      :need-ext? (or color? (some? (:icons raw-opts)) (= (:sort raw-opts) :extension))
                      :need-perm? (or long? json?))
          term-w (if (or (= layout :columns) (= layout :across)) (terminal-width) 80)
          need-ids? (or long? json?)
          ctx {:users (if (and need-ids? (not (:numeric-ids opts)) (or (:show-owner opts) json?))
                        (load-id-table "/etc/passwd")
                        {})
               :groups (if (and need-ids? (not (:numeric-ids opts)) (or (:show-group opts) json?))
                         (load-id-table "/etc/group")
                         {})
               :now-s (if long? (ec.core.time/unix-now :second) 0)}
          paths (:paths opts)
          total-errs
          (cond
            ;; JSON mode
            (:json opts)
            (let [np (count paths)
                  [items errs]
                  (loop [i 0 acc [] errs 0]
                    (if (>= i np)
                      [acc errs]
                      (let [p (nth paths i)
                            e (stat-entry p p opts)]
                        (if (:error e)
                          (do
                            (eprintln "els: cannot access '" p "': " (:error e))
                            (recur (inc i) acc (inc errs)))
                          (if (and (= (:ftype e) :dir) (not (:directory opts)))
                            (let [[dir-items de] (collect-json-for-dir p opts ctx 1)]
                              (if (= np 1)
                                (recur (inc i) (into acc dir-items) (+ errs de))
                                (recur (inc i)
                                       (conj acc (assoc (entry->json-map e ctx nil) :entries dir-items))
                                       (+ errs de))))
                            (recur (inc i)
                                   (conj acc (entry->json-map e ctx (when (:git opts) (load-git-status "."))))
                                   errs))))))]
              (println (ec.data.json/encode items))
              errs)

            ;; Tree mode
            (:tree opts)
            (let [n (count paths)]
              (loop [idx 0 errs 0]
                (if (>= idx n)
                  errs
                  (do
                    (when (> idx 0) (println ""))
                    (recur (inc idx) (+ errs (render-tree (nth paths idx) opts color? ctx)))))))

            ;; Standard / Recursive mode
            :else
            (let [np (count paths)
                  [raw-files raw-dirs stat-errs]
                  (loop [i 0 files [] dirs [] errs 0]
                    (if (>= i np)
                      [files dirs errs]
                      (let [p (nth paths i)
                            e (stat-entry p p opts)]
                        (cond
                          (:error e)
                          (do
                            (eprintln "els: cannot access '" p "': " (:error e))
                            (recur (inc i) files dirs (inc errs)))

                          (and (= (:ftype e) :dir) (not (:directory opts)))
                          (recur (inc i) files (conj dirs e) errs)

                          :else
                          (recur (inc i) (conj files e) dirs errs)))))
                  file-entries (sort-entries opts raw-files)
                  dir-entries (sort-entries opts raw-dirs)
                  multi-target? (> np 1)
                  layout (effective-layout opts tty?)]
              (when (seq file-entries)
                (let [git-info (when (:git opts) (load-git-status "."))
                      ctx2 (assoc ctx :git-info git-info)]
                  (render-layout layout file-entries opts color? term-w ctx2)))
              (let [nd (count dir-entries)]
                (loop [idx 0 errs stat-errs]
                  (if (>= idx nd)
                    errs
                    (do
                      (when (or (seq file-entries) (> idx 0))
                        (println ""))
                      (recur (inc idx)
                             (+ errs
                                (list-directory (:path (nth dir-entries idx))
                                                opts
                                                color?
                                                tty?
                                                term-w
                                                ctx
                                                (or multi-target? (:recursive opts))
                                                1)))))))))]

      (when (> total-errs 0)
        (ec.sys/exit 2)))))

(when-not (or (= (ec.sys/env "ELS_BUILD_IMAGE") "1")
              (= (ec.sys/env "ENCHANT_BUILD_IMAGE") "1"))
  (main))
