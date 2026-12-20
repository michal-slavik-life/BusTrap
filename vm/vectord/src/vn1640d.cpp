// vn1640d - bridges all CAN channels of a Vector VN1640A (USB, reverse-engineered protocol from jcan)
// to Linux SocketCAN interfaces vcan0..vcan3.
//
// usage: vn1640d [-d MODEL] [-b BITRATE] [-c CH:BITRATE ...] [-l CH] [-p PREFIX] [-n CHANNELS] [-o HWOFF] [-v VBASE]
//   -d VN7610        which Vector device to open (substring of its USB product name; default VN1640A)
//   -o 1             first hardware channel (VN7610: CAN is hw channel 1); bridged ch i = hw ch i+HWOFF
//   -v 5             first vcan number (VN7610 -> vcan5); bridged ch i = PREFIX(i+VBASE)
//   -b 500000        default bitrate for all channels (10k..1M from the table below)
//   -c 2:250000      per-channel bitrate override (channel index 0..3 = Vector CH1..CH4)
//   -l 3             put channel into listen-only (silent) mode
//   -p vcan          SocketCAN interface prefix (interfaces must exist: vcan0..vcan3)
//   -n 4             number of channels to bridge
//   -F cfg           VN7610 only: FlexRay channel A together with CAN (cluster config: 79 numbers, XLfrClusterConfig order)
//   -M MODE          FlexRay operating mode (docs/flexray-modes.md):
//                      spy     asynchronous monitor, never transmits (TX commands refused)
//                      normal  integrating non-coldstart node, transmits in its own slots (default)
//                      sync    sync node: sync frame in the key slot, no coldstart
//                      cold    coldstart node: startup+sync frame in the key slot, coldstart leading
//                              (needs a second coldstart node, the VN7610 has no coldstart helper CC)
//   -K slot          FlexRay key slot for sync/cold (default 3; the lab VN7600 coldstarts with slots 1 and 2)
//   -W               FlexRay: send the wakeup pattern before startup (sync/cold/normal)
//   -S ms            sync master: send a pulse on the SYNC cable every ms milliseconds (command 0x20072)
//   -Y host:port     time sync lines as UDP (pulses and CAN frames with device time; default 127.0.0.1:29620, 'off' = none)
//   -U host:port     FlexRay events as UDP text lines (default 127.0.0.1:29601)
//   -T host:port     FlexRay TX commands as UDP text lines (default 127.0.0.1:29611):
//                      "TX slot=5 data=11223344 [mode=cyclic|single] [base=B rep=R]"   "STOP slot=5 [base=B rep=R]"
//                      "REMOVE slot=5 [base=B rep=R]" (frame deactivation: the slot is free again, no null frames)
//                    base/rep = cycle multiplexing (sent in cycles where cycle % rep == base; rep 1,2,4..64, default
//                    base=0 rep=1); one slot can carry several frames with different base cycles. mode=single sends
//                    once, then null frames. STOP = null frame from then on.
//                    Static slots: payload padded/cut to gPayloadLengthStatic. Dynamic slots (gNumberOfStaticSlots+1 ..
//                    + gNumberOfMinislots): variable length up to pMaxPayloadLengthDynamic of the config. Channel A. A frame stays
//                    configured until REMOVE or a device power cycle.
// Firmware: set JCAN_FW_MAIN and JCAN_FW_FPGA to files extracted from vn1640.sys.
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <time.h>

#include <algorithm>
#include <atomic>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cctype>
#include <cstring>
#include <format>
#include <map>
#include <string>
#include <thread>
#include <vector>
#include <sys/stat.h>
#include <arpa/inet.h>
#include <netinet/in.h>

#include "discovery.hpp"
#include "hardware_vector.hpp"

static std::atomic<bool> g_stop{false};
static void on_signal(int) { g_stop = true; }

static int bitrate_to_enum(uint32_t bps) {
  static constexpr uint32_t t[] = {10000, 20000, 50000, 100000, 125000, 250000, 500000, 800000, 1000000};
  for (int i = 0; i < 9; ++i) if (t[i] == bps) return i;
  return -1;
}

static int open_can(const std::string& ifname) {
  int s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
  if (s < 0) return -1;
  ifreq ifr{};
  std::snprintf(ifr.ifr_name, IFNAMSIZ, "%s", ifname.c_str());
  if (ioctl(s, SIOCGIFINDEX, &ifr) < 0) { close(s); return -1; }
  sockaddr_can addr{};
  addr.can_family = AF_CAN;
  addr.can_ifindex = ifr.ifr_ifindex;
  if (bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) { close(s); return -1; }
  return s;
}

