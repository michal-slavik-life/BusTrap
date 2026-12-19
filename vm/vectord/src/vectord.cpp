// vectord — TCP proxy daemon for Vector VN1640A CAN interfaces.
//
// Grows out of vn1640d.cpp: same jcan::vector_xl backend, plus a TCP server
// speaking the vectord binary protocol (docs/vectord-protocol.md), optional
// SocketCAN mirror (vcan0..3), in-daemon cyclic TX and per-channel stats.
//
// usage: vectord [--mock] [--listen ADDR] [--port N] [--vcan-prefix P] [--no-vcan]
//   --mock           use the mock echo backend instead of real hardware (tests)
//   --listen ADDR    bind address (default 0.0.0.0)
//   --port N         TCP port (default 29540)
//   --vcan-prefix P  SocketCAN mirror prefix (default "vcan"; interfaces must exist)
//   --no-vcan        disable the SocketCAN mirror
#include <arpa/inet.h>
#include <fcntl.h>
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <poll.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "types.hpp"
#include "vectord_backends.hpp"
#include "vectord_protocol.hpp"

namespace {

std::atomic<bool> g_stop{false};
void on_signal(int) { g_stop = true; }

constexpr int k_nch = 4;               // VN1640A has 4 CAN channels
constexpr size_t k_outq_cap = 4u << 20;  // per-client output buffer cap (4 MiB)
constexpr int k_stats_interval_ms = 1000;

// ------------------------------------------------------------------ helpers
constexpr uint32_t est_bits(const jcan::can_frame& f) {
    // Approximate on-wire bits (no bit stuffing): classic 47 + 8*len, +22 extended,
    // +12 CAN FD overhead. Good enough for a busload estimate, documented as such.
    uint32_t bits = f.rtr ? 47u : 47u + 8u * jcan::frame_payload_len(f);
    if (f.extended) bits += 22u;
    if (f.fd) bits += 12u;
    return bits;
}

int64_t now_ns() {
    return std::chrono::duration_cast<std::chrono::nanoseconds>(
               std::chrono::system_clock::now().time_since_epoch())
        .count();
}

int open_vcan(const std::string& ifname) {
    int s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
    if (s < 0) return -1;
    ifreq ifr{};
    std::snprintf(ifr.ifr_name, IFNAMSIZ, "%s", ifname.c_str());
    if (ioctl(s, SIOCGIFINDEX, &ifr) < 0) {
        close(s);
        return -1;
    }
    sockaddr_can addr{};
    addr.can_family = AF_CAN;
    addr.can_ifindex = ifr.ifr_ifindex;
    if (bind(s, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        close(s);
        return -1;
    }
    int fl = fcntl(s, F_GETFL, 0);
    fcntl(s, F_SETFL, fl | O_NONBLOCK);  // never block the RX thread on a full vcan
    return s;
}

// ------------------------------------------------------------------ client
struct Client {
    int fd{-1};
    std::mutex mtx;
    std::vector<uint8_t> wbuf;   // pending output bytes
    size_t woff{0};              // bytes already sent from wbuf front
    std::vector<uint8_t> rbuf;   // incoming bytes awaiting a full message
    uint32_t sub_ch_mask{0};     // bit n = channel n interested in RX
    uint32_t ev_mask{0};         // vprot::sub_events
    bool hello{false};
    uint64_t dropped{0};         // output messages dropped (buffer overflow)
};

// ------------------------------------------------------------------ cyclic TX
struct Cyclic {
    uint32_t handle{};
    uint16_t ch{};
    uint64_t period_us{};
    uint32_t count_left{0};  // 0 = forever
    jcan::can_frame frame{};
    std::chrono::steady_clock::time_point next{};
    int owner_fd{-1};  // cyclic entries die with their client
};

struct TxRequest {
    Client* client{nullptr};
    uint32_t seq{};
    jcan::can_frame frame{};
};

// ------------------------------------------------------------------ daemon state
struct ChanStats {
    bool open{false};
    uint32_t bitrate{0};
    bool listen_only{false};
    uint64_t frames_rx{0};
    uint64_t frames_tx{0};
    uint64_t drops{0};
    uint64_t bits_window{0};  // bits since last stats tick
};

struct Daemon {
    std::unique_ptr<vectord::channel_backend> be;
    ChanStats ch[k_nch];
    std::vector<Client*> clients;
    std::mutex clients_mtx;
    std::mutex stats_mtx;

    std::mutex tx_mtx;
    std::condition_variable tx_cv;
    std::vector<TxRequest> txq;

    std::mutex cyc_mtx;
    std::map<uint32_t, Cyclic> cyclic;

    int vcan_socks[k_nch]{-1, -1, -1, -1};
    int wake_pipe[2]{-1, -1};

    std::atomic<bool> dev_lost{false};
    bool lost_notified{false};

    void wake() {
        if (wake_pipe[1] >= 0) {
            char b = 1;
            ssize_t r = ::write(wake_pipe[1], &b, 1);
            (void)r;
        }
    }
};

Daemon g;

// Append a framed message to a client's output buffer. Caller must NOT hold
// other daemon locks that could invert with Client::mtx (order: daemon -> client).
void enqueue_locked(Client* c, const uint8_t* data, size_t len) {
    if (c->wbuf.size() - c->woff + len > k_outq_cap) {
        ++c->dropped;  // client too slow: drop the new message (simple, bounded memory)
        return;
    }
    c->wbuf.insert(c->wbuf.end(), data, data + len);
}

// send one fully-built message (frames it with length+type, queues, wakes main loop)
void send_msg(Client* c, uint16_t type, const uint8_t* payload, size_t plen) {
    std::vector<uint8_t> m(6 + plen);
    vprot::put_u32(m.data(), static_cast<uint32_t>(2 + plen));
    vprot::put_u16(m.data() + 4, type);
    if (plen) std::memcpy(m.data() + 6, payload, plen);
    {
        std::lock_guard lk(c->mtx);
        enqueue_locked(c, m.data(), m.size());
    }
    g.wake();
}

void send_result(Client* c, uint16_t code, uint16_t ref_type) {
    uint8_t p[3];
    vprot::put_u16(p, code);
    p[2] = static_cast<uint8_t>(ref_type);
    send_msg(c, vprot::RESULT, p, 3);
}

void broadcast(uint16_t type, const uint8_t* payload, size_t plen, uint32_t ev_bit) {
    std::vector<uint8_t> m(6 + plen);
    vprot::put_u32(m.data(), static_cast<uint32_t>(2 + plen));
    vprot::put_u16(m.data() + 4, type);
    if (plen) std::memcpy(m.data() + 6, payload, plen);
    std::lock_guard lk(g.clients_mtx);
    for (Client* c : g.clients) {
        std::lock_guard cl(c->mtx);
        if (c->hello && (c->ev_mask & ev_bit)) enqueue_locked(c, m.data(), m.size());
    }
}

// ------------------------------------------------------------------ RX fanout
void fanout_rx(const jcan::can_frame& f) {
    uint16_t ch = (f.source < k_nch) ? f.source : 0;

    uint32_t flags = 0;
    if (f.extended) flags |= vprot::F_EXT;
    if (f.rtr) flags |= vprot::F_RTR;
    if (f.fd) flags |= vprot::F_FD;
    if (f.brs) flags |= vprot::F_BRS;
    if (f.tx) flags |= vprot::F_TX_ECHO;  // set by the mock echo backend

    uint8_t len = jcan::frame_payload_len(f);

    std::vector<uint8_t> payload(2 + 8 + 8 + 4 + 4 + 1 + len);
    size_t o = 0;
    vprot::put_u16(payload.data() + o, ch);
    o += 2;
    vprot::put_u64(payload.data() + o, f.hw_ts_us);
    o += 8;
    vprot::put_u64(payload.data() + o, static_cast<uint64_t>(now_ns()));
    o += 8;
    vprot::put_u32(payload.data() + o, f.id);
    o += 4;
    vprot::put_u32(payload.data() + o, flags);
    o += 4;
    payload[o++] = len;
    std::memcpy(payload.data() + o, f.data.data(), len);

    // SocketCAN mirror (RX direction), best effort, non-blocking
    if (g.vcan_socks[ch] >= 0) {
        can_frame cf{};
        cf.can_id = f.id | (f.extended ? CAN_EFF_FLAG : 0) | (f.rtr ? CAN_RTR_FLAG : 0);
        cf.len = len;
        std::memcpy(cf.data, f.data.data(), len);
        ssize_t r = ::write(g.vcan_socks[ch], &cf, sizeof(cf));
        (void)r;
    }

    {
        std::lock_guard lk(g.stats_mtx);
        ++g.ch[ch].frames_rx;
        g.ch[ch].bits_window += est_bits(f);
    }

    std::vector<uint8_t> m(6 + payload.size());
    vprot::put_u32(m.data(), static_cast<uint32_t>(2 + payload.size()));
    vprot::put_u16(m.data() + 4, vprot::RX_FRAME);
    std::memcpy(m.data() + 6, payload.data(), payload.size());

    bool delivered = false;
    {
        std::lock_guard lk(g.clients_mtx);
        for (Client* c : g.clients) {
            std::lock_guard cl(c->mtx);
            if (!c->hello) continue;
            if (!(c->sub_ch_mask & (1u << ch)) || !(c->ev_mask & vprot::EV_RX)) continue;
            enqueue_locked(c, m.data(), m.size());
            delivered = true;
        }
    }
    if (!delivered) {
        std::lock_guard lk(g.stats_mtx);
        ++g.ch[ch].drops;
    }
}

// ------------------------------------------------------------------ TX helpers
// Called from the TX thread with tx_mtx held.
void do_tx(Client* client, uint32_t seq, const jcan::can_frame& frame, uint16_t ch) {
    uint16_t code = vprot::OK;
    uint64_t hw_ts = 0;  // real TX hardware timestamp needs the FW TX-receipt event;
                         // not surfaced by jcan yet -> always 0 (see phase-2 report)
    if (g.dev_lost) {
        code = vprot::ERR_DEVICE_LOST;
    } else {
        jcan::can_frame f = frame;
        if (auto r = g.be->send(ch, f); !r) {
            code = vprot::ERR_INTERNAL;
            std::fprintf(stderr, "vectord: send ch%u failed: %s\n", ch, jcan::to_string(r.error()));
        }
    }
    if (code == vprot::OK) {
        {
            std::lock_guard lk(g.stats_mtx);
            ++g.ch[ch].frames_tx;
            g.ch[ch].bits_window += est_bits(frame);
        }
        if (g.vcan_socks[ch] >= 0) {  // mirror TX to SocketCAN too
            can_frame cf{};
            cf.can_id = frame.id | (frame.extended ? CAN_EFF_FLAG : 0) | (frame.rtr ? CAN_RTR_FLAG : 0);
            cf.len = jcan::frame_payload_len(frame);
            std::memcpy(cf.data, frame.data.data(), cf.len);
            ssize_t r = ::write(g.vcan_socks[ch], &cf, sizeof(cf));
            (void)r;
        }
    }
    if (client) {
        uint8_t p[14];
        vprot::put_u32(p, seq);
        vprot::put_u16(p + 4, code);
        vprot::put_u64(p + 6, hw_ts);
        send_msg(client, vprot::TX_ACK, p, 14);
    }
}

// ------------------------------------------------------------------ threads
void rx_thread() {
    while (!g_stop) {
        auto r = g.be->recv_batch(50);
        if (!r) {
            if (g.be->device_lost() && !g.dev_lost.exchange(true)) {
                std::fprintf(stderr, "vectord: device lost, retrying every 2 s\n");
                g.wake();
                while (!g_stop) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(2000));
                    if (g_stop) break;
                    if (auto rr = g.be->open(); rr) {
                        std::fprintf(stderr, "vectord: device back\n");
                        g.dev_lost = false;
                        g.wake();
                        break;
                    }
                }
            } else {
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
            continue;
        }
        if (r->empty()) continue;
        for (auto& f : *r) fanout_rx(f);
        g.wake();
    }
}

void tx_thread() {
    std::unique_lock lk(g.tx_mtx);
    while (!g_stop) {
        auto now = std::chrono::steady_clock::now();
        auto deadline = now + std::chrono::milliseconds(50);
        for (auto& [h, c] : g.cyclic)
            if (c.next < deadline) deadline = c.next;

        g.tx_cv.wait_until(lk, deadline, [&] { return g_stop.load() || !g.txq.empty(); });
        if (g_stop) break;

        // 1) queued TX_FRAME requests (tx_mtx held across the send: serialises USB TX
        //    and keeps Client* alive — client removal purges the queue under tx_mtx)
        while (!g.txq.empty()) {
            TxRequest req = g.txq.front();
            g.txq.erase(g.txq.begin());
            do_tx(req.client, req.seq, req.frame, req.frame.source);
        }

        // 2) due cyclic frames (absolute deadlines via CLOCK_MONOTONIC, no drift)
        now = std::chrono::steady_clock::now();
        for (auto it = g.cyclic.begin(); it != g.cyclic.end();) {
            Cyclic& c = it->second;
            if (c.next <= now) {
                do_tx(nullptr, 0, c.frame, c.ch);
                c.next += std::chrono::microseconds(c.period_us);
                if (c.count_left && --c.count_left == 0) {
                    it = g.cyclic.erase(it);
                    continue;
                }
            }
            ++it;
        }
    }
}

// ------------------------------------------------------------------ protocol handling
void handle_hello(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 2) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::HELLO);
        return;
    }
    uint16_t ver = vprot::get_u16(p);
    if (ver != vprot::k_proto_ver) {
        send_result(c, vprot::ERR_BAD_PROTO, vprot::HELLO);
        return;
    }
    // CAPS: proto_ver u16, nch u16, then per channel: id u16, kind u8, state u8,
    // name_len u8, name bytes
    auto chans = g.be->channels();
    std::vector<uint8_t> payload(4);
    vprot::put_u16(payload.data(), vprot::k_proto_ver);
    vprot::put_u16(payload.data() + 2, static_cast<uint16_t>(chans.size()));
    for (auto& ci : chans) {
        size_t base = payload.size();
        payload.resize(base + 5 + ci.name.size());  // id(2) kind(1) state(1) nlen(1) name(n)
        vprot::put_u16(payload.data() + base, ci.id);
        payload[base + 2] = ci.kind;
        payload[base + 3] = ci.state;
        payload[base + 4] = static_cast<uint8_t>(ci.name.size());
        std::memcpy(payload.data() + base + 5, ci.name.data(), ci.name.size());
    }
    c->hello = true;
    send_msg(c, vprot::CAPS, payload.data(), payload.size());
}

