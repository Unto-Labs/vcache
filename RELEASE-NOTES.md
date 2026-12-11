# vcache release notes

Each release is also described in its annotated tag (`git tag -n99 vX.Y.Z`).

## 2.1.0

A minor release. No existing cache key changes, so 2.0.x entries keep serving.
The daemon protocol stays at version 2 and the daemon handshake is unchanged,
so 2.0.x and 2.1.0 clients and daemons serve each other.

New:

- **Split DWARF is cached.** `-gsplit-dwarf` (and `-gsplit-dwarf=split`) used
  to be declined as a `second output file`. The entry now holds the `.dwo`
  beside the object, and a hit writes the `.dwo` first, then the object.
  - The object records its `.dwo` by the name `-o` spelled, so that name joins
    the key as typed. A relative `-o`, as CMake, ninja and kbuild write it,
    still shares entries across checkouts; an absolute `-o` hits only in its
    own checkout.
  - Supported with clang and with gcc 11 or later. Still declined: gcc before
    11, `-S`, a PCH, a compile without `-o`, and clang's `-working-directory`.
  - Older vcache versions decline split DWARF before computing a key, so they
    never look these entries up.
  - `docs/configuration.md` explains how to point gdb and lldb at the `.dwo`
    files.

Fixes:

- **Escaped colons survive a depfile round trip.** The depfile parser reads
  `\:` as a colon inside a path, but rendering wrote the colon back bare, so a
  depfile naming such a path did not parse again. Colons are now escaped. An
  entry stored before the fix does not parse, so a hit on it recompiles.

## 2.0.3

A patch release. Cache keys and the manifest format are unchanged, so 2.0.0
through 2.0.2 entries keep serving. The daemon protocol stays at version 2 and
the daemon handshake is unchanged, so 2.0.x clients and daemons serve each
other.

Fixes:

- **A reverted header hits the C/C++ manifest again.** States in a C/C++
  manifest were told apart by their result key. A header edit that changes only
  a comment preprocesses to the same text, so the state recorded after the edit
  replaced the one from before it, and restoring the header ran the
  preprocessor again. States are now told apart by the files, digests and
  absent paths they recorded. A state recorded again with the same inputs still
  replaces its older copy, and a manifest still keeps at most eight states.
  - The same rule applied when a lookup moved on to a slower layer: a state in
    S3 was skipped when the disk copy held a different state under the same
    key. It is now tried.
  - Only `cxx_manifest` is affected, which is off by default. Dependency-scan,
    link and Rust manifests already name their inputs in their result keys.

## 2.0.2

A patch release. Cache keys are unchanged, so 2.0.0 and 2.0.1 entries keep
serving. The daemon protocol stays at version 2 and the daemon handshake is
unchanged, so 2.0.0, 2.0.1 and 2.0.2 clients and daemons serve each other.

Fixes:

- **S3 entries in use no longer expire.** An object's age is its
  `Last-Modified`, which reading it never changes, so the TTL and a bucket
  lifecycle rule both counted from when an entry was written. An entry served
  to every build still expired `ttl_days` after it was stored, and a cache
  filled in one warm-up expired all on the same day.
  - A hit on an entry at least `refresh_days` old now copies the object onto
    itself on the server. Nothing is re-uploaded; `Last-Modified`, and a
    lifecycle rule's clock, restart.
  - `refresh_days` (`VCACHE_S3_REFRESH_DAYS`) defaults to half of `ttl_days`.
    `0` disables it. With `ttl_days = 0` there is no default, but an explicit
    value still applies.
  - The refresh never changes a hit: a copy that fails is logged and the entry
    ages as before. Expired entries are not revived, and read-only clients do
    not refresh.
  - It needs `s3:PutObject`, which stores already require.
  - A 2.0.0 or 2.0.1 daemon serving 2.0.2 clients does not refresh; restart it
    to pick this up.

## 2.0.1

A patch release. Cache keys are unchanged, so 2.0.0 entries keep serving. The
daemon protocol stays at version 2, so 2.0.0 and 2.0.1 clients and daemons
serve each other.

Fixes:

- **Manifests across cache layers.** A dependency-scan, C/C++, Rust or link
  manifest lookup stopped at the first layer holding a copy. When every state
  in that copy was stale, it missed, even if S3 held a state that matched.
  - It now moves on to the next layer's copy and promotes a match into the
    faster layers. A store merges every copy the lookup saw instead of
    overwriting S3's states with the disk's.
  - A lookup answered by the first copy costs nothing extra.
  - CI runners starting from a disk cache baked from an older tree hit this on
    every build: in one large C/C++ build, about 165 dependency scans re-ran
    in each job.
- **Daemon `get after`.** A new op lets a daemon chain do the same, without
  replacing the daemon's disk copy with S3's. A 2.0.0 daemon answers it
  "unknown request", which a 2.0.1 client treats as a miss.
- **Link hits.** An entry whose output is not on this disk now lets the next
  entry serve, instead of ending the lookup.

## 2.0.0

