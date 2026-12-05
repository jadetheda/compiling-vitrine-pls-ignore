// Player redesign: a volume slider under the controls, as the Music app has. The row draws its own pill: it grows while
// held, its glyphs move out, a drag anywhere on the row moves the volume by the finger's travel, and VoiceOver steps it.
// Under it sits a hidden MPVolumeView whose slider the row reads and moves for this iPhone's volume; while a Connect
// device with volume support plays and Vitrine is foregrounded, the row and system volume follow Spotify's Connect
// volume instead (so Control Center and the system HUD slider control Connect even when the player is minimized), and
// the phone's saved volume is restored on background/lock, route change, or disconnect. No route button: the footer's
// Connect glyph is the route.
//
// It sits in Spotify's bottom stack, outside its arranged views, between the controls and the footer row, so the
// lyrics fade it with the rest of the stack (PlayerLyrics.x) and its touches stay inside the stack. The footer's
// lowerRow (PlayerFooter.x) places it after the moves, and keeps the controls where Spotify put them to make the room.
// The stack's own layout runs that pass again (SGRObserveLayout): the stack moves its arranged views around with no pass
// of the footer (the lyrics, a track whose title wraps, a row that comes or goes), and the row stayed where the stack
// once had them, over the controls (continuous/1.txt: the row at 188 of a stack whose controls end at 212).

#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <stdlib.h>
#import "Core/SGCore.h"
#import "Redesigned/Kit/SGRKit.h"
#import "Player.h"

// The row's height (the touch area) and the glyphs' point size and gap to the track.
static const CGFloat kRowHeight = 32, kGlyphSize = 13, kGlyphGap = 10;
// Half the footer glyphs' height: the row stops this far above their middle.
static const CGFloat kGlyphsHalf = 14;
// The track's height at rest and held, how far it grows past each end, how far the glyphs move out and by how much they
// scale (each clamped to the room the row has on that side). Music's own held numbers are 18, 7, 9 and 1.08.
static const CGFloat kTrackRest = 7, kTrackHeld = 12, kStretch = 5, kGlyphShift = 6, kGlyphHeldScale = 1.02;
// White's opacity: the fill at rest and held, the empty part, the glyphs at rest (held they are full white).
static const CGFloat kFillRest = 0.65, kFillHeld = 1, kEmpty = 0.24, kGlyphRest = 0.68;

static NSString *const kSavedVolumeKey = @"SGRConnectSavedSystemVolume";
static NSString *const kSavedRouteKey = @"SGRConnectSavedSystemRoute";
static NSString *const kSavedMirrorKey = @"SGRConnectSavedMirroredVolume";
static NSString *const kSavedTimestampKey = @"SGRConnectSavedTimestamp";
static const NSTimeInterval kSavedRecoveryMaxAge = 300.0;

static char kSessionContext;
static atomic_bool s_connectActive;

@protocol SGRConnectEntity <NSObject>
- (BOOL)isSelf;
- (BOOL)isVolumeSupported;
- (NSString *)connectStateIdentifier;
- (NSString *)localIdentifier;
@end

@protocol SGRConnectAggregator <NSObject>
- (id)activeConnectEntity;
- (BOOL)isPlayingRemotely;
@end

@protocol SGRConnectVolume <NSObject>
- (double)connectVolume;
- (void)add:(id)observer;
- (void)setVolume:(double)volume reason:(NSString *)reason;
@optional
- (void)remove:(id)observer;
@end

@class SGRVolumeRow;

static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static UIWindow *activeWindow(void) {
    UIWindow *best = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.windowLevel != UIWindowLevelNormal) continue;
            if (!best || window.isKeyWindow) best = window;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return best ?: UIApplication.sharedApplication.keyWindow ?: UIApplication.sharedApplication.windows.firstObject;
#pragma clang diagnostic pop
}

static NSString *currentOutputRouteKey(void) {
    AVAudioSessionRouteDescription *route = AVAudioSession.sharedInstance.currentRoute;
    AVAudioSessionPortDescription *outPort = route.outputs.firstObject;
    if (!outPort) return @"";
    return [NSString stringWithFormat:@"%@|%@", outPort.portType ?: @"", outPort.UID ?: @""];
}

static BOOL isAppBackgrounded(void) {
    return UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
}

@interface SGRVolumeRow : UIControl
// The footer row it was last placed against, for the stack's layout. Weak: the stack owns it.
@property (nonatomic, weak) UIView *footer;
@property (nonatomic, readonly, getter=isHeld) BOOL held;
- (UISlider *)systemSlider;
- (UISlider *)liveSystemSliderInWindow:(UIWindow *)window;
- (void)systemSliderSet;
- (void)connectVolumeChanged:(CGFloat)value;
- (void)connectEntityChanged;
- (void)refreshFromSystem;
- (void)refreshTo:(CGFloat)system;
- (void)setValue:(CGFloat)value fromUser:(BOOL)fromUser;
@end

// Coordinates Spotify's Connect volume service, foreground system HUD / Control Center slider mirroring,
// local AVAudioSession KVO, background/route restoration, and all live SGRVolumeRow instances.
@interface SGRConnectVolumeController : NSObject
+ (instancetype)shared;
- (id<SGRConnectEntity>)activeEntity;
- (BOOL)readVolume:(CGFloat *)out;
- (BOOL)isPushPendingOrRecent;
- (void)pushVolume:(CGFloat)target;
- (void)setSystemVolumeTo:(CGFloat)volume forConnectMirror:(BOOL)forConnectMirror;
- (void)scheduleSettle;
- (void)registerRow:(SGRVolumeRow *)row;
- (void)bindVolume:(id)volume;
- (void)bindAggregator:(id)aggregator;
- (void)entityChanged:(id)entity aggregator:(id)aggregator;
- (BOOL)isConnectActive;
@end

@implementation SGRConnectVolumeController {
    __weak id<SGRConnectVolume> _volume;
    __weak id<SGRConnectAggregator> _aggregator;
    __weak id<SGRConnectEntity> _entity;
    BOOL _explicitNilEntity;
    NSString *_deviceKey;

    CGFloat _cachedVolume;
    CGFloat _lastReportedVolume;
    CFTimeInterval _lastReportTime;
    BOOL _hasConnectPropertyData;
    BOOL _usesRemoteSession;

    BOOL _wasBackgrounded;
    BOOL _didSyncSystemForConnect;
    CGFloat _savedLocalVolume;
    NSString *_savedLocalRouteKey;
    CGFloat _lastPersistedMirror;
    CGFloat _pendingRecoveredMirror;
    NSTimeInterval _lastPersistedTimestamp;

    CGFloat _priorSystemVolume;
    CFTimeInterval _priorSystemVolumeTime;
    CFTimeInterval _lastScrubTime;
    CFTimeInterval _lastRouteChange;
    CGFloat _expectedSystemVolume;
    CGFloat _prevExpectedSystemVolume;
    CFTimeInterval _lastSystemVolumeSet;

    CFTimeInterval _lastPushTime;
    CFTimeInterval _lastSentTime;
    CGFloat _pendingTarget;
    BOOL _pushScheduled;
    NSUInteger _pushGen;
    NSUInteger _settleGen;
    NSUInteger _syncDetachGen;

    MPVolumeView *_syncVolumeView;
    UISlider *_syncSlider;
    NSHashTable<SGRVolumeRow *> *_rows;
}

+ (void)initialize {
    if (self != SGRConnectVolumeController.class) return;
    Protocol *protocol = objc_getProtocol("SPTConnectVolumeObserver");
    if (protocol) class_addProtocol(self, protocol);
}

