/*
 * mayhem/fuzz_entropy.cc — libFuzzer harness preserving (and strengthening) the old `entropy`
 * Mayhem target.
 *
 * The legacy integration ran `/entropy @@`: it fed the input file to the `entropy` CLI tool, which
 * parses a Maropu binary file via FastPForLib::MaropuGapReader and computes Shannon entropy / data
 * bits via EntropyRecorder. This harness exercises that exact code path as a coverage-guided
 * libFuzzer target instead of a one-shot CLI run:
 *
 *   - MaropuGapReader::loadIntegers() reads a uint32 count then that many uint32 values, repeatedly,
 *     from the (fuzzer-controlled) file — the parser whose length handling we want to stress.
 *   - Delta::delta() + EntropyRecorder::eat()/computeShannon()/computeDataBits() mirror the tool's
 *     per-array processing.
 *
 * MaropuGapReader only reads from a FILE*, so we materialize the fuzz input as a temp file and point
 * the reader at it (same I/O path the CLI used). loadIntegers() throws on a truncated trailing array;
 * that's expected on malformed input and is caught — real memory-safety bugs still trip ASan.
 */
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <unistd.h>
#include <stdexcept>
#include <string>
#include <vector>

#include "deltautil.h"
#include "entropy.h"
#include "maropuparser.h"
#include "util.h"

using namespace FastPForLib;

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  // Materialize the input as a temp file (MaropuGapReader reads via fopen/fread).
  char path[] = "/tmp/fuzz_entropy_XXXXXX";
  int fd = mkstemp(path);
  if (fd < 0)
    return 0;
  FILE *f = fdopen(fd, "wb");
  if (!f) {
    close(fd);
    remove(path);
    return 0;
  }
  if (size)
    fwrite(data, 1, size, f);
  fclose(f);

  try {
    MaropuGapReader reader(path);
    reader.open();
    std::vector<uint32_t, cacheallocator> rawdata;
    EntropyRecorder er;
    size_t arrays = 0;
    // Bound the number of arrays processed so a pathological input can't run unbounded.
    while (arrays < 4096 && reader.loadIntegers(rawdata)) {
      if (rawdata.size() >= 2) {
        Delta::delta(&rawdata[0], rawdata.size());
        er.eat(&rawdata[0], rawdata.size());
      }
      ++arrays;
    }
    reader.close();
    // Force the entropy computations (the tool's final output) to run.
    volatile double s = er.computeShannon();
    volatile double b = er.computeDataBits();
    (void)s;
    (void)b;
  } catch (const std::exception &) {
    // Truncated/malformed Maropu stream → loadIntegers throws "bad read". Expected, not a defect.
  }

  remove(path);
  return 0;
}
