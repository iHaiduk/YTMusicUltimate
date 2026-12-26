#import "YTMUPlaylistDownload.h"
#import "YTMUBackgroundDownload.h"
#import "YTMUDownloadBanner.h"
#import "YTMUPlayerResolver.h"
#import <objc/message.h>
#import "YTMUPrefs.h"
#import "../Headers/Localization.h"
#import <UserNotifications/UserNotifications.h>

// Public InnerTube client keys (the same ones the web/iOS clients ship).
static NSString *const YTMUWebRemixKey = @"AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30";
static NSString *const YTMUBatchesDefaultsKey = @"YTMUPlaylistBatches";

#pragma mark - JSON helpers

static id YTMUGet(id node, NSString *key) {
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    id value = node[key];
    return [value isKindOfClass:[NSNull class]] ? nil : value;
}

static NSString *YTMUGetString(id node, NSString *key) {
    id value = YTMUGet(node, key);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSString *YTMURunsText(id node) {
    if ([node isKindOfClass:[NSString class]]) return node;
    NSString *simple = YTMUGet(node, @"simpleText");
    if ([simple isKindOfClass:[NSString class]]) return simple;
    NSMutableString *text = [NSMutableString string];
    for (id run in YTMUGet(node, @"runs") ?: @[]) {
        NSString *piece = YTMUGet(run, @"text");
        if ([piece isKindOfClass:[NSString class]]) [text appendString:piece];
    }
    return text.length > 0 ? text : nil;
}

// Depth-first collection of every dictionary stored under `key`.
static void YTMUCollect(id node, NSString *key, NSMutableArray *into) {
    if ([node isKindOfClass:[NSDictionary class]]) {
        id value = node[key];
        if ([value isKindOfClass:[NSDictionary class]]) [into addObject:value];
        for (id child in [node allValues]) YTMUCollect(child, key, into);
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id child in node) YTMUCollect(child, key, into);
    }
}

static NSString *YTMUThumbnailURL(id node) {
    NSString *best = nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:node ?: @{}];
    while (stack.count > 0) {
        id current = stack.lastObject;
        [stack removeLastObject];
        if ([current isKindOfClass:[NSDictionary class]]) {
            id thumbs = current[@"thumbnails"];
            if ([thumbs isKindOfClass:[NSArray class]]) {
                for (id thumb in thumbs) {
                    NSString *url = YTMUGet(thumb, @"url");
                    if ([url isKindOfClass:[NSString class]] && url.length > 0) best = url;
                }
            }
            [stack addObjectsFromArray:[current allValues]];
        } else if ([current isKindOfClass:[NSArray class]]) {
            [stack addObjectsFromArray:current];
        }
    }
    if (best.length == 0) return nil;
    // Ask the image CDN for a cover-sized variant instead of a row thumb.
    NSRegularExpression *size = [NSRegularExpression
        regularExpressionWithPattern:@"=w\\d+-h\\d+" options:0 error:nil];
    return [size stringByReplacingMatchesInString:best options:0
                                            range:NSMakeRange(0, best.length)
                                     withTemplate:@"=w544-h544"];
}

static NSInteger YTMUParseDuration(NSString *text) {
    if (text.length == 0) return 0;
    NSInteger total = 0;
    for (NSString *part in [text componentsSeparatedByString:@":"]) {
        total = total * 60 + part.integerValue;
    }
    return total;
}

static NSString *YTMUCleanName(NSString *name) {
    return [[name ?: @"" stringByReplacingOccurrencesOfString:@"/" withString:@""]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static void YTMUPostJSON(NSString *urlString, NSDictionary *body,
                         NSDictionary<NSString *, NSString *> *headers,
                         void (^completion)(NSDictionary *json, NSError *error)) {
    NSMutableURLRequest *request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]
                                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                            timeoutInterval:25];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    for (NSString *field in headers) {
        [request setValue:headers[field] forHTTPHeaderField:field];
    }
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [[[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *json = nil;
        if (data.length > 0) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([parsed isKindOfClass:[NSDictionary class]]) json = parsed;
        }
        NSError *resultError = error;
        if (!resultError && (!json || json[@"error"])) {
            resultError = [NSError errorWithDomain:@"YTMUPlaylistDownload"
                                              code:-1 userInfo:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(json, resultError);
        });
    }] resume];
}

static NSDictionary *YTMUWebRemixContext(void) {
    return @{@"client": @{@"clientName": @"WEB_REMIX",
                          @"clientVersion": @"1.20241218.01.00",
                          @"hl": @"en", @"gl": @"US"}};
}

#pragma mark - Track list parsing