+ (instancetype)shared {
    static SGRConnectVolumeController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [SGRConnectVolumeController new]; });
    return controller;
}

- (instancetype)init {
    if (!(self = [super init])) return nil;
    _cachedVolume = -1;
    _lastReportedVolume = -1;
    _savedLocalVolume = -1;
    _lastPersistedMirror = -1;
    _pendingRecoveredMirror = -1;
    _expectedSystemVolume = -1;
    _prevExpectedSystemVolume = -1;
    _pendingTarget = -1;
    _priorSystemVolume = AVAudioSession.sharedInstance.outputVolume;
    _priorSystemVolumeTime = CACurrentMediaTime();
    _rows = [NSHashTable weakObjectsHashTable];
    [AVAudioSession.sharedInstance addObserver:self forKeyPath:@"outputVolume"
                                       options:NSKeyValueObservingOptionNew
                                       context:&kSessionContext];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(appWillResignActive)
               name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidEnterBackground)
               name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive)
               name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appWillTerminate)
               name:UIApplicationWillTerminateNotification object:nil];
    [nc addObserver:self selector:@selector(routeChanged:)
               name:AVAudioSessionRouteChangeNotification object:nil];

    // Load any pre-Connect saved phone volume immediately so an early Connect bind cannot overwrite it
    // with the crashed mirrored volume before recovery runs.
    [self preloadInterruptedSavedVolumeIfNeeded];
    if (_pendingRecoveredMirror >= 0) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf recoverInterruptedSavedVolumeIfNeeded];
        });
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [AVAudioSession.sharedInstance removeObserver:self forKeyPath:@"outputVolume" context:&kSessionContext];
    if (_syncVolumeView.superview) [_syncVolumeView removeFromSuperview];
}

- (void)registerRow:(SGRVolumeRow *)row {
    if (row) [_rows addObject:row];
}

- (void)clearSavedDefaults {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults removeObjectForKey:kSavedVolumeKey];
    [defaults removeObjectForKey:kSavedRouteKey];
    [defaults removeObjectForKey:kSavedMirrorKey];
    [defaults removeObjectForKey:kSavedTimestampKey];
}

- (void)clearSavedLocalVolume {
    _savedLocalVolume = -1;
    _savedLocalRouteKey = nil;
    _didSyncSystemForConnect = NO;
    _lastPersistedMirror = -1;
    _pendingRecoveredMirror = -1;
    _lastPersistedTimestamp = 0;
    [self clearSavedDefaults];
}

- (void)clearExpectedSystemVolume {
    _expectedSystemVolume = -1;
    _prevExpectedSystemVolume = -1;
    _lastSystemVolumeSet = 0;
}

- (void)preloadInterruptedSavedVolumeIfNeeded {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSNumber *savedNum = [defaults objectForKey:kSavedVolumeKey];
    NSString *savedRoute = [defaults stringForKey:kSavedRouteKey];
    NSNumber *mirroredNum = [defaults objectForKey:kSavedMirrorKey];
    NSNumber *tsNum = [defaults objectForKey:kSavedTimestampKey];
    if (!savedNum || !mirroredNum || !tsNum ||
        !isfinite(savedNum.floatValue) || !isfinite(mirroredNum.floatValue) || !isfinite(tsNum.doubleValue)) {
        [self clearSavedDefaults];
        return;
    }
    NSTimeInterval age = NSDate.date.timeIntervalSince1970 - tsNum.doubleValue;
    if (age < 0 || age > kSavedRecoveryMaxAge) {
        [self clearSavedDefaults];
        return;
    }
    CGFloat savedVol = MIN(1, MAX(0, savedNum.floatValue));
    CGFloat mirroredVol = MIN(1, MAX(0, mirroredNum.floatValue));
    NSString *nowRoute = currentOutputRouteKey();
    CGFloat sysNow = AVAudioSession.sharedInstance.outputVolume;
    BOOL sameRoute = (!savedRoute.length || !nowRoute.length || [savedRoute isEqualToString:nowRoute]);
    BOOL undisturbed = (fabs(sysNow - mirroredVol) <= 0.04);
    if (!sameRoute || !undisturbed) {
        [self clearSavedDefaults];
        return;
    }
    _savedLocalVolume = savedVol;
    _savedLocalRouteKey = [savedRoute copy];
    _didSyncSystemForConnect = YES;
    _lastPersistedMirror = mirroredVol;
    _pendingRecoveredMirror = mirroredVol;
    _lastPersistedTimestamp = tsNum.doubleValue;
}

- (void)recoverInterruptedSavedVolumeIfNeeded {
    CGFloat mirroredVol = _pendingRecoveredMirror;
    _pendingRecoveredMirror = -1;
    if (mirroredVol < 0 || !_didSyncSystemForConnect || _savedLocalVolume < 0) return;
    if ([self activeEntity]) {
        // Connect is already active again at launch: keep the pre-Connect saved phone volume intact.
        return;
    }
    NSTimeInterval age = NSDate.date.timeIntervalSince1970 - _lastPersistedTimestamp;
    BOOL fresh = (_lastPersistedTimestamp > 0 && age >= 0 && age <= kSavedRecoveryMaxAge);
    NSString *nowRoute = currentOutputRouteKey();
    CGFloat sysNow = AVAudioSession.sharedInstance.outputVolume;
    BOOL sameRoute = (!_savedLocalRouteKey.length || !nowRoute.length || [_savedLocalRouteKey isEqualToString:nowRoute]);
    BOOL undisturbed = (fabs(sysNow - mirroredVol) <= 0.04);
    if (fresh && sameRoute && undisturbed) {
        [self restoreSavedLocalVolume];
    } else {
        [self clearSavedLocalVolume];
    }
}

- (void)snapshotLocalVolumeWithBaseline:(CGFloat)baseline mirrored:(CGFloat)mirrored {
    if (_wasBackgrounded || isAppBackgrounded()) return;
    CGFloat clampedMirror = isfinite(mirrored) ? MIN(1, MAX(0, mirrored)) : -1;
    NSTimeInterval wallNow = NSDate.date.timeIntervalSince1970;
    if (_savedLocalVolume < 0) {
        CGFloat base = (baseline >= 0 && isfinite(baseline)) ? baseline : AVAudioSession.sharedInstance.outputVolume;
        _savedLocalVolume = MIN(1, MAX(0, base));
        _savedLocalRouteKey = [currentOutputRouteKey() copy];
        _didSyncSystemForConnect = YES;
        _lastPersistedTimestamp = wallNow;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [defaults setObject:@(_savedLocalVolume) forKey:kSavedVolumeKey];
        [defaults setObject:(_savedLocalRouteKey ?: @"") forKey:kSavedRouteKey];
        [defaults setObject:@(wallNow) forKey:kSavedTimestampKey];
        if (clampedMirror >= 0) {
            [defaults setObject:@(clampedMirror) forKey:kSavedMirrorKey];
            _lastPersistedMirror = clampedMirror;
        }
        return;
    }
    if (_didSyncSystemForConnect) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if (clampedMirror >= 0 && (_lastPersistedMirror < 0 || fabs(clampedMirror - _lastPersistedMirror) > 0.015)) {
            [defaults setObject:@(clampedMirror) forKey:kSavedMirrorKey];
            _lastPersistedMirror = clampedMirror;
        }
        if (_lastPersistedTimestamp == 0 || fabs(wallNow - _lastPersistedTimestamp) > 15.0) {
            [defaults setObject:@(wallNow) forKey:kSavedTimestampKey];
            _lastPersistedTimestamp = wallNow;
        }
    }
}

