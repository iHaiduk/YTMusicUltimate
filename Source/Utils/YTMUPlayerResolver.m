#import "YTMUPlayerResolver.h"
#import <objc/message.h>
#import <objc/runtime.h>

NSString *const YTMUPlayerTemplateReadyNotification =
    @"YTMUPlayerTemplateReady";

#pragma mark - Logging

static NSMutableArray<NSString *> *gLogLines;

static void YTMULogf(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void YTMULogf(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[YTMU] resolve: %@", line);
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"HH:mm:ss.SSS";
        gLogLines = [NSMutableArray array];
    });
    @synchronized (gLogLines) {
        [gLogLines addObject:[NSString stringWithFormat:@"%@ %@",
                              [formatter stringFromDate:NSDate.date], line]];
        if (gLogLines.count > 80) [gLogLines removeObjectAtIndex:0];
    }
}
#define YTMULog(fmt, ...) YTMULogf(fmt, ##__VA_ARGS__)

static NSError *YTMUResolveError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"YTMUPlayerResolve" code:code
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @""}];
}

#pragma mark - Runtime hook installer

static BOOL YTMUInstallHook(NSString *className, NSString *selectorName,
                            IMP replacement, IMP *originalStorage) {
    Class cls = NSClassFromString(className);
    if (cls == Nil) return NO;
    SEL selector = NSSelectorFromString(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) return NO;
    static NSMutableSet<NSString *> *installed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ installed = [NSMutableSet set]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@", className, selectorName];
    @synchronized (installed) {
        if ([installed containsObject:key]) return YES;
        IMP original = method_getImplementation(method);
        // Publish the original before swizzling: a call landing in
        // between must never see a NULL original and drop playback.
        if (originalStorage) *originalStorage = original;
        if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
            Method direct = class_getInstanceMethod(cls, selector);
            if (direct == NULL) return NO;
            method_setImplementation(direct, replacement);
        }
        [installed addObject:key];
        return YES;
    }
}

#pragma mark - KVC helpers (private protobuf types)

