// Configures the inline queue and its independent Music and Podcast button bars.

#import <UIKit/UIKit.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Redesigned/Kit/SGRTokens.h"
#import "Redesigned/Player/Player.h"

NSString *const SGRQueueButtonAutoplay   = @"autoplay";
NSString *const SGRQueueButtonAutoMix    = @"automix";
NSString *const SGRQueueButtonSleepTimer = @"sleepTimer";
NSString *const SGRQueueButtonSpeedPitch   = @"speedPitch";
NSString *const SGRQueueButtonAudioEffects = @"audioEffects";
NSString *const SGRQueueButtonSongDNA      = @"songDNA";

NSString *const SGRQueueButtonID     = @"id";
NSString *const SGRQueueButtonHidden = @"hidden";

typedef NS_ENUM(NSInteger, SGRQueueDomain) {
    SGRQueueDomainMusic = 0,
    SGRQueueDomainPodcast = 1,
};

#pragma mark - Capsule & Glyph Rendering

static void SGRWithKnockout(CGContextRef cg, BOOL active, void (^draw)(void)) {
    if (!active) {
        draw();
        return;
    }
    CGContextSaveGState(cg);
    CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
    CGContextBeginTransparencyLayer(cg, NULL);
    draw();
    CGContextEndTransparencyLayer(cg);
    CGContextRestoreGState(cg);
}

static void SGRDrawTransitionsCircles(CGContextRef cg, CGPoint center, BOOL active) {
    CGFloat leftX = center.x - 4.2, rightX = center.x + 4.2;
    SGRWithKnockout(cg, active, ^{
        // Inner transparency layer lets the right disc occlude the left ring's overlapping arc.
        CGContextBeginTransparencyLayer(cg, NULL);
        UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                                radius:5.6 startAngle:0 endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES];
        leftRing.lineWidth = 2.0;
        [[UIColor colorWithWhite:active ? 0.0 : 1.0 alpha:0.58] setStroke];
        [leftRing stroke];

        CGContextSetBlendMode(cg, kCGBlendModeClear);
        [[UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                        radius:7.2 startAngle:0 endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES] fill];

        CGContextSetBlendMode(cg, kCGBlendModeNormal);
        UIBezierPath *rightDonut = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                                  radius:6.6 startAngle:0 endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES];
        [rightDonut appendPath:[[UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                               radius:2.2 startAngle:0 endAngle:(CGFloat)(M_PI * 2.0) clockwise:YES] bezierPathByReversingPath]];
        [[UIColor colorWithWhite:active ? 0.0 : 1.0 alpha:1.0] setFill];
        [rightDonut fill];
        CGContextEndTransparencyLayer(cg);
    });
}

static UIImage *transitionsMenuGlyph(void) {
    static UIImage *glyph;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGSize sz = CGSizeMake(24.0, 24.0);
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.opaque = NO;
        UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            SGRDrawTransitionsCircles(ctx.CGContext, CGPointMake(12.0, 12.0), NO);
        }];
        glyph = [img imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    });
    return glyph;
}

static void SGRDrawSymbolGlyph(CGContextRef cg, CGPoint center, NSString *name, NSString *fallback, CGFloat pt, BOOL active) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightSemibold];
    UIImage *sym = (name.length ? [UIImage systemImageNamed:name withConfiguration:cfg] : nil)
                ?: (fallback.length ? [UIImage systemImageNamed:fallback withConfiguration:cfg] : nil);
    if (!sym) return;
    sym = [sym imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
    CGRect r = CGRectMake(center.x - sym.size.width * 0.5, center.y - sym.size.height * 0.5, sym.size.width, sym.size.height);
    SGRWithKnockout(cg, active, ^{ [sym drawInRect:r blendMode:kCGBlendModeNormal alpha:1.0]; });
}

UIImage *SGRRenderQueuePillImage(CGSize size, BOOL active, NSString *symbolName, NSString *text, BOOL isTransitionsGlyph, BOOL isSongDNAGlyph) {
    if (size.width < 10.0 || size.height < 10.0) size = CGSizeMake(72.5, 38.0);
    static NSCache<NSString *, UIImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.countLimit = 64; });

    NSString *key = [NSString stringWithFormat:@"%.1fx%.1f|%d|%@|%@|%d|%d",
                     size.width, size.height, active, symbolName ?: @"", text ?: @"", isTransitionsGlyph, isSongDNAGlyph];
    UIImage *cached = [cache objectForKey:key];
    if (cached) return cached;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
    fmt.opaque = NO;
    UIImage *rendered = [[[[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        [[UIColor colorWithWhite:1.0 alpha:active ? 0.72 : 0.12] setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height) cornerRadius:size.height * 0.5] fill];

        CGPoint center = CGPointMake(size.width * 0.5, size.height * 0.5);
        if (isTransitionsGlyph) {
            SGRDrawTransitionsCircles(cg, center, active);
        } else if (isSongDNAGlyph) {
            SGRDrawSymbolGlyph(cg, center, @"dna", @"waveform.path.ecg", 16.0, active);
        } else if (text.length) {
            UIFont *font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightBold];
            CGSize sz = [text sizeWithAttributes:@{ NSFontAttributeName: font }];
            CGRect r = CGRectMake(round(center.x - sz.width * 0.5), round(center.y - sz.height * 0.5), sz.width, sz.height);
            NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: active ? UIColor.blackColor : UIColor.whiteColor };
            SGRWithKnockout(cg, active, ^{ [text drawInRect:r withAttributes:attrs]; });
        } else if (symbolName.length) {
            SGRDrawSymbolGlyph(cg, center, symbolName, nil, [symbolName isEqualToString:@"infinity"] ? 16.2 : 16.0, active);
        }
    }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];

    if (rendered) [cache setObject:rendered forKey:key];
    return rendered;
}

