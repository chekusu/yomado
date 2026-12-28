#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <signal.h>
#import <os/log.h>
#import "VDVirtualDisplay.h"
#import "YMDisplayTopology.h"
#import "LayoutPolicy.h"
#import "DiagnosticPrivacy.h"
#import "ControlUI.h"
#import "WindowRecovery.h"
#import "AppWorkspace.h"
#import "AppWorkspacePolicy.h"
#import "AppWorkspaceView.h"
#import "AutomaticUpdater.h"
#import "UpdateWorkspaceRecovery.h"
#import "MenuBarIcon.h"
#import "PanelPresentation.h"
#import "DisplayProfileEditor.h"
#import "SavedDisplayProfilesView.h"
#import "InputLease.h"

static NSString *YMAppVersion(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"—";
}
static NSImage *YMBrandIcon(void) {
    NSURL *url = [NSBundle.mainBundle URLForResource:@"Yomado" withExtension:@"icns"];
    return url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
}

typedef CGError (*ADEnableFunction)(CGDisplayConfigRef, CGDirectDisplayID, bool);
static ADEnableFunction EnableAPI(void) {
    static ADEnableFunction fn;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY);
        if (cg) fn = (ADEnableFunction)dlsym(cg, "CGSConfigureDisplayEnabled");
        if (!fn) {
            void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
            if (sl) fn = (ADEnableFunction)dlsym(sl, "SLSConfigureDisplayEnabled");
        }
    });
    return fn;
}
static BOOL ConfigureEnabled(NSArray<NSNumber *> *ids, BOOL enabled, NSString **message) {
    ADEnableFunction fn = EnableAPI();
    if (!fn) { if (message) *message = @"当前系统没有实体显示器开关接口。"; return NO; }
    CGDisplayConfigRef config = NULL;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess || !config) {
        if (message) *message = [NSString stringWithFormat:@"无法开始显示设置（%d）。", err];
        return NO;
    }
    for (NSNumber *item in ids) {
        err = fn(config, item.unsignedIntValue, enabled);
        if (err != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(config);
            if (message) *message = [NSString stringWithFormat:@"显示器 %@ 设置失败（%d）。", item, err];
            return NO;
        }
    }
    // This is never written into the permanent macOS display configuration.
    err = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
    if (err != kCGErrorSuccess && message) *message = [NSString stringWithFormat:@"显示设置未完成（%d）。", err];
    return err == kCGErrorSuccess;
}
static NSArray<NSDictionary *> *DisplaySnapshot(void) { return [VDVirtualDisplay onlineDisplays]; }
static BOOL ADDisplayActive(CGDirectDisplayID ident) {
    CGDirectDisplayID ids[64] = {0}; CGDisplayCount count = 0;
    if (!ident || CGGetActiveDisplayList(64, ids, &count) != kCGErrorSuccess) return NO;
    for (CGDisplayCount i = 0; i < count; i++) if (ids[i] == ident) return YES;
    return NO;
}
static BOOL ADDisplayOnline(CGDirectDisplayID ident) {
    CGDirectDisplayID ids[64] = {0}; CGDisplayCount count = 0;
    if (!ident || CGGetOnlineDisplayList(64, ids, &count) != kCGErrorSuccess) return NO;
    for (CGDisplayCount i = 0; i < count; i++) if (ids[i] == ident) return YES;
    return NO;
}
static BOOL WaitUntil(BOOL (^predicate)(void), NSTimeInterval seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while (!predicate() && deadline.timeIntervalSinceNow > 0) {
        @autoreleasepool {
            NSDate *step = [NSDate dateWithTimeIntervalSinceNow:0.05];
            NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny untilDate:step inMode:NSDefaultRunLoopMode dequeue:YES];
            if (event) [NSApp sendEvent:event];
            [[NSRunLoop currentRunLoop] runUntilDate:step];
        }
    }
    return predicate();
}
static NSString *JSONTextWithIdentifiers(id object, BOOL includeIdentifiers) {
    id report = includeIdentifiers ? object : YMRedactedDiagnostics(object);
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
}
static NSString *JSONText(id object) { return JSONTextWithIdentifiers(object, NO); }

@interface ADTestView : NSView
@property NSInteger frameNumber;
@end
@implementation ADTestView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor colorWithCalibratedRed:0.07 green:0.11 blue:0.20 alpha:1] setFill];
    NSRectFill(self.bounds);
    NSDictionary *attrs = @{NSFontAttributeName:[NSFont systemFontOfSize:28 weight:NSFontWeightSemibold],
                            NSForegroundColorAttributeName:NSColor.whiteColor};
    [[NSString stringWithFormat:@"Yomado · frame %ld", (long)self.frameNumber]
        drawAtPoint:NSMakePoint(28, 150) withAttributes:attrs];
    [[NSColor colorWithCalibratedRed:0.24 green:0.65 blue:0.93 alpha:1] setFill];
    NSRectFill(NSMakeRect(30 + self.frameNumber * 95, 35, 70, 70));
}
- (NSData *)PNGData {
    [self displayIfNeeded];
    NSBitmapImageRep *bitmap = [self bitmapImageRepForCachingDisplayInRect:self.bounds];
    [self cacheDisplayInRect:self.bounds toBitmapImageRep:bitmap];
    return [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
}
@end

// Names and dimensions are local user preferences. Display objects stay alive
// independently, so closing one workspace never removes a sibling display.
@interface YMManagedDisplay : NSObject
@property NSUInteger ordinal;
@property(copy) NSString *friendlyName;
@property NSUInteger width;
@property NSUInteger height;
@property BOOL hiDPI;
@property VDVirtualDisplay *display;
@property BOOL topologyVerified;
@property BOOL starting;
@property(copy) NSString *startFailureText;
@end
@implementation YMManagedDisplay
@end

@interface ADController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate, NSOpenSavePanelDelegate>
@property NSWindow *window;
@property NSStatusItem *statusItem;
@property YMAutomaticUpdater *automaticUpdater;
@property YMUpdateWorkspaceRecovery *updateRecovery;
@property NSButton *updateButton;
@property NSButton *automaticUpdatesButton;
@property NSButton *cancelUpdateButton;
@property NSTextField *updateStatusLabel;
@property NSProgressIndicator *updateProgress;
@property NSStackView *updateStatusRow;
@property BOOL updateWorkspaceBusy;
@property BOOL updateRecoveryFailed;
@property(copy) NSArray<NSDictionary *> *pendingUpdateProfiles;
@property(copy) NSString *updateRecoveryMessage;
@property NSTextField *statusLabel;
@property NSTextField *inventoryLabel;
@property NSTextField *detailLabel;
@property YMStatusPill *statusPill;
@property NSTextField *pointerGuardHintLabel;
@property NSTextField *wechatStatusLabel;
@property NSTextField *wechatPermissionGuide;
@property(copy) NSString *wechatPermissionMessage;
@property NSButton *wechatMoveButton;
@property NSButton *wechatRestoreButton;
@property NSButton *wechatPermissionButton;
@property YMWindowRecovery *windowRecovery;
@property BOOL previewMode;
@property(copy) NSString *previewState;
@property(copy) NSArray<NSDictionary *> *previewSnapshot;
@property NSPopUpButton *physicalChoice;
@property NSButton *testButton;
@property NSButton *keepButton;
@property NSButton *restoreButton;
@property VDVirtualDisplay *virtualDisplay; // Selected target for the legacy guarded physical-output trial.
@property NSMutableArray<YMManagedDisplay *> *displayProfiles;
@property YMManagedDisplay *selectedProfile;
@property NSButton *agentSkillButton;
@property NSUInteger agentSkillFeedbackGeneration;
@property NSButton *addDisplayButton;
@property YMAppWorkspace *appWorkspace;
@property YMInputLeaseCenter *inputLeases;
@property NSStackView *applicationCards;
@property NSView *permissionContainer;
@property NSMutableDictionary<NSNumber *, YMAppWorkspaceView *> *workspaceViews;
@property(copy) NSArray<NSNumber *> *workspaceViewIDs;
@property(copy) NSArray<NSString *> *workspaceLayoutSignature;
@property CGDirectDisplayID wechatDisplayID;
@property BOOL updatingInventory;
@property BOOL displayOperationInProgress;
@property(nonatomic) YMDisplayTopology *displayTopology;
@property YMDisplayTopologySnapshot *topologyRecoverySnapshot;
@property CGDirectDisplayID topologyRecoveryRemovedID;
@property(nonatomic) dispatch_queue_t topologyQueue;
@property BOOL terminationAfterTopologyRecovery;
@property BOOL appOperationInProgress;
@property BOOL displayCommandHeadless; // a --display request is running: report failures in its reply, never in a dialog
@property NSArray<NSDictionary *> *originalLayout;
@property CGDirectDisplayID originalMain;
@property NSArray<NSNumber *> *targets;
@property NSTask *watchdog;
@property NSString *statePath;
@property NSTimer *heartbeatTimer;
@property BOOL armed;
@property BOOL preparing;
@property BOOL restoring;
@property BOOL recoveryRequested;
@property BOOL layoutChangedForTrial;
@property NSUInteger operationGeneration;
@property NSTimeInterval trialDeadline;
@property IOPMAssertionID systemAssertion;
@property IOPMAssertionID displayAssertion;
@property EventHotKeyRef hotkey;
@property EventHandlerRef keyHandler;
@property(strong) YMControlPanelPresenter *panelPresenter;
@property YMDisplayProfileEditor *profileEditor;
@property BOOL profileEditorCommitInProgress;
@property(copy) NSNumber *pendingProfileRevealOrdinal;
@property YMSavedDisplayProfilesView *savedProfilesView;
@property NSTextField *profileActivityLabel;
@property(weak) NSView *profileEditorOrigin;
@property BOOL profileEditorFocusPending;
@property(copy) NSString *profileStartRejectionText;
// Test-only dependency seams. Nil keeps production NSUserDefaults / DisplaySnapshot.
@property(nonatomic, strong) NSMutableDictionary *displayProfilesPreferenceStore;
@property(nonatomic, copy) NSArray<NSDictionary *> *(^inventorySnapshotProvider)(void);
- (void)restore:(id)sender;
- (void)buildWindow;
- (void)preparePanelPresenter;
- (void)updateInventory;
// Private test seam: production returns DisplaySnapshot(); tests override with fixtures.
- (NSArray<NSDictionary *> *)controllerDisplaySnapshot;
- (void)beginUpdater;
- (void)automaticUpdateStateDidChange;
- (void)restoreUpdateWorkspace;
- (void)restoreUpdateProfileAtIndex:(NSUInteger)index;
- (void)refreshUpdateUI;
- (BOOL)profileActionsAvailableForEditor:(YMDisplayProfileEditor *)editor;
- (BOOL)acceptProfileDraft:(YMDisplayProfileDraft *)draft
                      mode:(YMDisplayProfileEditorMode)mode
                   ordinal:(NSUInteger)ordinal
                    editor:(YMDisplayProfileEditor *)editor
                     error:(NSError **)error;
- (BOOL)startSavedProfileWithOrdinal:(NSUInteger)ordinal error:(NSError **)error;
- (NSArray<YMSavedDisplayProfileRow *> *)savedProfileRows;
- (NSString *)profileActivityText;
- (void)createSelectedProfilePersistingOnSuccess:(BOOL)persistOnSuccess;
- (YMDisplayProfileEditor *)makeDisplayProfileEditorWithMode:(YMDisplayProfileEditorMode)mode
                                                       draft:(YMDisplayProfileDraft *)draft;
- (void)presentProfileEditorForOrdinal:(NSUInteger)ordinal mode:(YMDisplayProfileEditorMode)mode;
- (void)updateSavedProfilesPresentation;
- (void)restoreProfileEditorFocus;
- (void)installPreviewProfilesForState:(NSString *)state;
- (NSString *)agentSkillSetupPromptForBundlePath:(NSString *)bundlePath;
- (NSString *)agentSkillSetupPrompt;
- (void)writeAgentSkillPromptToPasteboard:(NSString *)prompt;
- (void)copyAgentSkillSetup:(id)sender;
- (BOOL)pointerGuardEnabled;
- (void)setPointerGuardEnabled:(BOOL)enabled;
- (void)togglePointerGuard:(id)sender;
@end
@interface ADController (YMDisplayCommands)
- (void)startDisplayCommands;
@end

static OSStatus RecoveryHotkey(EventHandlerCallRef next, EventRef event, void *data) {
    (void)next; (void)event;
    ADController *controller = (__bridge ADController *)data;
    [controller restore:nil];
    return noErr;
}
static NSTextField *Label(NSString *text, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.lineBreakMode = NSLineBreakByWordWrapping;
    return label;
}
static NSStackView *YMStack(NSUserInterfaceLayoutOrientation orientation, CGFloat spacing) {
    NSStackView *stack = [[NSStackView alloc] init];
    stack.orientation = orientation;
    stack.alignment = orientation == NSUserInterfaceLayoutOrientationVertical ? NSLayoutAttributeLeading : NSLayoutAttributeCenterY;
    stack.spacing = spacing;
    stack.distribution = NSStackViewDistributionFill;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.detachesHiddenViews = YES;
    return stack;
}
static void YMFillWidth(NSView *child, NSView *parent) {
    [child.widthAnchor constraintEqualToAnchor:parent.widthAnchor].active = YES;
}
static NSView *YMSpacer(void) {
    NSView *spacer = [[NSView alloc] init];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    return spacer;
}
@interface YMFlippedClipView : NSClipView
@end
@implementation YMFlippedClipView
- (BOOL)isFlipped { return YES; }
@end

@interface YMDocumentView : NSView
@end
@implementation YMDocumentView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor.windowBackgroundColor blendedColorWithFraction:0.035 ofColor:NSColor.labelColor] setFill];
    NSRectFill(self.bounds);
}
@end

// Owned preview-only display. Never calls create/destroy private APIs.
@interface YMPreviewFixtureDisplay : VDVirtualDisplay
@property(nonatomic) BOOL live;
@property(nonatomic) CGDirectDisplayID fixtureID;
@end
@implementation YMPreviewFixtureDisplay
- (BOOL)isCreated { return self.live; }
- (CGDirectDisplayID)displayID { return self.live ? self.fixtureID : 0; }
- (BOOL)createWithWidth:(NSUInteger)width height:(NSUInteger)height hiDPI:(BOOL)hiDPI
                   name:(NSString *)name error:(NSError **)error {
    (void)width; (void)height; (void)hiDPI; (void)name; (void)error;
    return NO;
}
- (void)destroy {}
@end

