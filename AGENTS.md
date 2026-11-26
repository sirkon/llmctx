# AGENTS.md

Guidance for agents working in this repository.

## What this is

`llmctx` is a Zig CLI that keeps named LLM context files in a per-user global store and copies them into
projects under `.contexts/`. Global contexts are versioned in an append-only operation log; each project
pins a version of each applied context in `.contexts/manifest.json`.

The repository is self-hosting: `.contexts/` and `.mailbox/` at the root are runtime artifacts produced by
running the tool against this repo, not application source. Do not hand-edit `.contexts/manifest.json`; use
the CLI (`llmctx apply`, `llmctx upgrade`).

## Commands

Requires Zig 0.17.1 (verified toolchain; `build.zig.zon` pins this minimum).

```sh
zig build                          # build to zig-out/bin/llmctx
zig build run -- <args>            # run; args pass through after --
zig build test                     # run all tests
zig fmt --check build.zig src/*.zig
zig build -Doptimize=ReleaseSafe   # release gate build
```

The first build fetches the `dap` dependency from GitHub into `zig-pkg/`. There is no CI config, Makefile,
or separate lint command; `zig fmt --check` plus `zig build test` is the gate used by the design docs.

`zig test src/log.zig` works for a single dependency-free module.

## Source layout and dependency direction

```
src/main.zig              CLI definition (dap), dispatch, error-message mapping
src/log.zig               append-only ops.log, replay, history, squash
src/manifest.zig          .contexts/manifest.json model (load/save serialization)
src/store.zig             cache root resolution, file copies, global store operations
src/project.zig           .contexts dir, manifest load/save, path validation, copyIn
src/project_apply.zig     `apply` command
src/project_upgrade.zig   `upgrade` command
src/context_*.zig         thin command wrappers over Store
src/tests.zig             aggregate test entry point
```

Dependencies: `store -> log`; `project -> manifest`; command modules -> `store`/`project`; `main` knows every
command module. `dap` is imported only by `main.zig`. Keep it that way: `src/tests.zig` is compiled as a root
module without the `dap` import, so importing `main.zig` from it breaks `zig build test`.

## Architecture and data flow

CLI flow: `dap` parses argv in `main.zig` -> `CLI.command` picks a variant -> `subjectOf`/`dispatch` call the
command module -> `Store` (global) and/or `Project` (current directory) do the work.

Global store (`src/store.zig`):

- Root is `<cache>/llmctx`; `defaultRoot` resolves `XDG_CACHE_HOME`, `HOME`, or `LOCALAPPDATA` by platform.
  `Store.open` requires an absolute root, creates it with `0700`, and locks `ops.log` exclusively until
  `deinit`. `openReadOnly` is used by `list` and completion and takes no lock.
- Each `create`/`update` copies the source file to `<sanitized-basename>.<unix-nanos>` (permissions `0600`)
  and only then appends to the log. A log failure deletes the orphan copy.
- `delete` appends the log record first, then removes files; `rename` keeps only the latest version file and
  starts a new history epoch. Removal failures are warnings, not errors.
- `defaultRoot`, `open`, and `absolutePath` enforce that stored paths resolve inside the store root; escape
  attempts return `PathEscapesRoot`.

The log (`src/log.zig`) is binary: CRC-32C, one-byte opcode, uvarint payload length, payload. Opcodes are
`create=1`, `update=2`, `delete=3`, `rename=4`, `redescr=5` (format is fixed by
`designs/modify-refactor.md`). `Log.init` replays and truncates a corrupt tail. A `rename` preserves the
context version but begins a new history epoch, so `history(old_name)` returns `NotFound`.

Project store (`src/project.zig`):

- Project root is exactly the process cwd; there is no upward search for `.contexts`. Tests use
  `Project.open(..., dir)` and the private `runIn` seams in `project_apply.zig` / `project_upgrade.zig`
  instead of changing cwd.
- `.contexts/manifest.json` maps names to `{ "version": u64, "path": ".contexts/<rel>" }`. Paths always use
  `/`, are validated (no absolute, `.`/`..`, NUL, Windows drive prefix), and are written atomically with
  permissions `0644`. The manifest is capped at 8 MiB.
- `apply` takes the CLI path **relative to `.contexts`**, not project-relative. `llmctx apply notes
  notes/README.md` creates `.contexts/notes/README.md`; do not pass a `.contexts/` prefix.
- `upgrade` refreshes any entry whose pinned version differs from the store (including newer project
  versions), writes the manifest once at the end, and returns `UpgradeFailed` without saving if any copy
  failed. A context missing from the global store only produces a warning.

Error handling: command modules return explicit error sets; `main.reportError` maps them to the stable English
strings from design §7.2 and exits `1`. Warnings go to stderr and still exit `0`.

## Versions and files

- Context `version` is a log counter: `1` on create, `+1` per update, reset to `1` after delete + create.
- The numeric filename suffix is nanoseconds and only ensures uniqueness; it is unrelated to `version`.
- `rename` keeps the version because content did not change.

## Conventions

- Code targets Zig 0.17 `std.Io`: files, dirs, clocks, and readers/writers take an explicit `io`; writers are
  passed as `*Io.Writer` and flushed by the caller. Tests use `std.testing.io`.
- All allocation is explicit. Public APIs take `std.mem.Allocator`; `Store` owns its normalized root,
  `LLMContext` values own their strings (`log_module.freeList` frees lists), `Manifest` owns duplicated keys
  and paths, and `Project.deinit`/`Store.deinit` close resources. Tests use `std.testing.allocator` so leaks
  fail the suite.
- Module imports are aliased by suffix (`store_module`, `log_module`); errors are grouped into `pub const
  XxxError` unions near the top of each module. Private helpers follow the public API.
- New source comments and test names are written in English. CLI messages are exact, untranslated strings
  covered by tests in `main.zig`; change the design table and the test together if a message must change.
- `src/tests.zig` is the single aggregate entry point. When adding a module, add its import there (and keep
  the end-to-end test scenario working).
- Tests live beside the code they test (`test` blocks in each module), build temporary roots with
  `std.testing.tmpDir` + `realPath`, and pass absolute store roots. Do not add production test hooks beyond
  the existing `Store.test_nanos`.
- Markdown prose uses the repo `.prettierrc` (`printWidth` 120, `proseWrap: always`).

## Design documents

`designs/llmctx.md` is the behavioral source of truth (partly Russian); `designs/llmctx-phases.md` is the
implementation plan with phase gates; `designs/modify-refactor.md` fixes the log record format;
`prelude/*.md` are the original requirement notes. Read the relevant design section before changing
observable behavior. Explicit non-goals: CLI `show`/`history`, garbage collection, and a project lock.

## Gotchas

- `zig build run` needs `--` before program arguments.
- `list`/completion use `Store.openReadOnly`, so they work while another process holds the store lock; all
  mutating commands fail with `Locked` in that case.
- Only the global `ops.log` is locked. `.contexts/manifest.json` is not; concurrent project writers are
  last-writer-wins by design.
- `apply` is idempotent for the same name/path; changing the path overwrites the manifest first and removes
  the old project file afterwards (removal failures only warn).
- `upgrade` must not be changed to only copy when `pinned < latest`: version counters reset, so any mismatch
  means the store is authoritative.
- Store copies preserve the sanitized source basename; empty or `.`/`..` basenames become `context`, and
  collisions increment the nanosecond suffix up to 1024 attempts (`StoreFileConflict` after that).
- Names must start and end with an ASCII alphanumeric and contain only ASCII alphanumerics, `_`, `-`;
  descriptions must be non-empty and contain no control bytes below `0x20`.
