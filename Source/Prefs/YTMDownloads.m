#import "YTMDownloads.h"
#import "../Utils/YTMUPrefs.h"
#import "YTMUOfflinePlayerViewController.h"
#import "../Utils/YTMUBackgroundDownload.h"
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, YTMUFolderType) {
    YTMUFolderRoot = 0,
    YTMUFolderArtist = 1,
    YTMUFolderAlbum = 2,
};
typedef NS_ENUM(NSInteger, YTMUSortMode) {
    YTMUSortRecent = 0,
    YTMUSortTitle = 1,
    YTMUSortArtist = 2,
};

@interface YTMUDownloadQueueViewController : UITableViewController
@end

@interface YTMDownloads () <UISearchBarDelegate>
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *metadataCache;
@property (nonatomic, copy) NSString *folderArtist; // folder name, nil = library root
@property (nonatomic) YTMUFolderType folderType;
@property (nonatomic, strong) NSArray<NSString *> *allAudioFiles;
@property (nonatomic, copy) NSString *searchText;
@property (nonatomic, strong) UIView *undoBar;
@property (nonatomic, strong) NSTimer *undoTimer;
@property (nonatomic, copy) NSString *undoFileName;
@property (nonatomic, strong) UILabel *sizeLabel;
@property (nonatomic, strong) NSDictionary *cachedSavedState;
@property (nonatomic, strong) NSLayoutConstraint *tableTopConstraint;
@property (nonatomic, weak) UIView *hostNavigationBar;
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
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:[folder URLByAppendingPathComponent:fileName].path error:nil];
    NSMutableDictionary *info = [@{
        @"title": title ?: @"",
        @"artist": artist ?: @"",
        @"album": @"",
        @"year": @0,
        @"trackNumber": @0,
        @"artwork": artwork ?: [self placeholderArtwork],
        @"duration": @0,
        @"fileDate": attrs.fileModificationDate ?: [NSDate distantPast],
        @"fileSize": @([attrs fileSize]),
        @"embeddedLoaded": @NO,
    } mutableCopy];
    self.metadataCache[fileName] = info;

    NSURL *audioURL = [folder URLByAppendingPathComponent:fileName];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:audioURL options:nil];
    [asset loadValuesAsynchronouslyForKeys:@[@"commonMetadata", @"duration", @"metadata"] completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableDictionary *live = self.metadataCache[fileName];
            if (!live || [live[@"embeddedLoaded"] boolValue]) return;
            live[@"embeddedLoaded"] = @YES;
            NSString *previousArtist = live[@"artist"];
            NSString *previousAlbum = live[@"album"];
            BOOL artistChanged = NO;
            for (AVMetadataItem *item in asset.commonMetadata) {
                if ([item.commonKey isEqualToString:AVMetadataCommonKeyTitle] &&
                    [item.stringValue length] > 0) {
                    live[@"title"] = item.stringValue;
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtist] &&
                           [item.stringValue length] > 0) {
                    live[@"artist"] = item.stringValue;
                    artistChanged = ![previousArtist isEqualToString:item.stringValue];
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyAlbumName] &&
                           [item.stringValue length] > 0) {
                    live[@"album"] = item.stringValue;
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyCreationDate] &&
                           [item.stringValue length] >= 4) {
                    NSInteger year = [[item.stringValue substringToIndex:4] integerValue];
                    if (year >= 1900 && year <= 2100) live[@"year"] = @(year);
                } else if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtwork] &&
                           item.dataValue.length > 0) {
                    UIImage *embedded = [self downscaledArtwork:[UIImage imageWithData:item.dataValue]];
                    if (embedded) live[@"artwork"] = embedded;
                }
            }
            for (AVMetadataItem *item in asset.metadata) {
                NSString *identifier = item.identifier ?: @"";
                if ([identifier containsString:@"trackNumber"] ||
                    [identifier hasSuffix:@"/trkn"]) {
                    NSInteger track = 0;
                    if (item.numberValue) track = item.numberValue.integerValue;
                    else if (item.dataValue.length >= 4) {
                        const unsigned char *bytes = item.dataValue.bytes;
                        track = (bytes[2] << 8) | bytes[3]; // iTunes trkn layout
                    } else if (item.stringValue) track = item.stringValue.integerValue;
                    if (track > 0) live[@"trackNumber"] = @(track);
                }
            }
            NSTimeInterval seconds = CMTimeGetSeconds(asset.duration);
            if (seconds > 0 && isfinite(seconds)) live[@"duration"] = @(seconds);
            if (!self.tableView) return;
            (void)artistChanged; (void)previousAlbum;
            // Regroup/resort with the landed metadata, coalesced so a
            // cold library does not reload once per file.
            [NSObject cancelPreviousPerformRequestsWithTarget:self
                selector:@selector(reloadData) object:nil];
            [self performSelector:@selector(reloadData) withObject:nil afterDelay:0.3];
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


#pragma mark - Lifecycle / header

