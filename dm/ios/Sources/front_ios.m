// iOS front end (the iOS implementation of front.h): a centered game-profile-aspect Metal view + a full-screen virtual gamepad layer (DmGamepad.m, controls drawn over the picture).
// Portrait, and an iPhone Duo half folded over a horizontal fold, put the picture in the upper area and every control in the lower one (dm_split_layout.h, from
// nxnative e2fadf22); the live Odyssey camera/HUD follows the picture area's aspect. Landscape keeps the controls over a full-screen picture.
// The host runs on the big-stack thread started by main.m; front_run runs the guest directly on the calling thread.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <AVFAudio/AVFAudio.h>
#include <errno.h>
#include "front.h"
#include "hle.h"
#include "dm.h"
#include "game_profile.h"
#include "dm_display_geometry.h"
#include "dm_split_layout.h"
#include "odyssey_display.h"
#import "DmControllerFeedback.h"
#import "DmCloudSave.h"
#import "DmMotion.h"
#import "DmFPSOverlay.h"
#import "DmSaveStatesOverlay.h"
#include "hle_savestate.h"

UIView *dm_gamepad_view(CGRect frame);
void dm_gamepad_reset(void);
void dm_gamepad_geometry_changed(void);
void dm_gamepad_arrange(UIView *view, dm_split_layout layout);
static void front_ios_layout_log(dm_split_layout layout, NSInteger hinge, BOOL partiallyOpen, NSString *regions, CGRect game);
void mtl_present_geometry_changed(void);
void front_ios_boot(void);
int front_ios_boot_ok(void);

static CAMetalLayer *g_layer;
static void front_ios_power_watch(void);
static void front_ios_audio_watch(void);
static DmFPSOverlay *front_ios_fps_label(void);

@interface DmGameView : UIView
@end
@implementation DmGameView {
    dm_display_geometry _geometry;
}
+ (Class)layerClass { return CAMetalLayer.class; }
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        CAMetalLayer *l = (CAMetalLayer *)self.layer;
        l.device = MTLCreateSystemDefaultDevice(); l.pixelFormat = MTLPixelFormatBGRA8Unorm;
        l.framebufferOnly = NO; l.opaque = YES;
        self.backgroundColor = UIColor.blackColor;
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if (!self.window) return;
    double w=self.bounds.size.width, h=self.bounds.size.height;
    if (!isfinite(w) || !isfinite(h) || w<=0 || h<=0) return;
    dm_display_geometry next=dm_display_make(w,h,self.window.screen.nativeScale,w/h);
    if (!next.valid) return; // UIKit may report zero intermediate bounds during a display switch.
    CAMetalLayer *l = (CAMetalLayer *)self.layer;
    if (dm_display_drawable_changed(_geometry,next)) {
        // No Metal waits on UIKit. The renderer drops owned interpolation
        // history; the next source frame continues the existing guest session.
        dm_gamepad_geometry_changed();
        mtl_present_geometry_changed();
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        l.contentsScale=next.scale;
        l.drawableSize=CGSizeMake(next.pixel_width,next.pixel_height);
        [CATransaction commit];
        _geometry=next;
    }
}
- (void)didMoveToWindow { [super didMoveToWindow]; [self setNeedsLayout]; }
@end

// The root view reads UIKit's division regions (an iPhone Duo's fold, iOS 27.1) in updateConstraints, which registers it for UIKit's automatic invalidation
// when the regions change, and lays out again
@interface DmRootView : UIView
@end
@implementation DmRootView
+ (BOOL)requiresConstraintBasedLayout { return YES; }
- (void)updateConstraints {
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        [self reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive];
        [self setNeedsLayout];
    }
#endif
    [super updateConstraints];
}
@end

@interface DmRootVC : UIViewController
@property (nonatomic, strong) DmGameView *game;
@property (nonatomic, strong) UIView *pad;
@property (nonatomic, strong) DmFPSOverlay *fps;
@property BOOL preparingSave;
@property (nonatomic) BOOL partiallyOpen;          // an iPhone Duo's hinge half open (UIHingeInteraction, iOS 27.1)
@property (nonatomic) NSInteger hingeStatus;        // UIHingeStatus; 0 (unknown) without a hinge
@property (nonatomic, copy) NSString *regionLog;    // the division regions of the last layout, for the log line
@end
static __weak DmRootVC *g_root;
@implementation DmRootVC
- (void)loadView { self.view = [DmRootView new]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        __weak DmRootVC *weakSelf = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            (void)interaction; [weakSelf hingeChanged:update.hinge];
        }]];
    }
