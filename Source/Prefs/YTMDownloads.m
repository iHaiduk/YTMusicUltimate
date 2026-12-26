#import "YTMDownloads.h"
#import "../Utils/YTMUPrefs.h"
#import "YTMUOfflinePlayerViewController.h"

@interface YTMDownloads ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *metadataCache;
@property (nonatomic, copy) NSString *folderArtist; // nil = library root
@property (nonatomic, strong) NSArray<NSString *> *allAudioFiles;
@end

@implementation YTMDownloads


#pragma mark - Track metadata (embedded > sidecar PNG > filename > placeholder)

- (NSURL *)downloadsFolderURL {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    return [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];
}

- (UIImage *)placeholderArtwork {
    static UIImage *placeholder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGSize size = CGSizeMake(120, 120);
        UIGraphicsBeginImageContextWithOptions(size, YES, 0);
        [[UIColor colorWithWhite:0.16 alpha:1.0] setFill];
        UIRectFill(CGRectMake(0, 0, size.width, size.height));
        UIImage *note = [UIImage systemImageNamed:@"music.note"
                                withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:44]];
        note = [note imageWithTintColor:[[UIColor whiteColor] colorWithAlphaComponent:0.55]
                          renderingMode:UIImageRenderingModeAlwaysOriginal];
        CGSize noteSize = note.size;
        [note drawInRect:CGRectMake((size.width - noteSize.width) / 2,
                                    (size.height - noteSize.height) / 2,
                                    noteSize.width, noteSize.height)];
        placeholder = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    });
    return placeholder;
}

// Synchronous part: filename parse + sidecar cover. Embedded metadata
// fills in asynchronously and reloads the row when it lands.
- (NSDictionary *)metadataForFile:(NSString *)fileName {
    if (!self.metadataCache) self.metadataCache = [NSMutableDictionary dictionary];
    NSDictionary *cached = self.metadataCache[fileName];
    if (cached) return cached;

    NSString *baseName = [fileName stringByDeletingPathExtension];
    NSString *title = baseName;
    NSString *artist = @"";
    NSArray<NSString *> *parts = [baseName componentsSeparatedByString:@" - "];
    if (parts.count > 1) {
        artist = parts.firstObject;
        title = [[parts subarrayWithRange:NSMakeRange(1, parts.count - 1)] componentsJoinedByString:@" - "];
    }
    NSURL *folder = [self downloadsFolderURL];
    UIImage *artwork = [self downscaledArtwork:[UIImage imageWithContentsOfFile:
                        [folder URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", baseName]].path]];
    NSMutableDictionary *info = [@{
        @"title": title ?: @"",
        @"artist": artist ?: @"",
        @"artwork": artwork ?: [self placeholderArtwork],
        @"duration": @0,
        @"embeddedLoaded": @NO,
    } mutableCopy];
    self.metadataCache[fileName] = info;

    NSURL *audioURL = [folder URLByAppendingPathComponent:fileName];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:nil];
    [asset loadValuesAsynchronouslyForKeys:@[@"commonMetadata", @"duration"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *live = self.metadataCache[fileName];
            if (!live || [live[@"embeddedLoaded"] boolValue]) return;
            live[@"embeddedLoaded"] = @YES;
            NSString *previousArtist = live[@"artist"];
            BOOL artistChanged = NO;
            for (AVMetadataItem *item in asset.commonMetadata) {
                if ([item.commonKey isEqualToString:AVMetadataCommonKeyTitle] &&
                    [item.stringValue length] > 0) {
                    live[@"title"] = item.stringValue;
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtist] &&
                           [item.stringValue length] > 0) {
                    live[@"artist"] = item.stringValue;
                    artistChanged = ![previousArtist isEqualToString:item.stringValue];
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtwork] &&
                           item.dataValue.length > 0) {
                    UIImage *embedded = [self downscaledArtwork:[UIImage imageWithData:item.dataValue]];
                    if (embedded) live[@"artwork"] = embedded;
                }
            }
            NSTimeInterval seconds = CMTimeGetSeconds(asset.duration);
            if (seconds > 0 && isfinite(seconds)) live[@"duration"] = @(seconds);
            if (!self.tableView) return;
            if (artistChanged && self.folderArtist.length == 0) {
                [self.tableView reloadData]; // regroup folders
                return;
            }
            NSUInteger row = [self.audioFiles indexOfObject:fileName];
            NSInteger section = self.folderArtist.length > 0 ? 0 : 1;
            if (row != NSNotFound && (NSInteger)row < [self.tableView numberOfRowsInSection:section]) {
                [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:section]]
                                      withRowAnimation:UITableViewRowAnimationNone];
            }
        });
    }];
    return info;
}

