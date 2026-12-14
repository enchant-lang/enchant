# Pull a private Datom projection

Use one source writer and one dedicated follower per stream. The source
host reviews provider access and [publishes a relationship tick](read-harness.md#recover-a-private-projection).
The follower can replay the resulting edits. It has no authority to call
a provider, release rows to an app, spend a grant or take over the stream.

## Prepare the hosts

Build the relay with `nix build -j0 -L .#datom-relay` on a configured
remote builder. Install its `bin/datom-relay` on both hosts along with
the same Enchant release. Run the relay and Enchant as a dedicated
account on each host. Use a fresh, private runtime directory owned by
that account, such as a systemd `RuntimeDirectory` with mode `0700`.

Give each host its own TLS certificate, key and a single PEM certificate
for the authorized peer. The source certificate must match the name the
follower uses to connect. Keep the key readable only by its owner. The
relay expects an unattended key file. Deliver the peer certificate over
a trusted channel. Keep the listening address on a private network and
restrict access to the follower. A relay handles one request at a time.

On a dedicated probe relay, use `--exchange-ms 1000` to give each
accepted exchange a one-second I/O budget. The default is ten seconds.
All resolved addresses, the TLS handshake and frame transfer share
the same deadline. A quick refusal leaves time to try another address.
A stalled first address can consume the whole budget. Keep the caller's
timeout long enough for queueing and scheduling. Synchronous name
resolution can itself overrun the deadline. In that case the relay
skips the connection. Measure recovery from the first missed probe
through quorum approval and first delivery.

## Read a public count snapshot

For the [gateway example](../../examples/datom-live/gateways.ec), use
`--counts` on both relays and pin each gateway separately. The ALPN
identifier is `datom-counts/1`. Set `--stream` to the 64 lowercase hex
digits produced by the example's `count-id` for that office. Each
connection carries precisely one request, the digest followed by
`/snapshot` and a newline. The reply is a single base64 Enchant frame
of at most 16 KiB including its newline. The gateway checks the same
request before evaluating the release callback. The reader validates
the public slots and expiration. A clear is always authoritative.

Reserve a fresh endpoint and pin for each reviewed client, grant
lifetime and handoff. The digest identifies a route and conveys no
authorization. The fixture has one client and one transition per run.
Only use the [successor path](read-harness.md#follow-a-specific-handoff-without-process-information)
with a trusted replacement bound in advance. Keep ballots and private
provider data outside the browser.

The commands below use `appointments.1`, port 4043 and a runtime directory
named `/run/datom-relay`. Substitute your addresses and credential paths.

## Serve the live source

Use the writer's existing connection. Create the Unix listener once in
a supervised process outside any writer turn. Reserve the socket path
for this instance. The native listener removes an existing path when
binding. The host should log or count any returned error without logging
the private payload.

```clojure
(require '[datom.dbsp.transfer :as transfer])

(defn serve-projection! [source on-error]
  (let [[status listener] (ec.io.net/listen-unix "/run/datom-relay/source.sock" :line)]
    (when-not (= :ok status) (throw (ex-info "Listener unavailable" {})))
    (try
      (loop []
        (let [result (transfer/serve-once! source "appointments.1" listener)]
          (when (:error result) (on-error (:error result))))
        (recur))
      (finally (ec.io.net/close listener)))))
```

Start the source relay once the private socket exists.

```sh
datom-relay serve --host 10.0.0.1 --port 4043 --stream appointments.1 \
  --socket /run/datom-relay/source.sock \
  --cert /etc/datom/source.pem --key /etc/datom/source.key \
  --peer /etc/datom/follower.pem
```

## Pull from the follower

Start the follower relay. It owns a local socket and connects to the
source on demand. Keep staging data and keys outside any web root.

```sh
datom-relay pull --host source.internal --port 4043 --stream appointments.1 \
  --socket /run/datom-relay/pull.sock \
  --cert /etc/datom/follower.pem --key /etc/datom/follower.key \
  --peer /etc/datom/source.pem
```

Call `pull!` from the follower's supervised worker. A pull starts at
the synced local position. Each accepted change gets its own durable
receipt. The returned `:high` records the source position sampled for
this page. Hold the first floor fixed so continuous source activity
cannot keep a single catch-up attempt open indefinitely.

```clojure
(require '[datom.dbsp.replica :as replica]
         '[datom.dbsp.transfer :as transfer])

(defn catch-up! [follower]
  (let [stream "appointments.1"
        pull (fn [] (transfer/pull! follower stream "/run/datom-relay/pull.sock" 8))
        first-page (pull)
        floor (:high first-page)]
    (loop [page first-page remaining 15]
      (cond
        (>= (:position page) floor) (replica/recover follower stream floor)
        (or (zero? remaining) (<= (:position page) (:after page)))
        (throw (ex-info "Follower needs another catch-up attempt" {:floor floor}))
        :else (recur (pull) (dec remaining))))))
```

For a stronger application floor, obtain the required position from
the trusted host and pass it to `recover`. Stop on a history conflict,
an unverified stream or an unexpected reduction in source position.
On transport interruption, use bounded retries with backoff and start
from the follower's durable position. Verify the expected owner has
stopped before clearing a stale socket after an unclean exit.

## Limits and rotation

The protocol uses TLS 1.3, the application protocol `datom-projection/1`,
mutual certificate verification and exact leaf pins. Each exchange
reloads the configured files. To rotate, drain requests, replace matching
certificates, keys and peer pins, and verify a pull before resuming.
In-flight exchanges can still use the previous identity. Stop both
relays first if an immediate cutoff is required.

The local socket belongs to the trust boundary. Only the relay should
send network data to it. The relay permits one stream, a canonical offset
and a limit of 1 to 64 changes. Frames are bounded to 1 MiB including
base64 and the newline. Pages can shrink to fit. An oversized single
patch stops progress. Keep provider bodies in their authorized store and
publish small projected values. If an existing stream has an oversized
entry, reconcile and rebuild a new stream with a smaller projection.
Never skip the offending position.

## Deliver an outbox edit to a trusted replica

The optional `--edits` mode grants write access to a private replicated
attribute scope. Use a dedicated listener, port and pair of writer
identities. Keep it separate from provider credentials, read-only
followers and public API clients. Both ends must trust the peer to
supply Enchant terms. The endpoint digest selects the destination.
It cannot authenticate a caller.

1. Select an attribute plan, destination name and positive epoch from
   trusted membership. Compute `(exchange/edit-endpoint plan "west" 1)`
   with `datom.replica.exchange` aliased as `exchange`.
2. Run `(exchange/serve-edit! west plan "west" 1 listener)` once per
   connection in a supervised loop on West. Use the private Unix
   listener pattern above. Stop the old listener when retiring an epoch.
3. Configure both relay processes as above with `--edits`, the digest
   as `--stream`, and separate sockets. The `serve` role runs on West.
   The `pull` role exposes the client socket at the sender.
4. Use `(exchange/edit-client plan "west" 1 client-path)` for the
   destination's `:write` callback. Configure reads separately. Keep
   the routing client's membership, copy count and outbox intact.
   A timeout or disconnected caller can leave a committed edit at West.
   Retry the pending envelope, including the original predecessor.

The protocol is `datom-edits/1`. An encoded request can occupy up to
256 KiB and a receipt up to 512 bytes. A receipt must match the
destination, epoch, plan and full edit digest. Each success counts
for one configured domain. Choose domains that reflect independent
storage failures. The [lost reply example](../../examples/datom-live/lost-reply.ec)
uses two stores on one machine for a controlled rehearsal.
