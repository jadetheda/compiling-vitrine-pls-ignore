#import <objc/message.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Settings/SGPageStyle.h"
#import "Shared/AlbumQueue/AlbumQueue.h"
#import "Shared/Haptics/Haptics.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Player/Autoplay.h"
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
static const NSUInteger kAskedAtOnce = 50;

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
    if (SGPlayerVoice() || [context hasPrefix:@"spotify:internal:"] || [context isEqualToString:SGDJPlaylistURI]) return @"the DJ plays";
    // Spotify's DJ under another address, as DJQueueState.inc's isDJSession tells it.
    if ([context hasPrefix:@"spotify:playlist:"] && state.track.metadata[@"segment"]) return @"the DJ plays";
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
    return [utc dateFromComponents:comps];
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
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        entities = [NSRegularExpression regularExpressionWithPattern:@"&(amp|lt|gt|quot|apos|nbsp|#x[0-9a-fA-F]+|#[0-9]+);" options:0 error:nil];
    });
    NSMutableString *mut = [text mutableCopy];
    NSArray<NSTextCheckingResult *> *matches = [entities matchesInString:mut options:0 range:NSMakeRange(0, mut.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        NSString *tok = [mut substringWithRange:[match rangeAtIndex:1]], *rep = nil;
        if ([tok isEqualToString:@"amp"]) rep = @"&";
        else if ([tok isEqualToString:@"lt"]) rep = @"<";
        else if ([tok isEqualToString:@"gt"]) rep = @">";
        else if ([tok isEqualToString:@"quot"]) rep = @"\"";
        else if ([tok isEqualToString:@"apos"]) rep = @"'";
        else if ([tok isEqualToString:@"nbsp"]) rep = @" ";
        else if ([tok hasPrefix:@"#"]) {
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
              || [text rangeOfString:@"\t"].location != NSNotFound || [text rangeOfString:@"  "].location != NSNotFound;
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

static const CGFloat kDragScrollZone = 64.0;
static const CGFloat kDragScrollMaxSpeed = 520.0;
static const CGFloat kDragSwapHysteresis = 8.0;
static const CGFloat kDragRubberMax = 18.0;

static CGFloat dragBoundedRubberBand(CGFloat over, CGFloat maxOffset) {
    if (over <= 0.0 || maxOffset <= 0.0) return 0.0;
    return maxOffset * (1.0 - exp(-over / (maxOffset * 1.4)));
}

// Suppresses implicit CoreAnimation frame/bounds actions on CABackdropLayer during creation and resizes.
@interface SGQueueNoActionsDelegate : NSObject <CALayerDelegate>
@end
@implementation SGQueueNoActionsDelegate
- (id<CAAction>)actionForLayer:(CALayer *)layer forKey:(NSString *)event { return (id<CAAction>)[NSNull null]; }
@end

@interface SGRQueueDragLinkProxy : NSObject
@property (nonatomic, weak) id target;
@property (nonatomic) SEL action;
@end
@implementation SGRQueueDragLinkProxy
- (void)tick:(CADisplayLink *)link {
    id t = _target;
    if (!t || !_action) { [link invalidate]; return; }
    ((void (*)(id, SEL, CADisplayLink *))objc_msgSend)(t, _action, link);
}
@end

// Exterior-only elevation shadow for a floating dragged row: sits strictly outside bounds so zero dark backing enters the clear blur.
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

// Live gaussian backdrop blur placed behind a floating dragged row (pure transparent blur without gray veil).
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
        BOOL clearGlass = [glass respondsToSelector:@selector(effectWithStyle:)];
        if (clearGlass) effect = [glass effectWithStyle:1];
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
- (void)layoutSubviews {
    [super layoutSubviews];
    if (_backdrop) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _backdrop.frame = self.bounds;
        [CATransaction commit];
    }
    _content.frame = self.bounds;
}
- (void)dealloc {
    _backdrop.delegate = nil;
}
@end

// Pan and 0.14s long-press recognizers that win immediately over the list scroll pan when grabbing the reorder handle.
@interface SGRQueueHandlePan : UIPanGestureRecognizer
@end
@implementation SGRQueueHandlePan
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
@end

@interface SGRQueueHandleLongPress : UILongPressGestureRecognizer
@end
@implementation SGRQueueHandleLongPress
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other { return NO; }
@end

// Reorder handle that initiates a live floating drag session (keeps UIKit's drag portal out of the way of CABackdropLayer).
@interface SGRQueueDragHandle : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^onGesture)(UIGestureRecognizer *gesture);
@end
@implementation SGRQueueDragHandle {
    UIImageView *_glyph;
    SGRQueueHandlePan *_pan;
    SGRQueueHandleLongPress *_longPress;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, 44, 48)])) return nil;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium];
    _glyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"line.3.horizontal" withConfiguration:cfg]];
    _glyph.contentMode = UIViewContentModeCenter;
    _glyph.tintColor = SGRTertiary();
    _glyph.userInteractionEnabled = NO;
    _glyph.accessibilityElementsHidden = YES;
    [self addSubview:_glyph];

    _pan = [[SGRQueueHandlePan alloc] initWithTarget:self action:@selector(handleDragGesture:)];
    _pan.delegate = self;
    [self addGestureRecognizer:_pan];

    _longPress = [[SGRQueueHandleLongPress alloc] initWithTarget:self action:@selector(handleDragGesture:)];
    _longPress.minimumPressDuration = 0.14;
    _longPress.allowableMovement = CGFLOAT_MAX;
    _longPress.delegate = self;
    [self addGestureRecognizer:_longPress];

    self.isAccessibilityElement = NO;
    return self;
}
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -8.0, -6.0), point);
}
// Swallow responder-chain touch propagation so grabbing the handle never paints the cell's white highlight box behind the blur.
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return (gestureRecognizer == _pan && otherGestureRecognizer == _longPress)
        || (gestureRecognizer == _longPress && otherGestureRecognizer == _pan);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    _glyph.frame = self.bounds;
}
- (void)handleDragGesture:(UIGestureRecognizer *)gesture {
    if (_onGesture) _onGesture(gesture);
}
@end

static const CGFloat kSwipeParkOffset = -80.0;        // measured Apple Music parked row shift (~79.3pt)
static const CGFloat kSwipeEdgeRight = 10.0;          // measured Apple Music resting pill trailing inset (~9.7pt)
static const CGFloat kSwipePillW = 60.0;              // measured Apple Music resting pill width (60.0pt)
static const CGFloat kSwipePillMaxH = 48.0;           // matches Apple Music 48pt pill height on 56pt rows
static const CGFloat kSwipeDeleteRevealStart = 34.0;  // pill scales/fades in symmetrically around its fixed center past 34pt
static const CGFloat kSwipeDeleteMinScale = 0.12;     // starting/ending uniform scale when hidden or emerging
static const CGFloat kSwipeDeleteIconInset = 20.0;    // leading icon center inside full-swipe pill (measured ~18.5-20pt)
static const CGFloat kSwipeCommitRatio = 0.45;        // Apple Music crosses full-swipe near 45% of row width
static const CGFloat kSwipeDeleteFlickOffset = -130.0;
static const CGFloat kSwipeDeleteFlickVelocity = -520.0;
static const CGFloat kSwipeShowOffset = 6.0;
static const CGFloat kQueueTriggerOffset = 68.0;
static const CGFloat kQueueFlickOffset = 26.0;
static const CGFloat kQueueFlickVelocity = 240.0;

// Apple Music iOS 26/27 dark-mode destructive pill red (#FF383D).
static UIColor *swipeDeleteRed(void) { return [UIColor colorWithRed:1.0 green:56.0 / 255.0 blue:61.0 / 255.0 alpha:1.0]; }
static UIColor *swipeQueueGreen(void) { return [UIColor colorWithRed:29.0 / 255.0 green:185.0 / 255.0 blue:84.0 / 255.0 alpha:1.0]; }

static CGFloat swipeRubberBand(CGFloat raw, CGFloat limit) {
    if (raw <= limit) return raw;
    CGFloat over = raw - limit;
    return limit + (over * 390.0 * 0.55) / (390.0 + 0.55 * over);
}

static CGFloat swipeSpringVelocity(CGFloat logicalVel, CGFloat delta) {
    if (fabs(delta) < 1.0) return 0.0;
    CGFloat v = logicalVel / delta;
    return MIN(10.0, MAX(-6.0, v));
}

static UIImage *swipeMinusImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Solid 18pt white circle with opaque red minus bar, avoiding SF Symbol cutout artifacts on iOS 26.
        UIGraphicsImageRendererFormat *fmt = UIGraphicsImageRendererFormat.defaultFormat;
        fmt.opaque = NO;
        fmt.scale = 0.0;
        UIImage *drawn = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(22, 22) format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 2, 18, 18)] fill];
            [swipeDeleteRed() setFill];
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(6.7, 10.1, 8.6, 1.8) cornerRadius:0.9] fill];
        }];
        image = [drawn imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    });
    return image;
}

static UIImage *swipeQueueImage(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.5 weight:UIImageSymbolWeightSemibold];
        image = [[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward" withConfiguration:cfg]
                 imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    });
    return image;
}

