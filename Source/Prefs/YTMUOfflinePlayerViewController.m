#import "YTMUOfflinePlayerViewController.h"
#import "../Headers/Localization.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVKit/AVKit.h>

typedef NS_ENUM(NSInteger, YTMURepeatMode) {
    YTMURepeatOff = 0,
    YTMURepeatAll = 1,
    YTMURepeatOne = 2,
};

// Playback arbitration with the app's own player (hooked in
// SleepTimer.x): whoever starts last pauses the other, so two
// players never sound at once.
static NSString * const YTMUOfflinePlaybackStartedNotification = @"YTMUOfflinePlaybackStarted";
static NSString * const YTMUMainPlaybackStartedNotification = @"YTMUMainPlaybackStarted";

static YTMUOfflinePlayerViewController *YTMUActiveOfflinePlayer = nil;

@interface YTMUUpNextViewController : UITableViewController
@property (nonatomic, weak) YTMUOfflinePlayerViewController *player;
@end

@interface YTMUOfflinePlayerViewController () <UIGestureRecognizerDelegate>
- (NSArray<NSNumber *> *)upNextOrder;
- (NSInteger)upNextPosition;
- (NSString *)fileAtQueueIndex:(NSInteger)index;
- (NSDictionary *)infoForFile:(NSString *)fileName;
- (void)jumpToOrderPosition:(NSInteger)position;
- (void)removeOrderPosition:(NSInteger)position;
- (void)moveOrderPositionToNext:(NSInteger)position;
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *order; // play order of queue indices
@property (nonatomic) NSInteger orderPosition;
@property (nonatomic) BOOL shuffle;
@property (nonatomic) YTMURepeatMode repeatMode;
@property (nonatomic, strong) id endObserver;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, strong) UIImageView *artworkView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *artistLabel;
@property (nonatomic, strong) UILabel *queueLabel;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *elapsedLabel;
@property (nonatomic, strong) UILabel *remainingLabel;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) UIButton *shuffleButton;
@property (nonatomic, strong) UIButton *repeatButton;
@property (nonatomic) BOOL scrubbing;
@property (nonatomic, strong) NSMutableArray *remoteTargets;
@property (nonatomic, strong) UIView *miniView;
@property (nonatomic, strong) UIImageView *miniArtworkView;
@property (nonatomic, strong) UILabel *miniTitleLabel;
@property (nonatomic, strong) UILabel *miniArtistLabel;
@property (nonatomic, strong) UIButton *miniPlayButton;
@property (nonatomic) BOOL minimized;
@property (nonatomic) BOOL stopped;
@property (nonatomic) NSTimeInterval lastOfflineStart;
@property (nonatomic, strong) id mainPlaybackObserver;
@property (nonatomic) double rate;
@property (nonatomic, strong) UIButton *speedButton;
@property (nonatomic, strong) UIButton *sleepButton;
@property (nonatomic, strong) NSTimer *sleepTimer;
@property (nonatomic) NSDate *sleepEndDate;
@property (nonatomic) BOOL wasPlayingBeforeInterruption;
@property (nonatomic) NSInteger brokenStreak;
@property (nonatomic, strong) id itemStatusObserver;
@property (nonatomic) NSTimeInterval lastStateSave;
@end

@implementation YTMUOfflinePlayerViewController

+ (instancetype)activePlayer { return YTMUActiveOfflinePlayer; }

+ (NSURL *)stateURL {
    NSURL *documentsURL = [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    return [[documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"]
            URLByAppendingPathComponent:@".offline-state.plist"];
}

+ (NSDictionary *)savedState {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfURL:[self stateURL]];
    if (![state[@"queueFiles"] isKindOfClass:[NSArray class]] ||
        [state[@"queueFiles"] count] == 0) return nil;
    // Only offer resume when at least the current file still exists.
    NSURL *folder = [[self stateURL] URLByDeletingLastPathComponent];
    NSInteger index = MIN(MAX([state[@"index"] integerValue], 0),
                          (NSInteger)[state[@"queueFiles"] count] - 1);
    NSString *current = state[@"queueFiles"][index];
    if (![[NSFileManager defaultManager]
            fileExistsAtPath:[folder URLByAppendingPathComponent:current].path]) return nil;
    return state;
}

+ (void)clearSavedState {
    [[NSFileManager defaultManager] removeItemAtURL:[self stateURL] error:nil];
}

- (void)saveState {
    if (self.queueFiles.count == 0 || self.stopped) return;
    NSTimeInterval position = self.restorePosition > 1
        ? self.restorePosition : CMTimeGetSeconds(self.player.currentTime);
    NSDictionary *state = @{
        @"queueFiles": self.queueFiles,
        @"index": @(self.index),
        @"order": self.order ?: @[],
        @"orderPosition": @(self.orderPosition),
        @"position": @(isfinite(position) ? position : 0),
        @"shuffle": @(self.shuffle),
        @"repeatMode": @(self.repeatMode),
        @"rate": @(self.rate > 0 ? self.rate : 1.0),
        @"title": self.titleLabel.text ?: @"",
        @"artist": self.artistLabel.text ?: @"",
    };
    [state writeToURL:[[self class] stateURL] atomically:YES];
    self.lastStateSave = [NSDate timeIntervalSinceReferenceDate];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (YTMUActiveOfflinePlayer && YTMUActiveOfflinePlayer != self) {
        [YTMUActiveOfflinePlayer stopAndDismiss];
    }
    YTMUActiveOfflinePlayer = self;
    __weak typeof(self) weakSelf = self;
    self.mainPlaybackObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:YTMUMainPlaybackStartedNotification
                    object:nil
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) { [weakSelf mainPlaybackStarted]; }];
    self.view.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1.0];
    self.index = MIN(MAX(self.startIndex, 0), MAX((NSInteger)self.queueFiles.count - 1, 0));
    self.shuffle = self.restoreShuffle;
    self.repeatMode = MIN(MAX(self.restoreRepeatMode, 0), 2);
    self.rate = self.restoreRate > 0 ? MIN(MAX(self.restoreRate, 0.25), 3.0) : 1.0;
    [self rebuildOrderKeepingCurrent];
    if (self.restoreOrderFiles.count == self.queueFiles.count) {
        NSMutableArray<NSNumber *> *restored = [NSMutableArray array];
        for (NSString *file in self.restoreOrderFiles) {
            NSUInteger idx = [self.queueFiles indexOfObject:file];
            if (idx != NSNotFound && ![restored containsObject:@(idx)]) {
                [restored addObject:@(idx)];
            }
        }
        if (restored.count == self.queueFiles.count) {
            self.order = restored;
            self.orderPosition = [self.order indexOfObject:@(self.index)];
            if (self.orderPosition == NSNotFound) self.orderPosition = 0;
        }
    }
    [self setupInterruptionObservers];
    [self buildUI];
    [self setupRemoteCommands];
    [self playCurrent];
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleMinimizePan:)];
    pan.delegate = self;
    [self.view addGestureRecognizer:pan];
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                            target:self
                                                          selector:@selector(updateProgress)
                                                          userInfo:nil
                                                           repeats:YES];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.minimized = NO;
    [self.miniView removeFromSuperview];
    [self updatePlayButton];
    [self updateProgress];
}

