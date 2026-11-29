# Vitrine Apple Music Queue Parity: Memory & Progress Log

## Active Scope & Objectives
Mimic the exact UI and behavior of Apple Music's queue feature in Vitrine on `feat/apple-music-queue` and downstream `main`.
Target base: Clean `upstream/main` + branch features.
Target Platform: iOS 16.1+ to iOS 26+; Spotify 9.1.78 - 9.1.90 (Base: 9.1.90).
Special constraint: Keep Spotify's checkmark/plus UI icon at Apple Music's star size for liking songs.

---

## What Was Broken & Visual/Behavioral Discrepancies

### 0. CI Build Failure on `21286d5` / `e78b6c4`
- **Root Cause**:
  - `SGRQueuePreviewViewController` `@interface` and `@implementation ... @end` were accidentally placed inside `@implementation SGRQueueView { ... }`, causing 16 clang errors (`missing '@end'`, `missing context for method declaration`, `-Wprotocol` errors on `SGRQueueView`).
  - `commitPreviewActionForItem:animator:` directly referenced `_activeContextURI`, which is an ivar of `SGRQueueSession` rather than `SGRQueueView`.
  - Protocol/method signatures used `nullable` in a non-`NS_ASSUME_NONNULL` file and left `interaction` unannotated for `-Wunused-parameter`.
- **Fix Applied**:
  - Moved `SGRQueuePreviewViewController` `@interface`/`@implementation` above `SGRQueueView`.
  - Exposed `@property (nonatomic, readonly) NSString *activeContextURI;` on `SGRQueueSession` and read `[SGRQueueSession shared].activeContextURI`.
  - Removed `nullable` annotations and marked unused parameters `__unused` for strict `-Werror` cleanliness.

### 1. Long-Press Preview Card Visual Discrepancy
- **Symptoms**:
  - Earlier build `21286d5` added `UIBlurEffectStyleSystemThickMaterialDark` over `#1A191B`, letting red background color bleed through instead of Apple Music's crisp solid `#1A191B` charcoal card.
  - Album label was single-line (`numberOfLines = 1`) instead of wrapping up to 2 lines like Apple Music (`"My Beautiful Dark\nTwisted Fantasy"`).
  - Text width extended slightly into the trailing chevron clearance zone, and `.SF UI Display` descriptor lookup could silently fall back to non-SF metrics on iOS 16+.
- **Fix Applied**:
  - Solid opaque `#1A191B` (`rgb(26, 25, 27)`) card background, continuous `22.0 pt` corners, `cardW = MIN(342.0, screenW - 32.0)`, dynamic `cardH = MAX(124.0, totalTextH + 28.0)`.
  - `92.0 x 92.0 pt` artwork (`cornerRadius = 12.0` continuous), vertically centered.
  - `SGRQueueDisplayFont`: verifies `SFUI` font name before accepting `.SFUIDisplay-*` and otherwise derives SF Pro Display via CoreText `kCTFontOpticalSizeAttribute` (`@28.0`) + `'opsz'` variation axis while preserving `'wght'` and falling back to `SGRQueueFont` when non-System fonts are chosen in Settings.
  - `titleLabel` (`numberOfLines = 2`, explicit `[E]` badge with thin space gap), `artistLabel` (`14.5 pt`, `0.58` alpha), `albumLabel` (`13.5 pt`, `0.44` alpha, `numberOfLines = 2`), vertically centered in card with clean 12pt clearance before trailing `chevron.right`.

### 2. Tapping Preview Card -> Minimize Player, Open Album, Focus Track
- **Symptoms**:
  - `SGRQueuePreviewViewController` attached a competing `UITapGestureRecognizer` that could steal touches from UIKit's `willPerformPreviewActionForMenuWithAnimator:` without setting `UIContextMenuInteractionCommitStyleDismiss`.
  - `AlbumRows.x` used `hasPrefix:` matching (falsely matching `"All of the Lights"` vs `"All of the Lights (Interlude)"`), didn't handle off-screen/below-the-fold album tracks, didn't retry if `contentSize` wasn't settled, and didn't trigger when the album page was already open behind the player.
