// Player redesign: the lyrics come to the player itself, the way the Music app shows them. The player
// is one screen and does not scroll (PlayerScroll.x), so the footer's lyrics glyph is the only way to
// them: it shrinks the cover into a thumbnail at the top of the artwork band, lifts the track's title
// up beside it, and fades the Apple Music style lines (Redesigned/Lyrics/SGRKaraokeView.h) into the
// room that frees between the title and the progress bar. Tapping it again puts the cover back.
//
// Nothing of Spotify's is taken apart for it. The cover is the Kit's now playing artwork drawn again
// in a view of the redesign's own, flown from where Spotify's cover is drawn to where the thumbnail
// belongs, while Spotify's list of covers goes to alpha 0 underneath: one view to move instead of a
// paging list of them, and the two pictures are the same one, so the swap is not seen. The title row
// is Spotify's own unit translated, the way PlayerFooter.x moves the footer's controls -- a transform
// survives the stack view laying its arranged views out again -- with a mask over it where the controls
// it moved toward begin, so a long title fades out before them instead of running under them. The row
// of chips over it (Switch to video) goes while the lines are up, since they take the room it sits in.
//
// Tree (trees/clean/player/01.txt): SPTNowPlayingView (:26) holds the content layers, the header row
// (:91), and id=npv.bottomStackView {0, 576.67, 402, 236} (:127) whose arranged views are the
// information unit {0, 0, 402, 64} (:160, the title, the artist and the add button), the duration unit
// {0, 64, 402, 40} (:209), the controls (:240) and the footer (:295). The title is
// id=now-playing-title-label and the artist id=now-playing-subtitle-label (:174, :185), both inside one
// arranged element view {12, 2.33, 304, 43.33} of the unit's row. Every measurement here is taken from
// the views themselves, since a player with a volume row or another mode's units has other numbers.
//
// The geometry is re-applied on every layout pass of the units, since a new track rebuilds the
// elements inside them, and it is undone before the player closes: the bar morphs back into a full
// size cover, which a thumbnail would not match.
//
// Under a player style (Theme/PlayerSkin.h) none of it flies: the style has a cover and a title of its own, elsewhere,
// so the thumbnail, the title and the lines are where they belong from the start and fade as the style does.
#import <UIKit/UIGestureRecognizerSubclass.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Lyrics/SGRKaraokeView.h"
#import "Redesigned/Lyrics/SGRSingButton.h"
#import "Redesigned/Player/SGRQueueView.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/ContextMenu/ContextMenu.h"
#import "Shared/Sing/Sing.h"
#import "Shared/Lyrics/KaraokeLines.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/LocalFiles/LocalFiles.h"
#import <objc/runtime.h>
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Redesigned/Theme/PlayerSkin.h"
#import "Player.h"
#import "Shared/Navigation/Links.h"

static const CGFloat kThumbSide = 72;          // the cover once the lyrics are up
static const CGFloat kThumbGap = 16;           // between the thumbnail and the title beside it
static const CGFloat kTitleGap = 12;           // between the title and the controls at the trailing edge
static const CGFloat kTitleFade = 20;          // over how much of its end a title too long to fit fades out
static const CGFloat kThumbTop = 8;            // below the top of the artwork band
static const CGFloat kLyricsTop = 20;          // between the title row and the first line
static const CGFloat kLyricsBottom = 8;        // above the progress bar
// The lines are a surface arriving, not something moving: they come up from just under full size as the
// room for them opens, and go at once when it closes. An exit the eye waits through reads as a stall.
static const CGFloat kLyricsEnterScale = 0.96;
static const NSTimeInterval kLyricsIn = 0.3, kLyricsInDelay = 0.12, kLyricsOut = 0.16;
static const CGFloat kStageSwitchScale = 0.91;
static const NSTimeInterval kStageSwitchOut = 0.15;
static const NSTimeInterval kStageSwitchInFade = 0.16;
static const NSTimeInterval kStageSwitchInDelay = 0.095;
static const NSTimeInterval kStageSwitchLinesDelay = 0.115;

// Lyrics -> Queue measurements from Apple Music 60fps reference: outgoing lyrics exit over 0.16s
// down to 0.92x; incoming queue emerges almost immediately (+0.015s) crossing 50/50 at ~83ms,
// scaling around its own stage center from 0.92x -> 1.0x (0.15s fade, 0.28s spring).
static const CGFloat kLyricsToQueueScale = 0.92;
static const NSTimeInterval kLyricsToQueueOut = 0.16;
static const NSTimeInterval kLyricsToQueueInDelay = 0.015;
static const NSTimeInterval kLyricsToQueueInFade = 0.15;
static const NSTimeInterval kLyricsToQueueInSpring = 0.28;

// A track that changes while the lines are up has this long to bring its own before they are put away. A
// look for them still running then is waited out: on a slow connection the sources can take up to 20 s
// (LyricsSources.m), with a Musixmatch token fetched first the first time.
static const NSTimeInterval kLyricsGrace = 3;
// Below this the player has not laid out yet and nothing can be measured from it.
static const CGFloat kLivingHeight = 200;
// The lines on their own: the controls under them fade after this long without a touch.
static const NSTimeInterval kRest = 4;

NSNotificationName const SGRPlayerInfoDidUpdateNotification = @"SGRPlayerInfoDidUpdateNotification";
static char kOverlayKey, kPlateKey, kTitleKey, kSubtitleKey, kStackKey, kDurationSliderKey, kHeaderCenterHiddenKey, kInfoAddKey;
static NSUInteger sg_lyricsTransition;
typedef NS_ENUM(NSInteger, SGRPlayerInlineMode) {
    SGRPlayerInlineModeNone = 0,
    SGRPlayerInlineModeLyrics,
    SGRPlayerInlineModeQueue,
};
static SGRPlayerInlineMode sg_inlineMode = SGRPlayerInlineModeNone;
static CFTimeInterval sg_openQueuePendingUntil;

static inline BOOL isStageOpen(void) {
    return sg_inlineMode != SGRPlayerInlineModeNone;
}
static BOOL sg_moving;                      // the transition is in flight, so no layout pass may re-place it
static BOOL sg_headerCenterHidden;          // center context title in sg_header hidden while visible in Continue Playing
static BOOL sg_headerCenterAnimating;
static NSUInteger sg_headerFadeToken;
static __weak UIView *sg_host;              // SPTNowPlayingView
static __weak UIViewController *sg_info, *sg_duration, *sg_floating, *sg_header;
static __weak UIView *sg_titleElement;      // the arranged element view holding the title and the artist
static __weak UIViewController *sg_player;  // NowPlayingViewController, whose units the controls are
static CGRect sg_lastValidCoverFrame;       // cached full-size cover frame in sg_host for Queue open/close morph
static CGFloat sg_lastValidCoverWidth;      // host width when sg_lastValidCoverFrame was captured
static CGFloat sg_lastValidCoverSafeTop;    // host safeTop when sg_lastValidCoverFrame was captured
static CGRect sg_lastValidArtworkArea;      // cached artwork band frame in sg_host across track skips / initial loads
static CGFloat sg_lastValidArtworkAreaWidth;
static CGFloat sg_lastValidArtworkAreaSafeTop;
static BOOL sg_alone;                       // the lines have the player to themselves
static BOOL sg_queueControlsHidden;         // bottom playback controls tucked away while dragging a queue row
static BOOL sg_touching;                    // a finger is on the player, which holds the clock (SGRPlayerTouchWatcher)
static NSTimer *sg_rest;
static __weak UIGestureRecognizer *sg_wake; // on the player, on while alone: the tap that brings the controls back
static BOOL sg_thumbKeptHidden;             // hidden by PlayerMorph while a stand-in cover flies to/from it
static BOOL sg_playerVisible;               // YES while the player view controller is presented on screen

SGRLyricsHide SGRLyricsHideMode(void) {
    NSInteger stored = SGInt(SGRKeyLyricsAutoHide, -1);
    return stored >= 0 ? stored : SGEnabled(SGRKeyLyricsAutoHide) ? SGRLyricsHideAll : SGRLyricsHideOff;
}

static BOOL queueUsesLiveHeader(void);

// Alone, the lines leave the header row, the thumbnail and the title row where they are, the way the Music
// app keeps its title over the lyrics.
static BOOL keepsTitle(void) {
    return SGRLyricsHideMode() == SGRLyricsHideControls;
}

static BOOL keepsLyricsOnMinimize(void) {
    return SGHidden(SGRKeyLyricsKeepOnMinimize);
}

#pragma mark - the overlay

// The thumbnail and the lines, side by side under one view so the lines' own view has no sibling of
// ours to hide: SGRKaraokeView takes the whole of whatever it is put in and dims what is next to it.
@interface SGRPlayerLyricsOverlay : UIView
@property (nonatomic, readonly) UIView *thumb;       // the cover, at full size, moved by its transform
@property (nonatomic, readonly) UIImageView *cover;
@property (nonatomic, readonly) UIView *stage;       // holds the lines' view alone
@property (nonatomic, readonly) SGRKaraokeView *lyrics;
@property (nonatomic, readonly) SGRKaraokeView *existingLyrics;
@property (nonatomic, readonly) SGRQueueView *queue;
@property (nonatomic, readonly) SGRQueueView *existingQueue;
- (void)hideCoverList:(UIView *)list;
- (void)restoreCoverList;
@end

@implementation SGRPlayerLyricsOverlay {
    UIView *_thumb, *_stage;
    UIImageView *_cover;
    SGRKaraokeView *_lyrics;
    SGRQueueView *_queue;
    __weak UIView *_hiddenCoverList;
    CGFloat _coverListAlpha;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _thumb = [[UIView alloc] initWithFrame:CGRectZero];
    // A tap on the cover beside the lines brings the full player back.
    [_thumb addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(sgr_thumbTapped)]];
    _thumb.isAccessibilityElement = YES;
    _thumb.accessibilityLabel = @"Show the player";
    _thumb.accessibilityTraits = UIAccessibilityTraitButton;
    _cover = [[UIImageView alloc] initWithFrame:CGRectZero];
    _cover.contentMode = UIViewContentModeScaleAspectFill;
    _cover.clipsToBounds = YES;
    _cover.backgroundColor = SGRElevated(SGRNeutralField());   // seen only when there is no picture, instead of a hole
    _cover.layer.cornerCurve = kCACornerCurveContinuous;
    _cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_thumb addSubview:_cover];
    _stage = [[UIView alloc] initWithFrame:CGRectZero];
    [self addSubview:_stage];
    [self addSubview:_thumb];
    return self;
}

// A DJ voice replaces the artwork cell with a visualization, so looking
// for the current cover at close may no longer find the collection view.
- (void)hideCoverList:(UIView *)list {
    if (!list) return;
    if (_hiddenCoverList != list) {
        [self restoreCoverList];
        _hiddenCoverList = list;
        _coverListAlpha = list.alpha;
    }
    list.alpha = 0;
}

- (void)restoreCoverList {
    if (_hiddenCoverList && _hiddenCoverList.alpha == 0) _hiddenCoverList.alpha = _coverListAlpha;
    _hiddenCoverList = nil;
}

- (void)sgr_thumbTapped {
    // Left on screen while the lines are alone (keepsTitle), a tap on it only wakes the controls (SGRPlayerWake).
    if (isStageOpen() && !sg_moving && !sg_alone) {
        if (SGRPlayerLyricsOpen()) SGRPlayerToggleLyrics();
        else if (SGRPlayerQueueOpen()) SGRPlayerToggleQueue();
    }
}

- (UIView *)thumb { return _thumb; }
- (UIImageView *)cover { return _cover; }
- (UIView *)stage { return _stage; }

// The lines seek when they are tapped and the thumbnail brings the player back, so everywhere else the
// overlay would only swallow touches: a view that takes them does, even with nothing on it.
//
// What it hands them to instead is the title row. Translated to the top of the player it is drawn well
// outside the stack view it is arranged in, and UIKit stops looking at a view whose bounds the touch is
// not in, so the add button and the menu that rode up with it are past Spotify's own reach. Asked here
// directly, the row answers for where it is drawn. Not while the lines are alone, unless the title is kept: the
// row is faded then, and a tap where its add button was is the player's, which brings everything back.
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    if (SGRPlayerQueueOpen() && _queue && !_queue.landscapeMode && !_queue.hidden && _queue.alpha > 0.01) {
        CGRect qFrame = _queue.frame;
        BOOL inQueueY = (point.y >= CGRectGetMinY(qFrame) && point.y <= CGRectGetMaxY(qFrame));
        if (!inQueueY && (hit == _thumb || (hit && [hit isDescendantOfView:_thumb]))) {
            return nil;
        }
        if (inQueueY && _queue.usingLivePlayerHeader) {
            if (hit == _thumb) {
                UIView *qHit = [_queue hitTest:[_queue convertPoint:point fromView:self] withEvent:event];
                if (qHit) hit = qHit;
            }
            if (hit && [hit isDescendantOfView:_queue] && ![hit isKindOfClass:UIControl.class]) {
                UIView *row = sg_info.viewIfLoaded;
                if (row && !row.hidden && row.alpha > 0.01) {
                    UIView *inRow = [row hitTest:[row convertPoint:point fromView:self] withEvent:event];
                    if (inRow && inRow != row) {
                        UIView *addBtn = SGRPlayerInfoAddButton();
                        UIView *dislikeBtn = SGRPlayerInfoDislikeButton();
                        BOOL isAdd = addBtn && (inRow == addBtn || [inRow isDescendantOfView:addBtn]);
                        BOOL isDislike = dislikeBtn && (inRow == dislikeBtn || [inRow isDescendantOfView:dislikeBtn]);
                        BOOL isOtherControl = [inRow isKindOfClass:UIControl.class] && (!sg_titleElement || ![inRow isDescendantOfView:sg_titleElement]);
                        if (isAdd || isDislike || isOtherControl) {
                            return inRow;
                        }
                    }
                }
            }
        }
    }
    if (hit != self) {
        if (SGRPlayerQueueOpen() && _queue && hit && [hit isDescendantOfView:_queue] && ![hit isKindOfClass:UIControl.class]) {
            UIView *dur = sg_duration.viewIfLoaded;
            if (dur && !dur.hidden && dur.alpha > 0.01) {
                CGPoint inDur = [dur convertPoint:point fromView:self];
                if ([dur pointInside:inDur withEvent:event]) return nil;
            }
        }
        return hit;
    }
    UIView *row = (sg_inlineMode == SGRPlayerInlineModeLyrics) && (!sg_alone || keepsTitle()) ? sg_info.viewIfLoaded : nil;
    UIView *inRow = row ? [row hitTest:[row convertPoint:point fromView:self] withEvent:event] : nil;
    return inRow == row ? nil : inRow;
}

// Made on the first tap and kept afterward: it measures the song for its width before it can place a
// line, so a view built again on every tap would show nothing for the first frames. Out of the window
// it costs nothing -- its display link only runs while it is in one.
- (SGRKaraokeView *)existingLyrics { return _lyrics; }
- (SGRQueueView *)existingQueue { return _queue; }

- (SGRKaraokeView *)lyrics {
    if (!_lyrics) {
        _lyrics = [[SGRKaraokeView alloc] initWithFrame:_stage.bounds];
        _lyrics.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // Sing's mic stays while the lines are on their own, moving down with them (setAlone).
        _lyrics.keepsSing = YES;
        _lyrics.pausesWhenPlayerClosed = YES;
    }
    if (_lyrics.superview != _stage) [_stage addSubview:_lyrics];
    _lyrics.frame = _stage.bounds;
    return _lyrics;
}

// Kept as a direct child of SGRPlayerLyricsOverlay (outside _stage) because SGRKaraokeView
// hides all siblings inside its superview (_stage) whenever it lays out.
- (SGRQueueView *)queue {
    if (!_queue) {
        _queue = [[SGRQueueView alloc] initWithFrame:self.bounds];
    }
    if (_queue.superview != self) [self insertSubview:_queue belowSubview:_thumb];
    return _queue;
}

@end

static BOOL queueUsesLiveHeader(void) {
    if (sg_inlineMode != SGRPlayerInlineModeQueue || !sg_host) return NO;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    SGRQueueView *q = overlay.existingQueue;
    return (q && !q.landscapeMode && q.usingLivePlayerHeader);
}