- (YTMUSortMode)sortMode {
    return MIN(MAX(YTMUInt(@"librarySort"), 0), 2);
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = [UIColor colorWithRed:3/255.0 green:3/255.0 blue:3/255.0 alpha:1.0];
    self.view.backgroundColor = self.tableView.backgroundColor;
    [self.view addSubview:self.tableView];
    // Pin to the safe area, not the full view: the host browse
    // controller's view extends under the app's top bar, so a
    // full-height table put the search/settings header underneath it.
    // The top bar is a custom view that may sit below the safe area;
    // viewDidLayoutSubviews measures it and adds the extra offset.
    self.tableTopConstraint =
        [self.tableView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor];
    [NSLayoutConstraint activateConstraints:@[
        self.tableTopConstraint,
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.tableView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];
    // A delete interrupted by app kill leaves .trash behind; purge it
    // so it neither eats space nor blocks a future delete of the name.
    [[NSFileManager defaultManager] removeItemAtURL:
        [[self downloadsFolderURL] URLByAppendingPathComponent:@".trash"] error:nil];
    [self refreshAudioFiles];
    [self buildHeader];
    [self maybeShowEmptyState];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reloadData)
        name:@"ReloadDataNotification" object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(queueChanged)
        name:YTMUDownloadQueueChangedNotification object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.cachedSavedState = [YTMUOfflinePlayerViewController savedState];
    [self refreshAudioFiles];
    [self buildHeader];
    [self.tableView reloadData];
    // Apply the top-bar offset before the screen is seen, not on the
    // first scroll: force a layout pass while parent/window are known.
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (BOOL)isViewVisibleInHierarchy:(UIView *)view {
    for (UIView *current = view; current; current = current.superview) {
        if (current.hidden || current.alpha < 0.01) return NO;
    }
    return view.window != nil;
}

- (UIView *)findHostNavigationBarInView:(UIView *)view depth:(NSInteger)depth {
    if (!view || depth > 16) return nil;
    Class navClass = NSClassFromString(@"YTMNavigationBarView");
    if (navClass && [view isKindOfClass:navClass] &&
        view.bounds.size.height > 0 && [self isViewVisibleInHierarchy:view]) {
        return view;
    }
    for (UIView *subview in view.subviews) {
        UIView *found = [self findHostNavigationBarInView:subview depth:depth + 1];
        if (found) return found;
    }
    return nil;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // The app's top bar is a custom YTMNavigationBarView; it is not
    // guaranteed to be inside the safe area. Measure where it actually
    // ends and start the table below it so the search/settings header
    // is never covered, whatever the host layout does.
    if (![self isViewVisibleInHierarchy:self.hostNavigationBar]) {
        // Prefer the host browse controller's own subtree; a window-wide
        // search can cache another tab's top bar with a different frame.
        self.hostNavigationBar =
            [self findHostNavigationBarInView:self.parentViewController.view depth:0] ?:
            [self findHostNavigationBarInView:self.view.window depth:0];
    }
    CGFloat extraTop = 0;
    // Only the tab-embedded root sits under the host top bar; pushed
    // folders and modal presentations have their own navigation bar.
    // Embedded means our parent is the host browse controller, not a
    // navigation controller. Do not test the navigation stack depth:
    // the browse controller itself sits in a stack deeper than one, so
    // a count check never applied the offset and the search row stayed
    // under the top bar until the user pulled the content down.
    BOOL embeddedInTab = self.folderType == YTMUFolderRoot &&
        self.parentViewController != nil &&
        self.parentViewController != (UIViewController *)self.navigationController;
    if (self.hostNavigationBar && embeddedInTab) {
        CGRect navFrame = [self.view convertRect:self.hostNavigationBar.bounds
                                        fromView:self.hostNavigationBar];
        extraTop = MAX(0, CGRectGetMaxY(navFrame) - self.view.safeAreaInsets.top);
    }
    if (fabs(self.tableTopConstraint.constant - extraTop) > 0.5) {
        self.tableTopConstraint.constant = extraTop;
    }
    // Header is built once with the width at build time; keep it matched
    // to the table on rotation / split-screen so search and buttons
    // never clip off the side.
    UIView *header = self.tableView.tableHeaderView;
    CGFloat width = self.tableView.bounds.size.width;
    if (header && width > 0 && fabs(header.frame.size.width - width) > 0.5) {
        CGRect frame = header.frame;
        frame.size.width = width;
        header.frame = frame;
        self.tableView.tableHeaderView = header;
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self.undoTimer invalidate];
}

- (UIButton *)headerButton:(NSString *)title icon:(NSString *)icon action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setImage:[UIImage systemImageNamed:icon] forState:UIControlStateNormal];
    button.tintColor = [UIColor whiteColor];
    button.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.3];
    button.layer.cornerRadius = 16;
    button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    button.imageEdgeInsets = UIEdgeInsetsMake(0, -4, 0, 4);
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    return button;
}

