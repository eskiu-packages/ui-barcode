// <barcode> on iOS: an AVCaptureSession with a metadata output, its preview filling the view
// (cropped). Codes and failures go to the NativeView's handler (src/barcode.esk).
#import <AVFoundation/AVFoundation.h>
#import "ui_native.h"

// The format names of src/barcode.esk and their AVFoundation types.
static NSDictionary<NSString *, NSArray<AVMetadataObjectType> *> *formatTypes(void) {
    static NSDictionary *types;
    if (types) return types;
    NSMutableDictionary *all = [@{@"qr": @[AVMetadataObjectTypeQRCode], @"aztec": @[AVMetadataObjectTypeAztecCode],
        @"datamatrix": @[AVMetadataObjectTypeDataMatrixCode], @"pdf417": @[AVMetadataObjectTypePDF417Code],
        @"ean13": @[AVMetadataObjectTypeEAN13Code], @"ean8": @[AVMetadataObjectTypeEAN8Code],
        @"upce": @[AVMetadataObjectTypeUPCECode], @"code128": @[AVMetadataObjectTypeCode128Code],
        @"code39": @[AVMetadataObjectTypeCode39Code], @"code93": @[AVMetadataObjectTypeCode93Code],
        @"itf": @[AVMetadataObjectTypeITF14Code, AVMetadataObjectTypeInterleaved2of5Code]} mutableCopy];
    if (@available(iOS 15.4, *)) all[@"codabar"] = @[AVMetadataObjectTypeCodabarCode];
    types = all;
    return types;
}

// The back camera, or the one there is.
static AVCaptureDevice *scanCamera(void) {
    return [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                              mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionBack]
        ?: [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
}

// barcode_supported: a camera the scanner can open (a simulator has none).
int barcode_native_supported(void) { return scanCamera() != nil; }

// Codes not seen for a while are forgotten, so the map does not grow for as long as it scans.
static void forgetOld(NSMutableDictionary<NSString *, NSNumber *> *seen) {
    if (seen.count <= 200) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [seen removeObjectsForKeys:[seen keysOfEntriesPassingTest:^BOOL(NSString *code, NSNumber *last, BOOL *stop) {
        (void)code; (void)stop;
        return now - last.doubleValue >= 1.5;
    }].allObjects];
}

@interface EskiuBarcodeView : UIView <AVCaptureMetadataOutputObjectsDelegate>
@property(nonatomic, copy) UiViewEmit emit;
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) AVCaptureMetadataOutput *output;
@property(nonatomic, copy) NSString *formats;
@property(nonatomic) BOOL scanning;
// When each code was last seen.
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *seen;
@end

// Sessions start and stop here, one after the other: on a concurrent queue a stop could run
// before the start it follows, and leave the camera on.
static dispatch_queue_t sessionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("org.eskiu.barcode", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

@implementation EskiuBarcodeView
+ (Class)layerClass { return AVCaptureVideoPreviewLayer.class; }

// Whether `name` is one of the formats asked for ("qr, aztec").
- (BOOL)wants:(NSString *)name {
    for (NSString *part in [self.formats componentsSeparatedByString:@","])
        if ([[part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] isEqualToString:name]) return YES;
    return NO;
}

- (NSArray<AVMetadataObjectType> *)wantedTypes {
    NSArray *available = self.output.availableMetadataObjectTypes;
    NSMutableArray *types = [NSMutableArray new];
    BOOL all = self.formats.length == 0 || [self.formats isEqualToString:@"all"];
    for (NSString *name in formatTypes()) {
        if (!all && ![self wants:name]) continue;
        for (AVMetadataObjectType type in formatTypes()[name]) if ([available containsObject:type]) [types addObject:type];
    }
    // UPC-A reads as an EAN-13 with a leading 0.
    if (!all && [self wants:@"upca"] &&
        [available containsObject:AVMetadataObjectTypeEAN13Code] && ![types containsObject:AVMetadataObjectTypeEAN13Code])
        [types addObject:AVMetadataObjectTypeEAN13Code];
    return types;
}

- (void)start {
    [self stop];
    AVCaptureDevice *device = scanCamera();
    AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:nil] : nil;
    if (!input) { self.emit(@"unavailable", @""); return; }
    AVCaptureSession *session = [AVCaptureSession new];
    AVCaptureMetadataOutput *output = [AVCaptureMetadataOutput new];
    if (![session canAddInput:input] || ![session canAddOutput:output]) { self.emit(@"unavailable", @""); return; }
    [session addInput:input];
    [session addOutput:output];
    [output setMetadataObjectsDelegate:self queue:dispatch_get_main_queue()];
    self.session = session;
    self.output = output;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cameraFailed:)
                                               name:AVCaptureSessionRuntimeErrorNotification object:session];
    output.metadataObjectTypes = self.scanning ? [self wantedTypes] : @[];
    AVCaptureVideoPreviewLayer *preview = (AVCaptureVideoPreviewLayer *)self.layer;
    preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
    preview.session = session;
    dispatch_async(sessionQueue(), ^{ [session startRunning]; });
}

