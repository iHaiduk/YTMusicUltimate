#import <UIKit/UIKit.h>
#import "YTPlayerResponse.h"

@interface YTPlayerViewController : UIViewController
@property (nonatomic, assign, readonly) YTPlayerResponse *playerResponse; // absent in YT Music 9.23
@property (nonatomic, assign, readonly) YTPlayerResponse *contentPlayerResponse; // present in YT Music 9.23
@property (readonly, nonatomic) NSString *contentVideoID;
@property (nonatomic, assign, readonly) CGFloat currentVideoTotalMediaTime;
@property (nonatomic, strong) NSMutableDictionary *sponsorBlockValues;

- (void)seekToTime:(CGFloat)time;
- (NSString *)currentVideoID;
- (CGFloat)currentVideoMediaTime;
- (void)skipSegment;
// Private selectors used by SleepTimer.x / PlaybackRate.x; declarations
// follow YouMod's Files/Headers/YTPlayerViewController.h (GPLv3). Callers
// guard with respondsToSelector/@try. activeVideo returns a
// YTSingleVideoController (volume/setVolume), typed id to avoid a header.
- (void)pause;
- (id)activeVideo;
- (void)setPlaybackRate:(float)rate;
@end
