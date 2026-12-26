#import <Foundation/Foundation.h>

// Resolves a player response for any videoID through the app's own
// player service — the same authenticated, attested path single-track
// download uses via the playing track's playerResponse. Unauthenticated
// InnerTube player requests (ANDROID_VR etc.) now answer
// LOGIN_REQUIRED / "confirm you're not a bot" for most tracks, which
// is why playlist jobs all failed while single downloads worked.
//
// Every real playback request is kept as a template (and persisted as
// protobuf across relaunches); a copy retargeted to the wanted videoID
// goes through YTPlayerService, which signs and sends it like a
// normal playback. Adapted from the same mechanism in the user's
// YouMod fork (PlayerResolver.x).
// Posted (main queue) when a template request or an InnerTube context
// is captured for the first time: a queue waiting on it can proceed.
extern NSString *const YTMUPlayerTemplateReadyNotification;

@interface YTMUPlayerResolver : NSObject

// YES when a template request (or a captured InnerTube context to
// build one from) and the player service are available.
+ (BOOL)templateReady;

// YES for the "no template captured yet" resolve error: the caller
// should wait for YTMUPlayerTemplateReadyNotification (or one track
// playing) instead of failing the job or trying other clients.
+ (BOOL)isTemplateMissingError:(NSError *)error;

// Completion on the main queue with the raw player response object
// (YTPlayerResponse / YTIPlayerResponse shape) or an error whose
// localizedDescription carries the stage detail for the queue screen.
+ (void)resolveVideoID:(NSString *)videoID
            completion:(void (^)(id response, NSError *error))completion;

// Drop a cached response so the next resolve asks the service again
// (signed manifest URLs expire; re-resolve must not reuse a dead one).
+ (void)invalidateVideoID:(NSString *)videoID;

// Ring-buffer log lines for diagnostics (also NSLog'd as [YTMU] resolve:).
+ (NSString *)recentLog;

@end
