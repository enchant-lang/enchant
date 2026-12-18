# How IEx / Erlang edit a line, and what Enchant's `ec repl` should copy

Research notes (agent "researcher"). No repo source was changed.

## 0. Sources read (exact versions)

| Component | Version | Path read |
|---|---|---|
| Erlang/OTP | 28.5.0.7 (nixpkgs `erlang`, `releases/*/OTP_VERSION`) | `/nix/store/qlclzl3234h2jwjpvy2gs72vzq2g6wkw-erlang-28.5.0.7/lib/erlang/lib/` |
| stdlib | 7.3.0.3 | `stdlib-7.3.0.3/src/edlin.erl` (908 lines), `edlin_key.erl` (392 lines) |
| kernel | 10.6.3.4 | `kernel-10.6.3.4/src/group.erl` (1427), `user_drv.erl` (1101), `prim_tty.erl` (1547), `group_history.erl` (454) |
| C NIF (raw mode) | tag `OTP-28.5.0.7` | `https://raw.githubusercontent.com/erlang/otp/OTP-28.5.0.7/erts/emulator/nifs/common/prim_tty_nif.c` (1180 lines; not shipped in the nix output) |
| Elixir | 1.18.5 (compiled with OTP 28) | `/nix/store/pp8kbll8n2778kdm3b3bihjj3nnrrvh3-elixir-1.18.5/lib/elixir/lib/iex/lib/iex/server.ex` |
| Enchant | branch `feat/repl-line-editing`, HEAD `068b05efd` | `packages/dev/src/repl/terminal.ec`, `runtime/src/host_ec.rs`, `runtime/src/os_ec.rs`, `runtime/Cargo.toml` |

Below, `stdlib/` and `kernel/` mean the two `src` folders above.

## 1. The terms, in plain words

- **Line discipline**: a small piece of the operating system kernel that sits between the keyboard and the program. By default it collects what you type, lets you fix it with Backspace, echoes it on screen, and only hands the finished line to the program when you press Enter.
- **Canonical (cooked) mode**: that default behaviour. The program sees nothing until Enter. Arrow keys are not understood. The kernel just echoes their bytes, so you see `^[[A`. This is what `ec.io/read-line` uses today.
- **Raw (non-canonical) mode**: the program asks the kernel to stop collecting and echoing (flags `ICANON` and `ECHO` off). Every key press reaches the program at once, as bytes. The program then has to draw everything itself.
- **termios**: the C structure and the calls (`tcgetattr` reads it, `tcsetattr` writes it) used to switch between these modes. You save the original settings and restore them when you are done.
- **ANSI / VT100 escape sequences**: byte strings that start with ESC (byte `0x1b`, written `\e` or `^[`). Keys send them *to* the program (Up arrow is `\e[A`). The program sends them *to* the terminal to move the cursor (`\e[C` = one column right) or erase (`\e[K` = erase to end of line, `\e[J` = erase to end of screen). **CSI** ("Control Sequence Introducer") is the `\e[` prefix.
- **Control characters**: Ctrl+letter sends the letter's code minus 64. Ctrl-A = `0x01`, Ctrl-C = `0x03`, Ctrl-D = `0x04`, and so on. Backspace usually sends DEL `0x7f`, and sometimes Ctrl-H `0x08`.
- **Line editor**: the code that, in raw mode, keeps a buffer plus a cursor position, applies each key to them, and redraws the line.
- **History ring / list**: the earlier lines you entered. Up and Down walk through them. "Ring" means it has a fixed size and the oldest entries drop off.
- **readline / libedit / linenoise**: ready-made line-editor libraries. GNU readline is big and GPL-licensed. libedit is the BSD equivalent. linenoise is a tiny one (about 1000 lines of C) that redraws the whole line on every key. Rust has the same idea in crates such as `rustyline` and `reedline`. OTP does *not* use any of these. It has its own editor, `edlin`, written in Erlang.

## 2. The OTP architecture (OTP 26+)