// One musicResponsiveListItemRenderer (playlist/album rows) or
// playlistPanelVideoRenderer (watch-queue rows) -> track dictionary.
static NSDictionary *YTMUTrackFromRenderer(NSDictionary *renderer, BOOL isPanel) {
    NSString *videoID = YTMUGetString(YTMUGet(renderer, @"playlistItemData"), @"videoId");
    if (videoID.length == 0) videoID = YTMUGetString(renderer, @"videoId");
    if (videoID.length == 0) {
        NSMutableArray *endpoints = [NSMutableArray array];
        YTMUCollect(renderer, @"watchEndpoint", endpoints);
        videoID = YTMUGetString(endpoints.firstObject, @"videoId");
    }
    if (videoID.length == 0) return nil;

    NSString *title = nil, *artist = nil, *album = nil;
    NSInteger duration = 0;
    if (isPanel) {
        title = YTMURunsText(YTMUGet(renderer, @"title"));
        NSString *byline = YTMURunsText(YTMUGet(renderer, @"longBylineText"))
            ?: YTMURunsText(YTMUGet(renderer, @"shortBylineText"));
        artist = [byline componentsSeparatedByString:@" • "].firstObject;
        duration = YTMUParseDuration(YTMURunsText(YTMUGet(renderer, @"lengthText")));
    } else {
        NSArray *flex = YTMUGet(renderer, @"flexColumns") ?: @[];
        NSMutableArray<NSString *> *columns = [NSMutableArray array];
        for (id column in flex) {
            id inner = YTMUGet(column, @"musicResponsiveListItemFlexColumnRenderer") ?: column;
            [columns addObject:YTMURunsText(YTMUGet(inner, @"text")) ?: @""];
        }
        title = columns.firstObject;
        if (columns.count > 1 && columns[1].length > 0) {
            // "Artist • Album • 2024" / "Artist • 3:45" / "Artist"
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (NSString *part in [columns[1] componentsSeparatedByString:@" • "]) {
                NSString *trimmed = [part stringByTrimmingCharactersInSet:
                                     [NSCharacterSet whitespaceCharacterSet]];
                if (trimmed.length > 0) [parts addObject:trimmed];
            }
            artist = parts.firstObject;
            for (NSUInteger i = 1; i < parts.count; i++) {
                NSString *part = parts[i];
                BOOL isYear = part.length == 4 && part.integerValue >= 1900 &&
                              part.integerValue <= 2100 &&
                              [[part stringByTrimmingCharactersInSet:
                                [NSCharacterSet decimalDigitCharacterSet]] length] == 0;
                BOOL isDuration = [part containsString:@":"] &&
                                  YTMUParseDuration(part) > 0 &&
                                  [[part stringByTrimmingCharactersInSet:
                                    [NSCharacterSet characterSetWithCharactersInString:@"0123456789:"]]
                                   length] == 0;
                if (!isYear && !isDuration && album.length == 0) album = part;
            }
        }
        if (album.length == 0 && columns.count > 2 && columns[2].length > 0) {
            // Playlist rows: title / artist / album. Album rows put a
            // play count there instead, which is not an album name.
            NSString *candidate = columns[2];
            BOOL isPlays = [candidate containsString:@"plays"] ||
                           [candidate containsString:@"просмотров"] ||
                           [candidate containsString:@"прослушиваний"];
            BOOL isDuration = [candidate containsString:@":"] &&
                [[candidate stringByTrimmingCharactersInSet:
                  [NSCharacterSet characterSetWithCharactersInString:@"0123456789:"]]
                 length] == 0;
            BOOL isYear = candidate.length == 4 &&
                [[candidate stringByTrimmingCharactersInSet:
                  [NSCharacterSet decimalDigitCharacterSet]] length] == 0;
            if (!isPlays && !isDuration && !isYear) album = candidate;
        }
        NSArray *fixed = YTMUGet(renderer, @"fixedColumns") ?: @[];
        for (id column in fixed) {
            id inner = YTMUGet(column, @"musicResponsiveListItemFixedColumnRenderer") ?: column;
            duration = YTMUParseDuration(YTMURunsText(YTMUGet(inner, @"text")));
            if (duration > 0) break;
        }
    }
    title = YTMUCleanName(title);
    artist = YTMUCleanName(artist);
    if (title.length == 0) return nil;
    return @{@"videoID": videoID,
             @"title": title,
             @"artist": artist ?: @"",
             @"album": YTMUCleanName(album) ?: @"",
             @"duration": @(duration),
             @"artworkURL": YTMUThumbnailURL(renderer) ?: @"",
             @"trackNumber": @0};
}

