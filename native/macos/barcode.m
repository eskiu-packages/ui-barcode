// <barcode> on macOS: the Mac's camera (built in, plugged in or an iPhone's, the system's default)
// in a preview filling the view (cropped), and Vision reading the codes of its frames. Codes and
// failures go to the NativeView's handler (src/barcode.esk).
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import "ui_native.h"

// The format names of src/barcode.esk and Vision's symbologies.
static NSDictionary<NSString *, NSArray<VNBarcodeSymbology> *> *formatTypes(void) {
    static NSDictionary *types;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *all = [@{@"qr": @[VNBarcodeSymbologyQR], @"aztec": @[VNBarcodeSymbologyAztec],
            @"datamatrix": @[VNBarcodeSymbologyDataMatrix], @"pdf417": @[VNBarcodeSymbologyPDF417],
            @"ean13": @[VNBarcodeSymbologyEAN13], @"ean8": @[VNBarcodeSymbologyEAN8], @"upce": @[VNBarcodeSymbologyUPCE],
            @"code128": @[VNBarcodeSymbologyCode128],
            @"code39": @[VNBarcodeSymbologyCode39, VNBarcodeSymbologyCode39Checksum, VNBarcodeSymbologyCode39FullASCII,
                         VNBarcodeSymbologyCode39FullASCIIChecksum],
            @"code93": @[VNBarcodeSymbologyCode93, VNBarcodeSymbologyCode93i],
            @"itf": @[VNBarcodeSymbologyITF14, VNBarcodeSymbologyI2of5, VNBarcodeSymbologyI2of5Checksum]} mutableCopy];
        if (@available(macOS 12.0, *)) all[@"codabar"] = @[VNBarcodeSymbologyCodabar];
        types = all;
    });
    return types;
}

// Whether `name` is one of `formats` ("qr, aztec").
static BOOL wants(NSString *formats, NSString *name) {
    for (NSString *part in [formats componentsSeparatedByString:@","])
        if ([[part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] isEqualToString:name]) return YES;
    return NO;
}

// The codes of `formats` in an image, each "FORMAT VALUE".
static NSArray<NSString *> *readCodes(VNImageRequestHandler *image, NSString *formats) {
    BOOL all = formats.length == 0 || [formats isEqualToString:@"all"], upca = all || wants(formats, @"upca");
    NSMutableArray<VNBarcodeSymbology> *symbologies = [NSMutableArray new];
    // UPC-A reads as an EAN-13 with a leading 0.
    for (NSString *name in formatTypes())
        if (all || wants(formats, name) || (upca && [name isEqualToString:@"ean13"])) [symbologies addObjectsFromArray:formatTypes()[name]];
    NSMutableArray<NSString *> *codes = [NSMutableArray new];
    // An empty list would ask Vision for every one.
    if (symbologies.count == 0) return codes;
    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    request.symbologies = symbologies;
    if (![image performRequests:@[request] error:nil]) return codes;
    for (VNBarcodeObservation *found in request.results) {
        NSString *value = found.payloadStringValue, *format = @"unknown";
        if (!value) continue;
        for (NSString *name in formatTypes()) if ([formatTypes()[name] containsObject:found.symbology]) format = name;
        if (upca && [format isEqualToString:@"ean13"]) {
            if ([value hasPrefix:@"0"]) { format = @"upca"; value = [value substringFromIndex:1]; }
            else if (!all && !wants(formats, @"ean13")) continue;
        }
        NSString *code = [NSString stringWithFormat:@"%@ %@", format, value];
        if (![codes containsObject:code]) [codes addObject:code];
    }
    return codes;
}

// barcode_supported: a camera the scanner can open.
int barcode_native_supported(void) { return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo] != nil; }

// Sessions start and stop here, one after the other, and `frameQueue` reads their frames.
static dispatch_queue_t sessionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("org.eskiu.barcode", DISPATCH_QUEUE_SERIAL); });
    return queue;
}
static dispatch_queue_t frameQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("org.eskiu.barcode.frames", DISPATCH_QUEUE_SERIAL); });
    return queue;
}

// Codes not seen for a while are forgotten, so the map does not grow for as long as it scans.
static void forgetOld(NSMutableDictionary<NSString *, NSNumber *> *seen) {
    if (seen.count <= 200) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [seen removeObjectsForKeys:[seen keysOfEntriesPassingTest:^BOOL(NSString *code, NSNumber *last, BOOL *stop) {
        (void)code; (void)stop;
        return now - last.doubleValue >= 1.5;
    }].allObjects];
}

@interface EskiuBarcodeView : NSView <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic, copy) UiViewEmit emit;
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) AVCaptureVideoPreviewLayer *preview;
// Read on frameQueue too.
@property(atomic, copy) NSString *formats;
@property(atomic) BOOL scanning;
// When each code was last seen.
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *seen;
// On frameQueue: when a frame was last read.
@property(nonatomic) CFAbsoluteTime lastRead;
@end

