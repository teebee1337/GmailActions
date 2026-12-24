// GmailActions by tb
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <stdarg.h>
#import "GMAChainStore.h"

@interface GBTNotificationActionController : NSObject
- (void)handleBackgroundActionWithIdentifier:(NSString *)identifier
                        notificationUserInfo:(NSDictionary *)userInfo
                      fromRemoteNotification:(BOOL)fromRemote
                           completionHandler:(void (^)(void))completionHandler;
@end

@interface HUBUserNotificationsServiceImpl : NSObject
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void(^)(void))completionHandler;
- (void)passDecryptedNotificationToService:(id)service
                          actionIdentifier:(NSString *)actionIdentifier
                          decryptedContent:(UNNotificationContent *)decryptedContent
                         completionHandler:(void (^)(void))completionHandler;
@end

@interface GBTNotificationActionHelperServiceImpl : NSObject
- (NSArray<NSNumber *> *)getActionIdentifiersForNotificationCategoryType:(NSUInteger)categoryType;
- (NSString *)getActionTitleForIdentifier:(NSInteger)identifier;
- (UNNotificationAction *)generateActionWithIdentifier:(NSInteger)identifier;
@end

// Gmail internal notification action IDs (verified on com.google.Gmail 6.0.241006):
//   1 = Archive (background, UNNotificationActionOptionNone)
//   3 = Trash (destructive, UNNotificationActionOptionDestructive)
//   4 = Reply all (foreground)
//   6 = Reply (foreground)
//   10 = Mark as read (background, UNNotificationActionOptionNone)
// Custom action IDs:
//   100 = Mark as Read & Archive (background, UNNotificationActionOptionNone)
//   101 = Mark as Read & Delete (background, UNNotificationActionOptionDestructive)

static NSInteger const kGmailActionArchiveID = 1;
static NSInteger const kGmailActionTrashID = 3;
static NSInteger const kGmailActionReplyAllID = 4;
static NSInteger const kGmailActionReplyID = 6;
static NSInteger const kGmailActionMarkAsReadID = 10;
static NSInteger const kGmailActionMarkAsReadAndArchiveID = 100;
static NSInteger const kGmailActionMarkAsReadAndDeleteID = 101;

static NSString *const kGmailActionArchiveStr = @"1";
static NSString *const kGmailActionTrashStr = @"3";
static NSString *const kGmailActionReplyAllStr = @"4";
static NSString *const kGmailActionReplyStr = @"6";
static NSString *const kGmailActionMarkAsReadStr = @"10";
static NSString *const kGmailActionMarkAsReadAndArchiveStr = @"100";
static NSString *const kGmailActionMarkAsReadAndDeleteStr = @"101";

static NSString *const kMarkAsReadAndArchiveTitle = @"Mark as Read & Archive";
static NSString *const kMarkAsReadAndDeleteTitle = @"Mark as Read & Delete";

// Serialized request-scoped chain state and user preferences.
static GMAChainStore *gPendingChains = nil;
static dispatch_queue_t gPendingActionsQueue = nil;
static dispatch_queue_t gPrefsQueue = nil;

static __weak GBTNotificationActionHelperServiceImpl *gHelperInstance = nil;
static NSMutableDictionary<NSString *, UNNotificationAction *> *gNativeActionsCache = nil;
static NSDictionary *gCachedPrefs = nil;

static void gma_ensureState(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gPendingActionsQueue = dispatch_queue_create("com.tb.gmailactions.pending", DISPATCH_QUEUE_SERIAL);
        gPrefsQueue = dispatch_queue_create("com.tb.gmailactions.prefs", DISPATCH_QUEUE_SERIAL);
        gPendingChains = [GMAChainStore new];
        gNativeActionsCache = [NSMutableDictionary dictionary];
    });
}

static void gma_auditLog(const char *fmt, ...) {
#ifdef DEBUG
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (!docs) return;
    NSString *path = [docs stringByAppendingPathComponent:@"gmail_actions_audit.txt"];
    FILE *fp = fopen([path UTF8String], "a");
    if (!fp) return;
    va_list args;
    va_start(args, fmt);
    vfprintf(fp, fmt, args);
    va_end(args);
    fclose(fp);
#else
    (void)fmt;
#endif
}

