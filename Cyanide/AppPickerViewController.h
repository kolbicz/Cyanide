//
//  AppPickerViewController.h
//  Cyanide
//
//  Multi-select list of the installed apps (name, icon, bundle ID), with
//  search. Built from the app containers (FBAppContainers), so it lifts the
//  filesystem sandbox first, like the File Browser and the Cache Cleaner.
//  Every tap calls onChange with the new selection, in a stable order.
//  With allowsMultipleSelection off, a tap picks that one app and returns
//  to the previous screen; tapping the picked app again keeps it.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface AppPickerViewController : UITableViewController

- (instancetype)initWithTitle:(NSString *)title
                       footer:(nullable NSString *)footer
                     selected:(NSArray<NSString *> *)selectedBundleIDs
                     onChange:(void (^)(NSArray<NSString *> *bundleIDs))onChange;

// YES (default): tick any number of apps. NO: pick exactly one.
@property (nonatomic) BOOL allowsMultipleSelection;

@end

NS_ASSUME_NONNULL_END
