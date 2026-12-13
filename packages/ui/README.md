# UI

UI is Enchant’s shared UI vocabulary. It lets a program describe a component,
its state, and its appearance once. The host in `ec.display` handles layout, input,
and rendering for a particular surface.

| To work on | Start in |
| --- | --- |
| Color, typography, spacing and contrast | `ui.tone`, `ui.paint`, `ui.token` |
| Style rules and themes | `ui.look`, `ui.systems` |
| Buttons, fields, cards and badges | `ui.controls` |
| Compound components such as dialogs, tabs and tables | `ui.components` |
| Define and register a component kind | `ui.core` |
| Build with component facts and visual styles | `ui.fact`, `ui.controls` |
| Interaction patterns such as browsing or choosing a connection | `ui.patterns`, `ui.patterns.*` |
| Editing and Live integration | `ui.edit`, `ui.live` |

## Migrating controls

Import `[ui.core :as part]` and call `part/defpart`. The runtime reserves
`core/` for built-ins.

`ui.core/defpart` defines a reusable component and registers its examples.
Use `ui.components` for compound views and `ui.patterns` for interactions.

Run `ec migrate --to native-v1` to preview changes. The old kit and controls
both defined `button`, `badge`, `field`, `divider` and `skeleton`. Kit calls
become `ui.controls/styled-button`, `styled-badge`, `styled-field`,
`styled-divider` and `styled-skeleton`. Existing `ui.controls` calls retain
their behavior. If Smell flags unqualified kit imports, use an explicit
`:as` alias and qualify those calls before migrating.

See [Studio](../../examples/studio/app.ec) for editable fields and
[Connections](../../examples/api-settings/settings.ec) for account selection.
[Layout](../../src/ec/display/layout.ec) consumes the component descriptions.
The older `ui.desktop` WebView adapter depends on Wry. The native desktop
and editor use UI independently of that adapter.
