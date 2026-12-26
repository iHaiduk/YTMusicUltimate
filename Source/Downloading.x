#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FFMpegDownloader.h"
#import "Headers/YTIPlayerOverlayRenderer.h"
#import "Headers/YTIPlayerOverlayActionSupportedRenderers.h"
#import "Headers/YTMNowPlayingViewController.h"
#import "Headers/YTPlayerView.h"
#import "Headers/YTIThumbnailDetails_Thumbnail.h"
#import "Headers/YTIFormatStream.h"
#import "Headers/YTAlertView.h"
#import "Headers/ELMNodeController.h"

#import "Utils/YTMUPrefs.h"
#import <objc/runtime.h>

@interface UIView ()
- (UIViewController *)_viewControllerForAncestor;
@end

@interface YTMNowPlayingViewController (YTMUDownloadedPill)
- (void)ytmuRefreshDownloadedPill;
@end

// -[YTPlayerViewController playerResponse] is gone in YT Music 9.23; -contentPlayerResponse replaces it.
// Calling the old selector raises "unrecognized selector" and aborts the app, so probe first.
static YTPlayerResponse *YTMUPlayerResponse(YTPlayerViewController *playerVC) {
    if ([playerVC respondsToSelector:@selector(contentPlayerResponse)]) return playerVC.contentPlayerResponse;
    if ([playerVC respondsToSelector:@selector(playerResponse)]) return playerVC.playerResponse;
    return nil;
}

// Best-effort album/year/track extraction. The player response does
// not document these in our headers, so probe the known shapes with
// KVC inside @try: microformat publish date gives the year; album and
// track number appear on some responses/queue items. Anything missing
// stays empty and the file simply has no album, like before.
static id YTMUProbe(id object, NSString *key) {
    if (!object || [object isKindOfClass:[NSNull class]]) return nil;
    @try { return [object valueForKey:key]; } @catch (NSException *e) { return nil; }
}
static NSString *YTMUProbeString(id object, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id value = YTMUProbe(object, key);
        if ([value isKindOfClass:[NSString class]] && [value length] > 0) return value;
        if ([value isKindOfClass:[NSNumber class]]) return [value stringValue];
    }
    return nil;
}

@interface ELMTouchCommandPropertiesHandler : NSObject
- (void)downloadAudio:(YTPlayerViewController *)playerResponse;
- (NSString *)getURLFromManifest:(NSURL *)manifest;
@end

%hook ELMTouchCommandPropertiesHandler
- (void)handleTap {

    if (class_getInstanceVariable([self class], "_controller") == NULL) {
        return %orig;
    }


    if (class_getInstanceVariable([self class], "_tapRecognizer") == NULL) {
        return %orig;
    }

    ELMNodeController *node = YTMUSafeValue(self, @"_controller");
    UIGestureRecognizer *tapRecognizer = YTMUSafeValue(self, @"_tapRecognizer");

    if (![node.key isEqualToString:@"music_download_badge_1"]) {
        return %orig;
    }

    if (![tapRecognizer.view._viewControllerForAncestor isKindOfClass:%c(YTMNowPlayingViewController)]) {
        return %orig;
    }

    YTMNowPlayingViewController *playingVC = (YTMNowPlayingViewController *)tapRecognizer.view._viewControllerForAncestor;
    YTMWatchViewController *watchVC = (YTMWatchViewController *)playingVC.parentViewController;
    YTPlayerViewController *playerVC = watchVC.playerViewController;
    YTPlayerResponse *playerResponse = YTMUPlayerResponse(playerVC);

    if (playerResponse) {
        // Tap = download audio right away at the best available
        // quality, cover embedded as metadata. No action sheet.
        // downloadAudio toggle off keeps the native (Premium) flow.
        if (YTMU(@"downloadAudio")) {
            [self downloadAudio:playerVC];
        } else {
            return %orig;
        }
    } else {
        YTAlertView *alertView = [%c(YTAlertView) infoDialog];
        alertView.title = LOC(@"DONT_RUSH");
        alertView.subtitle = LOC(@"DONT_RUSH_DESC");
        [alertView show];
    }
}

