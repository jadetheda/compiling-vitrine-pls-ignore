#import "SGRQueueView.h"
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Shared/AdBlock/Protobuf.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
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
#define SGRKeyQueueTransitions @"spotifyglass.redesign.queue.transitions"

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

enum { kSGRQueueMaxPills = 6 };

typedef NS_ENUM(NSInteger, SGRQueuePillKind) {
    SGRQueuePillShuffle = 0,
    SGRQueuePillRepeat,
    SGRQueuePillAutoplay,
    SGRQueuePillTransitions,
    SGRQueuePillSleepTimer,
    SGRQueuePillSpeedPitch,
    SGRQueuePillSongDNA,
    SGRQueuePillNone,
};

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

// ============================================================================
// Constants & Geometry (Measured 1:1 from Apple Music @ 390x844 pt)
// ============================================================================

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
static const CGFloat kHistoryHeaderClipOffset = 43.33;      // Clips scrolling History rows cleanly at the top edge of Row 0 below "History / Clear"
static const CGFloat kHistoryRowPitch = 56.0;               // 48pt art + 8pt vertical gap matching History rows
static const CGFloat kHistoryBottomGap = 26.0;              // 26.0 pt gap below last History row
static const CGFloat kPortraitHistoryHeaderPinOffset = 0.0; // Portrait pins at top of Queue viewport
static const CGFloat kHistoryHeaderPushOffDocY = -43.33;    // Rises off-screen as scrollY travels back to 0 pt

static const CGFloat kSwipeParkOffset = -80.0;
static const CGFloat kSwipeCommitRatio = 0.58;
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

// ============================================================================
// Artwork URL Resolution & Async Loader (i.scdn.co + LocalFiles cache)
// ============================================================================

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
    });
    return cache;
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
        if (img) [SGRQueueImageCache() setObject:img forKey:key];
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
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, __unused NSURLResponse *response, NSError *error) {
        finish((data.length && !error) ? [UIImage imageWithData:data] : nil);
    }] resume];
}

// ============================================================================
// Multi-Artist & Explicit Helpers for SPTPlayerTrack
// ============================================================================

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

// ============================================================================
// SGRQueueItem: Unified Track Model for History & Continue Playing
// ============================================================================

@interface SGRQueueItem : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *uri;
@property (nonatomic, copy) NSString *uid;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *albumTitle;
@property (nonatomic, copy) NSString *albumURI;
@property (nonatomic, copy) NSString *artistURI;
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
    Class cls = NSClassFromString(@"SPTPlayerTrack");
    if ([cls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) {
        NSURL *u = [NSURL URLWithString:_uri];
        NSURL *alb = _albumURI.length ? [NSURL URLWithString:_albumURI] : nil;
        NSURL *art = _artistURI.length ? [NSURL URLWithString:_artistURI] : nil;
        _playerTrack = [[cls alloc] initWithURI:u albumURI:alb artistURI:art andUID:(_uid.length ? _uid : nil)];
    }
    return _playerTrack;
}

@end

// ============================================================================
// Protobuf Extended-Metadata Parser (spotify.metadata.Track, TRACK_V4 = 10)
// ============================================================================

@interface SGRResolvedTrackMeta : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *artist;
@property (nonatomic, copy) NSString *albumTitle;
@property (nonatomic, copy) NSString *albumURI;
@property (nonatomic, copy) NSString *artistURI;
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

static NSData *SGRBuildBatchedTrackMetadataRequest(NSArray<NSString *> *trackURIs) {
    NSData *query = SGPBSerialize(@[SGPBVarint(1, 10)]); // ExtensionQuery { extension_kind = 10 (TRACK_V4) }
    NSMutableArray<SGPBField *> *entities = [NSMutableArray arrayWithCapacity:trackURIs.count];
    for (NSString *uri in trackURIs) {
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
        if (kind && kind.varint != 10) continue;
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
            if (![typeURL isEqualToString:@"type.googleapis.com/spotify.metadata.Track"]) continue;
            SGPBField *valField = SGRPBAll(any, 2, 2).firstObject;
            NSArray<SGPBField *> *track = valField ? SGPBParse(valField.payload) : nil;
            if (!track) continue;

            SGRResolvedTrackMeta *meta = [[SGRResolvedTrackMeta alloc] init];
            meta.title = SGPBText(SGRPBAll(track, 2, 2).firstObject) ?: @"";
            meta.isExplicit = (SGRPBAll(track, 9, 0).firstObject.varint != 0);

            // Track.artist = repeated field 4 (Artist.gid = field 1, Artist.name = field 2)
            NSMutableArray<NSString *> *artistNames = [NSMutableArray array];
            NSString *firstArtistURI = nil;
            for (SGPBField *artField in SGRPBAll(track, 4, 2)) {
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
            SGPBField *albumField = SGRPBAll(track, 3, 2).firstObject;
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
        }
    }
    return results;
}

// ============================================================================
// SGRQueueSession: Persistent Chronological History & Full Context Resolver
// ============================================================================

static inline BOOL SGRIsEpisodeURI(NSString *uri) {
    return [uri hasPrefix:@"spotify:episode:"];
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
- (void)setOptimisticShuffle:(BOOL)shuffling;
- (BOOL)hasOptimisticSavedStateForURI:(NSString *)uri;
- (BOOL)isTrackSaved:(NSString *)uri;
- (void)querySavedIfNeededForURI:(NSString *)uri;
- (void)setTrackURI:(NSString *)uri saved:(BOOL)saved;
- (SGRResolvedTrackMeta *)resolvedMetadataForURI:(NSString *)uri;
- (SPTPlayerTrack *)liveReverseTrackForItem:(SGRQueueItem *)item state:(SPTPlayerState *)state;
@end

@implementation SGRQueueSession {
    NSMutableArray<SGRQueueItem *> *_historyItems;
    NSMutableArray<SGRQueueItem *> *_podcastHistoryItems;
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
    BOOL _lastIsPaused;

    NSMutableArray<SGRQueueItem *> *_cachedAutoplayItems;
    NSString *_autoplaySeedKey;
    NSString *_loadingAutoplaySeedKey;
    NSString *_loadedAutoplaySeedKey;
    NSMutableSet<NSString *> *_injectedAutoplayUIDs;
    NSMutableDictionary<NSString *, NSString *> *_injectedKeyByUID;
    NSMutableSet<NSString *> *_playedAutoplayKeys;
    BOOL _hasRemainingContextTracks;
    BOOL _autoplayCoreSyncInFlight;
    BOOL _autoplayCoreStripInFlight;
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
    _podcastHistoryItems = [NSMutableArray array];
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
    _savedStateByURI = [NSMutableDictionary dictionary];
    _optimisticSavedUntilByURI = [NSMutableDictionary dictionary];
    _checkingSavedURIs = [NSMutableSet set];
    _cachedAutoplayItems = [NSMutableArray array];
    _injectedAutoplayUIDs = [NSMutableSet set];
    _injectedKeyByUID = [NSMutableDictionary dictionary];
    _playedAutoplayKeys = [NSMutableSet set];

    SGAddPlayerStateObserver(self);
    SPTPlayerState *initial = SGPlayerState();
    if (initial) [self ingestPlayerState:initial];
    return self;
}

- (NSArray<SGRQueueItem *> *)historyItems {
    BOOL podcastMode = SGRIsPodcastState(SGPlayerState(), _nowPlayingItem, _activeContextURI);
    if (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks) {
        NSMutableArray<SGRQueueItem *> *filtered = [NSMutableArray arrayWithCapacity:_previousContextItems.count];
        for (SGRQueueItem *it in _previousContextItems) {
            if (SGRIsEpisodeURI(it.uri) == podcastMode) {
                [filtered addObject:it];
            }
        }
        return [filtered copy];
    }
    return [(podcastMode ? _podcastHistoryItems : _historyItems) copy];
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
            desc = @"Liked Songs";
        } else if ([ctxURI hasPrefix:@"spotify:album:"]) {
            desc = [trackMeta[@"album_title"] isKindOfClass:NSString.class] ? trackMeta[@"album_title"] : @"";
            if (!desc.length) desc = _nowPlayingItem.albumTitle ?: @"";
        } else if ([ctxURI hasPrefix:@"spotify:artist:"]) {
            desc = _nowPlayingItem.artist ?: @"";
        } else if ([ctxURI hasPrefix:@"spotify:station:"] || [ctxURI containsString:@":radio:"]) {
            desc = _nowPlayingItem.title.length ? [NSString stringWithFormat:@"%@ Radio", _nowPlayingItem.title] : @"Radio";
        } else if ([ctxURI hasPrefix:@"spotify:search"] || [ctxURI containsString:@":search"]) {
            desc = @"Search";
        }
    }

    desc = [desc stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    if ([desc caseInsensitiveCompare:@"Collection"] == NSOrderedSame) {
        desc = @"Liked Songs";
    }
    NSRange fromPrefix = [desc rangeOfString:@"From " options:NSCaseInsensitiveSearch | NSAnchoredSearch];
    if (fromPrefix.location != NSNotFound && desc.length > fromPrefix.length) {
        desc = [[desc substringFromIndex:fromPrefix.length] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if ([desc hasSuffix:@"."] && desc.length > 1) {
        desc = [desc substringToIndex:desc.length - 1];
    }
    if (desc.length > 0) {
        return [NSString stringWithFormat:@"From %@", desc];
    }
    return _nowPlayingItem.isAutoplay ? @"Autoplay" : @"";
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
    if (SGRIsPodcastState(SGPlayerState(), _nowPlayingItem, _activeContextURI)) {
        [_podcastHistoryItems removeAllObjects];
    } else {
        [_historyItems removeAllObjects];
    }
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
        [_customUserQueueOrderKeys addObject:it.key];
    }
}

static void SGRApplyCustomKeyOrder(NSMutableArray<SGRQueueItem *> *items, NSArray<NSString *> *orderedKeys) {
    if (orderedKeys.count == 0 || items.count <= 1) return;
    NSMutableDictionary<NSString *, SGRQueueItem *> *byKey = [NSMutableDictionary dictionaryWithCapacity:items.count];
    for (SGRQueueItem *it in items) byKey[it.key] = it;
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
        if (![placed containsObject:it.key]) {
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
    for (SGRQueueItem *it in _continuePlayingItems) {
        if ([it.key isEqualToString:key]) {
            SGRMarkItemDeleted(it, _deletedKeys);
            break;
        }
    }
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
        for (SGRQueueItem *it in _continuePlayingItems) {
            if ([it.key isEqualToString:key]) {
                SGRMarkItemDeleted(it, _deletedKeys);
                break;
            }
        }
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
            for (SGRQueueItem *it in _userQueuedItems) [_customUserQueueOrderKeys addObject:it.key];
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
            for (SGRQueueItem *it in _continuePlayingItems) [_customOrderedKeys addObject:it.key];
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
        if (it.key.length) [_deletedKeys addObject:it.key];
        SGRMarkItemDeleted(it, _deletedKeys);
    }
    for (SGRQueueItem *ap in _cachedAutoplayItems) {
        if (ap.key.length) [_deletedKeys addObject:ap.key];
        SGRMarkItemDeleted(ap, _deletedKeys);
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
        [_customOrderedKeys addObject:it.key];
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
    if (![player respondsToSelector:@selector(fetchQueue:on:)] || ![player respondsToSelector:@selector(setQueue:)]) return;

    NSArray<SGRQueueItem *> *desiredUser = [_userQueuedItems copy];
    NSArray<SGRQueueItem *> *desiredContinue = [_continuePlayingItems copy];
    NSArray<SGRQueueItem *> *desiredItems = [desiredUser arrayByAddingObjectsFromArray:desiredContinue];
    NSSet<NSString *> *deleted = [_deletedKeys copy];
    NSSet<NSString *> *injectedUIDs = [_injectedAutoplayUIDs copy];
    NSDictionary<NSString *, NSString *> *injectedKeyMap = [_injectedKeyByUID copy];
    BOOL clearedUserQueue = _userQueueCleared;
    BOOL hasCustomReorder = (_customOrderedKeys.count > 0 || _customUserQueueOrderKeys.count > 0);
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)] || ![qObj respondsToSelector:@selector(setNextTracks:)]) return;
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : nil;
            if (!origNext.count) return;

            NSMutableDictionary<NSString *, SPTPlayerTrack *> *byUID = [NSMutableDictionary dictionaryWithCapacity:origNext.count];
            NSMutableDictionary<NSString *, NSMutableArray<SPTPlayerTrack *> *> *byURI = [NSMutableDictionary dictionaryWithCapacity:origNext.count];
            NSMutableArray<SPTPlayerTrack *> *keptOrig = [NSMutableArray arrayWithCapacity:origNext.count];

            NSUInteger occ = 0;
            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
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
                [keptOrig addObject:t];
                if (uid.length && !byUID[uid]) byUID[uid] = t;
                NSMutableArray<SPTPlayerTrack *> *bucket = byURI[u];
                if (!bucket) byURI[u] = bucket = [NSMutableArray array];
                [bucket addObject:t];
            }

            NSMutableArray<SPTPlayerTrack *> *rebuilt = [NSMutableArray arrayWithCapacity:keptOrig.count];
            NSMutableSet<NSValue *> *usedPtrs = [NSMutableSet setWithCapacity:keptOrig.count];

            for (SGRQueueItem *item in desiredItems) {
                SPTPlayerTrack *matched = nil;
                if (item.uid.length && byUID[item.uid]) {
                    SPTPlayerTrack *cand = byUID[item.uid];
                    NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                    if (![usedPtrs containsObject:ptr]) matched = cand;
                }
                if (!matched && item.uri.length) {
                    // First pass: match same user-queued vs context/autoplay classification
                    for (SPTPlayerTrack *cand in byURI[item.uri]) {
                        NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                        NSString *candUID = SGRTrackUID(cand);
                        BOOL candEffUQ = SGRIsUserQueuedTrack(cand) && !(candUID.length && [injectedUIDs containsObject:candUID]);
                        if (![usedPtrs containsObject:ptr] && candEffUQ == item.isUserQueued) {
                            matched = cand;
                            break;
                        }
                    }
                    // Fallback pass: any unused candidate with matching URI
                    if (!matched) {
                        for (SPTPlayerTrack *cand in byURI[item.uri]) {
                            NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                            if (![usedPtrs containsObject:ptr]) {
                                matched = cand;
                                break;
                            }
                        }
                    }
                }
                if (matched) {
                    [usedPtrs addObject:[NSValue valueWithNonretainedObject:matched]];
                    [rebuilt addObject:matched];
                } else if (hasCustomReorder && !item.isUserQueued && !item.isAutoplay && rebuilt.count < origNext.count) {
                    SPTPlayerTrack *constructed = [item resolvedPlayerTrack];
                    if (constructed) [rebuilt addObject:constructed];
                }
            }

            @try {
                [queue setNextTracks:rebuilt];
                [player setQueue:queue];
                __strong typeof(weakSelf) s = weakSelf;
                if (s) [s invalidateUncappedStateAndRefetch];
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
        NSString *uid = SGRTrackUID((SPTPlayerTrack *)obj);
        if (uid.length && [_injectedAutoplayUIDs containsObject:uid]) return YES;
    }
    return NO;
}

