#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// Background audio downloads.
//
// The legacy path runs MobileFFmpeg inside the app process, so iOS
// suspends the download as soon as no music is playing. Here the file
// transfer belongs to a background NSURLSession instead: the system
// downloads the HLS audio segments, which keeps working with the screen
// locked / app backgrounded and survives the app being killed (the
// session relaunches the app to deliver events; see the
// handleEventsForBackgroundURLSession swizzle in the .m).
//
// Job state is persisted to Documents/YTMusicUltimate/.download-queue.plist
// and segment files to Documents/YTMusicUltimate/.parts/<job>/, so an
// interrupted queue resumes on the next launch. FFmpeg is only used for
// the final local remux of the concatenated segments into .m4a.
// Serializes MobileFFmpeg execution between the background remux and
// the legacy in-process download path (MobileFFmpeg is global).
extern NSLock *YTMUFFmpegLock(void);

// FFmpeg -metadata arguments for title/artist/album (empty string when
// nothing is known). Values are shell-escaped for the single-quoted
// MobileFFmpeg command line.
extern NSString *YTMUFFmpegMetadataArguments(NSString *title, NSString *artist, NSString *album);
extern NSString *YTMUFFmpegMetadataArgumentsEx(NSString *title, NSString *artist, NSString *album,
                                               NSInteger year, NSInteger trackNumber);

// Posted (main queue) whenever the download queue changes: enqueue,
// progress, pause/resume, failure, completion. The queue screen and
// the downloads library refresh from -queueSnapshot.
extern NSString *const YTMUDownloadQueueChangedNotification;

// Posted (main queue) when a job reaches a terminal state or a failed
// job is retried. userInfo: jobID, batchID, batchTitle, and for
// finished also result (done/failed/cancelled). Playlist batches use
// these for their final summary.
extern NSString *const YTMUDownloadJobFinishedNotification;
extern NSString *const YTMUDownloadJobRetriedNotification;

@interface YTMUBackgroundDownloadManager : NSObject

+ (instancetype)sharedManager;

// Enqueues (or finds already queued) a job for the HLS audio rendition
// playlist URL chosen by Downloading.x. fallback runs on the main queue
// if the playlist cannot be used for background download (unparseable,
// encrypted, empty) so the caller can use the legacy in-process path.
- (void)enqueueJobWithID:(NSString *)jobID
               mediaName:(NSString *)mediaName
                duration:(NSInteger)duration
             playlistURL:(NSString *)playlistURL
                   title:(NSString *)title
                  artist:(NSString *)artist
                   album:(NSString *)album
                    year:(NSInteger)year
             trackNumber:(NSInteger)trackNumber
                   owner:(id)owner
                fallback:(void (^)(void))fallback;

// Deferred job for playlist/album downloads: no stream URL yet. The
// URL is resolved from the videoID when the job reaches the front of
// the queue (and re-resolved on retry / expiry), so a long playlist
// never sits on expiring signed URLs. batch* fields drive the banner
// "Playlist (3/20)" progress and the final batch summary; pass a nil
// batchID for a standalone deferred job.
- (void)enqueueDeferredJobWithID:(NSString *)jobID
                       mediaName:(NSString *)mediaName
                        duration:(NSInteger)duration
                         videoID:(NSString *)videoID
                      artworkURL:(NSString *)artworkURL
                           title:(NSString *)title
                          artist:(NSString *)artist
                           album:(NSString *)album
                            year:(NSInteger)year
                     trackNumber:(NSInteger)trackNumber
                         batchID:(NSString *)batchID
                      batchTitle:(NSString *)batchTitle
                      batchIndex:(NSUInteger)batchIndex
                      batchTotal:(NSUInteger)batchTotal;

- (void)cancelJobWithID:(NSString *)jobID;

// Queue screen support. Snapshot entries: id, mediaName, title, artist,
// status (pending/preparing/downloading/muxing/ready/failed), progress
// (0..1), errorReason (network/expired/space/mux, failed only).
- (NSArray<NSDictionary *> *)queueSnapshot;
- (BOOL)isQueuePaused;
- (void)setQueuePaused:(BOOL)paused;
- (void)retryJobWithID:(NSString *)jobID;

// Reattach to the background session, recreate missing segment tasks and
// remux anything that finished downloading while we were gone. Safe to
// call repeatedly; called on launch and on every foregrounding.
- (void)resumePendingJobs;

@end
