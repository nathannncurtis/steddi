#import <Foundation/Foundation.h>
NSException *_Nullable Catching(NS_NOESCAPE void (^_Nonnull work)(void));
/// Answers zero, and says so, for messages the class has no code for. Asking whether it responds still says no.
void AnswerMissing(Class _Nonnull type);
