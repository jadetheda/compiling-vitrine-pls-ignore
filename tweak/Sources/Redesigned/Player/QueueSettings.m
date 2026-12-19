// Dynamic Queue Settings and Button Editor (Tab bar equivalent UI)
// Configures buttons above queue (Autoplay, AutoMix, Speed/Pitch/Reverb, SongDNA),
// drag-to-reorder, checkmark toggles, preview capsule bar, podcasts toggle, and queue display options.

#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/Player/Player.h"

NSString *const SGRQueueButtonAutoplay   = @"autoplay";
NSString *const SGRQueueButtonAutoMix    = @"automix";
NSString *const SGRQueueButtonSpeedPitch = @"speedPitch";
NSString *const SGRQueueButtonSongDNA    = @"songDNA";

NSString *const SGRQueueButtonID     = @"id";
NSString *const SGRQueueButtonHidden = @"hidden";

#pragma mark - Shared Capsule & Overlapping Circles Glyph Renderer

static void SGRDrawTransitionsCircles(CGContextRef cg, CGPoint center, BOOL active) {
    CGFloat leftX = center.x - 4.2;
    CGFloat rightX = center.x + 4.2;
    CGFloat leftR = 5.6;
    CGFloat rightOuterR = 6.6;
    CGFloat rightInnerR = 2.2;
    CGFloat strokeW = 2.0;

    // Render into a transparency layer so the right disc cleanly occludes the overlapping arc of the left ring.
    CGContextSaveGState(cg);
    if (active) {
        CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
    }
    CGContextBeginTransparencyLayer(cg, NULL);

    UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                            radius:leftR
                                                        startAngle:0
                                                          endAngle:(CGFloat)(M_PI * 2.0)
                                                         clockwise:YES];
    leftRing.lineWidth = strokeW;
    [[UIColor colorWithWhite:active ? 0.0 : 1.0 alpha:0.58] setStroke];
    [leftRing stroke];

    CGContextSetBlendMode(cg, kCGBlendModeClear);
    UIBezierPath *occluder = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                            radius:rightOuterR + 0.6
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
    [[UIColor colorWithWhite:active ? 0.0 : 1.0 alpha:1.0] setFill];
    [rightDonut fill];

    CGContextEndTransparencyLayer(cg);
    CGContextRestoreGState(cg);
}

static UIImage *transitionsMenuGlyph(void) {
    static UIImage *glyph;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSize size = CGSizeMake(24.0, 24.0);
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.opaque = NO;
        UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            SGRDrawTransitionsCircles(ctx.CGContext, CGPointMake(size.width * 0.5, size.height * 0.5), NO);
        }];
        glyph = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    return glyph;
}

static void SGRDrawSymbolGlyph(CGContextRef cg, CGPoint center, NSString *symbolName, NSString *fallbackSymbol, CGFloat pointSize, BOOL active) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pointSize weight:UIImageSymbolWeightSemibold];
    UIImage *sym = symbolName.length ? [UIImage systemImageNamed:symbolName withConfiguration:cfg] : nil;
    if (!sym && fallbackSymbol.length) sym = [UIImage systemImageNamed:fallbackSymbol withConfiguration:cfg];
    if (!sym) return;

    sym = [sym imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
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

UIImage *SGRRenderQueuePillImage(CGSize size, BOOL active, NSString *symbolName, NSString *text, BOOL isTransitionsGlyph, BOOL isSongDNAGlyph) {
    if (size.width < 10.0 || size.height < 10.0) size = CGSizeMake(72.5, 38.0);
    static NSCache<NSString *, UIImage *> *pillCache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pillCache = [[NSCache alloc] init];
        pillCache.countLimit = 64;
    });

    NSString *cacheKey = [NSString stringWithFormat:@"%.1fx%.1f|%d|%@|%@|%d|%d",
                          size.width, size.height, active ? 1 : 0,
                          symbolName ?: @"", text ?: @"",
                          isTransitionsGlyph ? 1 : 0, isSongDNAGlyph ? 1 : 0];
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
            SGRDrawTransitionsCircles(cg, center, active);
        } else if (isSongDNAGlyph) {
            SGRDrawSymbolGlyph(cg, center, @"dna", @"waveform.path.ecg", 16.0, active);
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
                [text drawInRect:strRect withAttributes:@{
                    NSFontAttributeName: font,
                    NSForegroundColorAttributeName: [UIColor colorWithWhite:0.0 alpha:1.0]
                }];
                CGContextEndTransparencyLayer(cg);
                CGContextRestoreGState(cg);
            } else {
                [text drawInRect:strRect withAttributes:attrs];
            }
        } else if (symbolName.length) {
            CGFloat ptSize = [symbolName isEqualToString:@"infinity"] ? 16.2 : 16.0;
            SGRDrawSymbolGlyph(cg, center, symbolName, nil, ptSize, active);
        }
    }];
    rendered = [rendered imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
    if (rendered) [pillCache setObject:rendered forKey:cacheKey];
    return rendered;
}

