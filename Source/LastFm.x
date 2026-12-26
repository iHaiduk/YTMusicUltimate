#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import "Headers/YTPlayerViewController.h"
#import "Utils/YTMUPrefs.h"

// Last.fm scrobbling. Credentials (lastfmApiKey / lastfmSecret /
// lastfmSessionKey) are entered by the user in settings; nothing is
// embedded. Without lastfmEnabled and all three keys no request is sent.

static NSString *lfVideoID;
static NSString *lfArtist;
static NSString *lfTitle;
static NSTimeInterval lfStartTime; // wall-clock start of this play
static NSTimeInterval lfDuration;
static NSTimeInterval lfListened;  // accumulated media time, seeks excluded
static NSTimeInterval lfPrevMediaTime;
static BOOL lfNowPlayingSent;
static BOOL lfScrobbled;
static BOOL lfNowPlayingInFlight;
static BOOL lfScrobbleInFlight;
static NSTimeInterval lfLastAttempt; // throttles retries after a failed send
static NSString *lfSentArtist;       // what updateNowPlaying last carried
static NSString *lfSentTitle;

// -[YTPlayerViewController playerResponse] is gone in YT Music 9.23;
// -contentPlayerResponse replaces it (same probe as Downloading.x).
static YTPlayerResponse *LFPlayerResponse(YTPlayerViewController *playerVC) {
    if ([playerVC respondsToSelector:@selector(contentPlayerResponse)]) return playerVC.contentPlayerResponse;
    if ([playerVC respondsToSelector:@selector(playerResponse)]) return playerVC.playerResponse;
    return nil;
}

static NSString *LFTrimmed(NSString *value) {
    return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
}

static BOOL LFReady(NSString **apiKey, NSString **secret, NSString **sessionKey) {
    if (!YTMUEnabled() || !YTMUBool(@"lastfmEnabled")) return NO;
    *apiKey = LFTrimmed(YTMUString(@"lastfmApiKey"));
    *secret = LFTrimmed(YTMUString(@"lastfmSecret"));
    *sessionKey = LFTrimmed(YTMUString(@"lastfmSessionKey"));
    return (*apiKey).length && (*secret).length && (*sessionKey).length;
}

static NSString *LFMD5(NSString *input) {
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

static NSString *LFEscape(NSString *value) {
    static NSCharacterSet *allowed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allowed = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed];
}

// Signs and POSTs one Last.fm method; completion(YES) only on HTTP 200
// without an error payload, so failed sends are retried on later ticks.
// api_sig = md5(name+value for params sorted by name, format excluded, + secret)
static BOOL LFSend(NSString *method, NSDictionary<NSString *, NSString *> *extra, void (^completion)(BOOL ok)) {
    NSString *apiKey, *secret, *sessionKey;
    if (!LFReady(&apiKey, &secret, &sessionKey)) return NO;

    NSMutableDictionary *params = [extra mutableCopy];
    params[@"method"] = method;
    params[@"api_key"] = apiKey;
    params[@"sk"] = sessionKey;

    NSMutableString *signing = [NSMutableString string];
    for (NSString *name in [params.allKeys sortedArrayUsingSelector:@selector(compare:)])
        [signing appendFormat:@"%@%@", name, params[name]];
    [signing appendString:secret];
    params[@"api_sig"] = LFMD5(signing);
    params[@"format"] = @"json"; // not part of the signature

    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *name in params)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", LFEscape(name), LFEscape(params[name])]];

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://ws.audioscrobbler.com/2.0/"]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];

    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [(NSHTTPURLResponse *)response statusCode];
            BOOL ok = !error && status == 200;
            if (ok && data) { // Last.fm reports errors in JSON too
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:[NSDictionary class]] && json[@"error"]) ok = NO;
            }
            if (!ok)
                NSLog(@"[YTMU LastFm] %@ failed: status %ld %@", method, (long)status, error ?: @"");
            dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(ok); });
        }] resume];
    return YES;
}

static NSDictionary *LFTrackParams(void) {
    NSMutableDictionary *params = [@{@"artist": lfArtist, @"track": lfTitle} mutableCopy];
    if (lfDuration > 0) params[@"duration"] = [NSString stringWithFormat:@"%lld", (long long)llround(lfDuration)];
    return params;
}