@interface SGRQueueCell : UICollectionViewListCell <UIGestureRecognizerDelegate>
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic) BOOL dragging;
@property (nonatomic) BOOL played;
@property (nonatomic) BOOL canQueue;
@property (nonatomic) BOOL customSwipeRow;
@property (nonatomic) BOOL largeText;
@property (nonatomic) CGFloat swipeMargin;
@property (nonatomic, readonly) BOOL swipeParked;
@property (nonatomic, readonly) BOOL swipeBusy;
// Made when VoiceOver asks: what a row offers changes with its place, and a move fills no row anew.
@property (nonatomic, copy) NSArray<UIAccessibilityCustomAction *> *(^actions)(void);
@property (nonatomic, copy) void (^willBeginSwipe)(SGRQueueCell *cell);
@property (nonatomic, copy) void (^onQueue)(SGRQueueCell *cell);
@property (nonatomic, copy) void (^onDelete)(SGRQueueCell *cell);
- (void)configureRowTitle:(NSString *)title subtitle:(NSString *)subtitle image:(UIImage *)image played:(BOOL)played large:(BOOL)large margin:(CGFloat)margin;
- (void)closeSwipeAnimated:(BOOL)animated;
@end
@implementation SGRQueueCell {
    UIPanGestureRecognizer *_swipePan;
    UIView *_deleteCapsule, *_queueCapsule;
    UIImageView *_deleteIcon, *_queueIcon;
    // Explicit foreground row container so cover, title, and subtitle always slide rigidly together during swipes.
    UIView *_rowContent;
    UIImageView *_rowCover;
    UILabel *_rowTitle, *_rowSubtitle;
    // Cached sibling accessory views (e.g. reorder handle) so 120Hz pan frames avoid subview/class string scans.
    NSArray<UIView *> *_accessoryCache;
    UIImpactFeedbackGenerator *_impact;
    CGFloat _swipeOffset, _panStartOffset, _panOriginX;
    NSUInteger _deleteAnimToken, _queueAnimToken;
    BOOL _queueArmed, _queueIconBouncing, _fullDelete, _deleteMorphing, _deleting, _committingQueue, _shifted;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.clipsToBounds = YES;
    _swipePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipe:)];
    _swipePan.delegate = self;
    [self addGestureRecognizer:_swipePan];
    return self;
}
- (BOOL)swipeBusy { return _deleting || _committingQueue || _swipeParked || _shifted; }
- (void)ensureRowContent {
    if (_rowContent) return;
    _rowContent = [UIView new];
    _rowContent.backgroundColor = UIColor.clearColor;
    _rowContent.userInteractionEnabled = NO;
    _rowContent.accessibilityElementsHidden = YES;

    _rowCover = [UIImageView new];
    _rowCover.contentMode = UIViewContentModeScaleAspectFill;
    _rowCover.clipsToBounds = YES;
    _rowCover.layer.cornerRadius = SGRRadiusThumb;
    _rowCover.layer.cornerCurve = kCACornerCurveContinuous;
    [_rowContent addSubview:_rowCover];

    _rowTitle = [UILabel new];
    _rowTitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [_rowContent addSubview:_rowTitle];

    _rowSubtitle = [UILabel new];
    _rowSubtitle.lineBreakMode = NSLineBreakByTruncatingTail;
    [_rowContent addSubview:_rowSubtitle];

    [self addSubview:_rowContent];
}
- (void)configureRowTitle:(NSString *)title subtitle:(NSString *)subtitle image:(UIImage *)image played:(BOOL)played large:(BOOL)large margin:(CGFloat)margin {
    _customSwipeRow = YES;
    _played = played;
    _largeText = large;
    _swipeMargin = margin;
    [self ensureRowContent];
    self.contentView.alpha = 0;
    _rowContent.hidden = NO;
    _rowCover.hidden = large;
    _rowCover.image = large ? nil : image;
    _rowTitle.text = title;
    _rowTitle.font = SGRFont(UIFontTextStyleBody, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    _rowTitle.textColor = played ? SGRSecondary() : SGRPrimary();
    _rowTitle.numberOfLines = large ? 3 : 1;
    _rowSubtitle.text = subtitle;
    _rowSubtitle.font = SGRFont(UIFontTextStyleSubheadline, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    _rowSubtitle.textColor = SGRSecondary();
    _rowSubtitle.numberOfLines = large ? 2 : 1;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = subtitle.length ? [NSString stringWithFormat:@"%@, %@", title, subtitle] : title;
    [self setNeedsLayout];
}
- (void)setCustomSwipeRow:(BOOL)customSwipeRow {
    if (!customSwipeRow && !_customSwipeRow && !_shifted) return;
    _customSwipeRow = customSwipeRow;
    if (!customSwipeRow) {
        self.contentView.alpha = 1;
        self.isAccessibilityElement = NO;
        self.accessibilityLabel = nil;
        _deleteAnimToken++;
        _queueAnimToken++;
        _deleteMorphing = NO;
        _queueIconBouncing = NO;
        _swipeParked = NO;
        _fullDelete = NO;
        _queueArmed = NO;
        _swipeOffset = 0;
        _panOriginX = 0;
        _shifted = NO;
        _accessoryCache = nil;
        _rowContent.hidden = YES;
        _rowContent.transform = CGAffineTransformIdentity;
        [self setAccessoryTransform:CGAffineTransformIdentity];
        if (_deleteCapsule) {
            _deleteCapsule.hidden = YES;
            _deleteCapsule.alpha = 0;
            _queueCapsule.hidden = YES;
            _queueCapsule.alpha = 0;
        }
    }
}
- (void)ensureCapsules {
    if (_deleteCapsule) return;
    _deleteCapsule = [UIView new];
    _deleteCapsule.backgroundColor = swipeDeleteRed();
    _deleteCapsule.layer.cornerCurve = kCACornerCurveCircular;
    _deleteCapsule.clipsToBounds = YES;
    _deleteCapsule.alpha = 0;
    _deleteCapsule.hidden = YES;
    [_deleteCapsule addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapDeleteCapsule)]];
    _deleteIcon = [[UIImageView alloc] initWithImage:swipeMinusImage()];
    _deleteIcon.contentMode = UIViewContentModeCenter;
    _deleteIcon.frame = CGRectMake(0, 0, 22, 22);
    _deleteIcon.userInteractionEnabled = NO;
    _deleteIcon.accessibilityElementsHidden = YES;
    [_deleteCapsule addSubview:_deleteIcon];
    [self insertSubview:_deleteCapsule atIndex:0];

    _queueCapsule = [UIView new];
    _queueCapsule.backgroundColor = swipeQueueGreen();
    _queueCapsule.layer.cornerCurve = kCACornerCurveCircular;
    _queueCapsule.clipsToBounds = YES;
    _queueCapsule.alpha = 0;
    _queueCapsule.hidden = YES;
    [_queueCapsule addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tapQueueCapsule)]];
    _queueIcon = [[UIImageView alloc] initWithImage:swipeQueueImage()];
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
        if (sub == _rowContent || sub == self.contentView || sub == _deleteCapsule || sub == _queueCapsule ||
            sub == self.backgroundView || sub == self.selectedBackgroundView || SGClassEndsWith(sub.class, @"BackgroundView")) continue;
        if (!found) found = [NSMutableArray arrayWithCapacity:2];
        [found addObject:sub];
    }
    _accessoryCache = found;
}
- (void)setAccessoryTransform:(CGAffineTransform)shift {
    for (UIView *sub in _accessoryCache) sub.transform = shift;
}
- (CGFloat)fullDeleteLeadingInset {
    CGFloat margin = _swipeMargin > 1 ? _swipeMargin : 16.0;
    return MAX(kSwipeEdgeRight, margin - 8.0);
}
- (CGFloat)deleteMaxHeight {
    return MIN(kSwipePillMaxH, MAX(28.0, self.bounds.size.height - 8.0));
}
- (void)deleteFrame:(CGRect *)outFrame iconCenter:(CGPoint *)outIcon alpha:(CGFloat *)outAlpha pillScale:(CGFloat *)outPillScale iconScale:(CGFloat *)outScale forOffset:(CGFloat)dOff full:(BOOL)full {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, midY = h * 0.5;
    BOOL rtl = [self isRTL];
    CGFloat parkAbs = fabs(kSwipeParkOffset);
    CGFloat maxH = [self deleteMaxHeight];
    CGFloat fullLeft = [self fullDeleteLeadingInset];

    CGFloat capRight = w - kSwipeEdgeRight;
    CGFloat parkLeft = capRight - kSwipePillW;
    CGFloat capLeft, capH = maxH, alpha, pillScale, iconScale = 1.0;
    if (full) {
        capLeft = MIN(capRight - maxH, fullLeft);
        alpha = 1.0;
        pillScale = 1.0;
    } else if (dOff <= parkAbs) {
        // Keep the compact 60x48pt capsule pinned at (w - 40, midY) and scale/fade symmetrically in place, matching Apple Music.
        capLeft = parkLeft;
        CGFloat t = MIN(1.0, MAX(0.0, (dOff - kSwipeDeleteRevealStart) / (parkAbs - kSwipeDeleteRevealStart)));
        alpha = t;
        pillScale = MIN(1.0, kSwipeDeleteMinScale + 1.02 * t);
    } else {
        capLeft = MAX(fullLeft, parkLeft - (dOff - parkAbs));
        alpha = 1.0;
        pillScale = 1.0;
    }
    CGFloat capW = MAX(kSwipePillW, capRight - capLeft);
    capLeft = capRight - capW;
    CGFloat x = rtl ? (w - capLeft - capW) : capLeft;
    if (outFrame) *outFrame = CGRectMake(x, midY - capH * 0.5, capW, capH);
    if (outIcon) {
        CGFloat inset = MIN(capW * 0.5, kSwipeDeleteIconInset);
        CGFloat ix = full ? (rtl ? (capW - inset) : inset) : (capW * 0.5);
        *outIcon = CGPointMake(ix, capH * 0.5);
    }
    if (outAlpha) *outAlpha = alpha;
    if (outPillScale) *outPillScale = pillScale;
    if (outScale) *outScale = iconScale;
}
- (void)applyDeleteGeometry:(CGRect)frame iconCenter:(CGPoint)iconCenter alpha:(CGFloat)alpha pillScale:(CGFloat)pillScale iconScale:(CGFloat)iconScale applyIconScale:(BOOL)applyIconScale {
    _deleteCapsule.bounds = CGRectMake(0, 0, frame.size.width, frame.size.height);
    _deleteCapsule.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
    _deleteCapsule.layer.cornerRadius = frame.size.height * 0.5;
    _deleteCapsule.alpha = alpha;
    _deleteCapsule.transform = fabs(pillScale - 1.0) < 0.001 ? CGAffineTransformIdentity : CGAffineTransformMakeScale(pillScale, pillScale);
    _deleteIcon.center = iconCenter;
    if (applyIconScale) _deleteIcon.transform = fabs(iconScale - 1.0) < 0.001 ? CGAffineTransformIdentity : CGAffineTransformMakeScale(iconScale, iconScale);
}
- (void)applyDeleteRubberBandForRaw:(CGFloat)raw threshold:(CGFloat)threshold {
    // Keep the armed full-width pill subtly responsive to over-pull instead of freezing dead.
    CGFloat over = MAX(0.0, (-raw) - (-threshold));
    CGFloat pull = (over * 120.0 * 0.12) / (120.0 + 0.12 * over);
    CGFloat dx = [self isRTL] ? pull : -pull;
    _deleteCapsule.transform = fabs(dx) < 0.05 ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(dx, 0);
}
- (void)layoutRowContentSubviews {
    if (!_rowContent || !_customSwipeRow) return;
    CGFloat w = _rowContent.bounds.size.width, h = _rowContent.bounds.size.height;
    BOOL rtl = [self isRTL];

    CGFloat margin = _swipeMargin > 1 ? _swipeMargin : 16;
    CGFloat trailPad = _played ? margin : MAX(52.0, margin + 36.0); // leave space for the trailing reorder handle
    CGFloat textX = margin;
    if (!_largeText) {
        CGFloat coverY = round((h - kCover) * 0.5);
        CGRect coverRect = CGRectMake(margin, coverY, kCover, kCover);
        _rowCover.frame = rtl ? CGRectMake(w - CGRectGetMaxX(coverRect), coverRect.origin.y, coverRect.size.width, coverRect.size.height) : coverRect;
        textX = margin + kCover + 12.0;
    }
    CGFloat textW = MAX(40.0, w - trailPad - textX);
    CGFloat titleH = ceil([_rowTitle sizeThatFits:CGSizeMake(textW, CGFLOAT_MAX)].height);
    CGFloat subH = ceil([_rowSubtitle sizeThatFits:CGSizeMake(textW, CGFLOAT_MAX)].height);
    CGFloat totalH = titleH + 1.0 + subH;
    CGFloat y = round((h - totalH) * 0.5);
    CGRect tRect = CGRectMake(textX, y, textW, titleH);
    CGRect sRect = CGRectMake(textX, y + titleH + 1.0, textW, subH);
    _rowTitle.frame = rtl ? CGRectMake(w - CGRectGetMaxX(tRect), tRect.origin.y, tRect.size.width, tRect.size.height) : tRect;
    _rowSubtitle.frame = rtl ? CGRectMake(w - CGRectGetMaxX(sRect), sRect.origin.y, sRect.size.width, sRect.size.height) : sRect;
}
- (void)applyRowOffset:(CGFloat)logicalX {
    BOOL rtl = [self isRTL];
    CGFloat dx = rtl ? -logicalX : logicalX;
    // Translate _rowContent and cached sibling reorder handle strictly by transform so swipes never invalidate cell layout.
    CGAffineTransform shift = fabs(dx) < 0.01 ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(dx, 0);
    _rowContent.transform = shift;
    [self setAccessoryTransform:shift];
    _shifted = fabs(dx) >= 0.01;
}
- (void)layoutCapsules {
    if (!_deleteCapsule) return;
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, midY = h * 0.5;
    BOOL rtl = [self isRTL];
    CGFloat margin = _swipeMargin > 1 ? _swipeMargin : 16;

    // Leading Spotify-style queue capsule (positive swipeOffset).
    CGFloat qOff = _swipeOffset;
    if (qOff < kSwipeShowOffset) {
        _queueCapsule.alpha = 0;
        if (UIView.inheritedAnimationDuration <= 0) _queueCapsule.hidden = YES;
    } else {
        _queueCapsule.hidden = NO;
        CGFloat capLeft = 9.0, capRight = MIN(w - 9.0, margin + qOff - 8.0);
        CGFloat capW = MAX(18.0, capRight - capLeft);
        CGFloat t = MIN(1.0, MAX(0.0, (qOff - kSwipeShowOffset) / (kQueueTriggerOffset - kSwipeShowOffset)));
        CGFloat eased = 1.0 - (1.0 - t) * (1.0 - t);
        CGFloat capH = MIN(capW, MIN(MAX(28.0, h - 8.0), 18.0 + 30.0 * eased));
        CGFloat x = rtl ? (w - capLeft - capW) : capLeft;
        _queueCapsule.bounds = CGRectMake(0, 0, capW, capH);
        _queueCapsule.center = CGPointMake(x + capW * 0.5, midY);
        _queueCapsule.layer.cornerRadius = capH * 0.5;
        _queueCapsule.alpha = MIN(1.0, t * 1.45);
        _queueCapsule.backgroundColor = _queueArmed ? swipeQueueGreen()
            : [UIColor colorWithRed:(18.0 + 11.0 * eased) / 255.0 green:(96.0 + 89.0 * eased) / 255.0 blue:(48.0 + 36.0 * eased) / 255.0 alpha:1.0];
        _queueIcon.center = CGPointMake(capW * 0.5, capH * 0.5);
        if (!_queueArmed && !_queueIconBouncing) {
            CGFloat s = 0.55 + 0.45 * eased;
            _queueIcon.transform = CGAffineTransformMakeScale(s, s);
        }
    }

    // Trailing Apple Music-style remove capsule (negative swipeOffset).
    CGFloat dOff = -_swipeOffset;
    if (dOff < kSwipeShowOffset && !_fullDelete) {
        _deleteCapsule.alpha = 0;
        _deleteCapsule.transform = CGAffineTransformMakeScale(kSwipeDeleteMinScale, kSwipeDeleteMinScale);
        if (UIView.inheritedAnimationDuration <= 0) _deleteCapsule.hidden = YES;
    } else if (!_deleteMorphing) {
        _deleteCapsule.hidden = NO;
        CGRect df;
        CGPoint iconC;
        CGFloat alpha, pillScale, scale;
        [self deleteFrame:&df iconCenter:&iconC alpha:&alpha pillScale:&pillScale iconScale:&scale forOffset:dOff full:_fullDelete];
        _deleteCapsule.backgroundColor = swipeDeleteRed();
        [self applyDeleteGeometry:df iconCenter:iconC alpha:alpha pillScale:pillScale iconScale:scale applyIconScale:!_fullDelete];
    }
}
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if (gesture != _swipePan) return YES;
    if (!SGEnabled(SGRKeyPlayerQueueSwipeActions) || !_customSwipeRow || _deleting || _committingQueue) return NO;
    CGPoint vel = [_swipePan velocityInView:self];
    if (fabs(vel.x) <= fabs(vel.y) * 1.05) return NO;
    // Leave the reorder handle zone to the drag handle.
    if (!_played && !_swipeParked) {
        CGFloat locX = [_swipePan locationInView:self].x;
        CGFloat w = self.bounds.size.width;
        CGFloat handleZone = MAX(52.0, (_swipeMargin > 1 ? _swipeMargin : 16) + 36.0);
        if ([self isRTL] ? locX <= handleZone : locX >= w - handleZone) return NO;
    }
    CGFloat logicalVel = [self isRTL] ? -vel.x : vel.x;
    if (_played && !_swipeParked && logicalVel < 0) return NO;
    if (!_canQueue && !_swipeParked && logicalVel > 0) return NO;
    return YES;
}
- (void)handleSwipe:(UIPanGestureRecognizer *)pan {
    if (_deleting || _committingQueue) return;
    CGFloat w = MAX(320.0, self.bounds.size.width);
    CGFloat deleteThreshold = -(w * kSwipeCommitRatio);
    BOOL rtl = [self isRTL];
    __weak SGRQueueCell *weakSelf = self;
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            [self ensureCapsules];
            if (!_accessoryCache) [self rebuildAccessoryCache];
            self.highlighted = NO;
            if (_willBeginSwipe) _willBeginSwipe(self);
            _deleteAnimToken++;
            _queueAnimToken++;
            _deleteMorphing = NO;
            _queueIconBouncing = NO;
            _panStartOffset = _swipeOffset;
            _panOriginX = [pan translationInView:self].x;
            _fullDelete = NO;
            _queueArmed = NO;
            _impact = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
            [_impact prepare];
            _deleteCapsule.transform = CGAffineTransformIdentity;
            _deleteIcon.transform = CGAffineTransformIdentity;
            _queueCapsule.transform = CGAffineTransformIdentity;
            break;
        case UIGestureRecognizerStateChanged: {
            CGFloat dx = [pan translationInView:self].x - _panOriginX;
            CGFloat raw = _panStartOffset + (rtl ? -dx : dx);
            if (_played) raw = MAX(0, raw);
            if (!_canQueue) raw = MIN(0, raw);
            CGFloat prev = _swipeOffset;
            if ((prev < 0 && raw >= 0) || (prev > 0 && raw <= 0)) {
                _deleteAnimToken++;
                _queueAnimToken++;
                _fullDelete = NO;
                _deleteMorphing = NO;
                _queueArmed = NO;
                _queueIconBouncing = NO;
                _deleteCapsule.transform = CGAffineTransformIdentity;
                _deleteIcon.transform = CGAffineTransformIdentity;
                _queueIcon.transform = CGAffineTransformIdentity;
            }
            if (raw >= 0) {
                _fullDelete = NO;
                _deleteMorphing = NO;
                _swipeOffset = swipeRubberBand(raw, kQueueTriggerOffset);
                BOOL armed = raw >= kQueueTriggerOffset;
                if (armed != _queueArmed) {
                    _queueArmed = armed;
                    if (armed) {
                        [_impact impactOccurredWithIntensity:1.0];
                        [_impact prepare];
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
                                                 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:settleIcon completion:doneIcon];
                    }
                }
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                [self applyRowOffset:_swipeOffset];
                [self layoutCapsules];
                [CATransaction commit];
            } else {
                _queueArmed = NO;
                BOOL committed = raw <= deleteThreshold;
                _swipeOffset = MAX(-w, raw);
                if (committed != _fullDelete) {
                    _fullDelete = committed;
                    [_impact impactOccurredWithIntensity:committed ? 0.95 : 0.45];
                    [_impact prepare];
                    NSUInteger token = ++_deleteAnimToken;
                    _deleteMorphing = YES;
                    _deleteCapsule.hidden = NO;
                    _deleteCapsule.backgroundColor = swipeDeleteRed();
                    CGRect df;
                    CGPoint iconC;
                    CGFloat alpha, pillScale, scale;
                    [self deleteFrame:&df iconCenter:&iconC alpha:&alpha pillScale:&pillScale iconScale:&scale forOffset:-_swipeOffset full:committed];
                    if (committed) _deleteIcon.transform = CGAffineTransformMakeScale(1.18, 1.18);
                    void (^snap)(void) = ^{
                        SGRQueueCell *cell = weakSelf;
                        if (!cell || cell->_deleteAnimToken != token) return;
                        [cell applyRowOffset:committed ? (-w - 16.0) : cell->_swipeOffset];
                        [cell applyDeleteGeometry:df iconCenter:iconC alpha:alpha pillScale:pillScale iconScale:scale applyIconScale:YES];
                    };
                    void (^snapDone)(BOOL) = ^(BOOL finished) {
                        SGRQueueCell *cell = weakSelf;
                        if (cell && cell->_deleteAnimToken == token) cell->_deleteMorphing = NO;
                    };
                    if (SGRReduceMotion()) { snap(); snapDone(YES); }
                    else [UIView animateWithDuration:committed ? 0.30 : 0.22 delay:0
                              usingSpringWithDamping:committed ? 0.78 : 0.85 initialSpringVelocity:0.0
                                             options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                                          animations:snap completion:snapDone];
                } else {
                    // If user pulls swiftly back past park offset while disarming, hand control straight back to the finger.
                    if (_deleteMorphing && !_fullDelete && (-_swipeOffset) <= fabs(kSwipeParkOffset)) {
                        _deleteAnimToken++;
                        _deleteMorphing = NO;
                    }
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    if (_fullDelete) {
                        [self applyDeleteRubberBandForRaw:raw threshold:deleteThreshold];
                    } else {
                        [self applyRowOffset:_swipeOffset];
                        if (!_deleteMorphing) [self layoutCapsules];
                    }
                    [CATransaction commit];
                }
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            CGFloat vx = [pan velocityInView:self].x;
            CGFloat logicalVel = rtl ? -vx : vx;
            BOOL ended = pan.state == UIGestureRecognizerStateEnded;
            _impact = nil;
            if (_swipeOffset >= 0) {
                BOOL flick = ended && _swipeOffset >= kQueueFlickOffset && logicalVel >= kQueueFlickVelocity;
                if (ended && (_queueArmed || flick)) [self commitQueueWithHaptic:!_queueArmed velocity:logicalVel];
                else [self closeSwipeAnimated:YES velocity:logicalVel];
            } else {
                if (ended && (_fullDelete || (_swipeOffset < kSwipeDeleteFlickOffset && logicalVel < kSwipeDeleteFlickVelocity))) {
                    [self commitDeleteWithStretch:!_fullDelete velocity:logicalVel];
                } else if (ended && (_swipeOffset < -34.0 || logicalVel < -220.0)) {
                    [self parkAt:kSwipeParkOffset velocity:logicalVel];
                } else {
                    [self closeSwipeAnimated:YES velocity:logicalVel];
                }
            }
            break;
        }
        default: break;
    }
}
- (void)parkAt:(CGFloat)parkX velocity:(CGFloat)logicalVel {
    _deleteAnimToken++;
    _deleteMorphing = NO;
    _swipeParked = YES;
    _fullDelete = NO;
    CGFloat prev = _swipeOffset;
    _swipeOffset = parkX;
    CGFloat vel = swipeSpringVelocity(logicalVel, parkX - prev);
    __weak SGRQueueCell *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        [cell applyRowOffset:parkX];
        [cell layoutCapsules];
    };
    if (SGRReduceMotion()) apply();
    else [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:vel
                             options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:nil];
}
- (void)closeSwipeAnimated:(BOOL)animated {
    [self closeSwipeAnimated:animated velocity:0.0];
}
- (void)closeSwipeAnimated:(BOOL)animated velocity:(CGFloat)logicalVel {
    if (_deleting || _committingQueue || (!_shifted && !_swipeParked && fabs(_swipeOffset) < 0.5)) return;
    _deleteAnimToken++;
    _queueAnimToken++;
    _deleteMorphing = NO;
    _queueIconBouncing = NO;
    BOOL wasRight = _swipeOffset > 0;
    BOOL wasLeft = _swipeOffset < 0;
    CGFloat prev = _swipeOffset;
    _swipeParked = NO;
    _fullDelete = NO;
    _queueArmed = NO;
    _swipeOffset = 0;
    CGFloat vel = swipeSpringVelocity(logicalVel, -prev);
    __weak SGRQueueCell *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        [cell applyRowOffset:0];
        if (wasRight && cell->_queueCapsule) {
            BOOL rtl = [cell isRTL];
            CGFloat midY = cell.bounds.size.height * 0.5;
            cell->_queueCapsule.bounds = CGRectMake(0, 0, 18.0, 18.0);
            cell->_queueCapsule.center = CGPointMake(rtl ? cell.bounds.size.width - 18.0 : 18.0, midY);
            cell->_queueCapsule.layer.cornerRadius = 9.0;
            cell->_queueCapsule.alpha = 0;
            cell->_queueIcon.center = CGPointMake(9.0, 9.0);
            cell->_queueIcon.transform = CGAffineTransformMakeScale(0.55, 0.55);
        }
        if (wasLeft && cell->_deleteCapsule) {
            CGRect df;
            CGPoint iconC;
            CGFloat alpha, pillScale, scale;
            [cell deleteFrame:&df iconCenter:&iconC alpha:&alpha pillScale:&pillScale iconScale:&scale forOffset:0.0 full:NO];
            [cell applyDeleteGeometry:df iconCenter:iconC alpha:0.0 pillScale:kSwipeDeleteMinScale iconScale:1.0 applyIconScale:YES];
        }
    };
    void (^finish)(BOOL) = ^(BOOL finished) {
        SGRQueueCell *cell = weakSelf;
        if (!cell || cell->_swipeParked || cell->_deleting || cell->_committingQueue) return;
        if (fabs(cell->_swipeOffset) < 6.0) {
            cell->_deleteCapsule.hidden = YES;
            cell->_deleteCapsule.alpha = 0;
            cell->_deleteCapsule.transform = CGAffineTransformIdentity;
            cell->_deleteIcon.transform = CGAffineTransformIdentity;
            cell->_queueCapsule.hidden = YES;
            cell->_queueCapsule.alpha = 0;
            cell->_queueCapsule.transform = CGAffineTransformIdentity;
            cell->_queueIcon.transform = CGAffineTransformIdentity;
        }
    };
    if (animated && !SGRReduceMotion()) {
        [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:vel
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:finish];
    } else {
        apply();
        finish(YES);
    }
}
- (void)tapQueueCapsule {
    if (!_deleting && !_committingQueue) [self commitQueueWithHaptic:YES velocity:0.0];
}
- (void)tapDeleteCapsule {
    if (!_deleting && !_committingQueue) [self commitDeleteWithStretch:YES velocity:0.0];
}
- (void)commitQueueWithHaptic:(BOOL)needsHaptic velocity:(CGFloat)logicalVel {
    if (_deleting || _committingQueue) return;
    if (needsHaptic) [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    _queueAnimToken++;
    _queueIconBouncing = NO;
    _committingQueue = YES;
    _swipeParked = NO;
    _fullDelete = NO;
    _queueArmed = NO;
    _impact = nil;
    CGFloat prev = _swipeOffset;
    _swipeOffset = 0;
    if (_onQueue) _onQueue(self);
    CGFloat vel = swipeSpringVelocity(logicalVel, -prev);
    __weak SGRQueueCell *weakSelf = self;
    void (^apply)(void) = ^{
        SGRQueueCell *cell = weakSelf;
        if (!cell) return;
        [cell applyRowOffset:0];
        if (cell->_queueCapsule) {
            BOOL rtl = [cell isRTL];
            CGFloat midY = cell.bounds.size.height * 0.5;
            cell->_queueCapsule.bounds = CGRectMake(0, 0, 18.0, 18.0);
            cell->_queueCapsule.center = CGPointMake(rtl ? cell.bounds.size.width - 18.0 : 18.0, midY);
            cell->_queueCapsule.layer.cornerRadius = 9.0;
            cell->_queueCapsule.alpha = 0;
            cell->_queueIcon.center = CGPointMake(9.0, 9.0);
            cell->_queueIcon.transform = CGAffineTransformMakeScale(0.55, 0.55);
        }
    };
    void (^finish)(BOOL) = ^(BOOL finished) {
        SGRQueueCell *cell = weakSelf;
        if (!cell || !cell->_committingQueue) return;
        cell->_queueCapsule.hidden = YES;
        cell->_queueCapsule.alpha = 0;
        cell->_queueIcon.transform = CGAffineTransformIdentity;
        cell->_deleteCapsule.hidden = YES;
        cell->_committingQueue = NO;
    };
    if (SGRReduceMotion()) { apply(); finish(YES); }
    else [UIView animateWithDuration:0.34 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:vel
                             options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:finish];
}
- (void)commitDeleteWithStretch:(BOOL)needsStretch velocity:(CGFloat)logicalVel {
    if (_deleting) return;
    _deleteAnimToken++;
    _deleteMorphing = NO;
    _deleting = YES;
    _swipeParked = NO;
    _impact = nil;
    CGFloat w = self.bounds.size.width;
    CGFloat prev = _swipeOffset;
    __weak SGRQueueCell *weakSelf = self;
    if (needsStretch && !SGRReduceMotion()) {
        _fullDelete = YES;
        _swipeOffset = -w;
        CGRect df;
        CGPoint iconC;
        CGFloat alpha, pillScale, scale;
        [self deleteFrame:&df iconCenter:&iconC alpha:&alpha pillScale:&pillScale iconScale:&scale forOffset:w full:YES];
        CGFloat vel = swipeSpringVelocity(logicalVel, (-w - 16.0) - prev);
        [self ensureCapsules];
        _deleteCapsule.hidden = NO;
        _deleteCapsule.backgroundColor = swipeDeleteRed();
        [UIView animateWithDuration:0.24 delay:0 usingSpringWithDamping:0.88 initialSpringVelocity:vel
                            options:UIViewAnimationOptionBeginFromCurrentState animations:^{
            SGRQueueCell *cell = weakSelf;
            if (!cell) return;
            [cell applyRowOffset:-w - 16.0];
            [cell applyDeleteGeometry:df iconCenter:iconC alpha:1.0 pillScale:1.0 iconScale:1.0 applyIconScale:YES];
        } completion:^(BOOL finished) {
            SGRQueueCell *cell = weakSelf;
            if (cell && cell->_deleting && cell->_onDelete) cell->_onDelete(cell);
        }];
    } else if (_onDelete) {
        _onDelete(self);
    }
}
- (void)layoutSubviews {
    CGFloat offset = _fullDelete ? (-self.bounds.size.width - 16.0) : _swipeOffset;
    CGFloat dx = (_customSwipeRow && _rowContent) ? ([self isRTL] ? -offset : offset) : 0.0;
    CGAffineTransform shift = (_customSwipeRow && fabs(dx) >= 0.01) ? CGAffineTransformMakeTranslation(dx, 0) : CGAffineTransformIdentity;
    // Reset transforms around super layoutSubviews so UIKit never computes accessory frames under a non-identity transform.
    if (_rowContent) _rowContent.transform = CGAffineTransformIdentity;
    [self setAccessoryTransform:CGAffineTransformIdentity];
    [super layoutSubviews];
    if (_customSwipeRow && _rowContent) {
        [self rebuildAccessoryCache];
        _rowContent.bounds = self.bounds;
        _rowContent.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        [self layoutRowContentSubviews];
        _rowContent.transform = shift;
        [self setAccessoryTransform:shift];
        _shifted = !CGAffineTransformIsIdentity(shift);
    }
    if (_deleteCapsule && !_deleteMorphing && !_deleting && (_shifted || _swipeParked || fabs(_swipeOffset) >= kSwipeShowOffset)) [self layoutCapsules];
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.alpha = 1.0;
    self.transform = CGAffineTransformIdentity;
    if (_dragging) {
        _dragging = NO;
        [self setNeedsUpdateConfiguration];
    }
    _deleteAnimToken++;
    _queueAnimToken++;
    _deleteMorphing = NO;
    _queueIconBouncing = NO;
    _swipeParked = NO;
    _fullDelete = NO;
    _queueArmed = NO;
    _deleting = NO;
    _committingQueue = NO;
    _swipeOffset = 0;
    _panOriginX = 0;
    _impact = nil;
    _accessoryCache = nil;
    [_rowContent.layer removeAllAnimations];
    if (_shifted) [self applyRowOffset:0];
    if (_deleteCapsule) {
        [_deleteCapsule.layer removeAllAnimations];
        [_deleteIcon.layer removeAllAnimations];
        [_queueCapsule.layer removeAllAnimations];
        [_queueIcon.layer removeAllAnimations];
        _deleteCapsule.hidden = YES;
        _deleteCapsule.alpha = 0;
        _deleteCapsule.transform = CGAffineTransformIdentity;
        _deleteIcon.transform = CGAffineTransformIdentity;
        _queueCapsule.hidden = YES;
        _queueCapsule.alpha = 0;
        _queueCapsule.transform = CGAffineTransformIdentity;
        _queueIcon.transform = CGAffineTransformIdentity;
    }
}
- (NSArray<UIAccessibilityCustomAction *> *)accessibilityCustomActions { return self.actions(); }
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
@end
@implementation SGRQueueList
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
// On the title's line, whose margins are 12 and 6.
- (void)layoutSubviews {
    [super layoutSubviews];
    _control.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds) + 3);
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
    if (elapsed <= 0.0) return [podcastDateFormatter(NO) stringFromDate:date] ?: @"";
    if (elapsed < 60.0) return SGL(@"Just now");
    if (elapsed < 3600.0) return [NSString stringWithFormat:SGL(@"%ldm ago"), (long)floor(elapsed / 60.0)];
    if (elapsed < 86400.0) return [NSString stringWithFormat:SGL(@"%ldh ago"), (long)floor(elapsed / 3600.0)];
    if (elapsed < 604800.0) return [NSString stringWithFormat:SGL(@"%ldd ago"), (long)floor(elapsed / 86400.0)];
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

