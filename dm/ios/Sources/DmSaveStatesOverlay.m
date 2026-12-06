// Minimal floating Save States strip over the live game (iOS, iPadOS & iPhone Duo).
// Floats along the bottom of the screen so the live game remains unobstructed above it:
// tap a screenshot to resume, tap + to save, press and hold a screenshot to overwrite or delete,
// or tap the game above to dismiss.
#import "DmSaveStatesOverlay.h"
#import <QuartzCore/QuartzCore.h>
#include "hle_savestate.h"

static NSString *dm_ss_relative_time(uint64_t ts) {
    if (ts == 0) return @"";
    NSTimeInterval dt = NSDate.date.timeIntervalSince1970 - (double)ts;
    if (dt < 0) dt = 0;
    if (dt < 10) return @"Just now";
    if (dt < 60) return [NSString stringWithFormat:@"%ds ago", (int)dt];
    if (dt < 3600) return [NSString stringWithFormat:@"%dm ago", (int)(dt / 60)];
    if (dt < 86400) return [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600)];
    int days = (int)(dt / 86400);
    return days == 1 ? @"1d ago" : [NSString stringWithFormat:@"%dd ago", days];
}

@interface DmSaveSlotCardButton : UIControl <UIContextMenuInteractionDelegate>
@property (nonatomic) dm_ss_slot_info_t info;
@property (nonatomic) BOOL isBusy;
@property (nonatomic, copy) void (^onTap)(int slot);
@property (nonatomic, copy) void (^onOverwrite)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
- (void)configureWithInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy;
@end

@implementation DmSaveSlotCardButton {
    UIView *_clipView;
    UIVisualEffectView *_blurView;
    UIView *_emptyTint;
    UIImageView *_plusView;
    UIImageView *_imageView;
    CAGradientLayer *_fallbackGrad;
    UIImageView *_fallbackIcon;
    CAGradientLayer *_scrimGrad;
    UILabel *_timeLabel;
    UIView *_busyScrim;
    UIActivityIndicatorView *_spinner;
    CAShapeLayer *_borderLayer;
    UIContextMenuInteraction *_ctxInteraction;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.45f;
    self.layer.shadowRadius = 12.0;
    self.layer.shadowOffset = CGSizeMake(0, 6);

    _clipView = [[UIView alloc] initWithFrame:self.bounds];
    _clipView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _clipView.userInteractionEnabled = NO;
    _clipView.clipsToBounds = YES;
    _clipView.layer.cornerRadius = 14.0;
    _clipView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_clipView];

    // Empty (+) content: ultra-thin dark material + subtle dark tint + centered plus icon
    _blurView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _blurView.frame = _clipView.bounds;
    _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_blurView];

    _emptyTint = [[UIView alloc] initWithFrame:_clipView.bounds];
    _emptyTint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _emptyTint.backgroundColor = [UIColor colorWithWhite:0 alpha:0.28];
    [_clipView addSubview:_emptyTint];

    UIImageSymbolConfiguration *plusCfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightMedium];
    _plusView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"plus" withConfiguration:plusCfg]];
    _plusView.tintColor = [UIColor colorWithWhite:1 alpha:0.72];
    _plusView.contentMode = UIViewContentModeCenter;
    _plusView.frame = _clipView.bounds;
    _plusView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_plusView];

    // Occupied content: fallback gradient + icon, full-bleed screenshot, bottom scrim, relative time
    _fallbackGrad = [CAGradientLayer layer];
    _fallbackGrad.colors = @[
        (id)[UIColor colorWithWhite:0.16 alpha:1.0].CGColor,
        (id)[UIColor colorWithWhite:0.08 alpha:1.0].CGColor,
    ];
    _fallbackGrad.startPoint = CGPointMake(0, 0);
    _fallbackGrad.endPoint = CGPointMake(1, 1);
    [_clipView.layer addSublayer:_fallbackGrad];

    UIImageSymbolConfiguration *padCfg = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightRegular];
    _fallbackIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill" withConfiguration:padCfg]];
    _fallbackIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.24];
    _fallbackIcon.contentMode = UIViewContentModeCenter;
    _fallbackIcon.frame = _clipView.bounds;
    _fallbackIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_fallbackIcon];

    _imageView = [[UIImageView alloc] initWithFrame:_clipView.bounds];
    _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _imageView.contentMode = UIViewContentModeScaleAspectFill;
    _imageView.clipsToBounds = YES;
    [_clipView addSubview:_imageView];

    _scrimGrad = [CAGradientLayer layer];
    _scrimGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.76].CGColor,
    ];
    _scrimGrad.locations = @[@0.0, @0.45, @1.0];
    _scrimGrad.startPoint = CGPointMake(0.5, 0.0);
    _scrimGrad.endPoint = CGPointMake(0.5, 1.0);
    [_clipView.layer addSublayer:_scrimGrad];

    _timeLabel = [UILabel new];
    _timeLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _timeLabel.textColor = [UIColor colorWithWhite:1 alpha:0.96];
    _timeLabel.numberOfLines = 1;
    _timeLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _timeLabel.layer.shadowOpacity = 0.65f;
    _timeLabel.layer.shadowRadius = 2.0;
    _timeLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [_clipView addSubview:_timeLabel];

    // Busy indicator overlay
    _busyScrim = [[UIView alloc] initWithFrame:_clipView.bounds];
    _busyScrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _busyScrim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.50];
    _busyScrim.hidden = YES;
    [_clipView addSubview:_busyScrim];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    _spinner.hidesWhenStopped = YES;
    [_busyScrim addSubview:_spinner];

    // Border stroke layer (solid for occupied, dashed for empty + card)
    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    [_clipView.layer addSublayer:_borderLayer];

    _ctxInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    [self addInteraction:_ctxInteraction];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _fallbackGrad.frame = b;
    _scrimGrad.frame = b;
    _timeLabel.frame = CGRectMake(10, b.size.height - 24, b.size.width - 20, 16);
    _spinner.center = CGPointMake(b.size.width / 2.0, b.size.height / 2.0);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, 0.75, 0.75) cornerRadius:13.25];
    _borderLayer.frame = b;
    _borderLayer.path = path.CGPath;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:14.0].CGPath;
}

