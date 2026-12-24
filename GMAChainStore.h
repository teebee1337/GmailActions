#import <Foundation/Foundation.h>

// Call only from the serialized pending-action queue. Times use system uptime.
// Begin/advance outgoing completions must be unique wrappers owned by the request.
// A negative explicitAction is a denied custom intent, never a native read.
@interface GMAChainStore : NSObject
- (void)beginWithInfo:(NSDictionary *)info completion:(id)completion action:(NSInteger)action now:(NSTimeInterval)now;
- (void)advanceWithInfo:(NSDictionary *)info incomingCompletion:(id)incoming outgoingCompletion:(id)outgoing
         explicitAction:(NSInteger)action now:(NSTimeInterval)now;
- (NSInteger)consumeWithInfo:(NSDictionary *)info completion:(id)completion explicitAction:(NSInteger)action now:(NSTimeInterval)now;
- (void)pruneAtTime:(NSTimeInterval)now;
- (void)disablePendingActions;
@end
