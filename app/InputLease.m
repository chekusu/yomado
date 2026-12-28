#import "InputLease.h"

static NSDistributedNotificationCenter *YMLeaseBus(void) { return NSDistributedNotificationCenter.defaultCenter; }

static void YMLeasePost(NSString *name, NSDictionary *info) {
    [YMLeaseBus() postNotificationName:name object:YMInputLeaseObject userInfo:info
                               options:NSDistributedNotificationDeliverImmediately];
}

// Request and lease identifiers travel between processes; accept only short
// UUID-like tokens.
static NSString *YMLeaseIdentifier(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = value;
    if (!text.length || text.length > 64) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"];
    return [text rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound ? text : nil;
}

static NSTextField *YMLeaseLabel(NSString *text, CGFloat size, NSFontWeight weight, CGFloat width) {
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.preferredMaxLayoutWidth = width;
    label.selectable = NO;
    return label;
}

// The prompt and notice never become active, so their buttons must act on the
// first click instead of spending it on bringing the panel forward.
@interface YMLeaseButton : NSButton
@end
@implementation YMLeaseButton
- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }
@end

static NSScreen *YMLeasePrimaryScreen(void) {
    // The first screen holds the menu bar; yomado keeps a physical display main.
    return NSScreen.screens.firstObject ?: NSScreen.mainScreen;
}

@interface YMInputLeaseCenter ()
@property(nonatomic, readwrite, nullable) NSString *activeLeaseID;
@property(nonatomic, nullable) NSPanel *prompt;
@property(nonatomic, copy, nullable) NSString *promptRequestID;
@property(nonatomic, copy, nullable) NSString *promptAgent;
@property(nonatomic) NSTimeInterval promptSeconds;
@property(nonatomic, nullable) NSDate *promptDeadline;
@property(nonatomic, nullable) NSTextField *promptCountdown;
@property(nonatomic, nullable) NSTimer *promptTimer;
@property(nonatomic, nullable) NSPanel *indicator;
@property(nonatomic, nullable) NSTextField *indicatorDetail;
@property(nonatomic, nullable) NSTimer *leaseTimer;
@property(nonatomic, nullable) NSDate *expiry;
@property(nonatomic, copy, nullable) NSString *leaseAgent;
@property(nonatomic, nullable) NSRunningApplication *previousApplication;
@property(nonatomic) CGPoint previousCursor;
@property(nonatomic) BOOL hasPreviousCursor;
@property(nonatomic) NSMutableDictionary<NSString *, NSString *> *endedLeases;
@property(nonatomic) BOOL started;
@property(nonatomic, copy) NSArray<NSValue *> *physicalRects;
@property(nonatomic) NSRect mainPhysicalRect;
@property(nonatomic, copy) NSArray<NSValue *> *ownedVirtualRects;
@property(nonatomic) NSPoint lastPhysicalCursor;
@property(nonatomic) BOOL hasLastPhysicalCursor;
@property(nonatomic) NSTimeInterval lastSyntheticVirtualTime;
@property(nonatomic) NSTimeInterval syntheticButtonDownSince;
@property(nonatomic) BOOL syntheticButtonDown;
@property(nonatomic, nullable) id globalPointerMonitor;
@property(nonatomic, nullable) id localPointerMonitor;
@property(nonatomic, nullable) NSTimer *pointerGuardTimer;
- (CGEventRef)handlePointerCGEvent:(CGEventRef)event type:(CGEventType)type fromTap:(BOOL)fromTap;
@end

static CGEventRef YMPointerGuardTapCallback(CGEventTapProxy proxy, CGEventType type,
                                            CGEventRef event, void *userInfo) {
    (void)proxy;
    YMInputLeaseCenter *center = (__bridge YMInputLeaseCenter *)userInfo;
    return center ? [center handlePointerCGEvent:event type:type fromTap:YES] : event;
}

@implementation YMInputLeaseCenter {
    CFMachPortRef _pointerEventTap;
    CFRunLoopSourceRef _pointerEventTapSource;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _pointerGuardEnabled = YES;
        _physicalRects = @[];
        _ownedVirtualRects = @[];
    }
    return self;
}

- (void)dealloc {
    [self teardownPointerGuardMonitors];
}

