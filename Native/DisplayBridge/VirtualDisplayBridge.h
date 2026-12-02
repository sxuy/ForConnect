#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Private APIs are confined to this bridge. Never call display mutation during
/// automated tests: these operations affect the user's actual WindowServer.
@interface VirtualDisplayBridge : NSObject
@property(nonatomic, readonly) BOOL available;
@property(nonatomic, readonly) BOOL physicalControlAvailable;
@property(nonatomic, readonly) uint32_t displayID;
@property(nonatomic, readonly) BOOL physicalDisplaysDisabled;
- (nullable NSString *)createWidth:(uint32_t)width height:(uint32_t)height hiDPI:(BOOL)hiDPI NS_SWIFT_NAME(create(width:height:hiDPI:));
/// Call after WindowServer publishes the virtual screen and before rebinding capture.
- (nullable NSString *)ensureRequestedMode;
- (nullable NSString *)deactivatePhysicalDisplays;
- (nullable NSString *)restorePhysicalDisplays;
- (void)destroy;
@end
NS_ASSUME_NONNULL_END
