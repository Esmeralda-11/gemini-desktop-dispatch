#import "CVirtualDisplayBridge.h"
#import <Foundation/Foundation.h>
#import <math.h>

@protocol GDDVDModeProto <NSObject>
- (nullable instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(CGFloat)refreshRate;
@end

@protocol GDDVDSettingsProto <NSObject>
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic, retain) NSArray *modes;
@end

@protocol GDDVDDescriptorProto <NSObject>
@property (nonatomic, retain) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (nonatomic, retain) dispatch_queue_t queue;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@protocol GDDVDDisplayProto <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

@interface GDDVirtualDisplayBox : NSObject
@property (nonatomic, strong, nullable) id<GDDVDDisplayProto> display;
@property (nonatomic, strong, nonnull) dispatch_queue_t queue;
@end

@implementation GDDVirtualDisplayBox
@end

static id _Nullable gdd_build_settings(uint32_t width, uint32_t height, double refreshRate, bool hiDPI) {
    @try {
        Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        if (!settingsCls || !modeCls
            || ![modeCls instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) {
            return nil;
        }
        CGFloat hz = (isfinite(refreshRate) && refreshRate >= 1.0 && refreshRate <= 240.0) ? (CGFloat)refreshRate : 60.0;
        id<GDDVDModeProto> mode1x = [((id<GDDVDModeProto>)[modeCls alloc]) initWithWidth:width height:height refreshRate:hz];
        if (!mode1x) { return nil; }
        NSMutableArray *modes = [NSMutableArray arrayWithObject:mode1x];
        id<GDDVDModeProto> mode2x = nil;
        if (hiDPI && width <= 3840 && height <= 2160) {
            mode2x = [((id<GDDVDModeProto>)[modeCls alloc]) initWithWidth:(width * 2u) height:(height * 2u) refreshRate:hz];
            if (mode2x) { [modes insertObject:mode2x atIndex:0]; }
        }
        id<GDDVDSettingsProto> settings = [[settingsCls alloc] init];
        if (!settings) { return nil; }
        if ([settings respondsToSelector:@selector(setHiDPI:)]) {
            [settings setHiDPI:((mode2x != nil) ? 1u : 0u)];
        }
        if (![settings respondsToSelector:@selector(setModes:)]) {
            return nil;
        }
        [settings setModes:modes];
        return settings;
    } @catch (NSException *ex) {
        (void)ex;
        return nil;
    }
}

bool gdd_vd_is_available(void) {
    @try {
        Class dispCls = NSClassFromString(@"CGVirtualDisplay");
        Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class setCls  = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        return dispCls && descCls && setCls && modeCls
            && [dispCls instancesRespondToSelector:@selector(initWithDescriptor:)]
            && [dispCls instancesRespondToSelector:@selector(applySettings:)]
            && [dispCls instancesRespondToSelector:@selector(displayID)]
            && [descCls instancesRespondToSelector:@selector(setName:)]
            && [descCls instancesRespondToSelector:@selector(setMaxPixelsWide:)]
            && [descCls instancesRespondToSelector:@selector(setMaxPixelsHigh:)]
            && [descCls instancesRespondToSelector:@selector(setSizeInMillimeters:)]
            && [descCls instancesRespondToSelector:@selector(setProductID:)]
            && [descCls instancesRespondToSelector:@selector(setVendorID:)]
            && [descCls instancesRespondToSelector:@selector(setSerialNum:)]
            && [setCls instancesRespondToSelector:@selector(setModes:)]
            && [modeCls instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)];
    } @catch (NSException *ex) {
        (void)ex;
        return false;
    }
}