#pragma mark - Preferences

static NSDictionary *gma_readPlistAtPath(NSString *path, NSDate **outMtime) {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return nil;
    }
    if (outMtime) {
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        *outMtime = attrs[NSFileModificationDate];
    }
    return dict;
}

static NSUInteger gma_reloadPreferencesLocked(void) {
    NSDate *jbMtime = nil;
    NSDate *mobileMtime = nil;
    NSDictionary *jbDict = gma_readPlistAtPath(@"/var/jb/var/mobile/Library/Preferences/com.tb.gmailactions.plist", &jbMtime);
    NSDictionary *mobileDict = gma_readPlistAtPath(@"/var/mobile/Library/Preferences/com.tb.gmailactions.plist", &mobileMtime);

    NSDictionary *cfDict = nil;
    CFStringRef appID = CFSTR("com.tb.gmailactions");
    CFPreferencesAppSynchronize(appID);
    CFArrayRef keyList = CFPreferencesCopyKeyList(appID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (keyList) {
        CFDictionaryRef rawCfDict = CFPreferencesCopyMultiple(keyList, appID, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (rawCfDict) {
            cfDict = CFBridgingRelease(rawCfDict);
        }
        CFRelease(keyList);
    }

    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    BOOL jbIsNewerThanMobile = (jbDict != nil && mobileDict != nil && jbMtime != nil && mobileMtime != nil &&
                                [jbMtime compare:mobileMtime] == NSOrderedDescending);
    if (jbIsNewerThanMobile) {
        if (cfDict) [merged addEntriesFromDictionary:cfDict];
        if (mobileDict) [merged addEntriesFromDictionary:mobileDict];
        if (jbDict) [merged addEntriesFromDictionary:jbDict];
    } else {
        if (jbDict) [merged addEntriesFromDictionary:jbDict];
        if (mobileDict) [merged addEntriesFromDictionary:mobileDict];
        if (cfDict) [merged addEntriesFromDictionary:cfDict];
    }

    gCachedPrefs = [merged copy];
    return gCachedPrefs.count;
}

static void gma_reloadPreferences(void) {
    gma_ensureState();
    __block NSUInteger count = 0;
    dispatch_sync(gPrefsQueue, ^{
        count = gma_reloadPreferencesLocked();
    });
    gma_auditLog("Loaded preferences (%lu entries)\n", (unsigned long)count);
}

static BOOL gma_isOptionEnabled(NSString *key, BOOL defaultVal) {
    gma_ensureState();
    __block id valObj = nil;
    dispatch_sync(gPrefsQueue, ^{
        if (!gCachedPrefs) {
            gma_reloadPreferencesLocked();
        }
        valObj = gCachedPrefs[key];
    });

    if ([valObj isKindOfClass:[NSNumber class]]) {
        double number = [valObj doubleValue];
        return (number == 0.0 || number == 1.0) ? (BOOL)[valObj boolValue] : defaultVal;
    }
    if ([valObj isKindOfClass:[NSString class]]) {
        NSString *value = [valObj lowercaseString];
        if ([@[@"1", @"true", @"yes"] containsObject:value]) return YES;
        if ([@[@"0", @"false", @"no"] containsObject:value]) return NO;
        return defaultVal;
    }
    if (valObj != nil) return defaultVal;

    // Direct CFPreferences query fallback
    CFStringRef appID = CFSTR("com.tb.gmailactions");
    Boolean keyExists = false;
    Boolean val = CFPreferencesGetAppBooleanValue((__bridge CFStringRef)key, appID, &keyExists);
    if (keyExists) {
        return (BOOL)val;
    }

    return defaultVal;
}

#pragma mark - Native Action Cache & Category Rebuilding

static NSSet<NSString *> *gma_mailCategoryIdentifiers(void) {
    static NSSet<NSString *> *ids = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ids = [NSSet setWithObjects:@"10", @"11", @"12", @"13", nil];
    });
    return ids;
}