- (void)restoreSavedLocalVolume {
    CGFloat saved = _savedLocalVolume;
    NSString *savedRoute = _savedLocalRouteKey;
    BOOL didSync = _didSyncSystemForConnect;
    [self clearSavedLocalVolume];
    if (!didSync || saved < 0) return;
    NSString *nowRoute = currentOutputRouteKey();
    if (savedRoute.length && nowRoute.length && ![savedRoute isEqualToString:nowRoute]) return;
    if (fabs(AVAudioSession.sharedInstance.outputVolume - saved) > 0.01) {
        [self setSystemVolumeTo:saved forConnectMirror:NO];
    }
}

- (id<SGRConnectEntity>)activeEntity {
    if (!_volume || _explicitNilEntity) return nil;
    id<SGRConnectAggregator> aggregator = _aggregator;
    id<SGRConnectEntity> entity = _entity
        ?: ([aggregator respondsToSelector:@selector(activeConnectEntity)] ? [aggregator activeConnectEntity] : nil);
    if (!entity) return nil;
    if (![entity respondsToSelector:@selector(isSelf)] || [entity isSelf]) return nil;
    if (![aggregator respondsToSelector:@selector(isPlayingRemotely)] || ![aggregator isPlayingRemotely]) return nil;
    if (![entity respondsToSelector:@selector(isVolumeSupported)] || ![entity isVolumeSupported]) return nil;
    return entity;
}

- (NSString *)activeDeviceKey {
    id<SGRConnectEntity> entity = [self activeEntity];
    if (!entity) return nil;
    if ([entity respondsToSelector:@selector(connectStateIdentifier)]) {
        NSString *identifier = [entity connectStateIdentifier];
        if (identifier.length) return identifier;
    }
    if ([entity respondsToSelector:@selector(localIdentifier)]) {
        NSString *identifier = [entity localIdentifier];
        if (identifier.length) return identifier;
    }
    return [NSString stringWithFormat:@"%p", entity];
}

- (BOOL)isConnectActive {
    BOOL active = ([self activeEntity] != nil);
    BOOL previous = atomic_load_explicit(&s_connectActive, memory_order_relaxed);
    if (active != previous) {
        [self syncDevice];
        active = ([self activeEntity] != nil);
    }
    atomic_store_explicit(&s_connectActive, active, memory_order_relaxed);
    return active;
}

- (BOOL)isPushPendingOrRecent {
    return _pushScheduled || (_lastPushTime > 0 && (CACurrentMediaTime() - _lastPushTime) < 0.6);
}

- (NSInteger)connectStepCount {
    id<SGRConnectVolume> volume = _volume;
    SEL sel = @selector(maximumUIVolumeStepCount);
    if (!volume || ![volume respondsToSelector:sel]) return 0;
    Method method = class_getInstanceMethod(object_getClass(volume), sel);
    if (!method) return 0;
    char *ret = method_copyReturnType(method);
    if (!ret) return 0;
    char type = ret[0];
    free(ret);
    switch (type) {
        case 'q': return (NSInteger)((long long (*)(id, SEL))objc_msgSend)(volume, sel);
        case 'Q': {
            unsigned long long value = ((unsigned long long (*)(id, SEL))objc_msgSend)(volume, sel);
            return value > (unsigned long long)NSIntegerMax ? NSIntegerMax : (NSInteger)value;
        }
        case 'i': return (NSInteger)((int (*)(id, SEL))objc_msgSend)(volume, sel);
        case 'I': return (NSInteger)((unsigned int (*)(id, SEL))objc_msgSend)(volume, sel);
        case 'l': return (NSInteger)((long (*)(id, SEL))objc_msgSend)(volume, sel);
        case 'L': {
            unsigned long value = ((unsigned long (*)(id, SEL))objc_msgSend)(volume, sel);
            return value > (unsigned long)NSIntegerMax ? NSIntegerMax : (NSInteger)value;
        }
        case 'd': {
            double value = ((double (*)(id, SEL))objc_msgSend)(volume, sel);
            return isfinite(value) ? (NSInteger)llround(value) : 0;
        }
        case 'f': {
            float value = ((float (*)(id, SEL))objc_msgSend)(volume, sel);
            return isfinite(value) ? (NSInteger)llround(value) : 0;
        }
        default: return 0;
    }
}

- (BOOL)readVolume:(CGFloat *)out {
    if (![self activeEntity]) return NO;
    if (_cachedVolume >= 0) {
        *out = _cachedVolume;
        return YES;
    }
    if (_usesRemoteSession && _lastReportedVolume >= 0) {
        *out = _lastReportedVolume;
        return YES;
    }
    if (![_volume respondsToSelector:@selector(connectVolume)]) return NO;
    double value = [_volume connectVolume];
    if (!isfinite(value)) return NO;
    CGFloat clamped = MIN(1, MAX(0, (CGFloat)value));
    if (clamped > 0 || _hasConnectPropertyData) {
        if (clamped > 0) _hasConnectPropertyData = YES;
        *out = clamped;
        return YES;
    }
    return NO;
}

- (void)setSystemVolumeTo:(CGFloat)volume forConnectMirror:(BOOL)forConnectMirror {
    if (!isfinite(volume)) return;
    volume = MIN(1, MAX(0, volume));
    if (forConnectMirror) {
        if (_wasBackgrounded || isAppBackgrounded() || ![self activeEntity]) return;
        [self snapshotLocalVolumeWithBaseline:AVAudioSession.sharedInstance.outputVolume mirrored:volume];
    }
    UIWindow *window = activeWindow();
    if (!window) return;
    UISlider *liveSlider = nil;
    for (SGRVolumeRow *row in _rows.allObjects) {
        UISlider *candidate = [row liveSystemSliderInWindow:window];
        if (candidate) {
            liveSlider = candidate;
            break;
        }
    }
    UISlider *targetSlider = liveSlider;
    BOOL needsAttach = NO;
    if (!targetSlider) {
        if (!_syncVolumeView) {
            _syncVolumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-2000, -2000, 100, 100)];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            _syncVolumeView.showsRouteButton = NO;
#pragma clang diagnostic pop
            _syncVolumeView.userInteractionEnabled = NO;
            _syncVolumeView.accessibilityElementsHidden = YES;
            _syncVolumeView.alpha = 0.01;
        }
        needsAttach = (_syncVolumeView.superview != window);
        if (needsAttach) {
            _syncVolumeView.alpha = 0.01;
            [window addSubview:_syncVolumeView];
        }
        if (!_syncSlider || ![_syncVolumeView.subviews containsObject:_syncSlider]) {
            _syncSlider = nil;
            [_syncVolumeView setNeedsLayout];
            [_syncVolumeView layoutIfNeeded];
            for (UIView *view in _syncVolumeView.subviews) {
                if ([view isKindOfClass:UISlider.class]) {
                    _syncSlider = (UISlider *)view;
                    break;
                }
            }
        }
        if (!_syncSlider) {
            [_syncVolumeView removeFromSuperview];
            return;
        }
        targetSlider = _syncSlider;
    } else if (_syncVolumeView.superview) {
        [_syncVolumeView removeFromSuperview];
    }

    if (_expectedSystemVolume >= 0 && (CACurrentMediaTime() - _lastSystemVolumeSet) < 0.35 &&
        fabs(_expectedSystemVolume - volume) > 0.015) {
        _prevExpectedSystemVolume = _expectedSystemVolume;
    } else {
        _prevExpectedSystemVolume = -1;
    }
    _expectedSystemVolume = volume;
    _lastSystemVolumeSet = CACurrentMediaTime();
    if (forConnectMirror) _didSyncSystemForConnect = YES;

    [targetSlider setValue:volume animated:NO];
    [targetSlider sendActionsForControlEvents:UIControlEventValueChanged];

    NSUInteger gen = ++_syncDetachGen;
    if (needsAttach) {
        void (^retryColdSync)(void) = ^{
            if (gen != self->_syncDetachGen || self->_expectedSystemVolume < 0 ||
                fabs(self->_expectedSystemVolume - volume) > 0.001 ||
                !self->_syncVolumeView.superview || !self->_syncSlider) return;
            if (fabs(AVAudioSession.sharedInstance.outputVolume - volume) > 0.015) {
                self->_lastSystemVolumeSet = CACurrentMediaTime();
                [self->_syncSlider setValue:volume animated:NO];
                [self->_syncSlider sendActionsForControlEvents:UIControlEventValueChanged];
            }
        };
        dispatch_async(dispatch_get_main_queue(), retryColdSync);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), retryColdSync);
    }
    if (!liveSlider) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (gen != self->_syncDetachGen) return;
            if (self->_syncVolumeView.superview) [self->_syncVolumeView removeFromSuperview];
            if (![self activeEntity]) {
                self->_syncSlider = nil;
                self->_syncVolumeView = nil;
            }
        });
    }
}