static void YTMUParseBrowsePage(NSDictionary *json,
                                NSMutableArray<NSDictionary *> *tracks,
                                NSMutableSet<NSString *> *seen,
                                NSString **playlistTitle,
                                NSString **headerArtist,
                                NSString **continuation) {
    for (NSString *headerKey in @[@"musicDetailHeaderRenderer",
                                  @"musicImmersiveHeaderRenderer",
                                  @"musicResponsiveHeaderRenderer"]) {
        NSMutableArray *headers = [NSMutableArray array];
        YTMUCollect(json, headerKey, headers);
        NSDictionary *header = headers.firstObject;
        if (!header) continue;
        if (playlistTitle && (*playlistTitle).length == 0) {
            *playlistTitle = YTMURunsText(YTMUGet(header, @"title"));
        }
        if (headerArtist && (*headerArtist).length == 0) {
            // Album headers carry the artist in straplineTextOne or as
            // the first subtitle run ("Album • Artist • 2024").
            *headerArtist = YTMURunsText(YTMUGet(header, @"straplineTextOne"));
            if ((*headerArtist).length == 0) {
                // Only album-style subtitles ("Album • Artist • 2024",
                // "Single • Artist"); a playlist subtitle's second part
                // is a track count, never an artist.
                NSString *subtitle = YTMURunsText(YTMUGet(header, @"subtitle"));
                NSArray<NSString *> *parts =
                    [subtitle componentsSeparatedByString:@" • "] ?: @[];
                if (parts.count > 1 &&
                    [@[@"Album", @"Single", @"EP"] containsObject:parts.firstObject]) {
                    *headerArtist = parts[1];
                }
            }
        }
        break;
    }

    NSMutableArray *rows = [NSMutableArray array];
    YTMUCollect(json, @"musicResponsiveListItemRenderer", rows);
    NSMutableArray *panelRows = [NSMutableArray array];
    YTMUCollect(json, @"playlistPanelVideoRenderer", panelRows);
    // A page normally has one row kind; prefer responsive rows so
    // "related" panel items never pollute an album/playlist list.
    BOOL usePanel = rows.count == 0;
    for (NSDictionary *row in (usePanel ? panelRows : rows)) {
        NSDictionary *track = YTMUTrackFromRenderer(row, usePanel);
        if (!track || [seen containsObject:track[@"videoID"]]) continue;
        [seen addObject:track[@"videoID"]];
        [tracks addObject:track];
    }

    if (continuation) {
        NSMutableArray *items = [NSMutableArray array];
        YTMUCollect(json, @"continuationItemRenderer", items);
        for (NSDictionary *item in items) {
            NSString *token = YTMUGetString(YTMUGet(YTMUGet(item, @"continuationEndpoint"),
                                              @"continuationCommand"), @"token");
            if (token.length > 0) { *continuation = token; break; }
        }
    }
}

#pragma mark - Stream resolution

// Best audio rendition playlist from an HLS master manifest, ranked by
// the BANDWIDTH of variant streams referencing each audio group.
// (Same approach as Downloading.x getURLFromManifest.)
static NSString *YTMUBestAudioRendition(NSString *manifest) {
    NSMutableDictionary<NSString *, NSString *> *urlByGroup = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *bandwidthByGroup = [NSMutableDictionary dictionary];
    for (NSString *line in [manifest componentsSeparatedByString:@"\n"]) {
        if ([line containsString:@"TYPE=AUDIO"] && [line containsString:@"GROUP-ID=\""]) {
            NSString *groupID = [[[[line componentsSeparatedByString:@"GROUP-ID=\""] lastObject]
                                  componentsSeparatedByString:@"\""] firstObject];
            NSRange start = [line rangeOfString:@"https://"];
            NSRange end = [line rangeOfString:@"index.m3u8"];
            if (groupID.length > 0 && start.location != NSNotFound &&
                end.location != NSNotFound && end.location > start.location) {
                if (!urlByGroup[groupID]) {
                    urlByGroup[groupID] = [line substringWithRange:
                        NSMakeRange(start.location, NSMaxRange(end) - start.location)];
                }
            }
        } else if ([line hasPrefix:@"#EXT-X-STREAM-INF:"] &&
                   [line containsString:@"AUDIO=\""] && [line containsString:@"BANDWIDTH="]) {
            NSString *groupID = [[[[line componentsSeparatedByString:@"AUDIO=\""] lastObject]
                                  componentsSeparatedByString:@"\""] firstObject];
            NSString *attrs = [line stringByReplacingOccurrencesOfString:@"AVERAGE-BANDWIDTH="
                                                              withString:@""];
            long long bandwidth = [[[[attrs componentsSeparatedByString:@"BANDWIDTH="] lastObject]
                                    componentsSeparatedByString:@","] firstObject].longLongValue;
            if (groupID.length > 0 && bandwidth > bandwidthByGroup[groupID].longLongValue) {
                bandwidthByGroup[groupID] = @(bandwidth);
            }
        }
    }
    NSString *best = nil;
    long long bestBandwidth = -1;
    for (NSString *groupID in urlByGroup) {
        long long bandwidth = bandwidthByGroup[groupID].longLongValue;
        // Known pair preference when bandwidth data is missing.
        if (bandwidth == 0) bandwidth = [groupID isEqualToString:@"234"] ? 2 : 1;
        if (bandwidth > bestBandwidth) {
            bestBandwidth = bandwidth;
            best = urlByGroup[groupID];
        }
    }
    return best;
}