GDDVirtualDisplayRef _Nullable gdd_vd_create(
    const char * _Nonnull name, uint32_t width, uint32_t height, double refreshRate, bool hiDPI,
    uint32_t productID, uint32_t vendorID, uint32_t serialNum,
    CGDirectDisplayID * _Nullable outDisplayID, const char * _Nullable * _Nullable outError
) {
    if (outDisplayID) { *outDisplayID = kCGNullDirectDisplay; }
    if (!gdd_vd_is_available()) {
        if (outError) { *outError = "CGVirtualDisplay runtime classes unavailable on this macOS build"; }
        return NULL;
    }
    if (width < 320u || height < 240u || width > 7680u || height > 4320u) {
        if (outError) { *outError = "Invalid virtual display dimensions (expected 320..7680 x 240..4320)"; }
        return NULL;
    }
    @autoreleasepool {
        @try {
            dispatch_queue_t serialQ = dispatch_queue_create("com.gdd.virtual-display.serial", DISPATCH_QUEUE_SERIAL);
            if (!serialQ) {
                if (outError) { *outError = "Failed to allocate serial dispatch queue for CGVirtualDisplay"; }
                return NULL;
            }
            Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
            Class dispCls = NSClassFromString(@"CGVirtualDisplay");
            if (!descCls || !dispCls || ![dispCls instancesRespondToSelector:@selector(initWithDescriptor:)]) {
                if (outError) { *outError = "CGVirtualDisplay runtime classes unavailable during allocation"; }
                return NULL;
            }
            id<GDDVDDescriptorProto> desc = [[descCls alloc] init];
            if (!desc) {
                if (outError) { *outError = "Failed to allocate CGVirtualDisplayDescriptor"; }
                return NULL;
            }
            NSString *resolvedName = [NSString stringWithUTF8String:(name ? name : "GDD Virtual Stage")] ?: @"GDD Virtual Stage";
            if ([desc respondsToSelector:@selector(setName:)]) {
                [desc setName:resolvedName];
            }
            uint32_t scale = hiDPI ? 2u : 1u;
            if ([desc respondsToSelector:@selector(setMaxPixelsWide:)]) {
                [desc setMaxPixelsWide:MAX(width * scale, 7680u)];
            }
            if ([desc respondsToSelector:@selector(setMaxPixelsHigh:)]) {
                [desc setMaxPixelsHigh:MAX(height * scale, 4320u)];
            }
            // Standard ~110 DPI physical dimensions in mm so WindowServer never sees an invalid 0x0 panel.
            if ([desc respondsToSelector:@selector(setSizeInMillimeters:)]) {
                [desc setSizeInMillimeters:CGSizeMake(fmax(100.0, ceil((double)width * 25.4 / 110.0)),
                                                      fmax(100.0, ceil((double)height * 25.4 / 110.0)))];
            }
            if ([desc respondsToSelector:@selector(setProductID:)]) {
                [desc setProductID:productID];
            }
            if ([desc respondsToSelector:@selector(setVendorID:)]) {
                [desc setVendorID:vendorID];
            }
            if ([desc respondsToSelector:@selector(setSerialNum:)]) {
                [desc setSerialNum:serialNum];
            }
            if ([desc respondsToSelector:@selector(setRedPrimary:)]) {
                [desc setRedPrimary:CGPointMake(0.6400, 0.3300)];
            }
            if ([desc respondsToSelector:@selector(setGreenPrimary:)]) {
                [desc setGreenPrimary:CGPointMake(0.3000, 0.6000)];
            }
            if ([desc respondsToSelector:@selector(setBluePrimary:)]) {
                [desc setBluePrimary:CGPointMake(0.1500, 0.0600)];
            }
            if ([desc respondsToSelector:@selector(setWhitePoint:)]) {
                [desc setWhitePoint:CGPointMake(0.3127, 0.3290)];
            }
            if ([desc respondsToSelector:@selector(setDispatchQueue:)]) {
                [desc setDispatchQueue:serialQ];
            } else if ([desc respondsToSelector:@selector(setQueue:)]) {
                [desc setQueue:serialQ];
            }

            id<GDDVDDisplayProto> display = [((id<GDDVDDisplayProto>)[dispCls alloc]) initWithDescriptor:desc];
            id settings = display ? gdd_build_settings(width, height, refreshRate, hiDPI) : nil;
            if (!display || !settings
                || ![display respondsToSelector:@selector(applySettings:)]
                || ![display respondsToSelector:@selector(displayID)]
                || ![display applySettings:settings]
                || [display displayID] == kCGNullDirectDisplay) {
                if (outError) { *outError = "Failed to instantiate or apply settings to CGVirtualDisplay"; }
                return NULL;
            }
            CGDirectDisplayID resolvedID = [display displayID];
            GDDVirtualDisplayBox *box = [[GDDVirtualDisplayBox alloc] init];
            if (!box) {
                if (outError) { *outError = "Failed to allocate GDDVirtualDisplayBox"; }
                return NULL;
            }
            box.display = display;
            box.queue = serialQ;
            if (outDisplayID) { *outDisplayID = resolvedID; }
            return (GDDVirtualDisplayRef)CFBridgingRetain(box);
        } @catch (NSException *ex) {
            (void)ex;
            if (outDisplayID) { *outDisplayID = kCGNullDirectDisplay; }
            if (outError) { *outError = "ObjC exception thrown while creating CGVirtualDisplay"; }
            return NULL;
        }
    }
}

