#import "SGRQueueView.h"
#import "Core/SGCore.h"
#import "Core/SGLegacyGlassRim.h"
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

typedef NS_ENUM(NSInteger, SGRQueuePillKind) {
    SGRQueuePillShuffle = 0,
    SGRQueuePillRepeat,
    SGRQueuePillAutoplay,
    SGRQueuePillTransitions,
    SGRQueuePillSleepTimer,
    SGRQueuePillSpeedPitch,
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
static const CGFloat kQueueRowPitch = 56.0;                 // 48pt art + 8pt vertical gap (shared across History, Queue, and Continue Playing)
static const CGFloat kHistoryHeaderHeight = 43.33;          // Matches kUserQueueHeaderHeight (43.33 pt from header top to first row)
static const CGFloat kHistoryHeaderClipOffset = 43.33;      // Clips scrolling History rows cleanly at the top edge of Row 0 below "History / Clear"
static const CGFloat kHistoryRowPitch = 56.0;               // 48pt art + 8pt vertical gap matching History rows
static const CGFloat kHistoryBottomGap = 26.0;              // 26.0 pt gap below last History row
static const CGFloat kPortraitHistoryHeaderPinOffset = 0.0; // Portrait pins at top of Queue viewport
static const CGFloat kHistoryHeaderPushOffDocY = -43.33;    // Rises off-screen as scrollY travels back to 0 pt

static const CGFloat kSwipeParkOffset = -80.0;
static const CGFloat kSwipeCommitRatio = 0.58;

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
    if (!url || !completion) return;
    NSString *key = url.absoluteString;
    if (!key.length) return;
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

    NSMutableArray<void (^)(UIImage *)> *callbacks = inFlight[key];
    if (callbacks) {
        [callbacks addObject:[completion copy]];
        return;
    }
    inFlight[key] = [NSMutableArray arrayWithObject:[completion copy]];

    void (^finish)(UIImage *) = ^(UIImage *img) {
        if (img) [SGRQueueImageCache() setObject:img forKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray<void (^)(UIImage *)> *waiting = inFlight[key];
            [inFlight removeObjectForKey:key];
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
- (void)setOptimisticShuffle:(BOOL)shuffling;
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
        if (it.isUserQueued) {
            [deletedKeys addObject:[NSString stringWithFormat:@"uq|%@|%@", it.uri, it.uid]];
        }
    }
    if (it.playerTrack) {
        NSString *ptKey = SGRQueueKeyForPlayerTrack(it.playerTrack, 0);
        if (ptKey.length) [deletedKeys addObject:ptKey];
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

static void SGRRemoveItemWithKeyFromArray(NSMutableArray<SGRQueueItem *> *array, NSString *key) {
    for (NSUInteger i = 0; i < array.count; i++) {
        if ([array[i].key isEqualToString:key]) {
            [array removeObjectAtIndex:i];
            return;
        }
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
        NSMutableArray<SGRQueueItem *> *sel = [NSMutableArray array];
        NSMutableArray<SGRQueueItem *> *rem = [NSMutableArray array];
        for (SGRQueueItem *it in _continuePlayingItems) {
            if ([keys containsObject:it.key]) [sel addObject:it];
            else [rem addObject:it];
        }
        if (sel.count > 0 && rem.count > 0) {
            [_continuePlayingItems removeAllObjects];
            [_continuePlayingItems addObjectsFromArray:sel];
            [_continuePlayingItems addObjectsFromArray:rem];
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
                BOOL isTrackUserQueued = SGRIsUserQueuedTrack(t);
                NSString *uid = SGRTrackUID(t);
                NSString *key = SGRQueueKeyForPlayerTrack(t, occ++);
                if ([deleted containsObject:key]) continue;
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
                    // First pass: match same user-queued vs context classification
                    for (SPTPlayerTrack *cand in byURI[item.uri]) {
                        NSValue *ptr = [NSValue valueWithNonretainedObject:cand];
                        if (![usedPtrs containsObject:ptr] && SGRIsUserQueuedTrack(cand) == item.isUserQueued) {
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
                } else if (hasCustomReorder && !item.isUserQueued && rebuilt.count < origNext.count) {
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

- (void)refreshForAutoplaySettingChange {
    [self rebuildContinuePlayingWithState:(SGPlayerState() ?: _uncappedState) shuffleJustTurnedOn:NO];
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

            [s rebuildContinuePlayingWithState:(SGPlayerState() ?: full) shuffleJustTurnedOn:NO];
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
        } else if (_nowPlayingItem && ![_nowPlayingItem.uri hasPrefix:@"spotify:ad:"]) {
            // Track/episode advanced: append previously playing item chronologically to its media bucket
            [prevBucket addObject:_nowPlayingItem];
            if (prevBucket.count > 100) {
                [prevBucket removeObjectsInRange:NSMakeRange(0, prevBucket.count - 100)];
            }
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

    [self rebuildContinuePlayingWithState:state shuffleJustTurnedOn:(shuffleChanged && _isShuffling)];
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

- (void)rebuildContinuePlayingWithState:(SPTPlayerState *)state shuffleJustTurnedOn:(BOOL)shuffleJustTurnedOn {
    NSArray *stateFuture = ([state respondsToSelector:@selector(future)] && [state.future isKindOfClass:NSArray.class]) ? state.future : @[];
    NSArray *uncappedFuture = (_uncappedState && _nowPlayingItem.uri.length &&
                               [SGURIString(_uncappedState.track.URI) isEqualToString:_nowPlayingItem.uri] &&
                               [_uncappedState respondsToSelector:@selector(future)] && [_uncappedState.future isKindOfClass:NSArray.class])
                              ? _uncappedState.future : nil;

    NSArray *rawFuture = stateFuture;
    if (uncappedFuture.count > stateFuture.count) {
        NSString *stFirst = (stateFuture.count > 0 && [stateFuture[0] respondsToSelector:@selector(URI)]) ? SGURIString([(SPTPlayerTrack *)stateFuture[0] URI]) : nil;
        NSString *unFirst = (uncappedFuture.count > 0 && [uncappedFuture[0] respondsToSelector:@selector(URI)]) ? SGURIString([(SPTPlayerTrack *)uncappedFuture[0] URI]) : nil;
        if (!stFirst.length || [stFirst isEqualToString:unFirst]) {
            rawFuture = uncappedFuture;
        }
    }

    BOOL autoplayOn = SGFlag(SGRKeyQueueAutoplay, YES);
    NSMutableArray<SGRQueueItem *> *userQueued = [NSMutableArray array];
    NSMutableArray<SGRQueueItem *> *liveContextFuture = [NSMutableArray array];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *liveTrackByUID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *liveTrackByURI = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *autoplayFutureURIs = [NSMutableSet set];

    NSUInteger occ = 0;
    for (id obj in rawFuture) {
        if (![obj respondsToSelector:@selector(URI)]) continue;
        SPTPlayerTrack *t = (SPTPlayerTrack *)obj;
        SGRQueueItem *it = [SGRQueueItem itemFromPlayerTrack:t fallbackContextURI:_activeContextURI occurrence:occ++];
        if (!it) continue;
        if ([self isPlayerTrackAutoplay:t forFuture:YES]) {
            it.isAutoplay = YES;
            if (it.uri.length) [autoplayFutureURIs addObject:it.uri];
        }
        if (!autoplayOn && it.isAutoplay && !it.isUserQueued) continue;
        [self enrichQueueItem:it];
        if (it.uid.length && !liveTrackByUID[it.uid]) liveTrackByUID[it.uid] = t;
        if (!liveTrackByURI[it.uri]) liveTrackByURI[it.uri] = t;
        if ([_deletedKeys containsObject:it.key]) continue;
        if (it.isUserQueued) {
            if (!_userQueueCleared) [userQueued addObject:it];
        } else {
            [liveContextFuture addObject:it];
        }
    }
    if (userQueued.count == 0 && _userQueueCleared) {
        // Spotify core has finished removing cleared user-queue tracks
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
            if (now >= opt.optimisticUntil || [liveURIs containsObject:opt.uri]) {
                continue;
            }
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

    // Build full unshuffled remaining context tracks: tracks[(currentIndex + 1)...] with ZERO 2-track cap
    NSMutableArray<SGRQueueItem *> *unshuffled = [NSMutableArray array];
    NSMutableArray<SGRQueueItem *> *allOtherContextItems = [NSMutableArray array];

    if (!SGRIsNonContextURI(_activeContextURI) && _contextEntries.count > 0 && _nowPlayingItem) {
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

    if (unshuffled.count == 0 && allOtherContextItems.count == 0) {
        // liveContextFuture already filtered out autoplay tracks when !autoplayOn
        [unshuffled addObjectsFromArray:liveContextFuture];
        [allOtherContextItems addObjectsFromArray:liveContextFuture];
    } else if (autoplayOn && !_isShuffling && liveContextFuture.count > 0) {
        // Append any autoplay/tail tracks that Spotify's 80-track lookahead resolved after the end of the context
        NSMutableSet<NSString *> *existingKeys = [NSMutableSet setWithCapacity:unshuffled.count];
        NSMutableSet<NSString *> *existingURIs = [NSMutableSet setWithCapacity:unshuffled.count];
        for (SGRQueueItem *u in unshuffled) {
            [existingKeys addObject:u.key];
            if (u.uri.length) [existingURIs addObject:u.uri];
        }
        BOOL repeatingContext = state.options ? state.options.repeatingContext : NO;
        for (SGRQueueItem *lf in liveContextFuture) {
            if ([existingKeys containsObject:lf.key]) continue;
            if (!lf.isAutoplay && !repeatingContext && [existingURIs containsObject:lf.uri]) continue;
            [existingKeys addObject:lf.key];
            if (lf.uri.length) [existingURIs addObject:lf.uri];
            [unshuffled addObject:lf];
        }
    }

    [_unshuffledContinueItems setArray:unshuffled];

    // Continue Playing holds ONLY natural context/autoplay tracks; manually queued tracks live in _userQueuedItems ("Queue")
    NSMutableArray<SGRQueueItem *> *finalList = [NSMutableArray array];

    if (!_isShuffling) {
        [finalList addObjectsFromArray:unshuffled];
    } else if (state.options.shufflingContext && liveContextFuture.count > 2) {
        // Spotify's C++ core returned its genuine active shuffled queue (up to 80 real SPTPlayerTrack items)!
        NSMutableSet<NSString *> *placedKeys = [NSMutableSet setWithCapacity:liveContextFuture.count];
        NSMutableSet<NSString *> *placedURIs = [NSMutableSet setWithCapacity:liveContextFuture.count];
        if (_nowPlayingItem.uri.length) [placedURIs addObject:_nowPlayingItem.uri];
        for (SGRQueueItem *lf in liveContextFuture) {
            if (!autoplayOn && lf.isAutoplay) continue;
            [placedKeys addObject:lf.key];
            if (lf.uri.length) [placedURIs addObject:lf.uri];
            [finalList addObject:lf];
        }
        // For playlists larger than 80 tracks, append remaining unplayed context tracks in stable shuffled order
        if (allOtherContextItems.count > liveContextFuture.count) {
            NSMutableArray<SGRQueueItem *> *extraPool = [NSMutableArray array];
            for (SGRQueueItem *cand in allOtherContextItems) {
                if (![placedKeys containsObject:cand.key] && ![placedURIs containsObject:cand.uri]) {
                    [extraPool addObject:cand];
                }
            }
            [self appendShuffledPool:extraPool into:finalList resetOrder:shuffleJustTurnedOn seedLive:nil];
        }
    } else {
        // Optimistic/fallback shuffled mode while core shuffle response is still arriving
        BOOL repeatingContext = state.options ? state.options.repeatingContext : NO;
        NSArray<SGRQueueItem *> *pool = unshuffled.count > 0 ? unshuffled : ((autoplayOn || repeatingContext) ? allOtherContextItems : @[]);
        if (pool.count > 0) {
            NSArray<SGRQueueItem *> *seedLive = state.options.shufflingContext ? liveContextFuture : nil;
            [self appendShuffledPool:pool into:finalList resetOrder:shuffleJustTurnedOn seedLive:seedLive];
        }
    }

    _lastAutoplayFutureURIs = autoplayFutureURIs.count > 0 ? [autoplayFutureURIs copy] : nil;

    SGRApplyCustomKeyOrder(finalList, _customOrderedKeys);

    [_continuePlayingItems setArray:finalList];

    // Build Previous-in-context list from resolved context entries before current track, falling back to state.reverse
    NSArray *stateReverse = ([state respondsToSelector:@selector(reverse)] && [state.reverse isKindOfClass:NSArray.class]) ? state.reverse : @[];
    NSArray *uncappedReverse = (_uncappedState && _nowPlayingItem.uri.length &&
                                [SGURIString(_uncappedState.track.URI) isEqualToString:_nowPlayingItem.uri] &&
                                [_uncappedState respondsToSelector:@selector(reverse)] && [_uncappedState.reverse isKindOfClass:NSArray.class])
                               ? _uncappedState.reverse : nil;
    NSArray *rawReverse = (uncappedReverse.count > stateReverse.count) ? uncappedReverse : stateReverse;
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByUID = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *revByURI = [NSMutableDictionary dictionary];
    NSMutableArray<SGRQueueItem *> *revFallback = [NSMutableArray array];
    BOOL podcastMode = SGRIsPodcastState(state, _nowPlayingItem, _activeContextURI);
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
    if (!SGRIsNonContextURI(_activeContextURI) && _contextEntries.count > 0 && _nowPlayingItem) {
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
        if (!strongSelf || ![strongSelf->_activeContextURI isEqualToString:contextURI]) return;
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

        NSMutableArray<SGRContextTrackEntry *> *collected = [NSMutableArray array];
        __block NSString *resolvedDesc = nil;
        __block NSUInteger pageCount = 0;
        __block void (^fetchPage)(NSString *) = ^(NSString *urlString) {
            if ([urlString hasPrefix:@"hm://"]) {
                urlString = [@"https://spclient.wg.spotify.com/" stringByAppendingString:[urlString substringFromIndex:5]];
            } else if ([urlString hasPrefix:@"/"]) {
                urlString = [@"https://spclient.wg.spotify.com" stringByAppendingString:urlString];
            }
            NSURL *url = [NSURL URLWithString:urlString];
            if (!url) {
                fetchPage = nil;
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
                if ([json isKindOfClass:NSDictionary.class]) {
                    NSDictionary *topMeta = [json[@"metadata"] isKindOfClass:NSDictionary.class] ? json[@"metadata"] : nil;
                    if (!resolvedDesc.length) {
                        NSString *cand = [topMeta[@"context_description"] isKindOfClass:NSString.class] ? topMeta[@"context_description"] : nil;
                        if (!cand.length && [topMeta[@"title"] isKindOfClass:NSString.class]) cand = topMeta[@"title"];
                        if (cand.length) resolvedDesc = [cand copy];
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
                                ce.key = ce.uid.length ? [NSString stringWithFormat:@"%@|%@", tURI, ce.uid]
                                                       : [NSString stringWithFormat:@"%@|#%lu", tURI, (unsigned long)collected.count];
                                if ([entry[@"metadata"] isKindOfClass:NSDictionary.class]) {
                                    ce.entryMetadata = entry[@"metadata"];
                                }
                                [collected addObject:ce];
                            }
                        }
                    }
                }
                pageCount++;
                if (nextPage.length && pageCount < 8 && collected.count < 500) {
                    fetchPage(nextPage);
                } else {
                    fetchPage = nil;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        __strong typeof(weakSelf) s = weakSelf;
                        if (!s || ![s->_activeContextURI isEqualToString:contextURI]) return;
                        s->_loadingContextURI = nil;
                        if (resolvedDesc.length) {
                            s->_resolvedContextTitle = resolvedDesc;
                        }
                        if (collected.count == 0) {
                            if (resolvedDesc.length) [s notifyObservers];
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
                        s->_contextEntriesComplete = (!nextPage.length && pageCount < 8 && collected.count < 500);
                        s->_contextEntries = [collected copy];
                        [s rebuildContinuePlayingWithState:SGPlayerState() shuffleJustTurnedOn:NO];
                        [s notifyObservers];
                        [s fetchMissingExtendedMetadataForEntries:collected contextURI:contextURI triesLeft:3];
                    });
                }
            }] resume];
        };
        fetchPage([@"https://spclient.wg.spotify.com/context-resolve/v1/" stringByAppendingString:resolveURI]);
    });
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
                        if (s->_nowPlayingItem) [s enrichQueueItem:s->_nowPlayingItem];
                        if ([s->_activeContextURI isEqualToString:contextURI]) {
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
static void SGRDrawTransitionsOverlappingCircles(CGContextRef cg, CGPoint center, BOOL active) {
    CGFloat leftX = center.x - 4.3;
    CGFloat rightX = center.x + 5.0;
    CGFloat leftR = 5.8;
    CGFloat rightOuterR = 6.2;
    CGFloat rightInnerR = 2.0;

    if (active) {
        // Render glyph in transparency layer then knock out of capsule so center hole is preserved
        CGContextSaveGState(cg);
        CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
        CGContextBeginTransparencyLayer(cg, NULL);

        // 1. Left circle ring at 44% knockout so it renders coral-pink while the right donut is deep crimson
        UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                                radius:leftR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        leftRing.lineWidth = 1.55;
        [[UIColor colorWithWhite:0.0 alpha:0.44] setStroke];
        [leftRing stroke];

        // 2. Cut out where right donut overlaps the left ring
        CGContextSetBlendMode(cg, kCGBlendModeClear);
        UIBezierPath *rightDonut = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                                  radius:rightOuterR
                                                              startAngle:0
                                                                endAngle:(CGFloat)(M_PI * 2.0)
                                                               clockwise:YES];
        [rightDonut appendPath:[[UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                               radius:rightInnerR
                                                           startAngle:0
                                                             endAngle:(CGFloat)(M_PI * 2.0)
                                                            clockwise:YES] bezierPathByReversingPath]];
        [rightDonut fill];

        // 3. Right donut at 100% knockout with center hole intact
        CGContextSetBlendMode(cg, kCGBlendModeNormal);
        [[UIColor colorWithWhite:0.0 alpha:1.0] setFill];
        [rightDonut fill];

        CGContextEndTransparencyLayer(cg);
        CGContextRestoreGState(cg);
    } else {
        // Inactive / grayed-out: solid white right donut and 55% white left ring matching Apple Music exactly
        CGContextSaveGState(cg);
        CGContextBeginTransparencyLayer(cg, NULL);

        UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                                radius:leftR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        leftRing.lineWidth = 1.5;
        [[UIColor colorWithWhite:1.0 alpha:0.55] setStroke];
        [leftRing stroke];

        CGContextSetBlendMode(cg, kCGBlendModeClear);
        UIBezierPath *occluder = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                                radius:rightOuterR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        [occluder fill];

        CGContextSetBlendMode(cg, kCGBlendModeNormal);
        UIBezierPath *rightDonut = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                                  radius:rightOuterR
                                                              startAngle:0
                                                                endAngle:(CGFloat)(M_PI * 2.0)
                                                               clockwise:YES];
        [rightDonut appendPath:[[UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                               radius:rightInnerR
                                                           startAngle:0
                                                             endAngle:(CGFloat)(M_PI * 2.0)
                                                            clockwise:YES] bezierPathByReversingPath]];
        [[UIColor colorWithWhite:1.0 alpha:1.0] setFill];
        [rightDonut fill];

        CGContextEndTransparencyLayer(cg);
        CGContextRestoreGState(cg);
    }
}

static UIImage *SGRRenderPillCapsuleImage(CGSize size, BOOL active, NSString *symbolName, NSString *text, BOOL isTransitionsGlyph) {
    if (size.width < 10.0 || size.height < 10.0) size = CGSizeMake(72.5, 38.0);
    static NSCache<NSString *, UIImage *> *pillCache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pillCache = [[NSCache alloc] init];
        pillCache.countLimit = 64;
    });
    NSString *cacheKey = [NSString stringWithFormat:@"%.1fx%.1f|%d|%@|%@|%d", size.width, size.height, active ? 1 : 0, symbolName ?: @"", text ?: @"", isTransitionsGlyph ? 1 : 0];
    UIImage *cached = [pillCache objectForKey:cacheKey];
    if (cached) return cached;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGRect rect = CGRectMake(0, 0, size.width, size.height);
        UIBezierPath *capsule = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:size.height * 0.5];

        UIColor *fill = active ? [UIColor colorWithWhite:1.0 alpha:0.72] : [UIColor colorWithWhite:1.0 alpha:0.12];
        [fill setFill];
        [capsule fill];

        CGPoint center = CGPointMake(size.width * 0.5, size.height * 0.5);

        if (isTransitionsGlyph) {
            SGRDrawTransitionsOverlappingCircles(cg, center, active);
        } else if (text.length) {
            UIFont *font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightBold];
            NSDictionary *attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: active ? UIColor.blackColor : UIColor.whiteColor
            };
            CGSize strSize = [text sizeWithAttributes:attrs];
            CGRect strRect = CGRectMake(round(center.x - strSize.width * 0.5),
                                        round(center.y - strSize.height * 0.5),
                                        strSize.width,
                                        strSize.height);
            if (active) {
                CGContextSaveGState(cg);
                CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
                CGContextBeginTransparencyLayer(cg, NULL);
                [text drawInRect:strRect withAttributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: UIColor.whiteColor}];
                CGContextEndTransparencyLayer(cg);
                CGContextRestoreGState(cg);
            } else {
                [text drawInRect:strRect withAttributes:attrs];
            }
        } else if (symbolName.length) {
            CGFloat ptSize = [symbolName isEqualToString:@"infinity"] ? 16.2 : 16.0;
            UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:ptSize weight:UIImageSymbolWeightSemibold];
            UIImage *sym = [[UIImage systemImageNamed:symbolName withConfiguration:cfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
            if (sym) {
                CGRect symRect = CGRectMake(center.x - sym.size.width * 0.5,
                                            center.y - sym.size.height * 0.5,
                                            sym.size.width,
                                            sym.size.height);
                if (active) {
                    CGContextSaveGState(cg);
                    CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
                    CGContextBeginTransparencyLayer(cg, NULL);
                    [sym drawInRect:symRect blendMode:kCGBlendModeNormal alpha:1.0];
                    CGContextEndTransparencyLayer(cg);
                    CGContextRestoreGState(cg);
                } else {
                    [sym drawInRect:symRect];
                }
            }
        }
    }];
    rendered = [rendered imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (rendered) [pillCache setObject:rendered forKey:cacheKey];
    return rendered;
}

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
    void (^apply)(void) = ^{
        if (selected) {
            self->_editCheckmarkView.backgroundColor = accent;
            self->_editCheckmarkView.layer.borderWidth = 0.0;
            self->_editCheckmarkView.layer.borderColor = UIColor.clearColor.CGColor;
            self->_editCheckmarkIconView.tintColor = ink;
            self->_editCheckmarkIconView.alpha = 1.0;
        } else {
            self->_editCheckmarkView.backgroundColor = UIColor.clearColor;
            self->_editCheckmarkView.layer.borderWidth = 1.5;
            self->_editCheckmarkView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.35].CGColor;
            self->_editCheckmarkIconView.tintColor = ink;
            self->_editCheckmarkIconView.alpha = 0.0;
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
        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0.6 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_editCheckmarkView.transform = CGAffineTransformIdentity;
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
                    if (self->_committedFullSwipe) {
                        self->_rowContentView.frame = CGRectMake(-w, 0, w, self.bounds.size.height);
                    } else {
                        self->_rowContentView.frame = CGRectMake(self->_swipeOffsetX, 0, w, self.bounds.size.height);
                    }
                    [self layoutDeleteCapsule];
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
                    self->_rowContentView.frame = CGRectMake(kSwipeParkOffset, 0, w, self.bounds.size.height);
                    [self layoutDeleteCapsule];
                } completion:^(BOOL finished) {
                    if (finished && self->_isSwipeParked && !self->_isDeleting) {
                        [UIView animateWithDuration:0.20 animations:^{
                            self->_deleteCapsuleView.transform = CGAffineTransformMakeScale(0.97, 0.98);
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
    void (^apply)(void) = ^{
        self->_rowContentView.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);
        [self layoutDeleteCapsule];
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

    void (^triggerCollapse)(void) = ^{
        [self.delegate queueRowDidCommitDelete:self];
    };

    if (needsStretch) {
        _committedFullSwipe = YES;
        _swipeOffsetX = -w;
        [UIView animateWithDuration:0.135 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_rowContentView.frame = CGRectMake(-w - 20.0, 0, w, h);
            CGFloat capH = 46.0;
            CGFloat capY = (h - capH) * 0.5;
            CGFloat capW = w - 23.0;
            self->_deleteCapsuleView.frame = CGRectMake(12.0, capY, capW, capH);
            self->_deleteCapsuleView.layer.cornerRadius = capH * 0.5;
            self->_deleteCapsuleRim.frame = CGRectMake(0, capH - 2.0, capW, 2.0);
            self->_minusDiscView.center = CGPointMake(25.0, capH * 0.5);
        } completion:^(__unused BOOL finished) {
            triggerCollapse();
        }];
    } else {
        triggerCollapse();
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
    [UIView animateWithDuration:0.25 animations:^{
        self->_highlightBand.alpha = 0.0;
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

static char kClearPromptDimKey;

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

    // 4-Pill Playback Mode Bar (Pinned at top of viewport when scrolling)
    UIView *_pillsBarView;
    UIButton *_pillButtons[4];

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

    // Unified Clear Confirmation Prompt Overlay ("Are you sure you want to clear your queue/history?")
    UIControl *_clearPromptOverlay;
    UIView *_clearPromptDimView;
    UIView *_clearPromptShadowView;
    CAShapeLayer *_clearPromptShadowMask;
    UIView *_clearPromptCard;
    UIView *_clearPromptGlass;
    NSInteger _clearPromptGlassKind;
    UILabel *_clearPromptTitleLabel;
    UIControl *_clearPromptCancelControl;
    UIControl *_clearPromptConfirmControl;
    UILabel *_clearPromptConfirmLabel;
    BOOL _clearPromptIsForHistory;

    // Section 2B: Continue Playing Sticky Header & Rows
    UIView *_continueHeaderView;
    UIControl *_continueContextControl;
    UILabel *_continueTitleLabel;
    UILabel *_continueSubtitleLabel;
    UILabel *_emptyQueuePromptLabel;

    UIView *_queueRowsClipView;
    CAGradientLayer *_queueTopFadeMask;
    UIView *_queueRowsContainerView;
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
    BOOL _lastRenderedShuffling;
    BOOL _transitionArtHidden;
    BOOL _usingLivePlayerHeader;
    CGFloat _headerOpacity;

    // Cached Pill Render Size & Refresh Timer
    CGSize _lastPillRenderSize;
    NSTimer *_pillRefreshTimer;
    NSString *_lastSleepMenuKey;

    // Scroll Detent State (scrollY = 0 pt anchor, steady contentInset.top = histH with zero mid-drag mutation)
    CGFloat _dragStartOffsetY;
    BOOL _clampAtZeroOnDragOrDecel;
    BOOL _hasTriggeredHeaderDetentHaptic;
    BOOL _inertiaBroken;
    BOOL _adjustingContentOffset;
    UIImpactFeedbackGenerator *_headerDetentFeedback;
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

    // Cached Pill Slots & Prompt Generation
    NSArray<NSNumber *> *_cachedActivePillSlots;
    NSUInteger _clearPromptGeneration;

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
    NSMutableArray<SGRQueueRowView *> *_dyingContinueRows;
    NSMutableArray<SGRQueueRowView *> *_dyingRemoveRows;
    BOOL _animateNextBatchMoveSync;
    NSSet<NSString *> *_pendingMoveUpAnimatedKeys;
    NSAttributedString *_emptyPromptAutoplayOffText;
    NSAttributedString *_emptyPromptAutoplayOnText;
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
    BOOL includeOuter = _landscapeMode || SGRPlayerHideOuterControlsEnabled();
    if (_isPodcastMode) {
        if (!includeOuter) return SGRQueuePillNone;
        if (slot == 0) return SGRQueuePillSleepTimer;
        if (slot == 1) return SGRQueuePillSpeedPitch;
        return SGRQueuePillNone;
    }
    BOOL showAutoplay = SGRPlayerQueueShowAutoplayEnabled();
    BOOL showTransitions = SGRPlayerQueueShowTransitionsEnabled();
    if (includeOuter) {
        switch (slot) {
            case 0: return SGRQueuePillShuffle;
            case 1: return SGRQueuePillRepeat;
            case 2: return showAutoplay ? SGRQueuePillAutoplay : SGRQueuePillNone;
            case 3: return showTransitions ? SGRQueuePillTransitions : SGRQueuePillNone;
            default: return SGRQueuePillNone;
        }
    }
    switch (slot) {
        case 0: return showAutoplay ? SGRQueuePillAutoplay : SGRQueuePillNone;
        case 1: return showTransitions ? SGRQueuePillTransitions : SGRQueuePillNone;
        default: return SGRQueuePillNone;
    }
}

- (BOOL)hasActiveSleepTimerPill {
    BOOL timerActive = NO;
    SGRPlayerSleepTimerSummary(&timerActive);
    if (!timerActive) return NO;
    for (NSUInteger slot = 0; slot < 4; slot++) {
        if ([self effectivePillKindForSlot:slot] == SGRQueuePillSleepTimer) return YES;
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
}

- (void)stopPillRefreshTimer {
    [_pillRefreshTimer invalidate];
    _pillRefreshTimer = nil;
}

- (void)refreshActivePillSlotsCache {
    NSMutableArray<NSNumber *> *slots = [NSMutableArray arrayWithCapacity:4];
    for (NSUInteger i = 0; i < 4; i++) {
        if ([self effectivePillKindForSlot:i] != SGRQueuePillNone) {
            [slots addObject:@(i)];
        }
    }
    _cachedActivePillSlots = [slots copy];
}

- (void)handlePillsChanged:(__unused NSNotification *)note {
    [self refreshActivePillSlotsCache];
    _lastPillRenderSize = CGSizeZero;
    _lastSleepMenuKey = nil;
    _lastStateFingerprint = nil;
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
    if (visible && !_activeAutoplayToggleAnimation && !_draggingRow && !_isSettlingDrag && _activeDeleteAnimations == 0 && !SGRReduceMotion()) {
        BOOL sameNowPlaying = (_currentItem.uri.length > 0 && [session.nowPlayingItem.uri isEqualToString:_currentItem.uri]);
        BOOL becameAutoplayPopulated = (sameNowPlaying &&
                                        _futureItems.count == 0 &&
                                        session.continuePlayingItems.count > 0 &&
                                        autoplayOn &&
                                        _lastRenderedAutoplayOn &&
                                        (session.continuePlayingItems.firstObject.isAutoplay || SGRIsNonContextURI(session.activeContextURI)));
        if (becameAutoplayPopulated) {
            [self performAutoplayToggleTransitionToEnabled:YES];
            return;
        }
    }
    BOOL animateMove = (_animateNextBatchMoveSync && visible);
    BOOL animateShuffle = (visible && sessionShuffle != _lastRenderedShuffling);
    [self syncFromSessionAnimatedReorder:(animateShuffle || animateMove) forceRebuild:NO];
}

- (void)buildViewHierarchy {
    // Scrollable Queue Viewport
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

    // 3. Section 0: History Rows Clipping Plane & Transparent Sticky Header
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

    // 4. Section 1: Now Playing Card inside top-clipped plane (feathered top fade when scrolled)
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

    // Occasional negative-feedback X button synced from Spotify's live InformationElementsUnit
    _npDislikeButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npDislikeButton.backgroundColor = UIColor.clearColor;
    _npDislikeButton.hidden = YES;
    _npDislikeButton.accessibilityLabel = @"Hide this song";
    [_npDislikeButton addTarget:self action:@selector(handleNowPlayingDislikeTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npDislikeButton];

    // Spotify checkmark UI icon sized to match Apple Music's Now Playing star (~24pt visual span)
    _npStarButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npStarButton.backgroundColor = UIColor.clearColor;
    [_npStarButton addTarget:self action:@selector(handleNowPlayingStarTap) forControlEvents:UIControlEventTouchUpInside];
    [_npDetailsView addSubview:_npStarButton];

    // Bare white ellipsis button matching Apple Music's Now Playing mini-card; single-tap opens the full system menu
    _npMoreButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _npMoreButton.backgroundColor = UIColor.clearColor;
    _npMoreButton.accessibilityLabel = @"More options";
    UIImageSymbolConfiguration *moreCfg = [UIImageSymbolConfiguration configurationWithPointSize:19.5 weight:UIImageSymbolWeightSemibold];
    [_npMoreButton setImage:[[UIImage systemImageNamed:@"ellipsis" withConfiguration:moreCfg] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal] forState:UIControlStateNormal];
    [_npDetailsView addSubview:_npMoreButton];
    SGRPlayerMenuWatchProxy(_npMoreButton);

    // 5. Section 2A: User Queue ("Queue" + "Clear", manually queued tracks, and "+ Add Songs to Queue")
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

    // 6. Section 2B: Continue Playing Track Rows Clipping Plane & Sticky Continue Playing Header
    _queueRowsClipView = [[UIView alloc] initWithFrame:CGRectZero];
    _queueRowsClipView.clipsToBounds = YES;
    _queueRowsClipView.backgroundColor = UIColor.clearColor;
    _queueTopFadeMask = [self createSectionTopFadeMask];
    _queueRowsClipView.layer.mask = _queueTopFadeMask;
    [_scrollView addSubview:_queueRowsClipView];

    _queueRowsContainerView = [[UIView alloc] initWithFrame:CGRectZero];
    _queueRowsContainerView.backgroundColor = UIColor.clearColor;
    [_queueRowsClipView addSubview:_queueRowsContainerView];

    _continueHeaderView = [[UIView alloc] initWithFrame:CGRectZero];
    _continueHeaderView.backgroundColor = UIColor.clearColor;
    [_scrollView addSubview:_continueHeaderView];

    _pillsBarView = [[UIView alloc] initWithFrame:CGRectZero];
    _pillsBarView.backgroundColor = UIColor.clearColor;
    [_scrollView addSubview:_pillsBarView];

    for (NSUInteger i = 0; i < 4; i++) {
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
    _emptyQueuePromptLabel.numberOfLines = 2;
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
    [self configureEmptyQueuePromptForAutoplay:SGFlag(SGRKeyQueueAutoplay, YES)];
    [_scrollView addSubview:_emptyQueuePromptLabel];

    // Floating Edit Mode Bottom Toolbar (Move up, Remove)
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
                                                   tintColor:SGRQueueClearCoralColor()
                                                      action:@selector(handleEditBatchRemoveTap)
                                                  outContent:&removeContent];
    _editRemoveContent = removeContent;
    [_editToolbarView addSubview:_editRemoveButton];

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
    void (^apply)(void) = ^{
        self->_editMoveUpContent.alpha = targetAlpha;
        self->_editRemoveContent.alpha = targetAlpha;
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
        for (NSUInteger i = 0; i < s->_queueRowViews.count; i++) {
            SGRQueueRowView *r = s->_queueRowViews[i];
            r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
            [r setNeedsLayout];
            [r layoutIfNeeded];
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
    _clampAtZeroOnDragOrDecel = NO;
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
    _scrollView.contentInset = UIEdgeInsetsMake(histH, 0.0, 36.0, 0.0);
    CGFloat targetY = currentScrollOffset;
    if (targetY < -2.0 && histH > 0.0) {
        targetY += (kPortraitHistoryHeaderPinOffset - [self historyHeaderPinOffset]);
    }
    CGFloat minY = -histH;
    CGFloat maxY = (_scrollView.contentSize.height > 0.0 && _scrollView.bounds.size.height > 0.0)
        ? MAX(0.0, _scrollView.contentSize.height - _scrollView.bounds.size.height + 36.0)
        : MAX(0.0, targetY);
    CGFloat clampedY = MAX(minY, MIN(maxY, targetY));
    _scrollView.contentOffset = CGPointMake(0.0, clampedY);
    _hasPendingScrollOffset = NO;
    [self updateStickyHeadersAndClipping];
}

- (void)willMoveToWindow:(UIWindow *)newWindow {
    [super willMoveToWindow:newWindow];
    if (!newWindow) {
        if (_isEditMode) [self setEditMode:NO animated:NO];
        [self resetAutoplayToggleAnimationState];
        [self hideClearPromptImmediately];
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
    if (hidden && _clearPromptOverlay && !_clearPromptOverlay.hidden) {
        [self hideClearPromptImmediately];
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
    _clampAtZeroOnDragOrDecel = NO;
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
    NSMutableString *fp = [NSMutableString stringWithFormat:@"NP:%@|%@|M:%lu|P:%d|H:%lu|Q:%lu|N:%lu|S:%d|A:%d|HM:%ld|SS:%d|PB:%d%d%d|",
                           np.uri ?: @"", np.title ?: @"", (unsigned long)session.metadataRevision,
                           podcastMode ? 1 : 0, (unsigned long)hist.count, (unsigned long)uq.count, (unsigned long)next.count,
                           session.isShuffling ? 1 : 0, SGFlag(SGRKeyQueueAutoplay, YES) ? 1 : 0,
                           (long)SGRPlayerQueueHistoryMode(), SGRPlayerQueueSeparateSections() ? 1 : 0,
                           SGRPlayerHideOuterControlsEnabled() ? 1 : 0,
                           SGRPlayerQueueShowAutoplayEnabled() ? 1 : 0,
                           SGRPlayerQueueShowTransitionsEnabled() ? 1 : 0];
    for (NSUInteger i = 0; i < MIN((NSUInteger)40, uq.count); i++) {
        [fp appendFormat:@"Q%@:%@,", uq[i].key, uq[i].title ?: @""];
    }
    for (NSUInteger i = 0; i < MIN((NSUInteger)40, next.count); i++) {
        [fp appendFormat:@"%@:%@,", next[i].key, next[i].title ?: @""];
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
    UIView *addBtn = SGRPlayerInfoAddButton();
    NSString *liveURI = SGURIString(SGPlayerState().track.URI);
    if (addBtn && [addBtn isKindOfClass:UIControl.class] && (!liveURI.length || [liveURI isEqualToString:uri])) {
        return ((UIControl *)addBtn).isSelected;
    }
    return [[SGRQueueSession shared] isTrackSaved:uri];
}

- (void)applyNowPlayingSaveStateForURI:(NSString *)trackURI {
    NSString *uri = trackURI ?: @"";
    BOOL isSaved = [self isNowPlayingTrackSavedForURI:uri];
    UIView *banBtn = (uri.length > 0) ? SGRPlayerInfoDislikeButton() : nil;
    BOOL nextDislikeHidden = (banBtn == nil);
    NSString *banLabel = (!nextDislikeHidden && banBtn.accessibilityLabel.length) ? banBtn.accessibilityLabel : @"";
    BOOL banSelected = (!nextDislikeHidden && [banBtn isKindOfClass:UIControl.class]) ? ((UIControl *)banBtn).isSelected : NO;
    NSString *stateKey = [NSString stringWithFormat:@"%@|%d|%d|%d|%@", uri, isSaved ? 1 : 0, nextDislikeHidden ? 1 : 0, banSelected ? 1 : 0, banLabel];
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

- (NSArray<SGRQueueRowView *> *)reconcileContinueRowsForWidth:(CGFloat)w
                                                   animateKept:(BOOL)animateKept
                                                  hideInserted:(BOOL)hideInserted
                                                   hasInserted:(BOOL *)outHasInserted {
    [self cleanupDyingContinueRows];

    NSMutableDictionary<NSString *, SGRQueueRowView *> *nextQueueMap = [NSMutableDictionary dictionaryWithCapacity:_futureItems.count];
    NSMutableArray<SGRQueueRowView *> *nextQueueViews = [NSMutableArray arrayWithCapacity:_futureItems.count];
    BOOL anyInserted = NO;

    for (NSUInteger i = 0; i < _futureItems.count; i++) {
        SGRQueueItem *it = _futureItems[i];
        SGRQueueRowView *row = _queueRowsByKey[it.key];
        CGRect targetFrame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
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

    if (shouldAnimate) {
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
            for (NSUInteger i = 0; i < s->_queueRowViews.count; i++) {
                SGRQueueRowView *r = s->_queueRowViews[i];
                r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
                r.alpha = 1.0;
            }
            for (SGRQueueRowView *oldRow in removedRows) {
                oldRow.alpha = 0.0;
            }
            [s updateStickyHeadersAndClipping];
        } completion:^(__unused BOOL finished) {
            for (SGRQueueRowView *oldRow in removedRows) {
                [oldRow removeFromSuperview];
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
    }
}

#pragma mark - Layout, Sticky Headers & Feathered Clipping Planes

- (void)configureEmptyQueuePromptForAutoplay:(BOOL)autoplayOn {
    NSInteger mode = autoplayOn ? 1 : 0;
    if (_emptyPromptConfiguredMode == mode) return;
    NSAttributedString *target = autoplayOn ? _emptyPromptAutoplayOnText : _emptyPromptAutoplayOffText;
    if (!target) return;
    _emptyPromptConfiguredMode = mode;
    _emptyQueuePromptLabel.attributedText = target;
    _emptyQueuePromptLabel.accessibilityLabel = autoplayOn
        ? @"There\u2019s no music in the queue."
        : @"To keep music playing, turn on AutoPlay.";
}

- (void)cleanupDyingContinueRows {
    for (SGRQueueRowView *oldRow in _dyingContinueRows) {
        [oldRow removeFromSuperview];
    }
    [_dyingContinueRows removeAllObjects];
    _dyingContinueRowsCount = 0;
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
    _emptyQueuePromptLabel.alpha = 1.0;
}

- (void)placeEmptyQueuePromptForWidth:(CGFloat)w {
    _emptyQueuePromptLabel.bounds = CGRectMake(0.0, 0.0, 300.0, 56.0);
    CGFloat portraitCenterY = [self firstSectionHeaderNaturalDocY] + 95.0;
    _emptyQueuePromptLabel.center = CGPointMake(w * 0.5, _landscapeMode ? 185.0 : portraitCenterY);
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
    if (histH > 0.0 && (_scrollView.isTracking || _scrollView.isDecelerating)) return;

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
    // Tight transition fade ending cleanly at the progress bar track top (Apple Music parity)
    CGFloat fadeH      = _landscapeMode ? 44.0 : 38.0;
    CGFloat locStart   = MAX(0.0, MIN(1.0, (viewportH - fadeH) / viewportH));
    CGFloat locMid     = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.52) / viewportH));
    CGFloat locEnd     = MAX(0.0, MIN(1.0, (viewportH - fadeH * 0.18) / viewportH));
    _bottomFadeMask.locations = @[@0.0, @(locStart), @(locMid), @(locEnd), @1.0];
    [CATransaction commit];

    CGFloat targetScrollOffset = _hasPendingScrollOffset ? _pendingScrollOffset : [self currentScrollOffset];
    BOOL hadPending = _hasPendingScrollOffset;

    _scrollView.frame = _viewportClipView.bounds;
    _scrollView.verticalScrollIndicatorInsets = UIEdgeInsetsMake(0.0, 0.0, 0.0, _landscapeMode ? 18.0 : 0.0);

    // Section 1: Now Playing Card subviews (Portrait mirrors sg_info's exact live geometry, fonts & controls; Landscape keeps compact layout)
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

    CGFloat moreW = 44.0;
    CGFloat starW = 44.0;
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

    // Section 2 Header subviews: pills stretched evenly across [margin .. w - margin] + Continue Playing title & subtitle
    NSArray<NSNumber *> *activeSlots = [self activePillSlots];
    NSUInteger numPills = activeSlots.count;
    for (NSUInteger i = 0; i < 4; i++) {
        _pillButtons[i].hidden = YES;
    }
    CGFloat pillW = _landscapeMode ? 83.0 : 72.5;
    if (numPills > 0) {
        CGFloat pillGap = 12.0;
        pillW = floor(((w - margin * 2.0 - pillGap * (numPills - 1)) / (CGFloat)numPills) * 4.0) * 0.25;
        for (NSUInteger idx = 0; idx < numPills; idx++) {
            NSUInteger slot = [activeSlots[idx] unsignedIntegerValue];
            UIButton *p = _pillButtons[slot];
            p.hidden = NO;
            p.bounds = CGRectMake(0.0, 0.0, pillW, 38.0);
            p.center = CGPointMake(margin + idx * (pillW + pillGap) + pillW * 0.5, 19.0);
        }
    }
    CGSize pillSize = CGSizeMake(pillW, 38.0);
    if (!CGSizeEqualToSize(pillSize, _lastPillRenderSize)) {
        _lastPillRenderSize = pillSize;
        [self updatePlaybackPillsWithState:SGPlayerState()];
    }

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

    // Section 2A ("Queue" + "Clear" / "Edit" / "Done") header subviews:
    BOOL isDJ = SGRIsDJSession();
    CGFloat editW = 44.0;
    CGFloat doneW = 48.0;
    CGFloat clearW = 48.0;
    CGFloat djW = 120.0;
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
        if (isDJ) {
            _nextDJSetButton.hidden = NO;
            _nextDJSetButton.frame = CGRectMake(rightMargin - editW - 10.0 - djW, -1.33, djW, 30.0);
        } else {
            _nextDJSetButton.hidden = YES;
        }
    }

    // Section 2B ("Continue Playing" + "From ...") header subviews:
    BOOL showContinueFallbackDone = (hasUserQueue && hasContinue && _isEditMode && _userQueueHeaderView.alpha < 0.35);
    CGFloat continueRightReserve = hasUserQueue
        ? (showContinueFallbackDone ? (doneW + 8.0) : 0.0)
        : (_isEditMode ? (doneW + 8.0 + clearW + 8.0) : (isDJ ? 180.0 : 60.0));
    CGFloat contContextW = MAX(80.0, w - margin * 2.0 - continueRightReserve);
    _continueTitleLabel.frame = CGRectMake(margin, separateSections ? 0.0 : 3.0, contContextW, separateSections ? 21.0 : 22.0);
    _continueSubtitleLabel.frame = CGRectMake(margin, 20.2, contContextW, 17.0);
    _continueContextControl.frame = CGRectMake(margin, 0.0, contContextW, 38.0);
    _continueContextControl.userInteractionEnabled = !_isEditMode;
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
            if (isDJ) {
                _nextDJSetContinueButton.hidden = NO;
                _nextDJSetContinueButton.frame = CGRectMake(rightMargin - editW - 10.0 - djW, -1.33, djW, 30.0);
            } else {
                _nextDJSetContinueButton.hidden = YES;
            }
        }
    } else {
        _continueEditButton.hidden = YES;
        _continueClearButton.hidden = YES;
        _continueDoneButton.hidden = !showContinueFallbackDone;
        _nextDJSetContinueButton.hidden = YES;
    }

    // Section 0 Header subviews: "History" + "Clear" aligned to [margin .. w - margin]
    _historyTitleLabel.frame = CGRectMake(margin, 3.0, 140.0, 22.0);
    _historyClearButton.hidden = (SGRPlayerQueueHistoryMode() == SGRQueueHistoryModePreviousTracks || _historyItems.count == 0);
    _historyClearButton.frame = CGRectMake(w - margin - 56.0, -8.33, 56.0, 44.0);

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
    [self layoutRowViews:_queueRowViews pitch:kQueueRowPitch width:w skipDragging:YES];

    CGFloat totalBottom = 0.0;
    if (hasContinue) {
        NSUInteger activeOrFadingCount = (_activeAutoplayToggleAnimation && _dyingContinueRowsCount > _queueRowViews.count)
            ? _dyingContinueRowsCount : MAX((NSUInteger)1, _queueRowViews.count);
        totalBottom = [self continueRowsStartDocY] + activeOrFadingCount * kQueueRowPitch + 24.0;
    } else if (_activeAutoplayToggleAnimation && _animatingAutoplayFadeOut && _dyingContinueRowsCount > 0) {
        totalBottom = [self continueRowsStartDocY] + _dyingContinueRowsCount * kQueueRowPitch + 24.0;
    } else if (hasUserQueue) {
        totalBottom = [self userQueueRowsStartDocY] + _userQueueRowViews.count * kQueueRowPitch + 48.0 + 24.0;
    } else {
        totalBottom = [self continueRowsStartDocY] + kQueueRowPitch + 24.0;
    }
    CGFloat minScrollContentH = MAX(viewportH + 92.0, totalBottom);
    _scrollView.contentSize = CGSizeMake(w, minScrollContentH);
    CGFloat histH = [self historyTotalHeight];
    _scrollView.contentInset = UIEdgeInsetsMake(histH, 0.0, 36.0, 0.0);

    if (!_activeAutoplayToggleAnimation && (hadPending || !_didSetInitialOffset || (!_scrollView.isTracking && !_scrollView.isDecelerating))) {
        _didSetInitialOffset = YES;
        _hasPendingScrollOffset = NO;
        [self setCurrentScrollOffset:targetScrollOffset];
    }

    if (_clearPromptOverlay && !_clearPromptOverlay.hidden) {
        [self layoutClearPromptOverlay];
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
    BOOL hasPills = ([self activePillSlots].count > 0);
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

- (NSArray<NSNumber *> *)activePillSlots {
    if (!_cachedActivePillSlots) [self refreshActivePillSlotsCache];
    return _cachedActivePillSlots;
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
    BOOL hasPills = ([self activePillSlots].count > 0);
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
        NSUInteger rowCountForClip = hasContinue ? _queueRowViews.count : _dyingContinueRowsCount;
        if (_activeAutoplayToggleAnimation && _dyingContinueRowsCount > rowCountForClip) {
            rowCountForClip = _dyingContinueRowsCount;
        }
        CGFloat contBotDocY = rowsStartY + rowCountForClip * kQueueRowPitch + 120.0;
        CGFloat contClipH   = MAX(0.0, contBotDocY - contClipTop);
        _queueRowsClipView.bounds = CGRectMake(0.0, 0.0, w, contClipH);
        _queueRowsClipView.center = CGPointMake(w * 0.5, contClipTop + contClipH * 0.5);
        [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
        _queueRowsContainerView.frame = CGRectMake(0.0, rowsStartY - contClipTop, w, rowCountForClip * kQueueRowPitch);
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

#pragma mark - Scroll-Stop Detent at scrollY = 0 pt

- (BOOL)scrollViewShouldScrollToTop:(UIScrollView *)scrollView {
    _clampAtZeroOnDragOrDecel = NO;
    [scrollView setContentOffset:CGPointZero animated:YES];
    return NO;
}

- (UIImpactFeedbackGenerator *)headerDetentFeedback {
    if (!_headerDetentFeedback) {
        if (@available(iOS 13.0, *)) {
            _headerDetentFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft];
        } else {
            _headerDetentFeedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        }
    }
    return _headerDetentFeedback;
}

- (void)triggerHeaderDetentHapticOnce {
    if (_hasTriggeredHeaderDetentHaptic) return;
    _hasTriggeredHeaderDetentHaptic = YES;
    UIImpactFeedbackGenerator *gen = [self headerDetentFeedback];
    if (@available(iOS 13.0, *)) {
        [gen impactOccurredWithIntensity:0.45];
    } else {
        [gen impactOccurred];
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    _adjustingContentOffset = NO;
    _dragStartOffsetY = scrollView.contentOffset.y;
    _clampAtZeroOnDragOrDecel = (fabs(_dragStartOffsetY) > 2.0);
    _hasTriggeredHeaderDetentHaptic = NO;
    _inertiaBroken = (fabs(_dragStartOffsetY) > 2.0);
    [[self headerDetentFeedback] prepare];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (_adjustingContentOffset) return;
    CGFloat y = scrollView.contentOffset.y;

    // 1. Scrolling INTO place (returning toward scrollY = 0 from either direction)
    if (_clampAtZeroOnDragOrDecel) {
        BOOL crossedFromBelow = (_dragStartOffsetY > 2.0 && (y <= 0.0 || (!scrollView.isTracking && y <= 0.5)));
        BOOL crossedFromAbove = (_dragStartOffsetY < -2.0 && (y >= 0.0 || (!scrollView.isTracking && y >= -0.5)));
        if (crossedFromBelow || crossedFromAbove) {
            [self triggerHeaderDetentHapticOnce];
            if (!scrollView.isTracking) {
                _clampAtZeroOnDragOrDecel = NO;
            }
            if (!CGPointEqualToPoint(scrollView.contentOffset, CGPointZero)) {
                _adjustingContentOffset = YES;
                scrollView.contentOffset = CGPointZero;
                _adjustingContentOffset = NO;
            }
            [self updateStickyHeadersAndClipping];
            return;
        }
    }

    // 2. Scrolling OUT OF place (starting near home scrollY = 0)
    // Damps cumulative pan translation until the 22pt breakaway detent so gentle drags don't compound-stall,
    // while fast swipes glide unimpeded and still note breakaway with the same subtle tap.
    if (scrollView.isTracking && fabs(_dragStartOffsetY) <= 2.0 && !_inertiaBroken) {
        CGPoint vel = [scrollView.panGestureRecognizer velocityInView:self];
        CGPoint trans = [scrollView.panGestureRecognizer translationInView:self];
        CGFloat rawDeltaY = -trans.y;
        CGFloat histH = [self historyTotalHeight];
        CGFloat maxScrollY = MAX(0.0, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.size.height);
        BOOL canScrollDir = (rawDeltaY < 0.0) ? (histH > 0.0) : (maxScrollY > 2.0);
        if (canScrollDir) {
            BOOL isGentle = (fabs(vel.y) < 280.0);
            if (isGentle) {
                if (fabs(rawDeltaY) < 22.0) {
                    CGFloat dampedY = _dragStartOffsetY + rawDeltaY * 0.35;
                    if (fabs(dampedY - y) > 0.25) {
                        _adjustingContentOffset = YES;
                        scrollView.contentOffset = CGPointMake(0.0, dampedY);
                        _adjustingContentOffset = NO;
                        [self updateStickyHeadersAndClipping];
                        return;
                    }
                } else {
                    _inertiaBroken = YES;
                    [self triggerHeaderDetentHapticOnce];
                }
            } else if (fabs(rawDeltaY) >= 12.0 || fabs(y - _dragStartOffsetY) >= 12.0) {
                _inertiaBroken = YES;
                [self triggerHeaderDetentHapticOnce];
            }
        }
    }

    [self updateStickyHeadersAndClipping];
}

- (void)scrollViewDidEndDecelerating:(__unused UIScrollView *)scrollView {
    _clampAtZeroOnDragOrDecel = NO;
    _inertiaBroken = NO;
    _hasTriggeredHeaderDetentHaptic = NO;
    [self applyHistoryInsetPreservingOffset];
}

- (void)scrollViewDidEndDragging:(__unused UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if (!decelerate) {
        _clampAtZeroOnDragOrDecel = NO;
        _inertiaBroken = NO;
        _hasTriggeredHeaderDetentHaptic = NO;
        [self applyHistoryInsetPreservingOffset];
    }
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView withVelocity:(CGPoint)velocity targetContentOffset:(inout CGPoint *)targetContentOffset {
    CGFloat histH = [self historyTotalHeight];
    if (histH <= 0.0) {
        if (targetContentOffset->y < 0.0) {
            targetContentOffset->y = 0.0;
            _clampAtZeroOnDragOrDecel = YES;
        }
        return;
    }

    CGFloat currentY = scrollView.contentOffset.y;

    // Case 1: Dragging started inside "Continue Playing" (_dragStartOffsetY > 2.0) -> clamp deceleration cleanly at 0
    if (_dragStartOffsetY > 2.0) {
        if (targetContentOffset->y < 0.0) {
            targetContentOffset->y = 0.0;
            _clampAtZeroOnDragOrDecel = YES;
        }
        return;
    }

    NSInteger maxTopRowIndex = MAX((NSInteger)0, (NSInteger)_historyItems.count - 2);
    CGFloat maxHistoryStopY = -histH + maxTopRowIndex * kHistoryRowPitch;
    CGFloat (^snapHistoryY)(CGFloat) = ^CGFloat(CGFloat targetY) {
        CGFloat rawY = MIN(maxHistoryStopY, MAX(-histH, targetY));
        NSInteger rowIdx = MAX((NSInteger)0, MIN(maxTopRowIndex, (NSInteger)llround((rawY + histH) / kHistoryRowPitch)));
        return -histH + rowIdx * kHistoryRowPitch;
    };

    // Case 2: Dragging started at rest near 0 (_dragStartOffsetY >= -2.0).
    if (_dragStartOffsetY >= -2.0) {
        BOOL crossedIntoHistory = (_inertiaBroken && currentY < -6.0 && velocity.y <= 0.08);
        if (crossedIntoHistory || (currentY < -22.0 && velocity.y <= 0.08) || targetContentOffset->y < -22.0) {
            targetContentOffset->y = snapHistoryY(targetContentOffset->y);
            _clampAtZeroOnDragOrDecel = NO;
        } else if (targetContentOffset->y < 0.0) {
            targetContentOffset->y = 0.0;
            _clampAtZeroOnDragOrDecel = YES;
        } else if (!_inertiaBroken && fabs(velocity.y) < 0.2 && fabs(targetContentOffset->y) < 22.0) {
            targetContentOffset->y = 0.0;
        }
        return;
    }

    // Case 3: Swiping or scrolling inside History (_dragStartOffsetY < -2.0)
    if (_dragStartOffsetY < -2.0) {
        if (velocity.y > 0.05 || targetContentOffset->y > maxHistoryStopY + 18.0 || targetContentOffset->y > 0.0) {
            targetContentOffset->y = 0.0;
            _clampAtZeroOnDragOrDecel = YES;
        } else {
            targetContentOffset->y = snapHistoryY(targetContentOffset->y);
            _clampAtZeroOnDragOrDecel = NO;
        }
        return;
    }
}

#pragma mark - Configurable Playback Mode Bar & Actions

- (void)stylePill:(UIButton *)pill active:(BOOL)active symbol:(NSString *)symbol text:(NSString *)text isTransitions:(BOOL)isTransitions {
    CGSize sz = pill.bounds.size;
    if (sz.width < 10.0 || sz.height < 10.0) {
        CGFloat w = MAX(320.0, self.bounds.size.width);
        CGFloat margin = [self sideMargin];
        NSUInteger count = MAX((NSUInteger)1, [self activePillSlots].count);
        CGFloat gap = 12.0;
        sz = CGSizeMake(floor(((w - margin * 2.0 - gap * (count - 1)) / (CGFloat)count) * 4.0) * 0.25, 38.0);
    }
    UIImage *bgImg = SGRRenderPillCapsuleImage(sz, active, symbol, text, isTransitions);
    [pill setBackgroundImage:bgImg forState:UIControlStateNormal];
    [pill setBackgroundImage:bgImg forState:UIControlStateHighlighted];
    [pill setImage:nil forState:UIControlStateNormal];
}

- (void)stylePill:(UIButton *)pill active:(BOOL)active symbol:(NSString *)symbol isTransitions:(BOOL)isTransitions {
    [self stylePill:pill active:active symbol:symbol text:nil isTransitions:isTransitions];
}

- (void)updatePlaybackPillsWithState:(SPTPlayerState *)state {
    BOOL podcastMode = SGRIsPodcastState(state, _currentItem, [SGRQueueSession shared].activeContextURI);
    if (podcastMode != _isPodcastMode) {
        _isPodcastMode = podcastMode;
        [self refreshActivePillSlotsCache];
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
    for (NSUInteger slot = 0; slot < 4; slot++) {
        UIButton *pill = _pillButtons[slot];
        SGRQueuePillKind kind = [self effectivePillKindForSlot:slot];
        switch (kind) {
            case SGRQueuePillShuffle:
                [self stylePill:pill active:shuffling symbol:@"shuffle" isTransitions:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Shuffle";
                pill.accessibilityValue = shuffling ? @"On" : @"Off";
                break;
            case SGRQueuePillRepeat:
                [self stylePill:pill active:(repeatTrack || repeatContext) symbol:(repeatTrack ? @"repeat.1" : @"repeat") isTransitions:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Repeat";
                pill.accessibilityValue = repeatTrack ? @"Repeat One" : (repeatContext ? @"Repeat All" : @"Off");
                break;
            case SGRQueuePillAutoplay:
                [self stylePill:pill active:SGFlag(SGRKeyQueueAutoplay, YES) symbol:@"infinity" isTransitions:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Autoplay";
                pill.accessibilityValue = SGFlag(SGRKeyQueueAutoplay, YES) ? @"On" : @"Off";
                break;
            case SGRQueuePillTransitions: {
                SGTransitionSettings ts = {0};
                BOOL transActive = SGTransitionSettingsRead(&ts) ? (ts.automix || ts.crossfade) : SGFlag(SGKeyAutoMix, NO);
                [self stylePill:pill active:transActive symbol:nil isTransitions:YES];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Transitions";
                pill.accessibilityValue = transActive ? @"On" : @"Off";
                break;
            }
            case SGRQueuePillSleepTimer: {
                BOOL timerActive = NO;
                NSString *sleepSummary = SGRPlayerSleepTimerSummary(&timerActive);
                [self stylePill:pill active:timerActive symbol:(timerActive ? @"moon.zzz.fill" : @"moon.zzz") isTransitions:NO];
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
                    [self stylePill:pill active:spActive symbol:nil text:speedText isTransitions:NO];
                    pill.showsMenuAsPrimaryAction = NO;
                    pill.menu = nil;
                    pill.accessibilityLabel = @"Playback speed";
                    pill.accessibilityValue = speedText;
                    break;
                }
                BOOL spActive = (SGPlayerSpeedAllowed() && fabs(SGPlayerSpeed() - 1.0) >= 0.01) ||
                                (SGPlayerPitchAvailable() && SGPlayerPitch() != 0) ||
                                (SGPlayerReverb() > 0);
                [self stylePill:pill active:spActive symbol:@"slider.horizontal.3" text:nil isTransitions:NO];
                pill.showsMenuAsPrimaryAction = NO;
                pill.menu = nil;
                pill.accessibilityLabel = @"Speed and pitch";
                pill.accessibilityValue = spActive ? @"Active" : @"Normal";
                break;
            }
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
                SGPlayerShowSpeedPitchPanel(pill);
            }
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
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self updatePlaybackPillsWithState:SGPlayerState()];
    });
}

- (void)animateAutoplayPillVisualTransitionWithState:(SPTPlayerState *)state {
    for (NSUInteger slot = 0; slot < 4; slot++) {
        if ([self effectivePillKindForSlot:slot] == SGRQueuePillAutoplay) {
            UIButton *pill = _pillButtons[slot];
            [UIView transitionWithView:pill
                              duration:0.18
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                            animations:^{
                [self updatePlaybackPillsWithState:state];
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
    _emptyQueuePromptLabel.alpha = 1.0;
    _emptyQueuePromptLabel.hidden = !isNowEmpty;
    [self setNeedsLayout];
    [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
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

    BOOL hasUserQueue = (session.userQueuedItems.count > 0);
    BOOL hasFuture = (session.continuePlayingItems.count > 0);
    BOOL isNowEmpty = (!hasUserQueue && !hasFuture);

    _lastStateFingerprint = [self fingerprintForSession:session];
    _lastRenderedShuffling = session.isShuffling;
    _lastRenderedAutoplayOn = autoplayOn;

    // 1. Both before and after have no Continue Playing tracks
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
                [self configureEmptyQueuePromptForAutoplay:autoplayOn];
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

    if (hadFuture && hasFuture && !anyInserted && removedRows.count == 0) {
        // Nothing in Continue Playing changed (e.g. mid-album before tail autoplay)
        _activeAutoplayToggleAnimation = NO;
        _animatingAutoplayReveal = NO;
        _animatingAutoplayFadeOut = NO;
        for (NSUInteger i = 0; i < _queueRowViews.count; i++) {
            SGRQueueRowView *r = _queueRowViews[i];
            r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
            r.alpha = 1.0;
        }
        [self setNeedsLayout];
        [self layoutIfNeeded];
        return;
    }

    if (removedRows.count > 0) {
        [_dyingContinueRows addObjectsFromArray:removedRows];
        _dyingContinueRowsCount = prevFutureCount;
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
    BOOL hasPills = ([self activePillSlots].count > 0);
    CGFloat pillsPinDocY = MAX([self pillsBarTopDocY], scrollY + pinOffset);
    CGFloat subHeaderPinTop = pillsPinDocY + (hasPills ? [self firstSectionHeaderOffset] : 0.0);
    CGFloat contHdrDocY = MAX([self continueHeaderNaturalDocY], subHeaderPinTop);
    CGFloat continueHdrH = hasUserQueue ? kContinueAfterQueueHeaderHeight : [self continueSectionHeaderHeight];

    __weak typeof(self) weakSelf = self;

    if (becamePopulatedFromNoContinue) {
        // 2. Apple Music Turn-ON reveal: empty prompt fades out quickly (0.08s),
        // Continue Playing header clips downward (0.03s delay, 0.25s), rows fade in at final Y (0.03s delay, 0.25s).
        _queueRowsClipView.hidden = NO;
        _queueRowsClipView.alpha = 1.0;

        _continueHeaderView.hidden = NO;
        _continueTitleLabel.hidden = NO;
        _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
        _continueHeaderView.clipsToBounds = YES;
        _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, 0.0);
        _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY);
        _continueHeaderView.alpha = 0.0;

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
    } else if (becameNoContinueFromPopulated) {
        // 3. Apple Music Turn-OFF fade-out: header fades (0.12s), outgoing rows fade out cleanly (0.24s),
        // scrollOffset glides back into range if needed, and empty prompt fades in (0.06s delay, 0.22s).
        _continueHeaderView.hidden = NO;
        _continueTitleLabel.hidden = NO;
        _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
        _continueHeaderView.clipsToBounds = NO;
        _queueRowsClipView.hidden = NO;
        _queueRowsClipView.alpha = 1.0;

        CGFloat fadeH = [self sectionTopFadeHeight];
        CGFloat prevContClipTop = contHdrDocY + prevContinueHdrH - fadeH;
        CGFloat prevContBotDocY = prevContinueRowsStartY + prevFutureCount * kQueueRowPitch + 120.0;
        CGFloat prevContClipH = MAX(0.0, prevContBotDocY - prevContClipTop);
        _continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, prevContinueHdrH);
        _continueHeaderView.center = CGPointMake(w * 0.5, contHdrDocY + prevContinueHdrH * 0.5);
        _queueRowsClipView.bounds = CGRectMake(0.0, 0.0, w, prevContClipH);
        _queueRowsClipView.center = CGPointMake(w * 0.5, prevContClipTop + prevContClipH * 0.5);
        [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
        _queueRowsContainerView.frame = CGRectMake(0.0, prevContinueRowsStartY - prevContClipTop, w, prevFutureCount * kQueueRowPitch);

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
            if (adjustScroll) {
                s->_clampAtZeroOnDragOrDecel = NO;
                s->_scrollView.contentOffset = CGPointMake(0.0, targetScrollY);
                [s updateStickyHeadersAndClipping];
            }
        } completion:^(__unused BOOL finished) {
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            for (SGRQueueRowView *oldRow in fadingRows) {
                [oldRow removeFromSuperview];
            }
            [s->_dyingContinueRows removeObjectsInArray:fadingRows];
            if (!isNowEmpty) {
                [s completeAutoplayToggleAnimationForGeneration:gen];
            }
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
                [weakSelf completeAutoplayToggleAnimationForGeneration:gen];
            }];
        }
    } else {
        // 4. Context tracks remain + tail Autoplay rows added or removed
        _continueHeaderView.hidden = NO;
        _continueTitleLabel.hidden = NO;
        _continueSubtitleLabel.hidden = !SGRPlayerQueueSeparateSections();
        _continueHeaderView.alpha = 1.0;
        _queueRowsClipView.hidden = NO;
        _queueRowsClipView.alpha = 1.0;
        _emptyQueuePromptLabel.hidden = YES;
        _emptyQueuePromptLabel.alpha = 1.0;

        CGFloat viewportH = MAX(100.0, _scrollView.bounds.size.height);
        CGFloat newBottom = [self continueRowsStartDocY] + MAX((NSUInteger)1, _queueRowViews.count) * kQueueRowPitch + 24.0;
        CGFloat newContentH = MAX(viewportH + 92.0, newBottom);
        CGFloat newMaxY = MAX(0.0, newContentH - viewportH + 36.0);
        BOOL adjustScroll = (scrollY > newMaxY);
        CGFloat targetScrollY = adjustScroll ? newMaxY : scrollY;

        NSArray<SGRQueueRowView *> *fadingRows = [_dyingContinueRows copy];

        [UIView animateWithDuration:0.26
                              delay:0.0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_autoplayToggleGeneration != gen) return;
            for (NSUInteger i = 0; i < s->_queueRowViews.count; i++) {
                SGRQueueRowView *r = s->_queueRowViews[i];
                r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
                r.alpha = 1.0;
            }
            for (SGRQueueRowView *oldRow in fadingRows) {
                oldRow.alpha = 0.0;
            }
            if (adjustScroll) {
                s->_clampAtZeroOnDragOrDecel = NO;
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
        BOOL wasSaved = [[SGRQueueSession shared] isTrackSaved:trackURI];
        [[SGRQueueSession shared] setTrackURI:trackURI saved:!wasSaved];
        [self updateNowPlayingSaveStateOnly];
    }

    [UIView animateWithDuration:0.12 animations:^{
        self->_npStarButton.transform = CGAffineTransformMakeScale(1.18, 1.18);
    } completion:^(__unused BOOL finished) {
        [UIView animateWithDuration:0.15 animations:^{
            self->_npStarButton.transform = CGAffineTransformIdentity;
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

static UIColor *SGRQueueClearCoralColor(void) {
    return [UIColor colorWithRed:(255.0 / 255.0) green:(115.0 / 255.0) blue:(120.0 / 255.0) alpha:1.0];
}

- (UIControl *)createClearPromptCapsuleWithFrame:(CGRect)frame
                                           title:(NSString *)title
                                           color:(UIColor *)color
                                          action:(SEL)action
                                        outLabel:(UILabel * __strong *)outLabel {
    UIControl *ctrl = [[UIControl alloc] initWithFrame:frame];
    ctrl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    ctrl.layer.cornerRadius = frame.size.height * 0.5;
    ctrl.layer.cornerCurve = kCACornerCurveContinuous;
    ctrl.clipsToBounds = YES;
    ctrl.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    ctrl.isAccessibilityElement = YES;
    ctrl.accessibilityLabel = title;
    ctrl.accessibilityTraits = UIAccessibilityTraitButton;
    [ctrl addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [ctrl addTarget:self action:@selector(handlePromptCapsuleTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [ctrl addTarget:self action:@selector(handlePromptCapsuleTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];

    UIView *highlightView = [[UIView alloc] initWithFrame:ctrl.bounds];
    highlightView.tag = 8881;
    highlightView.backgroundColor = UIColor.clearColor;
    highlightView.layer.cornerRadius = frame.size.height * 0.5;
    highlightView.layer.cornerCurve = kCACornerCurveContinuous;
    highlightView.clipsToBounds = YES;
    highlightView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    highlightView.userInteractionEnabled = NO;
    [ctrl addSubview:highlightView];

    UILabel *lbl = [[UILabel alloc] initWithFrame:ctrl.bounds];
    lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.userInteractionEnabled = NO;
    lbl.attributedText = [[NSAttributedString alloc] initWithString:title attributes:@{
        NSFontAttributeName: SGRQueueDisplayFont(17.0, UIFontWeightSemibold),
        NSForegroundColorAttributeName: color,
        NSKernAttributeName: @(-0.35),
    }];
    [ctrl addSubview:lbl];
    if (outLabel) *outLabel = lbl;
    return ctrl;
}

- (void)handlePromptCapsuleTouchDown:(UIControl *)sender {
    UIView *hl = [sender viewWithTag:8881];
    [UIView animateWithDuration:0.08 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        if (hl) hl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    } completion:nil];
}

- (void)handlePromptCapsuleTouchUp:(UIControl *)sender {
    UIView *hl = [sender viewWithTag:8881];
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        if (hl) hl.backgroundColor = UIColor.clearColor;
    } completion:nil];
}

- (void)layoutClearPromptButtonsForCardWidth:(CGFloat)cardW {
    if (!_clearPromptCancelControl || !_clearPromptConfirmControl) return;
    CGFloat sideMargin = 16.0;
    CGFloat gap = 24.0;
    CGFloat btnW = (cardW - (sideMargin * 2.0) - gap) * 0.5;
    CGFloat btnH = 46.0;
    CGFloat btnY = 84.0;
    _clearPromptCancelControl.frame = CGRectMake(sideMargin, btnY, btnW, btnH);
    _clearPromptConfirmControl.frame = CGRectMake(sideMargin + btnW + gap, btnY, btnW, btnH);
}

- (void)resetPromptCapsuleControl:(UIControl *)ctrl {
    if (!ctrl) return;
    ctrl.transform = CGAffineTransformIdentity;
    ctrl.alpha = 1.0;
    ctrl.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    UIView *hl = [ctrl viewWithTag:8881];
    if (hl) hl.backgroundColor = UIColor.clearColor;
}

- (void)ensureClearPromptGlassMaterial {
    if (!_clearPromptCard) return;
    NSInteger targetKind = SGRReduceTransparency() ? 2 : (SGUseLegacyGlass() ? 1 : 0);
    if (_clearPromptGlass && _clearPromptGlassKind == targetKind) {
        if (_clearPromptGlass.superview != _clearPromptCard || _clearPromptCard.subviews.firstObject != _clearPromptGlass) {
            [_clearPromptCard insertSubview:_clearPromptGlass atIndex:0];
        }
        return;
    }
    if (_clearPromptGlass) {
        [_clearPromptGlass removeFromSuperview];
        _clearPromptGlass = nil;
    }
    _clearPromptGlassKind = targetKind;
    if (targetKind == 2) {
        UIView *solid = [[UIView alloc] initWithFrame:_clearPromptCard.bounds];
        solid.backgroundColor = [UIColor colorWithRed:(36.0 / 255.0) green:(36.0 / 255.0) blue:(38.0 / 255.0) alpha:1.0];
        _clearPromptGlass = solid;
    } else if (targetKind == 1) {
        SGLegacyGlassView *legacy = [[SGLegacyGlassView alloc] initWithFrame:_clearPromptCard.bounds];
        legacy.blurRadius = 10.0;
        _clearPromptGlass = legacy;
    } else {
        // Real iOS 26 Liquid Glass (UIGlassEffectStyleRegular via SGGlassEffect()), matching Apple Music's clear prompt
        _clearPromptGlass = [[UIVisualEffectView alloc] initWithEffect:SGGlassEffect()];
    }
    _clearPromptGlass.frame = _clearPromptCard.bounds;
    _clearPromptGlass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _clearPromptGlass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _clearPromptGlass.userInteractionEnabled = NO;
    _clearPromptGlass.accessibilityElementsHidden = YES;
    [_clearPromptCard insertSubview:_clearPromptGlass atIndex:0];
    SGShapeGlass(_clearPromptGlass, 32.0, NO);
    SGRDarkenGlass(_clearPromptGlass, &kClearPromptDimKey, 32.0, SGRBarDim);
}

- (void)setClearPromptOpacity:(CGFloat)alpha {
    SGRShowGlass(_clearPromptGlass, alpha > 0.5);
    _clearPromptDimView.alpha = alpha;
    _clearPromptShadowView.alpha = alpha;
    _clearPromptTitleLabel.alpha = alpha;
    _clearPromptCancelControl.alpha = alpha;
    _clearPromptConfirmControl.alpha = alpha;
}

- (void)hideClearPromptImmediately {
    if (!_clearPromptOverlay) return;
    _clearPromptGeneration++;
    _clearPromptOverlay.userInteractionEnabled = NO;
    _clearPromptOverlay.hidden = YES;
    _clearPromptCard.transform = CGAffineTransformIdentity;
    _clearPromptShadowView.transform = CGAffineTransformIdentity;
    [self setClearPromptOpacity:0.0];
    [_clearPromptOverlay removeFromSuperview];
}

- (void)layoutClearPromptOverlay {
    if (!_clearPromptOverlay) return;
    UIView *hostView = _clearPromptOverlay.superview ?: (self.window ?: (self.superview ?: self));
    CGRect hostBounds = hostView.bounds;
    _clearPromptOverlay.frame = hostBounds;

    CGFloat w = hostBounds.size.width;
    CGFloat cardW = MIN(320.0, w - 70.0);
    CGFloat cardH = 146.0;
    CGFloat cardX, cardY;
    if (_landscapeMode || hostBounds.size.width > hostBounds.size.height) {
        CGPoint queueCenterInHost = [self convertPoint:CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5) toView:hostView];
        cardX = round((queueCenterInHost.x - cardW * 0.5) * 3.0) / 3.0;
        cardX = MAX(16.0, MIN(hostBounds.size.width - cardW - 16.0, cardX));
        cardY = round(((hostBounds.size.height - cardH) * 0.5) * 3.0) / 3.0;
    } else {
        cardX = round((w - cardW) * 0.5 * 3.0) / 3.0;
        cardY = round(((hostBounds.size.height - cardH) * 0.5) * 3.0) / 3.0;
        cardY = MAX(16.0, MIN(hostBounds.size.height - cardH - 16.0, cardY));
    }
    CGRect cardRect = CGRectMake(cardX, cardY, cardW, cardH);

    if (_clearPromptDimView) {
        _clearPromptDimView.frame = hostBounds;
    }
    if (_clearPromptShadowView) {
        CGAffineTransform savedShadowTx = _clearPromptShadowView.transform;
        _clearPromptShadowView.transform = CGAffineTransformIdentity;
        _clearPromptShadowView.frame = cardRect;
        CGRect sb = _clearPromptShadowView.bounds;
        UIBezierPath *cardPath = [UIBezierPath bezierPathWithRoundedRect:sb cornerRadius:32.0];
        _clearPromptShadowView.layer.shadowPath = cardPath.CGPath;
        if (_clearPromptShadowMask) {
            UIBezierPath *maskPath = [UIBezierPath bezierPathWithRect:CGRectInset(sb, -72.0, -72.0)];
            [maskPath appendPath:cardPath];
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            _clearPromptShadowMask.frame = sb;
            _clearPromptShadowMask.path = maskPath.CGPath;
            [CATransaction commit];
        }
        _clearPromptShadowView.transform = savedShadowTx;
    }

    CGAffineTransform savedTx = _clearPromptCard.transform;
    _clearPromptCard.transform = CGAffineTransformIdentity;
    _clearPromptCard.frame = cardRect;
    if (_clearPromptGlass) {
        _clearPromptGlass.frame = _clearPromptCard.bounds;
        SGShapeGlass(_clearPromptGlass, 32.0, NO);
        SGRDarkenGlass(_clearPromptGlass, &kClearPromptDimKey, 32.0, SGRBarDim);
    }
    _clearPromptTitleLabel.frame = CGRectMake(28.0, 24.0, cardW - 56.0, 46.0);
    [self layoutClearPromptButtonsForCardWidth:cardW];
    _clearPromptCard.transform = savedTx;
}

- (void)presentClearPromptForHistory:(BOOL)isHistory {
    [self closeParkedSwipeRowsExcept:nil animated:YES];
    _clearPromptIsForHistory = isHistory;

    UIView *hostView = self.window ?: (self.superview ?: self);
    CGFloat w = hostView.bounds.size.width;
    CGFloat cardW = MIN(320.0, w - 70.0);
    CGFloat cardH = 146.0;

    if (!_clearPromptOverlay) {
        _clearPromptGlassKind = -1;
        _clearPromptOverlay = [[UIControl alloc] initWithFrame:hostView.bounds];
        _clearPromptOverlay.backgroundColor = UIColor.clearColor;
        _clearPromptOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_clearPromptOverlay addTarget:self action:@selector(handleCancelClearPromptTap) forControlEvents:UIControlEventTouchUpInside];

        // Soft uniform dim backdrop preserving vibrant cover translucency
        _clearPromptDimView = [[UIView alloc] initWithFrame:hostView.bounds];
        _clearPromptDimView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
        _clearPromptDimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _clearPromptDimView.userInteractionEnabled = NO;
        [_clearPromptOverlay addSubview:_clearPromptDimView];

        _clearPromptShadowView = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, cardW, cardH)];
        _clearPromptShadowView.backgroundColor = UIColor.clearColor;
        _clearPromptShadowView.clipsToBounds = NO;
        _clearPromptShadowView.userInteractionEnabled = NO;
        _clearPromptShadowView.layer.shadowColor = UIColor.blackColor.CGColor;
        _clearPromptShadowView.layer.shadowOpacity = 0.24;
        _clearPromptShadowView.layer.shadowRadius = 22.0;
        _clearPromptShadowView.layer.shadowOffset = CGSizeMake(0.0, 8.0);
        _clearPromptShadowView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_clearPromptShadowView.bounds cornerRadius:32.0].CGPath;
        _clearPromptShadowMask = [CAShapeLayer layer];
        _clearPromptShadowMask.fillRule = kCAFillRuleEvenOdd;
        _clearPromptShadowView.layer.mask = _clearPromptShadowMask;
        [_clearPromptOverlay addSubview:_clearPromptShadowView];

        _clearPromptCard = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, cardW, cardH)];
        _clearPromptCard.backgroundColor = UIColor.clearColor;
        _clearPromptCard.clipsToBounds = NO;
        _clearPromptCard.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

        _clearPromptTitleLabel = [[UILabel alloc] initWithFrame:CGRectMake(28.0, 24.0, cardW - 56.0, 46.0)];
        _clearPromptTitleLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _clearPromptTitleLabel.numberOfLines = 2;
        _clearPromptTitleLabel.userInteractionEnabled = NO;
        [_clearPromptCard addSubview:_clearPromptTitleLabel];

        CGRect capsuleFrame = CGRectMake(0.0, 0.0, 120.0, 46.0);
        _clearPromptCancelControl = [self createClearPromptCapsuleWithFrame:capsuleFrame
                                                                      title:@"Cancel"
                                                                      color:UIColor.whiteColor
                                                                     action:@selector(handleCancelClearPromptTap)
                                                                   outLabel:NULL];
        _clearPromptCancelControl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleRightMargin;
        [_clearPromptCard addSubview:_clearPromptCancelControl];

        UILabel *confirmLbl = nil;
        _clearPromptConfirmControl = [self createClearPromptCapsuleWithFrame:capsuleFrame
                                                                       title:@"Clear"
                                                                       color:SGRQueueClearCoralColor()
                                                                      action:@selector(confirmClearPromptAction)
                                                                    outLabel:&confirmLbl];
        _clearPromptConfirmControl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleLeftMargin;
        _clearPromptConfirmLabel = confirmLbl;
        [_clearPromptCard addSubview:_clearPromptConfirmControl];

        [_clearPromptOverlay addSubview:_clearPromptCard];
    }

    [self ensureClearPromptGlassMaterial];

    NSString *promptText = isHistory ? @"Are you sure you want to clear\nyour history?"
                                     : @"Are you sure you want to clear\nyour queue?";
    NSMutableParagraphStyle *pStyle = [[NSMutableParagraphStyle alloc] init];
    pStyle.lineSpacing = 2.0;
    pStyle.alignment = NSTextAlignmentLeft;
    _clearPromptTitleLabel.attributedText = [[NSAttributedString alloc] initWithString:promptText attributes:@{
        NSFontAttributeName: SGRQueueFont(17.0, UIFontWeightRegular),
        NSForegroundColorAttributeName: UIColor.whiteColor,
        NSKernAttributeName: @(-0.43),
        NSParagraphStyleAttributeName: pStyle,
    }];

    NSString *confirmTitle = @"Clear";
    _clearPromptConfirmControl.accessibilityLabel = isHistory ? @"Clear History" : @"Clear Queue";
    _clearPromptConfirmLabel.attributedText = [[NSAttributedString alloc] initWithString:confirmTitle attributes:@{
        NSFontAttributeName: SGRQueueDisplayFont(17.0, UIFontWeightSemibold),
        NSForegroundColorAttributeName: SGRQueueClearCoralColor(),
        NSKernAttributeName: @(-0.35),
    }];
    [self resetPromptCapsuleControl:_clearPromptCancelControl];
    [self resetPromptCapsuleControl:_clearPromptConfirmControl];

    _clearPromptGeneration++;
    if (_clearPromptOverlay.superview != hostView) {
        [_clearPromptOverlay removeFromSuperview];
        [hostView addSubview:_clearPromptOverlay];
    }
    _clearPromptCard.transform = CGAffineTransformIdentity;
    _clearPromptShadowView.transform = CGAffineTransformIdentity;
    [self layoutClearPromptOverlay];
    _clearPromptOverlay.userInteractionEnabled = YES;
    _clearPromptOverlay.hidden = NO;
    _clearPromptOverlay.alpha = 1.0;

    [self setClearPromptOpacity:0.0];
    CGAffineTransform enterScale = CGAffineTransformMakeScale(1.09, 1.09);
    _clearPromptCard.transform = enterScale;
    _clearPromptShadowView.transform = enterScale;
    [hostView bringSubviewToFront:_clearPromptOverlay];

    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];

    [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:1.0 initialSpringVelocity:0.0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut animations:^{
        [self setClearPromptOpacity:1.0];
        self->_clearPromptCard.transform = CGAffineTransformIdentity;
        self->_clearPromptShadowView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)handleCancelClearPromptTap {
    [self dismissClearQueuePromptWithCompletion:nil];
}

- (void)dismissClearQueuePrompt {
    [self dismissClearQueuePromptWithCompletion:nil];
}

- (void)dismissClearQueuePromptWithCompletion:(void (^)(void))completion {
    if (!_clearPromptOverlay || _clearPromptOverlay.hidden) {
        if (completion) completion();
        return;
    }
    _clearPromptOverlay.userInteractionEnabled = NO;
    NSUInteger gen = ++_clearPromptGeneration;
    [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self setClearPromptOpacity:0.0];
    } completion:^(__unused BOOL finished) {
        if (self->_clearPromptGeneration == gen) {
            self->_clearPromptOverlay.hidden = YES;
            self->_clearPromptCard.transform = CGAffineTransformIdentity;
            self->_clearPromptShadowView.transform = CGAffineTransformIdentity;
            [self->_clearPromptOverlay removeFromSuperview];
        }
        if (completion) completion();
    }];
}

- (void)confirmClearPromptAction {
    BOOL clearingHistory = _clearPromptIsForHistory;
    _activeDeleteAnimations++;
    // Fade out the confirmation prompt (0.20s) simultaneously with the section collapse matching Apple Music
    [self dismissClearQueuePromptWithCompletion:nil];

    if (clearingHistory) {
        _clampAtZeroOnDragOrDecel = NO;
        [UIView animateKeyframesWithDuration:0.28 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.45 animations:^{
                self->_historyHeaderView.alpha = 0.0;
                self->_historyRowsClipView.alpha = 0.0;
            }];
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:1.0 animations:^{
                self->_scrollView.contentOffset = CGPointZero;
                [self updateStickyHeadersAndClipping];
            }];
        } completion:^(__unused BOOL finished) {
            self->_activeDeleteAnimations = MAX(0, self->_activeDeleteAnimations - 1);
            self->_historyHeaderView.alpha = 1.0;
            self->_historyRowsClipView.alpha = 1.0;
            [[SGRQueueSession shared] clearHistory];
            [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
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
            // Pre-expand _queueRowsClipView downward so rows 4 and 5 slide up cleanly from beneath the bottom fade mask
            CGRect curClip = _queueRowsClipView.frame;
            CGFloat slideDelta = MAX(0.0, curClip.origin.y - targetRowsTop);
            _queueRowsClipView.frame = CGRectMake(curClip.origin.x, curClip.origin.y, curClip.size.width, curClip.size.height + slideDelta);
            [self updateTopFadeMask:_queueTopFadeMask forBounds:_queueRowsClipView.bounds fadeHeight:fadeH];
        }
        [UIView animateKeyframesWithDuration:0.26 delay:0 options:UIViewKeyframeAnimationOptionCalculationModeCubic animations:^{
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:0.42 animations:^{
                if (clearingContinueOnly) {
                    self->_continueHeaderView.alpha = 0.0;
                    self->_queueRowsClipView.alpha = 0.0;
                } else {
                    self->_userQueueHeaderView.alpha = 0.0;
                    self->_userQueueRowsClipView.alpha = 0.0;
                }
            }];
            [UIView addKeyframeWithRelativeStartTime:0.0 relativeDuration:1.0 animations:^{
                if (showEmptyPrompt) {
                    self->_emptyQueuePromptLabel.alpha = 1.0;
                } else if (hasContinue) {
                    self->_continueHeaderView.bounds = CGRectMake(0.0, 0.0, w, contHdrH);
                    self->_continueHeaderView.center = CGPointMake(w * 0.5, targetHdrTop + contHdrH * 0.5);
                    CGFloat contClipH = self->_queueRowsClipView.bounds.size.height;
                    self->_queueRowsClipView.center = CGPointMake(w * 0.5, targetRowsTop + contClipH * 0.5);
                }
            }];
        } completion:^(__unused BOOL finished) {
            self->_activeDeleteAnimations = MAX(0, self->_activeDeleteAnimations - 1);
            if (self->_activeDeleteAnimations == 0) {
                self->_userQueueHeaderView.alpha = 1.0;
                self->_userQueueRowsClipView.alpha = 1.0;
                self->_continueHeaderView.alpha = 1.0;
                self->_queueRowsClipView.alpha = 1.0;
            }
            if (self->_userQueueItems.count > 0) {
                [[SGRQueueSession shared] clearUserQueue];
            } else if (self->_futureItems.count > 0) {
                if (!SGRPlayerQueueSeparateSections()) {
                    [[SGRQueueSession shared] clearAllUpcoming];
                } else {
                    [[SGRQueueSession shared] clearContinuePlaying];
                }
            }
            if (self->_isEditMode) {
                [self setEditMode:NO animated:NO];
            }
            [self syncFromSessionAnimatedReorder:NO forceRebuild:YES];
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
            // When user queue has items, queueTrackPlayNext: inserts at the front so skipToNextTrack plays `fresh` immediately
            if (_userQueueItems.count > 0 && [wrapperCls instancesRespondToSelector:@selector(queueTrackPlayNext:)]) {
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

    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        for (NSUInteger i = idx; i < rowViews.count; i++) {
            SGRQueueRowView *below = rowViews[i];
            below.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
        }
        if (isUQ) {
            self->_addSongsRowControl.frame = CGRectMake(0.0, self->_userQueueRowViews.count * kQueueRowPitch, w, kAddSongsRowHeight);
        }
        if (uqBecameEmpty) {
            self->_userQueueHeaderView.alpha = 0.0;
            self->_userQueueRowsClipView.alpha = 0.0;
        }
        if (cpBecameEmpty) {
            self->_continueHeaderView.alpha = 0.0;
            self->_queueRowsClipView.alpha = 0.0;
        }
        if (queueEmpty) {
            self->_emptyQueuePromptLabel.alpha = 1.0;
        }
        [self updateStickyHeadersAndClipping];
    } completion:^(__unused BOOL finished) {
        self->_activeDeleteAnimations = MAX(0, self->_activeDeleteAnimations - 1);
        if (self->_activeDeleteAnimations == 0) {
            self->_userQueueHeaderView.alpha = 1.0;
            self->_userQueueRowsClipView.alpha = 1.0;
            self->_continueHeaderView.alpha = 1.0;
            self->_queueRowsClipView.alpha = 1.0;
            [self syncFromSessionAnimatedReorder:NO forceRebuild:NO];
            [self setNeedsLayout];
            [self layoutIfNeeded];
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
            CGFloat targetCenterY = locInContainer.y - _dragGrabOffsetY;
            CGFloat maxCenterY = MAX(kQueueRowPitch * 0.5, (rowViews.count - 0.5) * kQueueRowPitch);
            targetCenterY = MIN(maxCenterY, MAX(kQueueRowPitch * 0.5, targetCenterY));
            _dragSnapshotView.center = CGPointMake(w * 0.5, targetCenterY);

            NSInteger hoverIndex = (NSInteger)floor(targetCenterY / kQueueRowPitch);
            hoverIndex = MAX(0, MIN((NSInteger)rowViews.count - 1, hoverIndex));
            NSUInteger unifiedUQCount = (!isUQ && !SGRPlayerQueueSeparateSections()) ? [self unifiedUserQueuePrefixCount] : 0;
            if (!isUQ && !SGRPlayerQueueSeparateSections() && (NSUInteger)_dragCurrentIndex < itemsList.count) {
                if (itemsList[(NSUInteger)_dragCurrentIndex].isUserQueued && unifiedUQCount > 0) {
                    hoverIndex = MIN(hoverIndex, (NSInteger)unifiedUQCount - 1);
                } else if (unifiedUQCount < itemsList.count) {
                    hoverIndex = MAX(hoverIndex, (NSInteger)unifiedUQCount);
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
                UISelectionFeedbackGenerator *sel = [[UISelectionFeedbackGenerator alloc] init];
                [sel selectionChanged];

                [UIView animateWithDuration:0.22 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
                    for (NSUInteger i = 0; i < rowViews.count; i++) {
                        SGRQueueRowView *r = rowViews[i];
                        r.rowIndex = (NSInteger)i;
                        r.frame = CGRectMake(0.0, i * kQueueRowPitch, w, kQueueRowPitch);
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
            CGRect finalFrame = CGRectMake(0.0, _dragCurrentIndex * kQueueRowPitch, w, kQueueRowPitch);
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
        if (itemsList[idx].isUserQueued) {
            if (idx == 0) return;
            [[SGRQueueSession shared] moveUserQueuedItemFromIndex:idx toIndex:0];
            targetIdx = 0;
        } else {
            if (idx <= uqCount) return;
            [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:(idx - uqCount) toIndex:0];
            targetIdx = uqCount;
        }
    } else {
        if (idx == 0) return;
        [[SGRQueueSession shared] moveContinuePlayingItemFromIndex:idx toIndex:0];
    }
    SGRQueueItem *t = itemsList[idx];
    [itemsList removeObjectAtIndex:idx];
    [itemsList insertObject:t atIndex:targetIdx];
    [rowViews removeObjectAtIndex:idx];
    [rowViews insertObject:row atIndex:targetIdx];
    _lastStateFingerprint = [self fingerprintForSession:[SGRQueueSession shared]];
    [[SGRQueueSession shared] commitContinuePlayingReorder];
    [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:UIViewAnimationOptionBeginFromCurrentState animations:^{
        for (NSUInteger i = 0; i < rowViews.count; i++) {
            rowViews[i].rowIndex = (NSInteger)i;
            rowViews[i].frame = CGRectMake(0.0, i * kQueueRowPitch, self.bounds.size.width, kQueueRowPitch);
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
    BOOL isSaved = [[SGRQueueSession shared] isTrackSaved:trackURI];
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
        UIViewController *top = strongSelf.window.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        if (top) {
            id shareItem = SGRShareItemForSpotifyURI(trackURI);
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
    if (canMoveTop && !row.isUserQueue && !SGRPlayerQueueSeparateSections() && !item.isUserQueued) {
        canMoveTop = (row.rowIndex > (NSInteger)[self unifiedUserQueuePrefixCount]);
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