static CGRect mirrorRect(CGRect rect, CGFloat width, BOOL rtl) {
    return rtl ? CGRectMake(width - CGRectGetMaxX(rect), rect.origin.y, rect.size.width, rect.size.height) : rect;
}

static inline UIFont *previewSongTitleFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold]; });
    return f;
}
static inline UIFont *previewSongArtistFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:15.0 weight:UIFontWeightRegular]; });
    return f;
}
static inline UIFont *previewSongAlbumFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular]; });
    return f;
}
static inline UIFont *previewEpisodeMetaFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium]; });
    return f;
}
static inline UIFont *previewEpisodeTitleFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:16.0 weight:UIFontWeightRegular]; });
    return f;
}
static inline UIFont *previewEpisodeDescFont(void) {
    static UIFont *f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular]; });
    return f;
}

static inline CGFloat previewTextWidth(NSString *text, UIFont *font) {
    if (!text.length || !font) return 0.0;
    return ceil([text sizeWithAttributes:@{NSFontAttributeName: font}].width);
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

@interface SGRQueuePreviewViewController : UIViewController
@property (nonatomic, copy) NSString *titleText, *artistText, *albumText, *episodeDescription;
@property (nonatomic) NSDate *publishDate;
@property (nonatomic) BOOL episode, explicitFlag;
@property (nonatomic) NSURL *coverURL;
@property (nonatomic) UIImage *coverImage;
- (void)applyExtendedSong:(SGRQueueSong *)song;
@end

@implementation SGRQueuePreviewViewController {
    UIImageView *_art, *_explicit, *_chevron;
    CALayer *_rim, *_rimMask;
    CAGradientLayer *_rimGrad;
    UILabel *_meta, *_titleLabel, *_artistLabel, *_secondary;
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
    if (_rim && previous.displayScale != self.traitCollection.displayScale) [self applyArtworkBorder];
}

- (void)updateArtworkFrame:(CGRect)frame {
    _art.frame = frame;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _rim.frame = frame;
    [CATransaction commit];
    [self applyArtworkBorder];
}

#pragma mark - view setup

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
    [self.view addSubview:_art];

    // Subtle diagonal specular rim around the cover (matching 3bc26def), masked with a continuous-curve border so corners match _art exactly.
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
    [self.view.layer addSublayer:_rim];
}

