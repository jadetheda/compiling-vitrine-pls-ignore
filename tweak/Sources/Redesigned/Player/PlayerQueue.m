#import <UIKit/UIGestureRecognizerSubclass.h>
#import <objc/message.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Settings/SGPageStyle.h"
#import "Shared/AlbumQueue/AlbumQueue.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Player/Autoplay.h"
#import "Shared/Player/DJQueue.h"
#import "Shared/Player/DJQueueHeader.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/PlayerVoice.h"
#import "Shared/Player/SGLastTrack.h"
#import "Shared/Player/SGQueueEdit.h"
#import "Shared/SpotifyMetadata/SGShowCover.h"
#import "Shared/SpotifyMetadata/SGSongCovers.h"
#import "Shared/SpotifyMetadata/SpotifyMetadata.h"
#import "Shared/VitrineDJ/SGDJMessages.h"
#import "Player.h"
#import "PlayerQueue.h"

static const CGFloat kCover = SGSongCoverSide, kRowPadding = 4, kFade = 16;
static const CGFloat kQueueSnapThreshold = 200, kQueuePosEps = 0.5, kQueueVelEps = 1e-3, kHistoryFeather = 8;
static const NSUInteger kAskedAtOnce = 50;
static NSString *const kSGREdgeFeatherMaskName = @"sgr_edgeFeather";
static NSString *const kHistoryRowClipMaskName = @"sgr_historyRowClipMask";

typedef struct {
    CGFloat topH;
    CGFloat botH;
    CGFloat midH;
} SGREdgeFeatherMetrics;

typedef struct {
    CGFloat boundaryY, viewportH, historyAnchor, snapThreshold;
} SGRQueueHistoryMetrics;

static inline BOOL SGRQueuePosEqual(CGFloat a, CGFloat b) { return fabs(a - b) <= kQueuePosEps; }
static inline BOOL SGRQueuePosGreaterOrEqual(CGFloat a, CGFloat b) { return a >= b - kQueuePosEps; }
static inline BOOL SGRQueuePosLessOrEqual(CGFloat a, CGFloat b) { return a <= b + kQueuePosEps; }

static inline SGRQueueHistoryMetrics SGRMakeHistoryMetrics(CGFloat boundaryY, CGFloat viewportH) {
    CGFloat anchor = MAX(0.0, boundaryY - MIN(viewportH, boundaryY));
    CGFloat threshold = (boundaryY - anchor > 0.0) ? MIN(kQueueSnapThreshold, (boundaryY - anchor) * 0.5) : kQueueSnapThreshold;
    return (SGRQueueHistoryMetrics){boundaryY, viewportH, anchor, threshold};
}

static void clearHistoryClip(UICollectionViewCell *cell) {
    cell.contentView.alpha = 1.0;
    if ([cell.contentView.layer.mask.name isEqualToString:kHistoryRowClipMaskName]) cell.contentView.layer.mask = nil;
}

// Split into fixed 8 pt top + solid mid + 16 pt bottom sublayers so QuartzCore's
// 256-texel 1D gradient LUT never clamps or stretches when the list height grows.
static inline SGREdgeFeatherMetrics edgeFeatherMetricsForHeight(CGFloat height) {
    CGFloat h = MAX(0.0, height);
    CGFloat topH = MIN(kFade * 0.5, h * 0.5);
    CGFloat botH = MIN(kFade, MAX(0.0, h - topH));
    CGFloat midH = MAX(0.0, h - topH - botH);
    return (SGREdgeFeatherMetrics){topH, botH, midH};
}

@interface CALayer (SGRQueue)
@property (nonatomic) BOOL allowsGroupBlending;
@end

static NSDictionary *edgeFeatherNoActions(void) {
    static NSDictionary *actions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id nullAction = NSNull.null;
        actions = @{
            @"bounds": nullAction,
            @"position": nullAction,
            @"frame": nullAction,
            @"sublayers": nullAction,
            @"hidden": nullAction,
            @"backgroundColor": nullAction,
            @"colors": nullAction,
            @"locations": nullAction
        };
    });
    return actions;
}

static BOOL isEdgeFeatherMaskLayer(CALayer *layer) {
    return [layer.name isEqualToString:kSGREdgeFeatherMaskName] && layer.sublayers.count == 3;
}

static CALayer *makeEdgeFeatherMaskLayer(void) {
    NSDictionary *noActions = edgeFeatherNoActions();
    CALayer *mask = [CALayer layer];
    mask.name = kSGREdgeFeatherMaskName;
    mask.anchorPoint = CGPointMake(0.5, 0.0);
    mask.allowsGroupBlending = NO;
    mask.actions = noActions;

    CAGradientLayer *topGrad = [CAGradientLayer layer];
    topGrad.anchorPoint = CGPointMake(0.5, 0.0);
    topGrad.colors = @[(id)UIColor.clearColor.CGColor, (id)UIColor.blackColor.CGColor];
    topGrad.startPoint = CGPointMake(0.5, 0.0);
    topGrad.endPoint = CGPointMake(0.5, 1.0);
    topGrad.edgeAntialiasingMask = 0;
    topGrad.actions = noActions;

    CALayer *midLayer = [CALayer layer];
    midLayer.anchorPoint = CGPointMake(0.5, 0.0);
    midLayer.backgroundColor = UIColor.blackColor.CGColor;
    midLayer.edgeAntialiasingMask = 0;
    midLayer.actions = noActions;

    CAGradientLayer *botGrad = [CAGradientLayer layer];
    botGrad.anchorPoint = CGPointMake(0.5, 0.0);
    botGrad.colors = @[(id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
    botGrad.startPoint = CGPointMake(0.5, 0.0);
    botGrad.endPoint = CGPointMake(0.5, 1.0);
    botGrad.edgeAntialiasingMask = 0;
    botGrad.actions = noActions;

    mask.sublayers = @[topGrad, midLayer, botGrad];
    return mask;
}

static void layoutEdgeFeatherMask(CALayer *mask, CGRect maskFrame) {
    if (!isEdgeFeatherMaskLayer(mask)) return;
    CGFloat width = MAX(0.0, maskFrame.size.width);
    CGFloat height = MAX(0.0, maskFrame.size.height);
    SGREdgeFeatherMetrics m = edgeFeatherMetricsForHeight(height);
    CALayer *topGrad = mask.sublayers[0];
    CALayer *midLayer = mask.sublayers[1];
    CALayer *botGrad = mask.sublayers[2];

    CGRect targetBounds = CGRectMake(0.0, 0.0, width, height);
    CGPoint targetPos = CGPointMake(CGRectGetMidX(maskFrame), CGRectGetMinY(maskFrame));
    if (!CGRectEqualToRect(mask.bounds, targetBounds)) mask.bounds = targetBounds;
    if (!CGPointEqualToPoint(mask.position, targetPos)) mask.position = targetPos;

    CGRect topBounds = CGRectMake(0.0, 0.0, width, m.topH);
    CGPoint topPos = CGPointMake(width * 0.5, 0.0);
    if (!CGRectEqualToRect(topGrad.bounds, topBounds)) topGrad.bounds = topBounds;
    if (!CGPointEqualToPoint(topGrad.position, topPos)) topGrad.position = topPos;

    BOOL hideMid = m.midH < 0.01;
    if (midLayer.hidden != hideMid) midLayer.hidden = hideMid;
    if (!hideMid) {
        CGRect midBounds = CGRectMake(0.0, 0.0, width, m.midH);
        CGPoint midPos = CGPointMake(width * 0.5, m.topH);
        if (!CGRectEqualToRect(midLayer.bounds, midBounds)) midLayer.bounds = midBounds;
        if (!CGPointEqualToPoint(midLayer.position, midPos)) midLayer.position = midPos;
    }

    CGRect botBounds = CGRectMake(0.0, 0.0, width, m.botH);
    CGPoint botPos = CGPointMake(width * 0.5, height - m.botH);
    if (!CGRectEqualToRect(botGrad.bounds, botBounds)) botGrad.bounds = botBounds;
    if (!CGPointEqualToPoint(botGrad.position, botPos)) botGrad.position = botPos;
}

static void clearEdgeFeatherMaskOnView(UIView *view) {
    CALayer *mask = view.layer.mask;
    if ([mask.name isEqualToString:kSGREdgeFeatherMaskName]) view.layer.mask = nil;
}

@interface SPTPlayerQueueImplementation : NSObject <NSCopying>
@property (nonatomic, readonly) SPTPlayerTrack *track;
@property (nonatomic, copy) NSArray<SPTPlayerTrack *> *prevTracks, *nextTracks;
@end
@interface SPTPlayerTrack (SGRQueue)
+ (instancetype)trackWithURI:(NSURL *)uri andUID:(NSString *)uid;
@end
@interface SPTask : NSObject
- (id)addCallback:(void (^)(id value))callback;
- (id)addErrorCallback:(void (^)(NSError *error))callback;
@end
@protocol SGRQueuePlayer <SPTPlayer>
- (void)getQueueWithCallback:(void (^)(SPTPlayerQueueImplementation *queue))callback;
- (SPTask *)setQueue:(SPTPlayerQueueImplementation *)queue;
- (SPTask *)addToQueue:(SPTPlayerTrack *)track;
- (void)addPlayerQueueObserver:(id)observer;
- (void)removePlayerQueueObserver:(id)observer;
- (id)skipToPreviousTrackWithOptions:(id)options track:(SPTPlayerTrack *)track;
@end

NSString *SGRPlayerQueueTaken(void) {
    SPTPlayerState *state = SGPlayerState();
    NSString *context = SGURIString(state.contextURI), *jam = state.options.modes[@"jam"];
    if (SGPlayerVoice() || [context hasPrefix:@"spotify:internal:"]) return @"the DJ plays";
    // Spotify's DJ uses the inline queue through DJQueue.h when enabled; otherwise its own page opens.
    if (([context isEqualToString:SGDJPlaylistURI]
         || ([context hasPrefix:@"spotify:playlist:"] && state.track.metadata[@"segment"]))
        && !SGDJQueueEnabledForState(state)) return @"the DJ plays";
    return jam && ![jam isEqualToString:@"off"] ? @"in a Jam" : nil;
}

BOOL SGRPlayerQueueFits(void) {
    if (!SGEnabled(SGRKeyPlayerQueue) || !SGPlayerState().track || SGRPlayerQueueTaken()) return NO;
    static BOOL has;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class queue = NSClassFromString(@"SPTPlayerQueueImplementation"), task = NSClassFromString(@"SPTask");
        id player = SGPlayer();
        has = [queue instancesRespondToSelector:@selector(copyWithZone:)] && [queue instancesRespondToSelector:@selector(prevTracks)]
           && [queue instancesRespondToSelector:@selector(setNextTracks:)] && [task instancesRespondToSelector:@selector(addCallback:)]
           && [task instancesRespondToSelector:@selector(addErrorCallback:)]
           && [NSClassFromString(@"SPTPlayerTrack") respondsToSelector:@selector(trackWithURI:andUID:)];
        for (NSString *selector in @[@"getQueueWithCallback:", @"setQueue:", @"addToQueue:", @"addPlayerQueueObserver:", @"removePlayerQueueObserver:",
                                     @"skipToNextTrackWithOptions:track:", @"skipToPreviousTrackWithOptions:track:"])
            has = has && [player respondsToSelector:NSSelectorFromString(selector)];
        if (!has) SGLog(@"redesign queue: this Spotify lacks what the list needs, its own page opens");
    });
    return has;
}

#pragma mark - what Spotify's queue leaves out

// Songs far down the queue come as an address alone.
@interface SGRQueueSong : NSObject
@property (nonatomic, copy) NSString *title, *artist, *album;     // the artist of an episode is its show
@property (nonatomic, copy) NSString *albumURI, *artistURI, *showURI;
@property (nonatomic, copy) NSString *episodeDescription;
@property (nonatomic) NSDate *publishDate;
@property (nonatomic) BOOL explicitFlag, extended;
@property (nonatomic) NSURL *cover;
@end
@implementation SGRQueueSong
@end

static SGPBField *pbFirstWire(NSArray<SGPBField *> *fields, uint32_t number, uint8_t wire) {
    for (SGPBField *field in fields) if (field.number == number && field.wire == wire) return field;
    return nil;
}

static inline int32_t decodeSint32(uint64_t raw) {
    uint32_t n = (uint32_t)raw;
    return (int32_t)((n >> 1) ^ (0u - (n & 1u)));
}

static NSDate *dateFromPBFields(NSArray<SGPBField *> *fields) {
    if (!fields.count) return nil;
    SGPBField *yF = nil, *mF = nil, *dF = nil, *hF = nil, *minF = nil;
    for (SGPBField *field in fields) {
        if (field.wire != 0) continue;
        switch (field.number) {
            case 1: if (!yF) yF = field; break;
            case 2: if (!mF) mF = field; break;
            case 3: if (!dF) dF = field; break;
            case 4: if (!hF) hF = field; break;
            case 5: if (!minF) minF = field; break;
            default: break;
        }
    }
    if (!yF || !mF || !dF) return nil;
    NSInteger year = decodeSint32(yF.varint), month = decodeSint32(mF.varint), day = decodeSint32(dF.varint);
    if (year < 1970 || year > 2100 || month < 1 || month > 12 || day < 1 || day > 31) return nil;
    NSDateComponents *comps = [NSDateComponents new];
    comps.year = year;
    comps.month = month;
    comps.day = day;
    if (hF) {
        NSInteger hour = decodeSint32(hF.varint), minute = minF ? decodeSint32(minF.varint) : 0;
        if (hour >= 0 && hour < 24 && minute >= 0 && minute < 60) {
            comps.hour = hour;
            comps.minute = minute;
        }
    }
    static NSCalendar *utc;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        utc = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        utc.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    });
    return [comps isValidDateInCalendar:utc] ? [utc dateFromComponents:comps] : nil;
}

static NSString *stripHTMLTags(NSString *text) {
    if (!text.length || [text rangeOfString:@"<"].location == NSNotFound) return text;
    static NSRegularExpression *blockTags, *anyTag;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blockTags = [NSRegularExpression regularExpressionWithPattern:@"</?(?:p|div|li|tr|br|h[1-6]|blockquote)\\b[^>]*>"
                                                              options:NSRegularExpressionCaseInsensitive error:nil];
        anyTag = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
    });
    NSString *out = [blockTags stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@" "];
    return [anyTag stringByReplacingMatchesInString:out options:0 range:NSMakeRange(0, out.length) withTemplate:@""];
}

static NSString *decodeHTMLEntities(NSString *text) {
    if (!text.length || [text rangeOfString:@"&"].location == NSNotFound) return text;
    static NSRegularExpression *entities;
    static NSDictionary<NSString *, NSString *> *named;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        entities = [NSRegularExpression regularExpressionWithPattern:@"&(amp|lt|gt|quot|apos|nbsp|#x[0-9a-fA-F]+|#[0-9]+);" options:0 error:nil];
        named = @{@"amp": @"&", @"lt": @"<", @"gt": @">", @"quot": @"\"", @"apos": @"'", @"nbsp": @" "};
    });
    NSMutableString *mut = [text mutableCopy];
    NSArray<NSTextCheckingResult *> *matches = [entities matchesInString:mut options:0 range:NSMakeRange(0, mut.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        NSString *tok = [mut substringWithRange:[match rangeAtIndex:1]];
        NSString *rep = named[tok];
        if (!rep && [tok hasPrefix:@"#"]) {
            BOOL hex = [tok hasPrefix:@"#x"] || [tok hasPrefix:@"#X"];
            unsigned long cp = strtoul(tok.UTF8String + (hex ? 2 : 1), NULL, hex ? 16 : 10);
            if (cp > 0 && cp <= 0x10FFFF && !(cp >= 0xD800 && cp <= 0xDFFF)) {
                UTF32Char ch = (UTF32Char)cp;
                rep = [[NSString alloc] initWithBytes:&ch length:sizeof(ch) encoding:NSUTF32LittleEndianStringEncoding];
            }
        }
        if (rep) [mut replaceCharactersInRange:match.range withString:rep];
    }
    return mut;
}

static NSString *normalizeWhitespace(NSString *text) {
    if (!text.length) return @"";
    BOOL hasWS = [text rangeOfString:@"\n"].location != NSNotFound || [text rangeOfString:@"\r"].location != NSNotFound
              || [text rangeOfString:@"\t"].location != NSNotFound || [text rangeOfString:@"  "].location != NSNotFound
              || [text rangeOfString:@"\u00a0"].location != NSNotFound;
    if (!hasWS) return text;
    static NSRegularExpression *ws;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ws = [NSRegularExpression regularExpressionWithPattern:@"\\s+" options:0 error:nil]; });
    return [ws stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@" "];
}

static NSString *plainEpisodeDescription(NSString *raw) {
    if (!raw.length) return @"";
    static NSCharacterSet *wsSet;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ wsSet = NSCharacterSet.whitespaceAndNewlineCharacterSet; });
    NSString *out = stripHTMLTags(raw);
    out = decodeHTMLEntities(out);
    out = normalizeWhitespace(out);
    return [out stringByTrimmingCharactersInSet:wsSet];
}

// spotify.metadata.Track, .Artist and .Album.
enum { kTrackName = 2, kTrackAlbum = 3, kTrackArtist = 4, kID = 1, kArtistName = 2, kAlbumName = 2 };

static SGRQueueSong *songIn(NSArray<SGPBField *> *track) {
    SGRQueueSong *song = [SGRQueueSong new];
    song.title = SGPBText(SGPBFirst(track, kTrackName));
    NSMutableArray<NSString *> *artists = [NSMutableArray array];
    for (SGPBField *field in track) {
        NSString *name = field.number == kTrackArtist ? SGPBText(SGPBFirst(SGPBParse(field.payload), kArtistName)) : nil;
        if (name.length) [artists addObject:name];
    }
    NSArray<SGPBField *> *album = SGPBParse(SGPBFirst(track, kTrackAlbum).payload);
    song.artist = [artists componentsJoinedByString:@", "];
    song.album = SGPBText(SGPBFirst(album, kAlbumName));
    song.artistURI = SGMetadataURI(@"artist", SGPBFirst(SGPBParse(SGPBFirst(track, kTrackArtist).payload), kID).payload);
    song.albumURI = SGMetadataURI(@"album", SGPBFirst(album, kID).payload);
    NSString *cover = SGTrackCoverIn(track);
    if (cover) song.cover = SGSongCoverURL(cover);
    return song;
}

// spotify.metadata.Episode, .Show, and spotify.contentagnostic.v2.ConsumptionExperienceTrait.
enum {
    SGMetadataConsumptionExperience = 182,
    kEpisodeName = 2,
    kEpisodeDescription = 64,
    kEpisodePublish = 66,
    kEpisodeExplicit = 70,
    kEpisodeShow = 71,
    kEpisodeContentRating = 95,
    kEpisodeTaggedRating = 102,
    kShowName = 2,
    kShowDescription = 3,
    kContentRatingTag = 2,
    kTaggedRatingTag = 1,
    kContentRatingTagExplicit = 1,
    kConsumptionRatings = 2,
    kConsumptionRatingExplicit = 1
};

static BOOL packedVarintsContain(NSData *data, uint64_t target) {
    const uint8_t *bytes = data.bytes;
    NSUInteger len = data.length, i = 0;
    if (!bytes || !len) return NO;
    while (i < len) {
        uint64_t val = 0;
        unsigned shift = 0;
        BOOL ended = NO;
        while (i < len) {
            uint8_t b = bytes[i++];
            if (shift < 64) val |= (uint64_t)(b & 0x7F) << shift;
            if (!(b & 0x80)) { ended = YES; break; }
            shift += 7;
            if (shift > 63) return NO;
        }
        if (!ended) return NO;
        if (val == target) return YES;
    }
    return NO;
}

static BOOL episodeContentRatingIsExplicit(NSData *payload) {
    for (SGPBField *field in SGPBParse(payload)) {
        if (field.number != kContentRatingTag || field.wire != 2) continue;
        NSString *tag = SGPBText(field);
        if (tag && [tag caseInsensitiveCompare:@"explicit"] == NSOrderedSame) return YES;
    }
    return NO;
}

static BOOL episodeTaggedRatingIsExplicit(NSData *payload) {
    SGPBField *tag = pbFirstWire(SGPBParse(payload), kTaggedRatingTag, 0);
    return tag && tag.varint == kContentRatingTagExplicit;
}

static BOOL consumptionExperienceIsExplicit(NSArray<SGPBField *> *fields) {
    for (SGPBField *field in fields) {
        if (field.number != kConsumptionRatings) continue;
        if (field.wire == 0 && field.varint == kConsumptionRatingExplicit) return YES;
        if (field.wire == 2 && packedVarintsContain(field.payload, kConsumptionRatingExplicit)) return YES;
    }
    return NO;
}

static BOOL metadataBool(id value) {
    if (!value || value == NSNull.null) return NO;
    if ([value isKindOfClass:NSString.class]) {
        NSString *text = [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
        return [text isEqualToString:@"true"] || [text isEqualToString:@"1"] || [text isEqualToString:@"yes"];
    }
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : NO;
}

static BOOL trackIsExplicit(SPTPlayerTrack *track) {
    NSDictionary *meta = track.metadata;
    if (!meta) return NO;
    static NSArray<NSString *> *keys;
    static SEL explicitSel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"is_explicit", @"is_explicit_content", @"explicit", @"has_explicit_content"];
        explicitSel = NSSelectorFromString(@"spt_metadata_isExplicit");
    });
    for (NSString *key in keys) {
        if (metadataBool(meta[key])) return YES;
    }
    if (explicitSel && [meta respondsToSelector:explicitSel]) {
        if (((BOOL (*)(id, SEL))objc_msgSend)(meta, explicitSel)) return YES;
    }
    return NO;
}

static SGRQueueSong *episodeIn(NSArray<SGPBField *> *episode) {
    SGRQueueSong *song = [SGRQueueSong new];
    song.extended = YES;
    SGPBField *nameF = nil, *showF = nil, *descF = nil, *pubF = nil;
    BOOL explicitFlag = NO;
    for (SGPBField *f in episode) {
        switch (f.number) {
            case kEpisodeName: if (!nameF) nameF = f; break;
            case kEpisodeShow: if (!showF) showF = f; break;
            case kEpisodeDescription: if (!descF && f.wire == 2) descF = f; break;
            case kEpisodePublish: if (!pubF && f.wire == 2) pubF = f; break;
            case kEpisodeExplicit: if (f.wire == 0 && f.varint != 0) explicitFlag = YES; break;
            case kEpisodeContentRating: if (!explicitFlag && f.wire == 2 && episodeContentRatingIsExplicit(f.payload)) explicitFlag = YES; break;
            case kEpisodeTaggedRating: if (!explicitFlag && f.wire == 2 && episodeTaggedRatingIsExplicit(f.payload)) explicitFlag = YES; break;
            default: break;
        }
    }
    NSArray<SGPBField *> *show = showF ? SGPBParse(showF.payload) : nil;
    song.title = SGPBText(nameF);
    song.artist = SGPBText(SGPBFirst(show, kShowName));
    song.album = song.artist;
    song.showURI = SGMetadataURI(@"show", SGPBFirst(show, kID).payload);
    song.explicitFlag = explicitFlag;
    NSString *desc = plainEpisodeDescription(SGPBText(descF));
    if (!desc.length) desc = plainEpisodeDescription(SGPBText(pbFirstWire(show, kShowDescription, 2)));
    song.episodeDescription = desc;
    if (pubF) song.publishDate = dateFromPBFields(SGPBParse(pubF.payload));
    NSString *cover = SGEpisodeCoverIn(episode);
    if (cover) song.cover = SGSongCoverURL(cover);
    return song;
}

static BOOL isEpisode(NSString *address) {
    return [address hasPrefix:@"spotify:episode:"];
}

// An episode has its show where a song has its album.
static NSString *showOf(SPTPlayerTrack *episode) {
    NSString *show = SGURIString(episode.metadata[@"album_uri"]);
    return [show hasPrefix:@"spotify:show:"] ? show : nil;
}

#pragma mark - the list

// What played has no part of its own: it is not in Spotify's list of what comes.
static const NSInteger kPlayed = -1;

// Matches Spotify SPTSwipeableTableViewCell / Shelf and ListSwipeKit swipe-to-queue constants.
static const CGFloat kSwipeRevealPercentage = 0.0125;    // layoutForPercentage: reveals past 1.25% (~2.4 pt on 390 pt row)
static const CGFloat kSwipeTriggerPercentage = 0.5;      // configureShelf:forGesture: triggerPercentage = 0.5 (0.25 * width, ~97.5 pt on 390 pt row; ListSwipeKit = 100 pt)
static const CGFloat kSwipeRubberBandRate = 0.55;        // moveContainerWithHorizontalTranslation: hyperbolic damping factor
static const CGFloat kSwipeHintGrayAlpha = 0.60;         // translucent gray30 fill while unarmed
static const NSTimeInterval kSwipeHighlightDuration = 0.06; // ListSwipeKit arm/disarm highlight transition
static const NSTimeInterval kSwipeResetDuration = 0.4;   // resetContainerFromPoint: spring duration
static const NSTimeInterval kSwipeCommitDelay = 0.1;     // resetContainerFromPoint: delay when action shelf triggered
static const CGFloat kSwipeResetDamping = 0.6;
static const CGFloat kSwipeResetSpringVelocity = 0.9;

static const UIViewAnimationOptions kSwipeAnimOpts = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;

static CGFloat swipeRevealOffsetForWidth(CGFloat width) {
    return MAX(1.0, width) * (kSwipeRevealPercentage * 0.5);
}

static CGFloat swipeTriggerOffsetForWidth(CGFloat width) {
    return MAX(1.0, width) * (kSwipeTriggerPercentage * 0.5);
}

// Spotify SPTEncoreColors.gray30 (#535353) — translucent hint until triggered.
static UIColor *swipeQueueHintGray(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithRed:83.0 / 255.0 green:83.0 / 255.0 blue:83.0 / 255.0 alpha:kSwipeHintGrayAlpha]; });
    return color;
}

// Spotify green (#1ED760) — action color once triggered.
static UIColor *swipeQueueGreen(void) {
    static UIColor *color;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ color = [UIColor colorWithRed:30.0 / 255.0 green:215.0 / 255.0 blue:96.0 / 255.0 alpha:1.0]; });
    return color;
}

static CGFloat swipeRubberBand(CGFloat raw, CGFloat limit, CGFloat width) {
    if (raw <= limit) return raw;
    CGFloat over = raw - limit;
    CGFloat dim = MAX(1.0, width);
    return limit + (over * dim * kSwipeRubberBandRate) / (dim + kSwipeRubberBandRate * over);
}

static const UIImpactFeedbackStyle kSwipeHapticStyle = UIImpactFeedbackStyleLight; // ListSwipeKit initWithStyle:0

static void playSwipeConfirmHaptic(UIImpactFeedbackGenerator *generator) {
    UIImpactFeedbackGenerator *gen = generator ?: [[UIImpactFeedbackGenerator alloc] initWithStyle:kSwipeHapticStyle];
    [gen impactOccurred];
    if (generator) [generator prepare];
}

// Matches Music.app sub_1002fe238: minus.circle.fill with configurationWithWeight:UIImageSymbolWeightMedium (5).
static UIImage *swipeRemoveImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithWeight:UIImageSymbolWeightMedium];
        image = [UIImage systemImageNamed:@"minus.circle.fill" withConfiguration:cfg];
    });
    return image;
}

