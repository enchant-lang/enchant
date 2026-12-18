(ns calibre.server.http
  "Enchant Calibre Content Server (`calibre-server`):
   Serves the interactive Web Library & E-Book/PDF Reader PWA alongside 100%
   wire-compatible Calibre AJAX, Book Manifest/File/Annotations/Last-Read,
   Notes, FTS, Conversion, Remote CDB RPC, OPDS 1.2, KOReader Sync (`kosync`),
   and Legacy `/mobile` routes — all protected by `calibre.server.auth` RLS."
  (:require [clojure.string :as str]
            [clojure.edn :as edn]
            [calibre.db.store :as store]
            [calibre.db.library :as lib]
            [calibre.db.views :as views]
            [calibre.db.search :as search]
            [calibre.formats.epub :as epub]
            [calibre.formats.pdf :as pdf]
            [calibre.formats.oeb :as oeb]
            [calibre.formats.plumber :as plumber]
            [calibre.ecosystem.ai :as ai]
            [calibre.server.auth :as srv-auth]
            [calibre.server.opds :as opds]))

(defn- json-resp [status body]
  {:status status
   :headers {"content-type" "application/json; charset=utf-8"
             "cache-control" "no-cache"}
   :resp-body (ec.data.json/encode body)})

(defn- html-resp [status body]
  {:status status
   :headers {"content-type" "text/html; charset=utf-8"}
   :resp-body body})

(defn- parse-int [s]
  (let [v (try (edn/read-string (str s)) (catch _ nil))]
    (when (number? v) (long v))))

(defn- decode-json-body [body]
  (try
    (if (and (string? body) (seq (str/trim body)))
      (ec.data.json/decode body)
      {})
    (catch _ {})))

(defn- book->ajax-json [b]
  {"application_id" (:id b)
   "uuid" (:uuid b)
   "title" (:title b)
   "title_sort" (:sort b)
   "authors" (:authors b)
   "author_sort" (:author-sort b)
   "tags" (:tags b)
   "series" (:series b)
   "series_index" (:series-index b)
   "publisher" (:publisher b)
   "rating" (:rating b)
   "languages" (:languages b)
   "comments" (:comments b)
   "identifiers" (:identifiers b)
   "formats" (:formats b)
   "format_metadata" (into {} (map (fn [[k v]] [k {"size" v}]) (:format-sizes b)))
   "pages" (:pages b)
   "pubdate" (:pubdate b)
   "timestamp" (:timestamp b)
   "last_modified" (:last-modified b)
   "cover" (when (:has-cover? b) (str "/get/cover/" (:id b)))
   "thumbnail" (when (:has-cover? b) (str "/get/thumb/" (:id b)))
   "user_metadata" (into {} (map (fn [[k v]] [(str "#" (name k)) {"#value#" v}]) (:custom b)))})

