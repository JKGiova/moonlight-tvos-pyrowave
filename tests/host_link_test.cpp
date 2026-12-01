// SPDX-License-Identifier: MIT
#include "host_link_test.hpp"
#include <cassert>
#include <cmath>
#include <cstring>

int main() {
    using namespace host_link;
    assert(download_bytes(false, 1, 33554432) == 0);
    assert(download_bytes(true, 1, 33554432) == 4194304);
    assert(download_bytes(true, 2, 33554432) == 33554432);
    assert(download_bytes(true, 2, 33554431) == 0);
    assert(!udp_supported(true, 2, 1));
    assert(!udp_supported(false, 1, 1));
    assert(udp_supported(true, 1, 1));
    assert(download_mbps(4194304, 4194304, 0.5) > 67.1);
    assert(!download_mbps(4194304, 4194303, 0.5));
    assert(!download_mbps(4194304, 4194304, 0));
    assert(!download_mbps(4194304, 4194304, INFINITY));

    const unsigned count = packet_count(150000);
    assert(count == 24574);
    std::vector<std::int64_t> arrivals(count, -1);
    char packet[1440] = {};
    const char token[] = "0123456789abcdef0123456789abcdef";
    std::memcpy(packet, token, 32);
    packet[35] = 2;
    assert(accept(packet, sizeof(packet), token, 3000, arrivals));
    assert(!accept(packet, sizeof(packet), token, 1000, arrivals));
    assert(arrivals[2] == 3000);
    assert(!accept(packet, sizeof(packet) - 1, token, 1000, arrivals));
    packet[0] = 'x';
    assert(!accept(packet, sizeof(packet), token, 1000, arrivals));
    packet[0] = '0';
    packet[32] = 1;
    assert(!accept(packet, sizeof(packet), token, 1000, arrivals));

    for (unsigned i = 0; i < count; ++i) arrivals[i] = 100000 + ((i + 1) * 2000ull - 1) / count * 1000;
    auto clean = score(arrivals, count, 2000);
    assert(clean.passed && clean.loss == 0 && clean.p99_ms == 0);
    assert(!score(arrivals, count - 1, 2000).passed);
    assert(!score(arrivals, count, 1959).passed);
    auto delayed = arrivals;
    for (unsigned i = count * 19 / 20; i < count; ++i) delayed[i] += 3000;
    assert(!score(delayed, count, 2000).passed);
    for (unsigned i = count - 20; i < count; ++i) arrivals[i] = -1;
    auto burst = score(arrivals, count, 2000);
    assert(!burst.passed && burst.loss < 0.1);
}