- (void)start {
    if (self.started) return;
    self.started = YES;
    self.endedLeases = [NSMutableDictionary dictionary];
    for (NSString *name in @[YMInputLeaseRequestName, YMInputLeaseReleaseName, YMInputLeaseStatusName])
        [YMLeaseBus() addObserver:self selector:@selector(received:) name:name object:YMInputLeaseObject
               suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screensChanged:)
        name:NSApplicationDidChangeScreenParametersNotification object:nil];
}

- (void)stop {
    if (!self.started) return;
    [self teardownPointerGuardMonitors];
    if (self.prompt) [self finishPromptGranted:NO status:@"denied"];
    [self endActiveLeaseWithReason:@"quit"];
    [YMLeaseBus() removeObserver:self];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    self.started = NO;
}

- (void)respond:(NSString *)requestID status:(NSString *)status extra:(NSDictionary *)extra {
    NSMutableDictionary *info = [extra mutableCopy];
    info[@"requestID"] = requestID;
    info[@"status"] = status;
    YMLeasePost(YMInputLeaseResponseName, info);
}

- (void)received:(NSNotification *)note {
    NSDictionary *info = [note.userInfo isKindOfClass:NSDictionary.class] ? note.userInfo : @{};
    NSString *requestID = YMLeaseIdentifier(info[@"requestID"]);
    if (!requestID) return;
    if ([note.name isEqualToString:YMInputLeaseRequestName]) [self handleRequest:info requestID:requestID];
    else if ([note.name isEqualToString:YMInputLeaseReleaseName]) [self handleRelease:info requestID:requestID];
    else if ([note.name isEqualToString:YMInputLeaseStatusName]) [self handleStatus:info requestID:requestID];
}

- (void)handleRequest:(NSDictionary *)info requestID:(NSString *)requestID {
    if (self.activeLeaseID || self.prompt) {
        [self respond:requestID status:@"busy" extra:@{@"message":@"另一个 Agent 正在使用或申请鼠标键盘。"}];
        return;
    }
    NSString *agent = YMInputLeaseDisplayText(info[@"agent"], YMInputLeaseAgentLength, @"未命名 Agent");
    NSString *reason = YMInputLeaseDisplayText(info[@"reason"], YMInputLeaseReasonLength, @"未说明原因");
    NSTimeInterval seconds = YMInputLeaseClampSeconds(info[@"seconds"]);
    [self respond:requestID status:@"pending" extra:@{@"decisionSeconds":@(YMInputLeaseDecisionSeconds)}];
    [self showPromptForRequest:requestID agent:agent reason:reason seconds:seconds];
}

- (void)handleRelease:(NSDictionary *)info requestID:(NSString *)requestID {
    NSString *leaseID = YMLeaseIdentifier(info[@"leaseID"]);
    if (leaseID && [leaseID isEqualToString:self.activeLeaseID]) {
        [self endActiveLeaseWithReason:@"released"];
        [self respond:requestID status:@"released" extra:@{@"leaseID":leaseID}];
    } else if (leaseID && self.endedLeases[leaseID]) {
        [self respond:requestID status:@"ended" extra:@{@"leaseID":leaseID, @"reason":self.endedLeases[leaseID]}];
    } else {
        [self respond:requestID status:@"unknown" extra:@{}];
    }
}

- (void)handleStatus:(NSDictionary *)info requestID:(NSString *)requestID {
    NSString *leaseID = YMLeaseIdentifier(info[@"leaseID"]);
    if (!leaseID) {
        [self respond:requestID status:(self.activeLeaseID || self.prompt) ? @"busy" : @"idle" extra:@{}];
    } else if ([leaseID isEqualToString:self.activeLeaseID]) {
        [self respond:requestID status:@"active" extra:@{@"leaseID":leaseID,
            @"remainingSeconds":@(MAX(round(self.expiry.timeIntervalSinceNow), 0))}];
    } else if (self.endedLeases[leaseID]) {
        [self respond:requestID status:@"ended" extra:@{@"leaseID":leaseID, @"reason":self.endedLeases[leaseID]}];
    } else {
        [self respond:requestID status:@"unknown" extra:@{}];
    }
}

#pragma mark - Prompt

