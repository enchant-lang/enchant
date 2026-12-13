# Loom

Loom is Enchant’s shared UI vocabulary. It lets a program describe a component,
its state, and its appearance once. The host in `ec.ui` handles layout, input,
and rendering for a particular surface.

| To work on | Start in |
| --- | --- |
| Color, typography, spacing and contrast | `loom.tone`, `loom.paint`, `loom.token` |
| Style rules and themes | `loom.look`, `loom.systems` |
| Component state and reusable controls | `loom.fact`, `loom.part`, `loom.kit`, `loom.parts` |
| Interaction patterns such as browsing or choosing a connection | `loom.motif`, `loom.motif.*` |
| Editing and Live integration | `loom.edit`, `loom.live` |

See [Studio](../../examples/studio/app.ec) for editable fields and
[Connections](../../examples/api-settings/settings.ec) for account selection.
[Layout](../../src/ec/ui/layout.ec) consumes the component descriptions.
The older `loom.desktop` WebView adapter depends on Wry. The native desktop
and editor use Loom independently of that adapter.