- (void)refreshForAutoplaySettingChange {
    SPTPlayerState *st = SGPlayerState() ?: _uncappedState;
    [self ensureAutoplayTracksIfNeededForState:st];
    [self rebuildContinuePlayingWithState:st shuffleJustTurnedOn:NO];
    [self syncAutoplayToCoreIfNeededWithState:st];
    [self notifyObservers];
    if (SGFlag(SGRKeyQueueAutoplay, YES) && _continuePlayingItems.count == 0) {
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

- (void)notifyObservers {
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
    resolved.isExplicit = SGRIsPlayerTrackExplicit(track);
    NSURL *art = SGRQueueArtworkURLForTrack(track);
    if (art) resolved.artworkURL = art;
    _metadataCache[uri] = resolved;
}

- (void)harvestMetadataFromTracks:(NSArray *)tracks {
    for (id t in tracks) {
        if ([t respondsToSelector:@selector(URI)]) [self harvestMetadataFromPlayerTrack:(SPTPlayerTrack *)t];
    }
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
    if (SGRIsUserQueuedTrack(track)) return NO;
    if (SGRIsAutoplayTrack(track)) return YES;
    NSString *prov = ([track respondsToSelector:@selector(provider)] && [track.provider isKindOfClass:NSString.class]) ? track.provider : nil;
    if ([prov containsString:@"autoplay"] || [prov containsString:@"recommendation"] || [prov containsString:@"search"]) return YES;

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
        if ([obj respondsToSelector:@selector(URI)] && SGRIsUserQueuedTrack((SPTPlayerTrack *)obj)) uqCount++;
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
        _activeContextURI = [ctxURI copy];
        _contextEntries = nil;
        _contextEntriesComplete = NO;
        _loadingContextURI = nil;
        _resolvedContextTitle = nil;
        _lastAutoplayFutureURIs = nil;
        _uncappedState = nil;
        _lastUncappedFetchKey = nil;
        [_deletedKeys removeAllObjects];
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

    // Enforce Autoplay off: when a context finishes and Spotify advances onto an autoplay track, pause cleanly.
    if (newURI.length && prevURI.length && ![newURI isEqualToString:prevURI]) {
        BOOL incomingIsAuto = incomingNP.isAutoplay;
        BOOL shouldPauseAutoplay = (!SGFlag(SGRKeyQueueAutoplay, YES) &&
                                    !contextChanged &&
                                    !wasPaused &&
                                    incomingIsAuto &&
                                    !incomingNP.isUserQueued &&
                                    !state.isPaused);
        if (shouldPauseAutoplay) {
            id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
            if ([player respondsToSelector:@selector(pause:)]) {
                @try { [player pause:nil]; } @catch (__unused NSException *e) {}
            }
        }
    }

    // Update independent chronological History ONLY on genuine played-track transitions.
    // Keep music tracks and podcast episodes in separate buckets so neither leaks across media types.
    if (!prevURI.length && newURI.length) {
        _nowPlayingItem = incomingNP;
    } else if (newURI.length && ![newURI isEqualToString:prevURI]) {
        BOOL prevWasEpisode = SGRIsEpisodeURI(_nowPlayingItem.uri);
        BOOL nextIsEpisode = SGRIsEpisodeURI(newURI);
        NSMutableArray<SGRQueueItem *> *prevBucket = prevWasEpisode ? _podcastHistoryItems : _historyItems;
        NSMutableArray<SGRQueueItem *> *nextBucket = nextIsEpisode ? _podcastHistoryItems : _historyItems;
        if (prevWasEpisode == nextIsEpisode && nextBucket.count > 0 && [nextBucket.lastObject.uri isEqualToString:newURI]) {
            // User skipped backward into the most recent History item: pop it cleanly
            [nextBucket removeLastObject];
            if (incomingNP.key.length) [_playedAutoplayKeys removeObject:incomingNP.key];
        } else if (_nowPlayingItem && ![_nowPlayingItem.uri hasPrefix:@"spotify:ad:"]) {
            // Track/episode advanced: append previously playing item chronologically to its media bucket
            [prevBucket addObject:_nowPlayingItem];
            if (prevBucket.count > 100) {
                [prevBucket removeObjectsInRange:NSMakeRange(0, prevBucket.count - 100)];
            }
            if (_nowPlayingItem.isAutoplay && _nowPlayingItem.key.length) {
                [_playedAutoplayKeys addObject:_nowPlayingItem.key];
            }
        }
        if (incomingNP.isAutoplay && incomingNP.key.length) {
            [_playedAutoplayKeys addObject:incomingNP.key];
        }
        _nowPlayingItem = incomingNP;
        [_shuffledOrderKeys removeObject:incomingNP.key];
        [_customOrderedKeys removeObject:incomingNP.key];
        [_customUserQueueOrderKeys removeObject:incomingNP.key];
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
    for (SGRQueueItem *h in _podcastHistoryItems) [self enrichQueueItem:h];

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
    if (!entry.uri.length) return nil;
    SGRQueueItem *item = [[SGRQueueItem alloc] init];
    item.uri = entry.uri;
    item.uid = entry.uid ?: @"";
    item.key = entry.key;
    if ([_activeContextURI hasPrefix:@"spotify:album:"]) {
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
        item.isExplicit = meta.isExplicit;
        if (meta.artworkURL) item.artworkURL = meta.artworkURL;
    }
    // Same-album fallback so album tracks immediately share cached album artwork & title even before metadata arrives
    if (!item.artworkURL && _nowPlayingItem.artworkURL &&
        ([_activeContextURI hasPrefix:@"spotify:album:"] || (item.albumTitle.length && [item.albumTitle isEqualToString:_nowPlayingItem.albumTitle]))) {
        item.artworkURL = _nowPlayingItem.artworkURL;
    }
    if (!item.albumTitle.length && [_activeContextURI hasPrefix:@"spotify:album:"] && _nowPlayingItem.albumTitle.length) {
        item.albumTitle = _nowPlayingItem.albumTitle;
    }
    if (!item.artist.length) {
        if (item.albumTitle.length) item.artist = item.albumTitle;
        else if (_resolvedContextTitle.length) item.artist = _resolvedContextTitle;
        else if (_nowPlayingItem.artist.length && ([_activeContextURI hasPrefix:@"spotify:show:"] || [item.uri hasPrefix:@"spotify:episode:"])) {
            item.artist = _nowPlayingItem.artist;
        }
    }
}

- (NSArray *)preferredTrackListForState:(SPTPlayerState *)state isReverse:(BOOL)isReverse {
    SEL sel = isReverse ? @selector(reverse) : @selector(future);
    NSArray *stateList = ([state respondsToSelector:sel] && [[state valueForKey:isReverse ? @"reverse" : @"future"] isKindOfClass:NSArray.class])
        ? (isReverse ? state.reverse : state.future) : @[];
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
    for (id obj in rawFuture) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        SGRQueueItem *it = [SGRQueueItem itemFromPlayerTrack:t fallbackContextURI:_activeContextURI occurrence:occ++];
        if (!it) continue;

        NSString *uid = it.uid;
        if (uid.length && [_injectedAutoplayUIDs containsObject:uid]) {
            it.isAutoplay = YES;
            it.isUserQueued = NO;
            NSString *mappedKey = _injectedKeyByUID[uid];
            if (mappedKey.length) it.key = mappedKey;
        } else if ([self isPlayerTrackAutoplay:t forFuture:YES]) {
            it.isAutoplay = YES;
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
            [existingKeys addObject:u.key];
            if (u.uri.length) [existingURIs addObject:u.uri];
        }
        for (SGRQueueItem *lf in liveContextNonAuto) {
            if ([existingKeys containsObject:lf.key]) continue;
            if (!repeatingContext && [existingURIs containsObject:lf.uri]) continue;
            [existingKeys addObject:lf.key];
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

- (void)rebuildPreviousContextItemsWithState:(SPTPlayerState *)state podcastMode:(BOOL)podcastMode {
    NSArray *rawReverse = [self preferredTrackListForState:state isReverse:YES];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByUID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByURI = [NSMutableDictionary dictionary];
    NSMutableArray<SGRQueueItem *> *revFallback = [NSMutableArray array];
    NSUInteger revOcc = 0;
    for (id obj in rawReverse) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        NSString *u = SGURIString(t.URI);
        if (!u.length || [u hasPrefix:@"spotify:ad:"] || SGRIsEpisodeURI(u) != podcastMode) continue;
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

    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL podcastMode = SGRIsPodcastState(state, _nowPlayingItem, _activeContextURI);
    BOOL repeatingTrack = state.options ? state.options.repeatingTrack : NO;
    BOOL repeatingContext = state.options ? state.options.repeatingContext : NO;
    BOOL allowAutoplay = (autoplayOn && !podcastMode && !repeatingTrack && (!repeatingContext || SGRIsNonContextURI(_activeContextURI)));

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
            [placedKeys addObject:lf.key];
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

    [self rebuildPreviousContextItemsWithState:state podcastMode:podcastMode];
}

- (void)appendShuffledPool:(NSArray<SGRQueueItem *> *)pool
                      into:(NSMutableArray<SGRQueueItem *> *)finalList
                resetOrder:(BOOL)resetOrder
                  seedLive:(NSArray<SGRQueueItem *> *)seedLive {
    if (!pool.count) return;
    NSMutableDictionary<NSString *, SGRQueueItem *> *poolByKey = [NSMutableDictionary dictionaryWithCapacity:pool.count];
    NSMutableDictionary<NSString *, SGRQueueItem *> *poolByURI = [NSMutableDictionary dictionaryWithCapacity:pool.count];
    for (SGRQueueItem *it in pool) {
        poolByKey[it.key] = it;
        if (!poolByURI[it.uri]) poolByURI[it.uri] = it;
    }

    if (_shuffledOrderKeys.count == 0 || resetOrder) {
        NSMutableArray<SGRQueueItem *> *working = [pool mutableCopy];
        for (NSUInteger i = working.count; i > 1; i--) {
            NSUInteger j = arc4random_uniform((uint32_t)i);
            [working exchangeObjectAtIndex:i - 1 withObjectAtIndex:j];
        }
        [_shuffledOrderKeys removeAllObjects];
        for (SGRQueueItem *lf in seedLive) {
            SGRQueueItem *match = poolByKey[lf.key] ?: poolByURI[lf.uri];
            if (match && ![_shuffledOrderKeys containsObject:match.key]) {
                [_shuffledOrderKeys addObject:match.key];
            }
        }
        for (SGRQueueItem *it in working) {
            if (![_shuffledOrderKeys containsObject:it.key]) {
                [_shuffledOrderKeys addObject:it.key];
            }
        }
    } else if (seedLive.count > 0) {
        SGRQueueItem *firstLive = seedLive.firstObject;
        SGRQueueItem *match = poolByKey[firstLive.key] ?: poolByURI[firstLive.uri];
        if (match && ![_shuffledOrderKeys.firstObject isEqualToString:match.key]) {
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
        if (![used containsObject:it.key]) {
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
            if (triesLeft > 1) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    __strong typeof(weakSelf) retrySelf = weakSelf;
                    if (retrySelf && [retrySelf->_activeContextURI isEqualToString:contextURI] && !retrySelf->_contextEntries) {
                        [retrySelf resolveContextIfSupported:contextURI triesLeft:triesLeft - 1];
                    }
                });
            }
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

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 12.0;
    req.allHTTPHeaderFields = headers;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:req];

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
                if (triesLeft > 1) {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) retrySelf = weakSelf;
                        if (retrySelf && [retrySelf->_activeContextURI isEqualToString:contextURI] && !retrySelf->_contextEntries) {
                            [retrySelf resolveContextIfSupported:contextURI triesLeft:triesLeft - 1];
                        }
                    });
                }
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
            if (ce.uri.length == 36 && [ce.uri hasPrefix:@"spotify:track:"] &&
                !strongSelf->_metadataCache[ce.uri] && ![strongSelf->_inFlightMetadataURIs containsObject:ce.uri]) {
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
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
            req.HTTPMethod = @"POST";
            req.timeoutInterval = 12.0;
            req.allHTTPHeaderFields = headers;
            [req setValue:@"application/x-protobuf" forHTTPHeaderField:@"Content-Type"];
            [req setValue:@"application/x-protobuf" forHTTPHeaderField:@"Accept"];
            req.HTTPBody = body;
            [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:req];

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
                        for (SGRQueueItem *h in s->_podcastHistoryItems) [s enrichQueueItem:h];
                        for (SGRQueueItem *q in s->_userQueuedItems) [s enrichQueueItem:q];
                        for (SGRQueueItem *oq in s->_optimisticUserQueuedItems) [s enrichQueueItem:oq];
                        for (SGRQueueItem *ap in s->_cachedAutoplayItems) [s enrichQueueItem:ap];
                        if (s->_nowPlayingItem) [s enrichQueueItem:s->_nowPlayingItem];
                        if ([(s->_activeContextURI ?: @"") isEqualToString:(contextURI ?: @"")]) {
                            [s rebuildContinuePlayingWithState:SGPlayerState() shuffleJustTurnedOn:NO];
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
        NSString *tURI = [d[@"uri"] isKindOfClass:NSString.class] ? d[@"uri"] : ([d[@"original_uri"] isKindOfClass:NSString.class] ? d[@"original_uri"] : nil);
        if (![tURI isKindOfClass:NSString.class] || ![tURI hasPrefix:@"spotify:track:"] || [seenURIs containsObject:tURI]) continue;
        [seenURIs addObject:tURI];
        SGRContextTrackEntry *ce = [[SGRContextTrackEntry alloc] init];
        ce.uri = tURI;
        ce.uid = [d[@"uid"] isKindOfClass:NSString.class] ? d[@"uid"] : @"";
        ce.key = [NSString stringWithFormat:@"ap|%@|#%lu", tURI, (unsigned long)outEntries.count];
        if ([d[@"metadata"] isKindOfClass:NSDictionary.class]) {
            ce.entryMetadata = d[@"metadata"];
        }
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
    if (entries.count == 0 && [dict[@"pages"] isKindOfClass:NSArray.class]) {
        for (id p in dict[@"pages"]) {
            if ([p isKindOfClass:NSDictionary.class]) SGRParseTrackEntriesFromDictionaryArray(p[@"tracks"], entries, seen);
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
    if (_nowPlayingItem.isAutoplay && _autoplaySeedKey.length > 0) {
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
        [_cachedAutoplayItems removeAllObjects];
        [_playedAutoplayKeys removeAllObjects];
        if (hadSeed && _injectedAutoplayUIDs.count > 0) {
            [self stripInjectedAutoplayFromCoreWithState:st];
        }
    }

    if ([_loadedAutoplaySeedKey isEqualToString:seedKey] || [_loadingAutoplaySeedKey isEqualToString:seedKey]) {
        return;
    }
    [self fetchAutoplayTracksForSeedKey:seedKey seedURI:fetchSeedURI fallbackTrackURI:npURI triesLeft:2];
}

- (void)finishAutoplayFetchForSeedKey:(NSString *)seedKey
                              seedURI:(NSString *)seedURI
                              entries:(NSArray<SGRContextTrackEntry *> *)entries {
    if (![_autoplaySeedKey isEqualToString:seedKey]) return;
    _loadingAutoplaySeedKey = nil;
    _loadedAutoplaySeedKey = [seedKey copy];

    NSMutableSet<NSString *> *contextURISet = [NSMutableSet set];
    for (SGRContextTrackEntry *ce in _contextEntries) {
        if (ce.uri.length) [contextURISet addObject:ce.uri];
    }

    NSMutableArray<SGRQueueItem *> *items = [NSMutableArray arrayWithCapacity:entries.count];
    NSMutableArray<SGRContextTrackEntry *> *metaEntries = [NSMutableArray arrayWithCapacity:entries.count];
    NSUInteger idx = 0;
    for (SGRContextTrackEntry *ce in entries) {
        if (!ce.uri.length || [contextURISet containsObject:ce.uri] || [ce.uri isEqualToString:_nowPlayingItem.uri]) continue;
        SGRQueueItem *it = [self itemFromContextEntry:ce index:idx];
        if (!it) continue;
        it.key = [NSString stringWithFormat:@"ap|%@|#%lu", ce.uri, (unsigned long)idx];
        it.isAutoplay = YES;
        it.isUserQueued = NO;
        [self enrichQueueItem:it];
        [items addObject:it];
        [metaEntries addObject:ce];
        idx++;
    }
    // If all returned entries overlapped with the current context (e.g. narrow artist seed), still allow non-NP tracks
    if (items.count == 0) {
        idx = 0;
        for (SGRContextTrackEntry *ce in entries) {
            if (!ce.uri.length || [ce.uri isEqualToString:_nowPlayingItem.uri]) continue;
            SGRQueueItem *it = [self itemFromContextEntry:ce index:idx];
            if (!it) continue;
            it.key = [NSString stringWithFormat:@"ap|%@|#%lu", ce.uri, (unsigned long)idx];
            it.isAutoplay = YES;
            it.isUserQueued = NO;
            [self enrichQueueItem:it];
            [items addObject:it];
            [metaEntries addObject:ce];
            idx++;
        }
    }

    [_cachedAutoplayItems setArray:items];
    if (metaEntries.count > 0) {
        [self fetchMissingExtendedMetadataForEntries:metaEntries contextURI:(_activeContextURI ?: @"") triesLeft:2];
    }

    SPTPlayerState *latest = SGPlayerState() ?: _uncappedState;
    [self rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
    [self syncAutoplayToCoreIfNeededWithState:latest];
    [self notifyObservers];
}

- (void)sendAutoplayJSONRequestURL:(NSString *)urlString
                           headers:(NSDictionary<NSString *, NSString *> *)headers
                        completion:(void (^)(id json))completion {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(nil);
        });
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 12.0;
    req.allHTTPHeaderFields = headers;
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [NSURLProtocol setProperty:@YES forKey:SGLyricsOwnRequestKey inRequest:req];
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        id json = (status == 200 && data.length > 0 && !err)
            ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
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

- (void)tryStationAutoplayFallbackForSeedKey:(NSString *)seedKey
                                     seedURI:(NSString *)seedURI
                            fallbackTrackURI:(NSString *)fallbackTrackURI
                                   triesLeft:(NSInteger)triesLeft
                                     headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSString *stationSeed = [seedURI hasPrefix:@"spotify:"] ? seedURI : fallbackTrackURI;
    NSArray<NSString *> *parts = [stationSeed componentsSeparatedByString:@":"];
    if (parts.count < 3 && fallbackTrackURI.length) {
        parts = [fallbackTrackURI componentsSeparatedByString:@":"];
    }
    if (parts.count < 3) {
        if ([_loadingAutoplaySeedKey isEqualToString:seedKey]) _loadingAutoplaySeedKey = nil;
        return;
    }

    NSString *stationURI = [NSString stringWithFormat:@"spotify:station:%@:%@", parts[1], parts[2]];
    NSString *stURL = [@"https://spclient.wg.spotify.com/context-resolve/v1/" stringByAppendingString:stationURI];
    __weak typeof(self) weakSelf = self;
    [self sendAutoplayJSONRequestURL:stURL headers:headers completion:^(id json) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || ![s validateActiveAutoplaySeedKey:seedKey]) return;
        NSArray<SGRContextTrackEntry *> *entries = SGRParseAutoplayResponseJSON(json);
        if (entries.count > 0) {
            [s finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:entries];
            return;
        }
        if (fallbackTrackURI.length && ![seedURI isEqualToString:fallbackTrackURI]) {
            NSString *fbURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/radio-apollo/v3/stations/%@?autoplay=true&count=50",
                               SGRPercentEncodeQueryComponent(fallbackTrackURI)];
            [s sendAutoplayJSONRequestURL:fbURL headers:headers completion:^(id fbJSON) {
                __strong typeof(weakSelf) fbSelf = weakSelf;
                if (!fbSelf || ![fbSelf validateActiveAutoplaySeedKey:seedKey]) return;
                NSArray<SGRContextTrackEntry *> *fbEntries = SGRParseAutoplayResponseJSON(fbJSON);
                if (fbEntries.count > 0) {
                    [fbSelf finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:fbEntries];
                } else {
                    fbSelf->_loadingAutoplaySeedKey = nil;
                    [fbSelf scheduleAutoplayRetryForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft delay:2.5];
                }
            }];
            return;
        }
        s->_loadingAutoplaySeedKey = nil;
        [s scheduleAutoplayRetryForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft delay:2.5];
    }];
}

- (void)tryRadioApolloAutoplayForSeedKey:(NSString *)seedKey
                                 seedURI:(NSString *)seedURI
                        fallbackTrackURI:(NSString *)fallbackTrackURI
                               triesLeft:(NSInteger)triesLeft
                                 headers:(NSDictionary<NSString *, NSString *> *)headers {
    NSString *radioURL = [NSString stringWithFormat:@"https://spclient.wg.spotify.com/radio-apollo/v3/stations/%@?autoplay=true&count=50",
                          SGRPercentEncodeQueryComponent(seedURI)];
    __weak typeof(self) weakSelf = self;
    [self sendAutoplayJSONRequestURL:radioURL headers:headers completion:^(id json) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || ![s validateActiveAutoplaySeedKey:seedKey]) return;
        NSArray<SGRContextTrackEntry *> *entries = SGRParseAutoplayResponseJSON(json);
        if (entries.count > 0) {
            [s finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:entries];
        } else {
            [s tryStationAutoplayFallbackForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
        }
    }];
}

