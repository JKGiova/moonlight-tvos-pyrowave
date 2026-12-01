// SPDX-License-Identifier: MIT
#import <Foundation/Foundation.h>
#include "host_link_test.hpp"

@interface MLHostUDPTrial : NSObject
@property(nonatomic, readonly) uint16_t port;
@property(nonatomic, readonly) NSString *token;
- (instancetype)initWithNumericAddress:(NSString *)address kbps:(unsigned)kbps handshake:(BOOL)handshake;
- (void)beginHandshakeAtPort:(uint16_t)port;
- (void)finishWithSent:(unsigned)sent elapsed:(double)elapsed completion:(void (^)(host_link::Score))completion;
// Completion follows socket closure and any pending score computation.
- (void)stopWithCompletion:(void (^)(void))completion;
@end
