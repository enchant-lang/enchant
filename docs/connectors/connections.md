# Connections on Linux

[Build and test a cached API read with Datom](read-harness.ec.org)

Open **Enchant Connections** with `ec api settings`. The desktop surface uses Loom parts, motifs and Loom paint. It needs Wayland, Zenity for masked entry and file selection, and xdg-open for Google. To use this checkout with a matching native build on NixOS, run from the repository root.

```sh
nix develop .#connections --command bash -c 'export ENCHANT_CORE="$PWD/runtime/bootstrap/core.ec"; exec ./bin/ec api settings'
```

## Device vault on a development checkout

Choose GitHub or OpenAI and click **Add key**. Check the destination before entering the key. For another bearer API, choose **Add service** and type its domain. The broker sends requests to that HTTPS origin. Providers with other authentication schemes need a catalog entry. Saved means stored, and the first request tests whether the provider accepts the credential.

Choose **Google Calendar** for availability. Until Enchant has a distributed desktop registration, choose the downloaded Google desktop client JSON once. An installer can also run `ec api register google FILE`. The importer accepts the installed client ID and secret, ignores endpoints in the file, and leaves the original file in place. Sign-in uses the system browser, a random state, PKCE and a loopback callback. Saving requires a refresh token and the calendar.freebusy scope alone. The credential is retained separately from the registration. The window waits during sign-in. The CLI still accepts explicit legacy `--env FILE` for Google.

Run `ec api serve` for apps. The existing `ec api grant` command signs a Biscuit for a program and HTTP methods. Review and revoke these grants on each service. Reconnecting keeps grants. Disconnect removes the device credential and the displayed grants. Revoke upstream at the provider for full cancellation. Existing aliases, pooled routes, and system policy require separate review.

The development vault encrypts records using a key derived from a file under the user's private state directory. An unsandboxed process running as that same user can access the master file. Production isolation still needs a protected credential owner and enforced app identities. The [operation consent prototype](connected-apps.md) demonstrates a finer permission model. Its Datom decisions do not issue live grants.

## Isolated laptop and Workstation

The standalone NixOS module in the Workstation repository, `nix/connections.nix`, installs a desktop launcher and moves credential ownership to a dedicated service account. It selects the Station backend for `ec api settings` and `ec api serve`. On full Workstation use `work keys settings` and `ec api serve --station`. Install the vault, gateway and native Enchant build together. See `vault/CONNECTIONS.md` in Workstation for activation and rollback. Previously stored device keys stay in their existing location.

The operator supplies Google's desktop registration once through systemd. Users sign in in the browser. The vault receives a one-use code and verifier, exchanges them, stores the grant encrypted and refreshes access. The broker service `google` uses the `google-calendar` personal slot and only permits POST to `/calendar/v3/freeBusy` at the gateway. The existing Station provider `google` is a separate Gemini key. The browser must reach the listener on the machine running Settings.

The native client uses the fixed Station Unix socket. The vault derives the actor from the peer and lists provider, upstream, version and status for that actor's personal `enchant` slot. Changes require a matching upstream and version. The server constructs the owner and slug, ignores caller-supplied sharing and default flags and returns a boolean on success. The version is local to the credential lifetime and resets on deletion. Refresh the screen if another session made changes.

A gateway client supplies `ph:PROVIDER:personal:enchant` in its usual key header. The gateway uses the dedicated `resolve_personal` RPC so a missing personal key cannot select a shared key. Ordinary Station placeholders retain their existing behavior. The Enchant broker checks program grants before forwarding a reference. Direct gateway clients are subject to Station's user-level policy. Preventing same-user apps from bypassing the broker requires restricting their access to the gateway. Program grants remain local. If you switch broker backends, review existing grants first. Existing keys and defaults are untouched unless you explicitly replace that same personal slot.

The [tailnet preview](../../examples/api-settings/README.md) is fictional. Keep real credentials in the native surface.