#pragma mark - Button Catalog & Shared Layout Persistence

static NSArray<NSString *> *knownButtonIDs(SGRQueueDomain domain) {
    return domain == SGRQueueDomainPodcast
        ? @[SGRQueueButtonSleepTimer, SGRQueueButtonSpeedPitch, SGRQueueButtonAudioEffects]
        : @[SGRQueueButtonAutoplay, SGRQueueButtonAutoMix, SGRQueueButtonSleepTimer, SGRQueueButtonSpeedPitch, SGRQueueButtonSongDNA];
}

static NSString *layoutKey(SGRQueueDomain domain) {
    return domain == SGRQueueDomainPodcast ? SGRKeyQueuePodcastButtonsLayout : SGRKeyQueueButtonsLayout;
}

static NSString *showKey(SGRQueueDomain domain) {
    return domain == SGRQueueDomainPodcast ? SGRKeyQueueShowPodcastButtons : SGRKeyQueueShowButtons;
}

static NSArray<NSDictionary *> *defaultLayout(SGRQueueDomain domain) {
    if (domain == SGRQueueDomainPodcast) {
        return @[
            @{ SGRQueueButtonID: SGRQueueButtonSleepTimer,   SGRQueueButtonHidden: @NO },
            @{ SGRQueueButtonID: SGRQueueButtonSpeedPitch,   SGRQueueButtonHidden: @NO },
            @{ SGRQueueButtonID: SGRQueueButtonAudioEffects, SGRQueueButtonHidden: @YES },
        ];
    }
    return @[
        @{ SGRQueueButtonID: SGRQueueButtonAutoplay,   SGRQueueButtonHidden: @(!SGFlag(SGRKeyQueueShowAutoplay, YES)) },
        @{ SGRQueueButtonID: SGRQueueButtonAutoMix,    SGRQueueButtonHidden: @(!SGFlag(SGRKeyQueueShowTransitions, YES)) },
        @{ SGRQueueButtonID: SGRQueueButtonSleepTimer, SGRQueueButtonHidden: @YES },
        @{ SGRQueueButtonID: SGRQueueButtonSpeedPitch, SGRQueueButtonHidden: @YES },
        @{ SGRQueueButtonID: SGRQueueButtonSongDNA,    SGRQueueButtonHidden: @YES },
    ];
}

static void notifyQueuePrefsChanged(void) {
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

static NSArray<NSDictionary *> *loadLayout(SGRQueueDomain domain) {
    NSArray *stored = [NSUserDefaults.standardUserDefaults arrayForKey:layoutKey(domain)];
    if (![stored isKindOfClass:NSArray.class] || !stored.count) return defaultLayout(domain);

    NSArray<NSString *> *order = knownButtonIDs(domain);
    NSMutableSet<NSString *> *remaining = [NSMutableSet setWithArray:order];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:order.count];
    for (id item in stored) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *ident = item[SGRQueueButtonID];
        if (![ident isKindOfClass:NSString.class] || ![remaining containsObject:ident]) continue;
        [remaining removeObject:ident];
        [out addObject:item];
    }
    for (NSString *missing in order) {
        if ([remaining containsObject:missing]) {
            [out addObject:@{ SGRQueueButtonID: missing, SGRQueueButtonHidden: @YES }];
        }
    }
    return out;
}

static void saveLayout(SGRQueueDomain domain, NSArray<NSDictionary *> *layout) {
    if (!layout.count) layout = defaultLayout(domain);
    NSString *key = layoutKey(domain);
    NSArray *existing = [NSUserDefaults.standardUserDefaults arrayForKey:key];
    if (![existing isEqual:layout]) {
        [NSUserDefaults.standardUserDefaults setObject:layout forKey:key];
    }
    if (domain == SGRQueueDomainMusic) {
        BOOL autoplay = YES, autoMix = YES;
        for (NSDictionary *item in layout) {
            NSString *ident = item[SGRQueueButtonID];
            BOOL hidden = [item[SGRQueueButtonHidden] boolValue];
            if ([ident isEqualToString:SGRQueueButtonAutoplay]) autoplay = !hidden;
            else if ([ident isEqualToString:SGRQueueButtonAutoMix]) autoMix = !hidden;
        }
        SGSetEnabled(SGRKeyQueueShowAutoplay, autoplay);
        SGSetEnabled(SGRKeyQueueShowTransitions, autoMix);
    }
    notifyQueuePrefsChanged();
}

static void setButtonVisible(SGRQueueDomain domain, NSString *buttonID, BOOL visible) {
    if (!buttonID.length) return;
    NSArray<NSDictionary *> *current = loadLayout(domain);
    NSMutableArray<NSDictionary *> *updated = [NSMutableArray arrayWithCapacity:current.count];
    for (NSDictionary *item in current) {
        NSMutableDictionary *m = [item mutableCopy];
        if ([m[SGRQueueButtonID] isEqualToString:buttonID]) m[SGRQueueButtonHidden] = @(!visible);
        [updated addObject:m];
    }
    saveLayout(domain, updated);
}

