#import "CVirtualDisplayBridge.h"
#import <Foundation/Foundation.h>
#import <math.h>
#import <stdlib.h>

static const char kGDDVirtualDisplayQueueSpecificKey = 1;
static const uint32_t kGDDMinReasonableMaxPixelsWide = 2560u;
static const uint32_t kGDDMinReasonableMaxPixelsHigh = 1600u;
static const uint32_t kGDDHardCapPixelsWide = 7680u;
static const uint32_t kGDDHardCapPixelsHigh = 4320u;

@protocol GDDVDModeProto <NSObject>
- (nullable instancetype)initWithWidth:(unsigned int)width
                                height:(unsigned int)height
                           refreshRate:(CGFloat)refreshRate;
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
@property (nonatomic, copy, nullable) void (^terminationHandler)(id _Nullable, id _Nullable);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
- (void)setTerminationHandler:(void (^ _Nullable)(id _Nullable, id _Nullable))terminationHandler;
@end

@protocol GDDVDDisplayProto <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

@interface GDDVirtualDisplayBox : NSObject
@property (nonatomic, strong, nullable) id<GDDVDDisplayProto> display;
@property (nonatomic, strong, nonnull) dispatch_queue_t queue;
@property (nonatomic, assign, nonnull) void *queueToken;
@property (nonatomic, assign) CGDirectDisplayID cachedDisplayID;
@property (nonatomic, assign) uint32_t maxPixelsWide;
@property (nonatomic, assign) uint32_t maxPixelsHigh;
@property (nonatomic, assign) BOOL terminated;
@property (nonatomic, assign, nullable) GDDVirtualDisplayTerminationCallback terminationCallback;
@property (nonatomic, assign, nullable) void *terminationContext;
@end

@implementation GDDVirtualDisplayBox
@end

static void gdd_sync_on_box_queue(GDDVirtualDisplayBox * _Nonnull box, dispatch_block_t _Nonnull work) {
    if (!box.queue) {
        return;
    }
    void *currentToken = dispatch_get_specific(&kGDDVirtualDisplayQueueSpecificKey);
    if (currentToken != NULL && currentToken == box.queueToken) {
        work();
    } else {
        dispatch_sync(box.queue, work);
    }
}

static uint32_t gdd_compute_max_pixels_wide(uint32_t width, uint32_t scale) {
    uint32_t scaled = width * scale;
    uint32_t target = MAX(scaled, kGDDMinReasonableMaxPixelsWide);
    return MIN(target, kGDDHardCapPixelsWide);
}

static uint32_t gdd_compute_max_pixels_high(uint32_t height, uint32_t scale) {
    uint32_t scaled = height * scale;
    uint32_t target = MAX(scaled, kGDDMinReasonableMaxPixelsHigh);
    return MIN(target, kGDDHardCapPixelsHigh);
}

