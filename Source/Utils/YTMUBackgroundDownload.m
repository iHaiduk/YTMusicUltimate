#import "YTMUBackgroundDownload.h"
#import "YTMUPlaylistDownload.h"
#import "YTMUPlayerResolver.h"
#import "YTMUPrefs.h"
#import "YTMUDownloadBanner.h"
#import "../Headers/Localization.h"
#import "MobileFFmpeg/MobileFFmpeg.h"
#import "MobileFFmpeg/MobileFFmpegConfig.h"
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

static NSString *const YTMUBackgroundSessionID = @"com.ytmusicultimate.background-downloads";
NSString *const YTMUDownloadQueueChangedNotification = @"YTMUDownloadQueueChanged";
NSString *const YTMUDownloadJobFinishedNotification = @"YTMUDownloadJobFinished";
NSString *const YTMUDownloadJobRetriedNotification = @"YTMUDownloadJobRetried";

NSLock *YTMUFFmpegLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

static NSString *YTMUShellEscaped(NSString *value) {
    NSString *clean = [[value stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                       stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return [clean stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
}

NSString *YTMUFFmpegMetadataArgumentsEx(NSString *title, NSString *artist, NSString *album,
                                        NSInteger year, NSInteger trackNumber) {
    NSMutableString *args = [NSMutableString string];
    if (title.length > 0) [args appendFormat:@"-metadata title='%@' ", YTMUShellEscaped(title)];
    if (artist.length > 0) {
        [args appendFormat:@"-metadata artist='%@' -metadata album_artist='%@' ",
         YTMUShellEscaped(artist), YTMUShellEscaped(artist)];
    }
    if (album.length > 0) [args appendFormat:@"-metadata album='%@' ", YTMUShellEscaped(album)];
    if (year > 0) [args appendFormat:@"-metadata date='%ld' ", (long)year];
    if (trackNumber > 0) [args appendFormat:@"-metadata track='%ld' ", (long)trackNumber];
    return args;
}

NSString *YTMUFFmpegMetadataArguments(NSString *title, NSString *artist, NSString *album) {
    return YTMUFFmpegMetadataArgumentsEx(title, artist, album, 0, 0);
}

// taskDescription is "base64(jobID)|generation|index": jobIDs can
// contain "|" (author - title fallback) and stale tasks from a previous
// incarnation of the same job must not write into the new one.
static NSString *YTMUEncodeJobID(NSString *jobID) {
    return [[jobID dataUsingEncoding:NSUTF8StringEncoding]
            base64EncodedStringWithOptions:0];
}
static NSString *YTMUDecodeJobID(NSString *encoded) {
    NSData *data = [[NSData alloc] initWithBase64EncodedString:encoded options:0];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

@interface YTMUBackgroundDownloadManager () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *jobs; // persisted queue, main thread only
@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(void)> *fallbacks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *retries;
@property (nonatomic, strong) NSMutableArray<void (^)(void)> *backgroundCompletionHandlers;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *owners;
@property (nonatomic, strong) NSMutableSet<NSString *> *reconciling;
@property (nonatomic) NSTimeInterval lastBannerUpdate;
@property (nonatomic) BOOL muxing;
@property (nonatomic, strong) NSMutableSet<NSString *> *preparing;
@property (nonatomic) BOOL queuePaused;
@property (nonatomic, strong) NSMutableSet<NSString *> *templateBannerShown;
- (void)updateBannerForJob:(NSDictionary *)job;
- (void)postJobFinished:(NSDictionary *)job result:(NSString *)result;
- (BOOL)isBatchJob:(NSDictionary *)job;
@end

@implementation YTMUBackgroundDownloadManager

+ (void)load {
    // Resume after relaunch (including a background-session relaunch,
    // where the app starts in the background to deliver events).
    // Synchronous: UIKit may deliver handleEventsForBackgroundURLSession
    // during launch, before the main queue drains.
    [[self sharedManager] installAppDelegateHook];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[self sharedManager] resumePendingJobs];
    });
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        [[self sharedManager] installAppDelegateHook];
        [[self sharedManager] resumePendingJobs];
    }];
}

+ (instancetype)sharedManager {
    static YTMUBackgroundDownloadManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [[self alloc] init]; });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _jobs = [NSMutableArray array];
        _fallbacks = [NSMutableDictionary dictionary];
        _retries = [NSMutableDictionary dictionary];
        _preparing = [NSMutableSet set];
        _backgroundCompletionHandlers = [NSMutableArray array];
        _owners = [NSMutableDictionary dictionary];
        _reconciling = [NSMutableSet set];
        _queuePaused = [[NSUserDefaults standardUserDefaults] boolForKey:@"YTMUDownloadQueuePaused"];
        _templateBannerShown = [NSMutableSet set];
        [[NSNotificationCenter defaultCenter]
            addObserver:self selector:@selector(playerTemplateReady)
                   name:YTMUPlayerTemplateReadyNotification object:nil];
        [self loadQueue];
    }
    return self;
}

#pragma mark - Paths / persistence

- (NSURL *)documentsURL {
    return [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                    inDomains:NSUserDomainMask] lastObject];
}

- (NSURL *)folderURL {
    NSURL *url = [[self documentsURL] URLByAppendingPathComponent:@"YTMusicUltimate"];
    [[NSFileManager defaultManager] createDirectoryAtURL:url
                             withIntermediateDirectories:YES attributes:nil error:nil];
    return url;
}

- (NSURL *)queueURL {
    return [[self folderURL] URLByAppendingPathComponent:@".download-queue.plist"];
}

- (NSString *)safeID:(NSString *)jobID {
    NSMutableString *safe = [NSMutableString string];
    for (NSUInteger i = 0; i < jobID.length; i++) {
        unichar c = [jobID characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.';
        [safe appendFormat:@"%C", (unichar)(ok ? c : '_')];
    }
    NSUInteger hash = 5381;
    for (NSUInteger i = 0; i < jobID.length; i++) hash = hash * 33 + [jobID characterAtIndex:i];
    return [NSString stringWithFormat:@"%@-%lx", safe.length ? safe : @"job", (unsigned long)hash];
}

- (NSURL *)partsURLForJob:(NSDictionary *)job {
    NSURL *url = [[[self folderURL] URLByAppendingPathComponent:@".parts"]
                  URLByAppendingPathComponent:[self safeID:job[@"id"]]];
    [[NSFileManager defaultManager] createDirectoryAtURL:url
                             withIntermediateDirectories:YES attributes:nil error:nil];
    return url;
}

- (NSURL *)partURLForJob:(NSDictionary *)job index:(NSUInteger)index {
    return [[self partsURLForJob:job]
            URLByAppendingPathComponent:[NSString stringWithFormat:@"seg-%05lu.part", (unsigned long)index]];
}

- (void)loadQueue {
    NSArray *saved = [NSArray arrayWithContentsOfURL:[self queueURL]];
    for (id entry in saved) {
        if ([entry isKindOfClass:[NSDictionary class]] &&
            [entry[@"id"] isKindOfClass:[NSString class]] &&
            [entry[@"mediaName"] isKindOfClass:[NSString class]]) {
            [self.jobs addObject:[entry mutableCopy]];
        }
    }
}

- (void)saveQueue {
    [self.jobs writeToURL:[self queueURL] atomically:YES];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:YTMUDownloadQueueChangedNotification object:nil];
}