- (void)showPromptForRequest:(NSString *)requestID agent:(NSString *)agent reason:(NSString *)reason
                     seconds:(NSTimeInterval)seconds {
    const CGFloat width = 400;
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, width + 40, 200)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.title = @"yomado";
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;

    NSStackView *stack = [NSStackView stackViewWithViews:@[]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [stack addArrangedSubview:YMLeaseLabel([NSString stringWithFormat:@"「%@」请求使用你的鼠标键盘", agent],
                                           15, NSFontWeightSemibold, width)];
    [stack addArrangedSubview:YMLeaseLabel([NSString stringWithFormat:@"原因：%@", reason], 13, NSFontWeightRegular, width)];
    NSTextField *note = YMLeaseLabel([NSString stringWithFormat:
        @"允许后最长 %@。期间屏幕右上角会一直显示提示，你可以随时停止。Agent 操作时请先不要动鼠标键盘。",
        YMInputLeaseRemainingText(seconds)], 12, NSFontWeightRegular, width);
    note.textColor = NSColor.secondaryLabelColor;
    [stack addArrangedSubview:note];
    NSTextField *countdown = YMLeaseLabel(@"", 11, NSFontWeightRegular, width);
    countdown.textColor = NSColor.secondaryLabelColor;
    [stack addArrangedSubview:countdown];

    NSButton *deny = [YMLeaseButton buttonWithTitle:@"拒绝" target:self action:@selector(denyPrompt:)];
    deny.keyEquivalent = @"\e";
    NSButton *allow = [YMLeaseButton buttonWithTitle:@"允许" target:self action:@selector(allowPrompt:)];
    allow.bezelColor = NSColor.controlAccentColor;
    NSStackView *buttons = [NSStackView stackViewWithViews:@[deny, allow]];
    buttons.spacing = 8;
    NSStackView *row = [NSStackView stackViewWithViews:@[[[NSView alloc] init], buttons]];
    row.distribution = NSStackViewDistributionFill;
    [stack addArrangedSubview:row];
    [row.widthAnchor constraintEqualToConstant:width].active = YES;

    NSView *content = [[NSView alloc] init];
    [content addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:18],
        [stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-18],
    ]];
    panel.contentView = content;
    [content layoutSubtreeIfNeeded];
    [panel setContentSize:NSMakeSize(width + 40, stack.fittingSize.height + 36)];

    NSRect visible = YMLeasePrimaryScreen().visibleFrame;
    NSSize size = panel.frame.size;
    [panel setFrameOrigin:NSMakePoint(NSMidX(visible) - size.width / 2,
                                      NSMaxY(visible) - size.height - visible.size.height * 0.18)];

    // Remember where the person left off before the prompt appeared: clicking
    // it can bring yomado forward. A lease that finishes normally hands back
    // the same front app and pointer position.
    self.previousApplication = NSWorkspace.sharedWorkspace.frontmostApplication;
    CGEventRef probe = CGEventCreate(NULL);
    self.hasPreviousCursor = probe != NULL;
    if (probe) { self.previousCursor = CGEventGetLocation(probe); CFRelease(probe); }

    self.prompt = panel;
    self.promptRequestID = requestID;
    self.promptAgent = agent;
    self.promptSeconds = seconds;
    self.promptDeadline = [NSDate dateWithTimeIntervalSinceNow:YMInputLeaseDecisionSeconds];
    self.promptCountdown = countdown;
    [self promptTick:nil];
    self.promptTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(promptTick:)
                                                      userInfo:nil repeats:YES];
    [panel orderFrontRegardless];
    [NSApp requestUserAttention:NSInformationalRequest];
}

- (void)promptTick:(NSTimer *)timer {
    (void)timer;
    NSTimeInterval remaining = self.promptDeadline.timeIntervalSinceNow;
    if (remaining <= 0) { [self finishPromptGranted:NO status:@"timeout"]; return; }
    self.promptCountdown.stringValue = [NSString stringWithFormat:@"%ld 秒内不回应将自动拒绝。", (long)ceil(remaining)];
}

- (void)allowPrompt:(id)sender { (void)sender; [self finishPromptGranted:YES status:@"granted"]; }
- (void)denyPrompt:(id)sender { (void)sender; [self finishPromptGranted:NO status:@"denied"]; }

