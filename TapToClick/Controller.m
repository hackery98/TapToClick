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

double touchStartTime;

typedef NS_ENUM (NSInteger, TouchType) {
    zero,
    one,
    two,
    multi
};
TouchType state = zero;
float touchStartX, touchEndX;
float touchStartY, touchEndY;
double lastClickTime = 0;

// A real button press happened during this touch -> macOS already delivered the
// click, so we must not synthesize our own (that would double it).
BOOL physicalPress = NO;
// We have posted a synthetic event in this touch; once true, CGEventSourceButtonState
// may reflect our own injected button, so stop treating it as a physical press.
BOOL injectedThisTouch = NO;

// Selection drag mode state
BOOL selectionDragMode = NO;
BOOL pendingDoubleClickDrag = NO; // After double-tap, keep finger-down to extend selection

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

// Helper: get current cursor location without leaking the event
static inline CGPoint currentCursorLocation(void) {
    CGEventRef ev = CGEventCreate(NULL);
    CGPoint p = CGEventGetLocation(ev);
    CFRelease(ev);
    return p;
}

// Helper: end selection drag cleanly
static inline void endSelectionDrag(void) {
    if (!selectionDragMode) return;
    CGPoint p = currentCursorLocation();
    CGEventRef mouseUp = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseUp, p, kCGMouseButtonLeft);
    CGEventPost(kCGHIDEventTap, mouseUp);
    CFRelease(mouseUp);
    selectionDragMode = NO;
    pendingDoubleClickDrag = NO;
}

// Reset per-touch state when a finger session ends.
static inline void endTouchSession(void) {
    state = zero;
    touchStartTime = 0;
    physicalPress = NO;
    injectedThisTouch = NO;
}

