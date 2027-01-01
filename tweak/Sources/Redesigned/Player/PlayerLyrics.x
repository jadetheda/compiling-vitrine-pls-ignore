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
// is Spotify's own unit translated, its two lines smaller (PlayerTitle.x), the way PlayerFooter.x moves the footer's controls -- a transform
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
// A music video has the cover's band to itself, and the cover stands small before the title. The lyrics are the same
// screen there: that cover grows into the thumbnail and the video fades out where it is. It plays on unseen, since the
// sound is its own, and is back as they close.
//
// Under a player style (Theme/PlayerSkin.h) none of it flies: the style has a cover and a title of its own, elsewhere,
// so the thumbnail, the title and the lines are where they belong from the start and fade as the style does.
#import <UIKit/UIGestureRecognizerSubclass.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Redesigned/Lyrics/SGRKaraokeView.h"
#import "Redesigned/Lyrics/SGRSingButton.h"
#import "Settings/SGPageStyle.h"
#import "Redesigned/ContextMenu/ContextMenu.h"
#import "Shared/Navigation/Links.h"
#import "Shared/Sing/Sing.h"
#import "Shared/Lyrics/KaraokeLines.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsSources/LyricsSources.h"
#import "Shared/LocalFiles/LocalFiles.h"
#import "Shared/Player/PlayerVoice.h"
#import "Redesigned/Theme/PlayerSkin.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Player.h"
#import "PlayerQueue.h"

static const CGFloat kThumbSide = 72;          // the cover once the lyrics are up
static const CGFloat kThumbGap = 11;           // between the thumbnail and the title beside it
static const CGFloat kTitleGap = 12;           // between the title and the controls at the trailing edge
static const CGFloat kThumbTop = 8;            // below the top of the artwork band
static const CGFloat kSmallRadius = 4;         // Spotify's corners on a music video's small cover
static const CGFloat kLyricsTop = 20;          // between the title row and the first line
static const CGFloat kLyricsBottom = 8;        // above the progress bar
// The lines are a surface arriving, not something moving: they come up from just under full size as the
// room for them opens, and go at once when it closes. An exit the eye waits through reads as a stall.
static const CGFloat kLyricsEnterScale = 0.96;
static const NSTimeInterval kLyricsIn = 0.3, kLyricsInDelay = 0.12, kLyricsOut = 0.16;
// A video is gone before the title arrives over it, and comes back once the lines have left.
static const NSTimeInterval kVideoOut = 0.2, kVideoIn = 0.35, kVideoInDelay = 0.1;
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
// The page opened before there are lines says so after this long.
static const NSTimeInterval kWaitDelay = 0.4, kWaitFade = 0.25;
// The lines on their own: the controls under them fade after this long without a touch.
static const NSTimeInterval kRest = 4;

static char kOverlayKey, kPlateKey, kTitleKey, kStackKey, kVideoKey;
static BOOL sg_open;
static BOOL sg_queue;                       // with the queue (PlayerQueue.m) in the lines' place, now or the last time
static NSUInteger sg_lyricsTransition;
static BOOL sg_moving;                      // the transition is in flight, so no layout pass may re-place it
static __weak UIView *sg_host;              // SPTNowPlayingView
static __weak UIViewController *sg_info;
static __weak UIViewController *sg_duration;
static __weak UIViewController *sg_floating;
static __weak UIViewController *sg_header;
static __weak UIView *sg_titleElement;      // the arranged element view holding the title and the artist
static __weak UIViewController *sg_player;  // NowPlayingViewController, whose units the controls are
static BOOL sg_alone;                       // the lines have the player to themselves
static BOOL sg_queueControlsHidden;         // bottom playback controls tucked away while dragging a queue row
static UIViewPropertyAnimator *sg_queueControlsAnim;
static BOOL sg_touching;                    // a finger is on the player, which holds the clock (SGRPlayerTouchWatcher)
static NSTimer *sg_rest;
static __weak UIGestureRecognizer *sg_wake; // on the player, on while alone: the tap that brings the controls back
static BOOL sg_thumbKeptHidden;             // hidden by PlayerMorph while a stand-in cover flies to/from it
static BOOL sg_playerVisible;               // YES while the player view controller is presented on screen
static BOOL sg_closedLeaving;               // the lines were put away as the player began to leave
static BOOL sg_returns;                     // the DJ's words put the lines away: they come back with the song (bringBack)
static CFTimeInterval sg_openQueuePendingUntil;
static CFTimeInterval sg_openQueueRetryAfter;
static BOOL sg_reopenQueueAfterDismiss;

SGRLyricsHide SGRLyricsHideMode(void) {
    NSInteger stored = SGInt(SGRKeyLyricsAutoHide, -1);
    return stored >= 0 ? stored : SGEnabled(SGRKeyLyricsAutoHide) ? SGRLyricsHideAll : SGRLyricsHideOff;
}

// Alone, the lines leave the header row, the thumbnail and the title row where they are, the way the Music
// app keeps its title over the lyrics.
static BOOL keepsTitle(void) {
    return SGRLyricsHideMode() == SGRLyricsHideControls;
}

static BOOL keepsLyricsOnMinimize(void) {
    return SGHidden(SGRKeyLyricsKeepOnMinimize);
}

static BOOL keepsQueueOnMinimize(void) {
    return SGHidden(SGRKeyQueueKeepOnMinimize);
}

static BOOL keepsStageOnMinimize(void) {
    return sg_queue ? keepsQueueOnMinimize() : keepsLyricsOnMinimize();
}

#pragma mark - the overlay

// The thumbnail and the lines, side by side under one view so the lines' own view has no sibling of
// ours to hide: SGRKaraokeView takes the whole of whatever it is put in and dims what is next to it.
static void setOpen(BOOL open, BOOL animated);
static void consumePendingOpenQueue(void);

@interface SGRPlayerLyricsOverlay : UIView
@property (nonatomic, readonly) UIView *thumb;       // the cover, at full size, moved by its transform
@property (nonatomic, readonly) UIImageView *cover;
@property (nonatomic, readonly) UIView *stage;       // holds the lines' view or the queue's
@property (nonatomic, readonly) SGRKaraokeView *lyrics;
@property (nonatomic, readonly) SGRQueueView *queue;
@property (nonatomic, readonly) SGRKaraokeView *existingLyrics;
@property (nonatomic, readonly) SGRQueueView *existingQueue;
- (void)dropQueue;
@property (nonatomic) BOOL looking;                  // says that the lines are being looked for, where they will be
- (void)hideCoverList:(UIView *)list;
- (void)hideSmallCover:(UIView *)cover;
- (void)restoreCovers;
@end

@implementation SGRPlayerLyricsOverlay {
    UIView *_thumb, *_stage;
    UIImageView *_cover;
    SGRKaraokeView *_lyrics;
    SGRQueueView *_queue;
    UILabel *_wait;
    __weak UIView *_hiddenCoverList;
    __weak UIView *_hiddenSmallCover;
    CGFloat _coverListAlpha;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _thumb = [[UIView alloc] initWithFrame:CGRectZero];
    // A tap on the cover beside the lines brings the full player back.
    [_thumb addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(sgr_thumbTapped)]];
    _thumb.isAccessibilityElement = YES;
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
        [self restoreList];
        _hiddenCoverList = list;
        _coverListAlpha = list.alpha;
    }
    list.alpha = 0;
}

- (void)restoreList {
    if (_hiddenCoverList && _hiddenCoverList.alpha == 0) _hiddenCoverList.alpha = _coverListAlpha;
    _hiddenCoverList = nil;
}

// None, with a song that has no video: the one hidden before comes back.
- (void)hideSmallCover:(UIView *)cover {
    if (_hiddenSmallCover != cover) _hiddenSmallCover.alpha = 1;
    _hiddenSmallCover = cover;
    cover.alpha = 0;
}

- (void)restoreCovers {
    [self restoreList];
    [self hideSmallCover:nil];
}

- (void)sgr_thumbTapped {
    // Left on screen while the lines are alone (keepsTitle), a tap on it only wakes the controls (SGRPlayerWake).
    if (!sg_open || sg_moving || sg_alone) return;
    setOpen(NO, YES);
    // VoiceOver was on the thumbnail, which goes.
    UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, SGRPlayerLyricsGlyph());
}

// Still, and only after a moment: most songs have lines before it would be read.
- (void)setLooking:(BOOL)looking {
    if (looking == _looking) return;
    _looking = looking;
    if (looking && !_wait) {
        // In a view of its own, whose alpha is the lines' view's to set (SGRKaraokeView's setShowing).
        UIView *box = [[UIView alloc] initWithFrame:_stage.bounds];
        box.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        box.userInteractionEnabled = NO;
        _wait = [[UILabel alloc] initWithFrame:box.bounds];
        _wait.autoresizingMask = box.autoresizingMask;
        _wait.text = SGL(@"Looking for lyrics");
        _wait.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
        _wait.adjustsFontForContentSizeCategory = YES;
        _wait.textColor = SGRSecondary();
        _wait.textAlignment = NSTextAlignmentCenter;
        _wait.numberOfLines = 0;
        _wait.alpha = 0;
        [box addSubview:_wait];
        [_stage insertSubview:box atIndex:0];
    }
    [UIView animateWithDuration:kWaitFade delay:looking ? kWaitDelay : 0 options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self->_wait.alpha = looking ? 1 : 0; } completion:nil];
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
    if (hit != self) return hit;
    UIView *row = sg_open && (!sg_alone || keepsTitle()) ? sg_info.viewIfLoaded : nil;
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
        _queue.layer.anchorPoint = CGPointMake(0.5, 0.0);
        _queue.frame = self.bounds;
    }
    if (_queue.superview != self) [self insertSubview:_queue belowSubview:_thumb];
    return _queue;
}


- (void)dropQueue {
    [_queue.layer removeAllAnimations];
    [_queue removeFromSuperview];
    _queue = nil;
}

@end