```
keyboard -> prim_tty (raw mode, reader) -> user_drv -> group (per shell) -> edlin (pure editor)
                                                             ^  io_request {get_until, Prompt, ...}
IEx.Server --------------------------------------------------+
screen   <- prim_tty (turns requests into escape sequences) <- user_drv <- group (driver requests)
```

The key point is that **edlin is pure**. It takes characters plus a continuation (its state) and returns a new continuation plus a list of *abstract drawing requests* (`{insert_chars, ...}`, `{move_rel, N}`, `{delete_chars, N}`, `delete_line`, `redraw_prompt`, `new_prompt`). Only `prim_tty` knows the escape bytes. Enchant can copy this split: a pure editor and decoder in `.ec`, plus a thin writer.

### 2.1 Raw mode switch — `prim_tty_nif.c`, `tty_init_nif` (lines ~985–1021)

```c
/* Turn canonical (line mode) off. */
tty->tty_smode.c_iflag &= ~ICRNL;
tty->tty_smode.c_lflag &= ~ICANON;
tty->tty_smode.c_oflag &= ~OPOST;
tty->tty_smode.c_cc[VMIN] = 1;
tty->tty_smode.c_cc[VTIME] = 0;
...
/* Turn echo off. */
tty->tty_smode.c_lflag &= ~ECHO;
...
if (tcsetattr(tty->ofd, TCSANOW, &tty->tty_smode) < 0) {
```
What it does: it saves the original settings (`tty_rmode`, read by `tcgetattr` at line 895) and turns off line mode, echo, CR-to-NL translation and output post-processing. `VMIN=1, VTIME=0` means "a read returns as soon as one byte is available". `ISIG` is **not** cleared, so the kernel still turns Ctrl-C into a SIGINT signal. The original settings come back in `tty_monitor_down` (line 1127: `tcsetattr(tty->ifd, TCSANOW, &tty->tty_rmode)`) when the owning process dies. Because OTP clears `OPOST`, it must itself write `\r\n` wherever it means a newline. Enchant should keep `OPOST` on to avoid that work (see §5).

### 2.2 When to use raw mode — `kernel/user_drv.erl`, `init/1` (lines 171–201)

```erlang
IsTTY = prim_tty:isatty(stdin) =:= true andalso prim_tty:isatty(stdout) =:= true,
...
    IsTTY, StartShell ->
        TTYState = prim_tty:init(#{ input => raw, output => cooked }),
...
catch error:enotsup ->
        %% ... probably because TERM=dumb was set.
        CatchTTYState = prim_tty:init(#{ input => cooked, output => raw }),
```
What it does: OTP uses raw mode with the editor **only when both stdin and stdout are terminals**. Otherwise (piped input, `TERM=dumb`, Emacs buffer) it falls back to cooked mode and a "dumb" reader (`group.erl` `get_line_dumb` / `edit_line_dumb`, lines 1119–1199). That reader prints the prompt once and reads up to `\n` (with `\r\n` and lone `\r` both accepted as Enter).

### 2.3 Key decoding — `stdlib/edlin_key.erl`, `get_valid_escape_key/2` (lines ~38–130)

```erlang
get_valid_escape_key([C|Rest], none) ->
    case C of
        $\e -> get_valid_escape_key(Rest,meta);
        C when $\^@ =< C, C =< $\^_; C =:= $\^? -> {key, [C], Rest};
        _ -> {insert, C, Rest}
    end;
get_valid_escape_key([C|Rest], meta) ->
    case C of
        $\e -> get_valid_escape_key(Rest, meta_meta);
        $O -> get_valid_escape_key(Rest, meta_o);
        $[ -> get_valid_escape_key(Rest, meta_left_sq_bracket);
        _ when $! =< C, C =< $~ -> get_valid_escape_key(Rest, {finished, "\e"++[C]});
        ...
get_valid_escape_key([C|Rest], meta_left_sq_bracket) ->
    case C of
        _ when $0 =< C, C =< $9 -> get_valid_escape_key(Rest, {csi, [C]});
        _ when $a =< C, C =< $z; $A =< C, C =< $Z -> get_valid_escape_key(Rest, {finished, "\e["++[C]});
```
What it does: it is a small state machine over the input characters. It returns one of these:
- `{insert, Char, Rest}` for a printable character.
- `{key, Seq, Rest}` for a control byte or a complete escape sequence (`\eX`, `\eOX`, `\e[X`, or `\e[` digits/`;` ending in `~` or a letter).
- `{escape_prefix, State}` when the input ends in the middle of a sequence. edlin keeps that state and finishes the sequence on the next read.
- `{invalid, Seq, Rest}`, which edlin silently drops (`edlin.erl` line ~317).

