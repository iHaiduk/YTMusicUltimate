#import "PlayerSettingsController.h"
#import "../Utils/YTMUPrefs.h"

@implementation PlayerSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];

    self.title = LOC(@"PLAYER_SETTINGS");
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
}

#pragma mark - Table view stuff
- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewAutomaticDimension;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 6;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 9;
        case 1: return 3;
        case 2: return 4;
        case 3: return 2;
        case 4: return 2;
        case 5: return 4;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 4) return LOC(@"SLEEP_TIMER");
    if (section == 5) return LOC(@"LASTFM");
    return nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 3) {
        return LOC(@"SEEK_TIME_FOOTER");
    }

    return nil;
}

-(UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];

    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    }


    if (indexPath.section == 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"boolsCell"];
        
        NSArray *settingsData = @[
            @{@"title": LOC(@"DOWNLOAD_AUDIO"), @"desc": LOC(@"DOWNLOAD_AUDIO_DESC"), @"key": @"downloadAudio"},
            @{@"title": LOC(@"DOWNLOAD_COVER"), @"desc": LOC(@"DOWNLOAD_COVER_DESC"), @"key": @"downloadCoverImage"},
            @{@"title": LOC(@"PLAYBACK_RATE_BUTTON"), @"desc": LOC(@"PLAYBACK_RATE_BUTTON_DESC"), @"key": @"playbackRateButton"},
            @{@"title": LOC(@"SELECTABLE_LYRICS"), @"desc": LOC(@"SELECTABLE_LYRICS_DESC"), @"key": @"selectableLyrics"},
            @{@"title": LOC(@"VOLBAR"), @"desc": LOC(@"VOLBAR_DESC"), @"key": @"volBar"},
            @{@"title": LOC(@"NO_AUTORADIO"), @"desc": LOC(@"NO_AUTORADIO_DESC"), @"key": @"disableAutoRadio"},
            @{@"title": LOC(@"SKIP_CONTENT_WARNING"), @"desc": LOC(@"SKIP_CONTENT_WARNING_DESC"), @"key": @"skipWarning"},
            @{@"title": LOC(@"OFFLINE_AUTOPLAY_NEXT"), @"desc": LOC(@"OFFLINE_AUTOPLAY_NEXT_DESC"), @"key": @"offlineAutoplayNext"},
            @{@"title": LOC(@"BACKGROUND_DOWNLOAD"), @"desc": LOC(@"BACKGROUND_DOWNLOAD_DESC"), @"key": @"backgroundDownload"}
        ];

        NSDictionary *data = settingsData[indexPath.row];

        cell.textLabel.text = data[@"title"];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.detailTextLabel.text = data[@"desc"];
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        ABCSwitch *switchControl = [[NSClassFromString(@"ABCSwitch") alloc] init];
        switchControl.onTintColor = [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
        [switchControl addTarget:self action:@selector(toggleSwitch:) forControlEvents:UIControlEventValueChanged];
        switchControl.tag = indexPath.row;
        switchControl.on = [data[@"key"] isEqualToString:@"backgroundDownload"] && YTMUAllPrefs()[@"backgroundDownload"] == nil
            ? YES : YTMUBool(data[@"key"]);
        cell.accessoryView = switchControl;

        return cell;
    }

    if (indexPath.section == 1 && indexPath.row == 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"avCell"];
        cell.textLabel.text = LOC(@"AV_DEFAULT_MODE");

        UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[[UIImage systemImageNamed:@"music.note"], [UIImage systemImageNamed:@"film"]]];
        control.selectedSegmentIndex = MIN(MAX(YTMUInt(@"audioVideoMode"), 0), 1);
        [control addTarget:self action:@selector(controlSelect:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = control;

        return cell;
    }

    if (indexPath.section == 1 && indexPath.row == 1) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"downloadQualityCell"];
        cell.textLabel.text = LOC(@"DOWNLOAD_QUALITY");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;

        UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[LOC(@"QUALITY_BEST"), LOC(@"QUALITY_MEDIUM"), LOC(@"QUALITY_LOW")]];
        control.selectedSegmentIndex = MIN(MAX(YTMUInt(@"downloadQuality"), 0), 2);
        [control addTarget:self action:@selector(downloadQualitySelect:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = control;

        return cell;
    }

    if (indexPath.section == 1 && indexPath.row == 2) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"playbackSpeedCell"];
        cell.textLabel.text = LOC(@"PLAYBACK_SPEED");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.detailTextLabel.text = LOC(@"PLAYBACK_SPEED_DESC");
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        UITextField *textField = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 60, cell.contentView.frame.size.height)];
        double speed = YTMUDouble(@"playbackSpeed");
        textField.text = speed > 0 ? [NSString stringWithFormat:@"%g", speed] : @"";
        textField.placeholder = @"1.0";
        textField.font = [UIFont systemFontOfSize:13.0];
        textField.keyboardType = UIKeyboardTypeDecimalPad;
        textField.textAlignment = NSTextAlignmentRight;
        textField.inputAccessoryView = [self KBToolbar:textField];
        textField.delegate = self;
        textField.tag = 1;
        cell.accessoryView = textField;

        return cell;
    }

    if (indexPath.section == 2) {
        if (indexPath.row == 0) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sbBoolCell"];

            cell.textLabel.text = LOC(@"SKIP_NONMUSIC_PARTS");
            cell.textLabel.adjustsFontSizeToFitWidth = YES;
            cell.detailTextLabel.text = LOC(@"SKIP_NONMUSIC_PARTS_DESC");
            cell.detailTextLabel.numberOfLines = 0;
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

            ABCSwitch *switchControl = [[NSClassFromString(@"ABCSwitch") alloc] init];
            switchControl.onTintColor = [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
            [switchControl addTarget:self action:@selector(toggleSBSwitch:) forControlEvents:UIControlEventValueChanged];
            switchControl.tag = indexPath.row;
            switchControl.on = YTMUBool(@"sponsorBlock");
            cell.accessoryView = switchControl;

            return cell;
        }

        if (indexPath.row == 1) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sbBehaviorCell"];

            cell.textLabel.text = LOC(@"SB_BEHAVIOR");

            UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[LOC(@"SB_SKIP"), LOC(@"SB_ASK")]];
            control.selectedSegmentIndex = MIN(MAX(YTMUInt(@"sbSkipMode"), 0), 1);
            [control addTarget:self action:@selector(controlSbSelect:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = control;

            return cell;
        }

        if (indexPath.row == 2) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sbDurationCell"];

            cell.textLabel.text = LOC(@"SB_NOTIF_DURATION");
            cell.textLabel.adjustsFontSizeToFitWidth = YES;

            UITextField *textField = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 80, cell.contentView.frame.size.height)];
            textField.text = [NSString stringWithFormat:@"%ld", (long)YTMUInt(@"sbDuration")];
            textField.font = [UIFont systemFontOfSize:13.0];
            textField.keyboardType = UIKeyboardTypeNumberPad;
            textField.textAlignment = NSTextAlignmentRight;
            textField.inputAccessoryView = [self KBToolbar:textField];
            textField.delegate = self;

            cell.accessoryView = textField;

            return cell;
        }

        if (indexPath.row == 3) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sbCategoryCell"];
            cell.textLabel.text = LOC(@"SB_CATEGORIES");
            cell.textLabel.adjustsFontSizeToFitWidth = YES;

            UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[LOC(@"SB_OFFTOPIC"), LOC(@"SB_ALL")]];
            control.selectedSegmentIndex = MIN(MAX(YTMUInt(@"sbCategoryMode"), 0), 1);
            [control addTarget:self action:@selector(sbCategorySelect:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = control;

            return cell;
        }
    }

    if (indexPath.section == 3) {
        if (indexPath.row == 0) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"seekButtonsCell"];

            cell.textLabel.text = LOC(@"SEEK_BUTTONS");
            cell.textLabel.numberOfLines = 0;

            ABCSwitch *seekButtons = [[NSClassFromString(@"ABCSwitch") alloc] init];
            seekButtons.onTintColor = [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
            [seekButtons addTarget:self action:@selector(toggleSeekButtons:) forControlEvents:UIControlEventValueChanged];
            seekButtons.on = YTMUBool(@"seekButtons");
            cell.accessoryView = seekButtons;

            return cell;
        }

        if (indexPath.row == 1) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"seekTimeCell"];
            UISegmentedControl *seekTime = [[UISegmentedControl alloc] initWithItems:@[LOC(@"DEFAULT"), @"10", @"20", @"30", @"60"]];

            for (UIView *segmentView in seekTime.subviews) {
                for (UIView *subview in segmentView.subviews) {
                    if ([subview isKindOfClass:[UILabel class]]) {
                        UILabel *label = (UILabel *)subview;
                        label.adjustsFontSizeToFitWidth = YES;
                    }
                }
            }

            seekTime.selectedSegmentIndex = MIN(MAX(YTMUInt(@"seekTime"), 0), 4);
            [seekTime addTarget:self action:@selector(seekTimeSelect:) forControlEvents:UIControlEventValueChanged];
            [cell.contentView addSubview:seekTime];
            seekTime.translatesAutoresizingMaskIntoConstraints = NO;
            [seekTime.centerYAnchor constraintEqualToAnchor:cell.contentView.centerYAnchor].active = YES;
            [seekTime.centerXAnchor constraintEqualToAnchor:cell.contentView.centerXAnchor].active = YES;
            [seekTime.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:5.0].active = YES;
            [seekTime.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-5.0].active = YES;

            return cell;
        }
    }

    if (indexPath.section == 4 && indexPath.row == 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sleepTimerCell"];
        cell.textLabel.text = LOC(@"SLEEP_TIMER");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;

        UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[LOC(@"OFF"), @"15", @"30", @"45", @"60"]];
        NSUInteger idx = [@[@0, @15, @30, @45, @60] indexOfObject:@(YTMUInt(@"sleepTimerMinutes"))];
        control.selectedSegmentIndex = idx == NSNotFound ? 0 : (NSInteger)idx;
        [control addTarget:self action:@selector(sleepTimerSelect:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = control;

        return cell;
    }

    if (indexPath.section == 4 && indexPath.row == 1) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"sleepFadeCell"];
        cell.textLabel.text = LOC(@"SLEEP_TIMER_FADE");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.detailTextLabel.text = LOC(@"SLEEP_TIMER_FADE_DESC");
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];

        ABCSwitch *switchControl = [[NSClassFromString(@"ABCSwitch") alloc] init];
        switchControl.onTintColor = [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
        [switchControl addTarget:self action:@selector(toggleSleepFade:) forControlEvents:UIControlEventValueChanged];
        switchControl.on = YTMUBool(@"sleepTimerFade");
        cell.accessoryView = switchControl;

        return cell;
    }

    if (indexPath.section == 5 && indexPath.row == 0) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"lastfmEnabledCell"];
        cell.textLabel.text = LOC(@"LASTFM_ENABLED");
        cell.textLabel.adjustsFontSizeToFitWidth = YES;

        ABCSwitch *switchControl = [[NSClassFromString(@"ABCSwitch") alloc] init];
        switchControl.onTintColor = [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
        [switchControl addTarget:self action:@selector(toggleLastfm:) forControlEvents:UIControlEventValueChanged];
        switchControl.on = YTMUBool(@"lastfmEnabled");
        cell.accessoryView = switchControl;

        return cell;
    }

    if (indexPath.section == 5) {
        // Rows 1..3: API key / secret / session key. Tags 2..4 select the
        // pref key in textFieldDidEndEditing:.
        NSArray *fields = @[
            @{@"title": LOC(@"LASTFM_API_KEY"), @"key": @"lastfmApiKey", @"secure": @NO},
            @{@"title": LOC(@"LASTFM_SECRET"), @"key": @"lastfmSecret", @"secure": @YES},
            @{@"title": LOC(@"LASTFM_SESSION_KEY"), @"key": @"lastfmSessionKey", @"secure": @YES}
        ];
        NSDictionary *field = fields[indexPath.row - 1];

        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"lastfmFieldCell"];
        cell.textLabel.text = field[@"title"];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;

        UITextField *textField = [[UITextField alloc] initWithFrame:CGRectMake(0, 0, 160, cell.contentView.frame.size.height)];
        textField.text = YTMUString(field[@"key"]) ?: @"";
        textField.font = [UIFont systemFontOfSize:13.0];
        textField.textAlignment = NSTextAlignmentRight;
        textField.secureTextEntry = [field[@"secure"] boolValue];
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.inputAccessoryView = [self KBToolbar:textField];
        textField.delegate = self;
        textField.tag = indexPath.row + 1;
        cell.accessoryView = textField;

        return cell;
    }

    return cell;
}