- (void)fetchAutoplayTracksForSeedKey:(NSString *)seedKey
                              seedURI:(NSString *)seedURI
                     fallbackTrackURI:(NSString *)fallbackTrackURI
                            triesLeft:(NSInteger)triesLeft {
    if (!seedKey.length || !seedURI.length || triesLeft <= 0) return;
    if ([_loadingAutoplaySeedKey isEqualToString:seedKey]) return;
    _loadingAutoplaySeedKey = [seedKey copy];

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
                [ms sendAutoplayJSONRequestURL:ctxURL headers:headers completion:^(id ctxJSON) {
                    __strong typeof(weakSelf) inner = weakSelf;
                    if (!inner || ![inner validateActiveAutoplaySeedKey:seedKey]) return;
                    NSArray<SGRContextTrackEntry *> *entries = SGRParseAutoplayResponseJSON(ctxJSON);
                    if (entries.count > 0) {
                        [inner finishAutoplayFetchForSeedKey:seedKey seedURI:seedURI entries:entries];
                    } else {
                        [inner tryRadioApolloAutoplayForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
                    }
                }];
            } else {
                [ms tryRadioApolloAutoplayForSeedKey:seedKey seedURI:seedURI fallbackTrackURI:fallbackTrackURI triesLeft:triesLeft headers:headers];
            }
        }];
    });
}

- (void)stripInjectedAutoplayFromCoreWithState:(SPTPlayerState *)state {
    if (_autoplayCoreStripInFlight) return;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    if (![player respondsToSelector:@selector(fetchQueue:on:)] || ![player respondsToSelector:@selector(setQueue:)]) return;

    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL hasAnythingToStrip = (_injectedAutoplayUIDs.count > 0) || (!autoplayOn && _lastAutoplayFutureURIs.count > 0);
    if (!hasAnythingToStrip) return;

    _autoplayCoreStripInFlight = YES;
    NSSet<NSString *> *injectedUIDs = [_injectedAutoplayUIDs copy];
    NSSet<NSString *> *nativeAutoURIs = [_lastAutoplayFutureURIs copy];
    NSString *npUID = SGRTrackUID(state.track ?: SGPlayerState().track);
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)] || ![qObj respondsToSelector:@selector(setNextTracks:)]) {
                s->_autoplayCoreStripInFlight = NO;
                return;
            }
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : @[];
            NSMutableArray<SPTPlayerTrack *> *kept = [NSMutableArray arrayWithCapacity:origNext.count];
            NSMutableSet<NSString *> *removedUIDs = [NSMutableSet set];
            BOOL removedAny = NO;

            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
                NSString *uid = SGRTrackUID(t);
                NSString *u = SGURIString(t.URI);
                BOOL isInjected = (uid.length > 0 && [injectedUIDs containsObject:uid]);
                BOOL isNativeAutoOff = (!SGFlag(SGRKeyQueueAutoplay, YES) && !SGRIsUserQueuedTrack(t) &&
                                        (SGRIsAutoplayTrack(t) || (u.length && [nativeAutoURIs containsObject:u])));
                if (isInjected || isNativeAutoOff) {
                    removedAny = YES;
                    if (uid.length) [removedUIDs addObject:uid];
                    continue;
                }
                [kept addObject:t];
            }

            if (removedAny) {
                @try {
                    [queue setNextTracks:kept];
                    [player setQueue:queue];
                } @catch (__unused NSException *e) {}
            }

            for (NSString *rUID in removedUIDs) {
                if (!npUID.length || ![rUID isEqualToString:npUID]) {
                    [s->_injectedAutoplayUIDs removeObject:rUID];
                    [s->_injectedKeyByUID removeObjectForKey:rUID];
                }
            }
            // Clear stale cached UIDs on _cachedAutoplayItems that are no longer in core
            for (SGRQueueItem *ap in s->_cachedAutoplayItems) {
                if (ap.uid.length && [removedUIDs containsObject:ap.uid]) {
                    ap.uid = @"";
                    ap.playerTrack = nil;
                }
            }
            s->_autoplayCoreStripInFlight = NO;
            if (removedAny) {
                [s invalidateUncappedStateAndRefetch];
                SPTPlayerState *latest = SGPlayerState() ?: s->_uncappedState;
                [s rebuildContinuePlayingWithState:latest shuffleJustTurnedOn:NO];
                if (SGFlag(SGRKeyQueueAutoplay, YES) && !s->_hasRemainingContextTracks && s->_cachedAutoplayItems.count > 0) {
                    [s syncAutoplayToCoreIfNeededWithState:latest];
                }
                [s notifyObservers];
            }
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        _autoplayCoreStripInFlight = NO;
    }
}

- (void)claimNewlyInjectedAutoplayFromPlayer:(id<SPTPlayer>)player
                             preExistingUIDs:(NSSet<NSString *> *)preExistingUIDs
                                itemsToQueue:(NSArray<SGRQueueItem *> *)itemsToQueue
                                 seedAtStart:(NSString *)seedAtStart {
    __weak typeof(self) weakSelf = self;
    [player fetchQueue:^(id afterObj) {
        __strong typeof(weakSelf) cs = weakSelf;
        if (!cs) return;
        if ([afterObj respondsToSelector:@selector(nextTracks)]) {
            id<SGRSpotifyQueueObject> afterQueue = (id<SGRSpotifyQueueObject>)afterObj;
            NSArray *afterNext = [afterQueue.nextTracks isKindOfClass:NSArray.class] ? afterQueue.nextTracks : @[];
            NSUInteger matchCursor = 0;
            for (id obj in afterNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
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
                        break;
                    }
                }
            }
        }
        cs->_autoplayCoreSyncInFlight = NO;
        SPTPlayerState *curSt = SGPlayerState() ?: cs->_uncappedState;
        if (![(cs->_autoplaySeedKey ?: @"") isEqualToString:(seedAtStart ?: @"")]) {
            [cs stripInjectedAutoplayFromCoreWithState:curSt];
            return;
        }
        BOOL curAutoOn = SGFlag(SGRKeyQueueAutoplay, YES);
        BOOL curRep = curSt.options && (curSt.options.repeatingTrack || (curSt.options.repeatingContext && !SGRIsNonContextURI(cs->_activeContextURI)));
        if (!curAutoOn || cs->_hasRemainingContextTracks || curRep || SGRIsPodcastState(curSt, cs->_nowPlayingItem, cs->_activeContextURI)) {
            [cs stripInjectedAutoplayFromCoreWithState:curSt];
        } else {
            [cs rebuildContinuePlayingWithState:curSt shuffleJustTurnedOn:NO];
            [cs invalidateUncappedStateAndRefetch];
            [cs notifyObservers];
        }
    } on:dispatch_get_main_queue()];
}

- (void)syncAutoplayToCoreIfNeededWithState:(SPTPlayerState *)state {
    SPTPlayerState *st = state ?: SGPlayerState() ?: _uncappedState;
    if (!st.track) return;

    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    BOOL podcastMode = SGRIsPodcastState(st, _nowPlayingItem, _activeContextURI);
    BOOL repeatingTrack = st.options ? st.options.repeatingTrack : NO;
    BOOL repeatingContext = st.options ? st.options.repeatingContext : NO;
    BOOL allowAutoplay = (autoplayOn && !podcastMode && !repeatingTrack && (!repeatingContext || SGRIsNonContextURI(_activeContextURI)));

    BOOL hasNativeAutoplay = NO;
    NSUInteger activeInjectedInState = 0;
    NSArray *rawFut = ([st respondsToSelector:@selector(future)] && [st.future isKindOfClass:NSArray.class]) ? st.future : @[];
    for (id obj in rawFut) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        NSString *uid = SGRTrackUID(t);
        if (uid.length && [_injectedAutoplayUIDs containsObject:uid]) {
            activeInjectedInState++;
        } else if (SGRIsAutoplayTrack(t) && !SGRIsUserQueuedTrack(t)) {
            hasNativeAutoplay = YES;
        }
    }

    BOOL shouldInject = (allowAutoplay && !_hasRemainingContextTracks && !hasNativeAutoplay && _cachedAutoplayItems.count > 0);
    if (!shouldInject) {
        if (_injectedAutoplayUIDs.count > 0 || (!autoplayOn && _lastAutoplayFutureURIs.count > 0)) {
            [self stripInjectedAutoplayFromCoreWithState:st];
        }
        return;
    }

    if (_autoplayCoreSyncInFlight || _autoplayCoreStripInFlight || activeInjectedInState >= 4) return;

    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    if (![player respondsToSelector:@selector(fetchQueue:on:)] ||
        ![wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] ||
        ![wrapperCls instancesRespondToSelector:@selector(queueMultipleTracks:loggingParams:)]) {
        return;
    }

    _autoplayCoreSyncInFlight = YES;
    __weak typeof(self) weakSelf = self;

    @try {
        [player fetchQueue:^(id qObj) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            if (!qObj || ![qObj respondsToSelector:@selector(nextTracks)]) {
                s->_autoplayCoreSyncInFlight = NO;
                return;
            }
            id<SGRSpotifyQueueObject> queue = (id<SGRSpotifyQueueObject>)qObj;
            NSArray *origNext = [queue.nextTracks isKindOfClass:NSArray.class] ? queue.nextTracks : @[];

            NSMutableSet<NSString *> *preExistingUIDs = [NSMutableSet setWithCapacity:origNext.count];
            NSMutableSet<NSString *> *inCoreInjectedKeys = [NSMutableSet set];
            NSMutableSet<NSString *> *inCoreInjectedURIs = [NSMutableSet set];
            NSUInteger activeInjectedInCore = 0;

            for (id obj in origNext) {
                if (![obj respondsToSelector:@selector(URI)]) continue;
                SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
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

            if (activeInjectedInCore >= 4 || s->_hasRemainingContextTracks || !SGFlag(SGRKeyQueueAutoplay, YES)) {
                s->_autoplayCoreSyncInFlight = NO;
                if (activeInjectedInCore > 0 && (s->_hasRemainingContextTracks || !SGFlag(SGRKeyQueueAutoplay, YES))) {
                    [s stripInjectedAutoplayFromCoreWithState:SGPlayerState()];
                }
                return;
            }

            NSUInteger targetAdd = 12 - activeInjectedInCore;
            NSMutableArray<SPTPlayerTrack *> *tracksToQueue = [NSMutableArray arrayWithCapacity:targetAdd];
            NSMutableArray<SGRQueueItem *> *itemsToQueue = [NSMutableArray arrayWithCapacity:targetAdd];

            for (SGRQueueItem *ap in s->_cachedAutoplayItems) {
                if (tracksToQueue.count >= targetAdd) break;
                if (!ap.uri.length || !ap.key.length) continue;
                if ([s->_deletedKeys containsObject:ap.key] || [s->_playedAutoplayKeys containsObject:ap.key]) continue;
                if ([inCoreInjectedKeys containsObject:ap.key] || [inCoreInjectedURIs containsObject:ap.uri]) continue;
                if ([ap.uri isEqualToString:s->_nowPlayingItem.uri]) continue;
                if (ap.uid.length && [preExistingUIDs containsObject:ap.uid]) continue;

                ap.uid = @"";
                ap.playerTrack = nil;
                SPTPlayerTrack *fresh = [ap resolvedPlayerTrack];
                if (!fresh) continue;
                [tracksToQueue addObject:fresh];
                [itemsToQueue addObject:ap];
            }

            if (tracksToQueue.count == 0) {
                s->_autoplayCoreSyncInFlight = NO;
                return;
            }

            NSString *seedAtStart = [s->_autoplaySeedKey copy];
            SGRQueueWrapper *wrapper = [[wrapperCls alloc] initWithPlayer:player];
            SGRQueueSPTask *task = [wrapper queueMultipleTracks:tracksToQueue loggingParams:nil];
            if ([task respondsToSelector:@selector(addCallback:on:)]) {
                [task addCallback:^(__unused id val) {
                    (void)wrapper;
                    [weakSelf claimNewlyInjectedAutoplayFromPlayer:player preExistingUIDs:preExistingUIDs itemsToQueue:itemsToQueue seedAtStart:seedAtStart];
                } on:dispatch_get_main_queue()];
                if ([task respondsToSelector:@selector(addErrorCallback:on:)]) {
                    [task addErrorCallback:^(__unused NSError *err) {
                        (void)wrapper;
                        __strong typeof(weakSelf) es = weakSelf;
                        if (es) es->_autoplayCoreSyncInFlight = NO;
                    } on:dispatch_get_main_queue()];
                }
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    (void)wrapper;
                    [weakSelf claimNewlyInjectedAutoplayFromPlayer:player preExistingUIDs:preExistingUIDs itemsToQueue:itemsToQueue seedAtStart:seedAtStart];
                });
            }
        } on:dispatch_get_main_queue()];
    } @catch (__unused NSException *e) {
        _autoplayCoreSyncInFlight = NO;
    }
}

@end

// ============================================================================
// Explicit "E" Badge & Apple Music Overlapping Two-Circles AutoMix/Transitions Icon
// ============================================================================

static UIImage *SGRRenderExplicitBadgeImage(CGFloat side, CGFloat cornerRadius, CGFloat fillAlpha) {
    CGSize size = CGSizeMake(side, side);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *bg = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0.0, 0.0, side, side) cornerRadius:cornerRadius];
        [[UIColor colorWithWhite:1.0 alpha:fillAlpha] setFill];
        [bg fill];

        // Vector "E" knockout calibrated 1:1 to Apple Music's 37x37 px (12.33 pt) Explicit badge:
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