- (UIImage *)downscaledArtwork:(UIImage *)image {
    if (!image || MAX(image.size.width, image.size.height) <= 600) return image;
    CGFloat scale = 600 / MAX(image.size.width, image.size.height);
    CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
    UIGraphicsBeginImageContextWithOptions(size, YES, 1.0);
    [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    UIImage *scaled = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return scaled ?: image;
}

- (NSString *)durationText:(NSTimeInterval)seconds {
    if (seconds <= 0) return nil;
    NSInteger total = (NSInteger)llround(seconds);
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(total / 60), (long)(total % 60)];
}

- (UIImage *)roundedThumbnail:(UIImage *)image {
    CGFloat target = 44;
    CGSize size = CGSizeMake(target, target);
    UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
    [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, target, target) cornerRadius:6] addClip];
    // Aspect-fill crop, like the original app's square covers.
    CGFloat scale = MAX(target / image.size.width, target / image.size.height);
    CGSize scaled = CGSizeMake(image.size.width * scale, image.size.height * scale);
    [image drawInRect:CGRectMake((target - scaled.width) / 2, (target - scaled.height) / 2,
                                 scaled.width, scaled.height)];
    UIImage *rounded = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return [rounded imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = [UIColor colorWithRed:3/255.0 green:3/255.0 blue:3/255.0 alpha:1.0];
    [self.view addSubview:self.tableView];

    [NSLayoutConstraint activateConstraints:@[
        [self.tableView.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.tableView.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],
        [self.tableView.widthAnchor constraintEqualToAnchor:self.view.widthAnchor],
        [self.tableView.heightAnchor constraintEqualToAnchor:self.view.heightAnchor]
    ]];

    [self maybeShowEmptyState];
    [self refreshAudioFiles];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadData) name:@"ReloadDataNotification" object:nil];
}

- (void)maybeShowEmptyState {
    if (self.audioFiles.count == 0) {
        self.imageView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"yt_outline_audio_48pt" inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil]];
        self.imageView.contentMode = UIViewContentModeScaleAspectFit;
        self.imageView.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
        self.imageView.translatesAutoresizingMaskIntoConstraints = NO;
        [self.tableView addSubview:self.imageView];

        self.label = [[UILabel alloc] initWithFrame:CGRectZero];
        self.label.text = LOC(@"EMPTY");
        self.label.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
        self.label.numberOfLines = 0;
        self.label.font = [UIFont systemFontOfSize:16];
        self.label.textAlignment = NSTextAlignmentCenter;
        self.label.translatesAutoresizingMaskIntoConstraints = NO;
        [self.label sizeToFit];
        [self.tableView addSubview:self.label];

        [NSLayoutConstraint activateConstraints:@[
            [self.imageView.centerXAnchor constraintEqualToAnchor:self.tableView.centerXAnchor],
            [self.imageView.bottomAnchor constraintEqualToAnchor:self.tableView.centerYAnchor constant:-30],
            [self.imageView.widthAnchor constraintEqualToConstant:48],
            [self.imageView.heightAnchor constraintEqualToConstant:48],

            [self.label.centerXAnchor constraintEqualToAnchor:self.tableView.centerXAnchor],
            [self.label.topAnchor constraintEqualToAnchor:self.imageView.bottomAnchor constant:20],
            [self.label.leadingAnchor constraintEqualToAnchor:self.tableView.leadingAnchor constant:20],
            [self.label.trailingAnchor constraintEqualToAnchor:self.tableView.trailingAnchor constant:-20],
        ]];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)reloadData {
    [self refreshAudioFiles];
    [self.tableView reloadData];
}