#pragma mark - Preferences Access & Migration

BOOL SGRPlayerQueueShowMusicButtons(void) {
    return SGFlag(SGRKeyQueueShowButtons, YES);
}

BOOL SGRPlayerQueueShowPodcastButtons(void) {
    return SGFlag(SGRKeyQueueShowPodcastButtons, YES);
}

static NSArray<NSDictionary *> *defaultQueueButtons(void) {
    BOOL showAutoplay = SGFlag(SGRKeyQueueShowAutoplay, YES);
    BOOL showTransitions = SGFlag(SGRKeyQueueShowTransitions, YES);
    return @[
        @{ SGRQueueButtonID: SGRQueueButtonAutoplay,   SGRQueueButtonHidden: @(!showAutoplay) },
        @{ SGRQueueButtonID: SGRQueueButtonAutoMix,    SGRQueueButtonHidden: @(!showTransitions) },
        @{ SGRQueueButtonID: SGRQueueButtonSpeedPitch, SGRQueueButtonHidden: @YES },
        @{ SGRQueueButtonID: SGRQueueButtonSongDNA,    SGRQueueButtonHidden: @YES },
    ];
}

NSArray<NSDictionary *> *SGRQueueButtonsLayout(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSArray *stored = [defaults arrayForKey:SGRKeyQueueButtonsLayout];
    if (![stored isKindOfClass:NSArray.class] || !stored.count) {
        return defaultQueueButtons();
    }
    NSMutableSet<NSString *> *known = [NSMutableSet setWithObjects:
        SGRQueueButtonAutoplay, SGRQueueButtonAutoMix, SGRQueueButtonSpeedPitch, SGRQueueButtonSongDNA, nil];
    NSMutableArray<NSDictionary *> *normalized = [NSMutableArray array];
    for (id item in stored) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *ident = item[SGRQueueButtonID];
        if (![known containsObject:ident]) continue;
        [known removeObject:ident];
        [normalized addObject:item];
    }
    // Append any known button missing from stored layout (hidden by default)
    for (NSString *missing in @[SGRQueueButtonAutoplay, SGRQueueButtonAutoMix, SGRQueueButtonSpeedPitch, SGRQueueButtonSongDNA]) {
        if ([known containsObject:missing]) {
            [normalized addObject:@{ SGRQueueButtonID: missing, SGRQueueButtonHidden: @YES }];
        }
    }
    return normalized;
}