static id YTMUGetValue(id object, NSArray<NSString *> *keys) {
    if (object == nil) return nil;
    for (NSString *key in keys) {
        SEL selector = NSSelectorFromString(key);
        if ([object respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            if (value != nil) return value;
        }
        @try {
            id value = [object valueForKey:key];
            if (value != nil) return value;
        } @catch (__unused NSException *exception) {}
    }
    return nil;
}

static BOOL YTMUSetValue(id object, NSString *key, id value) {
    if (object == nil || key.length == 0) return NO;
    if ([value isKindOfClass:NSNumber.class]) {
        @try { [object setValue:value forKey:key]; return YES; }
        @catch (__unused NSException *exception) { return NO; }
    }
    SEL setter = NSSelectorFromString([NSString stringWithFormat:@"set%@%@:",
        [[key substringToIndex:1] uppercaseString], [key substringFromIndex:1]]);
    if ([object respondsToSelector:setter]) {
        ((void (*)(id, SEL, id))objc_msgSend)(object, setter, value);
        return YES;
    }
    @try { [object setValue:value forKey:key]; return YES; }
    @catch (__unused NSException *exception) { return NO; }
}

static id YTMUCopyObject(id object) {
    return [object respondsToSelector:@selector(copyWithZone:)] ? [object copy] : object;
}

// The proto player request inside whatever the service was handed
// (makePlaybackRequest wraps it in a YTPlaybackRequest).
static id YTMUProtoRequestDepth(id request, NSUInteger depth) {
    if (request == nil || depth > 3) return nil;
    if ([NSStringFromClass([request class]) isEqualToString:@"YTIPlayerRequest"]) {
        return request;
    }
    id inner = YTMUGetValue(request, @[@"protoRequest", @"playerRequest",
        @"request", @"playbackRequest", @"innerRequest", @"wrappedRequest",
        @"playerRequestProto", @"proto"]);
    if (inner != nil && inner != request) {
        id proto = YTMUProtoRequestDepth(inner, depth + 1);
        if (proto != nil) return proto;
    }
    if (YTMUGetValue(request, @[@"videoId"]) != nil) return request;
    // A wrapper whose shape we do not know yet: keep it only if it
    // carries both a context and a settable videoId, so it can never
    // poison resolve/persistence as an unusable template.
    if ([NSStringFromClass([request class]) containsString:@"PlayerRequest"] &&
        YTMUGetValue(request, @[@"context"]) != nil &&
        [request respondsToSelector:NSSelectorFromString(@"setVideoId:")]) {
        return request;
    }
    return nil;
}

static id YTMUProtoRequest(id request) {
    return YTMUProtoRequestDepth(request, 0);
}

static NSString *YTMURequestVideoID(id request) {
    id value = YTMUGetValue(YTMUProtoRequest(request),
                            @[@"videoId", @"videoID", @"videoIdString"]);
    return [value isKindOfClass:NSString.class] ? value : nil;
}

static NSString *YTMUResponseVideoID(id response) {
    if (response == nil) return nil;
    id details = YTMUGetValue(response, @[@"videoDetails"])
        ?: YTMUGetValue(YTMUGetValue(response, @[@"playerData"]), @[@"videoDetails"]);
    id value = YTMUGetValue(details ?: response,
                            @[@"videoId", @"videoID", @"videoIdString"]);
    return [value isKindOfClass:NSString.class] ? value : nil;
}

#pragma mark - Captured state

static IMP gOrigMakePlayerRequest, gOrigMakePlaybackRequest, gOrigMakePrefetch;
static IMP gOrigFactory, gOrigFactoryExtended, gOrigServiceInit;
static IMP gOrigContextShort, gOrigContextMedium, gOrigContextLong;

// All guarded by @synchronized (YTMUPlayerResolver.class).
static id gLastService;
static id gLastRequest;                       // proto request template
static NSMutableSet<NSString *> *gResolvingIDs; // our own requests, never templates
static NSMutableDictionary<NSString *, NSArray *> *gResponses; // id -> @[response, date]
static NSMutableArray<NSString *> *gResponseOrder;
static id gLastContext; // InnerTube context: builds a request pre-playback
static NSMutableDictionary<NSString *, NSNumber *> *gCaptureCounts;
static BOOL gTemplateAnnounced;

static void YTMUEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gResolvingIDs = [NSMutableSet set];
        gResponses = [NSMutableDictionary dictionary];
        gResponseOrder = [NSMutableArray array];
        gCaptureCounts = [NSMutableDictionary dictionary];
    });
}

// First template/context capture wakes a queue waiting on it.
static void YTMUAnnounceTemplateReady(void) {
    @synchronized (YTMUPlayerResolver.class) {
        if (gTemplateAnnounced) return;
        if (gLastRequest == nil && gLastContext == nil) return;
        gTemplateAnnounced = YES;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:YTMUPlayerTemplateReadyNotification
                          object:nil];
    });
}

#pragma mark - Template persistence

static NSURL *YTMURequestSeedURL(void) {
    NSURL *dir = [[[NSFileManager defaultManager]
        URLsForDirectory:NSApplicationSupportDirectory
               inDomains:NSUserDomainMask].firstObject
        URLByAppendingPathComponent:@"YTMusicUltimate" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir
                             withIntermediateDirectories:YES
                                              attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:@"player-request.pb"];
}

static void YTMUPersistRequest(id request) {
    static NSTimeInterval lastWrite;
    NSTimeInterval now = NSDate.date.timeIntervalSinceReferenceDate;
    if (now - lastWrite < 60.0 ||
        ![request respondsToSelector:NSSelectorFromString(@"data")]) return;
    NSData *encoded = ((id (*)(id, SEL))objc_msgSend)(request, NSSelectorFromString(@"data"));
    if (![encoded isKindOfClass:NSData.class] || encoded.length == 0) return;
    lastWrite = now;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [encoded writeToURL:YTMURequestSeedURL() atomically:YES];
    });
}