- **Fix Applied**:
  - Removed competing `UITapGestureRecognizer` and set `animator.preferredCommitStyle = UIContextMenuInteractionCommitStyleDismiss` in both `SGRQueueRowView` and `SGRQueueView` commit handlers.
  - Posted `SGRAlbumTrackFocusRequestedNotification` on focus registration and after minimize/navigation delays (`0.18s`, `0.50s`).
  - `AlbumRows.x`: exact case-insensitive trimmed title match (`caseInsensitiveCompare: == NSOrderedSame`), full-width edge-to-edge translucent highlight pulse (`alpha 0.16 -> 0.0`), delayed layout-settle retry, and safe incremental scroll-scan for off-screen tracks.

---

## Progress Log
- [x] Fix CI build errors in `SGRQueueView.m` (`SGRQueuePreviewViewController` placement, `activeContextURI`, `-Werror` cleanliness).
- [x] Refine preview card visual parity (`#1A191B`, dynamic card height, 2-line album wrapping, SF Pro Display `'opsz'` fallback, chevron clearance).
- [x] Harden preview commit (`UIContextMenuInteractionCommitStyleDismiss`) and `AlbumRows.x` focus (exact title match, off-screen step scan, full-width highlight pulse, already-open album support).
- [x] Rename `memory.md` to `temp-memory-queue-ui-fix.md`.
- [x] Run `check-layers.sh` and syntax/balance verification, then safety commit & push `feat/apple-music-queue`.
- [x] Address Search Results + Autoplay OFF bug in `temp-memory-autoplay-queue-fix.md`.
- [x] Bug check passes (Pass 1 & 2) and deslopification passes (Pass 1 & 2) completed.

### 3. Second Pass Pixel Calibration Against Apple Music Preview Card Screenshots
- **Discrepancies Measured (`apple_aotl` / `apple_power` vs `vitrine_aotl` / `vitrine_power`)**:
  - Card corner radius was `22.0 pt` (visibly sharper corners) vs Apple Music's `26.0 pt` continuous curve (`+23.67 pt` top flat edge offset).
  - Card dimensions (`342 x 125.33 pt`) and surface (`#1A191B`) differed slightly from Apple Music's `343 x 122.67 pt` `#1C1C1E` (`rgb(28, 28, 30)`).
  - Title used `17.5 pt Bold` (`capHeight = 12.33 pt`, noticeably thicker stroke weight on `POWER` / `All Of The Lights`) instead of Apple Music's `17.0 pt Semibold` SF Pro Display (`capHeight = 12.00 pt`).
  - Explicit `[E]` badge thin-space separator sat too tight against the title and lacked cap-height vertical centering.
  - Artist (`14.5 pt`, `0.58` alpha) and Album (`13.5 pt`, dim `0.44` alpha `rgb(127,126,127)`) were dimmer and slightly narrower-gapped from the artwork (`textX = 122.0 pt`) than Apple Music's uniform `#98989F` (`rgb(152, 152, 159)`) secondary label color, `15.0 pt` Artist, `17.0 pt` artwork-to-text gap (`textX = 124.5 pt`), tighter Artist->Album spacing (`gap2 = 0.0`), and `13.5 pt` trailing `chevron.right` (`rgb(90, 90, 94)`).
- **Fixes Applied**:
  - Calibrated `SGRQueuePreviewViewController` 1:1 to all measured pixel values (`343 x 123 pt`, `26.0 pt` continuous corners, `#1C1C1E`, `91.5 x 91.5 pt` art, `textX = 124.5 pt`, `SGRQueueDisplayFont(17.0, UIFontWeightSemibold)`, `#98989F` Artist/Album, `15.0 pt` Artist / `13.5 pt` Album, `chevron.right` at `13.5 pt` right margin, space-separated cap-centered `[E]` badge).
  - Documented intentional dark-mode hardcoding in `viewDidLoad` with instructions for future light-mode adaptation.

