#import "YTMUltimateSettingsController.h"
#import <math.h>
#import "../Utils/YTMUPrefs.h"

@implementation YTMUltimateSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];

    UIBarButtonItem *closeButton = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"xmark"]
                                                                    style:UIBarButtonItemStylePlain
                                                                   target:self
                                                                   action:@selector(closeButtonTapped:)]; 

    self.navigationItem.leftBarButtonItem = closeButton;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    [self.view addSubview:self.tableView];

    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.tableView.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.tableView.widthAnchor constraintEqualToAnchor:self.view.widthAnchor],
        [self.tableView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor]
    ]];

    //Init isEnabled for first time
    if (!YTMUAllPrefs()[@"YTMUltimateIsEnabled"]) {
        YTMUSetObject(@YES, @"YTMUltimateIsEnabled");
    }

}

#pragma mark - Table view stuff
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewAutomaticDimension;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 3 ? LOC(@"LINKS") : nil;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // One-time onboarding: where settings live, how to download, and
    // what safe mode is, before the user has to discover them by
    // hitting the problems.
    if (!YTMUBool(@"onboardingShown") && !self.presentedViewController) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:LOC(@"ONBOARDING_TITLE")
            message:LOC(@"ONBOARDING_BODY")
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CLOSE")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                YTMUSetObject(@YES, @"onboardingShown");
            }]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    // Settings apply live now; the old "restart the app" footer is gone.
    if (section == 3) {
        NSDictionary *infoDictionary = [[NSBundle mainBundle] infoDictionary];
        NSString *appVersion = infoDictionary[@"CFBundleShortVersionString"];
        return [NSString stringWithFormat:@"\nYouTubeMusic: v%@\nYTMusicUltimate: v%@", appVersion, @(OS_STRINGIFY(TWEAK_VERSION))];
    }

    return nil;
}