static SGRPlayerLyricsOverlay *ensureOverlayObject(UIView *host) {
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay) {
        overlay = [[SGRPlayerLyricsOverlay alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(host, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return overlay;
}

static SGRPlayerLyricsOverlay *overlayIn(UIView *host) {
    SGRPlayerLyricsOverlay *overlay = ensureOverlayObject(host);
    // On top of the player: it reaches from under the header row down to the progress bar, so it is over
    // the covers and the gradients and clear of every control. Under them instead, the mixing background
    // Spotify keeps between the two (01.txt:72) would be free to draw over the lines.
    // Kept on top here and in replace(): Spotify adds Mix's transition cards later, over the lines.
    if (overlay.superview != host) [host addSubview:overlay];
    else if (host.subviews.lastObject != overlay) [host bringSubviewToFront:overlay];
    return overlay;
}

static UIImage *liveCoverImageIn(UIView *host) {
    UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
    if (art) return art;
    UIView *root = SGRPlayerCoverList() ?: host;
    if (!root) return nil;
    __block UIImage *found = nil;
    SGForEachView(root, ^(UIView *v) {
        if (!found && [v isKindOfClass:UIImageView.class] && !v.hidden && v.bounds.size.width >= 150.0) {
            UIImage *img = ((UIImageView *)v).image;
            if (img) found = img;
        }
    });
    return found;
}

static CGFloat effectiveSafeTopIn(UIView *host) {
    if (host.safeAreaInsets.top > 20.0) return host.safeAreaInsets.top;
    CGFloat winTop = host.window ? host.window.safeAreaInsets.top : 0.0;
    return winTop > 20.0 ? winTop : 47.0;
}

static CGRect validCoverFrameIn(UIView *host) {
    CGFloat safeTop = host.safeAreaInsets.top;
    CGFloat estTop = effectiveSafeTopIn(host);
    CGRect cover = SGRPlayerCoverFrameIn(host);
    if (!CGRectIsNull(cover) && cover.size.width >= 150.0 && cover.origin.y >= MAX(40.0, safeTop)) {
        sg_lastValidCoverFrame = cover;
        sg_lastValidCoverWidth = host.bounds.size.width;
        sg_lastValidCoverSafeTop = estTop;
        return cover;
    }
    if (sg_lastValidCoverFrame.size.width >= 150.0 &&
        fabs(sg_lastValidCoverWidth - host.bounds.size.width) < 1.0) {
        return sg_lastValidCoverFrame;
    }
    CGFloat side = MIN(310.0, MAX(220.0, host.bounds.size.width - 80.0));
    return CGRectMake((host.bounds.size.width - side) * 0.5, estTop + 88.0, side, side);
}

static CGRect validArtworkAreaIn(UIView *host) {
    CGFloat safeTop = host.safeAreaInsets.top;
    CGFloat estTop = effectiveSafeTopIn(host);
    CGRect area = SGRPlayerArtworkAreaIn(host);
    if (!CGRectIsNull(area) && area.size.width >= 100.0 && area.size.height >= 150.0 &&
        area.origin.y >= MAX(40.0, safeTop)) {
        sg_lastValidArtworkArea = area;
        sg_lastValidArtworkAreaWidth = host.bounds.size.width;
        sg_lastValidArtworkAreaSafeTop = estTop;
        return area;
    }
    if (sg_lastValidArtworkArea.size.width >= 100.0 &&
        fabs(sg_lastValidArtworkAreaWidth - host.bounds.size.width) < 1.0) {
        return sg_lastValidArtworkArea;
    }
    return CGRectMake(0.0, estTop + 54.0, host.bounds.size.width, host.bounds.size.width + 40.0);
}

static BOOL isGenericHeaderPrefixText(NSString *text) {
    if (!text.length) return YES;
    NSString *upper = text.uppercaseString;
    if ([upper hasPrefix:@"PLAYING FROM"]) return YES;
    if ([upper isEqualToString:@"RECOMMENDED FOR YOU"]) return YES;
    if ([upper isEqualToString:@"NOW PLAYING"]) return YES;
    if ([text caseInsensitiveCompare:@"Queue"] == NSOrderedSame) return YES;
    if ([text caseInsensitiveCompare:@"Play Queue"] == NSOrderedSame) return YES;
    return NO;
}

static NSString *sg_cachedHeaderContextTitle;
static CGFloat sg_cachedPodcastCoverRadius;
static CGFloat sg_cachedPodcastCoverSide;
static BOOL sg_cachedPodcastCoverContinuous;

static void captureInlinePodcastCoverCorners(NSArray<UIView *> *leadingViews) {
    if (!leadingViews.count) return;
    __block CGFloat bestR = 0.0;
    __block CGFloat bestSide = 0.0;
    __block BOOL bestCont = NO;
    void (^inspect)(UIView *) = ^(UIView *v) {
        if (bestR > 0.5 || !v || v.hidden || v.alpha < 0.01) return;
        CGFloat side = MIN(v.bounds.size.width, v.bounds.size.height);
        if (side < 24.0 || side > 96.0) return;
        CGFloat r = v.layer.cornerRadius;
        if (r > 0.5 && r < side * 0.45) {
            bestR = r;
            bestSide = side;
            bestCont = [v.layer.cornerCurve isEqualToString:kCACornerCurveContinuous];
        }
    };
    for (UIView *sib in leadingViews) {
        inspect(sib);
        if (bestR > 0.5) break;
        SGForEachView(sib, inspect);
        if (bestR > 0.5) break;
    }
    if (bestR > 0.5 && bestSide >= 24.0) {
        sg_cachedPodcastCoverRadius = bestR;
        sg_cachedPodcastCoverSide = bestSide;
        sg_cachedPodcastCoverContinuous = bestCont;
    }
}

CGFloat SGRPlayerHeaderPodcastCoverRadius(BOOL *outContinuous) {
    if (sg_cachedPodcastCoverRadius <= 0.5 || sg_cachedPodcastCoverSide < 12.0) return 0.0;
    if (outContinuous) *outContinuous = sg_cachedPodcastCoverContinuous;
    return sg_cachedPodcastCoverRadius * (48.0 / sg_cachedPodcastCoverSide);
}

NSString *SGRPlayerHeaderContextTitle(void) {
    UIView *header = sg_header.viewIfLoaded;
    if (!header) return sg_cachedHeaderContextTitle;
    static char kHdrMin1Key, kHdrMin2Key, kHdrMoreKey;
    UIView *minBtn = SGRFindByIdentifier(header, @"now-playing-minimize-button", &kHdrMin1Key)
                  ?: SGRFindByIdentifier(header, @"mobile-nowplaying-close-button", &kHdrMin2Key);
    UIView *moreBtn = SGRFindByIdentifier(header, @"Context menu", &kHdrMoreKey);

    NSMutableArray<UILabel *> *labels = [NSMutableArray array];
    SGForEachView(header, ^(UIView *v) {
        if (![v isKindOfClass:UILabel.class]) return;
        if (minBtn && [v isDescendantOfView:minBtn]) return;
        if (moreBtn && [v isDescendantOfView:moreBtn]) return;
        for (UIView *p = v; p && p != header; p = p.superview) {
            if (!objc_getAssociatedObject(p, &kHeaderCenterHiddenKey) && (p.hidden || p.alpha < 0.01)) return;
        }
        NSString *txt = [((UILabel *)v).text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (txt.length) [labels addObject:(UILabel *)v];
    });
    if (!labels.count) return sg_cachedHeaderContextTitle;

    [labels sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
        CGFloat ya = CGRectGetMinY([a convertRect:a.bounds toView:header]);
        CGFloat yb = CGRectGetMinY([b convertRect:b.bounds toView:header]);
        if (fabs(ya - yb) > 2.0) return ya < yb ? NSOrderedAscending : NSOrderedDescending;
        return a.font.pointSize < b.font.pointSize ? NSOrderedAscending : NSOrderedDescending;
    }];

    for (UILabel *lbl in [labels reverseObjectEnumerator]) {
        NSString *txt = [lbl.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!isGenericHeaderPrefixText(txt)) {
            sg_cachedHeaderContextTitle = [txt copy];
            return txt;
        }
    }

    // Single-line header like "PLAYING FROM YOUR LIBRARY" or "PLAYING FROM SEARCH"
    NSString *only = [labels.lastObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRange pf = [only rangeOfString:@"PLAYING FROM " options:NSCaseInsensitiveSearch | NSAnchoredSearch];
    if (pf.location != NSNotFound && only.length > pf.length) {
        NSString *tail = [[only substringFromIndex:pf.length] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSString *resolved = nil;
        if ([tail caseInsensitiveCompare:@"YOUR LIBRARY"] == NSOrderedSame) resolved = @"Your Library";
        else if ([tail caseInsensitiveCompare:@"SEARCH"] == NSOrderedSame) resolved = @"Search";
        else if (tail.length && [tail caseInsensitiveCompare:@"PLAYLIST"] != NSOrderedSame &&
                 [tail caseInsensitiveCompare:@"ALBUM"] != NSOrderedSame &&
                 [tail caseInsensitiveCompare:@"ARTIST"] != NSOrderedSame) {
            resolved = tail.localizedCapitalizedString;
        }
        if (resolved.length) {
            sg_cachedHeaderContextTitle = [resolved copy];
            return resolved;
        }
    }
    return sg_cachedHeaderContextTitle;
}

static BOOL headerBranchContainsButtons(UIView *view, UIView *minBtn, UIView *moreBtn) {
    if (!view) return NO;
    if (minBtn && (view == minBtn || [minBtn isDescendantOfView:view])) return YES;
    if (moreBtn && (view == moreBtn || [moreBtn isDescendantOfView:view])) return YES;
    return NO;
}

static void applyHeaderCenterHidden(UIView *view, UIView *header, UIView *minBtn, UIView *moreBtn, BOOL hide) {
    if (!view) return;
    if (view == header) {
        for (UIView *sub in view.subviews) {
            applyHeaderCenterHidden(sub, header, minBtn, moreBtn, hide);
        }
        return;
    }
    if ((minBtn && (view == minBtn || [view isDescendantOfView:minBtn])) ||
        (moreBtn && (view == moreBtn || [view isDescendantOfView:moreBtn]))) {
        return;
    }
    if (headerBranchContainsButtons(view, minBtn, moreBtn)) {
        for (UIView *sub in view.subviews) {
            applyHeaderCenterHidden(sub, header, minBtn, moreBtn, hide);
        }
        return;
    }
    if (hide) {
        if (objc_getAssociatedObject(view, &kHeaderCenterHiddenKey) || (!view.hidden && view.alpha > 0.01)) {
            objc_setAssociatedObject(view, &kHeaderCenterHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            view.alpha = 0.0;
            view.accessibilityElementsHidden = YES;
        }
    } else {
        if (objc_getAssociatedObject(view, &kHeaderCenterHiddenKey)) {
            objc_setAssociatedObject(view, &kHeaderCenterHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            view.alpha = 1.0;
            view.accessibilityElementsHidden = NO;
        } else {
            for (UIView *sub in view.subviews) {
                applyHeaderCenterHidden(sub, header, minBtn, moreBtn, NO);
            }
        }
    }
}

static BOOL shouldHideHeaderCenterForQueue(void) {
    if (sg_inlineMode != SGRPlayerInlineModeQueue || !sg_host) return NO;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    SGRQueueView *q = overlay.existingQueue;
    if (!q || q.hidden || q.landscapeMode) return NO;
    return [q isContextSubtitleVisibleInContinuePlaying];
}

static void setHeaderCenterHiddenForQueue(BOOL hide, BOOL animated, BOOL forceReapply) {
    UIView *header = sg_header.viewIfLoaded;
    if (!header) {
        sg_headerCenterHidden = hide;
        return;
    }
    BOOL changed = (hide != sg_headerCenterHidden);
    if (!changed && (!forceReapply || sg_headerCenterAnimating)) return;
    static char kSyncMin1Key, kSyncMin2Key, kSyncMoreKey;
    UIView *minBtn = SGRFindByIdentifier(header, @"now-playing-minimize-button", &kSyncMin1Key)
                  ?: SGRFindByIdentifier(header, @"mobile-nowplaying-close-button", &kSyncMin2Key);
    UIView *moreBtn = SGRFindByIdentifier(header, @"Context menu", &kSyncMoreKey);
    if (!minBtn && !moreBtn) return;
    sg_headerCenterHidden = hide;
    void (^apply)(void) = ^{
        applyHeaderCenterHidden(header, header, minBtn, moreBtn, hide);
    };
    if (animated && changed && !SGRReduceMotion()) {
        NSUInteger token = ++sg_headerFadeToken;
        sg_headerCenterAnimating = YES;
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:apply completion:^(__unused BOOL finished) {
            if (sg_headerFadeToken == token) sg_headerCenterAnimating = NO;
        }];
    } else {
        if (changed) {
            ++sg_headerFadeToken;
            sg_headerCenterAnimating = NO;
        }
        apply();
    }
}

void SGRPlayerSyncHeaderForQueue(BOOL animated) {
    if (sg_moving) return;
    setHeaderCenterHiddenForQueue(shouldHideHeaderCenterForQueue(), animated, NO);
}

void SGRPlayerMinimizeIfOpen(void) {
    SGRPlayerShowLandscape(NO);
    UIView *header = sg_header.viewIfLoaded;
    if (header) {
        static char kMin1Key, kMin2Key;
        UIView *minBtn = SGRFindByIdentifier(header, @"now-playing-minimize-button", &kMin1Key)
                      ?: SGRFindByIdentifier(header, @"mobile-nowplaying-close-button", &kMin2Key);
        if (minBtn) {
            SGRActivate(minBtn);
            return;
        }
    }
    if (sg_player.presentingViewController) {
        [sg_player dismissViewControllerAnimated:YES completion:nil];
    }
}

#pragma mark - the measurements

typedef struct {
    BOOL ok;
    BOOL hasInlineCover; // podcast/episode mode: keep Spotify's native inline artwork beside the title
    CGRect cover;     // where Spotify draws the cover now, in the player
    CGRect thumb;     // where it goes (or reference header box when hasInlineCover)
    CGRect stage;     // where the lines go
    CGFloat anchor;   // where the sung line rests, in the player: the same with the lines alone and not
    CGFloat lift;     // how far the title row rises
    CGFloat shift;    // how far the title slides right to clear the thumbnail, 0 when it sits under it or keeps native inline cover
} SGRLyricsLayout;

static CGAffineTransform queueStageScaleTransform(SGRLyricsLayout queueL, SGRLyricsLayout lyricsL) {
    if (!queueL.ok || !lyricsL.ok) {
        return CGAffineTransformMakeScale(kStageSwitchScale, kStageSwitchScale);
    }
    CGFloat centerOffsetY = CGRectGetMidY(lyricsL.stage) - CGRectGetMidY(queueL.stage);
    CGFloat ty = centerOffsetY * (1.0 - kStageSwitchScale);
    return CGAffineTransformMake(kStageSwitchScale, 0.0, 0.0, kStageSwitchScale, 0.0, ty);
}

// What a view's frame would be with the translation this file put on it left out.
static CGRect untransformed(UIView *view, UIView *host) {
    CGRect frame = SGFrameIn(view, host);
    CGAffineTransform t = view.transform;
    return CGRectOffset(frame, -t.tx, -t.ty);
}

// On podcasts/episodes Spotify places a mini artwork thumbnail to the left of the title inside
// InformationElementsUnit. Detect it so we keep Spotify's native inline cover visible and move
// the whole info row together instead of overlaying a duplicate thumbnail or morphing from center.
static BOOL viewLooksLikeInfoLeadingMedia(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.01) return NO;
    if ([view isKindOfClass:UIImageView.class]) {
        return ((UIImageView *)view).image != nil || view.layer.contents != nil;
    }
    if (view.layer.contents != nil) return YES;
    if (SGClassNamed(view.class, @"ImageView") ||
        SGClassNamed(view.class, @"Artwork") ||
        SGClassNamed(view.class, @"Cover")) {
        return YES;
    }
    for (UIView *sub in view.subviews) {
        if (viewLooksLikeInfoLeadingMedia(sub)) return YES;
    }
    return NO;
}

static NSArray<UIView *> *leadingInfoViews(UIView *info, UIView *titleEl) {
    if (!info || !titleEl || ![titleEl isDescendantOfView:info]) return nil;
    NSMutableArray<UIView *> *found = nil;
    for (UIView *cur = titleEl; cur && cur != info; cur = cur.superview) {
        UIView *parent = cur.superview;
        if (!parent) break;
        CGFloat curLeft = CGRectGetMinX(untransformed(cur, info));
        for (UIView *sib in parent.subviews) {
            if (sib == cur || sib.hidden || sib.alpha < 0.01) continue;
            CGRect sibRect = untransformed(sib, info);
            if (sibRect.size.width < 24.0 || sibRect.size.height < 24.0) continue;
            if (sibRect.size.width > 96.0 || sibRect.size.height > 96.0) continue;
            CGFloat aspect = MAX(sibRect.size.width / sibRect.size.height,
                                 sibRect.size.height / sibRect.size.width);
            if (aspect > 1.6) continue;
            if (CGRectGetMaxX(sibRect) > curLeft + 4.0) continue;
            BOOL visual = viewLooksLikeInfoLeadingMedia(sib) || (sib.layer.cornerRadius > 0.5);
            if (!visual) continue;
            if (!found) found = [NSMutableArray array];
            [found addObject:sib];
        }
    }
    return found;
}

static SGRLyricsLayout layoutIn(UIView *host, SGRPlayerInlineMode mode) {
    SGRLyricsLayout l = {0};
    UIView *info = sg_info.viewIfLoaded, *duration = sg_duration.viewIfLoaded, *title = sg_titleElement;
    if (!host || host.bounds.size.height < kLivingHeight || !info || !duration) return l;
    CGRect row = untransformed(info, host), bar = untransformed(duration, host);

    BOOL useCachedCover = (mode == SGRPlayerInlineModeQueue);
    CGRect area = useCachedCover ? validArtworkAreaIn(host) : SGRPlayerArtworkAreaIn(host);
    CGRect cover = useCachedCover ? validCoverFrameIn(host) : SGRPlayerCoverFrameIn(host);
    if (CGRectIsNull(area) || area.size.width < 100.0 || CGRectIsNull(cover)) return l;

    CGFloat thumbSide = kThumbSide;
    CGFloat thumbGap = kThumbGap;
    CGFloat thumbTop = kThumbTop;
    CGFloat stageTopGap = kLyricsTop;

    // The thumbnail takes the info row's leading edge (the title on songs, or Spotify's inline
    // mini cover on podcasts/episodes) so the header, pills, and queue rows stay aligned.
    CGFloat titleRawLeft = title ? CGRectGetMinX(untransformed(title, host)) : CGRectGetMinX(area) + SGRSideMargin;
    CGFloat leading = titleRawLeft;
    NSArray<UIView *> *leadingViews = title ? leadingInfoViews(info, title) : nil;
    if (leadingViews.count > 0) {
        l.hasInlineCover = YES;
        captureInlinePodcastCoverCorners(leadingViews);
        for (UIView *sib in leadingViews) {
            CGFloat sibLeft = CGRectGetMinX(untransformed(sib, host));
            if (sibLeft >= 0.0 && sibLeft < leading) leading = sibLeft;
        }
    }
    if (mode == SGRPlayerInlineModeQueue && cover.size.width > 0.0 && cover.size.height > 0.0 &&
        fabs(cover.size.width - cover.size.height) > 2.0) {
        CGFloat side = MIN(cover.size.width, cover.size.height);
        cover = CGRectMake(CGRectGetMidX(cover) - side * 0.5, CGRectGetMidY(cover) - side * 0.5, side, side);
    }
    l.cover = cover;
    // Never over the header row: in an iPad's player column the nearest view as wide as the player is the whole
    // column, so the band began at its top and the thumbnail and title covered the header's buttons.
    UIView *header = sg_header.viewIfLoaded;
    CGFloat estHeaderBottom = effectiveSafeTopIn(host) + 54.0;
    CGFloat bandTop = MAX(CGRectGetMinY(area), estHeaderBottom);
    if (header && header.bounds.size.height > 1.0) {
        CGRect headerRect = untransformed(header, host);
        if (CGRectGetMaxY(headerRect) >= estHeaderBottom) {
            bandTop = MAX(bandTop, CGRectGetMaxY(headerRect));
        }
    }
    l.thumb = CGRectMake(leading, bandTop + thumbTop, thumbSide, thumbSide);
    // Beside the thumbnail when the title can be moved clear of it, under it when it cannot be found.
    // When Spotify's native inline cover is present (podcasts/episodes), keep the title beside it (shift = 0).
    CGFloat top = title ? CGRectGetMidY(l.thumb) - row.size.height / 2 : CGRectGetMaxY(l.thumb) + SGRGrid;
    l.lift = top - CGRectGetMinY(row);
    l.shift = (title && !l.hasInlineCover) ? (leading + thumbSide + thumbGap - titleRawLeft) : 0;
    CGFloat lines = MAX(CGRectGetMaxY(l.thumb), top + row.size.height) + stageTopGap;
    CGFloat stageLeft = (mode == SGRPlayerInlineModeQueue) ? 0.0 : CGRectGetMinX(area);
    CGFloat stageW    = (mode == SGRPlayerInlineModeQueue) ? host.bounds.size.width : area.size.width;
    CGFloat queueBottom = CGRectGetMinY(bar);
    if (mode == SGRPlayerInlineModeQueue) {
        if (sg_queueControlsHidden) {
            queueBottom = host.bounds.size.height;
        } else {
            UISlider *slider = (UISlider *)SGRFindByIdentifier(duration, @"SPTNowPlayingSliderV2", &kDurationSliderKey);
            if ([slider isKindOfClass:UISlider.class]) {
                CGRect trackRect = [slider trackRectForBounds:slider.bounds];
                if (!CGRectIsEmpty(trackRect)) {
                    CGRect trackInHost = [host convertRect:trackRect fromView:slider];
                    if (trackInHost.size.height > 0.0 && CGRectGetMinY(trackInHost) >= CGRectGetMinY(bar)) {
                        queueBottom = CGRectGetMinY(trackInHost);
                    }
                }
            }
        }
    }
    CGFloat stageTop    = (mode == SGRPlayerInlineModeQueue) ? CGRectGetMinY(l.thumb) : lines;
    CGFloat stageBottom = (mode == SGRPlayerInlineModeQueue) ? queueBottom : (CGRectGetMinY(bar) - kLyricsBottom);
    l.stage = CGRectMake(stageLeft, stageTop, stageW, MAX(0.0, stageBottom - stageTop));
    l.anchor = lines + l.stage.size.height * SGKaraokeAnchor;
    l.ok = l.stage.size.height > kLivingHeight / 2 && l.lift < 0;
    return l;
}

#pragma mark - the title row

// Where the row's trailing controls start, in the unit's coordinates: the nearest arranged view on the
// trailing side of the title that is still there to be seen. The title may not reach it.
static CGFloat trailingEdgeIn(UIView *info) {
    UIView *title = sg_titleElement, *row = title.superview;
    if (!title || !row) return CGFLOAT_MAX;
    CGFloat titleLeft = CGRectGetMinX(untransformed(title, info));
    CGFloat limit = CGRectGetMaxX(SGFrameIn(row, info));
    for (UIView *view in row.subviews) {
        if (view == title || view.hidden || view.alpha < 0.01 || view.bounds.size.width < 1) continue;
        CGFloat x = CGRectGetMinX(SGFrameIn(view, info));
        if (x > titleLeft && x < limit) limit = x;
    }
    return limit;
}

// The title moved right by the thumbnail would run into the add button beside it, and it cannot simply
// be narrowed: Spotify lays its marquee labels out with constraints, which put the width back the next
// time anything in the row lays out -- and a long title, being a marquee, lays out often. A mask on the
// element takes no part in that, so it holds between passes, and it fades the title out where Spotify's
// own fade would have been rather than cutting it.
static void clipTitle(UIView *element, CGFloat width) {
    CGRect bounds = element.bounds;
    if (width >= bounds.size.width - 0.5 || bounds.size.height < 1) {
        if (element.layer.mask) element.layer.mask = nil;
        return;
    }
    CAGradientLayer *mask = [element.layer.mask isKindOfClass:CAGradientLayer.class] ? (CAGradientLayer *)element.layer.mask : nil;
    if (!mask) {
        mask = [CAGradientLayer layer];
        mask.colors = @[(id)UIColor.whiteColor.CGColor, (id)UIColor.whiteColor.CGColor, (id)UIColor.clearColor.CGColor];
        mask.startPoint = CGPointMake(0, 0.5);
        mask.endPoint = CGPointMake(1, 0.5);
        element.layer.mask = mask;
    }
    CGFloat fade = MIN(kTitleFade, width);
    CGRect frame = CGRectMake(0, 0, MAX(0, width), bounds.size.height);
    if (CGRectEqualToRect(frame, mask.frame)) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = frame;
    mask.locations = @[@0, @(width > 0 ? (width - fade) / width : 0), @1];
    [CATransaction commit];
}

static void clearLayerMask(UIView *view) {
    if (view && view.layer.mask) {
        view.layer.mask = nil;
    }
}

static void applyVerticalFeatherMask(UIView *view, CGRect maskFrame, CGFloat topFadePt, CGFloat botFadePt) {
    if (!view || maskFrame.size.height <= 0.5 || maskFrame.size.width <= 0.5) {
        clearLayerMask(view);
        return;
    }
    if (topFadePt <= 0.05 && botFadePt <= 0.05) {
        clearLayerMask(view);
        return;
    }
    CAGradientLayer *mask = [view.layer.mask isKindOfClass:CAGradientLayer.class] ? (CAGradientLayer *)view.layer.mask : nil;
    if (!mask) {
        mask = [CAGradientLayer layer];
        mask.startPoint = CGPointMake(0.5, 0.0);
        mask.endPoint = CGPointMake(0.5, 1.0);
        view.layer.mask = mask;
    }
    CGFloat h = maskFrame.size.height;
    BOOL isTop = (topFadePt > 0.05);
    CGFloat fade = MIN(1.0, (isTop ? topFadePt : botFadePt) / h);
    if (CGRectEqualToRect(mask.frame, maskFrame) && mask.colors.count == 5 && mask.locations.count == 5) {
        BOOL wasTop = (CGColorGetAlpha((__bridge CGColorRef)mask.colors[0]) < 0.5);
        if (wasTop == isTop) {
            if (isTop && fabs([mask.locations[1] doubleValue] - fade * 0.30) < 0.0005 && fabs([mask.locations[3] doubleValue] - fade) < 0.0005) {
                return;
            }
            if (!isTop && fabs([mask.locations[1] doubleValue] - MAX(0.0, 1.0 - fade)) < 0.0005 && fabs([mask.locations[3] doubleValue] - MAX(0.0, 1.0 - fade * 0.18)) < 0.0005) {
                return;
            }
        }
    }
    NSArray *colors = nil;
    NSArray<NSNumber *> *locations = nil;
    if (isTop) {
        colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor
        ];
        locations = @[@0.0, @(fade * 0.30), @(fade * 0.65), @(fade), @1.0];
    } else {
        CGFloat locStart = MAX(0.0, 1.0 - fade);
        CGFloat locMid   = MAX(0.0, 1.0 - fade * 0.52);
        CGFloat locEnd   = MAX(0.0, 1.0 - fade * 0.18);
        colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:1.0].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.62].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.22].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        locations = @[@0.0, @(locStart), @(locMid), @(locEnd), @1.0];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    mask.frame = maskFrame;
    mask.colors = colors;
    mask.locations = locations;
    [CATransaction commit];
}

static CGFloat currentPortraitQueueScrollY(void) {
    if (sg_inlineMode != SGRPlayerInlineModeQueue || !sg_host) return 0.0;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    SGRQueueView *q = overlay.existingQueue;
    return q ? q.currentScrollOffset : 0.0;
}

static void applyInfoPlacement(UIView *info, UIView *host, SGRLyricsLayout l, CGFloat scrollY) {
    if (!info) return;
    [SGRowIn(info) layoutIfNeeded];
    CGFloat lift = isStageOpen() ? l.lift : 0, shift = isStageOpen() ? l.shift : 0;
    CGAffineTransform rise = CGAffineTransformMakeTranslation(0, round(lift) - scrollY);
    if (!CGAffineTransformEqualToTransform(info.transform, rise)) info.transform = rise;
    UIView *title = sg_titleElement;
    if (title) {
        CGAffineTransform slide = CGAffineTransformMakeTranslation(round(shift), 0);
        if (!CGAffineTransformEqualToTransform(title.transform, slide)) title.transform = slide;
        // Closed it reaches as far as Spotify meant it to; moved, only as far as the controls it moved toward.
        CGFloat room = CGFLOAT_MAX;
        if (isStageOpen()) {
            room = trailingEdgeIn(info) - kTitleGap - (CGRectGetMinX(untransformed(title, info)) + shift);
        }
        clipTitle(title, room);
    }

    if (sg_moving) return;

    if (sg_inlineMode == SGRPlayerInlineModeNone) {
        clearLayerMask(info);
        info.alpha = 1.0;
        return;
    }
    if (sg_inlineMode == SGRPlayerInlineModeLyrics) {
        clearLayerMask(info);
        info.alpha = (!sg_alone || keepsTitle()) ? 1.0 : 0.0;
        return;
    }
    if (!queueUsesLiveHeader() || !host || !l.ok) {
        clearLayerMask(info);
        info.alpha = 0.0;
        return;
    }

    CGRect row = untransformed(info, host);
    CGFloat stageTopY = CGRectGetMinY(l.stage);
    CGFloat stageBotY = CGRectGetMaxY(l.stage);
    CGFloat infoTopInHost = CGRectGetMinY(row) + round(lift) - scrollY;
    CGFloat infoBotInHost = infoTopInHost + info.bounds.size.height;
    if (scrollY > 0.5) {
        CGFloat fadeHost = MIN(14.0, scrollY - 0.5);
        CGFloat topLocalY = stageTopY - infoTopInHost;
        CGFloat botLocalY = info.bounds.size.height + 24.0;
        if (topLocalY >= botLocalY - 0.5 || infoBotInHost + 8.0 <= stageTopY) {
            info.alpha = 0.0;
            clearLayerMask(info);
        } else {
            info.alpha = 1.0;
            CGRect maskRect = CGRectMake(-32.0, topLocalY, info.bounds.size.width + 64.0, botLocalY - topLocalY);
            applyVerticalFeatherMask(info, maskRect, fadeHost, 0.0);
        }
    } else if (scrollY < -0.5) {
        if (infoTopInHost >= stageBotY) {
            info.alpha = 0.0;
            clearLayerMask(info);
        } else if (infoBotInHost > stageBotY - 38.0) {
            CGFloat topLocalY = -24.0;
            CGFloat botLocalY = stageBotY - infoTopInHost;
            if (botLocalY <= topLocalY + 0.5) {
                info.alpha = 0.0;
                clearLayerMask(info);
            } else {
                info.alpha = 1.0;
                CGRect maskRect = CGRectMake(-32.0, topLocalY, info.bounds.size.width + 64.0, botLocalY - topLocalY);
                applyVerticalFeatherMask(info, maskRect, 0.0, 38.0);
            }
        } else {
            info.alpha = 1.0;
            clearLayerMask(info);
        }
    } else {
        info.alpha = 1.0;
        clearLayerMask(info);
    }
}

static CGAffineTransform thumbTransform(SGRLyricsLayout l);

static void applyQueueLiveHeaderScroll(SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l, CGFloat scrollY) {
    if (!overlay || !host || !l.ok) return;
    if (!queueUsesLiveHeader()) {
        clearLayerMask(overlay.thumb);
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
        applyInfoPlacement(sg_info.viewIfLoaded, host, l, 0.0);
        return;
    }

    if (l.hasInlineCover) {
        clearLayerMask(overlay.thumb);
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
        applyInfoPlacement(sg_info.viewIfLoaded, host, l, scrollY);
        return;
    }

    CGAffineTransform baseThumb = thumbTransform(l);
    CGAffineTransform movedThumb = (fabs(scrollY) > 0.01)
        ? CGAffineTransformConcat(baseThumb, CGAffineTransformMakeTranslation(0.0, -scrollY))
        : baseThumb;
    if (!CGAffineTransformEqualToTransform(overlay.thumb.transform, movedThumb)) {
        overlay.thumb.transform = movedThumb;
    }

    CGFloat stageTopY = CGRectGetMinY(l.stage);
    CGFloat stageBotY = CGRectGetMaxY(l.stage);
    CGFloat thumbTopInHost = CGRectGetMinY(l.thumb) - scrollY;
    CGFloat thumbBotInHost = CGRectGetMaxY(l.thumb) - scrollY;
    CGFloat coverW = overlay.thumb.bounds.size.width;
    CGFloat coverH = overlay.thumb.bounds.size.height;
    CGFloat thumbScale = (coverW > 0.0) ? (l.thumb.size.width / coverW) : 1.0;
    CGFloat padLocal = 48.0;

    if (scrollY > 0.5) {
        if (thumbBotInHost + 14.0 <= stageTopY || thumbScale <= 0.01) {
            overlay.thumb.alpha = 0.0;
            overlay.thumb.hidden = YES;
            clearLayerMask(overlay.thumb);
        } else {
            CGFloat topLocalY = (stageTopY - thumbTopInHost) / thumbScale;
            CGFloat botLocalY = coverH + padLocal;
            if (botLocalY - topLocalY <= 0.5) {
                overlay.thumb.alpha = 0.0;
                overlay.thumb.hidden = YES;
                clearLayerMask(overlay.thumb);
            } else {
                overlay.thumb.hidden = NO;
                overlay.thumb.alpha = 1.0;
                CGFloat fadeHost = MIN(14.0, scrollY - 0.5);
                CGRect maskRect = CGRectMake(-padLocal, topLocalY, coverW + padLocal * 2.0, botLocalY - topLocalY);
                applyVerticalFeatherMask(overlay.thumb, maskRect, fadeHost / thumbScale, 0.0);
            }
        }
    } else if (scrollY < -0.5) {
        if (thumbTopInHost - 10.0 >= stageBotY || thumbScale <= 0.01) {
            overlay.thumb.alpha = 0.0;
            overlay.thumb.hidden = YES;
            clearLayerMask(overlay.thumb);
        } else if (thumbBotInHost + 14.0 > stageBotY - 38.0) {
            CGFloat topLocalY = -padLocal;
            CGFloat botLocalY = (stageBotY - thumbTopInHost) / thumbScale;
            if (botLocalY - topLocalY <= 0.5) {
                overlay.thumb.alpha = 0.0;
                overlay.thumb.hidden = YES;
                clearLayerMask(overlay.thumb);
            } else {
                overlay.thumb.hidden = NO;
                overlay.thumb.alpha = 1.0;
                CGRect maskRect = CGRectMake(-padLocal, topLocalY, coverW + padLocal * 2.0, botLocalY - topLocalY);
                applyVerticalFeatherMask(overlay.thumb, maskRect, 0.0, 38.0 / thumbScale);
            }
        } else {
            overlay.thumb.hidden = NO;
            overlay.thumb.alpha = 1.0;
            clearLayerMask(overlay.thumb);
        }
    } else {
        overlay.thumb.hidden = NO;
        overlay.thumb.alpha = 1.0;
        clearLayerMask(overlay.thumb);
    }

    applyInfoPlacement(sg_info.viewIfLoaded, host, l, scrollY);
}

// The unit's row lays its arranged views out after the unit's own pass, so the transforms go on after it.
static void placeTitleRow(SGRLyricsLayout l) {
    UIView *info = sg_info.viewIfLoaded;
    if (!info) return;
    CGFloat scrollY = (sg_inlineMode == SGRPlayerInlineModeQueue && !sg_moving && queueUsesLiveHeader())
        ? currentPortraitQueueScrollY()
        : 0.0;
    applyInfoPlacement(info, sg_host, l, scrollY);
}

static UILabel *findPrimaryLabelIn(UIView *view) {
    if (!view) return nil;
    if ([view isKindOfClass:UILabel.class]) return (UILabel *)view;
    __block UILabel *best = nil;
    SGForEachView(view, ^(UIView *sub) {
        if (![sub isKindOfClass:UILabel.class] || sub.hidden || sub.alpha < 0.01) return;
        UILabel *lbl = (UILabel *)sub;
        if ([lbl.text isEqualToString:@"E"] && lbl.bounds.size.width < 18.0) return;
        if (!best || lbl.font.pointSize > best.font.pointSize + 0.1 ||
            (fabs(lbl.font.pointSize - best.font.pointSize) <= 0.1 && lbl.bounds.size.width > best.bounds.size.width)) {
            best = lbl;
        }
    });
    return best;
}

BOOL SGRPlayerReadInfoLayoutMetrics(SGRPlayerInfoLayoutMetrics *outMetrics,
                                    UIFont * __autoreleasing *outTitleFont,
                                    UIColor * __autoreleasing *outTitleColor,
                                    UIFont * __autoreleasing *outSubtitleFont,
                                    UIColor * __autoreleasing *outSubtitleColor) {
    if (outMetrics) memset(outMetrics, 0, sizeof(*outMetrics));
    UIView *host = sg_host;
    UIView *info = sg_info.viewIfLoaded;
    UIView *titleEl = sg_titleElement;
    if (!host || !info || !titleEl || ![titleEl isDescendantOfView:info]) return NO;
    SGRLyricsLayout l = layoutIn(host, SGRPlayerInlineModeQueue);
    if (!l.ok) return NO;

    CGRect infoRectInHost = untransformed(info, host);
    CGFloat dyToHeaderTop = CGRectGetMinY(infoRectInHost) + round(l.lift) - CGRectGetMinY(l.thumb);
    CGFloat shiftDelta = round(l.shift) - titleEl.transform.tx;

    CGRect titleElInInfo = [info convertRect:titleEl.bounds fromView:titleEl];
    CGFloat textLeft = titleElInInfo.origin.x + CGRectGetMinX(infoRectInHost) + shiftDelta;

    UIView *addBtn = SGRPlayerInfoAddButton();
    UIView *banBtn = SGRPlayerInfoDislikeButton();
    BOOL hasAdd = NO;
    CGPoint addCenter = CGPointZero;
    if (addBtn && [addBtn isDescendantOfView:info]) {
        CGRect r = [info convertRect:addBtn.bounds fromView:addBtn];
        if (r.size.width >= 12.0 && r.size.height >= 12.0) {
            hasAdd = YES;
            addCenter = CGPointMake(CGRectGetMidX(r) + CGRectGetMinX(infoRectInHost), CGRectGetMidY(r) + dyToHeaderTop);
        }
    }
    BOOL hasBan = NO;
    CGPoint banCenter = CGPointZero;
    if (banBtn && [banBtn isDescendantOfView:info]) {
        CGRect r = [info convertRect:banBtn.bounds fromView:banBtn];
        if (r.size.width >= 12.0 && r.size.height >= 12.0) {
            hasBan = YES;
            banCenter = CGPointMake(CGRectGetMidX(r) + CGRectGetMinX(infoRectInHost), CGRectGetMidY(r) + dyToHeaderTop);
        }
    }

    CGFloat edge = trailingEdgeIn(info);
    CGFloat textMaxRight = (edge < CGFLOAT_MAX * 0.5) ? (edge - kTitleGap + CGRectGetMinX(infoRectInHost))
                                                      : (CGRectGetMaxX(host.bounds) - CGRectGetMinX(l.thumb));
    CGFloat availW = MAX(40.0, textMaxRight - textLeft);

    UIView *titleView = SGRFindByIdentifier(info, @"now-playing-title-label", &kTitleKey);
    UIView *subView = SGRFindByIdentifier(info, @"now-playing-subtitle-label", &kSubtitleKey);
    UILabel *tLabel = findPrimaryLabelIn(titleView);
    UILabel *sLabel = findPrimaryLabelIn(subView);

    CGRect titleFrame = CGRectMake(textLeft, 14.0, availW, 25.0);
    if (titleView && [titleView isDescendantOfView:info] && titleView.bounds.size.height >= 12.0) {
        CGRect r = [info convertRect:titleView.bounds fromView:titleView];
        titleFrame = CGRectMake(textLeft, r.origin.y + dyToHeaderTop, availW, r.size.height);
    }
    CGRect subFrame = CGRectMake(textLeft, CGRectGetMaxY(titleFrame) + 1.0, availW, 19.0);
    if (subView && [subView isDescendantOfView:info] && subView.bounds.size.height >= 10.0) {
        CGRect r = [info convertRect:subView.bounds fromView:subView];
        subFrame = CGRectMake(textLeft, r.origin.y + dyToHeaderTop, availW, r.size.height);
    }

    NSArray<UIView *> *leadingViews = leadingInfoViews(info, titleEl);
    CGFloat mediaBottomY = MAX(CGRectGetMaxY(titleFrame), CGRectGetMaxY(subFrame));
    if (leadingViews.count > 0) {
        captureInlinePodcastCoverCorners(leadingViews);
        for (UIView *sib in leadingViews) {
            CGRect sibRect = untransformed(sib, info);
            mediaBottomY = MAX(mediaBottomY, CGRectGetMaxY(sibRect) + dyToHeaderTop);
        }
    }
    if (outMetrics) {
        outMetrics->valid = YES;
        outMetrics->textLeft = textLeft;
        outMetrics->textMaxRight = textMaxRight;
        outMetrics->titleFrame = titleFrame;
        outMetrics->subtitleFrame = subFrame;
        outMetrics->hasAddButton = hasAdd;
        outMetrics->addButtonCenter = addCenter;
        outMetrics->hasDislikeButton = hasBan;
        outMetrics->dislikeButtonCenter = banCenter;
        outMetrics->hasInlineCover = (leadingViews.count > 0);
        outMetrics->mediaBottomY = mediaBottomY;
    }
    if (outTitleFont && tLabel.font) *outTitleFont = tLabel.font;
    if (outTitleColor && tLabel.textColor) *outTitleColor = tLabel.textColor;
    if (outSubtitleFont && sLabel.font) *outSubtitleFont = sLabel.font;
    if (outSubtitleColor && sLabel.textColor) *outSubtitleColor = sLabel.textColor;
    return YES;
}

static void place(SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l);
static CGFloat thumbRadius(SGRLyricsLayout l, BOOL open);

void SGRPlayerSyncQueueLiveHeaderForScroll(CGFloat scrollY) {
    if (sg_inlineMode != SGRPlayerInlineModeQueue || sg_moving || !sg_host) return;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    if (!overlay || overlay.superview != sg_host) return;
    SGRQueueView *q = overlay.existingQueue;
    if (!q || q.landscapeMode || q.hidden || !q.usingLivePlayerHeader) {
        clearLayerMask(overlay.thumb);
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
        UIView *info = sg_info.viewIfLoaded;
        clearLayerMask(info);
        if (info) info.alpha = 0.0;
        return;
    }
    SGRLyricsLayout l = layoutIn(sg_host, SGRPlayerInlineModeQueue);
    if (!l.ok) return;
    [UIView performWithoutAnimation:^{
        place(overlay, sg_host, l);
        overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
        applyQueueLiveHeaderScroll(overlay, sg_host, l, scrollY);
    }];
}

#pragma mark - opening and closing

BOOL SGRPlayerLyricsAvailable(void) {
    if ([SGURIString(SGPlayerState().track.URI) hasPrefix:@"spotify:media:"]) return NO;
    NSString *track = SGKaraokePlayingTrack();
    return track != nil && SGKaraokeLinesForTrack(track) != nil;
}

BOOL SGRPlayerLyricsOpen(void) {
    return sg_inlineMode == SGRPlayerInlineModeLyrics;
}

UIView *SGRPlayerSpotifyView(void) {
    return sg_host;
}

CGRect SGRPlayerLyricsThumbFrameIn(UIView *host) {
    if (!SGRPlayerLyricsOpen() || !host) return CGRectNull;
    UIView *playerHost = sg_host;
    if (!playerHost) return CGRectNull;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(playerHost, &kOverlayKey);
    if (overlay.superview == playerHost && overlay.thumb.bounds.size.width > 0) {
        return [host convertRect:overlay.thumb.bounds fromView:overlay.thumb];
    }
    SGRLyricsLayout l = layoutIn(playerHost, SGRPlayerInlineModeLyrics);
    if (!l.ok || CGRectIsNull(l.thumb)) return CGRectNull;
    return [host convertRect:l.thumb fromView:playerHost];
}

BOOL SGRPlayerLyricsThumbShown(void) {
    return SGRPlayerLyricsOpen() && (!sg_alone || keepsTitle());
}

void SGRPlayerSetLyricsThumbHidden(BOOL hidden) {
    sg_thumbKeptHidden = hidden;
    UIView *host = sg_host;
    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    if (!overlay) return;
    if (SGRPlayerLyricsOpen()) {
        BOOL inlineCover = layoutIn(host, SGRPlayerInlineModeLyrics).hasInlineCover;
        overlay.thumb.alpha = (inlineCover || hidden || (sg_alone && !keepsTitle())) ? 0.0 : 1.0;
    } else if (!hidden && !SGRPlayerQueueOpen()) {
        overlay.thumb.alpha = 1.0;
    }
}

BOOL SGRPlayerQueueOpen(void) {
    return sg_inlineMode == SGRPlayerInlineModeQueue;
}

CGFloat SGRPlayerQueueScrollOffset(void) {
    if (!sg_host) return 0.0;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    return overlay.existingQueue ? overlay.existingQueue.currentScrollOffset : 0.0;
}

void SGRPlayerSetQueueScrollOffset(CGFloat offset) {
    if (!sg_host) return;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    if (overlay.existingQueue) overlay.existingQueue.currentScrollOffset = offset;
}

UIView *SGRPlayerHost(void) {
    return sg_host;
}

static BOOL isInfoSubtreeVisible(UIView *view, UIView *infoRoot) {
    for (UIView *v = view; v && v != infoRoot; v = v.superview) {
        if (v.hidden || v.alpha < 0.01) return NO;
    }
    return YES;
}

static BOOL isAddToView(UIView *view) {
    if (!view) return NO;
    if ([view.accessibilityIdentifier isEqualToString:@"Components.UI.AddToButton"] || SGHasClass(view, @"AddTo")) return YES;
    return NO;
}

static BOOL isInteractiveInfoControl(UIView *view) {
    if (!view || view.hidden || view.alpha < 0.01) return NO;
    if ([view isKindOfClass:UIControl.class]) return [(UIControl *)view isEnabled];
    __block BOOL found = NO;
    SGForEachView(view, ^(UIView *sub) {
        if (!found && !sub.hidden && sub.alpha >= 0.01 &&
            (([sub isKindOfClass:UIControl.class] && [(UIControl *)sub isEnabled]) ||
             (sub.userInteractionEnabled && sub.gestureRecognizers.count > 0))) {
            found = YES;
        }
    });
    return found || (view.userInteractionEnabled && view.gestureRecognizers.count > 0) || view.isAccessibilityElement;
}

UIView *SGRPlayerInfoAddButton(void) {
    UIView *info = sg_info.viewIfLoaded;
    if (!info) return nil;
    UIView *add = SGRFindByIdentifier(info, @"Components.UI.AddToButton", &kInfoAddKey);
    if (add && isInfoSubtreeVisible(add, info)) return add;
    UIStackView *row = SGRowIn(info);
    for (UIView *item in row.arrangedSubviews) {
        if (isInfoSubtreeVisible(item, info) &&
            ([item.accessibilityIdentifier isEqualToString:@"Components.UI.AddToButton"] || SGHasClass(item, @"AddToButton"))) {
            return item;
        }
    }
    return nil;
}

UIView *SGRPlayerInfoDislikeButton(void) {
    UIView *info = sg_info.viewIfLoaded;
    UIView *title = sg_titleElement;
    if (!info || !title) return nil;
    UIView *addBtn = SGRPlayerInfoAddButton();
    UIStackView *row = SGRowIn(info);
    if (!row) return nil;
    CGFloat titleRight = CGRectGetMaxX(untransformed(title, info));
    for (UIView *item in row.arrangedSubviews) {
        if (!item || item == title || !isInfoSubtreeVisible(item, info)) continue;
        if (addBtn && (item == addBtn || [item isDescendantOfView:addBtn])) continue;
        if (addBtn && [addBtn isDescendantOfView:item]) {
            for (UIView *sub in item.subviews) {
                if (!sub || sub == addBtn || [addBtn isDescendantOfView:sub] || isAddToView(sub)) continue;
                if (sub.bounds.size.width >= 16.0 && sub.bounds.size.width <= 64.0 &&
                    sub.bounds.size.height >= 16.0 && sub.bounds.size.height <= 64.0 &&
                    isInteractiveInfoControl(sub)) {
                    return sub;
                }
            }
            continue;
        }
        if (isAddToView(item)) continue;
        CGRect f = untransformed(item, info);
        if (CGRectGetMinX(f) >= titleRight - 8.0 &&
            f.size.width >= 16.0 && f.size.width <= 64.0 &&
            f.size.height >= 16.0 && f.size.height <= 64.0 &&
            isInteractiveInfoControl(item)) {
            return item;
        }
    }
    return nil;
}

UIView *SGRPlayerSnapshotQueueTransport(void) {
    UIView *host = sg_host;
    if (!host || host.bounds.size.height < kLivingHeight) return nil;
    UIView *container = [[UIView alloc] initWithFrame:host.bounds];
    container.backgroundColor = UIColor.clearColor;
    container.userInteractionEnabled = NO;

    UIView *dur = sg_duration.viewIfLoaded;
    UIView *info = sg_info.viewIfLoaded;
    UIView *floating = sg_floating.viewIfLoaded;
    UIView *stack = SGRFindByIdentifier(host, @"npv.bottomStackView", &kStackKey);
    BOOL snappedDur = NO;

    if (stack) {
        for (UIView *sub in stack.subviews) {
            if (!sub || sub.hidden || sub.alpha < 0.01) continue;
            if (sub == info || sub == floating) continue;
            if ([info isDescendantOfView:sub] || [floating isDescendantOfView:sub]) continue;
            UIResponder *owner = sub.nextResponder;
            if ([owner isKindOfClass:UIViewController.class] && SGClassNamed(owner.class, @"Footer")) {
                continue;
            }
            CGRect frameInHost = [sub convertRect:sub.bounds toView:host];
            if (CGRectGetMidY(frameInHost) > host.bounds.size.height - 96.0) continue;
            UIView *snap = [sub snapshotViewAfterScreenUpdates:NO];
            if (snap) {
                snap.frame = frameInHost;
                [container addSubview:snap];
                if (sub == dur || (dur && [dur isDescendantOfView:sub])) snappedDur = YES;
            }
        }
    }
    if (!snappedDur && dur && !dur.hidden && dur.alpha > 0.01) {
        UIView *snap = [dur snapshotViewAfterScreenUpdates:NO];
        if (snap) {
            snap.frame = [dur convertRect:dur.bounds toView:host];
            [container addSubview:snap];
        }
    }
    return container.subviews.count > 0 ? container : nil;
}
#pragma mark - the screen stays on

// Whether this feature holds the idle timer off. It lets go only of a hold it took, and takes the hold again when
// something else (the driver's own timer) has let go of it meanwhile.
static BOOL sg_awake;

static void setAwake(BOOL on, NSString *why) {
    UIApplication *app = UIApplication.sharedApplication;
    if (on == sg_awake && (!on || app.idleTimerDisabled)) return;
    sg_awake = on;
    app.idleTimerDisabled = on;
    if (on) SGLog(@"redesign lyrics: screen kept on");
    else SGLog(@"redesign lyrics: screen released (%@)", why);
}

// Main thread. Asked at each change of what it depends on: the lyrics open or shut, player visibility,
// the player's state, the app coming back. The switch is read at those changes: its page cannot be reached with the lyrics open.
static void syncAwake(void) {
    // Every player state report lands here, most with the lyrics shut and nothing held.
    BOOL lyricsOpen = (sg_inlineMode == SGRPlayerInlineModeLyrics);
    if (!lyricsOpen && !sg_awake) return;
    SPTPlayerState *state = SGPlayerState();
    NSString *why = !lyricsOpen ? @"lyrics closed"
                  : !sg_playerVisible ? @"player minimized"
                  : !SGEnabled(SGRKeyLyricsKeepAwake) ? @"switch off"
                  : !(state.isPlaying && !state.isPaused) ? @"paused"
                  : UIApplication.sharedApplication.applicationState != UIApplicationStateActive ? @"app not active" : nil;
    setAwake(why == nil, why);
}

// Puts the overlay's own views where the measurements say, without animating. The thumbnail is laid out
// at the size and place Spotify draws its cover at and moved by its transform alone, so a pass that
// runs while it is up leaves it exactly where the eye has it: the two are worked out from one
// measurement. Bounds and a center, not a frame, since both views can be under a transform.
static void place(SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l) {
    if (!CGRectEqualToRect(overlay.frame, host.bounds)) overlay.frame = host.bounds;
    CGRect cover = [overlay convertRect:l.cover fromView:host], stage = [overlay convertRect:l.stage fromView:host];
    CGPoint coverMid = CGPointMake(CGRectGetMidX(cover), CGRectGetMidY(cover));
    if (!CGSizeEqualToSize(overlay.thumb.bounds.size, cover.size)) {
        overlay.thumb.bounds = (CGRect){CGPointZero, cover.size};
    }
    if (hypot(overlay.thumb.center.x - coverMid.x, overlay.thumb.center.y - coverMid.y) > 0.25) {
        overlay.thumb.center = coverMid;
    }
    if (!CGRectEqualToRect(overlay.cover.frame, overlay.thumb.bounds)) {
        overlay.cover.frame = overlay.thumb.bounds;
    }
    SGRShadowPlate *plate = SGRShadowPlateIn(overlay.thumb, &kPlateKey);
    CGPoint plateMid = CGPointMake(CGRectGetMidX(overlay.thumb.bounds), CGRectGetMidY(overlay.thumb.bounds));
    if (!CGSizeEqualToSize(plate.bounds.size, overlay.thumb.bounds.size)) {
        plate.bounds = overlay.thumb.bounds;
    }
    if (hypot(plate.center.x - plateMid.x, plate.center.y - plateMid.y) > 0.25) {
        plate.center = plateMid;
    }
    CGPoint stageMid = CGPointMake(CGRectGetMidX(stage), CGRectGetMidY(stage));
    if (!CGSizeEqualToSize(overlay.stage.bounds.size, stage.size)) {
        overlay.stage.bounds = (CGRect){CGPointZero, stage.size};
    }
    if (hypot(overlay.stage.center.x - stageMid.x, overlay.stage.center.y - stageMid.y) > 0.25) {
        overlay.stage.center = stageMid;
    }
    if (overlay.existingQueue) {
        SGRLyricsLayout ql = (sg_inlineMode == SGRPlayerInlineModeQueue) ? l : layoutIn(host, SGRPlayerInlineModeQueue);
        if (ql.ok) {
            CGRect qStage = [overlay convertRect:ql.stage fromView:host];
            CGFloat sideMargin = MAX(16.0, round(CGRectGetMinX(ql.thumb)));
            if (fabs(overlay.existingQueue.portraitSideMargin - sideMargin) > 0.25) {
                overlay.existingQueue.portraitSideMargin = sideMargin;
            }
            CGPoint qMid = CGPointMake(CGRectGetMidX(qStage), CGRectGetMidY(qStage));
            if (!CGSizeEqualToSize(overlay.existingQueue.bounds.size, qStage.size)) {
                overlay.existingQueue.bounds = (CGRect){CGPointZero, qStage.size};
            }
            if (hypot(overlay.existingQueue.center.x - qMid.x, overlay.existingQueue.center.y - qMid.y) > 0.25) {
                overlay.existingQueue.center = qMid;
            }
        }
    }
    if (overlay.subviews.lastObject != overlay.thumb) [overlay bringSubviewToFront:overlay.thumb];
    if (l.hasInlineCover) {
        clearLayerMask(overlay.thumb);
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
    } else if (sg_inlineMode != SGRPlayerInlineModeQueue || sg_moving) {
        overlay.thumb.hidden = NO;
    }
    overlay.lyrics.anchor = l.anchor - CGRectGetMinY(l.stage);
}

// Where the thumbnail's view has to go to land on `l.thumb`, as a transform about its own center: the
// shadow and the corners travel with it that way, instead of a shadow redrawn on every frame.
static CGAffineTransform thumbTransformToRect(CGRect cover, CGRect thumb) {
    CGFloat scale = cover.size.width > 0 ? thumb.size.width / cover.size.width : 1;
    CGAffineTransform move = CGAffineTransformMakeTranslation(round(CGRectGetMidX(thumb) - CGRectGetMidX(cover)),
                                                             round(CGRectGetMidY(thumb) - CGRectGetMidY(cover)));
    return CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale), move);
}