- (void)buildHeader {
    if (self.tableView.tableHeaderView) {
        [self updateSizeLabel];
        return;
    }
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 118)];
    UISearchBar *search = [[UISearchBar alloc] init];
    search.placeholder = LOC(@"SEARCH_DOWNLOADS");
    search.text = self.searchText;
    search.delegate = self;
    search.searchBarStyle = UISearchBarStyleMinimal;
    search.tintColor = [UIColor whiteColor];
    search.barTintColor = [UIColor clearColor];
    search.backgroundImage = [[UIImage alloc] init];
    // Minimal style on the app's black background rendered black-on-black:
    // the row occupied its height but was invisible. Style the field
    // explicitly so search is seen, not just present.
    UITextField *searchField = search.searchTextField;
    searchField.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.14];
    searchField.textColor = [UIColor whiteColor];
    searchField.tintColor = [UIColor whiteColor];
    searchField.layer.cornerRadius = 10;
    searchField.clipsToBounds = YES;
    searchField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:LOC(@"SEARCH_DOWNLOADS")
            attributes:@{NSForegroundColorAttributeName:
                             [[UIColor whiteColor] colorWithAlphaComponent:0.6]}];
    UIImageView *searchIcon = (UIImageView *)searchField.leftView;
    searchIcon.tintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.7];
    search.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:search];

    // Sorting lived only inside the "…" menu; a visible button next to
    // search is what the user expects to see in the header.
    UIButton *sort = [self headerButton:@"" icon:@"arrow.up.arrow.down"
                                 action:@selector(sortTapped:)];
    sort.accessibilityLabel = LOC(@"SORT_BY");
    [header addSubview:sort];

    UIButton *playAll = [self headerButton:LOC(@"PLAY_ALL") icon:@"play.fill" action:@selector(playAllTapped)];
    UIButton *shuffleAll = [self headerButton:LOC(@"SHUFFLE_ALL") icon:@"shuffle" action:@selector(shuffleAllTapped)];
    UIButton *menu = [self headerButton:@"" icon:@"ellipsis" action:@selector(menuTapped:)];
    [header addSubview:playAll];
    [header addSubview:shuffleAll];
    [header addSubview:menu];

    UILabel *sizeLabel = [[UILabel alloc] init];
    self.sizeLabel = sizeLabel;
    sizeLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.55];
    sizeLabel.font = [UIFont systemFontOfSize:12];
    sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:sizeLabel];

    [NSLayoutConstraint activateConstraints:@[
        [search.topAnchor constraintEqualToAnchor:header.topAnchor constant:4],
        [search.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:8],
        [search.trailingAnchor constraintEqualToAnchor:sort.leadingAnchor constant:-8],
        [search.heightAnchor constraintEqualToConstant:44],
        [sort.centerYAnchor constraintEqualToAnchor:search.centerYAnchor],
        [sort.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [sort.widthAnchor constraintEqualToConstant:44],
        [sort.heightAnchor constraintEqualToConstant:36],
        [playAll.topAnchor constraintEqualToAnchor:search.bottomAnchor constant:6],
        [playAll.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [playAll.heightAnchor constraintEqualToConstant:32],
        [playAll.widthAnchor constraintGreaterThanOrEqualToConstant:110],
        [shuffleAll.centerYAnchor constraintEqualToAnchor:playAll.centerYAnchor],
        [shuffleAll.leadingAnchor constraintEqualToAnchor:playAll.trailingAnchor constant:10],
        [shuffleAll.heightAnchor constraintEqualToConstant:32],
        [shuffleAll.widthAnchor constraintGreaterThanOrEqualToConstant:110],
        [menu.centerYAnchor constraintEqualToAnchor:playAll.centerYAnchor],
        [menu.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-16],
        [menu.widthAnchor constraintEqualToConstant:44],
        [menu.heightAnchor constraintEqualToConstant:32],
        [sizeLabel.topAnchor constraintEqualToAnchor:playAll.bottomAnchor constant:6],
        [sizeLabel.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
    ]];
    self.tableView.tableHeaderView = header;
    [self updateSizeLabel];
}

- (void)updateSizeLabel {
    // Scoped to what is on screen: whole library at root, folder inside.
    NSArray<NSString *> *scoped = self.folderType == YTMUFolderRoot
        ? self.allAudioFiles : self.audioFiles;
    unsigned long long total = 0;
    NSURL *folder = [self downloadsFolderURL];
    for (NSString *file in scoped) {
        NSDictionary *attrs = [[NSFileManager defaultManager]
            attributesOfItemAtPath:[folder URLByAppendingPathComponent:file].path error:nil];
        total += [attrs fileSize];
    }
    NSString *size = [NSByteCountFormatter stringFromByteCount:(long long)total
                                                    countStyle:NSByteCountFormatterCountStyleFile];
    self.sizeLabel.text = [NSString stringWithFormat:LOC(@"LIBRARY_SIZE"),
                           (unsigned long)scoped.count, size];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.searchText = searchText;
    [self refreshAudioFiles];
    [self.tableView reloadData];
}
- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)sortTapped:(UIButton *)sender {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:LOC(@"SORT_BY") message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    NSArray<NSString *> *sortTitles = @[LOC(@"SORT_RECENT"), LOC(@"SORT_TITLE"), LOC(@"SORT_ARTIST")];
    for (NSInteger mode = 0; mode < 3; mode++) {
        NSString *mark = [self sortMode] == mode ? @"✓ " : @"";
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@%@", mark, sortTitles[mode]]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                YTMUSetObject(@(mode), @"librarySort");
                [weakSelf refreshAudioFiles];
                [weakSelf.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)menuTapped:(UIButton *)sender {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:nil message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    NSArray<NSString *> *sortTitles = @[LOC(@"SORT_RECENT"), LOC(@"SORT_TITLE"), LOC(@"SORT_ARTIST")];
    for (NSInteger mode = 0; mode < 3; mode++) {
        NSString *mark = [self sortMode] == mode ? @"✓ " : @"";
        [sheet addAction:[UIAlertAction
            actionWithTitle:[NSString stringWithFormat:@"%@%@: %@", mark, LOC(@"SORT_BY"), sortTitles[mode]]
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                YTMUSetObject(@(mode), @"librarySort");
                [weakSelf refreshAudioFiles];
                [weakSelf.tableView reloadData];
            }]];
    }
    NSUInteger queueCount = [[YTMUBackgroundDownloadManager sharedManager] queueSnapshot].count;
    [sheet addAction:[UIAlertAction
        actionWithTitle:[NSString stringWithFormat:@"%@ (%lu)", LOC(@"DOWNLOAD_QUEUE"),
                         (unsigned long)queueCount]
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf openQueue];
        }]];
    if (self.folderType == YTMUFolderRoot) {
        [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"SHARE_ALL")
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [weakSelf shareAll:nil];
            }]];
        // Destructive actions live in the menu, not under the user's
        // finger, and only at the root where "all" means the library.
        [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"REMOVE_ALL")
            style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
                [weakSelf removeAll];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = sender;
    sheet.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)openQueue {
    YTMUDownloadQueueViewController *queue = [[YTMUDownloadQueueViewController alloc]
        initWithStyle:UITableViewStyleInsetGrouped];
    queue.title = LOC(@"DOWNLOAD_QUEUE");
    if (self.navigationController) {
        [self.navigationController pushViewController:queue animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:queue];
        queue.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                target:queue action:@selector(closeModal)];
        [self presentViewController:nav animated:YES completion:nil];
    }
}

- (void)queueChanged {
    // A finished download lands in the library without re-entering.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshAudioFiles];
        [self buildHeader];
        [self.tableView reloadData];
        [self maybeShowEmptyState];
    });
}

#pragma mark - Data

- (void)maybeShowEmptyState {
    BOOL empty = self.allAudioFiles.count == 0;
    if (empty && !self.label) {
        self.imageView = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"yt_outline_audio_48pt"
            inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil]];
        self.imageView.contentMode = UIViewContentModeScaleAspectFit;
        self.imageView.translatesAutoresizingMaskIntoConstraints = NO;
        [self.tableView addSubview:self.imageView];
        self.label = [[UILabel alloc] init];
        self.label.numberOfLines = 0;
        self.label.font = [UIFont systemFontOfSize:16];
        self.label.textAlignment = NSTextAlignmentCenter;
        self.label.translatesAutoresizingMaskIntoConstraints = NO;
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
    self.label.text = [NSString stringWithFormat:@"%@\n%@", LOC(@"EMPTY"), LOC(@"EMPTY_HINT")];
    self.imageView.tintColor = empty ? [[UIColor whiteColor] colorWithAlphaComponent:0.8] : [UIColor clearColor];
    self.label.textColor = empty ? [[UIColor whiteColor] colorWithAlphaComponent:0.8] : [UIColor clearColor];
}

