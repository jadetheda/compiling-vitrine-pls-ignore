#import "Core/SGLog.h"
#import "Core/SGLRU.h"
#import "Headers/SPTPlayer.h"
#import "Shared/AdBlock/Protobuf.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/PodcastChapters.h"

NSNotificationName const SGPodcastChaptersDidLoadNotification = @"SGPodcastChaptersDidLoadNotification";

static NSString *const kExtendedMetadataURL = @"https://spclient.wg.spotify.com/extended-metadata/v0/extended-metadata";
static const NSUInteger kCachedEpisodes = 100;
static const NSUInteger kRequestTries = 2;
static const NSTimeInterval kRetryAfter = 3;
static const NSTimeInterval kFailedCooldown = 30.0;
static const NSTimeInterval kTimeoutCooldown = 8.0;

// extended_metadata.proto & extension_kind.proto
static const uint64_t kExtensionPodcastSegments = 4;
static const uint64_t kExtensionDisplaySegments = 38;
static const uint32_t kRequestEntity = 2;
static const uint32_t kEntityURI = 1;
static const uint32_t kEntityQuery = 2;
static const uint32_t kQueryKind = 1;

static const uint32_t kReplyArrays = 2;
static const uint32_t kArrayHeader = 1;
static const uint32_t kArrayStatus = 1;
static const uint32_t kArrayKind = 2;
static const uint32_t kArrayData = 3;
static const uint32_t kDataHeader = 1;
static const uint32_t kDataStatus = 1;
static const uint32_t kDataURI = 2;
static const uint32_t kDataAny = 3;
static const uint32_t kAnyType = 1;
static const uint32_t kAnyValue = 2;

static NSString *const kDisplaySegmentsType = @"type.googleapis.com/spotify.displaysegments.v1.DisplaySegmentsExtension";
static NSString *const kPodcastSegmentsType = @"type.googleapis.com/spotify.podcast_segments.PodcastSegments";

@implementation SGPodcastChapter
@end

static NSArray<SGPBField *> *allOf(NSArray<SGPBField *> *fields, uint32_t number, uint8_t wire) {
    NSMutableArray<SGPBField *> *found = [NSMutableArray array];
    for (SGPBField *field in fields) {
        if (field.number == number && field.wire == wire) [found addObject:field];
    }
    return found;
}

static NSArray<SGPBField *> *messageIn(NSArray<SGPBField *> *fields, uint32_t number) {
    SGPBField *field = allOf(fields, number, 2).firstObject;
    return field ? SGPBParse(field.payload) : nil;
}

static NSInteger int32Varint(SGPBField *field, BOOL *present) {
    if (!field) {
        if (present) *present = NO;
        return 0;
    }
    if (present) *present = YES;
    return (NSInteger)(int32_t)field.varint;
}

