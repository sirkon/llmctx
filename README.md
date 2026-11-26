# llmctx

A tool to control common LLM contexts between projects.

## Development

Requires Zig 0.17.1 or newer.

```sh
zig build          # build
zig build run      # run
zig build test     # run tests
```

## Release builds

Both release modes build, install, and run. Verified on 2026-11-26 with Zig 0.17.1 on Linux x86_64:

| Mode        | Command                            | Installed binary     | Size (bytes) | SHA-256                                                            |
| ----------- | ---------------------------------- | -------------------- | ------------ | ------------------------------------------------------------------ |
| ReleaseSafe | `zig build -Doptimize=ReleaseSafe` | `zig-out/bin/llmctx` | 7,073,528    | `bb9f39493c3f3aab41beaaede77d397db1f329d0ae6cefc151a0c38a2ef14d08` |
| ReleaseFast | `zig build -Doptimize=ReleaseFast` | `zig-out/bin/llmctx` | 9,289,464    | `124d845fd12a3b871599eabdb8c6063afd41472e8b292728fd8007f48c26ce69` |

Both hashes reproduced on a second build into the same prefix, and each binary answered `--help` and `list` with exit
status `0`. Checksums are specific to the build environment because install and cache paths are embedded in the binary;
they are recorded as a receipt, not as a reproducibility guarantee.

Cold-cache build and install into fresh prefixes (empty local and global caches, `--summary all`):

```console
$ ZIG_GLOBAL_CACHE_DIR=/tmp/llmctx-gcache-rs zig build -Doptimize=ReleaseSafe \
    --prefix /tmp/llmctx-rs-cold --cache-dir /tmp/llmctx-cache-rs --summary all
Build Summary: 3/3 steps succeeded
install success
+- install llmctx success
   +- compile exe llmctx safe native success 20s MaxRSS:746M

real    1m18.11s

$ ZIG_GLOBAL_CACHE_DIR=/tmp/llmctx-gcache-rf zig build -Doptimize=ReleaseFast \
    --prefix /tmp/llmctx-rf-cold --cache-dir /tmp/llmctx-cache-rf --summary all
Build Summary: 3/3 steps succeeded
install success
+- install llmctx success
   +- compile exe llmctx fast native success 23s MaxRSS:806M

real    1m20.16s
```

A warm-cache rebuild of either mode finishes in seconds.