void handle_ch_open(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 11) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CH_OPEN);
        return;
    }
    uint16_t ch = vprot::get_u16(p);
    uint32_t bitrate = vprot::get_u32(p + 2);
    uint32_t data_bitrate = vprot::get_u32(p + 6);
    uint8_t flags = p[10];
    (void)data_bitrate;  // CAN FD data-phase bitrate not configurable via jcan yet
    if (ch >= k_nch) {
        send_result(c, vprot::ERR_BAD_CHANNEL, vprot::CH_OPEN);
        return;
    }
    if (g.dev_lost) {
        send_result(c, vprot::ERR_DEVICE_LOST, vprot::CH_OPEN);
        return;
    }
    if (g.ch[ch].open) {  // CH_OPEN is idempotent
        send_result(c, vprot::OK, vprot::CH_OPEN);
        return;
    }
    auto r = g.be->open_channel(ch, bitrate, data_bitrate, (flags & vprot::CO_LISTEN_ONLY) != 0);
    if (!r) {
        std::fprintf(stderr, "vectord: CH_OPEN ch%u failed: %s\n", ch, jcan::to_string(r.error()));
        send_result(c, vprot::ERR_INTERNAL, vprot::CH_OPEN);
        return;
    }
    g.ch[ch].open = true;
    g.ch[ch].bitrate = bitrate;
    g.ch[ch].listen_only = (flags & vprot::CO_LISTEN_ONLY) != 0;
    std::fprintf(stderr, "vectord: ch%u open (%u bit/s%s)\n", ch, bitrate,
                 g.ch[ch].listen_only ? ", listen-only" : "");
    send_result(c, vprot::OK, vprot::CH_OPEN);
}