static NSArray<NSString *> *activeButtonIDs(SGRQueueDomain domain) {
    if (!SGFlag(showKey(domain), YES)) return @[];
    NSMutableArray<NSString *> *active = [NSMutableArray array];
    for (NSDictionary *item in loadLayout(domain)) {
        NSString *ident = item[SGRQueueButtonID];
        if (ident.length && ![item[SGRQueueButtonHidden] boolValue]) [active addObject:ident];
    }
    return [active copy];
}

BOOL SGRPlayerQueueShowMusicButtons(void)   { return SGFlag(SGRKeyQueueShowButtons, YES); }
BOOL SGRPlayerQueueShowPodcastButtons(void) { return SGFlag(SGRKeyQueueShowPodcastButtons, YES); }

NSArray<NSDictionary *> *SGRQueueButtonsLayout(void)              { return loadLayout(SGRQueueDomainMusic); }
void SGRSetQueueButtonsLayout(NSArray<NSDictionary *> *layout)    { saveLayout(SGRQueueDomainMusic, layout); }
void SGRSetQueueButtonVisible(NSString *buttonID, BOOL visible)   { setButtonVisible(SGRQueueDomainMusic, buttonID, visible); }
NSArray<NSString *> *SGRQueueActiveMusicButtonIDs(void)           { return activeButtonIDs(SGRQueueDomainMusic); }

NSArray<NSDictionary *> *SGRQueuePodcastButtonsLayout(void)             { return loadLayout(SGRQueueDomainPodcast); }
void SGRSetQueuePodcastButtonsLayout(NSArray<NSDictionary *> *layout)   { saveLayout(SGRQueueDomainPodcast, layout); }
void SGRSetQueuePodcastButtonVisible(NSString *buttonID, BOOL visible)  { setButtonVisible(SGRQueueDomainPodcast, buttonID, visible); }
NSArray<NSString *> *SGRQueueActivePodcastButtonIDs(void)               { return activeButtonIDs(SGRQueueDomainPodcast); }

static NSDictionary *buttonMeta(NSString *ident, SGRQueueDomain domain) {
    BOOL pod = (domain == SGRQueueDomainPodcast);
    if ([ident isEqualToString:SGRQueueButtonAutoplay])   return @{ @"t": SGL(@"AutoPlay"), @"s": SGL(@"Similar songs after queue"), @"g": @"infinity" };
    if ([ident isEqualToString:SGRQueueButtonAutoMix])    return @{ @"t": SGL(@"AutoMix"), @"s": SGL(@"Transitions and crossfade"), @"g": @"__transitions__" };
    if ([ident isEqualToString:SGRQueueButtonSleepTimer]) return @{ @"t": SGL(@"Sleep timer"), @"s": pod ? SGL(@"Pause after a timer or episode") : SGL(@"Pause after a timer or track"), @"g": @"moon.zzz" };
    if ([ident isEqualToString:SGRQueueButtonSpeedPitch]) return pod
        ? @{ @"t": SGL(@"Playback speed"), @"s": SGL(@"Episode playback rate"), @"g": @"speedometer" }
        : @{ @"t": SGL(@"Speed, pitch & reverb"), @"s": SGL(@"Audio effects"), @"g": @"slider.horizontal.3" };
    if ([ident isEqualToString:SGRQueueButtonAudioEffects]) {
        return @{ @"t": SGL(@"Speed, pitch & reverb"), @"s": SGL(@"Audio effects"), @"g": @"slider.horizontal.3" };
    }
    if ([ident isEqualToString:SGRQueueButtonSongDNA])    return @{ @"t": SGL(@"SongDNA"), @"s": SGL(@"Key, tempo, energy and mood"), @"g": @"dna" };
    return @{ @"t": ident ?: @"", @"s": @"", @"g": @"" };
}

static UIImage *buttonGlyph(NSString *ident, SGRQueueDomain domain) {
    NSString *name = buttonMeta(ident, domain)[@"g"];
    if ([name isEqualToString:@"__transitions__"]) return transitionsMenuGlyph();
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightRegular];
    UIImage *sym = name.length ? [UIImage systemImageNamed:name withConfiguration:cfg] : nil;
    if (!sym && [ident isEqualToString:SGRQueueButtonSpeedPitch]) {
        sym = [UIImage systemImageNamed:@"gauge.with.dots.needle.bottom.50percent" withConfiguration:cfg]
           ?: [UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:cfg];
    } else if (!sym && [ident isEqualToString:SGRQueueButtonSongDNA]) {
        sym = [UIImage systemImageNamed:@"waveform.path.ecg" withConfiguration:cfg];
    }
    return sym;
}

#pragma mark - Live Queue Pills Preview View

@interface SGRQueuePillsPreview : UIView
- (void)showButtons:(NSArray<NSDictionary *> *)entries
             domain:(SGRQueueDomain)domain
        modeEnabled:(BOOL)modeEnabled
      inlineEnabled:(BOOL)inlineEnabled;
@end

@implementation SGRQueuePillsPreview {
    NSMutableArray<UIImageView *> *_pillViews;
    NSArray<NSString *> *_shownIDs;
    UILabel *_hiddenLabel;
    UILabel *_hintLabel;
    UIView *_card;
    CGFloat _lastPillWidth;
    SGRQueueDomain _domain;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _card = [UIView new];
    _card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    _card.layer.cornerRadius = 22;
    _card.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_card];

    _pillViews = [NSMutableArray arrayWithCapacity:7];
    for (NSUInteger i = 0; i < 7; i++) {
        UIImageView *iv = [UIImageView new];
        iv.contentMode = UIViewContentModeCenter;
        [_card addSubview:iv];
        [_pillViews addObject:iv];
    }

    _hiddenLabel = [UILabel new];
    _hiddenLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    _hiddenLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    _hiddenLabel.textAlignment = NSTextAlignmentCenter;
    _hiddenLabel.hidden = YES;
    [_card addSubview:_hiddenLabel];

    _hintLabel = [UILabel new];
    _hintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.52];
    _hintLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel.numberOfLines = 0;
    [self addSubview:_hintLabel];
    return self;
}