- (void)finishPromptGranted:(BOOL)granted status:(NSString *)status {
    NSString *requestID = self.promptRequestID;
    if (!requestID) return;
    [self.promptTimer invalidate];
    self.promptTimer = nil;
    [self.prompt orderOut:nil];
    self.prompt = nil;
    self.promptRequestID = nil;
    self.promptCountdown = nil;
    if (!granted) {
        self.previousApplication = nil;
        self.hasPreviousCursor = NO;
        [self respond:requestID status:status extra:@{}];
        return;
    }

    NSString *leaseID = NSUUID.UUID.UUIDString.lowercaseString;
    self.activeLeaseID = leaseID;
    self.leaseAgent = self.promptAgent;
    self.expiry = [NSDate dateWithTimeIntervalSinceNow:self.promptSeconds];
    [self showIndicator];
    self.leaseTimer = [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(leaseTick:)
                                                     userInfo:nil repeats:YES];
    [self respond:requestID status:@"granted" extra:@{@"leaseID":leaseID, @"seconds":@(self.promptSeconds),
        @"expiresAt":@(self.expiry.timeIntervalSince1970)}];
}

#pragma mark - Indicator

- (void)showIndicator {
    const NSSize size = NSMakeSize(330, 64);
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    panel.level = NSStatusWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary |
        NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
    panel.hidesOnDeactivate = NO;
    panel.releasedWhenClosed = NO;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.hasShadow = YES;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];

    NSVisualEffectView *background = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
    background.material = NSVisualEffectMaterialHUDWindow;
    background.state = NSVisualEffectStateActive;
    background.wantsLayer = YES;
    background.layer.cornerRadius = 12;
    background.layer.masksToBounds = YES;

    NSImageView *icon = [NSImageView imageViewWithImage:
        [NSImage imageWithSystemSymbolName:@"cursorarrow.rays" accessibilityDescription:@"Agent 输入"] ?: [[NSImage alloc] init]];
    icon.contentTintColor = NSColor.systemOrangeColor;
    icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:20 weight:NSFontWeightSemibold];
    NSTextField *title = [NSTextField labelWithString:@"Agent 正在使用你的鼠标键盘"];
    title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    NSTextField *detail = [NSTextField labelWithString:@""];
    detail.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    detail.textColor = NSColor.secondaryLabelColor;
    detail.lineBreakMode = NSLineBreakByTruncatingTail;
    NSStackView *text = [NSStackView stackViewWithViews:@[title, detail]];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 2;
    [text setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                   forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSButton *stop = [YMLeaseButton buttonWithTitle:@"停止" target:self action:@selector(stopPressed:)];
    stop.toolTip = @"立即收回鼠标键盘，Agent 下次检查时会停下。";
    NSStackView *row = [NSStackView stackViewWithViews:@[icon, text, stop]];
    row.spacing = 10;
    row.edgeInsets = NSEdgeInsetsMake(0, 14, 0, 12);
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [background addSubview:row];
    [NSLayoutConstraint activateConstraints:@[
        [row.leadingAnchor constraintEqualToAnchor:background.leadingAnchor],
        [row.trailingAnchor constraintEqualToAnchor:background.trailingAnchor],
        [row.centerYAnchor constraintEqualToAnchor:background.centerYAnchor],
    ]];
    panel.contentView = background;

    self.indicator = panel;
    self.indicatorDetail = detail;
    [self positionIndicator];
    [self leaseTick:nil];
    [panel orderFrontRegardless];
}

- (void)positionIndicator {
    if (!self.indicator) return;
    [self.indicator setFrame:YMInputLeaseIndicatorFrame(YMLeasePrimaryScreen().visibleFrame,
                                                        self.indicator.frame.size, 12) display:YES];
}

- (void)screensChanged:(NSNotification *)note {
    (void)note;
    [self positionIndicator];
}

- (void)leaseTick:(NSTimer *)timer {
    (void)timer;
    if (!self.activeLeaseID) return;
    NSTimeInterval remaining = self.expiry.timeIntervalSinceNow;
    if (remaining <= 0) { [self endActiveLeaseWithReason:@"expired"]; return; }
    self.indicatorDetail.stringValue = [NSString stringWithFormat:@"%@ · 剩余 %@",
        self.leaseAgent ?: @"Agent", YMInputLeaseRemainingText(remaining)];
}

