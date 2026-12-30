//
//  CylinderEffectsViewController.m
//  Cyanide
//
//  See CylinderEffectsViewController.h.
//

#import "CylinderEffectsViewController.h"
#import "tweaks/cylinder_recorder.h"

#pragma mark - Preview

// Two small pages with made-up icons, swiped over and over.
@interface CYCylinderPreview : UIView
- (void)play:(NSArray<NSString *> *)effects;
@end

@implementation CYCylinderPreview {
    UIView *_screen, *_strip;      // the strip scrolls, with both pages on it
    NSArray<UIView *> *_pages;
    NSUInteger _request;
}

static const CGFloat kScreenWidth = 150, kScreenHeight = 240;
static const int kColumns = 4, kRows = 6;

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = @"Preview of the page effect";
    _screen = [[UIView alloc] initWithFrame:CGRectMake(0, 0, kScreenWidth, kScreenHeight)];
    _screen.backgroundColor = [UIColor colorWithRed:0.10 green:0.12 blue:0.24 alpha:1];
    _screen.layer.cornerRadius = 22;
    _screen.layer.cornerCurve = kCACornerCurveContinuous;
    _screen.clipsToBounds = YES;
    [self addSubview:_screen];
    _strip = [[UIView alloc] initWithFrame:_screen.bounds];
    [_screen addSubview:_strip];

    NSMutableArray<UIView *> *pages = [NSMutableArray array];
    for (int p = 0; p < 2; p++) {
        UIView *page = [[UIView alloc] initWithFrame:CGRectMake(p * kScreenWidth, 0, kScreenWidth, kScreenHeight)];
        for (NSValue *icon in self.icons) {
            UIView *view = [[UIView alloc] initWithFrame:icon.CGRectValue];
            const CGFloat hue = fmod(0.55 * p + 0.035 * page.subviews.count, 1);
            view.backgroundColor = [UIColor colorWithHue:hue saturation:0.6 brightness:0.95 alpha:1];
            view.layer.cornerRadius = 5.5;
            view.layer.cornerCurve = kCACornerCurveContinuous;
            [page addSubview:view];
        }
        [_strip addSubview:page];
        [pages addObject:page];
    }
    _pages = pages;
    return self;
}

- (NSArray<NSValue *> *)icons
{
    const CGFloat size = 24, side = (kScreenWidth - kColumns * size) / (kColumns + 1), line = (kScreenHeight - 24) / kRows;
    NSMutableArray<NSValue *> *icons = [NSMutableArray array];
    for (int i = 0; i < kColumns * kRows; i++)
        [icons addObject:[NSValue valueWithCGRect:CGRectMake(side + (i % kColumns) * (size + side), 18 + (i / kColumns) * line, size, size)]];
    return icons;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    _screen.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
}

- (void)play:(NSArray<NSString *> *)effects
{
    const NSUInteger request = ++_request;
    NSArray<NSValue *> *icons = self.icons;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        const CylGeometry geometry = { { kScreenWidth, kScreenHeight }, { kScreenWidth, kScreenHeight * 1.35 }, kColumns, kRows, kColumns * kRows, 0 };
        CylRecording *recording = cyl_record(effects, geometry, icons, NO, NULL);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (request == self->_request) [self show:recording];
        });
    });
}

- (void)show:(CylRecording *)recording
{
    // Reduce Motion: a still picture of a page.
    if (UIAccessibilityIsReduceMotionEnabled()) recording = nil;
    [_strip.layer removeAllAnimations];
    if (recording) [self run:@[[self scroll]] on:_strip.layer key:@"scroll"];
    for (int p = 0; p < 2; p++) {
        UIView *page = _pages[p];
        [page.layer removeAllAnimations];
        for (UIView *icon in page.subviews) [icon.layer removeAllAnimations];
        if (!recording) continue;
        [self run:[self tracks:recording.page page:p] on:page.layer key:@"effect"];
        for (NSUInteger i = 0; i < recording.icons.count && i < page.subviews.count; i++)
            [self run:[self tracks:recording.icons[i] page:p] on:page.subviews[i].layer key:@"effect"];
    }
}

- (CAAnimation *)scroll
{
    CABasicAnimation *scroll = [CABasicAnimation animationWithKeyPath:@"transform.translation.x"];
    scroll.fromValue = @0;
    scroll.toValue = @(-kScreenWidth);
    return scroll;
}

// Page 0 plays the second half of a track, from "in place" to "gone", and page
// 1 the first, from "to come" to "in place".
- (NSArray<CAAnimation *> *)tracks:(CylTrack *)track page:(int)page
{
    NSMutableArray<CAAnimation *> *halves = [NSMutableArray array];
    for (CAKeyframeAnimation *shared in @[track.move ?: NSNull.null, track.fade ?: NSNull.null]) {
        if (![shared isKindOfClass:CAKeyframeAnimation.class]) continue;
        CAKeyframeAnimation *whole = [shared copy];   // both pages may have the same track
        whole.duration = 2;
        whole.timeOffset = page == 0 ? 1 : 0;
        whole.fillMode = kCAFillModeBoth;
        CAAnimationGroup *half = [CAAnimationGroup animation];
        half.animations = @[whole];
        [halves addObject:half];
    }
    return halves;
}

