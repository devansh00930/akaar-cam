#import "Catch.h"

NSException *_Nullable AKCatch(NS_NOESCAPE void (^_Nonnull block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}
