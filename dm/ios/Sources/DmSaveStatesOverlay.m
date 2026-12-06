// Minimal floating Save States strip over the live game (iOS, iPadOS & iPhone Duo).
// Supports both touch and full gamepad navigation:
//   - Touch: tap screenshot to resume, tap + to save, press-and-hold for Overwrite/Delete, tap game above to dismiss.
//   - Gamepad: ZL+ZR+Minus toggles strip; D-pad/Left Stick navigates; A resumes/saves; hold A or press X/Y for Overwrite/Delete; B dismisses.
#import "DmSaveStatesOverlay.h"
#import <QuartzCore/QuartzCore.h>
#include "hle_savestate.h"

static const uint64_t kSsBtnA     = 1ull << 0;
static const uint64_t kSsBtnB     = 1ull << 1;
static const uint64_t kSsBtnX     = 1ull << 2;
static const uint64_t kSsBtnY     = 1ull << 3;
static const uint64_t kSsBtnLeft  = 1ull << 12;
static const uint64_t kSsBtnUp    = 1ull << 13;
static const uint64_t kSsBtnRight = 1ull << 14;
static const uint64_t kSsBtnDown  = 1ull << 15;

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
@property (nonatomic) BOOL gamepadFocused;
@property (nonatomic, copy) void (^onTap)(int slot);
@property (nonatomic, copy) void (^onOverwrite)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
- (void)configureWithInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy;
- (void)setGamepadFocused:(BOOL)gamepadFocused animated:(BOOL)animated;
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

    // Border stroke layer (crisp 2.5pt white focus ring when gamepad-focused; solid/dashed subtle ring otherwise)
    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    [_clipView.layer addSublayer:_borderLayer];

    _ctxInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    [self addInteraction:_ctxInteraction];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)updateBorderPath {
    CGRect b = self.bounds;
    CGFloat inset = _gamepadFocused ? 1.25 : 0.75;
    CGFloat radius = MAX(0.0, 14.0 - inset);
    _borderLayer.frame = b;
    _borderLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, inset, inset) cornerRadius:radius].CGPath;
}

- (void)updateFocusStyling {
    BOOL occupied = _info.occupied != 0;
    if (_gamepadFocused) {
        _borderLayer.strokeColor = UIColor.whiteColor.CGColor;
        _borderLayer.lineWidth = 2.5;
        _borderLayer.lineDashPattern = nil;
        _plusView.tintColor = [UIColor colorWithWhite:1 alpha:0.96];
        self.layer.shadowColor = UIColor.whiteColor.CGColor;
        self.layer.shadowOpacity = 0.28f;
        self.layer.shadowRadius = 14.0;
        self.layer.shadowOffset = CGSizeMake(0, 4);
    } else {
        if (occupied) {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
            _borderLayer.lineWidth = 1.0;
            _borderLayer.lineDashPattern = nil;
        } else {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
            _borderLayer.lineWidth = 1.25;
            _borderLayer.lineDashPattern = @[@6, @5];
        }
        _plusView.tintColor = [UIColor colorWithWhite:1 alpha:0.72];
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.45f;
        self.layer.shadowRadius = 12.0;
        self.layer.shadowOffset = CGSizeMake(0, 6);
    }
    [self updateBorderPath];
}

- (CGAffineTransform)restingTransform {
    return _gamepadFocused ? CGAffineTransformMakeScale(1.04, 1.04) : CGAffineTransformIdentity;
}

- (void)setGamepadFocused:(BOOL)gamepadFocused {
    [self setGamepadFocused:gamepadFocused animated:YES];
}

