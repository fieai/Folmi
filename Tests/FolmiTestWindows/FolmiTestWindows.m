#import <AppKit/AppKit.h>
#import <objc/runtime.h>

// App tests order windows in so views lay out, draw and take key focus, and the app code under test opens its own
// sheets, popovers and panels. In the test process every window is kept transparent, unanimated and, unless it hangs off
// another window, far off every screen, so a test run never flashes windows at the user. Screen reads render the layer
// tree, so they do not depend on what the window server shows.
static void FolmiKeepOffScreen(NSWindow *window) {
    window.animationBehavior = NSWindowAnimationBehaviorNone;
    window.alphaValue = 0;
    if (window.sheetParent == nil && window.parentWindow == nil) [window setFrameOrigin:NSMakePoint(-100000, -100000)];
}

@implementation NSWindow (FolmiTestWindows)

+ (void)load {
    // No zoom or fade when windows open and close, sheets included.
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"NSAutomaticWindowAnimationsEnabled": @NO}];
    method_exchangeImplementations(class_getInstanceMethod(self, @selector(orderWindow:relativeTo:)),
                                   class_getInstanceMethod(self, @selector(folmiTest_orderWindow:relativeTo:)));
    method_exchangeImplementations(class_getInstanceMethod(self, @selector(orderFrontRegardless)),
                                   class_getInstanceMethod(self, @selector(folmiTest_orderFrontRegardless)));
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillBeginSheetNotification object:nil queue:nil
                                                  usingBlock:^(NSNotification *note) {
        NSWindow *sheet = [note.object attachedSheet];
        if (sheet) FolmiKeepOffScreen(sheet);
    }];
}

- (void)folmiTest_orderWindow:(NSWindowOrderingMode)place relativeTo:(NSInteger)other {
    if (place != NSWindowOut) FolmiKeepOffScreen(self);
    [self folmiTest_orderWindow:place relativeTo:other];
    if (place != NSWindowOut) self.alphaValue = 0;
}

- (void)folmiTest_orderFrontRegardless {
    FolmiKeepOffScreen(self);
    [self folmiTest_orderFrontRegardless];
    self.alphaValue = 0;
}

@end