- (void)reloadData {
    [self refreshAudioFiles];
    [self buildHeader];
    [self.tableView reloadData];
    [self maybeShowEmptyState];
}

- (NSArray<NSString *> *)sortedFiles:(NSArray<NSString *> *)files {
    YTMUSortMode mode = [self sortMode];
    return [files sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDictionary *infoA = [self metadataForFile:a];
        NSDictionary *infoB = [self metadataForFile:b];
        if (self.folderType == YTMUFolderAlbum) {
            NSInteger trackA = [infoA[@"trackNumber"] integerValue];
            NSInteger trackB = [infoB[@"trackNumber"] integerValue];
            if (trackA > 0 && trackB > 0 && trackA != trackB) return trackA < trackB ? NSOrderedAscending : NSOrderedDescending;
        }
        if (mode == YTMUSortRecent) {
            return [infoB[@"fileDate"] compare:infoA[@"fileDate"]];
        }
        if (mode == YTMUSortArtist) {
            NSComparisonResult byArtist = [infoA[@"artist"] localizedCaseInsensitiveCompare:infoB[@"artist"]];
            if (byArtist != NSOrderedSame) return byArtist;
        }
        return [infoA[@"title"] localizedCaseInsensitiveCompare:infoB[@"title"]];
    }];
}

- (BOOL)fileMatchesSearch:(NSString *)file {
    if (self.searchText.length == 0) return YES;
    NSDictionary *info = [self metadataForFile:file];
    NSString *haystack = [NSString stringWithFormat:@"%@ %@ %@",
                          info[@"title"], info[@"artist"], info[@"album"]];
    return [haystack localizedCaseInsensitiveContainsString:self.searchText];
}

- (void)refreshAudioFiles {
    NSURL *downloadsURL = [self downloadsFolderURL];
    NSArray *allFiles = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:downloadsURL.path error:nil];
    NSPredicate *predicate = [NSPredicate predicateWithFormat:
        @"SELF ENDSWITH[c] '.m4a' OR SELF ENDSWITH[c] '.mp3'"];
    self.allAudioFiles = [allFiles filteredArrayUsingPredicate:predicate] ?: @[];

    NSMutableArray *visible = [NSMutableArray array];
    for (NSString *file in self.allAudioFiles) {
        if (self.folderType != YTMUFolderRoot) {
            NSDictionary *info = [self metadataForFile:file];
            NSString *group = self.folderType == YTMUFolderAlbum ? info[@"album"] : info[@"artist"];
            if (group.length == 0 && self.folderType == YTMUFolderArtist) group = LOC(@"UNKNOWN_ARTIST");
            if (![group isEqualToString:self.folderArtist]) continue;
        }
        if (![self fileMatchesSearch:file]) continue;
        [visible addObject:file];
    }
    self.audioFiles = [[self sortedFiles:visible] mutableCopy];
}