- (void)setGamepadFocused:(BOOL)gamepadFocused animated:(BOOL)animated {
    _gamepadFocused = gamepadFocused;
    [self updateFocusStyling];
    CGAffineTransform target = self.highlighted ? CGAffineTransformMakeScale(0.96, 0.96) : [self restingTransform];
    if (animated) {
        [UIView animateWithDuration:0.24
                              delay:0.0
             usingSpringWithDamping:0.82
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{ self.transform = target; }
                         completion:nil];
    } else {
        self.transform = target;
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _fallbackGrad.frame = b;
    _scrimGrad.frame = b;
    _timeLabel.frame = CGRectMake(10, b.size.height - 24, b.size.width - 20, 16);
    _spinner.center = CGPointMake(b.size.width / 2.0, b.size.height / 2.0);
    [self updateBorderPath];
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
    } else {
        _imageView.image = nil;
        _timeLabel.text = @"";
    }

    _busyScrim.hidden = !busy;
    if (busy) [_spinner startAnimating];
    else [_spinner stopAnimating];

    [self updateFocusStyling];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    CGAffineTransform target = highlighted ? CGAffineTransformMakeScale(0.96, 0.96) : [self restingTransform];
    [UIView animateWithDuration:0.12 animations:^{
        self.transform = target;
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
- (instancetype)initWithOpenedByGamepad:(BOOL)byGamepad;
@end

@implementation DmSaveStatesOverlayVC {
    UIView *_dismissArea;
    UIView *_fadeView;
    CAGradientLayer *_fadeGrad;
    UIVisualEffectView *_bannerCapsule;
    UILabel *_bannerLabel;
    UIView *_actionPillWrap;
    UIVisualEffectView *_actionPill;
    UIButton *_overwriteBtn;
    UIButton *_deleteBtn;
    UIScrollView *_scrollView;
    NSMutableArray<DmSaveSlotCardButton *> *_cards;
    int _busySlot;   // 0 = none
    NSString *_bannerText;
    BOOL _bannerError;

    // Gamepad navigation & inline action pill state
    BOOL _openedByGamepad;
    BOOL _inputHeld;
    int _focusIdx;          // -1 = no gamepad focus (touch mode until gamepad used)
    int _actionSlot;        // 0 = inline Overwrite/Delete pill hidden
    int _actionSel;         // 0 = Overwrite, 1 = Delete
    NSTimer *_padTimer;
    uint64_t _prevBtn;
    BOOL _pollReady;
    int _navDir;
    CFTimeInterval _navNextTime;
    CFTimeInterval _aDownTime;
    BOOL _aHoldFired;

    // Load transition origin & preview image (for full-screen ripple + state shift animation)
    CGPoint _loadOriginInWindow;
    BOOL _hasLoadOrigin;
    UIImage *_loadPreviewImage;
}

- (instancetype)initWithOpenedByGamepad:(BOOL)byGamepad {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _cards = [NSMutableArray array];
        _openedByGamepad = byGamepad;
        _focusIdx = -1;
    }
    return self;
}

- (instancetype)init {
    return [self initWithOpenedByGamepad:NO];
}

- (void)dealloc {
    [self stopGamepad];
}

- (UIButton *)makePillButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
    cfg.image = [UIImage systemImageNamed:symbol withConfiguration:symCfg];
    cfg.imagePadding = 5.0;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(8.0, 14.0, 8.0, 14.0);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *d = [incoming mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        return d;
    };
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    // Tap anywhere on the live game above the floating strip to dismiss (or close action pill first)
    _dismissArea = [[UIView alloc] initWithFrame:self.view.bounds];
    _dismissArea.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _dismissArea.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBackgroundTap)];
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
    _bannerCapsule.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _bannerCapsule.clipsToBounds = YES;
    _bannerCapsule.hidden = YES;
    _bannerCapsule.userInteractionEnabled = NO;
    _bannerLabel = [UILabel new];
    _bannerLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _bannerLabel.textColor = UIColor.whiteColor;
    [_bannerCapsule.contentView addSubview:_bannerLabel];
    [self.view addSubview:_bannerCapsule];

    // Sleek glass inline Overwrite / Delete action pill (opened by hold-A or X/Y on an occupied card)
    _actionPillWrap = [UIView new];
    _actionPillWrap.backgroundColor = UIColor.clearColor;
    _actionPillWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    _actionPillWrap.layer.shadowOpacity = 0.45f;
    _actionPillWrap.layer.shadowRadius = 12.0;
    _actionPillWrap.layer.shadowOffset = CGSizeMake(0, 4);
    _actionPillWrap.hidden = YES;
    _actionPill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _actionPill.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _actionPill.clipsToBounds = YES;
    [_actionPillWrap addSubview:_actionPill];
    _overwriteBtn = [self makePillButtonWithTitle:@"Overwrite" symbol:@"arrow.triangle.2.circlepath" action:@selector(actionOverwriteTapped)];
    _deleteBtn = [self makePillButtonWithTitle:@"Delete" symbol:@"trash" action:@selector(actionDeleteTapped)];
    [_actionPill.contentView addSubview:_overwriteBtn];
    [_actionPill.contentView addSubview:_deleteBtn];
    [self.view addSubview:_actionPillWrap];

    // Floating horizontal bottom strip
    _scrollView = [UIScrollView new];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.alwaysBounceHorizontal = YES;
    _scrollView.clipsToBounds = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_scrollView];

    [self reloadSlots];
    if (_openedByGamepad && _cards.count > 0) {
        _focusIdx = 0;
        [self syncFocusUIAnimated:NO];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startGamepad];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopGamepad];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutStrip];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