- (void)reconcileSettledVolumeWithMaxDrift:(CGFloat)maxDrift {
    if (![self activeEntity] || _pushScheduled) return;
    for (SGRVolumeRow *row in _rows.allObjects) {
        if (row.isHeld) return;
    }
    CGFloat actual = -1;
    if (_lastReportTime >= _lastSentTime && _lastReportedVolume >= 0) {
        actual = _lastReportedVolume;
    } else if (!_usesRemoteSession && [_volume respondsToSelector:@selector(connectVolume)]) {
        double live = [_volume connectVolume];
        if (isfinite(live)) {
            CGFloat clamped = MIN(1, MAX(0, (CGFloat)live));
            if (clamped > 0 || _hasConnectPropertyData) actual = clamped;
        }
    }
    if (actual < 0) return;
    if (maxDrift >= 0 && _cachedVolume >= 0 && fabs(actual - _cachedVolume) > maxDrift) return;
    if (actual > 0) _hasConnectPropertyData = YES;
    _cachedVolume = actual;
    for (SGRVolumeRow *row in _rows.allObjects) [row connectVolumeChanged:actual];
    if (!_wasBackgrounded && !isAppBackgrounded() && fabs(AVAudioSession.sharedInstance.outputVolume - actual) > 0.04) {
        [self setSystemVolumeTo:actual forConnectMirror:YES];
    }
}

- (void)scheduleSettle {
    NSUInteger gen = ++_settleGen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.85 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self->_settleGen) return;
        CGFloat maxDrift = (self->_lastReportTime >= self->_lastSentTime) ? 0.10 : 0.08;
        [self reconcileSettledVolumeWithMaxDrift:maxDrift];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (gen != self->_settleGen) return;
        [self reconcileSettledVolumeWithMaxDrift:-1];
    });
}

- (void)pushVolume:(CGFloat)target {
    if (![self activeEntity] || ![_volume respondsToSelector:@selector(setVolume:reason:)]) return;
    target = MIN(1, MAX(0, target));
    _cachedVolume = target;
    _lastPushTime = CACurrentMediaTime();
    CFTimeInterval now = _lastPushTime;
    CFTimeInterval elapsed = now - _lastSentTime;
    const CFTimeInterval kThrottleInterval = 0.150;
    if (elapsed >= kThrottleInterval) {
        _lastSentTime = now;
        _pendingTarget = -1;
        [_volume setVolume:target reason:@"Vitrine"];
        if (fabs(AVAudioSession.sharedInstance.outputVolume - target) > 0.015) {
            [self setSystemVolumeTo:target forConnectMirror:YES];
        } else if (_didSyncSystemForConnect) {
            [self snapshotLocalVolumeWithBaseline:-1 mirrored:target];
        }
        [self scheduleSettle];
    } else {
        _pendingTarget = target;
        if (!_pushScheduled) {
            _pushScheduled = YES;
            NSUInteger pushGen = _pushGen;
            CFTimeInterval delay = MAX(0, kThrottleInterval - elapsed);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (pushGen != self->_pushGen) return;
                self->_pushScheduled = NO;
                if (self->_pendingTarget >= 0) {
                    CGFloat finalTarget = self->_pendingTarget;
                    self->_pendingTarget = -1;
                    self->_lastSentTime = CACurrentMediaTime();
                    self->_lastPushTime = self->_lastSentTime;
                    if ([self activeEntity] && [self->_volume respondsToSelector:@selector(setVolume:reason:)]) {
                        [self->_volume setVolume:finalTarget reason:@"Vitrine"];
                        if (fabs(AVAudioSession.sharedInstance.outputVolume - finalTarget) > 0.015) {
                            [self setSystemVolumeTo:finalTarget forConnectMirror:YES];
                        } else if (self->_didSyncSystemForConnect) {
                            [self snapshotLocalVolumeWithBaseline:-1 mirrored:finalTarget];
                        }
                        [self scheduleSettle];
                    }
                }
            });
        }
    }
}

- (void)applySystemVolume:(CGFloat)sysVolume at:(CFTimeInterval)now isControlCenterReturn:(BOOL)isControlCenterReturn {
    CGFloat prevSystemVolume = _priorSystemVolume;
    CGFloat delta = sysVolume - prevSystemVolume;
    CFTimeInterval timeSincePrior = now - _priorSystemVolumeTime;
    _priorSystemVolumeTime = now;
    _priorSystemVolume = sysVolume;
    if (_wasBackgrounded || isAppBackgrounded()) return;
    for (SGRVolumeRow *row in _rows.allObjects) {
        if (row.isHeld) return;
    }
    if ([self activeEntity]) {
        if (_lastRouteChange > 0 && (now - _lastRouteChange) < 0.4) return;
        BOOL edgeScrub = (timeSincePrior < 0.1) && (sysVolume <= 0.001 || sysVolume >= 0.999);
        if (fabs(delta) > 0.001 || edgeScrub || isControlCenterReturn) {
            CGFloat current;
            if (![self readVolume:&current]) current = sysVolume;
            // Single ~0.0625 steps from hardware volume buttons are handled natively by Spotify's
            // SystemVolumeChangedEventSource without double-sending; continuous HUD / Control Center scrubs
            // push the finger target directly.
            BOOL buttonStep = !isControlCenterReturn &&
                              ((fabs(fabs(delta) - 0.0625) <= 0.015) ||
                               (fabs(delta) > 0.001 && fabs(delta) <= 0.065 && (sysVolume <= 0.001 || sysVolume >= 0.999)));
            if (!buttonStep || edgeScrub) {
                _lastScrubTime = now;
            }
            BOOL scrubbing = !buttonStep || edgeScrub || (_lastScrubTime > 0 && (now - _lastScrubTime) < 0.25);
            if (!scrubbing) return;
            CGFloat target = MIN(1, MAX(0, sysVolume));
            [self snapshotLocalVolumeWithBaseline:prevSystemVolume mirrored:target];
            if (fabs(target - current) > 0.001) {
                [self pushVolume:target];
                for (SGRVolumeRow *row in _rows.allObjects) {
                    [row setValue:target fromUser:NO];
                }
            }
        }
        return;
    }
    for (SGRVolumeRow *row in _rows.allObjects) {
        [row refreshFromSystem];
    }
}