int main(int argc, char** argv) {
  uint32_t def_bps = 500000;
  std::map<int, uint32_t> ch_bps;
  std::map<int, bool> listen;
  std::string prefix = "vcan";
  int nch = 4;
  std::string model = "VN1640A";
  int hwoff = 0, vbase = 0;
  unsigned fr_key = 3; bool fr_wakeup = false; unsigned sync_ms = 0;
  std::string sync_udp = "127.0.0.1:29620";
  std::string fr_cfg, fr_mode = "normal", fr_udp = "127.0.0.1:29601", fr_txudp = "127.0.0.1:29611";
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto next = [&]() -> std::string { if (i + 1 >= argc) { std::fprintf(stderr, "missing value for %s\n", a.c_str()); std::exit(2); } return argv[++i]; };
    if (a == "-b") def_bps = std::stoul(next());
    else if (a == "-c") { auto v = next(); auto p = v.find(':'); ch_bps[std::stoi(v.substr(0, p))] = std::stoul(v.substr(p + 1)); }
    else if (a == "-l") listen[std::stoi(next())] = true;
    else if (a == "-p") prefix = next();
    else if (a == "-n") nch = std::stoi(next());
    else if (a == "-d") model = next();
    else if (a == "-o") hwoff = std::stoi(next());
    else if (a == "-v") vbase = std::stoi(next());
    else if (a == "-F") fr_cfg = next();
    else if (a == "-M") fr_mode = next();
    else if (a == "-K") fr_key = static_cast<unsigned>(std::stoul(next()));
    else if (a == "-W") fr_wakeup = true;
    else if (a == "-S") sync_ms = static_cast<unsigned>(std::stoul(next()));
    else if (a == "-U") fr_udp = next();
    else if (a == "-Y") sync_udp = next();
    else if (a == "-T") fr_txudp = next();
    else { std::fprintf(stderr, "unknown option %s\n", a.c_str()); return 2; }
  }
  auto bps_of = [&](int ch) { return ch_bps.count(ch) ? ch_bps[ch] : def_bps; };
  for (int ch = 0; ch < nch; ++ch)
    if (bitrate_to_enum(bps_of(ch)) < 0) { std::fprintf(stderr, "unsupported bitrate %u on ch%d\n", bps_of(ch), ch); return 2; }

  std::signal(SIGINT, on_signal);
  std::signal(SIGTERM, on_signal);

  std::vector<int> socks(nch, -1);
  for (int ch = 0; ch < nch; ++ch) {
    std::string ifn = prefix + std::to_string(ch + vbase);
    socks[ch] = open_can(ifn);
    if (socks[ch] < 0) { std::fprintf(stderr, "cannot open %s (create it: ip link add %s type vcan && ip link set up %s)\n", ifn.c_str(), ifn.c_str(), ifn.c_str()); return 1; }
  }

  std::string port;
  for (auto& d : jcan::discover_adapters())
    if (d.kind == jcan::adapter_kind::vector_xl && d.port.ends_with(":0") && d.friendly_name.find(model) != std::string::npos) { port = d.port; break; }
  if (port.empty()) { std::fprintf(stderr, "%s not found on USB\n", model.c_str()); return 1; }

  jcan::vector_xl hw;
  std::fprintf(stderr, "vn1640d: opening %s (firmware download takes a few seconds)\n", port.c_str());
  // Kanal, jehoz CANpiggy neodpovida (set_output_mode 0x3), se preskoci; primarni kanal = prvni funkcni.
  std::string base = port.substr(0, port.size() - 1);
  int primary = -1;
  for (int ch = 0; ch < nch && primary < 0; ++ch) {
    if (auto r = hw.open(base + std::to_string(ch + hwoff), static_cast<jcan::slcan_bitrate>(bitrate_to_enum(bps_of(ch)))); r) primary = ch;
    else std::fprintf(stderr, "vn1640d: CH%d not usable as primary (%s)\n", ch + 1, std::string(jcan::to_string(r.error())).c_str());
  }
  if (primary < 0) { std::fprintf(stderr, "open failed: no usable channel\n"); return 1; }
  std::vector<bool> active(nch, false);
  active[primary] = true;
  if (listen[primary]) (void)hw.deactivate_extra_channel(primary + hwoff), (void)hw.activate_extra_channel(primary + hwoff, bps_of(primary), true);
  for (int ch = 0; ch < nch; ++ch) {
    if (ch == primary) continue;
    if (auto r = hw.activate_extra_channel(static_cast<uint8_t>(ch + hwoff), bps_of(ch), listen[ch]); r) active[ch] = true;
    else std::fprintf(stderr, "vn1640d: CH%d skipped (%s) - CANpiggy missing or not detected?\n", ch + 1, std::string(jcan::to_string(r.error())).c_str());
  }
  for (int ch = 0; ch < nch; ++ch)
    if (active[ch]) std::fprintf(stderr, "vn1640d: %s CH%d -> %s%d, %u bit/s%s\n", model.c_str(), ch + hwoff + 1, prefix.c_str(), ch + vbase, bps_of(ch), listen[ch] ? ", listen-only" : "");

  // FlexRay (VN7610, channel A) next to CAN. Commands of class 0x0005 (vault: VN7610 FlexRay), result at +0x0C.
  bool fr_on = false;
  uint32_t fr_payload = 16, fr_static_slots = 0, fr_dyn_payload = 0, fr_minislots = 0;
  int fr_sock = -1;
  bool fr_spy = false;
  sockaddr_in fr_addr{};
  if (!fr_cfg.empty() && model == "VN7610") {
    std::vector<uint32_t> cfg;
    if (FILE* f = std::fopen(fr_cfg.c_str(), "r")) { unsigned v; while (cfg.size() < 79 && std::fscanf(f, " %u", &v) == 1) cfg.push_back(v); std::fclose(f); }
    auto frcmd = [&](const char* name, uint32_t id, uint32_t len, const std::vector<uint32_t>& p) {
      std::vector<uint8_t> b(len < 0x200 ? 0x200 : len, 0);
      auto put = [&](size_t o, uint32_t v) { std::memcpy(&b[o], &v, 4); };
      put(0, len); put(4, id);
      for (size_t i = 0; i < p.size(); ++i) put(0x10 + 4 * i, p[i]);
      bool ok = static_cast<bool>(hw.raw_cmd(b.data(), len));
      if (!ok) std::fprintf(stderr, "vn1640d: FlexRay %s (0x%X) failed\n", name, id);
      return ok;
    };
    const bool cold = fr_mode == "cold", sync = fr_mode == "sync", spy = fr_mode == "spy";
    if (!cold && !sync && !spy && fr_mode != "normal") { std::fprintf(stderr, "vn1640d: unknown FlexRay mode '%s' (spy|normal|sync|cold)\n", fr_mode.c_str()); return 2; }
    if (cfg.size() == 79) { cfg[38] = cold ? 1u : 0u; cfg[39] = (cold || sync) ? 1u : 0u; }  // pKeySlotUsedForStartup / ForSync
    // startup attribute (XL_FR_MODE_*): 0 none, 1 wakeup, 2 coldstart leading, 4 wakeup + coldstart leading
    const uint32_t attr = cold ? (fr_wakeup ? 4u : 2u) : (fr_wakeup ? 1u : 0u);
    const uint32_t frame_flags = cold ? 3u : 2u;  // bit0 startup, bit1 sync
    // transceiver 0x50437 {+0x10 FlexRay channel mask (3 = A+B), +0x14 mode encoded as by vn7610.sys (normal = 9)}: the Vector
    // driver sends {3, 9} at activation; {2, 1} (used before 2026-12-20) left channel B off. VN_FR_TRX="a,b" overrides (lab)
    std::vector<uint32_t> trx{3, 9};
    uint32_t keych = 1;  // channel mask of the key slot frame; VN_FR_KEYCH overrides (lab: sync only on B)
    if (const char* k = std::getenv("VN_FR_KEYCH")) keych = static_cast<uint32_t>(std::atoi(k)) & 3u;
    if (const char* t = std::getenv("VN_FR_TRX")) { unsigned a0, a1; if (std::sscanf(t, "%u,%u", &a0, &a1) == 2) trx = {a0, a1}; }
    if (cfg.size() != 79) std::fprintf(stderr, "vn1640d: FlexRay config %s needs 79 values (got %zu), FlexRay off\n", fr_cfg.c_str(), cfg.size());
    else if (frcmd("transceiver", 0x50437, 0x18, trx) && frcmd("cluster config", 0x50433, 0x154, cfg) &&
             (spy ? frcmd("spy", 0x50465, 0x1C, {1, 1, 1})
                  : ((!(cold || sync) || frcmd("key slot frame", 0x50435, 0x20, {0, keych | frame_flags << 8 | fr_key << 16, 1u << 24, 8u | 1u << 8})) &&
                     frcmd("mode", 0x50434, 0x90, {0, attr}))) &&
             frcmd("activate", 0x50402, 0x10, {})) {
      fr_spy = spy;
      fr_on = true;
      char host[64] = "127.0.0.1"; int port = 29601;
      std::sscanf(fr_udp.c_str(), "%63[^:]:%d", host, &port);
      fr_addr.sin_family = AF_INET; fr_addr.sin_port = htons(static_cast<uint16_t>(port));
      if (inet_pton(AF_INET, host, &fr_addr.sin_addr) == 1) fr_sock = socket(AF_INET, SOCK_DGRAM, 0);
      std::fprintf(stderr, "vn1640d: %s FlexRay channel %s active (%s, %u kbit/s), events -> udp %s, tx commands <- udp %s\n", model.c_str(), cfg[31] == 3 ? "A+B" : cfg[31] == 2 ? "B" : "A", spy ? "spy, receive only" : cold ? "coldstart node" : sync ? "sync node" : "integrating", cfg[1], fr_udp.c_str(), fr_txudp.c_str());
      fr_payload = cfg[13] * 2;
      fr_static_slots = cfg[11];
      fr_dyn_payload = cfg[43] * 2;  // pMaxPayloadLengthDynamic (words); 0 = this node sends no dynamic frames
      fr_minislots = cfg[10];
    } else std::fprintf(stderr, "vn1640d: FlexRay not started, CAN keeps running\n");
  }
  // Piggy / transceiver type per channel: GET_TRANSCEIVER_INFO 0x2002e (read-only, as the Vector driver sends at channel
  // open), answered by TRX_INFO events (tag 0x0006): +0x0D channel, +0x18 XL_TRANSCEIVER_TYPE, +0x1C bus type,
  // +0x20 flags (bit1 not present, bit2 bus type mismatch, bit3 not supported), +0x2C hw revision. VN7610: fixed, not asked.
  hw.on_trx_info = [&](const uint8_t* e, uint16_t sz) {
    if (sz < 0x30) return;
    uint32_t type, bus, fl, rev; std::memcpy(&type, e + 0x18, 4); std::memcpy(&bus, e + 0x1C, 4); std::memcpy(&fl, e + 0x20, 4); std::memcpy(&rev, e + 0x2C, 4);
    static const std::map<uint32_t, const char*> names = {{0x0101, "PB_CAN_251"}, {0x0103, "PB_CAN_1054"}, {0x011B, "PB_CAN_1050"},
      {0x0131, "PB_LIN_7259_MAG"}, {0x013B, "PB_CAN_1054_MAG"}, {0x013C, "CAN_1051_CAP_FIX"}, {0x013F, "PB_CAN_1051_CAP"}, {0x0201, "PB_FR_1080"}, {0x0202, "PB_FR_1080_MAG"}};
    auto it = names.find(type);
    std::fprintf(stderr, "vn1640d: %s transceiver ch%u: type 0x%04X%s%s bus 0x%X hwrev 0x%04X%s%s%s\n", model.c_str(), e[0x0D], type,
                 it != names.end() ? " " : "", it != names.end() ? it->second : "", bus, rev & 0xFFFF,
                 (fl & 2) ? ", not present" : "", (fl & 4) ? ", bus type mismatch" : "", (fl & 8) ? ", not supported" : "");
  };
  if (model != "VN7610" && !std::getenv("VN_NO_TRXINFO")) {
    std::vector<uint8_t> q(0x10, 0); uint32_t l = 0x10, id = 0x2002e; std::memcpy(&q[0], &l, 4); std::memcpy(&q[4], &id, 4);
    if (!hw.raw_cmd(q.data(), 0x10)) std::fprintf(stderr, "vn1640d: transceiver info request failed\n");
  }
  hw.on_fr_event = [&](const uint8_t* e, uint16_t sz) {
    static const std::map<uint32_t, const char*> poc = {{0x00, "DEFAULT_CONFIG"}, {0x01, "READY"}, {0x02, "NORMAL_ACTIVE"}, {0x03, "NORMAL_PASSIVE"},
      {0x04, "HALT"}, {0x0F, "CONFIG"}, {0x21, "COLDSTART_LISTEN"}, {0x22, "COLDSTART_COLLISION_RESOLUTION"}, {0x23, "COLDSTART_CONSISTENCY_CHECK"},
      {0x24, "COLDSTART_GAP"}, {0x25, "COLDSTART_JOIN"}, {0x27, "INTEGRATION_LISTEN"}, {0x28, "INTEGRATION_CONSISTENCY_CHECK"},
      {0x29, "INITIALIZE_SCHEDULE"}, {0x2A, "ABORT_STARTUP"}, {0x2B, "STARTUP_SUCCESS"}};
    if (!fr_on) return;
    char line[700];
    auto u16 = [&](int o) { return static_cast<unsigned>(e[o] | e[o + 1] << 8); };
    uint16_t tag = static_cast<uint16_t>(u16(2));
    if (tag == 0x88 && sz >= 0x1C) {
      uint32_t st; std::memcpy(&st, e + 0x18, 4);
      static uint32_t last = 0xFFFF;
      auto it = poc.find(st); const char* nm = it != poc.end() ? it->second : "OTHER";
      if (st != last) std::fprintf(stderr, "vn1640d: FlexRay POC %s (0x%02X)\n", nm, st);
      last = st;
      std::snprintf(line, sizeof line, "FR %s status 0x%02X %s", model.c_str(), st, nm);
    } else if ((tag == 0x81 || tag == 0x83) && sz >= 0x20) {
      int plen = e[0x1F] * 2; if (0x20 + plen > sz) plen = sz - 0x20;
      int o = std::snprintf(line, sizeof line, "FR %s %s %s slot=%u cycle=%u flags=0x%04X len=%d data=", model.c_str(), e[8] == 2 ? "B" : "A",
                            tag == 0x81 ? "rx" : "txack", u16(0x1C), e[0x1E], u16(0x18), plen);
      for (int i = 0; i < plen && o < static_cast<int>(sizeof line) - 3; ++i) o += std::snprintf(line + o, sizeof line - static_cast<size_t>(o), "%02X", e[0x20 + i]);
    } else if (tag == 0x8E && sz >= 0x2C) {
      // spy frame (layout from the bus, 2026-12-19): +0x10 end time, +0x14 start time, +0x1E flags (startup 1, sync 2,
      // null 4), +0x20 slot, +0x22 header CRC, +0x24 payload words, +0x25 cycle, +0x26 channel mask (1 = A, 2 = B),
      // +0x28 frame CRC (24 bit), payload at +0x2C
      int plen = e[0x24] * 2; if (0x2C + plen > sz) plen = sz - 0x2C;
      uint32_t fcrc = static_cast<uint32_t>(e[0x28]) | static_cast<uint32_t>(e[0x29]) << 8 | static_cast<uint32_t>(e[0x2A]) << 16;
      int o = std::snprintf(line, sizeof line, "FR %s %s spy slot=%u cycle=%u flags=0x%04X len=%d hcrc=0x%03X fcrc=0x%06X data=", model.c_str(),
                            (u16(0x26) & 2) && !(u16(0x26) & 1) ? "B" : "A", u16(0x20), e[0x25], e[0x1E], plen, u16(0x22), fcrc);
      for (int i = 0; i < plen && o < static_cast<int>(sizeof line) - 3; ++i) o += std::snprintf(line + o, sizeof line - static_cast<size_t>(o), "%02X", e[0x2C + i]);
    } else if (tag == 0x8F && sz >= 0x1C) {
      uint32_t v; std::memcpy(&v, e + 0x18, 4);
      std::snprintf(line, sizeof line, "FR %s symbol 0x%02X", model.c_str(), v);
    } else if (std::getenv("VN_FRDEBUG")) {  // unknown event: raw dump (reverse engineering)
      int o = std::snprintf(line, sizeof line, "FR %s raw tag=0x%04X size=%u ", model.c_str(), tag, sz);
      for (int i = 0; i < sz && i < 96 && o < static_cast<int>(sizeof line) - 3; ++i) o += std::snprintf(line + o, sizeof line - static_cast<size_t>(o), "%02X", e[i]);
    } else return;
    if (fr_sock >= 0) sendto(fr_sock, line, std::strlen(line), 0, reinterpret_cast<sockaddr*>(&fr_addr), sizeof fr_addr);
  };

  // Mapovy soubor pro aplikace na Macu (BusTap): ktery vcan patri kteremu HW kanalu.
  const char* map_dir = std::getenv("VECTOR_MAP_DIR") ? std::getenv("VECTOR_MAP_DIR") : "/run/vector";
  std::string model_lc = model; for (auto& c : model_lc) c = std::tolower(static_cast<unsigned char>(c));
  std::string map_path = std::string(map_dir) + "/" + model_lc + "-" + prefix + (vbase ? std::to_string(vbase) : std::string()) + ".json";  // vn1640a-vcan.json (BusTap), vn7610-vcan5.json
  const char* vidpid = model == "VN7610" ? "1248:1300" : model == "VN5620" ? "1248:1212" : "1248:1071";
  {
    ::mkdir(map_dir, 0755);
    if (FILE* mf = std::fopen((map_path + ".tmp").c_str(), "w")) {
      std::fprintf(mf, "{\n  \"device\": \"%s\",\n  \"usb_vid_pid\": \"%s\",\n  \"usb_port\": \"%s\",\n  \"serial\": null,\n  \"daemon\": \"vn1640d\",\n  \"channels\": [\n", model.c_str(), vidpid, port.c_str());
      for (int ch = 0; ch < nch; ++ch)
        std::fprintf(mf, "    {\"hw\": \"CH%d\", \"vcan\": \"%s%d\", \"bitrate\": %u, \"listen_only\": %s, \"state\": \"%s\"}%s\n",
                     ch + hwoff + 1, prefix.c_str(), ch + vbase, bps_of(ch), listen[ch] ? "true" : "false", active[ch] ? "active" : "not_detected", ch + 1 < nch ? "," : "");
      std::fprintf(mf, "  ],\n  \"flexray\": ");
      if (fr_on) std::fprintf(mf, "{\"hw\": \"FR-A\", \"mode\": \"%s\", \"udp\": \"%s\", \"format\": \"text lines: FR %s <A|B> <rx|txack|spy> slot= cycle= flags= len= [hcrc= fcrc=] data= | FR %s status 0xNN NAME | FR %s symbol 0xNN\", \"tx_udp\": \"%s\", \"tx_format\": \"TX slot=N data=HEX [mode=cyclic|single] [base=B rep=R] | STOP slot=N [base=B rep=R] | REMOVE slot=N [base=B rep=R]; optional ch=A|B|AB (default A)\"}\n}\n", fr_mode.c_str(), fr_udp.c_str(), model.c_str(), model.c_str(), model.c_str(), fr_spy ? "" : fr_txudp.c_str());
      else std::fprintf(mf, "null\n}\n");
      std::fclose(mf);
      std::rename((map_path + ".tmp").c_str(), map_path.c_str());
    }
  }

  std::atomic<unsigned long> rx_count{0}, tx_count{0}, tx_err{0};

  // FlexRay TX (VN7610): TX FIFO object protocol on EP 0x03 (docs/vn7610-flexray-tx-re.md, verified 2026-12-19).
  // Per slot once per device power cycle: buffer create (tag 1) + slot config (tag 2); every send: data update (tag 6).
  std::thread fr_tx_thread;
  int fr_txsock = -1;
  if (fr_on && !fr_spy) {
    const std::string slot_file = std::string(std::getenv("VECTOR_MAP_DIR") ? std::getenv("VECTOR_MAP_DIR") : "/run/vector") + "/vn7610-frtx-slots";
    // key = slot | base << 16 | rep << 24 -> buffer index, valid until the device is power-cycled
    std::map<uint64_t, unsigned> slot_buf;   // key slot | base << 16 | rep << 24 | channel mask << 32
    unsigned next_bi = 0;  // buffers are never deleted in the device, so indices are not reused (file line "0 <next> 0 1")
    if (hw.fw_downloaded()) std::remove(slot_file.c_str());
    else if (FILE* f = std::fopen(slot_file.c_str(), "r")) {
      char ln[128];
      while (std::fgets(ln, sizeof ln, f)) {
        unsigned sl = 0, bi = 0, ba = 0, re = 1;
        unsigned chm = 1;
        if (std::sscanf(ln, "%u %u %u %u %u", &sl, &bi, &ba, &re, &chm) >= 2) {
          if (sl == 0) next_bi = std::max(next_bi, bi);
          else { slot_buf[sl | ba << 16 | re << 24 | uint64_t{chm} << 32] = bi; next_bi = std::max(next_bi, bi + 1); }
        }
      }
      std::fclose(f);
    }
    char host[64] = "127.0.0.1"; int tport = 29611;
    std::sscanf(fr_txudp.c_str(), "%63[^:]:%d", host, &tport);
    sockaddr_in ta{}; ta.sin_family = AF_INET; ta.sin_port = htons(static_cast<uint16_t>(tport));
    if (inet_pton(AF_INET, host, &ta.sin_addr) == 1 && (fr_txsock = socket(AF_INET, SOCK_DGRAM, 0)) >= 0) {
      int one = 1; setsockopt(fr_txsock, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
      timeval tv{0, 200000}; setsockopt(fr_txsock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
      if (bind(fr_txsock, reinterpret_cast<sockaddr*>(&ta), sizeof ta) < 0) { std::fprintf(stderr, "vn1640d: FlexRay TX: cannot bind udp %s\n", fr_txudp.c_str()); close(fr_txsock); fr_txsock = -1; }
    }
    if (fr_txsock >= 0) fr_tx_thread = std::thread([&, slot_file, slot_buf, next_bi]() mutable {
      auto save = [&] {
        if (FILE* f = std::fopen(slot_file.c_str(), "w")) {
          std::fprintf(f, "0 %u 0 1\n", next_bi);
          for (auto& [k2, b2] : slot_buf) std::fprintf(f, "%u %u %u %u %u\n", unsigned(k2 & 0xFFFF), b2, unsigned((k2 >> 16) & 0xFF), unsigned((k2 >> 24) & 0xFF), unsigned(k2 >> 32));
          std::fclose(f);
        }
      };
      auto put = [](std::vector<uint8_t>& b, size_t o, uint32_t v) { std::memcpy(&b[o], &v, 4); };
      auto fifo = [&](std::vector<uint8_t> p) {
        std::vector<uint8_t> w(4 + p.size(), 0);
        w[0] = static_cast<uint8_t>(p.size()); w[1] = static_cast<uint8_t>(p.size() >> 8);  // u16 len, u16 channel 0 (FlexRay)
        std::memcpy(&w[4], p.data(), p.size());
        return hw.raw_write(0x03, w.data(), static_cast<int>(w.size()), 1000) == static_cast<int>(w.size());
      };
      auto data_update = [&](unsigned bi, const std::vector<uint8_t>& d, uint32_t mode) {  // mode 0x20 cyclic, 0x30 single, 0 null frame
        uint32_t rs = (static_cast<uint32_t>(d.size()) + 0x37) & ~7u;
        std::vector<uint8_t> p(0x20 + rs, 0);
        put(p, 0, 0x20 + rs); put(p, 4, 6); put(p, 8, 1); put(p, 0x10, 3); put(p, 0x14, 1);
        put(p, 0x20, bi); put(p, 0x24, static_cast<uint32_t>(d.size())); put(p, 0x28, mode ? 1 : 0); put(p, 0x2C, mode);
        std::memcpy(&p[0x50], d.data(), d.size());
        return fifo(p);
      };
      char line[1500];
      while (!g_stop) {
        sockaddr_in from{}; socklen_t fl = sizeof from;
        ssize_t n = recvfrom(fr_txsock, line, sizeof line - 1, 0, reinterpret_cast<sockaddr*>(&from), &fl);
        if (n <= 0) continue;
        line[n] = 0;
        unsigned slot = 0; char hex[1100] = "", mode[16] = "cyclic";
        bool stop = std::strncmp(line, "STOP", 4) == 0, tx = std::strncmp(line, "TX", 2) == 0, remove = std::strncmp(line, "REMOVE", 6) == 0;
        if (const char* q = std::strstr(line, "slot=")) slot = static_cast<unsigned>(std::strtoul(q + 5, nullptr, 0));
        if (const char* q = std::strstr(line, "data=")) std::sscanf(q + 5, "%1099[0-9A-Fa-f]", hex);
        if (const char* q = std::strstr(line, "mode=")) std::sscanf(q + 5, "%15[a-z]", mode);
        unsigned base = 0, rep = 1;
        if (const char* q = std::strstr(line, "base=")) base = static_cast<unsigned>(std::strtoul(q + 5, nullptr, 0));
        if (const char* q = std::strstr(line, "rep=")) rep = static_cast<unsigned>(std::strtoul(q + 4, nullptr, 0));
        unsigned chm = 1;   // ch=A|B|AB: FlexRay channel(s) of the frame
        if (const char* q = std::strstr(line, "ch=")) { char cs[4] = ""; std::sscanf(q + 3, "%3[ABab]", cs); chm = (std::strpbrk(cs, "Aa") ? 1u : 0u) | (std::strpbrk(cs, "Bb") ? 2u : 0u); if (!chm) chm = 1; }
        bool rep_ok = rep >= 1 && rep <= 64 && (rep & (rep - 1)) == 0 && base < rep;
        const bool dyn = fr_static_slots && slot > fr_static_slots;
        const bool slot_ok = slot >= 1 && (!dyn || (fr_dyn_payload && slot <= fr_static_slots + fr_minislots));
        if ((!tx && !stop && !remove) || !rep_ok || !slot_ok) { std::fprintf(stderr, "vn1640d: FlexRay TX: ignored \"%.80s\" (static slots 1..%u, dynamic %u..%u if pMaxPayloadLengthDynamic > 0 (now %u bytes), rep 1,2,4..64, base < rep)\n", line, fr_static_slots, fr_static_slots + 1, fr_static_slots + fr_minislots, fr_dyn_payload); continue; }
        const uint64_t key = slot | base << 16 | rep << 24 | uint64_t{chm} << 32;
        // static: payload padded/cut to gPayloadLengthStatic; dynamic: variable length (even, up to pMaxPayloadLengthDynamic)
        const uint32_t maxlen = dyn ? fr_dyn_payload : fr_payload;
        size_t want = dyn ? std::min<size_t>((std::strlen(hex) / 2 + 1) & ~size_t{1}, maxlen) : fr_payload;
        std::vector<uint8_t> d(want, 0);
        for (size_t i = 0; hex[2 * i] && hex[2 * i + 1] && i < d.size(); ++i) { unsigned v; std::sscanf(hex + 2 * i, "%2x", &v); d[i] = static_cast<uint8_t>(v); }
        auto it = slot_buf.find(key);
        if (remove) {
          // tag 4 frame deactivation (vn7610.sys frHandlePduFrameDeactivation, mode 1): {channel A, slot, offset, repetition}
          std::vector<uint8_t> r(0x28, 0);
          put(r, 0, 0x28); put(r, 4, 4); put(r, 8, 1); put(r, 0x10, 1); put(r, 0x18, 1);
          put(r, 0x20, chm); r[0x24] = static_cast<uint8_t>(slot); r[0x25] = static_cast<uint8_t>(slot >> 8); r[0x26] = static_cast<uint8_t>(base); r[0x27] = static_cast<uint8_t>(rep);
          if (!fifo(r)) { std::fprintf(stderr, "vn1640d: FlexRay TX: remove slot %u failed (USB write)\n", slot); continue; }
          if (it != slot_buf.end()) slot_buf.erase(it);
          save();
          std::fprintf(stderr, "vn1640d: FlexRay TX: slot %u base %u rep %u ch %u removed\n", slot, base, rep, chm);
          continue;
        }
        if (stop) { if (it != slot_buf.end()) data_update(it->second, d, 0); continue; }
        bool ok = true;
        if (it == slot_buf.end()) {
          unsigned bi = next_bi;
          uint32_t len = (maxlen + 0x33) & ~7u;
          std::vector<uint8_t> b(len, 0);  // tag 1 buffer create
          put(b, 0, len); put(b, 4, 1); put(b, 8, 1); put(b, 0x10, bi); put(b, 0x14, maxlen); put(b, 0x18, maxlen); put(b, 0x1C, 0x30);
          std::memcpy(&b[0x2C], d.data(), d.size());
          std::vector<uint8_t> c(0x30, 0);  // tag 2 slot config: static, channel A, offset 0, repetition 1
          put(c, 0, 0x30); put(c, 4, 2); put(c, 8, 1); put(c, 0x10, 0x80000000u); put(c, 0x14, 1); put(c, 0x18, 1); put(c, 0x1C, dyn ? 3 : 5);  // |4 static, |2 dynamic
          put(c, 0x20, chm); c[0x24] = static_cast<uint8_t>(slot); c[0x25] = static_cast<uint8_t>(slot >> 8); c[0x26] = static_cast<uint8_t>(base); c[0x27] = static_cast<uint8_t>(rep);
          put(c, 0x28, bi); c[0x2C] = 0xFF; c[0x2D] = 0xFF; c[0x2F] = 3;
          ok = fifo(b) && fifo(c);
          if (ok) {
            slot_buf[key] = bi;
            next_bi = bi + 1;
            save();
            std::fprintf(stderr, "vn1640d: FlexRay TX: slot %u base %u rep %u configured (buffer %u)\n", slot, base, rep, bi);
          }
          it = slot_buf.find(key);
        }
        if (!ok || it == slot_buf.end() || !data_update(it->second, d, std::strcmp(mode, "single") == 0 ? 0x30 : 0x20))
          std::fprintf(stderr, "vn1640d: FlexRay TX: slot %u failed (USB write)\n", slot);
      }
    });
  }

  // USB -> SocketCAN
  // Time sync lines (read by vnsync): PULSE <dev> src=0xNN t=<ticks> hz=<tick rate> host=<CLOCK_MONOTONIC ns>
  //                                   CAN <dev> if=<vcan> id=<hex> dlc=N data=<hex> t=<ticks> host=<ns>
  int ts_sock = -1; sockaddr_in ts_addr{};
  if (sync_udp != "off") {
    char host[64] = {0}; int port = 0;
    if (std::sscanf(sync_udp.c_str(), "%63[^:]:%d", host, &port) == 2) {
      ts_sock = socket(AF_INET, SOCK_DGRAM, 0);
      ts_addr.sin_family = AF_INET; ts_addr.sin_port = htons(static_cast<uint16_t>(port)); inet_pton(AF_INET, host, &ts_addr.sin_addr);
    }
  }
  auto mono_ns = [] { timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return static_cast<unsigned long long>(t.tv_sec) * 1000000000ull + static_cast<unsigned long long>(t.tv_nsec); };
  auto ts_send = [&](const char* line) { if (ts_sock >= 0) sendto(ts_sock, line, std::strlen(line), 0, reinterpret_cast<sockaddr*>(&ts_addr), sizeof ts_addr); };
  hw.on_sync_pulse = [&](uint64_t t, uint8_t src) {
    char line[160];
    std::snprintf(line, sizeof line, "PULSE %s src=0x%02X t=%llu hz=1000000000 host=%llu", model.c_str(), src, static_cast<unsigned long long>(t), mono_ns());
    ts_send(line);
  };
  std::thread sync_thread;
  if (sync_ms) {
    std::fprintf(stderr, "vn1640d: sync master, pulse every %u ms\n", sync_ms);
    sync_thread = std::thread([&] {
      while (!g_stop) {
        uint8_t b[0x10] = {0x10, 0, 0, 0, 0x72, 0x00, 0x02, 0x00};  // 0x20072 generate sync pulse, flags 0
        if (!hw.raw_cmd(b, sizeof b)) std::fprintf(stderr, "vn1640d: sync pulse failed\n");
        for (unsigned t = 0; t < sync_ms && !g_stop; t += 50) std::this_thread::sleep_for(std::chrono::milliseconds(50));
      }
    });
  }
  const bool ts_dump = std::getenv("VN_TSDUMP") != nullptr;
  std::thread rx_thread([&] {
    while (!g_stop) {
      auto r = hw.recv_many(50);
      if (!r) { std::fprintf(stderr, "vn1640d: USB RX error: %s\n", std::string(jcan::to_string(r.error())).c_str()); std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue; }
      for (auto& f : *r) {
        int bch = static_cast<int>(f.source) - hwoff;
        if (bch < 0 || bch >= nch) continue;
        can_frame cf{};
        cf.can_id = f.id | (f.extended ? CAN_EFF_FLAG : 0) | (f.rtr ? CAN_RTR_FLAG : 0);
        cf.len = f.dlc > 8 ? 8 : f.dlc;
        std::memcpy(cf.data, f.data.data(), cf.len);
        if (ts_sock >= 0 && f.hw_ts_ns) {
          char line[200]; int n = std::snprintf(line, sizeof line, "CAN %s if=%s%d id=%X dlc=%u data=", model.c_str(), prefix.c_str(), bch + vbase, cf.can_id, cf.len);
          for (unsigned i = 0; i < cf.len; ++i) n += std::snprintf(line + n, sizeof line - n, "%02X", cf.data[i]);
          std::snprintf(line + n, sizeof line - n, " t=%llu host=%llu", static_cast<unsigned long long>(f.hw_ts_ns - 1), mono_ns());
          ts_send(line);
        }
        if (ts_dump) std::fprintf(stderr, "RXTS ch=%d id=%X data0=%02X ts=%llu\n", bch, cf.can_id, cf.data[0], static_cast<unsigned long long>(f.hw_ts_ns));
        if (write(socks[bch], &cf, sizeof(cf)) == sizeof(cf)) ++rx_count;
      }
    }
  });

  // SocketCAN -> USB
  std::vector<pollfd> pfds(nch);
  for (int ch = 0; ch < nch; ++ch) pfds[ch] = {socks[ch], POLLIN, 0};
  auto last_stat = std::chrono::steady_clock::now();
  while (!g_stop) {
    int n = poll(pfds.data(), pfds.size(), 200);
    if (n > 0) {
      for (int ch = 0; ch < nch; ++ch) {
        if (!(pfds[ch].revents & POLLIN)) continue;
        can_frame cf{};
        if (read(socks[ch], &cf, sizeof(cf)) != sizeof(cf)) continue;
        if (cf.can_id & CAN_ERR_FLAG) continue;
        if (listen[ch]) continue;
        jcan::can_frame f{};
        f.extended = cf.can_id & CAN_EFF_FLAG;
        f.rtr = cf.can_id & CAN_RTR_FLAG;
        f.id = cf.can_id & (f.extended ? CAN_EFF_MASK : CAN_SFF_MASK);
        f.dlc = cf.len;
        std::memcpy(f.data.data(), cf.data, cf.len);
        if (hw.send_on(static_cast<uint8_t>(ch + hwoff), f)) ++tx_count; else ++tx_err;
      }
    }
    if (std::chrono::steady_clock::now() - last_stat > std::chrono::seconds(60)) {
      last_stat = std::chrono::steady_clock::now();
      std::fprintf(stderr, "vn1640d: rx=%lu tx=%lu tx_err=%lu\n", rx_count.load(), tx_count.load(), tx_err.load());
    }
  }
  rx_thread.join();
  if (fr_tx_thread.joinable()) fr_tx_thread.join();
  if (sync_thread.joinable()) sync_thread.join();
  if (fr_txsock >= 0) close(fr_txsock);
  for (int ch = 0; ch < nch; ++ch) if (active[ch] && ch != primary) (void)hw.deactivate_extra_channel(static_cast<uint8_t>(ch + hwoff));
  if (fr_on) { std::vector<uint8_t> b(0x10, 0); uint32_t l = 0x10, id = 0x50403; std::memcpy(&b[0], &l, 4); std::memcpy(&b[4], &id, 4); (void)hw.raw_cmd(b.data(), 0x10); }
  hw.close();
  std::remove(map_path.c_str());
  std::fprintf(stderr, "vn1640d: stopped (rx=%lu tx=%lu tx_err=%lu)\n", rx_count.load(), tx_count.load(), tx_err.load());
  return 0;
}
