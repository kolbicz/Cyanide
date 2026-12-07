//
//  AppPickerViewController.m
//  Cyanide
//
//  See AppPickerViewController.h.
//

#import "AppPickerViewController.h"
#import "FBAppContainers.h"
#import "SettingsViewController.h"

@interface CYPickerApp : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong, nullable) UIImage *icon;
@property (nonatomic) BOOL systemApp;
@property (nonatomic) BOOL installed;
@end

@implementation CYPickerApp
@end

typedef NS_ENUM(NSInteger, CYPickerSection) {
    CYPickerSectionMissing,   // selected, but not installed (can be unticked)
    CYPickerSectionUser,
    CYPickerSectionSystem,
    CYPickerSectionCount,
};

@interface AppPickerViewController () <UISearchResultsUpdating>
@property (nonatomic, copy) NSString *footer;
@property (nonatomic, copy) void (^onChange)(NSArray<NSString *> *);
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *selected;
@property (nonatomic, copy) NSArray<CYPickerApp *> *apps;            // all, sorted
@property (nonatomic, copy) NSArray<NSArray<CYPickerApp *> *> *rows; // per section, filtered
@property (nonatomic, strong) UISearchController *search;
@property (nonatomic, copy, nullable) NSString *status;              // loading / access message
@property (nonatomic) BOOL loading;
@end

@implementation AppPickerViewController

- (instancetype)initWithTitle:(NSString *)title
                       footer:(NSString *)footer
                     selected:(NSArray<NSString *> *)selectedBundleIDs
                     onChange:(void (^)(NSArray<NSString *> *))onChange
{
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (!self) return nil;
    self.title = title;
    _footer = [footer copy];
    _onChange = [onChange copy];
    _selected = [NSMutableOrderedSet orderedSetWithArray:selectedBundleIDs ?: @[]];
    _allowsMultipleSelection = YES;
    _apps = @[];
    _rows = @[@[], @[], @[]];
    return self;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"app"];
    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.search.searchBar.placeholder = @"Search apps";
    self.search.searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    [self rebuildRows];
    [self ensureAccessAllowingFullExploit:NO];
}

#pragma mark - Loading

// Same access rules as the Cache Cleaner: live or parked kernel access, or a
// full run only after asking (it can reboot some devices).
- (void)ensureAccessAllowingFullExploit:(BOOL)allowFullExploit
{
    if (self.loading) return;
    if (settings_filesystem_access_available()) {
        [self loadApps];
        return;
    }
    self.loading = YES;
    self.status = @"Getting access to the app list…";
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    settings_unlock_filesystem_async(allowFullExploit, ^(BOOL ok, NSString *message) {
        typeof(self) me = weakSelf;
        if (!me) return;
        me.loading = NO;
        if (ok) {
            [me loadApps];
            return;
        }
        BOOL needsFullRun = [message isEqualToString:kSettingsFullExploitRequiredMessage];
        me.status = needsFullRun ? kSettingsNoKernelAccessHint
                                 : (message ?: @"The app list isn't available.");
        [me.tableView reloadData];
        if (needsFullRun) {
            settings_tool_needs_exploit(me, me.tableView, @"App Picker", ^{
                [weakSelf ensureAccessAllowingFullExploit:YES];
            });
        }
    });
}

- (void)loadApps
{
    self.loading = YES;
    self.status = @"Loading apps…";
    [self.tableView reloadData];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableDictionary<NSString *, CYPickerApp *> *byID = [NSMutableDictionary dictionary];
        for (FBAppContainer *c in fb_app_data_containers()) {
            if (!c.identifier.length || byID[c.identifier]) continue;
            CYPickerApp *app = [CYPickerApp new];
            app.bundleID = c.identifier;
            app.name = c.displayName.length ? c.displayName : c.identifier;
            app.icon = c.icon;
            app.systemApp = c.systemApp;
            app.installed = YES;
            byID[c.identifier] = app;
        }
        NSArray<CYPickerApp *> *sorted = [byID.allValues sortedArrayUsingComparator:^NSComparisonResult(CYPickerApp *a, CYPickerApp *b) {
            NSComparisonResult r = [a.name localizedCaseInsensitiveCompare:b.name];
            return r != NSOrderedSame ? r : [a.bundleID compare:b.bundleID];
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) me = weakSelf;
            if (!me) return;
            me.loading = NO;
            me.apps = sorted;
            me.status = sorted.count ? nil : @"No apps found.";
            [me rebuildRows];
        });
    });
}

