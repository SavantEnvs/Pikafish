#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

NNUE=/opt/toolchains/deps/pikafish-nnue-071aefc0/pikafish.nnue
OUT="$SRC/mayhem/out"
mkdir -p "$OUT/fuzz" "$SRC/mayhem/build-fuzz" "$SRC/mayhem/build-afl"

# Upstream's sources, as its Makefile lists them (SRCS, minus the universal-binary helpers),
# without main.cpp: each target brings its own entry point.
mapfile -t SRCS < <(cd src && find . \( -path ./universal -o -path ./temp_builds \) -prune -o \
                      \( -name '*.cpp' -o -name '*.S' \) -print | sed 's|^\./||' | grep -v '^main\.cpp$' | sort)

# Upstream's x86-64-sse41-popcnt ARCH defines (portable), C++17. No -DNDEBUG: keep upstream's
# asserts on in the fuzz builds (its `debug=yes` build), so a broken invariant aborts.
ARCH_FLAGS="-m64 -DIS_64BIT -msse -msse2 -msse3 -mssse3 -msse4.1 -mpopcnt -DUSE_POPCNT -DUSE_SSE41 -DUSE_SSSE3 -DUSE_SSE2 -DARCH=x86-64-sse41-popcnt"
CXXSTD="-std=c++17 -fno-exceptions"

# compile_all <compiler-c> <compiler-c++> <objdir> <flags...>: objects for every upstream source.
compile_all() {
  local cc="$1" cxx="$2" dir="$3"; shift 3
  local pids=() n=0 src obj
  for src in "${SRCS[@]}"; do
    obj="$dir/$(echo "${src%.*}" | tr / _).o"
    if [ "${src##*.}" = S ]; then
      "$cc" "$@" $ARCH_FLAGS -c "src/$src" -o "$obj" &
    else
      "$cxx" "$@" $ARCH_FLAGS $CXXSTD -c "src/$src" -o "$obj" &
    fi
    pids+=($!); n=$((n + 1))
    if [ $((n % MAYHEM_JOBS)) -eq 0 ]; then for p in "${pids[@]}"; do wait "$p"; done; pids=(); fi
  done
  for p in "${pids[@]}"; do wait "$p"; done
}

# 1) libFuzzer build of the project (ASan+UBSan, SanCov) for the network-file targets.
FUZZ_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1 -fsanitize=fuzzer-no-link"
compile_all "$CC" "$CXX" mayhem/build-fuzz $FUZZ_FLAGS
"$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o mayhem/build-fuzz/lsan_off.o
"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o mayhem/build-fuzz/standalone_main.o
for t in nnue_file nnue_params; do
  extra=""; [ "$t" = nnue_params ] && extra="-DNNUE_ZSTD_FRAME"
  "$CXX" $FUZZ_FLAGS $ARCH_FLAGS $CXXSTD $extra -Isrc -c mayhem/harnesses/nnue_load_fuzzer.cpp -o "mayhem/build-fuzz/h_$t.o"
done
LIBOBJS=( $(for s in "${SRCS[@]}"; do echo "mayhem/build-fuzz/$(echo "${s%.*}" | tr / _).o"; done) )
for t in nnue_file nnue_params; do
  "$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "mayhem/build-fuzz/h_$t.o" "${LIBOBJS[@]}" \
      mayhem/build-fuzz/lsan_off.o -lpthread -o "$OUT/fuzz/$t"
  "$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS mayhem/build-fuzz/standalone_main.o "mayhem/build-fuzz/h_$t.o" "${LIBOBJS[@]}" \
      mayhem/build-fuzz/lsan_off.o -lpthread -o "$OUT/fuzz/$t-standalone"
done

# 2) AFL build of the project (ASan+UBSan) for the UCI command-stream target: a file-input
#    binary, because upstream exit()s on a bad command argument. It is its own reproducer.
AFL_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS -O1"
compile_all afl-clang-fast afl-clang-fast++ mayhem/build-afl $AFL_FLAGS
afl-clang-fast++ $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o mayhem/build-afl/lsan_off.o
afl-clang-fast++ $AFL_FLAGS $ARCH_FLAGS $CXXSTD -Isrc -c mayhem/harnesses/uci_main.cpp -o mayhem/build-afl/uci_main.o
AFLOBJS=( $(for s in "${SRCS[@]}"; do echo "mayhem/build-afl/$(echo "${s%.*}" | tr / _).o"; done) )
afl-clang-fast++ $SANITIZER_FLAGS $DEBUG_FLAGS mayhem/build-afl/uci_main.o "${AFLOBJS[@]}" mayhem/build-afl/lsan_off.o \
    -lpthread -o "$OUT/pikafish_uci"
# The engine loads pikafish.nnue from its binary's directory.
ln -sf "$NNUE" "$OUT/pikafish.nnue"

# 3) Upstream's own build, NORMAL flags, for mayhem/test.sh (its Makefile skips the network
#    download when src/pikafish.nnue exists).
cp -f "$NNUE" src/pikafish.nnue
env -u CFLAGS -u CXXFLAGS -u LDFLAGS make -C src -j"$MAYHEM_JOBS" build ARCH=x86-64-sse41-popcnt COMP=clang \
    EXTRACXXFLAGS="$COVERAGE_FLAGS" EXTRALDFLAGS="$COVERAGE_FLAGS"
test -x src/pikafish
