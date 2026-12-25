#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Unto Labs
# SPDX-License-Identifier: Apache-2.0
# End-to-end tests for vcache.
#
# The central claim under test is that the same source compiled from two
# unrelated directories produces one cache entry and byte-identical objects.
# Everything else here guards the paths that claim depends on.

set -uo pipefail

TOP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VCACHE="$TOP/bin/vcache"

# A compiler wrapper's directory on PATH (ccache, sccache) would sit between
# the masquerade link and the real compiler; the suite tests vcache alone.
PATH=$(tr ':' '\n' <<<"$PATH" | grep -vE '/s?ccache(/|$)' | paste -sd: -)

# $TMPDIR ends in a slash on macOS, which would make every path here carry a
# doubled separator -- ".../T//vcache-it-XXXX/..." -- and vcache deliberately
# does not match such a spelling against a root (see RootMap::Canonicalize).
# The suite would then be testing that case everywhere rather than the one it
# means to. Strip it so the paths are ordinary.
TMPBASE="${TMPDIR:-/tmp}"
while [[ "$TMPBASE" == */ && "$TMPBASE" != "/" ]]; do TMPBASE="${TMPBASE%/}"; done
WORK="$(mktemp -d "$TMPBASE/vcache-it-XXXXXX")"
# Anything a killed process leaves in a temp dir then goes when the work dir does.
export TMPDIR="$WORK/tmp"
mkdir -p "$TMPDIR"
# A slow PUT dies on SIGTERM when the disposition is the default. The flight
# mock is not stopped by its own case: the next start is what signals it, and
# only if that pid is still the one the shell holds. A parent that ignores
# SIGTERM hands the mock that disposition, so the signal does nothing and
# wait sits on the pid until the suite is abandoned. The exit path used to
# remove the work directory and leave the process.
work_mocks() {
  pgrep -af "[m]ock_s3.py" 2>/dev/null | grep -F -- "$WORK/" || true
}
stop_s3() {
  if [[ -z "${S3PID:-}" ]]; then
    return
  fi
  if kill -0 "$S3PID" 2>/dev/null; then
    kill -TERM "$S3PID" 2>/dev/null || true
    local n=0
    while kill -0 "$S3PID" 2>/dev/null; do
      if (( n >= 20 )); then
        kill -KILL "$S3PID" 2>/dev/null || true
        break
      fi
      sleep 0.05
      n=$((n + 1))
    done
  fi
  wait "$S3PID" 2>/dev/null || true
  S3PID=
}
reap_work_mocks() {
  local line pid
  while IFS= read -r line; do
    pid=${line%% *}
    [[ -n "$pid" ]] || continue
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done < <(work_mocks)
}
check_mocks_gone() {
  local left
  left=$(work_mocks | wc -l | tr -d ' ')
  check "no mock from this run is still up" "$left" "0"
}
trap 'reap_work_mocks; rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAIL=$((FAIL+1)); }
check() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$3', got '$2')"; fi; }
skipped() { printf '  \033[33mSKIP\033[0m %s\n' "$1"; }
# GNU make 4.4 is the first to read a fifo named by --jobserver-auth.
make_reads_fifo_jobserver() {
  local v
  v=$(make --version 2>/dev/null | sed -n '1s/^GNU Make \([0-9][0-9.]*\).*/\1/p')
  [[ -n "$v" && "$(printf '%s\n' 4.4 "$v" | sort -V | head -1)" == "4.4" ]]
}

# BSD sed -i wants a backup suffix and GNU sed -i must not have one separated
# from it, so no single spelling works on both -- and getting it wrong makes sed
# read the *filename* as its script. Edit through a temporary instead, writing
# back with cat so the file keeps its mode; one of these files is an executable.
sed_inplace() {
  local script=$1 file=$2
  sed "$script" "$file" > "$file.sed.tmp" && cat "$file.sed.tmp" > "$file"
  rm -f "$file.sed.tmp"
}

# True when the C compiler called `gcc` is really clang, as it is on macOS.
# Some expectations differ between the two and are not about vcache being wrong.
cc_is_clang() { gcc --version 2>/dev/null | head -1 | grep -qi clang; }
# GNU timeout is not on stock macOS. perl's alarm survives exec and kills the
# command with SIGALRM when the bound passes.
run_bounded() {  # $1 seconds, then the command
  local secs=$1; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  else
    perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$secs" "$@"
  fi
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# Releases a manifest-pause fifo. The write happens only when the compile is
# actually waiting; otherwise that process is stopped. The write is bounded
# because opening a fifo with no reader blocks.
release_pause_fifo() {  # $1 fifo, $2 pid, $3 waiting (1 or 0)
  local fifo=$1 pid=$2 waiting=$3
  if [[ "$waiting" != 1 ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    return
  fi
  printf x > "$fifo" &
  local wpid=$!
  local n=0
  while kill -0 "$wpid" 2>/dev/null; do
    if (( n >= 50 )); then
      kill "$wpid" 2>/dev/null || true
      wait "$wpid" 2>/dev/null || true
      bad "pause fifo write timed out"
      return
    fi
    sleep 0.05
    n=$((n + 1))
  done
  wait "$wpid" 2>/dev/null || true
}

export VCACHE_DIR="$WORK/cache"

# Dumps the paths an object records in its debug info. readelf is GNU's; macOS
# has dwarfdump. Both are asked for the compilation-unit info; `strings` is the
# last resort and is enough for "does this path appear at all", which is all
# these checks ask. Without this the greps below found nothing on macOS, which
# failed one check and silently *passed* its negated twin.
debug_info() {
  if command -v readelf >/dev/null 2>&1; then
    readelf --debug-dump=info "$1" 2>/dev/null
  elif command -v dwarfdump >/dev/null 2>&1; then
    dwarfdump --debug-info "$1" 2>/dev/null
  else
    strings "$1" 2>/dev/null
  fi
}

# The shared libraries a binary needs at load time, one per line.
linked_libraries() {
  if command -v readelf >/dev/null 2>&1; then
    readelf -d "$1" 2>/dev/null | grep NEEDED
  elif command -v otool >/dev/null 2>&1; then
    otool -L "$1" 2>/dev/null | tail -n +2
  fi
}

# When two checkouts fail to share an entry, the useful questions are what
# vcache resolved the roots to and what the two preprocessed texts -- which are
# the cache key -- disagree about. Answer both here rather than leave someone to
# reconstruct the compile by hand from a bare "expected 1, got 0".
#
#   explain_cross_checkout_miss DIR_A SPEC_A DIR_B SPEC_B  A args... -- B args...
explain_cross_checkout_miss() {
  local dir_a=$1 spec_a=$2 dir_b=$3 spec_b=$4; shift 4
  local -a args_a=() args_b=(); local side=a
  local x
  for x in "$@"; do
    if [[ "$x" == "--" ]]; then side=b; continue; fi
    if [[ "$side" == a ]]; then args_a+=("$x"); else args_b+=("$x"); fi
  done

  printf '       roots in A:\n'
  ( cd "$dir_a" && VCACHE_ROOTS="$spec_a" "$VCACHE" --show-roots ) 2>&1 | sed 's/^/         /'
  printf '       roots in B:\n'
  ( cd "$dir_b" && VCACHE_ROOTS="$spec_b" "$VCACHE" --show-roots ) 2>&1 | sed 's/^/         /'

  local la="$WORK/miss-a.log" lb="$WORK/miss-b.log"
  rm -f "$la" "$lb"
  ( cd "$dir_a" && VCACHE_ROOTS="$spec_a" VCACHE_LOG="$la" "$VCACHE" "${args_a[@]}" ) >/dev/null 2>&1
  ( cd "$dir_b" && VCACHE_ROOTS="$spec_b" VCACHE_LOG="$lb" "$VCACHE" "${args_b[@]}" ) >/dev/null 2>&1
  local ca cb
  ca=$(sed -n 's/.*\] preprocess: //p' "$la" 2>/dev/null | head -1)
  cb=$(sed -n 's/.*\] preprocess: //p' "$lb" 2>/dev/null | head -1)
  ( cd "$dir_a" && eval "$ca" ) > "$WORK/pp-a.i" 2>/dev/null
  ( cd "$dir_b" && eval "$cb" ) > "$WORK/pp-b.i" 2>/dev/null
  if cmp -s "$WORK/pp-a.i" "$WORK/pp-b.i"; then
    printf '       preprocessed text is identical; the key differs elsewhere\n'
  else
    printf '       preprocessed text differs:\n'
    diff "$WORK/pp-a.i" "$WORK/pp-b.i" 2>/dev/null | head -6 | sed 's/^/         /'
  fi
}

# Counter helpers read straight from --show-stats.
stat_of() { "$VCACHE" --show-stats | grep -F "$1" | awk '{print $NF}'; }
hits()   { stat_of "cache hit (disk)"; }
misses() { stat_of "cache miss"; }
uncacheable() { stat_of "uncacheable"; }
reset_cache() { rm -rf "$VCACHE_DIR"; }

# Counts entries in the local layer. Entries live in two-character shard
# directories, which the "??" pattern picks out from the cache directory's other
# contents: stats, compilers/ and native/.
disk_entries() {
  find "$VCACHE_DIR" -mindepth 2 -maxdepth 2 -type f -path "$VCACHE_DIR/??/*" \
    2>/dev/null | wc -l | tr -d ' '
}

# True if the compiler accepts every flag given. gcc has options clang does not
# -- -fopt-info and -aux-info among them -- and the tests that assert the file
# such a flag writes cannot mean anything on a compiler that never took it.
compiler_supports() {
  local probe="$WORK/.probe.c"
  printf 'int main(void){return 0;}\n' > "$probe"
  ( cd "$WORK" && gcc "$@" -c "$probe" -o "$WORK/.probe.o" ) >/dev/null 2>&1
}

# Builds a small project tree at $1 whose contents are identical everywhere.
make_project() {
  local root="$1"
  mkdir -p "$root/src" "$root/include"
  cat > "$root/include/lib.h" <<'EOF'
#pragma once
// Deliberately uses __FILE__: it is one of the four things that normally
// prevent cross-directory cache hits.
inline const char* lib_location() { return __FILE__; }
int add(int a, int b);
EOF
  cat > "$root/src/lib.cc" <<'EOF'
#include "lib.h"
int add(int a, int b) { return a + b; }
const char* impl_location() { return __FILE__; }
EOF
}

# --------------------------------------------------------------------------
section "automatic checkout and Cargo roots"
reset_cache
auto_base=$(cd "$WORK" && pwd -P)
repo="$auto_base/project"
linked="$auto_base/topic"
mkdir -p "$repo/.git/worktrees/topic" "$linked/build" "$auto_base/out/debug"
printf 'gitdir: ../project/.git/worktrees/topic\n' > "$linked/.git"
printf '../..\n' > "$repo/.git/worktrees/topic/commondir"
check "nested cwd uses the common repository name" \
  "$(cd "$linked/build" && VCACHE_ROOTS=auto "$VCACHE" --show-roots)" "$linked -> /vcache/project"
check "explicit roots take precedence" \
  "$(cd "$linked/build" && VCACHE_ROOTS="auto:$linked=custom" "$VCACHE" --show-roots)" \
  "$linked -> /vcache/custom"
for tree in "$repo" "$linked"; do
  printf 'const char *path = __FILE__;\n' > "$tree/source.c"
  (cd "$auto_base" && VCACHE_ROOTS=auto "$VCACHE" gcc -c "$tree/source.c" -o "$tree/source.o") || bad "compile in $tree"
done
check "out-of-tree compile hits across worktrees" "$(hits)" "1"
printf 'Signature: 8a477f597d28d172789f06886806bc55\n' > "$auto_base/out/CACHEDIR.TAG"
check "generic cache tags are ignored" \
  "$(cd "$auto_base/out/debug" && VCACHE_ROOTS=auto "$VCACHE" --show-roots)" "$auto_base/out/debug -> /vcache/cwd"
printf '# This file is a cache directory tag created by cargo.\n' >> "$auto_base/out/CACHEDIR.TAG"
check "Cargo target directory" \
  "$(cd "$auto_base/out/debug" && VCACHE_ROOTS=auto "$VCACHE" --show-roots)" "$auto_base/out -> /vcache/cargo-target"
reset_cache

section "1. cross-directory cache hits (the headline case)"

make_project "$WORK/checkout-a"
make_project "$WORK/checkout-b"
reset_cache

( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/a.o" ) 2>/dev/null
check "first compile is a miss" "$(misses)" "1"

( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
    "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/b.o" ) 2>/dev/null
if [[ "$(hits)" == "1" ]]; then
  ok "second checkout hits the cache"
else
  bad "second checkout hits the cache (got $(hits))"
  explain_cross_checkout_miss \
    "$WORK/checkout-a" "$WORK/checkout-a=proj" \
    "$WORK/checkout-b" "$WORK/checkout-b=proj" \
    g++ -g -O2 -c -I include src/lib.cc -o "$WORK/diag-a.o" -- \
    g++ -g -O2 -c -I include src/lib.cc -o "$WORK/diag-b.o"
fi

if cmp -s "$WORK/a.o" "$WORK/b.o"; then
  ok "objects from both checkouts are byte-identical"
else
  bad "objects from both checkouts are byte-identical"
fi

# The canonical prefix must be what actually landed in the debug info.
if debug_info "$WORK/a.o" | grep -q "/vcache/proj"; then
  ok "debug info records the canonical path"
else
  bad "debug info records the canonical path"
fi
if debug_info "$WORK/a.o" | grep -q "checkout-a"; then
  bad "debug info leaks the local path"
else
  ok "debug info does not leak the local path"
fi

check "a finished compile leaves no scratch directory in the cache" \
  "$(find "$VCACHE_DIR/tmp" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')" "0"
check "a finished compile leaves nothing in TMPDIR" \
  "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -name 'vcache-*' | wc -l | tr -d ' ')" "0"
mkdir -p "$VCACHE_DIR/tmp/vcache-killed" "$VCACHE_DIR/tmp/vcache-running"
perl -e 'utime time - 7 * 3600, time - 7 * 3600, @ARGV' "$VCACHE_DIR/tmp/vcache-killed"  # BSD touch has no relative -d
"$VCACHE" --trim >/dev/null 2>&1
check "--trim removes a scratch directory a killed compile left" \
  "$([[ -d $VCACHE_DIR/tmp/vcache-killed ]] && echo kept || echo removed)" "removed"
check "--trim keeps a recent scratch directory" \
  "$([[ -d $VCACHE_DIR/tmp/vcache-running ]] && echo kept || echo removed)" "kept"

# --------------------------------------------------------------------------
section "1b. assembly and object output use separate entries"

(
  FAIL=0
  export VCACHE_CXX_MANIFEST=0 VCACHE_DAEMON=off
  mkdir -p "$WORK/output-kind"
  cd "$WORK/output-kind" || exit 1
  printf 'int output_kind(void) { return 42; }\n' > kind.c
  export VCACHE_ROOTS="$PWD=proj"
  for first in -c -S; do
    reset_cache
    if [[ "$first" == -c ]]; then second=-S; else second=-c; fi
    "$VCACHE" gcc -O2 "$first" kind.c -o first.out
    "$VCACHE" gcc -O2 "$second" kind.c -o second.out
    check "$first then $second each misses" "$(misses)" "2"
    gcc -O2 "$second" kind.c -o expected.out
    if cmp -s second.out expected.out; then
      ok "$second returns the compiler's requested output kind"
    else
      bad "$second returns the compiler's requested output kind"
    fi
    "$VCACHE" gcc -O2 "$first" kind.c -o first-hit.out
    "$VCACHE" gcc -O2 "$second" kind.c -o second-hit.out
    check "both output kinds hit on repetition" "$(hits)" "2"
    if cmp -s first.out first-hit.out && cmp -s expected.out second-hit.out; then
      ok "hits preserve both output kinds"
    else
      bad "hits preserve both output kinds"
    fi
  done
  [[ "$FAIL" == 0 ]]
) && ok "output kind cache separation" || bad "output kind cache separation"

# --------------------------------------------------------------------------
section "2. out-of-tree builds (cwd differs, source tree does not)"

reset_cache
mkdir -p "$WORK/build-a" "$WORK/build-b"

( cd "$WORK/build-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -c -I "$WORK/checkout-a/include" \
    "$WORK/checkout-a/src/lib.cc" -o out.o ) 2>/dev/null
( cd "$WORK/build-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
    "$VCACHE" g++ -g -c -I "$WORK/checkout-b/include" \
    "$WORK/checkout-b/src/lib.cc" -o out.o ) 2>/dev/null

if [[ "$(hits)" == "1" ]]; then
  ok "out-of-tree build hits across checkouts"
else
  bad "out-of-tree build hits across checkouts (got $(hits))"
  explain_cross_checkout_miss \
    "$WORK/build-a" "$WORK/checkout-a=proj" \
    "$WORK/build-b" "$WORK/checkout-b=proj" \
    g++ -g -c -I "$WORK/checkout-a/include" "$WORK/checkout-a/src/lib.cc" -o diag.o -- \
    g++ -g -c -I "$WORK/checkout-b/include" "$WORK/checkout-b/src/lib.cc" -o diag.o
fi
if cmp -s "$WORK/build-a/out.o" "$WORK/build-b/out.o"; then
  ok "out-of-tree objects are byte-identical"
else
  bad "out-of-tree objects are byte-identical"
fi

# A root reached through a symlink must map the same as one reached directly.
# vcache resolves the root it is given, but the compiler is handed whatever the
# build system wrote -- and on macOS $TMPDIR lives under /var, a symlink to
# /private/var, so this is the ordinary case there rather than a corner.
reset_cache
mkdir -p "$WORK/symlinked"
ln -sfn "$WORK/checkout-a" "$WORK/symlinked/via-link"

( cd "$WORK/build-a" && VCACHE_ROOTS="$WORK/symlinked/via-link=proj" \
    "$VCACHE" g++ -g -c -I "$WORK/symlinked/via-link/include" \
    "$WORK/symlinked/via-link/src/lib.cc" -o sym.o ) 2>/dev/null
check "a root given through a symlink compiles" "$?" "0"
check "and records the canonical path, not the link" \
  "$(debug_info "$WORK/build-a/sym.o" | grep -c 'symlinked/via-link')" "0"

( cd "$WORK/build-b" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -c -I "$WORK/checkout-a/include" \
    "$WORK/checkout-a/src/lib.cc" -o sym.o ) 2>/dev/null
check "the same tree by its real path hits that entry" "$(hits)" "1"
check "and the objects are byte-identical" \
  "$(cmp -s "$WORK/build-a/sym.o" "$WORK/build-b/sym.o" && echo same)" "same"

# --------------------------------------------------------------------------
section "3. dependency files are replayed with local paths"

reset_cache
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -MD -MF "$WORK/a.d" -c -I include src/lib.cc -o "$WORK/a.o" ) 2>/dev/null
( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
    "$VCACHE" g++ -MD -MF "$WORK/b.d" -c -I include src/lib.cc -o "$WORK/b.o" ) 2>/dev/null

check "compile with -MD hits on the second tree" "$(hits)" "1"

if grep -q "/vcache/proj" "$WORK/b.d"; then
  bad "replayed depfile leaked canonical paths"
else
  ok "replayed depfile contains no canonical paths"
fi
# The rule target must be this build's object, not the one the entry was
# originally stored for and not vcache's internal temporary.
if head -1 "$WORK/b.d" | grep -qF "$WORK/b.o"; then
  ok "replayed depfile targets this build's object"
else
  bad "replayed depfile targets this build's object (got: $(head -1 "$WORK/b.d"))"
fi
# vcache stages the object in a mkdtemp directory named vcache-XXXXXX; that
# path must never reach the .d file. (Matched precisely, since this test's own
# work directory also begins with "vcache-".)
if grep -qE 'vcache-[A-Za-z0-9]{6}/out' "$WORK/b.d"; then
  bad "replayed depfile leaked a vcache staging path"
else
  ok "replayed depfile contains no vcache staging paths"
fi
# Every prerequisite must resolve, or make reports a missing dependency. Paths
# may legitimately be relative to the build directory.
missing=0
while read -r dep; do
  [[ -z "$dep" || "$dep" == *: || "$dep" == "\\" ]] && continue
  [[ -e "$WORK/checkout-b/$dep" || -e "$dep" ]] || { missing=$((missing+1)); echo "    missing: $dep"; }
done < <(tr -s ' \\\n' '\n' < "$WORK/b.d")
check "all replayed prerequisites resolve" "$missing" "0"

# The flag combination real build systems emit. -MP and -MF must never reach the
# preprocessing command, or every compile silently degrades to a passthrough.
reset_cache
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -MMD -MP -MF "$WORK/mp.d" -c -I include src/lib.cc \
    -o "$WORK/mp.o" ) 2>/dev/null
check "-MMD -MP -MF compiles and caches" "$(misses)" "1"
check "-MMD -MP -MF is not a preprocess failure" "$(stat_of 'preprocess failed')" "0"
if grep -q "^include/lib.h:$\|^ *include/lib.h:" "$WORK/mp.d" || \
   grep -qE '^[^ ]+\.h:$' "$WORK/mp.d"; then
  ok "-MP phony targets are present"
else
  bad "-MP phony targets are present"
fi
( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
    "$VCACHE" g++ -MMD -MP -MF "$WORK/mp2.d" -c -I include src/lib.cc \
    -o "$WORK/mp2.o" ) 2>/dev/null
check "-MMD -MP hits across checkouts" "$(hits)" "1"

# --------------------------------------------------------------------------
section "3b. an entry stored without a depfile does not serve a -MD compile"

# Dependency flags stay out of the key so both shapes share one entry. An entry
# stored without -MD has no depfile to replay, and a hit from it would leave
# make or ninja with no dependency list for the object.
reset_cache
mkdir -p "$WORK/md-share"
printf 'int seven(void) { return 7; }\n' > "$WORK/md-share/t.c"
( cd "$WORK/md-share" && "$VCACHE" gcc -c t.c -o t.o ) 2>/dev/null
( cd "$WORK/md-share" && VCACHE_LOG="$WORK/md-share.log" \
    "$VCACHE" gcc -MD -MF t.d -c t.c -o t.o ) 2>/dev/null
check "-MD after a plain compile writes its depfile" \
  "$([[ -s "$WORK/md-share/t.d" ]] && echo written || echo missing)" "written"
check "-MD after a plain compile is a miss" "$(misses)" "2"
check "-MD after a plain compile is not a hit" "$(hits)" "0"
check "the miss names the missing depfile" \
  "$(grep -c 'has no dependency file' "$WORK/md-share.log" 2>/dev/null)" "1"
rm -f "$WORK/md-share/t.d"
( cd "$WORK/md-share" && "$VCACHE" gcc -MD -MF t.d -c t.c -o t.o ) 2>/dev/null
check "a later -MD compile hits" "$(hits)" "1"
check "a later -MD compile writes its depfile" \
  "$([[ -s "$WORK/md-share/t.d" ]] && echo written || echo missing)" "written"
( cd "$WORK/md-share" && "$VCACHE" gcc -c t.c -o t.o ) 2>/dev/null
check "a plain compile still hits the entry stored with a depfile" "$(hits)" "2"

# --------------------------------------------------------------------------
section "4. correctness: different code must not share an entry"

reset_cache
mkdir -p "$WORK/diff/src"
cat > "$WORK/diff/src/x.cc" <<'EOF'
int f() { return 1; }
EOF
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -c src/x.cc -o "$WORK/x1.o" ) 2>/dev/null
cat > "$WORK/diff/src/x.cc" <<'EOF'
int f() { return 2; }
EOF
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -c src/x.cc -o "$WORK/x2.o" ) 2>/dev/null
check "changed source produces a second miss" "$(misses)" "2"
if cmp -s "$WORK/x1.o" "$WORK/x2.o"; then
  bad "different sources produced identical objects"
else
  ok "different sources produce different objects"
fi

# Optimisation level must be part of the key.
reset_cache
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -O0 -c src/x.cc -o "$WORK/o0.o" ) 2>/dev/null
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -O2 -c src/x.cc -o "$WORK/o2.o" ) 2>/dev/null
check "-O0 and -O2 do not share an entry" "$(misses)" "2"

# A -D that changes the code must be reflected via the preprocessed text.
reset_cache
cat > "$WORK/diff/src/d.cc" <<'EOF'
#ifdef ENABLE
int g() { return 10; }
#else
int g() { return 20; }
#endif
EOF
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -c src/d.cc -o "$WORK/d1.o" ) 2>/dev/null
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -DENABLE -c src/d.cc -o "$WORK/d2.o" ) 2>/dev/null
check "-D changing code produces a second miss" "$(misses)" "2"

# ...but a -D that does NOT change the preprocessed result should still hit,
# which is the payoff of excluding preprocessor flags from the key.
reset_cache
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -c src/x.cc -o "$WORK/u1.o" ) 2>/dev/null
( cd "$WORK/diff" && VCACHE_ROOTS="$WORK/diff=proj" \
    "$VCACHE" g++ -DUNUSED_MACRO=1 -c src/x.cc -o "$WORK/u2.o" ) 2>/dev/null
check "an unused -D still hits" "$(hits)" "1"

# --------------------------------------------------------------------------
section "5. compiler diagnostics are replayed"

reset_cache
mkdir -p "$WORK/warn/src"
cat > "$WORK/warn/src/w.cc" <<'EOF'
int h() { int unused = 5; return 0; }
EOF
( cd "$WORK/warn" && VCACHE_ROOTS="$WORK/warn=proj" \
    "$VCACHE" g++ -Wall -c src/w.cc -o "$WORK/w1.o" ) 2>"$WORK/warn1.txt"
( cd "$WORK/warn" && VCACHE_ROOTS="$WORK/warn=proj" \
    "$VCACHE" g++ -Wall -c src/w.cc -o "$WORK/w2.o" ) 2>"$WORK/warn2.txt"
check "second warning compile is a hit" "$(hits)" "1"
if grep -q "unused" "$WORK/warn1.txt" && grep -q "unused" "$WORK/warn2.txt"; then
  ok "warning text is replayed from cache"
else
  bad "warning text is replayed from cache"
fi

# --------------------------------------------------------------------------
section "6. uncacheable invocations fall back cleanly"

reset_cache
cat > "$WORK/diff/src/m.cc" <<'EOF'
int main() { return 0; }
EOF
( cd "$WORK/diff" && "$VCACHE" g++ src/m.cc -o "$WORK/prog" ) 2>/dev/null
rc=$?
check "linking still succeeds" "$rc" "0"
check "linking is counted uncacheable" "$(uncacheable)" "1"
if [[ -x "$WORK/prog" ]] && "$WORK/prog"; then
  ok "linked program runs"
else
  bad "linked program runs"
fi

# A compile error must surface with the compiler's own exit code.
cat > "$WORK/diff/src/bad.cc" <<'EOF'
int broken( { }
EOF
( cd "$WORK/diff" && "$VCACHE" g++ -c src/bad.cc -o "$WORK/bad.o" ) 2>/dev/null
check "compile error propagates non-zero exit" "$?" "1"

# --------------------------------------------------------------------------
section "7. incoming prefix-map flags require an explicit decision"

reset_cache

# Default policy is error: vcache must refuse rather than silently override a
# mapping the build system asked for.
rm -f "$WORK/p1.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -ffile-prefix-map="$WORK/checkout-a"=/somewhere \
    -c -I include src/lib.cc -o "$WORK/p1.o" ) >/dev/null 2>"$WORK/p1.err"
check "default policy refuses the invocation" "$?" "1"
check "refused invocation produces no object" "$([[ -e "$WORK/p1.o" ]] && echo yes || echo no)" "no"
if grep -q -- "--vcache-allow-prefix-maps" "$WORK/p1.err"; then
  ok "refusal explains how to override"
else
  bad "refusal explains how to override"
fi

# An ordinary compile with no prefix-map flag must be unaffected.
rm -f "$WORK/p0.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -c -I include src/lib.cc -o "$WORK/p0.o" ) 2>/dev/null
check "compiles without prefix maps are unaffected" "$?" "0"

# CLI override: strip the caller's flag and apply vcache's own.
rm -f "$WORK/p2.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" --vcache-allow-prefix-maps g++ -g \
    -ffile-prefix-map="$WORK/checkout-a"=/somewhere \
    -c -I include src/lib.cc -o "$WORK/p2.o" ) 2>/dev/null
check "--vcache-allow-prefix-maps compiles" "$?" "0"
if debug_info "$WORK/p2.o" | grep -q "/somewhere"; then
  bad "override drops the caller's mapping"
else
  ok "override drops the caller's mapping"
fi
if debug_info "$WORK/p2.o" | grep -q "/vcache/proj"; then
  ok "override applies vcache's mapping instead"
else
  bad "override applies vcache's mapping instead"
fi

# Environment override.
rm -f "$WORK/p3.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    VCACHE_INCOMING_PREFIX_MAPS=strip \
    "$VCACHE" g++ -g -ffile-prefix-map=/a=/b -c -I include src/lib.cc \
    -o "$WORK/p3.o" ) 2>/dev/null
check "VCACHE_INCOMING_PREFIX_MAPS=strip compiles" "$?" "0"

# Config-file override.
rm -f "$WORK/p4.o"
mkdir -p "$WORK/cfg"
cat > "$WORK/cfg/config.toml" <<EOF
[vcache]
incoming_prefix_maps = "strip"
EOF
( cd "$WORK/checkout-a" && VCACHE_CONFIG="$WORK/cfg/config.toml" \
    VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -g -ffile-prefix-map=/a=/b -c -I include src/lib.cc \
    -o "$WORK/p4.o" ) 2>/dev/null
check "config-file override compiles" "$?" "0"

# CLI must beat the environment.
rm -f "$WORK/p5.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    VCACHE_INCOMING_PREFIX_MAPS=error \
    "$VCACHE" --vcache-incoming-prefix-maps=strip g++ -g \
    -ffile-prefix-map=/a=/b -c -I include src/lib.cc -o "$WORK/p5.o" ) 2>/dev/null
check "CLI overrides the environment" "$?" "0"

# policy=keep passes the caller's flag through and does not cache.
reset_cache
rm -f "$WORK/p6.o"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" --vcache-incoming-prefix-maps=keep g++ -g \
    -ffile-prefix-map="$WORK/checkout-a"=/somewhere \
    -c -I include src/lib.cc -o "$WORK/p6.o" ) 2>/dev/null
check "policy=keep compiles" "$?" "0"
check "policy=keep does not cache" "$(uncacheable)" "1"
if debug_info "$WORK/p6.o" | grep -q "/somewhere"; then
  ok "policy=keep preserves the caller's mapping"
else
  bad "policy=keep preserves the caller's mapping"
fi

# A misspelled policy must be rejected rather than silently ignored.
"$VCACHE" --vcache-incoming-prefix-maps=nonsense g++ -c "$WORK/diff/src/x.cc" \
  -o "$WORK/p7.o" >/dev/null 2>&1
check "an unknown policy name is rejected" "$?" "1"

# rustc gets the same treatment.
if command -v rustc >/dev/null 2>&1; then
  ( cd "$WORK/checkout-a" && "$VCACHE" rustc --crate-name x --crate-type lib \
      --emit=link --out-dir "$WORK/rsout" --remap-path-prefix=/a=/b \
      "$WORK/checkout-a/src/lib.cc" ) >/dev/null 2>&1
  check "rustc path also refuses by default" "$?" "1"
fi

# --------------------------------------------------------------------------
section "8. masquerade mode (symlink named after the compiler)"

reset_cache
mkdir -p "$WORK/bin"
ln -sf "$VCACHE" "$WORK/bin/g++"
( cd "$WORK/checkout-a" && PATH="$WORK/bin:$PATH" \
    VCACHE_ROOTS="$WORK/checkout-a=proj" \
    g++ -g -O2 -c -I include src/lib.cc -o "$WORK/m1.o" ) 2>/dev/null
check "masquerade compile is a miss" "$(misses)" "1"
( cd "$WORK/checkout-b" && PATH="$WORK/bin:$PATH" \
    VCACHE_ROOTS="$WORK/checkout-b=proj" \
    g++ -g -O2 -c -I include src/lib.cc -o "$WORK/m2.o" ) 2>/dev/null
check "masquerade hits across checkouts" "$(hits)" "1"

# A wrapper that runs the next other same-named binary on PATH, as ccache does,
# placed after the masquerade link: vcache and it run each other. The wrapper
# gives up by itself after 20 hops so a regression fails rather than hangs.
mkdir -p "$WORK/wrapper"
cat > "$WORK/wrapper/g++" <<'EOF'
#!/usr/bin/env bash
hops=$(( ${WRAPPER_HOPS:-0} + 1 ))
(( hops > 20 )) && exit 99
export WRAPPER_HOPS=$hops
self=$(realpath "$0")
IFS=: read -ra dirs <<<"$PATH"
for dir in "${dirs[@]}"; do
  candidate="$dir/g++"
  [[ -x $candidate && $(realpath "$candidate") != "$self" ]] && exec "$candidate" "$@"
done
exit 127
EOF
chmod +x "$WORK/wrapper/g++"
loop_err=$( cd "$WORK/checkout-a" && PATH="$WORK/bin:$WORK/wrapper:$PATH" \
    VCACHE_ROOTS="$WORK/checkout-a=proj" \
    g++ -g -O2 -c -I include src/lib.cc -o "$WORK/m3.o" 2>&1 >/dev/null )
loop_rc=$?
check "a wrapper that runs vcache again stops the masquerade" "$loop_rc" "127"
check "the refusal names the loop" \
  "$(grep -q 'led back to vcache 4 times' <<<"$loop_err" && echo yes)" "yes"

# --------------------------------------------------------------------------
section "9. Rust"

if command -v rustc >/dev/null 2>&1; then
  reset_cache
  for tree in rust-a rust-b; do
    mkdir -p "$WORK/$tree/src"
    cat > "$WORK/$tree/src/lib.rs" <<'EOF'
mod helper;
pub fn location() -> &'static str { file!() }
pub fn value() -> u32 { helper::value() }
EOF
    cat > "$WORK/$tree/src/helper.rs" <<'EOF'
pub fn value() -> u32 { 42 }
EOF
  done

  ( cd "$WORK/rust-a" && VCACHE_ROOTS="$WORK/rust-a=crate" \
      "$VCACHE" rustc --crate-name demo --crate-type lib -C debuginfo=2 \
      --emit=dep-info,link --out-dir "$WORK/rust-a/out" src/lib.rs ) 2>/dev/null
  check "first rust compile is a miss" "$(misses)" "1"

  ( cd "$WORK/rust-b" && VCACHE_ROOTS="$WORK/rust-b=crate" \
      "$VCACHE" rustc --crate-name demo --crate-type lib -C debuginfo=2 \
      --emit=dep-info,link --out-dir "$WORK/rust-b/out" src/lib.rs ) 2>/dev/null
  check "second rust checkout hits" "$(hits)" "1"

  if cmp -s "$WORK/rust-a/out/libdemo.rlib" "$WORK/rust-b/out/libdemo.rlib"; then
    ok "rlibs are byte-identical across checkouts"
  else
    bad "rlibs are byte-identical across checkouts"
  fi
  if [[ -f "$WORK/rust-b/out/demo.d" ]] && grep -q "rust-b" "$WORK/rust-b/out/demo.d"; then
    ok "rust dep-info is localised on restore"
  else
    bad "rust dep-info is localised on restore"
  fi

  # A changed crate must not reuse the entry.
  echo 'pub fn extra() -> u32 { 7 }' >> "$WORK/rust-b/src/helper.rs"
  ( cd "$WORK/rust-b" && VCACHE_ROOTS="$WORK/rust-b=crate" \
      "$VCACHE" rustc --crate-name demo --crate-type lib -C debuginfo=2 \
      --emit=dep-info,link --out-dir "$WORK/rust-b/out" src/lib.rs ) 2>/dev/null
  check "changed rust module produces a miss" "$(misses)" "2"

  # A binary crate: cargo runs build scripts and binaries straight out of the
  # output directory, so the execute bit has to survive both the miss (where
  # vcache places the artifacts itself) and the hit.
  mkdir -p "$WORK/rust-bin-a/src" "$WORK/rust-bin-b/src"
  for tree in rust-bin-a rust-bin-b; do
    cat > "$WORK/$tree/src/main.rs" <<'EOF'
fn main() { println!("built at {}", file!()); }
EOF
  done

  ( cd "$WORK/rust-bin-a" && VCACHE_ROOTS="$WORK/rust-bin-a=bin" \
      "$VCACHE" rustc --crate-name demobin --crate-type bin \
      --emit=dep-info,link --out-dir "$WORK/rust-bin-a/out" src/main.rs ) 2>/dev/null
  check "a fresh binary crate is executable" \
    "$([[ -x "$WORK/rust-bin-a/out/demobin" ]] && echo yes)" "yes"

  ( cd "$WORK/rust-bin-b" && VCACHE_ROOTS="$WORK/rust-bin-b=bin" \
      "$VCACHE" rustc --crate-name demobin --crate-type bin \
      --emit=dep-info,link --out-dir "$WORK/rust-bin-b/out" src/main.rs ) 2>/dev/null
  check "a restored binary crate is executable" \
    "$([[ -x "$WORK/rust-bin-b/out/demobin" ]] && echo yes)" "yes"
  if "$WORK/rust-bin-b/out/demobin" >/dev/null 2>&1; then
    ok "the restored binary actually runs"
  else
    bad "the restored binary actually runs"
  fi
else
  printf '  \033[33mSKIP\033[0m rustc not installed\n'
fi

# --------------------------------------------------------------------------
section "9f. Rust artifact notification paths"
if command -v rustc >/dev/null 2>&1; then
  (
    FAIL=0
    export VCACHE_DAEMON=off
    reset_cache
    for tree in a b c; do
      root="$WORK/artifacts-$tree"
      case "$tree" in
        a) output="$root/output" ;;
        b) output='relative "quoted" \ output' ;;
        c) output="$WORK/outside-root" ;;
      esac
      mkdir -p "$root/src"
      printf 'pub fn value() -> u32 { 42 }\n' > "$root/src/lib.rs"
      ( cd "$root" && VCACHE_ROOTS="$root=crate" "$VCACHE" rustc --crate-name artifacts \
          --crate-type lib --emit=metadata,dep-info --error-format=json --json=artifacts \
          --out-dir "$output" src/lib.rs ) 2> "$root/stderr.json"
      check "Rust $tree announces the placed metadata artifact" \
        "$(jq -r 'select(.emit == "metadata") | .artifact' "$root/stderr.json")" \
        "$output/libartifacts.rmeta"
    done
    check "Rust artifact replay hits across checkouts" "$(hits)" "2"
    [[ "$FAIL" == 0 ]]
  ) && ok "Rust artifact paths" || bad "Rust artifact paths"
fi

# --------------------------------------------------------------------------
section "9g. Rust: outputs are placed as rustc left them, or not stored"

if ! command -v rustc >/dev/null 2>&1; then
  skipped "rustc not installed"
else
  real_rustc=$(command -v rustc)
  file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
  # A rustc that runs the real one and then runs $2 in the --out-dir of the
  # compile that emits link. The dep-info pass is left alone. vcache knows
  # rustc by its name, so each one is `rustc` in its own directory.
  write_altering_rustc() {  # $1 = dest, $2 = shell command
    mkdir -p "$(dirname "$1")"
    {
      printf '%s\n' '#!/bin/sh'
      printf '%q "$@" || exit $?\n' "$real_rustc"
      printf '%s\n' 'case " $* " in *" --emit=dep-info,link "*) ;; *) exit 0 ;; esac'
      printf '%s\n' 'out=; prev='
      printf '%s\n' 'for arg in "$@"; do [ "$prev" = --out-dir ] && out=$arg; prev=$arg; done'
      printf 'cd "$out" && %s\n' "$2"
    } > "$1"
    chmod +x "$1"
  }
  place_compile() {  # $1 = tree, $2 = rustc
    ( cd "$WORK/$1" && VCACHE_ROOTS="$WORK/$1=crate" \
        "$VCACHE" "$2" --crate-name demo --crate-type lib \
        --emit=dep-info,link --out-dir "$WORK/$1/out" src/lib.rs ) >/dev/null 2>&1
  }
  # cargo creates the out dir; a passthrough rustc needs it to exist.
  for tree in place-link place-dep-a place-dep-b; do
    mkdir -p "$WORK/$tree/src" "$WORK/$tree/out"
    echo 'pub fn value() -> u32 { 42 }' > "$WORK/$tree/src/lib.rs"
  done

  # Captured through the link, the entry held the target's bytes under the
  # target's name, so the link itself was never placed.
  reset_cache
  write_altering_rustc "$WORK/place-rustc/symlink/rustc" "ln -sf libdemo.rlib alias.rlib"
  place_compile place-link "$WORK/place-rustc/symlink/rustc"
  check "a compile that leaves a symlink succeeds" "$?" "0"
  check "a symlink in the stage dir fails the capture" "$(stat_of "capture failed")" "1"
  check "a symlink in the stage dir stores nothing" "$(disk_entries)" "0"
  check "the symlink is placed as rustc made it" \
    "$([[ -L "$WORK/place-link/out/alias.rlib" ]] && echo link)" "link"
  check "the crate is still placed" \
    "$([[ -f "$WORK/place-link/out/libdemo.rlib" ]] && echo yes)" "yes"

  # A .d that does not parse keeps the stage dir's path; a hit in another
  # checkout would write that path as its rule target.
  reset_cache
  write_altering_rustc "$WORK/place-rustc/bad-dep/rustc" "printf 'not a make rule\\n' >> demo.d"
  place_compile place-dep-a "$WORK/place-rustc/bad-dep/rustc"
  check "a compile with an unparsable .d succeeds" "$?" "0"
  check "its crate is placed" \
    "$([[ -f "$WORK/place-dep-a/out/libdemo.rlib" ]] && echo yes)" "yes"
  check "an unparsable .d is counted" "$(stat_of "unparsed dep-info")" "1"
  check "an unparsable .d is not stored" "$(disk_entries)" "0"
  place_compile place-dep-b "$WORK/place-rustc/bad-dep/rustc"
  check "another checkout is not served the raw .d" "$(hits)" "0"
  check "and compiles for itself" "$(misses)" "2"

  # Under umask 077 the linker makes a binary 0700. Adding all three execute
  # bits makes it 0711: runnable by other users who cannot read it.
  reset_cache
  for tree in place-umask-a place-umask-b; do
    mkdir -p "$WORK/$tree/src"
    echo 'fn main() {}' > "$WORK/$tree/src/main.rs"
    ( umask 077 && cd "$WORK/$tree" && VCACHE_ROOTS="$WORK/$tree=bin" \
        "$VCACHE" rustc --crate-name umaskbin --crate-type bin \
        --emit=dep-info,link --out-dir "$WORK/$tree/out" src/main.rs ) >/dev/null 2>&1
  done
  check "the umask 077 binary crate hit" "$(hits)" "1"
  check "a binary placed after a miss under umask 077 is 0700" \
    "$(file_mode "$WORK/place-umask-a/out/umaskbin")" "700"
  check "a binary restored from a hit under umask 077 is 0700" \
    "$(file_mode "$WORK/place-umask-b/out/umaskbin")" "700"
fi

# --------------------------------------------------------------------------
section "9h. Outputs are written without fsync; entries keep theirs"

# Flushing an output before its rename was half the cost of restoring a large
# one under parallel load, and buys nothing the compiler's own write has: rustc
# and gcc do not fsync. A cache entry still must, since a torn entry is served.
# A preload shim records the file behind every fsync.
if [[ "$(uname)" != Linux ]]; then
  skipped "the fsync shim reads /proc/self/fd"
else
  cat > "$WORK/fsync-log.c" <<'FSYNCEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
static char log_path[4096];
__attribute__((constructor)) static void init(void) {
  const char *p = getenv("FSYNC_LOG");
  if (p != NULL) snprintf(log_path, sizeof log_path, "%s", p);
  unsetenv("LD_PRELOAD");
}
static void note(int fd) {
  char link[64], target[PATH_MAX];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(link, target, sizeof target - 1);
  if (n <= 0 || log_path[0] == '\0') return;
  target[n] = '\0';
  FILE *f = fopen(log_path, "a");
  if (f != NULL) { fprintf(f, "%s\n", target); fclose(f); }
}
int fsync(int fd) {
  note(fd);
  int (*real)(int) = dlsym(RTLD_NEXT, "fsync");
  return real(fd);
}
int fdatasync(int fd) {
  note(fd);
  int (*real)(int) = dlsym(RTLD_NEXT, "fdatasync");
  return real(fd);
}
FSYNCEOF
  gcc -shared -fPIC "$WORK/fsync-log.c" -o "$WORK/fsync-log.so" -ldl
  fsynced_under() {  # $1 = log, $2 = directory
    grep -c -F -- "$2/" "$1" 2>/dev/null || true
  }
  restore_log="$WORK/fsync-restore.vlog"

  if command -v rustc >/dev/null 2>&1; then
    reset_cache
    rm -f "$restore_log"
    for tree in fsync-rs-a fsync-rs-b; do
      mkdir -p "$WORK/$tree/src"
      echo 'pub fn value() -> u32 { 42 }' > "$WORK/$tree/src/lib.rs"
      : > "$WORK/$tree.fsync"
      ( cd "$WORK/$tree" && VCACHE_ROOTS="$WORK/$tree=crate" VCACHE_DAEMON=off \
          VCACHE_LOG="$restore_log" FSYNC_LOG="$WORK/$tree.fsync" \
          LD_PRELOAD="$WORK/fsync-log.so" \
          "$VCACHE" rustc --crate-name demo --crate-type lib \
          --emit=dep-info,link --out-dir "$WORK/$tree/out" src/lib.rs ) >/dev/null 2>&1
    done
    check "the fsync-observed rust compiles miss then hit" "$(misses) $(hits)" "1 1"
    check "a rust miss fsyncs its entry" \
      "$([[ $(fsynced_under "$WORK/fsync-rs-a.fsync" "$VCACHE_DIR") -gt 0 ]] && echo yes)" "yes"
    check "a rust miss places its outputs without fsync" \
      "$(fsynced_under "$WORK/fsync-rs-a.fsync" "$WORK/fsync-rs-a/out")" "0"
    check "a rust hit restores its outputs without fsync" \
      "$(fsynced_under "$WORK/fsync-rs-b.fsync" "$WORK/fsync-rs-b/out")" "0"
    check "a rust miss logs what it placed and how long it took" \
      "$(grep -cE '\] rust: placed 2 files, [0-9]+ bytes in [0-9]+\.[0-9]{3} ms$' "$restore_log")" "1"
    check "a rust hit logs what it restored and how long it took" \
      "$(grep -cE '\] rust: restored 2 files, [0-9]+ bytes in [0-9]+\.[0-9]{3} ms$' "$restore_log")" "1"
    check "and how long the hit took from lookup to placement" \
      "$(grep -cE '\] rust: hit total [0-9]+\.[0-9]{3} ms$' "$restore_log")" "1"
  else
    skipped "rustc not installed"
  fi

  reset_cache
  rm -f "$restore_log"
  for tree in fsync-cc-a fsync-cc-b; do
    make_project "$WORK/$tree"
    mkdir -p "$WORK/$tree/out"
    : > "$WORK/$tree.fsync"
    ( cd "$WORK/$tree" && VCACHE_ROOTS="$WORK/$tree=proj" VCACHE_DAEMON=off \
        VCACHE_LOG="$restore_log" FSYNC_LOG="$WORK/$tree.fsync" \
        LD_PRELOAD="$WORK/fsync-log.so" \
        "$VCACHE" g++ -c -MD -MF out/lib.d -I include src/lib.cc -o out/lib.o ) >/dev/null 2>&1
  done
  check "the fsync-observed C++ compiles miss then hit" "$(misses) $(hits)" "1 1"
  check "a C++ miss fsyncs its entry" \
    "$([[ $(fsynced_under "$WORK/fsync-cc-a.fsync" "$VCACHE_DIR") -gt 0 ]] && echo yes)" "yes"
  check "a C++ hit restores its object and .d without fsync" \
    "$(fsynced_under "$WORK/fsync-cc-b.fsync" "$WORK/fsync-cc-b/out")" "0"
  check "and both are restored" \
    "$([[ -s $WORK/fsync-cc-b/out/lib.o && -s $WORK/fsync-cc-b/out/lib.d ]] && echo yes)" "yes"
  check "a C++ hit logs what it restored and how long it took" \
    "$(grep -cE '\] hit: restored 2 files, [0-9]+ bytes in [0-9]+\.[0-9]{3} ms$' "$restore_log")" "1"
  check "and how long the hit took from lookup to placement" \
    "$(grep -cE '\] hit total [0-9]+\.[0-9]{3} ms$' "$restore_log")" "1"
fi

# --------------------------------------------------------------------------
section "9i. Rust: a miss is placed by rename"

# Reading rustc's output back and writing it again cost as much as the fsync
# on a large rlib. A rename moves the file rustc wrote. The .d still goes
# through memory, since it names the stage dir.
inode_of() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1"; }
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
if ! command -v rustc >/dev/null 2>&1; then
  skipped "rustc not installed"
else
  # --show-stats leaves out a reason that never happened.
  unplaceable() { local n; n=$(stat_of "output unplaceable"); echo "${n:-0}"; }
  rename_compile() {  # $1 = tree, $2 = rustc, then extra env assignments
    local tree=$1 rustc=$2
    shift 2
    ( cd "$WORK/$tree" && env VCACHE_ROOTS="$WORK/$tree=crate" VCACHE_DAEMON=off "$@" \
        "$VCACHE" "$rustc" --crate-name demo --crate-type lib \
        --emit=dep-info,link --out-dir "$WORK/$tree/out" src/lib.rs ) >/dev/null 2>&1
  }
  for tree in rename-a rename-b rename-xdev-a rename-xdev-b; do
    mkdir -p "$WORK/$tree/src"
    echo 'pub fn value() -> u32 { 42 }' > "$WORK/$tree/src/lib.rs"
  done

  reset_cache
  write_altering_rustc "$WORK/rename-rustc/rustc" \
    "{ stat -c %i libdemo.rlib 2>/dev/null || stat -f %i libdemo.rlib; } > $(printf %q "$WORK/rename-staged-inode")"
  rename_compile rename-a "$WORK/rename-rustc/rustc"
  check "the renamed miss stores its entry" "$(misses) $(unplaceable)" "1 0"
  check "the placed rlib is the file rustc wrote, not a copy" \
    "$(inode_of "$WORK/rename-a/out/libdemo.rlib")" "$(cat "$WORK/rename-staged-inode")"
  check "the .d names this output directory" \
    "$(grep -c "^$WORK/rename-a/out/libdemo.rlib:" "$WORK/rename-a/out/demo.d")" "1"
  check "the .d names neither the stage dir nor the placeholder" \
    "$(grep -cE 'vcache-rs-|/vcache-outdir' "$WORK/rename-a/out/demo.d")" "0"
  rename_compile rename-b rustc
  check "the entry captured before the rename serves a hit" "$(hits)" "1"
  check "and restores the same rlib" \
    "$(cmp -s "$WORK/rename-a/out/libdemo.rlib" "$WORK/rename-b/out/libdemo.rlib" && echo same)" "same"

  # The shims below interpose rename with LD_PRELOAD, which is Linux-only.
  if [[ "$(uname -s)" != Linux ]]; then
    skipped "EXDEV placement: the rename shim needs LD_PRELOAD (Linux)"
  else
  # The scratch dir falls back to $TMPDIR when the cache's cannot be made, and
  # $TMPDIR is often tmpfs. A shim makes every rename from outside the output
  # directory into it fail with EXDEV, as a rename across filesystems does.
  cat > "$WORK/rename-xdev.c" <<'XDEVEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static char into[4096];
__attribute__((constructor)) static void init(void) {
  const char *p = getenv("XDEV_INTO");
  if (p != NULL) snprintf(into, sizeof into, "%s/", p);
  unsetenv("LD_PRELOAD");
}
int rename(const char *from, const char *to) {
  size_t n = strlen(into);
  if (n > 1 && strncmp(to, into, n) == 0 && strncmp(from, into, n) != 0) {
    errno = EXDEV;
    return -1;
  }
  int (*real)(const char *, const char *) = dlsym(RTLD_NEXT, "rename");
  return real(from, to);
}
XDEVEOF
  gcc -shared -fPIC "$WORK/rename-xdev.c" -o "$WORK/rename-xdev.so" -ldl
  reset_cache
  xdev_log="$WORK/rename-xdev.vlog"
  rename_compile rename-xdev-a rustc XDEV_INTO="$WORK/rename-xdev-a/out" \
    LD_PRELOAD="$WORK/rename-xdev.so" VCACHE_LOG="$xdev_log"
  check "a miss whose rename fails with EXDEV still places and stores" \
    "$(misses) $(unplaceable) $(grep -c '\] rust: placed 2 files' "$xdev_log")" "1 0 1"
  rename_compile rename-xdev-b rustc
  check "and its outputs match what a hit restores" \
    "$(hits) $(cmp -s "$WORK/rename-xdev-a/out/libdemo.rlib" "$WORK/rename-xdev-b/out/libdemo.rlib" && echo same)" "1 same"
  check "the copied .d is localised too" \
    "$(grep -c "^$WORK/rename-xdev-a/out/libdemo.rlib:" "$WORK/rename-xdev-a/out/demo.d")" "1"

  # The copy is created at the umask's default mode, so the execute bit has to
  # be put back, and only where the umask lets the class read.
  reset_cache
  mkdir -p "$WORK/rename-xdev-bin/src"
  echo 'fn main() {}' > "$WORK/rename-xdev-bin/src/main.rs"
  ( umask 077 && cd "$WORK/rename-xdev-bin" && VCACHE_ROOTS="$WORK/rename-xdev-bin=bin" \
      VCACHE_DAEMON=off XDEV_INTO="$WORK/rename-xdev-bin/out" LD_PRELOAD="$WORK/rename-xdev.so" \
      "$VCACHE" rustc --crate-name xdevbin --crate-type bin \
      --emit=dep-info,link --out-dir "$WORK/rename-xdev-bin/out" src/main.rs ) >/dev/null 2>&1
  check "a binary copied after EXDEV under umask 077 is placed, not passed through" \
    "$(misses) $(unplaceable)" "1 0"
  check "and is 0700" "$(file_mode "$WORK/rename-xdev-bin/out/xdevbin")" "700"
  check "and runs" "$("$WORK/rename-xdev-bin/out/xdevbin" >/dev/null 2>&1 && echo ran)" "ran"
  fi
fi

# --------------------------------------------------------------------------
section "9j. Rust: large outputs are sidecars, restored by clone"

# An output of 4 MiB or more is kept beside the entry as <digest>.rustout and
# cloned on a hit (copied where the filesystem cannot clone), so its bytes
# never pass through the entry or memory. The entry's checksum then covers only
# the digest, so every hit hashes the clone.
if ! command -v rustc >/dev/null 2>&1; then
  skipped "rustc not installed"
else
  sidecar_files() {
    find "$VCACHE_DIR" -mindepth 2 -maxdepth 2 -type f -path "$VCACHE_DIR/??/*.rustout" \
      2>/dev/null | wc -l | tr -d ' '
  }
  largest_entry_bytes() {
    find "$VCACHE_DIR" -mindepth 2 -maxdepth 2 -type f -path "$VCACHE_DIR/??/*" \
      ! -name '*.rustout' -exec wc -c {} + 2>/dev/null | awk '$2 != "total" { print $1 }' |
      sort -n | tail -1
  }
  reason_count() { local n; n=$(stat_of "$1"); echo "${n:-0}"; }
  # 2 MiB of non-zero static data makes a 6 MiB rlib (object, embedded bitcode
  # and metadata), above the 4 MiB threshold and below the 8 MiB one before it;
  # the unused function makes rustc warn, which a hit replays.
  big_crate() {  # $1 = tree
    mkdir -p "$WORK/$1/src"
    printf '%s\n' 'pub static BIG: [u8; 2 << 20] = [7; 2 << 20];' \
      'pub fn value(i: usize) -> u8 { BIG[i] }' 'fn unused() {}' > "$WORK/$1/src/lib.rs"
  }
  sidecar_log="$WORK/sidecar.vlog"
  # sidecar_compile TREE RUSTC EMIT [env assignments...]
  sidecar_compile() {
    local tree=$1 rustc=$2 emit=$3
    shift 3
    ( cd "$WORK/$tree" && env VCACHE_ROOTS="$WORK/$tree=crate" VCACHE_DAEMON=off \
        VCACHE_LOG="$sidecar_log" "$@" \
        "$VCACHE" "$rustc" --crate-name big --crate-type lib --emit="$emit" \
        --out-dir "$WORK/$tree/out" src/lib.rs ) >/dev/null 2>"$WORK/$tree.stderr"
  }
  warnings_in() { grep -c 'function `unused` is never used' "$WORK/$1.stderr"; }
  for tree in side-a side-b side-c side-gone side-bad side-link-a side-link-b side-ro \
              side-s3 side-part-a side-part-b; do
    big_crate "$tree"
  done

  reset_cache
  rm -f "$sidecar_log"
  sidecar_compile side-a rustc dep-info,link
  check "a large rlib is stored as one sidecar" "$(misses) $(sidecar_files)" "1 1"
  check "and the entry does not carry its bytes" \
    "$([[ $(largest_entry_bytes) -lt 1048576 ]] && echo small)" "small"
  stored=$(find "$VCACHE_DIR" -type f -name '*.rustout' -print -quit)
  check "the sidecar is named by the rlib's digest and holds its bytes" \
    "$(cmp -s "$stored" "$WORK/side-a/out/libbig.rlib" && echo same)" "same"
  sidecar_compile side-b rustc dep-info,link
  check "another checkout hits" "$(hits)" "1"
  check "and restores the same rlib" \
    "$(cmp -s "$WORK/side-a/out/libbig.rlib" "$WORK/side-b/out/libbig.rlib" && echo same)" "same"
  check "as a file of its own, not a link to the sidecar" \
    "$([[ $(inode_of "$WORK/side-b/out/libbig.rlib") != $(inode_of "$stored") ]] && echo own)" "own"
  check "the hit replays the warning once" "$(warnings_in side-b)" "1"
  check "the hit's .d is localised" \
    "$(grep -c "^$WORK/side-b/out/libbig.rlib:" "$WORK/side-b/out/big.d")" "1"
  check "the hit leaves no temp in the output directory" \
    "$(find "$WORK/side-b/out" -name '.vcache-tmp-*' | wc -l | tr -d ' ')" "0"

  # Eviction is oldest-mtime-first over every file in the shards, and a hit
  # refreshes only what it reads: the sidecar must be refreshed by the hit.
  perl -e 'utime 946684800, 946684800, @ARGV' "$stored"  # BSD touch has no -d @
  sidecar_compile side-c rustc dep-info,link
  check "a hit on an aged sidecar" "$(hits)" "2"
  check "refreshes the sidecar's mtime" \
    "$([[ $(mtime_of "$stored") -gt 946684800 ]] && echo yes)" "yes"

  # A sidecar evicted on its own: the hit fails before anything reaches cargo,
  # and the compile replays its own diagnostics only.
  rm -f "$stored"
  sidecar_compile side-gone rustc dep-info,link
  check "a hit whose sidecar is gone recompiles" "$(hits) $(misses)" "2 2"
  check "and forwards the warning once, from the compile" "$(warnings_in side-gone)" "1"
  check "and logs why" "$(grep -c 'rust: sidecar .* is gone' "$sidecar_log")" "2"
  check "the recompile stores the sidecar again" "$(sidecar_files)" "1"

  # A torn sidecar fails its hash. It is removed, or failed hits would keep it
  # the freshest file in the store. The compile here fails, so nothing
  # replaces it.
  stored=$(find "$VCACHE_DIR" -type f -name '*.rustout' -print -quit)
  printf 'torn' | dd of="$stored" bs=1 seek=4096 conv=notrunc status=none
  write_altering_rustc "$WORK/side-rustc/failing/rustc" "exit 3"
  sidecar_compile side-bad "$WORK/side-rustc/failing/rustc" dep-info,link
  check "a sidecar that fails verification is not served" "$(hits)" "2"
  check "and is removed from the store" "$(sidecar_files)" "0"
  check "the failed verification is logged" \
    "$(grep -c 'failed digest verification' "$sidecar_log")" "1"

  # --emit=link alone leaves no .d, so the entry has no inline file at all.
  reset_cache
  sidecar_compile side-link-a rustc link
  sidecar_compile side-link-b rustc link
  check "an entry whose only output is a sidecar hits" "$(misses) $(hits)" "1 1"
  check "and restores it" \
    "$(cmp -s "$WORK/side-link-a/out/libbig.rlib" "$WORK/side-link-b/out/libbig.rlib" && echo same)" \
    "same"

  reset_cache
  sidecar_compile side-ro rustc dep-info,link VCACHE_READONLY=1
  check "a read-only miss places its large rlib" \
    "$(cmp -s "$WORK/side-a/out/libbig.rlib" "$WORK/side-ro/out/libbig.rlib" && echo same)" "same"
  check "and stores no sidecar" "$(sidecar_files)" "0"

  # An entry that can reach S3 must be whole on another host.
  reset_cache
  sidecar_compile side-s3 rustc dep-info,link VCACHE_S3_BUCKET=nobucket \
    VCACHE_S3_ENDPOINT=http://127.0.0.1:9 VCACHE_S3_PATH_STYLE=1 VCACHE_S3_REGION=us-east-1 \
    VCACHE_S3_NO_CREDENTIALS=1
  check "with S3 configured the large rlib stays inline" \
    "$(sidecar_files) $([[ $(largest_entry_bytes) -ge 4194304 ]] && echo inline)" "0 inline"

  # A cargo-made OUT_DIR baked into a large output, split across the scan's
  # 1 MiB reads, must keep the entry out of the store. The build still gets
  # its outputs and diagnostics.
  reset_cache
  mkdir -p "$WORK/side-leak/src" "$WORK/side-leak/target/out"
  echo 'pub fn answer() -> u32 { 42 }' > "$WORK/side-leak/target/out/gen.rs"
  echo 'include!(concat!(env!("OUT_DIR"), "/gen.rs")); fn unused() {}' \
    > "$WORK/side-leak/src/lib.rs"
  { head -c $((1048576 - 8)) /dev/zero | tr '\0' 'z'
    printf '%s' "$WORK/side-leak/target/out"
    head -c $((9 * 1048576)) /dev/zero | tr '\0' 'z'; } > "$WORK/side-leak.bin"
  write_altering_rustc "$WORK/side-rustc/leaky/rustc" "cp $(printf %q "$WORK/side-leak.bin") extra.bin"
  ( cd "$WORK/side-leak" && env OUT_DIR="$WORK/side-leak/target/out" VCACHE_DAEMON=off \
      VCACHE_ROOTS="$WORK/side-leak=crate:$WORK/side-leak/target=target" \
      VCACHE_RUST_PATH_ENV_VARS=OUT_DIR \
      "$VCACHE" "$WORK/side-rustc/leaky/rustc" --crate-name big --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/side-leak/out" src/lib.rs ) \
      >/dev/null 2>"$WORK/side-leak.stderr"
  check "a local OUT_DIR across a read boundary of a large output is refused" \
    "$(reason_count "env path in output")" "1"
  check "and stores no sidecar and no entry" "$(sidecar_files) $(disk_entries)" "0 0"
  check "the refused compile still places its outputs" \
    "$(cmp -s "$WORK/side-leak.bin" "$WORK/side-leak/out/extra.bin" && [[ -f "$WORK/side-leak/out/libbig.rlib" ]] && echo placed)" \
    "placed"
  check "and forwards its diagnostics" "$(warnings_in side-leak)" "1"

  if [[ "$(uname -s)" != Linux ]]; then
    skipped "a partly placed sidecar set: the rename shim needs LD_PRELOAD (Linux)"
  else
  # A rename that fails after another sidecar was already placed leaves a
  # partial set: no other manifest state or entry may be tried, only a compile
  # repairs every name. A shim fails the second rename into the output dir.
  cat > "$WORK/rename-second.c" <<'SECONDEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static char into[4096];
static int renames_into;
__attribute__((constructor)) static void init(void) {
  const char *p = getenv("FAIL_SECOND_RENAME_INTO");
  if (p != NULL) snprintf(into, sizeof into, "%s/", p);
  unsetenv("LD_PRELOAD");
}
int rename(const char *from, const char *to) {
  size_t n = strlen(into);
  if (n > 1 && strncmp(to, into, n) == 0 && ++renames_into == 2) {
    errno = EIO;
    return -1;
  }
  int (*real)(const char *, const char *) = dlsym(RTLD_NEXT, "rename");
  return real(from, to);
}
SECONDEOF
  gcc -shared -fPIC "$WORK/rename-second.c" -o "$WORK/rename-second.so" -ldl
  head -c $((9 * 1048576)) /dev/zero | tr '\0' 'q' > "$WORK/side-second.bin"
  write_altering_rustc "$WORK/side-rustc/two/rustc" "cp $(printf %q "$WORK/side-second.bin") second.bin"
  reset_cache
  rm -f "$sidecar_log"
  sidecar_compile side-part-a "$WORK/side-rustc/two/rustc" dep-info,link
  check "a compile with two large outputs stores two sidecars" "$(sidecar_files)" "2"
  sidecar_compile side-part-b "$WORK/side-rustc/two/rustc" dep-info,link \
    FAIL_SECOND_RENAME_INTO="$WORK/side-part-b/out" LD_PRELOAD="$WORK/rename-second.so"
  check "a hit that placed part of its set recompiles" "$(hits) $(misses)" "0 2"
  check "without trying the direct key" \
    "$(grep -c 'placed part of its set; recompiling' "$sidecar_log") $(grep -c 'unusable cache entry' "$sidecar_log")" \
    "1 0"
  check "and leaves the whole set as compiled" \
    "$(cmp -s "$WORK/side-part-a/out/libbig.rlib" "$WORK/side-part-b/out/libbig.rlib" && cmp -s "$WORK/side-second.bin" "$WORK/side-part-b/out/second.bin" && echo whole)" \
    "whole"
  check "with the warning forwarded once" "$(warnings_in side-part-b)" "1"
  fi

  # Under umask 077 the restored binary must be 0700, as the linker made it.
  reset_cache
  for tree in side-bin-a side-bin-b; do
    mkdir -p "$WORK/$tree/src"
    printf '%s\n' 'static BIG: [u8; 9 << 20] = [7; 9 << 20];' \
      'fn main() { std::process::exit(i32::from(BIG[std::env::args().count()]) - 7); }' \
      > "$WORK/$tree/src/main.rs"
    ( umask 077 && cd "$WORK/$tree" && VCACHE_ROOTS="$WORK/$tree=bin" VCACHE_DAEMON=off \
        "$VCACHE" rustc --crate-name sidebin --crate-type bin \
        --emit=dep-info,link --out-dir "$WORK/$tree/out" src/main.rs ) >/dev/null 2>&1
  done
  check "a large binary crate is a sidecar and hits" "$(sidecar_files) $(hits)" "1 1"
  check "and is restored 0700 under umask 077" "$(file_mode "$WORK/side-bin-b/out/sidebin")" "700"
  check "and runs" "$("$WORK/side-bin-b/out/sidebin" && echo ran)" "ran"

  # An older vcache sharing the store must not reach these entries: it reads
  # a v1 manifest and v3 keys. Set VCACHE_PREVIOUS to its binary to check.
  if [[ -n "${VCACHE_PREVIOUS:-}" && -x "${VCACHE_PREVIOUS:-}" ]]; then
    reset_cache
    big_crate side-prev-a
    big_crate side-prev-b
    sidecar_compile side-prev-a rustc dep-info,link
    printf 'stale rlib from an earlier build' > "$WORK/side-prev-b/stale.rlib"
    mkdir -p "$WORK/side-prev-b/out"
    cp "$WORK/side-prev-b/stale.rlib" "$WORK/side-prev-b/out/libbig.rlib"
    ( cd "$WORK/side-prev-b" && VCACHE_ROOTS="$WORK/side-prev-b=crate" VCACHE_DAEMON=off \
        "$VCACHE_PREVIOUS" rustc --crate-name big --crate-type lib --emit=dep-info,link \
        --out-dir "$WORK/side-prev-b/out" src/lib.rs ) >/dev/null 2>&1
    check "the previous vcache gets no hit from a store this one filled" "$(hits)" "0"
    check "and compiles the rlib itself" \
      "$(cmp -s "$WORK/side-prev-a/out/libbig.rlib" "$WORK/side-prev-b/out/libbig.rlib" && echo same)" \
      "same"
  else
    skipped "VCACHE_PREVIOUS not set: the older-reader check needs an older vcache binary"
  fi
fi

# --------------------------------------------------------------------------
section "9e. Rust: a rustc rebuilt in place is a new toolchain"

# `rustc -vV` is memoised. A relink often keeps the same byte count, so a memo
# keyed only by path and size answers the new binary from the old banner.
if ! command -v rustc >/dev/null 2>&1; then
  skipped "rustc not installed"
else
  reset_cache
  real_rustc=$(command -v rustc)
  banner=$("$real_rustc" -vV)
  mkdir -p "$WORK/rustc-swap/bin"
  write_fake_rustc() {  # $1 = dest, $2 = release value
    {
      printf '%s\n' '#!/bin/sh'
      printf '%s\n' 'if [ "$1" = "-vV" ]; then'
      printf '%s\n' "cat <<'END'"
      printf '%s\n' "$banner" | sed "s/^release: .*/release: $2/"
      printf '%s\n' 'END'
      printf '%s\n' 'exit 0'
      printf '%s\n' 'fi'
      printf 'exec %q "$@"\n' "$real_rustc"
    } > "$1"
    chmod +x "$1"
  }
  write_fake_rustc "$WORK/rustc-swap/rustc-a" "9.9.1"
  write_fake_rustc "$WORK/rustc-swap/rustc-b" "9.9.2"
  size_a=$(wc -c < "$WORK/rustc-swap/rustc-a" | tr -d ' ')
  size_b=$(wc -c < "$WORK/rustc-swap/rustc-b" | tr -d ' ')
  check "the two fake rustc scripts are the same size" "$size_a" "$size_b"
  if cmp -s "$WORK/rustc-swap/rustc-a" "$WORK/rustc-swap/rustc-b"; then
    bad "the two fake rustc scripts differ"
  else
    ok "the two fake rustc scripts differ"
  fi
  cp "$WORK/rustc-swap/rustc-a" "$WORK/rustc-swap/bin/rustc"
  chmod +x "$WORK/rustc-swap/bin/rustc"

  swap_log="$WORK/rustc-swap.log"
  : > "$swap_log"
  swap_compile() {
    ( cd "$WORK/rust-a" && VCACHE_ROOTS="$WORK/rust-a=crate" VCACHE_LOG="$swap_log" \
        "$VCACHE" "$WORK/rustc-swap/bin/rustc" --crate-name demo --crate-type lib \
        -C debuginfo=2 --emit=dep-info,link --out-dir "$WORK/rust-a/out" src/lib.rs ) \
        >/dev/null
  }
  swap_compile
  check "the first swapped rustc compile misses" "$(misses)" "1"
  key_before=$(sed -n 's/.*\] rust key \([0-9a-f][0-9a-f]*\) for .*/\1/p' "$swap_log" | head -1)
  swap_compile
  check "the same rustc hits" "$(hits)" "1"

  cp "$WORK/rustc-swap/rustc-b" "$WORK/rustc-swap/bin/rustc"
  chmod +x "$WORK/rustc-swap/bin/rustc"
  touch -d '+2 seconds' "$WORK/rustc-swap/bin/rustc"
  swap_compile
  check "a rebuilt rustc misses" "$(misses)" "2"
  key_after=$(sed -n 's/.*\] rust key \([0-9a-f][0-9a-f]*\) for .*/\1/p' "$swap_log" | tail -1)
  if [[ -n "$key_before" && "$key_before" != "$key_after" ]]; then
    ok "a rebuilt rustc logs a different rust key"
  else
    bad "a rebuilt rustc logs a different rust key (before ${key_before:-missing}, after ${key_after:-missing})"
  fi

  # Same banner at two paths with different mtimes. The cache key is the
  # banner, so the second checkout hits. mtime stays in the local memo.
  reset_cache
  for tree in rustc-share-a rustc-share-b; do
    mkdir -p "$WORK/$tree/src"
    cat > "$WORK/$tree/src/lib.rs" <<'EOF'
mod helper;
pub fn location() -> &'static str { file!() }
pub fn value() -> u32 { helper::value() }
EOF
    cat > "$WORK/$tree/src/helper.rs" <<'EOF'
pub fn value() -> u32 { 42 }
EOF
    cp "$WORK/rustc-swap/rustc-a" "$WORK/$tree/rustc"
    chmod +x "$WORK/$tree/rustc"
  done
  touch -d '2020-01-01 00:00:00' "$WORK/rustc-share-a/rustc"
  touch -d '2024-06-01 00:00:00' "$WORK/rustc-share-b/rustc"
  ( cd "$WORK/rustc-share-a" && VCACHE_ROOTS="$WORK/rustc-share-a=crate" \
      "$VCACHE" "$WORK/rustc-share-a/rustc" --crate-name demo --crate-type lib \
      -C debuginfo=2 --emit=dep-info,link --out-dir "$WORK/rustc-share-a/out" src/lib.rs ) \
      >/dev/null
  check "the first copy of one rustc banner misses" "$(misses)" "1"
  ( cd "$WORK/rustc-share-b" && VCACHE_ROOTS="$WORK/rustc-share-b=crate" \
      "$VCACHE" "$WORK/rustc-share-b/rustc" --crate-name demo --crate-type lib \
      -C debuginfo=2 --emit=dep-info,link --out-dir "$WORK/rustc-share-b/out" src/lib.rs ) \
      >/dev/null
  check "two rustc copies with one banner share an entry" "$(hits)" "1"
fi

# --------------------------------------------------------------------------
section "9f. Concurrent manifest stores keep both states"

# Two worktrees load the same manifest, each adds its own state, and the
# second store must not drop the first. The fifo holds one of them still
# until the other has stored.
if ! command -v rustc >/dev/null 2>&1; then
  skipped "rustc not installed"
else
  reset_cache
  man_tree() {  # $1 dir, $2 helper return value
    mkdir -p "$1/src"
    cat > "$1/src/lib.rs" << 'EOF'
mod helper;
pub fn v() -> u32 { helper::v() }
EOF
    printf 'pub fn v() -> u32 { %s }\n' "$2" > "$1/src/helper.rs"
  }
  man_tree "$WORK/man-a" 1
  man_tree "$WORK/man-b" 2
  man_tree "$WORK/man-c" 3
  man_compile() {  # $1 dir, $2 log (may be empty)
    # An expanded VAR=value is a command word, not an assignment, so the log
    # path has to be a literal prefix when it is set.
    if [[ -n "$2" ]]; then
      ( cd "$1" && VCACHE_ROOTS="$1=crate" VCACHE_LOG="$2" \
          "$VCACHE" rustc --crate-name manmerge --crate-type lib \
          --emit=dep-info,link --out-dir "$1/out" src/lib.rs ) >/dev/null
    else
      ( cd "$1" && VCACHE_ROOTS="$1=crate" \
          "$VCACHE" rustc --crate-name manmerge --crate-type lib \
          --emit=dep-info,link --out-dir "$1/out" src/lib.rs ) >/dev/null
    fi
  }
  man_compile "$WORK/man-a" ""
  check "the first manifest version misses" "$(misses)" "1"
  fifo="$WORK/manifest-pause.fifo"
  mkfifo "$fifo"
  blog="$WORK/man-b-pause.log"
  rm -f "$blog"
  ( cd "$WORK/man-b" && VCACHE_ROOTS="$WORK/man-b=crate" VCACHE_LOG="$blog" \
      VCACHE_TEST_PAUSE_BEFORE_MANIFEST_PUT="$fifo" \
      "$VCACHE" rustc --crate-name manmerge --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/man-b/out" src/lib.rs ) >/dev/null &
  bpid=$!
  waiting=0
  for _ in $(seq 1 200); do
    if grep -q 'manifest: waiting before put' "$blog" 2>/dev/null; then waiting=1; break; fi
    if ! kill -0 "$bpid" 2>/dev/null; then break; fi
    sleep 0.05
  done
  check "the second manifest store waits" "$waiting" "1"
  if [[ "$waiting" == 1 ]]; then
    man_compile "$WORK/man-c" ""
  fi
  release_pause_fifo "$fifo" "$bpid" "$waiting"
  for _ in $(seq 1 200); do
    if ! kill -0 "$bpid" 2>/dev/null; then break; fi
    sleep 0.05
  done
  wait "$bpid" || true
  blog2="$WORK/man-b-hit.log"
  rm -f "$blog2"
  ( cd "$WORK/man-b" && VCACHE_ROOTS="$WORK/man-b=crate" VCACHE_LOG="$blog2" \
      "$VCACHE" rustc --crate-name manmerge --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/man-b/out" src/lib.rs ) >/dev/null
  check "version 2 hits through the manifest" \
    "$(grep -c 'rust manifest hit' "$blog2" || true)" "1"
  check "version 2 does not run dep-info" "$(grep -c 'rust dep-info:' "$blog2" || true)" "0"
  blog3="$WORK/man-c-hit.log"
  rm -f "$blog3"
  ( cd "$WORK/man-c" && VCACHE_ROOTS="$WORK/man-c=crate" VCACHE_LOG="$blog3" \
      "$VCACHE" rustc --crate-name manmerge --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/man-c/out" src/lib.rs ) >/dev/null
  check "version 3 hits through the manifest" \
    "$(grep -c 'rust manifest hit' "$blog3" || true)" "1"
  check "version 3 does not run dep-info" "$(grep -c 'rust dep-info:' "$blog3" || true)" "0"
fi

# --------------------------------------------------------------------------
section "9b. Rust crates that read the environment"

# rustc lists each variable read by env!/option_env! as a "# env-dep:" line in
# its dep-info. Those are key inputs, not source files to hash.
if command -v rustc >/dev/null 2>&1; then
  reset_cache
  for tree in rust-env-a rust-env-b; do
    mkdir -p "$WORK/$tree/src" "$WORK/$tree/out"
    cat > "$WORK/$tree/src/lib.rs" <<'EOF'
pub const COMMIT: Option<&str> = option_env!("DEMO_UNSET");
pub const SET: &str = env!("DEMO_SET");
EOF
  done
  envlog="$WORK/rust-env.log"
  rust_env() {  # $1 = tree; the caller's environment decides DEMO_SET/DEMO_UNSET
    ( cd "$WORK/$1" && VCACHE_ROOTS="$WORK/$1=envcrate" VCACHE_LOG="$envlog" \
        "$VCACHE" rustc --crate-name demo --edition 2021 --crate-type lib \
        --emit=dep-info,link --out-dir "$WORK/$1/out" src/lib.rs ) 2>/dev/null
  }

  : > "$envlog"
  DEMO_SET=1 rust_env rust-env-a
  check "env-reading crate is a miss, not a passthrough" "$(misses)" "1"
  check "env deps are not hashed as sources" \
    "$(grep -c 'could not read source' "$envlog")" "0"
  check "env deps are logged as env deps" \
    "$(grep -c 'rust env-dep DEMO_UNSET (unset)' "$envlog")" "1"
  check "restored dep-info keeps the env-dep lines for cargo" \
    "$(grep -cx '# env-dep:DEMO_SET=1' "$WORK/rust-env-a/out/demo.d")" "1"
  cp "$WORK/rust-env-a/out/libdemo.rlib" "$WORK/rust-env-a.rlib"

  DEMO_SET=1 rust_env rust-env-a
  check "same environment hits" "$(hits)" "1"

  DEMO_SET=2 rust_env rust-env-a
  check "a changed value misses" "$(misses)" "2"

  DEMO_SET=1 DEMO_UNSET=x rust_env rust-env-a
  check "setting an unset variable misses" "$(misses)" "3"

  DEMO_SET=1 rust_env rust-env-b
  check "a second directory hits" "$(hits)" "2"
  if cmp -s "$WORK/rust-env-a.rlib" "$WORK/rust-env-b/out/libdemo.rlib"; then
    ok "env-reading rlibs are byte-identical across directories"
  else
    bad "env-reading rlibs are byte-identical across directories"
  fi
else
  printf '  \033[33mSKIP\033[0m rustc not installed\n'
fi

# --------------------------------------------------------------------------
section "9b2. Rust: path-valued env deps named in VCACHE_RUST_PATH_ENV_VARS"

# A crate with a build script include!s generated code from OUT_DIR, which cargo
# points into each checkout's own target directory. Listed, the value is keyed
# canonically and the crate hits from another checkout; a crate that bakes the
# value into its artifact is never stored.
if command -v rustc >/dev/null 2>&1; then
  reset_cache
  for tree in rust-out-a rust-out-b; do
    mkdir -p "$WORK/$tree/src" "$WORK/$tree/target/out" "$WORK/$tree/deps"
    echo 'pub fn answer() -> u32 { 42 }' > "$WORK/$tree/target/out/gen.rs"
    echo 'include!(concat!(env!("OUT_DIR"), "/gen.rs"));' > "$WORK/$tree/src/lib.rs"
    echo 'pub const DIR: &str = env!("OUT_DIR");' > "$WORK/$tree/src/baked.rs"
  done
  outlog="$WORK/rust-out.log"
  # rust_out TREE SOURCE [env assignments...]
  rust_out() {
    local tree=$1 source=$2; shift 2
    ( cd "$WORK/$tree" && env OUT_DIR="$WORK/$tree/target/out" VCACHE_LOG="$outlog" \
        VCACHE_ROOTS="$WORK/$tree=crate:$WORK/$tree/target=target" "$@" \
        "$VCACHE" rustc --crate-name "$(basename "$source" .rs)" --edition 2021 \
        --crate-type lib --emit=dep-info,link --out-dir "$WORK/$tree/deps" "src/$source" ) 2>/dev/null
  }

  rust_out rust-out-a lib.rs
  rust_out rust-out-b lib.rs
  check "unlisted, OUT_DIR keeps another checkout from hitting" "$(misses)" "2"

  reset_cache
  rust_out rust-out-a lib.rs VCACHE_RUST_PATH_ENV_VARS=OUT_DIR
  rust_out rust-out-b lib.rs VCACHE_RUST_PATH_ENV_VARS=OUT_DIR
  check "listed, OUT_DIR hits from another checkout" "$(hits)" "1"
  if cmp -s "$WORK/rust-out-a/deps/liblib.rlib" "$WORK/rust-out-b/deps/liblib.rlib"; then
    ok "the served rlib is byte-identical to the compiled one"
  else
    bad "the served rlib is byte-identical to the compiled one"
  fi
  check "the restored dep-info names this checkout's OUT_DIR for cargo" \
    "$(grep -cx "# env-dep:OUT_DIR=$WORK/rust-out-b/target/out" "$WORK/rust-out-b/deps/lib.d")" "1"
  check "and its generated source" \
    "$(grep -c "^$WORK/rust-out-b/target/out/gen.rs:" "$WORK/rust-out-b/deps/lib.d")" "1"
  rust_out rust-out-b lib.rs VCACHE_RUST_PATH_ENV_VARS=OUT_DIR
  check "the restored checkout then hits through the manifest" "$(hits)" "2"

  reset_cache
  rust_out rust-out-a baked.rs VCACHE_RUST_PATH_ENV_VARS=OUT_DIR
  check "a crate that bakes OUT_DIR in is not stored" \
    "$("$VCACHE" --show-stats | sed -n 's/^ *env path in output *//p')" "1"
  rust_out rust-out-b baked.rs VCACHE_RUST_PATH_ENV_VARS=OUT_DIR
  check "so another checkout compiles its own" "$(misses)" "2"
  check "and its rlib holds its own path" \
    "$(grep -qa "$WORK/rust-out-b/target/out" "$WORK/rust-out-b/deps/libbaked.rlib" && echo yes)" "yes"
else
  printf '  \033[33mSKIP\033[0m rustc not installed\n'
fi

# --------------------------------------------------------------------------
section "9c. Rust: the incremental directory is not part of the key"

# cargo passes -C incremental=<target-dir>/<profile>/incremental to every
# workspace crate, so two target directories are two checkouts here. Only the
# crate is under a root; the incremental directories are not.
if command -v rustc >/dev/null 2>&1; then
  reset_cache
  mkdir -p "$WORK/rust-inc/src"
  cat > "$WORK/rust-inc/src/lib.rs" <<'EOF'
pub fn twice(x: u32) -> u32 { x * 2 }
pub fn label(x: u32) -> String { format!("value {x}") }
EOF
  # rust_inc TARGET [extra rustc args...]
  rust_inc() {
    local target=$1; shift
    ( cd "$WORK/rust-inc" && VCACHE_ROOTS="$WORK/rust-inc=crate" \
        VCACHE_LOG="$WORK/$target.log" \
        "$VCACHE" rustc --crate-name inc --crate-type lib -C debuginfo=2 \
        --emit=dep-info,metadata,link --out-dir "$WORK/$target/deps" "$@" \
        src/lib.rs ) 2>/dev/null
  }
  rust_key_of() { sed -n 's/.*rust key \([0-9a-f]*\) for .*/\1/p' "$WORK/$1.log" | head -1; }

  rust_inc inc-t1 -C "incremental=$WORK/inc-t1/incremental"
  check "first incremental compile is a miss" "$(misses)" "1"
  check "the miss leaves rustc's incremental state in its own directory" \
    "$([[ -n "$(ls -A "$WORK/inc-t1/incremental" 2>/dev/null)" ]] && echo yes)" "yes"

  rust_inc inc-t2 -Cincremental="$WORK/inc-t2/incremental"
  check "a different incremental directory still hits" "$(hits)" "1"
  check "the key ignores the incremental directory" \
    "$(rust_key_of inc-t2)" "$(rust_key_of inc-t1)"
  for artifact in libinc.rlib libinc.rmeta; do
    if cmp -s "$WORK/inc-t1/deps/$artifact" "$WORK/inc-t2/deps/$artifact"; then
      ok "restored $artifact is byte-identical to the compiled one"
    else
      bad "restored $artifact is byte-identical to the compiled one"
    fi
  done
  check "restored dep-info matches the compiled one apart from its directory" \
    "$(sed "s#$WORK/inc-t1/#$WORK/inc-t2/#g" "$WORK/inc-t1/deps/inc.d")" \
    "$(cat "$WORK/inc-t2/deps/inc.d")"
  # The entry holds the --emit artifacts only; rustc's session state is never
  # captured, so a hit has none to restore.
  check "a hit restores exactly the emitted artifacts" \
    "$(cd "$WORK/inc-t2/deps" && find . -mindepth 1 | sort | tr '\n' ' ')" \
    "./inc.d ./libinc.rlib ./libinc.rmeta "
  check "a hit does not create the incremental directory" \
    "$([[ -e "$WORK/inc-t2/incremental" ]] && echo exists || echo absent)" "absent"

  # Incremental mode raises rustc's default codegen-unit count, which changes
  # the objects, so whether it is on stays in the key: a non-incremental compile
  # of the same crate gets its own entry.
  rust_inc inc-t3
  check "a non-incremental compile does not share the incremental entry" "$(misses)" "2"
  if [[ -n "$(rust_key_of inc-t3)" && "$(rust_key_of inc-t3)" != "$(rust_key_of inc-t1)" ]]; then
    ok "the key records whether incremental is on"
  else
    bad "the key records whether incremental is on"
  fi

  # The restored artifacts above are the stored ones by construction. A real
  # compile into another incremental directory shows the bytes do not depend on
  # it, which is what makes leaving the directory out of the key sound. rustc
  # names each codegen-unit object with a random per-session suffix, so even a
  # recompile into the same directory differs there; that suffix is normalised.
  VCACHE_RECACHE=1 rust_inc inc-t4 -C "incremental=$WORK/inc-t4/incremental"
  check "a recache compile runs rustc in its own incremental directory" \
    "$([[ -n "$(ls -A "$WORK/inc-t4/incremental" 2>/dev/null)" ]] && echo yes)" "yes"
  session_suffix() {
    LC_ALL=C grep -aoE 'inc\.[a-z0-9]+\.[a-z0-9]+\.rcgu\.o' "$1" | head -1 | cut -d. -f3
  }
  # Older rustc (1.75, for one) names the object inc.<cgu>.rcgu.o with no
  # session suffix; there the two rlibs must simply be identical.
  t1_suffix=$(session_suffix "$WORK/inc-t1/deps/libinc.rlib")
  t4_suffix=$(session_suffix "$WORK/inc-t4/deps/libinc.rlib")
  if { [[ -z "$t1_suffix" && -z "$t4_suffix" ]] &&
         cmp -s "$WORK/inc-t4/deps/libinc.rlib" "$WORK/inc-t1/deps/libinc.rlib"; } ||
     { [[ -n "$t1_suffix" && -n "$t4_suffix" ]] &&
         LC_ALL=C sed "s/$t4_suffix/$t1_suffix/g" "$WORK/inc-t4/deps/libinc.rlib" |
           cmp -s - "$WORK/inc-t1/deps/libinc.rlib"; }; then
    ok "libinc.rlib compiled in another incremental directory matches apart from the session"
  else
    bad "libinc.rlib compiled in another incremental directory matches apart from the session"
  fi
  if cmp -s "$WORK/inc-t1/deps/libinc.rmeta" "$WORK/inc-t4/deps/libinc.rmeta"; then
    ok "libinc.rmeta compiled in another incremental directory is byte-identical"
  else
    bad "libinc.rmeta compiled in another incremental directory is byte-identical"
  fi
else
  skipped "rustc not installed"
fi

# --------------------------------------------------------------------------
section "9d. Rust: manifest-verified lookups skip the dep-info run"

# rustc's dep-info run expands every macro, so on a hit it can cost more than
# everything else vcache does. A remembered state whose files, env values and
# extern digests all still match answers the lookup without it.
if command -v rustc >/dev/null 2>&1; then
  reset_cache
  for tree in rust-man-a rust-man-b; do
    mkdir -p "$WORK/$tree/src" "$WORK/$tree/out"
    cat > "$WORK/$tree/src/lib.rs" <<'EOF'
mod helper;
pub const DATA: &str = include_str!("data.txt");
pub const COMMIT: Option<&str> = option_env!("DEMO_UNSET");
pub fn value() -> u32 { helper::value() }
EOF
    echo 'pub fn value() -> u32 { 42 }' > "$WORK/$tree/src/helper.rs"
    echo 'hello' > "$WORK/$tree/src/data.txt"
  done
  manlog="$WORK/rust-man.log"
  rust_man() {  # $1 = tree; each run gets a fresh log
    : > "$manlog"
    ( cd "$WORK/$1" && VCACHE_ROOTS="$WORK/$1=mancrate" VCACHE_LOG="$manlog" \
        "$VCACHE" rustc --crate-name man --edition 2021 --crate-type lib \
        --emit=dep-info,link --out-dir "$WORK/$1/out" src/lib.rs ) 2>/dev/null
  }
  dep_info_runs() { grep -c 'rust dep-info:' "$manlog"; }
  logged() { grep -cF "$1" "$manlog"; }

  rust_man rust-man-a
  check "first manifest-mode compile is a miss" "$(misses)" "1"
  check "a first compile logs none stored once" "$(logged 'rust manifest: none stored')" "1"
  check "a miss asks rustc for dep-info" "$(dep_info_runs)" "1"
  check "the miss records one state" "$(logged 'rust manifest: stored 1 states')" "1"
  cp "$WORK/rust-man-a/out/libman.rlib" "$WORK/rust-man-a.rlib"

  rust_man rust-man-a
  check "an unchanged crate hits" "$(hits)" "1"
  check "the hit skips the dep-info run" "$(dep_info_runs)" "0"
  check "the hit names the state that matched" "$(logged 'rust manifest hit: state 1 of 1')" "1"
  check "and counts as a manifest hit" "$(stat_of 'manifest hits')" "1"

  echo 'pub fn value() -> u32 { 43 }' > "$WORK/rust-man-a/src/helper.rs"
  rust_man rust-man-a
  check "an edited module misses" "$(misses)" "2"
  check "the rejection names the edited module" \
    "$(logged 'state 1 of 1 rejected: src/helper.rs changed')" "1"
  check "the manifest now holds two states" "$(logged 'rust manifest: stored 2 states')" "1"

  echo 'pub fn value() -> u32 { 42 }' > "$WORK/rust-man-a/src/helper.rs"
  rust_man rust-man-a
  check "reverting the module hits" "$(hits)" "2"
  check "the reverted hit skips the dep-info run" "$(dep_info_runs)" "0"
  check "the reverted hit uses the second state" "$(logged 'rust manifest hit: state 2 of 2')" "1"

  echo 'changed' > "$WORK/rust-man-a/src/data.txt"
  rust_man rust-man-a
  check "an edited include_str! file misses" "$(misses)" "3"
  check "the rejection names the included file" \
    "$(logged 'state 1 of 2 rejected: src/data.txt changed')" "1"
  echo 'hello' > "$WORK/rust-man-a/src/data.txt"

  DEMO_UNSET=x rust_man rust-man-a
  check "setting a variable the crate reads misses" "$(misses)" "4"
  check "the rejection names the variable" \
    "$(logged "state 1 of 3 rejected: env DEMO_UNSET is 'x', was unset")" "1"

  VCACHE_RUST_DEP_INFO=always rust_man rust-man-a
  check "rust_dep_info=always still hits" "$(hits)" "3"
  check "rust_dep_info=always runs dep-info" "$(dep_info_runs)" "1"
  check "rust_dep_info=always leaves the manifest alone" "$(logged 'rust manifest')" "0"

  rust_man rust-man-b
  check "a second directory hits" "$(hits)" "4"
  check "the second directory skips the dep-info run" "$(dep_info_runs)" "0"
  if cmp -s "$WORK/rust-man-a.rlib" "$WORK/rust-man-b/out/libman.rlib"; then
    ok "the manifest hit restores a byte-identical rlib"
  else
    bad "the manifest hit restores a byte-identical rlib"
  fi
  check "show-config reports the policy" \
    "$(VCACHE_RUST_DEP_INFO=always "$VCACHE" --show-config | grep -c 'rust dep-info: *always')" "1"
else
  skipped "rustc not installed"
fi

# --------------------------------------------------------------------------
section "9d. Cost records"

mkdir -p "$WORK/cost-src"
cat > "$WORK/cost-src/t.cc" << 'EOF'
int cost_probe() { return 1; }
EOF
# Cost records feed only single-flight and admission. With both off, the
# default, a miss writes none.
reset_cache
( cd "$WORK/cost-src" && VCACHE_ROOTS="$WORK/cost-src=proj" \
    "$VCACHE" g++ -c t.cc -o "$WORK/cost.o" )
check "by default a miss writes no cost record" \
  "$(find "$VCACHE_DIR/costs" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"
( cd "$WORK/cost-src" && VCACHE_ROOTS="$WORK/cost-src=proj" VCACHE_DAEMON_ADMISSION=1 \
    VCACHE_READONLY=1 "$VCACHE" g++ -c t.cc -o "$WORK/cost-ro.o" -DREADONLY_COST )
check "nor does a read-only miss with admission on" \
  "$(find "$VCACHE_DIR/costs" -type f 2>/dev/null | wc -l | tr -d ' ')" "0"

export VCACHE_DAEMON_SINGLE_FLIGHT=1
reset_cache
COST_LOG="$WORK/cost.log"
rm -f "$COST_LOG"
( cd "$WORK/cost-src" && VCACHE_ROOTS="$WORK/cost-src=proj" VCACHE_LOG="$COST_LOG" \
    "$VCACHE" g++ -c t.cc -o "$WORK/cost.o" )
check "cost compile is a miss" "$(misses)" "1"

cost_key=$(sed -n 's/.*\] key \([0-9a-f][0-9a-f]*\) for .*/\1/p' "$COST_LOG" | head -1)
cost_entry="$VCACHE_DIR/${cost_key:0:2}/${cost_key:2}"
cost_rss=$(grep -a -o 'max_rss_kb: [0-9][0-9]*' "$cost_entry" 2>/dev/null | head -1 | awk '{print $2}')
if [[ -n "${cost_rss:-}" && "$cost_rss" -gt 0 ]]; then
  ok "blob meta carries max_rss_kb > 0"
else
  bad "blob meta carries max_rss_kb > 0 (key=${cost_key:-missing} rss=${cost_rss:-missing})"
fi
if grep -a -q 'wall_ms: [0-9]' "$cost_entry" 2>/dev/null; then
  ok "blob meta carries wall_ms"
else
  bad "blob meta carries wall_ms"
fi

cost_show=$("$VCACHE" --show-costs)
if printf '%s\n' "$cost_show" | grep -q '^compile records 1 '; then
  ok "--show-costs lists the compile with records 1"
else
  bad "--show-costs lists the compile with records 1"
  printf '%s\n' "$cost_show" | sed 's/^/         /'
fi
cost_lines=$(grep -c 'cost: compile' "$COST_LOG" || true)
check "exactly one cost: compile line on a miss" "$cost_lines" "1"
cost_any=$(grep -c 'cost: ' "$COST_LOG" || true)
check "the preprocess probe is not recorded as a cost" "$cost_any" "1"

( cd "$WORK/cost-src" && VCACHE_ROOTS="$WORK/cost-src=proj" VCACHE_LOG="$COST_LOG" \
    "$VCACHE" g++ -c t.cc -o "$WORK/cost.o" )
check "the second cost compile hits" "$(hits)" "1"
cost_lines=$(grep -c 'cost: compile' "$COST_LOG" || true)
check "a hit adds no cost line" "$cost_lines" "1"

cat > "$WORK/cost-src/bad.cc" << 'EOF'
int broken() { return
EOF
COST_FAIL_LOG="$WORK/cost-fail.log"
rm -f "$COST_FAIL_LOG"
( cd "$WORK/cost-src" && VCACHE_ROOTS="$WORK/cost-src=proj" VCACHE_LOG="$COST_FAIL_LOG" \
    "$VCACHE" g++ -c bad.cc -o "$WORK/cost-bad.o" ) >/dev/null 2>&1 || true
cost_fail=$(grep -c 'cost: compile .* exit=' "$COST_FAIL_LOG" || true)
check "a failed compile is still recorded, with its exit" "$cost_fail" "1"
cost_fail_any=$(grep -c 'cost: ' "$COST_FAIL_LOG" || true)
check "a failed compile records exactly one cost line" "$cost_fail_any" "1"

mkdir -p "$WORK/cost-die"
gxx=$(command -v g++)
cat > "$WORK/cost-die/cc" << EOF
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = "-E" ]; then
    exec $gxx "\$@"
  fi
done
kill -ABRT \$\$
EOF
chmod +x "$WORK/cost-die/cc"
cat > "$WORK/cost-die/t.cc" << 'EOF'
int live() { return 1; }
EOF
COST_SIG_LOG="$WORK/cost-signal.log"
rm -f "$COST_SIG_LOG"
( cd "$WORK/cost-die" && VCACHE_COMPILER_CHECK=mtime VCACHE_ROOTS="$WORK/cost-die=proj" \
    VCACHE_LOG="$COST_SIG_LOG" \
    "$VCACHE" "$WORK/cost-die/cc" -c t.cc -o "$WORK/cost-die.o" ) >/dev/null 2>&1 || true
cost_sig=$(grep -c 'cost: compile .* exit=' "$COST_SIG_LOG" || true)
check "a compiler killed by a signal is still recorded, with its exit" "$cost_sig" "1"

if command -v rustc >/dev/null 2>&1; then
  reset_cache
  mkdir -p "$WORK/cost-rust/src"
  cat > "$WORK/cost-rust/src/lib.rs" << 'EOF'
pub fn cost_rust() -> u32 { 1 }
EOF
  RLOG="$WORK/cost-rust.log"
  rm -f "$RLOG"
  ( cd "$WORK/cost-rust" && VCACHE_ROOTS="$WORK/cost-rust=crate" VCACHE_LOG="$RLOG" \
      "$VCACHE" rustc --crate-name costrust --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/cost-rust/out" src/lib.rs ) >/dev/null
  check "a rustc miss logs exactly one cost: rustc line" \
    "$(grep -c 'cost: rustc' "$RLOG" || true)" "1"
  check "the rust dep-info run is not a cost record" \
    "$(grep -c 'cost: ' "$RLOG" || true)" "1"
  check "the rust miss did run dep-info" \
    "$(grep -c 'rust dep-info:' "$RLOG" || true)" "1"
  rkey=$(sed -n 's/.*\] rust key \([0-9a-f][0-9a-f]*\) for .*/\1/p' "$RLOG" | head -1)
  rentry="$VCACHE_DIR/${rkey:0:2}/${rkey:2}"
  if grep -a -q 'max_rss_kb: [0-9]' "$rentry" 2>/dev/null; then
    ok "a rustc blob meta carries max_rss_kb"
  else
    bad "a rustc blob meta carries max_rss_kb"
  fi
  ( cd "$WORK/cost-rust" && VCACHE_ROOTS="$WORK/cost-rust=crate" VCACHE_LOG="$RLOG" \
      "$VCACHE" rustc --crate-name costrust --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/cost-rust/out" src/lib.rs ) >/dev/null
  check "a rust hit adds no cost line" "$(grep -c 'cost: rustc' "$RLOG" || true)" "1"
  ( cd "$WORK/cost-rust" && VCACHE_RUST_DEP_INFO=always \
      VCACHE_ROOTS="$WORK/cost-rust=crate" VCACHE_LOG="$RLOG" \
      "$VCACHE" rustc --crate-name costrust --crate-type lib \
      --emit=dep-info,link --out-dir "$WORK/cost-rust/out" src/lib.rs ) >/dev/null
  check "a rust key hit adds no cost line" "$(grep -c 'cost: rustc' "$RLOG" || true)" "1"
  check "the always policy hits on the rust key" "$(hits)" "2"
else
  skipped "rustc not installed"
fi

if [[ "$(uname -s)" == Linux ]]; then
  reset_cache
  mkdir -p "$WORK/cost-link"
  printf 'int main(void){return 0;}\n' > "$WORK/cost-link/main.c"
  gcc -c "$WORK/cost-link/main.c" -o "$WORK/cost-link/main.o"
  LLOG="$WORK/cost-link.log"
  rm -f "$LLOG"
  ( cd "$WORK/cost-link" && VCACHE_LINK_CACHE=1 VCACHE_ROOTS="$WORK/cost-link=proj" \
      VCACHE_LOG="$LLOG" "$VCACHE" gcc main.o -o main )
  check "a link logs exactly one cost: link line" \
    "$(grep -c 'cost: link' "$LLOG" || true)" "1"
else
  skipped "link cost records are Linux-only"
fi
unset VCACHE_DAEMON_SINGLE_FLIGHT

# --------------------------------------------------------------------------
section "10. cache management commands"

reset_cache
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -c -I include src/lib.cc -o "$WORK/z.o" ) 2>/dev/null
"$VCACHE" --clear >/dev/null
check "counters are zero after --clear" "$(misses)" "0"
( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -c -I include src/lib.cc -o "$WORK/z.o" ) 2>/dev/null
check "compile after --clear misses again" "$(misses)" "1"
"$VCACHE" --zero-stats >/dev/null
check "--zero-stats resets counters" "$(misses)" "0"

# VCACHE_DISABLE must bypass the cache but still compile.
reset_cache
( cd "$WORK/checkout-a" && VCACHE_DISABLE=1 \
    "$VCACHE" g++ -c -I include src/lib.cc -o "$WORK/dis.o" ) 2>/dev/null
check "disabled compile still produces an object" "$([[ -f "$WORK/dis.o" ]] && echo yes)" "yes"
check "disabled compile records no lookups" "$(misses)" "0"

# A global cache budget must not behave like 256 independent tiny budgets.
# Keep several entries concentrated in one shard and verify an explicit trim
# leaves them alone while their aggregate size remains below the configured
# global limit.
reset_cache
mkdir -p "$VCACHE_DIR/aa"
for n in 1 2 3; do
  dd if=/dev/zero of="$VCACHE_DIR/aa/entry$n" bs=1024 count=1 status=none
done
VCACHE_CACHE_SIZE=10K "$VCACHE" --trim >/dev/null
check "global trim preserves a skewed shard below the total budget" \
  "$(find "$VCACHE_DIR/aa" -type f | wc -l | tr -d " ")" "3"

# --------------------------------------------------------------------------
section "11. S3 layer (against a mock object store)"

# The sections from here to the jobserver count the entries, lookups and
# stores one compile makes. A C/C++ manifest adds an entry and two lookups to
# each, so it is off until then; section 19 runs it through the daemon.
export VCACHE_CXX_MANIFEST=0

if command -v python3 >/dev/null 2>&1; then
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/s3-objects"
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  # Wait for the port to accept connections.
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  export AWS_ACCESS_KEY_ID=AKIDEXAMPLE
  export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
  export VCACHE_S3_BUCKET=testbucket
  export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
  export VCACHE_S3_PATH_STYLE=1
  export VCACHE_S3_REGION=us-east-1

  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s1.o" ) 2>/dev/null
  check "compile with s3 enabled is a miss" "$(misses)" "1"
  objects_written=$(find "$S3DIR" -type f 2>/dev/null | wc -l | tr -d " ")
  check "entry was uploaded to s3" "$objects_written" "1"
  # One store, both layers. Asserted before the local layer is wiped below,
  # since that would otherwise destroy the only evidence -- and the disk hit
  # further down proves backfill, which is a different path entirely.
  check "the same store also wrote the local layer" "$(disk_entries)" "1"

  # Drop the local layer entirely: the next lookup must be served by S3.
  rm -rf "$VCACHE_DIR"
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s2.o" ) 2>/dev/null
  check "remote hit with an empty local cache" "$(stat_of 'cache hit (s3)')" "1"
  if cmp -s "$WORK/s1.o" "$WORK/s2.o"; then
    ok "object restored from s3 is byte-identical"
  else
    bad "object restored from s3 is byte-identical"
  fi

  # The remote hit should have been promoted into the local layer.
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s3.o" ) 2>/dev/null
  check "backfilled entry now serves from disk" "$(hits)" "1"

  # --- ttl ------------------------------------------------------------------
  #
  # Age is taken from the object's Last-Modified, so backdating the stored file
  # is what an expired entry looks like from vcache's side.
  # GNU touch accepts -d with a relative date; BSD's does not, and neither
  # spelling of `find -newermt` is portable either. python3 is already a
  # prerequisite for this whole section, and setting an mtime through it is
  # exact and the same everywhere. Takes an age in seconds; `only_recent`
  # restricts it to objects written in the last minute, which is how the
  # eviction test gives its three entries distinct ages.
  backdate() {
    python3 - "$S3DIR" "$1" "${2:-all}" <<'BACKDATE'
import os, sys, time
root, ago, scope = sys.argv[1], float(sys.argv[2]), sys.argv[3]
now = time.time()
for dirpath, _, names in os.walk(root):
    for n in names:
        p = os.path.join(dirpath, n)
        if scope == "only_recent" and now - os.stat(p).st_mtime > 60:
            continue
        os.utime(p, (now - ago, now - ago))
BACKDATE
  }
  day=86400

  reset_cache
  backdate "$((40 * day))"
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s5.o" ) 2>/dev/null
  check "an entry past its ttl is not served" "$(stat_of 'cache hit (s3)')" "0"
  check "and is counted as a miss instead" "$(misses)" "1"

  # The same object inside the window still serves, so the previous check is
  # about age and not about the object having become unreadable.
  reset_cache
  backdate "$((2 * day))"
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s6.o" ) 2>/dev/null
  check "an entry inside the ttl still serves" "$(stat_of 'cache hit (s3)')" "1"

  # A ttl of zero disables the check rather than expiring everything.
  reset_cache
  backdate "$((400 * day))"
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      VCACHE_S3_TTL_DAYS=0 \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/s7.o" ) 2>/dev/null
  check "ttl=0 disables expiry" "$(stat_of 'cache hit (s3)')" "1"

  # --- refresh on hit -------------------------------------------------------
  #
  # Reads never move Last-Modified, so an entry hit every day would still
  # expire a ttl after it was written. A hit on an entry past the refresh age
  # (half the ttl by default) copies it onto itself, which resets that age.
  # Age of the oldest object in the bucket, in whole days.
  s3_age_days() {
    python3 - "$S3DIR" <<'AGE'
import os, sys, time
paths = [os.path.join(d, n) for d, _, ns in os.walk(sys.argv[1]) for n in ns]
print(int((time.time() - min(os.stat(p).st_mtime for p in paths)) // 86400))
AGE
  }
  s3_hit_b() {
    ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" "$@" \
        "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/sr.o" ) 2>/dev/null
  }

  reset_cache
  backdate "$((20 * day))"
  s3_hit_b env VCACHE_LOG="$WORK/refresh.log"
  check "an entry past the refresh age still serves" "$(stat_of 'cache hit (s3)')" "1"
  check "and is refreshed: its age starts again" "$(s3_age_days)" "0"
  check "the refresh is logged" "$(grep -c 'days old; refreshed' "$WORK/refresh.log")" "1"
  check "a refresh is not a cache media error" "$(stat_of 'cache media errors')" "0"
  check "a refresh adds no object" "$(find "$S3DIR" -type f | wc -l | tr -d " ")" "1"

  reset_cache
  backdate "$((5 * day))"
  s3_hit_b
  check "a young entry serves" "$(stat_of 'cache hit (s3)')" "1"
  check "and is left alone" "$(s3_age_days)" "5"

  reset_cache
  s3_hit_b env VCACHE_S3_REFRESH_DAYS=3
  check "an explicit refresh age applies" "$(s3_age_days)" "0"

  reset_cache
  backdate "$((20 * day))"
  s3_hit_b env VCACHE_S3_REFRESH_DAYS=0
  check "refresh_days=0 disables refreshing" "$(s3_age_days)" "20"

  # With no ttl the default refresh age is "never", but an explicit one still
  # works: it is how to keep a bucket lifecycle rule from expiring live entries.
  reset_cache
  s3_hit_b env VCACHE_S3_TTL_DAYS=0
  check "no ttl means no default refresh" "$(s3_age_days)" "20"
  reset_cache
  s3_hit_b env VCACHE_S3_TTL_DAYS=0 VCACHE_S3_REFRESH_DAYS=10
  check "an explicit refresh age works without a ttl" "$(s3_age_days)" "0"

  # An expired entry is a miss and must not be revived by a refresh.
  reset_cache
  backdate "$((40 * day))"
  s3_hit_b
  check "an expired entry is not refreshed" "$(stat_of 'cache hit (s3)')" "0"

  # A read-only client never writes, refreshes included.
  reset_cache
  backdate "$((20 * day))"
  s3_hit_b env VCACHE_READONLY=1
  check "a read-only client serves the hit" "$(stat_of 'cache hit (s3)')" "1"
  check "but does not refresh it" "$(s3_age_days)" "20"

  check "a refresh age past the ttl is warned about" \
        "$(VCACHE_S3_REFRESH_DAYS=30 "$VCACHE" --show-config 2>&1 | grep -c 'entries expire before they are refreshed')" "1"
  check "show-config reports the refresh age" \
        "$("$VCACHE" --show-config | grep -c 'refresh: *entries at least 15 days old')" "1"

  # A refused copy, and one S3 fails after answering 200, both leave the hit
  # standing and the entry as it was.
  for mode in MOCK_S3_DENY_COPY MOCK_S3_COPY_ERROR_200; do
    stop_s3
    env "$mode=1" python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
    S3PID=$!
    for _ in $(seq 1 50); do
      python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
      sleep 0.1
    done
    reset_cache
    backdate "$((20 * day))"
    s3_hit_b env VCACHE_LOG="$WORK/refresh-$mode.log"
    check "$mode: the hit still serves" "$(stat_of 'cache hit (s3)')" "1"
    check "$mode: the entry keeps its age" "$(s3_age_days)" "20"
    check "$mode: no cache media error" "$(stat_of 'cache media errors')" "0"
    check "$mode: the failure is logged" "$(grep -c 'refresh failed' "$WORK/refresh-$mode.log")" "1"
  done
  stop_s3
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  # --- trim -----------------------------------------------------------------

  before=$(find "$S3DIR" -type f | wc -l | tr -d " ")
  check "one object present before trimming" "$before" "1"

  # Nothing to enforce: no ttl and no cap must leave the bucket alone.
  VCACHE_S3_TTL_DAYS=0 "$VCACHE" --trim >/dev/null 2>&1
  check "trim with nothing configured deletes nothing" "$(find "$S3DIR" -type f | wc -l | tr -d " ")" "1"

  # Expired by age.
  backdate "$((40 * day))"
  "$VCACHE" --trim > "$WORK/trim.out" 2>&1
  check "trim deletes an expired object" "$(find "$S3DIR" -type f | wc -l | tr -d " ")" "0"
  if grep -q 'deleted 1 expired' "$WORK/trim.out"; then
    ok "trim reports what it deleted"
  else
    bad "trim reports what it deleted"
  fi

  # Evicted by the byte budget, oldest first, and across a paged listing:
  # MOCK_S3_PAGE_SIZE=1 forces vcache to follow continuation tokens.
  reset_cache
  for n in 1 2 3; do
    ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
        "$VCACHE" g++ -g -O$n -c -I include src/lib.cc -o "$WORK/t$n.o" ) 2>/dev/null
    # Distinct ages so eviction order is well defined.
    backdate "$(( (4 - n) * day ))" only_recent
  done
  check "three distinct entries stored" "$(find "$S3DIR" -type f | wc -l | tr -d " ")" "3"

  stop_s3
  MOCK_S3_PAGE_SIZE=1 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  # A cap just under the total forces at least one eviction; the 80% target
  # means it keeps going past the cap itself.
    # find -printf is GNU's; concatenating and counting bytes is exact everywhere.
  total_bytes=$(find "$S3DIR" -type f -exec cat {} + | wc -c | tr -d ' ')
  VCACHE_S3_TTL_DAYS=0 VCACHE_S3_CACHE_SIZE="$((total_bytes - 1))" \
    "$VCACHE" --trim > "$WORK/trim2.out" 2>&1
  after=$(find "$S3DIR" -type f | wc -l | tr -d " ")
  if [[ "$after" -lt 3 && "$after" -ge 1 ]]; then
    ok "trim evicts down to the byte budget across a paged listing"
  else
    bad "trim evicts down to the byte budget across a paged listing (left $after of 3)"
  fi
  if grep -qE 'listed 3 objects' "$WORK/trim2.out"; then
    ok "trim followed the continuation tokens to see every object"
  else
    bad "trim followed the continuation tokens to see every object"
  fi

  # An unreachable remote must degrade to a miss, never break the build.
  stop_s3
  rm -rf "$VCACHE_DIR"
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O0 -c -I include src/lib.cc -o "$WORK/s4.o" ) 2>/dev/null
  rc=$?
  check "build succeeds when s3 is unreachable" "$rc" "0"

  # --- media failures are warned about, and can be made fatal ---------------
  #
  # The server is dead at this point, so every s3 request is a real transport
  # failure rather than a miss.
  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O1 -c -I include src/lib.cc -o "$WORK/m1.o" ) 2>"$WORK/m1.err"
  rc=$?
  check "a broken cache layer still exits 0 by default" "$rc" "0"
  if grep -q 'warning: cache layer failed' "$WORK/m1.err"; then
    ok "and warns on stderr rather than failing silently"
  else
    bad "and warns on stderr rather than failing silently"
  fi
  # Both the lookup and the store should have been reported.
  check "media failures are counted" \
    "$([[ "$(stat_of 'cache media errors')" -ge 2 ]] && echo yes)" "yes"
  check "the object is still produced" "$([[ -s "$WORK/m1.o" ]] && echo yes)" "yes"

  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" --error-on-cache-media-failure \
      g++ -O1 -c -I include src/lib.cc -o "$WORK/m2.o" ) 2>/dev/null
  check "--error-on-cache-media-failure exits 90" "$?" "90"
  check "and still leaves a usable object behind" \
    "$([[ -s "$WORK/m2.o" ]] && echo yes)" "yes"

  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      VCACHE_ERROR_ON_CACHE_MEDIA_FAILURE=1 \
      "$VCACHE" g++ -O1 -c -I include src/lib.cc -o "$WORK/m3.o" ) 2>/dev/null
  check "the environment variable has the same effect" "$?" "90"

  # A cold cache must not be mistaken for a broken one: same flag, no s3.
  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      VCACHE_S3_BUCKET= AWS_ACCESS_KEY_ID= AWS_SECRET_ACCESS_KEY= \
      "$VCACHE" --error-on-cache-media-failure \
      g++ -O1 -c -I include src/lib.cc -o "$WORK/m4.o" ) 2>/dev/null
  check "a plain miss is not a media failure" "$?" "0"

  # --- the ListBucket diagnostic -------------------------------------------
  #
  # Restart the mock as a bucket that denies both the listing and any missing
  # object, which is how real S3 behaves without s3:ListBucket.
  stop_s3
  MOCK_S3_NO_LISTBUCKET=1 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/lb1.o" ) 2>"$WORK/lb1.err"
  rc=$?
  check "a bucket without ListBucket still builds" "$rc" "0"
  if grep -q 'does not grant s3:ListBucket' "$WORK/lb1.err"; then
    ok "and says so"
  else
    bad "and says so"
  fi
  if grep -q 'assume_no_list_bucket' "$WORK/lb1.err"; then
    ok "and names the config key that silences it"
  else
    bad "and names the config key that silences it"
  fi
  # The 403 is still treated as an ordinary miss, not a media failure.
  check "a denied lookup on such a bucket is a miss, not an error" \
    "$(stat_of 'cache media errors')" "0"

  # The config-file key suppresses both the warning and the extra probe.
  cat > "$WORK/no-list.toml" <<TOML
[cache.s3]
assume_no_list_bucket = true
TOML
  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      VCACHE_CONFIG="$WORK/no-list.toml" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/lb2.o" ) 2>"$WORK/lb2.err"
  if grep -q 'does not grant s3:ListBucket' "$WORK/lb2.err"; then
    bad "assume_no_list_bucket silences the warning"
  else
    ok "assume_no_list_bucket silences the warning"
  fi

  # With ListBucket available, a 403 on the object means something really is
  # wrong, and must be reported rather than filed as a miss. Deleting the
  # object directory makes every GET a miss; the listing still succeeds.
  stop_s3
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/lb3.o" ) 2>"$WORK/lb3.err"
  if grep -q 'does not grant s3:ListBucket' "$WORK/lb3.err"; then
    bad "a bucket that does grant ListBucket produces no warning"
  else
    ok "a bucket that does grant ListBucket produces no warning"
  fi

  stop_s3

  # A bucket shedding load answers 503 SlowDown. That is not a failed store,
  # it is a store to try again: without a retry the entry is lost, the compile
  # is counted as a cache media error, and the next build recompiles it.
  MOCK_S3_TRANSIENT_PUT_FAILURES=2 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  rm -rf "$S3DIR"; mkdir -p "$S3DIR"
  reset_cache
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/slow1.o" ) 2>"$WORK/slow1.err"
  check "a throttled store still produces the object" \
        "$([[ -s "$WORK/slow1.o" ]] && echo yes)" "yes"
  check "and reports no cache media error" \
        "$("$VCACHE" --show-stats | awk '/^cache media errors[[:space:]]/ { print $NF }')" "0"
  # The point of the retry: the entry actually reached the bucket, so a fresh
  # local cache can still hit it.
  reset_cache
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/slow2.o" ) 2>/dev/null
  check "and the retried store is readable from s3 afterwards" \
        "$("$VCACHE" --show-stats | awk '/^cache hit \(s3\)[[:space:]]/ { print $NF }')" "1"

  stop_s3

  # A compile that genuinely fails must keep reporting the compiler's status,
  # not vcache's, even with the flag on and s3 down.
  printf 'int main(){ return notdefined; }\n' > "$WORK/broken.c"
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" --error-on-cache-media-failure \
      g++ -c "$WORK/broken.c" -o "$WORK/m5.o" ) 2>/dev/null
  check "a compiler error still wins over the cache status" "$([[ $? -ne 0 && $? -ne 90 ]] && echo yes)" "yes"
  check "object still produced with s3 down" "$([[ -s "$WORK/s4.o" ]] && echo yes)" "yes"

  check_mocks_gone
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VCACHE_S3_BUCKET \
        VCACHE_S3_ENDPOINT VCACHE_S3_PATH_STYLE VCACHE_S3_REGION
else
  printf '  \033[33mSKIP\033[0m python3 not installed\n'
fi

# --------------------------------------------------------------------------
section "11b. cache daemon"

# Every daemon here is stopped explicitly; the short idle timeout is a backstop
# so a failed assertion cannot leave one running long after the suite.
export VCACHE_DAEMON_IDLE_TIMEOUT=60

daemon_stat() { "$VCACHE" --daemon-status 2>/dev/null | grep -F "$1" | head -1 | awk '{print $NF}'; }
daemon_pid() { "$VCACHE" --daemon-status 2>/dev/null | awk '/^daemon pid/ {print $NF}'; }
compile_a() {
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$1" ) 2>/dev/null
}
compile_b() {
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$1" ) 2>/dev/null
}

# Runs a command with a deadline, reporting "timeout" instead of hanging the
# suite. macOS has no timeout(1).
with_deadline() {
  local secs=$1; shift
  "$@" & local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if (( waited >= secs * 10 )); then kill -9 "$pid" 2>/dev/null; echo timeout; return; fi
    sleep 0.1; waited=$((waited+1))
  done
  wait "$pid"; echo "exit=$?"
}

reset_cache
check "--start-daemon starts one" \
  "$("$VCACHE" --start-daemon | grep -c 'daemon started')" "1"
check "a second --start-daemon finds it running" \
  "$("$VCACHE" --start-daemon | grep -c 'already running')" "1"
DPID=$(daemon_pid)
check "the daemon reports its pid" "$([[ -n "$DPID" ]] && kill -0 "$DPID" && echo yes)" "yes"
check "its state directory is private" \
  "$(ls -ld "$VCACHE_DIR/daemon" | cut -c1-10)" "drwx------"

export VCACHE_DAEMON=on
compile_a "$WORK/d1.o"
DLOG="$WORK/daemon-disk-hit.log"
rm -f "$DLOG"
( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" VCACHE_LOG="$DLOG" \
    "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/d2.o" ) 2>/dev/null
check "a disk hit logs hit on disk" "$(grep -c 'hit on disk' "$DLOG" || true)" "1"
check "a compile through the daemon misses, then" "$(misses)" "1"
check "the other checkout hits through the daemon" "$(hits)" "1"
check "the daemon served both lookups" "$(daemon_stat 'lookups')" "2"
check "and took the store" "$(daemon_stat 'stores')" "1"
if cmp -s "$WORK/d1.o" "$WORK/d2.o"; then
  ok "objects through the daemon are byte-identical"
else
  bad "objects through the daemon are byte-identical"
fi
check "the entry is in the ordinary disk layer" "$(disk_entries)" "1"
check "--show-stats mentions the running daemon" \
  "$("$VCACHE" --show-stats | grep -c '^daemon .*running')" "1"

# A client whose cache differs is refused and runs in-process, so it still
# builds and still caches -- just not through the daemon.
VCACHE_CACHE_SIZE=5G compile_a "$WORK/d3.o"
check "a client with a different cache config still compiles" \
  "$([[ -s "$WORK/d3.o" ]] && echo yes)" "yes"
check "and the daemon recorded the refusal" \
  "$("$VCACHE" --daemon-status | grep -c '1 refused')" "1"
check "the refused client hit the disk layer in-process" "$(hits)" "2"

# A daemon killed outright: compiles fall back, and a new one can take over
# the lock and the leftover socket.
kill -9 "$DPID" 2>/dev/null; sleep 0.2
compile_b "$WORK/d4.o"
check "a compile after the daemon is killed still hits, in-process" "$(hits)" "3"
check "--start-daemon replaces a killed daemon" \
  "$("$VCACHE" --start-daemon | grep -c 'daemon started')" "1"
check "--stop-daemon stops it" "$("$VCACHE" --stop-daemon | grep -c 'stopped')" "1"
check "and nothing answers afterwards" \
  "$("$VCACHE" --daemon-status >/dev/null 2>&1; echo $?)" "1"

# auto: the first compile starts the daemon. It must not keep the build's
# output pipe open, or `$(...)` -- and make, and a CI step -- never finishes.
export VCACHE_DAEMON=auto
reset_cache
result=$(with_deadline 20 bash -c "out=\$(cd '$WORK/checkout-a' && VCACHE_ROOTS='$WORK/checkout-a=proj' '$VCACHE' g++ -O2 -c -I include src/lib.cc -o '$WORK/d5.o' 2>&1); echo \"\$out\"")
check "auto mode does not hold the caller's output open" \
  "$([[ "$result" != *timeout* ]] && echo yes)" "yes"
check "auto mode started a daemon" "$([[ -n "$(daemon_pid)" ]] && echo yes)" "yes"
check "and the compile went through it" "$(daemon_stat 'stores')" "1"
"$VCACHE" --stop-daemon >/dev/null

# A relative VCACHE_DIR names the same cache for the daemon, which runs from
# "/", as for the compile that started it. Otherwise the daemon would refuse
# its own client.
mkdir -p "$WORK/rel"
( cd "$WORK/rel" && VCACHE_DIR=relcache VCACHE_ROOTS="$WORK/checkout-a=proj" \
    "$VCACHE" g++ -O2 -c -I "$WORK/checkout-a/include" "$WORK/checkout-a/src/lib.cc" \
    -o "$WORK/rel/r.o" ) 2>/dev/null
check "auto mode with a relative VCACHE_DIR serves its own client" \
  "$(cd "$WORK/rel" && VCACHE_DIR=relcache "$VCACHE" --daemon-status | awk '/^stores/ {print $NF}')" "1"
( cd "$WORK/rel" && VCACHE_DIR=relcache "$VCACHE" --stop-daemon >/dev/null )

# A daemon whose cache directory is deleted from under it exits rather than
# lingering unreachable until its idle timeout.
reset_cache
"$VCACHE" --start-daemon >/dev/null
DPID=$(daemon_pid)
reset_cache
for _ in $(seq 1 30); do kill -0 "$DPID" 2>/dev/null || break; sleep 0.1; done
check "a daemon whose cache directory is deleted exits" \
  "$(kill -0 "$DPID" 2>/dev/null && echo running || echo exited)" "exited"

# Idle exit.
VCACHE_DAEMON_IDLE_TIMEOUT=1 "$VCACHE" --start-daemon >/dev/null
sleep 2.5
check "an idle daemon exits on its own" \
  "$("$VCACHE" --daemon-status >/dev/null 2>&1; echo $?)" "1"
export VCACHE_DAEMON=on

if command -v python3 >/dev/null 2>&1; then
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/daemon-s3"
  stop_s3
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  s3_objects() { find "$S3DIR" -type f 2>/dev/null | wc -l | tr -d " "; }

  export AWS_ACCESS_KEY_ID=AKIDEXAMPLE
  export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
  export VCACHE_S3_BUCKET=testbucket
  export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
  export VCACHE_S3_PATH_STYLE=1
  export VCACHE_S3_REGION=us-east-1

  reset_cache
  "$VCACHE" --start-daemon >/dev/null
  compile_a "$WORK/ds1.o"
  check "a store through the daemon reaches disk" "$(disk_entries)" "1"
  stop_out=$("$VCACHE" --stop-daemon)
  check "--stop-daemon drains the upload" "$(grep -c 'uploaded 1, failed 0' <<<"$stop_out")" "1"
  check "the entry reached s3" "$(s3_objects)" "1"

  # A fresh local cache: the daemon fetches from s3 and backfills disk.
  reset_cache
  "$VCACHE" --start-daemon >/dev/null
  compile_b "$WORK/ds2.o"
  check "the daemon serves an s3 hit" "$(stat_of 'cache hit (s3)')" "1"
  check "and backfills the disk layer" "$(disk_entries)" "1"
  if cmp -s "$WORK/ds1.o" "$WORK/ds2.o"; then
    ok "the object from s3 via the daemon is byte-identical"
  else
    bad "the object from s3 via the daemon is byte-identical"
  fi
  "$VCACHE" --stop-daemon >/dev/null

  # The daemon performs the s3 read, so it is the daemon that refreshes.
  reset_cache
  backdate "$((20 * day))"
  "$VCACHE" --start-daemon >/dev/null
  compile_b "$WORK/ds-refresh.o"
  check "the daemon serves an old s3 entry" "$(stat_of 'cache hit (s3)')" "1"
  check "and refreshes it" "$(s3_age_days)" "0"
  "$VCACHE" --stop-daemon >/dev/null

  # A journalled upload left by a daemon that died is sent by the next one.
  rm -rf "$S3DIR"; mkdir -p "$S3DIR"
  entry=$(find "$VCACHE_DIR" -mindepth 2 -maxdepth 2 -type f -path "$VCACHE_DIR/??/*" | head -1)
  key="$(basename "$(dirname "$entry")")$(basename "$entry")"
  mkdir -p "$VCACHE_DIR/daemon/pending"
  : > "$VCACHE_DIR/daemon/pending/$key"
  "$VCACHE" --start-daemon >/dev/null
  stop_out=$("$VCACHE" --stop-daemon)
  check "a journalled upload is recovered and sent" "$(s3_objects)" "1"
  check "and its journal entry is cleared" \
    "$(find "$VCACHE_DIR/daemon/pending" -type f | wc -l | tr -d ' ')" "0"

  # Uploads are asynchronous, so a failed one cannot fail the compile that
  # stored it. --stop-daemon is where it surfaces, and where the strict flag
  # turns it into an exit status.
  stop_s3
  reset_cache
  "$VCACHE" --start-daemon >/dev/null
  compile_a "$WORK/ds3.o"
  check "a compile with s3 down still produces its object" \
    "$([[ -s "$WORK/ds3.o" ]] && echo yes)" "yes"
  VCACHE_ERROR_ON_CACHE_MEDIA_FAILURE=1 "$VCACHE" --stop-daemon > "$WORK/stop.out"
  check "--stop-daemon reports the failed upload" "$?" "90"
  check "and says so" "$(grep -c 'failed 1' "$WORK/stop.out")" "1"

  check_mocks_gone
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VCACHE_S3_BUCKET \
        VCACHE_S3_ENDPOINT VCACHE_S3_PATH_STYLE VCACHE_S3_REGION
else
  skipped "daemon s3 tests: python3 not installed"
fi
"$VCACHE" --stop-daemon >/dev/null 2>&1
unset VCACHE_DAEMON VCACHE_DAEMON_IDLE_TIMEOUT

# --------------------------------------------------------------------------
section "11c. A held blob is a memory hit"

# With the disk layer off, a store waits in the upload queue. The next lookup
# is served from that queue. The client logs the layer and still counts a
# disk hit: the stats file's positional lines are a format other tools read.
if ! command -v python3 >/dev/null 2>&1; then
  skipped "held-hit test: python3 not installed"
else
  reset_cache
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/held-s3"
  stop_s3
  MOCK_S3_LATENCY_MS=3000 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  export AWS_ACCESS_KEY_ID=AKIDEXAMPLE
  export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
  export VCACHE_S3_BUCKET=testbucket
  export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
  export VCACHE_S3_PATH_STYLE=1
  export VCACHE_S3_REGION=us-east-1
  export VCACHE_DISK=0
  export VCACHE_DAEMON=on
  "$VCACHE" --start-daemon >/dev/null
  ( cd "$WORK/checkout-a" && VCACHE_ROOTS="$WORK/checkout-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/held1.o" ) 2>/dev/null
  check "the held-blob compile misses" "$(misses)" "1"
  HLOG="$WORK/held-hit.log"
  rm -f "$HLOG"
  ( cd "$WORK/checkout-b" && VCACHE_ROOTS="$WORK/checkout-b=proj" VCACHE_LOG="$HLOG" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/held2.o" ) 2>/dev/null
  check "a held hit logs hit on memory" "$(grep -c 'hit on memory' "$HLOG" || true)" "1"
  check "a held hit counts as a disk hit" "$(hits)" "1"
  check "the daemon counts a memory hit" "$(daemon_stat 'hit (memory)')" "1"
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
  stop_s3
  check_mocks_gone
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VCACHE_S3_BUCKET \
        VCACHE_S3_ENDPOINT VCACHE_S3_PATH_STYLE VCACHE_S3_REGION \
        VCACHE_DISK VCACHE_DAEMON
fi

# --------------------------------------------------------------------------
section "11b2. A second store during an upload is the one S3 keeps"

# Two stores of one key, the second while the first upload is still in the
# mock's latency. The bucket must end on the second value.
if ! command -v python3 >/dev/null 2>&1; then
  skipped "rewrite upload test: python3 not installed"
else
  reset_cache
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/rewrite-s3"
  stop_s3
  MOCK_S3_LATENCY_MS=500 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  export AWS_ACCESS_KEY_ID=AKIDEXAMPLE
  export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
  export VCACHE_S3_BUCKET=testbucket
  export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
  export VCACHE_S3_PATH_STYLE=1
  export VCACHE_S3_REGION=us-east-1
  export VCACHE_DAEMON=on
  "$VCACHE" --start-daemon >/dev/null
  rewrite_key=22222222222222222222222222222222
  printf 'manifest-v1' | "$VCACHE" --test-put "$rewrite_key"
  printf 'manifest-v2' | "$VCACHE" --test-put "$rewrite_key"
  check "a merged re-put is not a second queued upload" \
    "$(daemon_stat 'uploads queued')" "1"
  "$VCACHE" --stop-daemon >/dev/null
  rewrite_obj="$S3DIR/${rewrite_key:0:2}__${rewrite_key:2}"
  check "the bucket object is the second store" "$(cat "$rewrite_obj" 2>/dev/null)" "manifest-v2"
  stop_s3

  # One upload thread, so a slow put stays in flight or queued on purpose.
  # A small body sleeps longer and is written when that sleep ends, so the
  # last completion is the value left in the bucket.
  stop_s3
  export VCACHE_DISK=0
  export VCACHE_TEST_MAX_HELD_BYTES=10
  export VCACHE_DAEMON_UPLOAD_THREADS=1
  export MOCK_S3_LATENCY_MS=200
  export MOCK_S3_APPLY_AFTER_LATENCY=1
  export MOCK_S3_SLOW_UNDER_BYTES=10
  export MOCK_S3_SLOW_UNDER_EXTRA_MS=1500

  upload_identity() {
    "$VCACHE" --daemon-status 2>/dev/null | awk '
      $1=="uploads" && $2=="queued" {q=$NF}
      $1=="completed" {c=$NF}
      $1=="bytes" {seen_bytes=1}
      $1=="failed" && seen_bytes {f=$NF}
      $1=="skipped" {s=$NF}
      $1=="pending" {p=$NF}
      $1=="uploads" && $2=="superseded" {u=$NF}
      END {
        sum = c+0 + f+0 + s+0 + p+0 + u+0
        if (q+0 == sum) print "yes"
        else print q "!=" sum
      }'
  }
  start_order_s3() {  # $1 storage dir
    stop_s3
    S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
    S3DIR="$1"
    python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
    S3PID=$!
    for _ in $(seq 1 50); do
      python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
      sleep 0.05
    done
    export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
    reset_cache
    "$VCACHE" --start-daemon >/dev/null
  }
  wait_started() {  # $1 path
    local saw=0
    for _ in $(seq 1 100); do
      if [[ -f "$1" ]]; then saw=1; break; fi
      sleep 0.05
    done
    echo "$saw"
  }

  # The worker is busy with the blocker, so the first victim value is queued.
  start_order_s3 "$WORK/refuse-queued-s3"
  blocker_key=11111111111111111111111111111111
  queued_key=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  printf 'bbbb' | "$VCACHE" --test-put "$blocker_key"
  blocker_obj="$S3DIR/${blocker_key:0:2}__${blocker_key:2}.started"
  check "the blocker upload is in flight" "$(wait_started "$blocker_obj")" "1"
  printf 'v1v1' | "$VCACHE" --test-put "$queued_key"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$queued_key"
  check "a drained queued refusal keeps the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  queued_obj="$S3DIR/${queued_key:0:2}__${queued_key:2}"
  check "a refused re-put of a queued value leaves the newer value in s3" \
    "$(cat "$queued_obj" 2>/dev/null)" "V2VALUE-0123456789"
  stop_s3

  # Nothing else is queued, so the victim's own upload is the one in flight.
  start_order_s3 "$WORK/refuse-flight-s3"
  flight_key=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  printf 'v1v1' | "$VCACHE" --test-put "$flight_key"
  flight_obj="$S3DIR/${flight_key:0:2}__${flight_key:2}"
  check "the victim upload is in flight" "$(wait_started "$flight_obj.started")" "1"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$flight_key" &
  flight_put=$!
  flight_marked=0
  for _ in $(seq 1 40); do
    if [[ "$(daemon_stat 'uploads superseded')" == "1" ]]; then flight_marked=1; break; fi
    if ! kill -0 "$flight_put" 2>/dev/null; then break; fi
    sleep 0.05
  done
  check "a refused in-flight re-put is marked superseded" "$flight_marked" "1"
  wait "$flight_put"
  check "a drained in-flight refusal keeps the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  check "a refused re-put of an in-flight value leaves the newer value in s3" \
    "$(cat "$flight_obj" 2>/dev/null)" "V2VALUE-0123456789"

  # V2 is refused while V1 is in flight, then V3 is accepted. V2 must not
  # upload after V3.
  start_order_s3 "$WORK/refuse-overtake-s3"
  overtake_key=cccccccccccccccccccccccccccccccc
  printf 'v1v1' | "$VCACHE" --test-put "$overtake_key"
  overtake_obj="$S3DIR/${overtake_key:0:2}__${overtake_key:2}"
  check "the overtaken upload is in flight" "$(wait_started "$overtake_obj.started")" "1"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$overtake_key" &
  overtake_put=$!
  overtake_marked=0
  for _ in $(seq 1 40); do
    if [[ "$(daemon_stat 'uploads superseded')" == "1" ]]; then overtake_marked=1; break; fi
    if ! kill -0 "$overtake_put" 2>/dev/null; then break; fi
    sleep 0.05
  done
  check "the overtaken refusal is waiting" "$overtake_marked" "1"
  printf 'v3v3' | "$VCACHE" --test-put "$overtake_key"
  wait "$overtake_put"
  overtake_drained=0
  for _ in $(seq 1 120); do
    if [[ "$(daemon_stat 'pending')" == "0" ]]; then overtake_drained=1; break; fi
    sleep 0.05
  done
  check "the overtaken uploads have drained" "$overtake_drained" "1"
  check "an overtaken refusal is not uploaded" "$(daemon_stat 'completed')" "2"
  check "a drained overtake keeps the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  check "a newer accepted store is what s3 keeps" \
    "$(cat "$overtake_obj" 2>/dev/null)" "v3v3"
  stop_s3

  # V1's put fails three times while V2 is refused against that flight. The
  # drop is a skip, and V2's put is the one that lands.
  export MOCK_S3_TRANSIENT_PUT_FAILURES=3
  start_order_s3 "$WORK/refuse-retry-s3"
  retry_key=dddddddddddddddddddddddddddddddd
  printf 'v1v1' | "$VCACHE" --test-put "$retry_key"
  retry_obj="$S3DIR/${retry_key:0:2}__${retry_key:2}"
  check "the superseded retry upload has started" "$(wait_started "$retry_obj.started")" "1"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$retry_key"
  check "a superseded retry keeps the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  check "a superseded retry leaves the newer value in s3" \
    "$(cat "$retry_obj" 2>/dev/null)" "V2VALUE-0123456789"
  stop_s3
  unset MOCK_S3_TRANSIENT_PUT_FAILURES

  # Both stores miss the held cap, so each would upload on its own. The first
  # is the slow body. The second must wait for that flight and land last.
  export MOCK_S3_SLOW_UNDER_BYTES=20
  start_order_s3 "$WORK/refuse-sync-s3"
  sync_key=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
  sync_obj="$S3DIR/${sync_key:0:2}__${sync_key:2}"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$sync_key" &
  sync_put=$!
  check "the first refused upload has started" "$(wait_started "$sync_obj.started")" "1"
  printf 'V3VALUE-0123456789-later' | "$VCACHE" --test-put "$sync_key"
  wait "$sync_put"
  check "ordered synchronous uploads keep the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  check "a later refused upload is what s3 keeps" \
    "$(cat "$sync_obj" 2>/dev/null)" "V3VALUE-0123456789-later"
  stop_s3

  # The refused put is the large body, so the mock answers 403 and records
  # no error. The identity has to count that as failed.
  export MOCK_S3_SLOW_UNDER_BYTES=10
  export MOCK_S3_DENY_PUT_MIN_BYTES=10
  start_order_s3 "$WORK/refuse-deny-s3"
  deny_blocker=11111111111111111111111111111111
  deny_key=ffffffffffffffffffffffffffffffff
  printf 'bbbb' | "$VCACHE" --test-put "$deny_blocker"
  deny_started="$S3DIR/${deny_blocker:0:2}__${deny_blocker:2}.started"
  check "the deny-case blocker upload is in flight" "$(wait_started "$deny_started")" "1"
  printf 'v1v1' | "$VCACHE" --test-put "$deny_key"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$deny_key"
  check "a denied synchronous put keeps the upload identity" "$(upload_identity)" "yes"
  "$VCACHE" --stop-daemon >/dev/null
  stop_s3
  unset MOCK_S3_DENY_PUT_MIN_BYTES

  # The wait is shorter than the slow put, so the refused store finds that
  # flight still running. It has to wait for it, then upload.
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do
    "$VCACHE" --daemon-status >/dev/null 2>&1 || break
    sleep 0.05
  done
  export VCACHE_TEST_REFUSAL_WAIT_MS=200
  export VCACHE_LOG="$WORK/refusal-wait.log"
  rm -f "$WORK/refusal-wait.log"
  export MOCK_S3_SLOW_UNDER_BYTES=10
  start_order_s3 "$WORK/refuse-wait-s3"
  wait_key=abababababababababababababababab
  printf 'v1v1' | "$VCACHE" --test-put "$wait_key"
  wait_obj="$S3DIR/${wait_key:0:2}__${wait_key:2}"
  check "the short-wait upload is in flight" "$(wait_started "$wait_obj.started")" "1"
  printf 'V2VALUE-0123456789' | "$VCACHE" --test-put "$wait_key"
  retries=$(grep -c 'still in flight' "$WORK/refusal-wait.log" || true)
  check "the short wait retried while the flight was up" \
    "$([[ "$retries" -ge 1 ]] && echo yes)" "yes"
  # pending ignores a superseded flight, so stop is what waits for that put
  # to finish writing. Reading before then sees the fast body.
  "$VCACHE" --stop-daemon >/dev/null
  check "a refused put waits out the flight it found" \
    "$(cat "$wait_obj" 2>/dev/null)" "V2VALUE-0123456789"
  stop_s3
  unset VCACHE_TEST_REFUSAL_WAIT_MS VCACHE_LOG
  check_mocks_gone
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VCACHE_S3_BUCKET \
        VCACHE_S3_ENDPOINT VCACHE_S3_PATH_STYLE VCACHE_S3_REGION \
        VCACHE_DAEMON VCACHE_DISK VCACHE_TEST_MAX_HELD_BYTES \
        VCACHE_DAEMON_UPLOAD_THREADS MOCK_S3_LATENCY_MS \
        MOCK_S3_APPLY_AFTER_LATENCY MOCK_S3_SLOW_UNDER_BYTES \
        MOCK_S3_SLOW_UNDER_EXTRA_MS
fi

# --------------------------------------------------------------------------
section "11. Daemon uploads survive eviction"

# A later compile must not evict an entry whose upload is still journalled.
# The mock answers slowly so the journal is still there when the cache trims.
if ! command -v python3 >/dev/null 2>&1; then
  skipped "upload eviction test: python3 not installed"
else
  reset_cache
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/evict-s3"
  stop_s3
  MOCK_S3_LATENCY_MS=300 python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  export AWS_ACCESS_KEY_ID=AKIDEXAMPLE
  export AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
  export VCACHE_S3_BUCKET=testbucket
  export VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
  export VCACHE_S3_PATH_STYLE=1
  export VCACHE_S3_REGION=us-east-1
  export VCACHE_CACHE_SIZE=16K
  export VCACHE_DAEMON=on
  "$VCACHE" --start-daemon >/dev/null
  mkdir -p "$WORK/evict-src"
  for n in 1 2 3 4 5; do
    printf 'int evict_%d(void){return %d;}\n' "$n" "$n" > "$WORK/evict-src/f$n.c"
    ( cd "$WORK/evict-src" && VCACHE_ROOTS="$WORK/evict-src=proj" \
        "$VCACHE" gcc -c "f$n.c" -o "$WORK/evict$n.o" ) >/dev/null
  done
  for _ in $(seq 1 80); do
    if [[ "$(daemon_stat 'pending')" == "0" ]]; then break; fi
    sleep 0.1
  done
  check "eviction does not skip an upload" "$(daemon_stat 'skipped')" "0"
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
  check "the bucket received all five compiles" \
    "$(find "$S3DIR" -type f | wc -l | tr -d ' ')" "5"
  stop_s3
  check_mocks_gone
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY VCACHE_S3_BUCKET \
        VCACHE_S3_ENDPOINT VCACHE_S3_PATH_STYLE VCACHE_S3_REGION \
        VCACHE_CACHE_SIZE VCACHE_DAEMON
fi

# --------------------------------------------------------------------------
unset VCACHE_CXX_MANIFEST

section "10d. Jobserver"

"$VCACHE" --stop-daemon >/dev/null 2>&1 || true
reset_cache
check "jobserver is off by default" \
  "$("$VCACHE" --start-daemon >/dev/null && [[ ! -p "$VCACHE_DIR/daemon/jobserver.fifo" ]] && echo yes)" "yes"
check "--jobserver-env without a pool exits 1" \
  "$(VCACHE_JOBSERVER_ANY_CLIENT=1 "$VCACHE" --jobserver-env >/dev/null 2>&1; echo $?)" "1"
"$VCACHE" --stop-daemon >/dev/null 2>&1 || true
reset_cache

# Older GNU make reads the printed line as an unlimited -j (3.81) or rejects
# it (4.2, 4.3), so --jobserver-env refuses rather than print it for them.
mkdir -p "$WORK/js-make"
printf '#!/bin/sh\necho "GNU Make 4.3"\n' > "$WORK/js-make/make43"
printf '#!/bin/sh\necho "GNU Make 4.4.1"\n' > "$WORK/js-make/make44"
chmod +x "$WORK/js-make/make43" "$WORK/js-make/make44"
js_old=$(MAKE="$WORK/js-make/make43" "$VCACHE" --jobserver-env 2>&1; echo "exit=$?")
check "--jobserver-env refuses GNU make 4.3" \
  "$([[ "$js_old" == *"needs GNU make 4.4"* && "$js_old" == *"exit=1" ]] && echo yes)" "yes"
js_new=$(MAKE="$WORK/js-make/make44" "$VCACHE" --jobserver-env 2>&1; echo "exit=$?")
check "--jobserver-env accepts GNU make 4.4 and then wants a pool" \
  "$([[ "$js_new" == *"no jobserver"* && "$js_new" == *"exit=1" ]] && echo yes)" "yes"

if [[ "$(uname -s)" != Linux ]]; then
  skipped "the fifo jobserver pool is Linux-only"
else
export VCACHE_DAEMON_JOBSERVER=1
export VCACHE_DAEMON_JOBSERVER_JOBS=2
export VCACHE_DAEMON_IDLE_TIMEOUT=60
check "a jobserver daemon starts" \
  "$("$VCACHE" --start-daemon | grep -c 'daemon started')" "1"
JS_FIFO="$VCACHE_DIR/daemon/jobserver.fifo"
check "the jobserver fifo exists" "$([[ -p "$JS_FIFO" ]] && echo yes)" "yes"
check "jobserver tokens total" "$(daemon_stat 'jobserver tokens total')" "2"
check "jobserver tokens free" "$(daemon_stat 'jobserver tokens free')" "2"
check "jobserver tokens withdrawn" "$(daemon_stat 'jobserver tokens withdrawn')" "0"
check "--jobserver-env prints the fifo MAKEFLAGS line" \
  "$(VCACHE_JOBSERVER_ANY_CLIENT=1 "$VCACHE" --jobserver-env)" \
  "MAKEFLAGS=-j --jobserver-auth=fifo:$JS_FIFO"

mkdir -p "$WORK/js"
cat > "$WORK/js/tick.sh" << 'EOF'
#!/bin/sh
file=$1
exec 9>>"$file.lock"
flock 9
cur=0; max=0
if read -r cur max < "$file"; then :; fi
cur=$((cur + 1))
if [ "$cur" -gt "$max" ]; then max=$cur; fi
printf '%s %s\n' "$cur" "$max" > "$file"
flock -u 9
sleep 1
flock 9
cur=0; max=0
read -r cur max < "$file"
cur=$((cur - 1))
printf '%s %s\n' "$cur" "$max" > "$file"
flock -u 9
EOF
chmod +x "$WORK/js/tick.sh"
cat > "$WORK/js/Makefile" << 'EOF'
.PHONY: all t1 t2 t3 t4 t5 t6
all: t1 t2 t3 t4 t5 t6
t1 t2 t3 t4 t5 t6:
	sh tick.sh count
EOF
cat > "$WORK/js/build.ninja" << 'EOF'
rule tick
  command = sh tick.sh count
build t1: tick
build t2: tick
build t3: tick
build t4: tick
build t5: tick
build t6: tick
build all: phony t1 t2 t3 t4 t5 t6
default all
EOF

js_max() { awk '{ print $2 }' "$WORK/js/count"; }
# The printed line contains a space. An unquoted $(...) splits it, and env
# then keeps only MAKEFLAGS=-j. Quoting passes the whole assignment.
js_flags=$(VCACHE_JOBSERVER_ANY_CLIENT=1 "$VCACHE" --jobserver-env)
if make_reads_fifo_jobserver; then
  printf '0 0\n' > "$WORK/js/count"
  mk_out=$(with_deadline 20 bash -c 'cd "$1" && env "$2" make >/dev/null' _ "$WORK/js" "$js_flags")
  check "make under the jobserver finishes" "$([[ "$mk_out" != *timeout* ]] && echo yes)" "yes"
  check "make under the jobserver never exceeds 2" "$(js_max)" "2"
else
  skipped "GNU make >= 4.4 not installed"
fi

# PATH ninja on this machine is a wrapper that appends -j, which makes ninja
# ignore the fifo. The real client is /usr/bin/ninja.
ninja_bin=/usr/bin/ninja
if [[ -x "$ninja_bin" ]] && \
   [[ "$(printf '%s\n' 1.13 "$("$ninja_bin" --version)" | sort -V | head -1)" == "1.13" ]]; then
  printf '0 0\n' > "$WORK/js/count"
  nj_out=$(with_deadline 20 bash -c 'cd "$1" && env "$2" "$3" >/dev/null' _ \
    "$WORK/js" "$js_flags" "$ninja_bin")
  check "ninja under the jobserver finishes" "$([[ "$nj_out" != *timeout* ]] && echo yes)" "yes"
  check "ninja under the jobserver never exceeds 2" "$(js_max)" "2"
else
  skipped "ninja >= 1.13 not installed"
fi

printf '0 0\n' > "$WORK/js/count"
( cd "$WORK/js" && env -u MAKEFLAGS make -j6 ) >/dev/null
check "make -j6 without the jobserver runs 6 wide" "$(js_max)" "6"

"$VCACHE" --stop-daemon >/dev/null
check "stopping the daemon removes the fifo" "$([[ ! -p "$JS_FIFO" ]] && echo yes)" "yes"

# A token held past one idle timeout must not retire the daemon. The second
# timeout is what retires a pool whose client has gone away with a token.
reset_cache
VCACHE_DAEMON_IDLE_TIMEOUT=3 "$VCACHE" --start-daemon >/dev/null
JS_READY=$(date +%s)
JS_FIFO="$VCACHE_DIR/daemon/jobserver.fifo"
JS_PID=$(daemon_pid)
(
  exec 3<>"$JS_FIFO"
  IFS= read -r -n 1 -u 3
  sleep 8
  printf '+' >&3
) &
JS_HOLDER=$!
held=0
for _ in $(seq 1 30); do
  if [[ "$(daemon_stat 'jobserver tokens free')" == "1" ]]; then held=1; break; fi
  sleep 0.1
done
check "a client holds one jobserver token" "$held" "1"
while (( $(date +%s) < JS_READY + 4 )); do sleep 0.2; done
check "the daemon stays up while a token is out past one idle timeout" \
  "$(kill -0 "$JS_PID" 2>/dev/null && echo yes)" "yes"
"$VCACHE" --stop-daemon >/dev/null 2>&1 || true
kill "$JS_HOLDER" 2>/dev/null || true
wait "$JS_HOLDER" 2>/dev/null || true

reset_cache
"$VCACHE" --start-daemon >/dev/null
JS_FIFO="$VCACHE_DIR/daemon/jobserver.fifo"
rm -f "$JS_FIFO"
check "--jobserver-env exits 1 when the fifo is missing" \
  "$(VCACHE_JOBSERVER_ANY_CLIENT=1 "$VCACHE" --jobserver-env >/dev/null 2>&1; echo $?)" "1"
"$VCACHE" --stop-daemon >/dev/null 2>&1 || true
unset VCACHE_DAEMON_JOBSERVER VCACHE_DAEMON_JOBSERVER_JOBS VCACHE_DAEMON_IDLE_TIMEOUT
fi

# --------------------------------------------------------------------------
section "12. runtime dependencies stay minimal"

# vcache runs once per compilation, so every DT_NEEDED entry is mapped and
# relocated on every invocation. libcurl alone drags in ~30 shared objects.
needed="$(linked_libraries "$VCACHE")"
if grep -q "libcurl" <<<"$needed"; then
  bad "libcurl is not a link-time dependency"
else
  ok "libcurl is not a link-time dependency"
fi
if grep -qE "libcrypto|libssl" <<<"$needed"; then
  bad "OpenSSL is not a link-time dependency"
else
  ok "OpenSSL is not a link-time dependency"
fi
# Counted through the same helper so the number means something on macOS too,
# where there is no ldd and this silently reported an empty closure.
lib_count="$(linked_libraries "$VCACHE" | wc -l | tr -d ' ')"
if [[ "$lib_count" -ge 1 && "$lib_count" -le 6 ]]; then
  ok "link-time closure is small ($lib_count entries)"
else
  bad "link-time closure is small (got $lib_count entries)"
fi

# The dlopen must actually be conditional, not merely deferred to startup.
if command -v ldd >/dev/null 2>&1; then
  echo 'int probe(){return 1;}' > "$WORK/probe.cc"
  reset_cache
  disk_only="$(LD_DEBUG=libs "$VCACHE" g++ -c "$WORK/probe.cc" -o "$WORK/probe.o" 2>&1 \
                 | grep -ci libcurl || true)"
  check "disk-only compile never loads libcurl" "$disk_only" "0"

  # Point at a dead port: the load must still happen, then fail as a miss.
  reset_cache
  with_s3="$(AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=y \
             VCACHE_S3_BUCKET=b VCACHE_S3_PATH_STYLE=1 \
             VCACHE_S3_ENDPOINT=http://127.0.0.1:1 \
             LD_DEBUG=libs "$VCACHE" g++ -c "$WORK/probe.cc" -o "$WORK/probe2.o" 2>&1 \
               | grep -ci libcurl || true)"
  if [[ "$with_s3" -gt 0 ]]; then
    ok "configuring s3 does load libcurl on demand"
  else
    bad "configuring s3 does load libcurl on demand"
  fi
  check "unreachable s3 endpoint still compiles" "$([[ -s "$WORK/probe2.o" ]] && echo yes)" "yes"
fi

# --------------------------------------------------------------------------
section "13. -march=native resolves to a concrete target"

if ! g++ -march=native -E -dM -x c++ /dev/null >/dev/null 2>&1; then
  printf '  (skipped: this compiler does not accept -march=native)\n'
else
  make_project "$WORK/native-a"
  make_project "$WORK/native-b"
  reset_cache

  ( cd "$WORK/native-a" && VCACHE_ROOTS="$WORK/native-a=proj" \
      "$VCACHE" g++ -g -O2 -march=native -mtune=native -c -I include src/lib.cc \
      -o "$WORK/na.o" ) 2>/dev/null
  check "native compile is cached, not skipped" "$(misses)" "1"
  check "native compile is not counted uncacheable" "$(uncacheable)" "0"

  ( cd "$WORK/native-b" && VCACHE_ROOTS="$WORK/native-b=proj" \
      "$VCACHE" g++ -g -O2 -march=native -mtune=native -c -I include src/lib.cc \
      -o "$WORK/nb.o" ) 2>/dev/null
  check "a second checkout hits with -march=native" "$(hits)" "1"

  if cmp -s "$WORK/na.o" "$WORK/nb.o"; then
    ok "native objects from both checkouts are byte-identical"
  else
    bad "native objects from both checkouts are byte-identical"
  fi

  # Dropping the flag must land on a different key: the resolved target is part
  # of what was hashed, so this is a miss rather than a (wrong) hit.
  ( cd "$WORK/native-a" && VCACHE_ROOTS="$WORK/native-a=proj" \
      "$VCACHE" g++ -g -O2 -c -I include src/lib.cc -o "$WORK/nc.o" ) 2>/dev/null
  check "the same source without -march=native is a separate entry" "$(misses)" "2"

  # The escape hatch for a cache directory shared between unlike machines.
  reset_cache
  ( cd "$WORK/native-a" && VCACHE_NATIVE_TARGET=uncacheable \
      VCACHE_ROOTS="$WORK/native-a=proj" \
      "$VCACHE" g++ -g -O2 -march=native -c -I include src/lib.cc \
      -o "$WORK/nd.o" ) 2>/dev/null
  check "VCACHE_NATIVE_TARGET=uncacheable declines to cache" "$(uncacheable)" "1"
  check "and still produces an object" "$([[ -s "$WORK/nd.o" ]] && echo yes)" "yes"
fi

# --------------------------------------------------------------------------
section "14. dependency scans (-M/-MM) are cached against a manifest"

# A tree whose header graph has some depth, so the scan has something to find.
for tree in dep-a dep-b; do
  mkdir -p "$WORK/$tree/src" "$WORK/$tree/inc"
  cat > "$WORK/$tree/inc/base.h" <<'EOF'
#pragma once
enum { kBase = 1 };
EOF
  cat > "$WORK/$tree/inc/mid.h" <<'EOF'
#pragma once
#include "base.h"
int mid(void);
EOF
  cat > "$WORK/$tree/src/top.c" <<'EOF'
#include "mid.h"
int mid(void) { return kBase; }
EOF
done
reset_cache

scan_a() { ( cd "$WORK/dep-a" && VCACHE_ROOTS="$WORK/dep-a=proj" \
  "$VCACHE" gcc -M -MP -I inc "$@" src/top.c -o "$WORK/a.d" ) 2>/dev/null; }

scan_a
check "first dependency scan is a miss" "$(misses)" "1"
check "and it is not counted uncacheable" "$(uncacheable)" "0"
if grep -q 'base\.h' "$WORK/a.d" && grep -q 'mid\.h' "$WORK/a.d"; then
  ok "the scan output names the whole include graph"
else
  bad "the scan output names the whole include graph"
fi
cp "$WORK/a.d" "$WORK/a-first.d"

scan_a
check "repeating the scan hits" "$(hits)" "1"
if cmp -s "$WORK/a.d" "$WORK/a-first.d"; then
  ok "the replayed output is byte-identical to the scanned one"
else
  bad "the replayed output is byte-identical to the scanned one"
fi

# The manifest is the whole guarantee: touching a header two levels down has to
# invalidate the entry even though the command line and the source are unchanged.
echo 'enum { kExtra = 2 };' >> "$WORK/dep-a/inc/base.h"
scan_a
check "editing an indirect header invalidates the entry" "$(misses)" "2"

# Restoring it exactly must hit again -- the manifest compares content, not mtime.
sed_inplace '$ d' "$WORK/dep-a/inc/base.h"
touch "$WORK/dep-a/inc/base.h"
scan_a
check "restoring the header hits again despite a new mtime" "$(hits)" "2"

# A deleted header cannot be verified, so it must not serve.
mv "$WORK/dep-a/inc/base.h" "$WORK/base.h.bak"
scan_a >/dev/null 2>&1
mv "$WORK/base.h.bak" "$WORK/dep-a/inc/base.h"
check "a missing header does not serve a hit" "$(hits)" "2"

# Changing the include path is a different question, so a different entry.
reset_cache
scan_a
mkdir -p "$WORK/dep-a/other"
scan_a -I other
check "a changed -I is a separate entry" "$(misses)" "2"

# The cross-directory claim applies here too: the manifest holds canonical
# paths, so a second checkout verifies its own copies of the same files.
reset_cache
scan_a
( cd "$WORK/dep-b" && VCACHE_ROOTS="$WORK/dep-b=proj" \
    "$VCACHE" gcc -M -MP -I inc src/top.c -o "$WORK/b.d" ) 2>/dev/null
check "a second checkout hits the same entry" "$(hits)" "1"
if [[ -s "$WORK/b.d" ]] && cmp -s "$WORK/a.d" "$WORK/b.d" &&
   ! grep -q "dep-a" "$WORK/b.d"; then
  ok "and gets an answer with no trace of the other checkout"
else
  bad "and gets an answer with no trace of the other checkout"
fi

# The same, with the source named absolutely, so the paths that come back are
# absolute and have to be localised rather than merely left alone.
reset_cache
( cd "$WORK" && VCACHE_ROOTS="$WORK/dep-a=proj" \
    "$VCACHE" gcc -M -I "$WORK/dep-a/inc" "$WORK/dep-a/src/top.c" \
    -o "$WORK/abs-a.d" ) 2>/dev/null
( cd "$WORK" && VCACHE_ROOTS="$WORK/dep-b=proj" \
    "$VCACHE" gcc -M -I "$WORK/dep-b/inc" "$WORK/dep-b/src/top.c" \
    -o "$WORK/abs-b.d" ) 2>/dev/null
check "absolute paths hit across checkouts too" "$(hits)" "1"
if grep -q "dep-b/inc/base.h" "$WORK/abs-b.d" && ! grep -q "dep-a" "$WORK/abs-b.d"; then
  ok "and the replayed paths point at this checkout"
else
  bad "and the replayed paths point at this checkout"
fi

# With no -o the answer goes to stdout, on the hit path as well as the miss.
reset_cache
( cd "$WORK/dep-a" && VCACHE_ROOTS="$WORK/dep-a=proj" \
    "$VCACHE" gcc -M -I inc src/top.c > "$WORK/stdout1.d" ) 2>/dev/null
( cd "$WORK/dep-a" && VCACHE_ROOTS="$WORK/dep-a=proj" \
    "$VCACHE" gcc -M -I inc src/top.c > "$WORK/stdout2.d" ) 2>/dev/null
check "a scan to stdout hits on the second run" "$(hits)" "1"
if [[ -s "$WORK/stdout1.d" ]] && cmp -s "$WORK/stdout1.d" "$WORK/stdout2.d"; then
  ok "and replays byte-identically to stdout"
else
  bad "and replays byte-identically to stdout"
fi

# The escape hatch.
reset_cache
( cd "$WORK/dep-a" && VCACHE_DEP_SCAN=uncacheable VCACHE_ROOTS="$WORK/dep-a=proj" \
    "$VCACHE" gcc -M -I inc src/top.c -o "$WORK/off.d" ) 2>/dev/null
check "VCACHE_DEP_SCAN=uncacheable declines to cache" "$(uncacheable)" "1"
check "and still writes the dependency file" "$([[ -s "$WORK/off.d" ]] && echo yes)" "yes"

# A failing scan must propagate the compiler's exit code, not a cached success.
( cd "$WORK/dep-a" && VCACHE_ROOTS="$WORK/dep-a=proj" \
    "$VCACHE" gcc -M -I inc src/missing.c -o "$WORK/bad.d" ) 2>/dev/null
check "a scan of a missing source fails" "$?" "1"

# The source's path is part of the question, not only its content. Identical
# sources reached by different canonical paths must not share a state: the
# recorded headers still name the first directory and still verify, so the
# second would be served the first one's dependency list.
mkdir -p "$WORK/depsrc/a" "$WORK/depsrc/b" "$WORK/depsrc/c" "$WORK/depsrc/d"
for tree in a b c d; do
  printf '#include "x.h"\nint v = V;\n' > "$WORK/depsrc/$tree/main.c"
done
printf '#define V 1\n' > "$WORK/depsrc/a/x.h"
printf '#define V 2\n/* different size */\n' > "$WORK/depsrc/b/x.h"
cp "$WORK/depsrc/a/x.h" "$WORK/depsrc/c/x.h"
cp "$WORK/depsrc/a/x.h" "$WORK/depsrc/d/x.h"

# One word per line, so vcache's unwrapped rendering compares equal to gcc's.
dep_words() { tr -d '\\' < "$1" | tr -s ' \t\n' '\n' | sed '/^$/d'; }

# Runs the compiler itself in the same place, and checks vcache's answer
# against it word for word.
#   check_depsrc_answer LABEL DIR OUTFILE args...
check_depsrc_answer() {
  local label=$1 dir=$2 out=$3; shift 3
  ( cd "$dir" && gcc "$@" ) > "$WORK/depsrc-expected.d" 2>/dev/null
  if [[ -s "$out" ]] &&
     [[ "$(dep_words "$out")" == "$(dep_words "$WORK/depsrc-expected.d")" ]]; then
    ok "$label"
  else
    bad "$label (got: $(tr '\n' ' ' < "$out"))"
  fi
}

for mode in "-MM" "-M -MP"; do
  read -ra mflags <<< "$mode"

  reset_cache
  ( cd "$WORK/depsrc" && "$VCACHE" gcc "${mflags[@]}" a/main.c ) > "$WORK/ps-a.d" 2>/dev/null
  ( cd "$WORK/depsrc" && "$VCACHE" gcc "${mflags[@]}" b/main.c ) > "$WORK/ps-b.d" 2>/dev/null
  check "$mode: from a parent directory, b/main.c misses after a/main.c" "$(misses)" "2"
  check_depsrc_answer "$mode: and gets b's own dependency list" \
    "$WORK/depsrc" "$WORK/ps-b.d" "${mflags[@]}" b/main.c
  ( cd "$WORK/depsrc" && "$VCACHE" gcc "${mflags[@]}" b/main.c ) > "$WORK/ps-b2.d" 2>/dev/null
  check "$mode: repeating b hits its own state" "$(hits)" "1"
  check_depsrc_answer "$mode: and replays b's dependency list" \
    "$WORK/depsrc" "$WORK/ps-b2.d" "${mflags[@]}" b/main.c
  printf '#define V 3\n' > "$WORK/depsrc/b/x.h"
  ( cd "$WORK/depsrc" && "$VCACHE" gcc "${mflags[@]}" b/main.c ) > "$WORK/ps-b3.d" 2>/dev/null
  check "$mode: editing b/x.h invalidates b's state" "$(misses)" "3"
  printf '#define V 2\n/* different size */\n' > "$WORK/depsrc/b/x.h"

  reset_cache
  ( cd "$WORK/depsrc/a" && VCACHE_ROOTS="$WORK/depsrc=proj" \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/a/main.c" ) > "$WORK/or-a.d" 2>/dev/null
  ( cd "$WORK/depsrc/b" && VCACHE_ROOTS="$WORK/depsrc=proj" \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/b/main.c" ) > "$WORK/or-b.d" 2>/dev/null
  check "$mode: one root over both, b misses after a" "$(misses)" "2"
  check_depsrc_answer "$mode: and gets b's own dependency list" \
    "$WORK/depsrc/b" "$WORK/or-b.d" "${mflags[@]}" "$WORK/depsrc/b/main.c"

  reset_cache
  ( cd "$WORK/depsrc/a" && VCACHE_MAP_CWD=0 \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/a/main.c" ) > "$WORK/nr-a.d" 2>/dev/null
  ( cd "$WORK/depsrc/b" && VCACHE_MAP_CWD=0 \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/b/main.c" ) > "$WORK/nr-b.d" 2>/dev/null
  check "$mode: with no roots at all, b misses after a" "$(misses)" "2"
  check_depsrc_answer "$mode: and gets b's own dependency list" \
    "$WORK/depsrc/b" "$WORK/nr-b.d" "${mflags[@]}" "$WORK/depsrc/b/main.c"

  # The sharing that is intended: one relative path under the mapped cwd, and
  # per-checkout roots naming both copies by one canonical path.
  reset_cache
  ( cd "$WORK/depsrc/c" && "$VCACHE" gcc "${mflags[@]}" main.c ) > "$WORK/rel-c.d" 2>/dev/null
  ( cd "$WORK/depsrc/d" && "$VCACHE" gcc "${mflags[@]}" main.c ) > "$WORK/rel-d.d" 2>/dev/null
  check "$mode: the same relative path in a copied tree still hits" "$(hits)" "1"
  check_depsrc_answer "$mode: and replays the local dependency list" \
    "$WORK/depsrc/d" "$WORK/rel-d.d" "${mflags[@]}" main.c

  reset_cache
  ( cd "$WORK/depsrc/c" && VCACHE_ROOTS="$WORK/depsrc/c=proj" \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/c/main.c" ) > "$WORK/pc-c.d" 2>/dev/null
  ( cd "$WORK/depsrc/d" && VCACHE_ROOTS="$WORK/depsrc/d=proj" \
      "$VCACHE" gcc "${mflags[@]}" "$WORK/depsrc/d/main.c" ) > "$WORK/pc-d.d" 2>/dev/null
  check "$mode: per-checkout roots still hit" "$(hits)" "1"
  check_depsrc_answer "$mode: and the restored paths name this checkout" \
    "$WORK/depsrc/d" "$WORK/pc-d.d" "${mflags[@]}" "$WORK/depsrc/d/main.c"
done

# --------------------------------------------------------------------------
section "14a. joined include paths share dependency scans"
(
  FAIL=0
  export VCACHE_DAEMON=off VCACHE_DEP_SCAN=manifest
  reset_cache
  for tree in a b; do
    root="$WORK/joined-$tree"
    mkdir -p "$root/inc"
    printf '#define VALUE 42\n' > "$root/inc/value.h"
    printf '#include <value.h>\nint value = VALUE;\n' > "$root/main.c"
    ( cd "$root" && VCACHE_ROOTS="$root=proj" VCACHE_LOG="$root/scan.log" \
        "$VCACHE" gcc -M "-I$root/inc" main.c -MF deps.d )
  done
  check "joined absolute include path hits the other checkout's scan" \
    "$(grep -c 'dep scan hit' "$WORK/joined-b/scan.log")" "1"
  check "joined include scan localizes the header path" \
    "$(grep -c "$WORK/joined-b/inc/value.h" "$WORK/joined-b/deps.d")" "1"
  [[ "$FAIL" == 0 ]]
) && ok "joined dependency-scan paths" || bad "joined dependency-scan paths"

# --------------------------------------------------------------------------
section "14b. Concurrent dep-scan stores keep both states"

# Same source, different headers, one canonical root. The paused store must
# keep the state the other checkout wrote while it waited.
reset_cache
ds_tree() {  # $1 dir, $2 header value
  mkdir -p "$1"
  printf '#include "x.h"\nint v = V;\n' > "$1/main.c"
  printf '#define V %s\n' "$2" > "$1/x.h"
}
ds_tree "$WORK/ds-a" 1
ds_tree "$WORK/ds-b" 2
ds_tree "$WORK/ds-c" 3
ds_scan() {  # $1 dir, $2 log (may be empty)
  if [[ -n "${2:-}" ]]; then
    ( cd "$1" && VCACHE_ROOTS="$1=proj" VCACHE_LOG="$2" \
        "$VCACHE" gcc -M -MP main.c -o "$1/out.d" ) >/dev/null
  else
    ( cd "$1" && VCACHE_ROOTS="$1=proj" \
        "$VCACHE" gcc -M -MP main.c -o "$1/out.d" ) >/dev/null
  fi
}
ds_scan "$WORK/ds-a" ""
check "the first dep-scan version misses" "$(misses)" "1"
fifo="$WORK/depscan-pause.fifo"
mkfifo "$fifo"
dblog="$WORK/ds-b-pause.log"
rm -f "$dblog"
( cd "$WORK/ds-b" && VCACHE_ROOTS="$WORK/ds-b=proj" VCACHE_LOG="$dblog" \
    VCACHE_TEST_PAUSE_BEFORE_MANIFEST_PUT="$fifo" \
    "$VCACHE" gcc -M -MP main.c -o "$WORK/ds-b/out.d" ) >/dev/null &
dbpid=$!
dwaiting=0
for _ in $(seq 1 200); do
  if grep -q 'manifest: waiting before put' "$dblog" 2>/dev/null; then dwaiting=1; break; fi
  if ! kill -0 "$dbpid" 2>/dev/null; then break; fi
  sleep 0.05
done
check "the second dep-scan store waits" "$dwaiting" "1"
if [[ "$dwaiting" == 1 ]]; then
  ds_scan "$WORK/ds-c" ""
fi
release_pause_fifo "$fifo" "$dbpid" "$dwaiting"
for _ in $(seq 1 200); do
  if ! kill -0 "$dbpid" 2>/dev/null; then break; fi
  sleep 0.05
done
wait "$dbpid" || true
dblog2="$WORK/ds-b-hit.log"
rm -f "$dblog2"
ds_scan "$WORK/ds-b" "$dblog2"
check "header 2 hits through the dep-scan manifest" \
  "$(grep -c 'dep scan hit' "$dblog2" || true)" "1"
check "header 2 does not re-run the scan" "$(grep -c 'dep scan:' "$dblog2" || true)" "0"
dblog3="$WORK/ds-c-hit.log"
rm -f "$dblog3"
ds_scan "$WORK/ds-c" "$dblog3"
check "header 3 hits through the dep-scan manifest" \
  "$(grep -c 'dep scan hit' "$dblog3" || true)" "1"
check "header 3 does not re-run the scan" "$(grep -c 'dep scan:' "$dblog3" || true)" "0"

# --------------------------------------------------------------------------
section "14c. A stale manifest on disk does not hide the copy in S3"

# CI runners start from a disk cache baked from an older tree, next to the
# shared S3 layer. Once a header those manifests list changes, every state in
# the baked copy is stale, while S3 holds the state each build records. A
# lookup that stopped at the first copy missed on every run.
if command -v python3 >/dev/null 2>&1; then
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/s3-shadow"
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  saved_vcache_dir="$VCACHE_DIR"
  ds_tree "$WORK/shadow" 1
  shadow_run() {  # $1 cache dir, $2 log, then the compiler arguments
    local dir=$1 log=$2
    shift 2
    ( cd "$WORK/shadow" && VCACHE_DIR="$dir" VCACHE_ROOTS="$WORK/shadow=proj" \
        VCACHE_DAEMON="${SHADOW_DAEMON:-off}" VCACHE_DAEMON_IDLE_TIMEOUT=60 \
        VCACHE_LOG="$log" "$VCACHE" "$@" ) >/dev/null 2>&1
  }
  with_s3() {
    AWS_ACCESS_KEY_ID=AKIDEXAMPLE \
    AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY \
    VCACHE_S3_BUCKET=testbucket VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT" \
    VCACHE_S3_PATH_STYLE=1 VCACHE_S3_REGION=us-east-1 "$@"
  }
  shadow_stat() { VCACHE_DIR="$1" "$VCACHE" --show-stats | grep -F "$2" | awk '{print $NF}'; }

  for mode in dep-scan cxx-manifest; do
    if [[ "$mode" == dep-scan ]]; then
      cmd=(gcc -M -MP main.c -o "$WORK/shadow/out.d")
    else
      cmd=(gcc -c main.c -o "$WORK/shadow/main.o")
    fi
    rm -rf "$WORK/shadow-baked" "$WORK/shadow-r"* "$S3DIR"/*
    printf '#define V 1\n' > "$WORK/shadow/x.h"

    # The bake: disk only, with the header as it was.
    VCACHE_CXX_MANIFEST=1 shadow_run "$WORK/shadow-baked" "$WORK/shadow-bake.log" "${cmd[@]}"

    # The header changes; a runner with a fresh disk records the new state in S3.
    printf '#define V 2\n' > "$WORK/shadow/x.h"
    VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r1" "$WORK/shadow-r1.log" "${cmd[@]}"

    # A runner starting from the baked disk must find that state in S3.
    cp -R "$WORK/shadow-baked" "$WORK/shadow-r2"
    VCACHE_DIR="$WORK/shadow-r2" "$VCACHE" --zero-stats >/dev/null  # the copy brings the bake's counts
    log="$WORK/shadow-$mode-r2.log"
    rm -f "$log"
    VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r2" "$log" "${cmd[@]}"
    check "$mode: the stale disk copy sends the lookup on to S3" \
      "$(grep -c 'no state on disk holds; trying the copy on s3' "$log")" "1"
    check "$mode: and the state recorded there is a hit" \
      "$(shadow_stat "$WORK/shadow-r2" 'cache miss')" "0"
    if [[ "$mode" == cxx-manifest ]]; then
      check "$mode: answered by the manifest, without preprocessing" \
        "$(grep -c '^.* preprocess: ' "$log")" "0"
    fi

    # The merged manifest was promoted: the next lookup stops at the disk.
    log="$WORK/shadow-$mode-r2b.log"
    rm -f "$log"
    VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r2" "$log" "${cmd[@]}"
    check "$mode: the promoted disk copy answers the next lookup" \
      "$(grep -c 'trying the copy on s3' "$log")" "0"
    check "$mode: and serves it" "$(shadow_stat "$WORK/shadow-r2" 'cache miss')" "0"

    # A real miss from a baked disk must not drop the states S3 holds: the
    # store merges every copy the lookup saw.
    printf '#define V 3\n' > "$WORK/shadow/x.h"
    cp -R "$WORK/shadow-baked" "$WORK/shadow-r3"
    VCACHE_DIR="$WORK/shadow-r3" "$VCACHE" --zero-stats >/dev/null  # the copy brings the bake's counts
    VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r3" "$WORK/shadow-r3.log" "${cmd[@]}"
    printf '#define V 2\n' > "$WORK/shadow/x.h"
    cp -R "$WORK/shadow-baked" "$WORK/shadow-r4"
    VCACHE_DIR="$WORK/shadow-r4" "$VCACHE" --zero-stats >/dev/null  # the copy brings the bake's counts
    VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r4" "$WORK/shadow-r4.log" "${cmd[@]}"
    check "$mode: a miss in between kept the other state in S3" \
      "$(shadow_stat "$WORK/shadow-r4" 'cache miss')" "0"
  done

  # A comment edit preprocesses to the same text, so the disk's stale state and
  # the state S3 holds name one result key. They differ in what they recorded,
  # and the lookup must still try the one from S3.
  cmd=(gcc -c main.c -o "$WORK/shadow/main.o")
  rm -rf "$WORK/shadow-baked" "$WORK/shadow-r"* "$S3DIR"/*
  printf '#define V 1\n/* baked */\n' > "$WORK/shadow/x.h"
  VCACHE_CXX_MANIFEST=1 shadow_run "$WORK/shadow-baked" "$WORK/shadow-bake.log" "${cmd[@]}"
  printf '#define V 1\n' > "$WORK/shadow/x.h"
  VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r1" "$WORK/shadow-r1.log" "${cmd[@]}"
  cp -R "$WORK/shadow-baked" "$WORK/shadow-r2"
  VCACHE_DIR="$WORK/shadow-r2" "$VCACHE" --zero-stats >/dev/null  # the copy brings the bake's counts
  log="$WORK/shadow-comment-r2.log"
  rm -f "$log"
  VCACHE_CXX_MANIFEST=1 with_s3 shadow_run "$WORK/shadow-r2" "$log" "${cmd[@]}"
  check "comment edit: the stale disk copy sends the lookup on to S3" \
    "$(grep -c 'no state on disk holds; trying the copy on s3' "$log")" "1"
  check "comment edit: S3's state, with the same key, answers without preprocessing" \
    "$(grep -c '^.* preprocess: ' "$log")" "0"

  # The same through a daemon: the continuation is its kGetAfter, and the
  # daemon must not replace its disk copy with S3's while answering it, or
  # the states only the disk has are lost.
  cmd=(gcc -M -MP main.c -o "$WORK/shadow/out.d")
  rm -rf "$WORK/shadow-baked" "$WORK/shadow-r"* "$S3DIR"/*
  printf '#define V 1\n' > "$WORK/shadow/x.h"
  shadow_run "$WORK/shadow-baked" "$WORK/shadow-bake.log" "${cmd[@]}"
  printf '#define V 2\n' > "$WORK/shadow/x.h"
  with_s3 shadow_run "$WORK/shadow-r1" "$WORK/shadow-r1.log" "${cmd[@]}"
  cp -R "$WORK/shadow-baked" "$WORK/shadow-r2"
  VCACHE_DIR="$WORK/shadow-r2" "$VCACHE" --zero-stats >/dev/null
  log="$WORK/shadow-daemon-r2.log"
  rm -f "$log"
  SHADOW_DAEMON=auto with_s3 shadow_run "$WORK/shadow-r2" "$log" "${cmd[@]}"
  check "daemon: the lookup went through the daemon" \
    "$(grep -c 'started daemon' "$log")" "1"
  check "daemon: its stale disk copy sends the lookup on to S3" \
    "$(grep -c 'no state on disk holds; trying the copy on s3' "$log")" "1"
  check "daemon: and the state recorded there is a hit" \
    "$(shadow_stat "$WORK/shadow-r2" 'cache miss')" "0"
  ( cd "$WORK/shadow" && VCACHE_DIR="$WORK/shadow-r2" VCACHE_ROOTS="$WORK/shadow=proj" \
      with_s3 "$VCACHE" --stop-daemon ) >/dev/null 2>&1
  # The disk still holds the baked state: header 1 hits from disk alone.
  printf '#define V 1\n' > "$WORK/shadow/x.h"
  VCACHE_DIR="$WORK/shadow-r2" "$VCACHE" --zero-stats >/dev/null
  shadow_run "$WORK/shadow-r2" "$WORK/shadow-daemon-r2c.log" "${cmd[@]}"
  check "daemon: the answer did not replace the disk copy" \
    "$(shadow_stat "$WORK/shadow-r2" 'cache miss')" "0"

  export VCACHE_DIR="$saved_vcache_dir"
  stop_s3
fi

# --------------------------------------------------------------------------
section "15. flags that write a second output file are declined"

# The dangerous shape: the object comes back correct from the cache and the
# companion file silently never appears, so the failure surfaces later and
# somewhere else. Driven with gcc because it is always present; the parser
# tests cover the clang-only spellings.

reset_cache
mkdir -p "$WORK/side"
printf 'int f(void){return 1;}\n' > "$WORK/side/s.c"

( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc --coverage -c s.c -o cov.o ) 2>/dev/null
check "--coverage is not cached" "$(uncacheable)" "1"
check "and the .gcno is produced" "$([[ -f "$WORK/side/cov.gcno" ]] && echo yes)" "yes"

# The real regression guard: compile again, and the .gcno must come back even
# though an entry for this source now exists. A cached object with no .gcno is
# exactly the silent breakage this section exists to prevent.
rm -f "$WORK/side/cov.gcno"
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc --coverage -c s.c -o cov.o ) 2>/dev/null
check "a second --coverage compile still produces the .gcno" \
  "$([[ -f "$WORK/side/cov.gcno" ]] && echo yes)" "yes"
check "and is still counted uncacheable" "$(uncacheable)" "2"

reset_cache
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc -fstack-usage -c s.c -o su.o ) 2>/dev/null
check "-fstack-usage is not cached" "$(uncacheable)" "1"
check "and the .su is produced" "$([[ -f "$WORK/side/su.su" ]] && echo yes)" "yes"

# -fopt-info writes its report to a file only when spelled with an `=`; without
# one it goes to stderr, which vcache captures and replays, so that form stays
# cacheable and only the file-writing spelling is declined.
reset_cache
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc -O2 -fopt-info-optimized=oi.txt -c s.c -o oi.o ) 2>/dev/null
check "-fopt-info-optimized=FILE is not cached" "$(uncacheable)" "1"
if compiler_supports -O2 -fopt-info-optimized=/dev/null; then
  check "and the report is produced" "$([[ -f "$WORK/side/oi.txt" ]] && echo yes)" "yes"
else
  skipped "-fopt-info is a gcc option; this compiler has none"
fi

reset_cache
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc -O2 -fopt-info-optimized -c s.c -o oi2.o ) 2>/dev/null
check "-fopt-info without a file is still cached" "$(uncacheable)" "0"

reset_cache
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc -aux-info aux.txt -c s.c -o ai.o ) 2>/dev/null
check "-aux-info is not cached" "$(uncacheable)" "1"
if compiler_supports -aux-info /dev/null; then
  check "and the listing is produced" "$([[ -f "$WORK/side/aux.txt" ]] && echo yes)" "yes"
else
  skipped "-aux-info is a gcc option; this compiler has none"
fi

# Without such a flag the same source caches normally, so the check above is
# about the flag and not about this file being unusual.
reset_cache
( cd "$WORK/side" && VCACHE_ROOTS="$WORK/side=proj" \
    "$VCACHE" gcc -c s.c -o plain.o ) 2>/dev/null
check "the same source without those flags is cached" "$(misses)" "1"
check "and is not counted uncacheable" "$(uncacheable)" "0"

# --------------------------------------------------------------------------
section "15b. linker-only flags do not fork the key"

# Under -c the driver never hands these to the compiler proper, and gcc ignores
# them without a word -- even under -Werror. Keying them costs hits for nothing,
# and worst of all across machines: a -L or -Wl,-rpath holding a local path is
# exactly the sort of difference the S3 layer exists to see through, and unlike
# -I these are not canonicalised by any root mapping.

reset_cache
mkdir -p "$WORK/link"
printf 'extern int ext(int);\nint fn(int x){ return ext(x) + 7; }\n' > "$WORK/link/l.c"

( cd "$WORK/link" && VCACHE_ROOTS="$WORK/link=proj" \
    "$VCACHE" gcc -O2 -L/usr/lib -lm -c l.c -o "$WORK/l1.o" ) 2>/dev/null
check "a compile with linker flags is a miss" "$(misses)" "1"
( cd "$WORK/link" && VCACHE_ROOTS="$WORK/link=proj" \
    "$VCACHE" gcc -O2 -L/somewhere/else -Wl,-rpath,/opt -rdynamic -s \
    -c l.c -o "$WORK/l2.o" ) 2>/dev/null
if cc_is_clang; then
  # Deliberate, and the opposite answer for a good reason: clang names an unused
  # linker flag in a warning, vcache stores that warning and replays it on a
  # hit, so the flags have to be in the key or the replayed text would report a
  # flag the caller never passed. gcc ignores them in silence, so they do not.
  check "different linker flags are a separate entry under clang" "$(misses)" "2"
else
  check "different linker flags hit the same entry" "$(hits)" "1"
fi

# The served object has to be what the compiler would have produced, not merely
# something: a key that drops too much is a wrong answer, not a slow one.
( cd "$WORK/link" && gcc -O2 -L/somewhere/else -Wl,-rpath,/opt -rdynamic -s \
    -c l.c -o "$WORK/lref.o" ) 2>/dev/null
if cmp -s "$WORK/l2.o" "$WORK/lref.o"; then
  ok "the served object matches an uncached compile"
else
  bad "the served object matches an uncached compile"
fi

# The other half of the bargain: flags that merely look like link flags must
# still key. -shared implies PIC on some targets and -pthread defines
# _REENTRANT, so neither is safe to drop however inert it looks here.
reset_cache
( cd "$WORK/link" && VCACHE_ROOTS="$WORK/link=proj" \
    "$VCACHE" gcc -O2 -c l.c -o "$WORK/p1.o" ) 2>/dev/null
( cd "$WORK/link" && VCACHE_ROOTS="$WORK/link=proj" \
    "$VCACHE" gcc -O2 -pthread -c l.c -o "$WORK/p2.o" ) 2>/dev/null
check "-pthread is still a separate entry" "$(misses)" "2"
( cd "$WORK/link" && VCACHE_ROOTS="$WORK/link=proj" \
    "$VCACHE" gcc -O2 -static -c l.c -o "$WORK/p3.o" ) 2>/dev/null
check "-static is still a separate entry" "$(misses)" "3"

# --------------------------------------------------------------------------
section "16. clang"

if command -v clang >/dev/null 2>&1; then
  make_project "$WORK/clang-a"
  make_project "$WORK/clang-b"

  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -g -O2 -c -I include src/lib.cc -o "$WORK/ca.o" ) 2>/dev/null
  check "clang compile is a miss" "$(misses)" "1"
  ( cd "$WORK/clang-b" && VCACHE_ROOTS="$WORK/clang-b=proj" \
      "$VCACHE" clang -g -O2 -c -I include src/lib.cc -o "$WORK/cb.o" ) 2>/dev/null
  check "clang hits across checkouts" "$(hits)" "1"
  if cmp -s "$WORK/ca.o" "$WORK/cb.o"; then
    ok "clang objects are byte-identical across checkouts"
  else
    bad "clang objects are byte-identical across checkouts"
  fi

  # clang and gcc must not share an entry: same source, same flags, different
  # code generator.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O2 -c -I include src/lib.cc -o "$WORK/cc1.o" ) 2>/dev/null
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" g++ -O2 -c -I include src/lib.cc -o "$WORK/gg1.o" ) 2>/dev/null
  if [[ "$(clang --version 2>/dev/null | head -1)" == "$(gcc --version 2>/dev/null | head -1)" ]]; then
    # macOS ships one compiler under both names, so sharing the entry is right.
    skipped "clang and gcc are the same compiler here"
  else
    check "clang and gcc do not share an entry" "$(misses)" "2"
  fi

  # The Firedancer sequence sccache could not cache. It must cache here, and
  # still hit from a different directory.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O2 -c -I include src/lib.cc -o "$WORK/fq1.o" \
      -Xclang -target-feature -Xclang +fast-vector-fsqrt ) 2>/dev/null
  check "an -Xclang target-feature compile is cacheable" "$(uncacheable)" "0"
  check "and is a miss the first time" "$(misses)" "1"
  ( cd "$WORK/clang-b" && VCACHE_ROOTS="$WORK/clang-b=proj" \
      "$VCACHE" clang -O2 -c -I include src/lib.cc -o "$WORK/fq2.o" \
      -Xclang -target-feature -Xclang +fast-vector-fsqrt ) 2>/dev/null
  check "and hits from another checkout" "$(hits)" "1"
  if cmp -s "$WORK/fq1.o" "$WORK/fq2.o"; then
    ok "-Xclang objects are byte-identical across checkouts"
  else
    bad "-Xclang objects are byte-identical across checkouts"
  fi

  # A different -Xclang value must be a different entry, or the flag would be
  # silently dropped from the key.
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O2 -c -I include src/lib.cc -o "$WORK/fq3.o" \
      -Xclang -target-feature -Xclang +avx2 ) 2>/dev/null
  check "a different -Xclang value is a separate entry" "$(misses)" "2"

  # clang diagnostics must replay on a hit, with local paths.
  reset_cache
  printf 'int unused_thing(void){int x; return 0;}\n' > "$WORK/clang-a/src/warn.c"
  cp "$WORK/clang-a/src/warn.c" "$WORK/clang-b/src/warn.c"
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -Wall -c src/warn.c -o "$WORK/w1.o" ) 2>"$WORK/w1.err"
  ( cd "$WORK/clang-b" && VCACHE_ROOTS="$WORK/clang-b=proj" \
      "$VCACHE" clang -Wall -c src/warn.c -o "$WORK/w2.o" ) 2>"$WORK/w2.err"
  check "the warning compile hits on the second checkout" "$(hits)" "1"
  if grep -q 'unused' "$WORK/w2.err"; then
    ok "clang diagnostics are replayed on a hit"
  else
    bad "clang diagnostics are replayed on a hit"
  fi
  if grep -q 'clang-a' "$WORK/w2.err"; then
    bad "replayed clang diagnostics leak the other checkout's path"
  else
    ok "replayed clang diagnostics carry no foreign path"
  fi

  # Dependency files, which clang formats slightly differently from gcc.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -MMD -MF "$WORK/cd1.d" -c -I include src/lib.cc \
      -o "$WORK/cd1.o" ) 2>/dev/null
  ( cd "$WORK/clang-b" && VCACHE_ROOTS="$WORK/clang-b=proj" \
      "$VCACHE" clang -MMD -MF "$WORK/cd2.d" -c -I include src/lib.cc \
      -o "$WORK/cd2.o" ) 2>/dev/null
  check "clang -MMD hits across checkouts" "$(hits)" "1"
  if grep -q '/vcache/proj' "$WORK/cd2.d"; then
    bad "replayed clang depfile leaked canonical paths"
  else
    ok "replayed clang depfile contains no canonical paths"
  fi

  # The embedding variant has no companion file, so it must stay cacheable.
  # The splitting forms are section 16a.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -g -gsplit-dwarf=single -c src/warn.c -o "$WORK/sd2.o" ) 2>/dev/null
  check "clang -gsplit-dwarf=single is still cached" "$(uncacheable)" "0"
  check "and is a normal miss" "$(misses)" "1"

  # Side-output flags, in clang's own spellings.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -c src/warn.c -o "$WORK/tt.o" -MJ "$WORK/frag.json" ) 2>/dev/null
  check "clang -MJ is not cached" "$(uncacheable)" "1"
  check "and the fragment is produced" \
    "$([[ -f "$WORK/frag.json" ]] && echo yes)" "yes"

  # -Werror must not disable caching. vcache adds -fno-working-directory to the
  # preprocessing run for gcc's benefit; clang has no use for it and says so,
  # which under -Werror is an error, and every compile would quietly fall back
  # to running the compiler.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -Werror -O1 -c -I include src/lib.cc -o "$WORK/we1.o" ) 2>/dev/null
  check "clang -Werror still preprocesses" "$(stat_of 'preprocess failed')" "0"
  check "and is cached" "$(misses)" "1"
  ( cd "$WORK/clang-b" && VCACHE_ROOTS="$WORK/clang-b=proj" \
      "$VCACHE" clang -Werror -O1 -c -I include src/lib.cc -o "$WORK/we2.o" ) 2>/dev/null
  check "clang -Werror hits across checkouts" "$(hits)" "1"

  # A file named by a flag whose contents pick what code comes out. The
  # preprocessed text cannot stand in for it: clang reads the list in the middle
  # end, so both compiles below preprocess to exactly the same bytes.
  reset_cache
  # A memory access is what asan instruments, so this source is what makes the
  # two ignore lists produce visibly different objects.
  printf 'int probe(int *p){ p[0] = p[1] + 1; return p[0]; }\n' \
    > "$WORK/clang-a/src/ign.c"
  printf 'fun:*\n' > "$WORK/clang-a/ign.txt"
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -fsanitize=address -fsanitize-ignorelist=ign.txt \
      -c src/ign.c -o "$WORK/ig1.o" ) 2>/dev/null
  check "an -fsanitize-ignorelist compile is cacheable" "$(uncacheable)" "0"
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -fsanitize=address -fsanitize-ignorelist=ign.txt \
      -c src/ign.c -o "$WORK/ig2.o" ) 2>/dev/null
  check "an unchanged ignore list hits" "$(hits)" "1"

  printf 'fun:nothing_at_all\n' > "$WORK/clang-a/ign.txt"
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -fsanitize=address -fsanitize-ignorelist=ign.txt \
      -c src/ign.c -o "$WORK/ig3.o" ) 2>/dev/null
  check "editing the ignore list is a separate entry" "$(hits)" "1"
  if cmp -s "$WORK/ig1.o" "$WORK/ig3.o"; then
    bad "an edited ignore list served the old object"
  else
    ok "an edited ignore list produced a different object"
  fi

  # clang is not silent about linker flags under -c: it names the offending flag
  # in an "unused" warning, which vcache stores and replays. Sharing an entry
  # between -lm and -lz would report a flag the caller never passed, so unlike
  # gcc these have to stay in the key.
  reset_cache
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -lm -c src/warn.c -o "$WORK/ln1.o" ) 2>/dev/null
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -lz -c src/warn.c -o "$WORK/ln2.o" ) 2>/dev/null
  check "clang keys linker flags" "$(misses)" "2"
  ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
      "$VCACHE" clang -O1 -lm -c src/warn.c -o "$WORK/ln3.o" ) 2>"$WORK/ln3.err"
  check "and the repeat hits" "$(hits)" "1"
  if grep -q -- '-lm' "$WORK/ln3.err" && ! grep -q -- '-lz' "$WORK/ln3.err"; then
    ok "the replayed warning names the flag that was passed"
  else
    bad "the replayed warning names the flag that was passed"
  fi

  # Modules are declined rather than keyed: a .pcm names the modules it imports
  # in turn, so hashing the one file on the command line would not cover the
  # transitive set, and `import` is not expanded by the preprocessor the way
  # `#include` is.
  reset_cache
  printf 'export module M;\nexport constexpr int val() { return 111; }\n' \
    > "$WORK/clang-a/m.cppm"
  printf 'import M;\nint caller() { return val(); }\n' > "$WORK/clang-a/use.cc"
  if ( cd "$WORK/clang-a" && clang++ -std=c++20 --precompile m.cppm -o M.pcm ) 2>/dev/null; then
    ( cd "$WORK/clang-a" && VCACHE_ROOTS="$WORK/clang-a=proj" \
        "$VCACHE" clang++ -std=c++20 -O2 -fmodule-file=M=M.pcm -c use.cc \
        -o "$WORK/mod.o" ) 2>/dev/null
    check "-fmodule-file is not cached" "$(uncacheable)" "1"
    check "and the object is still produced" \
      "$([[ -s "$WORK/mod.o" ]] && echo yes)" "yes"
  else
    printf '  \033[33mSKIP\033[0m clang++ cannot precompile a C++20 module\n'
  fi
else
  printf '  \033[33mSKIP\033[0m clang not installed\n'
fi

# --------------------------------------------------------------------------
section "16a. Split DWARF: the .dwo is cached beside the object"

# The object records its .dwo's name as -o spelled it, and prefix maps do not
# rewrite it. CMake's relative object paths make that name the same in every
# checkout, so these trees compile from build/ with a CMake-style -o.
dwo_name_of() {
  llvm-dwarfdump --debug-info "$1" 2>/dev/null |
    grep -m1 -oE 'dwo_name[[:space:]]+\("[^"]*"\)' | sed 's/.*("\(.*\)")/\1/'
}
sd_compile() {  # $1 compiler, $2 tree, then the compiler's arguments
  local cc=$1 tree=$2
  shift 2
  ( cd "$WORK/sd-$cc-$tree/build" && VCACHE_ROOTS="$WORK/sd-$cc-$tree=proj" \
      "$VCACHE" "$cc" "$@" ) 2>/dev/null
}
split_dwarf_checks() {  # $1 compiler
  local cc=$1 tree obj=CMakeFiles/m.dir/m.c.o dwo=CMakeFiles/m.dir/m.c.dwo
  for tree in a b c; do
    mkdir -p "$WORK/sd-$cc-$tree/build/CMakeFiles/m.dir"
    printf 'struct S { int a; long b; };\nint f(struct S *s){return s->a*2;}\n' \
      >"$WORK/sd-$cc-$tree/m.c"
    printf 'int f( {\n' >"$WORK/sd-$cc-$tree/bad.c"
  done
  local a=$WORK/sd-$cc-a/build b=$WORK/sd-$cc-b/build c=$WORK/sd-$cc-c/build

  reset_cache
  # A .dwo left by an earlier build must be replaced, never stored as this one's.
  printf 'stale\n' >"$a/$dwo"
  sd_compile "$cc" a -g -gsplit-dwarf -O2 -c ../m.c -o "$obj"
  check "$cc -gsplit-dwarf is cached" "$(uncacheable)/$(misses)" "0/1"
  check "$cc: the miss replaces a stale .dwo" "$(grep -qx stale "$a/$dwo" || echo replaced)" \
    "replaced"
  check "$cc: no object names vcache's scratch directory" \
    "$(grep -caF "$VCACHE_DIR" "$a/$obj")" "0"
  sd_compile "$cc" b -g -gsplit-dwarf -O2 -c ../m.c -o "$obj"
  check "$cc: a second checkout hits" "$(hits)" "1"
  # The plain compile with vcache's prefix map is what both must match.
  ( cd "$c" && "$cc" -g -gsplit-dwarf -O2 -ffile-prefix-map="$WORK/sd-$cc-c=/vcache/proj" \
      -c ../m.c -o "$obj" ) 2>/dev/null
  check "$cc: the miss's object is the plain compile's" \
    "$(cmp -s "$a/$obj" "$c/$obj" && echo same)" "same"
  check "$cc: the miss's .dwo is the plain compile's" \
    "$(cmp -s "$a/$dwo" "$c/$dwo" && echo same)" "same"
  check "$cc: the hit restores the same object" "$(cmp -s "$b/$obj" "$c/$obj" && echo same)" \
    "same"
  check "$cc: and the same .dwo" "$(cmp -s "$b/$dwo" "$c/$dwo" && echo same)" "same"
  if command -v llvm-dwarfdump >/dev/null 2>&1; then
    check "$cc: the object names its .dwo as -o spelled it" "$(dwo_name_of "$b/$obj")" "$dwo"
  else
    skipped "$cc: llvm-dwarfdump not installed; dwo_name not read"
  fi

  # A rebuild that lost the .dwo gets it back from the entry.
  rm -f "$a/$dwo"
  sd_compile "$cc" a -g -gsplit-dwarf -O2 -c ../m.c -o "$obj"
  check "$cc: a rebuild hits" "$(hits)" "2"
  check "$cc: and restores the .dwo" "$(cmp -s "$a/$dwo" "$c/$dwo" && echo same)" "same"

  # The name is in the object, so another -o is another entry, and an absolute
  # -o is a different name in every checkout.
  sd_compile "$cc" a -g -gsplit-dwarf -O2 -c ../m.c -o CMakeFiles/m.dir/other.o
  check "$cc: another -o name is another entry" "$(hits)/$(misses)" "2/2"
  sd_compile "$cc" a -g -gsplit-dwarf -O2 -c ../m.c -o "$a/abs.o"
  sd_compile "$cc" b -g -gsplit-dwarf -O2 -c ../m.c -o "$b/abs.o"
  check "$cc: an absolute -o misses in another checkout" "$(hits)/$(misses)" "2/4"
  check "$cc: and names that checkout's .dwo" \
    "$(cmp -s "$a/abs.o" "$b/abs.o" && echo same || echo differs)" "differs"

  # The last split flag wins: no .dwo is written, stored or restored.
  sd_compile "$cc" a -g -gsplit-dwarf -gno-split-dwarf -c ../m.c -o nosplit.o
  sd_compile "$cc" b -g -gsplit-dwarf -gno-split-dwarf -c ../m.c -o nosplit.o
  check "$cc -gsplit-dwarf -gno-split-dwarf hits" "$(hits)" "3"
  check "$cc: and leaves no .dwo in either checkout" \
    "$(ls "$a/nosplit.dwo" "$b/nosplit.dwo" 2>/dev/null | wc -l | tr -d ' ')" "0"

  # A failed compile leaves neither file, as the plain compile does.
  sd_compile "$cc" a -g -gsplit-dwarf -c ../bad.c -o bad.o
  check "$cc: a failed split compile leaves no object or .dwo" \
    "$(ls "$a/bad.o" "$a/bad.dwo" 2>/dev/null | wc -l | tr -d ' ')" "0"

  # Manifest mode: gcc writes the .dwo in the tree, where the tracer sees it
  # probed and opened. As an input it would change under every compile.
  reset_cache
  rm -f "$a/$dwo" "$b/$dwo"
  VCACHE_CXX_MANIFEST=1 sd_compile "$cc" a -g -gsplit-dwarf -O2 -c ../m.c -o "$obj"
  VCACHE_CXX_MANIFEST=1 sd_compile "$cc" b -g -gsplit-dwarf -O2 -c ../m.c -o "$obj"
  check "$cc: manifest mode hits a second checkout" "$(stat_of "manifest hits")" "1"
  check "$cc: with the same .dwo" "$(cmp -s "$b/$dwo" "$c/$dwo" && echo same)" "same"
  VCACHE_CXX_MANIFEST=1 sd_compile "$cc" b -g -gsplit-dwarf -O2 -c ../m.c \
    -o CMakeFiles/m.dir/other.o
  check "$cc: in manifest mode another -o name is another entry" "$(misses)" "2"
  if command -v llvm-dwarfdump >/dev/null 2>&1; then
    check "$cc: and names its own .dwo" "$(dwo_name_of "$b/CMakeFiles/m.dir/other.o")" \
      "CMakeFiles/m.dir/other.dwo"
  fi
}

if [[ "$(uname -s)" == Darwin ]]; then
  # Mach-O has no .dwo: -gsplit-dwarf writes nothing beside the object.
  skipped "split DWARF writes no .dwo on Mach-O"
else
  if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
    if (( $(gcc -dumpversion | cut -d. -f1) >= 11 )); then
      split_dwarf_checks gcc

      # gcc writes the .dwo in place, where an earlier build's may be. A
      # compile that writes none (here a wrapper dropping -gsplit-dwarf, as a
      # driver that ignores it would) must not store that file as its own.
      mkdir -p "$WORK/sd-mock" "$WORK/sd-gcc-a/build/none" "$WORK/sd-gcc-b/build/none"
      cat >"$WORK/sd-mock/gcc-nodwo" <<'EOF'
#!/bin/bash
args=()
for arg in "$@"; do [[ $arg == -gsplit-dwarf ]] || args+=("$arg"); done
exec gcc "${args[@]}"
EOF
      chmod +x "$WORK/sd-mock/gcc-nodwo"
      reset_cache
      printf 'stale\n' >"$WORK/sd-gcc-a/build/none/m.dwo"
      ( cd "$WORK/sd-gcc-a/build" && VCACHE_ROOTS="$WORK/sd-gcc-a=proj" \
          "$VCACHE" "$WORK/sd-mock/gcc-nodwo" -g -gsplit-dwarf -c ../m.c -o none/m.o ) 2>/dev/null
      ( cd "$WORK/sd-gcc-b/build" && VCACHE_ROOTS="$WORK/sd-gcc-b=proj" \
          "$VCACHE" "$WORK/sd-mock/gcc-nodwo" -g -gsplit-dwarf -c ../m.c -o none/m.o ) 2>/dev/null
      check "a gcc that writes no .dwo hits a second checkout" "$(hits)" "1"
      check "and the stale .dwo it left alone is not restored there" \
        "$([[ -e "$WORK/sd-gcc-b/build/none/m.dwo" ]] && echo restored || echo absent)" "absent"

      # gcc before 11 has no -dumpbase-ext, so the .dwo cannot be named.
      cat >"$WORK/sd-mock/gcc10" <<'EOF'
#!/bin/bash
if [[ $* == -v ]]; then
  printf 'Using built-in specs.\nThread model: posix\ngcc version 10.2.1 20210130 (GCC)\n' >&2
  exit 0
fi
exec gcc "$@"
EOF
      chmod +x "$WORK/sd-mock/gcc10"
      reset_cache
      ( cd "$WORK/sd-gcc-a/build" && VCACHE_ROOTS="$WORK/sd-gcc-a=proj" \
          "$VCACHE" "$WORK/sd-mock/gcc10" -g -gsplit-dwarf -c ../m.c -o none/old.o ) 2>/dev/null
      check "split DWARF under gcc before 11 is not cached" "$(uncacheable)" "1"
    else
      reset_cache
      mkdir -p "$WORK/sd-old/build"
      printf 'int f(int x){return x;}\n' >"$WORK/sd-old/m.c"
      ( cd "$WORK/sd-old/build" && "$VCACHE" gcc -g -gsplit-dwarf -c ../m.c -o m.o ) 2>/dev/null
      check "gcc before 11 cannot name the .dwo: not cached" "$(uncacheable)" "1"
    fi
  else
    skipped "gcc not installed"
  fi
  if command -v clang >/dev/null 2>&1; then
    split_dwarf_checks clang
  else
    skipped "clang not installed"
  fi
fi

# --------------------------------------------------------------------------
section "a compiler that lives inside the mapped tree"
# A project that builds part of itself with a compiler it just built -- LLVM
# compiling its own runtime libraries with the clang from this build -- puts the
# driver inside the source root. clang then reports that location in `-v`
# output ("InstalledDir:", and the repository it was configured from), which is
# what VCACHE_COMPILER_CHECK=version hashes. Hashing it verbatim gives two
# checkouts of one revision different compiler identities, so nothing shares.
reset_cache
for d in "$WORK/cc-one" "$WORK/a-considerably-longer-cc-two"; do
  make_project "$d"
  mkdir -p "$d/bin"
  cat > "$d/bin/mycc" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then
  echo "mycc version 1.0 (git://example/repo.git abcdef)" >&2
  echo "Target: x86_64-pc-linux-gnu" >&2
  echo "InstalledDir: $d/bin" >&2
  exit 0
fi
exec g++ "\$@"
EOF
  chmod +x "$d/bin/mycc"
done
( cd "$WORK/cc-one" && \
  "$VCACHE" --vcache-root="$PWD=proj" ./bin/mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
( cd "$WORK/a-considerably-longer-cc-two" && \
  "$VCACHE" --vcache-root="$PWD=proj" ./bin/mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
check "an in-tree compiler hits across checkouts" "$(hits)" "1"
# One entry, and no manifest: that mode is off by default. Two compiler
# identities would store two.
check "and only one entry was stored" "$(disk_entries)" "1"
check "and the objects are byte-identical" \
  "$(cmp -s "$WORK/cc-one/lib.o" "$WORK/a-considerably-longer-cc-two/lib.o" \
     && echo same)" "same"

# The mapping must not paper over a genuinely different compiler: only the part
# of the banner that names a mapped path is normalised away.
reset_cache
sed_inplace 's/mycc version 1.0/mycc version 2.0/' "$WORK/a-considerably-longer-cc-two/bin/mycc"
( cd "$WORK/cc-one" && \
  "$VCACHE" --vcache-root="$PWD=proj" ./bin/mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
( cd "$WORK/a-considerably-longer-cc-two" && \
  "$VCACHE" --vcache-root="$PWD=proj" ./bin/mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
check "a different compiler version still misses" "$(misses)" "2"

# --------------------------------------------------------------------------
section "a compiler rebuilt in place is not answered from the old banner"
# `<compiler> -v` is memoised, because spawning it per compilation would be
# wasteful. If that memo is keyed only by the driver's path and size, a compiler
# rebuilt in place keeps the previous banner -- and relinking after a source
# change lands on the same byte count often enough that this is not a corner
# case. The result is a false HIT: objects from the old compiler served to the
# new one. Rebuilding must invalidate the memo.
reset_cache
mkdir -p "$WORK/rebuilt-cc"
make_project "$WORK/rebuilt-cc"
write_stub_cc() {  # $1 = version string, same length every time
  cat > "$WORK/rebuilt-cc/mycc" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then
  echo "mycc version $1 (git://example/repo.git abcdef)" >&2
  echo "Target: x86_64-pc-linux-gnu" >&2
  exit 0
fi
exec g++ "\$@"
EOF
  chmod +x "$WORK/rebuilt-cc/mycc"
}
write_stub_cc "1.0"
size_before=$(wc -c < "$WORK/rebuilt-cc/mycc" | tr -d " ")
( cd "$WORK/rebuilt-cc" && "$VCACHE" --vcache-root="$PWD=proj" \
    ./mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
check "the first compile with the stub misses" "$(misses)" "1"

write_stub_cc "2.0"
check "the rebuilt stub is the same size" \
  "$(wc -c < "$WORK/rebuilt-cc/mycc" | tr -d " ")" "$size_before"
( cd "$WORK/rebuilt-cc" && "$VCACHE" --vcache-root="$PWD=proj" \
    ./mycc -g -O2 -I include -c src/lib.cc -o lib.o ) 2>/dev/null
check "a same-size rebuilt compiler is not served from the old memo" \
  "$(misses)" "2"
check "and it did not report a hit" "$(hits)" "0"

# --------------------------------------------------------------------------
section "a compiler with the absent-deps patch does not share the stock entries"
# A gcc or clang built with the absent-deps patch prints `absent-deps-<n>`
# after the version in -v.
# Their objects are the stock compiler's, but their dependency output is not:
# it names the PCH a compile read. The stub patches the stock output the same
# way, so an entry served across the two would replay the stock depfile. It
# takes -fabsent-deps= as the patched compiler does, with nothing to list.
ad="$WORK/absent-deps"
mkdir -p "$ad"
printf 'int f(void) { return 1; }\n' > "$ad/s.c"
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
reset_cache
cat > "$ad/patched-gcc" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then
  gcc -v 2>&1 | sed 's/^\(gcc version .*\)\$/\1 absent-deps-1/' >&2
  exit 0
fi
scan=; prev=; deps=
for a do
  shift
  case "\$a" in
    -M|-MM) scan=1 ;;
    -fabsent-deps=*) : > "\${a#-fabsent-deps=}"; continue ;;
  esac
  if [ "\$prev" = -MF ]; then deps="\$deps \$a"; fi
  prev=\$a
  set -- "\$@" "\$a"
done
if [ -n "\$scan" ]; then
  prev=
  for a in "\$@"; do [ "\$prev" = -o ] && deps="\$deps \$a"; prev=\$a; done
fi
gcc "\$@" || exit \$?
for d in \$deps; do [ -f "\$d" ] && sed -i '1s|: |: $ad/pch.h.gch |' "\$d"; done
exit 0
EOF
chmod +x "$ad/patched-gcc"
ad_compile() {  # $1 compiler, $2 depfile
  ( cd "$ad" && VCACHE_ROOTS="$ad=proj" \
      "$VCACHE" "$1" -O2 -MD -MF "$2" -c s.c -o s.o ) 2>/dev/null
}
ad_compile gcc stock.d
ad_compile "$ad/patched-gcc" patched.d
check "the patched compiler misses on the stock entry" "$(hits)/$(misses)" "0/2"
check "and its depfile names the PCH" "$(grep -c 'pch\.h\.gch' "$ad/patched.d")" "1"
reset_cache
ad_scan() {  # $1 compiler, $2 output
  ( cd "$ad" && VCACHE_ROOTS="$ad=proj" "$VCACHE" "$1" -M s.c -o "$2" ) 2>/dev/null
}
ad_scan gcc stock.M
ad_scan "$ad/patched-gcc" patched.M
check "the patched compiler's dependency scan misses on the stock one" \
  "$(hits)/$(misses)" "0/2"
check "and its output names the PCH" "$(grep -c 'pch\.h\.gch' "$ad/patched.M")" "1"
else
  skipped "the absent-deps fingerprint stub wraps gcc, which is not installed or is clang"
fi

# The banner is hashed as printed. A token that starts a line must not take the
# line break with it: these two banners then read the same.
reset_cache
for cc in split joined; do
  if [ $cc = split ]; then
    banner='mycc version 1.0\nabsent-deps-1 Thread model: posix'
  else
    banner='mycc version 1.0 Thread model: posix'
  fi
  cat > "$ad/$cc-cc" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then printf '$banner\n' >&2; exit 0; fi
exec gcc "\$@"
EOF
  chmod +x "$ad/$cc-cc"
  ( cd "$ad" && VCACHE_ROOTS="$ad=proj" "$VCACHE" "$ad/$cc-cc" -O2 -c s.c -o s.o ) 2>/dev/null
done
check "banners that differ only in a line break do not share entries" \
  "$(hits)/$(misses)" "0/2"

# --------------------------------------------------------------------------
section "link caching"

# Linux only. The tracer that discovers a link's input set needs LD_PRELOAD
# interposition, /proc/self/exe, /proc/self/fd and dl_iterate_phdr; vcache
# declines link caching elsewhere, so there is nothing here to assert.
if [[ "$(uname -s)" != Linux ]]; then
  printf '  \033[33mSKIP\033[0m link caching is Linux-only\n'
else

# A link has no preprocessed text to key on, so its input set is discovered by
# tracing. These cases are mostly about the discovered set being right in both
# directions: everything that matters is in it, and nothing that does not.

export VCACHE_LINK_CACHE=1

# The tracer is part of the correctness boundary, so exercise it directly:
# instrumentation must not change the errno seen by the tool, and a relative
# openat path must be resolved against its directory fd rather than the cwd.
mkdir -p "$WORK/tracer-openat/dir"
printf 'input\n' > "$WORK/tracer-openat/dir/value"
cat > "$WORK/tracer-openat/check.c" <<'EOF'
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
int main(void) {
  int missing = open("definitely-missing", O_RDONLY);
  if (missing >= 0 || errno != ENOENT) return 1;
  int dir = open("dir", O_RDONLY | O_DIRECTORY);
  if (dir < 0) return 2;
  int input = openat(dir, "value", O_RDONLY);
  if (input < 0) return 3;
  close(input);
  close(dir);
  if (chdir("dir") != 0) return 4;
  int also = openat(AT_FDCWD, "also-missing", O_RDONLY);
  if (also >= 0 || errno != ENOENT) return 5;
  return 0;
}
EOF
gcc "$WORK/tracer-openat/check.c" -o "$WORK/tracer-openat/check"
( cd "$WORK/tracer-openat" && \
  VCACHE_TRACE_LOG="$WORK/tracer-openat/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./check )
tracer_rc=$?
check "the tracer preserves a failed call's errno" "$tracer_rc" "0"
check "openat records the directory-fd-resolved input" \
  "$(grep -F $'R\t'"$WORK/tracer-openat/dir/value" \
      "$WORK/tracer-openat/trace" >/dev/null && echo yes)" "yes"
openat_p=$(cd "$WORK/tracer-openat" && pwd -P)
check "a relative absence is recorded under the working directory" \
  "$(grep -cxF $'M\t'"$openat_p/definitely-missing" "$WORK/tracer-openat/trace")" "1"
check "and an AT_FDCWD one under the directory changed to since" \
  "$(grep -cxF $'M\t'"$openat_p/dir/also-missing" "$WORK/tracer-openat/trace")" "1"

# Every name the stat family goes by is traced. A compiler built against glibc
# before 2.33 calls __xstat and friends, and newer code statx; gcc and clang
# find a missing -I directory with one such call. The legacy entry points are
# reached through dlsym, which finds the preloaded tracer first, since glibc
# 2.33 and later no longer lets a new program link against them. A relative
# path is recorded under the working directory.
cat > "$WORK/tracer-openat/stats.c" <<'STATSEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
/* The __xstat family takes the stat layout version, which glibc 2.33 stopped
   exporting as _STAT_VER: 1 on x86_64, 0 on the generic layout (aarch64,
   riscv64). The wrong one fails with EINVAL and probes nothing. */
#if defined(__x86_64__)
#define STAT_VER 1
#else
#define STAT_VER 0
#endif
int main(void) {
  struct stat st;
  struct stat64 st64;
  struct statx stx;
  int (*xstat)(int, const char *, struct stat *) = dlsym(RTLD_DEFAULT, "__xstat");
  int (*lxstat64)(int, const char *, struct stat64 *) = dlsym(RTLD_DEFAULT, "__lxstat64");
  if (xstat == NULL || lxstat64 == NULL) return 1;
  if (xstat(STAT_VER, "absent-xstat", &st) == 0) return 2;
  if (lxstat64(STAT_VER, "absent-lxstat64", &st64) == 0) return 3;
  if (stat64("absent-stat64", &st64) == 0) return 4;
  if (statx(AT_FDCWD, "absent-statx", 0, STATX_BASIC_STATS, &stx) == 0) return 5;
  if (xstat(STAT_VER, "dir/value", &st) != 0) return 6;
  if (statx(0, "", AT_EMPTY_PATH, STATX_BASIC_STATS, &stx) != 0) return 7;
  return 0;
}
STATSEOF
gcc "$WORK/tracer-openat/stats.c" -o "$WORK/tracer-openat/stats" -ldl
rm -f "$WORK/tracer-openat/trace" "$WORK/tracer-openat/trace.incomplete"
( cd "$WORK/tracer-openat" && \
  VCACHE_TRACE_LOG="$WORK/tracer-openat/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./stats )
check "the legacy and statx entry points behave as without the tracer" "$?" "0"
absent_recorded=0
for name in xstat lxstat64 stat64 statx; do
  absent_recorded=$(( absent_recorded +
    $(grep -cxF $'M\t'"$openat_p/absent-$name" "$WORK/tracer-openat/trace") ))
done
check "each records the path it found absent" "$absent_recorded" "4"
check "and what it found" \
  "$(grep -cxF $'R\t'"$openat_p/dir/value" "$WORK/tracer-openat/trace")" "1"
check "a stat of a descriptor, with an empty path, is not a lost record" \
  "$([[ -e "$WORK/tracer-openat/trace.incomplete" ]] && echo lost || echo fine)" "fine"

# gnulib and coreutils probe with euidaccess, and eaccess is a separate symbol
# for the same call. Each absence is recorded.
cat > "$WORK/tracer-openat/eaccess.c" <<'EACCEOF'
#define _GNU_SOURCE
#include <unistd.h>
int main(void) {
  if (euidaccess("absent-euidaccess", F_OK) == 0) return 1;
  if (eaccess("absent-eaccess", F_OK) == 0) return 2;
  return 0;
}
EACCEOF
gcc "$WORK/tracer-openat/eaccess.c" -o "$WORK/tracer-openat/eaccess"
rm -f "$WORK/tracer-openat/trace" "$WORK/tracer-openat/trace.incomplete"
( cd "$WORK/tracer-openat" && \
  VCACHE_TRACE_LOG="$WORK/tracer-openat/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./eaccess )
check "euidaccess and eaccess behave as without the tracer" "$?" "0"
check "and each records the path it found absent" \
  "$(grep -cxF -e $'M\t'"$openat_p/absent-euidaccess" -e $'M\t'"$openat_p/absent-eaccess" \
      "$WORK/tracer-openat/trace")" "2"

# A process that unsets VCACHE_TRACE_LOG after the tracer has started still
# marks a lost record: the log's name is read once, at startup. A path holding
# a newline cannot be recorded, so it is a lost record.
cat > "$WORK/tracer-openat/unsetenv.c" <<'UNSETEOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>
int main(void) {
  if (unsetenv("VCACHE_TRACE_LOG") != 0) return 1;
  int fd = open("lost\nrecord", O_RDONLY);
  if (fd >= 0) close(fd);
  return 0;
}
UNSETEOF
gcc "$WORK/tracer-openat/unsetenv.c" -o "$WORK/tracer-openat/unsetenv"
rm -f "$WORK/tracer-openat/trace" "$WORK/tracer-openat/trace.incomplete"
( cd "$WORK/tracer-openat" && \
  VCACHE_TRACE_LOG="$WORK/tracer-openat/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./unsetenv )
check "a lost record after unsetenv still marks the trace incomplete" \
  "$([[ -e "$WORK/tracer-openat/trace.incomplete" ]] && echo marked || echo unmarked)" "marked"
check "the tracer exports openat2 whatever glibc it was built against" \
  "$(nm -D --defined-only "$TOP/bin/vcache-fstrace.so" | grep -cw openat2)" "1"

# A record goes out in one write: finishing a short write with a second one can
# land after another process's record and tear both. A regular file cannot be
# made to take a short write on demand (past `ulimit -f` the retry fails too),
# so a shim preloaded ahead of the tracer, whose writes go through syscall(),
# cuts one record short.
mkdir -p "$WORK/tracer-short"
: > "$WORK/tracer-short/short-write-probe"
cat > "$WORK/tracer-short/shim.c" <<'EOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdarg.h>
#include <string.h>
#include <sys/syscall.h>
long syscall(long number, ...) {
  static long (*next)(long, ...);
  static int cut;
  if (next == NULL) next = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");
  long args[6];
  va_list a;
  va_start(a, number);
  for (int i = 0; i < 6; ++i) args[i] = va_arg(a, long);
  va_end(a);
  if (number == SYS_write && !cut && args[2] > 4 &&
      memmem((const void *)args[1], (size_t)args[2], "short-write-probe", 17) != NULL) {
    cut = 1;
    args[2] = 4;
  }
  return next(number, args[0], args[1], args[2], args[3], args[4], args[5]);
}
EOF
gcc -fPIC -shared -o "$WORK/tracer-short/shim.so" "$WORK/tracer-short/shim.c" -ldl
( cd "$WORK/tracer-short" && VCACHE_TRACE_LOG="$WORK/tracer-short/trace" \
  LD_PRELOAD="$WORK/tracer-short/shim.so $TOP/bin/vcache-fstrace.so" cat short-write-probe )
check "a short write marks the trace incomplete" \
  "$([[ -e "$WORK/tracer-short/trace.incomplete" ]] && echo yes)" "yes"
check "and the record is not finished by a second write" \
  "$(grep -c 'short-write-probe$' "$WORK/tracer-short/trace")" "0"

# A torn record has no newline. When the marker then cannot be created, the
# lost-record line must still stand alone, or the torn prefix and the "!"
# read as one valid-looking record.
if [[ "$(id -u)" != 0 ]]; then
  mkdir -p "$WORK/tracer-short-sealed/log"
  cat > "$WORK/tracer-short-sealed/seal.c" <<'EOF'
#include <fcntl.h>
#include <sys/stat.h>
int main(int argc, char **argv) {
  (void)argc;
  if (chmod(argv[1], 0500) != 0) return 1;
  (void)open("short-write-probe", O_RDONLY);
  return chmod(argv[1], 0700) != 0;
}
EOF
  gcc "$WORK/tracer-short-sealed/seal.c" -o "$WORK/tracer-short-sealed/seal"
  : > "$WORK/tracer-short-sealed/short-write-probe"
  ( cd "$WORK/tracer-short-sealed" && VCACHE_TRACE_LOG="$WORK/tracer-short-sealed/log/trace" \
    LD_PRELOAD="$WORK/tracer-short/shim.so $TOP/bin/vcache-fstrace.so" ./seal "$WORK/tracer-short-sealed/log" )
  check "a torn record followed by a lost-record line keeps the line on its own" \
    "$(grep -cx '!' "$WORK/tracer-short-sealed/log/trace")" "1"
else
  skipped "root ignores the read-only log directory"
fi

# When "<log>.incomplete" cannot be created, the tracer says so in the log
# itself. A record whose path holds a tab is the dropped record here.
long_log="$WORK/tracer-long"
while (( ${#long_log} < 4090 - 250 )); do long_log+="/$(printf 'd%.0s' {1..200})"; done
mkdir -p "$long_log"
long_log+="/$(printf 'l%.0s' $(seq $((4090 - ${#long_log} - 1))))"
( cd "$WORK/tracer-short" && VCACHE_TRACE_LOG="$long_log" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" cat $'tab\tmissing' 2>/dev/null )
check "a marker whose name does not fit is a lost-record line in the log" \
  "$(grep -cx '!' "$long_log")" "1"
check "and no marker is made under a shortened name" \
  "$(ls "$(dirname "$long_log")" | grep -c '\.incomplete$')" "0"

if [[ "$(id -u)" != 0 ]]; then
  mkdir -p "$WORK/tracer-sealed"
  cat > "$WORK/tracer-sealed/seal.c" <<'EOF'
#include <fcntl.h>
#include <sys/stat.h>
int main(int argc, char **argv) {
  (void)argc;
  /* The tracer opened the log before main; now its directory refuses the marker. */
  if (chmod(argv[1], 0500) != 0) return 1;
  (void)open("tab\tmissing", O_RDONLY);
  return chmod(argv[1], 0700) != 0;
}
EOF
  gcc "$WORK/tracer-sealed/seal.c" -o "$WORK/tracer-sealed/seal"
  mkdir -p "$WORK/tracer-sealed/log"
  ( cd "$WORK/tracer-sealed" && VCACHE_TRACE_LOG="$WORK/tracer-sealed/log/trace" \
    LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./seal "$WORK/tracer-sealed/log" )
  check "a marker its directory refuses is a lost-record line in the log" \
    "$(grep -cx '!' "$WORK/tracer-sealed/log/trace")" "1"
else
  skipped "root ignores the read-only log directory"
fi

mkdir -p "$WORK/tracer-relative-log"
( cd "$WORK/tracer-relative-log" && VCACHE_TRACE_LOG=trace \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" cat $'tab\tmissing' 2>/dev/null )
check "a relative trace log is not written, nor its marker" \
  "$(ls -A "$WORK/tracer-relative-log" | wc -l | tr -d ' ')" "0"

# A directory descriptor whose directory was removed names "<dir> (deleted)",
# which is not a path any reader can check.
mkdir -p "$WORK/tracer-removed"
cat > "$WORK/tracer-removed/check.c" <<'EOF'
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
int main(void) {
  if (mkdir("gone", 0700) != 0) return 1;
  int dir = open("gone", O_RDONLY | O_DIRECTORY);
  if (dir < 0) return 2;
  if (rmdir("gone") != 0) return 3;
  int fd = openat(dir, "x", O_RDONLY);
  return fd < 0 && errno == ENOENT ? 0 : 4;
}
EOF
gcc "$WORK/tracer-removed/check.c" -o "$WORK/tracer-removed/check"
( cd "$WORK/tracer-removed" && VCACHE_TRACE_LOG="$WORK/tracer-removed/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./check )
check "a removed directory's descriptor runs as without the tracer" "$?" "0"
check "and names no '(deleted)' path in the trace" \
  "$(grep -c '(deleted)' "$WORK/tracer-removed/trace")" "0"
check "and marks the trace incomplete instead" \
  "$([[ -e "$WORK/tracer-removed/trace.incomplete" ]] && echo yes)" "yes"

# ld.so names a shared object found through a relative LD_LIBRARY_PATH entry
# relatively. It is part of the program all the same.
mkdir -p "$WORK/tracer-dlpi/lib"
printf 'int probe(void) { return 7; }\n' > "$WORK/tracer-dlpi/lib/probe.c"
printf 'int probe(void);\nint main(void) { return probe() == 7 ? 0 : 1; }\n' \
  > "$WORK/tracer-dlpi/main.c"
gcc -fPIC -shared -o "$WORK/tracer-dlpi/lib/libprobe.so" "$WORK/tracer-dlpi/lib/probe.c"
gcc -o "$WORK/tracer-dlpi/main" "$WORK/tracer-dlpi/main.c" -L"$WORK/tracer-dlpi/lib" -lprobe
( cd "$WORK/tracer-dlpi" && VCACHE_TRACE_LOG="$WORK/tracer-dlpi/trace" LD_LIBRARY_PATH=lib \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./main )
check "a program loading a library by a relative name runs" "$?" "0"
check "and the library is an L record by its absolute path" \
  "$(grep -cxF $'L\t'"$(cd "$WORK/tracer-dlpi" && pwd -P)/lib/libprobe.so" \
     "$WORK/tracer-dlpi/trace")" "1"
check "while libc keeps its absolute L record" \
  "$(grep -cE $'^L\t/.*/libc\\.so' "$WORK/tracer-dlpi/trace")" "1"
check "and the kernel's vDSO, named relatively too, is no record" \
  "$(grep -c 'vdso' "$WORK/tracer-dlpi/trace")" "0"

# Every way into a stat is a probe. coreutils calls statx and the LFS names
# (stat64, fstatat64), Python's os.stat calls stat64, and a binary built against
# glibc before 2.33 calls __xstat.
mkdir -p "$WORK/tracer-stat/dir/listed"
: > "$WORK/tracer-stat/dir/f"
for f in sx fs64 xs; do : > "$WORK/tracer-stat/dir/$f"; done
ln -sfn f "$WORK/tracer-stat/dir/link"
traced_stat() {  # $1 = log name, rest = command run in $WORK/tracer-stat
  local log="$WORK/tracer-stat/$1.trace"
  shift
  ( cd "$WORK/tracer-stat" && VCACHE_TRACE_LOG="$log" \
    LD_PRELOAD="$TOP/bin/vcache-fstrace.so" "$@" ) >/dev/null 2>&1
}
stat_p=$(cd "$WORK/tracer-stat" && pwd -P)
stat_record() {  # $1 = log name, $2 = kind, $3 = path under the fixture
  grep -cxF "$2"$'\t'"$stat_p/$3" "$WORK/tracer-stat/$1.trace"
}
traced_stat coreutils-stat stat dir/f
check "stat(1) records what it stats" "$(stat_record coreutils-stat R dir/f)" "1"
traced_stat ls ls -l dir/f
check "ls -l records what it lists" "$(stat_record ls R dir/f)" "1"
traced_stat python python3 -c 'import os; os.stat("dir/f")'
check "Python's os.stat records what it stats" "$(stat_record python R dir/f)" "1"
traced_stat missing stat dir/missing
check "and stat(1) of a missing path records its absence" \
  "$(stat_record missing M dir/missing)" "1"
cat > "$WORK/tracer-stat/check.c" <<'EOF'
#define _GNU_SOURCE
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
int __xstat(int ver, const char *path, struct stat *st);
int main(void) {
  struct statx sx;
  if (statx(AT_FDCWD, "dir/sx", 0, STATX_BASIC_STATS, &sx) != 0) return 1;
  struct stat64 st64;
  if (fstatat64(AT_FDCWD, "dir/fs64", &st64, 0) != 0) return 2;
  int dir = open("dir", O_RDONLY | O_DIRECTORY);
  char target[16];
  if (dir < 0 || readlinkat(dir, "link", target, sizeof target) != 1) return 3;
  DIR *listing = fdopendir(open("dir/listed", O_RDONLY | O_DIRECTORY));
  if (listing == NULL) return 4;
  closedir(listing);
#ifdef __x86_64__
  const int stat_ver = 1;
#else
  const int stat_ver = 0;
#endif
  struct stat st;
  if (__xstat(stat_ver, "dir/xs", &st) != 0) return 5;
  /* What Rust's File::metadata does. */
  int f = open("dir/f", O_RDONLY);
  if (f < 0 || statx(f, "", AT_EMPTY_PATH, STATX_BASIC_STATS, &sx) != 0) return 6;
  /* Newer kernels take a NULL path with AT_EMPTY_PATH; older ones refuse it.
     Either way it is a descriptor stat, not a lost record. */
  (void)statx(f, NULL, AT_EMPTY_PATH, STATX_BASIC_STATS, &sx);
  /* An empty path without AT_EMPTY_PATH is ENOENT by definition: nothing to
     record, nothing lost. */
  if (openat(dir, "", O_RDONLY) >= 0) return 7;
  /* An absence probed through a directory descriptor is an M record. */
  if (openat(dir, "nope", O_RDONLY) >= 0) return 8;
  return 0;
}
EOF
gcc "$WORK/tracer-stat/check.c" -o "$WORK/tracer-stat/check"
( cd "$WORK/tracer-stat" && VCACHE_TRACE_LOG="$WORK/tracer-stat/calls.trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./check )
check "the stat-family fixture runs as without the tracer" "$?" "0"
check "statx records what it stats" "$(stat_record calls R dir/sx)" "1"
check "fstatat64 records what it stats" "$(stat_record calls R dir/fs64)" "1"
check "readlinkat records the link under its directory" \
  "$(grep -cxF $'R\t'"$(cd "$WORK/tracer-stat" && pwd -P)/dir/link" \
     "$WORK/tracer-stat/calls.trace")" "1"
check "fdopendir records the directory it lists" \
  "$(grep -cxF $'D\t'"$(cd "$WORK/tracer-stat" && pwd -P)/dir/listed" \
     "$WORK/tracer-stat/calls.trace")" "1"
check "__xstat records what it stats" "$(stat_record calls R dir/xs)" "1"
check "a stat of an open descriptor does not mark the trace incomplete" \
  "$([[ -e "$WORK/tracer-stat/calls.trace.incomplete" ]] && echo yes || echo no)" "no"
check "an absence probed through a directory descriptor is an M record" \
  "$(grep -cxF $'M\t'"$(cd "$WORK/tracer-stat" && pwd -P)/dir/nope" \
     "$WORK/tracer-stat/calls.trace")" "1"

# Every record is absolute. A relative path names a file in the directory the
# process is in when it makes the call, which no reader can know: the whole
# tree appends to one log, and a process may change directory at any time.
mkdir -p "$WORK/tracer-cwd/x" "$WORK/tracer-cwd/a" "$WORK/tracer-cwd/b"
for f in x/rel a/rel b/rel; do : > "$WORK/tracer-cwd/$f"; done
cwd_p=$(cd "$WORK/tracer-cwd" && pwd -P)
( cd "$WORK/tracer-cwd" && VCACHE_TRACE_LOG="$WORK/tracer-cwd/sh.trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" sh -c 'cd x && cat rel' )
check "a read after cd is recorded under the directory it was made in" \
  "$(grep -cxF $'R\t'"$cwd_p/x/rel" "$WORK/tracer-cwd/sh.trace")" "1"
check "and no record is relative" \
  "$(grep -c $'^.\t[^/]' "$WORK/tracer-cwd/sh.trace")" "0"
cat > "$WORK/tracer-cwd/chdir.c" <<'EOF'
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
int main(void) {
  int a = open("a", O_RDONLY | O_DIRECTORY);
  if (a < 0 || chdir("a") != 0) return 1;
  int fd = open("rel", O_RDONLY);
  if (fd < 0) return 2;
  close(fd);
  if (chdir("../b") != 0) return 3;
  fd = open("rel", O_RDONLY);
  if (fd < 0) return 4;
  close(fd);
  if (fchdir(a) != 0) return 5;
  struct stat st;
  return stat("rel", &st) == 0 ? 0 : 6;
}
EOF
gcc "$WORK/tracer-cwd/chdir.c" -o "$WORK/tracer-cwd/chdir"
( cd "$WORK/tracer-cwd" && VCACHE_TRACE_LOG="$WORK/tracer-cwd/chdir.trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./chdir )
check "a program changing directory runs as without the tracer" "$?" "0"
check "its reads in the first directory, by chdir and by fchdir, are recorded there" \
  "$(grep -cxF $'R\t'"$cwd_p/a/rel" "$WORK/tracer-cwd/chdir.trace")" "2"
check "and its read in the second there" \
  "$(grep -cxF $'R\t'"$cwd_p/b/rel" "$WORK/tracer-cwd/chdir.trace")" "1"

# A working directory the kernel cannot name leaves the record nothing to be
# relative to: it is a lost record, never a bare relative one.
mkdir -p "$WORK/tracer-cwd/gone-run"
cat > "$WORK/tracer-cwd/gone.c" <<'EOF'
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
int main(void) {
  if (mkdir("gone", 0700) != 0 || chdir("gone") != 0 || rmdir("../gone") != 0) return 1;
  return open("rel", O_RDONLY) < 0 ? 0 : 2;
}
EOF
gcc "$WORK/tracer-cwd/gone.c" -o "$WORK/tracer-cwd/gone"
( cd "$WORK/tracer-cwd/gone-run" && VCACHE_TRACE_LOG="$WORK/tracer-cwd/gone.trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ../gone )
check "a removed working directory runs as without the tracer" "$?" "0"
check "and marks the trace incomplete" \
  "$([[ -e "$WORK/tracer-cwd/gone.trace.incomplete" ]] && echo yes)" "yes"
check "instead of recording the path relatively" \
  "$(grep -c $'\trel$' "$WORK/tracer-cwd/gone.trace")" "0"

# The working directory counts toward the record's length: a relative path
# that fits alone but not under the directory is a lost record.
overflow_dir="$WORK/tracer-overflow/$(printf 'o%.0s' {1..100})"
mkdir -p "$overflow_dir"
overflow_component=$(printf 'q%.0s' {1..250})
overflow_path=$overflow_component
for _ in {2..16}; do overflow_path+="/$overflow_component"; done
( cd "$overflow_dir" && VCACHE_TRACE_LOG="$WORK/tracer-overflow/trace" \
  LD_PRELOAD="$TOP/bin/vcache-fstrace.so" cat "$overflow_path" ) 2>/dev/null
check "a relative path too long under the working directory marks the trace incomplete" \
  "$([[ -e "$WORK/tracer-overflow/trace.incomplete" ]] && echo yes)" "yes"
check "and is not recorded" \
  "$(grep -c "$overflow_component" "$WORK/tracer-overflow/trace")" "0"

# After a change of root every absolute path names a file inside the new root,
# which no reader could check, so a successful chroot marks the trace
# incomplete beside the log; a failed one changes nothing.
mkdir -p "$WORK/tracer-chroot/jail"
cat > "$WORK/tracer-chroot/chroot.c" <<'EOF'
#include <unistd.h>
int main(int argc, char **argv) {
  (void)argc;
  return chroot(argv[1]) == 0 ? 0 : 1;
}
EOF
gcc "$WORK/tracer-chroot/chroot.c" -o "$WORK/tracer-chroot/chroot"
if [[ "$(id -u)" != 0 ]]; then
  ( cd "$WORK/tracer-chroot" && VCACHE_TRACE_LOG="$WORK/tracer-chroot/failed.trace" \
    LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./chroot "$WORK/tracer-chroot/jail" )
  check "an unprivileged chroot fails as without the tracer" "$?" "1"
  check "and leaves no marker" \
    "$([[ -e "$WORK/tracer-chroot/failed.trace.incomplete" ]] && echo yes || echo no)" "no"
else
  skipped "root's chroot succeeds"
fi
if unshare -r true 2>/dev/null; then
  ( cd "$WORK/tracer-chroot" && unshare -r env VCACHE_TRACE_LOG="$WORK/tracer-chroot/done.trace" \
    LD_PRELOAD="$TOP/bin/vcache-fstrace.so" ./chroot "$WORK/tracer-chroot/jail" )
  check "a chroot in a user namespace succeeds under the tracer" "$?" "0"
  check "and leaves the marker beside the log" \
    "$([[ -e "$WORK/tracer-chroot/done.trace.incomplete" ]] && echo yes)" "yes"
else
  skipped "a successful chroot: unshare -r is not available"
fi

# glibc headers before 2.41 declare the path of statx and fstatat nonnull,
# though the kernel takes NULL with AT_EMPTY_PATH and Rust's File::metadata
# passes it. At -O2 the compiler then deletes the wrappers' NULL tests and the
# traced process segfaults (el10, glibc 2.39, gcc 14). The same prototypes
# forced onto this host's headers reproduce it.
mkdir -p "$WORK/tracer-nonnull"
cat > "$WORK/tracer-nonnull/nonnull.h" <<'EOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <sys/stat.h>
extern int statx(int dirfd, const char *path, int flags, unsigned int mask, struct statx *st)
    __attribute__((nonnull(2, 5)));
extern int fstatat(int dirfd, const char *path, struct stat *st, int flags)
    __attribute__((nonnull(2, 3)));
EOF
cat > "$WORK/tracer-nonnull/probe.c" <<'EOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <stddef.h>
#include <sys/stat.h>
int main(void) {
  int fd = open("/dev/null", O_RDONLY);
  struct statx sx;
  struct stat st;
  if (fd < 0) return 1;
  /* Newer kernels accept the NULL path; older ones refuse it. Either way the
     wrapper must not dereference it. */
  (void)statx(fd, NULL, AT_EMPTY_PATH, STATX_BASIC_STATS, &sx);
  (void)fstatat(fd, NULL, &st, AT_EMPTY_PATH);
  return 0;
}
EOF
gcc -std=c11 -O2 -fPIC -shared -Wall -Wextra -include "$WORK/tracer-nonnull/nonnull.h" \
  -o "$WORK/tracer-nonnull/fstrace-nonnull.so" "$TOP/src/trace/fstrace.c" -ldl
gcc "$WORK/tracer-nonnull/probe.c" -o "$WORK/tracer-nonnull/probe"
( cd "$WORK/tracer-nonnull" && VCACHE_TRACE_LOG="$WORK/tracer-nonnull/trace" \
  LD_PRELOAD="$WORK/tracer-nonnull/fstrace-nonnull.so" ./probe )
check "a NULL path with AT_EMPTY_PATH survives a tracer built against nonnull prototypes" "$?" "0"

make_link_project() {  # $1 = root, $2 = value returned by helper()
  mkdir -p "$1"
  cat > "$1/helper.c" <<EOF
int helper(void) { return $2; }
EOF
  cat > "$1/main.c" <<'EOF'
#include <stdio.h>
int helper(void);
int main(void) { printf("%d\n", helper()); return 0; }
EOF
  ( cd "$1" && gcc -c helper.c -o helper.o && gcc -c main.c -o main.o )
}

reset_cache
make_link_project "$WORK/link-one" 7
make_link_project "$WORK/a-considerably-longer-link-two" 7
for d in "$WORK/link-one" "$WORK/a-considerably-longer-link-two"; do
  ( cd "$d" && "$VCACHE" --vcache-root="$PWD=proj" \
      gcc -g -O2 helper.o main.o -o app ) 2>/dev/null
done
check "a link hits across checkouts" "$(hits)" "1"
check "and the binaries are byte-identical" \
  "$(cmp -s "$WORK/link-one/app" "$WORK/a-considerably-longer-link-two/app" \
     && echo same)" "same"
check "and the replayed binary runs" \
  "$("$WORK/a-considerably-longer-link-two/app")" "7"
check "and it is executable" \
  "$([[ -x "$WORK/a-considerably-longer-link-two/app" ]] && echo yes)" "yes"

# The property a positive-only cache cannot have. -lval resolves in late/ only
# because early/ does not contain it; installing a different library there must
# not be served the old entry.
reset_cache
mkdir -p "$WORK/ldsearch/early" "$WORK/ldsearch/late" "$WORK/ldsearch/proj"
( cd "$WORK/ldsearch/proj"
  cat > m.c <<'EOF'
#include <stdio.h>
int value(void);
int main(void) { printf("%d\n", value()); return 0; }
EOF
  printf 'int value(void){ return 111; }\n' > late.c
  printf 'int value(void){ return 999; }\n' > early.c
  gcc -c m.c -o m.o && gcc -c late.c -o late.o && gcc -c early.c -o early.o
  ar rcs "$WORK/ldsearch/late/libval.a" late.o
  ar rcs "$WORK/ldsearch/early-libval.a" early.o ) 2>/dev/null

link_val() {
  ( cd "$WORK/ldsearch/proj" && rm -f app && "$VCACHE" --vcache-root="$PWD=proj" \
      gcc m.o -L"$WORK/ldsearch/early" -L"$WORK/ldsearch/late" -lval -o app \
      && ./app ) 2>/dev/null
}
check "the first link resolves in the later -L directory" "$(link_val)" "111"
check "an unchanged repeat hits" "$(link_val >/dev/null; hits)" "1"
cp "$WORK/ldsearch/early-libval.a" "$WORK/ldsearch/early/libval.a"
check "a library appearing in an earlier -L directory is not served the old entry" \
  "$(link_val)" "999"
check "and that was a miss, not a hit" "$(misses)" "2"

# The link manifest has the same layering as the compile ones (section 14c): a
# disk copy can name only library states that have since changed, while S3
# holds the state a later link recorded. The lookup has to move on to S3's copy
# rather than miss. The objects are on the command line and so in the pre-key;
# only the library -lval resolves to varies between states.
#
# A link's output stays on the disk that linked it (a .linkout sidecar; S3
# carries only its digest), so S3's state can serve only where that file is
# present. Each runner below therefore starts from the baked disk plus the
# outputs an earlier link left on it: a disk whose manifest copy went stale
# while its outputs survived.
if command -v python3 >/dev/null 2>&1; then
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/s3-link-shadow"
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done

  ls_root="$WORK/link-shadow"
  mkdir -p "$ls_root/lib" "$ls_root/proj"
  ( cd "$ls_root/proj"
    cat > m.c <<'LSEOF'
#include <stdio.h>
int value(void);
int main(void) { printf("%d\n", value()); return 0; }
LSEOF
    gcc -c m.c -o m.o
    for v in 1 2 3; do
      printf 'int value(void){ return %s; }\n' "$v" > "v$v.c"
      gcc -c "v$v.c" -o "v$v.o" && ar rcs "$ls_root/libval-v$v.a" "v$v.o"
    done ) 2>/dev/null
  use_libval() { cp "$ls_root/libval-v$1.a" "$ls_root/lib/libval.a"; }
  # $1 cache dir, $2 log, $3 "s3" to add the S3 layer. Prints what the app says.
  link_shadow() {
    local s3_env=()
    if [[ "$3" == s3 ]]; then
      s3_env=(AWS_ACCESS_KEY_ID=AKIDEXAMPLE
              AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY
              VCACHE_S3_BUCKET=testbucket VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT"
              VCACHE_S3_PATH_STYLE=1 VCACHE_S3_REGION=us-east-1)
    fi
    ( cd "$ls_root/proj" && rm -f app && \
      env "${s3_env[@]}" VCACHE_DIR="$1" VCACHE_DAEMON=off VCACHE_LOG="$2" \
        "$VCACHE" --vcache-root="$PWD=proj" gcc m.o -L"$ls_root/lib" -lval -o app && \
      ./app ) 2>/dev/null
  }
  ls_stat() { VCACHE_DIR="$1" "$VCACHE" --show-stats | grep -F "$2" | awk '{print $NF}'; }
  fresh_from_bake() {  # $1 new cache dir; $2, if given, a cache whose outputs it keeps
    rm -rf "$1"
    cp -R "$ls_root/baked" "$1"
    if [[ -n "${2:-}" ]]; then
      ( cd "$2" && find . -name '*.linkout' -exec cp --parents {} "$1" \; )
    fi
    VCACHE_DIR="$1" "$VCACHE" --zero-stats >/dev/null  # the copy brings the bake's counts
  }

  # The bake: disk only, against the library as it was.
  use_libval 1
  link_shadow "$ls_root/baked" "$ls_root/bake.log" disk >/dev/null
  # The library changes; a runner with a fresh disk records the new state in S3.
  use_libval 2
  link_shadow "$ls_root/r1" "$ls_root/r1.log" s3 >/dev/null

  # A disk with the baked manifest and r1's output must find r1's state in S3.
  fresh_from_bake "$ls_root/r2" "$ls_root/r1"
  check "link: the stale disk copy sends the lookup on to S3" \
    "$(grep -c 'no state on disk holds; trying the copy on s3' \
        <(link_shadow "$ls_root/r2" "$ls_root/r2.log" s3 >/dev/null; cat "$ls_root/r2.log"))" "1"
  check "link: and the state recorded there is a hit" \
    "$(ls_stat "$ls_root/r2" 'cache miss')" "0"
  check "link: the binary it serves links the current library" \
    "$(link_shadow "$ls_root/r2" "$ls_root/r2b.log" s3)" "2"
  # That second link ran against the promoted disk copy.
  check "link: the promoted disk copy answers the next lookup" \
    "$(grep -c 'trying the copy on s3' "$ls_root/r2b.log")" "0"
  check "link: and serves it from disk" \
    "$(grep -c 'link hit on disk' "$ls_root/r2b.log")" "1"

  # A real miss from a baked disk must not drop the state S3 holds.
  use_libval 3
  fresh_from_bake "$ls_root/r3"
  check "link: a third library state is a miss" \
    "$(link_shadow "$ls_root/r3" "$ls_root/r3.log" s3; ls_stat "$ls_root/r3" 'cache miss')" \
    "$(printf '3\n1')"
  use_libval 2
  fresh_from_bake "$ls_root/r4" "$ls_root/r1"
  check "link: a miss in between kept the other state in S3" \
    "$(link_shadow "$ls_root/r4" "$ls_root/r4.log" s3; ls_stat "$ls_root/r4" 'cache miss')" \
    "$(printf '2\n0')"

  stop_s3
fi

# A changed input must not be served either, which the pre-key handles because
# the objects are named on the command line.
reset_cache
make_link_project "$WORK/link-changed" 1
( cd "$WORK/link-changed" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -o app ) 2>/dev/null
make_link_project "$WORK/link-changed" 2
( cd "$WORK/link-changed" && rm -f app && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -o app && ./app ) > "$WORK/changed.out" 2>/dev/null
check "a changed object is not served the old binary" \
  "$(cat "$WORK/changed.out")" "2"

# Flags whose output is not a function of the inputs, and shapes that belong to
# the compile path, must be declined rather than cached.
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Wl,--build-id=uuid -o app-uuid ) 2>/dev/null
check "--build-id=uuid is not cached" "$(uncacheable)" "1"
check "and the binary is still produced" \
  "$([[ -x "$WORK/link-one/app-uuid" ]] && echo yes)" "yes"

reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.c main.c -o app-src ) 2>/dev/null
check "compiling and linking in one step is not cached as a link" \
  "$(uncacheable)" "1"
check "and that binary is produced too" \
  "$([[ -x "$WORK/link-one/app-src" ]] && echo yes)" "yes"

# Without the tracer there is no absent set, so a hit cannot be shown to be
# sound. That must decline, not cache on trust.
reset_cache
( cd "$WORK/link-one" && VCACHE_TRACER=/nonexistent/tracer.so \
    "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-notrace ) 2>/dev/null
check "a missing tracer makes the link uncacheable" "$(uncacheable)" "1"
check "and the link still happens" \
  "$([[ -x "$WORK/link-one/app-notrace" ]] && echo yes)" "yes"

# A flag that makes the link write a second file: replaying the binary without
# it would look successful and leave the map file missing.
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Wl,-Map=link.map -o app-map ) 2>/dev/null
( cd "$WORK/link-one" && rm -f app-map link.map && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Wl,-Map=link.map -o app-map ) 2>/dev/null
check "a link with a map file hits" "$(hits)" "1"
check "and the map file is replayed, not silently skipped" \
  "$([[ -s "$WORK/link-one/link.map" ]] && echo yes)" "yes"

# The comma and -Xlinker spellings are equally real driver interfaces. Missing
# either output would let a hit return success while leaving a stale map behind.
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Wl,-Map,comma.map -o app-comma ) 2>/dev/null
( cd "$WORK/link-one" && rm -f app-comma comma.map && \
    "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Wl,-Map,comma.map -o app-comma ) 2>/dev/null
check "the comma-form map link hits" "$(hits)" "1"
check "and its map file is replayed" \
  "$([[ -s "$WORK/link-one/comma.map" ]] && echo yes)" "yes"

reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Xlinker -Map -Xlinker xlinker.map -o app-xlinker ) 2>/dev/null
( cd "$WORK/link-one" && rm -f app-xlinker xlinker.map && \
    "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -Xlinker -Map -Xlinker xlinker.map -o app-xlinker ) 2>/dev/null
check "the -Xlinker map link hits" "$(hits)" "1"
check "and its map file is replayed" \
  "$([[ -s "$WORK/link-one/xlinker.map" ]] && echo yes)" "yes"

# Out-of-band outputs still carry their digest in the checked blob. Corrupting
# the sidecar must be a miss, never a successful hit returning corrupt bytes.
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -o app-verified ) 2>/dev/null
sidecar=$(find "$VCACHE_DIR" -type f -name '*.linkout' -print -quit)
printf 'corrupt\n' > "$sidecar"
( cd "$WORK/link-one" && rm -f app-verified && \
    "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-verified ) 2>/dev/null
check "a corrupt link sidecar is not served as a hit" "$(hits)" "0"
check "and the real linker repairs it on a miss" \
  "$("$WORK/link-one/app-verified")" "7"

# Read-only applies to the sidecars written outside Storage::Put too.
reset_cache
( cd "$WORK/link-one" && VCACHE_READONLY=1 \
    "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-readonly ) 2>/dev/null
check "read-only link caching writes no sidecar" \
  "$(find "$VCACHE_DIR" -type f -name '*.linkout' 2>/dev/null | wc -l | tr -d " ")" "0"

# DiskStorage::Get refreshes only the entry, and eviction is oldest-mtime-first
# over every file in the shards. A hit that leaves the stored output's mtime
# alone lets a hot binary age out before the entry that names it.
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -o app-fresh ) 2>/dev/null
sidecar=$(find "$VCACHE_DIR" -type f -name '*.linkout' -print -quit)
touch -d @946684800 "$sidecar"
( cd "$WORK/link-one" && rm -f app-fresh && \
    "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-fresh ) 2>/dev/null
check "a link hit on an aged stored output" "$(hits)" "1"
check "refreshes the stored output's mtime" \
  "$([[ $(stat -c %Y "$sidecar") -gt 946684800 ]] && echo yes)" "yes"

# The stored output can be evicted or replaced between being verified and
# being published. A preload shim models a replacement right after vcache first
# reads it: every later open of a .linkout gets another binary. The hit must
# publish the bytes it verified, never the replacement.
make_link_project "$WORK/link-swap" 9
( cd "$WORK/link-swap" && gcc helper.o main.o -o replacement ) 2>/dev/null
cat > "$WORK/linkout-swap.c" <<'SWAPEOF'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static char replacement[4096];
static int linkout_opens;
__attribute__((constructor)) static void init(void) {
  const char *r = getenv("LINKOUT_REPLACEMENT");
  if (r != NULL) snprintf(replacement, sizeof replacement, "%s", r);
  /* RunLink declines a link under an inherited preload. */
  unsetenv("LD_PRELOAD");
}
static const char *swap(const char *path) {
  size_t n = strlen(path);
  if (n < 8 || strcmp(path + n - 8, ".linkout") != 0) return path;
  return linkout_opens++ == 0 ? path : replacement;
}
FILE *fopen(const char *path, const char *mode) {
  FILE *(*real)(const char *, const char *) = dlsym(RTLD_NEXT, "fopen");
  return real(swap(path), mode);
}
FILE *fopen64(const char *path, const char *mode) {
  FILE *(*real)(const char *, const char *) = dlsym(RTLD_NEXT, "fopen64");
  return real(swap(path), mode);
}
#define OPEN_SHIM(name)                                                 \
  int name(const char *path, int flags, ...) {                          \
    int mode = 0;                                                       \
    if (flags & (O_CREAT | O_TMPFILE)) {                                \
      va_list ap;                                                       \
      va_start(ap, flags);                                              \
      mode = va_arg(ap, int);                                           \
      va_end(ap);                                                       \
    }                                                                   \
    int (*real)(const char *, int, ...) = dlsym(RTLD_NEXT, #name);      \
    return real(swap(path), flags, mode);                               \
  }
OPEN_SHIM(open)
OPEN_SHIM(open64)
SWAPEOF
gcc -shared -fPIC "$WORK/linkout-swap.c" -o "$WORK/linkout-swap.so" -ldl
reset_cache
( cd "$WORK/link-one" && "$VCACHE" --vcache-root="$PWD=proj" \
    gcc helper.o main.o -o app-swap ) 2>/dev/null
( cd "$WORK/link-one" && rm -f app-swap && \
    LINKOUT_REPLACEMENT="$WORK/link-swap/replacement" \
    LD_PRELOAD="$WORK/linkout-swap.so" \
    "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-swap ) 2>/dev/null
check "a stored output replaced after its first read is a hit" "$(hits)" "1"
check "and publishes the verified binary, not the replacement" \
  "$("$WORK/link-one/app-swap")" "7"
check "and leaves no temp file beside the output" \
  "$(find "$WORK/link-one" -name '.vcache-tmp-*' | wc -l | tr -d ' ')" "0"

# The two guards that decide whether an entry is sound enough to store are
# worth breaking on purpose. A guard that has never been seen to fire is
# indistinguishable from one that cannot.
#
# Both are driven by a stub tracer, so what is under test is vcache's reaction
# to a degraded trace rather than the real tracer's behaviour.
if cc_stub=$(command -v gcc || command -v cc) && [[ -n "$cc_stub" ]]; then
  cat > "$WORK/stub-tracer.c" <<'STUBEOF'
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
__attribute__((constructor)) static void stub(void) {
  const char *log = getenv("VCACHE_TRACE_LOG");
  const char *mode = getenv("STUB_MODE");
  if (log == NULL || mode == NULL) return;
  if (strcmp(mode, "incomplete") == 0) {
    /* Write a trace that is otherwise complete and usable -- including a
       process record, so the empty-tools guard is not what rejects it -- and
       then raise the marker. The marker must be the only reason this is not
       stored, or the test proves nothing. */
    int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) {
      (void)!write(fd, "P\t/bin/sh\nR\t/etc/hostname\n", 27);
      close(fd);
    }
    char marker[4096];
    snprintf(marker, sizeof marker, "%s.incomplete", log);
    int mfd = open(marker, O_WRONLY | O_CREAT, 0600);
    if (mfd >= 0) close(mfd);
    return;
  }
  if (strcmp(mode, "lost-line") == 0) {
    /* A usable-looking trace that carries the line the tracer writes when it
       loses a record and cannot create the marker. */
    const char *text = "P\t/bin/sh\nR\t/etc/hostname\n!\n";
    int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { (void)!write(fd, text, strlen(text)); close(fd); }
    return;
  }
  if (strcmp(mode, "relative") == 0) {
    /* What a tracer from before records were absolute writes for a process
       that may have changed directory. */
    const char *text = "P\t/bin/sh\nR\tmain.c\n";
    int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { (void)!write(fd, text, strlen(text)); close(fd); }
    return;
  }
  if (strcmp(mode, "noprocs") == 0) {
    /* Reads, but never announces a process: the input set may be partial. */
    int fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd >= 0) { (void)!write(fd, "R\t/etc/hostname\n", 16); close(fd); }
  }
}
STUBEOF
  if "$cc_stub" -fPIC -shared -o "$WORK/stub-tracer.so" "$WORK/stub-tracer.c" 2>/dev/null; then
    reset_cache
    ( cd "$WORK/link-one" && STUB_MODE=incomplete VCACHE_TRACER="$WORK/stub-tracer.so" \
        "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-inc ) 2>/dev/null
    check "an incomplete trace is not stored" "$(disk_entries)" "0"
    check "and it is counted uncacheable, not silently dropped" "$(uncacheable)" "1"
    check "and the binary is still produced" \
      "$([[ -x "$WORK/link-one/app-inc" ]] && echo yes)" "yes"

    reset_cache
    ( cd "$WORK/link-one" && STUB_MODE=noprocs VCACHE_TRACER="$WORK/stub-tracer.so" \
        "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-np ) 2>/dev/null
    check "a trace naming no processes is not stored" "$(disk_entries)" "0"
    check "and that is counted uncacheable too" "$(uncacheable)" "1"

    reset_cache
    ( cd "$WORK/link-one" && STUB_MODE=lost-line VCACHE_TRACER="$WORK/stub-tracer.so" \
        VCACHE_LOG="$WORK/lost-line.log" \
        "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-lost ) 2>/dev/null
    check "a trace with the tracer's lost-record line is not stored" "$(disk_entries)" "0"
    check "and the link says the trace is unusable" \
      "$(grep -c 'link: no usable trace' "$WORK/lost-line.log")" "1"

    reset_cache
    ( cd "$WORK/link-one" && STUB_MODE=relative VCACHE_TRACER="$WORK/stub-tracer.so" \
        VCACHE_LOG="$WORK/relative-record.log" \
        "$VCACHE" --vcache-root="$PWD=proj" gcc helper.o main.o -o app-rel ) 2>/dev/null
    check "a trace with a relative record is not stored" "$(disk_entries)" "0"
    check "and the link says the trace is unusable" \
      "$(grep -c 'link: no usable trace' "$WORK/relative-record.log")" "1"
  else
    printf '  \033[33mSKIP\033[0m stub tracer would not compile\n'
  fi
fi

# The tracer observes a link; it is not part of it. Recording itself would make
# every rebuild of vcache invalidate every link entry, for a file that cannot
# affect the output -- and it would bite hardest while developing vcache, which
# is exactly when the cache is wanted.
tracer_so="$(dirname "$VCACHE")/vcache-fstrace.so"
if [[ -f "$tracer_so" ]]; then
  rm -f "$WORK/self-trace.log"
  ( cd "$WORK/link-one" && VCACHE_TRACE_LOG="$WORK/self-trace.log" \
      LD_PRELOAD="$tracer_so" gcc helper.o main.o -o app-self ) 2>/dev/null
  check "the tracer does not record itself as an input" \
    "$(grep -c 'vcache-fstrace' "$WORK/self-trace.log" || true)" "0"
  # ...but it must still record the libraries that are part of the linker: for
  # ld.bfd the implementation lives in libbfd, and libz/libzstd emit output
  # bytes for compressed debug sections.
  check "and it still records the other loaded libraries" \
    "$(awk -F'\t' '$1=="R"{print $2}' "$WORK/self-trace.log" |
       grep -cE '\.so($|\.)' | awk '{print ($1 > 0) ? "yes" : "no"}')" "yes"
fi

# Link caching is off unless asked for.
reset_cache
( cd "$WORK/link-one" && env -u VCACHE_LINK_CACHE "$VCACHE" \
    --vcache-root="$PWD=proj" gcc helper.o main.o -o app-off ) 2>/dev/null
check "link caching is off by default" "$(disk_entries)" "0"

unset VCACHE_LINK_CACHE
fi

# --------------------------------------------------------------------------
section "17. kbuild-shaped command lines"

# The Linux kernel never spells the dependency flags the way the driver does.
# Every compile it runs carries -Wp,-MMD,<file>, and the host tools it builds
# under tools/ add -Wp,-MT,<target> with both paths absolute. Treating -Wp, as
# one opaque flag put those paths in the cache key, which is enough on its own
# to stop two checkouts of the same tree ever sharing an entry.

reset_cache
for dir in "$WORK/kb-one" "$WORK/kb-two"; do
  mkdir -p "$dir/sub"
  printf '#include <h.h>\nint f(void){return X;}\n' > "$dir/sub/a.c"
  printf '#define X 1\n' > "$dir/sub/h.h"
done

( cd "$WORK/kb-one" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc \
    "-Wp,-MMD,$PWD/sub/.a.o.d" "-Wp,-MT,$PWD/sub/a.o" -I "$PWD/sub" \
    -c sub/a.c -o "$PWD/sub/a.o" )
check "a kbuild-shaped compile is cached" "$(misses)" "1"
check "and the dependency file is written" \
  "$([[ -s "$WORK/kb-one/sub/.a.o.d" ]] && echo yes)" "yes"

( cd "$WORK/kb-two" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc \
    "-Wp,-MMD,$PWD/sub/.a.o.d" "-Wp,-MT,$PWD/sub/a.o" -I "$PWD/sub" \
    -c sub/a.c -o "$PWD/sub/a.o" )
check "and the same compile in another directory hits" "$(hits)" "1"
check "with a byte-identical object" \
  "$(cmp -s "$WORK/kb-one/sub/a.o" "$WORK/kb-two/sub/a.o" && echo same)" "same"

# The depfile has to come back on the hit as well -- kbuild feeds it straight
# to fixdep, which fails outright if it is missing -- and it has to name paths
# in *this* tree, not the one the entry was stored from.
check "the dependency file is replayed on the hit" \
  "$([[ -s "$WORK/kb-two/sub/.a.o.d" ]] && echo yes)" "yes"
check "naming this tree's target" \
  "$(grep -cF "$WORK/kb-two/sub/a.o" "$WORK/kb-two/sub/.a.o.d")" "1"
check "and this tree's prerequisites" \
  "$(grep -cF "$WORK/kb-two/sub/h.h" "$WORK/kb-two/sub/.a.o.d")" "1"
check "with nothing left pointing at the other tree" \
  "$(grep -cF "$WORK/kb-one" "$WORK/kb-two/sub/.a.o.d")" "0"

# A compile that fails still owes a dependency file: gcc writes it during
# preprocessing, before the error, and kbuild feeds it to fixdep either way.
# The kernel's lib/test_fortify targets compile code that is meant not to
# build, so a missing .d there stops the build outright.
reset_cache
mkdir -p "$WORK/kb-fail"
printf '#include <stdlib.h>\nthis is not c;\n' > "$WORK/kb-fail/bad.c"
( cd "$WORK/kb-fail" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc \
    "-Wp,-MMD,$PWD/.bad.o.d" -c bad.c -o bad.o ) 2>/dev/null
check "a failed compile still reports the compiler's status" "$?" "1"
check "and still writes its dependency file" \
  "$([[ -s "$WORK/kb-fail/.bad.o.d" ]] && echo yes)" "yes"
check "but leaves no object behind" \
  "$([[ -e "$WORK/kb-fail/bad.o" ]] && echo yes || echo no)" "no"

# --------------------------------------------------------------------------
section "18. .incbin is not cached"

# .incbin tells the *assembler* to splice a file in verbatim. Neither its name
# nor its contents reach the preprocessed text, so two compilations that
# preprocess identically can legitimately owe different objects. The kernel
# relies on this -- kernel/kheaders.c embeds a tar of the tree's headers -- and
# caching it serves an object holding some other build's payload.

# The directive itself is portable; `.pushsection .rodata, "a"` is not -- that
# spelling is ELF's, and a Mach-O assembler rejects it. The decline is decided
# from the preprocessed text and has nothing platform-specific in it, and
# ContainsIncbin is covered by the unit tests everywhere, so skipping the
# end-to-end case off ELF loses nothing that is not checked elsewhere.
if [[ "$(uname -s)" != Linux ]]; then
  printf '  \033[33mSKIP\033[0m .incbin end-to-end needs ELF section syntax\n'
else

reset_cache
mkdir -p "$WORK/incbin"
printf 'payload-one' > "$WORK/incbin/payload.bin"
cat > "$WORK/incbin/e.c" <<'INCBIN_EOF'
asm("  .pushsection .rodata, \"a\"\n"
    "  .globl blob\n"
    "blob:\n"
    "  .incbin \"payload.bin\"\n"
    "  .popsection\n");
extern char blob[];
char* get(void) { return blob; }
INCBIN_EOF

( cd "$WORK/incbin" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc -c e.c -o e.o )
check ".incbin is declined" "$(uncacheable)" "1"
check "and nothing is stored for it" "$(disk_entries)" "0"

# The point of declining it: change only the payload, which the preprocessed
# text cannot see, and the object must still follow.
printf 'payload-two' > "$WORK/incbin/payload.bin"
( cd "$WORK/incbin" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc -c e.c -o e.o )
check "a changed payload is picked up" \
  "$(strings "$WORK/incbin/e.o" | grep -c 'payload-two')" "1"
check "and the stale one is gone" \
  "$(strings "$WORK/incbin/e.o" | grep -c 'payload-one')" "0"

# The same source without the directive caches normally, so the check above is
# about .incbin and not about this file being unusual.
reset_cache
printf 'int g(void){return 2;}\n' > "$WORK/incbin/p.c"
( cd "$WORK/incbin" && VCACHE_ROOTS="$PWD=proj" "$VCACHE" gcc -c p.c -o p.o )
check "a file without .incbin is still cached" "$(misses)" "1"
check "and is not counted uncacheable" "$(uncacheable)" "0"

fi

# --------------------------------------------------------------------------
section "precompiled headers"

# A precompiled header records the absolute path of every input and refuses to
# load where one is missing, so building one is cached only at the same paths:
# a rebuild of the same tree hits, another tree does not. Using one is cacheable
# while the preprocessed text still expands the header, which each compiler
# block below pins down.
make_pch_tree() {
  mkdir -p "$1"
  printf '#define FOO 1\nstruct S { int x; };\n' > "$1/h.h"
  printf 'int f() { S s = {FOO}; return s.x; }\n' > "$1/main.cc"
}

if command -v clang++ >/dev/null 2>&1; then
  # clang rejects a PCH built at another -O level, so both steps pass -O2.
  clang_pch_build() {
    local dir="$1"
    shift
    ( cd "$dir" && VCACHE_ROOTS="$dir=proj" "$VCACHE" clang++ -O2 -x c++-header -c h.h \
        -Xclang -emit-pch -Xclang -fno-pch-timestamp "$@" -o h.pch ) 2>/dev/null
  }
  # Compiled without vcache, so the object can only come from loading the PCH.
  clang_pch_consumer() {
    ( cd "$1" && clang++ -O2 -Werror=invalid-pch -c -Xclang -include-pch -Xclang h.pch \
        main.cc -o "$2" ) 2>/dev/null
  }

  reset_cache
  make_pch_tree "$WORK/pch-clang-a"
  make_pch_tree "$WORK/pch-clang-b"
  pa="$WORK/pch-clang-a"
  pb="$WORK/pch-clang-b"
  clang_pch_build "$pa"
  check "clang PCH generation is cached" "$(misses)/$(uncacheable)" "1/0"
  check "and the PCH is written" "$([[ -s "$pa/h.pch" ]] && echo yes)" "yes"
  check ".vcache-key holds the PCH's identity" \
    "$(grep -cxE '[0-9a-f]{64}' "$pa/h.pch.vcache-key" 2>/dev/null)" "1"
  pch_key_built="$(cat "$pa/h.pch.vcache-key" 2>/dev/null)"
  clang_pch_consumer "$pa" fresh.o
  mv "$pa/h.pch" "$pa/built.pch"

  clang_pch_build "$pa"
  check "a rebuild in the same directory hits" "$(hits)/$(misses)" "1/1"
  if clang_pch_consumer "$pa" restored.o; then
    ok "clang accepts the restored PCH under -Werror=invalid-pch"
  else
    bad "clang accepts the restored PCH under -Werror=invalid-pch"
  fi
  if [[ -s "$pa/fresh.o" ]] && cmp -s "$pa/fresh.o" "$pa/restored.o"; then
    ok "and the consumer's object equals the one built with the fresh PCH"
  else
    bad "and the consumer's object equals the one built with the fresh PCH"
  fi
  check ".vcache-key is the same after the hit" \
    "$(cat "$pa/h.pch.vcache-key" 2>/dev/null)" "$pch_key_built"

  # The PCH from tree A names A's headers; clang would refuse it in B.
  clang_pch_build "$pb"
  check "a PCH built in another directory is not served to it" "$(misses)/$(hits)" "2/1"
  # The entry is B's own, but the identity carries no paths, so B's consumers
  # share A's manifest states.
  check "and B's .vcache-key equals A's" \
    "$([[ -s "$pb/h.pch.vcache-key" && "$(cat "$pb/h.pch.vcache-key")" == "$pch_key_built" ]] \
       && echo yes)" "yes"
  pch_key_b="$(cat "$pb/h.pch.vcache-key" 2>/dev/null)"
  clang_pch_build "$pb" -DEXTRA=1
  check ".vcache-key changes when the -D set changes" \
    "$([[ -s "$pb/h.pch.vcache-key" && "$(cat "$pb/h.pch.vcache-key")" != "$pch_key_b" ]] \
       && echo yes)" "yes"

  # The PCH carries the header's macros to its consumers. An edit to a #define
  # that keeps the file's size passes clang's check on the old PCH, so only the
  # key can tell the two apart.
  misses_before=$(misses)
  printf '#define FOO 2\nstruct S { int x; };\n' > "$pb/h.h"
  clang_pch_build "$pb"
  check "a header that only changes a macro is a new PCH key" \
    "$(misses)" "$((misses_before + 1))"
  printf '#define FOO 1\nstruct S { int x; };\n' > "$pb/h.h"
  clang_pch_build "$pb"

  # Without -fno-pch-timestamp the PCH holds the headers' mtimes, and clang
  # refuses a restored copy once one of them has been touched.
  ( cd "$pb" && VCACHE_ROOTS="$pb=proj" \
      "$VCACHE" clang++ -O2 -x c++-header -c h.h -Xclang -emit-pch -o ts.pch ) 2>/dev/null
  check "a clang PCH with timestamps is declined" "$(stat_of 'pch timestamps')" "1"
  check "and is still written, without a .vcache-key" \
    "$([[ -s "$pb/ts.pch" && ! -e "$pb/ts.pch.vcache-key" ]] && echo yes)" "yes"

  # A failed build leaves the old PCH in place; its key must not outlive it.
  cp "$pb/h.pch" "$pb/ok.pch"
  cp "$pb/h.pch.vcache-key" "$pb/ok.pch.vcache-key"
  printf 'struct {\n' > "$pb/bad.h"
  ( cd "$pb" && VCACHE_ROOTS="$pb=proj" "$VCACHE" clang++ -O2 -x c++-header -c bad.h \
      -Xclang -emit-pch -Xclang -fno-pch-timestamp -o ok.pch ) 2>/dev/null
  check "a failed PCH build leaves no .vcache-key" \
    "$([[ -s "$pb/ok.pch" && ! -e "$pb/ok.pch.vcache-key" ]] && echo yes)" "yes"

  reset_cache
  # clang -E re-emits the PCH's header text, so the key covers the header even
  # though the .pch bytes never reach it.
  for d in "$pa" "$pb"; do
    ( cd "$d" && VCACHE_ROOTS="$d=proj" "$VCACHE" clang++ -O2 -c \
        -Xclang -include-pch -Xclang "$d/h.pch" main.cc -o main.o ) 2>/dev/null
  done
  check "a compile using the PCH is cached" "$(misses)" "1"
  check "and hits from another directory" "$(hits)" "1"
  if cmp -s "$pa/main.o" "$pb/main.o"; then
    ok "PCH objects are byte-identical across directories"
  else
    bad "PCH objects are byte-identical across directories"
  fi

  # The driver spelling takes its value as a separate argument, which must not
  # be read as a second input file.
  for d in "$pa" "$pb"; do
    ( cd "$d" && VCACHE_ROOTS="$d=proj" "$VCACHE" clang++ -O2 -c \
        -include-pch "$d/h.pch" main.cc -o driver.o ) 2>/dev/null
  done
  check "the driver's -include-pch spelling is cached too" "$(uncacheable)" "0"
  check "and hits from another directory" "$(hits)" "2"

  # An edited header leaves the PCH stale: clang refuses it, so vcache must not
  # answer from an entry either.
  hits_before=$(hits)
  printf '#define FOO 1\nstruct S { int x; int y; };\n' > "$pa/h.h"
  if ( cd "$pa" && VCACHE_ROOTS="$pa=proj" "$VCACHE" clang++ -O2 -c \
         -Xclang -include-pch -Xclang "$pa/h.pch" main.cc -o stale.o ) 2>/dev/null; then
    bad "a stale PCH still fails the compile"
  else
    ok "a stale PCH still fails the compile"
  fi
  check "and is not answered from the cache" "$(hits)" "$hits_before"
  clang_pch_build "$pa"
  check ".vcache-key changes when a header the PCH includes changes" \
    "$([[ -s "$pa/h.pch.vcache-key" && "$(cat "$pa/h.pch.vcache-key")" != "$pch_key_built" ]] \
       && echo yes)" "yes"
  misses_before=$(misses)
  ( cd "$pa" && VCACHE_ROOTS="$pa=proj" "$VCACHE" clang++ -O2 -c \
      -Xclang -include-pch -Xclang "$pa/h.pch" main.cc -o main.o ) 2>/dev/null
  check "a rebuilt PCH for the edited header is a new key" \
    "$(misses)" "$((misses_before + 1))"
else
  skipped "clang++ is not installed"
fi

if command -v g++ >/dev/null 2>&1 && ! g++ --version 2>/dev/null | head -1 | grep -qi clang; then
  gcc_pch_build() {
    ( cd "$1" && VCACHE_ROOTS="$1=proj" \
        "$VCACHE" g++ -O2 -x c++-header -c h.h -o h.h.gch ) 2>/dev/null
  }
  gcc_picks_up_gch() {
    (cd "$1" && g++ -O2 -H -c -include h.h main.cc -o /dev/null 2>&1 | grep -c '^! .*h\.h\.gch')
  }

  reset_cache
  make_pch_tree "$WORK/pch-gcc-a"
  make_pch_tree "$WORK/pch-gcc-b"
  pg="$WORK/pch-gcc-a"
  gcc_pch_build "$pg"
  check "gcc .gch generation is cached" "$(misses)/$(uncacheable)" "1/0"
  check "and .vcache-key holds its identity" \
    "$(grep -cxE '[0-9a-f]{64}' "$pg/h.h.gch.vcache-key" 2>/dev/null)" "1"
  # Without this the checks below would pass on a textual include alone.
  check "and gcc picks the .gch up" "$(gcc_picks_up_gch "$pg")" "1"

  mv "$pg/h.h.gch" "$pg/built.gch"
  gcc_pch_build "$pg"
  check "a rebuild in the same directory hits" "$(hits)/$(misses)" "1/1"
  check "gcc picks the restored .gch up" "$(gcc_picks_up_gch "$pg")" "1"
  if ( cd "$pg" && g++ -O2 -c -include h.h main.cc -o restored.o ) 2>/dev/null \
       && [[ -s "$pg/restored.o" ]]; then
    ok "and the consumer compiles"
  else
    bad "and the consumer compiles"
  fi
  gcc_pch_build "$WORK/pch-gcc-b"
  check "a .gch built in another directory is not served to it" "$(misses)/$(hits)" "2/1"
  # gcc never checks a .gch against its header, so a macro edit must change the key.
  printf '#define FOO 2\nstruct S { int x; };\n' > "$WORK/pch-gcc-b/h.h"
  gcc_pch_build "$WORK/pch-gcc-b"
  check "a header that only changes a macro is a new .gch key" "$(misses)" "3"
  printf '#define FOO 1\nstruct S { int x; };\n' > "$WORK/pch-gcc-b/h.h"
  gcc_pch_build "$WORK/pch-gcc-b"

  reset_cache
  # gcc -E expands the header textually even when a valid .gch sits beside it.
  for d in "$WORK/pch-gcc-a" "$WORK/pch-gcc-b"; do
    ( cd "$d" && VCACHE_ROOTS="$d=proj" \
        "$VCACHE" g++ -O2 -c -include h.h main.cc -o main.o ) 2>/dev/null
  done
  check "a compile using the .gch is cached" "$(misses)" "1"
  check "and hits from another directory" "$(hits)" "1"
  if cmp -s "$WORK/pch-gcc-a/main.o" "$WORK/pch-gcc-b/main.o"; then
    ok ".gch objects are byte-identical across directories"
  else
    bad ".gch objects are byte-identical across directories"
  fi

  # -fpch-preprocess leaves only a pragma naming the .gch, so two different
  # .gch files would preprocess identically.
  if ( cd "$pg" && VCACHE_ROOTS="$pg=proj" "$VCACHE" g++ -O2 -c -fpch-preprocess \
         -include h.h main.cc -o pp.o ) 2>/dev/null && [[ -s "$pg/pp.o" ]]; then
    ok "-fpch-preprocess still compiles"
  else
    bad "-fpch-preprocess still compiles"
  fi
  check "and is declined" "$(uncacheable)" "1"
else
  skipped "g++ is not installed, or is clang"
fi

# --------------------------------------------------------------------------
section "19. C/C++ manifest mode"

check "manifest mode is off by default" \
  "$(env -u VCACHE_CXX_MANIFEST "$VCACHE" --show-config | grep -c 'c/c++ manifest: *off')" "1"
# By default a header created earlier on the include path is seen: the
# preprocessor runs on every lookup.
reset_cache
mkdir -p "$WORK/mf-shadow/a" "$WORK/mf-shadow/b"
printf 'int from_b(void);\n' > "$WORK/mf-shadow/b/h.h"
printf '#include "h.h"\nint s(void) { return 0; }\n' > "$WORK/mf-shadow/s.c"
( cd "$WORK/mf-shadow" && env -u VCACHE_CXX_MANIFEST "$VCACHE" gcc -O2 -Ia -Ib -c s.c -o s.o ) 2>/dev/null
printf '#define SHADOWED 1\nint from_a(void) { return SHADOWED; }\n' > "$WORK/mf-shadow/a/h.h"
( cd "$WORK/mf-shadow" && env -u VCACHE_CXX_MANIFEST "$VCACHE" gcc -O2 -Ia -Ib -c s.c -o s.o ) 2>/dev/null
check "by default a header created earlier on the include path misses" "$(misses)" "2"
check "and the object has the new header's code" \
  "$(nm "$WORK/mf-shadow/s.o" 2>/dev/null | grep -c 'from_a')" "1"

# It is opt-in; this section turns it on.
export VCACHE_CXX_MANIFEST=1

# A compile first looks up a manifest keyed on what is known before the
# preprocessor runs. A state whose recorded files all still hash the same names
# the result key, and the preprocessor never runs.
manifest_hits() { stat_of "manifest hits"; }
mf_log() { local f="$WORK/mf-$1.log"; rm -f "$f"; printf '%s' "$f"; }
mf_tree() {  # $1 dir
  mkdir -p "$1/src" "$1/inc"
  printf '#pragma once\nenum { kBase = 1 };\n' > "$1/inc/base.h"
  printf '#pragma once\n#include "base.h"\nint mid(void);\n' > "$1/inc/mid.h"
  printf '#include "mid.h"\nint mid(void) { return kBase; }\n' > "$1/src/top.c"
}
mf_compile() {  # $1 dir, $2 log, then extra arguments
  local dir=$1 log=$2; shift 2
  ( cd "$dir" && VCACHE_ROOTS="$dir=proj" VCACHE_LOG="$log" \
      "$VCACHE" gcc -O2 -I inc "$@" -c src/top.c -o top.o ) 2>/dev/null
}

reset_cache
mf_tree "$WORK/mf-a"
l=$(mf_log 1); mf_compile "$WORK/mf-a" "$l" -MD -MF top.d
check "the first compile misses" "$(misses)" "1"
check "and records a manifest state" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
rm -f "$WORK/mf-a/top.d"
l=$(mf_log 2); mf_compile "$WORK/mf-a" "$l" -MD -MF top.d
check "an unchanged compile hits" "$(hits)" "1"
check "through the manifest" "$(manifest_hits)" "1"
check "the hit names the manifest and says the preprocessor was skipped" \
  "$(grep -cE 'cxx manifest hit on disk: [0-9a-f]{16} state 1 of 1; preprocessor skipped' "$l")" "1"
check "and no preprocessor ran" "$(grep -c '\] preprocess: ' "$l" || true)" "0"
check "the depfile is still written" "$(grep -c 'inc/base.h' "$WORK/mf-a/top.d")" "1"

echo 'enum { kExtra = 2 };' >> "$WORK/mf-a/inc/base.h"
l=$(mf_log 3); mf_compile "$WORK/mf-a" "$l" -MD -MF top.d
check "editing an indirect header misses" "$(misses)" "2"
check "because the state no longer matches" "$(grep -c 'rejected: .*inc/base.h changed' "$l")" "1"
mf_compile "$WORK/mf-a" "$(mf_log 4)" -MD -MF top.d
check "the next compile hits through the manifest again" "$(manifest_hits)" "2"
sed_inplace '$ d' "$WORK/mf-a/inc/base.h"
l=$(mf_log 5); mf_compile "$WORK/mf-a" "$l" -MD -MF top.d
check "restoring the header hits the first state" "$(manifest_hits)" "3"
check "which is the second of two" "$(grep -c 'state 2 of 2; preprocessor skipped' "$l")" "1"

# -MMD leaves system headers out of the compile's depfile, so the state comes
# from the preprocessor run's own, which names them.
for cc in gcc clang; do
  if ! command -v "$cc" >/dev/null 2>&1; then
    skipped "$cc: not installed"
    continue
  fi
  for trace in 1 0; do
    how="$cc -MMD, trace=$trace"
    m="$WORK/mf-mmd-$cc-$trace"
    mkdir -p "$m/sys" "$m/inc"
    printf 'enum { kSys = 1 };\n' > "$m/sys/sys.h"
    printf '#include <sys.h>\n' > "$m/inc/own.h"
    printf '#include "own.h"\nint v(void) { return kSys; }\n' > "$m/t.c"
    mmd() {  # $1 log
      ( cd "$m" && VCACHE_ROOTS="$m=proj" VCACHE_LOG="$1" VCACHE_CXX_MANIFEST_TRACE=$trace \
          "$VCACHE" "$cc" -O2 -isystem sys -I inc "-Wp,-MMD,t.d" -c t.c -o t.o ) 2>/dev/null
    }
    reset_cache
    mmd "$(mf_log mmd1)"
    rm -f "$m/t.d"
    l=$(mf_log mmd2); mmd "$l"
    check "$how: hits through the manifest" "$(manifest_hits)" "1"
    check "$how: and no preprocessor ran" "$(grep -c '\] preprocess: ' "$l" || true)" "0"
    check "$how: the depfile names the project's header" "$(grep -c 'inc/own.h' "$m/t.d")" "1"
    check "$how: and still not the system one" "$(grep -c 'sys/sys.h' "$m/t.d" || true)" "0"
    printf 'enum { kSys = 2 };\n' > "$m/sys/sys.h"
    l=$(mf_log mmd3); mmd "$l"
    check "$how: a system header edited misses" "$(misses)" "2"
    check "$how: because the state names it" "$(grep -c 'rejected: .*sys/sys.h changed' "$l")" "1"
    printf 'const char *s = __TIME__;\nenum { kSys = 3 };\n' > "$m/sys/sys.h"
    l=$(mf_log mmd4); mmd "$l"
    check "$how: a time macro in a system header is not recorded" \
      "$(grep -c 'not recording: .*sys/sys.h uses __TIME__' "$l")" "1"
  done
done

# Another worktree, named by its own root, verifies its own copies of the
# files. Absolute joined -I paths are what CMake writes.
reset_cache
for t in mf-x mf-y; do mf_tree "$WORK/$t"; mkdir -p "$WORK/$t/build"; done
mf_abs() {  # $1 tree, $2 log
  ( cd "$1/build" && VCACHE_ROOTS="$1=proj" VCACHE_LOG="$2" \
      "$VCACHE" gcc -g -O2 "-I$1/inc" -MD -MT top.o -MF top.d -c "$1/src/top.c" -o top.o ) \
    2>/dev/null
}
mf_abs "$WORK/mf-x" "$(mf_log x)"
l=$(mf_log y); mf_abs "$WORK/mf-y" "$l"
check "another worktree hits through the manifest" "$(manifest_hits)" "1"
check "the objects are byte-identical" \
  "$(cmp -s "$WORK/mf-x/build/top.o" "$WORK/mf-y/build/top.o" && echo same)" "same"
check "the replayed depfile names this worktree's headers" \
  "$(grep -c "$WORK/mf-y/inc/base.h" "$WORK/mf-y/build/top.d")" "1"
check "and not the other's" "$(grep -c "mf-x" "$WORK/mf-y/build/top.d" || true)" "0"
printf '#pragma once\nenum { kBase = 3 };\n' > "$WORK/mf-y/inc/base.h"
mf_abs "$WORK/mf-y" "$(mf_log y2)"
check "a header edited in that worktree misses there" "$(misses)" "2"

# Both modes store under the preprocessor key, so each finds the other's entry.
reset_cache
mf_compile "$WORK/mf-x" "$(mf_log m1)"
l=$(mf_log m2)
( cd "$WORK/mf-x" && VCACHE_CXX_MANIFEST=0 VCACHE_ROOTS="$WORK/mf-x=proj" VCACHE_LOG="$l" \
    "$VCACHE" gcc -O2 -I inc -c src/top.c -o top.o ) 2>/dev/null
check "preprocessor mode hits an entry manifest mode stored" "$(hits)" "1"
check "and never looks at a manifest" "$(grep -c 'cxx manifest' "$l" || true)" "0"
reset_cache
( cd "$WORK/mf-x" && VCACHE_CXX_MANIFEST=0 VCACHE_ROOTS="$WORK/mf-x=proj" \
    "$VCACHE" gcc -O2 -I inc -c src/top.c -o top.o ) 2>/dev/null
l=$(mf_log m4); mf_compile "$WORK/mf-x" "$l"
check "manifest mode hits an entry preprocessor mode stored" "$(hits)" "1"
check "through the preprocessor, with no manifest stored yet" \
  "$(grep -c 'cxx manifest: none stored' "$l")" "1"
check "VCACHE_CXX_MANIFEST=0 shows in --show-config" \
  "$(VCACHE_CXX_MANIFEST=0 "$VCACHE" --show-config | grep -c 'c/c++ manifest: *off')" "1"

# A compile without dependency flags asks for a depfile itself. -MD adds no
# byte to the object, which is checked against the compiler run directly.
mkdir -p "$WORK/mf-plain"
printf '#define SEVEN 7\n' > "$WORK/mf-plain/h.h"
printf '#include "h.h"\nint seven(void) { return SEVEN; }\n' > "$WORK/mf-plain/t.c"
for cc in gcc clang; do
  if ! command -v "$cc" >/dev/null 2>&1; then
    skipped "$cc: not installed"
    continue
  fi
  reset_cache
  rm -f "$WORK/mf-plain/"*.o "$WORK/mf-plain/"*.d
  l=$(mf_log "plain-$cc")
  ( cd "$WORK/mf-plain" && VCACHE_MAP_CWD=0 VCACHE_LOG="$l" \
      "$VCACHE" "$cc" -g -O2 -c t.c -o v.o ) 2>/dev/null
  ( cd "$WORK/mf-plain" && "$cc" -g -O2 -c t.c -o p.o ) 2>/dev/null
  check "$cc: a compile without -MD records a manifest state" \
    "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  check "$cc: from a depfile vcache asked for" \
    "$(grep -cE '\] compile: .* -MD .*-MF [^ ]*/manifest\.d' "$l")" "1"
  check "$cc: the object equals one compiled without vcache" \
    "$(cmp -s "$WORK/mf-plain/v.o" "$WORK/mf-plain/p.o" && echo same)" "same"
  check "$cc: and no depfile is left in the tree" \
    "$(find "$WORK/mf-plain" -name '*.d' | wc -l | tr -d ' ')" "0"
  ( cd "$WORK/mf-plain" && VCACHE_MAP_CWD=0 "$VCACHE" "$cc" -g -O2 -c t.c -o v.o ) 2>/dev/null
  check "$cc: the next compile hits through the manifest" "$(manifest_hits)" "1"
done

# __TIME__ and friends expand differently on every run while the file hashes
# the same, so a file using one keeps the compile in preprocessor mode.
mkdir -p "$WORK/mf-time"
printf 'const char* built(void) { return __TIME__; }\n' > "$WORK/mf-time/src.c"
printf '#define STAMP __DATE__\n' > "$WORK/mf-time/stamp.h"
printf '#include "stamp.h"\nconst char* day(void) { return STAMP; }\n' > "$WORK/mf-time/hdr.c"
for f in src hdr; do
  reset_cache
  l=$(mf_log "time-$f-1")
  ( cd "$WORK/mf-time" && VCACHE_LOG="$l" "$VCACHE" gcc -O2 -c "$f.c" -o "$f.o" ) 2>/dev/null
  check "$f.c: a time macro records no manifest state" \
    "$(grep -cE 'cxx manifest: not recording: .* uses __(TIME|DATE)__' "$l")" "1"
  l=$(mf_log "time-$f-2")
  ( cd "$WORK/mf-time" && VCACHE_LOG="$l" "$VCACHE" gcc -O2 -c "$f.c" -o "$f.o" ) 2>/dev/null
  check "$f.c: the next compile never takes the manifest path" "$(manifest_hits)" "0"
  check "$f.c: it runs the preprocessor" "$(grep -c '\] preprocess: ' "$l")" "1"
done

# gcc uses a .gch beside a header an #include names and lists neither in the
# depfile. The trace sees it open the .gch, and probe for one that is not there
# yet; a state recorded from the depfile alone is not recorded beside one.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  sp="$WORK/mf-stray"
  mkdir -p "$sp"
  printf '#define V 1\n' > "$sp/pch.h"
  printf '#include "pch.h"\nint v = V;\n' > "$sp/main.c"
  ( cd "$sp" && gcc -O2 -x c-header -c pch.h -o pch.h.gch )
  mf_stray() {  # $1 log, then variables
    local log=$1; shift
    ( cd "$sp" && env "$@" VCACHE_MAP_CWD=0 VCACHE_LOG="$log" \
        "$VCACHE" gcc -O2 -c main.c -o m.o ) 2>/dev/null
  }
  l=$(mf_log stray0); mf_stray "$l" VCACHE_CXX_MANIFEST_TRACE=0
  check "without the trace, a .gch an #include can reach records no manifest state" \
    "$(grep -c 'not recording: gcc could have used .*pch\.h\.gch' "$l")" "1"
  reset_cache
  l=$(mf_log stray1); mf_stray "$l"
  check "with the trace, a compile that uses a .gch records a manifest state" \
    "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  printf '#define V 2\n' > "$sp/pch.h"
  ( cd "$sp" && gcc -O2 -x c-header -c pch.h -o pch.h.gch )
  mf_stray "$(mf_log stray2)"
  ( cd "$sp" && gcc -O2 -c main.c -o plain.o ) 2>/dev/null
  check "so the object follows the rebuilt .gch" \
    "$(cmp -s "$sp/m.o" "$sp/plain.o" && echo same)" "same"

  # A .gch that appears after the state was recorded is one gcc probed for.
  # The trace must reject the old state before the PCH-aware preprocessor
  # can derive the key for the new .gch.
  reset_cache
  rm -f "$sp/pch.h.gch"
  mf_stray "$(mf_log stray3)"
  mf_stray "$(mf_log stray4)"
  check "without a .gch the compile hits through the manifest" "$(manifest_hits)" "1"
  ( cd "$sp" && gcc -O2 -x c-header -c pch.h -o pch.h.gch )
  l=$(mf_log stray5); mf_stray "$l"
  check "a .gch that appears beside the header misses the manifest" \
    "$(grep -c 'rejected: .*/pch\.h\.gch exists now' "$l")" "1"
  check "and runs the preprocessor" "$(grep -c '\] preprocess: ' "$l")" "1"
else
  skipped "stray .gch: gcc is not installed, or is clang"
fi

if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  (
    FAIL=0
    export VCACHE_DAEMON=off
    for manifest in 0 1; do
      export VCACHE_CXX_MANIFEST=$manifest
      reset_cache
      root="$WORK/unkeyed-$manifest"
      mkdir -p "$root/inc"
      printf '#define VALUE 1\n' > "$root/inc/value.h"
      printf '#include <value.h>\nint value = VALUE;\n' > "$root/main.c"
      ( cd "$root" && "$VCACHE" gcc -O2 -I inc -c main.c -o m.o )
      for value in 2 3; do
        printf '#define VALUE %s\n' "$value" > "$root/inc/value.h"
        ( cd "$root" && gcc -O2 -x c-header inc/value.h -o inc/value.h.gch )
        printf '#define VALUE 1\n' > "$root/inc/value.h"
        ( cd "$root" && "$VCACHE" gcc -O2 -I inc -c main.c -o m.o && \
            gcc -O2 -I inc -c main.c -o plain.o )
        check "manifest=$manifest follows PCH value $value despite unchanged header" \
          "$(cmp -s "$root/m.o" "$root/plain.o" && echo same)" "same"
      done
    done
    [[ "$FAIL" == 0 ]]
  ) && ok "unkeyed PCH cache keys" || bad "unkeyed PCH cache keys"
fi

if command -v gcc >/dev/null 2>&1 && ! cc_is_clang && [[ $(uname -s) == Linux ]]; then
  (
    FAIL=0
    export VCACHE_DAEMON=off VCACHE_CXX_MANIFEST=0
    reset_cache
    root="$WORK/pch-incbin"
    mkdir -p "$root"
    cd "$root" || exit 1
    cat > pch.h <<'EOF'
__asm__(".incbin \"payload.bin\"");
EOF
    printf '#include "pch.h"\nint value = 1;\n' > main.c
    printf 'one' > payload.bin
    gcc -x c-header pch.h -o pch.h.gch
    "$VCACHE" gcc -c main.c -o first.o
    printf 'two' > payload.bin
    "$VCACHE" gcc -c main.c -o second.o
    gcc -c main.c -o plain.o
    check "PCH .incbin follows the changed assembler input" \
      "$(cmp -s second.o plain.o && echo same)" "same"
    [[ "$FAIL" == 0 ]]
  ) && ok "PCH assembler inputs" || bad "PCH assembler inputs"
fi

# Two compiles of one source with different headers write one manifest. The
# paused store must keep the state the other worktree wrote while it waited.
reset_cache
mf_cw() {  # $1 dir, $2 header value
  mkdir -p "$1"
  printf '#include "x.h"\nint v = V;\n' > "$1/main.c"
  printf '#define V %s\n' "$2" > "$1/x.h"
}
mf_cw "$WORK/mfc-a" 1
mf_cw "$WORK/mfc-b" 2
mf_cw "$WORK/mfc-c" 3
mf_cw_compile() {  # $1 dir, $2 log
  ( cd "$1" && VCACHE_ROOTS="$1=proj" VCACHE_LOG="$2" \
      "$VCACHE" gcc -O2 -MD -MF main.d -c main.c -o main.o ) >/dev/null 2>&1
}
mf_cw_compile "$WORK/mfc-a" "$(mf_log cw-a)"
fifo="$WORK/mf-pause.fifo"
rm -f "$fifo"
mkfifo "$fifo"
cblog=$(mf_log cw-b)
( cd "$WORK/mfc-b" && VCACHE_ROOTS="$WORK/mfc-b=proj" VCACHE_LOG="$cblog" \
    VCACHE_TEST_PAUSE_BEFORE_MANIFEST_PUT="$fifo" \
    "$VCACHE" gcc -O2 -MD -MF main.d -c main.c -o main.o ) >/dev/null 2>&1 &
cbpid=$!
cwaiting=0
for _ in $(seq 1 200); do
  if grep -q 'manifest: waiting before put' "$cblog" 2>/dev/null; then cwaiting=1; break; fi
  if ! kill -0 "$cbpid" 2>/dev/null; then break; fi
  sleep 0.05
done
check "the second manifest store waits" "$cwaiting" "1"
if [[ "$cwaiting" == 1 ]]; then
  mf_cw_compile "$WORK/mfc-c" "$(mf_log cw-c)"
fi
release_pause_fifo "$fifo" "$cbpid" "$cwaiting"
wait "$cbpid" || true
check "and merges into the state stored meanwhile" \
  "$(grep -c 'cxx manifest: stored 3 states' "$cblog")" "1"
l=$(mf_log cw-b2); mf_cw_compile "$WORK/mfc-b" "$l"
check "header 2 hits through the manifest" "$(grep -c 'preprocessor skipped' "$l")" "1"
l=$(mf_log cw-c2); mf_cw_compile "$WORK/mfc-c" "$l"
check "header 3 hits through the manifest" "$(grep -c 'preprocessor skipped' "$l")" "1"
l=$(mf_log cw-a2); mf_cw_compile "$WORK/mfc-a" "$l"
check "header 1 hits through the manifest" "$(grep -c 'preprocessor skipped' "$l")" "1"

# Lookups and stores go through the daemon like any other.
if command -v python3 >/dev/null 2>&1; then
  reset_cache
  "$VCACHE" --start-daemon >/dev/null
  mf_tree "$WORK/mf-d"
  VCACHE_DAEMON=on mf_compile "$WORK/mf-d" "$(mf_log d1)" -MD -MF top.d
  l=$(mf_log d2); VCACHE_DAEMON=on mf_compile "$WORK/mf-d" "$l" -MD -MF top.d
  check "a manifest hit through the daemon" "$(grep -c 'preprocessor skipped' "$l")" "1"
  check "and the daemon served its lookups" \
    "$("$VCACHE" --daemon-status 2>/dev/null | awk '/^lookups/ {print ($NF >= 5)}')" "1"
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
fi

# The source as typed is in the key: a relative and an absolute spelling of
# one file in one directory preprocess to different text, since __FILE__ and
# the debug info name the source as the command line spelled it.
reset_cache
mkdir -p "$WORK/mf-spell/src"
printf 'const char* where(void) { return __FILE__; }\n' > "$WORK/mf-spell/src/f.c"
( cd "$WORK/mf-spell" && VCACHE_MAP_CWD=0 "$VCACHE" gcc -O2 -c src/f.c -o rel.o ) 2>/dev/null
( cd "$WORK/mf-spell" && VCACHE_MAP_CWD=0 \
    "$VCACHE" gcc -O2 -c "$WORK/mf-spell/src/f.c" -o abs.o ) 2>/dev/null
check "an absolute spelling of a relative source is not a manifest hit" "$(manifest_hits)" "0"
check "and its object names the source as typed" \
  "$(strings "$WORK/mf-spell/abs.o" | grep -c "^$WORK/mf-spell/src/f.c$")" "1"

# A time macro on the command line expands differently on every run while
# nothing the manifest hashes changes.
reset_cache
printf 'const char* stamp(void) { return STAMP; }\n' > "$WORK/mf-time/cl.c"
l=$(mf_log time-cl-1)
( cd "$WORK/mf-time" && VCACHE_LOG="$l" \
    "$VCACHE" gcc -O2 -DSTAMP=__TIME__ -c cl.c -o cl.o ) 2>/dev/null
check "a time macro on the command line keeps to the preprocessor" \
  "$(grep -c 'cxx manifest: the command line uses __TIME__' "$l")" "1"
( cd "$WORK/mf-time" && "$VCACHE" gcc -O2 -DSTAMP=__TIME__ -c cl.c -o cl.o ) 2>/dev/null
check "so the next compile is not a manifest hit" "$(manifest_hits)" "0"

# A depfile names the files a compile read. gcc's leaves out a header that only
# __has_include probed; the trace sees the probe and what it found.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  hp="$WORK/mf-hasinc"
  mkdir -p "$hp/first" "$hp/second"
  printf '#pragma once\n' > "$hp/second/opt.h"
  printf '#if __has_include("opt.h")\nint have_opt = 1;\n#else\nint have_opt = 0;\n#endif\n' \
    > "$hp/main.c"
  mf_hasinc() {  # $1 log, then variables
    local log=$1; shift
    ( cd "$hp" && env "$@" VCACHE_MAP_CWD=0 VCACHE_LOG="$log" \
        "$VCACHE" gcc -O2 -I first -I second -c main.c -o m.o ) 2>/dev/null
  }
  hasinc_plain() { ( cd "$hp" && gcc -O2 -I first -I second -c main.c -o plain.o ) 2>/dev/null; }
  l=$(mf_log hasinc1); mf_hasinc "$l"
  check "gcc: a file probing with __has_include records a manifest state" \
    "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  mv "$hp/second/opt.h" "$hp/opt.h.away"
  l=$(mf_log hasinc2); mf_hasinc "$l"; hasinc_plain
  check "gcc: removing the probed header misses" \
    "$(grep -c 'rejected: .*second/opt\.h is gone' "$l")" "1"
  check "gcc: and the object follows its removal" \
    "$(cmp -s "$hp/m.o" "$hp/plain.o" && echo same)" "same"
  mv "$hp/opt.h.away" "$hp/second/opt.h"
  l=$(mf_log hasinc3); mf_hasinc "$l"
  check "gcc: putting it back hits the state recorded with it" \
    "$(grep -c 'state 2 of 2; preprocessor skipped' "$l")" "1"
  printf '#pragma once\n' > "$hp/first/opt.h"
  l=$(mf_log hasinc4); mf_hasinc "$l"
  check "gcc: an opt.h earlier on the include path misses both states" \
    "$(grep -c 'rejected: .*first/opt\.h exists now' "$l")" "2"
  check "gcc: with no manifest hit" "$(grep -c 'preprocessor skipped' "$l" || true)" "0"
  rm -f "$hp/first/opt.h"
  reset_cache
  l=$(mf_log hasinc5); mf_hasinc "$l" VCACHE_CXX_MANIFEST_TRACE=0
  check "gcc: VCACHE_CXX_MANIFEST_TRACE=0 records from the depfile" \
    "$(grep -c 'tracing is off; recording from the depfile' "$l")" "1"
  check "gcc: where a file probing with __has_include still declines the state" \
    "$(grep -c 'not recording: .*main\.c uses __has_include' "$l")" "1"
  check "VCACHE_CXX_MANIFEST_TRACE=0 shows in --show-config" \
    "$(VCACHE_CXX_MANIFEST_TRACE=0 "$VCACHE" --show-config | grep -c 'c/c++ manifest trace: off')" "1"
  # The compiler's own headers use it too (libstdc++'s <cstdint> does), and do
  # not decline the state.
  printf '#include <cstdint>\nstd::uint32_t width() { return 32; }\n' > "$hp/sys.cc"
  ( cd "$hp" && "$VCACHE" g++ -O2 -c sys.cc -o sys.o ) 2>/dev/null
  l=$(mf_log hasinc2)
  ( cd "$hp" && VCACHE_LOG="$l" "$VCACHE" g++ -O2 -c sys.cc -o sys.o ) 2>/dev/null
  check "gcc: a system header probing with __has_include still hits through the manifest" \
    "$(grep -c 'preprocessor skipped' "$l")" "1"
  # gcc lists CPATH directories among its <...> search directories, so a
  # project header there must not pass for one of the compiler's own when the
  # state comes from the depfile alone.
  reset_cache
  cpd="$WORK/mf-cpath"
  mkdir -p "$cpd/inc"
  printf '#pragma once\n' > "$cpd/inc/opt.h"
  printf '#pragma once\n#if __has_include("opt.h")\n#define HAVE_OPT 1\n#else\n#define HAVE_OPT 0\n#endif\n' \
    > "$cpd/inc/probe.h"
  printf '#include <probe.h>\nint have_opt = HAVE_OPT;\n' > "$cpd/main.c"
  l=$(mf_log cpath1)
  ( cd "$cpd" && CPATH="$cpd/inc" VCACHE_CXX_MANIFEST_TRACE=0 VCACHE_MAP_CWD=0 \
      VCACHE_LOG="$l" "$VCACHE" gcc -O2 -c main.c -o m.o ) 2>/dev/null
  check "gcc: without the trace, a CPATH header probing with __has_include records no state" \
    "$(grep -c 'not recording: .*inc/probe\.h uses __has_include' "$l")" "1"
  mv "$cpd/inc/opt.h" "$cpd/opt.h.away"
  ( cd "$cpd" && CPATH="$cpd/inc" VCACHE_CXX_MANIFEST_TRACE=0 VCACHE_MAP_CWD=0 \
      "$VCACHE" gcc -O2 -c main.c -o m.o ) 2>/dev/null
  ( cd "$cpd" && CPATH="$cpd/inc" gcc -O2 -c main.c -o plain.o ) 2>/dev/null
  check "gcc: so the object follows the removal of what it probed" \
    "$(cmp -s "$cpd/m.o" "$cpd/plain.o" && echo same)" "same"
else
  skipped "__has_include: gcc is not installed, or is clang"
fi

# Everything from here to the end of the refused-tracer checks needs the
# compile tracer, which is Linux-only. Elsewhere a state comes from the depfile
# alone and, as in ccache's depend mode, cannot see a header created earlier on
# the include path (docs/design.md says so).
if [[ "$(uname -s)" == Linux ]]; then
# The shadowing hole: a header created earlier on the include path than the
# one a state recorded. A depfile names only what was read; the trace records
# the paths probed and not found, and a lookup checks each is still absent.
for cc in gcc clang; do
  if ! command -v "$cc" >/dev/null 2>&1; then
    skipped "$cc: not installed"
    continue
  fi
  reset_cache
  sh="$WORK/mf-shadow-$cc"
  mkdir -p "$sh/first" "$sh/second"
  printf '#define V 2\n' > "$sh/second/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$sh/main.c"
  mf_shadow() {  # $1 log
    ( cd "$sh" && VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
        "$VCACHE" "$cc" -O2 -I first -I second -c main.c -o m.o ) 2>/dev/null
  }
  l=$(mf_log "shadow-$cc-1"); mf_shadow "$l"
  check "$cc: the state is recorded from the trace" \
    "$(grep -c 'cxx manifest: recorded from the trace' "$l")" "1"
  mf_shadow "$(mf_log "shadow-$cc-2")"
  check "$cc: the second compile hits through the manifest" "$(manifest_hits)" "1"
  printf '#define V 1\n' > "$sh/first/h.h"
  l=$(mf_log "shadow-$cc-3"); mf_shadow "$l"
  ( cd "$sh" && "$cc" -O2 -I first -I second -c main.c -o plain.o ) 2>/dev/null
  check "$cc: a header created earlier on the include path misses" \
    "$(grep -c 'rejected: .*first/h\.h exists now' "$l")" "1"
  check "$cc: and the object uses the new header" \
    "$(cmp -s "$sh/m.o" "$sh/plain.o" && echo same)" "same"
done

if command -v clang >/dev/null 2>&1; then
  (
    FAIL=0
    export VCACHE_CXX_MANIFEST=1 VCACHE_CXX_MANIFEST_TRACE=1 VCACHE_DAEMON=off
    reset_cache
    sh="$WORK/dotdot"
    mkdir -p "$sh/first" "$sh/second/sub"
    printf '#define V 2\n' > "$sh/second/a.h"
    printf '#include <sub/../a.h>\nint v = V;\n' > "$sh/main.c"
    for attempt in 1 2 3; do
      if [[ "$attempt" == 3 ]]; then
        mkdir -p "$sh/first/sub"
        printf '#define V 1\n' > "$sh/first/a.h"
      fi
      ( cd "$sh" && VCACHE_MAP_CWD=0 VCACHE_ROOTS="$sh=proj" \
          VCACHE_LOG="$sh/$attempt.log" \
          "$VCACHE" clang -O2 -I first -I second -c main.c -o m.o )
    done
    ( cd "$sh" && clang -O2 -I first -I second -c main.c -o plain.o )
    check "clang records its initial state from the trace" \
      "$(grep -c 'recorded from the trace' "$sh/1.log")" "1"
    check "clang reuses the unchanged state" \
      "$(grep -c 'preprocessor skipped' "$sh/2.log")" "1"
    check "clang rejects a state when the parent-directory probe appears" \
      "$(grep -c 'rejected: .*first/sub.*exists now' "$sh/3.log")" "1"
    check "clang compiles the newly shadowing header" \
      "$(cmp -s "$sh/m.o" "$sh/plain.o" && echo same)" "same"
    [[ "$FAIL" == 0 ]]
  ) && ok "clang parent-directory probes" || bad "clang parent-directory probes"
fi

# Absent paths are canonicalised through the roots as files are, so a tree at
# another path hits a state another recorded, and checks its own include path.
reset_cache
for t in a b; do
  mkdir -p "$WORK/mf-shx-$t/first" "$WORK/mf-shx-$t/second"
  printf '#define V 2\n' > "$WORK/mf-shx-$t/second/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$WORK/mf-shx-$t/main.c"
done
mf_shx() {  # $1 tree, $2 log
  ( cd "$1" && VCACHE_ROOTS="$1=proj" VCACHE_LOG="$2" \
      "$VCACHE" gcc -O2 -I first -I second -c main.c -o m.o ) 2>/dev/null
}
mf_shx "$WORK/mf-shx-a" "$(mf_log shx-a1)"
l=$(mf_log shx-b1); mf_shx "$WORK/mf-shx-b" "$l"
check "another tree hits the state the first recorded" "$(manifest_hits)" "1"
printf '#define V 1\n' > "$WORK/mf-shx-b/first/h.h"
l=$(mf_log shx-b2); mf_shx "$WORK/mf-shx-b" "$l"
( cd "$WORK/mf-shx-b" && gcc -O2 -I first -I second -c main.c -o plain.o ) 2>/dev/null
check "a header created on that tree's include path misses there" \
  "$(grep -c "rejected: $WORK/mf-shx-b/first/h\.h exists now" "$l")" "1"
check "and its object uses the new header" \
  "$(cmp -s "$WORK/mf-shx-b/m.o" "$WORK/mf-shx-b/plain.o" && echo same)" "same"
l=$(mf_log shx-a2); mf_shx "$WORK/mf-shx-a" "$l"
check "while the first tree still hits" "$(grep -c 'preprocessor skipped' "$l")" "1"

# The trace is written to the compile's scratch directory, and goes with it.
# The compiler here is a wrapper that notes what LD_PRELOAD each run of it
# sees: only the real compile of a miss runs under the tracer.
reset_cache
tl="$WORK/mf-tracelog"
mkdir -p "$tl/bin"
printf '#define V 4\n' > "$tl/h.h"
printf '#include "h.h"\nint v = V;\n' > "$tl/main.c"
cat > "$tl/bin/gcc" <<EOF
#!/bin/sh
printf '%s|%s\n' "\${LD_PRELOAD:-none}" "\$*" >> "$tl/calls"
exec gcc "\$@"
EOF
chmod +x "$tl/bin/gcc"
mf_traced() {  # $1 log, then variables
  local log=$1; shift
  ( cd "$tl" && env "$@" VCACHE_MAP_CWD=0 VCACHE_LOG="$log" \
      "$VCACHE" "$tl/bin/gcc" -O2 -c main.c -o m.o ) 2>/dev/null
}
traced_calls() {
  grep -c 'vcache-fstrace\.so|.* -o [^ ]*/out main\.c$' "$tl/calls" 2>/dev/null || true
}
rm -f "$tl/calls"
l=$(mf_log trace1); mf_traced "$l"
check "a miss records from a trace" "$(grep -c 'cxx manifest: recorded from the trace' "$l")" "1"
check "its compile runs under the tracer" "$(traced_calls)" "1"
check "and so does its -E run, for the state a preprocessor hit would record" \
  "$(grep -c 'vcache-fstrace\.so|.* -E main\.c$' "$tl/calls")" "1"
check "and leaves no trace behind" \
  "$(find "$VCACHE_DIR" "$tl" -name 'trace*' | wc -l | tr -d ' ')" "0"
calls_before=$(wc -l < "$tl/calls")
l=$(mf_log trace2); mf_traced "$l"
check "a hit runs no compiler, traced or not" \
  "$(grep -c 'preprocessor skipped' "$l")/$(( $(wc -l < "$tl/calls") - calls_before ))" "1/0"
check "and leaves no trace or scratch behind" \
  "$(find "$VCACHE_DIR/tmp" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" "0"
reset_cache
rm -f "$tl/calls"
l=$(mf_log trace-ro); mf_traced "$l" VCACHE_READONLY=1
check "a read-only miss compiles untraced" \
  "$(traced_calls)/$(grep -c 'recorded from the trace' "$l" || true)" "0/0"
check "and preprocesses untraced" "$(grep -c '^none|.* -E main\.c$' "$tl/calls")" "1"

# A trace that cannot be trusted to be whole is not used; the state comes from
# the depfile, as it does where there is no tracer.
if [[ -f "$WORK/stub-tracer.so" ]]; then
  reset_cache
  l=$(mf_log trace-inc)
  mf_traced "$l" STUB_MODE=incomplete VCACHE_TRACER="$WORK/stub-tracer.so"
  check "an incomplete trace falls back to the depfile" \
    "$(grep -c 'the trace is incomplete; recording from the depfile' "$l")" "1"
  check "which still records the state" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  check "and the trace is left out of it" "$(grep -c 'recorded from the trace' "$l" || true)" "0"
  reset_cache
  l=$(mf_log trace-np)
  mf_traced "$l" STUB_MODE=noprocs VCACHE_TRACER="$WORK/stub-tracer.so"
  check "a trace naming no process falls back to the depfile" \
    "$(grep -c 'the trace names no process; recording from the depfile' "$l")" "1"
  check "which still records the state" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  reset_cache
  l=$(mf_log trace-rel)
  mf_traced "$l" STUB_MODE=relative VCACHE_TRACER="$WORK/stub-tracer.so"
  check "a trace with a relative record falls back to the depfile" \
    "$(grep -c 'the trace did not parse; recording from the depfile' "$l")" "1"
  check "which still records the state" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  reset_cache
  l=$(mf_log trace-nolog)
  mf_traced "$l" VCACHE_TRACER="$WORK/stub-tracer.so"
  check "a tracer that writes no log is reported as never loaded" \
    "$(grep -c 'no process loaded the tracer; recording from the depfile' "$l")" "1"
  # vcache does not replace or extend a preload the build set.
  reset_cache
  rm -f "$tl/calls"
  l=$(mf_log trace-inherited)
  mf_traced "$l" LD_PRELOAD="$WORK/stub-tracer.so"
  check "an inherited LD_PRELOAD records from the depfile" \
    "$(grep -c 'LD_PRELOAD is set; recording from the depfile' "$l")" "1"
  check "and the compile runs with that preload alone" \
    "$(grep -c "^$WORK/stub-tracer\.so|.* -o [^ ]*/out main\.c$" "$tl/calls")/$(traced_calls)" \
    "1/0"
else
  skipped "untrustworthy compile traces: the stub tracer was not built"
fi
reset_cache
l=$(mf_log trace-none); mf_traced "$l" VCACHE_TRACER="$WORK/no-such-tracer.so"
check "without a tracer the state comes from the depfile" \
  "$(grep -c "no tracer at '$WORK/no-such-tracer.so'; recording from the depfile" "$l")" "1"
check "and is still recorded" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"

# Under -working-directory, clang's relative paths are relative to that
# directory, and joined to the one it runs in they name the decoys here.
if command -v clang >/dev/null 2>&1; then
  reset_cache
  for t in A B; do
    mkdir -p "$WORK/mf-workdir/$t"
    printf '#define V 1\n' > "$WORK/mf-workdir/$t/h.h"
    printf '#include "h.h"\nint v = V;\n' > "$WORK/mf-workdir/$t/main.c"
  done
  l=$(mf_log workdir)
  ( cd "$WORK/mf-workdir/A" && VCACHE_LOG="$l" "$VCACHE" clang \
      "-working-directory=$WORK/mf-workdir/B" -c main.c -MD -MF m.d -o m.o ) 2>/dev/null
  check "a compile that changes its working directory records no state" \
    "$(grep -c 'not recording: the compiler changes its working directory' "$l")" "1"
  check "and stores none" "$(grep -c 'cxx manifest: stored 1 states' "$l" || true)" "0"
  l=$(mf_log workdir-pp)
  ( cd "$WORK/mf-workdir/A" && VCACHE_LOG="$l" "$VCACHE" clang \
      "-working-directory=$WORK/mf-workdir/B" -c main.c -MD -MF m.d -o m.o ) 2>/dev/null
  check "nor does its preprocessor hit" \
    "$(grep -c 'not recording: the compiler changes its working directory' "$l")/$(
       grep -c 'recorded a state from the preprocessor run' "$l" || true)" "1/0"
else
  skipped "-working-directory: clang is not installed"
fi

# A tracer ld.so would refuse is not preloaded: the refusal would go to the
# compile's stderr, and from there into the entry and every hit.
reset_cache
printf 'not an ELF file\n' > "$tl/notelf.so"
l=$(mf_log trace-notelf)
( cd "$tl" && VCACHE_TRACER="$tl/notelf.so" VCACHE_MAP_CWD=0 VCACHE_LOG="$l" \
    "$VCACHE" gcc -O2 -c main.c -o m.o ) 2> "$tl/notelf-miss.err"
check "a tracer that is not a shared object is not preloaded" \
  "$(grep -c 'is not a shared object this binary.s loader would preload' "$l")" "1"
( cd "$tl" && VCACHE_MAP_CWD=0 "$VCACHE" gcc -O2 -c main.c -o m.o ) 2> "$tl/notelf-hit.err"
check "and neither the miss nor the hit prints a loader message" \
  "$(cat "$tl/notelf-miss.err" "$tl/notelf-hit.err" | grep -c 'cannot be preloaded' || true)" "0"
else
  skipped "absent include paths and the compile trace: the tracer is Linux-only"
fi

# A compile in which ld.so refused to preload the tracer in some process is
# cached as usual, from the depfile, without the refusal: it is the tracer's
# doing, and a hit must not replay it. A PCH built that way still gets its
# .vcache-key. No cc1 of another ELF class is at hand, so the wrapper prints
# ld.so's exact refusal line naming the tracer it was given, then runs cc1.
if [[ "$(uname -s)" == Linux ]] && command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  mkdir -p "$tl/badwrap"
  cat > "$tl/badwrap/cc1" <<EOF
#!/bin/sh
for object in \$LD_PRELOAD; do
  echo "ERROR: ld.so: object '\$object' from LD_PRELOAD cannot be preloaded (wrong ELF class: ELFCLASS32): ignored." >&2
done
exec $(gcc -print-prog-name=cc1) "\$@"
EOF
  chmod +x "$tl/badwrap/cc1"
  mf_badwrap() {  # $1 log, $2 stderr file
    ( cd "$tl" && VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
        "$VCACHE" gcc -B "$tl/badwrap/" -O2 -c main.c -o m.o ) 2> "$2"
  }
  l=$(mf_log badwrap1); mf_badwrap "$l" "$tl/badwrap1.err"
  check "a refused tracer records the state from the depfile" \
    "$(grep -c 'ld.so refused the tracer in a process of the compile; recording from' "$l")" "1"
  check "and stores it" "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
  check "and is counted once, as a miss" "$(misses)/$(uncacheable)" "1/0"
  l=$(mf_log badwrap2); mf_badwrap "$l" "$tl/badwrap2.err"
  check "the next compile hits" "$(grep -c 'preprocessor skipped' "$l")" "1"
  check "and neither prints the loader's refusal of the tracer" \
    "$(cat "$tl/badwrap1.err" "$tl/badwrap2.err" | grep -c 'cannot be preloaded' || true)" "0"
  printf '#define P 1\n' > "$tl/p.h"
  rm -f "$tl/p.h.gch" "$tl/p.h.gch.vcache-key"
  ( cd "$tl" && VCACHE_MAP_CWD=0 "$VCACHE" gcc -B "$tl/badwrap/" -O2 -x c-header -c p.h \
      -o p.h.gch ) 2>/dev/null
  check "a PCH built through it still gets its .vcache-key" \
    "$([[ -s "$tl/p.h.gch.vcache-key" ]] && echo written)" "written"

  # A refusal of the build's own preload is the compiler's output: kept on the
  # miss and replayed by the hit, as without vcache. The tracer loaded
  # everywhere, so the trace is used.
  reset_cache
  mkdir -p "$tl/ownwrap"
  printf '#!/bin/sh\nLD_PRELOAD="$LD_PRELOAD %s/no-such-lib.so" exec %s "$@"\n' \
    "$tl" "$(gcc -print-prog-name=cc1)" > "$tl/ownwrap/cc1"
  chmod +x "$tl/ownwrap/cc1"
  mf_ownwrap() {  # $1 log, $2 stderr file
    ( cd "$tl" && VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
        "$VCACHE" gcc -B "$tl/ownwrap/" -O2 -c main.c -o m.o ) 2> "$2"
  }
  l=$(mf_log ownwrap1); mf_ownwrap "$l" "$tl/ownwrap1.err"
  check "a refusal of another object is kept on the miss" \
    "$(grep -c "object '$tl/no-such-lib.so' from LD_PRELOAD cannot be preloaded" \
      "$tl/ownwrap1.err")" "1"
  check "and the state comes from the trace" \
    "$(grep -c 'cxx manifest: recorded from the trace' "$l")" "1"
  l=$(mf_log ownwrap2); mf_ownwrap "$l" "$tl/ownwrap2.err"
  check "and replayed by the hit" \
    "$(grep -c 'preprocessor skipped' "$l")/$(grep -c "no-such-lib.so" "$tl/ownwrap2.err")" "1/1"
fi

# The guards on whose trace a state may come from. Linux-only, as the tracer is.
if [[ "$(uname -s)" == Linux ]]; then
# A tracer path ld.so would split at a space or colon is not preloaded: every
# piece would be refused on stderr under a name nothing could recognise.
reset_cache
mkdir -p "$tl/with space"
cp "$(dirname "$VCACHE")/vcache-fstrace.so" "$tl/with space/vcache-fstrace.so"
l=$(mf_log trace-space)
( cd "$tl" && VCACHE_TRACER="$tl/with space/vcache-fstrace.so" VCACHE_MAP_CWD=0 \
    VCACHE_LOG="$l" "$VCACHE" gcc -O2 -c main.c -o m.o ) 2> "$tl/space.err"
check "a tracer path with a space is not preloaded" \
  "$(grep -c 'split the tracer.s path .* at a space or colon; recording from the depfile' "$l")" "1"
check "and the compile prints no loader message" \
  "$(grep -c 'cannot be preloaded' "$tl/space.err" || true)" "0"

# A trace in which no compiler front end ran cannot show the include search,
# however completely it shows the headers being read: a launcher serving a hit
# of its own (ccache gcc) reads every header and writes the depfile, and
# probes nothing. This "launcher" runs gcc untraced, then reads under the
# tracer every file the depfile names, as such a hit does. Before the check,
# its trace was used and a header created in first/ got a stale hit.
reset_cache
lw="$WORK/mf-launcher"
mkdir -p "$lw/bin" "$lw/first" "$lw/second"
printf '#define V 2\n' > "$lw/second/h.h"
printf '#include "h.h"\nint v = V;\n' > "$lw/main.c"
cat > "$lw/bin/gcc" <<'LAUNCHEOF'
#!/bin/sh
case " $* " in *" -E "*) exec gcc "$@" ;; esac
env -u LD_PRELOAD gcc "$@" || exit $?
mf=; prev=
for a in "$@"; do [ "$prev" = -MF ] && mf=$a; prev=$a; done
[ -n "$mf" ] || exit 0
files=$(sed -e 's/^[^:]*://' -e 's/\\$//' "$mf")
[ -n "$files" ] && cat $files > /dev/null < /dev/null
exit 0
LAUNCHEOF
chmod +x "$lw/bin/gcc"
mf_launcher() {  # $1 log
  ( cd "$lw" && VCACHE_CXX_MANIFEST=1 VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
      "$VCACHE" "$lw/bin/gcc" -O2 -I first -I second -c main.c -o m.o ) 2>/dev/null
}
l=$(mf_log launcher1); mf_launcher "$l"
check "a trace where no compiler front end ran is not used" \
  "$(grep -c 'no compiler front end ran under the tracer; recording from the depfile' "$l")" "1"
check "and no state comes from it" "$(grep -c 'recorded from the trace' "$l" || true)" "0"

# gcc and clang stat each directory on the include path once. A front end that
# loaded the tracer and read every file, yet left a missing -I directory out of
# the trace, means the tracer missed the call that looked; the trace is not used.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  pb="$WORK/mf-unprobed"
  mkdir -p "$pb/wrap" "$pb/second"
  printf '#define V 2\n' > "$pb/second/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$pb/main.c"
  cat > "$pb/cc1.c" <<'CC1EOF'
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
/* Named cc1, so the trace shows a front end. Reads the files in FAKE_READS
   under the tracer, then runs the real cc1 without it, so nothing it probes
   reaches the trace. */
int main(int argc, char **argv) {
  (void)argc;
  char *reads = strdup(getenv("FAKE_READS"));
  for (char *p = strtok(reads, ":"); p != NULL; p = strtok(NULL, ":")) {
    int fd = open(p, O_RDONLY);
    if (fd >= 0) close(fd);
  }
  unsetenv("LD_PRELOAD");
  execv(getenv("REAL_CC1"), argv);
  return 127;
}
CC1EOF
  gcc -O2 "$pb/cc1.c" -o "$pb/wrap/cc1"
  l=$(mf_log unprobed1)
  ( cd "$pb" && REAL_CC1="$(gcc -print-prog-name=cc1)" FAKE_READS="main.c:second/h.h" \
      VCACHE_CXX_MANIFEST=1 VCACHE_MAP_CWD=0 VCACHE_LOG="$l" \
      "$VCACHE" gcc -B "$pb/wrap/" -O2 -I gen -I second -c main.c -o m.o ) 2>/dev/null
  check "a missing -I directory the trace never saw probed keeps the state off the trace" \
    "$(grep -c "does not show the missing include directory $pb/gen being probed" "$l")" "1"
  check "and no state comes from it" "$(grep -c 'recorded from the trace' "$l" || true)" "0"
  # The real tracer does see gcc probe it.
  reset_cache
  l=$(mf_log unprobed2)
  ( cd "$pb" && VCACHE_CXX_MANIFEST=1 VCACHE_MAP_CWD=0 VCACHE_LOG="$l" \
      "$VCACHE" gcc -O2 -I gen -I second -c main.c -o m.o ) 2>/dev/null
  check "under the real tracer the missing directory is in the trace" \
    "$(grep -c 'recorded from the trace' "$l")" "1"
fi
fi

# A compiler process that did not load the tracer records nothing, so the
# trace says nothing about what it probed. Here cc1 runs behind a wrapper that
# drops LD_PRELOAD; the depfile path, with its gcc declines, applies.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  ut="$WORK/mf-untraced"
  mkdir -p "$ut/wrap" "$ut/inc"
  printf '#!/bin/sh\nunset LD_PRELOAD\nexec %s "$@"\n' "$(gcc -print-prog-name=cc1)" \
    > "$ut/wrap/cc1"
  chmod +x "$ut/wrap/cc1"
  printf '#pragma once\n' > "$ut/inc/opt.h"
  printf '#if __has_include("opt.h")\nint have = 1;\n#else\nint have = 0;\n#endif\n' \
    > "$ut/main.c"
  mf_untraced() {  # $1 log
    ( cd "$ut" && VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
        "$VCACHE" gcc -B "$ut/wrap/" -O2 -I inc -c main.c -o m.o ) 2>/dev/null
  }
  l=$(mf_log untraced1); mf_untraced "$l"
  # The wrapper is a shell script, so the trace shows no front end either, and
  # that is the reason given first.
  check "gcc: a trace that never saw the preprocessor run falls back to the depfile" \
    "$(grep -c 'no compiler front end ran under the tracer; recording from the depfile' "$l")" "1"
  check "gcc: where __has_include declines the state" \
    "$(grep -c 'not recording: .*main\.c uses __has_include' "$l")" "1"
  mf_untraced "$(mf_log untraced2)"
  rm -f "$ut/inc/opt.h"
  mf_untraced "$(mf_log untraced3)"
  ( cd "$ut" && gcc -B "$ut/wrap/" -O2 -I inc -c main.c -o plain.o ) 2>/dev/null
  check "gcc: so the object follows the probed header's removal" \
    "$(cmp -s "$ut/m.o" "$ut/plain.o" && echo same)" "same"
fi

# The headers of the system are not the compiler's: a header appearing in or
# vanishing from /usr/local/include changes what __has_include answers.
# Checked in a private mount namespace, over an empty /usr/local/include.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang && unshare -rm true 2>/dev/null; then
  ul="$WORK/mf-usrlocal"
  mkdir -p "$ul/fake" "$ul/p"
  printf '#if __has_include(<zzrev2.h>)\nint have = 1;\n#else\nint have = 0;\n#endif\n' \
    > "$ul/p/hasinc.c"
  cat > "$ul/run.sh" <<'EOF'
#!/bin/bash
# $1 vcache, $2 work directory. Prints one name=value line per result.
V=$1 W=$2
mount --bind "$W/fake" /usr/local/include || exit 1
cd "$W/p"
run() {  # $1 cache, $2 log
  VCACHE_DIR="$W/$1" VCACHE_MAP_CWD=0 VCACHE_LOG="$W/$2.log" \
    "$V" gcc -O2 -c hasinc.c -o h.o 2>/dev/null
}
same() { gcc -O2 -c hasinc.c -o plain.o && cmp -s h.o plain.o && echo same || echo differs; }
run appear a1; run appear a2
echo "hit=$(grep -c 'preprocessor skipped' "$W/a2.log")"
printf '#pragma once\n' > /usr/local/include/zzrev2.h
run appear a3
echo "appear=$(grep -c 'rejected: /usr/local/include/zzrev2.h exists now' "$W/a3.log")"
echo "appear-object=$(same)"
run vanish v1; run vanish v2
rm /usr/local/include/zzrev2.h
run vanish v3
echo "vanish=$(grep -c 'rejected: /usr/local/include/zzrev2.h is gone' "$W/v3.log")"
echo "vanish-object=$(same)"
EOF
  ul_out=$(unshare -rm bash "$ul/run.sh" "$VCACHE" "$ul" 2>/dev/null)
  check "gcc: a system-header state hits" "$(grep -c '^hit=1$' <<<"$ul_out")" "1"
  check "gcc: a header appearing in /usr/local/include misses" \
    "$(sed -n 's/^appear=//p' <<<"$ul_out")" "1"
  check "gcc: and the object sees it" "$(sed -n 's/^appear-object=//p' <<<"$ul_out")" "same"
  check "gcc: a header vanishing from /usr/local/include misses" \
    "$(sed -n 's/^vanish=//p' <<<"$ul_out")" "1"
  check "gcc: and the object follows" "$(sed -n 's/^vanish-object=//p' <<<"$ul_out")" "same"
else
  skipped "/usr/local/include: gcc is missing or is clang, or unshare -rm is not allowed"
fi

# Absent paths come only from the compile trace, which is Linux-only.
if [[ "$(uname -s)" == Linux ]]; then
# The walk from an absent path up to the highest missing directory stops at a
# root: above it, the path would name this tree's location, and a tree whose
# generated-header root exists would check this tree's instead.
reset_cache
for t in a b; do
  mkdir -p "$WORK/mf-walk/$t/inc"
  printf '#define V 2\n' > "$WORK/mf-walk/$t/inc/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$WORK/mf-walk/$t/main.c"
done
mkdir -p "$WORK/mf-walk/b-out/gen/include"
mf_walk() {  # $1 tree, $2 log
  ( cd "$WORK/mf-walk/$1" && \
      VCACHE_ROOTS="$WORK/mf-walk/$1=proj:$WORK/mf-walk/$1-out/gen=gen" VCACHE_LOG="$2" \
      "$VCACHE" gcc -O2 -I "$WORK/mf-walk/$1-out/gen/include" -I inc -c main.c -o m.o ) \
    2>/dev/null
}
mf_walk a "$(mf_log walk-a)"
printf '#define V 1\n' > "$WORK/mf-walk/b-out/gen/include/h.h"
l=$(mf_log walk-b); mf_walk b "$l"
( cd "$WORK/mf-walk/b" && gcc -O2 -I "$WORK/mf-walk/b-out/gen/include" -I inc -c main.c \
    -o plain.o ) 2>/dev/null
check "a root that did not exist in one tree is checked in another" \
  "$(grep -c "rejected: $WORK/mf-walk/b-out/gen" "$l")" "1"
check "whose object uses its generated header" \
  "$(cmp -s "$WORK/mf-walk/b/m.o" "$WORK/mf-walk/b/plain.o" && echo same)" "same"

# A header probed in a directory that is also on PATH is a header probe.
reset_cache
mkdir -p "$WORK/mf-pathdir/tools" "$WORK/mf-pathdir/inc"
printf '#include "cfg.h"\n' > "$WORK/mf-pathdir/tools/api.h"
printf '#define V 2\n' > "$WORK/mf-pathdir/inc/cfg.h"
printf '#include "tools/api.h"\nint v = V;\n' > "$WORK/mf-pathdir/main.c"
mf_pathdir() {  # $1 log
  ( cd "$WORK/mf-pathdir" && PATH="$WORK/mf-pathdir/tools:$PATH" VCACHE_MAP_CWD=0 \
      VCACHE_LOG="$1" "$VCACHE" gcc -O2 -I inc -c main.c -o m.o ) 2>/dev/null
}
mf_pathdir "$(mf_log pathdir1)"
printf '#define V 1\n' > "$WORK/mf-pathdir/tools/cfg.h"
l=$(mf_log pathdir2); mf_pathdir "$l"
( cd "$WORK/mf-pathdir" && gcc -O2 -I inc -c main.c -o plain.o ) 2>/dev/null
check "a header created in a PATH directory the include probed misses" \
  "$(grep -c 'rejected: .*tools/cfg\.h exists now' "$l")" "1"
check "and the object uses it" \
  "$(cmp -s "$WORK/mf-pathdir/m.o" "$WORK/mf-pathdir/plain.o" && echo same)" "same"
else
  skipped "absent-path walks and PATH probes: the tracer is Linux-only"
fi

# gcc writes a dependency file named by DEPENDENCIES_OUTPUT during the -E run
# and ignores the variable once -MD is on the command line.
reset_cache
mf_tree "$WORK/mf-depenv"
rm -f "$WORK/mf-depenv/env.d"
DEPENDENCIES_OUTPUT="$WORK/mf-depenv/env.d" mf_compile "$WORK/mf-depenv" "$(mf_log depenv1)"
rm -f "$WORK/mf-depenv/env.d"
l=$(mf_log depenv2)
DEPENDENCIES_OUTPUT="$WORK/mf-depenv/env.d" mf_compile "$WORK/mf-depenv" "$l"
check "DEPENDENCIES_OUTPUT keeps to the preprocessor" \
  "$(grep -c 'cxx manifest: DEPENDENCIES_OUTPUT is set' "$l")" "1"
# Only gcc honours the variable; Apple's gcc is clang, which ignores it.
if cc_is_clang; then
  skipped "DEPENDENCIES_OUTPUT: gcc is clang here, which does not write it"
else
  check "and its dependency file is still written" \
    "$([[ -s "$WORK/mf-depenv/env.d" ]] && echo written || echo missing)" "written"
fi

# Read-only: a hit is served from a manifest, and a miss writes none.
reset_cache
mf_tree "$WORK/mf-ro"
l=$(mf_log ro1)
VCACHE_READONLY=1 mf_compile "$WORK/mf-ro" "$l" -MD -MF top.d
check "read-only: a miss stores no manifest" "$(disk_entries)" "0"
mf_compile "$WORK/mf-ro" "$(mf_log ro2)" -MD -MF top.d
l=$(mf_log ro3)
VCACHE_READONLY=1 mf_compile "$WORK/mf-ro" "$l" -MD -MF top.d
check "read-only: a hit is served through the manifest" \
  "$(grep -c 'preprocessor skipped' "$l")" "1"

# A manifest goes through the S3 layer like any entry: stored there, and served
# from there once the local layer is gone.
if command -v python3 >/dev/null 2>&1; then
  S3PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
  S3DIR="$WORK/mf-s3"
  stop_s3
  python3 "$TOP/tests/mock_s3.py" "$S3PORT" "$S3DIR" &
  S3PID=$!
  for _ in $(seq 1 50); do
    python3 -c "
import socket,sys
s=socket.socket()
try: s.connect(('127.0.0.1',$S3PORT)); sys.exit(0)
except Exception: sys.exit(1)
" 2>/dev/null && break
    sleep 0.1
  done
  mf_s3() {  # $1 log
    AWS_ACCESS_KEY_ID=AKIDEXAMPLE AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY \
      VCACHE_S3_BUCKET=testbucket VCACHE_S3_ENDPOINT="http://127.0.0.1:$S3PORT" \
      VCACHE_S3_PATH_STYLE=1 VCACHE_S3_REGION=us-east-1 \
      mf_compile "$WORK/mf-a" "$1" -MD -MF top.d
  }
  reset_cache
  mf_s3 "$(mf_log s3-1)"
  check "S3: the miss uploads the entry and its manifest" \
    "$(find "$S3DIR" -type f | wc -l | tr -d ' ')" "2"
  reset_cache
  l=$(mf_log s3-2); mf_s3 "$l"
  check "S3: a manifest hit is served from the bucket" \
    "$(grep -c 'cxx manifest hit on s3: .*preprocessor skipped' "$l")" "1"
  stop_s3
  check_mocks_gone
else
  skipped "manifest through S3: python3 not installed"
fi

# Two compiles that -E cannot handle, under single flight: one leases the
# manifest key and compiles, the other waits and is served from the manifest.
if command -v g++ >/dev/null 2>&1 && ! g++ --version 2>/dev/null | head -1 | grep -qi clang &&
   command -v python3 >/dev/null 2>&1; then
  sf="$WORK/mf-sf"
  mkdir -p "$sf/inc" "$sf/bin"
  printf '#pragma once\n#define BIG 5\n' > "$sf/inc/big.h"
  printf '#pragma once\n#include "big.h"\nstruct S { int x; };\n' > "$sf/h.h"
  printf 'int f() { S s = {BIG}; return s.x; }\n' > "$sf/main.cc"
  ( cd "$sf" && g++ -O2 -I inc -x c++-header -c h.h -o h.h.gch )
  # Counts real compiles and holds each one long enough for the other to wait.
  cat > "$sf/bin/slowg++" <<EOF
#!/bin/sh
case " \$* " in
  *" -E "*) exit 1 ;;
  *" -c "*) echo compile >> "$sf/count"; sleep 2 ;;
esac
exec g++ "\$@"
EOF
  chmod +x "$sf/bin/slowg++"
  rm -f "$sf/count"
  reset_cache
  VCACHE_DAEMON_SINGLE_FLIGHT=1 "$VCACHE" --start-daemon >/dev/null
  mf_sf() {  # $1 output, $2 log
    ( cd "$sf" && VCACHE_DAEMON=on VCACHE_DAEMON_SINGLE_FLIGHT=1 VCACHE_LOG="$2" \
        "$VCACHE" "$sf/bin/slowg++" -O2 -MD -MF "$1.d" -c -include h.h main.cc -o "$1" ) \
      2>/dev/null
  }
  sfa=$(mf_log sf-a); sfb=$(mf_log sf-b)
  mf_sf a.o "$sfa" &
  sfpid=$!
  for _ in $(seq 1 100); do
    [[ -s "$sf/count" ]] && break
    sleep 0.05
  done
  mf_sf b.o "$sfb"
  wait "$sfpid" || true
  check "single flight: two derived-key compiles run one compiler" \
    "$(wc -l < "$sf/count" | tr -d ' ')" "1"
  check "single flight: the waiter is served from the manifest" \
    "$(cat "$sfa" "$sfb" | grep -c 'preprocessor skipped')" "1"
  check "single flight: both objects are written and identical" \
    "$(cmp -s "$sf/a.o" "$sf/b.o" && echo same)" "same"
  "$VCACHE" --stop-daemon >/dev/null 2>&1 || true
else
  skipped "derived-key single flight: g++ or python3 is missing"
fi

# A PCH is in the manifest key, since the depfile does not name it: clang's
# lists the PCH's headers but not the .pch, gcc's lists neither.
if command -v clang++ >/dev/null 2>&1; then
  pc="$WORK/mf-pch"
  mkdir -p "$pc/inc"
  printf '#pragma once\n#define BIG 5\n' > "$pc/inc/big.h"
  printf '#pragma once\n#include "big.h"\nstruct S { int x; };\n' > "$pc/h.h"
  printf 'int f() { S s = {BIG}; return s.x; }\n' > "$pc/main.cc"
  mf_build_pch() {
    ( cd "$pc" && clang++ -O2 -I inc -x c++-header -c h.h -Xclang -emit-pch -o h.pch )
  }
  mf_use_pch() {  # $1 log, then extra arguments
    local log=$1; shift
    ( cd "$pc" && VCACHE_ROOTS="$pc=proj" VCACHE_LOG="$log" "$VCACHE" clang++ -O2 "$@" \
        -MD -MF main.d -c -include-pch h.pch main.cc -o main.o ) 2>/dev/null
  }

  reset_cache
  mf_build_pch
  mf_use_pch "$(mf_log p1)" -I inc
  l=$(mf_log p2); mf_use_pch "$l" -I inc
  check "clang: a PCH consumer hits through the manifest" "$(manifest_hits)" "1"
  check "clang: keyed on the PCH's bytes" "$(grep -c 'PCH .*h\.pch is bytes' "$l")" "1"
  # A value the consumer expands: a define it never uses leaves the
  # preprocessed text, and so the result key, as it was.
  printf '#pragma once\n#define BIG 6\n' > "$pc/inc/big.h"
  mf_build_pch
  mf_use_pch "$(mf_log p3)" -I inc
  check "clang: editing a header the PCH includes and rebuilding it misses" "$(misses)" "2"
  mf_use_pch "$(mf_log p4)" -I inc
  check "clang: and the next compile hits through the manifest" "$(manifest_hits)" "2"

  # A .sum the build wrote stands for the PCH, unless it is older than the PCH.
  reset_cache
  printf 'from-the-inputs  -\n' > "$pc/h.pch.sum"
  l=$(mf_log s1); mf_use_pch "$l" -I inc
  check "clang: a .sum newer than the PCH keys it" "$(grep -c 'PCH .*h\.pch is sum' "$l")" "1"
  mf_use_pch "$(mf_log s2)" -I inc
  check "clang: and the manifest hits on it" "$(manifest_hits)" "1"
  perl -e 'utime time - 3600, time - 3600, @ARGV' "$pc/h.pch.sum"  # BSD touch has no relative -d
  l=$(mf_log s3); mf_use_pch "$l" -I inc
  check "clang: a .sum older than the PCH is ignored" \
    "$(grep -c 'h\.pch\.sum is older than the PCH' "$l")" "1"
  check "clang: and the bytes are used instead" "$(grep -c 'PCH .*h\.pch is bytes' "$l")" "1"
  check "clang: so the state keyed on the .sum is not used" "$(manifest_hits)" "1"
  rm -f "$pc/h.pch.sum"

  # Without the PCH's include path the consumer compiles but cannot be
  # preprocessed. Its result key comes from the manifest state instead.
  reset_cache
  l=$(mf_log dk1); mf_use_pch "$l"
  check "clang: a consumer -E cannot handle compiles and misses" "$(misses)" "1"
  check "clang: under a key derived from what it read" "$(grep -c '\] derived key ' "$l")" "1"
  check "clang: and is not a preprocess failure" "$(stat_of 'preprocess failed')" "0"
  mf_use_pch "$(mf_log dk2)"
  check "clang: the next compile hits the derived key" "$(manifest_hits)" "1"
  printf '#pragma once\n#define BIG 7\n' > "$pc/inc/big.h"
  mf_build_pch
  l=$(mf_log dk3); mf_use_pch "$l"
  check "clang: editing the PCH's header and rebuilding it misses" "$(misses)" "2"
  check "clang: and derives a new key" "$(grep -c '\] derived key ' "$l")" "1"
  mf_use_pch "$(mf_log dk4)"
  check "clang: which the next compile hits" "$(manifest_hits)" "2"

  # The identity in .vcache-key carries no paths, so a consumer in another
  # worktree, whose PCH entry is its own, hits the manifest state this tree
  # recorded, with no .sum written by the build.
  reset_cache
  pcb="$WORK/mf-pch-b"
  mkdir -p "$pcb/inc"
  cp "$pc/inc/big.h" "$pcb/inc/"
  cp "$pc/h.h" "$pc/main.cc" "$pcb/"
  mf_vcache_pch() {  # $1 tree
    ( cd "$1" && VCACHE_ROOTS="$1=proj" "$VCACHE" clang++ -O2 -I inc -x c++-header -c h.h \
        -Xclang -emit-pch -Xclang -fno-pch-timestamp -o h.pch ) 2>/dev/null
  }
  mf_use_pch_in() {  # $1 tree, $2 log
    ( cd "$1" && VCACHE_ROOTS="$1=proj" VCACHE_LOG="$2" "$VCACHE" clang++ -O2 -I inc \
        -MD -MF main.d -c -include-pch h.pch main.cc -o main.o ) 2>/dev/null
  }
  mf_vcache_pch "$pc"
  mf_use_pch_in "$pc" "$(mf_log x1)"
  mf_vcache_pch "$pcb"
  check "clang: another tree builds its own PCH" "$(misses)" "3"
  check "clang: with the same .vcache-key" \
    "$(cmp -s "$pc/h.pch.vcache-key" "$pcb/h.pch.vcache-key" && echo same)" "same"
  l=$(mf_log x2); mf_use_pch_in "$pcb" "$l"
  check "clang: so its consumer hits the manifest the first tree recorded" \
    "$(manifest_hits)" "1"
  check "clang: keyed on the .vcache-key" "$(grep -c 'PCH .*h\.pch is vcache-key' "$l")" "1"
else
  skipped "clang++ is not installed"
fi

if command -v g++ >/dev/null 2>&1 && ! g++ --version 2>/dev/null | head -1 | grep -qi clang; then
  gp="$WORK/mf-gch"
  mkdir -p "$gp/inc"
  printf '#pragma once\n#define BIG 5\n' > "$gp/inc/big.h"
  printf '#pragma once\n#include "big.h"\nstruct S { int x; };\n' > "$gp/h.h"
  printf 'int f() { S s = {BIG}; return s.x; }\n' > "$gp/main.cc"
  mf_build_gch() { ( cd "$gp" && g++ -O2 -I inc -x c++-header -c h.h -o h.h.gch ); }
  mf_use_gch() {  # $1 log
    ( cd "$gp" && VCACHE_ROOTS="$gp=proj" VCACHE_LOG="$1" \
        "$VCACHE" g++ -O2 -MD -MF main.d -c -include h.h main.cc -o main.o ) 2>/dev/null
  }
  reset_cache
  mf_build_gch
  l=$(mf_log g1); mf_use_gch "$l"
  check "gcc: a .gch consumer compiles and misses" "$(misses)" "1"
  check "gcc: the preprocessor loads the PCH without its original include path" \
    "$(grep -c '\] preprocess: .*-fpch-preprocess' "$l")" "1"
  check "gcc: keyed on the .gch" "$(grep -c 'PCH .*h\.h\.gch is bytes' "$l")" "1"
  mf_use_gch "$(mf_log g2)"
  check "gcc: the next compile hits through the manifest" "$(manifest_hits)" "1"
  printf '#pragma once\n#define BIG 6\n' > "$gp/inc/big.h"
  mf_build_gch
  mf_use_gch "$(mf_log g3)"
  check "gcc: editing the .gch's header and rebuilding it misses" "$(misses)" "2"
  # gcc names the PCH in its -E output with %s, unescaped: a backslash in the
  # directory is the path's own. Included by its absolute name, so the pragma
  # carries the directory.
  bs="$WORK/pch-back\\slash"
  mkdir -p "$bs"
  printf '#pragma once\n#define BS 3\n' > "$bs/h.h"
  printf 'int f() { return BS; }\n' > "$bs/main.cc"
  ( cd "$bs" && g++ -O2 -x c++-header -c h.h -o h.h.gch )
  reset_cache
  for i in 1 2; do
    ( cd "$WORK" && "$VCACHE" g++ -O2 -c -include "$bs/h.h" "$bs/main.cc" -o "$bs/main.o" ) \
      2>/dev/null
  done
  check "gcc: a PCH under a directory holding a backslash is cached" "$(hits)/$(misses)" "1/1"
else
  skipped "g++ is not installed, or is clang"
fi

# A preprocessor hit records a state from its -E run, traced and given a
# depfile as a recording compile is. Editing a comment leaves the preprocessed
# text as it was and the state's digest stale: the next compile is served by
# the preprocessor, and the one after it by the manifest.
mkdir -p "$WORK/mf-pphit"
mf_pphit() {  # $1 compiler, $2 log, then environment assignments
  local cc=$1 log=$2; shift 2
  ( cd "$WORK/mf-pphit" && env "$@" VCACHE_MAP_CWD=0 VCACHE_LOG="$log" \
      "$VCACHE" "$cc" -O2 -c t.c -o t.o ) 2>/dev/null
}
pphit_recorded() { stat_of "pp hits recorded"; }
printf '#include "h.h"\nint six(void) { return SIX; }\n' > "$WORK/mf-pphit/t.c"
for cc in gcc clang; do
  if ! command -v "$cc" >/dev/null 2>&1; then
    skipped "$cc: not installed"
    continue
  fi
  reset_cache
  printf '/* one */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  l=$(mf_log "pphit1-$cc"); mf_pphit "$cc" "$l"
  check "$cc: the first compile misses and records a state" \
    "$(misses)/$(grep -c 'cxx manifest: stored 1 states' "$l")" "1/1"
  check "$cc: a miss records nothing from its -E run" \
    "$(grep -c 'recorded a state from the preprocessor run' "$l" || true)" "0"
  printf '/* two */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  l=$(mf_log "pphit2-$cc"); mf_pphit "$cc" "$l"
  check "$cc: a comment edit misses the manifest" \
    "$(grep -c 'rejected: .*h\.h changed' "$l")" "1"
  check "$cc: and hits through the preprocessor" \
    "$(grep -c '\] hit on disk$' "$l")/$(grep -c 'preprocessor skipped' "$l" || true)" "1/0"
  check "$cc: the -E run is given a depfile" \
    "$(grep -cE '\] preprocess: .* -MD -MF [^ ]*/pp\.d .*-E t\.c$' "$l")" "1"
  check "$cc: the hit records a state from the -E run" \
    "$(grep -c 'cxx manifest: recorded a state from the preprocessor run' "$l")" "1"
  if [[ "$(uname -s)" == Linux ]]; then
    check "$cc: from its trace, beside the stale state, which named the same key" \
      "$(grep -c 'cxx manifest: recorded from the trace' "$l")/$(grep -c 'cxx manifest: stored 2 states' "$l")" \
      "1/1"
  else
    check "$cc: from its depfile (no tracer here), beside the stale state" \
      "$(grep -c 'cxx manifest: stored 2 states' "$l")" "1"
  fi
  check "$cc: --show-stats counts it" "$(pphit_recorded)" "1"
  l=$(mf_log "pphit3-$cc"); mf_pphit "$cc" "$l"
  check "$cc: the next compile skips the preprocessor" \
    "$(grep -c 'state 1 of 2; preprocessor skipped' "$l")/$(grep -c '\] preprocess: ' "$l" || true)" \
    "1/0"
  check "$cc: and a manifest hit is not counted as recording" "$(pphit_recorded)" "1"
done

# A comment edit preprocesses to the same text, so its state names the key the
# state before it named. Both stay: after a revert the first one hits again.
for cc in gcc clang; do
  if ! command -v "$cc" >/dev/null 2>&1; then
    skipped "$cc: not installed"
    continue
  fi
  reset_cache
  printf '#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  cp "$WORK/mf-pphit/h.h" "$WORK/mf-pphit/h.h.orig"
  mf_pphit "$cc" "$(mf_log "revert1-$cc")" VCACHE_RECACHE=1
  l=$(mf_log "revert2-$cc"); mf_pphit "$cc" "$l"
  check "$cc revert: the second compile hits through the manifest" \
    "$(manifest_hits)/$(grep -c '\] preprocess: ' "$l" || true)" "1/0"
  echo '/* edited */' >> "$WORK/mf-pphit/h.h"
  l=$(mf_log "revert3-$cc"); mf_pphit "$cc" "$l"
  check "$cc revert: a comment line appended is a preprocessor hit, not a compile" \
    "$(pphit_recorded)/$(misses)" "1/1"
  check "$cc revert: which keeps the state from before the edit" \
    "$(grep -c 'cxx manifest: stored 2 states' "$l")" "1"
  cp "$WORK/mf-pphit/h.h.orig" "$WORK/mf-pphit/h.h"
  l=$(mf_log "revert4-$cc"); mf_pphit "$cc" "$l"
  check "$cc revert: restoring the header hits that state through the manifest" \
    "$(manifest_hits)/$(grep -c '\] preprocess: ' "$l" || true)" "2/0"
  check "$cc revert: and records nothing new" "$(pphit_recorded)" "1"
done

# With tracing off, gcc's -E run records from its depfile alone.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  reset_cache
  untraced=(VCACHE_CXX_MANIFEST_TRACE=0 VCACHE_CXX_MANIFEST_ABSENT_DEPS=0)
  printf '/* one */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  mf_pphit gcc "$(mf_log pphit-untraced1)" "${untraced[@]}"
  printf '/* two */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  l=$(mf_log pphit-untraced2); mf_pphit gcc "$l" "${untraced[@]}"
  check "gcc untraced: the preprocessor hit records from the depfile" \
    "$(grep -c 'tracing is off; recording from the depfile' "$l")/$(grep -c 'recorded a state from the preprocessor run' "$l")" \
    "1/1"
  check "gcc untraced: and not from a trace" \
    "$(grep -c 'recorded from the trace' "$l" || true)" "0"
  l=$(mf_log pphit-untraced3); mf_pphit gcc "$l" "${untraced[@]}"
  check "gcc untraced: the next compile skips the preprocessor" \
    "$(grep -c 'preprocessor skipped' "$l")/$(grep -c '\] preprocess: ' "$l" || true)" "1/0"
else
  skipped "gcc is not installed, or is clang"
fi

# The declines a miss applies hold for the -E run too: a header naming a time
# macro, and clang told to resolve paths against another directory.
if command -v gcc >/dev/null 2>&1; then
  reset_cache
  printf '/* one: __TIME__ */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  mf_pphit gcc "$(mf_log pphit-time1)"
  printf '/* two: __TIME__ */\n#define SIX 6\n' > "$WORK/mf-pphit/h.h"
  l=$(mf_log pphit-time2); mf_pphit gcc "$l"
  check "a preprocessor hit on a header naming __TIME__ records nothing" \
    "$(grep -c '\] hit on disk$' "$l")/$(grep -c 'not recording: .*h\.h uses __TIME__' "$l")/$(grep -c 'stored [0-9] states' "$l" || true)" \
    "1/1/0"
fi
if command -v clang >/dev/null 2>&1; then
  reset_cache
  mkdir -p "$WORK/mf-pphit-wd/sub"
  printf '/* one */\n#define SIX 6\n' > "$WORK/mf-pphit-wd/sub/h.h"
  printf '#include "h.h"\nint six(void) { return SIX; }\n' > "$WORK/mf-pphit-wd/sub/t.c"
  mf_pphit_wd() {  # $1 log
    ( cd "$WORK/mf-pphit-wd" && VCACHE_MAP_CWD=0 VCACHE_LOG="$1" \
        "$VCACHE" clang -working-directory=sub -O2 -c "$WORK/mf-pphit-wd/sub/t.c" -o t.o ) \
      2>/dev/null
  }
  mf_pphit_wd "$(mf_log pphit-wd1)"
  printf '/* two */\n#define SIX 6\n' > "$WORK/mf-pphit-wd/sub/h.h"
  l=$(mf_log pphit-wd2); mf_pphit_wd "$l"
  check "clang -working-directory: a preprocessor hit records nothing" \
    "$(grep -c '\] hit on disk$' "$l")/$(grep -c 'not recording: the compiler changes its working directory' "$l")" \
    "1/1"
  check "clang -working-directory: and its -E run gets no depfile" \
    "$(grep -c '\] preprocess: .*pp\.d' "$l" || true)" "0"
else
  skipped "clang: not installed"
fi

# --------------------------------------------------------------------------
section "19b. C/C++ manifest from the compiler's absent-path list"

# A gcc or clang built with the absent-deps patch prints `absent-deps-1`
# (clang `absent-deps-2`, whose
# list adds its driver's probes) after the version in -v, and given
# -fabsent-deps=FILE write there every path the preprocessor looked for and did
# not find. The trace still comes first, since it also sees what the
# driver reads and probes; where there is no tracer, a state takes its absent
# paths from that list. Most cases here run with VCACHE_TRACER naming nothing.
# The stub prints that banner around gcc, writes the lines of $STUB_ABSENT
# where the flag points and drops the flag; $STUB_DEPS_EXTRA joins the
# depfile, as the patch names there a header __has_include found and a PCH.
if command -v gcc >/dev/null 2>&1 && ! cc_is_clang; then
  ads="$WORK/mf-absent"
  mkdir -p "$ads"
  make_absent_stub() {  # $1 path, $2 banner token
    cat > "$1" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then
  gcc -v 2>&1 | sed 's/^\(gcc version .*\)\$/\1 $2/' >&2
  exit 0
fi
printf '%s|%s\n' "\${LD_PRELOAD:-none}" "\$*" >> "$ads/calls"
deps=; prev=
for a do
  shift
  case "\$a" in
    -fabsent-deps=*) cat "\${STUB_ABSENT:-/dev/null}" > "\${a#-fabsent-deps=}"; continue ;;
  esac
  if [ "\$prev" = -MF ]; then deps=\$a; fi
  prev=\$a
  set -- "\$@" "\$a"
done
gcc "\$@" || exit \$?
if [ -n "\$deps" ] && [ -n "\${STUB_DEPS_EXTRA:-}" ]; then
  sed -i "1s|: |: \$STUB_DEPS_EXTRA |" "\$deps"
fi
exit 0
EOF
    chmod +x "$1"
  }
  make_absent_stub "$ads/gcc-ad1" absent-deps-1
  make_absent_stub "$ads/gcc-ad2" absent-deps-2
  make_absent_stub "$ads/gcc-ad3" absent-deps-3
  absent_list() { printf '%s\n' "$@" > "$ads/list"; }
  absent_run() {  # $1 dir, $2 log, $3 compiler, then compiler arguments
    local dir=$1 log=$2 cc=$3; shift 3
    local tracer="$ads/no-such-tracer.so"
    if [[ "${ABSENT_TRACED:-0}" == 1 ]]; then tracer="$TOP/bin/vcache-fstrace.so"; fi
    ( cd "$dir" && STUB_ABSENT="$ads/list" VCACHE_TRACER="$tracer" VCACHE_MAP_CWD=0 \
        VCACHE_LOG="$log" "$VCACHE" "$cc" -O2 "$@" -c main.c -o m.o ) 2>/dev/null
  }
  absent_plain() {  # $1 dir, then compiler arguments
    local dir=$1; shift
    ( cd "$dir" && gcc -O2 "$@" -c main.c -o plain.o ) 2>/dev/null
  }
  same_object() { cmp -s "$1/m.o" "$1/plain.o" && echo same || echo differs; }
  shadow_tree() {  # $1 dir
    mkdir -p "$1/first" "$1/second"
    printf '#define V 2\n' > "$1/second/h.h"
    printf '#include "h.h"\nint v = V;\n' > "$1/main.c"
  }

  # The list is opt-in: by default a patched compiler without a tracer is not
  # asked for it, and records from the depfile alone.
  reset_cache
  d="$ads/default-off"
  shadow_tree "$d"
  absent_list first/h.h
  rm -f "$ads/calls"
  l=$(mf_log ad-default-off); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps lists are off by default" \
    "$(grep -c "absent-deps lists are off; not asking for the compiler's list" "$l")/$(grep -c -- '-fabsent-deps=' "$ads/calls" || true)" \
    "1/0"
  check "and --show-config says so" \
    "$("$VCACHE" --show-config | grep -c 'c/c++ manifest absent-deps lists: off')" "1"
  # The rest of this section, and the clang-style stub's, turn it on.
  export VCACHE_CXX_MANIFEST_ABSENT_DEPS=1

  # With a tracer the trace comes first, and the compiler is not asked for
  # its list.
  reset_cache
  d="$ads/traced"
  shadow_tree "$d"
  absent_list first/h.h
  rm -f "$ads/calls"
  l=$(mf_log ad-traced)
  ABSENT_TRACED=1 absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1 with a tracer: the state is recorded from the trace" \
    "$(grep -c 'cxx manifest: recorded from the trace' "$l")/$(grep -c 'absent list' "$l" || true)" \
    "1/0"
  check "absent-deps-1 with a tracer: the compile runs under it" \
    "$(grep -c 'vcache-fstrace\.so|.* -o [^ ]*/out main\.c$' "$ads/calls")" "1"
  check "absent-deps-1 with a tracer: and is given no -fabsent-deps=" \
    "$(grep -c -- '-fabsent-deps=' "$ads/calls" || true)" "0"

  # A header created earlier on the include path than the one recorded.
  reset_cache
  d="$ads/shadow"
  shadow_tree "$d"
  absent_list first/h.h
  rm -f "$ads/calls"
  l=$(mf_log ad-shadow1); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: without a tracer the state is recorded from the compiler's list" \
    "$(grep -cE "cxx manifest: recorded from the compiler's absent list: [0-9]+ files, 1 absent paths" "$l")" "1"
  check "absent-deps-1: and the log says why" \
    "$(grep -c "no tracer at '.*'; recording from the compiler's absent list" "$l")" "1"
  check "absent-deps-1: and not from a trace or the depfile alone" \
    "$(grep -cE 'recorded from the trace|recording from the depfile' "$l" || true)" "0"
  check "absent-deps-1: the recording compile and the -E run each get their own -fabsent-deps=" \
    "$(grep -c -- '-fabsent-deps=' "$ads/calls")/$(grep -c -- '-fabsent-deps=[^ ]*/absent -o [^ ]*/out main\.c$' "$ads/calls")/$(grep -c -- '-fabsent-deps=[^ ]*/pp-absent -E main\.c$' "$ads/calls")" \
    "2/1/1"
  check "absent-deps-1: and nothing runs under LD_PRELOAD" \
    "$(grep -vc '^none|' "$ads/calls" || true)" "0"
  absent_run "$d" "$(mf_log ad-shadow2)" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: the next compile hits through the manifest" "$(manifest_hits)" "1"
  printf '#define V 1\n' > "$d/first/h.h"
  absent_list
  l=$(mf_log ad-shadow3); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  absent_plain "$d" -I first -I second
  check "absent-deps-1: a header created at a listed path misses" \
    "$(grep -c 'rejected: .*first/h\.h exists now' "$l")" "1"
  check "absent-deps-1: and the object uses the new header" "$(same_object "$d")" "same"

  # __has_include: a probe that found nothing, then a header that appears and
  # goes again. gcc's __has_include decline does not apply to this compiler.
  reset_cache
  d="$ads/hasinc"
  mkdir -p "$d/inc"
  printf '#if __has_include("opt.h")\nint have_opt = 1;\n#else\nint have_opt = 0;\n#endif\n' \
    > "$d/main.c"
  absent_list opt.h inc/opt.h
  l=$(mf_log ad-hasinc1); absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: a file probing with __has_include records a state" \
    "$(grep -c "recorded from the compiler's absent list: .*, 2 absent paths" "$l")" "1"
  absent_run "$d" "$(mf_log ad-hasinc2)" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: which the next compile hits" "$(manifest_hits)" "1"
  printf '#pragma once\n' > "$d/inc/opt.h"
  absent_list opt.h
  l=$(mf_log ad-hasinc3)
  STUB_DEPS_EXTRA=inc/opt.h absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  absent_plain "$d" -I inc
  check "absent-deps-1: the probed header appearing misses" \
    "$(grep -c 'rejected: .*inc/opt\.h exists now' "$l")" "1"
  check "absent-deps-1: and the object sees it" "$(same_object "$d")" "same"
  rm -f "$d/inc/opt.h"
  absent_list opt.h inc/opt.h
  l=$(mf_log ad-hasinc4); absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  absent_plain "$d" -I inc
  check "absent-deps-1: removing it again rejects the state recorded with it" \
    "$(grep -c 'rejected: .*inc/opt\.h is gone' "$l")" "1"
  check "absent-deps-1: and hits the first" "$(grep -c 'state 2 of 2; preprocessor skipped' "$l")" "1"
  check "absent-deps-1: whose object matches the compiler's" "$(same_object "$d")" "same"

  # A .gch appearing beside a header the source includes.
  reset_cache
  d="$ads/gch"
  mkdir -p "$d"
  printf '#define V 3\n' > "$d/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$d/main.c"
  absent_list h.h.gch
  absent_run "$d" "$(mf_log ad-gch1)" "$ads/gcc-ad1"
  absent_run "$d" "$(mf_log ad-gch2)" "$ads/gcc-ad1"
  check "absent-deps-1: a header without a .gch hits through the manifest" "$(manifest_hits)" "1"
  ( cd "$d" && gcc -O2 -x c-header -c h.h -o h.h.gch )
  absent_list
  l=$(mf_log ad-gch3); STUB_DEPS_EXTRA=h.h.gch absent_run "$d" "$l" "$ads/gcc-ad1"
  check "absent-deps-1: a .gch appearing beside it misses" \
    "$(grep -c 'rejected: .*/h\.h\.gch exists now' "$l")" "1"
  # The depfile names that .gch, which the key does not cover, and not the
  # header it was built from. A time macro there is out of sight, so the .gch
  # is scanned like any file the depfile names, and declines the state.
  reset_cache
  printf '#define STAMP __TIME__\n' > "$d/h.h"
  printf '#include "h.h"\nconst char* t = STAMP;\n' > "$d/main.c"
  ( cd "$d" && gcc -O2 -x c-header -c h.h -o h.h.gch )
  l=$(mf_log ad-gch-time1); STUB_DEPS_EXTRA=h.h.gch absent_run "$d" "$l" "$ads/gcc-ad1"
  check "absent-deps-1: an unkeyed .gch whose header uses __TIME__ declines the state" \
    "$(grep -cE 'not recording: .*/h\.h\.gch uses __(DATE|TIME)__' "$l")" "1"
  l=$(mf_log ad-gch-time2); STUB_DEPS_EXTRA=h.h.gch absent_run "$d" "$l" "$ads/gcc-ad1"
  check "absent-deps-1: so the next compile is not a manifest hit" "$(manifest_hits)" "0"

  # This compiler's depfile names the PCH it read. One the key identifies is
  # left to the key: its bytes can differ between trees with one identity.
  reset_cache
  d="$ads/keyed"
  mkdir -p "$d"
  printf '#define V 4\n' > "$d/h.h"
  printf 'int v = V;\n' > "$d/main.c"
  ( cd "$d" && gcc -O2 -x c-header -c h.h -o h.h.gch )
  absent_list
  l=$(mf_log ad-keyed1)
  STUB_DEPS_EXTRA=h.h.gch absent_run "$d" "$l" "$ads/gcc-ad1" -include h.h
  check "absent-deps-1: a keyed PCH the depfile names records a state" \
    "$(grep -c "recorded from the compiler's absent list" "$l")" "1"
  STUB_DEPS_EXTRA=h.h.gch absent_run "$d" "$(mf_log ad-keyed2)" "$ads/gcc-ad1" -include h.h
  check "absent-deps-1: and the next compile with that PCH hits it" "$(manifest_hits)" "1"

  # An include directory that does not exist, listed as itself.
  reset_cache
  d="$ads/gen"
  mkdir -p "$d/inc"
  printf '#define V 2\n' > "$d/inc/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$d/main.c"
  absent_list gen
  l=$(mf_log ad-gen1); absent_run "$d" "$l" "$ads/gcc-ad1" -I gen -I inc
  check "absent-deps-1: a missing include directory is recorded" \
    "$(grep -c "recorded from the compiler's absent list: .*, 1 absent paths" "$l")" "1"
  absent_run "$d" "$(mf_log ad-gen2)" "$ads/gcc-ad1" -I gen -I inc
  check "absent-deps-1: and the next compile hits" "$(manifest_hits)" "1"
  mkdir -p "$d/gen"
  printf '#define V 1\n' > "$d/gen/h.h"
  absent_list
  l=$(mf_log ad-gen3); absent_run "$d" "$l" "$ads/gcc-ad1" -I gen -I inc
  absent_plain "$d" -I gen -I inc
  check "absent-deps-1: creating it with the header misses" \
    "$(grep -c 'rejected: .*/gen exists now' "$l")" "1"
  check "absent-deps-1: and the object uses that header" "$(same_object "$d")" "same"

  # A probe through a regular file fails with ENOTDIR: an earlier include
  # directory holds a file `sub` where a later one holds `sub/h.h`. Nothing can
  # appear there until `sub` becomes a directory, so the probe is absent, and
  # the state recorded with it must be served.
  reset_cache
  d="$ads/notdir"
  mkdir -p "$d/first" "$d/second/sub"
  printf 'not a directory\n' > "$d/first/sub"
  printf '#define V 2\n' > "$d/second/sub/h.h"
  printf '#include "sub/h.h"\nint v = V;\n' > "$d/main.c"
  absent_list first/sub/h.h
  l=$(mf_log ad-notdir1); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: a probe through a regular file is recorded" \
    "$(grep -c "recorded from the compiler's absent list: .*, 1 absent paths" "$l")" "1"
  l=$(mf_log ad-notdir2); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: and the next compile hits through the manifest" "$(manifest_hits)" "1"
  rm "$d/first/sub"
  mkdir -p "$d/first/sub"
  printf '#define V 1\n' > "$d/first/sub/h.h"
  absent_list
  l=$(mf_log ad-notdir3); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  absent_plain "$d" -I first -I second
  check "absent-deps-1: the file becoming a directory with the header misses" \
    "$(grep -c 'rejected: .*first/sub/h\.h exists now' "$l")" "1"
  check "absent-deps-1: and the object uses that header" "$(same_object "$d")" "same"

  # A listed path that exists is the compiler's fault: no state is stored.
  reset_cache
  d="$ads/exists"
  mkdir -p "$d/inc"
  printf '#define V 2\n' > "$d/inc/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$d/main.c"
  absent_list nothing.h inc/h.h
  l=$(mf_log ad-exists1); absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: a listed path that exists declines the state" \
    "$(grep -c "cxx manifest: not recording: the compiler listed .*/inc/h\.h as absent but it exists" "$l")" "1"
  check "absent-deps-1: and stores no manifest" \
    "$(grep -c 'cxx manifest: stored' "$l" || true)" "0"
  l=$(mf_log ad-exists2); absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: so the next compile finds no state" \
    "$(grep -c 'cxx manifest: none stored' "$l")/$(manifest_hits)" "1/0"

  # Tracing off: the list still supplies the absent paths.
  reset_cache
  d="$ads/hasinc"
  absent_list opt.h inc/opt.h
  l=$(mf_log ad-notrace)
  VCACHE_CXX_MANIFEST_TRACE=0 absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: VCACHE_CXX_MANIFEST_TRACE=0 records from the list" \
    "$(grep -c "recorded from the compiler's absent list: .*, 2 absent paths" "$l")" "1"
  check "absent-deps-1: and the log says tracing is off" \
    "$(grep -c "tracing is off; recording from the compiler's absent list" "$l")" "1"
  check "absent-deps-1: with no depfile-only fallback" \
    "$(grep -cE 'recording from the depfile|uses __has_include' "$l" || true)" "0"
  # With neither the list nor the trace, the depfile alone cannot show a probe
  # that found nothing, though this compiler's names a header one found: gcc's
  # __has_include decline stays.
  reset_cache
  l=$(mf_log ad-depfile-only)
  VCACHE_CXX_MANIFEST_TRACE=0 VCACHE_CXX_MANIFEST_ABSENT_DEPS=0 \
    absent_run "$d" "$l" "$ads/gcc-ad1" -I inc
  check "absent-deps-1: from the depfile alone, __has_include declines the state" \
    "$(grep -c 'tracing is off; recording from the depfile' "$l")/$(grep -c 'not recording: .*main\.c uses __has_include' "$l")" \
    "1/1"

  # Without a tracer, the switch off, a version vcache does not know, or a
  # compiler without the patch: the depfile alone.
  reset_cache
  rm -f "$ads/calls"
  d="$ads/off"
  shadow_tree "$d"
  absent_list first/h.h
  l=$(mf_log ad-off)
  VCACHE_CXX_MANIFEST_ABSENT_DEPS=0 absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "VCACHE_CXX_MANIFEST_ABSENT_DEPS=0 without a tracer records from the depfile" \
    "$(grep -c "no tracer at '.*'; recording from the depfile" "$l")/$(grep -c "absent-deps lists are off; not asking for the compiler's list" "$l")" \
    "1/1"
  check "the switch off passes no -fabsent-deps=" "$(grep -c -- '-fabsent-deps=' "$ads/calls" || true)" "0"
  check "VCACHE_CXX_MANIFEST_ABSENT_DEPS=0 shows in --show-config" \
    "$(VCACHE_CXX_MANIFEST_ABSENT_DEPS=0 "$VCACHE" --show-config | grep -c 'c/c++ manifest absent-deps lists: off')" "1"
  reset_cache
  rm -f "$ads/calls"
  l=$(mf_log ad-v3); absent_run "$d" "$l" "$ads/gcc-ad3" -I first -I second
  check "absent-deps-3 without a tracer records from the depfile, naming the version" \
    "$(grep -c "no tracer at '.*'; recording from the depfile" "$l")/$(grep -c 'the compiler reports absent-deps-3, a version this vcache does not read; not asking for its list' "$l")" \
    "1/1"
  check "absent-deps-3 passes no -fabsent-deps=" "$(grep -c -- '-fabsent-deps=' "$ads/calls" || true)" "0"
  reset_cache
  # Version 2 (clang listing its driver's probes too) writes the same list.
  rm -f "$ads/calls"
  l=$(mf_log ad-v2); absent_run "$d" "$l" "$ads/gcc-ad2" -I first -I second
  check "absent-deps-2 without a tracer records from the compiler's list" \
    "$(grep -c "no tracer at '.*'; recording from the compiler's absent list" "$l")/$(grep -cE "cxx manifest: recorded from the compiler's absent list: [0-9]+ files, 1 absent paths" "$l")" \
    "1/1"
  check "absent-deps-2: the recording compile and the -E run each get -fabsent-deps=" \
    "$(grep -c -- '-fabsent-deps=' "$ads/calls")" "2"
  reset_cache
  l=$(mf_log ad-stock); absent_run "$d" "$l" gcc -I first -I second
  check "a compiler without the marker and without a tracer records from the depfile" \
    "$(grep -c "no tracer at '.*'; recording from the depfile" "$l")/$(grep -c -- '-fabsent-deps=' "$l" || true)" \
    "1/0"

  # The caller's own -fabsent-deps= is a second output, and still declined.
  reset_cache
  ( cd "$d" && STUB_ABSENT="$ads/list" "$VCACHE" "$ads/gcc-ad1" -O2 -I first -I second \
      -fabsent-deps=mine.absent -c main.c -o m.o ) 2>/dev/null
  check "a caller's own -fabsent-deps= is declined" "$(uncacheable)" "1"

  # Absent paths are canonicalised through the roots, so a tree at another
  # path hits the state another recorded and checks its own include path.
  reset_cache
  for t in xa xb; do shadow_tree "$ads/$t"; done
  absent_tree() {  # $1 tree, $2 log
    absent_list "$ads/$1/first/h.h"
    ( cd "$ads/$1" && STUB_ABSENT="$ads/list" VCACHE_TRACER="$ads/no-such-tracer.so" \
        VCACHE_ROOTS="$ads/$1=proj" VCACHE_LOG="$2" "$VCACHE" "$ads/gcc-ad1" -O2 -I "$ads/$1/first" -I second -c main.c -o m.o ) \
      2>/dev/null
  }
  l=$(mf_log ad-xa1); absent_tree xa "$l"
  check "absent-deps-1: one tree records from the list" \
    "$(grep -c "recorded from the compiler's absent list" "$l")" "1"
  l=$(mf_log ad-xb1); absent_tree xb "$l"
  check "absent-deps-1: another tree hits that state" "$(grep -c 'preprocessor skipped' "$l")" "1"
  printf '#define V 1\n' > "$ads/xb/first/h.h"
  l=$(mf_log ad-xb2); absent_tree xb "$l"
  ( cd "$ads/xb" && gcc -O2 -I "$ads/xb/first" -I second -c main.c -o plain.o ) 2>/dev/null
  check "absent-deps-1: a header created on that tree's include path misses there" \
    "$(grep -c "rejected: $ads/xb/first/h\.h exists now" "$l")" "1"
  check "absent-deps-1: and its object uses it" "$(same_object "$ads/xb")" "same"
  l=$(mf_log ad-xa2); absent_tree xa "$l"
  check "absent-deps-1: while the first tree still hits" "$(grep -c 'preprocessor skipped' "$l")" "1"

  # A preprocessor hit records from the list its -E run wrote.
  reset_cache
  d="$ads/pphit"
  shadow_tree "$d"
  printf '/* one */\n#define V 2\n' > "$d/second/h.h"
  absent_list first/h.h
  absent_run "$d" "$(mf_log ad-pphit1)" "$ads/gcc-ad1" -I first -I second
  printf '/* two */\n#define V 2\n' > "$d/second/h.h"
  rm -f "$ads/calls"
  l=$(mf_log ad-pphit2); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: a preprocessor hit records from its -E run's list" \
    "$(grep -c "recorded from the compiler's absent list: .*, 1 absent paths" "$l")/$(grep -c 'recorded a state from the preprocessor run' "$l")" \
    "1/1"
  check "absent-deps-1: which only the -E run was given" \
    "$(grep -c -- '-fabsent-deps=' "$ads/calls")/$(grep -c -- '-fabsent-deps=[^ ]*/pp-absent -E main\.c$' "$ads/calls")" \
    "1/1"
  l=$(mf_log ad-pphit3); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: the next compile skips the preprocessor" \
    "$(grep -c 'preprocessor skipped' "$l")" "1"
  printf '#define V 1\n' > "$d/first/h.h"
  absent_list
  l=$(mf_log ad-pphit4); absent_run "$d" "$l" "$ads/gcc-ad1" -I first -I second
  check "absent-deps-1: and a header created at a path the -E run's list named misses" \
    "$(grep -c 'rejected: .*first/h\.h exists now' "$l")/$(misses)" "1/2"
else
  skipped "absent-deps lists: gcc is not installed, or is clang"
fi

# The same through a clang-style stub: the banner is clang's, and the list
# spells a probe relative to the working directory, through `..` where the
# include path does.
export VCACHE_CXX_MANIFEST_ABSENT_DEPS=1
if command -v clang >/dev/null 2>&1; then
  adc="$WORK/mf-absent-clang"
  mkdir -p "$adc"
  cat > "$adc/clang-ad1" <<EOF
#!/bin/sh
if [ "\$1" = "-v" ]; then
  clang -v 2>&1 | sed 's/^\(.*clang version .*\)\$/\1 absent-deps-1/' >&2
  exit 0
fi
printf '%s|%s\n' "\${LD_PRELOAD:-none}" "\$*" >> "$adc/calls"
for a do
  shift
  case "\$a" in
    -fabsent-deps=*) cat "\${STUB_ABSENT:-/dev/null}" > "\${a#-fabsent-deps=}"; continue ;;
  esac
  set -- "\$@" "\$a"
done
exec clang "\$@"
EOF
  chmod +x "$adc/clang-ad1"
  clang_absent_run() {  # $1 cwd, $2 log, then compiler arguments
    local dir=$1 log=$2; shift 2
    ( cd "$dir" && STUB_ABSENT="$adc/list" VCACHE_TRACER="$adc/no-such-tracer.so" \
        VCACHE_MAP_CWD=0 VCACHE_LOG="$log" "$VCACHE" "$adc/clang-ad1" -O2 "$@" ) 2>/dev/null
  }

  # Shadowing, from a build directory with `..` include paths.
  reset_cache
  d="$adc/shadow"
  mkdir -p "$d/build" "$d/first" "$d/second"
  printf '#define V 2\n' > "$d/second/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$d/main.c"
  printf '../first/h.h\n' > "$adc/list"
  l=$(mf_log adc-shadow1)
  clang_absent_run "$d/build" "$l" -I ../first -I ../second -c ../main.c -o m.o
  check "clang absent-deps-1: the state is recorded from the compiler's list" \
    "$(grep -c "recorded from the compiler's absent list: .*, 1 absent paths" "$l")" "1"
  clang_absent_run "$d/build" "$(mf_log adc-shadow2)" -I ../first -I ../second -c ../main.c -o m.o
  check "clang absent-deps-1: the next compile hits through the manifest" "$(manifest_hits)" "1"
  printf '#define V 1\n' > "$d/first/h.h"
  : > "$adc/list"
  l=$(mf_log adc-shadow3)
  clang_absent_run "$d/build" "$l" -I ../first -I ../second -c ../main.c -o m.o
  ( cd "$d/build" && clang -O2 -I ../first -I ../second -c ../main.c -o plain.o ) 2>/dev/null
  check "clang absent-deps-1: a header created at a probe spelled through .. misses" \
    "$(grep -c 'rejected: .*build/\.\./first/h\.h exists now' "$l")" "1"
  check "clang absent-deps-1: and the object uses it" \
    "$(cmp -s "$d/build/m.o" "$d/build/plain.o" && echo same || echo differs)" "same"

  # Under -working-directory, clang's relative probes are relative to that
  # directory, not to where it runs, so its list is not asked for.
  reset_cache
  rm -f "$adc/calls"
  d="$adc/wd"
  mkdir -p "$d/build" "$d/second"
  printf '#define V 2\n' > "$d/second/h.h"
  printf '#include "h.h"\nint v = V;\n' > "$d/main.c"
  printf 'first/h.h\n' > "$adc/list"
  l=$(mf_log adc-wd)
  clang_absent_run "$d/build" "$l" "-working-directory=$d" -I first -I "$d/second" \
    -c "$d/main.c" -o m.o
  check "clang absent-deps-1: -working-directory does not ask for the list" \
    "$(grep -c "working-directory is set; not asking for the compiler's list" "$l")/$(grep -c -- '-fabsent-deps=' "$adc/calls" || true)" \
    "1/0"
else
  skipped "absent-deps lists through a clang-style stub: clang is not installed"
fi
unset VCACHE_CXX_MANIFEST_ABSENT_DEPS

# The driver reads some variables before any header: an SDK, a deployment
# target, clang's CCC_OVERRIDE_OPTIONS. Neither key may ignore them.
if command -v clang >/dev/null 2>&1; then
  mkdir -p "$WORK/drv"
  printf 'int f(int *p) { int s = 0; for (int i = 0; i < 100; i++) s += p[i]; return s; }\n#ifdef FOO\nint foo(void) { return 1; }\n#endif\n' \
    > "$WORK/drv/s.c"
  drv() { ( cd "$WORK/drv" && env "$@" "$VCACHE" clang -c s.c -o s.o ) 2>/dev/null; }
  reset_cache
  drv VCACHE_CXX_MANIFEST=0
  drv VCACHE_CXX_MANIFEST=0 CCC_OVERRIDE_OPTIONS=+-O2
  check "preprocessor mode: CCC_OVERRIDE_OPTIONS adding -O2 misses" "$(misses)" "2"
  ( cd "$WORK/drv" && CCC_OVERRIDE_OPTIONS=+-O2 clang -c s.c -o ref.o ) 2>/dev/null
  check "and the object is the -O2 one" \
    "$(cmp -s "$WORK/drv/s.o" "$WORK/drv/ref.o" && echo same)" "same"
  reset_cache
  drv
  drv
  check "manifest mode: a repeat compile hits through the manifest" "$(manifest_hits)" "1"
  drv CCC_OVERRIDE_OPTIONS=+-DFOO
  check "manifest mode: CCC_OVERRIDE_OPTIONS adding -DFOO misses" "$(misses)" "2"
  check "and the object has the code -DFOO enables" \
    "$(nm "$WORK/drv/s.o" 2>/dev/null | grep -c 'foo')" "1"
else
  skipped "clang is not installed"
fi

# A clang header map (-I m.hmap) remaps include names, and no depfile names it.
if command -v clang >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  mkdir -p "$WORK/hmap/a" "$WORK/hmap/b"
  echo 'int from_a(void) { return 1; }' > "$WORK/hmap/a/h.h"
  echo 'int from_b(void) { return 2; }' > "$WORK/hmap/b/h.h"
  printf '#include "h.h"\nint f(void) { return 0; }\n' > "$WORK/hmap/s.c"
  mkhmap() {  # $1 output, $2 include name, $3 target path
    python3 -I - "$@" << 'PY'
import struct, sys
out, key, target = sys.argv[1:4]
prefix, suffix = target.rsplit('/', 1)
strings = b'\0'
def add(s):
    global strings
    off = len(strings); strings += s.encode() + b'\0'; return off
k, p, x = add(key), add(prefix + '/'), add(suffix)
buckets = [(0, 0, 0)] * 4
buckets[sum(ord(c.lower()) * 13 for c in key) & 3] = (k, p, x)
data = struct.pack('<IHHIIII', 0x686D6170, 1, 0, 24 + 12 * 4, 1, 4, len(target))
for b in buckets: data += struct.pack('<III', *b)
open(out, 'wb').write(data + strings)
PY
  }
  hm() { ( cd "$WORK/hmap" && "$VCACHE" clang -I m.hmap -c s.c -o s.o ) 2>/dev/null; }
  reset_cache
  mkhmap "$WORK/hmap/m.hmap" h.h "$WORK/hmap/a/h.h"
  hm; hm
  check "a header-map compile hits through the manifest" "$(manifest_hits)" "1"
  mkhmap "$WORK/hmap/m.hmap" h.h "$WORK/hmap/b/h.h"
  hm
  check "remapping the header in the map misses" "$(misses)" "2"
  check "and the object has the newly mapped header's code" \
    "$(nm "$WORK/hmap/s.o" 2>/dev/null | grep -c 'from_b')" "1"
else
  skipped "header maps need clang and python3"
fi

# clang reads more options, -O and -D included, out of a --config file. Its
# contents key both modes.
if command -v clang >/dev/null 2>&1; then
  mkdir -p "$WORK/ccfg"
  printf 'int f(int *p) { int s = 0; for (int i = 0; i < 100; i++) s += p[i]; return s; }\n#ifdef FOO\nint foo(void) { return 1; }\n#endif\n' \
    > "$WORK/ccfg/s.c"
  # Spelled --config FILE: clang before 16 rejects --config=FILE.
  cfgcc() { ( cd "$WORK/ccfg" && env "$@" "$VCACHE" clang --config "$WORK/ccfg/my.cfg" -c s.c -o s.o ) 2>/dev/null; }
  reset_cache
  echo '-O0' > "$WORK/ccfg/my.cfg"
  cfgcc VCACHE_CXX_MANIFEST=0
  echo '-O2' > "$WORK/ccfg/my.cfg"
  cfgcc VCACHE_CXX_MANIFEST=0
  check "preprocessor mode: editing a --config file from -O0 to -O2 misses" "$(misses)" "2"
  ( cd "$WORK/ccfg" && clang --config "$WORK/ccfg/my.cfg" -c s.c -o ref.o ) 2>/dev/null
  check "and the object is the -O2 one" \
    "$(cmp -s "$WORK/ccfg/s.o" "$WORK/ccfg/ref.o" && echo same)" "same"
  reset_cache
  echo '-O2' > "$WORK/ccfg/my.cfg"
  cfgcc; cfgcc
  check "manifest mode: a --config compile hits through the manifest" "$(manifest_hits)" "1"
  echo '-O2 -DFOO' > "$WORK/ccfg/my.cfg"
  cfgcc
  check "manifest mode: adding -DFOO to the --config file misses" "$(misses)" "2"
  check "and the object has the code -DFOO enables" \
    "$(nm "$WORK/ccfg/s.o" 2>/dev/null | grep -c 'foo')" "1"
else
  skipped "--config needs clang"
fi

# Digests of settled files are memoised under filehash/, which --clear empties
# along with the entries.
reset_cache
mkdir -p "$WORK/memo"
printf 'int old_header(void);\n' > "$WORK/memo/h.h"
printf '#include "h.h"\nint m(void) { return 0; }\n' > "$WORK/memo/m.c"
perl -e 'utime time - 3600, time - 3600, @ARGV' "$WORK/memo/h.h" "$WORK/memo/m.c"
# A digest is memoised only once the file's ctime, which nothing can backdate,
# is two seconds old too (file_memo.cc); a fast host compiles before that.
sleep 3
( cd "$WORK/memo" && "$VCACHE" gcc -c m.c -o m.o ) 2>/dev/null
( cd "$WORK/memo" && "$VCACHE" gcc -c m.c -o m.o ) 2>/dev/null
check "settled files' digests are memoised under filehash/" \
  "$([[ -n "$(ls -A "$VCACHE_DIR/filehash" 2>/dev/null)" ]] && echo yes)" "yes"
"$VCACHE" --clear >/dev/null
check "--clear empties filehash/ with the entries" \
  "$([[ -d "$VCACHE_DIR/filehash" ]] && echo kept || echo removed)" "removed"

# A root given through a symlink localises to that spelling, while the working
# directory is the resolved one; the state must still find its source.
ln -s "$WORK/mf-a" "$WORK/mf-alias"
reset_cache
l=$(mf_log alias)
( cd "$WORK/mf-a" && VCACHE_ROOTS="$WORK/mf-alias=proj" VCACHE_LOG="$l" \
    "$VCACHE" gcc -O2 -I inc -c src/top.c -o top.o ) 2>/dev/null
check "a root given through a symlink still records a state" \
  "$(grep -c 'cxx manifest: stored 1 states' "$l")" "1"
rm -f "$WORK/mf-alias"

unset VCACHE_CXX_MANIFEST

# --------------------------------------------------------------------------
section "--show-stats breaks decisions down by reason"

# The positional counters say how many invocations were declined; the reason
# rows say which rule declined them, under the same names the log uses.
reason_row() { printf '  %-20s%s' "$1" "$2"; }
uncacheable_block() {
  "$VCACHE" --show-stats | awk '/^uncacheable /{ shown = 1; print; next }
                                shown && /^  /{ print; next }
                                { shown = 0 }'
}

reset_cache
mkdir -p "$WORK/reasons"
printf 'int r(void){return 3;}\nint main(void){return r() - 3;}\n' > "$WORK/reasons/r.c"
"$VCACHE" --zero-stats >/dev/null
( cd "$WORK/reasons" && VCACHE_ROOTS="$WORK/reasons=proj" "$VCACHE" gcc -c r.c -o r.o ) 2>/dev/null
( cd "$WORK/reasons" && VCACHE_ROOTS="$WORK/reasons=proj" "$VCACHE" gcc -c r.c -o r.o ) 2>/dev/null
( cd "$WORK/reasons" && "$VCACHE" cc r.o -o r ) 2>/dev/null
( cd "$WORK/reasons" && "$VCACHE" gcc -E r.c -o r.i ) 2>/dev/null
expected_uncacheable=2
expected_block="$(printf 'uncacheable         2\n%s\n%s' \
  "$(reason_row link 1)" "$(reason_row 'preprocess only' 1)")"
if command -v rustc >/dev/null 2>&1; then
  printf 'pub fn f() -> i32 { 3 }\n' > "$WORK/reasons/lib.rs"
  ( cd "$WORK/reasons" && "$VCACHE" rustc --crate-name reasons --crate-type lib \
      --emit=link lib.rs ) 2>/dev/null
  expected_uncacheable=3
  expected_block="$(printf 'uncacheable         3\n%s\n%s\n%s' "$(reason_row link 1)" \
    "$(reason_row 'no --out-dir' 1)" "$(reason_row 'preprocess only' 1)")"
else
  skipped "rustc without --out-dir (no rustc on PATH)"
fi

check "the compile missed once" "$(misses)" "1"
check "and hit once" "$(hits)" "1"
check "and stored one entry" "$(stat_of 'entries stored')" "1"
check "the link, -E and rustc runs are uncacheable" "$(uncacheable)" "$expected_uncacheable"
check "nothing failed to preprocess" "$(stat_of 'preprocess failed')" "0"
check "each uncacheable run is listed under its reason" "$(uncacheable_block)" "$expected_block"
check "no passthrough row when nothing fell back" \
  "$("$VCACHE" --show-stats | grep -c '^passthrough' || true)" "0"
check "the stats file keeps the ten positional lines first" \
  "$(head -10 "$VCACHE_DIR/stats" | grep -cE '^[0-9]+$')" "10"
check "followed by one reason line per reason" \
  "$(tail -n +11 "$VCACHE_DIR/stats" | grep -cE $'^reason\t[^\t]+\t[0-9]+$')" \
  "$((expected_uncacheable))"
"$VCACHE" --zero-stats >/dev/null
check "--zero-stats clears the reasons" "$("$VCACHE" --show-stats | grep -c '^  ' || true)" "0"

section "10a. Compile sessions"
if command -v python3 >/dev/null 2>&1; then
  python3 "$TOP/tests/daemon_session_test.py" "$VCACHE" "$WORK/compile-sessions" \
    > "$WORK/compile-sessions.report" 2> "$WORK/compile-sessions.errors"
  session_test_exit=$?
  while IFS='|' read -r outcome message; do
    case "$outcome" in
      PASS) ok "$message" ;;
      SKIP) skipped "$message" ;;
      *) bad "$message" ;;
    esac
  done < "$WORK/compile-sessions.report"
  check "compile session integration driver completes" "$session_test_exit" "0"
  if [[ "$session_test_exit" != 0 ]]; then cat "$WORK/compile-sessions.errors"; fi
else
  bad "compile session integration requires python3"
fi

section "10b. Single-flight"
if command -v python3 >/dev/null 2>&1; then
  run_bounded 120 python3 "$TOP/tests/daemon_lease_test.py" "$VCACHE" "$WORK/single-flight" \
    > "$WORK/single-flight.report" 2> "$WORK/single-flight.errors"
  lease_test_exit=$?
  while IFS='|' read -r outcome message; do
    case "$outcome" in
      PASS) ok "$message" ;;
      SKIP) skipped "$message" ;;
      *) bad "$message" ;;
    esac
  done < "$WORK/single-flight.report"
  check "single-flight integration driver completes" "$lease_test_exit" "0"
  if [[ "$lease_test_exit" != 0 ]]; then cat "$WORK/single-flight.errors"; fi
else
  bad "single-flight integration requires python3"
fi

section "10d. Elastic jobserver"
if command -v python3 >/dev/null 2>&1; then
  run_bounded 120 python3 "$TOP/tests/daemon_elastic_test.py" "$VCACHE" "$WORK/elastic" \
    "$TOP/bin/vcache_test" > "$WORK/elastic.report" 2> "$WORK/elastic.errors"
  elastic_test_exit=$?
  while IFS='|' read -r outcome message; do
    case "$outcome" in
      PASS) ok "$message" ;;
      SKIP) skipped "$message" ;;
      *) bad "$message" ;;
    esac
  done < "$WORK/elastic.report"
  check "elastic jobserver integration driver completes" "$elastic_test_exit" "0"
  if [[ "$elastic_test_exit" != 0 ]]; then cat "$WORK/elastic.errors"; fi
else
  bad "elastic jobserver integration requires python3"
fi

section "10c. Memory admission"
if command -v python3 >/dev/null 2>&1; then
  run_bounded 120 python3 "$TOP/tests/daemon_admission_test.py" "$VCACHE" "$WORK/admission" \
    "$TOP/bin/vcache_test" > "$WORK/admission.report" 2> "$WORK/admission.errors"
  admission_test_exit=$?
  while IFS='|' read -r outcome message; do
    case "$outcome" in
      PASS) ok "$message" ;;
      SKIP) skipped "$message" ;;
      *) bad "$message" ;;
    esac
  done < "$WORK/admission.report"
  check "memory admission integration driver completes" "$admission_test_exit" "0"
  if [[ "$admission_test_exit" != 0 ]]; then cat "$WORK/admission.errors"; fi
else
  bad "memory admission integration requires python3"
fi

section "10e. Nested admission"
# A compiler or linker running under a reservation can start vcache again
# (rustc's linker through masquerade). The daemon already samples that child
# as part of the parent's tree, so the child must not queue for memory of its
# own behind the reservation it is part of.
"$VCACHE" --stop-daemon >/dev/null 2>&1 || true
reset_cache
mkdir -p "$WORK/nested"
printf 'int outer(void) { return 1; }\n' > "$WORK/nested/outer.c"
printf 'int inner(void) { return 2; }\n' > "$WORK/nested/inner.c"
cat > "$WORK/nested/cc" << EOF
#!/bin/sh
# The preprocessor run and the banner probe are the compiler's own; only the
# compile proper is wrapped.
for arg in "\$@"; do
  if [ "\$arg" = "-E" ] || [ "\$arg" = "-v" ]; then exec gcc "\$@"; fi
done
printf '%s\n' "\${VCACHE_MEMORY_RESERVED:-unset}" > "$WORK/nested/marker"
VCACHE_LOG="$WORK/nested/inner.log" "$VCACHE" gcc -c "$WORK/nested/inner.c" \
  -o "$WORK/nested/inner.o"
exec gcc "\$@"
EOF
chmod +x "$WORK/nested/cc"
( cd "$WORK/nested" && VCACHE_DAEMON=auto VCACHE_DAEMON_ADMISSION=1 \
    VCACHE_DAEMON_IDLE_TIMEOUT=60 VCACHE_COMPILER_CHECK=mtime \
    VCACHE_LOG="$WORK/nested/outer.log" \
    "$VCACHE" "$WORK/nested/cc" -c outer.c -o outer.o ) >/dev/null 2>&1
check "a reserved compiler sees the reservation marker" \
  "$(cat "$WORK/nested/marker" 2>/dev/null)" "1"
check "the outer compile reserved memory" \
  "$([[ "$(grep -c 'reserve: granted' "$WORK/nested/outer.log" 2>/dev/null)" -ge 1 ]] && echo yes)" "yes"
check "a vcache inside the reservation does not reserve again" \
  "$(grep -c 'not reserving again' "$WORK/nested/inner.log" 2>/dev/null)" "1"
check "and sends no reserve request of its own" \
  "$(grep -c 'reserve: granted' "$WORK/nested/inner.log" 2>/dev/null || true)" "0"
check "both nested compiles produce objects" \
  "$([[ -s "$WORK/nested/outer.o" && -s "$WORK/nested/inner.o" ]] && echo yes)" "yes"
"$VCACHE" --stop-daemon >/dev/null 2>&1 || true

# --------------------------------------------------------------------------
printf '\n\033[1mintegration: %d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
