#pragma once

#include <libusb.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <format>
#include <functional>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "firmware_blobs.hpp"
#include "types.hpp"

namespace jcan
{

    namespace vector
    {

        inline constexpr uint16_t k_vid = 0x1248;
        inline constexpr uint16_t k_pid_vn1640a = 0x1073;
        inline constexpr uint16_t k_pid_vn1630a = 0x1072;
        inline constexpr uint16_t k_pid_vn1610 = 0x1074;
        inline constexpr uint16_t k_pid_vn1640a_r0 = 0x1071; // VN1640A first revision (per Vector INF)
        inline constexpr uint16_t k_pid_vn7610 = 0x1300;     // VN7610 (CAN on hw channel 1; needs RX filter 0x30009)
        inline constexpr uint16_t k_pid_vn5620 = 0x1212;     // VN5620 (CAN on hw channels 4,5; FW in flash - never download; resp EP 0x81)

        inline constexpr uint16_t k_known_pids[] = {
            k_pid_vn1640a,
            k_pid_vn1630a,
            k_pid_vn1610,
            k_pid_vn1640a_r0,
            k_pid_vn7610,
            k_pid_vn5620,
        };

        inline constexpr uint8_t k_ep_cmd_out = 0x01;
        inline constexpr uint8_t k_ep_cmd_resp_in = 0x82;
        inline constexpr uint8_t k_ep_tx_data_out = 0x03;
        inline constexpr uint8_t k_ep_tx_flow_ctrl_in = 0x84;
        inline constexpr uint8_t k_ep_rx_data_in = 0x85;

        inline constexpr unsigned k_cmd_timeout_ms = 2000;
        inline constexpr unsigned k_rx_timeout_ms = 50;
        inline constexpr unsigned k_tx_timeout_ms = 500;

        inline constexpr uint32_t CMD_GET_BOOTCODE_INFO = 0x10041;
        inline constexpr uint32_t CMD_GET_FIRMWARE_INFO = 0x20002;
        inline constexpr uint32_t CMD_START_FIRMWARE_OP = 0x2002B;
        inline constexpr uint32_t CMD_DRIVER_INITIALIZED = 0x2002C;
        inline constexpr uint32_t CMD_ENABLE_DEBUG_EVENT = 0x20107;

        inline constexpr uint32_t CMD_DOWNLOAD_FW_CHUNK = 0x10040;
        inline constexpr uint32_t CMD_DOWNLOAD_FPGA_CHUNK = 0x20001;

        inline constexpr uint32_t FW_CHUNK_MAX_DATA = 972;

        inline constexpr uint32_t CMD_SET_RX_EVT_TRANSFER_MODE = 0x20007;

        inline constexpr uint32_t CMD_ACTIVATE_CHANNEL = 0x30001;
        inline constexpr uint32_t CMD_DEACTIVATE_CHANNEL = 0x30002;
        inline constexpr uint32_t CMD_SET_OUTPUT_MODE = 0x30003;
        inline constexpr uint32_t CMD_SET_CHIP_PARAM_FD_XL = 0x30010;
        inline constexpr uint32_t CMD_READ_CORE_FREQUENCY = 0x30013;
        inline constexpr uint32_t CMD_READ_CANXL_CAPS = 0x30015;
        inline constexpr uint32_t CMD_READ_DEFAULT_CONFIG = 0x30016;

        inline constexpr uint32_t CMD_SET_TRANSCEIVER_MODE = 0x1E0001;
        inline constexpr uint32_t CMD_GET_TRANSCEIVER_INFO = 0x2002E;

        inline constexpr uint32_t OUTPUT_MODE_NORMAL = 1;
        inline constexpr uint32_t OUTPUT_MODE_SILENT = 2;
        inline constexpr uint32_t OUTPUT_MODE_RESTRICTED = 4;

        inline constexpr uint32_t TRANSCEIVER_MODE_NORMAL = 0x09;

        inline constexpr uint16_t FW_CANFD_RX_OK = 0x0400;
        inline constexpr uint16_t FW_CANFD_RX_NAK = 0x0401;
        inline constexpr uint16_t FW_CANFD_RX_ERROR = 0x0402;
        inline constexpr uint16_t FW_CANFD_TX_RECEIPT = 0x0403;
        inline constexpr uint16_t FW_CANFD_TX_OK = 0x0404;
        inline constexpr uint16_t FW_CANFD_TX_NAK = 0x0405;
        inline constexpr uint16_t FW_CANFD_TX_ERROR = 0x0406;
        inline constexpr uint16_t FW_CANFD_BUS_STATISTIC = 0x0407;
        inline constexpr uint16_t FW_CANFD_ERR_COUNTER = 0x0408;
        inline constexpr uint16_t FW_CANFD_TX_OK_ERRFR = 0x040A;
        inline constexpr uint16_t FW_CANFD_TX_REMOVED = 0x040B;

        inline constexpr uint16_t FW_CANXL_RX_OK = 0x0A00;

        inline constexpr uint16_t XL_TIMER_EVENT = 0x0008;
        inline constexpr uint16_t XL_SYNC_PULSE = 0x000B;

    } // namespace vector

    struct can_bit_timing
    {
        uint32_t bitrate_bps;
        uint32_t tseg1;
        uint32_t tseg2;
        uint32_t sjw;
    };

    inline can_bit_timing compute_can_timing(uint32_t clock_hz, uint32_t bitrate_bps)
    {
        for (uint32_t tq = 80; tq >= 8; --tq)
        {
            uint32_t product = bitrate_bps * tq;
            if (product == 0 || clock_hz % product != 0)
                continue;
            uint32_t brp = clock_hz / product;
            if (brp < 1 || brp > 1024)
                continue;

            uint32_t tseg1 = (tq * 80 / 100) - 1;
            uint32_t tseg2 = tq - 1 - tseg1;
            if (tseg1 < 1 || tseg2 < 1)
                continue;

            uint32_t sjw = std::min(tseg2, 16u);
            return {bitrate_bps, tseg1, tseg2, sjw};
        }

        return {bitrate_bps, 63, 16, 16};
    }

    struct vector_xl
    {
        libusb_context* ctx_{nullptr};
        libusb_device_handle* dev_{nullptr};
        bool open_{false};
        uint8_t channel_{0};
        uint16_t usb_pid_{0};
        uint32_t core_clock_hz_{0};

        std::vector<uint8_t> rx_partial_;
        uint16_t rx_partial_expected_{0};

