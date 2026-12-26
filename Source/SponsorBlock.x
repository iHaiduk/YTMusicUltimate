#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import "Headers/Localization.h"
#import "Headers/YTMToastController.h"
#import "Headers/YTPlayerViewController.h"

#import "Utils/YTMUPrefs.h"
#define ytmuBool(key) YTMUBool(key)
#define ytmuInt(key) YTMUInt(key)

// sbCategoryMode: 0 = music_offtopic only (previous behavior),
// 1 = all skip categories. poi_highlight/full are not skip segments
// (actionType poi/full; the API defaults to actionType=skip), so they
// are never requested.
static NSArray<NSString *> *YTMUSBCategories(void) {
    if (ytmuInt(@"sbCategoryMode") == 1) {
        return @[@"sponsor", @"selfpromo", @"interaction", @"intro",
                 @"outro", @"preview", @"music_offtopic", @"filler"];
    }
    return @[@"music_offtopic"];
}

// First 4 hex chars of SHA-256(videoID) for the privacy-preserving
// /api/skipSegments/:sha256HashPrefix endpoint (4-32 allowed, 4
// recommended by the SponsorBlock API docs), so the videoID itself
// never reaches the server. Hex formatting adapted from YouMod's
// SponsorBlockMenu.x hash helper (GPLv3).
static NSString *YTMUSBHashPrefix(NSString *videoID) {
    NSData *data = [videoID dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSString stringWithFormat:@"%02x%02x", digest[0], digest[1]];
}

%hook YTPlayerViewController
%property (nonatomic, strong) NSMutableDictionary *sponsorBlockValues;

- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;

    self.sponsorBlockValues = [NSMutableDictionary dictionary];

    if (!YTMUEnabled() || !ytmuBool(@"sponsorBlock")) return;

    NSString *videoID = self.currentVideoID;
    if (![videoID isKindOfClass:[NSString class]] || videoID.length == 0) return;

    NSString *categories = [NSString stringWithFormat:@"%%5B%%22%@%%22%%5D",
        [YTMUSBCategories() componentsJoinedByString:@"%22%2C%22"]];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:
        [NSString stringWithFormat:@"https://sponsor.ajay.app/api/skipSegments/%@?categories=%@",
            YTMUSBHashPrefix(videoID), categories]]];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data) return;
        // Hop to main: sponsorBlockValues is read/mutated by skipSegment
        // there, and the stale check must be atomic with the write
        // relative to track changes.
        dispatch_async(dispatch_get_main_queue(), ^{
        if (![videoID isEqual:self.currentVideoID]) return;

        // Prefix response: [{videoID, segments: [{UUID, category, segment, ...}]}].
        // A miss returns 404 with a plain-text body, so validate every level.
        id jsonResponse = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![jsonResponse isKindOfClass:[NSArray class]]) return;

        NSArray *videoSegments = nil;
        for (id entry in jsonResponse) {
            if ([entry isKindOfClass:[NSDictionary class]]
                && [entry[@"videoID"] isEqual:videoID]
                && [entry[@"segments"] isKindOfClass:[NSArray class]]) {
                videoSegments = entry[@"segments"];
                break;
            }
        }
        if (!videoSegments) return;

        NSMutableDictionary *segments = [NSMutableDictionary dictionary];
        for (id segmentDict in videoSegments) {
            if (![segmentDict isKindOfClass:[NSDictionary class]]) continue;
            NSString *uuid = segmentDict[@"UUID"];
            if ([uuid isKindOfClass:[NSString class]]) {
                [segments setObject:@(1) forKey:uuid];
            }
        }

        [self.sponsorBlockValues setObject:videoSegments forKey:videoID];
        [self.sponsorBlockValues setObject:segments forKey:@"segments"];
        });
    }] resume];
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;

    [self skipSegment];
}

- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;

    [self skipSegment];
}

%new
- (void)skipSegment {
    if (YTMUEnabled() && ytmuBool(@"sponsorBlock")
        && [self.sponsorBlockValues isKindOfClass:[NSDictionary class]]
        && self.currentVideoID) {
        NSArray *sponsorBlockValues = [self.sponsorBlockValues objectForKey:self.currentVideoID];
        NSMutableDictionary *segmentSkipValues = [self.sponsorBlockValues objectForKey:@"segments"];
        if (![sponsorBlockValues isKindOfClass:[NSArray class]]
            || ![segmentSkipValues isKindOfClass:[NSMutableDictionary class]]) return;

        NSArray<NSString *> *categories = YTMUSBCategories();

        for (NSDictionary *jsonDictionary in sponsorBlockValues) {
            if (![jsonDictionary isKindOfClass:[NSDictionary class]]) continue;
            NSString *uuid = [jsonDictionary objectForKey:@"UUID"];
            NSArray *segment = [jsonDictionary objectForKey:@"segment"];
            if (![uuid isKindOfClass:[NSString class]]
                || ![segment isKindOfClass:[NSArray class]] || segment.count < 2
                || ![segment[0] isKindOfClass:[NSNumber class]]
                || ![segment[1] isKindOfClass:[NSNumber class]]) continue;

            NSNumber *segmentSkipValue = [segmentSkipValues objectForKey:uuid];

            if (segmentSkipValue && [segmentSkipValue isEqual:@(1)]
                && [categories containsObject:[jsonDictionary objectForKey:@"category"]]
                && self.currentVideoMediaTime >= [segment[0] floatValue]
                && self.currentVideoMediaTime <= ([segment[1] floatValue] - 1)) {

                [segmentSkipValues setObject:@(0) forKey:uuid];
                [self.sponsorBlockValues setObject:segmentSkipValues forKey:@"segments"];

                GOOHUDMessageAction *unskipAction = [[%c(GOOHUDMessageAction) alloc] init];
                unskipAction.title = LOC(@"UNSKIP");
                [unskipAction setHandler:^ {
                    [self seekToTime:[segment[0] floatValue]];
                }];
                
                GOOHUDMessageAction *skipAction = [[%c(GOOHUDMessageAction) alloc] init];
                skipAction.title = LOC(@"SKIP");
                [skipAction setHandler:^ {
                    [self seekToTime:[segment[1] floatValue]];

                    [[%c(YTMToastController) alloc] showMessage:LOC(@"SEGMENT_SKIPPED") HUDMessageAction:unskipAction infoType:0 duration:ytmuInt(@"sbDuration")];
                }];

                if (ytmuInt(@"sbSkipMode") == 0) {
                    [self seekToTime:[segment[1] floatValue]];

                    [[%c(YTMToastController) alloc] showMessage:LOC(@"SEGMENT_SKIPPED") HUDMessageAction:unskipAction infoType:0 duration:ytmuInt(@"sbDuration")];
                }

                else {
                    [[%c(YTMToastController) alloc] showMessage:LOC(@"FOUND_SEGMENT") HUDMessageAction:skipAction infoType:0 duration:ytmuInt(@"sbDuration")];
                }
                break; // one segment per tick: overlapping segments must not seek twice
            }
        }
    }
}
%end

%ctor {
    if (!YTMUAllPrefs()[@"sbSkipMode"]) YTMUSetObject(@(0), @"sbSkipMode");
    if (!YTMUAllPrefs()[@"sbDuration"]) YTMUSetObject(@(10), @"sbDuration");
    if (!YTMUAllPrefs()[@"sbCategoryMode"]) YTMUSetObject(@(0), @"sbCategoryMode");
}