- (void)tableView:(UITableView *)tableView willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    if (section == 3) {
        UITableViewHeaderFooterView *footer = (UITableViewHeaderFooterView *)view;
        footer.textLabel.textAlignment = NSTextAlignmentCenter;
    }
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section{
    switch (section) {
        case 0:
            return YTMUSafeModeActive() ? 2 : 1;
        case 1:
            return 5;
        case 2:
            return 4;
        case 3:
            return 4;
        default:
            return 0;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    }

    else {
        for (UIView *subview in cell.contentView.subviews) {
            [subview removeFromSuperview];
        }
    }

    if (indexPath.section == 0 && indexPath.row == 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"masterSection"];

        cell.textLabel.text = LOC(@"ENABLED");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.textLabel.textColor = [UIColor colorWithRed:230/255.0 green:75/255.0 blue:75/255.0 alpha:255/255.0];
        cell.imageView.image = [UIImage systemImageNamed:@"power"];
        cell.imageView.tintColor = [UIColor colorWithRed:230/255.0 green:75/255.0 blue:75/255.0 alpha:255/255.0];

        ABCSwitch *masterSwitch = [[NSClassFromString(@"ABCSwitch") alloc] init];
        masterSwitch.onTintColor = [UIColor colorWithRed:230/255.0 green:75/255.0 blue:75/255.0 alpha:255/255.0];
        [masterSwitch addTarget:self action:@selector(toggleMasterSwitch:) forControlEvents:UIControlEventValueChanged];
        masterSwitch.on = YTMUBool(@"YTMUltimateIsEnabled");
        cell.accessoryView = masterSwitch;

        return cell;
    }

    if (indexPath.section == 0 && indexPath.row == 1) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"safeModeSection"];
        cell.textLabel.text = LOC(@"SAFE_MODE");
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.detailTextLabel.text = LOC(@"SAFE_MODE_DESC");
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.imageView.image = [UIImage systemImageNamed:@"exclamationmark.triangle"];
        cell.imageView.tintColor = [UIColor systemRedColor];
        return cell;
    }

    if (indexPath.section == 1) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"settingsSection"];

        NSArray *settingsData = @[
            @{@"title": LOC(@"PREMIUM_SETTINGS"), @"image": @"flame"},
            @{@"title": LOC(@"PLAYER_SETTINGS"), @"image": @"play.rectangle"},
            @{@"title": LOC(@"THEME_SETTINGS"), @"image": @"paintbrush"},
            @{@"title": LOC(@"NAVBAR_SETTINGS"), @"image": @"sidebar.trailing"},
            @{@"title": LOC(@"TABBAR_SETTINGS"), @"image": @"dock.rectangle"}
        ];

        NSDictionary *settingData = settingsData[indexPath.row];

        cell.textLabel.text = settingData[@"title"];
        cell.detailTextLabel.numberOfLines = 0;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.imageView.image = [UIImage systemImageNamed:settingData[@"image"]];

        return cell;
    }

    if (indexPath.section == 2 && indexPath.row == 3) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"resetSection"];
        cell.textLabel.text = LOC(@"RESET_SETTINGS");
        cell.textLabel.textColor = [UIColor systemRedColor];
        cell.detailTextLabel.text = LOC(@"RESET_SETTINGS_DESC");
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.counterclockwise"];
        cell.imageView.tintColor = [UIColor systemRedColor];
        return cell;
    }

    if (indexPath.section == 2 && indexPath.row > 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"backupSection"];
        BOOL isExport = indexPath.row == 1;
        cell.textLabel.text = LOC(isExport ? @"EXPORT_SETTINGS" : @"IMPORT_SETTINGS");
        cell.detailTextLabel.text = LOC(isExport ? @"EXPORT_SETTINGS_DESC" : @"IMPORT_SETTINGS_DESC");
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.imageView.image = [UIImage systemImageNamed:isExport ? @"square.and.arrow.up" : @"square.and.arrow.down"];
        return cell;
    }

    if (indexPath.section == 2) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cacheSection"];

        cell.textLabel.text = LOC(@"CLEAR_CACHE");

        UILabel *cache = [[UILabel alloc] init];
        cache.text = [self getCacheSize];
        cache.textColor = [UIColor secondaryLabelColor];
        cache.font = [UIFont systemFontOfSize:16];
        cache.textAlignment = NSTextAlignmentRight;
        [cache sizeToFit];

        cell.accessoryView = cache;
        cell.imageView.image = [UIImage systemImageNamed:@"trash"];
        cell.imageView.tintColor = [UIColor redColor];

        return cell;
    }

    if (indexPath.section == 3) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"linkSection"];

        NSArray *settingsData = @[
            @{@"text": [NSString stringWithFormat:LOC(@"TWITTER"), @"Ginsu"],  @"detail": LOC(@"TWITTER_DESC"), @"image": @"ginsu-24@2x"},
            @{@"text": [NSString stringWithFormat:LOC(@"TWITTER"), @"Dayanch96"], @"detail": LOC(@"TWITTER_DESC"), @"image": @"dayanch96-24@2x"},
            @{@"text": LOC(@"DISCORD"), @"detail": LOC(@"DISCORD_DESC"), @"image": @"discord-24@2x"},
            @{@"text": LOC(@"SOURCE_CODE"), @"detail": LOC(@"SOURCE_CODE_DESC"), @"image": @"github-24@2x"}
        ];

        NSDictionary *settingData = settingsData[indexPath.row];

        cell.textLabel.text = settingData[@"text"];
        cell.textLabel.textColor = [UIColor systemBlueColor];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.detailTextLabel.text = settingData[@"detail"];
        cell.detailTextLabel.numberOfLines = 0;

        UIImage *image = [UIImage imageWithContentsOfFile:[NSBundle.ytmu_defaultBundle pathForResource:settingData[@"image"] ofType:@"png" inDirectory:@"icons"]];
        cell.imageView.image = [image imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        return cell;
    }

    return cell;
}

