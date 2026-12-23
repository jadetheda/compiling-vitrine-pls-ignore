// Apple Music style inline queue view for the redesigned player.
// Displays an independent chronological History log, currently playing mini-card,
// and full upcoming context/queue tracks ("Continue Playing") with the 4-pill
// playback mode bar, scrollY = 0 detent, swipe-to-delete, drag-to-reorder,
// and long-press context menus.

#import <UIKit/UIKit.h>
#import "Headers/SPTPlayer.h"
#import "Shared/Player/PlayerState.h"

@interface SGRQueueView : UIView <SGPlayerStateObserver>

// Starts the persistent session tracker (chronological history + full spclient context track resolver).
+ (void)startSessionIfNeeded;

// Reloads upcoming tracks, history, and playback controls from current player/session state.
- (void)reloadTracks;

// Updates the queue with a fresh state report.
- (void)updateWithState:(SPTPlayerState *)state;

// Prepares the queue right before an open transition: docks scrollY = 0 with History hidden above
// the top clip plane and ensures track rows & layout are warm with zero blank frame.
- (void)prepareForOpenTransition;

// Hides the inline Now Playing thumbnail while the shared-element cover transition is in flight.
- (void)setTransitionArtworkHidden:(BOOL)hidden;

// Returns the Now Playing card's visible thumbnail rect in `targetView` coordinates (for open/close morphs).
- (BOOL)isNowPlayingArtworkFullyVisible;
- (CGRect)visibleNowPlayingArtworkFrameInView:(UIView *)targetView;

// Vertical slide + opacity applied to the queue header & list during the open/close spring transition.
- (void)setContentSlideOffset:(CGFloat)offsetY opacity:(CGFloat)opacity;
- (void)setHeaderOpacity:(CGFloat)headerOpacity;
- (void)setListSlideOffset:(CGFloat)listOffsetY;
- (void)setListOpacity:(CGFloat)listOpacity;

// Horizontal left/right margin in Portrait mode (derived from the Now Playing header leading edge).
@property (nonatomic, assign) CGFloat portraitSideMargin;
// Configures the queue view for the right-hand column of the full-screen Landscape Queue layout.
@property (nonatomic, assign) BOOL landscapeMode;
// YES while Portrait Queue is sharing the live player header (overlay.thumb + InformationElementsUnit).
@property (nonatomic, readonly) BOOL usingLivePlayerHeader;
// Re-evaluates whether the live player header is active and syncs overlay.thumb/InformationElementsUnit visibility.
- (void)syncLivePlayerHeaderMode;
// Whether Continue Playing visibly displays the playing album/playlist context ("From ...") in the viewport.
- (BOOL)isContextSubtitleVisibleInContinuePlaying;

// Reads or restores the vertical scroll offset (e.g. when rotating between Portrait and Landscape).
@property (nonatomic, assign) CGFloat currentScrollOffset;

@end

// Intercepts plain Next at end-of-context when AutoPlay is on and Spotify's core queue has no
// playable track yet, queuing the ready AutoPlay batch and skipping once queued instead of
// letting Spotify end playback and minimize the player.
BOOL SGRQueueInterceptSkipToNextForAutoplay(id<SPTPlayer> player);
BOOL SGRQueueHasPlayableAutoplayNext(void);
BOOL SGRQueueIsEndOfQueueOnlyReasons(id reasons);
BOOL SGRQueuePrepareNextAutoplayItemForImmediateSkip(id<SPTPlayer> player);

