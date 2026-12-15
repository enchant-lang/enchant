# One broker for every API

[Build and test a cached API read with Datom](read-harness.ec.org)

**Experimental transport for trusted local programs.** For permission design,
account selection and the Loom Settings demo, see [Connected apps](connected-apps.md).

A program should be able to say "GET /user on GitHub" and get an answer
without ever holding a GitHub token. On enchant-native, that is what
`ec api` does.

```clojure
(require '[gateway.client :as api])

(api/get :github "/user")
;=> {:status 200 :headers {…} :body {"login" "…"} :outcome :accepted}

(api/post :anthropic "/v1/messages"
          {:model "claude-sonnet-5-5" :max_tokens 64
           :messages [{:role "user" :content "hi"}]})

(api/call :stripe {:method :post :path "/v1/customers"
                   :body {"email" "a@b.c"} :encoding :form})
```

## Three steps, once

```sh
ec api serve                         # the broker; keep it up with: work serve ec-api -- ec api serve
ec api connect github                # paste a token; it is sealed, never echoed
ec api grant github ./app.ec         # let this program read GitHub
```

Run the program. If it asks for something it was not granted, the reply is
data that names the fix:

```clojure
{:error :not-granted
 :message "not granted: run  ec api grant github script:/home/you/app.ec --ops post"}
```

`ec api pending` lists every such refusal as a ready-to-paste command.

## Any SDK, no code changes

The same socket speaks HTTP. Point an SDK's base URL at a route and give it
any placeholder key; the broker drops it and attaches the real one:

```sh
ANTHROPIC_BASE_URL=http://127.0.0.1:18080/anthropic ANTHROPIC_API_KEY=ph:ec-api
curl --unix-socket $XDG_RUNTIME_DIR/enchant/api.sock http://x/github/user
```

The HTTP adapter streams binary replies and checks response bodies for known
secret strings across chunk boundaries. Response headers, transformed secrets
and short values require separate safeguards.

## Gateway policy subset

The `--policy FILE` option reads route upstreams, prefix paths, named APIs,
method restrictions, connection pools, UID grants and listener addresses.
HTTP requests support outgoing DLP. Native EDN requests skip that check.
The broker selects a usable pool entry and ignores an app's `:account` selector.
Use a separate route and a single connection for each test identity.

Ora's vault leases, provider recovery, accounting and interception remain in
its gateway. Keep managed workloads there. Policy reload relies on modification
timestamps. An unreadable policy prevents startup or disables routes on reload.
Empty path or API lists deny access. Omit restrictions to allow all paths. A UID route grant applies to every program of
that UID. Signed program grants add authority independently.

## Realm labels

The native `ec.broker/rpc` attaches a realm, tenant and entry file to its
own calls. Process metadata and these labels help identify cooperative local
programs. Treat them as diagnostics. The broker lacks independent proof of
the hosting runtime and tenant. Use the [host capability design](connected-apps-spec.md)
when strong application identity is required.

## What happens on a call

1. The program writes one EDN line to the broker's Unix socket.
2. The kernel says who connected (`SO_PEERCRED`, read by `auth.boundary.unix/peer!`).
   The broker reads `/proc` for the process's executable, the script it runs,
   and its systemd unit. Those are the program's ids:
   `script:/abs/app.ec`, `exe:/abs/bin/tool`, `unit:app.service`.
3. Each grant is a Biscuit token signed by the broker (`auth/issue`):
   `program("script:/abs/app.ec")`, `right("github", "get")`. The broker
   checks the caller's ids against it with `auth/authorize`. The token is
   the decision; the `.edn` around it is a label.
4. The credential comes out of `credential.store`'s sealed store
   (AES-256-GCM), and OAuth grants renew and write back through
   `integrations/access!`.
5. The broker makes the request (`ec.io.http/request!`) to the
   service's base URL plus the requested path, and replies with status,
   headers and body.

The broker replaces caller authorization and caches plaintext access values
for body scrubbing. The decision log records method and path without the
query or body. Keep sensitive values out of paths.

## Services

`ec api services` lists them. Built in: GitHub, GitLab, Anthropic, OpenAI,
Stripe, Slack, Cloudflare, Hugging Face, Google and Microsoft Graph.
The login helper uses Google endpoints. Microsoft sign-in needs a separate
provider adapter. Add private test services in `~/.local/state/enchant/api/services.edn`.

```clojure
{"linear"  {:base "https://api.linear.app" :auth :bearer}
 "mailgun" {:base "https://api.mailgun.net/v3" :auth :basic}
 "maps"    {:base "https://maps.googleapis.com" :auth {:query "key"}}
 "acme"    {:base "https://api.acme.dev" :auth {:header "x-acme-key"}
            :headers {"acme-version" "2"}}}
```

A spec needs an `https://` base and an `:auth`: `:bearer`, `:basic`
(`user:pass`), `{:header "name"}`, `{:query "param"}` or `:oauth2`.

## Grants

| Command | Effect |
|---|---|
| `ec api grant SVC ./app.ec` | GET only |
| `ec api grant SVC ./app.ec --ops get,post` | listed methods |
| `ec api grant SVC ./app.ec --ops '*'` | every method |
| `ec api grant SVC myapp.service` | a `work serve` / systemd service |
| `ec api grants`, `ec api revoke ID` | list, remove |
| `ec api id PID` | how the broker sees a running process |
| `ec api log [N]` | the last decisions |

Grant the script, not the interpreter: granting `exe:…/enchant-native`
grants every program it runs, and the CLI warns when you try.

## Where things live

```
~/.local/state/enchant/api/      (ENCHANT_API_HOME), 0700
  master.key                     derives the store key and the grant signing key
  credentials/<service>/*.grant  sealed credentials
  grants/<id>.edn                signed per-program grants
  services.edn                   your services
  audit.jsonl                    one JSON line per recorded decision
$XDG_RUNTIME_DIR/enchant/api.sock (ENCHANT_API_SOCK), 0600
```

Back up `master.key` with the credentials; without it they do not open.

## The boundary

Per-user mode runs as you. Processes with your privileges can access the
state directory. A separate OS user can protect files when correctly
configured, but file separation alone cannot verify app or realm identity.
Use dedicated directories for both state and sockets. The broker changes
the permissions of its socket directory.
