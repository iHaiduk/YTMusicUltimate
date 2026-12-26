#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "Headers/YTMBrowseViewController.h"
#import "Headers/ELMNodeController.h"
#import "Headers/Localization.h"
#import "Utils/YTMUPrefs.h"
#import "Utils/YTMUPlaylistDownload.h"

// Playlist / album download entry points.
//
// The native playlist download button is Premium-gated (tapping it
// shows the upsell the user reported). Two entries into our own
// queue instead, both only while the download feature is on; with it
// off the native flow is untouched:
//  1. The native download badge on a playlist/album page is
//     intercepted (same ELM key as the Now Playing badge).
//  2. A visible pill button on the playlist/album page, in case the
//     native button's key/structure changes in an app update.

@interface UIView ()
- (UIViewController *)_viewControllerForAncestor;
@end

@interface YTMBrowseViewController (YTMUPlaylistDownload)
- (NSString *)ytmuBrowseID;
- (void)ytmuUpdatePlaylistDownloadButton;
- (void)ytmuPlaylistDownloadTapped;
- (void)ytmuStartPlaylistDownload;
@end

static NSString *YTMUBrowseIDFromViewController(UIViewController *viewController) {
    for (UIViewController *vc = viewController; vc; vc = vc.parentViewController) {
        if (![vc isKindOfClass:%c(YTMBrowseViewController)]) continue;
        for (NSString *key in @[@"_navEndpoint", @"_navigationEndpoint"]) {
            if (class_getInstanceVariable([vc class], [key UTF8String]) == NULL) continue;
            id endpoint = YTMUSafeValue(vc, key);
            id browseID = YTMUSafeValue(YTMUSafeValue(endpoint, @"browseEndpoint"),
                                        @"browseId");
            if ([browseID isKindOfClass:[NSString class]] &&
                [browseID length] > 0) return browseID;
        }
    }
    return nil;
}

static BOOL YTMUPlaylistDownloadEnabled(void) {
    return YTMU(@"YTMUltimateIsEnabled") && YTMU(@"downloadAudio");
}

%hook YTMBrowseViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    [self ytmuUpdatePlaylistDownloadButton];
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    [[self.view viewWithTag:0x59544D50] removeFromSuperview];
}

%new
- (NSString *)ytmuBrowseID {
    return YTMUBrowseIDFromViewController(self);
}

%new
- (void)ytmuUpdatePlaylistDownloadButton {
    UIButton *button = (UIButton *)[self.view viewWithTag:0x59544D50];
    BOOL isAlbum = NO;
    NSString *browseID = [self ytmuBrowseID];
    BOOL show = YTMUPlaylistDownloadEnabled() &&
                [YTMUPlaylistDownloader isPlaylistBrowseID:browseID isAlbum:&isAlbum];
    if (!show) {
        [button removeFromSuperview];
        return;
    }
    if (!button) {
        button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.tag = 0x59544D50;
        button.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.96];
        button.tintColor = [UIColor whiteColor];
        button.layer.cornerRadius = 20;
        button.layer.shadowColor = [UIColor blackColor].CGColor;
        button.layer.shadowOpacity = 0.35;
        button.layer.shadowRadius = 8;
        button.layer.shadowOffset = CGSizeMake(0, 3);
        button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        button.contentEdgeInsets = UIEdgeInsetsMake(0, 16, 0, 16);
        button.imageEdgeInsets = UIEdgeInsetsMake(0, 0, 0, 8);
        [button setImage:[UIImage systemImageNamed:@"arrow.down.circle.fill"]
                forState:UIControlStateNormal];
        [button addTarget:self action:@selector(ytmuPlaylistDownloadTapped)
         forControlEvents:UIControlEventTouchUpInside];
        button.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:button];
        [NSLayoutConstraint activateConstraints:@[
            [button.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor
                                                  constant:-16],
            [button.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor
                                                constant:-76],
            [button.heightAnchor constraintEqualToConstant:40],
        ]];
    }
    [button setTitle:LOC(isAlbum ? @"DOWNLOAD_ALBUM" : @"DOWNLOAD_PLAYLIST")
            forState:UIControlStateNormal];
    button.enabled = YES;
    [self.view bringSubviewToFront:button];
}

