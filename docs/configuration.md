# vcache configuration reference

Every setting vcache reads, where it can be set, and what it does.

New to vcache? Start with [quickstart.md](quickstart.md) — this document is a
reference, not an introduction.

## Contents

- [Precedence](#precedence)
- [The config file](#the-config-file)
- [Option summary](#option-summary)
- [Root mapping](#root-mapping)
- [Incoming prefix-map flags](#incoming-prefix-map-flags)
- [Disk cache](#disk-cache)
- [S3 cache](#s3-cache)
- [Cache daemon](#cache-daemon)
- [Cache behaviour switches](#cache-behaviour-switches)
- [Cache key inputs](#cache-key-inputs)
- [Logging and diagnostics](#logging-and-diagnostics)
- [Value formats](#value-formats)
- [What is never cached](#what-is-never-cached)
- [Worked examples](#worked-examples)

## Precedence

Later wins:

1. Built-in defaults
2. Config file
3. Environment variables
4. Command-line flags

Everything is optional. With no configuration at all, vcache caches to
`~/.cache/vcache` with a 10 GiB budget, maps only the current directory, and
refuses command lines that already carry prefix-map flags.

`vcache --show-config` prints the result of resolving all four layers, which is
the fastest way to find out why a setting is not taking effect.

## The config file

Searched in this order; the first that exists is used, and only that one:

1. `$VCACHE_CONFIG`
2. `$XDG_CONFIG_HOME/vcache/config.toml`
3. `~/.config/vcache/config.toml`
4. `/etc/vcache/config.toml`

The layout follows sccache's. A malformed file produces a warning and is
otherwise ignored — vcache falls back to defaults rather than failing a build
over a config typo. Unknown keys are ignored silently; unknown *values* for
enumerated keys produce a warning.

A complete file, with every key shown at its default:

```toml
[vcache]
roots                = []          # no default; see "Root mapping"
map_cwd              = true
cwd_name             = "cwd"
incoming_prefix_maps = "error"     # error | strip | keep
read_only            = false
hash_env_vars        = []
rust_path_env_vars   = []          # e.g. ["OUT_DIR"]; see "rust_path_env_vars"
cxx_manifest         = false       # see "cxx_manifest"
cxx_manifest_trace   = true        # see "cxx_manifest"
cxx_manifest_absent_deps = false   # see "cxx_manifest"

[cache.disk]
enabled = true
dir     = "~/.cache/vcache"
size    = "10G"

[cache.s3]
enabled        = false             # implied true when `bucket` is set
bucket         = ""
region         = "us-east-1"
prefix         = ""
endpoint       = ""                # derived from region when empty
path_style     = false
no_credentials = false
timeout        = 30                # seconds
```

## Option summary

| TOML key | Environment | Command line | Default |
| --- | --- | --- | --- |
| `vcache.roots` | `VCACHE_ROOTS` | `--vcache-root=SPEC` | none |
| `vcache.map_cwd` | `VCACHE_MAP_CWD` | — | `true` |
| `vcache.cwd_name` | `VCACHE_CWD_NAME` | — | `cwd` |
| `vcache.incoming_prefix_maps` | `VCACHE_INCOMING_PREFIX_MAPS` | `--vcache-incoming-prefix-maps=`, `--vcache-allow-prefix-maps` | `error` |
| `vcache.native_target` | `VCACHE_NATIVE_TARGET` | — | `resolve` |
| `vcache.dep_scan` | `VCACHE_DEP_SCAN` | — | `manifest` |
| `vcache.cxx_manifest` | `VCACHE_CXX_MANIFEST` | — | `false` |
| `vcache.cxx_manifest_trace` | `VCACHE_CXX_MANIFEST_TRACE` | — | `true` |
| `vcache.cxx_manifest_absent_deps` | `VCACHE_CXX_MANIFEST_ABSENT_DEPS` | — | `false` |
| `vcache.rust_dep_info` | `VCACHE_RUST_DEP_INFO` | — | `manifest` |
| `vcache.read_only` | `VCACHE_READONLY` | — | `false` |
| `vcache.error_on_cache_media_failure` | `VCACHE_ERROR_ON_CACHE_MEDIA_FAILURE` | `--error-on-cache-media-failure` | `false` |
| `vcache.hash_env_vars` | `VCACHE_HASH_ENV_VARS` | — | none |
| `vcache.rust_path_env_vars` | `VCACHE_RUST_PATH_ENV_VARS` | — | none |
| `cache.disk.enabled` | `VCACHE_DISK` | — | `true` |
| `cache.disk.dir` | `VCACHE_DIR` | — | `$XDG_CACHE_HOME/vcache`, else `~/.cache/vcache` |
| `cache.disk.size` | `VCACHE_CACHE_SIZE` | — | `10G` |
| `cache.s3.enabled` | — | — | `false` |
| `cache.s3.bucket` | `VCACHE_S3_BUCKET` | — | none |
| `cache.s3.region` | `VCACHE_S3_REGION`, `AWS_REGION`, `AWS_DEFAULT_REGION` | — | `us-east-1` |
| `cache.s3.prefix` | `VCACHE_S3_PREFIX` | — | none |
| `cache.s3.endpoint` | `VCACHE_S3_ENDPOINT` | — | derived from region |
| `cache.s3.path_style` | `VCACHE_S3_PATH_STYLE` | — | `false` |
| `cache.s3.no_credentials` | `VCACHE_S3_NO_CREDENTIALS` | — | `false` |
| `cache.s3.timeout` | *(none)* | — | `30` |
| `cache.s3.assume_no_list_bucket` | *(none)* | — | `false` |
| `cache.s3.ttl_days` | `VCACHE_S3_TTL_DAYS` | — | `30` |
| `cache.s3.refresh_days` | `VCACHE_S3_REFRESH_DAYS` | — | half of `ttl_days` |
| `cache.s3.size` | `VCACHE_S3_CACHE_SIZE` | — | `0` (uncapped) |
| `daemon.mode` | `VCACHE_DAEMON` | — | `off` |
| `daemon.idle_timeout` | `VCACHE_DAEMON_IDLE_TIMEOUT` | — | `900` |
| `daemon.upload_threads` | `VCACHE_DAEMON_UPLOAD_THREADS` | — | `4` |
| `daemon.socket` | `VCACHE_DAEMON_SOCKET` | — | `<cache dir>/daemon/sock` |
| `daemon.single_flight` | `VCACHE_DAEMON_SINGLE_FLIGHT` | — | `false` |
| `daemon.admission` | `VCACHE_DAEMON_ADMISSION` | — | `false` |
| `daemon.default_compile_kb` | `VCACHE_DAEMON_DEFAULT_COMPILE_KB` | — | `2097152` |
| `daemon.default_link_kb` | `VCACHE_DAEMON_DEFAULT_LINK_KB` | — | `4194304` |
| `daemon.jobserver_min_jobs` | `VCACHE_DAEMON_JOBSERVER_MIN_JOBS` | — | `2` |
| — | `AWS_ACCESS_KEY_ID` | — | — |
| — | `AWS_SECRET_ACCESS_KEY` | — | — |
| — | `AWS_SESSION_TOKEN` | — | — |
| — | `VCACHE_CONFIG` | — | see search order |
| — | `VCACHE_DISABLE` | — | `false` |
| — | `VCACHE_LINK_CACHE` | — | `false` |
| — | `VCACHE_TRACER` | — | next to the binary |
| — | `VCACHE_RECACHE` | — | `false` |
| — | `VCACHE_COMPILER_CHECK` | — | `version` |
| — | `VCACHE_LOG` | — | off |

`cache.s3.timeout` is the only setting with no environment override.

## When a cache layer breaks

A broken cache and a cold cache both make a build recompile, and by default
vcache treats them the same way as far as the build is concerned: it warns and
carries on. An unreachable shared cache should slow a build down, never break
one.

What changed is that it now *says so*. Previously a failed S3 upload was
invisible — `CacheChain::Put` reported success as long as the local layer took
the entry, so a bucket that rejected every write looked like a healthy cache
with disappointing hit rates. Both directions are now reported:

```console
vcache: warning: cache layer failed: s3: PUT /vcache/ab/cdef: HTTP 403: ...
```

and counted, so `--show-stats` shows the aggregate across a whole build rather
than one line per compile buried in the log:

```
cache media errors  1843
```

Set `--error-on-cache-media-failure` (or the equivalent config/environment
setting) to make that fatal instead. vcache then exits **90** — chosen to sit
outside the range compilers use, so a build log can tell "the cache is broken"
apart from "the code does not compile". This is for CI that is *supposed* to
have a working shared cache, where a silent fallback to local-only is a
regression that would otherwise go unnoticed for weeks.

Three things it deliberately does not do:

- **A miss is never a media failure.** An absent object, an empty cache and a
  first-ever build all report nothing, with or without the flag.
- **It does not override a compiler failure.** If the compile itself failed,
  that exit status is propagated; the cache fault is still warned about. The
  compiler's diagnosis is the more useful one.
- **The output is still produced.** The object is in place before the exit
  status is decided, so a build re-run without the flag needs no cleanup.

### Buckets should grant ListBucket

S3 answers a missing key with **404** when the caller holds `s3:ListBucket` and
**403** when it does not. So on an under-permitted bucket an ordinary miss and a
real permission failure look identical, and the two want opposite handling.

vcache resolves that rather than guessing. The first time a lookup comes back
403, it issues one `max-keys=0` listing — a request that fetches no objects and
asks only whether the caller is allowed to ask:

- **The listing succeeds.** `ListBucket` is granted, so a missing key would have
  been a 404. This 403 is a genuine permission failure on the object — no
  `s3:GetObject`, or a KMS key the caller cannot use — and is reported as a
  media error rather than filed as a miss.
- **The listing is denied too.** The 403 was most likely an ordinary miss, and
  vcache warns once that this bucket cannot distinguish the two cases.

The probe costs nothing on a correctly permitted bucket, because such a bucket
answers misses with 404 and never reaches it. It runs at most once per
invocation, and only on the configuration it is asking you to fix.

Grant `s3:ListBucket` where you can — it is also what `--trim` needs. Where you
cannot, accept it explicitly:

```toml
[cache.s3]
assume_no_list_bucket = true
```

which silences the warning *and* skips the probe. That key is **config-file
only**, with no environment variable or command-line form, on purpose: it
silences a correctness diagnostic, so it should be a recorded decision about a
particular bucket rather than something a shell alias can set on the way past.

With it set, a wrong-credentials bucket looks like a cache that never hits
rather than an error — check `--show-config` and the bucket policy before
concluding the cache is merely cold.

## Caching the link step

Off by default, and **Linux only**. `VCACHE_LINK_CACHE=1` turns it on.

Discovering a link's real input set depends on `LD_PRELOAD` interposition,
`/proc/self/exe`, `/proc/self/fd` and `dl_iterate_phdr`. macOS blocks
`DYLD_INSERT_LIBRARIES` for system binaries and has no `/proc`, so there is no
trace, no absent set, and no way to show a hit is sound. Elsewhere vcache leaves
links to the compile path, which declines them exactly as it did before link
caching existed; setting `VCACHE_LINK_CACHE` there changes nothing.

A link is a pure function of its inputs -- two LTO links of identical inputs
produce a byte-identical binary -- so caching one is sound in principle. What
makes it harder than caching a compile is that there is no `-E` equivalent: the
input set is *discovered*, not declared. ccache and sccache decline to cache
links for exactly this reason.

vcache discovers the set by watching the link. `vcache-fstrace.so` is
`LD_PRELOAD`ed into the linker's whole process tree and records what was read,
what was probed and found absent, and which executables ran. A hit then requires
both halves:

- every recorded input still hashes the same, **and**
- every recorded absent path is still absent.

The second is not a nicety. `-lfoo` resolves to `/usr/lib/libfoo.so` only
because `/opt/lib/libfoo.so` was missing; an entry recording only what it read
would hit after someone installs the latter and hand back a binary linked
against the wrong library. Re-checking costs 0.45 ms against a 2.3 s link, so
there is no reason to be clever about it.

### What is not cached

Declined, each because caching it would give a wrong or incomplete answer:

| Case | Why |
| --- | --- |
| `--build-id=uuid` | the output is not a function of the inputs |
| compiling and linking in one command | the compile half is already cached |
| output to `/dev/null` or a stream | nothing to store |
| no `-o` | the implied `a.out` is not worth an entry |
| the tracer is missing or was not loaded | no absent set, so a hit cannot be shown to be sound |
| the disk cache is disabled | large outputs are local content-addressed sidecars; the remote tier does not carry them |
| an inherited `LD_PRELOAD` is active | a preloaded library can change the link before the tracer can observe it |

The last one matters most. A statically linked linker, or a loader that ignores
`LD_PRELOAD`, produces no process records; rather than cache on the assumption
that the input set is complete, vcache declines.

`-Map`, the `-Wl,-Map=...` and `-Wl,-Map,...` forms, `-Xlinker -Map`, and the
corresponding `--dependency-file` forms are captured as additional outputs and
replayed, so a hit does not hand back the binary while the companion file
silently fails to appear.

Link outputs live content-addressed in the local disk cache and are verified
against their recorded digest before every hit. S3 may carry the small manifest
and result metadata, but link-output sidecars are deliberately local in this
version; remote-only link caching is therefore declined. `VCACHE_READONLY=1`
serves existing local link hits but writes neither metadata nor sidecars.

### Why the linker's shared libraries are inputs

A link entry records every shared library loaded by the toolchain processes, not
just the executables. That looks over-cautious until you check what the linkers
actually load:

```
ld.bfd  ->  libbfd-2.42-system.so, libctf, libsframe, libz, libzstd, libc
lld     ->  libLLVM.so.22.1, libstdc++, libz, libzstd, libc
```

For the two most common linkers **the implementation is a shared library**.
`/usr/bin/ld.bfd` is a thin driver; object parsing, relocation and layout live
in `libbfd`. `lld` is thinner still -- the whole of LLD is inside `libLLVM.so`.
Hash only the executable and a binutils or LLVM update changes the linker
completely while the file you hashed is byte-identical.

`libz` and `libzstd` are more direct again: `--compress-debug-sections=zstd`
runs debug sections through libzstd, so its version decides output bytes.

The cost is real -- a libc or zlib update invalidates every link entry -- and
there is no clean rule that keeps libbfd and libLLVM while dropping libc, since
"system library" and "part of the linker" are the same set here.

The tracer itself is deliberately excluded. It observes the link and cannot
affect the output, so recording it would make every rebuild of vcache invalidate
every link entry.

### Using it from CMake

Three things to know, because getting any of them wrong makes the feature look
like it does nothing rather than fail.

**`CMAKE_<LANG>_COMPILER_LAUNCHER` does not apply to link rules.** It wraps
compiles only. Links need `CMAKE_<LANG>_LINKER_LAUNCHER`:

```
-DCMAKE_C_COMPILER_LAUNCHER=vcache  -DCMAKE_C_LINKER_LAUNCHER=vcache
-DCMAKE_CXX_COMPILER_LAUNCHER=vcache -DCMAKE_CXX_LINKER_LAUNCHER=vcache
```

Without the second pair the generated rule calls the driver directly. A full
LLVM build configured that way cached 7,877 compiles and zero links, with no
error anywhere to say so. Check the generated rule rather than assuming:

```console
$ grep -m1 -A1 '^rule CXX_EXECUTABLE_LINKER' CMakeFiles/rules.ninja
```

**Sub-builds need it passed again.** Each entry in `LLVM_ENABLE_RUNTIMES`, and
compiler-rt's builtins, is a separate CMake project that does not inherit
either launcher; they take `RUNTIMES_CMAKE_ARGS` and `BUILTINS_CMAKE_ARGS`.
Projects with nested CMake builds generally have some equivalent.

**CMake has no launcher for assembly.** `CMAKE_<LANG>_COMPILER_LAUNCHER`
supports C, CXX, Fortran, ISPC, OBJC, OBJCXX, CUDA and HIP -- not `ASM`. So
`.S` sources compile outside the cache, and with `-g` they record the absolute
source path in `.debug_line`, which makes the object differ per checkout. That
is invisible until it propagates: in LLVM, four BLAKE3 `.S` objects made
`libLLVMSupport.a` differ between two checkouts, and every link that pulls in
that archive then missed.

Nothing vcache can fix from its side. `-Wa,--debug-prefix-map` does not remap
it either; building the assembly without debug info does, and the objects then
match byte for byte. Worth knowing before concluding that link caching does not
work on a project.

### Debugging a link miss

`VCACHE_LOG` names the input that changed or the path that stopped being
absent, which is usually the whole answer.

## Flags that write a second output file

A cache entry holds the object, the dependency file and, for split DWARF, the
`.dwo` ([below](#split-dwarf)), and nothing else. Some flags make the compiler
write another *companion* file next to the object — coverage notes, a
compilation-database fragment — and replaying such an entry would return a
correct object while that companion silently never appeared. The build looks
successful; the breakage shows up later and somewhere else, when gcov finds no
data or a tool finds a fragment missing.

vcache therefore declines to cache them, reporting `second output file` as the
uncacheable reason:

| Flag | Companion file |
| --- | --- |
| `--coverage`, `-ftest-coverage`, `-fprofile-arcs` | `.gcno` |
| `-fstack-usage` | `.su` |
| `-fcallgraph-info` | `.ci` |
| `-fdump-*` | gcc dump files |
| `-ftime-trace` | `.json` |
| `-fsave-optimization-record`, `-foptimization-record-file=` | `.opt.yaml` |
| `-MJ FILE` | compilation-database fragment |
| `-serialize-diagnostics FILE` | `.dia` |
| `-gen-cdb-fragment-path DIR` | cdb fragments |
| `-fabsent-deps=FILE` (an out-of-tree gcc and clang patch) | paths probed and not found |

### Split DWARF

`-gsplit-dwarf` (or `-gsplit-dwarf=split`) is cached with its `.dwo`: the entry
holds both, and a hit writes the `.dwo` first, then the object. The last of
`-gsplit-dwarf`, `-gsplit-dwarf=single` and `-gno-split-dwarf` decides;
`-gsplit-dwarf=single` keeps the debug sections inside the object and writes no
`.dwo`. Whether a split compile writes one also depends on the driver and the
other flags (gcc writes a stub even at `-g0`, clang none), so the entry holds
whatever the compile wrote.

The object records its `.dwo` by name: `-o` as spelled, extension replaced
(`-o CMakeFiles/t.dir/a.cc.o` records `CMakeFiles/t.dir/a.cc.dwo`). Prefix maps
do not rewrite that name, so it goes into the key as typed:

- A relative `-o`, as CMake, ninja and kbuild write it, is the same in every
  checkout, and split compiles share entries across checkouts like any other.
- An absolute `-o` names each checkout's own `.dwo`, so its entries hit only in
  that checkout.

vcache compiles to a temporary and gives the `.dwo` the caller's name: through
`-Xclang -split-dwarf-file` and `-split-dwarf-output` with clang, and through
`-dumpdir`, `-dumpbase` and `-dumpbase-ext` with gcc 11 and later, which then
writes the `.dwo` in place. It declines, as `second output file`, gcc before
11, `-S`, a PCH, a compile without `-o`, an `-o` whose file name starts or ends
with a dot, and clang's `-working-directory`. A caller's own `-dumpdir`,
`-dumpbase`, `-dumpbase-ext` or `-Xclang -split-dwarf-*` is an
`unsupported flag`.

**Finding the `.dwo` in a debugger.** The object's compilation directory is
canonical and the `.dwo` name is relative to it, so a debugger finds the `.dwo`
only when run from the build directory, or for an executable in the build root.
Elsewhere, name the build directory before the debugger reads the program:

```
gdb -iex "set debug-file-directory /usr/lib/debug:/home/you/proj/build" prog
(lldb) settings set target.debug-file-search-paths /home/you/proj/build
```

In gdb the setting must come from `-iex` or a home init file: given with `-ex`,
or in a `./.gdbinit`, it runs after the symbols are read, and `substitute-path`
does not apply to `.dwo` lookup. `dwp -e prog` resolves the names the same way
and fails; give `dwp` the `.dwo` files instead.

## Root mapping

This is the setting that makes vcache worth using. Everything else is
housekeeping.

A **root** is a directory whose location must not affect the cache key. vcache
rewrites it to a stable **canonical prefix** on the compiler command line, via
`-ffile-prefix-map` for gcc/clang and `--remap-path-prefix` for rustc. Two
checkouts in different places then produce byte-identical objects and share one
cache entry.

### Spec syntax

A root spec takes three forms:

| Spec | Canonical prefix | Use when |
| --- | --- | --- |
| `/home/you/proj` | `/vcache/proj` (basename) | the directory name is the same everywhere |
| `/home/you/proj=myapp` | `/vcache/myapp` | directory names differ between machines |
| `/home/you/proj=/usr/src/myapp` | `/usr/src/myapp` | you want to choose the path that lands in debug info |

Relative paths are resolved against the current directory. Symlinks are
resolved, and the spelling you wrote is kept as an alias for the same prefix, so
a tree reached either way maps identically. A root that does not exist yet is
accepted (useful for generated-source directories) and handled lexically.

One spelling is *not* matched: a path carrying redundant separators or `.`
components, such as `/build//proj/src/a.cc`. It names the same file, but gcc
compares `-ffile-prefix-map` by literal prefix too, so recognising it on
vcache's side alone would canonicalise the text vcache hashes while leaving the
real path in the object — two trees agreeing on a key while their objects
differ. Such a path gets no mapping and no sharing instead, which costs hits and
never correctness. It arises in practice when a build directory is built from a
variable that already ends in a slash: `$TMPDIR` on macOS does.

The middle form is the one to reach for in practice: if one machine has
`/home/alice/checkout` and another has `/build/ci-123`, the basename default
gives them different prefixes and they will never share.

### Setting roots

```console
# Command line, repeatable, highest precedence
$ vcache --vcache-root=/home/you/proj=myapp --vcache-root=/opt/toolchain g++ ...

# Environment, colon-separated like PATH
$ export VCACHE_ROOTS=/home/you/proj=myapp:/opt/toolchain

# Config file
```
```toml
[vcache]
roots = ["/home/you/proj=myapp", "/opt/toolchain"]
```

Specs from all three sources are combined, not overridden.

### Ordering and overlap

Roots may nest. The most specific one wins:

```toml
roots = ["/work=tree", "/work/vendor/thirdparty=vendor"]
```

`/work/vendor/thirdparty/x.h` maps to `/vcache/vendor/x.h`, and `/work/src/a.cc`
to `/vcache/tree/src/a.cc`. vcache emits the underlying `-ffile-prefix-map`
flags most-general-first, because gcc resolves overlapping maps last-match-wins;
you do not need to order the specs yourself.

Two roots resolving to the same canonical prefix would alias distinct trees onto
one cache key. vcache detects this, warns, and disambiguates by appending an
index (`/vcache/name-2`).

### The build directory

`DW_AT_comp_dir` in an object file records the **working directory**, not the
source directory, so an unmapped build directory defeats sharing even when the
source tree is mapped correctly.

vcache therefore adds the current directory as a root automatically, named
`cwd`, unless it is already inside a configured root. Set `map_cwd = false` /
`VCACHE_MAP_CWD=0` to disable, or `cwd_name` / `VCACHE_CWD_NAME` to rename the
canonical prefix.

### Checking what you got

```console
$ vcache --show-roots
/home/you/proj -> /vcache/myapp
/home/you/proj/build -> /vcache/cwd
```

If two machines' right-hand sides differ, they will not share entries. That is
the single most common cause of an unexpectedly cold cache.

### Debugger setup

Because paths in debug info are canonical, tell your debugger where the sources
really are:

```
(gdb)  set substitute-path /vcache/myapp /home/you/proj
(lldb) settings set target.source-map /vcache/myapp /home/you/proj
```

Or choose a canonical target that is a plausible absolute path
(`--vcache-root=/home/you/proj=/usr/src/myapp`) and place the sources there once
on the machine that does the debugging.

## Incoming prefix-map flags

If the compiler command line already contains `-ffile-prefix-map`,
`-fdebug-prefix-map`, `-fmacro-prefix-map`, `-fprofile-prefix-map` or
`--remap-path-prefix`, vcache must decide what to do about it.

| Policy | Behaviour |
| --- | --- |
| `error` *(default)* | Refuse to run and explain the options. Nothing is compiled. |
| `strip` | Remove the caller's flags; vcache's mapping applies. Compilation is cached. |
| `keep` | Pass the caller's flags through untouched. The compilation is **not** cached and counts as *uncacheable*. |

The default is `error` because vcache's job is deciding which paths end up in
your output. Silently overriding a mapping the build system deliberately asked
for would change its artifacts without telling anyone, and gcc's
last-match-wins resolution makes the combination genuinely ambiguous.

```console
$ vcache --vcache-allow-prefix-maps g++ ...              # shorthand for =strip
$ vcache --vcache-incoming-prefix-maps=keep g++ ...
$ export VCACHE_INCOMING_PREFIX_MAPS=strip
```
```toml
[vcache]
incoming_prefix_maps = "strip"
```

An unrecognised policy name is rejected outright rather than silently falling
back to something permissive.

## Disk cache

The local layer, and the first one consulted.

```toml
[cache.disk]
enabled = true
dir     = "~/.cache/vcache"    # ~ is expanded
size    = "20G"
```

Entries are stored at `<dir>/<first-2-hex-of-key>/<rest>`, sharded 256 ways.
Each store checks only its own shard against `size / 256` and evicts
least-recently-used entries within it, which bounds eviction work to 1/256th of
the cache and keeps it cheap enough to run inline during a build. `size` is a
budget, not a hard limit: a shard is trimmed to 80% of its share when it exceeds
it.

`vcache --trim` sweeps every shard on demand; `vcache --clear` empties the cache
and resets counters.

Link outputs, and Rust outputs of 4 MiB or more, are stored beside the entries
as `<digest>.linkout` and `<digest>.rustout` files in the same shards, and a
hit clones them (a reflink on a Linux filesystem that supports one; a plain
copy elsewhere, macOS included) and hashes the clone before publishing it. They count against `size` like entries. Rust keeps
them only when S3 is off; with S3 configured every Rust output stays inside its
entry.

Statistics live in `<dir>/stats` and are updated under `flock(2)`: one counter
per line, then one `reason<TAB>name<TAB>count` line per non-zero reason. Older
versions read only the leading counters, and drop the reason lines when they
next update the file. Memoised compiler fingerprints live in `<dir>/compilers/`,
and the digests of rustc `--extern` files and of the files C/C++ manifest
states list, keyed by device, inode, size, mtime and ctime, in
`<dir>/filehash/`; `vcache --trim` removes those not rewritten for 30 days, and
`vcache --clear` removes them all. They are written without `fsync`: a memo
lost in a crash costs one re-hash.

## S3 cache

The optional shared layer, consulted after disk. Setting `bucket` enables it.

```toml
[cache.s3]
bucket   = "my-build-cache"
region   = "us-west-2"
prefix   = "vcache/"
timeout  = 30
```

```console
$ export VCACHE_S3_BUCKET=my-build-cache
$ export VCACHE_S3_REGION=us-west-2
$ export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
```

Credentials come from the standard `AWS_ACCESS_KEY_ID`,
`AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` variables. There is no support
for profile files or IMDS; export the variables, or use `no_credentials` for a
public read-only bucket.

Requests are signed with AWS Signature Version 4, with no SDK. A compile only
ever issues `GET` and `PUT` of a single object. `vcache --trim` additionally
uses `ListObjectsV2` and `DELETE`, so a role that only ever compiles needs
`s3:GetObject` and `s3:PutObject`, while a role that also trims needs
`s3:ListBucket` and `s3:DeleteObject`.

### Non-AWS endpoints

MinIO, Ceph and similar gateways need an explicit endpoint, and usually
path-style addressing:

```toml
[cache.s3]
bucket     = "builds"
endpoint   = "http://minio.internal:9000"
path_style = true
region     = "us-east-1"      # still required; part of the signature scope
```

### Behaviour

Reads walk disk then S3 and stop at the first hit. A remote hit is written back
into the local layer, so it serves the rest of the build locally. Writes go to
every writable layer.

Any transport, authentication or timeout failure is reported as a **miss**: an
unreachable shared cache slows a build down, it never breaks one. HTTP 403 is
treated like 404, since buckets without `ListBucket` permission return it for a
missing key.

libcurl is loaded with `dlopen` the first time an S3 layer is constructed, so a
disk-only build never maps it. If S3 is configured and libcurl is not
installed, vcache prints one warning and continues with the local cache.

### Expiry and size

```toml
[cache.s3]
ttl_days     = 30      # 0 disables expiry
refresh_days = 15      # the default: half of ttl_days; 0 disables refreshing
size         = "500G"  # 0, the default, means no cap
```

`ttl_days` is enforced **on read**, not only by `--trim`: an object older than
the window is treated as a miss even if nothing has trimmed the bucket and no
lifecycle rule exists. That deliberately does not depend on anyone remembering
to trim, or on a bucket rule being present and correctly scoped. Age comes from
the object's `Last-Modified`; if that header is missing or unparseable the entry
is served rather than refused, because losing a good cache to a header quirk is
worse than serving something slightly stale.

Reading an object does not change its `Last-Modified`, so on its own the TTL
measures time since an entry was **written**, not since it was last used. An
entry hit by every build would still expire `ttl_days` after it was stored,
and everything stored in one warm-up would expire on the same day. So a hit on
an entry at least `refresh_days` old also **refreshes** it: vcache copies the
object onto itself on the server (`CopyObject` with
`x-amz-metadata-directive: REPLACE`), which gives it a new `Last-Modified`
without uploading it again. That also restarts a bucket lifecycle rule's clock,
which counts from the same write.

- The default, half the TTL, keeps an entry in use from ever expiring while
  costing one extra request per entry per half-TTL. Entries nobody reads still
  expire on schedule.
- With `ttl_days = 0` there is no default refresh age, but an explicit
  `refresh_days` still applies; that is how to keep a bucket's own lifecycle
  rule from expiring entries in use. A `refresh_days` at or above `ttl_days`
  can never fire, and vcache warns about it.
- The copy is a write: it needs `s3:PutObject` (as stores already do), and a
  read-only client (`VCACHE_READONLY`, `no_credentials`) never refreshes.
- It happens after the hit has been served and never changes the outcome: a
  copy that fails is logged (`VCACHE_LOG`) and the entry simply ages as
  before. An entry already past the TTL is a miss and is not revived.
- Several machines hitting the same old entry at once may each copy it. That is
  harmless: the copies are idempotent, and the first one to land resets the age
  the others then see.

`size` is a byte budget for this layer, and unlike the disk budget it is
enforced **only** by `vcache --trim`, never during a compile. Two reasons:
enforcing it inline would mean a bucket listing per compilation, and the bucket
is usually shared, where evicting other machines' entries is not a decision an
ordinary build should be making. For the same reason it defaults to *uncapped* —
a cap that every client enforced would let one machine's small setting evict
work the rest of the fleet is still using. The disk layer can default to a
budget because that cache belongs to one machine.

`vcache --trim` lists every object under the prefix, deletes those past the
TTL, and then — if a cap is set and the remainder is still over it — deletes
oldest-first down to 80% of the budget, the same overshoot the disk layer uses
so the next trim is not triggered by a single store. It reports what it did and
exits non-zero if the listing or any delete failed, so a scheduled trim that is
quietly doing nothing is visible.

A bucket lifecycle rule remains the better primary mechanism where you control
the bucket: it costs nothing, runs server-side, and cannot be skipped. vcache's
TTL is the belt to that braces — it bounds what a build can be handed
regardless of what the bucket is configured to do. Keep the rule's expiration
at least as long as `ttl_days`: refreshing keeps live entries younger than
`refresh_days`, which only protects them from a rule that waits longer than
that.

### Auto-disable rules

S3 turns itself off, with a warning, if:

- it is enabled but no `bucket` is set; or
- credentials are absent and `no_credentials` is not set.

## Cache daemon

`daemon.mode` (`VCACHE_DAEMON`) sends lookups and stores through one
long-lived process per cache directory instead of opening the cache layers in
every compile. With the daemon, S3 uploads run in the background and S3
connections are reused between compiles. It is `off` by default. `on` uses a
running daemon, and `auto` starts one when none is running. Either way, a
compile falls back to in-process layers whenever the daemon is unavailable.

A daemon serves only clients whose cache settings match its own: the
directory, the size, read-only, and the bucket, prefix, endpoint and identity.
A client that differs is refused and runs in-process. Because uploads are
asynchronous, `--error-on-cache-media-failure` reports a failed upload when
`vcache --stop-daemon` runs, not during the compile.

`daemon.single_flight` and `daemon.admission` default to false. Enabling either
opens one compile session on each cache miss; read-only clients and daemon-off
invocations skip it. Scheduling operations build on this protocol version 2
session; lookups and stores keep their own connections.

These switches belong to each client. A daemon started by a client with the
switches off also serves scheduling requests from clients that enable them.
Admission reserves memory before the actual compile or link. It samples
memory through `/proc`, so it only has an effect on Linux; elsewhere the
daemon logs "admission unavailable" once and grants every request. It uses the
largest recorded RSS for the cost key, or `daemon.default_compile_kb` (2 GiB)
and `daemon.default_link_kb` (4 GiB) when no usable record exists. These positive
integer defaults are in kB. Within the daemon lifetime, a matching cost key also
uses at least the observed peak sum of the live compiler tree's RSS. This can
exceed the largest descendant peak recorded by `wait4` in the cost file.
A wait lasts at most ten minutes, enforced by the server; reaching that
bound or losing the daemon runs the compiler unreserved and logs the decision.

`daemon.jobserver` (`VCACHE_DAEMON_JOBSERVER`) adds a fixed fifo of job slots
that make, ninja and cargo share. `daemon.jobserver_jobs`
(`VCACHE_DAEMON_JOBSERVER_JOBS`) is total slots N; the fifo holds N-1 tokens
because each client already owns one. Unset means the machine's online CPUs.
0, a negative value, or a value above the platform integer maximum warns and
does the same. `vcache --jobserver-env` prints the `MAKEFLAGS` line, or
exits 1 when no pool is running, the path is not a fifo, or `make` is older
than GNU make 4.4 (`VCACHE_JOBSERVER_ANY_CLIENT=1` skips that check for other
clients). The pool is Linux only. See
[daemon.md](daemon.md) for the protocol and the tool versions.

When admission requests wait, the pool withdraws unused shared tokens every
500 ms, down to `daemon.jobserver_min_jobs`. A floor larger than the pool is
clamped to its size with a warning. An invalid floor warns and retains the
configured positive value. After the queue drains and available memory exceeds
both default estimates, it restores one token per tick. With no
admission requests the pool stays fixed. Each top-level build has an implicit
slot, so concurrent builds can run `N-1 + builds` jobs before withdrawals.

See [daemon.md](daemon.md) for the commands, the files it keeps, running it
under systemd, and measurements.

## Cache behaviour switches

| Variable | Effect |
| --- | --- |
| `VCACHE_DISABLE=1` | Run the compiler directly. No lookup, no store, no statistics. |
| `VCACHE_READONLY=1` | Look up and serve hits, never store. Also `vcache.read_only`. |
| `VCACHE_RECACHE=1` | Ignore hits, always compile, and overwrite the entry. Useful for repairing a cache you suspect is wrong. |

`read_only` applies to every layer, including S3.

## Cache key inputs

Understanding what is *not* in the key explains most surprising hits and misses.

**In the key:** a key-format version; compiler identity; the resolved native
target, if any; the sorted set of canonical root targets; codegen-affecting
flags with paths canonicalised; the preprocessed source text with linemarker
paths canonicalised; and any variables named in `hash_env_vars`.

For Rust, the sources rustc's `--emit=dep-info` lists stand in for the
preprocessed text. The same output names every variable the crate read through
`env!` or `option_env!` (its `# env-dep:` lines), and each goes into the key as
its name plus its raw value, or a marker for unset. Values are not
canonicalised, because rustc does not remap them and a path such as `OUT_DIR`
may end up in the artifact, so a crate that reads a path-valued variable hits
only where that value is the same, unless the variable is named in
`rust_path_env_vars`.

**Deliberately not in the key:**

- `-I`, `-D`, `-U`, `-include`, `-isystem` and friends. Their entire effect is
  already visible in the preprocessed text. Hashing them would make
  `-I/home/a/proj/inc` and `-I/work/b/proj/inc` derive different keys for
  identical input — exactly the failure vcache exists to fix. A consequence
  worth knowing: adding an unused `-DFOO` still hits.
- `-o`. The output location does not change the object's contents.
- Local root paths. Only the canonical targets participate.

### Data pulled in behind the preprocessor's back

vcache hashes what the preprocessor produces, so anything the *assembler* reads
is invisible to it. The case that matters in practice is `.incbin` in inline
assembly — the pattern behind Firedancer's `FD_IMPORT_BINARY` and similar
"embed this blob in the object" macros. Change the blob without changing a
byte of source, and the preprocessed text is identical, so vcache serves the
object built from the old blob. (ccache handles this by refusing to cache any
translation unit containing `.incbin` at all.)

Two things usually save you, and it is worth knowing which one you are relying
on:

- Build systems that do this generally already pass a digest of the embedded
  files as a `-D`, precisely to bust ccache and sccache. That reaches vcache's
  key **only under `-g3`/`-ggdb3`**, where gcc writes command-line `#define`s
  into its `-E` output. At `-g` or lower it does not, and the protection is
  silently gone.
- Failing that, name the blob in `hash_env_vars` or regenerate a header from
  it, so the dependency is visible in the text.

### `hash_env_vars`

For builds where an environment variable reaches the output without appearing on
the command line — `SOURCE_DATE_EPOCH` being the usual case:

```toml
[vcache]
hash_env_vars = ["SOURCE_DATE_EPOCH"]
```
```console
$ export VCACHE_HASH_ENV_VARS=SOURCE_DATE_EPOCH,BUILD_FLAVOUR   # comma-separated
```

### `rust_path_env_vars`

cargo sets `OUT_DIR` for every crate with a build script to a directory inside
that checkout's target directory, and the usual crate reads it only to
`include!` generated code. Keyed raw, every such crate misses in every other
checkout. Naming the variable here keys its value canonicalised through the
roots, so with the target directory under a root the crate hits elsewhere:

```toml
[vcache]
rust_path_env_vars = ["OUT_DIR"]
```
```console
$ export VCACHE_RUST_PATH_ENV_VARS=OUT_DIR   # comma-separated
```

The value is canonicalised wherever it is compared: in the key, in the Rust
manifest, and in the `# env-dep:` line of the cached dep-info. A hit writes that
line back with the variable's current value, spelled exactly as cargo set it, so
cargo does not see a changed variable and rebuild. A value outside every root is
keyed as it is.

List only variables that crates use to locate files, as `include!` uses
`OUT_DIR`. A crate can still bake the value into its artifact, as
`const DIR: &str = env!("OUT_DIR")` does. After each compile vcache searches every
output and rustc's diagnostics for the local value verbatim, and if it is there
the entry is not stored; `--show-stats` counts those runs as `env path in output`.
That search is a heuristic. It does not see a value the crate derives from the
path (`env!("OUT_DIR").len()`, a hash of it) or one stored compressed, as in
dylib and proc-macro metadata, and such an entry would serve one checkout's path
to another.

### `native_target`

`-march=native`, `-mtune=native` and `-mcpu=native` are the one case where the
command line does not say what the compiler will do: the same six characters
mean AVX-512 on one machine and SSE4.2 on the next. Hashing the flag text alone
would let those two machines share an entry, and the object one of them gets
back would use instructions its CPU does not have.

By default vcache asks the compiler instead. Before the first such compilation
it runs `<compiler> -march=native … -E -dM -x <lang> /dev/null` and hashes the
result into the key. The macro dump names every enabled ISA extension and the
selected tuning model (`__AVX512F__`, `__tune_znver4__`, …), so two hosts that
would generate different code derive different keys, and two identical hosts
share entries as usual — including through S3.

| Mode | Meaning |
| --- | --- |
| `resolve` *(default)* | Probe the compiler and put the answer in the key. |
| `uncacheable` | Do not cache such compilations at all. |

```toml
[vcache]
native_target = "resolve"
```
```console
$ export VCACHE_NATIVE_TARGET=uncacheable
```

The probe costs about 7 ms, so its result is memoised in the cache directory
against the compiler's identity, the flags, and the machine's hostname and
architecture. That last part matters if — unusually — you point `VCACHE_DIR` at
a directory shared between machines: hosts are told apart by hostname there, so
if several machines with different CPUs share both a cache directory *and* a
hostname, choose `uncacheable`.

If the probe fails for any reason, the compilation is treated as uncacheable
rather than being cached under a guess.

### `dep_scan`

A `-M`/`-MM` run with no `-c` produces a dependency list and nothing else. Some
build systems — Firedancer's, for one — run one per translation unit alongside
the compile, so on a large tree they are half of all compiler invocations.

They cannot be keyed the way a compile is. That key comes from preprocessed
text, and for a `-M` run the preprocessor *is* the work. Measured on one
115-header unit:

| | |
| --- | --- |
| the `-M -MP` run itself | 16 ms |
| `-E`, to derive an ordinary key | 20 ms |
| hashing all 115 headers (753 KiB) | ~1 ms |

Preprocessing to save preprocessing is a losing trade, so these are cached
against a **manifest** instead. The key covers the command line — including
`-I`, `-D` and friends, since there is no preprocessed text to stand in
for them — plus the compiler, the resolved native target, the roots, any
`hash_env_vars`, and the source's canonical path and contents. Paths are
canonicalised through the roots, including paths joined to flags such as
`-I/abs/inc` and `-isystem/abs/inc`; macro values remain as written.
Per-checkout roots, or the same relative
path under each checkout's mapped working directory, still share an entry.
Identical sources at different canonical paths do not, since their includes
resolve to different files. The entry stores every file the scan read with its
digest, and a hit is served only once all of them still hash the same. Nothing
is trusted on mtime.

One manifest holds up to eight remembered header states, so alternating between
two branches keeps hitting rather than overwriting one state with the other.

| Mode | Meaning |
| --- | --- |
| `manifest` *(default)* | Cache scans; verify by hashing the recorded files. |
| `uncacheable` | Run the compiler. Same as not caching them. |

```console
$ export VCACHE_DEP_SCAN=uncacheable
```

**The limitation worth knowing.** A manifest records the files a scan *did*
read, so it cannot notice a file that was not there at the time. Create a header
that would have been found earlier on the include path than the one recorded,
change nothing else, and a scan can still hit and return the old answer. Adding
or removing an `#include` in a source file does not have this problem — the
source's contents are in the key. Changing `-I` does not either — the flags are
in the key. It is specifically *creating a file that shadows an existing one*
that this mode cannot see, which is the same trade ccache's direct mode makes.
`-MG`, which lets a dependency name a file that does not exist yet, is not
cached at all for the same reason.

### `cxx_manifest`

Every C or C++ lookup has to know the preprocessed text before it can compute
the key, and producing it is most of what a hit costs. On `src/daemon/server.cc`
(about 410 headers) a hit took 69 ms with clang++ and 88 ms with g++ through the
preprocessor, and 6 ms and 9 ms through the manifest. With
`cxx_manifest` on, a lookup first asks a **manifest**, as
[`dep_scan`](#dep_scan) and [`rust_dep_info`](#rust_dep_info) do. This is
ccache's depend mode. It is **off by default**, because it trades exactness
for that speed: see "The limitation worth knowing" below before turning it on.

The manifest key covers what is known before the preprocessor runs: the
compiler and the resolved native target, the roots, the working directory, the
source's canonical path and its spelling on the command line, the source's
contents, the whole command line except the output and depfile paths (`-I`,
`-D` and `-include` included; the paths in include-path flags are
canonicalised, while `-D` values and `-B` are kept as written), the files named
by keyed flags, `hash_env_vars`, `CPATH` and its siblings, the variables the
driver itself reads (`SDKROOT`, `DEVELOPER_DIR`, `TOOLCHAINS`,
`CCC_OVERRIDE_OPTIONS`, `GCC_EXEC_PREFIX`, `COMPILER_PATH` and every
`*_DEPLOYMENT_TARGET`), the contents of any include-path argument that names a
file rather than a directory (a clang header map, `-I foo.hmap`), and each
precompiled header the command names (below). A state lists the files an
earlier compile read, with their digests, the paths it probed and did not find,
and the key that compile was stored under. A lookup re-hashes the files of each
state and checks its absent paths are still absent, and serves the first state that
matches in full; an unchanged file costs a `stat` and a read of its memo,
because digests are memoised by device, inode, size, mtime and ctime, and an
absent path one `lstat`. Nothing is trusted on mtime alone. A manifest keeps up
to eight states, newest first. A state recorded again with the same files,
digests and absent paths replaces its older copy; states that differ in those
stay apart even when they name the same key, so a header edited only in a
comment and then restored still finds the state from before the edit.

On a miss the compile records the state from its own depfile and from a trace
of it. A command with `-MD` already writes a depfile; a command with no
dependency flags gets `-MD -MF <scratch> -MT <output>` added, which changes no
byte of the object and leaves no file in the tree. The compile runs with
`vcache-fstrace.so` preloaded, as a cached link does, and the trace adds the
files the compiler opened that the depfile does not name (a header
`__has_include` found, a `.gch` gcc used, a driver config file) and the paths
it probed and did not find, the system's include directories included. The
compiler's executables, the shared objects they load and its own trees
(`lib*/gcc`, `libexec/gcc`, `lib/clang`) outside every include directory are
left out: the compiler fingerprint stands for them. On `src/daemon/server.cc` a
state holds 1091 absent paths under g++ and 902 under clang++, and a hit takes
5.9 ms and 6.1 ms (min of 30; median 7.4 and 7.5), against 5.8 ms and 5.5 ms
(median 6.7 and 6.7) before the trace. The result is stored under the ordinary
preprocessor key, so a tree with `cxx_manifest` off hits entries a tree with it
on stored, and the reverse. A hit logs
`cxx manifest hit on disk: <key> state 1 of 1; preprocessor skipped`, and
`--show-stats` counts it as a hit and again under `manifest hits`.

A lookup the manifest does not answer but the preprocessor key does (a header
edited only in a comment, a clang PCH rebuilt with other bytes and no side
file, an entry stored with `cxx_manifest` off) records a state too, so the next
lookup skips the preprocessor. It comes from the `-E` run, which after a
manifest miss gets `-MD -MF <scratch>` and the tracer, or a patched compiler's
`-fabsent-deps=<scratch>`, exactly as a recording compile does; neither changes
the preprocessed text or a key. The same rules decline it as decline a miss's
state (below), and clang's `-working-directory` declines it too. The log says
`cxx manifest: recorded a state from the preprocessor run`, and `--show-stats`
counts it under `pp hits recorded`. On a preprocessor miss what the `-E` run
saw is dropped; the compile records the state. With `-MMD` (kbuild's
`-Wp,-MMD,<file>`) the compile's depfile leaves system headers out, so there
the state comes from the `-E` run on a miss as well.

| Setting | Meaning |
| --- | --- |
| `true` | Look up and record manifest states. |
| `false` *(default)* | Preprocess on every lookup. Entries are shared with `true`. |

```toml
[vcache]
cxx_manifest = true
```
```console
$ export VCACHE_CXX_MANIFEST=1
```

`cxx_manifest_trace` (`VCACHE_CXX_MANIFEST_TRACE`) chooses where a state comes
from:

| Setting | Meaning |
| --- | --- |
| `true` *(default)* | The depfile and a trace of the compile. |
| `false` | The depfile alone, with the gcc rules below and the shadowing hole; with a compiler whose `-v` ends in `absent-deps-1` or `absent-deps-2`, the depfile and, with `cxx_manifest_absent_deps` on, that compiler's own list of what it did not find (below). |

A compiler built with an absent-deps patch prints `absent-deps-1`
(gcc) or `absent-deps-2` (clang) after its version and, given
`-fabsent-deps=FILE`, writes there every path the preprocessor looked for and
did not find. Version 2 also lists what clang's driver probed and did not find
(its `.cfg` files, the GCC installation candidates, the distro files). Its
depfile also names a header `__has_include` found and the PCH it read. The
trace stays the first source for such a compiler too: it also sees what the
driver reads (and gcc's driver probes, such as its `specs`), which the list does
not name and leaves to the compiler fingerprint,
and on `src/daemon/server.cc` recording from the list was not measurably
cheaper. The list is the second source, with `cxx_manifest_absent_deps` on: where the compile has no tracer (any of
the reasons below, `cxx_manifest_trace = false` among them), it gets
`-fabsent-deps=<scratch>` beside the `-MD` vcache adds, and the log says `no
tracer at '...'; recording from the compiler's absent list` (or `tracing is
off; ...`) and then `cxx manifest: recorded from the compiler's absent list: N
files, M absent paths`. With a tracer the flag is not passed. The `-E` run gets
its own flag on the same terms, for the state a preprocessor hit records. The
paths are stored as the trace's are, through the roots and as the highest missing
ancestor, and the gcc `.gch` and `__has_include` rules below do not apply to a
state from the list, which holds the probes. From the depfile alone they apply
to a patched compiler too: its depfile names a header `__has_include` found,
but not a probe that found nothing. A listed path that exists when the state is
recorded is a compiler fault, and no state is recorded (`not recording: the
compiler listed <path> as absent but it exists`). A version vcache does not
know (`absent-deps-3` and up) is never asked for its list, and the log names
the version; nor is clang under `-working-directory`, whose list is relative to
that directory, and which records no state at all. To compare the two sources, set `cxx_manifest_trace = false`
for the list and leave it on for the trace. `cxx_manifest_absent_deps`
(`VCACHE_CXX_MANIFEST_ABSENT_DEPS`) turns the list on. It is off by default:
stock compilers write no list, and the patch is not published.


| Setting | Meaning |
| --- | --- |
| `true` | Without a tracer, record a patched compiler's states from its list. |
| `false` *(default)* | Without a tracer, record them from the depfile alone, with the gcc rules below. |

The caller's own `-fabsent-deps=FILE` is still declined (see
[Flags that write a second output file](#flags-that-write-a-second-output-file)).

A state comes from the depfile alone (or a patched compiler's list), with a
`cxx manifest: ... recording from the depfile` log line that says why, whenever
the trace is not available: no `vcache-fstrace.so` beside the binary (or where
`VCACHE_TRACER` points), one that is not an ELF shared object of vcache's own
class and machine, a host other than Linux, `LD_PRELOAD` already set, no
process that loaded the tracer (a statically linked compiler), a trace the
tracer marked incomplete or that does not parse, a trace in which no compiler
front end (`cc1`, `cc1plus`, `clang`) ran -- a launcher such as `ccache gcc`
serving a hit of its own reads every header but probes nothing -- a missing
`-I` directory the trace does not show being probed, or a trace that does not
show every file the depfile names being read: a compiler process that did not load
the tracer (another ELF class, a `-B` wrapper that drops `LD_PRELOAD`) recorded
nothing of what it probed. When ld.so refuses to preload the tracer in some
process of the compile, its "cannot be preloaded" lines naming the tracer are
taken out of the compile's stderr, so neither the miss nor a later hit prints
them, and the state comes from the depfile; the entry is stored as usual. A
refusal of any other object is the build's own and is kept. A trace found
unusable only after the compile gives the depfile alone, since the list was not
asked for.

A tracer whose path contains a space or a colon is not preloaded either: ld.so
splits `LD_PRELOAD` there.

Only a traced compile, or one that listed its probes, is protected against a
header created earlier on the include path than the one the state recorded, the
hole ccache's depend mode also has: a state from the depfile alone, on macOS
always and on Linux whenever neither is used, lists what was read but not what
was looked for. Where that matters, keep `cxx_manifest` off there.

The tracer runs inside every process of the compile. A compiler that cannot
have a library preloaded ahead of its own runtime -- one built with the shared
AddressSanitizer runtime aborts with "ASan runtime does not come first in
initial library list" -- fails under it. Set `cxx_manifest_trace = false`
(`VCACHE_CXX_MANIFEST_TRACE=0`) for such a compiler; its states then come from
the depfile, or from its list.

Some compiles keep to the preprocessor, with a `cxx manifest:` log line that
says why:

- `DEPENDENCIES_OUTPUT` or `SUNPRO_DEPENDENCIES` in the environment: gcc
  writes that file from the preprocessor, which a manifest hit does not run.
- `__DATE__`, `__TIME__` or `__TIMESTAMP__` on the command line, or in a file
  the depfile names: the digest stays the same while the expansion does not.
  A `.gch` or `.pch` a patched compiler's depfile names, other than one the key
  identifies, declines too: every PCH holds the name `__DATE__`, and the header
  it was built from, whose time macros matter, is not in the depfile.
- A file that changed after the compile started, which may not be the version
  the compile read.
- A file the compiler read, by the trace, that is gone by the time the state
  is recorded, other than an intermediate it also wrote.
- From the depfile alone under gcc, a `.gch` in a directory an `#include` could
  have searched that the command line does not name: gcc uses it without
  listing it or its header in the depfile. The trace sees it.
- From the depfile alone under gcc, a file outside the compiler's own include
  directories that uses `__has_include`. gcc's depfile does not name a header
  `__has_include` found and no `#include` read, so deleting it would go unseen;
  clang's does, and the trace does.

Under gcc that last rule matters in practice. Without the trace, a translation
unit whose headers use `__has_include` outside the compiler's own include
directories records no state and stays on the preprocessor; Boost's config
headers are one common source, as is any header on `CPATH` or
`C_INCLUDE_PATH`, which vcache does not count as the compiler's own. With the
trace such a unit records a state: `src/core/depfile.cc`, which includes Boost,
hits in 10.1 ms where the preprocessor took 292 ms. The compiler's own
directories come from `<compiler> -E -v`, run without the `CPATH` family and
memoised under `<dir>/sysinc/`, which `--trim` prunes like `filehash/` and
`--clear` empties. clang is unaffected: its depfile lists the files
`__has_include` found.

**Precompiled headers.** Neither compiler's depfile names the PCH it loaded,
so each PCH the command names (`-include-pch F`, `-Xclang -include-pch -Xclang
F`, or `-include H` with `H.pch` or `H.gch` beside `H`) joins the manifest key,
identified by the first of:

1. `<pch>.sum`, when it is not older than the PCH: what a build writes for
   ccache's `pch_external_checksum`, a digest of the PCH's inputs.
2. `<pch>.vcache-key`, under the same rule: a digest of the PCH's inputs with
   paths canonicalised, which vcache writes beside every PCH it builds or
   restores, so consumers in different checkouts share one identity.
3. The PCH's bytes.

A side file older than the PCH describes an earlier build of it and is
ignored.

**Commands the preprocessor cannot handle.** A PCH consumer whose command
lacks an include path the PCH's header needs compiles, but fails under `-E`,
since `-E` expands the header's text rather than loading the PCH. Without a
manifest that is a *preprocess failed* run. With one, the compile runs, and its
result is stored under a key derived from the manifest key and every recorded
file's digest, as ccache's depend mode keys every result. Only a manifest
lookup can find that entry.

**The limitation worth knowing.** It is why `cxx_manifest` is off by default.
A header created inside the compiler's own trees but outside its include
directories (say `/usr/lib/gcc/<target>/<n>/` itself) is not seen: the trace
leaves those trees to the compiler fingerprint. From the depfile alone -- on
macOS always, on Linux whenever the trace is not used -- the limitation is the
one `dep_scan` has, and ccache's direct and depend modes have: a depfile names
the files a compile read, not the paths it probed and did not find. Create a
header that shadows one earlier on the include path, change nothing else, and a
lookup can still hit with the old answer and serve a stale object. The same
holds for a header that `#include_next` or a `-F` framework search would now
find first, and, under gcc, for a `.gch` created later beside an included
header. The reverse, deleting a header that `__has_include` found but the
compile did not read, is covered for clang by its depfile and for gcc by the
rule above, except inside the compiler's own include directories. Set
`cxx_manifest = false` to make these cases exact.

### `rust_dep_info`

A Rust lookup has to know which files the crate reads before it can compute the
key, and the only way to ask is `rustc --emit=dep-info`. That run expands every
macro, so on a macro-heavy crate it costs seconds: for asupersync 0.4.2 it was
7.3 s per hit, against a 108 s compile. Once everything is cached, those runs
are most of what is left of a warm Rust build.

By default vcache answers from a **manifest** instead, the same way
[`dep_scan`](#dep_scan) does. The manifest key covers what is known before
rustc runs: the toolchain, the roots, the key flags, `--emit`, the crate root's
canonical path and contents, the names of the `--extern` crates, and any
`hash_env_vars`. The manifest remembers up to eight states, one per dep-info
run. Each holds the files that run listed with their digests, the variables
the crate read (with their raw values or unset), the digest of each `--extern`
dependency, and the full key those inputs produced. A lookup re-hashes the
files of each state, compares the variables and extern digests with this
invocation, and uses the first state that matches in full. Nothing is trusted
on mtime. A rebuilt dependency adds a state rather than a second manifest, and
a state that matches moves to the front, so the eight kept are the ones
used most recently.

Any mismatch, a missing manifest, or a state whose entry is gone falls back to
the dep-info run, which then records its state. A manifest hit counts as an
ordinary cache hit.

Measured on `syn` 2 with `features = ["full"]`, the vcache side of a hit,
including restoring the rlib, went from 166 ms to 53 ms.

| Mode | Meaning |
| --- | --- |
| `manifest` *(default)* | Skip the dep-info run when a remembered state still matches. |
| `always` | Run dep-info on every lookup, and leave the manifest alone. |

```toml
[vcache]
rust_dep_info = "always"
```
```console
$ export VCACHE_RUST_DEP_INFO=always
```

**The limitation worth knowing.** It is the same one `dep_scan` has. A state
records the files a dep-info run *did* read, so it cannot notice a file that
was not there at the time. Create a file that changes how a module resolves,
such as `helper.rs` beside a recorded `helper/mod.rs` (which rustc rejects as
ambiguous), or one that a proc macro finds by listing a directory, change
nothing else, and a lookup can still hit with the old answer. Editing a
`mod` or `include_str!` line does not have this problem, because the crate root
is in the manifest key and every other source is re-hashed. Changing a flag or
an extern does not either. Set `always` to make that case exact.

### `VCACHE_COMPILER_CHECK`

How the toolchain is identified:

| Mode | Meaning |
| --- | --- |
| `version` *(default)* | Hash of `<compiler> -v` output — version, target triple, configure flags. Machine-independent, so entries are shareable through S3. Memoised in the cache directory, so the extra process runs once per toolchain, not once per compilation. |
| `content` | Hash the compiler driver binary. Differs between machines even for identical toolchains. |
| `mtime` | Path, size and mtime only. Fastest, least safe. |

`version` is the default precisely because a shared remote cache is a first-class
use case and mtimes never agree across machines. An `absent-deps-<n>` token in
the banner is hashed with the rest: a compiler built with that local patch
produces the stock compiler's objects but not its depfiles, so the two do not
share entries. `content` and `mtime` still run `-v`, memoised the same way, to read that
token's version, but do not hash the banner.

## Logging and diagnostics

`VCACHE_LOG` takes a file path, or the literal `stderr`:

```console
$ VCACHE_LOG=stderr vcache g++ -c foo.cc -o foo.o
$ VCACHE_LOG=/tmp/vcache.log make -j16
```

Each line carries a timestamp and pid, so a parallel build stays readable when
many processes append to one file. Every cache decision is logged — the
preprocessing command, the computed key, hit or miss and from which layer, the
compile command, and the compiler's own stderr when preprocessing fails. A
compile or link that actually ran (a miss, including one that failed or was
killed) also logs `cost:` with its peak RSS, wall time and cost key. Hits do
not. A cost file that could not be written logs `cost: could not record` and
the build continues.

Inspection commands:

| Command | Shows |
| --- | --- |
| `vcache --show-config` | The fully resolved configuration, plus any warnings |
| `vcache --show-roots` | The root mapping for the current directory |
| `vcache --show-stats` | Counters, why runs were not cached, hit rate, cache size |
| `vcache --show-costs` | Per-operation memory and wall time, and the largest cost keys |
| `vcache --zero-stats` | Reset counters |
| `vcache --clear` | Delete all entries |
| `vcache --trim` | Evict until under the size limit |

`--clear` deletes cached entries. It leaves `<cache>/costs/` and the
compiler-version memos in place: those are local records, not results another
machine would share.

Cost records are written only while `daemon.single_flight` or
`daemon.admission` is on, and never by a read-only client, so with the
defaults `--show-costs` has nothing to show.

`--show-costs` prints one row per operation (`compile`, `rustc`, `link`) with
the number of observations and the median and maximum of `max_rss_kb` and
`wall_ms`, then up to ten cost keys with the largest peak and their canonical
source path.

`--show-stats --json` (or `-s --json`) prints one JSON object for scripts.
`counters` contains integer counts, including zeros; `reasons` maps the same
nonzero reason labels as the text report to counts. `cache_bytes` and
`max_bytes` are byte counts. `hit_rate_percent` is a number from 0 to 100,
or `null` before the first lookup. For example, to get the total hit count:

```sh
vcache --show-stats --json | jq '.counters | .hit_disk + .hit_s3'
```

This is a cumulative report, not the result of the last compile. It omits
paths, backend details and daemon status and does not contact the daemon.

`--show-stats` lists *manifest hits* under the two hit rows: the hits a
manifest answered, without running the preprocessor for C and C++ or the
dep-info run for Rust. They are part of the hit counts above them, not added
to them. *pp hits recorded* follows: the C and C++ hits the preprocessor key
answered that recorded a manifest state from the `-E` run, also part of the
hit counts.

`--show-stats` lists the reasons behind *uncacheable* and *preprocess failed*
indented under each, plus a *passthrough* row for runs that fell back to the
compiler after a local failure such as a missing temp directory. A reason is
shown once it is non-zero, under the same name its `VCACHE_LOG` line uses:

```
uncacheable         2
  link                1
  preprocess only     1
```

## Value formats

**Sizes** accept a decimal number and an optional suffix, case-insensitive:
`b`, `k`/`kb`/`ki`, `m`/`mb`/`mi`, `g`/`gb`/`gi`, `t`/`tb`/`ti`. All are powers
of 1024; `20G` means 20 GiB. A bare number is bytes. Unparseable values produce
a warning and leave the default in place.

**Booleans** in the environment accept `1`, `true`, `yes`, `on` and `0`,
`false`, `no`, `off`, case-insensitive. Anything else leaves the current value
alone. In TOML, use real booleans.

**Lists** differ by source, following each one's convention:

| Setting | Environment separator | TOML |
| --- | --- | --- |
| `VCACHE_ROOTS` | `:` (like `PATH`) | array of strings |
| `VCACHE_HASH_ENV_VARS` | `,` | array of strings |
| `VCACHE_RUST_PATH_ENV_VARS` | `,` | array of strings |

**Paths** expand a leading `~/` using `$HOME`.

## What is never cached

These fall through to the compiler unchanged and are counted as *uncacheable*.
A build always makes progress.

**C/C++:** linking (no `-c`); `-E` only; `-MG`; more than one input file;
input from stdin; no recognised source language; plain `.s` assembly (`.S` is
cacheable, since it is preprocessed); output to `/dev/null` or `-`;
an `.incbin` directive anywhere in the preprocessed text (see below);
`-save-temps`, `-fsyntax-only`, `-fpch-preprocess`,
`-specs=`, `-frepo`, `-fmodules`, PGO flags (`-fprofile-generate`,
`-fprofile-use`, `-fprofile-instr-use`, `-fauto-profile`),
`-fno-validate-pch`, `-fmodule-file=`, `-fmodule-map-file=`, `-fprebuilt-module-path=`;
malformed or deeply nested `@response-files`.

`.incbin` is the one on that list that is not a flag. It tells the *assembler*
to splice a file in verbatim, so neither the file's name nor its contents reach
the preprocessed text that vcache hashes: two compilations can preprocess
identically and still owe different objects. The Linux kernel embeds its
compressed image, its real-mode trampoline and its own `.config` this way — see
[linux-kernel.md](linux-kernel.md).

**Rust:** no `--out-dir`; no `--emit`; `--emit` with an explicit output path;
an explicit `-o`; more than one input file; input from stdin.

Additionally, `incoming_prefix_maps = "keep"` makes any affected compilation
uncacheable, and any internal failure (preprocessing error, temp-directory
failure, unreadable output) falls back to a plain compiler run.

`-C incremental=DIR` is cached. cargo passes it to every workspace crate in a
profile with incremental on, pointing into the target directory, so DIR is kept
out of the key the way `--out-dir` is and two target directories share entries.
Whether incremental is on stays in the key: it raises rustc's default
codegen-unit count, which changes the objects, so an incremental and a
non-incremental build of one crate get separate entries. An entry holds the
`--emit` artifacts only, never rustc's session state. A miss leaves that state
in DIR as usual; a hit leaves DIR untouched, so the first edit to that crate
after a hit compiles it from scratch once.

## Worked examples

### A single developer machine

Nothing but the root needs setting. Put it in the shell profile:

```console
$ export VCACHE_ROOTS=$HOME/src/myproject
$ export PATH=$HOME/.local/libexec/vcache:$PATH
```

### Several checkouts of one project

Name the canonical prefix explicitly so the differing directory names do not
produce differing prefixes. A per-checkout `.envrc`, or:

```console
$ cd ~/work/feature-branch
$ export VCACHE_ROOTS=$PWD=myproject
```

### CI sharing a cache with developers

Developers write, CI reads. On the developer machines:

```toml
[vcache]
roots = ["/home/you/src/myproject=myproject"]

[cache.disk]
dir  = "~/.cache/vcache"
size = "20G"

[cache.s3]
bucket = "org-build-cache"
region = "us-west-2"
prefix = "vcache/v1/"
```

On the CI runner, the same bucket plus a root pointing at the checkout, and
read-only so a misconfigured job cannot poison the shared cache:

```console
$ export VCACHE_ROOTS=$CI_WORKSPACE=myproject
$ export VCACHE_S3_BUCKET=org-build-cache VCACHE_S3_REGION=us-west-2
$ export VCACHE_S3_PREFIX=vcache/v1/
$ export VCACHE_READONLY=1
```

Bumping the `prefix` is the cheapest way to invalidate a shared cache wholesale.

### A self-hosted MinIO cache

```console
$ export VCACHE_S3_BUCKET=builds
$ export VCACHE_S3_ENDPOINT=http://minio.internal:9000
$ export VCACHE_S3_PATH_STYLE=1
$ export AWS_ACCESS_KEY_ID=... AWS_SECRET_ACCESS_KEY=...
```

### A build system that already remaps paths

Debian packaging and reproducible-build setups often pass `-ffile-prefix-map`
themselves. Decide once, in the config file:

```toml
[vcache]
roots                = ["/build/myproject=/usr/src/myproject"]
incoming_prefix_maps = "strip"
```

Choosing an absolute canonical target reproduces what the build was aiming for
while letting vcache own the mapping.

### Diagnosing a cold cache

```console
$ vcache --show-roots                  # do both machines agree?
$ vcache --show-stats                  # is "uncacheable" high?
$ VCACHE_LOG=stderr vcache g++ ...     # what did it decide, and why?
```