static SGRPlayerLyricsOverlay *overlayIn(UIView *host) {
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay) {
        overlay = [[SGRPlayerLyricsOverlay alloc] initWithFrame:host.bounds];
        objc_setAssociatedObject(host, &kOverlayKey, overlay, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // On top of the player: it reaches from under the header row down to the progress bar, so it is over
    // the covers and the gradients and clear of every control. Under them instead, the mixing background
    // Spotify keeps between the two (01.txt:72) would be free to draw over the lines.
    // Kept on top here and in replace(): Spotify adds Mix's transition cards later, over the lines.
    if (overlay.superview != host) [host addSubview:overlay];
    else if (host.subviews.lastObject != overlay) [host bringSubviewToFront:overlay];
    return overlay;
}

#pragma mark - the measurements

typedef struct {
    BOOL ok;
    CGRect cover;     // where Spotify draws the cover now, in the player; over a transcript, where it would
    CGRect thumb;     // where it goes
    CGRect stage;     // where the lines go
    CGFloat anchor;   // where the sung line rests, in the player: the same with the lines alone and not
    CGFloat lift;     // how far the title row rises
    CGFloat shift;    // how far the title slides right to clear the thumbnail (left, right to left), 0 when it sits under it
    __unsafe_unretained UIView *small;   // a music video's cover, before the title; none with a song's
    __unsafe_unretained UIView *words;   // the list of covers while it shows an episode's transcript, with no cover anywhere
} SGRLyricsLayout;

// What a view's frame would be with the translation this file put on it left out.
static CGRect untransformed(UIView *view, UIView *host) {
    CGRect frame = SGFrameIn(view, host);
    CGAffineTransform t = view.transform;
    return CGRectOffset(frame, -t.tx, -t.ty);
}

static BOOL mirrored(UIView *title) {
    return title.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
}

// The cover before the title. A song's row has it too, with no size.
static UIView *smallCover(void) {
    static Class tilt;
    if (!tilt) tilt = NSClassFromString(@"_TtC35CreativeWorkCommons_CoverArtTiltKit16CoverArtTiltView");
    for (UIView *view in sg_titleElement.superview.subviews) {
        UIView *cover = view.subviews.firstObject;
        if ([cover isKindOfClass:tilt] && !view.hidden && cover.bounds.size.width >= 1) return view;
    }
    return nil;
}

// A video's own artwork is a still of it, so the small cover, which shows the song's, gives its picture.
static UIImage *thumbPicture(UIView *small) {
    if (!small) return SGRNowPlayingArtwork(NULL, NULL);
    return ((UIImageView *)SGFirstView(small, ^BOOL(UIView *view) {
        return [view isKindOfClass:UIImageView.class] && ((UIImageView *)view).image;
    })).image;
}

// The list of covers, which draws the video or the transcript in their place.
static UIView *listIn(UIView *host) {
    return SGRFindByIdentifier(host, @"nowplaying-contentlayer-collectionview", &kVideoKey);
}

// Where an episode's transcript is on screen.
static UIView *transcriptIn(UIView *host) {
    static Class cell;
    if (!cell) cell = NSClassFromString(@"_TtC24Transcript_ReadAlongImpl25ReadAlongContentLayerCell");
    UIView *list = listIn(host);
    for (UIView *view in list.subviews)
        if ([view isKindOfClass:cell] && !view.hidden && CGRectIntersectsRect(view.frame, list.bounds)) return list;
    return nil;
}

static UIView *coverList(UIView *host, SGRLyricsLayout l) {
    return l.words ?: l.small ? listIn(host) : SGRPlayerCoverList();
}

static SGRLyricsLayout layoutForMode(UIView *host, BOOL queue) {
    SGRLyricsLayout l = {0};
    UIView *info = sg_info.viewIfLoaded, *duration = sg_duration.viewIfLoaded, *title = sg_titleElement;
    if (!host || host.bounds.size.height < kLivingHeight || !info || !duration) return l;
    l.small = smallCover();
    if (!l.small) l.words = transcriptIn(host);
    UIView *video = l.small ? coverList(host, l) : nil, *list = l.words ?: video;
    CGRect area = list ? SGFrameIn(list, host) : SGRPlayerArtworkAreaIn(host);
    // Without the lift of the title row it is in.
    CGRect cover = video ? CGRectOffset(SGFrameIn(l.small, host), -info.transform.tx, -info.transform.ty) : l.words ? CGRectZero : SGRPlayerCoverFrameIn(host);
    if (CGRectIsNull(area) || area.size.width < 100.0 || CGRectIsNull(cover)) return l;
    CGRect row = untransformed(info, host), bar = untransformed(duration, host);
    // The thumbnail takes the title's own leading edge, so the two line up down the page.
    CGFloat leading = title ? CGRectGetMinX(untransformed(title, host)) : CGRectGetMinX(area) + SGRSideMargin;
    if (mirrored(title)) leading = CGRectGetMaxX(untransformed(title, host)) - kThumbSide;
    // The small cover has that edge already.
    if (video) leading = mirrored(title) ? CGRectGetMaxX(cover) - kThumbSide : CGRectGetMinX(cover);
    // Never over the header row: in an iPad's player column the nearest view as wide as the player is the whole
    // column, so the band began at its top and the thumbnail and title covered the header's buttons.
    UIView *header = sg_header.viewIfLoaded;
    CGFloat bandTop = CGRectGetMinY(area);
    if (header.window == host.window) bandTop = MAX(bandTop, CGRectGetMaxY(untransformed(header, host)));
    l.thumb = CGRectMake(leading, bandTop + kThumbTop, kThumbSide, kThumbSide);
    if (l.words) {
        // As large as a song's, so that shrinking it leaves the thumbnail the same shadow and corners.
        CGFloat side = MIN(area.size.width - 2 * SGRSideMargin, CGRectGetMinY(row) - bandTop);
        cover = CGRectMake(CGRectGetMidX(area) - side / 2, bandTop, side, side);
    }
    l.cover = cover;
    // Beside the thumbnail when the title can be moved clear of it, under it when it cannot be found.
    CGFloat top = title ? CGRectGetMidY(l.thumb) - row.size.height / 2 : CGRectGetMaxY(l.thumb) + SGRGrid;
    l.lift = top - CGRectGetMinY(row);
    if (title) l.shift = mirrored(title) ? CGRectGetMinX(l.thumb) - kThumbGap - CGRectGetMaxX(untransformed(title, host))
                                         : CGRectGetMaxX(l.thumb) + kThumbGap - CGRectGetMinX(untransformed(title, host));
    CGFloat lines = MAX(CGRectGetMaxY(l.thumb), top + row.size.height) + kLyricsTop;
    // The queue's heading comes with room of its own, and the row is taller than what is in it.
    if (queue && title) lines = MAX(CGRectGetMaxY(l.thumb), CGRectGetMidY(l.thumb) + title.bounds.size.height / 2) + SGRGrid;
    // The title row's width: all of a phone's, and the column in the middle of an iPad's full screen player.
    CGFloat stageBottom = (queue && sg_queueControlsHidden) ? host.bounds.size.height : (CGRectGetMinY(bar) - kLyricsBottom);
    l.stage = CGRectMake(CGRectGetMinX(row), lines, row.size.width, MAX(0.0, stageBottom - lines));
    l.anchor = lines + SGKaraokeAnchorIn(l.stage.size.height);
    l.ok = l.stage.size.height > kLivingHeight / 2 && l.lift < 0;
    return l;
}

static SGRLyricsLayout layoutIn(UIView *host) {
    return layoutForMode(host, sg_queue);
}

static CGAffineTransform queueStageScaleTransform(SGRLyricsLayout queueL, SGRLyricsLayout lyricsL) {
    if (!queueL.ok || !lyricsL.ok) {
        return CGAffineTransformMakeScale(kStageSwitchScale, kStageSwitchScale);
    }
    CGFloat centerOffsetY = CGRectGetMidY(lyricsL.stage) - CGRectGetMidY(queueL.stage);
    CGFloat ty = centerOffsetY * (1.0 - kStageSwitchScale);
    return CGAffineTransformMake(kStageSwitchScale, 0.0, 0.0, kStageSwitchScale, 0.0, ty);
}

static void applyQueueStage(SGRQueueView *q, SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l) {
    CGRect qStage = [overlay convertRect:l.stage fromView:host];
    // q.layer.anchorPoint is (0.5, 0.0) so center is the fixed top-center edge while height grows/shrinks downward.
    CGPoint qTopMid = CGPointMake(CGRectGetMidX(qStage), CGRectGetMinY(qStage));
    if (!CGSizeEqualToSize(q.bounds.size, qStage.size)) {
        q.bounds = (CGRect){CGPointZero, qStage.size};
    }
    if (hypot(q.center.x - qTopMid.x, q.center.y - qTopMid.y) > 0.25) {
        q.center = qTopMid;
    }
}

#pragma mark - the title row

// How wide the title may be, slid by `shift`: up to the row's trailing controls, the nearest arranged view on the
// trailing side of the title that is still there to be seen.
static CGFloat roomIn(UIView *info, CGFloat shift) {
    UIView *title = sg_titleElement, *row = title.superview;
    if (!title || !row) return CGFLOAT_MAX;
    BOOL left = mirrored(title);
    CGRect at = untransformed(title, info), all = SGFrameIn(row, info);
    CGFloat start = left ? CGRectGetMaxX(at) : CGRectGetMinX(at), limit = left ? CGRectGetMinX(all) : CGRectGetMaxX(all);
    // The ⋯ is there (PlayerHeader.x).
    if (((UIStackView *)row).layoutMarginsRelativeArrangement) limit += left ? row.layoutMargins.left : -row.layoutMargins.right;
    for (UIView *view in row.subviews) {
        if (view == title || view.hidden || view.alpha < 0.01 || view.bounds.size.width < 1) continue;
        CGRect frame = SGFrameIn(view, info);
        CGFloat x = left ? CGRectGetMaxX(frame) : CGRectGetMinX(frame);
        if (left ? x < start && x > limit : x > start && x < limit) limit = x;
    }
    // The DJ's X is in a spacing after the title (PlayerHeader.x).
    CGFloat own = [(UIStackView *)row customSpacingAfterView:title];
    if (own != UIStackViewSpacingUseDefault) limit += left ? own : -own;
    return (left ? start + shift - limit : limit - start - shift) - kTitleGap;
}

// The unit's row lays its arranged views out after the unit's own pass, so the transforms go on after it.
static void placeTitleRow(SGRLyricsLayout l) {
    UIView *info = sg_info.viewIfLoaded;
    if (!info) return;
    [SGRowIn(info) layoutIfNeeded];
    CGFloat lift = sg_open ? l.lift : 0, shift = sg_open ? l.shift : 0;
    CGAffineTransform rise = CGAffineTransformMakeTranslation(0, round(lift));
    if (!CGAffineTransformEqualToTransform(info.transform, rise)) info.transform = rise;
    UIView *title = sg_titleElement;
    if (!title) return;
    UIView *name = SGRFindByIdentifier(info, @"now-playing-title-label", &kTitleKey);
    SGRPlayerPlaceTitle(name, sg_open);
    CGAffineTransform slide = CGAffineTransformMakeTranslation(round(shift), 0);
    if (!CGAffineTransformEqualToTransform(title.transform, slide)) title.transform = slide;
    // Closed it reaches as far as Spotify meant it to; moved, only as far as the controls it moved toward, which Spotify's
    // constraints would not keep it to.
    SGRPlayerTitleRoom(name, sg_open ? roomIn(info, shift) : CGFLOAT_MAX);
}

#pragma mark - opening and closing

BOOL SGRPlayerLyricsAvailable(void) {
    // The song just reported: the player itself still names the one before as a song begins.
    SPTPlayerState *state = SGPlayerState();
    if ([SGURIString(state.track.URI) hasPrefix:@"spotify:media:"]) return NO;
    NSString *track = SGKaraokeTrackIn(state);
    return track != nil && SGKaraokeLinesForTrack(track) != nil;
}

// Asked for by the karaoke view's source, or for Spotify's own request, whose walk is none of SGKaraokeLooking's.
static BOOL lookedFor(NSString *track) {
    return SGKaraokeLooking(track) || SGLyricsFetching(track);
}

BOOL SGRPlayerLyricsComing(void) {
    SPTPlayerState *state = SGPlayerState();
    if (SGPlayerVoice() || [SGURIString(state.track.URI) hasPrefix:@"spotify:media:"]) return NO;
    NSString *track = SGKaraokeTrackIn(state);
    return track != nil && !SGKaraokeLinesForTrack(track) && lookedFor(track);
}

BOOL SGRPlayerLyricsOpen(void) {
    return sg_open && !sg_queue;
}

BOOL SGRPlayerQueueOpen(void) {
    return sg_open && sg_queue;
}

BOOL SGRPlayerStageOpen(void) {
    return sg_open;
}

UIView *SGRPlayerSpotifyView(void) {
    return sg_host;
}

CGRect SGRPlayerLyricsThumbFrameIn(UIView *host) {
    if (!sg_open || !host) return CGRectNull;
    UIView *playerHost = sg_host;
    if (!playerHost) return CGRectNull;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(playerHost, &kOverlayKey);
    if (overlay.superview == playerHost && overlay.thumb.bounds.size.width > 0) {
        return [host convertRect:overlay.thumb.bounds fromView:overlay.thumb];
    }
    SGRLyricsLayout l = layoutIn(playerHost);
    if (!l.ok || CGRectIsNull(l.thumb)) return CGRectNull;
    return [host convertRect:l.thumb fromView:playerHost];
}

BOOL SGRPlayerLyricsThumbShown(void) {
    return sg_open && (!sg_alone || keepsTitle());
}

void SGRPlayerSetLyricsThumbHidden(BOOL hidden) {
    sg_thumbKeptHidden = hidden;
    UIView *host = sg_host;
    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    if (!overlay) return;
    overlay.thumb.alpha = (hidden || (sg_alone && !keepsTitle())) ? 0.0 : 1.0;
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
    if (!sg_open && !sg_awake) return;
    SPTPlayerState *state = SGPlayerState();
    NSString *why = !SGRPlayerLyricsOpen() ? @"lyrics closed"
                  : !sg_playerVisible ? @"player minimized"
                  : !SGEnabled(SGRKeyLyricsKeepAwake) ? @"switch off"
                  : !(state.isPlaying && !state.isPaused) ? @"paused"
                  : UIApplication.sharedApplication.applicationState != UIApplicationStateActive ? @"app not active" : nil;
    setAwake(why == nil, why);
}

static void setAlone(BOOL alone, BOOL animated);

// The lines or the queue in the stage, one of them at a time.
static void fillStage(SGRPlayerLyricsOverlay *overlay, SGRLyricsLayout l) {
    if (sg_queue) {
        overlay.queue.margin = round(MIN(CGRectGetMinX(l.thumb) - CGRectGetMinX(l.stage), CGRectGetMaxX(l.stage) - CGRectGetMaxX(l.thumb)));
        return;
    }
    overlay.lyrics.anchor = l.anchor - CGRectGetMinY(l.stage);
    // Once a drag, as it starts: the lines resize then and not again under the finger. Scrolling on hides,
    // not under VoiceOver or Switch Control, which keep the controls up, nor under a sheet; scrolling back brings them back.
    if (overlay.lyrics.browsingBegan) return;
    overlay.lyrics.browsingBegan = ^(BOOL onward) {
        if (!onward) setAlone(NO, YES);
        else if (!SGKeepsControlsUp() && !SGRPlayerCoveredBySheet()) setAlone(YES, YES);
    };
}

// Puts the overlay's own views where the measurements say, without animating. The thumbnail is laid out
// at the size and place Spotify draws its cover at and moved by its transform alone, so a pass that
// runs while it is up leaves it exactly where the eye has it: the two are worked out from one
// measurement. Bounds and a center, not a frame, since both views can be under a transform.
static void place(SGRPlayerLyricsOverlay *overlay, UIView *host, SGRLyricsLayout l) {
    SGRLyricsLayout lyricsL = layoutForMode(host, NO);
    SGRLyricsLayout queueL = layoutForMode(host, YES);
    CGRect unionStage = (lyricsL.ok && queueL.ok) ? CGRectUnion(lyricsL.stage, queueL.stage) : l.stage;
    overlay.frame = CGRectUnion(l.cover, CGRectUnion(l.thumb, unionStage));
    CGRect cover = [overlay convertRect:l.cover fromView:host], stage = [overlay convertRect:lyricsL.ok ? lyricsL.stage : l.stage fromView:host];
    overlay.thumb.bounds = (CGRect){CGPointZero, cover.size};
    overlay.thumb.center = CGPointMake(CGRectGetMidX(cover), CGRectGetMidY(cover));
    overlay.cover.frame = overlay.thumb.bounds;
    SGRShadowPlate *plate = SGRShadowPlateIn(overlay.thumb, &kPlateKey);
    plate.bounds = overlay.thumb.bounds;
    plate.center = CGPointMake(CGRectGetMidX(overlay.thumb.bounds), CGRectGetMidY(overlay.thumb.bounds));
    SGRPlayerShadeCover(plate);
    plate.hidden = l.small != nil;   // Spotify's small cover has no shadow
    overlay.thumb.accessibilityLabel = l.small ? SGL(@"Show the video") : SGL(@"Show the player");
    overlay.stage.bounds = (CGRect){CGPointZero, stage.size};
    overlay.stage.center = CGPointMake(CGRectGetMidX(stage), CGRectGetMidY(stage));
    if (overlay.existingQueue && queueL.ok) {
        applyQueueStage(overlay.existingQueue, overlay, host, queueL);
        overlay.existingQueue.margin = round(MIN(CGRectGetMinX(queueL.thumb) - CGRectGetMinX(queueL.stage), CGRectGetMaxX(queueL.stage) - CGRectGetMaxX(queueL.thumb)));
    }
    if (overlay.subviews.lastObject != overlay.thumb) [overlay bringSubviewToFront:overlay.thumb];
    fillStage(overlay, l);
}

// Where the thumbnail's view has to go to land on `l.thumb`, as a transform about its own center: the
// shadow and the corners travel with it that way, instead of a shadow redrawn on every frame.
static CGAffineTransform thumbTransform(SGRLyricsLayout l) {
    CGFloat scale = l.cover.size.width > 0 ? l.thumb.size.width / l.cover.size.width : 1;
    CGAffineTransform move = CGAffineTransformMakeTranslation(round(CGRectGetMidX(l.thumb) - CGRectGetMidX(l.cover)),
                                                             round(CGRectGetMidY(l.thumb) - CGRectGetMidY(l.cover)));
    return CGAffineTransformConcat(CGAffineTransformMakeScale(scale, scale), move);
}

// The corners as they will be drawn: a radius under a scale is drawn scaled, so the thumbnail asks for
// the radius it wants divided by the shrink, and the two ends of the animation are the cover's corners, as large as they
// are drawn, and 8pt ones.
static CGFloat thumbRadius(SGRLyricsLayout l, BOOL open) {
    if (!open) return l.small ? kSmallRadius : SGRPlayerCoverRadius() * SGRPlayerCoverScale();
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
            if (SGClassEndsWith(owner.class, unit)) {
                if (!view.hidden && view.alpha > 0.01) [views addObject:view];
                break;
            }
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
        // A pass of the rows that came meanwhile (a chip with the next song) found no controls to place.
        [SGRFindByIdentifier(sg_host, @"npv.bottomStackView", &kStackKey) setNeedsLayout];
    }
}