static void LFMaybeSend(void) {
    if (!lfArtist.length || !lfTitle.length || lfDuration <= 30) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - lfLastAttempt < 30) return; // retry throttle after failures
    BOOL metadataChanged = ![lfArtist isEqualToString:lfSentArtist] || ![lfTitle isEqualToString:lfSentTitle];
    if ((!lfNowPlayingSent || metadataChanged) && !lfNowPlayingInFlight) {
        lfNowPlayingInFlight = YES;
        lfLastAttempt = now;
        NSString *artist = lfArtist, *title = lfTitle, *videoID = lfVideoID;
        BOOL dispatched = LFSend(@"track.updateNowPlaying", LFTrackParams(), ^(BOOL ok) {
            if (![videoID isEqualToString:lfVideoID]) return; // stale play
            lfNowPlayingInFlight = NO;
            if (ok) { lfNowPlayingSent = YES; lfSentArtist = artist; lfSentTitle = title; }
        });
        if (!dispatched) lfNowPlayingInFlight = NO;
    }
    // Last.fm rule: scrobble after half the track or 4 minutes, tracks > 30s.
    if (!lfScrobbled && !lfScrobbleInFlight &&
        (lfListened >= lfDuration / 2 || lfListened >= 240)) {
        NSMutableDictionary *params = [LFTrackParams() mutableCopy];
        params[@"timestamp"] = [NSString stringWithFormat:@"%lld", (long long)lfStartTime];
        lfScrobbleInFlight = YES;
        lfLastAttempt = now;
        NSString *videoID = lfVideoID;
        BOOL dispatched = LFSend(@"track.scrobble", params, ^(BOOL ok) {
            if (![videoID isEqualToString:lfVideoID]) return; // stale play
            lfScrobbleInFlight = NO;
            if (ok) lfScrobbled = YES;
        });
        if (!dispatched) lfScrobbleInFlight = NO;
    }
}

// Starts tracking a new play. Metadata may lag activation, so artist/title
// are (re)read on every time change until present.
static void LFStartPlay(YTPlayerViewController *playerVC) {
    lfVideoID = [playerVC.currentVideoID copy];
    lfArtist = nil;
    lfTitle = nil;
    lfStartTime = [NSDate date].timeIntervalSince1970; // session start, not track start (resume-safe)
    lfDuration = playerVC.currentVideoTotalMediaTime;
    lfListened = 0;
    lfPrevMediaTime = playerVC.currentVideoMediaTime;
    lfNowPlayingSent = NO;
    lfScrobbled = NO;
    lfNowPlayingInFlight = NO;
    lfScrobbleInFlight = NO;
    lfLastAttempt = 0;
    lfSentArtist = nil;
    lfSentTitle = nil;
}

static void LFFillMetadata(YTPlayerViewController *playerVC) {
    // Re-read every tick until scrobbled: at activation the response may
    // still describe the previous track; a correction re-sends nowPlaying.
    if (lfScrobbled) return;
    YTIVideoDetails *details = LFPlayerResponse(playerVC).playerData.videoDetails;
    NSString *title = LFTrimmed(details.title);
    NSString *artist = LFTrimmed(details.author);
    if ([artist hasSuffix:@" - Topic"]) // auto-generated YTM artist channels
        artist = [artist substringToIndex:artist.length - @" - Topic".length];
    if (!artist.length) { // fall back to "Artist - Title", else skip the track
        NSRange sep = [title rangeOfString:@" - "];
        if (sep.location == NSNotFound) return;
        artist = LFTrimmed([title substringToIndex:sep.location]);
        title = LFTrimmed([title substringFromIndex:sep.location + sep.length]);
    }
    if (artist.length && title.length) {
        lfArtist = artist;
        lfTitle = title;
    }
}

static void LFOnTimeChange(YTPlayerViewController *playerVC) {
    if (!YTMUEnabled() || !YTMUBool(@"lastfmEnabled")) { lfVideoID = nil; return; }
    NSString *videoID = playerVC.currentVideoID;
    if (!videoID.length) return;
    NSTimeInterval mediaTime = playerVC.currentVideoMediaTime;

    if (![videoID isEqualToString:lfVideoID]) {
        LFStartPlay(playerVC);
    } else if (mediaTime < lfPrevMediaTime - 5 && mediaTime < 10 && lfListened > 10) {
        LFStartPlay(playerVC); // same track repeated from the start: new play
    } else {
        NSTimeInterval delta = mediaTime - lfPrevMediaTime;
        if (delta > 0 && delta < 10) lfListened += delta; // ignore seeks
        lfPrevMediaTime = mediaTime;
    }
    if (playerVC.currentVideoTotalMediaTime > 0)
        lfDuration = playerVC.currentVideoTotalMediaTime;
    LFFillMetadata(playerVC);
    LFMaybeSend();
}

%hook YTPlayerViewController

- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;
    if (!YTMUEnabled() || !YTMUBool(@"lastfmEnabled")) { lfVideoID = nil; return; }
    if (!self.currentVideoID.length) return;
    // Same track re-activated after a scrobble, or restarted near zero
    // after real listening, is a new play; returning to the player
    // mid-play keeps state.
    BOOL sameID = [self.currentVideoID isEqualToString:lfVideoID];
    BOOL restarted = sameID && self.currentVideoMediaTime < 10 && lfListened > 10;
    if (!sameID || lfScrobbled || restarted) LFStartPlay(self);
    LFFillMetadata(self);
    LFMaybeSend();
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    LFOnTimeChange(self);
}

- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    LFOnTimeChange(self);
}

%end