- (void)handleBackgroundTap {
    if (_actionSlot > 0) {
        [self closeActionPillAnimated:YES];
    } else {
        [self dismissOverlay];
    }
}

- (void)dismissOverlay {
    [self stopGamepad];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)startGamepad {
    if (!_inputHeld) {
        dm_ss_input_hold(1);
        _inputHeld = YES;
    }
    _pollReady = NO;
    _navDir = 0;
    _aDownTime = 0;
    _aHoldFired = NO;
    [_padTimer invalidate];
    __weak DmSaveStatesOverlayVC *weakSelf = self;
    _padTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf pollGamepad];
    }];
}

- (void)stopGamepad {
    [_padTimer invalidate];
    _padTimer = nil;
    if (_inputHeld) {
        dm_ss_input_hold(0);
        _inputHeld = NO;
    }
}

- (void)syncFocusUIAnimated:(BOOL)animated {
    for (int i = 0; i < (int)_cards.count; i++) {
        [_cards[i] setGamepadFocused:(i == _focusIdx) animated:animated];
    }
}

- (void)scrollToFocusedCardAnimated:(BOOL)animated {
    if (_focusIdx < 0 || _focusIdx >= (int)_cards.count) return;
    CGFloat viewW = _scrollView.bounds.size.width;
    CGFloat contentW = _scrollView.contentSize.width;
    if (viewW <= 0 || contentW <= viewW) return;
    DmSaveSlotCardButton *card = _cards[_focusIdx];
    CGFloat targetX = card.center.x - viewW / 2.0;
    CGFloat maxX = MAX(0.0, contentW - viewW);
    if (targetX < 0.0) targetX = 0.0;
    if (targetX > maxX) targetX = maxX;
    if (animated) {
        [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_scrollView.contentOffset = CGPointMake(targetX, 0);
        } completion:nil];
    } else {
        _scrollView.contentOffset = CGPointMake(targetX, 0);
    }
}

- (void)moveFocusBy:(int)delta {
    int count = (int)_cards.count;
    if (count == 0) return;
    int cur = _focusIdx < 0 ? 0 : _focusIdx;
    int next = cur + delta;
    if (next < 0) next = 0;
    if (next >= count) next = count - 1;
    if (next != _focusIdx) {
        _focusIdx = next;
        [self syncFocusUIAnimated:YES];
        [self scrollToFocusedCardAnimated:YES];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    }
}

- (void)syncActionPillStyling {
    UIButtonConfiguration *owCfg = _overwriteBtn.configuration;
    owCfg.baseForegroundColor = (_actionSel == 0) ? UIColor.blackColor : UIColor.whiteColor;
    owCfg.background.backgroundColor = (_actionSel == 0) ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.14];
    _overwriteBtn.configuration = owCfg;

    UIButtonConfiguration *delCfg = _deleteBtn.configuration;
    delCfg.baseForegroundColor = (_actionSel == 1) ? UIColor.whiteColor : [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
    delCfg.background.backgroundColor = (_actionSel == 1)
        ? [UIColor colorWithRed:0.88 green:0.16 blue:0.20 alpha:1.0]
        : [UIColor colorWithWhite:1 alpha:0.14];
    _deleteBtn.configuration = delCfg;
}

- (void)openActionPillForSlot:(int)slot {
    _actionSlot = slot;
    _actionSel = 0;
    [self syncActionPillStyling];
    _bannerCapsule.hidden = YES;
    _actionPillWrap.hidden = NO;
    [self layoutStrip];
    _actionPillWrap.alpha = 0.0;
    _actionPillWrap.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22
                          delay:0.0
         usingSpringWithDamping:0.85
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_actionPillWrap.alpha = 1.0;
        self->_actionPillWrap.transform = CGAffineTransformIdentity;
    } completion:nil];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
}

