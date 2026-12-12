# One broker for every API

A program should be able to say "GET /user on GitHub" and get an answer
without ever holding a GitHub token. On enchant-native, that is what
`ec api` does.

```clojure
(require '[ec.api :as api])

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

Replies stream back byte-exact (SSE, audio, uploads), with the broker's own
secrets scrubbed even when one is split across two chunks.

## A machine broker

`ec api serve --policy /etc/service-gateway/policy.edn` reads the
service-gateway's policy unchanged: routes (`:upstream`, prefix `:paths`,
exact named `:apis`, strict `:operations`, ordered `:pool`, `:dlp`), uid
grants (`:users`), listeners (`:listen {:unix :tcp :audit}`). Loopback TCP
callers are identified from `/proc/net/tcp`; every connection is served by
its own process, so one slow or failing caller never blocks the acceptor.
Editing the policy file takes effect on the next request.

A uid that holds a route in the policy may use it from any program. Signed
per-program grants (`ec api grant`) add narrower rights on top: a route for
one script, one `work serve` unit or one realm tenant.

## Realms say which program is asking

Inside enchant-native, `ec.api` calls go through the native `ec.broker/rpc`.
The runtime itself attaches which realm, tenant and entry file is running;
Enchant code cannot replace that statement. So one process hosting many
tenants gets one identity per tenant (`realm:<tenant>@<entry>`), and a grant
can name exactly one of them.

A realm statement is as strong as the realm's isolation. Give untrusted
tenants `{:caps {:net false}}`: they cannot open raw sockets or spawn
processes, and `ec.api` is their only way out.

## What happens on a call

1. The program writes one EDN line to the broker's Unix socket.
2. The kernel says who connected (`SO_PEERCRED`, read by `auth.unix/peer!`).
   The broker reads `/proc` for the process's executable, the script it runs,
   and its systemd unit. Those are the program's ids:
   `script:/abs/app.ec`, `exe:/abs/bin/tool`, `unit:app.service`.
3. Each grant is a Biscuit token signed by the broker (`auth/issue`):
   `program("script:/abs/app.ec")`, `right("github", "get")`. The broker
   checks the caller's ids against it with `auth/authorize`. The token is
   the decision; the `.edn` around it is a label.
4. The credential comes out of `credential.store`'s sealed store
   (AES-256-GCM), and OAuth grants renew and write back through
   `connector/access!`.
5. The broker makes the request (`connector.transport/request!`) to the
   service's base URL plus the requested path, and replies with status,
   headers and body.

The token exists only inside the broker, for one request. A caller cannot
send its own `Authorization`, cannot name another host, and the audit log
records the method and path, never the query string or the body.

## Services

`ec api services` lists them. Built in: GitHub, GitLab, Anthropic, OpenAI,
Stripe, Slack, Cloudflare, Hugging Face, Google (OAuth) and Microsoft Graph
(OAuth). Add your own in `~/.local/state/enchant/api/services.edn`:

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
  audit.log                      one EDN line per decision
$XDG_RUNTIME_DIR/enchant/api.sock (ENCHANT_API_SOCK), 0600
```

Back up `master.key` with the credentials; without it they do not open.

## The boundary

Per-user mode runs the broker as you. Programs never see tokens and cannot
call what they were not granted. A process of your own uid could still read
the state directory, so this contains mistakes and over-reach, not a hostile
program running as you.

For a hard boundary, run the same broker as its own system user: point
`ENCHANT_API_HOME` and `ENCHANT_API_SOCK` at directories that user owns, and
list the uids allowed to connect in `ENCHANT_API_ALLOW_UIDS`. The socket
then opens to those uids (each connection is still checked against the
kernel's peer credentials), callers cannot read the store, and a grant is the
only way in. Another user's program gets ids scoped by uid —
`uid1000:script:/home/a/app.ec` — so a shared binary is one program per user.
The broker reads callers' `/proc/<pid>/exe`, which across uids needs root or
`CAP_SYS_PTRACE`; without it, a caller is known by its script (absolute
paths) and its systemd unit.