void handle_ch_close(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 2) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CH_CLOSE);
        return;
    }
    uint16_t ch = vprot::get_u16(p);
    if (ch >= k_nch || !g.ch[ch].open) {
        send_result(c, vprot::ERR_NOT_FOUND, vprot::CH_CLOSE);
        return;
    }
    (void)g.be->close_channel(ch);
    g.ch[ch].open = false;
    send_result(c, vprot::OK, vprot::CH_CLOSE);
}

void handle_subscribe(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 8) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::SUBSCRIBE);
        return;
    }
    c->sub_ch_mask = vprot::get_u32(p);
    c->ev_mask = vprot::get_u32(p + 4);
    send_result(c, vprot::OK, vprot::SUBSCRIBE);
}

void handle_tx_frame(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 15) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::TX_FRAME);
        return;
    }
    uint32_t seq = vprot::get_u32(p);
    uint16_t ch = vprot::get_u16(p + 4);
    uint32_t id = vprot::get_u32(p + 6);
    uint32_t flags = vprot::get_u32(p + 10);
    uint8_t len = p[14];
    if (ch >= k_nch) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::TX_FRAME);
        return;
    }
    if (len > 64 || 15u + len > plen) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::TX_FRAME);
        return;
    }
    if (!g.ch[ch].open) {
        uint8_t pp[14];
        vprot::put_u32(pp, seq);
        vprot::put_u16(pp + 4, vprot::ERR_NOT_OPEN);
        vprot::put_u64(pp + 6, 0);
        send_msg(c, vprot::TX_ACK, pp, 14);
        return;
    }
    jcan::can_frame f{};
    f.id = (flags & vprot::F_EXT) ? (id & 0x1FFFFFFFu) : (id & 0x7FFu);
    f.extended = (flags & vprot::F_EXT) != 0;
    f.rtr = (flags & vprot::F_RTR) != 0;
    f.fd = (flags & vprot::F_FD) != 0;
    f.brs = (flags & vprot::F_BRS) != 0;
    f.dlc = jcan::len_to_dlc(len);
    std::memcpy(f.data.data(), p + 15, len);
    f.source = static_cast<uint8_t>(ch);

    {
        std::lock_guard lk(g.tx_mtx);
        g.txq.push_back(TxRequest{c, seq, f});
    }
    g.tx_cv.notify_one();
}