- (void)refreshAudioFiles {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *downloadsURL = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];

    NSError *error;
    NSArray *allFiles = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:downloadsURL.path error:&error];

    if (error) {
        NSLog(@"Error reading contents of directory: %@", error.localizedDescription);
        return;
    }

    NSPredicate *m4aPredicate = [NSPredicate predicateWithFormat:@"SELF ENDSWITH[c] '.m4a'"];
    NSPredicate *mp3Predicate = [NSPredicate predicateWithFormat:@"SELF ENDSWITH[c] '.mp3'"];
    NSPredicate *predicate = [NSCompoundPredicate orPredicateWithSubpredicates:@[m4aPredicate, mp3Predicate]];

    self.allAudioFiles = [[allFiles filteredArrayUsingPredicate:predicate]
                          sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    if (self.folderArtist.length > 0) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (NSString *file in self.allAudioFiles) {
            NSString *fileArtist = [self metadataForFile:file][@"artist"];
            if (fileArtist.length == 0) fileArtist = LOC(@"UNKNOWN_ARTIST");
            if ([fileArtist isEqualToString:self.folderArtist]) {
                [filtered addObject:file];
            }
        }
        self.audioFiles = filtered;
    } else {
        self.audioFiles = [NSMutableArray arrayWithArray:self.allAudioFiles];
    }

    self.imageView.tintColor = self.audioFiles.count == 0 ? [[UIColor whiteColor] colorWithAlphaComponent:0.8] : [UIColor clearColor];
    self.label.textColor = self.audioFiles.count == 0 ? [[UIColor whiteColor] colorWithAlphaComponent:0.8] : [UIColor clearColor];
}


