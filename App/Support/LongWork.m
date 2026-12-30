#import "LongWork.h"
#import <BackgroundTasks/BackgroundTasks.h>
#import <objc/message.h>

@interface AKLongWork ()
@property (nonatomic, strong) BGTask *task;
@property (nonatomic) BOOL isFinished;
@end

@implementation AKLongWork

+ (Class)requestClass {
    Class found = NSClassFromString(@"BGContinuedProcessingTaskRequest");
    return [found instancesRespondToSelector:NSSelectorFromString(@"initWithIdentifier:title:subtitle:")] ? found : Nil;
}

+ (BOOL)isAvailable { return [self requestClass] != Nil; }

+ (NSString *)startWithIdentifier:(NSString *)identifier title:(NSString *)title subtitle:(NSString *)subtitle
                            began:(void (^)(AKLongWork *))began expired:(void (^)(AKLongWork *))expired {
    Class requestClass = [self requestClass];
    if (!requestClass) { return @"needs iOS 26"; }
    @try {
        BOOL accepted = [BGTaskScheduler.sharedScheduler registerForTaskWithIdentifier:identifier usingQueue:dispatch_get_main_queue()
                                                                         launchHandler:^(BGTask *task) {
            AKLongWork *work = [AKLongWork new];
            work.task = task;
            __weak AKLongWork *weakWork = work;
            task.expirationHandler = ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    AKLongWork *now = weakWork;
                    if (now) { expired(now); }
                });
            };
            began(work);
        }];
        if (!accepted) { return @"identifier not allowed"; }
        id request = ((id (*)(id, SEL, NSString *, NSString *, NSString *))objc_msgSend)(
            [requestClass alloc], NSSelectorFromString(@"initWithIdentifier:title:subtitle:"), identifier, title, subtitle);
        if (!request) { return @"no request"; }
        NSError *error = nil;
        if (![BGTaskScheduler.sharedScheduler submitTaskRequest:request error:&error]) {
            return [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
        }
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name;
    }
}

+ (void)cancel:(NSString *)identifier { [BGTaskScheduler.sharedScheduler cancelTaskRequestWithIdentifier:identifier]; }

- (void)setDone:(int64_t)done of:(int64_t)total {
    if (![self.task conformsToProtocol:@protocol(NSProgressReporting)]) { return; }
    NSProgress *progress = ((id<NSProgressReporting>)self.task).progress;
    progress.totalUnitCount = total;
    progress.completedUnitCount = done;
}

- (void)setTitle:(NSString *)title subtitle:(NSString *)subtitle {
    SEL update = NSSelectorFromString(@"updateTitle:subtitle:");
    if ([self.task respondsToSelector:update]) {
        ((void (*)(id, SEL, NSString *, NSString *))objc_msgSend)(self.task, update, title, subtitle);
    }
}

- (void)finish:(BOOL)success {
    if (self.isFinished) { return; }
    self.isFinished = YES;
    [self.task setTaskCompletedWithSuccess:success];
}

@end