#pragma mark - Queue drag-to-reorder hides bottom playback controls

static NSHashTable<UIView *> *sg_queueControlsFaded;
static NSMapTable<UIView *, NSValue *> *sg_queueControlsTransforms;
static NSUInteger sg_queueControlsGen;
static const CGFloat kQueueControlsSlideY = 80.0;

static NSArray<UIView *> *queueBottomControlViews(void) {
    UIView *floating = sg_floating.viewIfLoaded, *info = sg_info.viewIfLoaded;
    UIView *header = sg_header.viewIfLoaded, *titleEl = sg_titleElement;
    CGRect infoFrame = (sg_host && info && info.window && info.window == sg_host.window) ? untransformed(info, sg_host) : CGRectNull;
    BOOL hasInfoTop = !CGRectIsNull(infoFrame) && !CGRectIsEmpty(infoFrame);
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    UIView *stack = SGRFindByIdentifier(sg_host, @"npv.bottomStackView", &kStackKey);
    if (stack) {
        NSArray<UIView *> *arranged = [stack isKindOfClass:UIStackView.class] ? ((UIStackView *)stack).arrangedSubviews : nil;
        for (UIView *view in stack.subviews) {
            // SGRVolumeRow is placed as a non-arranged subview of npv.bottomStackView (PlayerVolume.m).
            if (arranged && ![arranged containsObject:view] && !SGClassNamed(view.class, @"SGRVolumeRow")) continue;
            if (view == floating || [floating isDescendantOfView:view]) continue;
            if (view == info || [info isDescendantOfView:view]) continue;
            if (view == header || [header isDescendantOfView:view]) continue;
            if (view == titleEl || [titleEl isDescendantOfView:view]) continue;
            if (hasInfoTop && view.window == sg_host.window && CGRectGetMinY(untransformed(view, sg_host)) < CGRectGetMinY(infoFrame) - 1.0) continue;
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
        if (view == info || view == floating || view == header) return;
        if ([floating isDescendantOfView:view] || [header isDescendantOfView:view]) return;
        for (NSString *unit in names) {
            if (SGClassEndsWith(owner.class, unit)) {
                if ([sg_queueControlsFaded containsObject:view] || (!view.hidden && view.alpha > 0.01)) [views addObject:view];
                break;
            }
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
    if (hidden && reduceMotion) return;
    for (UIView *view in (hidden ? targets : sg_queueControlsFaded.allObjects)) {
        NSValue *saved = [sg_queueControlsTransforms objectForKey:view];
        CGAffineTransform base = saved ? saved.CGAffineTransformValue : CGAffineTransformIdentity;
        view.transform = hidden ? CGAffineTransformTranslate(base, 0.0, kQueueControlsSlideY) : base;
    }
}

BOOL SGRPlayerQueueControlsHidden(void) {
    return sg_queueControlsHidden || sg_queueControlsAnim != nil;
}

static void stopQueueControlsAnimator(void) {
    if (!sg_queueControlsAnim) return;
    [sg_queueControlsAnim stopAnimation:YES];
    sg_queueControlsAnim = nil;
}

static void setQueueControlsHidden(BOOL hidden, BOOL animated) {
    UIView *host = sg_host;
    if (hidden == sg_queueControlsHidden && (animated || !sg_queueControlsAnim)) return;
    if (hidden && (!host || !SGRPlayerQueueOpen() || sg_moving || !SGEnabled(SGRKeyPlayerQueueDragHideControls))) return;
    sg_queueControlsHidden = hidden;
    NSUInteger gen = ++sg_queueControlsGen;
    BOOL reduceMotion = SGRReduceMotion();
    NSArray<UIView *> *targets = hidden ? captureQueueControlsForHide() : nil;

    stopQueueControlsAnimator();

    SGRPlayerLyricsOverlay *overlay = host ? objc_getAssociatedObject(host, &kOverlayKey) : nil;
    SGRLyricsLayout l = (host && SGRPlayerQueueOpen()) ? layoutIn(host) : (SGRLyricsLayout){0};
    if (hidden && overlay.superview && l.ok) {
        [UIView performWithoutAnimation:^{
            overlay.frame = CGRectUnion(l.cover, CGRectUnion(l.thumb, l.stage));
        }];
    }

    // Critically damped springs: smooth hide and brisk return on drop without an overdamped ~0.8s tail.
    const CGFloat springMass = 1.0;
    const CGFloat springStiffness = hidden ? 450.0 : 520.0;
    const CGFloat springDamping = hidden ? 42.4 : 45.6;

    void (^resizeQueue)(BOOL withMaskSpring) = ^(BOOL withMaskSpring) {
        SGRQueueView *queue = overlay.existingQueue;
        if (!queue || !overlay.superview || !l.ok) return;
        CGRect stageRect = [overlay convertRect:l.stage fromView:host];
        overlay.stage.bounds = (CGRect){CGPointZero, stageRect.size};
        overlay.stage.center = CGPointMake(CGRectGetMidX(stageRect), CGRectGetMidY(stageRect));
        if (!CGRectEqualToRect(queue.frame, overlay.stage.bounds)) queue.frame = overlay.stage.bounds;
        if (withMaskSpring) {
            [queue animateBottomFadeMaskOnNextLayoutWithMass:springMass stiffness:springStiffness damping:springDamping];
        }
        [queue layoutIfNeeded];
    };
    void (^cleanup)(void) = ^{
        if (!sg_queueControlsHidden && !sg_queueControlsAnim && gen == sg_queueControlsGen) {
            [sg_queueControlsFaded removeAllObjects];
            [sg_queueControlsTransforms removeAllObjects];
            if (sg_host && overlay.superview && SGRPlayerQueueOpen() && !sg_moving) {
                SGRLyricsLayout current = layoutIn(sg_host);
                if (current.ok) place(overlay, sg_host, current);
            }
            [SGRFindByIdentifier(sg_host, @"npv.bottomStackView", &kStackKey) setNeedsLayout];
            [overlay.existingQueue setNeedsLayout];
        }
    };

    if (!animated) {
        [UIView performWithoutAnimation:^{
            applyQueueControlsAlpha(hidden, targets);
            applyQueueControlsTransform(hidden, reduceMotion, targets);
            resizeQueue(NO);
        }];
        cleanup();
        return;
    }

    if (reduceMotion) {
        [UIView performWithoutAnimation:^{
            applyQueueControlsTransform(hidden, YES, targets);
            resizeQueue(NO);
        }];
        UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.18 curve:UIViewAnimationCurveEaseOut animations:^{
            applyQueueControlsAlpha(hidden, targets);
        }];
        [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
            if (gen == sg_queueControlsGen) sg_queueControlsAnim = nil;
            cleanup();
        }];
        sg_queueControlsAnim = anim;
        [anim startAnimation];
        return;
    }

    UISpringTimingParameters *spring = [[UISpringTimingParameters alloc] initWithMass:springMass stiffness:springStiffness damping:springDamping initialVelocity:CGVectorMake(0.0, 0.0)];
    UIViewPropertyAnimator *anim = [[UIViewPropertyAnimator alloc] initWithDuration:0.0 timingParameters:spring];
    [anim addAnimations:^{
        applyQueueControlsTransform(hidden, NO, targets);
        applyQueueControlsAlpha(hidden, targets);
        resizeQueue(YES);
    }];
    [anim addCompletion:^(__unused UIViewAnimatingPosition pos) {
        if (gen == sg_queueControlsGen) sg_queueControlsAnim = nil;
        cleanup();
    }];
    sg_queueControlsAnim = anim;
    [anim startAnimation];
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
// app in front, no finger on the player and VoiceOver and Switch Control off (either keeps the controls up, and the clock
// starts again when it goes).
static BOOL mayCount(void) {
    SPTPlayerState *state = SGPlayerState();
    UIView *host = sg_host;
    return sg_playerVisible && SGRLyricsHideMode() != SGRLyricsHideOff && SGRPlayerLyricsOpen() && !sg_alone && !sg_touching && host.window && !SGRCoveredByWindow(host) && state && !state.isPaused
        && !SGKeepsControlsUp()
        && UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
}

// Whether the controls may fade as it runs out: not under a sheet, nor while Sing gets ready.
static BOOL mayRest(void) {
    return mayCount() && !SGRPlayerLyricsComing() && !SGRPlayerCoveredBySheet() && SGSingCurrentState() != SGSingStatePreparing;
}

// The clock starts again at every touch. Run out while something keeps the controls up (a sheet, Sing getting
// ready, lines still being looked for or measured), it starts over, so they fade once that has gone.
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
    SGRPlayerLyricsStayAway();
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
    if (alone == sg_alone || !host || (alone && !sg_open)) return;
    SGRLyricsLayout l = layoutIn(host);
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
            if (!sg_alone && !sg_queue) overlay.lyrics.seeksAbove = 0;   // alone again since, or the queue in their place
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

// Whether the page has to say that lines are on their way, asked wherever that can change.
static void tellLooking(void) {
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
    overlay.looking = SGRPlayerLyricsOpen() && SGRPlayerLyricsComing();
}

static void setOpen(BOOL open, BOOL animated) {
    UIView *host = sg_host;
    if (open == sg_open) return;
    if (!host) {
        SGLog(@"redesign player: the lyrics were asked for before the player laid out");
        return;
    }
    if (!open && SGRPlayerQueueControlsHidden()) setQueueControlsHidden(NO, NO);
    SGRLyricsLayout l = layoutIn(host);
    if (open && !l.ok) {
        SGLog(@"redesign player: the lyrics have nowhere to go (stage %.0fx%.0f, lift %.0f)", l.stage.size.width, l.stage.size.height, l.lift);
        return;
    }
    sg_returns = NO;
    NSUInteger transition = ++sg_lyricsTransition;
    if (!open) setAlone(NO, NO);
    else if (host.window) sg_playerVisible = YES;
    BOOL styled = SGRPlayerSkinShowing();   // it goes with this change as the lyrics open, and comes with it as they close
    sg_open = open;
    syncAwake();
    SGRPlayerLyricsChanged();
    styled = styled || SGRPlayerSkinShowing();
    if (open) overlayIn(host);
    tellLooking();

    if (!open && (!animated || !l.ok)) {
        // There is no cover geometry to animate to during a DJ voice.
        SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
        [UIView performWithoutAnimation:^{
            [overlay restoreCovers];
            [overlay removeFromSuperview];
            [overlay dropQueue];
            [overlay.thumb.layer removeAllAnimations];
            [overlay.stage.layer removeAllAnimations];
            overlay.stage.transform = CGAffineTransformIdentity;
            overlay.stage.alpha = 0;   // where the next opening's fade starts from, which reads the layer as it was last drawn
            placeTitleRow((SGRLyricsLayout){0});
            sg_floating.viewIfLoaded.alpha = 1;
        }];
        sg_moving = NO;
        [sg_rest invalidate];
        sg_rest = nil;
        return;
    }

    SGRPlayerLyricsOverlay *overlay = overlayIn(host);
    if (l.ok) place(overlay, host, l);
    CGAffineTransform away = thumbTransform(l);
    // Over an animated artwork or a full width cover the card is hidden, so the thumbnail fades where it sits rather than flying
    // to or from an empty slot. Under a style, and with a transcript, there is no slot at all.
    BOOL fades = styled || l.words || SGRPlayerCoverReplaced();
    // The state it starts from, so the animation has both ends of every value and nothing jumps into it.
    overlay.thumb.transform = open && !fades ? CGAffineTransformIdentity : away;
    overlay.thumb.alpha = open && fades ? 0 : 1;
    overlay.cover.layer.cornerRadius = thumbRadius(l, fades || !open);
    // Under Reduce Motion, and a style, the lines only fade, without growing.
    CGAffineTransform entering = styled || SGRReduceMotion() ? CGAffineTransformIdentity : CGAffineTransformMakeScale(kLyricsEnterScale, kLyricsEnterScale);
    if (open) {
        // Offline no artwork may ever be read: the thumbnail is then Spotify's cover as it is drawn, its placeholder too.
        overlay.cover.image = thumbPicture(l.small) ?: SGRPlayerCoverPicture();
        if (sg_queue) {
            overlay.stage.hidden = YES;
            overlay.stage.alpha = 0;
            overlay.queue.hidden = NO;
            overlay.queue.alpha = 0;
            overlay.queue.transform = entering;
        } else {
            if (overlay.existingQueue) {
                overlay.existingQueue.hidden = YES;
                overlay.existingQueue.alpha = 0;
            }
            overlay.stage.hidden = NO;
            overlay.stage.alpha = 0;
            overlay.stage.transform = entering;
            overlay.lyrics.hidden = NO;
            overlay.lyrics.alpha = 1;
            [overlay.lyrics resetQueueSwitchEntrance];
        }
        // Spotify's cover goes the moment the redesign's own takes its place: the same picture at the
        // same size with the same corners, so there is nothing to see in the swap. Coming back it waits
        // for the thumbnail to land on it, or the two would be on screen at once, one of them half size.
        if (!l.small && !l.words) [overlay hideCoverList:SGRPlayerCoverList()];
        [overlay hideSmallCover:l.small];
    }
    UIView *video = l.small || l.words ? coverList(host, l) : nil;

    // The style still covers the title row as the lyrics open, and covers it again before it goes back (settled).
    if (styled && open) [UIView performWithoutAnimation:^{ placeTitleRow(l); }];

    // Moves and fades apart, as in setAlone: Reduce Motion takes the move and keeps the thumbnail's fade over
    // an animated artwork and the chips'.
    void (^move)(void) = ^{
        overlay.thumb.transform = open || fades ? away : CGAffineTransformIdentity;
        overlay.cover.layer.cornerRadius = thumbRadius(l, open || fades);
        if (!styled) placeTitleRow(l);
    };
    void (^fade)(void) = ^{
        overlay.thumb.alpha = (!open && fades) || sg_thumbKeptHidden ? 0 : 1;
        sg_floating.viewIfLoaded.alpha = open ? 0 : 1;
    };
    void (^show)(void) = ^{
        overlay.stage.alpha = (!sg_queue && open) ? 1 : 0;
        overlay.stage.transform = (!sg_queue && open) ? CGAffineTransformIdentity : entering;
        SGRQueueView *q = overlay.existingQueue;
        if (q && (sg_queue || !open)) {
            q.alpha = (sg_queue && open) ? 1 : 0;
            q.transform = (sg_queue && open) ? CGAffineTransformIdentity : entering;
        }
    };
    void (^look)(void) = ^{
        if (open) [overlay hideCoverList:video];
        else video.alpha = 1;
    };
    void (^settled)(BOOL) = ^(BOOL finished) {
        if (sg_lyricsTransition != transition) return;
        sg_moving = NO;
        if (sg_openQueuePendingUntil > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ consumePendingOpenQueue(); });
        }
        // The video, its chip and the small cover, or the transcript, have left VoiceOver's reach, or are back in it.
        if (video) UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, nil);
        if (open) return;
        if (styled) [UIView performWithoutAnimation:^{ placeTitleRow(l); }];
        [overlay restoreCovers];
        [overlay removeFromSuperview];
        [overlay dropQueue];
    };

    if (!animated) {
        move();
        fade();
        show();
        look();
        settled(YES);
    } else {
        sg_moving = YES;
        __block NSInteger running = 2;
        void (^done)(BOOL) = ^(BOOL finished) {
            if (--running == 0) settled(finished);
        };
        SGRAnimateLayout(host, move, done);
        SGRAnimate(SGRMotionFade, fade, done);
        // The lines come in behind the cover leaving, and go before it comes back.
        [UIView animateWithDuration:open ? kLyricsIn : kLyricsOut delay:open ? kLyricsInDelay : 0
                            options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:show completion:nil];
        if (video) [UIView animateWithDuration:open ? kVideoOut : kVideoIn delay:open ? 0 : kVideoInDelay
                                       options:(open ? UIViewAnimationOptionCurveEaseOut : UIViewAnimationOptionCurveEaseInOut) | UIViewAnimationOptionBeginFromCurrentState
                                    animations:look completion:nil];
    }
    if (open) restartRest();
    else {
        [sg_rest invalidate];
        sg_rest = nil;
    }
    SGLog(@"redesign player: %@ %@, thumbnail %.0fx%.0f at %.0f,%.0f, title row up %.0f and right %.0f, lines %.0fx%.0f",
          sg_queue ? @"queue" : @"lyrics", open ? @"up" : @"away", l.thumb.size.width, l.thumb.size.height, l.thumb.origin.x, l.thumb.origin.y,
          -l.lift, l.shift, l.stage.size.width, l.stage.size.height);
}

