#import "FFMpegDownloader.h"
#import "Utils/YTMUPrefs.h"
#import "Utils/YTMUBackgroundDownload.h"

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
    // Background download is on unless explicitly turned off: the
    // system transfers HLS segments, so locking the screen or leaving
    // the app no longer freezes the download. The manager falls back
    // to the legacy in-process path for unusable playlists.
    BOOL background = YTMUAllPrefs()[@"backgroundDownload"] == nil || YTMUBool(@"backgroundDownload");
    if (background && self.tempName.length > 0) {
        self.backgroundJobID = self.tempName;
        if (!self.hud) self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
        self.hud.mode = MBProgressHUDModeAnnularDeterminate;
        self.hud.progress = 0;
        self.hud.label.text = LOC(@"DOWNLOADING");
        [self.hud.button setTitle:LOC(@"CANCEL") forState:UIControlStateNormal];
        [self.hud.button removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
        [self.hud.button addTarget:self action:@selector(cancelDownloading:) forControlEvents:UIControlEventTouchUpInside];
        // The manager retains owner (self) until a terminal state, so
        // the HUD Cancel target and this fallback stay alive.
        [[YTMUBackgroundDownloadManager sharedManager]
            enqueueJobWithID:self.tempName
                   mediaName:self.mediaName
                    duration:self.duration
                 playlistURL:audioURL
                         hud:self.hud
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
        // No second HUD: the running job's HUD shows how many are in line.
        FFMpegDownloader *running = YTMUDownloadQueue.firstObject[@"downloader"];
        running.hud.label.text = [NSString stringWithFormat:@"%@ (%lu)", LOC(@"DOWNLOADING"), (unsigned long)YTMUDownloadQueue.count];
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

- (void)runDownload:(NSString *)audioURL {
    statistics = nil;
    finished = NO;
    jobID = ++YTMUDownloadJobCounter;
    YTMUDownloadCurrentJob = jobID;
    [MobileFFmpegConfig resetStatistics];
    [self setActive]; // synchronously: async left delegates on the previous job

    if (!self.hud) self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
    self.hud.mode = MBProgressHUDModeAnnularDeterminate;
    self.hud.progress = 0;
    self.hud.detailsLabel.text = nil;
    self.hud.label.text = YTMUDownloadQueue.count > 1
        ? [NSString stringWithFormat:@"%@ (%lu)", LOC(@"DOWNLOADING"), (unsigned long)YTMUDownloadQueue.count]
        : LOC(@"DOWNLOADING");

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
        [YTMUFFmpegLock() lock];
        int returnCode = [MobileFFmpeg execute:[NSString stringWithFormat:@"-i '%@' -c copy '%@'", quotedURL, quotedPath]];
        [YTMUFFmpegLock() unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            self->finished = YES;
            if (returnCode == RETURN_CODE_SUCCESS) {
                [self.hud hideAnimated:YES];
                // Keep the previous file until the new one is in place.
                NSURL *backupURL = [outputURL URLByAppendingPathExtension:@"bak"];
                [[NSFileManager defaultManager] removeItemAtURL:backupURL error:nil];
                BOOL hadPrevious = [[NSFileManager defaultManager] fileExistsAtPath:outputURL.path];
                if (hadPrevious) [[NSFileManager defaultManager] moveItemAtURL:outputURL toURL:backupURL error:nil];
                BOOL isMoved = [[NSFileManager defaultManager] moveItemAtURL:destinationURL toURL:outputURL error:nil];
                if (isMoved) {
                    [[NSFileManager defaultManager] removeItemAtURL:backupURL error:nil];
                } else if (hadPrevious) {
                    [[NSFileManager defaultManager] moveItemAtURL:backupURL toURL:outputURL error:nil];
                }

                if (isMoved) {
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"ReloadDataNotification" object:nil];
                    self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
                    self.hud.mode = MBProgressHUDModeCustomView;
                    self.hud.label.text = LOC(@"DONE");
                    self.hud.label.numberOfLines = 0;

                    UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"checkmark"]];
                    checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
                    self.hud.customView = checkmarkImageView;

                    [self.hud hideAnimated:YES afterDelay:YTMUDownloadQueue.count > 1 ? 1.0 : 3.0];
                } else {
                    self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
                    self.hud.mode = MBProgressHUDModeCustomView;
                    [self.hud.button setTitle:nil forState:UIControlStateNormal];
                    self.hud.label.text = LOC(@"OOPS");
                    self.hud.customView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"xmark"]];
                    [self.hud hideAnimated:YES afterDelay:3.0];
                }
            } else if (returnCode == RETURN_CODE_CANCEL) {
                [self.hud hideAnimated:YES];

                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            } else {
                if (self.hud && self.hud.mode == MBProgressHUDModeAnnularDeterminate) {
                    self.hud.mode = MBProgressHUDModeCustomView;
                    [self.hud.button setTitle:nil forState:UIControlStateNormal];
                    self.hud.label.text = LOC(@"OOPS");
                    self.hud.label.numberOfLines = 0;

                    UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:@"xmark"]];
                    checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
                    self.hud.customView = checkmarkImageView;

                    [self.hud hideAnimated:YES afterDelay:3.0];
                    [UIPasteboard generalPasteboard].string = [NSString stringWithFormat:@"Command execution failed with rc=%d and output=%@.\n", returnCode, [MobileFFmpegConfig getLastCommandOutput]];
                }

                [[NSFileManager defaultManager] removeItemAtURL:destinationURL error:nil];
            }
            [self finishDownload];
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
    if (statistics == nil) {
        return;
    }

    int timeInMilliseconds = [statistics getTime];
    if (timeInMilliseconds > 0) {
        double totalVideoDuration = self.duration;
        double timeInSeconds = timeInMilliseconds / 1000.0;
        double percentage = timeInSeconds / totalVideoDuration;

        if (self.hud && self.hud.mode == MBProgressHUDModeAnnularDeterminate) {
            self.hud.progress = percentage;
            self.hud.detailsLabel.text = [NSString stringWithFormat:@"%d%%", (int)(percentage * 100)];
            [self.hud.button setTitle:LOC(@"CANCEL") forState:UIControlStateNormal];
            if (self.hud.button.tag != 997) {
                self.hud.button.tag = 997;
                [self.hud.button addTarget:self action:@selector(cancelDownloading:) forControlEvents:UIControlEventTouchUpInside];
            }

            UIButton *cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
            [cancelButton setTag:998];
            UIImage *cancelImage = [[UIImage systemImageNamed:@"x.circle"] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
            [cancelButton setImage:cancelImage forState:UIControlStateNormal];
            [cancelButton setTintColor:[[UIColor labelColor] colorWithAlphaComponent:0.7]];
            [cancelButton addTarget:self action:@selector(cancelHUD:) forControlEvents:UIControlEventTouchUpInside];

            UIView *buttonSuperview = self.hud.button.superview;
            if (![buttonSuperview viewWithTag:998]) {
                [buttonSuperview addSubview:cancelButton];

                cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
                [NSLayoutConstraint activateConstraints:@[
                    [cancelButton.topAnchor constraintEqualToAnchor:buttonSuperview.topAnchor constant:5.0],
                    [cancelButton.leadingAnchor constraintEqualToAnchor:buttonSuperview.leadingAnchor constant:5.0],
                    [cancelButton.widthAnchor constraintEqualToConstant:17.0],
                    [cancelButton.heightAnchor constraintEqualToConstant:17.0]
                ]];
            }
        }
    }
}

