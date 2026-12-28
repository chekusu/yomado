#ifndef YOMADO_INPUT_LEASE_POLICY_H
#define YOMADO_INPUT_LEASE_POLICY_H

#import <Foundation/Foundation.h>
#include <math.h>

// An agent that cannot work through background input (AX actions or
// per-process events) must borrow the shared mouse and keyboard. It asks the
// running app over distributed notifications; the person approves on the
// physical main display and a persistent notice stays visible until the lease
// is released, expires or is stopped.
static NSString *const YMInputLeaseObject = @"dev.chekusu.yomado";
static NSString *const YMInputLeaseRequestName = @"dev.chekusu.yomado.input.request";
static NSString *const YMInputLeaseReleaseName = @"dev.chekusu.yomado.input.release";
static NSString *const YMInputLeaseStatusName = @"dev.chekusu.yomado.input.status";
static NSString *const YMInputLeaseResponseName = @"dev.chekusu.yomado.input.response";
static NSString *const YMInputLeaseEndedName = @"dev.chekusu.yomado.input.ended";

static const NSTimeInterval YMInputLeaseDefaultSeconds = 120;
static const NSTimeInterval YMInputLeaseMinimumSeconds = 10;
static const NSTimeInterval YMInputLeaseMaximumSeconds = 600;
// An unanswered prompt is denied; nobody approves on an unattended Mac.
static const NSTimeInterval YMInputLeaseDecisionSeconds = 60;
static const NSUInteger YMInputLeaseAgentLength = 40;
static const NSUInteger YMInputLeaseReasonLength = 160;

static inline NSTimeInterval YMInputLeaseClampSeconds(id requested) {
    if (![requested isKindOfClass:NSNumber.class]) return YMInputLeaseDefaultSeconds;
    double seconds = [requested doubleValue];
    if (!isfinite(seconds) || seconds <= 0) return YMInputLeaseDefaultSeconds;
    return MIN(MAX(round(seconds), YMInputLeaseMinimumSeconds), YMInputLeaseMaximumSeconds);
}

// Request text is shown in a trusted prompt. Collapse control characters and
// whitespace runs so a request cannot fake extra lines or buttons, then cap it.
static inline NSString *YMInputLeaseDisplayText(id text, NSUInteger maximum, NSString *fallback) {
    if (![text isKindOfClass:NSString.class]) return fallback;
    NSMutableString *clean = [NSMutableString string];
    __block BOOL pendingSpace = NO;
    [(NSString *)text enumerateSubstringsInRange:NSMakeRange(0, [(NSString *)text length])
        options:NSStringEnumerationByComposedCharacterSequences
        usingBlock:^(NSString *piece, NSRange range, NSRange enclosing, BOOL *stop) {
            (void)range; (void)enclosing; (void)stop;
            unichar first = [piece characterAtIndex:0];
            BOOL blank = [NSCharacterSet.whitespaceAndNewlineCharacterSet characterIsMember:first] ||
                [NSCharacterSet.controlCharacterSet characterIsMember:first] ||
                [NSCharacterSet.illegalCharacterSet characterIsMember:first];
            if (blank) { pendingSpace = clean.length > 0; return; }
            if (pendingSpace) [clean appendString:@" "];
            pendingSpace = NO;
            [clean appendString:piece];
        }];
    if (!clean.length) return fallback;
    if (clean.length <= maximum) return clean;
    NSRange keep = [clean rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, maximum - 1)];
    return [[clean substringWithRange:keep] stringByAppendingString:@"…"];
}

// Top-right corner of the physical main display's visible frame, so the notice
// stays clear of the menu bar and of agent work on virtual displays.
static inline NSRect YMInputLeaseIndicatorFrame(NSRect visibleFrame, NSSize size, CGFloat margin) {
    CGFloat width = MIN(size.width, MAX(visibleFrame.size.width - 2 * margin, 0));
    CGFloat height = MIN(size.height, MAX(visibleFrame.size.height - 2 * margin, 0));
    return NSMakeRect(NSMaxX(visibleFrame) - margin - width, NSMaxY(visibleFrame) - margin - height, width, height);
}

static inline NSString *YMInputLeaseRemainingText(NSTimeInterval remaining) {
    NSInteger seconds = (NSInteger)ceil(MAX(remaining, 0));
    return [NSString stringWithFormat:@"%ld:%02ld", (long)(seconds / 60), (long)(seconds % 60)];
}

// CoreGraphics display coordinates use half-open [origin, origin + size) bounds.
static inline BOOL YMPointerRectValid(NSRect rect) {
    return isfinite(rect.origin.x) && isfinite(rect.origin.y) &&
        isfinite(rect.size.width) && isfinite(rect.size.height) &&
        rect.size.width > 0 && rect.size.height > 0;
}

