# Optional native browser external port

This package is **excluded from ordinary Beam Lisp production releases**.
It lives outside `priv/` (the release source tree) and `runtime/extensions/*` (the automatic
NIF build scan). No core namespace imports it. Cargo's default feature set is
empty: a default build resolves no browser dependencies and produces no browser
executable. The root Beam Lisp flake does not reference this runtime.

An application opts in by adding this package's `bl/` directory to its source
path, explicitly requiring `browser.port`, building the executable with the
`native-browser` feature, and packaging its chosen runtime separately. Merely
requiring the namespace does not spawn a process, install software or download a
browser. Applications that do not import it have no browser client, executable,
compositor, VNC server or Chromium closure to ship. Browser applications must
package the external executable/dependencies explicitly; imports do not silently
install system tools. This is an external port, not a NIF or core application.

```sh
# Run from this package directory; opt in deliberately.
cargo build --release --locked --features native-browser
nix build .#runtime-wayland             # optional pinned dependency environment
# Add -p /absolute/path/to/runtime/browser-port/bl to your application's bl command.
```

Wayland is the default. The helper owns a private headless Sway compositor and
wayvnc stream, and runs regular headed Chromium with `--ozone-platform=wayland`.
Xwayland is disabled in the compositor config. It never attaches to or modifies
the user's compositor, display settings, sockets or environment. CPU rendering
(pixman) avoids depending on GPU access; the VNC rate is bounded at 30 fps and
captures damage rather than polling browser screenshots. This follows wayvnc's
[headless guidance](https://github.com/any1/wayvnc/blob/master/FAQ.md).

Chromium also uses software rendering (`--disable-gpu`) in this owned display.
A headless compositor can answer CDP while EGL initialization repeatedly fails;
that is not a working native frame stream. Recording must receive a real frame
before it reports that capture started.

Encoders use four threads; multiscreen input decoders use two per stream.
Completed actor tracks and their clock trims are saved before composition,
and private browsers are released before that final encode. A composition
failure therefore retains decodable tracks and provenance without keeping the
display processes alive.

`browser.page/fill!` supports writable text, number and civil-time controls.
Text uses trusted CDP insertion. Segmented date/time controls use the DOM value
setter and ordinary, untrusted `input`/`change` events: CDP text insertion does
not edit them. Invalid civil values restore the existing draft and refuse;
disabled or readonly controls are left untouched. This only edits form inputs.

`browser.page/key!` sends Enter's carriage-return text with its keydown, so a
focused button receives one trusted activation and a textarea receives a newline.
The keyup carries no text. Navigation keys and native select input use the same
key path.

X11 is an explicit compatibility choice, with no silent fallback:

For automation without a compositor or viewer, explicitly set
`displayBackend:"headless"`. This launches Chromium with `--headless=new` and
retains the same owned profile, CDP, clean-close and process cleanup contracts.
It requires only the Chromium executable; `display` and `vncSocket` in its launch
receipt are null. Wayland remains the default. Headless measurements and headed
compositor measurements should be recorded separately.

```sh
cargo build --release --locked --features native-browser,x11
nix build .#runtime-x11
# Supply displayBackend:"x11", xvfb and x11vnc paths when launching.
```

Neither runtime is a default Nix package. The development shell contains Rust
build tools only. Docker, Podman and NixOS are unnecessary. Set
`BL_BROWSER_ENABLED=0` to refuse new ports/launches before profile creation.
Existing browsers must still be stopped normally to save; the switch does not
kill processes or discard profiles. Disable the application import/package to
remove the entire feature from its production artifact.

## Protocol

Four-byte unsigned big-endian length followed by UTF-8 JSON; maximum 8 MiB.
Requests are serialized. Responses echo `id`, with `ok:true,result` or
`ok:false,error`. Malformed framing closes the helper; invalid JSON returns an
error. Diagnostics stay in private runtime files, not protocol stdout.

- `ping` reports protocol 1.
- `launch` takes absolute `profile`, `runtime`, `chromium` and `vnc` paths,
  bounded `width`/`height`, optional HTTP(S) `url`, and `displayBackend`.
  The default `wayland` requires `compositor` (Sway) and `vnc` (wayvnc).
  Explicit `x11` requires `xvfb` and `vnc` (x11vnc), plus the x11 build feature.
  Returns `pid`, loopback `cdp`, private `vncSocket`, `display`, `displayBackend`
  and `profile`. Consumers keep these capabilities private.
- `info` checks all owned processes.
- `cdp` takes Chromium's `method`, optional `params` and flattened `sessionId`.
  Unmatched events are consumed; this is not an event subscription API.
- `record-start` takes `targetId`, a new absolute MP4 `path`, even viewport
  `width`/`height`, `fps` (1–60, default 30) and an explicit `ffmpeg` executable.
  Optional `preset` is `veryfast` (the existing default) or `ultrafast`. The
  reply and recording receipt confirm `encoderPreset`. This changes encoder
  work and file size, while preserving the frame rate, canvas, CRF 18, native
  frame consumer and wall-clock pacing. Invalid presets refuse before media
  creation. Beam Lisp callers use `:record-preset`; an explicit preset must be
  acknowledged by the installed helper, preventing silent fallback to an older
  executable. Multiscreen `:compose-preset` remains an independent offline choice.
  A separate native CDP connection continuously consumes and acknowledges
  `Page.screencastFrame` events, including while the caller waits. A bounded
  latest-frame buffer feeds a wall-clock-paced encoder. Static content holds
  its real duration. No `Page.captureScreenshot` polling is involved.
- `record-info` reports elapsed capture time and actual incoming frame count;
  `record-stop` finalizes the movie and records frame timestamps/metadata in
  `.frames.jsonl` and capture statistics in `.recording.json`. Partial media
  stays unpublished as `.pending.mp4`. Stop/EOF also finalize an active take;
  abrupt helper death cannot acknowledge a completed movie.
- `stop` requests `Browser.close`, waits for a successful browser exit, reaps
  display/stream process groups, and acknowledges `saved` only on clean closure.
- `forget` deletes only a marked managed profile after acquiring its writer lock;
  symlinks and arbitrary directories are refused.

One helper owns a profile via an OS writer lock. Chromium writes its normal
user-data directory. `.bl-saved` records acknowledged clean closure; normal EOF
also attempts a clean stop. Abrupt loss keeps the profile for recovery and never
acknowledges a new save. No live JS heap survives reopening.

Profile/runtime directories are mode 0700. Wayland sockets and VNC's Unix socket
stay inside the private runtime directory; no TCP VNC listener exists. Explicit
X11 uses a random MIT cookie in mode-0600 Xauthority files and disables TCP X11.
CDP binds a random host-loopback port and is reachable by processes that can
access host loopback. This is trusted-workstation supervision with Chromium's
sandbox enabled, not tenant isolation. The embedder supplies viewer capability,
origin checks and human/agent input policy. There is no password-storage API.

## Beam Lisp

```clojure
(require '[browser.port :as browser])
(def p (browser/open "/absolute/path/to/bl-browser-port"))
(browser/request p {"op" "ping"})
;; launch with explicit runtime paths, then issue CDP operations on the same port
(browser/close p)
```

Keep the port in one supervised owner and serialize calls. Timeout closes the
port to prevent late-response reuse; do not silently retry uncertain mutations.
`close` requests stop before closing; callers needing a save acknowledgement use
an explicit `stop` request and inspect its result. Owner death is abrupt recovery.

For form submissions that redirect, use `browser.page/wait-url!` with a pure
URL predicate before `wait!` checks DOM readiness. It reads `Target.getTargetInfo`
through the browser process: renderer queries can block while navigation waits
for a slow HTTP response. The caller supplies its navigation deadline; native
transport limits remain unchanged. This barrier observes committed URLs and
does not certify same-URL reloads, DOM readiness or business success. Predicate
and protocol errors still propagate, and no submission is retried.

## Verification

```sh
python3 tests/packaging_test.py           # no Chromium, Nix or BEAM required
cargo test --locked --features native-browser
cargo test --locked --features native-browser,x11
BL_BROWSER_PORT=/absolute/path/to/bl-browser-port \
  /path/to/bl test -p "$PWD/bl" tests/port_test.bl tests/off_test.bl
# Headed tests additionally need CHROMIUM, SWAY, WAYVNC. For compatibility tests
# set BROWSER_DISPLAY_BACKEND=x11, XVFB and X11VNC instead.
```

The packaging gate asserts exclusion from the core build/release trees and
proves a default Cargo build has no dependencies or executable. Rust tests cover
framing; BEAM tests drive the real executable, headed CDP and clean profile close.
The Omega consumer adds real Wayland/X11 framebuffer/input, profile recovery,
viewer authorization, input gating, off-mode lazy imports and editor proof.
1Password account approval remains a human acceptance check.

## Scenario runner integration seam

`browser.page` wraps explicit native launch, navigation, awaited JavaScript,
bounded predicates, real CDP clicks, text input and PNG capture. It keeps the
flattened target/session ID on the owned page. Close each page in `finally`.
`click!` returns normalized content coordinates and retains the real gesture
for a film's cursor track. These namespaces are opt-in, like `browser.port`.

`browser.film/world` adapts one already-owned page to `scenario/run-world`.
Acts are `[:navigate url]`, `[:click selector]`, `[:fill selector text]`,
`[:eval script]` and `[:wait predicate]`. Claims receive `(page, ctx)` and
produce witnessed/refuted verdicts; each basis records a real PNG and its last
click. Feed the result to `scenario.runner.adapt` and author a presentation with
`scenario.film` (see `docs/scenarios/demo-films.md`). The world captures state
screens; it does not claim continuous video or multi-actor convergence.

Run the headed integration with `BL_BROWSER_PORT`, `CHROMIUM`, `SWAY` and
`WAYVNC` set to explicit executables:

```sh
./bin/bl test -p runtime/browser-port/bl runtime/browser-port/test/film_test.ec
```

`page/evaluate!` retains Chromium’s exception description in both the thrown
message and structured data. `wait!` propagates genuine predicate errors; a
readiness predicate must itself return false while its document is absent.

`page/record!`, `recording`, and `stop-recording!` expose the native continuous
recorder separately from `screenshot!`. `show-cursor!` opts into a visible
pointer driven only by trusted browser pointer/drag events: screencasts omit
the OS pointer. `drag!` dispatches real CDP input over elapsed time; it does not
dispatch synthetic DOM drag events or manufacture a film-only pointer path.
`runtime/browser-port/test/recording_test.ec` verifies animated frames arrive
without scenario actions/screenshots, trusted drag input, and a decodable movie.

Recording foregrounds the requested page, awaits two browser animation-frame callbacks and captures
its current surface before starting the recorder. That temporary image is
discarded; video still comes from the native frame stream. The start receipt
acknowledges `paintBeforeRecord`, and owned worlds check that acknowledgement
for each actor when explicitly requested. Callers that already own this paint
boundary can pass `:paint-before-record? false`; the option accepts only booleans.
`initial_paint_test.bl` checks static desktop/phone pages,
early refusal of invalid options and propagation to three actual recorders.

`browser.film/owned-worlds` opens independent actors, records each continuously,
and aligns their native takes into one horizontal video. Use ordered
`[[:actor page-options] ...]`, equal viewport heights, and narrated scenes with
`:capture :video`. `:basis :frames` retains reference PNGs separately;
`:basis :video` supplies the continuous source and measured elapsed time. See
the demo film documentation and `tests/multiscreen_test.bl` for the contract.

For long takes, `:compose-preset "ultrafast"` opts into a faster, larger
offline mosaic. The default remains `"veryfast"`. This changes only derived
composition encoding: native actor streams, their clocks, frame rate and
reference screenshots are unchanged. Curated film export has its own encoding.

Consumers that supply their own finished composition may set
`:compose-on-close? false` to skip the otherwise redundant full-width mosaic.
Normal close still finalizes every raw actor track, clock and browser release;
`recordings.json` reports `composition: deferred` and no completed `source`.
The caller owns the final video. Normal close composes by default; nonboolean
values are refused before launch.

For aborted actions, `:compose-on-dispose? false` retains complete raw actor
videos and clocks without encoding a mosaic during cleanup. Its receipt marks
composition `deferred` and has no joined source. Normal `:close!` still composes
all views; the default disposal behavior remains unchanged.

## Demo tests

`scenario.demo` combines normal scenario events with narrated scenes in one
source. `browser.film/owned-world` opens a page at execution time and provides
cleanup after successful runs and failed actions. Each `defdemo` is registered
with the ordinary test engine; tests capture evidence, and `BL_DEMO_EXPORT=1`
also produces a film. See [the executable two-demo literate file](../../examples/scenario/browser-demos.ec.org)
and [the demo API](../../docs/scenarios/demo-films.md).

Native clicks use a visible client-rectangle fragment and hit-test it before
pressing. A union bounding-box centre can land between wrapped link lines or
under another control. Scrolling waits for paint; the pointer still moves
through real input, and a changed/covered target is refused before mouse press.

Rejected DevTools calls name their method in the error and its `:method` data.
Parameters are excluded: a transport failure must be locatable without exposing
page data or credentials. Errors remain failures and are never retried.


`browser.page/navigate-document!` is an opt-in document-navigation barrier for
journeys that need an observable destination rather than a `Page.navigate`
protocol reply. It schedules one real `location.assign`, then observes the exact
requested HTTP(S) URL and a newly parsed document, including same-URL reloads.
It shares one timeout budget and never resubmits an uncertain navigation.
Redirects to another URL fail by default. When a journey expects a redirect,
name its exact arrival explicitly: `(page/navigate-document! page requested-url
30000 expected-url)`. The same deadline and new-document check apply; a different
arrival still fails, even if the old page already had the expected URL. The
result retains `requested-url`, the observed arrival `url`, and `redirected`.
The returned document may be `interactive`: complete resources and application
readiness require separate assertions.
`navigate!` retains its existing raw CDP behavior.