- (void)closeActionPillAnimated:(BOOL)animated {
    if (_actionSlot == 0) return;
    _actionSlot = 0;
    if (animated) {
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_actionPillWrap.alpha = 0.0;
            self->_actionPillWrap.transform = CGAffineTransformMakeScale(0.94, 0.94);
        } completion:^(BOOL finished) {
            (void)finished;
            if (self->_actionSlot == 0) {
                self->_actionPillWrap.hidden = YES;
                self->_actionPillWrap.transform = CGAffineTransformIdentity;
                self->_actionPillWrap.alpha = 1.0;
                self->_bannerCapsule.hidden = (self->_bannerText.length == 0);
                [self layoutStrip];
            }
        }];
    } else {
        _actionPillWrap.hidden = YES;
        _actionPillWrap.transform = CGAffineTransformIdentity;
        _actionPillWrap.alpha = 1.0;
        _bannerCapsule.hidden = (_bannerText.length == 0);
        [self layoutStrip];
    }
}

- (void)actionOverwriteTapped {
    int slot = _actionSlot;
    [self closeActionPillAnimated:YES];
    if (slot > 0) [self saveSlot:slot];
}

- (void)actionDeleteTapped {
    int slot = _actionSlot;
    [self closeActionPillAnimated:YES];
    if (slot > 0) [self deleteSlot:slot];
}