- (NSString *)getCacheSize {
    NSString *cachePath = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSArray *filesArray = [[NSFileManager defaultManager] subpathsOfDirectoryAtPath:cachePath error:nil];

    unsigned long long int folderSize = 0;
    for (NSString *fileName in filesArray) {
        NSString *filePath = [cachePath stringByAppendingPathComponent:fileName];
        NSDictionary *fileAttributes = [[NSFileManager defaultManager] attributesOfItemAtPath:filePath error:nil];
        folderSize += [fileAttributes fileSize];
    }

    NSByteCountFormatter *formatter = [[NSByteCountFormatter alloc] init];
    formatter.countStyle = NSByteCountFormatterCountStyleFile;

    return [formatter stringFromByteCount:folderSize];
}

#pragma mark - UITableViewDelegate
- (BOOL)tableView:(UITableView *)tableView shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    // Master switch row (0,0) is not selectable; the safe-mode row is.
    return !(indexPath.section == 0 && indexPath.row == 0);
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0 && indexPath.row == 1) {
        [self confirmResetSafeMode];
    }

    if (indexPath.section == 2 && indexPath.row == 1) {
        [self exportSettings];
    }

    if (indexPath.section == 2 && indexPath.row == 2) {
        [self importSettings];
    }

    if (indexPath.section == 2 && indexPath.row == 3) {
        [self confirmResetSettings];
    }

    if (indexPath.section == 1) {
        NSArray *controllers = @[[PremiumSettingsController class],
                                 [PlayerSettingsController class],
                                 [ThemeSettingsController class],
                                 [NavBarSettingsController class],
                                 [OtherSettingsController class]];

        if (indexPath.row >= 0 && indexPath.row < controllers.count) {
            UIViewController *controller = [[controllers[indexPath.row] alloc] init];
            [self.navigationController pushViewController:controller animated:YES];
        }
    }

    if (indexPath.section == 2 && indexPath.row == 0) {
        UIActivityIndicatorView *activityIndicator = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        activityIndicator.color = [UIColor labelColor];
        [activityIndicator startAnimating];
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        cell.accessoryView = activityIndicator;

        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            NSString *cachePath = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            [[NSFileManager defaultManager] removeItemAtPath:cachePath error:nil];

            dispatch_async(dispatch_get_main_queue(), ^{
                [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:2]] withRowAnimation:UITableViewRowAnimationNone];
            });
        });
    }

    if (indexPath.section == 3) {
        NSArray *urls = @[@"https://twitter.com/ginsudev",
                        @"https://twitter.com/dayanch96",
                        @"https://discord.gg/VN9ZSeMhEW",
                        @"https://github.com/dayanch96/YTMusicUltimate"];

        if (indexPath.row >= 0 && indexPath.row < urls.count) {
            NSURL *url = [NSURL URLWithString:urls[indexPath.row]];
            if ([[UIApplication sharedApplication] canOpenURL:url]) {
                [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            }
        }
    }

    [tableView deselectRowAtIndexPath:indexPath animated:YES];
}

#pragma mark - Nav bar stuff
- (NSString *)title {
    return @"YTMusicUltimate";
}

- (void)closeButtonTapped:(id)sender {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)toggleMasterSwitch:(UISwitch *)sender {
    YTMUSetObject(@([sender isOn]), @"YTMUltimateIsEnabled");
}

- (void)confirmResetSafeMode {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"SAFE_MODE")
                                                                   message:LOC(@"SAFE_MODE_RESET_CONFIRM")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"YES") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        YTMUResetSafeMode();
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmResetSettings {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:LOC(@"RESET_SETTINGS")
        message:LOC(@"RESET_SETTINGS_CONFIRM")
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"YES")
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            // Defaults = empty prefs, keeping only the master switch
            // and the onboarding marker so neither flips under the user.
            NSMutableDictionary *prefs = [NSMutableDictionary dictionary];
            id master = YTMUAllPrefs()[@"YTMUltimateIsEnabled"];
            if (master) prefs[@"YTMUltimateIsEnabled"] = master;
            prefs[@"onboardingShown"] = @YES;
            YTMUReplacePrefs(prefs);
            [weakSelf.tableView reloadData];
        }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)exportSettings {
    NSData *data = [NSJSONSerialization dataWithJSONObject:YTMUAllPrefs()
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    if (!data) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"WARNING")
                                                                       message:LOC(@"EXPORT_FAILED")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CLOSE") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    [UIPasteboard generalPasteboard].string = json;
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[json] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    [self presentViewController:share animated:YES completion:nil];
}

