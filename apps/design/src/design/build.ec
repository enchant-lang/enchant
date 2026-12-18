(ns design.build
  (:require [ui.render       :as ui-app]
            [ui.style        :as look]
            [ui.style.systems :as systems]
            [design          :as engine]
            [design.client   :as client]))

;; ============================================================================
;; Static Compiler for Enchant Design (Browser WASM + Sign in with ChatGPT)
;;
;; Emits `apps/design/dist/`:
;;   - `index.html`            (0 ms SSR + WASM boot)
;;   - `design.css`            (shell + OKLCH canvas styles)
;;   - `enchant-browser.wasm`  (Enchant VM in WebAssembly)
;;   - `wasm_abi.js`           (6-syscall DOM/Storage bridge)
;;   - `app.ec`                (bundled OKLCH color + design + client)
;;   - `bridge.js`             (seamless Sign in with ChatGPT + /v1/responses SSE)
;;   - `design.html`           (100% self-contained single HTML file)
;; ============================================================================

(def ^:private DESIGN-STYLE-RULES
  "Checked `ui.style/css-for` rules for Enchant Design Studio shell & scoped canvas."
  {".ds-shell" {:flow :stack :h :viewport :overflow :hidden :position :relative}
   ".ds-topbar" {:flow :grid :cols "1fr auto 1fr" :align :center :gap :related :h 13 :pad [0 4]
                 :surface "var(--ds-panel)" :line-b {:w 1 :color "var(--ds-border)"} :shrink 0}
   ".ds-brand-wrap" {:flow :row :align :center :gap 2.5 :min-w 0}
   ".ds-logo-dot" {:w 2.25 :h 2.25 :radius 3 :surface "var(--ds-accent)" :shrink 0}
   ".ds-brand" {:font-weight 600 :letter-spacing "-0.01em" :white-space :nowrap :css "font-size:14px;line-height:1"}
   ".ds-ghost-btn" {:appearance :none :surface :none :line {:w 1 :color "transparent"} :ink "var(--ds-muted)"
                    :radius 7 :pad [1.25 2.25] :font-weight 500 :cursor :pointer :white-space :nowrap :css "font-size:12.5px;line-height:1.2"}
   ".ds-mode-seg" {:flow :inline :align :center :surface "var(--ds-sunken)" :line {:w 1 :color "var(--ds-border)"}
                   :radius 10 :pad 0.75 :gap 0.5}
   ".ds-mode-btn" {:appearance :none :surface :none :line :none :ink "var(--ds-muted)"
                   :pad [1.25 3.5] :radius 7 :font-weight 600 :cursor :pointer :motion ["all"] :css "font-size:12.5px;line-height:1.2"}
   ".ds-top-controls" {:flow :row :align :center :justify :end :gap :tight}
   ".ds-select,.ds-input,.ds-textarea" {:surface "var(--ds-sunken)" :ink "var(--ds-text)" :line {:w 1 :color "var(--ds-border-hi)"}
                                        :radius 10 :pad [2 2.75] :ring false :css "font:13px/1.45 var(--ds-font)"}
   ".ds-select" {:pad [1.5 2.5] :radius 8 :css "font-size:12.5px"}
   ".ds-chatgpt-btn" {:flow :inline :align :center :gap 1.75 :pad [1.75 3.5] :radius :pill :line :none
                      :surface "#ffffff" :ink "#0d0e12" :font-weight 600 :cursor :pointer :motion ["all"] :css "font-size:12.5px;line-height:1"}
   ".ds-account-pill" {:flow :inline :align :center :gap 1.75 :pad [1.5 2.75] :radius :pill
                       :line {:w 1 :color "var(--ds-border-hi)"} :surface "var(--ds-sunken)" :ink "var(--ds-text)"
                       :font-weight 500 :cursor :pointer :motion ["all"] :css "font-size:12.5px;line-height:1"}
   ".ds-dot-live" {:w 1.75 :h 1.75 :radius :pill :surface "var(--ds-ok)"}
   ".ds-modal-backdrop" {:position :fixed :inset 0 :z 60 :surface "rgba(6,7,10,.72)" :material :frosted-glass
                         :flow :row :align :center :justify :center :pad 5}
   ".ds-modal" {:position :relative :w :full :max-w 100 :surface "var(--ds-elev)" :line {:w 1 :color "var(--ds-border-hi)"}
                :radius 18 :pad [7 6.5 6] :css "box-shadow:0 28px 80px rgba(0,0,0,.6)"}
   ".ds-modal-close" {:position :absolute :top 14 :right 14 :w 7 :h 7 :radius :pill :line :none
                      :surface :none :ink "var(--ds-muted)" :cursor :pointer
                      :flow :row :align :center :justify :center :css "font-size:18px;line-height:1"}
   ".ds-modal-body" {:flow :stack :align :center :text-align :center :gap :related}
   ".ds-modal-title" {:margin 0 :font-weight 700 :letter-spacing "-0.02em" :css "font-size:19px;line-height:1.25"}
   ".ds-modal-sub" {:margin 0 :ink "var(--ds-muted)" :max-w 80 :css "font-size:13.5px;line-height:1.5"}
   ".ds-chatgpt-cta" {:w :full :flow :inline :align :center :justify :center :gap 2 :pad [2.75 4]
                      :radius 11 :line :none :surface "#ffffff" :ink "#0c0d10" :font-weight 600
                      :cursor :pointer :margin [1 0 0] :css "font-size:14px;line-height:1.2"}
   ".ds-trust-line" {:ink "var(--ds-muted)" :css "font-size:12px;line-height:1.4"}
   ".ds-setup-field" {:w :full :text-align :left :flow :stack :gap 1.25}
   ".ds-modal-input" {:w :full :pad [2.25 3] :radius 10 :line {:w 1 :color "var(--ds-border-hi)"}
                      :surface "var(--ds-sunken)" :ink "var(--ds-text)" :ring false :css "font:13px/1.3 var(--ds-font)"}
   ".ds-modal-err" {:w :full :pad [2.25 2.75] :radius 10 :surface "rgba(248,113,113,.12)"
                    :line {:w 1 :color "rgba(248,113,113,.35)"} :ink "#fecaca" :text-align :left :css "font-size:12.5px;line-height:1.4"}
   ".ds-modal-footer" {:flow :row :align :center :justify :center :gap 4 :pad [1 0 0]}
   ".ds-link-muted" {:appearance :none :surface :none :line :none :ink "var(--ds-muted)"
                     :font-weight 500 :cursor :pointer :pad [0.5 1] :css "font-size:12.5px;line-height:1.2"}
   ".ds-link-danger" {:appearance :none :surface :none :line :none :ink "#fca5a5"
                      :font-weight 500 :cursor :pointer :pad [0.5 1] :css "font-size:12.5px;line-height:1.2"}
   ".ds-key-box" {:w :full :flow :row :gap 2 :pad [1 0 0]}
   ".ds-key-box .ds-modal-input" {:grow 1}
   ".ds-account-box" {:w :full :surface "var(--ds-sunken)" :line {:w 1 :color "var(--ds-border)"} :radius 12
                      :pad [2.5 3.5] :flow :stack :gap 2}
   ".ds-account-row" {:flow :row :align :center :justify :between :css "font-size:13px"}
   ".ds-account-k" {:ink "var(--ds-muted)"}
   ".ds-account-v" {:font-weight 600 :ink "var(--ds-text)"}
   ".ds-modal-actions" {:w :full :flow :stack :gap 2 :margin [1 0 0]}
   ".ds-pop-wrap" {:position :relative}
   ".ds-popover" {:position :absolute :top "calc(100% + 6px)" :z 45 :min-w 52.5 :surface "var(--ds-elev)"
                  :line {:w 1 :color "var(--ds-border-hi)"} :radius 12 :pad 2.5
                  :flow :stack :gap 2 :css "box-shadow:0 18px 44px rgba(0,0,0,.55)"}
   ".ds-pop-right" {:right 0}
   ".ds-pop-history" {:top 56 :left 16 :min-w 65}
   ".ds-pop-grid" {:flow :grid :cols "1fr 1fr" :gap 1.5}
   ".ds-pop-chip" {:appearance :none :line {:w 1 :color "var(--ds-border)"} :surface "var(--ds-sunken)" :ink "var(--ds-text)"
                   :radius 8 :pad [1.75 2.25] :font-weight 500 :cursor :pointer :text-align :left :css "font-size:12.5px;line-height:1.2"}
   ".ds-pop-row" {:pad [1.5 0 0] :line-t {:w 1 :color "var(--ds-border)"}}
   ".ds-pop-list" {:flow :stack :gap 1 :max-h 60 :overflow-y :auto}
   ".ds-pop-item" {:appearance :none :w :full :flow :row :align :center :justify :between :gap 2
                   :line {:w 1 :color "transparent"} :surface :none :ink "var(--ds-text)"
                   :radius 8 :pad [1.75 2.25] :font-weight 500 :cursor :pointer :text-align :left :css "font-size:12.5px;line-height:1.2"}
   ".ds-hist-dot" {:w 1.75 :h 1.75 :radius :pill :shrink 0}
   ".ds-toast" {:flow :row :align :center :justify :between :gap 2.5 :pad [2 4] :surface "rgba(34,197,94,.12)"
                :line-b {:w 1 :color "rgba(34,197,94,.26)"} :ink "#bbf7d0" :font-weight 500 :shrink 0 :css "font-size:13px;line-height:1.3"}
   ".ds-toast-x" {:appearance :none :surface :none :line :none :ink "inherit" :cursor :pointer :css "font-size:16px;line-height:1"}
   ".ds-workspace" {:flow :grid :cols "380px minmax(0,1fr)" :grow 1 :min-h 0}
   ".ds-pane" {:flow :stack :min-h 0 :overflow :hidden}
   ".ds-left" {:surface "var(--ds-panel)" :line-r {:w 1 :color "var(--ds-border)"}}
   ".ds-right" {:surface "#08090c"}
   ".ds-panel-body" {:flow :stack :grow 1 :min-h 0 :pad 4 :gap :related :overflow :hidden}
   ".ds-scroll-col" {:overflow-y :auto :pad [0 3 0 0]}
   ".ds-panel-head" {:flow :stack :gap 1}
   ".ds-panel-h" {:margin 0 :font-weight 700 :letter-spacing "-0.02em" :css "font-size:17px;line-height:1.25"}
   ".ds-section-h" {:font-weight 600 :ink "var(--ds-text)" :css "font-size:13px;line-height:1.2"}
   ".ds-muted-sm" {:ink "var(--ds-muted)" :css "font-size:12.5px;line-height:1.4"}
   ".ds-row" {:flow :wrap :align :center :gap 1.5}
   ".ds-between" {:flow :wrap :align :center :justify :between :gap 2}
   ".ds-welcome" {:grow 1 :flow :stack :justify :center :gap 3.5 :pad [2 0.5]}
   ".ds-welcome-h" {:margin 0 :font-weight 700 :letter-spacing "-0.025em" :ink "var(--ds-text)" :css "font-size:22px;line-height:1.2"}
   ".ds-welcome-p" {:margin 0 :ink "var(--ds-muted)" :css "font-size:13.5px;line-height:1.55"}
   ".ds-example-group" {:flow :stack :gap 2 :margin [1.5 0 0]}
   ".ds-example-grid" {:flow :grid :cols "1fr 1fr" :gap 2}
   ".ds-example-chip" {:appearance :none :line {:w 1 :color "var(--ds-border-hi)"} :surface "var(--ds-sunken)" :ink "var(--ds-text)"
                       :radius 10 :pad [2.5 3] :font-weight 500 :cursor :pointer :text-align :left :motion ["all"] :css "font-size:13px;line-height:1.25"}
   ".ds-feed" {:grow 1 :min-h 0 :overflow-y :auto :flow :stack :gap 2.5 :pad [0 1 0 0]}
   ".ds-msg" {:pad [2.75 3.25] :radius 12 :line {:w 1 :color "var(--ds-border)"} :surface "var(--ds-sunken)"}
   ".ds-msg-user" {:line {:w 1 :color "rgba(245,158,11,.32)"} :surface "rgba(245,158,11,.08)"}
   ".ds-msg-busy" {:line {:w 1 :color "rgba(56,189,248,.35)"} :surface "rgba(56,189,248,.06)"}
   ".ds-msg-txt" {:css "font-size:13.5px;line-height:1.5"}
   ".ds-stream-pre" {:margin [2 0 0] :font-family "var(--ds-mono)" :white-space :pre-wrap :overflow-wrap :break-word
                     :max-h 35 :overflow :auto :ink "#bae6fd" :css "font-size:11.5px;line-height:1.4"}
   ".ds-compare-tray" {:flow :stack :gap 2.25 :pad 3 :radius 12 :surface "var(--ds-sunken)" :line {:w 1 :color "var(--ds-border-hi)"}}
   ".ds-option-list" {:flow :stack :gap 2}
   ".ds-option-card" {:pad [2.5 2.75] :radius 10 :surface "var(--ds-panel)" :line {:w 1 :color "var(--ds-border)"}
                      :flow :stack :gap 1.75}
   ".ds-option-name" {:font-weight 600 :css "font-size:13px;line-height:1.2"}
   ".ds-option-meta" {:font-weight 500 :ink "var(--ds-muted)" :css "font-size:12px;line-height:1.2"}
   ".ds-option-actions" {:flow :wrap :gap 1.5}
   ".ds-steer-row" {:flow :row :gap 1.5 :align :center}
   ".ds-steer-in" {:grow 1 :min-w 0 :pad [1.5 2.25] :css "font-size:12.5px"}
   ".ds-composer" {:flow :stack :gap 2.25 :shrink 0 :pad [2.5 0 0] :line-t {:w 1 :color "var(--ds-border)"}}
   ".ds-sel-chip" {:flow :row :align :center :justify :between :pad [1.5 2.5] :radius 8
                   :surface "rgba(56,189,248,.11)" :line {:w 1 :color "rgba(56,189,248,.32)"} :ink "#bae6fd" :css "font-size:12.5px"}
   ".ds-textarea" {:w :full :resize :none}
   ".ds-composer-bar" {:flow :row :align :center :justify :between :gap 2}
   ".ds-inline-signin" {:appearance :none :surface :none :line :none :pad 0 :ink "var(--ds-muted)"
                        :font-weight 500 :cursor :pointer :text-align :left :css "font-size:12px;line-height:1.3"}
   ".ds-btn" {:appearance :none :line {:w 1 :color "var(--ds-border-hi)"} :surface "var(--ds-sunken)" :ink "var(--ds-text)"
              :radius 8 :pad [1.5 3] :font-weight 500 :cursor :pointer :white-space :nowrap :motion ["all"] :css "font-size:12.5px;line-height:1.2"}
   ".ds-btn-primary" {:surface "var(--ds-accent)" :ink "var(--ds-accent-fg)" :line {:w 1 :color "var(--ds-accent)"} :font-weight 600}
   ".ds-btn-soft-accent" {:surface "rgba(245,158,11,.14)" :line {:w 1 :color "rgba(245,158,11,.42)"} :ink "#fde68a" :font-weight 600}
   ".ds-btn-blue" {:surface "rgba(56,189,248,.16)" :line {:w 1 :color "rgba(56,189,248,.5)"} :ink "#bae6fd"}
   ".ds-btn-danger" {:surface "rgba(248,113,113,.16)" :line {:w 1 :color "rgba(248,113,113,.45)"} :ink "#fecaca"}
   ".ds-alert-err" {:pad [2.25 2.75] :radius 9 :surface "rgba(248,113,113,.12)"
                    :line {:w 1 :color "rgba(248,113,113,.35)"} :ink "#fecaca" :css "font-size:12.5px;line-height:1.4"}
   ".ds-card" {:surface "var(--ds-sunken)" :line {:w 1 :color "var(--ds-border)"} :radius 12 :pad 3 :flow :stack :gap 2.25}
   ".ds-card-ok" {:line {:w 1 :color "rgba(34,197,94,.32)"}}
   ".ds-card-err" {:line {:w 1 :color "rgba(248,113,113,.42)"}}
   ".ds-claim-list" {:flow :stack :gap 1.25}
   ".ds-claim-row" {:flow :row :align :center :gap 2 :w :full :text-align :left :pad [1.75 2.25] :radius 8
                    :line {:w 1 :color "var(--ds-border)"} :surface "var(--ds-panel)" :ink "var(--ds-text)"
                    :cursor :pointer :css "font-size:12.5px;line-height:1.35"}
   ".ds-claim-msg" {:grow 1 :min-w 0}
   ".ds-dot-ok" {:w 2 :h 2 :radius :pill :surface "var(--ds-ok)" :shrink 0}
   ".ds-dot-err" {:w 2 :h 2 :radius :pill :surface "var(--ds-err)" :shrink 0}
   ".ds-step-strip" {:flow :stack :gap 1 :max-h 50 :overflow-y :auto}
   ".ds-step-chip" {:flow :row :align :center :gap 2.25 :text-align :left :pad [1.75 2.25] :radius 8
                    :line {:w 1 :color "var(--ds-border)"} :surface "var(--ds-panel)" :ink "var(--ds-text)"
                    :cursor :pointer :css "font-size:12.5px;line-height:1.25"}
   ".ds-step-num" {:font-weight 600 :font-family "var(--ds-mono)" :ink "var(--ds-muted)" :min-w 4 :css "font-size:11.5px;line-height:1"}
   ".ds-step-txt" {:truncate true}
   ".ds-code-editor" {:grow 1 :min-h 0 :w :full :resize :none :surface "var(--ds-sunken)" :ink "#e5e7eb"
                      :line {:w 1 :color "var(--ds-border-hi)"} :radius 10 :pad 3
                      :font-family "var(--ds-mono)" :ring false :css "font-size:12.5px;line-height:1.5;tab-size:2"}
   ".ds-splice-card" {:surface "rgba(56,189,248,.07)" :line {:w 1 :color "rgba(56,189,248,.28)"} :radius 10
                      :pad 2.5 :flow :stack :gap 1.75 :shrink 0}
   ".ds-splice-editor" {:w :full :resize :vertical :surface "var(--ds-sunken)" :ink "#bae6fd"
                        :line {:w 1 :color "var(--ds-border-hi)"} :radius 8 :pad 2
                        :font-family "var(--ds-mono)" :ring false :css "font-size:12px;line-height:1.4"}
   ".ds-state-drawer" {:flow :stack :gap 1.75 :shrink 0}
   ".ds-inspect-pre" {:margin 0 :pad 2.5 :radius 9 :surface "var(--ds-sunken)" :line {:w 1 :color "var(--ds-border)"}
                      :font-family "var(--ds-mono)" :white-space :pre-wrap :overflow-wrap :break-word
                      :max-h 42.5 :overflow :auto :ink "#cbd5e1" :css "font-size:12px;line-height:1.45"}
   ".ds-canvas-bar" {:flow :row :align :center :justify :between :gap 2.5 :h 11.5 :pad [0 4.5]
                     :surface :none :line-b {:w 1 :color "var(--ds-border)"} :shrink 0}
   ".ds-side-bar" {:flow :row :align :center :justify :between :gap 2.5 :pad [2 4.5]
                   :surface "rgba(139,92,246,.14)" :line-b {:w 1 :color "rgba(167,139,250,.35)"} :shrink 0}
   ".ds-side-title" {:font-weight 600 :ink "#ede9fe" :css "font-size:13px;line-height:1.2"}
   ".ds-sel-bar" {:flow :row :align :center :justify :between :gap 2.5 :pad [2 4.5]
                  :surface "rgba(56,189,248,.1)" :line-b {:w 1 :color "rgba(56,189,248,.3)"} :shrink 0}
   ".ds-sel-label" {:font-weight 600 :ink "#bae6fd" :css "font-size:13px;line-height:1.2"}
   ".ds-replay-bar" {:flow :row :align :center :justify :between :gap 2.5 :pad [2 4.5]
                     :surface "rgba(245,158,11,.13)" :line-b {:w 1 :color "rgba(245,158,11,.38)"}
                     :ink "#fde68a" :font-weight 600 :shrink 0 :css "font-size:13px;line-height:1.2"}
   ".ds-stage-wrap" {:grow 1 :min-h 0 :overflow :auto :pad 7 :flow :row :justify :center :align :start :surface "#08090c"}
   ".design-canvas" {:w :full :max-w 230 :min-h 115 :radius 16 :pad 6 :surface "var(--s-base,#141418)"
                     :ink "var(--i-text,#f5f5f7)" :line {:w 1 :color "var(--l-normal,rgba(255,255,255,.12))"}
                     :motion {:props ["max-width" "background-color" "color"] :speed :slow}
                     :css "box-shadow:0 24px 64px rgba(0,0,0,.45)"}
   ".design-canvas .app-root" {:flow :stack :gap 4}
   ".design-canvas .app-head" {:flow :wrap :align :start :justify :between :gap 3}
   ".design-canvas .app-title" {:font-weight 800 :letter-spacing "-0.02em" :ink :text :css "font-size:22px"}
   ".design-canvas .app-sub" {:ink :text-2 :margin [0.5 0 0] :css "font-size:13px"}
   ".design-canvas .app-kpis" {:flow :grid :cols "repeat(3,minmax(0,1fr))" :gap 2.5}
   ".design-canvas .app-kpi" {:surface :raised :line {:w 1 :color :subtle} :radius 12 :pad [3 3.5]}
   ".design-canvas .app-kpi-lbl" {:font-weight 600 :letter-spacing "0.04em" :text-transform :uppercase :ink :text-3 :css "font-size:11px"}
   ".design-canvas .app-kpi-val" {:font-weight 800 :letter-spacing "-0.02em" :margin [1 0 0] :ink :text :css "font-size:24px"}
   ".design-canvas .app-grid-2" {:flow :grid :cols "repeat(2,minmax(0,1fr))" :gap 3}
   ".design-canvas .app-grid-3" {:flow :grid :cols "repeat(3,minmax(0,1fr))" :gap 3}
   ".design-canvas .app-card" {:surface :raised :line {:w 1 :color :subtle} :radius 12 :pad [3.5 4] :flow :stack :gap 2.5}
   ".design-canvas .app-card-title" {:font-weight 700 :ink :text :css "font-size:13.5px"}
   ".design-canvas .app-row" {:flow :wrap :align :center :gap 2}
   ".design-canvas .app-between" {:flow :wrap :align :center :justify :between :gap 2}
   ".design-canvas .app-stack" {:flow :stack :gap 2}
   ".design-canvas .app-btn" {:appearance :none :radius 8 :pad [1.75 3] :font-weight 600
                              :cursor :pointer :line {:w 1 :color :normal} :surface :sunken
                              :ink :text :motion ["all"] :css "font-size:12.5px;line-height:1.2"}
   ".design-canvas .app-btn-solid" {:surface "var(--p-accent-solid-bg)" :ink "var(--p-accent-solid-fg)" :line {:w 1 :color "var(--p-accent-solid-bg)"}}
   ".design-canvas .app-btn-soft" {:surface "var(--p-accent-soft-bg)" :ink "var(--p-accent-soft-fg)" :line {:w 1 :color "transparent"}}
   ".design-canvas .app-btn-danger" {:surface "var(--p-danger-soft-bg)" :ink "var(--p-danger-soft-fg)" :line {:w 1 :color "transparent"}}
   ".design-canvas .app-pill" {:appearance :none :radius :pill :pad [1 2.5] :font-weight 600
                               :cursor :pointer :line {:w 1 :color :subtle} :surface :sunken :ink :text-2 :css "font-size:11.5px;line-height:1.2"}
   ".design-canvas .app-pill-active" {:surface "var(--p-accent-solid-bg)" :ink "var(--p-accent-solid-fg)" :line {:w 1 :color "var(--p-accent-solid-bg)"}}
   ".design-canvas .app-badge" {:flow :inline :align :center :pad [0.75 2] :radius :pill :font-weight 600
                                :font-family "var(--ds-mono)" :surface :sunken :ink :text-2 :line {:w 1 :color :subtle} :css "font-size:11px;line-height:1.2"}
   ".design-canvas .app-badge-ok" {:surface "var(--p-success-soft-bg)" :ink "var(--p-success-soft-fg)" :line {:w 1 :color "transparent"}}
   ".design-canvas .app-badge-warn" {:surface "var(--p-warning-soft-bg)" :ink "var(--p-warning-soft-fg)" :line {:w 1 :color "transparent"}}
   ".design-canvas .app-badge-err" {:surface "var(--p-danger-soft-bg)" :ink "var(--p-danger-soft-fg)" :line {:w 1 :color "transparent"}}
   ".design-canvas .app-input" {:grow 1 :min-w 30 :pad [1.75 2.5] :radius 8 :line {:w 1 :color :normal}
                                :surface "var(--s-field,var(--s-sunken))" :ink :text :ring false :css "font:13px/1.3 var(--ds-font)"}
   ".design-canvas .app-bar" {:h 2.25 :radius :pill :surface :sunken :overflow :hidden :line {:w 1 :color :subtle}}
   ".design-canvas .app-bar-fill" {:h :full :radius :pill :surface "var(--p-accent-solid-bg)" :motion {:props ["width"] :speed :slow}}
   ".design-canvas .app-list-item" {:flow :row :align :center :justify :between :gap 2.5 :pad [2.25 2.75] :radius 9
                                    :surface :sunken :line {:w 1 :color :subtle}}
   ".design-canvas .app-muted" {:ink :text-3 :css "font-size:12px"}
   ".design-canvas .app-mono" {:font-family "var(--ds-mono)"}
   ".design-canvas .app-pad" {:appearance :none :h 9 :radius 8 :line {:w 1 :color :normal}
                              :surface :sunken :ink :text-3 :font-weight 700 :font-family "var(--ds-mono)" :cursor :pointer :css "font-size:11px;line-height:1"}})

