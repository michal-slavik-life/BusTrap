// pcand - bridges a PEAK-System PCAN-USB (0c72:000c) to a Linux SocketCAN interface (default vcan4)
// from user space with libusb, for kernels without the peak_usb driver (OrbStack VM on the Mac).
// Protocol follows the Linux driver drivers/net/can/usb/peak_usb/pcan_usb.c (GPL-2.0, PEAK-System);
// this file re-implements the documented wire format, it does not copy driver code.
//
// usage: pcand [-b BITRATE] [-i IFACE] [-l]
//   -b 500000   10k,20k,50k,100k,125k,250k,500k,800k,1M (standard PEAK BTR0/BTR1 values)
//   -i vcan4    SocketCAN interface to bridge to (must exist)
//   -l          listen-only (silent, no ACK, nothing transmitted)
// Writes /run/vector/pcan-<iface>.json (dir from VECTOR_MAP_DIR) for BusTap.
#include <libusb-1.0/libusb.h>
#include <linux/can.h>
#include <linux/can/error.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>

namespace {
constexpr uint16_t VID = 0x0c72, PID = 0x000c;
constexpr uint8_t EP_CMD_OUT = 0x01, EP_CMD_IN = 0x81, EP_MSG_OUT = 0x02, EP_MSG_IN = 0x82;
constexpr int CMD_LEN = 16, BUF = 64;
enum : uint8_t { CMD_BITRATE = 1, CMD_SET_BUS = 3, CMD_SN = 6, CMD_REGISTER = 9, CMD_EXT_VCC = 10, CMD_ERR_FR = 11, CMD_LED = 12 };
enum : uint8_t { GET = 1, SET = 2, BUS_XCVER = 2, BUS_SILENT = 3 };
enum : uint8_t { SL_TS = 0x80, SL_INTERNAL = 0x40, SL_EXT = 0x20, SL_RTR = 0x10, SL_DLC = 0x0f };
enum : uint8_t { REC_ERROR = 1, REC_ANALOG = 2, REC_BUSLOAD = 3, REC_TS = 4, REC_BUSEVT = 5 };
enum : uint8_t { ERR_RXQOVR = 0x02, ERR_BUS_LIGHT = 0x04, ERR_BUS_HEAVY = 0x08, ERR_BUS_OFF = 0x10, ERR_QOVR = 0x40 };

std::atomic<bool> g_stop{false};
void on_signal(int) { g_stop = true; }

struct Btr { uint32_t bps; uint8_t btr0, btr1; };
// 8 MHz SJA1000 clock, the values PEAK's own tools use (sample point ~87.5 %).
constexpr Btr kRates[] = {{10000, 0x67, 0x2f}, {20000, 0x53, 0x2f}, {50000, 0x47, 0x2f}, {100000, 0x43, 0x2f}, {125000, 0x03, 0x1c},
                          {250000, 0x01, 0x1c}, {500000, 0x00, 0x1c}, {800000, 0x00, 0x16}, {1000000, 0x00, 0x14}};

libusb_device_handle* g_h = nullptr;
std::mutex g_cmd_mx;

int send_cmd(uint8_t f, uint8_t n, const uint8_t* args = nullptr) {
  uint8_t b[CMD_LEN]{};
  b[0] = f; b[1] = n;
  if (args) std::memcpy(b + 2, args, CMD_LEN - 2);
  int done = 0;
  std::lock_guard<std::mutex> l(g_cmd_mx);
  return libusb_bulk_transfer(g_h, EP_CMD_OUT, b, CMD_LEN, &done, 1000);
}
int set1(uint8_t f, uint8_t n, uint8_t a0) { uint8_t a[14]{}; a[0] = a0; return send_cmd(f, n, a); }
int get_rsp(uint8_t f, uint8_t n, uint8_t* out14) {
  if (int r = send_cmd(f, n)) return r;
  uint8_t b[CMD_LEN]{};
  int done = 0;
  std::lock_guard<std::mutex> l(g_cmd_mx);
  int r = libusb_bulk_transfer(g_h, EP_CMD_IN, b, CMD_LEN, &done, 1000);
  if (!r && out14) std::memcpy(out14, b + 2, 14);
  return r;
}
int set_bus(bool on) {
  if (int r = set1(CMD_SET_BUS, BUS_XCVER, on)) return r;
  if (!on) { uint8_t a[14]{}; a[1] = 0x01; return send_cmd(CMD_REGISTER, SET, a); }  // SJA1000 reset mode
  std::this_thread::sleep_for(std::chrono::milliseconds(10));
  return 0;
}

int open_can(const std::string& ifname) {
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

struct State { int rxerr = 0, txerr = 0; int bus = 0; /* 0 active 1 warning 2 passive 3 off */ };

uint16_t le16(const uint8_t* p) { return uint16_t(p[0] | p[1] << 8); }
uint32_t le32(const uint8_t* p) { return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24; }
}  // namespace

int main(int argc, char** argv) {
  uint32_t bps = 500000;
  std::string iface = "vcan4";
  bool listen = false;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto next = [&]() -> std::string { if (i + 1 >= argc) { std::fprintf(stderr, "missing value for %s\n", a.c_str()); std::exit(2); } return argv[++i]; };
    if (a == "-b") bps = std::stoul(next());
    else if (a == "-i") iface = next();
    else if (a == "-l") listen = true;
    else { std::fprintf(stderr, "unknown option %s\n", a.c_str()); return 2; }
  }
  const Btr* rate = nullptr;
  for (auto& r : kRates) if (r.bps == bps) rate = &r;
  if (!rate) { std::fprintf(stderr, "unsupported bitrate %u\n", bps); return 2; }

