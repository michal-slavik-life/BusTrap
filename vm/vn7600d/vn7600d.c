// vn7600d - Vector VN7600 CAN <-> SocketCAN bridge (Linux, libusb, no Vector driver).
//
// Protocol found by reverse engineering VN7600.sys (see vault note vn7600-re.md). Summary:
//  - Power-up state: USB configuration 1 (bootcode). The firmware is NOT in flash for our use: it is
//    loaded into RAM with command 0x40 (S-record block, chunks of 0x3C0 to 0xA0100000+off), then
//    SET_CONFIGURATION(2) starts it. The block is extracted from VN7600.sys and is proprietary:
//    it is read from a local file and never shipped with this source.
//  - Config 2: commands on EP 0x01 (reply on EP 0x81, tag = id|0x80, result at +0x10),
//    event stream on EP 0x82 (records straddle USB transfers), CAN TX per channel on EP 0x03+ch.
//  - 0x31 FinishFwStartup must be sent exactly once per firmware load and only after the firmware
//    answers 0x20. A second 0x31 hangs the command path. We detect "already done" by trying to
//    activate channel 1: without 0x31 the firmware answers result 3.
//  - Per channel: 0x104 chip param {ch, bitrate, sjw 1, tseg1 4, tseg2 3, 1} (driver defaults),
//    0x103 output mode 1, 0x105 transceiver mode 9, 0x109 std acceptance bitmap (closed after
//    start; must be opened ONE dword per command, larger commands get no reply), 0x101 activate.
//  - Never sent: flash/param writes (0x21, 0x23, 0x24, 0x25, 0x2A, 0x2D, 0x30, 0x52, 0x53, 0x62, 0x67).
//
//  - Commands longer than 64 bytes must be written in 64-byte pieces (one bulk transfer each);
//    a single longer transfer times out, exactly 64 bytes gets no reply.
//  - FlexRay (FR-piggy, channel A): 0x37 transceiver {2,1}, 0x33 cluster config (XLfrClusterConfig,
//    79 u32), 0x35 StartupAndSync {helper, chn | flags<<8 | slot<<16, offset<<16 | rep<<24, b34 | txMode<<8},
//    0x34 mode {frMode, startupAttr}, 0x02 activate, 0x03 deactivate; FR replies carry the result at +0x0C.
//    Coldstart without other nodes: E-Ray startup frame (chn 1) + Fujitsu startup CC (chn 4), modes
//    {0,2} then {4,2}. FR events (bustype 2 at +0x0C): 0x81 RX, 0x83 TX ack, 0x88 POC status (+0x18),
//    0x80 start of cycle. Frame events: +0x08 u16 FR channel (1 = A), +0x18 u16 flags,
//    +0x1A u16 header CRC, +0x1C u16 slot, +0x1E u8 cycle, +0x1F u8 payload length (words), +0x20 data.
//
// usage: vn7600d [-b BITRATE] [-n NCH] [-v VBASE] [-f FWBLOCK] [-l] [-F CLUSTERCFG [-M MODE] [-K SLOT] [-W] [-C A|B|AB] [-U HOST:PORT]] [-Y HOST:PORT|off]
//   -C ch     FlexRay channel(s): A (default), B or AB (both; verified 2026-12-19 as coldstart helper)
//   CAN1..CANn -> vcan<VBASE>..  (default -n 3 -v 7: vcan7, vcan8, vcan9), -l = listen only
//   -F file   enable FlexRay with this cluster config (79 numbers, XLfrClusterConfig order)
//   -M mode   FlexRay operating mode (docs/flexray-modes.md):
//               cold-helper  start the cluster alone: E-Ray startup frame in the key slot + Fujitsu coldstart CC
//                            in key slot + 1 (default; bench with one ECU or with non-coldstart nodes)
//               cold         one coldstart node (E-Ray, key slot), needs a second coldstart node on the bus
//               sync         sync node (sync frame in the key slot), no coldstart
//               normal       integrate only, no key slot
//               spy          asynchronous monitor, never transmits
//   -K slot   key slot (default 1)
//   -W        send the wakeup pattern before startup
//   -U addr   FlexRay events as UDP text lines to HOST:PORT (default 127.0.0.1:29600)
//   -Y addr   time sync lines (SYNC cable pulses, CAN frames with device time, 52 MHz ticks) to HOST:PORT
//             (default 127.0.0.1:29620, 'off' = none; read by vnsync)
#include <libusb-1.0/libusb.h>
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VID 0x1248
#define PID 0x1030
#define MAXCH 3