- (void)stop {
    AVCaptureSession *session = self.session;
    self.session = nil;
    self.output = nil;
    if (session) [NSNotificationCenter.defaultCenter removeObserver:self name:AVCaptureSessionRuntimeErrorNotification object:session];
    if (session) dispatch_async(sessionQueue(), ^{ [session stopRunning]; });
}

// The system's media service ended (the session starts again), or the camera failed.
- (void)cameraFailed:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    NSError *error = note.userInfo[AVCaptureSessionErrorKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.session || session != self.session) return;
        if (error.code == AVErrorMediaServicesWereReset) { [self start]; return; }
        [self stop];
        self.emit(@"unavailable", @"");
    });
}

// Back in front: the user may have allowed the camera meanwhile.
- (void)appCame:(NSNotification *)note {
    (void)note;
    if (self.window && !self.session &&
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized) [self start];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [NSNotificationCenter.defaultCenter removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
    if (!self.window) { [self stop]; return; }
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(appCame:) name:UIApplicationDidBecomeActiveNotification object:nil];
    if (!scanCamera()) { self.emit(@"unavailable", @""); return; }
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) { [self start]; return; }
    if (status != AVAuthorizationStatusNotDetermined) { self.emit(@"denied", @""); return; }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!granted) self.emit(@"denied", @"");
            else if (self.window) [self start];
        });
    }];
}

- (void)update {
    if (self.output) self.output.metadataObjectTypes = self.scanning ? [self wantedTypes] : @[];
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)objects
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.scanning) return;
    forgetOld(self.seen);
    for (AVMetadataObject *object in objects) {
        if (![object isKindOfClass:AVMetadataMachineReadableCodeObject.class]) continue;
        NSString *value = ((AVMetadataMachineReadableCodeObject *)object).stringValue;
        if (!value) continue;
        NSString *format = @"unknown";
        for (NSString *name in formatTypes()) if ([formatTypes()[name] containsObject:object.type]) format = name;
        // An EAN-13 starting with 0 is a UPC-A, unless only EAN-13 was asked for.
        if ([format isEqualToString:@"ean13"] && [value hasPrefix:@"0"] &&
            ([self wants:@"upca"] || [self.formats isEqualToString:@"all"])) {
            format = @"upca";
            value = [value substringFromIndex:1];
        } else if ([format isEqualToString:@"ean13"] && [self wants:@"upca"] && ![self wants:@"ean13"]) continue;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSString *code = [NSString stringWithFormat:@"%@ %@", format, value];
        NSNumber *last = self.seen[code];
        self.seen[code] = @(now);
        if (!last || now - last.doubleValue >= 1.5) self.emit(@"code", code);
    }
}
@end

UI_NATIVE_SETUP(barcode) {
    ui_register_view(@"barcode", ^UIView *(UiViewEmit emit) {
        EskiuBarcodeView *view = [EskiuBarcodeView new];
        view.backgroundColor = UIColor.blackColor;
        view.emit = emit;
        view.formats = @"all";
        view.scanning = YES;
        view.seen = [NSMutableDictionary new];
        return view;
    }, ^(UIView *view, NSString *name, NSString *value) {
        EskiuBarcodeView *scanner = (EskiuBarcodeView *)view;
        if ([name isEqualToString:@"formats"]) scanner.formats = value.length ? value : @"all";
        else if ([name isEqualToString:@"scanning"]) scanner.scanning = ![value isEqualToString:@"0"];
        [scanner update];
    });
}