static CGAffineTransform thumbTransform(SGRLyricsLayout l) {
    return thumbTransformToRect(l.cover, l.thumb);
}

// The corners as they will be drawn: a radius under a scale is drawn scaled, so the thumbnail asks for
// the radius it wants divided by the shrink, and the two ends of the animation are the cover's corners, as large as they
// are drawn, and 8pt ones.
static CGFloat thumbRadius(SGRLyricsLayout l, BOOL open) {
    if (!open) return SGRPlayerCoverRadius() * SGRPlayerCoverScale();
    CGFloat scale = l.cover.size.width > 0 ? l.thumb.size.width / l.cover.size.width : 1;
    return scale > 0 ? SGRRadiusCover / scale : SGRRadiusArtwork;
}

#pragma mark - the lines on their own

// After kRest without a touch while the song plays, everything but the lines fades -- the header row, the
// thumbnail, the title row and the controls -- and the lines grow up and down into the whole safe area, the
// way the Music app leaves its lyrics alone. The lines scroll as they always do and leave the rest hidden; a
// tap on them where they were with the rest up seeks, and a tap anywhere else brings it all back and is not a
// seek. A pause brings it back and keeps it; VoiceOver, a sheet over the player and the app in the background
// keep it up. A scroll on through the lines hides it at once, and a scroll back brings it back.
// Sing's mic stays with the lines, and a touch on it is the mic's: it does not bring the rest back.
//
// The tap is a recognizer on the player that recognizes with any other, and a button takes its own tap:
// UIKit gives a control its tap over a tap recognizer above it. A faded view takes no touch (UIKit's hit
// test skips it), so a tap where the thumbnail or a button was only wakes. A drag or a second finger fails
// it. While they are alone the lines' own tap, the one that seeks, keeps to where they were with the rest up
// (seeksBelow to seeksAbove), and the recognizer takes no touch where that tap seeks (tapSeeksAt:).