  int sock = open_can(iface);
  if (sock < 0) { std::fprintf(stderr, "cannot open %s (create it: ip link add %s type vcan && ip link set up %s)\n", iface.c_str(), iface.c_str(), iface.c_str()); return 1; }
  can_err_mask_t none = 0;
  setsockopt(sock, SOL_CAN_RAW, CAN_RAW_ERR_FILTER, &none, sizeof(none));  // our own error frames are not sent back to USB

  std::signal(SIGINT, on_signal);
  std::signal(SIGTERM, on_signal);
  if (libusb_init(nullptr)) { std::fprintf(stderr, "libusb_init failed\n"); return 1; }
  g_h = libusb_open_device_with_vid_pid(nullptr, VID, PID);
  if (!g_h) { std::fprintf(stderr, "PCAN-USB (0c72:000c) not found or no permission\n"); return 1; }
  libusb_set_auto_detach_kernel_driver(g_h, 1);
  if (int r = libusb_claim_interface(g_h, 0)) { std::fprintf(stderr, "claim interface: %s\n", libusb_error_name(r)); return 1; }
  libusb_device_descriptor dd{};
  libusb_get_device_descriptor(libusb_get_device(g_h), &dd);
  int hwrev = dd.bcdDevice >> 8;

  uint8_t a[14]{};
  uint32_t serial = 0;
  if (int r = get_rsp(CMD_SN, GET, a)) { std::fprintf(stderr, "reading serial number: %s\n", libusb_error_name(r)); return 1; }
  serial = le32(a);
  std::fprintf(stderr, "pcand: PCAN-USB hwrev %d serial %08X\n", hwrev, serial);

  set_bus(false);
  { uint8_t b[14]{}; b[0] = rate->btr1; b[1] = rate->btr0; send_cmd(CMD_BITRATE, SET, b); }
  set1(CMD_ERR_FR, SET, 0x02 | 0x04);                 // report rx/tx error counter changes
  if (hwrev > 3) set1(CMD_SET_BUS, BUS_SILENT, listen);
  else if (listen) std::fprintf(stderr, "pcand: hwrev %d has no silent mode, listen-only only suppresses transmit\n", hwrev);
  set1(CMD_EXT_VCC, SET, 0);
  if (int r = set_bus(true)) { std::fprintf(stderr, "bus on: %s\n", libusb_error_name(r)); return 1; }
  std::fprintf(stderr, "pcand: PCAN-USB -> %s, %u bit/s%s\n", iface.c_str(), bps, listen ? ", listen-only" : "");

