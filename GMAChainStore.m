#import "GMAChainStore.h"

static NSTimeInterval const kGMAChainLifetime = 15.0;

typedef NS_ENUM(NSUInteger, GMAChainPhase) {
    GMAChainPhaseResponse,
    GMAChainPhaseDecrypted,
    GMAChainPhaseConsumed,
};

@interface GMAChainRequest : NSObject
@property(nonatomic) NSInteger action;
@property(nonatomic) NSTimeInterval created;
@property(nonatomic) GMAChainPhase phase;
@property(nonatomic, strong) NSDictionary *responseInfo;
@property(nonatomic, strong) NSDictionary *decryptedInfo;
@property(nonatomic, strong) id responseCompletion;
@property(nonatomic, strong) id decryptedCompletion;
@property(nonatomic, copy) NSString *notificationID;
@end
@implementation GMAChainRequest
@end

// FCM assigns a message ID per delivered notification. Do not guess using
// campaign, account, thread IDs, or payload descriptions (which can collide).
static NSString *gma_notificationID(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    id value = info[@"gcm.message_id"];
    return [value isKindOfClass:[NSString class]] && [value length] > 0 ? value : nil;
}

static BOOL gma_isExactInfo(NSDictionary *info, NSDictionary *stored) {
    return info && info == stored && [info isKindOfClass:[NSDictionary class]] &&
           ![info isKindOfClass:[NSMutableDictionary class]] && info.count > 0;
}

@implementation GMAChainStore {
    NSMutableArray<GMAChainRequest *> *_requests;
}

- (instancetype)init {
    self = [super init];
    if (self) _requests = [NSMutableArray array];
    return self;
}

- (void)pruneAtTime:(NSTimeInterval)now {
    NSIndexSet *expired = [_requests indexesOfObjectsPassingTest:^BOOL(GMAChainRequest *request, NSUInteger index, BOOL *stop) {
        (void)index;
        (void)stop;
        return now - request.created >= kGMAChainLifetime;
    }];
    [_requests removeObjectsAtIndexes:expired];
}

- (void)disablePendingActions {
    for (GMAChainRequest *request in _requests) request.action = 0;
}

- (NSArray<GMAChainRequest *> *)matchesForInfo:(NSDictionary *)info completion:(id)completion {
    NSString *notificationID = gma_notificationID(info);
    NSMutableArray<GMAChainRequest *> *matches = [NSMutableArray array];
    for (GMAChainRequest *request in _requests) {
        BOOL tokenMatch = completion && (completion == request.responseCompletion || completion == request.decryptedCompletion);
        BOOL infoMatch = gma_isExactInfo(info, request.responseInfo) || gma_isExactInfo(info, request.decryptedInfo);
        BOOL idMatch = notificationID && [notificationID isEqualToString:request.notificationID];
        if (!tokenMatch && !infoMatch && !idMatch) continue;

        // Conflicting IDs are never safe, even if native code reused an object.
        if (notificationID && request.notificationID && !idMatch) request.action = 0;
        [matches addObject:request];
    }
    if (matches.count > 1) {
        // Keep inert records until expiry so a later callback cannot turn an
        // ambiguous identity back into a unique match by consuming one of them.
        for (GMAChainRequest *request in matches) request.action = 0;
    }
    return matches;
}

- (GMAChainRequest *)newRequestWithInfo:(NSDictionary *)info completion:(id)completion
                                action:(NSInteger)action phase:(GMAChainPhase)phase now:(NSTimeInterval)now {
    GMAChainRequest *request = [GMAChainRequest new];
    request.created = now;
    request.action = action;
    request.phase = phase;
    request.notificationID = gma_notificationID(info);
    if (phase == GMAChainPhaseResponse) {
        request.responseInfo = info;
        request.responseCompletion = completion;
    } else {
        request.decryptedInfo = info;
        request.decryptedCompletion = completion;
    }
    [_requests addObject:request];
    return request;
}

- (void)beginWithInfo:(NSDictionary *)info completion:(id)completion action:(NSInteger)action now:(NSTimeInterval)now {
    [self pruneAtTime:now];
    NSArray<GMAChainRequest *> *matches = [self matchesForInfo:info completion:completion];
    // A second response with the same identity may be a different user action.
    // Never let one response's secondary action attach to another.
    if (matches.count > 0) {
        for (GMAChainRequest *request in matches) request.action = 0;
        action = 0;
    }
    [self newRequestWithInfo:info completion:completion action:action phase:GMAChainPhaseResponse now:now];
}

- (void)advanceWithInfo:(NSDictionary *)info incomingCompletion:(id)incoming outgoingCompletion:(id)outgoing
         explicitAction:(NSInteger)action now:(NSTimeInterval)now {
    [self pruneAtTime:now];
    NSArray<GMAChainRequest *> *matches = [self matchesForInfo:info completion:incoming];
    GMAChainRequest *request = matches.count == 1 ? matches.firstObject : nil;
    if (request && request.phase == GMAChainPhaseResponse) {
        if (action < 0 || (action > 0 && request.action != action)) request.action = 0;
        request.decryptedInfo = info;
        request.decryptedCompletion = outgoing;
        if (!request.notificationID) request.notificationID = gma_notificationID(info);
        request.phase = GMAChainPhaseDecrypted;
        return;
    }

    if (matches.count > 0) {
        // Duplicate or ambiguous decrypted callbacks must never start another chain.
        for (GMAChainRequest *match in matches) match.action = 0;
        action = 0;
    }
    // An unmatched native read is just a read. An explicit custom identifier
    // can itself establish a request at this boundary.
    [self newRequestWithInfo:info completion:outgoing action:MAX(action, 0) phase:GMAChainPhaseDecrypted now:now];
}

- (NSInteger)consumeWithInfo:(NSDictionary *)info completion:(id)completion explicitAction:(NSInteger)action now:(NSTimeInterval)now {
    [self pruneAtTime:now];
    NSArray<GMAChainRequest *> *matches = [self matchesForInfo:info completion:completion];
    GMAChainRequest *request = matches.count == 1 ? matches.firstObject : nil;
    BOOL hasTarget = [info isKindOfClass:[NSDictionary class]] && info.count > 0;
    if (request) {
        NSInteger result = request.action;
        if (!hasTarget || request.phase == GMAChainPhaseConsumed || action < 0 || (action > 0 && result != action)) result = 0;
        request.action = 0;
        request.phase = GMAChainPhaseConsumed;
        return result;
    }
    if (matches.count > 0) return 0;

    // A direct custom controller invocation carries its own intent. Record a
    // consumed tombstone to reject duplicate callbacks for the same identity.
    if (action != 0 && (completion || gma_notificationID(info))) {
        [self newRequestWithInfo:info completion:completion action:0 phase:GMAChainPhaseConsumed now:now];
        return hasTarget ? MAX(action, 0) : 0;
    }
    return 0;
}
@end
