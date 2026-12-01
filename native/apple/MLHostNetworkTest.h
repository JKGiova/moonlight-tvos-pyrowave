// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#import "MLHostMonitorBarrier.h"
@class TemporaryHost;

// Main-thread lifecycle; measurements are scoped to this host visit and route.
@interface MLHostNetworkTest : NSObject <MLHostMonitorStopping>
@property(nonatomic, readonly) NSString *downloadStatus;
@property(nonatomic, readonly) NSString *udpStatus;
@property(nonatomic, readonly) BOOL canTestUDP;
@property(nonatomic, readonly) BOOL testingUDP;
- (instancetype)initWithHost:(TemporaryHost *)host update:(void (^)(void))update;
- (void)start;
- (void)testUDPAtKbps:(unsigned)kbps;
@end