%new
- (void)downloadAudio:(YTPlayerViewController *)playerVC {
    YTPlayerResponse *playerResponse = YTMUPlayerResponse(playerVC);
    NSString *title = [playerResponse.playerData.videoDetails.title stringByReplacingOccurrencesOfString:@"/" withString:@""];
    NSString *author = [playerResponse.playerData.videoDetails.author stringByReplacingOccurrencesOfString:@"/" withString:@""];
    NSString *urlStr = playerResponse.playerData.streamingData.hlsManifestURL;
    NSString *videoID = playerVC.contentVideoID;
    if (title.length == 0) title = videoID;
    if (author.length == 0) author = @"Unknown";

    if (title.length == 0 || urlStr.length == 0 || ![NSURL URLWithString:urlStr]) {
        YTAlertView *alertView = [%c(YTAlertView) infoDialog];
        alertView.title = LOC(@"OOPS");
        alertView.subtitle = LOC(@"LINK_NOT_FOUND");
        [alertView show];
        return;
    }

    FFMpegDownloader *ffmpeg = [[FFMpegDownloader alloc] init];
    ffmpeg.tempName = videoID.length > 0 ? videoID : [NSString stringWithFormat:@"%@ - %@", author, title];
    ffmpeg.mediaName = [NSString stringWithFormat:@"%@ - %@", author, title];
    ffmpeg.trackTitle = title;
    ffmpeg.trackArtist = author;
    id playerData = playerResponse.playerData;
    id videoDetails = YTMUProbe(playerData, @"videoDetails");
    id microformat = YTMUProbe(playerData, @"microformat");
    id microRenderer = YTMUProbe(microformat, @"playerMicroformatRenderer") ?: microformat;
    ffmpeg.trackAlbum = YTMUProbeString(videoDetails, @[@"album", @"albumName", @"albumTitle"])
        ?: YTMUProbeString(microRenderer, @[@"album", @"albumName"]);
    NSString *dateString = YTMUProbeString(microRenderer,
        @[@"publishDate", @"uploadDate", @"releaseDate", @"datePublished"])
        ?: YTMUProbeString(videoDetails, @[@"publishDate", @"uploadDate", @"releaseDate"]);
    if (dateString.length >= 4) {
        NSInteger year = [[dateString substringToIndex:4] integerValue];
        if (year >= 1900 && year <= 2100) ffmpeg.trackYear = year;
    }
    NSString *trackString = YTMUProbeString(videoDetails,
        @[@"trackNumber", @"trackIndex", @"indexInAlbum"]);
    if (trackString) ffmpeg.trackNumber = trackString.integerValue;
    ffmpeg.duration = round(playerVC.currentVideoTotalMediaTime);

    NSMutableArray *thumbnailsArray = playerResponse.playerData.videoDetails.thumbnail.thumbnailsArray;
    NSString *thumbnailURL = [(YTIThumbnailDetails_Thumbnail *)[thumbnailsArray lastObject] URL];

    // Manifest + cover are network fetches: keep them off the main thread.
    // FFMpegDownloader queues the job, so several tracks can be queued while
    // one is downloading; they run one at a time (MobileFFmpeg is global).
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *extractedURL = [self getURLFromManifest:[NSURL URLWithString:urlStr]];
        NSData *imageData = thumbnailURL.length > 0 ? [NSData dataWithContentsOfURL:[NSURL URLWithString:thumbnailURL]] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (extractedURL.length == 0) {
                YTAlertView *alertView = [%c(YTAlertView) infoDialog];
                alertView.title = LOC(@"OOPS");
                alertView.subtitle = LOC(@"LINK_NOT_FOUND");
                [alertView show];
                return;
            }
            ffmpeg.artworkData = imageData;
            if (imageData) {
                NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
                NSURL *folderURL = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];
                [[NSFileManager defaultManager] createDirectoryAtURL:folderURL withIntermediateDirectories:YES attributes:nil error:nil];
                NSURL *coverURL = [folderURL URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ - %@.png", author, title]];
                [imageData writeToURL:coverURL atomically:YES];
            }
            [ffmpeg downloadAudio:extractedURL];
        });
    });
}

%new
- (NSString *)getURLFromManifest:(NSURL *)manifest {
    if (!manifest) return nil;
    NSData *manifestData = [NSData dataWithContentsOfURL:manifest];
    if (manifestData.length == 0) return nil;
    NSString *manifestString = [[NSString alloc] initWithData:manifestData encoding:NSUTF8StringEncoding];
    NSArray *manifestLines = [manifestString componentsSeparatedByString:@"\n"];

    // Collect every audio rendition actually present in the manifest, with
    // the BANDWIDTH of the variant streams referencing its group, then pick
    // always the best rendition present. Group IDs are
    // itag-like (234/233 are the known pair); nothing is assumed beyond what
    // the manifest lists. (Approach of ranking real formats by bitrate
    // follows YouMod's YMFormats.x, GPLv3.)
    NSMutableDictionary<NSString *, NSString *> *urlByGroup = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *bandwidthByGroup = [NSMutableDictionary dictionary];
    for (NSString *line in manifestLines) {
        if ([line containsString:@"TYPE=AUDIO"] && [line containsString:@"GROUP-ID=\""]) {
            NSString *groupID = [[[[line componentsSeparatedByString:@"GROUP-ID=\""] lastObject] componentsSeparatedByString:@"\""] firstObject];
            NSRange startRange = [line rangeOfString:@"https://"];
            NSRange endRange = [line rangeOfString:@"index.m3u8"];
            if (groupID.length > 0 && startRange.location != NSNotFound && endRange.location != NSNotFound && endRange.location > startRange.location) {
                NSRange targetRange = NSMakeRange(startRange.location, NSMaxRange(endRange) - startRange.location);
                if (!urlByGroup[groupID]) urlByGroup[groupID] = [line substringWithRange:targetRange];
            }
        } else if ([line hasPrefix:@"#EXT-X-STREAM-INF:"] && [line containsString:@"AUDIO=\""] && [line containsString:@"BANDWIDTH="]) {
            NSString *groupID = [[[[line componentsSeparatedByString:@"AUDIO=\""] lastObject] componentsSeparatedByString:@"\""] firstObject];
            NSString *attrs = [line stringByReplacingOccurrencesOfString:@"AVERAGE-BANDWIDTH=" withString:@""];
            long long bandwidth = [[[[attrs componentsSeparatedByString:@"BANDWIDTH="] lastObject] componentsSeparatedByString:@","] firstObject].longLongValue;
            if (groupID.length > 0 && bandwidth > bandwidthByGroup[groupID].longLongValue) {
                bandwidthByGroup[groupID] = @(bandwidth);
            }
        }
    }
    if (urlByGroup.count == 0) return nil;

    NSInteger quality = 0; // best available, by design
    NSArray<NSString *> *groups = urlByGroup.allKeys;
    BOOL allHaveBandwidth = YES;
    for (NSString *groupID in groups) if (bandwidthByGroup[groupID].longLongValue <= 0) allHaveBandwidth = NO;

    if (allHaveBandwidth) {
        NSArray<NSString *> *sorted = [groups sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [bandwidthByGroup[a] compare:bandwidthByGroup[b]];
        }];
        NSUInteger index = quality == 0 ? sorted.count - 1 : (quality == 2 ? 0 : (sorted.count - 1) / 2);
        return urlByGroup[sorted[index]];
    }

    // No bandwidth data: known pair in quality order, then any other group.
    NSArray *preferred = quality == 0 ? @[@"234", @"233"] : @[@"233", @"234"];
    for (NSString *groupID in preferred) if (urlByGroup[groupID]) return urlByGroup[groupID];
    return urlByGroup[groups.firstObject];
}

