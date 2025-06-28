#import <Cocoa/Cocoa.h>

@interface Controller : NSObject {
}

@property (strong, nonatomic) NSTimer *restartTimer;

- (void)start;

@end