static NSArray<SGPodcastChapter *> *finalizeChapters(NSMutableArray<SGPodcastChapter *> *chapters, NSInteger episodeDurationMs) {
    if (!chapters.count) return @[];
    [chapters sortUsingComparator:^NSComparisonResult(SGPodcastChapter *a, SGPodcastChapter *b) {
        if (a.startMs < b.startMs) return NSOrderedAscending;
        if (a.startMs > b.startMs) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSMutableArray<SGPodcastChapter *> *valid = [NSMutableArray arrayWithCapacity:chapters.count];
    for (NSUInteger i = 0; i < chapters.count; i++) {
        SGPodcastChapter *ch = chapters[i];
        if (ch.endMs <= ch.startMs) {
            if (i + 1 < chapters.count && chapters[i + 1].startMs > ch.startMs) {
                ch.endMs = chapters[i + 1].startMs;
            } else if (i + 1 == chapters.count) {
                if (episodeDurationMs > ch.startMs) ch.endMs = episodeDurationMs;
                else {
                    ch.endMs = 0; // open-ended final chapter; resolved against state.duration
                    [valid addObject:ch];
                    continue;
                }
            }
        }
        if (ch.endMs > ch.startMs) [valid addObject:ch];
    }
    // A single segment spanning the entire episode is indistinguishable from End of Episode
    // (or is a placeholder wrapper on a chapterless podcast); never show End of Chapter for it.
    if (valid.count == 1) {
        SGPodcastChapter *only = valid.firstObject;
        BOOL startsAtBeginning = only.startMs <= 1000;
        BOOL endsAtEpisodeEnd = only.endMs <= 0 || (episodeDurationMs > 0 && labs(only.endMs - episodeDurationMs) <= 2000);
        if (startsAtBeginning && endsAtEpisodeEnd) return @[];
    }
    return valid;
}

static NSArray<SGPodcastChapter *> *parseDisplaySegments(NSArray<SGPBField *> *fields) {
    if (!fields) return @[];
    NSInteger epDurMs = MAX((NSInteger)0, int32Varint(allOf(fields, 3, 0).firstObject, NULL));
    SGPBField *deco = SGPBFirst(fields, 5);
    BOOL hasChaptersDecoration = deco && (deco.wire != 0 || deco.varint != 0);
    NSArray<SGPBField *> *rawSegments = allOf(fields, 2, 2);
    BOOL hasExplicitChapterType = NO;
    for (SGPBField *segField in rawSegments) {
        NSArray<SGPBField *> *seg = SGPBParse(segField.payload);
        if (seg && allOf(seg, 2, 0).firstObject.varint == 3) {
            hasExplicitChapterType = YES;
            break;
        }
    }

    NSMutableArray<SGPodcastChapter *> *chapters = [NSMutableArray array];
    NSInteger cursorMs = 0;
    for (SGPBField *segField in rawSegments) {
        NSArray<SGPBField *> *seg = SGPBParse(segField.payload);
        if (!seg) continue;
        uint64_t type = allOf(seg, 2, 0).firstObject.varint;
        BOOL hasDur = NO, hasStart = NO, hasStop = NO;
        NSInteger durMs = MAX((NSInteger)0, int32Varint(allOf(seg, 3, 0).firstObject, &hasDur));
        NSInteger rawStart = int32Varint(allOf(seg, 4, 0).firstObject, &hasStart);
        NSInteger rawStop = int32Varint(allOf(seg, 5, 0).firstObject, &hasStop);
        NSInteger startMs = (hasStart && rawStart >= 0) ? rawStart : cursorMs;
        NSInteger endMs = (hasStop && rawStop > startMs) ? rawStop : (hasDur && durMs > 0 ? startMs + durMs : 0);
        cursorMs = (endMs > startMs) ? endMs : (cursorMs + durMs);

        NSString *title = SGPBText(allOf(seg, 6, 2).firstObject) ?: @"";
        NSString *chapterURI = SGPBText(allOf(seg, 10, 2).firstObject) ?: @"";
        BOOL isChapter = (type == 3) || (!hasExplicitChapterType && hasChaptersDecoration && type == 0 && (title.length > 0 || chapterURI.length > 0));
        if (!isChapter) continue;

        SGPodcastChapter *ch = [SGPodcastChapter new];
        ch.title = title;
        ch.startMs = MAX((NSInteger)0, startMs);
        ch.endMs = MAX((NSInteger)0, endMs);
        [chapters addObject:ch];
    }
    return finalizeChapters(chapters, epDurMs);
}

static NSArray<SGPodcastChapter *> *parsePodcastSegments(NSArray<SGPBField *> *fields) {
    if (!fields) return @[];
    NSInteger epDurMs = MAX((NSInteger)0, int32Varint(allOf(fields, 7, 0).firstObject, NULL));
    NSMutableArray<SGPodcastChapter *> *chapters = [NSMutableArray array];
    NSInteger cursorMs = 0;
    for (SGPBField *segField in allOf(fields, 2, 2)) {
        NSArray<SGPBField *> *seg = SGPBParse(segField.payload);
        if (!seg) continue;
        uint64_t type = allOf(seg, 5, 0).firstObject.varint;
        BOOL hasStart = NO, hasStop = NO, hasDur = NO;
        NSInteger rawStart = int32Varint(allOf(seg, 2, 0).firstObject, &hasStart);
        NSInteger rawStop = int32Varint(allOf(seg, 3, 0).firstObject, &hasStop);
        NSInteger durMs = MAX((NSInteger)0, int32Varint(allOf(seg, 4, 0).firstObject, &hasDur));
        NSInteger startMs = (hasStart && rawStart >= 0) ? rawStart : cursorMs;
        NSInteger endMs = (hasStop && rawStop > startMs) ? rawStop : (hasDur && durMs > 0 ? startMs + durMs : 0);
        cursorMs = (endMs > startMs) ? endMs : (cursorMs + durMs);

        if (type != 4) continue; // SegmentType.PODCAST_CHAPTER
        SGPodcastChapter *ch = [SGPodcastChapter new];
        ch.title = SGPBText(allOf(seg, 6, 2).firstObject) ?: @"";
        ch.startMs = MAX((NSInteger)0, startMs);
        ch.endMs = MAX((NSInteger)0, endMs);
        [chapters addObject:ch];
    }
    return finalizeChapters(chapters, epDurMs);
}

NSData *SGPodcastChaptersRequest(NSString *episodeURI) {
    NSData *displayQuery = SGPBSerialize(@[SGPBVarint(kQueryKind, kExtensionDisplaySegments)]);
    NSData *podcastQuery = SGPBSerialize(@[SGPBVarint(kQueryKind, kExtensionPodcastSegments)]);
    NSData *entity = SGPBSerialize(@[
        SGPBString(kEntityURI, episodeURI ?: @""),
        SGPBBytes(kEntityQuery, displayQuery),
        SGPBBytes(kEntityQuery, podcastQuery),
    ]);
    return SGPBSerialize(@[SGPBBytes(kRequestEntity, entity)]);
}

NSArray<SGPodcastChapter *> *SGPodcastChaptersInReply(NSData *reply, NSString *episodeURI, BOOL *answered) {
    if (answered) *answered = NO;
    NSArray<SGPBField *> *root = SGPBParse(reply);
    if (!root) return nil;

    NSArray<SGPodcastChapter *> *displayChapters = nil;
    NSArray<SGPodcastChapter *> *podcastChapters = nil;
    BOOL anyAnswered = NO;

    for (SGPBField *arrayField in allOf(root, kReplyArrays, 2)) {
        NSArray<SGPBField *> *array = SGPBParse(arrayField.payload);
        if (!array) continue;
        NSArray<SGPBField *> *arrayHeader = messageIn(array, kArrayHeader);
        SGPBField *arrayStatusField = allOf(arrayHeader, kArrayStatus, 0).firstObject;
        if (arrayStatusField && arrayStatusField.varint != 0 && arrayStatusField.varint != 200) continue;

        uint64_t arrayKind = allOf(array, kArrayKind, 0).firstObject.varint;
        if (arrayKind != 0 && arrayKind != kExtensionDisplaySegments && arrayKind != kExtensionPodcastSegments) continue;

        for (SGPBField *dataField in allOf(array, kArrayData, 2)) {
            NSArray<SGPBField *> *data = SGPBParse(dataField.payload);
            if (!data) continue;
            NSString *uri = SGPBText(allOf(data, kDataURI, 2).firstObject);
            if (episodeURI.length && uri.length && ![uri isEqualToString:episodeURI]) continue;

            NSArray<SGPBField *> *dataHeader = messageIn(data, kDataHeader);
            uint64_t dataStatus = allOf(dataHeader, kDataStatus, 0).firstObject.varint;
            if (dataStatus == 204 || dataStatus == 404) {
                anyAnswered = YES;
                continue;
            }
            if (dataStatus != 0 && dataStatus != 200) continue;

            NSArray<SGPBField *> *any = messageIn(data, kDataAny);
            if (!any) {
                if (dataStatus == 200) anyAnswered = YES;
                continue;
            }
            NSString *typeURL = SGPBText(allOf(any, kAnyType, 2).firstObject);
            SGPBField *value = allOf(any, kAnyValue, 2).firstObject;
            NSArray<SGPBField *> *inner = value ? SGPBParse(value.payload) : nil;
            if ([typeURL isEqualToString:kDisplaySegmentsType] && inner) {
                anyAnswered = YES;
                displayChapters = parseDisplaySegments(inner);
            } else if ([typeURL isEqualToString:kPodcastSegmentsType] && inner) {
                anyAnswered = YES;
                podcastChapters = parsePodcastSegments(inner);
            }
        }
    }

    if (answered) *answered = anyAnswered;
    if (!anyAnswered) return nil;
    if (displayChapters.count) return displayChapters;
    if (podcastChapters.count) return podcastChapters;
    return @[];
}

static SGLRU<NSString *, NSArray<SGPodcastChapter *> *> *chaptersCache(void) {
    static SGLRU<NSString *, NSArray<SGPodcastChapter *> *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [[SGLRU alloc] initWithLimit:kCachedEpisodes];
        cache.spare = ^BOOL(NSString *key, NSArray<SGPodcastChapter *> *obj) {
            return [key isEqualToString:SGURIString(SGPlayerState().track.URI)];
        };
    });
    return cache;
}