// Touch callback - handles tap, double-tap, and drag selection
int touchCallback(MTDeviceRef device, Finger* data, int nFingers, double timestamp,
                  int frame)
{
    @autoreleasepool {

        if (gResetState) {
            gResetState = NO;
            endSelectionDrag();
            endTouchSession();
            pendingDoubleClickDrag = NO;
        }

        // Host clock, not the device timestamp (which restarts after sleep).
        double now = hostNow();

        // A real press of either button means the OS is already producing the
        // click; remember it so we don't synthesize a duplicate on lift. Only
        // sample while we have not injected anything, otherwise our own synthetic
        // button would register as a "physical" press.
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
                    Finger* f = &data[0];
                    touchStartX = f->normalized.pos.x;
                    touchStartY = f->normalized.pos.y;
                    touchEndX = touchStartX;
                    touchEndY = touchStartY;

                    // If a double-tap just happened and finger landed again quickly,
                    // start a double-click-drag (extend word selection).
                    if (pendingDoubleClickDrag && !physicalPress && (now - lastClickTime) < 0.4f) {
                        CGPoint p = currentCursorLocation();
                        // Send second mouseDown with clickState=2 to start word-wise drag
                        CGEventRef md = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, p, kCGMouseButtonLeft);
                        CGEventSetIntegerValueField(md, kCGMouseEventClickState, 2);
                        CGEventPost(kCGHIDEventTap, md);
                        CFRelease(md);
                        selectionDragMode = YES;
                        injectedThisTouch = YES;
                    }
                    pendingDoubleClickDrag = NO;
                }
                else if (nFingers == 2) {
                    // Two fingers = right click
                    if (!physicalPress) {
                        CGPoint p = currentCursorLocation();
                        CGEventRef clickEvent = CGEventCreateMouseEvent(NULL, kCGEventRightMouseDown, p, kCGMouseButtonRight);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CGEventSetType(clickEvent, kCGEventRightMouseUp);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CFRelease(clickEvent);
                    }
                    state = multi;
                } else if (nFingers > 2) {
                    state = multi;
                }
                break;

            case multi:
                if (nFingers == 0) {
                    endSelectionDrag();
                    endTouchSession();
                }
                break;

            case one:
                if (nFingers == 0) {
                    // Finger lifted
                    double deltaTime = now - touchStartTime;

                    // If we were in drag mode, just end it
                    if (selectionDragMode) {
                        endSelectionDrag();
                        endTouchSession();
                        break;
                    }

                    // A real physical click already fired; don't add our own.
                    if (physicalPress) {
                        endTouchSession();
                        break;
                    }

                    // Quick tap detection (not a long press or swipe)
                    if (deltaTime > 0.3f) {
                        endTouchSession();
                        break;
                    }

                    float deltaSwipe = ABS(touchStartX - touchEndX) + ABS(touchStartY - touchEndY);
                    if (deltaSwipe > 0.1f) {
                        endTouchSession();
                        break;
                    }

                    // It's a valid tap - send click event
                    CGPoint pointerLocation = currentCursorLocation();
                    bool isDoubleClick = (now - lastClickTime) < 0.3f;
                    lastClickTime = now;

                    if (isDoubleClick) {
                        // Double tap -> double click (selects word); allow finger to land
                        // again to extend the selection word-by-word.
                        CGEventRef clickEvent = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pointerLocation, kCGMouseButtonLeft);
                        CGEventSetIntegerValueField(clickEvent, kCGMouseEventClickState, 2);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CGEventSetType(clickEvent, kCGEventLeftMouseUp);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CFRelease(clickEvent);
                        pendingDoubleClickDrag = YES;
                    } else {
                        // Single tap -> single click (caret placement)
                        CGEventRef clickEvent = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown, pointerLocation, kCGMouseButtonLeft);
                        CGEventSetIntegerValueField(clickEvent, kCGMouseEventClickState, 1);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CGEventSetType(clickEvent, kCGEventLeftMouseUp);
                        CGEventSetIntegerValueField(clickEvent, kCGMouseEventClickState, 1);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CFRelease(clickEvent);
                    }

                    endTouchSession();

                } else if (nFingers == 2) {
                    // Switch to two fingers = right click
                    endSelectionDrag();
                    if (!physicalPress) {
                        CGPoint p = currentCursorLocation();
                        CGEventRef clickEvent = CGEventCreateMouseEvent(NULL, kCGEventRightMouseDown, p, kCGMouseButtonRight);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CGEventSetType(clickEvent, kCGEventRightMouseUp);
                        CGEventPost(kCGHIDEventTap, clickEvent);
                        CFRelease(clickEvent);
                    }
                    state = multi;

                } else if (nFingers > 2) {
                    endSelectionDrag();
                    state = multi;

                } else {
                    // Still one finger - update position and check for drag
                    Finger* f = &data[0];
                    touchEndX = f->normalized.pos.x;
                    touchEndY = f->normalized.pos.y;

                    double deltaTime = now - touchStartTime;
                    float deltaMove = ABS(touchStartX - touchEndX) + ABS(touchStartY - touchEndY);

                    // Enter drag mode if: held long enough AND moved enough, and the
                    // user isn't already physically holding the button down.
                    // Use the cursor position the OS is tracking (which follows the finger).
                    if (!selectionDragMode && !physicalPress && deltaTime > 0.15f && deltaMove > 0.03f) {
                        selectionDragMode = YES;
                        injectedThisTouch = YES;
                        CGPoint p = currentCursorLocation();
                        CGEventRef mouseDown = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDown,
                                                                       p, kCGMouseButtonLeft);
                        CGEventSetIntegerValueField(mouseDown, kCGMouseEventClickState, 1);
                        CGEventPost(kCGHIDEventTap, mouseDown);
                        CFRelease(mouseDown);
                    }

                    // If in drag mode, send drag events following the cursor
                    if (selectionDragMode) {
                        CGPoint p = currentCursorLocation();
                        CGEventRef dragEvent = CGEventCreateMouseEvent(NULL, kCGEventLeftMouseDragged,
                                                                       p, kCGMouseButtonLeft);
                        CGEventPost(kCGHIDEventTap, dragEvent);
                        CFRelease(dragEvent);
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