static UIImage *swipeQueueImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5 weight:UIImageSymbolWeightSemibold];
        image = [[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward" withConfiguration:cfg]
                 imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    return image;
}

static inline CGRect mirrorRect(CGRect rect, CGFloat width, BOOL rtl) {
    return rtl ? CGRectMake(width - CGRectGetMaxX(rect), rect.origin.y, rect.size.width, rect.size.height) : rect;
}

// Suppresses implicit CoreAnimation frame/bounds actions on CABackdropLayer and gradient edges.
@interface SGQueueNoActionsDelegate : NSObject <CALayerDelegate>
@end
@implementation SGQueueNoActionsDelegate
- (id<CAAction>)actionForLayer:(CALayer *)layer forKey:(NSString *)event { return (id<CAAction>)[NSNull null]; }
@end

// Expands a rect's horizontal span to match the window so drag blur and shadow extend edge-to-edge on column layouts.
static CGRect fullWidthRectInView(UIView *view, CGRect bounds) {
    CGRect frame = bounds;
    if (!view.window) return frame;
    CGRect winInView = [view convertRect:view.window.bounds fromView:view.window];
    if (!CGRectIsNull(winInView) && !CGRectIsInfinite(winInView)
        && isfinite(winInView.origin.x) && isfinite(winInView.size.width)
        && winInView.size.width > 1.0
        && winInView.size.width >= bounds.size.width - 1.0
        && winInView.size.width < 4096.0) {
        frame.origin.x = winInView.origin.x;
        frame.size.width = winInView.size.width;
    }
    return frame;
}

// Exterior-only elevation shadow for a dragged row: sits strictly outside bounds so zero dark backing enters the blur.
@interface SGRQueueDragShadowView : UIView
@end
@implementation SGRQueueDragShadowView {
    CAGradientLayer *_top;
    CAGradientLayer *_bottom;
    SGQueueNoActionsDelegate *_noActions;
    CGRect _lastBounds;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.clipsToBounds = NO;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    _noActions = [SGQueueNoActionsDelegate new];
    _top = [CAGradientLayer layer];
    _top.delegate = _noActions;
    _top.colors = @[(id)UIColor.clearColor.CGColor, (id)[UIColor colorWithWhite:0 alpha:0.12].CGColor];
    _bottom = [CAGradientLayer layer];
    _bottom.delegate = _noActions;
    _bottom.colors = @[(id)[UIColor colorWithWhite:0 alpha:0.16].CGColor, (id)UIColor.clearColor.CGColor];
    [self.layer addSublayer:_top];
    [self.layer addSublayer:_bottom];
    _lastBounds = CGRectNull;
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (CGRectEqualToRect(b, _lastBounds)) return;
    _lastBounds = b;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _top.frame = CGRectMake(0, -8.0, b.size.width, 8.0);
    _bottom.frame = CGRectMake(0, b.size.height, b.size.width, 10.0);
    [CATransaction commit];
}
- (void)dealloc {
    _top.delegate = nil;
    _bottom.delegate = nil;
}
@end

// Live gaussian backdrop blur placed behind a dragged row (pure transparent blur without gray veil).
@interface SGRQueueDragBlurView : UIView
@end
@implementation SGRQueueDragBlurView {
    CALayer *_backdrop;
    UIView *_content;
    SGQueueNoActionsDelegate *_noActions;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.opaque = NO;
    self.userInteractionEnabled = NO;
    self.accessibilityElementsHidden = YES;
    self.clipsToBounds = YES;
    self.layer.allowsGroupOpacity = NO;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    if (SGRReduceTransparency()) {
        self.backgroundColor = [UIColor colorWithWhite:0.14 alpha:0.94];
        return self;
    }
    Class backdropClass = NSClassFromString(@"CABackdropLayer");
    id gaussian = SGFilterOfType(@"gaussianBlur");
    if (backdropClass && gaussian) {
        @try {
            _noActions = [SGQueueNoActionsDelegate new];
            CALayer *backdrop = [[backdropClass alloc] init];
            backdrop.delegate = _noActions;
            backdrop.frame = self.bounds;
            backdrop.masksToBounds = YES;
            backdrop.rasterizationScale = 1.0;
            [gaussian setValue:@(16.0) forKey:@"inputRadius"];
            @try {
                [gaussian setValue:@YES forKey:@"inputNormalizeEdges"];
            } @catch (__unused NSException *ignored) {}
            backdrop.filters = @[gaussian];
            SEL setScale = NSSelectorFromString(@"setScale:");
            if ([backdrop respondsToSelector:setScale]) ((void (*)(id, SEL, double))objc_msgSend)(backdrop, setScale, 0.5);
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [self.layer addSublayer:backdrop];
            [CATransaction commit];
            _backdrop = backdrop;
        } @catch (__unused NSException *e) {
            [_backdrop removeFromSuperlayer];
            _backdrop = nil;
            _noActions = nil;
        }
    }
    if (!_backdrop) {
        UIVisualEffect *effect = nil;
        Class glass = NSClassFromString(@"UIGlassEffect");
        SEL makeGlass = NSSelectorFromString(@"effectWithStyle:");
        BOOL clearGlass = glass && [glass respondsToSelector:makeGlass];
        if (clearGlass) effect = ((UIVisualEffect *(*)(Class, SEL, NSInteger))objc_msgSend)(glass, makeGlass, 1);
        if (!effect) effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleDark];
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:effect];
        blur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        blur.frame = self.bounds;
        blur.alpha = clearGlass ? 1.0 : 0.65;
        blur.userInteractionEnabled = NO;
        [self addSubview:blur];
        _content = blur;
    }
    return self;
}
- (void)syncSublayerFrames {
    CGRect b = self.bounds;
    if (_backdrop) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _backdrop.frame = b;
        [CATransaction commit];
    }
    _content.frame = b;
}
- (void)setBounds:(CGRect)bounds {
    [super setBounds:bounds];
    [self syncSublayerFrames];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self syncSublayerFrames];
}
- (void)dealloc {
    _backdrop.delegate = nil;
}
@end

@interface SGRQueueCell : UICollectionViewListCell <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic) BOOL queueSwipeEnabled;
@property (nonatomic) CGFloat swipeMargin;
// Made when VoiceOver asks: what a row offers changes with its place, and a move fills no row anew.
@property (nonatomic, copy) NSArray<UIAccessibilityCustomAction *> *(^actions)(void);
@property (nonatomic, copy) void (^willBeginSwipe)(SGRQueueCell *cell);
@property (nonatomic, copy) void (^onQueue)(SGRQueueCell *cell);
@property (nonatomic) BOOL editMode;
@property (nonatomic) BOOL selectedForEdit;
@property (nonatomic) CGFloat editMargin;
- (void)setSelectedForEdit:(BOOL)selected animated:(BOOL)animated;
- (void)closeSwipeAnimated:(BOOL)animated;
- (void)setDragInteractive:(BOOL)interactive animated:(BOOL)animated;
- (void)endDragBackdropAnimated:(BOOL)animated;
- (void)endDragBackdropAnimated:(BOOL)animated completion:(dispatch_block_t)completion;
- (void)setDragStateActive:(BOOL)active animated:(BOOL)animated;
@end

@implementation SGRQueueCell {
    UIPanGestureRecognizer *_swipePan;
    UIView *_queueCapsule;
    UIImageView *_queueIcon;
    UIView *_checkmark;
    UIImageView *_checkIcon;
    // Cached sibling accessory views (e.g. reorder handle) so 120Hz pan frames avoid subview/class string scans.
    NSArray<UIView *> *_accessoryCache;
    UIImpactFeedbackGenerator *_impact;
    CGFloat _swipeOffset, _panOriginX;
    NSUInteger _queueAnimToken;
    BOOL _queueArmed, _queueIconBouncing, _committingQueue, _shifted, _leadingAnimating;
    SGRQueueDragShadowView *_dragShadow;
    SGRQueueDragBlurView *_dragBlur;
    dispatch_block_t _dragBackdropDone;
    NSUInteger _dragBackdropToken;
    BOOL _dragInteractive, _dragStateActive, _dragDropSettling, _dragBackdropVisible, _dragSavedClips, _dragPrevClips;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipe:)];
    _swipePan.delegate = self;
    _swipePan.enabled = NO;
    [self addGestureRecognizer:_swipePan];
    _checkmark = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 22, 22)];
    _checkmark.layer.cornerRadius = 11;
    _checkmark.layer.borderWidth = 1.5;
    _checkmark.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
    _checkmark.backgroundColor = UIColor.clearColor;
    _checkmark.userInteractionEnabled = NO;
    _checkmark.accessibilityElementsHidden = YES;
    _checkmark.hidden = YES;
    _checkmark.alpha = 0;
    static UIImage *checkImg;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:11.5 weight:UIImageSymbolWeightBold];
        checkImg = [[UIImage systemImageNamed:@"checkmark" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    _checkIcon = [[UIImageView alloc] initWithImage:checkImg];
    _checkIcon.frame = CGRectMake(5, 5, 12, 12);
    _checkIcon.contentMode = UIViewContentModeScaleAspectFit;
    _checkIcon.alpha = 0;
    [_checkmark addSubview:_checkIcon];
    [self.contentView addSubview:_checkmark];
    self.layer.allowsGroupOpacity = NO;
    self.contentView.layer.allowsGroupBlending = NO;
    return self;
}
- (void)setEditMode:(BOOL)editMode {
    _editMode = editMode;
    _checkmark.hidden = !editMode;
    _checkmark.alpha = editMode ? 1 : 0;
    [self updateCheckmarkAnimated:NO];
    [self setNeedsLayout];
}
- (void)setSelectedForEdit:(BOOL)selectedForEdit {
    [self setSelectedForEdit:selectedForEdit animated:NO];
}
- (void)setSelectedForEdit:(BOOL)selected animated:(BOOL)animated {
    _selectedForEdit = selected;
    UIAccessibilityTraits traits = UIAccessibilityTraitButton;
    if (_editMode && selected) traits |= UIAccessibilityTraitSelected;
    self.accessibilityTraits = traits;
    [self updateCheckmarkAnimated:animated];
    if (animated && selected && !SGRReduceMotion()) {
        _checkmark.transform = CGAffineTransformMakeScale(0.80, 0.80);
        __weak SGRQueueCell *weakSelf = self;
        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
                             SGRQueueCell *cell = weakSelf;
                             if (cell) cell->_checkmark.transform = CGAffineTransformIdentity;
                         }
                         completion:nil];
    } else {
        _checkmark.transform = CGAffineTransformIdentity;
    }
}
- (void)updateCheckmarkAnimated:(BOOL)animated {
    BOOL selected = _selectedForEdit;
    UIColor *accent = SGRPlayerLitColor(), *ink = SGRInkOnAccent(accent);
    __weak SGRQueueCell *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        if (selected) {
            cell->_checkmark.backgroundColor = accent;
            cell->_checkmark.layer.borderWidth = 0;
            cell->_checkmark.layer.borderColor = UIColor.clearColor.CGColor;
            cell->_checkIcon.tintColor = ink;
            cell->_checkIcon.alpha = 1;
        } else {
            cell->_checkmark.backgroundColor = UIColor.clearColor;
            cell->_checkmark.layer.borderWidth = 1.5;
            cell->_checkmark.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
            cell->_checkIcon.tintColor = ink;
            cell->_checkIcon.alpha = 0;
        }
    };
    if (animated && !SGRReduceMotion()) [UIView animateWithDuration:0.16 animations:apply];
    else apply();
}
- (void)layoutCheckmark {
    if (!_checkmark || _checkmark.hidden) return;
    [self.contentView bringSubviewToFront:_checkmark];
    CGRect bounds = self.contentView.bounds;
    BOOL rtl = [self isRTL];
    CGFloat x = rtl ? (bounds.size.width - _editMargin - 22) : _editMargin;
    _checkmark.frame = CGRectMake(x, round((bounds.size.height - 22) * 0.5), 22, 22);
}
- (BOOL)_disableRasterizeInAnimations {
    return YES;
}
- (void)setDragInteractive:(BOOL)interactive animated:(BOOL)animated {
    if (interactive) {
        _dragDropSettling = NO;
        _dragBackdropDone = nil;
    }
    _dragInteractive = interactive;
    [self updateDragBackdropAnimated:animated];
}
- (void)endDragBackdropAnimated:(BOOL)animated {
    [self endDragBackdropAnimated:animated completion:nil];
}
- (void)endDragBackdropAnimated:(BOOL)animated completion:(dispatch_block_t)completion {
    _dragInteractive = NO;
    _dragStateActive = NO;
    _dragDropSettling = YES;
    _dragBackdropDone = [completion copy];
    [self updateDragBackdropAnimated:animated];
}
- (void)setDragStateActive:(BOOL)active animated:(BOOL)animated {
    if (!active) {
        _dragDropSettling = NO;
    } else if (_dragDropSettling) {
        return;
    }
    _dragStateActive = active;
    [self updateDragBackdropAnimated:animated];
}
- (CGRect)dragBackdropFrame {
    return fullWidthRectInView(self, self.bounds);
}
- (void)layoutDragBackdrop {
    CGRect frame = [self dragBackdropFrame];
    _dragShadow.frame = frame;
    _dragBlur.frame = frame;
}
- (void)finishDragBackdropCompletion {
    dispatch_block_t finish = _dragBackdropDone;
    _dragBackdropDone = nil;
    if (finish) finish();
}
- (void)restoreDragClips {
    if (!_dragSavedClips) return;
    self.clipsToBounds = _dragPrevClips;
    _dragSavedClips = NO;
}
- (void)removeDragBackdropAnimations {
    [_dragShadow.layer removeAllAnimations];
    [_dragBlur.layer removeAllAnimations];
}
- (void)updateDragBackdropAnimated:(BOOL)animated {
    static const UIViewAnimationOptions kAnimOpts = UIViewAnimationOptionBeginFromCurrentState
        | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut;
    BOOL want = (_dragInteractive || _dragStateActive);
    BOOL settled = want ? (_dragBlur != nil) : (animated || (!_dragSavedClips && !_dragBackdropDone && (!_dragBlur || _dragBlur.hidden) && (!_dragShadow || _dragShadow.hidden)));
    if (want == _dragBackdropVisible && settled) return;
    _dragBackdropVisible = want;
    NSUInteger token = ++_dragBackdropToken;
    if (want) {
        _dragBackdropDone = nil;
        if (!_dragSavedClips) {
            _dragSavedClips = YES;
            _dragPrevClips = self.clipsToBounds;
            self.clipsToBounds = NO;
        }
        CGRect backdropFrame = [self dragBackdropFrame];
        if (!_dragShadow) {
            _dragShadow = [[SGRQueueDragShadowView alloc] initWithFrame:backdropFrame];
            _dragShadow.alpha = 0;
            [self insertSubview:_dragShadow atIndex:0];
        }
        if (!_dragBlur) {
            _dragBlur = [[SGRQueueDragBlurView alloc] initWithFrame:backdropFrame];
            _dragBlur.alpha = 0;
            [self insertSubview:_dragBlur atIndex:1];
        }
        _dragShadow.hidden = NO;
        _dragBlur.hidden = NO;
        [self sendSubviewToBack:_dragBlur];
        [self sendSubviewToBack:_dragShadow];
        _dragShadow.frame = backdropFrame;
        _dragBlur.frame = backdropFrame;
        void (^show)(void) = ^{
            self->_dragShadow.alpha = 1.0;
            self->_dragBlur.alpha = 1.0;
        };
        if (animated && !SGRReduceMotion()) {
            [UIView animateWithDuration:0.14 delay:0 options:kAnimOpts animations:show completion:nil];
        } else {
            [self removeDragBackdropAnimations];
            show();
        }
        return;
    }
    if (!_dragBlur && !_dragShadow) {
        [self restoreDragClips];
        [self finishDragBackdropCompletion];
        return;
    }
    __weak SGRQueueCell *weakSelf = self;
    void (^hide)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        cell->_dragShadow.alpha = 0;
        cell->_dragBlur.alpha = 0;
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        SGRQueueCell *cell = weakSelf;
        if (!cell || cell->_dragBackdropToken != token || cell->_dragBackdropVisible) return;
        cell->_dragShadow.hidden = YES;
        cell->_dragBlur.hidden = YES;
        [cell restoreDragClips];
        [cell finishDragBackdropCompletion];
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.13 delay:0 options:kAnimOpts animations:hide completion:done];
    } else {
        [self removeDragBackdropAnimations];
        hide();
        done(YES);
    }
}
- (void)setQueueSwipeEnabled:(BOOL)queueSwipeEnabled {
    _queueSwipeEnabled = queueSwipeEnabled;
    _swipePan.enabled = queueSwipeEnabled;
    if (!queueSwipeEnabled && (_shifted || _leadingAnimating || _swipeOffset > 0 || _committingQueue || (_queueCapsule && !_queueCapsule.hidden))) [self resetSwipeState];
}
- (void)resetQueueCapsule {
    if (!_queueCapsule) return;
    [_queueCapsule.layer removeAllAnimations];
    [_queueIcon.layer removeAllAnimations];
    _queueCapsule.hidden = YES;
    _queueCapsule.alpha = 0;
    _queueCapsule.backgroundColor = swipeQueueHintGray();
    _queueCapsule.transform = CGAffineTransformIdentity;
    _queueIcon.tintColor = UIColor.whiteColor;
    _queueIcon.transform = CGAffineTransformIdentity;
}
- (void)cancelLeadingAnimation {
    if (!_leadingAnimating) return;
    _leadingAnimating = NO;
    [self.contentView.layer removeAllAnimations];
    for (UIView *sub in _accessoryCache) [sub.layer removeAllAnimations];
}
- (void)resetSwipeState {
    _queueAnimToken++;
    _queueIconBouncing = NO;
    _queueArmed = NO;
    _committingQueue = NO;
    _swipeOffset = 0;
    _panOriginX = 0;
    _impact = nil;
    if (_shifted || _leadingAnimating) {
        [self cancelLeadingAnimation];
        [self applyRowOffset:0];
    }
    _accessoryCache = nil;
    [self resetQueueCapsule];
}
- (void)ensureQueueCapsule {
    if (_queueCapsule) return;
    _queueCapsule = [UIView new];
    _queueCapsule.backgroundColor = swipeQueueHintGray();
    _queueCapsule.layer.cornerCurve = kCACornerCurveCircular;
    _queueCapsule.clipsToBounds = YES;
    _queueCapsule.alpha = 0;
    _queueCapsule.hidden = YES;
    _queueCapsule.userInteractionEnabled = NO;
    _queueIcon = [[UIImageView alloc] initWithImage:swipeQueueImage()];
    _queueIcon.tintColor = UIColor.whiteColor;
    _queueIcon.contentMode = UIViewContentModeScaleAspectFit;
    _queueIcon.frame = CGRectMake(0, 0, 22, 22);
    _queueIcon.userInteractionEnabled = NO;
    _queueIcon.accessibilityElementsHidden = YES;
    [_queueCapsule addSubview:_queueIcon];
    [self insertSubview:_queueCapsule atIndex:0];
}
- (BOOL)isRTL { return self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft; }
- (void)rebuildAccessoryCache {
    NSMutableArray<UIView *> *found = nil;
    for (UIView *sub in self.subviews) {
        if (sub == self.contentView || sub == _queueCapsule ||
            sub == _dragShadow || sub == _dragBlur ||
            sub == self.backgroundView || sub == self.selectedBackgroundView ||
            SGClassEndsWith(sub.class, @"BackgroundView") ||
            SGClassNamed(sub.class, @"SwipeAction")) continue;
        if (!found) found = [NSMutableArray arrayWithCapacity:2];
        [found addObject:sub];
    }
    _accessoryCache = found;
}
- (void)setAccessoryTransform:(CGAffineTransform)shift {
    for (UIView *sub in _accessoryCache) sub.transform = shift;
}
- (CGFloat)effectiveMargin {
    return _swipeMargin > 1 ? _swipeMargin : 16.0;
}
- (void)collapseQueueCapsule {
    if (!_queueCapsule) return;
    BOOL rtl = [self isRTL];
    CGFloat midY = self.bounds.size.height * 0.5;
    _queueCapsule.bounds = CGRectMake(0, 0, 18.0, 18.0);
    _queueCapsule.center = CGPointMake(rtl ? self.bounds.size.width - 18.0 : 18.0, midY);
    _queueCapsule.layer.cornerRadius = 9.0;
    _queueCapsule.alpha = 0;
    _queueIcon.center = CGPointMake(9.0, 9.0);
    _queueIcon.transform = CGAffineTransformMakeScale(0.55, 0.55);
}
- (void)applyRowOffset:(CGFloat)logicalX {
    CGFloat dx = [self isRTL] ? -logicalX : logicalX;
    BOOL moving = fabs(dx) >= 0.01;
    CGAffineTransform shift = moving ? CGAffineTransformMakeTranslation(dx, 0) : CGAffineTransformIdentity;
    self.contentView.transform = shift;
    [self setAccessoryTransform:shift];
    _shifted = moving;
}
- (void)layoutQueueCapsule {
    if (!_queueCapsule) return;
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, midY = h * 0.5;
    BOOL rtl = [self isRTL];
    CGFloat margin = [self effectiveMargin];
    CGFloat qOff = _swipeOffset;
    CGFloat showOffset = swipeRevealOffsetForWidth(w);
    CGFloat triggerOffset = swipeTriggerOffsetForWidth(w);
    if (qOff < showOffset) {
        _queueCapsule.alpha = 0;
        if (UIView.inheritedAnimationDuration <= 0) _queueCapsule.hidden = YES;
        return;
    }
    _queueCapsule.hidden = NO;
    CGFloat capLeft = 9.0, capRight = MIN(w - 9.0, margin + qOff - 8.0);
    CGFloat capW = MAX(18.0, capRight - capLeft);
    CGFloat t = MIN(1.0, MAX(0.0, (qOff - showOffset) / MAX(1.0, triggerOffset - showOffset)));
    CGFloat eased = 1.0 - (1.0 - t) * (1.0 - t);
    CGFloat capH = MIN(capW, MIN(MAX(28.0, h - 8.0), 18.0 + 30.0 * eased));
    CGFloat x = rtl ? (w - capLeft - capW) : capLeft;
    _queueCapsule.bounds = CGRectMake(0, 0, capW, capH);
    _queueCapsule.center = CGPointMake(x + capW * 0.5, midY);
    _queueCapsule.layer.cornerRadius = capH * 0.5;
    if (!_queueArmed && !_committingQueue) _queueCapsule.alpha = MIN(1.0, t * 1.45);
    _queueIcon.center = CGPointMake(capW * 0.5, capH * 0.5);
    if (!_queueArmed && !_queueIconBouncing) {
        CGFloat s = 0.55 + 0.45 * eased;
        _queueIcon.transform = CGAffineTransformMakeScale(s, s);
    }
}
- (void)setQueueCapsuleArmed:(BOOL)armed animated:(BOOL)animated {
    UIView *capsule = _queueCapsule;
    UIImageView *icon = _queueIcon;
    if (!capsule) return;
    UIColor *targetColor = armed ? swipeQueueGreen() : swipeQueueHintGray();
    UIColor *targetIconColor = armed ? UIColor.blackColor : UIColor.whiteColor;
    void (^applyColor)(void) = ^{
        capsule.backgroundColor = targetColor;
        icon.tintColor = targetIconColor;
        if (armed) capsule.alpha = 1.0;
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:kSwipeHighlightDuration delay:0
                            options:kSwipeAnimOpts
                         animations:applyColor completion:nil];
    } else {
        applyColor();
    }
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != _swipePan) return YES;
    if (!_queueSwipeEnabled || _committingQueue || _dragInteractive || _dragStateActive
        || self.configurationState.isSwiped || self.configurationState.cellDragState != UICellConfigurationDragStateNone) return NO;
    CGPoint vel = [_swipePan velocityInView:self];
    if (fabs(vel.x) <= fabs(vel.y) * 1.05) return NO;
    // Leave trailing-to-leading drags to UIKit's native Remove swipe action (sub_1002fe238).
    CGFloat logicalVel = [self isRTL] ? -vel.x : vel.x;
    if (logicalVel <= 0) return NO;
    // Leave the reorder handle zone to the drag handle.
    if (self.accessories.count) {
        CGFloat locX = [_swipePan locationInView:self].x;
        CGFloat handleZone = MAX(52.0, [self effectiveMargin] + 36.0);
        if ([self isRTL] ? locX <= handleZone : locX >= self.bounds.size.width - handleZone) return NO;
    }
    return YES;
}
- (void)handleSwipe:(UIPanGestureRecognizer *)pan {
    if (_committingQueue || self.bounds.size.width < 1.0) return;
    BOOL rtl = [self isRTL];
    __weak SGRQueueCell *weakSelf = self;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            [self ensureQueueCapsule];
            if (!_accessoryCache) [self rebuildAccessoryCache];
            self.highlighted = NO;
            if (_willBeginSwipe) _willBeginSwipe(self);
            _queueAnimToken++;
            _queueIconBouncing = NO;
            [self cancelLeadingAnimation];
            _panOriginX = [pan translationInView:self].x;
            _queueArmed = NO;
            [self setQueueCapsuleArmed:NO animated:NO];
            _impact = [[UIImpactFeedbackGenerator alloc] initWithStyle:kSwipeHapticStyle];
            [_impact prepare];
            _queueCapsule.transform = CGAffineTransformIdentity;
            break;
        case UIGestureRecognizerStateChanged: {
            CGFloat w = self.bounds.size.width;
            CGFloat triggerOffset = swipeTriggerOffsetForWidth(w);
            CGFloat dx = [pan translationInView:self].x - _panOriginX;
            CGFloat raw = MAX(0.0, rtl ? -dx : dx);
            _swipeOffset = swipeRubberBand(raw, triggerOffset, w);
            BOOL armed = raw > triggerOffset;
            if (armed != _queueArmed) {
                _queueArmed = armed;
                [self setQueueCapsuleArmed:armed animated:YES];
                if (armed) {
                    playSwipeConfirmHaptic(_impact);
                    NSUInteger token = ++_queueAnimToken;
                    _queueIconBouncing = YES;
                    _queueIcon.transform = CGAffineTransformMakeScale(1.22, 1.22);
                    void (^settleIcon)(void) = ^{
                        SGRQueueCell *cell = weakSelf;
                        if (cell && cell->_queueAnimToken == token) cell->_queueIcon.transform = CGAffineTransformIdentity;
                    };
                    void (^doneIcon)(BOOL) = ^(BOOL finished) {
                        SGRQueueCell *cell = weakSelf;
                        if (cell && cell->_queueAnimToken == token) cell->_queueIconBouncing = NO;
                    };
                    if (SGRReduceMotion()) { settleIcon(); doneIcon(YES); }
                    else [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.62 initialSpringVelocity:0.6
                                             options:kSwipeAnimOpts animations:settleIcon completion:doneIcon];
                }
            }
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            [self applyRowOffset:_swipeOffset];
            [self layoutQueueCapsule];
            [CATransaction commit];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            BOOL ended = pan.state == UIGestureRecognizerStateEnded;
            CGFloat dx = [pan translationInView:self].x - _panOriginX;
            CGFloat raw = MAX(0.0, rtl ? -dx : dx);
            BOOL shouldCommit = ended && raw > swipeTriggerOffsetForWidth(self.bounds.size.width);
            BOOL needsHaptic = !_queueArmed;
            _impact = nil;
            if (shouldCommit) [self commitQueueWithHaptic:needsHaptic];
            else [self closeSwipeAnimated:YES];
            break;
        }
        default: break;
    }
}
- (void)settleSwipeAnimated:(BOOL)animated delay:(NSTimeInterval)delay committing:(BOOL)committing {
    NSUInteger token = ++_queueAnimToken;
    _queueIconBouncing = NO;
    _queueArmed = NO;
    _swipeOffset = 0;
    __weak SGRQueueCell *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        [cell applyRowOffset:0];
        [cell collapseQueueCapsule];
    };
    void (^finish)(BOOL) = ^(BOOL finished) {
        SGRQueueCell *cell = weakSelf;
        if (!cell || cell->_queueAnimToken != token || cell->_committingQueue != committing) return;
        cell->_leadingAnimating = NO;
        if (committing || cell->_swipeOffset < swipeRevealOffsetForWidth(cell.bounds.size.width)) [cell resetQueueCapsule];
        if (committing) cell->_committingQueue = NO;
    };
    if (animated && !SGRReduceMotion()) {
        _leadingAnimating = YES;
        [UIView animateWithDuration:kSwipeResetDuration delay:delay
             usingSpringWithDamping:kSwipeResetDamping initialSpringVelocity:kSwipeResetSpringVelocity
                            options:kSwipeAnimOpts animations:apply completion:finish];
    } else {
        _leadingAnimating = NO;
        apply();
        finish(YES);
    }
}
- (void)closeSwipeAnimated:(BOOL)animated {
    if (_committingQueue || (!_shifted && !_leadingAnimating && _swipeOffset < 0.5 && (!_queueCapsule || _queueCapsule.hidden))) return;
    [self settleSwipeAnimated:animated delay:0 committing:NO];
}
- (void)commitQueueWithHaptic:(BOOL)needsHaptic {
    if (_committingQueue) return;
    if (needsHaptic) playSwipeConfirmHaptic(nil);
    _committingQueue = YES;
    _impact = nil;
    if (_queueCapsule) [self setQueueCapsuleArmed:YES animated:needsHaptic];
    if (_onQueue) _onQueue(self);
    [self settleSwipeAnimated:YES delay:kSwipeCommitDelay committing:YES];
}
- (void)layoutSubviews {
    if (_committingQueue) {
        [super layoutSubviews];
        return;
    }
    if (!_shifted) {
        [super layoutSubviews];
        if ((_dragBlur && !_dragBlur.hidden) || (_dragShadow && !_dragShadow.hidden)) [self layoutDragBackdrop];
        if (_queueCapsule && _swipeOffset >= swipeRevealOffsetForWidth(self.bounds.size.width)) [self layoutQueueCapsule];
        [self layoutCheckmark];
        return;
    }
    // Reset our leading-swipe transform around super layoutSubviews so UIKit lays out accessories accurately.
    CGFloat dx = [self isRTL] ? -_swipeOffset : _swipeOffset;
    CGAffineTransform shift = fabs(dx) >= 0.01 ? CGAffineTransformMakeTranslation(dx, 0) : CGAffineTransformIdentity;
    self.contentView.transform = CGAffineTransformIdentity;
    [self setAccessoryTransform:CGAffineTransformIdentity];
    [super layoutSubviews];
    if ((_dragBlur && !_dragBlur.hidden) || (_dragShadow && !_dragShadow.hidden)) [self layoutDragBackdrop];
    [self rebuildAccessoryCache];
    self.contentView.transform = shift;
    [self setAccessoryTransform:shift];
    _shifted = !CGAffineTransformIsIdentity(shift);
    if (_queueCapsule && (_shifted || _swipeOffset >= swipeRevealOffsetForWidth(self.bounds.size.width))) [self layoutQueueCapsule];
    [self layoutCheckmark];
}
- (void)prepareForReuse {
    [super prepareForReuse];
    _dragInteractive = NO;
    _dragStateActive = NO;
    _dragDropSettling = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    clearEdgeFeatherMaskOnView(self);
    clearHistoryClip(self);
    [CATransaction commit];
    if (_dragBackdropVisible || _dragBlur || _dragShadow || _dragSavedClips || _dragBackdropDone) [self updateDragBackdropAnimated:NO];
    self.alpha = 1.0;
    self.transform = CGAffineTransformIdentity;
    _editMode = NO;
    _selectedForEdit = NO;
    _editMargin = 0;
    _checkmark.hidden = YES;
    _checkmark.alpha = 0;
    _checkmark.transform = CGAffineTransformIdentity;
    _checkIcon.alpha = 0;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    [self resetSwipeState];
}
- (void)dealloc {
    dispatch_block_t finish = _dragBackdropDone;
    _dragBackdropDone = nil;
    if (finish) finish();
}
- (NSArray<UIAccessibilityCustomAction *> *)accessibilityCustomActions { return self.actions ? self.actions() : @[]; }
@end

