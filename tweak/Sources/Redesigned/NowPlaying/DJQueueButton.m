// Next DJ Set is drawn separately for this look. Playback and availability are Shared.
#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Shared/Player/DJQueueHeader.h"
#import "Redesigned/Kit/SGRGlass.h"

static char kButtonKey, kConfigKey, kGlassKey;
static const CGFloat kButtonHeight = 44;
static const CGFloat kCapsuleHeight = 32;

@interface SGRDJNextSetButton : UIButton
@end
@implementation SGRDJNextSetButton
- (CGSize)sizeThatFits:(CGSize)size {
    CGSize fit = [super sizeThatFits:size];
    return CGSizeMake(fit.width, MAX(kButtonHeight, fit.height));
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (SGUseLegacyGlass() && self.bounds.size.width >= 1) {
        SGRGlassCapsuleInside(self, &kGlassKey, CGSizeMake(self.bounds.size.width, kCapsuleHeight), NO);
    }
}
@end

static UILabel *editLabel(UIView *root) {
    if (!root) return nil;
    if ([root isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)root;
        NSString *caption = label.text ?: label.attributedText.string;
        if ([caption caseInsensitiveCompare:@"Edit"] == NSOrderedSame && label.font.pointSize > 0) return label;
    }
    for (UIView *child in root.subviews) {
        UILabel *found = editLabel(child);
        if (found) return found;
    }
    return nil;
}

UIButton *SGRDJQueueMakeNextSetButton(void) {
    SGRDJNextSetButton *button = [SGRDJNextSetButton buttonWithType:UIButtonTypeSystem];
    button.accessibilityIdentifier = @"vitrine-dj-new-segment";
    button.accessibilityLabel = SGL(@"Next DJ Set");
    button.titleLabel.adjustsFontForContentSizeCategory = YES;
    button.titleLabel.numberOfLines = 1;
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.8;
    [button addAction:[UIAction actionWithHandler:^(__kindof UIAction *action) {
        SGDJQueueNextSetTapped();
    }] forControlEvents:UIControlEventTouchUpInside];
    return button;
}

void SGRDJQueueUpdateNextSetButton(UIButton *button, BOOL enabled, BOOL requestMode, NSString *title, CGFloat fontSize) {
    if (!button) return;
    BOOL legacy = SGUseLegacyGlass();
    NSString *signature = [NSString stringWithFormat:@"%@/%d/%.2f/%d", title, requestMode, fontSize, legacy];
    if (![objc_getAssociatedObject(button, &kConfigKey) isEqualToString:signature]) {
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        config.background.backgroundColor = legacy ? UIColor.clearColor : [UIColor colorWithWhite:1 alpha:0.10];
        config.background.backgroundInsets = NSDirectionalEdgeInsetsMake(6, 0, 6, 0);
        config.title = title;
        config.image = [UIImage systemImageNamed:@"forward.end.fill"];
        config.imagePadding = 6;
        config.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
        config.baseForegroundColor = UIColor.whiteColor;
        config.background.cornerRadius = kCapsuleHeight / 2;
        config.contentInsets = NSDirectionalEdgeInsetsMake(6, 12, 6, 12);
        UIFont *font = [UIFont fontWithName:@"SpotifyMixUI-Bold" size:fontSize] ?: [UIFont systemFontOfSize:fontSize weight:UIFontWeightBold];
        config.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *attributes) {
            NSMutableDictionary *result = [attributes mutableCopy];
            result[NSFontAttributeName] = font;
            return result;
        };
        button.configuration = config;
        button.accessibilityHint = requestMode ? SGL(@"Ask DJ for a new set using a neutral suggestion") : SGL(@"Skip to the next DJ segment");
        objc_setAssociatedObject(button, &kConfigKey, signature, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    if (button.enabled != enabled) button.enabled = enabled;
}

void SGRDJQueueDrawNextSet(UIView *page, UIView *edit, BOOL visible, BOOL enabled, BOOL requestMode, NSString *title) {
    if (!page) return;
    UIButton *button = objc_getAssociatedObject(page, &kButtonKey);
    if (!visible || !edit || page.bounds.size.width < 200) { if (button) { button.alpha = 0; button.userInteractionEnabled = NO; } return; }
    if (!button) {
        button = SGRDJQueueMakeNextSetButton();
        objc_setAssociatedObject(page, &kButtonKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    UILabel *label = editLabel(edit);
    CGFloat fontSize = label ? label.font.pointSize : ([edit isKindOfClass:UIButton.class] && ((UIButton *)edit).titleLabel.font.pointSize > 0
        ? ((UIButton *)edit).titleLabel.font.pointSize : [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote].pointSize);
    SGRDJQueueUpdateNextSetButton(button, enabled, requestMode, title, fontSize);
    CGRect editFrame = [edit convertRect:edit.bounds toView:page];
    CGSize size = [button sizeThatFits:CGSizeMake(200, kButtonHeight)];
    CGFloat leading = SGDJQueueActionLeadingEdge(page, edit);
    CGFloat available = leading - 108;
    if (available < 100 || CGRectGetMinY(editFrame) < 0 || CGRectGetMaxY(editFrame) > page.bounds.size.height) {
        button.alpha = 0;
        button.userInteractionEnabled = NO;
        return;
    }
    CGFloat width = MIN(size.width, available);
    CGRect frame = CGRectMake(leading - width - 8, CGRectGetMidY(editFrame) - kButtonHeight / 2, width, kButtonHeight);
    // On the queue page in both looks, not in Spotify's Encore header stack, which owns its own layout.
    if (button.superview != page) [page addSubview:button];
    if (!CGRectEqualToRect(button.frame, frame)) button.frame = frame;
    if (page.subviews.lastObject != button) [page bringSubviewToFront:button];
    button.alpha = 1;
    button.userInteractionEnabled = YES;
    if (SGUseLegacyGlass()) SGRGlassCapsuleInside(button, &kGlassKey, CGSizeMake(width, kCapsuleHeight), NO);
}