### 4. Third Pass: Real SF Pro Display Optical Master + 124pt Height + 13pt Album Size
- **Investigation of `vitrine_new_queue_aotl_a19843e2.PNG` & `vitrine_new_queue_card_power_e307c4fe.PNG` (`7:45`/`7:47`)**:
  - Pixel inspection confirmed the uploaded `7:45`/`7:47` screenshots rendered the earlier pre-`976c1fa` binary (`#1A191B` bg, `342.00 pt` width, `0.58`/`0.44` white alpha, `14.67 pt` art gap), likely from a cached `vitrine-1.0.0-beta.16.ipa` artifact in Files/sideloader.
  - Even against `976c1fa`, re-measuring `apple_music_queue_card_aotl` and `apple_music_queue_card_power` revealed 4 remaining sub-pixel / optical discrepancies:
    1. `SGRQueueDisplayFont`: copying `NSCTFontUIUsageAttribute` from `systemFontOfSize:` caused CoreText/UIKit to snap back to SF Pro Text at `17.0 pt` instead of preserving the `'opsz' = 28.0` SF Pro Display master. Fixed by resolving `[UIFont systemFontOfSize:28.0 weight:weight]`, stripping `NSCTFontUIUsageAttribute` + size attributes, keeping the Display PostScript name + `'opsz' = 28.0` + `'wght'`, and instantiating at `size` via `CTFontCreateWithFontDescriptor`.
    2. Card height & artwork: Apple Music's card is `124.00 pt` (`16 + 92 + 16`) on both 4-line (`Power`) and 5-line (`All of the Lights (Interlude)`) tracks; updated `artSide = 92.0`, `textX = 124.5`, and `cardH = MAX(124.0, totalTextH + 24.0)`.
    3. Album font: `13.0 pt` Regular matches Apple Music's `9.33 pt` cap height, `16.00 pt` line height, and `105.67 pt` first-line width (`"My Beautiful Dark"`).
    4. Chevron right offset: `13.0 pt` (`round((cardH - 14.0) * 0.5)` vertically) matches Apple Music's `13.00 pt` margin.

### 5. Fourth Pass: Remove Explicit Badge on Preview Card + Concentric Corner Radii (`32pt` / `16pt`)
- **Findings**:
  - Apple Music's queue long-press preview card omits the `[E]` explicit badge (only Now Playing header and Queue Rows show `[E]`). Removed explicit `NSTextAttachment` from `SGRQueuePreviewViewController` so preview card titles match Apple Music cleanly.
  - Pixel curve-fitting against `apple_music_queue_card_aotl` vs `vitrine` continuous squircle corners showed Apple Music uses `16.0 pt` artwork corner radius (`err = 2.01`) and concentric `32.0 pt` (`16.0 + 16.0`) card corner radius (`err = 5.62`). Updated `SGRQueuePreviewViewController` card `cornerRadius = 32.0` and artwork `cornerRadius = 16.0` (both `kCACornerCurveContinuous`).

### 6. Fifth Pass: Dynamic Preview Card Width + 20pt Chevron + Add Songs Search Navigation
- **Dynamic Card Width (`apple_music_queue_card_not_like_us_9a9e93e0.PNG` vs `vitrine_queue_card_not_like_us_546fef81.PNG`)**:
  - In Apple Music, the long-press preview card dynamically sizes horizontally to fit the track title, artist, and album text, centered on screen (e.g. 277pt for "Not Like Us", 316pt for "Thought I Was Dead", capped at 343pt for "All of the Lights").
  - Implemented single-line text width measurement `maxSingleW = MAX(titleMeasureW, MAX(artistMeasureW, albumMeasureW))` and set dynamic `cardW = MAX(240.0, MIN(maxCardW, ceil(159.0 + maxSingleW)))`.
- **Chevron Glyph Dimensions**:
  - Upgraded `UIImageSymbolConfiguration` pointSize from 15.0 to 20.0 Semibold (`frame = (cardW - 13.5 - 8.5, (cardH - 14.5)*0.5, 8.5, 14.5)`), producing Apple Music's exact 8.0x14.33pt rendered glyph at 13.5pt right margin instead of the previous 6x10.33pt glyph.
- **Add Songs to Queue Search Navigation**:
  - Updated `handleAddSongsToQueueTap` to navigate to `spotify:search` via `SGOpenSpotifyURI([NSURL URLWithString:@"spotify:search"])` alongside `SGRPlayerMinimizeIfOpen()`, immediately presenting Spotify's Search screen rather than leaving the player minimized with no active navigation.