- (CGFloat)pillWidthForCardWidth:(CGFloat)cardW count:(NSUInteger)count outGap:(CGFloat *)outGap {
    CGFloat gap = (count >= 7) ? 6.0 : (count == 6 ? 8.0 : (count == 5 ? 10.0 : 12.0));
    if (outGap) *outGap = gap;
    if (!count) return 0.0;
    return floor(((cardW - 24.0 - gap * (count - 1)) / (CGFloat)count) * 4.0) * 0.25;
}

- (void)renderPillsWithWidth:(CGFloat)pillW {
    CGSize sz = CGSizeMake(pillW > 10.0 ? pillW : 56.0, 38.0);
    _lastPillWidth = sz.width;
    BOOL pod = (_domain == SGRQueueDomainPodcast);
    for (NSUInteger i = 0; i < _pillViews.count; i++) {
        UIImageView *iv = _pillViews[i];
        if (i >= _shownIDs.count) { iv.hidden = YES; continue; }
        iv.hidden = NO;
        NSString *ident = _shownIDs[i];
        if (pod && [ident isEqualToString:SGRQueueButtonSpeedPitch]) {
            iv.image = SGRRenderQueuePillImage(sz, NO, nil, @"1x", NO, NO);
            continue;
        }
        BOOL isShuffle = !pod && [ident isEqualToString:@"shuffle"];
        BOOL isRepeat  = !pod && [ident isEqualToString:@"repeat"];
        BOOL isTrans   = !pod && [ident isEqualToString:SGRQueueButtonAutoMix];
        BOOL isDNA     = !pod && [ident isEqualToString:SGRQueueButtonSongDNA];
        NSString *sym = isShuffle ? @"shuffle"
                      : isRepeat ? @"repeat"
                      : [ident isEqualToString:SGRQueueButtonAutoplay] ? @"infinity"
                      : [ident isEqualToString:SGRQueueButtonSleepTimer] ? @"moon.zzz"
                      : ([ident isEqualToString:SGRQueueButtonSpeedPitch] || [ident isEqualToString:SGRQueueButtonAudioEffects]) ? @"slider.horizontal.3" : nil;
        BOOL active = !pod && (isShuffle || [ident isEqualToString:SGRQueueButtonAutoplay] || isTrans);
        iv.image = SGRRenderQueuePillImage(sz, active, sym, nil, isTrans, isDNA);
    }
}

- (void)showButtons:(NSArray<NSDictionary *> *)entries
             domain:(SGRQueueDomain)domain
        modeEnabled:(BOOL)modeEnabled
      inlineEnabled:(BOOL)inlineEnabled {
    _domain = domain;
    BOOL pod = (domain == SGRQueueDomainPodcast);
    BOOL hideOuter = pod ? SGRPlayerHidePodcastOuterControlsEnabled() : SGRPlayerHideOuterControlsEnabled();
    _card.alpha = inlineEnabled ? 1.0 : 0.42;

    if (!inlineEnabled) {
        _shownIDs = @[];
        _hiddenLabel.text = SGL(@"Inline queue off");
        _hiddenLabel.hidden = NO;
        _hintLabel.text = SGL(@"Turn on Inline queue to use these settings.");
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        [self setNeedsLayout];
        return;
    }

    if (!modeEnabled) {
        NSMutableArray<NSString *> *forcedOuter = [NSMutableArray array];
        if (hideOuter) {
            if (pod) {
                [forcedOuter addObject:SGRQueueButtonSleepTimer];
                [forcedOuter addObject:SGRQueueButtonSpeedPitch];
            } else {
                [forcedOuter addObject:@"shuffle"];
                [forcedOuter addObject:@"repeat"];
            }
        }
        _shownIDs = [forcedOuter copy];
        _hiddenLabel.text = SGL(@"Buttons hidden");
        _hiddenLabel.hidden = (_shownIDs.count > 0);
        _hintLabel.text = hideOuter
            ? SGL(@"Hidden in Player settings, so shown here.")
            : SGL(@"Turn on Buttons above queue to show them.");
        if (_shownIDs.count == 0) {
            for (UIImageView *iv in _pillViews) iv.hidden = YES;
        } else {
            CGFloat w = self.bounds.size.width;
            CGFloat pillW = (w > 40.0) ? [self pillWidthForCardWidth:w - 32.0 count:MIN(_pillViews.count, _shownIDs.count) outGap:NULL] : _lastPillWidth;
            [self renderPillsWithWidth:pillW];
        }
        [self setNeedsLayout];
        return;
    }

    NSMutableArray<NSString *> *shown = [NSMutableArray array];
    if (!pod && hideOuter) {
        [shown addObject:@"shuffle"];
        [shown addObject:@"repeat"];
    }
    for (NSDictionary *item in entries) {
        NSString *ident = item[SGRQueueButtonID];
        if (ident.length && ![item[SGRQueueButtonHidden] boolValue]) [shown addObject:ident];
    }
    if (pod && hideOuter) {
        if (![shown containsObject:SGRQueueButtonSleepTimer]) [shown addObject:SGRQueueButtonSleepTimer];
        if (![shown containsObject:SGRQueueButtonSpeedPitch]) [shown addObject:SGRQueueButtonSpeedPitch];
    }

    _hintLabel.text = hideOuter
        ? SGL(@"Hidden in Player settings, so shown here.")
        : (pod ? SGL(@"Sleep timer and Speed join here when hidden or in landscape.")
               : SGL(@"Shuffle and Repeat join here when hidden or in landscape."));
    _shownIDs = [shown copy];
    _hiddenLabel.text = SGL(@"No buttons selected");
    _hiddenLabel.hidden = shown.count > 0;
    if (!shown.count) {
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
    } else {
        CGFloat w = self.bounds.size.width;
        CGFloat pillW = (w > 40.0) ? [self pillWidthForCardWidth:w - 32.0 count:MIN(_pillViews.count, shown.count) outGap:NULL] : _lastPillWidth;
        [self renderPillsWithWidth:pillW];
    }
    [self setNeedsLayout];
}