static id _Nullable gdd_build_settings(uint32_t width, uint32_t height, double refreshRate, bool hiDPI) {
    @try {
        Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        if (!settingsCls || !modeCls
            || ![modeCls instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) {
            return nil;
        }
        CGFloat hz = (isfinite(refreshRate) && refreshRate >= 1.0 && refreshRate <= 240.0)
            ? (CGFloat)refreshRate
            : 60.0;
        id<GDDVDModeProto> mode1x = [((id<GDDVDModeProto>)[modeCls alloc]) initWithWidth:width
                                                                                  height:height
                                                                             refreshRate:hz];
        if (!mode1x) {
            return nil;
        }
        NSMutableArray *modes = [NSMutableArray arrayWithObject:mode1x];
        id<GDDVDModeProto> mode2x = nil;
        if (hiDPI && width <= 3840u && height <= 2160u) {
            mode2x = [((id<GDDVDModeProto>)[modeCls alloc]) initWithWidth:(width * 2u)
                                                                   height:(height * 2u)
                                                              refreshRate:hz];
            if (mode2x) {
                [modes insertObject:mode2x atIndex:0];
            }
        }
        id<GDDVDSettingsProto> settings = [[settingsCls alloc] init];
        if (!settings) {
            return nil;
        }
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
        Class setCls = NSClassFromString(@"CGVirtualDisplaySettings");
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
    const char * _Nonnull name,
    uint32_t width,
    uint32_t height,
    double refreshRate,
    bool hiDPI,
    uint32_t productID,
    uint32_t vendorID,
    uint32_t serialNum,
    CGDirectDisplayID * _Nullable outDisplayID,
    const char * _Nullable * _Nullable outError
) {
    if (outDisplayID) {
        *outDisplayID = kCGNullDirectDisplay;
    }
    if (!gdd_vd_is_available()) {
        if (outError) {
            *outError = "CGVirtualDisplay runtime classes unavailable on this macOS build";
        }
        return NULL;
    }
    if (width < 320u || height < 240u || width > kGDDHardCapPixelsWide || height > kGDDHardCapPixelsHigh) {
        if (outError) {
            *outError = "Invalid virtual display dimensions (expected 320..7680 x 240..4320)";
        }
        return NULL;
    }
    @autoreleasepool {
        @try {
            dispatch_queue_t serialQ = dispatch_queue_create("com.gdd.virtual-display.serial", DISPATCH_QUEUE_SERIAL);
            if (!serialQ) {
                if (outError) {
                    *outError = "Failed to allocate serial dispatch queue for CGVirtualDisplay";
                }
                return NULL;
            }
            void *queueToken = malloc(1);
            if (!queueToken) {
                if (outError) {
                    *outError = "Failed to allocate queue specificity token";
                }
                return NULL;
            }
            GDDVirtualDisplayBox *box = [[GDDVirtualDisplayBox alloc] init];
            if (!box) {
                free(queueToken);
                if (outError) {
                    *outError = "Failed to allocate GDDVirtualDisplayBox";
                }
                return NULL;
            }
            dispatch_queue_set_specific(serialQ, &kGDDVirtualDisplayQueueSpecificKey, queueToken, free);
            box.queue = serialQ;
            box.queueToken = queueToken;

            Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
            Class dispCls = NSClassFromString(@"CGVirtualDisplay");
            if (!descCls || !dispCls || ![dispCls instancesRespondToSelector:@selector(initWithDescriptor:)]) {
                if (outError) {
                    *outError = "CGVirtualDisplay runtime classes unavailable during allocation";
                }
                return NULL;
            }
            id<GDDVDDescriptorProto> desc = [[descCls alloc] init];
            if (!desc) {
                if (outError) {
                    *outError = "Failed to allocate CGVirtualDisplayDescriptor";
                }
                return NULL;
            }
            const char *safeName = name ? name : "GDD Virtual Stage";
            NSString *resolvedName = [NSString stringWithUTF8String:safeName] ?: @"GDD Virtual Stage";
            if ([desc respondsToSelector:@selector(setName:)]) {
                [desc setName:resolvedName];
            }
            uint32_t scale = hiDPI ? 2u : 1u;
            uint32_t maxW = gdd_compute_max_pixels_wide(width, scale);
            uint32_t maxH = gdd_compute_max_pixels_high(height, scale);
            box.maxPixelsWide = maxW;
            box.maxPixelsHigh = maxH;
            if ([desc respondsToSelector:@selector(setMaxPixelsWide:)]) {
                [desc setMaxPixelsWide:maxW];
            }
            if ([desc respondsToSelector:@selector(setMaxPixelsHigh:)]) {
                [desc setMaxPixelsHigh:maxH];
            }
            if ([desc respondsToSelector:@selector(setSizeInMillimeters:)]) {
                CGFloat mmW = fmax(100.0, ceil((double)width * 25.4 / 110.0));
                CGFloat mmH = fmax(100.0, ceil((double)height * 25.4 / 110.0));
                [desc setSizeInMillimeters:CGSizeMake(mmW, mmH)];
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
            if ([desc respondsToSelector:@selector(setTerminationHandler:)]) {
                __weak GDDVirtualDisplayBox *weakBox = box;
                [desc setTerminationHandler:^(id _Nullable unusedA, id _Nullable unusedB) {
                    (void)unusedA;
                    (void)unusedB;
                    GDDVirtualDisplayBox *strongBox = weakBox;
                    if (!strongBox) {
                        return;
                    }
                    strongBox.terminated = YES;
                    strongBox.display = nil;
                    GDDVirtualDisplayTerminationCallback cb = strongBox.terminationCallback;
                    void *ctx = strongBox.terminationContext;
                    CGDirectDisplayID dispID = strongBox.cachedDisplayID;
                    if (cb != NULL) {
                        cb(dispID, ctx);
                    }
                }];
            }

            id<GDDVDDisplayProto> display = [((id<GDDVDDisplayProto>)[dispCls alloc]) initWithDescriptor:desc];
            id settings = display ? gdd_build_settings(width, height, refreshRate, hiDPI) : nil;
            if (!display || !settings
                || ![display respondsToSelector:@selector(applySettings:)]
                || ![display respondsToSelector:@selector(displayID)]
                || ![display applySettings:settings]
                || [display displayID] == kCGNullDirectDisplay) {
                if (outError) {
                    *outError = "Failed to instantiate or apply settings to CGVirtualDisplay";
                }
                return NULL;
            }
            CGDirectDisplayID resolvedID = [display displayID];
            __block BOOL terminatedDuringCreate = NO;
            gdd_sync_on_box_queue(box, ^{
                if (box.terminated) {
                    terminatedDuringCreate = YES;
                } else {
                    box.display = display;
                    box.cachedDisplayID = resolvedID;
                }
            });
            if (terminatedDuringCreate) {
                if (outError) {
                    *outError = "CGVirtualDisplay terminated before creation completed";
                }
                return NULL;
            }
            if (outDisplayID) {
                *outDisplayID = resolvedID;
            }
            return (GDDVirtualDisplayRef)CFBridgingRetain(box);
        } @catch (NSException *ex) {
            (void)ex;
            if (outDisplayID) {
                *outDisplayID = kCGNullDirectDisplay;
            }
            if (outError) {
                *outError = "ObjC exception thrown while creating CGVirtualDisplay";
            }
            return NULL;
        }
    }
}

void gdd_vd_set_termination_handler(
    GDDVirtualDisplayRef _Nullable handle,
    GDDVirtualDisplayTerminationCallback _Nullable callback,
    void * _Nullable context
) {
    if (!handle) {
        return;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) {
                return;
            }
            gdd_sync_on_box_queue(box, ^{
                box.terminationCallback = callback;
                box.terminationContext = context;
                if (callback != NULL && box.terminated) {
                    callback(box.cachedDisplayID, context);
                }
            });
        } @catch (NSException *ex) {
            (void)ex;
        }
    }
}

bool gdd_vd_is_terminated(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) {
        return true;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) {
                return true;
            }
            __block BOOL terminated = NO;
            gdd_sync_on_box_queue(box, ^{
                terminated = box.terminated || (box.display == nil);
            });
            return terminated ? true : false;
        } @catch (NSException *ex) {
            (void)ex;
            return true;
        }
    }
}