void handle_cyclic_add(Client* c, const uint8_t* p, size_t plen) {
    // handle u32, ch u16, period_us u32, count u32, then frame: id u32, flags u32, len u8, data
    if (plen < 14) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_ADD);
        return;
    }
    uint32_t handle = vprot::get_u32(p);
    uint16_t ch = vprot::get_u16(p + 4);
    uint32_t period_us = vprot::get_u32(p + 6);
    uint32_t count = vprot::get_u32(p + 10);
    if (ch >= k_nch || period_us == 0 || period_us > 60u * 1000u * 1000u) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_ADD);
        return;
    }
    if (plen < 23) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_ADD);
        return;
    }
    uint32_t id = vprot::get_u32(p + 14);
    uint32_t flags = vprot::get_u32(p + 18);
    uint8_t len = p[22];
    if (len > 64 || 23u + len > plen) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_ADD);
        return;
    }
    if (!g.ch[ch].open) {
        send_result(c, vprot::ERR_NOT_OPEN, vprot::CYCLIC_ADD);
        return;
    }
    jcan::can_frame f{};
    f.id = (flags & vprot::F_EXT) ? (id & 0x1FFFFFFFu) : (id & 0x7FFu);
    f.extended = (flags & vprot::F_EXT) != 0;
    f.rtr = (flags & vprot::F_RTR) != 0;
    f.fd = (flags & vprot::F_FD) != 0;
    f.brs = (flags & vprot::F_BRS) != 0;
    f.tx = true;
    f.dlc = jcan::len_to_dlc(len);
    std::memcpy(f.data.data(), p + 23, len);

    {
        std::lock_guard lk(g.cyc_mtx);
        Cyclic& cy = g.cyclic[handle];
        cy.handle = handle;
        cy.ch = ch;
        cy.period_us = period_us;
        cy.count_left = count;
        cy.frame = f;
        cy.owner_fd = c->fd;
        cy.next = std::chrono::steady_clock::now() + std::chrono::microseconds(period_us);
    }
    send_result(c, vprot::OK, vprot::CYCLIC_ADD);
    g.tx_cv.notify_one();
}