%new
- (void)ytmuPlaylistDownloadTapped {
    [self ytmuStartPlaylistDownload];
}

%new
- (void)ytmuStartPlaylistDownload {
    if (objc_getAssociatedObject(self, "ytmuPlaylistFetching")) return;
    NSString *browseID = [self ytmuBrowseID];
    BOOL isAlbum = NO;
    if (![YTMUPlaylistDownloader isPlaylistBrowseID:browseID isAlbum:&isAlbum]) return;
    objc_setAssociatedObject(self, "ytmuPlaylistFetching", @YES,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIButton *button = (UIButton *)[self.view viewWithTag:0x59544D50];
    button.enabled = NO;
    [button setTitle:LOC(@"LOADING_TRACKS") forState:UIControlStateNormal];

    __weak typeof(self) weakSelf = self;
    [[YTMUPlaylistDownloader sharedDownloader]
        fetchTracksForBrowseID:browseID
                    completion:^(NSArray<NSDictionary *> *tracks,
                                 NSString *playlistTitle, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            // User left the page while the list loaded: still honor
            // the tap, confirming from whatever is on screen now.
            UIViewController *top = nil;
            for (UIWindow *window in [UIApplication sharedApplication].windows) {
                if (window.isKeyWindow) top = window.rootViewController;
            }
            while (top.presentedViewController) top = top.presentedViewController;
            if (tracks.count > 0 && top) {
                [[YTMUPlaylistDownloader sharedDownloader] downloadTracks:tracks
                                                            playlistTitle:playlistTitle
                                                                  isAlbum:isAlbum
                                                       fromViewController:top];
            }
            return;
        }
        objc_setAssociatedObject(strongSelf, "ytmuPlaylistFetching", nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [strongSelf ytmuUpdatePlaylistDownloadButton];
        if (tracks.count == 0) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:playlistTitle.length > 0 ? playlistTitle
                    : LOC(isAlbum ? @"DOWNLOAD_ALBUM" : @"DOWNLOAD_PLAYLIST")
                                 message:LOC(error ? @"PLAYLIST_LOAD_FAILED"
                                                   : @"PLAYLIST_EMPTY")
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                style:UIAlertActionStyleDefault handler:nil]];
            [strongSelf presentViewController:alert animated:YES completion:nil];
            return;
        }
        [[YTMUPlaylistDownloader sharedDownloader] downloadTracks:tracks
                                                    playlistTitle:playlistTitle
                                                          isAlbum:isAlbum
                                               fromViewController:strongSelf];
    }];
}

%end

// Intercept the native (Premium-gated) download badge on playlist /
// album pages. Now Playing taps keep going to Downloading.x via %orig.
@interface ELMTouchCommandPropertiesHandler : NSObject
@end

%hook ELMTouchCommandPropertiesHandler
- (void)handleTap {
    if (!YTMUPlaylistDownloadEnabled() ||
        class_getInstanceVariable([self class], "_controller") == NULL ||
        class_getInstanceVariable([self class], "_tapRecognizer") == NULL) {
        return %orig;
    }
    ELMNodeController *node = YTMUSafeValue(self, @"_controller");
    UIGestureRecognizer *tapRecognizer = YTMUSafeValue(self, @"_tapRecognizer");
    if (![node.key isEqualToString:@"music_download_badge_1"]) return %orig;

    UIViewController *ancestor = tapRecognizer.view._viewControllerForAncestor;
    NSString *browseID = YTMUBrowseIDFromViewController(ancestor);
    BOOL isAlbum = NO;
    if (![YTMUPlaylistDownloader isPlaylistBrowseID:browseID isAlbum:&isAlbum]) {
        return %orig;
    }
    for (UIViewController *vc = ancestor; vc; vc = vc.parentViewController) {
        if ([vc isKindOfClass:%c(YTMBrowseViewController)]) {
            [(YTMBrowseViewController *)vc ytmuStartPlaylistDownload];
            return;
        }
    }
    return %orig;
}
%end
