//
//  CylinderEffectsViewController.h
//  Cyanide
//
//  Picks Cylinder's effect, with a preview that plays the same animation the
//  home screen gets. Effects can be combined.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface CylinderEffectsViewController : UITableViewController
// `setting` and what `onChange` gives are as in tweaks/cylinder.h.
- (instancetype)initWithSetting:(nullable NSString *)setting onChange:(void (^)(NSString *setting))onChange;
@end

NS_ASSUME_NONNULL_END
