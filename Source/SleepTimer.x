#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#import "Headers/YTPlayerViewController.h"
#import "Utils/YTMUPrefs.h"

// Sleep timer, driven by two prefs (settings UI lives in another module):
//   sleepTimerMinutes (int)  — countdown length; 0 = off.
//   sleepTimerFade    (bool) — fade volume out over the last ~10 seconds.
//
// Semantics: the countdown runs from the moment the value is set. Changing
// sleepTimerMinutes (re)starts it, setting 0 cancels it, and when it fires
// the pref is written back to 0 so the settings UI shows "off" and the same
// duration can be picked again. It is not restored across app launches: a
// value left over from a previous session does not arm the timer until the
// user changes it. Changing any other pref (including sleepTimerFade) does
// not restart the countdown.
//
// Private selectors (pause, activeVideo, volume/setVolume on the single
// video controller) follow YouMod's Files/SleepTimer.x (GPLv3); every call
// is respondsToSelector/@try guarded so a YT Music update renaming them
// degrades to a no-op instead of a crash. No slim-bar UI is ported.

@interface YTSingleVideoController : NSObject
- (float)volume;
- (void)setVolume:(float)volume;
@end

static __weak YTPlayerViewController *sleepPlayer = nil;
static NSTimer *sleepTickTimer = nil;
static NSDate *sleepEndDate = nil;
static NSInteger sleepLastMinutes = 0;
static float sleepOriginalVolume = 0;
static BOOL sleepVolumeCaptured = NO;
static NSUInteger sleepGeneration = 0; // invalidates deferred timer scheduling
// Playback arbitration with the offline (downloaded) player: whoever
// starts last pauses the other. Names match
// YTMUOfflinePlayerViewController.m.
static NSTimeInterval suppressMainStartedUntil = 0;
static NSTimeInterval lastMainStartedPost = 0;

static void mainPlaybackStartedCheck(void) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now < suppressMainStartedUntil) return;
    if (now - lastMainStartedPost < 2) return;
    lastMainStartedPost = now;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"YTMUMainPlaybackStarted" object:nil];
}

static void offlinePlaybackStarted(void) {
    // Grace window: main-player time ticks already in flight must not
    // be read as "main started" and pause the offline player back.
    suppressMainStartedUntil = [NSDate timeIntervalSinceReferenceDate] + 3;
    YTPlayerViewController *player = sleepPlayer;
    if (player && [player respondsToSelector:@selector(pause)]) {
        @try { [player pause]; } @catch (NSException *e) {}
    }
}
static NSTimeInterval sleepLastFade = 0;

static YTSingleVideoController *sleepActiveVideo(void) {
    YTPlayerViewController *player = sleepPlayer;
    if (!player || ![player respondsToSelector:@selector(activeVideo)]) return nil;
    @try { return [player activeVideo]; } @catch (NSException *e) { return nil; }
}

static void sleepRestoreVolume(void) {
    if (!sleepVolumeCaptured) return;
    YTSingleVideoController *video = sleepActiveVideo();
    if (!video || ![video respondsToSelector:@selector(setVolume:)]) return; // retry later
    @try { [video setVolume:sleepOriginalVolume]; sleepVolumeCaptured = NO; } @catch (NSException *e) {}
}

static void sleepApplyFade(NSTimeInterval remaining) {
    YTSingleVideoController *video = sleepActiveVideo();
    if (!video || ![video respondsToSelector:@selector(volume)]
        || ![video respondsToSelector:@selector(setVolume:)]) return;
    @try {
        if (!sleepVolumeCaptured) {
            sleepOriginalVolume = [video volume];
            sleepVolumeCaptured = YES;
        }
        float fraction = remaining > 0 ? (float)(remaining / 10.0) : 0;
        if (fraction > 1) fraction = 1;
        [video setVolume:sleepOriginalVolume * fraction];
    } @catch (NSException *e) {}
}