static libusb_context *ctx;
static libusb_device_handle *h;
static volatile int running = 1;
static int nch = 3, vbase = 7, listen_only = 0;
static uint32_t bitrate = 500000;
static int sock[MAXCH];
static const char *fwpath = "/usr/local/share/vn7600d/vn7600_fwblock.bin";
static pthread_mutex_t cmd_mx = PTHREAD_MUTEX_INITIALIZER;
static const char *fr_cfg = NULL, *fr_mode = "cold-helper", *fr_udp = "127.0.0.1:29600";
static unsigned fr_key = 1; static int fr_wakeup = 0;
static unsigned fr_chmask = 1;   // -C A|B|AB: FlexRay channel(s) of this node (pChannels)
static int raw_debug = 0;  // env VN_RAWDEBUG=1
static volatile uint64_t trx_log_until = 0;   // set when 0x60 GetTransceiverInfo was sent
static const char *sync_udp = "127.0.0.1:29620";
static int ts_sock = -1; static struct sockaddr_in ts_addr;
static uint32_t ts_last = 0; static uint64_t ts_wraps = 0; static int ts_have = 0;
static unsigned long long mono_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (unsigned long long)t.tv_sec * 1000000000ull + (unsigned long long)t.tv_nsec; }
// 64-bit device time (52 MHz ticks) for a raw u32 of the current event; the wrap counter follows +0x10 of every event
static uint64_t ts_unwrap(uint32_t raw) { return ((ts_wraps - ((raw > ts_last && raw - ts_last > 0x80000000u) ? 1 : 0)) << 32) | raw; }
static void ts_send(const char *line) { if (ts_sock >= 0) sendto(ts_sock, line, strlen(line), 0, (struct sockaddr *)&ts_addr, sizeof ts_addr); }
static int fr_sock = -1, fr_on = 0;
static struct sockaddr_in fr_addr;

static void le(uint8_t *b, int o, uint32_t v) { memcpy(b + o, &v, 4); }
static uint32_t g32(const uint8_t *b, int o) { uint32_t v; memcpy(&v, b + o, 4); return v; }
static void on_sig(int s) { (void)s; running = 0; }

// Send one command on EP 0x01 (in 64-byte pieces), wait for its reply on EP 0x81.
// Returns the result dword at resoff (CAN: +0x10, FlexRay: +0x0C) or -1.
static int cmd_r(uint32_t len, uint32_t id, const uint32_t *p, int np, int resoff)
{
    uint8_t b[512] = {0}, in[4096];
    le(b, 0, len); le(b, 4, id);
    for (int i = 0; i < np; i++) le(b, 0x10 + 4 * i, p[i]);
    pthread_mutex_lock(&cmd_mx);
    int t = 0, r = 0;
    for (uint32_t o = 0; o < len && r == 0; o += 64)
        r = libusb_bulk_transfer(h, 0x01, b + o, (int)(len - o < 64 ? len - o : 64), &t, 2000);
    int res = -1;
    if (r == 0) {
        for (int k = 0; k < 20; k++) {
            t = 0;
            r = libusb_bulk_transfer(h, 0x81, in, sizeof in, &t, 1500);
            if (r && t == 0) break;
            if (t >= 20 && (g32(in, 4) & 0xFFFF) == (id | 0x80)) { res = (int)g32(in, resoff); break; }
        }
    }
    pthread_mutex_unlock(&cmd_mx);
    if (res < 0) fprintf(stderr, "vn7600d: cmd 0x%X: no reply (usb %d)\n", id, r);
    return res;
}
static int cmd(uint32_t len, uint32_t id, const uint32_t *p, int np) { return cmd_r(len, id, p, np, 0x10); }
static int frcmd(const char *name, uint32_t len, uint32_t id, const uint32_t *p, int np)
{
    int r = cmd_r(len, id, p, np, 0x0C);
    if (r != 0) fprintf(stderr, "vn7600d: FlexRay %s (0x%X) failed: %d\n", name, id, r);
    return r;
}

static void fr_send(const char *line)
{
    if (fr_sock >= 0) sendto(fr_sock, line, strlen(line), 0, (struct sockaddr *)&fr_addr, sizeof fr_addr);
}

