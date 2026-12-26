#import "YTMUBackgroundDownload.h"
#import "../Headers/Localization.h"
#import "MobileFFmpeg/MobileFFmpeg.h"
#import "MobileFFmpeg/MobileFFmpegConfig.h"
#import <UserNotifications/UserNotifications.h>
#import <objc/runtime.h>

static NSString *const YTMUBackgroundSessionID = @"com.ytmusicultimate.background-downloads";

@interface YTMUBackgroundDownloadManager () <NSURLSessionDownloadDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *jobs; // persisted queue, main thread only
@property (nonatomic, strong) NSMutableDictionary<NSString *, MBProgressHUD *> *huds;
@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(void)> *fallbacks;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *retries;
@property (nonatomic, copy) void (^backgroundCompletionHandler)(void);
@property (nonatomic) BOOL muxing;
@property (nonatomic, strong) NSMutableSet<NSString *> *preparing;
@end

@implementation YTMUBackgroundDownloadManager

+ (void)load {
    // Resume after relaunch (including a background-session relaunch,
    // where the app starts in the background to deliver events).
    dispatch_async(dispatch_get_main_queue(), ^{
        [[self sharedManager] installAppDelegateHook];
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
        _huds = [NSMutableDictionary dictionary];
        _fallbacks = [NSMutableDictionary dictionary];
        _retries = [NSMutableDictionary dictionary];
        _preparing = [NSMutableSet set];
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
        [safe appendFormat:@"%C", ok ? c : (unichar)'_'];
    }
    return safe.length ? safe : @"job";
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
        if ([entry isKindOfClass:[NSDictionary class]] && entry[@"id"] && entry[@"mediaName"]) {
            [self.jobs addObject:[entry mutableCopy]];
        }
    }
}

- (void)saveQueue {
    [self.jobs writeToURL:[self queueURL] atomically:YES];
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
    YTMUBackgroundDownloadManager *manager = self;
    IMP newIMP = imp_implementationWithBlock(^(id _self, UIApplication *application,
                                                NSString *identifier,
                                                void (^completionHandler)(void)) {
        if ([identifier isEqualToString:YTMUBackgroundSessionID]) {
            manager.backgroundCompletionHandler = completionHandler;
            dispatch_async(dispatch_get_main_queue(), ^{ [manager resumePendingJobs]; });
        } else if (originalIMP) {
            ((void (*)(id, SEL, UIApplication *, NSString *, void (^)(void)))originalIMP)(
                _self, selector, application, identifier, completionHandler);
        } else if (completionHandler) {
            completionHandler();
        }
    });
    if (existing) {
        method_setImplementation(existing, newIMP);
    } else {
        class_addMethod(delegateClass, selector, newIMP, "v@:@@@");
    }
}

#pragma mark - Enqueue / cancel

- (void)enqueueJobWithID:(NSString *)jobID
               mediaName:(NSString *)mediaName
                duration:(NSInteger)duration
             playlistURL:(NSString *)playlistURL
                     hud:(MBProgressHUD *)hud
                fallback:(void (^)(void))fallback {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (jobID.length == 0 || playlistURL.length == 0) {
            if (fallback) fallback();
            return;
        }
        if (hud) self.huds[jobID] = hud;
        if ([self jobWithID:jobID]) { // already queued: dedup, just refresh HUD
            [self updateHUDForJob:[self jobWithID:jobID]];
            return;
        }
        NSMutableDictionary *job = [@{
            @"id": jobID,
            @"mediaName": mediaName ?: jobID,
            @"playlistURL": playlistURL,
            @"duration": @(duration),
            @"status": @"pending",
            @"segments": @[],
            @"ext": @"ts",
        } mutableCopy];
        [self.jobs addObject:job];
        if (fallback) self.fallbacks[jobID] = fallback;
        [self saveQueue];
        [self requestNotificationPermissionIfNeeded];
        [self updateHUDForJob:job];
        [self processQueue];
    });
}