static void YTMURestoreRequest(void) {
    YTMUEnsureState();
    @synchronized (YTMUPlayerResolver.class) { if (gLastRequest != nil) return; }
    NSData *encoded = [NSData dataWithContentsOfURL:YTMURequestSeedURL()];
    Class cls = NSClassFromString(@"YTIPlayerRequest");
    SEL parse = NSSelectorFromString(@"parseFromData:error:");
    if (encoded.length == 0 || cls == Nil || ![cls respondsToSelector:parse]) return;
    NSError *error = nil;
    id restored = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(cls, parse, encoded, &error);
    if (restored == nil) {
        YTMULog(@"restore failed %@", error.localizedDescription ?: @"unknown");
        return;
    }
    @synchronized (YTMUPlayerResolver.class) {
        if (gLastRequest == nil) gLastRequest = restored;
    }
    YTMULog(@"restored player request bytes=%lu", (unsigned long)encoded.length);
    YTMUAnnounceTemplateReady();
}

#pragma mark - Capture

static void YTMUCaptureService(id receiver, id request, NSString *source) {
    YTMUEnsureState();
    id proto = YTMUProtoRequest(request);
    NSString *videoID = YTMURequestVideoID(request);
    BOOL stored = NO;
    @synchronized (YTMUPlayerResolver.class) {
        gCaptureCounts[source] = @(gCaptureCounts[source].integerValue + 1);
        if (receiver) gLastService = receiver;
        if (proto != nil && !(videoID.length && [gResolvingIDs containsObject:videoID])) {
            gLastRequest = YTMUCopyObject(proto);
            stored = YES;
        }
    }
    if (stored) {
        YTMUPersistRequest(proto);
        YTMUAnnounceTemplateReady();
    }
    static NSUInteger logged;
    if (logged++ < 12) {
        YTMULog(@"capture via %@ video=%@ service=%d class=%@ proto=%d",
                source, videoID ?: @"-", receiver != nil,
                NSStringFromClass([request class]), proto != nil);
    }
}

static void YTMUCaptureFactory(id request) {
    YTMUEnsureState();
    id proto = YTMUProtoRequest(request);
    if (proto == nil) return;
    NSString *videoID = YTMURequestVideoID(request);
    BOOL stored = NO;
    @synchronized (YTMUPlayerResolver.class) {
        gCaptureCounts[@"factory"] =
            @(gCaptureCounts[@"factory"].integerValue + 1);
        if (!(videoID.length && [gResolvingIDs containsObject:videoID])) {
            gLastRequest = YTMUCopyObject(proto);
            stored = YES;
        }
    }
    if (stored) {
        YTMUPersistRequest(proto);
        YTMUAnnounceTemplateReady();
    }
}

static void YTMUCacheResponse(id response) {
    NSString *videoID = YTMUResponseVideoID(response);
    if (videoID.length == 0) return;
    @synchronized (YTMUPlayerResolver.class) {
        if (!gResponses[videoID]) [gResponseOrder addObject:videoID];
        gResponses[videoID] = @[response, NSDate.date];
        while (gResponseOrder.count > 16) {
            [gResponses removeObjectForKey:gResponseOrder.firstObject];
            [gResponseOrder removeObjectAtIndex:0];
        }
    }
}

#pragma mark - Hook bodies

static id YTMUObservedResponseBlock(id responseBlock) {
    if (responseBlock == nil) return nil;
    void (^original)(id, void *) = responseBlock;
    return [^(id playerResponse, void *cacheContext) {
        YTMUCacheResponse(playerResponse);
        original(playerResponse, cacheContext);
    } copy];
}

static void YTMUMakePlayerRequest(id receiver, SEL selector, id request,
                                  id responseBlock, id errorBlock) {
    YTMUCaptureService(receiver, request, @"makePlayerRequest");
    if (gOrigMakePlayerRequest) {
        ((void (*)(id, SEL, id, id, id))gOrigMakePlayerRequest)(
            receiver, selector, request,
            YTMUObservedResponseBlock(responseBlock), errorBlock);
    }
}