void SGRSetQueueButtonsLayout(NSArray<NSDictionary *> *layout) {
    if (!layout || !layout.count) {
        layout = defaultQueueButtons();
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:layout forKey:SGRKeyQueueButtonsLayout];

    // Keep legacy single-button visibility flags synchronized
    BOOL hasAutoplay = YES, hasAutoMix = YES;
    for (NSDictionary *item in layout) {
        NSString *ident = item[SGRQueueButtonID];
        BOOL hidden = [item[SGRQueueButtonHidden] boolValue];
        if ([ident isEqualToString:SGRQueueButtonAutoplay]) hasAutoplay = !hidden;
        else if ([ident isEqualToString:SGRQueueButtonAutoMix]) hasAutoMix = !hidden;
    }
    SGSetEnabled(SGRKeyQueueShowAutoplay, hasAutoplay);
    SGSetEnabled(SGRKeyQueueShowTransitions, hasAutoMix);

    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

void SGRSetQueueButtonVisible(NSString *buttonID, BOOL visible) {
    if (!buttonID.length) return;
    if ([buttonID isEqualToString:SGRQueueButtonAutoplay]) {
        SGSetEnabled(SGRKeyQueueShowAutoplay, visible);
    } else if ([buttonID isEqualToString:SGRQueueButtonAutoMix]) {
        SGSetEnabled(SGRKeyQueueShowTransitions, visible);
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSArray *stored = [defaults arrayForKey:SGRKeyQueueButtonsLayout];
    if ([stored isKindOfClass:NSArray.class] && stored.count > 0) {
        NSMutableArray *updated = [NSMutableArray arrayWithCapacity:stored.count];
        for (id item in stored) {
            if ([item isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *m = [item mutableCopy];
                if ([m[SGRQueueButtonID] isEqualToString:buttonID]) {
                    m[SGRQueueButtonHidden] = @(!visible);
                }
                [updated addObject:m];
            }
        }
        SGRSetQueueButtonsLayout(updated);
    } else {
        SGPrefsChanged();
        [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
    }
}

NSArray<NSString *> *SGRQueueActiveMusicButtonIDs(void) {
    if (!SGRPlayerQueueShowMusicButtons()) return @[];
    NSArray<NSDictionary *> *layout = SGRQueueButtonsLayout();
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (NSDictionary *item in layout) {
        if (![item[SGRQueueButtonHidden] boolValue]) {
            NSString *ident = item[SGRQueueButtonID];
            if (ident.length) [active addObject:ident];
        }
    }
    return [active copy];
}

#pragma mark - Button Metadata Helpers

static NSString *buttonTitle(NSString *ident) {
    if ([ident isEqualToString:SGRQueueButtonAutoplay]) return @"Autoplay";
    if ([ident isEqualToString:SGRQueueButtonAutoMix]) return @"AutoMix";
    if ([ident isEqualToString:SGRQueueButtonSpeedPitch]) return @"Speed, pitch & reverb";
    if ([ident isEqualToString:SGRQueueButtonSongDNA]) return @"SongDNA";
    return ident;
}

static NSString *buttonSubtitle(NSString *ident) {
    if ([ident isEqualToString:SGRQueueButtonAutoplay]) return @"Continue listening to similar songs";
    if ([ident isEqualToString:SGRQueueButtonAutoMix]) return @"Seamless transitions and crossfade";
    if ([ident isEqualToString:SGRQueueButtonSpeedPitch]) return @"Vitrine audio effects menu";
    if ([ident isEqualToString:SGRQueueButtonSongDNA]) return @"Key, tempo, energy and mood breakdown";
    return @"";
}

static UIImage *buttonGlyph(NSString *ident) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightRegular];
    if ([ident isEqualToString:SGRQueueButtonAutoplay]) return [UIImage systemImageNamed:@"infinity" withConfiguration:cfg];
    if ([ident isEqualToString:SGRQueueButtonAutoMix]) return transitionsMenuGlyph();
    if ([ident isEqualToString:SGRQueueButtonSpeedPitch]) return [UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:cfg];
    if ([ident isEqualToString:SGRQueueButtonSongDNA]) {
        UIImage *sym = [UIImage systemImageNamed:@"dna" withConfiguration:cfg];
        return sym ?: [UIImage systemImageNamed:@"waveform.path.ecg" withConfiguration:cfg];
    }
    return nil;
}

#pragma mark - Live Queue Pills Preview Header

@interface SGRQueuePillsPreview : UIView
- (void)showButtons:(NSArray<NSDictionary *> *)entries musicEnabled:(BOOL)musicEnabled inlineEnabled:(BOOL)inlineEnabled;
@end

@implementation SGRQueuePillsPreview {
    NSMutableArray<UIImageView *> *_pillViews;
    NSArray<NSString *> *_shownIDs;
    UILabel *_hiddenLabel;
    UILabel *_hintLabel;
    UIView *_containerCard;
    CGFloat _lastRenderedPillWidth;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _containerCard = [UIView new];
    _containerCard.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    _containerCard.layer.cornerRadius = 22;
    _containerCard.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_containerCard];

    _pillViews = [NSMutableArray array];
    for (NSUInteger i = 0; i < 6; i++) {
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeCenter;
        [_containerCard addSubview:iv];
        [_pillViews addObject:iv];
    }

    _hiddenLabel = [UILabel new];
    _hiddenLabel.text = @"Buttons hidden above queue";
    _hiddenLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    _hiddenLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    _hiddenLabel.textAlignment = NSTextAlignmentCenter;
    _hiddenLabel.hidden = YES;
    [_containerCard addSubview:_hiddenLabel];

    _hintLabel = [UILabel new];
    _hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.52];
    _hintLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel.numberOfLines = 0;
    [self addSubview:_hintLabel];

    return self;
}

- (CGFloat)computePillWidthForCardWidth:(CGFloat)cardW count:(NSUInteger)count outGap:(CGFloat *)outGap {
    CGFloat margin = 12.0;
    CGFloat gap = 12.0;
    if (count == 5) gap = 10.0;
    else if (count >= 6) gap = 8.0;
    if (outGap) *outGap = gap;
    if (count == 0) return 0.0;
    CGFloat totalGaps = gap * (count - 1);
    return floor(((cardW - margin * 2.0 - totalGaps) / (CGFloat)count) * 4.0) * 0.25;
}