// FlexRay bring-up on the FR-piggy (channel A). Returns 0 when the channel was activated.
static int fr_setup(void)
{
    static uint32_t c[79];
    FILE *f = fopen(fr_cfg, "r");
    if (!f) { fprintf(stderr, "vn7600d: cannot read FlexRay config %s\n", fr_cfg); return -1; }
    int n = 0;
    while (n < 79 && fscanf(f, " %u", &c[n]) == 1) n++;
    fclose(f);
    if (n != 79) { fprintf(stderr, "vn7600d: FlexRay config needs 79 values, got %d\n", n); return -1; }
    char host[64] = "127.0.0.1"; int port = 29600;
    sscanf(fr_udp, "%63[^:]:%d", host, &port);
    memset(&fr_addr, 0, sizeof fr_addr);
    fr_addr.sin_family = AF_INET; fr_addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &fr_addr.sin_addr) == 1) fr_sock = socket(AF_INET, SOCK_DGRAM, 0);
    int helper = !strcmp(fr_mode, "cold-helper"), cold = helper || !strcmp(fr_mode, "cold"), sync = !strcmp(fr_mode, "sync"), spy = !strcmp(fr_mode, "spy");
    if (!cold && !sync && !spy && strcmp(fr_mode, "normal")) { fprintf(stderr, "vn7600d: unknown FlexRay mode %s (cold-helper|cold|sync|normal|spy)\n", fr_mode); return -1; }
    c[38] = cold ? 1u : 0u; c[39] = (cold || sync) ? 1u : 0u;   // pKeySlotUsedForStartup / ForSync
    if (!fr_chmask) fr_chmask = 1;
    c[31] = fr_chmask; c[59] |= fr_chmask;                        // pChannels, gChannels
    unsigned keych = fr_chmask;                                    // channel(s) of the key slot (sync/startup) frame
    if (getenv("VN_FR_KEYCH")) keych = (unsigned)atoi(getenv("VN_FR_KEYCH")) & 3u;   // lab: e.g. pChannels A+B, sync only on B
    uint32_t attr = cold ? (fr_wakeup ? 4u : 2u) : (fr_wakeup ? 1u : 0u);   // XL_FR_MODE_*: wakeup 1, coldstart leading 2, both 4
    uint32_t p[32] = {0};
    frcmd("deactivate", 0x10, 0x03, p, 0);
    p[0] = 2; p[1] = 1;
    if (frcmd("transceiver", 0x18, 0x37, p, 2)) return -1;
    if (frcmd("cluster config", 0x154, 0x33, c, 79)) return -1;
    if (cold || sync) {
        uint32_t k[4] = {helper ? 1u : 0u, keych | (cold ? 3u : 2u) << 8 | fr_key << 16, 1u << 24, 8u | 1u << 8};  // E-Ray, key slot, channel mask
        if (frcmd("key slot frame E-Ray", 0x20, 0x35, k, 4)) return -1;
    }
    if (helper) {
        uint32_t k2[4] = {1, (keych == 2 ? 8u : 4u) | 3u << 8 | (fr_key + 1) << 16, 1u << 24, 8u | 1u << 8};   // Fujitsu coldstart CC, key slot + 1 (4 = A, 8 = B: guess)
        if (frcmd("startup frame Fujitsu", 0x20, 0x35, k2, 4)) return -1;
    }
    if (spy) { memset(p, 0, sizeof p); p[0] = 1; p[1] = 1; p[2] = 1; if (frcmd("spy", 0x1C, 0x65, p, 3)) return -1; }
    else { memset(p, 0, sizeof p); p[0] = 0; p[1] = attr;
    if (frcmd("mode E-Ray", 0x90, 0x34, p, 32)) return -1; }
    if (helper) { memset(p, 0, sizeof p); p[0] = 4; p[1] = 2; if (frcmd("mode Fujitsu", 0x90, 0x34, p, 32)) return -1; }
    memset(p, 0, sizeof p);
    if (frcmd("activate", 0x10, 0x02, p, 0)) return -1;
    fr_on = 1;
    fprintf(stderr, "vn7600d: FlexRay channel %s active (%s, %u kbit/s), events -> udp %s\n", fr_chmask == 3 ? "A+B" : fr_chmask == 2 ? "B" : "A",
            spy ? "spy, receive only" : helper ? "coldstart helper E-Ray+Fujitsu" : cold ? "coldstart node" : sync ? "sync node" : "integrating", c[1], fr_udp);
    return 0;
}