static void gma_cacheNativeAction(UNNotificationAction *action) {
    if (!action || action.identifier.length == 0) return;
    gma_ensureState();
    @synchronized (gNativeActionsCache) {
        gNativeActionsCache[action.identifier] = action;
    }
}

static void gma_harvestActionsFromCategories(NSSet<UNNotificationCategory *> *categories) {
    if (!categories) return;
    NSSet<NSString *> *mailIDs = gma_mailCategoryIdentifiers();
    for (UNNotificationCategory *cat in categories) {
        if (![mailIDs containsObject:cat.identifier]) continue;
        for (UNNotificationAction *act in cat.actions) {
            if (act.identifier.length > 0 &&
                ![act.identifier isEqualToString:kGmailActionMarkAsReadAndArchiveStr] &&
                ![act.identifier isEqualToString:kGmailActionMarkAsReadAndDeleteStr]) {
                gma_cacheNativeAction(act);
            }
        }
    }
}

static UNNotificationAction *gma_cachedOrFallbackNativeAction(NSInteger identifier, GBTNotificationActionHelperServiceImpl *helper) {
    gma_ensureState();
    NSString *idStr = [NSString stringWithFormat:@"%ld", (long)identifier];
    UNNotificationAction *cached = nil;
    @synchronized (gNativeActionsCache) {
        cached = gNativeActionsCache[idStr];
    }
    if (cached) {
        return cached;
    }

    NSString *title = nil;
    if (helper && [helper respondsToSelector:@selector(getActionTitleForIdentifier:)]) {
        title = [helper getActionTitleForIdentifier:identifier];
    }

    UNNotificationActionOptions options = UNNotificationActionOptionNone;
    if (identifier == kGmailActionArchiveID) {
        if (title.length == 0) title = @"Archive";
        options = UNNotificationActionOptionNone;
    } else if (identifier == kGmailActionTrashID) {
        if (title.length == 0) title = @"Trash";
        options = UNNotificationActionOptionDestructive;
    } else if (identifier == kGmailActionReplyAllID) {
        if (title.length == 0) title = @"Reply all";
        options = UNNotificationActionOptionForeground;
    } else if (identifier == kGmailActionReplyID) {
        if (title.length == 0) title = @"Reply";
        options = UNNotificationActionOptionForeground;
    } else if (identifier == kGmailActionMarkAsReadID) {
        if (title.length == 0) title = @"Mark as read";
        options = UNNotificationActionOptionNone;
    }

    if (title.length == 0) {
        return nil;
    }

    UNNotificationAction *fallback = [UNNotificationAction actionWithIdentifier:idStr
                                                                        title:title
                                                                      options:options];
    if (fallback) {
        gma_cacheNativeAction(fallback);
    }
    return fallback;
}

static NSArray<NSNumber *> *gma_defaultNativeActionIDsForCategoryType(NSUInteger categoryType) {
    switch (categoryType) {
        case 10:
            return @[@(kGmailActionArchiveID), @(kGmailActionReplyID)];
        case 11:
            return @[@(kGmailActionArchiveID), @(kGmailActionReplyAllID), @(kGmailActionReplyID)];
        case 12:
            return @[@(kGmailActionTrashID), @(kGmailActionReplyID)];
        case 13:
            return @[@(kGmailActionTrashID), @(kGmailActionReplyAllID), @(kGmailActionReplyID)];
        default:
            return @[];
    }
}

