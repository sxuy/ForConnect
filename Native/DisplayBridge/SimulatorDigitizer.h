#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN
/// Scoped to a booted CoreSimulator device in the current user's default set.
NS_SWIFT_SENDABLE
@interface FCSimulatorDigitizer : NSObject
@property (atomic, readonly, getter=isInterrupted) BOOL interrupted;
- (nullable instancetype)initWithDeviceID:(NSUUID *)deviceID developerDirectory:(NSString *)directory;
- (void)pressHome;
- (void)sendPhase:(NSUInteger)phase point:(CGPoint)point otherPoint:(CGPoint)other hasOther:(BOOL)hasOther;
@end
NS_ASSUME_NONNULL_END
