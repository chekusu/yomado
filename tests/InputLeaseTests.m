#import <Foundation/Foundation.h>
#include <stdio.h>
#import "InputLeasePolicy.h"

static NSUInteger failures = 0;
static NSUInteger checks = 0;

static void Check(BOOL condition, NSString *description) {
    ++checks;
    if (condition) return;
    ++failures;
    fprintf(stderr, "FAIL: %s\n", description.UTF8String);
}

static void DurationFixtures(void) {
    Check(YMInputLeaseClampSeconds(nil) == YMInputLeaseDefaultSeconds, @"missing duration uses the default");
    Check(YMInputLeaseClampSeconds(@"300") == YMInputLeaseDefaultSeconds, @"string duration uses the default");
    Check(YMInputLeaseClampSeconds(@(NAN)) == YMInputLeaseDefaultSeconds, @"NaN duration uses the default");
    Check(YMInputLeaseClampSeconds(@(-5)) == YMInputLeaseDefaultSeconds, @"negative duration uses the default");
    Check(YMInputLeaseClampSeconds(@(1)) == YMInputLeaseMinimumSeconds, @"short duration is raised to the minimum");
    Check(YMInputLeaseClampSeconds(@(INFINITY)) == YMInputLeaseDefaultSeconds, @"infinite duration uses the default");
    Check(YMInputLeaseClampSeconds(@(86400)) == YMInputLeaseMaximumSeconds, @"long duration is capped");
    Check(YMInputLeaseClampSeconds(@(90.4)) == 90, @"duration rounds to whole seconds");
}

static void TextFixtures(void) {
    Check([YMInputLeaseDisplayText(nil, 40, @"fallback") isEqualToString:@"fallback"], @"missing text uses the fallback");
    Check([YMInputLeaseDisplayText(@42, 40, @"fallback") isEqualToString:@"fallback"], @"non-string text uses the fallback");
    Check([YMInputLeaseDisplayText(@" \n\t ", 40, @"fallback") isEqualToString:@"fallback"], @"blank text uses the fallback");
    Check([YMInputLeaseDisplayText(@"  Codex\n\n允许\tBlender  ", 40, @"x") isEqualToString:@"Codex 允许 Blender"],
          @"newlines, tabs and runs collapse to single spaces");
    NSString *hostile = [NSString stringWithFormat:@"a%Cb%Cc", (unichar)0x202E, (unichar)0x0007];
    Check([YMInputLeaseDisplayText(hostile, 40, @"x") isEqualToString:@"a b c"],
          @"control and bidi override characters cannot reshape the prompt");
    NSString *capped = YMInputLeaseDisplayText(@"abcdefghij", 5, @"x");
    Check([capped isEqualToString:@"abcd…"], @"long text is capped with an ellipsis");
    NSString *emoji = YMInputLeaseDisplayText(@"ab👩‍💻cd", 4, @"x");
    Check([emoji isEqualToString:@"ab👩‍💻…"] || [emoji isEqualToString:@"ab…"], @"capping never splits a composed character");
}

static void GeometryFixtures(void) {
    NSRect frame = YMInputLeaseIndicatorFrame(NSMakeRect(0, 0, 1920, 1055), NSMakeSize(330, 64), 12);
    Check(NSEqualRects(frame, NSMakeRect(1578, 979, 330, 64)), @"notice sits in the top-right corner of the visible frame");
    frame = YMInputLeaseIndicatorFrame(NSMakeRect(-2560, 200, 2560, 1415), NSMakeSize(330, 64), 12);
    Check(NSEqualRects(frame, NSMakeRect(-342, 1539, 330, 64)), @"negative screen origins keep the notice on that screen");
    frame = YMInputLeaseIndicatorFrame(NSMakeRect(0, 0, 200, 50), NSMakeSize(330, 64), 12);
    Check(frame.size.width == 176 && frame.size.height == 26 && frame.origin.x == 12, @"notice shrinks to fit a tiny screen");
    Check([YMInputLeaseRemainingText(119.2) isEqualToString:@"2:00"], @"remaining time rounds up");
    Check([YMInputLeaseRemainingText(-3) isEqualToString:@"0:00"], @"remaining time never goes negative");
    Check([YMInputLeaseRemainingText(600) isEqualToString:@"10:00"], @"ten minutes formats as 10:00");
}