- (void)dealloc {
    [self.progressTimer invalidate];
    [self teardownRemoteAndObservers];
    if (YTMUActiveOfflinePlayer == self) YTMUActiveOfflinePlayer = nil;
}

#pragma mark - UI

- (UIButton *)iconButton:(NSString *)name size:(CGFloat)size action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:size];
    [button setImage:[UIImage systemImageNamed:name withConfiguration:config] forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

- (UILabel *)labelWithSize:(CGFloat)size weight:(UIFontWeight)weight alpha:(CGFloat)alpha {
    UILabel *label = [[UILabel alloc] init];
    label.textColor = [[UIColor whiteColor] colorWithAlphaComponent:alpha];
    label.font = [UIFont systemFontOfSize:size weight:weight];
    label.textAlignment = NSTextAlignmentCenter;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    return label;
}

- (void)buildUI {
    UIButton *close = [self iconButton:@"chevron.down" size:20 action:@selector(closeTapped)];
    [self.view addSubview:close];

    self.artworkView = [[UIImageView alloc] init];
    self.artworkView.contentMode = UIViewContentModeScaleAspectFill;
    self.artworkView.clipsToBounds = YES;
    self.artworkView.layer.cornerRadius = 12;
    self.artworkView.backgroundColor = [UIColor colorWithWhite:0.16 alpha:1.0];
    self.artworkView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.artworkView];

    self.titleLabel = [self labelWithSize:20 weight:UIFontWeightSemibold alpha:1.0];
    self.artistLabel = [self labelWithSize:16 weight:UIFontWeightRegular alpha:0.65];
    self.queueLabel = [self labelWithSize:12 weight:UIFontWeightRegular alpha:0.45];
    [self.view addSubview:self.titleLabel];
    [self.view addSubview:self.artistLabel];
    [self.view addSubview:self.queueLabel];

    self.slider = [[UISlider alloc] init];
    self.slider.minimumValue = 0;
    self.slider.maximumValue = 1;
    self.slider.tintColor = [UIColor whiteColor];
    [self.slider addTarget:self action:@selector(scrubStarted) forControlEvents:UIControlEventTouchDown];
    [self.slider addTarget:self action:@selector(scrubEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.slider.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.slider];

    self.elapsedLabel = [self labelWithSize:12 weight:UIFontWeightRegular alpha:0.6];
    self.elapsedLabel.textAlignment = NSTextAlignmentLeft;
    self.remainingLabel = [self labelWithSize:12 weight:UIFontWeightRegular alpha:0.6];
    self.remainingLabel.textAlignment = NSTextAlignmentRight;
    [self.view addSubview:self.elapsedLabel];
    [self.view addSubview:self.remainingLabel];

    self.shuffleButton = [self iconButton:@"shuffle" size:18 action:@selector(shuffleTapped)];
    UIButton *prev = [self iconButton:@"backward.fill" size:30 action:@selector(previousTapped)];
    self.playButton = [self iconButton:@"pause.circle.fill" size:64 action:@selector(playPauseTapped)];
    UIButton *next = [self iconButton:@"forward.fill" size:30 action:@selector(nextTapped)];
    self.repeatButton = [self iconButton:@"repeat" size:18 action:@selector(repeatTapped)];
    for (UIButton *button in @[self.shuffleButton, prev, self.playButton, next, self.repeatButton]) {
        [self.view addSubview:button];
    }
    [self updateModeButtons];

    self.speedButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.speedButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [self.speedButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [self.speedButton addTarget:self action:@selector(speedTapped)
               forControlEvents:UIControlEventTouchUpInside];
    self.speedButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.speedButton];
    [self updateSpeedButton];

    self.sleepButton = [self iconButton:@"moon.zzz" size:20 action:@selector(sleepTapped)];
    [self.view addSubview:self.sleepButton];

    AVRoutePickerView *routePicker = [[AVRoutePickerView alloc] init];
    routePicker.tintColor = [UIColor whiteColor];
    routePicker.activeTintColor = [UIColor systemRedColor];
    routePicker.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:routePicker];

    UIButton *upNext = [self iconButton:@"list.bullet" size:20 action:@selector(upNextTapped)];
    [self.view addSubview:upNext];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [close.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8],
        [close.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [close.widthAnchor constraintEqualToConstant:40],
        [close.heightAnchor constraintEqualToConstant:40],

        [self.artworkView.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:16],
        [self.artworkView.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.artworkView.widthAnchor constraintEqualToAnchor:safe.widthAnchor multiplier:0.82],
        [self.artworkView.heightAnchor constraintEqualToAnchor:self.artworkView.widthAnchor],

        [self.titleLabel.topAnchor constraintEqualToAnchor:self.artworkView.bottomAnchor constant:20],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [self.artistLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:4],
        [self.artistLabel.leadingAnchor constraintEqualToAnchor:self.titleLabel.leadingAnchor],
        [self.artistLabel.trailingAnchor constraintEqualToAnchor:self.titleLabel.trailingAnchor],
        [self.queueLabel.topAnchor constraintEqualToAnchor:self.artistLabel.bottomAnchor constant:4],
        [self.queueLabel.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],

        [self.slider.topAnchor constraintEqualToAnchor:self.queueLabel.bottomAnchor constant:16],
        [self.slider.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:24],
        [self.slider.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-24],
        [self.elapsedLabel.topAnchor constraintEqualToAnchor:self.slider.bottomAnchor constant:2],
        [self.elapsedLabel.leadingAnchor constraintEqualToAnchor:self.slider.leadingAnchor],
        [self.remainingLabel.topAnchor constraintEqualToAnchor:self.slider.bottomAnchor constant:2],
        [self.remainingLabel.trailingAnchor constraintEqualToAnchor:self.slider.trailingAnchor],

        [self.playButton.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.playButton.topAnchor constraintEqualToAnchor:self.elapsedLabel.bottomAnchor constant:12],
        [self.playButton.widthAnchor constraintEqualToConstant:76],
        [self.playButton.heightAnchor constraintEqualToConstant:76],
        [prev.centerYAnchor constraintEqualToAnchor:self.playButton.centerYAnchor],
        [prev.trailingAnchor constraintEqualToAnchor:self.playButton.leadingAnchor constant:-28],
        [prev.widthAnchor constraintEqualToConstant:52],
        [prev.heightAnchor constraintEqualToConstant:52],
        [next.centerYAnchor constraintEqualToAnchor:self.playButton.centerYAnchor],
        [next.leadingAnchor constraintEqualToAnchor:self.playButton.trailingAnchor constant:28],
        [next.widthAnchor constraintEqualToConstant:52],
        [next.heightAnchor constraintEqualToConstant:52],
        [self.shuffleButton.centerYAnchor constraintEqualToAnchor:self.playButton.centerYAnchor],
        [self.shuffleButton.trailingAnchor constraintEqualToAnchor:prev.leadingAnchor constant:-20],
        [self.shuffleButton.widthAnchor constraintEqualToConstant:40],
        [self.shuffleButton.heightAnchor constraintEqualToConstant:40],
        [self.repeatButton.centerYAnchor constraintEqualToAnchor:self.playButton.centerYAnchor],
        [self.repeatButton.leadingAnchor constraintEqualToAnchor:next.trailingAnchor constant:20],
        [self.repeatButton.widthAnchor constraintEqualToConstant:40],
        [self.repeatButton.heightAnchor constraintEqualToConstant:40],
        [self.speedButton.topAnchor constraintEqualToAnchor:self.playButton.bottomAnchor constant:14],
        [self.speedButton.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:28],
        [self.speedButton.widthAnchor constraintEqualToConstant:56],
        [self.speedButton.heightAnchor constraintEqualToConstant:40],
        [self.sleepButton.centerYAnchor constraintEqualToAnchor:self.speedButton.centerYAnchor],
        [self.sleepButton.leadingAnchor constraintEqualToAnchor:self.speedButton.trailingAnchor constant:16],
        [self.sleepButton.widthAnchor constraintEqualToConstant:44],
        [self.sleepButton.heightAnchor constraintEqualToConstant:40],
        [routePicker.centerYAnchor constraintEqualToAnchor:self.speedButton.centerYAnchor],
        [routePicker.trailingAnchor constraintEqualToAnchor:upNext.leadingAnchor constant:-16],
        [routePicker.widthAnchor constraintEqualToConstant:44],
        [routePicker.heightAnchor constraintEqualToConstant:40],
        [upNext.centerYAnchor constraintEqualToAnchor:self.speedButton.centerYAnchor],
        [upNext.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-28],
        [upNext.widthAnchor constraintEqualToConstant:44],
        [upNext.heightAnchor constraintEqualToConstant:40],
        [self.speedButton.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
}

#pragma mark - Queue

- (void)rebuildOrderKeepingCurrent {
    self.order = [NSMutableArray array];
    for (NSInteger i = 0; i < (NSInteger)self.queueFiles.count; i++) {
        [self.order addObject:@(i)];
    }
    if (self.shuffle && self.order.count > 1) {
        [self.order removeObject:@(self.index)];
        for (NSInteger i = (NSInteger)self.order.count - 1; i > 0; i--) {
            [self.order exchangeObjectAtIndex:i
                            withObjectAtIndex:arc4random_uniform((uint32_t)(i + 1))];
        }
        [self.order insertObject:@(self.index) atIndex:0];
    }
    self.orderPosition = [self.order indexOfObject:@(self.index)];
    if (self.orderPosition == NSNotFound) self.orderPosition = 0;
}

- (NSString *)currentFile {
    return self.index >= 0 && self.index < (NSInteger)self.queueFiles.count
        ? self.queueFiles[self.index] : nil;
}

- (void)playCurrent {
    NSString *fileName = [self currentFile];
    if (!fileName || !self.fileURLProvider) return;
    NSURL *url = self.fileURLProvider(fileName);
    if (!url) return;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:nil];
    [session setActive:YES error:nil];

    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    NSDictionary *info = self.infoProvider ? self.infoProvider(fileName) : nil;
    UIImage *artwork = info[@"artwork"];

    if (!self.player) self.player = [[AVPlayer alloc] init];
    if (self.itemStatusObserver) {
        [self.player.currentItem removeObserver:self forKeyPath:@"status"
                                        context:(__bridge void *)self.itemStatusObserver];
        self.itemStatusObserver = nil;
    }
    [self.player replaceCurrentItemWithPlayerItem:item];
    self.itemStatusObserver = item;
    [item addObserver:self forKeyPath:@"status" options:0
              context:(__bridge void *)item];
    if (self.restorePosition > 1) {
        NSTimeInterval target = self.restorePosition;
        __weak typeof(self) weakSelf = self;
        [self.player seekToTime:CMTimeMakeWithSeconds(target, NSEC_PER_SEC)
                toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
              completionHandler:^(BOOL finished) {
                  if (weakSelf.restorePosition == target) weakSelf.restorePosition = 0;
              }];
    }
    if (self.endObserver) [[NSNotificationCenter defaultCenter] removeObserver:self.endObserver];
    __weak typeof(self) weakSelf = self;
    self.endObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                    object:item
                     queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) { [weakSelf trackEnded]; }];

    self.artworkView.image = artwork;
    self.titleLabel.text = info[@"title"] ?: [fileName stringByDeletingPathExtension];
    self.artistLabel.text = info[@"artist"];
    self.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
                            (long)(self.orderPosition + 1),
                            (unsigned long)self.queueFiles.count];
    self.slider.value = 0;
    [self startPlayback];
    [self updateMiniPlayer];
}