- (void)setupLabelsAndAccessories {
    _titleLabel = [UILabel new];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.numberOfLines = 2;
    _titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    _titleLabel.userInteractionEnabled = NO;
    _titleLabel.accessibilityElementsHidden = YES;
    [self.view addSubview:_titleLabel];

    _secondary = [UILabel new];
    _secondary.numberOfLines = 2;
    _secondary.lineBreakMode = NSLineBreakByTruncatingTail;
    _secondary.userInteractionEnabled = NO;
    _secondary.accessibilityElementsHidden = YES;
    [self.view addSubview:_secondary];

    if (_episode) {
        _meta = [UILabel new];
        _meta.userInteractionEnabled = NO;
        _meta.accessibilityElementsHidden = YES;
        [self.view addSubview:_meta];

        _explicit = [[UIImageView alloc] initWithImage:explicitBadgeImage()];
        _explicit.contentMode = UIViewContentModeScaleAspectFit;
        _explicit.hidden = YES;
        _explicit.userInteractionEnabled = NO;
        _explicit.accessibilityElementsHidden = YES;
        [self.view addSubview:_explicit];
    } else {
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightRegular];
        UIImage *img = [[[UIImage systemImageNamed:@"chevron.forward" withConfiguration:cfg] imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate] imageFlippedForRightToLeftLayoutDirection];
        _chevron = [[UIImageView alloc] initWithImage:img];
        _chevron.tintColor = [UIColor colorWithWhite:1.0 alpha:0.30];
        _chevron.contentMode = UIViewContentModeCenter;
        _chevron.userInteractionEnabled = NO;
        _chevron.accessibilityElementsHidden = YES;
        [self.view addSubview:_chevron];

        _artistLabel = [UILabel new];
        _artistLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _artistLabel.userInteractionEnabled = NO;
        _artistLabel.accessibilityElementsHidden = YES;
        [self.view addSubview:_artistLabel];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = [UIColor colorWithRed:28.0 / 255.0 green:28.0 / 255.0 blue:30.0 / 255.0 alpha:1.0];
    self.view.layer.cornerRadius = 32;
    self.view.layer.cornerCurve = kCACornerCurveContinuous;
    self.view.clipsToBounds = YES;

    [self setupArtworkViews];
    [self setupLabelsAndAccessories];
    [self refreshAnimated:NO];
}

- (void)applyExtendedSong:(SGRQueueSong *)song {
    if (!song) return;
    if (song.title.length) _titleText = song.title;
    if (song.artist.length) _artistText = song.artist;
    if (song.album.length) _albumText = song.album;
    if (song.episodeDescription.length) _episodeDescription = song.episodeDescription;
    if (song.publishDate) _publishDate = song.publishDate;
    _explicitFlag = _explicitFlag || song.explicitFlag;
    if (!_coverImage && song.cover) {
        _coverURL = song.cover;
        __weak UIImageView *weakArt = _art;
        SGSongCover(song.cover, ^(UIImage *loaded) { if (weakArt && loaded) weakArt.image = loaded; });
    }
    if (self.isViewLoaded) [self refreshAnimated:!SGRReduceMotion()];
}