- (void)importSettings {
    NSString *json = [UIPasteboard generalPasteboard].string;
    // Sanitize: known keys only, right types, clamped ranges, finite
    // numbers, bounded size — an import must not poison prefs.
    NSSet *stringKeys = [NSSet setWithArray:@[@"lastfmApiKey", @"lastfmSecret", @"lastfmSessionKey"]];
    NSDictionary *intRanges = @{@"audioVideoMode": @1, @"downloadQuality": @2, @"sbSkipMode": @1,
                                @"sbCategoryMode": @1, @"seekTime": @4, @"startupPage": @4, @"sbDuration": @60, @"librarySort": @2};
    NSSet *boolKeys = [NSSet setWithArray:@[@"YTMUltimateIsEnabled", @"backgroundDownload", @"backgroundPlayback", @"disableAutoRadio",
        @"downloadAudio", @"downloadCoverImage", @"hideCastButton", @"hideDownloadsTab", @"hideExploreTab",
        @"hideFilterButton", @"hideHistoryButton", @"hideHomeTab", @"hideLibraryTab", @"hideSamplesTab",
        @"lastfmEnabled", @"lowContrast", @"noAds", @"noStickyHeaders", @"noTabBarLabels", @"offlineAutoplayNext",
        @"oledKeyboard", @"oledTheme", @"playbackRateButton", @"premiumWorkaround", @"seekButtons",
        @"selectableLyrics", @"skipWarning", @"sleepTimerFade", @"sponsorBlock", @"volBar", @"onboardingShown"]];
    NSMutableDictionary *prefs = [NSMutableDictionary dictionary];
    id parsed = (json && json.length <= 65536)
        ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil]
        : nil;
    BOOL valid = [parsed isKindOfClass:[NSDictionary class]] && [parsed count] <= 128;
    if (valid) {
        for (NSString *key in parsed) {
            id value = parsed[key];
            if ([stringKeys containsObject:key]) {
                if (![value isKindOfClass:[NSString class]] || [value length] > 512) { valid = NO; break; }
                prefs[key] = value;
            } else if ([boolKeys containsObject:key]) {
                if (![value isKindOfClass:[NSNumber class]]) { valid = NO; break; }
                prefs[key] = @([value boolValue]);
            } else if (intRanges[key]) {
                if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue])) { valid = NO; break; }
                prefs[key] = @(MIN(MAX([value integerValue], 0), [intRanges[key] integerValue]));
            } else if ([key isEqualToString:@"sleepTimerMinutes"]) {
                if (![value isKindOfClass:[NSNumber class]]) { valid = NO; break; }
                prefs[key] = [@[@0, @15, @30, @45, @60] containsObject:@([value integerValue])]
                    ? @([value integerValue]) : @0;
            } else if ([key isEqualToString:@"playbackSpeed"]) {
                if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue])) { valid = NO; break; }
                double speed = [value doubleValue];
                prefs[key] = (speed == 0 || speed == 1.0) ? @0 : @(MIN(MAX(speed, 0.25), 3.0));
            }
            // Unknown keys are dropped, not stored.
        }
    }

    if (!valid) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"WARNING")
                                                                       message:LOC(@"IMPORT_INVALID")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CLOSE") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSString *message = [NSString stringWithFormat:LOC(@"IMPORT_CONFIRM"), (long)[prefs count]];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:LOC(@"IMPORT_SETTINGS")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"YES") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        // Never let an import flip the master switch: keep the current value.
        id master = YTMUAllPrefs()[@"YTMUltimateIsEnabled"];
        if (master) prefs[@"YTMUltimateIsEnabled"] = master;
        else [prefs removeObjectForKey:@"YTMUltimateIsEnabled"];
        YTMUReplacePrefs(prefs);
        [self.tableView reloadData];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