// Single entry point for (re)starting offline playback: tells the
// app's own player to pause (SleepTimer.x observes this).
- (void)startPlayback {
    if (self.stopped) return;
    [self setRemoteCommandsEnabled:YES];
    self.lastOfflineStart = [NSDate timeIntervalSinceReferenceDate];
    [[NSNotificationCenter defaultCenter]
        postNotificationName:YTMUOfflinePlaybackStartedNotification object:nil];
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:nil];
    [session setActive:YES error:nil];
    [self.player playImmediatelyAtRate:(float)(self.rate > 0 ? self.rate : 1.0)];
    [self updatePlayButton];
    [self updateNowPlaying];
    [self updateMiniPlayer];
    [self saveState];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (![keyPath isEqualToString:@"status"]) return;
    AVPlayerItem *item = object;
    if (item != self.player.currentItem) return;
    if (item.status == AVPlayerItemStatusReadyToPlay) {
        self.brokenStreak = 0;
        return;
    }
    if (item.status != AVPlayerItemStatusFailed || self.stopped) return;
    // Broken/incomplete file: say so and skip, never sit in silence.
    // The streak guard stops an all-broken queue looping forever.
    self.brokenStreak++;
    self.queueLabel.text = LOC(@"BROKEN_FILE");
    if (self.brokenStreak >= (NSInteger)self.queueFiles.count) {
        [self.player pause];
        [self updatePlayButton];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!weakSelf.stopped && weakSelf.player.currentItem == item) {
            [weakSelf advanceBy:1 wrap:weakSelf.repeatMode == YTMURepeatAll];
        }
    });
}