// Draws Apple Music's exact overlapping two-circles AutoMix/Transitions glyph into the current context,
// centered at `center`. Measured 1:1 from Apple Music: total width 21.3 pt, height 12.7 pt, right hole 4.0 pt.
// ============================================================================
// SGRQueueRowView: Individual Track Row (Zero 1px Dividers, Cached Artwork)
// ============================================================================

@class SGRQueueRowView;

@protocol SGRQueueRowViewDelegate <NSObject>
- (void)queueRowDidTap:(SGRQueueRowView *)row;
- (void)queueRowWillBeginSwipe:(SGRQueueRowView *)row;
- (void)queueRowDidCommitDelete:(SGRQueueRowView *)row;
- (void)queueRowHandlePan:(UIPanGestureRecognizer *)pan forRow:(SGRQueueRowView *)row;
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
    UIView *_deleteCapsuleRim;
    UIView *_minusDiscView;
    UIView *_minusBarView;

    UIPanGestureRecognizer *_swipePan;
    UIPanGestureRecognizer *_reorderPan;
    CGFloat _swipeOffsetX;
    CGFloat _panStartOffsetX;
    BOOL _isSwipeParked;
    BOOL _committedFullSwipe;
    BOOL _isDeleting;
    __weak UIContextMenuInteraction *_menuInteraction;
    NSString *_loadedArtURL;
}

static UIColor *SGRQueueDeleteRedColor(void) {
    return [UIColor colorWithRed:240.0/255.0 green:56.0/255.0 blue:80.0/255.0 alpha:1.0];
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
    _deleteCapsuleView.layer.cornerCurve = kCACornerCurveContinuous;
    _deleteCapsuleView.clipsToBounds = YES;
    _deleteCapsuleView.alpha = 0.0;
    _deleteCapsuleView.hidden = YES;
    UITapGestureRecognizer *delTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDeleteCapsuleTap:)];
    [_deleteCapsuleView addGestureRecognizer:delTap];
    [self addSubview:_deleteCapsuleView];

    _deleteCapsuleRim = [[UIView alloc] initWithFrame:CGRectZero];
    _deleteCapsuleRim.backgroundColor = [UIColor colorWithRed:175.0/255.0 green:24.0/255.0 blue:44.0/255.0 alpha:0.45];
    _deleteCapsuleRim.userInteractionEnabled = NO;
    _deleteCapsuleRim.accessibilityElementsHidden = YES;
    [_deleteCapsuleView addSubview:_deleteCapsuleRim];

    _minusDiscView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 19.0, 19.0)];
    _minusDiscView.backgroundColor = UIColor.whiteColor;
    _minusDiscView.layer.cornerRadius = 9.5;
    _minusDiscView.userInteractionEnabled = NO;
    _minusDiscView.accessibilityElementsHidden = YES;
    [_deleteCapsuleView addSubview:_minusDiscView];

    _minusBarView = [[UIView alloc] initWithFrame:CGRectMake(4.75, 8.4, 9.5, 2.2)];
    _minusBarView.backgroundColor = SGRQueueDeleteRedColor();
    _minusBarView.layer.cornerRadius = 1.1;
    [_minusDiscView addSubview:_minusBarView];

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

    UIImageSymbolConfiguration *checkCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightBold];
    UIImage *checkImg = [[UIImage systemImageNamed:@"checkmark" withConfiguration:checkCfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    _editCheckmarkIconView = [[UIImageView alloc] initWithImage:checkImg];
    _editCheckmarkIconView.tintColor = SGRInkOnAccent(SGRPlayerCurrentAccent());
    _editCheckmarkIconView.frame = CGRectMake(5.0, 5.0, 12.0, 12.0);
    _editCheckmarkIconView.contentMode = UIViewContentModeScaleAspectFit;
    _editCheckmarkIconView.alpha = 0.0;
    [_editCheckmarkView addSubview:_editCheckmarkIconView];

    _artView = [[UIImageView alloc] initWithFrame:CGRectMake(kSideMargin, 4.0, 48.0, 48.0)];
    _artView.contentMode = UIViewContentModeScaleAspectFill;
    _artView.clipsToBounds = YES;
    _artView.layer.cornerRadius = 7.0;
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
        CGFloat barLeft = 15.3, barW = 21.5, barH = 5.0 / 3.0, barPitch = 14.0 / 3.0;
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

    _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipePan:)];
    _swipePan.delegate = self;
    [self addGestureRecognizer:_swipePan];

    UITapGestureRecognizer *rowTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleRowTap:)];
    rowTap.cancelsTouchesInView = NO;
    [rowTap requireGestureRecognizerToFail:_swipePan];
    [rowTap requireGestureRecognizerToFail:_reorderPan];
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
    _swipePan.enabled = !isHistory;

    _titleLabel.text = item.title.length ? item.title : @"Unknown Track";
    _subtitleLabel.text = item.artist ?: @"";
    _explicitView.hidden = !item.isExplicit;

    self.isAccessibilityElement = YES;
    NSString *trackTitle = item.title.length ? item.title : @"Unknown Track";
    NSString *trackArtist = item.artist.length ? [NSString stringWithFormat:@", by %@", item.artist] : @"";
    NSString *explicitTag = item.isExplicit ? @", Explicit" : @"";
    self.accessibilityLabel = [NSString stringWithFormat:@"%@%@%@", trackTitle, trackArtist, explicitTag];
    self.accessibilityHint = isHistory ? @"Plays track from history" : @"Plays track. Swipe left to delete or drag handle to reorder.";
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
    _swipePan.enabled = NO;
    _reorderPan.enabled = NO;
    self.userInteractionEnabled = NO;
}

- (void)updateCheckmarkAppearanceAnimated:(BOOL)animated {
    BOOL selected = _isSelectedForEdit;
    UIColor *accent = SGRPlayerCurrentAccent();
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

    // 3-line handle inside _handleHitView (barLeft = 15.3, barW = 21.5 -> right edge at 36.8 inside _handleHitView).
    CGFloat barW = 21.5;
    CGFloat handleTouchW = 52.0;
    _handleHitView.frame = CGRectMake(w - margin - 36.8, 0.0, handleTouchW, 48.0);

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
}

- (void)layoutDeleteCapsule {
    CGFloat w = self.bounds.size.width;
    CGFloat absOffset = -_swipeOffsetX;
    if (absOffset < 6.0) {
        _deleteCapsuleView.alpha = 0.0;
        _deleteCapsuleView.hidden = YES;
        return;
    }
    _deleteCapsuleView.hidden = NO;

    UIColor *activeRed = SGRQueueDeleteRedColor();
    if (_committedFullSwipe || absOffset > 82.0) {
        CGFloat extra = _committedFullSwipe ? 1.0 : MIN(1.0, (absOffset - 80.0) / 140.0);
        CGFloat capRight = _committedFullSwipe ? (w - 10.0) : ((w - 11.0) + 2.0 * extra);
        CGFloat capLeft  = _committedFullSwipe ? 12.0 : MAX(12.0, capRight - MAX(59.0, absOffset - 14.0));
        CGFloat capW = MAX(59.0, capRight - capLeft);
        CGFloat capH = _committedFullSwipe ? 46.5 : (46.0 + 1.0 * extra);
        _deleteCapsuleView.frame = CGRectMake(capLeft, (self.bounds.size.height - capH) * 0.5, capW, capH);
        _deleteCapsuleView.layer.cornerRadius = capH * 0.5;
        _deleteCapsuleView.alpha = 1.0;
        _deleteCapsuleView.backgroundColor = activeRed;
        _deleteCapsuleRim.frame = CGRectMake(0, capH - 2.0, capW, 2.0);
        _minusDiscView.center = CGPointMake(_committedFullSwipe ? 25.0 : capW * 0.5, capH * 0.5);
        _minusDiscView.transform = CGAffineTransformIdentity;
        return;
    }

    CGFloat t = MIN(1.0, MAX(0.0, (absOffset - 10.0) / 70.0));
    CGFloat eased = 1.0 - (1.0 - t) * (1.0 - t);
    CGFloat capW = 16.0 + 43.0 * eased;
    CGFloat capH = 16.0 + 30.0 * eased;
    _deleteCapsuleView.frame = CGRectMake((w - 40.5) - capW * 0.5, (self.bounds.size.height - capH) * 0.5, capW, capH);
    _deleteCapsuleView.layer.cornerRadius = capH * 0.5;
    _deleteCapsuleView.alpha = MIN(1.0, t * 1.35);
    _deleteCapsuleView.backgroundColor = [UIColor colorWithRed:(140.0 + 100.0 * eased) / 255.0
                                                         green:(24.0 + 32.0 * eased) / 255.0
                                                          blue:(40.0 + 40.0 * eased) / 255.0
                                                         alpha:1.0];
    _deleteCapsuleRim.frame = CGRectMake(0, capH - 2.0, capW, 2.0);
    _minusDiscView.center = CGPointMake(capW * 0.5, capH * 0.5);
    CGFloat discScale = 0.4 + 0.6 * eased;
    _minusDiscView.transform = CGAffineTransformMakeScale(discScale, discScale);
}

#pragma mark - Gestures (Swipe-to-Delete, Reorder, Tap, Context Menu)

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if (gestureRecognizer == _swipePan) {
        if (_isEditMode || _isHistory || _isDeleting) return NO;
        CGPoint vel = [_swipePan velocityInView:self];
        return fabs(vel.x) > fabs(vel.y) * 1.15;
    }
    if (gestureRecognizer == _reorderPan) {
        if (_isHistory || _isDeleting || _isSwipeParked) return NO;
        return YES;
    }
    return YES;
}

- (void)handleReorderPan:(UIPanGestureRecognizer *)pan {
    [self.delegate queueRowHandlePan:pan forRow:self];
}

- (void)handleSwipePan:(UIPanGestureRecognizer *)pan {
    if (_isDeleting || _isHistory) return;
    CGFloat w = MAX(320.0, self.bounds.size.width);
    CGFloat commitThreshold = -(w * kSwipeCommitRatio);
    __weak typeof(self) weakSelf = self;

    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            [self.delegate queueRowWillBeginSwipe:self];
            _panStartOffsetX = _swipeOffsetX;
            _committedFullSwipe = NO;
            break;
        }
        case UIGestureRecognizerStateChanged: {
            CGPoint trans = [pan translationInView:self];
            CGFloat rawX = MIN(0.0, _panStartOffsetX + trans.x);
            _swipeOffsetX = rawX;

            BOOL nowCommitted = (rawX <= commitThreshold);
            if (nowCommitted != _committedFullSwipe) {
                _committedFullSwipe = nowCommitted;
                UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
                [gen impactOccurred];
                [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s) return;
                    CGFloat x = s->_committedFullSwipe ? -w : s->_swipeOffsetX;
                    s->_rowContentView.frame = CGRectMake(x, 0, w, s.bounds.size.height);
                    [s layoutDeleteCapsule];
                } completion:nil];
            } else {
                if (!_committedFullSwipe) {
                    _rowContentView.frame = CGRectMake(_swipeOffsetX, 0, w, self.bounds.size.height);
                }
                [self layoutDeleteCapsule];
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGPoint vel = [pan velocityInView:self];
            if (_committedFullSwipe || (_swipeOffsetX < -165.0 && vel.x < -650.0)) {
                [self commitDeleteWithStretch:!_committedFullSwipe];
            } else if (_swipeOffsetX < -34.0 || vel.x < -220.0) {
                _isSwipeParked = YES;
                _committedFullSwipe = NO;
                _swipeOffsetX = kSwipeParkOffset;
                [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
                    __strong typeof(weakSelf) s = weakSelf;
                    if (!s) return;
                    s->_rowContentView.frame = CGRectMake(kSwipeParkOffset, 0, w, s.bounds.size.height);
                    [s layoutDeleteCapsule];
                } completion:^(BOOL finished) {
                    __strong typeof(weakSelf) s = weakSelf;
                    if (finished && s && s->_isSwipeParked && !s->_isDeleting) {
                        [UIView animateWithDuration:0.20 animations:^{
                            __strong typeof(weakSelf) inner = weakSelf;
                            if (inner) inner->_deleteCapsuleView.transform = CGAffineTransformMakeScale(0.97, 0.98);
                        }];
                    }
                }];
            } else {
                [self closeSwipeAnimated:YES];
            }
            break;
        }
        default:
            break;
    }
}

- (void)closeSwipeAnimated:(BOOL)animated {
    if (_isDeleting) return;
    _isSwipeParked = NO;
    _committedFullSwipe = NO;
    _swipeOffsetX = 0.0;
    _deleteCapsuleView.transform = CGAffineTransformIdentity;
    __weak typeof(self) weakSelf = self;
    void (^apply)(void) = ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_rowContentView.frame = CGRectMake(0, 0, s.bounds.size.width, s.bounds.size.height);
        [s layoutDeleteCapsule];
    };
    if (animated) {
        [UIView animateWithDuration:0.26 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)handleDeleteCapsuleTap:(__unused UITapGestureRecognizer *)tap {
    if (_isDeleting) return;
    [self commitDeleteWithStretch:YES];
}

- (void)commitDeleteWithStretch:(BOOL)needsStretch {
    if (_isDeleting) return;
    _isDeleting = YES;
    _isSwipeParked = NO;
    _deleteCapsuleView.transform = CGAffineTransformIdentity;
    CGFloat w = self.bounds.size.width;
    CGFloat h = self.bounds.size.height;
    __weak typeof(self) weakSelf = self;

    if (needsStretch) {
        _committedFullSwipe = YES;
        _swipeOffsetX = -w;
        [UIView animateWithDuration:0.135 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_rowContentView.frame = CGRectMake(-w - 20.0, 0, w, h);
            CGFloat capH = 46.0;
            CGFloat capY = (h - capH) * 0.5;
            CGFloat capW = w - 23.0;
            s->_deleteCapsuleView.frame = CGRectMake(12.0, capY, capW, capH);
            s->_deleteCapsuleView.layer.cornerRadius = capH * 0.5;
            s->_deleteCapsuleRim.frame = CGRectMake(0, capH - 2.0, capW, 2.0);
            s->_minusDiscView.center = CGPointMake(25.0, capH * 0.5);
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (s) [s.delegate queueRowDidCommitDelete:s];
        }];
    } else {
        [self.delegate queueRowDidCommitDelete:self];
    }
}

- (void)handleRowTap:(__unused UITapGestureRecognizer *)tap {
    if (_isDeleting) return;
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

- (UIContextMenuConfiguration *)contextMenuInteraction:(__unused UIContextMenuInteraction *)interaction configurationForMenuAtLocation:(__unused CGPoint)location {
    if (_isEditMode || _isSwipeParked || _isDeleting) return nil;
    id<NSCopying> identifier = self.item.key.length ? self.item.key : (self.item.uri.length ? self.item.uri : nil);
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:identifier previewProvider:^UIViewController * _Nullable{
        return [weakSelf.delegate queueRowPreviewControllerForRow:weakSelf];
    } actionProvider:^UIMenu * _Nullable(__unused NSArray<UIMenuElement *> * _Nonnull suggestedActions) {
        return [weakSelf.delegate queueRowContextMenuForRow:weakSelf];
    }];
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

// ============================================================================
// SGRQueuePreviewViewController: Apple Music Long-Press Track Preview Card
// ============================================================================

@interface SGRQueuePreviewViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) SGRQueueItem *item;
@property (nonatomic, strong) UIImage *artImage;
@property (nonatomic, copy) void (^tapHandler)(void);
@end

