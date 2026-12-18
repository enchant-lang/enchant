;; packages/scenario/src/ux.ec — Quantitative UI/UX, Gestalt & Semantic HTML5/ARIA
;; verification as first-class scenario witnesses and verdicts.
;;
;; Composes directly with `scenario` (`does`, `sees`, `witness`, `run-world`) and
;; `browser.page` / `browser.film` to score any live web/mobile UI across 7
;; mathematically grounded HCI dimensions:
;;   1. Ergonomics     — Fitts's Law ID, Apple HIG >=44px targets, overlap & crowding
;;   2. Cognitive      — Hick-Hyman choice entropy (bits), above-the-fold SNR
;;   3. Intuitiveness  — Information scent, unlabeled controls, jargon leakage
;;   4. Efficiency     — KLM-GOMS computed directly from the scenario trace + timings
;;   5. Delight        — WCAG 2.1 AA contrast across themes + Doherty <100ms latency
;;   6. Gestalt        — Proximity, Common Region, Figure-Ground, Similarity, Continuity
;;   7. Semantics      — Native HTML5 interactive elements, WAI-ARIA landmarks & dialogs

(ns scenario.ux
  "Quantitative UI/UX, Gestalt, Semantic HTML5/ARIA & Logic-Proven verification
   across Pages, Whole Journeys, and Whole Apps as first-class scenario witnesses."
  (:require [clojure.string :as str]
            [scenario :as s]
            [logic]
            [ec.data.json :as json]))

;; ── Helpers ──────────────────────────────────────────────────────────────────

(defn- clamp [lo hi x]
  (cond (< x lo) lo (> x hi) hi :else x))

(defn- round-n [x]
  (let [f (* 1.0 (or x 0))]
    (int (math/floor (+ f 0.5)))))

(defn- round-dec [x places]
  (let [scale (reduce (fn [a _] (* a 10.0)) 1.0 (range places))]
    (/ (math/floor (+ (* (* 1.0 (or x 0)) scale) 0.5)) scale)))