%end

%ctor {
    if (!YTMUAllPrefs()[@"backgroundDownload"]) YTMUSetObject(@(1), @"backgroundDownload");
}

// "Already downloaded" indicator: a small pill in Now Playing when the
// current track's file is already in the library, so the user sees
// the state before tapping download (the tap itself also no-ops with
// a banner, see FFMpegDownloader).
%hook YTPlayerViewController
- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"YTMUTrackChanged" object:nil];
}
%end

%hook YTMNowPlayingViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!YTMU(@"downloadAudio")) {
        [self.view viewWithTag:0x59544D55].hidden = YES;
        return;
    }
    if (!objc_getAssociatedObject(self, "ytmuDownloadedPillObserved")) {
        objc_setAssociatedObject(self, "ytmuDownloadedPillObserved", @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(ytmuRefreshDownloadedPill)
            name:@"YTMUTrackChanged" object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(ytmuRefreshDownloadedPill)
            name:@"YTMUDownloadQueueChanged" object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(ytmuRefreshDownloadedPill)
            name:@"ReloadDataNotification" object:nil];
    }
    [self ytmuRefreshDownloadedPill];
}

%new
- (void)ytmuRefreshDownloadedPill {
    if (!YTMU(@"downloadAudio")) {
        [self.view viewWithTag:0x59544D55].hidden = YES;
        return;
    }
    UILabel *pill = [self.view viewWithTag:0x59544D55];
    if (!pill) {
        pill = [[UILabel alloc] init];
        pill.tag = 0x59544D55;
        pill.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        pill.textColor = [UIColor whiteColor];
        pill.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.85];
        pill.layer.cornerRadius = 12;
        pill.layer.masksToBounds = YES;
        pill.textAlignment = NSTextAlignmentCenter;
        pill.translatesAutoresizingMaskIntoConstraints = NO;
        pill.userInteractionEnabled = NO;
        [self.view addSubview:pill];
        [NSLayoutConstraint activateConstraints:@[
            [pill.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
            [pill.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [pill.heightAnchor constraintEqualToConstant:24],
            [pill.widthAnchor constraintGreaterThanOrEqualToConstant:120],
        ]];
    }
    pill.text = [NSString stringWithFormat:@"  \u2713 %@  ", LOC(@"ALREADY_DOWNLOADED")];
    BOOL downloaded = NO;
    @try {
        YTMWatchViewController *watchVC = (YTMWatchViewController *)self.parentViewController;
        YTPlayerResponse *response = YTMUPlayerResponse(watchVC.playerViewController);
        NSString *title = [response.playerData.videoDetails.title
                           stringByReplacingOccurrencesOfString:@"/" withString:@""];
        NSString *author = [response.playerData.videoDetails.author
                            stringByReplacingOccurrencesOfString:@"/" withString:@""];
        if (title.length > 0 && author.length > 0) {
            NSURL *documentsURL = [[[NSFileManager defaultManager]
                URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
            for (NSString *ext in @[@"m4a", @"mp3"]) {
                NSURL *fileURL = [documentsURL URLByAppendingPathComponent:
                    [NSString stringWithFormat:@"YTMusicUltimate/%@ - %@.%@", author, title, ext]];
                if ([[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
                    downloaded = YES; break;
                }
            }
        }
    } @catch (NSException *e) {}
    pill.hidden = !downloaded;
    if (!pill.hidden) [self.view bringSubviewToFront:pill];
}
%end