        // Optional hook: called for bus-error / bus-statistic / error-counter events
        // (tags FW_CANFD_RX_ERROR, FW_CANFD_TX_ERROR, FW_CANFD_BUS_STATISTIC,
        // FW_CANFD_ERR_COUNTER) with the event tag and channel. Used by vectord for
        // BUS_EVENT. Payload layout of statistic/counter events is not RE-verified yet.
        std::function<void(uint16_t tag, uint8_t ch)> on_event;
        // SYNC cable pulse: 64-bit device time stamp (ns, unwrapped) and source byte (+0x0C)
        std::function<void(uint64_t ts, uint8_t src)> on_sync_pulse;
        // Optional hook: raw FlexRay events (tags 0x0080..0x008F and 0x0100, VN7610 FlexRay channel).
        std::function<void(const uint8_t* ev, uint16_t size)> on_fr_event;
        std::function<void(const uint8_t* ev, uint16_t size)> on_trx_info;   // TRX_INFO (tag 0x0006): piggy / transceiver type per channel

        bool is_vn5620() const { return usb_pid_ == vector::k_pid_vn5620; }
        uint8_t resp_ep() const { return is_vn5620() ? 0x81 : vector::k_ep_cmd_resp_in; }

        static bool debug()
        {
            return std::getenv("JCAN_DEBUG") != nullptr;
        }

        [[nodiscard]] result<> open(const std::string& port, slcan_bitrate bitrate = slcan_bitrate::s6, [[maybe_unused]] unsigned baud = 0)
        {
            if (open_)
                return std::unexpected(error_code::already_open);

            uint8_t target_bus = 0, target_addr = 0;
            bool have_bus_addr = false;

            if (auto pos = port.find(':'); pos != std::string::npos)
            {
                auto ch_str = port.substr(pos + 1);
                channel_ = static_cast<uint8_t>(std::atoi(ch_str.c_str()));

                auto loc = port.substr(0, pos);
                if (auto dash = loc.find('-'); dash != std::string::npos)
                {
                    target_bus = static_cast<uint8_t>(std::atoi(loc.substr(0, dash).c_str()));
                    target_addr = static_cast<uint8_t>(std::atoi(loc.substr(dash + 1).c_str()));
                    have_bus_addr = true;
                }
            }
            else
            {
                channel_ = 0;
            }

            int r = libusb_init(&ctx_);
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] libusb_init failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
                return std::unexpected(error_code::port_open_failed);
            }

            libusb_device** devlist = nullptr;
            ssize_t dev_count = libusb_get_device_list(ctx_, &devlist);
            libusb_device* target = nullptr;
            bool found_vector_device = false;

            for (ssize_t i = 0; i < dev_count; ++i)
            {
                struct libusb_device_descriptor udesc
                {
                };
                if (libusb_get_device_descriptor(devlist[i], &udesc) != 0)
                    continue;
                if (udesc.idVendor != vector::k_vid)
                    continue;

                bool known_pid = false;
                for (auto pid : vector::k_known_pids)
                    if (udesc.idProduct == pid)
                    {
                        known_pid = true;
                        break;
                    }
                if (!known_pid)
                    continue;

                found_vector_device = true;
                usb_pid_ = udesc.idProduct;

                if (have_bus_addr)
                {
                    uint8_t bus = libusb_get_bus_number(devlist[i]);
                    uint8_t addr = libusb_get_device_address(devlist[i]);
                    if (bus != target_bus || addr != target_addr)
                        continue;
                }

                target = devlist[i];
                break;
            }

            if (!target)
            {
                if (debug())
                {
                    if (found_vector_device && have_bus_addr)
                        std::fprintf(stderr,
                                     "[vector] Vector device found but not at bus %u addr "
                                     "%u\n",
                                     target_bus, target_addr);
                    else if (!found_vector_device)
                        std::fprintf(stderr, "[vector] no Vector device found on USB bus\n");
                }
                if (devlist)
                    libusb_free_device_list(devlist, 1);
                libusb_exit(ctx_);
                ctx_ = nullptr;
                return std::unexpected(error_code::port_not_found);
            }

            r = libusb_open(target, &dev_);
            if (devlist)
                libusb_free_device_list(devlist, 1);