- (NSArray<NSString *> *)folderNamesForType:(YTMUFolderType)type {
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSString *file in self.allAudioFiles) {
        NSDictionary *info = [self metadataForFile:file];
        NSString *name = type == YTMUFolderAlbum ? info[@"album"] : info[@"artist"];
        if (name.length == 0) {
            if (type == YTMUFolderAlbum) continue; // no album metadata: no fake folder
            name = LOC(@"UNKNOWN_ARTIST");
        }
        if (self.searchText.length > 0 &&
            ![name localizedCaseInsensitiveContainsString:self.searchText]) continue;
        if (![seen containsObject:name]) {
            [seen addObject:name];
            [names addObject:name];
        }
    }
    return [names sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

- (NSArray<NSString *> *)filesForFolder:(NSString *)name type:(YTMUFolderType)type {
    NSMutableArray *files = [NSMutableArray array];
    for (NSString *file in self.allAudioFiles) {
        NSDictionary *info = [self metadataForFile:file];
        NSString *group = type == YTMUFolderAlbum ? info[@"album"] : info[@"artist"];
        if (group.length == 0 && type == YTMUFolderArtist) group = LOC(@"UNKNOWN_ARTIST");
        if ([group isEqualToString:name]) [files addObject:file];
    }
    return files;
}

// Root sections, in order, skipping empty ones. Searching shows only tracks.
- (NSArray<NSNumber *> *)sectionKinds {
    if (self.folderType != YTMUFolderRoot) return @[@3];
    if (self.searchText.length > 0) return @[@3];
    NSMutableArray *kinds = [NSMutableArray array];
    if (self.cachedSavedState) [kinds addObject:@0]; // continue
    if ([self folderNamesForType:YTMUFolderAlbum].count > 0) [kinds addObject:@1];
    if ([self folderNamesForType:YTMUFolderArtist].count > 0) [kinds addObject:@2];
    [kinds addObject:@3];
    return kinds;
}
- (NSInteger)kindForSection:(NSInteger)section {
    NSArray<NSNumber *> *kinds = [self sectionKinds];
    return section < (NSInteger)kinds.count ? kinds[section].integerValue : 3;
}

#pragma mark - Table

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ([self kindForSection:section]) {
        case 0: return LOC(@"CONTINUE_LISTENING");
        case 1: return LOC(@"ALBUMS");
        case 2: return LOC(@"ARTISTS");
        default: return self.folderType != YTMUFolderRoot ? self.folderArtist : LOC(@"ALL_SONGS");
    }
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self sectionKinds].count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ([self kindForSection:section]) {
        case 0: return 1;
        case 1: return [self folderNamesForType:YTMUFolderAlbum].count;
        case 2: return [self folderNamesForType:YTMUFolderArtist].count;
        default: return self.audioFiles.count;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cell"];
    cell.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.25];
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    NSInteger kind = [self kindForSection:indexPath.section];

    if (kind == 0) {
        NSDictionary *state = self.cachedSavedState;
        cell.textLabel.text = [state[@"title"] length] > 0 ? state[@"title"] : LOC(@"CONTINUE_LISTENING");
        cell.detailTextLabel.text = state[@"artist"];
        cell.imageView.image = [UIImage systemImageNamed:@"play.circle.fill"];
        cell.imageView.tintColor = [UIColor systemRedColor];
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    if (kind == 1 || kind == 2) {
        YTMUFolderType type = kind == 1 ? YTMUFolderAlbum : YTMUFolderArtist;
        NSString *name = [self folderNamesForType:type][indexPath.row];
        NSArray<NSString *> *files = [self filesForFolder:name type:type];
        NSDictionary *info = files.count ? [self metadataForFile:files.firstObject] : nil;
        cell.textLabel.text = name;
        NSMutableArray *detail = [NSMutableArray arrayWithObject:
            [NSString stringWithFormat:LOC(@"TRACK_COUNT"), (unsigned long)files.count]];
        if (kind == 1 && [info[@"artist"] length] > 0) [detail insertObject:info[@"artist"] atIndex:0];
        if (kind == 1 && [info[@"year"] integerValue] > 0)
            [detail addObject:[NSString stringWithFormat:@"%ld", (long)[info[@"year"] integerValue]]];
        cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
        cell.imageView.image = [self roundedThumbnail:info[@"artwork"] ?: [self placeholderArtwork]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    NSDictionary *info = [self metadataForFile:self.audioFiles[indexPath.row]];
    cell.textLabel.text = info[@"title"];
    cell.textLabel.numberOfLines = 1;
    cell.textLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    NSMutableArray *detail = [NSMutableArray array];
    if ([info[@"artist"] length] > 0) [detail addObject:info[@"artist"]];
    if ([info[@"album"] length] > 0) [detail addObject:info[@"album"]];
    NSString *duration = [self durationText:[info[@"duration"] doubleValue]];
    if (duration) [detail addObject:duration];
    cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
    cell.imageView.image = [self roundedThumbnail:info[@"artwork"]];
    cell.accessoryType = UITableViewCellAccessoryNone;
    return cell;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if ([self kindForSection:indexPath.section] != 3) return nil;
    // Capture the file, not the row: metadata landing in the
    // background regroups sections and rows move.
    NSString *fileName = self.audioFiles[indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *share = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weakSelf shareFile:fileName]; done(YES);
        }];
    share.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
    share.backgroundColor = [UIColor systemBlueColor];
    UIContextualAction *rename = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weakSelf renameFile:fileName]; done(YES);
        }];
    rename.image = [UIImage systemImageNamed:@"pencil"];
    rename.backgroundColor = [UIColor systemOrangeColor];
    UIContextualAction *delete = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
        title:@"" handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [weakSelf deleteFile:fileName]; done(YES);
        }];
    delete.image = [UIImage systemImageNamed:@"trash"];
    UISwipeActionsConfiguration *config =
        [UISwipeActionsConfiguration configurationWithActions:@[delete, rename, share]];
    // Full swipe must not silently delete: undo exists, but a deliberate
    // tap on the revealed action is the honest gesture.
    config.performsFirstActionWithFullSwipe = NO;
    return config;
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath point:(CGPoint)point {
    if ([self kindForSection:indexPath.section] != 3) return nil;
    NSString *fileName = self.audioFiles[indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            NSMutableArray *actions = [NSMutableArray array];
            [actions addObject:[UIAction actionWithTitle:LOC(@"PLAY")
                image:[UIImage systemImageNamed:@"play.fill"] identifier:nil
                handler:^(__kindof UIAction *action) {
                    NSUInteger row = [weakSelf.audioFiles indexOfObject:fileName];
                    if (row != NSNotFound) {
                        [weakSelf playFiles:weakSelf.audioFiles startIndex:(NSInteger)row shuffle:NO];
                    }
                }]];
            if ([YTMUOfflinePlayerViewController activePlayer]) {
                [actions addObject:[UIAction actionWithTitle:LOC(@"PLAY_NEXT")
                    image:[UIImage systemImageNamed:@"text.line.first.and.arrowtriangle.forward"]
                    identifier:nil handler:^(__kindof UIAction *action) {
                        [weakSelf playNextFile:fileName];
                    }]];
            }
            [actions addObject:[UIAction actionWithTitle:LOC(@"SHARE")
                image:[UIImage systemImageNamed:@"square.and.arrow.up"] identifier:nil
                handler:^(__kindof UIAction *action) {
                    [weakSelf shareFile:fileName];
                }]];
            [actions addObject:[UIAction actionWithTitle:LOC(@"RENAME")
                image:[UIImage systemImageNamed:@"pencil"] identifier:nil
                handler:^(__kindof UIAction *action) {
                    [weakSelf renameFile:fileName];
                }]];
            UIAction *delete = [UIAction actionWithTitle:LOC(@"DELETE")
                image:[UIImage systemImageNamed:@"trash"] identifier:nil
                handler:^(__kindof UIAction *action) {
                    [weakSelf deleteFile:fileName];
                }];
            delete.attributes = UIMenuElementAttributesDestructive;
            [actions addObject:delete];
            return [UIMenu menuWithTitle:@"" children:actions];
        }];
}

#pragma mark - Playback entry points

- (void)playFiles:(NSArray<NSString *> *)files startIndex:(NSInteger)startIndex shuffle:(BOOL)shuffle {
    if (files.count == 0) return;
    YTMUOfflinePlayerViewController *player = [[YTMUOfflinePlayerViewController alloc] init];
    player.queueFiles = [files copy];
    player.startIndex = startIndex;
    player.restoreShuffle = shuffle;
    NSURL *folderURL = [self downloadsFolderURL];
    NSMutableDictionary *infoSnapshot = [NSMutableDictionary dictionary];
    for (NSString *file in files) infoSnapshot[file] = [self metadataForFile:file];
    player.infoProvider = ^NSDictionary *(NSString *fileName) { return infoSnapshot[fileName]; };
    player.fileURLProvider = ^NSURL *(NSString *fileName) {
        return [folderURL URLByAppendingPathComponent:fileName];
    };
    player.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:player animated:YES completion:nil];
}

- (void)playAllTapped { [self playFiles:self.audioFiles startIndex:0 shuffle:NO]; }
- (void)shuffleAllTapped {
    [self playFiles:self.audioFiles
         startIndex:self.audioFiles.count ? arc4random_uniform((uint32_t)self.audioFiles.count) : 0
            shuffle:YES];
}

