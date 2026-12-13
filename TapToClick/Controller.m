#import "Controller.h"
#include "TrayMenu.h"
#import <Cocoa/Cocoa.h>
#include <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <unistd.h>

#pragma mark Multitouch API

typedef struct {
    float x, y;
} mtPoint;
typedef struct {
    mtPoint pos, vel;
} mtReadout;

typedef struct {
    int frame;
    double timestamp;
    int identifier, state, foo3, foo4;
    mtReadout normalized;
    float size;
    int zero1;
    float angle, majorAxis, minorAxis; // ellipsoid
    mtReadout mm;
    int zero2[2];
    float unk2;
} Finger;

typedef void* MTDeviceRef;
// The framework passes the device ref (a 64-bit pointer) as the first argument;
// on arm64 it must be MTDeviceRef, not int, or it gets truncated.
typedef int (*MTContactCallbackFunction)(MTDeviceRef, Finger*, int, double, int);

// Resolved at runtime from the private MultitouchSupport framework (present on
// Apple Silicon and Intel). dlsym is more robust than link-time references:
// a missing symbol leaves a NULL pointer we can guard instead of failing to launch.
static CFMutableArrayRef (*MTDeviceCreateList)(void);
static void (*MTRegisterContactFrameCallback)(MTDeviceRef, MTContactCallbackFunction);
static void (*MTUnregisterContactFrameCallback)(MTDeviceRef, MTContactCallbackFunction);
static void (*MTDeviceStart)(MTDeviceRef, int);
static void (*MTDeviceStop)(MTDeviceRef);
static bool (*MTDeviceIsBuiltIn)(MTDeviceRef);
static OSStatus (*MTDeviceGetFamilyID)(MTDeviceRef, int*);

static void loadMultitouch(void)
{
    if (MTDeviceCreateList) return; // already loaded
    void* h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW);
    if (!h) { NSLog(@"Failed to load MultitouchSupport: %s", dlerror()); return; }
    MTDeviceCreateList = dlsym(h, "MTDeviceCreateList");
    MTRegisterContactFrameCallback = dlsym(h, "MTRegisterContactFrameCallback");
    MTUnregisterContactFrameCallback = dlsym(h, "MTUnregisterContactFrameCallback");
    MTDeviceStart = dlsym(h, "MTDeviceStart");
    MTDeviceStop = dlsym(h, "MTDeviceStop");
    MTDeviceIsBuiltIn = dlsym(h, "MTDeviceIsBuiltIn");
    MTDeviceGetFamilyID = dlsym(h, "MTDeviceGetFamilyID");
}

// A Magic Mouse is an external multitouch device. External Magic Trackpads
// (family 128-135) already have their own tap-to-click in macOS; handling them
// too would double every click, so skip them.
static bool isExternalMouse(MTDeviceRef d)
{
    if (MTDeviceIsBuiltIn && MTDeviceIsBuiltIn(d)) return false;
    int fam = 0;
    if (MTDeviceGetFamilyID) MTDeviceGetFamilyID(d, &fam);
    return !(fam >= 128 && fam <= 135);
}

// Host monotonic clock in seconds. The device frame timestamp is NOT used for
// timing: the mouse's own clock restarts after sleep / Bluetooth reconnect,
// which makes a fresh tap look like it came "too soon" after the last click.
static double hostNow(void)
{
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e9;
}

#pragma mark Globals

typedef NS_ENUM (NSInteger, TouchType) {
    zero,
    one,
    two,
    multi
};
TouchType state = zero;

// --- Per-touch state ---
double touchStartTime;
float touchStartX, touchEndX;     // finger position on the mouse surface (normalized)
float touchStartY, touchEndY;
CGPoint touchStartCursor;         // pointer location when the finger landed
// A real button press happened during this touch -> macOS already delivered the
// click, so we must not synthesize our own (that would double it).
BOOL physicalPress = NO;
// We have posted a synthetic event in this touch; once true, CGEventSourceButtonState
// may reflect our own injected button, so stop treating it as a physical press.
BOOL injectedThisTouch = NO;
// This touch landed right after a tap at the same spot -> holding it means
// "hold the button down" (tap-and-drag, like a trackpad).
BOOL followsTap = NO;

// --- Synthetic button-held state (tap then touch-and-hold) ---
BOOL pressing = NO;
int64_t pressClickState = 1;
CGPoint lastDragPos;