// The player's own pan, which pulls it down, takes a sideways drag as well, before a row's swipe can. A swipe also waits for
// it, so making it wait stops both: it is off while a finger is on the list, as it is for the volume (PlayerVolume.m).
@interface SGRQueueHold : UIGestureRecognizer
@end
@implementation SGRQueueHold {
    NSMutableArray<UIGestureRecognizer *> *_off;
    NSUInteger _fingers;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _fingers += touches.count;
    if (_off) return;
    _off = [NSMutableArray array];
    for (UIView *view = self.view.superview; view; view = view.superview)
        for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
            if (!recognizer.enabled || ![recognizer isKindOfClass:UIPanGestureRecognizer.class]) continue;
            recognizer.enabled = NO;
            [_off addObject:recognizer];
        }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _fingers -= MIN(_fingers, touches.count);
    if (!_fingers) self.state = UIGestureRecognizerStateFailed;
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { self.state = UIGestureRecognizerStateFailed; }
// Another recognizer, a scroll or a swipe, does not stop this one.
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
- (void)reset {
    [super reset];
    _fingers = 0;
    for (UIGestureRecognizer *recognizer in _off) recognizer.enabled = YES;
    _off = nil;
}
- (void)dealloc {
    for (UIGestureRecognizer *recognizer in _off) recognizer.enabled = YES;
}
@end

@interface UICollectionView (SGRQueue)
- (id)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration;
@end
@interface SGRQueueList : UICollectionView
@property (nonatomic, readonly) BOOL hasInteractiveMovement;
@property (nonatomic, readonly, weak) SGRQueueCell *backdropCell;
@property (nonatomic, copy) dispatch_block_t interactiveMovementDidBegin;
@property (nonatomic, copy) dispatch_block_t interactiveMovementDidEnd;
@property (nonatomic, copy) dispatch_block_t dragBackdropDidBegin;
@property (nonatomic, copy) dispatch_block_t dragBackdropDidUpdate;
@property (nonatomic, copy) dispatch_block_t dragBackdropDidEnd;
@end
@implementation SGRQueueList {
    NSUInteger _movementGeneration;
    NSUInteger _backdropGeneration;
    __weak SGRQueueCell *_draggedCell;
    __weak SGRQueueCell *_backdropCell;
    NSInteger _draggedSection;
    BOOL _hasDraggedSection;
    BOOL _hasDragBounds;
    BOOL _dragHasHeader;
    BOOL _dragHasNextHeader;
    CGFloat _dragMinY;
    CGFloat _dragMaxY;
    CGFloat _dragTopGap;
    CGFloat _dragBottomGap;
    CGFloat _dragLastContentHeight;
    BOOL _backdropActive;
    BOOL _savedListClips;
    BOOL _prevListClips;
}
- (void)resetDragBounds {
    _hasDraggedSection = NO;
    _draggedSection = NSNotFound;
    _hasDragBounds = NO;
    _dragHasHeader = NO;
    _dragHasNextHeader = NO;
    _dragMinY = 0.0;
    _dragMaxY = 0.0;
    _dragTopGap = 0.0;
    _dragBottomGap = 0.0;
    _dragLastContentHeight = 0.0;
}
- (UICollectionViewLayoutAttributes *)headerAttributesForSection:(NSInteger)section {
    if (section < 0 || section >= [self numberOfSections]) return nil;
    return [self layoutAttributesForSupplementaryElementOfKind:UICollectionElementKindSectionHeader
                                                   atIndexPath:[NSIndexPath indexPathForItem:0 inSection:section]];
}
- (void)captureDragBoundsForSection:(NSInteger)section {
    _hasDragBounds = NO;
    _dragHasHeader = NO;
    _dragHasNextHeader = NO;
    _dragTopGap = 0.0;
    _dragBottomGap = 0.0;
    _dragLastContentHeight = self.contentSize.height;
    NSInteger sectionCount = [self numberOfSections];
    if (section < 0 || section >= sectionCount) return;
    NSInteger count = [self numberOfItemsInSection:section];
    if (count <= 0) return;
    UICollectionViewLayoutAttributes *firstAttrs = [self layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:section]];
    UICollectionViewLayoutAttributes *lastAttrs = count > 1
        ? [self layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:count - 1 inSection:section]]
        : firstAttrs;
    if (!firstAttrs && !lastAttrs) return;
    CGFloat minY = firstAttrs ? CGRectGetMidY(firstAttrs.frame) : CGRectGetMidY(lastAttrs.frame);
    CGFloat maxY = lastAttrs ? CGRectGetMidY(lastAttrs.frame) : CGRectGetMidY(firstAttrs.frame);
    if (!isfinite(minY) || !isfinite(maxY)) return;
    if (minY > maxY) { CGFloat swap = minY; minY = maxY; maxY = swap; }
    _dragMinY = minY;
    _dragMaxY = maxY;
    _hasDragBounds = YES;
    UICollectionViewLayoutAttributes *headerAttrs = [self headerAttributesForSection:section];
    if (headerAttrs && isfinite(CGRectGetMaxY(headerAttrs.frame))) {
        _dragHasHeader = YES;
        _dragTopGap = minY - CGRectGetMaxY(headerAttrs.frame);
    }
    if (section + 1 < sectionCount) {
        UICollectionViewLayoutAttributes *nextHeader = [self headerAttributesForSection:section + 1];
        if (nextHeader && isfinite(CGRectGetMinY(nextHeader.frame))) {
            _dragHasNextHeader = YES;
            _dragBottomGap = CGRectGetMinY(nextHeader.frame) - maxY;
        }
    } else if (isfinite(_dragLastContentHeight)) {
        _dragBottomGap = _dragLastContentHeight - maxY;
    }
}
- (void)setDragBackdropUnclipped:(BOOL)unclipped {
    if (unclipped) {
        if (!_savedListClips) {
            _savedListClips = YES;
            _prevListClips = self.clipsToBounds;
            self.clipsToBounds = NO;
        }
        return;
    }
    if (_savedListClips) {
        self.clipsToBounds = _prevListClips;
        _savedListClips = NO;
    }
}
- (BOOL)beginInteractiveMovementForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (!indexPath || indexPath.section < 0 || indexPath.section >= [self numberOfSections]) return NO;
    // Capture stationary section bounds BEFORE super begins interactive movement and alters item attributes.
    [self captureDragBoundsForSection:indexPath.section];
    BOOL began = [super beginInteractiveMovementForItemAtIndexPath:indexPath];
    if (began) {
        _movementGeneration++;
        _hasInteractiveMovement = YES;
        _draggedSection = indexPath.section;
        _hasDraggedSection = YES;
        _backdropGeneration++;
        _backdropActive = YES;
        [self setDragBackdropUnclipped:YES];
        UICollectionViewCell *cell = [self cellForItemAtIndexPath:indexPath];
        _draggedCell = [cell isKindOfClass:SGRQueueCell.class] ? (SGRQueueCell *)cell : nil;
        _backdropCell = _draggedCell;
        if (_dragBackdropDidBegin) _dragBackdropDidBegin();
        if (_draggedCell) [_draggedCell setDragInteractive:YES animated:!SGRReduceMotion()];
        if (_interactiveMovementDidBegin) _interactiveMovementDidBegin();
    } else {
        [self resetDragBounds];
    }
    return began;
}
- (void)updateInteractiveMovementTargetPosition:(CGPoint)targetPosition {
    if (!isfinite(targetPosition.x) || !isfinite(targetPosition.y)) return;
    if (_hasDraggedSection && _draggedSection >= 0 && _draggedSection < [self numberOfSections]) {
        // Refresh bounds only from stationary headers/contentSize when layout height changes
        // (e.g. offscreen self-sized rows measured during auto-scroll), never from moving item attributes.
        CGFloat contentHeight = self.contentSize.height;
        if (_hasDragBounds && isfinite(contentHeight) && fabs(contentHeight - _dragLastContentHeight) > 1.0) {
            _dragLastContentHeight = contentHeight;
            if (_dragHasHeader) {
                UICollectionViewLayoutAttributes *headerAttrs = [self headerAttributesForSection:_draggedSection];
                if (headerAttrs && isfinite(CGRectGetMaxY(headerAttrs.frame))) {
                    _dragMinY = CGRectGetMaxY(headerAttrs.frame) + _dragTopGap;
                }
            }
            if (_dragHasNextHeader) {
                UICollectionViewLayoutAttributes *nextHeader = [self headerAttributesForSection:_draggedSection + 1];
                if (nextHeader && isfinite(CGRectGetMinY(nextHeader.frame))) {
                    _dragMaxY = CGRectGetMinY(nextHeader.frame) - _dragBottomGap;
                }
            } else {
                _dragMaxY = contentHeight - _dragBottomGap;
            }
            if (_dragMinY > _dragMaxY) {
                CGFloat mid = (_dragMinY + _dragMaxY) * 0.5;
                _dragMinY = _dragMaxY = mid;
            }
        }
        if (_hasDragBounds && isfinite(_dragMinY) && isfinite(_dragMaxY)) {
            targetPosition.y = MIN(MAX(targetPosition.y, _dragMinY), _dragMaxY);
        }
        // Keep lifted rows locked horizontally so full-width drag blur never drifts sideways.
        targetPosition.x = CGRectGetMidX(self.bounds);
    }
    [super updateInteractiveMovementTargetPosition:targetPosition];
    if (_backdropActive && _dragBackdropDidUpdate) _dragBackdropDidUpdate();
}

- (dispatch_block_t)makeBackdropFinishForGeneration:(NSUInteger)backdropGeneration {
    __weak SGRQueueList *weakSelf = self;
    return ^{
        SGRQueueList *list = weakSelf;
        if (!list || list->_backdropGeneration != backdropGeneration || list->_hasInteractiveMovement) return;
        list->_backdropActive = NO;
        list->_backdropCell = nil;
        [list setDragBackdropUnclipped:NO];
        if (list->_dragBackdropDidEnd) list->_dragBackdropDidEnd();
    };
}
- (void)finishDragWithAnimatedBackdrop:(BOOL)animated {
    SGRQueueCell *cell = _draggedCell;
    _draggedCell = nil;
    _hasInteractiveMovement = NO;
    [self resetDragBounds];
    dispatch_block_t finishBackdrop = _backdropActive ? [self makeBackdropFinishForGeneration:_backdropGeneration] : nil;
    if (cell) [cell endDragBackdropAnimated:animated completion:finishBackdrop];
    else if (finishBackdrop) finishBackdrop();
}
- (void)endInteractiveMovement {
    [super endInteractiveMovement];
    if (!_hasInteractiveMovement) return;
    NSUInteger generation = _movementGeneration;
    __weak SGRQueueList *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        SGRQueueList *list = weakSelf;
        if (!list || list->_movementGeneration != generation) return;
        [list finishDragWithAnimatedBackdrop:!SGRReduceMotion()];
        if (list->_interactiveMovementDidEnd) list->_interactiveMovementDidEnd();
    });
}
- (void)cancelInteractiveMovement {
    if (_hasInteractiveMovement) {
        _movementGeneration++;
        [self finishDragWithAnimatedBackdrop:(self.window != nil && !SGRReduceMotion())];
        [super cancelInteractiveMovement];
        if (_interactiveMovementDidEnd) _interactiveMovementDidEnd();
        return;
    }
    [super cancelInteractiveMovement];
}
- (id)_contextMenuInteraction:(UIContextMenuInteraction *)interaction styleForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration {
    id style = [UICollectionView instancesRespondToSelector:_cmd] ? [super _contextMenuInteraction:interaction styleForMenuWithConfiguration:configuration] : nil;
    return SGRMenuStyle(style, self);
}
@end

// The switch at the end of the Autoplay heading. The whole of this is the switch to a finger.
@interface SGRQueueSwitch : UIView
@property (nonatomic, readonly) UISwitch *control;
@end
@implementation SGRQueueSwitch
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _control = [UISwitch new];
    _control.onTintColor = SGRPlayerLitColor();
    _control.accessibilityLabel = SGL(@"Autoplay");
    [self addSubview:_control];
    return self;
}
- (CGSize)sizeThatFits:(CGSize)size { return CGSizeMake(_control.bounds.size.width, 44); }
- (void)layoutSubviews {
    [super layoutSubviews];
    _control.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
}
// A touch beside the switch is given to the part of it that takes touches, which is not the UISwitch itself.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    return [self pointInside:point withEvent:event] ? [_control hitTest:CGPointMake(CGRectGetMidX(_control.bounds), CGRectGetMidY(_control.bounds)) withEvent:event] : nil;
}
@end

#pragma mark - preview card

static NSDateFormatter *podcastDateFormatter(BOOL includeYear) {
    static NSDateFormatter *sameYear, *priorYear;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sameYear = [NSDateFormatter new];
        sameYear.locale = NSLocale.autoupdatingCurrentLocale;
        [sameYear setLocalizedDateFormatFromTemplate:@"MMM d"];
        priorYear = [NSDateFormatter new];
        priorYear.locale = NSLocale.autoupdatingCurrentLocale;
        [priorYear setLocalizedDateFormatFromTemplate:@"MM/dd/yyyy"];
    });
    return includeYear ? priorYear : sameYear;
}

static NSString *relativeEpisodeDate(NSDate *date) {
    if (!date) return @"";
    NSDate *now = NSDate.date;
    NSTimeInterval elapsed = [now timeIntervalSinceDate:date];
    if (elapsed >= 0.0 && elapsed < 60.0) return SGL(@"Just now");
    if (elapsed >= 60.0 && elapsed < 3600.0) return [NSString stringWithFormat:SGL(@"%ldm ago"), (long)floor(elapsed / 60.0)];
    if (elapsed >= 3600.0 && elapsed < 86400.0) return [NSString stringWithFormat:SGL(@"%ldh ago"), (long)floor(elapsed / 3600.0)];
    if (elapsed >= 86400.0 && elapsed < 604800.0) return [NSString stringWithFormat:SGL(@"%ldd ago"), (long)floor(elapsed / 86400.0)];
    NSCalendar *cal = NSCalendar.currentCalendar;
    BOOL sameYear = [cal component:NSCalendarUnitYear fromDate:date] == [cal component:NSCalendarUnitYear fromDate:now];
    return [podcastDateFormatter(!sameYear) stringFromDate:date] ?: @"";
}

static UIImage *explicitBadgeImage(void) {
    static UIImage *badge;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const CGFloat side = 8.0, s = side / 12.3333, r = 0.28 * s;
        UIGraphicsImageRendererFormat *fmt = UIGraphicsImageRendererFormat.preferredFormat;
        fmt.opaque = NO;
        badge = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [[UIColor colorWithWhite:1.0 alpha:0.60] setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side) cornerRadius:1.6] fill];
            CGContextSetBlendMode(ctx.CGContext, kCGBlendModeDestinationOut);
            [UIColor.blackColor setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 3.17 * s, 1.3333 * s, 6.00 * s) cornerRadius:r] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 3.17 * s, 4.3333 * s, 1.00 * s) cornerRadius:r] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 5.67 * s, 4.0000 * s, 1.00 * s) cornerRadius:r] fill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(4.00 * s, 8.17 * s, 4.3333 * s, 1.00 * s) cornerRadius:r] fill];
        }];
    });
    return badge;
}

enum {
    kPreviewFontSongTitle = 0,
    kPreviewFontSongArtist,
    kPreviewFontSongAlbum,
    kPreviewFontEpMeta,
    kPreviewFontEpTitle,
    kPreviewFontEpDesc,
};

static UIFont *previewFont(NSUInteger slot) {
    static NSArray<UIFont *> *fonts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fonts = @[
            [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold],
            [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular],
            [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular],
            [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium],
            [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular],
            [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular],
        ];
    });
    return fonts[slot];
}

static inline CGFloat previewTextWidth(NSString *text, UIFont *font) {
    return (text.length && font) ? ceil([text sizeWithAttributes:@{NSFontAttributeName: font}].width) : 0.0;
}

static CGFloat measuredTextHeight(NSString *text, UIFont *font, CGFloat width, NSUInteger maxLines) {
    if (!text.length || !font || !maxLines) return 0;
    CGFloat single = ceil(font.lineHeight);
    if (maxLines == 1) return single;
    CGFloat cap = ceil(font.lineHeight * maxLines + 2);
    CGFloat measured = ceil([text boundingRectWithSize:CGSizeMake(MAX(1, width), cap + 2)
                                               options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                            attributes:@{NSFontAttributeName: font} context:nil].size.height);
    return MIN(cap, MAX(single, measured));
}

static inline BOOL stringsEqualOrBothNil(NSString *a, NSString *b) {
    return a == b || [a isEqualToString:b];
}

static inline void placePreviewLabel(UILabel *label, NSString *text, UIFont *font, UIColor *color, CGRect frame, BOOL hidden) {
    label.hidden = hidden;
    if (hidden) return;
    label.text = text;
    label.font = font;
    label.textColor = color;
    label.frame = frame;
}

@interface SGRQueuePreviewViewController : UIViewController
@property (nonatomic, copy) NSString *titleText, *artistText, *albumText, *episodeDescription;
@property (nonatomic) NSDate *publishDate;
@property (nonatomic) BOOL episode, explicitFlag;
@property (nonatomic) NSURL *coverURL;
@property (nonatomic) UIImage *coverImage;
- (void)applyExtendedSong:(SGRQueueSong *)song;
- (void)prepareForDismissal;
@end

@implementation SGRQueuePreviewViewController {
    UIView *_content;
    UIImageView *_art, *_explicit, *_chevron;
    CALayer *_rim, *_rimMask;
    CAGradientLayer *_rimGrad;
    UILabel *_meta, *_titleLabel, *_artistLabel, *_secondary;
    CGSize _cardSize;
}

- (void)setCoverImage:(UIImage *)coverImage {
    _coverImage = coverImage;
    if (_art && coverImage) _art.image = coverImage;
}

#pragma mark - artwork border & layers

- (void)applyArtworkBorder {
    if (!_rim || !_rimGrad || !_rimMask) return;
    CGFloat scale = MAX(1.0, self.traitCollection.displayScale > 0 ? self.traitCollection.displayScale : UIScreen.mainScreen.scale);
    CGFloat stroke = 1.0 / scale;
    CGRect b = _rim.bounds;
    CGFloat r = _art.layer.cornerRadius;
    if (CGRectEqualToRect(_rimGrad.frame, b) && CGRectEqualToRect(_rimMask.frame, b)
        && fabs(_rimMask.borderWidth - stroke) < 0.001 && fabs(_rimMask.cornerRadius - r) < 0.001) {
        return;
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rimGrad.frame = b;
    _rimMask.frame = b;
    _rimMask.borderWidth = stroke;
    _rimMask.cornerRadius = r;
    [CATransaction commit];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (_rim && previous && previous.displayScale != self.traitCollection.displayScale) [self applyArtworkBorder];
}

- (void)updateArtworkFrame:(CGRect)frame {
    _art.frame = frame;
    _rim.frame = frame;
    [self applyArtworkBorder];
}

#pragma mark - view setup

- (UILabel *)makePreviewLabelWithLines:(NSInteger)lines {
    UILabel *label = [UILabel new];
    label.numberOfLines = lines;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.userInteractionEnabled = NO;
    label.accessibilityElementsHidden = YES;
    [_content addSubview:label];
    return label;
}

- (void)setupArtworkViews {
    const CGFloat artSide = _episode ? 94.0 : 92.0;
    const CGFloat pad = _episode ? 14.5 : 16.0;
    const CGFloat artRadius = _episode ? 18.0 : 16.0;

    _art = [[UIImageView alloc] initWithFrame:CGRectMake(pad, pad, artSide, artSide)];
    _art.contentMode = UIViewContentModeScaleAspectFill;
    _art.clipsToBounds = YES;
    _art.layer.cornerRadius = artRadius;
    _art.layer.cornerCurve = kCACornerCurveContinuous;
    _art.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    _art.userInteractionEnabled = NO;
    _art.accessibilityElementsHidden = YES;
    _art.image = _coverImage ?: SGNoSongCover();
    if (!_coverImage && _coverURL) {
        __weak UIImageView *weakArt = _art;
        SGSongCover(_coverURL, ^(UIImage *loaded) { if (weakArt && loaded) weakArt.image = loaded; });
    }
    [_content addSubview:_art];

    // Subtle diagonal specular rim around the cover, masked with a continuous-curve border matching _art.
    _rim = [CALayer layer];
    _rim.frame = _art.frame;
    _rim.cornerRadius = artRadius;
    _rim.cornerCurve = kCACornerCurveContinuous;
    _rim.masksToBounds = YES;

    _rimGrad = [CAGradientLayer layer];
    _rimGrad.startPoint = CGPointZero;
    _rimGrad.endPoint = CGPointMake(1, 1);
    _rimGrad.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.08].CGColor, (id)[UIColor colorWithWhite:1 alpha:0.01].CGColor,
                        (id)[UIColor colorWithWhite:1 alpha:0.01].CGColor, (id)[UIColor colorWithWhite:1 alpha:0.05].CGColor];
    _rimGrad.locations = @[@0.0, @0.35, @0.65, @1.0];

    _rimMask = [CALayer layer];
    _rimMask.cornerRadius = artRadius;
    _rimMask.cornerCurve = kCACornerCurveContinuous;
    _rimMask.borderColor = UIColor.whiteColor.CGColor;
    _rimGrad.mask = _rimMask;

    [_rim addSublayer:_rimGrad];
    [self applyArtworkBorder];
    [_content.layer addSublayer:_rim];
}

- (void)setupLabelsAndAccessories {
    _titleLabel = [self makePreviewLabelWithLines:2];
    _titleLabel.textColor = UIColor.whiteColor;
    _secondary = [self makePreviewLabelWithLines:2];

    if (_episode) {
        _meta = [self makePreviewLabelWithLines:1];

        _explicit = [[UIImageView alloc] initWithImage:explicitBadgeImage()];
        _explicit.contentMode = UIViewContentModeScaleAspectFit;
        _explicit.hidden = YES;
        _explicit.userInteractionEnabled = NO;
        _explicit.accessibilityElementsHidden = YES;
        [_content addSubview:_explicit];
    } else {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightRegular];
        UIImage *img = [[[UIImage systemImageNamed:@"chevron.forward" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] imageFlippedForRightToLeftLayoutDirection];
        _chevron = [[UIImageView alloc] initWithImage:img];
        _chevron.tintColor = [UIColor colorWithWhite:1.0 alpha:0.30];
        _chevron.contentMode = UIViewContentModeCenter;
        _chevron.userInteractionEnabled = NO;
        _chevron.accessibilityElementsHidden = YES;
        [_content addSubview:_chevron];

        _artistLabel = [self makePreviewLabelWithLines:1];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    // Leave cornerRadius and clipping to UIKit's context-menu platter so open/close corner morphing matches Apple Music.
    self.view.backgroundColor = [UIColor colorWithRed:28.0 / 255.0 green:28.0 / 255.0 blue:30.0 / 255.0 alpha:1.0];
    self.view.opaque = YES;

    _content = [UIView new];
    _content.backgroundColor = UIColor.clearColor;
    _content.opaque = NO;
    _content.userInteractionEnabled = NO;
    [self.view addSubview:_content];

    [self setupArtworkViews];
    [self setupLabelsAndAccessories];
    [self refreshAnimated:NO];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    _content.alpha = 1.0;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!_content || CGSizeEqualToSize(_cardSize, CGSizeZero)) return;
    // Keep _content unscaled and centered if UIKit shrinks self.view.bounds during dismissal instead of clipping from (0,0).
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _content.bounds = CGRectMake(0, 0, _cardSize.width, _cardSize.height);
    _content.center = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    [CATransaction commit];
}

- (void)prepareForDismissal {
    [_content.layer removeAnimationForKey:@"previewFade"];
    _content.alpha = 0.0;
}

- (void)applyExtendedSong:(SGRQueueSong *)song {
    if (!song) return;
    BOOL changed = NO;
    if (song.title.length && !stringsEqualOrBothNil(_titleText, song.title)) { _titleText = song.title; changed = YES; }
    if (song.artist.length && !stringsEqualOrBothNil(_artistText, song.artist)) { _artistText = song.artist; changed = YES; }
    if (song.album.length && !stringsEqualOrBothNil(_albumText, song.album)) { _albumText = song.album; changed = YES; }
    if (song.episodeDescription.length && !stringsEqualOrBothNil(_episodeDescription, song.episodeDescription)) { _episodeDescription = song.episodeDescription; changed = YES; }
    if (song.publishDate && !(_publishDate && [_publishDate isEqualToDate:song.publishDate])) { _publishDate = song.publishDate; changed = YES; }
    if (!_explicitFlag && song.explicitFlag) { _explicitFlag = YES; changed = YES; }
    if (!_coverImage && song.cover && ![song.cover isEqual:_coverURL]) {
        _coverURL = song.cover;
        __weak SGRQueuePreviewViewController *weakSelf = self;
        SGSongCover(song.cover, ^(UIImage *loaded) { if (weakSelf && loaded) weakSelf.coverImage = loaded; });
    }
    if (changed && self.isViewLoaded) [self refreshAnimated:!SGRReduceMotion()];
}

#pragma mark - layout & accessibility

- (void)commitLayoutSize:(CGSize)size animated:(BOOL)animated spoken:(NSArray<NSString *> *)spoken hintKey:(NSString *)hintKey apply:(dispatch_block_t)apply {
    _cardSize = size;
    if (!CGSizeEqualToSize(self.preferredContentSize, size)) self.preferredContentSize = size;

    // Update every subview's frame, text, and visibility atomically with implicit animations disabled so late metadata
    // (such as an episode's date row on first open) never flies in from CGRectZero independently of the card face.
    [UIView performWithoutAnimation:^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self->_content.bounds = CGRectMake(0, 0, size.width, size.height);
        self->_content.center = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
        apply();
        [CATransaction commit];
    }];

    if (animated) {
        CATransition *fade = [CATransition animation];
        fade.type = kCATransitionFade;
        fade.duration = 0.18;
        fade.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
        [_content.layer removeAnimationForKey:@"previewFade"];
        [_content.layer addAnimation:fade forKey:@"previewFade"];
    }

    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = [spoken componentsJoinedByString:@", "];
    self.view.accessibilityHint = SGL(hintKey);
    self.view.accessibilityTraits = UIAccessibilityTraitButton;
}

- (void)refreshAnimated:(BOOL)animated {
    if (_episode) [self refreshEpisodeAnimated:animated];
    else [self refreshSongAnimated:animated];
}