- (void)mainPlaybackStarted {
    // The app's player started: pause ours. The grace window covers
    // main-player time ticks already in flight when we started and
    // paused it, so we never pause ourselves.
    if (self.player.rate <= 0) return;
    if ([NSDate timeIntervalSinceReferenceDate] - self.lastOfflineStart < 3) return;
    [self.player pause];
    // Main player owns Now Playing and remote commands now; ours
    // must not fight it on the lock screen.
    [self setRemoteCommandsEnabled:NO];
    [self updatePlayButton];
    [self updateMiniPlayer];
}

- (void)setRemoteCommandsEnabled:(BOOL)enabled {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    center.playCommand.enabled = enabled;
    center.pauseCommand.enabled = enabled;
    center.togglePlayPauseCommand.enabled = enabled;
    center.nextTrackCommand.enabled = enabled;
    center.previousTrackCommand.enabled = enabled;
    center.changePlaybackPositionCommand.enabled = enabled;
}

- (void)teardownRemoteAndObservers {
    if (self.itemStatusObserver) {
        @try {
            [(AVPlayerItem *)self.itemStatusObserver removeObserver:self forKeyPath:@"status"
                context:(__bridge void *)self.itemStatusObserver];
        } @catch (NSException *e) {}
        self.itemStatusObserver = nil;
    }
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:AVAudioSessionInterruptionNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:AVAudioSessionRouteChangeNotification object:nil];
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    NSArray<MPRemoteCommand *> *commands = @[center.playCommand, center.pauseCommand,
        center.togglePlayPauseCommand, center.nextTrackCommand,
        center.previousTrackCommand, center.changePlaybackPositionCommand];
    for (MPRemoteCommand *command in commands) {
        for (id target in self.remoteTargets) [command removeTarget:target];
    }
    self.remoteTargets = nil;
    if (self.endObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.endObserver];
        self.endObserver = nil;
    }
    if (self.mainPlaybackObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:self.mainPlaybackObserver];
        self.mainPlaybackObserver = nil;
    }
}

- (void)advanceBy:(NSInteger)delta wrap:(BOOL)wrap {
    if (self.order.count == 0) return;
    NSInteger next = self.orderPosition + delta;
    if (next < 0 || next >= (NSInteger)self.order.count) {
        if (!wrap) {
            [self.player pause];
            [self.player seekToTime:kCMTimeZero];
            [self updatePlayButton];
            [self updateNowPlaying];
            [self updateMiniPlayer];
            return;
        }
        next = (next + (NSInteger)self.order.count) % (NSInteger)self.order.count;
    }
    self.orderPosition = next;
    self.index = self.order[next].integerValue;
    [self playCurrent];
}

- (void)trackEnded {
    if (self.stopped) return;
    if (self.repeatMode == YTMURepeatOne) {
        [self.player seekToTime:kCMTimeZero];
        [self startPlayback];
        return;
    }
    // Autoplay next; at the end of the queue stop unless repeat-all.
    [self advanceBy:1 wrap:self.repeatMode == YTMURepeatAll];
}

#pragma mark - Controls

// Chevron / swipe down: minimize to the mini player, playback keeps
// going. Stopping is explicit, on the mini player.
- (void)closeTapped { [self minimize]; }

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isKindOfClass:[UIControl class]];
}

- (void)handleMinimizePan:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.view];
    if (pan.state == UIGestureRecognizerStateChanged) {
        CGFloat offset = MAX(translation.y, 0);
        self.view.transform = CGAffineTransformMakeTranslation(0, offset);
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled ||
               pan.state == UIGestureRecognizerStateFailed) {
        CGFloat velocity = [pan velocityInView:self.view].y;
        if (translation.y > 100 || (translation.y > 20 && velocity > 800)) {
            self.view.transform = CGAffineTransformIdentity;
            [self minimize];
        } else {
            [UIView animateWithDuration:0.2 animations:^{
                self.view.transform = CGAffineTransformIdentity;
            }];
        }
    }
}