- (void)syncDevice {
    NSString *key = [self activeDeviceKey];
    BOOL wasConnect = (_deviceKey != nil);
    BOOL isConnect = (key != nil);
    BOOL same = (key == _deviceKey) || [key isEqualToString:_deviceKey];
    BOOL switched = !same;
    _deviceKey = [key copy];
    atomic_store_explicit(&s_connectActive, isConnect, memory_order_relaxed);
    if (switched) {
        _lastPushTime = 0;
        _lastSentTime = 0;
        _pendingTarget = -1;
        _pushScheduled = NO;
        _pushGen++;
        _settleGen++;
        _cachedVolume = -1;
        _lastReportedVolume = -1;
        _lastReportTime = 0;
        _hasConnectPropertyData = NO;
        _usesRemoteSession = NO;
        if (wasConnect && !isConnect) {
            [self restoreSavedLocalVolume];
        }
        CGFloat remote;
        if (isConnect && !_wasBackgrounded && !isAppBackgrounded() && [self readVolume:&remote]) {
            CGFloat sysNow = AVAudioSession.sharedInstance.outputVolume;
            [self snapshotLocalVolumeWithBaseline:sysNow mirrored:remote];
            if (fabs(sysNow - remote) > 0.015) {
                [self setSystemVolumeTo:remote forConnectMirror:YES];
            }
        }
    }
    for (SGRVolumeRow *row in _rows.allObjects) {
        if (switched) [row connectEntityChanged];
        else [row refreshFromSystem];
    }
}

- (void)bindVolume:(id)volume {
    if (!volume || volume == _volume) return;
    id<SGRConnectVolume> oldVolume = _volume;
    _volume = volume;
    if (oldVolume && [oldVolume respondsToSelector:@selector(remove:)]) {
        [oldVolume remove:self];
    }
    if ([volume respondsToSelector:@selector(add:)]) [volume add:self];
    [self syncDevice];
}

- (void)bindAggregator:(id)aggregator {
    if (!aggregator || aggregator == _aggregator) return;
    BOOL reset = (_aggregator != nil || _explicitNilEntity);
    _aggregator = aggregator;
    if (reset) {
        _entity = nil;
        _explicitNilEntity = NO;
    }
    [self syncDevice];
}

- (void)entityChanged:(id)entity aggregator:(id)aggregator {
    if (aggregator) _aggregator = aggregator;
    _entity = entity;
    _explicitNilEntity = (entity == nil);
    [self syncDevice];
}

#pragma mark - Notifications & KVO

- (void)appWillResignActive {
    onMain(^{
        if (self->_didSyncSystemForConnect && self->_savedLocalVolume >= 0 &&
            !self->_wasBackgrounded && !isAppBackgrounded()) {
            NSTimeInterval wallNow = NSDate.date.timeIntervalSince1970;
            [NSUserDefaults.standardUserDefaults setObject:@(wallNow) forKey:kSavedTimestampKey];
            self->_lastPersistedTimestamp = wallNow;
        }
    });
}

- (void)appWillTerminate {
    onMain(^{
        if (self->_didSyncSystemForConnect && self->_savedLocalVolume >= 0) {
            [self restoreSavedLocalVolume];
        }
    });
}

- (void)appDidEnterBackground {
    onMain(^{
        self->_wasBackgrounded = YES;
        // Restore pre-Connect phone volume on app switch, Home screen, or lock (with a brief background task
        // so MPVolumeSlider finishes committing before iOS suspends Spotify). Control Center only fires
        // WillResignActive, so system-slider Connect control stays intact while Control Center is open.
        if (self->_didSyncSystemForConnect && self->_savedLocalVolume >= 0) {
            UIApplication *app = UIApplication.sharedApplication;
            NSObject *lockToken = [NSObject new];
            __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
            void (^finishTask)(void) = ^{
                UIBackgroundTaskIdentifier toEnd = UIBackgroundTaskInvalid;
                @synchronized (lockToken) {
                    toEnd = bgTask;
                    bgTask = UIBackgroundTaskInvalid;
                }
                if (toEnd != UIBackgroundTaskInvalid) [app endBackgroundTask:toEnd];
            };
            @synchronized (lockToken) {
                bgTask = [app beginBackgroundTaskWithName:@"SGRRestoreSystemVolume" expirationHandler:finishTask];
            }
            [self restoreSavedLocalVolume];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), finishTask);
        }
    });
}

- (void)appDidBecomeActive {
    onMain(^{
        BOOL fromBackground = self->_wasBackgrounded;
        self->_wasBackgrounded = NO;
        CGFloat sysVolume = AVAudioSession.sharedInstance.outputVolume;
        CFTimeInterval now = CACurrentMediaTime();
        if (!fromBackground) {
            BOOL expectedMatch = self->_expectedSystemVolume >= 0 && (now - self->_lastSystemVolumeSet) < 0.35 &&
                                 (fabs(sysVolume - self->_expectedSystemVolume) <= 0.015 ||
                                  (self->_prevExpectedSystemVolume >= 0 && fabs(sysVolume - self->_prevExpectedSystemVolume) <= 0.015));
            [self clearExpectedSystemVolume];
            if (expectedMatch) {
                self->_priorSystemVolume = sysVolume;
                for (SGRVolumeRow *row in self->_rows.allObjects) [row refreshFromSystem];
            } else if (fabs(sysVolume - self->_priorSystemVolume) > 0.002) {
                [self applySystemVolume:sysVolume at:now isControlCenterReturn:YES];
            } else {
                for (SGRVolumeRow *row in self->_rows.allObjects) [row refreshFromSystem];
            }
            return;
        }
        [self clearExpectedSystemVolume];
        self->_priorSystemVolume = sysVolume;
        self->_priorSystemVolumeTime = now;
        if ([self activeEntity]) {
            BOOL noRecentPush = (self->_lastPushTime == 0 || (now - self->_lastPushTime) > 2.0);
            if (!self->_usesRemoteSession && !self->_pushScheduled && noRecentPush &&
                [self->_volume respondsToSelector:@selector(connectVolume)]) {
                double live = [self->_volume connectVolume];
                if (isfinite(live)) {
                    CGFloat clamped = MIN(1, MAX(0, (CGFloat)live));
                    if (clamped > 0) self->_hasConnectPropertyData = YES;
                    if (clamped > 0 || self->_hasConnectPropertyData) self->_cachedVolume = clamped;
                }
            }
            CGFloat remote;
            if ([self readVolume:&remote]) {
                [self snapshotLocalVolumeWithBaseline:sysVolume mirrored:remote];
                if (fabs(sysVolume - remote) > 0.015) {
                    [self setSystemVolumeTo:remote forConnectMirror:YES];
                }
            }
        }
        for (SGRVolumeRow *row in self->_rows.allObjects) [row refreshFromSystem];
    });
}

