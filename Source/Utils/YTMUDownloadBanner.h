#import <UIKit/UIKit.h>

// Compact download banner pinned above the tab bar instead of a
// center-screen HUD: the user keeps listening while a download runs.
// Swipe down/sideways hides it for the current job (the download keeps
// going); it reappears for the next job and on completion/error.
// Tap opens Downloads (handled by the tap handler owner).
@interface YTMUDownloadBanner : NSObject

+ (instancetype)sharedBanner;

// progress < 0 means indeterminate. queueCount includes the current job.
- (void)showProgressForJobID:(NSString *)jobID
                       title:(NSString *)title
                    progress:(float)progress
                  queueCount:(NSUInteger)queueCount
               cancelHandler:(void (^)(void))cancelHandler;

// A genuinely new download of a track: clears terminal/dismissed
// state for its ID so progress shows immediately, while late ticks
// from the previous run stay suppressed.
- (void)noteDownloadStartedForJobID:(NSString *)jobID;

- (void)showDoneForJobID:(NSString *)jobID title:(NSString *)title;
// Terminal banner with a custom message (playlist batch summary).
- (void)showSummaryForJobID:(NSString *)jobID
                      title:(NSString *)title
                    message:(NSString *)message
                    success:(BOOL)success;
- (void)showErrorForJobID:(NSString *)jobID title:(NSString *)title message:(NSString *)message;
- (void)hide;

@end