@implementation ADController
- (YMDisplayTopology *)displayTopology {
    if (!_displayTopology) _displayTopology = [[YMDisplayTopology alloc] init];
    return _displayTopology;
}
- (BOOL)canMoveIntoProfile:(YMManagedDisplay *)profile {
    return profile && profile.topologyVerified && !self.updateWorkspaceBusy && !self.displayOperationInProgress && !self.topologyRecoverySnapshot && profile.display.isCreated &&
        [self.displayTopology isExtendedTarget:profile.display.displayID width:profile.width height:profile.height hiDPI:profile.hiDPI];
}
- (void)reportTopologyError:(NSError *)error {
    self.statusLabel.stringValue = @"显示配置未通过检查";
    self.detailLabel.stringValue = error.localizedDescription ?: @"未能确认原有屏幕配置保持不变；已停止移入应用。";
    if (!self.previewMode && self.window && !self.window.attachedSheet) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"工作屏未就绪";
        alert.informativeText = self.detailLabel.stringValue;
        [alert addButtonWithTitle:@"好"];
        [self showWindow:nil];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
    }
}
// CoreGraphics may not publish a new screen's mode to this process until
// AppKit handles its display-change event. Keep the normal main event loop free
// instead of recursively dispatching user input inside a configuration wait.
- (void)performTopologyOperation:(BOOL (^)(NSError **))operation completion:(void (^)(BOOL, NSError *))completion {
    if (!self.topologyQueue) self.topologyQueue = dispatch_queue_create("dev.chekusu.yomado.topology", DISPATCH_QUEUE_SERIAL);
    dispatch_async(self.topologyQueue, ^{
        @autoreleasepool {
            NSError *error = nil;
            BOOL result = operation(&error);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(result, error); });
        }
    });
}
// Quit and close failures used to leave their reason only in status labels
// that are not shown. Log each one so a refused quit can be traced with
// `log show --predicate 'subsystem == "dev.chekusu.yomado"'`.
static os_log_t YMQuitLog(void) {
    static os_log_t quitLog;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ quitLog = os_log_create("dev.chekusu.yomado", "quit"); });
    return quitLog;
}
- (void)logQuitStep:(NSString *)step {
    os_log(YMQuitLog(), "%{public}@ | status: %{public}@ | detail: %{public}@", step,
        self.statusLabel.stringValue ?: @"", self.detailLabel.stringValue ?: @"");
}
- (NSApplicationTerminateReply)refuseTermination:(NSString *)reason {
    [self logQuitStep:[@"quit refused: " stringByAppendingString:reason]];
    return NSTerminateCancel;
}
// Dialogs, splash screens and tool windows cannot be matched to a movable
// window, so they cannot return to a remembered origin. Ask once before
// leaving them for macOS to relocate when the screens are removed.
- (BOOL)confirmUnmovableWindowsOnDisplayIDs:(NSArray<NSNumber *> *)displayIDs {
    if (self.appOperationInProgress) return NO;
    self.appOperationInProgress = YES;
    @try {
    __block NSMutableArray *items;
    BOOL observed = WaitUntil(^BOOL{
        [self updateInventory];
        items = [NSMutableArray array];
        for (NSNumber *ID in displayIDs) {
            NSArray *windows = [self.appWorkspace unmovableWindowsForDisplayID:ID.unsignedIntValue];
            if (!windows) return NO;
            [items addObjectsFromArray:windows];
        }
        return YES;
    }, 1.5);
    if (!observed) {
        [self.appWorkspace cancelUnmovableWindowAllowances];
        [self reportApplicationError:nil fallback:@"窗口清单尚未核对完成，已保留虚拟屏。请稍后重试关闭。"];
        return NO;
    }
    NSString *summary = YMWorkspaceUnmovableSummary(items);
    if (!summary.length) return YES;
    [self logQuitStep:[@"windows that cannot return: " stringByAppendingString:summary]];
    if (![self confirmLeavingUnmovableWindows:summary]) {
        [self.appWorkspace cancelUnmovableWindowAllowances];
        [self logQuitStep:@"user kept the screens because of windows that cannot return"];
        return NO;
    }
    for (NSNumber *ID in displayIDs) [self.appWorkspace allowUnmovableWindowsOnDisplayID:ID.unsignedIntValue];
    return YES;
    } @finally {
        self.appOperationInProgress = NO;
    }
}
- (BOOL)confirmLeavingUnmovableWindows:(NSString *)summary {
    if (self.displayCommandHeadless) return NO; // never ask the person on an agent's behalf; keep the screen
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"有窗口无法挪回原位";
    alert.informativeText = [NSString stringWithFormat:@"%@多半是弹窗、启动画面或工具窗，yomado 无法可靠地把它们挪回原位。其他窗口照常返回原位。\n继续关闭后，macOS 会把这些窗口移到剩下的屏幕上，位置可能不同。", summary];
    [alert addButtonWithTitle:@"继续关闭"];
    [alert addButtonWithTitle:@"取消"];
    // The prompt can appear while the person is typing elsewhere. Return must
    // not leave windows behind; only an explicit click on 继续关闭 does.
    alert.buttons.firstObject.keyEquivalent = @"";
    alert.buttons.lastObject.keyEquivalent = @"\r";
    [self showWindow:nil];
    return [alert runModal] == NSAlertFirstButtonReturn;
}
- (void)resumeTerminationAfterTopologyRecovery:(BOOL)recovered {
    BOOL requested = self.terminationAfterTopologyRecovery;
    self.terminationAfterTopologyRecovery = NO;
    if (requested) [self logQuitStep:recovered ? @"quit continues after a screen was removed" : @"quit stopped: display recovery failed"];
    if (requested && recovered) dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
}
- (void)recoverTopology:(YMDisplayTopologySnapshot *)snapshot removedID:(CGDirectDisplayID)removedID completion:(void (^)(BOOL, NSError *))completion {
    self.topologyRecoverySnapshot = snapshot;
    self.topologyRecoveryRemovedID = removedID;
    YMDisplayTopology *topology = self.displayTopology;
    [self performTopologyOperation:^BOOL(NSError **error) {
        return [topology restoreAndVerifySnapshot:snapshot excludingDisplayID:removedID error:error];
    } completion:^(BOOL restored, NSError *error) {
        if (restored) {
            self.topologyRecoverySnapshot = nil;
            self.topologyRecoveryRemovedID = 0;
            for (YMManagedDisplay *profile in self.displayProfiles) {
                if ([profile.startFailureText isEqualToString:@"显示排列待恢复，请先使用恢复入口。"])
                    profile.startFailureText = nil;
            }
        }
        completion(restored, error);
    }];
}
- (void)retryTopologyRecovery:(id)sender {
    (void)sender;
    if (!self.topologyRecoverySnapshot || self.displayOperationInProgress || self.appOperationInProgress) return;
    self.displayOperationInProgress = YES;
    [self recoverTopology:self.topologyRecoverySnapshot removedID:self.topologyRecoveryRemovedID completion:^(BOOL restored, NSError *error) {
        self.displayOperationInProgress = NO;
        if (!restored) [self reportTopologyError:error];
        [self updateInventory];
        [self resumeTerminationAfterTopologyRecovery:restored];
    }];
}
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    if (self.previewMode) return;
    (void)notification;
    [self loadDisplayProfiles];
    self.appWorkspace = [[YMAppWorkspace alloc] init];
    __weak ADController *weakSelf = self;
    self.appWorkspace.inventoryDidChange = ^{
        ADController *controller = weakSelf;
        if (!controller) return;
        [controller updateInventory];
    };
    self.windowRecovery = [[YMWindowRecovery alloc] initWithCheckpointURL:nil];
    self.targets = @[];
    self.systemAssertion = kIOPMNullAssertionID;
    self.displayAssertion = kIOPMNullAssertionID;
    self.statePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"Yomado-%@.json", NSUUID.UUID.UUIDString]];
    [self buildMenu];
    NSMenu *main = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"yomado" action:nil keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"yomado"];
    NSMenuItem *updateItem = [[NSMenuItem alloc] initWithTitle:@"检查并安装更新…" action:@selector(checkForUpdates:) keyEquivalent:@""];
    updateItem.target = self;
    [appMenu addItem:updateItem];
    [appMenu addItem:NSMenuItem.separatorItem];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出 yomado" action:@selector(quit:) keyEquivalent:@"q"];
    quitItem.target = self;
    [appMenu addItem:quitItem];
    appItem.submenu = appMenu;
    [main addItem:appItem];
    NSApp.mainMenu = main;
    [self buildWindow];
    self.inputLeases = [[YMInputLeaseCenter alloc] init];
    [self.inputLeases start];
    [self startDisplayCommands];
    EventTypeSpec type = { kEventClassKeyboard, kEventHotKeyPressed };
    OSStatus handlerStatus = InstallEventHandler(GetApplicationEventTarget(), RecoveryHotkey, 1, &type,
                                                (__bridge void *)self, &_keyHandler);
    EventHotKeyID hotkeyID = { 'ADsp', 1 };
    OSStatus keyStatus = RegisterEventHotKey(kVK_ANSI_R, controlKey | optionKey | cmdKey,
                                            hotkeyID, GetApplicationEventTarget(), 0, &_hotkey);
    if (handlerStatus != noErr || keyStatus != noErr) {
        self.testButton.enabled = NO;
        self.detailLabel.stringValue = @"恢复快捷键注册失败；为保留恢复途径，实体屏关闭功能已停用。";
    }
    [self updateInventory];
    [self restoreUpdateWorkspace];
    self.heartbeatTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(tick:)
                                                       userInfo:nil repeats:YES];
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self selector:@selector(systemWillSleep:)
          name:NSWorkspaceWillSleepNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(displayParametersChanged:)
          name:NSApplicationDidChangeScreenParametersNotification object:nil];
}
- (NSArray<YMManagedDisplay *> *)activeProfiles {
    NSPredicate *active = [NSPredicate predicateWithBlock:^BOOL(YMManagedDisplay *profile, NSDictionary *bindings) {
        (void)bindings; return profile.display.isCreated;
    }];
    return [self.displayProfiles filteredArrayUsingPredicate:active];
}
- (NSString *)titleForProfile:(YMManagedDisplay *)profile {
    return [NSString stringWithFormat:@"虚拟屏 %lu · %@", (unsigned long)profile.ordinal, profile.friendlyName];
}
- (YMManagedDisplay *)profileForDisplayID:(CGDirectDisplayID)displayID {
    if (!displayID) return nil;
    for (YMManagedDisplay *profile in self.displayProfiles)
        if (profile.display.displayID == displayID) return profile;
    return nil;
}
- (YMManagedDisplay *)newProfileWithOrdinal:(NSUInteger)ordinal name:(NSString *)name width:(NSUInteger)width height:(NSUInteger)height hiDPI:(BOOL)hiDPI {
    YMManagedDisplay *profile = [[YMManagedDisplay alloc] init];
    profile.ordinal = ordinal;
    profile.friendlyName = name;
    profile.width = width; profile.height = height; profile.hiDPI = hiDPI;
    profile.display = [[VDVirtualDisplay alloc] initWithSerialNumber:(uint32_t)(0x594D0000 + ordinal)];
    return profile;
}
- (void)loadDisplayProfiles {
    self.displayProfiles = [NSMutableArray array];
    id saved = self.displayProfilesPreferenceStore
        ? self.displayProfilesPreferenceStore[@"NamedDisplayProfiles"]
        : [NSUserDefaults.standardUserDefaults objectForKey:@"NamedDisplayProfiles"];
    NSMutableSet *ordinals = [NSMutableSet set];
    if ([saved isKindOfClass:NSArray.class]) {
        for (id value in saved) {
            if (![value isKindOfClass:NSDictionary.class]) continue;
            id rawOrdinal = value[@"ordinal"], rawName = value[@"name"];
            if (![rawOrdinal isKindOfClass:NSNumber.class] || ![rawName isKindOfClass:NSString.class]) continue;
            NSUInteger ordinal = [rawOrdinal unsignedIntegerValue];
            NSString *name = [rawName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            if (!ordinal || ordinal > UINT16_MAX || [ordinals containsObject:@(ordinal)] || !name.length || name.length > 60) continue;
            BOOL wide = [value[@"width"] isKindOfClass:NSNumber.class] && [value[@"width"] unsignedIntegerValue] == 2560;
            BOOL hiDPI = [value[@"hiDPI"] isKindOfClass:NSNumber.class] && [value[@"hiDPI"] boolValue];
            [self.displayProfiles addObject:[self newProfileWithOrdinal:ordinal name:name width:wide ? 2560 : 1920 height:wide ? 1440 : 1080 hiDPI:hiDPI]];
            [ordinals addObject:@(ordinal)];
        }
    }
    if (!self.displayProfiles.count)
        [self.displayProfiles addObject:[self newProfileWithOrdinal:1 name:@"Codex" width:1920 height:1080 hiDPI:NO]];
    self.selectedProfile = self.displayProfiles.firstObject;
    self.virtualDisplay = self.selectedProfile.display;
}
- (void)saveDisplayProfiles {
    if (self.previewMode) return;
    NSMutableArray *saved = [NSMutableArray array];
    for (YMManagedDisplay *profile in self.displayProfiles)
        [saved addObject:@{@"ordinal":@(profile.ordinal), @"name":profile.friendlyName,
                          @"width":@(profile.width), @"hiDPI":@(profile.hiDPI)}];
    if (self.displayProfilesPreferenceStore)
        self.displayProfilesPreferenceStore[@"NamedDisplayProfiles"] = saved;
    else
        [NSUserDefaults.standardUserDefaults setObject:saved forKey:@"NamedDisplayProfiles"];
}
- (void)selectProfile:(YMManagedDisplay *)profile {
    if (!profile || self.updateWorkspaceBusy || self.armed || self.preparing || self.restoring || self.layoutChangedForTrial || self.displayOperationInProgress || self.appOperationInProgress) return;
    self.selectedProfile = profile;
    self.virtualDisplay = profile.display;
    [self updateInventory];
}
- (void)addDisplay:(id)sender {
    (void)sender;
    [self presentProfileEditorForOrdinal:0 mode:YMDisplayProfileEditorModeCreate];
}
- (void)buildMenu {
    if (self.previewMode) return;
    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    self.statusItem.button.image = YMMenuBarIcon();
    self.statusItem.button.imageScaling = NSImageScaleProportionallyDown;
    self.statusItem.button.toolTip = @"yomado · 夜窗";
    [self.statusItem.button setAccessibilityLabel:@"yomado · 夜窗"];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"yomado"];
    menu.delegate = self;
    self.statusItem.menu = menu;
    [self menuNeedsUpdate:menu];
}
- (NSMenuItem *)menuItem:(NSString *)title action:(SEL)action profile:(YMManagedDisplay *)profile {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self; item.representedObject = profile;
    return item;
}
- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (self.previewMode || menu != self.statusItem.menu) return;
    [self updateInventory];
    [menu removeAllItems];
    [menu addItem:[self menuItem:@"打开控制面板" action:@selector(showWindow:) profile:nil]];
    [menu addItem:NSMenuItem.separatorItem];
    NSArray *active = [self activeProfiles];
    for (YMManagedDisplay *profile in active) {
        NSArray *rows = [self.appWorkspace rowsForDisplayID:profile.display.displayID];
        NSMenuItem *screen = [self menuItem:[NSString stringWithFormat:@"%@ · %lu 个应用", [self titleForProfile:profile], (unsigned long)rows.count] action:nil profile:profile];
        NSMenu *submenu = [[NSMenu alloc] initWithTitle:screen.title];
        for (NSDictionary *row in rows) {
            NSMenuItem *app = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@ · %@ 个窗口", row[@"appName"], row[@"windowCount"]] action:nil keyEquivalent:@""];
            NSImage *icon = [row[@"appIcon"] copy]; icon.size = NSMakeSize(16, 16); app.image = icon;
            [submenu addItem:app];
        }
        if (!rows.count) [submenu addItem:[[NSMenuItem alloc] initWithTitle:self.appWorkspace.accessibilityTrusted ? @"当前没有可见应用窗口" : @"开启辅助功能后查看应用" action:nil keyEquivalent:@""]];
        [submenu addItem:NSMenuItem.separatorItem];
        [submenu addItem:[self menuItem:@"在控制面板中管理…" action:@selector(showProfile:) profile:profile]];
        [submenu addItem:[self menuItem:@"关闭这个虚拟屏" action:@selector(closeProfile:) profile:profile]];
        screen.submenu = submenu; [menu addItem:screen];
    }
    if (!active.count) [menu addItem:[[NSMenuItem alloc] initWithTitle:@"尚无运行中的虚拟屏" action:nil keyEquivalent:@""]];
    [menu addItem:[self menuItem:@"添加或启动虚拟屏…" action:@selector(showWindow:) profile:nil]];
    NSMenuItem *pointerGuard = [self menuItem:@"把鼠标留在实体屏" action:@selector(togglePointerGuard:) profile:nil];
    pointerGuard.state = self.pointerGuardEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:pointerGuard];
    [menu addItem:[self menuItem:@"复制 Agent Skill 配置指令" action:@selector(copyAgentSkillSetup:) profile:nil]];
    if (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay)
        [menu addItem:[self menuItem:@"微信返回原显示器" action:@selector(wechatRestore:) profile:nil]];
    if (self.topologyRecoverySnapshot)
        [menu addItem:[self menuItem:@"重试恢复显示排列…" action:@selector(retryTopologyRecovery:) profile:nil]];
    if (self.armed || self.layoutChangedForTrial || self.recoveryRequested)
        [menu addItem:[self menuItem:@"恢复实体显示器" action:@selector(restore:) profile:nil]];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"yomado %@", YMAppVersion()] action:nil keyEquivalent:@""]];
    [menu addItem:[self menuItem:self.automaticUpdater.busy ? [self updateStatusText] : @"检查并安装更新…" action:@selector(checkForUpdates:) profile:nil]];
    NSMenuItem *automatic = [self menuItem:@"自动下载并安装更新" action:@selector(toggleAutomaticUpdates:) profile:nil];
    automatic.state = self.automaticUpdater.automaticUpdatesEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:automatic];
    if (self.automaticUpdater.canCancel) [menu addItem:[self menuItem:@"取消此次更新" action:@selector(cancelUpdate:) profile:nil]];
    if (self.updateRecoveryFailed) {
        [menu addItem:[self menuItem:@"重试恢复更新前工作区…" action:@selector(retryUpdateRecovery:) profile:nil]];
        [menu addItem:[self menuItem:@"放弃未完成的恢复记录…" action:@selector(discardUpdateRecovery:) profile:nil]];
    }
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[self menuItem:@"完全退出 yomado" action:@selector(quit:) profile:nil]];
}
- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(checkForUpdates:))
        return !self.previewMode && self.automaticUpdater.canCheck && !self.updateRecoveryFailed && !self.updateWorkspaceBusy;
    if (item.action == @selector(quit:) || item.action == @selector(closeProfile:)
        || item.action == @selector(closeManagedDisplayFromMenu:)
        || item.action == @selector(renameManagedDisplayFromMenu:)
        || item.action == @selector(startManagedDisplayFromMenu:)
        || item.action == @selector(setManagedDisplayResolutionFromMenu:)
        || item.action == @selector(toggleManagedDisplayHiDPIFromMenu:)
        || item.action == @selector(addDisplay:))
        return !self.profileEditor && self.window.attachedSheet == nil;
    return YES;
}
- (void)openProductURL:(NSString *)address {
    if (self.previewMode) return;
    NSURL *url = [NSURL URLWithString:address];
    if ([NSWorkspace.sharedWorkspace openURL:url]) return;
    self.updateRecoveryMessage = @"无法打开默认浏览器，可复制链接后打开";
    [self refreshUpdateUI];
    if (self.window.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"无法打开链接";
    alert.informativeText = address;
    [alert addButtonWithTitle:@"复制链接"];
    [alert addButtonWithTitle:@"取消"];
    [self showWindow:nil];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertFirstButtonReturn) return;
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:address forType:NSPasteboardTypeString];
    }];
}
- (void)openWebsite:(id)sender { (void)sender; [self openProductURL:@"https://yomado.app/"]; }
- (void)openSource:(id)sender { (void)sender; [self openProductURL:@"https://github.com/chekusu/yomado"]; }
- (void)openLicense:(id)sender { (void)sender; [self openProductURL:@"https://github.com/chekusu/yomado/blob/main/LICENSE"]; }
static NSString *YMShellDoubleQuoted(NSString *value) {
    NSString *escaped = [value ?: @"" stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"$" withString:@"\\$"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"`" withString:@"\\`"];
    return [NSString stringWithFormat:@"\"%@\"", escaped];
}
- (NSString *)agentSkillSetupPromptForBundlePath:(NSString *)rawBundlePath {
    NSString *trimmed = [rawBundlePath isKindOfClass:NSString.class]
        ? [rawBundlePath stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    NSString *bundlePath = ([trimmed.pathExtension.lowercaseString isEqualToString:@"app"] && trimmed.length)
        ? trimmed : @"/Applications/Yomado.app";
    NSString *skillDir = [bundlePath stringByAppendingPathComponent:@"Contents/Resources/skills/yomado"];
    NSString *skillFile = [skillDir stringByAppendingPathComponent:@"SKILL.md"];
    NSString *executable = [bundlePath stringByAppendingPathComponent:@"Contents/MacOS/Yomado"];
    return [NSString stringWithFormat:
        @"Set up the yomado virtual-display skill on this Mac:\n\n"
        @"1. Read %@ and install %@ into your skills directory "
        @"(for example ~/.codex/skills/yomado, ~/.claude/skills/yomado, or ~/.agents/skills/yomado).\n"
        @"2. Enable yomado's local display CLI and verify that yomado responds:\n"
        @"   defaults write dev.chekusu.yomado YMDisplayCommandsEnabled -bool true\n"
        @"   %@ --display list\n"
        @"3. When operating a desktop app on a virtual screen, follow SKILL.md: "
        @"start or reuse a named virtual screen (\"--display start --name <Agent>\"), "
        @"open a new same-session window or background app instance on that screen "
        @"(\"--display open --name <Agent> --app <bundle-id-or-app>\") instead of moving my active windows, "
        @"use pure background Accessibility actions (for example \"alma cu click <ref> --strategy=ax\") "
        @"so my mouse stays on my main screen (or request \"--input request\" before borrowing real mouse/keyboard), "
        @"and close your task screen when finished.",
        YMShellDoubleQuoted(skillFile),
        YMShellDoubleQuoted(skillDir),
        YMShellDoubleQuoted(executable)];
}
- (NSString *)agentSkillSetupPrompt {
    return [self agentSkillSetupPromptForBundlePath:NSBundle.mainBundle.bundlePath];
}
- (void)writeAgentSkillPromptToPasteboard:(NSString *)prompt {
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:prompt ?: @"" forType:NSPasteboardTypeString];
}
- (void)copyAgentSkillSetup:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    NSString *prompt = [self agentSkillSetupPrompt];
    [self writeAgentSkillPromptToPasteboard:prompt];
    self.statusLabel.stringValue = @"已复制 Agent Skill 配置指令";
    self.detailLabel.stringValue = @"直接粘贴给 Codex、Claude Code 或其他 Agent，即可自动安装 yomado skill 并开启屏幕命令。";
    if (!self.agentSkillButton) return;
    NSUInteger generation = ++self.agentSkillFeedbackGeneration;
    self.agentSkillButton.title = @"已复制 Skill";
    self.agentSkillButton.image = [NSImage imageWithSystemSymbolName:@"checkmark" accessibilityDescription:nil];
    __weak ADController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ADController *controller = weakSelf;
        if (!controller || controller.agentSkillFeedbackGeneration != generation || !controller.agentSkillButton) return;
        controller.agentSkillButton.title = @"复制 Agent Skill";
        controller.agentSkillButton.image = [NSImage imageWithSystemSymbolName:@"doc.on.doc" accessibilityDescription:nil];
    });
}
static NSString *const YMPointerGuardDisabledKey = @"YMPointerGuardDisabled";
- (BOOL)pointerGuardEnabled {
    BOOL disabled = self.displayProfilesPreferenceStore
        ? [self.displayProfilesPreferenceStore[YMPointerGuardDisabledKey] boolValue]
        : [NSUserDefaults.standardUserDefaults boolForKey:YMPointerGuardDisabledKey];
    return !disabled;
}
- (void)setPointerGuardEnabled:(BOOL)enabled {
    if (self.previewMode) return;
    if (self.displayProfilesPreferenceStore)
        self.displayProfilesPreferenceStore[YMPointerGuardDisabledKey] = @(!enabled);
    else
        [NSUserDefaults.standardUserDefaults setBool:!enabled forKey:YMPointerGuardDisabledKey];
    [self updateInventory];
}
- (void)togglePointerGuard:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    [self setPointerGuardEnabled:!self.pointerGuardEnabled];
}
- (NSButton *)footerLink:(NSString *)title action:(SEL)action tooltip:(NSString *)tooltip {
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
    button.bordered = NO;
    button.font = [NSFont systemFontOfSize:11];
    button.contentTintColor = NSColor.secondaryLabelColor;
    button.toolTip = tooltip;
    [button setAccessibilityLabel:tooltip];
    [button setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    return button;
}
- (NSString *)updateStatusText {
    if (self.updateRecoveryMessage.length) return self.updateRecoveryMessage;
    NSString *version = self.automaticUpdater.latestVersion ?: @"";
    switch (self.automaticUpdater.status) {
        case YMAutomaticUpdateChecking: return @"正在检查更新…";
        case YMAutomaticUpdateDownloading: return self.automaticUpdater.progress < 0 ? @"正在下载更新…" : [NSString stringWithFormat:@"正在下载 %@ · %.0f%%", version, self.automaticUpdater.progress * 100];
        case YMAutomaticUpdateExtracting: return @"正在校验并展开更新…";
        case YMAutomaticUpdatePreparing: return @"正在保存工作屏与窗口位置…";
        case YMAutomaticUpdateInstalling: return @"正在安装更新，即将重新打开…";
        case YMAutomaticUpdateUpToDate: return @"已是最新版本";
        case YMAutomaticUpdateBlocked: return [NSString stringWithFormat:@"更新已暂缓 · %@", self.automaticUpdater.lastError.localizedDescription ?: @"请稍后重试"];
        case YMAutomaticUpdateFailed: return [NSString stringWithFormat:@"更新失败 · %@", self.automaticUpdater.lastError.localizedDescription ?: @"请稍后重试"];
        case YMAutomaticUpdateCancelled: return @"已取消此次更新";
        case YMAutomaticUpdateInstalled: return @"更新已完成";
        case YMAutomaticUpdateIdle: return @"检查并安装更新";
    }
}
- (void)refreshUpdateUI {
    NSString *status = [self updateStatusText];
    self.updateStatusLabel.stringValue = status;
    self.updateStatusLabel.toolTip = status;
    self.updateStatusRow.hidden = !self.updateRecoveryMessage.length && self.automaticUpdater.status == YMAutomaticUpdateIdle;
    self.updateButton.action = self.updateRecoveryFailed ? @selector(retryUpdateRecovery:) : @selector(checkForUpdates:);
    self.updateButton.enabled = !self.previewMode && !self.updateWorkspaceBusy && (self.updateRecoveryFailed || self.automaticUpdater.canCheck);
    self.updateButton.toolTip = self.updateRecoveryFailed ? @"重试恢复更新前工作区" : self.automaticUpdater.canCheck ? @"检查、下载并安装更新" : status;
    [self.updateButton setAccessibilityLabel:self.updateButton.toolTip];
    self.automaticUpdatesButton.state = self.automaticUpdater.automaticUpdatesEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.automaticUpdatesButton.enabled = !self.previewMode && !self.updateWorkspaceBusy;
    self.cancelUpdateButton.hidden = !self.automaticUpdater.canCancel;
    self.updateProgress.hidden = !self.automaticUpdater.busy;
    self.updateProgress.indeterminate = self.automaticUpdater.progress < 0;
    self.updateProgress.doubleValue = MAX(0, self.automaticUpdater.progress * 100);
    if (self.automaticUpdater.busy) [self.updateProgress startAnimation:nil]; else [self.updateProgress stopAnimation:nil];
}
- (NSArray<NSDictionary *> *)updateProfileInventory {
    NSMutableArray *profiles = [NSMutableArray array];
    for (YMManagedDisplay *profile in [self activeProfiles])
        [profiles addObject:@{@"ordinal":@(profile.ordinal), @"displayID":@(profile.display.displayID),
            @"width":@(profile.width), @"height":@(profile.height), @"hiDPI":@(profile.hiDPI)}];
    return profiles;
}
- (BOOL)prepareUpdateRestart:(NSError **)error {
    // The dedicated WeChat recovery path still retains its exact tracked AX
    // window and pause state in this process. Do not replace that protection
    // with a generic window journal or silently reselect a window after restart.
    if (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay) {
        if (error) *error = [NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:106
            userInfo:@{NSLocalizedDescriptionKey:@"微信还有待恢复记录，请先让微信返回原显示器，再重新检查更新。"}];
        return NO;
    }
    if (self.previewMode || self.displayOperationInProgress || self.appOperationInProgress
        || self.topologyRecoverySnapshot || self.armed || self.preparing || self.restoring
        || self.layoutChangedForTrial || self.recoveryRequested || self.updateRecoveryFailed || self.window.attachedSheet) {
        if (error) *error = [NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:100
            userInfo:@{NSLocalizedDescriptionKey:@"工作区操作或弹窗尚未结束，保留当前窗口并稍后重试。"}];
        return NO;
    }
    if (![self.updateRecovery cancelPreparedRestart:error]) return NO;
    NSArray *origins = [self.appWorkspace restartOriginCheckpointsWithError:error];
    if (!origins) return NO;
    if (![self.updateRecovery prepareRestartWithProfiles:[self updateProfileInventory]
        targetVersion:self.automaticUpdater.latestVersion targetBuild:self.automaticUpdater.latestBuild
        originCheckpoints:origins error:error]) return NO;
    self.updateWorkspaceBusy = YES;
    [self updateInventory];
    return YES;
}
- (void)automaticUpdateStateDidChange {
    if (self.automaticUpdater.status == YMAutomaticUpdateChecking && !self.updateRecoveryFailed && !self.pendingUpdateProfiles)
        self.updateRecoveryMessage = nil;
    // A failed startup claim may leave profiles unset but still owns a durable
    // recovery record. Background checks must retain it for an explicit retry.
    if (!self.automaticUpdater.busy && !self.automaticUpdater.installationPending
        && !self.pendingUpdateProfiles && !self.updateRecoveryFailed) {
        self.updateWorkspaceBusy = NO;
        [self.updateRecovery cancelPreparedRestart:NULL];
    }
    [self refreshUpdateUI];
    [self updateInventory];
}
- (void)beginUpdater {
    if (self.automaticUpdater || self.previewMode) return;
    self.automaticUpdater = [[YMAutomaticUpdater alloc] initWithHostBundle:NSBundle.mainBundle];
    __weak ADController *weakSelf = self;
    self.automaticUpdater.stateDidChange = ^{ [weakSelf automaticUpdateStateDidChange]; };
    self.automaticUpdater.prepareForInstallation = ^(YMUpdatePreparationCompletion completion) {
        ADController *owner = weakSelf;
        NSError *error = nil;
        BOOL ready = owner && [owner prepareUpdateRestart:&error];
        completion(ready, error);
    };
    NSError *error = nil;
    if (![self.automaticUpdater startWithError:&error]) self.updateRecoveryMessage = error.localizedDescription;
    [self refreshUpdateUI];
}
- (void)checkForUpdates:(id)sender {
    (void)sender;
    if (self.previewMode || self.updateRecoveryFailed || self.updateWorkspaceBusy) return;
    self.updateRecoveryMessage = nil;
    [self showWindow:nil];
    [self.automaticUpdater checkNow];
    [self refreshUpdateUI];
}
- (void)toggleAutomaticUpdates:(id)sender {
    (void)sender;
    if (self.previewMode || self.updateWorkspaceBusy) return;
    self.automaticUpdater.automaticUpdatesEnabled = !self.automaticUpdater.automaticUpdatesEnabled;
    [self refreshUpdateUI];
}
- (void)cancelUpdate:(id)sender { (void)sender; [self.automaticUpdater cancel]; }
- (void)failUpdateRecovery:(NSError *)error {
    [self finishUpdateRecoveryWithError:error ?: [NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:105
        userInfo:@{NSLocalizedDescriptionKey:@"未能确认工作区恢复完成，请通过菜单重试。"}]];
}
- (void)finishUpdateRecoveryWithError:(NSError *)error {
    self.updateWorkspaceBusy = NO;
    self.updateRecoveryFailed = error != nil;
    self.updateRecoveryMessage = error ? [NSString stringWithFormat:@"工作区恢复已暂停 · %@", error.localizedDescription] : @"已更新并恢复工作屏与窗口位置";
    if (!error) {
        self.pendingUpdateProfiles = nil;
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        NSString *frame = [defaults stringForKey:@"UpdatePanelFrame"];
        if (frame.length) [self.window setFrame:NSRectFromString(frame) display:NO];
        if ([defaults boolForKey:@"UpdatePanelWasVisible"]) [self showWindow:nil];
        [defaults removeObjectForKey:@"UpdatePanelFrame"];
        [defaults removeObjectForKey:@"UpdatePanelWasVisible"];
    }
    [self updateInventory];
    [self beginUpdater];
    [self refreshUpdateUI];
}
- (void)restoreUpdateWorkspace {
    self.updateRecovery = [[YMUpdateWorkspaceRecovery alloc] init];
    NSError *error = nil;
    NSArray *profiles = [self.updateRecovery pendingProfilesWithError:&error];
    if (error) { [self failUpdateRecovery:error]; return; }
    if (!profiles) { [self showWindow:nil]; [self beginUpdater]; return; }
    self.pendingUpdateProfiles = profiles;
    self.updateWorkspaceBusy = YES;
    self.updateRecoveryMessage = @"正在恢复更新前的工作屏…";
    [self refreshUpdateUI];
    [self restoreUpdateProfileAtIndex:0];
}
- (void)retryUpdateRecovery:(id)sender {
    (void)sender;
    if (!self.updateRecoveryFailed || self.updateWorkspaceBusy || self.displayOperationInProgress || self.appOperationInProgress) return;
    NSError *error = nil;
    NSArray *profiles = self.pendingUpdateProfiles ?: [self.updateRecovery retryPendingProfilesWithError:&error];
    if (!profiles || error) { [self finishUpdateRecoveryWithError:error ?: [NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:101 userInfo:@{NSLocalizedDescriptionKey:@"没有可恢复的更新记录。"}]]; return; }
    self.pendingUpdateProfiles = profiles;
    self.updateWorkspaceBusy = YES;
    self.updateRecoveryFailed = NO;
    [self restoreUpdateProfileAtIndex:0];
}
- (void)discardUpdateRecovery:(id)sender {
    (void)sender;
    if (!self.updateRecoveryFailed || self.updateWorkspaceBusy || self.window.attachedSheet) return;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"放弃恢复记录？";
    alert.informativeText = @"当前屏幕与窗口保持不变。更新前保存的位置将被移除，之后可以重新检查更新。";
    [alert addButtonWithTitle:@"取消"];
    [alert addButtonWithTitle:@"放弃记录"];
    [self showWindow:nil];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertSecondButtonReturn) return;
        NSError *error = nil;
        if (![self.updateRecovery discardRecoveryAfterUserRequest:&error]) { [self failUpdateRecovery:error]; return; }
        self.pendingUpdateProfiles = nil;
        self.updateRecoveryFailed = NO;
        self.updateRecoveryMessage = @"已放弃恢复记录；当前窗口保持不变";
        [self refreshUpdateUI];
    }];
}
- (void)restoreUpdateProfileAtIndex:(NSUInteger)index {
    if (index == self.pendingUpdateProfiles.count) {
        NSError *error = nil;
        if (![self.updateRecovery restoreWithProfiles:[self updateProfileInventory] error:&error]) {
            [self failUpdateRecovery:error]; return;
        }
        // Refresh owned display IDs before adopting the persisted return points;
        // the initial launch inventory predates recreation of these screens.
        [self updateInventory];
        if (![self.appWorkspace adoptRestartOriginCheckpoints:self.updateRecovery.restoredOriginCheckpoints error:&error]
            || ![self.updateRecovery completeRestoration:&error]) {
            [self failUpdateRecovery:error]; return;
        }
        [self finishUpdateRecoveryWithError:nil]; return;
    }
    NSDictionary *saved = self.pendingUpdateProfiles[index];
    YMManagedDisplay *profile = nil;
    for (YMManagedDisplay *candidate in self.displayProfiles)
        if (candidate.ordinal == [saved[@"ordinal"] unsignedIntegerValue]) { profile = candidate; break; }
    if (!profile || profile.width != [saved[@"width"] unsignedIntegerValue]
        || profile.height != [saved[@"height"] unsignedIntegerValue] || profile.hiDPI != [saved[@"hiDPI"] boolValue]) {
        [self finishUpdateRecoveryWithError:[NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:102
            userInfo:@{NSLocalizedDescriptionKey:@"保存的工作屏配置已经改变，请在面板中检查。"}]]; return;
    }
    NSError *error = nil;
    if (![self.updateRecovery verifyRestorationEnvironmentWithProfiles:[self updateProfileInventory] error:&error]) { [self failUpdateRecovery:error]; return; }
    YMDisplayTopologySnapshot *before = [self.displayTopology captureSnapshotWithError:&error];
    if (!before) { [self failUpdateRecovery:error]; return; }
    BOOL createdNow = !profile.display.isCreated;
    if (createdNow && ![profile.display createWithWidth:profile.width height:profile.height hiDPI:profile.hiDPI name:[self titleForProfile:profile] error:&error]) {
        [self failUpdateRecovery:error]; return;
    }
    YMDisplayTopology *topology = self.displayTopology;
    CGDirectDisplayID ident = profile.display.displayID;
    [self performTopologyOperation:^BOOL(NSError **failure) {
        if (createdNow && ![topology configureAndVerifyNewDisplay:ident width:profile.width height:profile.height hiDPI:profile.hiDPI baseline:before error:failure]) return NO;
        YMDisplayTopologySnapshot *layout = [topology captureSnapshotWithError:failure];
        if (!layout) return NO;
        return [topology positionOwnedDisplays:@{@(ident):saved[@"bounds"]} baseline:layout error:failure];
    } completion:^(BOOL ready, NSError *failure) {
        // Keep recreated displays on failure; removing one could displace a
        // window macOS already put there. Retry never touches unrelated windows.
        if (!ready) { [self failUpdateRecovery:failure]; return; }
        profile.topologyVerified = YES;
        [self powerAssertions:YES];
        if (self.systemAssertion == kIOPMNullAssertionID || self.displayAssertion == kIOPMNullAssertionID) {
            [self finishUpdateRecoveryWithError:[NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:103 userInfo:@{NSLocalizedDescriptionKey:@"无法保持工作屏运行，恢复已暂停。"}]]; return;
        }
        [self restoreUpdateProfileAtIndex:index + 1];
    }];
}
- (void)showProfile:(NSMenuItem *)sender { [self selectProfile:sender.representedObject]; [self showWindow:nil]; }
- (void)closeProfile:(NSMenuItem *)sender {
    if (self.profileEditor || self.window.attachedSheet) return;
    [self selectProfile:sender.representedObject];
    if (self.selectedProfile == sender.representedObject) [self stop:nil];
}
// Screen settings apply to saved profiles. Running displays are never silently
// recreated; close a display before changing its saved dimensions.
- (BOOL)canPerformScreenMenuActionForProfile:(YMManagedDisplay *)profile {
    return !self.previewMode && profile && [self.displayProfiles containsObject:profile]
        && !self.updateWorkspaceBusy && !self.appOperationInProgress && !self.displayOperationInProgress
        && !self.armed && !self.preparing && !self.restoring
        && !self.layoutChangedForTrial && !self.recoveryRequested
        && !self.profileEditor && self.window.attachedSheet == nil;
}
- (void)startManagedDisplayFromMenu:(NSMenuItem *)sender {
    YMManagedDisplay *profile = sender.representedObject;
    if (![profile isKindOfClass:YMManagedDisplay.class] || ![self canPerformScreenMenuActionForProfile:profile]
        || profile.display.isCreated) return;
    [self selectProfile:profile];
    if (self.selectedProfile == profile) [self create:nil];
}
- (void)closeManagedDisplayFromMenu:(NSMenuItem *)sender {
    YMManagedDisplay *profile = sender.representedObject;
    if (![profile isKindOfClass:YMManagedDisplay.class] || ![self canPerformScreenMenuActionForProfile:profile]
        || !profile.display.isCreated) return;
    [self selectProfile:profile];
    if (self.selectedProfile == profile) [self stop:nil];
}
- (YMDisplayProfileEditor *)makeDisplayProfileEditorWithMode:(YMDisplayProfileEditorMode)mode
                                                       draft:(YMDisplayProfileDraft *)draft {
    return [[YMDisplayProfileEditor alloc] initWithMode:mode draft:draft];
}
- (void)restoreProfileEditorFocus {
    NSWindow *window = self.window;
    if (!window) {
        self.profileEditorOrigin = nil;
        self.profileEditorFocusPending = NO;
        return;
    }
    // Sheet/editor are already cleared; refresh enabled from the latest gates so
    // focus does not chase a control that updateInventory disabled while open.
    BOOL busy = self.updateWorkspaceBusy || self.armed || self.preparing || self.restoring
        || self.layoutChangedForTrial || self.recoveryRequested || self.displayOperationInProgress
        || self.appOperationInProgress;
    BOOL actionable = !self.previewMode && !busy && !self.topologyRecoverySnapshot
        && !self.profileEditor && self.window.attachedSheet == nil;
    if (self.addDisplayButton) {
        self.addDisplayButton.enabled = actionable;
    }
    // Completion can run while attachedSheet is still set. Keep origin and wait for
    // the real detach instead of settling on nil behind the sheet gate. Queue at most
    // one async probe; further attempts stay pending for updateInventory.
    if (self.window.attachedSheet != nil) {
        BOOL alreadyPending = self.profileEditorFocusPending;
        self.profileEditorFocusPending = YES;
        if (!alreadyPending) {
            __weak ADController *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                ADController *controller = weakSelf;
                if (!controller || !controller.profileEditorFocusPending) return;
                [controller restoreProfileEditorFocus];
            });
        }
        return;
    }
    BOOL wasPending = self.profileEditorFocusPending;
    self.profileEditorFocusPending = NO;
    if (self.profileEditor != nil) return;
    if (wasPending) {
        id current = window.firstResponder;
        if (current != nil && current != window) {
            BOOL accepts = ![current respondsToSelector:@selector(acceptsFirstResponder)]
                || [current acceptsFirstResponder];
            BOOL enabled = ![current respondsToSelector:@selector(isEnabled)]
                || [(NSControl *)current isEnabled];
            id currentWindow = [current respondsToSelector:@selector(window)] ? [current window] : nil;
            if (currentWindow == window && accepts && enabled
                && current != (id)self.profileEditorOrigin
                && current != (id)self.addDisplayButton) {
                self.profileEditorOrigin = nil;
                return;
            }
        }
    }
    // Refresh saved-row button permission before deciding origin vs fallback.
    if (self.savedProfilesView) {
        [self updateSavedProfilesPresentation];
    } else {
        NSView *pendingOrigin = self.profileEditorOrigin;
        if (pendingOrigin && pendingOrigin.window == window
            && [pendingOrigin respondsToSelector:@selector(setEnabled:)]) {
            [(id)pendingOrigin setEnabled:actionable];
        }
    }
    NSView *origin = self.profileEditorOrigin;
    self.profileEditorOrigin = nil;
    if (origin && origin.window == window && origin.acceptsFirstResponder
        && (!([origin respondsToSelector:@selector(isEnabled)]) || [(NSControl *)origin isEnabled])) {
        [window makeFirstResponder:origin];
        return;
    }
    if (self.addDisplayButton && self.addDisplayButton.window == window && self.addDisplayButton.enabled) {
        [window makeFirstResponder:self.addDisplayButton];
        return;
    }
    [window makeFirstResponder:nil];
}
- (void)presentProfileEditorForOrdinal:(NSUInteger)ordinal mode:(YMDisplayProfileEditorMode)mode {
    if (mode != YMDisplayProfileEditorModeCreate && mode != YMDisplayProfileEditorModeEdit
        && mode != YMDisplayProfileEditorModeRename) return;
    if (mode == YMDisplayProfileEditorModeCreate) {
        if (ordinal != 0) return;
    } else if (!ordinal || ![self profileWithOrdinal:ordinal]) {
        return;
    }
    if (![self profileActionsAvailableForEditor:nil]) return;
    if (self.profileStartRejectionText.length) {
        self.profileStartRejectionText = nil;
        [self updateSavedProfilesPresentation];
    }
    YMManagedDisplay *target = mode == YMDisplayProfileEditorModeCreate ? nil : [self profileWithOrdinal:ordinal];
    if (mode == YMDisplayProfileEditorModeEdit && target.display.isCreated) return;
    YMDisplayProfileDraft *draft = mode == YMDisplayProfileEditorModeCreate
        ? [[YMDisplayProfileDraft alloc] initWithName:@"" width:1920 hiDPI:NO]
        : [[YMDisplayProfileDraft alloc] initWithName:target.friendlyName ?: @""
                                                 width:target.width ?: 1920
                                                 hiDPI:target.hiDPI];
    YMDisplayProfileEditor *editor = [self makeDisplayProfileEditorWithMode:mode draft:draft];
    if (!editor) return;
    [self showWindow:nil];
    NSWindow *parent = self.window;
    if (!parent) return;
    id currentResponder = parent.firstResponder;
    self.profileEditorOrigin = [currentResponder isKindOfClass:NSView.class] ? currentResponder : self.addDisplayButton;
    self.profileEditor = editor;
    __weak ADController *weakController = self;
    __weak YMDisplayProfileEditor *weakEditor = editor;
    editor.submitHandler = ^BOOL(YMDisplayProfileDraft *submitted, NSError **error) {
        ADController *controller = weakController;
        YMDisplayProfileEditor *current = weakEditor;
        if (!controller || !current) return NO;
        return [controller acceptProfileDraft:submitted mode:mode ordinal:ordinal editor:current error:error];
    };
    editor.endHandler = ^(BOOL accepted) {
        (void)accepted;
        ADController *controller = weakController;
        YMDisplayProfileEditor *current = weakEditor;
        if (!controller || !current || controller.profileEditor != current) return;
        controller.profileEditor = nil;
        current.submitHandler = nil;
        current.endHandler = nil;
        [controller restoreProfileEditorFocus];
    };
    [editor beginSheetForWindow:parent];
}
- (void)updateSavedProfilesPresentation {
    if (!self.savedProfilesView) return;
    NSNumber *reveal = self.pendingProfileRevealOrdinal;
    NSArray<YMSavedDisplayProfileRow *> *rows = [self savedProfileRows];
    NSWindow *window = self.window;
    id previousResponder = window.firstResponder;
    BOOL responderWasRow = [previousResponder isKindOfClass:NSView.class]
        && [(NSView *)previousResponder isDescendantOf:self.savedProfilesView];
    [self.savedProfilesView updateRows:rows revealOrdinal:reveal];
    if (reveal) self.pendingProfileRevealOrdinal = nil;
    if (responderWasRow) {
        NSView *stillPresent = (NSView *)previousResponder;
        if (!stillPresent.window || stillPresent.window != window || ![stillPresent isDescendantOf:self.savedProfilesView]) {
            if (self.addDisplayButton.enabled) [window makeFirstResponder:self.addDisplayButton];
            else [window makeFirstResponder:nil];
        }
    }
    NSString *activity = [self profileActivityText];
    if (self.profileActivityLabel) {
        self.profileActivityLabel.stringValue = activity ?: @"";
        self.profileActivityLabel.hidden = activity.length == 0;
    }
}
- (void)renameManagedDisplayFromMenu:(NSMenuItem *)sender {
    YMManagedDisplay *profile = sender.representedObject;
    if (![profile isKindOfClass:YMManagedDisplay.class] || ![self canPerformScreenMenuActionForProfile:profile]) return;
    [self presentProfileEditorForOrdinal:profile.ordinal mode:YMDisplayProfileEditorModeRename];
}
- (void)setManagedDisplayResolutionFromMenu:(NSMenuItem *)sender {
    NSDictionary *settings = sender.representedObject;
    if (![settings isKindOfClass:NSDictionary.class]) return;
    YMManagedDisplay *profile = settings[@"profile"];
    if (![profile isKindOfClass:YMManagedDisplay.class] || ![self canPerformScreenMenuActionForProfile:profile]
        || profile.display.isCreated) return;
    NSUInteger width = [settings[@"width"] unsignedIntegerValue];
    if (width != 1920 && width != 2560) return;
    profile.width = width;
    profile.height = width == 1920 ? 1080 : 1440;
    [self saveDisplayProfiles];
    [self updateInventory];
    self.statusLabel.stringValue = @"分辨率已保存";
    self.detailLabel.stringValue = @"启动这块虚拟屏时会使用新的分辨率。";
}
- (void)toggleManagedDisplayHiDPIFromMenu:(NSMenuItem *)sender {
    YMManagedDisplay *profile = sender.representedObject;
    if (![profile isKindOfClass:YMManagedDisplay.class] || ![self canPerformScreenMenuActionForProfile:profile]
        || profile.display.isCreated) return;
    profile.hiDPI = !profile.hiDPI;
    [self saveDisplayProfiles];
    [self updateInventory];
    self.statusLabel.stringValue = profile.hiDPI ? @"已启用 HiDPI" : @"已使用标准清晰度";
    self.detailLabel.stringValue = @"启动这块虚拟屏时生效。";
}
- (NSMenu *)screenActionMenuForProfile:(YMManagedDisplay *)profile {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:[self titleForProfile:profile]];
    menu.autoenablesItems = NO;
    BOOL available = [self canPerformScreenMenuActionForProfile:profile];
    BOOL running = profile.display.isCreated;
    NSMenuItem *rename = [self menuItem:@"重命名…" action:@selector(renameManagedDisplayFromMenu:) profile:profile];
    rename.enabled = available;
    [menu addItem:rename];

    NSMenuItem *resolution = [[NSMenuItem alloc] initWithTitle:@"分辨率" action:nil keyEquivalent:@""];
    NSMenu *sizes = [[NSMenu alloc] initWithTitle:@"分辨率"];
    sizes.autoenablesItems = NO;
    for (NSNumber *width in @[@1920, @2560]) {
        NSString *title = width.unsignedIntegerValue == 1920 ? @"1920 × 1080" : @"2560 × 1440";
        NSMenuItem *item = [self menuItem:title action:@selector(setManagedDisplayResolutionFromMenu:) profile:nil];
        item.representedObject = @{@"profile":profile, @"width":width};
        item.state = profile.width == width.unsignedIntegerValue ? NSControlStateValueOn : NSControlStateValueOff;
        item.enabled = available && !running;
        [sizes addItem:item];
    }
    if (running) {
        [sizes addItem:NSMenuItem.separatorItem];
        NSMenuItem *hint = [[NSMenuItem alloc] initWithTitle:@"关闭虚拟屏后可更改" action:nil keyEquivalent:@""];
        hint.enabled = NO; [sizes addItem:hint];
    }
    resolution.submenu = sizes;
    resolution.enabled = YES;
    [menu addItem:resolution];
    NSMenuItem *hiDPI = [self menuItem:@"HiDPI 更清晰" action:@selector(toggleManagedDisplayHiDPIFromMenu:) profile:profile];
    hiDPI.state = profile.hiDPI ? NSControlStateValueOn : NSControlStateValueOff;
    hiDPI.enabled = available && !running;
    [menu addItem:hiDPI];

    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *lifecycle = [self menuItem:running ? @"关闭这块虚拟屏" : @"启动这块虚拟屏"
        action:running ? @selector(closeManagedDisplayFromMenu:) : @selector(startManagedDisplayFromMenu:) profile:profile];
    lifecycle.enabled = available;
    [menu addItem:lifecycle];
    return menu;
}
- (void)manageDisplayID:(CGDirectDisplayID)displayID {
    YMManagedDisplay *profile = [self profileForDisplayID:displayID];
    if (self.previewMode || !profile) return; // Physical tiles have no ... button.
    NSView *anchor = self.workspaceViews[@(displayID)] ?: self.window.contentView;
    NSMenu *menu = [self screenActionMenuForProfile:profile];
    CGFloat bottom = [anchor isKindOfClass:YMAppWorkspaceView.class] ? anchor.bounds.size.width / ((YMAppWorkspaceView *)anchor).displayAspectRatio : 24;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(MAX(18, anchor.bounds.size.width - 24), bottom) inView:anchor];
}
- (void)buildWindow {
    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1000, 620)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.contentView = [[YMDocumentView alloc] initWithFrame:NSMakeRect(0, 0, 1000, 620)];
    self.window.title = @"yomado";
    self.window.titlebarAppearsTransparent = YES;
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.contentMinSize = NSMakeSize(480, 360);
    self.window.delegate = self.previewMode ? nil : self;
    self.window.releasedWhenClosed = NO;
    if (!self.previewMode) [self.window center];
    NSStackView *stack = YMStack(NSUserInterfaceLayoutOrientationVertical, 16);
    [self.window.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.window.contentView.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:self.window.contentView.trailingAnchor constant:-24],
        [stack.topAnchor constraintEqualToAnchor:self.window.contentView.topAnchor constant:14],
        [stack.bottomAnchor constraintEqualToAnchor:self.window.contentView.bottomAnchor constant:-18]
    ]];
    NSStackView *header = YMStack(NSUserInterfaceLayoutOrientationHorizontal, 6);
    NSImage *icon = YMBrandIcon();
    if (icon) {
        NSImageView *view = [NSImageView imageViewWithImage:icon];
        [view.widthAnchor constraintEqualToConstant:40].active = YES;
        [view.heightAnchor constraintEqualToConstant:40].active = YES;
        [header addArrangedSubview:view];
        if (!self.previewMode) NSApp.applicationIconImage = icon;
    }
    NSTextField *brandLabel = [NSTextField labelWithString:@"yomado"];
    brandLabel.font = [NSFont systemFontOfSize:23 weight:NSFontWeightSemibold];
    [brandLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh
                                         forOrientation:NSLayoutConstraintOrientationHorizontal];
    [header addArrangedSubview:brandLabel];
    NSStackView *introduction = YMStack(NSUserInterfaceLayoutOrientationVertical, 3);
    NSTextField *subtitle = [NSTextField labelWithString:@"夜窗"];
    subtitle.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    [subtitle setContentCompressionResistancePriority:NSLayoutPriorityDefaultHigh - 1
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    [introduction addArrangedSubview:subtitle]; YMFillWidth(subtitle, introduction);
    NSTextField *tagline = [NSTextField labelWithString:@"为视觉 Agent 留一块工作屏。"];
    tagline.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
    tagline.textColor = NSColor.secondaryLabelColor;
    tagline.lineBreakMode = NSLineBreakByTruncatingTail;
    [tagline setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [introduction addArrangedSubview:tagline]; YMFillWidth(tagline, introduction);
    [introduction setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                           forOrientation:NSLayoutConstraintOrientationHorizontal];
    [header addArrangedSubview:introduction];
    [header addArrangedSubview:YMSpacer()];
    self.wechatPermissionButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"lock.open" accessibilityDescription:@"允许窗口控制"] target:self action:@selector(wechatPermission:)];
    self.wechatPermissionButton.bordered = NO;
    self.wechatPermissionButton.toolTip = @"打开系统设置，允许 yomado 控制应用窗口";
    [header addArrangedSubview:self.wechatPermissionButton];
    self.permissionContainer = self.wechatPermissionButton;
    self.wechatRestoreButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"arrow.uturn.backward" accessibilityDescription:@"微信返回原显示器"] target:self action:@selector(wechatRestore:)];
    self.wechatRestoreButton.bordered = NO;
    self.wechatRestoreButton.toolTip = @"微信返回原显示器";
    self.wechatRestoreButton.hidden = YES;
    [header addArrangedSubview:self.wechatRestoreButton];
    self.agentSkillButton = [NSButton buttonWithTitle:@"复制 Agent Skill"
        image:[NSImage imageWithSystemSymbolName:@"doc.on.doc" accessibilityDescription:nil]
        target:self action:@selector(copyAgentSkillSetup:)];
    self.agentSkillButton.imagePosition = NSImageLeading;
    self.agentSkillButton.bezelStyle = NSBezelStyleAccessoryBarAction;
    self.agentSkillButton.toolTip = @"复制一键接入指令，粘贴给 Codex、Claude Code 等 Agent 即可自动安装 yomado skill";
    [self.agentSkillButton setAccessibilityLabel:@"复制 Agent Skill 配置指令"];
    [header addArrangedSubview:self.agentSkillButton];
    self.addDisplayButton = [NSButton buttonWithTitle:@"＋ 新建屏幕" target:self action:@selector(addDisplay:)];
    self.addDisplayButton.bezelStyle = NSBezelStyleAccessoryBarAction;
    self.addDisplayButton.toolTip = @"新建虚拟屏";
    [self.addDisplayButton setAccessibilityLabel:@"新建屏幕"];
    [header addArrangedSubview:self.addDisplayButton];
    [stack addArrangedSubview:header]; YMFillWidth(header, stack);

    NSStackView *overviewHeader = YMStack(NSUserInterfaceLayoutOrientationHorizontal, 10);
    NSTextField *overviewTitle = [NSTextField labelWithString:@"屏幕总览"];
    overviewTitle.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    [overviewHeader addArrangedSubview:overviewTitle];
    self.statusPill = [[YMStatusPill alloc] initWithFrame:NSZeroRect];
    self.statusPill.translatesAutoresizingMaskIntoConstraints = NO;
    [overviewHeader addArrangedSubview:self.statusPill];
    [overviewHeader addArrangedSubview:YMSpacer()];
    self.inventoryLabel = [NSTextField labelWithString:@""];
    self.inventoryLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
    self.inventoryLabel.textColor = NSColor.secondaryLabelColor;
    self.inventoryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.inventoryLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
    [overviewHeader addArrangedSubview:self.inventoryLabel];
    [stack addArrangedSubview:overviewHeader]; YMFillWidth(overviewHeader, stack);

    self.profileActivityLabel = Label(@"", 12, NSFontWeightMedium);
    self.profileActivityLabel.textColor = NSColor.secondaryLabelColor;
    self.profileActivityLabel.hidden = YES;
    [stack addArrangedSubview:self.profileActivityLabel]; YMFillWidth(self.profileActivityLabel, stack);

    NSScrollView *board = [[NSScrollView alloc] init];
    YMFlippedClipView *boardClip = [[YMFlippedClipView alloc] initWithFrame:board.contentView.frame];
    boardClip.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    boardClip.drawsBackground = NO;
    board.contentView = boardClip;
    board.translatesAutoresizingMaskIntoConstraints = NO;
    board.drawsBackground = NO;
    board.hasHorizontalScroller = YES; board.hasVerticalScroller = YES;
    board.autohidesScrollers = YES;
    self.applicationCards = YMStack(NSUserInterfaceLayoutOrientationHorizontal, 14);
    self.applicationCards.alignment = NSLayoutAttributeTop;
    self.applicationCards.distribution = NSStackViewDistributionGravityAreas;
    self.workspaceViews = [NSMutableDictionary dictionary];
    board.documentView = self.applicationCards;
    NSLayoutConstraint *preferredBoardWidth = [self.applicationCards.widthAnchor constraintEqualToAnchor:board.contentView.widthAnchor];
    // Stay below WindowSizeStayPut so dragging the panel narrow lets the board
    // scroll horizontally instead of locking the window to 140pt * cardCount.
    preferredBoardWidth.priority = NSLayoutPriorityWindowSizeStayPut - 1;
    preferredBoardWidth.active = YES;
    NSLayoutConstraint *boardMinHeight = [board.heightAnchor constraintGreaterThanOrEqualToConstant:210];
    // Saved profiles and update status must not raise the declared window minimum.
    boardMinHeight.priority = NSLayoutPriorityWindowSizeStayPut - 1;
    [NSLayoutConstraint activateConstraints:@[
        [self.applicationCards.leadingAnchor constraintEqualToAnchor:board.contentView.leadingAnchor],
        [self.applicationCards.topAnchor constraintEqualToAnchor:board.contentView.topAnchor],
        [self.applicationCards.widthAnchor constraintGreaterThanOrEqualToAnchor:board.contentView.widthAnchor],
        [self.applicationCards.heightAnchor constraintGreaterThanOrEqualToAnchor:board.contentView.heightAnchor],
        boardMinHeight
    ]];
    [stack addArrangedSubview:board]; YMFillWidth(board, stack);
    // The board alone takes spare height, leaving the saved list and other
    // rows at their preferred heights and card fitting unambiguous.
    [board setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [self.applicationCards setHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationVertical];
    [board setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    [board setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationVertical];

    self.pointerGuardHintLabel = [NSTextField labelWithString:@"鼠标默认留在实体屏；可在菜单栏切换「把鼠标留在实体屏」。"];
    self.pointerGuardHintLabel.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
    self.pointerGuardHintLabel.textColor = NSColor.secondaryLabelColor;
    self.pointerGuardHintLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.pointerGuardHintLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    [stack addArrangedSubview:self.pointerGuardHintLabel]; YMFillWidth(self.pointerGuardHintLabel, stack);

    self.savedProfilesView = [[YMSavedDisplayProfilesView alloc] initWithFrame:NSZeroRect];
    __weak ADController *weakSelf = self;
    self.savedProfilesView.onStart = ^(NSUInteger ordinal) {
        ADController *controller = weakSelf;
        if (!controller) return;
        NSError *error = nil;
        BOOL started = [controller startSavedProfileWithOrdinal:ordinal error:&error];
        if (!started) {
            NSString *message = nil;
            if (error && [error.domain isEqualToString:@"dev.chekusu.yomado.profile"]) {
                message = error.localizedDescription;
            }
            if (!message.length) message = @"当前无法启动虚拟屏，请稍后重试。";
            YMManagedDisplay *profile = [controller profileWithOrdinal:ordinal];
            if (profile && [controller.displayProfiles containsObject:profile] && !profile.display.isCreated) {
                controller.profileStartRejectionText = nil;
                profile.startFailureText = message;
                controller.pendingProfileRevealOrdinal = @(ordinal);
                [controller updateSavedProfilesPresentation];
            } else {
                controller.profileStartRejectionText = message;
                [controller updateSavedProfilesPresentation];
            }
            return;
        }
        controller.profileStartRejectionText = nil;
        [controller updateSavedProfilesPresentation];
    };
    self.savedProfilesView.onEdit = ^(NSUInteger ordinal) {
        [weakSelf presentProfileEditorForOrdinal:ordinal mode:YMDisplayProfileEditorModeEdit];
    };
    [stack addArrangedSubview:self.savedProfilesView]; YMFillWidth(self.savedProfilesView, stack);
    [self.savedProfilesView setContentHuggingPriority:NSLayoutPriorityDefaultLow
                                       forOrientation:NSLayoutConstraintOrientationVertical];
    [self.savedProfilesView setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                     forOrientation:NSLayoutConstraintOrientationVertical];

    self.wechatStatusLabel = Label(@"", 11, NSFontWeightRegular);
    self.wechatStatusLabel.hidden = YES;
    [stack addArrangedSubview:self.wechatStatusLabel]; YMFillWidth(self.wechatStatusLabel, stack);

    NSStackView *footer = YMStack(NSUserInterfaceLayoutOrientationHorizontal, 10);
    [footer addArrangedSubview:[self footerLink:@"yomado.app" action:@selector(openWebsite:) tooltip:@"官方网站 · https://yomado.app"]];
    NSTextField *version = [NSTextField labelWithString:[NSString stringWithFormat:@"v%@", YMAppVersion()]];
    version.font = [NSFont systemFontOfSize:11];
    version.textColor = NSColor.secondaryLabelColor;
    version.toolTip = [NSString stringWithFormat:@"版本 %@（构建 %@）", YMAppVersion(), [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"—"];
    [footer addArrangedSubview:version];
    self.updateButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"arrow.clockwise" accessibilityDescription:@"检查更新"] target:self action:@selector(checkForUpdates:)];
    self.updateButton.bordered = NO;
    self.updateButton.contentTintColor = NSColor.secondaryLabelColor;
    self.updateButton.toolTip = @"检查更新";
    [self.updateButton setAccessibilityLabel:@"检查更新"];
    [self.updateButton.widthAnchor constraintEqualToConstant:24].active = YES;
    [self.updateButton.heightAnchor constraintEqualToConstant:24].active = YES;
    [footer addArrangedSubview:self.updateButton];
    self.automaticUpdatesButton = [NSButton checkboxWithTitle:@"自动更新" target:self action:@selector(toggleAutomaticUpdates:)];
    self.automaticUpdatesButton.controlSize = NSControlSizeSmall;
    self.automaticUpdatesButton.font = [NSFont systemFontOfSize:11];
    self.automaticUpdatesButton.toolTip = @"定期检查正式版；下载和校验后，安全恢复工作区并重新打开应用";
    [footer addArrangedSubview:self.automaticUpdatesButton];
    [footer addArrangedSubview:YMSpacer()];
    [footer addArrangedSubview:[self footerLink:@"GitHub" action:@selector(openSource:) tooltip:@"开源代码 · github.com/chekusu/yomado"]];
    [footer addArrangedSubview:[self footerLink:@"MIT" action:@selector(openLicense:) tooltip:@"MIT 开源许可证"]];
    [stack addArrangedSubview:footer]; YMFillWidth(footer, stack);
    self.updateStatusRow = YMStack(NSUserInterfaceLayoutOrientationHorizontal, 8);
    self.updateStatusRow.hidden = YES;
    self.updateProgress = [[NSProgressIndicator alloc] init];
    self.updateProgress.style = NSProgressIndicatorStyleSpinning;
    self.updateProgress.controlSize = NSControlSizeSmall;
    [self.updateStatusRow addArrangedSubview:self.updateProgress];
    self.updateStatusLabel = [NSTextField labelWithString:@""];
    self.updateStatusLabel.font = [NSFont systemFontOfSize:11];
    self.updateStatusLabel.textColor = NSColor.secondaryLabelColor;
    self.updateStatusLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [self.updateStatusLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.updateStatusRow addArrangedSubview:self.updateStatusLabel];
    self.cancelUpdateButton = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"xmark.circle" accessibilityDescription:@"取消此次更新"] target:self action:@selector(cancelUpdate:)];
    self.cancelUpdateButton.bordered = NO;
    self.cancelUpdateButton.toolTip = @"取消此次更新";
    [self.updateStatusRow addArrangedSubview:self.cancelUpdateButton];
    [stack addArrangedSubview:self.updateStatusRow]; YMFillWidth(self.updateStatusRow, stack);

    // Status messages are retained for recovery diagnostics, not permanent UI.
    self.statusLabel = Label(@"", 12, NSFontWeightRegular);
    self.detailLabel = Label(@"", 11, NSFontWeightRegular);
    [self preparePanelPresenter];
}
- (void)displayParametersChanged:(NSNotification *)notification {
    (void)notification;
    [self updateInventory];
}
- (void)updateWeChatControls {
    if (self.previewMode || !self.windowRecovery) return;
    BOOL trusted = self.windowRecovery.accessibilityTrusted;
    self.wechatPermissionButton.hidden = trusted;
    self.wechatPermissionButton.enabled = !trusted;
    self.wechatPermissionGuide.hidden = trusted;
    self.permissionContainer.hidden = trusted;
    self.wechatRestoreButton.enabled = self.windowRecovery.canRestore;
    self.wechatRestoreButton.hidden = !self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay;
    self.wechatStatusLabel.stringValue = trusted
        ? (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay ? self.windowRecovery.statusText : @"微信保留额外的登录提示恢复处理；位置记录不包含聊天或登录信息。")
        : self.wechatPermissionMessage ?: @"辅助功能未开启 · 开启后可查看并移动各屏幕中的应用窗口。";
    self.wechatStatusLabel.hidden = trusted && !self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay;
    self.wechatStatusLabel.textColor = trusted ? NSColor.secondaryLabelColor : NSColor.labelColor;
}
- (void)refreshRecoveryTargetWithSnapshot:(NSArray<NSDictionary *> *)snapshot {
    BOOL pending = self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay;
    if (!pending) self.wechatDisplayID = 0;
    CGDirectDisplayID target = pending && self.wechatDisplayID ? self.wechatDisplayID : self.virtualDisplay.displayID;
    [self.windowRecovery refreshWithVirtualDisplayID:target displaySnapshot:snapshot];
}
- (void)reportApplicationError:(NSError *)error fallback:(NSString *)fallback {
    self.detailLabel.stringValue = error.localizedDescription ?: fallback;
    self.statusLabel.stringValue = @"应用窗口操作未完成";
    if (!self.previewMode && !self.displayCommandHeadless && !self.window.attachedSheet) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = @"未能移动窗口";
        alert.informativeText = self.detailLabel.stringValue;
        [alert addButtonWithTitle:@"好"];
        [self showWindow:nil];
        [alert beginSheetModalForWindow:self.window completionHandler:nil];
    }
}
- (void)dropApplication:(NSDictionary *)payload targetDisplayID:(CGDirectDisplayID)targetID {
    if (self.previewMode || self.updateWorkspaceBusy || self.armed || self.preparing || self.restoring || self.displayOperationInProgress || self.appOperationInProgress) return;
    YMManagedDisplay *destinationProfile = [self profileForDisplayID:targetID];
    if (destinationProfile && ![self canMoveIntoProfile:destinationProfile]) {
        [self reportApplicationError:nil fallback:@"这个虚拟屏的扩展模式或显示配置尚未通过检查，未移动任何窗口。请先恢复显示排列。"];
        return;
    }
    self.appOperationInProgress = YES;
    @try {
        NSURL *URL = [payload[@"applicationURL"] isKindOfClass:NSURL.class] ? payload[@"applicationURL"] : nil;
        NSString *bundleID = [payload[@"bundleIdentifier"] isKindOfClass:NSString.class] ? payload[@"bundleIdentifier"] : nil;
        if (!bundleID.length && URL) bundleID = [NSBundle bundleWithURL:URL].bundleIdentifier;
        CGDirectDisplayID sourceID = [payload[@"sourceDisplayID"] unsignedIntValue];
        BOOL toVirtual = [self profileForDisplayID:targetID] != nil;
        BOOL fromVirtual = [self profileForDisplayID:sourceID] != nil;
        NSError *error = nil; BOOL succeeded = NO; BOOL wechatOriginal = NO;
        [self updateInventory];
        if ([bundleID isEqualToString:@"com.tencent.xinWeChat"]) {
            if (toVirtual) {
                if (fromVirtual || (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay && self.wechatDisplayID != targetID)) {
                    [self reportApplicationError:nil fallback:@"微信请先返回原显示器，再移入另一块工作屏，以保留明确的恢复位置。"];
                    return;
                }
                self.wechatDisplayID = targetID;
                [self.windowRecovery refreshWithVirtualDisplayID:targetID displaySnapshot:DisplaySnapshot()];
                succeeded = [self.windowRecovery moveWeChatToVirtualFromDisplayID:sourceID error:&error];
            } else if (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay && sourceID == self.wechatDisplayID) {
                succeeded = [self.windowRecovery restoreWeChat:&error]; wechatOriginal = succeeded;
            } else if (fromVirtual) {
                succeeded = targetID
                    ? [self.appWorkspace restoreApplicationWithBundleIdentifier:bundleID fromDisplayID:sourceID toPhysicalDisplayID:targetID error:&error]
                    : [self.appWorkspace restoreApplicationWithBundleIdentifier:bundleID fromDisplayID:sourceID error:&error];
            }
        } else if (toVirtual) {
            if (!URL && bundleID.length) URL = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:bundleID];
            if (URL && [payload[@"sourceDisplayID"] isKindOfClass:NSNumber.class])
                succeeded = [self.appWorkspace moveApplicationAtURL:URL fromDisplayID:sourceID toDisplayID:targetID error:&error];
            else if (URL) succeeded = [self.appWorkspace moveApplicationAtURL:URL toDisplayID:targetID error:&error];
        } else if (fromVirtual && bundleID.length) {
            succeeded = targetID
                ? [self.appWorkspace restoreApplicationWithBundleIdentifier:bundleID fromDisplayID:sourceID toPhysicalDisplayID:targetID error:&error]
                : [self.appWorkspace restoreApplicationWithBundleIdentifier:bundleID fromDisplayID:sourceID error:&error];
        }
        if (!succeeded) [self reportApplicationError:error fallback:@"可在实体屏与虚拟屏之间拖动应用，或在虚拟屏之间移动。实体屏之间请直接拖动应用窗口。"];
        else {
            self.statusLabel.stringValue = wechatOriginal ? @"微信已返回记录的原显示器" : toVirtual ? @"应用窗口已移入工作屏" : @"应用窗口已返回实体屏";
            self.detailLabel.stringValue = @"窗口位置已核对，应用图标随实际位置更新。";
        }
    } @finally {
        self.appOperationInProgress = NO;
        [self updateInventory];
    }
}
- (void)chooseApplicationMenuItem:(NSMenuItem *)item {
    NSDictionary *choice = item.representedObject;
    [self dropApplication:choice[@"payload"] targetDisplayID:[choice[@"targetID"] unsignedIntValue]];
}
- (NSURL *)validatedApplicationBundleURL:(NSURL *)candidate {
    if (![candidate isKindOfClass:NSURL.class] || !candidate.isFileURL) return nil;
    NSURL *canonical = candidate.URLByResolvingSymlinksInPath.URLByStandardizingPath;
    if (![canonical.pathExtension.lowercaseString isEqualToString:@"app"]) return nil;
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:canonical.path isDirectory:&directory] || !directory)
        return nil;
    NSBundle *bundle = [NSBundle bundleWithURL:canonical];
    return bundle.bundleIdentifier.length ? canonical : nil;
}
- (NSURL *)resolveApplicationURLForSpec:(NSString *)rawSpec {
    if (![rawSpec isKindOfClass:NSString.class]) return nil;
    NSString *spec = [rawSpec stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!spec.length || spec.length > 1024) return nil;
    if ([spec hasPrefix:@"/"] || [spec hasPrefix:@"~"]) {
        NSString *expanded = spec.stringByExpandingTildeInPath;
        return [self validatedApplicationBundleURL:[NSURL fileURLWithPath:expanded]];
    }
    NSURL *byAccess = [self validatedApplicationBundleURL:
        [self.appWorkspace URLForApplicationWithBundleIdentifier:spec]];
    if (byAccess) return byAccess;
    if (!self.displayProfilesPreferenceStore) {
        NSURL *byWorkspace = [self validatedApplicationBundleURL:
            [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:spec]];
        if (byWorkspace) return byWorkspace;
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.terminated || !app.bundleURL) continue;
            if ((app.bundleIdentifier && [app.bundleIdentifier caseInsensitiveCompare:spec] == NSOrderedSame) ||
                (app.localizedName && [app.localizedName caseInsensitiveCompare:spec] == NSOrderedSame)) {
                NSURL *valid = [self validatedApplicationBundleURL:app.bundleURL];
                if (valid) return valid;
            }
        }
    }
    if (![spec containsString:@"/"] && ![spec containsString:@".."]) {
        NSString *base = [spec.pathExtension.lowercaseString isEqualToString:@"app"]
            ? spec.stringByDeletingPathExtension : spec;
        if (base.length) {
            NSArray<NSString *> *dirs = @[
                @"/Applications",
                @"/System/Applications",
                @"/System/Applications/Utilities",
                [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]
            ];
            for (NSString *dir in dirs) {
                NSString *candidate = [dir stringByAppendingPathComponent:
                    [base stringByAppendingPathExtension:@"app"]];
                NSURL *valid = [self validatedApplicationBundleURL:[NSURL fileURLWithPath:candidate]];
                if (valid) return valid;
            }
        }
    }
    return nil;
}
- (void)openApplicationAtURL:(NSURL *)URL
             targetDisplayID:(CGDirectDisplayID)targetID
                    headless:(BOOL)headless
                  completion:(void (^)(BOOL succeeded, YMWorkspaceOpenMode mode,
                                       NSUInteger placedWindows, NSString *bundleID,
                                       NSString *appName, NSError *error))completion {
    if (self.previewMode || self.updateWorkspaceBusy || self.armed || self.preparing ||
        self.restoring || self.displayOperationInProgress || self.appOperationInProgress) {
        NSError *busyError = [NSError errorWithDomain:YMAppWorkspaceErrorDomain code:1
            userInfo:@{NSLocalizedDescriptionKey: @"另一个屏幕或窗口操作正在进行，请稍后重试。"}];
        if (completion) completion(NO, YMWorkspaceOpenModeNone, 0, nil, nil, busyError);
        return;
    }
    YMManagedDisplay *destinationProfile = [self profileForDisplayID:targetID];
    if (!destinationProfile || ![self canMoveIntoProfile:destinationProfile]) {
        NSString *msg = @"这个虚拟屏的扩展模式或显示配置尚未通过检查，未打开任何窗口。请先启动或恢复虚拟屏。";
        NSError *targetError = [NSError errorWithDomain:YMAppWorkspaceErrorDomain code:8
            userInfo:@{NSLocalizedDescriptionKey: msg}];
        BOOL priorHeadless = self.displayCommandHeadless;
        if (headless) self.displayCommandHeadless = YES;
        @try { [self reportApplicationError:targetError fallback:msg]; }
        @finally { self.displayCommandHeadless = priorHeadless; }
        if (completion) completion(NO, YMWorkspaceOpenModeNone, 0, nil, nil, targetError);
        return;
    }
    NSURL *canonical = [self validatedApplicationBundleURL:URL];
    NSBundle *bundle = canonical ? [NSBundle bundleWithURL:canonical] : nil;
    NSString *bundleID = bundle.bundleIdentifier;
    NSString *appName = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
        ?: [bundle objectForInfoDictionaryKey:@"CFBundleName"]
        ?: canonical.lastPathComponent.stringByDeletingPathExtension;
    self.appOperationInProgress = YES;
    [self updateInventory];
    __weak ADController *weakSelf = self;
    [self.appWorkspace openApplicationAtURL:URL
                                onDisplayID:targetID
                                 completion:^(BOOL succeeded, YMWorkspaceOpenMode mode,
                                              NSUInteger placedWindowCount, NSError *error) {
        ADController *controller = weakSelf;
        if (!controller) return;
        controller.appOperationInProgress = NO;
        if (!succeeded) {
            BOOL priorHeadless = controller.displayCommandHeadless;
            if (headless) controller.displayCommandHeadless = YES;
            @try {
                [controller reportApplicationError:error
                    fallback:@"未能在虚拟屏打开或新建应用窗口；原有窗口保持不变。"];
            } @finally {
                controller.displayCommandHeadless = priorHeadless;
            }
        } else {
            controller.statusLabel.stringValue = mode == YMWorkspaceOpenModeNewWindow
                ? @"已在工作屏新建应用窗口" : @"已在工作屏打开应用窗口";
            controller.detailLabel.stringValue = mode == YMWorkspaceOpenModeNewWindow
                ? @"原有屏幕上的窗口保持不动，仅把新建窗口放入目标虚拟屏。"
                : @"应用已在后台启动并移入目标虚拟屏。";
        }
        [controller updateInventory];
        if (completion) completion(succeeded, mode, placedWindowCount, bundleID, appName, error);
    }];
}
- (void)openApplicationMenuItem:(NSMenuItem *)item {
    NSDictionary *choice = [item.representedObject isKindOfClass:NSDictionary.class] ? item.representedObject : nil;
    NSURL *URL = [choice[@"applicationURL"] isKindOfClass:NSURL.class] ? choice[@"applicationURL"] : nil;
    CGDirectDisplayID targetID = [choice[@"targetID"] unsignedIntValue];
    if (!URL || !targetID) return;
    [self openApplicationAtURL:URL targetDisplayID:targetID headless:NO completion:nil];
}
- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
    (void)sender;
    if (!url.isFileURL) return NO;
    if ([url.pathExtension.lowercaseString isEqualToString:@"app"]) return YES;
    BOOL directory = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:url.path isDirectory:&directory] && directory;
}
- (void)chooseApplicationBundleToOpen:(NSMenuItem *)item {
    CGDirectDisplayID targetID = [item.representedObject respondsToSelector:@selector(unsignedIntValue)]
        ? [item.representedObject unsignedIntValue] : 0;
    if (self.previewMode || !targetID || ![self profileForDisplayID:targetID] ||
        self.appOperationInProgress || self.displayOperationInProgress || self.window.attachedSheet) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"选择要在此虚拟屏打开的应用";
    panel.prompt = @"在此屏打开";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.treatsFilePackagesAsDirectories = NO;
    panel.delegate = self;
    NSURL *applicationsURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
    if ([NSFileManager.defaultManager fileExistsAtPath:applicationsURL.path])
        panel.directoryURL = applicationsURL;
    __weak ADController *weakSelf = self;
    void (^handleResponse)(NSModalResponse) = ^(NSModalResponse response) {
        if (response != NSModalResponseOK || !panel.URL) return;
        [weakSelf openApplicationAtURL:panel.URL targetDisplayID:targetID headless:NO completion:nil];
    };
    if (self.window.visible) [panel beginSheetModalForWindow:self.window completionHandler:handleResponse];
    else [panel beginWithCompletionHandler:handleResponse];
}
- (void)chooseApplicationForDisplayID:(CGDirectDisplayID)displayID {
    if (self.previewMode || (displayID && ![self profileForDisplayID:displayID])) return;
    [self updateInventory];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:displayID ? @"向虚拟屏添加或打开应用" : @"选择要移回的应用"];
    NSMutableArray<NSNumber *> *sources = [NSMutableArray array];
    if (displayID) [sources addObject:@0];
    for (YMManagedDisplay *profile in [self activeProfiles])
        if (profile.display.displayID != displayID) [sources addObject:@(profile.display.displayID)];

    if (displayID) {
        [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"在此屏打开或新建窗口"]];
        NSMenuItem *browse = [self menuItem:@"选择应用在此屏打开…"
                                     action:@selector(chooseApplicationBundleToOpen:) profile:nil];
        browse.representedObject = @(displayID);
        browse.image = [NSImage imageWithSystemSymbolName:@"plus.rectangle.on.folder" accessibilityDescription:nil];
        [menu addItem:browse];

        NSMutableDictionary<NSString *, NSDictionary *> *openCandidates = [NSMutableDictionary dictionary];
        NSMutableSet<NSString *> *bundlesWithWindows = [NSMutableSet set];
        NSMutableArray<NSNumber *> *allScreens = [NSMutableArray arrayWithObject:@0];
        for (YMManagedDisplay *profile in [self activeProfiles])
            [allScreens addObject:@(profile.display.displayID)];
        for (NSNumber *screenID in allScreens) {
            for (NSDictionary *row in [self.appWorkspace rowsForDisplayID:screenID.unsignedIntValue]) {
                NSString *bundleID = row[@"bundleIdentifier"];
                NSURL *appURL = [row[@"appURL"] isKindOfClass:NSURL.class] ? row[@"appURL"] : nil;
                if (!YMWorkspaceGenericMutationAllowed(bundleID) || !appURL) continue;
                [bundlesWithWindows addObject:bundleID];
                if (!openCandidates[bundleID]) {
                    NSMutableDictionary *entry = [@{
                        @"bundleIdentifier": bundleID,
                        @"appName": row[@"appName"] ?: bundleID,
                        @"appURL": appURL
                    } mutableCopy];
                    if (row[@"appIcon"]) entry[@"appIcon"] = row[@"appIcon"];
                    openCandidates[bundleID] = entry;
                }
            }
        }
        for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
            if (app.terminated || app.activationPolicy != NSApplicationActivationPolicyRegular) continue;
            NSString *bundleID = app.bundleIdentifier;
            if (!YMWorkspaceGenericMutationAllowed(bundleID) || !app.bundleURL || openCandidates[bundleID]) continue;
            NSMutableDictionary *entry = [@{
                @"bundleIdentifier": bundleID,
                @"appName": app.localizedName ?: bundleID,
                @"appURL": app.bundleURL
            } mutableCopy];
            if (app.icon) entry[@"appIcon"] = app.icon;
            openCandidates[bundleID] = entry;
        }
        NSArray *sortedCandidates = [openCandidates.allValues sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [a[@"appName"] localizedCaseInsensitiveCompare:b[@"appName"]];
            }];
        for (NSDictionary *candidate in sortedCandidates) {
            BOOL hasWindows = [bundlesWithWindows containsObject:candidate[@"bundleIdentifier"]];
            NSString *suffix = hasWindows ? @"新建窗口" : @"打开窗口";
            NSMenuItem *item = [self menuItem:[NSString stringWithFormat:@"%@ · %@", candidate[@"appName"], suffix]
                                       action:@selector(openApplicationMenuItem:) profile:nil];
            item.representedObject = @{@"applicationURL": candidate[@"appURL"], @"targetID": @(displayID)};
            NSImage *icon = [candidate[@"appIcon"] copy];
            if (icon) { icon.size = NSMakeSize(16, 16); item.image = icon; }
            [menu addItem:item];
        }
    }

    NSMutableArray<NSMenuItem *> *moveItems = [NSMutableArray array];
    for (NSNumber *source in sources) {
        YMManagedDisplay *profile = [self profileForDisplayID:source.unsignedIntValue];
        NSString *sourceName = profile ? [self titleForProfile:profile] : @"实体屏";
        for (NSDictionary *row in [self.appWorkspace rowsForDisplayID:source.unsignedIntValue]) {
            NSString *bundleID = row[@"bundleIdentifier"];
            if (!bundleID.length || [bundleID isEqualToString:NSBundle.mainBundle.bundleIdentifier]) continue;
            NSMutableDictionary *payload = [@{@"bundleIdentifier":bundleID, @"sourceDisplayID":source} mutableCopy];
            if (row[@"appURL"]) payload[@"applicationURL"] = row[@"appURL"];
            NSMenuItem *item = [self menuItem:[NSString stringWithFormat:@"%@ · %@", row[@"appName"], sourceName]
                                      action:@selector(chooseApplicationMenuItem:) profile:nil];
            item.representedObject = @{@"payload":payload, @"targetID":@(displayID)};
            NSImage *icon = [row[@"appIcon"] copy];
            if (icon) { icon.size = NSMakeSize(16, 16); item.image = icon; }
            [moveItems addObject:item];
        }
    }
    if (moveItems.count) {
        if (displayID && menu.numberOfItems) {
            [menu addItem:NSMenuItem.separatorItem];
            [menu addItem:[NSMenuItem sectionHeaderWithTitle:@"移入已有窗口"]];
        }
        for (NSMenuItem *item in moveItems) [menu addItem:item];
    }
    if (!menu.numberOfItems)
        [menu addItem:[[NSMenuItem alloc] initWithTitle:displayID ? @"请先选择要打开的应用" : @"虚拟屏中没有可移回的应用" action:nil keyEquivalent:@""]];
    NSView *anchor = self.workspaceViews[@(displayID)] ?: self.window.contentView;
    CGFloat bottom = [anchor isKindOfClass:YMAppWorkspaceView.class] ? anchor.bounds.size.width / ((YMAppWorkspaceView *)anchor).displayAspectRatio : 44;
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(MAX(18, anchor.bounds.size.width - 54), bottom) inView:anchor];
}
- (void)updateApplicationCardsWithSnapshot:(NSArray<NSDictionary *> *)snapshot {
    if (!self.applicationCards || !self.workspaceViews) return;
    // Keep the native drag source and menu anchor alive until tracking ends.
    // Inventory/recovery may still run; the next tick reconciles the presentation.
    if ([YMAppWorkspaceView hasActiveInteraction]) return;
    NSMutableArray<NSDictionary *> *displays = [NSMutableArray array];
    for (NSDictionary *item in snapshot) {
        if (![item[@"isActive"] boolValue] || ![item[@"isOnline"] boolValue]) continue;
        if (![item[@"isVirtual"] boolValue] || self.previewMode || [self profileForDisplayID:[item[@"displayID"] unsignedIntValue]])
            [displays addObject:item];
    }
    [displays sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult result = [a[@"x"] compare:b[@"x"]];
        return result == NSOrderedSame ? [a[@"y"] compare:b[@"y"]] : result;
    }];
    NSArray<NSNumber *> *ids = [displays valueForKey:@"displayID"];
    NSMutableArray<NSString *> *layoutSignature = [NSMutableArray array];
    double logicalWidth = 0, logicalHeight = 0;
    for (NSDictionary *item in displays) {
        logicalWidth += [item[@"logicalWidth"] doubleValue];
        logicalHeight = MAX(logicalHeight, [item[@"logicalHeight"] doubleValue]);
        [layoutSignature addObject:[NSString stringWithFormat:@"%@:%@:%@:%@:%@", item[@"displayID"], item[@"logicalWidth"], item[@"logicalHeight"], item[@"x"], item[@"y"]]];
    }
    if (![self.workspaceLayoutSignature isEqualToArray:layoutSignature]) {
        for (NSView *view in self.applicationCards.arrangedSubviews.copy) {
            [self.applicationCards removeArrangedSubview:view]; [view removeFromSuperview];
        }
        [self.workspaceViews removeAllObjects];
        self.workspaceViewIDs = ids.copy;
        self.workspaceLayoutSignature = layoutSignature.copy;
        for (NSDictionary *item in displays) {
            CGDirectDisplayID displayID = [item[@"displayID"] unsignedIntValue];
            YMAppWorkspaceView *view = [[YMAppWorkspaceView alloc] initWithFrame:NSZeroRect];
            view.displayID = displayID;
            view.physicalDisplay = ![item[@"isVirtual"] boolValue];
            __weak ADController *weakSelf = self;
            view.onDropApplication = ^(NSDictionary *payload) { [weakSelf dropApplication:payload targetDisplayID:displayID]; };
            view.onChooseApplication = ^{ [weakSelf chooseApplicationForDisplayID:displayID]; };
            view.onManageDisplay = ^{ [weakSelf manageDisplayID:displayID]; };
            view.onRestoreBundleIdentifier = ^(NSString *identifier) {
                [weakSelf dropApplication:@{@"bundleIdentifier":identifier, @"sourceDisplayID":@(displayID)} targetDisplayID:0];
            };
            view.onRequestAccessibilityPermission = ^{ [weakSelf wechatPermission:nil]; };
            [self.applicationCards addArrangedSubview:view];
            CGFloat fraction = [item[@"logicalWidth"] doubleValue] / MAX(1, logicalWidth);
            NSLayoutConstraint *fillWidth = [view.widthAnchor constraintEqualToAnchor:self.applicationCards.widthAnchor multiplier:fraction constant:-14.0 * (CGFloat)(displays.count - 1) * fraction];
            // Both card constraints stay below the window's stay-put priority, so
            // cards shrink, or the board scrolls, rather than the window growing.
            fillWidth.priority = NSLayoutPriorityWindowSizeStayPut - 2;
            fillWidth.active = YES;
            // Fit the tallest display to the visible board so every card keeps one
            // shared scale. The required minimum width wins in a very small window.
            NSLayoutConstraint *fitHeight = [view.heightAnchor constraintLessThanOrEqualToAnchor:self.applicationCards.enclosingScrollView.contentView.heightAnchor
                multiplier:[item[@"logicalHeight"] doubleValue] / MAX(1, logicalHeight)];
            fitHeight.priority = NSLayoutPriorityWindowSizeStayPut - 1;
            fitHeight.active = YES;
            [view.widthAnchor constraintGreaterThanOrEqualToConstant:140].active = YES;
            self.workspaceViews[@(displayID)] = view;
        }
    }
    for (NSDictionary *item in displays) {
        CGDirectDisplayID displayID = [item[@"displayID"] unsignedIntValue];
        YMAppWorkspaceView *view = self.workspaceViews[@(displayID)];
        YMManagedDisplay *profile = [self profileForDisplayID:displayID];
        view.displayName = profile ? [self titleForProfile:profile] : item[@"name"] ?: @"显示器";
        view.displayAspectRatio = [item[@"logicalWidth"] doubleValue] / MAX(1, [item[@"logicalHeight"] doubleValue]);
        view.displayDetail = [NSString stringWithFormat:@"%@ × %@%@", item[@"logicalWidth"], item[@"logicalHeight"], [item[@"isMain"] boolValue] ? @" · 主屏" : @""];
        NSArray *rows = self.previewMode ? @[] : [self.appWorkspace rowsForDisplayID:displayID];
        if (self.previewMode) {
            NSArray *names = displayID == 902 ? @[@"Blender", @"Unity"] : displayID == 903 ? @[@"Safari"] : displayID == 900 ? @[@"Finder", @"Notes"] : @[@"Mail"];
            NSDictionary *symbols = @{@"Blender":@"cube", @"Unity":@"gamecontroller", @"Safari":@"safari", @"Finder":@"face.smiling", @"Notes":@"note.text", @"Mail":@"envelope"};
            NSMutableArray *fixtures = [NSMutableArray array];
            for (NSString *name in names) [fixtures addObject:@{@"appName":name, @"bundleIdentifier":[@"example." stringByAppendingString:name], @"pid":@0, @"windowCount":@1, @"managedWindowCount":@1, @"appIcon":[NSImage imageWithSystemSymbolName:symbols[name] accessibilityDescription:name]}];
            rows = fixtures;
        }
        BOOL trusted = self.previewMode ? YES : self.appWorkspace.accessibilityTrusted;
        view.statusText = @"";
        view.acceptsApplications = self.previewMode || !profile || [self canMoveIntoProfile:profile];
        BOOL ready = !self.updateWorkspaceBusy && !self.armed && !self.preparing && !self.restoring && !self.displayOperationInProgress && !self.appOperationInProgress;
        [view updateRows:rows virtualDisplayAvailable:ready accessibilityTrusted:trusted];
    }
}
- (void)wechatPermission:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    NSError *error = nil;
    BOOL opened = [self.windowRecovery openAccessibilitySettings:&error];
    self.wechatPermissionMessage = opened
        ? @"设置已打开，仍需你开启 yomado 开关。授权后这里会自动更新。"
        : error.localizedDescription ?: @"请手动进入系统设置的控制权限页面，开启 yomado。";
    [self updateWeChatControls];
}
- (void)wechatMove:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    [self dropApplication:@{@"bundleIdentifier":@"com.tencent.xinWeChat", @"sourceDisplayID":@0}
         targetDisplayID:self.virtualDisplay.displayID];
}
- (void)wechatRestore:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    [self dropApplication:@{@"bundleIdentifier":@"com.tencent.xinWeChat", @"sourceDisplayID":@(self.wechatDisplayID)} targetDisplayID:0];
}
- (void)preparePanelPresenter {
    [self.panelPresenter invalidate];
    self.panelPresenter = (!self.previewMode && self.window)
        ? [[YMControlPanelPresenter alloc] initWithWindow:self.window] : nil;
}
- (void)showWindow:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    [self.panelPresenter open];
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)hasVisibleWindows {
    (void)application;
    (void)hasVisibleWindows;
    [self showWindow:nil];
    return NO;
}
- (BOOL)windowShouldClose:(NSWindow *)window {
    if (window == self.window && !self.previewMode) {
        [self.panelPresenter closeWindow:window];
        return NO;
    }
    [window orderOut:nil];
    return NO;
}
- (NSArray<NSDictionary *> *)controllerDisplaySnapshot {
    return DisplaySnapshot();
}
- (void)updateInventory {
    if (self.updatingInventory) return;
    self.updatingInventory = YES;
    @try {
        NSArray *snapshot;
        if (self.previewMode)
            snapshot = self.previewSnapshot;
        else if (self.inventorySnapshotProvider)
            snapshot = self.inventorySnapshotProvider();
        else
            snapshot = DisplaySnapshot();
        if (!self.previewMode) {
            [self refreshRecoveryTargetWithSnapshot:snapshot];
            NSMutableArray *ids = [NSMutableArray array];
            for (YMManagedDisplay *profile in [self activeProfiles]) [ids addObject:@(profile.display.displayID)];
            [self.appWorkspace refreshWithVirtualDisplayIDs:ids displaySnapshot:snapshot];
            [self updateWeChatControls];
            if (self.inputLeases) {
                self.inputLeases.pointerGuardEnabled = self.pointerGuardEnabled && !self.armed && !self.layoutChangedForTrial;
                [self.inputLeases updatePointerGuardWithDisplaySnapshot:snapshot
                                                 ownedVirtualDisplayIDs:ids
                                                   accessibilityTrusted:self.appWorkspace.accessibilityTrusted];
            }
            if (self.pointerGuardHintLabel) {
                if (!self.appWorkspace.accessibilityTrusted) {
                    self.pointerGuardHintLabel.stringValue = @"未开启辅助功能时不会拦截鼠标，可直接将鼠标移入虚拟屏拖回窗口。";
                } else if (self.pointerGuardEnabled) {
                    self.pointerGuardHintLabel.stringValue = @"鼠标默认留在实体屏；可在菜单栏切换「把鼠标留在实体屏」。";
                } else {
                    self.pointerGuardHintLabel.stringValue = @"「把鼠标留在实体屏」已关闭；鼠标可自由移入虚拟屏。";
                }
            }
        }
        [self updateApplicationCardsWithSnapshot:snapshot];
        NSUInteger physicalCount = 0, virtualCount = 0;
        for (NSDictionary *item in snapshot) {
            if (![item[@"isActive"] boolValue] || ![item[@"isOnline"] boolValue]) continue;
            if ([item[@"isVirtual"] boolValue]) virtualCount++; else physicalCount++;
        }
        self.inventoryLabel.stringValue = [NSString stringWithFormat:@"%lu 块实体屏 · %lu 块虚拟屏", (unsigned long)physicalCount, (unsigned long)virtualCount];
        BOOL busy = self.updateWorkspaceBusy || self.armed || self.preparing || self.restoring || self.layoutChangedForTrial || self.recoveryRequested || self.displayOperationInProgress || self.appOperationInProgress;
        self.addDisplayButton.enabled = !self.previewMode && !busy && !self.topologyRecoverySnapshot
            && !self.profileEditor && self.window.attachedSheet == nil;
        [self updateSavedProfilesPresentation];
        if (self.profileEditorFocusPending && !self.profileEditor && self.window.attachedSheet == nil) {
            [self restoreProfileEditorFocus];
        }
        self.statusPill.text = busy ? @"正在更新" : self.topologyRecoverySnapshot ? @"显示排列待恢复" : virtualCount ? @"工作屏已就绪" : @"尚未启动";
        self.statusPill.tint = busy ? NSColor.systemOrangeColor : virtualCount ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
        if (self.previewMode) {
            self.permissionContainer.hidden = YES;
            self.wechatRestoreButton.hidden = YES;
            self.wechatStatusLabel.hidden = YES;
            self.statusLabel.stringValue = @"";
            self.detailLabel.stringValue = @"界面示例 · 应用图标为示意；不会读取本机窗口。";
        }
    } @finally { self.updatingInventory = NO; }
}
- (void)powerAssertions:(BOOL)on {
    if (self.previewMode) return;
    if (on) {
        if (self.systemAssertion == kIOPMNullAssertionID)
            IOPMAssertionCreateWithName(kIOPMAssertionTypeNoIdleSleep, kIOPMAssertionLevelOn,
                CFSTR("Yomado virtual desktop"), &_systemAssertion);
        if (self.displayAssertion == kIOPMNullAssertionID)
            IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep, kIOPMAssertionLevelOn,
                CFSTR("Yomado virtual desktop rendering"), &_displayAssertion);
    } else {
        if (self.systemAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(self.systemAssertion);
        if (self.displayAssertion != kIOPMNullAssertionID) IOPMAssertionRelease(self.displayAssertion);
        self.systemAssertion = self.displayAssertion = kIOPMNullAssertionID;
    }
}
- (BOOL)setVirtualMain:(BOOL)virtualMain {
    if (self.previewMode) return NO;
    CGDisplayConfigRef config = NULL;
    if (CGBeginDisplayConfiguration(&config) != kCGErrorSuccess || !config) return NO;
    CGDirectDisplayID vd = self.virtualDisplay.displayID;
    CGDirectDisplayID primary = virtualMain ? vd : self.originalMain;
    if (!virtualMain && (!primary || !ADDisplayActive(primary))) {
        for (NSDictionary *item in DisplaySnapshot()) {
            CGDirectDisplayID candidate = [item[@"displayID"] unsignedIntValue];
            if (ADDisplayActive(candidate) && ![VDVirtualDisplay isVirtualDisplay:candidate]) { primary = candidate; break; }
        }
    }
    if (!primary || !ADDisplayActive(primary)) { CGCancelDisplayConfiguration(config); return NO; }
    int32_t originalX = 0, originalY = 0;
    if (!virtualMain) {
        for (NSDictionary *item in self.originalLayout) {
            if ([item[@"displayID"] unsignedIntValue] == primary) {
                originalX = [item[@"x"] intValue];
                originalY = [item[@"y"] intValue];
                break;
            }
        }
    }
    int32_t x = (int32_t)CGDisplayBounds(primary).size.width;
    CGError err = CGConfigureDisplayOrigin(config, primary, 0, 0);
    for (NSDictionary *item in self.originalLayout) {
        CGDirectDisplayID ident = [item[@"displayID"] unsignedIntValue];
        if (ident == primary || (virtualMain && ident == vd) || !ADDisplayOnline(ident)) continue;
        int32_t px = virtualMain ? x : [item[@"x"] intValue] - originalX;
        int32_t py = virtualMain ? 0 : [item[@"y"] intValue] - originalY;
        if (err == kCGErrorSuccess) err = CGConfigureDisplayOrigin(config, ident, px, py);
        if (virtualMain) x += (int32_t)CGDisplayBounds(ident).size.width;
    }
    if (err != kCGErrorSuccess) { CGCancelDisplayConfiguration(config); return NO; }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly) == kCGErrorSuccess;
}
- (BOOL)profileActionsAvailableForEditor:(YMDisplayProfileEditor *)editor {
    if (self.previewMode || self.updateWorkspaceBusy || self.appOperationInProgress || self.displayOperationInProgress
        || self.armed || self.preparing || self.restoring || self.layoutChangedForTrial || self.recoveryRequested
        || self.topologyRecoverySnapshot || self.profileEditorCommitInProgress) return NO;
    id attached = self.window.attachedSheet;
    if (editor) {
        if (editor != self.profileEditor) return NO;
        if (attached && attached != editor.window) return NO;
        return YES;
    }
    return attached == nil;
}
- (YMManagedDisplay *)profileWithOrdinal:(NSUInteger)ordinal {
    if (!ordinal) return nil;
    for (YMManagedDisplay *profile in self.displayProfiles)
        if (profile.ordinal == ordinal) return profile;
    return nil;
}
- (void)failProfileRequest:(NSError **)error message:(NSString *)message {
    if (error) *error = [NSError errorWithDomain:@"dev.chekusu.yomado.profile" code:1
        userInfo:@{NSLocalizedDescriptionKey:message ?: @"当前无法完成该操作，请稍后重试。"}];
}
- (BOOL)acceptProfileDraft:(YMDisplayProfileDraft *)draft
                      mode:(YMDisplayProfileEditorMode)mode
                   ordinal:(NSUInteger)ordinal
                    editor:(YMDisplayProfileEditor *)editor
                     error:(NSError **)error {
    if (mode != YMDisplayProfileEditorModeCreate && mode != YMDisplayProfileEditorModeEdit
        && mode != YMDisplayProfileEditorModeRename) {
        [self failProfileRequest:error message:@"不支持的编辑模式。"];
        return NO;
    }
    if (mode == YMDisplayProfileEditorModeCreate) {
        if (ordinal != 0) { [self failProfileRequest:error message:@"新建请求无效。"]; return NO; }
    } else if (!ordinal) {
        [self failProfileRequest:error message:@"未找到要编辑的虚拟屏。"];
        return NO;
    }
    if (!editor || editor != self.profileEditor || self.profileEditorCommitInProgress) {
        [self failProfileRequest:error message:@"配置表单已失效，请关闭后重试。"];
        return NO;
    }
    if (![self profileActionsAvailableForEditor:editor]) {
        [self failProfileRequest:error message:@"当前无法保存配置，请稍后重试。"];
        return NO;
    }
    BOOL validateSettings = mode != YMDisplayProfileEditorModeRename;
    YMDisplayProfileDraft *normalized = [draft normalizedCopyValidatingDisplaySettings:validateSettings error:error];
    if (!normalized) return NO;
    YMManagedDisplay *target = nil;
    if (mode == YMDisplayProfileEditorModeCreate) {
        NSUInteger next = 1;
        for (YMManagedDisplay *profile in self.displayProfiles) next = MAX(next, profile.ordinal + 1);
        if (next > UINT16_MAX) {
            [self failProfileRequest:error message:@"已达到可用的屏幕编号上限。"];
            return NO;
        }
        ordinal = next;
    } else {
        target = [self profileWithOrdinal:ordinal];
        if (!target || ![self.displayProfiles containsObject:target]) {
            [self failProfileRequest:error message:@"未找到要编辑的虚拟屏。"];
            return NO;
        }
        if (mode == YMDisplayProfileEditorModeEdit && target.display.isCreated) {
            [self failProfileRequest:error message:@"运行中的虚拟屏请先关闭后再修改显示设置。"];
            return NO;
        }
    }
    self.profileEditorCommitInProgress = YES;
    @try {
        if (mode == YMDisplayProfileEditorModeCreate) {
            NSUInteger height = normalized.width == 2560 ? 1440 : 1080;
            YMManagedDisplay *created = [self newProfileWithOrdinal:ordinal name:normalized.name
                width:normalized.width height:height hiDPI:normalized.hiDPI];
            [self.displayProfiles addObject:created];
            [self saveDisplayProfiles];
            [self selectProfile:created];
            if (self.selectedProfile == created)
                [self createSelectedProfilePersistingOnSuccess:NO];
            return YES;
        }
        if (mode == YMDisplayProfileEditorModeRename) {
            target.friendlyName = normalized.name;
            [self saveDisplayProfiles];
            [self updateInventory];
            self.statusLabel.stringValue = @"名称已保存";
            self.detailLabel.stringValue = target.display.isCreated
                ? @"界面中的名称已更新；系统显示器名称将在这块虚拟屏下次启动时更新。"
                : @"下次启动这块虚拟屏时会使用新名称。";
            return YES;
        }
        target.friendlyName = normalized.name;
        target.width = normalized.width;
        target.height = normalized.width == 2560 ? 1440 : 1080;
        target.hiDPI = normalized.hiDPI;
        [self saveDisplayProfiles];
        [self updateInventory];
        self.statusLabel.stringValue = @"设置已保存";
        self.detailLabel.stringValue = @"启动这块虚拟屏时会使用新的名称与显示设置。";
        return YES;
    } @finally {
        self.profileEditorCommitInProgress = NO;
    }
}
- (BOOL)startSavedProfileWithOrdinal:(NSUInteger)ordinal error:(NSError **)error {
    if (![self profileActionsAvailableForEditor:nil]) {
        [self failProfileRequest:error message:@"当前无法启动虚拟屏，请稍后重试。"];
        return NO;
    }
    YMManagedDisplay *profile = [self profileWithOrdinal:ordinal];
    if (!profile || ![self.displayProfiles containsObject:profile] || profile.display.isCreated || profile.starting) {
        [self failProfileRequest:error message:@"未找到可启动的虚拟屏。"];
        return NO;
    }
    [self selectProfile:profile];
    if (self.selectedProfile != profile) {
        [self failProfileRequest:error message:@"当前无法启动虚拟屏，请稍后重试。"];
        return NO;
    }
    [self createSelectedProfilePersistingOnSuccess:NO];
    return profile.starting || profile.display.isCreated || profile.topologyVerified
        || self.displayOperationInProgress || self.topologyRecoverySnapshot != nil
        || profile.startFailureText.length > 0;
}
- (NSArray<YMSavedDisplayProfileRow *> *)savedProfileRows {
    BOOL available = [self profileActionsAvailableForEditor:nil];
    BOOL recoveryPending = self.topologyRecoverySnapshot != nil;
    NSMutableArray<YMSavedDisplayProfileRow *> *rows = [NSMutableArray array];
    for (YMManagedDisplay *profile in self.displayProfiles) {
        if (profile.display.isCreated) continue;
        NSString *detail = [NSString stringWithFormat:@"%lu × %lu%@",
            (unsigned long)profile.width, (unsigned long)profile.height,
            profile.hiDPI ? @" · HiDPI" : @""];
        NSString *message = @"";
        if (profile.starting) message = @"启动中…";
        else if (recoveryPending) message = @"显示排列待恢复，请先使用恢复入口。";
        else if (profile.startFailureText.length) message = profile.startFailureText;
        BOOL actionable = available && !profile.starting && !recoveryPending;
        [rows addObject:[[YMSavedDisplayProfileRow alloc] initWithOrdinal:profile.ordinal
            name:[self titleForProfile:profile] detail:detail message:message
            starting:profile.starting canStart:actionable canEdit:actionable]];
    }
    return rows;
}
- (NSString *)profileActivityText {
    for (YMManagedDisplay *profile in self.displayProfiles) {
        if (!profile.starting) continue;
        if (profile.display.isCreated && !profile.topologyVerified)
            return [NSString stringWithFormat:@"%@ 核验中…", profile.friendlyName];
        return [NSString stringWithFormat:@"%@ 启动中…", profile.friendlyName];
    }
    if (self.topologyRecoverySnapshot) return @"显示排列待恢复，请先使用恢复入口。";
    if (self.profileStartRejectionText.length) return self.profileStartRejectionText;
    return @"";
}
- (void)create:(id)sender {
    (void)sender;
    [self createSelectedProfilePersistingOnSuccess:YES];
}
- (void)createSelectedProfilePersistingOnSuccess:(BOOL)persistOnSuccess {
    if (self.previewMode || self.updateWorkspaceBusy || self.topologyRecoverySnapshot || self.virtualDisplay.isCreated || !self.selectedProfile
        || self.displayOperationInProgress || self.appOperationInProgress || self.armed || self.preparing
        || self.restoring || self.layoutChangedForTrial || self.recoveryRequested) return;
    YMManagedDisplay *profile = self.selectedProfile;
    profile.topologyVerified = NO;
    profile.starting = YES;
    profile.startFailureText = nil;
    self.displayOperationInProgress = YES;
    [self updateInventory];
    NSError *error = nil;
    YMDisplayTopologySnapshot *before = [self.displayTopology captureSnapshotWithError:&error];
    if (!before) {
        profile.starting = NO;
        profile.startFailureText = @"无法读取显示配置，请重试。";
        self.pendingProfileRevealOrdinal = @(profile.ordinal);
        self.displayOperationInProgress = NO;
        [self reportTopologyError:error];
        [self updateInventory];
        return;
    }
    BOOL created = [profile.display createWithWidth:profile.width height:profile.height hiDPI:profile.hiDPI
                     name:[self titleForProfile:profile] error:&error];
    CGDirectDisplayID createdID = profile.display.displayID;
    NSUInteger width = profile.width, height = profile.height;
    BOOL hiDPI = profile.hiDPI;
    YMDisplayTopology *topology = self.displayTopology;
    void (^completeCreation)(BOOL, NSError *) = ^(BOOL configured, NSError *configurationError) {
        BOOL powerFailed = NO;
        if (configured) {
            [self powerAssertions:YES];
            configured = self.systemAssertion != kIOPMNullAssertionID && self.displayAssertion != kIOPMNullAssertionID;
            if (!configured) {
                powerFailed = YES;
                configurationError = [NSError errorWithDomain:YMDisplayTopologyErrorDomain code:50
                    userInfo:@{NSLocalizedDescriptionKey:@"保持唤醒请求失败，已取消创建工作屏。"}];
            }
        }
        if (!configured) {
            // Only this operation's frozen owned object is removed. The main
            // event loop stays available while WindowServer removes it.
            BOOL createFailed = !profile.display.isCreated && createdID == 0 && !powerFailed;
            NSString *stageFailure = powerFailed ? @"无法保持图形桌面唤醒，已取消启动。"
                : (createFailed ? @"无法创建虚拟屏，请确认当前系统支持该功能。"
                                : @"显示配置核验失败，已恢复原排列；可重试。");
            if (profile.display.isCreated) [profile.display destroy];
            [self recoverTopology:before removedID:createdID completion:^(BOOL recovered, NSError *recoveryError) {
                if (![self activeProfiles].count) [self powerAssertions:NO];
                profile.starting = NO;
                profile.startFailureText = recovered ? stageFailure : @"显示排列待恢复，请先使用恢复入口。";
                self.pendingProfileRevealOrdinal = @(profile.ordinal);
                self.displayOperationInProgress = NO;
                [self reportTopologyError:recovered ? configurationError : recoveryError];
                [self updateInventory];
            }];
            return;
        }
        profile.topologyVerified = YES;
        profile.starting = NO;
        profile.startFailureText = nil;
        if (persistOnSuccess) [self saveDisplayProfiles];
        self.displayOperationInProgress = NO;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%@ 已启动", [self titleForProfile:profile]];
        self.detailLabel.stringValue = @"扩展模式与原有显示配置已核对，可以移入应用。";
        [self updateInventory];
    };
    if (!created) { completeCreation(NO, error); return; }
    [self performTopologyOperation:^BOOL(NSError **operationError) {
        return [topology configureAndVerifyNewDisplay:createdID width:width height:height hiDPI:hiDPI baseline:before error:operationError];
    } completion:completeCreation];
}
- (BOOL)writeStateEnding:(BOOL)end {
    if (self.previewMode) return NO;
    if (!self.statePath.length) return NO;
    NSMutableArray *origins = [NSMutableArray array];
    for (NSDictionary *item in self.originalLayout) {
        [origins addObject:@{@"id":item[@"displayID"], @"x":item[@"x"], @"y":item[@"y"]}];
    }
    NSDictionary *state = @{@"parentPID":@(getpid()), @"heartbeat":@(NSDate.date.timeIntervalSince1970 - (self.recoveryRequested ? 20 : 0)),
        @"armed":@(self.armed || self.layoutChangedForTrial), @"targets":self.targets ?: @[], @"virtualID":@(self.virtualDisplay.displayID),
        @"originalMain":@(self.originalMain), @"origins":origins, @"end":@(end)};
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    return [data writeToFile:self.statePath options:NSDataWritingAtomic error:nil];
}
- (void)finishWatchdog {
    if (self.previewMode) return;
    [self writeStateEnding:YES];
    if (self.watchdog.running) [self.watchdog terminate];
    self.watchdog = nil;
    for (NSString *suffix in @[@"", @".ready", @".restored", @".error"])
        [NSFileManager.defaultManager removeItemAtPath:[self.statePath stringByAppendingString:suffix] error:nil];
}
- (BOOL)ensureWatchdog {
    if (self.previewMode) return NO;
    if (self.watchdog.running) return NO;
    [self finishWatchdog];
    self.statePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"Yomado-%@.json", NSUUID.UUID.UUIDString]];
    if (![self writeStateEnding:NO]) return NO;
    NSString *exe = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Contents/MacOS/YomadoWatchdog"];
    if (![NSFileManager.defaultManager isExecutableFileAtPath:exe]) return NO;
    self.watchdog = [[NSTask alloc] init];
    self.watchdog.executableURL = [NSURL fileURLWithPath:exe];
    self.watchdog.arguments = @[self.statePath, [NSString stringWithFormat:@"%d", getpid()]];
    self.watchdog.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    self.watchdog.standardError = NSFileHandle.fileHandleWithNullDevice;
    NSError *error = nil;
    return [self.watchdog launchAndReturnError:&error];
}
- (void)startTrial:(id)sender {
    if (self.previewMode) return;
    (void)sender;
    if (self.updateWorkspaceBusy || [self activeProfiles].count != 1 || self.displayOperationInProgress || self.appOperationInProgress || self.armed || self.preparing || self.restoring || self.recoveryRequested || self.layoutChangedForTrial
        || ![self canMoveIntoProfile:self.selectedProfile]) return;
    CGDirectDisplayID target = [self.physicalChoice.selectedItem.representedObject unsignedIntValue];
    if (!target || target == self.virtualDisplay.displayID || [VDVirtualDisplay isVirtualDisplay:target]) return;
    if (CGDisplayIsInMirrorSet(target)) {
        self.detailLabel.stringValue = @"请先解除该实体显示器的镜像，再进行关屏测试。";
        return;
    }
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"开始实验性 15 秒关屏测试？";
    alert.informativeText = @"试验会将虚拟屏设为主屏、改变显示排列，再关闭所选实体输出。macOS 或应用可能移动其他窗口，恢复不能保证窗口原位。请先保存工作，并确保能直接接触 Mac 和显示器。不确认将尝试自动恢复；恢复快捷键：⌃⌥⌘R。";
    [alert addButtonWithTitle:@"开始测试"];
    [alert addButtonWithTitle:@"取消"];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    // Recovery belongs to this explicit trial, never to display creation time.
    self.originalLayout = DisplaySnapshot();
    self.originalMain = CGMainDisplayID();
    self.targets = @[@(target)];
    self.preparing = YES;
    self.recoveryRequested = NO;
    NSUInteger generation = ++self.operationGeneration;
    self.statusLabel.stringValue = @"准备虚拟桌面与自动恢复…";
    if (![self ensureWatchdog]) {
        [self restore:nil];
        self.statusLabel.stringValue = @"没有关闭实体屏";
        self.detailLabel.stringValue = @"恢复进程或虚拟主屏准备失败，请重试。";
        [self updateInventory];
        return;
    }
    // Retain the snapshot even if completion fails: an attempted configuration
    // must be recovered before removal or another trial is allowed.
    self.layoutChangedForTrial = YES;
    if (![self writeStateEnding:NO] || ![self setVirtualMain:YES]) {
        [self restore:nil];
        return;
    }
    [self updateInventory];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (!self.preparing || generation != self.operationGeneration) return;
        NSString *ready = [self.statePath stringByAppendingString:@".ready"];
        if (!self.watchdog.running || ![NSFileManager.defaultManager fileExistsAtPath:ready]
            || !ADDisplayActive(self.virtualDisplay.displayID)
            || CGMainDisplayID() != self.virtualDisplay.displayID) {
            [self restore:nil];
            self.detailLabel.stringValue = @"虚拟主屏或独立恢复进程未就绪，实体屏保持开启。";
            return;
        }
        NSScreen *virtualScreen = nil;
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == self.virtualDisplay.displayID) virtualScreen = screen;
        if (virtualScreen) {
            NSRect frame = virtualScreen.visibleFrame;
            [self.window setFrameOrigin:NSMakePoint(frame.origin.x + 40, frame.origin.y + MAX(30, frame.size.height - 660))];
        }
        self.armed = YES;
        self.trialDeadline = NSDate.date.timeIntervalSince1970 + 15;
        if (![self writeStateEnding:NO]) { [self restore:nil]; return; }
        NSString *failure = nil;
        if (!ConfigureEnabled(self.targets, NO, &failure)) {
            [self restore:nil];
            self.detailLabel.stringValue = failure ?: @"实体屏关闭失败，已请求恢复。";
            return;
        }
        self.preparing = NO;
        self.keepButton.enabled = YES;
        self.detailLabel.stringValue = @"在虚拟桌面确认截图和点击正常后，点击「确认可操作，保持关屏」。未确认会自动恢复。";
        [self updateInventory];
    });
}
- (void)keepOff:(id)sender {
    if (self.previewMode) return;
    (void)sender;
    if (!self.armed || self.trialDeadline <= 0 || !ADDisplayActive(self.virtualDisplay.displayID)) return;
    for (NSNumber *ident in self.targets) {
        if (ADDisplayActive(ident.unsignedIntValue)) {
            self.detailLabel.stringValue = @"实体屏仍处于活动状态，无法确认关屏成功。";
            return;
        }
    }
    self.trialDeadline = 0;
    self.keepButton.enabled = NO;
    self.statusLabel.stringValue = @"虚拟桌面运行中 · 实体屏已断开输出";
    self.detailLabel.stringValue = @"请确认实体屏确实不发光。输出已断开，但软件无法测量显示器的实际功耗。\n恢复：⌃⌥⌘R，或菜单栏「恢复实体显示器」。";
    [self writeStateEnding:NO];
    [self updateInventory];
}
- (void)restore:(id)sender {
    if (self.previewMode) return;
    (void)sender;
    if (self.restoring) return;
    self.restoring = YES;
    ++self.operationGeneration;
    self.recoveryRequested = self.armed || self.layoutChangedForTrial;
    [self writeStateEnding:NO];
    self.preparing = NO;
    self.keepButton.enabled = NO;
    self.trialDeadline = 0;
    NSString *failure = nil;
    if (self.armed && !ConfigureEnabled(self.targets, YES, &failure)) {
        self.statusLabel.stringValue = @"实体屏恢复失败，虚拟屏继续保留";
        self.detailLabel.stringValue = failure ?: @"每秒重试恢复；独立恢复进程也已收到恢复信号。";
        self.restoring = NO;
        return;
    }
    if (self.armed) {
        BOOL allActive = YES;
        for (NSNumber *ident in self.targets) allActive &= ADDisplayActive(ident.unsignedIntValue) != 0;
        if (!allActive) {
            // Reconfiguration is asynchronous. Do not release the last usable desktop.
            self.statusLabel.stringValue = @"等待实体屏恢复…";
            self.restoring = NO;
            return;
        }
    }
    if (self.layoutChangedForTrial && ![self setVirtualMain:NO]) {
        self.statusLabel.stringValue = @"显示排列恢复失败，虚拟屏继续保留";
        self.detailLabel.stringValue = @"将继续尝试恢复本次试验前的排列。请检查实体屏连接。";
        self.restoring = NO;
        return;
    }
    self.layoutChangedForTrial = NO;
    self.armed = NO;
    self.recoveryRequested = NO;
    [self finishWatchdog];
    [self writeStateEnding:NO];
    self.statusLabel.stringValue = self.virtualDisplay.isCreated ? @"实体屏已恢复，虚拟屏仍保留" : @"尚未创建虚拟屏";
    self.detailLabel.stringValue = @"可继续使用虚拟屏，或从菜单栏停止并移除它。";
    self.restoring = NO;
    [self updateInventory];
    [self showWindow:nil];
}
- (void)tick:(NSTimer *)timer {
    if (self.previewMode) return;
    (void)timer;
    if (self.updateWorkspaceBusy || self.appOperationInProgress || self.displayOperationInProgress) return;
    NSError *windowError = nil;
    self.appOperationInProgress = YES;
    @try {
        [self.windowRecovery pollForRecovery:&windowError];
    } @finally {
        self.appOperationInProgress = NO;
    }
    [self updateInventory];
    if (![self writeStateEnding:NO] && self.armed) { [self restore:nil]; return; }
    NSString *restoredPath = [self.statePath stringByAppendingString:@".restored"];
    if ([NSFileManager.defaultManager fileExistsAtPath:restoredPath]) {
        [NSFileManager.defaultManager removeItemAtPath:restoredPath error:nil];
        [self restore:nil];
        self.detailLabel.stringValue = @"独立恢复进程已恢复实体屏。重新测试前请确认虚拟屏可用。";
    }
    if (self.recoveryRequested || (self.armed && (!self.watchdog.running || !ADDisplayActive(self.virtualDisplay.displayID)))) { [self restore:nil]; return; }
    if (self.armed && self.trialDeadline > 0) {
        NSInteger remaining = (NSInteger)ceil(self.trialDeadline - NSDate.date.timeIntervalSince1970);
        if (remaining <= 0) { [self restore:nil]; return; }
        self.statusLabel.stringValue = [NSString stringWithFormat:@"实体屏关屏测试 · %ld 秒后自动恢复", (long)remaining];
    }
}
- (void)systemWillSleep:(NSNotification *)notification { (void)notification; [self restore:nil]; }
- (BOOL)restoreApplicationsForDisplayID:(CGDirectDisplayID)displayID {
    if (self.appOperationInProgress) return NO;
    self.appOperationInProgress = YES;
    BOOL restored = NO;
    @try {
    [self updateInventory];
    // World-changing steps first (WeChat restore / control-panel move). Their
    // CG signature or TTL impact must settle before the ready gate that
    // authorizes restoreDisplayID. Do not restore/move inside the wait.
    BOOL ownsPendingWeChat = self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay && self.wechatDisplayID == displayID;
    if (ownsPendingWeChat) {
        [self.windowRecovery refreshWithVirtualDisplayID:displayID
                                       displaySnapshot:[self controllerDisplaySnapshot]];
        NSError *error = nil;
        if (![self.windowRecovery restoreWeChat:&error]) {
            [self reportApplicationError:error fallback:@"微信尚未返回实体屏；保留这个虚拟屏。"];
            return NO;
        }
    }
    if ([self.window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == displayID) {
        NSScreen *physicalScreen = nil;
        for (NSScreen *screen in NSScreen.screens) {
            CGDirectDisplayID candidate = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
            if (![VDVirtualDisplay isVirtualDisplay:candidate] && ADDisplayActive(candidate)) {
                physicalScreen = screen;
                if (candidate == CGMainDisplayID()) break;
            }
        }
        if (!physicalScreen) {
            self.detailLabel.stringValue = @"控制面板仍在该虚拟屏中，请先连接实体显示器。";
            return NO;
        }
        NSRect frame = self.window.frame, visible = physicalScreen.visibleFrame;
        frame.size.width = MIN(frame.size.width, visible.size.width);
        frame.size.height = MIN(frame.size.height, visible.size.height);
        frame.origin = NSMakePoint(NSMidX(visible) - frame.size.width / 2, NSMidY(visible) - frame.size.height / 2);
        [self.window setFrame:frame display:YES];
        [self updateInventory];
    }
    BOOL inventoryReady = WaitUntil(^BOOL{
        [self updateInventory];
          return [self.appWorkspace inventoryReadyForClosingDisplayID:displayID];
    }, 1.5);
    if (!inventoryReady) {
        [self reportApplicationError:nil fallback:@"窗口清单尚未核对完成，已保留这个虚拟屏。请稍后重试关闭。"];
        return NO;
    }
    NSError *error = nil;
    if (![self.appWorkspace restoreDisplayID:displayID error:&error]) {
        [self reportApplicationError:error fallback:@"有应用窗口未能返回实体屏；保留这个虚拟屏。"];
        return NO;
    }
    // AX confirms placement before WindowServer's visible-window list catches
    // up. Wait only for inventory convergence, never repeat a window move.
    BOOL emptied = WaitUntil(^BOOL{
        [self updateInventory];
        return ![self.appWorkspace needsRestoreForDisplayID:displayID];
    }, 1.5);
      if (!emptied) {
        [self reportApplicationError:nil fallback:@"仍有应用窗口或窗口清单尚未更新，已保留这个虚拟屏。请稍后重试关闭。"];
        return NO;
      }
      restored = YES;
      return YES;
      } @finally {
          if (!restored) [self.appWorkspace cancelUnmovableWindowAllowances];
        self.appOperationInProgress = NO;
        [self updateInventory];
    }

}
- (void)stop:(id)sender {
    (void)sender;
    if (self.previewMode) return;
    if (self.updateWorkspaceBusy || self.displayOperationInProgress || self.appOperationInProgress) {
        [self logQuitStep:@"close skipped: another operation is running"]; return;
    }
    if (self.topologyRecoverySnapshot) { [self logQuitStep:@"close retries display recovery"]; [self retryTopologyRecovery:nil]; return; }
    if (self.armed || self.preparing || self.layoutChangedForTrial) [self restore:nil];
    if (self.armed || self.preparing || self.restoring || self.layoutChangedForTrial || self.recoveryRequested) {
        [self logQuitStep:@"close skipped: screen-off trial still restoring"]; return;
    }
    VDVirtualDisplay *closing = self.virtualDisplay;
    if (!closing.isCreated) { [self logQuitStep:@"close skipped: selected screen is not running"]; return; }
    if (![self confirmUnmovableWindowsOnDisplayIDs:@[@(closing.displayID)]]) return;
    if (![self restoreApplicationsForDisplayID:closing.displayID]) {
        [self logQuitStep:@"close stopped: windows did not return to the physical screen"]; return;
    }
    BOOL physicalActive = NO;
    for (NSDictionary *item in DisplaySnapshot()) {
        CGDirectDisplayID ident = [item[@"displayID"] unsignedIntValue];
        if (ADDisplayActive(ident) && ![VDVirtualDisplay isVirtualDisplay:ident]) physicalActive = YES;
    }
    BOOL mainReady = physicalActive;
    if (mainReady && CGMainDisplayID() == closing.displayID) {
        // A manually chosen virtual main display needs a physical fallback.
        self.originalLayout = DisplaySnapshot();
        self.originalMain = 0;
        mainReady = [self setVirtualMain:NO];
    }
      if (!mainReady) {
          [self.appWorkspace cancelUnmovableWindowAllowances];
        self.statusLabel.stringValue = @"保留虚拟屏：尚无可用的实体主屏";
        self.detailLabel.stringValue = @"请先打开或重新连接实体显示器，再关闭或退出。";
        [self logQuitStep:@"close stopped: no physical main display"];
        return;
    }
    self.displayOperationInProgress = YES;
    NSError *topologyError = nil;
    YMDisplayTopologySnapshot *before = [self.displayTopology captureSnapshotWithError:&topologyError];
    CGDirectDisplayID removedID = closing.displayID;
    YMDisplayTopologySnapshot *survivors = [before snapshotByExcludingDisplayID:removedID];
      if (!survivors) {
          [self.appWorkspace cancelUnmovableWindowAllowances];
        self.displayOperationInProgress = NO;
        [self reportTopologyError:topologyError];
        [self logQuitStep:@"close stopped: display arrangement snapshot failed"];
        return;
    }
    [self logQuitStep:[NSString stringWithFormat:@"closing screen %u", removedID]];
    [self finishWatchdog];
    self.selectedProfile.topologyVerified = NO;
    [closing destroy];
    [self recoverTopology:survivors removedID:removedID completion:^(BOOL recovered, NSError *recoveryError) {
        self.displayOperationInProgress = NO;
        if (![self activeProfiles].count) [self powerAssertions:NO];
        if (self.wechatDisplayID && ![self profileForDisplayID:self.wechatDisplayID]) self.wechatDisplayID = 0;
        if (!recovered) [self reportTopologyError:recoveryError];
        else {
            self.statusLabel.stringValue = @"所选虚拟屏已关闭";
            self.detailLabel.stringValue = @"其他工作屏继续运行。已关闭的屏幕保留名称，可再次启动。";
        }
        [self updateInventory];
        [self resumeTerminationAfterTopologyRecovery:recovered];
    }];
}
- (void)storeUpdatePanelState {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:NSStringFromRect(self.window.frame) forKey:@"UpdatePanelFrame"];
    [defaults setBool:self.window.visible forKey:@"UpdatePanelWasVisible"];
    [defaults synchronize];
}
- (void)quit:(id)sender {
    (void)sender;
    if (self.profileEditor || self.window.attachedSheet) return;
    [NSApp terminate:nil];
}
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (self.previewMode) return NSTerminateNow;
    (void)sender;
    if (self.automaticUpdater.installationPending) {
        NSError *error = nil;
        if (!self.automaticUpdater.installationAuthorized || ![self.updateRecovery commitPreparedRestart:&error]) {
            self.updateWorkspaceBusy = NO;
            [self.automaticUpdater installationWasDeferredWithError:error ?: [NSError errorWithDomain:YMAutomaticUpdaterErrorDomain code:104 userInfo:@{NSLocalizedDescriptionKey:@"窗口已变化，点击检查更新以重新保存位置后安装。"}]];
            [self updateInventory];
            [self refreshUpdateUI];
            return [self refuseTermination:@"update installation was deferred"];
        }
        [self storeUpdatePanelState];
        [self writeStateEnding:YES];
        // The short-lived restart journal owns exact restoration. Do not run
        // ordinary quit's return-all-to-physical-display workflow here.
        return NSTerminateNow;
    }
    if (self.updateWorkspaceBusy || self.displayOperationInProgress || self.appOperationInProgress)
        return [self refuseTermination:@"another operation is running"];
    if (self.topologyRecoverySnapshot) {
        self.terminationAfterTopologyRecovery = YES; [self retryTopologyRecovery:nil];
        return [self refuseTermination:@"display recovery is pending; retrying it first"];
    }
    if (self.armed || self.preparing || self.layoutChangedForTrial) [self restore:nil];
    if (self.armed || self.preparing || self.restoring || self.layoutChangedForTrial || self.recoveryRequested)
        return [self refuseTermination:@"screen-off trial still restoring"];
    NSArray<YMManagedDisplay *> *active = [self activeProfiles];
    [self logQuitStep:[NSString stringWithFormat:@"quit requested with %lu running screen(s)", (unsigned long)active.count]];
    NSMutableArray<NSNumber *> *activeIDs = [NSMutableArray array];
    for (YMManagedDisplay *profile in active) [activeIDs addObject:@(profile.display.displayID)];
    if (![self confirmUnmovableWindowsOnDisplayIDs:activeIDs])
        return [self refuseTermination:@"the user kept the screens because of windows that cannot return"];
    // Restore every workspace before removing any; a failure leaves the whole
    // virtual topology available for manual recovery.
    for (YMManagedDisplay *profile in active) {
        if (![self restoreApplicationsForDisplayID:profile.display.displayID]) {
            [self showWindow:nil];
            return [self refuseTermination:[NSString stringWithFormat:@"windows on screen %u did not return", profile.display.displayID]];
        }
    }
    if (active.count) {
        YMManagedDisplay *profile = active.firstObject;
        [self selectProfile:profile];
        self.terminationAfterTopologyRecovery = YES;
        [self stop:nil];
        // Successful asynchronous recovery resumes the quit sequence for the
        // remaining outputs. Failure leaves the app and recovery controls alive.
        if (!self.displayOperationInProgress) {
            self.terminationAfterTopologyRecovery = NO;
            if (profile.display.isCreated || self.topologyRecoverySnapshot) [self showWindow:nil];
            return [self refuseTermination:@"the first screen could not be closed"];
        }
        // Not a refusal: removal is asynchronous and quit resumes afterwards.
        return NSTerminateCancel;
    }
    if (self.windowRecovery.needsRestoreBeforeRemovingVirtualDisplay) {
        [self showWindow:nil];
        return [self refuseTermination:@"WeChat must return to the physical screen first"];
    }
    [self writeStateEnding:YES];
    return NSTerminateNow;
}
- (void)applicationWillTerminate:(NSNotification *)notification {
    if (self.previewMode) return;
    (void)notification;
    [self.panelPresenter invalidate];
    [self.inputLeases stop];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.heartbeatTimer invalidate];
    if (self.hotkey) UnregisterEventHotKey(self.hotkey);
    if (self.keyHandler) RemoveEventHandler(self.keyHandler);
    [self powerAssertions:NO];
}
- (void)installPreviewProfilesForState:(NSString *)state {
    self.displayProfiles = [NSMutableArray array];
    if ([state isEqualToString:@"running"] || [state isEqualToString:@"multi"] || [state isEqualToString:@"trial"]) {
        YMManagedDisplay *codex = [self newProfileWithOrdinal:1 name:@"Codex" width:1920 height:1080 hiDPI:NO];
        YMPreviewFixtureDisplay *codexDisplay = [YMPreviewFixtureDisplay new];
        codexDisplay.fixtureID = 902;
        codexDisplay.live = YES;
        codex.display = codexDisplay;
        codex.topologyVerified = YES;
        [self.displayProfiles addObject:codex];
    }
    if ([state isEqualToString:@"multi"]) {
        YMManagedDisplay *grok = [self newProfileWithOrdinal:2 name:@"GrokBot" width:1920 height:1080 hiDPI:YES];
        YMPreviewFixtureDisplay *grokDisplay = [YMPreviewFixtureDisplay new];
        grokDisplay.fixtureID = 903;
        grokDisplay.live = YES;
        grok.display = grokDisplay;
        grok.topologyVerified = YES;
        [self.displayProfiles addObject:grok];
        YMManagedDisplay *extra = [self newProfileWithOrdinal:3 name:@"Codex · Blender" width:2560 height:1440 hiDPI:NO];
        YMPreviewFixtureDisplay *stoppedDisplay = [YMPreviewFixtureDisplay new];
        stoppedDisplay.fixtureID = 904;
        stoppedDisplay.live = NO;
        extra.display = stoppedDisplay;
        [self.displayProfiles addObject:extra];
    }
}
@end

