#import <Foundation/Foundation.h>
#import "../GMAChainStore.h"
#include <stdio.h>

static NSUInteger checks = 0, failures = 0;
static void expect(NSString *label, NSInteger got, NSInteger wanted) {
    checks++;
    if (got != wanted) {
        failures++;
        fprintf(stderr, "%s: got %ld, expected %ld\n", label.UTF8String, (long)got, (long)wanted);
    }
}
static NSDictionary *payload(NSString *identifier) {
    return @{@"gcm.message_id": identifier, @"c": @"shared-campaign"};
}
static NSDictionary *copyPayload(NSDictionary *info) {
    return [[NSDictionary alloc] initWithDictionary:info copyItems:YES];
}
static void begin(GMAChainStore *s, NSDictionary *p, id token, NSInteger action, double now) {
    [s beginWithInfo:p completion:token action:action now:now];
}
static void advance(GMAChainStore *s, NSDictionary *p, id inToken, id outToken, NSInteger action, double now) {
    [s advanceWithInfo:p incomingCompletion:inToken outgoingCompletion:outToken explicitAction:action now:now];
}
static NSInteger consume(GMAChainStore *s, NSDictionary *p, id token, NSInteger action, double now) {
    return [s consumeWithInfo:p completion:token explicitAction:action now:now];
}