void handle_cyclic_update(Client* c, const uint8_t* p, size_t plen) {
    // handle u32, id u32, flags u32, len u8, data
    if (plen < 13) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_UPDATE);
        return;
    }
    uint32_t handle = vprot::get_u32(p);
    uint32_t id = vprot::get_u32(p + 4);
    uint32_t flags = vprot::get_u32(p + 8);
    uint8_t len = p[12];
    if (len > 64 || 13u + len > plen) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_UPDATE);
        return;
    }
    {
        std::lock_guard lk(g.cyc_mtx);
        auto it = g.cyclic.find(handle);
        if (it == g.cyclic.end()) {
            send_result(c, vprot::ERR_NOT_FOUND, vprot::CYCLIC_UPDATE);
            return;
        }
        jcan::can_frame& f = it->second.frame;
        f.id = (flags & vprot::F_EXT) ? (id & 0x1FFFFFFFu) : (id & 0x7FFu);
        f.extended = (flags & vprot::F_EXT) != 0;
        f.rtr = (flags & vprot::F_RTR) != 0;
        f.fd = (flags & vprot::F_FD) != 0;
        f.brs = (flags & vprot::F_BRS) != 0;
        f.dlc = jcan::len_to_dlc(len);
        std::memcpy(f.data.data(), p + 13, len);
    }
    send_result(c, vprot::OK, vprot::CYCLIC_UPDATE);
}

void handle_cyclic_del(Client* c, const uint8_t* p, size_t plen) {
    if (plen < 4) {
        send_result(c, vprot::ERR_BAD_PARAMS, vprot::CYCLIC_DEL);
        return;
    }
    uint32_t handle = vprot::get_u32(p);
    bool found;
    {
        std::lock_guard lk(g.cyc_mtx);
        found = g.cyclic.erase(handle) > 0;
    }
    send_result(c, found ? vprot::OK : vprot::ERR_NOT_FOUND, vprot::CYCLIC_DEL);
}

