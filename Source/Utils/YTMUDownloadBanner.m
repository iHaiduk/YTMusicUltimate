#import "YTMUDownloadBanner.h"
#import "../Headers/Localization.h"
#import "../Prefs/YTMDownloads.h"

@interface YTMUDownloadBanner () <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *bannerView;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subtitleLabel;
@property (nonatomic, strong) UIProgressView *progressView;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, copy) NSString *currentJobID;
@property (nonatomic, copy) NSString *dismissedJobID;
@property (nonatomic, copy) void (^cancelHandler)(void);
@property (nonatomic) NSUInteger visibilityGeneration;
@property (nonatomic, copy) NSString *terminalJobID;
@property (nonatomic) NSTimeInterval terminalAt;
@end

@implementation YTMUDownloadBanner

+ (instancetype)sharedBanner {
    static YTMUDownloadBanner *banner;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ banner = [[self alloc] init]; });
    return banner;
}

- (UIWindow *)keyWindow {
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.isKeyWindow) return window;
    }
    return [UIApplication sharedApplication].windows.firstObject;
}

- (void)buildIfNeeded {
    if (self.bannerView) return;
    UIView *view = [[UIView alloc] init];
    view.backgroundColor = [[UIColor colorWithWhite:0.12 alpha:1.0] colorWithAlphaComponent:0.96];
    view.layer.cornerRadius = 14;
    view.layer.shadowColor = [UIColor blackColor].CGColor;
    view.layer.shadowOpacity = 0.35;
    view.layer.shadowRadius = 10;
    view.layer.shadowOffset = CGSizeMake(0, 4);
    view.translatesAutoresizingMaskIntoConstraints = NO;
    view.accessibilityIdentifier = @"YTMUDownloadBanner";

    self.iconView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.down.circle.fill"]];
    self.iconView.tintColor = [UIColor whiteColor];
    self.iconView.contentMode = UIViewContentModeScaleAspectFit;
    self.iconView.userInteractionEnabled = NO;
    self.iconView.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.iconView];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.titleLabel.userInteractionEnabled = NO;
    self.titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.titleLabel];

    self.subtitleLabel = [[UILabel alloc] init];
    self.subtitleLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.65];
    self.subtitleLabel.font = [UIFont systemFontOfSize:12];
    self.subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.subtitleLabel.userInteractionEnabled = NO;
    self.subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.subtitleLabel];

    self.progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progressView.trackTintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.2];
    self.progressView.progressTintColor = [UIColor whiteColor];
    self.progressView.userInteractionEnabled = NO;
    self.progressView.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.progressView];

    self.cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.cancelButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    self.cancelButton.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    [self.cancelButton addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    self.cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    [view addSubview:self.cancelButton];

    [view.heightAnchor constraintEqualToConstant:60].active = YES;
    [NSLayoutConstraint activateConstraints:@[
        [self.iconView.leadingAnchor constraintEqualToAnchor:view.leadingAnchor constant:12],
        [self.iconView.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [self.iconView.widthAnchor constraintEqualToConstant:26],
        [self.iconView.heightAnchor constraintEqualToConstant:26],
        [self.titleLabel.leadingAnchor constraintEqualToAnchor:self.iconView.trailingAnchor constant:10],
        [self.titleLabel.topAnchor constraintEqualToAnchor:view.topAnchor constant:8],
        [self.titleLabel.trailingAnchor constraintEqualToAnchor:self.cancelButton.leadingAnchor constant:-8],
        [self.subtitleLabel.leadingAnchor constraintEqualToAnchor:self.titleLabel.leadingAnchor],
        [self.subtitleLabel.topAnchor constraintEqualToAnchor:self.titleLabel.bottomAnchor constant:1],
        [self.subtitleLabel.trailingAnchor constraintEqualToAnchor:self.titleLabel.trailingAnchor],
        [self.progressView.leadingAnchor constraintEqualToAnchor:self.titleLabel.leadingAnchor],
        [self.progressView.trailingAnchor constraintEqualToAnchor:self.titleLabel.trailingAnchor],
        [self.progressView.topAnchor constraintEqualToAnchor:self.subtitleLabel.bottomAnchor constant:6],
        [self.progressView.bottomAnchor constraintEqualToAnchor:view.bottomAnchor constant:-10],
        [self.cancelButton.trailingAnchor constraintEqualToAnchor:view.trailingAnchor constant:-8],
        [self.cancelButton.centerYAnchor constraintEqualToAnchor:view.centerYAnchor],
        [self.cancelButton.widthAnchor constraintEqualToConstant:32],
        [self.cancelButton.heightAnchor constraintEqualToConstant:32],
    ]];

    UISwipeGestureRecognizer *swipeDown = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(dismissBySwipe)];
    swipeDown.direction = UISwipeGestureRecognizerDirectionDown;
    swipeDown.delegate = self;
    [view addGestureRecognizer:swipeDown];
    UISwipeGestureRecognizer *swipeSide = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(dismissBySwipe)];
    swipeSide.direction = UISwipeGestureRecognizerDirectionLeft | UISwipeGestureRecognizerDirectionRight;
    swipeSide.delegate = self;
    [view addGestureRecognizer:swipeSide];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(bannerTapped)];
    tap.delegate = self;
    [view addGestureRecognizer:tap];

    self.bannerView = view;
}