// --- Multi-click tracking ---
int tapCount = 0;                 // consecutive taps at the same spot
double lastTapTime = 0;           // host time of the last tap's lift
CGPoint lastTapPos;
// System double-click interval, read on the main thread at start.
static double gDoubleClickInterval = 0.5;

// Devices we registered the callback on (retained refs go stale after sleep /
// Bluetooth reconnect, so we stop + unregister them before every re-attach).
static CFMutableArrayRef gAttached = NULL;
// One-time setup (dlopen, wake/IOKit observers) must not be repeated on restart.
static BOOL gSetupDone = NO;
// Set on the main thread at (re)start; the callback thread clears pending state
// when it sees this, avoiding a torn read of the state machine.
static volatile BOOL gResetState = NO;

#pragma mark Implementation

@implementation Controller {

}

- (void)detachAll
{
    if (!gAttached) return;
    for (CFIndex i = 0; i < CFArrayGetCount(gAttached); i++) {
        MTDeviceRef d = (MTDeviceRef)CFArrayGetValueAtIndex(gAttached, i);
        if (MTUnregisterContactFrameCallback) MTUnregisterContactFrameCallback(d, touchCallback);
        if (MTDeviceStop) MTDeviceStop(d);
    }
    CFArrayRemoveAllValues(gAttached);
}

- (void)start
{
    NSLog(@"starting");
    [NSApplication sharedApplication];

    loadMultitouch();
    if (!MTDeviceCreateList) return;
    if (!gAttached) gAttached = CFArrayCreateMutable(NULL, 0, NULL);

    // Drop any previously attached (possibly stale) devices before re-attaching,
    // and ask the callback thread to reset the state machine.
    [self detachAll];
    gDoubleClickInterval = [NSEvent doubleClickInterval];
    gResetState = YES;

    // Attach to every external mouse (there may be more than one). They share the
    // callback and global state, which is fine for a single user.
    CFMutableArrayRef deviceList = MTDeviceCreateList();
    int attached = 0;
    CFIndex count = deviceList ? CFArrayGetCount(deviceList) : 0;
    for (CFIndex i = 0; i < count; i++) {
        MTDeviceRef device = (MTDeviceRef)CFArrayGetValueAtIndex(deviceList, i);
        if (!isExternalMouse(device)) continue;
        MTRegisterContactFrameCallback(device, touchCallback);
        MTDeviceStart(device, 0);
        CFArrayAppendValue(gAttached, device);
        attached++;
    }
    if (deviceList) CFRelease(deviceList); // MTDeviceCreateList returns a copy we own
    NSLog(@"attached %d mouse device(s)", attached);

    if (gSetupDone) return; // observers below must be registered exactly once
    gSetupDone = YES;

    // register a callback to know when osx come back from sleep
    [[[NSWorkspace sharedWorkspace] notificationCenter]
     addObserver:self
     selector:@selector(receiveWakeNote:)
     name:NSWorkspaceDidWakeNotification
     object:NULL];

    // Register IOService notifications for added devices.
    IONotificationPortRef port = IONotificationPortCreate(kIOMasterPortDefault);
    CFRunLoopAddSource(CFRunLoopGetMain(),
                       IONotificationPortGetRunLoopSource(port),
                       kCFRunLoopDefaultMode);
    io_iterator_t handle;
    kern_return_t err = IOServiceAddMatchingNotification(
                                                         port, kIOFirstMatchNotification,
                                                         IOServiceMatching("AppleMultitouchDevice"), multitouchDeviceAddedCallback,
                                                         self, &handle);
    if (err) {
        NSLog(@"Failed to register notification for touchpad attach: %xd, will not "
              @"handle newly "
              @"attached devices",
              err);
        IONotificationPortDestroy(port);
    } else {
        /// Iterate through all the existing entries to arm the notification.
        io_object_t item;
        while ((item = IOIteratorNext(handle))) {
            //CFRelease(item);
        }
    }
}

/// Schedule app to be restarted, if a restart is pending, delay it.
- (void)scheduleRestart:(NSTimeInterval)delay
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self start];
    });
}

// Callback for system wake up. This re-attaches the device callbacks.
- (void)receiveWakeNote:(NSNotification*)note
{
    [self scheduleRestart:10];
}