// What fades: every view of Spotify's bottom stack but the chips (gone while the lines are up), which is the
// title row, the progress bar, the buttons, the footer and a volume row where the phone has one; the header
// row's unit; and the thumbnail. Each fades by its alpha and the stack is left alone. Without the stack, the
// units by name. Only views on screen are taken, and only the ones faded (sg_faded) come back, so nothing
// Spotify keeps hidden is shown. Keeping the title, the header row, the thumbnail and the title row stay.
static NSHashTable<UIView *> *sg_faded;

static NSArray<UIView *> *fadingViews(void) {
    BOOL keeps = keepsTitle();
    UIView *floating = sg_floating.viewIfLoaded, *info = keeps ? sg_info.viewIfLoaded : nil;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    UIView *header = keeps ? nil : sg_header.viewIfLoaded, *thumb = keeps ? nil : overlay.thumb;
    if (header && !header.hidden && header.alpha > 0.01) [views addObject:header];
    if (thumb && !thumb.hidden && thumb.alpha > 0.01) [views addObject:thumb];
    UIView *stack = SGRFindByIdentifier(sg_host, @"npv.bottomStackView", &kStackKey);
    if (stack) {
        for (UIView *view in stack.subviews) {
            if ([floating isDescendantOfView:view] || [info isDescendantOfView:view]) continue;
            if (!view.hidden && view.alpha > 0.01) [views addObject:view];
        }
        return views;
    }
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"InformationElementsUnit", @"DurationElementUnit", @"PlaybackControlsElementsUnit", @"FooterElementsUnit"];
    });
    // A unit's view answers to its controller as its next responder, wherever the unit sits in the tree.
    SGForEachView(sg_host, ^(UIView *view) {
        UIResponder *owner = view.nextResponder;
        if (![owner isKindOfClass:UIViewController.class] || ((UIViewController *)owner).viewIfLoaded != view) return;
        if (view == info) return;
        for (NSString *unit in names) {
            if (SGClassEndsWith(owner.class, unit) && !view.hidden && view.alpha > 0.01) [views addObject:view];
        }
    });
    return views;
}

BOOL SGRPlayerLyricsFadeView(UIView *view, BOOL fits) {
    if (!view) return NO;
    if (!fits) {
        view.alpha = 0;
        [sg_faded removeObject:view];
        return YES;
    }
    if (!sg_alone) return NO;
    view.alpha = 0;
    if (!sg_faded) sg_faded = [NSHashTable weakObjectsHashTable];
    [sg_faded addObject:view];
    return YES;
}