#pragma mark - layout & accessibility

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
    UIFont *metaFont = previewEpisodeMetaFont();
    UIFont *titleFont = previewEpisodeTitleFont();
    UIFont *descFont = previewEpisodeDescFont();

    NSString *metaText = (rel.length && _explicitFlag) ? [rel stringByAppendingString:@" ·"] : (rel ?: @"");
    CGFloat badgeSide = _explicitFlag ? 8.0 : 0.0, badgeGap = (rel.length && _explicitFlag) ? 4.5 : 0.0;
    CGFloat metaW = (metaText.length ? previewTextWidth(metaText, metaFont) : 0) + badgeGap + badgeSide;
    CGFloat widest = MAX(metaW, MAX(previewTextWidth(title, titleFont), desc.length ? previewTextWidth(desc, descFont) : 0));
    CGFloat cardW = MAX(240.0, MIN(maxCardW, ceil(textX + widest + hPad)));
    CGFloat textW = cardW - hPad - textX;

    CGFloat metaH = (rel.length || _explicitFlag) ? ceil(metaFont.lineHeight) : 0;
    CGFloat titleH = measuredTextHeight(title, titleFont, textW, 2);
    CGFloat descH = measuredTextHeight(desc, descFont, textW, 2);
    CGFloat gapMeta = metaH > 0 ? 2.0 : 0, gapDesc = descH > 0 ? 3.0 : 0;
    CGFloat totalH = metaH + gapMeta + titleH + gapDesc + descH;
    CGFloat cardH = MAX(artSide + vPad * 2.0, totalH + vPad * 2.0);
    self.preferredContentSize = CGSizeMake(cardW, cardH);

    void (^update)(void) = ^{
        [self updateArtworkFrame:mirrorRect(CGRectMake(hPad, round((cardH - artSide) * 0.5), artSide, artSide), cardW, rtl)];
        CGFloat y = round((cardH - totalH) * 0.5);
        if (metaH > 0) {
            CGFloat maxMetaW = MAX(0, textW - badgeGap - badgeSide);
            CGFloat shownMetaW = metaText.length ? MIN(maxMetaW, previewTextWidth(metaText, metaFont)) : 0;
            self->_meta.font = metaFont;
            self->_meta.textColor = muted;
            self->_meta.text = metaText;
            self->_meta.hidden = !metaText.length;
            self->_meta.frame = mirrorRect(CGRectMake(textX, y, shownMetaW, metaH), cardW, rtl);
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
        self->_titleLabel.text = title;
        self->_titleLabel.font = titleFont;
        self->_titleLabel.frame = mirrorRect(CGRectMake(textX, y, textW, titleH), cardW, rtl);
        y += titleH + gapDesc;
        self->_secondary.text = desc;
        self->_secondary.font = descFont;
        self->_secondary.textColor = muted;
        self->_secondary.hidden = descH <= 0;
        self->_secondary.frame = mirrorRect(CGRectMake(textX, y, textW, descH), cardW, rtl);
    };

    if (animated) [UIView transitionWithView:self.view duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction animations:update completion:nil];
    else update();

    NSMutableArray<NSString *> *spoken = [NSMutableArray array];
    if (rel.length) [spoken addObject:rel];
    if (title.length) [spoken addObject:title];
    if (_explicitFlag) [spoken addObject:SGL(@"Explicit")];
    if (desc.length) [spoken addObject:desc];
    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = [spoken componentsJoinedByString:@", "];
    self.view.accessibilityHint = SGL(@"Double tap to view episode");
    self.view.accessibilityTraits = UIAccessibilityTraitButton;
}

- (void)refreshSongAnimated:(BOOL)animated {
    CGFloat screenW = self.view.window.bounds.size.width ?: UIScreen.mainScreen.bounds.size.width;
    const CGFloat maxCardW = MIN(343.0, screenW - 32.0);
    const CGFloat artSide = 92.0, hPad = 16.0, vPad = 16.0, artGap = 16.0;
    const CGFloat textX = hPad + artSide + artGap;
    UIColor *muted = [UIColor colorWithWhite:1.0 alpha:0.60];
    NSString *title = _titleText.length ? _titleText : SGL(@"Track");
    BOOL rtl = self.view.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;

    UIFont *titleFont = previewSongTitleFont();
    UIFont *artistFont = previewSongArtistFont();
    UIFont *albumFont = previewSongAlbumFont();
    NSString *artist = _artistText ?: @"", *album = _albumText ?: @"";
    CGFloat widest = MAX(previewTextWidth(title, titleFont),
                         MAX(artist.length ? previewTextWidth(artist, artistFont) : 0,
                             album.length ? previewTextWidth(album, albumFont) : 0));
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
    self.preferredContentSize = CGSizeMake(cardW, cardH);

    [self updateArtworkFrame:mirrorRect(CGRectMake(hPad, round((cardH - artSide) * 0.5), artSide, artSide), cardW, rtl)];
    _chevron.frame = mirrorRect(CGRectMake(cardW - 13.0 - chevSize.width, round((cardH - chevSize.height) * 0.5), chevSize.width, chevSize.height), cardW, rtl);
    CGFloat y = round((cardH - totalH) * 0.5);
    _titleLabel.text = title;
    _titleLabel.font = titleFont;
    _titleLabel.frame = mirrorRect(CGRectMake(textX, y, textW, titleH), cardW, rtl);
    _artistLabel.hidden = artistH <= 0;
    if (artistH > 0) {
        _artistLabel.text = artist;
        _artistLabel.font = artistFont;
        _artistLabel.textColor = muted;
        _artistLabel.frame = mirrorRect(CGRectMake(textX, y + titleH + gap1, textW, artistH), cardW, rtl);
    }
    _secondary.hidden = albumH <= 0;
    if (albumH > 0) {
        _secondary.text = album;
        _secondary.font = albumFont;
        _secondary.textColor = muted;
        _secondary.frame = mirrorRect(CGRectMake(textX, y + titleH + gap1 + artistH + gap2, textW, albumH), cardW, rtl);
    }
    NSMutableArray<NSString *> *spoken = [NSMutableArray array];
    if (title.length) [spoken addObject:title];
    if (artist.length) [spoken addObject:artist];
    if (album.length) [spoken addObject:album];
    self.view.isAccessibilityElement = YES;
    self.view.accessibilityLabel = [spoken componentsJoinedByString:@", "];
    self.view.accessibilityHint = SGL(@"Double tap to view album");
    self.view.accessibilityTraits = UIAccessibilityTraitButton;
}

@end

@interface SGRQueueView () <SGQueueEditPlayer, SGPlayerStateObserver, SGAutoplayObserver, UICollectionViewDelegate>
@end

@implementation SGRQueueView {
    UIView *_listWrap;
    UICollectionView *_list;
    CAGradientLayer *_fade;
    UILabel *_empty;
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
    SGAutoplay _autoplay;                                     // Spotify's setting as it is shown, unavailable for an episode
    BOOL _autoplayWasOff;                                     // since the list opened: its heading stays under the finger
    __weak UISwitch *_switch;
    CGFloat _height;                                          // of all rows, as it was measured last
    CGFloat _next;                                            // where what comes begins, down the list
    // Floating live-blur drag state (when SGRKeyPlayerQueueDragBlur is on).
    __weak UIGestureRecognizer *_dragGesture;
    NSString *_dragKey;
    NSIndexPath *_dragFromPath;
    NSArray<NSString *> *_dragSectionKeys;
    NSInteger _dragTargetItem;
    UIView *_dragHost;
    __weak UIView *_settlingHost;
    SGRQueueDragShadowView *_dragShadow;
    SGRQueueDragBlurView *_dragBlur;
    CGFloat _dragTouchOffsetY;
    CGFloat _dragLastPointY;
    CGFloat _dragPrevSampleY;
    CFTimeInterval _dragPrevSampleTime;
    CGFloat _dragVelocityY;
    CFTimeInterval _dragScrollLastTickTime;
    CADisplayLink *_dragScrollLink;
    UIImpactFeedbackGenerator *_dragImpact;
    UISelectionFeedbackGenerator *_dragSelection;
    BOOL _dragSettling;
    BOOL _suppressNextShowAnimation;
    NSUInteger _dragGeneration;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _songs = [NSMutableDictionary dictionary];
    _asked = [NSMutableSet set];
    _extendedAsked = [NSMutableSet set];
    _played = @[];
    __weak SGRQueueView *weakSelf = self;
    _editor = [[SGQueueEditor alloc] initWithPlayer:self changed:^{ [weakSelf changed]; }];

    // Let _dragHost span full screen width past _stage insets while _listWrap still clips scrolling rows and the fade mask.
    self.clipsToBounds = NO;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;   // its menu's too, on a phone in light mode

    // Keep the top/bottom fade mask on a stationary wrapper behind _dragHost so CABackdropLayer never sits inside a layer.mask offscreen pass.
    _listWrap = [[UIView alloc] initWithFrame:self.bounds];
    _listWrap.backgroundColor = UIColor.clearColor;
    _listWrap.clipsToBounds = YES;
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
    SGRHideTopEdge(_list);
    [_list addGestureRecognizer:[SGRQueueHold new]];
    [_listWrap addSubview:_list];
    // Songs go out of sight under the title and over the progress bar without a line. On the list wrapper, not on the list, whose
    // layer moves as it scrolls.
    _fade = [CAGradientLayer layer];
    _fade.colors = @[(id)UIColor.clearColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.blackColor.CGColor, (id)UIColor.clearColor.CGColor];
    _listWrap.layer.mask = _fade;

    _empty = [UILabel new];
    _empty.text = SGL(@"Nothing plays after this");
    _empty.textColor = SGRSecondary();
    _empty.textAlignment = NSTextAlignmentCenter;
    _empty.numberOfLines = 0;
    _empty.hidden = YES;
    [self addSubview:_empty];
    [self makeSource];
    return self;
}

- (void)makeSource {
    __weak SGRQueueView *weakSelf = self;
    UICollectionViewCellRegistration *rows = [UICollectionViewCellRegistration registrationWithCellClass:SGRQueueCell.class
        configurationHandler:^(SGRQueueCell *cell, NSIndexPath *path, NSString *identifier) { [weakSelf fill:cell with:identifier]; }];
    UICollectionViewSupplementaryRegistration *headers = [UICollectionViewSupplementaryRegistration
        registrationWithSupplementaryClass:UICollectionViewListCell.class elementKind:UICollectionElementKindSectionHeader
        configurationHandler:^(UICollectionViewListCell *header, NSString *kind, NSIndexPath *path) { [weakSelf fillHeader:header at:path.section]; }];
    _source = [[UICollectionViewDiffableDataSource alloc] initWithCollectionView:_list cellProvider:^(UICollectionView *list, NSIndexPath *path, id identifier) {
        return [list dequeueConfiguredReusableCellWithRegistration:rows forIndexPath:path item:identifier];
    }];
    _source.supplementaryViewProvider = ^(UICollectionView *list, NSString *kind, NSIndexPath *path) {
        return [list dequeueConfiguredReusableSupplementaryViewWithRegistration:headers forIndexPath:path];
    };
    _source.reorderingHandlers.canReorderItemHandler = ^BOOL(NSString *identifier) { return !SGEnabled(SGRKeyPlayerQueueDragBlur) && ![identifier hasPrefix:@"<"]; };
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
    section.contentInsets = NSDirectionalEdgeInsetsMake(0, 0, 12, 0);
    return section;
}

#pragma mark rows

- (NSURL *)coverOf:(SPTPlayerTrack *)track {
    return SGTrackPicture(track.metadata, YES) ?: _songs[SGURIString(track.URI) ?: @""].cover;
}

- (void)fill:(SGRQueueCell *)cell with:(NSString *)identifier {
    cell.identifier = identifier;
    BOOL dragged = ((_dragHost || _dragSettling) && [_dragKey isEqualToString:identifier]);
    cell.alpha = dragged ? 0 : 1;
    cell.dragging = dragged;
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
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(kRowPadding, _margin, kRowPadding, 8);
    // Text that large has the row to itself.
    content.image = large ? nil : SGNoSongCover();
    NSURL *address = large ? nil : [self coverOf:track];
    __block BOOL now = YES;
    __weak SGRQueueView *weakSelf = self;
    __block UIImage *readyCover = content.image;
    if (address) SGSongCover(address, ^(UIImage *cover) {
        if (now) {
            content.image = cover;
            readyCover = cover;
        } else {
            [weakSelf again:address];
        }
    });
    now = NO;
    cell.contentConfiguration = content;
    if (SGEnabled(SGRKeyPlayerQueueSwipeActions)) {
        [cell configureRowTitle:content.text subtitle:content.secondaryText image:readyCover played:played large:large margin:_margin];
    } else {
        cell.customSwipeRow = NO;
    }
    cell.configurationUpdateHandler = ^(UICollectionViewCell *shown, UICellConfigurationState *state) {
        UIBackgroundConfiguration *ground = UIBackgroundConfiguration.clearConfiguration;
        BOOL hide = ((SGRQueueCell *)shown).dragging;
        if (!hide && (state.isHighlighted || state.cellDragState != UICellConfigurationDragStateNone || state.isSwiped)) ground.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
        shown.backgroundConfiguration = ground;
    };
    NSString *trackAddress = SGURIString(track.URI);
    cell.canQueue = [trackAddress hasPrefix:@"spotify:track:"] || isEpisode(trackAddress);
    cell.willBeginSwipe = ^(SGRQueueCell *active) { [weakSelf closeSwipesExcept:active]; };
    cell.onQueue = ^(SGRQueueCell *active) {
        SGRQueueView *view = weakSelf;
        if (!view || !active.identifier) return;
        NSString *addr = SGURIString(view->_tracks[active.identifier].URI);
        if (addr.length) [view add:addr];
    };
    cell.onDelete = ^(SGRQueueCell *active) {
        SGRQueueView *view = weakSelf;
        if (view && active.identifier) [view remove:active.identifier];
    };
    cell.accessibilityTraits |= UIAccessibilityTraitButton;
    cell.actions = ^{ return [weakSelf spokenFor:identifier] ?: @[]; };
    if (played) {
        cell.accessories = @[];
        return;
    }
    if (SGEnabled(SGRKeyPlayerQueueDragBlur)) {
        SGRQueueDragHandle *handleView = [SGRQueueDragHandle new];
        __weak SGRQueueCell *weakCell = cell;
        handleView.onGesture = ^(UIGestureRecognizer *gesture) {
            SGRQueueView *view = weakSelf;
            SGRQueueCell *row = weakCell;
            if (view && row) [view handleDragGesture:gesture forCell:row];
        };
        UICellAccessoryCustomView *handle = [[UICellAccessoryCustomView alloc] initWithCustomView:handleView placement:UICellAccessoryPlacementTrailing];
        handle.maintainsFixedSize = YES;
        handle.reservedLayoutWidth = 44;
        cell.accessories = @[handle];
    } else {
        UICellAccessoryReorder *handle = [UICellAccessoryReorder new];
        handle.displayedState = UICellAccessoryDisplayedAlways;
        handle.showsVerticalSeparator = NO;
        handle.tintColor = SGRTertiary();
        cell.accessories = @[handle];
    }
}