static id YTMUMakePlaybackRequest(id receiver, SEL selector, id request,
                                  id responseBlock, id errorBlock) {
    YTMUCaptureService(receiver, request, @"makePlaybackRequest");
    return gOrigMakePlaybackRequest
        ? ((id (*)(id, SEL, id, id, id))gOrigMakePlaybackRequest)(
              receiver, selector, request,
              YTMUObservedResponseBlock(responseBlock), errorBlock)
        : nil;
}

static void YTMUMakePrefetchPlayerRequest(id receiver, SEL selector, id request,
                                          id responseBlock, id errorBlock) {
    YTMUCaptureService(receiver, request, @"makePrefetch");
    if (gOrigMakePrefetch) {
        ((void (*)(id, SEL, id, id, id))gOrigMakePrefetch)(
            receiver, selector, request, responseBlock, errorBlock);
    }
}

static id YTMUFactoryRequest(id receiver, SEL selector, id request, id properties) {
    id result = gOrigFactory
        ? ((id (*)(id, SEL, id, id))gOrigFactory)(receiver, selector, request, properties)
        : nil;
    YTMUCaptureFactory(request);
    return result;
}

static id YTMUFactoryRequestExtended(id receiver, SEL selector, id request,
                                     id properties, BOOL relaxation,
                                     id cacheToken, BOOL skipCache) {
    id result = gOrigFactoryExtended
        ? ((id (*)(id, SEL, id, id, BOOL, id, BOOL))gOrigFactoryExtended)(
              receiver, selector, request, properties, relaxation, cacheToken, skipCache)
        : nil;
    YTMUCaptureFactory(request);
    return result;
}

static id YTMUPlayerServiceInit(id receiver, SEL selector) {
    id result = gOrigServiceInit
        ? ((id (*)(id, SEL))gOrigServiceInit)(receiver, selector) : receiver;
    if (result) {
        YTMUEnsureState();
        @synchronized (YTMUPlayerResolver.class) {
            if (gLastService == nil) gLastService = result;
        }
        YTMUAnnounceTemplateReady();
    }
    return result;
}

static void YTMUCaptureContext(id context) {
    if (context == nil) return;
    YTMUEnsureState();
    BOOL first = NO;
    @synchronized (YTMUPlayerResolver.class) {
        first = gLastContext == nil;
        gLastContext = context;
        if (first) gCaptureCounts[@"context"] = @1;
    }
    if (first) YTMULog(@"capture via context class=%@",
                       NSStringFromClass([context class]));
    YTMUAnnounceTemplateReady();
}

static id YTMUContextShort(id receiver, SEL selector, id pageID,
                           BOOL incognito, int criticality, id tracking,
                           BOOL sendIdentifier, long long serviceType) {
    id result = gOrigContextShort
        ? ((id (*)(id, SEL, id, BOOL, int, id, BOOL, long long))
           gOrigContextShort)(receiver, selector, pageID, incognito,
                              criticality, tracking, sendIdentifier,
                              serviceType)
        : nil;
    YTMUCaptureContext(result);
    return result;
}

static id YTMUContextMedium(id receiver, SEL selector, id pageID,
                            BOOL incognito, int criticality, id tracking,
                            BOOL sendIdentifier, id nonce, id jars,
                            id attestation, long long serviceType) {
    id result = gOrigContextMedium
        ? ((id (*)(id, SEL, id, BOOL, int, id, BOOL, id, id, id, long long))
           gOrigContextMedium)(receiver, selector, pageID, incognito,
                               criticality, tracking, sendIdentifier, nonce,
                               jars, attestation, serviceType)
        : nil;
    YTMUCaptureContext(result);
    return result;
}

static id YTMUContextLong(id receiver, SEL selector, id pageID,
                          BOOL incognito, int criticality, id tracking,
                          BOOL sendIdentifier, id nonce, id jars,
                          id attestation, id reauth, long long serviceType,
                          BOOL isPrefetch) {
    id result = gOrigContextLong
        ? ((id (*)(id, SEL, id, BOOL, int, id, BOOL, id, id, id, id,
                   long long, BOOL))gOrigContextLong)(
              receiver, selector, pageID, incognito, criticality, tracking,
              sendIdentifier, nonce, jars, attestation, reauth, serviceType,
              isPrefetch)
        : nil;
    YTMUCaptureContext(result);
    return result;
}