void dispatch(Client* c, uint16_t type, const uint8_t* p, size_t plen) {
    if (!c->hello && type != vprot::HELLO) {
        send_result(c, vprot::ERR_BAD_PROTO, type);
        return;
    }
    switch (type) {
        case vprot::HELLO:
            handle_hello(c, p, plen);
            break;
        case vprot::CH_OPEN:
            handle_ch_open(c, p, plen);
            break;
        case vprot::CH_CLOSE:
            handle_ch_close(c, p, plen);
            break;
        case vprot::SUBSCRIBE:
            handle_subscribe(c, p, plen);
            break;
        case vprot::TX_FRAME:
            handle_tx_frame(c, p, plen);
            break;
        case vprot::CYCLIC_ADD:
            handle_cyclic_add(c, p, plen);
            break;
        case vprot::CYCLIC_UPDATE:
            handle_cyclic_update(c, p, plen);
            break;
        case vprot::CYCLIC_DEL:
            handle_cyclic_del(c, p, plen);
            break;
        default:
            send_result(c, vprot::ERR_BAD_PROTO, type);
            break;
    }
}

// Drain one client's receive buffer into complete messages.
// Returns false when the client must be disconnected (protocol violation).
bool pump_client(Client* c) {
    for (;;) {
        size_t n = c->rbuf.size();
        if (n < 6) return true;
        uint32_t len = vprot::get_u32(c->rbuf.data());
        if (len < 2 || len > vprot::k_max_msg) {
            std::fprintf(stderr, "vectord: bad message length %u from client fd%d\n", len, c->fd);
            return false;
        }
        if (n < 6 + (len - 2)) return true;  // wait for the rest (6 = u32 len + u16 type)
        uint16_t type = vprot::get_u16(c->rbuf.data() + 4);
        dispatch(c, type, c->rbuf.data() + 6, len - 2);
        c->rbuf.erase(c->rbuf.begin(),
                      c->rbuf.begin() + static_cast<ptrdiff_t>(6 + (len - 2)));
    }
}

// Flush pending output of one client to its socket (non-blocking).
// Returns false on a fatal socket error.
bool flush_client(Client* c) {
    for (;;) {
        if (c->woff >= c->wbuf.size()) {
            c->wbuf.clear();
            c->woff = 0;
            return true;
        }
        ssize_t n = ::send(c->fd, c->wbuf.data() + c->woff, c->wbuf.size() - c->woff, MSG_NOSIGNAL);
        if (n > 0) {
            c->woff += static_cast<size_t>(n);
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return true;  // try later
        return false;
    }
}

// ------------------------------------------------------------------ main
void usage(const char* prog) {
    std::fprintf(stderr,
                 "usage: %s [--mock] [--listen ADDR] [--port N] [--vcan-prefix P] [--no-vcan]\n",
                 prog);
}

}  // namespace