- (void)renderPillsWithWidth:(CGFloat)pillW {
    CGSize sz = CGSizeMake(pillW > 10.0 ? pillW : 56.0, 38.0);
    _lastRenderedPillWidth = sz.width;
    for (NSUInteger i = 0; i < _pillViews.count; i++) {
        UIImageView *iv = _pillViews[i];
        if (i < _shownIDs.count) {
            iv.hidden = NO;
            NSString *ident = _shownIDs[i];
            BOOL isShuffle = [ident isEqualToString:@"shuffle"];
            BOOL isRepeat = [ident isEqualToString:@"repeat"];
            BOOL isTrans = [ident isEqualToString:SGRQueueButtonAutoMix];
            BOOL isDNA = [ident isEqualToString:SGRQueueButtonSongDNA];
            NSString *sym = isShuffle ? @"shuffle"
                          : isRepeat ? @"repeat"
                          : [ident isEqualToString:SGRQueueButtonAutoplay] ? @"infinity"
                          : [ident isEqualToString:SGRQueueButtonSpeedPitch] ? @"slider.horizontal.3" : nil;
            BOOL active = isShuffle || [ident isEqualToString:SGRQueueButtonAutoplay] || isTrans;
            iv.image = SGRRenderQueuePillImage(sz, active, sym, nil, isTrans, isDNA);
        } else {
            iv.hidden = YES;
        }
    }
}

- (void)showButtons:(NSArray<NSDictionary *> *)entries musicEnabled:(BOOL)musicEnabled inlineEnabled:(BOOL)inlineEnabled {
    BOOL includeOuter = SGRPlayerHideOuterControlsEnabled();
    _containerCard.alpha = inlineEnabled ? 1.0 : 0.42;

    if (!inlineEnabled) {
        _shownIDs = @[];
        _hiddenLabel.text = @"Inline queue is off";
        _hiddenLabel.hidden = NO;
        _hintLabel.text = @"Turn on Inline queue below to enable queue buttons and layout options.";
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        [self setNeedsLayout];
        return;
    }

    if (!musicEnabled) {
        _shownIDs = @[];
        _hiddenLabel.text = @"Buttons hidden above queue";
        _hiddenLabel.hidden = NO;
        _hintLabel.text = includeOuter
            ? @"Shuffle & Repeat are hidden on the player, so turn on Buttons above queue to show them here."
            : @"Turn on Buttons above queue to display quick actions above the queue.";
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        [self setNeedsLayout];
        return;
    }

    NSMutableArray<NSString *> *shownIDs = [NSMutableArray array];
    if (includeOuter) {
        [shownIDs addObject:@"shuffle"];
        [shownIDs addObject:@"repeat"];
    }
    for (NSDictionary *item in entries) {
        if (![item[SGRQueueButtonHidden] boolValue]) {
            NSString *ident = item[SGRQueueButtonID];
            if (ident.length) [shownIDs addObject:ident];
        }
    }

    _hintLabel.text = includeOuter
        ? @"Shuffle & Repeat are shown here because Hide on the player › Shuffle & repeat is on."
        : @"Shuffle & Repeat join this bar automatically when hidden under Hide on the player › Shuffle & repeat, or in landscape.";

    _shownIDs = [shownIDs copy];
    if (!shownIDs.count) {
        _hiddenLabel.text = @"No buttons selected";
        _hiddenLabel.hidden = NO;
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        [self setNeedsLayout];
        return;
    }

    _hiddenLabel.hidden = YES;
    CGFloat w = self.bounds.size.width;
    CGFloat pillW = (w > 40.0) ? [self computePillWidthForCardWidth:(w - 32.0) count:MIN(_pillViews.count, shownIDs.count) outGap:NULL] : _lastRenderedPillWidth;
    [self renderPillsWithWidth:pillW];
    [self setNeedsLayout];
}

- (CGFloat)hintHeightForWidth:(CGFloat)width {
    if (!_hintLabel.text.length || width <= 40.0) return 0.0;
    CGSize fit = [_hintLabel sizeThatFits:CGSizeMake(width - 44.0, CGFLOAT_MAX)];
    return ceil(fit.height);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    if (w <= 40.0) return;
    CGFloat h = 58.0;
    _containerCard.frame = CGRectMake(16, 6, w - 32, h);
    _hiddenLabel.frame = _containerCard.bounds;

    CGFloat hintH = [self hintHeightForWidth:w];
    _hintLabel.frame = CGRectMake(22, CGRectGetMaxY(_containerCard.frame) + 7.0, w - 44.0, hintH);

    NSMutableArray<UIImageView *> *active = [NSMutableArray array];
    for (UIImageView *iv in _pillViews) if (!iv.hidden) [active addObject:iv];
    if (!active.count) return;

    CGFloat margin = 12.0;
    CGFloat gap = 12.0;
    CGFloat pillW = [self computePillWidthForCardWidth:_containerCard.bounds.size.width count:active.count outGap:&gap];
    if (fabs(pillW - _lastRenderedPillWidth) >= 0.25) {
        [self renderPillsWithWidth:pillW];
    }

    for (NSUInteger i = 0; i < active.count; i++) {
        CGFloat x = margin + i * (pillW + gap);
        active[i].frame = CGRectMake(x, (h - 38.0) * 0.5, pillW, 38.0);
    }
}