@implementation SGRQueuePreviewViewController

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
    CGFloat screenW = [UIScreen mainScreen].bounds.size.width;
    CGFloat maxCardW = MIN(343.0, screenW - 32.0);

    // Solid opaque #1C1C1E (Apple Music dark preview card surface) with 32pt concentric continuous corners
    self.view.backgroundColor = [UIColor colorWithRed:(28.0 / 255.0) green:(28.0 / 255.0) blue:(30.0 / 255.0) alpha:1.0];
    self.view.layer.cornerRadius = 32.0;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.clipsToBounds = YES;

    CGFloat artSide = 92.0;
    CGFloat textX = 16.0 + artSide + 16.5; // 124.5 pt matching Apple Music's 16.5-17pt art-to-text gap

    UIFont *titleFont = SGRQueueDisplayFont(17.0, UIFontWeightSemibold);
    NSString *rawTitle = self.item.title.length ? self.item.title : @"Track";

    UIFont *artistFont = SGRQueueFont(15.0, UIFontWeightRegular);
    UIFont *albumFont = SGRQueueFont(13.0, UIFontWeightRegular);
    UIColor *secondaryGray = [UIColor colorWithRed:(152.0 / 255.0) green:(152.0 / 255.0) blue:(159.0 / 255.0) alpha:1.0];
    NSString *artistText = self.item.artist ?: @"";
    NSString *albumText = self.item.albumTitle ?: @"";

    // Dynamic width calculation matching Apple Music 1:1:
    CGFloat titleMeasureW = ceil([rawTitle sizeWithAttributes:@{NSFontAttributeName: titleFont}].width);
    CGFloat artistMeasureW = artistText.length ? ceil([artistText sizeWithAttributes:@{NSFontAttributeName: artistFont}].width) : 0.0;
    CGFloat albumMeasureW = albumText.length ? ceil([albumText sizeWithAttributes:@{NSFontAttributeName: albumFont}].width) : 0.0;
    CGFloat maxSingleW = MAX(titleMeasureW, MAX(artistMeasureW, albumMeasureW));

    // Apple Music chevron: 12.5pt regular tertiary-gray disclosure glyph matching Apple Music 1:1
    UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:12.5 weight:UIImageSymbolWeightRegular];
    UIColor *chevColor = [UIColor colorWithRed:(235.0 / 255.0) green:(235.0 / 255.0) blue:(245.0 / 255.0) alpha:0.28];
    UIImage *chevImg = [[UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg] imageWithTintColor:chevColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    CGSize chevSize = chevImg ? chevImg.size : CGSizeMake(7.5, 12.5);
    CGFloat fixedRightPadding = 12.0 + chevSize.width + 16.0;
    CGFloat cardW = MAX(240.0, MIN(maxCardW, ceil(textX + maxSingleW + fixedRightPadding)));
    CGFloat textW = (cardW - fixedRightPadding) - textX;

    CGFloat titleSingleH = ceil(titleFont.lineHeight);
    CGFloat titleMaxH = ceil(titleFont.lineHeight * 2.0 + 2.0);
    CGFloat measuredTitleH = ceil([rawTitle boundingRectWithSize:CGSizeMake(textW, titleMaxH + 2.0)
                                                        options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                     attributes:@{NSFontAttributeName: titleFont}
                                                        context:nil].size.height);
    CGFloat titleH = MIN(titleMaxH, MAX(titleSingleH, measuredTitleH));

    CGFloat artistH = artistText.length ? ceil(artistFont.lineHeight) : 0.0;
    CGFloat albumSingleH = ceil(albumFont.lineHeight);
    CGFloat albumMaxH = ceil(albumFont.lineHeight * 2.0 + 2.0);
    CGFloat measuredAlbumH = albumText.length ? ceil([albumText boundingRectWithSize:CGSizeMake(textW, albumMaxH + 2.0)
                                                                             options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                                                          attributes:@{NSFontAttributeName: albumFont}
                                                                             context:nil].size.height) : 0.0;
    CGFloat albumH = albumText.length ? MIN(albumMaxH, MAX(albumSingleH, measuredAlbumH)) : 0.0;

    CGFloat gap1 = artistH > 0.0 ? 2.0 : 0.0;
    CGFloat gap2 = 0.0; // Natural descender/ascender spacing gives Apple Music's crisp 4.66pt ink gap
    CGFloat totalTextH = titleH + gap1 + artistH + gap2 + albumH;

    CGFloat cardH = MAX(124.0, totalTextH + 24.0);
    self.preferredContentSize = CGSizeMake(cardW, cardH);

    UIImageView *art = [[UIImageView alloc] initWithFrame:CGRectMake(16.0, round((cardH - artSide) * 0.5), artSide, artSide)];
    art.contentMode = UIViewContentModeScaleAspectFill;
    art.clipsToBounds = YES;
    art.layer.cornerRadius = 16.0;
    art.layer.cornerCurve = kCACornerCurveContinuous;
    art.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    art.userInteractionEnabled = NO;
    art.accessibilityElementsHidden = YES;
    art.image = self.artImage;
    if (!self.artImage && self.item.artworkURL) {
        __weak typeof(art) weakArt = art;
        SGRLoadQueueArtwork(self.item.artworkURL, ^(UIImage *loaded) {
            __strong typeof(weakArt) strongArt = weakArt;
            if (strongArt && loaded) strongArt.image = loaded;
        });
    }
    [self.view addSubview:art];

    // Delicate, subtle refractive rim over the artwork matching Apple Music:
    // Hairline stroke (1 physical pixel, 0.33-0.5pt) with soft specular sheen, eliminating thick opaque edges
    CGFloat screenScale = [UIScreen mainScreen].scale ?: 2.0;
    CGFloat strokeW = 1.0 / screenScale;
    CALayer *rimOverlay = [CALayer layer];
    rimOverlay.frame = art.frame;
    rimOverlay.cornerRadius = 16.0;
    rimOverlay.cornerCurve = kCACornerCurveContinuous;
    rimOverlay.masksToBounds = YES;

    CAGradientLayer *rimGrad = [CAGradientLayer layer];
    rimGrad.frame = art.bounds;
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
    CGRect rimRect = CGRectInset(art.bounds, strokeW * 0.5, strokeW * 0.5);
    rimMask.frame = rimGrad.bounds;
    rimMask.path = [UIBezierPath bezierPathWithRoundedRect:rimRect cornerRadius:MAX(0.0, 16.0 - strokeW * 0.5)].CGPath;
    rimGrad.mask = rimMask;

    [rimOverlay addSublayer:rimGrad];
    [self.view.layer addSublayer:rimOverlay];

    UIImageView *chev = [[UIImageView alloc] initWithImage:chevImg];
    chev.frame = CGRectMake(cardW - 16.0 - chevSize.width, round((cardH - chevSize.height) * 0.5), chevSize.width, chevSize.height);
    chev.contentMode = UIViewContentModeCenter;
    chev.userInteractionEnabled = NO;
    chev.accessibilityElementsHidden = YES;
    [self.view addSubview:chev];

    CGFloat textY = round((cardH - totalTextH) * 0.5);

    UILabel *titleLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, textY, textW, titleH)];
    titleLabel.text = rawTitle;
    titleLabel.font = titleFont;
    titleLabel.textColor = UIColor.whiteColor;
    titleLabel.numberOfLines = 2;
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    titleLabel.userInteractionEnabled = NO;
    titleLabel.accessibilityElementsHidden = YES;
    [self.view addSubview:titleLabel];

    if (artistH > 0.0) {
        UILabel *artistLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, textY + titleH + gap1, textW, artistH)];
        artistLabel.text = artistText;
        artistLabel.font = artistFont;
        artistLabel.textColor = secondaryGray;
        artistLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        artistLabel.userInteractionEnabled = NO;
        artistLabel.accessibilityElementsHidden = YES;
        [self.view addSubview:artistLabel];
    }

    if (albumH > 0.0) {
        UILabel *albumLabel = [[UILabel alloc] initWithFrame:CGRectMake(textX, textY + titleH + gap1 + artistH + gap2, textW, albumH)];
        albumLabel.text = albumText;
        albumLabel.font = albumFont;
        albumLabel.textColor = secondaryGray;
        albumLabel.numberOfLines = 2;
        albumLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        albumLabel.userInteractionEnabled = NO;
        albumLabel.accessibilityElementsHidden = YES;
        [self.view addSubview:albumLabel];
    }

    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = [NSString stringWithFormat:@"%@, %@, %@", rawTitle, artistText, albumText];
    self.view.accessibilityHint = @"Double tap to view album";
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

// ============================================================================
// SGRQueueView: Main Inline Apple Music Queue View
// ============================================================================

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

    // Cached Pill Render Size & Refresh Timer
    CGSize _lastPillRenderSize;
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
    [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
    return self;
}

- (void)dealloc {
    [self stopPillRefreshTimer];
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
        [strongSelf updatePlaybackPillsWithState:SGPlayerState()];
    }];
    _pillRefreshTimer.tolerance = 0.1;
}

- (void)stopPillRefreshTimer {
    [_pillRefreshTimer invalidate];
    _pillRefreshTimer = nil;
}

- (void)refreshActivePillSlotsCache {
    BOOL includeOuter = _landscapeMode || SGRPlayerHideOuterControlsEnabled();
    NSMutableArray<NSNumber *> *kinds = [NSMutableArray arrayWithCapacity:kSGRQueueMaxPills];
    if (_isPodcastMode) {
        if (SGRPlayerQueueShowPodcastButtons() && includeOuter) {
            [kinds addObject:@(SGRQueuePillSleepTimer)];
            [kinds addObject:@(SGRQueuePillSpeedPitch)];
        }
    } else {
        if (SGRPlayerQueueShowMusicButtons()) {
            if (includeOuter) {
                [kinds addObject:@(SGRQueuePillShuffle)];
                [kinds addObject:@(SGRQueuePillRepeat)];
            }
            NSArray<NSString *> *activeButtons = SGRQueueActiveMusicButtonIDs();
            for (NSString *btnID in activeButtons) {
                if ([btnID isEqualToString:SGRQueueButtonAutoplay]) {
                    [kinds addObject:@(SGRQueuePillAutoplay)];
                } else if ([btnID isEqualToString:SGRQueueButtonAutoMix]) {
                    [kinds addObject:@(SGRQueuePillTransitions)];
                } else if ([btnID isEqualToString:SGRQueueButtonSpeedPitch]) {
                    [kinds addObject:@(SGRQueuePillSpeedPitch)];
                } else if ([btnID isEqualToString:SGRQueueButtonSongDNA]) {
                    [kinds addObject:@(SGRQueuePillSongDNA)];
                }
            }
        }
    }
    _cachedActivePillKinds = [kinds copy];
}

static CGFloat SGRQueueComputePillWidth(CGFloat containerWidth, CGFloat sideMargin, NSUInteger count, CGFloat *outGap) {
    CGFloat gap = 12.0;
    if (count == 5) gap = 10.0;
    else if (count >= 6) gap = 8.0;
    if (outGap) *outGap = gap;
    NSUInteger safeCount = MAX((NSUInteger)1, count);
    return floor(((containerWidth - sideMargin * 2.0 - gap * (safeCount - 1)) / (CGFloat)safeCount) * 4.0) * 0.25;
}