#pragma mark - Hook installation

static NSInteger gHookAttempts;

static void YTMUInstallPlayerHooks(void) {
    YTMUEnsureState();
    BOOL init = YTMUInstallHook(@"YTPlayerService", @"init",
                                (IMP)YTMUPlayerServiceInit, &gOrigServiceInit);
    BOOL service = YTMUInstallHook(@"YTPlayerService",
        @"makePlayerRequest:responseBlock:errorBlock:",
        (IMP)YTMUMakePlayerRequest, &gOrigMakePlayerRequest);
    BOOL playback = YTMUInstallHook(@"YTPlayerService",
        @"makePlaybackRequest:responseBlock:errorBlock:",
        (IMP)YTMUMakePlaybackRequest, &gOrigMakePlaybackRequest);
    BOOL prefetch = YTMUInstallHook(@"YTPlayerService",
        @"makePrefetchPlayerRequest:responseBlock:errorBlock:",
        (IMP)YTMUMakePrefetchPlayerRequest, &gOrigMakePrefetch);
    BOOL factory = YTMUInstallHook(@"YTPlayerRequestFactoryImpl",
        @"requestForPlayerWithPlayerRequest:URLRequestProperties:",
        (IMP)YTMUFactoryRequest, &gOrigFactory);
    BOOL extended = YTMUInstallHook(@"YTPlayerRequestFactoryImpl",
        @"requestForPlayerWithPlayerRequest:URLRequestProperties:enablePlayerResponseCacheKeyRelaxation:playerResponseCacheToken:skipInnertubeCacheLookup:",
        (IMP)YTMUFactoryRequestExtended, &gOrigFactoryExtended);
    // InnerTube context factory (same capture as YouMod): any browse /
    // search request yields a context, from which a player request can
    // be built before anything has played in this install.
    BOOL contextShort = YTMUInstallHook(
        @"YTAccountScopedInnerTubeContextFactoryImpl",
        @"contextWithPageID:isIncognitoActive:criticality:clickTrackingInfo:sendDeviceIdentifier:serviceType:",
        (IMP)YTMUContextShort, &gOrigContextShort);
    BOOL contextMedium = YTMUInstallHook(
        @"YTAccountScopedInnerTubeContextFactoryImpl",
        @"contextWithPageID:isIncognitoActive:criticality:clickTrackingInfo:sendDeviceIdentifier:clientScreenNonce:consistencyTokenJars:attestationResponseData:serviceType:",
        (IMP)YTMUContextMedium, &gOrigContextMedium);
    BOOL contextLong = YTMUInstallHook(
        @"YTAccountScopedInnerTubeContextFactoryImpl",
        @"contextWithPageID:isIncognitoActive:criticality:clickTrackingInfo:sendDeviceIdentifier:clientScreenNonce:consistencyTokenJars:attestationResponseData:reauthProofToken:serviceType:isPrefetch:",
        (IMP)YTMUContextLong, &gOrigContextLong);
    BOOL context = contextShort || contextMedium || contextLong;
    if (init && service && playback && prefetch && factory && extended &&
        context) {
        YTMULog(@"player path hooked");
        YTMUAnnounceTemplateReady();
        return;
    }
    if (++gHookAttempts >= 30) {
        YTMULog(@"player path unavailable init=%d service=%d playback=%d "
                @"prefetch=%d factory=%d extended=%d context=%d/%d/%d",
                init, service, playback, prefetch, factory, extended,
                contextShort, contextMedium, contextLong);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{ YTMUInstallPlayerHooks(); });
}

#pragma mark - Resolve