- (NSMutableDictionary *)jobWithID:(NSString *)jobID {
    for (NSMutableDictionary *job in self.jobs) {
        if ([job[@"id"] isEqualToString:jobID]) return job;
    }
    return nil;
}

#pragma mark - Background session / app delegate hook

- (NSURLSession *)backgroundSession {
    if (!self.session) {
        NSURLSessionConfiguration *config =
            [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:YTMUBackgroundSessionID];
        config.sessionSendsLaunchEvents = YES;
        config.discretionary = NO;
        config.waitsForConnectivity = YES;
        self.session = [NSURLSession sessionWithConfiguration:config
                                                     delegate:self
                                                delegateQueue:nil];
    }
    return self.session;
}

// iOS relaunches the app in the background when background-session
// events are pending and calls
// -application:handleEventsForBackgroundURLSession:completionHandler:
// on the app delegate. YTMAppDelegate may or may not implement it, so
// install/wrap it at runtime instead of a Logos hook whose %orig would
// be undefined when the original method does not exist.
- (void)installAppDelegateHook {
    static BOOL installed = NO;
    if (installed) return;
    Class delegateClass = NSClassFromString(@"YTMAppDelegate");
    if (!delegateClass) return; // retried on next foregrounding
    installed = YES;

    SEL selector = @selector(application:handleEventsForBackgroundURLSession:completionHandler:);
    Method existing = class_getInstanceMethod(delegateClass, selector);
    IMP originalIMP = existing ? method_getImplementation(existing) : NULL;
    BOOL definedDirectly = NO;
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList(delegateClass, &methodCount);
    for (unsigned int i = 0; i < methodCount; i++) {
        if (method_getName(methods[i]) == selector) definedDirectly = YES;
    }
    free(methods);
    YTMUBackgroundDownloadManager *manager = self;
    IMP newIMP = imp_implementationWithBlock(^(id _self, UIApplication *application,
                                                NSString *identifier,
                                                void (^completionHandler)(void)) {
        if ([identifier isEqualToString:YTMUBackgroundSessionID]) {
            if (completionHandler) {
                @synchronized (manager.backgroundCompletionHandlers) {
                    [manager.backgroundCompletionHandlers addObject:[completionHandler copy]];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [manager resumePendingJobs]; });
        } else if (originalIMP) {
            ((void (*)(id, SEL, UIApplication *, NSString *, void (^)(void)))originalIMP)(
                _self, selector, application, identifier, completionHandler);
        } else if (completionHandler) {
            completionHandler();
        }
    });
    if (definedDirectly) {
        method_setImplementation(existing, newIMP);
    } else {
        // Inherited or absent: override in YTMAppDelegate only, never
        // mutate a superclass shared with other delegates.
        class_addMethod(delegateClass, selector, newIMP, "v@:@@@");
    }
}

#pragma mark - Enqueue / cancel

- (void)enqueueJobWithID:(NSString *)jobID
               mediaName:(NSString *)mediaName
                duration:(NSInteger)duration
             playlistURL:(NSString *)playlistURL
                   title:(NSString *)title
                  artist:(NSString *)artist
                   album:(NSString *)album
                    year:(NSInteger)year
             trackNumber:(NSInteger)trackNumber
                   owner:(id)owner
                fallback:(void (^)(void))fallback {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (jobID.length == 0 || playlistURL.length == 0) {
            if (fallback) fallback();
            return;
        }
        NSMutableDictionary *existing = [self jobWithID:jobID];
        if (existing) { // already queued: dedup; failed: re-tap = retry
            if (owner) self.owners[jobID] = owner;
            if ([existing[@"status"] isEqualToString:@"failed"]) {
                existing[@"playlistURL"] = playlistURL; // fresh signed URL
                existing[@"freshPlaylistURL"] = @YES;
                [self retryJobWithID:jobID];
            } else {
                [self updateBannerForJob:existing];
            }
            return;
        }
        // Free-space guard: best audio is ~256 kbps; require the
        // estimate plus headroom so a download never dies mid-file
        // and fills the device.
        NSNumber *freeBytes = nil;
        [[self folderURL] getResourceValue:&freeBytes
                                    forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                                     error:nil];
        long long needed = (long long)MAX(duration, 0) * 40000 + 50LL * 1024 * 1024;
        if (freeBytes && freeBytes.longLongValue < needed) {
            [[YTMUDownloadBanner sharedBanner] showErrorForJobID:jobID
                                                           title:mediaName
                                                         message:LOC(@"NO_SPACE")];
            return;
        }
        if (owner) self.owners[jobID] = owner;
        NSMutableDictionary *job = [@{
            @"id": jobID,
            @"mediaName": mediaName ?: jobID,
            @"title": title ?: @"",
            @"artist": artist ?: @"",
            @"album": album ?: @"",
            @"year": @(year),
            @"trackNumber": @(trackNumber),
            @"playlistURL": playlistURL,
            @"duration": @(duration),
            @"status": @"pending",
            @"segments": @[],
            @"ext": @"ts",
            @"generation": [NSUUID UUID].UUIDString,
            @"muxRetries": @0,
            @"prepareRetries": @0,
        } mutableCopy];
        [self.jobs addObject:job];
        if (fallback) self.fallbacks[jobID] = fallback;
        [self saveQueue];
        [self requestNotificationPermissionIfNeeded];
        [self updateBannerForJob:job];
        [self processQueue];
    });
}

- (BOOL)isBatchJob:(NSDictionary *)job {
    return [job[@"batchID"] length] > 0;
}

- (void)postJobFinished:(NSDictionary *)job result:(NSString *)result {
    if (![self isBatchJob:job]) return;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:YTMUDownloadJobFinishedNotification object:nil
                    userInfo:@{@"jobID": job[@"id"] ?: @"",
                               @"batchID": job[@"batchID"] ?: @"",
                               @"batchTitle": job[@"batchTitle"] ?: @"",
                               @"result": result ?: @"failed"}];
}