@interface YTMUPlaylistDownloader ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *batches;
@end

@implementation YTMUPlaylistDownloader

+ (void)load {
    // Observe batch job outcomes even after a background relaunch, so
    // the final summary is not lost with the process.
    dispatch_async(dispatch_get_main_queue(), ^{ (void)[self sharedDownloader]; });
}

+ (instancetype)sharedDownloader {
    static YTMUPlaylistDownloader *downloader;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ downloader = [[self alloc] init]; });
    return downloader;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _batches = [NSMutableDictionary dictionary];
        NSDictionary *saved = [[NSUserDefaults standardUserDefaults]
                               dictionaryForKey:YTMUBatchesDefaultsKey];
        for (NSString *batchID in saved) {
            if ([saved[batchID] isKindOfClass:[NSDictionary class]]) {
                _batches[batchID] = [saved[batchID] mutableCopy];
            }
        }
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        [center addObserver:self selector:@selector(jobFinished:)
                       name:YTMUDownloadJobFinishedNotification object:nil];
        [center addObserver:self selector:@selector(jobRetried:)
                       name:YTMUDownloadJobRetriedNotification object:nil];
    }
    return self;
}

+ (BOOL)isPlaylistBrowseID:(NSString *)browseID isAlbum:(BOOL *)isAlbum {
    if (isAlbum) *isAlbum = NO;
    if (browseID.length == 0) return NO;
    if ([browseID hasPrefix:@"MPREb"]) {
        if (isAlbum) *isAlbum = YES;
        return YES;
    }
    // VL + playlistId (PL…, OLAK5uy… albums, RD… mixes, LM liked).
    return [browseID hasPrefix:@"VL"] && browseID.length > 4;
}

#pragma mark - Fetch track list

- (void)fetchTracksForBrowseID:(NSString *)browseID
                    completion:(void (^)(NSArray<NSDictionary *> *,
                                         NSString *, NSError *))completion {
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableSet<NSString *> *seenTokens = [NSMutableSet set];
    __block NSString *playlistTitle = nil;
    __block NSString *headerArtist = nil;
    BOOL isAlbum = NO;
    [YTMUPlaylistDownloader isPlaylistBrowseID:browseID isAlbum:&isAlbum];

    __block void (^fetchPage)(NSString *);
    fetchPage = ^(NSString *continuation) {
        NSMutableDictionary *body = [NSMutableDictionary dictionary];
        body[@"context"] = YTMUWebRemixContext();
        if (continuation.length > 0) body[@"continuation"] = continuation;
        else body[@"browseId"] = browseID;
        NSString *url = [NSString stringWithFormat:
            @"https://music.youtube.com/youtubei/v1/browse?key=%@&prettyPrint=false",
            YTMUWebRemixKey];
        YTMUPostJSON(url, body, @{
            @"X-YouTube-Client-Name": @"67",
            @"X-YouTube-Client-Version": @"1.20241218.01.00",
            @"Origin": @"https://music.youtube.com",
            @"Referer": @"https://music.youtube.com/",
        }, ^(NSDictionary *json, NSError *error) {
            if (!json || error) {
                if (tracks.count > 0) {
                    // A later page failed: deliver what we have rather
                    // than losing the whole playlist.
                    completion([self finishTracks:tracks title:playlistTitle
                                     headerArtist:headerArtist isAlbum:isAlbum],
                               playlistTitle, nil);
                } else {
                    completion(@[], playlistTitle, error);
                }
                fetchPage = nil;
                return;
            }
            NSString *next = nil;
            YTMUParseBrowsePage(json, tracks, seen,
                                &playlistTitle, &headerArtist, &next);
            // An overlap page with no new tracks must not cut the
            // playlist short: keep paging while the token is new.
            if (next.length > 0 && ![seenTokens containsObject:next] &&
                seenTokens.count < 100 && tracks.count < 5000) {
                [seenTokens addObject:next];
                fetchPage(next);
                return;
            }
            completion([self finishTracks:tracks title:playlistTitle
                             headerArtist:headerArtist isAlbum:isAlbum],
                       playlistTitle, nil);
            fetchPage = nil;
        });
    };
    fetchPage(nil);
}

