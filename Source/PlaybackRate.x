#import <Foundation/Foundation.h>
#import <math.h>
#import <UIKit/UIKit.h>

#import "Headers/YTPlayerViewController.h"
#import "Headers/YTMNowPlayingViewController.h"
#import "Headers/Localization.h"
#import <objc/runtime.h>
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

@interface YTMNowPlayingViewController (YTMUPills)
- (void)ytmuRefreshPills;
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

// Speed + sleep timer controls right in the player (they used to live
// only in settings): two small pills under the top safe area. Speed
// cycles the playbackSpeed pref (applied by the hook above); sleep
// cycles sleepTimerMinutes and shows the remaining time ticking down
// (SleepTimer.x posts YTMUSleepTimerChanged every second).
@interface YTMNowPlayingViewController (YTMUPlayerPills)
@end

static UIButton *YTMUPill(UIView *parent, NSInteger tag, SEL action, id target) {
    UIButton *pill = [parent viewWithTag:tag];
    if (pill) return pill;
    pill = [UIButton buttonWithType:UIButtonTypeSystem];
    pill.tag = tag;
    pill.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [pill setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    pill.tintColor = [UIColor whiteColor];
    pill.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    pill.layer.cornerRadius = 14;
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    [pill addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [parent addSubview:pill];
    return pill;
}

%hook YTMNowPlayingViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!YTMUEnabled()) {
        [self.view viewWithTag:0x59544D56].hidden = YES;
        [self.view viewWithTag:0x59544D57].hidden = YES;
        return;
    }
    UIButton *speed = YTMUPill(self.view, 0x59544D56, @selector(ytmuSpeedTapped), self);
    UIButton *sleep = YTMUPill(self.view, 0x59544D57, @selector(ytmuSleepTapped), self);
    // (Re)install constraints once per appearance is harmless: they are
    // identical, and Auto Layout deduplicates exact duplicates poorly,
    // so guard with a marker on the speed pill.
    if (!objc_getAssociatedObject(speed, "ytmuPillsInstalled")) {
        objc_setAssociatedObject(speed, "ytmuPillsInstalled", @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [NSLayoutConstraint activateConstraints:@[
            [speed.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:36],
            [speed.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
            [speed.heightAnchor constraintEqualToConstant:28],
            [speed.widthAnchor constraintGreaterThanOrEqualToConstant:64],
            [sleep.topAnchor constraintEqualToAnchor:speed.topAnchor],
            [sleep.leadingAnchor constraintEqualToAnchor:speed.trailingAnchor constant:8],
            [sleep.heightAnchor constraintEqualToConstant:28],
            [sleep.widthAnchor constraintGreaterThanOrEqualToConstant:72],
        ]];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(ytmuSleepChanged:)
            name:@"YTMUSleepTimerChanged" object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
            selector:@selector(ytmuRefreshPills)
            name:YTMUPrefsChangedNotification object:nil];
    }
    speed.hidden = NO;
    sleep.hidden = NO;
    [self ytmuRefreshPills];
    [self.view bringSubviewToFront:speed];
    [self.view bringSubviewToFront:sleep];
}

%new
- (void)ytmuRefreshPills {
    UIButton *speed = [self.view viewWithTag:0x59544D56];
    UIButton *sleep = [self.view viewWithTag:0x59544D57];
    double rate = YTMUDouble(@"playbackSpeed");
    [speed setTitle:[NSString stringWithFormat:@"%@ %gx", LOC(@"SPEED"),
                     (rate == 0 ? 1.0 : rate)] forState:UIControlStateNormal];
    NSInteger minutes = YTMUInt(@"sleepTimerMinutes");
    if (minutes <= 0) {
        [sleep setTitle:[NSString stringWithFormat:@"🌙 %@", LOC(@"SLEEP_OFF")]
               forState:UIControlStateNormal];
    } else if (![sleep.currentTitle containsString:@":"]) {
        // Leftover pref after relaunch: timer is not armed (SleepTimer
        // semantics), show the chosen minutes instead of a blank pill.
        [sleep setTitle:[NSString stringWithFormat:@"🌙 %@",
                         [NSString stringWithFormat:LOC(@"MINUTES_SHORT"), (long)minutes]]
               forState:UIControlStateNormal];
    }
}

%new
- (void)ytmuSleepChanged:(NSNotification *)note {
    UIButton *sleep = [self.view viewWithTag:0x59544D57];
    NSTimeInterval remaining = [note.userInfo[@"remaining"] doubleValue];
    if (remaining > 0) {
        [sleep setTitle:[NSString stringWithFormat:@"🌙 %ld:%02ld",
                         (long)(remaining / 60), (long)((NSInteger)remaining % 60)]
               forState:UIControlStateNormal];
    } else {
        [self ytmuRefreshPills];
    }
}

%new
- (void)ytmuSpeedTapped {
    NSArray<NSNumber *> *speeds = @[@0.5, @0.75, @1.0, @1.25, @1.5, @2.0, @3.0];
    double current = YTMUDouble(@"playbackSpeed");
    if (current == 0) current = 1.0;
    double next = speeds.firstObject.doubleValue;
    for (NSNumber *speed in speeds) {
        if (speed.doubleValue > current + 0.001) { next = speed.doubleValue; break; }
    }
    // 1.0 is stored as 0 = "don't touch" (stock button keeps control).
    YTMUSetObject(next == 1.0 ? @0 : @(next), @"playbackSpeed");
    [self ytmuRefreshPills];
}

%new
- (void)ytmuSleepTapped {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:LOC(@"SLEEP_TIMER") message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *minutes in @[@0, @15, @30, @45, @60]) {
        NSString *title = minutes.integerValue == 0
            ? LOC(@"SLEEP_OFF")
            : [NSString stringWithFormat:LOC(@"MINUTES_SHORT"), (long)minutes.integerValue];
        if (minutes.integerValue == YTMUInt(@"sleepTimerMinutes")) {
            title = [@"✓ " stringByAppendingString:title];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                YTMUSetObject(minutes, @"sleepTimerMinutes");
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    UIButton *sleep = [self.view viewWithTag:0x59544D57];
    sheet.popoverPresentationController.sourceView = sleep;
    sheet.popoverPresentationController.sourceRect = sleep.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}
%end