- (void)minimize {
    [self saveState];
    self.minimized = YES;
    // Dismiss the whole modal chain (player, downloads, settings) so
    // the mini player lands on the app itself, like the original
    // app's now-playing bar. Playback is untouched.
    UIViewController *root = [self keyWindow].rootViewController;
    if (root.presentedViewController) {
        __weak typeof(self) weakSelf = self;
        [root dismissViewControllerAnimated:YES completion:^{
            [weakSelf showMiniPlayer];
        }];
    } else if (self.presentingViewController) {
        __weak typeof(self) weakSelf = self;
        [self dismissViewControllerAnimated:YES completion:^{
            [weakSelf showMiniPlayer];
        }];
    } else {
        [self showMiniPlayer];
    }
}

- (void)stopAndDismiss {
    BOOL wasPlaying = self.player.rate > 0;
    self.stopped = YES;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    [self teardownRemoteAndObservers];
    [self.player pause];
    if (wasPlaying) {
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
        [[AVAudioSession sharedInstance] setActive:NO
                                       withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                             error:nil];
    }
    [self.miniView removeFromSuperview];
    self.minimized = NO;
    // Dismiss only ourselves: dismissing with something presented
    // above us would close that chain too (e.g. a newer player).
    if (self.presentingViewController && !self.presentedViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
    if (YTMUActiveOfflinePlayer == self) YTMUActiveOfflinePlayer = nil;
}

#pragma mark - Mini player

- (UIWindow *)keyWindow {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.isKeyWindow) return window;
    }
    return [UIApplication sharedApplication].windows.firstObject;
}

- (void)buildMiniPlayerIfNeeded {
    if (self.miniView) return;
    UIView *view = [[UIView alloc] init];
    view.backgroundColor = [[UIColor colorWithWhite:0.12 alpha:1.0] colorWithAlphaComponent:0.98];
    view.layer.cornerRadius = 12;
    view.layer.shadowColor = [UIColor blackColor].CGColor;
    view.layer.shadowOpacity = 0.35;
    view.layer.shadowRadius = 8;
    view.layer.shadowOffset = CGSizeMake(0, 2);
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.accessibilityIdentifier = @"YTMUOfflineMiniPlayer";

    self.miniArtworkView = [[UIImageView alloc] init];
    self.miniArtworkView.contentMode = UIViewContentModeScaleAspectFill;
    self.miniArtworkView.clipsToBounds = YES;
    self.miniArtworkView.layer.cornerRadius = 6;
    self.miniArtworkView.backgroundColor = [UIColor colorWithWhite:0.2 alpha:1.0];
    self.miniArtworkView.userInteractionEnabled = NO;
    self.miniArtworkView.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.miniArtworkView];

    self.miniTitleLabel = [self labelWithSize:14 weight:UIFontWeightSemibold alpha:1.0];
    self.miniTitleLabel.textAlignment = NSTextAlignmentLeft;
    self.miniTitleLabel.userInteractionEnabled = NO;
    self.miniArtistLabel = [self labelWithSize:12 weight:UIFontWeightRegular alpha:0.65];
    self.miniArtistLabel.textAlignment = NSTextAlignmentLeft;
    self.miniArtistLabel.userInteractionEnabled = NO;
    [view addSubview:self.miniTitleLabel];
    [view addSubview:self.miniArtistLabel];

    self.miniPlayButton = [self iconButton:@"pause.fill" size:22 action:@selector(playPauseTapped)];
    UIButton *next = [self iconButton:@"forward.fill" size:20 action:@selector(nextTapped)];
    UIButton *close = [self iconButton:@"xmark" size:16 action:@selector(stopAndDismiss)];
    for (UIButton *button in @[self.miniPlayButton, next, close]) [view addSubview:button];

    [NSLayoutConstraint activateConstraints:@[
        [self.miniArtworkView.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:8],
        [self.miniArtworkView.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [self.miniArtworkView.widthAnchor constraintEqualToConstant:40],
        [self.miniArtworkView.heightAnchor constraintEqualToConstant:40],
        [self.miniTitleLabel.leadingAnchor constraintEqualToAnchor:self.miniArtworkView.trailingAnchor constant:10],
        [self.miniTitleLabel.topAnchor constraintEqualToAnchor:view.topAnchor constant:8],
        [self.miniTitleLabel.trailingAnchor constraintEqualToAnchor:self.miniPlayButton.leadingAnchor constant:-8],
        [self.miniArtistLabel.leadingAnchor constraintEqualToAnchor:self.miniTitleLabel.leadingAnchor],
        [self.miniArtistLabel.topAnchor constraintEqualToAnchor:self.miniTitleLabel.bottomAnchor constant:1],
        [self.miniArtistLabel.trailingAnchor constraintEqualToAnchor:self.miniTitleLabel.trailingAnchor],
        [close.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-6],
        [close.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [close.widthAnchor constraintEqualToConstant:32],
        [close.heightAnchor constraintEqualToConstant:40],
        [next.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-2],
        [next.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [next.widthAnchor constraintEqualToConstant:36],
        [next.heightAnchor constraintEqualToConstant:40],
        [self.miniPlayButton.trailingAnchor constraintEqualToAnchor:next.leadingAnchor constant:-2],
        [self.miniPlayButton.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [self.miniPlayButton.widthAnchor constraintEqualToConstant:40],
        [self.miniPlayButton.heightAnchor constraintEqualToConstant:40],
    ]];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(expandMiniPlayer)];
    tap.delegate = self;
    [view addGestureRecognizer:tap];
    UISwipeGestureRecognizer *swipeDown = [[UISwipeGestureRecognizer alloc]
        initWithTarget:self action:@selector(stopAndDismiss)];
    swipeDown.direction = UISwipeGestureRecognizerDirectionDown;
    swipeDown.delegate = self;
    [view addGestureRecognizer:swipeDown];

    [view.heightAnchor constraintEqualToConstant:56].active = YES;
    self.miniView = view;
}

- (void)showMiniPlayer {
    [self buildMiniPlayerIfNeeded];
    UIWindow *window = [self keyWindow];
    if (!window) return;
    if (self.miniView.superview != window) {
        [self.miniView removeFromSuperview];
        [window addSubview:self.miniView];
        [NSLayoutConstraint activateConstraints:@[
            [self.miniView.leadingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.leadingAnchor constant:8],
            [self.miniView.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-8],
            // Above the tab bar, like the original app's mini player.
            [self.miniView.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-56],
        ]];
    }
    [window bringSubviewToFront:self.miniView];
    [self updateMiniPlayer];
}

- (void)updateMiniPlayer {
    if (!self.miniView) return;
    self.miniArtworkView.image = self.artworkView.image;
    self.miniTitleLabel.text = self.titleLabel.text;
    self.miniArtistLabel.text = self.artistLabel.text;
    NSString *icon = self.player.rate > 0 ? @"pause.fill" : @"play.fill";
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:22];
    [self.miniPlayButton setImage:[UIImage systemImageNamed:icon withConfiguration:config]
                         forState:UIControlStateNormal];
}

- (void)expandMiniPlayer {
    if (self.presentingViewController || self.stopped) return;
    UIViewController *top = [self keyWindow].rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top || top.transitionCoordinator || top.isBeingDismissed ||
        [top isKindOfClass:[UIAlertController class]]) return;
    // Mini stays until viewWillAppear removes it, so a failed
    // presentation never leaves the player unreachable.
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    [top presentViewController:self animated:YES completion:nil];
}

