// F16 읽은 사람 목록 화면 (SPEC F16). Our own view controller; it never touches the
// app's objects. Rows are {name, detail, photo?}; photos are HTTPS profile thumbnails
// loaded with the shared session and kept in a small cache (URLs never logged, C7).
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface KTCV2F16ListController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary *> *readRows;
@property(nonatomic, copy) NSArray<NSDictionary *> *unreadRows;
@property(nonatomic, strong) UISegmentedControl *segments;
@end

namespace {
char kPhotoKey;
NSCache<NSString *, UIImage *> *Photos() {
    static NSCache *cache = [] {
        NSCache *c = [NSCache new];
        c.countLimit = 200;
        return c;
    }();
    return cache;
}

UIImage *Placeholder() {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:34.0];
    return [[UIImage systemImageNamed:@"person.crop.circle.fill" withConfiguration:config]
        imageWithTintColor:UIColor.tertiaryLabelColor renderingMode:UIImageRenderingModeAlwaysOriginal];
}

UIImage *Thumbnail(NSData *data, CGFloat scale) {
    UIImage *image = data.length ? [UIImage imageWithData:data] : nil;
    if (!image) return nil;
    const CGFloat side = 40.0;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = scale;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:format];
    return [r imageWithActions:^(__unused UIGraphicsImageRendererContext *ctx) {
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, side, side)] addClip];
        const CGFloat ratio = MAX(side / image.size.width, side / image.size.height);
        const CGSize size = CGSizeMake(image.size.width * ratio, image.size.height * ratio);
        [image drawInRect:CGRectMake((side - size.width) / 2, (side - size.height) / 2, size.width, size.height)];
    }];
}

void LoadPhoto(UITableViewCell *cell, NSString *url) {
    objc_setAssociatedObject(cell, &kPhotoKey, url, OBJC_ASSOCIATION_COPY_NONATOMIC);
    cell.imageView.image = Placeholder();
    if (!url.length) return;
    if (UIImage *cached = [Photos() objectForKey:url]) { cell.imageView.image = cached; return; }
    NSURL *target = [NSURL URLWithString:url];
    if (![target.scheme isEqualToString:@"https"]) return;
    const CGFloat scale = UIScreen.mainScreen.scale;
    __weak UITableViewCell *weakCell = cell;
    [[NSURLSession.sharedSession dataTaskWithURL:target completionHandler:^(NSData *data, __unused NSURLResponse *response,
                                                                           __unused NSError *error) {
        UIImage *thumb = Thumbnail(data, scale);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!thumb) return;
            [Photos() setObject:thumb forKey:url];
            UITableViewCell *c = weakCell;
            if (c && [objc_getAssociatedObject(c, &kPhotoKey) isEqualToString:url]) {  // not reused meanwhile
                c.imageView.image = thumb;
                [c setNeedsLayout];
            }
        });
    }] resume];
}
}  // namespace

@implementation KTCV2F16ListController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.title = @"메시지 읽음 확인";
    self.tableView.rowHeight = 58.0;
    self.tableView.tableFooterView = [UIView new];
    NSString *readTitle = [NSString stringWithFormat:@"읽음 %lu", (unsigned long)self.readRows.count];
    NSString *unreadTitle = [NSString stringWithFormat:@"안 읽음 %lu", (unsigned long)self.unreadRows.count];
    self.segments = [[UISegmentedControl alloc] initWithItems:@[readTitle, unreadTitle]];
    self.segments.selectedSegmentIndex = 0;
    [self.segments addTarget:self action:@selector(segmentChanged) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.segments;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
}
- (NSArray<NSDictionary *> *)rows { return self.segments.selectedSegmentIndex == 1 ? self.unreadRows : self.readRows; }
- (void)segmentChanged {
    [self.tableView reloadData];
    if ([self.tableView numberOfRowsInSection:0] > 0)
        [self.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]
                              atScrollPosition:UITableViewScrollPositionTop animated:NO];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.rows.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.rows.count ? nil : @"해당하는 사람이 없습니다.";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *const reuse = @"KTCV2F16Member";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:reuse];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:reuse];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    NSDictionary *row = self.rows[(NSUInteger)indexPath.row];
    cell.textLabel.text = row[@"name"];
    NSString *detail = row[@"detail"];
    cell.detailTextLabel.text = detail.length ? detail : nil;
    LoadPhoto(cell, row[@"photo"]);
    return cell;
}
@end

void KTCV2F16PresentList(UIViewController *host, NSArray<NSDictionary *> *read, NSArray<NSDictionary *> *unread) {
    if (!host || host.presentedViewController) return;
    KTCV2F16ListController *list = [[KTCV2F16ListController alloc] initWithStyle:UITableViewStylePlain];
    list.readRows = read;
    list.unreadRows = unread;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:list];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;  // swipe down closes it, the room stays below
    UINavigationBarAppearance *look = [UINavigationBarAppearance new];
    [look configureWithDefaultBackground];
    nav.navigationBar.standardAppearance = look;
    nav.navigationBar.scrollEdgeAppearance = look;
    [host presentViewController:nav animated:YES completion:nil];
}