bool gdd_vd_reconfigure(
    GDDVirtualDisplayRef _Nonnull handle, uint32_t width, uint32_t height,
    double refreshRate, bool hiDPI, const char * _Nullable * _Nullable outError
) {
    if (!handle || width < 320u || height < 240u || width > 7680u || height > 4320u) {
        if (outError) { *outError = "Invalid handle or dimensions for virtual display reconfigure"; }
        return false;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) {
                if (outError) { *outError = "Invalid GDDVirtualDisplayBox handle during reconfigure"; }
                return false;
            }
            id settings = gdd_build_settings(width, height, refreshRate, hiDPI);
            if (!settings) {
                if (outError) { *outError = "Failed to build CGVirtualDisplaySettings during reconfigure"; }
                return false;
            }
            __block BOOL applied = NO;
            __block BOOL caughtInBlock = NO;
            dispatch_sync(box.queue, ^{
                @try {
                    id<GDDVDDisplayProto> disp = box.display;
                    if (disp && [disp respondsToSelector:@selector(applySettings:)]) {
                        applied = [disp applySettings:settings];
                    }
                } @catch (NSException *ex) {
                    (void)ex;
                    caughtInBlock = YES;
                    applied = NO;
                }
            });
            if (caughtInBlock) {
                if (outError) { *outError = "ObjC exception thrown inside CGVirtualDisplay applySettings"; }
                return false;
            }
            if (!applied) {
                if (outError) { *outError = "CGVirtualDisplay applySettings failed during reconfigure"; }
                return false;
            }
            return true;
        } @catch (NSException *ex) {
            (void)ex;
            if (outError) { *outError = "ObjC exception thrown during CGVirtualDisplay reconfigure"; }
            return false;
        }
    }
}

CGDirectDisplayID gdd_vd_display_id(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) { return kCGNullDirectDisplay; }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) { return kCGNullDirectDisplay; }
            __block CGDirectDisplayID resolved = kCGNullDirectDisplay;
            dispatch_sync(box.queue, ^{
                @try {
                    id<GDDVDDisplayProto> disp = box.display;
                    if (disp && [disp respondsToSelector:@selector(displayID)]) {
                        resolved = [disp displayID];
                    }
                } @catch (NSException *ex) {
                    (void)ex;
                    resolved = kCGNullDirectDisplay;
                }
            });
            return resolved;
        } @catch (NSException *ex) {
            (void)ex;
            return kCGNullDirectDisplay;
        }
    }
}

void gdd_vd_destroy(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) { return; }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (GDDVirtualDisplayBox *)CFBridgingRelease(handle);
            if (box && box.queue) {
                dispatch_sync(box.queue, ^{
                    @try {
                        box.display = nil;
                    } @catch (NSException *ex) {
                        (void)ex;
                    }
                });
            }
        } @catch (NSException *ex) {
            (void)ex;
        }
    }
}
