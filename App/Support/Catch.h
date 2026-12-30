#import <Foundation/Foundation.h>

/// Runs the block. Returns the exception when Apple's camera code throws one, so the app can show it and go on.
NSException *_Nullable AKCatch(NS_NOESCAPE void (^_Nonnull block)(void));

#import "LongWork.h"