static int SelfTest(NSString *directory, BOOL hiDPI) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    NSArray *before = DisplaySnapshot();
    CGDirectDisplayID originalMain = CGMainDisplayID();
    VDVirtualDisplay *display = [[VDVirtualDisplay alloc] initWithSerialNumber:hiDPI ? 0x41445402 : 0x41445401];
    NSError *error = nil;
    if (![display createWithWidth:1920 height:1080 hiDPI:hiDPI name:@"Yomado Test" error:&error]) {
        fprintf(stderr, "%s\n", error.localizedDescription.UTF8String); return 1;
    }
    CGDirectDisplayID ident = display.displayID;
    BOOL active = WaitUntil(^BOOL{ return ADDisplayActive(ident) != 0; }, 5);
    CGRect bounds = CGDisplayBounds(ident);
    __block NSScreen *virtualScreen = nil;
    BOOL screenFound = WaitUntil(^BOOL{
        for (NSScreen *screen in NSScreen.screens)
            if ([screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == ident) virtualScreen = screen;
        return virtualScreen != nil;
    }, 5);
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(ident);
    size_t pixelsWide = mode ? CGDisplayModeGetPixelWidth(mode) : 0;
    size_t pixelsHigh = mode ? CGDisplayModeGetPixelHeight(mode) : 0;
    if (mode) CGDisplayModeRelease(mode);
    CGFloat scale = virtualScreen.backingScaleFactor;
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 240)
        styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    window.title = @"Yomado 验证窗口";
    ADTestView *view = [[ADTestView alloc] initWithFrame:NSMakeRect(0, 0, 500, 240)];
    window.contentView = view;
    if (virtualScreen) [window setFrameOrigin:NSMakePoint(virtualScreen.frame.origin.x + 50, virtualScreen.frame.origin.y + 50)];
    [window orderFront:nil];
    BOOL windowOnVirtual = WaitUntil(^BOOL{ return [window.screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == ident; }, 3);
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    NSData *first = [view PNGData];
    view.frameNumber = 1;
    view.needsDisplay = YES;
    NSData *second = [view PNGData];
    BOOL directoryWritten = [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL firstWritten = [first writeToFile:[directory stringByAppendingPathComponent:@"frame-0.png"] atomically:YES];
    BOOL secondWritten = [second writeToFile:[directory stringByAppendingPathComponent:@"frame-1.png"] atomically:YES];
    // Exercise exactly the enable/disable API, but ONLY on our temporary virtual display.
    NSString *failure = nil;
    BOOL disabled = ConfigureEnabled(@[@(ident)], NO, &failure)
        && WaitUntil(^BOOL{ return ADDisplayActive(ident) == 0; }, 4);
    BOOL reenabled = ConfigureEnabled(@[@(ident)], YES, &failure)
        && WaitUntil(^BOOL{ return ADDisplayActive(ident) != 0; }, 4);
    NSArray *during = DisplaySnapshot();
    [window orderOut:nil];
    [window close];
    [display destroy];
    BOOL removed = WaitUntil(^BOOL{ return ADDisplayOnline(ident) == 0; }, 5);
    CGDisplayConfigRef layout = NULL;
    BOOL layoutRestored = CGBeginDisplayConfiguration(&layout) == kCGErrorSuccess;
    if (layoutRestored) {
        for (NSDictionary *item in before) {
            CGError err = CGConfigureDisplayOrigin(layout, [item[@"displayID"] unsignedIntValue], [item[@"x"] intValue], [item[@"y"] intValue]);
            if (err != kCGErrorSuccess) layoutRestored = NO;
        }
        if (layoutRestored) layoutRestored = CGCompleteDisplayConfiguration(layout, kCGConfigureForAppOnly) == kCGErrorSuccess;
        else CGCancelDisplayConfiguration(layout);
    }
    BOOL settled = WaitUntil(^BOOL{
        for (NSDictionary *item in before) {
            CGRect expected = CGRectMake([item[@"x"] doubleValue], [item[@"y"] doubleValue], [item[@"logicalWidth"] doubleValue], [item[@"logicalHeight"] doubleValue]);
            if (!CGRectEqualToRect(expected, CGDisplayBounds([item[@"displayID"] unsignedIntValue]))) return NO;
        }
        return YES;
    }, 3);
    NSArray *after = DisplaySnapshot();
    BOOL physicalTopologyRestored = layoutRestored && settled && before.count == after.count;
    for (NSDictionary *item in before) {
        CGDirectDisplayID prior = [item[@"displayID"] unsignedIntValue];
        CGRect expected = CGRectMake([item[@"x"] doubleValue], [item[@"y"] doubleValue], [item[@"logicalWidth"] doubleValue], [item[@"logicalHeight"] doubleValue]);
        physicalTopologyRestored &= ADDisplayActive(prior) && CGRectEqualToRect(expected, CGDisplayBounds(prior));
    }
    BOOL pass = active && screenFound && windowOnVirtual && physicalTopologyRestored
        && bounds.size.width == 1920 && bounds.size.height == 1080
        && pixelsWide == 1920 * (hiDPI ? 2 : 1) && pixelsHigh == 1080 * (hiDPI ? 2 : 1)
        && scale == (hiDPI ? 2 : 1) && directoryWritten && firstWritten && secondWritten
        && first.length > 0 && second.length > 0 && ![first isEqualToData:second]
        && disabled && reenabled && removed && CGMainDisplayID() == originalMain && before.count == after.count;
    NSDictionary *receipt = @{@"pass":@(pass), @"hiDPI":@(hiDPI), @"virtualID":@(ident),
        @"virtualActive":@(active), @"screenFound":@(screenFound), @"windowOnVirtual":@(windowOnVirtual),
        @"physicalTopologyRestored":@(physicalTopologyRestored), @"pixelWidth":@(pixelsWide), @"pixelHeight":@(pixelsHigh),
        @"backingScale":@(scale), @"framesExported":@(directoryWritten && firstWritten && secondWritten), @"logicalWidth":@(bounds.size.width), @"logicalHeight":@(bounds.size.height),
        @"ownViewFramesDiffer":@(![first isEqualToData:second]), @"virtualDisableVerified":@(disabled),
        @"virtualEnableVerified":@(reenabled), @"virtualRemoved":@(removed),
        @"physicalDisplaysNeverDisabled":@YES, @"mainDisplayRestored":@(CGMainDisplayID() == originalMain),
        @"before":before, @"during":during, @"after":after,
        @"scope":@"Own AppKit view only; not screen capture of MD/Blender; no monitor power measurement.",
        @"error":failure ?: @""};
    NSString *json = JSONText(receipt);
    BOOL receiptWritten = [json writeToFile:[directory stringByAppendingPathComponent:@"receipt.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    printf("%s\n", json.UTF8String);
    return pass && receiptWritten ? 0 : 2;
}

// Exercise independent recovery against only an owned temporary virtual display.
// The existing main physical display stays active throughout this check.
static int WatchdogTest(NSString *directory, NSString *helperPath) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    CGDirectDisplayID originalMain = CGMainDisplayID();
    NSArray *before = DisplaySnapshot();
    VDVirtualDisplay *display = [[VDVirtualDisplay alloc] initWithSerialNumber:0x41445701];
    NSError *error = nil;
    if (![display createWithWidth:1280 height:720 hiDPI:NO name:@"Yomado Recovery Test" error:&error]) return 1;
    CGDirectDisplayID target = display.displayID;
    BOOL created = WaitUntil(^BOOL{ return ADDisplayActive(target); }, 5);
    [NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@"watchdog-%@.json", NSUUID.UUID.UUIDString]];
    NSTask *fakeParent = [[NSTask alloc] init];
    fakeParent.executableURL = [NSURL fileURLWithPath:@"/bin/sleep"];
    fakeParent.arguments = @[@"30"];
    BOOL parentLaunched = [fakeParent launchAndReturnError:&error];
    NSDictionary *state = @{@"parentPID":@(fakeParent.processIdentifier), @"heartbeat":@(NSDate.date.timeIntervalSince1970),
        @"armed":@YES, @"end":@NO, @"targets":@[@(target)], @"virtualID":@(originalMain)};
    BOOL stateWritten = [[NSJSONSerialization dataWithJSONObject:state options:0 error:nil] writeToFile:path atomically:YES];
    NSTask *helper = [[NSTask alloc] init];
    helper.executableURL = [NSURL fileURLWithPath:helperPath];
    helper.arguments = @[path, [NSString stringWithFormat:@"%d", fakeParent.processIdentifier]];
    helper.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    helper.standardError = NSFileHandle.fileHandleWithNullDevice;
    BOOL helperLaunched = parentLaunched && stateWritten && [helper launchAndReturnError:&error];
    BOOL ready = helperLaunched && WaitUntil(^BOOL{ return [NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingString:@".ready"]]; }, 4);
    BOOL disabled = ready && ConfigureEnabled(@[@(target)], NO, nil)
        && WaitUntil(^BOOL{ return !ADDisplayActive(target); }, 4);
    if (fakeParent.running) [fakeParent terminate];
    BOOL restored = disabled && WaitUntil(^BOOL{
        return [NSFileManager.defaultManager fileExistsAtPath:[path stringByAppendingString:@".restored"]] && ADDisplayActive(target);
    }, 8);
    BOOL helperExited = helperLaunched && WaitUntil(^BOOL{ return !helper.running; }, 2);
    if (helper.running) [helper terminate];
    if (fakeParent.running) [fakeParent terminate];
    if (!ADDisplayActive(target)) ConfigureEnabled(@[@(target)], YES, nil);
    [display destroy];
    BOOL removed = WaitUntil(^BOOL{ return !ADDisplayOnline(target); }, 5);
    CGDisplayConfigRef layout = NULL;
    BOOL layoutRestored = CGBeginDisplayConfiguration(&layout) == kCGErrorSuccess;
    if (layoutRestored) {
        for (NSDictionary *item in before) {
            CGError err = CGConfigureDisplayOrigin(layout, [item[@"displayID"] unsignedIntValue], [item[@"x"] intValue], [item[@"y"] intValue]);
            if (err != kCGErrorSuccess) layoutRestored = NO;
        }
        if (layoutRestored) layoutRestored = CGCompleteDisplayConfiguration(layout, kCGConfigureForAppOnly) == kCGErrorSuccess;
        else CGCancelDisplayConfiguration(layout);
    }
    WaitUntil(^BOOL{
        for (NSDictionary *item in before) {
            CGRect expected = CGRectMake([item[@"x"] doubleValue], [item[@"y"] doubleValue], [item[@"logicalWidth"] doubleValue], [item[@"logicalHeight"] doubleValue]);
            if (!CGRectEqualToRect(expected, CGDisplayBounds([item[@"displayID"] unsignedIntValue]))) return NO;
        }
        return YES;
    }, 3);
    BOOL physicalRestored = layoutRestored && CGMainDisplayID() == originalMain;
    for (NSDictionary *item in before) {
        CGDirectDisplayID ident = [item[@"displayID"] unsignedIntValue];
        CGRect expected = CGRectMake([item[@"x"] doubleValue], [item[@"y"] doubleValue], [item[@"logicalWidth"] doubleValue], [item[@"logicalHeight"] doubleValue]);
        physicalRestored &= ADDisplayActive(ident) && CGRectEqualToRect(expected, CGDisplayBounds(ident));
    }
    BOOL pass = created && ready && disabled && restored && helperExited && removed && physicalRestored;
    NSDictionary *receipt = @{@"pass":@(pass), @"helperReady":@(ready), @"ownedVirtualDisabled":@(disabled),
        @"parentExitRecovery":@(restored), @"helperExited":@(helperExited), @"virtualRemoved":@(removed),
        @"physicalTopologyRestored":@(physicalRestored), @"physicalDisplaysNeverDisabled":@YES,
        @"scope":@"Killed a disposable child process; recovery target was only an owned temporary virtual display."};
    NSString *json = JSONText(receipt);
    BOOL written = [json writeToFile:[directory stringByAppendingPathComponent:@"receipt.json"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    printf("%s\n", json.UTF8String);
    for (NSString *suffix in @[@"", @".ready", @".restored", @".error"])
        [NSFileManager.defaultManager removeItemAtPath:[path stringByAppendingString:suffix] error:nil];
    return pass && written ? 0 : 2;
}

// Synthetic fixtures only. This route deliberately never installs ADController as
// the NSApplication delegate, starts a timer/menu/hotkey/watchdog, constructs a
// VDVirtualDisplay, calls live display enumeration, or activates/orders a window.
static NSArray<NSDictionary *> *UIPreviewSnapshot(BOOL created, BOOL trial, BOOL multi) {
    NSMutableArray *displays = [NSMutableArray array];
    [displays addObject:@{@"displayID":@900, @"name":@"Studio Display 1", @"x":trial ? @1920 : @0, @"y":@0,
        @"logicalWidth":@2560, @"logicalHeight":@1440, @"isMain":@(!trial), @"isVirtual":@NO, @"isActive":@(!trial), @"isOnline":@YES}];
    [displays addObject:@{@"displayID":@901, @"name":@"Studio Display 2", @"x":trial ? @4480 : @2560, @"y":@0,
        @"logicalWidth":@2560, @"logicalHeight":@1440, @"isMain":@NO, @"isVirtual":@NO, @"isActive":@YES, @"isOnline":@YES}];
    if (created) [displays addObject:@{@"displayID":@902, @"name":@"虚拟屏 1 · Codex", @"x":trial ? @0 : @5120, @"y":@0,
        @"logicalWidth":@1920, @"logicalHeight":@1080, @"isMain":@(trial), @"isVirtual":@YES, @"isActive":@YES, @"isOnline":@YES}];
    if (multi) [displays addObject:@{@"displayID":@903, @"name":@"虚拟屏 2 · GrokBot", @"x":@7040, @"y":@0,
        @"logicalWidth":@1920, @"logicalHeight":@1080, @"isMain":@NO, @"isVirtual":@YES, @"isActive":@YES, @"isOnline":@YES}];
    return displays;
}

static int PreviewUI(NSString *path, NSString *state, BOOL dark) {
    if (![@[@"empty", @"running", @"multi", @"trial"] containsObject:state]) {
        fprintf(stderr, "Preview state must be empty, running, multi, or trial.\n");
        return 64;
    }
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    NSAppearance *appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    NSApp.appearance = appearance;
    ADController *controller = [[ADController alloc] init];
    controller.previewMode = YES;
    controller.previewState = state;
    controller.previewSnapshot = UIPreviewSnapshot(![state isEqualToString:@"empty"], [state isEqualToString:@"trial"], [state isEqualToString:@"multi"]);
    [controller installPreviewProfilesForState:state];
    [controller buildWindow];
    controller.window.appearance = appearance;
    [controller updateInventory];
    NSView *content = controller.window.contentView;
    [content layoutSubtreeIfNeeded];
    [controller.window setContentSize:NSMakeSize(1000, 620)];
    [content layoutSubtreeIfNeeded];
    // Native controls may settle their internal layers on a later run-loop turn.
    // Only this hidden fixture window exists in the preview process.
    for (NSUInteger pass = 0; pass < 3; pass++) {
        [content displayIfNeeded];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        [content layoutSubtreeIfNeeded];
    }
    NSBitmapImageRep *bitmap = [content bitmapImageRepForCachingDisplayInRect:content.bounds];
    if (!bitmap) { fprintf(stderr, "Could not allocate UI preview bitmap.\n"); return 1; }
    [content cacheDisplayInRect:content.bounds toBitmapImageRep:bitmap];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    NSError *error = nil;
    if (!png || ![png writeToFile:path options:NSDataWritingAtomic error:&error]) {
        fprintf(stderr, "Could not write UI preview (%s, %ld).\n", (error.domain ?: @"render").UTF8String, (long)error.code);
        return 1;
    }
    printf("%s\n", JSONText(@{@"renderedFrom":@"synthetic-ui-fixtures", @"state":state,
        @"appearance":dark ? @"dark" : @"light", @"pixelsWide":@(bitmap.pixelsWide), @"pixelsHigh":@(bitmap.pixelsHigh)}).UTF8String);
    [controller.window close];
    return 0;
}

// MARK: - Display command line (`Yomado --display list|start|open|close`)
// Lets an agent prepare its own named work screen without driving the panel.
// Off by default: enable with `defaults write dev.chekusu.yomado YMDisplayCommandsEnabled -bool true`.
// Requests travel on the same local distributed-notification bus as --input and
// reuse the panel's own create/start/open/close paths, including topology checks
// and window recovery on close.
static NSString *const YMDisplayCommandRequestName = @"dev.chekusu.yomado.display.request";
static NSString *const YMDisplayCommandResponseName = @"dev.chekusu.yomado.display.response";
static NSString *const YMDisplayCommandObject = @"dev.chekusu.yomado";
static NSString *const YMDisplayCommandsEnabledKey = @"YMDisplayCommandsEnabled";
static const NSTimeInterval YMDisplayCommandSeconds = 45;

@implementation ADController (YMDisplayCommands)
- (void)startDisplayCommands {
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(displayCommandReceived:)
        name:YMDisplayCommandRequestName object:YMDisplayCommandObject
        suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}
- (void)displayCommandRespond:(NSString *)requestID status:(NSString *)status extra:(NSDictionary *)extra {
    NSMutableDictionary *info = [extra ?: @{} mutableCopy];
    info[@"requestID"] = requestID;
    info[@"status"] = status;
    [NSDistributedNotificationCenter.defaultCenter postNotificationName:YMDisplayCommandResponseName
        object:YMDisplayCommandObject userInfo:info options:NSDistributedNotificationDeliverImmediately];
}
- (NSDictionary *)displayCommandInfoForProfile:(YMManagedDisplay *)profile {
    NSMutableDictionary *info = [@{@"name":profile.friendlyName ?: @"", @"ordinal":@(profile.ordinal),
        @"width":@(profile.width), @"height":@(profile.height), @"hiDPI":@(profile.hiDPI),
        @"running":@(profile.display.isCreated && profile.topologyVerified), @"starting":@(profile.starting)} mutableCopy];
    if (profile.startFailureText.length) info[@"failure"] = profile.startFailureText;
    if (profile.display.isCreated) {
        CGDirectDisplayID ident = profile.display.displayID;
        info[@"displayID"] = @(ident);
        NSDictionary *overrideBounds = nil;
        if (self.inventorySnapshotProvider) {
            for (NSDictionary *item in self.inventorySnapshotProvider()) {
                if ([item[@"displayID"] unsignedIntValue] == ident) {
                    overrideBounds = YMWorkspaceGeometry(item[@"bounds"]) ?: YMWorkspaceGeometry(@{
                        @"x": item[@"x"] ?: @0, @"y": item[@"y"] ?: @0,
                        @"width": item[@"logicalWidth"] ?: @(profile.width),
                        @"height": item[@"logicalHeight"] ?: @(profile.height)
                    });
                    break;
                }
            }
        }
        if (overrideBounds) {
            info[@"bounds"] = overrideBounds;
        } else {
            CGRect bounds = CGDisplayBounds(ident);
            info[@"bounds"] = @{@"x":@(bounds.origin.x), @"y":@(bounds.origin.y), @"width":@(bounds.size.width), @"height":@(bounds.size.height)};
        }
    }
    return info;
}
- (YMManagedDisplay *)displayCommandProfileNamed:(NSString *)name {
    for (YMManagedDisplay *profile in self.displayProfiles)
        if ([profile.friendlyName isEqualToString:name]) return profile;
    return nil;
}
- (void)displayCommandReceived:(NSNotification *)note {
    NSDictionary *info = [note.userInfo isKindOfClass:NSDictionary.class] ? note.userInfo : @{};
    NSString *requestID = [info[@"requestID"] isKindOfClass:NSString.class] ? info[@"requestID"] : nil;
    if (requestID.length == 0 || requestID.length > 64) return;
    BOOL enabled = self.displayProfilesPreferenceStore
        ? [self.displayProfilesPreferenceStore[YMDisplayCommandsEnabledKey] boolValue]
        : [NSUserDefaults.standardUserDefaults boolForKey:YMDisplayCommandsEnabledKey];
    if (!enabled) {
        [self displayCommandRespond:requestID status:@"disabled"
            extra:@{@"message":@"Display commands are off. Enable with: defaults write dev.chekusu.yomado YMDisplayCommandsEnabled -bool true"}];
        return;
    }
    NSString *action = [info[@"action"] isKindOfClass:NSString.class] ? info[@"action"] : @"";
    NSString *name = [info[@"name"] isKindOfClass:NSString.class] ? info[@"name"] : @"";
    if ([action isEqualToString:@"list"]) {
        NSMutableArray *displays = [NSMutableArray array];
        for (YMManagedDisplay *profile in self.displayProfiles) [displays addObject:[self displayCommandInfoForProfile:profile]];
        [self.appWorkspace refreshInventory];
        [self displayCommandList:displays requestID:requestID deadline:[NSDate dateWithTimeIntervalSinceNow:1.5]];
        return;
    }
    if (name.length == 0 || name.length > 64) {
        [self displayCommandRespond:requestID status:@"failed" extra:@{@"message":@"--name is required (1-64 characters)."}];
        return;
    }
    YMManagedDisplay *profile = [self displayCommandProfileNamed:name];
    if ([action isEqualToString:@"start"]) {
        if (profile.display.isCreated && profile.topologyVerified) {
            [self displayCommandRespond:requestID status:@"running" extra:@{@"display":[self displayCommandInfoForProfile:profile]}];
            return;
        }
        if (![self profileActionsAvailableForEditor:nil]) {
            [self displayCommandRespond:requestID status:@"busy" extra:@{@"message":@"Another display or window operation is in progress."}];
            return;
        }
        if (!profile) {
            NSUInteger width = [info[@"width"] unsignedIntegerValue] == 2560 ? 2560 : 1920;
            BOOL hiDPI = info[@"hiDPI"] ? [info[@"hiDPI"] boolValue] : YES;
            NSUInteger next = 1;
            for (YMManagedDisplay *existing in self.displayProfiles) next = MAX(next, existing.ordinal + 1);
            profile = [self newProfileWithOrdinal:next name:name width:width height:width == 2560 ? 1440 : 1080 hiDPI:hiDPI];
            [self.displayProfiles addObject:profile];
            [self saveDisplayProfiles];
        }
        profile.startFailureText = nil;
        [self selectProfile:profile];
        if (self.selectedProfile == profile) [self createSelectedProfilePersistingOnSuccess:NO];
        [self displayCommandAwait:profile requestID:requestID running:YES deadline:[NSDate dateWithTimeIntervalSinceNow:YMDisplayCommandSeconds - 5]];
        return;
    }
    if ([action isEqualToString:@"close"]) {
        if (!profile || !profile.display.isCreated) {
            [self displayCommandRespond:requestID status:@"closed" extra:@{@"message":@"Display is not running."}];
            return;
        }
        if (![self canPerformScreenMenuActionForProfile:profile]) {
            [self displayCommandRespond:requestID status:@"busy" extra:@{@"message":@"Another display or window operation is in progress."}];
            return;
        }
        [self selectProfile:profile];
        if (self.selectedProfile != profile) {
            [self displayCommandRespond:requestID status:@"busy" extra:@{@"message":@"Could not select the display."}];
            return;
        }
        [self displayCommandClose:profile requestID:requestID deadline:[NSDate dateWithTimeIntervalSinceNow:YMDisplayCommandSeconds - 5]];
        return;
    }
    if ([action isEqualToString:@"open"]) {
        NSString *appSpec = [info[@"app"] isKindOfClass:NSString.class]
            ? [info[@"app"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
        if (appSpec.length == 0 || appSpec.length > 1024) {
            [self displayCommandRespond:requestID status:@"failed"
                extra:@{@"message":@"--app is required (bundle identifier, app name, or .app path)."}];
            return;
        }
        if (!profile || !profile.display.isCreated) {
            [self displayCommandRespond:requestID status:@"failed"
                extra:@{@"message":@"Display is not running. Start it first with --display start."}];
            return;
        }
        if (self.updateWorkspaceBusy || self.armed || self.preparing || self.restoring ||
            self.displayOperationInProgress || self.appOperationInProgress) {
            [self displayCommandRespond:requestID status:@"busy"
                extra:@{@"message":@"Another display or window operation is in progress."}];
            return;
        }
        if (![self canMoveIntoProfile:profile]) {
            [self displayCommandRespond:requestID status:@"failed"
                extra:@{@"message":@"Display topology is not verified; restore display layout first."}];
            return;
        }
        NSURL *appURL = [self resolveApplicationURLForSpec:appSpec];
        if (!appURL) {
            [self displayCommandRespond:requestID status:@"failed"
                extra:@{@"message":[NSString stringWithFormat:@"Application not found: %@", appSpec]}];
            return;
        }
        __weak ADController *weakSelf = self;
        [self openApplicationAtURL:appURL
                   targetDisplayID:profile.display.displayID
                          headless:YES
                        completion:^(BOOL succeeded, YMWorkspaceOpenMode mode,
                                     NSUInteger placedWindows, NSString *bundleID,
                                     NSString *appName, NSError *error) {
            ADController *controller = weakSelf;
            if (!controller) return;
            if (!succeeded) {
                [controller displayCommandRespond:requestID status:@"failed"
                    extra:@{@"message":error.localizedDescription ?: @"Could not open application on display."}];
                return;
            }
            NSString *modeName = mode == YMWorkspaceOpenModeNewWindow ? @"new-window" : @"launched";
            [controller displayCommandRespond:requestID status:@"ok"
                extra:@{
                    @"display": [controller displayCommandInfoForProfile:profile],
                    @"app": @{
                        @"bundleIdentifier": bundleID ?: @"",
                        @"name": appName ?: @"",
                        @"mode": modeName,
                        @"placedWindows": @(placedWindows)
                    }
                }];
        }];
        return;
    }
    [self displayCommandRespond:requestID status:@"failed" extra:@{@"message":@"Unknown action. Use list, start, open or close."}];
}
// refreshInventory finishes asynchronously when the window set changed, so give
// it a moment to publish before reporting; "ready" may still be false after that,
// and agents poll list until it is true before closing.
- (void)displayCommandList:(NSArray *)displays requestID:(NSString *)requestID deadline:(NSDate *)deadline {
    if (!self.appWorkspace.inventoryReady && deadline.timeIntervalSinceNow > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self displayCommandList:displays requestID:requestID deadline:deadline];
        });
        return;
    }
    NSDictionary *inventory = @{@"ready":@(self.appWorkspace.inventoryReady),
        @"accessibilityTrusted":@(self.appWorkspace.accessibilityTrusted), @"status":self.appWorkspace.statusText ?: @""};
    [self displayCommandRespond:requestID status:@"ok" extra:@{@"displays":displays, @"inventory":inventory}];
}
// Window lists settle a moment after an agent closes its windows: wait for a
// verified inventory first. The close itself runs without dialogs; a refusal
// is detected as soon as stop: returns and reported in the reply right away.
- (void)displayCommandClose:(YMManagedDisplay *)profile requestID:(NSString *)requestID deadline:(NSDate *)deadline {
    if (self.selectedProfile != profile || self.virtualDisplay != profile.display) {
        [self displayCommandRespond:requestID status:@"busy" extra:@{@"message":@"The selected display changed while waiting to close."}];
        return;
    }
    [self.appWorkspace refreshInventory];
    BOOL ready = [self.appWorkspace inventoryReadyForClosingDisplayID:profile.display.displayID];
    if (!ready && deadline.timeIntervalSinceNow > 10) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self displayCommandClose:profile requestID:requestID deadline:deadline];
        });
        return;
    }
    // Some early returns in stop: leave detailLabel alone; clear it so a refusal
    // never reports an earlier operation's message.
    self.detailLabel.stringValue = @"";
    self.displayCommandHeadless = YES;
    @try { [self stop:nil]; } @finally { self.displayCommandHeadless = NO; }
    if (profile.display.isCreated && !self.displayOperationInProgress) {
        [self displayCommandRespond:requestID status:@"failed"
            extra:@{@"message":self.detailLabel.stringValue.length ? self.detailLabel.stringValue : @"Display was kept: another operation is in progress, or its windows could not be verified.",
                    @"inventoryReady":@(ready)}];
        return;
    }
    [self displayCommandAwait:profile requestID:requestID running:NO deadline:deadline];
}
- (void)displayCommandAwait:(YMManagedDisplay *)profile requestID:(NSString *)requestID running:(BOOL)wantRunning deadline:(NSDate *)deadline {
    BOOL running = profile.display.isCreated && profile.topologyVerified;
    if (wantRunning && running) {
        [self displayCommandRespond:requestID status:@"running" extra:@{@"display":[self displayCommandInfoForProfile:profile]}];
        return;
    }
    if (!wantRunning && !profile.display.isCreated) {
        [self displayCommandRespond:requestID status:@"closed" extra:@{@"display":[self displayCommandInfoForProfile:profile]}];
        return;
    }
    if (wantRunning && !profile.starting && !self.displayOperationInProgress && profile.startFailureText.length) {
        [self displayCommandRespond:requestID status:@"failed" extra:@{@"message":profile.startFailureText}];
        return;
    }
    if (deadline.timeIntervalSinceNow <= 0) {
        [self displayCommandRespond:requestID status:@"failed"
            extra:@{@"message":wantRunning ? @"Display did not start in time." : @"Display did not close; windows may still need to return. Use the panel."}];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self displayCommandAwait:profile requestID:requestID running:wantRunning deadline:deadline];
    });
}
@end

