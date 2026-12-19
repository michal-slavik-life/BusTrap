#pragma once

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <vector>

namespace jcan::vector::firmware {

#ifdef JCAN_EMBED_FIRMWARE
extern "C" {
extern const uint8_t vn1640a_fw_data[];
extern const uint8_t vn1640a_fw_data_end[];
extern const uint8_t vn1640a_fpga_data[];
extern const uint8_t vn1640a_fpga_data_end[];
}
#else
// Firmware is Vector proprietary and is not built in: it is read at runtime from
// JCAN_FW_MAIN / JCAN_FW_FPGA (files taken from the user's own Vector driver installation).
inline constexpr const uint8_t* vn1640a_fw_data = nullptr;
inline constexpr const uint8_t* vn1640a_fw_data_end = nullptr;
inline constexpr const uint8_t* vn1640a_fpga_data = nullptr;
inline constexpr const uint8_t* vn1640a_fpga_data_end = nullptr;
#endif

// Optional override from files: JCAN_FW_MAIN=/path, JCAN_FW_FPGA=/path
inline const std::vector<uint8_t>* load_override(const char* env) {
  static std::vector<uint8_t> main_buf, fpga_buf;
  auto& buf = (env[8] == 77) ? main_buf : fpga_buf;  // JCAN_FW_MAIN vs JCAN_FW_FPGA
  const char* path = std::getenv(env);
  if (!path) return nullptr;
  if (buf.empty()) {
    std::ifstream f(path, std::ios::binary);
    buf.assign(std::istreambuf_iterator<char>(f), {});
  }
  return buf.empty() ? nullptr : &buf;
}

inline const uint8_t* main_fw() { auto* o = load_override("JCAN_FW_MAIN"); return o ? o->data() : vn1640a_fw_data; }
inline size_t main_fw_size() {
  auto* o = load_override("JCAN_FW_MAIN");
  return o ? o->size() : static_cast<size_t>(vn1640a_fw_data_end - vn1640a_fw_data);
}

inline const uint8_t* fpga() { auto* o = load_override("JCAN_FW_FPGA"); return o ? o->data() : vn1640a_fpga_data; }
inline size_t fpga_size() {
  auto* o = load_override("JCAN_FW_FPGA");
  return o ? o->size() : static_cast<size_t>(vn1640a_fpga_data_end - vn1640a_fpga_data);
}

}  // namespace jcan::vector::firmware