static NSMutableDictionary<NSString *, NSMutableArray<void (^)(NSArray<SGPodcastChapter *> *)> *> *waitingMap(void) {
    static NSMutableDictionary<NSString *, NSMutableArray<void (^)(NSArray<SGPodcastChapter *> *)> *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static NSMutableDictionary<NSString *, NSDate *> *failedUntilMap(void) {
    static NSMutableDictionary<NSString *, NSDate *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static NSMutableDictionary<NSString *, NSDate *> *deferCooldownMap(void) {
    static NSMutableDictionary<NSString *, NSDate *> *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = [NSMutableDictionary dictionary];
    });
    return map;
}

static BOOL isCoolingDown(NSMutableDictionary<NSString *, NSDate *> *map, NSString *episodeURI) {
    NSDate *until = map[episodeURI];
    if (!until) return NO;
    if (until.timeIntervalSinceNow > 0) return YES;
    [map removeObjectForKey:episodeURI];
    return NO;
}

static void finishFetchOnMain(NSString *episodeURI, NSArray<SGPodcastChapter *> *chapters, BOOL cacheResult) {
    if (cacheResult && chapters) {
        chaptersCache()[episodeURI] = chapters;
        [failedUntilMap() removeObjectForKey:episodeURI];
        [deferCooldownMap() removeObjectForKey:episodeURI];
    } else if (!cacheResult) {
        failedUntilMap()[episodeURI] = [NSDate dateWithTimeIntervalSinceNow:kFailedCooldown];
    }
    NSArray<void (^)(NSArray<SGPodcastChapter *> *)> *callbacks = [waitingMap()[episodeURI] copy];
    [waitingMap() removeObjectForKey:episodeURI];
    for (void (^cb)(NSArray<SGPodcastChapter *> *) in callbacks) {
        cb(chapters);
    }
    if (cacheResult) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGPodcastChaptersDidLoadNotification object:episodeURI];
    }
}