- (void)stopPressed:(id)sender {
    (void)sender;
    [self endActiveLeaseWithReason:@"stopped"];
}

- (void)endActiveLeaseWithReason:(NSString *)reason {
    NSString *leaseID = self.activeLeaseID;
    if (!leaseID) return;
    if (self.endedLeases.count >= 64) [self.endedLeases removeAllObjects];
    self.endedLeases[leaseID] = reason;
    [self.leaseTimer invalidate];
    self.leaseTimer = nil;
    [self.indicator orderOut:nil];
    self.indicator = nil;
    self.indicatorDetail = nil;
    self.activeLeaseID = nil;
    self.leaseAgent = nil;
    self.expiry = nil;
    // A person who pressed Stop is already at the controls; leave them be.
    if ([reason isEqualToString:@"released"] || [reason isEqualToString:@"expired"]) [self restorePreviousControls];
    self.previousApplication = nil;
    self.hasPreviousCursor = NO;
    YMLeasePost(YMInputLeaseEndedName, @{@"leaseID":leaseID, @"reason":reason});
}

- (void)restorePreviousControls {
    if (self.hasPreviousCursor) {
        [self warpCursorWithoutSuppression:NSMakePoint(self.previousCursor.x, self.previousCursor.y)];
    }
    NSRunningApplication *previous = self.previousApplication;
    if (previous && !previous.terminated && !previous.active) [previous activateWithOptions:0];
}

#pragma mark - Pointer guard

- (void)setPointerGuardEnabled:(BOOL)pointerGuardEnabled {
    if (_pointerGuardEnabled == pointerGuardEnabled) return;
    _pointerGuardEnabled = pointerGuardEnabled;
    if (!pointerGuardEnabled) [self teardownPointerGuardMonitors];
}

- (void)warpCursorWithoutSuppression:(NSPoint)destination {
    CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    if (source) {
        CGEventSourceSetLocalEventsSuppressionInterval(source, 0.0);
        CFRelease(source);
    }
    CGWarpMouseCursorPosition(CGPointMake(destination.x, destination.y));
    CGAssociateMouseAndMouseCursorPosition(true);
}

- (void)teardownPointerEventTap {
    if (_pointerEventTapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _pointerEventTapSource, kCFRunLoopCommonModes);
        CFRelease(_pointerEventTapSource);
        _pointerEventTapSource = NULL;
    }
    if (_pointerEventTap) {
        CFMachPortInvalidate(_pointerEventTap);
        CFRelease(_pointerEventTap);
        _pointerEventTap = NULL;
    }
}

- (void)removeFallbackPointerMonitors {
    if (self.globalPointerMonitor) {
        [NSEvent removeMonitor:self.globalPointerMonitor];
        self.globalPointerMonitor = nil;
    }
    if (self.localPointerMonitor) {
        [NSEvent removeMonitor:self.localPointerMonitor];
        self.localPointerMonitor = nil;
    }
}

- (void)teardownPointerGuardMonitors {
    [self teardownPointerEventTap];
    [self removeFallbackPointerMonitors];
    [self.pointerGuardTimer invalidate];
    self.pointerGuardTimer = nil;
    self.syntheticButtonDown = NO;
}

- (void)installPointerEventTapIfPossible {
    if (_pointerEventTap) return;
    CGEventMask mask =
        CGEventMaskBit(kCGEventMouseMoved) |
        CGEventMaskBit(kCGEventLeftMouseDragged) |
        CGEventMaskBit(kCGEventRightMouseDragged) |
        CGEventMaskBit(kCGEventOtherMouseDragged) |
        CGEventMaskBit(kCGEventLeftMouseDown) |
        CGEventMaskBit(kCGEventLeftMouseUp) |
        CGEventMaskBit(kCGEventRightMouseDown) |
        CGEventMaskBit(kCGEventRightMouseUp) |
        CGEventMaskBit(kCGEventOtherMouseDown) |
        CGEventMaskBit(kCGEventOtherMouseUp) |
        CGEventMaskBit(kCGEventScrollWheel);
    CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                                         kCGEventTapOptionDefault, mask,
                                         YMPointerGuardTapCallback, (__bridge void *)self);
    if (!tap) return;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    if (!source) {
        CFMachPortInvalidate(tap);
        CFRelease(tap);
        return;
    }
    _pointerEventTap = tap;
    _pointerEventTapSource = source;
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    [self removeFallbackPointerMonitors];
}