static void gma_rebuildAndRegisterCategories(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
        [center getNotificationCategoriesWithCompletionHandler:^(NSSet<UNNotificationCategory *> *existingCategories) {
            if (!existingCategories || existingCategories.count == 0) return;

            gma_harvestActionsFromCategories(existingCategories);

            GBTNotificationActionHelperServiceImpl *helper = gHelperInstance;
            if (!helper) {
                Class helperCls = %c(GBTNotificationActionHelperServiceImpl);
                if (helperCls) {
                    helper = [[helperCls alloc] init];
                }
            }

            NSSet<NSString *> *mailIDs = gma_mailCategoryIdentifiers();
            NSMutableSet<UNNotificationCategory *> *newCategories = [NSMutableSet set];

            for (UNNotificationCategory *cat in existingCategories) {
                if (![mailIDs containsObject:cat.identifier] || !helper) {
                    [newCategories addObject:cat];
                    continue;
                }

                NSUInteger catType = (NSUInteger)[cat.identifier integerValue];
                NSArray<NSNumber *> *actionIDs = [helper getActionIdentifiersForNotificationCategoryType:catType];
                NSMutableArray<UNNotificationAction *> *actions = [NSMutableArray array];
                for (NSNumber *actID in actionIDs) {
                    UNNotificationAction *action = [helper generateActionWithIdentifier:[actID integerValue]];
                    if (action) {
                        [actions addObject:action];
                    }
                }

                NSString *placeholder = [cat respondsToSelector:@selector(hiddenPreviewsBodyPlaceholder)] ? cat.hiddenPreviewsBodyPlaceholder : nil;
                NSString *summaryFormat = [cat respondsToSelector:@selector(categorySummaryFormat)] ? cat.categorySummaryFormat : nil;

                UNNotificationCategory *updatedCat = nil;
                if ([UNNotificationCategory respondsToSelector:@selector(categoryWithIdentifier:actions:intentIdentifiers:hiddenPreviewsBodyPlaceholder:categorySummaryFormat:options:)]) {
                    updatedCat = [UNNotificationCategory categoryWithIdentifier:cat.identifier
                                                                        actions:actions
                                                              intentIdentifiers:cat.intentIdentifiers
                                                  hiddenPreviewsBodyPlaceholder:placeholder
                                                          categorySummaryFormat:summaryFormat
                                                                        options:cat.options];
                } else if ([UNNotificationCategory respondsToSelector:@selector(categoryWithIdentifier:actions:intentIdentifiers:hiddenPreviewsBodyPlaceholder:options:)] && placeholder != nil) {
                    updatedCat = [UNNotificationCategory categoryWithIdentifier:cat.identifier
                                                                        actions:actions
                                                              intentIdentifiers:cat.intentIdentifiers
                                                  hiddenPreviewsBodyPlaceholder:placeholder
                                                                        options:cat.options];
                } else {
                    updatedCat = [UNNotificationCategory categoryWithIdentifier:cat.identifier
                                                                        actions:actions
                                                              intentIdentifiers:cat.intentIdentifiers
                                                                        options:cat.options];
                }
                [newCategories addObject:updatedCat];
            }

            [center setNotificationCategories:newCategories];
            gma_auditLog("Dynamically updated %lu notification categories with UNUserNotificationCenter\n", (unsigned long)newCategories.count);
        }];
    });
}

static void gma_settingsChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    gma_auditLog("Received com.tb.gmailactions/settingschanged notification!\n");
    gma_reloadPreferences();
    if (!gma_isOptionEnabled(@"enabled", YES)) {
        dispatch_sync(gPendingActionsQueue, ^{
            [gPendingChains disablePendingActions];
        });
    }
    gma_rebuildAndRegisterCategories();
}

#pragma mark - State Management

static NSTimeInterval gma_now(void) {
    return [NSProcessInfo processInfo].systemUptime;
}

// Each forwarded completion is a distinct block, allowing exact correlation
// even across decryption when Gmail forwards the same block but changes payloads.
static void (^gma_wrapCompletion(void (^completion)(void)))(void) {
    if (!completion) return nil;
    return [^{ completion(); } copy];
}

static NSInteger gma_secondaryAction(NSString *identifier) {
    if ([identifier isEqualToString:kGmailActionMarkAsReadAndArchiveStr]) return kGmailActionArchiveID;
    if ([identifier isEqualToString:kGmailActionMarkAsReadAndDeleteStr]) return kGmailActionTrashID;
    return 0;
}

static BOOL gma_secondaryAllowed(NSInteger action) {
    if (!gma_isOptionEnabled(@"enabled", YES)) return NO;
    if (action == kGmailActionArchiveID) return gma_isOptionEnabled(@"enableMarkAsReadAndArchive", YES);
    if (action == kGmailActionTrashID) return gma_isOptionEnabled(@"enableMarkAsReadAndDelete", YES);
    return NO;
}

static void gma_schedulePrune(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)), gPendingActionsQueue, ^{
        [gPendingChains pruneAtTime:gma_now()];
    });
}