@implementation EskiuBarcodeView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;
        self.preview = [AVCaptureVideoPreviewLayer new];
        self.preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
        self.preview.frame = self.layer.bounds;
        self.preview.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        [self.layer addSublayer:self.preview];
        self.formats = @"all";
        self.scanning = YES;
        self.seen = [NSMutableDictionary new];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(cameraFailed:) name:AVCaptureSessionRuntimeErrorNotification object:nil];
        [center addObserver:self selector:@selector(cameraGone:) name:AVCaptureDeviceWasDisconnectedNotification object:nil];
        [center addObserver:self selector:@selector(cameraCame:) name:AVCaptureDeviceWasConnectedNotification object:nil];
        [center addObserver:self selector:@selector(appCame:) name:NSApplicationDidBecomeActiveNotification object:nil];
    }
    return self;
}

// The session ended by itself, or its camera was unplugged: another one if there is, else
// unavailable until one is plugged in.
- (void)cameraFailed:(NSNotification *)note {
    AVCaptureSession *session = note.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.session || session != self.session) return;
        [self stop];
        self.emit(@"unavailable", @"");
    });
}

- (void)cameraGone:(NSNotification *)note {
    AVCaptureDevice *device = note.object;
    dispatch_async(dispatch_get_main_queue(), ^{
        AVCaptureDeviceInput *input = (AVCaptureDeviceInput *)self.session.inputs.firstObject;
        if (!input || ![input.device.uniqueID isEqualToString:device.uniqueID]) return;
        [self stop];
        if (self.window) [self open];
    });
}

- (void)cameraCame:(NSNotification *)note {
    (void)note;
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.window && !self.session) [self open]; });
}

// Back in front: the user may have allowed the camera meanwhile.
- (void)appCame:(NSNotification *)note {
    (void)note;
    if (self.window && !self.session &&
        [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] == AVAuthorizationStatusAuthorized) [self start];
}

- (void)start {
    [self stop];
    AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:nil] : nil;
    AVCaptureSession *session = [AVCaptureSession new];
    AVCaptureVideoDataOutput *output = [AVCaptureVideoDataOutput new];
    if (!input || ![session canAddInput:input] || ![session canAddOutput:output]) { self.emit(@"unavailable", @""); return; }
    if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) session.sessionPreset = AVCaptureSessionPreset1280x720;
    [session addInput:input];
    [session addOutput:output];
    output.alwaysDiscardsLateVideoFrames = YES;
    [output setSampleBufferDelegate:self queue:frameQueue()];
    self.session = session;
    self.preview.session = session;
    dispatch_async(sessionQueue(), ^{ [session startRunning]; });
}

- (void)stop {
    AVCaptureSession *session = self.session;
    self.session = nil;
    self.preview.session = nil;
    if (session) dispatch_async(sessionQueue(), ^{ [session stopRunning]; });
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) { [self stop]; return; }
    // After the mount: the host dispatches an emit on the main thread at once.
    dispatch_async(dispatch_get_main_queue(), ^{ if (self.window && !self.session) [self open]; });
}

- (void)open {
    if (!barcode_native_supported()) { self.emit(@"unavailable", @""); return; }
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) { [self start]; return; }
    if (status != AVAuthorizationStatusNotDetermined) { self.emit(@"denied", @""); return; }
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!self.window) return;
            if (granted) [self start];
            else self.emit(@"denied", @"");
        });
    }];
}

// Ten frames a second at most are read.
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)connection {
    (void)output;
    (void)connection;
    CVPixelBufferRef frame = CMSampleBufferGetImageBuffer(sample);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!frame || !self.scanning || now - self.lastRead < 0.1) return;
    self.lastRead = now;
    NSArray<NSString *> *codes = readCodes([[VNImageRequestHandler alloc] initWithCVPixelBuffer:frame options:@{}], self.formats);
    if (codes.count) dispatch_async(dispatch_get_main_queue(), ^{ [self found:codes]; });
}

- (void)found:(NSArray<NSString *> *)codes {
    forgetOld(self.seen);
    for (NSString *code in codes) {
        if (!self.scanning || !self.session) return;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSNumber *last = self.seen[code];
        self.seen[code] = @(now);
        if (!last || now - last.doubleValue >= 1.5) self.emit(@"code", code);
    }
}
@end

UI_NATIVE_SETUP(barcode) {
    ui_register_view(@"barcode", ^NSView *(UiViewEmit emit) {
        EskiuBarcodeView *view = [[EskiuBarcodeView alloc] initWithFrame:NSZeroRect];
        view.emit = emit;
        return view;
    }, ^(NSView *view, NSString *name, NSString *value) {
        EskiuBarcodeView *scanner = (EskiuBarcodeView *)view;
        if ([name isEqualToString:@"formats"]) scanner.formats = value.length ? value : @"all";
        else if ([name isEqualToString:@"scanning"]) scanner.scanning = ![value isEqualToString:@"0"];
    });
}