- (void)handlePillsChanged:(__unused NSNotification *)note {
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
        BOOL prevHasAuto = NO;
        for (SGRQueueItem *it in _futureItems) { if (it.isAutoplay) { prevHasAuto = YES; break; } }
        BOOL nextHasAuto = NO;
        for (SGRQueueItem *it in session.continuePlayingItems) { if (it.isAutoplay) { nextHasAuto = YES; break; } }
        BOOL becameAutoplayPopulated = (sameNowPlaying &&
                                        autoplayOn &&
                                        _lastRenderedAutoplayOn &&
                                        !prevHasAuto &&
                                        nextHasAuto &&
                                        (_futureItems.count == 0 || session.continuePlayingItems.count > _futureItems.count));
        if (becameAutoplayPopulated) {
            [self performAutoplayToggleTransitionToEnabled:YES];
            return;
        }
        NSUInteger prevSplit = [self autoplaySplitIndexInItems:_futureItems];
        NSUInteger nextSplit = [self autoplaySplitIndexInItems:session.continuePlayingItems];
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

    _historyTitleLabel = [self createSectionTitleLabelWithText:@"History"];
    [_historyHeaderView addSubview:_historyTitleLabel];

    _historyClearButton = [self createSectionClearButtonWithAction:@selector(handleClearHistoryTap)];
    _historyClearButton.accessibilityLabel = @"Clear History";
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
    _npDislikeButton.accessibilityLabel = @"Hide this song";
    [_npDislikeButton addTarget:self action:@selector(handleNowPlayingDislikeTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npDislikeButton];

    _npStarButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npStarButton.backgroundColor = UIColor.clearColor;
    [_npStarButton addTarget:self action:@selector(handleNowPlayingStarTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npStarButton];

    _npMoreButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npMoreButton.backgroundColor = UIColor.clearColor;
    _npMoreButton.accessibilityLabel = @"More options";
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
    _addSongsRowControl.accessibilityLabel = @"Add Songs to Queue";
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
    _addSongsLabel.text = @"Add Songs to Queue";
    [_addSongsRowControl addSubview:_addSongsLabel];

    _userQueueHeaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _userQueueHeaderView.backgroundColor = UIColor.clearColor;
    _userQueueHeaderView.hidden = YES;
    [_scrollView addSubview:_userQueueHeaderView];

    _userQueueTitleLabel = [self createSectionTitleLabelWithText:@"Queue"];
    [_userQueueHeaderView addSubview:_userQueueTitleLabel];

    _userQueueClearButton = [self createSectionClearButtonWithAction:@selector(handleClearUserQueueTap)];
    _userQueueClearButton.accessibilityLabel = @"Clear Queue";
    _userQueueClearButton.hidden = YES;
    [_userQueueHeaderView addSubview:_userQueueClearButton];

    _userQueueEditButton = [self createSectionEditButtonWithAction:@selector(handleToggleEditModeTap)];
    _userQueueEditButton.accessibilityLabel = @"Edit Queue";
    [_userQueueHeaderView addSubview:_userQueueEditButton];

    _userQueueDoneButton = [self createSectionDoneButtonWithAction:@selector(handleExitEditModeTap)];
    _userQueueDoneButton.accessibilityLabel = @"Done";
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

    _autoplaySubheaderTitleLabel = [self createSectionTitleLabelWithText:@"AutoPlay"];
    _autoplaySubheaderTitleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    _autoplaySubheaderTitleLabel.textColor = UIColor.whiteColor;
    [_autoplaySubheaderView addSubview:_autoplaySubheaderTitleLabel];

    _autoplaySubheaderSubtitleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _autoplaySubheaderSubtitleLabel.font = SGRQueueFont(13.5, UIFontWeightRegular);
    _autoplaySubheaderSubtitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _autoplaySubheaderSubtitleLabel.layer.compositingFilter = @"plusL";
    _autoplaySubheaderSubtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _autoplaySubheaderSubtitleLabel.text = @"Similar music will keep playing";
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

    _continueTitleLabel = [self createSectionTitleLabelWithText:@"Continue Playing"];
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
    _continueClearButton.accessibilityLabel = @"Clear Queue";
    _continueClearButton.hidden = YES;
    [_continueHeaderView addSubview:_continueClearButton];

    _continueEditButton = [self createSectionEditButtonWithAction:@selector(handleToggleEditModeTap)];
    _continueEditButton.accessibilityLabel = @"Edit Queue";
    [_continueHeaderView addSubview:_continueEditButton];

    _continueDoneButton = [self createSectionDoneButtonWithAction:@selector(handleExitEditModeTap)];
    _continueDoneButton.accessibilityLabel = @"Done";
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
    NSMutableAttributedString *promptStr = [[NSMutableAttributedString alloc] initWithString:@"To keep music playing, turn on\n"
                                                                                  attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}];
    UIImageSymbolConfiguration *infCfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightBold];
    UIImage *infImg = [[UIImage systemImageNamed:@"infinity" withConfiguration:infCfg] imageWithTintColor:promptColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    if (infImg) {
        NSTextAttachment *att = [[NSTextAttachment alloc] init];
        att.image = infImg;
        att.bounds = CGRectMake(0, -1.0, infImg.size.width, infImg.size.height);
        [promptStr appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    }
    [promptStr appendAttributedString:[[NSAttributedString alloc] initWithString:@" AutoPlay."
                                                                      attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}]];
    _emptyPromptAutoplayOffText = [promptStr copy];
    _emptyPromptAutoplayOnText = [[NSAttributedString alloc] initWithString:@"There\u2019s no music in the queue."
                                                                 attributes:@{NSFontAttributeName: promptFont, NSForegroundColorAttributeName: promptColor}];
    NSMutableParagraphStyle *podTitlePara = [[NSMutableParagraphStyle alloc] init];
    podTitlePara.alignment = NSTextAlignmentCenter;
    podTitlePara.paragraphSpacing = 5.0;
    NSMutableParagraphStyle *podSubPara = [[NSMutableParagraphStyle alloc] init];
    podSubPara.alignment = NSTextAlignmentCenter;
    podSubPara.lineSpacing = 1.5;
    NSMutableAttributedString *podStr = [[NSMutableAttributedString alloc] initWithString:@"Your Queue is Empty\n"
                                                                               attributes:@{
        NSFontAttributeName: SGRQueueFont(20.0, UIFontWeightSemibold),
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSParagraphStyleAttributeName: podTitlePara
    }];
    [podStr appendAttributedString:[[NSAttributedString alloc] initWithString:@"Episodes you add to the\nqueue will appear here."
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
    _editMoveUpButton = [self createEditToolbarPillWithTitle:@"Move up"
                                                      symbol:@"arrow.up"
                                                   tintColor:UIColor.whiteColor
                                                      action:@selector(handleEditBatchMoveUpTap)
                                                  outContent:&moveContent];
    _editMoveUpContent = moveContent;
    [_editToolbarView addSubview:_editMoveUpButton];

    UIView *removeContent = nil;
    _editRemoveButton = [self createEditToolbarPillWithTitle:@"Remove"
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
    UIView *backdrop = nil;
    if (SGRReduceTransparency()) {
        backdrop = [[UIView alloc] initWithFrame:CGRectZero];
        backdrop.backgroundColor = [UIColor colorWithRed:(36.0 / 255.0) green:(36.0 / 255.0) blue:(38.0 / 255.0) alpha:1.0];
    } else {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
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
    [btn addSubview:backdrop];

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

- (UIButton *)createSectionClearButtonWithAction:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    [btn setTitle:@"Clear" forState:UIControlStateNormal];
    btn.titleLabel.font = SGRQueueFont(17.0, UIFontWeightRegular);
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.65] forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateHighlighted];
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    btn.layer.compositingFilter = @"plusL";
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIButton *)createSectionEditButtonWithAction:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    [btn setTitle:@"Edit" forState:UIControlStateNormal];
    btn.titleLabel.font = SGRQueueFont(17.0, UIFontWeightRegular);
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.65] forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.35] forState:UIControlStateHighlighted];
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    btn.layer.compositingFilter = @"plusL";
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIButton *)createSectionDoneButtonWithAction:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    [btn setTitle:@"Done" forState:UIControlStateNormal];
    btn.titleLabel.font = SGRQueueFont(17.0, UIFontWeightSemibold);
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.5] forState:UIControlStateHighlighted];
    btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    btn.layer.compositingFilter = @"plusL";
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (UIButton *)createNextDJSetButton {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.accessibilityIdentifier = @"vitrine-dj-new-segment";
    btn.accessibilityLabel = @"Next DJ Set";
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    btn.layer.cornerRadius = 15.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.clipsToBounds = YES;
    btn.titleLabel.font = SGRQueueFont(13.0, UIFontWeightBold);
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [btn setTitle:@" Next DJ Set" forState:UIControlStateNormal];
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
    [btn setTitle:@" Changing…" forState:UIControlStateNormal];
    btn.enabled = NO;
    SGRPlayerTriggerDJ();
    __weak UIButton *weakBtn = btn;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        UIButton *strongBtn = weakBtn;
        if (!strongBtn) return;
        [strongBtn setTitle:@" Next DJ Set" forState:UIControlStateNormal];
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
        _userQueueTitleLabel.text = @"Queue";
        [self updateContinueHeaderContent];
        return;
    }

    BOOL hasUserQueue = (_userQueueItems.count > 0);
    NSAttributedString *countAttr = nil;
    if (_selectedItemKeys.count > 0) {
        NSMutableAttributedString *titleAttr = [[NSMutableAttributedString alloc] initWithString:@"Edit Queue " attributes:@{
            NSFontAttributeName: SGRQueueFont(17.0, UIFontWeightSemibold),
            NSForegroundColorAttributeName: UIColor.whiteColor,
        }];
        NSString *countStr = [NSString stringWithFormat:@"(%lu)", (unsigned long)_selectedItemKeys.count];
        [titleAttr appendAttributedString:[[NSAttributedString alloc] initWithString:countStr attributes:@{
            NSFontAttributeName: SGRQueueFont(17.0, UIFontWeightBold),
            NSForegroundColorAttributeName: SGRPlayerCurrentAccent(),
        }]];
        countAttr = titleAttr;
    }

    if (countAttr) {
        _userQueueTitleLabel.attributedText = countAttr;
    } else {
        _userQueueTitleLabel.attributedText = nil;
        _userQueueTitleLabel.text = @"Edit Queue";
    }

    if (!hasUserQueue) {
        if (countAttr) {
            _continueTitleLabel.attributedText = countAttr;
        } else {
            _continueTitleLabel.attributedText = nil;
            _continueTitleLabel.text = @"Edit Queue";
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
        for (SGRQueueRowView *row in s->_userQueueRowViews) {
            row.isEditMode = editMode;
            row.isSelectedForEdit = [s->_selectedItemKeys containsObject:row.item.key];
            if (!editMode) {
                row.alpha = 1.0;
                row.transform = CGAffineTransformIdentity;
            }
            [row setNeedsLayout];
            [row layoutIfNeeded];
        }
        for (SGRQueueRowView *row in s->_queueRowViews) {
            row.isEditMode = editMode;
            row.isSelectedForEdit = [s->_selectedItemKeys containsObject:row.item.key];
            if (!editMode) {
                row.alpha = 1.0;
                row.transform = CGAffineTransformIdentity;
            }
            [row setNeedsLayout];
            [row layoutIfNeeded];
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

    NSMutableArray<SGRQueueItem *> *keptUQItems = [NSMutableArray arrayWithCapacity:_userQueueItems.count];
    NSMutableArray<SGRQueueRowView *> *keptUQViews = [NSMutableArray arrayWithCapacity:_userQueueRowViews.count];
    for (NSUInteger i = 0; i < _userQueueRowViews.count; i++) {
        SGRQueueRowView *row = _userQueueRowViews[i];
        NSString *key = row.item.key ?: @"";
        if ([keysToDelete containsObject:key]) {
            [_userQueueRowsByKey removeObjectForKey:key];
            [row prepareForDeletionAnimation];
            [row.superview sendSubviewToBack:row];
            [dyingRows addObject:row];
        } else {
            if (i < _userQueueItems.count) [keptUQItems addObject:_userQueueItems[i]];
            [keptUQViews addObject:row];
        }
    }

    NSMutableArray<SGRQueueItem *> *keptCPItems = [NSMutableArray arrayWithCapacity:_futureItems.count];
    NSMutableArray<SGRQueueRowView *> *keptCPViews = [NSMutableArray arrayWithCapacity:_queueRowViews.count];
    for (NSUInteger i = 0; i < _queueRowViews.count; i++) {
        SGRQueueRowView *row = _queueRowViews[i];
        NSString *key = row.item.key ?: @"";
        if ([keysToDelete containsObject:key]) {
            [_queueRowsByKey removeObjectForKey:key];
            [row prepareForDeletionAnimation];
            [row.superview sendSubviewToBack:row];
            [dyingRows addObject:row];
        } else {
            if (i < _futureItems.count) [keptCPItems addObject:_futureItems[i]];
            [keptCPViews addObject:row];
        }
    }

    if (dyingRows.count == 0) {
        [self setEditMode:NO animated:YES];
        return;
    }

    _activeDeleteAnimations++;
    [_dyingRemoveRows addObjectsFromArray:dyingRows];
    [_userQueueItems setArray:keptUQItems];
    [_userQueueRowViews setArray:keptUQViews];
    [_futureItems setArray:keptCPItems];
    [_queueRowViews setArray:keptCPViews];

    for (NSUInteger i = 0; i < _userQueueRowViews.count; i++) {
        _userQueueRowViews[i].rowIndex = (NSInteger)i;
    }
    for (NSUInteger i = 0; i < _queueRowViews.count; i++) {
        _queueRowViews[i].rowIndex = (NSInteger)i;
    }

    [[SGRQueueSession shared] deleteItemsWithKeys:keysToDelete];
    _lastStateFingerprint = [self fingerprintForSession:[SGRQueueSession shared]];

    _isEditMode = NO;
    [_selectedItemKeys removeAllObjects];
    for (SGRQueueRowView *row in _userQueueRowViews) {
        row.isEditMode = NO;
        row.isSelectedForEdit = NO;
    }
    for (SGRQueueRowView *row in _queueRowViews) {
        row.isEditMode = NO;
        row.isSelectedForEdit = NO;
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
        [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
        [self placeEmptyQueuePromptForWidth:w];
        _emptyQueuePromptLabel.alpha = 0.0;
        _emptyQueuePromptLabel.hidden = NO;
    } else if (!hasUserQueue && hasContinue) {
        if (uqBecameEmpty) {
            CGFloat fadeH = [self sectionTopFadeHeight];
            CGFloat contHdrH = [self continueSectionHeaderHeight];
            CGFloat targetHdrTop = [self firstSectionHeaderNaturalDocY];
            CGFloat targetRowsTop = targetHdrTop + contHdrH - fadeH;
            CGRect curClip = _queueRowsClipView.frame;
            CGFloat slideDelta = MAX(0.0, curClip.origin.y - targetRowsTop);
            _queueRowsClipView.frame = CGRectMake(curClip.origin.x, curClip.origin.y, curClip.size.width, curClip.size.height + slideDelta);
            [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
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
        s->_activeDeleteAnimations = MAX(0, s->_activeDeleteAnimations - 1);
        if (s->_activeDeleteAnimations == 0) {
            s->_userQueueHeaderView.alpha = 1.0;
            s->_userQueueRowsClipView.alpha = 1.0;
            s->_continueHeaderView.alpha = 1.0;
            s->_queueRowsClipView.alpha = 1.0;
            s->_continueSubtitleLabel.alpha = 1.0;
            [s layoutAutoplaySubheaderForWidth:s.bounds.size.width splitIndex:[s currentAutoplaySplitIndex]];
            if (!s->_isEditMode) {
                s->_editToolbarView.hidden = YES;
                s->_editToolbarView.transform = CGAffineTransformIdentity;
            }
            [s syncFromSessionAnimatedReorder:NO forceRebuild:NO];
            [s setNeedsLayout];
            [s layoutIfNeeded];
        }
    }];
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
    [pill addTarget:self action:@selector(handlePillTap:) forControlEvents:UIControlEventTouchUpInside];
    [pill addTarget:self action:@selector(handlePillTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [pill addTarget:self action:@selector(handlePillTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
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

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) {
        if (_isEditMode) [self setEditMode:NO animated:NO];
        [self resetAutoplayToggleAnimationState];
        [self dismissActiveClearAlertAnimated:NO];
        if (_draggingRow || _dragSnapshotView) {
            _draggingRow.alpha = 1.0;
            _draggingRow = nil;
            [_dragSnapshotView removeFromSuperview];
            _dragSnapshotView = nil;
            _scrollView.panGestureRecognizer.enabled = YES;
        }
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
    NSArray<NSString *> *activeButtons = SGRQueueActiveMusicButtonIDs();
    NSString *btnString = [activeButtons componentsJoinedByString:@","];
    NSMutableString *fp = [NSMutableString stringWithFormat:@"NP:%@|%@|M:%lu|P:%d|H:%lu|Q:%lu|N:%lu|S:%d|A:%d|HM:%ld|SS:%d|PB:%d%d%d|MB:%d|PBOT:%d|AT:%d|BTNS:%@|",
                           np.uri ?: @"", np.title ?: @"", (unsigned long)session.metadataRevision,
                           podcastMode ? 1 : 0, (unsigned long)hist.count, (unsigned long)uq.count, (unsigned long)next.count,
                           session.isShuffling ? 1 : 0, SGFlag(SGRKeyQueueAutoplay, YES) ? 1 : 0,
                           (long)SGRPlayerQueueHistoryMode(), SGRPlayerQueueSeparateSections() ? 1 : 0,
                           SGRPlayerHideOuterControlsEnabled() ? 1 : 0,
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
    UIColor *tint = isSaved ? SGRPlayerCurrentAccent() : UIColor.whiteColor;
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
    UIColor *curAccent = isSaved ? SGRPlayerCurrentAccent() : nil;
    CGFloat r = 0, g = 0, b = 0, a = 0;
    if (curAccent) [curAccent getRed:&r green:&g blue:&b alpha:&a];
    NSString *stateKey = [NSString stringWithFormat:@"%@|%d|%d|%d|%d|%.2f,%.2f,%.2f|%@",
                          uri, isSaved ? 1 : 0, SGRPlainCheckOn() ? 1 : 0, nextDislikeHidden ? 1 : 0,
                          banSelected ? 1 : 0, r, g, b, banLabel];
    if ([_lastNPSaveDislikeKey isEqualToString:stateKey]) return;
    _lastNPSaveDislikeKey = [stateKey copy];

    [_npStarButton setImage:SGRNowPlayingSaveImage(isSaved) forState:UIControlStateNormal];
    _npStarButton.hidden = (uri.length == 0);
    _npStarButton.accessibilityLabel = isSaved ? @"Remove from Your Library" : @"Add to Your Library";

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
            BOOL changed = !CGRectEqualToRect(_npTitleLabel.frame, m.titleFrame)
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
    if (_isEditMode) return;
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
    _continueTitleLabel.text = separateSections ? @"Continue Playing" : @"Queue";

    if (!separateSections) {
        _continueSubtitleLabel.text = @"";
        _continueSubtitleLabel.hidden = YES;
    } else if (isAutoplaySection) {
        _continueSubtitleLabel.text = @"AutoPlaying similar music";
    } else {
        _continueSubtitleLabel.text = [SGRQueueSession shared].contextSubtitle ?: @"";
    }
}

- (void)updateNowPlayingCardWithItem:(SGRQueueItem *)item subtitle:(NSString *)subtitle {
    NSString *titleText = item.title.length ? item.title : @"Not Playing";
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
        if (row) {
            [_queueRowsByKey removeObjectForKey:it.key];
            row.sideMargin = [self sideMargin];
            row.isUserQueue = NO;
            row.isEditMode = _isEditMode;
            row.isSelectedForEdit = [_selectedItemKeys containsObject:it.key];
            [row configureWithItem:it isHistory:NO rowIndex:(NSInteger)i];
            if (!animateKept) {
                row.frame = targetFrame;
                row.alpha = 1.0;
            }
        } else {
            row = [[SGRQueueRowView alloc] initWithFrame:targetFrame];
            row.delegate = self;
            row.sideMargin = [self sideMargin];
            row.isUserQueue = NO;
            row.isEditMode = _isEditMode;
            row.isSelectedForEdit = [_selectedItemKeys containsObject:it.key];
            [row configureWithItem:it isHistory:NO rowIndex:(NSInteger)i];
            if (hideInserted) {
                row.alpha = 0.0;
            }
            anyInserted = YES;
            [_queueRowsContainerView addSubview:row];
        }
        nextQueueMap[it.key] = row;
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
        accessLabel = @"Your Queue is Empty. Episodes you add to the queue will appear here.";
    } else {
        BOOL showOffTip = (!autoplayOn && SGRPlayerQueueShowAutoplayTipEnabled());
        mode = showOffTip ? 0 : 1;
        target = showOffTip ? _emptyPromptAutoplayOffText : _emptyPromptAutoplayOnText;
        accessLabel = showOffTip
            ? @"To keep music playing, turn on AutoPlay."
            : @"There\u2019s no music in the queue.";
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
    _continueHeaderView.alpha = 1.0;
    _queueRowsClipView.alpha = 1.0;
    _autoplaySubheaderView.alpha = 1.0;
    _emptyQueuePromptLabel.alpha = 1.0;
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
        CGFloat portraitCenterY = (viewportH > topY + h + 24.0)
            ? (topY + (viewportH - topY) * 0.44)
            : (topY + 95.0);
        _emptyQueuePromptLabel.center = CGPointMake(w * 0.5, _landscapeMode ? 185.0 : portraitCenterY);
        return;
    }
    _emptyQueuePromptLabel.bounds = CGRectMake(0.0, 0.0, 300.0, 56.0);
    _emptyQueuePromptLabel.center = CGPointMake(w * 0.5, _landscapeMode ? 185.0 : (topY + 95.0));
}

- (CGFloat)historyHeaderPinOffset {
    return _landscapeMode ? 14.0 : kPortraitHistoryHeaderPinOffset;
}

- (CAGradientLayer *)createSectionTopFadeMask {
    CAGradientLayer *mask = [CAGradientLayer layer];
    mask.startPoint = CGPointMake(0.5, 0.0);
    mask.endPoint = CGPointMake(0.5, 1.0);
    mask.colors = @[
        (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor
    ];
    return mask;
}

- (CGFloat)sectionTopFadeHeight {
    return _landscapeMode ? 6.5 : 8.0;
}

- (void)updateTopFadeMask:(CAGradientLayer *)mask forBounds:(CGRect)bounds fadeHeight:(CGFloat)fadeH {
    if (!mask) return;
    CGFloat h = bounds.size.height;
    if (h <= 0.5) {
        mask.frame = bounds;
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
    if (isOff) {
        mask.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor
        ];
        mask.locations = @[@0.0, @1.0];
    } else {
        mask.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor
        ];
        mask.locations = @[@0.0, @(fade * 0.30), @(fade * 0.65), @(fade), @1.0];
    }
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
    _npArtShadow.hidden = _landscapeMode;
    _npArtShadow.frame = _npArtView.frame;
    _npDetailsView.bounds = CGRectMake(0.0, 0.0, w, 72.0);
    _npDetailsView.center = CGPointMake(w * 0.5, 36.0);

    SGRPlayerInfoLayoutMetrics infoMetrics = {0};
    UIFont *liveTitleFont = nil, *liveSubtitleFont = nil;
    UIColor *liveTitleColor = nil, *liveSubtitleColor = nil;
    if (!_landscapeMode) {
        SGRPlayerReadInfoLayoutMetrics(&infoMetrics, &liveTitleFont, &liveTitleColor, &liveSubtitleFont, &liveSubtitleColor);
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
    _continueContextControl.userInteractionEnabled = (!_isEditMode && !isAutoplayHeader && [_continueSubtitleLabel.text hasPrefix:@"From "]);
    _continueContextControl.accessibilityTraits = UIAccessibilityTraitButton;
    _continueContextControl.accessibilityLabel = _continueSubtitleLabel.text.length ? [NSString stringWithFormat:@"Continue Playing, %@", _continueSubtitleLabel.text] : @"Continue Playing";
    if (!_activeAutoplayToggleAnimation && _activeDeleteAnimations == 0) {
        _continueSubtitleLabel.hidden = !separateSections || (_isEditMode && !hasUserQueue) || (!hasContinue || queueEmpty);
    }

    if (hasContinue) {
        _continueDoneButton.frame = CGRectMake(rightMargin - doneW, -8.33, doneW, 44.0);
    }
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

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _bottomFadeMask.frame = _viewportClipView.bounds;
    CGFloat fadeH    = _landscapeMode ? 44.0 : 38.0;
    CGFloat locStart = MAX(0.0, MIN(1.0, (viewportH - fadeH) / viewportH));
    CGFloat locMid   = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.52) / viewportH));
    CGFloat locEnd   = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.18) / viewportH));
    _bottomFadeMask.locations = @[@0.0, @(locStart), @(locMid), @(locEnd), @1.0];
    [CATransaction commit];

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

- (CGFloat)pillsBarTopDocY {
    return kContinueHeaderDocY;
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
    if (!sub.length || ![sub hasPrefix:@"From "]) return NO;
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
    CGFloat npClipBottomDocY = MIN(kNowPlayingDocY + kNowPlayingHeight, topPinnedBoundary);
    CGFloat npClipH = MAX(0.0, npClipBottomDocY - npClipTopDocY);
    _nowPlayingClipView.frame = CGRectMake(0.0, npClipTopDocY, w, npClipH);
    _nowPlayingClipView.hidden = (npClipH <= 0.5);
    _nowPlayingCard.frame = CGRectMake(0.0, kNowPlayingDocY - npClipTopDocY, w, kNowPlayingHeight);
    BOOL needsNPClip = (scrollY > 0.5 || npClipBottomDocY < kNowPlayingDocY + kNowPlayingHeight - 0.5);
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
    if (state && [state respondsToSelector:@selector(options)]) {
        SPTPlayerOptions *opts = state.options;
        if (opts) {
            repeatTrack = opts.repeatingTrack;
            repeatContext = opts.repeatingContext;
        }
    }

    __weak typeof(self) weakSelf = self;
    for (NSUInteger slot = 0; slot < _cachedActivePillKinds.count; slot++) {
        UIButton *pill = _pillButtons[slot];
        SGRQueuePillKind kind = [self effectivePillKindForSlot:slot];
        switch (kind) {
            case SGRQueuePillShuffle:
                [self stylePill:pill active:shuffling symbol:@"shuffle" text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Shuffle";
                pill.accessibilityValue = shuffling ? @"On" : @"Off";
                break;
            case SGRQueuePillRepeat:
                [self stylePill:pill active:(repeatTrack || repeatContext) symbol:(repeatTrack ? @"repeat.1" : @"repeat") text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Repeat";
                pill.accessibilityValue = repeatTrack ? @"Repeat One" : (repeatContext ? @"Repeat All" : @"Off");
                break;
            case SGRQueuePillAutoplay:
                [self stylePill:pill active:SGFlag(SGRKeyQueueAutoplay, YES) symbol:@"infinity" text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Autoplay";
                pill.accessibilityValue = SGFlag(SGRKeyQueueAutoplay, YES) ? @"On" : @"Off";
                break;
            case SGRQueuePillTransitions: {
                SGTransitionSettings ts = {0};
                BOOL transActive = SGTransitionSettingsRead(&ts) ? (ts.automix || ts.crossfade) : SGFlag(SGKeyAutoMix, NO);
                [self stylePill:pill active:transActive symbol:nil text:nil isTransitions:YES isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Transitions";
                pill.accessibilityValue = transActive ? @"On" : @"Off";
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
                pill.accessibilityLabel = @"Sleep Timer";
                pill.accessibilityValue = sleepSummary.length ? sleepSummary : (timerActive ? @"On" : @"Off");
                if (timerActive) [self updatePillTimerForVisibility];
                break;
            }
            case SGRQueuePillSpeedPitch: {
                if (_isPodcastMode) {
                    double speed = 1.0;
                    if (state && [state respondsToSelector:@selector(playbackSpeed)] && state.playbackSpeed > 0.01) {
                        speed = state.playbackSpeed;
                    } else if (SGPlayerState() && [SGPlayerState() respondsToSelector:@selector(playbackSpeed)] && SGPlayerState().playbackSpeed > 0.01) {
                        speed = SGPlayerState().playbackSpeed;
                    }
                    NSString *speedText = (fabs(speed - round(speed)) < 0.05)
                        ? [NSString stringWithFormat:@"%.0fx", speed]
                        : [NSString stringWithFormat:@"%.1fx", speed];
                    BOOL spActive = fabs(speed - 1.0) >= 0.05;
                    [self stylePill:pill active:spActive symbol:nil text:speedText isTransitions:NO isSongDNA:NO];
                    pill.showsMenuAsPrimaryAction = NO;
                    pill.menu = nil;
                    pill.accessibilityLabel = @"Playback speed";
                    pill.accessibilityValue = speedText;
                    break;
                }
                BOOL spActive = (SGPlayerSpeedAllowed() && fabs(SGPlayerSpeed() - 1.0) >= 0.01) ||
                                (SGPlayerPitchAvailable() && SGPlayerPitch() != 0) ||
                                (SGPlayerReverb() > 0);
                [self stylePill:pill active:spActive symbol:@"slider.horizontal.3" text:nil isTransitions:NO isSongDNA:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Speed and pitch";
                pill.accessibilityValue = spActive ? @"Active" : @"Normal";
                break;
            }
            case SGRQueuePillSongDNA:
                [self stylePill:pill active:NO symbol:nil text:nil isTransitions:NO isSongDNA:YES];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"SongDNA";
                pill.accessibilityValue = @"Show breakdown";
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
                if (!pill.window) break;
                [UIView performWithoutAnimation:^{ pill.transform = CGAffineTransformIdentity; }];
                if (SGBelowiOS26()) {
                    UIViewController *panel = SGPlayerSpeedPitchPanelController();
                    if (SGRDropdownPresentContent(pill, panel, panel.preferredContentSize)) break;
                }
                SGPlayerShowSpeedPitchPanel(pill);
            }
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
    for (NSUInteger slot = 0; slot < kSGRQueueMaxPills; slot++) {
        if ([self effectivePillKindForSlot:slot] == SGRQueuePillAutoplay) {
            UIButton *pill = _pillButtons[slot];
            __weak typeof(self) weakSelf = self;
            [UIView transitionWithView:pill
                              duration:0.18
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                            animations:^{
                [weakSelf updatePlaybackPillsWithState:state];
            } completion:nil];
            return;
        }
    }
    [self updatePlaybackPillsWithState:state];
}

- (void)applySessionModelAndStaticRows:(SGRQueueSession *)session width:(CGFloat)w {
    _currentItem = session.nowPlayingItem;
    [_historyItems setArray:session.historyItems];
    [_userQueueItems setArray:session.userQueuedItems];
    [_futureItems setArray:session.continuePlayingItems];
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
    _continueHeaderView.alpha = 1.0;
    BOOL hasFuture = (_futureItems.count > 0);
    BOOL isNowEmpty = (_userQueueItems.count == 0 && !hasFuture);
    _continueHeaderView.hidden = !hasFuture;
    _queueRowsClipView.hidden = !hasFuture;
    [self layoutAutoplaySubheaderForWidth:self.bounds.size.width splitIndex:[self currentAutoplaySplitIndex]];
    _emptyQueuePromptLabel.alpha = 1.0;
    _emptyQueuePromptLabel.hidden = !isNowEmpty;
    [self setNeedsLayout];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
}

- (void)animateAutoplayRevealFromEmptyWithWidth:(CGFloat)w
                                continueHdrDocY:(CGFloat)contHdrDocY
                                  continueHdrH:(CGFloat)continueHdrH
                                      wasEmpty:(BOOL)wasEmpty
                                    generation:(NSUInteger)gen {
    _queueRowsClipView.hidden = NO;
    _queueRowsClipView.alpha = 1.0;

    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
    _continueHeaderView.clipsToBounds = YES;
    _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, 0.0);
    _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY);
    _continueHeaderView.alpha = 0.0;

    __weak typeof(self) weakSelf = self;
    if (wasEmpty) {
        [self placeEmptyQueuePromptForWidth:w];
        _emptyQueuePromptLabel.hidden = NO;
        [UIView animateWithDuration:0.08
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_autoplayToggleGeneration != gen) return;
            s->_emptyQueuePromptLabel.alpha = 0.0;
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_autoplayToggleGeneration != gen) return;
            s->_emptyQueuePromptLabel.hidden = YES;
            s->_emptyQueuePromptLabel.alpha = 1.0;
        }];
    } else {
        _emptyQueuePromptLabel.hidden = YES;
        _emptyQueuePromptLabel.alpha = 1.0;
    }

    [UIView animateWithDuration:0.25
                          delay:0.03
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_autoplayToggleGeneration != gen) return;
        s->_continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, continueHdrH);
        s->_continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY + continueHdrH * 0.5);
        s->_continueHeaderView.alpha = 1.0;
        for (SGRQueueRowView *row in s->_queueRowViews) {
            row.alpha = 1.0;
        }
    } completion:^(__unused BOOL finished) {
        [weakSelf completeAutoplayToggleAnimationForGeneration:gen];
    }];
}

- (void)animateAutoplayFadeOutWithWidth:(CGFloat)w
                       prevContinueHdrH:(CGFloat)prevContinueHdrH
                 prevContinueRowsStartY:(CGFloat)prevContinueRowsStartY
                        prevFutureCount:(NSUInteger)prevFutureCount
                              prevSplit:(NSUInteger)prevSplit
                            contHdrDocY:(CGFloat)contHdrDocY
                             isNowEmpty:(BOOL)isNowEmpty
                           hasUserQueue:(BOOL)hasUserQueue
                             autoplayOn:(BOOL)autoplayOn
                             generation:(NSUInteger)gen {
    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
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
        [self configureEmptyQueuePromptForAutoplay:autoplayOn];
        [self placeEmptyQueuePromptForWidth:w];
        _emptyQueuePromptLabel.alpha = 0.0;
        _emptyQueuePromptLabel.hidden = NO;
    }

    NSArray<SGRQueueRowView *> *fadingRows = [_dyingContinueRows copy];
    __weak typeof(self) weakSelf = self;
    __block NSInteger remainingCompletions = isNowEmpty ? 2 : 1;
    void (^notifyAnimationFinished)(void) = ^{
        if (--remainingCompletions <= 0) {
            [weakSelf completeAutoplayToggleAnimationForGeneration:gen];
        }
    };

    [UIView animateWithDuration:0.12
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_autoplayToggleGeneration != gen) return;
        s->_continueHeaderView.alpha = 0.0;
    } completion:nil];

    [UIView animateWithDuration:0.24
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_autoplayToggleGeneration != gen) return;
        for (SGRQueueRowView *oldRow in fadingRows) {
            oldRow.alpha = 0.0;
        }
        if (!s->_autoplaySubheaderView.hidden) {
            s->_autoplaySubheaderView.alpha = 0.0;
        }
        if (adjustScroll) {
            s->_scrollView.contentOffset = CGPointMake(0.0, targetScrollY);
            [s updateStickyHeadersAndClipping];
        }
    } completion:^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        if (s) {
            for (SGRQueueRowView *oldRow in fadingRows) {
                [oldRow removeFromSuperview];
            }
            [s->_dyingContinueRows removeObjectsInArray:fadingRows];
        }
        notifyAnimationFinished();
    }];

    if (isNowEmpty) {
        [UIView animateWithDuration:0.22
                              delay:0.06
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_autoplayToggleGeneration != gen) return;
            s->_emptyQueuePromptLabel.alpha = 1.0;
        } completion:^(__unused BOOL finished) {
            notifyAnimationFinished();
        }];
    }
}