static void gma_beginChainContext(NSDictionary *info, void (^completion)(void), NSInteger action) {
    gma_ensureState();
    dispatch_sync(gPendingActionsQueue, ^{
        [gPendingChains beginWithInfo:info completion:completion action:action now:gma_now()];
    });
    gma_schedulePrune();
}

static void gma_advanceChainContext(NSDictionary *info, void (^incoming)(void), void (^outgoing)(void), NSInteger action) {
    gma_ensureState();
    dispatch_sync(gPendingActionsQueue, ^{
        [gPendingChains advanceWithInfo:info incomingCompletion:incoming outgoingCompletion:outgoing
                         explicitAction:action now:gma_now()];
    });
    gma_schedulePrune();
}

static NSInteger gma_consumeChainContext(NSDictionary *info, void (^completion)(void), NSInteger explicitAction) {
    gma_ensureState();
    __block NSInteger action = 0;
    dispatch_sync(gPendingActionsQueue, ^{
        action = [gPendingChains consumeWithInfo:info completion:completion explicitAction:explicitAction now:gma_now()];
    });
    gma_schedulePrune();
    return action;
}

static BOOL gma_normalizeResponse(UNNotificationResponse *response) {
    if (!response) return NO;
    @try {
        [response setValue:kGmailActionMarkAsReadStr forKey:@"actionIdentifier"];
    } @catch (NSException *exception) {
        // Older Gmail/iOS combinations require the ivar fallback below.
    }
    if ([response.actionIdentifier isEqualToString:kGmailActionMarkAsReadStr]) return YES;
    @try {
        Ivar ivar = class_getInstanceVariable([UNNotificationResponse class], "_actionIdentifier");
        const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
        if (type && type[0] == '@') object_setIvar(response, ivar, kGmailActionMarkAsReadStr);
    } @catch (NSException *exception) {
        return NO;
    }
    return [response.actionIdentifier isEqualToString:kGmailActionMarkAsReadStr];
}

#pragma mark - 1. Notification Category & Action Registration

%hook GBTNotificationActionHelperServiceImpl

- (id)init {
    id orig = %orig;
    if (orig) {
        gHelperInstance = orig;
    }
    return orig;
}