- (void)installFallbackPointerMonitorsIfNeeded {
    if (_pointerEventTap || self.globalPointerMonitor) return;
    NSEventMask mask = NSEventMaskMouseMoved |
        NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged | NSEventMaskOtherMouseDragged |
        NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
        NSEventMaskRightMouseDown | NSEventMaskRightMouseUp |
        NSEventMaskOtherMouseDown | NSEventMaskOtherMouseUp |
        NSEventMaskScrollWheel;
    __weak YMInputLeaseCenter *weakSelf = self;
    self.globalPointerMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:mask
                                                                       handler:^(NSEvent *event) {
        CGEventRef cg = event.CGEvent;
        if (cg) [weakSelf handlePointerCGEvent:cg type:CGEventGetType(cg) fromTap:NO];
    }];
    self.localPointerMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask
                                                                     handler:^NSEvent *(NSEvent *event) {
        CGEventRef cg = event.CGEvent;
        if (cg) [weakSelf handlePointerCGEvent:cg type:CGEventGetType(cg) fromTap:NO];
        return event;
    }];
}

- (void)updatePointerGuardWithDisplaySnapshot:(NSArray<NSDictionary *> *)snapshot
                       ownedVirtualDisplayIDs:(NSArray<NSNumber *> *)ownedIDs
                         accessibilityTrusted:(BOOL)accessibilityTrusted {
    NSSet<NSNumber *> *ownedSet = [NSSet setWithArray:ownedIDs ?: @[]];
    NSMutableArray<NSValue *> *physical = [NSMutableArray array];
    NSMutableArray<NSValue *> *ownedVirtual = [NSMutableArray array];
    NSRect mainRect = NSZeroRect;
    BOOL hasMain = NO;

    for (NSDictionary *item in snapshot) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        if (![item[@"isActive"] boolValue] || ![item[@"isOnline"] boolValue]) continue;
        NSDictionary *bounds = [item[@"bounds"] isKindOfClass:NSDictionary.class] ? item[@"bounds"] : nil;
        NSNumber *rx = bounds[@"x"] ?: item[@"x"];
        NSNumber *ry = bounds[@"y"] ?: item[@"y"];
        NSNumber *rw = bounds[@"width"] ?: item[@"logicalWidth"];
        NSNumber *rh = bounds[@"height"] ?: item[@"logicalHeight"];
        if (![rx isKindOfClass:NSNumber.class] || ![ry isKindOfClass:NSNumber.class] ||
            ![rw isKindOfClass:NSNumber.class] || ![rh isKindOfClass:NSNumber.class]) continue;
        NSRect rect = NSMakeRect(rx.doubleValue, ry.doubleValue, rw.doubleValue, rh.doubleValue);
        if (!YMPointerRectValid(rect)) continue;
        NSNumber *displayID = item[@"displayID"];
        if (displayID && [ownedSet containsObject:displayID]) {
            [ownedVirtual addObject:[NSValue valueWithRect:rect]];
        } else if (![item[@"isVirtual"] boolValue]) {
            [physical addObject:[NSValue valueWithRect:rect]];
            if (!hasMain || [item[@"isMain"] boolValue]) {
                mainRect = rect;
                hasMain = YES;
            }
        }
    }

    self.physicalRects = physical;
    self.mainPhysicalRect = mainRect;
    self.ownedVirtualRects = ownedVirtual;

    // Never fence the user's physical pointer away from virtual displays when
    // yomado lacks Accessibility permission to return windows on their behalf;
    // manual mouse dragging is otherwise the user's only recovery path.
    BOOL active = self.started && self.pointerGuardEnabled && accessibilityTrusted &&
        physical.count > 0 && ownedVirtual.count > 0;
    if (!active) {
        [self teardownPointerGuardMonitors];
        return;
    }

    if (!self.hasLastPhysicalCursor || !YMPointerPointInRects(self.lastPhysicalCursor, physical)) {
        CGEventRef probe = CGEventCreate(NULL);
        if (probe) {
            CGPoint p = CGEventGetLocation(probe);
            CFRelease(probe);
            NSPoint current = NSMakePoint(p.x, p.y);
            if (YMPointerPointInRects(current, physical)) {
                self.lastPhysicalCursor = current;
                self.hasLastPhysicalCursor = YES;
            }
        }
    }

    // Only attempt CGEventTap when Accessibility is already granted, so yomado
    // never triggers an unsolicited macOS permission dialog.
    if (accessibilityTrusted) [self installPointerEventTapIfPossible];
    else [self teardownPointerEventTap];
    [self installFallbackPointerMonitorsIfNeeded];

    if (!self.pointerGuardTimer) {
        self.pointerGuardTimer = [NSTimer scheduledTimerWithTimeInterval:0.20
                                                                  target:self
                                                                selector:@selector(pointerGuardTick:)
                                                                userInfo:nil
                                                                 repeats:YES];
    }
    [self returnStrandedVirtualCursorIfIdle];
}

