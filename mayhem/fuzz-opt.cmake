# mayhem/fuzz-opt.cmake — injected into the INSTRUMENTED (fuzz) library configure only, via
# -DCMAKE_PROJECT_FastPFOR_INCLUDE (build.sh step 1). Never used by the test build.
#
# Why: src/bitpacking.cpp is ~300 template-expanded scalar pack/unpack kernels. Under
# -fsanitize=undefined at ANY optimization level >= -O1 (measured: -O1 171 s, -O2 189 s, -O3 165 s
# for this single TU), the inliner flattens the templates and InstCombine then grinds through
# thousands of UBSan shift/overflow checks; at -O0 the same TU compiles in ~21 s. That one TU was the
# critical path of the whole graded rebuild (~200 of ~257 s) — the other 8 lib TUs finish in < 40 s.
#
# Compiling ONLY this TU at -O0 keeps every sanitizer check (more of them survive at -O0, not fewer),
# keeps -DNDEBUG / the Release semantics of the rest of the lib unchanged, and still compiles the
# patched src/bitpacking.cpp from the tree on every rebuild. Measured fuzz throughput of
# fuzz_fastpfor is unchanged within noise (49 non-crashing inputs x 300 runs: 29.9 s all-O3 vs
# 25.6 s with this override). The per-source option is appended after CMAKE_CXX_FLAGS_RELEASE, so
# the later -O0 wins for this file only.
set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/src/bitpacking.cpp"
  PROPERTIES COMPILE_OPTIONS "-O0")