// Fill album/artist gaps from the page header and number album tracks.
- (NSArray<NSDictionary *> *)finishTracks:(NSArray<NSDictionary *> *)tracks
                                    title:(NSString *)title
                             headerArtist:(NSString *)headerArtist
                                  isAlbum:(BOOL)isAlbum {
    NSMutableArray<NSDictionary *> *finished = [NSMutableArray array];
    NSUInteger index = 0;
    for (NSDictionary *track in tracks) {
        NSMutableDictionary *copy = [track mutableCopy];
        if (isAlbum) {
            if ([copy[@"album"] length] == 0 && title.length > 0) {
                copy[@"album"] = YTMUCleanName(title);
            }
            copy[@"trackNumber"] = @(++index);
        }
        if ([copy[@"artist"] length] == 0 && headerArtist.length > 0) {
            copy[@"artist"] = YTMUCleanName(headerArtist);
        }
        if ([copy[@"artist"] length] == 0) copy[@"artist"] = LOC(@"UNKNOWN_ARTIST");
        [finished addObject:copy];
    }
    return finished;
}

#pragma mark - Resolve one track's stream

static id YTMUProbeValue(id object, NSArray<NSString *> *keys) {
    if (object == nil) return nil;
    for (NSString *key in keys) {
        SEL selector = NSSelectorFromString(key);
        if ([object respondsToSelector:selector]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
            if (value != nil) return value;
        }
        @try {
            id value = [object valueForKey:key];
            if (value != nil) return value;
        } @catch (__unused NSException *exception) {}
    }
    return nil;
}

static NSString *YTMUProbeString(id object, NSArray<NSString *> *keys) {
    id value = YTMUProbeValue(object, keys);
    return [value isKindOfClass:[NSString class]] && [value length] > 0
        ? value : nil;
}

// HLS master manifest -> best audio rendition, via the existing
// rendition ranking. Completion on the main queue.
+ (void)audioRenditionFromManifestURL:(NSString *)manifestURL
                           completion:(void (^)(NSString *))completion {
    NSURL *url = [NSURL URLWithString:manifestURL ?: @""];
    if (!url) { completion(nil); return; }
    [[[NSURLSession sharedSession] dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *e) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
            ? [(NSHTTPURLResponse *)response statusCode] : 0;
        NSString *manifest = (data && status >= 200 && status < 300)
            ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
            : nil;
        NSString *rendition = manifest ? YTMUBestAudioRendition(manifest) : nil;
        NSLog(@"[YTMU] resolve: manifest HTTP %ld rendition=%d",
              (long)status, rendition.length > 0);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(rendition); });
    }] resume];
}

// Primary path: the app's own player service, exactly like
// single-track download from the playing track. Unauthenticated
// InnerTube clients answer LOGIN_REQUIRED / bot-check for most
// tracks now (verified live), so they are only a last resort.
+ (void)resolveAudioURLForVideoID:(NSString *)videoID
                       completion:(void (^)(NSString *, NSDictionary *,
                                            NSError *))completion {
    [YTMUPlayerResolver resolveVideoID:videoID
                            completion:^(id response, NSError *error) {
        if (response != nil) {
            id playerData = YTMUProbeValue(response, @[@"playerData"]) ?: response;
            id streaming = YTMUProbeValue(playerData, @[@"streamingData"])
                ?: YTMUProbeValue(response, @[@"streamingData"]);
            id details = YTMUProbeValue(playerData, @[@"videoDetails"])
                ?: YTMUProbeValue(response, @[@"videoDetails"]);
            NSString *manifestURL = YTMUProbeString(streaming,
                @[@"hlsManifestURL", @"hlsManifestUrl"]);
            NSMutableDictionary *metadata = [NSMutableDictionary dictionary];
            NSString *title = YTMUProbeString(details, @[@"title"]);
            NSString *author = YTMUProbeString(details, @[@"author"]);
            if (title) metadata[@"title"] = YTMUCleanName(title);
            if (author) metadata[@"artist"] = YTMUCleanName(author);
            // lengthSeconds may be a scalar proto field: only read it
            // when the getter actually returns an object.
            NSInteger duration = 0;
            SEL lengthSelector = NSSelectorFromString(@"lengthSeconds");
            if ([details respondsToSelector:lengthSelector]) {
                NSMethodSignature *signature =
                    [details methodSignatureForSelector:lengthSelector];
                if (signature && signature.methodReturnType[0] == '@') {
                    id length = ((id (*)(id, SEL))objc_msgSend)(details, lengthSelector);
                    if ([length respondsToSelector:@selector(integerValue)]) {
                        duration = [length integerValue];
                    }
                }
            }
            metadata[@"duration"] = @(duration);
            if (manifestURL.length > 0) {
                [self audioRenditionFromManifestURL:manifestURL
                                         completion:^(NSString *rendition) {
                    if (rendition.length > 0) {
                        completion(rendition, metadata, nil);
                    } else {
                        [YTMUPlayerResolver invalidateVideoID:videoID];
                        [self resolveViaInnerTubeVideoID:videoID
                                              appError:@"resolve: manifest has no audio rendition"
                                            completion:completion];
                    }
                }];
                return;
            }
            NSLog(@"[YTMU] resolve: app response without HLS manifest video=%@",
                  videoID);
            [self resolveViaInnerTubeVideoID:videoID
                                  appError:@"resolve: app response has no HLS manifest"
                                completion:completion];
            return;
        }
        if ([YTMUPlayerResolver isTemplateMissingError:error]) {
            // No template yet: an unauthenticated attempt only feeds
            // the bot check and fails the whole batch track by track.
            // Surface the wait state; the queue resumes on capture.
            completion(nil, @{}, error);
            return;
        }
        [self resolveViaInnerTubeVideoID:videoID
                              appError:error.localizedDescription
                            completion:completion];
    }];
}