`Seq` is then looked up in the keymap `normal_map()` (lines 198–301). Unknown sequences map to `default => none`, meaning "ignore".

### 2.4 The editor — `stdlib/edlin.erl`

State: `{line, Prompt, {LinesBefore, {Bef, Aft}, LinesAfter}, Mode}`. `Bef` is the text before the cursor, stored *reversed*, and `Aft` is the text after it (a "gap buffer" built from two lists). The cursor is the boundary between them.

`start/1,2` (lines 237–251). The editor, not the caller, emits the prompt:
```erlang
start(Pbs, EditState) ->
    {more_chars,{line,Pbs,{[],{[],[]},[]},EditState},[new_prompt, {insert_chars,unicode,Pbs}]}.
```
`edit/5` (lines 306–420): it decodes the input, looks up the action, and either applies `do_op/3` or returns control to `group` for history, search and similar. Enter:
```erlang
new_line_finish ->
    % Move to end
    {{LB1,{Bef1,[]},[]}, Rs1} = do_op(end_of_expression, MultiLine, Rs0),
    {done, {[lists:reverse(Bef1)|LB1],{[],[]},[]}, Cs, reverse(Rs1, [{insert_chars, unicode, "\n"}])};
```
So when you press Enter the editor writes the newline itself. The next prompt therefore starts on a fresh line, even for an empty input.

Basic operations, `do_op/3` (lines 426–640):
```erlang
do_op({insert,C}, {LB,{[], Aft},LA}, Rs) ->
    {{LB,{[C],Aft},LA},[{insert_chars, unicode,[C]}|Rs]};
do_op(forward_delete_char, {LB,{Bef, [GC|Aft]},LA}, Rs) ->
    {{LB, {Bef,Aft}, LA},[{delete_chars,gc_len(GC)}|Rs]};
do_op(backward_delete_char, {LB,{[GC|Bef], Aft},LA}, Rs) ->
    {redraw, {LB, {Bef,Aft}, LA},[{delete_chars,-gc_len(GC)}|Rs]};
do_op(forward_char, {LB,{Bef, [C|Aft]},LA}, Rs) ->
    {{LB,{[C|Bef],Aft},LA},[{move_rel,gc_len(C)}|Rs]};
do_op(backward_char, {LB,{[C|Bef], Aft},LA}, Rs) ->
    {{LB, {Bef,[C|Aft]}, LA},[{move_rel,-gc_len(C)}|Rs]};
do_op(beginning_of_line, {LB,{[_|_]=Bef, Aft},LA}, Rs) ->
    {{LB, {[],reverse(Bef, Aft)}, LA},[{move_rel,-(cp_len(Bef))}|Rs]};
do_op(end_of_line, {LB,{Bef, [_|_]=Aft},LA}, Rs) ->
    {{LB, {reverse(Aft, Bef),[]}, LA},[{move_rel,cp_len(Aft)}|Rs]};
```
When an operation cannot apply (for example Left at column 0), no clause matches the "move" case. The catch-all clause leaves the line unchanged. Positions are counted in **grapheme clusters** (what a user sees as one character), not bytes.

Redraw helpers (lines 823–866):
```erlang
erase_line() -> [delete_line].
redraw(Pbs, {_,{_,_},_}=L, Rs) ->
    [{redraw_prompt, Pbs, multi_line_prompt(Pbs), L} |Rs].
```

### 2.5 Prompt, history and redraw — `kernel/group.erl`

