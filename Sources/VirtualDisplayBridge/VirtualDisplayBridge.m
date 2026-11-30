#import "VirtualDisplayBridge.h"
#import <CoreGraphics/CoreGraphics.h>

// Private CoreGraphics interfaces. Look up the classes at runtime so the app
// can report an incompatible macOS version when a class or selector disappears.
@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned int vendorID, productID, serialNum, serialNumber;
@property (nonatomic) unsigned int maxPixelsWide, maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) CGPoint redPrimary, greenPrimary, bluePrimary, whitePoint;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic) unsigned int hiDPI;
@property (nonatomic, copy) NSArray<CGVirtualDisplayMode *> *modes;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

static const unsigned int width = 1920, height = 1080;
static const unsigned int vendorID = 0x5353, productID = 0x1080;

// Reusing the first free identity preserves the arrangement in System Settings
// between sessions and gives simultaneous displays independent identities.
static unsigned int availableSerial(void) {
    CGDirectDisplayID displays[64];
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(64, displays, &count) != kCGErrorSuccess) {
        return 1 + arc4random_uniform(UINT32_MAX);
    }
    NSMutableIndexSet *used = [NSMutableIndexSet indexSet];
    for (uint32_t i = 0; i < count; i++) {
        if (CGDisplayVendorNumber(displays[i]) == vendorID &&
            CGDisplayModelNumber(displays[i]) == productID) {
            [used addIndex:CGDisplaySerialNumber(displays[i])];
        }
    }
    unsigned int serial = 1;
    while ([used containsIndex:serial]) { serial++; }
    return serial;
}

static id fail(NSError **error, NSInteger code, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:@"ZaKray.VirtualDisplay" code:code
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}

static BOOL supports(Class cls, NSArray<NSString *> *selectors) {
    for (NSString *name in selectors) {
        if (![cls instancesRespondToSelector:NSSelectorFromString(name)]) { return NO; }
    }
    return YES;
}

@implementation SSDisplay {
    CGVirtualDisplay *_display;
}

- (instancetype)initWithDisplay:(CGVirtualDisplay *)display {
    if ((self = [super init])) { _display = display; }
    return self;
}

+ (instancetype)createWithError:(NSError **)error {
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    if (!supports(descriptorClass, @[@"setQueue:", @"setName:", @"setVendorID:", @"setProductID:",
                                    @"setSerialNum:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
                                    @"setSizeInMillimeters:", @"setRedPrimary:", @"setGreenPrimary:",
                                    @"setBluePrimary:", @"setWhitePoint:"]) ||
        !supports(modeClass, @[@"initWithWidth:height:refreshRate:"]) ||
        !supports(settingsClass, @[@"setHiDPI:", @"setModes:"]) ||
        !supports(displayClass, @[@"initWithDescriptor:", @"applySettings:", @"displayID"])) {
        return fail(error, 1, @"В этой версии macOS недоступен интерфейс создания виртуального дисплея.");
    }

    CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
    descriptor.name = @"ZaKray";
    descriptor.queue = dispatch_get_main_queue();
    descriptor.vendorID = vendorID;
    descriptor.productID = productID;
    unsigned int serial = availableSerial();
    descriptor.serialNum = serial;
    if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) {
        descriptor.serialNumber = serial;
    }
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    descriptor.sizeInMillimeters = CGSizeMake(509, 286);
    descriptor.redPrimary = CGPointMake(0.64, 0.33);
    descriptor.greenPrimary = CGPointMake(0.30, 0.60);
    descriptor.bluePrimary = CGPointMake(0.15, 0.06);
    descriptor.whitePoint = CGPointMake(0.3127, 0.3290);

    CGVirtualDisplayMode *mode = [[modeClass alloc] initWithWidth:width height:height refreshRate:60.0];
    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    if (!mode || !settings || !descriptor) {
        return fail(error, 2, @"Не удалось подготовить режим виртуального дисплея 1920 × 1080, 60 Гц.");
    }
    settings.hiDPI = 0;
    settings.modes = @[mode];

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display || ![display applySettings:settings] || display.displayID == kCGNullDirectDisplay) {
        return fail(error, 3, @"macOS не удалось создать дисплей ZaKray с выбранным режимом.");
    }
    CGDirectDisplayID displayID = display.displayID;
    if (CGDisplayIsInMirrorSet(displayID)) {
        CGDisplayConfigRef configuration = NULL;
        CGError status = CGBeginDisplayConfiguration(&configuration);
        if (status == kCGErrorSuccess) {
            status = CGConfigureDisplayMirrorOfDisplay(configuration, displayID, kCGNullDirectDisplay);
            if (status == kCGErrorSuccess) {
                status = CGCompleteDisplayConfiguration(configuration, kCGConfigureForSession);
            } else {
                CGCancelDisplayConfiguration(configuration);
            }
        }
        if (status != kCGErrorSuccess || CGDisplayIsInMirrorSet(displayID)) {
            return fail(error, 4, @"Не удалось включить расширенный рабочий стол для ZaKray.");
        }
    }
    return [[self alloc] initWithDisplay:display];
}

- (uint32_t)displayID {
    return _display.displayID;
}

- (void)invalidate {
    _display = nil;
}
@end