- (void)animateAutoplayDeltaWithWidth:(CGFloat)w
                             newSplit:(NSUInteger)newSplit
                           generation:(NSUInteger)gen {
    _continueHeaderView.hidden = NO;
    _continueTitleLabel.hidden = NO;
    _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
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

    BOOL showNewSplit = (newSplit != NSNotFound && newSplit < _futureItems.count);
    if (showNewSplit && _autoplaySubheaderView.hidden) {
        [self layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        _autoplaySubheaderView.alpha = 0.0;
    }
    NSArray<SGRQueueRowView *> *fadingRows = [_dyingContinueRows copy];
    __weak typeof(self) weakSelf = self;

    [UIView animateWithDuration:0.26
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s->_autoplayToggleGeneration != gen) return;
        [s layoutContinueRowViewsForWidth:w splitIndex:newSplit skipDragging:YES targetAlpha:1.0];
        if (showNewSplit) {
            [s layoutAutoplaySubheaderForWidth:w splitIndex:newSplit];
        } else if (!s->_autoplaySubheaderView.hidden) {
            s->_autoplaySubheaderView.alpha = 0.0;
        }
        for (SGRQueueRowView *oldRow in fadingRows) {
            oldRow.alpha = 0.0;
        }
        if (adjustScroll) {
            s->_scrollView.contentOffset = CGPointMake(0.0, targetScrollY);
        }
        [s updateStickyHeadersAndClipping];
    } completion:^(__unused BOOL finished) {
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        for (SGRQueueRowView *oldRow in fadingRows) {
            [oldRow removeFromSuperview];
        }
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

    BOOL hasUserQueue = (session.userQueuedItems.count > 0);
    BOOL hasFuture = (session.continuePlayingItems.count > 0);
    BOOL isNowEmpty = (!hasUserQueue && !hasFuture);

    _lastStateFingerprint = [self fingerprintForSession:session];
    _lastRenderedContextURI = [session.activeContextURI copy];
    _lastRenderedShuffling = session.isShuffling;
    _lastRenderedAutoplayOn = autoplayOn;

    __weak typeof(self) weakSelf = self;
    if (!hadFuture && !hasFuture) {
        [self resetAutoplayToggleAnimationState];
        [self applySessionModelAndStaticRows:session width:w];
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
    [self applySessionModelAndStaticRows:session width:w];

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

    BOOL becamePopulatedFromNoContinue = (!hadFuture && hasFuture);
    BOOL becameNoContinueFromPopulated = (hadFuture && !hasFuture);

    _activeAutoplayToggleAnimation = YES;
    _animatingAutoplayReveal = becamePopulatedFromNoContinue;
    _animatingAutoplayFadeOut = becameNoContinueFromPopulated;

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
                                          generation:gen];
    } else if (becameNoContinueFromPopulated) {
        [self animateAutoplayFadeOutWithWidth:w
                             prevContinueHdrH:prevContinueHdrH
                       prevContinueRowsStartY:prevContinueRowsStartY
                              prevFutureCount:prevFutureCount
                                    prevSplit:prevSplit
                                  contHdrDocY:contHdrDocY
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
    BOOL cur = SGTransitionSettingsRead(&ts) ? (ts.automix || ts.crossfade) : SGFlag(SGKeyAutoMix, NO);
    BOOL next = !cur;
    SGSetEnabled(SGKeyAutoMix, next);
    SGAutoMixApply(next);
    if (!next && !SGFlag(SGKeyAutoMixSaved, NO)) {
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

- (void)handleNowPlayingTitleTap {
    SPTPlayerTrack *track = _currentItem.playerTrack ?: SGPlayerState().track;
    NSString *uri = _currentItem.albumURI ?: @"";
    if (!uri.length && track) {
        uri = SGRTrackAlbumURI(track, nil, [SGRQueueSession shared].activeContextURI);
    }
    if (!uri.length) uri = _currentItem.uri ?: @"";
    if (!uri.length) return;
    SGRPlayerMinimizeIfOpen();
    SGOpenSpotifyURI([NSURL URLWithString:uri]);
}

- (void)handleNowPlayingArtistTap {
    SPTPlayerTrack *track = _currentItem.playerTrack ?: SGPlayerState().track;
    NSString *uri = _currentItem.artistURI ?: @"";
    if (!uri.length && track) {
        uri = SGRTrackArtistURI(track, nil);
    }
    if (!uri.length) return;
    SGRPlayerMinimizeIfOpen();
    SGOpenSpotifyURI([NSURL URLWithString:uri]);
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
    if (!uri.length) return;
    SGRPlayerMinimizeIfOpen();
    SGOpenSpotifyURI([NSURL URLWithString:uri]);
}

- (void)handleNowPlayingDislikeTap {
    UIView *banBtn = SGRPlayerInfoDislikeButton();
    if (!banBtn) return;
    UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [gen impactOccurred];
    SGRActivate(banBtn);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s) return;
        s->_lastNPSaveDislikeKey = nil;
        [s updateNowPlayingSaveStateOnly];
    });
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
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            s->_lastNPSaveDislikeKey = nil;
            [s updateNowPlayingSaveStateOnly];
        });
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

    // Exact Apple Music NowPlayingQueueViewController alert configuration:
    // title = nil, message = "Are you sure you want to clear your queue/history?", style = UIAlertControllerStyleAlert,
    // destructive action ("Clear Queue" / "Clear") added before cancel action ("Cancel").
    NSString *message = isHistory
        ? @"Are you sure you want to clear your history?"
        : @"Are you sure you want to clear your queue?";
    NSString *confirmTitle = isHistory ? @"Clear" : @"Clear Queue";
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
            [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
            [self placeEmptyQueuePromptForWidth:w];
            _emptyQueuePromptLabel.alpha = 0.0;
            _emptyQueuePromptLabel.hidden = NO;
        }
        CGFloat fadeH = [self sectionTopFadeHeight];
        CGFloat contHdrH = [self continueSectionHeaderHeight];
        CGFloat targetHdrTop = [self firstSectionHeaderNaturalDocY];
        CGFloat targetRowsTop = targetHdrTop + contHdrH - fadeH;
        if (!clearingContinueOnly && hasContinue) {
            CGRect curClip = _queueRowsClipView.frame;
            CGFloat slideDelta = MAX(0.0, curClip.origin.y - targetRowsTop);
            _queueRowsClipView.frame = CGRectMake(curClip.origin.x, curClip.origin.y, curClip.size.width, curClip.size.height + slideDelta);
            [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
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
            s->_activeDeleteAnimations = MAX(0, s->_activeDeleteAnimations - 1);
            if (s->_activeDeleteAnimations == 0) {
                s->_userQueueHeaderView.alpha = 1.0;
                s->_userQueueRowsClipView.alpha = 1.0;
                s->_continueHeaderView.alpha = 1.0;
                s->_queueRowsClipView.alpha = 1.0;
            }
            if (s->_userQueueItems.count > 0) {
                [[SGRQueueSession shared] clearUserQueue];
            } else if (s->_futureItems.count > 0) {
                if (!SGRPlayerQueueSeparateSections()) {
                    [[SGRQueueSession shared] clearAllUpcoming];
                } else {
                    [[SGRQueueSession shared] clearContinuePlaying];
                }
            }
            if (s->_isEditMode) {
                [s setEditMode:NO animated:NO];
            }
            [s syncFromSessionAnimatedReorder:NO forceRebuild:YES];
        }];
    }
}