- (CGFloat)hintHeightForWidth:(CGFloat)width {
    if (!_hintLabel.text.length || width <= 40.0) return 0.0;
    return ceil([_hintLabel sizeThatFits:CGSizeMake(width - 44.0, CGFLOAT_MAX)].height);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    if (w <= 40.0) return;
    _card.frame = CGRectMake(16, 6, w - 32, 58.0);
    _hiddenLabel.frame = _card.bounds;
    _hintLabel.frame = CGRectMake(22, CGRectGetMaxY(_card.frame) + 7.0, w - 44.0, [self hintHeightForWidth:w]);

    NSUInteger activeCount = MIN(_pillViews.count, _shownIDs.count);
    if (!activeCount) return;
    CGFloat gap = 12.0;
    CGFloat pillW = [self pillWidthForCardWidth:_card.bounds.size.width count:activeCount outGap:&gap];
    if (fabs(pillW - _lastPillWidth) >= 0.25) [self renderPillsWithWidth:pillW];
    for (NSUInteger i = 0; i < activeCount; i++) {
        _pillViews[i].frame = CGRectMake(12.0 + i * (pillW + gap), 10.0, pillW, 38.0);
    }
}

- (CGSize)sizeThatFits:(CGSize)size {
    CGFloat hintH = [self hintHeightForWidth:size.width];
    return CGSizeMake(size.width, 68.0 + (hintH > 0.0 ? hintH + 8.0 : 0.0));
}

@end

#pragma mark - Queue Button Cell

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
    _check.frame = CGRectMake(4, (self.contentView.bounds.size.height - 44) * 0.5, 44, 44);
}

@end

#pragma mark - Queue Settings Controller

typedef NS_ENUM(NSInteger, SGRQueueSection) {
    SGRQueueSectionMaster = 0,
    SGRQueueSectionMusicPreview,
    SGRQueueSectionMusicControls,
    SGRQueueSectionPodcastPreview,
    SGRQueueSectionPodcastControls,
    SGRQueueSectionDisplay,
    SGRQueueSectionCount,
};

@interface SGRQueueSettingsController : SGPage
@end

@implementation SGRQueueSettingsController {
    NSMutableArray<NSMutableDictionary *> *_entries[2];
    SGRQueuePillsPreview *_previews[2];
    id _outerControlsObserver;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = SGL(@"Queue");
    return self;
}

- (void)dealloc {
    if (_outerControlsObserver) [NSNotificationCenter.defaultCenter removeObserver:_outerControlsObserver];
}

- (BOOL)inlineQueueOn { return SGFlag(SGRKeyQueueInline, YES); }

- (BOOL)domainForSection:(NSInteger)section outDomain:(SGRQueueDomain *)outDomain {
    if (section == SGRQueueSectionMusicControls || section == SGRQueueSectionMusicPreview) {
        if (outDomain) *outDomain = SGRQueueDomainMusic;
        return YES;
    }
    if (section == SGRQueueSectionPodcastControls || section == SGRQueueSectionPodcastPreview) {
        if (outDomain) *outDomain = SGRQueueDomainPodcast;
        return YES;
    }
    return NO;
}

- (NSInteger)controlsSectionForDomain:(SGRQueueDomain)domain {
    return domain == SGRQueueDomainPodcast ? SGRQueueSectionPodcastControls : SGRQueueSectionMusicControls;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;
    _previews[0] = [SGRQueuePillsPreview new];
    _previews[1] = [SGRQueuePillsPreview new];

    __weak typeof(self) weakSelf = self;
    _outerControlsObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:SGRPlayerOuterControlsVisibilityDidChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(self) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf updatePreviews];
            [strongSelf.tableView beginUpdates];
            [strongSelf.tableView endUpdates];
        });
    }];
    [self reload];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)viewDidLayoutSubviews { [super viewDidLayoutSubviews]; SGInsetForBars(self.tableView); }

- (void)reload {
    for (NSInteger d = 0; d < 2; d++) {
        NSArray<NSDictionary *> *raw = loadLayout((SGRQueueDomain)d);
        NSMutableArray<NSMutableDictionary *> *mut = [NSMutableArray arrayWithCapacity:raw.count];
        for (NSDictionary *item in raw) [mut addObject:[item mutableCopy]];
        _entries[d] = mut;
    }
    [self updatePreviews];
    [self.tableView reloadData];
}