- (CGSize)sizeThatFits:(CGSize)size {
    CGFloat hintH = [self hintHeightForWidth:size.width];
    return CGSizeMake(size.width, 68.0 + (hintH > 0.0 ? hintH + 8.0 : 0.0));
}

@end

#pragma mark - Queue Button Cell with Spotify Checkmark

@interface SGRQueueButtonCell : UITableViewCell
@property (nonatomic, strong) UIButton *check;
@end

@implementation SGRQueueButtonCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    if (!(self = [super initWithStyle:style reuseIdentifier:reuseIdentifier])) return nil;
    _check = [UIButton buttonWithType:UIButtonTypeSystem];
    _check.contentMode = UIViewContentModeCenter;
    [self.contentView addSubview:_check];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat height = self.contentView.bounds.size.height;
    self.check.frame = CGRectMake(4, (height - 44) / 2, 44, 44);
}

@end

#pragma mark - Queue Settings Page Implementation

typedef NS_ENUM(NSInteger, SGRQueueSection) {
    SGRQueueSectionInlineSwitch = 0,
    SGRQueueSectionMusicSwitch,
    SGRQueueSectionButtons,
    SGRQueueSectionActions,
    SGRQueueSectionPodcasts,
    SGRQueueSectionDisplay,
    SGRQueueSectionCount,
};

@interface SGRQueueSettingsController : SGPage
@end

@implementation SGRQueueSettingsController {
    NSMutableArray<NSMutableDictionary *> *_entries;
    SGRQueuePillsPreview *_preview;
    UIView *_header;
    id _outerControlsObserver;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Queue";
    return self;
}

- (void)dealloc {
    if (_outerControlsObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_outerControlsObserver];
    }
}

- (BOOL)inlineQueueOn {
    return SGFlag(SGRKeyQueueInline, YES);
}

- (void)updateHeaderSize {
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) return;
    CGFloat height = [_preview sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height;
    _preview.frame = CGRectMake(0, 0, width, height);
    CGSize size = CGSizeMake(width, height + 6);
    if (!CGSizeEqualToSize(_header.bounds.size, size)) {
        _header.frame = (CGRect){CGPointZero, size};
        self.tableView.tableHeaderView = _header;
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;

    _preview = [SGRQueuePillsPreview new];
    _header = [UIView new];
    [_header addSubview:_preview];
    self.tableView.tableHeaderView = _header;

    __weak typeof(self) weakSelf = self;
    _outerControlsObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:SGRPlayerOuterControlsVisibilityDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s) return;
            [s showChoices];
        });
    }];

    [self reload];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reload];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    [self updateHeaderSize];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (void)reload {
    NSArray<NSDictionary *> *raw = SGRQueueButtonsLayout();
    NSMutableArray<NSMutableDictionary *> *mut = [NSMutableArray arrayWithCapacity:raw.count];
    for (NSDictionary *d in raw) [mut addObject:[d mutableCopy]];
    _entries = mut;
    [self showChoices];
    [self.tableView reloadData];
}

- (void)showChoices {
    BOOL musicOn = SGRPlayerQueueShowMusicButtons();
    [_preview showButtons:_entries musicEnabled:musicOn inlineEnabled:[self inlineQueueOn]];
    [self updateHeaderSize];
}

- (void)save {
    SGRSetQueueButtonsLayout(_entries);
    [self showChoices];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return SGRQueueSectionCount;
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionInlineSwitch: return 1;
        case SGRQueueSectionMusicSwitch:  return 1;
        case SGRQueueSectionButtons:      return (NSInteger)_entries.count;
        case SGRQueueSectionActions:      return 1;
        case SGRQueueSectionPodcasts:     return 1;
        case SGRQueueSectionDisplay:      return 4;
        default: return 0;
    }
}

- (NSString *)headerFor:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionButtons:  return @"Buttons";
        case SGRQueueSectionPodcasts: return @"Podcasts";
        case SGRQueueSectionDisplay:  return @"Queue";
        default: return nil;
    }
}