#endif
    front_ios_power_watch();
    if (!front_ios_boot_ok()) {   // No game files: show a hint and do not start the host
        UILabel *lb = [[UILabel alloc] initWithFrame:CGRectInset(self.view.bounds, 40, 40)];
        lb.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        lb.numberOfLines = 0; lb.textAlignment = NSTextAlignmentCenter; lb.textColor = UIColor.whiteColor;
        lb.text = @"Game files not found.\nPut the RomFS folder into this App's Documents as \"romfs\" (Files app), then restart.";
        [self.view addSubview:lb]; return;
    }
    front_ios_audio_watch();
    self.game = [[DmGameView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:self.game];
    g_layer = (CAMetalLayer *)self.game.layer;
    self.pad = dm_gamepad_view(self.view.bounds);
    self.pad.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:self.pad];
    dm_motion_body(self.pad);   // full screen over the picture: iOS 27+ motion arrives in its frame
    dm_controller_feedback_focus(UIApplication.sharedApplication.applicationState==UIApplicationStateActive);
    self.fps = front_ios_fps_label();   // above the pad, which hides while a controller is connected
    if (self.fps) [self.view addSubview:self.fps];
}
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1)) {
    NSInteger status = hinge ? hinge.status : UIHingeStatusUnknown;
    if (self.hingeStatus != status) { self.hingeStatus = status; LOG("front end: Duo hinge status %ld, angle %.3f", (long)status, hinge.angle); }
    self.partiallyOpen = status == UIHingeStatusPartiallyOpen;
    [self.view setNeedsUpdateConstraints];
    [self.view setNeedsLayout];
}
#endif
// UIKit's division region (an iPhone Duo's fold, including its interactive margins; iOS 27.1) when it crosses the view horizontally, else CGRectNull
- (CGRect)divisionInBounds:(CGRect)b {
    CGRect division = CGRectNull;
    NSMutableArray<NSString *> *log = [NSMutableArray array];
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
            CGRect f = region.frame;
            [log addObject:[NSString stringWithFormat:@"%@ active=%d", NSStringFromCGRect(f), region.isActive]];
            dm_display_rect d = dm_split_horizontal_division(b.size.width, b.size.height, (dm_display_rect){f.origin.x, f.origin.y, f.size.width, f.size.height});
            if (CGRectIsNull(division) && d.width > 0) division = CGRectMake(d.x, d.y, d.width, d.height);
        }
    }