- (void)playPauseTapped {
    if (self.player.rate > 0) {
        [self.player pause];
        [self saveState];
        [self updatePlayButton];
        [self updateNowPlaying];
        [self updateMiniPlayer];
    } else {
        [self startPlayback];
    }
}

- (void)nextTapped { [self advanceBy:1 wrap:YES]; }
- (void)previousTapped {
    // Like the original app: restart if well into the track.
    if (CMTimeGetSeconds(self.player.currentTime) > 3) {
        [self.player seekToTime:kCMTimeZero];
        [self updateNowPlaying];
        return;
    }
    [self advanceBy:-1 wrap:YES];
}

- (void)shuffleTapped {
    self.shuffle = !self.shuffle;
    [self saveState];
    [self rebuildOrderKeepingCurrent];
    [self updateModeButtons];
    self.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
                            (long)(self.orderPosition + 1),
                            (unsigned long)self.queueFiles.count];
}

- (void)repeatTapped {
    self.repeatMode = (self.repeatMode + 1) % 3;
    [self saveState];
    [self updateModeButtons];
}

- (void)updateModeButtons {
    UIColor *active = [UIColor systemRedColor];
    UIColor *inactive = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    self.shuffleButton.tintColor = self.shuffle ? active : inactive;
    self.repeatButton.tintColor = self.repeatMode != YTMURepeatOff ? active : inactive;
    NSString *icon = self.repeatMode == YTMURepeatOne ? @"repeat.1" : @"repeat";
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:18];
    [self.repeatButton setImage:[UIImage systemImageNamed:icon withConfiguration:config]
                       forState:UIControlStateNormal];
}

- (void)updatePlayButton {
    NSString *icon = self.player.rate > 0 ? @"pause.circle.fill" : @"play.circle.fill";
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:64];
    [self.playButton setImage:[UIImage systemImageNamed:icon withConfiguration:config]
                     forState:UIControlStateNormal];
}

- (NSString *)timeText:(NSTimeInterval)seconds {
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (void)updateProgress {
    NSTimeInterval duration = CMTimeGetSeconds(self.player.currentItem.duration);
    NSTimeInterval elapsed = CMTimeGetSeconds(self.player.currentTime);
    if (!isfinite(duration) || duration <= 0) {
        NSDictionary *info = self.infoProvider && [self currentFile]
            ? self.infoProvider([self currentFile]) : nil;
        duration = [info[@"duration"] doubleValue];
    }
    if (!self.scrubbing && duration > 0) {
        self.slider.value = (float)MIN(MAX(elapsed / duration, 0), 1);
    }
    if (self.player.rate > 0 &&
        [NSDate timeIntervalSinceReferenceDate] - self.lastStateSave > 5) {
        [self saveState];
    }
    if (self.sleepEndDate) [self updateSleepButton];
    self.elapsedLabel.text = [self timeText:elapsed];
    self.remainingLabel.text = duration > 0
        ? [NSString stringWithFormat:@"-%@", [self timeText:duration - elapsed]] : @"";
    [self updatePlayButton];
    if (self.minimized) [self updateMiniPlayer];
}

- (void)scrubStarted { self.scrubbing = YES; }
- (void)scrubEnded {
    self.scrubbing = NO;
    NSTimeInterval duration = CMTimeGetSeconds(self.player.currentItem.duration);
    if (!isfinite(duration) || duration <= 0) return;
    NSTimeInterval target = self.slider.value * duration;
    [self.player seekToTime:CMTimeMakeWithSeconds(target, NSEC_PER_SEC)
            toleranceBefore:kCMTimeZero
             toleranceAfter:kCMTimeZero];
    [self updateNowPlaying];
}

#pragma mark - Speed / sleep / interruptions / up next

- (void)updateSpeedButton {
    double rate = self.rate > 0 ? self.rate : 1.0;
    [self.speedButton setTitle:[NSString stringWithFormat:@"%gx", rate]
                      forState:UIControlStateNormal];
}

- (void)speedTapped {
    NSArray<NSNumber *> *speeds = @[@0.5, @0.75, @1.0, @1.25, @1.5, @2.0, @3.0];
    double current = self.rate > 0 ? self.rate : 1.0;
    self.rate = speeds.firstObject.doubleValue;
    for (NSNumber *speed in speeds) {
        if (speed.doubleValue > current + 0.001) { self.rate = speed.doubleValue; break; }
    }
    if (self.player.rate > 0) self.player.rate = (float)self.rate;
    [self updateSpeedButton];
    [self updateNowPlaying];
    [self saveState];
}

- (void)updateSleepButton {
    NSTimeInterval remaining = [self.sleepEndDate timeIntervalSinceNow];
    self.sleepButton.tintColor = remaining > 0
        ? [UIColor systemRedColor]
        : [[UIColor whiteColor] colorWithAlphaComponent:0.85];
    if (remaining > 0) {
        self.queueLabel.text = [NSString stringWithFormat:@"%@ · %ld:%02ld",
            LOC(@"SLEEP_TIMER"), (long)(remaining / 60), (long)((NSInteger)remaining % 60)];
    }
}

- (void)sleepTapped {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:LOC(@"SLEEP_TIMER") message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *minutes in @[@0, @15, @30, @45, @60]) {
        NSString *title = minutes.integerValue == 0
            ? LOC(@"SLEEP_OFF")
            : [NSString stringWithFormat:LOC(@"MINUTES_SHORT"), (long)minutes.integerValue];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf setSleepMinutes:minutes.integerValue];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.sleepButton;
    sheet.popoverPresentationController.sourceRect = self.sleepButton.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)setSleepMinutes:(NSInteger)minutes {
    [self.sleepTimer invalidate];
    self.sleepTimer = nil;
    self.sleepEndDate = nil;
    if (minutes > 0) {
        self.sleepEndDate = [NSDate dateWithTimeIntervalSinceNow:minutes * 60];
        __weak typeof(self) weakSelf = self;
        self.sleepTimer = [NSTimer timerWithTimeInterval:minutes * 60 repeats:NO
            block:^(NSTimer *timer) {
                [weakSelf.player pause];
                weakSelf.sleepEndDate = nil;
                [weakSelf updatePlayButton];
                [weakSelf updateNowPlaying];
                [weakSelf updateMiniPlayer];
                [weakSelf updateSleepButton];
                weakSelf.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
                    (long)(weakSelf.orderPosition + 1),
                    (unsigned long)weakSelf.queueFiles.count];
                [weakSelf saveState];
            }];
        [[NSRunLoop mainRunLoop] addTimer:self.sleepTimer forMode:NSRunLoopCommonModes];
    }
    [self updateSleepButton];
    if (!self.sleepEndDate) {
        self.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
            (long)(self.orderPosition + 1), (unsigned long)self.queueFiles.count];
    }
}