static BOOL isOfflineError(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) return NO;
    return error.code == NSURLErrorNotConnectedToInternet
        || error.code == NSURLErrorNetworkConnectionLost
        || error.code == NSURLErrorTimedOut;
}

static void askSpotify(NSString *episodeURI, NSUInteger triesLeft) {
    SGSpclientHeaders(^(NSDictionary<NSString *, NSString *> *headers) {
        NSURL *url = [NSURL URLWithString:kExtendedMetadataURL];
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = @"POST";
        request.timeoutInterval = 10.0;
        [headers enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSString *value, BOOL *stop) {
            [request setValue:value forHTTPHeaderField:name];
        }];
        [request setValue:@"application/x-protobuf" forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"application/x-protobuf" forHTTPHeaderField:@"Accept"];
        [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:request];
        request.HTTPBody = SGPodcastChaptersRequest(episodeURI);

        [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            BOOL answered = NO;
            NSArray<SGPodcastChapter *> *chapters = (status == 200 && !error && data.length)
                ? SGPodcastChaptersInReply(data, episodeURI, &answered)
                : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (answered) {
                    SGLog(@"chapters: %@ has %lu chapters", episodeURI, (unsigned long)chapters.count);
                    finishFetchOnMain(episodeURI, chapters ?: @[], YES);
                    return;
                }
                if (triesLeft > 1 && !isOfflineError(error) && (status == 0 || status >= 500 || status == 401 || status == 429)) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRetryAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        askSpotify(episodeURI, triesLeft - 1);
                    });
                    return;
                }
                SGLog(@"chapters: %@ unavailable (status %ld, %@)", episodeURI, (long)status, error.localizedDescription ?: @"");
                finishFetchOnMain(episodeURI, nil, NO);
            });
        }] resume];
    });
}