// Library root groups tracks into artist folders (album metadata is
// not embedded by downloads yet, artist is the honest grouping; the
// flat all-songs list stays below the folders).
- (NSArray<NSString *> *)folderArtists {
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *artists = [NSMutableArray array];
    for (NSString *file in self.allAudioFiles) {
        NSString *artist = [self metadataForFile:file][@"artist"];
        if (artist.length == 0) artist = LOC(@"UNKNOWN_ARTIST");
        if (![seen containsObject:artist]) {
            [seen addObject:artist];
            [artists addObject:artist];
        }
    }
    return [artists sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

- (NSArray<NSString *> *)filesForArtist:(NSString *)artist {
    NSMutableArray *files = [NSMutableArray array];
    for (NSString *file in self.allAudioFiles) {
        NSString *fileArtist = [self metadataForFile:file][@"artist"];
        if (fileArtist.length == 0) fileArtist = LOC(@"UNKNOWN_ARTIST");
        if ([fileArtist isEqualToString:artist]) [files addObject:file];
    }
    return files;
}

- (BOOL)isTrackSection:(NSInteger)section {
    return self.folderArtist.length > 0 ? section == 0 : section == 1;
}

#pragma mark - Table view stuff
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.folderArtist.length > 0) return section == 0 ? self.folderArtist : nil;
    if (section == 0) return LOC(@"ARTISTS");
    if (section == 1) return LOC(@"ALL_SONGS");
    return nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    return UITableViewAutomaticDimension;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.folderArtist.length > 0 ? 1 : 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.folderArtist.length > 0) return self.audioFiles.count;
    if (section == 0) return [self folderArtists].count;
    if (section == 1) return self.audioFiles.count;
    return 2;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    }

    if (self.folderArtist.length == 0 && indexPath.section == 0) {
        NSString *artist = [self folderArtists][indexPath.row];
        NSArray<NSString *> *files = [self filesForArtist:artist];
        NSDictionary *info = files.count > 0 ? [self metadataForFile:files.firstObject] : nil;
        cell.textLabel.text = artist;
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.detailTextLabel.text = [NSString stringWithFormat:LOC(@"TRACK_COUNT"), (unsigned long)files.count];
        cell.detailTextLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
        cell.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.25];
        cell.imageView.image = [self roundedThumbnail:info[@"artwork"] ?: [self placeholderArtwork]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }

    if ([self isTrackSection:indexPath.section] && indexPath.row < (NSInteger)self.audioFiles.count) {
        NSDictionary *info = [self metadataForFile:self.audioFiles[indexPath.row]];
        cell.textLabel.text = info[@"title"];
        cell.textLabel.numberOfLines = 1;
        cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        cell.textLabel.textColor = [UIColor whiteColor];
        NSString *duration = [self durationText:[info[@"duration"] doubleValue]];
        NSMutableArray<NSString *> *detail = [NSMutableArray array];
        if ([info[@"artist"] length] > 0) [detail addObject:info[@"artist"]];
        if (duration) [detail addObject:duration];
        cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
        cell.detailTextLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
        cell.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.25];
        cell.imageView.image = [self roundedThumbnail:info[@"artwork"]];
        cell.imageView.contentMode = UIViewContentModeScaleAspectFill;
        cell.imageView.clipsToBounds = YES;
        cell.accessoryType = UITableViewCellAccessoryNone;
    }

    else if (indexPath.section == 2) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell0"];
        NSArray *settingsData = @[
            @{@"title": LOC(@"SHARE_ALL"), @"icon": @"square.and.arrow.up.on.square"},
            @{@"title": LOC(@"REMOVE_ALL"), @"icon": @"trash"},
        ];

        NSDictionary *data = settingsData[indexPath.row];

        cell.textLabel.text = data[@"title"];
        cell.textLabel.textColor = [UIColor whiteColor];
        cell.textLabel.adjustsFontSizeToFitWidth = YES;
        cell.imageView.image = [UIImage systemImageNamed:data[@"icon"]];
        cell.imageView.tintColor = indexPath.row == 1 ? [UIColor redColor] : [UIColor colorWithRed:30.0/255.0 green:150.0/255.0 blue:245.0/255.0 alpha:1.0];
        cell.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.25];
    }

    return cell;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self isTrackSection:indexPath.section]) {
        UIContextualAction *shareAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"" handler:^(UIContextualAction * _Nonnull action, __kindof UIView * _Nonnull sourceView, void (^ _Nonnull completionHandler)(BOOL)) {
            [self showActivityViewControllerForIndexPath:indexPath];
            completionHandler(YES);
        }];
        shareAction.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
        shareAction.backgroundColor = [UIColor systemBlueColor];

        UIContextualAction *renameAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:@"" handler:^(UIContextualAction * _Nonnull action, __kindof UIView * _Nonnull sourceView, void (^ _Nonnull completionHandler)(BOOL)) {
            [self renameFileForIndexPath:indexPath];
            completionHandler(YES);
        }];
        renameAction.image = [UIImage systemImageNamed:@"pencil"];
        renameAction.backgroundColor = [UIColor systemOrangeColor];

        UIContextualAction *deleteAction = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"" handler:^(UIContextualAction * _Nonnull action, __kindof UIView * _Nonnull sourceView, void (^ _Nonnull completionHandler)(BOOL)) {
            [self deleteFileForIndexPath:indexPath];
            completionHandler(YES);
        }];
        deleteAction.image = [UIImage systemImageNamed:@"trash"];

        UISwipeActionsConfiguration *configuration = [UISwipeActionsConfiguration configurationWithActions:@[deleteAction, renameAction, shareAction]];
        configuration.performsFirstActionWithFullSwipe = YES;

        return configuration;
    } else {
        return nil;
    }
}

- (void)showActivityViewControllerForIndexPath:(NSIndexPath *)indexPath {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *audioURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@", self.audioFiles[indexPath.row]]];

    [self activityControllerWithObjects:@[audioURL] sender:[self.tableView cellForRowAtIndexPath:indexPath]];
}