// A copy of `source` aimed at `videoID`, playlist/page context removed.
static id YTMURetargetedRequest(id source, NSString *videoID) {
    id request = YTMUCopyObject(source);
    if (!YTMUSetValue(request, @"videoId", videoID)) return nil;
    YTMUSetValue(request, @"playlistId", @"");
    YTMUSetValue(request, @"params", @"");
    YTMUSetValue(request, @"playlistIndex", @0);
    id contentPlayback = YTMUGetValue(
        YTMUGetValue(request, @[@"playbackContext"]), @[@"contentPlaybackContext"]);
    YTMUSetValue(contentPlayback, @"currentURL", @"");
    YTMUSetValue(contentPlayback, @"referer", @"");
    // makePlayerRequest silently drops prefetch requests (no factory
    // call, no callbacks); the template is often a next-track prefetch.
    id requestInfo = YTMUGetValue(YTMUGetValue(request, @[@"context"]), @[@"request"]);
    BOOL wasPrefetch = NO;
    @try { wasPrefetch = [[requestInfo valueForKey:@"isPrefetch"] boolValue]; }
    @catch (__unused NSException *exception) {}
    if (wasPrefetch) YTMUSetValue(requestInfo, @"isPrefetch", @NO);
    YTMULog(@"retargeted video=%@ templatePrefetch=%d", videoID, wasPrefetch);
    return request;
}

static id YTMUServiceForResolve(void) {
    id service;
    @synchronized (YTMUPlayerResolver.class) { service = gLastService; }
    if (service) return service;
    Class cls = NSClassFromString(@"YTPlayerService");
    if (cls == Nil) return nil;
    @try { service = [[cls alloc] init]; }
    @catch (__unused NSException *exception) { service = nil; }
    YTMULog(@"constructed player service=%d", service != nil);
    if (service) {
        @synchronized (YTMUPlayerResolver.class) {
            if (gLastService == nil) gLastService = service;
        }
    }
    return service;
}

@implementation YTMUPlayerResolver

+ (void)load {
    // Synchronous, like YouMod's %ctor: dispatching to the main queue
    // let the app's first playback/context requests slip past before
    // the hooks existed, so no template was ever captured.
    YTMUInstallPlayerHooks();
    dispatch_async(dispatch_get_main_queue(), ^{ YTMURestoreRequest(); });
}

+ (NSString *)recentLog {
    if (!gLogLines) return @"";
    @synchronized (gLogLines) {
        return [gLogLines componentsJoinedByString:@"\n"];
    }
}

+ (void)invalidateVideoID:(NSString *)videoID {
    if (videoID.length == 0) return;
    YTMUEnsureState();
    @synchronized (YTMUPlayerResolver.class) {
        [gResponses removeObjectForKey:videoID];
        [gResponseOrder removeObject:videoID];
    }
}

+ (BOOL)templateReady {
    YTMURestoreRequest();
    @synchronized (YTMUPlayerResolver.class) {
        if (gLastRequest == nil && gLastContext == nil) return NO;
        if (gLastService != nil) return YES;
    }
    return NSClassFromString(@"YTPlayerService") != Nil &&
           gOrigMakePlayerRequest != NULL;
}

+ (BOOL)isTemplateMissingError:(NSError *)error {
    return [error.domain isEqualToString:@"YTMUPlayerResolve"] &&
           error.code == 1002;
}

