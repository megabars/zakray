#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Owns one 1920 × 1080 macOS desktop until invalidation or deallocation.
@interface SSDisplay : NSObject
+ (nullable instancetype)createWithError:(NSError **)error NS_SWIFT_NAME(create());
@property (nonatomic, readonly) uint32_t displayID;
- (void)invalidate;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