(def ^:private DESIGN-CSS
  "Minimal raw CSS: :root tokens, pseudo-states, inspection outline, and responsive breakpoint."
  "*,*::before,*::after{box-sizing:border-box}
:root{--ds-bg:#0b0c0f;--ds-panel:#12141a;--ds-sunken:#0e1015;--ds-elev:#181b23;--ds-border:rgba(255,255,255,.08);--ds-border-hi:rgba(255,255,255,.15);--ds-text:#f3f4f6;--ds-muted:#9ca3af;--ds-accent:#f59e0b;--ds-accent-fg:#111216;--ds-ok:#22c55e;--ds-err:#f87171;--ds-blue:#38bdf8;--ds-violet:#a78bfa;--ds-font:Inter,ui-sans-serif,system-ui,-apple-system,sans-serif;--ds-mono:ui-monospace,'JetBrains Mono','Fira Code',monospace}
html,body{margin:0;height:100%;background:var(--ds-bg);color:var(--ds-text);font:14px/1.5 var(--ds-font);-webkit-font-smoothing:antialiased}
.ds-ghost-btn:hover,.ds-ghost-btn.is-open{background:rgba(255,255,255,.06);color:var(--ds-text);border-color:var(--ds-border)}
.ds-mode-btn:hover{color:var(--ds-text)}
.ds-mode-btn.is-active{background:var(--ds-elev);color:var(--ds-text);box-shadow:0 1px 2px rgba(0,0,0,.35)}
.ds-select:focus,.ds-input:focus,.ds-textarea:focus,.ds-code-editor:focus{border-color:var(--ds-accent)}
.ds-chatgpt-btn:hover,.ds-chatgpt-cta:hover{background:#f3f4f6}
.ds-account-pill:hover{border-color:rgba(255,255,255,.3)}
.ds-modal-close:hover{background:rgba(255,255,255,.08);color:var(--ds-text)}
.ds-modal-input:focus{border-color:#ffffff}
.ds-link-muted:hover,.ds-link-danger:hover,.ds-inline-signin:hover{text-decoration:underline}
.ds-inline-signin:hover{color:var(--ds-text)}
.ds-pop-chip.is-cur,.ds-step-chip.is-cur{border-color:var(--ds-accent);background:rgba(245,158,11,.12)}
.ds-pop-item:hover{background:rgba(255,255,255,.06)}
.ds-pop-item.is-cur{background:rgba(245,158,11,.12);border-color:rgba(245,158,11,.4)}
.ds-example-chip:hover{border-color:var(--ds-accent);background:rgba(245,158,11,.08)}
.ds-option-card.is-running,.ds-option-card.is-verifying{border-color:rgba(56,189,248,.45)}
.ds-option-card.is-done{border-color:rgba(34,197,94,.28)}
.ds-option-meta.is-ok{color:#86efac}
.ds-btn:hover,.ds-btn.is-open{border-color:rgba(255,255,255,.32);background:var(--ds-elev)}
.ds-btn-primary:hover{filter:brightness(1.07);background:var(--ds-accent)}
.ds-claim-row:hover{border-color:var(--ds-border-hi)}
.ds-claim-row.is-refuted{border-color:rgba(248,113,113,.45);background:rgba(248,113,113,.08)}
/* ── Design Loops (Calm 2x2 Picker + Before/After Review Card) ── */
.ds-loop-grid{display:grid;grid-template-columns:1fr 1fr;gap:7px}
.ds-loop-tile{appearance:none;display:flex;flex-direction:column;align-items:flex-start;gap:2px;min-height:52px;padding:9px 10px;border-radius:9px;border:1px solid var(--ds-border-hi);background:var(--ds-panel);color:var(--ds-text);cursor:pointer;text-align:left;transition:.12s ease}
.ds-loop-tile:hover{border-color:var(--ds-accent);background:rgba(245,158,11,.09)}
.ds-loop-name{font:600 12.5px/1.2 var(--ds-font);color:var(--ds-text)}
.ds-loop-desc{font:400 11.5px/1.3 var(--ds-font);color:#b6beca}
.ds-loop-in{width:100%;padding:7px 10px;font-size:12.5px}
.ds-loop-busy{border-color:rgba(56,189,248,.45);background:rgba(56,189,248,.07)}
.ds-loop-delta{font:700 12px/1 var(--ds-mono);color:var(--ds-muted)}
.ds-loop-delta.is-up{color:#86efac}
.ds-axis-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:6px}
.ds-axis-cell{display:flex;flex-direction:column;gap:2px;padding:7px 8px;border-radius:8px;background:var(--ds-panel);border:1px solid var(--ds-border)}
.ds-axis-k{font:500 11px/1.1 var(--ds-font);color:#b6beca}
.ds-axis-v{font:700 14px/1.1 var(--ds-mono);color:var(--ds-text)}
.ds-turn-list{display:flex;flex-direction:column;gap:4px}
.ds-turn-row{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:6px 8px;border-radius:7px;background:var(--ds-panel);border:1px solid var(--ds-border);font:12px/1.3 var(--ds-font)}
.ds-dial-box{display:flex;flex-direction:column;gap:6px;padding:8px 9px;border-radius:9px;background:var(--ds-panel);border:1px solid var(--ds-border)}
.ds-dial-row{display:flex;align-items:center;justify-content:space-between;gap:8px}
.ds-dial-seg{display:inline-flex;gap:3px;padding:2px;border-radius:7px;background:var(--ds-sunken);border:1px solid var(--ds-border)}
.ds-dial-btn{appearance:none;border:none;background:transparent;color:var(--ds-muted);font:500 11.5px/1 var(--ds-font);padding:5px 8px;border-radius:5px;cursor:pointer}
.ds-dial-btn.is-on{background:rgba(245,158,11,.18);color:#fde68a;font-weight:600}
.ds-guard-strip{display:flex;flex-wrap:wrap;align-items:center;gap:6px;padding:6px 8px;border-radius:7px;background:rgba(34,197,94,.08);border:1px solid rgba(34,197,94,.22);font:11.5px/1.2 var(--ds-font);color:#bbf7d0}
.ds-finding-row{display:flex;align-items:flex-start;gap:7px;padding:6px 8px;border-radius:7px;background:var(--ds-panel);border:1px solid var(--ds-border);font:12px/1.35 var(--ds-font)}
.ds-finding-row.is-tradeoff{border-color:rgba(245,158,11,.35);background:rgba(245,158,11,.06)}
.ds-lens-tag{flex-shrink:0;font:600 10.5px/1.1 var(--ds-font);padding:3px 6px;border-radius:5px;background:rgba(56,189,248,.14);color:#bae6fd}
.ds-code-editor{tab-size:2}
.design-canvas.ds-vp-tablet{max-width:680px}
.design-canvas.ds-vp-mobile{max-width:390px}
.design-canvas.is-inspecting [data-design-path]{cursor:crosshair}
.design-canvas.is-inspecting [data-design-path]:hover{outline:2px dashed rgba(56,189,248,.85);outline-offset:2px}
.design-canvas .ds-selected-node{outline:2px solid #38bdf8!important;outline-offset:3px;box-shadow:0 0 0 4px rgba(56,189,248,.16)}
.design-canvas .app-btn:hover{transform:translateY(-1px)}
.design-canvas .app-input:focus{border-color:var(--p-accent-solid-bg)}
.design-canvas .app-pad-on{background:var(--p-accent-solid-bg);color:var(--p-accent-solid-fg);border-color:var(--p-accent-solid-bg);box-shadow:0 0 14px color-mix(in oklch,var(--p-accent-solid-bg) 45%,transparent)}

@media(max-width:960px){
  .ds-topbar{grid-template-columns:auto 1fr auto;height:auto;min-height:48px;padding:6px 10px;gap:8px;overflow-x:auto}
  .ds-workspace{grid-template-columns:1fr;overflow:auto}
  .ds-canvas-bar{height:auto;padding:8px 12px;flex-wrap:wrap}
  .ds-stage-wrap{padding:14px}
  .design-canvas .app-grid-3,.design-canvas .app-grid-2,.design-canvas .app-kpis{grid-template-columns:1fr}
}
@media(max-width:640px){
  .ds-brand{display:none}
}
")

(def ^:private BRIDGE-JS
  "
(function () {
  'use strict';

  const AUTH_ENDPOINT  = 'https://auth.openai.com/api/accounts/authorize';
  const TOKEN_ENDPOINT = 'https://auth.openai.com/api/accounts/oauth/token';
  const RESPONSES_URL  = 'https://api.openai.com/v1/responses';
  const MODELS_URL     = 'https://api.openai.com/v1/models';
  const RESOURCE_URI   = 'https://api.openai.com/v1';
  const PLAN_SCOPES    = 'openid profile email offline_access resource.invoke chatgpt.tokens.use.direct';

  const KEY_OAUTH      = 'enchant_design_oauth_v1';
  const KEY_PENDING    = 'enchant_design_pending_v1';
  const KEY_TOKEN      = 'enchant_design_token_v1';
  const KEY_CLIENT_ID  = 'enchant_design_client_id_v1';
  const KEY_HOST_ID    = 'enchant_design_host_id_v1';
  const KEY_MODELS     = 'enchant_design_models_v1';
  const KEY_MODEL_SEL  = 'enchant_design_selected_model_v1';
  const KEY_ORIGIN     = 'enchant_design_return_origin_v1';
  const DYNAMIC_CLIENT = 'dynamic_agent_client';

  function isLoopbackHost() {
    return location.hostname === '127.0.0.1' || location.hostname === 'localhost' || location.hostname === '[::1]';
  }

  function getOrCreateHostId() {
    let hid = localStorage.getItem(KEY_HOST_ID);
    if (!hid) {
      hid = 'urn:uuid:' + (crypto.randomUUID ? crypto.randomUUID() : randomString(16));
      localStorage.setItem(KEY_HOST_ID, hid);
    }
    return hid;
  }

  let serverAvailable = false;
  let serverConnected = false;
  let serverLabel = null;
  let serverClientId = null;
  let lastReqId = null;
  let lastAuthCmdId = null;
  let lastExportCmdId = null;
  let lastModelsCmdId = null;
  let lastAgentCmdId = null;
  let lastLoopCmdId = null;
  let lastCraftCmdId = null;
  let pollTimer = null;
  let agentPollTimer = null;
  const agentCache = new Map();
  let dispatchFn = null;

  function isTextModelId(id) {
    const s = String(id || '').toLowerCase();
    return s && !/(embedding|whisper|tts|transcribe|moderation|dall-e|gpt-image|sora|realtime|audio|babbage|davinci)/.test(s);
  }

  function modelRank(id) {
    const s = String(id || '').toLowerCase();
    if (s.startsWith('gpt-6.3')) return 0;
    if (s.startsWith('gpt-6.2')) return 1;
    if (s.startsWith('gpt-6.1')) return 2;
    if (s.startsWith('gpt-6')) return 3;
    if (s.startsWith('gpt-5')) return 4;
    if (s.startsWith('o4')) return 5;
    if (s.startsWith('o3')) return 6;
    if (s.startsWith('gpt-4')) return 7;
    return 8;
  }

  function pushModels(items) {
    if (!dispatchFn || !Array.isArray(items) || items.length === 0) return;
    const savedSel = localStorage.getItem(KEY_MODEL_SEL) || '';
    const encoded = items.map(it => {
      if (typeof it === 'string') return it + '\\x1e' + it;
      return (it.id || '') + '\\x1e' + (it.label || it.id || '');
    }).filter(Boolean);
    dispatchFn('models-loaded', [savedSel, ...encoded].join('\\x1f'));
  }

  function loadCachedModels() {
    try {
      const cached = JSON.parse(localStorage.getItem(KEY_MODELS) || 'null');
      if (Array.isArray(cached) && cached.length > 0) pushModels(cached);
    } catch (_) {}
  }

  async function refreshModels(forceToast) {
    try {
      let items = null;
      if (serverAvailable && serverConnected) {
        const r = await fetch('/api/models', { headers: { Accept: 'application/json' } });
        if (r.ok) {
          const j = await r.json();
          if (Array.isArray(j.models) && j.models.length > 0) items = j.models;
        }
      } else {
        const tok = await getFreshBrowserToken();
        if (tok) {
          const r = await fetch(MODELS_URL, {
            headers: { 'Authorization': 'Bearer ' + tok.token, 'Accept': 'application/json' }
          });
          if (r.ok) {
            const j = await r.json();
            const rows = Array.isArray(j.models) ? j.models : (Array.isArray(j.data) ? j.data : []);
            const hasVis = rows.some(x => x && typeof x.visibility === 'string');
            items = rows
              .filter(x => {
                const id = x && (x.slug || x.id);
                return id && isTextModelId(id) && x.supported_in_api !== false && (!hasVis || !x.visibility || x.visibility === 'list');
              })
              .sort((a, b) => {
                const aid = a.slug || a.id, bid = b.slug || b.id;
                const ap = typeof a.priority === 'number' ? a.priority : (100 + modelRank(aid));
                const bp = typeof b.priority === 'number' ? b.priority : (100 + modelRank(bid));
                return (ap - bp) || ((b.created || 0) - (a.created || 0)) || aid.localeCompare(bid);
              })
              .map(x => ({ id: x.slug || x.id, label: x.display_name || x.slug || x.id }));
          }
        }
      }
      if (items && items.length > 0) {
        localStorage.setItem(KEY_MODELS, JSON.stringify(items));
        pushModels(items);
        if (forceToast) pushAuth(null, 'Loaded ' + items.length + ' available models from OpenAI.');
      }
    } catch (_) {}
  }

  function stopAuthPolling() {
    if (pollTimer) { clearInterval(pollTimer); pollTimer = null; }
  }

  function startAuthPolling() {
    stopAuthPolling();
    let ticks = 0;
    pollTimer = setInterval(async () => {
      ticks++;
      if (ticks > 120) { stopAuthPolling(); return; }
      await probeServer();
      if (serverConnected) {
        stopAuthPolling();
        pushAuth(null, 'Signed in with ChatGPT — ready to design.');
        refreshModels(false);
      }
    }, 1200);
  }

  function b64url(bytes) {
    let bin = '';
    for (let i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
    return btoa(bin).replace(/\\+/g, '-').replace(/\\//g, '_').replace(/=+$/, '');
  }

  function randomString(nBytes) {
    const arr = new Uint8Array(nBytes);
    crypto.getRandomValues(arr);
    return b64url(arr);
  }

  async function pkceChallenge(verifier) {
    if (!crypto.subtle) throw new Error('Browser sign-in requires HTTPS or localhost');
    const data = new TextEncoder().encode(verifier);
    const hash = await crypto.subtle.digest('SHA-256', data);
    return b64url(new Uint8Array(hash));
  }

  function decodeJwtPayload(jwt) {
    try {
      const part = String(jwt || '').split('.')[1];
      if (!part) return null;
      const padded = part.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((part.length + 3) % 4);
      return JSON.parse(atob(padded));
    } catch (_) { return null; }
  }

  function loadOAuth() {
    try { return JSON.parse(localStorage.getItem(KEY_OAUTH) || 'null'); } catch (_) { return null; }
  }

  function saveOAuth(obj) {
    if (!obj) localStorage.removeItem(KEY_OAUTH);
    else localStorage.setItem(KEY_OAUTH, JSON.stringify(obj));
  }

  function currentAuthSnapshot(errMsg, toastMsg) {
    const manualTok = sessionStorage.getItem(KEY_TOKEN);
    const oauth = loadOAuth();
    const savedCid = localStorage.getItem(KEY_CLIENT_ID) || serverClientId || '';
    if (serverAvailable && serverConnected) {
      return { mode: 'server', connected: true, server: true, label: serverLabel || 'ChatGPT', client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    if (oauth && oauth.access_token) {
      return { mode: 'browser-oauth', connected: true, server: serverAvailable, label: oauth.email || 'ChatGPT', client_id: oauth.client_id || savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    if (manualTok) {
      return { mode: 'token', connected: true, server: serverAvailable, label: 'API Key', client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
    }
    return { mode: serverAvailable ? 'server' : 'offline', connected: false, server: serverAvailable, label: null, client_id: savedCid, error: errMsg || null, toast: toastMsg || null };
  }

  function pushAuth(errMsg, toastMsg) {
    if (!dispatchFn) return;
    const s = currentAuthSnapshot(errMsg, toastMsg);
    const payload = [
      s.mode || 'offline',
      s.connected ? '1' : '0',
      s.server ? '1' : '0',
      s.label || '',
      s.client_id || '',
      s.error || '',
      s.toast || ''
    ].join('\\x1f');
    dispatchFn('auth-state', payload);
  }

  async function probeServer() {
    if (location.protocol === 'file:') return;
    try {
      const r = await fetch('/api/auth/status', { headers: { Accept: 'application/json' } });
      if (r.ok) {
        const j = await r.json();
        serverAvailable = true;
        serverConnected = !!j.connected;
        serverLabel = j.label || null;
        serverClientId = j.client_id || null;
      }
    } catch (_) { serverAvailable = false; }
  }

  async function handleReturnFromAuth() {
    const params = new URLSearchParams(location.search);
    const authFlag = params.get('auth');
    if (authFlag) {
      history.replaceState(null, '', location.pathname);
      if (authFlag === 'connected') {
        pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      } else if (authFlag === 'declined') {
        pushAuth(null, 'Sign-in cancelled — you can keep designing in preview mode.');
      } else {
        pushAuth('Could not finish signing in with ChatGPT. Please try again.', null);
      }
      return true;
    }

    const code = params.get('code');
    const state = params.get('state');
    const err = params.get('error');
    if (!code && !err) return false;
    const rawPending = sessionStorage.getItem(KEY_PENDING);
    if (!rawPending) return false;
    sessionStorage.removeItem(KEY_PENDING);
    history.replaceState(null, '', location.pathname);
    if (err) {
      pushAuth(null, 'Sign-in cancelled — you can keep designing in preview mode.');
      return true;
    }
    const pend = JSON.parse(rawPending);
    if (pend.state !== state) {
      pushAuth('Sign-in session expired — please try again.', null);
      return true;
    }
    try {
      const issuedCid = params.get('client_id') || pend.client_id;
      const body = new URLSearchParams({
        grant_type: 'authorization_code',
        client_id: issuedCid,
        code: code,
        code_verifier: pend.verifier,
        redirect_uri: pend.redirect_uri,
        resource: RESOURCE_URI
      });
      const resp = await fetch(TOKEN_ENDPOINT, {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: body.toString()
      });
      const data = await resp.json();
      if (!resp.ok || !data.access_token) {
        pushAuth('Could not finish signing in (' + (data.error_description || data.error || resp.status) + ').', null);
        return true;
      }
      const claims = decodeJwtPayload(data.id_token);
      const audCid = claims && (Array.isArray(claims.aud) ? claims.aud[0] : claims.aud);
      const permCid = [data.client_id, issuedCid, audCid].find(c => c && c !== DYNAMIC_CLIENT) || issuedCid;
      if (permCid && permCid !== DYNAMIC_CLIENT) localStorage.setItem(KEY_CLIENT_ID, permCid);
      saveOAuth({
        client_id: permCid,
        access_token: data.access_token,
        refresh_token: data.refresh_token || null,
        expires_at: Date.now() + ((data.expires_in || 3600) * 1000),
        scope: data.scope || PLAN_SCOPES,
        email: claims && (claims.email || claims.name) || 'ChatGPT'
      });
      pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      return true;
    } catch (e) {
      pushAuth('Could not complete sign-in: ' + String(e), null);
      return true;
    }
  }

  async function getFreshBrowserToken() {
    const manualTok = sessionStorage.getItem(KEY_TOKEN);
    const oauth = loadOAuth();
    if (oauth && oauth.access_token) {
      if (oauth.expires_at && Date.now() > (oauth.expires_at - 60000) && oauth.refresh_token) {
        const body = new URLSearchParams({
          grant_type: 'refresh_token',
          client_id: oauth.client_id,
          refresh_token: oauth.refresh_token
        });
        const resp = await fetch(TOKEN_ENDPOINT, {
          method: 'POST',
          headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
          body: body.toString()
        });
        const data = await resp.json();
        if (resp.ok && data.access_token) {
          oauth.access_token = data.access_token;
          if (data.refresh_token) oauth.refresh_token = data.refresh_token;
          oauth.expires_at = Date.now() + ((data.expires_in || 3600) * 1000);
          saveOAuth(oauth);
        }
      }
      return { token: oauth.access_token, via: 'ChatGPT' };
    }
    if (manualTok) return { token: manualTok, via: 'OpenAI' };
    return null;
  }

  async function startOAuthFlow() {
    localStorage.setItem(KEY_ORIGIN, location.origin);
    if (serverAvailable) {
      if (isLoopbackHost()) {
        location.href = '/oauth/chatgpt/start?return_to=' + encodeURIComponent(location.origin);
        return;
      }
      // Accessed from tailnet / another origin: tell the server our real origin so
      // when 127.0.0.1 callback fires it bounces right back to this tailnet host,
      // AND poll /api/auth/status + offer instant callback-URL paste for remote devices.
      try {
        const r = await fetch('/api/auth/begin', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ return_origin: location.origin })
        });
        const j = await r.json();
        if (!r.ok || !j.url) {
          pushAuth('Could not start Sign in with ChatGPT: ' + (j.error || r.status));
          return;
        }
        window.open(j.url, '_blank', 'noopener');
        startAuthPolling();
        if (dispatchFn) dispatchFn('oauth-awaiting', '1');
      } catch (e) {
        pushAuth('Could not start sign-in: ' + String(e));
      }
      return;
    }
    if (!isLoopbackHost()) {
      pushAuth('Zero-setup Sign in with ChatGPT requires running on 127.0.0.1/localhost or via the Enchant server.');
      return;
    }
    try {
      const savedCid = localStorage.getItem(KEY_CLIENT_ID);
      const cid = (savedCid && savedCid !== DYNAMIC_CLIENT) ? savedCid : DYNAMIC_CLIENT;
      const verifier = randomString(32);
      const challenge = await pkceChallenge(verifier);
      const state = randomString(24);
      const redirectUri = location.origin + location.pathname;
      sessionStorage.setItem(KEY_PENDING, JSON.stringify({ client_id: cid, verifier, state, redirect_uri: redirectUri }));
      const params = {
        client_id: cid,
        redirect_uri: redirectUri,
        response_type: 'code',
        scope: PLAN_SCOPES,
        resource: RESOURCE_URI,
        code_challenge: challenge,
        code_challenge_method: 'S256',
        state: state,
        ext_agent_host_id: getOrCreateHostId()
      };
      if (cid === DYNAMIC_CLIENT) params.agent_name_hint = 'Enchant Design';
      location.href = AUTH_ENDPOINT + '?' + new URLSearchParams(params).toString();
    } catch (e) {
      pushAuth(String(e));
    }
  }

  async function completeRemoteCallback(callbackUrl) {
    const raw = String(callbackUrl || '').trim();
    if (!raw) {
      pushAuth('Paste the full 127.0.0.1 redirect URL from your browser address bar.');
      return;
    }
    try {
      const r = await fetch('/api/auth/complete', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ callback_url: raw })
      });
      const j = await r.json();
      if (!r.ok || !j.ok) {
        pushAuth(j.error || 'Could not complete sign-in. Please try again.');
        return;
      }
      stopAuthPolling();
      serverConnected = true;
      serverLabel = j.label || 'ChatGPT';
      pushAuth(null, 'Signed in with ChatGPT — ready to design.');
      refreshModels(false);
    } catch (e) {
      pushAuth('Sign-in failed: ' + String(e));
    }
  }

  async function runGenerate(model, req) {
    const userMsg = req.current_code
      ? ('Current Enchant UI source:\\n' + req.current_code + '\\n\\nUser request: ' + req.prompt + '\\nReturn the complete updated Enchant UI map `{...}`.')
      : ('User request: ' + req.prompt + '\\nReturn the complete Enchant UI map `{...}`.');

    try {
      if (serverAvailable && serverConnected) {
        const r = await fetch('/api/generate', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            model: req.model || model.model || 'gpt-6.2-sol',
            instructions: model.system_prompt,
            prompt: userMsg
          })
        });
        const j = await r.json();
        if (!r.ok || j.error) {
          dispatchFn('llm-error', typeof j.error === 'string' ? j.error : JSON.stringify(j.error || r.status));
          return;
        }
        dispatchFn('llm-done', [req.prompt, req.model || 'gpt-6.2-sol', 'ChatGPT', j.text || ''].join('\\x1f'));
        return;
      }

      const tok = await getFreshBrowserToken();
      if (!tok) {
        dispatchFn('llm-error', 'Sign in with ChatGPT to generate with live models.');
        return;
      }

      const resp = await fetch(RESPONSES_URL, {
        method: 'POST',
        headers: {
          'Authorization': 'Bearer ' + tok.token,
          'Content-Type': 'application/json',
          'Accept': 'text/event-stream'
        },
        body: JSON.stringify({
          model: req.model || model.model || 'gpt-6.2-sol',
          instructions: model.system_prompt,
          input: [{ role: 'user', content: userMsg }],
          stream: true,
          store: false
        })
      });

      if (!resp.ok) {
        const errText = await resp.text();
        dispatchFn('llm-error', 'OpenAI ' + resp.status + ': ' + errText.slice(0, 220));
        return;
      }

      const reader = resp.body.getReader();
      const dec = new TextDecoder();
      let buf = '';
      let acc = '';
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
        const lines = buf.split('\\n');
        buf = lines.pop() || '';
        for (const rawLine of lines) {
          const line = rawLine.trim();
          if (!line.startsWith('data:')) continue;
          const payload = line.slice(5).trim();
          if (!payload || payload === '[DONE]') continue;
          try {
            const ev = JSON.parse(payload);
            if (ev.type === 'response.output_text.delta' && ev.delta) {
              acc += ev.delta;
              dispatchFn('llm-delta', acc);
            } else if ((ev.type === 'response.failed' || ev.type === 'error') && ev.error) {
              dispatchFn('llm-error', JSON.stringify(ev.error));
              return;
            }
          } catch (_) {}
        }
      }
      dispatchFn('llm-done', [req.prompt, req.model || 'gpt-6.2-sol', tok.via, acc].join('\\x1f'));
    } catch (e) {
      dispatchFn('llm-error', String(e));
    }
  }

  function handleExport(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastExportCmdId) return;
    lastExportCmdId = cmd.id;
    if (cmd.op === 'copy' && navigator.clipboard) {
      navigator.clipboard.writeText(cmd.code || '').catch(() => {});
    } else if (cmd.op === 'download') {
      const slug = String(cmd.title || 'enchant_app').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const fileContent = ';; Built with Enchant Design\\n(ns ' + slug + ')\\n\\n(def app\\n' + (cmd.code || '{}') + ')\\n';
      const blob = new Blob([fileContent], { type: 'text/plain;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.ec';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } else if (cmd.op === 'download-html') {
      const slug = String(cmd.title || 'scenario_certificate').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const blob = new Blob([cmd.code || ''], { type: 'text/html;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.html';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    } else if (cmd.op === 'download-org') {
      const slug = String(cmd.title || 'design_loop').toLowerCase().replace(/[^a-z0-9]+/g, '_');
      const blob = new Blob([cmd.code || ''], { type: 'text/plain;charset=utf-8' });
      const a = document.createElement('a');
      a.href = URL.createObjectURL(blob);
      a.download = slug + '.ec.org';
      a.click();
      setTimeout(() => URL.revokeObjectURL(a.href), 1000);
    }
  }

  function sanitizeField(v) {
    return String(v == null ? '' : v).replace(/[\\x1d\\x1e\\x1f]/g, ' ');
  }

  async function fetchAgentsOnce() {
    if (!serverAvailable || !dispatchFn) return;
    try {
      const r = await fetch('/api/agents', { headers: { Accept: 'application/json' } });
      if (!r.ok) return;
      const j = await r.json();
      const runs = Array.isArray(j.runs) ? j.runs : [];
      for (const run of runs) {
        if (run && run.id) agentCache.set(run.id, run);
      }
      const roles = (j.choreography && Array.isArray(j.choreography.roles)) ? j.choreography.roles.join(',') : '';
      const hdr = [String(j.active || 0), roles].join('\\x1f');
      const rows = runs.map(run => [
        sanitizeField(run.id),
        sanitizeField(run.role),
        sanitizeField(run.title),
        sanitizeField(run.status),
        sanitizeField(run.compiled_title),
        sanitizeField(run.verdict),
        String(run.proven || 0),
        String(run.refuted || 0),
        String(run.steps || 0),
        String(run.elapsed_ms || 0),
        String(run.turn || 1),
        run.merged ? '1' : '0',
        sanitizeField(run.harness_doc),
        sanitizeField(run.error),
        sanitizeField(run.target_tag),
        sanitizeField(run.target_line),
        sanitizeField(run.partial)
      ].join('\\x1f')).join('\\x1e');
      dispatchFn('agents-sync', hdr + '\\x1d' + rows);
      if ((j.active || 0) === 0 && agentPollTimer) {
        clearInterval(agentPollTimer);
        agentPollTimer = null;
      }
    } catch (_) {}
  }

  function ensureAgentPolling(shouldPoll) {
    if (shouldPoll && !agentPollTimer && serverAvailable) {
      fetchAgentsOnce();
      agentPollTimer = setInterval(fetchAgentsOnce, 750);
    } else if (!shouldPoll && agentPollTimer) {
      clearInterval(agentPollTimer);
      agentPollTimer = null;
    }
  }

  async function handleAgentCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastAgentCmdId) return;
    lastAgentCmdId = cmd.id;
    if (!serverAvailable) {
      if (dispatchFn) dispatchFn('llm-error', 'Parallel agent coordinator requires the Enchant Design server.');
      return;
    }
    try {
      if (cmd.op === 'refresh') {
        await fetchAgentsOnce();
      } else if (cmd.op === 'spawn') {
        await fetch('/api/agents/spawn', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            preset: cmd.preset || 'variants',
            prompt: cmd.prompt || '',
            current_code: cmd['current-code'] || cmd.current_code || '',
            model: cmd.model || 'gpt-6.2-sol',
            base_rev: cmd['base-rev'] || cmd.base_rev || 1,
            target: cmd.target || null
          })
        });
        ensureAgentPolling(true);
        await fetchAgentsOnce();
      } else if (cmd.op === 'steer') {
        await fetch('/api/agents/steer', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: cmd['run-id'] || cmd.run_id, note: cmd.note || '' })
        });
        ensureAgentPolling(true);
        await fetchAgentsOnce();
      } else if (cmd.op === 'cancel') {
        await fetch('/api/agents/cancel', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: cmd['run-id'] || cmd.run_id })
        });
        await fetchAgentsOnce();
      } else if (cmd.op === 'clear') {
        agentCache.clear();
        await fetch('/api/agents/clear', { method: 'POST' });
        await fetchAgentsOnce();
      } else if (cmd.op === 'preview') {
        const rid = cmd['run-id'] || cmd.run_id;
        let run = agentCache.get(rid);
        if (!run || !run.source) { await fetchAgentsOnce(); run = agentCache.get(rid); }
        if (run && run.source && dispatchFn) {
          const payload = [run.id, run.role || 'Agent', run.verdict || '', run.source].join('\\x1f');
          setTimeout(() => { if (dispatchFn) dispatchFn('agent-preview-ready', payload); }, 0);
        }
      } else if (cmd.op === 'merge') {
        const rid = cmd['run-id'] || cmd.run_id;
        const r = await fetch('/api/agents/merge', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: rid, current_rev: cmd['current-rev'] || cmd.current_rev || 1 })
        });
        if (r.ok) {
          const j = await r.json();
          if (j.source && dispatchFn) {
            dispatchFn('agent-merge-ready', [j.role || 'Agent', j.source].join('\\x1f'));
          }
          await fetchAgentsOnce();
        }
      }
    } catch (_) {}
  }

  async function handleAuthCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastAuthCmdId) return;
    lastAuthCmdId = cmd.id;
    if (cmd.op === 'oauth-start') {
      await startOAuthFlow();
    } else if (cmd.op === 'oauth-complete') {
      await completeRemoteCallback(cmd['callback-url'] || cmd.callback_url);
    } else if (cmd.op === 'set-token') {
      const t = String(cmd.token || '').trim();
      if (t) sessionStorage.setItem(KEY_TOKEN, t);
      else sessionStorage.removeItem(KEY_TOKEN);
      pushAuth(null, null);
      if (t) refreshModels(false);
    } else if (cmd.op === 'disconnect') {
      stopAuthPolling();
      saveOAuth(null);
      sessionStorage.removeItem(KEY_TOKEN);
      localStorage.removeItem(KEY_MODELS);
      if (serverAvailable) {
        try { await fetch('/api/auth/disconnect', { method: 'POST' }); serverConnected = false; } catch (_) {}
      }
      pushAuth(null, null);
    }
  }

  function handleModelsCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastModelsCmdId) return;
    lastModelsCmdId = cmd.id;
    if (cmd.op === 'save-model' && cmd.model) {
      localStorage.setItem(KEY_MODEL_SEL, String(cmd.model));
    } else if (cmd.op === 'refresh') {
      refreshModels(true);
    }
  }

  async function handleCraftCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastCraftCmdId) return;
    lastCraftCmdId = cmd.id;
    if (!serverAvailable) return;
    try {
      await fetch('/api/craft/event', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          id: String(cmd.id),
          kind: cmd.kind || 'taste.saved',
          taste_kind: cmd['taste-kind'] || cmd.taste_kind || 'prefer',
          rule: cmd.rule || '',
          tag: cmd.tag || 'element',
          line: cmd.line || 1,
          snippet: cmd.snippet || '',
          check_id: cmd['check-id'] || cmd.check_id || '',
          label: cmd.label || ''
        })
      });
    } catch (_) {}
  }

  async function handleLoopCmd(cmd) {
    if (!cmd || !cmd.id || cmd.id === lastLoopCmdId) return;
    lastLoopCmdId = cmd.id;
    if (!serverAvailable) {
      if (dispatchFn) dispatchFn('loop-error', 'Design loops need the local Enchant Design server.');
      return;
    }
    try {
      if (cmd.op === 'run') {
        const r = await fetch('/api/loops/run', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            loop_id: cmd['loop-id'] || cmd.loop_id || 'inner-repair',
            code: cmd.code || '',
            prompt: cmd.prompt || '',
            note: cmd.note || '',
            step_n: cmd['step-n'] != null ? cmd['step-n'] : (cmd.step_n != null ? cmd.step_n : null),
            target: cmd.target || null,
            contracts: Array.isArray(cmd.contracts) ? cmd.contracts : [],
            dials: cmd.dials || null,
            taste_rules: Array.isArray(cmd['taste-rules']) ? cmd['taste-rules'] : (Array.isArray(cmd.taste_rules) ? cmd.taste_rules : []),
            locked_spans: Array.isArray(cmd['locked-spans']) ? cmd['locked-spans'] : (Array.isArray(cmd.locked_spans) ? cmd.locked_spans : []),
            waivers: Array.isArray(cmd.waivers) ? cmd.waivers : [],
            allow_browser: !!(cmd['allow-browser'] || cmd.allow_browser),
            model: cmd.model || 'gpt-6.2-sol'
          })
        });
        const j = await r.json();
        if (dispatchFn) {
          if (r.ok && j.ok) {
            const ax = j.after_axes || {};
            const hdr = [
              sanitizeField(j.id),
              sanitizeField(j.loop_id),
              sanitizeField(j.loop_label),
              sanitizeField(j.title),
              sanitizeField(j.org_state || 'AWAITING_HUMAN'),
              String(j.before_score || 0),
              String(j.after_score || 0),
              String(j.delta || 0),
              String(ax.functional || 0),
              String(ax.clarity || 0),
              String(ax.ergonomics || 0),
              String(ax.efficiency || 0),
              String(j.contracts_kept || 0),
              String(j.contracts_total || 0),
              String(j.ratchet_floor || 85),
              j.ratchet_ok === false ? '0' : '1',
              sanitizeField(j.champion_role || ''),
              String(j.spans_touched || 0),
              String(j.locked_violations || 0),
              j.oscillation_halted ? '1' : '0',
              String(j.elapsed_ms || 0)
            ].join('\\x1f');
            const vps = (Array.isArray(j.viewports) ? j.viewports : []).map(v =>
              [sanitizeField(v.viewport), sanitizeField(v.size), String(v.score || 0)].join('\\x1f')
            ).join('\\x1e');
            const cands = (Array.isArray(j.candidates) ? j.candidates : []).map(c =>
              [sanitizeField(c.id), sanitizeField(c.role), String(c.overall || 0)].join('\\x1f')
            ).join('\\x1e');
            const turns = (Array.isArray(j.turns) ? j.turns : []).map(t =>
              [String(t.turn || 0), sanitizeField(t.phase), String(t.score || 0), sanitizeField(t.summary)].join('\\x1f')
            ).join('\\x1e');
            const chks = (Array.isArray(j.check_results) ? j.check_results : []).map(c =>
              [sanitizeField(c.id), sanitizeField(c.label), c.ok ? '1' : '0', c.waived ? '1' : '0'].join('\\x1f')
            ).join('\\x1e');
            const finds = (Array.isArray(j.critique_findings) ? j.critique_findings : []).map(f =>
              [sanitizeField(f.lens), sanitizeField(f.severity), sanitizeField(f.issue)].join('\\x1f')
            ).join('\\x1e');
            const trds = (Array.isArray(j.tradeoffs) ? j.tradeoffs : []).map(t =>
              [sanitizeField(t.axis), sanitizeField(t.option_a), sanitizeField(t.option_b)].join('\\x1f')
            ).join('\\x1e');
            const payload = [hdr, vps, cands, turns, chks, String(j.source || ''), String(j.certificate_html || ''), finds, trds].join('\\x1d');
            dispatchFn('loop-result', payload);
          } else {
            dispatchFn('loop-error', j.error || ('Loop failed (HTTP ' + r.status + ')'));
          }
        }
      } else if (cmd.op === 'approve') {
        await fetch('/api/loops/approve', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            id: cmd['loop-id'] || cmd.loop_id || '',
            override_reason: cmd['override-reason'] || cmd.override_reason || ''
          })
        });
      }
    } catch (e) {
      if (dispatchFn) dispatchFn('loop-error', String(e && e.message ? e.message : e));
    }
  }

  function syncModel(model) {
    if (!model) return;
    const authCmd = model['auth-cmd'] || model.auth_cmd;
    const exportCmd = model['export-cmd'] || model.export_cmd;
    const modelsCmd = model['models-cmd'] || model.models_cmd;
    const agentCmd = model['agent-cmd'] || model.agent_cmd;
    const loopCmd = model['loop-cmd'] || model.loop_cmd;
    const craftCmd = model['craft-cmd'] || model.craft_cmd;
    const agentsPoll = !!(model['agents-poll'] || model.agents_poll);
    const req = model.req;
    const normModel = { model: model.model, system_prompt: model['system-prompt'] || model.system_prompt };
    if (authCmd) handleAuthCmd(authCmd);
    if (exportCmd) handleExport(exportCmd);
    if (modelsCmd) handleModelsCmd(modelsCmd);
    if (agentCmd) handleAgentCmd(agentCmd);
    if (loopCmd) handleLoopCmd(loopCmd);
    if (craftCmd) handleCraftCmd(craftCmd);
    ensureAgentPolling(agentsPoll);
    if (req && req.id && req.id !== lastReqId) {
      lastReqId = req.id;
      runGenerate(normModel, {
        id: req.id,
        prompt: req.prompt,
        current_code: req['current-code'] || req.current_code,
        model: req.model
      });
    }
  }

  let bootPromise = null;
  let stickyToast = null;

  async function loadLoopTemplates() {
    if (!serverAvailable || !dispatchFn) return;
    try {
      const r = await fetch('/api/loops/playbook', { headers: { Accept: 'application/json' } });
      if (!r.ok) return;
      const j = await r.json();
      const list = Array.isArray(j.loops) ? j.loops : [];
      if (!list.length) return;
      const rows = list.map(t => [
        sanitizeField(t.id),
        sanitizeField(t.label),
        sanitizeField(t.summary),
        t.needs_note ? '1' : '0',
        t.allow_browser ? '1' : '0'
      ].join('\\x1f')).join('\\x1e');
      dispatchFn('loops-templates-loaded', rows);
    } catch (_) {}
  }

  function register() {
    if (!window.Live || !window.Live.registerRegion) {
      setTimeout(register, 20);
      return;
    }
    window.Live.registerRegion('design-bridge', function (_el, model, ctx) {
      dispatchFn = ctx.dispatch;
      if (!bootPromise) {
        bootPromise = (async () => {
          await probeServer();
          const params = new URLSearchParams(location.search);
          const f = params.get('auth');
          if (f === 'connected') stickyToast = 'Signed in with ChatGPT — ready to design.';
          else if (f === 'declined') stickyToast = 'Sign-in cancelled — you can keep designing in preview mode.';
          const handled = await handleReturnFromAuth();
          if (!handled) pushAuth(null, stickyToast);
          loadCachedModels();
          loadLoopTemplates();
          if (currentAuthSnapshot(null, null).connected) refreshModels(false);
        })();
      } else {
        bootPromise.then(() => {
          pushAuth(null, stickyToast);
          loadCachedModels();
          loadLoopTemplates();
        });
      }
      bootPromise.then(() => syncModel(model));
      return {
        update(nextModel) { syncModel(nextModel); },
        dispose() {}
      };
    });
  }
  register();
})();
")

