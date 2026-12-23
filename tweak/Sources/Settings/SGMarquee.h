// A line of text that scrolls side to side when it does not fit, the way the Music app's titles do: it
// rests at its start, glides to show its end, rests, and glides back, faded at each edge it runs past. Text
// that fits stands still. Under Reduce Motion it ends in "…" instead.
//
// Threading: main thread only.
#import <UIKit/UIKit.h>

@interface SGMarqueeLabel : UIView
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSAttributedString *attributedText;
@property (nonatomic, strong) UIFont *font;
@property (nonatomic, strong) UIColor *textColor;
@property (nonatomic, strong) UIImage *leadingBadgeImage;
@property (nonatomic, assign) CGFloat leadingBadgeGap;
@property (nonatomic, strong) UIImage *trailingBadgeImage;
@property (nonatomic, assign) CGFloat trailingBadgeGap;
@end
