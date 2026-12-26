#import <Foundation/Foundation.h>
#import <math.h>
#import <UIKit/UIKit.h>

#import "Headers/YTPlayerViewController.h"
#import "Utils/YTMUPrefs.h"

static BOOL playbackRateButton(void) {
    return YTMU(@"YTMUltimateIsEnabled") && YTMU(@"playbackRateButton");
}

@interface YTMPlaybackRateButtonHolder : NSObject
@property (readonly, copy, nonatomic) UIButton *button;
@end

@interface YTMPlayerControlsView: UIView
@property (readonly, nonatomic) NSArray <YTMPlaybackRateButtonHolder *> *playbackRateButtons;
@end

%hook YTMModularNowPlayingViewController
- (BOOL)playbackRateButtonEnabled {
    return playbackRateButton() ? YES : %orig;
}

- (void)setPlaybackRateButtonEnabled:(BOOL)enabled {
    playbackRateButton() ? %orig(YES) : %orig;
}
%end

%hook YTMPlayerControlsView
- (BOOL)playbackRateButtonEnabled {
    return playbackRateButton() ? YES : %orig;
}

- (void)setPlaybackRateButtonEnabled:(BOOL)enabled {
    playbackRateButton() ? %orig(YES) : %orig;
}

// Thanks to @danpashin for help
- (void)setupPlaybackRateButtons {
    %orig;

    NSMutableArray *buttonsConstraints = [NSMutableArray arrayWithCapacity:self.playbackRateButtons.count * 2];

    for (YTMPlaybackRateButtonHolder *holder in self.playbackRateButtons) {
        holder.button.translatesAutoresizingMaskIntoConstraints = NO;
        [buttonsConstraints addObject:[holder.button.leadingAnchor constraintEqualToAnchor:self.leadingAnchor]];
        [buttonsConstraints addObject:[holder.button.centerYAnchor constraintEqualToAnchor:self.centerYAnchor]];
    }

    [NSLayoutConstraint activateConstraints:buttonsConstraints];
}
%end

// Custom playback speed from the playbackSpeed pref (double; settings UI
// lives in another module). 0 or 1.0 means "don't touch": the stock speed
// button keeps full control. Otherwise the rate is clamped to 0.25–3.0 and
// applied on track change and when the pref itself changes — never on a
// timer or on unrelated pref changes, so a speed picked with the stock
// button mid-track is not overridden until the next track/setting change.
// -[YTPlayerViewController setPlaybackRate:] follows YouMod's Player.x
// (YouModSetAutoSpeed, applied from didActivateVideo); the call is
// respondsToSelector/@try guarded in case a YT Music update renames it.
static __weak YTPlayerViewController *speedPlayer = nil;
static double speedLastApplied = 0;

static void applyPlaybackSpeed(void) {
    if (!YTMUEnabled()) return;
    double speed = YTMUDouble(@"playbackSpeed");
    if (!isfinite(speed) || speed == 0 || speed == 1.0) return;
    if (speed < 0.25) speed = 0.25;
    if (speed > 3.0) speed = 3.0;
    YTPlayerViewController *player = speedPlayer;
    if (!player || ![player respondsToSelector:@selector(setPlaybackRate:)]) return;
    @try { [player setPlaybackRate:(float)speed]; } @catch (NSException *e) {}
}

%hook YTPlayerViewController
- (void)playbackController:(id)arg1 didActivateVideo:(id)arg2 withPlaybackData:(id)arg3 {
    %orig;
    speedPlayer = self;
    applyPlaybackSpeed();
}
%end

%ctor {
    speedLastApplied = YTMUDouble(@"playbackSpeed");
    [[NSNotificationCenter defaultCenter] addObserverForName:YTMUPrefsChangedNotification
                                                      object:nil
                                                       queue:nil
                                                  usingBlock:^(NSNotification *note) {
        double speed = YTMUDouble(@"playbackSpeed");
        if (speed == speedLastApplied) return;
        speedLastApplied = speed;
        applyPlaybackSpeed();
    }];
}