- (void)cancelDownloading:(UIButton *)sender {
    if (self.backgroundJobID) {
        [[YTMUBackgroundDownloadManager sharedManager] cancelJobWithID:self.backgroundJobID];
        self.backgroundJobID = nil;
        [self.hud hideAnimated:YES];
        return;
    }
    if (finished || YTMUDownloadQueue.firstObject[@"downloader"] != self) return;
    NSUInteger job = jobID;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        // Global cancel must not land on the next queued job.
        if (YTMUDownloadCurrentJob == job) [MobileFFmpeg cancel];
    });
}

- (void)cancelHUD:(UIButton *)sender {
    [self.hud hideAnimated:YES];
}

- (void)downloadImage:(NSURL *)link {
    if (!link) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *imageData = [NSData dataWithContentsOfURL:link];
        UIImage *image = [UIImage imageWithData:imageData];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (image) UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil);
            self.hud = [MBProgressHUD showHUDAddedTo:[UIApplication sharedApplication].keyWindow animated:YES];
            self.hud.mode = MBProgressHUDModeCustomView;
            self.hud.label.text = image ? LOC(@"SAVED_TO_PHOTOS") : LOC(@"OOPS");

            UIImageView *checkmarkImageView = [[UIImageView alloc] initWithImage:[self imageWithSystemIconNamed:image ? @"checkmark" : @"xmark"]];
            checkmarkImageView.contentMode = UIViewContentModeScaleAspectFit;
            self.hud.customView = checkmarkImageView;

            [self.hud hideAnimated:YES afterDelay:2.0];
        });
    });
}

- (UIImage *)imageWithSystemIconNamed:(NSString *)iconName {
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(36, 36)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererContext) {
        UIImage *iconImage = [UIImage systemImageNamed:iconName];
        UIView *imageView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 36, 36)];
        UIImageView *iconImageView = [[UIImageView alloc] initWithImage:iconImage];
        iconImageView.contentMode = UIViewContentModeScaleAspectFit;
        iconImageView.clipsToBounds = YES;
        iconImageView.tintColor = [[UIColor labelColor] colorWithAlphaComponent:0.7f];
        iconImageView.frame = imageView.bounds;

        [imageView addSubview:iconImageView];
        [imageView.layer renderInContext:rendererContext.CGContext];
    }];
    return image;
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