static BOOL canRedirectLegacyQueue(void) {
    if (!SGEnabled(SGRKeyPlayerQueue)) return NO;
    if (sg_host && SGRCoveredByWindow(sg_host)) return NO;
    return SGRPlayerQueueFits();
}

// The lines in the queue's place, or the queue in theirs: Apple Music 60fps reference cross-switch.
static void swap(BOOL animated) {
    UIView *host = sg_host;
    if (!host) return;
    SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay.superview) return;
    if (SGRPlayerQueueControlsHidden()) setQueueControlsHidden(NO, NO);
    SGRLyricsLayout lyricsL = layoutForMode(host, NO);
    SGRLyricsLayout queueL = layoutForMode(host, YES);
    if (!lyricsL.ok || !queueL.ok) return;
    if (sg_alone) setAlone(NO, animated);
    BOOL toQueue = !sg_queue;
    sg_queue = toQueue;
    sg_moving = animated;
    NSUInteger transitionID = ++sg_lyricsTransition;
    syncAwake();
    SGRPlayerLyricsChanged();
    tellLooking();

    SGRLyricsLayout newL = toQueue ? queueL : lyricsL;
    place(overlay, host, newL);

    UIViewAnimationOptions liveOpts = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;

    if (toQueue) {
        // --- LYRICS -> QUEUE ---
        // Outgoing: overlay.stage (lyrics) exits over 0.16s down to 0.92x.
        // Incoming: overlay.queue emerges at +0.015s, scaling 0.92x -> 1.0x (0.15s fade, 0.28s spring).
        BOOL freshQueue = !overlay.existingQueue || overlay.existingQueue.hidden;
        SGRQueueView *q = overlay.queue;
        applyQueueStage(q, overlay, host, queueL);
        q.margin = round(MIN(CGRectGetMinX(queueL.thumb) - CGRectGetMinX(queueL.stage), CGRectGetMaxX(queueL.stage) - CGRectGetMaxX(queueL.thumb)));
        q.hidden = NO;

        CGAffineTransform lyricsToQueueScale = CGAffineTransformMakeScale(kLyricsToQueueScale, kLyricsToQueueScale);

        [UIView performWithoutAnimation:^{
            overlay.stage.hidden = NO;
            if (freshQueue) {
                q.alpha = 0.0;
                q.transform = (!SGRReduceMotion()) ? lyricsToQueueScale : CGAffineTransformIdentity;
            }
            [q layoutIfNeeded];
        }];

        void (^fadeOutLyrics)(void) = ^{
            overlay.stage.alpha = 0.0;
            if (!SGRReduceMotion()) overlay.stage.transform = lyricsToQueueScale;
        };
        void (^fadeInQueue)(void) = ^{
            q.alpha = 1.0;
        };
        void (^scaleInQueue)(void) = ^{
            q.transform = CGAffineTransformIdentity;
        };
        void (^done)(BOOL) = ^(BOOL finished) {
            if (transitionID != sg_lyricsTransition) return;
            sg_moving = NO;
            if (sg_queue) {
                overlay.stage.hidden = YES;
                overlay.stage.alpha = 0.0;
                overlay.stage.transform = CGAffineTransformIdentity;
                if (overlay.existingLyrics) {
                    overlay.existingLyrics.hidden = YES;
                    overlay.existingLyrics.alpha = 1.0;
                    [overlay.existingLyrics resetQueueSwitchEntrance];
                }
                q.hidden = NO;
                q.alpha = 1.0;
                q.transform = CGAffineTransformIdentity;
            }
        };

        if (!animated) {
            done(YES);
        } else if (!SGRReduceMotion()) {
            __block NSInteger remaining = 3;
            void (^stepDone)(BOOL) = ^(BOOL finished) {
                if (--remaining == 0) done(finished);
            };
            [UIView animateWithDuration:kLyricsToQueueOut delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | liveOpts
                             animations:fadeOutLyrics completion:stepDone];
            [UIView animateWithDuration:kLyricsToQueueInFade delay:kLyricsToQueueInDelay options:UIViewAnimationOptionCurveEaseOut | liveOpts
                             animations:fadeInQueue completion:stepDone];
            [UIView animateWithDuration:kLyricsToQueueInSpring delay:kLyricsToQueueInDelay usingSpringWithDamping:0.92 initialSpringVelocity:0.0
                                options:liveOpts animations:scaleInQueue completion:stepDone];
        } else {
            __block NSInteger remaining = 2;
            void (^stepDone)(BOOL) = ^(BOOL finished) {
                if (--remaining == 0) done(finished);
            };
            [UIView animateWithDuration:0.14 delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | liveOpts
                             animations:fadeOutLyrics completion:stepDone];
            [UIView animateWithDuration:0.18 delay:0.04 options:UIViewAnimationOptionCurveEaseInOut | liveOpts
                             animations:fadeInQueue completion:stepDone];
        }
        [sg_rest invalidate];
        sg_rest = nil;
    } else {
        // --- QUEUE -> LYRICS ---
        // Outgoing: overlay.existingQueue fades out (0.15s) and scales down to 0.91x.
        // Incoming: overlay.stage fades in (0.16s, delay 0.095s) and lines animate entrance (delay 0.115s).
        SGRQueueView *q = overlay.existingQueue;
        CGAffineTransform queueOutTransform = queueStageScaleTransform(queueL, lyricsL);

        BOOL freshLyrics = overlay.stage.hidden;
        overlay.stage.hidden = NO;
        if (freshLyrics) {
            overlay.stage.alpha = 0.0;
            overlay.stage.transform = CGAffineTransformIdentity;
        }
        overlay.lyrics.hidden = NO;
        overlay.lyrics.alpha = 1.0;
        overlay.lyrics.frame = overlay.stage.bounds;
        [UIView performWithoutAnimation:^{
            [overlay.lyrics layoutIfNeeded];
            if (animated && freshLyrics) {
                if (!SGRReduceMotion()) [overlay.lyrics prepareForQueueSwitchEntrance];
                else [overlay.lyrics resetQueueSwitchEntrance];
            } else if (!animated) {
                [overlay.lyrics resetQueueSwitchEntrance];
            }
        }];

        void (^fadeOutQueue)(void) = ^{
            if (q) {
                q.alpha = 0.0;
                if (!SGRReduceMotion()) q.transform = queueOutTransform;
            }
        };
        void (^fadeInLyrics)(void) = ^{
            overlay.stage.alpha = 1.0;
        };
        void (^done)(BOOL) = ^(BOOL finished) {
            if (transitionID != sg_lyricsTransition) return;
            sg_moving = NO;
            overlay.stage.hidden = NO;
            overlay.stage.alpha = 1.0;
            overlay.stage.transform = CGAffineTransformIdentity;
            [overlay.lyrics resetQueueSwitchEntrance];
            if (!sg_queue && q) {
                q.hidden = YES;
                q.alpha = 0.0;
                q.transform = CGAffineTransformIdentity;
                [overlay dropQueue];
            }
            restartRest();
        };

        if (!animated) {
            done(YES);
        } else if (!SGRReduceMotion()) {
            __block NSInteger remaining = 3;
            void (^stepDone)(BOOL) = ^(BOOL finished) {
                if (--remaining == 0) done(finished);
            };
            [UIView animateWithDuration:kStageSwitchOut delay:0.0 options:UIViewAnimationOptionCurveEaseIn | liveOpts
                             animations:fadeOutQueue completion:stepDone];
            [UIView animateWithDuration:kStageSwitchInFade delay:kStageSwitchInDelay options:UIViewAnimationOptionCurveEaseOut | liveOpts
                             animations:fadeInLyrics completion:stepDone];
            [overlay.lyrics animateQueueSwitchEntranceWithDelay:kStageSwitchLinesDelay completion:stepDone];
        } else {
            __block NSInteger remaining = 2;
            void (^stepDone)(BOOL) = ^(BOOL finished) {
                if (--remaining == 0) done(finished);
            };
            [UIView animateWithDuration:0.14 delay:0.0 options:UIViewAnimationOptionCurveEaseInOut | liveOpts
                             animations:fadeOutQueue completion:stepDone];
            [UIView animateWithDuration:0.18 delay:0.04 options:UIViewAnimationOptionCurveEaseInOut | liveOpts
                             animations:fadeInLyrics completion:stepDone];
        }
    }
}

