# UI

UI is Enchant’s shared UI vocabulary. It lets a program describe a component,
its state, and its appearance once. The host in `ui.render` handles layout, input,
and rendering for a particular surface.

Start with the public `ui` namespace. A component is a function that returns a view.

```clojure
(ns counter (:require [ui]))

(ui/defcomponent view "Show a count and one action." [n]
  (ui/column (ui/heading "Count")
             (ui/text n)
             (ui/button {:on-click [:increment]} "Add")))

(ui/run! {:state 0 :view view
          :on-event (fn [n event] (if (= event [:increment]) (inc n) n))})
```

Use `ui.catalog/entries` to list registered components and
`ui.catalog/describe` to inspect a declaration. To select a surface, supply
`{:target :web}`, `{:target :gui}` or `{:target :tui}` as the second argument
to `ui/run!`.

## Portable layouts and appearance

Run [Build history](../../examples/ui/portable_panels.ec) with
`./bin/ec run examples/ui/portable_panels.ec -- --target gui`, or substitute
`tui` or `web`. Resize the view, select a stage and try the three color modes.

```clojure
(look/deflook :page {:flow :stack :pad 4 :container true})
(look/deflook :details
  {:flow :stack :gap [4 3]
   [:at 760] {:flow :grid :cols [{:fr 1.75} {:fr 1 :min 64}] :align :start}})
```

Declare looks with `[ui.style :as look]` and build the tree with `ui/element`.
`[:at 760]` measures the nearest `:container`'s content in logical pixels.
`[:screen 760]` uses the viewport. Native layouts account for display scale
and terminal cell size. `:gap [4 3]` sets the row gap first, then the column gap.

* `:cols 3` divides the available space equally. Use `:cols {:auto-fit 56}`
  for as many columns of at least 56 design units as will fit. In a vector, a number fixes
  a track in design units, so `[52 {:fr 1}]` gives a sidebar 208 pixels when
  the unit is 4. Fractional tracks share the remaining space after gaps and
  minima. Extra children start a new row. Native layouts stack when the
  minima cannot fit. Choose a breakpoint that fits them on the web.
* Use `:flow :wrap` for toolbars. Set `:flow :none` to remove a part from
  layout and focus traversal. Native pages scroll by wheel, Page Up and Page
  Down, and Tab reveals the focused control.
* `[:variant :quiet]` matches `:data-variant "quiet"`. Combine variants with
  state rules such as `[:on :focus]` and ancestor rules such as
  `[:in :picker :open]`. Raw CSS, selector strings and CSS track templates
  remain browser features.

`:color-mode` defaults to `:system`. GUI and TUI share the desktop preference
and recheck it every five seconds. Linux uses the desktop portal via `gdbus` or `busctl`
with a GNOME `gsettings` fallback. macOS uses the global appearance reported
by `defaults`. If no preference is available, native rendering falls back to
the design system's mode. Each browser follows its own color scheme, including
changes while the page is open.

Pass `:color-mode :light` or `:dark` in the app spec or runner options to
set a default. An explicit `:color-mode` in the app state takes precedence.
Set it to `:system` to resume following the device. Views receive
`:ui/color-mode`, which stays `:system` for browser-selected colors.

Use `:theme` to choose a design system independently. Supply a built-in ID
or a system map derived from `ui.style.systems/loom`. Each mode can extend or
replace `:surfaces`, `:inks` and `:lines` with OKLCH triples or six-digit hex
colors. Reference these names in looks with `:surface`, `:ink` and `:line`.
The example defines a highlight color for each mode.

| To work on | Start in |
| --- | --- |
| Color, typography, spacing and contrast | `ui.style.color.tone`, `ui.style.color`, `ui.style.tokens` |
| Style rules and themes | `ui.style`, `ui.style.systems` |
| Buttons, fields, cards and badges | `ui.components.controls` |
| Compound components such as dialogs, tabs and tables | `ui.components` |
| Define and register a component kind | `ui.catalog` |
| Build with component facts and visual styles | `ui.behavior.state`, `ui.components.controls` |
| Interaction patterns such as browsing or choosing a connection | `ui.patterns`, `ui.patterns.*` |
| Editing and Live integration | `ui.patterns.forms.edit`, `ui.render.session` |
| State several people share, decided in one place | `ui/defapp`, `ui.split` |

