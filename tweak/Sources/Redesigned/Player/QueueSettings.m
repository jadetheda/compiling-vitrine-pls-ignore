// Dynamic Queue Settings and Button Editor (Tab bar equivalent UI)
// Configures buttons above queue (Autoplay, AutoMix, Speed/Pitch/Reverb, SongDNA),
// drag-to-reorder, checkmark toggles, preview capsule bar, podcasts toggle, and queue display options.

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Redesigned/Kit/SGRAccent.h"
#import "Redesigned/Kit/SGRGlassLook.h"
#import "Redesigned/Player/Player.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Shared/Player/PlayerSettings.h"
#import "Shared/Player/SpeedPitch.h"

NSString *const SGRQueueButtonAutoplay   = @"autoplay";
NSString *const SGRQueueButtonAutoMix    = @"automix";
NSString *const SGRQueueButtonSpeedPitch = @"speedPitch";
NSString *const SGRQueueButtonSongDNA    = @"songDNA";

NSString *const SGRQueueButtonID     = @"id";
NSString *const SGRQueueButtonHidden = @"hidden";

#pragma mark - Shared Capsule & Overlapping Circles Glyph Renderer

static void SGRDrawTransitionsCircles(CGContextRef cg, CGPoint center, BOOL active) {
    CGFloat circleR = 7.75;
    CGFloat overlap = 4.0;
    CGFloat strokeW = 1.65;
    CGFloat leftR = circleR - strokeW * 0.5;
    CGFloat rightOuterR = circleR + 0.1;
    CGFloat rightInnerR = circleR - strokeW;
    CGFloat leftX = center.x - (circleR - overlap * 0.5);
    CGFloat rightX = center.x + (circleR - overlap * 0.5);

    if (active) {
        CGContextSaveGState(cg);
        CGContextSetBlendMode(cg, kCGBlendModeDestinationOut);
        CGContextBeginTransparencyLayer(cg, NULL);

        UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                                radius:leftR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        leftRing.lineWidth = strokeW;
        [[UIColor colorWithWhite:0.0 alpha:0.55] setStroke];
        [leftRing stroke];

        CGContextSetBlendMode(cg, kCGBlendModeClear);
        UIBezierPath *occluder = [UIBezierPath bezierPathWithArcCenter:CGPointMake(rightX, center.y)
                                                                radius:rightOuterR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        [occluder fill];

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

        CGContextSetBlendMode(cg, kCGBlendModeNormal);
        [[UIColor colorWithWhite:0.0 alpha:1.0] setFill];
        [rightDonut fill];

        CGContextEndTransparencyLayer(cg);
        CGContextRestoreGState(cg);
    } else {
        CGContextSaveGState(cg);
        CGContextBeginTransparencyLayer(cg, NULL);

        UIBezierPath *leftRing = [UIBezierPath bezierPathWithArcCenter:CGPointMake(leftX, center.y)
                                                                radius:leftR
                                                            startAngle:0
                                                              endAngle:(CGFloat)(M_PI * 2.0)
                                                             clockwise:YES];
        leftRing.lineWidth = strokeW;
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

static void SGRDrawSongDNAGlyph(CGContextRef cg, CGPoint center, BOOL active) {
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    UIImage *sym = [UIImage systemImageNamed:@"dna" withConfiguration:cfg];
    if (!sym) sym = [UIImage systemImageNamed:@"waveform.path.ecg" withConfiguration:cfg];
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
            SGRDrawSongDNAGlyph(cg, center, active);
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
    if ([ident isEqualToString:SGRQueueButtonAutoMix]) return [UIImage systemImageNamed:@"arrow.triangle.merge" withConfiguration:cfg];
    if ([ident isEqualToString:SGRQueueButtonSpeedPitch]) return [UIImage systemImageNamed:@"slider.horizontal.3" withConfiguration:cfg];
    if ([ident isEqualToString:SGRQueueButtonSongDNA]) {
        UIImage *sym = [UIImage systemImageNamed:@"dna" withConfiguration:cfg];
        return sym ?: [UIImage systemImageNamed:@"waveform.path.ecg" withConfiguration:cfg];
    }
    return nil;
}

#pragma mark - Live Queue Pills Preview Header

@interface SGRQueuePillsPreview : UIView
- (void)showButtons:(NSArray<NSDictionary *> *)entries musicEnabled:(BOOL)musicEnabled;
@end

@implementation SGRQueuePillsPreview {
    NSMutableArray<UIImageView *> *_pillViews;
    UILabel *_hiddenLabel;
    UIView *_containerCard;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _containerCard = [UIView new];
    _containerCard.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.04];
    _containerCard.layer.cornerRadius = 22;
    _containerCard.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_containerCard];

    _pillViews = [NSMutableArray array];
    for (NSUInteger i = 0; i < 4; i++) {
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

    return self;
}

- (void)showButtons:(NSArray<NSDictionary *> *)entries musicEnabled:(BOOL)musicEnabled {
    if (!musicEnabled) {
        _hiddenLabel.text = @"Buttons hidden above queue";
        _hiddenLabel.hidden = NO;
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        return;
    }

    NSMutableArray<NSString *> *shownIDs = [NSMutableArray array];
    for (NSDictionary *item in entries) {
        if (![item[SGRQueueButtonHidden] boolValue]) {
            NSString *ident = item[SGRQueueButtonID];
            if (ident.length) [shownIDs addObject:ident];
        }
    }

    if (!shownIDs.count) {
        _hiddenLabel.text = @"No buttons selected";
        _hiddenLabel.hidden = NO;
        for (UIImageView *iv in _pillViews) iv.hidden = YES;
        return;
    }

    _hiddenLabel.hidden = YES;
    for (NSUInteger i = 0; i < _pillViews.count; i++) {
        UIImageView *iv = _pillViews[i];
        if (i < shownIDs.count) {
            iv.hidden = NO;
            NSString *ident = shownIDs[i];
            BOOL isTrans = [ident isEqualToString:SGRQueueButtonAutoMix];
            BOOL isDNA = [ident isEqualToString:SGRQueueButtonSongDNA];
            NSString *sym = [ident isEqualToString:SGRQueueButtonAutoplay] ? @"infinity"
                          : [ident isEqualToString:SGRQueueButtonSpeedPitch] ? @"slider.horizontal.3" : nil;
            BOOL active = [ident isEqualToString:SGRQueueButtonAutoplay] || isTrans;
            // Pill capsule image
            CGSize sz = CGSizeMake(68.0, 38.0);
            iv.image = SGRRenderQueuePillImage(sz, active, sym, nil, isTrans, isDNA);
        } else {
            iv.hidden = YES;
        }
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width;
    if (w <= 40.0) return;
    CGFloat h = 58.0;
    _containerCard.frame = CGRectMake(16, 6, w - 32, h);
    _hiddenLabel.frame = _containerCard.bounds;

    NSMutableArray<UIImageView *> *active = [NSMutableArray array];
    for (UIImageView *iv in _pillViews) if (!iv.hidden) [active addObject:iv];

    if (!active.count) return;

    CGFloat margin = 12.0;
    CGFloat cardW = _containerCard.bounds.size.width;
    CGFloat gap = active.count >= 4 ? 8.0 : 10.0;
    CGFloat totalGaps = gap * (active.count - 1);
    CGFloat pillW = floor(((cardW - margin * 2.0 - totalGaps) / (CGFloat)active.count) * 4.0) * 0.25;

    for (NSUInteger i = 0; i < active.count; i++) {
        CGFloat x = margin + i * (pillW + gap);
        active[i].frame = CGRectMake(x, (h - 38.0) * 0.5, pillW, 38.0);
    }
}

- (CGSize)sizeThatFits:(CGSize)size {
    return CGSizeMake(size.width, 70.0);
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
    SGRQueueSectionMusicSwitch = 0,
    SGRQueueSectionButtons,
    SGRQueueSectionActions,
    SGRQueueSectionPodcasts,
    SGRQueueSectionDisplay,
    SGRQueueSectionCount,
};

@interface SGRQueueSettingsPage : SGPage
@end

@implementation SGRQueueSettingsPage {
    NSMutableArray<NSMutableDictionary *> *_entries;
    SGRQueuePillsPreview *_preview;
    UIView *_header;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"Queue";
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.editing = YES;
    self.tableView.allowsSelectionDuringEditing = YES;

    _preview = [SGRQueuePillsPreview new];
    _header = [UIView new];
    [_header addSubview:_preview];
    self.tableView.tableHeaderView = _header;

    [self reload];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    CGFloat width = self.tableView.bounds.size.width;
    CGFloat height = [_preview sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height;
    _preview.frame = CGRectMake(0, 0, width, height);
    CGSize size = CGSizeMake(width, height + 8);
    if (!CGSizeEqualToSize(_header.bounds.size, size)) {
        _header.frame = (CGRect){CGPointZero, size};
        self.tableView.tableHeaderView = _header;
    }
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
    [_preview showButtons:_entries musicEnabled:musicOn];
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
        case SGRQueueSectionMusicSwitch: return 1;
        case SGRQueueSectionButtons:     return (NSInteger)_entries.count;
        case SGRQueueSectionActions:     return 1;
        case SGRQueueSectionPodcasts:    return 1;
        case SGRQueueSectionDisplay:     return 4;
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
        case SGRQueueSectionMusicSwitch:
            return @"Quick-action buttons displayed above the Now Playing queue.";
        case SGRQueueSectionButtons:
            return @"Drag to reorder buttons. Tap a check mark to show or hide a button above the queue.";
        case SGRQueueSectionPodcasts:
            return @"Controls on podcasts (Sleep Timer and Spotify playback speed) appear when outer controls are hidden or in landscape. Vitrine audio effects are not supported on podcasts.";
        case SGRQueueSectionDisplay:
            return @"Inline queue presents the Apple Music style queue inside Now Playing instead of Spotify's native sheet. Top section chooses between session listening history and earlier tracks in the current album or playlist. Separate Continue Playing divides the queue into user-added and auto-continued tracks.";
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
    return footer ? SGFooterView(table, footer) : nil;
}

- (CGFloat)tableView:(UITableView *)table heightForFooterInSection:(NSInteger)section {
    return [self footerFor:section] ? UITableViewAutomaticDimension : CGFLOAT_MIN;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    switch (path.section) {
        case SGRQueueSectionMusicSwitch: {
            UITableViewCell *cell = SGDequeueCell(table, @"musicSwitch");
            SGFillCell(cell, @"Buttons above queue", nil, nil, nil);
            UISwitch *toggle = [UISwitch new];
            toggle.onTintColor = SGGreen();
            toggle.on = SGRPlayerQueueShowMusicButtons();
            [toggle addTarget:self action:@selector(musicSwitchToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }

        case SGRQueueSectionButtons: {
            SGRQueueButtonCell *cell = [table dequeueReusableCellWithIdentifier:@"buttonCell"];
            if (!cell) {
                cell = [[SGRQueueButtonCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"buttonCell"];
            }
            NSDictionary *entry = _entries[(NSUInteger)path.row];
            NSString *ident = entry[SGRQueueButtonID];
            BOOL shown = ![entry[SGRQueueButtonHidden] boolValue];

            SGFillCell(cell, buttonTitle(ident), buttonSubtitle(ident), shown ? nil : SGGrey(), nil);

            UIListContentConfiguration *content = (UIListContentConfiguration *)cell.contentConfiguration;
            content.image = buttonGlyph(ident);
            content.imageProperties.tintColor = shown ? UIColor.whiteColor : SGGrey();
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
            cell.check.tintColor = shown ? SGRAccent() : SGGrey();
            cell.check.accessibilityLabel = [NSString stringWithFormat:@"Show %@ above queue", buttonTitle(ident)];
            cell.check.accessibilityValue = shown ? @"On" : @"Off";

            cell.showsReorderControl = YES;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            return cell;
        }

        case SGRQueueSectionActions: {
            UITableViewCell *cell = SGDequeueCell(table, @"resetCell");
            SGFillCell(cell, @"Reset to defaults", nil, SGRed(), nil);
            cell.accessoryView = nil;
            cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            cell.accessibilityTraits = UIAccessibilityTraitButton;
            return cell;
        }

        case SGRQueueSectionPodcasts: {
            UITableViewCell *cell = SGDequeueCell(table, @"podcastSwitch");
            SGFillCell(cell, @"Podcast queue buttons", nil, nil, nil);
            UISwitch *toggle = [UISwitch new];
            toggle.onTintColor = SGGreen();
            toggle.on = SGRPlayerQueueShowPodcastButtons();
            [toggle addTarget:self action:@selector(podcastSwitchToggled:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            return cell;
        }

        case SGRQueueSectionDisplay: {
            UITableViewCell *cell = SGDequeueCell(table, @"displayCell");
            cell.accessoryView = nil;
            cell.accessoryType = UITableViewCellAccessoryNone;

            if (path.row == 0) {
                SGFillCell(cell, @"Inline queue", @"Show the queue inside Now Playing instead of Spotify's native sheet", nil, nil);
                UISwitch *toggle = [UISwitch new];
                toggle.onTintColor = SGGreen();
                toggle.on = SGFlag(SGRKeyQueueInline, YES);
                [toggle addTarget:self action:@selector(inlineQueueToggled:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = toggle;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            } else if (path.row == 1) {
                SGFillCell(cell, @"Separate Continue Playing", @"Divide into user queue and Continue Playing", nil, nil);
                UISwitch *toggle = [UISwitch new];
                toggle.onTintColor = SGGreen();
                toggle.on = SGRPlayerQueueSeparateSections();
                [toggle addTarget:self action:@selector(separateSectionsToggled:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = toggle;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            } else if (path.row == 2) {
                NSString *sub = SGRPlayerQueueHistoryMode() == SGRQueueHistoryModeListeningHistory
                    ? @"History (Played during session)"
                    : @"Previous in context (Earlier tracks)";
                SGFillCell(cell, @"Top section", sub, nil, nil);
                cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
                cell.selectionStyle = UITableViewCellSelectionStyleDefault;
            } else if (path.row == 3) {
                SGFillCell(cell, @"Landscape queue", @"Turn the phone with the queue open", nil, nil);
                UISwitch *toggle = [UISwitch new];
                toggle.onTintColor = SGGreen();
                toggle.on = SGFlag(SGRKeyQueueLandscape, YES);
                [toggle addTarget:self action:@selector(landscapeQueueToggled:) forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = toggle;
                cell.selectionStyle = UITableViewCellSelectionStyleNone;
            }
            return cell;
        }
    }
    return [UITableViewCell new];
}

- (BOOL)tableView:(UITableView *)table canMoveRowAtIndexPath:(NSIndexPath *)path {
    return path.section == SGRQueueSectionButtons;
}

- (BOOL)tableView:(UITableView *)table canEditRowAtIndexPath:(NSIndexPath *)path {
    return path.section == SGRQueueSectionButtons;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)table editingStyleForRowAtIndexPath:(NSIndexPath *)path {
    return UITableViewCellEditingStyleNone;
}

- (BOOL)tableView:(UITableView *)table shouldIndentWhileEditingRowAtIndexPath:(NSIndexPath *)path {
    return NO;
}

- (NSIndexPath *)tableView:(UITableView *)table targetIndexPathForMoveFromRowAtIndexPath:(NSIndexPath *)from toProposedIndexPath:(NSIndexPath *)to {
    if (to.section == SGRQueueSectionButtons) return to;
    return [NSIndexPath indexPathForRow:to.section < SGRQueueSectionButtons ? 0 : (NSInteger)_entries.count - 1 inSection:SGRQueueSectionButtons];
}

- (void)tableView:(UITableView *)table moveRowAtIndexPath:(NSIndexPath *)from toIndexPath:(NSIndexPath *)to {
    NSMutableDictionary *entry = _entries[(NSUInteger)from.row];
    [_entries removeObjectAtIndex:(NSUInteger)from.row];
    [_entries insertObject:entry atIndex:(NSUInteger)to.row];
    [self save];
}

- (void)toggleRow:(NSInteger)row {
    NSMutableDictionary *entry = _entries[(NSUInteger)row];
    BOOL isHidden = [entry[SGRQueueButtonHidden] boolValue];
    entry[SGRQueueButtonHidden] = isHidden ? @NO : @YES;
    [self save];
    [self.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:row inSection:SGRQueueSectionButtons]] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)checkTapped:(UIButton *)check {
    UIView *view = check;
    while (view && ![view isKindOfClass:UITableViewCell.class]) view = view.superview;
    NSIndexPath *path = view ? [self.tableView indexPathForCell:(UITableViewCell *)view] : nil;
    if (path && path.section == SGRQueueSectionButtons) {
        [self toggleRow:path.row];
    }
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == SGRQueueSectionButtons) {
        [self toggleRow:path.row];
    } else if (path.section == SGRQueueSectionActions) {
        [self resetPrompt];
    } else if (path.section == SGRQueueSectionDisplay && path.row == 2) {
        [self pickHistoryMode];
    }
}

#pragma mark - Actions & Toggles

- (void)musicSwitchToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueShowButtons, toggle.on);
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
    [self showChoices];
}

- (void)podcastSwitchToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueShowPodcastButtons, toggle.on);
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

- (void)inlineQueueToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueInline, toggle.on);
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

- (void)separateSectionsToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueSeparateSections, toggle.on);
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

- (void)landscapeQueueToggled:(UISwitch *)toggle {
    SGSetEnabled(SGRKeyQueueLandscape, toggle.on);
    SGPrefsChanged();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
}

- (void)pickHistoryMode {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"Top section"
                                                                   message:@"Choose what appears above Now Playing in the queue"
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"History (Session listening)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        SGSetInt(SGRKeyQueueHistoryMode, SGRQueueHistoryModeListeningHistory);
        SGPrefsChanged();
        [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:SGRQueueSectionDisplay] withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Previous in context (Album or playlist)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        SGSetInt(SGRKeyQueueHistoryMode, SGRQueueHistoryModePreviousInContext);
        SGPrefsChanged();
        [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil];
        [weakSelf.tableView reloadSections:[NSIndexSet indexSetWithIndex:SGRQueueSectionDisplay] withRowAnimation:UITableViewRowAnimationNone];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)resetPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Reset queue buttons"
                                                                  message:@"Buttons above the queue will return to their default order and visibility."
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(__unused UIAlertAction *action) {
        SGRSetQueueButtonsLayout(@[]);
        SGSetEnabled(SGRKeyQueueShowButtons, YES);
        SGSetEnabled(SGRKeyQueueShowPodcastButtons, YES);
        [weakSelf reload];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end

UIViewController *SGRQueueSettingsPage(void) {
    return [SGRQueueSettingsPage new];
}

NSArray<NSString *> *SGRQueueSearchTerms(void) {
    return @[
        @"Queue", @"Buttons above queue", @"Autoplay", @"AutoMix",
        @"Speed, pitch & reverb", @"SongDNA", @"Podcast queue buttons",
        @"Inline queue", @"Separate Continue Playing", @"Top section", @"Landscape queue"
    ];
}