static void sleepPostRemaining(void) {
    NSTimeInterval remaining = sleepEndDate ? [sleepEndDate timeIntervalSinceNow] : 0;
    [[NSNotificationCenter defaultCenter]
        postNotificationName:@"YTMUSleepTimerChanged" object:nil
        userInfo:@{@"remaining": @(MAX(remaining, 0))}];
}

static void sleepStop(void) {
    sleepGeneration++;
    [sleepTickTimer invalidate];
    sleepTickTimer = nil;
    sleepEndDate = nil;
    sleepRestoreVolume();
    sleepPostRemaining();
}

static void sleepFire(void) {
    // Silence, pause, then restore volume so the next playback isn't muted
    // (same order as YouMod's fire).
    if (sleepVolumeCaptured) sleepApplyFade(0);
    YTPlayerViewController *player = sleepPlayer;
    if (player && [player respondsToSelector:@selector(pause)]) {
        @try { [player pause]; } @catch (NSException *e) {}
    }
    sleepStop();
    // Reflect "off" in settings; the change notification this posts sees
    // 0 and just records it, it does not re-arm anything.
    if (YTMUInt(@"sleepTimerMinutes") != 0) YTMUSetObject(@0, @"sleepTimerMinutes");
    sleepLastMinutes = 0;
}

static void sleepTick(void) {
    if (!sleepEndDate) return;
    sleepPostRemaining();
    NSTimeInterval remaining = [sleepEndDate timeIntervalSinceNow];
    if (remaining <= 0) {
        sleepFire();
        return;
    }
    if (remaining <= 10.0) {
        if (YTMUBool(@"sleepTimerFade")) {
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            if (now - sleepLastFade >= 0.25) { sleepLastFade = now; sleepApplyFade(remaining); }
        } else if (sleepVolumeCaptured) {
            sleepRestoreVolume(); // fade switched off mid-fade
        }
    }
}

static void sleepArm(NSInteger minutes) {
    sleepStop();
    if (minutes <= 0) return;
    sleepEndDate = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)minutes * 60.0];
    sleepPostRemaining();
    // 1s tick on the main run loop (YouMod pattern); the playback-time hooks
    // below also tick, so expiry/fade stay accurate while the run loop is
    // suspended (locked screen, background audio).
    NSUInteger generation = sleepGeneration;
    void (^schedule)(void) = ^{
        if (generation != sleepGeneration) return; // superseded/cancelled
        sleepTickTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES
                                                  block:^(NSTimer *timer) { sleepTick(); }];
        [[NSRunLoop mainRunLoop] addTimer:sleepTickTimer forMode:NSRunLoopCommonModes];
    };
    if ([NSThread isMainThread]) schedule();
    else dispatch_async(dispatch_get_main_queue(), schedule);
}

static void sleepPrefsChanged(void) {
    if (!YTMUEnabled()) {
        // Master switch off: cancel. Remember the value so re-enabling
        // the tweak does not silently arm a leftover duration.
        sleepStop();
        sleepLastMinutes = YTMUInt(@"sleepTimerMinutes");
        return;
    }
    NSInteger minutes = YTMUInt(@"sleepTimerMinutes");
    if (minutes == sleepLastMinutes) return;
    sleepLastMinutes = minutes;
    sleepArm(minutes);
}

%hook YTPlayerViewController
- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;
    sleepPlayer = self;
    mainPlaybackStartedCheck();
}

- (void)singleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    sleepPlayer = self;
    mainPlaybackStartedCheck();
    if (sleepEndDate) sleepTick();
}

- (void)potentiallyMutatedSingleVideo:(id)video currentVideoTimeDidChange:(id)time {
    %orig;
    sleepPlayer = self;
    mainPlaybackStartedCheck();
    if (sleepEndDate) sleepTick();
}
%end

%ctor {
    // A leftover value from a previous launch does not arm the timer (see
    // semantics above); only a change from here on does.
    sleepLastMinutes = YTMUInt(@"sleepTimerMinutes");
    [[NSNotificationCenter defaultCenter] addObserverForName:@"YTMUOfflinePlaybackStarted"
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        offlinePlaybackStarted();
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:YTMUPrefsChangedNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        sleepPrefsChanged();
    }];
}