void SGRPlayerToggleLyrics(void) {
    BOOL closes = SGRPlayerLyricsOpen();
    if (!closes && !SGRPlayerLyricsAvailable() && !SGRPlayerLyricsComing()) return;
    if (SGRPlayerQueueOpen()) { swap(YES); return; }
    if (!closes) sg_queue = NO;
    setOpen(!closes, YES);
}

BOOL SGRPlayerToggleQueue(void) {
    if (SGRPlayerQueueOpen()) { setOpen(NO, YES); return YES; }
    if (!SGRPlayerQueueFits() || !layoutIn(sg_host).ok) return NO;
    if (sg_open) { swap(YES); return YES; }
    sg_queue = YES;
    setOpen(YES, YES);
    return YES;
}

static BOOL pendingQueueWanted(void) {
    if (sg_openQueuePendingUntil <= 0) return NO;
    if (CACurrentMediaTime() > sg_openQueuePendingUntil || !SGRPlayerQueueFits()) {
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
        return NO;
    }
    return YES;
}

BOOL SGRPlayerQueueOpening(void) {
    return SGRPlayerQueueOpen() || pendingQueueWanted();
}

static void openQueueNow(BOOL animated) {
    if (SGRPlayerQueueOpen()) return;
    if (sg_open) {
        swap(animated);
        return;
    }
    sg_queue = YES;
    setOpen(YES, animated);
}