- (void)routeChanged:(NSNotification *)note {
    NSUInteger reason = [note.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    if (reason == AVAudioSessionRouteChangeReasonUnknown) return;
    onMain(^{
        self->_lastRouteChange = CACurrentMediaTime();
        self->_priorSystemVolume = AVAudioSession.sharedInstance.outputVolume;
        NSString *nowRoute = currentOutputRouteKey();
        if (self->_savedLocalRouteKey.length && nowRoute.length && ![nowRoute isEqualToString:self->_savedLocalRouteKey]) {
            // Never restore a speaker-saved volume onto headphones / a different audio route.
            [self clearSavedLocalVolume];
        }
    });
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != &kSessionContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    id newValue = change[NSKeyValueChangeNewKey];
    onMain(^{
        CGFloat sysVolume = [newValue isKindOfClass:NSNumber.class] ? ((NSNumber *)newValue).floatValue : AVAudioSession.sharedInstance.outputVolume;
        if (!isfinite(sysVolume)) return;
        CFTimeInterval now = CACurrentMediaTime();
        if (self->_expectedSystemVolume >= 0 && (now - self->_lastSystemVolumeSet) < 0.35) {
            if (fabs(sysVolume - self->_expectedSystemVolume) <= 0.015) {
                [self clearExpectedSystemVolume];
                self->_priorSystemVolume = sysVolume;
                if (![self activeEntity]) {
                    for (SGRVolumeRow *row in self->_rows.allObjects) [row refreshFromSystem];
                }
                return;
            }
            if (self->_prevExpectedSystemVolume >= 0 && fabs(sysVolume - self->_prevExpectedSystemVolume) <= 0.015) {
                self->_prevExpectedSystemVolume = -1;
                self->_priorSystemVolume = sysVolume;
                return;
            }
        }
        [self clearExpectedSystemVolume];
        [self applySystemVolume:sysVolume at:now isControlCenterReturn:NO];
    });
}

#pragma mark - SPTConnectVolumeObserver

- (void)handleConnectVolume:(double)value isRemoteSession:(BOOL)remoteSession {
    onMain(^{
        if (![self activeEntity] || !isfinite(value)) return;
        if (remoteSession) self->_usesRemoteSession = YES;
        else self->_hasConnectPropertyData = YES;
        CGFloat clamped = MIN(1, MAX(0, (CGFloat)value));
        self->_lastReportedVolume = clamped;
        self->_lastReportTime = CACurrentMediaTime();
        if (self->_pushScheduled) return;
        CFTimeInterval sincePush = (self->_lastPushTime > 0) ? (self->_lastReportTime - self->_lastPushTime) : 10.0;
        NSInteger steps = [self connectStepCount];
        CGFloat tolerance = (steps >= 2 && steps <= 100) ? MAX(0.025, 0.60 / (CGFloat)(steps - 1)) : 0.025;
        BOOL matchesPush = (self->_cachedVolume >= 0 && fabs(clamped - self->_cachedVolume) <= tolerance);
        if (sincePush < 2.0 && !matchesPush) return;
        self->_cachedVolume = clamped;
        BOOL anyHeld = NO;
        for (SGRVolumeRow *row in self->_rows.allObjects) {
            if (row.isHeld) anyHeld = YES;
            [row connectVolumeChanged:clamped];
        }
        if (!anyHeld && sincePush >= 2.0 && !self->_wasBackgrounded && !isAppBackgrounded()) {
            CGFloat sysNow = AVAudioSession.sharedInstance.outputVolume;
            [self snapshotLocalVolumeWithBaseline:sysNow mirrored:clamped];
            if (fabs(sysNow - clamped) > 0.015) {
                [self setSystemVolumeTo:clamped forConnectMirror:YES];
            }
        }
    });
}

- (void)connectVolumeDidChangeToValue:(double)value {
    [self handleConnectVolume:value isRemoteSession:NO];
}

- (void)remoteMediaSessionVolumeDidChangeToValue:(double)value {
    [self handleConnectVolume:value isRemoteSession:YES];
}

- (void)groupedDeviceVolumeDidChangeToValue:(double)value groupDeviceIdentifier:(NSString *)identifier {
    [self handleConnectVolume:value isRemoteSession:YES];
}

@end

static UIImageView *glyph(NSString *symbol) {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:kGlyphSize weight:UIImageSymbolWeightSemibold];
    UIImageView *view = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:configuration]];
    view.tintColor = UIColor.whiteColor;
    view.alpha = kGlyphRest;
    view.contentMode = UIViewContentModeCenter;
    view.isAccessibilityElement = NO;
    return view;
}

// MPVolumeView makes its slider when it lays out and may make another later, for example after a route change, so the
// row looks for it again after each of its layouts.
@interface SGRVolumeView : MPVolumeView
@end

@implementation SGRVolumeView

- (void)layoutSubviews {
    [super layoutSubviews];
    if ([self.superview isKindOfClass:SGRVolumeRow.class]) {
        [(SGRVolumeRow *)self.superview systemSlider];
    }
}

@end

@implementation SGRVolumeRow {
    MPVolumeView *_system;
    UISlider *_systemSlider;
    UIView *_track, *_fill;
    UIImageView *_quiet, *_loud;
    CGFloat _value, _startValue, _startX, _trackMin, _trackMax;
    BOOL _held, _dirtyDuringHold;
    CFTimeInterval _lastPush;
    NSUInteger _refreshGeneration;
    NSHashTable<UIGestureRecognizer *> *_suspended;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    [[SGRConnectVolumeController shared] registerRow:self];
    // Only plumbing: the slider inside moves the system's volume, nobody sees or touches the view.
    _system = [SGRVolumeView new];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    _system.showsRouteButton = NO;
#pragma clang diagnostic pop
    _system.alpha = 0.01;
    _system.userInteractionEnabled = NO;
    [self addSubview:_system];

    _track = [UIView new];
    _track.clipsToBounds = YES;
    _track.userInteractionEnabled = NO;
    _track.layer.cornerCurve = kCACornerCurveContinuous;
    _track.backgroundColor = [UIColor colorWithWhite:1 alpha:kEmpty];
    _fill = [UIView new];
    _fill.userInteractionEnabled = NO;
    [_track addSubview:_fill];
    [self addSubview:_track];

    _quiet = glyph(@"speaker.fill");
    _loud = glyph(@"speaker.wave.3.fill");
    [self addSubview:_quiet];
    [self addSubview:_loud];

    SGRConnectVolumeController *controller = [SGRConnectVolumeController shared];
    CGFloat initial = 0;
    if (![controller readVolume:&initial] && ![controller activeEntity]) {
        initial = AVAudioSession.sharedInstance.outputVolume;
    }
    _value = initial;

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(willResignActive)
                                               name:UIApplicationWillResignActiveNotification object:nil];

    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"Volume";
    self.accessibilityTraits = UIAccessibilityTraitAdjustable;
    return self;
}

- (void)dealloc {
    [self restoreAncestorGestures];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)willResignActive {
    if (self.tracking) [self cancelTrackingWithEvent:nil];
    else if (_held) [self setHeld:NO];
}

- (BOOL)isHeld {
    return _held;
}

- (UISlider *)systemSlider {
    UISlider *current = nil;
    for (UIView *view in _system.subviews) {
        if (![view isKindOfClass:UISlider.class]) continue;
        current = (UISlider *)view;
        break;
    }
    if (current == _systemSlider) return current;

    _systemSlider = current;
    // Hide the system slider's visible artwork.
    current.thumbTintColor = UIColor.clearColor;
    current.minimumTrackTintColor = UIColor.clearColor;
    current.maximumTrackTintColor = UIColor.clearColor;
    return current;
}

- (UISlider *)liveSystemSliderInWindow:(UIWindow *)window {
    if (!window || self.window != window || self.hidden || self.alpha < 0.01) return nil;
    for (UIView *view = self.superview; view && view != window; view = view.superview) {
        if (view.hidden || view.alpha < 0.01) return nil;
    }
    return [self systemSlider];
}

// The system has just set the slider: its value is the volume. Our own pushVolume sets it too, and refreshTo: skips
// that echo.
- (void)systemSliderSet {
    if ([[SGRConnectVolumeController shared] activeEntity]) return;
    UISlider *slider = [self systemSlider];
    if (slider) [self refreshTo:slider.value];
}