int main(int argc, char** argv) {
    bool mock = false;
    std::string listen_addr = "0.0.0.0";
    uint16_t port = 29540;
    std::string vcan_prefix = "vcan";
    bool no_vcan = false;

    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        auto next = [&]() -> std::string {
            if (i + 1 >= argc) {
                std::fprintf(stderr, "vectord: missing value for %s\n", a.c_str());
                std::exit(2);
            }
            return argv[++i];
        };
        if (a == "--mock") mock = true;
        else if (a == "--listen") listen_addr = next();
        else if (a == "--port") port = static_cast<uint16_t>(std::stoi(next()));
        else if (a == "--vcan-prefix") vcan_prefix = next();
        else if (a == "--no-vcan") no_vcan = true;
        else if (a == "--help" || a == "-h") {
            usage(argv[0]);
            return 0;
        } else {
            std::fprintf(stderr, "vectord: unknown option %s\n", a.c_str());
            usage(argv[0]);
            return 2;
        }
    }

    std::signal(SIGINT, on_signal);
    std::signal(SIGTERM, on_signal);
    std::signal(SIGPIPE, SIG_IGN);

    if (pipe(g.wake_pipe) != 0) {
        std::perror("vectord: pipe");
        return 1;
    }
    fcntl(g.wake_pipe[0], F_SETFL, O_NONBLOCK);
    fcntl(g.wake_pipe[1], F_SETFL, O_NONBLOCK);

    if (mock) {
        g.be = std::make_unique<vectord::mock_backend>();
    } else {
#ifdef JCAN_HAS_VECTOR
        g.be = std::make_unique<vectord::vector_backend>();
        // bus error/statistic events -> BUS_EVENT (tec/rec stay 0 until the counter
        // event payload layout is RE-verified on real hardware)
        auto* vb = static_cast<vectord::vector_backend*>(g.be.get());
        vb->on_bus_event = [](uint16_t tag, uint8_t ch) {
            if (ch >= k_nch) return;
            uint16_t err = 0;
            if (tag == 0x0402) err |= vprot::BE_RX_ERROR;       // FW_CANFD_RX_ERROR
            else if (tag == 0x0406) err |= vprot::BE_TX_ERROR;  // FW_CANFD_TX_ERROR
            else err |= vprot::BE_COUNTER_EVENT;                // statistic / err-counter
            uint8_t p[7];
            vprot::put_u16(p, ch);
            p[2] = vprot::BUS_ACTIVE;
            p[3] = 0;  // tec
            p[4] = 0;  // rec
            vprot::put_u16(p + 5, err);
            broadcast(vprot::BUS_EVENT, p, sizeof(p), vprot::EV_BUS);
        };
#else
        std::fprintf(stderr, "vectord: built without Vector support (JCAN_ENABLE_VECTOR=OFF)\n");
        return 1;
#endif
    }

    if (auto r = g.be->open(); !r) {
        std::fprintf(stderr, "vectord: cannot open %s: %s\n", g.be->device_name().c_str(),
                     jcan::to_string(r.error()));
        return 1;
    }
    std::fprintf(stderr, "vectord: backend %s ready\n", g.be->device_name().c_str());

    // SocketCAN mirror
    if (!no_vcan) {
        bool ok = true;
        for (int ch = 0; ch < k_nch && ok; ++ch) {
            g.vcan_socks[ch] = open_vcan(vcan_prefix + std::to_string(ch));
            if (g.vcan_socks[ch] < 0) ok = false;
        }
        if (ok) {
            std::fprintf(stderr, "vectord: vcan mirror %s0..%s%d\n", vcan_prefix.c_str(),
                         vcan_prefix.c_str(), k_nch - 1);
        } else {
            std::fprintf(stderr,
                         "vectord: WARNING vcan mirror disabled (create interfaces first: "
                         "ip link add %s0 type vcan && ip link set up %s0, ...)\n",
                         vcan_prefix.c_str(), vcan_prefix.c_str());
            for (int ch = 0; ch < k_nch; ++ch) {
                if (g.vcan_socks[ch] >= 0) {
                    close(g.vcan_socks[ch]);
                    g.vcan_socks[ch] = -1;
                }
            }
        }
    }

    // listen socket
    int ls = socket(AF_INET, SOCK_STREAM, 0);
    if (ls < 0) {
        std::perror("vectord: socket");
        return 1;
    }
    int one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    sockaddr_in sa{};
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    if (inet_pton(AF_INET, listen_addr.c_str(), &sa.sin_addr) != 1) {
        std::fprintf(stderr, "vectord: bad --listen address %s\n", listen_addr.c_str());
        return 1;
    }
    if (bind(ls, reinterpret_cast<sockaddr*>(&sa), sizeof(sa)) < 0) {
        std::perror("vectord: bind");
        return 1;
    }
    if (listen(ls, 16) < 0) {
        std::perror("vectord: listen");
        return 1;
    }
    fcntl(ls, F_SETFL, O_NONBLOCK);
    std::fprintf(stderr, "vectord: listening on %s:%u (proto v%d)\n", listen_addr.c_str(), port,
                 vprot::k_proto_ver);

    std::thread rt(rx_thread);
    std::thread tt(tx_thread);

    auto last_stats = std::chrono::steady_clock::now();

    while (!g_stop) {
        // build poll set: [0]=listen, [1]=wake pipe, [2..]=clients (in g.clients order)
        std::vector<pollfd> pfds;
        pfds.push_back({ls, POLLIN, 0});
        pfds.push_back({g.wake_pipe[0], POLLIN, 0});
        {
            std::lock_guard lk(g.clients_mtx);
            for (Client* c : g.clients) pfds.push_back({c->fd, POLLIN | POLLOUT, 0});
        }
        poll(pfds.data(), pfds.size(), 100);

        // drain wake pipe
        if (pfds[1].revents & POLLIN) {
            char buf[256];
            while (::read(g.wake_pipe[0], buf, sizeof(buf)) > 0) {
            }
        }

        // device lost/back notifications
        if (g.dev_lost && !g.lost_notified) {
            broadcast(vprot::DEVICE_LOST, nullptr, 0, vprot::EV_DEV);
            g.lost_notified = true;
        } else if (!g.dev_lost && g.lost_notified) {
            broadcast(vprot::DEVICE_BACK, nullptr, 0, vprot::EV_DEV);
            g.lost_notified = false;
            // channels lost their activation on reconnect; clients must CH_OPEN again
            for (int ch = 0; ch < k_nch; ++ch) g.ch[ch].open = false;
        }

        // accept
        if (pfds[0].revents & POLLIN) {
            for (;;) {
                int fd = accept(ls, nullptr, nullptr);
                if (fd < 0) break;
                int fl = fcntl(fd, F_GETFL, 0);
                fcntl(fd, F_SETFL, fl | O_NONBLOCK);
                auto* c = new Client();
                c->fd = fd;
                {
                    std::lock_guard lk(g.clients_mtx);
                    g.clients.push_back(c);
                }
                std::fprintf(stderr, "vectord: client connected (fd %d)\n", fd);
            }
        }

        // per-client IO (pfds[2+i] corresponds to g.clients[i]; accept only appends)
        std::vector<Client*> remove;
        {
            std::lock_guard lk(g.clients_mtx);
            for (size_t i = 2; i < pfds.size(); ++i) {
                Client* c = g.clients[i - 2];
                if (pfds[i].revents & (POLLERR | POLLNVAL)) {
                    remove.push_back(c);
                    continue;
                }
                bool alive = true;
                if (pfds[i].revents & POLLIN) {
                    uint8_t buf[8192];
                    for (;;) {
                        ssize_t n = ::recv(c->fd, buf, sizeof(buf), 0);
                        if (n > 0) {
                            c->rbuf.insert(c->rbuf.end(), buf, buf + n);
                            if (c->rbuf.size() > vprot::k_max_msg + 64) {
                                std::fprintf(stderr, "vectord: client fd%d rx overflow\n", c->fd);
                                alive = false;
                                break;
                            }
                            if (!pump_client(c)) {
                                alive = false;
                                break;
                            }
                        } else if (n == 0) {
                            alive = false;  // peer closed
                            break;
                        } else {
                            if (errno != EAGAIN && errno != EWOULDBLOCK) alive = false;
                            break;
                        }
                    }
                }
                if (alive && (pfds[i].revents & POLLOUT)) alive = flush_client(c);
                if (pfds[i].revents & POLLHUP) alive = false;
                if (!alive) remove.push_back(c);
            }
        }
        for (Client* c : remove) {
            int fd = c->fd;
            {  // purge pending TX requests for this client BEFORE deleting it
                std::lock_guard lk(g.tx_mtx);
                g.txq.erase(std::remove_if(g.txq.begin(), g.txq.end(),
                                           [c](const TxRequest& r) { return r.client == c; }),
                            g.txq.end());
            }
            {
                std::lock_guard lk(g.clients_mtx);
                g.clients.erase(std::remove(g.clients.begin(), g.clients.end(), c),
                                g.clients.end());
            }
            {
                std::lock_guard lk(g.cyc_mtx);
                for (auto it = g.cyclic.begin(); it != g.cyclic.end();)
                    it = (it->second.owner_fd == fd) ? g.cyclic.erase(it) : std::next(it);
            }
            close(fd);
            delete c;
            std::fprintf(stderr, "vectord: client disconnected (fd %d)\n", fd);
        }

        // STATS every second (open channels only)
        auto nowm = std::chrono::steady_clock::now();
        if (nowm - last_stats >= std::chrono::milliseconds(k_stats_interval_ms)) {
            last_stats = nowm;
            double secs = k_stats_interval_ms / 1000.0;
            for (int ch = 0; ch < k_nch; ++ch) {
                uint32_t permille = 0;
                uint64_t rx = 0, tx = 0, drops = 0;
                {
                    std::lock_guard lk(g.stats_mtx);
                    ChanStats& st = g.ch[ch];
                    if (!st.open || st.bitrate == 0) continue;
                    permille = static_cast<uint32_t>(
                        std::min<uint64_t>(1000, (st.bits_window * 1000) /
                                                     static_cast<uint64_t>(st.bitrate * secs)));
                    st.bits_window = 0;
                    rx = st.frames_rx;
                    tx = st.frames_tx;
                    drops = st.drops;
                }
                uint8_t p[30];
                vprot::put_u16(p, static_cast<uint16_t>(ch));
                vprot::put_u64(p + 2, rx);
                vprot::put_u64(p + 10, tx);
                vprot::put_u64(p + 18, drops);
                vprot::put_u32(p + 26, permille);
                broadcast(vprot::STATS, p, sizeof(p), vprot::EV_STATS);
            }
        }
    }

    rt.join();
    tt.join();
    for (int ch = 0; ch < k_nch; ++ch)
        if (g.vcan_socks[ch] >= 0) close(g.vcan_socks[ch]);
    g.be->close();
    close(ls);
    std::fprintf(stderr, "vectord: stopped\n");
    return 0;
}