- (NSArray<NSNumber *> *)getActionIdentifiersForNotificationCategoryType:(NSUInteger)categoryType {
    gHelperInstance = self;
    NSArray<NSNumber *> *orig = %orig;

    // Mail notification categories:
    //   10: Archive + Reply
    //   11: Archive + Reply all + Reply
    //   12: Trash + Reply
    //   13: Trash + Reply all + Reply
    if (categoryType < 10 || categoryType > 13) {
        return orig;
    }

    // Disabled means exactly stock, including nil/empty action arrays.
    if (!gma_isOptionEnabled(@"enabled", YES)) {
        return orig;
    }

    NSArray<NSNumber *> *effectiveOrig = (orig.count > 0) ? orig : gma_defaultNativeActionIDsForCategoryType(categoryType);

    NSMutableArray<NSNumber *> *ordered = [NSMutableArray array];

    // 1. Mark as read (10)
    if (gma_isOptionEnabled(@"enableMarkAsRead", YES)) {
        [ordered addObject:@(kGmailActionMarkAsReadID)];
    }

    // 2. Mark as Read & Archive (100)
    if (gma_isOptionEnabled(@"enableMarkAsReadAndArchive", YES)) {
        [ordered addObject:@(kGmailActionMarkAsReadAndArchiveID)];
    }

    // 3. Mark as Read & Delete (101)
    if (gma_isOptionEnabled(@"enableMarkAsReadAndDelete", YES)) {
        [ordered addObject:@(kGmailActionMarkAsReadAndDeleteID)];
    }

    // 4. Primary action: Archive (1) or Trash (3) based on effectiveOrig / categoryType
    if ([effectiveOrig containsObject:@(kGmailActionArchiveID)]) {
        if (gma_isOptionEnabled(@"enableArchive", YES)) {
            [ordered addObject:@(kGmailActionArchiveID)];
        }
    } else if ([effectiveOrig containsObject:@(kGmailActionTrashID)]) {
        if (gma_isOptionEnabled(@"enableTrash", YES)) {
            [ordered addObject:@(kGmailActionTrashID)];
        }
    } else if (categoryType == 12 || categoryType == 13) {
        if (gma_isOptionEnabled(@"enableTrash", YES)) {
            [ordered addObject:@(kGmailActionTrashID)];
        }
    } else {
        if (gma_isOptionEnabled(@"enableArchive", YES)) {
            [ordered addObject:@(kGmailActionArchiveID)];
        }
    }

    // 5. Secondary actions: Reply all (4) if present, then Reply (6)
    if ([effectiveOrig containsObject:@(kGmailActionReplyAllID)] && gma_isOptionEnabled(@"enableReplyAll", YES)) {
        [ordered addObject:@(kGmailActionReplyAllID)];
    }
    if (gma_isOptionEnabled(@"enableReply", YES)) {
        [ordered addObject:@(kGmailActionReplyID)];
    }

    // Append any other actions from effectiveOrig without duplicates, respecting disabled toggles
    for (NSNumber *act in effectiveOrig) {
        NSInteger val = [act integerValue];
        if (val == kGmailActionArchiveID && !gma_isOptionEnabled(@"enableArchive", YES)) continue;
        if (val == kGmailActionTrashID && !gma_isOptionEnabled(@"enableTrash", YES)) continue;
        if (val == kGmailActionReplyAllID && !gma_isOptionEnabled(@"enableReplyAll", YES)) continue;
        if (val == kGmailActionReplyID && !gma_isOptionEnabled(@"enableReply", YES)) continue;
        if (val == kGmailActionMarkAsReadID && !gma_isOptionEnabled(@"enableMarkAsRead", YES)) continue;

        if (![ordered containsObject:act]) {
            [ordered addObject:act];
        }
    }

    gma_auditLog("Category %lu action IDs after preferences: %s\n", (unsigned long)categoryType, [[ordered description] UTF8String]);

    return [ordered copy];
}

- (NSString *)getActionTitleForIdentifier:(NSInteger)identifier {
    if (!gma_isOptionEnabled(@"enabled", YES)) return %orig;
    if (identifier == kGmailActionMarkAsReadAndArchiveID) {
        return kMarkAsReadAndArchiveTitle;
    }
    if (identifier == kGmailActionMarkAsReadAndDeleteID) {
        return kMarkAsReadAndDeleteTitle;
    }
    return %orig;
}

- (UNNotificationAction *)generateActionWithIdentifier:(NSInteger)identifier {
    gHelperInstance = self;
    if (!gma_isOptionEnabled(@"enabled", YES)) return %orig;
    UNNotificationAction *act = nil;
    if (identifier == kGmailActionMarkAsReadAndArchiveID) {
        act = [UNNotificationAction actionWithIdentifier:kGmailActionMarkAsReadAndArchiveStr
                                                   title:kMarkAsReadAndArchiveTitle
                                                 options:UNNotificationActionOptionNone];
    } else if (identifier == kGmailActionMarkAsReadAndDeleteID) {
        act = [UNNotificationAction actionWithIdentifier:kGmailActionMarkAsReadAndDeleteStr
                                                   title:kMarkAsReadAndDeleteTitle
                                                 options:UNNotificationActionOptionDestructive];
    } else {
        act = %orig;
        if (act && act.identifier.length > 0) {
            gma_cacheNativeAction(act);
        } else {
            act = gma_cachedOrFallbackNativeAction(identifier, self);
        }
    }

    if (act) {
        gma_auditLog("Generated Action ID %ld: identifier='%s' title='%s' options=%lu\n",
                     (long)identifier,
                     [act.identifier UTF8String],
                     [act.title UTF8String],
                     (unsigned long)act.options);
    }
    return act;
}

- (BOOL)canOpenInForegroundForIdentifier:(NSString *)identifier {
    if (gma_secondaryAction(identifier) != 0 ||
        (gma_isOptionEnabled(@"enabled", YES) && [identifier isEqualToString:kGmailActionMarkAsReadStr])) {
        return NO;
    }
    return %orig;
}