- (void)enqueueDeferredJobWithID:(NSString *)jobID
                       mediaName:(NSString *)mediaName
                        duration:(NSInteger)duration
                         videoID:(NSString *)videoID
                      artworkURL:(NSString *)artworkURL
                           title:(NSString *)title
                          artist:(NSString *)artist
                           album:(NSString *)album
                            year:(NSInteger)year
                     trackNumber:(NSInteger)trackNumber
                         batchID:(NSString *)batchID
                      batchTitle:(NSString *)batchTitle
                      batchIndex:(NSUInteger)batchIndex
                      batchTotal:(NSUInteger)batchTotal {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (jobID.length == 0 || videoID.length == 0) return;
        NSMutableDictionary *existing = [self jobWithID:jobID];
        if (existing) { // dedup; a failed job re-queued = retry fresh
            if ([existing[@"batchID"] length] > 0 &&
                ![existing[@"batchID"] isEqualToString:batchID ?: @""] &&
                ![existing[@"status"] isEqualToString:@"failed"]) {
                // Already downloading as part of another batch: never
                // steal its terminal event from that batch's summary.
                // Count it as settled for this batch instead.
                [self postJobFinished:@{@"id": jobID, @"batchID": batchID ?: @"",
                                        @"batchTitle": batchTitle ?: @""}
                               result:@"done"];
                return;
            }
            // Adopt the job into this batch so its terminal state is
            // counted in the batch summary either way. Drop any legacy
            // fallback: it would leave the batch without a terminal.
            [self.fallbacks removeObjectForKey:jobID];
            existing[@"videoID"] = videoID;
            if ([existing[@"artworkURL"] length] == 0) {
                existing[@"artworkURL"] = artworkURL ?: @"";
            }
            existing[@"batchID"] = batchID ?: @"";
            existing[@"batchTitle"] = batchTitle ?: @"";
            existing[@"batchIndex"] = @(batchIndex);
            existing[@"batchTotal"] = @(batchTotal);
            if ([existing[@"status"] isEqualToString:@"failed"]) {
                [self retryJobWithID:jobID];
            } else {
                [self saveQueue];
                [self updateBannerForJob:existing];
            }
            return;
        }
        NSNumber *freeBytes = nil;
        [[self folderURL] getResourceValue:&freeBytes
                                    forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                                     error:nil];
        // The batch as a whole was space-checked before enqueue; keep
        // only a small per-track headroom here so the last tracks of a
        // big playlist are not rejected by space their own batch used.
        long long needed = (long long)MAX(duration, 0) * 40000 + 10LL * 1024 * 1024;
        if (freeBytes && freeBytes.longLongValue < needed) {
            if (batchID.length == 0) {
                [[YTMUDownloadBanner sharedBanner] showErrorForJobID:jobID
                                                               title:mediaName
                                                             message:LOC(@"NO_SPACE")];
            } else {
                [self postJobFinished:@{@"id": jobID, @"batchID": batchID,
                                        @"batchTitle": batchTitle ?: @""}
                               result:@"failed"];
            }
            return;
        }
        NSMutableDictionary *job = [@{
            @"id": jobID,
            @"mediaName": mediaName ?: jobID,
            @"title": title ?: @"",
            @"artist": artist ?: @"",
            @"album": album ?: @"",
            @"year": @(year),
            @"trackNumber": @(trackNumber),
            @"playlistURL": @"",
            @"videoID": videoID,
            @"artworkURL": artworkURL ?: @"",
            @"batchID": batchID ?: @"",
            @"batchTitle": batchTitle ?: @"",
            @"batchIndex": @(batchIndex),
            @"batchTotal": @(batchTotal),
            @"resolveAttempts": @0,
            @"duration": @(duration),
            @"status": @"pending",
            @"segments": @[],
            @"ext": @"ts",
            @"generation": [NSUUID UUID].UUIDString,
            @"muxRetries": @0,
            @"prepareRetries": @0,
        } mutableCopy];
        [self.jobs addObject:job];
        [self saveQueue];
        [self requestNotificationPermissionIfNeeded];
        [self updateBannerForJob:job];
        [self processQueue];
    });
}

- (void)cancelJobWithID:(NSString *)jobID {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *job = [self jobWithID:jobID];
        if (!job) return;
        NSString *prefix = [NSString stringWithFormat:@"%@|", YTMUEncodeJobID(jobID)];
        if ([job[@"status"] isEqualToString:@"muxing"]) [MobileFFmpeg cancel];
        [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
            for (NSURLSessionTask *task in tasks) {
                if ([task.taskDescription hasPrefix:prefix]) [task cancel];
            }
        }];
        [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
        BOOL alreadyFailed = [job[@"status"] isEqualToString:@"failed"];
        [self.jobs removeObject:job];
        [self.owners removeObjectForKey:jobID];
        [self.fallbacks removeObjectForKey:jobID];
        // A failed job was already counted in its batch summary;
        // cancelling it from the queue screen must not count twice.
        if (!alreadyFailed) [self postJobFinished:job result:@"cancelled"];
        [self saveQueue];
        [self processQueue];
    });
}

#pragma mark - Queue processing

- (void)playerTemplateReady {
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL cleared = NO;
        for (NSMutableDictionary *job in self.jobs) {
            if ([job[@"waitingTemplate"] boolValue]) {
                [job removeObjectForKey:@"waitingTemplate"];
                [job removeObjectForKey:@"errorReason"];
                [job removeObjectForKey:@"errorDetail"];
                job[@"resolveRetries"] = @0;
                job[@"resolveAttempts"] = @0;
                cleared = YES;
            }
        }
        if (cleared) {
            NSLog(@"[YTMU] download: player template captured, queue resumed");
            [self saveQueue];
        }
        [self processQueue];
    });
}

- (void)resumePendingJobs {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Always (re)create the session, even with an empty queue:
        // otherwise URLSessionDidFinishEvents never fires and the
        // system completion handler is never called.
        (void)[self backgroundSession];
        if (self.queuePaused) {
            [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
                for (NSURLSessionTask *task in tasks) [task suspend];
            }];
            return;
        }
        if (self.jobs.count == 0 || !YTMUEnabled()) return;
        [self processQueue];
    });
}

// Only the first job transfers at a time; the rest wait as "pending".
// Their playlist URLs are fetched when their turn comes, so a queued
// job does not sit on an expiring segment list longer than necessary —
// but the rendition URL itself can still expire while queued (the
// legacy path had the same property); a failed job reports OOPS.
- (void)processQueue {
    if (self.queuePaused) return;
    // One active job at a time: if a job is already preparing/
    // downloading/muxing, a retry queued in front of it must wait.
    NSMutableDictionary *job = nil;
    for (NSMutableDictionary *candidate in self.jobs) {
        NSString *candidateStatus = candidate[@"status"];
        if ([candidateStatus isEqualToString:@"preparing"] ||
            [candidateStatus isEqualToString:@"downloading"] ||
            [candidateStatus isEqualToString:@"ready"] ||
            [candidateStatus isEqualToString:@"muxing"]) { job = candidate; break; }
    }
    if (!job) {
        BOOL templateReady = [YTMUPlayerResolver templateReady];
        for (NSMutableDictionary *candidate in self.jobs) {
            if ([candidate[@"status"] isEqualToString:@"failed"]) continue;
            if ([candidate[@"waitingTemplate"] boolValue]) {
                if (!templateReady) continue; // batch waits, others proceed
                [candidate removeObjectForKey:@"waitingTemplate"];
                [candidate removeObjectForKey:@"errorReason"];
                [candidate removeObjectForKey:@"errorDetail"];
                candidate[@"resolveRetries"] = @0;
                candidate[@"resolveAttempts"] = @0;
            }
            job = candidate;
            break;
        }
    }
    if (!job || self.muxing) return;
    NSString *status = job[@"status"];
    if ([status isEqualToString:@"ready"]) {
        [self muxJob:job];
    } else if ([status isEqualToString:@"pending"] ||
               [status isEqualToString:@"preparing"]) {
        // "preparing" persisted means the process died while fetching
        // the playlist: fetch it again.
        [self prepareJob:job];
    } else if ([status isEqualToString:@"downloading"]) {
        [self reconcileJob:job];
    }
    // "muxing" is resumed by the mux completion / next foregrounding if
    // the process died mid-remux: parts are still on disk.
    if ([status isEqualToString:@"muxing"] && !self.muxing) {
        job[@"status"] = @"ready";
        [self saveQueue];
        [self muxJob:job];
    }
}

// Cover sidecar next to the target file; muxJob embeds it when present.
// Fire-and-forget: a slow cover must never block the download itself.
- (void)fetchArtworkForJob:(NSDictionary *)job {
    NSString *artworkURL = job[@"artworkURL"];
    if (artworkURL.length == 0) return;
    NSURL *coverURL = [[self folderURL] URLByAppendingPathComponent:
                       [NSString stringWithFormat:@"%@.png", job[@"mediaName"]]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:coverURL.path]) return;
    NSURL *url = [NSURL URLWithString:artworkURL];
    if (!url) return;
    [[[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        if (data.length > 0 && status >= 200 && status < 300) {
            [data writeToURL:coverURL atomically:YES];
        }
    }] resume];
}

