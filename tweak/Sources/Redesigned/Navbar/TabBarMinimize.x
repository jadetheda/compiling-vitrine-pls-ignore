// What minimizes the glass bar and what brings it back (TabBar.x draws it): a page scrolled down by a
// finger or the fling after it, and scrolled back up or to its top (MinimizeStep.h; the capsule bar of iOS < 26 only at the top,
// unless SGRKeyNavbarExpandOnScrollUp is on). After the bar changes some
// other way (a tap on its circle, a tab, the player), only a new touch minimizes it again: the fling still
// running would otherwise undo the tap at once; another tab (TabBar.x);
// and presenting or dismissing the full screen player, which preserves the minimized
// sandwiched bar state matching Apple Music until the underlying page is scrolled.
//
// Only a page's own scroll views count: those inside Spotify's tab bar container. The player and the now
// playing bar are outside it, and a shelf scrolling sideways has nothing to scroll down.
#import "Core/SGCore.h"
#import "Navbar.h"
#import "MinimizeStep.h"

typedef BOOL (*SGRTabBoolBridgeIMP)(id, SEL);
typedef void (*SGRTabSquishBridgeIMP)(id, SEL, CGFloat, BOOL);

static BOOL barIsTransitioning(void) {
    static SGRTabBoolBridgeIMP fn;
    static Class cls;
    static SEL sel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"SGRTabBarMotionBridge");
        sel = NSSelectorFromString(@"isTransitioning");
        if (cls && [cls respondsToSelector:sel]) fn = (SGRTabBoolBridgeIMP)[cls methodForSelector:sel];
    });
    return fn ? fn(cls, sel) : NO;
}

static BOOL barMinimizedTarget(void) {
    static SGRTabBoolBridgeIMP fn;
    static Class cls;
    static SEL sel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"SGRTabBarMotionBridge");
        sel = NSSelectorFromString(@"minimizedTarget");
        if (cls && [cls respondsToSelector:sel]) fn = (SGRTabBoolBridgeIMP)[cls methodForSelector:sel];
    });
    return fn ? fn(cls, sel) : SGRTabBarMinimized();
}

static void barSetScrollSquish(CGFloat progress, BOOL animated) {
    static SGRTabSquishBridgeIMP fn;
    static Class cls;
    static SEL sel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cls = NSClassFromString(@"SGRTabBarMotionBridge");
        sel = NSSelectorFromString(@"setScrollSquish:animated:");
        if (cls && [cls respondsToSelector:sel]) fn = (SGRTabSquishBridgeIMP)[cls methodForSelector:sel];
    });
    if (fn) fn(cls, sel, progress, animated);
}

static Class sg_containerClass;
static __weak UIScrollView *sg_page, *sg_other;
static SGRMinimizeTrack sg_track;
static BOOL sg_waitForTouch;
// Set while the bar answers a scroll. Whatever that change does to a page's offset (its inset moving, a layout
// pass) comes back through -setContentOffset: and is not a scroll of the user's: answered, it could turn the bar
// straight back and round again inside the one call, which is a hang.
static BOOL sg_answering;
static void attachPanWatcher(UIScrollView *scrollView);

static BOOL inContainer(UIView *view) {
    for (UIResponder *r = view.nextResponder; r; r = r.nextResponder) if ([r isKindOfClass:sg_containerClass]) return YES;
    return NO;
}