`get_line_edlin/6` (lines 827–839) starts edlin **with the prompt from the I/O request** and sends edlin's drawing requests to the driver:
```erlang
get_line_edlin(Chars, Pbs, undefined, Lines, Encoding,
               #state{ driver = Drv, line_history = History, ...}) ->
    {more_chars,Cont1,Rs} = case Lines of
                                [] -> edlin:start(Pbs);
                                _ -> edlin:start(Pbs, Lines)
                            end,
    send_drv_reqs(Drv, Rs),
    get_line_edlin(edlin:edit_line(Chars, Cont1), Drv, #get_line_edlin_state{
                                                          history = new_stack(History), ...
```
History up (lines 869–886). The current draft is saved, then the line is erased and redrawn with the same prompt:
```erlang
get_line_edlin({history_up,Cs,{_,_,_,Mode0}=Cont,Rs}, Drv, State) ->
    send_drv_reqs(Drv, Rs),
    case up_stack(save_line(State#get_line_edlin_state.history, edlin:current_line(Cont))) of
        {none,_Ls} ->
            send_drv(Drv, beep),
            get_line_edlin(edlin:edit_line(Cs, Cont), Drv, State);
        {Lcs,Ls} ->
            send_drv_reqs(Drv, edlin:erase_line()),
            {more_chars,{A,B,C,_},Nrs} = edlin:start(edlin:prompt(Cont)),
            ...
            get_line_edlin(edlin:edit_line1(string:to_graphemes(lists:sublist(Lcs, 1, length(Lcs)-1)), Ncont), ...
```
The history "stack" (lines 1217–1236) is a zipper, meaning a list split at the current position: `{stack, Up, Current, Down}`.
```erlang
new_stack(Ls) -> {stack,Ls,{},[]}.
up_stack({stack,[L|U],{},D}) -> {L,{stack,U,L,D}};
up_stack({stack,[],{},D})    -> {none,{stack,[],{},D}};
up_stack({stack,U,C,D})      -> up_stack({stack,U,{},[C|D]}).
save_line({stack, U, {}, []}, Line) -> {stack, U, {}, [Line]};
save_line({stack, U, _L, D}, Line)  -> {stack, U, Line, D}.
```
`save_line` stores whatever is being edited. If you press Down after going past the newest entry, you get back your unfinished draft, and an edited history entry keeps its edit while you browse. At either end, OTP **beeps** and leaves the line unchanged.

Adding to history (lines 1273–1284). Blank lines and an exact repeat of the latest entry are skipped. The list is newest-first. `group_history` (`kernel/group_history.erl`, `load/0` line 48, `add/1` line 107) also persists it to disk when `kernel shell_history` is `enabled`. It is `disabled` by default (line 33).
```erlang
save_line_buffer("\n", Lines) -> Lines;
save_line_buffer(Line, [Line|_Lines]=Lines) -> Lines;
save_line_buffer(Line, Lines) -> ... group_history:add(Line) ..., [Line|Lines].
```
History is saved only for *complete* expressions (`xterm/3` data clause, lines 391–430, `{stop, Result, Rest}` branch). At the same point the finished input is redrawn (`redraw_prompt` + `new_prompt`).

Output arriving while you are typing (`prim_tty.erl` `handle_request(_, {putc, Binary})`, lines ~801–845). If a prompt or line is on screen, it is deleted (`delete_line`), the output is printed above it, and the prompt plus buffer are redrawn (`redraw_prompt_pre_deleted`). The prompt is never left half-overwritten.

`delete_line` in the driver (`prim_tty.erl` lines 776–783) moves the cursor to the start of the prompt and sends `delete_after_cursor`, which defaults to `\e[J` (line 164).

### 2.6 Ctrl-C and EOF — `kernel/user_drv.erl` and `group.erl`