- (void)prepareJob:(NSMutableDictionary *)job {
    if ([self.preparing containsObject:job[@"id"]]) return;
    NSTimeInterval retryAfter = [job[@"retryAfter"] doubleValue];
    if (retryAfter > NSDate.date.timeIntervalSince1970) {
        // Backoff in place: external processQueue triggers (enqueue,
        // foregrounding) must not restart the track early and spin.
        static NSMutableSet<NSString *> *scheduled;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ scheduled = [NSMutableSet set]; });
        NSString *key = [NSString stringWithFormat:@"%@|%f", job[@"id"], retryAfter];
        if (![scheduled containsObject:key]) {
            [scheduled addObject:key];
            NSTimeInterval delay = retryAfter - NSDate.date.timeIntervalSince1970;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [scheduled removeObject:key];
                [self processQueue];
            });
        }
        return;
    }
    [job removeObjectForKey:@"retryAfter"];
    [self.preparing addObject:job[@"id"]];
    job[@"status"] = @"preparing";
    [self saveQueue];
    [self updateBannerForJob:job];
    [self fetchArtworkForJob:job];
    if ([job[@"playlistURL"] length] == 0 && [job[@"videoID"] length] > 0) {
        // Deferred playlist job: resolve a fresh stream URL only now
        // that its turn came, so queued tracks never hold expiring
        // signed URLs.
        job[@"resolveAttempts"] = @([job[@"resolveAttempts"] integerValue] + 1);
        [self saveQueue];
        [YTMUPlaylistDownloader resolveAudioURLForVideoID:job[@"videoID"]
            completion:^(NSString *url, NSDictionary *metadata, NSError *error) {
            [self.preparing removeObject:job[@"id"]];
            if (![self.jobs containsObject:job]) return;
            if (url.length > 0) {
                job[@"playlistURL"] = url;
                if (self.queuePaused) {
                    job[@"status"] = @"pending";
                    [self saveQueue];
                    return;
                }
                if ([job[@"title"] length] == 0 && [metadata[@"title"] length] > 0) {
                    job[@"title"] = metadata[@"title"];
                }
                if ([job[@"artist"] length] == 0 && [metadata[@"artist"] length] > 0) {
                    job[@"artist"] = metadata[@"artist"];
                }
                if ([job[@"duration"] integerValue] == 0 &&
                    [metadata[@"duration"] integerValue] > 0) {
                    job[@"duration"] = metadata[@"duration"];
                }
                if ([job[@"artworkURL"] length] == 0 &&
                    [metadata[@"artworkURL"] length] > 0) {
                    job[@"artworkURL"] = metadata[@"artworkURL"];
                    [self fetchArtworkForJob:job];
                }
                job[@"status"] = @"pending";
                [self saveQueue];
                [self processQueue];
                return;
            }
            if (self.queuePaused) {
                job[@"status"] = @"pending";
                [self saveQueue];
                return;
            }
            if ([YTMUPlayerResolver isTemplateMissingError:error]) {
                // Nothing captured yet (fresh install, straight to a
                // playlist): do not fail the batch track by track.
                // The job waits; capture on first playback (or any
                // InnerTube context) resumes the queue by itself.
                job[@"status"] = @"pending";
                job[@"waitingTemplate"] = @YES;
                job[@"errorReason"] = @"template";
                [job removeObjectForKey:@"errorDetail"];
                job[@"resolveRetries"] = @0;
                [self saveQueue];
                NSString *bannerKey = [self isBatchJob:job]
                    ? job[@"batchID"] : job[@"id"];
                if (![self.templateBannerShown containsObject:bannerKey]) {
                    [self.templateBannerShown addObject:bannerKey];
                    [[YTMUDownloadBanner sharedBanner]
                        showErrorForJobID:bannerKey
                                    title:[self isBatchJob:job]
                                        ? job[@"batchTitle"]
                                        : job[@"mediaName"]
                                  message:LOC(@"DOWNLOAD_ERROR_TEMPLATE")];
                }
                [self processQueue];
                return;
            }
            // No rotation: cycling a failing track behind the batch
            // made the banner loop through the whole playlist again
            // and again. One retry in place after a backoff, then an
            // honest terminal failure with the resolver's reason.
            if ([job[@"resolveRetries"] integerValue] < 1) {
                job[@"resolveRetries"] = @([job[@"resolveRetries"] integerValue] + 1);
                job[@"status"] = @"pending";
                job[@"errorDetail"] = error.localizedDescription ?: @"resolve failed";
                job[@"retryAfter"] = @(NSDate.date.timeIntervalSince1970 + 15);
                [self saveQueue];
                [self updateBannerForJob:job];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [self processQueue]; });
                return;
            }
            job[@"status"] = @"failed";
            job[@"errorReason"] = @"expired";
            job[@"errorDetail"] = error.localizedDescription ?: @"resolve failed";
            NSLog(@"[YTMU] download failed stage=resolve job=%@ %@",
                  job[@"id"], job[@"errorDetail"]);
            job[@"segments"] = @[];
            if (![self isBatchJob:job]) {
                [[YTMUDownloadBanner sharedBanner] showErrorForJobID:job[@"id"]
                    title:job[@"mediaName"] message:LOC(@"DOWNLOAD_ERROR_EXPIRED")];
            }
            [self postNotificationForJob:job success:NO];
            [self postJobFinished:job result:@"failed"];
            [self saveQueue];
            [self processQueue];
        }];
        return;
    }
    __block UIBackgroundTaskIdentifier bgTask =
        [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"YTMUPrepareDownload"
                                                         expirationHandler:^{
        [[UIApplication sharedApplication] endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];
    NSString *playlistURLString = [job[@"playlistURL"] copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<NSString *> *segments = nil;
        NSString *ext = @"ts";
        BOOL transportError = NO;
        NSURL *playlistURL = [NSURL URLWithString:playlistURLString];
        // Direct adaptive audio file (resolver fallback): one segment,
        // the background session downloads it like any other part.
        NSString *lowerURL = playlistURLString.lowercaseString;
        if ([lowerURL containsString:@"mime=audio"] ||
            [@[@"m4a", @"mp4", @"webm"] containsObject:playlistURL.pathExtension.lowercaseString]) {
            segments = @[playlistURLString];
            ext = [lowerURL containsString:@"audio%2fwebm"] ||
                  [lowerURL containsString:@"audio/webm"] ||
                  [playlistURL.pathExtension.lowercaseString isEqualToString:@"webm"]
                ? @"webm" : @"m4a";
        }
        NSData *data = nil;
        __block NSInteger manifestStatus = 0;
        if (!segments && playlistURL) {
            __block NSData *responseData = nil;
            __block NSInteger statusCode = 0;
            __block NSError *requestError = nil;
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            [[[NSURLSession sharedSession] dataTaskWithURL:playlistURL
                                         completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                responseData = d;
                requestError = e;
                if ([r isKindOfClass:[NSHTTPURLResponse class]]) {
                    statusCode = [(NSHTTPURLResponse *)r statusCode];
                }
                dispatch_semaphore_signal(semaphore);
            }] resume];
            dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
            manifestStatus = statusCode;
            if (requestError || statusCode == 0) transportError = YES;
            else if (statusCode >= 200 && statusCode < 300) data = responseData;
        }
        NSString *playlist = data ? [[NSString alloc] initWithData:data
                                                           encoding:NSUTF8StringEncoding] : nil;
        BOOL validPlaylist = playlist &&
            [[playlist stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceAndNewlineCharacterSet]] hasPrefix:@"#EXTM3U"] &&
            ![playlist containsString:@"#EXT-X-KEY"] &&
            ![playlist containsString:@"#EXT-X-BYTERANGE"];
        if (validPlaylist) {
            NSMutableArray<NSString *> *found = [NSMutableArray array];
            for (NSString *rawLine in [playlist componentsSeparatedByString:@"\n"]) {
                NSString *line = [rawLine stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                NSString *uri = nil;
                if ([line hasPrefix:@"#EXT-X-MAP:"] && [line containsString:@"URI=\""]) {
                    uri = [[[[line componentsSeparatedByString:@"URI=\""] lastObject]
                            componentsSeparatedByString:@"\""] firstObject];
                } else if (line.length > 0 && ![line hasPrefix:@"#"]) {
                    uri = line;
                }
                if (uri.length == 0) continue;
                NSURL *resolved = [[NSURL URLWithString:uri relativeToURL:playlistURL] absoluteURL];
                if (!resolved) { found = nil; break; } // never silently drop a segment
                [found addObject:resolved.absoluteString];
            }
            if (found.count > 0) {
                segments = found;
                NSString *pathExt = [NSURL URLWithString:found.lastObject].pathExtension.lowercaseString;
                if (pathExt.length > 0 && pathExt.length <= 5) ext = pathExt;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.preparing removeObject:job[@"id"]];
            if (bgTask != UIBackgroundTaskInvalid) {
                [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            }
            if (![self.jobs containsObject:job]) return; // cancelled meanwhile
            if (self.queuePaused) {
                job[@"status"] = @"pending";
                [self saveQueue];
                return;
            }
            if (!segments && transportError &&
                [job[@"prepareRetries"] integerValue] < 2) {
                // Offline / transient: retry in place with backoff.
                // Never rotate: the banner must walk the batch once,
                // in order, not cycle failing tracks to the back.
                job[@"prepareRetries"] = @([job[@"prepareRetries"] integerValue] + 1);
                job[@"status"] = @"pending";
                NSTimeInterval delay = 10.0 * [job[@"prepareRetries"] doubleValue];
                job[@"retryAfter"] = @(NSDate.date.timeIntervalSince1970 + delay);
                [self saveQueue];
                [self updateBannerForJob:job];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [self processQueue]; });
                return;
            }
            if (!segments && [job[@"videoID"] length] > 0 &&
                [job[@"resolveAttempts"] integerValue] < 4) {
                // Signed URL expired while queued: resolve a fresh one
                // instead of failing the track. Drop the cached player
                // response first, or re-resolve returns the same dead
                // manifest URL; back off instead of cycling fast.
                [YTMUPlayerResolver invalidateVideoID:job[@"videoID"]];
                job[@"playlistURL"] = @"";
                job[@"status"] = @"pending";
                job[@"retryAfter"] = @(NSDate.date.timeIntervalSince1970 + 10);
                [self saveQueue];
                [self processQueue];
                return;
            }
            if (!segments) {
                // Not usable in background (encrypted/unparseable): hand
                // back to the legacy in-process FFmpeg path when there
                // is one. A retry from the queue screen has no fallback
                // (and usually an expired signed URL): keep it visible
                // as failed instead of silently vanishing.
                void (^fallback)(void) = self.fallbacks[job[@"id"]];
                [self.fallbacks removeObjectForKey:job[@"id"]];
                [self.owners removeObjectForKey:job[@"id"]];
                if (fallback) {
                    [self.jobs removeObject:job];
                    [self saveQueue];
                    fallback();
                } else {
                    job[@"status"] = @"failed";
                    job[@"errorReason"] = @"expired";
                    job[@"errorDetail"] = manifestStatus > 0
                        ? [NSString stringWithFormat:@"manifest: HTTP %ld",
                           (long)manifestStatus]
                        : @"manifest: unusable playlist";
                    NSLog(@"[YTMU] download failed stage=manifest job=%@ %@",
                          job[@"id"], job[@"errorDetail"]);
                    job[@"segments"] = @[];
                    if (![self isBatchJob:job]) {
                        [[YTMUDownloadBanner sharedBanner] showErrorForJobID:job[@"id"]
                            title:job[@"mediaName"] message:LOC(@"DOWNLOAD_ERROR_EXPIRED")];
                    }
                    [self postNotificationForJob:job success:NO];
                    [self postJobFinished:job result:@"failed"];
                    [self saveQueue];
                }
                [self processQueue];
                return;
            }
            // Fresh segment list: stale parts from a previous
            // incarnation/quality must never be reused.
            [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
            job[@"segments"] = segments;
            job[@"ext"] = ext;
            job[@"prepareRetries"] = @0;
            job[@"status"] = @"downloading";
            [self.fallbacks removeObjectForKey:job[@"id"]];
            [self saveQueue];
            [self reconcileJob:job];
        });
    });
}