- (void)updatePreviews {
    BOOL inlineOn = [self inlineQueueOn];
    for (NSInteger d = 0; d < 2; d++) {
        [_previews[d] showButtons:_entries[d]
                           domain:(SGRQueueDomain)d
                      modeEnabled:SGFlag(showKey((SGRQueueDomain)d), YES)
                    inlineEnabled:inlineOn];
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)table { return SGRQueueSectionCount; }

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionMaster:          return 1;
        case SGRQueueSectionMusicPreview:    return 1;
        case SGRQueueSectionMusicControls:   return (NSInteger)(2 + _entries[SGRQueueDomainMusic].count);
        case SGRQueueSectionPodcastPreview:  return 1;
        case SGRQueueSectionPodcastControls: return (NSInteger)(2 + _entries[SGRQueueDomainPodcast].count);
        case SGRQueueSectionDisplay:         return 4;
        default: return 0;
    }
}

- (NSString *)headerFor:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionMusicPreview:    return @"Music preview";
        case SGRQueueSectionMusicControls:   return @"Music buttons";
        case SGRQueueSectionPodcastPreview:  return @"Podcast preview";
        case SGRQueueSectionPodcastControls: return @"Podcast buttons";
        case SGRQueueSectionDisplay:         return @"Display";
        default: return nil;
    }
}