- (void)attach {
    [self buildIfNeeded];
    UIWindow *window = [self keyWindow];
    if (!window) return;
    if (self.bannerView.superview != window) {
        [self.bannerView removeFromSuperview];
        [window addSubview:self.bannerView];
        // Explicit compact height, pinned above tab bar + mini player
        // so it never covers navigation/player controls. Only the
        // banner's own bounds receive touches; everything outside it
        // goes straight to the app underneath.
        [NSLayoutConstraint activateConstraints:@[
            [self.bannerView.leadingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.leadingAnchor constant:12],
            [self.bannerView.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor constant:-12],
            [self.bannerView.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor constant:-118],
            [self.bannerView.heightAnchor constraintEqualToConstant:60],
        ]];
    }
    [window bringSubviewToFront:self.bannerView];
    if (!self.bannerView.hidden && self.bannerView.superview == window &&
        self.bannerView.alpha > 0.99) return;
    [self.bannerView.layer removeAllAnimations];
    self.visibilityGeneration++;
    self.bannerView.hidden = NO;
    self.bannerView.alpha = 0;
    self.bannerView.transform = CGAffineTransformMakeTranslation(0, 16);
    [UIView animateWithDuration:0.25 animations:^{
        self.bannerView.alpha = 1;
        self.bannerView.transform = CGAffineTransformIdentity;
    }];
}

- (void)noteDownloadStartedForJobID:(NSString *)jobID {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([jobID isEqualToString:self.terminalJobID]) self.terminalJobID = nil;
        if ([jobID isEqualToString:self.dismissedJobID]) self.dismissedJobID = nil;
    });
}

- (void)showProgressForJobID:(NSString *)jobID
                       title:(NSString *)title
                    progress:(float)progress
                  queueCount:(NSUInteger)queueCount
               cancelHandler:(void (^)(void))cancelHandler {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (jobID.length > 0 && [jobID isEqualToString:self.dismissedJobID]) return;
        // Late progress ticks (FFmpeg statistics, segment callbacks)
        // must not resurrect the banner after done/error and cancel
        // its auto-hide. A genuine re-download of the same track
        // starts later than this window.
        if ([jobID isEqualToString:self.terminalJobID] &&
            [NSDate timeIntervalSinceReferenceDate] - self.terminalAt < 10) return;
        self.visibilityGeneration++; // supersedes any pending auto-hide
        self.currentJobID = jobID;
        self.cancelHandler = cancelHandler;
        [self attach];
        self.iconView.image = [UIImage systemImageNamed:@"arrow.down.circle.fill"];
        self.titleLabel.text = title.length > 0 ? title : LOC(@"DOWNLOADING");
        NSString *status = progress >= 0
            ? [NSString stringWithFormat:@"%@ · %d%%", LOC(@"DOWNLOADING"), (int)(MIN(MAX(progress, 0), 1) * 100)]
            : LOC(@"DOWNLOADING");
        if (queueCount > 1) {
            status = [status stringByAppendingFormat:@" · %@", [NSString stringWithFormat:LOC(@"DOWNLOAD_QUEUE_COUNT"), (unsigned long)(queueCount - 1)]];
        }
        self.subtitleLabel.text = status;
        self.progressView.hidden = progress < 0;
        if (progress >= 0) [self.progressView setProgress:MIN(MAX(progress, 0), 1) animated:YES];
        self.cancelButton.hidden = cancelHandler == nil;
    });
}

