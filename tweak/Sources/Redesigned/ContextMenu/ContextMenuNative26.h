// Internal iOS 26+ dispatch targets for the native UIKit popup.
#pragma once
#import "ContextMenu.h"

void SGRSystemMenuWatchIOS26(UIView *button, SGRMenuItems items, SGRMenuKind kind);
void SGRSystemMenuWatchTargetIOS26(UIView *button, UIControl *spotifyTarget, SGRMenuItems items, SGRMenuKind kind);
UIView *SGRSystemMenuActiveAnchorIOS26(void);
UIControl *SGRSystemMenuFrontIOS26(UIView *button);
BOOL SGPlayerMenuReplacedIOS26(UIViewController *menu);
BOOL SGRSystemMenuHoldsIOS26(UIViewController *sheet);
BOOL SGRSystemMenuShowsSheetIOS26(void);
void SGRSystemMenuTriggerRowIOS26(UIView *button, NSArray<NSString *> *keywords, NSArray<NSString *> *identifiers);