// Create background tasks for every segment not already on disk and not
// already in flight in the (possibly relaunched) session.
- (void)reconcileJob:(NSMutableDictionary *)job {
    NSArray<NSString *> *segments = job[@"segments"];
    if (segments.count == 0) { [self prepareJob:job]; return; }
    if ([self downloadedCountForJob:job] == segments.count) {
        job[@"status"] = @"ready";
        [self saveQueue];
        [self muxJob:job];
        return;
    }
    if ([self.reconciling containsObject:job[@"id"]]) return;
    [self.reconciling addObject:job[@"id"]];
    NSString *prefix = [NSString stringWithFormat:@"%@|%@|",
                        YTMUEncodeJobID(job[@"id"]), job[@"generation"] ?: @""];
    [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
        NSMutableSet<NSString *> *inFlight = [NSMutableSet set];
        for (NSURLSessionTask *task in tasks) {
            if ([task.taskDescription hasPrefix:prefix]) [inFlight addObject:task.taskDescription];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.reconciling removeObject:job[@"id"]];
            if (![self.jobs containsObject:job] || self.queuePaused) return;
            for (NSUInteger i = 0; i < segments.count; i++) {
                NSString *desc = [NSString stringWithFormat:@"%@|%@|%lu",
                                  YTMUEncodeJobID(job[@"id"]), job[@"generation"] ?: @"",
                                  (unsigned long)i];
                if ([inFlight containsObject:desc]) continue;
                if ([[NSFileManager defaultManager] fileExistsAtPath:[self partURLForJob:job index:i].path]) continue;
                NSURL *url = [NSURL URLWithString:segments[i]];
                if (!url) continue;
                NSURLSessionDownloadTask *task = [[self backgroundSession] downloadTaskWithURL:url];
                task.taskDescription = desc;
                [task resume];
            }
            [self updateBannerForJob:job];
        });
    }];
}

- (NSUInteger)downloadedCountForJob:(NSDictionary *)job {
    NSUInteger count = 0;
    NSArray *segments = job[@"segments"];
    for (NSUInteger i = 0; i < segments.count; i++) {
        NSDictionary *attrs = [[NSFileManager defaultManager]
                               attributesOfItemAtPath:[self partURLForJob:job index:i].path error:nil];
        if ([attrs fileSize] > 0) count++;
    }
    return count;
}

#pragma mark - Remux