- (CGEventRef)handlePointerCGEvent:(CGEventRef)event type:(CGEventType)type fromTap:(BOOL)fromTap {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (_pointerEventTap) CGEventTapEnable(_pointerEventTap, true);
        return event;
    }
    if (!event) return event;
    int64_t sourcePID = CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID);
    if (sourcePID == getpid()) return event;

    CGPoint cgLoc = CGEventGetLocation(event);
    NSPoint location = NSMakePoint(cgLoc.x, cgLoc.y);
    BOOL isHardware = (sourcePID == 0);

    if (YMPointerPointInRects(location, self.physicalRects)) {
        if (isHardware) {
            self.lastPhysicalCursor = location;
            self.hasLastPhysicalCursor = YES;
        }
        return event;
    }

    if (!self.pointerGuardEnabled || self.activeLeaseID != nil) return event;
    if (!YMPointerPointInRects(location, self.ownedVirtualRects)) return event;

    if (isHardware) {
        NSPoint destination = NSZeroPoint;
        if (YMPointerGuardResolveLocation(location, self.hasLastPhysicalCursor, self.lastPhysicalCursor,
                                          self.physicalRects, self.mainPhysicalRect,
                                          self.ownedVirtualRects, YES, &destination)) {
            if (fromTap) CGEventSetLocation(event, CGPointMake(destination.x, destination.y));
            [self warpCursorWithoutSuppression:destination];
            self.lastPhysicalCursor = destination;
            self.hasLastPhysicalCursor = YES;
        }
        return event;
    }

    // Synthetic event from an agent tool on an owned virtual display: let the
    // click/drag complete there, then return the cursor to the physical screen.
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    self.lastSyntheticVirtualTime = now;
    if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown) {
        self.syntheticButtonDown = YES;
        self.syntheticButtonDownSince = now;
    } else if (type == kCGEventLeftMouseUp || type == kCGEventRightMouseUp || type == kCGEventOtherMouseUp) {
        self.syntheticButtonDown = NO;
        __weak YMInputLeaseCenter *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf returnStrandedVirtualCursorIfIdle];
        });
    }
    return event;
}

- (void)pointerGuardTick:(NSTimer *)timer {
    (void)timer;
    [self returnStrandedVirtualCursorIfIdle];
}

- (void)returnStrandedVirtualCursorIfIdle {
    if (!self.started || !self.pointerGuardEnabled || self.activeLeaseID != nil) return;
    if (!self.physicalRects.count || !self.ownedVirtualRects.count) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (self.syntheticButtonDown && (now - self.syntheticButtonDownSince) < 3.0) return;
    self.syntheticButtonDown = NO;
    if (NSEvent.pressedMouseButtons != 0) return;
    if ((now - self.lastSyntheticVirtualTime) < 0.11) return;

    CGEventRef probe = CGEventCreate(NULL);
    if (!probe) return;
    CGPoint cgLive = CGEventGetLocation(probe);
    CFRelease(probe);
    NSPoint live = NSMakePoint(cgLive.x, cgLive.y);

    if (YMPointerPointInRects(live, self.physicalRects)) {
        self.lastPhysicalCursor = live;
        self.hasLastPhysicalCursor = YES;
        return;
    }

    NSPoint destination = NSZeroPoint;
    if (YMPointerGuardResolveLocation(live, self.hasLastPhysicalCursor, self.lastPhysicalCursor,
                                      self.physicalRects, self.mainPhysicalRect,
                                      self.ownedVirtualRects, NO, &destination)) {
        [self warpCursorWithoutSuppression:destination];
    }
}

