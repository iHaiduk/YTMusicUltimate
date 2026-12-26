#import "FFMpegDownloader.h"
#import "Utils/YTMUPrefs.h"
#import "Utils/YTMUBackgroundDownload.h"
#import "Utils/YTMUDownloadBanner.h"

// Download queue: MobileFFmpeg execution is global, so jobs run strictly
// one at a time. Each job is @{@"downloader": FFMpegDownloader, @"url": …};
// the array retains queued downloaders until their turn. Main thread only.
static NSMutableArray<NSDictionary *> *YTMUDownloadQueue;
static BOOL YTMUDownloadBusy;
static NSUInteger YTMUDownloadJobCounter;
static NSUInteger YTMUDownloadCurrentJob; // guards async cancel vs next job

@interface FFMpegDownloader ()
@property (nonatomic, copy) NSString *backgroundJobID;
- (void)runDownload:(NSString *)audioURL;
- (void)finishDownload;
- (void)downloadAudioLegacy:(NSString *)audioURL;
- (void)showBannerWithProgress:(float)progress;
@end

@implementation FFMpegDownloader {

    Statistics *statistics;
    NSUInteger jobID;
    BOOL finished;

}

- (void)statisticsCallback:(Statistics *)newStatistics {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->statistics = newStatistics;
        [self updateProgressDialog];
    });
}

- (void)downloadAudio:(NSString *)audioURL {
    if (audioURL.length == 0) return;
    // Already downloaded: never silently re-download/overwrite.
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory
                                                                   inDomains:NSUserDomainMask] lastObject];
    BOOL alreadyExists = NO;
    if (self.mediaName.length > 0) {
        for (NSString *ext in @[@"m4a", @"mp3"]) {
            NSURL *existingURL = [documentsURL URLByAppendingPathComponent:
                [NSString stringWithFormat:@"YTMusicUltimate/%@.%@", self.mediaName, ext]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:existingURL.path]) {
                alreadyExists = YES; break;
            }
        }
    }
    if (alreadyExists) {
        [[YTMUDownloadBanner sharedBanner] showDoneForJobID:self.tempName ?: self.mediaName
                                                      title:LOC(@"ALREADY_DOWNLOADED")];
        return;
    }
    NSNumber *freeBytes = nil;
    [documentsURL getResourceValue:&freeBytes
                            forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil];
    long long needed = (long long)MAX(self.duration, 0) * 40000 + 50LL * 1024 * 1024;
    if (freeBytes && freeBytes.longLongValue < needed) {
        [[YTMUDownloadBanner sharedBanner] showErrorForJobID:self.tempName ?: self.mediaName
                                                       title:self.mediaName
                                                     message:LOC(@"NO_SPACE")];
        return;
    }
    [[YTMUDownloadBanner sharedBanner] noteDownloadStartedForJobID:self.tempName ?: self.mediaName];
    // Background download is on unless explicitly turned off: the
    // system transfers HLS segments, so locking the screen or leaving
    // the app no longer freezes the download. The manager falls back
    // to the legacy in-process path for unusable playlists.
    BOOL background = YTMUAllPrefs()[@"backgroundDownload"] == nil || YTMUBool(@"backgroundDownload");
    if (background && self.tempName.length > 0) {
        self.backgroundJobID = self.tempName;
        // The manager retains owner (self) until a terminal state, so
        // the banner Cancel handler and this fallback stay alive.
        [[YTMUBackgroundDownloadManager sharedManager]
            enqueueJobWithID:self.tempName
                   mediaName:self.mediaName
                    duration:self.duration
                 playlistURL:audioURL
                       title:self.trackTitle
                      artist:self.trackArtist
                       album:self.trackAlbum
                        year:self.trackYear
                 trackNumber:self.trackNumber
                       owner:self
                    fallback:^{
                        self.backgroundJobID = nil;
                        [self downloadAudioLegacy:audioURL];
                    }];
        return;
    }
    [self downloadAudioLegacy:audioURL];
}

