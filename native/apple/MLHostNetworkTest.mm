// SPDX-License-Identifier: MIT
#import "MLHostNetworkTest.h"
#import "MLHostProbeSession.h"
#import "MLHostUDPTrial.h"
#import "HttpManager.h"
#import "ServerInfoResponse.h"
#import "TemporaryHost.h"
#import <Network/Network.h>
#import <Security/Security.h>
#include <charconv>
#include <cstdlib>

namespace {
unsigned parseUnsigned(NSString *text, unsigned fallback = 0) {
    const char *begin = text.UTF8String;
    if (!begin || !*begin) return fallback;
    const char *end = begin + strlen(begin);
    unsigned result;
    const auto parsed = std::from_chars(begin, end, result);
    return parsed.ec == std::errc{} && parsed.ptr == end ? result : fallback;
}
ServerInfoResponse *xml(MLHostProbeResult *result) {
    if (result.error || result.response.statusCode != 200 || !result.body.length) return nil;
    NSString *text = [[NSString alloc] initWithData:result.body encoding:NSUTF8StringEncoding];
    text = [text stringByReplacingOccurrencesOfString:@"UTF-16" withString:@"UTF-8" options:NSCaseInsensitiveSearch
                                               range:NSMakeRange(0, text.length)];
    if (!text) return nil;
    ServerInfoResponse *parsed = [ServerInfoResponse new];
    [parsed populateWithData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    return [parsed isStatusOk] ? parsed : nil;
}
BOOL cooldown(NSMutableDictionary<NSString *, NSNumber *> *attempts, NSString *uuid) {
    const double now = NSProcessInfo.processInfo.systemUptime;
    for (NSString *key in attempts.allKeys) if (now - attempts[key].doubleValue >= 60) [attempts removeObjectForKey:key];
    if (attempts[uuid]) return NO;
    attempts[uuid] = @(now);
    return YES;
}
}

@interface MLNetworkTestAuthentication : NSObject <NSURLSessionDelegate>
@property(nonatomic, strong) NSData *pin;
@property(nonatomic, strong) HttpManager *http;
@end
@implementation MLNetworkTestAuthentication
- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
    completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completion {
    if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        SecTrustRef trust = challenge.protectionSpace.serverTrust;
        NSArray *chain = trust ? CFBridgingRelease(SecTrustCopyCertificateChain(trust)) : nil;
        NSData *leaf = chain.count ? CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)chain.firstObject)) : nil;
        if ([leaf isEqualToData:self.pin]) completion(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
        else completion(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    } else {
        [self.http URLSession:session didReceiveChallenge:challenge completionHandler:completion];
    }
}
@end

@implementation MLHostNetworkTest {
    TemporaryHost *_host;
    NSString *_name, *_uuid, *_address, *_udpHost;
    MLHostProbeSession *_session;
    MLHostUDPTrial *_trial;
    void (^_update)(void);
    nw_path_monitor_t _path;
    unsigned _hostCap, _rate, _best, _searches, _confirmations;
    host_link::Score _confirmation;
    NSTimeInterval _downloadAt, _udpAt;
    BOOL _sawPath, _stopped, _started, _downloadPending, _handshake;
}
@synthesize downloadStatus = _downloadStatus, udpStatus = _udpStatus;