## Shared state: `ui/defapp` and `ui.split`

`ui/run!` gives one viewer one state. When several people must see and change
the same thing, declare an app with `ui/defapp`. It is still one namespace of
pure functions. The declaration adds the shapes that may cross between the
halves, what the authority holds, and every intent that may change it.

```clojure
(ns shopping (:require [ui] [ui.components :as p] [ui.split :as split]))

(defn tick-problem [board args] (when-not (find-item board (:id args)) :no-such-item))
(defn tick [state args] …)
(defn screen [board local sync] (p/element :page …))

(ui/defapp shopping
  {:wire    {:item   [:record {:id [:int 0 9999] :name [:text 1 32] :qty [:int 1 99] :got :bool}]
             :basket [:record {:items [:list 40 :item]}]}
   :server  {:init initial-list :snapshot :basket}
   :client  {:view screen}
   :intents {:tick {:params {:id [:int 1 9999] :got :bool}
                    :check tick-problem :apply tick :predict :apply}}})

(split/run! shopping {:target :web :port 4040})
```

One authority process decides every intent, in order. Each seat shows its
prediction at once and settles when the authority answers. A control proposes
an intent directly with `:on-click [:intent :tick {:id 1 :got true}]`. On the
web, every browser tab is its own seat and may send only what its current view
offers. The complete example is `examples/split/shopping.ec`:

```sh
ec run examples/split/run.ec -- --target web --port 4040
```

Everything below works at a REPL, without a running app.

| To find out | Ask |
| --- | --- |
| Which apps this process declares | `(split/apps)` |
| What an app declares, as data or printed | `(split/describe app)`, `(split/show app)` |
| What is wrong, unfinished or could be better | `(split/doctor app)` |
| Which gate an intent stops at, and why | `(split/why app :tick {:id 99 :got true})` |
| What a script of intents does | `(split/play app [[:tick {:id 1 :got true}] [:add {:name "Eggs"}]])` |
| What happened to a seat's intents | `(split/trace (split/seat app))` |

A misspelt key is refused when the app is declared, and the message names the
key it expected. A refused intent carries the gate that refused it and, for a
malformed argument, the path and the shape it needed.

`ui.split` also starts the pieces separately: `start!` for the authority alone
(with `:data "dir"`, an app that keeps `:history` logs each commit before it
answers), `seat!` for one more seat, and `serve` for a JSON and event-stream
face that clients other than `ui` surfaces can use. The mechanisms live under
`ui.internal.split`. `docs/split/` explains the design.

## Migrating controls

Import `[ui.catalog :as part]` and call `part/defpart`. The runtime reserves
`core/` for built-ins.

`ui.catalog/defpart` defines a reusable component and registers its examples.
Use `ui.components` for compound views and `ui.patterns` for interactions.

Run `ec migrate` to preview changes. The old kit and controls
both defined `button`, `badge`, `field`, `divider` and `skeleton`. Kit calls
become `ui.components.controls/styled-button`, `styled-badge`, `styled-field`,
`styled-divider` and `styled-skeleton`. Existing `ui.components.controls` calls retain
their behavior. If Smell flags unqualified kit imports, use an explicit
`:as` alias and qualify those calls before migrating.

See [Studio](../../examples/studio/app.ec) for editable fields and
[Connections](../../examples/api-settings/settings.ec) for account selection.
[Layout](../../packages/ui/src/render/engine/layout.ec) consumes the component descriptions.
The older `ui.render.desktop.webview` WebView adapter depends on Wry. The native desktop
and editor use UI independently of that adapter.