- (void)downloadAudioLegacy:(NSString *)audioURL {
    if (!YTMUDownloadQueue) YTMUDownloadQueue = [NSMutableArray array];
    // Re-tapping the same track must not queue it twice.
    for (NSDictionary *job in YTMUDownloadQueue) {
        FFMpegDownloader *queued = job[@"downloader"];
        if (self.tempName.length > 0 && [queued.tempName isEqualToString:self.tempName]) return;
    }
    [YTMUDownloadQueue addObject:@{@"downloader": self, @"url": audioURL}];
    if (YTMUDownloadBusy) {
        // One banner for the queue: refresh it with the new count.
        FFMpegDownloader *running = YTMUDownloadQueue.firstObject[@"downloader"];
        [running showBannerWithProgress:-1];
        return;
    }
    YTMUDownloadBusy = YES;
    [self runDownload:audioURL];
}

// Called on the main thread exactly once per finished/cancelled/failed job.
- (void)finishDownload {
    if (YTMUDownloadQueue.firstObject[@"downloader"] != self) return;
    // MobileFFmpeg delegates are global and not retained: never leave them
    // pointing at a downloader that is about to be released.
    [MobileFFmpegConfig setLogDelegate:nil];
    [MobileFFmpegConfig setStatisticsDelegate:nil];
    [YTMUDownloadQueue removeObjectAtIndex:0];
    NSDictionary *next = YTMUDownloadQueue.firstObject;
    if (next) {
        [next[@"downloader"] runDownload:next[@"url"]];
    } else {
        YTMUDownloadBusy = NO;
    }
}

- (void)showBannerWithProgress:(float)progress {
    __weak typeof(self) weakSelf = self;
    [[YTMUDownloadBanner sharedBanner] showProgressForJobID:self.tempName ?: self.mediaName
                                                      title:self.mediaName
                                                   progress:progress
                                                 queueCount:YTMUDownloadQueue.count
                                              cancelHandler:^{ [weakSelf cancelDownloading:nil]; }];
}

- (void)runDownload:(NSString *)audioURL {
    statistics = nil;
    finished = NO;
    jobID = ++YTMUDownloadJobCounter;
    YTMUDownloadCurrentJob = jobID;
    [MobileFFmpegConfig resetStatistics];
    [self setActive]; // synchronously: async left delegates on the previous job

    [self showBannerWithProgress:0];

    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *destinationURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.m4a", self.tempName]];
    NSURL *outputURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.m4a", self.mediaName]];
    NSURL *folderURL = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];
    [[NSFileManager defaultManager] createDirectoryAtURL:folderURL withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];

    [MobileFFmpegConfig setLogDelegate:self];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *quotedURL = [audioURL stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
        NSString *quotedPath = [destinationURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
        NSString *metadata = YTMUFFmpegMetadataArgumentsEx(self.trackTitle, self.trackArtist, self.trackAlbum, self.trackYear, self.trackNumber);
        NSURL *coverURL = nil;
        if (self.artworkData.length > 0) {
            coverURL = [destinationURL URLByAppendingPathExtension:@"cover.jpg"];
            [self.artworkData writeToURL:coverURL atomically:YES];
        }
        [YTMUFFmpegLock() lock];
        int returnCode = -1;
        if (coverURL) {
            NSString *quotedCover = [coverURL.path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
            returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:
                @"-y -i '%@' -i '%@' -map 0:a -map 1:v -c copy -disposition:v attached_pic %@ '%@'",
                quotedURL, quotedCover, metadata, quotedPath]];
            if (returnCode != RETURN_CODE_SUCCESS) {
                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            }
        }
        if (returnCode != RETURN_CODE_SUCCESS && returnCode != RETURN_CODE_CANCEL) {
            // Cover/metadata must never fail the download itself.
            returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:@"-y -i '%@' -c copy %@ '%@'", quotedURL, metadata, quotedPath]];
        }
        [YTMUFFmpegLock() unlock];
        if (coverURL) [[NSFileManager defaultManager] removeItemAtURL:coverURL error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->finished = YES;
            if (returnCode == RETURN_CODE_SUCCESS) {
                // Keep the previous file until the new one is in place.
                NSURL *backupURL = [outputURL URLByAppendingPathExtension:@"bak"];
                [[NSFileManager defaultManager] removeItemAtURL:backupURL error:nil];
                BOOL hadPrevious = [[NSFileManager defaultManager] fileExistsAtPath:outputURL.path];
                if (hadPrevious) [[NSFileManager defaultManager] moveItemAtURL:outputURL toURL:backupURL error:nil];
                BOOL isMoved = [[NSFileManager defaultManager] moveItemAtURL:destinationURL toURL:outputURL error:nil];
                if (isMoved) {
                    [[NSFileManager defaultManager] removeItemAtURL:backupURL error:nil];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"ReloadDataNotification" object:nil];
                    [[YTMUDownloadBanner sharedBanner] showDoneForJobID:self.tempName ?: self.mediaName title:self.mediaName];
                } else {
                    if (hadPrevious) {
                        [[NSFileManager defaultManager] moveItemAtURL:backupURL toURL:outputURL error:nil];
                    }
                    [[YTMUDownloadBanner sharedBanner] showErrorForJobID:self.tempName ?: self.mediaName title:self.mediaName message:nil];
                }
            } else if (returnCode == RETURN_CODE_CANCEL) {
                [[YTMUDownloadBanner sharedBanner] hide];

                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            } else {
                [[YTMUDownloadBanner sharedBanner] showErrorForJobID:self.tempName ?: self.mediaName title:self.mediaName message:LOC(@"DOWNLOAD_ERROR_NETWORK")];
                [UIPasteboard generalPasteboard].string = [NSString stringWithFormat:@"Command execution failed with rc=%d and output=%@.\n", returnCode, [MobileFFmpegConfig getLastCommandOutput]];
                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            }
            if (YTMUDownloadQueue.count > 1 && returnCode != RETURN_CODE_CANCEL) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ [self finishDownload]; });
            } else {
                [self finishDownload];
            }
        });
    });
}

