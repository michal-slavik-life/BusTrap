#pragma once
// vectord binary protocol — message types and small codec helpers.
// Wire format: every message is  u32 length | u16 type | payload
// where length = 2 + len(payload)  (length of type+payload). All integers little-endian.
// Full byte-level spec: docs/vectord-protocol.md
#include <cstdint>

namespace vprot {

constexpr uint16_t k_proto_ver = 1;
constexpr uint32_t k_max_msg = 1u << 20;  // 1 MiB sanity cap on u32 length

// Message types
enum msg_type : uint16_t {
    HELLO = 0x0001,        // c->s  u16 proto_ver
    CAPS = 0x0002,         // s->c  proto_ver + channel list
    CH_OPEN = 0x0003,      // c->s  ch, bitrate, data_bitrate, flags
    RESULT = 0x0004,       // s->c  code, ref_type
    CH_CLOSE = 0x0005,     // c->s  ch
    SUBSCRIBE = 0x0006,    // c->s  channel mask, event mask

    RX_FRAME = 0x0081,     // s->c  ch, hw_ts_us, host_ts_ns, id, flags, len, data
    TX_FRAME = 0x0082,     // c->s  seq, ch, id, flags, len, data
    TX_ACK = 0x0083,       // s->c  seq, code, hw_ts_us

    CYCLIC_ADD = 0x0091,    // c->s handle, ch, period_us, count, frame
    CYCLIC_UPDATE = 0x0092, // c->s handle, id, flags, len, data
    CYCLIC_DEL = 0x0093,    // c->s handle

    BUS_EVENT = 0x00A1,    // s->c  ch, state, tec, rec, err_flags
    STATS = 0x00A2,        // s->c  ch, frames_rx, frames_tx, drops, busload_permille
    DEVICE_LOST = 0x00A3,  // s->c  (no payload)
    DEVICE_BACK = 0x00A4,  // s->c  (no payload)
};

// RESULT / TX_ACK codes
enum code : uint16_t {
    OK = 0,
    ERR_BAD_PROTO = 1,
    ERR_BAD_CHANNEL = 2,
    ERR_BAD_PARAMS = 3,
    ERR_NOT_OPEN = 4,
    ERR_ALREADY_OPEN = 5,
    ERR_DEVICE_LOST = 6,
    ERR_INTERNAL = 7,
    ERR_NOT_FOUND = 8,
};

// RX_FRAME / TX_FRAME flags (u32 bitmask)
enum frame_flags : uint32_t {
    F_EXT = 1u << 0,
    F_RTR = 1u << 1,
    F_FD = 1u << 2,
    F_BRS = 1u << 3,
    F_ESI = 1u << 4,
    F_TX_ECHO = 1u << 5,
    F_ERR = 1u << 6,
};

// CH_OPEN flags (u8 bitmask)
enum ch_open_flags : uint8_t {
    CO_LISTEN_ONLY = 1u << 0,
    CO_FD = 1u << 1,
};

// Channel kind (CAPS)
enum chan_kind : uint8_t { KIND_CAN = 0, KIND_CANFD = 1, KIND_FLEXRAY = 2, KIND_ETH = 3 };

// Channel state (CAPS)
enum chan_state : uint8_t { ST_INACTIVE = 0, ST_ACTIVE = 1, ST_ERROR = 2 };

// BUS_EVENT state
enum bus_state : uint8_t { BUS_ACTIVE = 0, BUS_PASSIVE = 1, BUS_OFF = 2 };

// BUS_EVENT err_flags bits
enum bus_err : uint16_t {
    BE_RX_ERROR = 1u << 0,
    BE_TX_ERROR = 1u << 1,
    BE_COUNTER_EVENT = 1u << 2,  // FW_CANFD_ERR_COUNTER / FW_CANFD_BUS_STATISTIC seen (payload not parsed yet)
};

// SUBSCRIBE event mask bits
enum sub_events : uint32_t {
    EV_RX = 1u << 0,
    EV_BUS = 1u << 1,
    EV_STATS = 1u << 2,
    EV_DEV = 1u << 3,
};

// ---- little-endian read/write helpers over a byte buffer ----
inline void put_u16(uint8_t* p, uint16_t v) {
    p[0] = static_cast<uint8_t>(v);
    p[1] = static_cast<uint8_t>(v >> 8);
}
inline void put_u32(uint8_t* p, uint32_t v) {
    p[0] = static_cast<uint8_t>(v);
    p[1] = static_cast<uint8_t>(v >> 8);
    p[2] = static_cast<uint8_t>(v >> 16);
    p[3] = static_cast<uint8_t>(v >> 24);
}
inline void put_u64(uint8_t* p, uint64_t v) {
    put_u32(p, static_cast<uint32_t>(v));
    put_u32(p + 4, static_cast<uint32_t>(v >> 32));
}
inline uint16_t get_u16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | static_cast<uint16_t>(p[1] << 8);
}
inline uint32_t get_u32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}
inline uint64_t get_u64(const uint8_t* p) {
    return static_cast<uint64_t>(get_u32(p)) | (static_cast<uint64_t>(get_u32(p + 4)) << 32);
}

}  // namespace vprot