- (void)rebuildRows
{
    NSString *query = [self.search.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    BOOL (^matches)(NSString *, NSString *) = ^BOOL(NSString *name, NSString *bundleID) {
        if (!query.length) return YES;
        return [name localizedCaseInsensitiveContainsString:query] ||
               [bundleID localizedCaseInsensitiveContainsString:query];
    };

    NSMutableSet<NSString *> *installedIDs = [NSMutableSet set];
    NSMutableArray<CYPickerApp *> *user = [NSMutableArray array];
    NSMutableArray<CYPickerApp *> *system = [NSMutableArray array];
    for (CYPickerApp *app in self.apps) {
        [installedIDs addObject:app.bundleID];
        if (!matches(app.name, app.bundleID)) continue;
        [(app.systemApp ? system : user) addObject:app];
    }
    // Selected IDs that aren't in the list. Only shown once the list loaded,
    // so a loading list doesn't call everything "not installed".
    NSMutableArray<CYPickerApp *> *missing = [NSMutableArray array];
    if (self.apps.count) {
        for (NSString *bundleID in self.selected) {
            if ([installedIDs containsObject:bundleID] || !matches(bundleID, bundleID)) continue;
            CYPickerApp *app = [CYPickerApp new];
            app.bundleID = bundleID;
            app.name = bundleID;
            [missing addObject:app];
        }
    }
    self.rows = @[missing, user, system];
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController
{
    [self rebuildRows];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return CYPickerSectionCount;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)self.rows[section].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    if (self.rows[section].count == 0) return nil;
    switch ((CYPickerSection)section) {
        case CYPickerSectionMissing: return @"Selected, not installed";
        case CYPickerSectionUser:    return @"Apps";
        case CYPickerSectionSystem:  return @"System apps";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    // Status first (loading / no access), else the caller's note, at the end.
    if (section != CYPickerSectionCount - 1) return nil;
    if (self.status.length) return self.status;
    NSUInteger count = self.selected.count;
    if (!self.allowsMultipleSelection) {
        NSString *current = count ? [NSString stringWithFormat:@"Selected: %@", self.selected.firstObject] : @"No app selected.";
        return self.footer.length ? [NSString stringWithFormat:@"%@\n\n%@", current, self.footer] : current;
    }
    NSString *picked = count == 1 ? @"1 app selected." : [NSString stringWithFormat:@"%lu apps selected.", (unsigned long)count];
    return self.footer.length ? [NSString stringWithFormat:@"%@\n\n%@", picked, self.footer] : picked;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app" forIndexPath:indexPath];
    CYPickerApp *app = self.rows[indexPath.section][indexPath.row];
    UIListContentConfiguration *config = [UIListContentConfiguration subtitleCellConfiguration];
    config.text = app.name;
    config.secondaryText = app.installed ? app.bundleID : @"Not installed";
    config.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    config.image = app.icon ?: [UIImage systemImageNamed:app.installed ? @"app" : @"questionmark.app"];
    config.imageProperties.maximumSize = CGSizeMake(32, 32);
    config.imageProperties.cornerRadius = 7;
    cell.contentConfiguration = config;
    cell.accessoryType = [self.selected containsObject:app.bundleID]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    CYPickerApp *app = self.rows[indexPath.section][indexPath.row];
    if (!self.allowsMultipleSelection) {
        [self.selected removeAllObjects];
        [self.selected addObject:app.bundleID];
        if (self.onChange) self.onChange(self.selected.array);
        [self.tableView reloadData];
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    if ([self.selected containsObject:app.bundleID]) {
        [self.selected removeObject:app.bundleID];
    } else {
        [self.selected addObject:app.bundleID];
    }
    if (self.onChange) self.onChange(self.selected.array);
    if (indexPath.section == CYPickerSectionMissing) {
        [self rebuildRows];   // an unticked missing app leaves the list
    } else {
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:CYPickerSectionCount - 1]
                 withRowAnimation:UITableViewRowAnimationNone];
    }
}

@end