- (void)run:(NSArray<CAAnimation *> *)animations on:(CALayer *)layer key:(NSString *)key
{
    if (!animations.count) return;
    CAAnimationGroup *swipe = [CAAnimationGroup animation];
    swipe.animations = animations;
    for (CAAnimation *animation in animations) { animation.duration = 1; animation.fillMode = kCAFillModeBoth; }
    swipe.duration = 1;
    swipe.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    swipe.autoreverses = YES;
    swipe.repeatCount = HUGE_VALF;
    swipe.speed = 0.7;
    swipe.beginTime = 0;
    [layer addAnimation:swipe forKey:key];
}

@end

#pragma mark - List

@interface CylinderEffectsViewController () <UISearchResultsUpdating>
@end

@implementation CylinderEffectsViewController {
    void (^_onChange)(NSString *);
    NSMutableArray<NSString *> *_chosen;    // in the order they run
    BOOL _combining;
    NSArray<NSString *> *_authors;
    NSDictionary<NSString *, NSArray<NSString *> *> *_effects;
    CYCylinderPreview *_preview;
}

- (instancetype)initWithSetting:(NSString *)setting onChange:(void (^)(NSString *))onChange
{
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (!self) return nil;
    self.title = @"Page Effect";
    _onChange = [onChange copy];
    _chosen = [NSMutableArray array];
    for (NSString *name in [setting componentsSeparatedByString:@"\n"])
        if ([cyl_all_effects() containsObject:name] && ![_chosen containsObject:name]) [_chosen addObject:name];
    if (!_chosen.count) [_chosen addObject:cyl_all_effects().firstObject];
    _combining = _chosen.count > 1;
    [self filter:nil];
    return self;
}

- (void)filter:(NSString *)text
{
    NSMutableArray<NSString *> *authors = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *effects = [NSMutableDictionary dictionary];
    for (NSString *name in cyl_all_effects()) {
        if (text.length && ![name localizedCaseInsensitiveContainsString:text]) continue;
        NSString *author = cyl_effect_author(name);
        if (!effects[author]) { effects[author] = [NSMutableArray array]; [authors addObject:author]; }
        [effects[author] addObject:name];
    }
    _authors = authors;
    _effects = effects;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    _preview = [[CYCylinderPreview alloc] initWithFrame:CGRectMake(0, 0, 320, kScreenHeight + 24)];
    self.tableView.tableHeaderView = _preview;
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = @"Search effects";
    self.navigationItem.searchController = search;
    self.definesPresentationContext = YES;
    [self updateButton];
}

- (void)viewWillAppear:(BOOL)animated
{
    [super viewWillAppear:animated];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(playChosen)
                                               name:UIApplicationWillEnterForegroundNotification object:nil];
    [self playChosen];
}

- (void)viewDidDisappear:(BOOL)animated
{
    [super viewDidDisappear:animated];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)playChosen { [_preview play:_chosen]; }

- (void)updateButton
{
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:_combining ? @"Pick One" : @"Combine" style:UIBarButtonItemStylePlain
                                        target:self action:@selector(toggleCombining)];
}

- (void)toggleCombining
{
    _combining = !_combining;
    if (!_combining && _chosen.count > 1) {
        [_chosen removeObjectsInRange:NSMakeRange(1, _chosen.count - 1)];
        [self changed];
    }
    [self updateButton];
    [self.tableView reloadData];
}

- (void)changed
{
    [self playChosen];
    [self.tableView reloadData];
    if (_onChange) _onChange([_chosen componentsJoinedByString:@"\n"]);
}

- (void)updateSearchResultsForSearchController:(UISearchController *)search
{
    [self filter:search.searchBar.text];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return (NSInteger)_authors.count; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    return (NSInteger)_effects[_authors[section]].count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    // Names of people: not to be put in capitals.
    return _authors[section];
}

- (void)tableView:(UITableView *)tableView willDisplayHeaderView:(UIView *)view forSection:(NSInteger)section
{
    if ([view isKindOfClass:UITableViewHeaderFooterView.class])
        ((UITableViewHeaderFooterView *)view).textLabel.text = _authors[section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    if (section + 1 < (NSInteger)_authors.count) return nil;
    return @"Cylinder's effects are by the people named above, from Cylinder by Reed Weichler and Ryan Nair (MIT License). "
           @"Combined effects run in the order you pick them.";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"effect"]
        ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"effect"];
    NSString *name = _effects[_authors[indexPath.section]][indexPath.row];
    const NSUInteger place = [_chosen indexOfObject:name];
    cell.textLabel.text = cyl_effect_title(name);
    cell.detailTextLabel.text = _combining && place != NSNotFound ? @(place + 1).stringValue : nil;
    cell.accessoryType = place != NSNotFound ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *name = _effects[_authors[indexPath.section]][indexPath.row];
    if (!_combining) [_chosen setArray:@[name]];
    else if (![_chosen containsObject:name]) [_chosen addObject:name];
    else if (_chosen.count > 1) [_chosen removeObject:name];
    [self changed];
}

@end
