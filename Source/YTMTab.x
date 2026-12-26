#import "Headers/YTMBrowseViewController.h"
#import "Headers/YTPivotBarView.h"
#import "Headers/YTIPivotBarSupportedRenderers.h"
#import "Headers/YTAssetLoader.h"
#import "Prefs/YTMDownloads.h"

#import "Utils/YTMUPrefs.h"

%hook YTMPivotBarItemStyle
- (UIImage *)pivotBarItemIconImageWithIconType:(int)type color:(UIColor *)color useNewIcons:(BOOL)isNew selected:(BOOL)isSelected {
    if (type == 1 || type == 2) {
        NSString *imageName = isSelected ? @"icons/downloads_selected" : @"icons/downloads";
        if (type == 2) imageName = isSelected ? @"icons/downloads_cairo_selected" : @"icons/downloads_cairo";

        YTAssetLoader *al = [[%c(YTAssetLoader) alloc] initWithBundle:NSBundle.ytmu_defaultBundle];
        return [al imageNamed:imageName];
    }

    return %orig;
}
%end

// https://gist.github.com/BandarHL/dce564ab717bed93d479fe849d654c75
%hook YTPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer {
    if (YTMU(@"YTMUltimateIsEnabled") && !YTMU(@"hideDownloadsTab")) {
        YTIIcon *ytmuIcon = [%c(YTIIcon) new];
        ytmuIcon.iconType = 1;

        if ([[renderer description] containsString:@"TAB_BOOKMARK"]) {
            ytmuIcon.iconType = 2;
        }

        YTIBrowseEndpoint *ytmuBrowseEndpoint = [%c(YTIBrowseEndpoint) new];
        ytmuBrowseEndpoint.browseId = @"FEytmu_downloads";

        YTICommand *ytmuCommand = [%c(YTICommand) new];
        ytmuCommand.browseEndpoint = ytmuBrowseEndpoint;

        YTIAccessibilityData *ytmuData = [%c(YTIAccessibilityData) new];
        ytmuData.label = LOC(@"DOWNLOADS");

        YTIAccessibilitySupportedDatas *ytmuAccessibility = [%c(YTIAccessibilitySupportedDatas) new];
        ytmuAccessibility.accessibilityData = ytmuData;

        YTIPivotBarItemRenderer *barItem = [[%c(YTIPivotBarItemRenderer) alloc] init];
        barItem.pivotIdentifier = @"FEytmu_downloads";
        barItem.targetId = @"pivot-ytmu-downloads";
        barItem.title = [%c(YTIFormattedString) formattedStringWithString:LOC(@"DOWNLOADS")];
        barItem.icon = ytmuIcon;
        barItem.navigationEndpoint = ytmuCommand;
        barItem.accessibility = ytmuAccessibility;

        YTIPivotBarSupportedRenderers *ytmuRenderer = [%c(YTIPivotBarSupportedRenderers) new];
        ytmuRenderer.pivotBarItemRenderer = barItem;

        [renderer.itemsArray addObject:ytmuRenderer];
    }

    %orig(renderer);
}
%end

%hook YTMBrowseViewController
- (void)viewDidLoad {
    %orig;

    if (YTMU(@"YTMUltimateIsEnabled") && !YTMU(@"hideDownloadsTab")) {
        YTICommand *navEndpoint = nil;

        if (class_getInstanceVariable([self class], "_navEndpoint") != NULL) {
            navEndpoint = YTMUSafeValue(self, @"_navEndpoint");
        }

        if (class_getInstanceVariable([self class], "_navigationEndpoint") != NULL) {
            navEndpoint = YTMUSafeValue(self, @"_navigationEndpoint");
        }

        if (navEndpoint) {
            if ([navEndpoint.browseEndpoint.browseId isEqualToString:@"FEytmu_downloads"]) {
                YTMDownloads *ytmuDownloadsVC = [[YTMDownloads alloc] init];
                [self addChildViewController:ytmuDownloadsVC];
                // Constrain to the safe area: this browse view extends
                // under the app's top bar, and a full-frame child put
                // the downloads header (search/settings) beneath it.
                ytmuDownloadsVC.view.translatesAutoresizingMaskIntoConstraints = NO;
                [self.view addSubview:ytmuDownloadsVC.view];
                [NSLayoutConstraint activateConstraints:@[
                    [ytmuDownloadsVC.view.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
                    [ytmuDownloadsVC.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
                    [ytmuDownloadsVC.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
                    [ytmuDownloadsVC.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
                ]];
                [self.view endEditing:YES];
                [ytmuDownloadsVC didMoveToParentViewController:self];
            }
        }
    }
}
%end