- (void)refreshEpisodeAnimated:(BOOL)animated {
    CGFloat screenW = self.view.window.bounds.size.width ?: UIScreen.mainScreen.bounds.size.width;
    const CGFloat maxCardW = MIN(358.0, screenW - 32.0);
    const CGFloat artSide = 94.0, hPad = 14.5, vPad = 14.5, artGap = 12.0;
    const CGFloat textX = hPad + artSide + artGap;
    UIColor *muted = [UIColor colorWithWhite:1.0 alpha:0.60];
    NSString *title = _titleText.length ? _titleText : SGL(@"Episode");
    BOOL rtl = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;

    NSString *rel = relativeEpisodeDate(_publishDate);
    NSString *desc = _episodeDescription.length ? _episodeDescription : (_artistText.length ? _artistText : (_albumText ?: @""));
    UIFont *metaFont = previewFont(kPreviewFontEpMeta);
    UIFont *titleFont = previewFont(kPreviewFontEpTitle);
    UIFont *descFont = previewFont(kPreviewFontEpDesc);

    NSString *metaText = (rel.length && _explicitFlag) ? [rel stringByAppendingString:@" ·"] : (rel ?: @"");
    CGFloat badgeSide = _explicitFlag ? 8.0 : 0.0, badgeGap = (rel.length && _explicitFlag) ? 4.5 : 0.0;
    CGFloat metaW = previewTextWidth(metaText, metaFont) + badgeGap + badgeSide;
    CGFloat widest = MAX(metaW, MAX(previewTextWidth(title, titleFont), previewTextWidth(desc, descFont)));
    CGFloat cardW = MAX(240.0, MIN(maxCardW, ceil(textX + widest + hPad)));
    CGFloat textW = cardW - hPad - textX;

    CGFloat metaH = (rel.length || _explicitFlag) ? ceil(metaFont.lineHeight) : 0;
    CGFloat titleH = measuredTextHeight(title, titleFont, textW, 2);
    CGFloat descH = measuredTextHeight(desc, descFont, textW, 2);
    CGFloat gapMeta = metaH > 0 ? 2.0 : 0, gapDesc = descH > 0 ? 3.0 : 0;
    CGFloat totalH = metaH + gapMeta + titleH + gapDesc + descH;
    CGFloat cardH = MAX(artSide + vPad * 2.0, totalH + vPad * 2.0);

    NSMutableArray<NSString *> *spoken = [NSMutableArray array];
    if (rel.length) [spoken addObject:rel];
    if (title.length) [spoken addObject:title];
    if (_explicitFlag) [spoken addObject:SGL(@"Explicit")];
    if (desc.length) [spoken addObject:desc];

    [self commitLayoutSize:CGSizeMake(cardW, cardH) animated:animated spoken:spoken hintKey:@"Double tap to view episode" apply:^{
        [self updateArtworkFrame:mirrorRect(CGRectMake(hPad, round((cardH - artSide) * 0.5), artSide, artSide), cardW, rtl)];
        CGFloat y = round((cardH - totalH) * 0.5);
        if (metaH > 0) {
            CGFloat maxMetaW = MAX(0, textW - badgeGap - badgeSide);
            CGFloat shownMetaW = metaText.length ? MIN(maxMetaW, previewTextWidth(metaText, metaFont)) : 0;
            placePreviewLabel(self->_meta, metaText, metaFont, muted, mirrorRect(CGRectMake(textX, y, shownMetaW, metaH), cardW, rtl), !metaText.length);
            self->_explicit.hidden = !self->_explicitFlag;
            if (self->_explicitFlag) {
                CGFloat badgeX = textX + (metaText.length ? shownMetaW + badgeGap : 0);
                CGFloat badgeY = y + round(metaFont.ascender - metaFont.capHeight * 0.5 - badgeSide * 0.5);
                self->_explicit.frame = mirrorRect(CGRectMake(badgeX, badgeY, badgeSide, badgeSide), cardW, rtl);
            }
            y += metaH + gapMeta;
        } else {
            self->_meta.hidden = YES;
            self->_explicit.hidden = YES;
        }
        placePreviewLabel(self->_titleLabel, title, titleFont, UIColor.whiteColor, mirrorRect(CGRectMake(textX, y, textW, titleH), cardW, rtl), NO);
        y += titleH + gapDesc;
        placePreviewLabel(self->_secondary, desc, descFont, muted, mirrorRect(CGRectMake(textX, y, textW, descH), cardW, rtl), descH <= 0);
    }];
}

- (void)refreshSongAnimated:(BOOL)animated {
    CGFloat screenW = self.view.window.bounds.size.width ?: UIScreen.mainScreen.bounds.size.width;
    const CGFloat maxCardW = MIN(343.0, screenW - 32.0);
    const CGFloat artSide = 92.0, hPad = 16.0, vPad = 16.0, artGap = 16.0;
    const CGFloat textX = hPad + artSide + artGap;
    UIColor *muted = [UIColor colorWithWhite:1.0 alpha:0.60];
    NSString *title = _titleText.length ? _titleText : SGL(@"Track");
    BOOL rtl = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;

    UIFont *titleFont = previewFont(kPreviewFontSongTitle);
    UIFont *artistFont = previewFont(kPreviewFontSongArtist);
    UIFont *albumFont = previewFont(kPreviewFontSongAlbum);
    NSString *artist = _artistText ?: @"", *album = _albumText ?: @"";
    CGFloat widest = MAX(previewTextWidth(title, titleFont),
                         MAX(previewTextWidth(artist, artistFont), previewTextWidth(album, albumFont)));
    CGSize chevSize = _chevron.image ? _chevron.image.size : CGSizeMake(8, 14.5);
    CGFloat rightPad = 10.0 + chevSize.width + 13.0;
    CGFloat cardW = MAX(MIN(maxCardW, 340.0), MIN(maxCardW, ceil(textX + widest + rightPad)));
    CGFloat textW = cardW - rightPad - textX;

    CGFloat titleH = measuredTextHeight(title, titleFont, textW, 2);
    CGFloat artistH = artist.length ? ceil(artistFont.lineHeight) : 0;
    CGFloat albumH = measuredTextHeight(album, albumFont, textW, 2);
    CGFloat gap1 = artistH > 0 ? 2.0 : 0;
    CGFloat gap2 = (artistH > 0 && albumH > 0) ? 1.0 : 0;
    CGFloat totalH = titleH + gap1 + artistH + gap2 + albumH;
    CGFloat cardH = MAX(artSide + vPad * 2.0, totalH + vPad * 2.0);

    NSMutableArray<NSString *> *spoken = [NSMutableArray array];
    if (title.length) [spoken addObject:title];
    if (artist.length) [spoken addObject:artist];
    if (album.length) [spoken addObject:album];

    [self commitLayoutSize:CGSizeMake(cardW, cardH) animated:animated spoken:spoken hintKey:@"Double tap to view album" apply:^{
        [self updateArtworkFrame:mirrorRect(CGRectMake(hPad, round((cardH - artSide) * 0.5), artSide, artSide), cardW, rtl)];
        self->_chevron.frame = mirrorRect(CGRectMake(cardW - 13.0 - chevSize.width, round((cardH - chevSize.height) * 0.5), chevSize.width, chevSize.height), cardW, rtl);
        CGFloat y = round((cardH - totalH) * 0.5);
        placePreviewLabel(self->_titleLabel, title, titleFont, UIColor.whiteColor, mirrorRect(CGRectMake(textX, y, textW, titleH), cardW, rtl), NO);
        placePreviewLabel(self->_artistLabel, artist, artistFont, muted, mirrorRect(CGRectMake(textX, y + titleH + gap1, textW, artistH), cardW, rtl), artistH <= 0);
        placePreviewLabel(self->_secondary, album, albumFont, muted, mirrorRect(CGRectMake(textX, y + titleH + gap1 + artistH + gap2, textW, albumH), cardW, rtl), albumH <= 0);
    }];
}

@end

static const CGFloat kHeaderTop = 10.0;       // keeps the first heading comfortably clear of the fade edge
static const CGFloat kHeaderBottomTitle = 10.0;
static const CGFloat kHeaderBottomSub = 8.0;
static const CGFloat kHeaderSubGap = 1.0;
static const CGFloat kHeaderIconGap = 5.0;
static const CGFloat kHeaderSwitchHeight = 38.0;

static UIFont *headerTitleFont(void) {
    return SGRFont(UIFontTextStyleBody, UIFontWeightSemibold, UIContentSizeCategoryAccessibilityLarge);
}

// Matches Apple Music's 13.5pt subtitle while preserving SGRFont's app font, Bold Text, and Dynamic Type scaling.
static UIFont *headerSubtitleFont(void) {
    UIFont *base = SGRFont(UIFontTextStyleSubheadline, UIFontWeightRegular, UIContentSizeCategoryAccessibilityLarge);
    CGFloat scaled = round((base.pointSize * (13.5 / 15.0)) * 2.0) / 2.0;
    return [base fontWithSize:scaled];
}

static UIColor *headerSubtitleColor(void) {
    return [UIColor colorWithWhite:1.0 alpha:SGRIncreaseContrast() ? 0.80 : 0.55];
}

static UIColor *headerActionColor(BOOL highlighted) {
    if (highlighted) return [UIColor colorWithWhite:1.0 alpha:0.35];
    return [UIColor colorWithWhite:1.0 alpha:SGRIncreaseContrast() ? 0.80 : 0.65];
}

static UIImage *headerAutoplayIcon(void) {
    CGFloat pt = round(headerTitleFont().pointSize * (15.5 / 17.0) * 2.0) / 2.0;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightSemibold];
    return [UIImage systemImageNamed:@"infinity" withConfiguration:cfg];
}

// "Clear" in Core/Languages means the transparent glass style, so disambiguate the queue action key.
static NSString *headerClearTitle(void) {
    NSString *title = SGL(@"Clear (queue)");
    return [title isEqualToString:@"Clear (queue)"] ? @"Clear" : title;
}

@interface SGRQueuePassThroughView : UIView
@end
@implementation SGRQueuePassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

static void configureEditPillBackdrop(UIButton *btn) {
    UIView *oldBackdrop = [btn viewWithTag:8890];
    CGRect frame = oldBackdrop ? oldBackdrop.frame : CGRectZero;
    [oldBackdrop removeFromSuperview];
    UIView *backdrop = nil;
    if (SGRReduceTransparency()) {
        backdrop = [[UIView alloc] initWithFrame:frame];
        backdrop.backgroundColor = [UIColor colorWithRed:36.0 / 255.0 green:36.0 / 255.0 blue:38.0 / 255.0 alpha:1];
    } else {
        UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
        blur.frame = frame;
        UIView *lift = [[UIView alloc] initWithFrame:blur.bounds];
        lift.tag = 8892;
        lift.backgroundColor = [UIColor colorWithWhite:1 alpha:0.055];
        lift.layer.compositingFilter = @"plusL";
        lift.layer.cornerRadius = 22;
        lift.layer.cornerCurve = kCACornerCurveContinuous;
        lift.clipsToBounds = YES;
        lift.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lift.userInteractionEnabled = NO;
        [blur.contentView addSubview:lift];
        backdrop = blur;
    }
    backdrop.tag = 8890;
    backdrop.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    backdrop.layer.cornerRadius = 22;
    backdrop.layer.cornerCurve = kCACornerCurveContinuous;
    backdrop.layer.borderWidth = 0.5;
    backdrop.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
    backdrop.clipsToBounds = YES;
    backdrop.userInteractionEnabled = NO;
    backdrop.accessibilityElementsHidden = YES;
    [btn insertSubview:backdrop atIndex:0];
}

// Section header styled after Apple Music's queue headings: 17pt semibold title, 13.5pt secondary subtitle,
// leading infinity glyph for Autoplay, and Edit / Clear / Done actions on the title line.
@interface SGRQueueHeaderCell : UICollectionViewListCell
@property (nonatomic, readonly) SGRQueueSwitch *autoplaySwitchWrap;
@property (nonatomic, copy) dispatch_block_t onEdit;
@property (nonatomic, copy) dispatch_block_t onClear;
@property (nonatomic, copy) dispatch_block_t onDone;
@property (nonatomic, copy) void (^onAutoplay)(BOOL on);
- (void)configureTitle:(NSString *)title
              subtitle:(NSString *)subtitle
                  icon:(UIImage *)icon
             showClear:(BOOL)showClear
          showAutoplay:(BOOL)showAutoplay
            autoplayOn:(BOOL)autoplayOn
            leadMargin:(CGFloat)leadMargin
           trailMargin:(CGFloat)trailMargin
                 large:(BOOL)large;
- (void)setTitleAttributed:(NSAttributedString *)attributed;
- (void)setEditActionsShowEdit:(BOOL)showEdit showClear:(BOOL)showClear showDone:(BOOL)showDone;
- (void)setActionTitle:(NSString *)title accessibilityLabel:(NSString *)label enabled:(BOOL)enabled;
- (void)setNextSetVisible:(BOOL)visible title:(NSString *)title requestMode:(BOOL)requestMode enabled:(BOOL)enabled;
@end

@implementation SGRQueueHeaderCell {
    UILabel *_titleLabel;
    UILabel *_subtitleLabel;
    UIImageView *_iconView;
    UIButton *_editButton;
    UIButton *_clearButton;
    UIButton *_doneButton;
    UIButton *_nextSetButton;
    CGFloat _leadMargin, _trailMargin;
    BOOL _showIcon, _showSubtitle, _showEdit, _showClear, _showDone, _showNextSet, _showAutoplay;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundConfiguration = UIBackgroundConfiguration.clearConfiguration;
    self.contentConfiguration = nil;
    self.isAccessibilityElement = NO;

    _iconView = [UIImageView new];
    _iconView.contentMode = UIViewContentModeScaleAspectFit;
    _iconView.tintColor = SGRPrimary();
    _iconView.hidden = YES;
    _iconView.accessibilityElementsHidden = YES;
    [self.contentView addSubview:_iconView];

    _titleLabel = [UILabel new];
    _titleLabel.textColor = SGRPrimary();
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.accessibilityTraits = UIAccessibilityTraitHeader;
    [self.contentView addSubview:_titleLabel];

    _subtitleLabel = [UILabel new];
    _subtitleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _subtitleLabel.hidden = YES;
    [self.contentView addSubview:_subtitleLabel];

    _editButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_editButton setTitle:SGL(@"Edit") forState:UIControlStateNormal];
    _editButton.accessibilityLabel = SGL(@"Edit Queue");
    _editButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    _editButton.hidden = YES;
    [_editButton addTarget:self action:@selector(handleEdit) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:_editButton];

    _clearButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_clearButton setTitle:headerClearTitle() forState:UIControlStateNormal];
    _clearButton.accessibilityLabel = SGL(@"Clear queue");
    _clearButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    _clearButton.hidden = YES;
    [_clearButton addTarget:self action:@selector(handleClear) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:_clearButton];

    _doneButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [_doneButton setTitle:SGL(@"Done") forState:UIControlStateNormal];
    _doneButton.accessibilityLabel = SGL(@"Done");
    _doneButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
    _doneButton.hidden = YES;
    [_doneButton addTarget:self action:@selector(handleDone) forControlEvents:UIControlEventTouchUpInside];
    [self.contentView addSubview:_doneButton];

    _nextSetButton = SGRDJQueueMakeNextSetButton();
    _nextSetButton.hidden = YES;
    [self.contentView addSubview:_nextSetButton];

    _autoplaySwitchWrap = [SGRQueueSwitch new];
    _autoplaySwitchWrap.hidden = YES;
    [_autoplaySwitchWrap.control addTarget:self action:@selector(handleAutoplay:) forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:_autoplaySwitchWrap];
    return self;
}

- (void)handleEdit {
    if (_onEdit) _onEdit();
}

- (void)handleClear {
    if (_onClear) _onClear();
}

- (void)handleDone {
    if (_onDone) _onDone();
}

- (void)handleAutoplay:(UISwitch *)sender {
    if (_onAutoplay) _onAutoplay(sender.on);
}

- (void)configureTitle:(NSString *)title
              subtitle:(NSString *)subtitle
                  icon:(UIImage *)icon
             showClear:(BOOL)showClear
          showAutoplay:(BOOL)showAutoplay
            autoplayOn:(BOOL)autoplayOn
            leadMargin:(CGFloat)leadMargin
           trailMargin:(CGFloat)trailMargin
                 large:(BOOL)large {
    _leadMargin = leadMargin;
    _trailMargin = trailMargin;
    _showIcon = icon != nil;
    _showSubtitle = subtitle.length > 0;
    _showEdit = NO;
    _showClear = showClear;
    _showDone = NO;
    _showAutoplay = showAutoplay;

    _iconView.image = icon;
    _iconView.hidden = !_showIcon;

    _titleLabel.font = headerTitleFont();
    _titleLabel.textColor = SGRPrimary();
    _titleLabel.attributedText = nil;
    _titleLabel.text = title;
    _titleLabel.numberOfLines = large ? 2 : 1;

    _subtitleLabel.font = headerSubtitleFont();
    _subtitleLabel.textColor = headerSubtitleColor();
    _subtitleLabel.text = _showSubtitle ? subtitle : nil;
    _subtitleLabel.numberOfLines = large ? 2 : 1;
    _subtitleLabel.hidden = !_showSubtitle;

    UIFont *actionFont = SGRFont(UIFontTextStyleBody, UIFontWeightRegular, UIContentSizeCategoryAccessibilityLarge);
    UIFont *doneFont = SGRFont(UIFontTextStyleBody, UIFontWeightSemibold, UIContentSizeCategoryAccessibilityLarge);
    _editButton.titleLabel.font = actionFont;
    [_editButton setTitleColor:headerActionColor(NO) forState:UIControlStateNormal];
    [_editButton setTitleColor:headerActionColor(YES) forState:UIControlStateHighlighted];
    _editButton.hidden = YES;

    _clearButton.titleLabel.font = actionFont;
    [_clearButton setTitleColor:headerActionColor(NO) forState:UIControlStateNormal];
    [_clearButton setTitleColor:headerActionColor(YES) forState:UIControlStateHighlighted];
    _clearButton.hidden = !_showClear;

    _doneButton.titleLabel.font = doneFont;
    [_doneButton setTitleColor:SGRPrimary() forState:UIControlStateNormal];
    [_doneButton setTitleColor:[SGRPrimary() colorWithAlphaComponent:0.5] forState:UIControlStateHighlighted];
    _doneButton.hidden = YES;

    _autoplaySwitchWrap.hidden = !_showAutoplay;
    if (_showAutoplay) _autoplaySwitchWrap.control.on = autoplayOn;

    [self setNeedsLayout];
}

- (void)setTitleAttributed:(NSAttributedString *)attributed {
    _titleLabel.attributedText = attributed;
    [self setNeedsLayout];
}

- (void)setEditActionsShowEdit:(BOOL)showEdit showClear:(BOOL)showClear showDone:(BOOL)showDone {
    _showEdit = showEdit;
    _showClear = showClear;
    _showDone = showDone;
    _editButton.hidden = !showEdit;
    _clearButton.hidden = !showClear;
    _doneButton.hidden = !showDone;
    [self setNeedsLayout];
}

- (void)setActionTitle:(NSString *)title accessibilityLabel:(NSString *)label enabled:(BOOL)enabled {
    [_clearButton setTitle:title forState:UIControlStateNormal];
    _clearButton.accessibilityLabel = label;
    _clearButton.enabled = enabled;
    [_clearButton setTitleColor:headerActionColor(NO) forState:UIControlStateNormal];
    [_clearButton setTitleColor:headerActionColor(YES) forState:UIControlStateHighlighted];
    [_clearButton setTitleColor:SGRTertiary() forState:UIControlStateDisabled];
    [self setNeedsLayout];
}

- (void)setNextSetVisible:(BOOL)visible title:(NSString *)title requestMode:(BOOL)requestMode enabled:(BOOL)enabled {
    _showNextSet = visible;
    _nextSetButton.hidden = !visible;
    _nextSetButton.userInteractionEnabled = visible;
    if (visible) {
        CGFloat fontSize = SGRFont(UIFontTextStyleFootnote, UIFontWeightBold, UIContentSizeCategoryAccessibilityLarge).pointSize;
        SGRDJQueueUpdateNextSetButton(_nextSetButton, enabled, requestMode, title ?: SGL(@"Next DJ Set"), fontSize);
    }
    [self setNeedsLayout];
}

typedef struct {
    CGFloat contentW, trailW, nextSetW, editW, clearW, doneW, iconW, iconH, titleW, titleH, subW, subH, groupH;
} SGRHeaderMetrics;

static const CGFloat kHeaderTrailGap = 12.0;
static const CGFloat kHeaderActionGap = 10.0;

- (SGRHeaderMetrics)measureForWidth:(CGFloat)width {
    SGRHeaderMetrics m = {0};
    m.contentW = MAX(40.0, width - _leadMargin - _trailMargin);
    if (_showDone) {
        CGSize ds = [_doneButton sizeThatFits:CGSizeMake(m.contentW, 44.0)];
        m.doneW = MAX(40.0, ceil(ds.width));
        CGFloat groupW = m.doneW;
        if (_showClear) {
            CGSize cs = [_clearButton sizeThatFits:CGSizeMake(m.contentW, 44.0)];
            m.clearW = MAX(40.0, ceil(cs.width));
            groupW += kHeaderActionGap + m.clearW;
        }
        m.trailW = groupW + kHeaderTrailGap;
    } else if (_showNextSet) {
        CGSize ns = [_nextSetButton sizeThatFits:CGSizeMake(200.0, 44.0)];
        CGFloat extra = 0.0;
        if (_showEdit) {
            CGSize es = [_editButton sizeThatFits:CGSizeMake(m.contentW, 44.0)];
            m.editW = MAX(44.0, ceil(es.width));
            extra = kHeaderActionGap + m.editW;
        }
        CGFloat maxNextW = MAX(72.0, m.contentW - 108.0 - extra);
        m.nextSetW = MIN(ceil(ns.width), maxNextW);
        m.trailW = m.nextSetW + extra + kHeaderTrailGap;
    } else if (_showEdit) {
        CGSize es = [_editButton sizeThatFits:CGSizeMake(m.contentW, 44.0)];
        m.editW = MAX(44.0, ceil(es.width));
        m.trailW = m.editW + kHeaderTrailGap;
    } else if (_showClear) {
        CGSize cs = [_clearButton sizeThatFits:CGSizeMake(m.contentW, 44.0)];
        m.clearW = MAX(44.0, ceil(cs.width));
        m.trailW = m.clearW + kHeaderTrailGap;
    } else if (_showAutoplay) {
        CGSize ss = [_autoplaySwitchWrap sizeThatFits:CGSizeMake(m.contentW, 44.0)];
        m.trailW = ceil(ss.width) + kHeaderTrailGap;
    }
    if (_showIcon && _iconView.image) {
        m.iconW = ceil(_iconView.image.size.width);
        m.iconH = ceil(_iconView.image.size.height);
    }
    m.titleW = MAX(40.0, m.contentW - m.trailW - (_showIcon ? (m.iconW + kHeaderIconGap) : 0.0));
    m.titleH = ceil([_titleLabel sizeThatFits:CGSizeMake(m.titleW, CGFLOAT_MAX)].height);
    if (m.titleH < 1.0) m.titleH = ceil(_titleLabel.font.lineHeight);
    if (_showSubtitle) {
        m.subW = _showAutoplay ? MAX(40.0, m.contentW - m.trailW) : m.contentW;
        m.subH = ceil([_subtitleLabel sizeThatFits:CGSizeMake(m.subW, CGFLOAT_MAX)].height);
    }
    m.groupH = m.titleH + (_showSubtitle ? (kHeaderSubGap + m.subH) : 0.0);
    return m;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    if (w < 1.0) return;
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    SGRHeaderMetrics m = [self measureForWidth:w];

    CGFloat titleLineMidY = kHeaderTop + ceil(_titleLabel.font.lineHeight) * 0.5;
    CGFloat titleX = _leadMargin;
    if (_showIcon) {
        _iconView.frame = mirrorRect(CGRectMake(_leadMargin, titleLineMidY - m.iconH * 0.5, m.iconW, m.iconH), w, rtl);
        titleX += m.iconW + kHeaderIconGap;
    }
    _titleLabel.frame = mirrorRect(CGRectMake(titleX, kHeaderTop, m.titleW, m.titleH), w, rtl);

    if (_showSubtitle) {
        CGFloat subY = kHeaderTop + m.titleH + kHeaderSubGap;
        _subtitleLabel.frame = mirrorRect(CGRectMake(_leadMargin, subY, m.subW, m.subH), w, rtl);
    }

    UIControlContentHorizontalAlignment trailAlign = rtl ? UIControlContentHorizontalAlignmentLeft : UIControlContentHorizontalAlignmentRight;
    CGFloat rightEdge = w - _trailMargin;
    if (_showDone) {
        CGFloat btnH = 38.0;
        CGFloat doneX = rightEdge - m.doneW;
        _doneButton.contentHorizontalAlignment = trailAlign;
        _doneButton.frame = mirrorRect(CGRectMake(doneX, titleLineMidY - btnH * 0.5, m.doneW, btnH), w, rtl);
        if (_showClear) {
            _clearButton.contentHorizontalAlignment = trailAlign;
            _clearButton.frame = mirrorRect(CGRectMake(doneX - kHeaderActionGap - m.clearW, titleLineMidY - btnH * 0.5, m.clearW, btnH), w, rtl);
        }
    } else if (_showNextSet) {
        CGFloat nextRight = rightEdge;
        if (_showEdit) {
            CGFloat editH = 38.0;
            _editButton.contentHorizontalAlignment = trailAlign;
            _editButton.frame = mirrorRect(CGRectMake(rightEdge - m.editW, titleLineMidY - editH * 0.5, m.editW, editH), w, rtl);
            nextRight -= (m.editW + kHeaderActionGap);
        }
        CGFloat btnH = 44.0;
        _nextSetButton.frame = mirrorRect(CGRectMake(nextRight - m.nextSetW, titleLineMidY - btnH * 0.5, m.nextSetW, btnH), w, rtl);
    } else if (_showEdit) {
        CGFloat btnH = 38.0;
        _editButton.contentHorizontalAlignment = trailAlign;
        _editButton.frame = mirrorRect(CGRectMake(rightEdge - m.editW, titleLineMidY - btnH * 0.5, m.editW, btnH), w, rtl);
    } else if (_showClear) {
        CGFloat btnH = 38.0;
        _clearButton.contentHorizontalAlignment = trailAlign;
        _clearButton.frame = mirrorRect(CGRectMake(rightEdge - m.clearW, titleLineMidY - btnH * 0.5, m.clearW, btnH), w, rtl);
    } else if (_showAutoplay) {
        CGFloat swW = m.trailW - kHeaderTrailGap;
        CGFloat groupMidY = kHeaderTop + MAX(m.groupH, kHeaderSwitchHeight) * 0.5;
        _autoplaySwitchWrap.frame = mirrorRect(CGRectMake(rightEdge - swW, groupMidY - kHeaderSwitchHeight * 0.5, swW, kHeaderSwitchHeight), w, rtl);
    }
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (hit) return hit;
    if (_showNextSet && !_nextSetButton.hidden && _nextSetButton.enabled && !self.hidden && self.alpha > 0.01 && self.userInteractionEnabled) {
        CGPoint inButton = [_nextSetButton convertPoint:point fromView:self];
        if ([_nextSetButton pointInside:inButton withEvent:event]) return _nextSetButton;
    }
    return nil;
}

- (CGSize)sizeThatFits:(CGSize)size {
    CGFloat w = size.width > 1.0 ? size.width : 320.0;
    SGRHeaderMetrics m = [self measureForWidth:w];
    CGFloat contentH = _showAutoplay ? MAX(m.groupH, kHeaderSwitchHeight) : (_showNextSet ? MAX(m.groupH, 32.0) : m.groupH);
    CGFloat h = kHeaderTop + contentH + (_showSubtitle ? kHeaderBottomSub : kHeaderBottomTitle);
    return CGSizeMake(w, ceil(h));
}

- (CGSize)systemLayoutSizeFittingSize:(CGSize)targetSize
        withHorizontalFittingPriority:(UILayoutPriority)horizontalFittingPriority
              verticalFittingPriority:(UILayoutPriority)verticalFittingPriority {
    return [self sizeThatFits:targetSize];
}

- (void)prepareForReuse {
    [super prepareForReuse];
    clearEdgeFeatherMaskOnView(self);
    _titleLabel.attributedText = nil;
    _onEdit = nil;
    _onClear = nil;
    _onDone = nil;
    _onAutoplay = nil;
}

@end

@interface SGRQueueView () <SGQueueEditPlayer, SGPlayerStateObserver, SGAutoplayObserver, UICollectionViewDelegate>
@end