- (void)pollGamepad {
    uint64_t b = 0;
    int32_t axes[4] = {0, 0, 0, 0};
    dm_ss_input_peek(&b, axes);

    CFTimeInterval now = CACurrentMediaTime();
    if (!_pollReady) {
        _prevBtn = b;
        _pollReady = YES;
        return;
    }

    uint64_t pressed = b & ~_prevBtn;
    uint64_t released = ~b & _prevBtn;
    _prevBtn = b;

    if (_cards.count == 0) {
        if (pressed & kSsBtnB) [self dismissOverlay];
        return;
    }

    int hDir = 0;
    if ((b & kSsBtnLeft) || axes[0] < -14000) hDir = -1;
    else if ((b & kSsBtnRight) || axes[0] > 14000) hDir = 1;
    int vDir = 0;
    if ((b & kSsBtnUp) || axes[1] > 14000) vDir = -1;
    else if ((b & kSsBtnDown) || axes[1] < -14000) vDir = 1;

    // Drive inline Overwrite / Delete action pill when open
    if (_actionSlot > 0) {
        int dir = hDir ? hDir : vDir;
        if (dir != 0) {
            if (dir != _navDir) {
                _navDir = dir;
                _navNextTime = now + 0.30;
                _actionSel = (_actionSel == 0) ? 1 : 0;
                [self syncActionPillStyling];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            } else if (now >= _navNextTime) {
                _navNextTime = now + 0.16;
                _actionSel = (_actionSel == 0) ? 1 : 0;
                [self syncActionPillStyling];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            }
        } else {
            _navDir = 0;
        }

        if (pressed & kSsBtnB) {
            [self closeActionPillAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (pressed & kSsBtnA) {
            int slot = _actionSlot;
            int choice = _actionSel;
            [self closeActionPillAnimated:YES];
            if (choice == 0) [self saveSlot:slot];
            else [self deleteSlot:slot];
            return;
        }
        return;
    }

    // Horizontal strip navigation
    if (hDir != 0) {
        if (_focusIdx < 0) {
            _focusIdx = 0;
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
        } else if (hDir != _navDir) {
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self moveFocusBy:hDir];
        } else if (now >= _navNextTime) {
            _navNextTime = now + 0.14;
            [self moveFocusBy:hDir];
        }
    } else {
        _navDir = 0;
    }

    if (pressed & kSsBtnB) {
        [self dismissOverlay];
        return;
    }

    // X or Y opens inline Overwrite / Delete pill on the focused occupied card
    if (pressed & (kSsBtnX | kSsBtnY)) {
        if (_focusIdx < 0) {
            _focusIdx = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
        }
        if (_focusIdx >= 0 && _focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied && _busySlot == 0) {
            [self openActionPillForSlot:_cards[_focusIdx].info.slot];
        }
        return;
    }

    // A: immediate save on "+", or short-press resume / 0.42s hold for Overwrite/Delete on occupied card
    if (pressed & kSsBtnA) {
        if (_focusIdx < 0) {
            _focusIdx = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (_focusIdx < (int)_cards.count) {
            dm_ss_slot_info_t info = _cards[_focusIdx].info;
            if (!info.occupied) {
                [self saveSlot:info.slot];
                _aDownTime = 0;
                _aHoldFired = NO;
            } else {
                _aDownTime = now;
                _aHoldFired = NO;
            }
        }
    }

    if (_aDownTime > 0 && !_aHoldFired && (b & kSsBtnA) && (now - _aDownTime >= 0.42)) {
        _aHoldFired = YES;
        _aDownTime = 0;
        if (_focusIdx >= 0 && _focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied && _busySlot == 0) {
            [self openActionPillForSlot:_cards[_focusIdx].info.slot];
        }
    }

    if (released & kSsBtnA) {
        if (_aDownTime > 0 && !_aHoldFired) {
            _aDownTime = 0;
            if (_focusIdx >= 0 && _focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied) {
                [self loadSlot:_cards[_focusIdx].info.slot];
            }
        }
        _aDownTime = 0;
        _aHoldFired = NO;
    }
}

- (void)setBanner:(NSString *)text error:(BOOL)isError {
    _bannerText = text;
    _bannerError = isError;
    if (text.length && _actionSlot == 0) {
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
    CGFloat bottomPad = MAX(safe.bottom, 10.0);
    CGFloat leadPad = MAX(safe.left, 18.0);
    CGFloat trailPad = MAX(safe.right, 18.0);
    CGFloat spacing = 12.0;
    CGFloat vPad = 10.0;

    CGFloat fadeH = cardH + 120.0;
    _fadeView.frame = CGRectMake(0, b.size.height - fadeH, b.size.width, fadeH);
    _fadeGrad.frame = _fadeView.bounds;

    CGFloat scrollH = cardH + vPad * 2.0;
    CGFloat scrollY = b.size.height - bottomPad - scrollH;
    _scrollView.frame = CGRectMake(0, scrollY, b.size.width, scrollH);

    CGFloat x = leadPad;
    for (DmSaveSlotCardButton *card in _cards) {
        // Use bounds + center so 1.04x focus transform stays cleanly centered without frame distortion
        card.bounds = CGRectMake(0, 0, cardW, cardH);
        card.center = CGPointMake(x + cardW / 2.0, vPad + cardH / 2.0);
        x += cardW + spacing;
    }
    if (_cards.count > 0) x -= spacing;
    _scrollView.contentSize = CGSizeMake(MAX(x + trailPad, b.size.width), scrollH);

    if (!_actionPillWrap.hidden) {
        [_overwriteBtn sizeToFit];
        [_deleteBtn sizeToFit];
        CGFloat pad = 6.0, gap = 8.0;
        CGFloat owW = ceil(_overwriteBtn.bounds.size.width);
        CGFloat delW = ceil(_deleteBtn.bounds.size.width);
        CGFloat btnH = ceil(MAX(_overwriteBtn.bounds.size.height, _deleteBtn.bounds.size.height));
        CGFloat pillW = pad + owW + gap + delW + pad;
        CGFloat pillH = pad * 2.0 + btnH;
        _actionPillWrap.bounds = CGRectMake(0, 0, pillW, pillH);
        _actionPillWrap.center = CGPointMake(leadPad + pillW / 2.0, scrollY - 10.0 - pillH / 2.0);
        _actionPill.frame = _actionPillWrap.bounds;
        _actionPill.layer.cornerRadius = pillH / 2.0;
        _overwriteBtn.frame = CGRectMake(pad, pad, owW, btnH);
        _deleteBtn.frame = CGRectMake(pad + owW + gap, pad, delW, btnH);
        _actionPillWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_actionPillWrap.bounds cornerRadius:pillH / 2.0].CGPath;
    } else if (!_bannerCapsule.hidden) {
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

    if (_cards.count == 0) {
        _focusIdx = -1;
    } else if (_focusIdx >= (int)_cards.count) {
        _focusIdx = (int)_cards.count - 1;
    }
    if (_actionSlot > 0) {
        BOOL stillOccupied = NO;
        for (int i = 0; i < nOcc; i++) if (occupied[i].slot == _actionSlot) stillOccupied = YES;
        if (!stillOccupied) [self closeActionPillAnimated:NO];
    }

    [self layoutStrip];
    [self syncFocusUIAnimated:NO];
}

static CALayer *dm_ss_find_metal_layer(CALayer *layer) {
    if (!layer) return nil;
    if ([layer isKindOfClass:[CAMetalLayer class]] && layer.bounds.size.width > 1.0 && layer.bounds.size.height > 1.0) {
        return layer;
    }
    for (CALayer *sub in layer.sublayers) {
        CALayer *hit = dm_ss_find_metal_layer(sub);
        if (hit) return hit;
    }
    return nil;
}

- (CGRect)gameViewportRectInView:(UIView *)targetView {
    UIWindow *win = self.view.window;
    CALayer *ml = win ? dm_ss_find_metal_layer(win.rootViewController.view.layer) : nil;
    if (ml && targetView) {
        CGRect r = [targetView.layer convertRect:ml.bounds fromLayer:ml];
        if (!CGRectIsEmpty(r) && !CGRectIsInfinite(r) && r.size.width > 40.0 && r.size.height > 40.0) {
            return r;
        }
    }
    return targetView ? targetView.bounds : self.view.bounds;
}

- (DmSaveSlotCardButton *)cardForSlot:(int)slot {
    for (DmSaveSlotCardButton *card in _cards) {
        if (card.info.slot == slot) return card;
    }
    return nil;
}

// Apple-screenshot-style capture animation: crisp shutter flash over the live game viewport,
// brief lifted-frame beat, then spring swoop directly into the saved slot card in the bottom strip.
- (void)playSaveScreenshotAnimationForSlot:(int)slot {
    DmSaveSlotCardButton *destCard = [self cardForSlot:slot];
    if (!destCard) return;
    [self.view layoutIfNeeded];

    CGRect gameRect = [self gameViewportRectInView:self.view];
    CGRect destRect = [self.view convertRect:destCard.bounds fromView:destCard];
    UIImage *thumb = destCard.info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(destCard.info.thumb_path)] : nil;

    // 1. Crisp shutter flash confined to the live game viewport
    UIView *flash = [[UIView alloc] initWithFrame:gameRect];
    flash.backgroundColor = UIColor.whiteColor;
    flash.alpha = 0.85;
    flash.userInteractionEnabled = NO;
    [self.view addSubview:flash];
    [UIView animateWithDuration:0.20 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flash.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        [flash removeFromSuperview];
    }];

    // 2. Floating screenshot card that pops inward (Apple screenshot lift) and swoops into the slot
    UIView *flyWrap = [[UIView alloc] initWithFrame:gameRect];
    flyWrap.userInteractionEnabled = NO;
    flyWrap.backgroundColor = UIColor.clearColor;
    flyWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    flyWrap.layer.shadowOpacity = 0.0f;
    flyWrap.layer.shadowRadius = 18.0;
    flyWrap.layer.shadowOffset = CGSizeMake(0, 8);

    UIImageView *flyImg = [[UIImageView alloc] initWithFrame:flyWrap.bounds];
    flyImg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    flyImg.contentMode = UIViewContentModeScaleAspectFill;
    flyImg.clipsToBounds = YES;
    flyImg.image = thumb;
    flyImg.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    flyImg.layer.cornerRadius = 0.0;
    flyImg.layer.cornerCurve = kCACornerCurveContinuous;
    flyImg.layer.borderColor = UIColor.whiteColor.CGColor;
    flyImg.layer.borderWidth = 3.5;
    [flyWrap addSubview:flyImg];
    [self.view addSubview:flyWrap];

    // Hold the destination card invisible until the swooping screenshot lands in it
    destCard.alpha = 0.0;

    CGFloat insetX = MIN(18.0, gameRect.size.width * 0.04);
    CGFloat insetY = MIN(18.0, gameRect.size.height * 0.04);
    CGRect liftedRect = CGRectInset(gameRect, insetX, insetY);

    [UIView animateWithDuration:0.13 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flyWrap.frame = liftedRect;
        flyWrap.layer.shadowOpacity = 0.42f;
        flyImg.layer.cornerRadius = 18.0;
    } completion:^(BOOL f1) {
        (void)f1;
        [UIView animateWithDuration:0.42
                              delay:0.03
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.35
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            flyWrap.frame = destRect;
            flyWrap.layer.shadowRadius = 12.0;
            flyWrap.layer.shadowOffset = CGSizeMake(0, 6);
            flyImg.layer.cornerRadius = 14.0;
            flyImg.layer.borderWidth = 1.0;
            flyImg.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
        } completion:^(BOOL f2) {
            (void)f2;
            destCard.alpha = 1.0;
            [flyWrap removeFromSuperview];
            CGAffineTransform rest = [destCard restingTransform];
            destCard.transform = CGAffineTransformScale(rest, 1.035, 1.035);
            [UIView animateWithDuration:0.18
                                  delay:0.0
                 usingSpringWithDamping:0.75
                  initialSpringVelocity:0.0
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                destCard.transform = rest;
            } completion:nil];
        }];
    }];
}