static void scrolled(UIScrollView *scrollView, CGFloat before) {
    if (barIsTransitioning()) return;
    if (!scrollView.isTracking && !scrollView.isDecelerating) {
        // The capsule bar only comes back at the top of the page, and a scroll to the top that no finger made (a tap
        // on the status bar, Home tapped again) gets there too. That is a page that was off its top and now is on it:
        // any scroll view of the container laid out again at its own top (a shelf, a page of another tab) is not.
        if (!SGRTabBarMinimized() || !SGRLegacyTabBarOn()) return;
        UIEdgeInsets inset = scrollView.adjustedContentInset;
        CGFloat top = -inset.top, bottom = scrollView.contentSize.height + inset.bottom - scrollView.bounds.size.height;
        if (before > top + 1 && scrollView.contentOffset.y <= top + 1 && bottom - top >= kSGRMinimizeRange && inContainer(scrollView)) {
            sg_answering = YES;
            SGRSetTabBarMinimized(NO, YES);
            sg_answering = NO;
        }
        return;
    }
    if (scrollView == sg_other) return;
    CGFloat offset = scrollView.contentOffset.y;
    BOOL currentMinimized = barMinimizedTarget();
    if (scrollView != sg_page) {
        if (!inContainer(scrollView)) {
            sg_other = scrollView;
            return;
        }
        sg_page = scrollView;
        sg_track = (SGRMinimizeTrack){offset, currentMinimized};
        attachPanWatcher(scrollView);
    }
    // The bar changed some other way (a tab, the player): the scroll counts from here.
    if (sg_track.minimized != currentMinimized) {
        sg_track = (SGRMinimizeTrack){offset, currentMinimized};
        sg_waitForTouch = YES;
    }
    if (scrollView.isTracking) sg_waitForTouch = NO;
    UIEdgeInsets inset = scrollView.adjustedContentInset;
    CGFloat top = -inset.top, bottom = scrollView.contentSize.height + inset.bottom - scrollView.bounds.size.height;
    BOOL allowMinimize = SGEnabled(SGRKeyNavbarMinimize) && !sg_waitForTouch;
    BOOL expandsOnUp = !SGRLegacyTabBarOn() || SGHidden(SGRKeyNavbarExpandOnScrollUp);
    CGFloat progress = (allowMinimize && !SGRLegacyTabBarOn() && scrollView.isTracking) ? SGRMinimizeProgress(&sg_track, offset, top, bottom) : 0;
    BOOL minimized = SGRMinimizeStepEx(&sg_track, offset, top, bottom, expandsOnUp);
    if (minimized == currentMinimized || (minimized && !allowMinimize)) {
        if (minimized && !allowMinimize) sg_track.minimized = currentMinimized;
        sg_answering = YES;
        barSetScrollSquish(minimized ? 0 : progress, !scrollView.isTracking);
        sg_answering = NO;
        return;
    }
    // While the mini player is held with one finger, a second finger can
    // scroll the page. An animation inherited from the held interaction can
    // retain the tab bar's old snapshot until that first finger lifts. Move
    // the fallback bar and its mini player *now*, independently of the held
    // interaction, rather than exposing a suddenly changed bar on release.
    BOOL interactiveHold = SGRLegacyTabBarOn() && SGRLegacyNowPlayingHeld();
    sg_answering = YES;
    SGRSetTabBarMinimized(minimized, !interactiveHold);
    sg_answering = NO;
}

static void releaseSquishIfIdle(UIScrollView *scrollView) {
    if (!scrollView || scrollView != sg_page || SGRLegacyTabBarOn()) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sg_page == scrollView && !sg_page.isTracking && !barIsTransitioning() && !barMinimizedTarget()) {
            if (!sg_page.isDecelerating) sg_track.turn = sg_page.contentOffset.y;
            barSetScrollSquish(0, YES);
        }
    });
}

@interface SGRScrollPanWatcher : NSObject
@property (nonatomic, weak) UIScrollView *scrollView;
- (void)panChanged:(UIPanGestureRecognizer *)pan;
@end

@implementation SGRScrollPanWatcher
- (void)panChanged:(UIPanGestureRecognizer *)pan {
    UIGestureRecognizerState state = pan.state;
    if (state == UIGestureRecognizerStateEnded ||
        state == UIGestureRecognizerStateCancelled ||
        state == UIGestureRecognizerStateFailed) {
        releaseSquishIfIdle(self.scrollView);
    }
}
@end

static char kPanWatcherKey;
static void attachPanWatcher(UIScrollView *scrollView) {
    UIPanGestureRecognizer *pan = scrollView.panGestureRecognizer;
    if (!pan || objc_getAssociatedObject(pan, &kPanWatcherKey)) return;
    SGRScrollPanWatcher *watcher = [SGRScrollPanWatcher new];
    watcher.scrollView = scrollView;
    [pan addTarget:watcher action:@selector(panChanged:)];
    objc_setAssociatedObject(pan, &kPanWatcherKey, watcher, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

%hook UIScrollView
- (void)setContentOffset:(CGPoint)offset {
    CGFloat before = self.contentOffset.y;
    %orig;
    if (!sg_answering && !barIsTransitioning()) scrolled(self, before);
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    %orig;
    if (self == sg_page) releaseSquishIfIdle((UIScrollView *)self);
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    %orig;
    if (self == sg_page) releaseSquishIfIdle((UIScrollView *)self);
}
%end

%ctor {
    if (!SGRedesignedUI()) return;
    sg_containerClass = NSClassFromString(@"_TtC23NavigationUI_TabBarImpl19TabBarContainerImpl");
    if (!sg_containerClass) return;
    %init;
}
