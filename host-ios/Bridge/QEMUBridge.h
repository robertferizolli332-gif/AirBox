#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <IOSurface/IOSurfaceObjC.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface QEMUBridge : NSObject

+ (QEMUBridge *)shared;

@property (nonatomic, readonly, nullable) IOSurfaceRef framebufferSurface;
@property (nonatomic, readonly) BOOL isHypervisorSupported;
@property (nonatomic, readonly) BOOL isRunning;

- (BOOL)consumeDirtyFrame;
- (void)startVMWithIPSWPath:(NSString *)ipswPath
                rootfsPath:(NSString *)rootfsPath
                 memoryMB:(NSUInteger)memoryMB NS_SWIFT_NAME(startVM(ipswPath:rootfsPath:memoryMB:));
- (void)stopVM;
- (void)sendHIDEventWithType:(uint8_t)type
                          dx:(int16_t)dx
                          dy:(int16_t)dy
                     buttons:(uint8_t)buttons NS_SWIFT_NAME(sendHIDEvent(type:dx:dy:buttons:));

@end

NS_ASSUME_NONNULL_END