static const char *poc_name(uint32_t s)
{
    switch (s) {
    case 0x00: return "DEFAULT_CONFIG"; case 0x01: return "READY"; case 0x02: return "NORMAL_ACTIVE";
    case 0x03: return "NORMAL_PASSIVE"; case 0x04: return "HALT"; case 0x0F: return "CONFIG";
    case 0x21: return "COLDSTART_LISTEN"; case 0x22: return "COLDSTART_COLLISION_RESOLUTION";
    case 0x23: return "COLDSTART_CONSISTENCY_CHECK"; case 0x24: return "COLDSTART_GAP"; case 0x25: return "COLDSTART_JOIN";
    case 0x27: return "INTEGRATION_LISTEN"; case 0x28: return "INTEGRATION_CONSISTENCY_CHECK";
    case 0x29: return "INITIALIZE_SCHEDULE"; case 0x2A: return "ABORT_STARTUP"; case 0x2B: return "STARTUP_SUCCESS";
    default: return "OTHER";
    }
}

// FlexRay frame with device time for vnsync (same 52 MHz counter as CAN, so both land on the common time base)
static void ts_fr(const char *line, const uint8_t *e)
{
    if (ts_sock < 0) return;
    char out[760];
    snprintf(out, sizeof out, "%s t=%llu host=%llu", line, (unsigned long long)ts_unwrap(g32(e, 0x14)), mono_ns());
    ts_send(out);
}

static void fr_event(const uint8_t *e, int sz, int tag)
{
    char line[700];
    if (tag == 0x88 && sz >= 0x1C) {
        uint32_t st = g32(e, 0x18);
        static uint32_t last = 0xFFFF;
        if (st != last) fprintf(stderr, "vn7600d: FlexRay POC %s (0x%02X)\n", poc_name(st), st);
        last = st;
        snprintf(line, sizeof line, "FR VN7600 status 0x%02X %s", st, poc_name(st));
        fr_send(line);
    } else if ((tag == 0x81 || tag == 0x83) && sz >= 0x20) {
        int chn = e[8], plen = e[0x1F] * 2;
        if (0x20 + plen > sz) plen = sz - 0x20;
        int o = snprintf(line, sizeof line, "FR VN7600 %s %s slot=%u cycle=%u flags=0x%04X len=%d data=",
                         chn == 2 ? "B" : "A", tag == 0x81 ? "rx" : "txack",
                         e[0x1C] | e[0x1D] << 8, e[0x1E], e[0x18] | e[0x19] << 8, plen);
        for (int i = 0; i < plen && o < (int)sizeof line - 3; i++) o += snprintf(line + o, sizeof line - (size_t)o, "%02X", e[0x20 + i]);
        fr_send(line); ts_fr(line, e);
    } else if (tag == 0x8E && sz >= 0x2C) {
        // spy frame, same layout as on the VN7610: +0x1E flags, +0x20 slot, +0x22 header CRC, +0x24 payload words,
        // +0x25 cycle, +0x26 channel mask, +0x28 frame CRC (24 bit), payload at +0x2C
        int plen = e[0x24] * 2, chm = e[0x26] | e[0x27] << 8;
        if (0x2C + plen > sz) plen = sz - 0x2C;
        int o = snprintf(line, sizeof line, "FR VN7600 %s spy slot=%u cycle=%u flags=0x%04X len=%d hcrc=0x%03X fcrc=0x%06X data=",
                         (chm & 2) && !(chm & 1) ? "B" : "A", e[0x20] | e[0x21] << 8, e[0x25], e[0x1E], plen,
                         e[0x22] | e[0x23] << 8, (unsigned)(e[0x28] | e[0x29] << 8 | e[0x2A] << 16));
        for (int i = 0; i < plen && o < (int)sizeof line - 3; i++) o += snprintf(line + o, sizeof line - (size_t)o, "%02X", e[0x2C + i]);
        fr_send(line); ts_fr(line, e);
    } else if (tag == 0x8F && sz >= 0x1C) {
        snprintf(line, sizeof line, "FR VN7600 symbol 0x%02X", g32(e, 0x18));
        fr_send(line);
    } else if (getenv("VN_FRDEBUG")) {
        int o = snprintf(line, sizeof line, "FR VN7600 raw tag=0x%04X size=%d ", tag, sz);
        for (int i = 0; i < sz && i < 96 && o < (int)sizeof line - 3; i++) o += snprintf(line + o, sizeof line - (size_t)o, "%02X", e[i]);
        fr_send(line);
    }
}

static libusb_device_handle *open_dev(void)
{
    libusb_device_handle *d = libusb_open_device_with_vid_pid(ctx, VID, PID);
    if (d) libusb_set_auto_detach_kernel_driver(d, 1);
    return d;
}

