# Try Connected apps

**Working desktop and Station integration** · [Manage keys and Google sign-in](../../docs/connectors/connections.md). This preview uses sample data.

The personal and managed views share one Enchant app. [Settings](settings.ec) uses Loom motifs and parts with Loom paint. Each tab receives its own demo scope. Account identities and upstream responses are fictional.

```sh
# Run from the branch root. The server listens on loopback.
PORT=43712 examples/api-settings/serve
# Open http://127.0.0.1:43712/
# Or use the native desktop surface
examples/api-settings/desktop
```

1. Open **Google Calendar → Review**. Choose a calendar, allow one use and press **Try it now**. The result shows exactly what Daybook sees.
2. Go back to **Connections**. Open **GitHub → Connect** to simulate a linked account. The permission request is a separate decision.
3. Try **OpenAI → Add key → Use sample key**. Manage the saved key to remove it. The preview has no text box for secrets.
4. Choose **Weather → Suggest** to request a missing service. Check **History** for your decisions.
5. Switch to **Ora Hub** to try approval and withdrawal. **Personal** returns to your separate decisions. **Reset** clears both views.

The web target uses the shared portable renderer. The browser sends clicks for visible server-issued actions. The app uses Datom decisions and scoped observations for installed operations. Suggestions and the last 50 activity rows are temporary view data. Reset starts a new scope. Closing a tab does not purge the in-memory database. Restart the demo service to clear all of its data.

## Run the Enchant demo

From the root of `feat/ec-api-substrate`, use a matching native build. Pin the checkout's core, especially when your shell exports a core from an installed Enchant release.

```sh
root="$PWD"
export ENCHANT_CORE_BL="$root/runtime/bootstrap/core.ec"
(cd /tmp && "$root/bin/ec" api settings --demo)
(cd /tmp && "$root/bin/ec" api settings --demo --managed)
```

The neutral working directory keeps the checkout's `examples/errors.ec` out of the demo module search path. The terminal opens Daybook. Try `once`, `run`, `history`, `quit` or the managed sequence `ask`, `approve`, `run`, `revoke`, `history`, `quit`. The demo operator can simulate multiple roles. A real client would receive the actions of one authenticated role.

## Add a fixture

In the native REPL, use the host-side prototype API. The application supplies only the three fields of `request`. The trusted test harness supplies the host, role and executor.

```clojure
(require '[integrations.preview :as a] '[workbench.settings.demo :as demo] '[datom :as d])
(def example (demo/fixture :personal (first demo/examples)))
(def host (:host example))
(def request (:request example))
(def ledger (a/open-ledger))
(a/need (d/db ledger) host request)
;; => {:status :needs-consent :action :open-settings}
(def plan (a/prepare host request))
(defn ticket [] (:expected (a/view (d/db ledger) plan)))
(a/apply! ledger plan (ticket) :owner :once)
(a/run! ledger host request (ticket) demo/answer 100)
;; => {:ok "Free from 2 to 3 pm" :revision 2}
(a/history (d/db ledger) plan)
;; => [[1 :once :owner :once] [2 :spent :app :run]]
```

See [the weather fixture](../../tests/ec/api/access_test.ec) for a service added with a Veritas resource domain, a result domain, an account and a trusted function. The example intentionally uses small complete domains. It rejects writes and unsupported domains. Readiness is pure. An unknown operation returns a suggestion action.

## Build and verify

```sh
export ENCHANT_CORE_BL="$PWD/runtime/bootstrap/core.ec"
./bin/ec test tests/ec/ui/portable_browse_test.ec
./bin/ec test tests/ec/api
./bin/ec gate packages/integrations/src/integrations/preview.ec packages/gateway/src/gateway/demo.ec
./bin/ec verify --deep packages/integrations/src/integrations/preview.ec packages/gateway/src/gateway/demo.ec
# Optional browser check with Playwright installed and Chromium on PATH
CHROMIUM="$(command -v chromium)" node examples/api-settings/check.cjs
```

Hosted mode sets `:web-clicks #{:settings}` and disables HTTP evaluation. The optional Playwright test accepts `SETTINGS_URL` for a deployed fixture. The simulated administrator controls belong only to the demo. A real Station installation needs authenticated server-side roles and a separate control capability.

## Scope

The Enchant demo runs one writer against an in-memory Datom connection. Each accepted transition creates a revision. Its scope includes the installed operation revision, user, workspace, app, selected resource and account incarnation. The demo conservatively keys observations by admission revision and uses a 60-second freshness window. Raw database handles stay inside the test harness. This is a sequential model. It offers no interprocess isolation, durable compare-and-set or real revocation service.

The [architecture](../../docs/connectors/connected-apps.md), [specification](../../docs/connectors/connected-apps-spec.md) [Workstation pilot](../../docs/connectors/connected-apps-station.md) and [plan](../../docs/connectors/connected-apps-plan.md) cover production deployment. The current broker and the Loom demo are separate. No live credential store, gateway, Station workspace or OAuth provider is involved.
