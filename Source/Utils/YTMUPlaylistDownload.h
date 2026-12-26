#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

// Playlist / album download without Premium.
//
// The native playlist download is gated by Premium (upsell), and the
// tweak's single-track path needs a playing track's playerResponse.
// Here the track list comes from an unauthenticated InnerTube browse
// request for the playlist/album browseId (with continuation paging
// for long playlists), and each track is queued as a deferred job:
// its stream URL is resolved through an InnerTube player request only
// when its turn in the download queue comes, so signed URLs do not
// expire while a long playlist waits. Tracks then run through the
// existing background queue (pause/cancel/retry, banner, library).
//
// Track dictionaries: videoID, title, artist, album, duration
// (seconds), artworkURL, trackNumber (albums only, 0 otherwise).
@interface YTMUPlaylistDownloader : NSObject

+ (instancetype)sharedDownloader;

// VL… is a playlist page, MPREb… an album page.
+ (BOOL)isPlaylistBrowseID:(NSString *)browseID isAlbum:(BOOL *)isAlbum;

// Fetches the full track list (all continuation pages). Completion on
// the main queue; tracks may be empty with an error for private /
// region-locked / login-only playlists, which unauthenticated
// InnerTube cannot see.
- (void)fetchTracksForBrowseID:(NSString *)browseID
                    completion:(void (^)(NSArray<NSDictionary *> *tracks,
                                         NSString *playlistTitle,
                                         NSError *error))completion;

// Dedup against the library and the queue, free-space check,
// confirmation when there are many tracks, then enqueue the rest as
// one batch. Presents alerts from the given view controller.
- (void)downloadTracks:(NSArray<NSDictionary *> *)tracks
         playlistTitle:(NSString *)playlistTitle
               isAlbum:(BOOL)isAlbum
    fromViewController:(UIViewController *)viewController;

// Resolves a fresh best-quality audio stream URL for one videoID:
// HLS audio rendition from the iOS client when available, otherwise
// the best direct adaptive audio format. Completion on the main
// queue; metadata (title/artist/duration/artworkURL) is best-effort.
+ (void)resolveAudioURLForVideoID:(NSString *)videoID
                       completion:(void (^)(NSString *url,
                                            NSDictionary *metadata,
                                            NSError *error))completion;

@end
