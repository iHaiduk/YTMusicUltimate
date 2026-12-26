#import "Headers/YTPivotBarItemView.h"
#import "Headers/YTIPivotBarRenderer.h"
#import "Headers/YTMWatchViewController.h"
#import "Headers/YTPivotBarViewController.h"
#import "Headers/YTMToastController.h"
#import "Headers/YTPlayabilityResolutionUserActionUIController.h"

@interface YTPlayabilityResolutionUserActionUIControllerImpl : NSObject
- (void)confirmAlertDidPressConfirm;
@end

#import "Utils/YTMUPrefs.h"
#import "Headers/Localization.h"
#import <Network/Network.h>

// Headers stuff
%hook YTLightweightCollectionController
- (void)setUseStickyHeaders:(BOOL)arg1 {
	YTMU(@"YTMUltimateIsEnabled") && YTMU(@"noStickyHeaders") ? %orig(NO) : %orig;
}
%end

%hook YTMSearchTabViewController
- (BOOL)shouldUseStickyHeaders {
	return YTMU(@"YTMUltimateIsEnabled") && YTMU(@"noStickyHeaders") ? NO : %orig;
}
%end

%hook YTMTabViewController
- (BOOL)shouldUseStickyHeaders {
	return YTMU(@"YTMUltimateIsEnabled") && YTMU(@"noStickyHeaders") ? NO : %orig;
}
%end

// Make chip clouds (aka headers) background transparent
%hook YTMChipCloudView
- (void)setBackgroundColor:(UIColor *)backgroundColor {
    YTMU(@"YTMUltimateIsEnabled") && YTMU(@"noStickyHeaders") ? %orig([UIColor clearColor]) : %orig;
}
%end

// Tab bar stuff
%hook YTPivotBarItemView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    %orig;
    if (YTMU(@"YTMUltimateIsEnabled") && YTMU(@"noTabBarLabels")) {
        [self.navigationButton setTitle:@"" forState:UIControlStateNormal];
        [self.navigationButton setSizeWithPaddingAndInsets:NO];
    }
}
%end

// Remove tabs
%hook YTPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    NSMutableArray <YTIPivotBarSupportedRenderers *> *items = [renderer itemsArray];
    NSDictionary *identifiersToRemove = @{
        @"FEmusic_home": @(YTMU(@"hideHomeTab")),
        @"FEmusic_immersive": @(YTMU(@"hideSamplesTab")),
        @"FEmusic_explore": @(YTMU(@"hideExploreTab")),
        @"FEmusic_library_landing": @(YTMU(@"hideLibraryTab"))
    };
    for (NSString *identifier in identifiersToRemove) {
        BOOL shouldRemoveItem = [identifiersToRemove[identifier] boolValue];
        NSUInteger index = [items indexOfObjectPassingTest:^BOOL(YTIPivotBarSupportedRenderers *renderers, NSUInteger idx, BOOL *stop) {
            return shouldRemoveItem && [[[renderers pivotBarItemRenderer] pivotIdentifier] isEqualToString:identifier];
        }];
        if (index != NSNotFound) {
            [items removeObjectAtIndex:index];
        }
    }
    %orig;
}
%end

// Startup bar
BOOL isTabSelected = NO;

%hook YTPivotBarViewController
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!isTabSelected) {
        isTabSelected = YES;
        NSArray *pivotIdentifiers = @[@"FEmusic_home", @"FEmusic_immersive", @"FEmusic_explore", @"FEmusic_library_landing", @"FEytmu_downloads"];
        NSInteger startupPage = YTMUInt(@"startupPage");
        BOOL downloadsStartup = startupPage == 4 &&
            (!YTMUEnabled() || YTMUBool(@"hideDownloadsTab"));
        if (!downloadsStartup && startupPage >= 0 &&
            startupPage < (NSInteger)pivotIdentifiers.count) {
            [self selectItemWithPivotIdentifier:pivotIdentifiers[startupPage]];
        }
        // Offline start: with no connection the native tabs are just
        // network errors, so land in the downloads library instead
        // (when there is anything downloaded) and say why.
        if (YTMUEnabled() && !YTMUBool(@"hideDownloadsTab")) {
            nw_path_monitor_t monitor = nw_path_monitor_create();
            __weak typeof(self) weakSelf = self;
            nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
                nw_path_monitor_cancel(monitor);
                if (nw_path_get_status(path) == nw_path_status_satisfied) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSURL *documentsURL = [[[NSFileManager defaultManager]
                        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
                    NSURL *folder = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];
                    NSArray *files = [[NSFileManager defaultManager]
                        contentsOfDirectoryAtPath:folder.path error:nil];
                    BOOL hasDownloads = NO;
                    for (NSString *file in files) {
                        if ([file hasSuffix:@".m4a"] || [file hasSuffix:@".mp3"]) {
                            hasDownloads = YES; break;
                        }
                    }
                    if (!hasDownloads) return;
                    [weakSelf selectItemWithPivotIdentifier:@"FEytmu_downloads"];
                    id toast = [[NSClassFromString(@"YTMToastController") alloc] init];
                    if ([toast respondsToSelector:@selector(showMessage:)]) {
                        [toast showMessage:LOC(@"OFFLINE_BANNER")];
                    }
                });
            });
            nw_path_monitor_set_queue(monitor, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
            nw_path_monitor_start(monitor);
        }
    }
}
%end

%hook YTPlayabilityResolutionUserActionUIController
- (void)showConfirmAlert {
    YTMU(@"YTMUltimateIsEnabled") && YTMU(@"skipWarning") ? [self confirmAlertDidPressConfirm] : %orig;
}
%end

%hook YTPlayabilityResolutionUserActionUIControllerImpl
- (void)showConfirmAlert {
    YTMU(@"YTMUltimateIsEnabled") && YTMU(@"skipWarning") ? [self confirmAlertDidPressConfirm] : %orig;
}
%end

%hook YTMWatchViewController
- (void)playbackControllerStateDidChange {
    %orig;
    // Reset all miniplayer restrictions
    if ([self respondsToSelector:@selector(resetMiniplayerRestrictions)]) {
        [self resetMiniplayerRestrictions];
    }
    // Disable auto-pause when player minimized to miniplayer
    YTMUSafeSetValue(self, @(NO), @"_pauseOnMinimize");
}
%end

%hook YTColdConfig
- (BOOL)cxClientEnableIosLocalNetworkPermissionWifiFixes { return YES; }
- (BOOL)cxClientEnableIosLocalNetworkPermissionUsingSockets { return NO; }
- (BOOL)cxClientEnableIosLocalNetworkPermissionReliabilityFixes { return YES; }
- (BOOL)cxClientEnableIosLocalNetworkPermissionPageDelayFix { return YES; }
%end

%hook YTHotConfig
- (BOOL)isPromptForLocalNetworkPermissionsEnabled { return NO; }
%end

// Stub for server-side request (Search results)
%hook YTMLightweightOfflineTrackingSectionController
%new
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return 1;
}
%end