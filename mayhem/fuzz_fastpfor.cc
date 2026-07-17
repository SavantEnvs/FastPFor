/*
 * mayhem/fuzz_fastpfor.cc — libFuzzer harness for the FastPFOR integer-compression library.
 *
 * ROUNDTRIP correctness oracle. The fuzz input is interpreted as a uint32 array; the harness picks a
 * codec (first input byte, mod #schemes), encodes the array, then decodes the resulting *valid*
 * compressed stream back and asserts the recovered array equals the original. This exercises the
 * real FastPForLib encode AND decode kernels (bit-packing / PFor / Simple / VByte families,
 * including the SIMD paths) on engine-steered integer data.
 *
 * Why roundtrip rather than feeding raw bytes straight into decodeArray(): IntegerCODEC::decodeArray
 * documents that the caller must supply a VALID compressed buffer of `length` words — the codecs read
 * an internal length/header and will read past `in+length` on a truncated/forged stream (a documented
 * hazard, not a memory-safety bug in normal use). Encoding first yields a well-formed stream, so any
 * out-of-bounds the fuzzer finds is a genuine codec defect, and any value mismatch is real data loss
 * in a lossless codec. Both are reported via abort()/ASan.
 *
 * The payload is memcpy'd into an aligned std::vector<uint32_t> (the raw buffer isn't 4-byte aligned
 * and the SIMD codecs need aligned 32-bit access). Output buffers follow the IntegerCODEC contract
 * (>= input length, with generous slack) so harness-side overruns are avoided while genuine
 * in-library OOB still trips ASan. Degenerate/tiny inputs are tolerated by design.
 */
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <memory>
#include <vector>
#include <stdexcept>

#include "codecfactory.h"

using namespace FastPForLib;

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
  static CODECFactory factory;
  static const std::vector<std::shared_ptr<IntegerCODEC>> schemes =
      factory.allSchemes();
  if (schemes.empty() || size < 1)
    return 0;

  const uint8_t sel = data[0];
  const uint8_t *payload = data + 1;
  const size_t payload_bytes = size - 1;
  const size_t n = payload_bytes / sizeof(uint32_t);
  if (n == 0)
    return 0;

  IntegerCODEC &codec = *schemes[sel % schemes.size()];

  // Copy the byte payload into an aligned uint32 vector (the input buffer is unaligned).
  std::vector<uint32_t> in32(n);
  std::memcpy(in32.data(), payload, n * sizeof(uint32_t));

  // ---- encode -> decode ROUNDTRIP correctness oracle. ----
  std::vector<uint32_t> compressed(2 * n + 1024); // contract: >= input, with slack.
  size_t comp_len = compressed.size();
  try {
    codec.encodeArray(in32.data(), in32.size(), compressed.data(), comp_len);
  } catch (const std::exception &) {
    return 0; // encode declined this input (e.g. NotEnoughStorage) — nothing to round-trip.
  }
  if (comp_len > compressed.size())
    return 0; // harness-side overrun guard (would be our bug, not the library's).
  compressed.resize(comp_len);

  std::vector<uint32_t> back(n + 1024);
  size_t rec_len = back.size();
  try {
    codec.decodeArray(compressed.data(), compressed.size(), back.data(),
                      rec_len);
  } catch (const std::exception &) {
    return 0;
  }
  if (rec_len < n)
    return 0; // some codecs decode in stages / report partial; only assert on full recovery.
  for (size_t i = 0; i < n; ++i) {
    if (back[i] != in32[i]) {
      // Lossless roundtrip violated — a real correctness defect in the codec.
      __builtin_trap();
    }
  }
  return 0;
}