- (void)muxJob:(NSMutableDictionary *)job {
    if (self.muxing || self.queuePaused) return;
    NSTimeInterval muxRetryAfter = [job[@"muxRetryAfter"] doubleValue];
    if (muxRetryAfter > NSDate.date.timeIntervalSince1970) {
        NSTimeInterval delay = muxRetryAfter - NSDate.date.timeIntervalSince1970;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self processQueue]; });
        return;
    }
    [job removeObjectForKey:@"muxRetryAfter"];
    self.muxing = YES;
    job[@"status"] = @"muxing";
    [self saveQueue];
    [self updateBannerForJob:job];

    __block UIBackgroundTaskIdentifier bgTask =
        [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"YTMUMuxDownload"
                                                         expirationHandler:^{
        [MobileFFmpeg cancel];
        [[UIApplication sharedApplication] endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];

    NSDictionary *snapshot = [job copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *concatURL = [[self documentsURL] URLByAppendingPathComponent:
                            [NSString stringWithFormat:@"%@.concat.%@", [self safeID:snapshot[@"id"]], snapshot[@"ext"] ?: @"ts"]];
        NSURL *destinationURL = [[self documentsURL] URLByAppendingPathComponent:
                                 [NSString stringWithFormat:@"%@.m4a", snapshot[@"id"]]];
        NSURL *outputURL = [[self folderURL] URLByAppendingPathComponent:
                            [NSString stringWithFormat:@"%@.m4a", snapshot[@"mediaName"]]];
        [fm removeItemAtURL:concatURL error:nil];
        [fm createFileAtPath:concatURL.path contents:nil attributes:nil];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:concatURL error:nil];
        BOOL concatOK = handle != nil;
        NSArray *segments = snapshot[@"segments"];
        for (NSUInteger i = 0; concatOK && i < segments.count; i++) {
            NSData *part = [NSData dataWithContentsOfURL:[self partURLForJob:snapshot index:i]];
            if (part.length == 0) { concatOK = NO; break; }
            @try { [handle writeData:part]; } @catch (NSException *e) { concatOK = NO; }
        }
        [handle closeFile];

        int returnCode = -1;
        if (concatOK) {
            NSString *in = [concatURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            NSString *out = [destinationURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            // Title/artist persisted with the job; older queued jobs
            // only have mediaName "Artist - Title" to split.
            NSString *metaTitle = snapshot[@"title"];
            NSString *metaArtist = snapshot[@"artist"];
            if (metaTitle.length == 0) {
                NSArray<NSString *> *parts = [snapshot[@"mediaName"] componentsSeparatedByString:@" - "];
                if (parts.count > 1) {
                    metaArtist = parts.firstObject;
                    metaTitle = [[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)]
                                 componentsJoinedByString:@" - "];
                } else {
                    metaTitle = snapshot[@"mediaName"];
                }
            }
            NSString *metadata = YTMUFFmpegMetadataArgumentsEx(metaTitle, metaArtist,
                snapshot[@"album"], [snapshot[@"year"] integerValue],
                [snapshot[@"trackNumber"] integerValue]);
            // Cover sidecar written by Downloading.x next to the target.
            NSURL *coverURL = [[self folderURL] URLByAppendingPathComponent:
                               [NSString stringWithFormat:@"%@.png", snapshot[@"mediaName"]]];
            BOOL hasCover = [fm fileExistsAtPath:coverURL.path];
            NSString *cover = [coverURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            [fm removeItemAtURL:destinationURL error:nil];
            [YTMUFFmpegLock() lock];
            // Opus-in-webm copied into an .m4a container may mux fine
            // yet not play in AVPlayer: re-encode those straight to AAC.
            BOOL needsReencode = [snapshot[@"ext"] isEqualToString:@"webm"];
            if (hasCover && !needsReencode) {
                returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:
                    @"-y -i '%@' -i '%@' -map 0:a -map 1:v -c copy -disposition:v attached_pic %@ '%@'",
                    in, cover, metadata, out]];
                if (returnCode != RETURN_CODE_SUCCESS) {
                    [fm removeItemAtURL:destinationURL error:nil];
                }
            }
            if (!needsReencode &&
                returnCode != RETURN_CODE_SUCCESS && returnCode != RETURN_CODE_CANCEL) {
                returnCode = [MobileFFmpeg execute:
                              [NSString stringWithFormat:@"-y -i '%@' -c copy %@ '%@'", in, metadata, out]];
            }
            if (needsReencode && hasCover) {
                returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:
                    @"-y -i '%@' -i '%@' -map 0:a -map 1:v -c:a aac -b:a 256k -c:v copy -disposition:v attached_pic %@ '%@'",
                    in, cover, metadata, out]];
                if (returnCode != RETURN_CODE_SUCCESS) {
                    [fm removeItemAtURL:destinationURL error:nil];
                }
            }
            if (returnCode != RETURN_CODE_SUCCESS && returnCode != RETURN_CODE_CANCEL) {
                // Segment container may need a re-encode to land in m4a.
                [fm removeItemAtURL:destinationURL error:nil];
                returnCode = [MobileFFmpeg execute:
                              [NSString stringWithFormat:@"-y -i '%@' -c:a aac -b:a 256k -vn %@ '%@'", in, metadata, out]];
            }
            [YTMUFFmpegLock() unlock];
        }
        [fm removeItemAtURL:concatURL error:nil];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (bgTask != UIBackgroundTaskInvalid) {
                [[UIApplication sharedApplication] endBackgroundTask:bgTask];
            }
            self.muxing = NO;
            if (![self.jobs containsObject:job]) { [fm removeItemAtURL:destinationURL error:nil]; [self processQueue]; return; }
            BOOL success = returnCode == RETURN_CODE_SUCCESS &&
                           [fm fileExistsAtPath:destinationURL.path];
            if (success) {
                // Keep the previous file until the new one is in place.
                NSURL *backupURL = [outputURL URLByAppendingPathExtension:@"bak"];
                [fm removeItemAtURL:backupURL error:nil];
                BOOL hadPrevious = [fm fileExistsAtPath:outputURL.path];
                if (hadPrevious) [fm moveItemAtURL:outputURL toURL:backupURL error:nil];
                BOOL moved = [fm moveItemAtURL:destinationURL toURL:outputURL error:nil];
                if (moved) {
                    [fm removeItemAtURL:backupURL error:nil];
                } else if (hadPrevious) {
                    [fm moveItemAtURL:backupURL toURL:outputURL error:nil];
                }
                success = moved;
            }
            if (success) {
                [fm removeItemAtURL:[self partsURLForJob:job] error:nil];
                [[NSNotificationCenter defaultCenter] postNotificationName:@"ReloadDataNotification" object:nil];
                if (![self isBatchJob:job]) {
                    [[YTMUDownloadBanner sharedBanner] showDoneForJobID:job[@"id"] title:job[@"mediaName"]];
                }
                [self postNotificationForJob:job success:YES];
                [self postJobFinished:job result:@"done"];
            } else {
                [fm removeItemAtURL:destinationURL error:nil];
                NSInteger retries = [job[@"muxRetries"] integerValue] + 1;
                job[@"muxRetries"] = @(retries);
                // A cancelled mux (background time expired) may succeed
                // in place; a real mux error is deterministic, so it
                // fails terminally instead of rotating through the
                // batch and cycling the banner.
                if (returnCode == RETURN_CODE_CANCEL && retries < 3) {
                    job[@"status"] = @"ready";
                    job[@"muxRetryAfter"] = @(NSDate.date.timeIntervalSince1970 + 20);
                    [self saveQueue];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{ [self processQueue]; });
                    return;
                }
                if (![self isBatchJob:job]) {
                    [[YTMUDownloadBanner sharedBanner] showErrorForJobID:job[@"id"] title:job[@"mediaName"] message:LOC(@"DOWNLOAD_ERROR_MUX")];
                }
                [self postNotificationForJob:job success:NO];
                [self postJobFinished:job result:@"failed"];
                [fm removeItemAtURL:[self partsURLForJob:job] error:nil];
                job[@"status"] = @"failed";
                job[@"errorReason"] = @"mux";
                job[@"errorDetail"] = [NSString stringWithFormat:
                    @"mux: ffmpeg rc=%d", returnCode];
                NSLog(@"[YTMU] download failed stage=mux job=%@ %@",
                      job[@"id"], job[@"errorDetail"]);
                [self.owners removeObjectForKey:job[@"id"]];
                [self saveQueue];
                [self processQueue];
                return;
            }
            [self.jobs removeObject:job];
            [self.owners removeObjectForKey:job[@"id"]];
            [self saveQueue];
            [self processQueue];
        });
    });
}