#endif
    self.regionLog = log.count ? [log componentsJoinedByString:@", "] : @"none";
    (void)b; return division;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds; if (!self.game) return;
    dm_motion_orientation(self.view.window.windowScene.effectiveGeometry.interfaceOrientation);
    UIEdgeInsets safe=self.view.safeAreaInsets;
    CGRect division=[self divisionInBounds:b];
    BOOL duo=b.size.height>b.size.width && (self.hingeStatus!=0 || !CGRectIsNull(division));
    dm_split_layout layout=dm_split_make(b.size.width,b.size.height,(dm_split_insets){safe.top,safe.left,safe.bottom,safe.right},duo,self.partiallyOpen,
        !CGRectIsNull(division),CGRectIsNull(division) ? (dm_display_rect){0,0,0,0} : (dm_display_rect){division.origin.x,division.origin.y,division.size.width,division.size.height});
    if (!layout.valid) return;
    BOOL folded = (self.hingeStatus == 1) || (!layout.separated && dm_split_is_duo_cover_landscape(b.size.width, b.size.height));
    layout = dm_split_apply_folded(layout, folded);
    // The live camera/HUD follows the picture area: the whole view in the overlay, the upper area in the split (about 1.47:1 on a half-folded Duo)
    dm_display_rect area=layout.picture; dm_split_insets inset=layout.picture_insets;
    dm_odyssey_display_geometry(area.width,area.height,inset.top,inset.left,inset.bottom,inset.right);
    dm_display_geometry geometry=dm_display_make(area.width,area.height,1,dm_odyssey_display_scene_aspect());
    if (!geometry.valid) return;
    dm_display_rect p=geometry.picture;
    self.game.frame = CGRectMake(area.x+p.x,area.y+p.y,p.width,p.height);
    self.pad.frame=b;
    dm_gamepad_arrange(self.pad,layout);   // controls in the controls rectangle; a new arrangement releases held touches
    [self.game setNeedsLayout]; // Display scale can change without a point-size change.
    [self.fps placeInBounds:CGRectMake(area.x,area.y,area.width,area.height) safeArea:UIEdgeInsetsMake(inset.top,inset.left,inset.bottom,inset.right)];   // the picture's safe top-left
    front_ios_layout_log(layout,self.hingeStatus,self.partiallyOpen,self.regionLog,self.game.frame);
}
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange]; [self.view setNeedsLayout]; [self.pad setNeedsLayout];
}
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    dm_gamepad_geometry_changed();
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        (void)context; [self.view setNeedsLayout];
    }];
}
- (void)viewDidAppear:(BOOL)a {
    [super viewDidAppear:a]; UIApplication.sharedApplication.idleTimerDisabled = YES;
    dm_motion_orientation(self.view.window.windowScene.effectiveGeometry.interfaceOrientation);
    if (self.preparingSave || !front_ios_boot_ok()) return;
    self.preparingSave = YES;
    dm_ss_register_toggle_cb(front_savestates_toggle);
    // Import cloud progress before dm_main mounts or opens any save files.
    if ([DmCloudSave enabled]) [[DmCloudSave shared] prepareForController:self completion:^{front_ios_boot();}];
    else front_ios_boot();
}
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }   // Edge gestures need two swipes, to avoid accidental exits
- (BOOL)prefersStatusBarHidden { return YES; }
// Every orientation the Info.plist allows (landscape on an iPhone, all four on an iPad); a Duo's inner display can still present a portrait scene, which splits
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
@end
UIViewController *front_ios_root(void) { DmRootVC *root=[DmRootVC new]; g_root=root; return root; }
static NSString *g_layout_log;
static void front_ios_layout_log(dm_split_layout l, NSInteger hinge, BOOL partiallyOpen, NSString *regions, CGRect game) {   // one log line per distinct layout
    NSString *line = [NSString stringWithFormat:@"%s, hinge %ld%s%s, divisions %@, picture area {{%g, %g}, {%g, %g}}, game %@, controls {{%g, %g}, {%g, %g}}",
        l.separated ? "split" : "overlay", (long)hinge, partiallyOpen ? " (half open)" : "", l.folded ? " (folded)" : "", regions ?: @"none",
        l.picture.x, l.picture.y, l.picture.width, l.picture.height, NSStringFromCGRect(game), l.controls.x, l.controls.y, l.controls.width, l.controls.height];
    if ([line isEqualToString:g_layout_log]) return;
    g_layout_log = line; LOG("front end: layout %s", line.UTF8String);
}

// Thermal state and screen brightness for the power and present rows every 300 frames (hle_nvn.c; its weak defaults return -1 on the Mac). thermalState: 0 nominal, 1 fair, 2 serious, 3 critical.
// Brightness is read on the main thread at start and on each change; every change of the thermal state and of Low Power Mode (which lowers the CPU clock) is logged with the time since launch
static _Atomic double g_brightness = -1;
int dm_thermal_now(void) { return (int)NSProcessInfo.processInfo.thermalState; }
double dm_brightness_now(void) { return g_brightness; }
static void front_ios_power_watch(void) {
    g_brightness = UIScreen.mainScreen.brightness;
    [NSNotificationCenter.defaultCenter addObserverForName:UIScreenBrightnessDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; g_brightness = UIScreen.mainScreen.brightness; }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n; LOG("front end: thermal state → %d (%.0f s after launch)", dm_thermal_now(), (now_ns() - g_t0_ns) / 1e9); }];
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoPowerStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n; LOG("front end: Low Power Mode → %s (%.0f s after launch)", NSProcessInfo.processInfo.lowPowerModeEnabled ? "on" : "off", (now_ns() - g_t0_ns) / 1e9); }];
    LOG("front end: thermal state %d, brightness %.2f, Low Power Mode %s", dm_thermal_now(), g_brightness, NSProcessInfo.processInfo.lowPowerModeEnabled ? "on" : "off");
}