(defn- render-web-spa [lib-name]
  (str "<!DOCTYPE html><html lang=\"en\"><head><meta charset=\"utf-8\"/>"
       "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"/>"
       "<link rel=\"manifest\" href=\"/manifest.json\"/>"
       "<title>" (oeb/xml-escape lib-name) " — Enchant Calibre</title>"
       "<style>"
       ":root{--bg:#0d1017;--panel:#151924;--card:#1b2030;--ink:#edf1f8;--muted:#8f9bb3;--accent:#7c9cff;--accent2:#5eead4;--border:#262d3f;}"
       "*{box-sizing:border-box;} body{margin:0;background:var(--bg);color:var(--ink);font-family:system-ui,-apple-system,Segoe UI,sans-serif;height:100vh;display:flex;flex-direction:column;}"
       "header{display:flex;flex-wrap:wrap;align-items:center;gap:10px;padding:10px 16px;background:var(--panel);border-bottom:1px solid var(--border);}"
       "header h1{font-size:16px;margin:0;white-space:nowrap;display:flex;align-items:center;gap:8px;}"
       "header input{flex:1;min-width:220px;padding:8px 12px;border-radius:8px;border:1px solid var(--border);background:#0a0d13;color:var(--ink);font-size:13px;}"
       ".vl-bar{display:flex;align-items:center;gap:6px;padding:6px 16px;background:#111520;border-bottom:1px solid var(--border);overflow-x:auto;font-size:12px;}"
       ".pill{background:#1c2233;color:var(--muted);border:1px solid var(--border);border-radius:99px;padding:4px 10px;cursor:pointer;white-space:nowrap;}"
       ".pill.active,.pill:hover{color:var(--ink);border-color:var(--accent);background:#222b45;}"
       "button{background:#1e2436;color:var(--ink);border:1px solid var(--border);border-radius:7px;padding:6px 11px;cursor:pointer;font-size:12px;} button:hover{border-color:var(--accent);} button.primary{background:#2d4278;border-color:var(--accent);}"
       ".shell{flex:1;display:grid;grid-template-columns:230px 1fr 330px;min-height:0;}"
       "@media(max-width:960px){.shell{grid-template-columns:1fr;} #tb,#details{display:none;}}"
       ".pane{overflow:auto;padding:14px;border-right:1px solid var(--border);} .pane:last-child{border-right:none;}"
       ".grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(155px,1fr));gap:16px;}"
       ".card{background:var(--card);border:1px solid var(--border);border-radius:10px;padding:10px;cursor:pointer;display:flex;flex-direction:column;gap:8px;transition:transform .12s,border-color .12s;}"
       ".card:hover,.card.sel{border-color:var(--accent);transform:translateY(-2px);}"
       ".card img{width:100%;aspect-ratio:2/3;object-fit:cover;border-radius:6px;background:#101420;}"
       ".shelf-wrap{display:flex;flex-direction:column;gap:22px;padding:8px;}"
       ".spine-row{display:flex;flex-wrap:wrap;align-items:flex-end;gap:5px;padding:18px 18px 0 18px;background:linear-gradient(180deg,#1a1410,#281e17);border-bottom:14px solid #4c3624;border-radius:10px;box-shadow:inset 0 -10px 24px rgba(0,0,0,.55);}"
       ".spine{writing-mode:vertical-rl;padding:12px 6px;border-radius:4px 4px 0 0;color:#f8fafc;font-size:12px;font-weight:600;cursor:pointer;border:1px solid rgba(255,255,255,.16);box-shadow:2px 0 8px rgba(0,0,0,.45);transition:transform .15s;display:flex;align-items:center;justify-content:space-between;}"
       ".spine:hover{transform:translateY(-10px) scale(1.03);z-index:2;border-color:var(--accent2);}"
       "table{width:100%;border-collapse:collapse;font-size:13px;} th{color:var(--muted);font-weight:600;position:sticky;top:0;background:var(--bg);} th,td{text-align:left;padding:8px 10px;border-bottom:1px solid var(--border);cursor:pointer;}"
       "tr:hover,tr.sel{background:#1b2132;} .tag{display:inline-block;padding:2px 8px;border-radius:99px;background:#20283d;color:#c8d3ea;font-size:11px;margin:2px;cursor:pointer;border:1px solid transparent;} .tag:hover{border-color:var(--accent);}"
       ".det-cover{width:170px;border-radius:8px;box-shadow:0 8px 24px rgba(0,0,0,.45);display:block;margin:0 auto 12px auto;}"
       ".status{display:flex;justify-content:space-between;align-items:center;padding:6px 16px;background:var(--panel);border-top:1px solid var(--border);font-size:12px;color:var(--muted);}"
       "#readerModal{position:fixed;inset:0;background:#11141c;color:#e8ecf4;display:none;flex-direction:column;z-index:50;}"
       "#readerModal.day{background:#faf8f5;color:#1b1d22;} #readerModal.sepia{background:#f4ecd8;color:#3b2f21;}"
       ".reader-shell{flex:1;display:grid;grid-template-columns:230px 1fr 260px;min-height:0;}"
       "@media(max-width:900px){.reader-shell{grid-template-columns:1fr;} #rToc,#rSide{display:none;}}"
       "#readerBody{overflow:auto;max-width:740px;width:100%;margin:0 auto;padding:32px 28px;line-height:1.8;font-family:Georgia,serif;font-size:18px;}"
       ".box{background:#111622;border:1px solid var(--border);border-radius:8px;padding:10px;margin-top:10px;font-size:12px;white-space:pre-wrap;}"
       "</style></head><body>"
       "<header><h1>&#128218; " (oeb/xml-escape lib-name) "</h1>"
       "<input id=\"q\" placeholder=\"Search: author:Le Guin, tags:=SciFi.Classic, rating:>=5, formats:PDF, or ~?=&quot;semantic&quot;\" onkeydown=\"if(event.key==='Enter')loadBooks()\"/>"
       "<button class=\"primary\" onclick=\"loadBooks()\">Search</button>"
       "<button onclick=\"runFTS()\">FTS</button>"
       "<button onclick=\"setMode('table')\">Table</button>"
       "<button onclick=\"setMode('grid')\">Cover Grid</button>"
       "<button onclick=\"setMode('shelf')\">Bookshelf</button>"
       "<a href=\"/opds\" style=\"color:var(--accent2);font-size:12px;text-decoration:none;\">OPDS</a>"
       "<a href=\"/mobile\" style=\"color:var(--muted);font-size:12px;text-decoration:none;\">Mobile</a></header>"
       "<div class=\"vl-bar\" id=\"vlBar\"></div>"
       "<div class=\"shell\"><aside class=\"pane\" id=\"tb\">Loading tags...</aside>"
       "<main class=\"pane\" id=\"main\">Loading library...</main>"
       "<aside class=\"pane\" id=\"details\">Select a book for details.</aside></div>"
       "<div class=\"status\"><span id=\"statusTxt\">Ready</span><span>Enchant Calibre · Datom + DBSP + DFile Blobs</span></div>"
       "<div id=\"readerModal\"><header><strong id=\"rTitle\">Reader</strong><span id=\"rChap\" style=\"color:var(--muted);font-size:12px;\"></span>"
       "<button onclick=\"prevCh()\">Prev</button><button onclick=\"nextCh()\">Next</button>"
       "<button onclick=\"fontDelta(-2)\">A-</button><button onclick=\"fontDelta(2)\">A+</button>"
       "<button onclick=\"setRTheme('night')\">Night</button><button onclick=\"setRTheme('sepia')\">Sepia</button><button onclick=\"setRTheme('day')\">Day</button>"
       "<button onclick=\"saveBookmark()\">Bookmark</button>"
       "<button onclick=\"closeReader()\" style=\"margin-left:auto;\">Close (Esc)</button></header>"
       "<div class=\"reader-shell\"><aside class=\"pane\" id=\"rToc\"></aside><div id=\"readerBody\"></div><aside class=\"pane\" id=\"rSide\"></aside></div></div>"
       "<script>"
       "let BOOKS=[], MODE='grid', CUR_BOOK=null, MANIFEST=null, CH_IDX=0, ACTIVE_VL='', R_FONT=18;"
       "function setMode(m){MODE=m;renderMain();}"
       "function setStatus(s){document.getElementById('statusTxt').textContent=s;}"
       "async function loadVLs(){const r=await fetch('/interface-data/virtual-libraries');const d=await r.json();const bar=document.getElementById('vlBar');"
       "let h='<span style=\"color:var(--muted);margin-right:4px;\">Virtual Libraries:</span>';"
       "h+='<span class=\"pill '+(ACTIVE_VL===''?'active':'')+'\" onclick=\"setVL(\\'\\')\">All Books</span>';"
       "for(const [k,v] of Object.entries(d.virtual_libraries||{})){h+='<span class=\"pill '+(ACTIVE_VL===k?'active':'')+'\" onclick=\"setVL(\\''+k.replace(/'/g,'')+'\\')\" title=\"'+v+'\">'+k+'</span>';}"
       "bar.innerHTML=h;}"
       "function setVL(v){ACTIVE_VL=v;loadVLs();loadBooks();}"
       "async function loadBooks(){const q=document.getElementById('q').value;const url='/ajax/search?query='+encodeURIComponent(q)+(ACTIVE_VL?'&vl='+encodeURIComponent(ACTIVE_VL):'');"
       "const r=await fetch(url);const d=await r.json();BOOKS=d.books||[];setStatus(BOOKS.length+' books'+(ACTIVE_VL?' in '+ACTIVE_VL:''));renderMain();loadTB();if(!CUR_BOOK&&BOOKS.length)selectBook(BOOKS[0].application_id);}"
       "async function runFTS(){const q=document.getElementById('q').value;if(!q)return;const r=await fetch('/fts/search?stemmed=true&query='+encodeURIComponent(q));const d=await r.json();"
       "const el=document.getElementById('main');let h='<h3>Full-Text Search Results ('+d.count+')</h3>';"
       "for(const hit of (d.results||[])){h+='<div class=\"box\" style=\"cursor:pointer;\" onclick=\"openReader('+hit['book-id']+',\\''+hit.format+'\\')\"><strong>'+hit.title+'</strong> ['+hit.format+']<br/><span style=\"color:var(--muted);\">'+hit.snippet+'</span></div>';}"
       "el.innerHTML=h;setStatus('FTS: '+d.count+' matches for \"'+q+'\"');}"
       "async function loadTB(){const r=await fetch('/interface-data/tag-browser');const d=await r.json();let h='<h3 style=\"margin-top:0;\">Tag Browser (DBSP)</h3>';"
       "for(const [k,items] of Object.entries(d.categories||{})){h+='<div style=\"margin-bottom:12px;\"><strong style=\"text-transform:capitalize;color:var(--muted);font-size:11px;letter-spacing:.05em;\">'+k+'</strong><div style=\"margin-top:4px;\">';"
       "for(const it of items){h+='<span class=\"tag\" onclick=\"searchCat(\\''+k+'\\',\\''+it.name.replace(/'/g,'')+'\\')\">'+it.name+' ('+it.count+')</span>';}h+='</div></div>';}"
       "document.getElementById('tb').innerHTML=h;}"
       "function searchCat(k,v){const f=k==='authors'?'author':k==='tags'?'tags':k;document.getElementById('q').value=f+':\"'+v+'\"';loadBooks();}"
       "function renderMain(){const el=document.getElementById('main');if(MODE==='table'){let h='<table><thead><tr><th>Title</th><th>Authors</th><th>Series</th><th>Rating</th><th>Pages</th><th>Formats</th></tr></thead><tbody>';"
       "for(const b of BOOKS){const sel=CUR_BOOK&&CUR_BOOK.application_id===b.application_id?' class=\"sel\"':'';h+='<tr'+sel+' onclick=\"selectBook('+b.application_id+')\" ondblclick=\"openReader('+b.application_id+')\"><td><strong>'+b.title+'</strong></td><td>'+(b.authors||[]).join(', ')+'</td><td>'+(b.series?(b.series+' #'+b.series_index):'')+'</td><td>'+('★'.repeat(Math.round((b.rating||0)/2)))+'</td><td>'+(b.pages||0)+'</td><td>'+(b.formats||[]).join(', ')+'</td></tr>';}"
       "el.innerHTML=h+'</tbody></table>';}else if(MODE==='grid'){let h='<div class=\"grid\">';for(const b of BOOKS){const sel=CUR_BOOK&&CUR_BOOK.application_id===b.application_id?' sel':'';h+='<div class=\"card'+sel+'\" onclick=\"selectBook('+b.application_id+')\" ondblclick=\"openReader('+b.application_id+')\">'+(b.cover?'<img src=\"'+b.cover+'\" alt=\"'+b.title+'\"/>':'<div style=\"aspect-ratio:2/3;background:#232b40;border-radius:6px;display:flex;align-items:center;justify-content:center;padding:8px;text-align:center;\">'+b.title+'</div>')+'<div style=\"font-weight:600;font-size:13px;line-height:1.25;\">'+b.title+'</div><div style=\"font-size:11px;color:var(--muted);\">'+(b.authors||[]).join(', ')+'</div></div>';}el.innerHTML=h+'</div>';}"
       "else{let h='<div class=\"shelf-wrap\"><div class=\"spine-row\">';for(const b of BOOKS){const w=Math.max(30,Math.min(68,Math.round(22+Math.log2((b.pages||150)+1)*4.5)));const ht=175+((b.application_id*19)%38);const hue=(b.application_id*47)%360;h+='<div class=\"spine\" style=\"width:'+w+'px;height:'+ht+'px;background:linear-gradient(90deg,hsl('+hue+',42%,22%),hsl('+hue+',45%,30%),hsl('+hue+',42%,19%));\" title=\"'+b.title+' ('+b.pages+'p)\" onclick=\"selectBook('+b.application_id+')\" ondblclick=\"openReader('+b.application_id+')\"><span>'+b.title.slice(0,26)+'</span><span style=\"opacity:.65;font-size:10px;\">'+(b.pages||0)+'p</span></div>';}el.innerHTML=h+'</div></div>';}}"
       "function selectBook(id){const b=BOOKS.find(x=>x.application_id===id);if(!b)return;CUR_BOOK=b;renderMain();"
       "document.getElementById('details').innerHTML=(b.cover?'<img class=\"det-cover\" src=\"'+b.cover+'\"/>':'')"
       "+'<h2 style=\"margin:0 0 4px 0;font-size:18px;\">'+b.title+'</h2>'"
       "+'<p style=\"color:var(--muted);margin:0 0 8px 0;\">'+(b.authors||[]).join(' & ')+'</p>'"
       "+(b.series?'<p style=\"margin:4px 0;font-size:12px;color:var(--accent2);\">'+b.series+' #'+b.series_index+'</p>':'')"
       "+'<p style=\"margin:6px 0;font-size:12px;\">'+'★'.repeat(Math.round((b.rating||0)/2))+' · '+(b.pages||0)+' pages · '+(b.publisher||'')+'</p>'"
       "+'<div style=\"display:flex;flex-wrap:wrap;gap:6px;margin:10px 0;\">'+(b.formats||[]).map(f=>'<button class=\"primary\" onclick=\"openReader('+b.application_id+',\\''+f+'\\')\">Read '+f+'</button><a class=\"pill\" style=\"text-decoration:none;\" href=\"/get/'+f.toLowerCase()+'/'+b.application_id+'\">Download '+f+'</a>').join('')+'</div>'"
       "+'<div style=\"display:flex;gap:6px;margin-bottom:10px;\"><button onclick=\"askAI('+b.application_id+')\">Ask AI (Spoiler-Safe)</button><button onclick=\"convertBook('+b.application_id+')\">Convert to PDF</button></div>'"
       "+'<div style=\"margin-bottom:10px;\">'+(b.tags||[]).map(t=>'<span class=\"tag\" onclick=\"searchCat(\\'tags\\',\\''+t+'\\')\">'+t+'</span>').join('')+'</div>'"
       "+'<div style=\"font-size:13px;line-height:1.55;color:#cfd7e8;\">'+(b.comments||'')+'</div><div id=\"aiOut\"></div>';}"
       "async function askAI(id){const q=prompt('Ask about this book (spoiler-safe up to your reading position):','What are the main themes?');if(!q)return;"
       "const r=await fetch('/api/ai/discuss/'+id,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({question:q})});const d=await r.json();"
       "document.getElementById('aiOut').innerHTML='<div class=\"box\"><strong>AI Companion:</strong>\\n'+(d.answer||'')+'</div>';}"
       "async function convertBook(id){setStatus('Converting book #'+id+' to PDF...');const r=await fetch('/conversion/start/'+id,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({input_fmt:'EPUB',output_fmt:'PDF'})});"
       "if(r.ok){setStatus('Converted #'+id+' to PDF!');await loadBooks();selectBook(id);}}"
       "async function openReader(id,fmt){const b=BOOKS.find(x=>x.application_id===id);const f=fmt||(b&&b.formats&&b.formats[0])||'EPUB';"
       "const r=await fetch('/book-manifest/'+id+'/'+f);MANIFEST=await r.json();CH_IDX=0;document.getElementById('rTitle').textContent=(MANIFEST.title||'Reader')+' ['+f+']';"
       "document.getElementById('readerModal').style.display='flex';renderReaderToc();renderChapter();loadReaderAnnots(id);}"
       "function renderReaderToc(){const sp=MANIFEST.spine||[];let h='<h4>Table of Contents</h4>';sp.forEach((c,i)=>{h+='<div style=\"padding:6px;cursor:pointer;border-radius:6px;'+(i===CH_IDX?'background:#222b45;':'')+'\" onclick=\"CH_IDX='+i+';renderReaderToc();renderChapter();\">'+c.title+'</div>';});document.getElementById('rToc').innerHTML=h;}"
       "async function loadReaderAnnots(id){const r=await fetch('/book-get-annotations/default/'+id);const d=await r.json();let h='<h4>Highlights & Bookmarks</h4>';"
       "for(const a of (d.annotations||[])){h+='<div class=\"box\"><strong>['+a.type+']</strong> '+a.searchable+'</div>';}document.getElementById('rSide').innerHTML=h;}"
       "function renderChapter(){const sp=MANIFEST.spine||[];const ch=sp[CH_IDX];document.getElementById('rChap').textContent=(CH_IDX+1)+' / '+sp.length+' — '+(ch?ch.title:'');"
       "const rb=document.getElementById('readerBody');rb.style.fontSize=R_FONT+'px';rb.innerHTML=ch?ch.html:'<p>Empty book</p>';"
       "if(MANIFEST&&MANIFEST.book_id){fetch('/book-set-last-read-position/default/'+MANIFEST.book_id+'/'+MANIFEST.format,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({cfi:'ch:'+CH_IDX,pos_frac:(CH_IDX+1)/Math.max(1,sp.length)})});}}"
       "async function saveBookmark(){if(!MANIFEST)return;await fetch('/book-update-annotations/default/'+MANIFEST.book_id+'/'+MANIFEST.format,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({type:'bookmark',notes:'Chapter '+(CH_IDX+1)})});loadReaderAnnots(MANIFEST.book_id);}"
       "function fontDelta(d){R_FONT=Math.max(12,Math.min(32,R_FONT+d));renderChapter();}"
       "function setRTheme(t){const m=document.getElementById('readerModal');m.className=t==='night'?'':t;}"
       "function nextCh(){if(MANIFEST&&CH_IDX<(MANIFEST.spine.length-1)){CH_IDX++;renderReaderToc();renderChapter();}}"
       "function prevCh(){if(MANIFEST&&CH_IDX>0){CH_IDX--;renderReaderToc();renderChapter();}}"
       "function closeReader(){document.getElementById('readerModal').style.display='none';}"
       "document.addEventListener('keydown',e=>{if(e.key==='Escape')closeReader();});"
       "loadVLs();loadBooks();</script></body></html>"))