- (void)configureWithInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy {
    _info = info;
    _isBusy = busy;

    BOOL occupied = info.occupied != 0;
    _blurView.hidden = occupied;
    _emptyTint.hidden = occupied;
    _plusView.hidden = occupied;

    _fallbackGrad.hidden = !occupied;
    _fallbackIcon.hidden = !occupied;
    _imageView.hidden = !occupied;
    _scrimGrad.hidden = !occupied;
    _timeLabel.hidden = !occupied;

    if (occupied) {
        UIImage *img = info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(info.thumb_path)] : nil;
        _imageView.image = img;
        _fallbackIcon.hidden = (img != nil);
        _timeLabel.text = dm_ss_relative_time(info.timestamp_unix);
        CGFloat alpha = info.live_session ? 1.0 : 0.62;
        _imageView.alpha = alpha;
        _fallbackIcon.alpha = alpha;
        _timeLabel.alpha = alpha;
        _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
        _borderLayer.lineWidth = 1.0;
        _borderLayer.lineDashPattern = nil;
    } else {
        _imageView.image = nil;
        _timeLabel.text = @"";
        _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
        _borderLayer.lineWidth = 1.25;
        _borderLayer.lineDashPattern = @[@6, @5];
    }

    _busyScrim.hidden = !busy;
    if (busy) [_spinner startAnimating];
    else [_spinner stopAnimating];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = highlighted ? CGAffineTransformMakeScale(0.96, 0.96) : CGAffineTransformIdentity;
    }];
}

- (void)handleTap {
    if (_isBusy) return;
    if (self.onTap) self.onTap(_info.slot);
}

#pragma mark - UIContextMenuInteractionDelegate

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    (void)interaction; (void)location;
    if (!_info.occupied || _isBusy) return nil;
    int slot = _info.slot;
    __weak DmSaveSlotCardButton *weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        (void)suggested;
        UIAction *overwrite = [UIAction actionWithTitle:@"Overwrite"
                                                  image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"]
                                             identifier:nil
                                                handler:^(__kindof UIAction *action) {
            (void)action;
            if (weakSelf.onOverwrite) weakSelf.onOverwrite(slot);
        }];
        UIAction *del = [UIAction actionWithTitle:@"Delete"
                                            image:[UIImage systemImageNamed:@"trash"]
                                       identifier:nil
                                          handler:^(__kindof UIAction *action) {
            (void)action;
            if (weakSelf.onDelete) weakSelf.onDelete(slot);
        }];
        del.attributes = UIMenuElementAttributesDestructive;
        return [UIMenu menuWithTitle:@"" children:@[overwrite, del]];
    }];
}

- (UITargetedPreview *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
    previewForHighlightingMenuWithConfiguration:(UIContextMenuConfiguration *)configuration {
    (void)interaction; (void)configuration;
    UIPreviewParameters *params = [UIPreviewParameters new];
    params.backgroundColor = UIColor.clearColor;
    params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:_clipView.bounds cornerRadius:14.0];
    return [[UITargetedPreview alloc] initWithView:_clipView parameters:params];
}

