// Podcast episode chapters resolved from Spotify's extended-metadata endpoint (DisplaySegmentsExtension and
// PodcastSegments) and SPTPlayerTrack metadata, used by SleepTimer and the player's sleep timer menu.
#import <Foundation/Foundation.h>
#import "Headers/SPTPlayer.h"

extern NSNotificationName const SGPodcastChaptersDidLoadNotification;

@interface SGPodcastChapter : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic) NSInteger startMs;
@property (nonatomic) NSInteger endMs;
@end

// Pure protobuf builders/parsers for extended-metadata (exposed for unit tests).
NSData *SGPodcastChaptersRequest(NSString *episodeURI);
NSArray<SGPodcastChapter *> *SGPodcastChaptersInReply(NSData *reply, NSString *episodeURI, BOOL *answered);

// Cached chapters for `episodeURI`: nil before fetched, @[] when fetched with no chapters.
NSArray<SGPodcastChapter *> *SGPodcastChaptersForURI(NSString *episodeURI);

// Prefetches chapters for `episodeURI` when not cached yet; posts SGPodcastChaptersDidLoadNotification on main.
void SGPodcastChaptersPrefetch(NSString *episodeURI);

// YES when chapters haven't been cached yet and a short deferred lookup in a menu is worthwhile
// (not currently in failure or UI-timeout cooldown). Main thread.
BOOL SGPodcastChaptersCanDefer(NSString *episodeURI);

// Fetches chapters for `episodeURI` (or returns cached immediately), calling `done` once on the main queue.
// When `timeout > 0`, calls `done` with nil if the request has not finished within `timeout` seconds while still
// finishing and caching the response in the background.
void SGPodcastChaptersFetch(NSString *episodeURI, NSTimeInterval timeout,
                            void (^done)(NSArray<SGPodcastChapter *> *chapters));

// The chapter at `positionMs` for `state.track` (only for spotify:episode: tracks), falling back to
// SPTPlayerTrack metadata (`chapter.start_position_in_milliseconds` / `chapter.end_position_in_milliseconds`).
SGPodcastChapter *SGPodcastChapterAt(SPTPlayerState *state, NSInteger positionMs);
