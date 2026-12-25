// SPDX-FileCopyrightText: 2026 Unto Labs
// SPDX-License-Identifier: Apache-2.0
// The C/C++ compile pipeline: parse, canonicalise, hash, look up, and either
// replay a cached result or compile and store one.
#pragma once

#include <string>
#include <string_view>
#include <vector>

#include "args/compiler_args.h"
#include "core/config.h"
#include "core/roots.h"
#include "storage/chain.h"

namespace vcache::core {

// Identity of the compiler, mixed into every cache key so that upgrading the
// toolchain invalidates entries. Resolved once per process and memoised in the
// cache directory, because the underlying check spawns `<compiler> -v`.
struct CompilerId {
  std::string fingerprint;
  std::string description;  // human-readable, for --show-stats and logs

  // True when the driver is clang. It differs from gcc in ways that change the
  // command line vcache builds, not just the key -- see BuildPreprocessCommand.
  bool is_clang = false;

  // The version the banner's `absent-deps-<n>` token announces, 0 without one.
  // A gcc or clang built with an out-of-tree patch: `-fabsent-deps=` writes
  // the paths the compile looked for and did not find. Its objects are the
  // stock compiler's but its dependency output is not (it names the PCH a
  // compile read), so the token stays in the fingerprint.
  int absent_deps_version = 0;

  // gcc's major version from the banner, 0 for clang or when unknown. gcc
  // before 11 has no -dumpbase-ext and names auxiliary outputs differently, so
  // a split-DWARF compile cannot be given its .dwo name there.
  int gcc_major = 0;
};

// The major version of a `gcc version N.M.P` banner line, 0 without one.
int GccMajorVersion(std::string_view banner);

// The version of `banner`'s `absent-deps-<n>` token, 0 when there is none.
int AbsentDepsVersion(std::string_view banner);

// True for an absent-deps patch version whose -fabsent-deps list and depfile
// vcache knows the meaning of.
bool IsReadableAbsentDepsVersion(int absent_deps_version);

// `check_mode` is one of "version" (default), "content" or "mtime":
//   version -- hash `<compiler> -v` output. Stable across machines, so it is
//              the right default once a shared S3 layer is in play.
//   content -- hash the driver binary itself.
//   mtime   -- hash path, size and mtime. Fastest, but machine-specific.
//
// `roots` is applied to whatever the mode hashes, because a compiler can live
// *inside* a mapped root -- a build that compiles its runtime libraries with
// the compiler it just built is the normal case, not an exotic one. Both the
// path (`mtime`) and the `-v` banner (`version`, which reports clang's
// `InstalledDir:` and the source repository it was configured from) then carry
// the checkout's location, and hashing that verbatim gives two checkouts of one
// revision different compiler identities and so a cold cache. Canonicalising
// first is the same rule vcache already applies to source paths.
CompilerId ResolveCompilerId(const std::string& compiler,
                             const std::string& check_mode,
                             const std::string& cache_dir,
                             const RootMap& roots);

// Beside every PCH vcache builds or restores it writes `<output>` plus this
// suffix: one line, the PCH's cache key in hex. A consumer's key can then name
// the PCH it was compiled against without hashing tens of megabytes.
inline constexpr std::string_view kPchKeyFileSuffix = ".vcache-key";

// True for a clang PCH build without `-Xclang -fno-pch-timestamp`. That PCH
// holds its headers' mtimes and clang refuses it once one of them changes, so
// a restored copy would fail the next build that touched a header.
bool PchCarriesTimestamps(const args::CompilerArgs& parsed, bool is_clang);

// Builds the root mapping for this invocation from configuration, adding the
// current directory when it would otherwise be left unmapped.
RootMap BuildRootMap(const Config& config, std::vector<std::string>* warnings,
                     const std::vector<std::string>& command);

// Exit status used when error_on_cache_media_failure is set and a layer was
// broken. Deliberately outside the range compilers use, so a build log can
// tell "the cache is broken" apart from "the code does not compile".
constexpr int kCacheMediaFailureExit = 90;

// Handles the failures a cache lookup or store reported. Warns on stderr --
// unconditionally, because a silently degraded cache is the failure mode this
// exists to prevent -- and counts them. Returns true if any were reported, so
// the caller can fail the invocation when configured to.
//
// Note that this is about the *media*, not the entry: a miss reports nothing.
// Runs the command unchanged and returns its exit code. Every path that
// declines to cache goes through here, so that "vcache could not help" and
// "the build failed" stay distinguishable: 127 means vcache could not even
// start the tool.
int RunPassthrough(const std::vector<std::string>& argv);

// Environment lookup treating an empty value as unset.
std::string EnvOr(const char* name, const std::string& fallback);

// `count` is false when this failure was already counted for the same store,
// so a re-read and the put that follows it do not each add a media error.
bool ReportCacheMediaErrors(const std::vector<std::string>& errors,
                            const std::string& cache_dir, bool count = true);

// Runs one compilation. `argv` starts at the compiler. Returns the exit code to
// propagate. Falls back to executing the compiler unchanged whenever caching is
// impossible, so the build always makes progress.
//
// A -M/-MM invocation, which emits a dependency list rather than an object, is
// routed to RunDepScan instead.
int RunCompile(const std::vector<std::string>& argv, const Config& config,
               const RootMap& roots, storage::CacheChain* cache);

// Everything on the command line that can change which files a dependency scan
// reads or what it writes about them, as hashed into the dep-scan manifest key.
// Unlike a compile there is no preprocessed text to stand in for -I/-D, so those
// go in verbatim -- canonicalised, so two checkouts still agree.
//
// The source path stays in, canonicalised: headers are found relative to it, so
// the same content at another canonical path can read other files.
//
// Left out: the compiler itself (its identity is hashed separately) and the
// flags naming where the answer goes, since the answer's content does not
// depend on them.
std::vector<std::string> DepScanKeyArgs(const args::CompilerArgs& parsed,
                                        const RootMap& roots,
                                        bool keep_link_args);

// Runs one dependency-only (-M/-MM) invocation.
//
// These cannot be keyed the way a compile is. Deriving that key means running
// the preprocessor, and for a -M run the preprocessor *is* the work -- measured
// on a 115-header translation unit, `-E` costs 20 ms against the 16 ms `-M`
// itself, so the cache would be slower than the compiler. The key is therefore
// derived from the command line and the source alone, and the entry carries a
// manifest of every file the scan read. A hit re-hashes those files (about 1 ms
// for the same unit) and is only served if they all still match.
int RunDepScan(const std::vector<std::string>& argv, const Config& config,
               const RootMap& roots, storage::CacheChain* cache);

}  // namespace vcache::core