- (void)logCallback:(long)executionId :(int)level :(NSString*)message {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSLog(@"%@", message);
    });
}

- (void)setActive {
    [MobileFFmpegConfig setLogDelegate:self];
    [MobileFFmpegConfig setStatisticsDelegate:self];
}

- (void)updateProgressDialog {
    if (finished || statistics == nil || self.duration <= 0) return;
    int timeInMilliseconds = [statistics getTime];
    if (timeInMilliseconds > 0) {
        double percentage = (timeInMilliseconds / 1000.0) / self.duration;
        [self showBannerWithProgress:(float)MIN(MAX(percentage, 0), 1)];
    }
}

- (void)cancelDownloading:(UIButton *)sender {
    if (self.backgroundJobID) {
        [[YTMUBackgroundDownloadManager sharedManager] cancelJobWithID:self.backgroundJobID];
        self.backgroundJobID = nil;
        [[YTMUDownloadBanner sharedBanner] hide];
        return;
    }
    if (finished || YTMUDownloadQueue.firstObject[@"downloader"] != self) return;
    NSUInteger job = jobID;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Global cancel must not land on the next queued job.
        if (YTMUDownloadCurrentJob == job) [MobileFFmpeg cancel];
    });
}

- (void)downloadImage:(NSURL *)link {
    if (!link) return;
    [[YTMUDownloadBanner sharedBanner] noteDownloadStartedForJobID:@"cover"];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *imageData = [NSData dataWithContentsOfURL:link];
        UIImage *image = [UIImage imageWithData:imageData];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (image) UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil);
            if (image) {
                [[YTMUDownloadBanner sharedBanner] showDoneForJobID:@"cover" title:LOC(@"SAVED_TO_PHOTOS")];
            } else {
                [[YTMUDownloadBanner sharedBanner] showErrorForJobID:@"cover" title:nil message:nil];
            }
        });
    });
}

- (void)shareMedia:(NSURL *)mediaURL {
    UIActivityViewController *activityViewController = [[UIActivityViewController alloc] initWithActivityItems:@[mediaURL] applicationActivities:nil];
    activityViewController.excludedActivityTypes = @[UIActivityTypeAssignToContact, UIActivityTypePrint];

    [activityViewController setCompletionWithItemsHandler:^(NSString *activityType, BOOL completed, NSArray *returnedItems, NSError *activityError) {
        [[NSFileManager defaultManager] removeItemAtURL:mediaURL error:nil];
    }];

    UIViewController *rootViewController = [UIApplication sharedApplication].keyWindow.rootViewController;
    [rootViewController presentViewController:activityViewController animated:YES completion:nil];
}

@end