/// Callback when a multitouch device is added.
void multitouchDeviceAddedCallback(void* _controller,
                                   io_iterator_t iterator)
{
    /// Loop through all the returned items.
    io_object_t item;
    while ((item = IOIteratorNext(iterator))) {
        //CFRelease(item);
    }

    NSLog(@"Multitouch device added, restarting...");
    Controller* controller = (Controller*)_controller;
    [controller scheduleRestart:2];
}

void displayReconfigurationCallBack(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void* _controller)
{
    if(flags & kCGDisplaySetModeFlag || flags & kCGDisplayAddFlag || flags & kCGDisplayRemoveFlag || flags & kCGDisplayDisabledFlag)
    {
        NSLog(@"Display reconfigured, restarting...");
        Controller* controller = (Controller*)_controller;
        [controller scheduleRestart:2];
    }
}

#pragma mark Touch handling

// Tuning (seconds / normalized surface units / screen points)
static const double kTapMaxDuration = 0.3;   // longer touch is not a tap
static const float  kTapMaxSwipe    = 0.08f; // finger slid on the surface (scroll) -> not a tap
static const double kClickSlop      = 6.0;   // pointer moved more than this -> not the same spot
static const double kTapDragWindow  = 0.3;   // re-touch within this after a tap -> tap-and-drag

static inline CGPoint currentCursorLocation(void) {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(ev);
    CFRelease(ev);
    return p;
}

static inline double pointDistance(CGPoint a, CGPoint b) {
    return hypot(a.x - b.x, a.y - b.y);
}

static void postMouse(CGEventType type, CGPoint p, CGMouseButton button, int64_t clickState) {
    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, p, button);
    CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clickState);
    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

static void postRightClick(void) {
    CGPoint p = currentCursorLocation();
    postMouse(kCGEventRightMouseDown, p, kCGMouseButtonRight, 1);
    postMouse(kCGEventRightMouseUp, p, kCGMouseButtonRight, 1);
}

// Release the synthetic held button, if any.
static void endPress(void) {
    if (!pressing) return;
    postMouse(kCGEventLeftMouseUp, currentCursorLocation(), kCGMouseButtonLeft, pressClickState);
    pressing = NO;
}

static void endTouchSession(void) {
    state = zero;
    touchStartTime = 0;
    physicalPress = NO;
    injectedThisTouch = NO;
    followsTap = NO;
}

// MultitouchSupport finger states. The Magic Mouse also reports fingers that are
// hovering or have just lifted (BreakTouch / Linger); those must not count as touching.
enum { kMTStateMakeTouch = 3, kMTStateTouching = 4 };
#define kMaxFingers 16

// Copy the fingers that are actually touching into `out`; return their count.
static int filterTouching(const Finger* data, int n, Finger* out)
{
    int k = 0;
    for (int i = 0; i < n && k < kMaxFingers; i++) {
        if (data[i].state == kMTStateMakeTouch || data[i].state == kMTStateTouching) {
            out[k++] = data[i];
        }
    }
    return k;
}