// Last resort: one unauthenticated ANDROID_VR player request (the
// only client that still returns direct audio URLs at all; IOS
// answers 400 precondition, WEB/WEB_REMIX/TVHTML5 answer UNPLAYABLE
// or LOGIN_REQUIRED — verified live). One request, no client
// carousel: repeated unauthenticated attempts only feed the bot
// check. The error carries the server's actual status/reason.
+ (void)resolveViaInnerTubeVideoID:(NSString *)videoID
                        appError:(NSString *)appError
                      completion:(void (^)(NSString *, NSDictionary *,
                                           NSError *))completion {
    NSDictionary *body = @{
        @"context": @{@"client": @{
            @"clientName": @"ANDROID_VR", @"clientVersion": @"1.65.10",
            @"deviceMake": @"Oculus", @"deviceModel": @"Quest 3",
            @"osName": @"Android", @"osVersion": @"12L",
            @"androidSdkVersion": @32, @"hl": @"en", @"gl": @"US"}},
        @"videoId": videoID ?: @"",
        @"playbackContext": @{@"contentPlaybackContext":
                              @{@"html5Preference": @"HTML5_PREF_WANTS"}},
        @"racyCheckOk": @YES, @"contentCheckOk": @YES,
    };
    NSString *url = @"https://www.youtube.com/youtubei/v1/player"
        @"?key=AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w&prettyPrint=false";
    YTMUPostJSON(url, body, @{
        @"X-YouTube-Client-Name": @"28",
        @"X-YouTube-Client-Version": @"1.65.10",
        @"User-Agent": @"com.google.android.apps.youtube.vr.oculus/1.65.10 "
            @"(Linux; U; Android 12L; Quest 3 Build/SQ3A.220605.009.A1) gzip",
    }, ^(NSDictionary *json, NSError *error) {
        NSDictionary *streaming = YTMUGet(json, @"streamingData");
        NSString *status = YTMUGetString(YTMUGet(json, @"playabilityStatus"),
                                         @"status");
        NSString *reason = YTMUGetString(YTMUGet(json, @"playabilityStatus"),
                                         @"reason");
        NSDictionary *details = YTMUGet(json, @"videoDetails");
        NSMutableDictionary *metadata = [NSMutableDictionary dictionary];
        if ([YTMUGet(details, @"title") isKindOfClass:[NSString class]]) {
            metadata[@"title"] = YTMUCleanName(details[@"title"]);
        }
        if ([YTMUGet(details, @"author") isKindOfClass:[NSString class]]) {
            metadata[@"artist"] = YTMUCleanName(details[@"author"]);
        }
        id lengthSeconds = YTMUGet(details, @"lengthSeconds");
        metadata[@"duration"] = @([lengthSeconds respondsToSelector:@selector(integerValue)]
                                  ? [lengthSeconds integerValue] : 0);
        NSString *artwork = YTMUThumbnailURL(YTMUGet(details, @"thumbnail"));
        if (artwork.length > 0) metadata[@"artworkURL"] = artwork;

        NSString *bestURL = nil;
        long long bestScore = -1;
        if (streaming && (status.length == 0 ||
                          [status isEqualToString:@"OK"])) {
            for (NSDictionary *format in
                 YTMUGet(streaming, @"adaptiveFormats") ?: @[]) {
                NSString *mime = YTMUGetString(format, @"mimeType") ?: @"";
                NSString *formatURL = YTMUGetString(format, @"url");
                if (![mime hasPrefix:@"audio/"] || formatURL.length == 0) {
                    continue;
                }
                id bitrate = YTMUGet(format, @"bitrate");
                long long score = [bitrate respondsToSelector:@selector(longLongValue)]
                    ? [bitrate longLongValue] : 0;
                if ([mime containsString:@"mp4"]) score += 1000000;
                if (score > bestScore) {
                    bestScore = score;
                    bestURL = formatURL;
                }
            }
        }
        if (bestURL.length > 0) {
            NSLog(@"[YTMU] resolve: ANDROID_VR direct audio video=%@", videoID);
            completion(bestURL, metadata, nil);
            return;
        }
        NSString *detail = [NSString stringWithFormat:
            @"%@; ANDROID_VR: %@%@",
            appError.length > 0 ? appError : @"resolve: app path unavailable",
            status.length > 0 ? status : @"no response",
            reason.length > 0
                ? [NSString stringWithFormat:@" (%@)", reason] : @""];
        NSLog(@"[YTMU] resolve: failed video=%@ %@", videoID, detail);
        completion(nil, metadata, [NSError
            errorWithDomain:@"YTMUPlaylistDownload" code:-2
                   userInfo:@{NSLocalizedDescriptionKey: detail}]);
    });
}