`user_drv.erl` `server(info, {ReadHandle,{data,...}})` (lines ~455–472) scans incoming bytes for `^G` (job-control menu) and `^C`. On `^C` it calls `exit(CurrentGroup, interrupt)`. Then `group.erl` lines 507–513 turn that into the I/O reply `{error, interrupted}` if an input request is pending:
```erlang
handle_info(_State, {'EXIT', Drv, interrupt}, #state{ driver = Drv }  = Data) ->
    ...
    io_reply(Data, {error, interrupted}),
```
(In a local terminal `ISIG` is still on, so the kernel also raises SIGINT, which the BEAM handles with its own BREAK menu. The byte scan matters when `^C` arrives as data, for example over ssh/remote shells.)

**Ctrl-D in edlin is *not* EOF.** It is `forward_delete_char` (`edlin_key.erl` line 213), and on an empty line it does nothing. EOF reaches the shell only when the input stream really closes (`user_drv` `server(info, {ReadHandle,eof}, ...)` at line 474 leads to `group` `{Drv, eof}` at line 462). In the dumb (cooked) path, `edit_line_dumb(eof, [], _) -> eof` (line 1180).

## 3. Elixir side — how IEx asks for a line

`iex/server.ex`, `loop/5` (line 120) and `io_get/1` (lines 354–364):
```elixir
defp loop(state, status, evaluator, evaluator_ref, input) do
  :io.setopts(expand_fun: state.expand_fun)
  input = input || io_get(prompt(status, state.prefix, state.counter))
  wait_input(state, evaluator, evaluator_ref, input)
end

defp io_get(prompt) do
  gl = Process.group_leader()
  ref = Process.monitor(gl)
  command = {:get_until, :unicode, prompt, __MODULE__, :__parse__, []}
  send(gl, {:io_request, self(), ref, command})
  ref
end
```
**IEx never prints its prompt.** It sends the prompt *inside* the input request (`{get_until, Encoding, Prompt, M, F, A}`) to its group leader (`group.erl`). `group.erl` `xterm(input_request, ...)` (lines 366–375) converts it to `prompt_bytes`, and `edlin:start(Pbs)` draws it. Because the editor owns the prompt, it can erase and redraw prompt + buffer whenever it needs to (history, Ctrl-L, background output). A prompt printed separately by the caller would be invisible to it.

The continuation prompt (`...(1)>`) comes from the same function: `prompt/3` (lines 366–381) picks `:continuation_prompt` when the status is `:incomplete`.

`wait_input/4` (lines 126–155) handles the replies:
- `code` (a binary) → evaluate.
- `:eof` → halt or stop the evaluator.
- `{:error, :interrupted}` → print `** (EXIT) interrupted` and loop with a fresh prompt (`parser_state: ""`, which discards the partial multi-line input).

`IEx.History` (`iex/history.ex`) is the *result* history used by `v(n)`. It is not line history. Line history is entirely OTP's (`group` + `group_history`).

## 4. Key table (OTP 28 `edlin_key.erl` `normal_map/0`, lines 198–301)