@end

#pragma mark - Command-line client

static int YMLeaseUsage(void) {
    fprintf(stderr,
        "Usage: Yomado --input request --agent <name> --reason <text> [--seconds <10-600>]\n"
        "       Yomado --input status [--lease <id>]\n"
        "       Yomado --input release --lease <id>\n");
    return 64;
}

static NSDictionary *YMLeaseExchange(NSString *name, NSDictionary *info, NSTimeInterval acknowledge, NSTimeInterval total) {
    NSString *requestID = NSUUID.UUID.UUIDString.lowercaseString;
    __block NSDictionary *pending = nil, *final = nil;
    id token = [YMLeaseBus() addObserverForName:YMInputLeaseResponseName object:YMInputLeaseObject queue:nil
                                     usingBlock:^(NSNotification *note) {
        NSDictionary *reply = note.userInfo;
        if (![reply isKindOfClass:NSDictionary.class] || ![reply[@"requestID"] isEqual:requestID]) return;
        if ([reply[@"status"] isEqual:@"pending"]) pending = reply; else final = reply;
    }];
    NSMutableDictionary *message = [info mutableCopy];
    message[@"requestID"] = requestID;
    YMLeasePost(name, message);
    NSDate *start = NSDate.date;
    while (!final) {
        NSTimeInterval elapsed = -start.timeIntervalSinceNow;
        if ((!pending && elapsed > acknowledge) || elapsed > total) break;
        @autoreleasepool {
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
    }
    [YMLeaseBus() removeObserver:token];
    if (final) {
        NSMutableDictionary *result = [final mutableCopy];
        [result removeObjectForKey:@"requestID"];
        return result;
    }
    return pending ? @{@"status":@"timeout"} : nil;
}

int YMInputLeaseCommand(int argc, const char *_Nonnull argv[_Nonnull]) {
    @autoreleasepool {
        if (argc < 3) return YMLeaseUsage();
        NSString *action = [NSString stringWithUTF8String:argv[2]];
        NSMutableDictionary<NSString *, NSString *> *options = [NSMutableDictionary dictionary];
        for (int index = 3; index < argc; index += 2) {
            NSString *key = [NSString stringWithUTF8String:argv[index]];
            if (index + 1 >= argc || ![@[@"--agent", @"--reason", @"--seconds", @"--lease"] containsObject:key])
                return YMLeaseUsage();
            options[key] = [NSString stringWithUTF8String:argv[index + 1]];
        }

        NSDictionary *reply = nil;
        if ([action isEqualToString:@"request"]) {
            if (!options[@"--agent"] || !options[@"--reason"]) return YMLeaseUsage();
            NSMutableDictionary *info = [@{@"agent":options[@"--agent"], @"reason":options[@"--reason"]} mutableCopy];
            if (options[@"--seconds"]) info[@"seconds"] = @(options[@"--seconds"].doubleValue);
            reply = YMLeaseExchange(YMInputLeaseRequestName, info, 3, YMInputLeaseDecisionSeconds + 5);
        } else if ([action isEqualToString:@"status"]) {
            reply = YMLeaseExchange(YMInputLeaseStatusName,
                                    options[@"--lease"] ? @{@"leaseID":options[@"--lease"]} : @{}, 3, 3);
        } else if ([action isEqualToString:@"release"]) {
            if (!options[@"--lease"]) return YMLeaseUsage();
            reply = YMLeaseExchange(YMInputLeaseReleaseName, @{@"leaseID":options[@"--lease"]}, 3, 3);
        } else {
            return YMLeaseUsage();
        }

        if (!reply) reply = @{@"status":@"not-running", @"message":@"yomado is not running or did not answer."};
        NSData *json = [NSJSONSerialization dataWithJSONObject:reply options:NSJSONWritingSortedKeys error:nil];
        printf("%s\n", json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String : "{}");
        NSString *status = reply[@"status"];
        if ([@[@"granted", @"released", @"active", @"idle"] containsObject:status]) return 0;
        return [status isEqualToString:@"not-running"] ? 3 : 2;
    }
}