uint32_t gdd_vd_max_pixels_wide(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) {
        return 0u;
    }
    GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
    return box ? box.maxPixelsWide : 0u;
}

uint32_t gdd_vd_max_pixels_high(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) {
        return 0u;
    }
    GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
    return box ? box.maxPixelsHigh : 0u;
}

bool gdd_vd_reconfigure(
    GDDVirtualDisplayRef _Nonnull handle,
    uint32_t width,
    uint32_t height,
    double refreshRate,
    bool hiDPI,
    const char * _Nullable * _Nullable outError
) {
    if (!handle || width < 320u || height < 240u || width > kGDDHardCapPixelsWide || height > kGDDHardCapPixelsHigh) {
        if (outError) {
            *outError = "Invalid handle or dimensions for virtual display reconfigure";
        }
        return false;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) {
                if (outError) {
                    *outError = "Invalid GDDVirtualDisplayBox handle during reconfigure";
                }
                return false;
            }
            uint32_t scale = hiDPI ? 2u : 1u;
            if ((width * scale) > box.maxPixelsWide || (height * scale) > box.maxPixelsHigh) {
                if (outError) {
                    *outError = "Requested mode exceeds descriptor maxPixels bounds";
                }
                return false;
            }
            id settings = gdd_build_settings(width, height, refreshRate, hiDPI);
            if (!settings) {
                if (outError) {
                    *outError = "Failed to build CGVirtualDisplaySettings during reconfigure";
                }
                return false;
            }
            __block BOOL applied = NO;
            __block BOOL caughtInBlock = NO;
            gdd_sync_on_box_queue(box, ^{
                @try {
                    id<GDDVDDisplayProto> disp = box.display;
                    if (!box.terminated && disp && [disp respondsToSelector:@selector(applySettings:)]) {
                        applied = [disp applySettings:settings];
                    }
                } @catch (NSException *ex) {
                    (void)ex;
                    caughtInBlock = YES;
                    applied = NO;
                }
            });
            if (caughtInBlock) {
                if (outError) {
                    *outError = "ObjC exception thrown inside CGVirtualDisplay applySettings";
                }
                return false;
            }
            if (!applied) {
                if (outError) {
                    *outError = "CGVirtualDisplay applySettings failed during reconfigure";
                }
                return false;
            }
            return true;
        } @catch (NSException *ex) {
            (void)ex;
            if (outError) {
                *outError = "ObjC exception thrown during CGVirtualDisplay reconfigure";
            }
            return false;
        }
    }
}

CGDirectDisplayID gdd_vd_display_id(GDDVirtualDisplayRef _Nullable handle) {
    if (!handle) {
        return kCGNullDirectDisplay;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (__bridge GDDVirtualDisplayBox *)handle;
            if (!box || !box.queue) {
                return kCGNullDirectDisplay;
            }
            __block CGDirectDisplayID resolved = kCGNullDirectDisplay;
            gdd_sync_on_box_queue(box, ^{
                @try {
                    id<GDDVDDisplayProto> disp = box.display;
                    if (!box.terminated && disp && [disp respondsToSelector:@selector(displayID)]) {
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
    if (!handle) {
        return;
    }
    @autoreleasepool {
        @try {
            GDDVirtualDisplayBox *box = (GDDVirtualDisplayBox *)CFBridgingRelease(handle);
            if (box && box.queue) {
                gdd_sync_on_box_queue(box, ^{
                    @try {
                        box.terminationCallback = NULL;
                        box.terminationContext = NULL;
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