(defn build-base-css []
  (str (look/scoped-sheet systems/all) "\n"
       (look/css-for DESIGN-STYLE-RULES) "\n"
       DESIGN-CSS))

(defn build-app-bundle []
  (let [src (str "(ns datom)\n(defn db [x] x)\n\n"
                 "(ns scenario.ux)\n(defn score-run [_] nil)\n\n"
                 "(ns ui.style.protocols)\n"
                 "(defn color-expr->css\n"
                 "  ([c] (color-expr->css c nil))\n"
                 "  ([c resolve-role]\n"
                 "   (cond (nil? c) \"transparent\" (string? c) c\n"
                 "         (keyword? c) (cond (= c :transparent) \"transparent\" (= c :current) \"currentColor\"\n"
                 "                            resolve-role (resolve-role c) :else (str \"var(--i-\" (name c) \")\"))\n"
                 "         (vector? c) (case (first c)\n"
                 "                       :surface (if (= :none (second c)) \"transparent\" (str \"var(--s-\" (name (second c)) \")\"))\n"
                 "                       :ink (str \"var(--i-\" (name (second c)) \")\")\n"
                 "                       :line (str \"var(--l-\" (name (second c)) \")\")\n"
                 "                       :paint (str \"var(--p-\" (name (nth c 1)) \"-\" (name (nth c 2)) \"-\" (name (or (nth c 3) :bg)) \")\")\n"
                 "                       \"currentColor\")\n"
                 "         :else (str c))))\n\n"
                 (ec.io.files/read "packages/dev/src/source/change.ec") "\n\n"
                 (ec.io.files/read "packages/dev/src/source/selection.ec") "\n\n"
                 (ec.io.files/read "packages/scenario/src/scenario.ec") "\n\n"
                 (ec.io.files/read "packages/scenario/src/certificate.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/color/tone.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/color.ec") "\n\n"
                 (ec.io.files/read "packages/ui/src/style/systems.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/sourcemap.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/verify.ec") "\n\n"
                 (ec.io.files/read "apps/design/src/design/client.ec") "\n\n"
                 "(ns app.boot (:require [design.client :as client]))\n"
                 "(client/boot-app!)\n")]
    (ui-app/build-browser-bundle src)))

