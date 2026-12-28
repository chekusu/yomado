#ifndef YOMADO_APP_WORKSPACE_POLICY_H
#define YOMADO_APP_WORKSPACE_POLICY_H
#import <Foundation/Foundation.h>
#include <unistd.h>
#include <math.h>

// These pure functions accept sanitized geometry only and have no GUI access.
static inline NSDictionary *YMWorkspaceGeometry(id value) {
    if (![value isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *key in @[@"x", @"y", @"width", @"height"])
        if (![value[key] isKindOfClass:NSNumber.class] || !isfinite([value[key] doubleValue])) return nil;
    double x = [value[@"x"] doubleValue], y = [value[@"y"] doubleValue];
    double w = [value[@"width"] doubleValue], h = [value[@"height"] doubleValue];
    if (fabs(x) > 1000000 || fabs(y) > 1000000 || w < 1 || h < 1 || w > 100000 || h > 100000) return nil;
    return @{@"x": @(x), @"y": @(y), @"width": @(w), @"height": @(h)};
}
static inline BOOL YMWorkspaceUsableDisplay(id value) {
    return [value isKindOfClass:NSDictionary.class] && [value[@"displayID"] isKindOfClass:NSNumber.class] &&
        [value[@"displayID"] unsignedIntValue] > 0 && [value[@"isActive"] boolValue] &&
        [value[@"isOnline"] boolValue] && [value[@"isVirtual"] isKindOfClass:NSNumber.class] &&
        YMWorkspaceGeometry(value[@"bounds"]) != nil;
}
static inline double YMWorkspaceIntersection(NSDictionary *a, NSDictionary *b) {
    if (!YMWorkspaceGeometry(a) || !YMWorkspaceGeometry(b)) return 0;
    double left = fmax([a[@"x"] doubleValue], [b[@"x"] doubleValue]);
    double top = fmax([a[@"y"] doubleValue], [b[@"y"] doubleValue]);
    double right = fmin([a[@"x"] doubleValue] + [a[@"width"] doubleValue], [b[@"x"] doubleValue] + [b[@"width"] doubleValue]);
    double bottom = fmin([a[@"y"] doubleValue] + [a[@"height"] doubleValue], [b[@"y"] doubleValue] + [b[@"height"] doubleValue]);
    return fmax(0, right - left) * fmax(0, bottom - top);
}
// An update origin belongs only to the exact currently visible owned window.
// A closed/replaced ID or a manual physical return cannot pass an old origin to
// another window. Complete update inventory validation is a separate gate.
static inline NSDictionary *YMWorkspaceCheckpointWindow(pid_t pid, uint32_t windowID,
    NSArray<NSDictionary *> *inventory, NSArray<NSNumber *> *ownedIDs) {
    NSDictionary *found=nil;
    for (NSDictionary *window in inventory) {
        if ([window[@"pid"] intValue]!=pid || [window[@"windowID"] unsignedIntValue]!=windowID) continue;
        if (found) return nil;
        found=window;
    }
    return found && [ownedIDs containsObject:found[@"displayID"]] ? found : nil;
}
// One display owns each window: greatest intersecting area. Ties favor a
// physical display, then the smaller ID, independently of enumeration order.
// Thin edge overlaps therefore do not count a window on two displays.
static inline NSDictionary *YMWorkspaceDisplayForFrame(NSDictionary *frame, NSArray *displays) {
    if (!YMWorkspaceGeometry(frame)) return nil;
    NSDictionary *best = nil; double bestArea = 0;
    for (id display in displays) {
        if (!YMWorkspaceUsableDisplay(display)) continue;
        double area = YMWorkspaceIntersection(frame, display[@"bounds"]);
        BOOL tieWins = best && area == bestArea && area > 0 &&
            (([best[@"isVirtual"] boolValue] && ![display[@"isVirtual"] boolValue]) ||
             ([best[@"isVirtual"] boolValue] == [display[@"isVirtual"] boolValue] &&
              [display[@"displayID"] unsignedIntValue] < [best[@"displayID"] unsignedIntValue]));
        if (area > bestArea || tieWins) { best = display; bestArea = area; }
    }
    return best;
}
static inline BOOL YMWorkspaceVisibleOrdinaryGeometry(NSDictionary *frame, NSInteger layer, BOOL onScreen, double alpha) {
    return YMWorkspaceGeometry(frame) && layer == 0 && onScreen && isfinite(alpha) && alpha > 0 &&
        [frame[@"width"] doubleValue] >= 80 && [frame[@"height"] doubleValue] >= 64;
}
static inline BOOL YMWorkspaceSameFrame(NSDictionary *a, NSDictionary *b) {
    if (!YMWorkspaceGeometry(a) || !YMWorkspaceGeometry(b)) return NO;
    for (NSString *key in @[@"x", @"y", @"width", @"height"])
        if (fabs([a[key] doubleValue] - [b[key] doubleValue]) > 3) return NO;
    return YES;
}
static inline NSDictionary *YMWorkspacePhysicalDisplay(NSString *preferredUUID, NSArray *displays) {
    NSDictionary *first = nil, *main = nil;
    for (id display in displays) {
        if (!YMWorkspaceUsableDisplay(display) || [display[@"isVirtual"] boolValue]) continue;
        if (!first || [display[@"displayID"] unsignedIntValue] < [first[@"displayID"] unsignedIntValue]) first = display;
        if ([display[@"isMain"] boolValue]) main = display;
        if (preferredUUID.length && [display[@"displayUUID"] isEqual:preferredUUID]) return display;
    }
    return main ?: first;
}
// An origin stores only geometry relative to the physical display UUID.
static inline NSDictionary *YMWorkspaceOrigin(NSDictionary *frame, NSDictionary *display) {
    if (!YMWorkspaceGeometry(frame) || !YMWorkspaceUsableDisplay(display) || [display[@"isVirtual"] boolValue]) return nil;
    NSDictionary *bounds = display[@"bounds"];
    return @{@"displayUUID": [display[@"displayUUID"] isKindOfClass:NSString.class] ? display[@"displayUUID"] : @"",
        @"relative": @{@"x": @([frame[@"x"] doubleValue] - [bounds[@"x"] doubleValue]),
                       @"y": @([frame[@"y"] doubleValue] - [bounds[@"y"] doubleValue]),
                       @"width": frame[@"width"], @"height": frame[@"height"]}};
}
static inline NSDictionary *YMWorkspaceUsablePlacementBounds(NSDictionary *display) {
    NSDictionary *bounds = YMWorkspaceGeometry(display[@"bounds"]);
    NSDictionary *visible = YMWorkspaceGeometry(display[@"visibleBounds"]);
    if (!bounds) return nil;
    if (visible && YMWorkspaceIntersection(visible, bounds) >=
        [visible[@"width"] doubleValue] * [visible[@"height"] doubleValue] - 0.5) return visible;
    return @{@"x": bounds[@"x"], @"y": @([bounds[@"y"] doubleValue] + fmin(32, [bounds[@"height"] doubleValue] - 1)),
        @"width": bounds[@"width"], @"height": @(fmax(1, [bounds[@"height"] doubleValue] - 32))};
}
static inline NSDictionary *YMWorkspaceFrameOnDisplay(NSDictionary *size, NSDictionary *relative, NSDictionary *display) {
    if (!YMWorkspaceGeometry(size) || !YMWorkspaceUsableDisplay(display)) return nil;
    NSDictionary *bounds = display[@"bounds"], *available = YMWorkspaceUsablePlacementBounds(display);
    double left = [available[@"x"] doubleValue], top = [available[@"y"] doubleValue];
    double bw = [available[@"width"] doubleValue], bh = [available[@"height"] doubleValue];
    double w = fmin([size[@"width"] doubleValue], bw), h = fmin([size[@"height"] doubleValue], bh);
    BOOL remembered = YMWorkspaceGeometry(relative) != nil;
    double x = remembered ? [bounds[@"x"] doubleValue] + [relative[@"x"] doubleValue] : left + (bw - w) / 2;
    double y = remembered ? [bounds[@"y"] doubleValue] + [relative[@"y"] doubleValue] : top + (bh - h) / 2;
    x = fmin(fmax(x, left), left + bw - w); y = fmin(fmax(y, top), top + bh - h);
    return @{@"x": @(x), @"y": @(y), @"width": @(w), @"height": @(h)};
}
static inline BOOL YMWorkspaceFrameFits(NSDictionary *frame, NSDictionary *display) {
    if (!YMWorkspaceGeometry(frame) || !YMWorkspaceUsableDisplay(display)) return NO;
    NSDictionary *b = YMWorkspaceUsablePlacementBounds(display);
    return [frame[@"x"] doubleValue] >= [b[@"x"] doubleValue] - 2 &&
        [frame[@"y"] doubleValue] >= [b[@"y"] doubleValue] - 2 &&
        [frame[@"x"] doubleValue] + [frame[@"width"] doubleValue] <= [b[@"x"] doubleValue] + [b[@"width"] doubleValue] + 2 &&
        [frame[@"y"] doubleValue] + [frame[@"height"] doubleValue] <= [b[@"y"] doubleValue] + [b[@"height"] doubleValue] + 2;
}
// A requested destination is exact, never silently replaced with another
// physical display. A mismatched origin supplies size, but not old coordinates.
static inline BOOL YMWorkspaceOriginBelongsToDisplay(NSDictionary *origin, NSDictionary *display) {
    NSString *uuid = [origin[@"displayUUID"] isKindOfClass:NSString.class] ? origin[@"displayUUID"] : nil;
    return uuid.length && [display[@"displayUUID"] isEqual:uuid];
}
static inline NSDictionary *YMWorkspaceFrameForExplicitPhysicalReturn(NSDictionary *origin, NSDictionary *current, NSDictionary *target) {
    if (!YMWorkspaceUsableDisplay(target) || [target[@"isVirtual"] boolValue]) return nil;
    NSDictionary *remembered = YMWorkspaceGeometry(origin[@"relative"]);
    return YMWorkspaceFrameOnDisplay(remembered ?: current,
        YMWorkspaceOriginBelongsToDisplay(origin, target) ? remembered : nil, target);
}
static inline BOOL YMWorkspaceGenericMutationAllowed(NSString *bundleID) {
    return bundleID.length > 0 && ![bundleID isEqualToString:@"com.tencent.xinWeChat"] &&
        ![bundleID isEqualToString:@"dev.chekusu.yomado"];
}
static inline BOOL YMWorkspaceGenericRestoreAllowed(NSString *bundleID) {
    return bundleID.length > 0 && ![bundleID isEqualToString:@"dev.chekusu.yomado"];
}
// nil is an explicit whole-app drop, 0 is the physical card, and an actual
// display ID is an internal source card. A card drag never sweeps other cards.
static inline BOOL YMWorkspaceMatchesSource(NSDictionary *window, NSNumber *sourceFilter) {
    if (!sourceFilter) return YES;
    if (!sourceFilter.unsignedIntValue) return [window[@"isVirtual"] isKindOfClass:NSNumber.class] && ![window[@"isVirtual"] boolValue];
    return [window[@"displayID"] isKindOfClass:NSNumber.class] &&
        [window[@"displayID"] unsignedIntValue] == sourceFilter.unsignedIntValue;
}
// "「Marvelous Designer」1 个窗口、「文本编辑」3 个窗口": per-app counts of
// windows that will be left for macOS to relocate, merged by app name.
static inline NSString *YMWorkspaceUnmovableSummary(NSArray<NSDictionary *> *items) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *name = [item[@"appName"] isKindOfClass:NSString.class] && [item[@"appName"] length] ? item[@"appName"] : @"应用";
        NSUInteger count = [item[@"count"] isKindOfClass:NSNumber.class] ? [item[@"count"] unsignedIntegerValue] : 0;
        if (!count) continue;
        if (!counts[name]) [names addObject:name];
        counts[name] = @(counts[name].unsignedIntegerValue + count);
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *name in names)
        [parts addObject:[NSString stringWithFormat:@"「%@」%lu 个窗口", name, (unsigned long)counts[name].unsignedIntegerValue]];
    return [parts componentsJoinedByString:@"、"];
}
// AX movement can settle before CoreGraphics publishes the new window frame.
// An old physical CG frame alone must not retire a freshly captured origin.
// Confirm a manual physical return only when both independent observations
// agree; absent, stale or inaccessible geometry always preserves the record.
static inline BOOL YMWorkspacePhysicalReturnConfirmed(NSDictionary *cgFrame, NSDictionary *axFrame,
                                                      NSArray *displays, BOOL operationInProgress) {
    if (operationInProgress || !YMWorkspaceSameFrame(cgFrame, axFrame)) return NO;
    NSDictionary *cgDisplay = YMWorkspaceDisplayForFrame(cgFrame, displays);
    NSDictionary *axDisplay = YMWorkspaceDisplayForFrame(axFrame, displays);
    return cgDisplay && axDisplay && ![cgDisplay[@"isVirtual"] boolValue] && ![axDisplay[@"isVirtual"] boolValue] &&
        [cgDisplay[@"displayID"] isEqual:axDisplay[@"displayID"]];
}
// Exact five-field identity: valid integers/string, then full equality. No geometry join.
static inline BOOL YMWorkspaceIdentityInteger(id value, uint64_t minimum, uint64_t maximum) {
    if (![value isKindOfClass:NSNumber.class]) return NO;
    double number = [value doubleValue];
    return isfinite(number) && number >= minimum && number <= maximum && floor(number) == number;
}
static inline BOOL YMWorkspaceIdentityValid(NSDictionary *identity) {
    return [identity isKindOfClass:NSDictionary.class] && identity.count == 5 &&
        YMWorkspaceIdentityInteger(identity[@"pid"], 1, INT_MAX) &&
        YMWorkspaceIdentityInteger(identity[@"windowID"], 1, UINT32_MAX) &&
        YMWorkspaceIdentityInteger(identity[@"startSeconds"], 1, UINT64_C(9999999999)) &&
        YMWorkspaceIdentityInteger(identity[@"startMicroseconds"], 0, 999999) &&
        [identity[@"bundleID"] isKindOfClass:NSString.class] && [identity[@"bundleID"] length] > 0 &&
        [identity[@"bundleID"] length] <= 255;
}
static inline BOOL YMWorkspaceSameWindowIdentity(NSDictionary *a, NSDictionary *b) {
    return YMWorkspaceIdentityValid(a) && YMWorkspaceIdentityValid(b) && [a isEqual:b];
}
static inline BOOL YMWorkspaceCGCandidateIdentity(NSDictionary *cg) {
    return [cg isKindOfClass:NSDictionary.class] &&
        YMWorkspaceIdentityInteger(cg[@"pid"], 1, INT_MAX) &&
        YMWorkspaceIdentityInteger(cg[@"windowID"], 1, UINT32_MAX);
}
// True only for surfaces that are classifiable and clearly not candidates.
static inline BOOL YMWorkspaceCGCandidateClearlyInvisible(NSDictionary *cg) {
    if (!YMWorkspaceCGCandidateIdentity(cg) || !YMWorkspaceGeometry(cg[@"frame"])) return NO;
    if (![cg[@"layer"] isKindOfClass:NSNumber.class] ||
        ![cg[@"onScreen"] isKindOfClass:NSNumber.class] ||
        ![cg[@"alpha"] isKindOfClass:NSNumber.class] ||
        !isfinite([cg[@"alpha"] doubleValue])) return NO;
    return [cg[@"layer"] integerValue] != 0 || ![cg[@"onScreen"] boolValue] ||
        [cg[@"alpha"] doubleValue] <= 0;
}
static inline BOOL YMWorkspaceCGCandidateVisible(NSDictionary *cg) {
    if (!YMWorkspaceCGCandidateIdentity(cg) || !YMWorkspaceGeometry(cg[@"frame"])) return NO;
    return [cg[@"layer"] isKindOfClass:NSNumber.class] && [cg[@"layer"] integerValue] == 0 &&
        [cg[@"onScreen"] isKindOfClass:NSNumber.class] && [cg[@"onScreen"] boolValue] &&
        [cg[@"alpha"] isKindOfClass:NSNumber.class] && isfinite([cg[@"alpha"] doubleValue]) &&
        [cg[@"alpha"] doubleValue] > 0;
}
static inline BOOL YMWorkspaceAXStateNumber(id value) {
    return [value isKindOfClass:NSNumber.class];
}
static inline BOOL YMWorkspaceCGMeetsOldSize(NSDictionary *frame) {
    return YMWorkspaceGeometry(frame) &&
        [frame[@"width"] doubleValue] >= 80 && [frame[@"height"] doubleValue] >= 64;
}
static inline NSString *YMWorkspaceWindowKey(id pid, id windowID) {
    return [NSString stringWithFormat:@"%@:%@", pid, windowID];
}
static inline NSDictionary *YMWorkspaceBlocker(id pid, id windowID, NSString *reason,
                                               NSDictionary *display) {
    NSMutableDictionary *blocker = [@{@"pid": pid, @"windowID": windowID, @"reason": reason} mutableCopy];
    if (display) {
        blocker[@"displayID"] = display[@"displayID"];
        blocker[@"isVirtual"] = display[@"isVirtual"];
    }
    return blocker;
}
// Associate CG visibility with AX identity, then size and own by real AX geometry.
// Native full screen draws an app's toolbar/title bar in separate thin windows
// that CoreGraphics lists but Accessibility does not. Recognize only a strip
// spanning its display's full width, at or above a same-app AX window that
// fills that display's width down to its bottom edge (the full-screen window).
static inline BOOL YMWorkspaceFullScreenAccessory(NSDictionary *cg, NSArray *axWindows, NSArray *displays) {
    NSDictionary *f = YMWorkspaceGeometry(cg[@"frame"]);
    if (!f || [f[@"height"] doubleValue] > 200) return NO;
    NSDictionary *display = YMWorkspaceDisplayForFrame(f, displays);
    NSDictionary *b = display ? YMWorkspaceGeometry(display[@"bounds"]) : nil;
    if (!b) return NO;
    const double tol = 1;
    double fx = [f[@"x"] doubleValue], fy = [f[@"y"] doubleValue], fw = [f[@"width"] doubleValue], fh = [f[@"height"] doubleValue];
    double bx = [b[@"x"] doubleValue], by = [b[@"y"] doubleValue], bw = [b[@"width"] doubleValue], bh = [b[@"height"] doubleValue];
    if (fabs(fx - bx) > tol || fabs(fw - bw) > tol || fy < by - tol || fy + fh > by + bh + tol) return NO;
    for (NSDictionary *ax in axWindows) {
        if (![ax isKindOfClass:NSDictionary.class] || ![ax[@"identity"] isKindOfClass:NSDictionary.class]) continue;
        if (![ax[@"identity"][@"pid"] isEqual:cg[@"pid"]]) continue;
        NSDictionary *g = YMWorkspaceGeometry(ax[@"frame"]);
        if (!g) continue;
        double gx = [g[@"x"] doubleValue], gy = [g[@"y"] doubleValue], gw = [g[@"width"] doubleValue], gh = [g[@"height"] doubleValue];
        if (fabs(gx - bx) <= tol && fabs(gw - bw) <= tol && fabs(gy + gh - (by + bh)) <= tol
            && gh >= bh * 0.5 && fy <= gy + tol) return YES;
    }
    return NO;
}
static inline NSDictionary *YMWorkspaceNormalizeWindowSnapshot(
    NSArray<NSDictionary *> *cgWindows, NSArray<NSDictionary *> *axWindows,
    BOOL enumerationComplete, NSArray<NSDictionary *> *displays) {
    if (!enumerationComplete || ![cgWindows isKindOfClass:NSArray.class] ||
        ![axWindows isKindOfClass:NSArray.class] || ![displays isKindOfClass:NSArray.class])
        return @{@"windows": @[], @"blockers": @[], @"complete": @NO};

    NSMutableDictionary *cgByKey = [NSMutableDictionary dictionary];
    NSMutableDictionary *axByKey = [NSMutableDictionary dictionary];
    NSMutableSet *duplicateKeys = [NSMutableSet set];
    NSMutableDictionary *pidByWindowID = [NSMutableDictionary dictionary];
    NSMutableSet *crossPIDWindowIDs = [NSMutableSet set];
    NSMutableArray *blockers = [NSMutableArray array];
    NSMutableArray *windows = [NSMutableArray array];
    BOOL complete = YES;

    for (NSDictionary *cg in cgWindows) {
        if (![cg isKindOfClass:NSDictionary.class]) { complete = NO; continue; }
        if (!YMWorkspaceCGCandidateIdentity(cg)) { complete = NO; continue; }
        if (YMWorkspaceCGCandidateClearlyInvisible(cg)) continue;
        if (!YMWorkspaceCGCandidateVisible(cg)) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"invalidCG", nil)];
            continue;
        }
        NSString *key = YMWorkspaceWindowKey(cg[@"pid"], cg[@"windowID"]);
        if (cgByKey[key]) [duplicateKeys addObject:key];
        else cgByKey[key] = cg;
        NSNumber *prior = pidByWindowID[cg[@"windowID"]];
        if (prior && ![prior isEqual:cg[@"pid"]]) [crossPIDWindowIDs addObject:cg[@"windowID"]];
        else pidByWindowID[cg[@"windowID"]] = cg[@"pid"];
    }
    for (NSDictionary *ax in axWindows) {
        if (![ax isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *identity = ax[@"identity"];
        if (![identity isKindOfClass:NSDictionary.class] ||
            !YMWorkspaceIdentityInteger(identity[@"pid"], 1, INT_MAX) ||
            !YMWorkspaceIdentityInteger(identity[@"windowID"], 1, UINT32_MAX)) continue;
        NSString *key = YMWorkspaceWindowKey(identity[@"pid"], identity[@"windowID"]);
        if (axByKey[key]) [duplicateKeys addObject:key];
        else axByKey[key] = ax;
        NSNumber *prior = pidByWindowID[identity[@"windowID"]];
        if (prior && ![prior isEqual:identity[@"pid"]]) [crossPIDWindowIDs addObject:identity[@"windowID"]];
        else pidByWindowID[identity[@"windowID"]] = identity[@"pid"];
    }

    if (duplicateKeys.count || crossPIDWindowIDs.count) {
        for (NSString *key in duplicateKeys) {
            NSDictionary *cg = cgByKey[key];
            NSDictionary *ax = axByKey[key];
            id pid = cg[@"pid"] ?: ax[@"identity"][@"pid"];
            id windowID = cg[@"windowID"] ?: ax[@"identity"][@"windowID"];
            if (pid && windowID)
                [blockers addObject:YMWorkspaceBlocker(pid, windowID, @"duplicate", nil)];
        }
        for (NSNumber *windowID in crossPIDWindowIDs)
            [blockers addObject:YMWorkspaceBlocker(@0, windowID, @"crossPID", nil)];
        return @{@"windows": @[], @"blockers": blockers, @"complete": @YES};
    }

    for (NSString *key in cgByKey) {
        NSDictionary *cg = cgByKey[key];
        NSDictionary *ax = axByKey[key];
        if (!ax) {
            if (YMWorkspaceFullScreenAccessory(cg, axWindows, displays)) continue;
            // yomado's own panel and alerts are never moved; an alert raised by a
            // failed close must not block the retry.
            if ([cg[@"pid"] intValue] == getpid()) continue;
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"unmatched", nil)];
            complete = NO;
            continue;
        }
        NSDictionary *identity = ax[@"identity"];
        if (!YMWorkspaceIdentityValid(identity) ||
            ![identity[@"pid"] isEqual:cg[@"pid"]] || ![identity[@"windowID"] isEqual:cg[@"windowID"]]) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"invalidIdentity", nil)];
            continue;
        }
        if (![ax[@"readable"] isKindOfClass:NSNumber.class] || ![ax[@"readable"] boolValue]) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"unreadable", nil)];
            continue;
        }
        if (!YMWorkspaceAXStateNumber(ax[@"ordinary"]) || !YMWorkspaceAXStateNumber(ax[@"minimized"])) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"unknownState", nil)];
            continue;
        }
        NSDictionary *axFrame = YMWorkspaceGeometry(ax[@"frame"]);
        NSDictionary *display = axFrame ? YMWorkspaceDisplayForFrame(axFrame, displays) : nil;
        BOOL ordinary = [ax[@"ordinary"] boolValue];
        BOOL minimized = [ax[@"minimized"] boolValue];
        if (!ordinary || minimized) {
            if (!axFrame) {
                [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"],
                    minimized ? @"minimized" : @"nonOrdinary", nil)];
            } else if (YMWorkspaceCGMeetsOldSize(axFrame)) {
                NSMutableDictionary *blocker = [YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"],
                    minimized ? @"minimized" : @"nonOrdinary", display) mutableCopy];
                blocker[@"identity"] = identity;
                blocker[@"frame"] = axFrame;
                [blockers addObject:blocker];
            }
            // Exact classified small non-ordinary/minimized: omit without blocker.
            // Manager privately re-classifies current CG/AX to confirm exclusion.
            continue;
        }
        if (!axFrame) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"invalidFrame", nil)];
            continue;
        }
        if (!YMWorkspaceCGMeetsOldSize(axFrame)) {
            // Exact classified undersized ordinary: omit without blocker.
            continue;
        }
        if (!display) {
            [blockers addObject:YMWorkspaceBlocker(cg[@"pid"], cg[@"windowID"], @"unowned", nil)];
            continue;
        }
        NSMutableDictionary *entry = [@{
            @"pid": cg[@"pid"], @"windowID": cg[@"windowID"], @"identity": identity,
            @"frame": axFrame, @"cgFrame": cg[@"frame"],
            @"displayID": display[@"displayID"], @"isVirtual": display[@"isVirtual"],
            @"positionSettableKnown": @(YMWorkspaceAXStateNumber(ax[@"positionSettable"])),
            @"positionSettable": [ax[@"positionSettable"] isKindOfClass:NSNumber.class] ?
                ax[@"positionSettable"] : @NO
        } mutableCopy];
        if (ax[@"element"]) entry[@"element"] = ax[@"element"];
        [windows addObject:entry];
    }

    return @{@"windows": windows, @"blockers": blockers, @"complete": @(complete)};
}
// Source eligibility for a normalized snapshot; unknown blockers close every source.
static inline BOOL YMWorkspaceSnapshotAllowsSource(NSDictionary *snapshot,
                                                   NSNumber *sourceFilter) {
    if (![snapshot isKindOfClass:NSDictionary.class] ||
        ![snapshot[@"complete"] isKindOfClass:NSNumber.class] || ![snapshot[@"complete"] boolValue] ||
        ![snapshot[@"blockers"] isKindOfClass:NSArray.class]) return NO;
    for (NSDictionary *blocker in snapshot[@"blockers"]) {
        if (![blocker isKindOfClass:NSDictionary.class]) return NO;
        if (![blocker[@"displayID"] isKindOfClass:NSNumber.class] ||
            ![blocker[@"isVirtual"] isKindOfClass:NSNumber.class]) return NO;
        if (YMWorkspaceMatchesSource(blocker, sourceFilter)) return NO;
    }
    return YES;
}
static inline NSString *YMWorkspaceCleanMenuTitle(id rawTitle, BOOL *hadEllipsis) {
    if (hadEllipsis) *hadEllipsis = NO;
    if (![rawTitle isKindOfClass:NSString.class]) return @"";
    NSString *trimmed = [(NSString *)rawTitle stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL ellipsis = [trimmed hasSuffix:@"…"] || [trimmed hasSuffix:@"..."];
    if (hadEllipsis) *hadEllipsis = ellipsis;
    while ([trimmed hasSuffix:@"…"])
        trimmed = [[trimmed substringToIndex:trimmed.length - 1]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([trimmed hasSuffix:@"..."])
        trimmed = [[trimmed substringToIndex:trimmed.length - 3]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return trimmed.lowercaseString;
}
static inline BOOL YMWorkspaceIsNewWindowMenuTitle(id rawTitle) {
    NSString *clean = YMWorkspaceCleanMenuTitle(rawTitle, NULL);
    if (!clean.length) return NO;
    static NSSet<NSString *> *titles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        titles = [NSSet setWithArray:@[
            @"new window", @"new finder window", @"new viewer window",
            @"new browser window", @"new terminal window", @"new editor window",
            @"新建窗口", @"新窗口", @"新增視窗", @"開新視窗",
            @"新建访达窗口", @"新增 finder 視窗", @"新增finder視窗",
            @"新建浏览窗口", @"新建显示窗口", @"新建终端窗口",
            @"新規ウインドウ", @"新規ウィンドウ", @"新規finderウインドウ", @"新規 finder ウインドウ",
            @"새 윈도우", @"새 창",
            @"nouvelle fenêtre", @"neues fenster", @"nueva ventana",
            @"nuova finestra", @"nova janela", @"nieuw venster", @"новое окно"
        ]];
    });
    return [titles containsObject:clean];
}
static inline BOOL YMWorkspaceMenuExcludedFromSameSessionWindow(
    NSString *cleanTitle, NSString *cleanParent, NSString *lowerID, NSString *upperCmd) {
    NSArray<NSString *> *privateMarkers = @[
        @"incognito", @"private", @"inprivate", @"guest",
        @"无痕", @"無痕", @"隐私", @"私密", @"プライベート", @"シークレット", @"访客", @"訪客"
    ];
    for (NSString *marker in privateMarkers) {
        if ([cleanTitle containsString:marker] || [cleanParent containsString:marker] ||
            [lowerID containsString:marker]) return YES;
    }
    if ([lowerID isEqualToString:@"newwindowfortab:"] || [lowerID isEqualToString:@"newtab:"] ||
        [upperCmd isEqualToString:@"T"]) return YES;
    if ([cleanTitle isEqualToString:@"new tab"] || [cleanTitle hasSuffix:@" tab"] ||
        [cleanTitle hasPrefix:@"tab "] || [cleanTitle containsString:@"标签"] ||
        [cleanTitle containsString:@"標籤"] || [cleanTitle containsString:@"タブ"]) return YES;
    return NO;
}
// Selects an enabled leaf menu item that opens a new window in the running
// session, or returns NSNotFound when the app has no safe new-window action.
static inline NSUInteger YMWorkspaceSelectNewWindowMenuItem(NSArray<NSDictionary *> *items) {
    if (![items isKindOfClass:NSArray.class]) return NSNotFound;
    NSUInteger bestIndex = NSNotFound;
    NSInteger bestScore = 0;
    for (NSUInteger index = 0; index < items.count; index++) {
        NSDictionary *item = items[index];
        if (![item isKindOfClass:NSDictionary.class]) continue;
        if (![item[@"enabled"] isKindOfClass:NSNumber.class] || ![item[@"enabled"] boolValue]) continue;
        if ([item[@"hasSubmenu"] isKindOfClass:NSNumber.class] && [item[@"hasSubmenu"] boolValue]) continue;
        BOOL hadEllipsis = NO;
        NSString *cleanTitle = YMWorkspaceCleanMenuTitle(item[@"title"], &hadEllipsis);
        NSString *cleanParent = YMWorkspaceCleanMenuTitle(item[@"parentTitle"], NULL);
        NSString *lowerID = [item[@"identifier"] isKindOfClass:NSString.class]
            ? [(NSString *)item[@"identifier"] lowercaseString] : @"";
        NSString *upperCmd = [item[@"cmdChar"] isKindOfClass:NSString.class]
            ? [(NSString *)item[@"cmdChar"] uppercaseString] : @"";
        BOOL hasModifiers = [item[@"cmdModifiers"] isKindOfClass:NSNumber.class];
        BOOL plainCmdN = [upperCmd isEqualToString:@"N"] &&
            (!hasModifiers || [item[@"cmdModifiers"] unsignedIntValue] == 0);
        if (YMWorkspaceMenuExcludedFromSameSessionWindow(cleanTitle, cleanParent, lowerID, upperCmd))
            continue;
        NSInteger score = 0;
        if (YMWorkspaceIsNewWindowMenuTitle(item[@"title"])) {
            score = plainCmdN ? 410 : 400;
        } else if (cleanParent.length > 0 && YMWorkspaceIsNewWindowMenuTitle(item[@"parentTitle"])) {
            score = plainCmdN ? 310 : 300;
        } else if ([@[@"newwindow:", @"newfinderwindow:", @"newviewerwindow:",
                      @"newbrowserwindow:", @"cmdnewwindow:"] containsObject:lowerID]) {
            score = plainCmdN ? 210 : 200;
        } else if (!hadEllipsis && cleanParent.length == 0 &&
                   (plainCmdN || [lowerID isEqualToString:@"newdocument:"]) &&
                   [@[@"new", @"新建", @"新增", @"新規", @"새로 만들기", @"nouveau",
                      @"neu", @"nuevo", @"nuovo", @"novo", @"nieuw"] containsObject:cleanTitle]) {
            score = 100;
        }
        if (score > bestScore) {
            bestScore = score;
            bestIndex = index;
        }
    }
    return bestIndex;
}
// Evaluates a normalized snapshot filtered to post-baseline CG/AX records.
// Half-created windows (unmatched/incomplete) keep polling; classified dialogs
// or minimized auxiliaries do not block placing a ready new ordinary window.
static inline BOOL YMWorkspaceNewWindowSnapshotReady(NSDictionary *snapshot) {
    if (![snapshot isKindOfClass:NSDictionary.class] ||
        ![snapshot[@"complete"] isKindOfClass:NSNumber.class] || ![snapshot[@"complete"] boolValue] ||
        ![snapshot[@"windows"] isKindOfClass:NSArray.class] ||
        ![snapshot[@"blockers"] isKindOfClass:NSArray.class]) return NO;
    for (NSDictionary *blocker in snapshot[@"blockers"]) {
        if (![blocker isKindOfClass:NSDictionary.class]) return NO;
        NSString *reason = [blocker[@"reason"] isKindOfClass:NSString.class] ? blocker[@"reason"] : @"";
        if (![reason isEqualToString:@"nonOrdinary"] && ![reason isEqualToString:@"minimized"])
            return NO;
    }
    NSArray *windows = snapshot[@"windows"];
    if (!windows.count) return NO;
    for (NSDictionary *window in windows) {
        if (![window isKindOfClass:NSDictionary.class] ||
            ![window[@"positionSettable"] boolValue] || !window[@"element"] ||
            !YMWorkspaceIdentityValid(window[@"identity"]) ||
            !YMWorkspaceGeometry(window[@"frame"])) return NO;
    }
    return YES;
}
#endif