static void fadeControls(BOOL faded) {
    if (!sg_faded) sg_faded = [NSHashTable weakObjectsHashTable];
    if (faded) {
        for (UIView *view in fadingViews()) {
            view.alpha = 0;
            [sg_faded addObject:view];
        }
    } else {
        SGRPlayerLyricsOverlay *overlay = sg_host ? objc_getAssociatedObject(sg_host, &kOverlayKey) : nil;
        for (UIView *view in sg_faded) {
            if (sg_thumbKeptHidden && view == overlay.thumb) continue;
            view.alpha = 1;
        }
        [sg_faded removeAllObjects];
    }
}

#pragma mark - Queue drag-to-reorder hides bottom playback controls

static NSHashTable<UIView *> *sg_queueControlsFaded;
static NSMapTable<UIView *, NSValue *> *sg_queueControlsTransforms;
static UIViewPropertyAnimator *sg_queueControlsMoveAnim;
static UIViewPropertyAnimator *sg_queueControlsFadeAnim;
static NSUInteger sg_queueControlsGen;
static const CGFloat kQueueControlsSlideY = 80.0;

static NSArray<UIView *> *queueBottomControlViews(void) {
    UIView *floating = sg_floating.viewIfLoaded, *info = sg_info.viewIfLoaded;
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    UIView *stack = SGRFindByIdentifier(sg_host, @"npv.bottomStackView", &kStackKey);
    if (stack) {
        for (UIView *view in stack.subviews) {
            if ([floating isDescendantOfView:view] || [info isDescendantOfView:view]) continue;
            if ([sg_queueControlsFaded containsObject:view] || (!view.hidden && view.alpha > 0.01)) [views addObject:view];
        }
        return views;
    }
    static NSArray<NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @[@"DurationElementUnit", @"PlaybackControlsElementsUnit", @"FooterElementsUnit"];
    });
    SGForEachView(sg_host, ^(UIView *view) {
        UIResponder *owner = view.nextResponder;
        if (![owner isKindOfClass:UIViewController.class] || ((UIViewController *)owner).viewIfLoaded != view) return;
        if (view == info) return;
        for (NSString *unit in names) {
            if (SGClassEndsWith(owner.class, unit) && ([sg_queueControlsFaded containsObject:view] || (!view.hidden && view.alpha > 0.01))) [views addObject:view];
        }
    });
    return views;
}

static void ensureQueueControlsTables(void) {
    if (!sg_queueControlsFaded) sg_queueControlsFaded = [NSHashTable weakObjectsHashTable];
    if (!sg_queueControlsTransforms) sg_queueControlsTransforms = [NSMapTable weakToStrongObjectsMapTable];
}

static NSArray<UIView *> *captureQueueControlsForHide(void) {
    ensureQueueControlsTables();
    NSArray<UIView *> *targets = queueBottomControlViews();
    for (UIView *view in targets) {
        if (![sg_queueControlsTransforms objectForKey:view]) {
            [sg_queueControlsTransforms setObject:[NSValue valueWithCGAffineTransform:view.transform] forKey:view];
        }
        [sg_queueControlsFaded addObject:view];
    }
    return targets;
}

static void applyQueueControlsAlpha(BOOL hidden, NSArray<UIView *> *targets) {
    for (UIView *view in (hidden ? targets : sg_queueControlsFaded.allObjects)) {
        view.alpha = hidden ? 0.0 : 1.0;
    }
}

static void applyQueueControlsTransform(BOOL hidden, BOOL reduceMotion, NSArray<UIView *> *targets) {
    if (reduceMotion) return;
    for (UIView *view in (hidden ? targets : sg_queueControlsFaded.allObjects)) {
        NSValue *saved = [sg_queueControlsTransforms objectForKey:view];
        CGAffineTransform base = saved ? saved.CGAffineTransformValue : CGAffineTransformIdentity;
        view.transform = hidden ? CGAffineTransformTranslate(base, 0.0, kQueueControlsSlideY) : base;
    }
}

static void stopQueueControlsAnimators(void) {
    if (sg_queueControlsMoveAnim) {
        [sg_queueControlsMoveAnim stopAnimation:YES];
        sg_queueControlsMoveAnim = nil;
    }
    if (sg_queueControlsFadeAnim) {
        [sg_queueControlsFadeAnim stopAnimation:YES];
        sg_queueControlsFadeAnim = nil;
    }
}

static void setQueueControlsHidden(BOOL hidden, BOOL animated) {
    UIView *host = sg_host;
    if (hidden == sg_queueControlsHidden) return;
    if (hidden && (!host || sg_inlineMode != SGRPlayerInlineModeQueue || sg_moving)) return;
    sg_queueControlsHidden = hidden;
    NSUInteger gen = ++sg_queueControlsGen;
    BOOL reduceMotion = SGRReduceMotion();
    NSArray<UIView *> *targets = hidden ? captureQueueControlsForHide() : nil;

    stopQueueControlsAnimators();

    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    SGRLyricsLayout l = (host && sg_inlineMode == SGRPlayerInlineModeQueue) ? layoutIn(host, SGRPlayerInlineModeQueue) : (SGRLyricsLayout){0};

    void (^resizeQueue)(void) = ^{
        if (!overlay.existingQueue || !l.ok) return;
        CGRect qStage = [overlay convertRect:l.stage fromView:host];
        CGPoint qMid = CGPointMake(CGRectGetMidX(qStage), CGRectGetMidY(qStage));
        if (!CGSizeEqualToSize(overlay.existingQueue.bounds.size, qStage.size)) {
            overlay.existingQueue.bounds = (CGRect){CGPointZero, qStage.size};
        }
        if (hypot(overlay.existingQueue.center.x - qMid.x, overlay.existingQueue.center.y - qMid.y) > 0.25) {
            overlay.existingQueue.center = qMid;
        }
        [overlay.existingQueue layoutIfNeeded];
    };
    void (^cleanup)(void) = ^{
        if (!sg_queueControlsHidden && gen == sg_queueControlsGen) {
            [sg_queueControlsFaded removeAllObjects];
            [sg_queueControlsTransforms removeAllObjects];
        }
    };

    if (!animated) {
        [UIView performWithoutAnimation:^{
            applyQueueControlsAlpha(hidden, targets);
            applyQueueControlsTransform(hidden, reduceMotion, targets);
            resizeQueue();
        }];
        cleanup();
        return;
    }

    if (reduceMotion) {
        resizeQueue();
        UIViewPropertyAnimator *fadeAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0.18 curve:UIViewAnimationCurveEaseOut animations:^{
            applyQueueControlsAlpha(hidden, targets);
        }];
        [fadeAnim addCompletion:^(__unused UIViewAnimatingPosition pos) {
            if (gen == sg_queueControlsGen) sg_queueControlsFadeAnim = nil;
            cleanup();
        }];
        sg_queueControlsFadeAnim = fadeAnim;
        [fadeAnim startAnimation];
        return;
    }

    // Exact Apple Music MusicNowPlayingControlsViewController.setControlsHidden:animated: springs.
    UISpringTimingParameters *moveSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:300.0 damping:40.0 initialVelocity:CGVectorMake(0.0, 0.0)];
    UISpringTimingParameters *fadeSpring = [[UISpringTimingParameters alloc] initWithMass:1.0 stiffness:986.0 damping:62.0 initialVelocity:CGVectorMake(0.0, 0.0)];

    UIViewPropertyAnimator *moveAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0.0 timingParameters:moveSpring];
    [moveAnim addAnimations:^{
        applyQueueControlsTransform(hidden, NO, targets);
        resizeQueue();
    }];
    [moveAnim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        if (gen == sg_queueControlsGen) sg_queueControlsMoveAnim = nil;
        cleanup();
    }];

    UIViewPropertyAnimator *fadeAnim = [[UIViewPropertyAnimator alloc] initWithDuration:0.0 timingParameters:fadeSpring];
    [fadeAnim addAnimations:^{
        applyQueueControlsAlpha(hidden, targets);
    }];
    [fadeAnim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        if (gen == sg_queueControlsGen) sg_queueControlsFadeAnim = nil;
    }];

    sg_queueControlsMoveAnim = moveAnim;
    sg_queueControlsFadeAnim = fadeAnim;
    [moveAnim startAnimation];
    [fadeAnim startAnimation];
}

void SGRPlayerSetQueueControlsHidden(BOOL hidden, BOOL animated) {
    setQueueControlsHidden(hidden, animated);
}

// Where the lines go on their own: the whole safe area, kLyricsBottom in at both ends, over everything that
// faded. The safe area keeps them from under the status bar and the Dynamic Island. Keeping the title, they
// start where they did under it and grow down alone.
static CGRect aloneStage(UIView *host, SGRLyricsLayout l) {
    CGRect safe = UIEdgeInsetsInsetRect(host.bounds, host.safeAreaInsets);
    CGFloat top = keepsTitle() ? CGRectGetMinY(l.stage) : CGRectGetMinY(safe) + kLyricsBottom;
    return CGRectMake(CGRectGetMinX(l.stage), top, l.stage.size.width, CGRectGetMaxY(safe) - kLyricsBottom - top);
}

static void setAlone(BOOL alone, BOOL animated);
static BOOL coveredBySheet(void);

static void wireLyricsBrowsing(SGRKaraokeView *lyrics) {
    if (!lyrics || lyrics.browsingBegan) return;
    lyrics.browsingBegan = ^(BOOL onward) {
        if (!onward) setAlone(NO, YES);
        else if (!UIAccessibilityIsVoiceOverRunning() && !coveredBySheet()) setAlone(YES, YES);
    };
}

// A sheet, a menu or an alert over the player: the top controller on screen is not one the player is drawn
// in. The queue, devices and ⋯ sheets can be presented from the player's topmost parent rather than the
// player, which the player's own presentedViewController would miss, and Sing's explanation is an alert on
// the top controller (SGRSingButton.m).
BOOL SGRPlayerCoveredBySheet(void) {
    if (SGRSystemMenuShowsSheet()) return YES;
    UIViewController *top = SGTopController();
    UIView *host = sg_host;
    if (!top.viewIfLoaded || !host || [host isDescendantOfView:top.viewIfLoaded]) return NO;
    static NSUInteger logged;
    if (logged++ < 3) SGLog(@"redesign player: %@ over the player keeps the controls up", NSStringFromClass(top.class));
    return YES;
}

// Whether the clock runs: the lines up with the controls and not under the landscape player, the song playing with the
// app in front, no finger on the player and VoiceOver off (which keeps the controls up, and starts the clock again when it goes).
static BOOL mayCount(void) {
    SPTPlayerState *state = SGPlayerState();
    UIView *host = sg_host;
    return sg_playerVisible && SGRLyricsHideMode() != SGRLyricsHideOff && SGRPlayerLyricsOpen() && !sg_alone && !sg_touching && host.window && !SGRCoveredByWindow(host) && state && !state.isPaused
        && !UIAccessibilityIsVoiceOverRunning()
        && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

// Whether the controls may fade as it runs out: not under a sheet, nor while Sing gets ready.
static BOOL mayRest(void) {
    return mayCount() && !SGRPlayerCoveredBySheet() && SGSingCurrentState() != SGSingStatePreparing;
}

// The clock starts again at every touch. Run out while something keeps the controls up (a sheet, Sing getting
// ready, lines still being measured), it starts over, so they fade once that has gone.
static void restartRest(void) {
    [sg_rest invalidate];
    sg_rest = nil;
    if (!mayCount()) return;
    sg_rest = [NSTimer scheduledTimerWithTimeInterval:kRest repeats:NO block:^(NSTimer *timer) {
        sg_rest = nil;
        if (mayRest()) setAlone(YES, YES);
        if (!sg_alone) restartRest();
    }];
}

@interface SGRPlayerTouchWatcher : UIGestureRecognizer <UIGestureRecognizerDelegate>
@end

// Sees every touch on the player and takes none. It never recognizes: it holds the clock while a finger is
// down, so a hold on Sing's slider that runs past the rest fades nothing under it, and starts the clock once
// the last finger lifts. Nothing can end its watch early, or a scroll or a hold that recognized would start
// the clock under the finger.
@implementation SGRPlayerTouchWatcher
- (instancetype)init {
    if (!(self = [super initWithTarget:nil action:nil])) return nil;
    self.delegate = self;
    self.cancelsTouchesInView = NO;
    self.delaysTouchesBegan = NO;
    self.delaysTouchesEnded = NO;
    return self;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
- (BOOL)canBePreventedByGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}
- (BOOL)canPreventGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    sg_touching = YES;
    [sg_rest invalidate];
    sg_rest = nil;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self lifted:event];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self lifted:event];
}
- (void)lifted:(UIEvent *)event {
    for (UITouch *touch in [event touchesForGestureRecognizer:self]) {
        if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) return;
    }
    self.state = UIGestureRecognizerStateFailed;
}
// After the last finger, or the watch ended any other way.
- (void)reset {
    [super reset];
    if (!sg_touching) return;
    sg_touching = NO;
    if (!sg_alone) restartRest();
}
@end

@interface SGRPlayerWake : UITapGestureRecognizer <UIGestureRecognizerDelegate>
@end

// Takes no touch from anything under it, and lets every other recognizer have the same tap.
@implementation SGRPlayerWake
- (instancetype)init {
    if (!(self = [super initWithTarget:nil action:nil])) return nil;
    [self addTarget:self action:@selector(sgr_woke)];
    self.delegate = self;
    self.cancelsTouchesInView = NO;
    self.delaysTouchesEnded = NO;
    self.enabled = NO;
    return self;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}
// Sing's mic and its slider stay while the lines are alone, and a touch on them is theirs alone. So is a touch
// on a line the lines' own tap would seek to: it seeks and brings nothing back.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldReceiveTouch:(UITouch *)touch {
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    SGRKaraokeView *lines = overlay.lyrics;
    for (UIView *v = touch.view; v; v = v.superview) {
        if ([v isKindOfClass:SGRSingButton.class]) return NO;
        if (v == lines) return ![lines tapSeeksAt:[touch locationInView:lines]];
    }
    return YES;
}
- (void)sgr_woke {
    setAlone(NO, YES);
    restartRest();
}
@end

static void setAlone(BOOL alone, BOOL animated) {
    UIView *host = sg_host;
    if (alone == sg_alone || !host || (alone && !SGRPlayerLyricsOpen())) return;
    SGRLyricsLayout l = layoutIn(host, sg_inlineMode);
    // Going alone needs somewhere to put the lines. Coming back never waits for it: the controls and the
    // lines' tap are given back even when the player can no longer be measured.
    if (alone && !l.ok) return;
    sg_alone = alone;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
    CGFloat seeksBelow = 0, seeksAbove = 0;
    if (alone) {
        [sg_rest invalidate];
        sg_rest = nil;
        CGRect stage = l.stage;
        l.stage = aloneStage(host, l);
        seeksBelow = CGRectGetMinY(stage) - CGRectGetMinY(l.stage);
        seeksAbove = CGRectGetMaxY(stage) - CGRectGetMinY(l.stage);
    }
    // Alone, the lines seek only where they reached with the controls up. Coming back, nowhere until a turn of
    // the run loop later, then all the way: the tap that brought the controls back is still being handed round,
    // and must not seek.
    if (alone && overlay.superview) {
        overlay.lyrics.seeksBelow = seeksBelow;
        overlay.lyrics.seeksAbove = seeksAbove;
    } else if (overlay.superview) {
        overlay.lyrics.seeksBelow = CGFLOAT_MAX;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!sg_alone) overlay.lyrics.seeksAbove = 0;   // alone again since
        });
    }
    // Layout and opacity have their own timing; Reduce Motion dissolves the layout in place.
    void (^move)(void) = ^{
        if (!overlay.superview || !l.ok) return;
        place(overlay, host, l);
        overlay.thumb.transform = thumbTransform(l);
        // The lines take the new height and anchor in this same spring, so the sung line holds its place on screen
        // as the stage moves (SGRKaraokeView's layoutSubviews).
        [overlay.lyrics layoutIfNeeded];
    };
    void (^fade)(void) = ^{
        if (overlay.superview) overlay.lyrics.extrasHidden = alone;
        fadeControls(alone);
    };
    sg_wake.enabled = alone;
    if (animated) {
        SGRAnimateLayout(host, move, nil);
        // Going, the controls take their time, since nobody waits on them; coming back at a touch, they answer at
        // once, from wherever the fade out has got to.
        SGRAnimate(alone ? SGRMotionFade : SGRMotionRespond, fade, nil);
    } else {
        move();
        fade();
    }
    SGLog(@"redesign player: the lines %@", alone ? @"on their own" : @"with the controls");
}

static NSUInteger sg_transitionID = 0;

static void hideQueueView(SGRQueueView *q) {
    if (!q) return;
    q.hidden = YES;
    q.alpha = 0.0;
    q.transform = CGAffineTransformIdentity;
}

static void resetQueueOverlayState(SGRQueueView *q) {
    if (!q) return;
    [q setTransitionArtworkHidden:NO];
    [q setContentSlideOffset:0.0 opacity:1.0];
}

static void hideLyricsStage(SGRPlayerLyricsOverlay *overlay) {
    overlay.stage.hidden = YES;
    overlay.stage.alpha = 1.0;
    overlay.stage.transform = CGAffineTransformIdentity;
    if (overlay.existingLyrics) {
        overlay.existingLyrics.hidden = YES;
        overlay.existingLyrics.alpha = 1.0;
        [overlay.existingLyrics resetQueueSwitchEntrance];
    }
}

static void clearTransitionMasks(SGRPlayerLyricsOverlay *overlay) {
    clearLayerMask(overlay.thumb);
    clearLayerMask(sg_info.viewIfLoaded);
}

static void positionQueueStage(SGRQueueView *q, SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l) {
    q.portraitSideMargin = MAX(16.0, round(CGRectGetMinX(l.thumb)));
    CGRect qStage = [overlay convertRect:l.stage fromView:host];
    q.bounds = (CGRect){CGPointZero, qStage.size};
    q.center = CGPointMake(CGRectGetMidX(qStage), CGRectGetMidY(qStage));
}

static void applyThumbHiddenForInline(SGRPlayerLyricsOverlay *overlay, SGRLyricsLayout l) {
    if (l.hasInlineCover) {
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
    } else {
        overlay.thumb.hidden = NO;
    }
}

static void settleInlineHeader(SGRPlayerLyricsOverlay *overlay, SGRLyricsLayout l) {
    if (l.hasInlineCover) {
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0.0;
    } else {
        overlay.thumb.alpha = 1.0;
        overlay.thumb.transform = thumbTransform(l);
        overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
    }
    if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
    placeTitleRow(l);
}

static void (^makeStepBarrier(NSInteger count, void (^done)(BOOL)))(BOOL) {
    __block NSInteger remaining = count;
    return ^(BOOL finished) {
        if (--remaining == 0) done(finished);
    };
}

static void finishSwitchToLyrics(SGRPlayerLyricsOverlay *overlay, SGRQueueView *q, NSUInteger transitionID) {
    if (transitionID != sg_transitionID) return;
    sg_moving = NO;
    overlay.stage.alpha = 1.0;
    overlay.stage.transform = CGAffineTransformIdentity;
    [overlay.lyrics resetQueueSwitchEntrance];
    if (sg_inlineMode == SGRPlayerInlineModeLyrics && q) {
        hideQueueView(q);
        resetQueueOverlayState(q);
        clearTransitionMasks(overlay);
        setHeaderCenterHiddenForQueue(NO, NO, YES);
    }
}