@implementation SGRQueueView {
    UIView *_listWrap;
    SGRQueueList *_list;
    CALayer *_fade;
    UILabel *_empty;
    UIView *_editToolbar;
    UIButton *_editMoveUpButton;
    UIButton *_editRemoveButton;
    UIView *_editMoveUpContent;
    UIView *_editRemoveContent;
    BOOL _editMode;
    NSMutableSet<NSString *> *_selectedKeys;
    UICollectionViewDiffableDataSource<NSNumber *, NSString *> *_source;
    SGQueueEditor *_editor;
    NSArray<SPTPlayerTrack *> *_played;                       // the last one last
    NSDictionary<NSString *, SPTPlayerTrack *> *_tracks;      // by the list's identifier: the editor's key, or "<" and a place
    NSMutableDictionary<NSString *, SGRQueueSong *> *_songs;  // by address, those Spotify's queue left out
    NSMutableSet<NSString *> *_asked;
    NSMutableSet<NSString *> *_extendedAsked;
    __weak SGRQueuePreviewViewController *_previewCard;
    NSString *_previewAddress;
    __weak id<SGRQueuePlayer> _observed;
    SGRQueueView *_held;                                      // itself, off screen, until the edits on their way are written
    BOOL _asking, _scrolled;
    BOOL _placing;                                            // the list moves by this view's hand
    BOOL _needsShowAfterDrag;                                 // defers snapshot updates until interactive movement ends
    BOOL _needsSettleAfterDrag;                               // defers inset/offset settle until interactive movement ends
    BOOL _dragHidMask;                                        // dropped _listWrap mask while dragBlur lifted a row
    BOOL _needsLayoutAfterDrag;                               // invalidates compositional layout once drag return settles
    NSHashTable<UIView *> *_maskedEdgeViews;                  // non-dragged rows/headers feathered while _listWrap.layer.mask is nil
    SGAutoplay _autoplay;                                     // Spotify's setting as it is shown, unavailable for an episode
    BOOL _autoplayWasOff;                                     // since the list opened: its heading stays under the finger
    __weak UISwitch *_switch;
    CGFloat _height;                                          // of all rows, as it was measured last
    CGFloat _next;                                            // where what comes begins, down the list
    BOOL _hasPendingBottomFadeSpring;
    CGFloat _pendingBottomFadeMass;
    CGFloat _pendingBottomFadeStiffness;
    CGFloat _pendingBottomFadeDamping;
    CGFloat _lastFadeHeight;
    CGFloat _leadInset, _trailInset;                          // extra horizontal width absorbed when expanding to the window edge
    BOOL _djMode;                                             // Spotify's AI DJ is managed through DJQueue.h
    NSArray<SPTPlayerTrack *> *_djUpcoming;                   // exact snapshot of SGDJQueueUpcomingTracks() for index lookups
    id _djObserver;
    SGRQueueHeaderCell *_historyHeader;
    CGPoint _initialDraggingOffset;
    BOOL _shouldPlayHapticFeedback;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _songs = [NSMutableDictionary dictionary];
    _asked = [NSMutableSet set];
    _extendedAsked = [NSMutableSet set];
    _selectedKeys = [NSMutableSet set];
    _played = @[];
    __weak SGRQueueView *weakSelf = self;
    _editor = [[SGQueueEditor alloc] initWithPlayer:self changed:^{ [weakSelf changed]; }];
    self.clipsToBounds = NO;
    self.layer.allowsGroupBlending = NO;
    self.layer.allowsGroupOpacity = NO;

    _listWrap = [[UIView alloc] initWithFrame:self.bounds];
    _listWrap.clipsToBounds = YES;
    _listWrap.layer.allowsGroupBlending = NO;
    _listWrap.layer.allowsGroupOpacity = NO;
    [self addSubview:_listWrap];

    UICollectionViewCompositionalLayout *layout = [[UICollectionViewCompositionalLayout alloc]
        initWithSectionProvider:^(NSInteger index, id<NSCollectionLayoutEnvironment> environment) { return [weakSelf section:index in:environment]; }];
    _list = [[SGRQueueList alloc] initWithFrame:_listWrap.bounds collectionViewLayout:layout];
    _list.backgroundColor = UIColor.clearColor;
    _list.showsVerticalScrollIndicator = NO;
    _list.alwaysBounceVertical = YES;
    _list.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _list.prefetchingEnabled = NO;   // a row made ahead is not among the visible ones that a late cover or name is put in
    _list.delegate = self;
    _list.layer.allowsGroupBlending = NO;
    _list.layer.allowsGroupOpacity = NO;
    _list.interactiveMovementDidBegin = ^{
        SGRQueueView *view = weakSelf;
        if (!view) return;
        [view closeSwipesExcept:nil];
        if (view.window && SGEnabled(SGRKeyPlayerQueueDragHideControls)) SGRPlayerSetQueueControlsHidden(YES, YES);
    };
    _list.dragBackdropDidBegin = ^{
        SGRQueueView *view = weakSelf;
        if (!view) return;
        SGPlayFeedback(SGFeedbackGrab);
        // Drop _listWrap's offscreen mask so CABackdropLayer inside the lifted row can sample behind the queue,
        // and apply the same top/bottom feather gradient directly to the non-dragged rows/headers at the edges.
        view->_dragHidMask = YES;
        view->_listWrap.layer.mask = nil;
        [view updateEdgeFeatherMasks];
    };
    _list.dragBackdropDidUpdate = ^{
        SGRQueueView *view = weakSelf;
        if (view && view->_dragHidMask) [view updateEdgeFeatherMasks];
    };
    _list.dragBackdropDidEnd = ^{
        SGRQueueView *view = weakSelf;
        if (!view || view->_list.hasInteractiveMovement) return;
        [view restoreListMask];
    };
    _list.interactiveMovementDidEnd = ^{
        SGRQueueView *view = weakSelf;
        if (!view || view->_list.hasInteractiveMovement) return;
        view->_needsLayoutAfterDrag = YES;
        if (view.window) {
            // Clear any reordering placeholder spacing synchronously before starting the return spring.
            [UIView performWithoutAnimation:^{
                [view->_list.collectionViewLayout invalidateLayout];
                [view->_list layoutIfNeeded];
            }];
            SGRPlayerSetQueueControlsHidden(NO, YES);
        }
        BOOL needsLayout = !SGRPlayerQueueControlsHidden();
        if (view->_needsShowAfterDrag) {
            view->_needsShowAfterDrag = NO;
            if (view.window) [view show];
        }
        if (view->_needsSettleAfterDrag) {
            view->_needsSettleAfterDrag = NO;
            needsLayout = YES;
        }
        if (needsLayout) [view setNeedsLayout];
    };
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;   // its menu's too, on a phone in light mode
    SGRHideTopEdge(_list);
    [_list addGestureRecognizer:[SGRQueueHold new]];
    [_listWrap addSubview:_list];
    _historyHeader = [SGRQueueHeaderCell new];
    _historyHeader.hidden = YES;
    _historyHeader.accessibilityElementsHidden = YES;
    _historyHeader.layer.zPosition = 20;
    [_list addSubview:_historyHeader];
    // Songs go out of sight under the title and over the progress bar without a line. On the list wrapper, not on the list, whose
    // layer moves as it scrolls.
    _fade = makeEdgeFeatherMaskLayer();
    _listWrap.layer.mask = _fade;

    _empty = [UILabel new];
    _empty.text = SGL(@"Nothing plays after this");
    _empty.textColor = SGRSecondary();
    _empty.textAlignment = NSTextAlignmentCenter;
    _empty.numberOfLines = 0;
    _empty.hidden = YES;
    [self addSubview:_empty];
    [self configurePlayedHeader:_historyHeader];
    [self buildEditToolbar];
    [self makeSource];
    return self;
}

- (UIButton *)makeEditPillWithTitle:(NSString *)title symbol:(NSString *)symbol tint:(UIColor *)tint action:(SEL)action content:(UIView * __strong *)outContent {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.backgroundColor = UIColor.clearColor;
    btn.clipsToBounds = NO;
    btn.accessibilityLabel = title;
    btn.layer.shadowColor = UIColor.blackColor.CGColor;
    btn.layer.shadowOpacity = 0.28;
    btn.layer.shadowRadius = 14;
    btn.layer.shadowOffset = CGSizeMake(0, 5);
    configureEditPillBackdrop(btn);

    UIView *hl = [[UIView alloc] initWithFrame:CGRectZero];
    hl.tag = 8891;
    hl.backgroundColor = UIColor.clearColor;
    hl.layer.compositingFilter = @"plusL";
    hl.layer.cornerRadius = 22;
    hl.layer.cornerCurve = kCACornerCurveContinuous;
    hl.clipsToBounds = YES;
    hl.userInteractionEnabled = NO;
    hl.accessibilityElementsHidden = YES;
    [btn addSubview:hl];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = [[UIImage systemImageNamed:symbol withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.tintColor = tint;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.userInteractionEnabled = NO;
    [iconView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UILabel *label = [UILabel new];
    label.font = SGRFont(UIFontTextStyleSubheadline, UIFontWeightSemibold, UIContentSizeCategoryLarge);
    label.textColor = tint;
    label.text = title;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.userInteractionEnabled = NO;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[iconView, label]];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 6;
    stack.userInteractionEnabled = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.tintAdjustmentMode = UIViewTintAdjustmentModeNormal;
    [btn addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:btn.widthAnchor constant:-20],
    ]];
    if (outContent) *outContent = stack;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [btn addTarget:self action:@selector(editPillDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [btn addTarget:self action:@selector(editPillUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    return btn;
}

- (void)buildEditToolbar {
    _editToolbar = [[SGRQueuePassThroughView alloc] initWithFrame:CGRectZero];
    _editToolbar.backgroundColor = UIColor.clearColor;
    _editToolbar.clipsToBounds = NO;
    _editToolbar.alpha = 0;
    _editToolbar.hidden = YES;
    [self addSubview:_editToolbar];

    UIView *moveContent = nil;
    _editMoveUpButton = [self makeEditPillWithTitle:SGL(@"Move up") symbol:@"arrow.up" tint:UIColor.whiteColor
                                             action:@selector(editMoveUp) content:&moveContent];
    _editMoveUpContent = moveContent;
    [_editToolbar addSubview:_editMoveUpButton];

    UIView *removeContent = nil;
    UIColor *danger = [UIColor colorWithRed:1 green:115.0 / 255.0 blue:120.0 / 255.0 alpha:1];
    _editRemoveButton = [self makeEditPillWithTitle:SGL(@"Remove") symbol:@"trash" tint:danger
                                             action:@selector(editRemove) content:&removeContent];
    _editRemoveContent = removeContent;
    [_editToolbar addSubview:_editRemoveButton];
}

- (void)editPillDown:(UIButton *)sender {
    UIView *hl = [sender viewWithTag:8891];
    [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        sender.transform = CGAffineTransformMakeScale(0.96, 0.96);
        if (hl) hl.backgroundColor = [UIColor colorWithWhite:1 alpha:0.08];
    } completion:nil];
}

- (void)editPillUp:(UIButton *)sender {
    UIView *hl = [sender viewWithTag:8891];
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.72 initialSpringVelocity:0.3
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        sender.transform = CGAffineTransformIdentity;
        if (hl) hl.backgroundColor = UIColor.clearColor;
    } completion:nil];
}

- (void)makeSource {
    __weak SGRQueueView *weakSelf = self;
    UICollectionViewCellRegistration *rows = [UICollectionViewCellRegistration registrationWithCellClass:SGRQueueCell.class
        configurationHandler:^(SGRQueueCell *cell, NSIndexPath *path, NSString *identifier) { [weakSelf fill:cell with:identifier]; }];
    UICollectionViewSupplementaryRegistration *headers = [UICollectionViewSupplementaryRegistration
        registrationWithSupplementaryClass:SGRQueueHeaderCell.class elementKind:UICollectionElementKindSectionHeader
        configurationHandler:^(SGRQueueHeaderCell *header, NSString *kind, NSIndexPath *path) { [weakSelf fillHeader:header at:path.section]; }];
    _source = [[UICollectionViewDiffableDataSource alloc] initWithCollectionView:_list cellProvider:^(UICollectionView *list, NSIndexPath *path, id identifier) {
        return [list dequeueConfiguredReusableCellWithRegistration:rows forIndexPath:path item:identifier];
    }];
    _source.supplementaryViewProvider = ^(UICollectionView *list, NSString *kind, NSIndexPath *path) {
        return [list dequeueConfiguredReusableSupplementaryViewWithRegistration:headers forIndexPath:path];
    };
    _source.reorderingHandlers.canReorderItemHandler = ^BOOL(NSString *identifier) {
        SGRQueueView *view = weakSelf;
        if (!view || view->_editMode || [identifier hasPrefix:@"<"]) return NO;
        if (view->_djMode) {
            SPTPlayerTrack *track = view->_tracks[identifier];
            if (!track || SGDJQueueIsCardRow(track)) return NO;
            NSInteger pairEnd = SGDJQueueTopPairEndIndex();
            NSInteger idx = [view djIndexOfTrack:track];
            if (pairEnd >= 0 && idx != NSNotFound && idx <= pairEnd) return NO;
        }
        return YES;
    };
    _source.reorderingHandlers.didReorderHandler = ^(NSDiffableDataSourceTransaction *transaction) { [weakSelf dropped:transaction]; };
}

- (NSInteger)partAt:(NSInteger)section {
    return [_source sectionIdentifierForIndex:section].integerValue;
}

- (NSCollectionLayoutSection *)section:(NSInteger)index in:(id<NSCollectionLayoutEnvironment>)environment {
    UICollectionLayoutListConfiguration *list = [[UICollectionLayoutListConfiguration alloc] initWithAppearance:UICollectionLayoutListAppearancePlain];
    list.backgroundColor = UIColor.clearColor;
    list.showsSeparators = NO;
    list.headerMode = UICollectionLayoutListHeaderModeSupplementary;
    list.headerTopPadding = 0;
    if ([self partAt:index] != kPlayed) {
        __weak SGRQueueView *weakSelf = self;
        list.trailingSwipeActionsConfigurationProvider = ^UISwipeActionsConfiguration *(NSIndexPath *path) { return [weakSelf swipeAt:path]; };
    }
    NSCollectionLayoutSection *section = [NSCollectionLayoutSection sectionWithListConfiguration:list layoutEnvironment:environment];
    // They have no ground of their own, so rows would show through one that stayed.
    for (NSCollectionLayoutBoundarySupplementaryItem *header in section.boundarySupplementaryItems) header.pinToVisibleBounds = NO;
    section.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 18, 0);
    return section;
}

#pragma mark rows

- (CGFloat)leadMargin { return _margin + _leadInset; }
- (CGFloat)trailMargin { return _margin + _trailInset; }

- (void)applyContainerMarginsToCell:(UICollectionViewListCell *)cell lead:(CGFloat *)outLead trail:(CGFloat *)outTrail {
    CGFloat lead = [self leadMargin];
    CGFloat trail = [self trailMargin];
    // Match Music.app: apply container margins directly to the cell so the reorder accessory aligns under header controls.
    cell.insetsLayoutMarginsFromSafeArea = NO;
    cell.preservesSuperviewLayoutMargins = NO;
    cell.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(0, lead, 0, trail);
    if (outLead) *outLead = lead;
    if (outTrail) *outTrail = trail;
}
- (NSURL *)coverOf:(SPTPlayerTrack *)track {
    return SGTrackPicture(track.metadata, YES) ?: _songs[SGURIString(track.URI) ?: @""].cover;
}

- (void)fill:(SGRQueueCell *)cell with:(NSString *)identifier {
    cell.identifier = identifier;
    SPTPlayerTrack *track = _tracks[identifier];
    SGRQueueSong *song = _songs[SGURIString(track.URI) ?: @""];
    NSString *by = track.artistName.length ? track.artistName : isEpisode(SGURIString(track.URI)) ? track.metadata[@"album_title"] : nil;
    BOOL played = [identifier hasPrefix:@"<"];
    BOOL large = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.text = track.trackTitle.length ? track.trackTitle : song.title ?: @" ";   // a row keeps its height until the name is there
    content.secondaryText = by.length ? by : song.artist ?: @" ";
    content.textProperties.font = SGRFont(UIFontTextStyleBody, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    content.textProperties.color = played ? SGRSecondary() : SGRPrimary();
    content.textProperties.numberOfLines = large ? 3 : 1;
    content.secondaryTextProperties.font = SGRFont(UIFontTextStyleSubheadline, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    content.secondaryTextProperties.color = SGRSecondary();
    content.secondaryTextProperties.numberOfLines = large ? 2 : 1;
    content.textToSecondaryTextVerticalPadding = 1;
    content.imageToTextPadding = 12;
    content.imageProperties.maximumSize = content.imageProperties.reservedLayoutSize = CGSizeMake(kCover, kCover);
    content.imageProperties.cornerRadius = SGRRadiusThumb;
    CGFloat leadMargin = 0, trailMargin = 0;
    [self applyContainerMarginsToCell:cell lead:&leadMargin trail:&trailMargin];
    BOOL djCard = _djMode && SGDJQueueIsCardRow(track);
    BOOL editingRow = _editMode && !played && !djCard;
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(kRowPadding, leadMargin + (editingRow ? 32 : 0), kRowPadding, played ? trailMargin : 8);
    // Text that large has the row to itself.
    content.image = large ? nil : (djCard ? (SGDJQueueCardAvatar() ?: SGNoSongCover()) : SGNoSongCover());
    NSURL *address = (large || djCard) ? nil : [self coverOf:track];
    __block BOOL now = YES;
    __weak SGRQueueView *weakSelf = self;
    if (address) SGSongCover(address, ^(UIImage *cover) {
        if (now) content.image = cover;
        else [weakSelf again:address];
    });
    now = NO;
    if (cell.backgroundView) {
        cell.backgroundView.backgroundColor = UIColor.clearColor;
    }
    cell.contentConfiguration = content;
    cell.swipeMargin = leadMargin;
    NSString *trackAddress = SGURIString(track.URI);
    BOOL swipeEnabled = !_editMode && ([trackAddress hasPrefix:@"spotify:track:"] || isEpisode(trackAddress));
    cell.queueSwipeEnabled = swipeEnabled;
    if (swipeEnabled) {
        cell.willBeginSwipe = ^(SGRQueueCell *active) { [weakSelf closeSwipesExcept:active]; };
        cell.onQueue = ^(SGRQueueCell *active) {
            SGRQueueView *view = weakSelf;
            if (!view || !active.identifier) return;
            NSString *addr = SGURIString(view->_tracks[active.identifier].URI);
            if (addr.length) [view add:addr notifySuccess:NO];
        };
    } else {
        cell.willBeginSwipe = nil;
        cell.onQueue = nil;
    }
    cell.editMargin = leadMargin;
    cell.editMode = editingRow;
    [cell setSelectedForEdit:(editingRow && [_selectedKeys containsObject:identifier]) animated:NO];
    cell.configurationUpdateHandler = ^(UICollectionViewCell *shown, UICellConfigurationState *state) {
        UIBackgroundConfiguration *ground = UIBackgroundConfiguration.clearConfiguration;
        BOOL dragging = state.cellDragState != UICellConfigurationDragStateNone;
        if (shown.backgroundView) shown.backgroundView.backgroundColor = UIColor.clearColor;
        BOOL tint = state.isHighlighted && !dragging;
        if (tint) ground.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
        shown.backgroundConfiguration = ground;
        if ([shown isKindOfClass:SGRQueueCell.class]) {
            [(SGRQueueCell *)shown setDragStateActive:dragging animated:!SGRReduceMotion()];
        }
    };
    cell.actions = ^{ return [weakSelf spokenFor:identifier] ?: @[]; };
    if (played || djCard || editingRow) {
        if (cell.accessories.count) cell.accessories = @[];
        return;
    }
    if (!cell.accessories.count) {
        UICellAccessoryReorder *handle = [UICellAccessoryReorder new];
        handle.displayedState = UICellAccessoryDisplayedAlways;
        handle.showsVerticalSeparator = NO;
        handle.tintColor = SGRTertiary();
        cell.accessories = @[handle];
    }
}

// The menu's actions, and the handle's two.
- (NSArray<UIAccessibilityCustomAction *> *)spokenFor:(NSString *)identifier {
    SPTPlayerTrack *track = _tracks[identifier ?: @""];
    if (_djMode && SGDJQueueIsCardRow(track)) return @[];
    __weak SGRQueueView *weakSelf = self;
    NSMutableArray<UIAccessibilityCustomAction *> *spoken = [NSMutableArray array];
    BOOL played = [identifier hasPrefix:@"<"];
    BOOL djManaged = _djMode && !played && SGDJQueueIsManagedTrack(track);
    NSString *address = SGURIString(track.URI);
    BOOL upcomingQueueable = !played && !djManaged
                          && ([address hasPrefix:@"spotify:track:"] || isEpisode(address));
    if (upcomingQueueable) {
        [spoken addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Add to Queue") image:[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward"]
                                                             actionHandler:^BOOL(UIAccessibilityCustomAction *action) {
            [weakSelf add:address];
            return YES;
        }]];
    }
    if (djManaged) {
        NSInteger idx = [self djIndexOfTrack:track];
        NSInteger minIdx = [self djMinManagedIndex];
        if (idx != NSNotFound && minIdx != NSNotFound && idx > minIdx)
            [spoken addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move up") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:identifier by:-1]; }]];
        if (idx != NSNotFound && minIdx != NSNotFound && idx >= minIdx && idx + 1 < (NSInteger)_djUpcoming.count)
            [spoken addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move down") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:identifier by:1]; }]];
    } else if (!played) {
        NSString *(^now)(void) = [self keyLater:identifier];
        [spoken addObjectsFromArray:@[
            [[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move up") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:now() by:-1]; }],
            [[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move down") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:now() by:1]; }],
        ]];
    }
    for (NSArray<UIAction *> *group in [self menuFor:identifier]) for (UIAction *item in group)
        [spoken addObject:[[UIAccessibilityCustomAction alloc] initWithName:item.title image:item.image actionHandler:^BOOL(UIAccessibilityCustomAction *action) {
            [item performWithSender:nil target:nil];
            return YES;
        }]];
    return spoken;
}

// Fills the rows on screen that show the picture at `cover`, or all of them once songs are named. Not through the source,
// where a new snapshot would drop a row that is under the finger.
- (void)again:(NSURL *)cover {
    for (SGRQueueCell *cell in _list.visibleCells) {
        SPTPlayerTrack *track = _tracks[cell.identifier ?: @""];
        if (track && (!cover || [[self coverOf:track] isEqual:cover])) [self fill:cell with:cell.identifier];
    }
}

- (NSString *)titleOf:(NSInteger)part {
    if (part == kPlayed) return SGL(@"Recently played");
    if (part == SGQueuePartQueued) return SGL(@"Queue");
    return part == SGQueuePartAutoplay ? SGL(@"Autoplay") : SGL(@"Continue playing");
}

- (NSInteger)editHeaderPart {
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *snap = _source.snapshot;
    if ([snap indexOfSectionIdentifier:@(SGQueuePartQueued)] != NSNotFound) return SGQueuePartQueued;
    if ([snap indexOfSectionIdentifier:@(SGQueuePartComing)] != NSNotFound) {
        if (!_djMode) return SGQueuePartComing;
        for (NSString *key in [snap itemIdentifiersInSectionWithIdentifier:@(SGQueuePartComing)]) {
            SPTPlayerTrack *track = _tracks[key];
            if (track && !SGDJQueueIsCardRow(track)) return SGQueuePartComing;
        }
    }
    return NSNotFound;
}

- (NSAttributedString *)editHeaderTitle {
    UIFont *font = headerTitleFont();
    NSMutableAttributedString *str = [[NSMutableAttributedString alloc]
        initWithString:SGL(@"Edit Queue")
            attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: SGRPrimary()}];
    if (_selectedKeys.count) {
        NSString *count = [NSString stringWithFormat:@" (%lu)", (unsigned long)_selectedKeys.count];
        [str appendAttributedString:[[NSAttributedString alloc]
            initWithString:count
                attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: SGRPlayerLitColor()}]];
    }
    return str;
}

- (void)configurePlayedHeader:(SGRQueueHeaderCell *)header {
    BOOL large = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    CGFloat leadMargin = 0, trailMargin = 0;
    [self applyContainerMarginsToCell:header lead:&leadMargin trail:&trailMargin];
    header.onEdit = nil;
    header.onClear = nil;
    header.onDone = nil;
    header.onAutoplay = nil;
    [header configureTitle:SGL(@"Recently played")
                  subtitle:nil
                      icon:nil
                 showClear:NO
              showAutoplay:NO
                autoplayOn:NO
                leadMargin:leadMargin
               trailMargin:trailMargin
                     large:large];
    [header setEditActionsShowEdit:NO showClear:NO showDone:NO];
    [header setNextSetVisible:NO title:nil requestMode:NO enabled:NO];
}

- (void)fillHeader:(SGRQueueHeaderCell *)header at:(NSInteger)section {
    NSInteger part = [self partAt:section];
    if (part == kPlayed) {
        [self configurePlayedHeader:header];
        // The popped-down _historyHeader stands in for this section so rows feather cleanly behind it.
        header.alpha = 0.0;
        header.accessibilityElementsHidden = YES;
        header.userInteractionEnabled = NO;
        return;
    }
    header.alpha = 1.0;
    header.accessibilityElementsHidden = NO;
    header.userInteractionEnabled = YES;
    BOOL large = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    NSInteger editPart = [self editHeaderPart];
    BOOL isEditHeader = (part == editPart);
    BOOL editingHeader = (isEditHeader && _editMode);
    NSString *subtitle = nil;
    if (!editingHeader) {
        if (part == SGQueuePartComing) {
            id name = SGPlayerState().contextMetadata[@"context_description"];
            if ([name isKindOfClass:NSString.class] && [name length]) subtitle = [NSString stringWithFormat:SGL(@"From %@"), name];
        } else if (part == SGQueuePartAutoplay) {
            subtitle = SGL(@"Similar music will keep playing");
        }
    }
    UIImage *icon = part == SGQueuePartAutoplay ? headerAutoplayIcon() : nil;
    BOOL showAutoplay = (part == SGQueuePartAutoplay && _autoplay != SGAutoplayUnavailable);
    BOOL showEdit = (isEditHeader && !_editMode);
    BOOL showClear = editingHeader;
    BOOL showDone = editingHeader;
    BOOL showNextSet = (_djMode && part == SGQueuePartComing && SGDJQueueNextSetVisible() && !editingHeader);
    CGFloat leadMargin = 0, trailMargin = 0;
    [self applyContainerMarginsToCell:header lead:&leadMargin trail:&trailMargin];
    __weak SGRQueueView *weakSelf = self;
    header.onEdit = showEdit ? ^{ [weakSelf setEditMode:YES animated:YES]; } : nil;
    header.onClear = showClear ? ^{ [weakSelf clearPart:part]; } : nil;
    header.onDone = showDone ? ^{ [weakSelf setEditMode:NO animated:YES]; } : nil;
    header.onAutoplay = showAutoplay ? ^(BOOL on) { [weakSelf setAutoplay:on]; } : nil;
    [header configureTitle:[self titleOf:part]
                  subtitle:subtitle
                      icon:icon
                 showClear:showClear
              showAutoplay:showAutoplay
                autoplayOn:(_autoplay == SGAutoplayOn)
                leadMargin:leadMargin
               trailMargin:trailMargin
                     large:large];
    if (editingHeader) [header setTitleAttributed:[self editHeaderTitle]];
    [header setEditActionsShowEdit:showEdit showClear:showClear showDone:showDone];
    if (showNextSet) {
        BOOL busy = SGDJQueueNextSetBusy();
        NSString *nextTitle = busy ? SGL(@"Changing…") : SGL(@"Next DJ Set");
        [header setNextSetVisible:YES title:nextTitle requestMode:SGDJQueueNextSetRequestMode() enabled:SGDJQueueNextSetEnabled()];
    } else {
        [header setNextSetVisible:NO title:nil requestMode:NO enabled:NO];
    }
    if (showClear) {
        [header setActionTitle:headerClearTitle() accessibilityLabel:SGL(@"Clear queue") enabled:YES];
    }
    if (showAutoplay) _switch = header.autoplaySwitchWrap.control;
    else if (header.autoplaySwitchWrap.control == _switch) _switch = nil;
}

// The header that names the album or playlist, which can change while its section stays.
- (void)nameContext { [self fillHeaderOf:SGQueuePartComing]; }

- (void)fillHeaderOf:(NSInteger)part {
    if (part == NSNotFound) return;
    BOOL needsLayout = NO;
    for (NSIndexPath *path in [_list indexPathsForVisibleSupplementaryElementsOfKind:UICollectionElementKindSectionHeader]) {
        if ([self partAt:path.section] != part) continue;
        SGRQueueHeaderCell *header = (SGRQueueHeaderCell *)[_list supplementaryViewForElementKind:UICollectionElementKindSectionHeader atIndexPath:path];
        if (!header) continue;
        CGFloat oldH = header.bounds.size.height;
        [self fillHeader:header at:path.section];
        if (header.superview && header.bounds.size.width > 1.0 &&
            fabs([header sizeThatFits:CGSizeMake(header.bounds.size.width, CGFLOAT_MAX)].height - oldH) > 0.5) {
            needsLayout = YES;
        }
    }
    if (needsLayout) [_list.collectionViewLayout invalidateLayout];
}

- (void)collectDJSelectionEditorKeys:(NSMutableSet<NSString *> **)outEditorKeys
                           djIndices:(NSMutableArray<NSNumber *> **)outDJIndices
                            minIndex:(NSInteger *)outMinIdx {
    NSMutableSet<NSString *> *editorKeys = [NSMutableSet set];
    NSMutableArray<NSNumber *> *djIndices = [NSMutableArray array];
    NSInteger minIdx = [self djMinManagedIndex];
    for (NSString *key in _selectedKeys) {
        if ([key hasPrefix:@"djq:"]) {
            NSString *ek = [self editorKeyForKey:key];
            if (ek) [editorKeys addObject:ek];
        } else if (isDJManagedKey(key)) {
            SPTPlayerTrack *track = _tracks[key];
            if (!track || SGDJQueueIsCardRow(track)) continue;
            NSInteger idx = [self djIndexOfTrack:track];
            if (idx != NSNotFound && minIdx != NSNotFound && idx >= minIdx) [djIndices addObject:@(idx)];
        }
    }
    [djIndices sortUsingSelector:@selector(compare:)];
    if (outEditorKeys) *outEditorKeys = editorKeys;
    if (outDJIndices) *outDJIndices = djIndices;
    if (outMinIdx) *outMinIdx = minIdx;
}

- (BOOL)canSelectedMoveUp {
    if (!_selectedKeys.count) return NO;
    if (!_djMode) return SGQueueCanMoveKeysUp(_editor.entries, _selectedKeys);
    NSMutableSet<NSString *> *editorKeys = nil;
    NSMutableArray<NSNumber *> *djIndices = nil;
    NSInteger minIdx = NSNotFound;
    [self collectDJSelectionEditorKeys:&editorKeys djIndices:&djIndices minIndex:&minIdx];
    if (editorKeys.count && SGQueueCanMoveKeysUp(_editor.entries, editorKeys)) return YES;
    if (djIndices.count && minIdx != NSNotFound) {
        for (NSUInteger i = 0; i < djIndices.count; i++) {
            if (djIndices[i].integerValue > minIdx + (NSInteger)i) return YES;
        }
    }
    return NO;
}

- (void)updateEditToolbarStateAnimated:(BOOL)animated {
    BOOL hasSelection = _selectedKeys.count > 0;
    BOOL canMoveUp = hasSelection && [self canSelectedMoveUp];
    CGFloat moveAlpha = canMoveUp ? 1.0 : 0.38;
    CGFloat removeAlpha = hasSelection ? 1.0 : 0.38;
    _editMoveUpButton.enabled = canMoveUp;
    _editRemoveButton.enabled = hasSelection;
    if (!canMoveUp) [self editPillUp:_editMoveUpButton];
    if (!hasSelection) [self editPillUp:_editRemoveButton];
    __weak SGRQueueView *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueView *view = weakSelf;
        if (!view) return;
        view->_editMoveUpContent.alpha = moveAlpha;
        view->_editRemoveContent.alpha = removeAlpha;
    };
    if (animated && !SGRReduceMotion()) [UIView animateWithDuration:0.20 animations:apply];
    else apply();
}

- (void)layoutEditToolbar {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (w < 100 || h < 100 || !_editToolbar) return;
    CGFloat gap = 12, tbW = MIN(380, w - _margin * 2), tbH = 44;
    CGFloat bottomPad = MAX(14, self.safeAreaInsets.bottom + 6);
    _editToolbar.bounds = CGRectMake(0, 0, tbW, tbH);
    _editToolbar.center = CGPointMake(w * 0.5, h - tbH * 0.5 - bottomPad);
    CGFloat area = MAX(140, tbW - gap);
    CGFloat moveW = floor((area * 0.5) * 4) * 0.25, removeW = area - moveW;
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat moveX = rtl ? (removeW + gap + moveW * 0.5) : (moveW * 0.5);
    CGFloat removeX = rtl ? (removeW * 0.5) : (moveW + gap + removeW * 0.5);
    _editMoveUpButton.bounds = CGRectMake(0, 0, moveW, tbH);
    _editMoveUpButton.center = CGPointMake(moveX, tbH * 0.5);
    _editRemoveButton.bounds = CGRectMake(0, 0, removeW, tbH);
    _editRemoveButton.center = CGPointMake(removeX, tbH * 0.5);
    for (UIButton *pill in @[_editMoveUpButton, _editRemoveButton]) {
        CGFloat r = tbH * 0.5;
        CGRect b = pill.bounds;
        pill.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:r].CGPath;
        UIView *backdrop = [pill viewWithTag:8890];
        if (backdrop) {
            backdrop.frame = b;
            backdrop.layer.cornerRadius = r;
            UIView *lift = [backdrop viewWithTag:8892];
            if (lift) { lift.frame = backdrop.bounds; lift.layer.cornerRadius = r; }
        }
        UIView *hl = [pill viewWithTag:8891];
        if (hl) { hl.frame = b; hl.layer.cornerRadius = r; }
    }
}

- (void)setEditMode:(BOOL)editMode animated:(BOOL)animated {
    if (_editMode == editMode) return;
    _editMode = editMode;
    if (!editMode) [_selectedKeys removeAllObjects];
    [_list cancelInteractiveMovement];
    [self closeSwipesExcept:nil];
    [self fillHeaderOf:SGQueuePartQueued];
    [self fillHeaderOf:SGQueuePartComing];
    [self refreshVisibleCellsForEdit];

    CGAffineTransform hiddenT = CGAffineTransformConcat(CGAffineTransformMakeScale(0.92, 0.92), CGAffineTransformMakeTranslation(0, 10));
    if (editMode) {
        _editToolbar.transform = CGAffineTransformIdentity;
        [self layoutEditToolbar];
        _editToolbar.hidden = NO;
        [self updateEditToolbarStateAnimated:NO];
        if (animated && !SGRReduceMotion()) {
            _editToolbar.alpha = 0;
            _editToolbar.transform = hiddenT;
        }
    }
    CGFloat targetAlpha = editMode ? 1 : 0;
    CGAffineTransform targetT = editMode ? CGAffineTransformIdentity : hiddenT;
    __weak SGRQueueView *weakSelf = self;
    void (^animate)(void) = ^{
        SGRQueueView *view = weakSelf;
        if (!view) return;
        view->_editToolbar.alpha = targetAlpha;
        view->_editToolbar.transform = targetT;
        [view settle];
    };
    void (^finish)(BOOL) = ^(BOOL done) {
        SGRQueueView *view = weakSelf;
        if (!view || view->_editMode) return;
        view->_editToolbar.hidden = YES;
        view->_editToolbar.transform = CGAffineTransformIdentity;
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0.3
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:animate completion:finish];
    } else {
        animate();
        finish(YES);
    }
}

- (void)refreshVisibleCellsForEdit {
    for (SGRQueueCell *cell in _list.visibleCells) {
        if (cell.identifier) [self fill:cell with:cell.identifier];
    }
}

- (void)editMoveUp {
    if (![self canSelectedMoveUp]) return;
    if (!_djMode) {
        NSSet<NSString *> *keys = [_selectedKeys copy];
        SGPlayFeedback(SGFeedbackRelease);
        [self setEditMode:NO animated:YES];
        [_editor moveToTop:keys];
        return;
    }
    NSMutableSet<NSString *> *editorKeys = nil;
    NSMutableArray<NSNumber *> *djIndices = nil;
    NSInteger minIdx = NSNotFound;
    [self collectDJSelectionEditorKeys:&editorKeys djIndices:&djIndices minIndex:&minIdx];
    SGPlayFeedback(SGFeedbackRelease);
    [self setEditMode:NO animated:YES];
    if (editorKeys.count) [_editor moveToTop:editorKeys];
    if (djIndices.count && minIdx != NSNotFound) {
        NSInteger target = minIdx;
        for (NSNumber *num in djIndices) {
            NSInteger from = num.integerValue;
            if (from == target) target++;
            else if (SGDJQueueMoveTrack(from, target)) target++;
        }
    }
}

- (void)editRemove {
    if (!_selectedKeys.count) return;
    if (!_djMode) {
        NSSet<NSString *> *keys = [_selectedKeys copy];
        SGPlayFeedback(SGFeedbackRelease);
        [self setEditMode:NO animated:YES];
        [_editor remove:keys];
        return;
    }
    NSMutableSet<NSString *> *editorKeys = [NSMutableSet set];
    NSMutableArray<SPTPlayerTrack *> *djTracks = [NSMutableArray array];
    for (NSString *key in _selectedKeys) {
        if ([key hasPrefix:@"djq:"]) {
            NSString *ek = [self editorKeyForKey:key];
            if (ek) [editorKeys addObject:ek];
        } else if (isDJManagedKey(key)) {
            SPTPlayerTrack *track = _tracks[key];
            if (track && !SGDJQueueIsCardRow(track)) [djTracks addObject:track];
        }
    }
    SGPlayFeedback(SGFeedbackRelease);
    [self setEditMode:NO animated:YES];
    if (editorKeys.count) [_editor remove:editorKeys];
    for (SPTPlayerTrack *track in djTracks) SGDJQueueHideTrack(track, @"removed from inline queue");
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!self.window) return;
    BOOL dj = SGDJQueueEnabledForState(state);
    if (dj != _djMode) {
        if (dj) [self showDJ];
        else { _djMode = NO; _djUpcoming = nil; [_editor reload]; }
        return;
    }
    if (dj) {
        [self showDJ];
        return;
    }
    [self nameContext];
    [self followAutoplay];
}