// Bootcode (config 1): download the RAM firmware and switch to config 2.
static int load_firmware(void)
{
    FILE *f = fopen(fwpath, "rb");
    if (!f) { fprintf(stderr, "vn7600d: cannot open firmware block %s: %s\n", fwpath, strerror(errno)); return -1; }
    fseek(f, 0, SEEK_END); long n = ftell(f); rewind(f);
    uint8_t *blk = malloc((size_t)n);
    if (!blk || fread(blk, 1, (size_t)n, f) != (size_t)n) { fclose(f); free(blk); return -1; }
    fclose(f);
    if (libusb_claim_interface(h, 0)) { free(blk); return -1; }
    const uint32_t chunk = 0x3C0;
    static uint8_t b[0x24 + 0x3C0 + 4], in[512];
    { int t; while (!libusb_bulk_transfer(h, 0x81, in, sizeof in, &t, 100)) {} }   // drop stale replies
    for (long off = 0; off < n; off += chunk) {
        uint32_t cs = (n - off < chunk) ? (uint32_t)(n - off) : chunk, len = (cs + 0x27) & ~3u;
        memset(b, 0, len); le(b, 0, len); le(b, 4, 0x40); le(b, 0x10, 1); le(b, 0x14, 1);
        le(b, 0x18, 0xA0100000u); le(b, 0x1C, 0xA0100000u + (uint32_t)off); le(b, 0x20, cs);
        memcpy(b + 0x24, blk + off, cs);
        int t = 0, rw = 0, rr = 0;
        if ((rw = libusb_bulk_transfer(h, 0x01, b, (int)len, &t, 3000)) ||
            (rr = libusb_bulk_transfer(h, 0x81, in, sizeof in, &t, 3000)) || g32(in, 4) != 0xC0) {
            fprintf(stderr, "vn7600d: firmware download failed at %ld (write %d, read %d, reply 0x%X)\n", off, rw, rr, rr ? 0 : g32(in, 4));
            free(blk); return -1;
        }
    }
    free(blk);
    libusb_release_interface(h, 0);
    int r = libusb_set_configuration(h, 2);
    fprintf(stderr, "vn7600d: firmware loaded (%ld bytes), set_configuration(2)=%d\n", n, r);
    return 0;
}

static int setup_channel(uint32_t ch)
{
    uint32_t p[8];
    p[0] = ch; cmd(0x14, 0x102, p, 1);                       // clean state
    p[0] = ch; p[1] = bitrate; p[2] = 1; p[3] = 4; p[4] = 3; p[5] = 1;
    if (cmd(0x28, 0x104, p, 6) != 0) { fprintf(stderr, "vn7600d: CAN%u chip param rejected\n", ch); return -1; }
    p[0] = ch; p[1] = listen_only ? 2 : 1;
    if (cmd(0x18, 0x103, p, 2) != 0) return -1;
    p[0] = ch; p[1] = 9;
    if (cmd(0x18, 0x105, p, 2) != 0) return -1;
    for (uint32_t i = 0; i < 64; i++) {                        // open the std id bitmap
        p[0] = ch; p[1] = 1; p[2] = i * 4; p[3] = 4; p[4] = 0xFFFFFFFFu;
        if (cmd(0x24, 0x109, p, 5) != 0) { fprintf(stderr, "vn7600d: CAN%u filter dword %u failed\n", ch, i); return -1; }
    }
    p[0] = ch;
    return cmd(0x14, 0x101, p, 1) == 0 ? 0 : -1;
}

static int open_vcan(int idx)
{
    char name[IFNAMSIZ];
    snprintf(name, sizeof name, "vcan%d", vbase + idx);
    int s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
    if (s < 0) return -1;
    struct ifreq ifr; memset(&ifr, 0, sizeof ifr);
    strncpy(ifr.ifr_name, name, IFNAMSIZ - 1);
    if (ioctl(s, SIOCGIFINDEX, &ifr) < 0) { fprintf(stderr, "vn7600d: %s missing\n", name); close(s); return -1; }
    struct sockaddr_can a; memset(&a, 0, sizeof a);
    a.can_family = AF_CAN; a.can_ifindex = ifr.ifr_ifindex;
    if (bind(s, (struct sockaddr *)&a, sizeof a) < 0) { close(s); return -1; }
    return s;
}