- (NSString *)footerFor:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionInlineSwitch:
            return @"Shows the Apple Music style queue inside Now Playing instead of Spotify's native sheet. Turn this off to disable the queue options below.";
        case SGRQueueSectionMusicSwitch:
            return @"Quick-action buttons displayed above the Now Playing queue. When Hide on the player › Shuffle & repeat is on (or in landscape), Shuffle and Repeat appear at the front of this bar.";
        case SGRQueueSectionButtons:
            return @"Drag to reorder buttons. Tap a check mark to show or hide a button above the queue.";
        case SGRQueueSectionPodcasts:
            return @"Controls on podcasts (Sleep Timer and Spotify playback speed) appear when Hide on the player › Shuffle & repeat is on, or in landscape. Vitrine audio effects are not supported on podcasts.";
        case SGRQueueSectionDisplay:
            return @"Separate Continue Playing divides the queue into user-added and auto-continued tracks. Top section chooses between session listening history and earlier tracks in the current album or playlist. AutoPlay tip shows a reminder when the queue is empty and AutoPlay is off.";
        default:
            return nil;
    }
}

- (UIView *)tableView:(UITableView *)table viewForHeaderInSection:(NSInteger)section {
    NSString *title = [self headerFor:section];
    return title ? SGSectionHeader(table, title) : nil;
}

- (CGFloat)tableView:(UITableView *)table heightForHeaderInSection:(NSInteger)section {
    return [self headerFor:section] ? SGSectionHeaderHeight() : SGSectionGap;
}

- (UIView *)tableView:(UITableView *)table viewForFooterInSection:(NSInteger)section {
    NSString *footer = [self footerFor:section];
    return footer ? SGSectionFooter(table, footer) : nil;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    NSString *footer = [self footerFor:section];
    return footer ? SGSectionFooterHeight(table, footer) : CGFLOAT_MIN;
}