static void setMode(SGRPlayerInlineMode targetMode, BOOL animated) {
    UIView *host = sg_host;
    if (targetMode == sg_inlineMode) return;
    if (!host) {
        SGLog(@"redesign player: the stage was asked for before the player laid out");
        return;
    }
    validCoverFrameIn(host);
    SGRPlayerInlineMode measureMode = (targetMode != SGRPlayerInlineModeNone) ? targetMode : sg_inlineMode;
    SGRLyricsLayout l = layoutIn(host, measureMode);
    if (targetMode == SGRPlayerInlineModeLyrics && sg_inlineMode == SGRPlayerInlineModeQueue && !l.ok) {
        l = layoutIn(host, SGRPlayerInlineModeQueue);
    }
    if (targetMode != SGRPlayerInlineModeNone && !l.ok) {
        SGLog(@"redesign player: the stage has nowhere to go (stage %.0fx%.0f, lift %.0f)", l.stage.size.width, l.stage.size.height, l.lift);
        return;
    }
    UIImage *picture = liveCoverImageIn(host);
    if (targetMode == SGRPlayerInlineModeLyrics && !picture) {
        SGLog(@"redesign player: no artwork read yet, stage stays down");
        return;
    }
    NSUInteger transition = ++sg_lyricsTransition;
    BOOL closing = (targetMode == SGRPlayerInlineModeNone);
    if (!closing && host.window) sg_playerVisible = YES;
    BOOL styled = SGRPlayerSkinShowing();   // it goes with this change as the stage opens, and comes with it as it closes
    if (closing && (!animated || !l.ok)) {
        ++sg_transitionID;
        if (sg_queueControlsHidden) setQueueControlsHidden(NO, NO);
        if (isStageOpen()) setAlone(NO, NO);
        sg_inlineMode = SGRPlayerInlineModeNone;
        syncAwake();
        SGRPlayerLyricsChanged();
        SGRPlayerQueueChanged();
        SGRPlayerLandscapeModeChanged();
        // There is no cover geometry to animate to during a DJ voice.
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
        [UIView performWithoutAnimation:^{
            [overlay restoreCoverList];
            SGRPlayerCoverList().alpha = 1.0;
            if (overlay.existingQueue) {
                overlay.existingQueue.hidden = YES;
                overlay.existingQueue.alpha = 0.0;
            }
            [overlay removeFromSuperview];
            clearTransitionMasks(overlay);
            if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
            setHeaderCenterHiddenForQueue(NO, NO, YES);
            [overlay.thumb.layer removeAllAnimations];
            [overlay.stage.layer removeAllAnimations];
            placeTitleRow((SGRLyricsLayout){0});
            sg_floating.viewIfLoaded.alpha = 1;
            SGRPlayerSetCoverHidden(NO);
        }];
        sg_moving = NO;
        [sg_rest invalidate];
        sg_rest = nil;
        return;
    }

    SGRPlayerLyricsOverlay *overlay = overlayIn(host);
    if (picture) overlay.cover.image = picture;
    UIViewAnimationOptions liveOpts = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;

    // Cross-switch between Lyrics and Queue while stage is already active.
    if (isStageOpen() && targetMode != SGRPlayerInlineModeNone) {
        if (sg_alone) setAlone(NO, animated);
        SGRQueueView *existingQ = overlay.existingQueue;
        CGFloat prevQueueScrollY = (sg_inlineMode == SGRPlayerInlineModeQueue && existingQ) ? existingQ.currentScrollOffset : 0.0;
        BOOL prevStageHidden = overlay.stage.hidden;
        BOOL prevQueueHidden = (!existingQ || existingQ.hidden);
        BOOL wasMoving = sg_moving;
        if (sg_queueControlsHidden) setQueueControlsHidden(NO, NO);
        NSUInteger transitionID = ++sg_transitionID;
        sg_inlineMode = targetMode;
        sg_moving = YES;
        syncAwake();
        SGRPlayerLyricsChanged();
        SGRPlayerQueueChanged();
        SGRPlayerLandscapeModeChanged();
        SGRLyricsLayout queueL = layoutIn(host, SGRPlayerInlineModeQueue);
        SGRLyricsLayout lyricsL = layoutIn(host, SGRPlayerInlineModeLyrics);
        if (!lyricsL.ok && queueL.ok) lyricsL = queueL;
        SGRLyricsLayout newL = (targetMode == SGRPlayerInlineModeLyrics) ? lyricsL : queueL;
        CGAffineTransform queueOutTransform = queueStageScaleTransform(queueL, lyricsL);
        CGAffineTransform lyricsToQueueScale = CGAffineTransformMakeScale(kLyricsToQueueScale, kLyricsToQueueScale);
        [UIView performWithoutAnimation:^{
            CGRect exitStageBounds = overlay.stage.bounds;
            CGPoint exitStageCenter = overlay.stage.center;
            place(overlay, host, newL);
            if (targetMode == SGRPlayerInlineModeQueue && lyricsL.ok && exitStageBounds.size.height > 0.0) {
                // Keep overlay.stage on its outgoing lyrics rect so lyrics don't jump while fading out.
                overlay.stage.bounds = exitStageBounds;
                overlay.stage.center = exitStageCenter;
            }
            clearTransitionMasks(overlay);
            [overlay hideCoverList:SGRPlayerCoverList()];
        }];

        if (targetMode == SGRPlayerInlineModeQueue) {
            SGRPlayerSetCoverHidden(YES);
            SGRQueueView *q = overlay.queue;
            BOOL queueFresh = (!wasMoving || prevQueueHidden);
            __block BOOL liveMode = NO;
            [UIView performWithoutAnimation:^{
                positionQueueStage(q, overlay, host, newL);
                if (queueFresh) {
                    q.transform = CGAffineTransformIdentity;
                    [q prepareForOpenTransition];
                    [q setTransitionArtworkHidden:NO];
                }
                liveMode = (!q.landscapeMode && q.usingLivePlayerHeader);
                if (liveMode) {
                    [q setHeaderOpacity:0.0];
                    [q setListSlideOffset:0.0];
                    [q setListOpacity:1.0];
                    if (queueFresh) {
                        [q layoutIfNeeded];
                        q.alpha = 0.0;
                        q.transform = (animated && !SGRReduceMotion()) ? lyricsToQueueScale : CGAffineTransformIdentity;
                    }
                } else if (queueFresh) {
                    q.alpha = 1.0;
                    q.transform = CGAffineTransformIdentity;
                    [q setHeaderOpacity:0.0];
                    [q setListOpacity:0.0];
                    [q setListSlideOffset:(animated && !SGRReduceMotion()) ? 14.0 : 0.0];
                }
                q.hidden = NO;
                applyThumbHiddenForInline(overlay, newL);
                if (!wasMoving) settleInlineHeader(overlay, newL);
            }];

            void (^returnHeader)(void) = ^{ settleInlineHeader(overlay, newL); };
            void (^fadeOutLyrics)(void) = ^{
                overlay.stage.alpha = 0.0;
                if (!SGRReduceMotion()) overlay.stage.transform = lyricsToQueueScale;
            };
            void (^fadeInQueue)(void) = ^{
                if (liveMode) {
                    q.alpha = 1.0;
                } else {
                    [q setHeaderOpacity:1.0];
                    [q setListOpacity:1.0];
                }
                setHeaderCenterHiddenForQueue(shouldHideHeaderCenterForQueue(), NO, YES);
            };
            void (^scaleInQueue)(void) = ^{
                if (liveMode) q.transform = CGAffineTransformIdentity;
                else [q setListSlideOffset:0.0];
            };
            void (^done)(BOOL) = ^(__unused BOOL finished) {
                if (transitionID != sg_transitionID) return;
                sg_moving = NO;
                if (sg_inlineMode == SGRPlayerInlineModeQueue) {
                    hideLyricsStage(overlay);
                    q.alpha = 1.0;
                    q.transform = CGAffineTransformIdentity;
                    resetQueueOverlayState(q);
                    [q syncLivePlayerHeaderMode];
                    setHeaderCenterHiddenForQueue(shouldHideHeaderCenterForQueue(), NO, YES);
                }
            };
            if (animated && !SGRReduceMotion()) {
                void (^stepDone)(BOOL) = makeStepBarrier(wasMoving ? 4 : 3, done);
                if (wasMoving) {
                    [UIView animateWithDuration:0.28 delay:0.0 usingSpringWithDamping:0.90 initialSpringVelocity:0.0 options:liveOpts animations:returnHeader completion:stepDone];
                }
                [UIView animateWithDuration:kLyricsToQueueOut delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | liveOpts animations:fadeOutLyrics completion:stepDone];
                [UIView animateWithDuration:kLyricsToQueueInFade delay:kLyricsToQueueInDelay options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:fadeInQueue completion:stepDone];
                [UIView animateWithDuration:kLyricsToQueueInSpring delay:kLyricsToQueueInDelay usingSpringWithDamping:0.92 initialSpringVelocity:0.0 options:liveOpts animations:scaleInQueue completion:stepDone];
            } else if (animated) {
                void (^stepDone)(BOOL) = makeStepBarrier(2, done);
                [UIView animateWithDuration:0.14 delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
                    overlay.stage.alpha = 0.0;
                } completion:stepDone];
                [UIView animateWithDuration:0.18 delay:0.04 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
                    returnHeader();
                    fadeInQueue();
                    scaleInQueue();
                } completion:stepDone];
            } else {
                returnHeader();
                fadeOutLyrics();
                fadeInQueue();
                scaleInQueue();
                done(YES);
            }
            [sg_rest invalidate];
            sg_rest = nil;
        } else {
            SGRPlayerSetCoverHidden(NO);
            SGRQueueView *q = overlay.existingQueue;
            BOOL wasLive = (!q || (!q.landscapeMode && q.usingLivePlayerHeader));
            BOOL stageFresh = (prevStageHidden || !wasMoving);
            if (stageFresh) {
                overlay.stage.transform = CGAffineTransformIdentity;
                overlay.stage.alpha = 0.0;
            }
            overlay.stage.hidden = NO;
            overlay.lyrics.hidden = NO;
            overlay.lyrics.alpha = 1.0;
            if (stageFresh) overlay.lyrics.frame = overlay.stage.bounds;
            wireLyricsBrowsing(overlay.lyrics);
            [UIView performWithoutAnimation:^{
                [overlay.lyrics layoutIfNeeded];
                if (stageFresh) {
                    overlay.stage.transform = CGAffineTransformIdentity;
                    if (animated && !SGRReduceMotion()) {
                        [overlay.lyrics prepareForQueueSwitchEntrance];
                    } else {
                        [overlay.lyrics resetQueueSwitchEntrance];
                    }
                }
            }];
            void (^done)(BOOL) = ^(__unused BOOL finished) { finishSwitchToLyrics(overlay, q, transitionID); };

            if (wasLive) {
                applyThumbHiddenForInline(overlay, newL);
                BOOL scrolledOffTop = (!wasMoving && prevQueueScrollY > 36.0);
                BOOL headerMoved = (!wasMoving && fabs(prevQueueScrollY) > 0.5 && !scrolledOffTop);
                BOOL animateHeader = headerMoved || wasMoving;
                if (!wasMoving) {
                    if (!newL.hasInlineCover) overlay.cover.layer.cornerRadius = thumbRadius(newL, YES);
                    [UIView performWithoutAnimation:^{
                        if (headerMoved) {
                            BOOL visibleInStage = (prevQueueScrollY > -0.5) || (fabs(prevQueueScrollY) < newL.stage.size.height);
                            if (!newL.hasInlineCover) {
                                overlay.thumb.transform = CGAffineTransformConcat(thumbTransform(newL), CGAffineTransformMakeTranslation(0.0, -prevQueueScrollY));
                                overlay.thumb.alpha = visibleInStage ? 1.0 : 0.0;
                            }
                            if (sg_info.viewIfLoaded) {
                                sg_info.viewIfLoaded.transform = CGAffineTransformMakeTranslation(0.0, round(newL.lift) - prevQueueScrollY);
                                sg_info.viewIfLoaded.alpha = visibleInStage ? 1.0 : 0.0;
                            }
                        } else {
                            if (!newL.hasInlineCover) {
                                overlay.thumb.transform = thumbTransform(newL);
                                overlay.thumb.alpha = scrolledOffTop ? 0.0 : 1.0;
                            }
                            if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = scrolledOffTop ? 0.0 : 1.0;
                            placeTitleRow(newL);
                        }
                    }];
                }
                void (^returnHeader)(void) = ^{ settleInlineHeader(overlay, newL); };
                void (^fadeOutQueue)(void) = ^{
                    if (q) {
                        q.alpha = 0.0;
                        if (!SGRReduceMotion()) q.transform = queueOutTransform;
                    }
                };
                void (^fadeInLyrics)(void) = ^{
                    overlay.stage.alpha = 1.0;
                    if (scrolledOffTop) {
                        if (!newL.hasInlineCover) overlay.thumb.alpha = 1.0;
                        if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
                    }
                    setHeaderCenterHiddenForQueue(NO, NO, YES);
                };
                if (animated && !SGRReduceMotion()) {
                    void (^stepDone)(BOOL) = makeStepBarrier(animateHeader ? 4 : 3, done);
                    if (animateHeader) {
                        [UIView animateWithDuration:0.28 delay:0.0 usingSpringWithDamping:0.90 initialSpringVelocity:0.0 options:liveOpts animations:returnHeader completion:stepDone];
                    }
                    [UIView animateWithDuration:kStageSwitchOut delay:0.0 options:UIViewAnimationOptionCurveEaseIn | liveOpts animations:fadeOutQueue completion:stepDone];
                    [UIView animateWithDuration:kStageSwitchInFade delay:kStageSwitchInDelay options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:fadeInLyrics completion:stepDone];
                    [overlay.lyrics animateQueueSwitchEntranceWithDelay:kStageSwitchLinesDelay completion:stepDone];
                } else {
                    returnHeader();
                    fadeOutQueue();
                    fadeInLyrics();
                    done(YES);
                }
            } else {
                BOOL artVisible = [q isNowPlayingArtworkFullyVisible];
                CGRect startArtRect = artVisible ? [q visibleNowPlayingArtworkFrameInView:host] : newL.thumb;
                [q setTransitionArtworkHidden:artVisible];
                [q setHeaderOpacity:1.0];
                [q setListOpacity:1.0];
                [q setListSlideOffset:0.0];
                applyThumbHiddenForInline(overlay, newL);
                if (!newL.hasInlineCover) {
                    overlay.thumb.alpha = artVisible ? 1.0 : 0.0;
                    overlay.thumb.transform = artVisible ? thumbTransformToRect(newL.cover, startArtRect) : thumbTransform(newL);
                    overlay.cover.layer.cornerRadius = thumbRadius(newL, YES);
                }
                [UIView performWithoutAnimation:^{
                    if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 0.0;
                    placeTitleRow(newL);
                }];
                void (^springStep)(void) = ^{
                    if (!newL.hasInlineCover) {
                        overlay.thumb.transform = thumbTransform(newL);
                        overlay.cover.layer.cornerRadius = thumbRadius(newL, YES);
                        overlay.thumb.alpha = 1.0;
                    }
                    placeTitleRow(newL);
                };
                void (^fadeOutNonLive)(void) = ^{
                    [q setHeaderOpacity:0.0];
                    [q setListOpacity:0.0];
                    if (!SGRReduceMotion()) [q setListSlideOffset:12.0];
                };
                void (^fadeInNonLive)(void) = ^{
                    overlay.stage.alpha = 1.0;
                    if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
                    setHeaderCenterHiddenForQueue(NO, NO, YES);
                };
                if (animated && !SGRReduceMotion()) {
                    void (^stepDone)(BOOL) = makeStepBarrier(3, done);
                    [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.90 initialSpringVelocity:0.0 options:liveOpts animations:springStep completion:stepDone];
                    [UIView animateWithDuration:kStageSwitchOut delay:0 options:UIViewAnimationOptionCurveEaseIn | liveOpts animations:fadeOutNonLive completion:nil];
                    [UIView animateWithDuration:kStageSwitchInFade delay:kStageSwitchInDelay options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:fadeInNonLive completion:stepDone];
                    [overlay.lyrics animateQueueSwitchEntranceWithDelay:kStageSwitchLinesDelay completion:stepDone];
                } else {
                    springStep();
                    fadeOutNonLive();
                    fadeInNonLive();
                    done(YES);
                }
            }
            restartRest();
        }
        return;
    }

    BOOL open = (targetMode != SGRPlayerInlineModeNone);
    SGRPlayerInlineMode closingMode = sg_inlineMode;
    BOOL isQueueTransition = (targetMode == SGRPlayerInlineModeQueue) || (!open && closingMode == SGRPlayerInlineModeQueue);

    if (!open) setAlone(NO, NO);

    // Capture live-header ownership and scroll offset before changing sg_inlineMode / sg_moving for Queue close.
    SGRQueueView *closingQ = isQueueTransition && !open ? overlay.existingQueue : nil;
    BOOL closingWasLive = (closingQ && !closingQ.landscapeMode && closingQ.usingLivePlayerHeader);
    CGFloat closingScrollY = closingQ ? closingQ.currentScrollOffset : 0.0;

    sg_inlineMode = targetMode;
    syncAwake();
    SGRPlayerLandscapeModeChanged();

    if (isQueueTransition) {
        NSUInteger transitionID = ++sg_transitionID;
        BOOL wasMoving = sg_moving;
        sg_moving = animated;
        SGRPlayerLyricsChanged();
        SGRPlayerQueueChanged();
        styled = styled || SGRPlayerSkinShowing();
        place(overlay, host, l);
        CGAffineTransform away = thumbTransform(l);
        BOOL fades = styled || SGRPlayerMotionShowing();
        SGRQueueView *q = overlay.queue;
        positionQueueStage(q, overlay, host, l);
        if (!wasMoving) q.transform = CGAffineTransformIdentity;

        CGFloat listSlideDist = SGRReduceMotion() ? 0.0 : round(MAX(240.0, CGRectGetMaxY(l.cover) - CGRectGetMaxY(l.thumb)));
        hideLyricsStage(overlay);
        overlay.stage.alpha = 0.0;
        SGRPlayerSetCoverHidden(YES);
        clearTransitionMasks(overlay);

        if (open) {
            [q prepareForOpenTransition];
            q.hidden = NO;
            q.alpha = 1.0;
            [q setTransitionArtworkHidden:NO];
            applyThumbHiddenForInline(overlay, l);
            if (!wasMoving) {
                [q setListSlideOffset:listSlideDist];
                [q setListOpacity:0.0];
                if (!l.hasInlineCover) {
                    overlay.thumb.alpha = fades ? 0.0 : 1.0;
                    overlay.thumb.transform = fades ? away : CGAffineTransformIdentity;
                    overlay.cover.layer.cornerRadius = thumbRadius(l, fades);
                }
            }
        } else {
            applyThumbHiddenForInline(overlay, l);
            if (!wasMoving) {
                if (closingWasLive) {
                    [q setHeaderOpacity:0.0];
                    [q setTransitionArtworkHidden:YES];
                    [q setListSlideOffset:0.0];
                    [q setListOpacity:1.0];
                    if (!l.hasInlineCover) overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
                    BOOL pullDown = (closingScrollY < -0.5);
                    BOOL visibleInStage = pullDown ? (fabs(closingScrollY) < l.stage.size.height - 24.0) : (closingScrollY <= 36.0);
                    CGFloat dy = pullDown ? -closingScrollY : 0.0;
                    if (!l.hasInlineCover) {
                        overlay.thumb.transform = pullDown ? CGAffineTransformConcat(away, CGAffineTransformMakeTranslation(0.0, dy)) : away;
                        overlay.thumb.alpha = visibleInStage ? 1.0 : 0.0;
                    }
                    if (sg_info.viewIfLoaded) {
                        sg_info.viewIfLoaded.transform = CGAffineTransformMakeTranslation(0.0, round(l.lift) + dy);
                        sg_info.viewIfLoaded.alpha = visibleInStage ? 1.0 : 0.0;
                    }
                } else {
                    BOOL closeArtVisible = !l.hasInlineCover && [q isNowPlayingArtworkFullyVisible];
                    CGRect closeArtRect = closeArtVisible ? [q visibleNowPlayingArtworkFrameInView:host] : l.thumb;
                    [q setTransitionArtworkHidden:closeArtVisible];
                    [q setContentSlideOffset:0.0 opacity:1.0];
                    if (!l.hasInlineCover) {
                        overlay.thumb.alpha = closeArtVisible ? 1.0 : 0.0;
                        overlay.thumb.transform = closeArtVisible ? thumbTransformToRect(l.cover, closeArtRect) : away;
                        overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
                    }
                }
            }
        }

        void (^springStep)(void) = ^{
            if (l.hasInlineCover) {
                overlay.thumb.hidden = YES;
                overlay.thumb.alpha = 0.0;
            } else {
                overlay.thumb.transform = (open || fades) ? away : CGAffineTransformIdentity;
                overlay.cover.layer.cornerRadius = thumbRadius(l, open || fades);
                overlay.thumb.alpha = (!open && fades) ? 0.0 : 1.0;
            }
            q.transform = CGAffineTransformIdentity;
            [q setListSlideOffset:(open ? 0.0 : listSlideDist)];
            placeTitleRow(l);
            setHeaderCenterHiddenForQueue(open ? shouldHideHeaderCenterForQueue() : NO, NO, YES);
        };
        void (^queueSettled)(BOOL) = ^(__unused BOOL finished) {
            if (transitionID != sg_transitionID) return;
            sg_moving = NO;
            resetQueueOverlayState(q);
            if (sg_inlineMode == SGRPlayerInlineModeQueue) {
                [q syncLivePlayerHeaderMode];
                SGRPlayerCoverList().alpha = 0.0;
                setHeaderCenterHiddenForQueue(shouldHideHeaderCenterForQueue(), NO, YES);
                return;
            }
            hideQueueView(q);
            clearTransitionMasks(overlay);
            SGRPlayerSetCoverHidden(NO);
            SGRPlayerCoverList().alpha = 1.0;
            if (sg_info.viewIfLoaded) {
                sg_info.viewIfLoaded.alpha = 1.0;
                sg_info.viewIfLoaded.transform = CGAffineTransformIdentity;
            }
            setHeaderCenterHiddenForQueue(NO, NO, YES);
            [overlay removeFromSuperview];
        };

        if (animated && !SGRReduceMotion()) {
            [UIView animateWithDuration:0.40 delay:0.0 usingSpringWithDamping:0.85 initialSpringVelocity:0.0 options:liveOpts animations:springStep completion:queueSettled];
            if (open) {
                [overlay hideCoverList:SGRPlayerCoverList()];
                [UIView animateWithDuration:0.14 delay:0.0 options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:^{
                    SGRPlayerCoverList().alpha = 0.0;
                    sg_floating.viewIfLoaded.alpha = 0.0;
                } completion:nil];
                [UIView animateWithDuration:0.24 delay:0.08 options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:^{
                    [q setListOpacity:1.0];
                } completion:nil];
            } else {
                [UIView animateWithDuration:0.16 delay:0.0 options:UIViewAnimationOptionCurveEaseIn | liveOpts animations:^{
                    [q setHeaderOpacity:0.0];
                    [q setListOpacity:0.0];
                } completion:nil];
                [UIView animateWithDuration:0.18 delay:0.15 options:UIViewAnimationOptionCurveEaseOut | liveOpts animations:^{
                    SGRPlayerCoverList().alpha = 1.0;
                    sg_floating.viewIfLoaded.alpha = 1.0;
                    if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
                } completion:nil];
            }
        } else if (animated) {
            if (open) [overlay hideCoverList:SGRPlayerCoverList()];
            [UIView animateWithDuration:0.25 delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState animations:^{
                springStep();
                [q setListOpacity:(open ? 1.0 : 0.0)];
                if (!open) [q setHeaderOpacity:0.0];
                SGRPlayerCoverList().alpha = open ? 0.0 : 1.0;
                sg_floating.viewIfLoaded.alpha = open ? 0.0 : 1.0;
                if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
            } completion:queueSettled];
        } else {
            if (open) [overlay hideCoverList:SGRPlayerCoverList()];
            springStep();
            [q setListOpacity:(open ? 1.0 : 0.0)];
            if (!open) [q setHeaderOpacity:0.0];
            SGRPlayerCoverList().alpha = open ? 0.0 : 1.0;
            sg_floating.viewIfLoaded.alpha = open ? 0.0 : 1.0;
            if ((open || !closingWasLive) && sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1.0;
            queueSettled(YES);
        }

        [sg_rest invalidate];
        sg_rest = nil;
        SGLog(@"redesign player: queue mode %ld, thumbnail %.0fx%.0f at %.1f,%.1f, stage %.0fx%.0f",
              (long)targetMode, l.thumb.size.width, l.thumb.size.height, l.thumb.origin.x, l.thumb.origin.y,
              l.stage.size.width, l.stage.size.height);
        return;
    }

    SGRPlayerLyricsChanged();
    SGRPlayerQueueChanged();
    styled = styled || SGRPlayerSkinShowing();
    place(overlay, host, l);
    CGAffineTransform away = thumbTransform(l);
    // Over an animated artwork the cover is hidden, so the thumbnail fades where it sits rather than flying
    // to or from an empty slot. Under a style there is no slot at all.
    BOOL fades = styled || SGRPlayerMotionShowing();
    if (l.hasInlineCover) {
        overlay.thumb.hidden = YES;
        overlay.thumb.alpha = 0;
    } else {
        // The state it starts from, so the animation has both ends of every value and nothing jumps into it.
        overlay.thumb.transform = open && !fades ? CGAffineTransformIdentity : away;
        overlay.thumb.alpha = open && fades ? 0 : 1;
        overlay.cover.layer.cornerRadius = thumbRadius(l, fades || !open);
    }
    // Under Reduce Motion, and a style, the lines only fade, without growing.
    CGAffineTransform entering = styled || SGRReduceMotion() ? CGAffineTransformIdentity : CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
    if (open) {
        overlay.cover.image = picture ?: SGRNowPlayingArtwork(NULL, NULL) ?: SGRPlayerCoverPicture();
        overlay.stage.hidden = NO;
        overlay.stage.alpha = 0;
        overlay.stage.transform = entering;
        overlay.lyrics.hidden = NO;
        overlay.lyrics.alpha = 1;
        [overlay.lyrics resetQueueSwitchEntrance];
        hideQueueView(overlay.existingQueue);
        wireLyricsBrowsing(overlay.lyrics);
        [overlay hideCoverList:SGRPlayerCoverList()];
    }

    // The style still covers the title row as the lyrics open, and covers it again before it goes back (settled).
    if (styled && open) [UIView performWithoutAnimation:^{ placeTitleRow(l); }];

    // Moves and fades apart, as in setAlone: Reduce Motion takes the move and keeps the thumbnail's fade over
    // an animated artwork and the chips'.
    void (^move)(void) = ^{
        if (!l.hasInlineCover) {
            overlay.thumb.transform = open || fades ? away : CGAffineTransformIdentity;
            overlay.cover.layer.cornerRadius = thumbRadius(l, open || fades);
        }
        if (!styled) placeTitleRow(l);
    };
    void (^fade)(void) = ^{
        overlay.thumb.alpha = l.hasInlineCover ? 0 : ((!open && fades) || sg_thumbKeptHidden ? 0 : 1);
        sg_floating.viewIfLoaded.alpha = open ? 0 : 1;
        if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1;
        if (!open && overlay.existingQueue && !overlay.existingQueue.hidden) overlay.existingQueue.alpha = 0;
    };
    void (^show)(void) = ^{
        overlay.stage.alpha = open ? 1 : 0;
        overlay.stage.transform = open ? CGAffineTransformIdentity : entering;
        if (!open && overlay.existingLyrics) [overlay.existingLyrics resetQueueSwitchEntrance];
    };
    NSUInteger lyricsTransitionID = ++sg_transitionID;
    void (^settled)(BOOL) = ^(__unused BOOL finished) {
        if (sg_lyricsTransition != transition || lyricsTransitionID != sg_transitionID) return;
        sg_moving = NO;
        if (isStageOpen()) return;
        if (styled) [UIView performWithoutAnimation:^{ placeTitleRow(l); }];
        [overlay.existingLyrics resetQueueSwitchEntrance];
        hideQueueView(overlay.existingQueue);
        [overlay restoreCoverList];
        if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 1;
        [overlay removeFromSuperview];
    };

    if (!animated) {
        move();
        fade();
        show();
        settled(YES);
    } else {
        sg_moving = YES;
        void (^done)(BOOL) = makeStepBarrier(2, settled);
        SGRAnimateLayout(host, move, done);
        SGRAnimate(SGRMotionFade, fade, done);
        [UIView animateWithDuration:open ? kLyricsIn : kLyricsOut delay:open ? kLyricsInDelay : 0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:show completion:nil];
    }

    if (open && targetMode == SGRPlayerInlineModeLyrics) restartRest();
    else {
        [sg_rest invalidate];
        sg_rest = nil;
    }
    SGLog(@"redesign player: inline mode %ld, thumbnail %.0fx%.0f at %.0f,%.0f, title row up %.0f and right %.0f, stage %.0fx%.0f",
          (long)targetMode, l.thumb.size.width, l.thumb.size.height, l.thumb.origin.x, l.thumb.origin.y,
          -l.lift, l.shift, l.stage.size.width, l.stage.size.height);
}

