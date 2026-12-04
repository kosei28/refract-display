#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Safe runtime wrapper around macOS private CGVirtualDisplay APIs.
@interface RDVirtualDisplayHandle : NSObject

@property (nonatomic, readonly) CGDirectDisplayID displayID;

+ (BOOL)isSupported;

- (nullable instancetype)initWithName:(NSString *)name
                         logicalWidth:(uint32_t)logicalWidth
                        logicalHeight:(uint32_t)logicalHeight
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                            productID:(uint32_t)productID
                         serialNumber:(uint32_t)serialNumber
                     sizeInMillimeters:(CGSize)sizeInMillimeters;

- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
