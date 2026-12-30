#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Work that goes on when the app is closed or the phone is locked (iOS 26 and later, "continued processing").
/// iOS shows its progress. Made with names that are looked up when the app runs, so it builds with older Xcodes too.
@interface AKLongWork : NSObject

@property (class, readonly) BOOL isAvailable;

/// Asks iOS for time. Call it while the app is open. Each identifier may be used only once.
/// Both blocks run on the main queue. Returns the reason when iOS refuses.
+ (nullable NSString *)startWithIdentifier:(NSString *)identifier
                                     title:(NSString *)title
                                  subtitle:(NSString *)subtitle
                                     began:(void (^)(AKLongWork *work))began
                                   expired:(void (^)(AKLongWork *work))expired;

+ (void)cancel:(NSString *)identifier;
- (void)setDone:(int64_t)done of:(int64_t)total;
- (void)setTitle:(NSString *)title subtitle:(NSString *)subtitle;
- (void)finish:(BOOL)success;

@end

NS_ASSUME_NONNULL_END