NSArray<SGPodcastChapter *> *SGPodcastChaptersForURI(NSString *episodeURI) {
    if (![episodeURI isKindOfClass:NSString.class] || ![episodeURI hasPrefix:@"spotify:episode:"]) return nil;
    return chaptersCache()[episodeURI];
}

BOOL SGPodcastChaptersCanDefer(NSString *episodeURI) {
    if (![episodeURI isKindOfClass:NSString.class] || ![episodeURI hasPrefix:@"spotify:episode:"]) return NO;
    if (chaptersCache()[episodeURI]) return NO;
    if (isCoolingDown(failedUntilMap(), episodeURI)) return NO;
    if (isCoolingDown(deferCooldownMap(), episodeURI)) return NO;
    return YES;
}

void SGPodcastChaptersPrefetch(NSString *episodeURI) {
    SGPodcastChaptersFetch(episodeURI, 0, nil);
}

void SGPodcastChaptersFetch(NSString *episodeURI, NSTimeInterval timeout,
                            void (^done)(NSArray<SGPodcastChapter *> *chapters)) {
    if (![episodeURI isKindOfClass:NSString.class] || ![episodeURI hasPrefix:@"spotify:episode:"]) {
        if (done) {
            if ([NSThread isMainThread]) done(nil);
            else dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
        }
        return;
    }

    void (^runOnMain)(void) = ^{
        NSArray<SGPodcastChapter *> *cached = chaptersCache()[episodeURI];
        if (cached) {
            if (done) done(cached);
            return;
        }
        if (isCoolingDown(failedUntilMap(), episodeURI) && !waitingMap()[episodeURI]) {
            if (done) done(nil);
            return;
        }
        __block BOOL called = NO;
        void (^finish)(NSArray<SGPodcastChapter *> *) = ^(NSArray<SGPodcastChapter *> *chapters) {
            if (called) return;
            called = YES;
            if (done) done(chapters);
        };
        void (^waiterBlock)(NSArray<SGPodcastChapter *> *) = done ? [finish copy] : nil;
        if (timeout > 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (waiterBlock) {
                    [waitingMap()[episodeURI] removeObjectIdenticalTo:waiterBlock];
                }
                if (!called && !chaptersCache()[episodeURI]) {
                    deferCooldownMap()[episodeURI] = [NSDate dateWithTimeIntervalSinceNow:kTimeoutCooldown];
                }
                finish(chaptersCache()[episodeURI]);
            });
        }
        NSMutableArray *waiters = waitingMap()[episodeURI];
        if (waiters) {
            if (waiterBlock) [waiters addObject:waiterBlock];
            return;
        }
        waiters = [NSMutableArray array];
        if (waiterBlock) [waiters addObject:waiterBlock];
        waitingMap()[episodeURI] = waiters;
        askSpotify(episodeURI, kRequestTries);
    };

    if ([NSThread isMainThread]) runOnMain();
    else dispatch_async(dispatch_get_main_queue(), runOnMain);
}

