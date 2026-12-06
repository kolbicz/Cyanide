//
//  AppPickerViewController.h
//  Cyanide
//
//  Multi-select list of the installed apps (name, icon, bundle ID), with
//  search. Built from the app containers (FBAppContainers), so it lifts the
//  filesystem sandbox first, like the File Browser and the Cache Cleaner.
//  Every tap calls onChange with the new selection, in a stable order.
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface AppPickerViewController : UITableViewController

- (instancetype)initWithTitle:(NSString *)title
                       footer:(nullable NSString *)footer
                     selected:(NSArray<NSString *> *)selectedBundleIDs
                     onChange:(void (^)(NSArray<NSString *> *bundleIDs))onChange;

@end

NS_ASSUME_NONNULL_END