#pragma mark Autoplay

// Spotify's own page, another device or the switch changed it, or the account's other values did.
- (void)productState:(id)state stateDidChange:(id)change {
    [self followAutoplay];
}

// It is a setting for music.
- (SGAutoplay)autoplayHere {
    return isEpisode(SGURIString(SGPlayerState().track.URI)) ? SGAutoplayUnavailable : SGAutoplayNow();
}

- (void)followAutoplay {
    if (_djMode) return;
    // Before Spotify's queue has been read there is nothing to show.
    if (self.window && _tracks && [self autoplayHere] != _autoplay) [self show];
}

- (void)showAutoplayAfter:(SGAutoplay)shown {
    if (_autoplay == shown) return;
    SGLog(@"redesign queue: autoplay is %@", _autoplay == SGAutoplayOn ? @"on" : _autoplay == SGAutoplayOff ? @"off" : @"not the listener's to change here");
    // The one switch moves; a header made anew would cut that short, and lose VoiceOver's place.
    if (_autoplay == SGAutoplayUnavailable || shown == SGAutoplayUnavailable) [self fillHeaderOf:SGQueuePartAutoplay];
    else [_switch setOn:_autoplay == SGAutoplayOn animated:YES];
}

- (void)setAutoplay:(BOOL)on {
    __weak SGRQueueView *weakSelf = self;
    SGSetAutoplay(on, ^(SGAutoplayChange change) {
        if (change == SGAutoplaySaved) return;
        SGRQueueView *view = weakSelf;
        if (view) [view->_switch setOn:SGAutoplayNow() == SGAutoplayOn animated:YES];
        BOOL refused = change == SGAutoplayRefused;
        [SGAlbumQueueNotice showIn:nil title:refused ? SGL(@"Could not change Autoplay") : SGL(@"Autoplay was not saved")
                            detail:refused ? nil : SGL(@"It can change back later.") symbol:@"exclamationmark.circle"];
    });
}

#pragma mark what is shown

- (void)changed {
    if (self.window) {
        if (!_djMode) [self show];
    } else if (!_editor.busy) [self unobserve];
}

static NSString *djRowKey(SPTPlayerTrack *track, BOOL userQueued, NSMutableDictionary<NSString *, NSNumber *> *seen) {
    NSString *base = track.UID.length ? track.UID : (SGURIString(track.URI) ?: @"");
    NSString *key = [NSString stringWithFormat:@"%@:%@", userQueued ? @"djq" : @"djm", base];
    NSUInteger count = seen[key].unsignedIntegerValue;
    seen[key] = @(count + 1);
    return count ? [NSString stringWithFormat:@"%@#%lu", key, (unsigned long)count] : key;
}

- (NSInteger)djIndexOfTrack:(SPTPlayerTrack *)track {
    if (!track || !_djUpcoming.count) return NSNotFound;
    NSUInteger idx = [_djUpcoming indexOfObjectIdenticalTo:track];
    return idx == NSNotFound ? NSNotFound : (NSInteger)idx;
}

- (NSInteger)djFirstManagedIndex {
    for (NSUInteger i = 0; i < _djUpcoming.count; i++) {
        if (SGDJQueueIsManagedTrack(_djUpcoming[i])) return (NSInteger)i;
    }
    return NSNotFound;
}

- (NSInteger)djMinManagedIndex {
    NSInteger firstManaged = [self djFirstManagedIndex];
    if (firstManaged == NSNotFound) return NSNotFound;
    NSInteger pairEnd = SGDJQueueTopPairEndIndex();
    return MAX(firstManaged, pairEnd >= 0 ? pairEnd + 1 : 0);
}

static BOOL isDJManagedKey(NSString *key) {
    return [key hasPrefix:@"djm:"];
}

- (NSString *)editorKeyForKey:(NSString *)key {
    if (!key) return nil;
    if (![key hasPrefix:@"djq:"]) return key;
    SPTPlayerTrack *track = _tracks[key];
    if (!track) return nil;
    NSString *uid = track.UID;
    NSString *uri = SGURIString(track.URI);
    for (SGQueueEntry *entry in _editor.entries) {
        if (entry.part != SGQueuePartQueued) continue;
        if (uid.length && [entry.track.UID isEqualToString:uid]) return entry.key;
        if (!uid.length && uri.length && [SGURIString(entry.track.URI) isEqualToString:uri]) return entry.key;
    }
    return nil;
}

- (void)showDJ {
    _djMode = YES;
    SGDJQueueSyncFromState();
    _played = SGDJQueuePlayedHistory() ?: @[];
    _djUpcoming = SGDJQueueUpcomingTracks() ?: @[];
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *tracks = [NSMutableDictionary dictionary];
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *snapshot = [NSDiffableDataSourceSnapshot new];
    NSMutableArray<NSString *> *played = [NSMutableArray array];
    for (SPTPlayerTrack *track in _played) {
        if ([SGURIString(track.URI) hasPrefix:@"spotify:ad:"]) continue;
        NSString *identifier = [NSString stringWithFormat:@"<%lu %@", (unsigned long)played.count, track.UID.length ? track.UID : SGURIString(track.URI)];
        tracks[identifier] = track;
        [played addObject:identifier];
    }
    if (played.count) {
        [snapshot appendSectionsWithIdentifiers:@[@(kPlayed)]];
        [snapshot appendItemsWithIdentifiers:played];
    }
    _autoplay = SGAutoplayUnavailable;
    NSMutableDictionary<NSString *, NSNumber *> *seen = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *queued = [NSMutableArray array], *coming = [NSMutableArray array];
    for (SPTPlayerTrack *track in _djUpcoming) {
        if (!track || ![track respondsToSelector:@selector(URI)]) continue;
        BOOL isUQ = SGDJQueueIsUserQueuedTrack(track);
        NSString *key = djRowKey(track, isUQ, seen);
        tracks[key] = track;
        if (isUQ) [queued addObject:key];
        else [coming addObject:key];
    }
    if (queued.count) {
        [snapshot appendSectionsWithIdentifiers:@[@(SGQueuePartQueued)]];
        [snapshot appendItemsWithIdentifiers:queued];
    }
    if (coming.count) {
        [snapshot appendSectionsWithIdentifiers:@[@(SGQueuePartComing)]];
        [snapshot appendItemsWithIdentifiers:coming];
    }
    BOOL comes = queued.count || coming.count;
    NSDictionary<NSString *, SPTPlayerTrack *> *old = _tracks;
    _tracks = tracks;
    _empty.hidden = comes;
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *before = _source.snapshot;
    BOOL same = [before.sectionIdentifiers isEqualToArray:snapshot.sectionIdentifiers];
    for (NSNumber *section in same ? snapshot.sectionIdentifiers : @[])
        same = same && [[before itemIdentifiersInSectionWithIdentifier:section] isEqualToArray:[snapshot itemIdentifiersInSectionWithIdentifier:section]];
    if (_editMode) {
        NSMutableSet<NSString *> *live = [NSMutableSet set];
        for (NSString *key in queued) [live addObject:key];
        for (NSString *key in coming) if (!SGDJQueueIsCardRow(tracks[key])) [live addObject:key];
        [_selectedKeys intersectSet:live];
    }
    if (same) {
        [self again:nil];
        if (_editMode) {
            [self fillHeaderOf:[self editHeaderPart]];
            [self updateEditToolbarStateAnimated:NO];
        } else {
            [self fillHeaderOf:SGQueuePartComing];
        }
        return;
    }
    _placing = YES;
    [_list cancelInteractiveMovement];
    BOOL edit = before.numberOfItems && [before indexOfSectionIdentifier:@(kPlayed)] == [snapshot indexOfSectionIdentifier:@(kPlayed)]
             && (!played.count || [[before itemIdentifiersInSectionWithIdentifier:@(kPlayed)] isEqualToArray:played]);
    CGFloat from = _next, y = 0;
    NSString *kept = _scrolled && !edit ? [self rowKeptIn:snapshot of:old at:&y] : nil;
    [_source applySnapshot:snapshot animatingDifferences:edit && self.window && !SGRReduceMotion()];
    [self settle];
    _placing = YES;
    [self restoreScrollOffsetAfterSnapshotForKept:kept y:y from:from edit:edit hadItems:before.numberOfItems > 0];
    _placing = NO;
    [self updateHistoryHeaderAndClipping];
    if (_editMode && (!comes || [self editHeaderPart] == NSNotFound)) {
        [self setEditMode:NO animated:NO];
    } else if (_editMode) {
        [self fillHeaderOf:SGQueuePartQueued];
        [self fillHeaderOf:SGQueuePartComing];
        [self updateEditToolbarStateAnimated:NO];
    } else {
        [self fillHeaderOf:SGQueuePartComing];
    }
}

- (void)show {
    if (_list.hasInteractiveMovement) {
        _needsShowAfterDrag = YES;
        return;
    }
    NSMutableDictionary<NSString *, SPTPlayerTrack *> *tracks = [NSMutableDictionary dictionary];
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *snapshot = [NSDiffableDataSourceSnapshot new];
    NSMutableArray<NSString *> *played = [NSMutableArray array];
    for (SPTPlayerTrack *track in _played) {
        if ([SGURIString(track.URI) hasPrefix:@"spotify:ad:"]) continue;
        // Counted from the first, so a song that ends adds a row and renames none.
        NSString *identifier = [NSString stringWithFormat:@"<%lu %@", (unsigned long)played.count, track.UID.length ? track.UID : SGURIString(track.URI)];
        tracks[identifier] = track;
        [played addObject:identifier];
    }
    if (played.count) {
        [snapshot appendSectionsWithIdentifiers:@[@(kPlayed)]];
        [snapshot appendItemsWithIdentifiers:played];
    }
    SGAutoplay shown = _autoplay;
    _autoplay = [self autoplayHere];
    if (_autoplay == SGAutoplayOff) _autoplayWasOff = YES;
    BOOL comes = NO;
    for (NSInteger part = SGQueuePartQueued; part < SGQueuePartHidden; part++) {
        NSMutableArray<NSString *> *keys = [NSMutableArray array];
        for (SGQueueEntry *entry in _editor.entries) {
            if (entry.part != part) continue;
            tracks[entry.key] = entry.track;
            [keys addObject:entry.key];
        }
        if (keys.count) comes = YES;
        // Without its switch there would be no way back from off.
        else if (part != SGQueuePartAutoplay || !_autoplayWasOff || _autoplay == SGAutoplayUnavailable) continue;
        [snapshot appendSectionsWithIdentifiers:@[@(part)]];
        [snapshot appendItemsWithIdentifiers:keys];
    }
    NSDictionary<NSString *, SPTPlayerTrack *> *old = _tracks;
    _tracks = tracks;
    _empty.hidden = comes;
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *before = _source.snapshot;
    BOOL same = [before.sectionIdentifiers isEqualToArray:snapshot.sectionIdentifiers];
    for (NSNumber *section in same ? snapshot.sectionIdentifiers : @[])
        same = same && [[before itemIdentifiersInSectionWithIdentifier:section] isEqualToArray:[snapshot itemIdentifiersInSectionWithIdentifier:section]];
    if (_editMode) {
        NSMutableSet<NSString *> *live = [NSMutableSet set];
        for (SGQueueEntry *entry in _editor.entries) if (entry.part < SGQueuePartHidden) [live addObject:entry.key];
        [_selectedKeys intersectSet:live];
    }
    if (same) {
        [self nameContext];
        if (_editMode) {
            [self fillHeaderOf:[self editHeaderPart]];
            [self updateEditToolbarStateAnimated:NO];
        }
        [self showAutoplayAfter:shown];
        return;
    }
    _placing = YES;
    // A row under the finger would be dropped into a list that is no longer there.
    [_list cancelInteractiveMovement];
    // Another song plays: the rows on screen stay where they are, so only an edit is animated.
    BOOL edit = before.numberOfItems && [before indexOfSectionIdentifier:@(kPlayed)] == [snapshot indexOfSectionIdentifier:@(kPlayed)]
             && (!played.count || [[before itemIdentifiersInSectionWithIdentifier:@(kPlayed)] isEqualToArray:played]);
    CGFloat from = _next, y = 0;
    NSString *kept = _scrolled && !edit ? [self rowKeptIn:snapshot of:old at:&y] : nil;
    [_source applySnapshot:snapshot animatingDifferences:edit && self.window && !SGRReduceMotion()];
    [self settle];
    _placing = YES;
    [self restoreScrollOffsetAfterSnapshotForKept:kept y:y from:from edit:edit hadItems:before.numberOfItems > 0];
    _placing = NO;
    [self updateHistoryHeaderAndClipping];
    if (_editMode && (!comes || [self editHeaderPart] == NSNotFound)) {
        [self setEditMode:NO animated:NO];
    } else if (_editMode) {
        [self fillHeaderOf:SGQueuePartQueued];
        [self fillHeaderOf:SGQueuePartComing];
        [self updateEditToolbarStateAnimated:NO];
    } else {
        [self nameContext];
    }
    [self showAutoplayAfter:shown];
}