#pragma mark - Batch download

- (void)saveBatches {
    [[NSUserDefaults standardUserDefaults] setObject:self.batches
                                              forKey:YTMUBatchesDefaultsKey];
}

- (void)downloadTracks:(NSArray<NSDictionary *> *)tracks
         playlistTitle:(NSString *)playlistTitle
               isAlbum:(BOOL)isAlbum
    fromViewController:(UIViewController *)viewController {
    if (tracks.count == 0) return;
    NSURL *documentsURL = [[[NSFileManager defaultManager]
        URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask] lastObject];
    NSMutableSet<NSString *> *queuedIDs = [NSMutableSet set];
    NSMutableSet<NSString *> *queuedNames = [NSMutableSet set];
    for (NSDictionary *job in
         [[YTMUBackgroundDownloadManager sharedManager] queueSnapshot]) {
        // Failed jobs are not "already downloaded": re-downloading the
        // playlist must retry them, not skip them forever.
        if ([job[@"status"] isEqualToString:@"failed"]) continue;
        if ([job[@"id"] length] > 0) [queuedIDs addObject:job[@"id"]];
        if ([job[@"mediaName"] length] > 0) [queuedNames addObject:job[@"mediaName"]];
    }

    NSMutableArray<NSDictionary *> *toDownload = [NSMutableArray array];
    NSMutableSet<NSString *> *batchNames = [NSMutableSet set];
    NSUInteger skipped = 0;
    long long neededBytes = 50LL * 1024 * 1024;
    for (NSDictionary *track in tracks) {
        NSString *mediaName = [NSString stringWithFormat:@"%@ - %@",
                               track[@"artist"], track[@"title"]];
        BOOL exists = NO;
        for (NSString *ext in @[@"m4a", @"mp3"]) {
            NSURL *fileURL = [documentsURL URLByAppendingPathComponent:
                [NSString stringWithFormat:@"YTMusicUltimate/%@.%@", mediaName, ext]];
            if ([[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
                exists = YES;
                break;
            }
        }
        if (exists || [queuedIDs containsObject:track[@"videoID"]] ||
            [queuedNames containsObject:mediaName] ||
            [batchNames containsObject:mediaName]) {
            skipped++;
            continue;
        }
        [batchNames addObject:mediaName];
        NSMutableDictionary *copy = [track mutableCopy];
        copy[@"mediaName"] = mediaName;
        [toDownload addObject:copy];
        NSInteger duration = [track[@"duration"] integerValue];
        neededBytes += (long long)(duration > 0 ? duration : 240) * 40000;
    }

    NSString *title = playlistTitle.length > 0 ? playlistTitle
        : LOC(isAlbum ? @"DOWNLOAD_ALBUM" : @"DOWNLOAD_PLAYLIST");
    if (toDownload.count == 0) {
        [self showAlertFrom:viewController title:title
                    message:LOC(@"PLAYLIST_ALL_DOWNLOADED")];
        return;
    }
    NSNumber *freeBytes = nil;
    [documentsURL getResourceValue:&freeBytes
                            forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                             error:nil];
    if (freeBytes && freeBytes.longLongValue < neededBytes) {
        [self showAlertFrom:viewController title:title message:LOC(@"NO_SPACE")];
        return;
    }

    void (^start)(void) = ^{
        [self enqueueBatch:toDownload title:title skipped:skipped];
    };
    if (tracks.count < 5) {
        start();
        return;
    }
    NSMutableString *message = [NSMutableString stringWithFormat:
        LOC(@"DOWNLOAD_TRACKS_CONFIRM"), (unsigned long)toDownload.count];
    if (skipped > 0) {
        [message appendFormat:@"\n%@", [NSString stringWithFormat:
            LOC(@"DOWNLOAD_TRACKS_SKIPPED"), (unsigned long)skipped]];
    }
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"CANCEL")
        style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:LOC(@"DOWNLOAD")
        style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *action) { start(); }]];
    [viewController presentViewController:alert animated:YES completion:nil];
}