static void consumePendingOpenQueue(void) {
    if (!pendingQueueWanted()) return;
    if (SGRPlayerQueueOpen()) {
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
        return;
    }
    UIView *host = sg_host;
    BOOL attached = host && (host.window != nil || host.superview != nil || sg_player.isBeingPresented);
    if (!attached || host.bounds.size.height < kLivingHeight || sg_moving) return;
    if (!layoutIn(host).ok) return;
    sg_openQueuePendingUntil = 0;
    sg_openQueueRetryAfter = 0;
    openQueueNow(NO);
}

void SGRPlayerLyricsCoverLaidOut(void) {
    if (pendingQueueWanted()) consumePendingOpenQueue();
}

void SGRPlayerOpenQueue(void) {
    if (!canRedirectLegacyQueue()) {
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
        sg_reopenQueueAfterDismiss = NO;
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
        if (SGRPlayerQueueOpen()) return;
        if (!sg_moving && layoutIn(host).ok) {
            openQueueNow(YES);
        } else {
            sg_openQueuePendingUntil = CACurrentMediaTime() + 2.5;
            [host setNeedsLayout];
        }
        return;
    }
    if (player && player.isBeingDismissed) {
        sg_reopenQueueAfterDismiss = YES;
        sg_openQueuePendingUntil = CACurrentMediaTime() + 2.5;
        sg_openQueueRetryAfter = 0;
        return;
    }
    sg_reopenQueueAfterDismiss = NO;
    CFTimeInterval now = CACurrentMediaTime();
    if (now < sg_openQueueRetryAfter) return;
    sg_openQueuePendingUntil = now + 2.5;
    sg_openQueueRetryAfter = now + 0.15;
    // Pre-open the queue before expanding so PlayerMorph targets the queue header thumbnail from frame 0
    // instead of expanding to the full cover and switching to queue afterward.
    BOOL preopened = NO;
    if (host && !sg_moving && !SGRPlayerQueueOpen() && host.bounds.size.height >= kLivingHeight && layoutIn(host).ok) {
        openQueueNow(NO);
        preopened = SGRPlayerQueueOpen();
    }
    if (!SGRNowPlayingBarOpenPlayer()) {
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
        if (preopened && !playerVisible) setOpen(NO, NO);
        SGLog(@"redesign player: could not open player for legacy queue redirect");
    }
}

void SGRPlayerLyricsStayAway(void) {
    sg_returns = NO;
}

// The song is heard after the DJ's words. Its lines can still be on their way (linesKept:), and so can the cover that they
// open from (viewDidLayoutSubviews).
static void bringBack(void) {
    UIView *host = sg_host;
    if (!sg_returns || SGPlayerVoice() || !sg_playerVisible || !SGRPlayerLyricsAvailable()) return;
    if (!SGRCoveredByWindow(host) && SGRPlayerCoveredBySheet()) sg_returns = NO;   // the listener is at something else
    else if (layoutIn(host).ok) {
        sg_queue = NO;
        setOpen(YES, YES);
    }
}

// A layout pass, a new track or a turn of the phone: the state is put back where it belongs without
// animating, since the frames it is measured from have just changed.
static void replace(void) {
    UIView *host = sg_host;
    if (!host || sg_moving) return;   // a pass in the middle of the transition would cut it short
    // Closed, placeTitleRow reads nothing of the layout, so the cover is not measured for it.
    SGRLyricsLayout l = sg_open ? layoutIn(host) : (SGRLyricsLayout){0};
    if (sg_open && !l.ok) return;
    placeTitleRow(l);
    sg_floating.viewIfLoaded.alpha = sg_open ? 0 : 1;
    if (!sg_open) {
        SGRPlayerLyricsOverlay *existingOverlay = objc_getAssociatedObject(host, &kOverlayKey);
        if (!existingOverlay.superview) [existingOverlay restoreCovers];
        return;
    }
    BOOL keepsOpen = keepsStageOnMinimize();
    SGRPlayerLyricsOverlay *overlay = keepsOpen ? overlayIn(host) : objc_getAssociatedObject(host, &kOverlayKey);
    if (!overlay.superview) return;
    if (overlay.superview == host && host.subviews.lastObject != overlay) [host bringSubviewToFront:overlay];
    if (sg_alone) {
        CGRect stage = l.stage;
        l.stage = aloneStage(host, l);
        overlay.lyrics.seeksBelow = CGRectGetMinY(stage) - CGRectGetMinY(l.stage);
        overlay.lyrics.seeksAbove = CGRectGetMaxY(stage) - CGRectGetMinY(l.stage);
        fadeControls(YES);
    }
    if (sg_queueControlsHidden && sg_queue) {
        NSArray<UIView *> *targets = captureQueueControlsForHide();
        applyQueueControlsAlpha(YES, targets);
        applyQueueControlsTransform(YES, SGRReduceMotion(), targets);
    }
    if (!(sg_queue && sg_queueControlsAnim != nil)) {
        place(overlay, host, l);
    }
    overlay.thumb.transform = thumbTransform(l);
    overlay.cover.layer.cornerRadius = thumbRadius(l, YES);
    UIImage *picture = thumbPicture(l.small);
    if (picture && overlay.cover.image != picture) overlay.cover.image = picture;
    if (keepsOpen) {
        overlay.thumb.hidden = NO;
        if (![overlay.thumb.layer animationForKey:@"opacity"]) {
            overlay.thumb.alpha = (sg_thumbKeptHidden || (sg_alone && !keepsTitle())) ? 0.0 : 1.0;
        }
    }
    // Never snap stage/queue visibility mid-switch or layout passes abort the cross-switch animation.
    if (!sg_moving) {
        if (sg_queue) {
            overlay.stage.hidden = YES;
            overlay.stage.alpha = 0.0;
            SGRQueueView *q = keepsOpen ? overlay.queue : overlay.existingQueue;
            if (q) {
                q.hidden = NO;
                q.alpha = 1.0;
                if (keepsOpen) q.transform = CGAffineTransformIdentity;
            }
        } else {
            if (overlay.existingQueue) {
                overlay.existingQueue.hidden = YES;
                overlay.existingQueue.alpha = 0.0;
            }
            overlay.stage.hidden = NO;
            if (keepsOpen) {
                overlay.stage.alpha = 1.0;
                overlay.stage.transform = CGAffineTransformIdentity;
                overlay.lyrics.alpha = 1.0;
            } else if (![overlay.stage.layer animationForKey:@"opacity"]) {
                overlay.stage.alpha = 1.0;
            }
            overlay.lyrics.frame = overlay.stage.bounds;
            overlay.lyrics.hidden = NO;
        }
    }
    [overlay hideCoverList:coverList(host, l)];
    [overlay hideSmallCover:l.small];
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
        SGLog(@"redesign player: the lyrics have the player's view %.0fx%.0f", host.bounds.size.width, host.bounds.size.height);
    }
    replace();
    consumePendingOpenQueue();
    if (sg_returns) dispatch_async(dispatch_get_main_queue(), ^{ bringBack(); });
}

// Preserve lyrics when Keep lyrics open is on. Always keep the queue mounted during
// viewWillDisappear so PlayerMorph animates its 72pt thumbnail to the mini player even
// when Keep queue open is off; viewDidDisappear tears it down once off-screen.
- (void)viewWillDisappear:(BOOL)animated {
    sg_returns = NO;
    if (SGRPlayerQueueControlsHidden()) setQueueControlsHidden(NO, NO);
    if (sg_open && !sg_queue && !keepsLyricsOnMinimize()) {
        setOpen(NO, NO);
        sg_closedLeaving = YES;
    }
    sg_playerVisible = NO;
    syncAwake();
    [sg_rest invalidate];
    sg_rest = nil;
    // The landscape screen outlives the lines for a track without lyrics, but not the player.
    SGRPlayerShowLandscape(NO);
    if (!((UIViewController *)self).isBeingPresented && !sg_reopenQueueAfterDismiss) {
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
    }
    %orig;
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    sg_closedLeaving = NO;
    if (((UIViewController *)self).viewIfLoaded.window) return;
    if (sg_open) {
        if (sg_queue && !keepsQueueOnMinimize()) {
            setOpen(NO, NO);
        } else if (keepsStageOnMinimize() && sg_alone) {
            setAlone(NO, NO);
        }
    }
    if (sg_reopenQueueAfterDismiss) {
        sg_reopenQueueAfterDismiss = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ SGRPlayerOpenQueue(); });
    }
}