- (void)renameFileForIndexPath:(NSIndexPath *)indexPath {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *audioURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@", self.audioFiles[indexPath.row]]];
    NSURL *coverURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.png", [self.audioFiles[indexPath.row] stringByDeletingPathExtension]]];

    UITextView *textView = [[UITextView alloc] init];
    textView.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.15];
    textView.layer.cornerRadius = 3.0;
    textView.layer.borderWidth = 1.0;
    textView.layer.borderColor = [[UIColor grayColor] colorWithAlphaComponent:0.5].CGColor;
    textView.textColor = [UIColor whiteColor];
    textView.text = [self.audioFiles[indexPath.row] stringByDeletingPathExtension];
    textView.editable = YES;
    textView.scrollEnabled = YES;
    textView.textAlignment = NSTextAlignmentNatural;
    textView.font = [UIFont systemFontOfSize:14.0];

    YTAlertView *alertView = [NSClassFromString(@"YTAlertView") confirmationDialogWithAction:^{
        NSString *newName = [textView.text stringByReplacingOccurrencesOfString:@"/" withString:@""];
        NSString *extension = [audioURL pathExtension];

        NSURL *newAudioURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.%@", newName, extension]];
        NSURL *newCoverURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.png", newName]];

        NSError *error = nil;
        [[NSFileManager defaultManager] moveItemAtURL:audioURL toURL:newAudioURL error:&error];
        [[NSFileManager defaultManager] moveItemAtURL:coverURL toURL:newCoverURL error:&error];

        if (!error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self reloadData];
                [[NSClassFromString(@"YTMToastController") alloc] showMessage:LOC(@"DONE")];
            });
        }
    }
    actionTitle:LOC(@"RENAME")];
    alertView.title = @"YTMusicUltimate";

    UIView *customView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, alertView.frameForDialog.size.width - 50, 75)];
    textView.frame = customView.frame;
    [customView addSubview:textView];

    alertView.customContentView = customView;
    [alertView show];
}

- (void)deleteFileForIndexPath:(NSIndexPath *)indexPath {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *audioURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@", self.audioFiles[indexPath.row]]];
    NSURL *coverURL = [documentsURL URLByAppendingPathComponent:[NSString stringWithFormat:@"YTMusicUltimate/%@.png", [self.audioFiles[indexPath.row] stringByDeletingPathExtension]]];

    YTAlertView *alertView = [NSClassFromString(@"YTAlertView") confirmationDialogWithAction:^{
        BOOL audioRemoved = [[NSFileManager defaultManager] removeItemAtURL:audioURL error:nil];
        [[NSFileManager defaultManager] removeItemAtURL:coverURL error:nil]; // sidecar may not exist

        if (audioRemoved) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.metadataCache removeObjectForKey:self.audioFiles[indexPath.row]];
                [self reloadData];
                [self maybeShowEmptyState];
            });
        }
    }
    actionTitle:LOC(@"DELETE")];
    alertView.title = @"YTMusicUltimate";
    alertView.subtitle = [NSString stringWithFormat:LOC(@"DELETE_MESSAGE"), [self.audioFiles[indexPath.row] stringByDeletingPathExtension]];
    [alertView show];
}

- (BOOL)tableView:(UITableView *)tableView shouldHighlightRowAtIndexPath:(NSIndexPath *)indexPath {
    return YES;
}

- (void)openFolderForArtist:(NSString *)artist {
    YTMDownloads *folder = [[YTMDownloads alloc] init];
    folder.folderArtist = artist;
    folder.title = artist;
    if (self.navigationController) {
        [self.navigationController pushViewController:folder animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        folder.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:folder
                                                          action:@selector(closeModal)];
        [self presentViewController:nav animated:YES completion:nil];
    }
}

