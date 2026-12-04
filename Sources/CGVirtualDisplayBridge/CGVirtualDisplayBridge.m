#import "CGVirtualDisplayBridge.h"

@interface RDVirtualDisplayHandle ()
@property (nonatomic, strong, nullable) id rawDisplay;
@property (nonatomic, strong) dispatch_queue_t displayQueue;
@end

// Private ObjC declarations for message sends (resolved via NSClassFromString at runtime)
@interface NSObject (RDPrivateCGVirtualDisplay)
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;

- (void)setQueue:(dispatch_queue_t)queue;
- (void)setName:(NSString *)name;
- (void)setMaxPixelsWide:(uint32_t)width;
- (void)setMaxPixelsHigh:(uint32_t)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setVendorID:(uint32_t)vendorID;
- (void)setProductID:(uint32_t)productID;
- (void)setSerialNum:(uint32_t)serialNum;
- (void)setRedPrimary:(CGPoint)point;
- (void)setGreenPrimary:(CGPoint)point;
- (void)setBluePrimary:(CGPoint)point;
- (void)setWhitePoint:(CGPoint)point;

- (void)setHiDPI:(uint32_t)hiDPI;
- (void)setModes:(NSArray *)modes;
@end

@implementation RDVirtualDisplayHandle

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                         logicalWidth:(uint32_t)logicalWidth
                        logicalHeight:(uint32_t)logicalHeight
                          refreshRate:(double)refreshRate
                                hiDPI:(BOOL)hiDPI
                            productID:(uint32_t)productID
                         serialNumber:(uint32_t)serialNumber
                     sizeInMillimeters:(CGSize)sizeInMillimeters {
    self = [super init];
    if (!self) return nil;

    if (![RDVirtualDisplayHandle isSupported]) {
        return nil;
    }

    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");

    _displayQueue = dispatch_queue_create("local.kosei.refractdisplay.virtualdisplay", DISPATCH_QUEUE_SERIAL);

    uint32_t pixelScale = hiDPI ? 2 : 1;
    uint32_t maxWide = logicalWidth * pixelScale;
    uint32_t maxHigh = logicalHeight * pixelScale;

    id descriptor = [[descriptorClass alloc] init];
    [descriptor setQueue:_displayQueue];
    [descriptor setName:name];
    [descriptor setMaxPixelsWide:maxWide];
    [descriptor setMaxPixelsHigh:maxHigh];
    [descriptor setSizeInMillimeters:sizeInMillimeters];
    [descriptor setVendorID:0x5246];   // 'RF'
    [descriptor setProductID:productID];
    [descriptor setSerialNum:serialNumber];

    // Standard sRGB chromaticity primaries
    [descriptor setRedPrimary:CGPointMake(0.64, 0.33)];
    [descriptor setGreenPrimary:CGPointMake(0.30, 0.60)];
    [descriptor setBluePrimary:CGPointMake(0.15, 0.06)];
    [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];

    id display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        return nil;
    }

    id mode = [[modeClass alloc] initWithWidth:logicalWidth height:logicalHeight refreshRate:refreshRate];
    if (!mode) {
        return nil;
    }

    id settings = [[settingsClass alloc] init];
    [settings setHiDPI:(hiDPI ? 1 : 0)];
    [settings setModes:@[mode]];

    BOOL applied = [display applySettings:settings];
    if (!applied) {
        return nil;
    }

    _rawDisplay = display;
    _displayID = [display displayID];
    if (_displayID == kCGNullDirectDisplay) {
        _rawDisplay = nil;
        return nil;
    }

    return self;
}

- (void)invalidate {
    _rawDisplay = nil;
    _displayID = kCGNullDirectDisplay;
}

- (void)dealloc {
    _rawDisplay = nil;
}

@end