- (BOOL)tableView:(UITableView *)tableView shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}

- (void)toggleSwitch:(UISwitch *)sender {
    NSArray *settingsData = @[
        @{@"key": @"downloadAudio"},
        @{@"key": @"downloadCoverImage"},
        @{@"key": @"playbackRateButton"},
        @{@"key": @"selectableLyrics"},
        @{@"key": @"volBar"},
        @{@"key": @"disableAutoRadio"},
        @{@"key": @"skipWarning"},
        @{@"key": @"offlineAutoplayNext"},
        @{@"key": @"backgroundDownload"},
    ];

    YTMUSetObject(@([sender isOn]), settingsData[sender.tag][@"key"]);
}

- (void)toggleSBSwitch:(UISwitch *)sender {
    YTMUSetObject(@([sender isOn]), @"sponsorBlock");
}

- (void)controlSbSelect:(UISegmentedControl *)sender {
    YTMUSetObject(@(sender.selectedSegmentIndex), @"sbSkipMode");
}

- (void)toggleSeekButtons:(UISwitch *)sender {
    YTMUSetObject(@([sender isOn]), @"seekButtons");
}

- (void)controlSelect:(UISegmentedControl *)sender {
    YTMUSetObject(@(sender.selectedSegmentIndex), @"audioVideoMode");
}