- (void)viewWillAppear:(BOOL)animated {
    %orig;
    BOOL wantsQueue = pendingQueueWanted();
    if (wantsQueue) {
        // Keep a pre-opened queue alive across presentation, or open it immediately before the morph starts.
        if (!SGRPlayerQueueOpen()) consumePendingOpenQueue();
        syncAwake();
        SGRPlayerLyricsChanged();
        replace();
        return;
    }
    if (!keepsStageOnMinimize()) {
        // Keep queue alive if this viewWillAppear is a cancelled pull-down gesture; viewDidDisappear closes it on real minimize.
        if (sg_open && !sg_queue) setOpen(NO, NO);
        return;
    }
    // Do NOT set sg_host here: viewDidLayoutSubviews attaches touch watcher and wake tap when sg_host != host.
    syncAwake();
    SGRPlayerLyricsChanged();
    replace();
}

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    sg_playerVisible = YES;
    if (SGRPlayerQueueOpen()) {
        sg_openQueuePendingUntil = 0;
        sg_openQueueRetryAfter = 0;
    } else {
        consumePendingOpenQueue();
    }
    // Appearing again without having gone is a pull down that was let go: the lines come back.
    BOOL returns = sg_closedLeaving;
    sg_closedLeaving = NO;
    if (returns && !sg_open && (sg_queue ? SGRPlayerQueueFits() : SGRPlayerLyricsAvailable() || SGRPlayerLyricsComing())) setOpen(YES, YES);
    bringBack();
    if (!keepsStageOnMinimize()) return;
    syncAwake();
    if (sg_open && !sg_queue && !sg_rest && !sg_alone) {
        restartRest();
    }
    replace();
}
%end

// Both are alive after a change of mode: the one on screen counts, as for PlayerHeader.x.
static BOOL offScreenBeside(UIViewController *unit, UIViewController *held) {
    return !unit.viewIfLoaded.window && held.viewIfLoaded.window;
}

// The ordinary player's units and the AI DJ's (DJMInformationUnitViewController, DJMDurationElementsUnit, which
// hold the same title row and progress bar) are measured the same way, so the DJ's player has these lyrics too.
static void informationUnitLaidOut(UIViewController *unit) {
    if (offScreenBeside(unit, sg_info)) return;
    sg_info = unit;
    UIView *host = unit.viewIfLoaded;
    // The title and the artist are two labels of one arranged element view, which is what moves.
    UIView *label = SGRFindByIdentifier(host, @"now-playing-title-label", &kTitleKey);
    UIView *element = nil;
    for (UIView *v = label; v && v != host; v = v.superview) {
        if ([v.superview isKindOfClass:UIStackView.class]) { element = v; break; }
    }
    if (element && sg_titleElement != element) {
        sg_titleElement = element;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ SGLog(@"redesign player: the title rides on %@ %@", NSStringFromClass(element.class), NSStringFromCGRect(element.frame)); });
    }
    SGRPlayerTitleRowLaidOut(unit);
    consumePendingOpenQueue();
    replace();
}

static void durationUnitLaidOut(UIViewController *unit) {
    if (offScreenBeside(unit, sg_duration)) return;
    sg_duration = unit;
    consumePendingOpenQueue();
    replace();
}

static void headerUnitLaidOut(UIViewController *unit) {
    if (offScreenBeside(unit, sg_header)) return;
    sg_header = unit;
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

// The header row (the grabber and Playing from; PlayerHeader.x has its tree), which fades with the
// controls while the lines are alone.
%hook _TtC20NowPlaying_ModesImpl18HeaderElementsUnit
- (void)viewDidLayoutSubviews {
    %orig;
    headerUnitLaidOut((UIViewController *)self);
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
    headerUnitLaidOut((UIViewController *)self);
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
    BOOL _voice;       // the DJ spoke in its place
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

// The button and the page, for a look that began or ended. Not SGRPlayerLyricsChanged, which sets the animated
// artwork's blur each time.
- (void)tellOfLook {
    SGRPlayerLyricsButtonFollow(SGRPlayerLyricsGlyph());
    SGRPlayerSkinUpdate();
    tellLooking();
}

// Lines kept for the track playing, or the look for them over with none.
- (void)linesKept:(NSNotification *)note {
    if (![note.object isEqual:SGKaraokePlayingTrack()]) return;
    [self tellOfLook];
    if (SGRPlayerLyricsAvailable()) {
        SGRPlayerLyricsChanged();
        bringBack();
    } else {
        [self closeIfNone];
        SGRPlayerLandscapeLyricsChanged();
    }
}

// The lines go once the grace is over and nothing is looking for the track's own any more.
- (void)closeIfNone {
    if (SGRPlayerQueueOpen() || !_graceOver || !(sg_open || sg_returns) || SGPlayerVoice() || SGRPlayerLyricsAvailable() || lookedFor(SGKaraokePlayingTrack())) return;
    sg_returns = NO;
    if (!sg_open) return;
    SGLog(@"redesign player: no lyrics for the track that came on, the cover is back");
    setOpen(NO, sg_playerVisible && sg_host.window != nil);
}

// A Jam or the DJ, whose queue has its own page, can begin on the song that plays, which is no change of the state.
- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (SGRPlayerQueueOpen() && state.track && !SGRPlayerQueueFits()) setOpen(NO, sg_playerVisible && sg_host.window != nil);
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    syncAwake();
    // A pause brings the controls back and keeps them; playing again starts the clock.
    if (state.isPaused) {
        setAlone(NO, YES);
        [sg_rest invalidate];
        sg_rest = nil;
    } else if (!sg_rest && !sg_alone) {
        restartRest();
    }
    NSString *track = SGURIString(state.track.URI);
    if (!track || ([track isEqualToString:_track] && SGPlayerVoice() == _voice)) return;
    _track = track;
    _voice = SGPlayerVoice();
    if (_voice || [track hasPrefix:@"spotify:media:"]) {
        // A DJ narration has no lyrics. Its visualization uses the same
        // collection view the lyrics overlay hid for the previous song.
        _graceOver = YES;
        BOOL returns = _voice && (SGRPlayerLyricsOpen() || sg_returns);
        if (sg_open) setOpen(NO, NO);
        else SGRPlayerLyricsChanged();
        sg_returns = returns;
        return;
    }
    _graceOver = NO;
    SGRPlayerLyricsChanged();
    bringBack();
    // The look for this track's lines begins a turn or two after the player reports it.
    dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_async(dispatch_get_main_queue(), ^{ [self tellOfLook]; });
    });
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
    [self tellOfLook];
    SGRPlayerLandscapeLyricsChanged();
}

@end

static SGRPlayerLyricsWatcher *sg_watcher;

#pragma mark - legacy queue interception

static char kLegacyQueueRedirectKey;
static char kLegacyQueueTransitionTokenKey;

static BOOL isLegacyQueueURI(NSURL *uri) {
    NSString *raw = uri.absoluteString;
    if (!raw.length || !SGEnabled(SGRKeyPlayerQueue)) return NO;
    NSString *lower = raw.lowercaseString;
    if ([lower rangeOfString:@"queue"].location == NSNotFound
        && [lower rangeOfString:@"up-next"].location == NSNotFound) return NO;
    if ([lower hasPrefix:@"spotify://"]) {
        lower = [@"spotify:" stringByAppendingString:[lower substringFromIndex:@"spotify://".length]];
    } else if ([lower hasPrefix:@"https://open.spotify.com/"] || [lower hasPrefix:@"http://open.spotify.com/"]) {
        NSRange slash = [lower rangeOfString:@".com/"];
        lower = [@"spotify:" stringByAppendingString:[lower substringFromIndex:NSMaxRange(slash)]];
    }
    for (NSString *prefix in @[@"spotify:now-playing:queue", @"spotify:now-playing/queue", @"spotify:nowplaying:queue",
                               @"spotify:internal:now-playing:queue", @"spotify:internal:nowplaying:queue",
                               @"spotify:playback-queue", @"spotify:internal:playback-queue", @"spotify:playback:queue",
                               @"spotify:queue", @"spotify:app:queue", @"spotify:internal:queue",
                               @"spotify:page:queue", @"spotify:view:queue",
                               @"spotify:up-next", @"spotify:now-playing:up-next"]) {
        if ([lower isEqualToString:prefix]) return canRedirectLegacyQueue();
        if ([lower hasPrefix:prefix] && lower.length > prefix.length) {
            unichar ch = [lower characterAtIndex:prefix.length];
            if (ch == '?' || ch == ':' || ch == '/' || ch == '#') return canRedirectLegacyQueue();
        }
    }
    return NO;
}

static BOOL isLegacyQueueClass(Class cls) {
    if (!cls) return NO;
    return SGClassIs(cls, @"_TtC14Queue_ViewImpl19QueueViewController")
        || (SGClassNamed(cls, @"Queue_ViewImpl") && SGClassNamed(cls, @"QueueViewController"));
}

static BOOL containsControllerMatching(UIViewController *vc, int depth, int maxDepth, BOOL checkPresented, BOOL (^match)(Class cls)) {
    if (!vc || depth > maxDepth) return NO;
    if (match(vc.class)) return YES;
    if ([vc isKindOfClass:UINavigationController.class]) {
        for (UIViewController *child in ((UINavigationController *)vc).viewControllers) {
            if (containsControllerMatching(child, depth + 1, maxDepth, checkPresented, match)) return YES;
        }
    }
    for (UIViewController *child in vc.childViewControllers) {
        if (containsControllerMatching(child, depth + 1, maxDepth, checkPresented, match)) return YES;
    }
    if (checkPresented && vc.presentedViewController && containsControllerMatching(vc.presentedViewController, depth + 1, maxDepth, checkPresented, match)) return YES;
    return NO;
}

static BOOL containsLegacyQueueController(UIViewController *vc) {
    return containsControllerMatching(vc, 0, 6, YES, ^BOOL(Class cls) {
        return isLegacyQueueClass(cls);
    });
}

static void accelerateTransitionCoordinator(id<UIViewControllerTransitionCoordinator> coordinator) {
    UIView *container = coordinator.containerView;
    CALayer *layer = container.layer;
    if (!coordinator || !layer) return;
    NSUInteger token = [objc_getAssociatedObject(container, &kLegacyQueueTransitionTokenKey) unsignedIntegerValue] + 1;
    objc_setAssociatedObject(container, &kLegacyQueueTransitionTokenKey, @(token), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CFTimeInterval now = CACurrentMediaTime(), local = [layer convertTime:now fromLayer:nil];
    layer.speed = 100.0f;
    layer.beginTime = layer.superlayer ? [layer.superlayer convertTime:now fromLayer:nil] : now;
    layer.timeOffset = local;
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        if ([objc_getAssociatedObject(container, &kLegacyQueueTransitionTokenKey) unsignedIntegerValue] != token) return;
        layer.speed = 1.0f;
        layer.beginTime = 0;
        layer.timeOffset = 0;
    }];
}