int main(void) {
    @autoreleasepool {
        NSDictionary *a = payload(@"fixture-A"), *b = payload(@"fixture-B");
        NSDictionary *aCopy = copyPayload(a), *bCopy = copyPayload(b);
        id ta = [NSObject new], tb = [NSObject new], da = [NSObject new], db = [NSObject new];
        GMAChainStore *s = [GMAChainStore new];

        begin(s,b,tb,0,0); begin(s,a,ta,3,1);
        advance(s,bCopy,nil,db,0,2); expect(@"plain read B never inherits trash",consume(s,bCopy,db,0,3),0);
        advance(s,aCopy,nil,da,0,4); expect(@"original trash preserved",consume(s,aCopy,da,0,5),3);

        for (NSNumber *secondary in @[@1,@3]) {
            s = [GMAChainStore new];
            begin(s,a,ta,1,0); begin(s,b,tb,secondary.integerValue,1);
            advance(s,aCopy,nil,da,0,2); expect(@"first combined request",consume(s,aCopy,da,0,3),1);
            advance(s,bCopy,nil,db,0,4); expect(@"other combined request retained",consume(s,bCopy,db,0,5),secondary.integerValue);
        }

        s = [GMAChainStore new];
        begin(s,a,ta,3,0); begin(s,b,tb,0,1);
        advance(s,aCopy,nil,da,0,2); expect(@"unrelated read does not clear chain",consume(s,aCopy,da,0,3),3);
        advance(s,bCopy,nil,db,0,4); expect(@"second read remains plain",consume(s,bCopy,db,0,5),0);

        s = [GMAChainStore new];
        begin(s,a,ta,1,0); begin(s,b,tb,3,1);
        expect(@"shared campaign ignored in identity",consume(s,aCopy,nil,0,2),1);
        expect(@"other message still independent",consume(s,bCopy,nil,0,3),3);

        NSDictionary *unknownA = @{@"c":@"shared-campaign",@"fixture":@"first"};
        NSDictionary *unknownB = @{@"c":@"shared-campaign",@"fixture":@"second"};
        s = [GMAChainStore new];
        begin(s,unknownA,ta,1,0);
        advance(s,copyPayload(unknownB),nil,db,0,1);
        expect(@"unknown payload cannot inherit chain",consume(s,unknownB,db,0,2),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        expect(@"expired exact payload and token",consume(s,a,ta,0,16),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        advance(s,aCopy,ta,da,0,1);
        expect(@"normal unique archive/trash chain",consume(s,aCopy,da,0,2),3);
        expect(@"duplicate controller callback",consume(s,aCopy,da,0,3),0);

        s = [GMAChainStore new];
        begin(s,a,ta,1,0);
        advance(s,aCopy,ta,da,0,1);
        advance(s,aCopy,ta,db,0,2);
        expect(@"duplicate decryption blocks secondary",consume(s,aCopy,da,0,3),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        NSDictionary *decoded = @{@"fixture":@"decoded"};
        advance(s,decoded,ta,da,0,1);
        expect(@"exact completion identity crosses changed payload",consume(s,copyPayload(decoded),da,0,2),3);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0); advance(s,b,ta,da,0,1);
        expect(@"conflicting FCM ID rejects token match",consume(s,b,da,0,2),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0); begin(s,aCopy,tb,0,1);
        expect(@"duplicate notification identity no secondary A",consume(s,a,ta,0,2),0);
        expect(@"duplicate notification identity no secondary B",consume(s,aCopy,tb,0,3),0);

        s = [GMAChainStore new];
        begin(s,unknownA,ta,3,0); begin(s,unknownA,tb,1,1);
        expect(@"duplicate exact payload blocked",consume(s,unknownA,ta,0,2),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        expect(@"unmatched native read stays plain",consume(s,b,nil,0,1),0);
        expect(@"unmatched native read retains independent chain",consume(s,aCopy,nil,0,2),3);

        s = [GMAChainStore new];
        expect(@"direct explicit controller route",consume(s,a,nil,1,0),1);
        expect(@"direct explicit duplicate",consume(s,aCopy,nil,1,1),0);
        s = [GMAChainStore new];
        advance(s,a,nil,da,3,0);
        expect(@"direct explicit decrypted route",consume(s,aCopy,da,0,1),3);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0); [s disablePendingActions];
        expect(@"master disable invalidates pending chain",consume(s,a,ta,0,1),0);

        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        expect(@"missing data does not steal request",consume(s,nil,nil,0,1),0);
        NSDictionary *bad = (NSDictionary *)@[@"not a dictionary"];
        expect(@"malformed data does not steal request",consume(s,bad,nil,0,2),0);
        expect(@"request still completes",consume(s,a,ta,0,3),3);

        for (id invalid in @[[NSNull null], @{}, @[@"not a dictionary"]]) {
            s = [GMAChainStore new];
            begin(s,a,ta,3,0);
            advance(s,aCopy,ta,da,0,1);
            NSDictionary *invalidTarget = invalid == [NSNull null] ? nil : (NSDictionary *)invalid;
            expect(@"known token without valid target cannot trigger secondary",consume(s,invalidTarget,da,0,2),0);
            expect(@"invalid target consumes request so later callback cannot recover it",consume(s,aCopy,da,0,3),0);
        }

        s = [GMAChainStore new];
        begin(s,a,ta,1,0);
        advance(s,aCopy,ta,da,-3,1);
        expect(@"denied explicit delete cannot inherit pending archive",consume(s,aCopy,da,0,2),0);
        s = [GMAChainStore new];
        begin(s,a,ta,3,0);
        expect(@"denied explicit controller cancels matching pending action",consume(s,a,ta,-3,1),0);
        expect(@"denied explicit cannot recover from duplicate callback",consume(s,aCopy,ta,0,2),0);

        s = [GMAChainStore new];
        expect(@"direct explicit with unique completion",consume(s,unknownA,ta,3,0),3);
        expect(@"copied no-ID duplicate with same completion",consume(s,copyPayload(unknownA),ta,3,1),0);
        expect(@"direct explicit with no token or message ID fails closed",consume(s,unknownB,nil,3,2),0);
        s = [GMAChainStore new];
        expect(@"direct explicit missing target",consume(s,nil,ta,3,0),0);
        expect(@"direct explicit missing target leaves inert token tombstone",consume(s,a,ta,3,1),0);

        fprintf(stdout, "%lu/%lu chain state checks passed\n",(unsigned long)(checks-failures),(unsigned long)checks);
        return failures ? 1 : 0;
    }
}