+ (void)resolveVideoID:(NSString *)videoID
            completion:(void (^)(id, NSError *))completion {
    YTMUEnsureState();
    __block BOOL delivered = NO;
    NSObject *deliverLock = [NSObject new];
    void (^done)(id, NSError *) = ^(id response, NSError *error) {
        @synchronized (deliverLock) { if (delivered) return; delivered = YES; }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(response, error); });
    };
    if (videoID.length == 0) {
        done(nil, YTMUResolveError(1, @"resolve: no videoID"));
        return;
    }
    YTMURestoreRequest();
    id cached, service, source;
    @synchronized (YTMUPlayerResolver.class) {
        NSArray *entry = gResponses[videoID];
        // Signed manifest URLs expire; a stale cached response would
        // make every re-resolve hand back the same dead URL.
        if (entry && [entry[1] timeIntervalSinceNow] > -600) cached = entry[0];
        else if (entry) {
            [gResponses removeObjectForKey:videoID];
            [gResponseOrder removeObject:videoID];
        }
        service = gLastService;
        source = gLastRequest;
    }
    if (cached) {
        YTMULog(@"cached video=%@", videoID);
        done(cached, nil);
        return;
    }
    if (source == nil) {
        // No playback captured yet: build the request from a captured
        // InnerTube context (browse/search already produced one when
        // the user opened the playlist), like YouMod does.
        id context;
        @synchronized (YTMUPlayerResolver.class) { context = gLastContext; }
        id built = context ? [NSClassFromString(@"YTIPlayerRequest") new] : nil;
        if (built && YTMUSetValue(built, @"context", YTMUCopyObject(context))) {
            source = built;
            YTMULog(@"built player request from captured context");
        }
    }
    if (service == nil) service = YTMUServiceForResolve();
    if (service == nil || source == nil || gOrigMakePlayerRequest == NULL) {
        NSDictionary *counts;
        @synchronized (YTMUPlayerResolver.class) {
            counts = [gCaptureCounts copy];
        }
        YTMULog(@"no player template service=%d request=%d hooked=%d caps=%@",
                service != nil, source != nil,
                gOrigMakePlayerRequest != NULL, counts);
        // Re-arm the announcement: readiness is a conjunction
        // (template/context + service + hook), so a later capture of
        // the missing piece must wake the waiting queue again.
        @synchronized (YTMUPlayerResolver.class) {
            gTemplateAnnounced = NO;
        }
        done(nil, YTMUResolveError(1002,
            @"Play any track for a second, then retry"));
        return;
    }
    id request = YTMURetargetedRequest(source, videoID);
    if (request == nil) {
        done(nil, YTMUResolveError(3, @"resolve: request retarget failed"));
        return;
    }
    @synchronized (YTMUPlayerResolver.class) { [gResolvingIDs addObject:videoID]; }
    YTMULog(@"request video=%@", videoID);
    dispatch_async(dispatch_get_main_queue(), ^{
        void (^onResponse)(id, id) = ^(id response, __unused id cacheContext) {
            @synchronized (YTMUPlayerResolver.class) {
                [gResolvingIDs removeObject:videoID];
            }
            id streaming = YTMUGetValue(response, @[@"streamingData"])
                ?: YTMUGetValue(YTMUGetValue(response, @[@"playerData"]),
                                @[@"streamingData"]);
            YTMULog(@"response video=%@ resolved=%@ streaming=%d", videoID,
                    YTMUResponseVideoID(response) ?: @"none", streaming != nil);
            if (response == nil) {
                done(nil, YTMUResolveError(4, @"resolve: empty player response"));
                return;
            }
            YTMUCacheResponse(response);
            done(response, nil);
        };
        void (^onError)(NSError *) = ^(NSError *error) {
            @synchronized (YTMUPlayerResolver.class) {
                [gResolvingIDs removeObject:videoID];
            }
            YTMULog(@"error video=%@ %@", videoID,
                    error.localizedDescription ?: @"unknown");
            done(nil, YTMUResolveError(error.code ?: 5, [NSString stringWithFormat:
                @"resolve: %@", error.localizedDescription ?: @"player request failed"]));
        };
        @try {
            ((void (*)(id, SEL, id, id, id))gOrigMakePlayerRequest)(
                service, NSSelectorFromString(@"makePlayerRequest:responseBlock:errorBlock:"),
                request, onResponse, onError);
        } @catch (NSException *exception) {
            // A freshly constructed service without dependencies must
            // fail the resolve, not crash the app.
            @synchronized (YTMUPlayerResolver.class) {
                [gResolvingIDs removeObject:videoID];
                if (gLastService == service) gLastService = nil;
            }
            YTMULog(@"service exception video=%@ %@", videoID, exception.reason);
            done(nil, YTMUResolveError(6, [NSString stringWithFormat:
                @"resolve: player service exception %@", exception.reason ?: @""]));
        }
    });
    // The service can drop a request without answering; never hang.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @synchronized (deliverLock) { if (delivered) return; }
        @synchronized (YTMUPlayerResolver.class) {
            [gResolvingIDs removeObject:videoID];
        }
        YTMULog(@"timeout video=%@", videoID);
        done(nil, YTMUResolveError(8, @"resolve: player service timeout"));
    });
}

@end