// Subtle full-screen ripple wave + soft visual shift into the newly restored game state.
// Hosted directly on the UIWindow so it flows smoothly across the entire screen as the strip dismisses.
- (void)playLoadRippleAnimation {
    UIWindow *win = self.view.window;
    if (!win) return;

    CGRect winBounds = win.bounds;
    CGRect gameRect = [self gameViewportRectInView:win];
    CGPoint origin = _hasLoadOrigin ? _loadOriginInWindow : CGPointMake(CGRectGetMidX(gameRect), CGRectGetMidY(gameRect));
    UIImage *previewImg = _loadPreviewImage;
    _hasLoadOrigin = NO;
    _loadPreviewImage = nil;

    UIView *fxHost = [[UIView alloc] initWithFrame:winBounds];
    fxHost.userInteractionEnabled = NO;
    fxHost.backgroundColor = UIColor.clearColor;
    fxHost.clipsToBounds = YES;
    [win addSubview:fxHost];

    // Maximum radius needed to sweep cleanly past the farthest corner of the entire screen
    CGFloat dx = MAX(origin.x, winBounds.size.width - origin.x);
    CGFloat dy = MAX(origin.y, winBounds.size.height - origin.y);
    CGFloat maxR = hypot(dx, dy) * 1.12;
    CAMediaTimingFunction *easeOut = [CAMediaTimingFunction functionWithControlPoints:0.16f :1.0f :0.30f :1.0f];

    // 1. Subtle shift-over veil over the game viewport: cross-dissolves + settles from a micro-zoom/drift
    //    into the live restored frame so it visually locks into the loaded state.
    if (previewImg) {
        UIImageView *veil = [[UIImageView alloc] initWithFrame:gameRect];
        veil.contentMode = UIViewContentModeScaleAspectFill;
        veil.clipsToBounds = YES;
        veil.image = previewImg;
        veil.alpha = 0.58;
        veil.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(1.032, 1.032), CGAffineTransformMakeTranslation(0, 6.0));
        [fxHost addSubview:veil];

        // Gentle brightness pulse as the live frame takes over
        UIView *shimmer = [[UIView alloc] initWithFrame:gameRect];
        shimmer.backgroundColor = [UIColor colorWithRed:0.86 green:0.95 blue:1.0 alpha:0.14];
        shimmer.alpha = 1.0;
        [fxHost addSubview:shimmer];

        [UIView animateWithDuration:0.40 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            veil.transform = CGAffineTransformIdentity;
            veil.alpha = 0.0;
            shimmer.alpha = 0.0;
        } completion:^(BOOL finished) {
            (void)finished;
            [veil removeFromSuperview];
            [shimmer removeFromSuperview];
        }];
    }

    // 2. Two delicate concentric luminous ripple waves sweeping across the entire screen
    void (^spawnRing)(CFTimeInterval, CFTimeInterval, CGFloat, CGFloat, CGFloat, UIColor *) =
        ^(CFTimeInterval delay, CFTimeInterval dur, CGFloat startW, CGFloat endW, CGFloat peakAlpha, UIColor *tint) {
        CAShapeLayer *ring = [CAShapeLayer layer];
        ring.frame = winBounds;
        ring.fillColor = UIColor.clearColor.CGColor;
        ring.strokeColor = tint.CGColor;
        ring.lineWidth = startW;
        ring.opacity = 0.0f;
        ring.shadowColor = tint.CGColor;
        ring.shadowOpacity = 0.55f;
        ring.shadowRadius = 14.0;
        ring.shadowOffset = CGSizeZero;

        CGRect r0 = CGRectMake(origin.x - 16.0, origin.y - 16.0, 32.0, 32.0);
        CGRect r1 = CGRectMake(origin.x - maxR, origin.y - maxR, maxR * 2.0, maxR * 2.0);
        CGPathRef p0 = [UIBezierPath bezierPathWithOvalInRect:r0].CGPath;
        CGPathRef p1 = [UIBezierPath bezierPathWithOvalInRect:r1].CGPath;
        ring.path = p1;
        [fxHost.layer addSublayer:ring];

        CFTimeInterval begin = CACurrentMediaTime() + delay;

        CABasicAnimation *pathAnim = [CABasicAnimation animationWithKeyPath:@"path"];
        pathAnim.fromValue = (__bridge id)p0;
        pathAnim.toValue = (__bridge id)p1;

        CABasicAnimation *widthAnim = [CABasicAnimation animationWithKeyPath:@"lineWidth"];
        widthAnim.fromValue = @(startW);
        widthAnim.toValue = @(endW);

        CAKeyframeAnimation *opAnim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        opAnim.values = @[@(0.0), @(peakAlpha), @(peakAlpha * 0.65), @(0.0)];
        opAnim.keyTimes = @[@(0.0), @(0.14), @(0.55), @(1.0)];

        CAAnimationGroup *grp = [CAAnimationGroup animation];
        grp.animations = @[pathAnim, widthAnim, opAnim];
        grp.duration = dur;
        grp.beginTime = begin;
        grp.timingFunction = easeOut;
        grp.fillMode = kCAFillModeBoth;
        grp.removedOnCompletion = NO;
        [ring addAnimation:grp forKey:@"ssRipple"];
    };

    spawnRing(0.00, 0.58, 30.0, 2.0, 0.36, [UIColor colorWithRed:0.88 green:0.96 blue:1.0 alpha:1.0]);
    spawnRing(0.08, 0.56, 14.0, 1.0, 0.22, UIColor.whiteColor);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.70 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [fxHost removeFromSuperview];
    });
}