- (void)enqueueBatch:(NSArray<NSDictionary *> *)tracks
               title:(NSString *)title
             skipped:(NSUInteger)skipped {
    NSString *batchID = [NSUUID UUID].UUIDString;
    self.batches[batchID] = [@{
        @"title": title ?: @"",
        @"total": @(tracks.count),
        @"skipped": @(skipped),
        @"done": @0, @"failed": @0, @"cancelled": @0,
        @"finished": @NO,
    } mutableCopy];
    [self saveBatches];

    YTMUBackgroundDownloadManager *manager =
        [YTMUBackgroundDownloadManager sharedManager];
    [[YTMUDownloadBanner sharedBanner] noteDownloadStartedForJobID:batchID];
    NSUInteger index = 0;
    for (NSDictionary *track in tracks) {
        index++;
        [manager enqueueDeferredJobWithID:track[@"videoID"]
                                mediaName:track[@"mediaName"]
                                 duration:[track[@"duration"] integerValue]
                                  videoID:track[@"videoID"]
                               artworkURL:track[@"artworkURL"]
                                    title:track[@"title"]
                                   artist:track[@"artist"]
                                    album:track[@"album"]
                                     year:0
                              trackNumber:[track[@"trackNumber"] integerValue]
                                  batchID:batchID
                               batchTitle:title
                               batchIndex:index
                               batchTotal:tracks.count];
    }
}

- (void)showAlertFrom:(UIViewController *)viewController
                title:(NSString *)title
              message:(NSString *)message {
    if (!viewController) return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
        style:UIAlertActionStyleDefault handler:nil]];
    [viewController presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Batch summary

- (void)jobFinished:(NSNotification *)note {
    NSString *batchID = note.userInfo[@"batchID"];
    NSMutableDictionary *batch = self.batches[batchID];
    if (!batch || [batch[@"finished"] boolValue]) return;
    NSString *result = note.userInfo[@"result"];
    NSString *key = [result isEqualToString:@"done"] ? @"done"
        : [result isEqualToString:@"cancelled"] ? @"cancelled" : @"failed";
    batch[key] = @([batch[key] integerValue] + 1);
    [self checkBatchFinished:batchID];
}

- (void)jobRetried:(NSNotification *)note {
    NSString *batchID = note.userInfo[@"batchID"];
    NSMutableDictionary *batch = self.batches[batchID];
    if (!batch) return;
    // A retried failure counts again only at its next terminal state.
    if ([batch[@"failed"] integerValue] > 0) {
        batch[@"failed"] = @([batch[@"failed"] integerValue] - 1);
    }
    batch[@"finished"] = @NO;
    [self saveBatches];
}

- (void)checkBatchFinished:(NSString *)batchID {
    NSMutableDictionary *batch = self.batches[batchID];
    if (!batch) return;
    NSInteger settled = [batch[@"done"] integerValue] +
                        [batch[@"failed"] integerValue] +
                        [batch[@"cancelled"] integerValue];
    if (settled < [batch[@"total"] integerValue]) {
        [self saveBatches];
        return;
    }
    batch[@"finished"] = @YES;
    [self saveBatches];
    NSString *summary = [NSString stringWithFormat:LOC(@"DOWNLOAD_BATCH_SUMMARY"),
        (unsigned long)[batch[@"done"] integerValue],
        (unsigned long)[batch[@"skipped"] integerValue],
        (unsigned long)[batch[@"failed"] integerValue] +
            (unsigned long)[batch[@"cancelled"] integerValue]];
    BOOL success = [batch[@"failed"] integerValue] == 0 &&
                   [batch[@"done"] integerValue] > 0;
    [[YTMUDownloadBanner sharedBanner] showSummaryForJobID:batchID
                                                      title:batch[@"title"]
                                                    message:summary
                                                    success:success];
    if ([UIApplication sharedApplication].applicationState !=
        UIApplicationStateActive) {
        UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
        content.title = batch[@"title"];
        content.body = summary;
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *request = [UNNotificationRequest
            requestWithIdentifier:[NSString stringWithFormat:@"ytmu-batch-%@", batchID]
                          content:content trigger:nil];
        [[UNUserNotificationCenter currentNotificationCenter]
            addNotificationRequest:request withCompletionHandler:nil];
    }
    // Keep the record briefly for a late retry, then drop it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3600 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([self.batches[batchID][@"finished"] boolValue]) {
            [self.batches removeObjectForKey:batchID];
            [self saveBatches];
        }
    });
}

@end