void SGRPlayerToggleLyrics(void) {
    if (sg_inlineMode == SGRPlayerInlineModeLyrics) {
        setMode(SGRPlayerInlineModeNone, YES);
    } else {
        if (!SGRPlayerLyricsAvailable()) return;
        setMode(SGRPlayerInlineModeLyrics, YES);
    }
}

BOOL SGRPlayerQueueOpening(void) {
    if (sg_inlineMode == SGRPlayerInlineModeQueue) return YES;
    return sg_openQueuePendingUntil > 0 && CACurrentMediaTime() <= sg_openQueuePendingUntil;
}

static void consumePendingOpenQueue(void) {
    if (sg_openQueuePendingUntil <= 0) return;
    if (CACurrentMediaTime() > sg_openQueuePendingUntil) {
        sg_openQueuePendingUntil = 0;
        return;
    }
    UIView *host = sg_host;
    if (!host || !host.window || host.bounds.size.height < kLivingHeight || sg_moving) return;
    if (!layoutIn(host, SGRPlayerInlineModeQueue).ok) return;
    sg_openQueuePendingUntil = 0;
    if (sg_inlineMode != SGRPlayerInlineModeQueue) {
        setMode(SGRPlayerInlineModeQueue, NO);
    }
}

void SGRPlayerOpenQueue(void) {
    if (!SGRPlayerQueueInlineEnabled()) {
        SGOpenSpotifyURI([NSURL URLWithString:@"spotify:now-playing:queue"]);
        return;
    }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ SGRPlayerOpenQueue(); });
        return;
    }
    UIView *host = sg_host;
    UIViewController *player = sg_player;
    BOOL playerVisible = (host && host.window != nil && player && !player.isBeingDismissed);
    if (playerVisible) {
        sg_openQueuePendingUntil = 0;
        if (sg_inlineMode == SGRPlayerInlineModeQueue) return;
        if (!sg_moving && layoutIn(host, SGRPlayerInlineModeQueue).ok) {
            setMode(SGRPlayerInlineModeQueue, YES);
        } else {
            sg_openQueuePendingUntil = CACurrentMediaTime() + 2.5;
            [host setNeedsLayout];
        }
        return;
    }
    sg_openQueuePendingUntil = CACurrentMediaTime() + 2.5;
    if (!SGRNowPlayingBarOpenPlayer()) {
        sg_openQueuePendingUntil = 0;
        SGLog(@"redesign player: could not open player for legacy queue redirect");
    }
}

void SGRPlayerToggleQueue(void) {
    if (!SGRPlayerQueueInlineEnabled()) {
        if (sg_inlineMode == SGRPlayerInlineModeQueue) {
            setMode(SGRPlayerInlineModeNone, NO);
        }
        SGOpenSpotifyURI([NSURL URLWithString:@"spotify:now-playing:queue"]);
        return;
    }
    [SGRQueueView startSessionIfNeeded];
    if (sg_inlineMode == SGRPlayerInlineModeQueue) {
        setMode(SGRPlayerInlineModeNone, YES);
    } else {
        setMode(SGRPlayerInlineModeQueue, YES);
    }
}

static void replace(void) {
    UIView *host = sg_host;
    if (!host || sg_moving) return;   // a pass in the middle of the transition would cut it short
    BOOL stageOpen = isStageOpen();
    if (!stageOpen) {
        validCoverFrameIn(host);
        validArtworkAreaIn(host);
    }
    SGRLyricsLayout l = stageOpen ? layoutIn(host, sg_inlineMode) : (SGRLyricsLayout){0};
    if (stageOpen && !l.ok) return;
    if (!(stageOpen && sg_inlineMode == SGRPlayerInlineModeQueue && queueUsesLiveHeader())) {
        placeTitleRow(l);
    }
    setHeaderCenterHiddenForQueue(shouldHideHeaderCenterForQueue(), NO, YES);
    sg_floating.viewIfLoaded.alpha = stageOpen ? 0 : 1;
    if (!stageOpen) {
        SGRPlayerLyricsOverlay *existingOverlay = objc_getAssociatedObject(host, &kOverlayKey);
        if (existingOverlay) {
            clearLayerMask(existingOverlay.thumb);
            if (!existingOverlay.superview) [existingOverlay restoreCoverList];
        }
        return;
    }

    BOOL keepsStage = (sg_inlineMode == SGRPlayerInlineModeQueue) || keepsLyricsOnMinimize();
    SGRPlayerLyricsOverlay *overlay = keepsStage ? overlayIn(host) : objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay.superview) return;
    if (overlay.superview == host && host.subviews.lastObject != overlay) [host bringSubviewToFront:overlay];
    if (sg_alone && sg_inlineMode == SGRPlayerInlineModeLyrics) {
        CGRect stage = l.stage;
        l.stage = aloneStage(host, l);
        overlay.lyrics.seeksBelow = CGRectGetMinY(stage) - CGRectGetMinY(l.stage);
        overlay.lyrics.seeksAbove = CGRectGetMaxY(stage) - CGRectGetMinY(l.stage);
        fadeControls(YES);
    }
    if (sg_queueControlsHidden && sg_inlineMode == SGRPlayerInlineModeQueue) {
        NSArray<UIView *> *targets = captureQueueControlsForHide();
        applyQueueControlsAlpha(YES, targets);
        applyQueueControlsTransform(YES, SGRReduceMotion(), targets);
    }
    void (^syncOverlay)(void) = ^{
        place(overlay, host, l);
        overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
        if (keepsStage) {
            UIImage *picture = SGRNowPlayingArtwork(NULL, NULL) ?: (!overlay.cover.image ? liveCoverImageIn(host) : nil);
            if (picture && overlay.cover.image != picture) overlay.cover.image = picture;
        }
    };
    if (sg_inlineMode == SGRPlayerInlineModeQueue) {
        [UIView performWithoutAnimation:syncOverlay];
    } else {
        syncOverlay();
    }
    if (sg_inlineMode == SGRPlayerInlineModeLyrics) {
        clearLayerMask(overlay.thumb);
        if (!l.hasInlineCover) {
            overlay.thumb.transform = thumbTransform(l);
        }
        if (keepsStage) {
            overlay.stage.hidden = NO;
            overlay.stage.alpha = 1.0;
            overlay.stage.transform = CGAffineTransformIdentity;
            if (l.hasInlineCover) {
                overlay.thumb.hidden = YES;
                overlay.thumb.alpha = 0.0;
            } else {
                overlay.thumb.hidden = NO;
                if (![overlay.thumb.layer animationForKey:@"opacity"]) {
                    overlay.thumb.alpha = (sg_thumbKeptHidden || (sg_alone && !keepsTitle())) ? 0.0 : 1.0;
                }
            }
            overlay.lyrics.hidden = NO;
            overlay.lyrics.alpha = 1.0;
            wireLyricsBrowsing(overlay.lyrics);
        }
        overlay.lyrics.frame = overlay.stage.bounds;
        if (overlay.existingQueue) {
            overlay.existingQueue.hidden = YES;
            overlay.existingQueue.alpha = 0.0;
        }
        clearLayerMask(sg_info.viewIfLoaded);
        if (sg_info.viewIfLoaded && (!sg_alone || keepsTitle())) sg_info.viewIfLoaded.alpha = 1.0;
    } else if (sg_inlineMode == SGRPlayerInlineModeQueue) {
        SGRPlayerSetCoverHidden(YES);
        overlay.stage.hidden = YES;
        overlay.stage.alpha = 0;
        SGRQueueView *q = overlay.queue;
        q.portraitSideMargin = MAX(16.0, round(CGRectGetMinX(l.thumb)));
        q.hidden = NO;
        q.alpha = 1.0;
        [q setTransitionArtworkHidden:NO];
        [q setListSlideOffset:0.0];
        [q setListOpacity:1.0];
        if (CGAffineTransformIsIdentity(q.transform)) {
            CGRect qStage = [overlay convertRect:l.stage fromView:host];
            if (!CGSizeEqualToSize(q.bounds.size, qStage.size) ||
                hypot(q.center.x - CGRectGetMidX(qStage), q.center.y - CGRectGetMidY(qStage)) > 0.5) {
                q.bounds = (CGRect){CGPointZero, qStage.size};
                q.center = CGPointMake(CGRectGetMidX(qStage), CGRectGetMidY(qStage));
            }
        }
        [q setNeedsLayout];
        BOOL live = (!q.landscapeMode && q.usingLivePlayerHeader);
        if (live) {
            [UIView performWithoutAnimation:^{
                applyQueueLiveHeaderScroll(overlay, host, l, q.currentScrollOffset);
            }];
        } else {
            clearLayerMask(overlay.thumb);
            clearLayerMask(sg_info.viewIfLoaded);
            overlay.thumb.transform = thumbTransform(l);
            overlay.thumb.hidden = YES;
            overlay.thumb.alpha = 0.0;
            if (sg_info.viewIfLoaded) sg_info.viewIfLoaded.alpha = 0.0;
        }
        [q setHeaderOpacity:live ? 0.0 : 1.0];
    }
    [overlay hideCoverList:SGRPlayerCoverList()];
}

#pragma mark - the units