// The first row on screen that `snapshot` has too, and how far under the list's top it is. A played song is known by its UID:
// where Spotify drops the oldest one, the others are counted anew.
- (NSString *)rowKeptIn:(NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *)snapshot of:(NSDictionary<NSString *, SPTPlayerTrack *> *)old at:(CGFloat *)y {
    for (NSIndexPath *path in [_list.indexPathsForVisibleItems sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *row = [_source itemIdentifierForIndexPath:path], *kept = nil;
        if (![row hasPrefix:@"<"]) kept = [snapshot indexOfItemIdentifier:row ?: @""] == NSNotFound ? nil : row;
        else if (old[row].UID.length && [snapshot indexOfSectionIdentifier:@(kPlayed)] != NSNotFound)
            for (NSString *played in [snapshot itemIdentifiersInSectionWithIdentifier:@(kPlayed)])
                if ([_tracks[played].UID isEqualToString:old[row].UID]) kept = played;
        if (!kept) continue;
        *y = CGRectGetMinY([_list layoutAttributesForItemAtIndexPath:path].frame) - _list.contentOffset.y;
        return kept;
    }
    return nil;
}

- (void)restoreScrollOffsetAfterSnapshotForKept:(NSString *)kept y:(CGFloat)y from:(CGFloat)from edit:(BOOL)edit hadItems:(BOOL)hadItems {
    if (kept) {
        NSIndexPath *keptPath = [_source indexPathForItemIdentifier:kept];
        UICollectionViewLayoutAttributes *keptAttrs = keptPath ? [_list layoutAttributesForItemAtIndexPath:keptPath] : nil;
        if (keptAttrs) _list.contentOffset = CGPointMake(0, MAX(0, CGRectGetMinY(keptAttrs.frame) - y));
    } else if (_scrolled && !edit && hadItems) {
        _list.contentOffset = CGPointMake(0, MAX(0, _list.contentOffset.y + _next - from));
    }
}

- (BOOL)hasPlayedSection {
    return _source.snapshot.sectionIdentifiers.firstObject.integerValue == kPlayed;
}

- (CGFloat)playedHeaderHeight {
    if ([self hasPlayedSection] && _list.numberOfSections > 0) {
        UICollectionViewLayoutAttributes *attrs = [_list layoutAttributesForSupplementaryElementOfKind:UICollectionElementKindSectionHeader
                                                                                         atIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        if (attrs && attrs.frame.size.height > 1.0) return attrs.frame.size.height;
    }
    CGFloat width = _list.bounds.size.width > 1.0 ? _list.bounds.size.width : self.bounds.size.width;
    if (width < 1.0) return 44.0;
    return MAX(1.0, [_historyHeader sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height);
}

// Keep "Recently played" popping down from the top edge over history rows with a feathered top mask.
- (void)updateHistoryHeaderAndClipping {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    BOOL hasHistory = [self hasPlayedSection] && _next > kQueuePosEps;
    CGFloat scrollY = _list.contentOffset.y;
    if (!hasHistory || scrollY >= _next - kQueuePosEps) {
        _historyHeader.hidden = YES;
        _historyHeader.accessibilityElementsHidden = YES;
        for (UICollectionViewCell *cell in _list.visibleCells) clearHistoryClip(cell);
        [CATransaction commit];
        return;
    }

    CGFloat w = _list.bounds.size.width;
    CGFloat headerH = [self playedHeaderHeight];
    CGFloat headerDocY = MIN(MAX(0.0, scrollY), MAX(0.0, _next - headerH));
    CGRect headerFrame = CGRectMake(0.0, headerDocY, w, headerH);
    if (!CGRectEqualToRect(_historyHeader.frame, headerFrame)) _historyHeader.frame = headerFrame;
    _historyHeader.hidden = NO;
    _historyHeader.accessibilityElementsHidden = NO;
    if (!_list.hasInteractiveMovement) [_list bringSubviewToFront:_historyHeader];

    CGFloat headerBottomDocY = headerDocY + headerH;
    CGFloat fadeH = MIN(kHistoryFeather, headerH * 0.5);
    CGFloat clipTopDocY = headerBottomDocY - fadeH;

    for (UICollectionViewCell *cell in _list.visibleCells) {
        if (![cell isKindOfClass:SGRQueueCell.class]) continue;
        SGRQueueCell *queueCell = (SGRQueueCell *)cell;
        if (![queueCell.identifier hasPrefix:@"<"]) {
            clearHistoryClip(queueCell);
            continue;
        }
        CGFloat cellMinY = CGRectGetMinY(queueCell.frame) + queueCell.contentView.frame.origin.y;
        CGFloat cellH = queueCell.contentView.bounds.size.height;
        CGFloat cellMaxY = cellMinY + cellH;
        if (cellMaxY <= clipTopDocY + 0.1 || cellH <= 0.1) {
            queueCell.contentView.alpha = 0.0;
            if ([queueCell.contentView.layer.mask.name isEqualToString:kHistoryRowClipMaskName]) queueCell.contentView.layer.mask = nil;
        } else if (cellMinY >= headerBottomDocY - 0.1) {
            clearHistoryClip(queueCell);
        } else {
            queueCell.contentView.alpha = 1.0;
            CAGradientLayer *mask = [queueCell.contentView.layer.mask isKindOfClass:CAGradientLayer.class] &&
                                    [queueCell.contentView.layer.mask.name isEqualToString:kHistoryRowClipMaskName]
                ? (CAGradientLayer *)queueCell.contentView.layer.mask
                : nil;
            if (!mask) {
                mask = [CAGradientLayer layer];
                mask.name = kHistoryRowClipMaskName;
                mask.actions = @{@"bounds": NSNull.null, @"position": NSNull.null, @"locations": NSNull.null, @"colors": NSNull.null};
                mask.colors = @[
                    (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
                    (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
                ];
                mask.startPoint = CGPointMake(0.5, 0.0);
                mask.endPoint = CGPointMake(0.5, 1.0);
                queueCell.contentView.layer.mask = mask;
            }
            CGRect maskBounds = queueCell.contentView.bounds;
            if (!CGRectEqualToRect(mask.bounds, maskBounds)) mask.bounds = maskBounds;
            CGPoint maskPos = CGPointMake(CGRectGetMidX(maskBounds), CGRectGetMidY(maskBounds));
            if (!CGPointEqualToPoint(mask.position, maskPos)) mask.position = maskPos;
            CGFloat relClipTop = MAX(0.0, MIN(1.0, (clipTopDocY - cellMinY) / cellH));
            CGFloat relClipBot = MAX(relClipTop, MIN(1.0, (headerBottomDocY - cellMinY) / cellH));
            CGFloat span = MAX(0.0, relClipBot - relClipTop);
            mask.locations = @[@(relClipTop), @(relClipTop + span * 0.35), @(relClipTop + span * 0.72), @(relClipBot), @1.0];
        }
    }
    [CATransaction commit];
}

// What comes is at the top until the listener scrolls, with what played above it, out of sight.
- (void)settle {
    _placing = YES;
    [_list layoutIfNeeded];
    // Rows that come on screen are measured only then, which moves what is under them.
    for (int pass = 0; pass < 3; pass++) {
        NSArray<NSNumber *> *sections = _source.snapshot.sectionIdentifiers;
        NSInteger first = [sections.firstObject integerValue] == kPlayed ? 1 : 0;
        CGFloat all = _list.contentSize.height;
        _next = first == 0 ? 0 : all;
        if (first && first < (NSInteger)sections.count && first < _list.numberOfSections) {
            UICollectionViewLayoutAttributes *attrs = [_list layoutAttributesForSupplementaryElementOfKind:UICollectionElementKindSectionHeader atIndexPath:[NSIndexPath indexPathForItem:0 inSection:first]];
            if (attrs) _next = CGRectGetMinY(attrs.frame);
        }
        CGFloat visibleH = self.bounds.size.height;
        CGFloat hiddenTail = MAX(0.0, _list.bounds.size.height - visibleH);
        CGFloat editPad = _editMode ? (44 + MAX(14, self.safeAreaInsets.bottom + 6) + 8) : 0;
        CGFloat foot = MAX(kFade + editPad, visibleH - (all - _next)) + hiddenTail;
        if (fabs(_list.contentInset.bottom - foot) > 0.5) _list.contentInset = UIEdgeInsetsMake(0, 0, foot, 0);
        if (!_scrolled && fabs(_list.contentOffset.y - _next) > 0.5) _list.contentOffset = CGPointMake(0, _next);
        [_list layoutIfNeeded];
        _height = _list.contentSize.height;
        if (fabs(_height - all) < 0.5) break;
    }
    _placing = NO;
    [self updateHistoryHeaderAndClipping];
}

- (CGFloat)fullListHeightForBounds:(CGRect)bounds {
    CGFloat h = bounds.size.height;
    if (!SGEnabled(SGRKeyPlayerQueueDragHideControls) || !self.window || h < 1.0) return h;
    if (UIAccessibilityIsVoiceOverRunning() || UIAccessibilityIsSwitchControlRunning()) return h;
    if (!CGAffineTransformIsIdentity(self.transform) && _list.frame.size.height >= h) return _list.frame.size.height;
    UIView *playerHost = SGRPlayerSpotifyView() ?: self.window;
    if (!playerHost || playerHost.window != self.window) playerHost = self.window;
    CGRect hostInSelf = [self convertRect:playerHost.bounds fromView:playerHost];
    if (CGRectIsNull(hostInSelf) || CGRectIsInfinite(hostInSelf)
        || !isfinite(hostInSelf.origin.y) || !isfinite(hostInSelf.size.height)) return h;
    CGFloat fullH = CGRectGetMaxY(hostInSelf) - bounds.origin.y;
    if (!isfinite(fullH) || fullH <= h + 0.5 || fullH >= 4096.0) return h;
    return fullH;
}

- (void)animateBottomFadeMaskOnNextLayoutWithMass:(CGFloat)mass stiffness:(CGFloat)stiffness damping:(CGFloat)damping {
    _hasPendingBottomFadeSpring = YES;
    _pendingBottomFadeMass = mass;
    _pendingBottomFadeStiffness = stiffness;
    _pendingBottomFadeDamping = damping;
}

- (void)targetWrapFrame:(CGRect *)outWrap listFrame:(CGRect *)outList leadInset:(CGFloat *)outLead trailInset:(CGFloat *)outTrail forBounds:(CGRect)bounds {
    CGRect wrap = fullWidthRectInView(self, bounds);
    CGFloat extra = wrap.size.width - bounds.size.width;
    BOOL expandList = extra > 0.5 && extra <= 48.0;
    CGFloat listX = expandList ? 0.0 : (bounds.origin.x - wrap.origin.x);
    CGFloat listW = expandList ? wrap.size.width : bounds.size.width;
    if (outWrap) *outWrap = wrap;
    if (outList) *outList = CGRectMake(listX, 0.0, listW, [self fullListHeightForBounds:bounds]);
    if (!expandList) {
        if (outLead) *outLead = 0.0;
        if (outTrail) *outTrail = 0.0;
        return;
    }
    CGFloat left = MAX(0.0, bounds.origin.x - wrap.origin.x);
    CGFloat right = MAX(0.0, CGRectGetMaxX(wrap) - CGRectGetMaxX(bounds));
    BOOL rtl = self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    if (outLead) *outLead = rtl ? right : left;
    if (outTrail) *outTrail = rtl ? left : right;
}

- (void)clearEdgeFeatherMasks {
    if (!_maskedEdgeViews.count) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *view in _maskedEdgeViews) clearEdgeFeatherMaskOnView(view);
    [_maskedEdgeViews removeAllObjects];
    [CATransaction commit];
}

- (void)restoreListMask {
    if (!_dragHidMask) return;
    _dragHidMask = NO;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _listWrap.layer.mask = _fade;
    [self clearEdgeFeatherMasks];
    [CATransaction commit];
}

- (BOOL)applyEdgeFeatherMaskToView:(UIView *)view wrapBounds:(CGRect)wrapBounds metrics:(SGREdgeFeatherMetrics)m skipCell:(UIView *)skipCell {
    if (!view) return NO;
    if (view == skipCell) {
        clearEdgeFeatherMaskOnView(view);
        return NO;
    }
    CALayer *existing = view.layer.mask;
    BOOL isOurs = isEdgeFeatherMaskLayer(existing);
    if (existing && !isOurs) return NO;
    CGRect inWrap = [_listWrap convertRect:view.bounds fromView:view];
    if (CGRectIsNull(inWrap) || CGRectIsInfinite(inWrap) || !isfinite(inWrap.origin.y) || !isfinite(inWrap.size.height)) return NO;
    CGFloat height = wrapBounds.size.height;
    BOOL hitsTop = CGRectGetMinY(inWrap) < m.topH && CGRectGetMaxY(inWrap) > 0.0;
    BOOL hitsBot = CGRectGetMaxY(inWrap) > (height - m.botH) && CGRectGetMinY(inWrap) < height;
    if (!hitsTop && !hitsBot) return NO;
    CGRect maskFrame = [view convertRect:wrapBounds fromView:_listWrap];
    if (CGRectIsNull(maskFrame) || CGRectIsInfinite(maskFrame) || !isfinite(maskFrame.origin.y) || !isfinite(maskFrame.size.height) || maskFrame.size.height < 1.0) return NO;
    CALayer *mask = isOurs ? existing : nil;
    if (!mask) {
        mask = makeEdgeFeatherMaskLayer();
        view.layer.mask = mask;
    }
    layoutEdgeFeatherMask(mask, maskFrame);
    return YES;
}

- (void)updateEdgeFeatherMaskForView:(UIView *)view {
    if (!_dragHidMask || !view) return;
    CGRect wrapBounds = _listWrap.bounds;
    CGFloat height = wrapBounds.size.height;
    if (!isfinite(height) || height < 1.0) return;
    SGREdgeFeatherMetrics m = edgeFeatherMetricsForHeight(height);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if ([self applyEdgeFeatherMaskToView:view wrapBounds:wrapBounds metrics:m skipCell:_list.backdropCell]) {
        if (!_maskedEdgeViews) _maskedEdgeViews = [NSHashTable weakObjectsHashTable];
        [_maskedEdgeViews addObject:view];
    } else {
        clearEdgeFeatherMaskOnView(view);
        [_maskedEdgeViews removeObject:view];
    }
    [CATransaction commit];
}

- (void)updateEdgeFeatherMasks {
    if (!_dragHidMask) return;
    CGRect wrapBounds = _listWrap.bounds;
    CGFloat height = wrapBounds.size.height;
    if (!isfinite(height) || height < 1.0) {
        [self clearEdgeFeatherMasks];
        return;
    }
    SGREdgeFeatherMetrics m = edgeFeatherMetricsForHeight(height);
    UIView *skipCell = _list.backdropCell;
    NSHashTable<UIView *> *active = nil;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    for (UIView *cell in _list.visibleCells) {
        if ([self applyEdgeFeatherMaskToView:cell wrapBounds:wrapBounds metrics:m skipCell:skipCell]) {
            if (!active) active = [NSHashTable weakObjectsHashTable];
            [active addObject:cell];
        }
    }
    for (UIView *header in [_list visibleSupplementaryViewsOfKind:UICollectionElementKindSectionHeader]) {
        if ([self applyEdgeFeatherMaskToView:header wrapBounds:wrapBounds metrics:m skipCell:skipCell]) {
            if (!active) active = [NSHashTable weakObjectsHashTable];
            [active addObject:header];
        }
    }
    if (_historyHeader && !_historyHeader.hidden) {
        if ([self applyEdgeFeatherMaskToView:_historyHeader wrapBounds:wrapBounds metrics:m skipCell:skipCell]) {
            if (!active) active = [NSHashTable weakObjectsHashTable];
            [active addObject:_historyHeader];
        }
    }
    for (UIView *prev in _maskedEdgeViews) {
        if (!active || ![active containsObject:prev]) clearEdgeFeatherMaskOnView(prev);
    }
    _maskedEdgeViews = active;
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    BOOL animFade = _hasPendingBottomFadeSpring;
    CGFloat fadeMass = _pendingBottomFadeMass;
    CGFloat fadeStiffness = _pendingBottomFadeStiffness;
    CGFloat fadeDamping = _pendingBottomFadeDamping;
    _hasPendingBottomFadeSpring = NO;

    CGRect bounds = self.bounds;
    CGFloat height = bounds.size.height;
    if (height < 1) return;
    CGRect wrapFrame = bounds, listFrame = bounds;
    CGFloat leadInset = 0, trailInset = 0;
    [self targetWrapFrame:&wrapFrame listFrame:&listFrame leadInset:&leadInset trailInset:&trailInset forBounds:bounds];
    if (_list.insetsLayoutMarginsFromSafeArea) _list.insetsLayoutMarginsFromSafeArea = NO;
    BOOL insetsChanged = fabs(leadInset - _leadInset) > 0.5 || fabs(trailInset - _trailInset) > 0.5;
    _placing = YES;
    if (!CGRectEqualToRect(_listWrap.frame, wrapFrame)) _listWrap.frame = wrapFrame;
    CGRect wrapBounds = _listWrap.bounds;
    CGPoint targetPos = CGPointMake(CGRectGetMidX(wrapBounds), CGRectGetMinY(wrapBounds));
    if (!CGRectEqualToRect(_fade.bounds, wrapBounds) || fabs(_fade.position.x - targetPos.x) > 0.25 || fabs(_fade.position.y - targetPos.y) > 0.25 || fabs(_lastFadeHeight - height) > 0.25) {
        BOOL hasSplit = isEdgeFeatherMaskLayer(_fade);
        CALayer *midLayer = hasSplit ? _fade.sublayers[1] : nil;
        CALayer *botGrad = hasSplit ? _fade.sublayers[2] : nil;
        BOOL shouldSpring = (animFade && !SGRReduceMotion() && hasSplit);
        CGRect fromWrapBounds = CGRectZero, fromMidBounds = CGRectZero, fromBotBounds = CGRectZero;
        CGPoint fromWrapPos = CGPointZero, fromMidPos = CGPointZero, fromBotPos = CGPointZero;
        if (shouldSpring) {
            CALayer *presWrap = _fade.presentationLayer ?: _fade;
            CALayer *presMid = midLayer.presentationLayer ?: midLayer;
            CALayer *presBot = botGrad.presentationLayer ?: botGrad;
            fromWrapBounds = presWrap.bounds;
            fromWrapPos = presWrap.position;
            fromMidBounds = presMid.bounds;
            fromMidPos = presMid.position;
            fromBotBounds = presBot.bounds;
            fromBotPos = presBot.position;
        }
        _lastFadeHeight = height;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        layoutEdgeFeatherMask(_fade, wrapBounds);
        [CATransaction commit];
        [_fade removeAnimationForKey:@"sgr_maskBounds"];
        [_fade removeAnimationForKey:@"sgr_maskPos"];
        [midLayer removeAnimationForKey:@"sgr_fadeMidBounds"];
        [midLayer removeAnimationForKey:@"sgr_fadeMidPos"];
        [botGrad removeAnimationForKey:@"sgr_fadeBotBounds"];
        [botGrad removeAnimationForKey:@"sgr_fadeBotPos"];
        if (shouldSpring && fromWrapBounds.size.height > 1.0 && fabs(fromWrapBounds.size.height - height) > 0.5) {
            CFTimeInterval beginTime = [_listWrap.layer convertTime:CACurrentMediaTime() fromLayer:nil];
            void (^addSpring)(CALayer *, NSString *, NSString *, id, id) = ^(CALayer *layer, NSString *keyPath, NSString *key, id fromVal, id toVal) {
                if (!layer || !fromVal || !toVal) return;
                CASpringAnimation *spring = [CASpringAnimation animationWithKeyPath:keyPath];
                spring.beginTime = beginTime;
                spring.mass = fadeMass;
                spring.stiffness = fadeStiffness;
                spring.damping = fadeDamping;
                spring.initialVelocity = 0.0;
                spring.duration = spring.settlingDuration;
                spring.fromValue = fromVal;
                spring.toValue = toVal;
                [layer addAnimation:spring forKey:key];
            };
            addSpring(_fade, @"bounds", @"sgr_maskBounds", [NSValue valueWithCGRect:fromWrapBounds], [NSValue valueWithCGRect:wrapBounds]);
            if (fabs(fromWrapPos.x - targetPos.x) > 0.5 || fabs(fromWrapPos.y - targetPos.y) > 0.5) {
                addSpring(_fade, @"position", @"sgr_maskPos", [NSValue valueWithCGPoint:fromWrapPos], [NSValue valueWithCGPoint:targetPos]);
            }
            if (!CGRectEqualToRect(fromMidBounds, midLayer.bounds)) {
                addSpring(midLayer, @"bounds", @"sgr_fadeMidBounds", [NSValue valueWithCGRect:fromMidBounds], [NSValue valueWithCGRect:midLayer.bounds]);
            }
            if (fabs(fromMidPos.x - midLayer.position.x) > 0.5 || fabs(fromMidPos.y - midLayer.position.y) > 0.5) {
                addSpring(midLayer, @"position", @"sgr_fadeMidPos", [NSValue valueWithCGPoint:fromMidPos], [NSValue valueWithCGPoint:midLayer.position]);
            }
            if (!CGRectEqualToRect(fromBotBounds, botGrad.bounds)) {
                addSpring(botGrad, @"bounds", @"sgr_fadeBotBounds", [NSValue valueWithCGRect:fromBotBounds], [NSValue valueWithCGRect:botGrad.bounds]);
            }
            if (fabs(fromBotPos.x - botGrad.position.x) > 0.5 || fabs(fromBotPos.y - botGrad.position.y) > 0.5) {
                addSpring(botGrad, @"position", @"sgr_fadeBotPos", [NSValue valueWithCGPoint:fromBotPos], [NSValue valueWithCGPoint:botGrad.position]);
            }
        }
    }
    BOOL controlsBusy = SGRPlayerQueueControlsHidden();
    BOOL keepTallList = controlsBusy && listFrame.size.height < _list.frame.size.height && fabs(listFrame.size.width - _list.frame.size.width) < 0.5;
    if (!keepTallList && !CGRectEqualToRect(_list.frame, listFrame)) {
        if ((controlsBusy && listFrame.size.height > _list.frame.size.height)
            || (_needsLayoutAfterDrag && listFrame.size.height < _list.frame.size.height)) {
            [UIView performWithoutAnimation:^{
                _list.frame = listFrame;
                [_list layoutIfNeeded];
            }];
        } else {
            _list.frame = listFrame;
        }
    }
    if (_dragHidMask) [self updateEdgeFeatherMasks];
    if (insetsChanged) {
        if (_list.hasInteractiveMovement) {
            _needsSettleAfterDrag = YES;
        } else {
            _leadInset = leadInset;
            _trailInset = trailInset;
            [self configurePlayedHeader:_historyHeader];
            __weak SGRQueueView *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                SGRQueueView *view = weakSelf;
                if (!view || view->_list.isDragging || view->_list.isDecelerating || view->_list.hasActiveDrag || view->_list.hasInteractiveMovement) return;
                [view->_list reloadData];
                [view updateHistoryHeaderAndClipping];
            });
        }
    }
    _empty.font = SGRFont(UIFontTextStyleBody, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    _empty.frame = CGRectInset(bounds, _margin, 0);
    [self layoutEditToolbar];
    if (!_list.hasInteractiveMovement && !animFade && !controlsBusy) {
        if (_needsLayoutAfterDrag) {
            _needsLayoutAfterDrag = NO;
            [UIView performWithoutAnimation:^{
                [_list.collectionViewLayout invalidateLayout];
            }];
        }
        [self settle];
    } else {
        if (_list.hasInteractiveMovement) _needsSettleAfterDrag = YES;
        _placing = NO;
        [self updateHistoryHeaderAndClipping];
    }
}

- (void)setMargin:(CGFloat)margin {
    if (_margin == margin) return;
    _margin = margin;
    [self configurePlayedHeader:_historyHeader];
    [_list reloadData];
    [self updateHistoryHeaderAndClipping];
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous {
    [super traitCollectionDidChange:previous];
    if (!previous) return;
    BOOL sizeChanged = ![previous.preferredContentSizeCategory isEqualToString:self.traitCollection.preferredContentSizeCategory];
    BOOL weightChanged = previous.legibilityWeight != self.traitCollection.legibilityWeight;
    BOOL dirChanged = previous.layoutDirection != self.traitCollection.layoutDirection;
    if (!sizeChanged && !weightChanged && !dirChanged) return;
    BOOL prevLarge = UIContentSizeCategoryIsAccessibilityCategory(previous.preferredContentSizeCategory);
    BOOL currLarge = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    [self configurePlayedHeader:_historyHeader];
    [_list.collectionViewLayout invalidateLayout];
    if (prevLarge != currLarge || dirChanged) [_list reloadData];
    [self setNeedsLayout];
}

// Listens to Spotify only while on screen, or until the edits made there are in its queue.
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        if (_list.hasInteractiveMovement) [_list cancelInteractiveMovement];
        SGRPlayerSetQueueControlsHidden(NO, NO);
        [self restoreListMask];
        if (_editor.busy) _held = self;
        else [self unobserve];
        return;
    }
    _held = nil;
    [self setNeedsLayout];
    if (!_observed) {
        id<SGRQueuePlayer> player = SGPlayer();
        _observed = player;
        [player addPlayerQueueObserver:self];
        SGAddPlayerStateObserver(self);
        SGAddAutoplayObserver(self);
    }
    if (!_djObserver) {
        __weak SGRQueueView *weakSelf = self;
        _djObserver = [NSNotificationCenter.defaultCenter addObserverForName:SGDJQueueDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            void (^update)(void) = ^{
                SGRQueueView *view = weakSelf;
                if (!view || !view.window) return;
                if (SGDJQueueEnabledForState(SGPlayerState())) [view showDJ];
                else if (view->_djMode) { view->_djMode = NO; view->_djUpcoming = nil; [view->_editor reload]; }
            };
            if (NSThread.isMainThread) update();
            else dispatch_async(dispatch_get_main_queue(), update);
        }];
    }
    if (SGDJQueueEnabledForState(SGPlayerState())) {
        [self showDJ];
        [_editor reload];
    } else {
        _djMode = NO;
        _djUpcoming = nil;
        [_editor reload];
    }
}

- (void)unobserve {
    [_observed removePlayerQueueObserver:self];
    _observed = nil;
    if (_djObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_djObserver];
        _djObserver = nil;
    }
    SGRemoveAutoplayObserver(self);
    // Not in the middle of the editor's own work.
    if (_held) dispatch_async(dispatch_get_main_queue(), ^{ if (!self.window) self->_held = nil; });
}

- (void)dealloc {
    if (SGRPlayerQueueControlsHidden()) SGRPlayerSetQueueControlsHidden(NO, NO);
    [self clearEdgeFeatherMasks];
    [_observed removePlayerQueueObserver:self];
    if (_djObserver) [NSNotificationCenter.defaultCenter removeObserver:_djObserver];
}

#pragma mark Spotify

- (void)player:(id)player queueDidChange:(SPTPlayerQueueImplementation *)queue {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_observed || ![queue respondsToSelector:@selector(nextTracks)]) return;
        if (!self->_djMode) self->_played = queue.prevTracks ?: @[];
        [self->_editor queueIs:queue.nextTracks ?: @[]];
    });
}

- (void)readQueue:(void (^)(id, NSArray<SPTPlayerTrack *> *))done {
    [(id<SGRQueuePlayer>)SGPlayer() getQueueWithCallback:^(SPTPlayerQueueImplementation *queue) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self->_djMode) self->_played = queue.prevTracks ?: @[];
            // One of an earlier song is shown and not written to: Spotify's next report is on its way. Nor is a Jam's or
            // the DJ's that began since.
            NSString *playing = SGPlayerState().track.UID;
            done(playing && [queue.track.UID isEqualToString:playing] && SGRPlayerQueueFits() ? queue : nil, queue.nextTracks ?: @[]);
        });
    }];
}

// Match Spotify Queue_ViewImpl so core and Connect accept queue mutations on restricted contexts.
static id SGRSendQueueUpdate(id<SGRQueuePlayer> player, SPTPlayerQueueImplementation *edited) {
    Class optionsClass = NSClassFromString(@"SPTCommandOptions");
    id options = optionsClass ? [optionsClass new] : nil;
    SEL setOverride = NSSelectorFromString(@"setOverrideRestrictions:");
    if (options && [options respondsToSelector:setOverride])
        ((void (*)(id, SEL, BOOL))objc_msgSend)(options, setOverride, YES);
    SEL setQueueOptLog = NSSelectorFromString(@"setQueue:options:loggingParams:");
    if ([player respondsToSelector:setQueueOptLog])
        return ((id (*)(id, SEL, id, id, id))objc_msgSend)(player, setQueueOptLog, edited, options, nil);
    SEL setQueueOpt = NSSelectorFromString(@"setQueue:options:");
    if ([player respondsToSelector:setQueueOpt])
        return ((id (*)(id, SEL, id, id))objc_msgSend)(player, setQueueOpt, edited, options);
    return [player setQueue:edited];
}

- (void)write:(NSArray<SPTPlayerTrack *> *)next in:(SPTPlayerQueueImplementation *)queue done:(void (^)(BOOL))done {
    SPTPlayerQueueImplementation *edited = [queue copy];
    edited.nextTracks = next;
    SGLog(@"redesign queue: from %lu to %lu songs", (unsigned long)queue.nextTracks.count, (unsigned long)next.count);
    id task = SGRSendQueueUpdate(SGPlayer(), edited);
    if (!task) {
        SGLog(@"redesign queue: Spotify returned no task for setQueue");
        done(NO);
        return;
    }
    if (![task respondsToSelector:@selector(addCallback:)] || ![task respondsToSelector:@selector(addErrorCallback:)]) {
        done(YES);
        return;
    }
    [(SPTask *)task addCallback:^(id value) { dispatch_async(dispatch_get_main_queue(), ^{ done(YES); }); }];
    [(SPTask *)task addErrorCallback:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGLog(@"redesign queue: Spotify refused the change: %@", SGErrorCode(error));
            done(NO);
        });
    }];
}

- (void)add:(SPTPlayerTrack *)track done:(void (^)(BOOL))done {
    SPTask *task = [(id<SGRQueuePlayer>)SGPlayer() addToQueue:track];
    [task addCallback:^(id value) { dispatch_async(dispatch_get_main_queue(), ^{ done(YES); }); }];
    [task addErrorCallback:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGLog(@"redesign queue: Spotify did not add a song: %@", SGErrorCode(error));
            done(NO);
        });
    }];
}

- (void)after:(double)seconds do:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

// Whether the server knows more of a song or an episode than the queue has: Spotify gives those far down it as an address alone.
static BOOL lacks(SPTPlayerTrack *track) {
    NSString *address = SGURIString(track.URI);
    return !track.trackTitle.length && ([address hasPrefix:@"spotify:track:"] || isEpisode(address));
}

// The songs and episodes without a name from `path` on, together, each asked for once while the list is open.
- (void)nameFrom:(NSIndexPath *)path {
    _asking = NO;
    NSMutableArray<NSString *> *addresses = [NSMutableArray array];
    NSArray<NSString *> *all = _source.snapshot.itemIdentifiers;
    NSUInteger from = [all indexOfObject:[_source itemIdentifierForIndexPath:path] ?: @""];
    for (NSUInteger i = from; i < all.count && addresses.count < kAskedAtOnce; i++) {
        NSString *address = SGURIString(_tracks[all[i]].URI);
        if (!lacks(_tracks[all[i]]) || [_asked containsObject:address]) continue;
        [_asked addObject:address];
        [addresses addObject:address];
    }
    NSIndexSet *episodes = [addresses indexesOfObjectsPassingTest:^BOOL(NSString *address, NSUInteger i, BOOL *stop) { return isEpisode(address); }];
    [self name:[addresses objectsAtIndexes:episodes] as:SGMetadataEpisode];
    [addresses removeObjectsAtIndexes:episodes];
    [self name:addresses as:SGMetadataTrack];
}

- (void)name:(NSArray<NSString *> *)addresses as:(uint64_t)wanted {
    if (!addresses.count) return;
    __weak SGRQueueView *weakSelf = self;
    NSArray<NSNumber *> *kinds = wanted == SGMetadataEpisode ? @[@(SGMetadataEpisode), @(SGMetadataConsumptionExperience)] : @[@(wanted)];
    SGSpotifyMetadata(SGMetadataRequest(addresses, kinds), ^(NSData *data, NSInteger status, NSError *error) {
        NSMutableDictionary<NSString *, SGRQueueSong *> *songs = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *explicitEpisodes = wanted == SGMetadataEpisode ? [NSMutableSet set] : nil;
        SGMetadataEach(data, ^(NSString *uri, uint64_t kind, NSArray<SGPBField *> *message) {
            if (kind == wanted) songs[uri] = kind == SGMetadataEpisode ? episodeIn(message) : songIn(message);
            else if (explicitEpisodes && kind == SGMetadataConsumptionExperience && consumptionExperienceIsExplicit(message)) [explicitEpisodes addObject:uri];
        });
        for (NSString *uri in explicitEpisodes) {
            SGRQueueSong *song = songs[uri];
            if (song) {
                song.explicitFlag = YES;
            } else {
                SGRQueueSong *stub = [SGRQueueSong new];
                stub.explicitFlag = YES;
                songs[uri] = stub;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            SGRQueueView *view = weakSelf;
            if (!view) return;
            if (wanted == SGMetadataEpisode && (error || status == 0 || status >= 500)) {
                for (NSString *uri in addresses) [view->_extendedAsked removeObject:uri];
            }
            if (!songs.count) SGLog(@"redesign queue: %lu songs not named, status %ld", (unsigned long)addresses.count, (long)status);
            [songs enumerateKeysAndObjectsUsingBlock:^(NSString *uri, SGRQueueSong *incoming, BOOL *stop) {
                SGRQueueSong *existing = view->_songs[uri];
                if (existing.explicitFlag) incoming.explicitFlag = YES;
                if (existing && !incoming.extended && (existing.extended || (!incoming.title.length && !incoming.artist.length && !incoming.cover))) {
                    if (incoming.explicitFlag) existing.explicitFlag = YES;
                } else {
                    view->_songs[uri] = incoming;
                }
            }];
            SGRQueuePreviewViewController *card = view->_previewCard;
            if (card) {
                if (view->_previewAddress && songs[view->_previewAddress]) {
                    SGRQueueSong *updated = view->_songs[view->_previewAddress];
                    if (updated) [card applyExtendedSong:updated];
                }
            } else {
                view->_previewAddress = nil;
            }
            [view again:nil];
        });
    });
}

#pragma mark the listener

- (void)collectionView:(UICollectionView *)list willDisplayCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)path {
    [self updateHistoryHeaderAndClipping];
    if (_dragHidMask) [self updateEdgeFeatherMaskForView:cell];
    NSString *identifier = [_source itemIdentifierForIndexPath:path], *address = SGURIString(_tracks[identifier ?: @""].URI);
    if (_asking || !lacks(_tracks[identifier ?: @""]) || [_asked containsObject:address]) return;
    _asking = YES;   // the rows that come up with this one are asked for with it
    dispatch_async(dispatch_get_main_queue(), ^{ [self nameFrom:path]; });
}

