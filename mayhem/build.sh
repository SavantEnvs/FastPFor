#!/usr/bin/env bash
#
# mayhem/build.sh — build the FastPFOR fuzz harnesses (+ standalone reproducers) and the project's
# OWN test suites. FastPFOR is a self-contained CMake C/C++ library; its only external build-time
# dependency is GoogleTest (pulled by CPM for the unittest/ suite). We pre-fetch GoogleTest + CPM
# into an in-image cache ONCE (guarded by an existence check) so the build is idempotent and the
# air-gapped re-run (docker run --network none bash mayhem/build.sh) resolves it offline.
set -euo pipefail

# clang rejects an empty SOURCE_DATE_EPOCH — unset rather than pass "".
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build contract from the base image (override-able). SANITIZER_FLAGS uses `=` so an explicit empty
# value (the sanitizer off-switch) is honored; DEBUG_FLAGS carries DWARF<4 independently.
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${STANDALONE_FUZZ_MAIN:=/opt/mayhem/StandaloneFuzzTargetMain.c}"
# SanitizerCoverage for the LIBRARY so libFuzzer is coverage-guided on the codecs themselves
# (ASan/UBSan alone add NO coverage). -fsanitize=fuzzer-no-link instruments without pulling in the
# libFuzzer main, so the static lib links into BOTH the fuzzer (with the engine) and the standalone
# reproducer (without).
: "${FUZZ_COV:=-fsanitize=fuzzer-no-link}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE STANDALONE_FUZZ_MAIN FUZZ_COV MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
HDR="$SRC/headers"

# FastPFOR's SIMD kernels need SSE4.2 as a baseline. Force PORTABLE mode (-msse4.2) instead of the
# project's default -march=native: native bakes the build host's exact ISA into the binary, which can
# fault (SIGILL) if the fuzz/triage host has a narrower CPU. -msse4.2 is reproducible and sufficient.
SIMD_MODE=portable

# ---------------------------------------------------------------------------
# 0) Pre-seed the CPM / GoogleTest cache so the unittest build is air-gapped + idempotent.
#    On the FIRST build (network up, in `docker build`) we fetch into $CPM_SOURCE_CACHE, which is
#    persisted in the image layer; on any offline re-run the files already exist and we skip the
#    fetch. We point CMake at the cache via CPM_SOURCE_CACHE + CPM_USE_LOCAL_PACKAGES=OFF.
# ---------------------------------------------------------------------------
export CPM_SOURCE_CACHE="$SRC/.cpm-cache"
GTEST_TAG="v1.17.0"
CPM_VER="0.42.0"
mkdir -p "$CPM_SOURCE_CACHE/cpm"
if [ ! -f "$CPM_SOURCE_CACHE/cpm/CPM_${CPM_VER}.cmake" ]; then
  echo "[build] fetching CPM ${CPM_VER} into cache"
  curl -fsSL "https://github.com/cpm-cmake/CPM.cmake/releases/download/v${CPM_VER}/CPM.cmake" \
       -o "$CPM_SOURCE_CACHE/cpm/CPM_${CPM_VER}.cmake"
fi
if [ ! -d "$CPM_SOURCE_CACHE/googletest" ] || [ -z "$(ls -A "$CPM_SOURCE_CACHE/googletest" 2>/dev/null)" ]; then
  echo "[build] fetching GoogleTest ${GTEST_TAG} into cache"
  tmp="$(mktemp -d)"
  git clone --depth 1 --branch "$GTEST_TAG" https://github.com/google/googletest.git "$tmp/googletest"
  # CPM keys an unversioned GIT_TAG checkout by a hash of (name+version+options) under
  # <cache>/<name>/<hash>; but it also accepts a plain <cache>/<name> tree as a local source. Place
  # the clone where CPMAddPackage(NAME googletest ...) will discover it via CPM_SOURCE_CACHE.
  rm -rf "$CPM_SOURCE_CACHE/googletest"
  mv "$tmp/googletest" "$CPM_SOURCE_CACHE/googletest"
  rm -rf "$tmp"
fi
# Direct CPM at the cached googletest source so it never hits the network.
export FETCHCONTENT_SOURCE_DIR_GOOGLETEST="$CPM_SOURCE_CACHE/googletest"