static void write_map(void)
{
    mkdir("/run/vector", 0755);
    char path[96], tmp[100];
    snprintf(path, sizeof path, "/run/vector/vn7600-vcan%d.json", vbase);
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    FILE *m = fopen(tmp, "w");
    if (!m) return;
    fprintf(m, "{\n  \"device\": \"VN7600\",\n  \"usb_vid_pid\": \"1248:1030\",\n  \"usb_port\": null,\n"
               "  \"serial\": null,\n  \"daemon\": \"vn7600d\",\n  \"channels\": [\n");
    for (int i = 0; i < nch; i++)
        fprintf(m, "    {\"hw\": \"CAN%d\", \"vcan\": \"vcan%d\", \"bitrate\": %u, \"listen_only\": %s, \"state\": \"active\"}%s\n",
                i + 1, vbase + i, bitrate, listen_only ? "true" : "false", i + 1 < nch ? "," : "");
    fprintf(m, "  ],\n  \"flexray\": ");
    if (fr_on) fprintf(m, "{\"hw\": \"FR-A\", \"mode\": \"%s\", \"udp\": \"%s\", \"format\": \"text lines: FR VN7600 <A|B> <rx|txack> slot= cycle= flags= len= data= | FR VN7600 status 0xNN NAME\"}\n}\n", fr_mode, fr_udp);
    else fprintf(m, "null\n}\n");
    fclose(m);
    rename(tmp, path);
}

// Event stream EP 0x82 -> vcan. Records: u16 size, u16 tag, +0x0C bustype (1 = CAN), +0x0D channel.
// RX_OK 0x200: +0x1C dlc (low nibble), +0x20 id (bit31 = extended), +0x24 data[8].
static void *rx_thread(void *arg)
{
    (void)arg;
    static uint8_t acc[65536];
    int al = 0;
    uint8_t in[16384];
    while (running) {
        int n = 0;
        int r = libusb_bulk_transfer(h, 0x82, in, sizeof in, &n, 200);
        if (r == LIBUSB_ERROR_NO_DEVICE) { running = 0; break; }
        if (n <= 0) continue;
        if (al + n > (int)sizeof acc) al = 0;
        memcpy(acc + al, in, (size_t)n); al += n;
        int o = 0;
        while (o + 4 <= al) {
            int sz = acc[o] | acc[o + 1] << 8, tag = acc[o + 2] | acc[o + 3] << 8;
            if (sz < 0x10 || sz > 0x200 || (sz & 3) || tag == 0 || tag > 0x2FF) { o += 4; continue; } // resync
            if (o + sz > al) break;
            const uint8_t *e = acc + o;
            {   uint32_t raw = g32(e, 0x10);
                if (ts_have && raw < ts_last && ts_last - raw > 0x80000000u) ts_wraps++;
                if (!ts_have || raw >= ts_last || ts_last - raw > 0x80000000u) ts_last = raw;
                ts_have = 1; }
            if (tag == 0x000B && sz >= 0x18) {
                char line[160];
                snprintf(line, sizeof line, "PULSE VN7600 src=0x%02X t=%llu hz=52000000 host=%llu", e[0x0C], (unsigned long long)ts_unwrap(g32(e, 0x14)), mono_ns());
                ts_send(line);
            }
            if (tag == 0x0100 && sz >= 0x28 && trx_log_until) {
                // answer to 0x60 (verified 2026-12-20, lab VN7600 3x CANpiggy 1051cap + FRpiggy 1082cap): one event per slot,
                // +0x18 slot 0..4, +0x1C flags?, +0x24 u16 class (0x11 CAN piggy, 0x12 FlexRay piggy, 0x01 slot 0), +0x26 u16 subtype
                unsigned cls = e[0x24] | e[0x25] << 8, sub = e[0x26] | e[0x27] << 8;
                fprintf(stderr, "vn7600d: transceiver slot %u: class 0x%02X%s subtype %u (flags 0x%X)\n", g32(e, 0x18), cls,
                        cls == 0x11 ? " CAN piggy" : cls == 0x12 ? " FlexRay piggy" : "", sub, g32(e, 0x1C));
            }
            if (raw_debug && !(fr_on && e[0x0C] == 2 && tag >= 0x80 && tag <= 0x8F)) {  // reverse engineering: every non-FR-frame event
                fprintf(stderr, "vn7600d: raw tag=0x%04X size=%d:", tag, sz);
                for (int i = 0; i < sz && i < 64; i++) fprintf(stderr, " %02X", e[i]);
                fprintf(stderr, "\n");
            }
            if (fr_on && sz >= 0x10 && e[0x0C] == 2) fr_event(e, sz, tag);
            else if (tag == 0x200 && sz >= 0x2C && e[0x0C] == 1) {
                int ch = e[0x0D];
                if (ch >= 1 && ch <= nch && sock[ch - 1] >= 0) {
                    struct can_frame f; memset(&f, 0, sizeof f);
                    uint32_t id = g32(e, 0x20);
                    f.can_id = (id & 0x80000000u) ? ((id & CAN_EFF_MASK) | CAN_EFF_FLAG) : (id & CAN_SFF_MASK);
                    if (e[0x1C] & 0x10) f.can_id |= CAN_RTR_FLAG;  // INFERRED from driver flag handling
                    f.can_dlc = e[0x1C] & 0x0F; if (f.can_dlc > 8) f.can_dlc = 8;
                    memcpy(f.data, e + 0x24, 8);
                    if (ts_sock >= 0) {
                        char line[200]; int n = snprintf(line, sizeof line, "CAN VN7600 if=vcan%d id=%X dlc=%u data=", vbase + ch - 1, f.can_id, f.can_dlc);
                        for (int i = 0; i < f.can_dlc; i++) n += snprintf(line + n, sizeof line - n, "%02X", f.data[i]);
                        snprintf(line + n, sizeof line - n, " t=%llu host=%llu", (unsigned long long)ts_unwrap(g32(e, 0x14)), mono_ns());
                        ts_send(line);
                    }
                    if (raw_debug) fprintf(stderr, "RXTS ch=%d id=%X data0=%02X ts10=%u ts14=%u\n", ch, f.can_id, f.data[0], g32(e, 0x10), g32(e, 0x14));
                    if (write(sock[ch - 1], &f, sizeof f) < 0) { /* vcan down: drop */ }
                }
            }
            o += sz;
        }
        memmove(acc, acc + o, (size_t)(al - o)); al -= o;
    }
    return NULL;
}