@end

@interface DmSaveStatesOverlayVC : UIViewController
@end

@implementation DmSaveStatesOverlayVC {
    UIView *_dismissArea;
    UIView *_fadeView;
    CAGradientLayer *_fadeGrad;
    UIVisualEffectView *_bannerCapsule;
    UILabel *_bannerLabel;
    UIScrollView *_scrollView;
    NSMutableArray<DmSaveSlotCardButton *> *_cards;
    int _busySlot;   // 0 = none
    NSString *_bannerText;
    BOOL _bannerError;
}

- (instancetype)init {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _cards = [NSMutableArray array];
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    // Tap anywhere on the live game above the floating strip to dismiss
    _dismissArea = [[UIView alloc] initWithFrame:self.view.bounds];
    _dismissArea.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dismissArea.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(dismissOverlay)];
    [_dismissArea addGestureRecognizer:tap];
    [self.view addSubview:_dismissArea];

    // Subtle bottom fade behind floating rectangles, seamless to physical screen edges
    _fadeView = [UIView new];
    _fadeView.userInteractionEnabled = NO;
    _fadeGrad = [CAGradientLayer layer];
    _fadeGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.45].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.80].CGColor,
    ];
    _fadeGrad.locations = @[@0.0, @0.5, @1.0];
    _fadeGrad.startPoint = CGPointMake(0.5, 0.0);
    _fadeGrad.endPoint = CGPointMake(0.5, 1.0);
    [_fadeView.layer addSublayer:_fadeGrad];
    [self.view addSubview:_fadeView];

    // Floating status pill (only visible while saving or on error)
    _bannerCapsule = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _bannerCapsule.clipsToBounds = YES;
    _bannerCapsule.hidden = YES;
    _bannerCapsule.userInteractionEnabled = NO;
    _bannerLabel = [UILabel new];
    _bannerLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _bannerLabel.textColor = UIColor.whiteColor;
    [_bannerCapsule.contentView addSubview:_bannerLabel];
    [self.view addSubview:_bannerCapsule];

    // Floating horizontal bottom strip
    _scrollView = [UIScrollView new];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.alwaysBounceHorizontal = YES;
    _scrollView.clipsToBounds = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_scrollView];

    [self reloadSlots];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutStrip];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

- (void)dismissOverlay {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)setBanner:(NSString *)text error:(BOOL)isError {
    _bannerText = text;
    _bannerError = isError;
    if (text.length) {
        _bannerLabel.text = text;
        _bannerLabel.textColor = isError ? [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0] : UIColor.whiteColor;
        _bannerCapsule.hidden = NO;
    } else {
        _bannerCapsule.hidden = YES;
    }
    [self layoutStrip];
}

- (void)layoutStrip {
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    BOOL isWide = b.size.width > 560.0;
    CGFloat cardW = isWide ? 182.0 : 164.0;
    CGFloat cardH = round(cardW * 10.0 / 16.0);
    CGFloat bottomPad = MAX(safe.bottom, 14.0);
    CGFloat leadPad = MAX(safe.left, 18.0);
    CGFloat trailPad = MAX(safe.right, 18.0);
    CGFloat spacing = 12.0;
    CGFloat vPad = 6.0;

    CGFloat fadeH = cardH + 120.0;
    _fadeView.frame = CGRectMake(0, b.size.height - fadeH, b.size.width, fadeH);
    _fadeGrad.frame = _fadeView.bounds;

    CGFloat scrollH = cardH + vPad * 2.0;
    CGFloat scrollY = b.size.height - bottomPad - scrollH;
    _scrollView.frame = CGRectMake(0, scrollY, b.size.width, scrollH);

    CGFloat x = leadPad;
    for (DmSaveSlotCardButton *card in _cards) {
        card.frame = CGRectMake(x, vPad, cardW, cardH);
        x += cardW + spacing;
    }
    if (_cards.count > 0) x -= spacing;
    _scrollView.contentSize = CGSizeMake(MAX(x + trailPad, b.size.width), scrollH);

    if (!_bannerCapsule.hidden) {
        [_bannerLabel sizeToFit];
        CGFloat bw = _bannerLabel.bounds.size.width + 24.0;
        CGFloat bh = _bannerLabel.bounds.size.height + 10.0;
        _bannerCapsule.frame = CGRectMake(leadPad, scrollY - 10.0 - bh, bw, bh);
        _bannerCapsule.layer.cornerRadius = bh / 2.0;
        _bannerLabel.frame = CGRectMake(12.0, 5.0, _bannerLabel.bounds.size.width, _bannerLabel.bounds.size.height);
    }
}