// The menu's actions, and the handle's two.
- (NSArray<UIAccessibilityCustomAction *> *)spokenFor:(NSString *)identifier {
    __weak SGRQueueView *weakSelf = self;
    NSMutableArray<UIAccessibilityCustomAction *> *spoken = [NSMutableArray array];
    NSString *(^now)(void) = [self keyLater:identifier];
    NSString *address = SGURIString(_tracks[identifier ?: @""].URI);
    BOOL upcomingQueueable = ![identifier hasPrefix:@"<"] && SGEnabled(SGRKeyPlayerQueueSwipeActions)
                          && ([address hasPrefix:@"spotify:track:"] || isEpisode(address));
    if (upcomingQueueable) {
        [spoken addObject:[[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Add to Queue") image:[UIImage systemImageNamed:@"text.line.last.and.arrowtriangle.forward"]
                                                             actionHandler:^BOOL(UIAccessibilityCustomAction *action) {
            [weakSelf add:address];
            return YES;
        }]];
    }
    if (![identifier hasPrefix:@"<"]) [spoken addObjectsFromArray:@[
        [[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move up") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:now() by:-1]; }],
        [[UIAccessibilityCustomAction alloc] initWithName:SGL(@"Move down") actionHandler:^BOOL(UIAccessibilityCustomAction *action) { return [weakSelf step:now() by:1]; }],
    ]];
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
    if (part == SGQueuePartQueued) return SGL(@"Queued");
    return part == SGQueuePartAutoplay ? SGL(@"Autoplay") : SGL(@"Continue playing");
}

- (void)fillHeader:(UICollectionViewListCell *)header at:(NSInteger)section {
    NSInteger part = [self partAt:section];
    BOOL large = UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    UIListContentConfiguration *content = UIListContentConfiguration.plainHeaderConfiguration;
    content.text = [self titleOf:part];
    content.textProperties.font = SGRFont(UIFontTextStyleTitle3, UIFontWeightSemibold, UIContentSizeCategoryAccessibilityLarge);
    content.textProperties.color = SGRPrimary();
    content.textProperties.numberOfLines = large ? 2 : 1;
    id name = part == SGQueuePartComing ? SGPlayerState().contextMetadata[@"context_description"] : nil;
    if ([name isKindOfClass:NSString.class] && [name length]) content.secondaryText = [NSString stringWithFormat:SGL(@"From %@"), name];
    content.secondaryTextProperties.font = SGRFont(UIFontTextStyleSubheadline, UIFontWeightRegular, UIContentSizeCategoryAccessibilityLarge);
    content.secondaryTextProperties.color = SGRSecondary();
    content.secondaryTextProperties.numberOfLines = large ? 2 : 1;
    content.textToSecondaryTextVerticalPadding = 1;
    content.directionalLayoutMargins = NSDirectionalEdgeInsetsMake(12, _margin, 6, _margin);
    header.contentConfiguration = content;
    header.backgroundConfiguration = UIBackgroundConfiguration.clearConfiguration;
    header.accessibilityTraits = UIAccessibilityTraitHeader;
    __weak SGRQueueView *weakSelf = self;
    if (part == SGQueuePartAutoplay && _autoplay != SGAutoplayUnavailable) {
        SGRQueueSwitch *end = [SGRQueueSwitch new];
        end.control.on = _autoplay == SGAutoplayOn;
        [end.control addAction:[UIAction actionWithHandler:^(UIAction *action) { [weakSelf setAutoplay:((UISwitch *)action.sender).on]; }]
              forControlEvents:UIControlEventValueChanged];
        [end sizeToFit];
        _switch = end.control;
        UICellAccessoryCustomView *trailing = [[UICellAccessoryCustomView alloc] initWithCustomView:end placement:UICellAccessoryPlacementTrailing];
        trailing.maintainsFixedSize = YES;
        trailing.reservedLayoutWidth = end.bounds.size.width;   // without it UIKit centers the switch where a glyph would stand
        header.accessories = @[trailing];
        return;
    }
    if (part != SGQueuePartQueued) { header.accessories = @[]; return; }
    UIButtonConfiguration *look = UIButtonConfiguration.plainButtonConfiguration;
    look.attributedTitle = [[NSAttributedString alloc] initWithString:SGL(@"Clear queue") attributes:@{
        NSFontAttributeName: SGRFont(UIFontTextStyleSubheadline, UIFontWeightRegular, UIContentSizeCategoryAccessibilityLarge)}];
    look.baseForegroundColor = SGRSecondary();
    look.contentInsets = NSDirectionalEdgeInsetsMake(15, 12, 9, 0);   // on the title's line, whose margins are 12 and 6
    UIButton *clear = [UIButton buttonWithConfiguration:look primaryAction:[UIAction actionWithHandler:^(UIAction *action) { [weakSelf clear]; }]];
    UICellAccessoryCustomView *trailing = [[UICellAccessoryCustomView alloc] initWithCustomView:clear placement:UICellAccessoryPlacementTrailing];
    header.accessories = @[trailing];
}

// The header that names the album or playlist, which can change while its section stays.
- (void)nameContext { [self fillHeaderOf:SGQueuePartComing]; }

- (void)fillHeaderOf:(NSInteger)part {
    for (NSIndexPath *path in [_list indexPathsForVisibleSupplementaryElementsOfKind:UICollectionElementKindSectionHeader]) {
        if ([self partAt:path.section] != part) continue;
        [self fillHeader:(UICollectionViewListCell *)[_list supplementaryViewForElementKind:UICollectionElementKindSectionHeader atIndexPath:path] at:path.section];
    }
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    if (!self.window) return;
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
    if (self.window) [self show];
    else if (!_editor.busy) [self unobserve];
}

- (void)show {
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
    if (same) {
        [self nameContext];
        [self showAutoplayAfter:shown];
        return;
    }
    _placing = YES;
    // A row under the finger would be dropped into a list that is no longer there.
    if (_dragHost || _dragSettling) [self cancelDrag];
    [_list cancelInteractiveMovement];
    // Another song plays: the rows on screen stay where they are, so only an edit is animated.
    BOOL edit = before.numberOfItems && [before indexOfSectionIdentifier:@(kPlayed)] == [snapshot indexOfSectionIdentifier:@(kPlayed)]
             && (!played.count || [[before itemIdentifiersInSectionWithIdentifier:@(kPlayed)] isEqualToArray:played]);
    CGFloat from = _next, y = 0;
    NSString *kept = _scrolled && !edit ? [self rowKeptIn:snapshot of:old at:&y] : nil;
    BOOL animate = !_suppressNextShowAnimation && edit && self.window && !SGRReduceMotion();
    [_source applySnapshot:snapshot animatingDifferences:animate];
    [self settle];
    _placing = YES;
    if (kept) _list.contentOffset = CGPointMake(0, MAX(0, CGRectGetMinY([_list layoutAttributesForItemAtIndexPath:[_source indexPathForItemIdentifier:kept]].frame) - y));
    else if (_scrolled && !edit && before.numberOfItems) _list.contentOffset = CGPointMake(0, MAX(0, _list.contentOffset.y + _next - from));
    _placing = NO;
    [self nameContext];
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
        if (first && first < (NSInteger)sections.count)
            _next = CGRectGetMinY([_list layoutAttributesForSupplementaryElementOfKind:UICollectionElementKindSectionHeader atIndexPath:[NSIndexPath indexPathForItem:0 inSection:first]].frame);
        CGFloat foot = MAX(kFade, _list.bounds.size.height - (all - _next));
        if (fabs(_list.contentInset.bottom - foot) > 0.5) _list.contentInset = UIEdgeInsetsMake(0, 0, foot, 0);
        if (!_scrolled && fabs(_list.contentOffset.y - _next) > 0.5) _list.contentOffset = CGPointMake(0, _next);
        [_list layoutIfNeeded];
        _height = _list.contentSize.height;
        if (fabs(_height - all) < 0.5) break;
    }
    _placing = NO;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    CGFloat height = bounds.size.height;
    if (height < 1) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _fade.frame = bounds;
    _fade.locations = @[@0, @(kFade / 2 / height), @(1 - kFade / height), @1];
    [CATransaction commit];
    _placing = YES;
    if (!CGRectEqualToRect(_listWrap.frame, bounds)) _listWrap.frame = bounds;
    if (!CGRectEqualToRect(_list.frame, _listWrap.bounds)) _list.frame = _listWrap.bounds;
    _empty.font = SGRFont(UIFontTextStyleBody, UIFontWeightRegular, UIContentSizeCategoryAccessibilityExtraLarge);
    _empty.frame = CGRectInset(bounds, _margin, 0);
    [self settle];
}

- (void)setMargin:(CGFloat)margin {
    if (_margin == margin) return;
    _margin = margin;
    [_list reloadData];
}

// Listens to Spotify only while on screen, or until the edits made there are in its queue.
- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        if (_dragHost || _dragSettling) [self cancelDrag];
        else [self stopDragScroll];
        if (_editor.busy) _held = self;
        else [self unobserve];
        return;
    }
    _held = nil;
    if (!_observed) {
        id<SGRQueuePlayer> player = SGPlayer();
        _observed = player;
        [player addPlayerQueueObserver:self];
        SGAddPlayerStateObserver(self);
        SGAddAutoplayObserver(self);
    }
    [_editor reload];
}

- (void)unobserve {
    [_observed removePlayerQueueObserver:self];
    _observed = nil;
    SGRemoveAutoplayObserver(self);
    // Not in the middle of the editor's own work.
    if (_held) dispatch_async(dispatch_get_main_queue(), ^{ if (!self.window) self->_held = nil; });
}

- (void)dealloc {
    [_dragScrollLink invalidate];
    [_observed removePlayerQueueObserver:self];
}

#pragma mark Spotify

- (void)player:(id)player queueDidChange:(SPTPlayerQueueImplementation *)queue {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_observed || ![queue respondsToSelector:@selector(nextTracks)]) return;
        self->_played = queue.prevTracks ?: @[];
        [self->_editor queueIs:queue.nextTracks ?: @[]];
    });
}

- (void)readQueue:(void (^)(id, NSArray<SPTPlayerTrack *> *))done {
    [(id<SGRQueuePlayer>)SGPlayer() getQueueWithCallback:^(SPTPlayerQueueImplementation *queue) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_played = queue.prevTracks ?: @[];
            // One of an earlier song is shown and not written to: Spotify's next report is on its way. Nor is a Jam's or
            // the DJ's that began since.
            NSString *playing = SGPlayerState().track.UID;
            done(playing && [queue.track.UID isEqualToString:playing] && SGRPlayerQueueFits() ? queue : nil, queue.nextTracks ?: @[]);
        });
    }];
}

- (void)write:(NSArray<SPTPlayerTrack *> *)next in:(SPTPlayerQueueImplementation *)queue done:(void (^)(BOOL))done {
    SPTPlayerQueueImplementation *edited = [queue copy];
    edited.nextTracks = next;
    SGLog(@"redesign queue: from %lu to %lu songs", (unsigned long)queue.nextTracks.count, (unsigned long)next.count);
    SPTask *task = [(id<SGRQueuePlayer>)SGPlayer() setQueue:edited];
    [task addCallback:^(id value) { dispatch_async(dispatch_get_main_queue(), ^{ done(YES); }); }];
    [task addErrorCallback:^(NSError *error) {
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
            if (!songs.count) SGLog(@"redesign queue: %lu songs not named, status %ld", (unsigned long)addresses.count, (long)status);
            [songs enumerateKeysAndObjectsUsingBlock:^(NSString *uri, SGRQueueSong *incoming, BOOL *stop) {
                SGRQueueSong *existing = view->_songs[uri];
                if (existing.explicitFlag) incoming.explicitFlag = YES;
                if (existing.extended && !incoming.extended) {
                    if (incoming.explicitFlag) existing.explicitFlag = YES;
                } else {
                    view->_songs[uri] = incoming;
                }
            }];
            SGRQueuePreviewViewController *card = view->_previewCard;
            if (card) {
                SGRQueueSong *updated = view->_previewAddress ? view->_songs[view->_previewAddress] : nil;
                if (updated) [card applyExtendedSong:updated];
            } else {
                view->_previewAddress = nil;
            }
            [view again:nil];
        });
    });
}