#pragma mark - Queue screen API

- (NSArray<NSDictionary *> *)queueSnapshot {
    NSMutableArray *snapshot = [NSMutableArray array];
    for (NSMutableDictionary *job in self.jobs) {
        NSUInteger total = [job[@"segments"] count];
        NSUInteger done = total ? [self downloadedCountForJob:job] : 0;
        [snapshot addObject:@{
            @"id": job[@"id"] ?: @"",
            @"mediaName": job[@"mediaName"] ?: @"",
            @"title": job[@"title"] ?: @"",
            @"artist": job[@"artist"] ?: @"",
            @"status": job[@"status"] ?: @"pending",
            @"progress": @(total ? (double)done / (double)total : 0),
            @"errorReason": job[@"errorReason"] ?: @"",
            @"errorDetail": job[@"errorDetail"] ?: @"",
            @"batchID": job[@"batchID"] ?: @"",
            @"batchTitle": job[@"batchTitle"] ?: @"",
            @"batchIndex": job[@"batchIndex"] ?: @0,
            @"batchTotal": job[@"batchTotal"] ?: @0,
        }];
    }
    return snapshot;
}

- (BOOL)isQueuePaused { return self.queuePaused; }

- (void)setQueuePaused:(BOOL)paused {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.queuePaused = paused;
        [[NSUserDefaults standardUserDefaults] setBool:paused forKey:@"YTMUDownloadQueuePaused"];
        [[NSNotificationCenter defaultCenter]
            postNotificationName:YTMUDownloadQueueChangedNotification object:nil];
        if (paused) {
            [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
                for (NSURLSessionTask *task in tasks) [task suspend];
            }];
            [[YTMUDownloadBanner sharedBanner] hide];
        } else {
            [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
                for (NSURLSessionTask *task in tasks) [task resume];
            }];
            [self processQueue];
        }
    });
}

- (void)retryJobWithID:(NSString *)jobID {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *job = [self jobWithID:jobID];
        if (!job || ![job[@"status"] isEqualToString:@"failed"]) return;
        [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
        job[@"status"] = @"pending";
        job[@"segments"] = @[];
        job[@"generation"] = [NSUUID UUID].UUIDString;
        job[@"muxRetries"] = @0;
        job[@"prepareRetries"] = @0;
        job[@"resolveRetries"] = @0;
        job[@"resolveAttempts"] = @0;
        // Deferred jobs re-resolve a fresh stream URL on retry; the
        // stored one is exactly what expired. A URL just supplied by
        // the player (single-track re-tap) is fresh and kept.
        if ([job[@"videoID"] length] > 0 &&
            ![job[@"freshPlaylistURL"] boolValue]) {
            job[@"playlistURL"] = @"";
        }
        [job removeObjectForKey:@"freshPlaylistURL"];
        [job removeObjectForKey:@"errorReason"];
        [job removeObjectForKey:@"errorDetail"];
        [job removeObjectForKey:@"waitingTemplate"];
        [job removeObjectForKey:@"retryAfter"];
        if ([self isBatchJob:job]) {
            [[NSNotificationCenter defaultCenter]
                postNotificationName:YTMUDownloadJobRetriedNotification object:nil
                            userInfo:@{@"jobID": job[@"id"] ?: @"",
                                       @"batchID": job[@"batchID"] ?: @"",
                                       @"batchTitle": job[@"batchTitle"] ?: @""}];
        }
        // Move to the front so the retry the user asked for runs next.
        [self.jobs removeObject:job];
        [self.jobs insertObject:job atIndex:0];
        [self saveQueue];
        [self updateBannerForJob:job];
        [self processQueue];
    });
}

#pragma mark - Banner / notifications

- (void)updateBannerForJob:(NSDictionary *)job {
    if (!job || ![self.jobs containsObject:(id)job]) return;
    if ([job[@"waitingTemplate"] boolValue]) return;
    for (NSMutableDictionary *candidate in self.jobs) {
        if ([candidate[@"status"] isEqualToString:@"failed"]) continue;
        if (candidate != job) return;
        break;
    }
    NSUInteger total = [job[@"segments"] count];
    NSUInteger done = total ? [self downloadedCountForJob:job] : 0;
    NSString *jobID = job[@"id"];
    NSString *bannerTitle = job[@"mediaName"];
    if ([self isBatchJob:job] && [job[@"batchTotal"] integerValue] > 0) {
        // Overall batch progress: "Playlist (3/20) — Artist - Title".
        bannerTitle = [NSString stringWithFormat:@"%@ (%ld/%ld) — %@",
                       job[@"batchTitle"],
                       (long)[job[@"batchIndex"] integerValue],
                       (long)[job[@"batchTotal"] integerValue],
                       job[@"mediaName"]];
    }
    __weak typeof(self) weakSelf = self;
    // One banner identity per batch: swiping it away hides the whole
    // playlist's progress, not just the current track's.
    NSString *bannerJobID = [self isBatchJob:job] ? job[@"batchID"] : jobID;
    NSUInteger queueCount = self.jobs.count;
    if ([self isBatchJob:job]) {
        queueCount = 0;
        for (NSMutableDictionary *candidate in self.jobs) {
            if ([candidate[@"batchID"] isEqualToString:job[@"batchID"]] &&
                ![candidate[@"status"] isEqualToString:@"failed"]) queueCount++;
        }
    }
    [[YTMUDownloadBanner sharedBanner] showProgressForJobID:bannerJobID
                                                      title:bannerTitle
                                                   progress:total ? (float)done / (float)total : 0
                                                 queueCount:queueCount
                                              cancelHandler:^{ [weakSelf cancelJobWithID:jobID]; }];
}

- (void)requestNotificationPermissionIfNeeded {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus == UNAuthorizationStatusNotDetermined) {
            [center requestAuthorizationWithOptions:UNAuthorizationOptionAlert | UNAuthorizationOptionSound
                                  completionHandler:^(BOOL granted, NSError *error) {}];
        }
    }];
}