static void PointerGuardFixtures(void) {
    NSRect leftLaptop = NSMakeRect(-1512, 211, 1512, 982);
    NSRect mainMonitor = NSMakeRect(0, 0, 2048, 1152);
    NSRect virtualScreen = NSMakeRect(2048, 0, 1920, 1080);
    NSRect sidecarScreen = NSMakeRect(-1512, -900, 1366, 900);
    NSArray<NSValue *> *physical = @[[NSValue valueWithRect:mainMonitor], [NSValue valueWithRect:leftLaptop]];
    NSArray<NSValue *> *virtuals = @[[NSValue valueWithRect:virtualScreen]];

    NSPoint dest = NSZeroPoint;
    Check(!YMPointerGuardResolveLocation(NSMakePoint(900, 600), YES, NSMakePoint(900, 600),
                                         physical, mainMonitor, virtuals, YES, &dest),
          @"cursor on main physical screen is untouched");
    Check(!YMPointerGuardResolveLocation(NSMakePoint(-800, 500), YES, NSMakePoint(900, 600),
                                         physical, mainMonitor, virtuals, YES, &dest),
          @"cursor on secondary physical screen is untouched");
    Check(!YMPointerGuardResolveLocation(NSMakePoint(-500, -400), YES, NSMakePoint(900, 600),
                                         [physical arrayByAddingObject:[NSValue valueWithRect:sidecarScreen]],
                                         mainMonitor, virtuals, YES, &dest),
          @"cursor on non-owned display is untouched");

    // Human slides across right edge (x = 2048) onto virtual display: clamps to x = 2047 preserving y.
    Check(YMPointerGuardResolveLocation(NSMakePoint(2062, 420), YES, NSMakePoint(2035, 415),
                                        physical, mainMonitor, virtuals, YES, &dest) &&
          dest.x == 2047 && dest.y == 420,
          @"hardware edge crossing clamps to nearest physical pixel without losing vertical motion");
    Check(YMPointerPointInRects(dest, physical) && !YMPointerPointInRects(dest, virtuals),
          @"clamped point lies strictly inside physical bounds and outside virtual bounds");

    // Agent warps cursor deep into virtual screen (2600, 400): auto-return restores lastPhysical (900, 600).
    Check(YMPointerGuardResolveLocation(NSMakePoint(2600, 400), YES, NSMakePoint(900, 600),
                                        physical, mainMonitor, virtuals, NO, &dest) &&
          dest.x == 900 && dest.y == 600,
          @"post-click synthetic return restores user's saved physical cursor position");

    // Even a small synthetic warp near the border returns to saved physical cursor, not the border.
    Check(YMPointerGuardResolveLocation(NSMakePoint(2060, 400), YES, NSMakePoint(900, 600),
                                        physical, mainMonitor, virtuals, NO, &dest) &&
          dest.x == 900 && dest.y == 600,
          @"synthetic warp near border still restores saved physical cursor");

    // Human nudges mouse while cursor was stranded deep inside virtual screen -> snaps back to saved physical cursor.
    Check(YMPointerGuardResolveLocation(NSMakePoint(2605, 402), YES, NSMakePoint(900, 600),
                                        physical, mainMonitor, virtuals, YES, &dest) &&
          dest.x == 900 && dest.y == 600,
          @"hardware nudge from deep inside virtual display rescues back to saved physical cursor");

    // Fallback when no prior physical position was recorded yet -> centers on main physical screen.
    Check(YMPointerGuardResolveLocation(NSMakePoint(2600, 400), NO, NSZeroPoint,
                                        physical, mainMonitor, virtuals, NO, &dest) &&
          dest.x == 1024 && dest.y == 576,
          @"missing prior cursor falls back to center of main physical display");

    // Fail-safe when no physical screen is active (e.g. physical-off trial) -> no warp.
    Check(!YMPointerGuardResolveLocation(NSMakePoint(2600, 400), YES, NSMakePoint(900, 600),
                                         @[], NSZeroRect, virtuals, YES, &dest),
          @"no active physical screen never warps");
}

int main(void) {
    @autoreleasepool {
        DurationFixtures();
        TextFixtures();
        GeometryFixtures();
        PointerGuardFixtures();
        printf("Input lease policy: %lu checks, %lu failures\n", (unsigned long)checks, (unsigned long)failures);
        return failures == 0 ? 0 : 1;
    }
}