- (void)closeModal {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.folderArtist.length == 0 && indexPath.section == 0) {
        [self openFolderForArtist:[self folderArtists][indexPath.row]];
        return;
    }
    if ([self isTrackSection:indexPath.section] && indexPath.row < (NSInteger)self.audioFiles.count) {
        // Queue is the list the user opened (album folder or all songs);
        // next/prev/autoplay live in the player, no need to close it.
        YTMUOfflinePlayerViewController *player = [[YTMUOfflinePlayerViewController alloc] init];
        player.queueFiles = [self.audioFiles copy];
        player.startIndex = indexPath.row;
        // Capture values, not self: minimizing the player dismisses
        // this controller, and the queue must keep playing. The
        // mutable info dictionaries are shared, so async embedded
        // metadata still lands in the snapshot.
        NSURL *folderURL = [self downloadsFolderURL];
        NSMutableDictionary<NSString *, NSDictionary *> *infoSnapshot =
            [NSMutableDictionary dictionary];
        for (NSString *file in player.queueFiles) {
            infoSnapshot[file] = [self metadataForFile:file];
        }
        player.infoProvider = ^NSDictionary *(NSString *fileName) {
            return infoSnapshot[fileName];
        };
        player.fileURLProvider = ^NSURL *(NSString *fileName) {
            return [folderURL URLByAppendingPathComponent:fileName];
        };
        player.modalPresentationStyle = UIModalPresentationFullScreen;
        [self presentViewController:player animated:YES completion:nil];
        return;
    }
    if (indexPath.section == 2) {
        if (indexPath.row == 0) [self shareAll:indexPath];
        if (indexPath.row == 1) [self removeAll];
    }
}

- (void)shareAll:(NSIndexPath *)indexPath {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *audiosFolder = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];

    NSArray<NSURL *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:audiosFolder
                                                               includingPropertiesForKeys:@[NSURLNameKey, NSURLIsDirectoryKey]
                                                                                  options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                    error:nil];

    NSPredicate *predicate = [NSPredicate predicateWithFormat:@"pathExtension.lowercaseString == 'm4a' || pathExtension.lowercaseString == 'mp3'"];
    files = [files filteredArrayUsingPredicate:predicate];

    [self activityControllerWithObjects:files sender:[self.tableView cellForRowAtIndexPath:indexPath]];
}

- (void)removeAll {
    NSURL *documentsURL = [[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSURL *audiosFolder = [documentsURL URLByAppendingPathComponent:@"YTMusicUltimate"];

    YTAlertView *alertView = [NSClassFromString(@"YTAlertView") confirmationDialogWithAction:^{
        BOOL audiosRemoved = [[NSFileManager defaultManager] removeItemAtURL:audiosFolder error:nil];

        if (audiosRemoved) {
            [self.audioFiles removeAllObjects];
            self.allAudioFiles = @[];
            [self.metadataCache removeAllObjects];
            self.imageView.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
            self.label.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.8];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.tableView reloadData];
            });
        }
    }
    actionTitle:LOC(@"DELETE")];
    alertView.title = @"YTMusicUltimate";
    alertView.subtitle = [NSString stringWithFormat:LOC(@"DELETE_MESSAGE"), LOC(@"ALL_DOWNLOADS")];
    [alertView show];
}

- (void)activityControllerWithObjects:(NSArray<id> *)items sender:(UIView *)sender {
    if (items.count == 0) return;

    UIActivityViewController *activityVC = [[UIActivityViewController alloc] initWithActivityItems:items applicationActivities:nil];
    activityVC.excludedActivityTypes = @[UIActivityTypeAssignToContact, UIActivityTypePrint];

    UIPopoverPresentationController *popover = activityVC.popoverPresentationController;
    if (popover && sender) {
        popover.sourceView = sender;
        popover.sourceRect = CGRectMake(CGRectGetWidth(sender.bounds) - 10.0, CGRectGetMidY(sender.bounds), 1.0, 1.0);
        popover.permittedArrowDirections = UIPopoverArrowDirectionRight;
    }

    [self presentViewController:activityVC animated:YES completion:nil];
}

@end