  const char* map_dir = std::getenv("VECTOR_MAP_DIR") ? std::getenv("VECTOR_MAP_DIR") : "/run/vector";
  std::string map_path = std::string(map_dir) + "/pcan-" + iface + ".json";
  ::mkdir(map_dir, 0755);
  if (FILE* mf = std::fopen((map_path + ".tmp").c_str(), "w")) {
    std::fprintf(mf, "{\n  \"device\": \"PCAN-USB\",\n  \"usb_vid_pid\": \"0c72:000c\",\n  \"serial\": \"%08X\",\n  \"daemon\": \"pcand\",\n  \"channels\": [\n"
                     "    {\"hw\": \"PCAN\", \"vcan\": \"%s\", \"bitrate\": %u, \"listen_only\": %s, \"state\": \"active\"}\n  ]\n}\n",
                 serial, iface.c_str(), bps, listen ? "true" : "false");
    std::fclose(mf);
    std::rename((map_path + ".tmp").c_str(), map_path.c_str());
  }

  std::atomic<unsigned long> rx_count{0}, tx_count{0}, tx_err{0}, err_frames{0};
  State st;
  std::atomic<bool> bus_off{false};
  auto write_frame = [&](const can_frame& cf) { if (write(sock, &cf, sizeof(cf)) == sizeof(cf)) ++rx_count; };
  auto error_frame = [&](uint32_t id_bits, uint8_t ctrl, bool overflow) {
    can_frame cf{};
    cf.can_id = CAN_ERR_FLAG | CAN_ERR_CNT | id_bits;
    cf.len = CAN_ERR_DLC;
    cf.data[1] = ctrl | (overflow ? CAN_ERR_CRTL_RX_OVERFLOW : 0);
    cf.data[6] = uint8_t(st.txerr);
    cf.data[7] = uint8_t(st.rxerr);
    if (write(sock, &cf, sizeof(cf)) == sizeof(cf)) ++err_frames;
  };

  // USB -> SocketCAN
  std::thread rx_thread([&] {
    uint8_t buf[BUF];
    while (!g_stop) {
      int n = 0;
      int r = libusb_bulk_transfer(g_h, EP_MSG_IN, buf, BUF, &n, 200);
      if (r == LIBUSB_ERROR_TIMEOUT) continue;
      if (r) { std::fprintf(stderr, "pcand: USB RX error: %s\n", libusb_error_name(r)); if (r == LIBUSB_ERROR_NO_DEVICE) { g_stop = true; break; } std::this_thread::sleep_for(std::chrono::milliseconds(100)); continue; }
      if (n <= 2) continue;
      const uint8_t* p = buf + 2;
      const uint8_t* end = buf + n;
      int ts_seen = 0;
      auto skip_ts = [&]() -> bool { int k = ts_seen++ ? 1 : 2; if (p + k > end) return false; p += k; return true; };
      for (int rec = 0; rec < buf[1] && p < end; ++rec) {
        uint8_t sl = *p++;
        uint8_t len = sl & SL_DLC;
        if (sl & SL_INTERNAL) {
          if (p + 2 > end) break;
          uint8_t f = p[0], nn = p[1];
          p += 2;
          if ((sl & SL_TS) && !skip_ts()) break;
          if (f == REC_ERROR) {
            int nb = (nn & ERR_BUS_OFF) ? 3 : (nn & ERR_BUS_HEAVY) ? ((st.txerr >= 128 || st.rxerr >= 128) ? 2 : 1) : 0;
            bool ovr = nn & ERR_RXQOVR;
            if (nb != st.bus || ovr) {
              uint8_t ctrl = 0;
              if (nb == 1) ctrl = (st.txerr >= st.rxerr ? CAN_ERR_CRTL_TX_WARNING : 0) | (st.rxerr >= st.txerr ? CAN_ERR_CRTL_RX_WARNING : 0);
              if (nb == 2) ctrl = (st.txerr >= st.rxerr ? CAN_ERR_CRTL_TX_PASSIVE : 0) | (st.rxerr >= st.txerr ? CAN_ERR_CRTL_RX_PASSIVE : 0);
              if (nb == 0 && st.bus > 0) ctrl = CAN_ERR_CRTL_ACTIVE;
              uint32_t id = (nb == 3 ? CAN_ERR_BUSOFF : 0) | (ctrl || ovr ? CAN_ERR_CRTL : 0);
              if (nb != st.bus) std::fprintf(stderr, "pcand: bus state %s (tx %d / rx %d)\n", nb == 3 ? "BUS-OFF" : nb == 2 ? "error passive" : nb == 1 ? "warning" : "error active", st.txerr, st.rxerr);
              st.bus = nb;
              if (nb == 3) bus_off = true;
              error_frame(id, ctrl, ovr);
            }
          } else if (f == REC_ANALOG) len = 2;
          else if (f == REC_BUSLOAD) len = 1;
          else if (f == REC_BUSEVT && (nn == 0x00 || nn == 0x80) && p + 3 <= end) { st.rxerr = p[1]; st.txerr = p[2]; }
          if (p + len > end) break;
          p += len;
          continue;
        }
        can_frame cf{};
        uint32_t idf;
        if (sl & SL_EXT) { if (p + 4 > end) break; idf = le32(p); cf.can_id = (idf >> 3) | CAN_EFF_FLAG; p += 4; }
        else { if (p + 2 > end) break; idf = le16(p); cf.can_id = idf >> 5; p += 2; }
        cf.len = len > 8 ? 8 : len;
        if (!skip_ts()) break;
        if (sl & SL_RTR) cf.can_id |= CAN_RTR_FLAG;
        else {
          if (p + len > end) break;
          std::memcpy(cf.data, p, cf.len);
          p += len;
          if (idf & 0x01) ++p;  // SRR echo carries one private byte
        }
        write_frame(cf);
      }
    }
  });

