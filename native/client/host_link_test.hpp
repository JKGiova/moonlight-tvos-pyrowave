// SPDX-License-Identifier: MIT
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace host_link {
constexpr unsigned generic_bytes = 4u << 20;
constexpr unsigned pyrowave_bytes = 32u << 20;
constexpr unsigned packet_size = 1392;
constexpr unsigned payload_size = packet_size + 48;
constexpr unsigned duration_ms = 2000;

inline unsigned download_bytes(bool idle_paired, unsigned version, unsigned legacy_bytes) {
    if (!idle_paired) return 0;
    if (version == 1) return generic_bytes;
    return legacy_bytes == pyrowave_bytes ? pyrowave_bytes : 0;
}
inline double download_mbps(unsigned expected, std::uint64_t received, double seconds) {
    return expected && expected == received && seconds > 0 && std::isfinite(seconds)
        ? received * 8e-6 / seconds : 0;
}
inline bool udp_supported(bool idle_paired, unsigned probe, unsigned wire_budget) {
    return idle_paired && probe == 1 && wire_budget == 1;
}
inline unsigned packet_count(unsigned kbps) {
    return static_cast<unsigned>(std::uint64_t(kbps) * duration_ms / (8 * (packet_size + 134)));
}
inline bool accept(const char *data, std::size_t length, const char *token, std::int64_t arrival_us,
                   std::vector<std::int64_t> &arrivals) {
    if (length != payload_size || std::memcmp(data, token, 32)) return false;
    const auto *p = reinterpret_cast<const unsigned char *>(data + 32);
    const auto sequence = std::uint32_t(p[0]) << 24 | std::uint32_t(p[1]) << 16 | unsigned(p[2]) << 8 | p[3];
    if (sequence >= arrivals.size() || arrivals[sequence] >= 0) return false;
    arrivals[sequence] = arrival_us;
    return true;
}
struct Score { bool passed = false; double loss = 100, p99_ms = 0; bool sender_valid = false; };
inline Score score(const std::vector<std::int64_t> &arrivals, unsigned sent, double elapsed_ms) {
    const auto expected = arrivals.size();
    if (!expected || sent != expected || !std::isfinite(elapsed_ms) || std::abs(elapsed_ms - duration_ms) > 40) return {};
    std::vector<std::int64_t> transit;
    transit.reserve(expected);
    double worst_loss = 0, edge_mean[2] = {};
    bool measured_edges = true;
    for (unsigned window = 0; window < 20; ++window) {
        const auto begin = expected * window / 20, end = expected * (window + 1) / 20;
        unsigned received = 0;
        std::int64_t sum = 0;
        for (auto seq = begin; seq < end; ++seq) {
            if (arrivals[seq] < 0) continue;
            const auto tick = ((seq + 1) * duration_ms - 1) / expected;
            const auto offset = arrivals[seq] - std::int64_t(tick * 1000);
            transit.push_back(offset);
            sum += offset;
            ++received;
        }
        if (end > begin) worst_loss = std::max(worst_loss, 100.0 * (end - begin - received) / (end - begin));
        if (window == 0 || window == 19) {
            if (received) edge_mean[window == 19] = double(sum) / received;
            else measured_edges = false;
        }
    }
    if (transit.empty()) return {false, 100, 0, true};
    const auto fastest = *std::min_element(transit.begin(), transit.end());
    const auto p99 = transit.begin() + (transit.size() - 1) * 99 / 100;
    std::nth_element(transit.begin(), p99, transit.end());
    const double jitter = (*p99 - fastest) / 1000.0;
    const double loss = 100.0 * (expected - transit.size()) / expected;
    return {loss <= 0.1 && worst_loss <= 1 && jitter <= 4 && measured_edges && edge_mean[1] - edge_mean[0] <= 2000,
            loss, jitter, true};
}
}