// The session's volume, not the slider's: a volume view made at launch holds 0 in its slider until it has asked the
// system, which it does with no setValue: the row then stood empty until touched (the session said 0.6, the slider 0).
- (void)refreshFromSystem {
    SGRConnectVolumeController *controller = [SGRConnectVolumeController shared];
    CGFloat current;
    if ([controller activeEntity]) {
        if ([controller readVolume:&current]) [self refreshTo:current];
        return;
    }
    [self refreshTo:AVAudioSession.sharedInstance.outputVolume];
}

- (void)refreshTo:(CGFloat)system {
    // Not while the finger is on it, nor just after it let go: the system or Connect device settles a moment later.
    if (_held || (_lastPush > 0 && CACurrentMediaTime() - _lastPush < 0.6) ||
        [[SGRConnectVolumeController shared] isPushPendingOrRecent]) return;
    if (fabs(system - _value) > 0.002) [self setValue:system fromUser:NO];
}

- (void)connectVolumeChanged:(CGFloat)value {
    if (![[SGRConnectVolumeController shared] activeEntity] || !isfinite(value)) return;
    [self refreshTo:MIN(1, MAX(0, value))];
}

- (void)connectEntityChanged {
    _lastPush = 0;
    _dirtyDuringHold = NO;
    _refreshGeneration++;
    if (self.tracking) [self cancelTrackingWithEvent:nil];
    else if (_held) [self setHeld:NO];
    [self refreshFromSystem];
}

// The KVO the system sends as it settles falls inside the guard above, so the row reads it once the guard has passed,
// from the slider it moved.
- (void)refreshAfterPush {
    NSUInteger gen = ++_refreshGeneration;
    __weak SGRVolumeRow *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.65 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        SGRVolumeRow *strongSelf = weakSelf;
        if (!strongSelf || gen != strongSelf->_refreshGeneration) return;
        if (![[SGRConnectVolumeController shared] activeEntity]) {
            [strongSelf systemSliderSet];
        }
    });
}

- (void)pushVolume {
    SGRConnectVolumeController *controller = [SGRConnectVolumeController shared];
    if ([controller activeEntity]) {
        _lastPush = CACurrentMediaTime();
        if (_held) _dirtyDuringHold = YES;
        [controller pushVolume:_value];
        return;
    }
    UISlider *slider = [self systemSlider];
    if (!slider) return;
    _lastPush = CACurrentMediaTime();
    if (_held) _dirtyDuringHold = YES;
    [slider setValue:_value animated:NO];
    [slider sendActionsForControlEvents:UIControlEventValueChanged];
    if (!_held) [self refreshAfterPush];
}

// The room the row has to either side inside its stack: what the held track and glyphs may grow into.
- (CGFloat)roomLeft { return MAX(0, CGRectGetMinX(self.frame)); }

- (CGFloat)roomRight {
    UIView *stack = self.superview;
    return stack ? MAX(0, stack.bounds.size.width - CGRectGetMaxX(self.frame)) : 0;
}

// The track's frame for the state it is in: it grows past both ends while held.
- (void)syncTrack {
    CGFloat height = _held ? kTrackHeld : kTrackRest;
    CGFloat left = _held ? MIN(kStretch, [self roomLeft]) : 0, right = _held ? MIN(kStretch, [self roomRight]) : 0;
    CGFloat scale = self.traitCollection.displayScale ?: 3;
    CGFloat top = round((CGRectGetMidY(self.bounds) - height / 2) * scale) / scale;
    _track.frame = CGRectMake(_trackMin - left, top, MAX(0, _trackMax - _trackMin) + left + right, height);
    _track.layer.cornerRadius = height / 2;
    [self syncFill];
}

// The fill is a plain rectangle the pill's clipping rounds, so its right edge stays straight, as in Music.
- (void)syncFill {
    CGSize size = _track.bounds.size;
    _fill.frame = CGRectMake(0, 0, size.width * _value, size.height);
}

- (void)syncStyle {
    _fill.backgroundColor = [UIColor colorWithWhite:1 alpha:_held ? kFillHeld : kFillRest];
    CGFloat scale = _held ? kGlyphHeldScale : 1;
    CGFloat left = _held ? MIN(kGlyphShift, [self roomLeft]) : 0, right = _held ? MIN(kGlyphShift, [self roomRight]) : 0;
    CGAffineTransform grown = CGAffineTransformMakeScale(scale, scale);
    _quiet.transform = CGAffineTransformConcat(grown, CGAffineTransformMakeTranslation(-left, 0));
    _loud.transform = CGAffineTransformConcat(grown, CGAffineTransformMakeTranslation(right, 0));
    _quiet.alpha = _loud.alpha = _held ? 1 : kGlyphRest;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    CGFloat side = kRowHeight, middle = CGRectGetMidY(bounds), glyphWidth = side / 2 + kGlyphSize / 2;
    _system.frame = CGRectMake(0, 0, MAX(140, bounds.size.width), side);
    [_system layoutIfNeeded];
    [self systemSlider];
    CGFloat loudMin = CGRectGetMaxX(bounds) - side / 2 - kGlyphSize;
    _quiet.bounds = CGRectMake(0, 0, glyphWidth, side);
    _loud.bounds = CGRectMake(0, 0, glyphWidth, side);
    _quiet.center = CGPointMake(glyphWidth / 2, middle);
    _loud.center = CGPointMake(loudMin + glyphWidth / 2, middle);
    _trackMin = glyphWidth + kGlyphGap;
    _trackMax = loudMin - kGlyphGap;
    [self syncTrack];
    [self syncStyle];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) {
        // A lock or a call can take the row off screen mid-drag, and then end or cancel tracking may not come.
        if (self.tracking) [self cancelTrackingWithEvent:nil];
        else [self setHeld:NO];
        return;
    }
    [self systemSlider];
    [self refreshFromSystem];
}

// Prevent the player from stealing volume swipe gesture.
- (void)suspendAncestorGestures {
    if (_suspended) return;
    _suspended = [NSHashTable weakObjectsHashTable];
    for (UIView *view = self.superview; view; view = view.superview) {
        for (UIGestureRecognizer *recognizer in view.gestureRecognizers) {
            BOOL pan = [recognizer isKindOfClass:UIPanGestureRecognizer.class];
            if (!pan || [recognizer isKindOfClass:UIScreenEdgePanGestureRecognizer.class] || !recognizer.enabled) continue;
            recognizer.enabled = NO;
            [_suspended addObject:recognizer];
        }
    }
}

- (void)restoreAncestorGestures {
    for (UIGestureRecognizer *recognizer in _suspended) recognizer.enabled = YES;
    _suspended = nil;
}

- (void)setValue:(CGFloat)value fromUser:(BOOL)fromUser {
    if (!isfinite(value)) return;
    value = MIN(1, MAX(0, value));
    BOOL changed = fabs(value - _value) > 0.0001;
    _value = value;
    // Ease any non-drag change (hardware buttons on local or Connect, remote updates, VoiceOver); drags track the finger.
    if (!_held && self.window) {
        UIViewAnimationOptions options = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction |
                                         UIViewAnimationOptionCurveEaseOut;
        [UIView animateWithDuration:0.15 delay:0 options:options animations:^{ [self syncFill]; } completion:nil];
    } else {
        [self syncFill];
    }
    if (fromUser && changed) [self pushVolume];
}

