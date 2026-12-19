#pragma once
// vectord backend abstraction: one interface, two implementations.
//   vector_backend  — real Vector VN1640A via jcan::vector_xl (libusb)
//   mock_backend    — jcan::mock_echo_adapter, TX frames are echoed back as RX
// Selected with --mock. See docs/vectord-protocol.md and the phase-2 report.
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "hardware_mock.hpp"
#include "types.hpp"

#ifdef JCAN_HAS_VECTOR
#include "discovery.hpp"
#include "hardware_vector.hpp"
#endif

namespace vectord {

struct channel_info {
    uint16_t id{};
    std::string name;
    uint8_t kind{};    // vprot::chan_kind
    uint8_t state{};   // vprot::chan_state
};

class channel_backend {
  public:
    virtual ~channel_backend() = default;
    virtual std::string device_name() const = 0;
    virtual std::vector<channel_info> channels() const = 0;
    [[nodiscard]] virtual jcan::result<> open() = 0;
    virtual void close() = 0;
    [[nodiscard]] virtual jcan::result<> open_channel(uint16_t ch, uint32_t bitrate,
                                                      uint32_t data_bitrate, bool listen_only) = 0;
    [[nodiscard]] virtual jcan::result<> close_channel(uint16_t ch) = 0;
    // frame.source must carry the channel index on receive.
    [[nodiscard]] virtual jcan::result<> send(uint16_t ch, const jcan::can_frame& frame) = 0;
    [[nodiscard]] virtual jcan::result<std::vector<jcan::can_frame>> recv_batch(unsigned timeout_ms) = 0;
    // True when the last recv_batch failed because the USB device is gone.
    virtual bool device_lost() const { return false; }
};

// ---------------------------------------------------------------- mock backend
class mock_backend final : public channel_backend {
  public:
    std::string device_name() const override { return "vectord-mock (echo)"; }

    std::vector<channel_info> channels() const override {
        std::vector<channel_info> v;
        for (int i = 0; i < 4; ++i)
            v.push_back({static_cast<uint16_t>(i), "MOCK" + std::to_string(i + 1),
                         /*kind=*/0 /*CAN*/,
                         static_cast<uint8_t>(open_[i] ? 1 : 0) /*ACTIVE/INACTIVE*/});
        return v;
    }

    jcan::result<> open() override {
        if (auto r = mock_.open("mock", jcan::slcan_bitrate::s6); !r) return r;
        device_open_ = true;
        return {};
    }
    void close() override {
        (void)mock_.close();
        device_open_ = false;
    }

    jcan::result<> open_channel(uint16_t ch, uint32_t /*bitrate*/, uint32_t /*data_bitrate*/,
                                bool /*listen_only*/) override {
        if (!device_open_ || ch >= 4) return std::unexpected(jcan::error_code::not_open);
        open_[ch] = true;
        return {};
    }
    jcan::result<> close_channel(uint16_t ch) override {
        if (!device_open_ || ch >= 4) return std::unexpected(jcan::error_code::not_open);
        open_[ch] = false;
        return {};
    }

    jcan::result<> send(uint16_t ch, const jcan::can_frame& frame) override {
        if (ch >= 4 || !device_open_) return std::unexpected(jcan::error_code::not_open);
        jcan::can_frame f = frame;
        f.source = static_cast<uint8_t>(ch);  // mock echoes source -> RX routing
        return mock_.send(f);
    }

    jcan::result<std::vector<jcan::can_frame>> recv_batch(unsigned timeout_ms) override {
        return mock_.recv_many(timeout_ms);
    }

  private:
    jcan::mock_echo_adapter mock_;
    bool device_open_{false};
    bool open_[4]{};  // per-channel open state (for CAPS)
};

// ---------------------------------------------------------------- vector backend
#ifdef JCAN_HAS_VECTOR
class vector_backend final : public channel_backend {
  public:
    std::string device_name() const override { return "Vector VN1640A"; }

    std::vector<channel_info> channels() const override {
        std::vector<channel_info> v;
        for (int i = 0; i < 4; ++i)
            v.push_back({static_cast<uint16_t>(i), "CH" + std::to_string(i + 1),
                         /*kind=*/1 /*CANFD*/,
                         static_cast<uint8_t>((opened_ && ch_active_[i]) ? 1 : 0)});
        return v;
    }

    jcan::result<> open() override {
        std::string port;
        for (auto& d : jcan::discover_adapters())
            if (d.kind == jcan::adapter_kind::vector_xl && d.port.ends_with(":0")) {
                port = d.port;
                break;
            }
        if (port.empty()) return std::unexpected(jcan::error_code::port_not_found);

        hw_.on_event = [this](uint16_t tag, uint8_t ch) {
            if (on_bus_event) on_bus_event(tag, ch);
        };
        if (auto r = hw_.open(port, jcan::slcan_bitrate::s6); !r) return r;
        opened_ = true;
        ch_active_[0] = true;  // open() activates channel 0
        lost_ = false;
        return {};
    }

    void close() override {
        (void)hw_.close();
        opened_ = false;
    }

    jcan::result<> open_channel(uint16_t ch, uint32_t bitrate, uint32_t /*data_bitrate*/,
                                bool listen_only) override {
        if (!opened_) return std::unexpected(jcan::error_code::not_open);
        if (ch >= 4) return std::unexpected(jcan::error_code::unknown);
        if (ch == 0) return {};  // channel 0 is activated by open(); idempotent
        if (ch_active_[ch]) return std::unexpected(jcan::error_code::already_open);
        // NOTE: data_bitrate (CAN FD data phase) is not configurable through the jcan
        // backend yet — see phase-2 report. Accepted, ignored.
        if (auto r = hw_.activate_extra_channel(static_cast<uint8_t>(ch), bitrate, listen_only); !r)
            return r;
        ch_active_[ch] = true;
        return {};
    }

    jcan::result<> close_channel(uint16_t ch) override {
        if (!opened_) return std::unexpected(jcan::error_code::not_open);
        if (ch == 0 || ch >= 4) return std::unexpected(jcan::error_code::unknown);
        if (auto r = hw_.deactivate_extra_channel(static_cast<uint8_t>(ch)); !r) return r;
        ch_active_[ch] = false;
        return {};
    }

    jcan::result<> send(uint16_t ch, const jcan::can_frame& frame) override {
        if (!opened_) return std::unexpected(jcan::error_code::not_open);
        if (ch >= 4) return std::unexpected(jcan::error_code::unknown);
        auto r = hw_.send_on(static_cast<uint8_t>(ch), frame);
        if (!r) lost_ = true;
        return r;
    }

    jcan::result<std::vector<jcan::can_frame>> recv_batch(unsigned timeout_ms) override {
        if (!opened_) return std::unexpected(jcan::error_code::not_open);
        auto r = hw_.recv_many(timeout_ms);
        if (!r) {
            // A read error on an open device usually means the VN1640A was unplugged.
            lost_ = true;
            return r;
        }
        return r;
    }

    bool device_lost() const override { return lost_; }

    // Set by vectord before open(); called from the USB RX path.
    std::function<void(uint16_t /*tag*/, uint8_t /*ch*/)> on_bus_event;

  private:
    jcan::vector_xl hw_;
    bool opened_{false};
    bool ch_active_[4]{};
    bool lost_{false};
};
#endif  // JCAN_HAS_VECTOR

}  // namespace vectord