- (void)collectionView:(UICollectionView *)list willDisplaySupplementaryView:(UICollectionReusableView *)view
      forElementOfKind:(NSString *)elementKind atIndexPath:(NSIndexPath *)indexPath {
    BOOL played = NO;
    if ([elementKind isEqualToString:UICollectionElementKindSectionHeader]) {
        NSArray<NSNumber *> *sections = _source.snapshot.sectionIdentifiers;
        played = indexPath.section >= 0 && indexPath.section < (NSInteger)sections.count && sections[indexPath.section].integerValue == kPlayed;
        view.alpha = played ? 0.0 : 1.0;
        view.accessibilityElementsHidden = played;
        view.userInteractionEnabled = !played;
    }
    if (_dragHidMask && !played) [self updateEdgeFeatherMaskForView:view];
}

// By a finger, VoiceOver, or a row held at the edge. UIKit moves the list as well, when a row or a heading turns out
// taller than it had guessed.
- (void)collectionView:(UICollectionView *)list didEndDisplayingCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)path {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    clearHistoryClip(cell);
    [CATransaction commit];
    if (!_dragHidMask && !_maskedEdgeViews.count) return;
    clearEdgeFeatherMaskOnView(cell);
    [_maskedEdgeViews removeObject:cell];
}

- (void)collectionView:(UICollectionView *)list didEndDisplayingSupplementaryView:(UICollectionReusableView *)view
      forElementOfKind:(NSString *)elementKind atIndexPath:(NSIndexPath *)indexPath {
    if (!_dragHidMask && !_maskedEdgeViews.count) return;
    clearEdgeFeatherMaskOnView(view);
    [_maskedEdgeViews removeObject:view];
}

- (BOOL)scrollViewShouldScrollToTop:(UIScrollView *)scroll {
    scroll.decelerationRate = UIScrollViewDecelerationRateNormal;
    CGFloat targetY = ([self hasPlayedSection] && scroll.contentOffset.y >= _next - kQueuePosEps) ? _next : 0.0;
    if (fabs(scroll.contentOffset.y - targetY) > kQueuePosEps) {
        [scroll setContentOffset:CGPointMake(0.0, targetY) animated:YES];
    } else {
        [self finishScrollDecelerationForScrollView:scroll];
    }
    return NO;
}

- (void)scrollViewDidScroll:(UIScrollView *)scroll {
    [self updateHistoryHeaderAndClipping];
    if (_dragHidMask) [self updateEdgeFeatherMasks];
    if (_placing || SGRPlayerQueueControlsHidden()) return;
    if (_list.hasInteractiveMovement) {
        _needsSettleAfterDrag = YES;
        return;
    }
    if ([self hasPlayedSection] && _next > kQueuePosEps && (scroll.isDragging || scroll.isDecelerating)) {
        SGRQueueHistoryMetrics metrics = SGRMakeHistoryMetrics(_next, self.bounds.size.height);
        CGFloat delta = SGRQueuePosGreaterOrEqual(_initialDraggingOffset.y, metrics.boundaryY)
            ? (metrics.boundaryY - scroll.contentOffset.y)
            : (scroll.contentOffset.y - metrics.historyAnchor);
        if (delta >= metrics.snapThreshold) {
            if (_shouldPlayHapticFeedback) {
                SGPlayFeedback(SGFeedbackRelease);
                _shouldPlayHapticFeedback = NO;
            }
        } else if (!_shouldPlayHapticFeedback) {
            _shouldPlayHapticFeedback = YES;
        }
    }
    if (scroll.isTracking || scroll.isDecelerating || fabs(scroll.contentSize.height - _height) < 0.5) { _scrolled = YES; return; }
    _height = scroll.contentSize.height;
    [self setNeedsLayout];
}

- (void)finishScrollDecelerationForScrollView:(UIScrollView *)scroll {
    scroll.decelerationRate = UIScrollViewDecelerationRateNormal;
    _shouldPlayHapticFeedback = NO;
    if (!_placing && !_list.hasInteractiveMovement) _scrolled = !SGRQueuePosEqual(scroll.contentOffset.y, _next);
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scroll {
    [self finishScrollDecelerationForScrollView:scroll];
}

- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scroll {
    [self finishScrollDecelerationForScrollView:scroll];
}

- (void)scrollViewDidEndDragging:(UIScrollView *)scroll willDecelerate:(BOOL)decelerate {
    if (!decelerate) [self finishScrollDecelerationForScrollView:scroll];
}

- (void)scrollViewWillEndDragging:(UIScrollView *)scroll withVelocity:(CGPoint)velocity targetContentOffset:(inout CGPoint *)targetContentOffset {
    BOOL hasHistory = [self hasPlayedSection] && _next > kQueuePosEps;
    if (!hasHistory || _placing || _list.hasInteractiveMovement || SGRPlayerQueueControlsHidden()) {
        scroll.decelerationRate = UIScrollViewDecelerationRateNormal;
        return;
    }
    const CGPoint originalTarget = *targetContentOffset;
    const SGRQueueHistoryMetrics metrics = SGRMakeHistoryMetrics(_next, self.bounds.size.height);
    const CGFloat boundaryY = metrics.boundaryY;
    const CGFloat historyAnchor = metrics.historyAnchor;
    const CGFloat snapThreshold = metrics.snapThreshold;
    const CGFloat viewportH = metrics.viewportH;
    const CGFloat initY = _initialDraggingOffset.y;
    const CGFloat currY = scroll.contentOffset.y;
    const CGFloat velY = velocity.y;
    const CGFloat proposedY = targetContentOffset->y;
    const CGFloat headerH = [self playedHeaderHeight];

    // 1. Started at or below Up Next boundary, swiping down toward History
    if (SGRQueuePosGreaterOrEqual(initY, boundaryY) && velY < -kQueueVelEps) {
        if (SGRQueuePosLessOrEqual(currY, boundaryY)) {
            if (SGRQueuePosGreaterOrEqual(currY, historyAnchor) || historyAnchor <= kQueuePosEps) {
                targetContentOffset->y = historyAnchor;
            }
        } else if (!SGRQueuePosEqual(proposedY, boundaryY) && proposedY < boundaryY) {
            targetContentOffset->y = boundaryY;
        }
    }
    // 2. Started clearly inside History, swiping up toward Up Next
    else if (!SGRQueuePosEqual(initY, boundaryY) && initY <= boundaryY - headerH && velY > kQueueVelEps) {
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

    if (!SGRQueuePosEqual(targetContentOffset->x, originalTarget.x) ||
        !SGRQueuePosEqual(targetContentOffset->y, originalTarget.y)) {
        scroll.decelerationRate = UIScrollViewDecelerationRateFast;
    } else {
        scroll.decelerationRate = UIScrollViewDecelerationRateNormal;
    }
}

- (void)collectionView:(UICollectionView *)list didSelectItemAtIndexPath:(NSIndexPath *)path {
    [list deselectItemAtIndexPath:path animated:YES];
    if (_list.hasInteractiveMovement) return;
    [self closeSwipesExcept:nil];
    NSString *identifier = [_source itemIdentifierForIndexPath:path];
    SPTPlayerTrack *track = _tracks[identifier ?: @""];
    if (!track) return;
    if (_editMode) {
        if ([identifier hasPrefix:@"<"] || (_djMode && SGDJQueueIsCardRow(track))) return;
        BOOL selected = ![_selectedKeys containsObject:identifier];
        if (selected) [_selectedKeys addObject:identifier];
        else [_selectedKeys removeObject:identifier];
        SGPlayFeedback(SGFeedbackToggle);
        SGRQueueCell *cell = (SGRQueueCell *)[list cellForItemAtIndexPath:path];
        if ([cell isKindOfClass:SGRQueueCell.class]) [cell setSelectedForEdit:selected animated:YES];
        [self updateEditToolbarStateAnimated:YES];
        [self fillHeaderOf:[self editHeaderPart]];
        return;
    }
    SGPlayFeedback(SGFeedbackSkip);
    _scrolled = NO;
    if (![identifier hasPrefix:@"<"] && _djMode && SGDJQueueIsManagedTrack(track)) {
        SGDJQueueTapTrack(track);
        return;
    }
    id<SGRQueuePlayer> player = SGPlayer();
    if ([identifier hasPrefix:@"<"]) [player skipToPreviousTrackWithOptions:nil track:track];
    else [player skipToNextTrackWithOptions:nil track:track];
}

// A song stays in its own part (SGQueueEdit.h), and in DJ mode nothing moves above the Up next card pair.
- (NSIndexPath *)collectionView:(UICollectionView *)list targetIndexPathForMoveOfItemFromOriginalIndexPath:(NSIndexPath *)from
             atCurrentIndexPath:(NSIndexPath *)current toProposedIndexPath:(NSIndexPath *)proposed {
    NSIndexPath *clamped = proposed.section == from.section ? proposed
        : [NSIndexPath indexPathForItem:proposed.section < from.section ? 0 : MAX(0, [list numberOfItemsInSection:from.section] - 1) inSection:from.section];
    if (_djMode && [self partAt:from.section] == SGQueuePartComing) {
        NSInteger firstManaged = [self djFirstManagedIndex];
        NSInteger minIdx = [self djMinManagedIndex];
        if (firstManaged != NSNotFound && minIdx != NSNotFound && minIdx > firstManaged) {
            NSInteger minRow = MAX(0, minIdx - firstManaged);
            if (clamped.item < minRow) clamped = [NSIndexPath indexPathForItem:MIN(minRow, MAX(0, [list numberOfItemsInSection:from.section] - 1)) inSection:from.section];
        }
    }
    return clamped;
}

- (BOOL)djMoveKey:(NSString *)key after:(NSString *)afterKey {
    SPTPlayerTrack *moved = _tracks[key ?: @""];
    NSInteger from = [self djIndexOfTrack:moved];
    NSInteger minIdx = [self djMinManagedIndex];
    if (from == NSNotFound || minIdx == NSNotFound || !SGDJQueueIsManagedTrack(moved)) return NO;
    NSInteger afterIdx = afterKey ? [self djIndexOfTrack:_tracks[afterKey]] : NSNotFound;
    NSInteger to = afterIdx == NSNotFound ? minIdx : (from < afterIdx ? afterIdx : afterIdx + 1);
    if (to < minIdx) to = minIdx;
    return SGDJQueueMoveTrack(from, to);
}

- (void)dropped:(NSDiffableDataSourceTransaction *)transaction {
    // Of two neighbors that changed places it can name either, which comes to the same order.
    NSOrderedCollectionChange<NSString *> *moved = transaction.difference.insertions.firstObject;
    NSString *key = moved.object;
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *after = transaction.finalSnapshot;
    if (!key) return;
    NSArray<NSString *> *part = [after itemIdentifiersInSectionWithIdentifier:[after sectionIdentifierForSectionContainingItemIdentifier:key]];
    NSUInteger place = [part indexOfObject:key];
    NSString *afterKey = place ? part[place - 1] : nil;
    SGPlayFeedback(SGFeedbackRelease);
    // Not in the middle of UIKit's own change of the list.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (isDJManagedKey(key) || (self->_djMode && SGDJQueueIsManagedTrack(self->_tracks[key]))) {
            if (![self djMoveKey:key after:afterKey]) [self showDJ];
            return;
        }
        NSString *editorKey = [self editorKeyForKey:key];
        NSString *editorAfter = afterKey ? [self editorKeyForKey:afterKey] : nil;
        if (!editorKey || ![self->_editor move:editorKey after:editorAfter]) {
            if (self->_djMode) [self showDJ];
            else [self show];
        }
    });
}

// The rows of the part `key` is in, nil once it is gone.
- (NSArray<NSString *> *)partOf:(NSString *)key {
    if (!key) return nil;
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *now = _source.snapshot;
    if ([now indexOfItemIdentifier:key] == NSNotFound) return nil;
    return [now itemIdentifiersInSectionWithIdentifier:[now sectionIdentifierForSectionContainingItemIdentifier:key]];
}

- (BOOL)step:(NSString *)key by:(NSInteger)by {
    if (isDJManagedKey(key) || (_djMode && SGDJQueueIsManagedTrack(_tracks[key ?: @""]))) {
        NSInteger from = [self djIndexOfTrack:_tracks[key ?: @""]];
        NSInteger minIdx = [self djMinManagedIndex];
        if (from == NSNotFound || minIdx == NSNotFound) return NO;
        NSInteger to = from + by;
        if (to < minIdx || to >= (NSInteger)_djUpcoming.count) return NO;
        return SGDJQueueMoveTrack(from, to);
    }
    NSArray<NSString *> *part = [self partOf:key];
    if (!part) return NO;
    NSInteger place = [part indexOfObject:key], to = place + by;
    if (to < 0 || to >= (NSInteger)part.count) return NO;
    NSInteger before = by > 0 ? to : to - 1;
    NSString *editorKey = [self editorKeyForKey:key];
    NSString *editorAfter = before < 0 ? nil : [self editorKeyForKey:part[before]];
    return editorKey && [_editor move:editorKey after:editorAfter];
}

- (void)closeSwipesExcept:(SGRQueueCell *)keep {
    for (UICollectionViewCell *cell in _list.visibleCells) {
        if (cell != keep && [cell isKindOfClass:SGRQueueCell.class]) [(SGRQueueCell *)cell closeSwipeAnimated:YES];
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scroll {
    [self closeSwipesExcept:nil];
    scroll.decelerationRate = UIScrollViewDecelerationRateNormal;
    _initialDraggingOffset = scroll.contentOffset;
    if ([self hasPlayedSection] && _next > kQueuePosEps && !_list.hasInteractiveMovement && !SGRPlayerQueueControlsHidden()) {
        SGRQueueHistoryMetrics metrics = SGRMakeHistoryMetrics(_next, self.bounds.size.height);
        CGFloat initialDelta = SGRQueuePosGreaterOrEqual(_initialDraggingOffset.y, metrics.boundaryY)
            ? (metrics.boundaryY - _initialDraggingOffset.y)
            : (_initialDraggingOffset.y - metrics.historyAnchor);
        _shouldPlayHapticFeedback = (initialDelta < metrics.snapThreshold);
        SGPrepareFeedback(SGFeedbackRelease);
    } else {
        _shouldPlayHapticFeedback = NO;
    }
}

- (UISwipeActionsConfiguration *)swipeAt:(NSIndexPath *)path {
    if (_editMode || _list.hasInteractiveMovement) return [UISwipeActionsConfiguration configurationWithActions:@[]];
    NSString *key = [_source itemIdentifierForIndexPath:path];
    if (!key || [key hasPrefix:@"<"] || (_djMode && SGDJQueueIsCardRow(_tracks[key])))
        return [UISwipeActionsConfiguration configurationWithActions:@[]];
    __weak SGRQueueView *weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive
                                                                         title:nil
                                                                       handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
        SGRQueueView *queueView = weakSelf;
        if (!queueView) { done(NO); return; }
        [queueView remove:key];
        done(YES);
    }];
    remove.image = swipeRemoveImage();
    remove.accessibilityLabel = SGL(@"Remove");
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

#pragma mark a row's menu

static UIAction *item(NSString *title, NSString *symbol, dispatch_block_t then) {
    return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:symbol] identifier:nil handler:^(UIAction *action) { then(); }];
}

// The key by the time a choice is made of the song that has `key` now.
- (NSString *(^)(void))keyLater:(NSString *)key {
    NSString *resolved = [self editorKeyForKey:key];
    NSArray<SGQueueEntry *> *then = _editor.entries;
    __weak SGRQueueView *weakSelf = self;
    return ^NSString *{
        SGRQueueView *view = weakSelf;
        return view && resolved ? SGQueueKeyNow(then, resolved, view->_editor.entries) : nil;
    };
}

// What a row offers, in the menu's groups. Each acts on the song itself, wherever it is by then: the queue can change while the
// menu is up.
// A file on the phone has no page and no link.
- (NSArray<NSArray<UIAction *> *> *)menuFor:(NSString *)identifier {
    SPTPlayerTrack *track = _tracks[identifier];
    if (!track) return @[];
    NSString *address = SGURIString(track.URI);
    SGRQueueSong *found = _songs[address ?: @""];
    BOOL played = [identifier hasPrefix:@"<"], song = [address hasPrefix:@"spotify:track:"], episode = isEpisode(address);
    BOOL djManaged = _djMode && !played && SGDJQueueIsManagedTrack(track);
    if (djManaged && SGDJQueueIsCardRow(track)) return @[];
    __weak SGRQueueView *weakSelf = self;
    NSString *(^now)(void) = [self keyLater:identifier];
    NSMutableArray<UIAction *> *order = [NSMutableArray array], *places = [NSMutableArray array];
    if (played && (song || episode)) [order addObject:item(SGL(@"Add to Queue"), @"text.line.last.and.arrowtriangle.forward", ^{ [weakSelf add:address]; })];
    else if (djManaged && (song || episode)) [order addObject:item(SGL(@"Add to Queue"), @"text.line.last.and.arrowtriangle.forward", ^{ [weakSelf djQueueTrack:track]; })];
    if (!played) {
        BOOL canTop = ![[self partOf:identifier].firstObject isEqualToString:identifier];
        if (djManaged) {
            NSInteger idx = [self djIndexOfTrack:track];
            NSInteger minIdx = [self djMinManagedIndex];
            canTop = idx != NSNotFound && minIdx != NSNotFound && idx > minIdx;
        }
        if (canTop) [order addObject:item(SGL(@"Move to Top"), @"arrow.up.to.line", ^{ [weakSelf moveToTop:djManaged ? identifier : now()]; })];
    }
    NSString *album = SGURIString(track.metadata[@"album_uri"]) ?: found.albumURI, *artist = SGURIString(track.metadata[@"artist_uri"]) ?: found.artistURI;
    if (song && [album hasPrefix:@"spotify:album:"])
        [places addObject:item(SGL(@"Go to Album"), @"square.stack", ^{ SGOpenSpotifyURI([NSURL URLWithString:album]); })];
    if (song && [artist hasPrefix:@"spotify:artist:"])
        [places addObject:item(SGL(@"Go to Artist"), @"music.mic", ^{ SGOpenSpotifyURI([NSURL URLWithString:artist]); })];
    NSString *show = episode ? showOf(track) ?: found.showURI : nil;
    if (show) [places addObject:item(SGL(@"Go to Show"), @"square.stack", ^{ SGOpenSpotifyURI([NSURL URLWithString:show]); })];
    if (song || episode) [places addObject:item(SGL(@"Share"), @"square.and.arrow.up", ^{
        SGShareFile([NSURL URLWithString:[NSString stringWithFormat:@"https://open.spotify.com/%@/%@", song ? @"track" : @"episode", [address componentsSeparatedByString:@":"].lastObject]], nil);
    })];
    NSMutableArray<NSArray<UIAction *> *> *groups = [NSMutableArray array];
    if (order.count) [groups addObject:order];
    if (places.count) [groups addObject:places];
    if (!played) {
        UIAction *remove = item(SGL(@"Remove"), @"trash", ^{
            if (djManaged) { [weakSelf remove:identifier]; return; }
            NSString *key = now();
            if (key) [weakSelf remove:key];
        });
        remove.attributes = UIMenuElementAttributesDestructive;
        [groups addObject:@[remove]];
    }
    return groups;
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)list contextMenuConfigurationForItemsAtIndexPaths:(NSArray<NSIndexPath *> *)paths point:(CGPoint)point {
    if (_editMode || _list.hasInteractiveMovement) return nil;
    NSString *identifier = paths.count == 1 ? [_source itemIdentifierForIndexPath:paths[0]] : nil;
    NSMutableArray<UIMenu *> *groups = [NSMutableArray array];
    for (NSArray<UIAction *> *group in identifier ? [self menuFor:identifier] : @[])
        [groups addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:group]];
    if (!groups.count) return nil;
    UIContextMenuContentPreviewProvider preview = nil;
    if (SGEnabled(SGRKeyPlayerQueuePreviewCard)) {
        __weak SGRQueueView *weakSelf = self;
        preview = ^UIViewController *{ return [weakSelf previewFor:identifier]; };
    }
    return [UIContextMenuConfiguration configurationWithIdentifier:identifier previewProvider:preview
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) { return [UIMenu menuWithChildren:groups]; }];
}

- (NSString *)previewDestinationFor:(NSString *)identifier {
    SPTPlayerTrack *track = _tracks[identifier ?: @""];
    if (!track) return nil;
    NSString *address = SGURIString(track.URI);
    SGRQueueSong *song = _songs[address ?: @""];
    if (isEpisode(address)) return showOf(track) ?: song.showURI;
    NSString *album = SGURIString(track.metadata[@"album_uri"]) ?: song.albumURI;
    return [album hasPrefix:@"spotify:album:"] ? album : nil;
}

- (UIViewController *)previewFor:(NSString *)identifier {
    SPTPlayerTrack *track = _tracks[identifier ?: @""];
    if (!track) return nil;
    NSString *address = SGURIString(track.URI);
    SGRQueueSong *song = _songs[address ?: @""];
    BOOL episode = isEpisode(address);
    id rawShow = episode ? track.metadata[@"album_title"] : nil;
    NSString *by = track.artistName.length ? track.artistName : [rawShow isKindOfClass:NSString.class] ? rawShow : nil;
    SGRQueuePreviewViewController *card = [SGRQueuePreviewViewController new];
    card.episode = episode;
    card.titleText = track.trackTitle.length ? track.trackTitle : song.title;
    card.artistText = by.length ? by : song.artist;
    id rawAlbum = track.metadata[@"album_title"];
    card.albumText = [rawAlbum isKindOfClass:NSString.class] && [rawAlbum length] ? rawAlbum : song.album;
    card.episodeDescription = song.episodeDescription;
    card.publishDate = song.publishDate;
    card.explicitFlag = song.explicitFlag || trackIsExplicit(track);
    card.coverURL = [self coverOf:track];
    if (card.coverURL) {
        __weak SGRQueuePreviewViewController *weakCard = card;
        SGSongCover(card.coverURL, ^(UIImage *cover) { if (weakCard && cover) weakCard.coverImage = cover; });
    }
    _previewCard = card;
    _previewAddress = address;
    if (episode && address.length && !song.extended && ![_extendedAsked containsObject:address]) {
        [_extendedAsked addObject:address];
        [self name:@[address] as:SGMetadataEpisode];
    }
    return card;
}

- (void)collectionView:(UICollectionView *)list willPerformPreviewActionForMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
              animator:(id<UIContextMenuInteractionCommitAnimating>)animator {
    NSString *destination = [self previewDestinationFor:(NSString *)configuration.identifier];
    if (!destination) return;
    animator.preferredCommitStyle = UIContextMenuInteractionCommitStyleDismiss;
    [animator addCompletion:^{ SGOpenSpotifyURI([NSURL URLWithString:destination]); }];
}

// The row alone lifts: without this UIKit shrinks the whole width of the screen, and the cover leaves the others' edge.
- (UITargetedPreview *)lifted:(UIContextMenuConfiguration *)configuration {
    NSIndexPath *path = [_source indexPathForItemIdentifier:(NSString *)configuration.identifier];
    UICollectionViewCell *cell = path ? [_list cellForItemAtIndexPath:path] : nil;
    if (!cell.window) return nil;
    BOOL rightToLeft = cell.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    CGFloat lead = MAX(0, [self leadMargin] - 8), trail = 12 + _trailInset;
    CGRect pathRect = cell.bounds.size.width > lead + trail
        ? UIEdgeInsetsInsetRect(cell.bounds, UIEdgeInsetsMake(0, rightToLeft ? trail : lead, 0, rightToLeft ? lead : trail))
        : cell.bounds;
    UIPreviewParameters *look = [UIPreviewParameters new];
    look.visiblePath = [UIBezierPath bezierPathWithRoundedRect:pathRect cornerRadius:12];
    look.backgroundColor = UIColor.clearColor;
    return [[UITargetedPreview alloc] initWithView:cell parameters:look];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)list contextMenuConfiguration:(UIContextMenuConfiguration *)configuration highlightPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self lifted:configuration];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)list contextMenuConfiguration:(UIContextMenuConfiguration *)configuration dismissalPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self lifted:configuration];
}

// The menu takes the finger from the row, which UIKit can leave highlighted; also fade the preview face cleanly into the row.
- (void)collectionView:(UICollectionView *)list willEndContextMenuInteractionWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    for (UICollectionViewCell *cell in list.visibleCells) cell.highlighted = NO;
    SGRQueuePreviewViewController *card = _previewCard;
    _previewCard = nil;
    _previewAddress = nil;
    if (card && animator) {
        __weak SGRQueuePreviewViewController *weakCard = card;
        [animator addAnimations:^{ [weakCard prepareForDismissal]; }];
    }
}

- (void)moveToTop:(NSString *)key {
    if (isDJManagedKey(key) || (_djMode && SGDJQueueIsManagedTrack(_tracks[key ?: @""]))) {
        if ([self djMoveKey:key after:nil]) SGPlayFeedback(SGFeedbackRelease);
        return;
    }
    NSString *editorKey = [self editorKeyForKey:key];
    if (editorKey && [_editor move:editorKey after:nil]) SGPlayFeedback(SGFeedbackRelease);
}

- (void)djQueueTrack:(SPTPlayerTrack *)track {
    BOOL added = SGDJQueueQueueTrack(track, NO);
    if (added) SGPlayFeedback(SGFeedbackAdd);
    [SGAlbumQueueNotice showIn:nil title:added ? SGL(@"Added to Queue") : SGL(@"Could not add to the queue") detail:nil
                        symbol:added ? @"text.line.last.and.arrowtriangle.forward" : @"exclamationmark.circle"];
}

- (void)add:(NSString *)address {
    [self add:address notifySuccess:YES];
}

- (void)add:(NSString *)address notifySuccess:(BOOL)notifySuccess {
    SPTPlayerTrack *track = [NSClassFromString(@"SPTPlayerTrack") trackWithURI:[NSURL URLWithString:address] andUID:nil];
    [_editor add:track done:^(BOOL added) {
        if (added && !notifySuccess) return;
        if (added) SGPlayFeedback(SGFeedbackAdd);
        // The queue it went to can be out of sight, under the songs that played.
        [SGAlbumQueueNotice showIn:nil title:added ? SGL(@"Added to Queue") : SGL(@"Could not add to the queue") detail:nil
                            symbol:added ? @"text.line.last.and.arrowtriangle.forward" : @"exclamationmark.circle"];
    }];
}

- (void)remove:(NSString *)key {
    if (isDJManagedKey(key) || (_djMode && SGDJQueueIsManagedTrack(_tracks[key ?: @""]))) {
        SPTPlayerTrack *track = _tracks[key ?: @""];
        if (track) SGDJQueueHideTrack(track, @"removed from inline queue");
        return;
    }
    NSString *editorKey = [self editorKeyForKey:key];
    if (editorKey) [_editor remove:[NSSet setWithObject:editorKey]];
}

- (void)clear {
    [self clearPart:SGQueuePartQueued];
}

- (void)clearPart:(NSInteger)part {
    if (_djMode && part == SGQueuePartComing) {
        NSMutableArray<SPTPlayerTrack *> *djTracks = [NSMutableArray array];
        NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *snap = _source.snapshot;
        if ([snap indexOfSectionIdentifier:@(SGQueuePartComing)] != NSNotFound) {
            for (NSString *key in [snap itemIdentifiersInSectionWithIdentifier:@(SGQueuePartComing)]) {
                SPTPlayerTrack *track = _tracks[key];
                if (track && !SGDJQueueIsCardRow(track)) [djTracks addObject:track];
            }
        }
        if (!djTracks.count) return;
        __weak SGRQueueView *weakSelf = self;
        SGAskToErase(SGL(@"Clear Queue?"), nil, SGL(@"Clear Queue"), ^{
            SGRQueueView *view = weakSelf;
            if (!view) return;
            [view setEditMode:NO animated:YES];
            for (SPTPlayerTrack *track in djTracks) SGDJQueueHideTrack(track, @"cleared from inline queue");
        });
        return;
    }
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    if (_djMode && part == SGQueuePartQueued) {
        NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *snap = _source.snapshot;
        if ([snap indexOfSectionIdentifier:@(SGQueuePartQueued)] != NSNotFound) {
            for (NSString *key in [snap itemIdentifiersInSectionWithIdentifier:@(SGQueuePartQueued)]) {
                NSString *ek = [self editorKeyForKey:key];
                if (ek) [keys addObject:ek];
            }
        }
    } else {
        for (SGQueueEntry *entry in _editor.entries) if (entry.part == part) [keys addObject:entry.key];
    }
    if (!keys.count) return;
    __weak SGRQueueView *weakSelf = self;
    // Those counted now: a song queued while the question is up stays.
    NSString *detail = part == SGQueuePartQueued ? SGL(@"The songs you queued are removed. The album or playlist plays on.") : nil;
    SGAskToErase(SGL(@"Clear Queue?"), detail, SGL(@"Clear Queue"), ^{
        SGRQueueView *view = weakSelf;
        if (!view) return;
        [view setEditMode:NO animated:YES];
        [view->_editor remove:keys];
    });
}

@end