#pragma mark the listener

- (void)collectionView:(UICollectionView *)list willDisplayCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)path {
    if (_dragHost && _dragFromPath && path.section == _dragFromPath.section) {
        NSInteger from = _dragFromPath.item;
        CGFloat hostH = _dragHost.bounds.size.height;
        CGFloat dy = 0;
        if (path.item != from) {
            if (from < _dragTargetItem && path.item > from && path.item <= _dragTargetItem) dy = -hostH;
            else if (from > _dragTargetItem && path.item >= _dragTargetItem && path.item < from) dy = hostH;
        }
        cell.transform = fabs(dy) < 0.1 ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(0, dy);
        BOOL dragged = (path.item == from);
        cell.alpha = dragged ? 0 : 1;
        if ([cell isKindOfClass:SGRQueueCell.class]) ((SGRQueueCell *)cell).dragging = dragged;
    }
    NSString *identifier = [_source itemIdentifierForIndexPath:path], *address = SGURIString(_tracks[identifier ?: @""].URI);
    if (_asking || !lacks(_tracks[identifier ?: @""]) || [_asked containsObject:address]) return;
    _asking = YES;   // the rows that come up with this one are asked for with it
    dispatch_async(dispatch_get_main_queue(), ^{ [self nameFrom:path]; });
}

// By a finger, VoiceOver, or a row held at the edge. UIKit moves the list as well, when a row or a heading turns out
// taller than it had guessed.
- (void)scrollViewDidScroll:(UIScrollView *)scroll {
    if (_placing) return;
    if (scroll.isTracking || scroll.isDecelerating || fabs(scroll.contentSize.height - _height) < 0.5) { _scrolled = YES; return; }
    _height = scroll.contentSize.height;
    [self setNeedsLayout];
}

- (BOOL)collectionView:(UICollectionView *)list shouldHighlightItemAtIndexPath:(NSIndexPath *)path {
    return !_dragHost && !_dragSettling;
}

- (BOOL)collectionView:(UICollectionView *)list shouldSelectItemAtIndexPath:(NSIndexPath *)path {
    return !_dragHost && !_dragSettling;
}

- (void)collectionView:(UICollectionView *)list didSelectItemAtIndexPath:(NSIndexPath *)path {
    [list deselectItemAtIndexPath:path animated:YES];
    if (_dragHost || _dragSettling) return;
    UICollectionViewCell *cell = [list cellForItemAtIndexPath:path];
    if ([cell isKindOfClass:SGRQueueCell.class] && ((SGRQueueCell *)cell).swipeParked) {
        [(SGRQueueCell *)cell closeSwipeAnimated:YES];
        return;
    }
    [self closeSwipesExcept:nil];
    NSString *identifier = [_source itemIdentifierForIndexPath:path];
    SPTPlayerTrack *track = _tracks[identifier ?: @""];
    if (!track) return;
    SGPlayFeedback(SGFeedbackSkip);
    _scrolled = NO;
    id<SGRQueuePlayer> player = SGPlayer();
    if ([identifier hasPrefix:@"<"]) [player skipToPreviousTrackWithOptions:nil track:track];
    else [player skipToNextTrackWithOptions:nil track:track];
}

// A song stays in its own part (SGQueueEdit.h).
- (NSIndexPath *)collectionView:(UICollectionView *)list targetIndexPathForMoveOfItemFromOriginalIndexPath:(NSIndexPath *)from
             atCurrentIndexPath:(NSIndexPath *)current toProposedIndexPath:(NSIndexPath *)proposed {
    if (proposed.section == from.section) return proposed;
    return [NSIndexPath indexPathForItem:proposed.section < from.section ? 0 : [list numberOfItemsInSection:from.section] - 1 inSection:from.section];
}

- (void)dropped:(NSDiffableDataSourceTransaction *)transaction {
    // Of two neighbors that changed places it can name either, which comes to the same order.
    NSOrderedCollectionChange<NSString *> *moved = transaction.difference.insertions.firstObject;
    NSString *key = moved.object;
    NSDiffableDataSourceSnapshot<NSNumber *, NSString *> *after = transaction.finalSnapshot;
    if (!key) return;
    NSArray<NSString *> *part = [after itemIdentifiersInSectionWithIdentifier:[after sectionIdentifierForSectionContainingItemIdentifier:key]];
    NSUInteger place = [part indexOfObject:key];
    SGPlayFeedback(SGFeedbackRelease);
    // Not in the middle of UIKit's own change of the list.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self->_editor move:key after:place ? part[place - 1] : nil]) [self show];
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
    NSArray<NSString *> *part = [self partOf:key];
    if (!part) return NO;
    NSInteger place = [part indexOfObject:key], to = place + by;
    if (to < 0 || to >= (NSInteger)part.count) return NO;
    NSInteger before = by > 0 ? to : to - 1;
    return [_editor move:key after:before < 0 ? nil : part[before]];
}

- (void)closeSwipesExcept:(SGRQueueCell *)keep {
    for (UICollectionViewCell *cell in _list.visibleCells) {
        if (cell != keep && [cell isKindOfClass:SGRQueueCell.class]) [(SGRQueueCell *)cell closeSwipeAnimated:YES];
    }
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scroll {
    [self closeSwipesExcept:nil];
}

- (UISwipeActionsConfiguration *)swipeAt:(NSIndexPath *)path {
    if (SGEnabled(SGRKeyPlayerQueueSwipeActions)) return nil;
    NSString *key = [_source itemIdentifierForIndexPath:path];
    if (!key) return nil;
    __weak SGRQueueView *weakSelf = self;
    UIContextualAction *remove = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:SGL(@"Remove")
                                                                       handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
        [weakSelf remove:key];
        done(YES);
    }];
    return [UISwipeActionsConfiguration configurationWithActions:@[remove]];
}

#pragma mark live-blur drag reorder

- (void)handleDragGesture:(UIGestureRecognizer *)gesture forCell:(SGRQueueCell *)cell {
    if (!SGEnabled(SGRKeyPlayerQueueDragBlur)) return;
    CGPoint loc = [gesture locationInView:self];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            if (!self.window || _dragHost || _dragSettling || (_dragGesture && _dragGesture != gesture) || !cell.identifier || [cell.identifier hasPrefix:@"<"] || cell.swipeBusy) return;
            [self closeSwipesExcept:nil];
            NSIndexPath *path = [_list indexPathForCell:cell];
            if (!path) return;
            NSArray<NSString *> *sectionKeys = [_source.snapshot itemIdentifiersInSectionWithIdentifier:[_source sectionIdentifierForIndex:path.section]];
            if (sectionKeys.count < 2) return;
            _dragGeneration++;
            _dragGesture = gesture;
            _list.panGestureRecognizer.enabled = NO;
            _dragKey = cell.identifier;
            _dragFromPath = path;
            _dragSectionKeys = [sectionKeys copy];
            _dragTargetItem = path.item;
            _dragLastPointY = loc.y;
            _dragPrevSampleY = loc.y;
            _dragPrevSampleTime = CACurrentMediaTime();
            _dragVelocityY = 0;

            // Strip any touch highlight/selection before snapshotting so no opaque box muddies the clear live blur.
            cell.dragging = YES;
            cell.highlighted = NO;
            cell.selected = NO;
            [cell setNeedsUpdateConfiguration];
            [cell layoutIfNeeded];

            CGRect cellInSelf = [cell convertRect:cell.bounds toView:self];
            CGRect windowInSelf = [self convertRect:self.window.bounds fromView:self.window];
            if (CGRectGetWidth(windowInSelf) < 1.0) windowInSelf = self.bounds;
            CGRect hostFrame = CGRectMake(CGRectGetMinX(windowInSelf), CGRectGetMinY(cellInSelf), CGRectGetWidth(windowInSelf), CGRectGetHeight(cellInSelf));
            _dragTouchOffsetY = loc.y - CGRectGetMidY(hostFrame);
            UIView *host = [[UIView alloc] initWithFrame:hostFrame];
            host.backgroundColor = UIColor.clearColor;
            host.opaque = NO;
            host.clipsToBounds = NO;
            host.userInteractionEnabled = NO;

            SGRQueueDragShadowView *shadow = [[SGRQueueDragShadowView alloc] initWithFrame:host.bounds];
            shadow.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            shadow.alpha = 0;
            [host addSubview:shadow];

            SGRQueueDragBlurView *blur = [[SGRQueueDragBlurView alloc] initWithFrame:host.bounds];
            blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            blur.alpha = 0;
            [host addSubview:blur];

            UIView *snap = [cell snapshotViewAfterScreenUpdates:YES];
            if (snap) {
                snap.frame = CGRectMake(CGRectGetMinX(cellInSelf) - CGRectGetMinX(hostFrame), 0, CGRectGetWidth(cellInSelf), CGRectGetHeight(cellInSelf));
                snap.backgroundColor = UIColor.clearColor;
                snap.opaque = NO;
                snap.userInteractionEnabled = NO;
                snap.layer.shouldRasterize = NO;
                [host addSubview:snap];
            }

            [self addSubview:host];
            _dragHost = host;
            _dragShadow = shadow;
            _dragBlur = blur;
            cell.alpha = 0;

            _dragImpact = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [_dragImpact prepare];
            _dragSelection = [UISelectionFeedbackGenerator new];
            [_dragSelection prepare];
            [_dragImpact impactOccurred];
            [_dragImpact prepare];
            [self startDragScroll];

            if (SGRReduceMotion()) {
                blur.alpha = 1;
                shadow.alpha = 1;
            } else {
                [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut
                                 animations:^{
                    blur.alpha = 1;
                    shadow.alpha = 1;
                } completion:nil];
            }
            break;
        }
        case UIGestureRecognizerStateChanged: {
            if (_dragGesture != gesture || !_dragHost) return;
            CFTimeInterval now = CACurrentMediaTime();
            CFTimeInterval dt = now - _dragPrevSampleTime;
            if (dt > 0.002 && dt < 0.25) {
                CGFloat inst = (loc.y - _dragPrevSampleY) / (CGFloat)dt;
                _dragVelocityY = _dragVelocityY * 0.4 + inst * 0.6;
            } else if (dt >= 0.25) {
                _dragVelocityY = 0;
            }
            _dragPrevSampleY = loc.y;
            _dragPrevSampleTime = now;
            _dragLastPointY = loc.y;
            [self updateDragAtY:loc.y];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if ((_dragGesture && _dragGesture != gesture) || !_dragHost) return;
            [self finishDragCommit:(gesture.state == UIGestureRecognizerStateEnded) gesture:gesture];
            break;
        }
        default: break;
    }
}