A major release, because every cache key moved: entries written by 1.3.0 and
earlier are not read, and the first build after upgrading misses. New
behaviour beyond correctness fixes is off unless configured.

Breaking:

- **Cache keys:** `vcache-key` v6, `vcache-depscan` v5, `vcache-link` v4,
  `vcache-rust-key` v5, `vcache-rust-manifest` v3, `vcache-cxx-manifest` v7.
- **Daemon protocol v2:** a running 1.3.0 daemon refuses 2.0.0 clients, which
  then run in-process. Stop the old daemon (`vcache --stop-daemon`) after
  upgrading.

Correctness fixes, on by default:

- **gcc precompiled headers:**
  - The key covers the `.gch` a compile actually loads (`-fpch-preprocess`),
    so a rebuilt PCH behind an unchanged header is no longer hidden.
  - A `.gch` without a `.vcache-key` or `.sum` sidecar is keyed by its bytes.
    gcc's are not reproducible, so its consumers miss after each PCH rebuild.
    A PCH built with `-c` through vcache gets the sidecar.
- **Assembly and objects:** `-S` and `-c` compiles get separate entries.
- **`-MD` and depfiles:** a `-MD` compile no longer hits an entry stored
  without a depfile.
- **Rust:**
  - `env-dep` lines are hashed rather than treated as sources;
  - `-C incremental`'s directory stays out of the key;
  - path-valued env deps are keyed canonically (`rust_path_env_vars`);
  - JSON artifact notifications name the placed output on hits and misses.
- **Output placement:**
  - a symlink output is never stored as its target's bytes;
  - execute bits honour the umask;
  - clone and atomic-write fixes.
- **Scratch directories:** they live under `<cache>/tmp`, and `--trim` sweeps
  those a killed compile left. The owner holds an `flock`, so a live long
  compile is never swept.
- **Dependency scans:** they key on the canonical source path, and share
  across trees with joined include flags (`-I/abs/inc`).
- **Masquerade guard:** vcache stops, with an error after four hops, when
  another wrapper on `PATH` runs it again.
- **Build portability:** vcache builds without libcurl headers, on glibc
  older than 2.27, and links libstdc++ statically only when the archive
  exists.

Opt-in:

- **C/C++ manifest mode (`cxx_manifest`)**, like ccache's depend mode. A hit
  hashes the source and a recorded set of headers, and skips the
  preprocessor.
  - On Linux, an `LD_PRELOAD` tracer also records the paths the preprocessor
    probed and did not find. A header created earlier on the include path
    then misses instead of serving a stale object.
  - A preprocessor hit records a manifest state from its `-E` run.
  - `cxx_manifest_absent_deps` takes the absent paths from a compiler patched
    to list them (`-fabsent-deps=`), where there is no tracer.
- **Daemon scheduler (issue #24):**
  - single-flight leases for identical concurrent compiles;
  - memory admission against the compiler tree's RSS;
  - a jobserver pool, Linux-only, which needs GNU make 4.4 or newer.

Also, on by default:

- **Rust large outputs:** a miss places its outputs by rename, copying only
  across filesystems. With a disk cache and no S3, outputs of 4 MiB or more
  are stored as content-addressed sidecars and restored by clone. With S3
  they stay inline, so the remote tier carries them.
- **Stats:** uncacheable and passthrough decisions are broken down by reason
  (`--show-stats`).
- **Hit path:** preprocessed text is hashed in large batches, and restored
  outputs are not fsynced.

## 1.3.0

An optional cache daemon: one long-lived process per cache directory that owns
the cache layers on behalf of every compile. Off by default; `VCACHE_DAEMON=auto`
starts one on first use, `VCACHE_DAEMON=on` uses one that is already running.

- S3 uploads are asynchronous. A store writes the disk layer and returns; the
  upload runs on a background worker, so neither the compile nor the next make
  job waits on a PUT.
- S3 connections are kept between requests, and compiles no longer load
  libcurl. Against the bundled mock bucket (`tests/mock_s3.py`) with 20 ms per
  request and 60 ms per new connection, a 256-file `-j16` build served from S3
  went from 2.33 s to 1.41 s, and a cold build from 10.63 s to 9.73 s. These are
  mock figures, not measurements against AWS.
- Pending uploads are journalled on disk, so a daemon that is killed or crashes
  leaves them for the next one to send.
- A daemon serves only clients with the same cache settings (directory, size,
  read-only, bucket, prefix, endpoint, credentials identity); anything else is
  refused and runs in-process. A missing, dead or refusing daemon never breaks
  a build.
- New commands: `--start-daemon`, `--stop-daemon`, `--daemon-status`,
  `--daemon-foreground`. `--stop-daemon` drains the upload queue and, under
  `--error-on-cache-media-failure`, exits 90 if any upload failed. With uploads
  now asynchronous, that is where a CI job checks them.

The cache key version has not moved, and the entry format is unchanged, so
entries written by 1.2.x stay readable, with or without the daemon.

[docs/daemon.md](docs/daemon.md) has the design, configuration and measurements.