- (void)seekTimeSelect:(UISegmentedControl *)sender {
    YTMUSetObject(@(sender.selectedSegmentIndex), @"seekTime");
}

- (void)downloadQualitySelect:(UISegmentedControl *)sender {
    YTMUSetObject(@(sender.selectedSegmentIndex), @"downloadQuality");
}

- (void)sbCategorySelect:(UISegmentedControl *)sender {
    YTMUSetObject(@(sender.selectedSegmentIndex), @"sbCategoryMode");
}

- (void)sleepTimerSelect:(UISegmentedControl *)sender {
    YTMUSetObject(@[@0, @15, @30, @45, @60][sender.selectedSegmentIndex], @"sleepTimerMinutes");
}

- (void)toggleSleepFade:(UISwitch *)sender {
    YTMUSetObject(@([sender isOn]), @"sleepTimerFade");
}

- (void)toggleLastfm:(UISwitch *)sender {
    YTMUSetObject(@([sender isOn]), @"lastfmEnabled");
}

// Text field tags: 0 = sbDuration, 1 = playbackSpeed, 2..4 = Last.fm keys.
- (void)textFieldDidEndEditing:(UITextField *)textField {
    if (textField.tag == 1) {
        NSString *text = [textField.text stringByReplacingOccurrencesOfString:@"," withString:@"."];
        double speed = [text doubleValue];
        // Empty / 1.0 means "don't touch playback speed" (stored as 0).
        speed = (speed == 0 || speed == 1.0) ? 0 : MIN(MAX(speed, 0.25), 3.0);
        YTMUSetObject(@(speed), @"playbackSpeed");
        textField.text = speed > 0 ? [NSString stringWithFormat:@"%g", speed] : @"";
        return;
    }

    if (textField.tag >= 2) {
        NSString *key = @[@"lastfmApiKey", @"lastfmSecret", @"lastfmSessionKey"][textField.tag - 2];
        NSString *value = [textField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        YTMUSetObject(value.length ? value : nil, key);
        return;
    }

    NSArray *emptyVals = @[@"", @"0"];
    YTMUSetObject(@([emptyVals containsObject:textField.text] ? 10 : [textField.text integerValue]), @"sbDuration");
    textField.text = [NSString stringWithFormat:@"%ld", (long)YTMUInt(@"sbDuration")];
}

- (UIView *)KBToolbar:(UITextField *)textField {
    UIToolbar *toolbar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, CGRectGetWidth(self.view.frame), 44)];
    toolbar.barStyle = UIBarStyleDefault;

    UIBarButtonItem *flexibleSpace = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *hideKeyboardButton = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(hideKeyboard)];

    [toolbar setItems:@[flexibleSpace, hideKeyboardButton]];

    return toolbar;
}

- (void)hideKeyboard {
    [self.view endEditing:YES];
}

@end