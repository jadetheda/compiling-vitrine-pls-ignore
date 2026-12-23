#import "SGRQueueView.h"
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AdBlock/Protobuf.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
#import "Shared/AudioEffects/AudioEffects.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Shared/Fonts/Fonts.h"
#import "Shared/LocalFiles/LocalFiles.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Player/SleepTimer.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/SpotifyPrefs/SpotifyPrefs.h"
#import "Player.h"
#import "Redesigned/ContextMenu/SGRDropdownController.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Shared/Player/PlayerEvents.h"
#import "Redesigned/Album/Album.h"
#import <CoreText/CoreText.h>
#import <objc/message.h>
#import <os/lock.h>
#import <stdatomic.h>

@interface SPTPlayerTrack (SGRQueueConstruct)
- (instancetype)initWithURI:(NSURL *)uri albumURI:(NSURL *)album artistURI:(NSURL *)artist andUID:(NSString *)uid;
@end

@interface SGRQueueSPTask : NSObject
- (id)addCallback:(void (^)(id))callback on:(dispatch_queue_t)queue;
- (id)addErrorCallback:(void (^)(NSError *))callback on:(dispatch_queue_t)queue;
@end

@interface SGRQueueWrapper : NSObject
- (instancetype)initWithPlayer:(id)player;
- (SGRQueueSPTask *)queueTrack:(SPTPlayerTrack *)track;
- (SGRQueueSPTask *)queueTrackPlayNext:(SPTPlayerTrack *)track;
- (SGRQueueSPTask *)queueMultipleTracks:(NSArray *)tracks loggingParams:(id)params;
@end

@protocol SGRSpotifyQueueObject <NSObject>
- (NSArray<SPTPlayerTrack *> *)nextTracks;
- (void)setNextTracks:(NSArray<SPTPlayerTrack *> *)tracks;
- (NSArray<SPTPlayerTrack *> *)prevTracks;
- (id)revision;
@end

#define SGRKeyQueueAutoplay @"spotifyglass.redesign.queue.autoplay"

static NSNotificationName const SGRQueueSessionDidUpdateNotification = @"SGRQueueSessionDidUpdateNotification";

// A font that follows the app font setting (Shared/Fonts). When the default Spotify font is chosen the
// UIFont hooks are inactive, so systemFontOfSize: would return SF Pro while Spotify's own views show
// Spotify Mix; ask for the family by name with the weight as a trait, the way Spotify's own views do
// (Spotify Mix is a variable font, so the weight axis renders any weight from one face). For any other
// setting the Designs hooks intercept systemFontOfSize:weight: and apply the chosen design, so that
// path is taken directly.
static UIFont *SGRQueueFont(CGFloat size, UIFontWeight weight) {
    if (SGAppFontChosen() == SGAppFontSpotify) {
        UIFontDescriptor *descriptor = [UIFontDescriptor fontDescriptorWithFontAttributes:@{
            UIFontDescriptorFamilyAttribute: @"Spotify Mix UI",
            UIFontDescriptorTraitsAttribute: @{UIFontWeightTrait: @(weight)},
        }];
        return [UIFont fontWithDescriptor:descriptor size:size];
    }
    return [UIFont systemFontOfSize:size weight:weight];
}

static UIFont *SGRQueueDisplayFont(CGFloat size, UIFontWeight weight) {
    if (SGAppFontChosen() == SGAppFontSystem) {
        NSString *suffix = (weight >= UIFontWeightBold) ? @"Bold" : (weight >= UIFontWeightSemibold ? @"Semibold" : (weight >= UIFontWeightMedium ? @"Medium" : @"Regular"));
        UIFont *font = [UIFont fontWithName:[NSString stringWithFormat:@".SFUIDisplay-%@", suffix] size:size];
        if (font && [font.fontName containsString:@"SFUI"]) return font;

        // Resolve the 28pt Display optical face first and strip NSCTFontUIUsageAttribute so CoreText
        // does not re-snap back to SF Pro Text when instantiating at < 20pt sizes (e.g. 17pt).
        UIFont *displayBase = [UIFont systemFontOfSize:28.0 weight:weight];
        NSDictionary *rawAttrs = CFBridgingRelease(CTFontDescriptorCopyAttributes((__bridge CTFontDescriptorRef)displayBase.fontDescriptor));
        NSMutableDictionary *attrs = rawAttrs ? [rawAttrs mutableCopy] : [NSMutableDictionary dictionary];
        [attrs removeObjectForKey:@"NSCTFontUIUsageAttribute"];
        [attrs removeObjectForKey:(__bridge NSString *)kCTFontSizeAttribute];
        [attrs removeObjectForKey:UIFontDescriptorSizeAttribute];
        NSString *psName = CFBridgingRelease(CTFontCopyPostScriptName((__bridge CTFontRef)displayBase));
        if (psName.length) {
            attrs[(__bridge NSString *)kCTFontNameAttribute] = psName;
        }
        id rawVars = attrs[(__bridge NSString *)kCTFontVariationAttribute];
        NSMutableDictionary *vars = [rawVars isKindOfClass:[NSDictionary class]] ? [rawVars mutableCopy] : [NSMutableDictionary dictionary];
        vars[@(0x6F70737A)] = @(28.0); // 'opsz' Display optical master
        attrs[(__bridge NSString *)kCTFontVariationAttribute] = vars;
        attrs[(__bridge NSString *)kCTFontOpticalSizeAttribute] = @(28.0);
        CTFontDescriptorRef dispDesc = CTFontDescriptorCreateWithAttributes((__bridge CFDictionaryRef)attrs);
        CTFontRef ctFont = dispDesc ? CTFontCreateWithFontDescriptor(dispDesc, size, NULL) : NULL;
        if (dispDesc) CFRelease(dispDesc);
        UIFont *dispFont = ctFont ? CFBridgingRelease(ctFont) : nil;
        if (dispFont && ([dispFont.fontName containsString:@"SFUI"] || [dispFont.familyName containsString:@"System"])) {
            return dispFont;
        }
        return [UIFont systemFontOfSize:size weight:weight];
    }
    return SGRQueueFont(size, weight);
}

enum { kSGRQueueMaxPills = 7 };

typedef NS_ENUM(NSInteger, SGRQueuePillKind) {
    SGRQueuePillShuffle = 0,
    SGRQueuePillRepeat,
    SGRQueuePillAutoplay,
    SGRQueuePillTransitions,
    SGRQueuePillSleepTimer,
    SGRQueuePillSpeedPitch,
    SGRQueuePillAudioEffects,
    SGRQueuePillSongDNA,
    SGRQueuePillNone,
};

static BOOL SGRTrackProviderLooksAutoplay(SPTPlayerTrack *track) {
    if (!track) return NO;
    NSString *prov = ([track respondsToSelector:@selector(provider)] && [track.provider isKindOfClass:NSString.class]) ? track.provider : nil;
    return [prov containsString:@"autoplay"] || [prov containsString:@"recommendation"] || [prov containsString:@"search"];
}

static BOOL SGRIsAutoplayTrack(SPTPlayerTrack *track) {
    if (!track) return NO;
    NSString *prov = ([track respondsToSelector:@selector(provider)] && [track.provider isKindOfClass:NSString.class]) ? track.provider : nil;
    if ([prov isEqualToString:@"autoplay"]) return YES;
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *flag = [meta[@"autoplay.is_autoplay"] isKindOfClass:NSString.class] ? meta[@"autoplay.is_autoplay"] : nil;
    return [flag isEqualToString:@"true"] || [flag isEqualToString:@"1"];
}

static BOOL SGRIsUserQueuedTrack(SPTPlayerTrack *track) {
    if (!track) return NO;
    NSString *prov = ([track respondsToSelector:@selector(provider)] && [track.provider isKindOfClass:NSString.class]) ? track.provider : @"";
    if ([prov isEqualToString:@"queue"]) return YES;
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *queuedMeta = [meta[@"is_queued"] description] ?: @"";
    return [queuedMeta isEqualToString:@"true"] || [queuedMeta isEqualToString:@"1"];
}

static NSString *SGRTrackUID(SPTPlayerTrack *track) {
    if (!track) return @"";
    if ([track respondsToSelector:@selector(UID)] && [track.UID isKindOfClass:NSString.class] && track.UID.length) {
        return track.UID;
    }
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    return [meta[@"uid"] isKindOfClass:NSString.class] ? meta[@"uid"] : @"";
}

static BOOL SGRIsDelimiterTrack(SPTPlayerTrack *track) {
    if (!track || ![track respondsToSelector:@selector(URI)]) return NO;
    return [SGURIString(track.URI) isEqualToString:@"spotify:delimiter"];
}

static BOOL SGRPlayerSupportsSetQueue(id<SPTPlayer> player) {
    if (!player || ![player respondsToSelector:@selector(fetchQueue:on:)]) return NO;
    SEL setQueueOpt = NSSelectorFromString(@"setQueue:options:loggingParams:");
    return [player respondsToSelector:setQueueOpt] || [player respondsToSelector:@selector(setQueue:)];
}

static id SGRApplyPlayerQueueNextTracksTask(id<SPTPlayer> player,
                                            id<SGRSpotifyQueueObject> queue,
                                            NSArray<SPTPlayerTrack *> *nextTracks,
                                            BOOL *outApplied) {
    if (outApplied) *outApplied = NO;
    if (!player || !queue || !nextTracks) return nil;
    id targetQueue = queue;
    if ([queue respondsToSelector:@selector(copyWithZone:)]) {
        @try {
            id copied = [(id)queue copy];
            if (copied) targetQueue = copied;
        } @catch (__unused NSException *e) {}
    }
    if ([targetQueue respondsToSelector:@selector(setNextTracks:)]) {
        [targetQueue setNextTracks:nextTracks];
    } else {
        [targetQueue setValue:nextTracks forKey:@"nextTracks"];
    }
    SEL setQueueOpt = NSSelectorFromString(@"setQueue:options:loggingParams:");
    if ([player respondsToSelector:setQueueOpt]) {
        id task = ((id (*)(id, SEL, id, id, id))objc_msgSend)(player, setQueueOpt, targetQueue, nil, nil);
        if (outApplied) *outApplied = YES;
        return task;
    }
    if ([player respondsToSelector:@selector(setQueue:)]) {
        [player setQueue:targetQueue];
        if (outApplied) *outApplied = YES;
        return nil;
    }
    return nil;
}

static BOOL SGRApplyPlayerQueueNextTracks(id<SPTPlayer> player,
                                          id<SGRSpotifyQueueObject> queue,
                                          NSArray<SPTPlayerTrack *> *nextTracks) {
    BOOL applied = NO;
    (void)SGRApplyPlayerQueueNextTracksTask(player, queue, nextTracks, &applied);
    return applied;
}

static void SGRPlayerSkipToNextTrack(id<SPTPlayer> player) {
    if ([player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) {
        [player skipToNextTrackWithOptions:nil];
    } else {
        SEL legacySkip = NSSelectorFromString(@"skipToNextTrack");
        if ([player respondsToSelector:legacySkip]) {
            ((void (*)(id, SEL))objc_msgSend)(player, legacySkip);
        }
    }
}

static NSString *SGRQueueKeyForPlayerTrack(SPTPlayerTrack *track, NSUInteger occurrence) {
    NSString *uri = SGURIString([track respondsToSelector:@selector(URI)] ? track.URI : nil);
    if (!uri.length) return @"";
    NSString *uid = SGRTrackUID(track);
    NSString *prefix = SGRIsUserQueuedTrack(track) ? @"uq|" : @"";
    return uid.length ? [NSString stringWithFormat:@"%@%@|%@", prefix, uri, uid]
                      : [NSString stringWithFormat:@"%@%@|#%lu", prefix, uri, (unsigned long)occurrence];
}

static id SGRShareItemForSpotifyURI(NSString *uri) {
    if (!uri.length) return nil;
    NSArray<NSString *> *parts = [uri componentsSeparatedByString:@":"];
    if (parts.count == 3 && [parts[0] isEqualToString:@"spotify"] && parts[1].length && parts[2].length) {
        NSURL *web = [NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/%@/%@", parts[1], parts[2]]];
        if (web) return web;
    }
    return uri;
}

#pragma mark - Constants & Geometry (390x844 pt baseline)

static const CGFloat kSideMargin = 32.0;                    // Landscape right-column alignment across artwork, pills, headers & rows
static const CGFloat kPortraitDefaultSideMargin = 24.0;     // Spotify portrait alignment (overridden via portraitSideMargin)
static const CGFloat kNowPlayingDocY = 0.0;                 // Landscape Now Playing card origin
static const CGFloat kNowPlayingHeight = 87.0;              // 72pt thumbnail + 15pt gap below to pills (Landscape)
static const CGFloat kContinueHeaderDocY = 87.0;            // Landscape Now Playing ends at 87.0
static const CGFloat kPillsBarHeight = 38.0;                // Quick-action pill bar height
static const CGFloat kFirstSectionHeaderOffset = 55.0;      // 38pt pills + 17pt gap to first section header
static const CGFloat kUserQueueHeaderHeight = 43.33;        // Queue header height
static const CGFloat kAddSongsRowHeight = 48.0;             // "+ Add Songs to Queue" control row height
static const CGFloat kUserQueueToContinueGap = 26.0;        // Gap between "+ Add Songs to Queue" bottom and "Continue Playing" header
static const CGFloat kContinueSectionHeaderHeight = 52.0;   // Continue Playing header height when Queue is empty
static const CGFloat kContinueAfterQueueHeaderHeight = 52.33; // Continue Playing header height below Queue
static const CGFloat kAutoplaySubheaderTopGap = 18.0;           // + 8pt row trailing gap = 26pt (matches kUserQueueToContinueGap)
static const CGFloat kAutoplaySubheaderHeight = 52.0;           // Inline "∞ AutoPlay / Similar music will keep playing" header
static const CGFloat kAutoplaySplitTotalOffset = kAutoplaySubheaderTopGap + kAutoplaySubheaderHeight;
static const CGFloat kQueueRowPitch = 56.0;                 // 48pt art + 8pt vertical gap (shared across History, Queue, and Continue Playing)
static const CGFloat kHistoryHeaderHeight = 43.33;          // Matches kUserQueueHeaderHeight (43.33 pt from header top to first row)
static const CGFloat kHistoryHeaderClipOffset = 43.33;      // Clips scrolling History rows at the top edge of Row 0 below "History / Clear"
static const CGFloat kHistoryRowPitch = 56.0;               // 48pt art + 8pt vertical gap matching History rows
static const CGFloat kHistoryBottomGap = 26.0;              // 26.0 pt gap below last History row
static const CGFloat kPortraitHistoryHeaderPinOffset = 0.0; // Portrait pins at top of Queue viewport
static const CGFloat kHistoryHeaderPushOffDocY = -43.33;    // Rises off-screen as scrollY travels back to 0 pt

static const CGFloat kSwipeParkOffset = -86.0;
static const CGFloat kSwipeCommitRatio = 0.48;
static const CGFloat kSwipeDeleteFlickOffset = -140.0;
static const CGFloat kSwipeDeleteFlickVelocity = -550.0;
static const CGFloat kQueuePreviewAlbumArtRadius = 16.0;
static _Atomic(bool) sg_hasPlayableAutoplayNext = false;
static const CGFloat kQueuePodcastArtFallbackRadius48 = 6.0;
static const CGFloat kQueueDragAutoScrollZone = 64.0;
static const CGFloat kQueueDragAutoScrollMaxSpeed = 520.0;
static const CGFloat kQueueDragSwapHysteresis = 8.0;
static const CGFloat kQueueDragBoundaryRubberMax = 18.0;
static const CGFloat kPlayNextTriggerOffset = 68.0;
static const CGFloat kPlayNextFlickOffset = 26.0;
static const CGFloat kPlayNextFlickVelocity = 240.0;

static void SGRApplyQueueArtworkCorners(CALayer *layer, BOOL isPodcast, CGFloat side, CGFloat musicRadius, BOOL musicContinuous) {
    if (!layer) return;
    if (isPodcast) {
        BOOL liveContinuous = NO;
        CGFloat liveR48 = SGRPlayerHeaderPodcastCoverRadius(&liveContinuous);
        BOOL useLive = (liveR48 > 0.5 && liveR48 <= 16.0);
        CGFloat baseR48 = useLive ? liveR48 : kQueuePodcastArtFallbackRadius48;
        CGFloat scaled = round(baseR48 * (side / 48.0) * 2.0) * 0.5;
        layer.cornerRadius = MAX(2.0, scaled);
        layer.cornerCurve = (useLive && liveContinuous) ? kCACornerCurveContinuous : kCACornerCurveCircular;
    } else {
        layer.cornerRadius = musicRadius;
        layer.cornerCurve = musicContinuous ? kCACornerCurveContinuous : kCACornerCurveCircular;
    }
}

static CGFloat SGRSwipeRubberBand(CGFloat raw, CGFloat limit) {
    if (raw <= limit) return raw;
    CGFloat over = raw - limit;
    // Unbounded UIScrollView-style rubber band matching Spotify native swipe-to-queue.
    CGFloat dimension = 390.0;
    CGFloat c = 0.55;
    return limit + (over * dimension * c) / (dimension + c * over);
}

static CGFloat SGRBoundedRubberBand(CGFloat over, CGFloat maxOffset) {
    if (over <= 0.0 || maxOffset <= 0.0) return 0.0;
    return maxOffset * (1.0 - exp(-over / (maxOffset * 1.4)));
}
static const CGFloat kQueueSnapThreshold = 200.0; // Apple Music 200pt pull/haptic commit threshold (Music NowPlayingQueueViewController)
static const CGFloat kQueuePosEps = 0.5;          // Sub-pixel / Retina rounding guard for scroll positions
static const CGFloat kQueueVelEps = 1e-3;         // UIKit velocity is in pt/ms; 1e-3 pt/ms = 1 pt/s

static inline BOOL SGRQueuePosEqual(CGFloat a, CGFloat b) {
    return fabs(a - b) <= kQueuePosEps;
}

static inline BOOL SGRQueuePosGreaterOrEqual(CGFloat a, CGFloat b) {
    return (a >= b) || SGRQueuePosEqual(a, b);
}

static inline BOOL SGRQueuePosLessOrEqual(CGFloat a, CGFloat b) {
    return (a <= b) || SGRQueuePosEqual(a, b);
}

#pragma mark - Artwork Loading & Cache

static BOOL SGRIsHex40String(NSString *str) {
    if (str.length != 40) return NO;
    for (NSUInteger i = 0; i < 40; i++) {
        unichar c = [str characterAtIndex:i];
        BOOL isHex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!isHex) return NO;
    }
    return YES;
}

static NSURL *SGRNormalizedArtworkURLFromString(NSString *val) {
    if (![val isKindOfClass:NSString.class] || !val.length) return nil;
    NSString *stored = SGLocalFileCoverInURL(val);
    if (stored.length) return [NSURL fileURLWithPath:stored];
    if ([val hasPrefix:@"spotify:image:"]) {
        NSString *imgID = [val substringFromIndex:@"spotify:image:".length];
        if (imgID.length) return [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:imgID]];
    }
    if ([val hasPrefix:@"https://"] || [val hasPrefix:@"http://"]) {
        return [NSURL URLWithString:val];
    }
    if (SGRIsHex40String(val)) {
        return [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:val.lowercaseString]];
    }
    return nil;
}

static NSURL *SGRQueueArtworkURLForTrack(SPTPlayerTrack *track) {
    if (!track) return nil;
    if ([track respondsToSelector:@selector(metadata)]) {
        NSDictionary *metadata = track.metadata;
        if ([metadata isKindOfClass:NSDictionary.class]) {
            for (NSString *field in @[@"image_url", @"image_large_url", @"image_small_url", @"image_xlarge_url"]) {
                NSURL *url = SGRNormalizedArtworkURLFromString(metadata[field]);
                if (url) return url;
            }
        }
    }
    if ([track respondsToSelector:@selector(imageURL)]) {
        NSURL *direct = SGRNormalizedArtworkURLFromString(SGURIString(track.imageURL));
        if (direct) return direct;
    }
    return nil;
}

static NSCache<NSString *, UIImage *> *SGRQueueImageCache(void) {
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 250;
        cache.totalCostLimit = 48 * 1024 * 1024;
    });
    return cache;
}

static NSUInteger SGRImageByteCost(UIImage *img) {
    if (!img) return 0;
    CGImageRef cg = img.CGImage;
    if (cg) return CGImageGetBytesPerRow(cg) * CGImageGetHeight(cg);
    CGFloat scale = img.scale > 0.0 ? img.scale : 1.0;
    return (NSUInteger)(MAX(1.0, img.size.width * scale) * MAX(1.0, img.size.height * scale) * 4.0);
}

static NSMutableURLRequest *SGRSpclientRequest(NSURL *url,
                                               NSDictionary<NSString *, NSString *> *headers,
                                               NSString *method,
                                               NSString *accept,
                                               NSString *contentType,
                                               NSData *body) {
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 12.0;
    if (method.length) req.HTTPMethod = method;
    req.allHTTPHeaderFields = headers;
    if (contentType.length) [req setValue:contentType forHTTPHeaderField:@"Content-Type"];
    if (accept.length) [req setValue:accept forHTTPHeaderField:@"Accept"];
    if (body) req.HTTPBody = body;
    [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:req];
    return req;
}

static void SGRLoadQueueArtwork(NSURL *url, void (^completion)(UIImage *image)) {
    if (!completion) return;
    NSString *key = url.absoluteString;
    if (!url || !key.length) {
        completion(nil);
        return;
    }
    UIImage *cached = [SGRQueueImageCache() objectForKey:key];
    if (cached) {
        completion(cached);
        return;
    }

    static NSMutableDictionary<NSString *, NSMutableArray<void (^)(UIImage *)> *> *inFlight;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inFlight = [NSMutableDictionary dictionary];
    });

    @synchronized (inFlight) {
        NSMutableArray<void (^)(UIImage *)> *callbacks = inFlight[key];
        if (callbacks) {
            [callbacks addObject:[completion copy]];
            return;
        }
        inFlight[key] = [NSMutableArray arrayWithObject:[completion copy]];
    }

    void (^finish)(UIImage *) = ^(UIImage *img) {
        if (img) [SGRQueueImageCache() setObject:img forKey:key cost:SGRImageByteCost(img)];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray<void (^)(UIImage *)> *waiting = nil;
            @synchronized (inFlight) {
                waiting = [inFlight[key] copy];
                [inFlight removeObjectForKey:key];
            }
            for (void (^cb)(UIImage *) in waiting) {
                cb(img);
            }
        });
    };

    if (url.isFileURL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            finish([UIImage imageWithContentsOfFile:url.path]);
        });
        return;
    }
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        BOOL httpOK = YES;
        if ([response isKindOfClass:NSHTTPURLResponse.class]) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
            httpOK = (status >= 200 && status < 300);
        }
        finish((httpOK && data.length && !error) ? [UIImage imageWithData:data] : nil);
    }] resume];
}

#pragma mark - Track Metadata Helpers

static NSString *SGRFormattedArtistsForTrack(SPTPlayerTrack *track) {
    if (!track) return @"";
    NSArray<NSDictionary *> *artists = SGArtistsOfTrack(track);
    if (artists.count > 0) {
        NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:artists.count];
        for (NSDictionary *entry in artists) {
            NSString *name = entry[SGArtistName];
            if ([name isKindOfClass:NSString.class] && name.length && ![names containsObject:name]) {
                [names addObject:name];
            }
        }
        if (names.count > 0) return [names componentsJoinedByString:@", "];
    }
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *artist = [track respondsToSelector:@selector(artistName)] ? track.artistName : nil;
    if (!artist.length) artist = [meta[@"artist_name"] isKindOfClass:NSString.class] ? meta[@"artist_name"] : @"";
    if (!artist.length) artist = [meta[@"show_name"] isKindOfClass:NSString.class] ? meta[@"show_name"] : @"";
    if (!artist.length) artist = ([track respondsToSelector:@selector(albumTitle)] && [track.albumTitle isKindOfClass:NSString.class]) ? track.albumTitle : @"";
    if (!artist.length) artist = [meta[@"album_title"] isKindOfClass:NSString.class] ? meta[@"album_title"] : @"";
    return artist ?: @"";
}

static BOOL SGRIsPlayerTrackExplicit(SPTPlayerTrack *track) {
    if (!track) return NO;
    @try {
        NSDictionary *meta = [track respondsToSelector:@selector(metadata)] ? track.metadata : nil;
        if ([meta isKindOfClass:NSDictionary.class]) {
            id exp = meta[@"is_explicit"] ?: meta[@"explicit"];
            if ([exp isKindOfClass:NSString.class]) {
                return [exp isEqualToString:@"true"] || [exp isEqualToString:@"1"];
            }
            if ([exp isKindOfClass:NSNumber.class]) {
                return [exp boolValue];
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - SGRQueueItem

@interface SGRQueueItem : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *uri;
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *albumTitle;
@property (nonatomic, copy) NSString *albumURI;
@property (nonatomic, copy) NSString *artistURI;
@property (nonatomic, copy) NSString *episodeDescription;
@property (nonatomic, strong) NSDate *publishDate;
@property (nonatomic, assign) BOOL publishDateHasTime;
@property (nonatomic, assign) BOOL isExplicit;
@property (nonatomic, strong) NSURL *artworkURL;
@property (nonatomic, assign) BOOL isUserQueued;
@property (nonatomic, assign) BOOL isAutoplay;
@property (nonatomic, assign) BOOL optimisticPlayNext;
@property (nonatomic, assign) CFTimeInterval optimisticUntil;
@property (nonatomic, strong) SPTPlayerTrack *playerTrack;
@end

@implementation SGRQueueItem

static NSString *SGRTrackAlbumTitle(SPTPlayerTrack *track, NSDictionary *meta) {
    if ([track respondsToSelector:@selector(albumTitle)] && [track.albumTitle isKindOfClass:NSString.class] && track.albumTitle.length) {
        return track.albumTitle;
    }
    return [meta[@"album_title"] isKindOfClass:NSString.class] ? meta[@"album_title"] : @"";
}

static NSString *SGRTrackAlbumURI(SPTPlayerTrack *track, NSDictionary *meta, NSString *fallbackContextURI) {
    NSString *albumURI = SGURIString([track respondsToSelector:@selector(albumURI)] ? track.albumURI : nil);
    if (!albumURI.length && [meta[@"album_uri"] isKindOfClass:NSString.class]) albumURI = meta[@"album_uri"];
    if (!albumURI.length && ([fallbackContextURI hasPrefix:@"spotify:album:"] || [fallbackContextURI hasPrefix:@"spotify:show:"])) albumURI = fallbackContextURI;
    return albumURI ?: @"";
}

static NSString *SGRTrackArtistURI(SPTPlayerTrack *track, NSDictionary *meta) {
    NSString *artistURI = SGURIString([track respondsToSelector:@selector(artistURI)] ? track.artistURI : nil);
    if (!artistURI.length && [meta[@"artist_uri"] isKindOfClass:NSString.class]) artistURI = meta[@"artist_uri"];
    return artistURI ?: @"";
}

static NSString *SGRPlainEpisodeDescription(NSString *raw);

+ (instancetype)itemFromPlayerTrack:(SPTPlayerTrack *)track fallbackContextURI:(NSString *)contextURI occurrence:(NSUInteger)occurrence {
    if (!track || ![track respondsToSelector:@selector(URI)]) return nil;
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return nil;

    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *uid = SGRTrackUID(track);
    NSString *title = [track respondsToSelector:@selector(trackTitle)] ? track.trackTitle : nil;
    if (!title.length) title = [meta[@"title"] isKindOfClass:NSString.class] ? meta[@"title"] : @"";

    SGRQueueItem *item = [[SGRQueueItem alloc] init];
    item.uri = uri;
    item.uid = uid;
    item.key = SGRQueueKeyForPlayerTrack(track, occurrence);
    item.title = title;
    item.artist = SGRFormattedArtistsForTrack(track);
    item.albumTitle = SGRTrackAlbumTitle(track, meta);
    item.albumURI = SGRTrackAlbumURI(track, meta, contextURI);
    item.artistURI = SGRTrackArtistURI(track, meta);
    NSString *rawDesc = [meta[@"episode_description"] isKindOfClass:NSString.class] ? meta[@"episode_description"]
        : ([meta[@"description"] isKindOfClass:NSString.class] ? meta[@"description"] : nil);
    if (rawDesc.length) item.episodeDescription = SGRPlainEpisodeDescription(rawDesc);
    item.isExplicit = SGRIsPlayerTrackExplicit(track);
    item.artworkURL = SGRQueueArtworkURLForTrack(track);
    item.isUserQueued = SGRIsUserQueuedTrack(track);
    item.isAutoplay = SGRIsAutoplayTrack(track);
    item.playerTrack = track;
    return item;
}

- (SPTPlayerTrack *)resolvedPlayerTrack {
    if (_playerTrack) return _playerTrack;
    if (!_uri.length) return nil;
    NSURL *u = [NSURL URLWithString:_uri];
    if (!u) return nil;
    Class cls = NSClassFromString(@"SPTPlayerTrack");
    if ([cls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) {
        BOOL validAlbum = ([_albumURI hasPrefix:@"spotify:album:"] || [_albumURI hasPrefix:@"spotify:show:"]);
        BOOL validArtist = [_artistURI hasPrefix:@"spotify:artist:"];
        NSURL *alb = validAlbum ? [NSURL URLWithString:_albumURI] : nil;
        NSURL *art = validArtist ? [NSURL URLWithString:_artistURI] : nil;
        _playerTrack = [[cls alloc] initWithURI:u albumURI:alb artistURI:art andUID:(_uid.length ? _uid : nil)];
    }
    return _playerTrack;
}

@end

static SPTPlayerTrack *SGRMakeQueueTrackForInjection(SGRQueueItem *item) {
    if (!item.uri.length) return nil;
    NSURL *trackURL = [NSURL URLWithString:item.uri];
    if (!trackURL) return nil;
    Class trackCls = NSClassFromString(@"SPTPlayerTrack");
    if (![trackCls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) return nil;
    BOOL validAlbum = ([item.albumURI hasPrefix:@"spotify:album:"] || [item.albumURI hasPrefix:@"spotify:show:"]);
    NSURL *albumURL = validAlbum ? [NSURL URLWithString:item.albumURI] : nil;
    return [[trackCls alloc] initWithURI:trackURL albumURI:albumURL artistURI:nil andUID:nil];
}

#pragma mark - Extended-Metadata Protobuf Parser

@interface SGRResolvedTrackMeta : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *albumTitle;
@property (nonatomic, copy) NSString *albumURI;
@property (nonatomic, copy) NSString *artistURI;
@property (nonatomic, copy) NSString *episodeDescription;
@property (nonatomic, strong) NSDate *publishDate;
@property (nonatomic, assign) BOOL publishDateHasTime;
@property (nonatomic, assign) BOOL fetchedExtended;
@property (nonatomic, assign) BOOL isExplicit;
@property (nonatomic, strong) NSURL *artworkURL;
@end

@implementation SGRResolvedTrackMeta
@end

static NSString *SGRBase62FromGID(NSData *gid) {
    if (gid.length != 16) return nil;
    static const char kAlphabet[] = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    uint8_t buf[16];
    memcpy(buf, gid.bytes, 16);
    char out[23];
    out[22] = '\0';
    for (int pos = 21; pos >= 0; pos--) {
        uint32_t rem = 0;
        for (int i = 0; i < 16; i++) {
            uint32_t cur = (rem << 8) | buf[i];
            buf[i] = (uint8_t)(cur / 62);
            rem = cur % 62;
        }
        out[pos] = kAlphabet[rem];
    }
    return [NSString stringWithUTF8String:out];
}

static NSArray<SGPBField *> *SGRPBAll(NSArray<SGPBField *> *fields, uint32_t number, uint8_t wire) {
    NSMutableArray<SGPBField *> *out = [NSMutableArray array];
    for (SGPBField *f in fields) {
        if (f.number == number && f.wire == wire) [out addObject:f];
    }
    return out;
}

static NSString *SGRHexFromBytes(NSData *data) {
    if (!data.length) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

static NSURL *SGRArtworkURLFromImageFields(NSArray<SGPBField *> *imageMsgFields) {
    NSString *bestHex = nil;
    uint64_t bestSizeRank = 0;
    for (SGPBField *imgField in imageMsgFields) {
        NSArray<SGPBField *> *img = SGPBParse(imgField.payload);
        if (!img) continue;
        SGPBField *fileIdField = SGRPBAll(img, 1, 2).firstObject;
        if (fileIdField.payload.length != 20) continue;
        NSString *hex = SGRHexFromBytes(fileIdField.payload);
        if (hex.length != 40) continue;
        uint64_t sizeEnum = SGRPBAll(img, 2, 0).firstObject.varint; // 0=DEFAULT(300), 1=SMALL, 2=LARGE, 3=XLARGE
        uint64_t rank = (sizeEnum == 0) ? 4 : (sizeEnum == 2 ? 3 : (sizeEnum == 1 ? 2 : 1));
        if (rank > bestSizeRank) {
            bestSizeRank = rank;
            bestHex = hex;
        }
    }
    return bestHex ? [NSURL URLWithString:[@"https://i.scdn.co/image/" stringByAppendingString:bestHex]] : nil;
}

static int32_t SGRDecodeSint32(uint64_t raw) {
    uint32_t n = (uint32_t)raw;
    return (int32_t)((n >> 1) ^ (0u - (n & 1u)));
}

static NSDate *SGRDateFromPBFields(NSArray<SGPBField *> *dateFields, BOOL *hasTimeOut) {
    if (hasTimeOut) *hasTimeOut = NO;
    if (!dateFields.count) return nil;
    SGPBField *yF = SGRPBAll(dateFields, 1, 0).firstObject;
    SGPBField *mF = SGRPBAll(dateFields, 2, 0).firstObject;
    SGPBField *dF = SGRPBAll(dateFields, 3, 0).firstObject;
    if (!yF || !mF || !dF) return nil;
    NSInteger year = SGRDecodeSint32(yF.varint);
    NSInteger month = SGRDecodeSint32(mF.varint);
    NSInteger day = SGRDecodeSint32(dF.varint);
    if (year < 1970 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31) return nil;

    SGPBField *hF = SGRPBAll(dateFields, 4, 0).firstObject;
    SGPBField *minF = SGRPBAll(dateFields, 5, 0).firstObject;
    BOOL hasTime = (hF != nil);
    NSDateComponents *comps = [[NSDateComponents alloc] init];
    comps.year = year;
    comps.month = month;
    comps.day = day;
    if (hasTime) {
        NSInteger hour = SGRDecodeSint32(hF.varint);
        NSInteger minute = minF ? SGRDecodeSint32(minF.varint) : 0;
        if (hour >= 0 && hour < 24 && minute >= 0 && minute < 60) {
            comps.hour = hour;
            comps.minute = minute;
        } else {
            hasTime = NO;
        }
    }
    if (hasTimeOut) *hasTimeOut = hasTime;
    static NSCalendar *utcCal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        utcCal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        utcCal.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    });
    return [utcCal dateFromComponents:comps];
}

static NSString *SGRPlainEpisodeDescription(NSString *raw) {
    if (!raw.length) return @"";
    BOOL hasHTML = ([raw rangeOfString:@"<"].location != NSNotFound) || ([raw rangeOfString:@"&"].location != NSNotFound);
    BOOL hasWSRun = ([raw rangeOfString:@"\n"].location != NSNotFound)
        || ([raw rangeOfString:@"\r"].location != NSNotFound)
        || ([raw rangeOfString:@"\t"].location != NSNotFound)
        || ([raw rangeOfString:@"  "].location != NSNotFound);
    if (!hasHTML && !hasWSRun) {
        return [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }

    NSString *out = raw;
    if ([out rangeOfString:@"<"].location != NSNotFound) {
        static NSRegularExpression *blockTagRe;
        static NSRegularExpression *anyTagRe;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            blockTagRe = [NSRegularExpression regularExpressionWithPattern:@"</?(?:p|div|li|tr|br|h[1-6]|blockquote)\\b[^>]*>"
                                                                   options:NSRegularExpressionCaseInsensitive error:nil];
            anyTagRe = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
        });
        if (blockTagRe) out = [blockTagRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@" "];
        if (anyTagRe) out = [anyTagRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@""];
    }
    if ([out rangeOfString:@"&"].location != NSNotFound) {
        static NSRegularExpression *entityRe;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            entityRe = [NSRegularExpression regularExpressionWithPattern:@"&(amp|lt|gt|quot|apos|nbsp|#x[0-9a-fA-F]+|#[0-9]+);"
                                                                 options:0 error:nil];
        });
        if (entityRe) {
            NSMutableString *mut = [out mutableCopy];
            NSArray<NSTextCheckingResult *> *matches = [entityRe matchesInString:mut options:0 range:NSMakeRange(0, mut.length)];
            for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
                NSString *tok = [mut substringWithRange:[match rangeAtIndex:1]];
                NSString *rep = nil;
                if ([tok isEqualToString:@"amp"]) rep = @"&";
                else if ([tok isEqualToString:@"lt"]) rep = @"<";
                else if ([tok isEqualToString:@"gt"]) rep = @">";
                else if ([tok isEqualToString:@"quot"]) rep = @"\"";
                else if ([tok isEqualToString:@"apos"]) rep = @"'";
                else if ([tok isEqualToString:@"nbsp"]) rep = @" ";
                else if ([tok hasPrefix:@"#"]) {
                    BOOL isHex = [tok hasPrefix:@"#x"] || [tok hasPrefix:@"#X"];
                    unsigned long cp = strtoul(tok.UTF8String + (isHex ? 2 : 1), NULL, isHex ? 16 : 10);
                    if (cp > 0 && cp <= 0x10FFFF && !(cp >= 0xD800 && cp <= 0xDFFF)) {
                        UTF32Char ch = (UTF32Char)cp;
                        rep = [[NSString alloc] initWithBytes:&ch length:sizeof(ch) encoding:NSUTF32LittleEndianStringEncoding];
                    }
                }
                if (rep) [mut replaceCharactersInRange:match.range withString:rep];
            }
            out = mut;
        }
    }
    static NSRegularExpression *wsRe;
    static dispatch_once_t wsOnce;
    dispatch_once(&wsOnce, ^{
        wsRe = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil];
    });
    if (wsRe) {
        out = [wsRe stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@" "];
    }
    return [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static NSString *SGRRelativeEpisodeDateString(NSDate *date, BOOL hasTime) {
    if (!date) return @"";
    NSTimeInterval elapsed = -date.timeIntervalSinceNow;
    if (elapsed < 0) elapsed = 0;

    if (hasTime && elapsed < 3600.0) {
        long mins = MAX(1L, (long)floor(elapsed / 60.0));
        return [NSString stringWithFormat:SGL(@"%ldm ago"), mins];
    }
    if (hasTime && elapsed < 86400.0) {
        long hrs = MAX(1L, (long)floor(elapsed / 3600.0));
        return [NSString stringWithFormat:SGL(@"%ldh ago"), hrs];
    }

    NSCalendar *cal = [NSCalendar currentCalendar];
    NSDate *startOfDate = [cal startOfDayForDate:date];
    NSDate *startOfNow = [cal startOfDayForDate:[NSDate date]];
    NSInteger days = [cal components:NSCalendarUnitDay fromDate:startOfDate toDate:startOfNow options:0].day;
    if (!hasTime) {
        if (days <= 0) return SGL(@"Today");
        if (days == 1) return SGL(@"Yesterday");
    } else if (days < 1) {
        days = 1;
    }
    if (days < 7) {
        return [NSString stringWithFormat:SGL(@"%ldd ago"), (long)days];
    }
    if (days < 30) {
        return [NSString stringWithFormat:SGL(@"%ldw ago"), (long)MAX(1L, (long)(days / 7))];
    }
    if (days < 365) {
        return [NSString stringWithFormat:SGL(@"%ldmo ago"), (long)MAX(1L, (long)(days / 30))];
    }
    return [NSString stringWithFormat:SGL(@"%ldy ago"), (long)MAX(1L, (long)(days / 365))];
}

static NSData *SGRBuildBatchedTrackMetadataRequest(NSArray<NSString *> *uris) {
    NSData *trackQuery = SGPBSerialize(@[SGPBVarint(1, 10)]);   // ExtensionKind = 10 (TRACK_V4)
    NSData *episodeQuery = SGPBSerialize(@[SGPBVarint(1, 12)]); // ExtensionKind = 12 (EPISODE_V4)
    NSMutableArray<SGPBField *> *entities = [NSMutableArray arrayWithCapacity:uris.count];
    for (NSString *uri in uris) {
        NSData *query = [uri hasPrefix:@"spotify:episode:"] ? episodeQuery : trackQuery;
        NSData *entity = SGPBSerialize(@[SGPBString(1, uri), SGPBBytes(2, query)]);
        [entities addObject:SGPBBytes(2, entity)]; // BatchedEntityRequest.entity_request = 2
    }
    return SGPBSerialize(entities);
}

static NSDictionary<NSString *, SGRResolvedTrackMeta *> *SGRParseBatchedTrackMetadataReply(NSData *replyData) {
    if (!replyData.length) return @{};
    NSMutableDictionary<NSString *, SGRResolvedTrackMeta *> *results = [NSMutableDictionary dictionary];
    // BatchedExtensionResponse.extended_metadata = 2
    for (SGPBField *arrayField in SGRPBAll(SGPBParse(replyData), 2, 2)) {
        NSArray<SGPBField *> *array = SGPBParse(arrayField.payload);
        if (!array) continue;
        SGPBField *kind = SGRPBAll(array, 2, 0).firstObject;
        if (kind && kind.varint != 10 && kind.varint != 12) continue;
        // EntityExtensionDataArray.extension_data = 3
        for (SGPBField *dataField in SGRPBAll(array, 3, 2)) {
            NSArray<SGPBField *> *data = SGPBParse(dataField.payload);
            NSString *uri = SGPBText(SGRPBAll(data, 2, 2).firstObject);
            if (!uri.length) continue;
            SGPBField *headerField = SGRPBAll(data, 1, 2).firstObject;
            NSArray<SGPBField *> *header = headerField ? SGPBParse(headerField.payload) : nil;
            uint64_t status = SGRPBAll(header, 1, 0).firstObject.varint;
            if (status != 0 && status != 200) continue;

            SGPBField *anyField = SGRPBAll(data, 3, 2).firstObject;
            NSArray<SGPBField *> *any = anyField ? SGPBParse(anyField.payload) : nil;
            NSString *typeURL = SGPBText(SGRPBAll(any, 1, 2).firstObject);
            SGPBField *valField = SGRPBAll(any, 2, 2).firstObject;
            NSArray<SGPBField *> *msg = valField ? SGPBParse(valField.payload) : nil;
            if (!msg) continue;

            if ([typeURL isEqualToString:@"type.googleapis.com/spotify.metadata.Track"]) {
                SGRResolvedTrackMeta *meta = [[SGRResolvedTrackMeta alloc] init];
                meta.fetchedExtended = YES;
                meta.title = SGPBText(SGRPBAll(msg, 2, 2).firstObject) ?: @"";
                meta.isExplicit = (SGRPBAll(msg, 9, 0).firstObject.varint != 0);

                // Track.artist = repeated field 4 (Artist.gid = field 1, Artist.name = field 2)
                NSMutableArray<NSString *> *artistNames = [NSMutableArray array];
                NSString *firstArtistURI = nil;
                for (SGPBField *artField in SGRPBAll(msg, 4, 2)) {
                    NSArray<SGPBField *> *artMsg = SGPBParse(artField.payload);
                    if (!firstArtistURI) {
                        NSString *aID = SGRBase62FromGID(SGRPBAll(artMsg, 1, 2).firstObject.payload);
                        if (aID.length == 22) firstArtistURI = [@"spotify:artist:" stringByAppendingString:aID];
                    }
                    NSString *aName = SGPBText(SGRPBAll(artMsg, 2, 2).firstObject);
                    if (aName.length && ![artistNames containsObject:aName]) {
                        [artistNames addObject:aName];
                    }
                }
                meta.artist = [artistNames componentsJoinedByString:@", "];
                meta.artistURI = firstArtistURI ?: @"";

                // Track.album = field 3 (Album.gid = field 1, Album.name = field 2, Album.cover = repeated field 9, Album.cover_group = field 17 -> field 1)
                SGPBField *albumField = SGRPBAll(msg, 3, 2).firstObject;
                NSArray<SGPBField *> *albumMsg = albumField ? SGPBParse(albumField.payload) : nil;
                if (albumMsg) {
                    NSString *albID = SGRBase62FromGID(SGRPBAll(albumMsg, 1, 2).firstObject.payload);
                    if (albID.length == 22) meta.albumURI = [@"spotify:album:" stringByAppendingString:albID];
                    meta.albumTitle = SGPBText(SGRPBAll(albumMsg, 2, 2).firstObject) ?: @"";
                    SGPBField *coverGroupField = SGRPBAll(albumMsg, 17, 2).firstObject;
                    NSArray<SGPBField *> *coverGroup = coverGroupField ? SGPBParse(coverGroupField.payload) : nil;
                    NSURL *artURL = coverGroup ? SGRArtworkURLFromImageFields(SGRPBAll(coverGroup, 1, 2)) : nil;
                    if (!artURL) {
                        artURL = SGRArtworkURLFromImageFields(SGRPBAll(albumMsg, 9, 2));
                    }
                    meta.artworkURL = artURL;
                }
                results[uri] = meta;
            } else if ([typeURL isEqualToString:@"type.googleapis.com/spotify.metadata.Episode"]) {
                SGRResolvedTrackMeta *meta = [[SGRResolvedTrackMeta alloc] init];
                meta.fetchedExtended = YES;
                meta.title = SGPBText(SGRPBAll(msg, 2, 2).firstObject) ?: @"";
                meta.isExplicit = (SGRPBAll(msg, 70, 0).firstObject.varint != 0);

                NSString *rawDesc = SGPBText(SGRPBAll(msg, 64, 2).firstObject);
                meta.episodeDescription = SGRPlainEpisodeDescription(rawDesc);

                SGPBField *pubField = SGRPBAll(msg, 66, 2).firstObject;
                if (pubField) {
                    BOOL hasTime = NO;
                    meta.publishDate = SGRDateFromPBFields(SGPBParse(pubField.payload), &hasTime);
                    meta.publishDateHasTime = hasTime;
                }

                // Episode.cover_image = field 68 (ImageGroup.image = repeated field 1)
                SGPBField *coverGroupField = SGRPBAll(msg, 68, 2).firstObject;
                NSArray<SGPBField *> *coverGroup = coverGroupField ? SGPBParse(coverGroupField.payload) : nil;
                if (coverGroup) {
                    meta.artworkURL = SGRArtworkURLFromImageFields(SGRPBAll(coverGroup, 1, 2));
                }

                // Episode.show = field 71 (Show.gid = 1, Show.name = 2, Show.description = 3)
                SGPBField *showField = SGRPBAll(msg, 71, 2).firstObject;
                NSArray<SGPBField *> *showMsg = showField ? SGPBParse(showField.payload) : nil;
                if (showMsg) {
                    NSString *showID = SGRBase62FromGID(SGRPBAll(showMsg, 1, 2).firstObject.payload);
                    if (showID.length == 22) meta.albumURI = [@"spotify:show:" stringByAppendingString:showID];
                    NSString *showName = SGPBText(SGRPBAll(showMsg, 2, 2).firstObject) ?: @"";
                    meta.albumTitle = showName;
                    meta.artist = showName;
                    if (!meta.episodeDescription.length) {
                        meta.episodeDescription = SGRPlainEpisodeDescription(SGPBText(SGRPBAll(showMsg, 3, 2).firstObject));
                    }
                }
                results[uri] = meta;
            }
        }
    }
    return results;
}

#pragma mark - SGRQueueSession

static inline BOOL SGRIsEpisodeURI(NSString *uri) {
    return [uri hasPrefix:@"spotify:episode:"];
}

static inline BOOL SGRItemIsPodcastArt(SGRQueueItem *item) {
    if (!item) return NO;
    if (SGRIsEpisodeURI(item.uri)) return YES;
    if ([item.albumURI hasPrefix:@"spotify:show:"]) return YES;
    return NO;
}

static BOOL SGRIsPodcastState(SPTPlayerState *state, SGRQueueItem *currentItem, NSString *activeCtxURI) {
    NSString *trackURI = state ? SGURIString(state.track.URI) : nil;
    if (!trackURI.length) trackURI = currentItem.uri;
    if (SGRIsEpisodeURI(trackURI)) return YES;
    NSString *ctxURI = state ? SGURIString(state.contextURI) : nil;
    if (!ctxURI.length) ctxURI = activeCtxURI;
    if ([ctxURI hasPrefix:@"spotify:show:"]) return YES;
    return NO;
}

static BOOL SGRIsNonContextURI(NSString *ctxURI) {
    if (!ctxURI.length) return YES;
    NSString *lower = ctxURI.lowercaseString;
    if ([lower hasPrefix:@"spotify:search"] || [lower containsString:@":search"]) return YES;
    if ([lower hasPrefix:@"spotify:find"] || [lower containsString:@":find:"]) return YES;
    if ([lower hasPrefix:@"spotify:track:"]) return YES;
    if ([lower hasPrefix:@"spotify:internal:"]) return YES;
    if ([lower hasPrefix:@"spotify:assist:"]) return YES;
    return NO;
}

@interface SGRContextTrackEntry : NSObject
@property (nonatomic, copy) NSString *uri;
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSDictionary *entryMetadata;
@end

@implementation SGRContextTrackEntry
@end

@interface SGRQueueSession : NSObject <SGPlayerStateObserver>
@property (nonatomic, readonly) NSArray<SGRQueueItem *> *historyItems;
@property (nonatomic, readonly) NSArray<SGRQueueItem *> *userQueuedItems;
@property (nonatomic, readonly) NSArray<SGRQueueItem *> *continuePlayingItems;
@property (nonatomic, readonly) SGRQueueItem *nowPlayingItem;
@property (nonatomic, readonly) NSString *contextSubtitle;
@property (nonatomic, readonly) BOOL isShuffling;
@property (nonatomic, readonly) NSUInteger metadataRevision;
@property (nonatomic, readonly) NSString *activeContextURI;

+ (instancetype)shared;
- (void)ensureResolvedIfNeeded;
- (void)clearHistory;
- (void)clearUserQueue;
- (void)deleteUserQueuedItemWithKey:(NSString *)key;
- (void)moveUserQueuedItemFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx;
- (void)optimisticallyInsertUserQueuedItem:(SGRQueueItem *)item playNext:(BOOL)playNext;
- (void)deleteContinuePlayingItemWithKey:(NSString *)key;
- (void)deleteItemsWithKeys:(NSSet<NSString *> *)keys;
- (void)moveItemsUpWithKeys:(NSSet<NSString *> *)keys;
- (void)clearContinuePlaying;
- (void)clearAllUpcoming;
- (void)moveContinuePlayingItemFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx;
- (void)commitContinuePlayingReorder;
- (void)invalidateUncappedStateAndRefetch;
- (void)refreshForAutoplaySettingChange;
- (BOOL)hasInjectedAutoplayInCore;
- (BOOL)hasPlayableAutoplayNext;
- (BOOL)prepareNextAutoplayItemForImmediateSkip:(id<SPTPlayer>)player;
- (BOOL)isOptimisticRepeatOffForState:(SPTPlayerState *)state;
- (void)setOptimisticShuffle:(BOOL)shuffling;
- (BOOL)hasOptimisticSavedStateForURI:(NSString *)uri;
- (BOOL)isTrackSaved:(NSString *)uri;
- (void)querySavedIfNeededForURI:(NSString *)uri;
- (void)setTrackURI:(NSString *)uri saved:(BOOL)saved;
- (SGRResolvedTrackMeta *)resolvedMetadataForURI:(NSString *)uri;
- (void)fetchMissingExtendedMetadataForEntries:(NSArray<SGRContextTrackEntry *> *)entries
                                    contextURI:(NSString *)contextURI
                                     triesLeft:(NSInteger)triesLeft;
- (SPTPlayerTrack *)liveReverseTrackForItem:(SGRQueueItem *)item state:(SPTPlayerState *)state;
@end

@implementation SGRQueueSession {
    NSMutableArray<SGRQueueItem *> *_historyItems;
    NSMutableArray<SGRQueueItem *> *_previousContextItems;
    NSMutableArray<SGRQueueItem *> *_userQueuedItems;
    NSMutableArray<SGRQueueItem *> *_continuePlayingItems;
    NSMutableArray<SGRQueueItem *> *_unshuffledContinueItems;
    NSMutableArray<NSString *> *_shuffledOrderKeys;
    NSMutableArray<NSString *> *_customOrderedKeys;
    NSMutableArray<NSString *> *_customUserQueueOrderKeys;
    NSMutableArray<SGRQueueItem *> *_optimisticUserQueuedItems;
    BOOL _userQueueCleared;

    SGRQueueItem *_nowPlayingItem;
    NSString *_activeContextURI;
    NSString *_loadingContextURI;
    NSString *_resolvedContextTitle;
    NSArray<SGRContextTrackEntry *> *_contextEntries;
    NSMutableDictionary<NSString *, SGRResolvedTrackMeta *> *_metadataCache;
    NSMutableSet<NSString *> *_inFlightMetadataURIs;
    NSMutableSet<NSString *> *_deletedKeys;
    NSMutableSet<NSString *> *_deletedAutoplayKeys;
    NSMutableDictionary<NSString *, NSNumber *> *_savedStateByURI;
    NSMutableDictionary<NSString *, NSNumber *> *_optimisticSavedUntilByURI;
    NSMutableSet<NSString *> *_checkingSavedURIs;

    SPTPlayerState *_uncappedState;
    NSString *_lastUncappedFetchKey;

    BOOL _contextEntriesComplete;
    NSUInteger _metadataRevision;
    NSSet<NSString *> *_lastAutoplayFutureURIs;
    BOOL _isShuffling;
    BOOL _hasOptimisticShuffle;
    BOOL _optimisticShuffleValue;
    CFTimeInterval _optimisticShuffleUntil;
    CFTimeInterval _optimisticRepeatOffUntil;
    BOOL _lastIsPaused;

    NSMutableArray<SGRQueueItem *> *_cachedAutoplayItems;
    NSString *_autoplaySeedKey;
    NSString *_loadingAutoplaySeedKey;
    NSString *_loadedAutoplaySeedKey;
    CFTimeInterval _autoplayFetchStartedAt;
    CFTimeInterval _lastAutoplayEmptyFetchAt;
    NSMutableSet<NSString *> *_injectedAutoplayUIDs;
    NSMutableDictionary<NSString *, NSString *> *_injectedKeyByUID;
    NSMutableSet<NSString *> *_pendingInjectedAutoplayURIs;
    NSSet<NSString *> *_pendingPreExistingUIDs;
    NSString *_pendingInjectedAutoplaySeedKey;
    CFTimeInterval _pendingInjectedAutoplayUntil;
    NSMutableSet<NSString *> *_playedAutoplayKeys;
    BOOL _hasRemainingContextTracks;
    BOOL _autoplayCoreSyncInFlight;
    CFTimeInterval _autoplayCoreSyncStartedAt;
    BOOL _autoplayCoreStripInFlight;
    CFTimeInterval _autoplayCoreStripStartedAt;
    BOOL _autoplayStripNeedsRerun;
    BOOL _autoplaySkipPending;
    CFTimeInterval _autoplaySkipStartedAt;
    BOOL _bypassAutoplaySkipIntercept;
    atomic_bool _lastObservedAutoplay;
    id _defaultsObserver;
}

+ (instancetype)shared {
    static SGRQueueSession *session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        session = [[SGRQueueSession alloc] init];
    });
    return session;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _historyItems = [NSMutableArray array];
    _previousContextItems = [NSMutableArray array];
    _userQueuedItems = [NSMutableArray array];
    _continuePlayingItems = [NSMutableArray array];
    _unshuffledContinueItems = [NSMutableArray array];
    _shuffledOrderKeys = [NSMutableArray array];
    _customOrderedKeys = [NSMutableArray array];
    _customUserQueueOrderKeys = [NSMutableArray array];
    _optimisticUserQueuedItems = [NSMutableArray array];
    _metadataCache = [NSMutableDictionary dictionary];
    _inFlightMetadataURIs = [NSMutableSet set];
    _deletedKeys = [NSMutableSet set];
    _deletedAutoplayKeys = [NSMutableSet set];
    _savedStateByURI = [NSMutableDictionary dictionary];
    _optimisticSavedUntilByURI = [NSMutableDictionary dictionary];
    _checkingSavedURIs = [NSMutableSet set];
    _cachedAutoplayItems = [NSMutableArray array];
    _injectedAutoplayUIDs = [NSMutableSet set];
    _injectedKeyByUID = [NSMutableDictionary dictionary];
    _pendingInjectedAutoplayURIs = [NSMutableSet set];
    _playedAutoplayKeys = [NSMutableSet set];
    atomic_init(&_lastObservedAutoplay, SGFlag(SGRKeyQueueAutoplay, YES));

    SGAddPlayerStateObserver(self);
    __weak typeof(self) weakSelf = self;
    _defaultsObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                                       object:nil
                                                                        queue:nil
                                                                   usingBlock:^(__unused NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        BOOL cur = SGFlag(SGRKeyQueueAutoplay, YES);
        if (cur == atomic_load(&s->_lastObservedAutoplay)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (SGFlag(SGRKeyQueueAutoplay, YES) != atomic_load(&s->_lastObservedAutoplay)) {
                [s refreshForAutoplaySettingChange];
            }
        });
    }];
    SPTPlayerState *initial = SGPlayerState();
    if (initial) [self ingestPlayerState:initial];
    return self;
}

- (void)dealloc {
    if (_defaultsObserver) [NSNotificationCenter.defaultCenter removeObserver:_defaultsObserver];
}

- (NSArray<SGRQueueItem *> *)historyItems {
    if (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks) {
        return [_previousContextItems copy];
    }
    return [_historyItems copy];
}

- (NSArray<SGRQueueItem *> *)userQueuedItems {
    return [_userQueuedItems copy];
}

- (NSArray<SGRQueueItem *> *)continuePlayingItems {
    return [_continuePlayingItems copy];
}

- (SGRQueueItem *)nowPlayingItem {
    return _nowPlayingItem;
}

- (BOOL)isShuffling {
    return _isShuffling;
}

- (NSUInteger)metadataRevision {
    return _metadataRevision;
}

- (NSString *)activeContextURI {
    return _activeContextURI ?: @"";
}

- (NSString *)contextSubtitle {
    SPTPlayerState *state = SGPlayerState() ?: _uncappedState;
    SPTPlayerTrack *np = state.track;
    NSDictionary *trackMeta = ([np respondsToSelector:@selector(metadata)] && [np.metadata isKindOfClass:NSDictionary.class]) ? np.metadata : nil;
    NSDictionary *ctxMeta = ([state respondsToSelector:@selector(contextMetadata)] && [state.contextMetadata isKindOfClass:NSDictionary.class]) ? state.contextMetadata : nil;
    NSDictionary *pageMeta = ([state respondsToSelector:@selector(pageMetadata)] && [state.pageMetadata isKindOfClass:NSDictionary.class]) ? state.pageMetadata : nil;

    // 1. Live context title displayed at the top of Now Playing (HeaderElementsUnit)
    NSString *desc = SGRPlayerHeaderContextTitle();

    // 2. SPTPlayerState contextMetadata / pageMetadata / track.metadata context_description
    if (!desc.length && [ctxMeta[@"context_description"] isKindOfClass:NSString.class]) {
        desc = ctxMeta[@"context_description"];
    }
    if (!desc.length && [pageMeta[@"context_description"] isKindOfClass:NSString.class]) {
        desc = pageMeta[@"context_description"];
    }
    if (!desc.length && [pageMeta[@"page_title"] isKindOfClass:NSString.class]) {
        desc = pageMeta[@"page_title"];
    }
    if (!desc.length && [trackMeta[@"context_description"] isKindOfClass:NSString.class]) {
        desc = trackMeta[@"context_description"];
    }

    // 3. spclient context-resolve metadata.context_description
    if (!desc.length && _resolvedContextTitle.length) {
        desc = _resolvedContextTitle;
    }

    // 4. Context-URI-aware fallback (only use albumTitle when actually playing from an album context!)
    NSString *ctxURI = _activeContextURI ?: @"";
    if (!desc.length) {
        if ([ctxURI containsString:@":collection"]) {
            desc = SGL(@"Liked Songs");
        } else if ([ctxURI hasPrefix:@"spotify:album:"]) {
            desc = [trackMeta[@"album_title"] isKindOfClass:NSString.class] ? trackMeta[@"album_title"] : @"";
            if (!desc.length) desc = _nowPlayingItem.albumTitle ?: @"";
        } else if ([ctxURI hasPrefix:@"spotify:artist:"]) {
            desc = _nowPlayingItem.artist ?: @"";
        } else if ([ctxURI hasPrefix:@"spotify:station:"] || [ctxURI containsString:@":radio:"]) {
            desc = _nowPlayingItem.title.length ? [NSString stringWithFormat:SGL(@"%@ Radio"), _nowPlayingItem.title] : SGL(@"Radio");
        } else if ([ctxURI hasPrefix:@"spotify:search"] || [ctxURI containsString:@":search"]) {
            desc = SGL(@"Search");
        }
    }

    desc = [desc stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([desc caseInsensitiveCompare:@"Collection"] == NSOrderedSame) {
        desc = SGL(@"Liked Songs");
    }
    NSRange fromPrefix = [desc rangeOfString:@"From " options:NSCaseInsensitiveSearch | NSAnchoredSearch];
    if (fromPrefix.location != NSNotFound && desc.length > fromPrefix.length) {
        desc = [[desc substringFromIndex:fromPrefix.length] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if ([desc hasSuffix:@"."] && desc.length > 1) {
        desc = [desc substringToIndex:desc.length - 1];
    }
    if (desc.length > 0) {
        return [NSString stringWithFormat:SGL(@"From %@"), desc];
    }
    return _nowPlayingItem.isAutoplay ? SGL(@"AutoPlay") : @"";
}

- (NSNumber *)liveCollectionSavedStateForURI:(NSString *)uri {
    if (!uri.length) return nil;
    SPTPlayerState *state = SGPlayerState();
    if (state.track && [SGURIString(state.track.URI) isEqualToString:uri]) {
        NSDictionary *meta = ([state.track respondsToSelector:@selector(metadata)] && [state.track.metadata isKindOfClass:NSDictionary.class]) ? state.track.metadata : nil;
        id raw = meta[@"collection.in_collection"];
        if ([raw isKindOfClass:NSString.class]) {
            NSString *rawStr = (NSString *)raw;
            if ([rawStr isEqualToString:@"true"] || [rawStr isEqualToString:@"1"]) return @YES;
            if ([rawStr isEqualToString:@"false"] || [rawStr isEqualToString:@"0"]) return @NO;
        } else if ([raw isKindOfClass:NSNumber.class]) {
            return @([(NSNumber *)raw boolValue]);
        }
    }
    return nil;
}

- (SGRResolvedTrackMeta *)resolvedMetadataForURI:(NSString *)uri {
    if (!uri.length) return nil;
    return _metadataCache[uri];
}

- (BOOL)hasOptimisticSavedStateForURI:(NSString *)uri {
    if (!uri.length) return NO;
    NSNumber *optUntil = _optimisticSavedUntilByURI[uri];
    return (optUntil && CACurrentMediaTime() < optUntil.doubleValue);
}

- (BOOL)isTrackSaved:(NSString *)uri {
    if (!uri.length) return NO;
    NSNumber *optUntil = _optimisticSavedUntilByURI[uri];
    if (optUntil && CACurrentMediaTime() < optUntil.doubleValue) {
        return _savedStateByURI[uri].boolValue;
    }
    NSNumber *liveSaved = [self liveCollectionSavedStateForURI:uri];
    if (liveSaved) {
        _savedStateByURI[uri] = liveSaved;
        return liveSaved.boolValue;
    }
    NSNumber *cached = _savedStateByURI[uri];
    if (cached) return cached.boolValue;
    [self querySavedIfNeededForURI:uri];
    return NO;
}

- (void)refreshSavedStateForURI:(NSString *)uri {
    if (!uri.length || ![uri hasPrefix:@"spotify:track:"] || [_checkingSavedURIs containsObject:uri]) return;
    NSNumber *optUntil = _optimisticSavedUntilByURI[uri];
    if (optUntil && CACurrentMediaTime() < optUntil.doubleValue) return;
    NSURL *url = [NSURL URLWithString:uri];
    if (!url) return;
    [_checkingSavedURIs addObject:uri];
    __weak typeof(self) weakSelf = self;
    SGRCollectionCheckSaved(url, ^(BOOL known, BOOL saved) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s->_checkingSavedURIs removeObject:uri];
        if (!known) return;
        NSNumber *curOpt = s->_optimisticSavedUntilByURI[uri];
        if (curOpt && CACurrentMediaTime() < curOpt.doubleValue) return;
        NSNumber *prev = s->_savedStateByURI[uri];
        s->_savedStateByURI[uri] = @(saved);
        if (!prev || prev.boolValue != saved) {
            [s notifyObservers];
        }
    });
}

- (void)querySavedIfNeededForURI:(NSString *)uri {
    if (!uri.length || _savedStateByURI[uri]) return;
    [self refreshSavedStateForURI:uri];
}

- (void)setTrackURI:(NSString *)uri saved:(BOOL)saved {
    if (!uri.length) return;
    NSURL *url = [NSURL URLWithString:uri];
    if (!url) return;
    _savedStateByURI[uri] = @(saved);
    _optimisticSavedUntilByURI[uri] = @(CACurrentMediaTime() + 2.0);
    if (saved) {
        SGRCollectionAddURL(url, YES);
    } else {
        SGRCollectionRemoveURL(url, YES);
    }
    [self notifyObservers];
}

- (void)clearHistory {
    [_historyItems removeAllObjects];
    [self notifyObservers];
}

- (SPTPlayerTrack *)liveReverseTrackForItem:(SGRQueueItem *)item state:(SPTPlayerState *)state {
    if (!item.uri.length) return nil;
    NSString *curURI = SGURIString(state.track.URI);
    if (!curURI.length) curURI = _nowPlayingItem.uri;
    NSArray *stateRev = (state && [state respondsToSelector:@selector(reverse)] && [state.reverse isKindOfClass:NSArray.class]) ? state.reverse : @[];
    NSArray *uncappedRev = (_uncappedState && curURI.length &&
                            [SGURIString(_uncappedState.track.URI) isEqualToString:curURI] &&
                            [_uncappedState respondsToSelector:@selector(reverse)] &&
                            [_uncappedState.reverse isKindOfClass:NSArray.class])
                           ? _uncappedState.reverse : @[];
    NSArray *lists[2] = { stateRev, uncappedRev };
    if (item.uid.length) {
        for (NSUInteger li = 0; li < 2; li++) {
            for (id cand in lists[li]) {
                if ([cand respondsToSelector:@selector(URI)] && [cand respondsToSelector:@selector(UID)] &&
                    [((SPTPlayerTrack *)cand).UID isEqualToString:item.uid] &&
                    [SGURIString(((SPTPlayerTrack *)cand).URI) isEqualToString:item.uri]) {
                    return (SPTPlayerTrack *)cand;
                }
            }
        }
    }
    for (NSUInteger li = 0; li < 2; li++) {
        for (id cand in lists[li]) {
            if ([cand respondsToSelector:@selector(URI)] && [SGURIString(((SPTPlayerTrack *)cand).URI) isEqualToString:item.uri]) {
                return (SPTPlayerTrack *)cand;
            }
        }
    }
    return nil;
}

- (void)clearUserQueue {
    for (SGRQueueItem *it in _userQueuedItems) {
        if (it.key.length) [_deletedKeys addObject:it.key];
    }
    _userQueueCleared = YES;
    [_userQueuedItems removeAllObjects];
    [_customUserQueueOrderKeys removeAllObjects];
    [_optimisticUserQueuedItems removeAllObjects];
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

static void SGRMarkItemDeleted(SGRQueueItem *it, NSMutableSet<NSString *> *deletedKeys) {
    if (!it || !deletedKeys) return;
    if (it.uid.length && it.uri.length) {
        [deletedKeys addObject:[NSString stringWithFormat:@"%@|%@", it.uri, it.uid]];
        if (it.isUserQueued || it.isAutoplay) {
            [deletedKeys addObject:[NSString stringWithFormat:@"uq|%@|%@", it.uri, it.uid]];
        }
    }
    if (it.playerTrack) {
        NSString *ptKey = SGRQueueKeyForPlayerTrack(it.playerTrack, 0);
        if (ptKey.length) [deletedKeys addObject:ptKey];
    }
}

static void SGRRemoveItemWithKeyFromArray(NSMutableArray<SGRQueueItem *> *array, NSString *key) {
    for (NSUInteger i = 0; i < array.count; i++) {
        if ([array[i].key isEqualToString:key]) {
            [array removeObjectAtIndex:i];
            return;
        }
    }
}

- (void)deleteUserQueuedItemWithKey:(NSString *)key {
    if (!key.length) return;
    [_deletedKeys addObject:key];
    for (SGRQueueItem *it in _userQueuedItems) {
        if ([it.key isEqualToString:key]) {
            SGRMarkItemDeleted(it, _deletedKeys);
            break;
        }
    }
    [_customUserQueueOrderKeys removeObject:key];
    SGRRemoveItemWithKeyFromArray(_userQueuedItems, key);
    SGRRemoveItemWithKeyFromArray(_optimisticUserQueuedItems, key);
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

- (void)moveUserQueuedItemFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx {
    if (fromIdx >= _userQueuedItems.count || toIdx >= _userQueuedItems.count || fromIdx == toIdx) return;
    SGRQueueItem *moved = _userQueuedItems[fromIdx];
    [_userQueuedItems removeObjectAtIndex:fromIdx];
    [_userQueuedItems insertObject:moved atIndex:toIdx];

    [_customUserQueueOrderKeys removeAllObjects];
    for (SGRQueueItem *it in _userQueuedItems) {
        if (it.key.length) [_customUserQueueOrderKeys addObject:it.key];
    }
}

static void SGRApplyCustomKeyOrder(NSMutableArray<SGRQueueItem *> *items, NSArray<NSString *> *orderedKeys) {
    if (orderedKeys.count == 0 || items.count <= 1) return;
    NSMutableDictionary<NSString *, SGRQueueItem *> *byKey = [NSMutableDictionary dictionaryWithCapacity:items.count];
    for (SGRQueueItem *it in items) {
        if (it.key.length) byKey[it.key] = it;
    }
    NSMutableArray<SGRQueueItem *> *reordered = [NSMutableArray arrayWithCapacity:items.count];
    NSMutableSet<NSString *> *placed = [NSMutableSet setWithCapacity:items.count];
    for (NSString *k in orderedKeys) {
        SGRQueueItem *it = byKey[k];
        if (it && ![placed containsObject:k]) {
            [placed addObject:k];
            [reordered addObject:it];
        }
    }
    for (SGRQueueItem *it in items) {
        if (!it.key.length) {
            [reordered addObject:it];
        } else if (![placed containsObject:it.key]) {
            [placed addObject:it.key];
            [reordered addObject:it];
        }
    }
    [items setArray:reordered];
}

- (void)optimisticallyInsertUserQueuedItem:(SGRQueueItem *)item playNext:(BOOL)playNext {
    if (!item.uri.length) return;
    _userQueueCleared = NO;
    static NSUInteger sOptSeq = 0;
    sOptSeq++;
    SGRQueueItem *copy = [[SGRQueueItem alloc] init];
    copy.uri = item.uri;
    copy.uid = [NSString stringWithFormat:@"opt_%lu_%lu", (unsigned long)(CACurrentMediaTime() * 1000.0), (unsigned long)sOptSeq];
    copy.key = [NSString stringWithFormat:@"uq|%@|%@", copy.uri, copy.uid];
    copy.title = item.title;
    copy.artist = item.artist;
    copy.albumTitle = item.albumTitle;
    copy.albumURI = item.albumURI;
    copy.artistURI = item.artistURI;
    copy.episodeDescription = item.episodeDescription;
    copy.publishDate = item.publishDate;
    copy.publishDateHasTime = item.publishDateHasTime;
    copy.isExplicit = item.isExplicit;
    copy.artworkURL = item.artworkURL;
    copy.isUserQueued = YES;
    copy.isAutoplay = NO;
    copy.optimisticPlayNext = playNext;
    copy.optimisticUntil = CACurrentMediaTime() + 2.0;
    copy.playerTrack = item.playerTrack;

    if (playNext) {
        [_optimisticUserQueuedItems insertObject:copy atIndex:0];
        [_userQueuedItems insertObject:copy atIndex:0];
    } else {
        [_optimisticUserQueuedItems addObject:copy];
        [_userQueuedItems addObject:copy];
    }
    [self notifyObservers];
}

- (void)deleteContinuePlayingItemWithKey:(NSString *)key {
    if (!key.length) return;
    [_deletedKeys addObject:key];
    BOOL deletedAutoplay = [key hasPrefix:@"ap|"];
    for (SGRQueueItem *it in _continuePlayingItems) {
        if ([it.key isEqualToString:key]) {
            SGRMarkItemDeleted(it, _deletedKeys);
            if (it.isAutoplay) {
                deletedAutoplay = YES;
                SGRMarkItemDeleted(it, _deletedAutoplayKeys);
            }
            break;
        }
    }
    if (deletedAutoplay) [_deletedAutoplayKeys addObject:key];
    [_shuffledOrderKeys removeObject:key];
    [_customOrderedKeys removeObject:key];
    SGRRemoveItemWithKeyFromArray(_continuePlayingItems, key);
    SGRRemoveItemWithKeyFromArray(_unshuffledContinueItems, key);
    SGRRemoveItemWithKeyFromArray(_cachedAutoplayItems, key);
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

- (void)deleteItemsWithKeys:(NSSet<NSString *> *)keys {
    if (!keys.count) return;
    for (NSString *key in keys) {
        if (!key.length) continue;
        [_deletedKeys addObject:key];
        for (SGRQueueItem *it in _userQueuedItems) {
            if ([it.key isEqualToString:key]) {
                SGRMarkItemDeleted(it, _deletedKeys);
                break;
            }
        }
        BOOL deletedAutoplay = [key hasPrefix:@"ap|"];
        for (SGRQueueItem *it in _continuePlayingItems) {
            if ([it.key isEqualToString:key]) {
                SGRMarkItemDeleted(it, _deletedKeys);
                if (it.isAutoplay) {
                    deletedAutoplay = YES;
                    SGRMarkItemDeleted(it, _deletedAutoplayKeys);
                }
                break;
            }
        }
        if (deletedAutoplay) [_deletedAutoplayKeys addObject:key];
        [_customUserQueueOrderKeys removeObject:key];
        [_shuffledOrderKeys removeObject:key];
        [_customOrderedKeys removeObject:key];
        SGRRemoveItemWithKeyFromArray(_userQueuedItems, key);
        SGRRemoveItemWithKeyFromArray(_optimisticUserQueuedItems, key);
        SGRRemoveItemWithKeyFromArray(_continuePlayingItems, key);
        SGRRemoveItemWithKeyFromArray(_unshuffledContinueItems, key);
        SGRRemoveItemWithKeyFromArray(_cachedAutoplayItems, key);
    }
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

- (void)moveItemsUpWithKeys:(NSSet<NSString *> *)keys {
    if (!keys.count) return;
    BOOL mutated = NO;
    if (_userQueuedItems.count > 1) {
        NSMutableArray<SGRQueueItem *> *sel = [NSMutableArray array];
        NSMutableArray<SGRQueueItem *> *rem = [NSMutableArray array];
        for (SGRQueueItem *it in _userQueuedItems) {
            if ([keys containsObject:it.key]) [sel addObject:it];
            else [rem addObject:it];
        }
        if (sel.count > 0 && rem.count > 0) {
            [_userQueuedItems removeAllObjects];
            [_userQueuedItems addObjectsFromArray:sel];
            [_userQueuedItems addObjectsFromArray:rem];
            [_customUserQueueOrderKeys removeAllObjects];
            for (SGRQueueItem *it in _userQueuedItems) if (it.key.length) [_customUserQueueOrderKeys addObject:it.key];
            mutated = YES;
        }
    }
    if (_continuePlayingItems.count > 1) {
        NSMutableArray<SGRQueueItem *> *ctxSel = [NSMutableArray array];
        NSMutableArray<SGRQueueItem *> *ctxRem = [NSMutableArray array];
        NSMutableArray<SGRQueueItem *> *apSel = [NSMutableArray array];
        NSMutableArray<SGRQueueItem *> *apRem = [NSMutableArray array];
        for (SGRQueueItem *it in _continuePlayingItems) {
            if (it.isAutoplay) {
                if ([keys containsObject:it.key]) [apSel addObject:it];
                else [apRem addObject:it];
            } else {
                if ([keys containsObject:it.key]) [ctxSel addObject:it];
                else [ctxRem addObject:it];
            }
        }
        BOOL ctxChanged = (ctxSel.count > 0 && ctxRem.count > 0);
        BOOL apChanged = (apSel.count > 0 && apRem.count > 0);
        if (ctxChanged || apChanged) {
            [_continuePlayingItems removeAllObjects];
            [_continuePlayingItems addObjectsFromArray:ctxSel];
            [_continuePlayingItems addObjectsFromArray:ctxRem];
            [_continuePlayingItems addObjectsFromArray:apSel];
            [_continuePlayingItems addObjectsFromArray:apRem];
            [_customOrderedKeys removeAllObjects];
            for (SGRQueueItem *it in _continuePlayingItems) if (it.key.length) [_customOrderedKeys addObject:it.key];
            if (_isShuffling) [_shuffledOrderKeys setArray:_customOrderedKeys];
            mutated = YES;
        }
    }
    if (mutated) {
        [self syncMutationsToSpotifyQueue];
        [self notifyObservers];
    }
}

- (void)clearContinuePlaying {
    for (SGRQueueItem *it in _continuePlayingItems) {
        if (it.key.length) {
            [_deletedKeys addObject:it.key];
            if (it.isAutoplay) [_deletedAutoplayKeys addObject:it.key];
        }
        SGRMarkItemDeleted(it, _deletedKeys);
        if (it.isAutoplay) SGRMarkItemDeleted(it, _deletedAutoplayKeys);
    }
    for (SGRQueueItem *ap in _cachedAutoplayItems) {
        if (ap.key.length) {
            [_deletedKeys addObject:ap.key];
            [_deletedAutoplayKeys addObject:ap.key];
        }
        SGRMarkItemDeleted(ap, _deletedKeys);
        SGRMarkItemDeleted(ap, _deletedAutoplayKeys);
    }
    [_cachedAutoplayItems removeAllObjects];
    [_continuePlayingItems removeAllObjects];
    [_customOrderedKeys removeAllObjects];
    [_shuffledOrderKeys removeAllObjects];
    [_unshuffledContinueItems removeAllObjects];
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

- (void)clearAllUpcoming {
    for (SGRQueueItem *it in _userQueuedItems) {
        if (it.key.length) [_deletedKeys addObject:it.key];
        SGRMarkItemDeleted(it, _deletedKeys);
    }
    _userQueueCleared = YES;
    [_userQueuedItems removeAllObjects];
    [_customUserQueueOrderKeys removeAllObjects];
    [_optimisticUserQueuedItems removeAllObjects];
    [self clearContinuePlaying];
}

- (void)moveContinuePlayingItemFromIndex:(NSUInteger)fromIdx toIndex:(NSUInteger)toIdx {
    if (fromIdx >= _continuePlayingItems.count || toIdx >= _continuePlayingItems.count || fromIdx == toIdx) return;
    SGRQueueItem *moved = _continuePlayingItems[fromIdx];
    [_continuePlayingItems removeObjectAtIndex:fromIdx];
    [_continuePlayingItems insertObject:moved atIndex:toIdx];

    [_customOrderedKeys removeAllObjects];
    for (SGRQueueItem *it in _continuePlayingItems) {
        if (it.key.length) [_customOrderedKeys addObject:it.key];
    }
    if (_isShuffling) {
        [_shuffledOrderKeys setArray:_customOrderedKeys];
    }
}

- (void)commitContinuePlayingReorder {
    [self syncMutationsToSpotifyQueue];
    [self notifyObservers];
}

- (void)syncMutationsToSpotifyQueue {
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    if (!SGRPlayerSupportsSetQueue(player)) return;

    NSArray<SGRQueueItem *> *desiredUser = [_userQueuedItems copy];
    NSArray<SGRQueueItem *> *desiredContinue = [_continuePlayingItems copy];
    NSArray<SGRQueueItem *> *desiredItems = [desiredUser arrayByAddingObjectsFromArray:desiredContinue];
    NSSet<NSString *> *deleted = [_deletedKeys copy];
    NSSet<NSString *> *injectedUIDs = [_injectedAutoplayUIDs copy];
    NSDictionary<NSString *, NSString *> *injectedKeyMap = [_injectedKeyByUID copy];
    BOOL clearedUserQueue = _userQueueCleared;
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)]) return;
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : nil;
            if (!origNext.count) return;

            NSMutableDictionary<NSString *, SPTPlayerTrack *> *byUID = [NSMutableDictionary dictionaryWithCapacity:origNext.count];
            NSMutableDictionary<NSString *, NSMutableArray<SPTPlayerTrack *> *> *byURI = [NSMutableDictionary dictionaryWithCapacity:origNext.count];
            NSMutableSet<NSValue *> *effUserQueuedPtrs = [NSMutableSet setWithCapacity:origNext.count];
            NSMutableArray<SPTPlayerTrack *> *delimiterTail = [NSMutableArray array];
            BOOL pastDelimiter = NO;

            NSUInteger occ = 0;
            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                if (SGRIsDelimiterTrack(t)) {
                    pastDelimiter = YES;
                    [delimiterTail addObject:t];
                    continue;
                }
                if (pastDelimiter) {
                    [delimiterTail addObject:t];
                    continue;
                }
                NSString *u = SGURIString(t.URI);
                if (!u.length) continue;
                NSString *uid = SGRTrackUID(t);
                BOOL isInjectedAuto = (uid.length > 0 && [injectedUIDs containsObject:uid]);
                BOOL isTrackUserQueued = (SGRIsUserQueuedTrack(t) && !isInjectedAuto);
                NSString *key = SGRQueueKeyForPlayerTrack(t, occ++);
                NSString *plainUIDKey = uid.length ? [NSString stringWithFormat:@"%@|%@", u, uid] : nil;
                NSString *mappedKey = uid.length ? injectedKeyMap[uid] : nil;
                if ([deleted containsObject:key] ||
                    (plainUIDKey && [deleted containsObject:plainUIDKey]) ||
                    (mappedKey && [deleted containsObject:mappedKey])) continue;
                if (clearedUserQueue && isTrackUserQueued) continue;
                if (isTrackUserQueued) [effUserQueuedPtrs addObject:[NSValue valueWithNonretainedObject:t]];
                if (uid.length && !byUID[uid]) byUID[uid] = t;
                NSMutableArray<SPTPlayerTrack *> *bucket = byURI[u];
                if (!bucket) byURI[u] = bucket = [NSMutableArray array];
                [bucket addObject:t];
            }

            NSMutableArray<SPTPlayerTrack *> *rebuilt = [NSMutableArray arrayWithCapacity:origNext.count];
            NSMutableSet<NSValue *> *usedPtrs = [NSMutableSet setWithCapacity:origNext.count];

            for (SGRQueueItem *item in desiredItems) {
                SPTPlayerTrack *matched = nil;
                NSValue *matchedPtr = nil;
                if (item.uid.length && byUID[item.uid]) {
                    SPTPlayerTrack *cand = byUID[item.uid];
                    NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                    if (![usedPtrs containsObject:ptr]) {
                        matched = cand;
                        matchedPtr = ptr;
                    }
                }
                if (!matched && item.uri.length) {
                    NSArray<SPTPlayerTrack *> *cands = byURI[item.uri];
                    SPTPlayerTrack *fallbackCand = nil;
                    NSValue *fallbackPtr = nil;
                    for (SPTPlayerTrack *cand in cands) {
                        NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                        if ([usedPtrs containsObject:ptr]) continue;
                        if ([effUserQueuedPtrs containsObject:ptr] == item.isUserQueued) {
                            matched = cand;
                            matchedPtr = ptr;
                            break;
                        }
                        if (!fallbackCand) {
                            fallbackCand = cand;
                            fallbackPtr = ptr;
                        }
                    }
                    if (!matched && fallbackCand) {
                        matched = fallbackCand;
                        matchedPtr = fallbackPtr;
                    }
                }
                if (matched) {
                    [usedPtrs addObject:matchedPtr];
                    [rebuilt addObject:matched];
                }
            }
            if (delimiterTail.count > 0) {
                [rebuilt addObjectsFromArray:delimiterTail];
            }

            BOOL unchanged = (rebuilt.count == origNext.count);
            if (unchanged) {
                for (NSUInteger i = 0; i < rebuilt.count; i++) {
                    if (rebuilt[i] != origNext[i]) {
                        unchanged = NO;
                        break;
                    }
                }
            }
            if (unchanged) return;

            @try {
                if (SGRApplyPlayerQueueNextTracks(player, queue, rebuilt)) {
                    __strong typeof(weakSelf) s = weakSelf;
                    if (s) [s invalidateUncappedStateAndRefetch];
                }
            } @catch (__unused NSException *e) {}
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {}
}

- (void)invalidateUncappedStateAndRefetch {
    _lastUncappedFetchKey = nil;
    SPTPlayerState *st = SGPlayerState();
    if (st) [self requestUncappedStateForState:st];
}

- (BOOL)hasInjectedAutoplayInCore {
    if (_injectedAutoplayUIDs.count == 0) return NO;
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    NSArray *fut = (st && [st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    for (id obj in fut) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(t)) break;
        NSString *uid = SGRTrackUID(t);
        if (uid.length && [_injectedAutoplayUIDs containsObject:uid]) return YES;
    }
    return NO;
}

- (BOOL)isAutoplayAllowedForState:(SPTPlayerState *)state {
    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL podcastMode = SGRIsPodcastState(state, _nowPlayingItem, _activeContextURI);
    BOOL optRepOff = [self isOptimisticRepeatOffForState:state];
    BOOL repeatingTrack = (!optRepOff && state.options) ? state.options.repeatingTrack : NO;
    BOOL repeatingContext = (!optRepOff && state.options) ? state.options.repeatingContext : NO;
    return (autoplayOn && !podcastMode && !repeatingTrack && (!repeatingContext || SGRIsNonContextURI(_activeContextURI)));
}

- (BOOL)isOptimisticRepeatOffForState:(SPTPlayerState *)state {
    if (_optimisticRepeatOffUntil <= 0.0) return NO;
    BOOL repTrack = state.options ? state.options.repeatingTrack : NO;
    BOOL repCtx = state.options ? state.options.repeatingContext : NO;
    if ((!repTrack && !repCtx) || CACurrentMediaTime() >= _optimisticRepeatOffUntil) {
        _optimisticRepeatOffUntil = 0.0;
        return NO;
    }
    return YES;
}

- (void)refreshForAutoplaySettingChange {
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    atomic_store(&_lastObservedAutoplay, autoplayOn);
    if (autoplayOn) {
        // Explicit ON: clear previously cleared/deleted autoplay keys and empty-fetch cooldown so tracks appear.
        if (_deletedAutoplayKeys.count > 0) {
            for (NSString *k in _deletedAutoplayKeys) [_deletedKeys removeObject:k];
            [_deletedAutoplayKeys removeAllObjects];
        }
        NSMutableArray<NSString *> *staleAutoKeys = [NSMutableArray array];
        for (NSString *k in _deletedKeys) {
            if ([k hasPrefix:@"ap|"]) [staleAutoKeys addObject:k];
        }
        for (NSString *k in staleAutoKeys) [_deletedKeys removeObject:k];

        _lastAutoplayEmptyFetchAt = 0.0;
        if (_loadingAutoplaySeedKey.length > 0 && (CACurrentMediaTime() - _autoplayFetchStartedAt) >= 8.0) {
            _loadingAutoplaySeedKey = nil;
        }
        BOOL hasUsableCached = NO;
        for (SGRQueueItem *ap in _cachedAutoplayItems) {
            if (!ap.uri.length || !ap.key.length) continue;
            if ([_deletedKeys containsObject:ap.key] || [_playedAutoplayKeys containsObject:ap.key]) continue;
            if (_nowPlayingItem.uri.length && [ap.uri isEqualToString:_nowPlayingItem.uri]) continue;
            if (ap.uid.length && [_deletedKeys containsObject:[NSString stringWithFormat:@"%@|%@", ap.uri, ap.uid]]) continue;
            hasUsableCached = YES;
            break;
        }
        if (!hasUsableCached) {
            [_cachedAutoplayItems removeAllObjects];
            _loadedAutoplaySeedKey = nil;
        }
        if (st.options && (st.options.repeatingTrack || (st.options.repeatingContext && !SGRIsNonContextURI(_activeContextURI)))) {
            _optimisticRepeatOffUntil = CACurrentMediaTime() + 3.5;
            id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
            @try {
                if (st.options.repeatingTrack && [player respondsToSelector:@selector(setRepeatingTrack:)]) {
                    [player setRepeatingTrack:NO];
                }
                if (st.options.repeatingContext && !SGRIsNonContextURI(_activeContextURI) &&
                    [player respondsToSelector:@selector(setRepeatingContext:)]) {
                    [player setRepeatingContext:NO];
                }
            } @catch (__unused NSException *e) {}
        }
    } else {
        [_cachedAutoplayItems removeAllObjects];
        _loadedAutoplaySeedKey = nil;
        _loadingAutoplaySeedKey = nil;
        NSMutableArray<SGRQueueItem *> *keptUQ = [NSMutableArray array];
        for (SGRQueueItem *it in _userQueuedItems) {
            if (!it.isAutoplay && !(it.uid.length && [_injectedAutoplayUIDs containsObject:it.uid])) {
                [keptUQ addObject:it];
            }
        }
        [_userQueuedItems setArray:keptUQ];
        NSMutableArray<SGRQueueItem *> *keptCP = [NSMutableArray array];
        for (SGRQueueItem *it in _continuePlayingItems) {
            if (!it.isAutoplay && !(it.uid.length && [_injectedAutoplayUIDs containsObject:it.uid])) {
                [keptCP addObject:it];
            }
        }
        [_continuePlayingItems setArray:keptCP];
        [self stripInjectedAutoplayFromCoreWithState:st triesLeft:3];
    }
    [self ensureAutoplayTracksIfNeededForState:st];
    [self rebuildContinuePlayingWithState:st shuffleJustTurnedOn:NO];
    [self syncAutoplayToCoreIfNeededWithState:st];
    [self notifyObservers];
    if (autoplayOn && _continuePlayingItems.count == 0) {
        [self invalidateUncappedStateAndRefetch];
    }
}

- (void)setOptimisticShuffle:(BOOL)shuffling {
    _hasOptimisticShuffle = YES;
    _optimisticShuffleValue = shuffling;
    _optimisticShuffleUntil = CACurrentMediaTime() + 1.0;
    [_customOrderedKeys removeAllObjects];
    _lastUncappedFetchKey = nil;
    if (shuffling != _isShuffling) {
        _isShuffling = shuffling;
        if (shuffling) {
            [_shuffledOrderKeys removeAllObjects];
        }
        [self rebuildContinuePlayingWithState:SGPlayerState() shuffleJustTurnedOn:shuffling];
        [self notifyObservers];
    }
}

- (void)updatePlayableAutoplayNextFlag {
    atomic_store_explicit(&sg_hasPlayableAutoplayNext, [self hasPlayableAutoplayNext], memory_order_relaxed);
}

- (void)notifyObservers {
    [self updatePlayableAutoplayNextFlag];
    [NSNotificationCenter.defaultCenter postNotificationName:SGRQueueSessionDidUpdateNotification object:self];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!state) return;
    [self ingestPlayerState:state];
}

- (void)harvestMetadataFromPlayerTrack:(SPTPlayerTrack *)track {
    if (!track || ![track respondsToSelector:@selector(URI)]) return;
    NSString *uri = SGURIString(track.URI);
    if (!uri.length) return;
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *title = [track respondsToSelector:@selector(trackTitle)] ? track.trackTitle : meta[@"title"];
    if (![title isKindOfClass:NSString.class] || !title.length) return;

    SGRResolvedTrackMeta *resolved = _metadataCache[uri] ?: [[SGRResolvedTrackMeta alloc] init];
    resolved.title = title;
    NSString *artists = SGRFormattedArtistsForTrack(track);
    if (artists.length) resolved.artist = artists;
    NSString *album = SGRTrackAlbumTitle(track, meta);
    if (album.length) resolved.albumTitle = album;
    NSString *albURI = SGRTrackAlbumURI(track, meta, nil);
    if (albURI.length) resolved.albumURI = albURI;
    NSString *artURI = SGRTrackArtistURI(track, meta);
    if (artURI.length) resolved.artistURI = artURI;
    NSString *rawDesc = [meta[@"episode_description"] isKindOfClass:NSString.class] ? meta[@"episode_description"]
        : ([meta[@"description"] isKindOfClass:NSString.class] ? meta[@"description"] : nil);
    if (rawDesc.length && !resolved.episodeDescription.length) {
        resolved.episodeDescription = SGRPlainEpisodeDescription(rawDesc);
    }
    BOOL trackExp = SGRIsPlayerTrackExplicit(track);
    if (trackExp || !resolved.fetchedExtended) resolved.isExplicit = trackExp;
    NSURL *art = SGRQueueArtworkURLForTrack(track);
    if (art) resolved.artworkURL = art;
    _metadataCache[uri] = resolved;
}

- (void)harvestMetadataFromTracks:(NSArray *)tracks {
    for (id t in tracks) {
        if ([t respondsToSelector:@selector(URI)]) [self harvestMetadataFromPlayerTrack:(SPTPlayerTrack *)t];
    }
}

- (NSString *)effectiveContextURIForState:(SPTPlayerState *)state {
    NSString *ctx = SGURIString([state respondsToSelector:@selector(contextURI)] ? state.contextURI : nil);
    SPTPlayerTrack *np = state.track;
    NSDictionary *meta = ([np respondsToSelector:@selector(metadata)] && [np.metadata isKindOfClass:NSDictionary.class]) ? np.metadata : nil;
    if (!ctx.length && [meta[@"context_uri"] isKindOfClass:NSString.class]) {
        ctx = meta[@"context_uri"];
    }
    return ctx ?: @"";
}

- (BOOL)isPlayerTrackAutoplay:(SPTPlayerTrack *)track forFuture:(BOOL)isFuture {
    if (!track) return NO;
    NSString *trackUID = SGRTrackUID(track);
    if (trackUID.length && [_injectedAutoplayUIDs containsObject:trackUID]) return YES;
    if ([self isPendingUnclaimedAutoplayTrack:track]) return YES;
    if (SGRIsUserQueuedTrack(track)) return NO;
    if (SGRIsAutoplayTrack(track)) return YES;
    if (SGRTrackProviderLooksAutoplay(track)) return YES;

    NSString *uri = SGURIString([track respondsToSelector:@selector(URI)] ? track.URI : nil);
    NSDictionary *meta = ([track respondsToSelector:@selector(metadata)] && [track.metadata isKindOfClass:NSDictionary.class]) ? track.metadata : nil;
    NSString *trackCtx = [meta[@"context_uri"] isKindOfClass:NSString.class] ? meta[@"context_uri"] : @"";

    // Search / empty / single-track contexts have no natural context queue: every non-user-queued future track
    // is a recommendation/autoplay item, while an incoming NP track is autoplay if previously seen in lookahead.
    if (SGRIsNonContextURI(_activeContextURI) || (trackCtx.length && SGRIsNonContextURI(trackCtx))) {
        if (isFuture) return YES;
        return (uri.length && [_lastAutoplayFutureURIs containsObject:uri]);
    }

    // Context-backed (album, playlist, artist, collection): only infer tail autoplay when all context entries resolved
    if (_contextEntriesComplete && _contextEntries.count > 0) {
        NSString *uid = SGRTrackUID(track);
        for (SGRContextTrackEntry *entry in _contextEntries) {
            if (uid.length && [entry.uid isEqualToString:uid]) return NO;
            if (uri.length && [entry.uri isEqualToString:uri]) return NO;
        }
        return YES; // Not in complete context entries -> tail autoplay track!
    }

    return NO;
}

- (void)requestUncappedStateForState:(SPTPlayerState *)state {
    if (!state.track) return;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    if (![player respondsToSelector:@selector(fetchState:reverseCap:futureCap:on:)]) return;

    NSString *ctxURI = [self effectiveContextURIForState:state];
    NSString *trackURI = SGURIString(state.track.URI) ?: @"";
    if (!trackURI.length) return;
    BOOL shuf = state.options ? state.options.shufflingContext : NO;
    NSArray *rawFuture = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future : @[];
    NSUInteger uqCount = 0;
    for (id obj in rawFuture) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *ft = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(ft)) break;
        if (SGRIsUserQueuedTrack(ft)) uqCount++;
    }
    NSString *firstFut = (rawFuture.count > 0 && [rawFuture[0] respondsToSelector:@selector(URI)]) ? (SGURIString([(SPTPlayerTrack *)rawFuture[0] URI]) ?: @"") : @"";
    NSString *qRev = ([state respondsToSelector:@selector(queueRevision)] && state.queueRevision) ? [NSString stringWithFormat:@"%@", state.queueRevision] : @"";
    NSString *fetchKey = [NSString stringWithFormat:@"%@|%@|%d|%lu|uq:%lu|%@|%@", ctxURI, trackURI, shuf ? 1 : 0, (unsigned long)rawFuture.count, (unsigned long)uqCount, firstFut, qRev];
    if ([fetchKey isEqualToString:_lastUncappedFetchKey]) return;
    _lastUncappedFetchKey = [fetchKey copy];

    __weak typeof(self) weakSelf = self;
    @try {
        [player fetchState:^(SPTPlayerState *full) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || ![full isKindOfClass:NSObject.class] || ![full respondsToSelector:@selector(track)]) return;
            NSString *fullURI = SGURIString(full.track.URI);
            if (!fullURI.length || (s->_nowPlayingItem.uri.length && ![fullURI isEqualToString:s->_nowPlayingItem.uri])) return;

            s->_uncappedState = full;
            [s harvestMetadataFromPlayerTrack:full.track];
            NSArray *rev = ([full respondsToSelector:@selector(reverse)] && [full.reverse isKindOfClass:NSArray.class]) ? full.reverse : @[];
            NSArray *fut = ([full respondsToSelector:@selector(future)] && [full.future isKindOfClass:NSArray.class]) ? full.future : @[];
            [s harvestMetadataFromTracks:rev];
            [s harvestMetadataFromTracks:fut];

            SPTPlayerState *latest = SGPlayerState() ?: full;
            [s ensureAutoplayTracksIfNeededForState:latest];
            [s rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
            [s syncAutoplayToCoreIfNeededWithState:latest];
            [s notifyObservers];
        } reverseCap:80 futureCap:80 on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {}
}

- (void)ingestPlayerState:(SPTPlayerState *)state {
    SPTPlayerTrack *np = state.track;
    NSArray *rawReverse = ([state respondsToSelector:@selector(reverse)] && [state.reverse isKindOfClass:NSArray.class]) ? state.reverse : @[];
    NSArray *rawFuture = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future : @[];

    [self harvestMetadataFromPlayerTrack:np];
    [self harvestMetadataFromTracks:rawReverse];
    [self harvestMetadataFromTracks:rawFuture];

    NSString *ctxURI = [self effectiveContextURIForState:state];
    NSString *prevCtx = _activeContextURI ?: @"";
    BOOL contextChanged = (np != nil && ![prevCtx isEqualToString:ctxURI]);
    if (contextChanged) {
        NSString *npUID = SGRTrackUID(np);
        BOOL keepAutoplayURIs = ((npUID.length && [_injectedAutoplayUIDs containsObject:npUID]) ||
                                 [self isPendingUnclaimedAutoplayTrack:np] ||
                                 SGRIsAutoplayTrack(np));
        _activeContextURI = [ctxURI copy];
        _contextEntries = nil;
        _contextEntriesComplete = NO;
        _loadingContextURI = nil;
        _resolvedContextTitle = nil;
        if (!keepAutoplayURIs) {
            _lastAutoplayFutureURIs = nil;
        }
        _uncappedState = nil;
        _lastUncappedFetchKey = nil;
        [_deletedKeys removeAllObjects];
        [_deletedAutoplayKeys removeAllObjects];
        [_shuffledOrderKeys removeAllObjects];
        [_customOrderedKeys removeAllObjects];
        [_customUserQueueOrderKeys removeAllObjects];
        [_optimisticUserQueuedItems removeAllObjects];
        _userQueueCleared = NO;
        [self resolveContextIfSupported:ctxURI triesLeft:3];
    }

    BOOL reportedShuffle = state.options ? state.options.shufflingContext : NO;
    if (_hasOptimisticShuffle) {
        if (reportedShuffle == _optimisticShuffleValue || CACurrentMediaTime() >= _optimisticShuffleUntil) {
            _hasOptimisticShuffle = NO;
        } else {
            reportedShuffle = _optimisticShuffleValue;
        }
    }
    BOOL shuffleChanged = (reportedShuffle != _isShuffling);
    _isShuffling = reportedShuffle;
    if (shuffleChanged) {
        [_customOrderedKeys removeAllObjects];
        _lastUncappedFetchKey = nil;
        if (!_isShuffling) {
            [_shuffledOrderKeys removeAllObjects];
        }
    }

    BOOL wasPaused = _lastIsPaused;
    _lastIsPaused = state.isPaused;

    SGRQueueItem *incomingNP = [SGRQueueItem itemFromPlayerTrack:np fallbackContextURI:ctxURI occurrence:0];
    if ([self isPlayerTrackAutoplay:np forFuture:NO]) {
        incomingNP.isAutoplay = YES;
        incomingNP.isUserQueued = NO;
        NSString *npUID = incomingNP.uid;
        if (npUID.length && _injectedKeyByUID[npUID]) {
            incomingNP.key = _injectedKeyByUID[npUID];
        }
    }
    [self enrichQueueItem:incomingNP];

    NSString *prevURI = _nowPlayingItem.uri;
    NSString *newURI = incomingNP.uri;
    if (newURI.length) {
        if (!prevURI.length || ![newURI isEqualToString:prevURI]) {
            [self refreshSavedStateForURI:newURI];
        } else {
            [self querySavedIfNeededForURI:newURI];
        }
    }

    // Enforce Autoplay off: when a context finishes and Spotify advances onto an autoplay track, pause.
    if (newURI.length && prevURI.length && ![newURI isEqualToString:prevURI]) {
        BOOL incomingIsAuto = incomingNP.isAutoplay;
        BOOL shouldPauseAutoplay = (!SGFlag(SGRKeyQueueAutoplay, YES) &&
                                    !contextChanged &&
                                    !wasPaused &&
                                    incomingIsAuto &&
                                    !incomingNP.isUserQueued &&
                                    !state.isPaused &&
                                    !SGRIsPodcastState(state, incomingNP, ctxURI));
        if (shouldPauseAutoplay) {
            id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
            if ([player respondsToSelector:@selector(pause:)]) {
                @try { [player pause:nil]; } @catch (__unused NSException *e) {}
            }
        }
    }

    // Update independent chronological History ONLY on genuine played-track transitions.
    if (!prevURI.length && newURI.length) {
        _nowPlayingItem = incomingNP;
    } else if (newURI.length && ![newURI isEqualToString:prevURI]) {
        if (_historyItems.count > 0 && [_historyItems.lastObject.uri isEqualToString:newURI]) {
            // User skipped backward into the most recent History item: pop it
            [_historyItems removeLastObject];
            if (incomingNP.key.length) [_playedAutoplayKeys removeObject:incomingNP.key];
        } else if (_nowPlayingItem && ![_nowPlayingItem.uri hasPrefix:@"spotify:ad:"]) {
            // Track/episode advanced: append previously playing item chronologically
            [_historyItems addObject:_nowPlayingItem];
            if (_historyItems.count > 100) {
                [_historyItems removeObjectsInRange:NSMakeRange(0, _historyItems.count - 100)];
            }
            if (_nowPlayingItem.isAutoplay && _nowPlayingItem.key.length) {
                [_playedAutoplayKeys addObject:_nowPlayingItem.key];
            }
        }
        if (incomingNP.isAutoplay && incomingNP.key.length) {
            [_playedAutoplayKeys addObject:incomingNP.key];
        }
        _nowPlayingItem = incomingNP;
        if (incomingNP.key.length) {
            [_shuffledOrderKeys removeObject:incomingNP.key];
            [_customOrderedKeys removeObject:incomingNP.key];
            [_customUserQueueOrderKeys removeObject:incomingNP.key];
        }
        for (NSUInteger i = 0; i < _optimisticUserQueuedItems.count; i++) {
            if ([_optimisticUserQueuedItems[i].uri isEqualToString:newURI]) {
                [_optimisticUserQueuedItems removeObjectAtIndex:i];
                break;
            }
        }
    } else if (incomingNP) {
        _nowPlayingItem = incomingNP;
    }

    for (SGRQueueItem *h in _historyItems) [self enrichQueueItem:h];

    [self ensureAutoplayTracksIfNeededForState:state];
    [self rebuildContinuePlayingWithState:state shuffleJustTurnedOn:(shuffleChanged && _isShuffling)];
    [self syncAutoplayToCoreIfNeededWithState:state];
    [self requestUncappedStateForState:state];
    [self notifyObservers];
}

- (NSInteger)indexOfItem:(SGRQueueItem *)item inContextEntries:(NSArray<SGRContextTrackEntry *> *)entries {
    if (!item || !entries.count) return NSNotFound;
    if (item.uid.length) {
        for (NSUInteger i = 0; i < entries.count; i++) {
            if ([entries[i].uid isEqualToString:item.uid]) return (NSInteger)i;
        }
    }
    for (NSUInteger i = 0; i < entries.count; i++) {
        if ([entries[i].uri isEqualToString:item.uri]) return (NSInteger)i;
    }
    return NSNotFound;
}

- (SGRQueueItem *)itemFromContextEntry:(SGRContextTrackEntry *)entry index:(NSUInteger)idx {
    return [self itemFromContextEntry:entry index:idx inheritContextAlbum:YES];
}

- (SGRQueueItem *)itemFromContextEntry:(SGRContextTrackEntry *)entry index:(NSUInteger)idx inheritContextAlbum:(BOOL)inheritContextAlbum {
    if (!entry.uri.length) return nil;
    SGRQueueItem *item = [[SGRQueueItem alloc] init];
    item.uri = entry.uri;
    item.uid = entry.uid ?: @"";
    item.key = entry.key;
    if (inheritContextAlbum && [_activeContextURI hasPrefix:@"spotify:album:"]) {
        item.albumURI = _activeContextURI;
    }
    NSDictionary *em = entry.entryMetadata;
    if ([em isKindOfClass:NSDictionary.class]) {
        if ([em[@"title"] isKindOfClass:NSString.class]) item.title = em[@"title"];
        if ([em[@"artist_name"] isKindOfClass:NSString.class]) item.artist = em[@"artist_name"];
        if ([em[@"album_title"] isKindOfClass:NSString.class]) item.albumTitle = em[@"album_title"];
        if ([em[@"album_uri"] isKindOfClass:NSString.class] && !item.albumURI.length) item.albumURI = em[@"album_uri"];
        if ([em[@"artist_uri"] isKindOfClass:NSString.class] && !item.artistURI.length) item.artistURI = em[@"artist_uri"];
        if ([em[@"image_url"] isKindOfClass:NSString.class]) item.artworkURL = SGRNormalizedArtworkURLFromString(em[@"image_url"]);
    }
    [self enrichQueueItem:item];
    if (!item.title.length) {
        item.title = [NSString stringWithFormat:@"Track %lu", (unsigned long)(idx + 1)];
    }
    return item;
}

- (void)enrichQueueItem:(SGRQueueItem *)item {
    if (!item.uri.length) return;
    SGRResolvedTrackMeta *meta = _metadataCache[item.uri];
    if (meta) {
        if (meta.title.length) item.title = meta.title;
        if (meta.artist.length) item.artist = meta.artist;
        if (meta.albumTitle.length) item.albumTitle = meta.albumTitle;
        if (meta.albumURI.length && !item.albumURI.length) item.albumURI = meta.albumURI;
        if (meta.artistURI.length && !item.artistURI.length) item.artistURI = meta.artistURI;
        if (meta.episodeDescription.length) item.episodeDescription = meta.episodeDescription;
        if (meta.publishDate) {
            item.publishDate = meta.publishDate;
            item.publishDateHasTime = meta.publishDateHasTime;
        }
        if (meta.fetchedExtended || meta.isExplicit) item.isExplicit = meta.isExplicit;
        if (meta.artworkURL) item.artworkURL = meta.artworkURL;
    }
    // Same-album fallback so album tracks immediately share cached album artwork & title even before metadata arrives
    if (!item.isAutoplay) {
        if (!item.artworkURL && _nowPlayingItem.artworkURL &&
            ([_activeContextURI hasPrefix:@"spotify:album:"] || (item.albumTitle.length && [item.albumTitle isEqualToString:_nowPlayingItem.albumTitle]))) {
            item.artworkURL = _nowPlayingItem.artworkURL;
        }
        if (!item.albumTitle.length && [_activeContextURI hasPrefix:@"spotify:album:"] && _nowPlayingItem.albumTitle.length) {
            item.albumTitle = _nowPlayingItem.albumTitle;
        }
    }
    if (!item.artist.length) {
        BOOL itemIsEpisode = SGRIsEpisodeURI(item.uri);
        BOOL ctxIsShow = [_activeContextURI hasPrefix:@"spotify:show:"];
        if (item.albumTitle.length) item.artist = item.albumTitle;
        else if (!item.isAutoplay && _resolvedContextTitle.length && (itemIsEpisode == ctxIsShow)) item.artist = _resolvedContextTitle;
        else if (_nowPlayingItem.artist.length && itemIsEpisode && ctxIsShow) {
            item.artist = _nowPlayingItem.artist;
        }
    }
}

- (NSArray *)preferredTrackListForState:(SPTPlayerState *)state isReverse:(BOOL)isReverse {
    SEL sel = isReverse ? @selector(reverse) : @selector(future);
    id rawStateList = [state respondsToSelector:sel] ? (isReverse ? state.reverse : state.future) : nil;
    NSArray *stateList = [rawStateList isKindOfClass:NSArray.class] ? (NSArray *)rawStateList : @[];
    NSArray *uncappedList = nil;
    if (_uncappedState && _nowPlayingItem.uri.length &&
        [SGURIString(_uncappedState.track.URI) isEqualToString:_nowPlayingItem.uri] &&
        [_uncappedState respondsToSelector:sel]) {
        NSArray *cand = isReverse ? _uncappedState.reverse : _uncappedState.future;
        if ([cand isKindOfClass:NSArray.class]) uncappedList = cand;
    }
    if (uncappedList.count <= stateList.count) return stateList;
    if (isReverse) return uncappedList;

    NSString *stFirst = (stateList.count > 0 && [stateList[0] respondsToSelector:@selector(URI)])
        ? SGURIString([(SPTPlayerTrack *)stateList[0] URI]) : nil;
    NSString *unFirst = (uncappedList.count > 0 && [uncappedList[0] respondsToSelector:@selector(URI)])
        ? SGURIString([(SPTPlayerTrack *)uncappedList[0] URI]) : nil;
    return (!stFirst.length || [stFirst isEqualToString:unFirst]) ? uncappedList : stateList;
}

- (void)ingestFutureTracks:(NSArray *)rawFuture
             allowAutoplay:(BOOL)allowAutoplay
            intoUserQueued:(NSMutableArray<SGRQueueItem *> *)userQueued
        liveContextNonAuto:(NSMutableArray<SGRQueueItem *> *)liveContextNonAuto
        liveAutoplayFuture:(NSMutableArray<SGRQueueItem *> *)liveAutoplayFuture
            liveTrackByUID:(NSMutableDictionary<NSString *, SPTPlayerTrack *> *)liveTrackByUID
            liveTrackByURI:(NSMutableDictionary<NSString *, SPTPlayerTrack *> *)liveTrackByURI
        autoplayFutureURIs:(NSMutableSet<NSString *> *)autoplayFutureURIs {
    NSUInteger occ = 0;
    BOOL pastDelimiter = NO;
    for (id obj in rawFuture) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(t)) {
            pastDelimiter = YES;
            continue;
        }
        NSString *rawUID = SGRTrackUID(t);
        BOOL isInjected = (rawUID.length && [_injectedAutoplayUIDs containsObject:rawUID]) ||
                          [self isPendingUnclaimedAutoplayTrack:t];
        BOOL isUQ = (SGRIsUserQueuedTrack(t) && !isInjected);
        // Past spotify:delimiter Spotify may re-list the context for loop/repeat; only track explicit queue or autoplay items there.
        if (pastDelimiter && !isInjected && !isUQ && !SGRIsAutoplayTrack(t)) {
            continue;
        }
        SGRQueueItem *it = [SGRQueueItem itemFromPlayerTrack:t fallbackContextURI:_activeContextURI occurrence:occ++];
        if (!it) continue;

        NSString *uid = it.uid;
        if (isInjected) {
            it.isAutoplay = YES;
            it.isUserQueued = NO;
            NSString *mappedKey = _injectedKeyByUID[uid];
            if (mappedKey.length) it.key = mappedKey;
        } else if ([self isPlayerTrackAutoplay:t forFuture:YES]) {
            it.isAutoplay = YES;
            it.isUserQueued = NO;
        }

        if (it.isAutoplay && it.uri.length) {
            [autoplayFutureURIs addObject:it.uri];
        }
        if (!allowAutoplay && it.isAutoplay && !it.isUserQueued) continue;

        [self enrichQueueItem:it];
        if (uid.length && !liveTrackByUID[uid]) liveTrackByUID[uid] = t;
        if (!liveTrackByURI[it.uri]) liveTrackByURI[it.uri] = t;

        NSString *plainUIDKey = (uid.length && it.uri.length) ? [NSString stringWithFormat:@"%@|%@", it.uri, uid] : nil;
        if ([_deletedKeys containsObject:it.key] || (plainUIDKey && [_deletedKeys containsObject:plainUIDKey])) continue;

        if (it.isUserQueued) {
            if (!_userQueueCleared) [userQueued addObject:it];
        } else if (it.isAutoplay) {
            [liveAutoplayFuture addObject:it];
        } else {
            [liveContextNonAuto addObject:it];
        }
    }

    if (userQueued.count == 0 && _userQueueCleared) {
        _userQueueCleared = NO;
    }
    if (_optimisticUserQueuedItems.count > 0 && !_userQueueCleared) {
        CFTimeInterval now = CACurrentMediaTime();
        NSMutableSet<NSString *> *liveURIs = [NSMutableSet setWithCapacity:userQueued.count];
        for (SGRQueueItem *lq in userQueued) {
            if (lq.uri.length) [liveURIs addObject:lq.uri];
        }
        NSMutableArray<SGRQueueItem *> *stillPending = [NSMutableArray array];
        for (SGRQueueItem *opt in _optimisticUserQueuedItems) {
            if (now >= opt.optimisticUntil || [liveURIs containsObject:opt.uri]) continue;
            [stillPending addObject:opt];
            if (opt.optimisticPlayNext) {
                [userQueued insertObject:opt atIndex:0];
            } else {
                [userQueued addObject:opt];
            }
        }
        [_optimisticUserQueuedItems setArray:stillPending];
    }
    SGRApplyCustomKeyOrder(userQueued, _customUserQueueOrderKeys);
    [_userQueuedItems setArray:userQueued];

    if (userQueued.count > 0) {
        NSMutableArray<SGRContextTrackEntry *> *missingUQ = [NSMutableArray array];
        for (SGRQueueItem *uqItem in userQueued) {
            if (uqItem.uri.length == 36 && [uqItem.uri hasPrefix:@"spotify:track:"] &&
                !_metadataCache[uqItem.uri] && ![_inFlightMetadataURIs containsObject:uqItem.uri]) {
                SGRContextTrackEntry *ce = [[SGRContextTrackEntry alloc] init];
                ce.uri = uqItem.uri;
                ce.uid = uqItem.uid ?: @"";
                ce.key = uqItem.key ?: uqItem.uri;
                [missingUQ addObject:ce];
            }
        }
        if (missingUQ.count > 0) {
            [self fetchMissingExtendedMetadataForEntries:missingUQ contextURI:_activeContextURI triesLeft:2];
        }
    }
}

- (void)populateUnshuffledContextItemsWithLiveTrackByUID:(NSDictionary<NSString *, SPTPlayerTrack *> *)liveTrackByUID
                                          liveTrackByURI:(NSDictionary<NSString *, SPTPlayerTrack *> *)liveTrackByURI
                                        repeatingContext:(BOOL)repeatingContext
                                      liveContextNonAuto:(NSArray<SGRQueueItem *> *)liveContextNonAuto
                                           outUnshuffled:(NSMutableArray<SGRQueueItem *> *)unshuffled
                                             outAllOther:(NSMutableArray<SGRQueueItem *> *)allOtherContextItems {
    if (!_nowPlayingItem.isAutoplay && !SGRIsNonContextURI(_activeContextURI) && _contextEntries.count > 0 && _nowPlayingItem) {
        NSInteger curIdx = [self indexOfItem:_nowPlayingItem inContextEntries:_contextEntries];
        if (curIdx != NSNotFound) {
            for (NSUInteger i = 0; i < _contextEntries.count; i++) {
                if ((NSInteger)i == curIdx) continue;
                SGRContextTrackEntry *entry = _contextEntries[i];
                if ([_deletedKeys containsObject:entry.key]) continue;
                SGRQueueItem *it = [self itemFromContextEntry:entry index:i];
                if (!it) continue;
                if (it.uid.length && liveTrackByUID[it.uid]) {
                    it.playerTrack = liveTrackByUID[it.uid];
                } else if (liveTrackByURI[it.uri]) {
                    it.playerTrack = liveTrackByURI[it.uri];
                }
                [allOtherContextItems addObject:it];
                if ((NSInteger)i > curIdx) {
                    [unshuffled addObject:it];
                }
            }
        }
    }

    if (unshuffled.count == 0 && allOtherContextItems.count == 0 && liveContextNonAuto.count > 0) {
        [unshuffled addObjectsFromArray:liveContextNonAuto];
        [allOtherContextItems addObjectsFromArray:liveContextNonAuto];
    } else if (!_isShuffling && liveContextNonAuto.count > 0) {
        NSMutableSet<NSString *> *existingKeys = [NSMutableSet setWithCapacity:unshuffled.count];
        NSMutableSet<NSString *> *existingURIs = [NSMutableSet setWithCapacity:unshuffled.count];
        for (SGRQueueItem *u in unshuffled) {
            if (u.key.length) [existingKeys addObject:u.key];
            if (u.uri.length) [existingURIs addObject:u.uri];
        }
        for (SGRQueueItem *lf in liveContextNonAuto) {
            if (lf.key.length && [existingKeys containsObject:lf.key]) continue;
            if (!repeatingContext && lf.uri.length && [existingURIs containsObject:lf.uri]) continue;
            if (lf.key.length) [existingKeys addObject:lf.key];
            if (lf.uri.length) [existingURIs addObject:lf.uri];
            [unshuffled addObject:lf];
        }
    }
}

- (NSArray<SGRQueueItem *> *)buildAutoplayTailWithLiveAutoplayFuture:(NSArray<SGRQueueItem *> *)liveAutoplayFuture
                                                          unshuffled:(NSArray<SGRQueueItem *> *)unshuffled
                                                allOtherContextItems:(NSArray<SGRQueueItem *> *)allOtherContextItems {
    NSMutableArray<SGRQueueItem *> *autoplayTail = [NSMutableArray array];
    NSMutableSet<NSString *> *seenAutoKeys = [NSMutableSet set];
    NSMutableSet<NSString *> *seenAutoURIs = [NSMutableSet set];
    if (_nowPlayingItem.uri.length) [seenAutoURIs addObject:_nowPlayingItem.uri];
    for (SGRQueueItem *u in unshuffled) {
        if (u.uri.length) [seenAutoURIs addObject:u.uri];
    }
    if (![_activeContextURI hasPrefix:@"spotify:artist:"]) {
        for (SGRQueueItem *c in allOtherContextItems) {
            if (c.uri.length) [seenAutoURIs addObject:c.uri];
        }
    }

    BOOL hasNativeAutoplayInFuture = NO;
    for (SGRQueueItem *lf in liveAutoplayFuture) {
        if (!lf.uid.length || ![_injectedAutoplayUIDs containsObject:lf.uid]) {
            hasNativeAutoplayInFuture = YES;
        }
        if (lf.key.length) [seenAutoKeys addObject:lf.key];
        if (lf.uri.length) [seenAutoURIs addObject:lf.uri];
        [autoplayTail addObject:lf];
    }

    if (!hasNativeAutoplayInFuture && _cachedAutoplayItems.count > 0) {
        for (SGRQueueItem *ap in _cachedAutoplayItems) {
            if (!ap.uri.length || !ap.key.length) continue;
            if ([_deletedKeys containsObject:ap.key] || [_playedAutoplayKeys containsObject:ap.key]) continue;
            if (ap.uid.length && [_deletedKeys containsObject:[NSString stringWithFormat:@"%@|%@", ap.uri, ap.uid]]) continue;
            if ([seenAutoKeys containsObject:ap.key] || [seenAutoURIs containsObject:ap.uri]) continue;
            [self enrichQueueItem:ap];
            [seenAutoKeys addObject:ap.key];
            [seenAutoURIs addObject:ap.uri];
            [autoplayTail addObject:ap];
        }
    }
    return autoplayTail;
}

- (void)rebuildPreviousContextItemsWithState:(SPTPlayerState *)state {
    NSArray *rawReverse = [self preferredTrackListForState:state isReverse:YES];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByUID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByURI = [NSMutableDictionary dictionary];
    NSMutableArray<SGRQueueItem *> *revFallback = [NSMutableArray array];
    NSUInteger revOcc = 0;
    for (id obj in rawReverse) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        NSString *u = SGURIString(t.URI);
        if (!u.length || [u hasPrefix:@"spotify:ad:"]) continue;
        SGRQueueItem *it = [SGRQueueItem itemFromPlayerTrack:t fallbackContextURI:_activeContextURI occurrence:revOcc++];
        if (!it) continue;
        [self enrichQueueItem:it];
        if (it.uid.length && !revByUID[it.uid]) revByUID[it.uid] = t;
        if (!revByURI[it.uri]) revByURI[it.uri] = t;
        [revFallback addObject:it];
    }

    NSMutableArray<SGRQueueItem *> *prevContext = [NSMutableArray array];
    if (!_nowPlayingItem.isAutoplay && !SGRIsNonContextURI(_activeContextURI) && _contextEntries.count > 0 && _nowPlayingItem) {
        NSInteger curIdx = [self indexOfItem:_nowPlayingItem inContextEntries:_contextEntries];
        if (curIdx != NSNotFound && curIdx > 0) {
            NSUInteger startIdx = (curIdx > 50) ? (NSUInteger)(curIdx - 50) : 0;
            for (NSUInteger i = startIdx; i < (NSUInteger)curIdx; i++) {
                SGRQueueItem *it = [self itemFromContextEntry:_contextEntries[i] index:i];
                if (!it) continue;
                if (it.uid.length && revByUID[it.uid]) it.playerTrack = revByUID[it.uid];
                else if (revByURI[it.uri]) it.playerTrack = revByURI[it.uri];
                [prevContext addObject:it];
            }
        }
    }
    if (prevContext.count == 0 && revFallback.count > 0) {
        NSUInteger startIdx = (revFallback.count > 50) ? (revFallback.count - 50) : 0;
        [prevContext addObjectsFromArray:[revFallback subarrayWithRange:NSMakeRange(startIdx, revFallback.count - startIdx)]];
    }
    [_previousContextItems setArray:prevContext];
}

- (void)rebuildContinuePlayingWithState:(SPTPlayerState *)state shuffleJustTurnedOn:(BOOL)shuffleJustTurnedOn {
    NSArray *rawFuture = [self preferredTrackListForState:state isReverse:NO];

    BOOL optRepOff = [self isOptimisticRepeatOffForState:state];
    BOOL repeatingContext = (!optRepOff && state.options) ? state.options.repeatingContext : NO;
    BOOL allowAutoplay = [self isAutoplayAllowedForState:state];

    NSMutableArray<SGRQueueItem *> *userQueued = [NSMutableArray array];
    NSMutableArray<SGRQueueItem *> *liveContextNonAuto = [NSMutableArray array];
    NSMutableArray<SGRQueueItem *> *liveAutoplayFuture = [NSMutableArray array];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *liveTrackByUID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *liveTrackByURI = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *autoplayFutureURIs = [NSMutableSet set];

    [self ingestFutureTracks:rawFuture
               allowAutoplay:allowAutoplay
              intoUserQueued:userQueued
          liveContextNonAuto:liveContextNonAuto
          liveAutoplayFuture:liveAutoplayFuture
              liveTrackByUID:liveTrackByUID
              liveTrackByURI:liveTrackByURI
          autoplayFutureURIs:autoplayFutureURIs];

    NSMutableArray<SGRQueueItem *> *unshuffled = [NSMutableArray array];
    NSMutableArray<SGRQueueItem *> *allOtherContextItems = [NSMutableArray array];
    [self populateUnshuffledContextItemsWithLiveTrackByUID:liveTrackByUID
                                            liveTrackByURI:liveTrackByURI
                                          repeatingContext:repeatingContext
                                        liveContextNonAuto:liveContextNonAuto
                                             outUnshuffled:unshuffled
                                               outAllOther:allOtherContextItems];

    _hasRemainingContextTracks = (unshuffled.count > 0 || liveContextNonAuto.count > 0);
    if (_isShuffling && state.options.shufflingContext && _contextEntriesComplete && liveContextNonAuto.count == 0) {
        _hasRemainingContextTracks = NO;
    }

    NSArray<SGRQueueItem *> *autoplayTail = allowAutoplay
        ? [self buildAutoplayTailWithLiveAutoplayFuture:liveAutoplayFuture unshuffled:unshuffled allOtherContextItems:allOtherContextItems]
        : @[];

    NSMutableArray<SGRQueueItem *> *unshuffledWithAutoplay = [unshuffled mutableCopy];
    [unshuffledWithAutoplay addObjectsFromArray:autoplayTail];
    [_unshuffledContinueItems setArray:unshuffledWithAutoplay];

    NSMutableArray<SGRQueueItem *> *finalList = [NSMutableArray array];
    if (!_isShuffling) {
        [finalList addObjectsFromArray:unshuffled];
    } else if (state.options.shufflingContext && liveContextNonAuto.count > 2) {
        NSMutableSet<NSString *> *placedKeys = [NSMutableSet setWithCapacity:liveContextNonAuto.count];
        NSMutableSet<NSString *> *placedURIs = [NSMutableSet setWithCapacity:liveContextNonAuto.count];
        if (_nowPlayingItem.uri.length) [placedURIs addObject:_nowPlayingItem.uri];
        for (SGRQueueItem *lf in liveContextNonAuto) {
            if (lf.key.length) [placedKeys addObject:lf.key];
            if (lf.uri.length) [placedURIs addObject:lf.uri];
            [finalList addObject:lf];
        }
        if (allOtherContextItems.count > liveContextNonAuto.count) {
            NSMutableArray<SGRQueueItem *> *extraPool = [NSMutableArray array];
            for (SGRQueueItem *cand in allOtherContextItems) {
                if (![placedKeys containsObject:cand.key] && ![placedURIs containsObject:cand.uri]) {
                    [extraPool addObject:cand];
                }
            }
            [self appendShuffledPool:extraPool into:finalList resetOrder:shuffleJustTurnedOn seedLive:nil];
        }
    } else if (state.options.shufflingContext && liveContextNonAuto.count > 0) {
        [self appendShuffledPool:liveContextNonAuto into:finalList resetOrder:shuffleJustTurnedOn seedLive:liveContextNonAuto];
    } else {
        NSArray<SGRQueueItem *> *pool = unshuffled.count > 0 ? unshuffled : (repeatingContext ? allOtherContextItems : @[]);
        if (pool.count > 0) {
            NSArray<SGRQueueItem *> *seedLive = state.options.shufflingContext ? liveContextNonAuto : nil;
            [self appendShuffledPool:pool into:finalList resetOrder:shuffleJustTurnedOn seedLive:seedLive];
        }
    }
    if (autoplayTail.count > 0) {
        [finalList addObjectsFromArray:autoplayTail];
    }

    _lastAutoplayFutureURIs = autoplayFutureURIs.count > 0 ? [autoplayFutureURIs copy] : nil;
    SGRApplyCustomKeyOrder(finalList, _customOrderedKeys);
    [_continuePlayingItems setArray:finalList];

    [self rebuildPreviousContextItemsWithState:state];
}

- (void)appendShuffledPool:(NSArray<SGRQueueItem *> *)pool
                      into:(NSMutableArray<SGRQueueItem *> *)finalList
                resetOrder:(BOOL)resetOrder
                  seedLive:(NSArray<SGRQueueItem *> *)seedLive {
    if (!pool.count) return;
    NSMutableDictionary<NSString *, SGRQueueItem *> *poolByKey = [NSMutableDictionary dictionaryWithCapacity:pool.count];
    NSMutableDictionary<NSString *, SGRQueueItem *> *poolByURI = [NSMutableDictionary dictionaryWithCapacity:pool.count];
    for (SGRQueueItem *it in pool) {
        if (it.key.length) poolByKey[it.key] = it;
        if (it.uri.length && !poolByURI[it.uri]) poolByURI[it.uri] = it;
    }

    if (_shuffledOrderKeys.count == 0 || resetOrder) {
        NSMutableArray<SGRQueueItem *> *working = [pool mutableCopy];
        for (NSUInteger i = working.count; i > 1; i--) {
            NSUInteger j = arc4random_uniform((uint32_t)i);
            [working exchangeObjectAtIndex:i - 1 withObjectAtIndex:j];
        }
        [_shuffledOrderKeys removeAllObjects];
        for (SGRQueueItem *lf in seedLive) {
            SGRQueueItem *match = (lf.key.length ? poolByKey[lf.key] : nil) ?: (lf.uri.length ? poolByURI[lf.uri] : nil);
            if (match.key.length && ![_shuffledOrderKeys containsObject:match.key]) {
                [_shuffledOrderKeys addObject:match.key];
            }
        }
        for (SGRQueueItem *it in working) {
            if (it.key.length && ![_shuffledOrderKeys containsObject:it.key]) {
                [_shuffledOrderKeys addObject:it.key];
            }
        }
    } else if (seedLive.count > 0) {
        SGRQueueItem *firstLive = seedLive.firstObject;
        SGRQueueItem *match = (firstLive.key.length ? poolByKey[firstLive.key] : nil) ?: (firstLive.uri.length ? poolByURI[firstLive.uri] : nil);
        if (match.key.length && ![_shuffledOrderKeys.firstObject isEqualToString:match.key]) {
            [_shuffledOrderKeys removeObject:match.key];
            [_shuffledOrderKeys insertObject:match.key atIndex:0];
        }
    }

    NSMutableSet<NSString *> *used = [NSMutableSet setWithCapacity:pool.count];
    for (NSString *k in _shuffledOrderKeys) {
        SGRQueueItem *it = poolByKey[k];
        if (it && ![used containsObject:k]) {
            [used addObject:k];
            [finalList addObject:it];
        }
    }
    for (SGRQueueItem *it in pool) {
        if (!it.key.length) {
            [finalList addObject:it];
        } else if (![used containsObject:it.key]) {
            [used addObject:it.key];
            [_shuffledOrderKeys addObject:it.key];
            [finalList addObject:it];
        }
    }
}

#pragma mark - spclient Context & Extended Metadata Resolution

static NSString *SGRNormalizedContextURIForResolve(NSString *contextURI) {
    if ([contextURI hasPrefix:@"spotify:user:"]) {
        NSRange r = [contextURI rangeOfString:@":playlist:"];
        if (r.location != NSNotFound) {
            NSString *pid = [contextURI substringFromIndex:r.location + r.length];
            if (pid.length > 0) return [@"spotify:playlist:" stringByAppendingString:pid];
        }
    }
    return contextURI;
}

- (void)ensureResolvedIfNeeded {
    SPTPlayerState *st = SGPlayerState();
    if (st) [self requestUncappedStateForState:st];
    if (!_activeContextURI.length) return;
    if (!_contextEntries) {
        if (!_loadingContextURI) {
            [self resolveContextIfSupported:_activeContextURI triesLeft:3];
        }
        return;
    }
    for (SGRContextTrackEntry *ce in _contextEntries) {
        if (ce.uri.length == 36 && [ce.uri hasPrefix:@"spotify:track:"] &&
            !_metadataCache[ce.uri] && ![_inFlightMetadataURIs containsObject:ce.uri]) {
            [self fetchMissingExtendedMetadataForEntries:_contextEntries contextURI:_activeContextURI triesLeft:3];
            break;
        }
    }
}

- (void)resolveContextIfSupported:(NSString *)contextURI triesLeft:(NSInteger)triesLeft {
    if (!contextURI.length || triesLeft <= 0) return;
    NSString *resolveURI = SGRNormalizedContextURIForResolve(contextURI);
    if (!([resolveURI hasPrefix:@"spotify:album:"] ||
          [resolveURI hasPrefix:@"spotify:playlist:"] ||
          [resolveURI hasPrefix:@"spotify:artist:"] ||
          [resolveURI hasPrefix:@"spotify:collection"])) {
        return;
    }
    if ([_loadingContextURI isEqualToString:contextURI]) return;
    _loadingContextURI = [contextURI copy];

    __weak typeof(self) weakSelf = self;
    SGSpclientHeaders(^(NSDictionary<NSString *, NSString *> *headers) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (![strongSelf->_activeContextURI isEqualToString:contextURI]) {
            if ([strongSelf->_loadingContextURI isEqualToString:contextURI]) strongSelf->_loadingContextURI = nil;
            return;
        }
        if (!headers.count) {
            strongSelf->_loadingContextURI = nil;
            [strongSelf scheduleContextResolveRetry:contextURI triesLeft:triesLeft];
            return;
        }
        NSString *firstURL = [@"https://spclient.wg.spotify.com/context-resolve/v1/" stringByAppendingString:resolveURI];
        [strongSelf fetchContextPageURL:firstURL
                             contextURI:contextURI
                              triesLeft:triesLeft
                                headers:headers
                              collected:[NSMutableArray array]
                           resolvedDesc:nil
                              pageCount:0];
    });
}

- (void)scheduleContextResolveRetry:(NSString *)contextURI triesLeft:(NSInteger)triesLeft {
    if (triesLeft <= 1) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) retrySelf = weakSelf;
        if (retrySelf && [retrySelf->_activeContextURI isEqualToString:contextURI] && !retrySelf->_contextEntries) {
            [retrySelf resolveContextIfSupported:contextURI triesLeft:triesLeft - 1];
        }
    });
}

- (void)fetchContextPageURL:(NSString *)urlString
                 contextURI:(NSString *)contextURI
                  triesLeft:(NSInteger)triesLeft
                    headers:(NSDictionary<NSString *, NSString *> *)headers
                  collected:(NSMutableArray<SGRContextTrackEntry *> *)collected
               resolvedDesc:(NSString *)resolvedDesc
                  pageCount:(NSUInteger)pageCount {
    if ([urlString hasPrefix:@"hm://"]) {
        urlString = [@"https://spclient.wg.spotify.com/" stringByAppendingString:[urlString substringFromIndex:5]];
    } else if ([urlString hasPrefix:@"/"]) {
        urlString = [@"https://spclient.wg.spotify.com" stringByAppendingString:urlString];
    }
    NSURL *url = [NSURL URLWithString:urlString];
    __weak typeof(self) weakSelf = self;
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s && [s->_loadingContextURI isEqualToString:contextURI]) {
                s->_loadingContextURI = nil;
            }
        });
        return;
    }

    NSMutableURLRequest *req = SGRSpclientRequest(url, headers, nil, @"application/json", nil, nil);

    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        id json = (status == 200 && data.length > 0 && !err) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *nextPage = nil;
        NSString *nextResolvedDesc = resolvedDesc;
        NSMutableArray<SGRContextTrackEntry *> *pageEntries = [NSMutableArray array];
        if ([json isKindOfClass:NSDictionary.class]) {
            NSDictionary *topMeta = [json[@"metadata"] isKindOfClass:NSDictionary.class] ? json[@"metadata"] : nil;
            if (!nextResolvedDesc.length) {
                NSString *cand = [topMeta[@"context_description"] isKindOfClass:NSString.class] ? topMeta[@"context_description"] : nil;
                if (!cand.length && [topMeta[@"title"] isKindOfClass:NSString.class]) cand = topMeta[@"title"];
                if (cand.length) nextResolvedDesc = [cand copy];
            }
            NSArray *pages = json[@"pages"];
            if ([pages isKindOfClass:NSArray.class]) {
                for (id page in pages) {
                    if (![page isKindOfClass:NSDictionary.class]) continue;
                    if ([page[@"next_page_url"] isKindOfClass:NSString.class] && [page[@"next_page_url"] length]) {
                        nextPage = page[@"next_page_url"];
                    }
                    NSArray *tracks = page[@"tracks"];
                    if (![tracks isKindOfClass:NSArray.class]) continue;
                    for (id entry in tracks) {
                        if (![entry isKindOfClass:NSDictionary.class]) continue;
                        NSString *tURI = entry[@"uri"];
                        if (![tURI isKindOfClass:NSString.class] || ![tURI hasPrefix:@"spotify:track:"]) continue;
                        SGRContextTrackEntry *ce = [[SGRContextTrackEntry alloc] init];
                        ce.uri = tURI;
                        ce.uid = [entry[@"uid"] isKindOfClass:NSString.class] ? entry[@"uid"] : @"";
                        if ([entry[@"metadata"] isKindOfClass:NSDictionary.class]) {
                            ce.entryMetadata = entry[@"metadata"];
                        }
                        [pageEntries addObject:ce];
                    }
                }
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ms = weakSelf;
            if (!ms) return;
            if (![ms->_activeContextURI isEqualToString:contextURI]) {
                if ([ms->_loadingContextURI isEqualToString:contextURI]) ms->_loadingContextURI = nil;
                return;
            }
            for (SGRContextTrackEntry *ce in pageEntries) {
                ce.key = ce.uid.length ? [NSString stringWithFormat:@"%@|%@", ce.uri, ce.uid]
                                       : [NSString stringWithFormat:@"%@|#%lu", ce.uri, (unsigned long)collected.count];
                [collected addObject:ce];
            }
            NSUInteger nextCount = pageCount + 1;
            if (nextPage.length && nextCount < 8 && collected.count < 500) {
                [ms fetchContextPageURL:nextPage
                             contextURI:contextURI
                              triesLeft:triesLeft
                                headers:headers
                              collected:collected
                           resolvedDesc:nextResolvedDesc
                              pageCount:nextCount];
                return;
            }
            ms->_loadingContextURI = nil;
            if (nextResolvedDesc.length) {
                ms->_resolvedContextTitle = nextResolvedDesc;
            }
            if (collected.count == 0) {
                if (nextResolvedDesc.length) [ms notifyObservers];
                [ms scheduleContextResolveRetry:contextURI triesLeft:triesLeft];
                return;
            }
            ms->_contextEntriesComplete = (!nextPage.length && nextCount < 8 && collected.count < 500);
            ms->_contextEntries = [collected copy];
            [ms rebuildContinuePlayingWithState:SGPlayerState() shuffleJustTurnedOn:NO];
            [ms notifyObservers];
            [ms fetchMissingExtendedMetadataForEntries:collected contextURI:contextURI triesLeft:3];
        });
    }] resume];
}

- (void)fetchMissingExtendedMetadataForEntries:(NSArray<SGRContextTrackEntry *> *)entries
                                    contextURI:(NSString *)contextURI
                                     triesLeft:(NSInteger)triesLeft {
    if (triesLeft <= 0 || !entries.count) return;
    __weak typeof(self) weakSelf = self;
    SGSpclientHeaders(^(NSDictionary<NSString *, NSString *> *headers) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!headers.count) {
            if (triesLeft > 1) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) retrySelf = weakSelf;
                    if (retrySelf) {
                        [retrySelf fetchMissingExtendedMetadataForEntries:entries contextURI:contextURI triesLeft:triesLeft - 1];
                    }
                });
            }
            return;
        }

        NSMutableArray<NSString *> *needed = [NSMutableArray array];
        for (SGRContextTrackEntry *ce in entries) {
            BOOL isTrack = (ce.uri.length == 36 && [ce.uri hasPrefix:@"spotify:track:"]);
            BOOL isEpisode = (ce.uri.length == 38 && [ce.uri hasPrefix:@"spotify:episode:"]);
            if (!isTrack && !isEpisode) continue;
            SGRResolvedTrackMeta *cached = strongSelf->_metadataCache[ce.uri];
            BOOL needsFetch = isTrack ? !cached : (!cached || !cached.fetchedExtended);
            if (needsFetch && ![strongSelf->_inFlightMetadataURIs containsObject:ce.uri]) {
                [strongSelf->_inFlightMetadataURIs addObject:ce.uri];
                [needed addObject:ce.uri];
            }
        }
        if (needed.count == 0) return;

        NSUInteger batchSize = 90;
        for (NSUInteger offset = 0; offset < needed.count; offset += batchSize) {
            NSArray<NSString *> *chunk = [needed subarrayWithRange:NSMakeRange(offset, MIN(batchSize, needed.count - offset))];
            NSData *body = SGRBuildBatchedTrackMetadataRequest(chunk);
            NSURL *url = [NSURL URLWithString:@"https://spclient.wg.spotify.com/extended-metadata/v0/extended-metadata"];
            NSMutableURLRequest *req = SGRSpclientRequest(url, headers, @"POST", @"application/x-protobuf", @"application/x-protobuf", body);

            [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
                NSDictionary<NSString *, SGRResolvedTrackMeta *> *parsed = (status == 200 && data.length > 0 && !err)
                    ? SGRParseBatchedTrackMetadataReply(data) : nil;
                dispatch_async(dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s) return;
                    for (NSString *u in chunk) [s->_inFlightMetadataURIs removeObject:u];
                    if (parsed.count > 0) {
                        s->_metadataRevision++;
                        [s->_metadataCache addEntriesFromDictionary:parsed];
                        for (SGRQueueItem *h in s->_historyItems) [s enrichQueueItem:h];
                        for (SGRQueueItem *q in s->_userQueuedItems) [s enrichQueueItem:q];
                        for (SGRQueueItem *oq in s->_optimisticUserQueuedItems) [s enrichQueueItem:oq];
                        for (SGRQueueItem *ap in s->_cachedAutoplayItems) [s enrichQueueItem:ap];
                        if (s->_nowPlayingItem) [s enrichQueueItem:s->_nowPlayingItem];
                        SPTPlayerState *latest = SGPlayerState() ?: s->_uncappedState;
                        if ([(s->_activeContextURI ?: @"") isEqualToString:(contextURI ?: @"")]) {
                            [s rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
                        }
                        if (s->_cachedAutoplayItems.count > 0) {
                            [s syncAutoplayToCoreIfNeededWithState:latest];
                        }
                        [s notifyObservers];
                    } else if (triesLeft > 1) {
                        NSMutableArray<SGRContextTrackEntry *> *retryChunkEntries = [NSMutableArray arrayWithCapacity:chunk.count];
                        for (NSString *u in chunk) {
                            SGRContextTrackEntry *ce = [[SGRContextTrackEntry alloc] init];
                            ce.uri = u;
                            [retryChunkEntries addObject:ce];
                        }
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            __strong typeof(weakSelf) retrySelf = weakSelf;
                            if (retrySelf) {
                                [retrySelf fetchMissingExtendedMetadataForEntries:retryChunkEntries contextURI:contextURI triesLeft:triesLeft - 1];
                            }
                        });
                    }
                });
            }] resume];
        }
    });
}


#pragma mark - Autoplay spclient Fetcher & Core Queue Sync

static NSString *SGRPercentEncodeQueryComponent(NSString *str) {
    if (!str.length) return @"";
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [str stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static void SGRParseTrackEntriesFromDictionaryArray(NSArray *rawTracks,
                                                    NSMutableArray<SGRContextTrackEntry *> *outEntries,
                                                    NSMutableSet<NSString *> *seenURIs) {
    if (![rawTracks isKindOfClass:NSArray.class]) return;
    for (id obj in rawTracks) {
        if (![obj isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = (NSDictionary *)obj;
        NSDictionary *nestedTrack = [d[@"track"] isKindOfClass:NSDictionary.class] ? d[@"track"] : nil;
        NSString *tURI = nil;
        for (id cand in @[d[@"uri"] ?: NSNull.null, d[@"original_uri"] ?: NSNull.null, d[@"track_uri"] ?: NSNull.null, nestedTrack[@"uri"] ?: NSNull.null]) {
            if ([cand isKindOfClass:NSString.class] && [(NSString *)cand hasPrefix:@"spotify:track:"]) {
                tURI = (NSString *)cand;
                break;
            }
        }
        if (!tURI.length || [seenURIs containsObject:tURI]) continue;
        [seenURIs addObject:tURI];
        SGRContextTrackEntry *ce = [[SGRContextTrackEntry alloc] init];
        ce.uri = tURI;
        id rawUID = d[@"uid"] ?: nestedTrack[@"uid"];
        ce.uid = [rawUID isKindOfClass:NSString.class] ? rawUID : @"";
        ce.key = [NSString stringWithFormat:@"ap|%@|#%lu", tURI, (unsigned long)outEntries.count];
        NSDictionary *meta = [d[@"metadata"] isKindOfClass:NSDictionary.class]
            ? d[@"metadata"]
            : ([nestedTrack[@"metadata"] isKindOfClass:NSDictionary.class] ? nestedTrack[@"metadata"] : nil);
        if (meta) ce.entryMetadata = meta;
        [outEntries addObject:ce];
    }
}

static NSArray<SGRContextTrackEntry *> *SGRParseAutoplayResponseJSON(id json) {
    if (![json isKindOfClass:NSDictionary.class]) return @[];
    NSMutableArray<SGRContextTrackEntry *> *entries = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSDictionary *dict = (NSDictionary *)json;
    SGRParseTrackEntriesFromDictionaryArray(dict[@"next_tracks"], entries, seen);
    if (entries.count == 0) SGRParseTrackEntriesFromDictionaryArray(dict[@"tracks"], entries, seen);
    if (entries.count == 0) SGRParseTrackEntriesFromDictionaryArray(dict[@"items"], entries, seen);
    if (entries.count == 0 && [dict[@"playlist"] isKindOfClass:NSDictionary.class]) {
        SGRParseTrackEntriesFromDictionaryArray(dict[@"playlist"][@"tracks"], entries, seen);
    }
    if (entries.count == 0 && [dict[@"pages"] isKindOfClass:NSArray.class]) {
        for (id p in dict[@"pages"]) {
            if (![p isKindOfClass:NSDictionary.class]) continue;
            SGRParseTrackEntriesFromDictionaryArray(p[@"tracks"], entries, seen);
            if (entries.count == 0) SGRParseTrackEntriesFromDictionaryArray(p[@"items"], entries, seen);
        }
    }
    return entries;
}

- (void)ensureAutoplayTracksIfNeededForState:(SPTPlayerState *)state {
    SPTPlayerState *st = state ?: SGPlayerState();
    BOOL podcastMode = SGRIsPodcastState(st, _nowPlayingItem, _activeContextURI);
    NSString *npURI = _nowPlayingItem.uri ?: SGURIString(st.track.URI) ?: @"";
    if (podcastMode || !npURI.length || ![npURI hasPrefix:@"spotify:track:"]) return;

    NSString *normCtx = SGRNormalizedContextURIForResolve(_activeContextURI ?: @"");
    BOOL useCtxSeed = (!SGRIsNonContextURI(normCtx) &&
                       ([normCtx hasPrefix:@"spotify:album:"] ||
                        [normCtx hasPrefix:@"spotify:playlist:"] ||
                        [normCtx hasPrefix:@"spotify:artist:"]));

    NSString *seedKey = nil;
    NSString *fetchSeedURI = nil;
    BOOL npIsPendingInjected = ([self hasPendingUnclaimedAutoplay] && [_pendingInjectedAutoplayURIs containsObject:npURI]);
    if ((_nowPlayingItem.isAutoplay || npIsPendingInjected) && _autoplaySeedKey.length > 0) {
        seedKey = _autoplaySeedKey;
        fetchSeedURI = _autoplaySeedKey;
    } else {
        seedKey = useCtxSeed ? normCtx : npURI;
        fetchSeedURI = seedKey;
    }
    if (!seedKey.length) return;

    if (![_autoplaySeedKey isEqualToString:seedKey]) {
        BOOL hadSeed = (_autoplaySeedKey.length > 0);
        _autoplaySeedKey = [seedKey copy];
        _loadedAutoplaySeedKey = nil;
        _loadingAutoplaySeedKey = nil;
        _lastAutoplayEmptyFetchAt = 0.0;
        [_cachedAutoplayItems removeAllObjects];
        [_playedAutoplayKeys removeAllObjects];
        if (hadSeed && _injectedAutoplayUIDs.count > 0) {
            [self stripInjectedAutoplayFromCoreWithState:st];
        }
    }

    if ([_loadingAutoplaySeedKey isEqualToString:seedKey]) return;
    if ([_loadedAutoplaySeedKey isEqualToString:seedKey] && _cachedAutoplayItems.count > 0) return;
    if (_cachedAutoplayItems.count == 0 && _lastAutoplayEmptyFetchAt > 0.0 && (CACurrentMediaTime() - _lastAutoplayEmptyFetchAt) < 10.0) {
        return;
    }
    [self fetchAutoplayTracksForSeedKey:seedKey seedURI:fetchSeedURI fallbackTrackURI:npURI triesLeft:2];
}

- (void)finishAutoplayFetchForSeedKey:(NSString *)seedKey
                              seedURI:(NSString *)seedURI
                              entries:(NSArray<SGRContextTrackEntry *> *)entries {
    if (![_autoplaySeedKey isEqualToString:seedKey]) return;
    _loadingAutoplaySeedKey = nil;

    NSMutableSet<NSString *> *contextURISet = [NSMutableSet set];
    for (SGRContextTrackEntry *ce in _contextEntries) {
        if (ce.uri.length) [contextURISet addObject:ce.uri];
    }

    NSMutableArray<SGRQueueItem *> *items = [NSMutableArray arrayWithCapacity:entries.count];
    NSMutableArray<SGRContextTrackEntry *> *metaEntries = [NSMutableArray arrayWithCapacity:entries.count];
    void (^buildItems)(BOOL) = ^(BOOL allowContextOverlap) {
        NSUInteger idx = 0;
        for (SGRContextTrackEntry *ce in entries) {
            if (!ce.uri.length || [ce.uri isEqualToString:_nowPlayingItem.uri]) continue;
            if (!allowContextOverlap && [contextURISet containsObject:ce.uri]) continue;
            SGRQueueItem *it = [self itemFromContextEntry:ce index:idx inheritContextAlbum:NO];
            if (!it) continue;
            it.key = [NSString stringWithFormat:@"ap|%@|#%lu", ce.uri, (unsigned long)idx];
            it.isAutoplay = YES;
            it.isUserQueued = NO;
            [self enrichQueueItem:it];
            [items addObject:it];
            [metaEntries addObject:ce];
            idx++;
        }
    };
    buildItems(NO);
    // If all returned entries overlapped with the current context (e.g. narrow artist seed), still allow non-NP tracks
    if (items.count == 0) buildItems(YES);

    [_cachedAutoplayItems setArray:items];
    if (items.count > 0) {
        _loadedAutoplaySeedKey = [seedKey copy];
        _lastAutoplayEmptyFetchAt = 0.0;
    } else {
        _loadedAutoplaySeedKey = nil;
        _lastAutoplayEmptyFetchAt = CACurrentMediaTime();
        SGLog(@"queue autoplay: 0 usable items after filtering for %@", seedKey);
    }
    BOOL missingAlbumForTop = NO;
    NSUInteger checkCount = MIN((NSUInteger)12, items.count);
    for (NSUInteger i = 0; i < checkCount; i++) {
        if (![items[i].albumURI hasPrefix:@"spotify:album:"]) {
            missingAlbumForTop = YES;
            break;
        }
    }
    if (metaEntries.count > 0) {
        [self fetchMissingExtendedMetadataForEntries:metaEntries contextURI:(_activeContextURI ?: @"") triesLeft:2];
    }

    SPTPlayerState *latest = SGPlayerState() ?: _uncappedState;
    [self rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
    if (!_hasRemainingContextTracks || !missingAlbumForTop || metaEntries.count == 0) {
        [self syncAutoplayToCoreIfNeededWithState:latest];
    } else {
        // Fallback if extended-metadata is slow or offline so AutoPlay still populates the core queue.
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s && [s->_autoplaySeedKey isEqualToString:seedKey]) {
                [s syncAutoplayToCoreIfNeededWithState:SGPlayerState() ?: s->_uncappedState];
            }
        });
    }
    [self notifyObservers];
}

- (void)sendAutoplayJSONRequestURL:(NSString *)urlString
                           headers:(NSDictionary<NSString *, NSString *> *)headers
                        completion:(void (^)(id json))completion {
    NSMutableURLRequest *req = SGRSpclientRequest([NSURL URLWithString:urlString], headers, nil, @"application/json", nil, nil);
    if (!req) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil);
        });
        return;
    }
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        id json = (status == 200 && data.length > 0 && !err)
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (!json) {
            SGLog(@"queue autoplay: request failed status=%ld err=%@ url=%@", (long)status, err.localizedDescription ?: @"none", urlString);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(json);
        });
    }] resume];
}

- (BOOL)validateActiveAutoplaySeedKey:(NSString *)seedKey {
    if ([_autoplaySeedKey isEqualToString:seedKey]) return YES;
    if ([_loadingAutoplaySeedKey isEqualToString:seedKey]) _loadingAutoplaySeedKey = nil;
    return NO;
}

- (void)fetchAutoplayEntriesFromURL:(NSString *)urlString
                            seedKey:(NSString *)seedKey
                            seedURI:(NSString *)seedURI
                            headers:(NSDictionary<NSString *, NSString *> *)headers
                            onEmpty:(void (^)(SGRQueueSession *s))onEmpty {
    __weak typeof(self) weakSelf = self;
    [self sendAutoplayJSONRequestURL:urlString headers:headers completion:^(id json) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || ![s validateActiveAutoplaySeedKey:seedKey]) return;
        NSArray<SGRContextTrackEntry *> *entries = SGRParseAutoplayResponseJSON(json);
        if (entries.count > 0) {
            [s finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:entries];
        } else if (onEmpty) {
            onEmpty(s);
        }
    }];
}

- (void)scheduleAutoplayRetryForSeedKey:(NSString *)seedKey
                               seedURI:(NSString *)seedURI
                      fallbackTrackURI:(NSString *)fallbackTrackURI
                             triesLeft:(NSInteger)triesLeft
                                 delay:(NSTimeInterval)delay {
    if (triesLeft <= 1) return;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) rs = weakSelf;
        if (rs && [rs->_autoplaySeedKey isEqualToString:seedKey] && !rs->_loadedAutoplaySeedKey) {
            [rs fetchAutoplayTracksForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft - 1];
        }
    });
}

- (void)finishAutoplayAttemptFailedForSeedKey:(NSString *)seedKey
                                      seedURI:(NSString *)seedURI
                             fallbackTrackURI:(NSString *)fallbackTrackURI
                                    triesLeft:(NSInteger)triesLeft {
    _loadingAutoplaySeedKey = nil;
    [self scheduleAutoplayRetryForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft delay:2.5];
}

- (void)tryStationAutoplayFallbackForSeedKey:(NSString *)seedKey
                                     seedURI:(NSString *)seedURI
                            fallbackTrackURI:(NSString *)fallbackTrackURI
                                   triesLeft:(NSInteger)triesLeft
                                     headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSString *stationSeed = [seedURI hasPrefix:@"spotify:"] ? seedURI : fallbackTrackURI;
    NSArray<NSString *> *parts = [stationSeed componentsSeparatedByString:@":"];
    if ((parts.count < 3 || !parts[1].length || !parts[2].length) && fallbackTrackURI.length) {
        parts = [fallbackTrackURI componentsSeparatedByString:@":"];
    }
    if (parts.count < 3 || !parts[1].length || !parts[2].length) {
        if ([_loadingAutoplaySeedKey isEqualToString:seedKey]) _loadingAutoplaySeedKey = nil;
        return;
    }

    NSString *stationURI = [NSString stringWithFormat:@"spotify:station:%@:%@", parts[1], parts[2]];
    NSString *stURL = [@"https://spclient.wg.spotify.com/context-resolve/v1/" stringByAppendingString:stationURI];
    [self fetchAutoplayEntriesFromURL:stURL seedKey:seedKey seedURI:seedURI headers:headers onEmpty:^(SGRQueueSession *s) {
        if (fallbackTrackURI.length && ![seedURI isEqualToString:fallbackTrackURI]) {
            NSString *fbURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/radio-apollo/v3/stations/%@?autoplay=true&count=50",
                               SGRPercentEncodeQueryComponent(fallbackTrackURI)];
            [s fetchAutoplayEntriesFromURL:fbURL seedKey:seedKey seedURI:seedURI headers:headers onEmpty:^(SGRQueueSession *fbSelf) {
                NSArray<NSString *> *fbParts = [fallbackTrackURI componentsSeparatedByString:@":"];
                if (fbParts.count >= 3 && fbParts[1].length && fbParts[2].length) {
                    NSString *trkStURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/context-resolve/v1/spotify:station:%@:%@", fbParts[1], fbParts[2]];
                    [fbSelf fetchAutoplayEntriesFromURL:trkStURL seedKey:seedKey seedURI:seedURI headers:headers onEmpty:^(SGRQueueSession *endSelf) {
                        [endSelf finishAutoplayAttemptFailedForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft];
                    }];
                    return;
                }
                [fbSelf finishAutoplayAttemptFailedForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft];
            }];
            return;
        }
        [s finishAutoplayAttemptFailedForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft];
    }];
}

- (void)tryRadioApolloAutoplayForSeedKey:(NSString *)seedKey
                                 seedURI:(NSString *)seedURI
                        fallbackTrackURI:(NSString *)fallbackTrackURI
                               triesLeft:(NSInteger)triesLeft
                                 headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSString *radioURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/radio-apollo/v3/stations/%@?autoplay=true&count=50",
                          SGRPercentEncodeQueryComponent(seedURI)];
    [self fetchAutoplayEntriesFromURL:radioURL seedKey:seedKey seedURI:seedURI headers:headers onEmpty:^(SGRQueueSession *s) {
        [s tryStationAutoplayFallbackForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
    }];
}

- (void)fetchAutoplayTracksForSeedKey:(NSString *)seedKey
                              seedURI:(NSString *)seedURI
                     fallbackTrackURI:(NSString *)fallbackTrackURI
                            triesLeft:(NSInteger)triesLeft {
    if (!seedKey.length || !seedURI.length || triesLeft <= 0) return;
    if ([_loadingAutoplaySeedKey isEqualToString:seedKey] && (CACurrentMediaTime() - _autoplayFetchStartedAt) < 10.0) return;
    _loadingAutoplaySeedKey = [seedKey copy];
    _autoplayFetchStartedAt = CACurrentMediaTime();

    __weak typeof(self) weakSelf = self;
    SGSpclientHeaders(^(NSDictionary<NSString *, NSString *> *headers) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || ![s validateActiveAutoplaySeedKey:seedKey]) return;
        if (!headers.count) {
            s->_loadingAutoplaySeedKey = nil;
            [s scheduleAutoplayRetryForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft delay:2.0];
            return;
        }
        NSString *mixURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/inspiredby-mix/v2/seed_to_playlist/%@?response-format=json",
                            SGRPercentEncodeQueryComponent(seedURI)];
        [s sendAutoplayJSONRequestURL:mixURL headers:headers completion:^(id json) {
            __strong typeof(weakSelf) ms = weakSelf;
            if (!ms || ![ms validateActiveAutoplaySeedKey:seedKey]) return;
            NSString *playlistURI = nil;
            NSMutableArray<SGRContextTrackEntry *> *directEntries = [NSMutableArray array];
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            if ([json isKindOfClass:NSDictionary.class]) {
                NSArray *mediaItems = [json[@"mediaItems"] isKindOfClass:NSArray.class] ? json[@"mediaItems"] : nil;
                if (mediaItems.count > 0 && [mediaItems.firstObject isKindOfClass:NSDictionary.class]) {
                    id u = mediaItems.firstObject[@"uri"];
                    if ([u isKindOfClass:NSString.class] && [u length] > 0) playlistURI = u;
                }
                if (!playlistURI.length && [json[@"uri"] isKindOfClass:NSString.class]) playlistURI = json[@"uri"];
                if (!playlistURI.length && [json[@"playlistUri"] isKindOfClass:NSString.class]) playlistURI = json[@"playlistUri"];
                if (!playlistURI.length && [json[@"playlist_uri"] isKindOfClass:NSString.class]) playlistURI = json[@"playlist_uri"];
                SGRParseTrackEntriesFromDictionaryArray(json[@"tracks"], directEntries, seen);
            }
            if (directEntries.count > 0) {
                [ms finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:directEntries];
                return;
            }
            if (playlistURI.length > 0 && [playlistURI hasPrefix:@"spotify:"]) {
                NSString *normMixURI = SGRNormalizedContextURIForResolve(playlistURI);
                NSString *ctxURL = [@"https://spclient.wg.spotify.com/context-resolve/v1/" stringByAppendingString:normMixURI];
                [ms fetchAutoplayEntriesFromURL:ctxURL seedKey:seedKey seedURI:seedURI headers:headers onEmpty:^(SGRQueueSession *inner) {
                    [inner tryRadioApolloAutoplayForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
                }];
            } else {
                [ms tryRadioApolloAutoplayForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
            }
        }];
    });
}

- (BOOL)hasPendingUnclaimedAutoplay {
    if (_pendingInjectedAutoplayURIs.count == 0) return NO;
    if (CACurrentMediaTime() >= _pendingInjectedAutoplayUntil) {
        [self clearPendingUnclaimedAutoplay];
        return NO;
    }
    return YES;
}

- (void)clearPendingUnclaimedAutoplay {
    [_pendingInjectedAutoplayURIs removeAllObjects];
    _pendingPreExistingUIDs = nil;
    _pendingInjectedAutoplaySeedKey = nil;
    _pendingInjectedAutoplayUntil = 0.0;
}

- (void)recordPendingUnclaimedAutoplayItems:(NSArray<SGRQueueItem *> *)items
                            preExistingUIDs:(NSSet<NSString *> *)preExistingUIDs
                                    seedKey:(NSString *)seedKey {
    [_pendingInjectedAutoplayURIs removeAllObjects];
    for (SGRQueueItem *it in items) {
        if (it.uri.length) [_pendingInjectedAutoplayURIs addObject:it.uri];
    }
    _pendingPreExistingUIDs = [preExistingUIDs copy] ?: [NSSet set];
    _pendingInjectedAutoplaySeedKey = [seedKey copy];
    _pendingInjectedAutoplayUntil = CACurrentMediaTime() + 6.0;
}

- (BOOL)isPendingUnclaimedAutoplayTrack:(SPTPlayerTrack *)track {
    if (!track || ![self hasPendingUnclaimedAutoplay]) return NO;
    if (!SGRIsUserQueuedTrack(track)) return NO;
    NSString *uid = SGRTrackUID(track);
    if (!uid.length || [_pendingPreExistingUIDs containsObject:uid]) return NO;
    NSString *uri = SGURIString([track respondsToSelector:@selector(URI)] ? track.URI : nil);
    return (uri.length > 0 && [_pendingInjectedAutoplayURIs containsObject:uri]);
}

- (BOOL)isAutoplayTrackInTrackList:(NSArray *)tracks {
    if (!tracks.count) return NO;
    BOOL podcastMode = SGRIsPodcastState(SGPlayerState(), _nowPlayingItem, _activeContextURI);
    BOOL nonCtx = (_activeContextURI.length > 0 && SGRIsNonContextURI(_activeContextURI) && !podcastMode);
    for (id obj in tracks) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(t)) continue;
        NSString *uid = SGRTrackUID(t);
        if (uid.length && [_injectedAutoplayUIDs containsObject:uid]) return YES;
        if ([self isPendingUnclaimedAutoplayTrack:t]) return YES;
        if (SGRIsUserQueuedTrack(t)) continue;
        if (SGRIsAutoplayTrack(t) || SGRTrackProviderLooksAutoplay(t) || nonCtx) return YES;
        NSString *u = SGURIString(t.URI);
        if (u.length && [_lastAutoplayFutureURIs containsObject:u]) return YES;
    }
    return NO;
}

- (BOOL)trackListHasPlayableNextTrack:(NSArray *)tracks {
    for (id obj in tracks) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(t)) break;
        NSString *u = SGURIString(t.URI);
        if (u.length && ![u hasPrefix:@"spotify:ad:"]) return YES;
    }
    return NO;
}

- (void)performBypassedSkipToNextOnPlayer:(id<SPTPlayer>)player {
    if (!player) return;
    _bypassAutoplaySkipIntercept = YES;
    @try {
        SGRPlayerSkipToNextTrack(player);
    } @finally {
        _bypassAutoplaySkipIntercept = NO;
    }
}

- (void)finishStripPassAndMaybeRerunWithChanged:(BOOL)changed {
    _autoplayCoreStripInFlight = NO;
    SPTPlayerState *latest = SGPlayerState() ?: _uncappedState;
    if (_autoplayStripNeedsRerun) {
        _autoplayStripNeedsRerun = NO;
        [self stripInjectedAutoplayFromCoreWithState:latest triesLeft:3];
        return;
    }
    BOOL wantInject = ([self isAutoplayAllowedForState:latest] && !_hasRemainingContextTracks && _cachedAutoplayItems.count > 0);
    if (changed) {
        [self invalidateUncappedStateAndRefetch];
    }
    if (changed || wantInject) {
        [self rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
    }
    if (wantInject) {
        [self syncAutoplayToCoreIfNeededWithState:latest];
    }
    if (changed || wantInject) {
        [self notifyObservers];
    }
}

- (void)verifyStrippedAutoplayUIDs:(NSSet<NSString *> *)removedUIDs
                             npUID:(NSString *)npUID
                         triesLeft:(NSInteger)triesLeft
                            player:(id<SPTPlayer>)player {
    __weak typeof(self) weakSelf = self;
    @try {
        [player fetchQueue:^(id vObj) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!vObj || ![vObj respondsToSelector:@selector(nextTracks)]) {
                if (triesLeft > 0) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) rs = weakSelf;
                        if (rs) [rs verifyStrippedAutoplayUIDs:removedUIDs npUID:npUID triesLeft:triesLeft - 1 player:player];
                    });
                    return;
                }
                [s finishStripPassAndMaybeRerunWithChanged:YES];
                return;
            }
            NSString *liveNPUID = SGRTrackUID(SGPlayerState().track);
            if (!liveNPUID.length) liveNPUID = npUID;

            NSMutableSet<NSString *> *stillInCore = [NSMutableSet set];
            id<SGRSpotifyQueueObject> vq = (id<SGRSpotifyQueueObject>)vObj;
            NSArray *vNext = [vq.nextTracks isKindOfClass:NSArray.class] ? vq.nextTracks : @[];
            for (id obj in vNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                if (SGRIsDelimiterTrack(t)) continue;
                NSString *uid = SGRTrackUID(t);
                if (uid.length && [removedUIDs containsObject:uid]) {
                    [stillInCore addObject:uid];
                }
            }

            // Release ONLY UIDs confirmed absent from core so unremoved tracks never masquerade as user-queued.
            NSMutableSet<NSString *> *confirmedGone = [removedUIDs mutableCopy];
            [confirmedGone minusSet:stillInCore];
            for (NSString *gUID in confirmedGone) {
                if (!liveNPUID.length || ![gUID isEqualToString:liveNPUID]) {
                    [s->_injectedAutoplayUIDs removeObject:gUID];
                    [s->_injectedKeyByUID removeObjectForKey:gUID];
                }
            }
            for (SGRQueueItem *ap in s->_cachedAutoplayItems) {
                if (ap.uid.length && [confirmedGone containsObject:ap.uid] && (!liveNPUID.length || ![ap.uid isEqualToString:liveNPUID])) {
                    ap.uid = @"";
                    ap.playerTrack = nil;
                }
            }

            if (stillInCore.count > 0 && triesLeft > 0) {
                s->_autoplayCoreStripInFlight = NO;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) rs = weakSelf;
                    if (rs) [rs stripInjectedAutoplayFromCoreWithState:SGPlayerState() ?: rs->_uncappedState triesLeft:triesLeft - 1];
                });
                return;
            }
            [s finishStripPassAndMaybeRerunWithChanged:YES];
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        [self finishStripPassAndMaybeRerunWithChanged:YES];
    }
}

- (void)stripInjectedAutoplayFromCoreWithState:(SPTPlayerState *)state {
    [self stripInjectedAutoplayFromCoreWithState:state triesLeft:3];
}

- (void)stripInjectedAutoplayFromCoreWithState:(SPTPlayerState *)state triesLeft:(NSInteger)triesLeft {
    CFTimeInterval now = CACurrentMediaTime();
    if (_autoplayCoreStripInFlight && (now - _autoplayCoreStripStartedAt) < 10.0) {
        _autoplayStripNeedsRerun = YES;
        return;
    }
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    if (!SGRPlayerSupportsSetQueue(player)) return;

    SPTPlayerState *st = state ?: SGPlayerState() ?: _uncappedState;
    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    NSArray *stFut = (st && [st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    BOOL hasAnythingToStrip = (_injectedAutoplayUIDs.count > 0) ||
                              [self hasPendingUnclaimedAutoplay] ||
                              (!autoplayOn && (_lastAutoplayFutureURIs.count > 0 || [self isAutoplayTrackInTrackList:stFut]));
    if (!hasAnythingToStrip) return;

    _autoplayCoreStripInFlight = YES;
    _autoplayCoreStripStartedAt = now;
    _autoplayStripNeedsRerun = NO;
    NSSet<NSString *> *nativeAutoURIs = [_lastAutoplayFutureURIs copy];
    NSString *npUID = SGRTrackUID(st.track ?: SGPlayerState().track);
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)]) {
                s->_autoplayCoreStripInFlight = NO;
                return;
            }
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : @[];
            NSMutableArray<SPTPlayerTrack *> *kept = [NSMutableArray arrayWithCapacity:origNext.count];
            NSMutableSet<NSString *> *removedUIDs = [NSMutableSet set];
            NSMutableSet<NSString *> *presentInjectedUIDs = [NSMutableSet set];
            BOOL removedAny = NO;

            SPTPlayerState *liveSt = SGPlayerState() ?: s->_uncappedState;
            BOOL curAutoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
            BOOL allowAutoplay = [s isAutoplayAllowedForState:liveSt];
            BOOL pendingActive = [s hasPendingUnclaimedAutoplay];
            BOOL pendingShouldStrip = pendingActive && (!allowAutoplay ||
                                                        s->_hasRemainingContextTracks ||
                                                        (s->_pendingInjectedAutoplaySeedKey.length > 0 &&
                                                         ![s->_pendingInjectedAutoplaySeedKey isEqualToString:(s->_autoplaySeedKey ?: @"")]));
            BOOL podcastMode = SGRIsPodcastState(liveSt, s->_nowPlayingItem, s->_activeContextURI);
            BOOL nonCtxOff = (!curAutoplayOn && s->_activeContextURI.length > 0 && SGRIsNonContextURI(s->_activeContextURI) && !podcastMode);

            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                if (SGRIsDelimiterTrack(t)) {
                    [kept addObject:t];
                    continue;
                }
                NSString *uid = SGRTrackUID(t);
                NSString *u = SGURIString(t.URI);
                BOOL isInjected = (uid.length > 0 && [s->_injectedAutoplayUIDs containsObject:uid]);
                BOOL isPendingInjected = (pendingShouldStrip && [s isPendingUnclaimedAutoplayTrack:t]);
                BOOL isNativeAutoOff = (!curAutoplayOn && !SGRIsUserQueuedTrack(t) &&
                                        (SGRIsAutoplayTrack(t) ||
                                         SGRTrackProviderLooksAutoplay(t) ||
                                         (u.length && [nativeAutoURIs containsObject:u]) ||
                                         nonCtxOff));
                if (isInjected || isPendingInjected || isNativeAutoOff) {
                    removedAny = YES;
                    if (uid.length) {
                        [removedUIDs addObject:uid];
                        [presentInjectedUIDs addObject:uid];
                        if (isPendingInjected) {
                            [s->_injectedAutoplayUIDs addObject:uid];
                        }
                    }
                    continue;
                }
                [kept addObject:t];
            }

            if (removedAny) {
                BOOL applied = NO;
                id task = nil;
                @try {
                    task = SGRApplyPlayerQueueNextTracksTask(player, queue, kept, &applied);
                } @catch (__unused NSException *e) {}

                if (!applied) {
                    [s finishStripPassAndMaybeRerunWithChanged:NO];
                    return;
                }
                __block BOOL verified = NO;
                void (^runVerify)(void) = ^{
                    if (verified) return;
                    verified = YES;
                    __strong typeof(weakSelf) vs = weakSelf;
                    if (!vs) return;
                    [vs verifyStrippedAutoplayUIDs:removedUIDs npUID:npUID triesLeft:triesLeft player:player];
                };
                if ([task respondsToSelector:@selector(addCallback:on:)]) {
                    [(SGRQueueSPTask *)task addCallback:^(__unused id val) {
                        runVerify();
                    } on:dispatch_get_main_queue()];
                    if ([task respondsToSelector:@selector(addErrorCallback:on:)]) {
                        [(SGRQueueSPTask *)task addErrorCallback:^(__unused NSError *err) {
                            runVerify();
                        } on:dispatch_get_main_queue()];
                    }
                    // Safety net in case Spotify's Esperanto task never invokes either callback.
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        runVerify();
                    });
                } else {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.30 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        runVerify();
                    });
                }
                return;
            }

            // Nothing matching remained in core: prune stale UIDs if no unclaimed batch is still in flight.
            if (!pendingActive && s->_injectedAutoplayUIDs.count > 0) {
                NSString *liveNPUID = SGRTrackUID(liveSt.track);
                if (!liveNPUID.length) liveNPUID = npUID;
                NSSet<NSString *> *existing = [s->_injectedAutoplayUIDs copy];
                for (NSString *eUID in existing) {
                    if (![presentInjectedUIDs containsObject:eUID] && (!liveNPUID.length || ![eUID isEqualToString:liveNPUID])) {
                        [s->_injectedAutoplayUIDs removeObject:eUID];
                        [s->_injectedKeyByUID removeObjectForKey:eUID];
                    }
                }
            }
            [s finishStripPassAndMaybeRerunWithChanged:NO];
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        _autoplayCoreStripInFlight = NO;
    }
}

- (void)claimNewlyInjectedAutoplayFromPlayer:(id<SPTPlayer>)player
                             preExistingUIDs:(NSSet<NSString *> *)preExistingUIDs
                                itemsToQueue:(NSArray<SGRQueueItem *> *)itemsToQueue
                                 seedAtStart:(NSString *)seedAtStart
                               skipWhenReady:(BOOL)skipWhenReady
                                   startedAt:(CFTimeInterval)startedAt
                                   triesLeft:(NSInteger)triesLeft {
    __weak typeof(self) weakSelf = self;
    @try {
        [player fetchQueue:^(id afterObj) {
            __strong typeof(weakSelf) cs = weakSelf;
            if (!cs) return;
            NSUInteger matchedNextCount = 0;
            BOOL matchedNowPlaying = NO;
            BOOL hasPlayableNext = NO;

            SPTPlayerTrack *npTrack = SGPlayerState().track;
            NSString *npUID = SGRTrackUID(npTrack);
            NSString *npURI = SGURIString([npTrack respondsToSelector:@selector(URI)] ? npTrack.URI : nil);
            if (npTrack && npUID.length && ![preExistingUIDs containsObject:npUID] && SGRIsUserQueuedTrack(npTrack)) {
                for (SGRQueueItem *cand in itemsToQueue) {
                    if ([cand.uri isEqualToString:npURI]) {
                        [cs->_injectedAutoplayUIDs addObject:npUID];
                        if (cand.key.length) cs->_injectedKeyByUID[npUID] = cand.key;
                        cand.uid = npUID;
                        cand.playerTrack = npTrack;
                        matchedNowPlaying = YES;
                        break;
                    }
                }
            }

            if ([afterObj respondsToSelector:@selector(nextTracks)]) {
                id<SGRSpotifyQueueObject> afterQueue = (id<SGRSpotifyQueueObject>)afterObj;
                NSArray *afterNext = [afterQueue.nextTracks isKindOfClass:NSArray.class] ? afterQueue.nextTracks : @[];
                hasPlayableNext = [cs trackListHasPlayableNextTrack:afterNext];
                NSUInteger matchCursor = 0;
                for (id obj in afterNext) {
                    if (![obj respondsToSelector:@selector(URI)]) continue;
                    SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                    if (SGRIsDelimiterTrack(t)) break;
                    NSString *uid = SGRTrackUID(t);
                    if (!uid.length || [preExistingUIDs containsObject:uid] || !SGRIsUserQueuedTrack(t)) continue;
                    NSString *u = SGURIString(t.URI);
                    for (NSUInteger j = matchCursor; j < itemsToQueue.count; j++) {
                        SGRQueueItem *cand = itemsToQueue[j];
                        if ([cand.uri isEqualToString:u]) {
                            [cs->_injectedAutoplayUIDs addObject:uid];
                            if (cand.key.length) cs->_injectedKeyByUID[uid] = cand.key;
                            cand.uid = uid;
                            cand.playerTrack = t;
                            matchCursor = j + 1;
                            matchedNextCount++;
                            break;
                        }
                    }
                }
            }

            // If Spotify hasn't materialized the newly queued tracks yet, keep pending state alive and retry.
            if (matchedNextCount == 0 && itemsToQueue.count > (matchedNowPlaying ? 1 : 0) && triesLeft > 0) {
                NSTimeInterval retryDelay = skipWhenReady ? 0.14 : 0.20;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(retryDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [weakSelf claimNewlyInjectedAutoplayFromPlayer:player
                                                   preExistingUIDs:preExistingUIDs
                                                      itemsToQueue:itemsToQueue
                                                       seedAtStart:seedAtStart
                                                     skipWhenReady:skipWhenReady
                                                         startedAt:startedAt
                                                         triesLeft:triesLeft - 1];
                });
                return;
            }

            [cs clearPendingUnclaimedAutoplay];
            cs->_autoplayCoreSyncInFlight = NO;
            SPTPlayerState *curSt = SGPlayerState() ?: cs->_uncappedState;
            BOOL seedChanged = ![(cs->_autoplaySeedKey ?: @"") isEqualToString:(seedAtStart ?: @"")];
            if (seedChanged || cs->_hasRemainingContextTracks || ![cs isAutoplayAllowedForState:curSt]) {
                if (skipWhenReady) cs->_autoplaySkipPending = NO;
                [cs stripInjectedAutoplayFromCoreWithState:curSt triesLeft:3];
                return;
            }
            [cs rebuildContinuePlayingWithState:curSt shuffleJustTurnedOn:NO];
            [cs invalidateUncappedStateAndRefetch];
            [cs notifyObservers];
            if (skipWhenReady && cs->_autoplaySkipPending) {
                cs->_autoplaySkipPending = NO;
                if (!matchedNowPlaying && hasPlayableNext && (CACurrentMediaTime() - startedAt) < 3.0) {
                    [cs performBypassedSkipToNextOnPlayer:player];
                }
            }
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        [self clearPendingUnclaimedAutoplay];
        _autoplayCoreSyncInFlight = NO;
        if (skipWhenReady) _autoplaySkipPending = NO;
    }
}

- (void)enqueueAutoplayBatchOnPlayer:(id<SPTPlayer>)player
                        skipOnQueued:(BOOL)skipOnQueued
                           startedAt:(CFTimeInterval)startedAt {
    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    if (![player respondsToSelector:@selector(fetchQueue:on:)] ||
        ![wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] ||
        ![wrapperCls instancesRespondToSelector:@selector(queueMultipleTracks:loggingParams:)]) {
        if (skipOnQueued) _autoplaySkipPending = NO;
        return;
    }

    _autoplayCoreSyncInFlight = YES;
    _autoplayCoreSyncStartedAt = CACurrentMediaTime();
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)]) {
                s->_autoplayCoreSyncInFlight = NO;
                if (skipOnQueued) s->_autoplaySkipPending = NO;
                return;
            }
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : @[];

            if (skipOnQueued && [s trackListHasPlayableNextTrack:origNext]) {
                s->_autoplayCoreSyncInFlight = NO;
                s->_autoplaySkipPending = NO;
                [s performBypassedSkipToNextOnPlayer:player];
                return;
            }

            NSMutableSet<NSString *> *preExistingUIDs = [NSMutableSet setWithCapacity:origNext.count];
            NSMutableSet<NSString *> *inCoreInjectedKeys = [NSMutableSet set];
            NSMutableSet<NSString *> *inCoreInjectedURIs = [NSMutableSet set];
            NSUInteger activeInjectedInCore = 0;

            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                if (SGRIsDelimiterTrack(t)) break;
                NSString *uid = SGRTrackUID(t);
                if (uid.length) [preExistingUIDs addObject:uid];
                if (uid.length && [s->_injectedAutoplayUIDs containsObject:uid]) {
                    activeInjectedInCore++;
                    NSString *mappedKey = s->_injectedKeyByUID[uid];
                    if (mappedKey.length) [inCoreInjectedKeys addObject:mappedKey];
                    NSString *u = SGURIString(t.URI);
                    if (u.length) [inCoreInjectedURIs addObject:u];
                }
            }

            SPTPlayerState *liveSt = SGPlayerState() ?: s->_uncappedState;
            if ((!skipOnQueued && activeInjectedInCore >= 4) || s->_hasRemainingContextTracks || ![s isAutoplayAllowedForState:liveSt]) {
                s->_autoplayCoreSyncInFlight = NO;
                if (skipOnQueued) s->_autoplaySkipPending = NO;
                if (activeInjectedInCore > 0 && (s->_hasRemainingContextTracks || ![s isAutoplayAllowedForState:liveSt])) {
                    [s stripInjectedAutoplayFromCoreWithState:liveSt triesLeft:3];
                }
                return;
            }

            NSUInteger targetAdd = (activeInjectedInCore < 12) ? (12 - activeInjectedInCore) : 0;
            NSMutableArray<SPTPlayerTrack *> *tracksToQueue = [NSMutableArray arrayWithCapacity:targetAdd];
            NSMutableArray<SGRQueueItem *> *itemsToQueue = [NSMutableArray arrayWithCapacity:targetAdd];

            for (SGRQueueItem *ap in s->_cachedAutoplayItems) {
                if (tracksToQueue.count >= targetAdd) break;
                if (!ap.uri.length || !ap.key.length || ![ap.uri hasPrefix:@"spotify:track:"]) continue;
                if ([s->_deletedKeys containsObject:ap.key] || [s->_playedAutoplayKeys containsObject:ap.key]) continue;
                if ([inCoreInjectedKeys containsObject:ap.key] || [inCoreInjectedURIs containsObject:ap.uri]) continue;
                if ([ap.uri isEqualToString:s->_nowPlayingItem.uri]) continue;
                if (ap.uid.length && [preExistingUIDs containsObject:ap.uid]) continue;

                SPTPlayerTrack *fresh = SGRMakeQueueTrackForInjection(ap);
                if (!fresh) continue;
                [tracksToQueue addObject:fresh];
                [itemsToQueue addObject:ap];
            }

            if (tracksToQueue.count == 0) {
                s->_autoplayCoreSyncInFlight = NO;
                if (skipOnQueued) {
                    s->_autoplaySkipPending = NO;
                    if ([s trackListHasPlayableNextTrack:origNext]) {
                        [s performBypassedSkipToNextOnPlayer:player];
                    }
                }
                return;
            }

            NSString *seedAtStart = [s->_autoplaySeedKey copy];
            [s recordPendingUnclaimedAutoplayItems:itemsToQueue preExistingUIDs:preExistingUIDs seedKey:seedAtStart];

            SGRQueueWrapper *wrapper = [[wrapperCls alloc] initWithPlayer:player];
            SGRQueueSPTask *task = [wrapper queueMultipleTracks:tracksToQueue loggingParams:nil];
            __block BOOL claimedStarted = NO;
            void (^onQueued)(void) = ^{
                if (claimedStarted) return;
                claimedStarted = YES;
                (void)wrapper;
                [weakSelf claimNewlyInjectedAutoplayFromPlayer:player
                                               preExistingUIDs:preExistingUIDs
                                                  itemsToQueue:itemsToQueue
                                                   seedAtStart:seedAtStart
                                                 skipWhenReady:skipOnQueued
                                                     startedAt:startedAt
                                                     triesLeft:(skipOnQueued ? 8 : 4)];
            };
            if ([task respondsToSelector:@selector(addCallback:on:)]) {
                [task addCallback:^(__unused id val) {
                    onQueued();
                } on:dispatch_get_main_queue()];
                if ([task respondsToSelector:@selector(addErrorCallback:on:)]) {
                    [task addErrorCallback:^(__unused NSError *err) {
                        claimedStarted = YES;
                        (void)wrapper;
                        __strong typeof(weakSelf) es = weakSelf;
                        if (!es) return;
                        [es clearPendingUnclaimedAutoplay];
                        es->_autoplayCoreSyncInFlight = NO;
                        if (skipOnQueued) {
                            es->_autoplaySkipPending = NO;
                            if ([es prepareNextAutoplayItemForImmediateSkip:player]) {
                                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                                    [es performBypassedSkipToNextOnPlayer:player];
                                });
                            }
                        }
                    } on:dispatch_get_main_queue()];
                }
                if (skipOnQueued) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        onQueued();
                    });
                }
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    onQueued();
                });
            }
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        [self clearPendingUnclaimedAutoplay];
        _autoplayCoreSyncInFlight = NO;
        if (skipOnQueued) _autoplaySkipPending = NO;
    }
}

- (void)pollSkipWhenAutoplayReadyOnPlayer:(id<SPTPlayer>)player
                                startedAt:(CFTimeInterval)startedAt
                                triesLeft:(NSInteger)triesLeft {
    if (!_autoplaySkipPending) return;
    if (triesLeft <= 0 || (CACurrentMediaTime() - startedAt) >= 3.0) {
        _autoplaySkipPending = NO;
        if ([self prepareNextAutoplayItemForImmediateSkip:player]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [self performBypassedSkipToNextOnPlayer:player];
            });
        }
        return;
    }
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    if (_hasRemainingContextTracks || ![self isAutoplayAllowedForState:st]) {
        _autoplaySkipPending = NO;
        return;
    }
    NSArray *rawFut = (st && [st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    if ([self trackListHasPlayableNextTrack:rawFut]) {
        _autoplaySkipPending = NO;
        [self performBypassedSkipToNextOnPlayer:player];
        return;
    }
    __weak typeof(self) weakSelf = self;
    if ([player respondsToSelector:@selector(fetchQueue:on:)]) {
        @try {
            [player fetchQueue:^(id qObj) {
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || !s->_autoplaySkipPending) return;
                NSArray *nextTracks = [qObj respondsToSelector:@selector(nextTracks)]
                    ? ([(id<SGRSpotifyQueueObject>)qObj nextTracks] ?: @[]) : @[];
                if ([s trackListHasPlayableNextTrack:nextTracks]) {
                    s->_autoplaySkipPending = NO;
                    [s performBypassedSkipToNextOnPlayer:player];
                    return;
                }
                if (!s->_autoplayCoreSyncInFlight && s->_cachedAutoplayItems.count > 0) {
                    [s enqueueAutoplayBatchOnPlayer:player skipOnQueued:YES startedAt:startedAt];
                    return;
                }
                if (s->_loadingAutoplaySeedKey.length > 0 || s->_autoplayCoreSyncInFlight) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [weakSelf pollSkipWhenAutoplayReadyOnPlayer:player startedAt:startedAt triesLeft:triesLeft - 1];
                    });
                    return;
                }
                s->_autoplaySkipPending = NO;
            } on:dispatch_get_main_queue()];
            return;
        } @catch (__unused NSException *e) {}
    }
    _autoplaySkipPending = NO;
}

- (BOOL)interceptSkipToNextForAutoplayOnPlayer:(id<SPTPlayer>)player {
    if (_bypassAutoplaySkipIntercept || !player) return NO;
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    if (!st.track || _hasRemainingContextTracks || ![self isAutoplayAllowedForState:st]) return NO;

    NSArray *rawFut = ([st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    if ([self trackListHasPlayableNextTrack:rawFut]) return NO;

    CFTimeInterval now = CACurrentMediaTime();
    if (_autoplaySkipPending && (now - _autoplaySkipStartedAt) < 3.0) {
        return YES;
    }

    if (_cachedAutoplayItems.count == 0) {
        if (!_loadingAutoplaySeedKey.length) return NO;
        _autoplaySkipPending = YES;
        _autoplaySkipStartedAt = now;
        [self pollSkipWhenAutoplayReadyOnPlayer:player startedAt:now triesLeft:12];
        return YES;
    }

    _autoplaySkipPending = YES;
    _autoplaySkipStartedAt = now;
    if (_autoplayCoreSyncInFlight && (now - _autoplayCoreSyncStartedAt) < 10.0) {
        [self pollSkipWhenAutoplayReadyOnPlayer:player startedAt:now triesLeft:12];
        return YES;
    }
    [self enqueueAutoplayBatchOnPlayer:player skipOnQueued:YES startedAt:now];
    return YES;
}

- (void)syncAutoplayToCoreIfNeededWithState:(SPTPlayerState *)state {
    SPTPlayerState *st = state ?: SGPlayerState() ?: _uncappedState;
    if (!st.track) return;

    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL allowAutoplay = [self isAutoplayAllowedForState:st];

    BOOL hasNativeAutoplay = NO;
    NSUInteger activeInjectedInState = 0;
    NSArray *rawFut = ([st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    NSUInteger futOcc = 0;
    for (id obj in rawFut) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        if (SGRIsDelimiterTrack(t)) break;
        NSString *u = SGURIString(t.URI);
        if (!u.length) continue;
        NSString *futKey = SGRQueueKeyForPlayerTrack(t, futOcc++);
        NSString *uid = SGRTrackUID(t);
        if ((uid.length && [_injectedAutoplayUIDs containsObject:uid]) || [self isPendingUnclaimedAutoplayTrack:t]) {
            activeInjectedInState++;
        } else if (SGRIsAutoplayTrack(t) && !SGRIsUserQueuedTrack(t)) {
            NSString *plainUIDKey = uid.length ? [NSString stringWithFormat:@"%@|%@", u, uid] : nil;
            if ([_deletedKeys containsObject:futKey] || (plainUIDKey && [_deletedKeys containsObject:plainUIDKey])) continue;
            hasNativeAutoplay = YES;
        }
    }

    BOOL shouldInject = (allowAutoplay && !_hasRemainingContextTracks && !hasNativeAutoplay && _cachedAutoplayItems.count > 0);
    if (!shouldInject) {
        BOOL shouldStrip = (_injectedAutoplayUIDs.count > 0 ||
                            [self hasPendingUnclaimedAutoplay] ||
                            (!autoplayOn && (_lastAutoplayFutureURIs.count > 0 || [self isAutoplayTrackInTrackList:rawFut])));
        if (shouldStrip) {
            [self stripInjectedAutoplayFromCoreWithState:st triesLeft:3];
        }
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if ((_autoplayCoreSyncInFlight && (now - _autoplayCoreSyncStartedAt) < 10.0) ||
        (_autoplayCoreStripInFlight && (now - _autoplayCoreStripStartedAt) < 10.0) ||
        activeInjectedInState >= 4) return;

    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    [self enqueueAutoplayBatchOnPlayer:player skipOnQueued:NO startedAt:now];
}

- (BOOL)hasPlayableAutoplayNext {
    if (!SGFlag(SGRKeyQueueAutoplay, YES)) return NO;
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    if (!st.track || ![self isAutoplayAllowedForState:st]) return NO;
    if (_hasRemainingContextTracks) return NO;
    for (SGRQueueItem *it in _continuePlayingItems) {
        if (!it.uri.length || [it.uri hasPrefix:@"spotify:delimiter"]) continue;
        if (it.key.length && ([_deletedKeys containsObject:it.key] || [_playedAutoplayKeys containsObject:it.key])) continue;
        if (_nowPlayingItem.uri.length && [it.uri isEqualToString:_nowPlayingItem.uri]) continue;
        return YES;
    }
    for (SGRQueueItem *ap in _cachedAutoplayItems) {
        if (!ap.uri.length || !ap.key.length) continue;
        if ([_deletedKeys containsObject:ap.key] || [_playedAutoplayKeys containsObject:ap.key]) continue;
        if (_nowPlayingItem.uri.length && [ap.uri isEqualToString:_nowPlayingItem.uri]) continue;
        return YES;
    }
    return NO;
}

- (BOOL)prepareNextAutoplayItemForImmediateSkip:(id<SPTPlayer>)player {
    if (!player) player = (id<SPTPlayer>)SGPlayer();
    if (!player) return NO;
    SGRQueueItem *targetItem = nil;
    for (SGRQueueItem *it in _continuePlayingItems) {
        if (!it.uri.length || [it.uri hasPrefix:@"spotify:delimiter"]) continue;
        if (it.key.length && ([_deletedKeys containsObject:it.key] || [_playedAutoplayKeys containsObject:it.key])) continue;
        if (_nowPlayingItem.uri.length && [it.uri isEqualToString:_nowPlayingItem.uri]) continue;
        targetItem = it;
        break;
    }
    if (!targetItem) {
        for (SGRQueueItem *ap in _cachedAutoplayItems) {
            if (!ap.uri.length || !ap.key.length) continue;
            if ([_deletedKeys containsObject:ap.key] || [_playedAutoplayKeys containsObject:ap.key]) continue;
            if (_nowPlayingItem.uri.length && [ap.uri isEqualToString:_nowPlayingItem.uri]) continue;
            targetItem = ap;
            break;
        }
    }
    if (!targetItem) return NO;

    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    Class trackCls = NSClassFromString(@"SPTPlayerTrack");
    if ([wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] &&
        [trackCls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) {
        SPTPlayerTrack *fresh = SGRMakeQueueTrackForInjection(targetItem);
        if (fresh) {
            SGRQueueWrapper *wrapper = [[wrapperCls alloc] initWithPlayer:player];
            if ([wrapperCls instancesRespondToSelector:@selector(queueTrackPlayNext:)]) {
                [wrapper queueTrackPlayNext:fresh];
                if (targetItem.key.length) [_playedAutoplayKeys addObject:targetItem.key];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    (void)wrapper;
                });
                return YES;
            }
        }
    }
    return NO;
}

@end

BOOL SGRQueueInterceptSkipToNextForAutoplay(id<SPTPlayer> player) {
    if (!SGRPlayerQueueInlineEnabled() || !NSThread.isMainThread) return NO;
    return [[SGRQueueSession shared] interceptSkipToNextForAutoplayOnPlayer:player];
}

BOOL SGRQueueHasPlayableAutoplayNext(void) {
    if (!SGRPlayerQueueInlineEnabled()) return NO;
    return atomic_load_explicit(&sg_hasPlayableAutoplayNext, memory_order_relaxed);
}

BOOL SGRQueueIsEndOfQueueOnlyReasons(id reasons) {
    if (!reasons || ![reasons respondsToSelector:@selector(count)] || [reasons count] == 0) return YES;
    for (id r in (id<NSFastEnumeration>)reasons) {
        NSString *s = [r isKindOfClass:NSString.class] ? (NSString *)r : nil;
        if (!s.length) return NO;
        NSString *low = s.lowercaseString;
        if (![low containsString:@"no_next"] && ![low containsString:@"empty"] && ![low containsString:@"end_of"]) {
            return NO;
        }
    }
    return YES;
}

BOOL SGRQueuePrepareNextAutoplayItemForImmediateSkip(id<SPTPlayer> player) {
    if (!SGRPlayerQueueInlineEnabled() || !NSThread.isMainThread) return NO;
    return [[SGRQueueSession shared] prepareNextAutoplayItemForImmediateSkip:player];
}

#pragma mark - Explicit "E" Badge

static UIImage *SGRRenderExplicitBadgeImage(CGFloat side, CGFloat cornerRadius, CGFloat fillAlpha) {
    CGSize size = CGSizeMake(side, side);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.0, 0.0, side, side) cornerRadius:cornerRadius];
        [[UIColor colorWithWhite:1.0 alpha:fillAlpha] setFill];
        [bg fill];

        // Vector "E" knockout scaled to 12.33 pt Explicit badge:
        // Spine = 4 px (1.33 pt), 3 bars = 3 px (1.00 pt) each, counters = 4 px & 5 px tall, rounded terminals.
        CGFloat s = side / 12.3333;
        CGFloat r = 0.28 * s;
        CGContextSetBlendMode(ctx.CGContext, kCGBlendModeDestinationOut);
        [[UIColor blackColor] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 3.17 * s, 1.3333 * s, 6.00 * s) cornerRadius:r] fill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 3.17 * s, 4.3333 * s, 1.00 * s) cornerRadius:r] fill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 5.67 * s, 4.0000 * s, 1.00 * s) cornerRadius:r] fill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 8.17 * s, 4.3333 * s, 1.00 * s) cornerRadius:r] fill];
    }];
}

static UIImage *SGRExplicitBadgeImageNP(void) {
    static UIImage *badge = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ badge = SGRRenderExplicitBadgeImage(12.0, 2.50, 0.62); });
    return badge;
}

static UIImage *SGRExplicitBadgeImageRow(void) {
    static UIImage *badge = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ badge = SGRRenderExplicitBadgeImage(12.0, 2.50, 0.56); });
    return badge;
}

#pragma mark - SGRQueueRowView

@class SGRQueueRowView;

@protocol SGRQueueRowViewDelegate <NSObject>
- (void)queueRowDidTap:(SGRQueueRowView *)row;
- (void)queueRowWillBeginSwipe:(SGRQueueRowView *)row;
- (void)queueRowDidCommitDelete:(SGRQueueRowView *)row;
- (void)queueRowDidCommitPlayNext:(SGRQueueRowView *)row;
- (void)queueRowHandlePan:(UIGestureRecognizer *)pan forRow:(SGRQueueRowView *)row;
- (UIMenu *)queueRowContextMenuForRow:(SGRQueueRowView *)row;
- (UIViewController *)queueRowPreviewControllerForRow:(SGRQueueRowView *)row;
- (void)queueRowDidCommitPreviewActionForRow:(SGRQueueRowView *)row animator:(id<UIContextMenuInteractionCommitAnimating>)animator;
- (void)queueRowContextMenuDidEndForRow:(SGRQueueRowView *)row animator:(id<UIContextMenuInteractionAnimating>)animator;
- (void)queueRowDidToggleSelection:(SGRQueueRowView *)row;
@optional
- (BOOL)queueRowCanTap:(SGRQueueRowView *)row;
@end

@interface SGRQueueRowView : UIView <UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate>
@property (nonatomic, weak) id<SGRQueueRowViewDelegate> delegate;
@property (nonatomic, strong) SGRQueueItem *item;
@property (nonatomic, assign) NSInteger rowIndex;
@property (nonatomic, assign) BOOL isHistory;
@property (nonatomic, assign) BOOL isUserQueue;
@property (nonatomic, assign) BOOL showsHandle;
@property (nonatomic, assign, readonly) BOOL isSwipeParked;
@property (nonatomic, strong, readonly) UIImageView *artView;
@property (nonatomic, weak, readonly) UIContextMenuInteraction *menuInteraction;
@property (nonatomic, assign) CGFloat sideMargin;
@property (nonatomic, assign) BOOL isEditMode;
@property (nonatomic, assign) BOOL isSelectedForEdit;

- (void)configureWithItem:(SGRQueueItem *)item isHistory:(BOOL)isHistory rowIndex:(NSInteger)rowIndex;
- (void)setSelectedForEdit:(BOOL)selected animated:(BOOL)animated;
- (void)updateCheckmarkAppearanceAnimated:(BOOL)animated;
- (void)prepareForDeletionAnimation;
- (void)closeSwipeAnimated:(BOOL)animated;
@end

@implementation SGRQueueRowView {
    UIView *_highlightBand;
    UIView *_rowContentView;
    UIView *_editCheckmarkView;
    UIImageView *_editCheckmarkIconView;
    UIImageView *_artView;
    UILabel *_titleLabel;
    UIImageView *_explicitView;
    UILabel *_subtitleLabel;
    UIView *_handleHitView;
    CAShapeLayer *_handleBarsLayer;

    UIView *_deleteCapsuleView;
    UIImageView *_deleteIconView;

    UIView *_playNextCapsuleView;
    UIImageView *_playNextIconView;

    UIPanGestureRecognizer *_swipePan;
    UIPanGestureRecognizer *_reorderPan;
    UILongPressGestureRecognizer *_reorderLongPress;
    UIImpactFeedbackGenerator *_swipeImpactGen;
    CGFloat _swipeOffsetX;
    CGFloat _panStartOffsetX;
    BOOL _isSwipeParked;
    BOOL _committedFullSwipe;
    BOOL _playNextArmed;
    BOOL _isDeleting;
    BOOL _isCommittingPlayNext;
    __weak UIContextMenuInteraction *_menuInteraction;
    NSString *_loadedArtURL;
}

static UIColor *SGRQueueDeleteRedColor(void) {
    return [UIColor colorWithRed:255.0/255.0 green:56.0/255.0 blue:61.0/255.0 alpha:1.0];
}

static UIColor *SGRQueuePlayNextGreenColor(void) {
    return [UIColor colorWithRed:29.0/255.0 green:185.0/255.0 blue:84.0/255.0 alpha:1.0];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    self.backgroundColor = UIColor.clearColor;

    _highlightBand = [[UIView alloc] initWithFrame:self.bounds];
    _highlightBand.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    _highlightBand.alpha = 0.0;
    _highlightBand.userInteractionEnabled = NO;
    _highlightBand.accessibilityElementsHidden = YES;
    [self addSubview:_highlightBand];

    _deleteCapsuleView = [[UIView alloc] initWithFrame:CGRectZero];
    _deleteCapsuleView.backgroundColor = SGRQueueDeleteRedColor();
    _deleteCapsuleView.layer.cornerCurve = kCACornerCurveCircular;
    _deleteCapsuleView.clipsToBounds = YES;
    _deleteCapsuleView.alpha = 0.0;
    _deleteCapsuleView.hidden = YES;
    UITapGestureRecognizer *delTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDeleteCapsuleTap:)];
    [_deleteCapsuleView addGestureRecognizer:delTap];
    [self addSubview:_deleteCapsuleView];

    static UIImage *minusImg;
    static dispatch_once_t minusOnce;
    dispatch_once(&minusOnce, ^{
        UIImageSymbolConfiguration *sizeCfg = [UIImageSymbolConfiguration configurationWithPointSize:18.0 weight:UIImageSymbolWeightMedium];
        UIImageSymbolConfiguration *palCfg = [UIImageSymbolConfiguration configurationWithPaletteColors:@[SGRQueueDeleteRedColor(), UIColor.whiteColor]];
        UIImageSymbolConfiguration *cfg = [sizeCfg configurationByApplyingConfiguration:palCfg];
        minusImg = [[UIImage systemImageNamed:@"minus.circle.fill" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    });
    _deleteIconView = [[UIImageView alloc] initWithImage:minusImg];
    _deleteIconView.contentMode = UIViewContentModeCenter;
    _deleteIconView.frame = CGRectMake(0, 0, 22.0, 22.0);
    _deleteIconView.userInteractionEnabled = NO;
    _deleteIconView.accessibilityElementsHidden = YES;
    [_deleteCapsuleView addSubview:_deleteIconView];

    _playNextCapsuleView = [[UIView alloc] initWithFrame:CGRectZero];
    _playNextCapsuleView.backgroundColor = SGRQueuePlayNextGreenColor();
    _playNextCapsuleView.layer.cornerCurve = kCACornerCurveCircular;
    _playNextCapsuleView.clipsToBounds = YES;
    _playNextCapsuleView.alpha = 0.0;
    _playNextCapsuleView.hidden = YES;
    UITapGestureRecognizer *pnTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePlayNextCapsuleTap:)];
    [_playNextCapsuleView addGestureRecognizer:pnTap];
    [self addSubview:_playNextCapsuleView];

    static UIImage *pnImg;
    static dispatch_once_t pnOnce;
    dispatch_once(&pnOnce, ^{
        UIImageSymbolConfiguration *pnCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5 weight:UIImageSymbolWeightSemibold];
        pnImg = [[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward" withConfiguration:pnCfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    });
    _playNextIconView = [[UIImageView alloc] initWithImage:pnImg];
    _playNextIconView.contentMode = UIViewContentModeScaleAspectFit;
    _playNextIconView.frame = CGRectMake(0, 0, 22.0, 22.0);
    _playNextIconView.userInteractionEnabled = NO;
    _playNextIconView.accessibilityElementsHidden = YES;
    [_playNextCapsuleView addSubview:_playNextIconView];

    _rowContentView = [[UIView alloc] initWithFrame:self.bounds];
    _rowContentView.backgroundColor = UIColor.clearColor;
    [self addSubview:_rowContentView];

    _editCheckmarkView = [[UIView alloc] initWithFrame:CGRectMake(kSideMargin, 13.0, 22.0, 22.0)];
    _editCheckmarkView.layer.cornerRadius = 11.0;
    _editCheckmarkView.layer.borderWidth = 1.5;
    _editCheckmarkView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
    _editCheckmarkView.backgroundColor = UIColor.clearColor;
    _editCheckmarkView.userInteractionEnabled = NO;
    _editCheckmarkView.accessibilityElementsHidden = YES;
    _editCheckmarkView.hidden = YES;
    _editCheckmarkView.alpha = 0.0;
    [_rowContentView addSubview:_editCheckmarkView];

    static UIImage *checkImg;
    static dispatch_once_t checkOnce;
    dispatch_once(&checkOnce, ^{
        UIImageSymbolConfiguration *checkCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightBold];
        checkImg = [[UIImage systemImageNamed:@"checkmark" withConfiguration:checkCfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    _editCheckmarkIconView = [[UIImageView alloc] initWithImage:checkImg];
    _editCheckmarkIconView.tintColor = SGRInkOnAccent(SGRPlayerLitColor());
    _editCheckmarkIconView.frame = CGRectMake(5.0, 5.0, 12.0, 12.0);
    _editCheckmarkIconView.contentMode = UIViewContentModeScaleAspectFit;
    _editCheckmarkIconView.alpha = 0.0;
    [_editCheckmarkView addSubview:_editCheckmarkIconView];

    _artView = [[UIImageView alloc] initWithFrame:CGRectMake(kSideMargin, 4.0, 48.0, 48.0)];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = SGRRadiusThumb;
    _artView.layer.cornerCurve = kCACornerCurveContinuous;
    _artView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    [_rowContentView addSubview:_artView];

    _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _titleLabel.font = SGRQueueFont(17.0, UIFontWeightRegular);
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_rowContentView addSubview:_titleLabel];

    _explicitView = [[UIImageView alloc] initWithImage:SGRExplicitBadgeImageRow()];
    _explicitView.contentMode = UIViewContentModeScaleAspectFit;
    _explicitView.hidden = YES;
    _explicitView.layer.compositingFilter = @"plusL";
    [_rowContentView addSubview:_explicitView];

    _subtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _subtitleLabel.font = SGRQueueFont(13.0, UIFontWeightRegular);
    _subtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _subtitleLabel.layer.compositingFilter = @"plusL";
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [_rowContentView addSubview:_subtitleLabel];

    _handleHitView = [[UIView alloc] initWithFrame:CGRectZero];
    _handleHitView.backgroundColor = UIColor.clearColor;
    [_rowContentView addSubview:_handleHitView];

    static CGPathRef sharedBarsPath;
    static dispatch_once_t barsOnce;
    dispatch_once(&barsOnce, ^{
        // Apple Music 3-bar grab handle: 21.5 pt wide, 1.67 pt (5 px) bar thickness, 4.67 pt (14 px) center-to-center pitch -> 11.0 pt height
        // Centered inside 32.0 pt touch hitbox (barLeft = (32.0 - 21.5) * 0.5 = 5.25 pt).
        CGFloat barLeft = 5.25, barW = 21.5, barH = 5.0 / 3.0, barPitch = 14.0 / 3.0;
        CGFloat barTop = 18.33;
        UIBezierPath *bars = [UIBezierPath bezierPath];
        for (int i = 0; i < 3; i++) {
            CGRect r = CGRectMake(barLeft, barTop + i * barPitch, barW, barH);
            [bars appendPath:[UIBezierPath bezierPathWithRoundedRect:r cornerRadius:barH * 0.5]];
        }
        sharedBarsPath = CGPathRetain(bars.CGPath);
    });
    _handleBarsLayer = [CAShapeLayer layer];
    _handleBarsLayer.fillColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _handleBarsLayer.compositingFilter = @"plusL";
    _handleBarsLayer.path = sharedBarsPath;
    [_handleHitView.layer addSublayer:_handleBarsLayer];

    _reorderPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleReorderPan:)];
    _reorderPan.delegate = self;
    [_handleHitView addGestureRecognizer:_reorderPan];

    _reorderLongPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleReorderPan:)];
    _reorderLongPress.minimumPressDuration = 0.14;
    _reorderLongPress.allowableMovement = CGFLOAT_MAX;
    _reorderLongPress.delegate = self;
    [_handleHitView addGestureRecognizer:_reorderLongPress];

    _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipePan:)];
    _swipePan.delegate = self;
    [self addGestureRecognizer:_swipePan];

    UITapGestureRecognizer *rowTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleRowTap:)];
    rowTap.cancelsTouchesInView = NO;
    [rowTap requireGestureRecognizerToFail:_swipePan];
    [rowTap requireGestureRecognizerToFail:_reorderPan];
    [rowTap requireGestureRecognizerToFail:_reorderLongPress];
    [_rowContentView addGestureRecognizer:rowTap];

    UIContextMenuInteraction *menuInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    _menuInteraction = menuInteraction;
    [_rowContentView addInteraction:menuInteraction];

    return self;
}

- (UIImageView *)artView {
    return _artView;
}

- (UIContextMenuInteraction *)menuInteraction {
    return _menuInteraction;
}

- (BOOL)isSwipeParked {
    return _isSwipeParked;
}

- (void)configureWithItem:(SGRQueueItem *)item isHistory:(BOOL)isHistory rowIndex:(NSInteger)rowIndex {
    _item = item;
    _isHistory = isHistory;
    _rowIndex = rowIndex;
    _showsHandle = !isHistory;
    _handleHitView.hidden = isHistory;
    if (!_isDeleting) {
        _reorderPan.enabled = !isHistory;
        _reorderLongPress.enabled = !isHistory;
        _swipePan.enabled = YES;
    }
    SGRApplyQueueArtworkCorners(_artView.layer, SGRItemIsPodcastArt(item), 48.0, SGRRadiusThumb, YES);
    if (!_isCommittingPlayNext && !_isSwipeParked && !_isDeleting && fabs(_swipeOffsetX) < 0.5) {
        _playNextArmed = NO;
        _playNextCapsuleView.hidden = YES;
        _playNextCapsuleView.alpha = 0.0;
        _deleteCapsuleView.hidden = YES;
        _deleteCapsuleView.alpha = 0.0;
    }

    NSString *trackTitle = item.title.length ? item.title : SGL(@"Unknown Track");
    _titleLabel.text = trackTitle;
    _subtitleLabel.text = item.artist ?: @"";
    _explicitView.hidden = !item.isExplicit;

    self.isAccessibilityElement = YES;
    NSString *trackArtist = item.artist.length ? [NSString stringWithFormat:SGL(@", by %@"), item.artist] : @"";
    NSString *explicitTag = item.isExplicit ? SGL(@", Explicit") : @"";
    self.accessibilityLabel = [NSString stringWithFormat:@"%@%@%@", trackTitle, trackArtist, explicitTag];
    self.accessibilityHint = isHistory ? SGL(@"Plays track from history. Swipe right to play next.") : SGL(@"Plays track. Swipe right to play next, swipe left to delete, or drag handle to reorder.");
    self.transform = CGAffineTransformIdentity;
    UIAccessibilityTraits traits = UIAccessibilityTraitButton;
    if (_isEditMode && _isSelectedForEdit) traits |= UIAccessibilityTraitSelected;
    self.accessibilityTraits = traits;

    NSURL *artURL = item.artworkURL;
    NSString *urlKey = artURL.absoluteString ?: @"";
    if (urlKey.length) {
        if (![urlKey isEqualToString:_loadedArtURL] || !_artView.image) {
            _loadedArtURL = [urlKey copy];
            UIImage *cached = [SGRQueueImageCache() objectForKey:urlKey];
            if (cached) {
                _artView.image = cached;
            } else {
                _artView.image = nil;
                NSString *expected = _loadedArtURL;
                __weak typeof(self) weakSelf = self;
                SGRLoadQueueArtwork(artURL, ^(UIImage *image) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf || ![strongSelf->_loadedArtURL isEqualToString:expected]) return;
                    if (image) strongSelf->_artView.image = image;
                });
            }
        }
    } else {
        _loadedArtURL = nil;
        if ([item.uri isEqualToString:[SGRQueueSession shared].nowPlayingItem.uri]) {
            _artView.image = SGRNowPlayingArtwork(NULL, NULL);
        } else {
            _artView.image = nil;
        }
    }
    _editCheckmarkView.hidden = !_isEditMode;
    if (_isEditMode) {
        [self updateCheckmarkAppearanceAnimated:NO];
    }
    [self setNeedsLayout];
}

- (void)prepareForDeletionAnimation {
    _isDeleting = YES;
    _swipeImpactGen = nil;
    _swipePan.enabled = NO;
    _reorderPan.enabled = NO;
    _reorderLongPress.enabled = NO;
    self.userInteractionEnabled = NO;
}

- (void)updateCheckmarkAppearanceAnimated:(BOOL)animated {
    BOOL selected = _isSelectedForEdit;
    UIColor *accent = SGRPlayerLitColor();
    UIColor *ink = SGRInkOnAccent(accent);
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        if (selected) {
            s->_editCheckmarkView.backgroundColor = accent;
            s->_editCheckmarkView.layer.borderWidth = 0.0;
            s->_editCheckmarkView.layer.borderColor = UIColor.clearColor.CGColor;
            s->_editCheckmarkIconView.tintColor = ink;
            s->_editCheckmarkIconView.alpha = 1.0;
        } else {
            s->_editCheckmarkView.backgroundColor = UIColor.clearColor;
            s->_editCheckmarkView.layer.borderWidth = 1.5;
            s->_editCheckmarkView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
            s->_editCheckmarkIconView.tintColor = ink;
            s->_editCheckmarkIconView.alpha = 0.0;
        }
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)setIsSelectedForEdit:(BOOL)isSelectedForEdit {
    [self setSelectedForEdit:isSelectedForEdit animated:NO];
}

- (void)setSelectedForEdit:(BOOL)selected animated:(BOOL)animated {
    _isSelectedForEdit = selected;
    UIAccessibilityTraits traits = UIAccessibilityTraitButton;
    if (_isEditMode && selected) traits |= UIAccessibilityTraitSelected;
    self.accessibilityTraits = traits;
    [self updateCheckmarkAppearanceAnimated:animated];
    if (animated && selected && !SGRReduceMotion()) {
        _editCheckmarkView.transform = CGAffineTransformMakeScale(0.80, 0.80);
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0.6 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s) s->_editCheckmarkView.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        _editCheckmarkView.transform = CGAffineTransformIdentity;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_isDeleting) return;

    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    _highlightBand.frame = self.bounds;
    _rowContentView.frame = CGRectMake(_swipeOffsetX, 0, w, h);

    CGFloat margin = (_sideMargin > 1.0) ? _sideMargin : kPortraitDefaultSideMargin;
    CGFloat editOffset = _isEditMode ? 32.0 : 0.0;
    if (_isEditMode) _editCheckmarkView.hidden = NO;
    _editCheckmarkView.alpha = _isEditMode ? 1.0 : 0.0;
    _editCheckmarkView.frame = CGRectMake(margin, 13.0, 22.0, 22.0);

    CGFloat artY = 0.0;
    CGFloat artX = margin + editOffset;
    _artView.frame = CGRectMake(artX, artY, 48.0, 48.0);

    // 3-line handle inside _handleHitView (barLeft = 5.25, barW = 21.5, centered in 32.0 pt touch hitbox).
    CGFloat barW = 21.5;
    CGFloat handleTouchW = 32.0;
    _handleHitView.frame = CGRectMake(w - margin - 26.75, 0.0, handleTouchW, 48.0);

    CGFloat textLeft = artX + 48.0 + 12.0;
    CGFloat maxRight = _showsHandle ? (w - margin - barW - 12.0) : (w - margin);
    CGFloat availW = MAX(40.0, maxRight - textLeft);

    BOOL hasExp = !_explicitView.hidden;
    BOOL hasSub = (_subtitleLabel.text.length > 0);
    CGFloat badgeGap = 6.5;
    CGFloat badgeW = hasExp ? (12.0 + badgeGap) : 0.0;
    CGSize naturalTitle = [_titleLabel sizeThatFits:CGSizeMake(availW - badgeW, 22.0)];
    CGFloat titleW = MIN(availW - badgeW, ceil(naturalTitle.width));

    CGFloat rowTitleY = hasSub ? (_isHistory ? 3.5 : 4.0) : 13.0;
    _titleLabel.frame = CGRectMake(textLeft, rowTitleY, titleW, 22.0);
    if (hasExp) {
        _explicitView.frame = CGRectMake(textLeft + titleW + badgeGap, rowTitleY + 4.33, 12.0, 12.0);
    }
    _subtitleLabel.frame = CGRectMake(textLeft, (_isHistory ? 25.5 : 26.3), availW, 18.0);

    [self layoutDeleteCapsule];
    [self layoutPlayNextCapsule];
}

- (void)layoutPlayNextCapsule {
    CGFloat absOffset = _swipeOffsetX;
    if (absOffset < 6.0) {
        _playNextCapsuleView.alpha = 0.0;
        if ([UIView inheritedAnimationDuration] <= 0.0) {
            _playNextCapsuleView.hidden = YES;
        }
        return;
    }
    _playNextCapsuleView.hidden = NO;
    CGFloat w = self.bounds.size.width;
    CGFloat margin = (_sideMargin > 1.0) ? _sideMargin : kPortraitDefaultSideMargin;
    CGFloat artMidY = 24.0;
    CGFloat capLeft = 9.0;
    CGFloat capRight = MIN(w - 9.0, margin + absOffset - 8.0);
    CGFloat availableW = MAX(18.0, capRight - capLeft);
    CGFloat t = MIN(1.0, MAX(0.0, (absOffset - 6.0) / (kPlayNextTriggerOffset - 6.0)));
    CGFloat eased = 1.0 - (1.0 - t) * (1.0 - t);
    CGFloat capH = MIN(availableW, 18.0 + 28.0 * eased);
    CGFloat capW = availableW;
    _playNextCapsuleView.frame = CGRectMake(capLeft, artMidY - capH * 0.5, capW, capH);
    _playNextCapsuleView.layer.cornerRadius = capH * 0.5;
    _playNextCapsuleView.alpha = MIN(1.0, t * 1.45);
    if (_playNextArmed) {
        _playNextCapsuleView.backgroundColor = SGRQueuePlayNextGreenColor();
    } else {
        _playNextCapsuleView.backgroundColor = [UIColor colorWithRed:(18.0 + (29.0 - 18.0) * eased) / 255.0
                                                               green:(96.0 + (185.0 - 96.0) * eased) / 255.0
                                                                blue:(48.0 + (84.0 - 48.0) * eased) / 255.0
                                                               alpha:1.0];
    }
    _playNextIconView.center = CGPointMake(capW * 0.5, capH * 0.5);
    if (!_playNextArmed) {
        CGFloat iconScale = 0.55 + 0.45 * eased;
        _playNextIconView.transform = CGAffineTransformMakeScale(iconScale, iconScale);
    }
}

- (void)layoutDeleteCapsule {
    CGFloat absOffset = -_swipeOffsetX;
    if (absOffset < 6.0) {
        _deleteCapsuleView.alpha = 0.0;
        if ([UIView inheritedAnimationDuration] <= 0.0) {
            _deleteCapsuleView.hidden = YES;
        }
        return;
    }
    _deleteCapsuleView.hidden = NO;

    CGFloat w = self.bounds.size.width;
    CGFloat artMidY = 24.0;
    CGFloat capRight = w - 9.0;
    CGFloat parkAbs = fabs(kSwipeParkOffset);
    CGFloat t = MIN(1.0, MAX(0.0, (absOffset - 6.0) / (parkAbs - 6.0)));
    CGFloat eased = 1.0 - (1.0 - t) * (1.0 - t);
    CGFloat capH = _committedFullSwipe ? 46.0 : (10.0 + 36.0 * eased);
    CGFloat capW = MIN(capRight - 9.0, MAX(capH, absOffset));
    // Early emerge grows centered inside the parked pill slot (del_16.png), then tracks the sliding row 1:1 (del_20..del_25.png).
    CGFloat pillX = (absOffset <= parkAbs)
        ? ((capRight - parkAbs * 0.5) - capW * 0.5)
        : (capRight - capW);
    if (pillX + capW > capRight) pillX = capRight - capW;
    if (pillX < 9.0) pillX = 9.0;
    _deleteCapsuleView.frame = CGRectMake(pillX, artMidY - capH * 0.5, capW, capH);
    _deleteCapsuleView.layer.cornerRadius = capH * 0.5;
    _deleteCapsuleView.alpha = _committedFullSwipe ? 1.0 : MIN(1.0, t * 1.35);
    _deleteCapsuleView.backgroundColor = SGRQueueDeleteRedColor();
    // Icon stays dead-center until committed, then anchors 45pt from the left edge of the stretched pill (del_25.png).
    CGFloat iconX = _committedFullSwipe ? MIN(capW * 0.5, 45.0) : (capW * 0.5);
    _deleteIconView.center = CGPointMake(iconX, capH * 0.5);
    CGFloat iconScale = _committedFullSwipe ? 1.0 : (0.45 + 0.55 * eased);
    _deleteIconView.transform = CGAffineTransformMakeScale(iconScale, iconScale);
}

#pragma mark - Gestures (Swipe-to-Delete, Reorder, Tap, Context Menu)

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _swipePan) {
        if (_isEditMode || _isDeleting || _isCommittingPlayNext) return NO;
        CGPoint vel = [_swipePan velocityInView:self];
        if (fabs(vel.x) <= fabs(vel.y) * 1.15) return NO;
        if (_isHistory && !_isSwipeParked && vel.x < 0.0) return NO;
        return YES;
    }
    if (gestureRecognizer == _reorderPan || gestureRecognizer == _reorderLongPress) {
        if (_isHistory || _isDeleting || _isCommittingPlayNext || _isSwipeParked) return NO;
        return YES;
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if ((gestureRecognizer == _reorderPan && otherGestureRecognizer == _reorderLongPress) ||
        (gestureRecognizer == _reorderLongPress && otherGestureRecognizer == _reorderPan)) {
        return YES;
    }
    return NO;
}

- (void)handleReorderPan:(UIGestureRecognizer *)pan {
    [self.delegate queueRowHandlePan:pan forRow:self];
}

- (void)handleSwipePan:(UIPanGestureRecognizer *)pan {
    if (_isDeleting || _isCommittingPlayNext) return;
    CGFloat w = MAX(320.0, self.bounds.size.width);
    CGFloat deleteThreshold = -(w * kSwipeCommitRatio);
    __weak typeof(self) weakSelf = self;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            [self.delegate queueRowWillBeginSwipe:self];
            _panStartOffsetX = _swipeOffsetX;
            _committedFullSwipe = NO;
            _playNextArmed = NO;
            _swipeImpactGen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [_swipeImpactGen prepare];
            _deleteCapsuleView.transform = CGAffineTransformIdentity;
            _deleteIconView.transform = CGAffineTransformIdentity;
            _playNextCapsuleView.transform = CGAffineTransformIdentity;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint trans = [pan translationInView:self];
            CGFloat prevX = _swipeOffsetX;
            CGFloat rawX = _panStartOffsetX + trans.x;
            if (_isHistory) rawX = MAX(0.0, rawX);
            if ((prevX < 0.0 && rawX >= 0.0) || (prevX > 0.0 && rawX <= 0.0)) {
                _committedFullSwipe = NO;
                _playNextArmed = NO;
                _deleteCapsuleView.transform = CGAffineTransformIdentity;
                _deleteIconView.transform = CGAffineTransformIdentity;
                _playNextCapsuleView.transform = CGAffineTransformIdentity;
                _playNextIconView.transform = CGAffineTransformIdentity;
            }
            if (rawX >= 0.0) {
                _committedFullSwipe = NO;
                _swipeOffsetX = SGRSwipeRubberBand(rawX, kPlayNextTriggerOffset);
                BOOL nowArmed = (rawX >= kPlayNextTriggerOffset);
                if (nowArmed != _playNextArmed) {
                    _playNextArmed = nowArmed;
                    if (nowArmed) {
                        [_swipeImpactGen impactOccurredWithIntensity:1.0];
                        [_swipeImpactGen prepare];
                        _playNextIconView.transform = CGAffineTransformMakeScale(1.22, 1.22);
                        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0.6 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
                            __strong typeof(weakSelf) s = weakSelf;
                            if (s && s->_playNextArmed) s->_playNextIconView.transform = CGAffineTransformIdentity;
                        } completion:nil];
                    }
                }
                _rowContentView.frame = CGRectMake(_swipeOffsetX, 0, w, self.bounds.size.height);
                [self layoutDeleteCapsule];
                [self layoutPlayNextCapsule];
            } else {
                _playNextArmed = NO;
                BOOL nowCommitted = (rawX <= deleteThreshold);
                _swipeOffsetX = MAX(-w, rawX);
                if (nowCommitted != _committedFullSwipe) {
                    _committedFullSwipe = nowCommitted;
                    [_swipeImpactGen impactOccurredWithIntensity:(nowCommitted ? 1.0 : 0.45)];
                    [_swipeImpactGen prepare];
                    if (nowCommitted) {
                        _deleteIconView.transform = CGAffineTransformMakeScale(1.24, 1.24);
                    }
                    [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
                        __strong typeof(weakSelf) s = weakSelf;
                        if (!s) return;
                        s->_rowContentView.frame = CGRectMake(s->_swipeOffsetX, 0, w, s.bounds.size.height);
                        [s layoutDeleteCapsule];
                        [s layoutPlayNextCapsule];
                        if (s->_committedFullSwipe) s->_deleteIconView.transform = CGAffineTransformIdentity;
                    } completion:nil];
                } else {
                    _rowContentView.frame = CGRectMake(_swipeOffsetX, 0, w, self.bounds.size.height);
                    [self layoutDeleteCapsule];
                    [self layoutPlayNextCapsule];
                }
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            CGPoint vel = [pan velocityInView:self];
            _swipeImpactGen = nil;
            if (_swipeOffsetX >= 0.0) {
                BOOL flicked = (pan.state == UIGestureRecognizerStateEnded && _swipeOffsetX >= kPlayNextFlickOffset && vel.x >= kPlayNextFlickVelocity);
                BOOL armed = (pan.state == UIGestureRecognizerStateEnded && _playNextArmed);
                if (armed || flicked) {
                    [self commitPlayNextWithHaptic:!armed];
                } else {
                    [self closeSwipeAnimated:YES];
                }
            } else {
                BOOL ended = (pan.state == UIGestureRecognizerStateEnded);
                if (ended && (_committedFullSwipe || (_swipeOffsetX < kSwipeDeleteFlickOffset && vel.x < kSwipeDeleteFlickVelocity))) {
                    [self commitDeleteWithStretch:!_committedFullSwipe];
                } else if (ended && (_swipeOffsetX < -34.0 || vel.x < -220.0)) {
                    [self parkSwipeAtOffset:kSwipeParkOffset width:w capsule:_deleteCapsuleView];
                } else {
                    [self closeSwipeAnimated:YES];
                }
            }
            break;
        }
        default:
            break;
    }
}

- (void)parkSwipeAtOffset:(CGFloat)parkX width:(CGFloat)w capsule:(UIView *)capsule {
    _isSwipeParked = YES;
    _committedFullSwipe = NO;
    _swipeOffsetX = parkX;
    __weak typeof(self) weakSelf = self;
    __weak UIView *weakCapsule = capsule;
    [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_rowContentView.frame = CGRectMake(parkX, 0, w, s.bounds.size.height);
        [s layoutDeleteCapsule];
        [s layoutPlayNextCapsule];
    } completion:^(BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        __strong UIView *c = weakCapsule;
        if (!finished || !s || !c || !s->_isSwipeParked || s->_isDeleting || s->_isCommittingPlayNext) return;
        if ((parkX > 0.0) != (s->_swipeOffsetX > 0.0)) return;
        [UIView animateWithDuration:0.18 animations:^{
            c.transform = CGAffineTransformIdentity;
        }];
    }];
}

- (void)closeSwipeAnimated:(BOOL)animated {
    if (_isDeleting || _isCommittingPlayNext) return;
    BOOL wasRight = (_swipeOffsetX > 0.0);
    _isSwipeParked = NO;
    _committedFullSwipe = NO;
    _playNextArmed = NO;
    _swipeOffsetX = 0.0;
    _deleteCapsuleView.transform = CGAffineTransformIdentity;
    _deleteIconView.transform = CGAffineTransformIdentity;
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_rowContentView.frame = CGRectMake(0, 0, s.bounds.size.width, s.bounds.size.height);
        if (wasRight) {
            CGRect pf = s->_playNextCapsuleView.frame;
            s->_playNextCapsuleView.frame = CGRectMake(9.0, 24.0 - pf.size.height * 0.5, 0.0, pf.size.height);
            s->_playNextIconView.center = CGPointMake(-12.0, pf.size.height * 0.5);
            s->_playNextCapsuleView.alpha = 0.0;
        }
        [s layoutDeleteCapsule];
        if (!wasRight) [s layoutPlayNextCapsule];
    };
    void (^finish)(BOOL) = ^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_isSwipeParked || s->_isDeleting || s->_isCommittingPlayNext) return;
        if (fabs(s->_swipeOffsetX) < 6.0) {
            s->_deleteCapsuleView.hidden = YES;
            s->_playNextCapsuleView.hidden = YES;
            s->_playNextCapsuleView.alpha = 0.0;
            s->_playNextCapsuleView.transform = CGAffineTransformIdentity;
            s->_playNextIconView.transform = CGAffineTransformIdentity;
        }
    };
    if (animated) {
        [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:finish];
    } else {
        apply();
        finish(YES);
    }
}

- (void)handleDeleteCapsuleTap:(__unused UITapGestureRecognizer *)tap {
    if (_isDeleting || _isCommittingPlayNext) return;
    [self commitDeleteWithStretch:YES];
}

- (void)handlePlayNextCapsuleTap:(__unused UITapGestureRecognizer *)tap {
    if (_isDeleting || _isCommittingPlayNext) return;
    [self commitPlayNextWithHaptic:YES];
}

- (void)commitPlayNextWithHaptic:(BOOL)needsHaptic {
    if (_isDeleting || _isCommittingPlayNext) return;
    if (needsHaptic) {
        UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [gen impactOccurred];
    }
    _isCommittingPlayNext = YES;
    _isSwipeParked = NO;
    _committedFullSwipe = NO;
    _playNextArmed = NO;
    _swipeImpactGen = nil;
    _swipeOffsetX = 0.0;
    [self.delegate queueRowDidCommitPlayNext:self];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.34 delay:0.0 usingSpringWithDamping:0.78 initialSpringVelocity:0.4 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) inner = weakSelf;
        if (!inner) return;
        inner->_rowContentView.frame = CGRectMake(0, 0, inner.bounds.size.width, inner.bounds.size.height);
        CGRect pf = inner->_playNextCapsuleView.frame;
        inner->_playNextCapsuleView.frame = CGRectMake(9.0, 24.0 - pf.size.height * 0.5, 0.0, pf.size.height);
        inner->_playNextIconView.center = CGPointMake(-12.0, pf.size.height * 0.5);
        inner->_playNextCapsuleView.alpha = 0.0;
        [inner layoutDeleteCapsule];
    } completion:^(__unused BOOL finished) {
        __strong typeof(weakSelf) inner = weakSelf;
        if (!inner) return;
        inner->_playNextCapsuleView.hidden = YES;
        inner->_playNextCapsuleView.alpha = 0.0;
        inner->_playNextCapsuleView.transform = CGAffineTransformIdentity;
        inner->_playNextIconView.transform = CGAffineTransformIdentity;
        inner->_deleteCapsuleView.hidden = YES;
        inner->_isCommittingPlayNext = NO;
    }];
}

- (void)commitDeleteWithStretch:(BOOL)needsStretch {
    if (_isDeleting) return;
    _isDeleting = YES;
    _isSwipeParked = NO;
    _swipeImpactGen = nil;
    _deleteCapsuleView.transform = CGAffineTransformIdentity;
    _deleteIconView.transform = CGAffineTransformIdentity;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    __weak typeof(self) weakSelf = self;

    if (needsStretch) {
        _committedFullSwipe = YES;
        _swipeOffsetX = -w;
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_rowContentView.frame = CGRectMake(-w - 20.0, 0, w, h);
            CGFloat capH = 46.0;
            CGFloat capY = 24.0 - capH * 0.5;
            CGFloat capW = w - 18.0;
            s->_deleteCapsuleView.frame = CGRectMake(9.0, capY, capW, capH);
            s->_deleteCapsuleView.layer.cornerRadius = capH * 0.5;
            s->_deleteIconView.center = CGPointMake(45.0, capH * 0.5);
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (s) [s.delegate queueRowDidCommitDelete:s];
        }];
    } else {
        [self.delegate queueRowDidCommitDelete:self];
    }
}

- (void)handleRowTap:(__unused UITapGestureRecognizer *)tap {
    if (_isDeleting || _isCommittingPlayNext) return;
    if (_isEditMode) {
        if ([self.delegate respondsToSelector:@selector(queueRowDidToggleSelection:)]) {
            [self.delegate queueRowDidToggleSelection:self];
        }
        return;
    }
    if (_isSwipeParked) {
        [self closeSwipeAnimated:YES];
        return;
    }
    if ([self.delegate respondsToSelector:@selector(queueRowCanTap:)] && ![self.delegate queueRowCanTap:self]) {
        return;
    }
    _highlightBand.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25 animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) s->_highlightBand.alpha = 0.0;
    }];
    [self.delegate queueRowDidTap:self];
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location {
    if (_isEditMode || _isSwipeParked || _isDeleting || _isCommittingPlayNext) return nil;
    if (_showsHandle && _handleHitView && !_handleHitView.hidden && location.x >= CGRectGetMinX(_handleHitView.frame)) {
        return nil;
    }
    id<NSCopying> identifier = self.item.key.length ? self.item.key : (self.item.uri.length ? self.item.uri : nil);
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:identifier previewProvider:^UIViewController * _Nullable{
        return [weakSelf.delegate queueRowPreviewControllerForRow:weakSelf];
    } actionProvider:^UIMenu * _Nullable(__unused NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return [weakSelf.delegate queueRowContextMenuForRow:weakSelf];
    }];
}

- (UITargetedPreview *)targetedPreviewForContextMenu {
    if (!_rowContentView.window || self.bounds.size.width < 1.0) return nil;
    CGFloat w = self.bounds.size.width;
    CGFloat margin = (_sideMargin > 1.0) ? _sideMargin : kPortraitDefaultSideMargin;
    CGFloat padX = MAX(6.0, margin - 8.0);
    CGRect previewRect = CGRectMake(padX, 0.0, MAX(120.0, w - padX * 2.0), 48.0);
    UIPreviewParameters *params = [[UIPreviewParameters alloc] init];
    params.backgroundColor = UIColor.clearColor;
    params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:previewRect cornerRadius:12.0];
    return [[UITargetedPreview alloc] initWithView:_rowContentView parameters:params];
}

- (UITargetedPreview *)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction previewForHighlightingMenuWithConfiguration:(__unused UIContextMenuConfiguration *)configuration {
    return [self targetedPreviewForContextMenu];
}

- (UITargetedPreview *)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction previewForDismissingMenuWithConfiguration:(__unused UIContextMenuConfiguration *)configuration {
    return [self targetedPreviewForContextMenu];
}

- (void)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction willPerformPreviewActionForMenuWithConfiguration:(__unused UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionCommitAnimating>)animator {
    animator.preferredCommitStyle = UIContextMenuInteractionCommitStyleDismiss;
    if ([self.delegate respondsToSelector:@selector(queueRowDidCommitPreviewActionForRow:animator:)]) {
        [self.delegate queueRowDidCommitPreviewActionForRow:self animator:animator];
    }
}

- (void)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction willEndForConfiguration:(__unused UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    if ([self.delegate respondsToSelector:@selector(queueRowContextMenuDidEndForRow:animator:)]) {
        [self.delegate queueRowContextMenuDidEndForRow:self animator:animator];
    }
}

@end

#pragma mark - SGRQueuePreviewViewController

@interface SGRQueuePreviewViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) SGRQueueItem *item;
@property (nonatomic, strong) UIImage *artImage;
@property (nonatomic, copy) void (^tapHandler)(void);
@end

static CGFloat SGRMeasuredWrappedTextHeight(NSString *text, UIFont *font, CGFloat width, NSUInteger maxLines) {
    if (!text.length || !font || maxLines == 0) return 0.0;
    CGFloat singleH = ceil(font.lineHeight);
    if (maxLines == 1) return singleH;
    CGFloat maxH = ceil(font.lineHeight * (CGFloat)maxLines + 2.0);
    CGFloat measuredH = ceil([text boundingRectWithSize:CGSizeMake(MAX(1.0, width), maxH + 2.0)
                                                options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                             attributes:@{NSFontAttributeName: font}
                                                context:nil].size.height);
    return MIN(maxH, MAX(singleH, measuredH));
}

@implementation SGRQueuePreviewViewController {
    UIImageView *_artView;
    CALayer *_rimOverlay;
    UILabel *_metaLabel;
    UIImageView *_explicitView;
    UILabel *_titleLabel;
    UILabel *_artistLabel;
    UILabel *_secondaryLabel;
    UIImageView *_chevView;
    id _metaObserver;
    BOOL _renderedPodcastExtended;
}

- (void)dealloc {
    if (_metaObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_metaObserver];
        _metaObserver = nil;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    UITapGestureRecognizer *cardTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handlePreviewCardTap:)];
    cardTap.delegate = self;
    cardTap.cancelsTouchesInView = NO;
    cardTap.delaysTouchesBegan = NO;
    cardTap.delaysTouchesEnded = NO;
    [self.view addGestureRecognizer:cardTap];
    // Fixed dark appearance matching Spotify's dark surface
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    // Solid opaque #1C1C1E (Apple Music / Apple Podcasts dark preview card surface) with 32pt concentric continuous corners
    self.view.backgroundColor = [UIColor colorWithRed:(28.0 / 255.0) green:(28.0 / 255.0) blue:(30.0 / 255.0) alpha:1.0];
    self.view.layer.cornerRadius = 32.0;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.clipsToBounds = YES;

    BOOL isPodcast = SGRItemIsPodcastArt(self.item);

    _artView = [[UIImageView alloc] initWithFrame:CGRectMake(16.0, 16.0, 92.0, 92.0)];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    SGRApplyQueueArtworkCorners(_artView.layer, isPodcast, 92.0, kQueuePreviewAlbumArtRadius, YES);
    CGFloat previewArtRadius = _artView.layer.cornerRadius;
    _artView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _artView.userInteractionEnabled = NO;
    _artView.accessibilityElementsHidden = YES;
    _artView.image = self.artImage;
    if (!self.artImage && self.item.artworkURL) {
        __weak typeof(_artView) weakArt = _artView;
        SGRLoadQueueArtwork(self.item.artworkURL, ^(UIImage *loaded) {
            __strong typeof(weakArt) strongArt = weakArt;
            if (strongArt && loaded) strongArt.image = loaded;
        });
    }
    [self.view addSubview:_artView];

    // Delicate refractive rim over artwork matching Apple Music / Apple Podcasts
    CGFloat screenScale = [UIScreen mainScreen].scale ?: 2.0;
    CGFloat strokeW = 1.0 / screenScale;
    _rimOverlay = [CALayer layer];
    _rimOverlay.frame = _artView.frame;
    _rimOverlay.cornerRadius = previewArtRadius;
    _rimOverlay.cornerCurve = _artView.layer.cornerCurve;
    _rimOverlay.masksToBounds = YES;

    CAGradientLayer *rimGrad = [CAGradientLayer layer];
    rimGrad.frame = _artView.bounds;
    rimGrad.startPoint = CGPointMake(0.0, 0.0);
    rimGrad.endPoint = CGPointMake(1.0, 1.0);
    rimGrad.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:0.08].CGColor,
                       (id)[UIColor colorWithWhite:1.0 alpha:0.01].CGColor,
                       (id)[UIColor colorWithWhite:1.0 alpha:0.01].CGColor,
                       (id)[UIColor colorWithWhite:1.0 alpha:0.05].CGColor];
    rimGrad.locations = @[@0.0, @0.35, @0.65, @1.0];

    CAShapeLayer *rimMask = [CAShapeLayer layer];
    rimMask.fillColor = nil;
    rimMask.strokeColor = UIColor.whiteColor.CGColor;
    rimMask.lineWidth = strokeW;
    CGRect rimRect = CGRectInset(_artView.bounds, strokeW * 0.5, strokeW * 0.5);
    rimMask.frame = rimGrad.bounds;
    rimMask.path = [UIBezierPath bezierPathWithRoundedRect:rimRect cornerRadius:MAX(0.0, previewArtRadius - strokeW * 0.5)].CGPath;
    rimGrad.mask = rimMask;

    [_rimOverlay addSublayer:rimGrad];
    [self.view.layer addSublayer:_rimOverlay];

    _titleLabel = [[UILabel alloc] init];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.numberOfLines = 2;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.accessibilityElementsHidden = YES;
    [self.view addSubview:_titleLabel];

    _secondaryLabel = [[UILabel alloc] init];
    _secondaryLabel.numberOfLines = 2;
    _secondaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _secondaryLabel.userInteractionEnabled = NO;
    _secondaryLabel.accessibilityElementsHidden = YES;
    [self.view addSubview:_secondaryLabel];

    if (isPodcast) {
        _metaLabel = [[UILabel alloc] init];
        _metaLabel.userInteractionEnabled = NO;
        _metaLabel.accessibilityElementsHidden = YES;
        [self.view addSubview:_metaLabel];

        static UIImage *podcastBadge;
        static dispatch_once_t badgeOnce;
        dispatch_once(&badgeOnce, ^{
            podcastBadge = SGRRenderExplicitBadgeImage(11.0, 2.2, 0.60);
        });
        _explicitView = [[UIImageView alloc] initWithImage:podcastBadge];
        _explicitView.contentMode = UIViewContentModeScaleAspectFit;
        _explicitView.hidden = YES;
        _explicitView.userInteractionEnabled = NO;
        _explicitView.accessibilityElementsHidden = YES;
        [self.view addSubview:_explicitView];
    } else {
        UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:17.0 weight:UIImageSymbolWeightSemibold];
        UIColor *chevColor = [UIColor colorWithWhite:1.0 alpha:0.30];
        UIImage *chevImg = [[UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg] imageWithTintColor:chevColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        _chevView = [[UIImageView alloc] initWithImage:chevImg];
        _chevView.contentMode = UIViewContentModeCenter;
        _chevView.userInteractionEnabled = NO;
        _chevView.accessibilityElementsHidden = YES;
        [self.view addSubview:_chevView];

        _artistLabel = [[UILabel alloc] init];
        _artistLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _artistLabel.userInteractionEnabled = NO;
        _artistLabel.accessibilityElementsHidden = YES;
        [self.view addSubview:_artistLabel];
    }

    [self applyContentAndLayoutAnimated:NO];

    if (isPodcast && !_renderedPodcastExtended && self.item.uri.length) {
        NSString *episodeURI = self.item.uri;
        __weak typeof(self) weakSelf = self;
        _metaObserver = [NSNotificationCenter.defaultCenter addObserverForName:SGRQueueSessionDidUpdateNotification
                                                                        object:nil
                                                                         queue:nil
                                                                    usingBlock:^(__unused NSNotification *note) {
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || s->_renderedPodcastExtended) return;
                SGRResolvedTrackMeta *meta = [[SGRQueueSession shared] resolvedMetadataForURI:episodeURI];
                if (!meta || !meta.fetchedExtended) return;
                if (meta.title.length) s.item.title = meta.title;
                if (meta.artist.length) s.item.artist = meta.artist;
                if (meta.albumTitle.length) s.item.albumTitle = meta.albumTitle;
                if (meta.albumURI.length) s.item.albumURI = meta.albumURI;
                if (meta.episodeDescription.length) s.item.episodeDescription = meta.episodeDescription;
                if (meta.publishDate) {
                    s.item.publishDate = meta.publishDate;
                    s.item.publishDateHasTime = meta.publishDateHasTime;
                }
                s.item.isExplicit = meta.isExplicit;
                if (!s->_artView.image && meta.artworkURL) {
                    __weak typeof(s->_artView) weakArt = s->_artView;
                    SGRLoadQueueArtwork(meta.artworkURL, ^(UIImage *loaded) {
                        __strong typeof(weakArt) strongArt = weakArt;
                        if (strongArt && loaded) strongArt.image = loaded;
                    });
                }
                [s applyContentAndLayoutAnimated:YES];
            });
        }];
    }
}

- (void)applyContentAndLayoutAnimated:(BOOL)animated {
    CGFloat screenW = [UIScreen mainScreen].bounds.size.width;
    CGFloat maxCardW = MIN(343.0, screenW - 32.0);
    CGFloat artSide = 92.0;
    CGFloat textX = 16.0 + artSide + 16.5; // 124.5 pt matching Apple Music / Apple Podcasts gap
    UIColor *secondaryGray = [UIColor colorWithRed:(152.0 / 255.0) green:(152.0 / 255.0) blue:(159.0 / 255.0) alpha:1.0];

    BOOL isPodcast = SGRItemIsPodcastArt(self.item);
    NSString *rawTitle = self.item.title.length ? self.item.title : (isPodcast ? SGL(@"Episode") : @"Track");
    SGRResolvedTrackMeta *cachedMeta = (isPodcast && self.item.uri.length) ? [[SGRQueueSession shared] resolvedMetadataForURI:self.item.uri] : nil;
    if (isPodcast && cachedMeta.fetchedExtended) {
        _renderedPodcastExtended = YES;
        if (_metaObserver) {
            [NSNotificationCenter.defaultCenter removeObserver:_metaObserver];
            _metaObserver = nil;
        }
    }

    CGFloat cardW = 0.0;
    CGFloat cardH = 124.0;
    CGFloat textW = 0.0;
    CGFloat totalTextH = 0.0;
    CGFloat textY = 0.0;

    if (isPodcast) {
        NSDate *pubDate = self.item.publishDate ?: cachedMeta.publishDate;
        BOOL hasTime = self.item.publishDate ? self.item.publishDateHasTime : cachedMeta.publishDateHasTime;
        NSString *relDate = SGRRelativeEpisodeDateString(pubDate, hasTime);
        BOOL isExplicit = self.item.isExplicit || (cachedMeta.fetchedExtended && cachedMeta.isExplicit);
        NSString *descText = self.item.episodeDescription.length ? self.item.episodeDescription : (cachedMeta.episodeDescription ?: @"");
        if (!descText.length) descText = self.item.artist.length ? self.item.artist : (self.item.albumTitle ?: @"");

        UIFont *metaFont = SGRQueueFont(12.5, UIFontWeightMedium);
        UIFont *titleFont = SGRQueueDisplayFont(16.0, UIFontWeightRegular);
        UIFont *descFont = SGRQueueFont(13.5, UIFontWeightRegular);

        NSString *metaText = (relDate.length && isExplicit) ? [relDate stringByAppendingString:@" ·"] : (relDate ?: @"");
        CGFloat badgeSide = isExplicit ? 11.0 : 0.0;
        CGFloat badgeGap = (relDate.length && isExplicit) ? 5.0 : 0.0;
        CGFloat metaMeasureW = (metaText.length ? ceil([metaText sizeWithAttributes:@{NSFontAttributeName: metaFont}].width) : 0.0) + badgeGap + badgeSide;
        CGFloat titleMeasureW = ceil([rawTitle sizeWithAttributes:@{NSFontAttributeName: titleFont}].width);
        CGFloat descMeasureW = descText.length ? ceil([descText sizeWithAttributes:@{NSFontAttributeName: descFont}].width) : 0.0;
        CGFloat maxSingleW = MAX(metaMeasureW, MAX(titleMeasureW, descMeasureW));

        CGFloat fixedRightPadding = 16.0;
        cardW = MAX(240.0, MIN(maxCardW, ceil(textX + maxSingleW + fixedRightPadding)));
        textW = (cardW - fixedRightPadding) - textX;

        CGFloat metaH = (relDate.length || isExplicit) ? ceil(metaFont.lineHeight) : 0.0;
        CGFloat titleH = SGRMeasuredWrappedTextHeight(rawTitle, titleFont, textW, 2);
        CGFloat descH = SGRMeasuredWrappedTextHeight(descText, descFont, textW, 2);

        CGFloat gapMeta = metaH > 0.0 ? 2.0 : 0.0;
        CGFloat gapDesc = descH > 0.0 ? 3.0 : 0.0;
        totalTextH = metaH + gapMeta + titleH + gapDesc + descH;
        cardH = MAX(124.0, totalTextH + 24.0);
        textY = round((cardH - totalTextH) * 0.5);
        self.preferredContentSize = CGSizeMake(cardW, cardH);

        void (^update)(void) = ^{
            self->_artView.frame = CGRectMake(16.0, round((cardH - artSide) * 0.5), artSide, artSide);
            self->_rimOverlay.frame = self->_artView.frame;

            CGFloat curY = textY;
            if (metaH > 0.0) {
                self->_metaLabel.font = metaFont;
                self->_metaLabel.textColor = secondaryGray;
                self->_metaLabel.text = metaText;
                CGFloat maxMetaW = MAX(0.0, textW - badgeGap - badgeSide);
                CGFloat metaW = metaText.length ? MIN(maxMetaW, ceil([metaText sizeWithAttributes:@{NSFontAttributeName: metaFont}].width)) : 0.0;
                self->_metaLabel.frame = CGRectMake(textX, curY, metaW, metaH);
                self->_metaLabel.hidden = !metaText.length;

                self->_explicitView.hidden = !isExplicit;
                if (isExplicit) {
                    CGFloat badgeX = textX + (metaText.length ? (metaW + badgeGap) : 0.0);
                    CGFloat badgeY = curY + round((metaH - badgeSide) * 0.5);
                    self->_explicitView.frame = CGRectMake(badgeX, badgeY, badgeSide, badgeSide);
                }
                curY += metaH + gapMeta;
            } else {
                self->_metaLabel.hidden = YES;
                self->_explicitView.hidden = YES;
            }

            self->_titleLabel.text = rawTitle;
            self->_titleLabel.font = titleFont;
            self->_titleLabel.frame = CGRectMake(textX, curY, textW, titleH);
            curY += titleH + gapDesc;

            self->_secondaryLabel.text = descText;
            self->_secondaryLabel.font = descFont;
            self->_secondaryLabel.textColor = secondaryGray;
            self->_secondaryLabel.hidden = (descH <= 0.0);
            self->_secondaryLabel.frame = CGRectMake(textX, curY, textW, descH);
        };

        if (animated) {
            [UIView transitionWithView:self.view duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction animations:update completion:nil];
        } else {
            update();
        }

        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (relDate.length) [parts addObject:relDate];
        if (rawTitle.length) [parts addObject:rawTitle];
        if (isExplicit) [parts addObject:SGL(@"Explicit")];
        if (descText.length) [parts addObject:descText];
        self.view.isAccessibilityElement = YES;
        self.view.accessibilityLabel = [parts componentsJoinedByString:@", "];
        self.view.accessibilityHint = SGL(@"Double tap to view episode");
        self.view.accessibilityTraits = UIAccessibilityTraitButton;
        return;
    }

    // Song preview card (matching Apple Music's song_card)
    UIFont *titleFont = SGRQueueDisplayFont(17.0, UIFontWeightSemibold);
    UIFont *artistFont = SGRQueueFont(15.0, UIFontWeightRegular);
    UIFont *albumFont = SGRQueueFont(13.0, UIFontWeightRegular);
    NSString *artistText = self.item.artist ?: @"";
    NSString *albumText = self.item.albumTitle ?: @"";

    CGFloat titleMeasureW = ceil([rawTitle sizeWithAttributes:@{NSFontAttributeName: titleFont}].width);
    CGFloat artistMeasureW = artistText.length ? ceil([artistText sizeWithAttributes:@{NSFontAttributeName: artistFont}].width) : 0.0;
    CGFloat albumMeasureW = albumText.length ? ceil([albumText sizeWithAttributes:@{NSFontAttributeName: albumFont}].width) : 0.0;
    CGFloat maxSingleW = MAX(titleMeasureW, MAX(artistMeasureW, albumMeasureW));

    CGSize chevSize = _chevView.image ? _chevView.image.size : CGSizeMake(8.0, 14.5);
    CGFloat fixedRightPadding = 10.0 + chevSize.width + 13.0;
    cardW = MAX(240.0, MIN(maxCardW, ceil(textX + maxSingleW + fixedRightPadding)));
    textW = (cardW - fixedRightPadding) - textX;

    CGFloat titleH = SGRMeasuredWrappedTextHeight(rawTitle, titleFont, textW, 2);
    CGFloat artistH = artistText.length ? ceil(artistFont.lineHeight) : 0.0;
    CGFloat albumH = SGRMeasuredWrappedTextHeight(albumText, albumFont, textW, 2);

    CGFloat gap1 = artistH > 0.0 ? 2.0 : 0.0;
    CGFloat gap2 = 0.0; // Natural descender/ascender spacing gives Apple Music's crisp 4.66pt ink gap
    totalTextH = titleH + gap1 + artistH + gap2 + albumH;
    cardH = MAX(124.0, totalTextH + 24.0);
    self.preferredContentSize = CGSizeMake(cardW, cardH);

    _artView.frame = CGRectMake(16.0, round((cardH - artSide) * 0.5), artSide, artSide);
    _rimOverlay.frame = _artView.frame;
    _chevView.frame = CGRectMake(cardW - 13.0 - chevSize.width, round((cardH - chevSize.height) * 0.5), chevSize.width, chevSize.height);

    textY = round((cardH - totalTextH) * 0.5);
    _titleLabel.text = rawTitle;
    _titleLabel.font = titleFont;
    _titleLabel.frame = CGRectMake(textX, textY, textW, titleH);

    _artistLabel.hidden = (artistH <= 0.0);
    if (artistH > 0.0) {
        _artistLabel.text = artistText;
        _artistLabel.font = artistFont;
        _artistLabel.textColor = secondaryGray;
        _artistLabel.frame = CGRectMake(textX, textY + titleH + gap1, textW, artistH);
    }

    _secondaryLabel.hidden = (albumH <= 0.0);
    if (albumH > 0.0) {
        _secondaryLabel.text = albumText;
        _secondaryLabel.font = albumFont;
        _secondaryLabel.textColor = secondaryGray;
        _secondaryLabel.frame = CGRectMake(textX, textY + titleH + gap1 + artistH + gap2, textW, albumH);
    }

    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = [NSString stringWithFormat:@"%@, %@, %@", rawTitle, artistText, albumText];
    self.view.accessibilityHint = SGL(@"Double tap to view album");
    self.view.accessibilityTraits = UIAccessibilityTraitButton;
}

- (BOOL)gestureRecognizer:(__unused UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(__unused UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

- (void)handlePreviewCardTap:(__unused UITapGestureRecognizer *)tap {
    if (self.tapHandler) {
        self.tapHandler();
    }
}

@end

#pragma mark - SGRQueueView

static inline BOOL SGRIsDJSession(void) {
    if (SGRPlayerDJAvailable()) return YES;
    SGRQueueSession *session = [SGRQueueSession shared];
    if ([session.activeContextURI containsString:@"37i9dQZF1EYkqdzj48dyYq"]) return YES;
    if ([session.nowPlayingItem.uri containsString:@"spotify:playlist:37i9dQZF1EYkqdzj48dyYq"]) return YES;
    return NO;
}

@interface SGRQueueView () <UIScrollViewDelegate, SGRQueueRowViewDelegate, UIContextMenuInteractionDelegate, UIGestureRecognizerDelegate>
@end

@interface SGRQueuePassThroughView : UIView
@end

@implementation SGRQueuePassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}
@end

@interface SGRQueueView (SGRDragAutoScroll)
- (void)stopDragAutoScroll;
- (void)tickDragAutoScroll:(CADisplayLink *)link;
@end

@interface SGRQueueDisplayLinkProxy : NSObject
@property (nonatomic, weak) SGRQueueView *queueView;
- (instancetype)initWithQueueView:(SGRQueueView *)queueView;
- (void)tick:(CADisplayLink *)link;
@end

@implementation SGRQueueDisplayLinkProxy
- (instancetype)initWithQueueView:(SGRQueueView *)queueView {
    if ((self = [super init])) {
        _queueView = queueView;
    }
    return self;
}
- (void)tick:(CADisplayLink *)link {
    SGRQueueView *view = _queueView;
    if (view) {
        [view tickDragAutoScroll:link];
    } else {
        [link invalidate];
    }
}
@end

@implementation SGRQueueView {
    UIView *_viewportClipView;
    CAGradientLayer *_bottomFadeMask;
    UIScrollView *_scrollView;

    // Section 0: History
    UIView *_historyHeaderView;
    UILabel *_historyTitleLabel;
    UIButton *_historyClearButton;
    UIView *_historyRowsClipView;
    CAGradientLayer *_historyTopFadeMask;
    UIView *_historyRowsContainerView;
    NSMutableArray<SGRQueueRowView *> *_historyRowViews;
    NSMutableDictionary<NSString *, SGRQueueRowView *> *_historyRowsByKey;

    // Section 1: Now Playing Card (Clipped along y = 84.7pt so it never peeks above pinned 4-pill bar)
    UIView *_nowPlayingClipView;
    CAGradientLayer *_nowPlayingTopFadeMask;
    UIView *_nowPlayingCard;
    SGRShadowPlate *_npArtShadow;
    UIImageView *_npArtView;
    UIView *_npDetailsView;
    SGMarqueeLabel *_npTitleLabel;
    SGMarqueeLabel *_npArtistLabel;
    UIButton *_npDislikeButton;
    UIButton *_npStarButton;
    UIButton *_npMoreButton;
    UITapGestureRecognizer *_npCardTap;

    // Configurable Playback Mode Bar (Pinned at top of viewport when scrolling)
    UIView *_pillsBarView;
    UIButton *_pillButtons[kSGRQueueMaxPills];
    NSArray<NSNumber *> *_cachedActivePillKinds;

    // Section 2A: User Queue ("Queue" + "Clear", manually queued rows, and "+ Add Songs to Queue")
    UIView *_userQueueHeaderView;
    UILabel *_userQueueTitleLabel;
    UIButton *_userQueueClearButton;
    UIView *_userQueueRowsClipView;
    CAGradientLayer *_userQueueTopFadeMask;
    UIView *_userQueueRowsContainerView;
    UIControl *_addSongsRowControl;
    UIView *_addSongsPlusBox;
    UIImageView *_addSongsPlusIcon;
    UILabel *_addSongsLabel;
    NSMutableArray<SGRQueueRowView *> *_userQueueRowViews;
    NSMutableDictionary<NSString *, SGRQueueRowView *> *_userQueueRowsByKey;

    // Native Apple Music UIAlertController clear confirmation ("Are you sure you want to clear your queue/history?")
    __weak UIAlertController *_activeClearAlert;

    // Section 2B: Continue Playing Sticky Header & Rows
    UIView *_continueHeaderView;
    UIControl *_continueContextControl;
    UILabel *_continueTitleLabel;
    UILabel *_continueSubtitleLabel;
    UILabel *_emptyQueuePromptLabel;

    UIView *_queueRowsClipView;
    CAGradientLayer *_queueTopFadeMask;
    UIView *_queueRowsContainerView;
    UIView *_autoplaySubheaderView;
    UIImageView *_autoplaySubheaderIconView;
    UILabel *_autoplaySubheaderTitleLabel;
    UILabel *_autoplaySubheaderSubtitleLabel;
    NSMutableArray<SGRQueueRowView *> *_queueRowViews;
    NSMutableDictionary<NSString *, SGRQueueRowView *> *_queueRowsByKey;

    // Displayed Items
    SGRQueueItem *_currentItem;
    NSMutableArray<SGRQueueItem *> *_historyItems;
    NSMutableArray<SGRQueueItem *> *_userQueueItems;
    NSMutableArray<SGRQueueItem *> *_futureItems;
    NSString *_loadedNPArtURL;
    NSString *_lastNPTitleKey;
    NSString *_lastNPArtistKey;
    NSString *_lastNPSaveDislikeKey;
    NSString *_lastStateFingerprint;
    NSString *_lastRenderedContextURI;
    BOOL _lastRenderedShuffling;
    BOOL _transitionArtHidden;
    BOOL _usingLivePlayerHeader;
    CGFloat _headerOpacity;

    // Cached Pill Render Size, Fade Mask Geometry & Refresh Timer
    CGSize _lastPillRenderSize;
    CGFloat _lastBottomViewportH;
    CGFloat _lastBottomFadeH;
    NSTimer *_pillRefreshTimer;
    NSString *_lastSleepMenuKey;

    // Apple Music Scroll & Detent State (Up Next home = scrollY 0.0; History lives in [-histH, 0.0])
    CGPoint _initialDraggingOffset;
    BOOL _shouldPlayHapticFeedback;
    UIImpactFeedbackGenerator *_detentFeedbackGenerator;
    BOOL _didSetInitialOffset;
    CGFloat _pendingScrollOffset;
    BOOL _hasPendingScrollOffset;

    // Edit Mode & DJ Mode Controls
    BOOL _isEditMode;
    NSMutableSet<NSString *> *_selectedItemKeys;
    UIButton *_userQueueEditButton;
    UIButton *_userQueueDoneButton;
    UIButton *_continueEditButton;
    UIButton *_continueClearButton;
    UIButton *_continueDoneButton;
    UIButton *_nextDJSetButton;
    UIButton *_nextDJSetContinueButton;
    UIView *_editToolbarView;
    UIButton *_editMoveUpButton;
    UIButton *_editRemoveButton;
    UIView *_editMoveUpContent;
    UIView *_editRemoveContent;

    // Long-press preview tap & commit idempotency
    __weak UIContextMenuInteraction *_npCardMenu;
    NSUInteger _previewCommitSeq;
    NSUInteger _committedPreviewSeq;
    SGRQueueItem *_pendingPreviewCommitItem;
    NSUInteger _pendingPreviewCommitToken;


    // Drag-to-Reorder, Row Delete & Autoplay Toggle Animation State
    SGRQueueRowView *_draggingRow;
    UIView *_dragSnapshotView;
    UIView *_dragBlurView;
    __weak UIGestureRecognizer *_dragActiveGesture;
    __weak UIView *_dragContainerView;
    NSMutableArray<SGRQueueRowView *> *_dragRowViews;
    NSMutableArray<SGRQueueItem *> *_dragItemsList;
    BOOL _dragIsUQ;
    CGPoint _dragLastLocationInWindow;
    CADisplayLink *_dragAutoScrollLink;
    CFTimeInterval _dragLastTickTime;
    UIImpactFeedbackGenerator *_dragImpactGen;
    UISelectionFeedbackGenerator *_dragSelectionGen;
    NSInteger _dragCurrentIndex;
    CGFloat _dragGrabOffsetY;
    BOOL _isSettlingDrag;
    NSInteger _activeDeleteAnimations;
    BOOL _activeAutoplayToggleAnimation;
    BOOL _animatingAutoplayReveal;
    BOOL _animatingAutoplayFadeOut;
    BOOL _suppressSessionSyncDuringAutoplayTap;
    BOOL _lastRenderedAutoplayOn;
    NSUInteger _autoplayToggleGeneration;
    NSUInteger _dyingContinueRowsCount;
    NSUInteger _dyingContinueSplitIndex;
    NSMutableArray<SGRQueueRowView *> *_dyingContinueRows;
    NSMutableArray<SGRQueueRowView *> *_dyingRemoveRows;
    BOOL _animateNextBatchMoveSync;
    NSSet<NSString *> *_pendingMoveUpAnimatedKeys;
    NSAttributedString *_emptyPromptAutoplayOffText;
    NSAttributedString *_emptyPromptAutoplayOnText;
    NSAttributedString *_emptyPromptPodcastText;
    NSInteger _emptyPromptConfiguredMode;
    CGFloat _portraitSideMargin;
    BOOL _landscapeMode;
    BOOL _isPodcastMode;
    CGFloat _cachedPodcastHeaderBottom;
    NSUInteger _tapPlayToken;
    id _defaultsObserver;
    NSString *_lastObservedDefaultsSnapshot;
    os_unfair_lock _defaultsLock;
}

static NSString *SGRQueueDefaultsSnapshot(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [NSString stringWithFormat:@"%d|%ld|%d|%d|%d|%d|%d|%d|%d|%d|%d|%d|%.0f|%@|%@",
            SGFlag(SGRKeyQueueAutoplay, YES) ? 1 : 0,
            (long)SGRPlayerQueueHistoryMode(),
            SGRPlayerQueueSeparateSections() ? 1 : 0,
            SGRPlayerQueueShowAutoplayTipEnabled() ? 1 : 0,
            SGRPlayerQueueShowMusicButtons() ? 1 : 0,
            SGRPlayerQueueShowPodcastButtons() ? 1 : 0,
            SGRPlayerQueueInlineEnabled() ? 1 : 0,
            SGFlag(SGRKeyQueueLandscape, YES) ? 1 : 0,
            SGRPlayerHideOuterControlsEnabled() ? 1 : 0,
            SGRPlayerHidePodcastOuterControlsEnabled() ? 1 : 0,
            SGFlag(SGKeyAutoMix, NO) ? 1 : 0,
            (SGFlag(SGKeyDSP, NO) && SGFlag(SGKeyDSPReverb, NO)) ? 1 : 0,
            round([d objectForKey:SGKeyDSPReverbAmount] ? [d doubleForKey:SGKeyDSPReverbAmount] : 0.0),
            [[d arrayForKey:SGRKeyQueueButtonsLayout] ?: @[] description],
            [[d arrayForKey:SGRKeyQueuePodcastButtonsLayout] ?: @[] description]];
}

@synthesize portraitSideMargin = _portraitSideMargin;
@synthesize landscapeMode = _landscapeMode;
@synthesize usingLivePlayerHeader = _usingLivePlayerHeader;

+ (void)startSessionIfNeeded {
    [SGRQueueSession shared];
}

- (CGFloat)sideMargin {
    if (_landscapeMode) return kSideMargin;
    return (_portraitSideMargin > 1.0) ? _portraitSideMargin : kPortraitDefaultSideMargin;
}

- (void)setPortraitSideMargin:(CGFloat)portraitSideMargin {
    if (fabs(_portraitSideMargin - portraitSideMargin) < 0.25) return;
    _portraitSideMargin = portraitSideMargin;
    _lastPillRenderSize = CGSizeZero;
    [self setNeedsLayout];
}

- (void)setLandscapeMode:(BOOL)landscapeMode {
    if (_landscapeMode == landscapeMode) return;
    [self cancelActiveDrag];
    _landscapeMode = landscapeMode;
    [self refreshActivePillSlotsCache];
    _lastPillRenderSize = CGSizeZero;
    _lastSleepMenuKey = nil;
    if (_didSetInitialOffset && _scrollView) {
        [self applyHistoryInsetPreservingOffset];
    }
    [self syncLivePlayerHeaderMode];
    [self updatePlaybackPillsWithState:SGPlayerState()];
    [self updateNowPlayingCardWithItem:_currentItem subtitle:[SGRQueueSession shared].contextSubtitle];
    [self updatePillTimerForVisibility];
    [self setNeedsLayout];
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;

    [SGRQueueSession shared];

    _historyItems = [NSMutableArray array];
    _userQueueItems = [NSMutableArray array];
    _futureItems = [NSMutableArray array];
    _historyRowViews = [NSMutableArray array];
    _historyRowsByKey = [NSMutableDictionary dictionary];
    _userQueueRowViews = [NSMutableArray array];
    _userQueueRowsByKey = [NSMutableDictionary dictionary];
    _queueRowViews = [NSMutableArray array];
    _queueRowsByKey = [NSMutableDictionary dictionary];
    _dyingContinueRows = [NSMutableArray array];
    _dyingRemoveRows = [NSMutableArray array];
    _lastRenderedAutoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    _headerOpacity = 1.0;
    _selectedItemKeys = [NSMutableSet set];
    _emptyPromptConfiguredMode = -1;
    _dyingContinueSplitIndex = NSNotFound;

    _isPodcastMode = SGRIsPodcastState(SGPlayerState(), nil, [SGRQueueSession shared].activeContextURI);
    [self refreshActivePillSlotsCache];
    [self buildViewHierarchy];
    SGAddPlayerStateObserver(self);
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleNowPlayingArtworkChanged:) name:SGRNowPlayingArtworkDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleSessionUpdated:) name:SGRQueueSessionDidUpdateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handlePillsChanged:) name:SGRPlayerOuterControlsVisibilityDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handlePillsChanged:) name:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleAccentChanged:) name:SGRPlayerCoverAccentDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handlePlayerInfoUpdated:) name:SGRPlayerInfoDidUpdateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleSleepTimerChanged:) name:SGSleepTimerDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleSpeedPitchChanged:) name:SGPlayerSpeedPitchDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleAutoMixChanged:) name:SGAutoMixDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleReduceTransparencyChanged:) name:UIAccessibilityReduceTransparencyStatusDidChangeNotification object:nil];
    _defaultsLock = OS_UNFAIR_LOCK_INIT;
    _lastObservedDefaultsSnapshot = SGRQueueDefaultsSnapshot();
    __weak typeof(self) weakSelf = self;
    _defaultsObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                                       object:nil
                                                                        queue:nil
                                                                   usingBlock:^(__unused NSNotification *note) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        NSString *snap = SGRQueueDefaultsSnapshot();
        os_unfair_lock_lock(&s->_defaultsLock);
        BOOL same = [snap isEqualToString:s->_lastObservedDefaultsSnapshot];
        os_unfair_lock_unlock(&s->_defaultsLock);
        if (same) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ms = weakSelf;
            if (!ms) return;
            NSString *latestSnap = SGRQueueDefaultsSnapshot();
            os_unfair_lock_lock(&ms->_defaultsLock);
            BOOL latestSame = [latestSnap isEqualToString:ms->_lastObservedDefaultsSnapshot];
            if (!latestSame) ms->_lastObservedDefaultsSnapshot = [latestSnap copy];
            os_unfair_lock_unlock(&ms->_defaultsLock);
            if (latestSame) return;
            [ms handlePillsChanged:nil];
        });
    }];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
    return self;
}

- (void)dealloc {
    [self stopPillRefreshTimer];
    [self stopDragAutoScroll];
    if (_defaultsObserver) [NSNotificationCenter.defaultCenter removeObserver:_defaultsObserver];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}

- (SGRQueuePillKind)effectivePillKindForSlot:(NSUInteger)slot {
    if (!_cachedActivePillKinds) [self refreshActivePillSlotsCache];
    if (slot < _cachedActivePillKinds.count) {
        return (SGRQueuePillKind)[_cachedActivePillKinds[slot] integerValue];
    }
    return SGRQueuePillNone;
}

- (BOOL)hasActiveSleepTimerPill {
    BOOL timerActive = NO;
    SGRPlayerSleepTimerSummary(&timerActive);
    if (!timerActive) return NO;
    if (!_cachedActivePillKinds) [self refreshActivePillSlotsCache];
    for (NSNumber *k in _cachedActivePillKinds) {
        if ([k integerValue] == SGRQueuePillSleepTimer) return YES;
    }
    return NO;
}

- (void)updatePillTimerForVisibility {
    if (self.window && !self.hidden && self.alpha > 0.01 && [self hasActiveSleepTimerPill]) {
        [self startPillRefreshTimer];
    } else {
        [self stopPillRefreshTimer];
    }
}

- (void)setHidden:(BOOL)hidden {
    if (hidden) [self cancelActiveDrag];
    [super setHidden:hidden];
    [self updatePillTimerForVisibility];
}

- (void)setAlpha:(CGFloat)alpha {
    [super setAlpha:alpha];
    [self updatePillTimerForVisibility];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (self.window) {
        SGRPlayerMenuWatchProxy(_npMoreButton);
        [self refreshAccentDependentUIAnimated:NO];
        [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
    }
    [self updatePillTimerForVisibility];
}

- (void)startPillRefreshTimer {
    if (_pillRefreshTimer) return;
    __weak typeof(self) weakSelf = self;
    _pillRefreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(__unused NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.hidden || strongSelf.alpha < 0.01 || !strongSelf.window || ![strongSelf hasActiveSleepTimerPill]) {
            [strongSelf stopPillRefreshTimer];
            return;
        }
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
        [strongSelf updatePlaybackPillsWithState:SGPlayerState()];
    }];
    _pillRefreshTimer.tolerance = 0.1;
}

- (void)stopPillRefreshTimer {
    [_pillRefreshTimer invalidate];
    _pillRefreshTimer = nil;
}

- (void)refreshActivePillSlotsCache {
    BOOL includeOuter = _landscapeMode || (_isPodcastMode ? SGRPlayerHidePodcastOuterControlsEnabled() : SGRPlayerHideOuterControlsEnabled());
    NSMutableArray<NSNumber *> *kinds = [NSMutableArray arrayWithCapacity:kSGRQueueMaxPills];
    if (_isPodcastMode) {
        if (SGRPlayerQueueShowPodcastButtons()) {
            NSArray<NSString *> *activeButtons = SGRQueueActivePodcastButtonIDs();
            for (NSString *btnID in activeButtons) {
                if ([btnID isEqualToString:SGRQueueButtonSleepTimer]) {
                    [kinds addObject:@(SGRQueuePillSleepTimer)];
                } else if ([btnID isEqualToString:SGRQueueButtonSpeedPitch]) {
                    [kinds addObject:@(SGRQueuePillSpeedPitch)];
                } else if ([btnID isEqualToString:SGRQueueButtonAudioEffects]) {
                    [kinds addObject:@(SGRQueuePillAudioEffects)];
                }
            }
        }
        if (includeOuter) {
            if (![kinds containsObject:@(SGRQueuePillSleepTimer)]) [kinds addObject:@(SGRQueuePillSleepTimer)];
            if (![kinds containsObject:@(SGRQueuePillSpeedPitch)]) [kinds addObject:@(SGRQueuePillSpeedPitch)];
        }
    } else {
        if (includeOuter) {
            [kinds addObject:@(SGRQueuePillShuffle)];
            [kinds addObject:@(SGRQueuePillRepeat)];
        }
        if (SGRPlayerQueueShowMusicButtons()) {
            NSArray<NSString *> *activeButtons = SGRQueueActiveMusicButtonIDs();
            for (NSString *btnID in activeButtons) {
                if ([btnID isEqualToString:SGRQueueButtonAutoplay]) {
                    [kinds addObject:@(SGRQueuePillAutoplay)];
                } else if ([btnID isEqualToString:SGRQueueButtonAutoMix]) {
                    [kinds addObject:@(SGRQueuePillTransitions)];
                } else if ([btnID isEqualToString:SGRQueueButtonSleepTimer]) {
                    [kinds addObject:@(SGRQueuePillSleepTimer)];
                } else if ([btnID isEqualToString:SGRQueueButtonSpeedPitch]) {
                    [kinds addObject:@(SGRQueuePillSpeedPitch)];
                } else if ([btnID isEqualToString:SGRQueueButtonSongDNA]) {
                    [kinds addObject:@(SGRQueuePillSongDNA)];
                }
            }
        }
    }
    if (kinds.count > kSGRQueueMaxPills) {
        [kinds removeObjectsInRange:NSMakeRange(kSGRQueueMaxPills, kinds.count - kSGRQueueMaxPills)];
    }
    _cachedActivePillKinds = [kinds copy];
}

static CGFloat SGRQueueComputePillWidth(CGFloat containerWidth, CGFloat sideMargin, NSUInteger count, CGFloat *outGap) {
    CGFloat gap = 12.0;
    if (count == 5) gap = 10.0;
    else if (count == 6) gap = 8.0;
    else if (count >= 7) gap = 6.0;
    if (outGap) *outGap = gap;
    NSUInteger safeCount = MAX((NSUInteger)1, count);
    return floor(((containerWidth - sideMargin * 2.0 - gap * (safeCount - 1)) / (CGFloat)safeCount) * 4.0) * 0.25;
}

- (void)handleSleepTimerChanged:(__unused NSNotification *)note {
    _lastSleepMenuKey = nil;
    [self updatePlaybackPillsWithState:SGPlayerState()];
    [self updatePillTimerForVisibility];
}

- (void)handleSpeedPitchChanged:(__unused NSNotification *)note {
    [self updatePlaybackPillsWithState:SGPlayerState()];
}

- (void)handleAutoMixChanged:(__unused NSNotification *)note {
    [self updatePlaybackPillsWithState:SGPlayerState()];
}

static void SGRConfigureEditPillBackdrop(UIButton *btn);

- (void)handleReduceTransparencyChanged:(__unused NSNotification *)note {
    if (_editMoveUpButton) SGRConfigureEditPillBackdrop(_editMoveUpButton);
    if (_editRemoveButton) SGRConfigureEditPillBackdrop(_editRemoveButton);
    [self setNeedsLayout];
}

- (void)handlePillsChanged:(__unused NSNotification *)note {
    NSString *snap = SGRQueueDefaultsSnapshot();
    os_unfair_lock_lock(&_defaultsLock);
    _lastObservedDefaultsSnapshot = [snap copy];
    os_unfair_lock_unlock(&_defaultsLock);
    [self refreshActivePillSlotsCache];
    _lastPillRenderSize = CGSizeZero;
    _lastSleepMenuKey = nil;
    _lastStateFingerprint = nil;
    [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
    [self setNeedsLayout];
    [self updatePlaybackPillsWithState:SGPlayerState()];
    [self updatePillTimerForVisibility];
    if (self.window && self.bounds.size.width >= 100.0 && self.bounds.size.height >= 100.0) {
        [self layoutIfNeeded];
    }
}

- (void)handleNowPlayingArtworkChanged:(__unused NSNotification *)note {
    UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
    if (art) _npArtView.image = art;
}

- (void)handleSessionUpdated:(__unused NSNotification *)note {
    if (_suppressSessionSyncDuringAutoplayTap) return;
    SGRQueueSession *session = [SGRQueueSession shared];
    BOOL sessionShuffle = session.isShuffling;
    BOOL visible = (self.window != nil && !self.hidden && self.alpha > 0.5);
    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL animateSplitSkip = NO;
    if (visible && !_activeAutoplayToggleAnimation && !_draggingRow && !_isSettlingDrag && _activeDeleteAnimations == 0 && !SGRReduceMotion()) {
        BOOL sameNowPlaying = (_currentItem.uri.length > 0 && [session.nowPlayingItem.uri isEqualToString:_currentItem.uri]);
        BOOL separateSections = SGRPlayerQueueSeparateSections();
        NSArray<SGRQueueItem *> *nextFuture = separateSections
            ? session.continuePlayingItems
            : [session.userQueuedItems arrayByAddingObjectsFromArray:session.continuePlayingItems];
        BOOL prevHasAuto = NO;
        for (SGRQueueItem *it in _futureItems) { if (it.isAutoplay) { prevHasAuto = YES; break; } }
        BOOL nextHasAuto = NO;
        for (SGRQueueItem *it in nextFuture) { if (it.isAutoplay) { nextHasAuto = YES; break; } }
        BOOL becameAutoplayPopulated = (sameNowPlaying &&
                                        autoplayOn &&
                                        _lastRenderedAutoplayOn &&
                                        !prevHasAuto &&
                                        nextHasAuto &&
                                        (_futureItems.count == 0 || nextFuture.count > _futureItems.count));
        if (becameAutoplayPopulated) {
            [self performAutoplayToggleTransitionToEnabled:YES];
            return;
        }
        NSUInteger prevSplit = [self autoplaySplitIndexInItems:_futureItems];
        NSUInteger nextSplit = [self autoplaySplitIndexInItems:nextFuture];
        BOOL trackChanged = (_currentItem.uri.length > 0 && ![session.nowPlayingItem.uri isEqualToString:_currentItem.uri]);
        BOOL sameCtxOrAutoplay = ([(session.activeContextURI ?: @"") isEqualToString:(_lastRenderedContextURI ?: @"")] ||
                                  session.nowPlayingItem.isAutoplay || _currentItem.isAutoplay);
        if (trackChanged && sameCtxOrAutoplay && prevSplit != nextSplit) {
            animateSplitSkip = YES;
        }
    }
    BOOL animateMove = (_animateNextBatchMoveSync && visible);
    BOOL animateShuffle = (visible && sessionShuffle != _lastRenderedShuffling);
    [self syncFromSessionAnimatedReorder:(animateShuffle || animateMove || animateSplitSkip) forceRebuild:NO];
}

- (void)buildViewportAndHistoryHierarchy {
    _viewportClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _viewportClipView.clipsToBounds = YES;
    _viewportClipView.backgroundColor = UIColor.clearColor;
    [self addSubview:_viewportClipView];

    _bottomFadeMask = [CAGradientLayer layer];
    _bottomFadeMask.startPoint = CGPointMake(0.5, 0.0);
    _bottomFadeMask.endPoint = CGPointMake(0.5, 1.0);
    _bottomFadeMask.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
    ];
    _viewportClipView.layer.mask = _bottomFadeMask;

    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.delegate = self;
    _scrollView.showsVerticalScrollIndicator = YES;
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    _scrollView.backgroundColor = UIColor.clearColor;
    [_viewportClipView addSubview:_scrollView];

    _historyRowsClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _historyRowsClipView.clipsToBounds = YES;
    _historyRowsClipView.backgroundColor = UIColor.clearColor;
    _historyTopFadeMask = [self createSectionTopFadeMask];
    _historyRowsClipView.layer.mask = _historyTopFadeMask;
    [_scrollView addSubview:_historyRowsClipView];

    _historyRowsContainerView = [[UIView alloc] initWithFrame:CGRectZero];
    _historyRowsContainerView.backgroundColor = UIColor.clearColor;
    [_historyRowsClipView addSubview:_historyRowsContainerView];

    _historyHeaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _historyHeaderView.backgroundColor = UIColor.clearColor;
    [_scrollView addSubview:_historyHeaderView];

    _historyTitleLabel = [self createSectionTitleLabelWithText:SGL(@"History")];
    [_historyHeaderView addSubview:_historyTitleLabel];

    _historyClearButton = [self createSectionClearButtonWithAction:@selector(handleClearHistoryTap)];
    _historyClearButton.accessibilityLabel = SGL(@"Clear History");
    [_historyHeaderView addSubview:_historyClearButton];
}

- (void)buildNowPlayingCardHierarchy {
    _nowPlayingClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _nowPlayingClipView.clipsToBounds = NO;
    _nowPlayingClipView.backgroundColor = UIColor.clearColor;
    _nowPlayingTopFadeMask = [self createSectionTopFadeMask];
    [_scrollView addSubview:_nowPlayingClipView];

    _nowPlayingCard = [[UIView alloc] initWithFrame:CGRectZero];
    _nowPlayingCard.backgroundColor = UIColor.clearColor;
    UIContextMenuInteraction *npCardMenu = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    _npCardMenu = npCardMenu;
    [_nowPlayingCard addInteraction:npCardMenu];
    _npCardTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleNowPlayingCardTap:)];
    _npCardTap.delegate = self;
    _npCardTap.cancelsTouchesInView = NO;
    [_nowPlayingCard addGestureRecognizer:_npCardTap];
    [_nowPlayingClipView addSubview:_nowPlayingCard];

    _npArtShadow = [[SGRShadowPlate alloc] initWithFrame:CGRectMake(kSideMargin, 0.0, 72.0, 72.0)];
    _npArtShadow.cornerRadius = SGRRadiusCover;
    _npArtShadow.layer.shadowRadius = 7.5;
    _npArtShadow.layer.shadowOffset = CGSizeMake(0.0, 2.8);
    _npArtShadow.layer.shadowOpacity = 0.45;
    [_nowPlayingCard addSubview:_npArtShadow];

    _npArtView = [[UIImageView alloc] initWithFrame:CGRectMake(kSideMargin, 0.0, 72.0, 72.0)];
    _npArtView.contentMode = UIViewContentModeScaleAspectFill;
    _npArtView.clipsToBounds = YES;
    _npArtView.layer.cornerRadius = SGRRadiusCover;
    _npArtView.layer.cornerCurve = kCACornerCurveContinuous;
    _npArtView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _npArtView.userInteractionEnabled = YES;
    [_npArtView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleNowPlayingArtTap)]];
    [_nowPlayingCard addSubview:_npArtView];

    _npDetailsView = [[UIView alloc] initWithFrame:CGRectZero];
    _npDetailsView.backgroundColor = UIColor.clearColor;
    [_nowPlayingCard addSubview:_npDetailsView];

    _npTitleLabel = [[SGMarqueeLabel alloc] initWithFrame:CGRectZero];
    _npTitleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    _npTitleLabel.textColor = UIColor.whiteColor;
    _npTitleLabel.userInteractionEnabled = YES;
    [_npTitleLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleNowPlayingTitleTap)]];
    [_npDetailsView addSubview:_npTitleLabel];

    _npArtistLabel = [[SGMarqueeLabel alloc] initWithFrame:CGRectZero];
    _npArtistLabel.font = SGRQueueFont(15.0, UIFontWeightRegular);
    _npArtistLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    _npArtistLabel.layer.compositingFilter = @"plusL";
    _npArtistLabel.userInteractionEnabled = YES;
    [_npArtistLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleNowPlayingArtistTap)]];
    [_npDetailsView addSubview:_npArtistLabel];

    _npDislikeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npDislikeButton.backgroundColor = UIColor.clearColor;
    _npDislikeButton.hidden = YES;
    _npDislikeButton.accessibilityLabel = SGL(@"Hide this song");
    [_npDislikeButton addTarget:self action:@selector(handleNowPlayingDislikeTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npDislikeButton];

    _npStarButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npStarButton.backgroundColor = UIColor.clearColor;
    [_npStarButton addTarget:self action:@selector(handleNowPlayingStarTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npStarButton];

    _npMoreButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npMoreButton.backgroundColor = UIColor.clearColor;
    _npMoreButton.accessibilityLabel = SGL(@"More options");
    UIImageSymbolConfiguration *moreCfg = [UIImageSymbolConfiguration configurationWithPointSize:19.5 weight:UIImageSymbolWeightSemibold];
    [_npMoreButton setImage:[[UIImage systemImageNamed:@"ellipsis" withConfiguration:moreCfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal] forState:UIControlStateNormal];
    [_npDetailsView addSubview:_npMoreButton];
    SGRPlayerMenuWatchProxy(_npMoreButton);
}

- (void)buildUserQueueSectionHierarchy {
    _userQueueRowsClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _userQueueRowsClipView.clipsToBounds = YES;
    _userQueueRowsClipView.backgroundColor = UIColor.clearColor;
    _userQueueRowsClipView.hidden = YES;
    _userQueueTopFadeMask = [self createSectionTopFadeMask];
    _userQueueRowsClipView.layer.mask = _userQueueTopFadeMask;
    [_scrollView addSubview:_userQueueRowsClipView];

    _userQueueRowsContainerView = [[UIView alloc] initWithFrame:CGRectZero];
    _userQueueRowsContainerView.backgroundColor = UIColor.clearColor;
    [_userQueueRowsClipView addSubview:_userQueueRowsContainerView];

    _addSongsRowControl = [[UIControl alloc] initWithFrame:CGRectZero];
    _addSongsRowControl.backgroundColor = UIColor.clearColor;
    _addSongsRowControl.isAccessibilityElement = YES;
    _addSongsRowControl.accessibilityLabel = SGL(@"Add Songs to Queue");
    _addSongsRowControl.accessibilityTraits = UIAccessibilityTraitButton;
    [_addSongsRowControl addTarget:self action:@selector(handleAddSongsToQueueTap) forControlEvents:UIControlEventTouchUpInside];
    [_userQueueRowsContainerView addSubview:_addSongsRowControl];

    _addSongsPlusBox = [[UIView alloc] initWithFrame:CGRectMake(kSideMargin, 0.0, 48.0, 48.0)];
    _addSongsPlusBox.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    _addSongsPlusBox.layer.compositingFilter = @"plusL";
    _addSongsPlusBox.layer.cornerRadius = 7.0;
    _addSongsPlusBox.layer.cornerCurve = kCACornerCurveContinuous;
    _addSongsPlusBox.userInteractionEnabled = NO;
    _addSongsPlusBox.accessibilityElementsHidden = YES;
    [_addSongsRowControl addSubview:_addSongsPlusBox];

    UIImageSymbolConfiguration *plusCfg = [UIImageSymbolConfiguration configurationWithPointSize:20.0 weight:UIImageSymbolWeightSemibold];
    UIImage *plusImg = [[UIImage systemImageNamed:@"plus" withConfiguration:plusCfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    _addSongsPlusIcon = [[UIImageView alloc] initWithImage:plusImg];
    _addSongsPlusIcon.contentMode = UIViewContentModeCenter;
    _addSongsPlusIcon.frame = _addSongsPlusBox.frame;
    _addSongsPlusIcon.userInteractionEnabled = NO;
    _addSongsPlusIcon.accessibilityElementsHidden = YES;
    [_addSongsRowControl addSubview:_addSongsPlusIcon];

    _addSongsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _addSongsLabel.font = SGRQueueFont(17.0, UIFontWeightRegular);
    _addSongsLabel.textColor = UIColor.whiteColor;
    _addSongsLabel.text = SGL(@"Add Songs to Queue");
    [_addSongsRowControl addSubview:_addSongsLabel];

    _userQueueHeaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _userQueueHeaderView.backgroundColor = UIColor.clearColor;
    _userQueueHeaderView.hidden = YES;
    [_scrollView addSubview:_userQueueHeaderView];

    _userQueueTitleLabel = [self createSectionTitleLabelWithText:SGL(@"Queue")];
    [_userQueueHeaderView addSubview:_userQueueTitleLabel];

    _userQueueClearButton = [self createSectionClearButtonWithAction:@selector(handleClearUserQueueTap)];
    _userQueueClearButton.accessibilityLabel = SGL(@"Clear Queue");
    _userQueueClearButton.hidden = YES;
    [_userQueueHeaderView addSubview:_userQueueClearButton];

    _userQueueEditButton = [self createSectionEditButtonWithAction:@selector(handleToggleEditModeTap)];
    _userQueueEditButton.accessibilityLabel = SGL(@"Edit Queue");
    [_userQueueHeaderView addSubview:_userQueueEditButton];

    _userQueueDoneButton = [self createSectionDoneButtonWithAction:@selector(handleExitEditModeTap)];
    _userQueueDoneButton.accessibilityLabel = SGL(@"Done");
    _userQueueDoneButton.hidden = YES;
    [_userQueueHeaderView addSubview:_userQueueDoneButton];

    _nextDJSetButton = [self createNextDJSetButton];
    [_userQueueHeaderView addSubview:_nextDJSetButton];
}

- (void)buildContinuePlayingSectionHierarchy {
    _queueRowsClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _queueRowsClipView.clipsToBounds = YES;
    _queueRowsClipView.backgroundColor = UIColor.clearColor;
    _queueTopFadeMask = [self createSectionTopFadeMask];
    _queueRowsClipView.layer.mask = _queueTopFadeMask;
    [_scrollView addSubview:_queueRowsClipView];

    _queueRowsContainerView = [[UIView alloc] initWithFrame:CGRectZero];
    _queueRowsContainerView.backgroundColor = UIColor.clearColor;
    [_queueRowsClipView addSubview:_queueRowsContainerView];

    _autoplaySubheaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _autoplaySubheaderView.backgroundColor = UIColor.clearColor;
    _autoplaySubheaderView.hidden = YES;
    _autoplaySubheaderView.userInteractionEnabled = NO;
    [_queueRowsContainerView addSubview:_autoplaySubheaderView];

    UIImageSymbolConfiguration *apInfCfg = [UIImageSymbolConfiguration configurationWithPointSize:15.5 weight:UIImageSymbolWeightSemibold];
    UIImage *apInfImg = [[UIImage systemImageNamed:@"infinity" withConfiguration:apInfCfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    _autoplaySubheaderIconView = [[UIImageView alloc] initWithImage:apInfImg];
    _autoplaySubheaderIconView.contentMode = UIViewContentModeScaleAspectFit;
    [_autoplaySubheaderView addSubview:_autoplaySubheaderIconView];

    _autoplaySubheaderTitleLabel = [self createSectionTitleLabelWithText:SGL(@"AutoPlay")];
    _autoplaySubheaderTitleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    _autoplaySubheaderTitleLabel.textColor = UIColor.whiteColor;
    [_autoplaySubheaderView addSubview:_autoplaySubheaderTitleLabel];

    _autoplaySubheaderSubtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _autoplaySubheaderSubtitleLabel.font = SGRQueueFont(13.5, UIFontWeightRegular);
    _autoplaySubheaderSubtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _autoplaySubheaderSubtitleLabel.layer.compositingFilter = @"plusL";
    _autoplaySubheaderSubtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _autoplaySubheaderSubtitleLabel.text = SGL(@"Similar music will keep playing");
    [_autoplaySubheaderView addSubview:_autoplaySubheaderSubtitleLabel];

    _continueHeaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _continueHeaderView.backgroundColor = UIColor.clearColor;
    [_scrollView addSubview:_continueHeaderView];

    _pillsBarView = [[UIView alloc] initWithFrame:CGRectZero];
    _pillsBarView.backgroundColor = UIColor.clearColor;
    [_scrollView addSubview:_pillsBarView];

    for (NSUInteger i = 0; i < kSGRQueueMaxPills; i++) {
        _pillButtons[i] = [self createPlaybackPillWithSlot:i];
        [_pillsBarView addSubview:_pillButtons[i]];
    }

    _continueContextControl = [[UIControl alloc] initWithFrame:CGRectZero];
    _continueContextControl.backgroundColor = UIColor.clearColor;
    [_continueContextControl addTarget:self action:@selector(handleContinueHeaderContextTap) forControlEvents:UIControlEventTouchUpInside];
    [_continueHeaderView addSubview:_continueContextControl];

    _continueTitleLabel = [self createSectionTitleLabelWithText:SGL(@"Continue Playing")];
    _continueTitleLabel.userInteractionEnabled = NO;
    [_continueHeaderView addSubview:_continueTitleLabel];

    _continueSubtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _continueSubtitleLabel.font = SGRQueueFont(13.5, UIFontWeightRegular);
    _continueSubtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _continueSubtitleLabel.layer.compositingFilter = @"plusL";
    _continueSubtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _continueSubtitleLabel.userInteractionEnabled = NO;
    [_continueHeaderView addSubview:_continueSubtitleLabel];

    _continueClearButton = [self createSectionClearButtonWithAction:@selector(handleClearContinueTap)];
    _continueClearButton.accessibilityLabel = SGL(@"Clear Queue");
    _continueClearButton.hidden = YES;
    [_continueHeaderView addSubview:_continueClearButton];

    _continueEditButton = [self createSectionEditButtonWithAction:@selector(handleToggleEditModeTap)];
    _continueEditButton.accessibilityLabel = SGL(@"Edit Queue");
    [_continueHeaderView addSubview:_continueEditButton];

    _continueDoneButton = [self createSectionDoneButtonWithAction:@selector(handleExitEditModeTap)];
    _continueDoneButton.accessibilityLabel = SGL(@"Done");
    _continueDoneButton.hidden = YES;
    [_continueHeaderView addSubview:_continueDoneButton];

    _nextDJSetContinueButton = [self createNextDJSetButton];
    [_continueHeaderView addSubview:_nextDJSetContinueButton];

    _emptyQueuePromptLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _emptyQueuePromptLabel.numberOfLines = 0;
    _emptyQueuePromptLabel.textAlignment = NSTextAlignmentCenter;
    _emptyQueuePromptLabel.hidden = YES;
    _emptyQueuePromptLabel.layer.compositingFilter = @"plusL";

    UIFont *promptFont = SGRQueueFont(17.0, UIFontWeightRegular);
    UIColor *promptColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    NSMutableAttributedString *promptStr = [[NSMutableAttributedString alloc] initWithString:SGL(@"To keep music playing, turn on\n")
                                                                                  attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}];
    UIImageSymbolConfiguration *infCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightBold];
    UIImage *infImg = [[UIImage systemImageNamed:@"infinity" withConfiguration:infCfg] imageWithTintColor:promptColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    if (infImg) {
        NSTextAttachment *att = [[NSTextAttachment alloc] init];
        att.image = infImg;
        att.bounds = CGRectMake(0, -1.0, infImg.size.width, infImg.size.height);
        [promptStr appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    }
    [promptStr appendAttributedString:[[NSAttributedString alloc] initWithString:SGL(@" AutoPlay.")
                                                                      attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}]];
    _emptyPromptAutoplayOffText = [promptStr copy];
    _emptyPromptAutoplayOnText = [[NSAttributedString alloc] initWithString:SGL(@"There’s no music in the queue.")
                                                                 attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}];
    NSMutableParagraphStyle *podTitlePara = [[NSMutableParagraphStyle alloc] init];
    podTitlePara.alignment = NSTextAlignmentCenter;
    podTitlePara.paragraphSpacing = 5.0;
    NSMutableParagraphStyle *podSubPara = [[NSMutableParagraphStyle alloc] init];
    podSubPara.alignment = NSTextAlignmentCenter;
    podSubPara.lineSpacing = 1.5;
    NSMutableAttributedString *podStr = [[NSMutableAttributedString alloc] initWithString:SGL(@"Your Queue is Empty\n")
                                                                               attributes:@{
        NSFontAttributeName: SGRQueueFont(20.0, UIFontWeightSemibold),
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSParagraphStyleAttributeName: podTitlePara
    }];
    [podStr appendAttributedString:[[NSAttributedString alloc] initWithString:SGL(@"Episodes you add to the\nqueue will appear here.")
                                                                   attributes:@{
        NSFontAttributeName: SGRQueueFont(16.0, UIFontWeightRegular),
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.55],
        NSParagraphStyleAttributeName: podSubPara
    }]];
    _emptyPromptPodcastText = [podStr copy];
    [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
    [_scrollView addSubview:_emptyQueuePromptLabel];
}

- (void)buildEditToolbarHierarchy {
    _editToolbarView = [[SGRQueuePassThroughView alloc] initWithFrame:CGRectZero];
    _editToolbarView.backgroundColor = UIColor.clearColor;
    _editToolbarView.clipsToBounds = NO;
    _editToolbarView.userInteractionEnabled = YES;
    _editToolbarView.alpha = 0.0;
    _editToolbarView.hidden = YES;
    [self addSubview:_editToolbarView];

    UIView *moveContent = nil;
    _editMoveUpButton = [self createEditToolbarPillWithTitle:SGL(@"Move up")
                                                      symbol:@"arrow.up"
                                                   tintColor:UIColor.whiteColor
                                                      action:@selector(handleEditBatchMoveUpTap)
                                                  outContent:&moveContent];
    _editMoveUpContent = moveContent;
    [_editToolbarView addSubview:_editMoveUpButton];

    UIView *removeContent = nil;
    _editRemoveButton = [self createEditToolbarPillWithTitle:SGL(@"Remove")
                                                      symbol:@"trash"
                                                   tintColor:[UIColor colorWithRed:(255.0 / 255.0) green:(115.0 / 255.0) blue:(120.0 / 255.0) alpha:1.0]
                                                      action:@selector(handleEditBatchRemoveTap)
                                                  outContent:&removeContent];
    _editRemoveContent = removeContent;
    [_editToolbarView addSubview:_editRemoveButton];
}

- (void)buildViewHierarchy {
    [self buildViewportAndHistoryHierarchy];
    [self buildNowPlayingCardHierarchy];
    [self buildUserQueueSectionHierarchy];
    [self buildContinuePlayingSectionHierarchy];
    [self buildEditToolbarHierarchy];
    [self updatePlaybackPillsWithState:SGPlayerState()];
}

static void SGRConfigureEditPillBackdrop(UIButton *btn) {
    UIView *oldBackdrop = [btn viewWithTag:8890];
    CGRect frame = oldBackdrop ? oldBackdrop.frame : CGRectZero;
    [oldBackdrop removeFromSuperview];

    UIView *backdrop = nil;
    if (SGRReduceTransparency()) {
        backdrop = [[UIView alloc] initWithFrame:frame];
        backdrop.backgroundColor = [UIColor colorWithRed:(36.0 / 255.0) green:(36.0 / 255.0) blue:(38.0 / 255.0) alpha:1.0];
    } else {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        blur.frame = frame;
        UIView *glassLift = [[UIView alloc] initWithFrame:blur.bounds];
        glassLift.tag = 8892;
        glassLift.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.055];
        glassLift.layer.compositingFilter = @"plusL";
        glassLift.layer.cornerRadius = 22.0;
        glassLift.layer.cornerCurve = kCACornerCurveContinuous;
        glassLift.clipsToBounds = YES;
        glassLift.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        glassLift.userInteractionEnabled = NO;
        [blur.contentView addSubview:glassLift];
        backdrop = blur;
    }
    backdrop.tag = 8890;
    backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    backdrop.layer.cornerRadius = 22.0;
    backdrop.layer.cornerCurve = kCACornerCurveContinuous;
    backdrop.layer.borderWidth = 0.50;
    backdrop.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    backdrop.clipsToBounds = YES;
    backdrop.userInteractionEnabled = NO;
    backdrop.accessibilityElementsHidden = YES;
    [btn insertSubview:backdrop atIndex:0];
}

- (UIButton *)createEditToolbarPillWithTitle:(NSString *)title
                                      symbol:(NSString *)symbol
                                   tintColor:(UIColor *)tintColor
                                      action:(SEL)action
                                  outContent:(UIView * __strong *)outContent {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.backgroundColor = UIColor.clearColor;
    btn.clipsToBounds = NO;
    btn.accessibilityLabel = title;
    btn.layer.shadowColor = UIColor.blackColor.CGColor;
    btn.layer.shadowOpacity = 0.28;
    btn.layer.shadowRadius = 14.0;
    btn.layer.shadowOffset = CGSizeMake(0.0, 5.0);

    // Translucent frosted glass capsule matching Vitrine clear-prompt translucent glass style
    SGRConfigureEditPillBackdrop(btn);

    UIView *pressHighlight = [[UIView alloc] initWithFrame:CGRectZero];
    pressHighlight.tag = 8891;
    pressHighlight.backgroundColor = UIColor.clearColor;
    pressHighlight.layer.compositingFilter = @"plusL";
    pressHighlight.layer.cornerRadius = 22.0;
    pressHighlight.layer.cornerCurve = kCACornerCurveContinuous;
    pressHighlight.clipsToBounds = YES;
    pressHighlight.userInteractionEnabled = NO;
    pressHighlight.accessibilityElementsHidden = YES;
    [btn addSubview:pressHighlight];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14.0 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [[UIImage systemImageNamed:symbol withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.tintColor = tintColor;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.userInteractionEnabled = NO;
    [iconView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = SGRQueueFont(15.5, UIFontWeightSemibold);
    label.textColor = tintColor;
    label.text = title;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.userInteractionEnabled = NO;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, label]];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 6.0;
    stack.userInteractionEnabled = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;
    [btn addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:btn.widthAnchor constant:-20.0],
    ]];

    if (outContent) *outContent = stack;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:self action:@selector(handleEditPillTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [btn addTarget:self action:@selector(handleEditPillTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    return btn;
}

- (void)handleEditPillTouchDown:(UIButton *)sender {
    UIView *hl = [sender viewWithTag:8891];
    [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        sender.transform = CGAffineTransformMakeScale(0.96, 0.96);
        if (hl) hl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    } completion:nil];
}

- (void)handleEditPillTouchUp:(UIButton *)sender {
    UIView *hl = [sender viewWithTag:8891];
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.72 initialSpringVelocity:0.3 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        sender.transform = CGAffineTransformIdentity;
        if (hl) hl.backgroundColor = UIColor.clearColor;
    } completion:nil];
}

- (UILabel *)createSectionTitleLabelWithText:(NSString *)text {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    label.textColor = UIColor.whiteColor;
    label.text = text;
    return label;
}

- (UIButton *)createSectionActionButtonWithTitle:(NSString *)title
                                          weight:(UIFontWeight)weight
                                           color:(UIColor *)color
                                  highlightColor:(UIColor *)highlightColor
                                          action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = SGRQueueFont(17.0, weight);
    [btn setTitleColor:color forState:UIControlStateNormal];
    [btn setTitleColor:highlightColor forState:UIControlStateHighlighted];
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    btn.layer.compositingFilter = @"plusL";
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIButton *)createSectionClearButtonWithAction:(SEL)action {
    return [self createSectionActionButtonWithTitle:SGL(@"Clear") weight:UIFontWeightRegular
                                              color:[UIColor colorWithWhite:1.0 alpha:0.65]
                                     highlightColor:[UIColor colorWithWhite:1.0 alpha:0.35] action:action];
}

- (UIButton *)createSectionEditButtonWithAction:(SEL)action {
    return [self createSectionActionButtonWithTitle:SGL(@"Edit") weight:UIFontWeightRegular
                                              color:[UIColor colorWithWhite:1.0 alpha:0.65]
                                     highlightColor:[UIColor colorWithWhite:1.0 alpha:0.35] action:action];
}

- (UIButton *)createSectionDoneButtonWithAction:(SEL)action {
    return [self createSectionActionButtonWithTitle:SGL(@"Done") weight:UIFontWeightSemibold
                                              color:UIColor.whiteColor
                                     highlightColor:[UIColor colorWithWhite:1.0 alpha:0.5] action:action];
}

- (UIButton *)createNextDJSetButton {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.accessibilityIdentifier = @"vitrine-dj-new-segment";
    btn.accessibilityLabel = SGL(@"Next DJ Set");
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    btn.layer.cornerRadius = 15.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.clipsToBounds = YES;
    btn.titleLabel.font = SGRQueueFont(13.0, UIFontWeightBold);
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn setTitle:[@" " stringByAppendingString:SGL(@"Next DJ Set")] forState:UIControlStateNormal];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightSemibold];
    UIImage *img = [[UIImage systemImageNamed:@"forward.end.fill" withConfiguration:cfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    [btn setImage:img forState:UIControlStateNormal];
    [btn addTarget:self action:@selector(handleNextDJSetTap:) forControlEvents:UIControlEventTouchUpInside];
    btn.hidden = YES;
    return btn;
}

- (void)handleNextDJSetTap:(UIButton *)btn {
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    [btn setTitle:[@" " stringByAppendingString:SGL(@"Changing…")] forState:UIControlStateNormal];
    btn.enabled = NO;
    SGRPlayerTriggerDJ();
    __weak UIButton *weakBtn = btn;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIButton *strongBtn = weakBtn;
        if (!strongBtn) return;
        [strongBtn setTitle:[@" " stringByAppendingString:SGL(@"Next DJ Set")] forState:UIControlStateNormal];
        strongBtn.enabled = YES;
    });
}

- (void)layoutEditToolbar {
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 100.0 || h < 100.0 || !_editToolbarView) return;
    CGFloat margin = [self sideMargin];
    CGFloat gap = 12.0;
    CGFloat tbW = MIN(380.0, w - margin * 2.0);
    CGFloat tbH = 44.0;
    CGFloat bottomPad = _landscapeMode
        ? MAX(16.0, self.safeAreaInsets.bottom + 6.0)
        : 14.0;
    CGFloat tbY = h - tbH - bottomPad;
    _editToolbarView.bounds = CGRectMake(0.0, 0.0, tbW, tbH);
    _editToolbarView.center = CGPointMake(w * 0.5, tbY + tbH * 0.5);
    CGFloat btnAreaW = MAX(140.0, tbW - gap);
    CGFloat moveW = floor((btnAreaW * 0.5) * 4.0) * 0.25;
    CGFloat removeW = btnAreaW - moveW;
    _editMoveUpButton.bounds = CGRectMake(0.0, 0.0, moveW, tbH);
    _editMoveUpButton.center = CGPointMake(moveW * 0.5, tbH * 0.5);
    _editRemoveButton.bounds = CGRectMake(0.0, 0.0, removeW, tbH);
    _editRemoveButton.center = CGPointMake(moveW + gap + removeW * 0.5, tbH * 0.5);

    for (UIButton *pill in @[_editMoveUpButton, _editRemoveButton]) {
        CGFloat r = tbH * 0.5;
        CGRect b = pill.bounds;
        pill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:r].CGPath;
        UIView *backdrop = [pill viewWithTag:8890];
        if (backdrop) {
            backdrop.frame = b;
            backdrop.layer.cornerRadius = r;
            UIView *lift = [backdrop viewWithTag:8892];
            if (lift) {
                lift.frame = backdrop.bounds;
                lift.layer.cornerRadius = r;
            }
        }
        UIView *hl = [pill viewWithTag:8891];
        if (hl) {
            hl.frame = b;
            hl.layer.cornerRadius = r;
        }
    }
}

- (void)handleToggleEditModeTap {
    [self setEditMode:!_isEditMode animated:YES];
}

- (void)handleExitEditModeTap {
    [self setEditMode:NO animated:YES];
}

- (void)handleClearContinueTap {
    if (_futureItems.count == 0) return;
    [self presentClearPromptForHistory:NO];
}

- (void)updateEditHeaderTitles {
    if (!_isEditMode) {
        _userQueueTitleLabel.attributedText = nil;
        _userQueueTitleLabel.text = SGL(@"Queue");
        [self updateContinueHeaderContent];
        return;
    }

    BOOL hasUserQueue = (_userQueueItems.count > 0);
    NSAttributedString *countAttr = nil;
    if (_selectedItemKeys.count > 0) {
        NSMutableAttributedString *titleAttr = [[NSMutableAttributedString alloc] initWithString:[SGL(@"Edit Queue") stringByAppendingString:@" "] attributes:@{
            NSFontAttributeName: SGRQueueFont(17.0, UIFontWeightSemibold),
            NSForegroundColorAttributeName: UIColor.whiteColor,
        }];
        NSString *countStr = [NSString stringWithFormat:@"(%lu)", (unsigned long)_selectedItemKeys.count];
        [titleAttr appendAttributedString:[[NSAttributedString alloc] initWithString:countStr attributes:@{
            NSFontAttributeName: SGRQueueFont(17.0, UIFontWeightBold),
            NSForegroundColorAttributeName: SGRPlayerLitColor(),
        }]];
        countAttr = titleAttr;
    }

    if (countAttr) {
        _userQueueTitleLabel.attributedText = countAttr;
    } else {
        _userQueueTitleLabel.attributedText = nil;
        _userQueueTitleLabel.text = SGL(@"Edit Queue");
    }

    if (!hasUserQueue) {
        if (countAttr) {
            _continueTitleLabel.attributedText = countAttr;
        } else {
            _continueTitleLabel.attributedText = nil;
            _continueTitleLabel.text = SGL(@"Edit Queue");
        }
    } else {
        [self updateContinueHeaderContent];
    }
}

- (void)updateEditToolbarStateAnimated:(BOOL)animated {
    BOOL hasSelection = (_selectedItemKeys.count > 0);
    CGFloat targetAlpha = hasSelection ? 1.0 : 0.38;
    _editMoveUpButton.enabled = hasSelection;
    _editRemoveButton.enabled = hasSelection;
    if (!hasSelection) {
        [self handleEditPillTouchUp:_editMoveUpButton];
        [self handleEditPillTouchUp:_editRemoveButton];
    }
    _editMoveUpButton.alpha = 1.0;
    _editRemoveButton.alpha = 1.0;
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_editMoveUpContent.alpha = targetAlpha;
        s->_editRemoveContent.alpha = targetAlpha;
    };
    if (animated) {
        [UIView animateWithDuration:0.20 animations:apply];
    } else {
        apply();
    }
}

- (void)updateEditToolbarState {
    [self updateEditToolbarStateAnimated:YES];
}

- (void)setEditMode:(BOOL)editMode animated:(BOOL)animated {
    if (_isEditMode == editMode) return;
    _isEditMode = editMode;
    [self closeParkedSwipeRowsExcept:nil animated:NO];
    if (!editMode) {
        [_selectedItemKeys removeAllObjects];
    }

    void (^updateBlock)(SGRQueueView *) = ^(SGRQueueView *s) {
        for (NSArray<SGRQueueRowView *> *section in @[s->_userQueueRowViews, s->_queueRowViews]) {
            for (SGRQueueRowView *row in section) {
                row.isEditMode = editMode;
                NSString *key = row.item.key;
                row.isSelectedForEdit = (key.length > 0 && [s->_selectedItemKeys containsObject:key]);
                if (!editMode) {
                    row.alpha = 1.0;
                    row.transform = CGAffineTransformIdentity;
                }
                [row setNeedsLayout];
                [row layoutIfNeeded];
            }
        }
    };

    CGAffineTransform hiddenToolbarTransform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(0.0, 10.0));
    if (editMode) {
        _editToolbarView.transform = CGAffineTransformIdentity;
        [self layoutEditToolbar];
        _editToolbarView.hidden = NO;
        [self updateEditToolbarStateAnimated:NO];
        if (animated && !SGRReduceMotion()) {
            _editToolbarView.alpha = 0.0;
            _editToolbarView.transform = hiddenToolbarTransform;
        }
    }

    CGFloat targetToolbarAlpha = editMode ? 1.0 : 0.0;
    CGAffineTransform targetToolbarTransform = editMode ? CGAffineTransformIdentity : hiddenToolbarTransform;

    if (animated && !SGRReduceMotion()) {
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.3 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            updateBlock(s);
            s->_editToolbarView.alpha = targetToolbarAlpha;
            s->_editToolbarView.transform = targetToolbarTransform;
            [s setNeedsLayout];
            [s layoutIfNeeded];
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!editMode && !s->_isEditMode) {
                s->_editToolbarView.hidden = YES;
                s->_editToolbarView.transform = CGAffineTransformIdentity;
            }
        }];
    } else {
        updateBlock(self);
        _editToolbarView.alpha = targetToolbarAlpha;
        _editToolbarView.transform = CGAffineTransformIdentity;
        if (!editMode) self->_editToolbarView.hidden = YES;
        [self setNeedsLayout];
        [self layoutIfNeeded];
    }
    [self updateEditHeaderTitles];
}

- (void)queueRowDidToggleSelection:(SGRQueueRowView *)row {
    if (!_isEditMode || !row.item.key.length) return;
    UISelectionFeedbackGenerator *feedback = [[UISelectionFeedbackGenerator alloc] init];
    [feedback selectionChanged];
    if ([_selectedItemKeys containsObject:row.item.key]) {
        [_selectedItemKeys removeObject:row.item.key];
        [row setSelectedForEdit:NO animated:YES];
    } else {
        [_selectedItemKeys addObject:row.item.key];
        [row setSelectedForEdit:YES animated:YES];
    }
    [self updateEditToolbarState];
    [self updateEditHeaderTitles];
}

- (void)handleEditBatchMoveUpTap {
    if (_selectedItemKeys.count == 0) return;
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    NSSet<NSString *> *keysToMove = [_selectedItemKeys copy];
    [self setEditMode:NO animated:YES];
    _pendingMoveUpAnimatedKeys = keysToMove;
    _animateNextBatchMoveSync = YES;
    [[SGRQueueSession shared] moveItemsUpWithKeys:keysToMove];
    _animateNextBatchMoveSync = NO;
    _pendingMoveUpAnimatedKeys = nil;
}

- (void)handleEditBatchRemoveTap {
    if (_selectedItemKeys.count == 0) return;
    UINotificationFeedbackGenerator *feedback = [[UINotificationFeedbackGenerator alloc] init];
    [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
    NSSet<NSString *> *keysToDelete = [_selectedItemKeys copy];

    BOOL hadUserQueue = (_userQueueItems.count > 0);
    BOOL hadContinue = (_futureItems.count > 0);
    NSMutableArray<SGRQueueRowView *> *dyingRows = [NSMutableArray array];

    void (^partitionSection)(NSMutableArray<SGRQueueItem *> *, NSMutableArray<SGRQueueRowView *> *, NSMutableDictionary<NSString *, SGRQueueRowView *> *) =
        ^(NSMutableArray<SGRQueueItem *> *items, NSMutableArray<SGRQueueRowView *> *rows, NSMutableDictionary<NSString *, SGRQueueRowView *> *rowsByKey) {
            NSMutableArray<SGRQueueItem *> *keptItems = [NSMutableArray arrayWithCapacity:items.count];
            NSMutableArray<SGRQueueRowView *> *keptRows = [NSMutableArray arrayWithCapacity:rows.count];
            BOOL removed = NO;
            for (NSUInteger i = 0; i < rows.count; i++) {
                SGRQueueRowView *row = rows[i];
                NSString *key = row.item.key ?: @"";
                if ([keysToDelete containsObject:key]) {
                    [rowsByKey removeObjectForKey:key];
                    [row prepareForDeletionAnimation];
                    [row.superview sendSubviewToBack:row];
                    [dyingRows addObject:row];
                    removed = YES;
                } else {
                    if (i < items.count) [keptItems addObject:items[i]];
                    [keptRows addObject:row];
                }
            }
            if (removed) {
                [items setArray:keptItems];
                [rows setArray:keptRows];
            }
        };

    partitionSection(_userQueueItems, _userQueueRowViews, _userQueueRowsByKey);
    partitionSection(_futureItems, _queueRowViews, _queueRowsByKey);

    if (dyingRows.count == 0) {
        [self setEditMode:NO animated:YES];
        return;
    }

    _activeDeleteAnimations++;
    [_dyingRemoveRows addObjectsFromArray:dyingRows];
    [[SGRQueueSession shared] deleteItemsWithKeys:keysToDelete];
    _lastStateFingerprint = [self fingerprintForSession:[SGRQueueSession shared]];

    _isEditMode = NO;
    [_selectedItemKeys removeAllObjects];
    for (NSArray<SGRQueueRowView *> *sectionRows in @[_userQueueRowViews, _queueRowViews]) {
        for (NSUInteger i = 0; i < sectionRows.count; i++) {
            SGRQueueRowView *row = sectionRows[i];
            row.rowIndex = (NSInteger)i;
            row.isEditMode = NO;
            row.isSelectedForEdit = NO;
        }
    }
    [self updateEditHeaderTitles];

    BOOL hasUserQueue = (_userQueueItems.count > 0);
    BOOL hasContinue = (_futureItems.count > 0);
    BOOL uqBecameEmpty = (hadUserQueue && !hasUserQueue);
    BOOL cpBecameEmpty = (hadContinue && !hasContinue);
    BOOL queueEmpty = (!hasUserQueue && !hasContinue);
    CGFloat w = self.bounds.size.width;

    if (hadUserQueue) _userQueueHeaderView.hidden = NO;
    if (hadUserQueue) _userQueueRowsClipView.hidden = NO;
    if (hadContinue) _continueHeaderView.hidden = NO;
    if (hadContinue) _queueRowsClipView.hidden = NO;

    if (queueEmpty) {
        [self prepareEmptyQueuePromptForFadeInWithAutoplay:SGFlag(SGRKeyQueueAutoplay, YES) width:w];
    } else if (!hasUserQueue && hasContinue) {
        if (uqBecameEmpty) {
            CGFloat fadeH = [self sectionTopFadeHeight];
            CGFloat targetRowsTop = [self firstSectionHeaderNaturalDocY] + [self continueSectionHeaderHeight] - fadeH;
            [self expandContinueClipForTargetTop:targetRowsTop fadeHeight:fadeH];
        }
        _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
        _continueSubtitleLabel.alpha = 0.0;
    }

    CGAffineTransform hiddenToolbarTransform = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(0.0, 10.0));

    if (SGRReduceMotion()) {
        for (SGRQueueRowView *row in dyingRows) {
            [row removeFromSuperview];
            [_dyingRemoveRows removeObject:row];
        }
        _editToolbarView.alpha = 0.0;
        _editToolbarView.transform = CGAffineTransformIdentity;
        _editToolbarView.hidden = YES;
        _continueSubtitleLabel.alpha = 1.0;
        _activeDeleteAnimations = MAX(0, _activeDeleteAnimations - 1);
        [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
        [self setNeedsLayout];
        [self layoutIfNeeded];
        return;
    }

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.36 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:0.2 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        for (SGRQueueRowView *dying in dyingRows) {
            dying.alpha = 0.0;
            dying.transform = CGAffineTransformMakeScale(0.86, 0.86);
        }
        for (NSUInteger i = 0; i < s->_userQueueRowViews.count; i++) {
            SGRQueueRowView *r = s->_userQueueRowViews[i];
            r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
            [r setNeedsLayout];
            [r layoutIfNeeded];
        }
        if (hasUserQueue) {
            s->_addSongsRowControl.frame = CGRectMake(0.0, s->_userQueueRowViews.count * kQueueRowPitch, w, kAddSongsRowHeight);
        }
        NSUInteger newSplit = [s currentAutoplaySplitIndex];
        for (NSUInteger i = 0; i < s->_queueRowViews.count; i++) {
            SGRQueueRowView *r = s->_queueRowViews[i];
            r.frame = CGRectMake(0.0, [s continueRowOriginYAtIndex:i splitIndex:newSplit], w, kQueueRowPitch);
            [r setNeedsLayout];
            [r layoutIfNeeded];
        }
        if (newSplit != NSNotFound && newSplit < s->_futureItems.count) {
            [s layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        } else if (!s->_autoplaySubheaderView.hidden) {
            s->_autoplaySubheaderView.alpha = 0.0;
        }
        s->_editToolbarView.alpha = 0.0;
        s->_editToolbarView.transform = hiddenToolbarTransform;
        if (uqBecameEmpty) {
            s->_userQueueHeaderView.alpha = 0.0;
            s->_userQueueRowsClipView.alpha = 0.0;
        }
        if (cpBecameEmpty) {
            s->_continueHeaderView.alpha = 0.0;
            s->_queueRowsClipView.alpha = 0.0;
        }
        if (!hasUserQueue && hasContinue && SGRPlayerQueueSeparateSections()) {
            s->_continueSubtitleLabel.alpha = 1.0;
        }
        if (queueEmpty) {
            s->_emptyQueuePromptLabel.alpha = 1.0;
        }
        [s setNeedsLayout];
        [s layoutIfNeeded];
    } completion:^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        for (SGRQueueRowView *row in dyingRows) {
            [row removeFromSuperview];
            [s->_dyingRemoveRows removeObject:row];
        }
        [s finishDeleteAnimationResettingAlphasWithSubtitle:YES forceRebuild:NO hideEditToolbar:!s->_isEditMode];
    }];
}

- (void)prepareEmptyQueuePromptForFadeInWithAutoplay:(BOOL)autoplayOn width:(CGFloat)w {
    [self configureEmptyQueuePromptForAutoplay:autoplayOn];
    [self placeEmptyQueuePromptForWidth:w];
    _emptyQueuePromptLabel.alpha = 0.0;
    _emptyQueuePromptLabel.hidden = NO;
}

- (void)finishDeleteAnimationResettingAlphasWithSubtitle:(BOOL)resetSubtitle forceRebuild:(BOOL)forceRebuild hideEditToolbar:(BOOL)hideEditToolbar {
    _activeDeleteAnimations = MAX(0, _activeDeleteAnimations - 1);
    if (_activeDeleteAnimations != 0) return;
    _userQueueHeaderView.alpha = 1.0;
    _userQueueRowsClipView.alpha = 1.0;
    _continueHeaderView.alpha = 1.0;
    _queueRowsClipView.alpha = 1.0;
    if (resetSubtitle) _continueSubtitleLabel.alpha = 1.0;
    [self layoutAutoplaySubheaderForWidth:self.bounds.size.width splitIndex:[self currentAutoplaySplitIndex]];
    if (hideEditToolbar) {
        _editToolbarView.hidden = YES;
        _editToolbarView.transform = CGAffineTransformIdentity;
    }
    [self syncFromSessionAnimatedReorder:NO forceRebuild:forceRebuild];
    [self setNeedsLayout];
    [self layoutIfNeeded];
}

- (UIButton *)createPlaybackPillWithSlot:(NSUInteger)slot {
    UIButton *pill = [UIButton buttonWithType:UIButtonTypeCustom];
    pill.tag = (NSInteger)slot;
    pill.backgroundColor = UIColor.clearColor;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    pill.adjustsImageWhenHighlighted = NO;
#pragma clang diagnostic pop
    pill.layer.cornerRadius = 19.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.clipsToBounds = YES;
    [pill addTarget:self action:@selector(handlePillTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [pill addTarget:self action:@selector(handlePillTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    [pill addTarget:self action:@selector(handlePillTap:) forControlEvents:UIControlEventTouchUpInside];
    return pill;
}

- (void)handlePillTouchDown:(UIButton *)pill {
    [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        pill.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:nil];
}

- (void)handlePillTouchUp:(UIButton *)pill {
    [UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.68 initialSpringVelocity:0.4 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        pill.transform = CGAffineTransformIdentity;
    } completion:nil];
}

#pragma mark - Open / Close Transition Helpers

- (void)prepareForOpenTransition {
    if (_isEditMode) [self setEditMode:NO animated:NO];
    [self cleanupDyingRemoveRows];
    [self resetAutoplayToggleAnimationState];
    [self closeParkedSwipeRowsExcept:nil animated:NO];
    SGRQueueSession *session = [SGRQueueSession shared];
    [session ensureResolvedIfNeeded];
    if (session.nowPlayingItem.uri.length) {
        [session refreshSavedStateForURI:session.nowPlayingItem.uri];
    }
    _scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    _initialDraggingOffset = CGPointZero;
    _shouldPlayHapticFeedback = NO;
    _pendingScrollOffset = 0.0;
    _hasPendingScrollOffset = YES;
    [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
    [self setNeedsLayout];
    [self layoutIfNeeded];
    if (self.bounds.size.width >= 100.0 && self.bounds.size.height >= 100.0) {
        _didSetInitialOffset = YES;
        _scrollView.contentInset = UIEdgeInsetsMake([self historyTotalHeight], 0.0, 36.0, 0.0);
        [_scrollView setContentOffset:CGPointZero animated:NO];
        _hasPendingScrollOffset = NO;
        [self updateStickyHeadersAndClipping];
    }
}

- (CGFloat)currentScrollOffset {
    if (_hasPendingScrollOffset) return _pendingScrollOffset;
    if (!_scrollView) return 0.0;
    CGFloat y = _scrollView.contentOffset.y;
    if (y < -2.0 && [self historyTotalHeight] > 0.0) {
        y -= (kPortraitHistoryHeaderPinOffset - [self historyHeaderPinOffset]);
    }
    return y;
}

- (void)setCurrentScrollOffset:(CGFloat)currentScrollOffset {
    _pendingScrollOffset = currentScrollOffset;
    _hasPendingScrollOffset = YES;
    if (!_scrollView) return;
    if (self.bounds.size.width < 100.0 || self.bounds.size.height < 100.0 || _scrollView.contentSize.height <= 0.0) {
        return;
    }
    CGFloat histH = [self historyTotalHeight];
    UIEdgeInsets targetInset = UIEdgeInsetsMake(histH, 0.0, 36.0, 0.0);
    if (!UIEdgeInsetsEqualToEdgeInsets(_scrollView.contentInset, targetInset)) {
        _scrollView.contentInset = targetInset;
    }
    CGFloat targetY = currentScrollOffset;
    if (targetY < -2.0 && histH > 0.0) {
        targetY += (kPortraitHistoryHeaderPinOffset - [self historyHeaderPinOffset]);
    }
    CGFloat minY = -histH;
    CGFloat maxY = (_scrollView.contentSize.height > 0.0 && _scrollView.bounds.size.height > 0.0)
        ? MAX(0.0, _scrollView.contentSize.height - _scrollView.bounds.size.height + 36.0)
        : MAX(0.0, targetY);
    CGFloat clampedY = MAX(minY, MIN(maxY, targetY));
    if (fabs(_scrollView.contentOffset.y - clampedY) > 1e-6) {
        _scrollView.contentOffset = CGPointMake(0.0, clampedY);
    }
    _hasPendingScrollOffset = NO;
    [self updateStickyHeadersAndClipping];
}

- (void)cancelActiveDrag {
    [self stopDragAutoScroll];
    if (_draggingRow || _dragSnapshotView || _dragActiveGesture) {
        _draggingRow.alpha = 1.0;
        _draggingRow = nil;
        [_dragSnapshotView removeFromSuperview];
        _dragSnapshotView = nil;
        _dragBlurView = nil;
        _dragActiveGesture = nil;
        _dragContainerView = nil;
        _dragRowViews = nil;
        _dragItemsList = nil;
        _dragImpactGen = nil;
        _dragSelectionGen = nil;
        _scrollView.panGestureRecognizer.enabled = YES;
        SGRPlayerSetQueueControlsHidden(NO, NO);
    }
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) {
        if (_isEditMode) [self setEditMode:NO animated:NO];
        [self resetAutoplayToggleAnimationState];
        [self dismissActiveClearAlertAnimated:NO];
        [self cancelActiveDrag];
    }
}

- (void)syncLivePlayerHeaderMode {
    BOOL nextLive = (!_landscapeMode && !_transitionArtHidden && _scrollView != nil);
    _usingLivePlayerHeader = nextLive;
    if (nextLive) {
        _npArtView.alpha = 0.0;
        _npArtShadow.alpha = 0.0;
        _npDetailsView.alpha = 0.0;
    } else {
        _npArtView.alpha = _transitionArtHidden ? 0.0 : 1.0;
        _npArtShadow.alpha = _transitionArtHidden ? 0.0 : 1.0;
        _npDetailsView.alpha = _headerOpacity;
    }
    if (!_landscapeMode && self.window != nil && !self.hidden) {
        CGFloat scrollY = _hasPendingScrollOffset ? _pendingScrollOffset : (_scrollView ? _scrollView.contentOffset.y : 0.0);
        SGRPlayerSyncQueueLiveHeaderForScroll(scrollY);
    }
}

- (void)setTransitionArtworkHidden:(BOOL)hidden {
    _transitionArtHidden = hidden;
    if (hidden) {
        [self cancelActiveDrag];
        [self dismissActiveClearAlertAnimated:YES];
    }
    [self syncLivePlayerHeaderMode];
}

- (void)setListSlideOffset:(CGFloat)listOffsetY {
    CGAffineTransform listSlide = (fabs(listOffsetY) < 0.01) ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(0.0, listOffsetY);
    _pillsBarView.transform = listSlide;
    _userQueueHeaderView.transform = listSlide;
    _userQueueRowsClipView.transform = listSlide;
    _continueHeaderView.transform = listSlide;
    _queueRowsClipView.transform = listSlide;
    _emptyQueuePromptLabel.transform = listSlide;
    _historyHeaderView.transform = listSlide;
    _historyRowsClipView.transform = listSlide;
}

- (void)setListOpacity:(CGFloat)listOpacity {
    _pillsBarView.alpha = listOpacity;
    _userQueueHeaderView.alpha = listOpacity;
    _userQueueRowsClipView.alpha = listOpacity;
    _continueHeaderView.alpha = listOpacity;
    _queueRowsClipView.alpha = listOpacity;
    _emptyQueuePromptLabel.alpha = listOpacity;
    _historyHeaderView.alpha = listOpacity;
    _historyRowsClipView.alpha = listOpacity;
}

- (void)setHeaderOpacity:(CGFloat)headerOpacity {
    _headerOpacity = headerOpacity;
    _npDetailsView.alpha = _usingLivePlayerHeader ? 0.0 : headerOpacity;
}

- (void)setContentSlideOffset:(CGFloat)offsetY opacity:(CGFloat)opacity {
    [self setHeaderOpacity:opacity];
    [self setListSlideOffset:offsetY];
    [self setListOpacity:opacity];
    [self syncLivePlayerHeaderMode];
}

- (BOOL)isNowPlayingArtworkFullyVisible {
    if (_landscapeMode || !_npArtView || _nowPlayingClipView.hidden) return NO;
    if (_scrollView.contentOffset.y > 1.0 || _nowPlayingClipView.frame.size.height < 71.0) return NO;
    CGRect artInViewport = [_npArtView convertRect:_npArtView.bounds toView:_viewportClipView];
    return CGRectGetMinY(artInViewport) >= -1.0 && CGRectGetMaxY(artInViewport) <= _viewportClipView.bounds.size.height + 1.0;
}

- (CGRect)visibleNowPlayingArtworkFrameInView:(UIView *)targetView {
    if (!_landscapeMode && _npArtView && !_nowPlayingClipView.hidden) {
        CGRect rect = [_npArtView convertRect:_npArtView.bounds toView:targetView ?: self];
        if (rect.size.width >= 40.0 && rect.size.height >= 40.0) return rect;
    }
    CGFloat margin = [self sideMargin];
    CGRect localArt = CGRectMake(margin, kNowPlayingDocY, 72.0, 72.0);
    return targetView ? [self convertRect:localArt toView:targetView] : localArt;
}

#pragma mark - State Synchronization & Spring Row Reordering

- (void)playerStateDidChange:(SPTPlayerState *)state {
    [self updatePlaybackPillsWithState:state];
}

- (void)reloadTracks {
    [self resetAutoplayToggleAnimationState];
    [[SGRQueueSession shared] ensureResolvedIfNeeded];
    _scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    _initialDraggingOffset = CGPointZero;
    _shouldPlayHapticFeedback = NO;
    _didSetInitialOffset = YES;
    [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
    _scrollView.contentInset = UIEdgeInsetsMake([self historyTotalHeight], 0.0, 36.0, 0.0);
    _scrollView.contentOffset = CGPointZero;
    [self updateStickyHeadersAndClipping];
}

- (void)updateWithState:(SPTPlayerState *)state {
    [self updatePlaybackPillsWithState:state];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
}

- (NSString *)fingerprintForSession:(SGRQueueSession *)session {
    SGRQueueItem *np = session.nowPlayingItem;
    NSArray<SGRQueueItem *> *hist = session.historyItems;
    NSArray<SGRQueueItem *> *uq   = session.userQueuedItems;
    NSArray<SGRQueueItem *> *next = session.continuePlayingItems;

    BOOL podcastMode = SGRIsPodcastState(SGPlayerState(), np, session.activeContextURI);
    NSArray<NSString *> *activeButtons = podcastMode ? SGRQueueActivePodcastButtonIDs() : SGRQueueActiveMusicButtonIDs();
    NSString *btnString = [activeButtons componentsJoinedByString:@","];
    NSMutableString *fp = [NSMutableString stringWithFormat:@"NP:%@|%@|M:%lu|P:%d|H:%lu|Q:%lu|N:%lu|S:%d|A:%d|HM:%ld|SS:%d|PB:%d%d%d|MB:%d|PBOT:%d|AT:%d|BTNS:%@|",
                           np.uri ?: @"", np.title ?: @"", (unsigned long)session.metadataRevision,
                           podcastMode ? 1 : 0, (unsigned long)hist.count, (unsigned long)uq.count, (unsigned long)next.count,
                           session.isShuffling ? 1 : 0, SGFlag(SGRKeyQueueAutoplay, YES) ? 1 : 0,
                           (long)SGRPlayerQueueHistoryMode(), SGRPlayerQueueSeparateSections() ? 1 : 0,
                           (SGRPlayerHideOuterControlsEnabled() ? 1 : 0) | (SGRPlayerHidePodcastOuterControlsEnabled() ? 2 : 0),
                           SGRPlayerQueueShowAutoplayEnabled() ? 1 : 0,
                           SGRPlayerQueueShowTransitionsEnabled() ? 1 : 0,
                           SGRPlayerQueueShowMusicButtons() ? 1 : 0,
                           SGRPlayerQueueShowPodcastButtons() ? 1 : 0,
                           SGRPlayerQueueShowAutoplayTipEnabled() ? 1 : 0,
                           btnString ?: @""];
    for (NSUInteger i = 0; i < MIN((NSUInteger)40, uq.count); i++) {
        [fp appendFormat:@"Q%@:%@,", uq[i].key, uq[i].title ?: @""];
    }
    for (NSUInteger i = 0; i < MIN((NSUInteger)40, next.count); i++) {
        [fp appendFormat:@"%@:%@:%d,", next[i].key, next[i].title ?: @"", next[i].isAutoplay ? 1 : 0];
    }
    for (NSUInteger i = 0; i < MIN((NSUInteger)15, hist.count); i++) {
        [fp appendFormat:@"H%@:%@,", hist[i].key, hist[i].title ?: @""];
    }
    return [fp copy];
}

- (void)syncFromSessionAnimatedReorder:(BOOL)animateReorder forceRebuild:(BOOL)forceRebuild {
    SGRQueueSession *session = [SGRQueueSession shared];
    SPTPlayerState *state = SGPlayerState();
    [self updatePlaybackPillsWithState:state];

    if (!forceRebuild && (_draggingRow || _isSettlingDrag || _activeDeleteAnimations > 0 || _activeAutoplayToggleAnimation)) return;
    if (forceRebuild) {
        [self cleanupDyingRemoveRows];
        if (!animateReorder && _activeAutoplayToggleAnimation) {
            [self resetAutoplayToggleAnimationState];
        }
    }
    for (SGRQueueRowView *row in _historyRowViews) {
        if (!forceRebuild && row.isSwipeParked) return;
    }
    for (SGRQueueRowView *row in _userQueueRowViews) {
        if (!forceRebuild && row.isSwipeParked) return;
    }
    for (SGRQueueRowView *row in _queueRowViews) {
        if (!forceRebuild && row.isSwipeParked) return;
    }

    SGRQueueItem *np = session.nowPlayingItem;
    NSArray<SGRQueueItem *> *hist = session.historyItems;
    BOOL separateSections = SGRPlayerQueueSeparateSections();
    NSArray<SGRQueueItem *> *uq   = separateSections ? session.userQueuedItems : @[];
    NSArray<SGRQueueItem *> *next = separateSections
        ? session.continuePlayingItems
        : [session.userQueuedItems arrayByAddingObjectsFromArray:session.continuePlayingItems];
    _historyTitleLabel.text = (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks) ? @"Previous" : @"History";

    NSString *fp = [self fingerprintForSession:session];
    if (!forceRebuild && [_lastStateFingerprint isEqualToString:fp]) {
        [self updateNowPlayingCardWithItem:np subtitle:session.contextSubtitle];
        return;
    }
    _lastStateFingerprint = fp;
    _lastRenderedContextURI = [session.activeContextURI copy];
    _lastRenderedShuffling = session.isShuffling;
    _lastRenderedAutoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);

    _currentItem = np;
    [_historyItems setArray:hist];
    [_userQueueItems setArray:uq];
    [_futureItems setArray:next];

    if (_isEditMode) {
        if (uq.count == 0 && next.count == 0) {
            [self setEditMode:NO animated:NO];
        } else if (_selectedItemKeys.count > 0) {
            NSMutableSet<NSString *> *liveKeys = [NSMutableSet setWithCapacity:uq.count + next.count];
            for (SGRQueueItem *it in uq) if (it.key.length) [liveKeys addObject:it.key];
            for (SGRQueueItem *it in next) if (it.key.length) [liveKeys addObject:it.key];
            [_selectedItemKeys intersectSet:liveKeys];
            [self updateEditHeaderTitles];
            [self updateEditToolbarState];
        } else {
            [self updateEditHeaderTitles];
        }
    }

    [self updateNowPlayingCardWithItem:np subtitle:session.contextSubtitle];
    [self updatePlaybackPillsWithState:SGPlayerState()];
    [self reconcileTrackRowsAnimated:animateReorder];
    [self setNeedsLayout];
    if (!animateReorder) {
        [self layoutIfNeeded];
    }
}

static UIImage *SGRNowPlayingSaveImage(BOOL isSaved) {
    BOOL plain = SGRPlainCheckOn();
    CGFloat ptSize = plain ? 21.0 : 22.0;
    UIImageSymbolWeight weight = plain
        ? (isSaved ? UIImageSymbolWeightBold : UIImageSymbolWeightMedium)
        : (isSaved ? UIImageSymbolWeightMedium : UIImageSymbolWeightRegular);
    NSString *sym = plain
        ? (isSaved ? @"checkmark" : @"plus")
        : (isSaved ? @"checkmark.circle.fill" : @"plus.circle");
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:ptSize weight:weight];
    UIColor *tint = isSaved ? SGRPlayerLitColor() : UIColor.whiteColor;
    return [[UIImage systemImageNamed:sym withConfiguration:cfg] imageWithTintColor:tint renderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIImage *SGRNowPlayingDislikeImageFromControl(UIView *banBtn) {
    __block UIImage *extracted = nil;
    if (banBtn) {
        SGForEachView(banBtn, ^(UIView *sub) {
            if (extracted || ![sub isKindOfClass:UIImageView.class] || sub.hidden) return;
            UIImage *img = ((UIImageView *)sub).image;
            if (img && img.renderingMode == UIImageRenderingModeAlwaysTemplate &&
                img.size.width >= 12.0 && img.size.width <= 40.0) {
                extracted = [img imageWithTintColor:[UIColor colorWithWhite:1.0 alpha:0.85] renderingMode:UIImageRenderingModeAlwaysOriginal];
            }
        });
    }
    if (extracted) return extracted;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18.5 weight:UIImageSymbolWeightMedium];
    return [[UIImage systemImageNamed:@"xmark" withConfiguration:cfg] imageWithTintColor:[UIColor colorWithWhite:1.0 alpha:0.85] renderingMode:UIImageRenderingModeAlwaysOriginal];
}

- (BOOL)isNowPlayingTrackSavedForURI:(NSString *)uri {
    if (!uri.length) return NO;
    SGRQueueSession *session = [SGRQueueSession shared];
    if ([session hasOptimisticSavedStateForURI:uri]) {
        return [session isTrackSaved:uri];
    }
    UIView *addBtn = SGRPlayerInfoAddButton();
    NSString *liveURI = SGURIString(SGPlayerState().track.URI);
    if (addBtn && [addBtn isKindOfClass:UIControl.class] && (!liveURI.length || [liveURI isEqualToString:uri])) {
        return ((UIControl *)addBtn).isSelected;
    }
    return [session isTrackSaved:uri];
}

- (void)applyNowPlayingSaveStateForURI:(NSString *)trackURI {
    NSString *uri = trackURI ?: @"";
    BOOL isSaved = [self isNowPlayingTrackSavedForURI:uri];
    UIView *banBtn = (uri.length > 0) ? SGRPlayerInfoDislikeButton() : nil;
    BOOL nextDislikeHidden = (banBtn == nil);
    NSString *banLabel = (!nextDislikeHidden && banBtn.accessibilityLabel.length) ? banBtn.accessibilityLabel : @"";
    BOOL banSelected = (!nextDislikeHidden && [banBtn isKindOfClass:UIControl.class]) ? ((UIControl *)banBtn).isSelected : NO;
    UIColor *curAccent = isSaved ? SGRPlayerLitColor() : nil;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (curAccent) [curAccent getRed:&r green:&g blue:&b alpha:&a];
    NSString *stateKey = [NSString stringWithFormat:@"%@|%d|%d|%d|%d|%.2f,%.2f,%.2f|%@",
                          uri, isSaved ? 1 : 0, SGRPlainCheckOn() ? 1 : 0, nextDislikeHidden ? 1 : 0,
                          banSelected ? 1 : 0, r, g, b, banLabel];
    if ([_lastNPSaveDislikeKey isEqualToString:stateKey]) return;
    _lastNPSaveDislikeKey = [stateKey copy];

    [_npStarButton setImage:SGRNowPlayingSaveImage(isSaved) forState:UIControlStateNormal];
    _npStarButton.hidden = (uri.length == 0);
    _npStarButton.accessibilityLabel = isSaved ? SGL(@"Remove from Your Library") : SGL(@"Add to Your Library");

    BOOL wasDislikeHidden = _npDislikeButton.hidden;
    _npDislikeButton.hidden = nextDislikeHidden;
    if (!nextDislikeHidden) {
        [_npDislikeButton setImage:SGRNowPlayingDislikeImageFromControl(banBtn) forState:UIControlStateNormal];
        if (banLabel.length) {
            _npDislikeButton.accessibilityLabel = banLabel;
        }
    }
    if (wasDislikeHidden != nextDislikeHidden) {
        [self setNeedsLayout];
    }
}

- (void)handlePlayerInfoUpdated:(__unused NSNotification *)note {
    if (self.hidden || !self.window) return;
    [self updateNowPlayingSaveStateOnly];
    if (!_landscapeMode) {
        SGRPlayerInfoLayoutMetrics m = {0};
        UIFont *tFont = nil, *sFont = nil;
        UIColor *tColor = nil, *sColor = nil;
        if (SGRPlayerReadInfoLayoutMetrics(&m, &tFont, &tColor, &sFont, &sColor) && m.valid) {
            BOOL podBottomChanged = NO;
            if (m.hasInlineCover && m.mediaBottomY > 10.0 && fabs(_cachedPodcastHeaderBottom - m.mediaBottomY) > 1.0) {
                _cachedPodcastHeaderBottom = m.mediaBottomY;
                podBottomChanged = _isPodcastMode;
            }
            BOOL changed = podBottomChanged || !CGRectEqualToRect(_npTitleLabel.frame, m.titleFrame)
                        || !CGRectEqualToRect(_npArtistLabel.frame, m.subtitleFrame)
                        || (tFont && ![_npTitleLabel.font isEqual:tFont])
                        || (sFont && ![_npArtistLabel.font isEqual:sFont])
                        || (m.hasAddButton && hypot(_npStarButton.center.x - m.addButtonCenter.x, _npStarButton.center.y - m.addButtonCenter.y) > 0.5)
                        || (m.hasDislikeButton && hypot(_npDislikeButton.center.x - m.dislikeButtonCenter.x, _npDislikeButton.center.y - m.dislikeButtonCenter.y) > 0.5);
            if (changed) {
                [self setNeedsLayout];
            }
        }
    }
}

- (void)updateNowPlayingSaveStateOnly {
    [self applyNowPlayingSaveStateForURI:[SGRQueueSession shared].nowPlayingItem.uri];
}

- (void)handleAccentChanged:(__unused NSNotification *)note {
    [self refreshAccentDependentUIAnimated:YES];
}

- (void)refreshAccentDependentUIAnimated:(BOOL)animated {
    _lastNPSaveDislikeKey = nil;
    [self updateNowPlayingSaveStateOnly];
    if (_isEditMode) {
        [self updateEditHeaderTitles];
        for (SGRQueueRowView *row in _userQueueRowViews) {
            [row updateCheckmarkAppearanceAnimated:animated];
        }
        for (SGRQueueRowView *row in _queueRowViews) {
            [row updateCheckmarkAppearanceAnimated:animated];
        }
    }
}

- (void)updateContinueHeaderContent {
    if (_isEditMode || _animatingAutoplayFadeOut) return;
    BOOL isAutoplaySection = NO;
    if (_futureItems.count > 0 && _futureItems.firstObject.isAutoplay) {
        isAutoplaySection = YES;
    } else if (_futureItems.count > 0 && SGRIsNonContextURI([SGRQueueSession shared].activeContextURI)) {
        isAutoplaySection = YES;
    }

    _continueTitleLabel.attributedText = nil;
    _continueTitleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    _continueTitleLabel.textColor = UIColor.whiteColor;
    BOOL separateSections = SGRPlayerQueueSeparateSections();
    _continueTitleLabel.text = separateSections ? SGL(@"Continue Playing") : SGL(@"Queue");

    if (!separateSections) {
        _continueSubtitleLabel.text = @"";
        _continueSubtitleLabel.hidden = YES;
    } else if (isAutoplaySection) {
        _continueSubtitleLabel.text = SGL(@"AutoPlaying similar music");
    } else {
        _continueSubtitleLabel.text = [SGRQueueSession shared].contextSubtitle ?: @"";
    }
}

- (void)updateNowPlayingCardWithItem:(SGRQueueItem *)item subtitle:(NSString *)subtitle {
    NSString *titleText = item.title.length ? item.title : SGL(@"Not Playing");
    if (![_lastNPTitleKey isEqualToString:titleText]) {
        _lastNPTitleKey = [titleText copy];
        _npTitleLabel.trailingBadgeImage = nil;
        _npTitleLabel.text = titleText;
    }

    NSString *artistText = item.artist ?: @"";
    if (!artistText.length) {
        NSString *stateArtist = SGPlayerState().track.artistName ?: @"";
        if (stateArtist.length) artistText = stateArtist;
    }
    if (!artistText.length && item.albumURI.length) {
        for (SGRQueueItem *cand in _futureItems) {
            if (cand.artist.length && [cand.albumURI isEqualToString:item.albumURI]) {
                artistText = cand.artist;
                break;
            }
        }
    }
    NSString *artistKey = [NSString stringWithFormat:@"%@|%d", artistText, item.isExplicit ? 1 : 0];
    if (![_lastNPArtistKey isEqualToString:artistKey]) {
        _lastNPArtistKey = [artistKey copy];
        _npArtistLabel.leadingBadgeImage = item.isExplicit ? SGRExplicitBadgeImageNP() : nil;
        _npArtistLabel.leadingBadgeGap = 5.0;
        _npArtistLabel.text = artistText;
    }
    [self updateContinueHeaderContent];
    [self applyNowPlayingSaveStateForURI:item.uri];

    UIImage *liveArt = SGRNowPlayingArtwork(NULL, NULL);
    if (liveArt) {
        _npArtView.image = liveArt;
    } else if (item.artworkURL) {
        NSString *u = item.artworkURL.absoluteString ?: @"";
        UIImage *cached = [SGRQueueImageCache() objectForKey:u];
        if (cached) {
            _npArtView.image = cached;
            _loadedNPArtURL = [u copy];
        } else if (![u isEqualToString:_loadedNPArtURL]) {
            _loadedNPArtURL = [u copy];
            NSString *expectedURL = _loadedNPArtURL;
            __weak typeof(self) weakSelf = self;
            SGRLoadQueueArtwork(item.artworkURL, ^(UIImage *image) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf && image && [strongSelf->_loadedNPArtURL isEqualToString:expectedURL]) {
                    strongSelf->_npArtView.image = image;
                }
            });
        }
    }
    [self syncLivePlayerHeaderMode];
}

- (void)reconcileStaticSectionItems:(NSArray<SGRQueueItem *> *)items
                          rowsByKey:(NSMutableDictionary<NSString *, SGRQueueRowView *> * __strong *)rowsByKeyPtr
                           rowViews:(NSMutableArray<SGRQueueRowView *> *)rowViews
                          container:(UIView *)container
                          isHistory:(BOOL)isHistory
                        isUserQueue:(BOOL)isUserQueue
                              width:(CGFloat)w
                        animateKept:(BOOL)animateKept {
    NSMutableDictionary<NSString *, SGRQueueRowView *> *oldMap = *rowsByKeyPtr;
    NSMutableDictionary<NSString *, SGRQueueRowView *> *nextMap = [NSMutableDictionary dictionaryWithCapacity:items.count];
    NSMutableArray<SGRQueueRowView *> *nextViews = [NSMutableArray arrayWithCapacity:items.count];
    CGFloat pitch = isHistory ? kHistoryRowPitch : kQueueRowPitch;

    for (NSUInteger i = 0; i < items.count; i++) {
        SGRQueueItem *it = items[i];
        SGRQueueRowView *row = oldMap[it.key];
        CGRect targetFrame = CGRectMake(0.0, i * pitch, w, pitch);
        BOOL existed = (row != nil);
        if (existed) {
            [oldMap removeObjectForKey:it.key];
        } else {
            row = [[SGRQueueRowView alloc] initWithFrame:targetFrame];
            row.delegate = self;
            [container addSubview:row];
        }
        row.sideMargin = [self sideMargin];
        row.isUserQueue = isUserQueue;
        row.isEditMode = (!isHistory && _isEditMode);
        row.isSelectedForEdit = (!isHistory && [_selectedItemKeys containsObject:it.key]);
        [row configureWithItem:it isHistory:isHistory rowIndex:(NSInteger)i];
        if (!existed || !animateKept) {
            row.frame = targetFrame;
            row.alpha = 1.0;
        }
        nextMap[it.key] = row;
        [nextViews addObject:row];
    }
    for (SGRQueueRowView *obsolete in oldMap.allValues) {
        [obsolete removeFromSuperview];
    }
    *rowsByKeyPtr = nextMap;
    [rowViews setArray:nextViews];
}

- (NSUInteger)autoplaySplitIndexInItems:(NSArray<SGRQueueItem *> *)items {
    if (!SGRPlayerQueueSeparateSections() || items.count < 2) return NSNotFound;
    for (NSUInteger i = 0; i < items.count; i++) {
        if (items[i].isAutoplay) {
            return (i > 0) ? i : NSNotFound;
        }
    }
    return NSNotFound;
}

- (NSUInteger)currentAutoplaySplitIndex {
    return [self autoplaySplitIndexInItems:_futureItems];
}

- (CGFloat)continueRowOriginYAtIndex:(NSUInteger)idx splitIndex:(NSUInteger)splitIdx {
    CGFloat y = idx * kQueueRowPitch;
    if (splitIdx != NSNotFound && splitIdx > 0 && idx >= splitIdx) {
        y += kAutoplaySplitTotalOffset;
    }
    return y;
}

- (CGFloat)continueRowsTotalHeightForCount:(NSUInteger)count splitIndex:(NSUInteger)splitIdx {
    if (count == 0) return 0.0;
    CGFloat h = count * kQueueRowPitch;
    if (splitIdx != NSNotFound && splitIdx > 0 && splitIdx < count) {
        h += kAutoplaySplitTotalOffset;
    }
    return h;
}

- (void)layoutContinueRowViewsForWidth:(CGFloat)w
                            splitIndex:(NSUInteger)splitIdx
                          skipDragging:(BOOL)skipDragging
                           targetAlpha:(CGFloat)targetAlpha {
    CGFloat margin = [self sideMargin];
    for (NSUInteger i = 0; i < _queueRowViews.count; i++) {
        SGRQueueRowView *row = _queueRowViews[i];
        if (fabs(row.sideMargin - margin) >= 0.25) {
            row.sideMargin = margin;
            [row setNeedsLayout];
        }
        if (skipDragging && row == _draggingRow) continue;
        CGRect f = CGRectMake(0.0, [self continueRowOriginYAtIndex:i splitIndex:splitIdx], w, kQueueRowPitch);
        if (!CGRectEqualToRect(row.frame, f)) row.frame = f;
        if (targetAlpha >= 0.0) row.alpha = targetAlpha;
    }
}

- (void)layoutAutoplaySubheaderForWidth:(CGFloat)w splitIndex:(NSUInteger)splitIdx {
    if (_isPodcastMode || splitIdx == NSNotFound || splitIdx == 0 || splitIdx >= _futureItems.count) {
        _autoplaySubheaderView.hidden = YES;
        _autoplaySubheaderView.alpha = 1.0;
        return;
    }
    CGFloat margin = [self sideMargin];
    CGFloat y = splitIdx * kQueueRowPitch + kAutoplaySubheaderTopGap;
    _autoplaySubheaderView.hidden = NO;
    _autoplaySubheaderView.alpha = 1.0;
    _autoplaySubheaderView.frame = CGRectMake(0.0, y, w, kAutoplaySubheaderHeight);
    CGSize iconSize = _autoplaySubheaderIconView.image ? _autoplaySubheaderIconView.image.size : CGSizeMake(19.0, 13.0);
    CGFloat iconW = ceil(iconSize.width);
    CGFloat iconH = ceil(iconSize.height);
    _autoplaySubheaderIconView.frame = CGRectMake(margin, 10.5 - iconH * 0.5, iconW, iconH);
    CGFloat titleX = margin + iconW + 5.0;
    CGFloat maxW = MAX(80.0, w - margin * 2.0);
    _autoplaySubheaderTitleLabel.frame = CGRectMake(titleX, 0.0, MAX(60.0, maxW - (iconW + 5.0)), 21.0);
    _autoplaySubheaderSubtitleLabel.frame = CGRectMake(margin, 20.2, maxW, 17.0);
    [_queueRowsContainerView bringSubviewToFront:_autoplaySubheaderView];
}

- (NSArray<SGRQueueRowView *> *)reconcileContinueRowsForWidth:(CGFloat)w
                                                   animateKept:(BOOL)animateKept
                                                  hideInserted:(BOOL)hideInserted
                                                   hasInserted:(BOOL *)outHasInserted {
    [self cleanupDyingContinueRows];

    NSUInteger splitIdx = [self currentAutoplaySplitIndex];
    NSMutableDictionary<NSString *, SGRQueueRowView *> *nextQueueMap = [NSMutableDictionary dictionaryWithCapacity:_futureItems.count];
    NSMutableArray<SGRQueueRowView *> *nextQueueViews = [NSMutableArray arrayWithCapacity:_futureItems.count];
    BOOL anyInserted = NO;

    for (NSUInteger i = 0; i < _futureItems.count; i++) {
        SGRQueueItem *it = _futureItems[i];
        SGRQueueRowView *row = _queueRowsByKey[it.key];
        CGRect targetFrame = CGRectMake(0.0, [self continueRowOriginYAtIndex:i splitIndex:splitIdx], w, kQueueRowPitch);
        BOOL isExisting = (row != nil);
        if (isExisting) {
            if (it.key.length) [_queueRowsByKey removeObjectForKey:it.key];
        } else {
            row = [[SGRQueueRowView alloc] initWithFrame:targetFrame];
            row.delegate = self;
            if (hideInserted) {
                row.alpha = 0.0;
            }
            anyInserted = YES;
            [_queueRowsContainerView addSubview:row];
        }
        row.sideMargin = [self sideMargin];
        row.isUserQueue = NO;
        row.isEditMode = _isEditMode;
        row.isSelectedForEdit = (it.key.length > 0 && [_selectedItemKeys containsObject:it.key]);
        [row configureWithItem:it isHistory:NO rowIndex:(NSInteger)i];
        if (isExisting && !animateKept) {
            row.frame = targetFrame;
            row.alpha = 1.0;
        }
        if (it.key.length) nextQueueMap[it.key] = row;
        [nextQueueViews addObject:row];
    }

    NSArray<SGRQueueRowView *> *removedRows = _queueRowsByKey.allValues;
    _queueRowsByKey = nextQueueMap;
    [_queueRowViews setArray:nextQueueViews];
    if (outHasInserted) *outHasInserted = anyInserted;
    return removedRows;
}

- (void)reconcileTrackRowsAnimated:(BOOL)animateReorder {
    CGFloat w = MAX(320.0, self.bounds.size.width);
    BOOL shouldAnimate = (animateReorder && !SGRReduceMotion());
    NSSet<NSString *> *movedKeys = shouldAnimate ? _pendingMoveUpAnimatedKeys : nil;

    // 1 & 2A. Reconcile History and User Queue ("Queue") rows via shared helper
    [self reconcileStaticSectionItems:_historyItems
                            rowsByKey:&_historyRowsByKey
                             rowViews:_historyRowViews
                            container:_historyRowsContainerView
                            isHistory:YES
                          isUserQueue:NO
                                width:w
                          animateKept:NO];
    [self reconcileStaticSectionItems:_userQueueItems
                            rowsByKey:&_userQueueRowsByKey
                             rowViews:_userQueueRowViews
                            container:_userQueueRowsContainerView
                            isHistory:NO
                          isUserQueue:YES
                                width:w
                          animateKept:shouldAnimate];

    // 2B. Reconcile Continue Playing Rows by key (smooth ~0.35s spring reorder on Shuffle toggle / Move up, zero artwork flash)
    NSArray<SGRQueueRowView *> *removedRows = [self reconcileContinueRowsForWidth:w
                                                                      animateKept:shouldAnimate
                                                                     hideInserted:shouldAnimate
                                                                      hasInserted:NULL];

    NSUInteger splitIdx = [self currentAutoplaySplitIndex];
    if (shouldAnimate) {
        BOOL showSubheader = (splitIdx != NSNotFound && splitIdx < _futureItems.count);
        if (showSubheader && _autoplaySubheaderView.hidden) {
            [self layoutAutoplaySubheaderForWidth:w splitIndex:splitIdx];
            _autoplaySubheaderView.alpha = 0.0;
        }
        if (movedKeys.count > 0) {
            for (SGRQueueRowView *r in _userQueueRowViews) {
                if ([movedKeys containsObject:r.item.key]) {
                    [_userQueueRowsContainerView bringSubviewToFront:r];
                }
            }
            for (SGRQueueRowView *r in _queueRowViews) {
                if ([movedKeys containsObject:r.item.key]) {
                    [_queueRowsContainerView bringSubviewToFront:r];
                }
            }
        }
        NSTimeInterval duration = (movedKeys.count > 0) ? 0.38 : 0.35;
        CGFloat damping = (movedKeys.count > 0) ? 0.84 : 0.82;
        __weak typeof(self) weakSelf = self;
        [UIView animateWithDuration:duration delay:0 usingSpringWithDamping:damping initialSpringVelocity:0.0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            for (NSUInteger i = 0; i < s->_userQueueRowViews.count; i++) {
                SGRQueueRowView *r = s->_userQueueRowViews[i];
                r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
                r.alpha = 1.0;
            }
            if (s->_userQueueItems.count > 0) {
                s->_addSongsRowControl.frame = CGRectMake(0.0, s->_userQueueRowViews.count * kQueueRowPitch, w, kAddSongsRowHeight);
            }
            [s layoutContinueRowViewsForWidth:w splitIndex:splitIdx skipDragging:YES targetAlpha:1.0];
            if (showSubheader) {
                [s layoutAutoplaySubheaderForWidth:w splitIndex:splitIdx];
            } else {
                s->_autoplaySubheaderView.alpha = 0.0;
            }
            for (SGRQueueRowView *oldRow in removedRows) {
                oldRow.alpha = 0.0;
            }
            [s updateStickyHeadersAndClipping];
        } completion:^(__unused BOOL finished) {
            for (SGRQueueRowView *oldRow in removedRows) {
                [oldRow removeFromSuperview];
            }
            __strong typeof(weakSelf) s = weakSelf;
            if (s && !s->_activeAutoplayToggleAnimation) {
                [s layoutAutoplaySubheaderForWidth:s.bounds.size.width splitIndex:[s currentAutoplaySplitIndex]];
            }
        }];
    } else {
        for (SGRQueueRowView *oldRow in removedRows) {
            [oldRow removeFromSuperview];
        }
        for (SGRQueueRowView *r in _userQueueRowViews) {
            r.alpha = 1.0;
        }
        for (SGRQueueRowView *r in _queueRowViews) {
            r.alpha = 1.0;
        }
        [self layoutAutoplaySubheaderForWidth:w splitIndex:splitIdx];
    }
}

#pragma mark - Layout, Sticky Headers & Feathered Clipping Planes

- (void)configureEmptyQueuePromptForAutoplay:(BOOL)autoplayOn {
    NSInteger mode;
    NSAttributedString *target;
    NSString *accessLabel;
    if (_isPodcastMode) {
        mode = 2;
        target = _emptyPromptPodcastText;
        accessLabel = SGL(@"Your Queue is Empty. Episodes you add to the queue will appear here.");
    } else {
        BOOL showOffTip = (!autoplayOn && SGRPlayerQueueShowAutoplayTipEnabled());
        mode = showOffTip ? 0 : 1;
        target = showOffTip ? _emptyPromptAutoplayOffText : _emptyPromptAutoplayOnText;
        accessLabel = showOffTip
            ? SGL(@"To keep music playing, turn on AutoPlay.")
            : SGL(@"There’s no music in the queue.");
    }
    if (_emptyPromptConfiguredMode == mode || !target) return;
    _emptyPromptConfiguredMode = mode;
    _emptyQueuePromptLabel.layer.compositingFilter = _isPodcastMode ? nil : @"plusL";
    _emptyQueuePromptLabel.attributedText = target;
    _emptyQueuePromptLabel.accessibilityLabel = accessLabel;
}

- (void)cleanupDyingContinueRows {
    for (SGRQueueRowView *oldRow in _dyingContinueRows) {
        [oldRow removeFromSuperview];
    }
    [_dyingContinueRows removeAllObjects];
    _dyingContinueRowsCount = 0;
    _dyingContinueSplitIndex = NSNotFound;
}

- (void)cleanupDyingRemoveRows {
    for (SGRQueueRowView *oldRow in _dyingRemoveRows) {
        [oldRow removeFromSuperview];
    }
    [_dyingRemoveRows removeAllObjects];
}

- (void)resetAutoplayToggleAnimationState {
    _autoplayToggleGeneration++;
    _activeAutoplayToggleAnimation = NO;
    _animatingAutoplayReveal = NO;
    _animatingAutoplayFadeOut = NO;
    [self cleanupDyingContinueRows];
    _continueHeaderView.clipsToBounds = NO;
    _continueHeaderView.transform = CGAffineTransformIdentity;
    _continueHeaderView.alpha = 1.0;
    _queueRowsContainerView.transform = CGAffineTransformIdentity;
    _queueRowsClipView.alpha = 1.0;
    _autoplaySubheaderView.alpha = 1.0;
    _emptyQueuePromptLabel.alpha = 1.0;
    [self updateContinueHeaderContent];
}

- (void)placeEmptyQueuePromptForWidth:(CGFloat)w {
    CGFloat topY = [self firstSectionHeaderNaturalDocY];
    if (_isPodcastMode) {
        CGFloat maxW = MIN(300.0, MAX(220.0, w - [self sideMargin] * 2.0));
        CGRect rect = _emptyPromptPodcastText
            ? [_emptyPromptPodcastText boundingRectWithSize:CGSizeMake(maxW, CGFLOAT_MAX)
                                                    options:(NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading)
                                                    context:nil]
            : CGRectMake(0.0, 0.0, maxW, 76.0);
        CGFloat h = MAX(72.0, ceil(rect.size.height) + 4.0);
        _emptyQueuePromptLabel.bounds = CGRectMake(0.0, 0.0, maxW, h);
        CGFloat viewportH = _scrollView.bounds.size.height > 100.0 ? _scrollView.bounds.size.height : self.bounds.size.height;
        CGFloat centerY = _landscapeMode
            ? MIN(170.0, MAX(topY + h * 0.5 + 8.0, (topY + viewportH) * 0.45))
            : ((viewportH > topY + h + 24.0) ? (topY + (viewportH - topY) * 0.44) : (topY + 95.0));
        _emptyQueuePromptLabel.center = CGPointMake(w * 0.5, centerY);
        return;
    }
    _emptyQueuePromptLabel.bounds = CGRectMake(0.0, 0.0, 300.0, 56.0);
    _emptyQueuePromptLabel.center = CGPointMake(w * 0.5, _landscapeMode ? 185.0 : (topY + 95.0));
}

- (CGFloat)historyHeaderPinOffset {
    return _landscapeMode ? 14.0 : kPortraitHistoryHeaderPinOffset;
}

static NSArray *SGRTopFadeColors(BOOL isOff) {
    static NSArray *offColors, *onColors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id white = (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor;
        offColors = @[white, white];
        onColors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
            white,
            white
        ];
    });
    return isOff ? offColors : onColors;
}

- (CAGradientLayer *)createSectionTopFadeMask {
    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.startPoint = CGPointMake(0.5, 0.0);
    mask.endPoint = CGPointMake(0.5, 1.0);
    mask.colors = SGRTopFadeColors(NO);
    return mask;
}

- (CGFloat)sectionTopFadeHeight {
    return _landscapeMode ? 6.5 : 8.0;
}

- (void)expandContinueClipForTargetTop:(CGFloat)targetRowsTop fadeHeight:(CGFloat)fadeH {
    CGRect curClip = _queueRowsClipView.frame;
    CGFloat slideDelta = MAX(0.0, curClip.origin.y - targetRowsTop);
    _queueRowsClipView.frame = CGRectMake(curClip.origin.x, curClip.origin.y, curClip.size.width, curClip.size.height + slideDelta);
    [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
}

- (void)updateTopFadeMask:(CAGradientLayer *)mask forBounds:(CGRect)bounds fadeHeight:(CGFloat)fadeH {
    if (!mask) return;
    CGFloat h = bounds.size.height;
    if (h <= 0.5) {
        if (!CGRectEqualToRect(mask.frame, bounds)) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            mask.frame = bounds;
            [CATransaction commit];
        }
        return;
    }
    BOOL isOff = (fadeH <= 0.05);
    CGFloat fade = isOff ? 0.0 : MIN(1.0, fadeH / h);
    if (CGRectEqualToRect(mask.frame, bounds) && mask.locations.count >= 2) {
        if (isOff && mask.locations.count == 2) return;
        if (!isOff && mask.locations.count == 5 && fabs([mask.locations[3] doubleValue] - fade) < 0.001) return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = bounds;
    mask.colors = SGRTopFadeColors(isOff);
    mask.locations = isOff ? @[@0.0, @1.0] : @[@0.0, @(fade * 0.30), @(fade * 0.65), @(fade), @1.0];
    [CATransaction commit];
}

- (CGFloat)continueHeaderPinOffset {
    return 0.0;
}

- (CGFloat)continueSectionHeaderHeight {
    if (!SGRPlayerQueueSeparateSections()) {
        return kUserQueueHeaderHeight;
    }
    return _landscapeMode ? 48.0 : kContinueSectionHeaderHeight;
}

- (CGFloat)historyTotalHeight {
    if (_historyItems.count == 0) return 0.0;
    return [self historyHeaderPinOffset] + kHistoryHeaderHeight + _historyItems.count * kHistoryRowPitch + kHistoryBottomGap;
}

- (void)applyHistoryInsetPreservingOffset {
    CGFloat histH = [self historyTotalHeight];
    UIEdgeInsets targetInset = UIEdgeInsetsMake(histH, 0.0, 36.0, 0.0);
    if (UIEdgeInsetsEqualToEdgeInsets(_scrollView.contentInset, targetInset)) return;
    // Never mutate UIScrollView.contentInset mid-drag or mid-deceleration, which shifts UIKit's pan anchor under the finger.
    if (_scrollView.isTracking || _scrollView.isDragging || _scrollView.isDecelerating) return;

    CGFloat oldTop = _scrollView.contentInset.top;
    CGPoint savedOffset = _scrollView.contentOffset;
    if (histH == 0.0 && savedOffset.y < 0.0) {
        savedOffset.y = 0.0;
    } else if (savedOffset.y < -2.0 && oldTop > 0.0 && histH > 0.0) {
        // A finished track appended at the bottom of History shifts upper History rows by -(histH - oldTop) in docY
        savedOffset.y -= (histH - oldTop);
    }
    _scrollView.contentInset = targetInset;
    _scrollView.contentOffset = savedOffset;
}

- (void)layoutNowPlayingCardForWidth:(CGFloat)w sideMargin:(CGFloat)margin {
    _npArtView.hidden = _landscapeMode;
    _npArtView.frame = CGRectMake(margin, 0.0, 72.0, 72.0);
    SGRApplyQueueArtworkCorners(_npArtView.layer, _isPodcastMode, 72.0, SGRRadiusCover, YES);
    _npArtShadow.hidden = _landscapeMode;
    _npArtShadow.frame = _npArtView.frame;
    _npArtShadow.cornerRadius = _npArtView.layer.cornerRadius;
    _npDetailsView.bounds = CGRectMake(0.0, 0.0, w, 72.0);
    _npDetailsView.center = CGPointMake(w * 0.5, 36.0);

    SGRPlayerInfoLayoutMetrics infoMetrics = {0};
    UIFont *liveTitleFont = nil, *liveSubtitleFont = nil;
    UIColor *liveTitleColor = nil, *liveSubtitleColor = nil;
    if (!_landscapeMode) {
        SGRPlayerReadInfoLayoutMetrics(&infoMetrics, &liveTitleFont, &liveTitleColor, &liveSubtitleFont, &liveSubtitleColor);
        if (infoMetrics.valid && infoMetrics.hasInlineCover && infoMetrics.mediaBottomY > 10.0) {
            _cachedPodcastHeaderBottom = infoMetrics.mediaBottomY;
        }
    }

    CGFloat moreW = 44.0, starW = 44.0;
    CGFloat moreCenterX = w - margin - 17.0;
    CGFloat starCenterX = _landscapeMode
        ? (w - margin - 64.67)
        : ((infoMetrics.valid && infoMetrics.hasAddButton) ? infoMetrics.addButtonCenter.x : (w - margin - 14.0));
    CGFloat dislikeCenterX = (!_landscapeMode && infoMetrics.valid && infoMetrics.hasDislikeButton)
        ? infoMetrics.dislikeButtonCenter.x
        : (starCenterX - 38.0);
    CGFloat npBtnCenterY = _landscapeMode
        ? 22.83
        : ((infoMetrics.valid && infoMetrics.hasAddButton) ? infoMetrics.addButtonCenter.y : 36.0);

    _npMoreButton.hidden = !_landscapeMode;
    _npMoreButton.bounds = CGRectMake(0.0, 0.0, moreW, moreW);
    _npMoreButton.center = CGPointMake(moreCenterX, npBtnCenterY);
    _npStarButton.bounds = CGRectMake(0.0, 0.0, starW, starW);
    _npStarButton.center = CGPointMake(starCenterX, npBtnCenterY);
    _npDislikeButton.bounds = CGRectMake(0.0, 0.0, starW, starW);
    _npDislikeButton.center = CGPointMake(dislikeCenterX, npBtnCenterY);

    if (!_landscapeMode && infoMetrics.valid) {
        _npTitleLabel.font = liveTitleFont ?: SGRQueueFont(20.0, UIFontWeightBold);
        _npTitleLabel.textColor = liveTitleColor ?: UIColor.whiteColor;
        _npArtistLabel.font = liveSubtitleFont ?: SGRQueueFont(15.0, UIFontWeightRegular);
        _npArtistLabel.textColor = liveSubtitleColor ?: [UIColor colorWithWhite:1.0 alpha:0.65];
        _npArtistLabel.layer.compositingFilter = nil;
        _npTitleLabel.frame = infoMetrics.titleFrame;
        _npArtistLabel.frame = infoMetrics.subtitleFrame;
    } else if (!_landscapeMode) {
        CGFloat npTextLeft = margin + 72.0 + 16.0;
        CGFloat leadingBtnCenterX = !_npDislikeButton.hidden ? dislikeCenterX : starCenterX;
        CGFloat npAvailW = MAX(40.0, (leadingBtnCenterX - 18.0) - npTextLeft);
        _npTitleLabel.font = SGRQueueFont(20.0, UIFontWeightBold);
        _npTitleLabel.textColor = UIColor.whiteColor;
        _npArtistLabel.font = SGRQueueFont(15.0, UIFontWeightRegular);
        _npArtistLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
        _npArtistLabel.layer.compositingFilter = nil;
        _npTitleLabel.frame = CGRectMake(npTextLeft, 14.0, npAvailW, 25.0);
        _npArtistLabel.frame = CGRectMake(npTextLeft, 40.0, npAvailW, 19.0);
    } else {
        CGFloat npTextLeft = margin;
        CGFloat leadingBtnCenterX = !_npDislikeButton.hidden ? dislikeCenterX : starCenterX;
        CGFloat npAvailW = MAX(40.0, (leadingBtnCenterX - 18.0) - npTextLeft);
        _npTitleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
        _npTitleLabel.textColor = UIColor.whiteColor;
        _npArtistLabel.font = SGRQueueFont(15.0, UIFontWeightRegular);
        _npArtistLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
        _npArtistLabel.layer.compositingFilter = @"plusL";
        _npTitleLabel.frame = CGRectMake(npTextLeft, 1.2, npAvailW, 21.0);
        _npArtistLabel.frame = CGRectMake(npTextLeft, 24.0, npAvailW, 19.0);
    }
}

- (void)layoutPillsBarForWidth:(CGFloat)w sideMargin:(CGFloat)margin {
    NSUInteger numPills = [self activePillCount];
    for (NSUInteger i = 0; i < kSGRQueueMaxPills; i++) {
        _pillButtons[i].hidden = YES;
    }
    CGFloat pillW = _landscapeMode ? 83.0 : 72.5;
    if (numPills > 0) {
        CGFloat pillGap = 12.0;
        pillW = SGRQueueComputePillWidth(w, margin, numPills, &pillGap);
        for (NSUInteger idx = 0; idx < numPills; idx++) {
            UIButton *p = _pillButtons[idx];
            p.hidden = NO;
            p.tag = (NSInteger)idx;
            p.bounds = CGRectMake(0.0, 0.0, pillW, 38.0);
            p.center = CGPointMake(margin + idx * (pillW + pillGap) + pillW * 0.5, 19.0);
        }
    }
    CGSize pillSize = CGSizeMake(pillW, 38.0);
    if (!CGSizeEqualToSize(pillSize, _lastPillRenderSize)) {
        _lastPillRenderSize = pillSize;
        [self updatePlaybackPillsWithState:SGPlayerState()];
    }
}

- (void)layoutSectionHeadersForWidth:(CGFloat)w
                          sideMargin:(CGFloat)margin
                        hasUserQueue:(BOOL)hasUserQueue
                         hasContinue:(BOOL)hasContinue
                    separateSections:(BOOL)separateSections
                          queueEmpty:(BOOL)queueEmpty {
    BOOL isDJ = SGRIsDJSession();
    CGFloat editW = 44.0, doneW = 48.0, clearW = 48.0, djW = 120.0;
    CGFloat rightMargin = w - margin;

    CGFloat uqTitleMaxW = _isEditMode
        ? MAX(80.0, rightMargin - doneW - 8.0 - clearW - 8.0 - margin)
        : MAX(80.0, rightMargin - editW - (isDJ ? (10.0 + djW) : 0.0) - 8.0 - margin);
    _userQueueTitleLabel.frame = CGRectMake(margin, 3.0, MIN(185.0, uqTitleMaxW), 22.0);
    if (_isEditMode) {
        _userQueueEditButton.hidden = YES;
        _userQueueDoneButton.hidden = NO;
        _userQueueDoneButton.frame = CGRectMake(rightMargin - doneW, -8.33, doneW, 44.0);
        _userQueueClearButton.hidden = NO;
        _userQueueClearButton.alpha = 1.0;
        _userQueueClearButton.frame = CGRectMake(rightMargin - doneW - 8.0 - clearW, -8.33, clearW, 44.0);
        _nextDJSetButton.hidden = YES;
    } else {
        _userQueueDoneButton.hidden = YES;
        _userQueueClearButton.hidden = YES;
        _userQueueEditButton.hidden = NO;
        _userQueueEditButton.frame = CGRectMake(rightMargin - editW, -8.33, editW, 44.0);
        _nextDJSetButton.hidden = !isDJ;
        if (isDJ) {
            _nextDJSetButton.frame = CGRectMake(rightMargin - editW - 10.0 - djW, -1.33, djW, 30.0);
        }
    }

    BOOL showContinueFallbackDone = (hasUserQueue && hasContinue && _isEditMode && _userQueueHeaderView.alpha < 0.35);
    CGFloat continueRightReserve = hasUserQueue
        ? (showContinueFallbackDone ? (doneW + 8.0) : 0.0)
        : (_isEditMode ? (doneW + 8.0 + clearW + 8.0) : (isDJ ? 180.0 : 60.0));
    CGFloat contContextW = MAX(80.0, w - margin * 2.0 - continueRightReserve);
    _continueTitleLabel.frame = CGRectMake(margin, separateSections ? 0.0 : 3.0, contContextW, separateSections ? 21.0 : 22.0);
    _continueSubtitleLabel.frame = CGRectMake(margin, 20.2, contContextW, 17.0);
    _continueContextControl.frame = CGRectMake(margin, 0.0, contContextW, 38.0);
    BOOL isAutoplayHeader = (_futureItems.count > 0 && (_futureItems.firstObject.isAutoplay || SGRIsNonContextURI([SGRQueueSession shared].activeContextURI)));
    NSString *ctxURI = [SGRQueueSession shared].activeContextURI;
    BOOL hasContextLink = (ctxURI.length > 0 && !SGRIsNonContextURI(ctxURI) && _continueSubtitleLabel.text.length > 0);
    _continueContextControl.userInteractionEnabled = (!_isEditMode && !isAutoplayHeader && hasContextLink);
    _continueContextControl.accessibilityTraits = UIAccessibilityTraitButton;
    _continueContextControl.accessibilityLabel = _continueSubtitleLabel.text.length ? [NSString stringWithFormat:SGL(@"Continue Playing, %@"), _continueSubtitleLabel.text] : SGL(@"Continue Playing");
    if (!_activeAutoplayToggleAnimation && _activeDeleteAnimations == 0) {
        _continueSubtitleLabel.hidden = !separateSections || (_isEditMode && !hasUserQueue) || (!hasContinue || queueEmpty);
    }

    if (hasContinue) {
        _continueDoneButton.frame = CGRectMake(rightMargin - doneW, -8.33, doneW, 44.0);
    }
    if (!_animatingAutoplayFadeOut) {
        if (!hasUserQueue && hasContinue) {
            if (_isEditMode) {
                _continueEditButton.hidden = YES;
                _continueDoneButton.hidden = NO;
                _continueClearButton.hidden = NO;
                _continueClearButton.alpha = 1.0;
                _continueClearButton.frame = CGRectMake(rightMargin - doneW - 8.0 - clearW, -8.33, clearW, 44.0);
                _nextDJSetContinueButton.hidden = YES;
            } else {
                _continueDoneButton.hidden = YES;
                _continueClearButton.hidden = YES;
                _continueEditButton.hidden = NO;
                _continueEditButton.frame = CGRectMake(rightMargin - editW, -8.33, editW, 44.0);
                _nextDJSetContinueButton.hidden = !isDJ;
                if (isDJ) {
                    _nextDJSetContinueButton.frame = CGRectMake(rightMargin - editW - 10.0 - djW, -1.33, djW, 30.0);
                }
            }
        } else {
            _continueEditButton.hidden = YES;
            _continueClearButton.hidden = YES;
            _continueDoneButton.hidden = !showContinueFallbackDone;
            _nextDJSetContinueButton.hidden = YES;
        }
    }

    _historyTitleLabel.frame = CGRectMake(margin, 3.0, 140.0, 22.0);
    _historyClearButton.hidden = (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks || _historyItems.count == 0);
    _historyClearButton.frame = CGRectMake(w - margin - 56.0, -8.33, 56.0, 44.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    if (w < 100.0 || h < 100.0) return;

    CGFloat margin = [self sideMargin];
    CGFloat viewportTop = _landscapeMode ? 52.0 : 0.0;
    CGFloat viewportBottomInset = _landscapeMode ? 82.0 : 0.0;
    CGFloat viewportH = MAX(100.0, h - viewportTop - viewportBottomInset);
    _viewportClipView.frame = CGRectMake(0.0, viewportTop, w, viewportH);

    CGFloat fadeH = _landscapeMode ? 44.0 : 38.0;
    if (!CGRectEqualToRect(_bottomFadeMask.frame, _viewportClipView.bounds) ||
        fabs(_lastBottomViewportH - viewportH) > 0.25 ||
        fabs(_lastBottomFadeH - fadeH) > 0.25) {
        _lastBottomViewportH = viewportH;
        _lastBottomFadeH = fadeH;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _bottomFadeMask.frame = _viewportClipView.bounds;
        CGFloat locStart = MAX(0.0, MIN(1.0, (viewportH - fadeH) / viewportH));
        CGFloat locMid   = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.52) / viewportH));
        CGFloat locEnd   = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.18) / viewportH));
        _bottomFadeMask.locations = @[@0.0, @(locStart), @(locMid), @(locEnd), @1.0];
        [CATransaction commit];
    }

    CGFloat targetScrollOffset = _hasPendingScrollOffset ? _pendingScrollOffset : [self currentScrollOffset];
    BOOL hadPending = _hasPendingScrollOffset;

    _scrollView.frame = _viewportClipView.bounds;
    _scrollView.verticalScrollIndicatorInsets = UIEdgeInsetsMake(0.0, 0.0, 0.0, _landscapeMode ? 18.0 : 0.0);

    [self layoutNowPlayingCardForWidth:w sideMargin:margin];
    [self layoutPillsBarForWidth:w sideMargin:margin];

    BOOL hasUserQueue = (_userQueueItems.count > 0);
    BOOL hasContinue  = (_futureItems.count > 0);
    BOOL separateSections = SGRPlayerQueueSeparateSections();
    BOOL autoplayOn   = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL queueEmpty   = (!hasUserQueue && !hasContinue);
    [self configureEmptyQueuePromptForAutoplay:autoplayOn];
    if (!_activeAutoplayToggleAnimation && _activeDeleteAnimations == 0) {
        _emptyQueuePromptLabel.hidden = !queueEmpty;
        _continueHeaderView.hidden    = (!hasContinue || queueEmpty);
        _continueTitleLabel.hidden    = (!hasContinue || queueEmpty);
        _continueSubtitleLabel.hidden = (!separateSections || !hasContinue || queueEmpty);
        _queueRowsClipView.hidden     = !hasContinue;
        _userQueueHeaderView.hidden   = !hasUserQueue;
        _userQueueRowsClipView.hidden = !hasUserQueue;
    }

    if (queueEmpty || _activeAutoplayToggleAnimation) {
        [self placeEmptyQueuePromptForWidth:w];
    }

    [self layoutSectionHeadersForWidth:w
                            sideMargin:margin
                          hasUserQueue:hasUserQueue
                           hasContinue:hasContinue
                      separateSections:separateSections
                            queueEmpty:queueEmpty];

    [self layoutRowViews:_historyRowViews pitch:kHistoryRowPitch width:w skipDragging:NO];
    [self layoutRowViews:_userQueueRowViews pitch:kQueueRowPitch width:w skipDragging:YES];
    if (hasUserQueue) {
        CGFloat addRowY = _userQueueRowViews.count * kQueueRowPitch;
        _addSongsRowControl.frame = CGRectMake(0.0, addRowY, w, kAddSongsRowHeight);
        _addSongsPlusBox.frame = CGRectMake(margin, 0.0, 48.0, 48.0);
        _addSongsPlusIcon.frame = _addSongsPlusBox.frame;
        CGFloat addTextLeft = margin + 48.0 + 12.0;
        _addSongsLabel.frame = CGRectMake(addTextLeft, 13.0, w - addTextLeft - margin, 22.0);
    }

    NSUInteger splitIdx = [self currentAutoplaySplitIndex];
    [self layoutContinueRowViewsForWidth:w splitIndex:splitIdx skipDragging:YES targetAlpha:-1.0];
    if (!_activeAutoplayToggleAnimation && _activeDeleteAnimations == 0) {
        [self layoutAutoplaySubheaderForWidth:w splitIndex:splitIdx];
    }

    CGFloat totalBottom = 0.0;
    if (hasContinue) {
        BOOL useDyingLayout = (_activeAutoplayToggleAnimation && _dyingContinueRowsCount > _queueRowViews.count);
        NSUInteger activeOrFadingCount = useDyingLayout ? _dyingContinueRowsCount : MAX((NSUInteger)1, _queueRowViews.count);
        NSUInteger bottomSplit = useDyingLayout ? _dyingContinueSplitIndex : splitIdx;
        totalBottom = [self continueRowsStartDocY] + [self continueRowsTotalHeightForCount:activeOrFadingCount splitIndex:bottomSplit] + 24.0;
    } else if (_activeAutoplayToggleAnimation && _animatingAutoplayFadeOut && _dyingContinueRowsCount > 0) {
        totalBottom = [self continueRowsStartDocY] + [self continueRowsTotalHeightForCount:_dyingContinueRowsCount splitIndex:_dyingContinueSplitIndex] + 24.0;
    } else if (hasUserQueue) {
        totalBottom = [self userQueueRowsStartDocY] + _userQueueRowViews.count * kQueueRowPitch + 48.0 + 24.0;
    } else {
        totalBottom = [self continueRowsStartDocY] + kQueueRowPitch + 24.0;
    }
    CGFloat minScrollContentH = MAX(viewportH + 92.0, totalBottom);
    if (!CGSizeEqualToSize(_scrollView.contentSize, CGSizeMake(w, minScrollContentH))) {
        _scrollView.contentSize = CGSizeMake(w, minScrollContentH);
    }
    if (hadPending || !_didSetInitialOffset) {
        _didSetInitialOffset = YES;
        _hasPendingScrollOffset = NO;
        [self setCurrentScrollOffset:targetScrollOffset];
    } else {
        [self applyHistoryInsetPreservingOffset];
        if (!_activeAutoplayToggleAnimation && !_scrollView.isTracking && !_scrollView.isDragging && !_scrollView.isDecelerating && _scrollView.layer.animationKeys.count == 0) {
            CGFloat minY = -[self historyTotalHeight];
            CGFloat maxY = MAX(0.0, _scrollView.contentSize.height - _scrollView.bounds.size.height + 36.0);
            CGFloat curY = _scrollView.contentOffset.y;
            if (curY < minY - 0.5 || curY > maxY + 0.5) {
                _scrollView.contentOffset = CGPointMake(0.0, MAX(minY, MIN(maxY, curY)));
            }
        }
    }

    [self layoutEditToolbar];
    [self updateStickyHeadersAndClipping];
}

- (void)layoutRowViews:(NSArray<SGRQueueRowView *> *)rows pitch:(CGFloat)pitch width:(CGFloat)w skipDragging:(BOOL)skipDragging {
    CGFloat margin = [self sideMargin];
    for (NSUInteger i = 0; i < rows.count; i++) {
        SGRQueueRowView *row = rows[i];
        if (fabs(row.sideMargin - margin) >= 0.25) {
            row.sideMargin = margin;
            [row setNeedsLayout];
        }
        if (skipDragging && row == _draggingRow) continue;
        CGRect f = CGRectMake(0.0, i * pitch, w, pitch);
        if (!CGRectEqualToRect(row.frame, f)) row.frame = f;
    }
}

- (CGFloat)nowPlayingHeight {
    if (!_landscapeMode && _isPodcastMode) {
        CGFloat mediaBottom = (_cachedPodcastHeaderBottom > 10.0) ? _cachedPodcastHeaderBottom : 58.0;
        return MIN(kContinueHeaderDocY, MAX(54.0, round(mediaBottom) + 15.0));
    }
    return kNowPlayingHeight;
}

- (CGFloat)pillsBarTopDocY {
    return [self nowPlayingHeight];
}

- (CGFloat)firstSectionHeaderOffset {
    return _landscapeMode ? 56.0 : kFirstSectionHeaderOffset; // 56.0 pt in Landscape (screenY = 195.0 -> cap-top 198.33)
}

- (CGFloat)firstSectionHeaderNaturalDocY {
    BOOL hasPills = ([self activePillCount] > 0);
    return [self pillsBarTopDocY] + (hasPills ? [self firstSectionHeaderOffset] : 0.0);
}

- (CGFloat)userQueueRowsStartDocY {
    return [self firstSectionHeaderNaturalDocY] + kUserQueueHeaderHeight;
}

- (CGFloat)continueHeaderNaturalDocY {
    if (_userQueueItems.count > 0) {
        CGFloat uqBottom = [self userQueueRowsStartDocY] + _userQueueRowViews.count * kQueueRowPitch + kAddSongsRowHeight;
        return uqBottom + kUserQueueToContinueGap;
    }
    return [self firstSectionHeaderNaturalDocY];
}

- (CGFloat)continueRowsStartDocY {
    if (_userQueueItems.count > 0) {
        return [self continueHeaderNaturalDocY] + kContinueAfterQueueHeaderHeight;
    }
    return [self firstSectionHeaderNaturalDocY] + [self continueSectionHeaderHeight];
}

- (NSUInteger)activePillCount {
    if (!_cachedActivePillKinds) [self refreshActivePillSlotsCache];
    return _cachedActivePillKinds.count;
}

- (void)closeParkedSwipeRowsExcept:(SGRQueueRowView *)excludedRow animated:(BOOL)animated {
    for (SGRQueueRowView *row in _historyRowViews) {
        if (row != excludedRow && row.isSwipeParked) [row closeSwipeAnimated:animated];
    }
    for (SGRQueueRowView *row in _userQueueRowViews) {
        if (row != excludedRow && row.isSwipeParked) [row closeSwipeAnimated:animated];
    }
    for (SGRQueueRowView *row in _queueRowViews) {
        if (row != excludedRow && row.isSwipeParked) [row closeSwipeAnimated:animated];
    }
}

- (BOOL)isContextSubtitleVisibleInContinuePlaying {
    if (_landscapeMode || self.hidden || !SGRPlayerQueueSeparateSections()) return NO;
    if (_futureItems.count == 0 || _continueHeaderView.hidden || _continueSubtitleLabel.hidden) return NO;
    if (_activeAutoplayToggleAnimation && _animatingAutoplayFadeOut) return NO;
    NSString *sub = _continueSubtitleLabel.text;
    NSString *ctxURI = [SGRQueueSession shared].activeContextURI;
    if (_futureItems.firstObject.isAutoplay || !sub.length || !ctxURI.length || SGRIsNonContextURI(ctxURI)) return NO;
    CGFloat viewportH = _viewportClipView.bounds.size.height;
    CGFloat contHdrH = _continueHeaderView.bounds.size.height;
    if (viewportH < 40.0 || contHdrH < 10.0) return NO;
    CGFloat contHdrDocY = _continueHeaderView.center.y - contHdrH * 0.5;
    CGFloat subTopInViewport = (contHdrDocY + CGRectGetMinY(_continueSubtitleLabel.frame)) - _scrollView.contentOffset.y;
    CGFloat subBotInViewport = subTopInViewport + CGRectGetHeight(_continueSubtitleLabel.frame);
    return (subBotInViewport >= 6.0 && subTopInViewport <= viewportH - 18.0);
}

- (void)updateStickyHeadersAndClipping {
    CGFloat w = self.bounds.size.width;
    CGFloat scrollY = _scrollView.contentOffset.y;
    CGFloat histH = [self historyTotalHeight];
    BOOL hasPills = ([self activePillCount] > 0);
    BOOL hasUserQueue = (_userQueueItems.count > 0);
    BOOL hasContinue  = (_futureItems.count > 0);
    CGFloat pinOffset = [self continueHeaderPinOffset];

    // 1. 4-Pill Bar pins at docY = MAX(pillsBarTopDocY, scrollY + pinOffset)
    CGFloat pillsPinDocY = MAX([self pillsBarTopDocY], scrollY + pinOffset);
    _pillsBarView.hidden = !hasPills;
    _pillsBarView.bounds = CGRectMake(0.0, 0.0, w, kPillsBarHeight);
    _pillsBarView.center = CGPointMake(w * 0.5, pillsPinDocY + kPillsBarHeight * 0.5);

    CGFloat subHeaderPinTop = pillsPinDocY + (hasPills ? [self firstSectionHeaderOffset] : 0.0);
    CGFloat continueNatDocY = [self continueHeaderNaturalDocY];
    CGFloat continueHdrH    = hasUserQueue ? kContinueAfterQueueHeaderHeight : [self continueSectionHeaderHeight];

    // 2A. Section 2A: User Queue ("Queue" + "Clear" & "+ Add Songs to Queue")
    if (hasUserQueue) {
        CGFloat uqNatDocY = [self firstSectionHeaderNaturalDocY];
        CGFloat uqHdrH    = kUserQueueHeaderHeight;
        CGFloat uqHdrDocY = MAX(uqNatDocY, subHeaderPinTop);
        if (hasContinue) {
            uqHdrDocY = MIN(uqHdrDocY, continueNatDocY - uqHdrH);
        }
        // Smoothly fade out "Queue / Clear" as Continue Playing pushes it up toward the 4-pill bar
        CGFloat pushDist = MAX(0.0, subHeaderPinTop - uqHdrDocY);
        CGFloat uqAlpha  = MAX(0.0, 1.0 - (pushDist / 20.0));
        CGFloat clampedHdrDocY = MAX(subHeaderPinTop - 14.0, uqHdrDocY);
        if (_activeDeleteAnimations == 0) {
            _userQueueHeaderView.alpha = uqAlpha;
        }
        _userQueueHeaderView.bounds = CGRectMake(0.0, 0.0, w, uqHdrH);
        _userQueueHeaderView.center = CGPointMake(w * 0.5, clampedHdrDocY + uqHdrH * 0.5);

        CGFloat fadeH       = [self sectionTopFadeHeight];
        CGFloat uqRowsStart = [self userQueueRowsStartDocY];
        CGFloat uqContentH  = _userQueueRowViews.count * kQueueRowPitch + kAddSongsRowHeight;
        CGFloat uqClipTop   = MAX(uqHdrDocY + uqHdrH, subHeaderPinTop + uqHdrH) - fadeH;
        CGFloat uqClipBot   = hasContinue ? MIN(uqRowsStart + uqContentH + 16.0, MAX(continueNatDocY, subHeaderPinTop)) : (uqRowsStart + uqContentH + 120.0);
        CGFloat uqClipH     = MAX(0.0, uqClipBot - uqClipTop);
        _userQueueRowsClipView.bounds = CGRectMake(0.0, 0.0, w, uqClipH);
        _userQueueRowsClipView.center = CGPointMake(w * 0.5, uqClipTop + uqClipH * 0.5);
        [self updateTopFadeMask:_userQueueTopFadeMask forBounds:_userQueueRowsClipView.bounds fadeHeight:fadeH];
        _userQueueRowsContainerView.frame = CGRectMake(0.0, uqRowsStart - uqClipTop, w, uqContentH);
    }

    if (hasUserQueue && hasContinue && _isEditMode) {
        _continueDoneButton.hidden = (_userQueueHeaderView.alpha >= 0.35);
    } else if (!hasContinue || !_isEditMode) {
        _continueDoneButton.hidden = YES;
    }

    // 2B. Section 2B: Continue Playing Sticky Header & Rows
    if (hasContinue || (_activeAutoplayToggleAnimation && _animatingAutoplayFadeOut)) {
        CGFloat contHdrDocY = MAX(continueNatDocY, subHeaderPinTop);
        if (!_animatingAutoplayReveal) {
            _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, continueHdrH);
            _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY + continueHdrH * 0.5);
        }

        CGFloat fadeH       = [self sectionTopFadeHeight];
        CGFloat contClipTop = contHdrDocY + continueHdrH - fadeH;
        CGFloat rowsStartY  = [self continueRowsStartDocY];
        BOOL useDyingClip = (_activeAutoplayToggleAnimation && _dyingContinueRowsCount > _queueRowViews.count) || !hasContinue;
        NSUInteger rowCountForClip = hasContinue ? _queueRowViews.count : _dyingContinueRowsCount;
        if (_activeAutoplayToggleAnimation && _dyingContinueRowsCount > rowCountForClip) {
            rowCountForClip = _dyingContinueRowsCount;
        }
        NSUInteger splitForClip = useDyingClip ? _dyingContinueSplitIndex : [self currentAutoplaySplitIndex];
        CGFloat contContentH = [self continueRowsTotalHeightForCount:rowCountForClip splitIndex:splitForClip];
        CGFloat contBotDocY = rowsStartY + contContentH + 120.0;
        CGFloat contClipH   = MAX(0.0, contBotDocY - contClipTop);
        _queueRowsClipView.bounds = CGRectMake(0.0, 0.0, w, contClipH);
        _queueRowsClipView.center = CGPointMake(w * 0.5, contClipTop + contClipH * 0.5);
        [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
        _queueRowsContainerView.frame = CGRectMake(0.0, rowsStartY - contClipTop, w, contContentH);
    }

    // 3. Section 1: Now Playing Card clipped strictly when scrolled up under pinned pill bar; unclipped at/below scrollY=0 so drop shadow is preserved
    CGFloat topPinnedBoundary = hasPills ? pillsPinDocY : subHeaderPinTop;
    CGFloat npClipTopDocY = (scrollY > 0.0) ? (scrollY + pinOffset) : 0.0;
    CGFloat npH = [self nowPlayingHeight];
    CGFloat npClipBottomDocY = MIN(kNowPlayingDocY + npH, topPinnedBoundary);
    CGFloat npClipH = MAX(0.0, npClipBottomDocY - npClipTopDocY);
    _nowPlayingClipView.frame = CGRectMake(0.0, npClipTopDocY, w, npClipH);
    _nowPlayingClipView.hidden = (npClipH <= 0.5);
    _nowPlayingCard.frame = CGRectMake(0.0, kNowPlayingDocY - npClipTopDocY, w, npH);
    BOOL needsNPClip = (scrollY > 0.5 || npClipBottomDocY < kNowPlayingDocY + npH - 0.5);
    _nowPlayingClipView.clipsToBounds = needsNPClip;
    CGFloat npFadeH = (scrollY > 0.5) ? MIN((_landscapeMode ? 10.0 : 14.0), scrollY - 0.5) : 0.0;
    if (npFadeH > 0.05) {
        _nowPlayingClipView.layer.mask = _nowPlayingTopFadeMask;
        [self updateTopFadeMask:_nowPlayingTopFadeMask forBounds:_nowPlayingClipView.bounds fadeHeight:npFadeH];
    } else {
        _nowPlayingClipView.layer.mask = nil;
    }

    // 4. Section 0: History Sticky Header & Feathered Row Clip
    if (histH > 0.0 && scrollY < -0.5) {
        _historyHeaderView.hidden = NO;
        _historyRowsClipView.hidden = NO;

        CGFloat histPin = [self historyHeaderPinOffset];
        CGFloat histHeaderDocY = MIN(MAX(-histH + histPin, scrollY + histPin), kHistoryHeaderPushOffDocY);
        _historyHeaderView.frame = CGRectMake(0.0, histHeaderDocY, w, kHistoryHeaderHeight);

        CGFloat fadeH = [self sectionTopFadeHeight];
        CGFloat histClipTopDocY = histHeaderDocY + kHistoryHeaderClipOffset - fadeH;
        CGFloat histClipBottomDocY = MIN(kNowPlayingDocY - 4.0, topPinnedBoundary);
        CGFloat clipH = MAX(0.0, histClipBottomDocY - histClipTopDocY);
        _historyRowsClipView.frame = CGRectMake(0.0, histClipTopDocY, w, clipH);
        [self updateTopFadeMask:_historyTopFadeMask forBounds:_historyRowsClipView.bounds fadeHeight:fadeH];

        CGFloat histFirstRowDocY = -histH + histPin + kHistoryHeaderHeight;
        _historyRowsContainerView.frame = CGRectMake(0.0, histFirstRowDocY - histClipTopDocY, w, _historyRowViews.count * kHistoryRowPitch);
    } else {
        _historyHeaderView.hidden = YES;
        _historyRowsClipView.hidden = YES;
    }
    [self syncLivePlayerHeaderMode];
    if (!_landscapeMode && self.window != nil) {
        SGRPlayerSyncHeaderForQueue(YES);
    }
}

#pragma mark - Apple Music Scroll Detents, Deceleration & Haptics

- (BOOL)scrollViewShouldScrollToTop:(UIScrollView *)scrollView {
    scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    [scrollView setContentOffset:CGPointZero animated:YES];
    return NO;
}

- (UIImpactFeedbackGenerator *)detentFeedbackGenerator {
    if (!_detentFeedbackGenerator) {
        if (@available(iOS 13.0, *)) {
            _detentFeedbackGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];
        } else {
            _detentFeedbackGenerator = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        }
    }
    return _detentFeedbackGenerator;
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    _initialDraggingOffset = scrollView.contentOffset;
    _shouldPlayHapticFeedback = YES;
    _hasPendingScrollOffset = NO;
    [[self detentFeedbackGenerator] prepare];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    CGFloat histH = [self historyTotalHeight];
    if (histH > 0.0 && (scrollView.isDragging || scrollView.isDecelerating)) {
        CGFloat offsetY = scrollView.contentOffset.y;
        CGFloat startY = _initialDraggingOffset.y;
        CGFloat viewportH = scrollView.bounds.size.height;
        CGFloat historyAnchor = -MIN(viewportH, histH);
        CGFloat snapThreshold = (fabs(historyAnchor) > 0.0) ? MIN(kQueueSnapThreshold, fabs(historyAnchor) * 0.5) : kQueueSnapThreshold;
        CGFloat delta = SGRQueuePosGreaterOrEqual(startY, 0.0) ? -offsetY : (offsetY - historyAnchor);
        if (delta >= snapThreshold) {
            if (_shouldPlayHapticFeedback) {
                [[self detentFeedbackGenerator] impactOccurred];
                _shouldPlayHapticFeedback = NO;
            }
        } else if (!_shouldPlayHapticFeedback) {
            _shouldPlayHapticFeedback = YES;
        }
    }
    [self updateStickyHeadersAndClipping];
}

- (void)finishScrollDecelerationForScrollView:(UIScrollView *)scrollView {
    scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    _shouldPlayHapticFeedback = NO;
    [self applyHistoryInsetPreservingOffset];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    [self finishScrollDecelerationForScrollView:scrollView];
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    [self finishScrollDecelerationForScrollView:scrollView];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) {
        [self finishScrollDecelerationForScrollView:scrollView];
    }
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView withVelocity:(CGPoint)velocity targetContentOffset:(inout CGPoint *)targetContentOffset {
    const CGFloat histH = [self historyTotalHeight];
    if (histH <= 0.0) {
        scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
        return;
    }

    const CGPoint originalTarget = *targetContentOffset;
    const CGFloat boundaryY = 0.0;
    const CGFloat viewportH = scrollView.bounds.size.height;
    const CGFloat historyAnchor = -MIN(viewportH, histH);
    const CGFloat snapThreshold = (fabs(historyAnchor) > 0.0) ? MIN(kQueueSnapThreshold, fabs(historyAnchor) * 0.5) : kQueueSnapThreshold;
    const CGFloat initY = _initialDraggingOffset.y;
    const CGFloat currY = scrollView.contentOffset.y;
    const CGFloat velY = velocity.y;
    const CGFloat proposedY = targetContentOffset->y;

    // 1. Started at or below Up Next boundary (initY >=~ 0), swiping down toward History (velY < -kQueueVelEps)
    if (SGRQueuePosGreaterOrEqual(initY, boundaryY) && velY < -kQueueVelEps) {
        if (SGRQueuePosLessOrEqual(currY, boundaryY)) {
            if (SGRQueuePosGreaterOrEqual(currY, historyAnchor) || fabs(historyAnchor) >= histH - kQueuePosEps) {
                targetContentOffset->y = historyAnchor;
            }
        } else if (!SGRQueuePosEqual(proposedY, boundaryY) && proposedY < boundaryY) {
            targetContentOffset->y = boundaryY;
        }
    }
    // 2. Started clearly inside History (initY <= -kHistoryHeaderHeight), swiping up toward Up Next (velY > kQueueVelEps)
    else if (!SGRQueuePosEqual(initY, boundaryY) && initY <= -kHistoryHeaderHeight && velY > kQueueVelEps) {
        if (SGRQueuePosLessOrEqual(currY, boundaryY) && SGRQueuePosGreaterOrEqual(proposedY + viewportH, boundaryY)) {
            targetContentOffset->y = boundaryY;
        }
    }
    // 3. Slow release inside History transition zone (historyAnchor < currY < boundaryY)
    else if (!SGRQueuePosEqual(currY, boundaryY) && currY < boundaryY &&
             !SGRQueuePosEqual(currY, historyAnchor) && currY > historyAnchor) {
        if (SGRQueuePosGreaterOrEqual(initY, boundaryY)) {
            targetContentOffset->y = SGRQueuePosGreaterOrEqual(boundaryY - proposedY, snapThreshold) ? historyAnchor : boundaryY;
        } else {
            BOOL reversedMidSnap = (!SGRQueuePosEqual(initY, historyAnchor) && initY > historyAnchor &&
                                    (proposedY > initY + 20.0 || currY > initY + 20.0));
            targetContentOffset->y = (reversedMidSnap || SGRQueuePosGreaterOrEqual(currY - historyAnchor, snapThreshold))
                ? boundaryY
                : historyAnchor;
        }
    }

    // Fast deceleration rate only when a boundary snap modified targetContentOffset; otherwise normal
    if (!SGRQueuePosEqual(targetContentOffset->x, originalTarget.x) ||
        !SGRQueuePosEqual(targetContentOffset->y, originalTarget.y)) {
        scrollView.decelerationRate = UIScrollViewDecelerationRateFast;
    } else {
        scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
    }
}

#pragma mark - Configurable Playback Mode Bar & Actions

- (void)stylePill:(UIButton *)pill active:(BOOL)active symbol:(NSString *)symbol text:(NSString *)text isTransitions:(BOOL)isTransitions isSongDNA:(BOOL)isSongDNA {
    CGSize sz = pill.bounds.size;
    if (sz.width < 10.0 || sz.height < 10.0) {
        CGFloat w = MAX(320.0, self.bounds.size.width);
        CGFloat pillW = SGRQueueComputePillWidth(w, [self sideMargin], MAX((NSUInteger)1, [self activePillCount]), NULL);
        sz = CGSizeMake(pillW, 38.0);
    }
    UIImage *bgImg = SGRRenderQueuePillImage(sz, active, symbol, text, isTransitions, isSongDNA);
    [pill setBackgroundImage:bgImg forState:UIControlStateNormal];
    [pill setBackgroundImage:bgImg forState:UIControlStateHighlighted];
    [pill setImage:nil forState:UIControlStateNormal];
}

- (void)updatePlaybackPillsWithState:(SPTPlayerState *)state {
    BOOL podcastMode = SGRIsPodcastState(state, _currentItem, [SGRQueueSession shared].activeContextURI);
    if (podcastMode != _isPodcastMode) {
        _isPodcastMode = podcastMode;
        SGRApplyQueueArtworkCorners(_npArtView.layer, podcastMode, 72.0, SGRRadiusCover, YES);
        _npArtShadow.cornerRadius = _npArtView.layer.cornerRadius;
        [self refreshActivePillSlotsCache];
        [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
        _lastPillRenderSize = CGSizeZero;
        _lastSleepMenuKey = nil;
        [self setNeedsLayout];
        [self updatePillTimerForVisibility];
    }

    BOOL shuffling = [SGRQueueSession shared].isShuffling;
    BOOL repeatTrack = NO;
    BOOL repeatContext = NO;
    BOOL optRepOff = [[SGRQueueSession shared] isOptimisticRepeatOffForState:state];
    if (!optRepOff && state && [state respondsToSelector:@selector(options)]) {
        SPTPlayerOptions *opts = state.options;
        if (opts) {
            repeatTrack = opts.repeatingTrack;
            repeatContext = opts.repeatingContext;
        }
    }

    __weak typeof(self) weakSelf = self;
    NSUInteger pillCount = MIN(_cachedActivePillKinds.count, (NSUInteger)kSGRQueueMaxPills);
    for (NSUInteger slot = 0; slot < pillCount; slot++) {
        UIButton *pill = _pillButtons[slot];
        SGRQueuePillKind kind = [self effectivePillKindForSlot:slot];
        switch (kind) {
            case SGRQueuePillShuffle:
                [self stylePill:pill active:shuffling symbol:@"shuffle" text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = SGL(@"Shuffle");
                pill.accessibilityValue = shuffling ? SGL(@"On") : SGL(@"Off");
                break;
            case SGRQueuePillRepeat:
                [self stylePill:pill active:(repeatTrack || repeatContext) symbol:(repeatTrack ? @"repeat.1" : @"repeat") text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = SGL(@"Repeat");
                pill.accessibilityValue = repeatTrack ? SGL(@"Repeat One") : (repeatContext ? SGL(@"Repeat All") : SGL(@"Off"));
                break;
            case SGRQueuePillAutoplay:
                [self stylePill:pill active:SGFlag(SGRKeyQueueAutoplay, YES) symbol:@"infinity" text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = SGL(@"AutoPlay");
                pill.accessibilityValue = SGFlag(SGRKeyQueueAutoplay, YES) ? SGL(@"On") : SGL(@"Off");
                break;
            case SGRQueuePillTransitions: {
                SGTransitionSettings ts = {0};
                BOOL transActive = SGTransitionSettingsRead(&ts) ? (ts.automix || ts.crossfade) : SGFlag(SGKeyAutoMix, NO);
                [self stylePill:pill active:transActive symbol:nil text:nil isTransitions:YES isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = SGL(@"Transitions");
                pill.accessibilityValue = transActive ? SGL(@"On") : SGL(@"Off");
                break;
            }
            case SGRQueuePillSleepTimer: {
                BOOL timerActive = NO;
                NSString *sleepSummary = SGRPlayerSleepTimerSummary(&timerActive);
                [self stylePill:pill active:timerActive symbol:(timerActive ? @"moon.zzz.fill" : @"moon.zzz") text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = YES;
                NSString *menuKey = [NSString stringWithFormat:@"%lu|%d|%d|%@", (unsigned long)slot, podcastMode ? 1 : 0, timerActive ? 1 : 0, sleepSummary ?: @""];
                if (!pill.menu || ![_lastSleepMenuKey isEqualToString:menuKey]) {
                    _lastSleepMenuKey = [menuKey copy];
                    UIMenu *timerMenu = SGRPlayerSleepTimerMenu(nil, ^{
                        __strong typeof(weakSelf) strongSelf = weakSelf;
                        if (!strongSelf) return;
                        strongSelf->_lastSleepMenuKey = nil;
                        [strongSelf updatePlaybackPillsWithState:SGPlayerState()];
                        [strongSelf updatePillTimerForVisibility];
                    });
                    pill.menu = [UIMenu menuWithTitle:@"" children:timerMenu.children];
                }
                pill.accessibilityLabel = SGL(@"Sleep timer");
                pill.accessibilityValue = sleepSummary.length ? sleepSummary : (timerActive ? SGL(@"On") : SGL(@"Off"));
                if (timerActive) [self updatePillTimerForVisibility];
                break;
            }
            case SGRQueuePillSpeedPitch: {
                if (_isPodcastMode) {
                    SPTPlayerState *st = state ?: SGPlayerState();
                    double speed = (st && [st respondsToSelector:@selector(playbackSpeed)] && st.playbackSpeed > 0.01) ? st.playbackSpeed : 1.0;
                    NSString *speedNum = [NSString stringWithFormat:@"%.2f", speed];
                    while ([speedNum hasSuffix:@"0"]) speedNum = [speedNum substringToIndex:speedNum.length - 1];
                    if ([speedNum hasSuffix:@"."]) speedNum = [speedNum substringToIndex:speedNum.length - 1];
                    NSString *speedText = [speedNum stringByAppendingString:@"x"];
                    BOOL spActive = fabs(speed - 1.0) >= 0.05;
                    [self stylePill:pill active:spActive symbol:nil text:speedText isTransitions:NO isSongDNA:NO];
                    pill.showsMenuAsPrimaryAction = NO;
                    pill.menu = nil;
                    pill.accessibilityLabel = SGL(@"Playback speed");
                    pill.accessibilityValue = speedText;
                    break;
                }
                [self updateAudioEffectsPill:pill];
                break;
            }
            case SGRQueuePillAudioEffects:
                [self updateAudioEffectsPill:pill];
                break;
            case SGRQueuePillSongDNA:
                [self stylePill:pill active:NO symbol:nil text:nil isTransitions:NO isSongDNA:YES];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = SGL(@"SongDNA");
                pill.accessibilityValue = SGL(@"Show breakdown");
                break;
            case SGRQueuePillNone:
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.hidden = YES;
                pill.accessibilityLabel = nil;
                break;
        }
    }
}

- (void)updateAudioEffectsPill:(UIButton *)pill {
    BOOL spActive = (SGPlayerSpeedAllowed() && fabs(SGPlayerSpeed() - 1.0) >= 0.01) ||
                    (SGPlayerPitchAvailable() && SGPlayerPitch() != 0) ||
                    (SGPlayerReverb() > 0);
    [self stylePill:pill active:spActive symbol:@"slider.horizontal.3" text:nil isTransitions:NO isSongDNA:NO];
    pill.showsMenuAsPrimaryAction = NO;
    pill.menu = nil;
    pill.accessibilityLabel = SGL(@"Speed and pitch");
    pill.accessibilityValue = spActive ? SGL(@"Active") : SGL(@"Normal");
}

- (void)openAudioEffectsFromPill:(UIButton *)pill {
    if (!pill.window) return;
    [pill.layer removeAllAnimations];
    [UIView performWithoutAnimation:^{ pill.transform = CGAffineTransformIdentity; }];
    if (SGBelowiOS26()) {
        UIViewController *panel = SGPlayerSpeedPitchPanelController();
        if (SGRDropdownPresentContent(pill, panel, panel.preferredContentSize)) return;
    }
    SGPlayerShowSpeedPitchPanel(pill);
}

- (void)handlePillTap:(UIButton *)pill {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    NSUInteger slot = (NSUInteger)pill.tag;
    SGRQueuePillKind kind = [self effectivePillKindForSlot:slot];
    switch (kind) {
        case SGRQueuePillShuffle:
            [self handleShufflePillTap];
            break;
        case SGRQueuePillRepeat:
            [self handleRepeatPillTap];
            break;
        case SGRQueuePillAutoplay:
            [self handleAutoplayPillTap];
            break;
        case SGRQueuePillTransitions:
            [self handleTransitionsPillTap];
            break;
        case SGRQueuePillSleepTimer:
            break;
        case SGRQueuePillSpeedPitch:
            if (_isPodcastMode) {
                SGRPlayerTriggerPodcastSpeed();
            } else {
                [self openAudioEffectsFromPill:pill];
            }
            break;
        case SGRQueuePillAudioEffects:
            [self openAudioEffectsFromPill:pill];
            break;
        case SGRQueuePillSongDNA:
            SGRPlayerTriggerSongDNA();
            break;
        case SGRQueuePillNone:
            break;
    }
}

- (void)handleShufflePillTap {
    BOOL next = !([SGRQueueSession shared].isShuffling);
    [[SGRQueueSession shared] setOptimisticShuffle:next];
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    @try {
        if ([player respondsToSelector:@selector(setShufflingContext:)]) {
            [player setShufflingContext:next];
        }
    } @catch (__unused NSException *e) {}
    [self updatePlaybackPillsWithState:SGPlayerState()];
}

- (void)handleRepeatPillTap {
    SPTPlayerState *state = SGPlayerState();
    BOOL repCtx = state.options.repeatingContext;
    BOOL repTrk = state.options.repeatingTrack;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    @try {
        if (!repCtx && !repTrk) {
            if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:YES];
        } else if (repCtx && !repTrk) {
            if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:YES];
        } else {
            if ([player respondsToSelector:@selector(setRepeatingTrack:)]) [player setRepeatingTrack:NO];
            if ([player respondsToSelector:@selector(setRepeatingContext:)]) [player setRepeatingContext:NO];
        }
    } @catch (__unused NSException *e) {}
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf updatePlaybackPillsWithState:SGPlayerState()];
    });
}

- (void)animateAutoplayPillVisualTransitionWithState:(SPTPlayerState *)state {
    [UIView performWithoutAnimation:^{
        [self updatePlaybackPillsWithState:state];
    }];
}

- (void)applySessionModelAndStaticRows:(SGRQueueSession *)session width:(CGFloat)w {
    BOOL separateSections = SGRPlayerQueueSeparateSections();
    NSArray<SGRQueueItem *> *uq = separateSections ? session.userQueuedItems : @[];
    NSArray<SGRQueueItem *> *next = separateSections
        ? session.continuePlayingItems
        : [session.userQueuedItems arrayByAddingObjectsFromArray:session.continuePlayingItems];
    _currentItem = session.nowPlayingItem;
    [_historyItems setArray:session.historyItems];
    [_userQueueItems setArray:uq];
    [_futureItems setArray:next];
    [self updateNowPlayingCardWithItem:session.nowPlayingItem subtitle:session.contextSubtitle];
    [self reconcileStaticSectionItems:_historyItems rowsByKey:&_historyRowsByKey rowViews:_historyRowViews container:_historyRowsContainerView isHistory:YES isUserQueue:NO width:w animateKept:NO];
    [self reconcileStaticSectionItems:_userQueueItems rowsByKey:&_userQueueRowsByKey rowViews:_userQueueRowViews container:_userQueueRowsContainerView isHistory:NO isUserQueue:YES width:w animateKept:NO];
}

- (void)completeAutoplayToggleAnimationForGeneration:(NSUInteger)gen {
    if (_autoplayToggleGeneration != gen) return;
    _animatingAutoplayReveal = NO;
    _animatingAutoplayFadeOut = NO;
    _activeAutoplayToggleAnimation = NO;
    [self cleanupDyingContinueRows];
    _continueHeaderView.clipsToBounds = NO;
    _continueHeaderView.transform = CGAffineTransformIdentity;
    _continueHeaderView.alpha = 1.0;
    _queueRowsContainerView.transform = CGAffineTransformIdentity;
    BOOL hasFuture = (_futureItems.count > 0);
    BOOL isNowEmpty = (_userQueueItems.count == 0 && !hasFuture);
    _continueHeaderView.hidden = !hasFuture;
    _queueRowsClipView.hidden = !hasFuture;
    [self updateContinueHeaderContent];
    [self layoutAutoplaySubheaderForWidth:self.bounds.size.width splitIndex:[self currentAutoplaySplitIndex]];
    _emptyQueuePromptLabel.alpha = 1.0;
    _emptyQueuePromptLabel.hidden = !isNowEmpty;
    [self setNeedsLayout];
    [self layoutIfNeeded];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
}

- (void)animateAutoplayStep:(NSTimeInterval)duration
                      delay:(NSTimeInterval)delay
                 generation:(NSUInteger)gen
                 animations:(void (^)(SGRQueueView *s))animations
                 completion:(void (^)(SGRQueueView *s))completion {
    __weak typeof(self) weakSelf = self;
    UIViewAnimationOptions opts = UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;
    [UIView animateWithDuration:duration delay:delay options:opts animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s && s->_autoplayToggleGeneration == gen && animations) animations(s);
    } completion:completion ? ^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        completion(s);
    } : nil];
}

- (void)animateAutoplayRevealFromEmptyWithWidth:(CGFloat)w
                                continueHdrDocY:(CGFloat)contHdrDocY
                                  continueHdrH:(CGFloat)continueHdrH
                                      wasEmpty:(BOOL)wasEmpty
                                      newSplit:(NSUInteger)newSplit
                                    generation:(NSUInteger)gen {
    (void)wasEmpty;
    _emptyQueuePromptLabel.hidden = YES;
    _emptyQueuePromptLabel.alpha = 1.0;

    _queueRowsClipView.hidden = NO;
    _queueRowsClipView.alpha = 1.0;
    _queueRowsContainerView.transform = CGAffineTransformIdentity;

    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections() || (_isEditMode && _userQueueItems.count == 0);
    _continueHeaderView.transform = CGAffineTransformIdentity;
    _continueHeaderView.alpha = 1.0;
    _continueHeaderView.clipsToBounds = YES;
    _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, 0.0);
    _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY - 3.5);

    BOOL showNewSplit = (newSplit != NSNotFound && newSplit > 0 && newSplit < _futureItems.count);
    if (showNewSplit) {
        [self layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        _autoplaySubheaderView.alpha = 0.0;
    }

    [self animateAutoplayStep:0.28 delay:0.0 generation:gen animations:^(SGRQueueView *s) {
        if (showNewSplit) {
            s->_autoplaySubheaderView.alpha = 1.0;
        }
        for (SGRQueueRowView *row in s->_queueRowViews) row.alpha = 1.0;
    } completion:nil];

    [self animateAutoplayStep:0.30 delay:0.0 generation:gen animations:^(SGRQueueView *s) {
        s->_continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, continueHdrH);
        s->_continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY + continueHdrH * 0.5);
    } completion:^(SGRQueueView *s) {
        [s completeAutoplayToggleAnimationForGeneration:gen];
    }];
}

- (void)animateAutoplayFadeOutWithWidth:(CGFloat)w
                       prevContinueHdrH:(CGFloat)prevContinueHdrH
                 prevContinueRowsStartY:(CGFloat)prevContinueRowsStartY
                        prevFutureCount:(NSUInteger)prevFutureCount
                              prevSplit:(NSUInteger)prevSplit
                            contHdrDocY:(CGFloat)contHdrDocY
                         prevHeaderText:(NSString *)prevHeaderText
                     prevHeaderAttrText:(NSAttributedString *)prevHeaderAttrText
                       prevSubtitleText:(NSString *)prevSubtitleText
                     prevSubtitleHidden:(BOOL)prevSubtitleHidden
                             isNowEmpty:(BOOL)isNowEmpty
                           hasUserQueue:(BOOL)hasUserQueue
                             autoplayOn:(BOOL)autoplayOn
                             generation:(NSUInteger)gen {
    _continueHeaderView.transform = CGAffineTransformIdentity;
    _queueRowsContainerView.transform = CGAffineTransformIdentity;
    if (prevHeaderAttrText) {
        _continueTitleLabel.attributedText = prevHeaderAttrText;
    } else {
        _continueTitleLabel.attributedText = nil;
        _continueTitleLabel.text = prevHeaderText;
    }
    _continueSubtitleLabel.text = prevSubtitleText;
    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = prevSubtitleHidden;
    _continueHeaderView.clipsToBounds = NO;
    _queueRowsClipView.hidden = NO;
    _queueRowsClipView.alpha = 1.0;

    CGFloat scrollY = _scrollView.contentOffset.y;
    CGFloat fadeH = [self sectionTopFadeHeight];
    CGFloat prevContContentH = [self continueRowsTotalHeightForCount:prevFutureCount splitIndex:prevSplit];
    CGFloat prevContClipTop = contHdrDocY + prevContinueHdrH - fadeH;
    CGFloat prevContBotDocY = prevContinueRowsStartY + prevContContentH + 120.0;
    CGFloat prevContClipH = MAX(0.0, prevContBotDocY - prevContClipTop);
    _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, prevContinueHdrH);
    _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY + prevContinueHdrH * 0.5);
    _queueRowsClipView.bounds = CGRectMake(0.0, 0.0, w, prevContClipH);
    _queueRowsClipView.center = CGPointMake(w * 0.5, prevContClipTop + prevContClipH * 0.5);
    [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
    _queueRowsContainerView.frame = CGRectMake(0.0, prevContinueRowsStartY - prevContClipTop, w, prevContContentH);

    CGFloat targetScrollY = scrollY;
    BOOL adjustScroll = NO;
    if (isNowEmpty && scrollY > 0.5) {
        targetScrollY = 0.0;
        adjustScroll = YES;
    } else if (hasUserQueue && scrollY > 0.5) {
        CGFloat viewportH = MAX(100.0, _scrollView.bounds.size.height);
        CGFloat uqBottom = [self userQueueRowsStartDocY] + _userQueueRowViews.count * kQueueRowPitch + kAddSongsRowHeight + 24.0;
        CGFloat newContentH = MAX(viewportH + 92.0, uqBottom);
        CGFloat newMaxY = MAX(0.0, newContentH - viewportH + 36.0);
        if (scrollY > newMaxY) {
            targetScrollY = newMaxY;
            adjustScroll = YES;
        }
    }

    if (isNowEmpty) {
        [self prepareEmptyQueuePromptForFadeInWithAutoplay:autoplayOn width:w];
    }

    NSArray<SGRQueueRowView *> *fadingRows = [_dyingContinueRows copy];
    __block NSInteger remainingCompletions = isNowEmpty ? 2 : 1;
    void (^notifyDone)(SGRQueueView *) = ^(SGRQueueView *s) {
        if (--remainingCompletions <= 0) [s completeAutoplayToggleAnimationForGeneration:gen];
    };

    [self animateAutoplayStep:0.12 delay:0.0 generation:gen animations:^(SGRQueueView *s) {
        s->_continueHeaderView.alpha = 0.0;
    } completion:nil];

    [self animateAutoplayStep:0.24 delay:0.0 generation:gen animations:^(SGRQueueView *s) {
        for (SGRQueueRowView *oldRow in fadingRows) oldRow.alpha = 0.0;
        if (!s->_autoplaySubheaderView.hidden) s->_autoplaySubheaderView.alpha = 0.0;
        if (adjustScroll) {
            s->_scrollView.contentOffset = CGPointMake(0.0, targetScrollY);
            [s updateStickyHeadersAndClipping];
        }
    } completion:^(SGRQueueView *s) {
        if (s) {
            for (SGRQueueRowView *oldRow in fadingRows) [oldRow removeFromSuperview];
            [s->_dyingContinueRows removeObjectsInArray:fadingRows];
        }
        notifyDone(s);
    }];

    if (isNowEmpty) {
        [self animateAutoplayStep:0.22 delay:0.06 generation:gen animations:^(SGRQueueView *s) {
            s->_emptyQueuePromptLabel.alpha = 1.0;
        } completion:notifyDone];
    }
}

- (void)animateAutoplayDeltaWithWidth:(CGFloat)w
                             newSplit:(NSUInteger)newSplit
                           generation:(NSUInteger)gen {
    _continueHeaderView.transform = CGAffineTransformIdentity;
    _queueRowsContainerView.transform = CGAffineTransformIdentity;
    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections() || (_isEditMode && _userQueueItems.count == 0);
    _continueHeaderView.alpha = 1.0;
    _queueRowsClipView.hidden = NO;
    _queueRowsClipView.alpha = 1.0;
    _emptyQueuePromptLabel.hidden = YES;
    _emptyQueuePromptLabel.alpha = 1.0;

    CGFloat scrollY = _scrollView.contentOffset.y;
    CGFloat viewportH = MAX(100.0, _scrollView.bounds.size.height);
    CGFloat newBottom = [self continueRowsStartDocY] + [self continueRowsTotalHeightForCount:MAX((NSUInteger)1, _queueRowViews.count) splitIndex:newSplit] + 24.0;
    CGFloat newContentH = MAX(viewportH + 92.0, newBottom);
    CGFloat newMaxY = MAX(0.0, newContentH - viewportH + 36.0);
    BOOL adjustScroll = (scrollY > newMaxY);
    CGFloat targetScrollY = adjustScroll ? newMaxY : scrollY;

    BOOL showNewSplit = (newSplit != NSNotFound && newSplit > 0 && newSplit < _futureItems.count);
    if (showNewSplit && _autoplaySubheaderView.hidden) {
        [self layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        _autoplaySubheaderView.alpha = 0.0;
    }
    NSArray<SGRQueueRowView *> *fadingRows = [_dyingContinueRows copy];

    [self animateAutoplayStep:0.28 delay:0.0 generation:gen animations:^(SGRQueueView *s) {
        [s layoutContinueRowViewsForWidth:w splitIndex:newSplit skipDragging:YES targetAlpha:1.0];
        if (showNewSplit) {
            [s layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        } else if (!s->_autoplaySubheaderView.hidden) {
            s->_autoplaySubheaderView.alpha = 0.0;
        }
        for (SGRQueueRowView *oldRow in fadingRows) oldRow.alpha = 0.0;
        if (adjustScroll) s->_scrollView.contentOffset = CGPointMake(0.0, targetScrollY);
        [s updateStickyHeadersAndClipping];
    } completion:^(SGRQueueView *s) {
        if (!s) return;
        for (SGRQueueRowView *oldRow in fadingRows) [oldRow removeFromSuperview];
        [s->_dyingContinueRows removeObjectsInArray:fadingRows];
        [s completeAutoplayToggleAnimationForGeneration:gen];
    }];
}

- (void)performAutoplayToggleTransitionToEnabled:(BOOL)autoplayOn {
    SGRQueueSession *session = [SGRQueueSession shared];
    CGFloat w = self.bounds.size.width;
    if (SGRReduceMotion() || w < 100.0 || self.window == nil || self.hidden || self.alpha <= 0.5) {
        [self resetAutoplayToggleAnimationState];
        [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
        return;
    }

    BOOL hadUserQueue = (_userQueueItems.count > 0);
    BOOL hadFuture = (_futureItems.count > 0);
    BOOL wasEmpty = (!hadUserQueue && !hadFuture);

    CGFloat prevContinueHdrH = hadUserQueue ? kContinueAfterQueueHeaderHeight : [self continueSectionHeaderHeight];
    CGFloat prevContinueRowsStartY = [self continueRowsStartDocY];
    NSUInteger prevFutureCount = _queueRowViews.count;
    NSUInteger prevSplit = [self currentAutoplaySplitIndex];
    NSString *prevHeaderText = _continueTitleLabel.text ?: @"";
    NSAttributedString *prevHeaderAttrText = (_isEditMode && _continueTitleLabel.attributedText) ? [_continueTitleLabel.attributedText copy] : nil;
    NSString *prevSubtitleText = _continueSubtitleLabel.text ?: @"";
    BOOL prevSubtitleHidden = _continueSubtitleLabel.hidden;

    BOOL separateSections = SGRPlayerQueueSeparateSections();
    NSArray<SGRQueueItem *> *nextUQ = separateSections ? session.userQueuedItems : @[];
    NSArray<SGRQueueItem *> *nextFuture = separateSections
        ? session.continuePlayingItems
        : [session.userQueuedItems arrayByAddingObjectsFromArray:session.continuePlayingItems];
    BOOL hasUserQueue = (nextUQ.count > 0);
    BOOL hasFuture = (nextFuture.count > 0);
    BOOL isNowEmpty = (!hasUserQueue && !hasFuture);

    _lastStateFingerprint = [self fingerprintForSession:session];
    _lastRenderedContextURI = [session.activeContextURI copy];
    _lastRenderedShuffling = session.isShuffling;
    _lastRenderedAutoplayOn = autoplayOn;

    __weak typeof(self) weakSelf = self;
    if (!hadFuture && !hasFuture) {
        [self resetAutoplayToggleAnimationState];
        [self applySessionModelAndStaticRows:session width:w];
        if (_isEditMode && isNowEmpty) {
            [self setEditMode:NO animated:YES];
        }
        [self setNeedsLayout];
        [self layoutIfNeeded];
        if (isNowEmpty) {
            _emptyQueuePromptLabel.hidden = NO;
            _emptyQueuePromptLabel.alpha = 1.0;
            [self placeEmptyQueuePromptForWidth:w];
            [UIView transitionWithView:_emptyQueuePromptLabel
                              duration:0.18
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                            animations:^{
                [weakSelf configureEmptyQueuePromptForAutoplay:autoplayOn];
            } completion:nil];
        }
        return;
    }

    NSUInteger gen = ++_autoplayToggleGeneration;
    BOOL becamePopulatedFromNoContinue = (!hadFuture && hasFuture);
    BOOL becameNoContinueFromPopulated = (hadFuture && !hasFuture);

    _activeAutoplayToggleAnimation = YES;
    _animatingAutoplayReveal = becamePopulatedFromNoContinue;
    _animatingAutoplayFadeOut = becameNoContinueFromPopulated;

    [self applySessionModelAndStaticRows:session width:w];

    if (_isEditMode && !isNowEmpty && _selectedItemKeys.count > 0) {
        NSMutableSet<NSString *> *liveKeys = [NSMutableSet setWithCapacity:nextUQ.count + nextFuture.count];
        for (SGRQueueItem *it in nextUQ) if (it.key.length) [liveKeys addObject:it.key];
        for (SGRQueueItem *it in nextFuture) if (it.key.length) [liveKeys addObject:it.key];
        [_selectedItemKeys intersectSet:liveKeys];
        [self updateEditHeaderTitles];
        [self updateEditToolbarState];
    }

    BOOL anyInserted = NO;
    NSArray<SGRQueueRowView *> *removedRows = [self reconcileContinueRowsForWidth:w
                                                                      animateKept:YES
                                                                     hideInserted:YES
                                                                      hasInserted:&anyInserted];

    NSUInteger newSplit = [self currentAutoplaySplitIndex];
    if (hadFuture && hasFuture && !anyInserted && removedRows.count == 0) {
        _activeAutoplayToggleAnimation = NO;
        _animatingAutoplayReveal = NO;
        _animatingAutoplayFadeOut = NO;
        [self updateContinueHeaderContent];
        [self layoutContinueRowViewsForWidth:w splitIndex:newSplit skipDragging:YES targetAlpha:1.0];
        [self layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        [self setNeedsLayout];
        [self layoutIfNeeded];
        return;
    }

    if (removedRows.count > 0) {
        [_dyingContinueRows addObjectsFromArray:removedRows];
        _dyingContinueRowsCount = prevFutureCount;
        _dyingContinueSplitIndex = prevSplit;
    }

    if (_isEditMode && isNowEmpty) {
        [self setEditMode:NO animated:YES];
    }

    [self setNeedsLayout];
    [self layoutIfNeeded];

    CGFloat scrollY = _scrollView.contentOffset.y;
    CGFloat pinOffset = [self continueHeaderPinOffset];
    BOOL hasPills = ([self activePillCount] > 0);
    CGFloat pillsPinDocY = MAX([self pillsBarTopDocY], scrollY + pinOffset);
    CGFloat subHeaderPinTop = pillsPinDocY + (hasPills ? [self firstSectionHeaderOffset] : 0.0);
    CGFloat contHdrDocY = MAX([self continueHeaderNaturalDocY], subHeaderPinTop);
    CGFloat continueHdrH = hasUserQueue ? kContinueAfterQueueHeaderHeight : [self continueSectionHeaderHeight];

    if (becamePopulatedFromNoContinue) {
        [self animateAutoplayRevealFromEmptyWithWidth:w
                                      continueHdrDocY:contHdrDocY
                                        continueHdrH:continueHdrH
                                            wasEmpty:wasEmpty
                                            newSplit:newSplit
                                          generation:gen];
    } else if (becameNoContinueFromPopulated) {
        [self animateAutoplayFadeOutWithWidth:w
                             prevContinueHdrH:prevContinueHdrH
                       prevContinueRowsStartY:prevContinueRowsStartY
                              prevFutureCount:prevFutureCount
                                    prevSplit:prevSplit
                                  contHdrDocY:contHdrDocY
                               prevHeaderText:prevHeaderText
                           prevHeaderAttrText:prevHeaderAttrText
                             prevSubtitleText:prevSubtitleText
                           prevSubtitleHidden:prevSubtitleHidden
                                   isNowEmpty:isNowEmpty
                                 hasUserQueue:hasUserQueue
                                   autoplayOn:autoplayOn
                                   generation:gen];
    } else {
        [self animateAutoplayDeltaWithWidth:w newSplit:newSplit generation:gen];
    }
}

- (void)handleAutoplayPillTap {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    BOOL next = !SGFlag(SGRKeyQueueAutoplay, YES);
    SGSetEnabled(SGRKeyQueueAutoplay, next);
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [gen impactOccurred];

    _suppressSessionSyncDuringAutoplayTap = YES;
    [[SGRQueueSession shared] refreshForAutoplaySettingChange];
    _suppressSessionSyncDuringAutoplayTap = NO;

    [self animateAutoplayPillVisualTransitionWithState:SGPlayerState()];
    [self performAutoplayToggleTransitionToEnabled:next];
}

- (void)handleTransitionsPillTap {
    SGTransitionSettings ts = {0};
    BOOL readOK = SGTransitionSettingsRead(&ts);
    BOOL cur = readOK ? (ts.automix || ts.crossfade) : SGFlag(SGKeyAutoMix, NO);
    BOOL next = !cur;
    BOOL hadSaved = ([NSUserDefaults.standardUserDefaults arrayForKey:SGKeyAutoMixSaved].count == 3);
    SGSetEnabled(SGKeyAutoMix, next);
    SGAutoMixApply(next);
    if (!next && readOK && !hadSaved) {
        SGTransitionSettings off = {NO, NO, ts.milliseconds};
        SGTransitionSettingsWrite(off);
    }
    [self updatePlaybackPillsWithState:SGPlayerState()];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _npCardTap) {
        return (_usingLivePlayerHeader && !_landscapeMode && _scrollView && !_scrollView.isDragging && !_scrollView.isDecelerating);
    }
    return [super gestureRecognizerShouldBegin:gestureRecognizer];
}

- (void)handleNowPlayingCardTap:(UITapGestureRecognizer *)tap {
    if (!_usingLivePlayerHeader || _landscapeMode) return;
    CGPoint ptInCard = [tap locationInView:_nowPlayingCard];
    if (CGRectContainsPoint(_npArtView.frame, ptInCard)) {
        [self handleNowPlayingArtTap];
        return;
    }
    CGPoint ptInDetails = [tap locationInView:_npDetailsView];
    if (CGRectContainsPoint(CGRectInset(_npTitleLabel.frame, 0.0, -3.0), ptInDetails)) {
        [self handleNowPlayingTitleTap];
    } else if (CGRectContainsPoint(CGRectInset(_npArtistLabel.frame, 0.0, -3.0), ptInDetails)) {
        [self handleNowPlayingArtistTap];
    }
}

- (void)handleNowPlayingArtTap {
    SGRPlayerToggleQueue();
}

static void SGROpenURIAndMinimizePlayer(NSString *uri) {
    if (!uri.length) return;
    SGRPlayerMinimizeIfOpen();
    SGOpenSpotifyURI([NSURL URLWithString:uri]);
}

- (void)handleNowPlayingTitleTap {
    SPTPlayerTrack *track = _currentItem.playerTrack ?: SGPlayerState().track;
    NSString *uri = _currentItem.albumURI ?: @"";
    if (!uri.length && track) uri = SGRTrackAlbumURI(track, nil, [SGRQueueSession shared].activeContextURI);
    if (!uri.length) uri = _currentItem.uri ?: @"";
    SGROpenURIAndMinimizePlayer(uri);
}

- (void)handleNowPlayingArtistTap {
    SPTPlayerTrack *track = _currentItem.playerTrack ?: SGPlayerState().track;
    NSString *uri = _currentItem.artistURI ?: @"";
    if (!uri.length && track) uri = SGRTrackArtistURI(track, nil);
    SGROpenURIAndMinimizePlayer(uri);
}

- (void)handleContinueHeaderContextTap {
    if (_isEditMode) return;
    NSString *uri = [SGRQueueSession shared].activeContextURI ?: @"";
    if (!uri.length) uri = SGURIString(SGPlayerState().contextURI);
    if (!uri.length && _currentItem.albumURI.length) uri = _currentItem.albumURI;
    if (!uri.length) {
        SPTPlayerTrack *track = _currentItem.playerTrack ?: SGPlayerState().track;
        if (track) uri = SGRTrackAlbumURI(track, nil, nil);
    }
    SGROpenURIAndMinimizePlayer(uri);
}

- (void)scheduleNowPlayingSaveStateRefresh {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_lastNPSaveDislikeKey = nil;
        [s updateNowPlayingSaveStateOnly];
    });
}

- (void)handleNowPlayingDislikeTap {
    UIView *banBtn = SGRPlayerInfoDislikeButton();
    if (!banBtn) return;
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
    SGRActivate(banBtn);
    [self scheduleNowPlayingSaveStateRefresh];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.12 animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (s) s->_npDislikeButton.transform = CGAffineTransformMakeScale(1.15, 1.15);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.15 animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s) s->_npDislikeButton.transform = CGAffineTransformIdentity;
        }];
    }];
}

- (void)handleNowPlayingStarTap {
    NSString *trackURI = _currentItem.uri ?: @"";
    if (!trackURI.length) return;
    UIView *addBtn = SGRPlayerInfoAddButton();
    NSString *liveURI = SGURIString(SGPlayerState().track.URI);
    if (addBtn && (!liveURI.length || [liveURI isEqualToString:trackURI])) {
        BOOL wasSaved = [self isNowPlayingTrackSavedForURI:trackURI];
        SGRActivate(addBtn);
        // Optimistically update image immediately when adding; follow Spotify's live state right after.
        if (!wasSaved) {
            [_npStarButton setImage:SGRNowPlayingSaveImage(YES) forState:UIControlStateNormal];
        }
        _lastNPSaveDislikeKey = nil;
        [self scheduleNowPlayingSaveStateRefresh];
    } else {
        BOOL wasSaved = [self isNowPlayingTrackSavedForURI:trackURI];
        [[SGRQueueSession shared] setTrackURI:trackURI saved:!wasSaved];
        [self updateNowPlayingSaveStateOnly];
    }

    __weak typeof(self) weakStarSelf = self;
    [UIView animateWithDuration:0.12 animations:^{
        __strong typeof(weakStarSelf) s = weakStarSelf;
        if (s) s->_npStarButton.transform = CGAffineTransformMakeScale(1.18, 1.18);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.15 animations:^{
            __strong typeof(weakStarSelf) s = weakStarSelf;
            if (s) s->_npStarButton.transform = CGAffineTransformIdentity;
        }];
    }];
}

- (void)handleAddSongsToQueueTap {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
    if (SGRNavbarSelectSearchTab()) {
        SGRPlayerMinimizeIfOpen();
        return;
    }
    __block id token = nil;
    __block BOOL opened = NO;
    void (^openSearch)(void) = ^{
        if (opened) return;
        opened = YES;
        if (token) {
            [NSNotificationCenter.defaultCenter removeObserver:token];
            token = nil;
        }
        SGOpenSpotifyURI([NSURL URLWithString:@"spotify:search"]);
    };
    token = [NSNotificationCenter.defaultCenter addObserverForName:SGPlayerTransitionEndedNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!SGPlayerIsOpen()) openSearch();
        });
    }];
    SGRPlayerMinimizeIfOpen();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        openSearch();
    });
}

- (void)handleClearHistoryTap {
    if (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks || _historyItems.count == 0) return;
    [self presentClearPromptForHistory:YES];
}

- (void)handleClearUserQueueTap {
    if (_userQueueItems.count == 0) return;
    [self presentClearPromptForHistory:NO];
}

- (UIViewController *)topmostPresentingViewController {
    UIWindow *win = self.window;
    if (!win) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden) continue;
                if (!win || w.isKeyWindow) win = w;
            }
        }
    }
    UIViewController *top = win.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

- (void)dismissActiveClearAlertAnimated:(BOOL)animated {
    UIAlertController *alert = _activeClearAlert;
    if (alert && alert.presentingViewController && !alert.isBeingDismissed) {
        [alert dismissViewControllerAnimated:animated completion:nil];
    }
    _activeClearAlert = nil;
}

- (void)presentClearPromptForHistory:(BOOL)isHistory {
    if (_activeClearAlert && _activeClearAlert.presentingViewController && !_activeClearAlert.isBeingDismissed) {
        return;
    }
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    UIViewController *presenter = [self topmostPresentingViewController];
    if (!presenter) return;

    // Clear-queue alert:
    // title = nil, message = "Are you sure you want to clear your queue/history?", style = UIAlertControllerStyleAlert,
    // destructive action ("Clear Queue" / "Clear") added before cancel action ("Cancel").
    NSString *message = isHistory
        ? SGL(@"Are you sure you want to clear your history?")
        : SGL(@"Are you sure you want to clear your queue?");
    NSString *confirmTitle = isHistory ? SGL(@"Clear") : SGL(@"Clear Queue");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *clearAction = [UIAlertAction actionWithTitle:confirmTitle
                                                          style:UIAlertActionStyleDestructive
                                                        handler:^(__unused UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_activeClearAlert = nil;
        [strongSelf performClearForHistory:isHistory];
    }];
    UIAlertAction *cancelAction = [UIAlertAction actionWithTitle:SGL(@"Cancel")
                                                           style:UIAlertActionStyleCancel
                                                         handler:^(__unused UIAlertAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            strongSelf->_activeClearAlert = nil;
        }
    }];
    [alert addAction:clearAction];
    [alert addAction:cancelAction];
    SGPresentDark(alert);
    _activeClearAlert = alert;
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)performClearForHistory:(BOOL)clearingHistory {
    _activeDeleteAnimations++;
    __weak typeof(self) weakSelf = self;

    if (clearingHistory) {
        [UIView animateKeyframesWithDuration:0.28 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.45 animations:^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                s->_historyHeaderView.alpha = 0.0;
                s->_historyRowsClipView.alpha = 0.0;
            }];
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:1.0 animations:^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                s->_scrollView.contentOffset = CGPointZero;
                [s updateStickyHeadersAndClipping];
            }];
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_activeDeleteAnimations = MAX(0, s->_activeDeleteAnimations - 1);
            s->_historyHeaderView.alpha = 1.0;
            s->_historyRowsClipView.alpha = 1.0;
            [[SGRQueueSession shared] clearHistory];
            [s syncFromSessionAnimatedReorder:NO forceRebuild:YES];
        }];
    } else {
        CGFloat w = self.bounds.size.width;
        BOOL clearingContinueOnly = (_userQueueItems.count == 0 && _futureItems.count > 0);
        BOOL hasContinue = (_futureItems.count > 0);
        BOOL showEmptyPrompt = (clearingContinueOnly || !hasContinue);
        if (showEmptyPrompt) {
            [self prepareEmptyQueuePromptForFadeInWithAutoplay:SGFlag(SGRKeyQueueAutoplay, YES) width:w];
        }
        CGFloat fadeH = [self sectionTopFadeHeight];
        CGFloat contHdrH = [self continueSectionHeaderHeight];
        CGFloat targetHdrTop = [self firstSectionHeaderNaturalDocY];
        CGFloat targetRowsTop = targetHdrTop + contHdrH - fadeH;
        if (!clearingContinueOnly && hasContinue) {
            [self expandContinueClipForTargetTop:targetRowsTop fadeHeight:fadeH];
        }
        [UIView animateKeyframesWithDuration:0.26 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.42 animations:^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                if (clearingContinueOnly) {
                    s->_continueHeaderView.alpha = 0.0;
                    s->_queueRowsClipView.alpha = 0.0;
                } else {
                    s->_userQueueHeaderView.alpha = 0.0;
                    s->_userQueueRowsClipView.alpha = 0.0;
                }
            }];
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:1.0 animations:^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s) return;
                if (showEmptyPrompt) {
                    s->_emptyQueuePromptLabel.alpha = 1.0;
                } else if (hasContinue) {
                    s->_continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, contHdrH);
                    s->_continueHeaderView.center = CGPointMake(w * 0.5, targetHdrTop + contHdrH * 0.5);
                    CGFloat contClipH = s->_queueRowsClipView.bounds.size.height;
                    s->_queueRowsClipView.center = CGPointMake(w * 0.5, targetRowsTop + contClipH * 0.5);
                }
            }];
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!clearingContinueOnly && s->_userQueueItems.count > 0) {
                [[SGRQueueSession shared] clearUserQueue];
            } else if (clearingContinueOnly || s->_futureItems.count > 0) {
                if (!SGRPlayerQueueSeparateSections()) [[SGRQueueSession shared] clearAllUpcoming];
                else [[SGRQueueSession shared] clearContinuePlaying];
            }
            if (s->_isEditMode) [s setEditMode:NO animated:NO];
            BOOL wasLastDelete = (s->_activeDeleteAnimations <= 1);
            [s finishDeleteAnimationResettingAlphasWithSubtitle:NO forceRebuild:YES hideEditToolbar:NO];
            if (!wasLastDelete) {
                [s syncFromSessionAnimatedReorder:NO forceRebuild:YES];
            }
        }];
    }
}

#pragma mark - SGRQueueRowViewDelegate (Tap, Swipe-to-Delete Collapse, Drag-to-Reorder)

- (void)queueRowWillBeginSwipe:(SGRQueueRowView *)row {
    [self closeParkedSwipeRowsExcept:row animated:YES];
}

- (void)playQueueItemViaQueueAndSkip:(SGRQueueItem *)item {
    if (!item.uri.length) return;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    Class trackCls = NSClassFromString(@"SPTPlayerTrack");
    if (player &&
        [wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] &&
        [trackCls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) {
        SPTPlayerTrack *fresh = SGRMakeQueueTrackForInjection(item);
        if (fresh) {
            SGRQueueWrapper *wrapper = [[wrapperCls alloc] initWithPlayer:player];
            // When user queue or injected autoplay has items in core, queueTrackPlayNext: inserts at the front so skipToNextTrack plays `fresh` immediately
            if ((_userQueueItems.count > 0 || [[SGRQueueSession shared] hasInjectedAutoplayInCore]) && [wrapperCls instancesRespondToSelector:@selector(queueTrackPlayNext:)]) {
                [wrapper queueTrackPlayNext:fresh];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    (void)wrapper;
                    SGRPlayerSkipToNextTrack(player);
                });
                return;
            }
            if ([wrapperCls instancesRespondToSelector:@selector(queueMultipleTracks:loggingParams:)]) {
                SGRQueueSPTask *task = [wrapper queueMultipleTracks:@[fresh] loggingParams:nil];
                if ([task respondsToSelector:@selector(addCallback:on:)]) {
                    // Retain wrapper across async callback so ARC does not release it early
                    [task addCallback:^(__unused id val) {
                        (void)wrapper;
                        SGRPlayerSkipToNextTrack(player);
                    } on:dispatch_get_main_queue()];
                    if ([task respondsToSelector:@selector(addErrorCallback:on:)]) {
                        [task addErrorCallback:^(__unused NSError *err) {
                            (void)wrapper;
                            SGOpenSpotifyURI([NSURL URLWithString:item.uri]);
                        } on:dispatch_get_main_queue()];
                    }
                    return;
                }
            }
        }
    }
    SGOpenSpotifyURI([NSURL URLWithString:item.uri]);
}

- (void)attachQueueAndSkipFallbackToTask:(id)task forItem:(SGRQueueItem *)item {
    if ([task respondsToSelector:@selector(addErrorCallback:on:)]) {
        __weak typeof(self) weakSelf = self;
        [(SGRQueueSPTask *)task addErrorCallback:^(__unused NSError *err) {
            [weakSelf playQueueItemViaQueueAndSkip:item];
        } on:dispatch_get_main_queue()];
    }
}

- (BOOL)queueRowCanTap:(SGRQueueRowView *)row {
    SGRQueueItem *item = row.item;
    if (!item.uri.length || [item.uri hasPrefix:@"spotify:ad:"]) return NO;
    if (row.isHistory && [item.uri hasPrefix:@"spotify:local:"]) {
        return ([[SGRQueueSession shared] liveReverseTrackForItem:item state:SGPlayerState()] != nil);
    }
    return YES;
}

- (void)schedulePodcastOpenFallbackForItem:(SGRQueueItem *)item fromURI:(NSString *)prevURI token:(NSUInteger)token {
    if (!item.uri.length || [item.uri isEqualToString:prevURI]) return;
    if (!_isPodcastMode && !SGRIsEpisodeURI(item.uri)) return;
    if ([item.uri hasPrefix:@"spotify:local:"]) return;
    NSString *targetURI = [item.uri copy];
    NSString *originURI = [prevURI copy];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_tapPlayToken != token) return;
        NSString *nowURI = SGURIString(SGPlayerState().track.URI);
        if (nowURI.length && [nowURI isEqualToString:originURI] && ![nowURI isEqualToString:targetURI]) {
            SGOpenSpotifyURI([NSURL URLWithString:targetURI]);
        }
    });
}

- (void)queueRowDidTap:(SGRQueueRowView *)row {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    if (![self queueRowCanTap:row]) return;
    SGRQueueItem *item = row.item;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    SPTPlayerState *state = SGPlayerState();
    NSString *prevURI = SGURIString(state.track.URI) ?: @"";
    NSUInteger token = ++_tapPlayToken;
    BOOL crossMedia = (_isPodcastMode != SGRIsEpisodeURI(item.uri));

    if (crossMedia && row.isHistory && ![item.uri hasPrefix:@"spotify:local:"]) {
        SGOpenSpotifyURI([NSURL URLWithString:item.uri]);
        return;
    }

    if (!row.isHistory) {
        NSArray *future = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future : @[];
        SPTPlayerTrack *liveFutureTrack = nil;
        NSString *itemUID = item.uid;
        if (itemUID.length) {
            for (id cand in future) {
                if (![cand respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *ft = (SPTPlayerTrack *)cand;
                if (SGRIsDelimiterTrack(ft)) continue;
                if ([SGRTrackUID(ft) isEqualToString:itemUID]) {
                    liveFutureTrack = ft;
                    break;
                }
            }
        }
        if (!liveFutureTrack) {
            for (id cand in future) {
                if (![cand respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *ft = (SPTPlayerTrack *)cand;
                if (SGRIsDelimiterTrack(ft)) continue;
                if ([SGURIString(ft.URI) isEqualToString:item.uri] &&
                    SGRIsUserQueuedTrack(ft) == row.isUserQueue) {
                    liveFutureTrack = ft;
                    break;
                }
            }
        }
        if (!liveFutureTrack) {
            for (id cand in future) {
                if (![cand respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *ft = (SPTPlayerTrack *)cand;
                if (SGRIsDelimiterTrack(ft)) continue;
                if ([SGURIString(ft.URI) isEqualToString:item.uri]) {
                    liveFutureTrack = ft;
                    break;
                }
            }
        }

        @try {
            if (liveFutureTrack && [player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
                id res = [player skipToNextTrackWithOptions:nil track:liveFutureTrack];
                [self attachQueueAndSkipFallbackToTask:res forItem:item];
                [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
                return;
            }
            BOOL isVeryNextTrack = (row.rowIndex == 0 && (row.isUserQueue || _userQueueItems.count == 0));
            if (isVeryNextTrack && liveFutureTrack && [player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) {
                [player skipToNextTrackWithOptions:nil];
                [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
                return;
            }
            SPTPlayerTrack *constructed = item.uid.length ? [item resolvedPlayerTrack] : nil;
            if (constructed && [player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
                id res = [player skipToNextTrackWithOptions:nil track:constructed];
                if ([res respondsToSelector:@selector(addErrorCallback:on:)]) {
                    [self attachQueueAndSkipFallbackToTask:res forItem:item];
                    [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
                    return;
                }
            }
        } @catch (__unused NSException *e) {}

        if (crossMedia && ![item.uri hasPrefix:@"spotify:local:"]) {
            SGOpenSpotifyURI([NSURL URLWithString:item.uri]);
            return;
        }
        [self playQueueItemViaQueueAndSkip:item];
        [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
    } else {
        SPTPlayerTrack *liveReverseTrack = [[SGRQueueSession shared] liveReverseTrackForItem:item state:state];

        @try {
            if (liveReverseTrack && [player respondsToSelector:@selector(skipToPreviousTrackWithOptions:track:)]) {
                id res = [player skipToPreviousTrackWithOptions:nil track:liveReverseTrack];
                [self attachQueueAndSkipFallbackToTask:res forItem:item];
                [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
                return;
            }
        } @catch (__unused NSException *e) {}

        [self playQueueItemViaQueueAndSkip:item];
        [self schedulePodcastOpenFallbackForItem:item fromURI:prevURI token:token];
    }
}

- (void)queueRowDidCommitPlayNext:(SGRQueueRowView *)row {
    SGRQueueItem *item = row.item;
    if (!item || !item.uri.length || [item.uri hasPrefix:@"spotify:ad:"]) return;
    SPTPlayerTrack *resolvedTrack = [item resolvedPlayerTrack];
    [self enqueueMenuItem:item resolvedTrack:resolvedTrack playNext:NO];
}

- (void)queueRowDidCommitDelete:(SGRQueueRowView *)row {
    BOOL isUQ = row.isUserQueue;
    NSMutableArray<SGRQueueRowView *> *rowViews = isUQ ? _userQueueRowViews : _queueRowViews;
    NSMutableArray<SGRQueueItem *> *itemsList = isUQ ? _userQueueItems : _futureItems;
    NSMutableDictionary<NSString *, SGRQueueRowView *> *rowsByKey = isUQ ? _userQueueRowsByKey : _queueRowsByKey;

    NSUInteger idx = [rowViews indexOfObject:row];
    if (idx == NSNotFound || idx >= itemsList.count) return;

    SGRQueueItem *removedItem = itemsList[idx];
    _activeDeleteAnimations++;
    if (removedItem.key.length) [rowsByKey removeObjectForKey:removedItem.key];
    [itemsList removeObjectAtIndex:idx];
    [rowViews removeObjectAtIndex:idx];

    if (isUQ || removedItem.isUserQueued) {
        [[SGRQueueSession shared] deleteUserQueuedItemWithKey:removedItem.key];
    } else {
        [[SGRQueueSession shared] deleteContinuePlayingItemWithKey:removedItem.key];
    }

    for (NSUInteger i = 0; i < rowViews.count; i++) {
        rowViews[i].rowIndex = (NSInteger)i;
    }

    CGFloat w = self.bounds.size.width;
    CGRect startFrame = row.frame;
    [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        row.frame = CGRectMake(startFrame.origin.x, startFrame.origin.y, w, 0.5);
        row.alpha = 0.25;
    } completion:^(__unused BOOL finished) {
        [row removeFromSuperview];
    }];

    BOOL uqBecameEmpty = (isUQ && _userQueueItems.count == 0);
    BOOL cpBecameEmpty = (!isUQ && _futureItems.count == 0);
    BOOL queueEmpty = (_userQueueItems.count == 0 && _futureItems.count == 0);
    if (queueEmpty) {
        [self prepareEmptyQueuePromptForFadeInWithAutoplay:SGFlag(SGRKeyQueueAutoplay, YES) width:w];
    }

    NSUInteger delSplit = isUQ ? NSNotFound : [self currentAutoplaySplitIndex];
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        for (NSUInteger i = 0; i < rowViews.count; i++) {
            SGRQueueRowView *r = rowViews[i];
            CGFloat y = isUQ ? (i * kQueueRowPitch) : [s continueRowOriginYAtIndex:i splitIndex:delSplit];
            r.frame = CGRectMake(0.0, y, w, kQueueRowPitch);
        }
        if (isUQ) {
            s->_addSongsRowControl.frame = CGRectMake(0.0, s->_userQueueRowViews.count * kQueueRowPitch, w, kAddSongsRowHeight);
        } else {
            if (delSplit != NSNotFound && delSplit < s->_futureItems.count) {
                [s layoutAutoplaySubheaderForWidth:w splitIndex:delSplit];
            } else if (!s->_autoplaySubheaderView.hidden) {
                s->_autoplaySubheaderView.alpha = 0.0;
            }
        }
        if (uqBecameEmpty) {
            s->_userQueueHeaderView.alpha = 0.0;
            s->_userQueueRowsClipView.alpha = 0.0;
        }
        if (cpBecameEmpty) {
            s->_continueHeaderView.alpha = 0.0;
            s->_queueRowsClipView.alpha = 0.0;
        }
        if (queueEmpty) {
            s->_emptyQueuePromptLabel.alpha = 1.0;
        }
        [s updateStickyHeadersAndClipping];
    } completion:^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        [s finishDeleteAnimationResettingAlphasWithSubtitle:NO forceRebuild:NO hideEditToolbar:NO];
    }];
}

- (void)startDragAutoScroll {
    if (_dragAutoScrollLink) return;
    _dragLastTickTime = 0.0;
    SGRQueueDisplayLinkProxy *proxy = [[SGRQueueDisplayLinkProxy alloc] initWithQueueView:self];
    _dragAutoScrollLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(tick:)];
    [_dragAutoScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopDragAutoScroll {
    if (_dragAutoScrollLink) {
        [_dragAutoScrollLink invalidate];
        _dragAutoScrollLink = nil;
    }
    _dragLastTickTime = 0.0;
}

- (void)updateDragPositionAtLocationInContainer:(CGPoint)locInContainer {
    if (!_draggingRow || !_dragSnapshotView || !_dragContainerView || !_dragRowViews || !_dragItemsList) return;
    BOOL isUQ = _dragIsUQ;
    NSMutableArray<SGRQueueRowView *> *rowViews = _dragRowViews;
    NSMutableArray<SGRQueueItem *> *itemsList = _dragItemsList;
    CGFloat w = self.bounds.size.width;

    NSUInteger splitIdx = (!isUQ && SGRPlayerQueueSeparateSections()) ? [self currentAutoplaySplitIndex] : NSNotFound;
    NSUInteger unifiedUQCount = (!isUQ && !SGRPlayerQueueSeparateSections()) ? [self unifiedUserQueuePrefixCount] : 0;
    NSUInteger rangeStart = 0;
    NSUInteger rangeEnd = (rowViews.count > 0) ? (rowViews.count - 1) : 0;
    if (!isUQ && !SGRPlayerQueueSeparateSections() && (NSUInteger)_dragCurrentIndex < itemsList.count) {
        [self unifiedSegmentRangeForIndex:(NSUInteger)_dragCurrentIndex uqCount:unifiedUQCount outStart:&rangeStart outEnd:&rangeEnd];
    } else if (!isUQ && splitIdx != NSNotFound && splitIdx > 0 && splitIdx < itemsList.count) {
        if ((NSUInteger)_dragCurrentIndex < splitIdx) {
            rangeEnd = splitIdx - 1;
        } else {
            rangeStart = splitIdx;
        }
    }

    CGFloat minCenterY = (isUQ ? rangeStart * kQueueRowPitch : [self continueRowOriginYAtIndex:rangeStart splitIndex:splitIdx]) + kQueueRowPitch * 0.5;
    CGFloat maxCenterY = (isUQ ? rangeEnd * kQueueRowPitch : [self continueRowOriginYAtIndex:rangeEnd splitIndex:splitIdx]) + kQueueRowPitch * 0.5;
    CGFloat rawCenterY = locInContainer.y - _dragGrabOffsetY;
    CGFloat targetCenterY = rawCenterY;
    if (rawCenterY < minCenterY) {
        targetCenterY = minCenterY - SGRBoundedRubberBand(minCenterY - rawCenterY, kQueueDragBoundaryRubberMax);
    } else if (rawCenterY > maxCenterY) {
        targetCenterY = maxCenterY + SGRBoundedRubberBand(rawCenterY - maxCenterY, kQueueDragBoundaryRubberMax);
    }
    _dragSnapshotView.center = CGPointMake(w * 0.5, targetCenterY);

    // Hysteresis around the current row prevents rapid back-and-forth swap buzzing at row midpoints.
    NSInteger hoverIndex = _dragCurrentIndex;
    while (hoverIndex < (NSInteger)rangeEnd) {
        CGFloat curY = (isUQ ? (NSUInteger)hoverIndex * kQueueRowPitch : [self continueRowOriginYAtIndex:(NSUInteger)hoverIndex splitIndex:splitIdx]) + kQueueRowPitch * 0.5;
        if (targetCenterY > curY + kQueueRowPitch * 0.5 + kQueueDragSwapHysteresis) {
            hoverIndex++;
        } else {
            break;
        }
    }
    while (hoverIndex > (NSInteger)rangeStart) {
        CGFloat curY = (isUQ ? (NSUInteger)hoverIndex * kQueueRowPitch : [self continueRowOriginYAtIndex:(NSUInteger)hoverIndex splitIndex:splitIdx]) + kQueueRowPitch * 0.5;
        if (targetCenterY < curY - kQueueRowPitch * 0.5 - kQueueDragSwapHysteresis) {
            hoverIndex--;
        } else {
            break;
        }
    }

    if (hoverIndex != _dragCurrentIndex && (NSUInteger)_dragCurrentIndex < itemsList.count && (NSUInteger)hoverIndex < itemsList.count) {
        if (isUQ) {
            [[SGRQueueSession shared] moveUserQueuedItemFromIndex:(NSUInteger)_dragCurrentIndex toIndex:(NSUInteger)hoverIndex];
        } else if (!SGRPlayerQueueSeparateSections() && itemsList[(NSUInteger)_dragCurrentIndex].isUserQueued) {
            [[SGRQueueSession shared] moveUserQueuedItemFromIndex:(NSUInteger)_dragCurrentIndex toIndex:(NSUInteger)hoverIndex];
        } else {
            [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:(NSUInteger)(_dragCurrentIndex - (NSInteger)unifiedUQCount) toIndex:(NSUInteger)(hoverIndex - (NSInteger)unifiedUQCount)];
        }
        SGRQueueItem *movedItem = itemsList[(NSUInteger)_dragCurrentIndex];
        [itemsList removeObjectAtIndex:(NSUInteger)_dragCurrentIndex];
        [itemsList insertObject:movedItem atIndex:(NSUInteger)hoverIndex];

        [rowViews removeObjectAtIndex:(NSUInteger)_dragCurrentIndex];
        [rowViews insertObject:_draggingRow atIndex:(NSUInteger)hoverIndex];

        _dragCurrentIndex = hoverIndex;
        [_dragSelectionGen selectionChanged];
        [_dragSelectionGen prepare];

        __weak typeof(self) dragWeakSelf = self;
        void (^layoutRows)(void) = ^{
            __strong typeof(dragWeakSelf) ds = dragWeakSelf;
            if (!ds) return;
            for (NSUInteger i = 0; i < rowViews.count; i++) {
                SGRQueueRowView *r = rowViews[i];
                r.rowIndex = (NSInteger)i;
                CGFloat y = isUQ ? (i * kQueueRowPitch) : [ds continueRowOriginYAtIndex:i splitIndex:splitIdx];
                r.frame = CGRectMake(0.0, y, w, kQueueRowPitch);
            }
        };
        if (SGRReduceMotion()) {
            layoutRows();
        } else {
            [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.3 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:layoutRows completion:nil];
        }
    }
}

- (void)tickDragAutoScroll:(CADisplayLink *)link {
    if (!_draggingRow || !_dragSnapshotView || !_dragContainerView || !_scrollView || !self.window) {
        [self stopDragAutoScroll];
        return;
    }
    CFTimeInterval now = link.timestamp;
    CGFloat dt = (_dragLastTickTime > 0.0) ? (CGFloat)MIN(0.05, MAX(0.0, now - _dragLastTickTime)) : (1.0 / 60.0);
    _dragLastTickTime = now;

    CGPoint locInScroll = [self.window convertPoint:_dragLastLocationInWindow toView:_scrollView];
    CGFloat offsetY = _scrollView.contentOffset.y;
    CGFloat visibleTop = offsetY + 44.0;
    CGFloat visibleBottom = offsetY + _scrollView.bounds.size.height - _scrollView.adjustedContentInset.bottom;
    CGFloat speed = 0.0;
    if (locInScroll.y < visibleTop + kQueueDragAutoScrollZone) {
        CGFloat t = MIN(1.0, MAX(0.0, (visibleTop + kQueueDragAutoScrollZone - locInScroll.y) / kQueueDragAutoScrollZone));
        speed = -(t * t) * kQueueDragAutoScrollMaxSpeed;
    } else if (locInScroll.y > visibleBottom - kQueueDragAutoScrollZone) {
        CGFloat t = MIN(1.0, MAX(0.0, (locInScroll.y - (visibleBottom - kQueueDragAutoScrollZone)) / kQueueDragAutoScrollZone));
        speed = (t * t) * kQueueDragAutoScrollMaxSpeed;
    }
    if (fabs(speed) < 1.0) return;

    CGFloat minOffsetY = 0.0;
    CGFloat maxOffsetY = MAX(minOffsetY, _scrollView.contentSize.height + _scrollView.adjustedContentInset.bottom - _scrollView.bounds.size.height);
    CGFloat nextY = MIN(maxOffsetY, MAX(minOffsetY, offsetY + speed * dt));
    if (fabs(nextY - offsetY) < 0.1) return;

    _scrollView.contentOffset = CGPointMake(_scrollView.contentOffset.x, nextY);
    [self updateStickyHeadersAndClipping];
    CGPoint locInContainer = [self.window convertPoint:_dragLastLocationInWindow toView:_dragContainerView];
    [self updateDragPositionAtLocationInContainer:locInContainer];
}

- (void)queueRowHandlePan:(UIGestureRecognizer *)pan forRow:(SGRQueueRowView *)row {
    if (row.isHistory) return;
    BOOL isUQ = row.isUserQueue;
    UIView *containerView = isUQ ? _userQueueRowsContainerView : _queueRowsContainerView;
    NSMutableArray<SGRQueueRowView *> *rowViews = isUQ ? _userQueueRowViews : _queueRowViews;
    NSMutableArray<SGRQueueItem *> *itemsList = isUQ ? _userQueueItems : _futureItems;

    CGPoint locInContainer = [pan locationInView:containerView];
    CGFloat w = self.bounds.size.width;

    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            if (_draggingRow || _isSettlingDrag || (_dragActiveGesture && _dragActiveGesture != pan)) return;
            [self closeParkedSwipeRowsExcept:nil animated:NO];
            NSUInteger foundIdx = [rowViews indexOfObject:row];
            if (foundIdx == NSNotFound) return;

            _dragActiveGesture = pan;
            _draggingRow = row;
            _dragIsUQ = isUQ;
            _dragContainerView = containerView;
            _dragRowViews = rowViews;
            _dragItemsList = itemsList;
            _scrollView.panGestureRecognizer.enabled = NO;
            _dragCurrentIndex = (NSInteger)foundIdx;
            _dragGrabOffsetY = locInContainer.y - row.center.y;
            if (self.window) {
                _dragLastLocationInWindow = [pan locationInView:self.window];
            }

            _dragImpactGen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_dragImpactGen prepare];
            _dragSelectionGen = [[UISelectionFeedbackGenerator alloc] init];
            [_dragSelectionGen prepare];

            UIView *dragHost = [[UIView alloc] initWithFrame:row.frame];
            dragHost.backgroundColor = UIColor.clearColor;
            dragHost.clipsToBounds = NO;
            dragHost.userInteractionEnabled = NO;

            CGRect blurRect = CGRectMake(0.0, -4.0, w, kQueueRowPitch);
            UIView *blurView = nil;
            if (SGRReduceTransparency()) {
                blurView = [[UIView alloc] initWithFrame:blurRect];
                blurView.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.94];
            } else {
                Class backdropCls = NSClassFromString(@"CABackdropLayer");
                id gaussian = SGFilterOfType(@"gaussianBlur");
                if (backdropCls && gaussian) {
                    @try {
                        CALayer *backdrop = [[backdropCls alloc] init];
                        backdrop.frame = (CGRect){CGPointZero, blurRect.size};
                        [gaussian setValue:@(18.0) forKey:@"inputRadius"];
                        [gaussian setValue:@YES forKey:@"inputNormalizeEdges"];
                        backdrop.filters = @[gaussian];
                        SEL setScale = NSSelectorFromString(@"setScale:");
                        if ([backdrop respondsToSelector:setScale]) ((void (*)(id, SEL, double))objc_msgSend)(backdrop, setScale, 0.5);
                        UIView *hostBlur = [[UIView alloc] initWithFrame:blurRect];
                        hostBlur.backgroundColor = UIColor.clearColor;
                        [hostBlur.layer addSublayer:backdrop];
                        UIView *liftTint = [[UIView alloc] initWithFrame:hostBlur.bounds];
                        liftTint.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.048];
                        liftTint.userInteractionEnabled = NO;
                        [hostBlur addSubview:liftTint];
                        blurView = hostBlur;
                    } @catch (__unused NSException *e) {
                        blurView = nil;
                    }
                }
                if (!blurView) {
                    UIVisualEffectView *vev = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
                    vev.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
                    vev.frame = blurRect;
                    vev.contentView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.048];
                    blurView = vev;
                }
            }
            blurView.clipsToBounds = YES;
            blurView.alpha = 0.0;
            blurView.userInteractionEnabled = NO;
            [dragHost addSubview:blurView];
            dragHost.layer.shadowColor = UIColor.blackColor.CGColor;
            dragHost.layer.shadowOpacity = 0.0;
            dragHost.layer.shadowRadius = 7.0;
            dragHost.layer.shadowOffset = CGSizeMake(0.0, 1.5);
            dragHost.layer.shadowPath = [UIBezierPath bezierPathWithRect:blurRect].CGPath;

            UIView *snap = [row snapshotViewAfterScreenUpdates:NO];
            if (snap) {
                snap.frame = dragHost.bounds;
                snap.userInteractionEnabled = NO;
                snap.layer.shouldRasterize = NO;
                [dragHost addSubview:snap];
            }

            [containerView addSubview:dragHost];
            _dragSnapshotView = dragHost;
            _dragBlurView = blurView;
            row.alpha = 0.0;

            [_dragImpactGen impactOccurred];
            [_dragImpactGen prepare];
            if (!_landscapeMode) {
                SGRPlayerSetQueueControlsHidden(YES, YES);
            }
            [self startDragAutoScroll];

            void (^lift)(void) = ^{
                blurView.alpha = 1.0;
            };
            if (SGRReduceMotion()) {
                lift();
                dragHost.layer.shadowOpacity = 0.28;
            } else {
                [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut animations:lift completion:nil];
                CABasicAnimation *sh = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
                sh.fromValue = @(0.0);
                sh.toValue = @(0.28);
                sh.duration = 0.18;
                sh.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                dragHost.layer.shadowOpacity = 0.28;
                [dragHost.layer addAnimation:sh forKey:@"sgr_shadowFade"];
            }
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (_dragActiveGesture != pan || !_draggingRow || !_dragSnapshotView) return;
            if (self.window) {
                _dragLastLocationInWindow = [pan locationInView:self.window];
            }
            [self updateDragPositionAtLocationInContainer:locInContainer];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (_dragActiveGesture && _dragActiveGesture != pan) return;
            [self stopDragAutoScroll];
            _dragActiveGesture = nil;
            _scrollView.panGestureRecognizer.enabled = YES;
            if (!_draggingRow) return;

            SGRQueueRowView *finishedRow = _draggingRow;
            UIView *snap = _dragSnapshotView;
            UIView *blurView = _dragBlurView;
            UIImpactFeedbackGenerator *impactGen = _dragImpactGen;
            BOOL dragIsUQ = _dragIsUQ;
            NSUInteger splitIdx = (!dragIsUQ && SGRPlayerQueueSeparateSections()) ? [self currentAutoplaySplitIndex] : NSNotFound;
            CGFloat finalY = dragIsUQ ? ((NSUInteger)_dragCurrentIndex * kQueueRowPitch) : [self continueRowOriginYAtIndex:(NSUInteger)_dragCurrentIndex splitIndex:splitIdx];
            CGRect finalFrame = CGRectMake(0.0, finalY, w, kQueueRowPitch);

            _draggingRow = nil;
            _dragSnapshotView = nil;
            _dragBlurView = nil;
            _dragContainerView = nil;
            _dragRowViews = nil;
            _dragItemsList = nil;
            _dragImpactGen = nil;
            _dragSelectionGen = nil;
            _isSettlingDrag = YES;
            if (!_landscapeMode) {
                SGRPlayerSetQueueControlsHidden(NO, YES);
            }

            if (pan.state == UIGestureRecognizerStateEnded) {
                [impactGen impactOccurredWithIntensity:0.55];
            }

            __weak typeof(self) weakSelf = self;
            void (^settle)(void) = ^{
                snap.frame = finalFrame;
                finishedRow.frame = finalFrame;
                blurView.alpha = 0.0;
            };
            void (^finish)(BOOL) = ^(__unused BOOL finished) {
                finishedRow.alpha = 1.0;
                [snap removeFromSuperview];
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf) {
                    strongSelf->_isSettlingDrag = NO;
                    strongSelf->_lastStateFingerprint = [strongSelf fingerprintForSession:[SGRQueueSession shared]];
                }
                [[SGRQueueSession shared] commitContinuePlayingReorder];
            };
            if (SGRReduceMotion()) {
                settle();
                snap.layer.shadowOpacity = 0.0;
                finish(YES);
            } else {
                CGFloat initVel = 0.2;
                if ([pan isKindOfClass:UIPanGestureRecognizer.class] && snap) {
                    CGFloat vy = [(UIPanGestureRecognizer *)pan velocityInView:snap.superview].y;
                    CGFloat dist = finalFrame.origin.y - snap.frame.origin.y;
                    if (fabs(dist) > 2.0) {
                        initVel = MAX(0.0, MIN(2.5, vy / dist));
                    }
                }
                CALayer *presLayer = (CALayer *)snap.layer.presentationLayer;
                float fromOpacity = presLayer ? presLayer.shadowOpacity : snap.layer.shadowOpacity;
                CABasicAnimation *sh = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
                sh.fromValue = @(fromOpacity);
                sh.toValue = @(0.0);
                sh.duration = 0.24;
                sh.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
                snap.layer.shadowOpacity = 0.0;
                [snap.layer addAnimation:sh forKey:@"sgr_shadowFade"];
                [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:initVel options:UIViewAnimationOptionBeginFromCurrentState animations:settle completion:finish];
            }
            break;
        }
        default:
            break;
    }
}

#pragma mark - Long-Press Context Menu & Preview Card

- (UIViewController *)previewControllerForItem:(SGRQueueItem *)item artImage:(UIImage *)artImage ownerInteraction:(UIContextMenuInteraction *)ownerInteraction {
    if (!item) return nil;
    if (!item.albumURI.length && item.uri.length) {
        [[SGRQueueSession shared] ensureResolvedIfNeeded];
    }
    if (SGRItemIsPodcastArt(item) && item.uri.length) {
        SGRResolvedTrackMeta *cached = [[SGRQueueSession shared] resolvedMetadataForURI:item.uri];
        if (!cached || !cached.fetchedExtended) {
            SGRContextTrackEntry *entry = [[SGRContextTrackEntry alloc] init];
            entry.uri = item.uri;
            [[SGRQueueSession shared] fetchMissingExtendedMetadataForEntries:@[entry] contextURI:item.albumURI triesLeft:2];
        }
    }
    NSUInteger token = ++_previewCommitSeq;
    _pendingPreviewCommitItem = nil;
    _pendingPreviewCommitToken = 0;
    SGRQueuePreviewViewController *vc = [[SGRQueuePreviewViewController alloc] init];
    vc.item = item;
    vc.artImage = artImage;
    __weak typeof(self) weakSelf = self;
    __weak typeof(vc) weakVC = vc;
    __weak typeof(ownerInteraction) weakInteraction = ownerInteraction;
    vc.tapHandler = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_committedPreviewSeq == token || strongSelf->_pendingPreviewCommitToken == token) return;
        strongSelf->_pendingPreviewCommitItem = item;
        strongSelf->_pendingPreviewCommitToken = token;
        __strong typeof(weakInteraction) strongInteraction = weakInteraction;
        if (strongInteraction) {
            [strongInteraction dismissMenu];
            // Wait for contextMenuInteraction:willEndForConfiguration:animator: so dismissal completes;
            // only fall back if UIKit skips willEndForConfiguration:.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || s->_committedPreviewSeq == token || s->_pendingPreviewCommitToken != token) return;
                [s commitPreviewActionForItem:item animator:nil commitToken:token];
            });
        } else {
            __strong typeof(weakVC) strongVC = weakVC;
            if (strongVC.presentingViewController) {
                [strongVC dismissViewControllerAnimated:YES completion:^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (s) [s commitPreviewActionForItem:item animator:nil commitToken:token];
                }];
            } else {
                [strongSelf commitPreviewActionForItem:item animator:nil commitToken:token];
            }
        }
    };
    return vc;
}

- (void)enqueueMenuItem:(SGRQueueItem *)item resolvedTrack:(SPTPlayerTrack *)resolvedTrack playNext:(BOOL)playNext {
    [[SGRQueueSession shared] optimisticallyInsertUserQueuedItem:item playNext:playNext];
    if (!resolvedTrack) return;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    SEL queueSel = playNext ? @selector(queueTrackPlayNext:) : @selector(queueTrack:);
    if (player && [wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] && [wrapperCls instancesRespondToSelector:queueSel]) {
        SGRQueueWrapper *wrapper = [[wrapperCls alloc] initWithPlayer:player];
        if (playNext) {
            [wrapper queueTrackPlayNext:resolvedTrack];
        } else {
            [wrapper queueTrack:resolvedTrack];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[SGRQueueSession shared] invalidateUncappedStateAndRefetch];
        });
    }
}

- (NSUInteger)unifiedUserQueuePrefixCount {
    NSUInteger count = 0;
    for (SGRQueueItem *it in _futureItems) {
        if (!it.isUserQueued) break;
        count++;
    }
    return count;
}

- (NSUInteger)unifiedFirstAutoplayIndexAfter:(NSUInteger)uqCount {
    for (NSUInteger i = uqCount; i < _futureItems.count; i++) {
        if (_futureItems[i].isAutoplay) return i;
    }
    return NSNotFound;
}

- (void)unifiedSegmentRangeForIndex:(NSUInteger)index uqCount:(NSUInteger)uqCount outStart:(NSUInteger *)outStart outEnd:(NSUInteger *)outEnd {
    NSUInteger total = _futureItems.count;
    NSUInteger start = 0;
    NSUInteger end = total > 0 ? (total - 1) : 0;
    if (index < total && _futureItems[index].isUserQueued && uqCount > 0) {
        end = uqCount - 1;
    } else if (uqCount < total) {
        NSUInteger apIdx = [self unifiedFirstAutoplayIndexAfter:uqCount];
        if (apIdx != NSNotFound && index >= apIdx) {
            start = apIdx;
        } else {
            start = uqCount;
            if (apIdx != NSNotFound && apIdx > uqCount) {
                end = apIdx - 1;
            }
        }
    }
    if (outStart) *outStart = start;
    if (outEnd) *outEnd = end;
}

- (void)moveRowToTop:(SGRQueueRowView *)row {
    if (!row || row.isHistory) return;
    BOOL isUQ = row.isUserQueue;
    NSMutableArray<SGRQueueRowView *> *rowViews = isUQ ? _userQueueRowViews : _queueRowViews;
    NSMutableArray<SGRQueueItem *> *itemsList = isUQ ? _userQueueItems : _futureItems;
    NSUInteger idx = [rowViews indexOfObject:row];
    if (idx == NSNotFound || idx >= itemsList.count) return;
    NSUInteger targetIdx = 0;

    if (isUQ) {
        if (idx == 0) return;
        [[SGRQueueSession shared] moveUserQueuedItemFromIndex:idx toIndex:0];
    } else if (!SGRPlayerQueueSeparateSections()) {
        NSUInteger uqCount = [self unifiedUserQueuePrefixCount];
        NSUInteger segStart = 0;
        [self unifiedSegmentRangeForIndex:idx uqCount:uqCount outStart:&segStart outEnd:NULL];
        if (idx <= segStart) return;
        targetIdx = segStart;
        if (itemsList[idx].isUserQueued) {
            [[SGRQueueSession shared] moveUserQueuedItemFromIndex:idx toIndex:0];
        } else {
            [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:(idx - uqCount) toIndex:(segStart - uqCount)];
        }
    } else {
        NSUInteger splitIdx = [self currentAutoplaySplitIndex];
        if (splitIdx != NSNotFound && idx >= splitIdx) {
            if (idx <= splitIdx) return;
            targetIdx = splitIdx;
            [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:idx toIndex:splitIdx];
        } else {
            if (idx == 0) return;
            [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:idx toIndex:0];
        }
    }
    SGRQueueItem *t = itemsList[idx];
    [itemsList removeObjectAtIndex:idx];
    [itemsList insertObject:t atIndex:targetIdx];
    [rowViews removeObjectAtIndex:idx];
    [rowViews insertObject:row atIndex:targetIdx];
    _lastStateFingerprint = [self fingerprintForSession:[SGRQueueSession shared]];
    [[SGRQueueSession shared] commitContinuePlayingReorder];
    NSUInteger finalSplit = isUQ ? NSNotFound : [self currentAutoplaySplitIndex];
    CGFloat width = self.bounds.size.width;
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        for (NSUInteger i = 0; i < rowViews.count; i++) {
            rowViews[i].rowIndex = (NSInteger)i;
            CGFloat y = isUQ ? (i * kQueueRowPitch) : [s continueRowOriginYAtIndex:i splitIndex:finalSplit];
            rowViews[i].frame = CGRectMake(0.0, y, width, kQueueRowPitch);
        }
    } completion:nil];
}

- (UIMenu *)buildAppleMusicMenuForItem:(SGRQueueItem *)item row:(SGRQueueRowView *)row {
    if (!item) return nil;
    NSString *albumTitle = item.albumTitle ?: @"";
    NSString *albumURI = item.albumURI ?: @"";
    NSString *artistURI = item.artistURI ?: @"";
    NSString *artistName = item.artist ?: @"";
    NSString *trackURI = item.uri ?: @"";
    BOOL isNowPlayingCard = (!row && item == _currentItem);
    BOOL isSaved = isNowPlayingCard ? [self isNowPlayingTrackSavedForURI:trackURI] : [[SGRQueueSession shared] isTrackSaved:trackURI];
    SPTPlayerTrack *resolvedTrack = [item resolvedPlayerTrack];

    __weak typeof(self) weakSelf = self;

    NSString *likeSymbol = SGRPlainCheckOn() ? (isSaved ? @"checkmark" : @"plus") : (isSaved ? @"checkmark.circle.fill" : @"plus.circle");
    UIAction *likeAct = [UIAction actionWithTitle:isSaved ? SGL(@"Liked") : SGL(@"Like")
                                            image:[UIImage systemImageNamed:likeSymbol]
                                       identifier:nil
                                          handler:^(__unused __kindof UIAction *action) {
        if (trackURI.length) [[SGRQueueSession shared] setTrackURI:trackURI saved:!isSaved];
    }];

    UIView *liveDislikeBtn = (!row && item == _currentItem) ? SGRPlayerInfoDislikeButton() : nil;
    UIAction *dislikeAct = liveDislikeBtn ? [UIAction actionWithTitle:SGL(@"Hide Song")
                                                                image:[UIImage systemImageNamed:@"xmark.circle"]
                                                           identifier:nil
                                                              handler:^(__unused __kindof UIAction *action) {
        SGRActivate(liveDislikeBtn);
    }] : nil;

    UIAction *playNextAct = [UIAction actionWithTitle:SGL(@"Play Next")
                                                image:[UIImage systemImageNamed:@"text.line.first.and.arrowtriangle.forward"]
                                           identifier:nil
                                              handler:^(__unused __kindof UIAction *action) {
        [weakSelf enqueueMenuItem:item resolvedTrack:resolvedTrack playNext:YES];
    }];

    UIAction *shareAct = [UIAction actionWithTitle:SGL(@"Share")
                                             image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                        identifier:nil
                                           handler:^(__unused __kindof UIAction *action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !trackURI.length) return;
        UIViewController *top = [strongSelf topmostPresentingViewController];
        id shareItem = SGRShareItemForSpotifyURI(trackURI);
        if (top && shareItem) {
            UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[shareItem] applicationActivities:nil];
            avc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
            UIPopoverPresentationController *pop = avc.popoverPresentationController;
            if (pop) {
                UIView *anchor = (row && row.window && !CGRectIsEmpty(row.bounds)) ? row : strongSelf;
                if (anchor.window && !CGRectIsEmpty(anchor.bounds)) {
                    pop.sourceView = anchor;
                    pop.sourceRect = anchor.bounds;
                } else if (top.view) {
                    pop.sourceView = top.view;
                    pop.sourceRect = CGRectMake(CGRectGetMidX(top.view.bounds), CGRectGetMidY(top.view.bounds), 1.0, 1.0);
                    pop.permittedArrowDirections = 0;
                }
            }
            SGPresentDark(avc);
            [top presentViewController:avc animated:YES completion:nil];
        }
    }];

    NSArray<UIAction *> *topActions = dislikeAct ? @[likeAct, dislikeAct, playNextAct, shareAct] : @[likeAct, playNextAct, shareAct];
    UIMenu *topRowMenu = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:topActions];
    if (@available(iOS 16.0, *)) {
        topRowMenu.preferredElementSize = UIMenuElementSizeMedium;
    }

    NSMutableArray<UIMenuElement *> *mainActions = [NSMutableArray array];

    UIAction *addToQueueAct = [UIAction actionWithTitle:SGL(@"Add to Queue")
                                                  image:[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward"]
                                             identifier:nil
                                                handler:^(__unused __kindof UIAction *action) {
        [weakSelf enqueueMenuItem:item resolvedTrack:resolvedTrack playNext:NO];
    }];
    [mainActions addObject:addToQueueAct];

    BOOL canMoveTop = (row && !row.isHistory && row.rowIndex > 0);
    if (canMoveTop && !row.isUserQueue) {
        if (!SGRPlayerQueueSeparateSections()) {
            NSUInteger segStart = 0;
            [self unifiedSegmentRangeForIndex:(NSUInteger)row.rowIndex uqCount:[self unifiedUserQueuePrefixCount] outStart:&segStart outEnd:NULL];
            canMoveTop = (row.rowIndex > (NSInteger)segStart);
        } else {
            NSUInteger splitIdx = [self currentAutoplaySplitIndex];
            if (splitIdx != NSNotFound && row.rowIndex >= (NSInteger)splitIdx) {
                canMoveTop = (row.rowIndex > (NSInteger)splitIdx);
            }
        }
    }
    if (canMoveTop) {
        UIAction *moveTopAct = [UIAction actionWithTitle:SGL(@"Move to the Top")
                                                   image:[UIImage systemImageNamed:@"arrow.up.to.line"]
                                              identifier:nil
                                                 handler:^(__unused __kindof UIAction *action) {
            [weakSelf moveRowToTop:row];
        }];
        [mainActions addObject:moveTopAct];
    }

    if (albumURI.length) {
        UIAction *goAlbumAct = [UIAction actionWithTitle:SGL(@"Go to Album")
                                                   image:[UIImage systemImageNamed:@"square.stack"]
                                              identifier:nil
                                                 handler:^(__unused __kindof UIAction *action) {
            SGROpenURIAndMinimizePlayer(albumURI);
        }];
        if (@available(iOS 15.0, *)) {
            if (albumTitle.length) goAlbumAct.subtitle = albumTitle;
        }
        [mainActions addObject:goAlbumAct];
    }

    if (artistURI.length) {
        UIAction *goArtistAct = [UIAction actionWithTitle:SGL(@"Go to Artist")
                                                    image:[UIImage systemImageNamed:@"music.mic"]
                                               identifier:nil
                                                  handler:^(__unused __kindof UIAction *action) {
            SGROpenURIAndMinimizePlayer(artistURI);
        }];
        if (@available(iOS 15.0, *)) {
            if (artistName.length) goArtistAct.subtitle = artistName;
        }
        [mainActions addObject:goArtistAct];
    }

    UIMenu *middleMenu = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:mainActions];

    if (row && !row.isHistory) {
        UIAction *deleteAct = [UIAction actionWithTitle:SGL(@"Remove from Queue") image:[UIImage systemImageNamed:@"minus.circle"] identifier:nil handler:^(__unused __kindof UIAction *action) {
            [weakSelf queueRowDidCommitDelete:row];
        }];
        deleteAct.attributes = UIMenuElementAttributesDestructive;
        UIMenu *destructiveMenu = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[deleteAct]];
        return [UIMenu menuWithTitle:@"" children:@[topRowMenu, middleMenu, destructiveMenu]];
    }

    return [UIMenu menuWithTitle:@"" children:@[topRowMenu, middleMenu]];
}

- (UIViewController *)queueRowPreviewControllerForRow:(SGRQueueRowView *)row {
    return [self previewControllerForItem:row.item artImage:row.artView.image ownerInteraction:row.menuInteraction];
}

- (void)queueRowDidCommitPreviewActionForRow:(SGRQueueRowView *)row animator:(id<UIContextMenuInteractionCommitAnimating>)animator {
    [self commitPreviewActionForItem:row.item animator:animator commitToken:_previewCommitSeq];
}

- (void)queueRowContextMenuDidEndForRow:(__unused SGRQueueRowView *)row animator:(id<UIContextMenuInteractionAnimating>)animator {
    [self handleContextMenuDidEndWithAnimator:animator];
}

- (NSString *)resolveAlbumURIForPreviewItem:(SGRQueueItem *)item {
    if (!item) return @"";
    NSString *activeCtx = [SGRQueueSession shared].activeContextURI ?: @"";
    if (item.albumURI.length) return item.albumURI;
    if (item.uri.length) {
        SGRResolvedTrackMeta *cachedMeta = [[SGRQueueSession shared] resolvedMetadataForURI:item.uri];
        if (cachedMeta.albumURI.length) return cachedMeta.albumURI;
    }
    SPTPlayerTrack *resolvedTrack = item.playerTrack ?: [item resolvedPlayerTrack];
    if (resolvedTrack) {
        NSDictionary *meta = ([resolvedTrack respondsToSelector:@selector(metadata)] && [resolvedTrack.metadata isKindOfClass:NSDictionary.class]) ? resolvedTrack.metadata : nil;
        NSString *alb = SGRTrackAlbumURI(resolvedTrack, meta, activeCtx);
        if (alb.length) return alb;
    }
    if (item.uri.length) {
        SPTPlayerTrack *liveTrack = SGPlayerState().track;
        if (liveTrack && [SGURIString(liveTrack.URI) isEqualToString:item.uri]) {
            NSDictionary *liveMeta = ([liveTrack respondsToSelector:@selector(metadata)] && [liveTrack.metadata isKindOfClass:NSDictionary.class]) ? liveTrack.metadata : nil;
            NSString *alb = SGRTrackAlbumURI(liveTrack, liveMeta, activeCtx);
            if (alb.length) return alb;
        }
    }
    if ([activeCtx hasPrefix:@"spotify:album:"] || [activeCtx hasPrefix:@"spotify:show:"]) {
        return activeCtx;
    }
    return @"";
}

- (void)handleContextMenuDidEndWithAnimator:(id<UIContextMenuInteractionAnimating>)animator {
    SGRQueueItem *pendingItem = _pendingPreviewCommitItem;
    NSUInteger pendingToken = _pendingPreviewCommitToken;
    _pendingPreviewCommitItem = nil;
    _pendingPreviewCommitToken = 0;
    if (pendingItem && pendingToken != 0 && pendingToken == _previewCommitSeq && _committedPreviewSeq != pendingToken) {
        [self commitPreviewActionForItem:pendingItem animator:animator commitToken:pendingToken];
    }
}

- (void)commitPreviewActionForItem:(SGRQueueItem *)item animator:(id<UIContextMenuInteractionAnimating>)animator commitToken:(NSUInteger)token {
    if ([animator respondsToSelector:@selector(setPreferredCommitStyle:)]) {
        ((id<UIContextMenuInteractionCommitAnimating>)animator).preferredCommitStyle = UIContextMenuInteractionCommitStyleDismiss;
    }
    if (!item || token == 0 || _committedPreviewSeq == token) {
        return;
    }
    _committedPreviewSeq = token;
    _pendingPreviewCommitItem = nil;
    _pendingPreviewCommitToken = 0;

    __weak typeof(self) weakSelf = self;
    __block BOOL executed = NO;
    void (^performAction)(void) = ^{
        if (executed) return;
        executed = YES;
        __strong typeof(weakSelf) strongSelf = weakSelf;
        NSString *albumURI = strongSelf ? [strongSelf resolveAlbumURIForPreviewItem:item] : (item.albumURI ?: @"");
        NSString *trackURI = item.uri ?: @"";
        NSString *trackTitle = item.title ?: @"";
        SGRSetAlbumTrackToFocus(trackURI, trackTitle);
        SGRPlayerMinimizeIfOpen();
        if (albumURI.length) {
            SGOpenSpotifyURI([NSURL URLWithString:albumURI]);
        } else if (trackURI.length) {
            SGOpenSpotifyURI([NSURL URLWithString:trackURI]);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SGRAlbumTrackFocusRequestedNotification object:nil];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.50 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:SGRAlbumTrackFocusRequestedNotification object:nil];
        });
    };
    if (animator) {
        [animator addCompletion:performAction];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), performAction);
    } else {
        dispatch_async(dispatch_get_main_queue(), performAction);
    }
}

- (UIMenu *)queueRowContextMenuForRow:(SGRQueueRowView *)row {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    return [self buildAppleMusicMenuForItem:row.item row:row];
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(CGPoint)location {
    if (interaction.view == _nowPlayingCard) {
        CGPoint ptInDetails = [_nowPlayingCard convertPoint:location toView:_npDetailsView];
        if (!_npMoreButton.hidden && CGRectContainsPoint(CGRectInset(_npMoreButton.frame, -10.0, -10.0), ptInDetails)) {
            return nil;
        }
        if (!_currentItem) return nil;
        [self closeParkedSwipeRowsExcept:nil animated:YES];
        id<NSCopying> identifier = _currentItem.key.length ? _currentItem.key : (_currentItem.uri.length ? _currentItem.uri : nil);
        __weak typeof(self) weakSelf = self;
        return [UIContextMenuConfiguration configurationWithIdentifier:identifier previewProvider:^UIViewController * _Nullable{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return nil;
            UIImage *artImg = strongSelf->_npArtView.image ?: SGRNowPlayingArtwork(NULL, NULL);
            return [strongSelf previewControllerForItem:strongSelf->_currentItem artImage:artImg ownerInteraction:strongSelf->_npCardMenu];
        } actionProvider:^UIMenu * _Nullable(__unused NSArray<UIMenuElement *> *suggestedActions) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return nil;
            return [strongSelf buildAppleMusicMenuForItem:strongSelf->_currentItem row:nil];
        }];
    }
    return nil;
}

- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction willPerformPreviewActionForMenuWithConfiguration:(__unused UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionCommitAnimating>)animator {
    if (interaction.view == _nowPlayingCard) {
        animator.preferredCommitStyle = UIContextMenuInteractionCommitStyleDismiss;
        [self commitPreviewActionForItem:_currentItem animator:animator commitToken:_previewCommitSeq];
    }
}

- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction willEndForConfiguration:(__unused UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    if (interaction.view == _nowPlayingCard) {
        [self handleContextMenuDidEndWithAnimator:animator];
    }
}
@end