            if (r < 0 || !dev_)
            {
                std::fprintf(stderr, "[vector] cannot open device: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
#ifdef _WIN32
                if (r == LIBUSB_ERROR_ACCESS || r == LIBUSB_ERROR_NOT_SUPPORTED || r == LIBUSB_ERROR_NOT_FOUND)
                {
                    std::fprintf(stderr,
                                 "[vector] hint: on Windows, install the WinUSB driver for your\n"
                                 "[vector] Vector device using Zadig "
                                 "(https://zadig.akeo.ie).\n");
                }
#endif
                dev_ = nullptr;
                libusb_exit(ctx_);
                ctx_ = nullptr;
                return std::unexpected(error_code::permission_denied);
            }

            for (int iface = 0; iface < 2; ++iface)
            {
                if (libusb_kernel_driver_active(dev_, iface) == 1)
                {
                    libusb_detach_kernel_driver(dev_, iface);
                }
            }

            // VN5620: no USB reset (flash FW, not verified). JCAN_NORESET=1: skip the reset (VN7610 reopen experiment).
            // VN7610: a USB reset of the running firmware kills its command endpoint until a physical
            // replug (2026-12-19), so it is never reset; JCAN_NORESET=1 skips the reset for any device.
            r = (is_vn5620() || usb_pid_ == vector::k_pid_vn7610 || std::getenv("JCAN_NORESET")) ? 0 : libusb_reset_device(dev_);
            if (r < 0 && r != LIBUSB_ERROR_NOT_FOUND)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] USB reset failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
            }

            r = libusb_set_configuration(dev_, 1);
            if (r < 0 && r != LIBUSB_ERROR_BUSY)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] set_configuration failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
            }

            r = libusb_claim_interface(dev_, 0);
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] claim interface 0 failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
                libusb_close(dev_);
                libusb_exit(ctx_);
                dev_ = nullptr;
                ctx_ = nullptr;
                return std::unexpected(error_code::permission_denied);
            }

            {
                std::array<uint8_t, 1024> flush_buf{};
                int flush_xfer = 0;
                for (int i = 0; i < 8; ++i)
                {
                    int fr = libusb_bulk_transfer(dev_, resp_ep(), flush_buf.data(), static_cast<int>(flush_buf.size()), &flush_xfer, 50);
                    if (fr == LIBUSB_ERROR_TIMEOUT || flush_xfer == 0)
                        break;
                    if (debug())
                        std::fprintf(stderr, "[vector] flushed %d stale bytes from EP\n", flush_xfer);
                }
                // stale RX events of a previous session on the event EP 0x85
                for (int i = 0; i < 64; ++i)
                {
                    int fr = libusb_bulk_transfer(dev_, 0x85, flush_buf.data(), static_cast<int>(flush_buf.size()), &flush_xfer, 20);
                    if (fr == LIBUSB_ERROR_TIMEOUT || flush_xfer == 0)
                        break;
                }
            }

            if (auto res = run_init_sequence(bitrate); !res)
            {
                libusb_release_interface(dev_, 0);
                libusb_close(dev_);
                libusb_exit(ctx_);
                dev_ = nullptr;
                ctx_ = nullptr;
                return res;
            }

            open_ = true;
            if (debug())
                std::fprintf(stderr, "[vector] VN1640A opened, channel %u\n", channel_);
            return {};
        }

        [[nodiscard]] result<> close()
        {
            if (!open_)
                return std::unexpected(error_code::not_open);

            (void) cmd_deactivate_channel(channel_);

            libusb_release_interface(dev_, 0);
            libusb_close(dev_);
            libusb_exit(ctx_);
            dev_ = nullptr;
            ctx_ = nullptr;
            open_ = false;
            rx_partial_.clear();
            if (debug())
                std::fprintf(stderr, "[vector] closed\n");
            return {};
        }

        [[nodiscard]] result<> send(const can_frame& frame)
        {
            if (!open_)
                return std::unexpected(error_code::not_open);

            uint8_t payload_len = frame_payload_len(frame);

            uint32_t inner_size = (static_cast<uint32_t>(payload_len) + 31u) & ~3u;

            constexpr size_t k_hdr = 4;
            uint32_t wire_size = k_hdr + inner_size;
            std::array<uint8_t, 132> buf{};

            auto put_le32 = [&](size_t off, uint32_t v)
            {
                buf[off + 0] = static_cast<uint8_t>(v);
                buf[off + 1] = static_cast<uint8_t>(v >> 8);
                buf[off + 2] = static_cast<uint8_t>(v >> 16);
                buf[off + 3] = static_cast<uint8_t>(v >> 24);
            };
            auto put_le16 = [&](size_t off, uint16_t v)
            {
                buf[off + 0] = static_cast<uint8_t>(v);
                buf[off + 1] = static_cast<uint8_t>(v >> 8);
            };

            put_le16(0, static_cast<uint16_t>(inner_size));
            put_le16(2, static_cast<uint16_t>(channel_));

            put_le32(k_hdr + 0, inner_size);
            put_le16(k_hdr + 4, 0x0440);
            uint32_t uhandle = (static_cast<uint32_t>(channel_) << 24);
            put_le32(k_hdr + 8, uhandle);

            uint32_t msg_ctrl = frame.dlc & 0x0F;
            if (frame.extended)
                msg_ctrl |= 0x20;
            if (frame.fd && frame.brs)
                msg_ctrl |= 0x80;
            if (frame.fd)
                msg_ctrl |= 0x4000;
            if (frame.rtr)
                msg_ctrl |= 0x10;
            put_le32(k_hdr + 16, msg_ctrl);

            put_le32(k_hdr + 20, frame.extended ? (frame.id | 0x80000000u) : frame.id);
            buf[k_hdr + 24] = 0; // txAtt

            std::memcpy(&buf[k_hdr + 28], frame.data.data(), payload_len);

            if (debug())
            {
                std::fprintf(stderr,
                             "[vector] TX: wire=%u inner=%u tag=0x0440 uHdl=0x%08X "
                             "msgCtrl=0x%08X canID=0x%08X dlc=%u ch=%u",
                             wire_size, inner_size, uhandle, msg_ctrl, frame.id, frame.dlc, channel_);
                for (uint8_t i = 0; i < std::min(payload_len, uint8_t{8}); ++i) std::fprintf(stderr, " %02X", frame.data[i]);
                std::fprintf(stderr, "\n");
            }

            int transferred = 0;
            int r = libusb_bulk_transfer(dev_, vector::k_ep_tx_data_out, buf.data(), static_cast<int>(wire_size), &transferred, vector::k_tx_timeout_ms);
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] TX failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
                return std::unexpected(error_code::write_error);
            }
            return {};
        }

        [[nodiscard]] result<std::optional<can_frame>> recv(unsigned timeout_ms = 100)
        {
            auto batch = recv_many(timeout_ms);
            if (!batch)
                return std::unexpected(batch.error());
            if (batch->empty())
                return std::optional<can_frame>{std::nullopt};
            return std::optional<can_frame>{batch->front()};
        }

        [[nodiscard]] result<std::vector<can_frame>> recv_many(unsigned timeout_ms = 100)
        {
            if (!open_)
                return std::unexpected(error_code::not_open);

            std::vector<can_frame> frames;
            std::array<uint8_t, 16384> buf{};

            int transferred = 0;
            int r = libusb_bulk_transfer(dev_, vector::k_ep_rx_data_in, buf.data(), static_cast<int>(buf.size()), &transferred, static_cast<unsigned>(timeout_ms));

            if (r == LIBUSB_ERROR_TIMEOUT)
                return frames;
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] RX failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
                return std::unexpected(error_code::read_error);
            }

            if (debug() && transferred > 0)
            {
                std::fprintf(stderr, "[vector] RX %d bytes:", transferred);
                for (int i = 0; i < std::min(transferred, 64); ++i) std::fprintf(stderr, " %02X", buf[static_cast<size_t>(i)]);
                if (transferred > 64)
                    std::fprintf(stderr, " ...");
                std::fprintf(stderr, "\n");
            }

            size_t pos = 0;
            size_t total = static_cast<size_t>(transferred);

            if (!rx_partial_.empty())
            {
                size_t need = static_cast<size_t>(rx_partial_expected_) - rx_partial_.size();
                size_t avail = std::min(need, total);
                rx_partial_.insert(rx_partial_.end(), buf.begin(), buf.begin() + static_cast<ptrdiff_t>(avail));
                pos += avail;

                if (rx_partial_.size() >= rx_partial_expected_)
                {
                    parse_rx_event(rx_partial_.data(), rx_partial_expected_, frames);
                    rx_partial_.clear();
                    rx_partial_expected_ = 0;
                }
                else
                {
                    return frames;
                }
            }

            while (pos + 4 <= total)
            {
                uint16_t evt_size = static_cast<uint16_t>(buf[pos]) | (static_cast<uint16_t>(buf[pos + 1]) << 8);
                uint16_t evt_tag = static_cast<uint16_t>(buf[pos + 2]) | (static_cast<uint16_t>(buf[pos + 3]) << 8);

                if (evt_size < 4 || evt_size > 4164 || evt_tag == 0 || (evt_size & 3) != 0)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] bad RX event: size=%u tag=0x%04X at pos=%zu\n", evt_size, evt_tag, pos);
                    break;
                }

                if (pos + evt_size > total)
                {
                    rx_partial_.assign(buf.begin() + static_cast<ptrdiff_t>(pos), buf.begin() + static_cast<ptrdiff_t>(total));
                    rx_partial_expected_ = evt_size;
                    break;
                }

                parse_rx_event(&buf[pos], evt_size, frames);
                pos += evt_size;
            }

            return frames;
        }

        // --- multi-channel extensions (vn1640d) ---
        // Configure and activate an additional channel on an already opened device.
        [[nodiscard]] result<> activate_extra_channel(uint8_t ch, uint32_t bps, bool listen_only = false)
        {
            if (!open_)
                return std::unexpected(error_code::not_open);
            auto timing = compute_can_timing(core_clock_hz_ ? core_clock_hz_ : 160000000u, bps);
            if (auto r = cmd_set_output_mode(ch, listen_only ? vector::OUTPUT_MODE_SILENT : vector::OUTPUT_MODE_NORMAL); !r) return r;
            if (auto r = cmd_set_chip_param(ch, timing); !r) return r;
            if (auto r = cmd_set_transceiver_mode(ch, vector::TRANSCEIVER_MODE_NORMAL); !r) return r;
            (void)cmd_abort_tx(ch);
            (void)cmd_deactivate_channel(ch); // kanal muze byt aktivni z predchozi relace
            return cmd_activate_channel(ch);
        }
        [[nodiscard]] result<> deactivate_extra_channel(uint8_t ch) { return cmd_deactivate_channel(ch); }
        [[nodiscard]] result<> raw_cmd(std::vector<uint8_t> b) { return send_sync_cmd(b.data(), b.size()); }
        // Send on an explicit channel (TX thread only).
        [[nodiscard]] result<> send_on(uint8_t ch, const can_frame& frame)
        {
            auto old = channel_;
            channel_ = ch;
            auto r = send(frame);
            channel_ = old;
            return r;
        }

        // Raw access for protocol experiments (FlexRay bring-up tools): one command with its reply
        // copied back into buf, and a raw read of an IN endpoint.
        [[nodiscard]] result<> raw_cmd(uint8_t* buf, uint32_t size) { return send_sync_cmd(buf, size); }
        // true once this process loaded the firmware (device was power-cycled), false if it was already running
        bool fw_downloaded() const { return fw_downloaded_; }
        int raw_iread(uint8_t ep, uint8_t* buf, int len, unsigned timeout_ms) { int n=0; int r=libusb_interrupt_transfer(dev_, ep, buf, len, &n, timeout_ms); return r < 0 ? r : n; }
        int raw_write(uint8_t ep, uint8_t* buf, int len, unsigned timeout_ms) { int n=0; int r=libusb_bulk_transfer(dev_, ep, buf, len, &n, timeout_ms); return r < 0 ? r : n; }
        int raw_read(uint8_t ep, uint8_t* buf, int len, unsigned timeout_ms)
        {
            int n = 0;
            libusb_bulk_transfer(dev_, ep, buf, len, &n, timeout_ms);
            return n;
        }

    private:
        static uint32_t get_le32(const uint8_t* p)
        {
            return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) | (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
        }
        static uint64_t get_le64(const uint8_t* p)
        {
            return static_cast<uint64_t>(get_le32(p)) | (static_cast<uint64_t>(get_le32(p + 4)) << 32);
        }
        static uint16_t get_le16(const uint8_t* p)
        {
            return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
        }
        static void set_le32(uint8_t* p, uint32_t v)
        {
            p[0] = static_cast<uint8_t>(v);
            p[1] = static_cast<uint8_t>(v >> 8);
            p[2] = static_cast<uint8_t>(v >> 16);
            p[3] = static_cast<uint8_t>(v >> 24);
        }

        [[nodiscard]] result<> send_sync_cmd(uint8_t* buf, uint32_t size)
        {
            uint32_t aligned = (size + 3u) & ~3u;
            int transferred = 0;

            if (debug())
            {
                std::fprintf(stderr, "[vector] TX cmd 0x%05X (%u bytes): ", get_le32(buf + 4), aligned);
                for (uint32_t i = 0; i < std::min(aligned, 32u); ++i) std::fprintf(stderr, "%02X ", buf[i]);
                std::fprintf(stderr, "\n");
            }

            int r = libusb_bulk_transfer(dev_, vector::k_ep_cmd_out, buf, static_cast<int>(aligned), &transferred, vector::k_cmd_timeout_ms);
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] cmd write failed: %s (cmd=0x%X)\n", libusb_strerror(static_cast<libusb_error>(r)), get_le32(buf + 4));
                return std::unexpected(error_code::write_error);
            }

            transferred = 0;
            r = libusb_bulk_transfer(dev_, resp_ep(), buf, static_cast<int>(aligned), &transferred, vector::k_cmd_timeout_ms);
            if (r < 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] cmd read failed: %s\n", libusb_strerror(static_cast<libusb_error>(r)));
                return std::unexpected(error_code::read_error);
            }

            if (debug())
            {
                std::fprintf(stderr, "[vector] cmd 0x%05X → resp %d bytes: ", get_le32(buf + 4), transferred);
                for (int i = 0; i < std::min(transferred, 32); ++i) std::fprintf(stderr, "%02X ", buf[i]);
                std::fprintf(stderr, "\n");
            }

            if (transferred >= 16)
            {
                uint32_t cmd_result = get_le32(buf + 12);
                if (cmd_result != 0)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] cmd result=0x%X (error)\n", cmd_result);
                    return std::unexpected(error_code::write_error);
                }
            }
            return {};
        }

        [[nodiscard]] result<> download_firmware_blob(uint32_t cmd_id, const uint8_t* data, size_t total_size)
        {
            constexpr size_t max_chunk = vector::FW_CHUNK_MAX_DATA;
            size_t offset = 0;
            size_t chunk_count = 0;

            while (offset < total_size)
            {
                size_t remaining = total_size - offset;
                auto chunk_len = static_cast<uint32_t>(std::min(remaining, max_chunk));
                bool is_last = (offset + chunk_len >= total_size);

                uint32_t cmd_size = (28u + chunk_len + 3u) & ~3u;
                std::array<uint8_t, 1008> buf{};
                set_le32(buf.data() + 0, cmd_size);
                set_le32(buf.data() + 4, cmd_id);

                set_le32(buf.data() + 16, is_last ? 1u : 0u);
                set_le32(buf.data() + 20, static_cast<uint32_t>(offset));
                set_le32(buf.data() + 24, chunk_len);
                std::memcpy(buf.data() + 28, data + offset, chunk_len);

                int transferred = 0;
                int r = libusb_bulk_transfer(dev_, vector::k_ep_cmd_out, buf.data(), static_cast<int>(cmd_size), &transferred, vector::k_cmd_timeout_ms);
                if (r < 0)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] chunk write failed at offset %zu: %s\n", offset, libusb_strerror(static_cast<libusb_error>(r)));
                    return std::unexpected(error_code::write_error);
                }

                transferred = 0;
                r = libusb_bulk_transfer(dev_, resp_ep(), buf.data(), static_cast<int>(cmd_size), &transferred, vector::k_cmd_timeout_ms);
                if (r < 0)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] chunk read failed at offset %zu: %s\n", offset, libusb_strerror(static_cast<libusb_error>(r)));
                    return std::unexpected(error_code::read_error);
                }

                if (transferred >= 16)
                {
                    uint32_t result = get_le32(buf.data() + 12);
                    if (result != 0)
                    {
                        if (debug())
                            std::fprintf(stderr, "[vector] chunk result=0x%X at offset %zu\n", result, offset);
                        return std::unexpected(error_code::write_error);
                    }
                }

                offset += chunk_len;
                ++chunk_count;

                if (debug() && (chunk_count % 100 == 0 || is_last))
                    std::fprintf(stderr, "[vector]   progress: %zu / %zu bytes (%zu chunks)\n", offset, total_size, chunk_count);
            }

            return {};
        }

        [[nodiscard]] result<> cmd_get_bootcode_info()
        {
            std::array<uint8_t, 136> buf{};
            set_le32(buf.data(), 136);
            set_le32(buf.data() + 4, vector::CMD_GET_BOOTCODE_INFO);
            return send_sync_cmd(buf.data(), 136);
        }

        [[nodiscard]] result<> cmd_start_firmware_op()
        {
            std::array<uint8_t, 16> buf{};
            set_le32(buf.data(), 16);
            set_le32(buf.data() + 4, vector::CMD_START_FIRMWARE_OP);
            return send_sync_cmd(buf.data(), 16);
        }

        [[nodiscard]] result<> cmd_driver_initialized()
        {
            std::array<uint8_t, 16> buf{};
            set_le32(buf.data(), 16);
            set_le32(buf.data() + 4, vector::CMD_DRIVER_INITIALIZED);
            return send_sync_cmd(buf.data(), 16);
        }

        [[nodiscard]] result<> cmd_get_firmware_info()
        {
            std::array<uint8_t, 156> buf{};
            set_le32(buf.data(), 156);
            set_le32(buf.data() + 4, vector::CMD_GET_FIRMWARE_INFO);
            auto r = send_sync_cmd(buf.data(), 156);
            if (!r)
                return r;

            if (debug())
            {
                std::fprintf(stderr, "[vector] firmware info received (%u bytes)\n", get_le32(buf.data()));
            }
            return {};
        }

        [[nodiscard]] result<> cmd_set_rx_evt_transfer_mode(uint32_t mode, uint32_t cycle_time)
        {
            std::array<uint8_t, 24> buf{};
            set_le32(buf.data(), 24);
            set_le32(buf.data() + 4, vector::CMD_SET_RX_EVT_TRANSFER_MODE);

            uint32_t actual_mode = cycle_time ? mode : 1;
            set_le32(buf.data() + 16, actual_mode);
            set_le32(buf.data() + 20, cycle_time);
            return send_sync_cmd(buf.data(), 24);
        }

        [[nodiscard]] result<> cmd_read_core_frequency()
        {
            std::array<uint8_t, 144> buf{};
            set_le32(buf.data(), 144);
            set_le32(buf.data() + 4, vector::CMD_READ_CORE_FREQUENCY);
            auto r = send_sync_cmd(buf.data(), 144);
            if (!r)
                return r;

            uint32_t freq = get_le32(buf.data() + 16);
            if (freq != 0)
            {
                core_clock_hz_ = freq;
                if (debug())
                    std::fprintf(stderr, "[vector] core clock = %u Hz\n", freq);
            }
            return {};
        }

        [[nodiscard]] result<> cmd_read_canxl_caps()
        {
            std::array<uint8_t, 24> buf{};
            set_le32(buf.data(), 24);
            set_le32(buf.data() + 4, vector::CMD_READ_CANXL_CAPS);
            return send_sync_cmd(buf.data(), 24);
        }

        [[nodiscard]] result<> cmd_read_default_config(uint8_t channel)
        {
            std::array<uint8_t, 104> buf{};
            set_le32(buf.data(), 104);
            set_le32(buf.data() + 4, vector::CMD_READ_DEFAULT_CONFIG);

            buf[17] = channel;
            return send_sync_cmd(buf.data(), 104);
        }

        [[nodiscard]] result<> cmd_set_output_mode(uint8_t channel, uint32_t mode)
        {
            std::array<uint8_t, 28> buf{};
            set_le32(buf.data(), 28);
            set_le32(buf.data() + 4, vector::CMD_SET_OUTPUT_MODE);

            set_le32(buf.data() + 16, channel);

            set_le32(buf.data() + 20, mode);
            return send_sync_cmd(buf.data(), 28);
        }

        [[nodiscard]] result<> cmd_set_chip_param(uint8_t channel, const can_bit_timing& t)
        {
            // VN5620 (libvn5650.so canCmdSetChipParamFdXl): length 0x6C and the data-phase block
            // +0x24..+0x30 must be filled, else result 3. Classic CAN: data phase = nominal.
            const uint32_t len = is_vn5620() ? 0x6C : 104;
            std::array<uint8_t, 0x6C> buf{};
            set_le32(buf.data(), len);
            set_le32(buf.data() + 4, vector::CMD_SET_CHIP_PARAM_FD_XL);
            if (is_vn5620())
            {
                set_le32(buf.data() + 0x24, t.bitrate_bps);
                set_le32(buf.data() + 0x28, t.sjw);
                set_le32(buf.data() + 0x2C, t.tseg1);
                set_le32(buf.data() + 0x30, t.tseg2);
            }
            set_le32(buf.data() + 16, channel);
            set_le32(buf.data() + 20, t.bitrate_bps);
            set_le32(buf.data() + 24, t.sjw);
            set_le32(buf.data() + 28, t.tseg1);
            set_le32(buf.data() + 32, t.tseg2);
            set_le32(buf.data() + 64, 1);

            if (debug())
            {
                std::fprintf(stderr,
                             "[vector] SetChipParam: ch=%u bitrate=%u sjw=%u "
                             "tseg1=%u tseg2=%u (TQ=%u, brp=%u)\n",
                             channel, t.bitrate_bps, t.sjw, t.tseg1, t.tseg2, 1 + t.tseg1 + t.tseg2, core_clock_hz_ / (t.bitrate_bps * (1 + t.tseg1 + t.tseg2)));
            }

            return send_sync_cmd(buf.data(), len);
        }

        [[nodiscard]] result<> cmd_set_transceiver_mode(uint8_t channel, uint32_t mode)
        {
            if (is_vn5620())
                return {}; // 0x1e0001 is unknown to the VN5620 firmware (reply 0xDEADAFFE); not needed there
            std::array<uint8_t, 24> buf{};
            set_le32(buf.data(), 24);
            set_le32(buf.data() + 4, vector::CMD_SET_TRANSCEIVER_MODE);

            set_le32(buf.data() + 16, channel);

            set_le32(buf.data() + 20, mode);
            return send_sync_cmd(buf.data(), 24);
        }

        // VN7610: firmware gates CAN RX through an acceptance table (64 dwords, bitmap). The Windows driver
        // sends it with every activation; without it no RX events (0x0400) arrive. All bits set = accept all.
        // Layout: len, 0x30009, +0x10 ch, +0x14 1, +0x18 start*4, +0x1C N*4, data.
        [[nodiscard]] result<> cmd_set_accept_all_filter(uint8_t channel)
        {
            constexpr uint32_t n = 64, len = 0x20 + 4 * n;
            std::array<uint8_t, len> buf{};
            set_le32(buf.data(), len);
            set_le32(buf.data() + 4, 0x30009);
            set_le32(buf.data() + 0x10, channel);
            set_le32(buf.data() + 0x14, 1);
            set_le32(buf.data() + 0x18, 0);
            set_le32(buf.data() + 0x1C, 4 * n);
            for (uint32_t i = 0; i < n; ++i)
                set_le32(buf.data() + 0x20 + 4 * i, 0xFFFFFFFFu);
            return send_sync_cmd(buf.data(), len);
        }

        [[nodiscard]] result<> cmd_activate_channel(uint8_t channel)
        {
            if (usb_pid_ == vector::k_pid_vn7610 || is_vn5620())
                if (auto r = cmd_set_accept_all_filter(channel); !r)
                    std::fprintf(stderr, "[vector] VN7610 RX filter (0x30009) failed on ch %u\n", channel);
            std::array<uint8_t, 24> buf{};
            set_le32(buf.data(), 24);
            set_le32(buf.data() + 4, vector::CMD_ACTIVATE_CHANNEL);

            set_le32(buf.data() + 16, channel);
            return send_sync_cmd(buf.data(), 24);
        }

        [[nodiscard]] result<> cmd_deactivate_channel(uint8_t channel)
        {
            std::array<uint8_t, 24> buf{};
            set_le32(buf.data(), 24);
            set_le32(buf.data() + 4, vector::CMD_DEACTIVATE_CHANNEL);

            set_le32(buf.data() + 16, channel);
            return send_sync_cmd(buf.data(), 24);
        }

        // TX fronta: abort (0x3000B, per kanal) a flush (0x20075, per globalni FIFO index 0..0x12).
        // Zdroj: rozbor (vn1640.sys builder 0x5ad20 / 0x11ee0). Neni to flash ani reset.
        [[nodiscard]] result<> cmd_abort_tx(uint8_t channel)
        {
            if (is_vn5620())
                return {}; // not verified on VN5620
            std::array<uint8_t, 0x14> buf{};
            set_le32(buf.data(), 0x14);
            set_le32(buf.data() + 4, 0x3000B);
            set_le32(buf.data() + 16, channel);
            return send_sync_cmd(buf.data(), 0x14);
        }
        [[nodiscard]] result<> cmd_tx_fifo_flush(uint32_t fifo_index)
        {
            std::array<uint8_t, 0x14> buf{};
            set_le32(buf.data(), 0x14);
            set_le32(buf.data() + 4, 0x20075);
            set_le32(buf.data() + 16, fifo_index);
            return send_sync_cmd(buf.data(), 0x14);
        }

        [[nodiscard]] result<> run_init_sequence(slcan_bitrate bitrate)
        {
            if (debug())
                std::fprintf(stderr, "[vector] === init sequence start ===\n");

            bool fw_running = false;
            if (auto r = cmd_get_bootcode_info(); !r)
            {
                // Zarizeni muze mit firmware uz spusteny z predchozi relace (napr. po predani do VM
                // bez fyzickeho odpojeni): bootloader prikaz pak vraci 0xDEADAFFE. Zkusime firmware info.
                if (debug())
                    std::fprintf(stderr, "[vector] get_bootcode_info failed, trying running firmware\n");
                if (auto f = cmd_get_firmware_info(); !f)
                    return r;
                fw_running = true;
                if (debug())
                    std::fprintf(stderr, "[vector] firmware already running, skipping FW/FPGA download\n");
                // POZOR: 0x20075 (TX FIFO flush) poslany na EP 0x01 nedostal odpoved a zasekl prikazovy kanal (2026-12-18) - neposilat.
            }
            // VN5620: firmware lives in flash; the download path (0x10040/0x20001) must NEVER run on it.
            if (is_vn5620())
            {
                if (auto f = cmd_get_firmware_info(); !f)
                    return f;
                fw_running = true;
            }
            if (!fw_running) {
            if (vector::firmware::main_fw_size() == 0 || vector::firmware::fpga_size() == 0)
            {
                std::fprintf(stderr, "[vector] firmware not running and no firmware files: set JCAN_FW_MAIN and JCAN_FW_FPGA\n");
                return std::unexpected(error_code::port_config_failed);
            }
            fw_downloaded_ = true; // fresh firmware: no FlexRay TX buffers/frames from earlier sessions
            if (debug())
                std::fprintf(stderr, "[vector] bootcode info OK\n");

            if (debug())
                std::fprintf(stderr, "[vector] downloading firmware (%zu bytes)...\n", vector::firmware::main_fw_size());
            if (auto r = download_firmware_blob(vector::CMD_DOWNLOAD_FW_CHUNK, vector::firmware::main_fw(), vector::firmware::main_fw_size()); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] firmware download FAILED\n");
                return r;
            }
            if (debug())
                std::fprintf(stderr, "[vector] firmware download OK\n");

            for (int attempt = 0; attempt < 10; ++attempt)
            {
                if (auto r = cmd_get_firmware_info(); r)
                    break;
                if (attempt == 9)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] firmware did not start after 10 retries\n");
                    return std::unexpected(error_code::read_error);
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
            if (debug())
                std::fprintf(stderr, "[vector] firmware is running\n");

            if (debug())
                std::fprintf(stderr, "[vector] downloading FPGA (%zu bytes)...\n", vector::firmware::fpga_size());
            if (auto r = download_firmware_blob(vector::CMD_DOWNLOAD_FPGA_CHUNK, vector::firmware::fpga(), vector::firmware::fpga_size()); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] FPGA download FAILED\n");
                return r;
            }
            if (debug())
                std::fprintf(stderr, "[vector] FPGA download OK\n");
            }

            if (auto r = cmd_get_firmware_info(); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] get_firmware_info post-FPGA failed\n");
                return r;
            }

            if (auto r = cmd_set_rx_evt_transfer_mode(1, 0); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] set_rx_evt_transfer_mode failed\n");
                return r;
            }

            if (!is_vn5620())
            {
                std::array<uint8_t, 16> ti_buf{};
                set_le32(ti_buf.data(), 16);
                set_le32(ti_buf.data() + 4, vector::CMD_GET_TRANSCEIVER_INFO);
                (void) send_sync_cmd(ti_buf.data(), 16);
                if (debug())
                    std::fprintf(stderr, "[vector] waiting for FPGA transceiver init...\n");
            }

            if (!is_vn5620())
            {
                std::array<uint8_t, 4096> evt_buf{};
                int xfer = 0;
                bool got_event = false;
                for (int i = 0; i < 10; ++i)
                {
                    int r = libusb_bulk_transfer(dev_, vector::k_ep_rx_data_in, evt_buf.data(), static_cast<int>(evt_buf.size()), &xfer, 500);
                    if (r == 0 && xfer > 0)
                    {
                        if (debug())
                            std::fprintf(stderr, "[vector] got event (%d bytes) during FPGA wait (iter %d)\n", xfer, i);
                        got_event = true;
                        break;
                    }
                    if (r == LIBUSB_ERROR_TIMEOUT)
                        continue;
                    break;
                }
                if (debug())
                    std::fprintf(stderr, "[vector] FPGA wait done (event=%s)\n", got_event ? "yes" : "no");
            }

            // VN7610 reopened (firmware still running from the previous session): 0x2002b gets no
            // reply there and the command path dies afterwards, so it is skipped.
            if (!(fw_running && usb_pid_ == vector::k_pid_vn7610))
            if (auto r = cmd_start_firmware_op(); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] start_firmware_op failed\n");
                return r;
            }

            if (auto r = cmd_read_core_frequency(); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] read_core_frequency failed (non-fatal)\n");
            }

            if (is_vn5620()) {} // VN5620: 0x30015/0x30016 not verified, skipped
            else if (auto r = cmd_read_canxl_caps(); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] read_canxl_caps failed (non-fatal)\n");
            }

            for (uint8_t ch = 0; ch < (is_vn5620() ? 0 : 5); ++ch)
            {
                if (auto r = cmd_read_default_config(ch); !r)
                {
                    if (debug())
                        std::fprintf(stderr, "[vector] read_default_config ch%u failed (non-fatal)\n", ch);
                }
            }

            static constexpr uint32_t bitrate_bps_map[] = {
                10000, 20000, 50000, 100000, 125000, 250000, 500000, 800000, 1000000,
            };
            uint32_t br_bps = bitrate_bps_map[static_cast<unsigned>(bitrate) % (sizeof(bitrate_bps_map) / sizeof(bitrate_bps_map[0]))];

            if (core_clock_hz_ == 0)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] WARNING: core clock unknown, using 160 MHz\n");
                core_clock_hz_ = 160'000'000;
            }
            auto timing = compute_can_timing(core_clock_hz_, br_bps);

            if (auto r = cmd_set_output_mode(channel_, vector::OUTPUT_MODE_NORMAL); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] set_output_mode failed\n");
                return r;
            }

            if (auto r = cmd_set_chip_param(channel_, timing); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] set_chip_param failed\n");
                return r;
            }

            if (auto r = cmd_set_transceiver_mode(channel_, vector::TRANSCEIVER_MODE_NORMAL); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] set_transceiver_mode failed\n");
                return r;
            }

            (void)cmd_abort_tx(channel_);
            (void)cmd_deactivate_channel(channel_); // kanal muze byt aktivni z predchozi relace
            if (auto r = cmd_activate_channel(channel_); !r)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] activate_channel failed\n");
                return r;
            }

            if (debug())
                std::fprintf(stderr, "[vector] === init sequence complete ===\n");

            return {};
        }

        bool fw_downloaded_{false};
        uint32_t ts_last_raw_{0};
        uint64_t ts_wraps_{0};
        bool ts_have_{false};

        void parse_rx_event(const uint8_t* data, uint16_t size, std::vector<can_frame>& out)
        {
            if (size < 24)
                return;

            uint16_t tag = get_le16(data + 2);
            uint8_t ch = data[13];

            // HW casova znacka: u32 v ns na +0x10 (overeno na VN1640A 2026-12-18: rozdil 100 ms = 100e6),
            // pretece za 4,29 s -> rozsireni na 64 bit; aktualizuje se ze vsech udalosti (0x0407 chodi po 50 ms).
            {
                uint32_t raw = get_le32(data + 0x10);
                if (ts_have_ && raw < ts_last_raw_ && (ts_last_raw_ - raw) > 0x80000000u)
                    ++ts_wraps_;
                if (!ts_have_ || raw >= ts_last_raw_ || (ts_last_raw_ - raw) > 0x80000000u)
                    ts_last_raw_ = raw;
                ts_have_ = true;
            }

            if (tag == 0x0006)   // TRX_INFO, answer to GET_TRANSCEIVER_INFO 0x2002e (one event per channel)
            {
                if (on_trx_info)
                    on_trx_info(data, size);
                return;
            }

            if (usb_pid_ == vector::k_pid_vn7610 && ((tag >= 0x0080 && tag <= 0x008F) || tag == 0x0100))
            {
                if (on_fr_event)
                    on_fr_event(data, size);
                return;
            }

            if (tag == vector::FW_CANFD_RX_OK)
            {
                if (size < 40)
                    return;

                can_frame f{};
                f.timestamp = can_frame::clock::now();
                f.source = ch;

                uint32_t msg_ctrl = get_le32(data + 0x20);
                uint32_t can_id_raw = get_le32(data + 0x24);

                f.dlc = static_cast<uint8_t>(msg_ctrl & 0x0F);

                f.fd = (msg_ctrl & (1u << 29)) != 0;

                f.brs = (msg_ctrl & (1u << 30)) != 0;

                f.id = can_id_raw & 0x1FFFFFFF;

                // verified on VN1640A 2026-12-17: extended flag = bit31 of id (XL_CAN_EXT_MSG_ID)
                f.extended = (can_id_raw & 0x80000000u) != 0;
                if (!f.extended)
                    f.id &= 0x7FF;

                // verified: RTR = bit25 of the flags dword at 0x20 (bits 4..23 vary per frame)
                f.rtr = (msg_ctrl & (1u << 25)) != 0;

                // Candidate hardware timestamp: the only free 8-byte slot in the RX_OK
                // event (CAN ID ends at 0x28, payload starts at 0x30). Mirrors the u64
                // timeStamp of the official XL API XLevent (hardware_vector_xlapi.hpp).
                // NOT verified on real hardware yet — see vectord phase-2 report.
                {
                    uint32_t raw = get_le32(data + 0x10);
                    uint64_t wraps = ts_wraps_ - ((raw > ts_last_raw_ && raw - ts_last_raw_ > 0x80000000u) ? 1 : 0);
                    f.hw_ts_ns = ((wraps << 32) | raw) + 1;
                    f.hw_ts_us = (((wraps << 32) | raw) / 1000) + 1; // +1: 0 znamena "neni k dispozici"
                }

                uint8_t payload_len = frame_payload_len(f);
                constexpr size_t data_offset = 0x30; // from driver RE
                if (data_offset + payload_len <= size)
                {
                    std::memcpy(f.data.data(), data + data_offset, payload_len);
                }

                if (debug())
                {
                    std::fprintf(stderr, "[vector] RX: ch=%u id=0x%X dlc=%u fd=%d size=%u msgctrl=0x%08X idraw=0x%08X", ch, f.id, f.dlc, f.fd, size, msg_ctrl, can_id_raw);
                    for (uint8_t i = 0; i < std::min(payload_len, uint8_t{8}); ++i) std::fprintf(stderr, " %02X", f.data[i]);
                    std::fprintf(stderr, "\n[vector] RAW:");
                    for (uint16_t i = 0; i < size; ++i) std::fprintf(stderr, "%s%02X", (i % 4) ? "" : " ", data[i]);
                    std::fprintf(stderr, "\n");
                }

                out.push_back(f);
            }
            else if (tag == vector::FW_CANFD_TX_OK || tag == vector::FW_CANFD_TX_RECEIPT)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] TX ack: tag=0x%04X ch=%u\n", tag, ch);
            }
            else if (tag == vector::FW_CANFD_RX_ERROR || tag == vector::FW_CANFD_TX_ERROR)
            {
                if (on_event)
                    on_event(tag, ch);
                if (debug())
                    std::fprintf(stderr, "[vector] error event: tag=0x%04X ch=%u\n", tag, ch);
            }
            else if (tag == vector::FW_CANFD_BUS_STATISTIC || tag == vector::FW_CANFD_ERR_COUNTER)
            {
                // Layout of these events is not RE-verified; forward tag+ch only.
                if (on_event)
                    on_event(tag, ch);
                if (debug())
                    std::fprintf(stderr, "[vector] bus statistic/err-counter event: tag=0x%04X ch=%u size=%u\n", tag, ch, size);
                if (std::getenv("JCAN_EVDUMP")) { std::fprintf(stderr, "[vector] EVRAW tag=0x%04X:", tag); for (uint16_t i = 0; i < size; ++i) std::fprintf(stderr, "%s%02X", (i % 4) ? "" : " ", data[i]); std::fprintf(stderr, "\n"); }
            }
            else if (tag == vector::XL_TIMER_EVENT || tag == vector::XL_SYNC_PULSE)
            {
                if (tag == vector::XL_SYNC_PULSE && on_event)
                    on_event(tag, ch);
                if (tag == vector::XL_SYNC_PULSE && on_sync_pulse)
                {
                    uint32_t raw = get_le32(data + 0x14);
                    uint64_t wraps = ts_wraps_ - ((raw > ts_last_raw_ && raw - ts_last_raw_ > 0x80000000u) ? 1 : 0);
                    on_sync_pulse((wraps << 32) | raw, data[0x0C]);
                }
                if (debug() || (tag == vector::XL_SYNC_PULSE && std::getenv("JCAN_SYNC_DUMP")))
                {
                    std::fprintf(stderr, "[vector] %s event: ch=%u size=%u RAW:", tag == vector::XL_SYNC_PULSE ? "SYNC_PULSE" : "TIMER", ch, size);
                    for (uint16_t i = 0; i < size; ++i) std::fprintf(stderr, "%s%02X", (i % 4) ? "" : " ", data[i]);
                    std::fprintf(stderr, "\n");
                }
            }
            else if (tag >= 0x0400 && tag <= 0x0A0D)
            {
                if (debug())
                    std::fprintf(stderr, "[vector] event: tag=0x%04X ch=%u size=%u\n", tag, ch, size);
            }
        }
    };

} // namespace jcan