int main(int argc, char **argv)
{
    int opt;
    raw_debug = getenv("VN_RAWDEBUG") != NULL;
    while ((opt = getopt(argc, argv, "b:n:v:f:lF:M:U:K:WY:C:")) != -1) {
        if (opt == 'b') bitrate = (uint32_t)strtoul(optarg, 0, 0);
        else if (opt == 'n') nch = atoi(optarg);
        else if (opt == 'v') vbase = atoi(optarg);
        else if (opt == 'f') fwpath = optarg;
        else if (opt == 'l') listen_only = 1;
        else if (opt == 'F') fr_cfg = optarg;
        else if (opt == 'M') fr_mode = optarg;
        else if (opt == 'K') fr_key = (unsigned)strtoul(optarg, NULL, 0);
        else if (opt == 'W') fr_wakeup = 1;
        else if (opt == 'C') fr_chmask = (strchr(optarg, 'A') || strchr(optarg, 'a') ? 1u : 0u) | (strchr(optarg, 'B') || strchr(optarg, 'b') ? 2u : 0u);
        else if (opt == 'U') fr_udp = optarg;
        else if (opt == 'Y') sync_udp = optarg;
        else { fprintf(stderr, "usage: vn7600d [-b bitrate] [-n 1..3] [-v vbase] [-f fwblock] [-l] [-F clustercfg [-M cold-helper|cold|sync|normal|spy] [-K slot] [-W] [-C A|B|AB] [-U host:port]] [-Y host:port|off]\n"); return 2; }
    }
    if (nch < 1 || nch > MAXCH) nch = MAXCH;
    if (strcmp(sync_udp, "off")) {
        char host[64] = "127.0.0.1"; int port = 29620;
        sscanf(sync_udp, "%63[^:]:%d", host, &port);
        memset(&ts_addr, 0, sizeof ts_addr);
        ts_addr.sin_family = AF_INET; ts_addr.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, host, &ts_addr.sin_addr) == 1) ts_sock = socket(AF_INET, SOCK_DGRAM, 0);
    }
    signal(SIGINT, on_sig); signal(SIGTERM, on_sig);
    if (libusb_init(&ctx)) return 1;
    if (!(h = open_dev())) { fprintf(stderr, "vn7600d: VN7600 (1248:1030) not found\n"); return 1; }

    int cfg = 0, loaded = 0; libusb_get_configuration(h, &cfg);
    if (cfg == 1) {
        loaded = 1;
        if (load_firmware()) return 1;
        libusb_close(h); h = NULL;
        for (int i = 0; i < 40 && !h; i++) { usleep(250000); h = open_dev(); }
        if (!h) { fprintf(stderr, "vn7600d: device gone after firmware start\n"); return 1; }
        libusb_get_configuration(h, &cfg);
    }
    if (cfg != 2) { fprintf(stderr, "vn7600d: unexpected USB configuration %d\n", cfg); return 1; }
    if (libusb_claim_interface(h, 0)) { fprintf(stderr, "vn7600d: claim failed\n"); return 1; }
    { uint8_t junk[8192]; int t;
      for (int k = 0; k < 16; k++) if (libusb_bulk_transfer(h, 0x81, junk, sizeof junk, &t, 50) && t == 0) break;
      for (int k = 0; k < 64; k++) if (libusb_bulk_transfer(h, 0x82, junk, sizeof junk, &t, 50) && t == 0) break; }

    // wait until the firmware answers 0x20 GetSoftwareVersion
    uint32_t sv[6] = {0, 0, 0, 0, 0xFFFFFFFFu};
    int up = 0;
    for (int i = 0; i < 60 && !up && running; i++) { if (cmd(0x28, 0x20, sv, 5) >= 0) up = 1; else sleep(1); }
    if (!up) { fprintf(stderr, "vn7600d: firmware does not answer\n"); return 1; }

    // 0x31 exactly once per firmware load: probe with an activation of CAN1 first
    // (we loaded the firmware ourselves -> always; otherwise only if activation is refused)
    uint32_t p[2] = {1, 0};
    int pr = 1;
    if (!loaded) { pr = cmd(0x14, 0x101, p, 1); cmd(0x14, 0x102, p, 1); }
    if (pr != 0) {
        fprintf(stderr, "vn7600d: finishing firmware startup (0x31)\n");
        if (cmd(0x10, 0x31, NULL, 0) != 0) { fprintf(stderr, "vn7600d: 0x31 failed\n"); return 1; }
    }
    p[0] = 1; p[1] = 0;
    cmd(0x18, 0x26, p, 2);                                      // RX event transfer mode

    for (int i = 0; i < nch; i++) {
        sock[i] = open_vcan(i);
        if (setup_channel((uint32_t)(i + 1)) != 0) { fprintf(stderr, "vn7600d: CAN%d setup failed\n", i + 1); return 1; }
        fprintf(stderr, "vn7600d: VN7600 CAN%d -> vcan%d, %u bit/s%s\n", i + 1, vbase + i, bitrate, listen_only ? " (listen only)" : "");
    }
    if (fr_cfg && fr_setup() != 0) fprintf(stderr, "vn7600d: FlexRay not started, CAN keeps running\n");
    write_map();

    pthread_t rt; pthread_create(&rt, NULL, rx_thread, NULL);
    if (!getenv("VN_NO_TRXINFO")) {   // 0x60 GetTransceiverInfo, mask 0xF = all channels (read-only; Vector driver at card setup)
        uint32_t m[1] = {0xF};
        trx_log_until = 1;
        int tr = cmd(0x14, 0x60, m, 1);
        fprintf(stderr, "vn7600d: transceiver info request (0x60): result %d\n", tr);
    }
    struct pollfd pf[MAXCH];
    uint8_t trans = 0;
    while (running) {
        for (int i = 0; i < nch; i++) { pf[i].fd = sock[i]; pf[i].events = POLLIN; pf[i].revents = 0; }
        if (poll(pf, (nfds_t)nch, 300) <= 0) continue;
        for (int i = 0; i < nch; i++) {
            if (!(pf[i].revents & POLLIN)) continue;
            struct can_frame f;
            if (read(sock[i], &f, sizeof f) != sizeof f || listen_only) continue;
            // TX record (0x14 bytes, from driver fn 0x430740): id, data0-3, data4-7, uhandle, ctrl
            uint8_t rec[20] = {0};
            uint32_t id = (f.can_id & CAN_EFF_FLAG) ? ((f.can_id & CAN_EFF_MASK) | 0x80000000u) : (f.can_id & CAN_SFF_MASK);
            le(rec, 0, id);
            memcpy(rec + 4, f.data, 8);
            le(rec, 12, ((uint32_t)(i + 1) << 24) | trans++);
            le(rec, 16, (f.can_dlc & 0x0F) | ((f.can_id & CAN_RTR_FLAG) ? 0x10u : 0u));
            int t = 0;
            int r = libusb_bulk_transfer(h, (unsigned char)(0x03 + i + 1), rec, sizeof rec, &t, 1000);
            if (r == LIBUSB_ERROR_NO_DEVICE) running = 0;
        }
    }
    for (int i = 0; i < nch; i++) { uint32_t q[1] = {(uint32_t)(i + 1)}; cmd(0x14, 0x102, q, 1); }
    if (fr_on) { uint32_t q[1] = {0}; frcmd("deactivate", 0x10, 0x03, q, 0); }
    pthread_join(rt, NULL);
    char path[96]; snprintf(path, sizeof path, "/run/vector/vn7600-vcan%d.json", vbase); unlink(path);
    libusb_release_interface(h, 0); libusb_close(h); libusb_exit(ctx);
    return 0;
}