  // SocketCAN -> USB
  pollfd pfd{sock, POLLIN, 0};
  uint8_t tx_seq = 0;
  auto last_stat = std::chrono::steady_clock::now();
  auto off_since = std::chrono::steady_clock::time_point{};
  while (!g_stop) {
    // Bus-off: restart the controller after 1 s, like "ip link set ... type can restart-ms 1000".
    if (bus_off) {
      auto now = std::chrono::steady_clock::now();
      if (off_since == decltype(off_since){}) off_since = now;
      else if (now - off_since > std::chrono::seconds(1)) {
        set_bus(false); set_bus(true);
        bus_off = false; off_since = {};
        std::fprintf(stderr, "pcand: restarted after bus-off\n");
      }
    }
    if (poll(&pfd, 1, 200) > 0 && (pfd.revents & POLLIN)) {
      can_frame cf{};
      if (read(sock, &cf, sizeof(cf)) == sizeof(cf) && !(cf.can_id & CAN_ERR_FLAG) && !listen) {
        uint8_t o[BUF]{};
        o[0] = 2; o[1] = 1;
        uint8_t* p = o + 2;
        uint8_t len = cf.len > 8 ? 8 : cf.len;
        *p = len | ((cf.can_id & CAN_RTR_FLAG) ? SL_RTR : 0);
        if (cf.can_id & CAN_EFF_FLAG) {
          *p++ |= SL_EXT;
          uint32_t v = (cf.can_id & CAN_EFF_MASK) << 3;
          for (int k = 0; k < 4; ++k) *p++ = uint8_t(v >> (8 * k));
        } else {
          ++p;
          uint16_t v = uint16_t((cf.can_id & CAN_SFF_MASK) << 5);
          *p++ = uint8_t(v); *p++ = uint8_t(v >> 8);
        }
        if (!(cf.can_id & CAN_RTR_FLAG)) { std::memcpy(p, cf.data, len); p += len; }
        o[BUF - 1] = tx_seq++;
        int done = 0;
        if (libusb_bulk_transfer(g_h, EP_MSG_OUT, o, BUF, &done, 1000) == 0) ++tx_count; else ++tx_err;
      }
    }
    if (std::chrono::steady_clock::now() - last_stat > std::chrono::seconds(60)) {
      last_stat = std::chrono::steady_clock::now();
      std::fprintf(stderr, "pcand: rx=%lu tx=%lu tx_err=%lu err_frames=%lu (tx %d / rx %d)\n", rx_count.load(), tx_count.load(), tx_err.load(), err_frames.load(), st.txerr, st.rxerr);
    }
  }
  rx_thread.join();
  set_bus(false);
  libusb_release_interface(g_h, 0);
  libusb_close(g_h);
  libusb_exit(nullptr);
  std::remove(map_path.c_str());
  std::fprintf(stderr, "pcand: stopped (rx=%lu tx=%lu tx_err=%lu)\n", rx_count.load(), tx_count.load(), tx_err.load());
  return 0;
}
