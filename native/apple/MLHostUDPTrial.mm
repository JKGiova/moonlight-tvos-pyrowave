// SPDX-License-Identifier: MIT
#import "MLHostUDPTrial.h"
#import <Security/Security.h>
#include <cerrno>
#include <chrono>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

namespace {
uint16_t port(const sockaddr_storage &address) {
    return ntohs(address.ss_family == AF_INET ? ((const sockaddr_in *)&address)->sin_port
                                               : ((const sockaddr_in6 *)&address)->sin6_port);
}
bool samePeer(const sockaddr_storage &a, const sockaddr_storage &b) {
    if (a.ss_family != b.ss_family) return false;
    if (a.ss_family == AF_INET) return ((const sockaddr_in *)&a)->sin_addr.s_addr == ((const sockaddr_in *)&b)->sin_addr.s_addr;
    const auto *v6a = (const sockaddr_in6 *)&a, *v6b = (const sockaddr_in6 *)&b;
    return IN6_ARE_ADDR_EQUAL(&v6a->sin6_addr, &v6b->sin6_addr) && v6a->sin6_scope_id == v6b->sin6_scope_id;
}
}

@implementation MLHostUDPTrial {
    dispatch_queue_t _queue;
    dispatch_source_t _reader;
    sockaddr_storage _peer;
    char _tokenBytes[32];
    std::vector<std::int64_t> _arrivals;
    std::chrono::steady_clock::time_point _start;
    int _fd;
    BOOL _handshake, _received;
    uint16_t _senderPort;
    void (^_scored)(host_link::Score);
    unsigned _sent;
    double _elapsed;
    NSMutableArray<void (^)(void)> *_closedCallbacks;
    BOOL _stopping, _closed;
}
- (instancetype)initWithNumericAddress:(NSString *)address kbps:(unsigned)kbps handshake:(BOOL)handshake {
    if (!(self = [super init])) return nil;
    addrinfo hints = {}, *info = nullptr;
    hints.ai_flags = AI_NUMERICHOST;
    hints.ai_socktype = SOCK_DGRAM;
    if (!address.length || getaddrinfo(address.UTF8String, nullptr, &hints, &info)) return nil;
    const int family = info->ai_family;
    memcpy(&_peer, info->ai_addr, info->ai_addrlen);
    freeaddrinfo(info);
    if (family != AF_INET && family != AF_INET6) return nil;

    uint8_t random[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof random, random) != errSecSuccess) return nil;
    constexpr char hex[] = "0123456789abcdef";
    for (unsigned i = 0; i < sizeof random; ++i) {
        _tokenBytes[2 * i] = hex[random[i] >> 4];
        _tokenBytes[2 * i + 1] = hex[random[i] & 15];
    }
    _token = [[NSString alloc] initWithBytes:_tokenBytes length:sizeof _tokenBytes encoding:NSASCIIStringEncoding];
    _fd = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    if (_fd < 0) return nil;
    const int size = 2 * 1024 * 1024;
    setsockopt(_fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof size);
    sockaddr_storage local = {};
    local.ss_family = family;
    local.ss_len = _peer.ss_len;
    socklen_t addressLength = local.ss_len;
    if (fcntl(_fd, F_SETFL, O_NONBLOCK) < 0 || bind(_fd, (sockaddr *)&local, addressLength) < 0 ||
        getsockname(_fd, (sockaddr *)&local, &addressLength) < 0) {
        close(_fd);
        return nil;
    }
    _port = port(local);
    _handshake = handshake;
    _arrivals.assign(host_link::packet_count(kbps), -1);
    _start = std::chrono::steady_clock::now();
    _queue = dispatch_queue_create("moonlight.host-udp", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    _closedCallbacks = [NSMutableArray array];
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)_fd, 0, _queue);
    __weak MLHostUDPTrial *weakSelf = self;
    dispatch_source_set_event_handler(_reader, ^{ [weakSelf readPackets]; });
    dispatch_source_set_cancel_handler(_reader, ^{
        close(self->_fd);
        self->_fd = -1;
        auto callback = self->_scored;
        const auto result = callback ? host_link::score(self->_arrivals, self->_sent, self->_elapsed) : host_link::Score{};
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_closed = YES;
            if (callback && !self->_stopping) callback(result);
            for (void (^block)(void) in self->_closedCallbacks) block();
            [self->_closedCallbacks removeAllObjects];
        });
    });
    dispatch_activate(_reader);
    return self;
}
- (void)readPackets {
    // Yield to stop and handshake work even while the socket stays readable.
    for (unsigned i = 0; i < 256; ++i) {
        char data[host_link::payload_size + 1];
        sockaddr_storage source = {};
        socklen_t length = sizeof source;
        const ssize_t count = recvfrom(_fd, data, sizeof data, 0, (sockaddr *)&source, &length);
        if (count < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (!samePeer(_peer, source) || (_handshake && (!_senderPort || port(source) != _senderPort))) continue;
        using namespace std::chrono;
        const auto now = duration_cast<microseconds>(steady_clock::now() - _start).count();
        if (host_link::accept(data, count, _tokenBytes, now, _arrivals)) _received = YES;
    }
}
- (void)sendHandshake {
    if (_fd < 0 || _received || !_reader) return;
    sockaddr_storage destination = _peer;
    if (destination.ss_family == AF_INET) ((sockaddr_in *)&destination)->sin_port = htons(_senderPort);
    else ((sockaddr_in6 *)&destination)->sin6_port = htons(_senderPort);
    sendto(_fd, _tokenBytes, sizeof _tokenBytes, 0, (sockaddr *)&destination, destination.ss_len);
    __weak MLHostUDPTrial *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _queue, ^{ [weakSelf sendHandshake]; });
}
- (void)beginHandshakeAtPort:(uint16_t)portNumber {
    dispatch_async(_queue, ^{
        self->_senderPort = portNumber;
        [self sendHandshake];
    });
}
- (void)closeReader {
    if (_reader) {
        dispatch_source_cancel(_reader);
        _reader = nil;
    }
}
- (void)finishWithSent:(unsigned)sent elapsed:(double)elapsed completion:(void (^)(host_link::Score))completion {
    __weak MLHostUDPTrial *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), _queue, ^{
        MLHostUDPTrial *trial = weakSelf;
        if (!trial || !trial->_reader) return;
        trial->_scored = completion;
        trial->_sent = sent;
        trial->_elapsed = elapsed;
        [trial closeReader];
    });
}
- (void)stopWithCompletion:(void (^)(void))completion {
    if (_closed) { if (completion) completion(); return; }
    if (completion) [_closedCallbacks addObject:completion];
    if (_stopping) return;
    _stopping = YES;
    dispatch_async(_queue, ^{ [self closeReader]; });
}
@end