(defn- escape-inline-script [s]
  (ec.str/replace (str (or s "")) "</script" "<\\/script"))

(defn- gzip-file-b64 [path fallback-bytes]
  (let [gz-path (str path ".gz")
        gz (try
             (do
               (ec.sys/cmd "gzip" ["-9" "-k" "-f" path])
               (if (ec.io.files/exists? gz-path)
                 (let [b (ec.io.files/read gz-path)]
                   (ec.io.files/rm gz-path)
                   b)
                 (ec.data.bytes/gzip fallback-bytes)))
             (catch _ (ec.data.bytes/gzip fallback-bytes)))]
    (ec.io.crypto/b64-encode gz)))

(defn render-static-html [title ssr-tree canvas-css]
  (let [body-html (ec.html/render ssr-tree)]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<link rel=\"stylesheet\" href=\"./design.css\">"
         "<style id=\"ec-live-style\">" (or canvas-css "") "</style></head>"
         "<body>"
         "<div id=\"ec-live-root\" data-ec-wasm=\"./enchant-browser.wasm\" data-ec-boot=\"./app.ec\" data-ec-ws=\"none\">"
         body-html
         "</div>"
         "<script src=\"./wasm_abi.js\"></script>"
         "<script src=\"./bridge.js\"></script>"
         "</body></html>")))