- (void)playNextFile:(NSString *)file {
    NSURL *folderURL = [self downloadsFolderURL];
    NSDictionary *info = [self metadataForFile:file];
    [[YTMUOfflinePlayerViewController activePlayer] playNextFile:file
        infoProvider:^NSDictionary *(NSString *name) { return [name isEqualToString:file] ? info : nil; }
        fileURLProvider:^NSURL *(NSString *name) { return [folderURL URLByAppendingPathComponent:name]; }];
    [[NSClassFromString(@"YTMToastController") alloc] showMessage:LOC(@"PLAY_NEXT")];
}

- (void)resumeSavedState {
    NSDictionary *state = [YTMUOfflinePlayerViewController savedState];
    if (!state) return;
    NSURL *folderURL = [self downloadsFolderURL];
    NSMutableArray *existing = [NSMutableArray array];
    for (NSString *file in state[@"queueFiles"]) {
        if ([[NSFileManager defaultManager]
                fileExistsAtPath:[folderURL URLByAppendingPathComponent:file].path]) {
            [existing addObject:file];
        }
    }
    if (existing.count == 0) return;
    // Remap by file name: deleted files must not shift the resume
    // point onto a different track.
    NSArray<NSString *> *savedQueue = state[@"queueFiles"];
    NSInteger savedIndex = MIN(MAX([state[@"index"] integerValue], 0),
                               (NSInteger)savedQueue.count - 1);
    NSString *currentFile = savedQueue[savedIndex];
    NSUInteger found = [existing indexOfObject:currentFile];
    NSInteger index = found == NSNotFound ? 0 : (NSInteger)found;
    YTMUOfflinePlayerViewController *player = [[YTMUOfflinePlayerViewController alloc] init];
    player.queueFiles = existing;
    player.startIndex = index;
    player.restorePosition = [state[@"position"] doubleValue];
    player.restoreShuffle = [state[@"shuffle"] boolValue];
    player.restoreRepeatMode = [state[@"repeatMode"] integerValue];
    player.restoreRate = [state[@"rate"] doubleValue];
    NSMutableArray<NSString *> *orderFiles = [NSMutableArray array];
    for (NSNumber *entry in state[@"order"]) {
        NSInteger idx = entry.integerValue;
        if (idx >= 0 && idx < (NSInteger)savedQueue.count &&
            [existing containsObject:savedQueue[idx]]) {
            [orderFiles addObject:savedQueue[idx]];
        }
    }
    for (NSString *file in existing) {
        if (![orderFiles containsObject:file]) [orderFiles addObject:file];
    }
    player.restoreOrderFiles = orderFiles;
    NSMutableDictionary *infoSnapshot = [NSMutableDictionary dictionary];
    for (NSString *file in existing) infoSnapshot[file] = [self metadataForFile:file];
    player.infoProvider = ^NSDictionary *(NSString *fileName) { return infoSnapshot[fileName]; };
    player.fileURLProvider = ^NSURL *(NSString *fileName) {
        return [folderURL URLByAppendingPathComponent:fileName];
    };
    player.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:player animated:YES completion:nil];
}

- (void)openFolder:(NSString *)name type:(YTMUFolderType)type {
    YTMDownloads *folder = [[YTMDownloads alloc] init];
    folder.folderArtist = name;
    folder.folderType = type;
    folder.title = name;
    folder.metadataCache = self.metadataCache;
    if (self.navigationController) {
        [self.navigationController pushViewController:folder animated:YES];
    } else {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:folder];
        folder.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                target:folder action:@selector(closeModal)];
        [self presentViewController:nav animated:YES completion:nil];
    }
}
- (void)closeModal { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSInteger kind = [self kindForSection:indexPath.section];
    if (kind == 0) { [self resumeSavedState]; return; }
    if (kind == 1 || kind == 2) {
        YTMUFolderType type = kind == 1 ? YTMUFolderAlbum : YTMUFolderArtist;
        [self openFolder:[self folderNamesForType:type][indexPath.row] type:type];
        return;
    }
    [self playFiles:self.audioFiles startIndex:indexPath.row shuffle:NO];
}

#pragma mark - File actions

- (void)shareFile:(NSString *)fileName {
    NSURL *audioURL = [[self downloadsFolderURL] URLByAppendingPathComponent:fileName];
    [self activityControllerWithObjects:@[audioURL] sender:self.tableView.tableHeaderView];
}

- (void)renameFile:(NSString *)fileName {
    NSURL *folderURL = [self downloadsFolderURL];
    NSURL *audioURL = [folderURL URLByAppendingPathComponent:fileName];
    NSURL *coverURL = [folderURL URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.png", [fileName stringByDeletingPathExtension]]];
    UITextView *textView = [[UITextView alloc] init];
    textView.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.15];
    textView.layer.cornerRadius = 3.0;
    textView.layer.borderWidth = 1.0;
    textView.layer.borderColor = [[UIColor grayColor] colorWithAlphaComponent:0.5].CGColor;
    textView.textColor = [UIColor whiteColor];
    textView.text = [fileName stringByDeletingPathExtension];
    textView.editable = YES;
    textView.font = [UIFont systemFontOfSize:14.0];
    __weak typeof(self) weakSelf = self;
    YTAlertView *alertView = [NSClassFromString(@"YTAlertView") confirmationDialogWithAction:^{
        NSString *newName = [textView.text stringByReplacingOccurrencesOfString:@"/" withString:@""];
        if (newName.length == 0) return;
        NSURL *newAudioURL = [folderURL URLByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.%@", newName, audioURL.pathExtension]];
        NSURL *newCoverURL = [folderURL URLByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.png", newName]];
        NSError *error = nil;
        [[NSFileManager defaultManager] moveItemAtURL:audioURL toURL:newAudioURL error:&error];
        if (!error) {
            [[NSFileManager defaultManager] moveItemAtURL:coverURL toURL:newCoverURL error:nil];
        }
        if (!error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf.metadataCache removeObjectForKey:fileName];
                [weakSelf reloadData];
                [[NSClassFromString(@"YTMToastController") alloc] showMessage:LOC(@"DONE")];
            });
        }
    } actionTitle:LOC(@"RENAME")];
    alertView.title = @"YTMusicUltimate";
    UIView *customView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, alertView.frameForDialog.size.width - 50, 75)];
    textView.frame = customView.frame;
    [customView addSubview:textView];
    alertView.customContentView = customView;
    [alertView show];
}

