#import "CVirtualDisplayBridge.h"
#import <objc/message.h>

@protocol PSCGVirtualDisplayModeProtocol <NSObject>
- (instancetype)initWithWidth:(unsigned int)width
                       height:(unsigned int)height
                  refreshRate:(double)refreshRate;
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
@end

@protocol PSCGVirtualDisplaySettingsProtocol <NSObject>
- (instancetype)init;
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic) unsigned int rotation;
@property (retain, nonatomic) NSArray *modes;
@end

@protocol PSCGVirtualDisplayDescriptorProtocol <NSObject>
- (instancetype)init;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int serialNum;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@protocol PSCGVirtualDisplayProtocol <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

@implementation PSVirtualDisplayModeSpec

- (instancetype)initWithWidth:(uint32_t)width
                       height:(uint32_t)height
                  refreshRate:(double)refreshRate {
    self = [super init];
    if (self) {
        _width = width;
        _height = height;
        _refreshRate = refreshRate;
    }
    return self;
}

@end

@implementation PSVirtualDisplayHandle {
    id<PSCGVirtualDisplayProtocol> _Nullable _virtualDisplay;
}

+ (BOOL)isRuntimeSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil;
}

- (nullable instancetype)initWithName:(NSString *)name
                             vendorID:(uint32_t)vendorID
                            productID:(uint32_t)productID
                         serialNumber:(uint32_t)serialNumber
                        maxPixelsWide:(uint32_t)maxPixelsWide
                        maxPixelsHigh:(uint32_t)maxPixelsHigh
                    sizeInMillimeters:(CGSize)sizeInMillimeters
                                queue:(dispatch_queue_t)queue {
    self = [super init];
    if (!self) {
        return nil;
    }
    if (![PSVirtualDisplayHandle isRuntimeSupported]) {
        return nil;
    }

    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");

    id<PSCGVirtualDisplayDescriptorProtocol> descriptor =
        [(id<PSCGVirtualDisplayDescriptorProtocol>)[descriptorClass alloc] init];
    descriptor.name = [name copy];
    descriptor.vendorID = vendorID;
    descriptor.productID = productID;
    descriptor.serialNum = serialNumber;
    descriptor.maxPixelsWide = maxPixelsWide;
    descriptor.maxPixelsHigh = maxPixelsHigh;
    descriptor.sizeInMillimeters = sizeInMillimeters;
    descriptor.redPrimary = CGPointMake(0.6800, 0.3200);
    descriptor.greenPrimary = CGPointMake(0.2650, 0.6900);
    descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
    if ([descriptor respondsToSelector:@selector(setDispatchQueue:)]) {
        [descriptor setDispatchQueue:queue];
    }

    id<PSCGVirtualDisplayProtocol> instance =
        [(id<PSCGVirtualDisplayProtocol>)[displayClass alloc] initWithDescriptor:descriptor];
    if (!instance || instance.displayID == 0) {
        return nil;
    }

    _virtualDisplay = instance;
    _displayName = [name copy];
    return self;
}

- (CGDirectDisplayID)displayID {
    id<PSCGVirtualDisplayProtocol> current = _virtualDisplay;
    return current ? (CGDirectDisplayID)current.displayID : kCGNullDirectDisplay;
}

- (BOOL)applyHiDPI:(BOOL)hiDPI
             modes:(NSArray<PSVirtualDisplayModeSpec *> *)modeSpecs {
    id<PSCGVirtualDisplayProtocol> current = _virtualDisplay;
    if (!current) {
        return NO;
    }

    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!modeClass || !settingsClass) {
        return NO;
    }

    NSMutableArray *nativeModes = [NSMutableArray arrayWithCapacity:modeSpecs.count];
    for (PSVirtualDisplayModeSpec *spec in modeSpecs) {
        id<PSCGVirtualDisplayModeProtocol> modeObj =
            [(id<PSCGVirtualDisplayModeProtocol>)[modeClass alloc] initWithWidth:spec.width
                                                                          height:spec.height
                                                                     refreshRate:spec.refreshRate];
        if (modeObj) {
            [nativeModes addObject:modeObj];
        }
    }

    id<PSCGVirtualDisplaySettingsProtocol> settings =
        [(id<PSCGVirtualDisplaySettingsProtocol>)[settingsClass alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    settings.rotation = 0;
    settings.modes = nativeModes;

    return [current applySettings:settings];
}

- (void)invalidate {
    _virtualDisplay = nil;
}

- (void)dealloc {
    _virtualDisplay = nil;
}

@end