- (void)showTerminalForJobID:(NSString *)jobID title:(NSString *)title message:(NSString *)message icon:(NSString *)icon delay:(NSTimeInterval)delay {
    dispatch_async(dispatch_get_main_queue(), ^{
        // Completion/error always surfaces, even if progress was swiped away.
        if ([jobID isEqualToString:self.dismissedJobID]) self.dismissedJobID = nil;
        self.terminalJobID = jobID;
        self.terminalAt = [NSDate timeIntervalSinceReferenceDate];
        self.visibilityGeneration++;
        self.currentJobID = jobID;
        self.cancelHandler = nil;
        [self attach];
        self.iconView.image = [UIImage systemImageNamed:icon];
        self.titleLabel.text = title.length > 0 ? title : message;
        self.subtitleLabel.text = title.length > 0 ? message : nil;
        self.progressView.hidden = YES;
        self.cancelButton.hidden = YES;
        NSUInteger generation = self.visibilityGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            // Only auto-hide if nothing newer was shown meanwhile.
            if (generation == self.visibilityGeneration) [self hide];
        });
    });
}

- (void)showDoneForJobID:(NSString *)jobID title:(NSString *)title {
    [self showTerminalForJobID:jobID title:title message:LOC(@"DOWNLOAD_DONE") icon:@"checkmark.circle.fill" delay:3.0];
}

- (void)showSummaryForJobID:(NSString *)jobID
                      title:(NSString *)title
                    message:(NSString *)message
                    success:(BOOL)success {
    [self showTerminalForJobID:jobID title:title message:message
                          icon:success ? @"checkmark.circle.fill"
                                       : @"exclamationmark.circle.fill"
                         delay:5.0];
}

- (void)showErrorForJobID:(NSString *)jobID title:(NSString *)title message:(NSString *)message {
    [self showTerminalForJobID:jobID title:title
                       message:message.length > 0 ? message : LOC(@"DOWNLOAD_FAILED")
                          icon:@"exclamationmark.circle.fill" delay:4.0];
}

- (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.bannerView || self.bannerView.hidden) return;
        NSUInteger generation = ++self.visibilityGeneration;
        [UIView animateWithDuration:0.2 animations:^{
            self.bannerView.alpha = 0;
            self.bannerView.transform = CGAffineTransformMakeTranslation(0, 16);
        } completion:^(BOOL finished) {
            if (generation != self.visibilityGeneration) return; // shown again meanwhile
            self.bannerView.hidden = YES;
            self.bannerView.transform = CGAffineTransformIdentity;
            [self.bannerView removeFromSuperview];
        }];
    });
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    return touch.view != self.cancelButton;
}

- (void)dismissBySwipe {
    // Hide for this job only; download keeps running in the queue.
    // A terminal (done/error) banner has no cancel handler: swiping
    // it must not suppress the next download of the same track.
    if (self.cancelHandler) self.dismissedJobID = self.currentJobID;
    [self hide];
}

- (void)cancelTapped {
    void (^handler)(void) = self.cancelHandler;
    self.cancelHandler = nil;
    [self hide];
    if (handler) handler();
}

- (UIViewController *)topViewController {
    UIViewController *vc = [self keyWindow].rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        vc = [(UINavigationController *)vc visibleViewController] ?: vc;
    }
    return vc;
}

- (void)bannerTapped {
    UIViewController *top = [self topViewController];
    if (!top || [top isKindOfClass:[YTMDownloads class]]) { [self dismissBySwipe]; return; }
    YTMDownloads *downloads = [[YTMDownloads alloc] init];
    downloads.title = LOC(@"DOWNLOADS");
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:downloads];
    downloads.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(closeDownloads)];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    [self dismissBySwipe];
    [top presentViewController:nav animated:YES completion:nil];
}

- (void)closeDownloads {
    [[self topViewController] dismissViewControllerAnimated:YES completion:nil];
}

@end