- (void)setupInterruptionObservers {
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(audioInterruption:)
        name:AVAudioSessionInterruptionNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
        selector:@selector(audioRouteChanged:)
        name:AVAudioSessionRouteChangeNotification object:nil];
}

- (void)audioInterruption:(NSNotification *)note {
    AVAudioSessionInterruptionType type =
        [note.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        self.wasPlayingBeforeInterruption = self.player.rate > 0;
        if (self.wasPlayingBeforeInterruption) {
            [self.player pause];
            [self updatePlayButton];
            [self updateMiniPlayer];
            [self saveState];
        }
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        AVAudioSessionInterruptionOptions options =
            [note.userInfo[AVAudioSessionInterruptionOptionKey] unsignedIntegerValue];
        if (self.wasPlayingBeforeInterruption &&
            (options & AVAudioSessionInterruptionOptionShouldResume)) {
            [self startPlayback];
        }
        self.wasPlayingBeforeInterruption = NO;
    }
}

- (void)audioRouteChanged:(NSNotification *)note {
    AVAudioSessionRouteChangeReason reason =
        [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    // Headphones unplugged: pause like the original app instead of
    // blasting through the speaker.
    if (reason == AVAudioSessionRouteChangeReasonOldDeviceUnavailable &&
        self.player.rate > 0) {
        [self.player pause];
        [self updatePlayButton];
        [self updateNowPlaying];
        [self updateMiniPlayer];
        [self saveState];
    }
}

- (void)upNextTapped {
    YTMUUpNextViewController *upNext = [[YTMUUpNextViewController alloc]
        initWithStyle:UITableViewStylePlain];
    upNext.player = self;
    upNext.title = LOC(@"UP_NEXT");
    UINavigationController *nav = [[UINavigationController alloc]
        initWithRootViewController:upNext];
    upNext.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
            target:upNext action:@selector(close)];
    [self presentViewController:nav animated:YES completion:nil];
}

// Queue access for the Up Next list (order = play order).
- (NSArray<NSNumber *> *)upNextOrder { return [self.order copy]; }
- (NSInteger)upNextPosition { return self.orderPosition; }
- (NSString *)fileAtQueueIndex:(NSInteger)index {
    return index >= 0 && index < (NSInteger)self.queueFiles.count
        ? self.queueFiles[index] : nil;
}
- (NSDictionary *)infoForFile:(NSString *)fileName {
    return self.infoProvider ? self.infoProvider(fileName) : nil;
}
- (void)jumpToOrderPosition:(NSInteger)position {
    if (position < 0 || position >= (NSInteger)self.order.count) return;
    self.orderPosition = position;
    self.index = self.order[position].integerValue;
    self.restorePosition = 0;
    [self playCurrent];
}
- (void)removeOrderPosition:(NSInteger)position {
    if (position < 0 || position >= (NSInteger)self.order.count) return;
    if (position == self.orderPosition) return; // current track stays
    [self.order removeObjectAtIndex:position];
    if (position < self.orderPosition) self.orderPosition--;
    self.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
        (long)(self.orderPosition + 1), (unsigned long)self.queueFiles.count];
    [self saveState];
}
- (void)moveOrderPositionToNext:(NSInteger)position {
    if (position < 0 || position >= (NSInteger)self.order.count ||
        position == self.orderPosition) return;
    NSNumber *entry = self.order[position];
    [self.order removeObjectAtIndex:position];
    if (position < self.orderPosition) self.orderPosition--;
    [self.order insertObject:entry atIndex:MIN(self.orderPosition + 1,
                                               (NSInteger)self.order.count)];
    [self saveState];
}