// Frame-rate counter: the frames put on screen in the last second (nvn_mtl.m counts them for NVN and for the Vulkan layer alike; frames the display link merged away are not counted).
// Build/environment selects initial visibility; app-local tap preference then persists. Hidden text keeps its small reveal target.
uint64_t mtl_present_count(void);
uint64_t mtl_framegen_generated_count(void);
static DmFPSOverlay *front_ios_fps_label(void) {
    const char *e = getenv("DM_SHOW_FPS");
    BOOL visible = e ? atoi(e) != 0 : [[NSBundle.mainBundle objectForInfoDictionaryKey:@"DMShowFPS"] boolValue];
    // Always retain the small interactive corner, including when initially off.
    return [[DmFPSOverlay alloc] initWithPresentedFrames:^{ return mtl_present_count(); }
        generatedFrames:^{ return mtl_framegen_generated_count(); } initiallyVisible:visible];
}

void *front_metal_layer(void) { return (__bridge void *)g_layer; }
void front_run(void (*guest)(void)) {
    // The early preload can finish after UIKit's first layout. Apply the paired
    // adapter's readiness before starting the guest, with no graphics work here.
    void (^refresh)(void)=^{ [g_root.view setNeedsLayout]; [g_root.view layoutIfNeeded]; };
    if (NSThread.isMainThread) refresh(); else dispatch_sync(dispatch_get_main_queue(),refresh);
    guest(); // Already on main.m's big-stack thread.
}

// Software keyboard: show a UIAlertController on the main thread, the calling thread waits for the result
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap) {
    (void)max_chars;
    if (!g_layer) return -1;
    __block int r = 0; __block NSString *text = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSString *t = title && *title ? @(title) : @"", *m = [NSString stringWithFormat:@"%s%s%s", sub ? sub : "", sub && *sub && guide && *guide ? "\n" : "", guide ? guide : ""];
    NSString *init = initial ? @(initial) : @"", *ph = guide ? @(guide) : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:t message:m preferredStyle:UIAlertControllerStyleAlert];
        [ac addTextFieldWithConfigurationHandler:^(UITextField *f) { f.text = init; f.placeholder = ph; }];
        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { (void)x; r = 1; text = ac.textFields.firstObject.text; dispatch_semaphore_signal(done); }]];
        [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { (void)x; dispatch_semaphore_signal(done); }]];
        UIViewController *vc = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) if ([s isKindOfClass:UIWindowScene.class]) for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) vc = w.rootViewController;
        if (!vc) { dispatch_semaphore_signal(done); return; }
        [vc presentViewController:ac animated:YES completion:nil];
    });
    // The guest clock keeps running meanwhile, as on the Switch (hle_swkbd.c): a freeze here as well stopped Octopath Traveler 0's frame loop for as long as the box was up and made its sound stutter
    // (4,977 ms and 2,577 ms frames, 5,181 wakeups a second). The inline keyboard freezes around its own call (hle_swkbd.c)
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (!r) return 0;
    snprintf(out, out_cap, "%s", text.UTF8String ? text.UTF8String : "");
    return 1;
}

void front_savestates_open(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_savestates_open(); }); return; }
    if (!g_root) return;
    dm_gamepad_reset();
    NSString *title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Save States";
    dm_savestates_present_vc((__bridge void *)g_root, title.UTF8String);
}

void front_savestates_toggle(void) {
    if (![NSThread isMainThread]) { dispatch_async(dispatch_get_main_queue(), ^{ front_savestates_toggle(); }); return; }
    if (!g_root) return;
    NSString *title = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: @"Save States";
    dm_savestates_toggle_vc((__bridge void *)g_root, title.UTF8String);
}

// Save write failed (most likely the phone's storage is full): show a notice on the main thread without blocking the game. hle_fs.c calls this when a save transaction is refused or a mount has to fall back to read-only;
// the iOS front end used not to implement it, so there was only a log line and the player never learned that progress was not being saved
void front_save_failed(int err) {
    LOG("front end: save data write failed errno=%d, telling the player", err);
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *vc = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) if ([s isKindOfClass:UIWindowScene.class]) for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) vc = w.rootViewController;
        while (vc.presentedViewController) vc = vc.presentedViewController;
        if (!vc) { LOG("[RED] front end: no window for the save-failure alert errno=%d", err); return; }
        NSString *m = err == ENOSPC ? @"Storage is full, so progress was not saved. Free up space and save again."
                                    : [NSString stringWithFormat:@"Saving failed (errno %d); progress was not saved.", err];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Save failed" message:m preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [vc presentViewController:a animated:YES completion:nil];
    });
}