%hook _TtC19NowPlaying_ViewImpl24NowPlayingViewController
- (void)viewDidLayoutSubviews {
    %orig;
    UIView *host = ((UIViewController *)self).viewIfLoaded;
    if (!host || host.bounds.size.height < kLivingHeight) return;
    sg_player = (UIViewController *)self;
    if (sg_host != host) {
        sg_host = host;
        if (host.window) sg_playerVisible = YES;
        [host addGestureRecognizer:[SGRPlayerTouchWatcher new]];
        SGRPlayerWake *wake = [SGRPlayerWake new];
        [host addGestureRecognizer:wake];
        sg_wake = wake;
        // Pre-warm SGRQueueView on the next run-loop turn (without adding overlay to host) so the very first tap mounts in 0ms
        __weak UIView *weakHost = host;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *strongHost = weakHost;
            if (!SGRPlayerQueueInlineEnabled() || !strongHost || sg_inlineMode == SGRPlayerInlineModeQueue) return;
            SGRPlayerLyricsOverlay *warm = ensureOverlayObject(strongHost);
            SGRLyricsLayout warmL = layoutIn(strongHost, SGRPlayerInlineModeQueue);
            SGRQueueView *q = warm.queue;
            if (warmL.ok) q.portraitSideMargin = MAX(16.0, round(CGRectGetMinX(warmL.thumb)));
            if (sg_inlineMode != SGRPlayerInlineModeQueue) {
                q.hidden = YES;
                q.alpha = 0.0;
            }
        });
        SGLog(@"redesign player: the lyrics have the player's view %.0fx%.0f", host.bounds.size.width, host.bounds.size.height);
    }
    consumePendingOpenQueue();
    replace();
    if (SGRPlayerQueueOpen()) {
        [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerInfoDidUpdateNotification object:nil];
    }
}

// When Keep lyrics open is on (or Queue is open), preserve the open stage across minimize/reopen;
// otherwise close lyrics before minimize so the bar morphs out of a full-size cover.
- (void)viewWillDisappear:(BOOL)animated {
    if (sg_queueControlsHidden) setQueueControlsHidden(NO, NO);
    if (sg_inlineMode == SGRPlayerInlineModeLyrics && !keepsLyricsOnMinimize()) {
        setMode(SGRPlayerInlineModeNone, NO);
    }
    sg_playerVisible = NO;
    syncAwake();
    [sg_rest invalidate];
    sg_rest = nil;
    // The landscape screen outlives the lines for a track without lyrics, but not the player.
    SGRPlayerShowLandscape(NO);
    if (!((UIViewController *)self).isBeingPresented) sg_openQueuePendingUntil = 0;
    %orig;
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    if (keepsLyricsOnMinimize() && sg_inlineMode == SGRPlayerInlineModeLyrics && sg_alone && !((UIViewController *)self).viewIfLoaded.window) {
        setAlone(NO, NO);
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (sg_inlineMode == SGRPlayerInlineModeLyrics && !keepsLyricsOnMinimize()) {
        setMode(SGRPlayerInlineModeNone, NO);
    }
    // Do NOT set sg_host here: viewDidLayoutSubviews attaches touch watcher and wake tap when sg_host != host.
    consumePendingOpenQueue();
    syncAwake();
    SGRPlayerLyricsChanged();
    SGRPlayerQueueChanged();
    replace();
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    sg_playerVisible = YES;
    consumePendingOpenQueue();
    syncAwake();
    if (sg_inlineMode == SGRPlayerInlineModeLyrics && !sg_rest && !sg_alone) {
        restartRest();
    }
    replace();
}
%end

// The ordinary player's units and the AI DJ's (DJMInformationUnitViewController, DJMDurationElementsUnit, which
// hold the same title row and progress bar) are measured the same way, so the DJ's player has these lyrics too.
static void informationUnitLaidOut(UIViewController *unit) {
    sg_info = unit;
    UIView *host = unit.viewIfLoaded;
    // The title and the artist are two labels of one arranged element view, which is what moves.
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleKey);
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { element = v; break; }
    }
    if (element && sg_titleElement != element) {
        UIView *prevTitle = sg_titleElement;
        if (prevTitle) {
            [UIView performWithoutAnimation:^{
                prevTitle.transform = CGAffineTransformIdentity;
                clearLayerMask(prevTitle);
            }];
        }
        sg_titleElement = element;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"redesign player: the title rides on %@ %@", NSStringFromClass(element.class), NSStringFromCGRect(element.frame)); });
    }
    consumePendingOpenQueue();
    replace();
    [NSNotificationCenter.defaultCenter postNotificationName:SGRPlayerInfoDidUpdateNotification object:nil];
}

static void durationUnitLaidOut(UIViewController *unit) {
    sg_duration = unit;
    consumePendingOpenQueue();
    replace();
}

%hook _TtC20NowPlaying_ModesImpl23InformationElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    informationUnitLaidOut((UIViewController *)self);
}
%end

%hook _TtC20NowPlaying_ModesImpl19DurationElementUnit
- (void)viewDidLayoutSubviews {
    %orig;
    durationUnitLaidOut((UIViewController *)self);
}
%end

// The header row (the down arrow, Playing from, the ⋯; PlayerHeader.x has its tree), which fades with the
// controls while the lines are alone.
%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_header = (UIViewController *)self;
    replace();
    if (sg_inlineMode == SGRPlayerInlineModeQueue && sg_host) {
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
        [overlay.existingQueue updateWithState:SGPlayerState()];
    }
}
%end

%group SGRDJInformationHooks
%hook SGRDJInformationUnit
- (void)viewDidLayoutSubviews {
    %orig;
    informationUnitLaidOut((UIViewController *)self);
}
%end
%end

%group SGRDJHeaderFadeHooks
%hook SGRDJHeaderFadeUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_header = (UIViewController *)self;
    replace();
}
%end
%end

%group SGRDJDurationHooks
%hook SGRDJDurationUnit
- (void)viewDidLayoutSubviews {
    %orig;
    durationUnitLaidOut((UIViewController *)self);
}
%end
%end

// The chips over the title (Switch to video and whatever else a track brings) sit in the middle of the
// room the lines take, so they go while the lines are up. The row keeps its height: the rest of the
// bottom stack stays where it was, which is the whole point of lifting only the title out of it.
%hook _TtC20NowPlaying_ModesImpl20FloatingElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    sg_floating = (UIViewController *)self;
    replace();
}
%end

#pragma mark - the track changing under them

@interface SGRPlayerLyricsWatcher : NSObject <SGPlayerStateObserver>
@end

@implementation SGRPlayerLyricsWatcher {
    NSString *_track;
    BOOL _graceOver;   // the track playing has had its kLyricsGrace
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    // An edit of a local file's names gives it a new lyrics key, and the sources search again under it.
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(editsChanged:) name:SGLocalFileEditsDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(linesKept:) name:SGKaraokeLinesKeptNotification object:nil];
    return self;
}

// A rename is looked up like a new track, so lines that stay up with none for the new names go once the
// look for them ends, as a new track's do after the grace.
- (void)editsChanged:(NSNotification *)note {
    if (![note.object isKindOfClass:NSString.class] || ![note.object isEqualToString:_track]) return;
    SGRPlayerLyricsChanged();
}

// Lines kept for the track playing, or the look for them over with none. The glyph is told only when they
// are here, since SGRPlayerLyricsChanged sets the animated artwork's blur each time.
- (void)linesKept:(NSNotification *)note {
    if (![note.object isEqual:SGKaraokePlayingTrack()]) return;
    if (SGRPlayerLyricsAvailable()) SGRPlayerLyricsChanged();
    else {
        [self closeIfNone];
        SGRPlayerLandscapeLyricsChanged();
    }
}

// The lines go once the grace is over and nothing is looking for the track's own any more.
- (void)closeIfNone {
    if (!_graceOver || sg_inlineMode != SGRPlayerInlineModeLyrics || SGRPlayerLyricsAvailable() || SGKaraokeLooking(SGKaraokePlayingTrack())) return;
    SGLog(@"redesign player: no lyrics for the track that came on, the cover is back");
    setMode(SGRPlayerInlineModeNone, sg_playerVisible && sg_host.window != nil);
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    syncAwake();
    if (sg_inlineMode == SGRPlayerInlineModeQueue) {
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
        [overlay.existingQueue updateWithState:state];
    }
    // A pause brings the controls back and keeps them; playing again starts the clock.
    if (state.isPaused) {
        setAlone(NO, YES);
        [sg_rest invalidate];
        sg_rest = nil;
    } else if (!sg_rest && !sg_alone && sg_inlineMode == SGRPlayerInlineModeLyrics) {
        restartRest();
    }
    NSString *track = SGURIString(state.track.URI);
    if (!track || [track isEqualToString:_track]) return;
    _track = track;
    if ([track hasPrefix:@"spotify:media:"]) {
        // A DJ narration has no lyrics. Its visualization uses the same
        // collection view the lyrics overlay hid for the previous song.
        _graceOver = YES;
        if (sg_inlineMode == SGRPlayerInlineModeLyrics) setMode(SGRPlayerInlineModeNone, NO);
        else SGRPlayerLyricsChanged();
        return;
    }
    _graceOver = NO;
    SGRPlayerLyricsChanged();
    SGRPlayerQueueChanged();
    if (sg_inlineMode == SGRPlayerInlineModeQueue) {
        replace();
    }
    // The lines already up wait out a grace for the new track's before they go, a track after it its own.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLyricsGrace * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (![self->_track isEqualToString:track]) return;
        // Asked for Spotify's own request, the sources are no look of SGKaraokeLooking's.
        NSString *trackID = SGKaraokePlayingTrack();
        if (!SGLyricsFetching(trackID)) {
            [self graceEndedFor:track];
            return;
        }
        SGLyricsFetch(trackID, ^(SGLyricsResult *result) {
            // After the others who waited for the answer, one of whom keeps the lines.
            dispatch_async(dispatch_get_main_queue(), ^{ [self graceEndedFor:track]; });
        });
    });
}

- (void)graceEndedFor:(NSString *)track {
    if (![_track isEqualToString:track]) return;
    _graceOver = YES;
    [self closeIfNone];
    SGRPlayerLandscapeLyricsChanged();
}

@end

static SGRPlayerLyricsWatcher *sg_watcher;

BOOL SGRPlayerLyricsNone(void) {
    return [sg_watcher none];
}

#pragma mark - legacy queue interception

static char kLegacyQueueRedirectKey;

static BOOL isLegacyQueueURI(NSURL *uri) {
    if (!SGRPlayerQueueInlineEnabled()) return NO;
    NSString *raw = uri.absoluteString.lowercaseString;
    if (!raw.length) return NO;
    if ([raw hasPrefix:@"spotify://"]) {
        raw = [@"spotify:" stringByAppendingString:[raw substringFromIndex:@"spotify://".length]];
    }
    for (NSString *prefix in @[@"spotify:now-playing:queue", @"spotify:queue"]) {
        if ([raw isEqualToString:prefix]) return YES;
        if ([raw hasPrefix:prefix] && raw.length > prefix.length) {
            unichar ch = [raw characterAtIndex:prefix.length];
            if (ch == '?' || ch == ':' || ch == '/') return YES;
        }
    }
    return NO;
}

static BOOL isLegacyQueueClass(Class cls) {
    if (!cls) return NO;
    return SGClassIs(cls, @"_TtC14Queue_ViewImpl19QueueViewController")
        || (SGClassNamed(cls, @"Queue_ViewImpl") && SGClassNamed(cls, @"QueueViewController"));
}

static BOOL containsLegacyQueueController(UIViewController *vc, int depth) {
    if (!SGRPlayerQueueInlineEnabled()) return NO;
    if (!vc || depth > 6) return NO;
    if (isLegacyQueueClass(vc.class)) return YES;
    if ([vc isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in ((UINavigationController *)vc).viewControllers) {
            if (containsLegacyQueueController(child, depth + 1)) return YES;
        }
    }
    for (UIViewController *child in vc.childViewControllers) {
        if (containsLegacyQueueController(child, depth + 1)) return YES;
    }
    if (vc.presentedViewController && containsLegacyQueueController(vc.presentedViewController, depth + 1)) return YES;
    return NO;
}

static UIViewController *legacyQueueModalRoot(UIViewController *vc) {
    UIViewController *root = vc;
    while (root.parentViewController) root = root.parentViewController;
    return root;
}

static void redirectPresentedLegacyQueueVC(UIViewController *vc) {
    if (!vc || objc_getAssociatedObject(vc, &kLegacyQueueRedirectKey)) return;
    objc_setAssociatedObject(vc, &kLegacyQueueRedirectKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIViewController *root = legacyQueueModalRoot(vc);
    if (root.presentingViewController) {
        root.viewIfLoaded.alpha = 0.0;
        root.viewIfLoaded.userInteractionEnabled = NO;
        [root dismissViewControllerAnimated:NO completion:^{ SGRPlayerOpenQueue(); }];
        return;
    }
    if (vc.navigationController && vc.navigationController.viewControllers.count > 1) {
        [vc.navigationController popViewControllerAnimated:NO];
    }
    SGRPlayerOpenQueue();
}

%hook SPTLinkDispatcherImplementation
- (void)navigateToURI:(NSURL *)uri options:(long long)options reason:(id)reason completionHandler:(id)completionHandler resultHandler:(id)resultHandler {
    if (isLegacyQueueURI(uri)) {
        SGRPlayerOpenQueue();
        return;
    }
    %orig;
}
- (BOOL)navigateToInternalURI:(NSURL *)uri options:(long long)options reason:(id)reason resultHandler:(id)resultHandler {
    if (isLegacyQueueURI(uri)) {
        SGRPlayerOpenQueue();
        return YES;
    }
    return %orig;
}
%end

%hook SPTURISchemeDispatcher
- (BOOL)handleURI:(NSURL *)uri context:(id)context {
    if (isLegacyQueueURI(uri)) {
        SGRPlayerOpenQueue();
        return YES;
    }
    return %orig;
}
%end

%hook SPTSpotifyLinkHandler
- (long long)handleSpotifyURL:(NSURL *)url context:(id)context {
    if (isLegacyQueueURI(url)) {
        SGRPlayerOpenQueue();
        return 3;
    }
    return %orig;
}
%end

%hook UIViewController
- (void)presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)animated completion:(void (^)(void))completion {
    if (containsLegacyQueueController(viewControllerToPresent, 0)) {
        if (completion) completion();
        SGRPlayerOpenQueue();
        return;
    }
    %orig;
}
%end

%group SGRLegacyQueueVCHooks
%hook _TtC14Queue_ViewImpl19QueueViewController
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (!SGRPlayerQueueInlineEnabled()) return;
    UIViewController *vc = (UIViewController *)self;
    UIViewController *root = legacyQueueModalRoot(vc);
    if (root.presentingViewController) {
        root.viewIfLoaded.alpha = 0.0;
        root.viewIfLoaded.userInteractionEnabled = NO;
    }
    __weak UIViewController *weakVC = vc;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *strongVC = weakVC;
        if (strongVC && (strongVC.viewIfLoaded.window || legacyQueueModalRoot(strongVC).presentingViewController)) {
            redirectPresentedLegacyQueueVC(strongVC);
        }
    });
}
- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (!SGRPlayerQueueInlineEnabled()) return;
    redirectPresentedLegacyQueueVC((UIViewController *)self);
}
%end
%end

static id SGRResolvedAutoplaySkipTask(void) {
    Class tcsCls = objc_getClass("SPTaskCompletionSource");
    if (tcsCls) {
        id tcs = [[tcsCls alloc] init];
        SEL completeSel = NSSelectorFromString(@"completeWithValue:");
        SEL taskSel = NSSelectorFromString(@"task");
        if (tcs && [tcs respondsToSelector:completeSel] && [tcs respondsToSelector:taskSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(tcs, completeSel, NSNull.null);
            id task = ((id (*)(id, SEL))objc_msgSend)(tcs, taskSel);
            if (task) return task;
        }
    }
    return @YES;
}

%hook SPTEsperantoPlayer
- (id)skipToNextTrackWithOptions:(id)options track:(SPTPlayerTrack *)track loggingParams:(id)params {
    if (!track && SGRQueueInterceptSkipToNextForAutoplay((id<SPTPlayer>)self)) {
        return SGRResolvedAutoplaySkipTask();
    }
    return %orig;
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    if (SGRPlayerQueueInlineEnabled()) [SGRQueueView startSessionIfNeeded];
    %init;
    if (objc_getClass("_TtC14Queue_ViewImpl19QueueViewController")) { %init(SGRLegacyQueueVCHooks); }
    Class djInformation = SGRDJClass(@"DJMInformationUnitViewController");
    if (djInformation) { %init(SGRDJInformationHooks, SGRDJInformationUnit = djInformation); }
    Class djDuration = SGRDJClass(@"DJMDurationElementsUnit");
    if (djDuration) { %init(SGRDJDurationHooks, SGRDJDurationUnit = djDuration); }
    Class djHeader = SGRDJClass(@"DJMHeaderElementsUnitViewController");
    if (djHeader) { %init(SGRDJHeaderFadeHooks, SGRDJHeaderFadeUnit = djHeader); }
    sg_watcher = [SGRPlayerLyricsWatcher new];
    SGAddPlayerStateObserver(sg_watcher);
    void (^onMain)(dispatch_block_t) = ^(dispatch_block_t work) {
        if (NSThread.isMainThread) work();
        else dispatch_async(dispatch_get_main_queue(), work);
    };
    // In the background the controls stay up; back in front the clock starts again.
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        onMain(^{
            setAlone(NO, NO);
            [sg_rest invalidate];
            sg_rest = nil;
            setAwake(NO, @"app resigned active");
        });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        onMain(^{
            if (sg_playerVisible) restartRest();
            syncAwake();
            // The lyrics button asked again on the way back and twice after, as the lines can land in the meantime;
            // it stayed dimmed after an instrumental heard in the background.
            SGRPlayerLyricsChanged();
            for (NSNumber *wait in @[@1, @3]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ SGRPlayerLyricsChanged(); });
            }
        });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGRCoveringWindowDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        restartRest();
    }];
    // VoiceOver keeps the controls up: turned on, it brings them back.
    [NSNotificationCenter.defaultCenter addObserverForName:UIAccessibilityVoiceOverStatusDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        onMain(^{
            setAlone(NO, YES);
            restartRest();
        });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        onMain(^{
            if (!isStageOpen()) return;
            UIImage *art = SGRNowPlayingArtwork(NULL, NULL);
            if (!art) return;
            SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
            overlay.cover.image = art;
        });
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:SGRPlayerQueuePillsVisibilityDidChangeNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
        onMain(^{
            if (SGRPlayerQueueInlineEnabled()) {
                [SGRQueueView startSessionIfNeeded];
            } else if (sg_inlineMode == SGRPlayerInlineModeQueue) {
                setMode(SGRPlayerInlineModeNone, NO);
            }
            SGRPlayerLandscapeModeChanged();
        });
    }];
    SGRequireClasses(@[
        @"_TtC19NowPlaying_ViewImpl24NowPlayingViewController",
        @"_TtC20NowPlaying_ModesImpl23InformationElementsUnit",
        @"_TtC20NowPlaying_ModesImpl19DurationElementUnit",
        @"_TtC20NowPlaying_ModesImpl20FloatingElementsUnit",
        @"_TtC20NowPlaying_ModesImpl18HeaderElementsUnit",
    ]);
}