- (void)cancelJobWithID:(NSString *)jobID {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *job = [self jobWithID:jobID];
        if (!job) return;
        NSString *prefix = [NSString stringWithFormat:@"%@|", jobID];
        [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
            for (NSURLSessionTask *task in tasks) {
                if ([task.taskDescription hasPrefix:prefix]) [task cancel];
            }
        }];
        [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
        [self.jobs removeObject:job];
        [self.huds removeObjectForKey:jobID];
        [self.fallbacks removeObjectForKey:jobID];
        [self saveQueue];
        [self processQueue];
    });
}

#pragma mark - Queue processing

- (void)resumePendingJobs {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.jobs.count == 0) return;
        (void)[self backgroundSession]; // reattach so pending events are delivered
        [self processQueue];
    });
}

// Only the first job transfers at a time; the rest wait as "pending".
// Their playlist URLs are fetched when their turn comes, so a queued
// job does not sit on an expiring segment list longer than necessary —
// but the rendition URL itself can still expire while queued (the
// legacy path had the same property); a failed job reports OOPS.
- (void)processQueue {
    NSMutableDictionary *job = self.jobs.firstObject;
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

- (void)prepareJob:(NSMutableDictionary *)job {
    if ([self.preparing containsObject:job[@"id"]]) return;
    [self.preparing addObject:job[@"id"]];
    job[@"status"] = @"preparing";
    [self saveQueue];
    __block UIBackgroundTaskIdentifier bgTask =
        [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"YTMUPrepareDownload"
                                                         expirationHandler:^{
        [[UIApplication sharedApplication] endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSArray<NSString *> *segments = nil;
        NSString *ext = @"ts";
        NSURL *playlistURL = [NSURL URLWithString:job[@"playlistURL"]];
        NSData *data = playlistURL ? [NSData dataWithContentsOfURL:playlistURL] : nil;
        NSString *playlist = data ? [[NSString alloc] initWithData:data
                                                           encoding:NSUTF8StringEncoding] : nil;
        if (playlist && ![playlist containsString:@"#EXT-X-KEY"]) {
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
                if (resolved) [found addObject:resolved.absoluteString];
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
            if (!segments) {
                // Not usable in background (encrypted/unparseable): hand
                // back to the legacy in-process FFmpeg path.
                void (^fallback)(void) = self.fallbacks[job[@"id"]];
                [self.jobs removeObject:job];
                [self.fallbacks removeObjectForKey:job[@"id"]];
                [self.huds removeObjectForKey:job[@"id"]];
                [self saveQueue];
                if (fallback) fallback();
                [self processQueue];
                return;
            }
            job[@"segments"] = segments;
            job[@"ext"] = ext;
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
    NSString *prefix = [NSString stringWithFormat:@"%@|", job[@"id"]];
    [[self backgroundSession] getAllTasksWithCompletionHandler:^(NSArray<NSURLSessionTask *> *tasks) {
        NSMutableSet<NSString *> *inFlight = [NSMutableSet set];
        for (NSURLSessionTask *task in tasks) {
            if ([task.taskDescription hasPrefix:prefix]) [inFlight addObject:task.taskDescription];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.jobs containsObject:job]) return;
            for (NSUInteger i = 0; i < segments.count; i++) {
                NSString *desc = [NSString stringWithFormat:@"%@|%lu", job[@"id"], (unsigned long)i];
                if ([inFlight containsObject:desc]) continue;
                if ([[NSFileManager defaultManager] fileExistsAtPath:[self partURLForJob:job index:i].path]) continue;
                NSURL *url = [NSURL URLWithString:segments[i]];
                if (!url) continue;
                NSURLSessionDownloadTask *task = [[self backgroundSession] downloadTaskWithURL:url];
                task.taskDescription = desc;
                [task resume];
            }
            [self updateHUDForJob:job];
        });
    }];
}

- (NSUInteger)downloadedCountForJob:(NSDictionary *)job {
    NSUInteger count = 0;
    NSArray *segments = job[@"segments"];
    for (NSUInteger i = 0; i < segments.count; i++) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[self partURLForJob:job index:i].path]) count++;
    }
    return count;
}