- (UITableViewCell *)switchCellForTable:(UITableView *)table
                              identifier:(NSString *)identifier
                                   title:(NSString *)title
                                subtitle:(NSString *)subtitle
                                      on:(BOOL)on
                                 enabled:(BOOL)enabled
                                  action:(SEL)action {
    UITableViewCell *cell = SGDequeueCell(table, identifier);
    SGFillCell(cell, title, subtitle, enabled ? nil : SGGrey(), nil);
    UISwitch *toggle = [cell.accessoryView isKindOfClass:UISwitch.class] ? (UISwitch *)cell.accessoryView : [UISwitch new];
    [toggle removeTarget:nil action:NULL forControlEvents:UIControlEventValueChanged];
    toggle.onTintColor = SGGreen();
    toggle.on = on;
    toggle.enabled = enabled;
    toggle.alpha = enabled ? 1.0 : 0.42;
    [toggle addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = enabled;
    cell.contentView.alpha = enabled ? 1.0 : 0.42;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    BOOL inlineOn = [self inlineQueueOn];
    switch (path.section) {
        case SGRQueueSectionInlineSwitch:
            return [self switchCellForTable:table
                                 identifier:@"inlineSwitch"
                                      title:@"Inline queue"
                                   subtitle:@"Show the queue inside Now Playing instead of Spotify's native sheet"
                                         on:inlineOn
                                    enabled:YES
                                     action:@selector(inlineQueueToggled:)];

        case SGRQueueSectionMusicSwitch:
            return [self switchCellForTable:table
                                 identifier:@"musicSwitch"
                                      title:@"Buttons above queue"
                                   subtitle:nil
                                         on:SGRPlayerQueueShowMusicButtons()
                                    enabled:inlineOn
                                     action:@selector(musicSwitchToggled:)];

        case SGRQueueSectionButtons: {
            SGRQueueButtonCell *cell = [table dequeueReusableCellWithIdentifier:@"buttonCell"];
            if (!cell) {
                cell = [[SGRQueueButtonCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"buttonCell"];
            }
            NSDictionary *entry = _entries[(NSUInteger)path.row];
            NSString *ident = entry[SGRQueueButtonID];
            BOOL shown = ![entry[SGRQueueButtonHidden] boolValue];
            BOOL active = inlineOn && shown;

            SGFillCell(cell, buttonTitle(ident), buttonSubtitle(ident), active ? nil : SGGrey(), nil);

            UIListContentConfiguration *content = (UIListContentConfiguration *)cell.contentConfiguration;
            content.image = buttonGlyph(ident);
            content.imageProperties.tintColor = active ? UIColor.whiteColor : SGGrey();
            content.imageProperties.maximumSize = CGSizeMake(24, 24);
            content.imageProperties.reservedLayoutSize = CGSizeMake(28, 28);
            content.imageToTextPadding = 12;
            NSDirectionalEdgeInsets margins = content.directionalLayoutMargins;
            margins.leading = 52;
            content.directionalLayoutMargins = margins;
            cell.contentConfiguration = content;
            cell.separatorInset = UIEdgeInsetsMake(0, 52, 0, 0);

            if (!cell.check) {
                cell.check = [UIButton buttonWithType:UIButtonTypeSystem];
                [cell.contentView addSubview:cell.check];
            }
            [cell.check removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
            [cell.check addTarget:self action:@selector(checkTapped:) forControlEvents:UIControlEventTouchUpInside];

            UIImageSymbolConfiguration *size = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular];
            [cell.check setImage:[UIImage systemImageNamed:shown ? @"checkmark.circle.fill" : @"circle" withConfiguration:size] forState:UIControlStateNormal];
            cell.check.enabled = inlineOn;
            cell.check.tintColor = active ? SGRAccent() : SGGrey();
            cell.check.accessibilityLabel = [NSString stringWithFormat:@"Show %@ above queue", buttonTitle(ident)];
            cell.check.accessibilityValue = shown ? @"On" : @"Off";

            cell.showsReorderControl = inlineOn;
            cell.userInteractionEnabled = inlineOn;
            cell.contentView.alpha = inlineOn ? 1.0 : 0.42;
            cell.selectionStyle = inlineOn ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
            return cell;
        }

        case SGRQueueSectionActions: {
            UITableViewCell *cell = SGDequeueCell(table, @"resetCell");
            SGFillCell(cell, @"Reset to defaults", nil, inlineOn ? SGRed() : SGGrey(), nil);
            cell.accessoryView = nil;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.userInteractionEnabled = inlineOn;
            cell.contentView.alpha = inlineOn ? 1.0 : 0.42;
            cell.selectionStyle = inlineOn ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
            cell.accessibilityTraits = inlineOn ? UIAccessibilityTraitButton : (UIAccessibilityTraitButton | UIAccessibilityTraitNotEnabled);
            return cell;
        }

        case SGRQueueSectionPodcasts:
            return [self switchCellForTable:table
                                 identifier:@"podcastSwitch"
                                      title:@"Podcast queue buttons"
                                   subtitle:nil
                                         on:SGRPlayerQueueShowPodcastButtons()
                                    enabled:inlineOn
                                     action:@selector(podcastSwitchToggled:)];

        case SGRQueueSectionDisplay: {
            if (path.row == 0) {
                return [self switchCellForTable:table
                                     identifier:@"displayCell"
                                          title:@"Separate Continue Playing"
                                       subtitle:@"Divide into user queue and Continue Playing"
                                             on:SGRPlayerQueueSeparateSections()
                                        enabled:inlineOn
                                         action:@selector(separateSectionsToggled:)];
            } else if (path.row == 1) {
                UITableViewCell *cell = SGDequeueCell(table, @"displayPickCell");
                NSString *sub = SGRPlayerQueueHistoryMode() == SGRQueueHistoryModeListeningHistory
                    ? @"History (Played during session)"
                    : @"Previous in context (Earlier tracks)";
                SGFillCell(cell, @"Top section", sub, inlineOn ? nil : SGGrey(), nil);
                cell.accessoryView = nil;
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.userInteractionEnabled = inlineOn;
                cell.contentView.alpha = 1.0;
                cell.alpha = inlineOn ? 1.0 : 0.42;
                cell.selectionStyle = inlineOn ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
                return cell;
            } else if (path.row == 2) {
                return [self switchCellForTable:table
                                     identifier:@"displayCell"
                                          title:@"Landscape queue"
                                       subtitle:@"Turn the phone with the queue open"
                                             on:SGFlag(SGRKeyQueueLandscape, YES)
                                        enabled:inlineOn
                                         action:@selector(landscapeQueueToggled:)];
            } else if (path.row == 3) {
                return [self switchCellForTable:table
                                     identifier:@"displayCell"
                                          title:@"AutoPlay tip"
                                       subtitle:@"Show the AutoPlay suggestion when the queue is empty"
                                             on:SGRPlayerQueueShowAutoplayTipEnabled()
                                        enabled:inlineOn
                                         action:@selector(autoplayTipToggled:)];
            }
            return [UITableViewCell new];
        }
    }
    return [UITableViewCell new];
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return [self inlineQueueOn] && path.section == SGRQueueSectionButtons;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return [self inlineQueueOn] && path.section == SGRQueueSectionButtons;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    if (to.section == SGRQueueSectionButtons) return to;
    NSInteger lastRow = MAX(0, (NSInteger)_entries.count - 1);
    return [NSIndexPath indexPathForRow:to.section < SGRQueueSectionButtons ? 0 : lastRow inSection:SGRQueueSectionButtons];
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    if (![self inlineQueueOn]) return;
    if (from.row < 0 || from.row >= (NSInteger)_entries.count || to.row < 0 || to.row >= (NSInteger)_entries.count) return;
    NSMutableDictionary *entry = _entries[(NSUInteger)from.row];
    [_entries removeObjectAtIndex:(NSUInteger)from.row];
    [_entries insertObject:entry atIndex:(NSUInteger)to.row];
    [self save];
}

- (void)toggleRow:(NSInteger)row {
    if (![self inlineQueueOn]) return;
    if (row < 0 || row >= (NSInteger)_entries.count) return;
    NSMutableDictionary *entry = _entries[(NSUInteger)row];
    BOOL isHidden = [entry[SGRQueueButtonHidden] boolValue];
    entry[SGRQueueButtonHidden] = isHidden ? @NO : @YES;
    [self save];
    [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:SGRQueueSectionButtons]] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)checkTapped:(UIButton *)check {
    if (![self inlineQueueOn]) return;
    UIView *view = check;
    while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
    NSIndexPath *path = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (path && path.section == SGRQueueSectionButtons) {
        [self toggleRow:path.row];
    }
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (![self inlineQueueOn]) return;
    if (path.section == SGRQueueSectionButtons) {
        [self toggleRow:path.row];
    } else if (path.section == SGRQueueSectionActions) {
        [self resetPrompt];
    } else if (path.section == SGRQueueSectionDisplay && path.row == 1) {
        [self pickHistoryMode];
    }
}

#pragma mark - Actions & Toggles

- (void)notifyQueuePrefsChanged {
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

- (void)musicSwitchToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueShowButtons, toggle.on);
    [self notifyQueuePrefsChanged];
    [self showChoices];
}

