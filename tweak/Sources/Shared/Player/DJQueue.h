// The AI DJ's tracks to come on Spotify's queue page, to reorder and remove (DJQueue.x). Either look.
#import <UIKit/UIKit.h>
@class SPTPlayerState, SPTPlayerTrack;

#define SGKeyDJQueue @"spotifyglass.djqueue"   // on until switched off; read at launch
#define SGKeyDJQueuePickButton @"spotifyglass.djqueue.pickButton" // live, on by default
#define SGKeyDJQueueSetMode @"spotifyglass.djqueue.setMode" // live; exactly one action
#define SGDJQueueSetModeSkip 0    // default: skip the current DJ page without a request
#define SGDJQueueSetModeRequest 1 // direct neutral suggested prompt (no native jump)
// The DJ's session as the user left it (order, removed, played), so a launch in the same session goes on with it.
#define SGKeyDJQueueSession @"spotifyglass.djqueue.session"

// A native DJ Pick is also a set change for a custom queue. Keep its order
// inactive while the service is working, and discard it only on an actual landing.
void SGDJQueueBeginPick(void);
void SGDJQueueFinishPick(BOOL changed);

// Posted on the main thread when DJQueue updates its active state, ordered rows,
// card avatar, or Next DJ Set busy/enabled state.
extern NSNotificationName const SGDJQueueDidChangeNotification;

// Shared bridge so the redesigned inline queue uses the exact same DJQueue
// engine (order persistence, hidden rows, voice cards, segment handovers,
// back-skip history, and Next DJ Set action) instead of raw setQueue calls.
BOOL SGDJQueueEnabledForState(SPTPlayerState *state);
void SGDJQueueSyncFromState(void);
NSArray<SPTPlayerTrack *> *SGDJQueueUpcomingTracks(void);
NSArray<SPTPlayerTrack *> *SGDJQueuePlayedHistory(void);
BOOL SGDJQueueIsManagedTrack(SPTPlayerTrack *track);
BOOL SGDJQueueIsUserQueuedTrack(SPTPlayerTrack *track);
BOOL SGDJQueueIsCardRow(SPTPlayerTrack *track);
UIImage *SGDJQueueCardAvatar(void);
NSInteger SGDJQueueTopPairEndIndex(void);
BOOL SGDJQueueNextSetVisible(void);
BOOL SGDJQueueNextSetEnabled(void);
BOOL SGDJQueueNextSetBusy(void);
BOOL SGDJQueueNextSetRequestMode(void);
BOOL SGDJQueueHideTrack(SPTPlayerTrack *track, NSString *reason);
BOOL SGDJQueueMoveTrack(NSInteger fromIndex, NSInteger toIndex);
BOOL SGDJQueueTapTrack(SPTPlayerTrack *track);
BOOL SGDJQueueQueueTrack(SPTPlayerTrack *track, BOOL playNext);