- (void)playNextFile:(NSString *)fileName
        infoProvider:(NSDictionary * (^)(NSString *))infoProvider
      fileURLProvider:(NSURL * (^)(NSString *))fileURLProvider {
    if (!fileName) return;
    // Merge providers so the inserted track resolves metadata/URL
    // even if it came from another folder listing.
    NSDictionary * (^oldInfo)(NSString *) = self.infoProvider;
    NSURL * (^oldURL)(NSString *) = self.fileURLProvider;
    self.infoProvider = ^NSDictionary *(NSString *name) {
        return (oldInfo ? oldInfo(name) : nil) ?: (infoProvider ? infoProvider(name) : nil);
    };
    self.fileURLProvider = ^NSURL *(NSString *name) {
        NSURL *url = oldURL ? oldURL(name) : nil;
        if (url && [[NSFileManager defaultManager] fileExistsAtPath:url.path]) return url;
        return fileURLProvider ? fileURLProvider(name) : url;
    };
    if ([fileName isEqualToString:[self currentFile]]) return; // already playing
    NSMutableArray<NSString *> *queue = [self.queueFiles mutableCopy];
    NSUInteger existing = [queue indexOfObject:fileName];
    NSInteger queueIndex;
    if (existing == NSNotFound) {
        [queue addObject:fileName];
        queueIndex = (NSInteger)queue.count - 1;
    } else {
        queueIndex = (NSInteger)existing;
    }
    self.queueFiles = queue;
    [self.order removeObject:@(queueIndex)];
    // Recompute current position after removal.
    self.orderPosition = [self.order indexOfObject:@(self.index)];
    if (self.orderPosition == NSNotFound) self.orderPosition = 0;
    [self.order insertObject:@(queueIndex)
                     atIndex:MIN(self.orderPosition + 1, (NSInteger)self.order.count)];
    [self saveState];
}

#pragma mark - Now Playing / remote commands

- (void)updateNowPlaying {
    NSString *fileName = [self currentFile];
    if (!fileName) return;
    NSDictionary *info = self.infoProvider ? self.infoProvider(fileName) : nil;
    NSMutableDictionary *nowPlaying = [NSMutableDictionary dictionary];
    nowPlaying[MPMediaItemPropertyTitle] = info[@"title"] ?: [fileName stringByDeletingPathExtension];
    if ([info[@"artist"] length] > 0) nowPlaying[MPMediaItemPropertyArtist] = info[@"artist"];
    NSTimeInterval duration = CMTimeGetSeconds(self.player.currentItem.duration);
    if (!isfinite(duration) || duration <= 0) duration = [info[@"duration"] doubleValue];
    if (duration > 0) nowPlaying[MPMediaItemPropertyPlaybackDuration] = @(duration);
    UIImage *artwork = info[@"artwork"];
    if (artwork) {
        nowPlaying[MPMediaItemPropertyArtwork] =
            [[MPMediaItemArtwork alloc] initWithBoundsSize:artwork.size
                                            requestHandler:^UIImage *(CGSize requestedSize) { return artwork; }];
    }
    NSTimeInterval elapsed = CMTimeGetSeconds(self.player.currentTime);
    nowPlaying[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(isfinite(elapsed) ? elapsed : 0);
    nowPlaying[MPNowPlayingInfoPropertyPlaybackRate] = @(self.player.rate);
    nowPlaying[MPNowPlayingInfoPropertyDefaultPlaybackRate] = @(self.rate > 0 ? self.rate : 1.0);
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nowPlaying;
}

- (void)setupRemoteCommands {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;
    self.remoteTargets = [NSMutableArray array];
    [self.remoteTargets addObject:[center.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf startPlayback];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf.player pause]; [weakSelf updatePlayButton]; [weakSelf updateNowPlaying]; [weakSelf updateMiniPlayer];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf playPauseTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf nextTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf previousTapped];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        MPChangePlaybackPositionCommandEvent *position = (MPChangePlaybackPositionCommandEvent *)event;
        [weakSelf.player seekToTime:CMTimeMakeWithSeconds(position.positionTime, NSEC_PER_SEC)];
        [weakSelf updateNowPlaying];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    center.nextTrackCommand.enabled = YES;
    center.previousTrackCommand.enabled = YES;
}


@end

@implementation YTMUUpNextViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1.0];
    self.tableView.separatorColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.player upNextOrder].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"upnext"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"upnext"];
    }
    NSArray<NSNumber *> *order = [self.player upNextOrder];
    NSString *fileName = [self.player fileAtQueueIndex:order[indexPath.row].integerValue];
    NSDictionary *info = [self.player infoForFile:fileName];
    BOOL current = indexPath.row == [self.player upNextPosition];
    cell.textLabel.text = info[@"title"] ?: [fileName stringByDeletingPathExtension];
    cell.textLabel.textColor = current ? [UIColor systemRedColor] : [UIColor whiteColor];
    cell.detailTextLabel.text = info[@"artist"];
    cell.detailTextLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    cell.backgroundColor = [UIColor clearColor];
    cell.accessoryType = current ? UITableViewCellAccessoryCheckmark
                                 : UITableViewCellAccessoryNone;
    cell.tintColor = [UIColor systemRedColor];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self.player jumpToOrderPosition:indexPath.row];
    [self.tableView reloadData];
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row == [self.player upNextPosition]) return nil;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *remove = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
        title:LOC(@"REMOVE_FROM_QUEUE")
        handler:^(UIContextualAction *action, UIView *sourceView,
                  void (^completion)(BOOL)) {
            [weakSelf.player removeOrderPosition:indexPath.row];
            [weakSelf.tableView reloadData];
            completion(YES);
        }];
    UIContextualAction *next = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:LOC(@"PLAY_NEXT")
        handler:^(UIContextualAction *action, UIView *sourceView,
                  void (^completion)(BOOL)) {
            [weakSelf.player moveOrderPositionToNext:indexPath.row];
            [weakSelf.tableView reloadData];
            completion(YES);
        }];
    next.backgroundColor = [UIColor systemBlueColor];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove, next]];
}

@end