- (void)podcastSwitchToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueShowPodcastButtons, toggle.on);
    [self notifyQueuePrefsChanged];
}

- (void)inlineQueueToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueInline, toggle.on);
    [self notifyQueuePrefsChanged];
    [self showChoices];
    NSRange dependent = NSMakeRange(SGRQueueSectionMusicSwitch, SGRQueueSectionCount - SGRQueueSectionMusicSwitch);
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:dependent] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)separateSectionsToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueSeparateSections, toggle.on);
    [self notifyQueuePrefsChanged];
}

- (void)landscapeQueueToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueLandscape, toggle.on);
    [self notifyQueuePrefsChanged];
}

- (void)autoplayTipToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueShowAutoplayTip, toggle.on);
    [self notifyQueuePrefsChanged];
}

- (void)pickHistoryMode {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Top section"
                                                                   message:@"Choose what appears above Now Playing in the queue"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^selectMode)(NSInteger) = ^(NSInteger mode) {
        SGSetInt(SGRKeyQueueHistoryMode, mode);
        __strong typeof(weakSelf) s = weakSelf;
        [s notifyQueuePrefsChanged];
        [s.tableView reloadSections:[NSIndexSet indexSetWithIndex:SGRQueueSectionDisplay] withRowAnimation:UITableViewRowAnimationNone];
    };
    [sheet addAction:[UIAlertAction actionWithTitle:@"History (Session listening)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        selectMode(SGRQueueHistoryModeListeningHistory);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Previous in context (Album or playlist)" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
        selectMode(SGRQueueHistoryModePreviousTracks);
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        NSIndexPath *path = [NSIndexPath indexPathForRow:1 inSection:SGRQueueSectionDisplay];
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:path];
        pop.sourceView = cell ?: self.view;
        pop.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)resetPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset queue buttons"
                                                                  message:@"Buttons above the queue will return to their default order and visibility."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGSetEnabled(SGRKeyQueueShowAutoplay, YES);
        SGSetEnabled(SGRKeyQueueShowTransitions, YES);
        SGSetEnabled(SGRKeyQueueShowButtons, YES);
        SGSetEnabled(SGRKeyQueueShowPodcastButtons, YES);
        SGRSetQueueButtonsLayout(@[]);
        [weakSelf reload];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

UIViewController *SGRQueueSettingsPage(void) {
    return [SGRQueueSettingsController new];
}

NSArray<NSString *> *SGRQueueSearchTerms(void) {
    return @[
        @"Queue", @"Buttons above queue", @"Autoplay", @"AutoMix",
        @"Speed, pitch & reverb", @"SongDNA", @"Podcast queue buttons",
        @"Inline queue", @"Separate Continue Playing", @"Top section", @"Landscape queue", @"AutoPlay tip"
    ];
}