static int YMDisplayCommandUsage(void) {
    fprintf(stderr, "Usage: Yomado --display list\n"
                    "       Yomado --display start --name <name> [--width 1920|2560] [--hidpi 1|0]\n"
                    "       Yomado --display open --name <name> --app <bundle-id-or-app>\n"
                    "       Yomado --display close --name <name>\n");
    return 64;
}

static int YMDisplayCommand(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 3) return YMDisplayCommandUsage();
        NSString *action = [NSString stringWithUTF8String:argv[2]];
        if (![@[@"list", @"start", @"open", @"close"] containsObject:action]) return YMDisplayCommandUsage();
        NSMutableDictionary *message = [@{@"action":action} mutableCopy];
        for (int index = 3; index < argc; index += 2) {
            if (index + 1 >= argc) return YMDisplayCommandUsage();
            NSString *key = [NSString stringWithUTF8String:argv[index]];
            NSString *value = [NSString stringWithUTF8String:argv[index + 1]];
            if ([key isEqualToString:@"--name"]) message[@"name"] = value;
            else if ([key isEqualToString:@"--app"]) message[@"app"] = value;
            else if ([key isEqualToString:@"--width"]) message[@"width"] = @(value.integerValue);
            else if ([key isEqualToString:@"--hidpi"]) message[@"hiDPI"] = @(value.boolValue);
            else return YMDisplayCommandUsage();
        }
        if (![action isEqualToString:@"list"] && ![message[@"name"] length]) return YMDisplayCommandUsage();
        if ([action isEqualToString:@"open"] && ![message[@"app"] length]) return YMDisplayCommandUsage();
        NSString *requestID = NSUUID.UUID.UUIDString.lowercaseString;
        message[@"requestID"] = requestID;
        __block NSDictionary *reply = nil;
        id token = [NSDistributedNotificationCenter.defaultCenter addObserverForName:YMDisplayCommandResponseName
            object:YMDisplayCommandObject queue:nil usingBlock:^(NSNotification *note) {
                if ([note.userInfo[@"requestID"] isEqual:requestID]) reply = note.userInfo;
            }];
        [NSDistributedNotificationCenter.defaultCenter postNotificationName:YMDisplayCommandRequestName
            object:YMDisplayCommandObject userInfo:message options:NSDistributedNotificationDeliverImmediately];
        NSDate *start = NSDate.date;
        while (!reply && -start.timeIntervalSinceNow < YMDisplayCommandSeconds) {
            @autoreleasepool { [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]]; }
            if (!reply && -start.timeIntervalSinceNow > 3 && ![NSRunningApplication runningApplicationsWithBundleIdentifier:@"dev.chekusu.yomado"].count) break;
        }
        [NSDistributedNotificationCenter.defaultCenter removeObserver:token];
        NSMutableDictionary *result = reply ? [reply mutableCopy] : [@{@"status":@"not-running"} mutableCopy];
        [result removeObjectForKey:@"requestID"];
        NSData *data = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingSortedKeys error:nil];
        printf("%s\n", [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
        NSString *status = result[@"status"];
        if ([@[@"ok", @"running", @"closed"] containsObject:status]) return 0;
        return [status isEqualToString:@"not-running"] ? 3 : 2;
    }
}