- (NSString *)footerFor:(NSInteger)section {
    switch (section) {
        case SGRQueueSectionMaster:
            return SGL(@"Replaces Spotify's queue sheet with an inline queue.");
        case SGRQueueSectionMusicControls:
            return SGL(@"Drag to reorder, tap a checkmark to show or hide.");
        case SGRQueueSectionPodcastControls:
            return SGL(@"Drag to reorder, tap a checkmark to show or hide.");
        default: return nil;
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

- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if ((path.section == SGRQueueSectionMusicPreview || path.section == SGRQueueSectionPodcastPreview) &&
        [self domainForSection:path.section outDomain:&domain]) {
        return [_previews[domain] sizeThatFits:CGSizeMake(table.bounds.size.width, CGFLOAT_MAX)].height;
    }
    return UITableViewAutomaticDimension;
}

- (UITableViewCell *)switchCell:(UITableView *)table id:(NSString *)ident title:(NSString *)title sub:(NSString *)sub on:(BOOL)on enabled:(BOOL)enabled action:(SEL)action {
    UITableViewCell *cell = SGDequeueCell(table, ident);
    SGFillCell(cell, title, sub, enabled ? nil : SGGrey(), nil);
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

- (UITableViewCell *)previewCell:(UITableView *)table domain:(SGRQueueDomain)domain {
    NSString *ident = domain == SGRQueueDomainPodcast ? @"podcastPreviewCell" : @"musicPreviewCell";
    UITableViewCell *cell = SGDequeueCell(table, ident);
    cell.backgroundColor = UIColor.clearColor;
    cell.contentView.backgroundColor = UIColor.clearColor;
    if (@available(iOS 14.0, *)) cell.backgroundConfiguration = [UIBackgroundConfiguration clearConfiguration];
    SGRQueuePillsPreview *preview = _previews[domain];
    if (preview.superview != cell.contentView) {
        [preview removeFromSuperview];
        [cell.contentView addSubview:preview];
    }
    preview.frame = cell.contentView.bounds;
    preview.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.userInteractionEnabled = NO;
    cell.separatorInset = UIEdgeInsetsMake(0, 10000, 0, 0);
    return cell;
}

- (UITableViewCell *)buttonCell:(UITableView *)table domain:(SGRQueueDomain)domain row:(NSInteger)row inlineOn:(BOOL)inlineOn {
    NSArray<NSMutableDictionary *> *entries = _entries[domain];
    BOOL pod = (domain == SGRQueueDomainPodcast);
    if (row == 0) {
        return [self switchCell:table
                             id:pod ? @"podcastSwitch" : @"musicSwitch"
                          title:SGL(@"Buttons above queue") sub:nil
                             on:SGFlag(showKey(domain), YES)
                        enabled:inlineOn
                         action:pod ? @selector(podcastSwitchToggled:) : @selector(musicSwitchToggled:)];
    }
    if (row == (NSInteger)entries.count + 1) {
        UITableViewCell *cell = SGDequeueCell(table, pod ? @"resetPodcastCell" : @"resetMusicCell");
        SGFillCell(cell, pod ? SGL(@"Reset podcast buttons") : SGL(@"Reset music buttons"), nil, inlineOn ? SGRed() : SGGrey(), nil);
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.userInteractionEnabled = inlineOn;
        cell.contentView.alpha = inlineOn ? 1.0 : 0.42;
        cell.selectionStyle = inlineOn ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
        cell.accessibilityTraits = inlineOn ? UIAccessibilityTraitButton : (UIAccessibilityTraitButton | UIAccessibilityTraitNotEnabled);
        return cell;
    }

    NSDictionary *entry = entries[(NSUInteger)(row - 1)];
    NSString *ident = entry[SGRQueueButtonID];
    NSDictionary *meta = buttonMeta(ident, domain);
    BOOL shown = ![entry[SGRQueueButtonHidden] boolValue];
    BOOL active = inlineOn && SGFlag(showKey(domain), YES);

    NSString *reuse = pod ? @"podcastButtonCell" : @"musicButtonCell";
    SGRQueueButtonCell *cell = [table dequeueReusableCellWithIdentifier:reuse]
        ?: [[SGRQueueButtonCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
    SGFillCell(cell, meta[@"t"], meta[@"s"], (active && shown) ? nil : SGGrey(), nil);

    UIListContentConfiguration *content = (UIListContentConfiguration *)cell.contentConfiguration;
    content.image = buttonGlyph(ident, domain);
    content.imageProperties.tintColor = (active && shown) ? UIColor.whiteColor : SGGrey();
    content.imageProperties.maximumSize = CGSizeMake(24, 24);
    content.imageProperties.reservedLayoutSize = CGSizeMake(28, 28);
    content.imageToTextPadding = 12;
    NSDirectionalEdgeInsets margins = content.directionalLayoutMargins;
    margins.leading = 52;
    content.directionalLayoutMargins = margins;
    cell.contentConfiguration = content;
    cell.separatorInset = UIEdgeInsetsMake(0, 52, 0, 0);

    [cell.check removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
    [cell.check addTarget:self action:@selector(checkTapped:) forControlEvents:UIControlEventTouchUpInside];
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular];
    [cell.check setImage:[UIImage systemImageNamed:shown ? @"checkmark.circle.fill" : @"circle" withConfiguration:symCfg] forState:UIControlStateNormal];
    cell.check.enabled = active;
    cell.check.tintColor = (active && shown) ? SGRAccent() : SGGrey();
    cell.check.accessibilityLabel = [NSString stringWithFormat:SGL(@"Show %@ above queue"), meta[@"t"]];
    cell.check.accessibilityValue = shown ? SGL(@"On") : SGL(@"Off");

    cell.showsReorderControl = active;
    cell.userInteractionEnabled = active;
    cell.contentView.alpha = active ? 1.0 : 0.42;
    cell.selectionStyle = active ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    BOOL inlineOn = [self inlineQueueOn];
    SGRQueueDomain domain = SGRQueueDomainMusic;
    switch (path.section) {
        case SGRQueueSectionMaster:
            return [self switchCell:table id:@"masterSwitch" title:SGL(@"Inline queue") sub:nil on:inlineOn enabled:YES action:@selector(inlineQueueToggled:)];
        case SGRQueueSectionMusicPreview:
        case SGRQueueSectionPodcastPreview:
            [self domainForSection:path.section outDomain:&domain];
            return [self previewCell:table domain:domain];
        case SGRQueueSectionMusicControls:
        case SGRQueueSectionPodcastControls:
            [self domainForSection:path.section outDomain:&domain];
            return [self buttonCell:table domain:domain row:path.row inlineOn:inlineOn];
        case SGRQueueSectionDisplay:
            switch (path.row) {
                case 0: return [self switchCell:table id:@"display0" title:SGL(@"Separate Continue Playing") sub:SGL(@"Split queued and upcoming tracks") on:SGRPlayerQueueSeparateSections() enabled:inlineOn action:@selector(separateSectionsToggled:)];
                case 1: {
                    UITableViewCell *cell = SGDequeueCell(table, @"displayPickCell");
                    NSString *sub = SGRPlayerQueueHistoryMode() == SGRQueueHistoryModeListeningHistory ? SGL(@"History") : SGL(@"Previous in context");
                    SGFillCell(cell, SGL(@"Top section"), sub, inlineOn ? nil : SGGrey(), nil);
                    cell.accessoryView = nil;
                    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                    cell.userInteractionEnabled = inlineOn;
                    cell.contentView.alpha = inlineOn ? 1.0 : 0.42;
                    cell.selectionStyle = inlineOn ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
                    cell.accessibilityTraits = inlineOn ? UIAccessibilityTraitButton : (UIAccessibilityTraitButton | UIAccessibilityTraitNotEnabled);
                    return cell;
                }
                case 2: return [self switchCell:table id:@"display2" title:SGL(@"Landscape queue") sub:SGL(@"Sideways with queue open") on:SGFlag(SGRKeyQueueLandscape, YES) enabled:inlineOn action:@selector(landscapeQueueToggled:)];
                case 3: return [self switchCell:table id:@"display3" title:SGL(@"AutoPlay tip") sub:SGL(@"Hint when empty and off") on:SGRPlayerQueueShowAutoplayTipEnabled() enabled:inlineOn action:@selector(autoplayTipToggled:)];
            }
            break;
    }
    return [UITableViewCell new];
}

#pragma mark - Reordering & Editing

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if (![self inlineQueueOn] || (path.section != SGRQueueSectionMusicControls && path.section != SGRQueueSectionPodcastControls)) return NO;
    [self domainForSection:path.section outDomain:&domain];
    return SGFlag(showKey(domain), YES) && path.row >= 1 && path.row <= (NSInteger)_entries[domain].count;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path { return [self tableView:table canMoveRowAtIndexPath:path]; }
- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path { return UITableViewCellEditingStyleNone; }
- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path { return NO; }

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if (![self domainForSection:from.section outDomain:&domain]) return from;
    NSInteger count = (NSInteger)_entries[domain].count;
    NSInteger row = (to.section != from.section) ? (to.section < from.section ? 1 : count) : MIN(MAX(to.row, 1), count);
    return [NSIndexPath indexPathForRow:row inSection:from.section];
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if (![self inlineQueueOn] || from.section != to.section || ![self domainForSection:from.section outDomain:&domain]) return;
    NSMutableArray<NSMutableDictionary *> *entries = _entries[domain];
    NSInteger fi = from.row - 1, ti = to.row - 1;
    if (fi < 0 || fi >= (NSInteger)entries.count || ti < 0 || ti >= (NSInteger)entries.count) return;
    NSMutableDictionary *item = entries[(NSUInteger)fi];
    [entries removeObjectAtIndex:(NSUInteger)fi];
    [entries insertObject:item atIndex:(NSUInteger)ti];
    saveLayout(domain, entries);
    [self updatePreviews];
}

#pragma mark - Toggles & Prompts

- (void)toggleDomain:(SGRQueueDomain)domain entryIndex:(NSInteger)idx {
    if (![self inlineQueueOn] || !SGFlag(showKey(domain), YES)) return;
    NSMutableArray<NSMutableDictionary *> *entries = _entries[domain];
    if (idx < 0 || idx >= (NSInteger)entries.count) return;
    entries[(NSUInteger)idx][SGRQueueButtonHidden] = @(!([entries[(NSUInteger)idx][SGRQueueButtonHidden] boolValue]));
    saveLayout(domain, entries);
    [self updatePreviews];
    NSIndexPath *path = [NSIndexPath indexPathForRow:idx + 1 inSection:[self controlsSectionForDomain:domain]];
    [self.tableView reloadRowsAtIndexPaths:@[path] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)checkTapped:(UIButton *)check {
    UIView *v = check;
    while (v && ![v isKindOfClass:UITableViewCell.class]) v = v.superview;
    NSIndexPath *path = v ? [self.tableView indexPathForCell:(UITableViewCell *)v] : nil;
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if (path && [self domainForSection:path.section outDomain:&domain]) {
        [self toggleDomain:domain entryIndex:path.row - 1];
    }
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (![self inlineQueueOn]) return;
    SGRQueueDomain domain = SGRQueueDomainMusic;
    if ((path.section == SGRQueueSectionMusicControls || path.section == SGRQueueSectionPodcastControls) &&
        [self domainForSection:path.section outDomain:&domain]) {
        NSInteger count = (NSInteger)_entries[domain].count;
        if (path.row >= 1 && path.row <= count) [self toggleDomain:domain entryIndex:path.row - 1];
        else if (path.row == count + 1) [self resetPromptForDomain:domain];
    } else if (path.section == SGRQueueSectionDisplay && path.row == 1) {
        [self pickHistoryMode];
    }
}

- (void)setFlag:(NSString *)key on:(BOOL)on {
    SGSetEnabled(key, on);
    notifyQueuePrefsChanged();
}

- (void)inlineQueueToggled:(UISwitch *)toggle {
    [self setFlag:SGRKeyQueueInline on:toggle.on];
    [self updatePreviews];
    NSRange dep = NSMakeRange(SGRQueueSectionMusicPreview, SGRQueueSectionCount - SGRQueueSectionMusicPreview);
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:dep] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)musicSwitchToggled:(UISwitch *)toggle {
    [self setFlag:SGRKeyQueueShowButtons on:toggle.on];
    [self updatePreviews];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(SGRQueueSectionMusicPreview, 2)] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)podcastSwitchToggled:(UISwitch *)toggle {
    [self setFlag:SGRKeyQueueShowPodcastButtons on:toggle.on];
    [self updatePreviews];
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(SGRQueueSectionPodcastPreview, 2)] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)separateSectionsToggled:(UISwitch *)toggle { [self setFlag:SGRKeyQueueSeparateSections on:toggle.on]; }
- (void)landscapeQueueToggled:(UISwitch *)toggle   { [self setFlag:SGRKeyQueueLandscape on:toggle.on]; }
- (void)autoplayTipToggled:(UISwitch *)toggle      { [self setFlag:SGRKeyQueueShowAutoplayTip on:toggle.on]; }

- (void)pickHistoryMode {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:SGL(@"Top section") message:SGL(@"Shown above Now Playing.") preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    void (^pick)(NSInteger) = ^(NSInteger mode) {
        SGSetInt(SGRKeyQueueHistoryMode, mode);
        notifyQueuePrefsChanged();
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:SGRQueueSectionDisplay] withRowAnimation:UITableViewRowAnimationNone];
    };
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"History") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { pick(SGRQueueHistoryModeListeningHistory); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"Previous in context") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) { pick(SGRQueueHistoryModePreviousTracks); }]];
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:1 inSection:SGRQueueSectionDisplay]];
        pop.sourceView = cell ?: self.view;
        pop.sourceRect = cell ? cell.bounds : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    SGPresentDark(sheet);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)resetPromptForDomain:(SGRQueueDomain)domain {
    BOOL pod = (domain == SGRQueueDomainPodcast);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:pod ? SGL(@"Reset podcast buttons?") : SGL(@"Reset music buttons?")
                                                                   message:SGL(@"Restores default order and visibility.")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"Reset") style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *a) {
        if (!pod) {
            SGSetEnabled(SGRKeyQueueShowAutoplay, YES);
            SGSetEnabled(SGRKeyQueueShowTransitions, YES);
        }
        SGSetEnabled(showKey(domain), YES);
        saveLayout(domain, @[]);
        [weakSelf reload];
    }]];
    SGPresentDark(alert);
    [self presentViewController:alert animated:YES completion:nil];
}

@end

UIViewController *SGRQueueSettingsPage(void) { return [SGRQueueSettingsController new]; }

NSArray<NSString *> *SGRQueueSearchTerms(void) {
    return @[
        @"Queue", @"Inline queue", @"Music buttons", @"Podcast buttons",
        @"AutoPlay", @"AutoMix", @"Sleep timer", @"Speed, pitch & reverb",
        @"Playback speed", @"SongDNA", @"Separate Continue Playing",
        @"Top section", @"Landscape queue", @"AutoPlay tip"
    ];
}