#pragma mark - SGRQueueRowViewDelegate (Tap, Swipe-to-Delete Collapse, Drag-to-Reorder)

- (void)queueRowWillBeginSwipe:(SGRQueueRowView *)row {
    [self closeParkedSwipeRowsExcept:row animated:YES];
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

- (void)playQueueItemViaQueueAndSkip:(SGRQueueItem *)item {
    if (!item.uri.length) return;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    Class wrapperCls = NSClassFromString(@"SPTPlayerQueueWrapperImpl");
    Class trackCls = NSClassFromString(@"SPTPlayerTrack");
    if (player &&
        [wrapperCls instancesRespondToSelector:@selector(initWithPlayer:)] &&
        [trackCls instancesRespondToSelector:@selector(initWithURI:albumURI:artistURI:andUID:)]) {
        NSURL *u = [NSURL URLWithString:item.uri];
        NSURL *alb = item.albumURI.length ? [NSURL URLWithString:item.albumURI] : nil;
        SPTPlayerTrack *fresh = u ? [[trackCls alloc] initWithURI:u albumURI:alb artistURI:nil andUID:nil] : nil;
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
    if (_isPodcastMode && !SGRIsEpisodeURI(item.uri)) return NO;
    if (row.isHistory && [item.uri hasPrefix:@"spotify:local:"]) {
        return ([[SGRQueueSession shared] liveReverseTrackForItem:item state:SGPlayerState()] != nil);
    }
    return YES;
}

- (void)queueRowDidTap:(SGRQueueRowView *)row {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    if (![self queueRowCanTap:row]) return;
    SGRQueueItem *item = row.item;
    id<SPTPlayer> player = (id<SPTPlayer>)SGPlayer();
    SPTPlayerState *state = SGPlayerState();

    if (!row.isHistory) {
        SPTPlayerTrack *liveFutureTrack = item.playerTrack;
        if (!liveFutureTrack) {
            NSArray *future = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future : @[];
            for (id cand in future) {
                if ([cand respondsToSelector:@selector(URI)] &&
                    [SGURIString(((SPTPlayerTrack *)cand).URI) isEqualToString:item.uri] &&
                    SGRIsUserQueuedTrack((SPTPlayerTrack *)cand) == row.isUserQueue) {
                    liveFutureTrack = (SPTPlayerTrack *)cand;
                    break;
                }
            }
            if (!liveFutureTrack) {
                for (id cand in future) {
                    if ([cand respondsToSelector:@selector(URI)] && [SGURIString(((SPTPlayerTrack *)cand).URI) isEqualToString:item.uri]) {
                        liveFutureTrack = (SPTPlayerTrack *)cand;
                        break;
                    }
                }
            }
        }

        @try {
            if (liveFutureTrack && [player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
                id res = [player skipToNextTrackWithOptions:nil track:liveFutureTrack];
                [self attachQueueAndSkipFallbackToTask:res forItem:item];
                return;
            }
            BOOL isVeryNextTrack = (row.rowIndex == 0 && (row.isUserQueue || _userQueueItems.count == 0));
            if (isVeryNextTrack && liveFutureTrack && [player respondsToSelector:@selector(skipToNextTrackWithOptions:)]) {
                [player skipToNextTrackWithOptions:nil];
                return;
            }
            SPTPlayerTrack *constructed = item.uid.length ? [item resolvedPlayerTrack] : nil;
            if (constructed && [player respondsToSelector:@selector(skipToNextTrackWithOptions:track:)]) {
                id res = [player skipToNextTrackWithOptions:nil track:constructed];
                if ([res respondsToSelector:@selector(addErrorCallback:on:)]) {
                    [self attachQueueAndSkipFallbackToTask:res forItem:item];
                    return;
                }
            }
        } @catch (__unused NSException *e) {}

        [self playQueueItemViaQueueAndSkip:item];
    } else {
        SPTPlayerTrack *liveReverseTrack = [[SGRQueueSession shared] liveReverseTrackForItem:item state:state];

        @try {
            if (liveReverseTrack && [player respondsToSelector:@selector(skipToPreviousTrackWithOptions:track:)]) {
                id res = [player skipToPreviousTrackWithOptions:nil track:liveReverseTrack];
                [self attachQueueAndSkipFallbackToTask:res forItem:item];
                return;
            }
        } @catch (__unused NSException *e) {}

        [self playQueueItemViaQueueAndSkip:item];
    }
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
    [rowsByKey removeObjectForKey:removedItem.key];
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
        [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
        [self placeEmptyQueuePromptForWidth:w];
        _emptyQueuePromptLabel.alpha = 0.0;
        _emptyQueuePromptLabel.hidden = NO;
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
        s->_activeDeleteAnimations = MAX(0, s->_activeDeleteAnimations - 1);
        if (s->_activeDeleteAnimations == 0) {
            s->_userQueueHeaderView.alpha = 1.0;
            s->_userQueueRowsClipView.alpha = 1.0;
            s->_continueHeaderView.alpha = 1.0;
            s->_queueRowsClipView.alpha = 1.0;
            [s layoutAutoplaySubheaderForWidth:s.bounds.size.width splitIndex:[s currentAutoplaySplitIndex]];
            [s syncFromSessionAnimatedReorder:NO forceRebuild:NO];
            [s setNeedsLayout];
            [s layoutIfNeeded];
        }
    }];
}

- (void)queueRowHandlePan:(UIPanGestureRecognizer *)pan forRow:(SGRQueueRowView *)row {
    if (row.isHistory) return;
    BOOL isUQ = row.isUserQueue;
    UIView *containerView = isUQ ? _userQueueRowsContainerView : _queueRowsContainerView;
    NSMutableArray<SGRQueueRowView *> *rowViews = isUQ ? _userQueueRowViews : _queueRowViews;
    NSMutableArray<SGRQueueItem *> *itemsList = isUQ ? _userQueueItems : _futureItems;

    CGPoint locInContainer = [pan locationInView:containerView];
    CGFloat w = self.bounds.size.width;

    switch (pan.state) {
        case UIGestureRecognizerStateBegan: {
            if (_draggingRow || _isSettlingDrag) return;
            [self closeParkedSwipeRowsExcept:nil animated:NO];
            NSUInteger foundIdx = [rowViews indexOfObject:row];
            if (foundIdx == NSNotFound) return;
            _draggingRow = row;
            _scrollView.panGestureRecognizer.enabled = NO;
            _dragCurrentIndex = (NSInteger)foundIdx;
            _dragGrabOffsetY = locInContainer.y - row.center.y;

            UIView *snap = [row snapshotViewAfterScreenUpdates:NO];
            snap.frame = row.frame;
            snap.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
            snap.layer.cornerRadius = 10.0;
            snap.layer.shadowColor = UIColor.blackColor.CGColor;
            snap.layer.shadowOpacity = 0.35;
            snap.layer.shadowRadius = 12.0;
            snap.layer.shadowOffset = CGSizeMake(0, 6);
            [containerView addSubview:snap];
            _dragSnapshotView = snap;
            row.alpha = 0.0;

            UIImpactFeedbackGenerator *gen = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [gen impactOccurred];

            [UIView animateWithDuration:0.18 animations:^{
                snap.transform = CGAffineTransformMakeScale(1.03, 1.03);
            }];
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (!_draggingRow || !_dragSnapshotView) return;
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
            CGFloat targetCenterY = MIN(maxCenterY, MAX(minCenterY, locInContainer.y - _dragGrabOffsetY));
            _dragSnapshotView.center = CGPointMake(w * 0.5, targetCenterY);

            NSInteger hoverIndex = 0;
            if (!isUQ && splitIdx != NSNotFound && splitIdx > 0 && (NSUInteger)_dragCurrentIndex >= splitIdx) {
                CGFloat apBase = splitIdx * kQueueRowPitch + kAutoplaySplitTotalOffset;
                hoverIndex = (NSInteger)splitIdx + (NSInteger)floor((targetCenterY - apBase) / kQueueRowPitch);
            } else {
                hoverIndex = (NSInteger)floor(targetCenterY / kQueueRowPitch);
            }
            hoverIndex = MAX((NSInteger)rangeStart, MIN((NSInteger)rangeEnd, hoverIndex));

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
                UISelectionFeedbackGenerator *sel = [[UISelectionFeedbackGenerator alloc] init];
                [sel selectionChanged];

                __weak typeof(self) dragWeakSelf = self;
                [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    __strong typeof(dragWeakSelf) ds = dragWeakSelf;
                    if (!ds) return;
                    for (NSUInteger i = 0; i < rowViews.count; i++) {
                        SGRQueueRowView *r = rowViews[i];
                        r.rowIndex = (NSInteger)i;
                        CGFloat y = isUQ ? (i * kQueueRowPitch) : [ds continueRowOriginYAtIndex:i splitIndex:splitIdx];
                        r.frame = CGRectMake(0.0, y, w, kQueueRowPitch);
                    }
                } completion:nil];
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            _scrollView.panGestureRecognizer.enabled = YES;
            if (!_draggingRow) return;
            SGRQueueRowView *finishedRow = _draggingRow;
            UIView *snap = _dragSnapshotView;
            NSUInteger splitIdx = (!isUQ && SGRPlayerQueueSeparateSections()) ? [self currentAutoplaySplitIndex] : NSNotFound;
            CGFloat finalY = isUQ ? ((NSUInteger)_dragCurrentIndex * kQueueRowPitch) : [self continueRowOriginYAtIndex:(NSUInteger)_dragCurrentIndex splitIndex:splitIdx];
            CGRect finalFrame = CGRectMake(0.0, finalY, w, kQueueRowPitch);
            _draggingRow = nil;
            _dragSnapshotView = nil;
            _isSettlingDrag = YES;
            __weak typeof(self) weakSelf = self;

            [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                snap.transform = CGAffineTransformIdentity;
                snap.frame = finalFrame;
                finishedRow.frame = finalFrame;
            } completion:^(__unused BOOL finished) {
                finishedRow.alpha = 1.0;
                [snap removeFromSuperview];
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf) {
                    strongSelf->_isSettlingDrag = NO;
                    strongSelf->_lastStateFingerprint = [strongSelf fingerprintForSession:[SGRQueueSession shared]];
                }
                [[SGRQueueSession shared] commitContinuePlayingReorder];
            }];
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
            // Wait for contextMenuInteraction:willEndForConfiguration:animator: so dismissal completes cleanly;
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
    UIAction *likeAct = [UIAction actionWithTitle:isSaved ? @"Liked" : @"Like"
                                            image:[UIImage systemImageNamed:likeSymbol]
                                       identifier:nil
                                          handler:^(__unused __kindof UIAction *action) {
        [[SGRQueueSession shared] setTrackURI:trackURI saved:!isSaved];
    }];

    UIView *liveDislikeBtn = (!row && item == _currentItem) ? SGRPlayerInfoDislikeButton() : nil;
    UIAction *dislikeAct = liveDislikeBtn ? [UIAction actionWithTitle:@"Hide Song"
                                                                image:[UIImage systemImageNamed:@"xmark.circle"]
                                                           identifier:nil
                                                              handler:^(__unused __kindof UIAction *action) {
        SGRActivate(liveDislikeBtn);
    }] : nil;

    UIAction *playNextAct = [UIAction actionWithTitle:@"Play Next"
                                                image:[UIImage systemImageNamed:@"text.line.first.and.arrowtriangle.forward"]
                                           identifier:nil
                                              handler:^(__unused __kindof UIAction *action) {
        [weakSelf enqueueMenuItem:item resolvedTrack:resolvedTrack playNext:YES];
    }];

    UIAction *shareAct = [UIAction actionWithTitle:@"Share"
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
            avc.popoverPresentationController.sourceView = row ?: strongSelf;
            avc.popoverPresentationController.sourceRect = row ? row.bounds : strongSelf.bounds;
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

    UIAction *addToQueueAct = [UIAction actionWithTitle:@"Add to Queue"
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
        UIAction *moveTopAct = [UIAction actionWithTitle:@"Move to the Top"
                                                   image:[UIImage systemImageNamed:@"arrow.up.to.line"]
                                              identifier:nil
                                                 handler:^(__unused __kindof UIAction *action) {
            [weakSelf moveRowToTop:row];
        }];
        [mainActions addObject:moveTopAct];
    }

    if (albumURI.length) {
        UIAction *goAlbumAct = [UIAction actionWithTitle:@"Go to Album"
                                                   image:[UIImage systemImageNamed:@"square.stack"]
                                              identifier:nil
                                                 handler:^(__unused __kindof UIAction *action) {
            SGRPlayerMinimizeIfOpen();
            SGOpenSpotifyURI([NSURL URLWithString:albumURI]);
        }];
        if (@available(iOS 15.0, *)) {
            if (albumTitle.length) goAlbumAct.subtitle = albumTitle;
        }
        [mainActions addObject:goAlbumAct];
    }

    if (artistURI.length) {
        UIAction *goArtistAct = [UIAction actionWithTitle:@"Go to Artist"
                                                    image:[UIImage systemImageNamed:@"music.mic"]
                                               identifier:nil
                                                  handler:^(__unused __kindof UIAction *action) {
            SGRPlayerMinimizeIfOpen();
            SGOpenSpotifyURI([NSURL URLWithString:artistURI]);
        }];
        if (@available(iOS 15.0, *)) {
            if (artistName.length) goArtistAct.subtitle = artistName;
        }
        [mainActions addObject:goArtistAct];
    }

    UIMenu *middleMenu = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:mainActions];

    if (row && !row.isHistory) {
        UIAction *deleteAct = [UIAction actionWithTitle:@"Remove from Queue" image:[UIImage systemImageNamed:@"minus.circle"] identifier:nil handler:^(__unused __kindof UIAction *action) {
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
