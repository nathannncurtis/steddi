#import "Catching.h"
NSException *Catching(NS_NOESCAPE void (^work)(void)) {
    @try { work(); } @catch (NSException *found) { return found; }
    return nil;
}