int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--preview-ui") == 0) {
            if (argc < 3 || argc > 5 || (argc == 5 && strcmp(argv[4], "light") != 0 && strcmp(argv[4], "dark") != 0)) {
                fprintf(stderr, "Usage: Yomado --preview-ui <png-path> [empty|running|multi|trial] [light|dark]\n");
                return 64;
            }
            return PreviewUI([NSString stringWithUTF8String:argv[2]],
                argc > 3 ? [NSString stringWithUTF8String:argv[3]] : @"running", argc > 4 && strcmp(argv[4], "dark") == 0);
        }
        if (argc > 1 && strcmp(argv[1], "--diagnose") == 0) {
            BOOL includeIdentifiers = argc == 3 && strcmp(argv[2], "--include-device-identifiers") == 0;
            if (argc > 2 && !includeIdentifiers) {
                fprintf(stderr, "Usage: Yomado --diagnose [--include-device-identifiers]\n");
                return 64;
            }
            printf("%s\n", JSONTextWithIdentifiers(@{@"virtualDisplayAPI":@([VDVirtualDisplay isAPIAvailable]),
                @"physicalDisplaySwitchAPI":@(EnableAPI() != NULL), @"displays":DisplaySnapshot()}, includeIdentifiers).UTF8String);
            return 0;
        }
        if (argc > 1 && strcmp(argv[1], "--input") == 0) return YMInputLeaseCommand(argc, argv);
        if (argc > 1 && strcmp(argv[1], "--display") == 0) return YMDisplayCommand(argc, argv);
        if (argc > 2 && strcmp(argv[1], "--self-test") == 0)
            return SelfTest([NSString stringWithUTF8String:argv[2]], argc > 3 && strcmp(argv[3], "hidpi") == 0);
        if (argc > 3 && strcmp(argv[1], "--watchdog-test") == 0)
            return WatchdogTest([NSString stringWithUTF8String:argv[2]], [NSString stringWithUTF8String:argv[3]]);
        [NSApplication sharedApplication];
        // The interactive app needs a regular identity for independent Stage
        // Manager grouping. Keep LSUIElement for the noninteractive modes above;
        // panel open/close then manages Dock presence for the normal app.
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        ADController *controller = [[ADController alloc] init];
        NSApp.delegate = controller;
        [NSApp run];
        return 0;
    }
}