# ---------------------------------------------------------------------------
# 1) Build libFastPFOR.a INSTRUMENTED (ASan+UBSan + fuzzer coverage + DWARF<4) so the FUZZED CODE
#    (the codecs) is sanitized and coverage-guided — not just the harness. $DEBUG_FLAGS comes AFTER
#    $SANITIZER_FLAGS so its -gdwarf-3 wins over the base's plain -g (DWARF-5).
#    Build type is pinned to Release (the project's implicit default: -O3 -DNDEBUG) so the fuzzed
#    library's semantics are explicit. mayhem/fuzz-opt.cmake drops ONLY src/bitpacking.cpp to -O0:
#    under UBSan that single TU took ~170-190 s at -O1..-O3 and was the critical path of the whole
#    graded rebuild (#1100); see the file for the measurements. All sanitizers stay on for it.
# ---------------------------------------------------------------------------
cmake -B build-fuzz -S . \
      -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_PROJECT_FastPFOR_INCLUDE="$SRC/mayhem/fuzz-opt.cmake" \
      -DFASTPFOR_WITH_TEST=OFF \
      -DFASTPFOR_SIMD_MODE="$SIMD_MODE" \
      -DCMAKE_C_FLAGS="$SANITIZER_FLAGS $FUZZ_COV $DEBUG_FLAGS" \
      -DCMAKE_CXX_FLAGS="$SANITIZER_FLAGS $FUZZ_COV $DEBUG_FLAGS"
cmake --build build-fuzz -j"$MAYHEM_JOBS" --target FastPFOR
LIB="$SRC/build-fuzz/libFastPFOR.a"
[ -f "$LIB" ] || LIB="$(find "$SRC/build-fuzz" -name 'libFastPFOR.a' | head -1)"
echo "[build] instrumented lib: $LIB"

# Common compile flags for the C++ harnesses (need SSE4.2 for the SIMD headers + C++11).
HARNESS_CXXFLAGS="-std=c++11 -msse4.2"

# ---------------------------------------------------------------------------
# 2) Compile each harness ONCE and link it TWICE: with the libFuzzer engine (→ /mayhem/<t>) and with
#    the standalone run-once driver (→ /mayhem/<t>-standalone). The object is compiled with
#    $FUZZ_COV (-fsanitize=fuzzer-no-link), which is exactly the compile-time instrumentation
#    -fsanitize=fuzzer applies, so both binaries carry the identical harness code; only the link adds
#    the engine. The harnesses are C++ (extern "C" entry), so the standalone main must be compiled as
#    a C object first (clang++ would mangle its LLVMFuzzerTestOneInput reference).
# ---------------------------------------------------------------------------
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o /tmp/standalone_main.o

build_harness() {
  local name="$1" src="$2" obj="$SRC/build-fuzz/$1.o"
  echo "[build] harness $name (fuzzer + standalone)"
  $CXX $SANITIZER_FLAGS $FUZZ_COV $DEBUG_FLAGS $HARNESS_CXXFLAGS -I"$HDR" -c "$src" -o "$obj"
  $CXX $SANITIZER_FLAGS $FUZZ_COV $DEBUG_FLAGS $LIB_FUZZING_ENGINE \
      "$obj" "$LIB" -o "/mayhem/$name"
  $CXX $SANITIZER_FLAGS $FUZZ_COV $DEBUG_FLAGS \
      "$obj" /tmp/standalone_main.o "$LIB" -o "/mayhem/$name-standalone"
}

build_harness fuzz_fastpfor "$SRC/mayhem/fuzz_fastpfor.cc"
build_harness fuzz_entropy  "$SRC/mayhem/fuzz_entropy.cc"

# ---------------------------------------------------------------------------
# 3) Build the project's OWN test suites with NORMAL flags (clean, independent of the sanitized
#    build) so test.sh only RUNS them. Build type Debug — NOT Release: the suites assert via
#    assert()/GoogleTest, and Release defines NDEBUG which compiles assert() out, neutering the
#    `unit` oracle. Targets:
#      - unit              (src/unit.cpp)         upstream's self-contained roundtrip known-answer test
#      - FastPFOR_unittest (unittest/*.cpp)       upstream's GoogleTest suite (uses cached gtest)
#    FASTPFOR_WITH_TEST=ON enables both targets and the (now-offline) CPM googletest dependency.
# ---------------------------------------------------------------------------
cmake -B build-tests -S . \
      -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
      -DCMAKE_BUILD_TYPE=Debug \
      -DFASTPFOR_WITH_TEST=ON \
      -DFASTPFOR_SIMD_MODE="$SIMD_MODE" \
      -DCPM_SOURCE_CACHE="$CPM_SOURCE_CACHE" \
      -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS"
cmake --build build-tests -j"$MAYHEM_JOBS" --target unit FastPFOR_unittest

echo "[build] done:"
ls -l /mayhem/fuzz_fastpfor /mayhem/fuzz_fastpfor-standalone /mayhem/fuzz_entropy /mayhem/fuzz_entropy-standalone
ls -l "$SRC/build-tests/unit" "$SRC/build-tests/FastPFOR_unittest"