| Key | Bytes received (hex) | edlin action | Proposed Enchant event |
|---|---|---|---|
| Left | `\e[D` (1b 5b 44), `\eOD` (1b 4f 44) | backward_char | `:left` |
| Ctrl-B | `0x02` | backward_char | `:left` |
| Right | `\e[C` (1b 5b 43), `\eOC` | forward_char | `:right` |
| Ctrl-F | `0x06` | forward_char | `:right` |
| Up | `\e[A` (1b 5b 41), `\eOA` | history_up | `:up` |
| Ctrl-P | `0x10` | history_up | `:up` |
| Down | `\e[B` (1b 5b 42), `\eOB` | history_down | `:down` |
| Ctrl-N | `0x0e` | history_down | `:down` |
| Home | `\e[H`, `\eOH` | beginning_of_line | `:home` |
| Ctrl-A | `0x01` | beginning_of_line | `:home` |
| End | `\e[F`, `\eOF` | end_of_line | `:end` |
| Ctrl-E | `0x05` | end_of_line | `:end` |
| Backspace | `0x7f` (DEL), `0x08` (Ctrl-H) | backward_delete_char | `:backspace` |
| Delete | `\e[3~` (1b 5b 33 7e) | forward_delete_char | `:delete` |
| Ctrl-D | `0x04` | forward_delete_char (never EOF) | `:eof` if buffer empty, else `:delete` (decided in `apply-key`, see §6) |
| Ctrl-C | `0x03` | handled in user_drv → `{error, interrupted}` | `:interrupt` |
| Enter | `\r` (0x0d) or `\n` (0x0a) | new_line_finish | `:enter` |
| Ctrl-L | `0x0c` | clear (screen) | optional `:clear` |
| Ctrl-K / Ctrl-U / Ctrl-W | `0x0b` / `0x15` / `0x17` | kill_line / backward_kill_line / backward_kill_word | optional, later |
| Alt-Enter | `\e\r`, `\e\n` | new_line (insert newline, don't submit) | optional, later |

Not in OTP's map, but sent by common terminals (tmux/screen/rxvt/linux console). Adding these to Enchant is cheap: Home `\e[1~`, `\e[7~`; End `\e[4~`, `\e[8~`. Also treat `\r\n` as **one** Enter (as `edit_line_dumb` does at group.erl line 1186). In raw mode with `ICRNL` cleared, Enter arrives as `\r`. With `ICRNL` left on it arrives as `\n`.

## 5. Recommendation for Enchant

### 5.1 What the user saw, explained
- `ATTAAT[BR`: the terminal is in cooked mode, so arrow keys (`\e[A` ...) are echoed by the kernel and passed through as text. Nothing in Enchant decodes them.
- `user=> user=> user=>` on one line: `terminal.ec` prints the prompt with `print` and *separately* calls `ec.io/read-line`, so nothing owns "where the cursor is". In plain cooked mode the Enter echo normally provides the newline, so this pile-up suggests that the newline echo is missing in the user's terminal. *Not verified*: possible causes are terminal state left non-canonical or no-echo by another program, or the realm/daemon path. The test-writer should reproduce. The OTP-style fix removes the problem either way: the editor writes the prompt itself (`edlin:start`) and writes the newline on Enter (`new_line_finish` → `{insert_chars, "\n"}`), so the next prompt always starts on a fresh line.

### 5.2 Existing dependencies
`runtime/Cargo.toml` `[dependencies]` contains only `datom_datalog` and `datom_vector` (path crates). **There is no `libc`, `nix`, `crossterm`, `termios`, `rustyline` or `reedline`.** The runtime instead hand-declares libc functions in `extern "C"` blocks. See `runtime/src/os_ec.rs` lines 84–110, which already has `read`, `poll`, `fcntl` and `ioctl`. Follow that pattern rather than adding a crate. The runtime does not use `isatty`/`IsTerminal` anywhere today. `std::io::IsTerminal` (stable Rust 1.70) needs no dependency.

### 5.3 Minimal host primitives (Rust, `runtime/src/host_ec.rs`, next to `ec.io/read-line` at ~7779)
1. `ec.io/tty?` → `true` only when **both** stdin and stdout are terminals (`std::io::stdin().is_terminal() && std::io::stdout().is_terminal()`), as in `user_drv.erl` line 171.
2. `ec.io/raw-mode!` with `true`/`false`. On `true`: `tcgetattr(0)`, save the original once (in a static), copy it, clear `ICANON | ECHO | ISIG | IEXTEN` in `c_lflag` and `ICRNL | IXON` in `c_iflag`, set `VMIN=1, VTIME=0`, then `tcsetattr(0, TCSANOW)`. **Keep `OPOST` on** (unlike OTP), so `println` output during eval still turns `\n` into `\r\n`. On `false`: restore the saved settings. Clearing `ISIG` makes Ctrl-C arrive as byte `0x03` while editing. Since raw mode is on only while reading a line, Ctrl-C during evaluation still sends SIGINT as before. Return `:ok` or `{:error msg}` (`enotty`, ...).
   - Linux values: `ISIG=0o1, ICANON=0o2, ECHO=0o10, IEXTEN=0o100000, ICRNL=0o400, IXON=0o2000, VTIME=5, VMIN=6, TCSANOW=0`. Linux `struct termios` = `{c_iflag,c_oflag,c_cflag,c_lflag: u32, c_line: u8, c_cc: [u8; 32], c_ispeed, c_ospeed: u32}`. macOS differs (`tcflag_t` is `unsigned long`, `NCCS=20`, other constants), so use `#[cfg(target_os)]` or a `cfmakeraw` + re-enable `OPOST` approach.
   - Safety net: also restore the terminal at process exit (atexit, or the existing exit path), like OTP's `tty_monitor_down`.
3. `ec.io/read-keys` → blocking `read(0, buf, 64)` for at least 1 byte. Then `poll` fd 0 with a short timeout (~10–30 ms) and drain whatever is ready, so a 3-byte arrow sequence normally comes back in one string. Return a string (keep any incomplete UTF-8 tail in a host buffer for the next call), or `:eof` when `read` returns 0.

Optional later: `ec.io/term-size` (`ioctl(TIOCGWINSZ)`) for wrapping lines longer than the terminal width. v1 can assume no wrap.

### 5.4 Pure Enchant (new `packages/dev/src/repl/line_editor.ec`, ns `dev.repl.line-editor`)
- Key decoder: a port of `get_valid_escape_key`, mapped onto the §4 table. Unknown complete sequences are dropped (OTP: `invalid`/`none` → ignored). Printable characters become `{:char "a"}`.
- Editor state machine `apply-key`: pure, as in edlin `do_op`.
- `render`: pure, returns the bytes to write. Use linenoise's whole-line redraw rather than OTP's incremental requests. It is simpler and good enough: `"\r" + prompt + buf + "\e[K" + "\r" + (if col>0, "\e[<col>C")` with `col = width(prompt) + cursor`.
- Impure loop `read-line!` (prompt, history): it writes the initial prompt, sets `raw-mode! true` inside `try`/`finally` that always restores `false`, loops `read-keys` → `decode-keys` → `apply-key` → write `render` until the state is done, and writes `"\r\n"` on Enter (and on interrupt, after `^C`). It returns the line, `:eof` or `:interrupt`.
- When `(not (ec.io/tty?))`: keep exactly today's path, `print` the prompt then `ec.io/read-line`, so piped input (`echo '(+ 1 2)' | ec repl`) and tests keep working. This is OTP's `get_line_dumb` fallback.
- `terminal.ec`: replace `(print (str ns "=> "))` + `(ec.io/read-line)` in `run-repl!` (~line 169–172) and `debug-loop!` (~line 70–71) with `(line-editor/read-line! prompt history)`. Pass the continuation prompt `"... "` the same way (IEx `prompt/3`). On `:interrupt`, drop the multi-line buffer and print a fresh prompt (IEx `wait_input` `{:error, :interrupted}` branch). Add to history only when a complete form is submitted, skipping blanks and immediate duplicates (`save_line_buffer`).

## 6. Proposed pure API (kept as requested, plus two small additions)

```clojure
(ns dev.repl.line-editor)

(decode-keys s)          ;; => vector of key events
;; events: :left :right :up :down :home :end :backspace :delete :enter :eof :interrupt
;;         {:char "a"}   (one event per character; multi-byte UTF-8 is one char)
;; "\e[A" -> [:up]   "ab" -> [{:char "a"} {:char "b"}]   "\r\n" -> [:enter]
;; "\x04" -> [:eof]  "\x03" -> [:interrupt]  "\e[3~" -> [:delete]  "\x7f" -> [:backspace]
;; unknown complete escape sequences (e.g. "\e[15~" F5) -> dropped

(new-state history)      ;; => {:buf "" :cursor 0 :history history :hist-idx nil}
;; history: vector, oldest first, newest last. hist-idx nil = editing the fresh line.

(apply-key state key)    ;; => new state
```

Changes and additions, stated exactly:
1. **`:draft` key** (added by `apply-key`, absent from `new-state`). The first `:up` from `hist-idx nil` stores the current `:buf` in `:draft`. A `:down` past the newest entry restores `:draft` and sets `hist-idx nil`. This mirrors OTP `save_line`, so the half-typed line is not lost. `:up` at the oldest entry and `:down` with `hist-idx nil` leave the state unchanged (OTP beeps). Cursor after a history move = end of the line (`edlin:edit_line1` puts the text before the cursor).
2. **`:done` key** for terminating keys. `:enter` → `(assoc state :done :enter)` (the buffer is the result). `:interrupt` → `:done :interrupt`. `:eof` → `:done :eof` **only when `:buf` is empty**. Otherwise Ctrl-D acts as `:delete`, which is the readline/bash rule. Note the **deviation from OTP**, where Ctrl-D is always forward-delete.
3. `decode-keys-partial` (optional helper): `(decode-keys-partial s)` → `{:keys [...] :rest "\e["}` for a chunk ending mid-sequence (OTP's `escape_prefix`). `decode-keys` = `(:keys (decode-keys-partial s))` and drops an incomplete tail. A lone `"\e"` is dropped.
4. Also pure: `(render prompt state)` → string of terminal bytes (§5.4), and `(add-history history line)` → history with the trimmed line conj'ed, unless it is blank or equals `(peek history)`.

Semantics `apply-key` must follow (from edlin `do_op`):
- `:left`/`:right` move by one character and are clamped. `:home` → cursor 0. `:end` → cursor `(count buf)`.
- `{:char c}` inserts at the cursor, then `cursor+1`.
- `:backspace` deletes before the cursor (no-op at 0). `:delete` deletes at the cursor (no-op at the end).
- `:cursor` counts characters, not bytes. Any edit key leaves `:hist-idx` as is: the edited history text is the buffer, as with OTP's `save_line` on the current entry. Simplification: we do not write edits back into the history entry.

## 7. Quick checklist for the test-writer
- Decoder: every row of §4, including `\eO` variants, `\r\n` as one Enter, and a mixed chunk `"a\e[Db"` → `[{:char "a"} :left {:char "b"}]`.
- Editor: insert in the middle, backspace and delete at both ends, Home/End, history up/down with draft restore, Ctrl-D empty vs non-empty, `:done` values.
- Non-TTY: `printf '(+ 1 2)\n' | ec repl` still prints `3` and exits on EOF (no raw-mode calls).

## 8. Corrections after independent review (monitor agent, 2026-12-18)

These supersede the text above where they disagree.

- **§5.1, duplicate prompts:** the newline echo is *not* missing. The real cause
  is that `print` goes through Rust's line-buffered stdout
  (`runtime/src/macro_eval.rs` `emit_out`), and `ec.io/read-line` never flushed
  it before blocking. So each prompt stayed invisible, and every empty Enter
  queued one more `user=> ` until the next `println`. This was reproduced under
  a PTY. The editor design fixes it only because its output is flushed
  (`ec.sys/write-out`). `ec.io/read-line` now also flushes stdout first.
- **§5.2/§5.3, primitives:** the runtime already had `ec.tty/isatty?`,
  `ec.tty/read`, `ec.tty/write`, `ec.tty/raw-enter`/`raw-exit`
  (`packages/ui/native/pty_vt.rs`). `raw-enter` is for full-screen apps
  (alternate screen, mouse, non-blocking), so the implementation added a
  line-mode pair, `ec.tty/line-enter`/`line-exit`, instead of the three proposed
  `ec.io/*` calls.
- **§4, Ctrl-C:** with `ISIG` on, the kernel turns Ctrl-C into SIGINT *instead
  of* delivering byte 0x03. Line mode turns `ISIG` off while reading a line.
- **§4, Left at column 0:** in a multi-line edit, OTP moves to the end of the
  previous line (`edlin.erl:603`). "Does nothing" only applies to a single
  line, which is what `ec repl` edits.
- **Decoder reuse:** `ui.render.terminal/parse-input-bytes` already decodes keys
  for the TUI, but reusing it would load the UI render engine at every REPL
  start, and it reads CR LF as two Enters. `dev.repl.line-editor` keeps its own
  small decoder.
