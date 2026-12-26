#import "YTMUOfflinePlayerViewController.h"
#import "../Headers/Localization.h"
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>

typedef NS_ENUM(NSInteger, YTMURepeatMode) {
    YTMURepeatOff = 0,
    YTMURepeatAll = 1,
    YTMURepeatOne = 2,
};

@interface YTMUOfflinePlayerViewController ()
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
@end

@implementation YTMUOfflinePlayerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1.0];
    self.index = MIN(MAX(self.startIndex, 0), MAX((NSInteger)self.queueFiles.count - 1, 0));
    [self rebuildOrderKeepingCurrent];
    [self buildUI];
    [self setupRemoteCommands];
    [self playCurrent];
    self.progressTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                            target:self
                                                          selector:@selector(updateProgress)
                                                          userInfo:nil
                                                           repeats:YES];
}

- (void)dealloc {
    [self.progressTimer invalidate];
    if (self.endObserver) [[NSNotificationCenter defaultCenter] removeObserver:self.endObserver];
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    NSArray<MPRemoteCommand *> *commands = @[center.playCommand, center.pauseCommand,
        center.togglePlayPauseCommand, center.nextTrackCommand,
        center.previousTrackCommand, center.changePlaybackPositionCommand];
    for (MPRemoteCommand *command in commands) {
        for (id target in self.remoteTargets) [command removeTarget:target];
    }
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
        [self.playButton.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-16],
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
    NSMutableArray<AVMetadataItem *> *external = [NSMutableArray array];
    if ([info[@"title"] length] > 0) {
        AVMutableMetadataItem *title = [AVMutableMetadataItem metadataItem];
        title.key = AVMetadataCommonKeyTitle;
        title.keySpace = AVMetadataKeySpaceCommon;
        title.value = info[@"title"];
        [external addObject:title];
    }
    if ([info[@"artist"] length] > 0) {
        AVMutableMetadataItem *artist = [AVMutableMetadataItem metadataItem];
        artist.key = AVMetadataCommonKeyArtist;
        artist.keySpace = AVMetadataKeySpaceCommon;
        artist.value = info[@"artist"];
        [external addObject:artist];
    }
    UIImage *artwork = info[@"artwork"];
    NSData *artworkData = artwork ? UIImagePNGRepresentation(artwork) : nil;
    if (artworkData.length > 0) {
        AVMutableMetadataItem *art = [AVMutableMetadataItem metadataItem];
        art.key = AVMetadataCommonKeyArtwork;
        art.keySpace = AVMetadataKeySpaceCommon;
        art.value = artworkData;
        [external addObject:art];
    }
    item.externalMetadata = external;

    if (!self.player) self.player = [[AVPlayer alloc] init];
    [self.player replaceCurrentItemWithPlayerItem:item];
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
    [self.player play];
    [self updatePlayButton];
    [self updateNowPlaying];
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
            return;
        }
        next = (next + (NSInteger)self.order.count) % (NSInteger)self.order.count;
    }
    self.orderPosition = next;
    self.index = self.order[next].integerValue;
    [self playCurrent];
}

- (void)trackEnded {
    if (self.repeatMode == YTMURepeatOne) {
        [self.player seekToTime:kCMTimeZero];
        [self.player play];
        [self updateNowPlaying];
        return;
    }
    // Autoplay next; at the end of the queue stop unless repeat-all.
    [self advanceBy:1 wrap:self.repeatMode == YTMURepeatAll];
}

#pragma mark - Controls

- (void)closeTapped {
    [self.progressTimer invalidate];
    [self.player pause];
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
    [[AVAudioSession sharedInstance] setActive:NO
                                   withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                         error:nil];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)playPauseTapped {
    if (self.player.rate > 0) [self.player pause];
    else [self.player play];
    [self updatePlayButton];
    [self updateNowPlaying];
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
    [self rebuildOrderKeepingCurrent];
    [self updateModeButtons];
    self.queueLabel.text = [NSString stringWithFormat:@"%ld / %lu",
                            (long)(self.orderPosition + 1),
                            (unsigned long)self.queueFiles.count];
}

- (void)repeatTapped {
    self.repeatMode = (self.repeatMode + 1) % 3;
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
    self.elapsedLabel.text = [self timeText:elapsed];
    self.remainingLabel.text = duration > 0
        ? [NSString stringWithFormat:@"-%@", [self timeText:duration - elapsed]] : @"";
    [self updatePlayButton];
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
    [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nowPlaying;
}

- (void)setupRemoteCommands {
    MPRemoteCommandCenter *center = [MPRemoteCommandCenter sharedCommandCenter];
    __weak typeof(self) weakSelf = self;
    self.remoteTargets = [NSMutableArray array];
    [self.remoteTargets addObject:[center.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf.player play]; [weakSelf updatePlayButton]; [weakSelf updateNowPlaying];
        return MPRemoteCommandHandlerStatusSuccess;
    }]];
    [self.remoteTargets addObject:[center.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *event) {
        [weakSelf.player pause]; [weakSelf updatePlayButton]; [weakSelf updateNowPlaying];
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