- (void)setHeld:(BOOL)held {
    if (_held == held) return;
    _held = held;
    if (held) {
        _dirtyDuringHold = NO;
        [self suspendAncestorGestures];
    } else {
        [self restoreAncestorGestures];
        if (_dirtyDuringHold) {
            _dirtyDuringHold = NO;
            SGRConnectVolumeController *controller = [SGRConnectVolumeController shared];
            if ([controller activeEntity]) [controller scheduleSettle];
            else [self refreshAfterPush];
        } else {
            [self refreshFromSystem];
        }
    }
    void (^apply)(void) = ^{ [self syncTrack]; [self syncStyle]; };
    UIViewAnimationOptions options = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;
    if (held) {
        [UIView animateWithDuration:0.32 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:options
                         animations:apply completion:nil];
    } else {
        [UIView animateWithDuration:0.16 delay:0 options:options | UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    }
}

- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    _startX = [touch locationInView:self].x;
    _startValue = _value;
    [self setHeld:YES];
    return YES;
}

// Relative to where the finger came down: the value moves by the finger's travel over the track's length.
- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!_held) return NO;
    CGFloat span = MAX(1, _trackMax - _trackMin);
    [self setValue:_startValue + ([touch locationInView:self].x - _startX) / span fromUser:YES];
    return YES;
}

- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event { [self setHeld:NO]; }
- (void)cancelTrackingWithEvent:(UIEvent *)event { [self setHeld:NO]; }

- (NSString *)accessibilityValue { return [NSString stringWithFormat:@"%d%%", (int)round(_value * 100)]; }
- (void)accessibilityIncrement { [self setValue:_value + 0.0625 fromUser:YES]; }
- (void)accessibilityDecrement { [self setValue:_value - 0.0625 fromUser:YES]; }

@end

void SGRPlayerConnectVolumeInit(void) {
    // Defer AVAudioSession/KVO setup off dyld %ctor until the main run loop starts.
    dispatch_async(dispatch_get_main_queue(), ^{
        [SGRConnectVolumeController shared];
    });
}

void SGRPlayerConnectVolumeProvided(id volume) {
    if (!volume) return;
    onMain(^{
        [[SGRConnectVolumeController shared] bindVolume:volume];
    });
}

void SGRPlayerConnectAggregatorProvided(id aggregator) {
    if (!aggregator) return;
    onMain(^{
        [[SGRConnectVolumeController shared] bindAggregator:aggregator];
    });
}

void SGRPlayerConnectEntityChanged(id aggregator, id entity) {
    onMain(^{
        [[SGRConnectVolumeController shared] entityChanged:entity aggregator:aggregator];
    });
}

BOOL SGRPlayerConnectVolumeActive(void) {
    if (!NSThread.isMainThread) {
        return atomic_load_explicit(&s_connectActive, memory_order_relaxed);
    }
    return [[SGRConnectVolumeController shared] isConnectActive];
}

static char kVolumeKey, kPlayKey, kSettleKey;
// Passes the footer's layout is asked for again while the row's place keeps changing, at most.
static const NSUInteger kSettlePasses = 6;

// Read at launch, as the player's other switches are: the footer asks on every layout pass.
BOOL SGRPlayerVolumeOn(void) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ on = SGEnabled(SGRKeyPlayerVolume); });
    return on;
}

// The footer lays out before Spotify's bottom stack has arranged its views the first time the player opens (the
// controls then stand near the stack's top), and nothing lays the footer out again once the stack has: the row was
// placed against the controls' old place and stayed there, over their buttons. A row that moved asks the footer's
// layout once more on the next turn of the run loop, which finds the settled places; one that did not move ends it.
static void settle(UIView *stack, UIView *row, BOOL moved, CGRect frame) {
    NSUInteger passes = [objc_getAssociatedObject(stack, &kSettleKey) unsignedIntegerValue];
    if (!moved) {
        if (passes) objc_setAssociatedObject(stack, &kSettleKey, @0, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (passes >= kSettlePasses) return;
    objc_setAssociatedObject(stack, &kSettleKey, @(passes + 1), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (passes > 0) SGLog(@"redesign player: volume row placed again at %.0f (pass %lu)", frame.origin.y, (unsigned long)passes + 1);
    __weak UIView *weakStack = stack, *weakRow = row;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *settledStack = weakStack, *settledRow = weakRow;
        if (!settledStack.window || !settledRow.window) return;
        [settledStack layoutIfNeeded];
        SGRPlayerLowerRow(settledRow);
    });
}

BOOL SGRPlayerPlaceVolume(UIView *stack, UIView *controls, UIView *row, CGFloat margin) {
    SGRVolumeRow *volume = objc_getAssociatedObject(stack, &kVolumeKey);
    if (!SGRPlayerVolumeOn() || !controls) {
        SGRPlayerLyricsFadeView(volume, NO);
        return NO;
    }
    if (!volume) {
        volume = [SGRVolumeRow new];
        objc_setAssociatedObject(stack, &kVolumeKey, volume, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SGRObserveLayout(stack, ^(UIView *laidOut) {
            SGRVolumeRow *placed = objc_getAssociatedObject(laidOut, &kVolumeKey);
            UIView *footer = placed.footer;
            if (footer.superview == laidOut) SGRPlayerLowerRow(footer);
        });
    }
    if (volume.superview != stack) [stack addSubview:volume];
    volume.footer = row;
    // Halfway between the play button's bottom and the footer glyphs' top, each where it is drawn (convertRect: takes
    // the moves' transforms in). Without the button there is nothing to stand under: a guess from the controls' unit
    // put the row across the buttons on an iPhone 13 Pro with iOS 17 (issue #32) and took their taps, so no row.
    UIView *play = SGRFindByIdentifier(controls, @"SPTNowPlayingPlayButton", &kPlayKey);
    if (!play) {
        static BOOL logged;
        if (!logged) {
            logged = YES;
            SGLog(@"redesign player: no play button in %@, so no volume row", NSStringFromClass(controls.class));
        }
        SGRPlayerLyricsFadeView(volume, NO);
        return NO;
    }
    CGFloat above = CGRectGetMaxY([play convertRect:play.bounds toView:stack]);
    CGFloat below = [row convertPoint:CGPointMake(CGRectGetMidX(row.bounds), CGRectGetMidY(row.bounds)) toView:stack].y - kGlyphsHalf;
    CGFloat height = kRowHeight, room = below - above;
    CGRect frame = CGRectMake(margin, round((above + below - height) / 2), MAX(0, stack.bounds.size.width - 2 * margin), height);
    BOOL moved = !CGRectEqualToRect(volume.frame, frame);
    if (moved) volume.frame = frame;
    settle(stack, row, moved, frame);
    // The lyrics fade the stack's views by their alpha and bring back only the ones they faded.
    // The track is 7pt of the row's 32: it fits with the glyphs' and buttons' own clearance around it.
    BOOL fits = room >= height * 0.6;
    BOOL faded = SGRPlayerLyricsFadeView(volume, fits);
    if (!faded && volume.alpha < 0.01 && controls.alpha > 0.99) volume.alpha = 1;
    return fits;
}

// MPVolumeSlider takes an outside change (AirPlay, Connect) through super's setValue:animated:, which sends no KVO, and
// sends ValueChanged only when the change shows the system's HUD, which Spotify's own Connect HUD turns off.
void SGRPlayerVolumeSliderSet(UISlider *slider) {
    UIView *row = slider.superview.superview;
    if (![slider.superview isKindOfClass:SGRVolumeView.class] || ![row isKindOfClass:SGRVolumeRow.class]) return;
    if (slider != ((SGRVolumeRow *)row).systemSlider) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [(SGRVolumeRow *)row systemSliderSet]; });
}