- (NSInteger)convertActionIdentifier:(NSString *)identifier {
    // A combined identifier must never convert straight to a destructive
    // native action if it reaches a guard before response normalization.
    if (gma_secondaryAction(identifier) != 0) return kGmailActionMarkAsReadID;
    return %orig;
}

- (void)logMetricsForIdentifier:(NSString *)identifier {
    if (gma_secondaryAction(identifier) != 0) {
        %orig(kGmailActionMarkAsReadStr);
        return;
    }
    %orig;
}

%end

#pragma mark - 2. HUBUserNotificationsServiceImpl Routing & Decryption

%hook HUBUserNotificationsServiceImpl

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    NSString *actionID = [response respondsToSelector:@selector(actionIdentifier)] ? response.actionIdentifier : nil;
    NSDictionary *userInfo = nil;
    if ([response respondsToSelector:@selector(notification)]) {
        UNNotification *notif = response.notification;
        if ([notif respondsToSelector:@selector(request)] &&
            [notif.request respondsToSelector:@selector(content)] &&
            [notif.request.content respondsToSelector:@selector(userInfo)]) {
            userInfo = notif.request.content.userInfo;
        }
    }

    NSInteger chainedID = gma_secondaryAction(actionID);
    BOOL plainRead = [actionID isEqualToString:kGmailActionMarkAsReadStr];
    if (chainedID != 0) {
        // Do not retain a pending secondary action if native validation could
        // see an unsupported custom identifier. Never guess another request.
        if (!gma_normalizeResponse(response)) {
            gma_auditLog("Combined action unavailable: response normalization failed\n");
            if (completionHandler) completionHandler();
            return;
        }
    } else if (!plainRead || !gma_isOptionEnabled(@"enabled", YES)) {
        %orig;
        return;
    }

    // Ordinary native reads are tracked as well: a later response must not
    // inherit the archive/trash requested for another notification.
    void (^wrapped)(void) = gma_wrapCompletion(completionHandler);
    gma_beginChainContext(userInfo, wrapped, gma_secondaryAllowed(chainedID) ? chainedID : 0);
    %orig(center, response, wrapped);
}

- (void)passDecryptedNotificationToService:(id)service
                          actionIdentifier:(NSString *)actionIdentifier
                          decryptedContent:(UNNotificationContent *)decryptedContent
                         completionHandler:(void (^)(void))completionHandler {
    NSDictionary *decUserInfo = (decryptedContent && [decryptedContent respondsToSelector:@selector(userInfo)]) ? decryptedContent.userInfo : nil;
    NSInteger chainedID = gma_secondaryAction(actionIdentifier);
    BOOL plainRead = [actionIdentifier isEqualToString:kGmailActionMarkAsReadStr];
    if (chainedID == 0 && (!plainRead || !gma_isOptionEnabled(@"enabled", YES))) {
        %orig;
        return;
    }

    void (^wrapped)(void) = gma_wrapCompletion(completionHandler);
    NSInteger explicitIntent = gma_secondaryAllowed(chainedID) ? chainedID : -chainedID;
    gma_advanceChainContext(decUserInfo, completionHandler, wrapped, explicitIntent);
    %orig(service, kGmailActionMarkAsReadStr, decryptedContent, wrapped);
}

%end

#pragma mark - 3. Background Execution (Mark as Read Chaining)

%hook GBTNotificationActionController