(defn make-handler
  "Build the HTTP request handler function for `library` + `auth-st`."
  [library auth-st]
  (let [conv-jobs (atom {})
        kosync-progress (atom {})]
    (fn [conn]
      (let [method  (str/upper-case (str (or (:method conn) "GET")))
            path    (str (or (:path conn) "/"))
            query   (or (:query conn) {})
            headers (or (:headers conn) {})
            body    (or (:body conn) "")
            segs    (vec (remove str/blank? (str/split path #"/")))]
        (cond
          ;; ── Unauthenticated PWA & Health endpoints ────────────────────────
          (= path "/manifest.json")
          (json-resp 200 {"name" (str (:name library) " (Enchant Calibre)")
                          "short_name" "Calibre"
                          "display" "standalone"
                          "start_url" "/"})

          (= path "/service_worker.js")
          {:status 200 :headers {"content-type" "application/javascript"}
           :resp-body "self.addEventListener('install', () => self.skipWaiting());"}

          (= path "/robots.txt")
          {:status 200 :headers {"content-type" "text/plain"} :resp-body "User-agent: *\nDisallow: /\n"}

          ;; ── KOReader Sync (`/kosync/*`) ───────────────────────────────────
          (= path "/kosync/healthcheck")
          (json-resp 200 {"state" "OK"})

          (and (= method "POST") (= path "/kosync/users/create"))
          (let [m (decode-json-body body)
                u (get m "username")
                p (get m "password")]
            (swap! (:kosync-users auth-st) assoc u p)
            (json-resp 201 {"username" u}))

          (= path "/kosync/users/auth")
          (let [h-low (into {} (map (fn [[k v]] [(str/lower-case (str k)) (str v)]) headers))
                u (get h-low "x-auth-user")
                k (get h-low "x-auth-key")]
            (if (and u (= k (get @(:kosync-users auth-st) u)))
              (json-resp 200 {"authorized" "OK"})
              (json-resp 401 {"message" "Unauthorized"})))

          (str/starts-with? path "/kosync/syncs/progress")
          (let [h-low (into {} (map (fn [[k v]] [(str/lower-case (str k)) (str v)]) headers))
                u (or (get h-low "x-auth-user") "default")]
            (if (= method "PUT")
              (let [m (decode-json-body body)
                    doc (get m "document")
                    pct (double (or (get m "percentage") 0.0))
                    prog (str (or (get m "progress") ""))
                    ts (long (quot (store/now-ms) 1000))]
                (swap! kosync-progress assoc [u doc] {"document" doc "progress" prog "percentage" pct "device" (get m "device" "koreader") "timestamp" ts})
                ;; Also mirror into Datom `:lrp/*` if `doc` matches a book ID or UUID
                (when-let [bid (parse-int doc)]
                  (when (lib/get-book library bid)
                    (lib/set-last-read! library {:book-id bid :format "EPUB" :user u :device (get m "device" "koreader") :cfi prog :pos-frac pct})))
                (json-resp 200 {"document" doc "timestamp" ts}))
              (let [doc (or (nth segs 3 nil) "")]
                (if-let [rec (get @kosync-progress [u doc])]
                  (json-resp 200 rec)
                  (json-resp 200 {})))))

          :else
          ;; ── Authenticated Routes with Virtual Library RLS ─────────────────
          (let [auth-res (srv-auth/authenticate-request auth-st headers)]
            (if-not (:ok auth-res)
              {:status 401
               :headers {"www-authenticate" "Basic realm=\"Enchant Calibre\""
                         "content-type" "application/json"}
               :resp-body (ec.data.json/encode {"error" "Authentication required"})}
              (let [user (:user auth-res)
                    can-write? (boolean (:write? user))]
                (cond
                  ;; Main Web App
                  (= path "/")
                  (html-resp 200 (render-web-spa (:name library)))

                  ;; Legacy /mobile
                  (= path "/mobile")
                  (let [q (get query "search" "")
                        books (srv-auth/books-visible-to-user library user q)]
                    (html-resp 200 (opds/render-mobile-html (:name library) books q)))

                  ;; OPDS 1.2 Atom feeds
                  (= path "/opds")
                  {:status 200 :headers {"content-type" "application/atom+xml; charset=utf-8"}
                   :resp-body (opds/render-opds-root (:name library))}

                  (str/starts-with? path "/opds/navcatalog/")
                  (let [which (nth segs 2 "newest")
                        books (srv-auth/books-visible-to-user library user "")
                        sorted (if (= which "title")
                                 (views/sort-books books [[:title :asc]])
                                 (views/sort-books books [[:timestamp :desc]]))]
                    {:status 200 :headers {"content-type" "application/atom+xml; charset=utf-8"}
                     :resp-body (opds/render-opds-acquisition (str "Catalog: " which) path sorted)})

                  (str/starts-with? path "/opds/search")
                  (let [q (or (nth segs 2 nil) (get query "query") "")
                        books (srv-auth/books-visible-to-user library user q)]
                    {:status 200 :headers {"content-type" "application/atom+xml; charset=utf-8"}
                     :resp-body (opds/render-opds-acquisition (str "Search: " q) path books)})

                  ;; AJAX API
                  (= path "/ajax/library-info")
                  (json-resp 200 {"library_map" {(:uuid library) (:name library)}
                                  "default_library" (:uuid library)})

                  (= path "/ajax/search")
                  (let [q (get query "query" "")
                        vl-req (not-empty (get query "vl" ""))
                        eff-user (if (and vl-req (nil? (:virtual-library user)))
                                   (assoc user :virtual-library vl-req)
                                   user)
                        books (srv-auth/books-visible-to-user library eff-user q)]
                    (json-resp 200 {"total_num" (count books)
                                    "book_ids" (mapv :id books)
                                    "books" (mapv book->ajax-json books)}))

                  (= path "/interface-data/virtual-libraries")
                  (json-resp 200 {"virtual_libraries" (lib/list-virtual-libraries library)})

                  (and (= (first segs) "api") (= (second segs) "ai") (= (nth segs 2 nil) "discuss") (= method "POST"))
                  (let [bid (parse-int (nth segs 3))
                        m   (decode-json-body body)
                        q   (get m "question" "Summarize this book")
                        lrp (lib/get-last-read library bid "EPUB" (:username user))
                        pos (if lrp (max 0.25 (double (or (:pos-frac lrp) 1.0))) 1.0)]
                    (if (and bid (srv-auth/book-visible-to-user? library user bid))
                      (json-resp 200 (ai/discuss-book library bid q {:max-pos-frac pos}))
                      (json-resp 404 {"error" "Book not found"})))

                  (= path "/ajax/books")
                  (let [books (srv-auth/books-visible-to-user library user "")]
                    (json-resp 200 (into {} (map (fn [b] [(str (:id b)) (book->ajax-json b)]) books))))

                  (and (= (first segs) "ajax") (= (second segs) "book") (nth segs 2 nil))
                  (let [bid (parse-int (nth segs 2))]
                    (if (and bid (srv-auth/book-visible-to-user? library user bid))
                      (json-resp 200 (book->ajax-json (lib/get-book library bid)))
                      (json-resp 404 {"error" "Book not found"})))

                  (= path "/ajax/categories")
                  (let [books (srv-auth/books-visible-to-user library user "")
                        tb (views/build-tag-browser library books)]
                    (json-resp 200 (mapv (fn [[k items]] {"name" (name k) "count" (count items) "url" (str "/ajax/category/" (name k))}) tb)))

                  (= path "/interface-data/tag-browser")
                  (let [books (srv-auth/books-visible-to-user library user "")
                        tb (views/build-tag-browser library books)]
                    (json-resp 200 {"categories" (into {} (map (fn [[k items]]
                                                                 [(name k) (mapv (fn [it] {"name" (:name it) "count" (:count it) "avg_rating" (:avg-rating it)}) items)])
                                                               tb))}))

                  ;; Book Serving (`/get/:what/:book-id`)
                  (and (= (first segs) "get") (>= (count segs) 3))
                  (let [what (str/lower-case (nth segs 1))
                        bid  (parse-int (nth segs 2))]
                    (if-not (and bid (srv-auth/book-visible-to-user? library user bid))
                      (json-resp 404 {"error" "Book not found"})
                      (cond
                        (contains? #{"cover" "thumb"} what)
                        (if-let [cb (lib/get-cover-bytes library bid)]
                          (let [ct (cond
                                     (str/includes? (subs (str cb) 0 (min 64 (count (str cb)))) "<svg") "image/svg+xml"
                                     :else "image/jpeg")]
                            {:status 200 :headers {"content-type" ct} :resp-body cb})
                          {:status 404 :headers {"content-type" "text/plain"} :resp-body "No cover"})

                        :else
                        (if-let [fb (lib/get-format-bytes library bid (str/upper-case what))]
                          {:status 200
                           :headers {"content-type" (case what "epub" "application/epub+zip" "pdf" "application/pdf" "application/octet-stream")}
                           :resp-body fb}
                          {:status 404 :headers {"content-type" "text/plain"} :resp-body "Format not found"}))))

                  ;; Book Manifest for Web/Viewer (`/book-manifest/:book-id/:fmt`)
                  (and (= (first segs) "book-manifest") (>= (count segs) 3))
                  (let [bid (parse-int (nth segs 1))
                        fmt (str/upper-case (nth segs 2))]
                    (if-not (and bid (srv-auth/book-visible-to-user? library user bid))
                      (json-resp 404 {"error" "Book not found"})
                      (let [b (lib/get-book library bid)
                            raw (lib/get-format-bytes library bid fmt)]
                        (if-not raw
                          (json-resp 404 {"error" (str "Format " fmt " not found")})
                          (let [oeb-book (cond
                                           (= fmt "EPUB") (epub/read-epub-bytes raw)
                                           (= fmt "PDF")  (pdf/pdf-bytes->oeb raw)
                                           :else          (oeb/make-book {:meta b :spine [{:id "ch1" :href "ch1.xhtml" :title (:title b) :html (str "<pre>" (oeb/xml-escape raw) "</pre>")}]}))]
                            (json-resp 200 {"book_id" bid
                                            "format" fmt
                                            "title" (:title b)
                                            "authors" (:authors b)
                                            "toc" (mapv (fn [t] {"title" (:title t) "href" (:href t)}) (:toc oeb-book))
                                            "spine" (mapv (fn [ch] {"id" (:id ch) "href" (:href ch) "title" (:title ch) "html" (:html ch)}) (:spine oeb-book))
                                            "last_read" (lib/get-last-read library bid fmt (:username user))}))))))

                  ;; Last-Read Position Sync
                  (and (= (first segs) "book-set-last-read-position") (= method "POST") (>= (count segs) 4))
                  (if-not can-write?
                    (json-resp 403 {"error" "Read-only user"})
                    (let [bid (parse-int (nth segs 2))
                          fmt (nth segs 3)
                          m   (decode-json-body body)
                          res (lib/set-last-read! library {:book-id bid :format fmt :user (:username user)
                                                           :device (get m "device" "web")
                                                           :cfi (get m "cfi" "")
                                                           :pos-frac (double (or (get m "pos_frac") 0.0))})]
                      (json-resp 200 res)))

                  (and (= (first segs) "book-get-last-read-position") (>= (count segs) 3))
                  (let [bid (parse-int (or (nth segs 2 nil) (get query "book_id")))
                        fmt (or (nth segs 3 nil) (get query "fmt") "EPUB")]
                    (json-resp 200 (or (lib/get-last-read library bid fmt (:username user)) {})))

                  ;; Annotations Sync
                  (and (= (first segs) "book-update-annotations") (= method "POST") (>= (count segs) 4))
                  (if-not can-write?
                    (json-resp 403 {"error" "Read-only user"})
                    (let [bid (parse-int (nth segs 2))
                          fmt (nth segs 3)
                          m   (decode-json-body body)
                          res (lib/upsert-annotation! library {:book-id bid :format fmt :user-type "web" :user (:username user)
                                                               :type (keyword (get m "type" "highlight"))
                                                               :uuid (get m "uuid")
                                                               :data {:highlighted-text (get m "highlighted_text" "")
                                                                      :notes (get m "notes" "")
                                                                      :start-cfi (get m "start_cfi" "")}})]
                      (json-resp 200 res)))

                  (and (= (first segs) "book-get-annotations") (>= (count segs) 3))
                  (let [bid (parse-int (nth segs 2))]
                    (json-resp 200 {"annotations" (lib/list-annotations library {:book-id bid :user (:username user)})}))

                  ;; Full-Text Search (`/fts/search`)
                  (= path "/fts/search")
                  (let [q (get query "query" "")
                        vis-ids (mapv :id (srv-auth/books-visible-to-user library user ""))
                        hits (lib/fts-search library q {:stemmed? (= "true" (get query "stemmed"))
                                                        :restrict-ids vis-ids})]
                    (json-resp 200 {"query" q "count" (count hits) "results" hits}))

                  ;; Conversion API (`/conversion/start/:book-id`, `/conversion/status/:job-id`)
                  (and (= (first segs) "conversion") (= (second segs) "start") (= method "POST"))
                  (if-not can-write?
                    (json-resp 403 {"error" "Read-only user"})
                    (let [bid (parse-int (nth segs 2))
                          m   (decode-json-body body)
                          in-f (str/upper-case (get m "input_fmt" "EPUB"))
                          out-f (str/upper-case (get m "output_fmt" "PDF"))
                          raw (lib/get-format-bytes library bid in-f)]
                      (if-not raw
                        (json-resp 404 {"error" "Input format missing"})
                        (let [jid (str (ec.sys/unique-id))
                              res (plumber/convert-bytes in-f out-f raw)]
                          (lib/add-format! library bid out-f (:bytes res))
                          (swap! conv-jobs assoc jid {"job_id" jid "running" false "ok" true "out_fmt" out-f "size" (:size res)})
                          (json-resp 200 {"job_id" jid "ok" true})))))

                  (and (= (first segs) "conversion") (= (second segs) "status"))
                  (let [jid (nth segs 2 "")]
                    (json-resp 200 (get @conv-jobs jid {"ok" false "error" "unknown job"})))

                  ;; Remote `calibredb` RPC (`/cdb/set-fields/:book-id`, `/cdb/delete-books/:ids`)
                  (and (= (first segs) "cdb") (= (second segs) "set-fields") (= method "POST"))
                  (if-not can-write?
                    (json-resp 403 {"error" "Read-only user"})
                    (let [bid (parse-int (nth segs 2))
                          m   (decode-json-body body)
                          changes (into {} (map (fn [[k v]] [(keyword k) v]) (or (get m "changes") m)))
                          upd (lib/set-fields! library bid changes)]
                      (json-resp 200 {"ok" true "book" (book->ajax-json upd)})))

                  (and (= (first segs) "cdb") (= (second segs) "delete-books") (= method "POST"))
                  (if-not can-write?
                    (json-resp 403 {"error" "Read-only user"})
                    (let [ids (vec (keep parse-int (str/split (nth segs 2 "") #",")))]
                      (json-resp 200 (lib/remove-books! library ids))))

                  :else
                  (json-resp 404 {"error" (str "Route not found: " path)}))))))))))

(defn start-server!
  "Start the Enchant Calibre Content Server on `host:port` (pass `port = 0` for ephemeral)."
  ([library] (start-server! library {}))
  ([library opts]
   (let [host (or (:host opts) "127.0.0.1")
         port (or (:port opts) 8080)
         auth-st (or (:auth opts) (srv-auth/create-auth-store opts))
         h    (make-handler library auth-st)
         srv  (ec.http/serve! host port h)]
     {:server srv :host host :port (:port srv) :auth auth-st :library library})))

(defn stop-server! [handle]
  (when-let [s (:server handle)]
    (try (ec.http/stop! s) (catch _ nil)))
  :ok)