// Delete with undo: the file moves to .trash for a few seconds instead
// of being destroyed by an accidental swipe.
- (NSURL *)trashURL {
    NSURL *url = [[self downloadsFolderURL] URLByAppendingPathComponent:@".trash"];
    [[NSFileManager defaultManager] createDirectoryAtURL:url
        withIntermediateDirectories:YES attributes:nil error:nil];
    return url;
}
- (void)purgeUndo {
    if (self.undoFileName.length > 0) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtURL:[[self trashURL] URLByAppendingPathComponent:self.undoFileName] error:nil];
        [fm removeItemAtURL:[[self trashURL] URLByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.png",
             [self.undoFileName stringByDeletingPathExtension]]] error:nil];
        self.undoFileName = nil;
    }
    [self.undoTimer invalidate];
    self.undoTimer = nil;
    [self.undoBar removeFromSuperview];
    self.undoBar = nil;
}
- (void)deleteFile:(NSString *)fileName {
    [self purgeUndo];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *folderURL = [self downloadsFolderURL];
    [fm removeItemAtURL:[[self trashURL] URLByAppendingPathComponent:fileName] error:nil];
    BOOL moved = [fm moveItemAtURL:[folderURL URLByAppendingPathComponent:fileName]
                             toURL:[[self trashURL] URLByAppendingPathComponent:fileName]
                             error:nil];
    if (!moved) return;
    [fm moveItemAtURL:[folderURL URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.png", [fileName stringByDeletingPathExtension]]]
                toURL:[[self trashURL] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.png", [fileName stringByDeletingPathExtension]]]
                error:nil];
    self.undoFileName = fileName;
    [self.metadataCache removeObjectForKey:fileName];
    [self reloadData];
    [self showUndoBarForFile:fileName];
}
- (void)showUndoBarForFile:(NSString *)fileName {
    UIView *bar = [[UIView alloc] init];
    bar.backgroundColor = [UIColor colorWithWhite:0.16 alpha:0.98];
    bar.layer.cornerRadius = 12;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *label = [[UILabel alloc] init];
    label.text = [NSString stringWithFormat:@"%@: %@", LOC(@"DELETED"),
                  [fileName stringByDeletingPathExtension]];
    label.textColor = [UIColor whiteColor];
    label.font = [UIFont systemFontOfSize:13];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:label];
    UIButton *undo = [UIButton buttonWithType:UIButtonTypeSystem];
    [undo setTitle:LOC(@"UNDO") forState:UIControlStateNormal];
    undo.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    undo.tintColor = [UIColor systemRedColor];
    [undo addTarget:self action:@selector(undoDelete) forControlEvents:UIControlEventTouchUpInside];
    undo.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:undo];
    [self.view addSubview:bar];
    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [bar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [bar.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [bar.heightAnchor constraintEqualToConstant:48],
        [label.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:14],
        [label.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [label.trailingAnchor constraintEqualToAnchor:undo.leadingAnchor constant:-8],
        [undo.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-14],
        [undo.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
    ]];
    self.undoBar = bar;
    self.undoTimer = [NSTimer scheduledTimerWithTimeInterval:6.0 target:self
        selector:@selector(purgeUndo) userInfo:nil repeats:NO];
}
- (void)undoDelete {
    NSString *fileName = self.undoFileName;
    if (fileName.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *folderURL = [self downloadsFolderURL];
    [fm removeItemAtURL:[folderURL URLByAppendingPathComponent:fileName] error:nil];
    [fm moveItemAtURL:[[self trashURL] URLByAppendingPathComponent:fileName]
                toURL:[folderURL URLByAppendingPathComponent:fileName] error:nil];
    [fm moveItemAtURL:[[self trashURL] URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.png", [fileName stringByDeletingPathExtension]]]
                toURL:[folderURL URLByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.png", [fileName stringByDeletingPathExtension]]] error:nil];
    self.undoFileName = nil;
    [self.undoTimer invalidate];
    [self.undoBar removeFromSuperview];
    self.undoBar = nil;
    [self reloadData];
}

- (void)shareAll:(NSIndexPath *)indexPath {
    NSArray<NSURL *> *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtURL:[self downloadsFolderURL]
        includingPropertiesForKeys:@[NSURLNameKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSPredicate *predicate = [NSPredicate predicateWithFormat:
        @"pathExtension.lowercaseString == 'm4a' || pathExtension.lowercaseString == 'mp3'"];
    files = [files filteredArrayUsingPredicate:predicate];
    [self activityControllerWithObjects:files sender:self.tableView.tableHeaderView];
}

- (void)removeAll {
    __weak typeof(self) weakSelf = self;
    YTAlertView *alertView = [NSClassFromString(@"YTAlertView") confirmationDialogWithAction:^{
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *file in weakSelf.allAudioFiles) {
            [fm removeItemAtURL:[[weakSelf downloadsFolderURL] URLByAppendingPathComponent:file] error:nil];
            [fm removeItemAtURL:[[weakSelf downloadsFolderURL] URLByAppendingPathComponent:
                [NSString stringWithFormat:@"%@.png", [file stringByDeletingPathExtension]]] error:nil];
        }
        [YTMUOfflinePlayerViewController clearSavedState];
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.metadataCache removeAllObjects];
            [weakSelf reloadData];
        });
    } actionTitle:LOC(@"DELETE")];
    alertView.title = @"YTMusicUltimate";
    alertView.subtitle = [NSString stringWithFormat:LOC(@"DELETE_MESSAGE"), LOC(@"ALL_DOWNLOADS")];
    [alertView show];
}

- (void)activityControllerWithObjects:(NSArray<id> *)items sender:(UIView *)sender {
    if (items.count == 0) return;
    UIActivityViewController *activityVC = [[UIActivityViewController alloc]
        initWithActivityItems:items applicationActivities:nil];
    activityVC.excludedActivityTypes = @[UIActivityTypeAssignToContact, UIActivityTypePrint];
    UIPopoverPresentationController *popover = activityVC.popoverPresentationController;
    if (popover && sender) {
        popover.sourceView = sender;
        popover.sourceRect = CGRectMake(CGRectGetWidth(sender.bounds) - 10.0,
                                        CGRectGetMidY(sender.bounds), 1.0, 1.0);
        popover.permittedArrowDirections = UIPopoverArrowDirectionRight;
    }
    [self presentViewController:activityVC animated:YES completion:nil];
}

@end

#pragma mark - Download queue screen

@implementation YTMUDownloadQueueViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = [UIColor colorWithRed:3/255.0 green:3/255.0 blue:3/255.0 alpha:1.0];
    self.navigationItem.leftItemsSupplementBackButton = YES;
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refresh)
        name:YTMUDownloadQueueChangedNotification object:nil];
    [self refreshBarButton];
}
- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)closeModal { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)refresh {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self refreshBarButton];
        [self.tableView reloadData];
    });
}
- (void)refreshBarButton {
    BOOL paused = [[YTMUBackgroundDownloadManager sharedManager] isQueuePaused];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:paused ? @"play.fill" : @"pause.fill"]
        style:UIBarButtonItemStylePlain target:self action:@selector(togglePause)];
    self.navigationItem.leftBarButtonItem.accessibilityLabel =
        LOC(paused ? @"RESUME_QUEUE" : @"PAUSE_QUEUE");
}
- (void)togglePause {
    YTMUBackgroundDownloadManager *manager = [YTMUBackgroundDownloadManager sharedManager];
    [manager setQueuePaused:!manager.isQueuePaused];
}
- (NSArray<NSDictionary *> *)jobs {
    return [[YTMUBackgroundDownloadManager sharedManager] queueSnapshot];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return MAX((NSInteger)[self jobs].count, 1);
}
- (NSString *)statusTextForJob:(NSDictionary *)job {
    NSString *status = job[@"status"];
    if ([status isEqualToString:@"failed"]) {
        NSString *reason = job[@"errorReason"];
        NSString *detail = LOC(@"DOWNLOAD_FAILED");
        if ([reason isEqualToString:@"network"]) detail = LOC(@"DOWNLOAD_ERROR_NETWORK");
        else if ([reason isEqualToString:@"expired"]) detail = LOC(@"DOWNLOAD_ERROR_EXPIRED");
        else if ([reason isEqualToString:@"space"]) detail = LOC(@"DOWNLOAD_ERROR_SPACE");
        else if ([reason isEqualToString:@"mux"]) detail = LOC(@"DOWNLOAD_ERROR_MUX");
        NSString *errorDetail = job[@"errorDetail"];
        if (errorDetail.length > 0) {
            return [NSString stringWithFormat:@"%@ · %@\n%@",
                    LOC(@"STATUS_FAILED"), detail, errorDetail];
        }
        return [NSString stringWithFormat:@"%@ · %@", LOC(@"STATUS_FAILED"), detail];
    }
    if ([job[@"errorReason"] isEqualToString:@"template"]) {
        return LOC(@"DOWNLOAD_ERROR_TEMPLATE");
    }
    if ([[YTMUBackgroundDownloadManager sharedManager] isQueuePaused]) return LOC(@"QUEUE_PAUSED");
    if ([status isEqualToString:@"pending"]) return LOC(@"STATUS_WAITING");
    NSInteger percent = (NSInteger)llround([job[@"progress"] doubleValue] * 100);
    return [NSString stringWithFormat:@"%@ · %ld%%", LOC(@"STATUS_DOWNLOADING"), (long)percent];
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"queue"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                              reuseIdentifier:@"queue"];
    cell.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.25];
    cell.textLabel.textColor = [UIColor whiteColor];
    cell.detailTextLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    cell.detailTextLabel.numberOfLines = 0;
    NSArray<NSDictionary *> *jobs = [self jobs];
    if (jobs.count == 0) {
        cell.textLabel.text = LOC(@"QUEUE_EMPTY");
        cell.detailTextLabel.text = nil;
        cell.accessoryView = nil;
        return cell;
    }
    NSDictionary *job = jobs[indexPath.row];
    cell.textLabel.text = [job[@"title"] length] > 0
        ? [NSString stringWithFormat:@"%@ - %@", job[@"artist"], job[@"title"]]
        : job[@"mediaName"];
    cell.detailTextLabel.text = [self statusTextForJob:job];
    if ([job[@"status"] isEqualToString:@"failed"]) {
        UIButton *retry = [UIButton buttonWithType:UIButtonTypeSystem];
        [retry setTitle:LOC(@"RETRY") forState:UIControlStateNormal];
        objc_setAssociatedObject(retry, "ytmuJobID", job[@"id"],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [retry addTarget:self action:@selector(retryTapped:) forControlEvents:UIControlEventTouchUpInside];
        [retry sizeToFit];
        cell.accessoryView = retry;
    } else {
        UIProgressView *progress = [[UIProgressView alloc]
            initWithProgressViewStyle:UIProgressViewStyleDefault];
        progress.progress = [job[@"progress"] floatValue];
        progress.frame = CGRectMake(0, 0, 60, 4);
        cell.accessoryView = progress;
    }
    return cell;
}
- (void)retryTapped:(UIButton *)sender {
    NSString *jobID = objc_getAssociatedObject(sender, "ytmuJobID");
    if (jobID) [[YTMUBackgroundDownloadManager sharedManager] retryJobWithID:jobID];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSArray<NSDictionary *> *jobs = [self jobs];
    if (indexPath.row >= (NSInteger)jobs.count) return nil;
    NSDictionary *job = jobs[indexPath.row];
    __weak typeof(self) weakSelf = self;
    NSMutableArray *actions = [NSMutableArray array];
    UIContextualAction *cancel = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive title:LOC(@"CANCEL")
        handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            [[YTMUBackgroundDownloadManager sharedManager] cancelJobWithID:job[@"id"]];
            [weakSelf refresh];
            done(YES);
        }];
    [actions addObject:cancel];
    if ([job[@"status"] isEqualToString:@"failed"]) {
        UIContextualAction *retry = [UIContextualAction
            contextualActionWithStyle:UIContextualActionStyleNormal title:LOC(@"RETRY")
            handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
                [[YTMUBackgroundDownloadManager sharedManager] retryJobWithID:job[@"id"]];
                done(YES);
            }];
        retry.backgroundColor = [UIColor systemBlueColor];
        [actions addObject:retry];
    }
    return [UISwipeActionsConfiguration configurationWithActions:actions];
}

@end
