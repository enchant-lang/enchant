# els — Pure-Enchant `ls` Replacement

A fast, zero-dependency `ls` replacement written in pure **Enchant** (`els.ec`), demonstrating Enchant's `--shake --standalone` single-file native executable compiler, Tier-0/Tier-1 bytecode+JIT runtime, parallel batched `ec.fs/ls-stat`, native `sort-by`, and zero-copy `ec.sys/write-iolist`.

## Build & Run

### Standalone native executable (recommended)

```bash
ELS_BUILD_IMAGE=1 ec image examples/els/els.ec \
  --shake --root=els/main --standalone \
  -o /tmp/els

/tmp/els -lahH --dirs-first --total
```

### Run directly from source

```bash
ec run examples/els/els.ec -- -lah
```

## Features

- **Standard `ls` flags**: `-a`, `-A`, `-l`, `-g`, `-o`, `-n`, `-1`, `-C`, `-x`, `-h`, `-F`, `-p`, `-d`, `-L`, `-R`, `-S`, `-t`, `-X`, `-U`, `-r`, `--group-directories-first` (`--dirs-first`), `--full-time`, `--time-style`, `--sort`, `--color`
- **Modern views**:
  - `--tree` / `-T` (combinable with `-l`, `--level=N`, `--git`, `--icons`)
  - `--header` / `-H` column headers in long view
  - `--icons` (`unicode` default, or `--icons=emoji`)
  - `--git` per-file and rolled-up directory git status column
  - `--total` item count & human-readable size summary
  - `--json` structured JSON output via `ec.json/encode`
- **Smart terminal behavior**:
  - Multi-column grid on TTY (`ec.tty/size` / `COLUMNS`), one-per-line when piped
  - Respects `NO_COLOR`, `CLICOLOR_FORCE`, and `--color=auto|always|never`
  - Accurate POSIX permission strings (`s`/`S`/`t`/`T`), symlink targets, and broken symlink highlighting

## Testing & Benchmarking

```bash
# Test standalone binary (53 assertions)
ELS_BIN=/tmp/els examples/els/test_els.sh

# Test source version via ec run
examples/els/test_els.sh

# Benchmark standalone els vs stock GNU ls
python3 examples/els/bench.py /tmp/els
```
