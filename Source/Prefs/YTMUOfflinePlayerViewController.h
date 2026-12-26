#import <UIKit/UIKit.h>

// Player for downloaded tracks: queue from the list/album the user
// opened, prev/next, autoplay-next, shuffle/repeat, seek, artwork and
// Now Playing / lock-screen remote commands. Metadata comes from the
// downloads list (embedded > sidecar > filename > placeholder) via
// infoProvider: @{title, artist, artwork (UIImage), duration}.
@interface YTMUOfflinePlayerViewController : UIViewController
@property (nonatomic, copy) NSArray<NSString *> *queueFiles;
@property (nonatomic) NSInteger startIndex;
@property (nonatomic, copy) NSDictionary * (^infoProvider)(NSString *fileName);
@property (nonatomic, copy) NSURL * (^fileURLProvider)(NSString *fileName);
// The currently alive offline player (full screen or minimized to the
// mini player), if any. Minimizing keeps playback running; only an
// explicit stop on the mini player releases it.
+ (instancetype)activePlayer;
- (void)minimize;
- (void)stopAndDismiss;
@end
