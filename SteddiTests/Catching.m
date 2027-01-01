#import "Catching.h"
#import <objc/runtime.h>
NSException *Catching(NS_NOESCAPE void (^work)(void)) {
    @try { work(); } @catch (NSException *found) { return found; }
    return nil;
}

void AnswerMissing(Class type) {
    SEL ask = @selector(methodSignatureForSelector:), act = @selector(forwardInvocation:);
    NSMethodSignature *(*original)(id, SEL, SEL) = (void *)class_getMethodImplementation(type, ask);
    class_replaceMethod(type, ask, imp_implementationWithBlock(^NSMethodSignature *(id me, SEL wanted) {
        NSMethodSignature *known = original(me, ask, wanted);
        if (known) return known;
        NSMutableString *types = [NSMutableString stringWithString:@"Q@:"];
        for (const char *c = sel_getName(wanted); *c; c++) if (*c == ':') [types appendString:@"@"];
        return [NSMethodSignature signatureWithObjCTypes:types.UTF8String];
    }), "@@::");
    class_replaceMethod(type, act, imp_implementationWithBlock(^(id me, NSInvocation *call) {
        printf("CARDS answered with zero: -[%s %s]\n", class_getName(type), sel_getName(call.selector));
        unsigned long long zero = 0;
        if (call.methodSignature.methodReturnLength == sizeof zero) [call setReturnValue:&zero];
    }), "v@:@");
}