#pragma mark - Remux

- (void)muxJob:(NSMutableDictionary *)job {
    if (self.muxing) return;
    self.muxing = YES;
    job[@"status"] = @"muxing";
    [self saveQueue];
    [self updateHUDForJob:job];

    __block UIBackgroundTaskIdentifier bgTask =
        [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"YTMUMuxDownload"
                                                         expirationHandler:^{
        [MobileFFmpeg cancel];
        [[UIApplication sharedApplication] endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *concatURL = [[self documentsURL] URLByAppendingPathComponent:
                            [NSString stringWithFormat:@"%@.concat.%@", [self safeID:job[@"id"]], job[@"ext"] ?: @"ts"]];
        NSURL *destinationURL = [[self documentsURL] URLByAppendingPathComponent:
                                 [NSString stringWithFormat:@"%@.m4a", job[@"id"]]];
        NSURL *outputURL = [[self folderURL] URLByAppendingPathComponent:
                            [NSString stringWithFormat:@"%@.m4a", job[@"mediaName"]]];
        [fm removeItemAtURL:concatURL error:nil];
        [fm createFileAtPath:concatURL.path contents:nil attributes:nil];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingToURL:concatURL error:nil];
        BOOL concatOK = handle != nil;
        NSArray *segments = job[@"segments"];
        for (NSUInteger i = 0; concatOK && i < segments.count; i++) {
            NSData *part = [NSData dataWithContentsOfURL:[self partURLForJob:job index:i]];
            if (part.length == 0) { concatOK = NO; break; }
            @try { [handle writeData:part]; } @catch (NSException *e) { concatOK = NO; }
        }
        [handle closeFile];

        int returnCode = -1;
        if (concatOK) {
            NSString *in = [concatURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            NSString *out = [destinationURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            [fm removeItemAtURL:destinationURL error:nil];
            returnCode = [MobileFFmpeg execute:
                          [NSString stringWithFormat:@"-y -i '%@' -c copy '%@'", in, out]];
            if (returnCode != RETURN_CODE_SUCCESS) {
                // Segment container may need a re-encode to land in m4a.
                [fm removeItemAtURL:destinationURL error:nil];
                returnCode = [MobileFFmpeg execute:
                              [NSString stringWithFormat:@"-y -i '%@' -c:a aac -b:a 256k '%@'", in, out]];
            }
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
            MBProgressHUD *hud = self.huds[job[@"id"]];
            if (success) {
                [fm removeItemAtURL:[self partsURLForJob:job] error:nil];
                [[NSNotificationCenter defaultCenter] postNotificationName:@"ReloadDataNotification" object:nil];
                [self showDoneHUD:hud];
                [self postNotificationForJob:job success:YES];
            } else {
                [fm removeItemAtURL:destinationURL error:nil];
                // Parts stay on disk and the job stays queued as ready:
                // the next foregrounding retries the remux instead of
                // losing a fully downloaded track. Not calling
                // processQueue here avoids a remux failure loop.
                job[@"status"] = @"ready";
                [self saveQueue];
                [self showErrorHUD:hud];
                [self postNotificationForJob:job success:NO];
                return;
            }
            [self.jobs removeObject:job];
            [self.huds removeObjectForKey:job[@"id"]];
            [self saveQueue];
            [self processQueue];
        });
    });
}

#pragma mark - HUD / notifications

- (void)updateHUDForJob:(NSDictionary *)job {
    MBProgressHUD *hud = self.huds[job[@"id"]];
    if (!hud) return;
    NSUInteger total = [job[@"segments"] count];
    NSUInteger done = total ? [self downloadedCountForJob:job] : 0;
    hud.mode = MBProgressHUDModeAnnularDeterminate;
    hud.progress = total ? (float)done / (float)total : 0;
    hud.detailsLabel.text = total ? [NSString stringWithFormat:@"%d%%", (int)(100.0 * done / total)] : nil;
    hud.label.text = self.jobs.count > 1
        ? [NSString stringWithFormat:@"%@ (%lu)", LOC(@"DOWNLOADING"), (unsigned long)self.jobs.count]
        : LOC(@"DOWNLOADING");
}

- (void)showDoneHUD:(MBProgressHUD *)hud {
    if (!hud) return;
    hud.mode = MBProgressHUDModeCustomView;
    hud.label.text = LOC(@"DONE");
    hud.detailsLabel.text = nil;
    hud.customView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark"]];
    [hud hideAnimated:YES afterDelay:2.0];
}

- (void)showErrorHUD:(MBProgressHUD *)hud {
    if (!hud) return;
    hud.mode = MBProgressHUDModeCustomView;
    hud.label.text = LOC(@"OOPS");
    hud.detailsLabel.text = nil;
    hud.customView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"xmark"]];
    [hud hideAnimated:YES afterDelay:3.0];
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
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) return;
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        if (settings.authorizationStatus != UNAuthorizationStatusAuthorized &&
            settings.authorizationStatus != UNAuthorizationStatusProvisional) return;
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = job[@"mediaName"];
        content.body = LOC(success ? @"DOWNLOAD_DONE" : @"DOWNLOAD_FAILED");
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *request =
            [UNNotificationRequest requestWithIdentifier:[NSString stringWithFormat:@"ytmu-%@", job[@"id"]]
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
    if (parts.count != 2) return;
    for (NSDictionary *entry in saved) {
        if ([entry[@"id"] isEqualToString:parts[0]]) { job = [entry mutableCopy]; break; }
    }
    if (!job) return;
    index = (NSUInteger)parts[1].integerValue;
    NSURL *destination = [self partURLForJob:job index:index];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:destination error:nil];
    [fm moveItemAtURL:location toURL:destination error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSMutableDictionary *live = [self jobWithID:parts[0]];
        if (!live) return;
        [self updateHUDForJob:live];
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
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray<NSString *> *parts = [downloadTask.taskDescription componentsSeparatedByString:@"|"];
        if (parts.count != 2) return;
        NSMutableDictionary *job = [self jobWithID:parts[0]];
        if (job) [self updateHUDForJob:job];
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
        if (parts.count != 2) return;
        NSMutableDictionary *job = [self jobWithID:parts[0]];
        if (!job) return;
        NSUInteger index = (NSUInteger)parts[1].integerValue;
        if ([[NSFileManager defaultManager] fileExistsAtPath:[self partURLForJob:job index:index].path]) return;
        NSString *retryKey = task.taskDescription;
        NSUInteger retries = self.retries[retryKey].unsignedIntegerValue;
        NSArray *segments = job[@"segments"];
        if (retries < 3 && index < segments.count) {
            self.retries[retryKey] = @(retries + 1);
            NSURL *url = [NSURL URLWithString:segments[index]];
            if (url) {
                NSURLSessionDownloadTask *retry = [[self backgroundSession] downloadTaskWithURL:url];
                retry.taskDescription = retryKey;
                [retry resume];
                return;
            }
        }
        // Segment URL likely expired or network is gone: fail the job,
        // keep parts out of the library, tell the user.
        [self.retries removeObjectForKey:retryKey];
        [[NSFileManager defaultManager] removeItemAtURL:[self partsURLForJob:job] error:nil];
        [self showErrorHUD:self.huds[job[@"id"]]];
        [self postNotificationForJob:job success:NO];
        [self.jobs removeObject:job];
        [self.huds removeObjectForKey:job[@"id"]];
        [self saveQueue];
        [self processQueue];
    });
}

- (void)URLSessionDidFinishEventsForBackgroundURLSession:(NSURLSession *)session {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self resumePendingJobs];
        void (^handler)(void) = self.backgroundCompletionHandler;
        self.backgroundCompletionHandler = nil;
        if (handler) handler();
    });
}

@end