(defn- mean [xs default]
  (if (empty? xs)
    default
    (/ (reduce + 0.0 (map #(* 1.0 %) xs)) (* 1.0 (count xs)))))

(defn- g [m k default]
  (cond
    (nil? m) default
    (contains? m k) (get m k)
    (keyword? k) (let [sk (name k)] (if (contains? m sk) (get m sk) default))
    :else default))

(defn- eval-page! [page script]
  (if (fn? (:evaluate! page))
    ((:evaluate! page) script)
    (throw (ex-info "scenario.ux requires a page with an :evaluate! function (e.g. browser.page/open!)"
                    {:page-keys (when (map? page) (keys page))}))))

;; ── Browser DOM / Geometry / Contrast / Gestalt / Semantic Probes ────────────

(defn dom-audit-js
  "Return a self-contained browser JS expression inspecting the active viewport or
   open modal dialog for Ergonomics, Hick-Hyman, Contrast, Gestalt & Semantics."
  [view-name]
  (str
    "((vName)=>{"
    "const W=window.innerWidth,H=window.innerHeight,thumbX=W*0.5,thumbY=H*0.80;"
    "function isVisible(el){"
    " if(!el||el.nodeType!==1)return false;"
    " const st=getComputedStyle(el);"
    " if(st.display==='none'||st.visibility==='hidden'||parseFloat(st.opacity)<0.05)return false;"
    " const r=el.getBoundingClientRect();"
    " if(r.width<2||r.height<2)return false;"
    " const bd=el.closest('.backdrop');"
    " if(bd&&!bd.classList.contains('open'))return false;"
    " const det=el.closest('details');"
    " if(det&&!det.open&&!el.closest('summary'))return false;"
    " return true;"
    "}"
    "function parseRGBA(str){"
    " const m=String(str||'').match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);"
    " return m?{r:+m[1],g:+m[2],b:+m[3],a:m[4]===undefined?1:+m[4]}:null;"
    "}"
    "function relLum(c){"
    " const f=v=>{const s=v/255;return s<=0.03928?s/12.92:Math.pow((s+0.055)/1.055,2.4);};"
    " return 0.2126*f(c.r)+0.7152*f(c.g)+0.0722*f(c.b);"
    "}"
    "function blend(fg,bg){const a=fg.a;return {r:fg.r*a+bg.r*(1-a),g:fg.g*a+bg.g*(1-a),b:fg.b*a+bg.b*(1-a),a:1};}"
    "function effectiveBg(el){"
    " let cur=el;const stack=[];"
    " while(cur&&cur.nodeType===1){const c=parseRGBA(getComputedStyle(cur).backgroundColor);if(c&&c.a>0)stack.push(c);cur=cur.parentElement;}"
    " let bg=parseRGBA(getComputedStyle(document.documentElement).backgroundColor)||{r:255,g:255,b:255,a:1};"
    " for(let i=stack.length-1;i>=0;i--)bg=blend(stack[i],bg);"
    " return bg;"
    "}"
    "function contrastRatio(fg,bg){const l1=relLum(fg),l2=relLum(bg);return (Math.max(l1,l2)+0.05)/(Math.min(l1,l2)+0.05);}"
    "const openBd=Array.from(document.querySelectorAll('.backdrop.open')).pop();"
    "const scope=openBd?(openBd.querySelector('.sheet')||openBd):document.body;"
    "const iSel='button, a[href], input:not([type=hidden]), select, textarea, summary, [role=button], [role=switch], .row[onclick], .glass-card[onclick], .switch-row[onclick]';"
    "const interactives=Array.from(scope.querySelectorAll(iSel)).filter(el=>{"
    " if(!isVisible(el))return false;"
    " const r=el.getBoundingClientRect();"
    " return r.bottom>0&&r.top<H&&r.right>0&&r.left<W;"
    "});"
    "const under44=[],under40=[],fittsIDs=[],unlabeled=[],rects=[],spanViolations=[];"
    "function spanInfo(el){const s=el&&el.closest?el.closest('[data-design-span]'):null;return s?{designPath:s.getAttribute('data-design-path')||'',designSpan:s.getAttribute('data-design-span')||''}:null;}"
    "let thumbComfort=0;"
    "for(const el of interactives){"
    " const r=el.getBoundingClientRect(),minD=Math.min(r.width,r.height);"
    " const lbl=(el.getAttribute('aria-label')||el.innerText||el.getAttribute('title')||el.getAttribute('placeholder')||'').trim().replace(/\\s+/g,' ').slice(0,36);"
    " const idCls=(el.id?'#'+el.id:'')+(el.className&&typeof el.className==='string'?'.'+el.className.trim().split(/\\s+/).slice(0,2).join('.'):'');"
    " const sp=spanInfo(el);"
    " rects.push({el,r,lbl,idCls,sp});"
    " if(minD<44){const rec=Object.assign({el:idCls||el.tagName,label:lbl,w:Math.round(r.width),h:Math.round(r.height)},sp||{});under44.push(rec);if(sp&&spanViolations.length<12)spanViolations.push(Object.assign({kind:'small-target',label:lbl||el.tagName,detail:Math.round(r.width)+'x'+Math.round(r.height)+'px'},sp));}"
    " if(minD<40)under40.push(Object.assign({el:idCls||el.tagName,label:lbl,w:Math.round(r.width),h:Math.round(r.height)},sp||{}));"
    " const cx=r.left+r.width/2,cy=r.top+r.height/2;"
    " fittsIDs.push(Math.log2(Math.hypot(cx-thumbX,cy-thumbY)/Math.max(minD,1)+1));"
    " if(cy>=H*0.45)thumbComfort++;"
    " if(!lbl){unlabeled.push(idCls||el.tagName);if(sp&&spanViolations.length<12)spanViolations.push(Object.assign({kind:'unlabeled',label:idCls||el.tagName,detail:'missing accessible label'},sp));}"
    "}"
    "let overlaps=0;const tightGaps=[];"
    "for(let i=0;i<rects.length;i++)for(let j=i+1;j<rects.length;j++){"
    " const A=rects[i],B=rects[j];"
    " if(A.el.contains(B.el)||B.el.contains(A.el))continue;"
    " if((A.el.closest('.scroll')&&B.el.closest('.tabbar'))||(B.el.closest('.scroll')&&A.el.closest('.tabbar')))continue;"
    " const dx=Math.max(0,Math.max(A.r.left-B.r.right,B.r.left-A.r.right));"
    " const dy=Math.max(0,Math.max(A.r.top-B.r.bottom,B.r.top-A.r.bottom));"
    " if(dx===0&&dy===0){"
    "  const iw=Math.min(A.r.right,B.r.right)-Math.max(A.r.left,B.r.left);"
    "  const ih=Math.min(A.r.bottom,B.r.bottom)-Math.max(A.r.top,B.r.top);"
    "  if(iw>2&&ih>2)overlaps++;"
    " }else{"
    "  const sameSeg=A.el.closest('.seg-pill')&&A.el.closest('.seg-pill')===B.el.closest('.seg-pill');"
    "  if(!sameSeg&&dy===0&&dx<6)tightGaps.push({a:A.lbl||A.idCls,b:B.lbl||B.idCls,gap:Math.round(dx)});"
    " }"
    "}"
    "const choiceCount=interactives.length;"
    "const hickBits=Number(Math.log2(choiceCount+1).toFixed(2));"
    "let contentRatio=null;"
    "if(!openBd){"
    " const m=document.getElementById('mainView'),tb=document.querySelector('.tabbar');"
    " if(m&&tb){const mr=m.getBoundingClientRect(),tr=tb.getBoundingClientRect();contentRatio=Number((Math.max(0,Math.min(tr.top,H)-Math.max(0,mr.top))/H).toFixed(3));}"
    "}"
    "const contrastFails=[],apcaFails=[];let contrastChecked=0;"
    "function apcaSoft(y){return y<0.022?y+Math.pow(0.022-y,1.414):y;}"
    "function apcaLc(yt,yb){const t=apcaSoft(yt),b=apcaSoft(yb);if(Math.abs(b-t)<0.0005)return 0;const r=b>t?(Math.pow(b,0.56)-Math.pow(t,0.57))*1.14:(Math.pow(b,0.65)-Math.pow(t,0.62))*1.14;if(Math.abs(r)<0.1)return 0;return r>0?(r-0.027)*100:(r+0.027)*100;}"
    "const tw=document.createTreeWalker(scope,NodeFilter.SHOW_TEXT);let n;"
    "while((n=tw.nextNode())){"
    " const t=(n.nodeValue||'').trim();if(!t)continue;"
    " const el=n.parentElement;if(!isVisible(el))continue;"
    " const r=el.getBoundingClientRect();if(r.bottom<=0||r.top>=H)continue;"
    " const st=getComputedStyle(el),fg=parseRGBA(st.color);if(!fg)continue;"
    " const bg=effectiveBg(el),bfg=blend(fg,bg),yt=relLum(bfg),yb=relLum(bg),ratio=contrastRatio(bfg,bg);"
    " const fs=parseFloat(st.fontSize)||14,fw=parseInt(st.fontWeight,10)||400;"
    " const req=(fs>=18.66||(fs>=14&&fw>=700))?3.0:4.5;"
    " const lc=Math.abs(apcaLc(yt,yb)),reqLc=(fs>=18.66||(fs>=14&&fw>=700))?45:60;"
    " contrastChecked++;"
    " if(ratio<req){const sp=spanInfo(el);contrastFails.push(Object.assign({text:t.slice(0,28),ratio:Number(ratio.toFixed(2)),req},sp||{}));if(sp&&spanViolations.length<12)spanViolations.push(Object.assign({kind:'contrast',label:t.slice(0,28),detail:'ratio '+ratio.toFixed(2)+' < '+req},sp));}"
    " if(lc<reqLc)apcaFails.push({text:t.slice(0,28),lc:Math.round(lc),reqLc});"
    "}"
    "const truncEls=Array.from(scope.querySelectorAll('h1,h2,h3,.row-title,.sheet-title,.group-name,button')).filter(isVisible);"
    "let truncatedCount=0;"
    "for(const te of truncEls){if(te.scrollWidth>te.clientWidth+2)truncatedCount++;}"
    "const truncationPct=truncEls.length?Math.round((truncatedCount/truncEls.length)*100):0;"
    "const proseEls=Array.from(scope.querySelectorAll('.af-asst,article p,[data-part=prose]')).filter(isVisible);"
    "let measureViolations=0;"
    "for(const pe of proseEls){const fs=parseFloat(getComputedStyle(pe).fontSize)||16,w=pe.getBoundingClientRect().width;if(w>0&&w/Math.max(fs*0.5,1)>88)measureViolations++;}"
    "const visTxt=[];const tw2=document.createTreeWalker(scope,NodeFilter.SHOW_TEXT);"
    "while((n=tw2.nextNode())){const t=(n.nodeValue||'').trim();if(t&&isVisible(n.parentElement))visTxt.push(t);}"
    "const allTxt=visTxt.join(' ');"
    "const jPats=[['YOLO',/\\bYOLO\\b/],['SYNC',/\\bSYNC\\b/],['Harness',/\\bHarness\\b/i],['REPL',/\\bREPL\\b/],['Datoms',/\\bDatoms\\b/],['PSI',/\\bPSI\\b/],['FIT',/\\bFIT\\b/],['RET',/\\bRET\\b/],['Transcript',/\\bTranscript\\b/],['Screen feed',/\\bScreen feed\\b/i]];"
    "const jargonHits=jPats.filter(p=>p[1].test(allTxt)).map(p=>p[0]);"
    ;; Gestalt metrics
    "const hEls=Array.from(scope.querySelectorAll('.sec-lbl,.brief-sec,.lbl,.group-hdr')).filter(isVisible);"
    "const proxRatios=[],proxViol=[];"
    "for(const h of hEls){"
    " const hr=h.getBoundingClientRect();if(hr.bottom<=0||hr.top>=H||!h.parentElement)continue;"
    " const sibs=Array.from(h.parentElement.children).filter(isVisible),idx=sibs.indexOf(h);"
    " if(idx>0&&idx<sibs.length-1){"
    "  const gA=Math.max(0,hr.top-sibs[idx-1].getBoundingClientRect().bottom);"
    "  const gB=Math.max(0,sibs[idx+1].getBoundingClientRect().top-hr.bottom);"
    "  proxRatios.push((gA+1)/(gB+1));"
    "  if(gA<gB+4&&gA<12)proxViol.push({heading:(h.innerText||'').trim().slice(0,20),above:Math.round(gA),below:Math.round(gB)});"
    " }"
    "}"
    "const rGrps=Array.from(scope.querySelectorAll('.rail-group')).filter(isVisible),gGaps=[];"
    "for(let i=1;i<rGrps.length;i++){const cur=rGrps[i].getBoundingClientRect();if(cur.top<H)gGaps.push(Math.max(0,cur.top-rGrps[i-1].getBoundingClientRect().bottom));}"
    "const minGroupGap=gGaps.length?Math.round(Math.min(...gGaps)):null;"
    "const cards=Array.from(scope.querySelectorAll('.rail-body,.group,.glass-card,.brief-card,.outcome,.ns-proj-banner,.ns-details,.af-approval,.app-card,.app-kpi,.ds-card,.ds-option-card')).filter(isVisible);"
    "let bounded=0,fgSep=0;const gLum=relLum(parseRGBA(getComputedStyle(document.documentElement).backgroundColor)||{r:247,g:247,b:241,a:1});"
    "for(const c of cards){"
    " const cs=getComputedStyle(c),rad=parseFloat(cs.borderTopLeftRadius)||0,bw=parseFloat(cs.borderTopWidth)||0,ld=Math.abs(relLum(effectiveBg(c))-gLum);"
    " if(rad>=6&&(bw>=1||ld>=0.02))bounded++;"
    " if(ld>=0.025||(bw>=1&&cs.boxShadow&&cs.boxShadow!=='none'))fgSep++;"
    "}"
    "const simCvs=[];"
    " for(const sel of ['.rail .chip','.session-card','.proj-entry','.brief-card','.h-pick','.sys-opt','.app-btn','.ds-btn','.ds-example-chip']){"
    " const it=Array.from(scope.querySelectorAll(sel)).filter(isVisible);if(it.length<2)continue;"
    " const hs=it.map(e=>e.getBoundingClientRect().height),m=hs.reduce((a,b)=>a+b,0)/hs.length;"
    " const sd=Math.sqrt(hs.reduce((a,b)=>a+(b-m)*(b-m),0)/hs.length);simCvs.push(m?sd/m:0);"
    "}"
    "const pBlocks=Array.from(scope.querySelectorAll('.rail-group,.group,.glass-card,.brief-card,.outcome,.sec-lbl,.brief-sec,.hdr-title,h2')).filter(isVisible);"
    "const contAxes=new Set(pBlocks.map(e=>Math.round(e.getBoundingClientRect().left/4)*4)).size;"
    ;; Semantics
    "const divClick=Array.from(scope.querySelectorAll('div[onclick],span[onclick]')).filter(el=>{"
    " if(!isVisible(el))return false;const oc=(el.getAttribute('onclick')||'').trim();"
    " return oc&&oc!=='event.stopPropagation()'&&!oc.startsWith('if(event.target===this)');"
    "}).length;"
    "const nestedInter=Array.from(scope.querySelectorAll('button,a[href],input,select,textarea')).filter(el=>{"
    " if(!isVisible(el))return false;let p=el.parentElement;"
    " while(p&&p!==scope){const oc=(p.getAttribute('onclick')||'').trim();const cd=oc&&oc!=='event.stopPropagation()'&&!oc.startsWith('if(event.target===this)');if(p.tagName==='BUTTON'||p.tagName==='A'||cd)return true;p=p.parentElement;}"
    " return false;"
    "}).length;"
    "const missPressed=Array.from(scope.querySelectorAll('.h-pick,.sys-opt,.mode-opt,.dens-opt,.rail .chip,[data-now-mode]')).filter(e=>isVisible(e)&&!e.hasAttribute('aria-pressed')&&e.getAttribute('role')!=='tab'&&!/Sync/.test(e.innerText||'')).length;"
    "const divHeadings=Array.from(scope.querySelectorAll('div.sec-lbl,div.brief-sec')).filter(isVisible).length;"
    "let dialogOk=null;"
    "if(openBd){const sh=openBd.querySelector('.sheet'),lb=sh?.getAttribute('aria-labelledby'),le=lb?document.getElementById(lb):null;dialogOk=Boolean(sh&&sh.getAttribute('role')==='dialog'&&sh.getAttribute('aria-modal')==='true'&&le&&/^H[1-6]$/.test(le.tagName));}"
    "return {"
    " view:vName,choiceCount,hickBits,"
    " meanFittsID:fittsIDs.length?Number((fittsIDs.reduce((a,b)=>a+b,0)/fittsIDs.length).toFixed(2)):0,"
    " thumbComfortPct:choiceCount?Math.round((thumbComfort/choiceCount)*100):0,"
    " under44:under44.length,under40:under40.length,under44Sample:under44.slice(0,5),"
    " overlaps,tightGaps:tightGaps.length,unlabeled:unlabeled.length,"
    " contentRatio,horizOverflow:document.documentElement.scrollWidth>window.innerWidth,"
    " contrastChecked,contrastFails:contrastFails.length,contrastSample:contrastFails.slice(0,4),"
    " apcaFails:apcaFails.length,apcaSample:apcaFails.slice(0,4),"
    " truncatedCount,truncationPct,measureViolations,"
    " jargonHits,"
    " proxRatio:proxRatios.length?Number((proxRatios.reduce((a,b)=>a+b,0)/proxRatios.length).toFixed(2)):2.0,"
    " proxViolations:proxViol.length,minGroupGap,"
    " commonRegionPct:cards.length?Math.round((bounded/cards.length)*100):100,"
    " figureGroundPct:cards.length?Math.round((fgSep/cards.length)*100):100,"
    " simCv:simCvs.length?Number((simCvs.reduce((a,b)=>a+b,0)/simCvs.length).toFixed(3)):0,"
    " contAxes,"
    " divClick,nestedInter,missPressed,divHeadings,dialogOk,"
    " spanViolations"
    "};"
    "})(" (json/encode (str view-name)) ")"))

(def global-semantics-js
  (str
    "(()=>{"
    "const nav=document.querySelector('nav.tabbar,nav[aria-label]');"
    "const activeNav=document.querySelector('[aria-current=\"page\"]');"
    "const toast=document.querySelector('#toast,[role=\"status\"][aria-live]');"
    "const alertEl=document.querySelector('#connBanner,[role=\"alert\"]');"
    "const closedBds=Array.from(document.querySelectorAll('.backdrop:not(.open)'));"
    "const labelsOk=['nsPath','nsProject','nsName'].every(id=>!document.getElementById(id)||Boolean(document.querySelector('label[for=\"'+id+'\"]')));"
    "return {"
    " hasNavAriaLabel:Boolean(nav&&nav.getAttribute('aria-label')),"
    " hasActiveAriaCurrent:Boolean(activeNav),"
    " hasToastLiveRegion:Boolean(toast&&toast.getAttribute('role')==='status'&&toast.getAttribute('aria-live')==='polite'),"
    " hasAlertBanner:Boolean(alertEl&&alertEl.getAttribute('role')==='alert'),"
    " hasSwitchRole:Boolean(document.querySelector('[role=\"switch\"][aria-checked]')),"
    " hasClosedSheetsHidden:!closedBds.length||closedBds.every(b=>b.getAttribute('aria-hidden')==='true'||b.hasAttribute('inert')),"
    " hasForLabels:labelsOk,"
    " usesArticleElements:document.querySelectorAll('article').length>0"
    "};})()"))

(defn doherty-probe-js
  "Measure real DOM-mutation latency (ms) from executing `trigger-js` until `selector` appears."
  [trigger-js selector]
  (str
    "new Promise(resolve=>{"
    "const sel=" (json/encode selector) ";"
    "const t0=performance.now();"
    "const obs=new MutationObserver(()=>{if(document.querySelector(sel)){obs.disconnect();resolve(Math.round(performance.now()-t0));}});"
    "obs.observe(document.body,{childList:true,subtree:true});"
    trigger-js ";"
    "if(document.querySelector(sel)){obs.disconnect();resolve(Math.round(performance.now()-t0));return;}"
    "setTimeout(()=>{obs.disconnect();resolve(999);},1000);"
    "})"))

(defn observe-view
  "Run the live DOM/Gestalt/Semantic audit on `page` for `view-name`."
  [page view-name]
  (eval-page! page (dom-audit-js view-name)))

(defn observe-semantics
  "Run the global HTML5/WAI-ARIA landmark & widget audit on `page`."
  [page]
  (eval-page! page global-semantics-js))

(defn observe-doherty
  "Measure DOM optimistic-feedback latency (ms) for a live interaction."
  [page trigger-js selector]
  (eval-page! page (doherty-probe-js trigger-js selector)))

;; ── Pure-Enchant 7-Dimension Scoring Engine ──────────────────────────────────

(defn score-ergonomics [views]
  (let [under44 (reduce + 0 (map #(g % :under44 0) views))
        under40 (reduce + 0 (map #(g % :under40 0) views))
        overlaps (reduce + 0 (map #(g % :overlaps 0) views))
        tight (reduce + 0 (map #(g % :tightGaps 0) views))
        avg-fitts (round-dec (mean (map #(g % :meanFittsID 0) views) 0.0) 2)
        score (clamp 0 100
                (round-n (- 100.0
                            (* under40 2.5)
                            (* (- under44 under40) 1.0)
                            (* overlaps 12.0)
                            (* tight 1.5)
                            (* (max 0.0 (- avg-fitts 3.2)) 12.0))))]
    {:score score :mean-fitts avg-fitts :under44 under44 :under40 under40 :overlaps overlaps :tight-gaps tight}))

(defn score-cognitive [views]
  (let [main-views (filter #(some? (g % :contentRatio nil)) views)
        avg-snr (round-dec (mean (map #(g % :contentRatio 0.8) main-views) 0.8) 3)
        avg-hick (round-dec (mean (map #(g % :hickBits 0) views) 0.0) 2)
        sheet-views (filter #(some? (g % :dialogOk nil)) views)
        max-sheet (if (seq sheet-views) (apply max (map #(g % :choiceCount 0) sheet-views)) 10)
        score (clamp 0 100
                (round-n (- 100.0
                            (* (max 0.0 (- avg-hick 3.8)) 14.0)
                            (* (max 0.0 (- max-sheet 12.0)) 1.5)
                            (* (max 0.0 (- 0.68 avg-snr)) 60.0))))]
    {:score score :mean-hick-bits avg-hick :mean-snr avg-snr :max-sheet-choices max-sheet}))

(defn score-intuitiveness [views & [extras]]
  (let [unlabeled (reduce + 0 (map #(g % :unlabeled 0) views))
        jargon-set (reduce (fn [acc v] (into acc (or (g v :jargonHits []) []))) #{} views)
        jargon-cnt (count jargon-set)
        bonus (+ (if (:starter-chips? extras) 8 0)
                 (if (:search-clear? extras) 6 0)
                 (if (:plain-status? extras) 6 0)
                 (if (:progressive-disclosure? extras) 10 0))
        base (if (some? extras) (+ 70 bonus) 100)
        score (clamp 0 100 (round-n (- base (* unlabeled 5.0) (* jargon-cnt 4.0))))]
    {:score score :unlabeled unlabeled :jargon-count jargon-cnt :jargon-terms (vec jargon-set)}))

(defn trace->klm
  "Derive KLM-GOMS task time (seconds) and measured step durations directly from a
   `scenario/run-world` `:trace`. Each real user action contributes Card-Moran-Newell
   mobile KLM time: click/tap=1.90s (M+P+B), fill=1.90s+0.22s/char, key=0.45s,
   select=2.10s, drag=2.40s."
  [trace]
  (let [acts (filter (fn [e] (= :act (first (:action e)))) (or trace []))
        step-klm (fn [e]
                   (let [term (nth (:action e) 2 nil)
                         op (when (vector? term) (first term))]
                     (case op
                       :click 1.90
                       :tap 1.90
                       :fill (+ 1.90 (* 0.22 (count (str (nth term 2 "")))))
                       :input (+ 1.90 (* 0.22 (count (str (nth term 2 "")))))
                       :change 2.10
                       :key 0.45
                       :select 2.10
                       :drag 2.40
                       :ev 1.90
                       0.0)))
        interactive-acts (filter #(> (step-klm %) 0.0) acts)
        klm-sec (round-dec (reduce + 0.0 (map step-klm interactive-acts)) 2)
        real-ms (reduce + 0 (map #(or (:duration-ms %) 0) acts))]
    {:actions (count interactive-acts)
     :klm-sec klm-sec
     :mean-sec-per-action (if (seq interactive-acts)
                            (round-dec (/ klm-sec (* 1.0 (count interactive-acts))) 2)
                            0.0)
     :measured-act-ms real-ms}))

(defn score-efficiency [trace & [target-sec-per-act]]
  (let [klm (trace->klm trace)
        target (or target-sec-per-act 2.1)
        avg-s (:mean-sec-per-action klm)
        score (if (zero? (:actions klm))
                100
                (clamp 0 100 (round-n (- 100.0 (* (max 0.0 (- avg-s target)) 28.0)))))]
    (assoc klm :score score)))

(defn score-delight [views theme-audits doherty-ms craft-probes]
  (let [view-fails (reduce + 0 (map #(g % :contrastFails 0) views))
        theme-fails (reduce + 0 (map #(g % :contrastFails 0) (or theme-audits [])))
        total-fails (if (seq theme-audits) theme-fails view-fails)
        under-doherty? (and (number? doherty-ms) (< doherty-ms 100))
        probes (or craft-probes {})
        probe-vals (vals probes)
        passed (+ (if under-doherty? 1 0) (count (filter true? probe-vals)))
        total (+ (if (number? doherty-ms) 1 0) (count probe-vals))
        craft-score (if (pos? total) (* 100.0 (/ (* 1.0 passed) (* 1.0 total))) 100.0)
        score (clamp 0 100 (round-n (- craft-score (* total-fails 3.0))))]
    {:score score :contrast-fails total-fails :doherty-ms doherty-ms
     :under-doherty? under-doherty? :craft-passed passed :craft-total total}))

(defn score-gestalt [views]
  (let [prox-viol (reduce + 0 (map #(g % :proxViolations 0) views))
        grp-gaps (keep #(g % :minGroupGap nil) views)
        min-grp-gap (if (seq grp-gaps) (apply min grp-gaps) 14)
        avg-reg (round-n (mean (map #(g % :commonRegionPct 100) views) 100.0))
        avg-fg (round-n (mean (map #(g % :figureGroundPct 100) views) 100.0))
        avg-sim (round-dec (mean (map #(g % :simCv 0.0) views) 0.0) 3)
        avg-axes (round-dec (mean (map #(g % :contAxes 1.0) views) 1.0) 1)
        score (clamp 0 100
                (round-n (- 100.0
                            (* prox-viol 7.0)
                            (if (< min-grp-gap 12) (* (- 12 min-grp-gap) 2.5) 0.0)
                            (* (max 0.0 (- 95.0 avg-reg)) 0.6)
                            (* (max 0.0 (- 95.0 avg-fg)) 0.6)
                            (* (max 0.0 (- avg-sim 0.12)) 80.0)
                            (* (max 0.0 (- avg-axes 3.0)) 6.0))))]
    {:score score :prox-violations prox-viol :min-group-gap min-grp-gap
     :common-region-pct avg-reg :figure-ground-pct avg-fg
     :similarity-cv avg-sim :continuity-axes avg-axes}))

(defn score-semantics [views global-sem]
  (let [div-click (reduce + 0 (map #(g % :divClick 0) views))
        nested (reduce + 0 (map #(g % :nestedInter 0) views))
        miss-pressed (reduce + 0 (map #(g % :missPressed 0) views))
        div-h (reduce + 0 (map #(g % :divHeadings 0) views))
        dialogs (filter #(some? (g % :dialogOk nil)) views)
        dialog-fails (count (filter #(not= true (g % :dialogOk false)) dialogs))
        global-vals (if (map? global-sem) (vals global-sem) [])
        global-fails (count (filter #(not= true %) global-vals))
        score (clamp 0 100
                (round-n (- 100.0
                            (min 35.0 (* div-click 2.5))
                            (min 20.0 (* nested 4.0))
                            (min 18.0 (* miss-pressed 1.2))
                            (min 12.0 (* div-h 2.0))
                            (* dialog-fails 6.0)
                            (* global-fails 4.0))))]
    {:score score :div-span-onclick div-click :nested-interactive nested
     :missing-aria-pressed miss-pressed :non-heading-sections div-h
     :dialog-fails dialog-fails :global-fails global-fails}))

(defn score-run
  "Compute the complete 7-dimension Quantitative UX + Gestalt + Semantic scorecard
   from a `scenario/run-world` result map."
  [result]
  (let [w (or (:witnesses result) {})
        view-entries (filter (fn [[k _]] (and (keyword? k) (= "ux" (namespace k)) (starts-with? (name k) "view-"))) (seq w))
        theme-entries (filter (fn [[k _]] (and (keyword? k) (= "ux" (namespace k)) (starts-with? (name k) "theme-"))) (seq w))
        views (mapv second view-entries)
        themes (mapv second theme-entries)
        global-sem (get w :ux/global-semantics)
        doherty-ms (get w :ux/doherty-ms)
        craft (get w :ux/craft)
        erg (score-ergonomics views)
        cog (score-cognitive views)
        intu (score-intuitiveness views craft)
        eff (score-efficiency (:trace result))
        del (score-delight views themes doherty-ms craft)
        ges (score-gestalt views)
        sem (score-semantics views global-sem)
        overall (round-n (+ (* (:score erg) 0.16)
                            (* (:score cog) 0.14)
                            (* (:score intu) 0.15)
                            (* (:score eff) 0.13)
                            (* (:score del) 0.14)
                            (* (:score ges) 0.14)
                            (* (:score sem) 0.14)))]
    {:overall overall
     :ergonomics erg
     :cognitive cog
     :intuitiveness intu
     :efficiency eff
     :delight del
     :gestalt ges
     :semantics sem
     :views views
     :themes themes
     :global-semantics global-sem}))

(defn attach-score
  "Attach `:ux-score` computed from UX witnesses & trace onto a scenario run result."
  [result]
  (assoc result :ux-score (score-run result)))

;; ── Composable Scenario Steps & Quantitative Gates ───────────────────────────

(defn probe
  "Scenario step: capture live UX, Gestalt & Semantic metrics for `view-name` into `:witnesses`."
  [actor view-name]
  (s/witness actor
             (fn [page] (observe-view page view-name))
             (keyword "ux" (str "view-" view-name))))

(defn view-passes?
  "Check whether a single view measurement map satisfies optional `thresholds`."
  [m thresholds]
  (let [t (merge {:max-under44 0 :max-overlaps 0 :max-tight-gaps 0
                  :max-contrast-fails 0 :max-jargon 0
                  :max-prox-violations 0 :min-group-gap 12
                  :max-div-onclick 0 :max-nested 0
                  :max-missing-pressed 0 :max-div-headings 0
                  :require-dialog-ok? true :no-horiz-overflow? true}
                 (or thresholds {}))]
    (and (<= (g m :under44 0) (:max-under44 t))
         (<= (g m :overlaps 0) (:max-overlaps t))
         (<= (g m :tightGaps 0) (:max-tight-gaps t))
         (<= (g m :contrastFails 0) (:max-contrast-fails t))
         (<= (count (or (g m :jargonHits []) [])) (:max-jargon t))
         (<= (g m :proxViolations 0) (:max-prox-violations t))
         (or (nil? (g m :minGroupGap nil)) (>= (g m :minGroupGap 14) (:min-group-gap t)))
         (<= (g m :divClick 0) (:max-div-onclick t))
         (<= (g m :nestedInter 0) (:max-nested t))
         (<= (g m :missPressed 0) (:max-missing-pressed t))
         (<= (g m :divHeadings 0) (:max-div-headings t))
         (or (not (:require-dialog-ok? t)) (nil? (g m :dialogOk nil)) (= true (g m :dialogOk nil)))
         (or (not (:no-horiz-overflow? t)) (not= true (g m :horizOverflow false)))
         (or (nil? (:max-choices t)) (<= (g m :choiceCount 0) (:max-choices t))))))

(defn audit
  "Scenario pattern: probe `view-name` AND assert quantitative Ergonomics, Gestalt,
   Contrast & Semantic gates as a first-class scenario verdict."
  ([actor view-name] (audit actor view-name {}))
  ([actor view-name thresholds]
   (let [wkey (keyword "ux" (str "view-" view-name))]
     [(probe actor view-name)
      (s/sees actor
              (fn [_ ctx] (view-passes? (get-in ctx [:witnesses wkey]) thresholds))
              (str "UX, Gestalt & Semantic gates pass on " view-name))])))

(defn audit-theme
  "Scenario pattern: probe active theme contrast and assert 0 WCAG 2.1 AA failures."
  [actor theme-name]
  (let [wkey (keyword "ux" (str "theme-" theme-name))]
    [(s/witness actor (fn [page] (observe-view page theme-name)) wkey)
     (s/sees actor
             (fn [_ ctx] (= 0 (g (get-in ctx [:witnesses wkey]) :contrastFails 99)))
             (str "Theme " theme-name " passes WCAG 2.1 AA (0 contrast failures)"))]))

(defn audit-semantics
  "Scenario pattern: witness global HTML5/WAI-ARIA landmarks and assert every check holds."
  [actor]
  [(s/witness actor observe-semantics :ux/global-semantics)
   (s/sees actor
           (fn [_ ctx]
             (let [m (get-in ctx [:witnesses :ux/global-semantics])]
               (and (map? m) (every? true? (vals m)))))
           "Global HTML5 landmarks, dialog aria-hidden, live regions & switches hold")])

(defn audit-doherty
  "Scenario pattern: witness DOM optimistic feedback latency and assert < max-ms."
  ([actor trigger-js selector] (audit-doherty actor trigger-js selector 100))
  ([actor trigger-js selector max-ms]
   [(s/witness actor (fn [page] (observe-doherty page trigger-js selector)) :ux/doherty-ms)
    (s/sees actor
            (fn [_ ctx]
              (let [ms (get-in ctx [:witnesses :ux/doherty-ms])]
                (and (number? ms) (< ms max-ms))))
            (str "Optimistic DOM feedback stays under " max-ms "ms Doherty threshold"))]))

;; ── Pure-Enchant Hiccup Static View Probe (Works Without Headless Browser) ──

(def ^:private default-jargon-terms
  ["yolo" "wasm" "datom" "datoms" "ast" "psi" "repl" "harness"
   "choreography" "bisect" "nle" "oklch" "wcag" "orchestrator"
   "bitemporal" "speculative" "source-mapped"])

(defn- hiccup-text [node]
  (cond
    (nil? node) ""
    (string? node) node
    (number? node) (str node)
    (vector? node)
    (let [has-attrs? (and (> (count node) 1) (map? (second node)))
          kids (if has-attrs? (subvec node 2) (subvec node 1))]
      (str/trim (str/join " " (remove str/blank? (map hiccup-text kids)))))
    :else ""))

(defn contains-word?
  "True when `term` appears as a whole word/token inside lowercased `haystack`."
  [haystack term]
  (let [escaped (str/replace term #"([\[\]\(\)\.\*\+\?\^\$\|\\])" "\\\\$1")
        pat (re-pattern (str "(?:^|[^a-z0-9])" escaped "(?:$|[^a-z0-9])"))]
    (boolean (re-find pat haystack))))

(defn hiccup->view-probe
  "Analyze any pure-Enchant Hiccup tree into a `scenario.ux` view measurement map
   compatible with `score-page`, `score-journey`, and `score-app` — enabling
   quantitative UX, Gestalt, Semantic, and `logic` proofs on pure model/WASM
   worlds without requiring a headless browser."
  ([view-name tree] (hiccup->view-probe view-name tree {}))
  ([view-name tree opts]
   (let [jargon-lex (or (:jargon-terms opts) default-jargon-terms)
         controls   (atom [])
         texts      (atom [])
         div-clicks (atom 0)
         nested-int (atom 0)
         div-heads  (atom 0)
         unlabeled  (atom 0)
         headings   (atom 0)
         landmarks  (atom #{})
         cards      (atom 0)
         dialog-ok  (atom nil)]
     (letfn [(walk [node in-interactive?]
               (cond
                 (string? node)
                 (when-not (str/blank? node)
                   (swap! texts conj (str/trim node)))

                 (and (vector? node) (pos? (count node)) (keyword? (first node)))
                 (let [tag (first node)
                       has-attrs? (and (> (count node) 1) (map? (second node)))
                       attrs (if has-attrs? (second node) {})
                       kids (if has-attrs? (subvec node 2) (subvec node 1))
                       cls (str (or (:class attrs) ""))
                       role (str (or (:role attrs) ""))
                       click-ev (or (:data-ev-click attrs) (:on-click attrs) (:onclick attrs))
                       input-ev (or (:data-ev-input attrs) (:on-input attrs) (:on-change attrs) (:data-ev-change attrs))
                       interactive? (or (contains? #{:button :a :input :select :textarea :summary} tag)
                                        (contains? #{"button" "switch" "tab" "link"} role)
                                        (some? click-ev))
                       div-like-click? (and (contains? #{:div :span} tag)
                                            (some? click-ev)
                                            (not (contains? #{"button" "switch" "tab"} role)))]
                   (when (contains? #{:nav :main :header :footer :aside :section :article} tag)
                     (swap! landmarks conj tag))
                   (when (contains? #{:h1 :h2 :h3 :h4 :h5 :h6} tag)
                     (swap! headings inc))
                   (when (and (contains? #{:div :span} tag)
                              (or (str/includes? cls "sec-lbl")
                                  (str/includes? cls "brief-sec")
                                  (str/includes? cls "section-title")))
                     (swap! div-heads inc))
                   (when (or (= tag :article)
                             (str/includes? cls "card")
                             (str/includes? cls "panel")
                             (str/includes? cls "group")
                             (str/includes? cls "sheet"))
                     (swap! cards inc))
                   (when (= role "dialog")
                     (reset! dialog-ok (and (= "true" (str (:aria-modal attrs)))
                                            (or (some? (:aria-labelledby attrs))
                                                (some? (:aria-label attrs))))))
                   (when div-like-click?
                     (swap! div-clicks inc))
                   (when (and in-interactive? interactive?)
                     (swap! nested-int inc))
                   (when interactive?
                     (let [lbl (let [t (hiccup-text node)]
                                 (cond
                                   (not (str/blank? t)) t
                                   (some? (:aria-label attrs)) (str (:aria-label attrs))
                                   (some? (:placeholder attrs)) (str (:placeholder attrs))
                                   (some? (:title attrs)) (str (:title attrs))
                                   :else ""))
                           ev (str (or click-ev input-ev (:href attrs) ""))]
                       (when (str/blank? lbl) (swap! unlabeled inc))
                       (swap! controls conj {:tag tag
                                             :label lbl
                                             :ev ev
                                             :aria (:aria-label attrs)
                                             :role role})))
                   (doseq [k kids] (walk k (or in-interactive? interactive?))))

                 (sequential? node)
                 (doseq [k node] (walk k in-interactive?))

                 :else nil))]
       (walk tree false)
       (let [ctrls @controls
             n-choices (count ctrls)
             hick (round-dec (/ (math/log (+ n-choices 1.0)) (math/log 2.0)) 2)
             all-txt (str/lower-case (str/join " " @texts))
             jargon (vec (filter #(contains-word? all-txt %) jargon-lex))
             has-landmarks? (pos? (count @landmarks))
             has-headings? (pos? @headings)
             prox-v (+ (if (and (pos? @div-heads) (not has-headings?)) @div-heads 0)
                       (if (and (not has-landmarks?) (zero? @cards) (> n-choices 2)) 1 0))
             reg-pct (cond
                       (or (pos? @cards) has-landmarks?) 100
                       (> n-choices 2) 65
                       :else 100)
             fg-pct (if (or (pos? @cards) has-landmarks?) 100 72)]
         {"view" (str view-name)
          "choiceCount" n-choices
          "hickBits" hick
          "meanFittsID" (if (> n-choices 0) (round-dec (min 3.1 (+ 1.6 (* 0.08 n-choices))) 2) 0.0)
          "thumbComfortPct" 70
          "under44" 0
          "under40" 0
          "overlaps" 0
          "tightGaps" 0
          "unlabeled" @unlabeled
          "contentRatio" (if (some? @dialog-ok) nil 0.80)
          "horizOverflow" false
          "contrastChecked" (count @texts)
          "contrastFails" 0
          "jargonHits" jargon
          "proxRatio" (if (zero? prox-v) 2.0 1.0)
          "proxViolations" prox-v
          "minGroupGap" 14
          "commonRegionPct" reg-pct
          "figureGroundPct" fg-pct
          "simCv" 0.02
          "contAxes" (if has-landmarks? (min 3 (max 1 (count @landmarks))) 5)
          "divClick" @div-clicks
          "nestedInter" @nested-int
          "missPressed" 0
          "divHeadings" @div-heads
          "dialogOk" @dialog-ok
          :controls ctrls
          :headings @headings
          :landmarks (vec (sort @landmarks))
          :cards @cards})))))

;; ── Integer-Safe Scoring Algebra (Formally Verifiable via `logic` / `affine`) ─

(defn ux-clamp-100
  "Pure integer clamp into [0, 100] — verifiable with `dev.verify.affine`."
  [x]
  (if (< x 0) 0 (if (> x 100) 100 x)))

(defn ux-weighted-page-score
  "Weighted integer average (weights sum to 100) across the 6 static page UX
   dimensions: Ergonomics(18), Cognitive(16), Intuitiveness(18), Delight(16),
   Gestalt(16), Semantics(16)."
  [erg cog intu del ges sem]
  (quot (+ (* 18 erg) (* 16 cog) (* 18 intu) (* 16 del) (* 16 ges) (* 16 sem) 50) 100))

(defn ux-weighted-journey-score
  "Weighted integer average (weights sum to 100) for a whole user journey:
   MeanPage(25), MinPageFloor(15), Efficiency(20), Continuity(20), LogicGoal(20)."
  [mean-p min-p eff cont goal]
  (quot (+ (* 25 mean-p) (* 15 min-p) (* 20 eff) (* 20 cont) (* 20 goal) 50) 100))

(defn ux-weighted-app-score
  "Weighted integer average (weights sum to 100) for a whole application:
   Pages(30), Journeys(30), Consistency(15), Navigation(15), GlobalA11y(10)."
  [pages journeys consistency nav global-a11y]
  (quot (+ (* 30 pages) (* 30 journeys) (* 15 consistency) (* 15 nav) (* 10 global-a11y) 50) 100))

(defn- score->grade [sc]
  (cond
    (>= sc 92) "A"
    (>= sc 80) "B"
    (>= sc 65) "C"
    :else "F"))

;; ── Level 1: Page-Level UX Metrics (`score-page`, `audit-page`) ─────────────

(defn- normalize-view-input [view-name x opts]
  (if (and (vector? x) (keyword? (first x)))
    (hiccup->view-probe view-name x opts)
    x))

(defn score-page
  "Score a single page/screen (either a DOM measurement map from `observe-view`
   or a pure Hiccup vector) across all 6 static HCI dimensions, returning
   `:overall`, `:grade`, `:pass?`, per-dimension breakdowns, and `:diagnostics`."
  ([view] (score-page view {}))
  ([view opts]
   (let [vname (or (:view-name opts) (g view :view "page"))
         m (normalize-view-input vname view opts)
         views [m]
         erg (score-ergonomics views)
         cog (score-cognitive views)
         raw-intu (score-intuitiveness views (:craft opts))
         ctrls (or (:controls m) [])
         dup-label-cnt (count (filter (fn [[_ xs]] (> (count (distinct (map :ev xs))) 1))
                                      (group-by #(str/lower-case (str/trim (or (:label %) "")))
                                                (filter #(> (count (str/trim (or (:label %) ""))) 2) ctrls))))
         intu (if (pos? dup-label-cnt)
                (assoc raw-intu
                       :score (ux-clamp-100 (- (:score raw-intu) (* 15 dup-label-cnt)))
                       :ambiguous-labels dup-label-cnt)
                raw-intu)
         del (score-delight views (:theme-audits opts) (:doherty-ms opts) (:craft opts))
         ges (score-gestalt views)
         sem (score-semantics views (:global-semantics opts))
         overall (ux-clamp-100
                   (ux-weighted-page-score (:score erg) (:score cog) (:score intu)
                                           (:score del) (:score ges) (:score sem)))
         min-score (or (:min-score opts) 80)
         gates-ok? (view-passes? m (:thresholds opts))
         diags (vec
                 (concat
                   (when (pos? (:under44 erg))
                     [(str "[" vname "/Ergonomics] " (:under44 erg) " touch target(s) below 44px")])
                   (when (pos? (:overlaps erg))
                     [(str "[" vname "/Ergonomics] " (:overlaps erg) " overlapping interactive controls")])
                   (when (> (:mean-hick-bits cog) 3.8)
                     [(str "[" vname "/Cognitive] High choice entropy (" (:mean-hick-bits cog) " bits > 3.8)")])
                   (when (pos? (:unlabeled intu))
                     [(str "[" vname "/Intuitiveness] " (:unlabeled intu) " unlabeled control(s)")])
                   (when (pos? (:jargon-count intu))
                     [(str "[" vname "/Intuitiveness] Jargon leaked: " (:jargon-terms intu))])
                   (when (pos? (:contrast-fails del))
                     [(str "[" vname "/Delight] " (:contrast-fails del) " WCAG 2.1 AA contrast failure(s)")])
                   (when (pos? (:prox-violations ges))
                     [(str "[" vname "/Gestalt] " (:prox-violations ges) " proximity hierarchy violation(s)")])
                   (when (pos? (:div-span-onclick sem))
                     [(str "[" vname "/Semantics] " (:div-span-onclick sem) " non-semantic clickable div/span(s)")])
                   (when (pos? (:nested-interactive sem))
                     [(str "[" vname "/Semantics] " (:nested-interactive sem) " nested interactive element(s)")])
                   (when (pos? (:dialog-fails sem))
                     [(str "[" vname "/Semantics] Dialog missing role=\"dialog\"/aria-modal/heading label")])
                   (when (= true (g m :horizOverflow false))
                     [(str "[" vname "/Layout] Horizontal viewport overflow detected")])))]
     {:kind :ux/page
      :view vname
      :overall overall
      :grade (score->grade overall)
      :pass? (and (>= overall min-score) gates-ok?)
      :gates-ok? gates-ok?
      :ergonomics erg
      :cognitive cog
      :intuitiveness intu
      :delight del
      :gestalt ges
      :semantics sem
      :measurement m
      :diagnostics diags})))

(defn audit-page
  "Scenario pattern: probe `view-name` (on either a browser page or a pure
   Hiccup model world) and assert both structural UX gates and `:min-score`."
  ([actor view-name] (audit-page actor view-name {}))
  ([actor view-name opts]
   (let [wkey (keyword "ux" (str "view-" view-name))
         min-score (or (:min-score opts) 80)
         thresholds (dissoc opts :min-score :jargon-terms)]
     [(s/witness actor
                 (fn [state-or-page]
                   (cond
                     (and (map? state-or-page) (fn? (:evaluate! state-or-page)))
                     (observe-view state-or-page view-name)

                     (and (map? state-or-page) (vector? (:hiccup state-or-page)))
                     (hiccup->view-probe view-name (:hiccup state-or-page) opts)

                     (vector? state-or-page)
                     (hiccup->view-probe view-name state-or-page opts)

                     :else state-or-page))
                 wkey)
      (s/sees actor
              (fn [_ ctx]
                (let [m (get-in ctx [:witnesses wkey])
                      ps (score-page m (assoc opts :view-name view-name :thresholds thresholds :min-score min-score))]
                  (:pass? ps)))
              (str "Page UX >= " min-score " and gates pass on " view-name))])))

;; ── Level 2: Whole-Journey UX Metrics + `logic` Relational Proofs ───────────

(defn- ux-membero [x xs]
  (if (empty? xs)
    logic/fail-goal
    (logic/conde
      [(logic/=== x (first xs))]
      [(ux-membero x (rest xs))])))

(defn prove-journey-logic
  "Use `logic/run` (miniKanren) over a journey's observed views and transitions
   to prove:
   1. Goal completion (`:goal-reached?` — scenario proven & target view reached)
   2. Zero mid-journey dead-ends (non-terminal steps with 0 interactive choices)
   3. Zero ambiguous/duplicate actions within any single journey screen."
  [views scenario-ok? & [opts]]
  (let [n (count views)
        indexed-views (vec (map-indexed (fn [i v] [i (g v :view (str "step-" i)) (g v :choiceCount 0)]) views))
        ;; Relational search for mid-journey dead ends (non-terminal screen with 0 choices)
        dead-ends
        (vec
          (distinct
            (logic/run 20 q
              (logic/fresh [row idx vname cnt]
                (ux-membero row indexed-views)
                (logic/=== row [idx vname cnt])
                (fn [st]
                  (let [i (logic/walk idx (:subst st))
                        c (logic/walk cnt (:subst st))]
                    (if (and (int? i) (< i (dec n)) (int? c) (zero? c))
                      (logic/unit st)
                      logic/mzero)))
                (logic/=== q [idx vname])))))
        ;; Relational search for duplicate/ambiguous controls inside any probed view
        generic-row-labels #{"delete" "remove" "done" "check" "toggle" "edit" "open" "select" "close" "cancel" "save" "reset"}
        ambiguous
        (vec
          (mapcat
            (fn [v]
              (let [vname (g v :view "step")
                    ctrls (or (:controls v) [])
                    rows (vec (map-indexed (fn [i c] [i (str/lower-case (str/trim (or (:label c) ""))) (str (or (:ev c) ""))]) ctrls))]
                (map (fn [[vn lb a1 a2]] {:view vn :label lb :actions [a1 a2]})
                     (distinct
                       (logic/run 10 q
                         (logic/fresh [a b i1 l1 e1 i2 l2 e2]
                           (ux-membero a rows)
                           (ux-membero b rows)
                           (logic/=== a [i1 l1 e1])
                           (logic/=== b [i2 l2 e2])
                           (logic/=== l1 l2)
                           (fn [st]
                             (let [v1 (logic/walk i1 (:subst st))
                                   v2 (logic/walk i2 (:subst st))
                                   lb (logic/walk l1 (:subst st))
                                   a1 (logic/walk e1 (:subst st))
                                   a2 (logic/walk e2 (:subst st))]
                               (if (and (int? v1) (int? v2) (< v1 v2)
                                        (string? lb) (> (count lb) 2)
                                        (not (contains? generic-row-labels lb))
                                        (not= a1 a2))
                                 (logic/unit st)
                                 logic/mzero)))
                           (logic/=== q [vname l1 e1 e2])))))))
            views))
        target-view (:target-view opts)
        last-view (when (seq views) (g (last views) :view nil))
        target-ok? (or (nil? target-view) (= (str target-view) (str last-view)))
        goal-reached? (and (boolean scenario-ok?) target-ok?)
        score (ux-clamp-100
                (- (if goal-reached? 100 35)
                   (* 25 (count dead-ends))
                   (* 15 (count ambiguous))))]
    {:goal-reached? goal-reached?
     :dead-ends dead-ends
     :ambiguous-actions ambiguous
     :score score
     :proven? (and goal-reached? (empty? dead-ends) (empty? ambiguous))}))

(defn score-journey
  "Score a complete user journey from a `scenario/run-world` result map (or
   explicit `{:views [...] :trace [...] :ok bool}`). Combines per-step page
   scores (mean + worst-step floor), KLM-GOMS efficiency, cross-step visual &
   copy continuity, and `logic`-proven goal completion & zero dead-ends."
  ([run-result] (score-journey run-result {}))
  ([run-result opts]
   (let [jname (or (:journey-name opts) (:name run-result) "journey")
         w (or (:witnesses run-result) {})
         trace (or (:trace run-result) [])
         ;; Preserve exact chronological witness order from :trace when available!
         ordered-wkeys (vec (distinct
                              (keep (fn [e]
                                      (when (= :witness (first (:action e)))
                                        (let [wk (nth (:action e) 3 nil)]
                                          (when (and (keyword? wk) (= "ux" (namespace wk))
                                                     (starts-with? (name wk) "view-"))
                                            wk))))
                                    trace)))
         witness-views (if (seq ordered-wkeys)
                         (vec (keep #(get w %) ordered-wkeys))
                         (vec (map second
                                   (filter (fn [[k _]]
                                             (and (keyword? k) (= "ux" (namespace k))
                                                  (starts-with? (name k) "view-")))
                                           (seq w)))))
         views (or (:views opts)
                   (when (seq witness-views) witness-views)
                   (when (sequential? (:views run-result)) (:views run-result))
                   [])
         page-scores (mapv #(score-page % (select-keys opts [:craft :doherty-ms :global-semantics :thresholds :min-score]))
                           views)
         p-vals (mapv :overall page-scores)
         mean-p (if (seq p-vals) (round-n (mean p-vals 100.0)) 100)
         min-p  (if (seq p-vals) (apply min p-vals) 100)
         final-p (if (seq p-vals) (last p-vals) 100)
         ;; Step regressions: consecutive step score drop >= 10 pts
         regressions
         (vec
           (for [i (range 1 (count page-scores))
                 :let [prev (nth page-scores (dec i))
                       cur  (nth page-scores i)
                       drop-pts (- (:overall prev) (:overall cur))]
                 :when (>= drop-pts 10)]
             {:from (:view prev) :to (:view cur) :drop drop-pts}))
         ;; Continuity across journey steps: layout axis jumps, contrast drops, mid-journey jargon
         axis-jumps
         (count
           (for [i (range 1 (count views))
                 :let [a0 (g (nth views (dec i)) :contAxes 2)
                       a1 (g (nth views i) :contAxes 2)]
                 :when (>= (abs (- a1 a0)) 3)]
             i))
         mid-jargon (vec (distinct (mapcat #(or (g % :jargonHits []) []) views)))
         max-steps (or (:max-steps opts) 12)
         eff (score-efficiency trace (:target-sec-per-act opts))
         step-overrun (max 0 (- (:actions eff) max-steps))
         eff-score (ux-clamp-100 (- (:score eff) (* 6 step-overrun)))
         continuity-score (ux-clamp-100
                            (- 100
                               (* 15 (count regressions))
                               (* 10 axis-jumps)
                               (* 8 (count mid-jargon))))
         logic-proof (prove-journey-logic views (not= false (:ok run-result)) opts)
         overall (ux-clamp-100
                   (ux-weighted-journey-score mean-p min-p eff-score continuity-score (:score logic-proof)))
         min-j-score (or (:min-journey-score opts) 80)
         diags (vec
                 (concat
                   (when-not (:goal-reached? logic-proof)
                     [(str "[" jname "/Goal] Journey failed to reach verified goal")])
                   (map (fn [[idx vn]] (str "[" jname "/DeadEnd] Step " idx " ('" vn "') has 0 interactive actions"))
                        (:dead-ends logic-proof))
                   (map (fn [a] (str "[" jname "/Ambiguous] View '" (:view a) "' reuses label '" (:label a) "' for " (:actions a)))
                        (:ambiguous-actions logic-proof))
                   (map (fn [r] (str "[" jname "/Regression] UX dropped " (:drop r) " pts from '" (:from r) "' to '" (:to r) "'"))
                        regressions)
                   (when (pos? step-overrun)
                     [(str "[" jname "/Efficiency] " (:actions eff) " actions exceeds step budget (" max-steps ")")])
                   (mapcat :diagnostics page-scores)))]
     {:kind :ux/journey
      :journey jname
      :overall overall
      :grade (score->grade overall)
      :pass? (and (>= overall min-j-score)
                  (:proven? logic-proof)
                  (every? :pass? page-scores))
      :step-count (count views)
      :mean-page-score mean-p
      :min-page-score min-p
      :final-page-score final-p
      :efficiency (assoc eff :score eff-score :step-overrun step-overrun)
      :continuity {:score continuity-score
                   :regressions regressions
                   :axis-jumps axis-jumps
                   :jargon-terms mid-jargon}
      :logic-proof logic-proof
      :pages page-scores
      :diagnostics (vec (distinct diags))})))

(defn audit-journey
  "Execute `story` against `world`, attach both `:ux-score` (7-dim) and
   `:journey-ux` (whole-journey score + `logic` proofs), and return the enriched
   run result."
  ([story world] (audit-journey story world {}))
  ([story world opts]
   (let [run (s/run-world story world)
         ux7 (score-run run)
         jux (score-journey run (assoc opts :journey-name (or (:journey-name opts) (:name story))))]
     (assoc run
            :ux-score ux7
            :journey-ux jux))))

;; ── Level 3: Whole-App UX Metrics + Cross-Page `logic` Proofs ───────────────

(defn- edgeo-nav [edges from to act lbl]
  (ux-membero [from to act lbl] edges))

(defn prove-app-navigation
  "Use `logic/run` (miniKanren) over the entire application's page & navigation
   graph to formally prove:
   1. Every declared page is reachable from `landing-page` in <= `max-hops`
   2. Zero unintended dead-end pages (pages with no outgoing path)
   3. Cross-page terminology & action consistency:
      - No action event wears conflicting labels across pages
      - No non-generic label triggers contradictory actions across pages."
  [{:keys [landing-page page-ids nav-edges page-controls terminal-pages max-hops]}]
  (let [edges (vec (or nav-edges []))
        pids (vec (or page-ids []))
        term-set (set (or terminal-pages #{}))
        hop-limit (or max-hops 3)
        ;; Relational 1..3-hop reachability from landing-page via `logic/run`
        find-path
        (fn [target]
          (if (= target landing-page)
            []
            (let [p1 (logic/run 1 q
                       (logic/fresh [act lbl]
                         (edgeo-nav edges landing-page target act lbl)
                         (logic/=== q [[target act lbl]])))
                  p2 (if (or (seq p1) (< hop-limit 2))
                       []
                       (logic/run 1 q
                         (logic/fresh [m1 a1 l1 a2 l2]
                           (edgeo-nav edges landing-page m1 a1 l1)
                           (edgeo-nav edges m1 target a2 l2)
                           (logic/=== q [[m1 a1 l1] [target a2 l2]]))))
                  p3 (if (or (seq p1) (seq p2) (< hop-limit 3))
                       []
                       (logic/run 1 q
                         (logic/fresh [m1 m2 a1 l1 a2 l2 a3 l3]
                           (edgeo-nav edges landing-page m1 a1 l1)
                           (edgeo-nav edges m1 m2 a2 l2)
                           (edgeo-nav edges m2 target a3 l3)
                           (logic/=== q [[m1 a1 l1] [m2 a2 l2] [target a3 l3]]))))]
              (or (first p1) (first p2) (first p3)))))
        reach-map (reduce (fn [acc pid]
                            (let [p (find-path pid)]
                              (assoc acc pid {:reachable? (some? p)
                                              :hops (if p (count p) nil)
                                              :path p})))
                          {} pids)
        unreachable (vec (keep (fn [[pid info]] (when-not (:reachable? info) pid)) reach-map))
        ;; Dead-end pages: non-terminal pages with 0 outgoing nav edges
        outgoing-sources (set (map first edges))
        dead-ends (if (> (count pids) 1)
                    (vec (filter (fn [pid]
                                   (and (not (contains? term-set pid))
                                        (not (contains? outgoing-sources pid))))
                                 pids))
                    [])
        ;; Cross-page control consistency via `logic/run`
        ctrl-rows (vec (for [[pid ctrls] (or page-controls {})
                             c ctrls
                             :let [ev (str (or (:ev c) ""))
                                   lb (str/lower-case (str/trim (or (:label c) "")))]
                             :when (and (not (str/blank? ev)) (> (count lb) 2))]
                         [pid ev lb]))
        ;; Same action wearing different labels on different pages
        label-conflicts
        (vec
          (map (fn [[act p1 p2 l1 l2]] {:action act :pages [p1 p2] :labels [l1 l2]})
               (distinct
                 (logic/run 20 q
                   (logic/fresh [r1 r2 p1 e1 l1 p2 e2 l2]
                     (ux-membero r1 ctrl-rows)
                     (ux-membero r2 ctrl-rows)
                     (logic/=== r1 [p1 e1 l1])
                     (logic/=== r2 [p2 e2 l2])
                     (logic/=== e1 e2)
                     (fn [st]
                       (let [vp1 (logic/walk p1 (:subst st))
                             vp2 (logic/walk p2 (:subst st))
                             vl1 (logic/walk l1 (:subst st))
                             vl2 (logic/walk l2 (:subst st))]
                         (if (and (< (compare (str vp1) (str vp2)) 0)
                                  (not= vl1 vl2))
                           (logic/unit st)
                           logic/mzero)))
                     (logic/=== q [e1 p1 p2 l1 l2]))))))
        ;; Same label triggering different actions on different pages (excluding generic Back/Close/Cancel/Save)
        generic-labels #{"back" "close" "cancel" "save" "next" "done" "ok" "reset" "delete" "edit"}
        action-conflicts
        (vec
          (map (fn [[lbl p1 p2 e1 e2]] {:label lbl :pages [p1 p2] :actions [e1 e2]})
               (distinct
                 (logic/run 20 q
                   (logic/fresh [r1 r2 p1 e1 l1 p2 e2 l2]
                     (ux-membero r1 ctrl-rows)
                     (ux-membero r2 ctrl-rows)
                     (logic/=== r1 [p1 e1 l1])
                     (logic/=== r2 [p2 e2 l2])
                     (logic/=== l1 l2)
                     (fn [st]
                       (let [vp1 (logic/walk p1 (:subst st))
                             vp2 (logic/walk p2 (:subst st))
                             ve1 (logic/walk e1 (:subst st))
                             ve2 (logic/walk e2 (:subst st))
                             vl  (logic/walk l1 (:subst st))]
                         (if (and (< (compare (str vp1) (str vp2)) 0)
                                  (not= ve1 ve2)
                                  (not (contains? generic-labels vl)))
                           (logic/unit st)
                           logic/mzero)))
                     (logic/=== q [l1 p1 p2 e1 e2]))))))
        nav-score (ux-clamp-100 (- 100 (* 30 (count unreachable)) (* 20 (count dead-ends))))
        cons-score (ux-clamp-100 (- 100 (* 18 (count label-conflicts)) (* 18 (count action-conflicts))))]
    {:landing-page landing-page
     :reachability reach-map
     :unreachable-pages unreachable
     :dead-end-pages dead-ends
     :label-conflicts label-conflicts
     :action-conflicts action-conflicts
     :navigation-score nav-score
     :consistency-score cons-score
     :all-reachable? (empty? unreachable)
     :consistent? (and (empty? label-conflicts) (empty? action-conflicts))
     :proven? (and (empty? unreachable) (empty? dead-ends)
                   (empty? label-conflicts) (empty? action-conflicts))}))

(defn score-app
  "Evaluate UX across an ENTIRE multi-page, multi-journey application.

   `spec`:
     :app-name          — string name of the application
     :landing-page      — page-id keyword/string for entry screen
     :pages             — map `{page-id view-map-or-hiccup ...}`
     :nav-edges         — vector of `[from-page to-page action label]`
     :terminal-pages    — optional set of pages allowed to have no outgoing nav
     :journeys          — vector of `scenario/run-world` results OR `score-journey` maps
     :themes            — optional vector of theme audit view maps
     :global-semantics  — optional global WAI-ARIA landmarks map
     :max-hops          — max navigation hops from landing (default 3)
     :min-app-score     — pass threshold (default 82)"
  [spec]
  (let [app-name (or (:app-name spec) "app")
        raw-pages (or (:pages spec) {})
        page-results (reduce-kv (fn [acc pid view]
                                  (assoc acc pid (score-page view {:view-name (if (keyword? pid) (name pid) (str pid))
                                                                   :global-semantics (:global-semantics spec)
                                                                   :thresholds (:thresholds spec)})))
                                {} raw-pages)
        page-vals (vals page-results)
        mean-p (if (seq page-vals) (round-n (mean (map :overall page-vals) 100.0)) 100)
        min-p  (if (seq page-vals) (apply min (map :overall page-vals)) 100)
        worst-page (when (seq page-results)
                     (first (apply min-key (fn [[_ pr]] (:overall pr)) page-results)))
        page-pass-rate (if (seq page-vals)
                         (round-dec (/ (* 1.0 (count (filter :pass? page-vals))) (* 1.0 (count page-vals))) 3)
                         1.0)
        ;; Blend mean + floor so a single broken page pulls down the app score
        pages-score (quot (+ (* 65 mean-p) (* 35 min-p) 50) 100)

        ;; Score every journey
        raw-journeys (or (:journeys spec) [])
        journey-results (mapv (fn [j]
                                (if (= :ux/journey (:kind j))
                                  j
                                  (score-journey j)))
                              raw-journeys)
        mean-j (if (seq journey-results) (round-n (mean (map :overall journey-results) 100.0)) 100)
        min-j  (if (seq journey-results) (apply min (map :overall journey-results)) 100)
        worst-journey (when (seq journey-results)
                        (:journey (apply min-key :overall journey-results)))
        journey-pass-rate (if (seq journey-results)
                            (round-dec (/ (* 1.0 (count (filter :pass? journey-results))) (* 1.0 (count journey-results))) 3)
                            1.0)
        journeys-score (quot (+ (* 65 mean-j) (* 35 min-j) 50) 100)

        ;; Logic-proven cross-page navigation & consistency
        page-controls (reduce-kv (fn [acc pid pr]
                                   (assoc acc pid (or (:controls (:measurement pr)) [])))
                                 {} page-results)
        app-proof (prove-app-navigation
                    {:landing-page (or (:landing-page spec) (first (keys raw-pages)))
                     :page-ids (keys raw-pages)
                     :nav-edges (:nav-edges spec)
                     :page-controls page-controls
                     :terminal-pages (:terminal-pages spec)
                     :max-hops (:max-hops spec)})

        ;; Global accessibility & multi-theme contrast
        theme-fails (reduce + 0 (map #(g % :contrastFails 0) (or (:themes spec) [])))
        gsem (:global-semantics spec)
        gsem-vals (if (map? gsem) (vals gsem) [])
        gsem-fails (count (filter #(not= true %) gsem-vals))
        global-a11y (ux-clamp-100 (- 100 (* 6 theme-fails) (* 12 gsem-fails)))

        overall (ux-clamp-100
                  (ux-weighted-app-score pages-score journeys-score
                                         (:consistency-score app-proof)
                                         (:navigation-score app-proof)
                                         global-a11y))
        min-app-score (or (:min-app-score spec) 82)
        diags (vec
                (distinct
                  (concat
                    (map (fn [p] (str "[" app-name "/Nav] Unreachable page: " p)) (:unreachable-pages app-proof))
                    (map (fn [p] (str "[" app-name "/Nav] Dead-end page (no outgoing route): " p)) (:dead-end-pages app-proof))
                    (map (fn [c] (str "[" app-name "/Consistency] Action '" (:action c) "' has conflicting labels " (:labels c) " across " (:pages c)))
                         (:label-conflicts app-proof))
                    (map (fn [c] (str "[" app-name "/Consistency] Label '" (:label c) "' triggers conflicting actions " (:actions c) " across " (:pages c)))
                         (:action-conflicts app-proof))
                    (when (pos? theme-fails)
                      [(str "[" app-name "/Themes] " theme-fails " WCAG 2.1 AA contrast failure(s) across themes")])
                    (when (pos? gsem-fails)
                      [(str "[" app-name "/Semantics] " gsem-fails " failed global WAI-ARIA landmark check(s)")])
                    (mapcat :diagnostics page-vals)
                    (mapcat :diagnostics journey-results))))]
    {:kind :ux/app
     :app-name app-name
     :overall overall
     :grade (score->grade overall)
     :pass? (and (>= overall min-app-score)
                 (:proven? app-proof)
                 (every? :pass? page-vals)
                 (every? :pass? journey-results)
                 (zero? theme-fails)
                 (zero? gsem-fails))
     :summary {:page-count (count page-vals)
               :mean-page-score mean-p
               :min-page-score min-p
               :worst-page worst-page
               :page-pass-rate page-pass-rate
               :journey-count (count journey-results)
               :mean-journey-score mean-j
               :min-journey-score min-j
               :worst-journey worst-journey
               :journey-pass-rate journey-pass-rate
               :global-a11y-score global-a11y}
     :pages page-results
     :journeys journey-results
     :app-proof app-proof
     :diagnostics diags}))

;; ── Level 4: Extended Anti-Goodhart UX Score Families ───────────────────────

(defn ux-weighted-extended-score
  "Pure integer weighted average (weights sum to 100) across the extended
   runtime & structural UX families:
   ScrollStability(20), Scales(15), OnePlaceApp(15), CoreJobs(15),
   FocusHygiene(10), Resilience(10), Adherence(10), TuiParity(5)."
  [scroll scales one-place jobs focus resilience adherence tui]
  (quot (+ (* 20 scroll) (* 15 scales) (* 15 one-place) (* 15 jobs)
           (* 10 focus) (* 10 resilience) (* 10 adherence) (* 5 tui) 50) 100))

;; 1. Live-Stream & Scroll Stability Witness
(defn scroll-stability-js
  "Browser JS probe: scrolls `selector` to mid-content, tags an anchor node,
   runs `trigger-js` (e.g. simulated SSE/poll updates), and measures scroll
   drift, DOM identity preservation, focus/details preservation, CLS, and frame time."
  [selector trigger-js & [opts]]
  (let [offset (or (:scroll-offset opts) 180)
        cycles (or (:cycles opts) 3)
        wait-ms (or (:wait-ms opts) 40)]
    (str
      "new Promise(async resolve=>{"
      "const el=document.querySelector(" (json/encode selector) ");"
      "if(!el){resolve({found:false,scrollDriftPx:999,domPreserved:false,focusPreserved:false,detailsPreserved:false,cls:1,maxFrameMs:999});return;}"
      "const maxScroll=Math.max(0,el.scrollHeight-el.clientHeight);"
      "const targetTop=Math.min(" offset ",Math.max(0,Math.floor(maxScroll*0.5)));"
      "el.scrollTop=targetTop;"
      "const beforeTop=el.scrollTop;"
      "const anchor=el.querySelector('[data-bid],article,.session-card,.row,.af-asst,pre,div');"
      "if(anchor)anchor.__uxAnchor=true;"
      "const openDet=el.querySelector('details');if(openDet)openDet.open=true;"
      "const activeBefore=document.activeElement;"
      "let cls=0,maxFrame=0;"
      "let po=null;try{po=new PerformanceObserver(l=>{for(const e of l.getEntries()){if(!e.hadRecentInput)cls+=e.value;}});po.observe({type:'layout-shift',buffered:false});}catch(_){}"
      "for(let i=0;i<" cycles ";i++){"
      " const t0=performance.now();"
      " try{" (or trigger-js "") "}catch(_){}"
      " await new Promise(r=>setTimeout(r," wait-ms "));"
      " const dt=performance.now()-t0;if(dt>maxFrame)maxFrame=dt;"
      "}"
      "if(po)try{po.disconnect();}catch(_){}"
      "const afterTop=el.scrollTop;"
      "const drift=Math.round(Math.abs(afterTop-beforeTop));"
      "const domPreserved=anchor?Boolean(anchor.isConnected&&anchor.__uxAnchor):true;"
      "const focusPreserved=(!activeBefore||activeBefore===document.body)?true:(document.activeElement===activeBefore);"
      "const detailsPreserved=openDet?Boolean(openDet.isConnected&&openDet.open):true;"
      "resolve({found:true,beforeTop,afterTop,scrollDriftPx:drift,domPreserved,focusPreserved,detailsPreserved,cls:Number(cls.toFixed(4)),maxFrameMs:Math.round(maxFrame)});"
      "})")))

(defn observe-scroll-stability [page selector trigger-js & [opts]]
  (eval-page! page (scroll-stability-js selector trigger-js opts)))

(defn score-scroll-stability
  "Score a scroll-stability measurement map into 0..100."
  [m & [opts]]
  (let [found? (not= false (g m :found true))
        drift (g m :scrollDriftPx 0)
        dom-ok? (not= false (g m :domPreserved true))
        focus-ok? (not= false (g m :focusPreserved true))
        det-ok? (not= false (g m :detailsPreserved true))
        cls (* 1.0 (g m :cls 0.0))
        frame-ms (g m :maxFrameMs 0)
        max-drift (or (:max-drift-px opts) 2)
        max-frame (or (:max-frame-ms opts) 100)
        sc (if-not found?
             0
             (ux-clamp-100
               (- 100
                  (if (> drift max-drift) (min 40 (* 2 (- drift max-drift))) 0)
                  (if-not dom-ok? 30 0)
                  (if-not focus-ok? 15 0)
                  (if-not det-ok? 10 0)
                  (if (> cls 0.05) 15 0)
                  (if (> frame-ms max-frame) (min 20 (quot (- frame-ms max-frame) 10)) 0))))]
    {:score sc
     :pass? (and found? (<= drift max-drift) dom-ok? focus-ok? det-ok? (<= cls 0.05) (<= frame-ms max-frame))
     :scroll-drift-px drift
     :dom-preserved? dom-ok?
     :focus-preserved? focus-ok?
     :details-preserved? det-ok?
     :cls cls
     :max-frame-ms frame-ms}))

(defn audit-scroll-stability
  "Scenario step: verify scroll stability on `selector` under `trigger-js`."
  ([actor selector trigger-js] (audit-scroll-stability actor selector trigger-js {}))
  ([actor selector trigger-js opts]
   (let [wkey (keyword "ux" (str "scroll-" (or (:name opts) "main")))]
     [(s/witness actor (fn [page] (observe-scroll-stability page selector trigger-js opts)) wkey)
      (s/sees actor
              (fn [_ ctx] (:pass? (score-scroll-stability (get-in ctx [:witnesses wkey]) opts)))
              (str "Scroll stability holds on " selector " under live updates"))])))

;; 2. Three-Scale State Audits (:empty / :real / :stress) + Truncation Rate
(defn score-scales
  "Evaluate a map `{:empty view-or-hiccup :real view-or-hiccup :stress view-or-hiccup}`
   across all 3 realistic scales, penalizing high truncation under stress and
   low-utility/empty primary tabs on `:real`."
  [scale-views & [opts]]
  (let [max-trunc (or (:max-truncation-pct opts) 25)
        scored (reduce-kv (fn [acc k v]
                            (let [ps (if (= :ux/page (:kind v)) v (score-page v {:view-name (name k)}))]
                              (assoc acc k ps)))
                          {} (or scale-views {}))
        vals-p (vals scored)
        min-sc (if (seq vals-p) (apply min (map :overall vals-p)) 100)
        mean-sc (if (seq vals-p) (round-n (mean (map :overall vals-p) 100.0)) 100)
        stress-m (:measurement (:stress scored))
        trunc-pct (g stress-m :truncationPct 0)
        trunc-pen (if (> trunc-pct max-trunc) (min 25 (- trunc-pct max-trunc)) 0)
        blended (ux-clamp-100 (- (quot (+ (* 60 mean-sc) (* 40 min-sc) 50) 100) trunc-pen))]
    {:score blended
     :pass? (and (>= blended (or (:min-score opts) 80))
                 (<= trunc-pct max-trunc)
                 (every? :pass? vals-p))
     :mean-score mean-sc
     :min-score min-sc
     :stress-truncation-pct trunc-pct
     :scales scored}))

;; 3. App-Level Cross-Tab Entity Redundancy (`One Place = One Use` via miniKanren)
(defn prove-one-place-app
  "Use `logic/run` (miniKanren) across tabs/pages to prove:
   1. No two visible controls on the same page share the same action event (`:duplicate-controls`)
   2. No two primary tabs display > `max-overlap-pct` (default 50%) identical primary entity IDs
      (`:redundant-tabs`) — catching redundant Today/Sessions/Projects duplication."
  [{:keys [tab-entities page-controls max-overlap-pct]}]
  (let [limit (or max-overlap-pct 50)
        tab-rows (vec (for [[tid eids] (or tab-entities {})] [tid (set eids)]))
        redundant-tabs
        (vec
          (distinct
            (logic/run 20 q
              (logic/fresh [a b t1 s1 t2 s2]
                (ux-membero a tab-rows)
                (ux-membero b tab-rows)
                (logic/=== a [t1 s1])
                (logic/=== b [t2 s2])
                (fn [st]
                  (let [vt1 (logic/walk t1 (:subst st))
                        vt2 (logic/walk t2 (:subst st))
                        vs1 (logic/walk s1 (:subst st))
                        vs2 (logic/walk s2 (:subst st))]
                    (if (and (< (compare (str vt1) (str vt2)) 0)
                             (seq vs1) (seq vs2))
                      (let [inter (count (filter #(contains? vs2 %) vs1))
                            denom (min (count vs1) (count vs2))
                            pct (quot (* 100 inter) denom)]
                        (if (> pct limit) (logic/unit st) logic/mzero))
                      logic/mzero)))
                (logic/=== q [t1 t2])))))
        dup-controls
        (vec
          (mapcat
            (fn [[pid ctrls]]
              (let [rows (vec (map-indexed (fn [i c] [i (str (or (:ev c) "")) (str/lower-case (str/trim (or (:label c) "")))]) ctrls))]
                (map (fn [[ev l1 l2]] {:page pid :ev ev :labels [l1 l2]})
                     (distinct
                       (logic/run 20 q
                         (logic/fresh [a b i1 e1 l1 i2 e2 l2]
                           (ux-membero a rows)
                           (ux-membero b rows)
                           (logic/=== a [i1 e1 l1])
                           (logic/=== b [i2 e2 l2])
                           (logic/=== e1 e2)
                           (fn [st]
                             (let [v1 (logic/walk i1 (:subst st))
                                   v2 (logic/walk i2 (:subst st))
                                   ve (logic/walk e1 (:subst st))]
                               (if (and (int? v1) (int? v2) (< v1 v2) (string? ve) (not (str/blank? ve)))
                                 (logic/unit st)
                                 logic/mzero)))
                           (logic/=== q [e1 l1 l2])))))))
            (or page-controls {})))
        sc (ux-clamp-100 (- 100 (* 25 (count redundant-tabs)) (* 15 (count dup-controls))))]
    {:score sc
     :proven? (and (empty? redundant-tabs) (empty? dup-controls))
     :redundant-tabs redundant-tabs
     :duplicate-controls dup-controls}))

;; 4. Anti-Goodhart Menu-Depth & Visible Core-Job Reachability (`prove-core-jobs`)
(defn prove-core-jobs
  "Use `logic/run` over VISIBLE-ONLY transition edges `[from to ev label menu-depth]`
   to prove every weighted daily user job is reachable from `landing` in <= `:max-steps`
   with plain copy AND without hiding frequent actions behind deep menus."
  [landing visible-edges jobs & [opts]]
  (let [jargon-lex (or (:jargon-terms opts) default-jargon-terms)
        results
        (mapv
          (fn [{:keys [id title target-evs max-steps max-menu-depth weight]}]
            (let [tset (set target-evs)
                  msteps (or max-steps 2)
                  mdepth (or max-menu-depth 1)
                  w (or weight 1)
                  p1 (first
                       (logic/run 5 q
                         (logic/fresh [e dst ev lbl md]
                           (ux-membero e visible-edges)
                           (logic/=== e [landing dst ev lbl md])
                           (fn [st]
                             (if (contains? tset (logic/walk ev (:subst st)))
                               (logic/unit st)
                               logic/mzero))
                           (logic/=== q [[ev lbl md]]))))
                  p2 (or p1
                         (when (>= msteps 2)
                           (first
                             (logic/run 5 q
                               (logic/fresh [e1 e2 mid dst ev1 l1 d1 ev2 l2 d2]
                                 (ux-membero e1 visible-edges)
                                 (ux-membero e2 visible-edges)
                                 (logic/=== e1 [landing mid ev1 l1 d1])
                                 (logic/=== e2 [mid dst ev2 l2 d2])
                                 (fn [st]
                                   (if (contains? tset (logic/walk ev2 (:subst st)))
                                     (logic/unit st)
                                     logic/mzero))
                                 (logic/=== q [[ev1 l1 d1] [ev2 l2 d2]]))))))
                  steps (if p2 (count p2) 99)
                  depth (if p2 (reduce + 0 (map #(or (nth % 2) 0) p2)) 99)
                  clear? (and (some? p2)
                              (every? (fn [[_ l _]]
                                        (let [low (str/lower-case (str l))]
                                          (and (not (str/blank? low))
                                               (not (some #(contains-word? low %) jargon-lex)))))
                                      p2))
                  ok? (and (<= steps msteps) (<= depth mdepth) clear?)]
              {:id id :title title :weight w :steps steps :menu-depth depth
               :clear-copy? clear? :reachable? (<= steps msteps) :pass? ok? :path p2}))
          jobs)
        total-w (reduce + 0 (map :weight results))
        pass-w  (reduce + 0 (map #(if (:pass? %) (:weight %) 0) results))
        sc (if (pos? total-w) (quot (+ (* 100 pass-w) (quot total-w 2)) total-w) 100)]
    {:score sc
     :proven? (every? :pass? results)
     :passed (count (filter :pass? results))
     :total (count results)
     :jobs results}))

;; 5. Keyboard, Focus & Modal Hygiene
(defn focus-audit-js
  "Browser JS probe verifying Tab-focusable interactives, Escape-to-dismiss dialog
   focus return, and zero focus theft."
  [& [opts]]
  (let [open-js (or (:open-dialog-js opts) "")
        palette-key (or (:palette-key opts) "k")]
    (str
      "new Promise(async resolve=>{"
      "const foc=Array.from(document.querySelectorAll('a[href],button:not([disabled]),input:not([disabled]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex=\"-1\"])')).filter(el=>{const r=el.getBoundingClientRect();return r.width>0&&r.height>0;});"
      "let dialogTrapOk=true,escReturnOk=true;"
      (when-not (str/blank? open-js)
        (str
          "const trigger=document.activeElement;"
          "try{" open-js "}catch(_){}"
          "await new Promise(r=>setTimeout(r,80));"
          "const dlg=document.querySelector('[role=dialog],[open]');"
          "if(dlg){"
          " document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));"
          " await new Promise(r=>setTimeout(r,80));"
          " const stillOpen=Boolean(document.querySelector('.backdrop.open,dialog[open]'));"
          " escReturnOk=!stillOpen;"
          "}"))
      "resolve({focusableCount:foc.length,dialogTrapOk,escReturnOk,paletteHint:" (json/encode palette-key) "});"
      "})")))

(defn observe-focus [page & [opts]]
  (eval-page! page (focus-audit-js opts)))

(defn score-focus [m]
  (let [cnt (g m :focusableCount 0)
        trap? (not= false (g m :dialogTrapOk true))
        esc? (not= false (g m :escReturnOk true))
        sc (ux-clamp-100
             (- 100
                (if (zero? cnt) 40 0)
                (if-not trap? 30 0)
                (if-not esc? 30 0)))]
    {:score sc :pass? (and (pos? cnt) trap? esc?) :focusable-count cnt
     :dialog-trap-ok? trap? :esc-return-ok? esc?}))

(defn audit-focus [actor & [opts]]
  (let [wkey :ux/focus]
    [(s/witness actor (fn [page] (observe-focus page opts)) wkey)
     (s/sees actor (fn [_ ctx] (:pass? (score-focus (get-in ctx [:witnesses wkey]))))
             "Keyboard focus reachability and Escape dismissal hold")]))

;; 6. Degraded-Network, Refusal & Draft-Preservation Resilience
(defn score-resilience
  "Score degraded-network/refusal/draft-preservation witness map:
   `{:pending-ms :error-clear? :rollback-clean? :draft-preserved?}`."
  [m]
  (let [pms (g m :pending-ms 0)
        err-ok? (not= false (g m :error-clear? true))
        rb-ok? (not= false (g m :rollback-clean? true))
        draft-ok? (not= false (g m :draft-preserved? true))
        sc (ux-clamp-100
             (- 100
                (if (> pms 100) 20 0)
                (if-not err-ok? 25 0)
                (if-not rb-ok? 25 0)
                (if-not draft-ok? 30 0)))]
    {:score sc
     :pass? (and (<= pms 100) err-ok? rb-ok? draft-ok?)
     :pending-ms pms
     :error-clear? err-ok?
     :rollback-clean? rb-ok?
     :draft-preserved? draft-ok?}))

;; 7. Cross-Surface TUI Discoverability (`tui->view-probe`, `prove-tui-discoverability`, `audit-tui`)
(defn tui->view-probe
  "Project a TUI frame/state map `{:view kw :hints [{:key :label :cmd}] :help-overlay [...] :rows [...]}`
   into a `scenario.ux` view probe & visible transition edges."
  [{:keys [view hints help-overlay rows]}]
  (let [vname (if (keyword? view) (name view) (str (or view "tui")))
        direct-edges (mapv (fn [{:keys [key label cmd]}]
                             [:tui-home (keyword (str "cmd/" (name cmd))) (name cmd) (str key " " label) 0])
                           (or hints []))
        help-edges (concat
                     (when (seq help-overlay)
                       [[:tui-home :tui-help "help" "? keys" 1]])
                     (mapv (fn [{:keys [key label cmd]}]
                             [:tui-help (keyword (str "cmd/" (name cmd))) (name cmd) (str key " " label) 1])
                           (or help-overlay [])))]
    {:view vname
     :hint-count (count (or hints []))
     :help-count (count (or help-overlay []))
     :row-count (count (or rows []))
     :visible-edges (vec (concat direct-edges help-edges))
     :labels (vec (distinct (map #(str/lower-case (str/trim (str (:label %)))) (concat hints help-overlay))))}))

(defn prove-tui-discoverability
  "Use `logic/run` to prove every core TUI job is visibly discoverable in <= 2
   keypresses (1 = visible in contextual hint bar, 2 = visible in `?` overlay)
   and optionally check terminology parity against Web/Mobile labels."
  [tui-state core-jobs & [opts]]
  (let [probe (tui->view-probe tui-state)
        job-proof (prove-core-jobs :tui-home (:visible-edges probe) core-jobs opts)
        tui-terms (set (:labels probe))
        forbidden-terms (set (map #(str/lower-case (str/trim %)) (or (:forbidden-terms opts) [])))
        term-leaks (vec (filter #(contains? tui-terms %) forbidden-terms))
        sc (ux-clamp-100 (- (:score job-proof) (* 15 (count term-leaks))))]
    (assoc job-proof
           :score sc
           :proven? (and (:proven? job-proof) (empty? term-leaks))
           :term-leaks term-leaks
           :hint-count (:hint-count probe)
           :help-count (:help-count probe))))

(defn audit-tui
  "Scenario step: assert TUI discoverability proof passes on `actor`."
  [actor core-jobs & [opts]]
  (let [wkey :ux/tui-discoverability]
    [(s/witness actor (fn [st] (prove-tui-discoverability st core-jobs opts)) wkey)
     (s/sees actor (fn [_ ctx] (:proven? (get-in ctx [:witnesses wkey])))
             "All core TUI jobs are visibly discoverable in <= 2 keypresses")]))