- (void)postNotificationForJob:(NSDictionary *)job success:(BOOL)success {
    // Batch jobs notify once with the playlist summary, not per track.
    if ([self isBatchJob:job]) return;
    NSString *mediaName = [job[@"mediaName"] copy];
    NSString *jobID = [job[@"id"] copy];
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        BOOL allowed = (settings.authorizationStatus == UNAuthorizationStatusAuthorized ||
                        settings.authorizationStatus == UNAuthorizationStatusProvisional);
        if (@available(iOS 14.0, *)) {
            allowed = allowed || (settings.authorizationStatus == UNAuthorizationStatusEphemeral);
        }
        if (!allowed) return;
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = mediaName;
        content.body = LOC(success ? @"DOWNLOAD_DONE" : @"DOWNLOAD_FAILED");
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *request =
            [UNNotificationRequest requestWithIdentifier:[NSString stringWithFormat:@"ytmu-%@", jobID]
                                                 content:content
                                                 trigger:nil];
        [center addNotificationRequest:request withCompletionHandler:nil];
    }];
}

#pragma mark - NSURLSessionDownloadDelegate

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    // Must move the file synchronously before returning.
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)downloadTask.response;
    if ([response isKindOfClass:[NSHTTPURLResponse class]] &&
        (response.statusCode < 200 || response.statusCode >= 300)) {
        return; // didCompleteWithError path will retry/fail the segment
    }
    __block NSMutableDictionary *job = nil;
    __block NSUInteger index = 0;
    // jobs are main-thread state; the file move cannot wait for main if
    // the app is being relaunched in the background, so resolve the
    // destination from the persisted queue snapshot instead.
    NSArray *saved = [NSArray arrayWithContentsOfURL:[self queueURL]];
    NSArray<NSString *> *parts = [downloadTask.taskDescription componentsSeparatedByString:@"|"];
    if (parts.count != 3) return;
    NSString *jobID = YTMUDecodeJobID(parts[0]);
    for (NSDictionary *entry in saved) {
        if ([entry[@"id"] isEqualToString:jobID] &&
            [entry[@"generation"] isEqualToString:parts[1]]) { job = [entry mutableCopy]; break; }
    }
    if (!job) return; // stale task from a cancelled/previous incarnation
    index = (NSUInteger)parts[2].integerValue;
    NSURL *destination = [self partURLForJob:job index:index];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destination error:nil];
    [fm moveItemAtURL:location toURL:destination error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *live = [self jobWithID:jobID];
        if (!live) return;
        [self updateBannerForJob:live];
        if ([self downloadedCountForJob:live] == [live[@"segments"] count] &&
            [live[@"segments"] count] > 0) {
            live[@"status"] = @"ready";
            [self saveQueue];
            [self muxJob:live];
        }
    });
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - self.lastBannerUpdate < 0.5) return;
    self.lastBannerUpdate = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<NSString *> *parts = [downloadTask.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count != 3) return;
        NSMutableDictionary *job = [self jobWithID:YTMUDecodeJobID(parts[0])];
        if (job) [self updateBannerForJob:job];
    });
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    if (error.code == NSURLErrorCancelled) return;
    // No error but no part file means an HTTP error status was rejected
    // in didFinishDownloadingToURL: fall through to retry/fail below.
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<NSString *> *parts = [task.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count != 3) return;
        NSMutableDictionary *job = [self jobWithID:YTMUDecodeJobID(parts[0])];
        if (!job || ![job[@"generation"] isEqualToString:parts[1]]) return;
        if ([job[@"status"] isEqualToString:@"failed"]) return; // sibling already failed it
        NSUInteger index = (NSUInteger)parts[2].integerValue;
        if ([[NSFileManager defaultManager] fileExistsAtPath:[self partURLForJob:job index:index].path]) return;
        NSString *retryKey = task.taskDescription;
        NSUInteger retries = self.retries[retryKey].unsignedIntegerValue;
        NSArray *segments = job[@"segments"];
        NSInteger httpStatus = [task.response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)task.response statusCode] : 0;
        // 403/429 mean the signed URL or the account is being refused:
        // hammering the same segment only makes it worse. Fall through
        // to one re-resolve (capped) or a terminal failure.
        BOOL refused = httpStatus == 403 || httpStatus == 429;
        if (!refused && retries < 3 && index < segments.count) {
            self.retries[retryKey] = @(retries + 1);
            NSURL *url = [NSURL URLWithString:segments[index]];
            if (url) {
                NSURLSessionDownloadTask *retry = [[self backgroundSession] downloadTaskWithURL:url];
                retry.taskDescription = retryKey;
                [retry resume];
                return;
            }
        }
        // Segment URL likely expired or network is gone: keep the job
        // as failed with a reason so the queue screen can retry it.
        [self.retries removeObjectForKey:retryKey];
        NSString *reason = (error && (error.code == NSURLErrorNotConnectedToInternet ||
                                      error.code == NSURLErrorNetworkConnectionLost ||
                                      error.code == NSURLErrorTimedOut ||
                                      error.code == NSURLErrorCannotConnectToHost))
            ? @"network" : @"expired";
        NSString *prefix = [NSString stringWithFormat:@"%@|%@|",
                            YTMUEncodeJobID(job[@"id"]), job[@"generation"] ?: @""];
        [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
            for (NSURLSessionTask *sibling in tasks) {
                if ([sibling.taskDescription hasPrefix:prefix]) [sibling cancel];
            }
        }];
        [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
        if ([reason isEqualToString:@"expired"] && httpStatus != 429 &&
            [job[@"videoID"] length] > 0 &&
            [job[@"resolveAttempts"] integerValue] < 4) {
            // Segment URLs expired mid-download: re-resolve and retry
            // the track instead of failing it out of the playlist.
            [YTMUPlayerResolver invalidateVideoID:job[@"videoID"]];
            job[@"playlistURL"] = @"";
            job[@"segments"] = @[];
            job[@"status"] = @"pending";
            job[@"retryAfter"] = @(NSDate.date.timeIntervalSince1970 + 10);
            job[@"generation"] = [NSUUID UUID].UUIDString;
            [self saveQueue];
            [self processQueue];
            return;
        }
        job[@"status"] = @"failed";
        job[@"errorReason"] = reason;
        job[@"errorDetail"] = httpStatus > 0
            ? [NSString stringWithFormat:@"download: HTTP %ld", (long)httpStatus]
            : [NSString stringWithFormat:@"download: %@",
               error.localizedDescription ?: @"segment failed"];
        NSLog(@"[YTMU] download failed stage=download job=%@ %@",
              job[@"id"], job[@"errorDetail"]);
        job[@"segments"] = @[];
        if (![self isBatchJob:job]) {
            [[YTMUDownloadBanner sharedBanner] showErrorForJobID:job[@"id"] title:job[@"mediaName"]
                message:LOC([reason isEqualToString:@"network"] ? @"DOWNLOAD_ERROR_NETWORK" : @"DOWNLOAD_ERROR_EXPIRED")];
        }
        [self postNotificationForJob:job success:NO];
        [self postJobFinished:job result:@"failed"];
        [self.owners removeObjectForKey:job[@"id"]];
        [self saveQueue];
        [self processQueue];
    });
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    // Resume synchronously before calling the system handler, or iOS
    // may suspend us before missing segment tasks are recreated.
    void (^finish)(void) = ^{
        [self resumePendingJobs];
        NSArray<void (^)(void)> *handlers;
        @synchronized (self.backgroundCompletionHandlers) {
            handlers = [self.backgroundCompletionHandlers copy];
            [self.backgroundCompletionHandlers removeAllObjects];
        }
        for (void (^handler)(void) in handlers) handler();
    };
    if ([NSThread isMainThread]) finish();
    else dispatch_sync(dispatch_get_main_queue(), finish);
}

@end