- (instancetype)initWithHost:(TemporaryHost *)host update:(void (^)(void))update {
    return [self initWithHost:host configuration:NSURLSessionConfiguration.ephemeralSessionConfiguration update:update];
}
- (instancetype)initWithHost:(TemporaryHost *)host configuration:(NSURLSessionConfiguration *)configuration update:(void (^)(void))update {
    if (!(self = [super init])) return nil;
    if (!host.serverCert.length || !host.uuid.length || !host.activeAddress.length || !host.httpsPort) return nil;
    _host = host;
    _uuid = [host.uuid copy];
    _address = [host.activeAddress copy];
    _name = [Utils addressPortStringToAddress:_address];
    if (!_name.length) return nil;
    _update = [update copy];
    _downloadStatus = _udpStatus = @"Checking host support…";
    MLNetworkTestAuthentication *auth = [MLNetworkTestAuthentication new];
    auth.pin = [host.serverCert copy];
    auth.http = [[HttpManager alloc] initWithAddress:_address httpsPort:host.httpsPort serverCert:auth.pin];
    _session = [[MLHostProbeSession alloc] initWithAuthenticationDelegate:auth
                   configuration:configuration maximumDuration:6];
    return self;
}
- (NSString *)downloadStatus {
    if (_downloadAt && NSProcessInfo.processInfo.systemUptime - _downloadAt >= 30) return @"Measurement is stale.";
    return _downloadStatus;
}
- (NSString *)udpStatus {
    if (_udpAt && NSProcessInfo.processInfo.systemUptime - _udpAt >= 30) return @"Measurement is stale.";
    return _udpStatus;
}
- (NSURLRequest *)request:(NSString *)route host:(NSString *)host parameters:(NSString *)parameters timeout:(double)timeout {
    NSURLComponents *url = [NSURLComponents new];
    url.scheme = @"https";
    url.host = [host containsString:@":"] ? [NSString stringWithFormat:@"[%@]", host] : host;
    url.port = @(_host.httpsPort);
    url.path = route;
    url.percentEncodedQuery = [@"uniqueid=0123456789ABCDEF" stringByAppendingString:parameters];
    return url.URL ? [NSURLRequest requestWithURL:url.URL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout] : nil;
}
- (BOOL)routeCurrent { return [_address isEqualToString:_host.activeAddress]; }
- (void)start {
    if (_started || _stopped) return;
    _started = YES;
    __weak MLHostNetworkTest *weakSelf = self;
    _path = nw_path_monitor_create();
    nw_path_monitor_set_queue(_path, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(_path, ^(nw_path_t path) {
        MLHostNetworkTest *owner = weakSelf;
        if (!owner || owner->_stopped) return;
        if (!owner->_sawPath) { owner->_sawPath = YES; return; }
        [owner routeChanged];
    });
    nw_path_monitor_start(_path);
    BOOL started = [_session request:[self request:@"/serverinfo" host:_name parameters:@"" timeout:4]
                         maximumBytes:65536 retainBody:YES completion:^(MLHostProbeResult *result) { [weakSelf serverInfo:result]; }];
    if (!started) [self serverInfo:nil];
}
- (void)routeChanged {
    _udpHost = nil;
    _downloadAt = _udpAt = 0;
    _downloadStatus = _udpStatus = @"Network changed; reopen this host to test again.";
    if (_update) _update();
    [self stopWithCompletion:nil];
}
- (BOOL)canTestUDP { return !_stopped && [self routeCurrent] && _udpHost.length && !_downloadPending && !_testingUDP; }
- (void)serverInfo:(MLHostProbeResult *)result {
    if (![self routeCurrent]) { [self routeChanged]; return; }
    ServerInfoResponse *info = xml(result);
    const bool paired = [[info getStringTag:TAG_UNIQUE_ID] isEqualToString:_uuid] && parseUnsigned([info getStringTag:TAG_PAIR_STATUS]) == 1;
    const bool idle = paired && parseUnsigned([info getStringTag:TAG_CURRENT_GAME], UINT_MAX) == 0;
    const unsigned size = host_link::download_bytes(idle, parseUnsigned([info getStringTag:@"BandwidthProbeVersion"]),
                                                     parseUnsigned([info getStringTag:@"PyroWaveBandwidthProbeBytes"]));
    if (host_link::udp_supported(idle, parseUnsigned([info getStringTag:@"PyroWaveUdpProbeVersion"]),
                                      parseUnsigned([info getStringTag:@"PyroWaveWireBudgetVersion"]))) {
        NSString *advertised = [info getStringTag:@"PyroWaveUdpHandshakeVersion"];
        unsigned handshake = advertised ? parseUnsigned(advertised, UINT_MAX) : 0;
        if (handshake <= 1) {
            _handshake = handshake == 1;
            _udpHost = [result.remoteAddress copy];
        }
        const unsigned link = parseUnsigned([info getStringTag:@"PyroWaveHostLinkMbps"]);
        _hostCap = link && link < 1000 ? link * 1000 : 1000000;
    }
    NSString *unavailable = !paired ? @"Host could not be verified." : !idle ? @"Available only when the host is idle." : @"Not advertised by this host.";
    _udpStatus = _udpHost ? @"Ready to test." : unavailable;
    _downloadStatus = size ? @"Testing…" : unavailable;
    if (!size) { if (_update) _update(); return; }
    static NSMutableDictionary<NSString *, NSNumber *> *attempts = [NSMutableDictionary new];
    if (!cooldown(attempts, _uuid)) {
        _downloadStatus = @"Recently tested; retry after a minute.";
        if (_update) _update();
        return;
    }
    _downloadPending = YES;
    const bool generic = size == host_link::generic_bytes;
    __weak MLHostNetworkTest *weakSelf = self;
    NSURLRequest *request = [self request:generic ? @"/bandwidth-probe" : @"/pyrowave-bandwidth-probe" host:_name
                              parameters:generic ? @"&bytes=4194304" : @"" timeout:4];
    if (![_session request:request maximumBytes:size retainBody:NO completion:^(MLHostProbeResult *download) {
        [weakSelf downloadComplete:download expected:size];
    }]) [self downloadComplete:nil expected:size];
    else if (_update) _update();
}
- (void)downloadComplete:(MLHostProbeResult *)download expected:(unsigned)expected {
    if (![self routeCurrent]) { [self routeChanged]; return; }
    _downloadPending = NO;
    const NSInteger status = download.response.statusCode;
    const double mbps = !download.error && status == 200 ? host_link::download_mbps(expected, download.receivedBytes, download.duration) : 0;
    if (mbps > 0) {
        _downloadAt = NSProcessInfo.processInfo.systemUptime;
        _downloadStatus = [NSString stringWithFormat:@"%.1f Mbps", mbps];
    }
    else if (status == 409) _downloadStatus = @"Host is busy.";
    else if (status == 429) _downloadStatus = @"Host rate limit; try again later.";
    else _downloadStatus = @"No complete download measurement.";
    if (_update) _update();
}
- (void)testUDPAtKbps:(unsigned)kbps {
    if (![self canTestUDP]) return;
    static NSMutableDictionary<NSString *, NSNumber *> *attempts = [NSMutableDictionary new];
    if (!cooldown(attempts, _uuid)) { [self finishUDP:@"Recently tested; retry after a minute."]; return; }
    if (_hostCap < 5000) { [self finishUDP:@"Host link is below the minimum test rate."]; return; }
    _testingUDP = YES;
    _udpAt = 0;
    _best = _searches = _confirmations = 0;
    _rate = std::clamp(kbps ?: 150000, 5000u, _hostCap);
    [self nextTrial];
}
- (void)nextTrial {
    if (![self routeCurrent]) { [self routeChanged]; return; }
    _udpStatus = [NSString stringWithFormat:_confirmations ? @"Confirming %.1f Mbps…" : @"Testing %.1f Mbps…", _rate / 1000.0];
    if (_update) _update();
    _trial = [[MLHostUDPTrial alloc] initWithNumericAddress:_udpHost kbps:_rate handshake:_handshake];
    if (!_trial) { [self finishUDP:@"Could not open the UDP receiver."]; return; }
    NSString *params = [NSString stringWithFormat:@"&kbps=%u&port=%u&packetsize=%u&token=%@%@", _rate, _trial.port,
                        host_link::packet_size, _trial.token, _handshake ? @"&handshake=1" : @""];
    NSURLRequest *request = [self request:@"/pyrowave-udp-probe" host:_udpHost parameters:params timeout:6];
    __weak MLHostNetworkTest *weakSelf = self;
    __weak MLHostUDPTrial *weakTrial = _trial;
    if (![_session request:request maximumBytes:65536 retainBody:YES headers:^(NSHTTPURLResponse *headers) {
        unsigned sender = parseUnsigned([headers valueForHTTPHeaderField:@"X-PyroWave-Udp-Port"]);
        if (headers.statusCode == 200 && sender >= 1024 && sender <= 65535) [weakTrial beginHandshakeAtPort:(uint16_t)sender];
    } completion:^(MLHostProbeResult *result) { [weakSelf udpReply:result]; }]) [self udpReply:nil];
}
- (void)udpReply:(MLHostProbeResult *)result {
    if (![self routeCurrent]) { [self routeChanged]; return; }
    ServerInfoResponse *reply = xml(result);
    const unsigned expected = parseUnsigned([reply getStringTag:@"expected"]);
    const unsigned sent = parseUnsigned([reply getStringTag:@"sent"], UINT_MAX);
    const char *elapsed = [reply getStringTag:@"elapsedMs"].UTF8String;
    char *end = nullptr;
    const double ms = elapsed ? std::strtod(elapsed, &end) : 0;
    if (!reply || expected != host_link::packet_count(_rate) || sent > expected || !elapsed || end == elapsed || *end || !std::isfinite(ms)) {
        __weak MLHostNetworkTest *weakSelf = self;
        [_trial stopWithCompletion:^{
            MLHostNetworkTest *owner = weakSelf;
            if (!owner || owner->_stopped) return;
            owner->_trial = nil;
            const NSInteger status = result.response.statusCode;
            [owner finishUDP:status == 400 || status == 409 ? @"Host is busy or rejected the test." :
                status == 429 ? @"Host rate limit; try again later." : @"No valid UDP reply; check the host and network."];
        }];
        return;
    }
    __weak MLHostNetworkTest *weakSelf = self;
    [_trial finishWithSent:sent elapsed:ms completion:^(host_link::Score score) { [weakSelf scoreTrial:score]; }];
}
- (void)scoreTrial:(host_link::Score)score {
    _trial = nil;
    if (![self routeCurrent]) { [self routeChanged]; return; }
    if (score.sender_valid && score.loss == 100) { [self finishUDP:@"No UDP test packets arrived."]; return; }
    if (_confirmations) {
        if (!score.passed) { [self finishUDP:@"No rate passed both confirmation runs."]; return; }
        if (_confirmations++ == 1) { _confirmation = score; [self nextTrial]; return; }
        _udpAt = NSProcessInfo.processInfo.systemUptime;
        [self finishUDP:[NSString stringWithFormat:@"%.1f Mbps confirmed · %.3f%% loss · %.2f ms p99 variation",
          _rate / 1000.0, std::max(score.loss, _confirmation.loss), std::max(score.p99_ms, _confirmation.p99_ms)]];
        return;
    }
    ++_searches;
    unsigned next = _rate;
    if (score.passed) {
        _best = _rate;
        next = std::min(_hostCap, _rate + _rate / 4);
    } else if (!_best) {
        next = std::max(5000u, _rate * 4 / 5);
    }
    if (_searches < 4 && next != _rate) { _rate = next; [self nextTrial]; return; }
    if (!_best) { [self finishUDP:@"No passing UDP rate at the rates tested."]; return; }
    _rate = _best;
    _confirmations = 1;
    [self nextTrial];
}
- (void)finishUDP:(NSString *)status {
    _testingUDP = NO;
    _udpStatus = status;
    if (_update) _update();
}
- (void)stopWithCompletion:(void (^)(void))completion {
    _stopped = YES;
    _update = nil;
    if (_path) { nw_path_monitor_cancel(_path); _path = nil; }
    MLHostUDPTrial *trial = _trial;
    [trial stopWithCompletion:nil];
    [_session stopWithCompletion:^{
        if (trial) [trial stopWithCompletion:completion];
        else if (completion) completion();
    }];
}
@end
