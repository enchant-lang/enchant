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

| To work on | Start in |
| --- | --- |
| Color, typography, spacing and contrast | `ui.design.color.tone`, `ui.design.color`, `ui.design.tokens` |
| Style rules and themes | `ui.design.styles`, `ui.design.systems` |
| Buttons, fields, cards and badges | `ui.controls` |
| Compound components such as dialogs, tabs and tables | `ui.components` |
| Define and register a component kind | `ui.catalog` |
| Build with component facts and visual styles | `ui.behavior.state`, `ui.controls` |
| Interaction patterns such as browsing or choosing a connection | `ui.patterns`, `ui.patterns.*` |
| Editing and Live integration | `ui.forms.edit`, `ui.render.session` |

## Migrating controls

Import `[ui.catalog :as part]` and call `part/defpart`. The runtime reserves
`core/` for built-ins.

`ui.catalog/defpart` defines a reusable component and registers its examples.
Use `ui.components` for compound views and `ui.patterns` for interactions.

Run `ec migrate --to native-v1` to preview changes. The old kit and controls
both defined `button`, `badge`, `field`, `divider` and `skeleton`. Kit calls
become `ui.controls/styled-button`, `styled-badge`, `styled-field`,
`styled-divider` and `styled-skeleton`. Existing `ui.controls` calls retain
their behavior. If Smell flags unqualified kit imports, use an explicit
`:as` alias and qualify those calls before migrating.

See [Studio](../../examples/studio/app.ec) for editable fields and
[Connections](../../examples/api-settings/settings.ec) for account selection.
[Layout](../../packages/ui/src/ui/render/engine/layout.ec) consumes the component descriptions.
The older `ui.render.desktop.webview` WebView adapter depends on Wry. The native desktop
and editor use UI independently of that adapter.
