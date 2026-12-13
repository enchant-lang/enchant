# UI

UI is Enchant’s shared UI vocabulary. It lets a program describe a component,
its state, and its appearance once. The host in `ec.display` handles layout, input,
and rendering for a particular surface.

| To work on | Start in |
| --- | --- |
| Color, typography, spacing and contrast | `ui.tone`, `ui.paint`, `ui.token` |
| Style rules and themes | `ui.look`, `ui.systems` |
| Component state and reusable controls | `ui.fact`, `ui.part`, `ui.kit`, `ui.parts` |
| Interaction patterns such as browsing or choosing a connection | `ui.motif`, `ui.motif.*` |
| Editing and Live integration | `ui.edit`, `ui.live` |

See [Studio](../../examples/studio/app.ec) for editable fields and
[Connections](../../examples/api-settings/settings.ec) for account selection.
[Layout](../../src/ec/display/layout.ec) consumes the component descriptions.
The older `ui.desktop` WebView adapter depends on Wry. The native desktop
and editor use UI independently of that adapter.