- (void)startDragScroll {
    if (_dragScrollLink) return;
    _dragScrollLastTickTime = 0;
    SGRQueueDragLinkProxy *proxy = [SGRQueueDragLinkProxy new];
    proxy.target = self;
    proxy.action = @selector(tickDragScroll:);
    // repeats: auto-scrolls continuously while a dragged row is held near the edge; ends on drop, cancel, or leaving the window.
    _dragScrollLink = [CADisplayLink displayLinkWithTarget:proxy selector:@selector(tick:)];
    [_dragScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)stopDragScroll {
    [_dragScrollLink invalidate];
    _dragScrollLink = nil;
    _dragScrollLastTickTime = 0;
}

- (void)tickDragScroll:(CADisplayLink *)link {
    if (!_dragHost || !self.window) { [self stopDragScroll]; return; }
    CFTimeInterval now = link.timestamp;
    CGFloat dt = (_dragScrollLastTickTime > 0.0) ? (CGFloat)MIN(0.05, MAX(0.0, now - _dragScrollLastTickTime)) : (1.0 / 60.0);
    _dragScrollLastTickTime = now;

    CGFloat h = _list.bounds.size.height;
    CGFloat speed = 0;
    if (_dragLastPointY < kDragScrollZone) {
        CGFloat t = MIN(1.0, MAX(0.0, (kDragScrollZone - _dragLastPointY) / kDragScrollZone));
        speed = -(t * t) * kDragScrollMaxSpeed;
    } else if (_dragLastPointY > h - kDragScrollZone) {
        CGFloat t = MIN(1.0, MAX(0.0, (_dragLastPointY - (h - kDragScrollZone)) / kDragScrollZone));
        speed = (t * t) * kDragScrollMaxSpeed;
    }
    if (fabs(speed) < 1.0) return;
    CGFloat minY = -_list.adjustedContentInset.top;
    CGFloat maxY = MAX(minY, _list.contentSize.height - h + _list.adjustedContentInset.bottom);
    CGFloat nextY = MAX(minY, MIN(maxY, _list.contentOffset.y + speed * dt));
    if (fabs(nextY - _list.contentOffset.y) < 0.1) return;
    _placing = YES;
    _list.contentOffset = CGPointMake(_list.contentOffset.x, nextY);
    _placing = NO;
    [self updateDragAtY:_dragLastPointY];
}

- (void)updateDragAtY:(CGFloat)pointerY {
    if (!_dragHost || !_dragFromPath) return;
    NSInteger section = _dragFromPath.section;
    NSInteger count = (NSInteger)_dragSectionKeys.count;
    NSInteger from = _dragFromPath.item;
    if (count < 2) return;

    UICollectionViewLayoutAttributes *firstAttr = [_list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:section]];
    UICollectionViewLayoutAttributes *lastAttr = [_list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:count - 1 inSection:section]];
    CGFloat hostH = _dragHost.bounds.size.height;
    CGFloat minMid = firstAttr ? CGRectGetMidY([_list convertRect:firstAttr.frame toView:self]) : hostH * 0.5;
    CGFloat maxMid = lastAttr ? CGRectGetMidY([_list convertRect:lastAttr.frame toView:self]) : self.bounds.size.height - hostH * 0.5;
    CGFloat rawMid = pointerY - _dragTouchOffsetY;
    CGFloat targetMid = rawMid;
    if (rawMid < minMid) targetMid = minMid - dragBoundedRubberBand(minMid - rawMid, kDragRubberMax);
    else if (rawMid > maxMid) targetMid = maxMid + dragBoundedRubberBand(rawMid - maxMid, kDragRubberMax);
    _dragHost.frame = CGRectMake(_dragHost.frame.origin.x, targetMid - hostH * 0.5, _dragHost.bounds.size.width, hostH);

    // Determine target slot in section with 8pt hysteresis to prevent flicker.
    CGFloat contentMidY = [self convertPoint:CGPointMake(0, targetMid) toView:_list].y;
    NSInteger nextTarget = _dragTargetItem;
    for (NSInteger i = 0; i < count; i++) {
        UICollectionViewLayoutAttributes *attr = [_list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:i inSection:section]];
        if (!attr) continue;
        CGFloat rowMid = CGRectGetMidY(attr.frame);
        if (i < nextTarget && contentMidY < rowMid - kDragSwapHysteresis) nextTarget = i;
        else if (i > nextTarget && contentMidY > rowMid + kDragSwapHysteresis) nextTarget = i;
    }
    if (nextTarget != _dragTargetItem) {
        _dragTargetItem = nextTarget;
        [_dragSelection selectionChanged];
        [_dragSelection prepare];
    }

    // Smoothly shift neighboring visible cells out of the way.
    void (^shiftCells)(void) = ^{
        for (UICollectionViewCell *visible in self->_list.visibleCells) {
            NSIndexPath *p = [self->_list indexPathForCell:visible];
            if (!p || p.section != section || p.item == from) continue;
            CGFloat dy = 0;
            if (from < self->_dragTargetItem && p.item > from && p.item <= self->_dragTargetItem) dy = -hostH;
            else if (from > self->_dragTargetItem && p.item >= self->_dragTargetItem && p.item < from) dy = hostH;
            visible.transform = fabs(dy) < 0.1 ? CGAffineTransformIdentity : CGAffineTransformMakeTranslation(0, dy);
        }
    };
    if (SGRReduceMotion()) shiftCells();
    else [UIView animateWithDuration:0.26 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.3
                             options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:shiftCells completion:nil];
}

- (void)cancelDrag {
    _dragGeneration++;
    [self stopDragScroll];
    _list.panGestureRecognizer.enabled = YES;
    _dragGesture = nil;
    UIView *host = _dragHost;
    UIView *settlingHost = _settlingHost;
    SGRQueueDragShadowView *shadow = _dragShadow;
    _dragHost = nil;
    _settlingHost = nil;
    _dragShadow = nil;
    _dragBlur = nil;
    _dragKey = nil;
    _dragFromPath = nil;
    _dragSectionKeys = nil;
    _dragImpact = nil;
    _dragSelection = nil;
    _dragSettling = NO;
    [shadow.layer removeAllAnimations];
    [host.layer removeAllAnimations];
    [host removeFromSuperview];
    [settlingHost.layer removeAllAnimations];
    [settlingHost removeFromSuperview];
    [UIView performWithoutAnimation:^{
        for (UICollectionViewCell *visible in self->_list.visibleCells) {
            visible.transform = CGAffineTransformIdentity;
            visible.alpha = 1;
            if ([visible isKindOfClass:SGRQueueCell.class]) ((SGRQueueCell *)visible).dragging = NO;
        }
    }];
}

- (void)finishDragCommit:(BOOL)commit gesture:(UIGestureRecognizer *)gesture {
    [self stopDragScroll];
    _list.panGestureRecognizer.enabled = YES;
    _dragGesture = nil;
    UIView *host = _dragHost;
    SGRQueueDragShadowView *shadow = _dragShadow;
    SGRQueueDragBlurView *blur = _dragBlur;
    NSString *key = _dragKey;
    NSIndexPath *fromPath = _dragFromPath;
    NSArray<NSString *> *keys = _dragSectionKeys;
    NSInteger target = _dragTargetItem;
    UIImpactFeedbackGenerator *impact = _dragImpact;
    CGFloat vy = [gesture isKindOfClass:UIPanGestureRecognizer.class] ? [(UIPanGestureRecognizer *)gesture velocityInView:self].y : _dragVelocityY;
    NSUInteger gen = _dragGeneration;

    _dragHost = nil;
    _settlingHost = host;
    _dragShadow = nil;
    _dragBlur = nil;
    _dragFromPath = nil;
    _dragSectionKeys = nil;
    _dragImpact = nil;
    _dragSelection = nil;
    _dragSettling = YES;

    CGRect finalFrame = host.frame;
    if (fromPath && target >= 0 && target < (NSInteger)keys.count) {
        UICollectionViewLayoutAttributes *attr = [_list layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:commit ? target : fromPath.item inSection:fromPath.section]];
        if (attr) {
            CGRect targetInSelf = [_list convertRect:attr.frame toView:self];
            finalFrame.origin.y = targetInSelf.origin.y;
            finalFrame.size.height = targetInSelf.size.height;
        }
    }
    if (commit) [impact impactOccurredWithIntensity:0.55];

    void (^settle)(void) = ^{
        host.frame = finalFrame;
        blur.alpha = 0;
        shadow.alpha = 0;
    };
    void (^finish)(BOOL) = ^(__unused BOOL finished) {
        if (gen != self->_dragGeneration) {
            [host removeFromSuperview];
            return;
        }
        self->_dragSettling = NO;
        self->_settlingHost = nil;
        self->_dragKey = nil;
        [UIView performWithoutAnimation:^{
            for (UICollectionViewCell *visible in self->_list.visibleCells) {
                visible.transform = CGAffineTransformIdentity;
                visible.alpha = 1;
                if ([visible isKindOfClass:SGRQueueCell.class]) ((SGRQueueCell *)visible).dragging = NO;
            }
            if (commit && fromPath && target != fromPath.item && key) {
                NSMutableArray<NSString *> *reordered = [keys mutableCopy];
                [reordered removeObject:key];
                NSInteger dest = MAX(0, MIN((NSInteger)reordered.count, target));
                NSString *after = dest > 0 ? reordered[dest - 1] : nil;
                self->_suppressNextShowAnimation = YES;
                if (![self->_editor move:key after:after]) [self show];
                self->_suppressNextShowAnimation = NO;
            }
            [self->_list layoutIfNeeded];
        }];
        [host removeFromSuperview];
    };
    if (SGRReduceMotion()) {
        settle();
        finish(YES);
    } else {
        CGFloat initVel = 0.2;
        CGFloat dist = finalFrame.origin.y - host.frame.origin.y;
        if (fabs(dist) > 2.0) initVel = MAX(0.0, MIN(2.5, vy / dist));
        [UIView animateWithDuration:0.30 delay:0 usingSpringWithDamping:0.86 initialSpringVelocity:initVel
                            options:UIViewAnimationOptionBeginFromCurrentState animations:settle completion:finish];
    }
}

#pragma mark a row's menu

static UIAction *item(NSString *title, NSString *symbol, dispatch_block_t then) {
    return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:symbol] identifier:nil handler:^(UIAction *action) { then(); }];
}

// The key by the time a choice is made of the song that has `key` now.
- (NSString *(^)(void))keyLater:(NSString *)key {
    NSArray<SGQueueEntry *> *then = _editor.entries;
    __weak SGRQueueView *weakSelf = self;
    return ^NSString *{
        SGRQueueView *view = weakSelf;
        return view ? SGQueueKeyNow(then, key, view->_editor.entries) : nil;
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
    __weak SGRQueueView *weakSelf = self;
    NSString *(^now)(void) = [self keyLater:identifier];
    NSMutableArray<UIAction *> *order = [NSMutableArray array], *places = [NSMutableArray array];
    if (played && (song || episode)) [order addObject:item(SGL(@"Add to Queue"), @"text.line.last.and.arrowtriangle.forward", ^{ [weakSelf add:address]; })];
    if (!played && ![[self partOf:identifier].firstObject isEqualToString:identifier])
        [order addObject:item(SGL(@"Move to Top"), @"arrow.up.to.line", ^{ [weakSelf moveToTop:now()]; })];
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
            NSString *key = now();
            if (key) [weakSelf remove:key];
        });
        remove.attributes = UIMenuElementAttributesDestructive;
        [groups addObject:@[remove]];
    }
    return groups;
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)list contextMenuConfigurationForItemsAtIndexPaths:(NSArray<NSIndexPath *> *)paths point:(CGPoint)point {
    if (_dragHost || _dragSettling) return nil;
    if (paths.count == 1) {
        UICollectionViewCell *cell = [list cellForItemAtIndexPath:paths[0]];
        if ([cell isKindOfClass:SGRQueueCell.class] && ((SGRQueueCell *)cell).swipeParked) return nil;
    }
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
        __block BOOL now = YES;
        SGSongCover(card.coverURL, ^(UIImage *cover) { if (now && cover) card.coverImage = cover; });
        now = NO;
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
    CGFloat lead = _margin - 8, trail = 12;
    UIPreviewParameters *look = [UIPreviewParameters new];
    look.visiblePath = [UIBezierPath bezierPathWithRoundedRect:UIEdgeInsetsInsetRect(cell.bounds, UIEdgeInsetsMake(0, rightToLeft ? trail : lead, 0, rightToLeft ? lead : trail)) cornerRadius:12];
    look.backgroundColor = UIColor.clearColor;
    return [[UITargetedPreview alloc] initWithView:cell parameters:look];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)list contextMenuConfiguration:(UIContextMenuConfiguration *)configuration highlightPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self lifted:configuration];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)list contextMenuConfiguration:(UIContextMenuConfiguration *)configuration dismissalPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self lifted:configuration];
}

// The menu takes the finger from the row, which UIKit can leave highlighted.
- (void)collectionView:(UICollectionView *)list willEndContextMenuInteractionWithConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    for (UICollectionViewCell *cell in list.visibleCells) cell.highlighted = NO;
    _previewAddress = nil;
    _previewCard = nil;
}

- (void)moveToTop:(NSString *)key {
    if (key && [_editor move:key after:nil]) SGPlayFeedback(SGFeedbackRelease);
}

- (void)add:(NSString *)address {
    SPTPlayerTrack *track = [NSClassFromString(@"SPTPlayerTrack") trackWithURI:[NSURL URLWithString:address] andUID:nil];
    [_editor add:track done:^(BOOL added) {
        if (added) SGPlayFeedback(SGFeedbackAdd);
        // The queue it went to can be out of sight, under the songs that played.
        [SGAlbumQueueNotice showIn:nil title:added ? SGL(@"Added to Queue") : SGL(@"Could not add to the queue") detail:nil
                            symbol:added ? @"text.line.last.and.arrowtriangle.forward" : @"exclamationmark.circle"];
    }];
}

- (void)remove:(NSString *)key {
    [_editor remove:[NSSet setWithObject:key]];
}

- (void)clear {
    NSMutableSet<NSString *> *keys = [NSMutableSet set];
    for (SGQueueEntry *entry in _editor.entries) if (entry.part == SGQueuePartQueued) [keys addObject:entry.key];
    __weak SGRQueueView *weakSelf = self;
    // Those counted now: a song queued while the question is up stays.
    SGAskToErase(SGL(@"Clear Queue?"), SGL(@"The songs you queued are removed. The album or playlist plays on."), SGL(@"Clear Queue"), ^{
        SGRQueueView *view = weakSelf;
        if (view) [view->_editor remove:keys];
    });
}

@end
