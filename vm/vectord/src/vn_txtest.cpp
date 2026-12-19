// Test: VN1640A posila ID 0x321 kazdych 100 ms na zvolenem kanalu a zaroven vypisuje prijate ramce.
// usage: vn_txtest <channel 0..3> [seconds]
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <format>
#include <iostream>
#include <thread>
#include "discovery.hpp"
#include "hardware_vector.hpp"
int main(int argc, char** argv) {
  int ch = argc > 1 ? std::atoi(argv[1]) : 0;
  int secs = argc > 2 ? std::atoi(argv[2]) : 10;
  std::string port;
  for (auto& d : jcan::discover_adapters())
    if (d.kind == jcan::adapter_kind::vector_xl && d.port.ends_with(std::format(":{}", ch))) { port = d.port; break; }
  if (port.empty()) { std::cerr << "VN1640A not found\n"; return 1; }
  jcan::vector_xl hw;
  if (auto r = hw.open(port); !r) { std::cerr << "open failed: " << jcan::to_string(r.error()) << "\n"; return 1; }
  std::cout << "opened " << port << "\n";
  auto t0 = std::chrono::steady_clock::now(), next = t0;
  unsigned n = 0, rx = 0, txerr = 0;
  while (std::chrono::steady_clock::now() - t0 < std::chrono::seconds(secs)) {
    if (std::chrono::steady_clock::now() >= next) {
      jcan::can_frame f{}; f.id = 0x321; f.dlc = 8;
      f.data[0] = n & 0xFF; for (int i = 1; i < 8; ++i) f.data[i] = 0xA0 + i;
      if (!hw.send(f)) ++txerr; ++n; next += std::chrono::milliseconds(100);
    }
    if (auto r = hw.recv_many(10); r) for (auto& f : *r) { ++rx; if (rx <= 3 || rx % 20 == 0) std::cout << std::format("RX id=0x{:X} dlc={} b0={:02X}\n", f.id, f.dlc, f.data[0]); }
  }
  std::cout << std::format("TX sent={} tx_errors={} RX={}\n", n, txerr, rx);
  hw.close();
}