static NSInteger metadataIntMs(NSDictionary *metadata, NSString *key) {
    id value = metadata[key];
    if (!value) return -1;
    if ([value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class]) {
        return [value integerValue];
    }
    return -1;
}

SGPodcastChapter *SGPodcastChapterAt(SPTPlayerState *state, NSInteger positionMs) {
    SPTPlayerTrack *track = state.track;
    NSString *uri = SGURIString(track.URI);
    if (![uri hasPrefix:@"spotify:episode:"]) return nil;

    double duration = [state respondsToSelector:@selector(duration)] ? state.duration : 0;
    NSInteger durationMs = duration > 0 ? llround(duration * 1000.0) : 0;
    NSArray<SGPodcastChapter *> *cached = SGPodcastChaptersForURI(uri);
    if (cached != nil) {
        if (!cached.count) return nil;
        if (cached.count == 1 && durationMs > 0) {
            SGPodcastChapter *only = cached.firstObject;
            if (only.startMs <= 1000 && (only.endMs <= 0 || labs(only.endMs - durationMs) <= 2000)) {
                return nil;
            }
        }
        SGPodcastChapter *(^resolve)(SGPodcastChapter *) = ^SGPodcastChapter *(SGPodcastChapter *ch) {
            if (durationMs > ch.startMs && (ch.endMs <= 0 || ch.endMs > durationMs)) {
                SGPodcastChapter *copy = [SGPodcastChapter new];
                copy.title = ch.title;
                copy.startMs = ch.startMs;
                copy.endMs = durationMs;
                return copy;
            }
            return ch;
        };
        if (positionMs < 0) return resolve(cached.firstObject);
        for (SGPodcastChapter *ch in cached) {
            NSInteger endMs = ch.endMs > 0 ? ch.endMs : durationMs;
            if (ch.startMs <= positionMs && (endMs <= 0 || positionMs < endMs)) return resolve(ch);
        }
        SGPodcastChapter *last = cached.lastObject;
        NSInteger lastEndMs = last.endMs > 0 ? last.endMs : durationMs;
        if (positionMs >= last.startMs && (lastEndMs <= 0 || positionMs <= lastEndMs)) return resolve(last);
        return nil;
    }

    NSDictionary *metadata = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
    if ([metadata isKindOfClass:NSDictionary.class]) {
        NSInteger startMs = metadataIntMs(metadata, @"chapter.start_position_in_milliseconds");
        NSInteger endMs = metadataIntMs(metadata, @"chapter.end_position_in_milliseconds");
        if (startMs >= 0 && endMs > startMs) {
            if (durationMs > startMs && endMs > durationMs) endMs = durationMs;
            BOOL spansWholeEpisode = startMs <= 1000 && durationMs > 0 && labs(endMs - durationMs) <= 2000;
            if (!spansWholeEpisode && (positionMs < 0 || (positionMs >= startMs && positionMs <= endMs))) {
                SGPodcastChapter *ch = [SGPodcastChapter new];
                id title = metadata[@"chapter.title"];
                ch.title = [title isKindOfClass:NSString.class] ? title : @"";
                ch.startMs = startMs;
                ch.endMs = endMs;
                return ch;
            }
        }
    }
    return nil;
}

@interface SGPodcastChapterWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGPodcastChapterWatcher
- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    if ([uri hasPrefix:@"spotify:episode:"]) {
        SGPodcastChaptersPrefetch(uri);
    }
}
@end

__attribute__((constructor)) static void sg_watchPodcastChapters(void) {
    static SGPodcastChapterWatcher *watcher;
    watcher = [SGPodcastChapterWatcher new];
    SGAddPlayerStateObserver(watcher);
}