// Semantics (mirrors a physical left button):
//   tap                         -> click at the spot touched (caret placement)
//   tap tap / tap tap tap       -> double / triple click (word / line selection),
//                                  using the system double-click interval
//   tap, then touch and hold    -> button held down while the finger stays;
//                                  move the mouse to select, lift to release.
//                                  After 2 taps this drags by word, like a real
//                                  double-click-and-drag.
//   two-finger tap              -> right click
// A finger merely resting on the mouse (or scrolling) never presses the button.
int touchCallback(MTDeviceRef device, Finger* rawData, int rawCount, double timestamp,
                  int frame)
{
    @autoreleasepool {
        Finger data[kMaxFingers];
        int nFingers = filterTouching(rawData, rawCount, data);

        if (gResetState) {
            gResetState = NO;
            endPress();
            endTouchSession();
            tapCount = 0;
        }

        // Host clock, not the device timestamp (which restarts after sleep).
        double now = hostNow();

        // A real press of either button means the OS is already producing the
        // click; remember it so we don't synthesize a duplicate. Only sample while
        // we have not injected anything, otherwise our own synthetic button would
        // register as a "physical" press.
        if (!injectedThisTouch &&
            (CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonLeft) ||
             CGEventSourceButtonState(kCGEventSourceStateCombinedSessionState, kCGMouseButtonRight))) {
            physicalPress = YES;
        }

        switch (state) {
            case zero:
                if (nFingers == 1) {
                    state = one;
                    touchStartTime = now;
                    injectedThisTouch = NO;
                    touchStartX = touchEndX = data[0].normalized.pos.x;
                    touchStartY = touchEndY = data[0].normalized.pos.y;
                    touchStartCursor = currentCursorLocation();
                    followsTap = tapCount > 0 && !physicalPress &&
                                 (now - lastTapTime) < MIN(kTapDragWindow, gDoubleClickInterval) &&
                                 pointDistance(touchStartCursor, lastTapPos) <= kClickSlop;
                } else if (nFingers >= 2) {
                    if (nFingers == 2 && !physicalPress) postRightClick();
                    tapCount = 0;
                    state = multi;
                }
                break;

            case multi:
                if (nFingers == 0) endTouchSession();
                break;

            case one:
                if (nFingers == 0) {
                    // Finger lifted.
                    if (pressing) {
                        endPress();
                        tapCount = 0;
                        endTouchSession();
                        break;
                    }

                    CGPoint cursor = currentCursorLocation();
                    float swipe = ABS(touchStartX - touchEndX) + ABS(touchStartY - touchEndY);
                    BOOL isTap = !physicalPress &&
                                 (now - touchStartTime) <= kTapMaxDuration &&
                                 swipe <= kTapMaxSwipe &&
                                 pointDistance(cursor, touchStartCursor) <= kClickSlop;
                    if (!isTap) {
                        tapCount = 0;
                        endTouchSession();
                        break;
                    }

                    // Same spot within the double-click interval -> next click in the series.
                    BOOL continues = tapCount > 0 &&
                                     (touchStartTime - lastTapTime) < gDoubleClickInterval &&
                                     pointDistance(touchStartCursor, lastTapPos) <= kClickSlop;
                    tapCount = continues ? tapCount + 1 : 1;
                    int64_t clickState = ((tapCount - 1) % 3) + 1;

                    postMouse(kCGEventLeftMouseDown, touchStartCursor, kCGMouseButtonLeft, clickState);
                    postMouse(kCGEventLeftMouseUp, touchStartCursor, kCGMouseButtonLeft, clickState);
                    lastTapTime = now;
                    lastTapPos = touchStartCursor;
                    endTouchSession();

                } else if (nFingers >= 2) {
                    endPress();
                    if (nFingers == 2 && !physicalPress && !injectedThisTouch) postRightClick();
                    tapCount = 0;
                    state = multi;

                } else {
                    // Still one finger.
                    touchEndX = data[0].normalized.pos.x;
                    touchEndY = data[0].normalized.pos.y;
                    CGPoint cursor = currentCursorLocation();

                    if (pressing) {
                        if (pointDistance(cursor, lastDragPos) > 0.5) {
                            postMouse(kCGEventLeftMouseDragged, cursor, kCGMouseButtonLeft, pressClickState);
                            lastDragPos = cursor;
                        }
                        break;
                    }

                    if (!followsTap || physicalPress) break;

                    // Finger sliding on the surface is a scroll, not a drag.
                    float swipe = ABS(touchStartX - touchEndX) + ABS(touchStartY - touchEndY);
                    if (swipe > kTapMaxSwipe) {
                        followsTap = NO;
                        tapCount = 0;
                        break;
                    }

                    // Held past tap duration, or mouse moved while touching -> it's a
                    // press-and-hold, not another tap. Press at the spot touched.
                    if ((now - touchStartTime) > kTapMaxDuration ||
                        pointDistance(cursor, touchStartCursor) > kClickSlop) {
                        pressClickState = ((tapCount - 1) % 3) + 1;
                        postMouse(kCGEventLeftMouseDown, touchStartCursor, kCGMouseButtonLeft, pressClickState);
                        pressing = YES;
                        injectedThisTouch = YES;
                        lastDragPos = touchStartCursor;
                        if (pointDistance(cursor, touchStartCursor) > 0.5) {
                            postMouse(kCGEventLeftMouseDragged, cursor, kCGMouseButtonLeft, pressClickState);
                            lastDragPos = cursor;
                        }
                    }
                }
                break;

            default:
                break;
        }
    }
    return 0;
}

@end