static inline BOOL YMPointerRectContainsPoint(NSRect rect, NSPoint point) {
    if (!YMPointerRectValid(rect) || !isfinite(point.x) || !isfinite(point.y)) return NO;
    return point.x >= rect.origin.x && point.x < rect.origin.x + rect.size.width &&
        point.y >= rect.origin.y && point.y < rect.origin.y + rect.size.height;
}

static inline NSPoint YMPointerClampToRect(NSPoint point, NSRect rect) {
    if (!YMPointerRectValid(rect)) return point;
    double maxX = rect.origin.x + rect.size.width - 1.0;
    double maxY = rect.origin.y + rect.size.height - 1.0;
    if (maxX < rect.origin.x) maxX = rect.origin.x;
    if (maxY < rect.origin.y) maxY = rect.origin.y;
    double x = fmin(fmax(point.x, rect.origin.x), maxX);
    double y = fmin(fmax(point.y, rect.origin.y), maxY);
    return NSMakePoint(x, y);
}

static inline BOOL YMPointerPointInRects(NSPoint point, NSArray<NSValue *> *rects) {
    if (![rects isKindOfClass:NSArray.class]) return NO;
    for (NSValue *value in rects) {
        if (![value isKindOfClass:NSValue.class]) continue;
        if (YMPointerRectContainsPoint(value.rectValue, point)) return YES;
    }
    return NO;
}

static inline BOOL YMPointerNearestRectPoint(NSPoint point, NSArray<NSValue *> *rects,
                                             NSPoint *outNearest, double *outDistance) {
    if (![rects isKindOfClass:NSArray.class] || !isfinite(point.x) || !isfinite(point.y)) return NO;
    BOOL found = NO;
    NSPoint best = NSZeroPoint;
    double bestDist = DBL_MAX;
    for (NSValue *value in rects) {
        if (![value isKindOfClass:NSValue.class]) continue;
        NSRect rect = value.rectValue;
        if (!YMPointerRectValid(rect)) continue;
        NSPoint candidate = YMPointerClampToRect(point, rect);
        double dist = hypot(point.x - candidate.x, point.y - candidate.y);
        if (!found || dist < bestDist) {
            found = YES;
            best = candidate;
            bestDist = dist;
        }
    }
    if (found) {
        if (outNearest) *outNearest = best;
        if (outDistance) *outDistance = bestDist;
    }
    return found;
}

// Resolves where to put the cursor when it lands on an owned virtual display
// without an active input lease. Physical edge crossings clamp smoothly along
// the nearest physical border; deep synthetic warps return to lastPhysical.
static inline BOOL YMPointerGuardResolveLocation(NSPoint location,
                                                 BOOL hasLastPhysical,
                                                 NSPoint lastPhysical,
                                                 NSArray<NSValue *> *physicalRects,
                                                 NSRect fallbackPhysicalRect,
                                                 NSArray<NSValue *> *ownedVirtualRects,
                                                 BOOL isHardwareInput,
                                                 NSPoint *outDestination) {
    if (!isfinite(location.x) || !isfinite(location.y) ||
        ![physicalRects isKindOfClass:NSArray.class] || !physicalRects.count ||
        ![ownedVirtualRects isKindOfClass:NSArray.class] || !ownedVirtualRects.count) return NO;
    if (YMPointerPointInRects(location, physicalRects)) return NO;
    if (!YMPointerPointInRects(location, ownedVirtualRects)) return NO;

    NSPoint nearestEdge = NSZeroPoint;
    double edgeDistance = DBL_MAX;
    if (!YMPointerNearestRectPoint(location, physicalRects, &nearestEdge, &edgeDistance)) return NO;

    if (isHardwareInput && edgeDistance <= 96.0) {
        if (outDestination) *outDestination = nearestEdge;
        return YES;
    }

    NSPoint saved = nearestEdge;
    if (hasLastPhysical && isfinite(lastPhysical.x) && isfinite(lastPhysical.y)) {
        if (YMPointerPointInRects(lastPhysical, physicalRects)) {
            saved = lastPhysical;
        } else {
            YMPointerNearestRectPoint(lastPhysical, physicalRects, &saved, NULL);
        }
    } else if (YMPointerRectValid(fallbackPhysicalRect)) {
        NSPoint center = NSMakePoint(fallbackPhysicalRect.origin.x + floor(fallbackPhysicalRect.size.width / 2.0),
                                     fallbackPhysicalRect.origin.y + floor(fallbackPhysicalRect.size.height / 2.0));
        if (YMPointerPointInRects(center, physicalRects)) saved = center;
        else YMPointerNearestRectPoint(center, physicalRects, &saved, NULL);
    }
    if (outDestination) *outDestination = saved;
    return YES;
}

#endif