static int compare_slots_newest_first(const void *a, const void *b) {
    const dm_ss_slot_info_t *sa = (const dm_ss_slot_info_t *)a;
    const dm_ss_slot_info_t *sb = (const dm_ss_slot_info_t *)b;
    if (sb->timestamp_unix > sa->timestamp_unix) return 1;
    if (sb->timestamp_unix < sa->timestamp_unix) return -1;
    return sa->slot - sb->slot;
}

- (void)reloadSlots {
    for (DmSaveSlotCardButton *c in _cards) [c removeFromSuperview];
    [_cards removeAllObjects];

    dm_ss_slot_info_t all[DM_SS_MAX_SLOTS + 1];
    int n = dm_ss_list_slots(all, DM_SS_MAX_SLOTS + 1);

    dm_ss_slot_info_t occupied[DM_SS_MAX_SLOTS];
    int nOcc = 0;
    dm_ss_slot_info_t firstEmpty = {0};
    BOOL hasEmpty = NO;

    for (int i = 1; i < n; i++) {
        if (all[i].occupied) {
            if (nOcc < DM_SS_MAX_SLOTS) occupied[nOcc++] = all[i];
        } else if (!hasEmpty) {
            firstEmpty = all[i];
            hasEmpty = YES;
        }
    }
    if (nOcc > 1) qsort(occupied, (size_t)nOcc, sizeof(dm_ss_slot_info_t), compare_slots_newest_first);

    __weak DmSaveStatesOverlayVC *weakSelf = self;
    if (hasEmpty) {
        DmSaveSlotCardButton *plusCard = [DmSaveSlotCardButton new];
        [plusCard configureWithInfo:firstEmpty busy:(_busySlot == firstEmpty.slot)];
        plusCard.onTap = ^(int slot) { [weakSelf saveSlot:slot]; };
        [_scrollView addSubview:plusCard];
        [_cards addObject:plusCard];
    }

    for (int i = 0; i < nOcc; i++) {
        DmSaveSlotCardButton *card = [DmSaveSlotCardButton new];
        [card configureWithInfo:occupied[i] busy:(_busySlot == occupied[i].slot)];
        card.onTap = ^(int slot) { [weakSelf loadSlot:slot]; };
        card.onOverwrite = ^(int slot) { [weakSelf saveSlot:slot]; };
        card.onDelete = ^(int slot) { [weakSelf deleteSlot:slot]; };
        [_scrollView addSubview:card];
        [_cards addObject:card];
    }
    [self layoutStrip];
}

static void ss_ios_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    DmSaveStatesOverlayVC *vc = (__bridge_transfer DmSaveStatesOverlayVC *)user;
    NSString *text = msg && *msg ? @(msg) : (ok ? @"" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        (void)slot;
        vc->_busySlot = 0;
        if (is_load) {
            if (ok) {
                [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
                [vc dismissOverlay];
            } else {
                [vc setBanner:text error:YES];
                [vc reloadSlots];
                [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
            }
        } else {
            [vc setBanner:(ok ? nil : text) error:!ok];
            [vc reloadSlots];
            [[UINotificationFeedbackGenerator new] notificationOccurred:(ok ? UINotificationFeedbackTypeSuccess : UINotificationFeedbackTypeError)];
        }
    });
}

- (void)saveSlot:(int)slot {
    if (_busySlot != 0) return;
    _busySlot = slot;
    [self setBanner:@"Saving…" error:NO];
    [self reloadSlots];
    if (!dm_ss_request_save(slot, ss_ios_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _busySlot = 0;
        [self setBanner:@"Save already in progress" error:YES];
        [self reloadSlots];
    }
}

- (void)loadSlot:(int)slot {
    if (_busySlot != 0) return;
    _busySlot = slot;
    [self setBanner:nil error:NO];
    [self reloadSlots];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (!dm_ss_request_load(slot, ss_ios_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _busySlot = 0;
        [self setBanner:@"Saved in an earlier session" error:YES];
        [self reloadSlots];
    }
}

- (void)deleteSlot:(int)slot {
    dm_ss_delete_slot(slot);
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self setBanner:nil error:NO];
    [self reloadSlots];
}

@end

void dm_savestates_present_vc(void *hostVC, const char *title) {
    (void)title;
    UIViewController *vc = (__bridge UIViewController *)hostVC;
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (vc.presentedViewController) return;
        DmSaveStatesOverlayVC *overlay = [DmSaveStatesOverlayVC new];
        [vc presentViewController:overlay animated:YES completion:nil];
    });
}