// Audio session: the frames RemoteIO asks for in each callback follow the I/O buffer duration, about 21 ms by default on iOS (1024 frames at 48 kHz). The game keeps only 4 blocks × 5 ms = 20 ms in flight,
// so every callback came up 1.3 ms short and was zero-filled, about 47 gaps per second (crackling; reproducible on the Mac by forcing 1024-frame callbacks: 1999 underruns in 2000 callbacks). Ask for 5 ms and the system picks the nearest it supports;
// the category is Playback so game audio plays even when the ringer/silent switch is off (while still interrupting other apps' audio). Set once at boot and again on return to the foreground (the system may reset it after an interruption)
static int g_session_off;   // the last activation failed (another app or a call still held the session): tried again when the app becomes active
void front_ios_audio_session(void) {
    AVAudioSession *s = AVAudioSession.sharedInstance; NSError *e = nil;
    if (![s setCategory:AVAudioSessionCategoryPlayback error:&e]) LOG("[RED] audio session category could not be set: %s", e.localizedDescription.UTF8String);
    [s setPreferredSampleRate:48000 error:nil];
    if (![s setPreferredIOBufferDuration:0.005 error:&e]) LOG("[RED] audio session I/O buffer duration could not be set: %s", e.localizedDescription.UTF8String);
    g_session_off = ![s setActive:YES error:&e];
    if (g_session_off) LOG("[RED] audio session activation failed: %s", e.localizedDescription.UTF8String);
    LOG("audio session: sample rate %.0f Hz, I/O buffer %.2f ms (asked for 5 ms)", s.sampleRate, s.IOBufferDuration * 1000);
}

// Real audio output is suspended (the silent sink paces the game) while the app is in the background or another audio session has interrupted ours (Siri, an alarm, a call).
// Without the interruption observer the AudioUnits stayed "started" while iOS no longer called them, and a game waiting for its buffers back lost its sound until restart.
// All of this runs on the main queue, like the scene callbacks
static int g_audio_bg, g_audio_intr;
static void front_ios_audio_apply(void) { dm_audio_suspend(g_audio_bg || g_audio_intr); }
static void front_ios_audio_watch(void) {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserverForName:AVAudioSessionInterruptionNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        NSUInteger type = [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue], reason = [n.userInfo[AVAudioSessionInterruptionReasonKey] unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) { LOG("audio session: interrupted (reason %lu)", (unsigned long)reason); g_audio_intr = 1; }
        else {
            LOG("audio session: interruption ended"); g_audio_intr = 0;
            if (!g_audio_bg) front_ios_audio_session();
        }
        front_ios_audio_apply();
    }];
    [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n; LOG("audio session: the media services were reset; setting the session and the outputs up again");
        front_ios_audio_session(); dm_audio_reset();
    }];
}

// Scene lifecycle (called by SceneDelegate in main.m): 0 resign active, 1 enter background, 2 return to foreground, 3 become active. On entering background, freeze the guest clock and suspend after in-flight GPU work completes (submitting GPU work in background gets the process killed).
// The screen stays on while the game is active: only touches reset the idle timer, so with a controller (or during a cutscene) the screen dimmed and locked mid-game
void front_ios_focus_event(int ev) {
    if (!g_layer) return;
    switch (ev) {
        case 0: dm_controller_feedback_focus(0); dm_gamepad_reset(); dm_focus_set(2); break;
        case 1: dm_controller_feedback_focus(0); UIApplication.sharedApplication.idleTimerDisabled = NO; dm_focus_set(3); g_audio_bg = 1; front_ios_audio_apply(); guest_clock_freeze_for(1, 1); dm_gfx_suspend(1); [[DmCloudSave shared] flushForBackground]; break;
        case 2: dm_gfx_suspend(0); guest_clock_freeze_for(1, 0); front_ios_audio_session(); g_audio_bg = 0; front_ios_audio_apply(); dm_focus_set(2); break;
        case 3:   // Becoming active again also ends an interruption whose "ended" never came (not every one sends it), and retries a session that would not activate on the way back
            dm_controller_feedback_focus(1);
            UIApplication.sharedApplication.idleTimerDisabled = YES;
            if (g_audio_intr) { LOG("audio session: active again with no interruption-ended notice; resuming"); g_audio_intr = 0; g_session_off = 1; }
            if (g_session_off) front_ios_audio_session();
            front_ios_audio_apply(); dm_focus_set(1); [[DmCloudSave shared] checkForChanges]; break;
    }
}