- (void)handleBackgroundActionWithIdentifier:(NSString *)identifier
                        notificationUserInfo:(NSDictionary *)userInfo
                      fromRemoteNotification:(BOOL)fromRemote
                           completionHandler:(void (^)(void))completionHandler {
    NSInteger explicitAction = gma_secondaryAction(identifier);
    BOOL plainRead = [identifier isEqualToString:kGmailActionMarkAsReadStr];
    if (explicitAction == 0 && (!plainRead || !gma_isOptionEnabled(@"enabled", YES))) {
        %orig;
        return;
    }

    NSInteger explicitIntent = gma_secondaryAllowed(explicitAction) ? explicitAction : -explicitAction;
    NSInteger chainedAction = gma_consumeChainContext(userInfo, completionHandler, explicitIntent);
    if (![userInfo isKindOfClass:[NSDictionary class]] || userInfo.count == 0 || !gma_secondaryAllowed(chainedAction)) {
        chainedAction = 0;
    }

    if (chainedAction != 0) {
        NSString *secondActionStr = (chainedAction == kGmailActionTrashID) ? kGmailActionTrashStr : kGmailActionArchiveStr;

        UIApplication *app = [UIApplication sharedApplication];
        __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
        __block BOOL didTriggerStep2 = NO;
        __block BOOL didFinish = NO;

        void (^finishChain)(void) = ^{
            dispatch_block_t completeBlock = ^{
                if (didFinish) return;
                didFinish = YES;
                if (completionHandler) {
                    completionHandler();
                }
                if (bgTask != UIBackgroundTaskInvalid) {
                    UIBackgroundTaskIdentifier taskToEnd = bgTask;
                    bgTask = UIBackgroundTaskInvalid;
                    [app endBackgroundTask:taskToEnd];
                }
            };
            if ([NSThread isMainThread]) {
                completeBlock();
            } else {
                dispatch_async(dispatch_get_main_queue(), completeBlock);
            }
        };

        bgTask = [app beginBackgroundTaskWithName:@"com.tb.gmailactions.chain" expirationHandler:^{
            gma_auditLog("Background task expired during chained action, finishing safely\n");
            finishChain();
        }];

        // Step 1: Mark as Read (@"10") in background
        void (^afterMarkRead)(void) = ^{
            // Step 2: Dispatch secondary action (Archive or Trash) on next runloop turn after Mark as Read completes
            dispatch_async(dispatch_get_main_queue(), ^{
                if (didTriggerStep2 || didFinish) {
                    return;
                }
                didTriggerStep2 = YES;
                if (!gma_secondaryAllowed(chainedAction)) {
                    finishChain();
                    return;
                }
                if ([self respondsToSelector:@selector(handleBackgroundActionWithIdentifier:notificationUserInfo:fromRemoteNotification:completionHandler:)]) {
                    [self handleBackgroundActionWithIdentifier:secondActionStr
                                          notificationUserInfo:userInfo
                                        fromRemoteNotification:fromRemote
                                             completionHandler:finishChain];
                } else {
                    finishChain();
                }
            });
        };
        %orig(kGmailActionMarkAsReadStr, userInfo, fromRemote, afterMarkRead);
        return;
    }

    // A stale custom button or failed correlation can at most mark as read.
    if (explicitAction != 0) {
        %orig(kGmailActionMarkAsReadStr, userInfo, fromRemote, completionHandler);
        return;
    }
    %orig;
}

%end

#pragma mark - Constructor

%ctor {
    gma_ensureState();
    gma_reloadPreferences();

    %init;

    // Observe PreferenceLoader changes across processes
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        (CFNotificationCallback)gma_settingsChanged,
        CFSTR("com.tb.gmailactions/settingschanged"),
        NULL,
        CFNotificationSuspensionBehaviorCoalesce
    );

    // Sync categories on startup in case preferences were modified while Gmail was closed
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        gma_rebuildAndRegisterCategories();

#ifdef DEBUG
        [[UNUserNotificationCenter currentNotificationCenter] getNotificationCategoriesWithCompletionHandler:^(NSSet<UNNotificationCategory *> *categories) {
            NSSet<NSString *> *mailIDs = gma_mailCategoryIdentifiers();
            gma_auditLog("\n=== Live Registered Notification Categories (%lu) ===\n", (unsigned long)categories.count);
            for (UNNotificationCategory *cat in categories) {
                if ([mailIDs containsObject:cat.identifier]) {
                    gma_auditLog("Category '%s' (options: %lu):\n", [cat.identifier UTF8String], (unsigned long)cat.options);
                    for (UNNotificationAction *act in cat.actions) {
                        gma_auditLog("  - ID: %s | Title: '%s' | Options: %lu\n",
                                     [act.identifier UTF8String],
                                     [act.title UTF8String],
                                     (unsigned long)act.options);
                    }
                }
            }
        }];
#endif
    });
}