static void ss_ios_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    DmSaveStatesOverlayVC *vc = (__bridge_transfer DmSaveStatesOverlayVC *)user;
    NSString *text = msg && *msg ? @(msg) : (ok ? @"" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        vc->_busySlot = 0;
        if (is_load) {
            if (ok) {
                [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
                [vc playLoadRippleAnimation];
                [vc dismissOverlay];
            } else {
                vc->_hasLoadOrigin = NO;
                vc->_loadPreviewImage = nil;
                [vc setBanner:text error:YES];
                [vc reloadSlots];
                [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
            }
        } else {
            [vc setBanner:(ok ? nil : text) error:!ok];
            [vc reloadSlots];
            if (ok) {
                [vc playSaveScreenshotAnimationForSlot:slot];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            } else {
                [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
            }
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
    DmSaveSlotCardButton *srcCard = [self cardForSlot:slot];
    UIWindow *win = self.view.window;
    if (srcCard && win) {
        _loadOriginInWindow = [win convertPoint:CGPointMake(CGRectGetMidX(srcCard.bounds), CGRectGetMidY(srcCard.bounds)) fromView:srcCard];
        _hasLoadOrigin = YES;
        _loadPreviewImage = srcCard.info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(srcCard.info.thumb_path)] : nil;
    } else {
        _hasLoadOrigin = NO;
        _loadPreviewImage = nil;
    }
    _busySlot = slot;
    [self setBanner:nil error:NO];
    [self reloadSlots];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    if (!dm_ss_request_load(slot, ss_ios_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _busySlot = 0;
        _hasLoadOrigin = NO;
        _loadPreviewImage = nil;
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

static __weak DmSaveStatesOverlayVC *g_ss_presented_vc = nil;

static void dm_savestates_present_internal(UIViewController *vc, BOOL byGamepad) {
    if (!vc || vc.presentedViewController) return;
    DmSaveStatesOverlayVC *overlay = [[DmSaveStatesOverlayVC alloc] initWithOpenedByGamepad:byGamepad];
    g_ss_presented_vc = overlay;
    [vc presentViewController:overlay animated:YES completion:nil];
}

void dm_savestates_present_vc(void *hostVC, const char *title) {
    (void)title;
    UIViewController *vc = (__bridge UIViewController *)hostVC;
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        dm_savestates_present_internal(vc, NO);
    });
}

void dm_savestates_toggle_vc(void *hostVC, const char *title) {
    (void)title;
    UIViewController *vc = (__bridge UIViewController *)hostVC;
    if (!vc) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        DmSaveStatesOverlayVC *active = g_ss_presented_vc;
        if (active && active.presentingViewController) {
            g_ss_presented_vc = nil;
            [active dismissOverlay];
        } else {
            dm_savestates_present_internal(vc, YES);
        }
    });
}