(defn render-single-file-html [title ssr-tree canvas-css base-css wasm-gz-b64 boot-gz-b64 abi-js]
  (let [body-html (ec.html/render ssr-tree)]
    (str "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
         "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">"
         "<title>" title "</title>"
         "<style id=\"ec-design-base\">" base-css "</style>"
         "<style id=\"ec-live-style\">" (or canvas-css "") "</style></head>"
         "<body>"
         "<div id=\"ec-live-root\" data-ec-wasm=\"#ec-wasm-gz\" data-ec-boot=\"#ec-boot-gz\" data-ec-ws=\"none\">"
         body-html
         "</div>"
         "<script id=\"ec-wasm-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" wasm-gz-b64 "</script>"
         "<script id=\"ec-boot-gz\" type=\"application/octet-stream\" data-encoding=\"gzip-base64\">" boot-gz-b64 "</script>"
         "<script>" (escape-inline-script abi-js) "</script>"
         "<script>" (escape-inline-script BRIDGE-JS) "</script>"
         "</body></html>")))

(defn build!
  ([] (build! "apps/design/dist"))
  ([out-dir]
   (let [t0 (ec.core.time/monotonic :millisecond)
         _ (ec.io.files/mkdir-p out-dir)
         init-prompt (second (first engine/STARTER-PROMPTS))
         init-src (engine/synthesize-for-prompt init-prompt)
         init-comp (:ok (engine/compile-ui-source init-src nil))
         ssr-ctx {:world {:design/code {:val (:source init-comp)}
                          :design/prompt {:val init-prompt}
                          :design/app-state {:val (:init-state init-comp)}
                          :design/meta {:val {:title (:title init-comp)
                                              :tagline (:tagline init-comp)
                                              :system (:system init-comp)
                                              :mode (:mode init-comp)
                                              :accent-hue (:accent-hue init-comp)
                                              :accent-css (get-in init-comp [:theme :accent-css])
                                              :source-kind "Starter"
                                              :model "gpt-6.2-sol"}}
                          :design/messages {:val [{:id 1 :role :assistant :source "Enchant Design"
                                                   :text "Describe what you want to build below, or pick any element on the preview to change it."}]}
                          :design/req {:val nil}}
                  :tx 1 :latest-tx 1 :as-of nil :locals {}}
         ssr-tree (client/render-design ssr-ctx)
         canvas-css (get-in init-comp [:theme :css])
         base-css (build-base-css)
         app-src (build-app-bundle)
         html-src (render-static-html "Enchant Design" ssr-tree canvas-css)
         wasm-bin (ec.io.files/read "packages/ui/assets/enchant-browser.wasm")
         abi-js (ec.io.files/read "packages/ui/src/render/wasm_abi.js")
         app-path (str out-dir "/app.ec")
         wasm-path (str out-dir "/enchant-browser.wasm")]
     (ec.io.files/write (str out-dir "/index.html") html-src)
     (ec.io.files/write (str out-dir "/design.css") base-css)
     (ec.io.files/write app-path app-src)
     (ec.io.files/write wasm-path wasm-bin)
     (ec.io.files/write (str out-dir "/wasm_abi.js") abi-js)
     (ec.io.files/write (str out-dir "/bridge.js") BRIDGE-JS)
     (let [wasm-gz (gzip-file-b64 wasm-path wasm-bin)
           boot-gz (gzip-file-b64 app-path app-src)
           single (render-single-file-html
                    "Enchant Design"
                    ssr-tree canvas-css base-css wasm-gz boot-gz abi-js)]
       (ec.io.files/write (str out-dir "/design.html") single)
       (let [elapsed (- (ec.core.time/monotonic :millisecond) t0)]
         (println (str "[design] Built browser WASM bundle in " out-dir " (" elapsed " ms):"))
         (println (str "  design.html          " (count single) " B (self-contained single HTML)"))
         (println (str "  index.html           " (count html-src) " B"))
         (println (str "  app.ec               " (count app-src) " B"))
         {:out-dir out-dir :elapsed-ms elapsed :single-bytes (count single)})))))

(when (= (ec.sys/env "DESIGN_NO_AUTORUN") nil)
  (build! (or (ec.sys/env "DESIGN_DIST_DIR") "apps/design/dist")))