static void hideLegacyQueueModalRoot(UIViewController *root, BOOL hide) {
    if (!root) return;
    if (hide && !root.presentingViewController && !root.isBeingPresented) return;
    root.viewIfLoaded.alpha = hide ? 0.0 : 1.0;
    root.viewIfLoaded.userInteractionEnabled = !hide;
    UIView *presContainer = root.presentationController.containerView;
    if (presContainer && presContainer != root.presentingViewController.viewIfLoaded && ![presContainer isKindOfClass:UIWindow.class]) {
        presContainer.alpha = hide ? 0.0 : 1.0;
        presContainer.userInteractionEnabled = !hide;
    }
}

static UIViewController *topMenuRootController(void) {
    UIViewController *menuRoot = SGTopController();
    while (menuRoot && menuRoot.parentViewController && !menuRoot.presentingViewController) {
        menuRoot = menuRoot.parentViewController;
    }
    return menuRoot;
}

static BOOL isContextMenuRoot(UIViewController *menuRoot) {
    return menuRoot && containsControllerMatching(menuRoot, 0, 4, NO, ^BOOL(Class cls) {
        return SGClassNamed(cls, @"ContextMenuViewController");
    });
}

static void dismissVisibleContextMenuIfNeeded(dispatch_block_t then) {
    UIViewController *menuRoot = topMenuRootController();
    BOOL isContextMenu = isContextMenuRoot(menuRoot);
    if (isContextMenu && menuRoot.presentingViewController && !menuRoot.isBeingDismissed) {
        [menuRoot dismissViewControllerAnimated:NO completion:^{
            if (then) then();
        }];
        if (menuRoot.transitionCoordinator) accelerateTransitionCoordinator(menuRoot.transitionCoordinator);
        return;
    }
    // Only wait for an in-flight dismissal when it is actually a context menu; waiting on unrelated
    // toasts/banners stalls opening the queue for the full dismissal animation.
    if (isContextMenu && menuRoot.isBeingDismissed && menuRoot.transitionCoordinator) {
        accelerateTransitionCoordinator(menuRoot.transitionCoordinator);
        [menuRoot.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
            if (then) then();
        }];
        return;
    }
    if (then) then();
}

static void redirectLegacyQueue(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ redirectLegacyQueue(); });
        return;
    }
    SGRSystemMenuDismissForRedirect(^{
        if (isContextMenuRoot(topMenuRootController())) {
            // Give native Spotify row handlers one tick to start their own dismissal before checking SGTopController().
            dispatch_async(dispatch_get_main_queue(), ^{
                dismissVisibleContextMenuIfNeeded(^{ SGRPlayerOpenQueue(); });
            });
            return;
        }
        SGRPlayerOpenQueue();
    });
}

static UIViewController *legacyQueueModalRoot(UIViewController *vc) {
    UIViewController *root = vc;
    while (root.parentViewController) root = root.parentViewController;
    return root;
}

static void dismissModalRoot(UIViewController *root, void (^onCancel)(void), dispatch_block_t done) {
    if (!root) {
        if (done) done();
        return;
    }
    hideLegacyQueueModalRoot(root, YES);
    __weak UIViewController *weakRoot = root;
    if (root.isBeingPresented) {
        id<UIViewControllerTransitionCoordinator> coordinator = root.transitionCoordinator;
        if (!coordinator) {
            dispatch_async(dispatch_get_main_queue(), ^{
                dismissModalRoot(weakRoot, onCancel, done);
            });
            return;
        }
        accelerateTransitionCoordinator(coordinator);
        [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
            UIViewController *strongRoot = weakRoot;
            if (ctx.isCancelled) {
                hideLegacyQueueModalRoot(strongRoot, NO);
                if (onCancel) onCancel();
                return;
            }
            dismissModalRoot(strongRoot, onCancel, done);
        }];
        return;
    }
    if (root.isBeingDismissed && root.transitionCoordinator) {
        accelerateTransitionCoordinator(root.transitionCoordinator);
        [root.transitionCoordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
            if (done) done();
        }];
        return;
    }
    if (root.presentingViewController) {
        [root dismissViewControllerAnimated:NO completion:done];
        if (root.transitionCoordinator) accelerateTransitionCoordinator(root.transitionCoordinator);
        return;
    }
    if (done) done();
}

static void redirectPresentedLegacyQueueVC(UIViewController *vc) {
    if (!vc || objc_getAssociatedObject(vc, &kLegacyQueueRedirectKey)) return;
    UIViewController *root = legacyQueueModalRoot(vc);
    hideLegacyQueueModalRoot(root, YES);
    if (root.isBeingPresented && !root.transitionCoordinator) return;
    objc_setAssociatedObject(vc, &kLegacyQueueRedirectKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    __weak UIViewController *weakVC = vc;
    dismissModalRoot(root, ^{
        UIViewController *strongVC = weakVC;
        if (strongVC) objc_setAssociatedObject(strongVC, &kLegacyQueueRedirectKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }, ^{
        UIViewController *strongVC = weakVC;
        if (strongVC.navigationController && strongVC.navigationController.viewControllers.count > 1) {
            [strongVC.navigationController popViewControllerAnimated:NO];
        }
        redirectLegacyQueue();
    });
}

static BOOL redirectLegacyNavMutation(UINavigationController *nav) {
    if (!SGEnabled(SGRKeyPlayerQueue)) return NO;
    UIViewController *root = legacyQueueModalRoot(nav);
    BOOL modal = root.presentingViewController != nil || root.isBeingPresented;
    if (!(nav.viewIfLoaded.window != nil || nav.isBeingPresented || modal) || !canRedirectLegacyQueue()) return NO;
    if (modal) dismissModalRoot(root, nil, ^{ redirectLegacyQueue(); });
    else redirectLegacyQueue();
    return YES;
}

%hook SPTLinkDispatcherImplementation
- (void)navigateToURI:(NSURL *)uri options:(long long)options reason:(id)reason completionHandler:(id)completionHandler resultHandler:(id)resultHandler {
    if (isLegacyQueueURI(uri)) {
        redirectLegacyQueue();
        return;
    }
    %orig;
}
- (BOOL)navigateToInternalURI:(NSURL *)uri options:(long long)options reason:(id)reason resultHandler:(id)resultHandler {
    if (isLegacyQueueURI(uri)) {
        redirectLegacyQueue();
        return YES;
    }
    return %orig;
}
%end

%group SGRLegacyQueueInteractionIDHook
%hook SPTLinkDispatcherImplementation
- (void)navigateToURI:(NSURL *)uri options:(long long)options interactionID:(id)interactionID {
    if (isLegacyQueueURI(uri)) {
        redirectLegacyQueue();
        return;
    }
    %orig;
}
%end
%end

%hook SPTURISchemeDispatcher
- (BOOL)handleURI:(NSURL *)uri context:(id)context {
    if (isLegacyQueueURI(uri)) {
        redirectLegacyQueue();
        return YES;
    }
    return %orig;
}
%end

%hook SPTSpotifyLinkHandler
- (long long)handleSpotifyURL:(NSURL *)url context:(id)context {
    if (isLegacyQueueURI(url)) {
        redirectLegacyQueue();
        return 3;
    }
    return %orig;
}
%end

%hook UIViewController
- (void)presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)animated completion:(void (^)(void))completion {
    if (SGEnabled(SGRKeyPlayerQueue)
        && containsLegacyQueueController(viewControllerToPresent)
        && canRedirectLegacyQueue()) {
        if (completion) completion();
        redirectLegacyQueue();
        return;
    }
    %orig;
}
- (void)addChildViewController:(UIViewController *)childController {
    %orig;
    if (SGEnabled(SGRKeyPlayerQueue) && isLegacyQueueClass(childController.class) && canRedirectLegacyQueue()) {
        UIViewController *root = legacyQueueModalRoot((UIViewController *)self);
        if (root.presentingViewController || root.isBeingPresented) {
            redirectPresentedLegacyQueueVC(childController);
        }
    }
}
%end

%hook UINavigationController
- (void)pushViewController:(UIViewController *)page animated:(BOOL)animated {
    if (SGEnabled(SGRKeyPlayerQueue)
        && containsLegacyQueueController(page)
        && redirectLegacyNavMutation(self)) {
        return;
    }
    %orig;
}
- (void)setViewControllers:(NSArray<UIViewController *> *)viewControllers animated:(BOOL)animated {
    if (SGEnabled(SGRKeyPlayerQueue)) {
        for (UIViewController *vc in viewControllers) {
            if (containsLegacyQueueController(vc) && redirectLegacyNavMutation(self)) return;
        }
    }
    %orig;
}
%end

%group SGRLegacyQueueVCHooks
%hook _TtC14Queue_ViewImpl19QueueViewController
- (void)viewDidLoad {
    %orig;
    if (!canRedirectLegacyQueue()) return;
    UIViewController *vc = (UIViewController *)self;
    UIViewController *root = legacyQueueModalRoot(vc);
    if (root.presentingViewController || root.isBeingPresented) {
        redirectPresentedLegacyQueueVC(vc);
    }
}
- (void)viewWillAppear:(BOOL)animated {
    %orig;
    if (!canRedirectLegacyQueue()) return;
    UIViewController *vc = (UIViewController *)self;
    UIViewController *root = legacyQueueModalRoot(vc);
    hideLegacyQueueModalRoot(root, YES);
    if (!root.isBeingPresented || root.transitionCoordinator) {
        redirectPresentedLegacyQueueVC(vc);
        return;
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
    if (!canRedirectLegacyQueue()) return;
    redirectPresentedLegacyQueueVC((UIViewController *)self);
}
%end
%end

%ctor {
    if (!SGRedesignedUI()) return;
    %init;
    if (objc_getClass("_TtC14Queue_ViewImpl19QueueViewController")) { %init(SGRLegacyQueueVCHooks); }
    Class linkDispatcher = objc_getClass("SPTLinkDispatcherImplementation");
    if ([linkDispatcher instancesRespondToSelector:NSSelectorFromString(@"navigateToURI:options:interactionID:")]) {
        %init(SGRLegacyQueueInteractionIDHook);
    }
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
    // A new text size moves the title's unit once more after its own pass, and a move alone lays nothing out.
    [NSNotificationCenter.defaultCenter addObserverForName:UIContentSizeCategoryDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!sg_open) return;
            [sg_host layoutIfNeeded];
            replace();
        });
    }];
    // VoiceOver and Switch Control keep the controls up: turned on, either brings them back.
    for (NSNotificationName name in @[UIAccessibilityVoiceOverStatusDidChangeNotification, UIAccessibilitySwitchControlStatusDidChangeNotification]) {
        [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
            onMain(^{
                setAlone(NO, YES);
                restartRest();
            });
        }];
    }
    [NSNotificationCenter.defaultCenter addObserverForName:SGRNowPlayingArtworkDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        onMain(^{
            if (!sg_open) return;
            UIImage *art = thumbPicture(smallCover());
            if (!art) return;
            SGRPlayerLyricsOverlay *overlay = objc_getAssociatedObject(sg_host, &kOverlayKey);
            overlay.cover.image = art;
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
