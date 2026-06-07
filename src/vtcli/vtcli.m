// vtcli — Phase 1 PoC: drive Apple VideoToolbox VTFrameProcessor (frame interpolation +
// super-resolution) over a video file using AVFoundation for decode/encode.
//
// Build: clang -fobjc-arc -O2 vtcli.m -o vtcli \
//          -framework Foundation -framework AVFoundation -framework CoreMedia \
//          -framework CoreVideo -framework VideoToolbox
//
// Usage:
//   vtcli probe                       # report processor support + supported pixel formats / scale factors
//   vtcli interp <in.mov> <out.mov>   # 2x frame-rate via VTFrameRateConversion (one frame @0.5 per pair)
//   vtcli sr     <in.mov> <out.mov>   # super-resolution via VTSuperResolutionScaler (<=1080p source)

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

static NSString *FourCCString(OSType t) {
    char c[5] = { (char)((t>>24)&0xff),(char)((t>>16)&0xff),(char)((t>>8)&0xff),(char)(t&0xff),0 };
    return [NSString stringWithFormat:@"%s (0x%08x)", c, (unsigned)t];
}

// Create an IOSurface-backed pixel buffer pool from a processor's *PixelBufferAttributes dict,
// merged with explicit width/height/format.
static CVPixelBufferPoolRef MakePool(NSDictionary *attrs, NSInteger w, NSInteger h, OSType fmt) {
    NSMutableDictionary *a = [attrs mutableCopy] ?: [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    a[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);
    a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = NULL;
    CVReturn r = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)a, &pool);
    if (r != kCVReturnSuccess) { NSLog(@"CVPixelBufferPoolCreate failed: %d", r); return NULL; }
    return pool;
}

static CVPixelBufferRef PoolBuffer(CVPixelBufferPoolRef pool) {
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    if (r != kCVReturnSuccess) { NSLog(@"pool create buffer failed: %d", r); return NULL; }
    return pb;
}

static AVAssetReaderTrackOutput *MakeReaderOutput(AVAssetReader *reader, AVAssetTrack *track, OSType fmt) {
    NSDictionary *settings = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(fmt),
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:settings];
    // YES: each returned buffer is an independent copy. Required for correctness — with NO the
    // decoder recycles one IOSurface, so retained frames all alias the latest decoded frame.
    out.alwaysCopiesSampleData = YES;
    [reader addOutput:out];
    return out;
}

static void WaitWriterReady(AVAssetWriterInput *in) {
    while (!in.readyForMoreMediaData) { usleep(1000); }
}

// ----- probe -----
static int cmd_probe(void) {
    if (@available(macOS 15.4, *)) {
        printf("VTFrameRateConversion.isSupported = %s\n",
               VTFrameRateConversionConfiguration.isSupported ? "YES":"NO");
        VTFrameRateConversionConfiguration *c =
            [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:1280 frameHeight:720
                usePrecomputedFlow:NO qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationQuality
                revision:VTFrameRateConversionConfigurationRevision1];
        printf("  frameSupportedPixelFormats:\n");
        for (NSNumber *n in c.frameSupportedPixelFormats) printf("    %s\n", FourCCString(n.unsignedIntValue).UTF8String);
    }
    if (@available(macOS 26.0, *)) {
        printf("VTSuperResolutionScaler.isSupported = %s\n", VTSuperResolutionScalerConfiguration.isSupported ? "YES":"NO");
        printf("  supportedScaleFactors:");
        for (NSNumber *n in VTSuperResolutionScalerConfiguration.supportedScaleFactors) printf(" %d", n.intValue);
        printf("\n");
        printf("VTLowLatencyFrameInterpolation.isSupported = %s\n", VTLowLatencyFrameInterpolationConfiguration.isSupported ? "YES":"NO");
        VTLowLatencyFrameInterpolationConfiguration *ll =
            [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:1920 frameHeight:1080 numberOfInterpolatedFrames:1];
        printf("  LowLatency interp frameSupportedPixelFormats:");
        for (NSNumber *n in ll.frameSupportedPixelFormats) printf(" %s", FourCCString(n.unsignedIntValue).UTF8String);
        printf("\n");

        printf("VTLowLatencySuperResolutionScaler.isSupported = %s\n", VTLowLatencySuperResolutionScalerConfiguration.isSupported ? "YES":"NO");
        CMVideoDimensions mx = VTLowLatencySuperResolutionScalerConfiguration.maximumDimensions;
        CMVideoDimensions mn = VTLowLatencySuperResolutionScalerConfiguration.minimumDimensions;
        printf("  LowLatency SR input dims: min %dx%d  max %dx%d\n", mn.width, mn.height, mx.width, mx.height);
        int dims[][2] = {{640,360},{960,540},{1280,720},{1920,1080},{3840,2160}};
        for (int i = 0; i < 5; i++) {
            NSArray<NSNumber*> *sf = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:dims[i][0] frameHeight:dims[i][1]];
            printf("  %dx%d supported scaleFactors:", dims[i][0], dims[i][1]);
            if (sf.count == 0) printf(" (none)");
            for (NSNumber *n in sf) printf(" %.2f", n.floatValue);
            printf("\n");
        }
        NSArray<NSNumber*> *sf540 = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:960 frameHeight:540];
        if (sf540.count) {
            VTLowLatencySuperResolutionScalerConfiguration *llsr =
                [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:960 frameHeight:540 scaleFactor:sf540.firstObject.floatValue];
            printf("  LowLatency SR frameSupportedPixelFormats (960x540):");
            for (NSNumber *n in llsr.frameSupportedPixelFormats) printf(" %s", FourCCString(n.unsignedIntValue).UTF8String);
            printf("\n");
        }
    }
    return 0;
}

// ----- shared setup: open reader, pick format, set up writer -----
typedef struct { AVAssetReader *reader; AVAssetReaderTrackOutput *output; AVAssetTrack *track;
                 NSInteger w, h; double fps; } SrcInfo;

static BOOL OpenSource(NSString *path, OSType fmt, SrcInfo *si) {
    NSURL *url = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    NSArray<AVAssetTrack *> *tracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    if (tracks.count == 0) { NSLog(@"no video track"); return NO; }
    AVAssetTrack *track = tracks[0];
    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) { NSLog(@"reader err: %@", err); return NO; }
    CGSize sz = track.naturalSize;
    si->reader = reader; si->track = track;
    si->w = (NSInteger)llround(sz.width); si->h = (NSInteger)llround(sz.height);
    si->fps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 24.0;
    si->output = MakeReaderOutput(reader, track, fmt);
    if (![reader startReading]) { NSLog(@"startReading failed: %@", reader.error); return NO; }
    return YES;
}

typedef struct { AVAssetWriter *writer; AVAssetWriterInput *input;
                 AVAssetWriterInputPixelBufferAdaptor *adaptor; } Sink;

static BOOL OpenSink(NSString *path, NSInteger w, NSInteger h, Sink *sk) {
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    NSError *err = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path]
                                                     fileType:AVFileTypeQuickTimeMovie error:&err];
    if (!writer) { NSLog(@"writer err: %@", err); return NO; }
    NSDictionary *out = @{ AVVideoCodecKey: AVVideoCodecTypeHEVC,
                           AVVideoWidthKey: @(w), AVVideoHeightKey: @(h) };
    AVAssetWriterInput *in = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:out];
    in.expectsMediaDataInRealTime = NO;
    AVAssetWriterInputPixelBufferAdaptor *ad =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:in
            sourcePixelBufferAttributes:nil];
    [writer addInput:in];
    [writer startWriting];
    [writer startSessionAtSourceTime:kCMTimeZero];
    sk->writer = writer; sk->input = in; sk->adaptor = ad;
    return YES;
}

static void AppendFrame(Sink *sk, CVPixelBufferRef pb, int64_t idx, double outFps) {
    WaitWriterReady(sk->input);
    CMTime pts = CMTimeMake(idx * 1000, (int32_t)llround(outFps * 1000));
    if (![sk->adaptor appendPixelBuffer:pb withPresentationTime:pts])
        NSLog(@"append failed @%lld: %@", idx, sk->writer.error);
}

static void Finish(Sink *sk) {
    [sk->input markAsFinished];
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [sk->writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(s); }];
    dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
}

// ===== PSNR verification (codec-free, computed in RGBA-half = VT's native working space) =====
static double PSNRHalf(CVPixelBufferRef a, CVPixelBufferRef b); // fwd decl

// Deep-copy a pixel buffer into a freshly allocated, independent RGhA buffer.
static CVPixelBufferRef DeepCopyRGhA(CVPixelBufferRef src) {
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    NSDictionary *attr = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferRef dst = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_64RGBAHalf,
                        (__bridge CFDictionaryRef)attr, &dst);
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    size_t rs = CVPixelBufferGetBytesPerRow(src), rd = CVPixelBufferGetBytesPerRow(dst);
    const uint8_t *bs = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
    uint8_t *bd = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
    size_t rb = MIN(rs, rd);
    for (size_t y = 0; y < h; y++) memcpy(bd + y*rd, bs + y*rs, rb);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return dst;
}

// Load every frame of a file as independent RGhA CVPixelBuffers (same format VT uses).
static NSArray *LoadAllFrames(NSString *path, NSInteger *wOut, NSInteger *hOut, double *fpsOut) {
    SrcInfo si; if (!OpenSource(path, kCVPixelFormatType_64RGBAHalf, &si)) return nil;
    if (wOut) *wOut = si.w; if (hOut) *hOut = si.h; if (fpsOut) *fpsOut = si.fps;
    NSMutableArray *frames = [NSMutableArray array];
    CMSampleBufferRef s;
    while ((s = [si.output copyNextSampleBuffer])) {
        CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(s);
        CVPixelBufferRef copy = DeepCopyRGhA(pb);   // independent — no decoder-pool aliasing
        [frames addObject:(__bridge_transfer id)copy];
        CFRelease(s);
    }
    // sanity: adjacent frames of a moving clip must differ
    if (frames.count >= 2) {
        double p = PSNRHalf((__bridge CVPixelBufferRef)frames[0], (__bridge CVPixelBufferRef)frames[1]);
        NSLog(@"  [diag] PSNR(frame0,frame1) = %.2f dB (finite => frames differ as expected)", p);
    }
    return frames;
}

// PSNR over RGB channels, peak = 1.0 (normalized half-float). Returns dB (INFINITY if identical).
static double PSNRHalf(CVPixelBufferRef a, CVPixelBufferRef b) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    size_t w = MIN(CVPixelBufferGetWidth(a),  CVPixelBufferGetWidth(b));
    size_t h = MIN(CVPixelBufferGetHeight(a), CVPixelBufferGetHeight(b));
    size_t ra = CVPixelBufferGetBytesPerRow(a), rb = CVPixelBufferGetBytesPerRow(b);
    const uint8_t *ba = (const uint8_t *)CVPixelBufferGetBaseAddress(a);
    const uint8_t *bb = (const uint8_t *)CVPixelBufferGetBaseAddress(b);
    double mse = 0; unsigned long n = 0;
    for (size_t y = 0; y < h; y++) {
        const __fp16 *pa = (const __fp16 *)(ba + y*ra);
        const __fp16 *pb = (const __fp16 *)(bb + y*rb);
        for (size_t x = 0; x < w; x++) for (int c = 0; c < 3; c++) {
            double d = (double)(float)pa[x*4+c] - (double)(float)pb[x*4+c]; mse += d*d; n++;
        }
    }
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    mse /= (n ?: 1);
    return mse <= 1e-12 ? INFINITY : 10.0*log10(1.0/mse);
}

// PSNR of the linear blend 0.5*(a+c) vs truth t — the "no motion comp" interpolation baseline.
static double PSNRBlendHalf(CVPixelBufferRef a, CVPixelBufferRef c, CVPixelBufferRef t) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(c, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(t, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(t), h = CVPixelBufferGetHeight(t);
    size_t ra = CVPixelBufferGetBytesPerRow(a), rc = CVPixelBufferGetBytesPerRow(c), rt = CVPixelBufferGetBytesPerRow(t);
    const uint8_t *ba=(const uint8_t*)CVPixelBufferGetBaseAddress(a), *bc=(const uint8_t*)CVPixelBufferGetBaseAddress(c), *bt=(const uint8_t*)CVPixelBufferGetBaseAddress(t);
    double mse = 0; unsigned long n = 0;
    for (size_t y = 0; y < h; y++) {
        const __fp16 *pa=(const __fp16*)(ba+y*ra), *pc=(const __fp16*)(bc+y*rc), *pt=(const __fp16*)(bt+y*rt);
        for (size_t x = 0; x < w; x++) for (int k=0;k<3;k++){
            double blend = 0.5*((double)(float)pa[x*4+k] + (double)(float)pc[x*4+k]);
            double d = blend - (double)(float)pt[x*4+k]; mse += d*d; n++;
        }
    }
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(c, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(t, kCVPixelBufferLock_ReadOnly);
    mse /= (n ?: 1);
    return mse <= 1e-12 ? INFINITY : 10.0*log10(1.0/mse);
}

// Bilinear upscale src -> dst dims (RGhA), as a dumb-upscaler baseline for SR.
static CVPixelBufferRef BilinearUp(CVPixelBufferRef src, NSInteger W, NSInteger H, CVPixelBufferPoolRef pool) {
    CVPixelBufferRef dst = PoolBuffer(pool);
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    size_t sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src);
    size_t rs = CVPixelBufferGetBytesPerRow(src), rd = CVPixelBufferGetBytesPerRow(dst);
    const uint8_t *bs = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
    uint8_t *bd = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
    for (NSInteger Y = 0; Y < H; Y++) {
        double fy = ((double)Y + 0.5) * (double)sh / (double)H - 0.5; if (fy<0) fy=0; if (fy>sh-1) fy=sh-1;
        size_t y0=(size_t)fy, y1=MIN(y0+1, sh-1); double wy=fy-y0;
        const __fp16 *r0=(const __fp16*)(bs+y0*rs), *r1=(const __fp16*)(bs+y1*rs);
        __fp16 *od=(__fp16*)(bd+Y*rd);
        for (NSInteger X = 0; X < W; X++) {
            double fx = ((double)X + 0.5) * (double)sw / (double)W - 0.5; if (fx<0) fx=0; if (fx>sw-1) fx=sw-1;
            size_t x0=(size_t)fx, x1=MIN(x0+1, sw-1); double wx=fx-x0;
            for (int c=0;c<3;c++){
                double v = (1-wy)*((1-wx)*(float)r0[x0*4+c] + wx*(float)r0[x1*4+c])
                         +    wy *((1-wx)*(float)r1[x0*4+c] + wx*(float)r1[x1*4+c]);
                od[X*4+c] = (__fp16)v;
            }
            od[X*4+3] = (__fp16)1.0;
        }
    }
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return dst;
}

static int cmd_verify_interp(NSString *gtPath) API_AVAILABLE(macos(15.4)) {
    NSInteger w,h; double fps;
    NSArray *F = LoadAllFrames(gtPath, &w,&h,&fps);
    if (F.count < 3) { NSLog(@"need >=3 frames"); return 2; }
    VTFrameRateConversionConfiguration *cfg =
        [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:w frameHeight:h
            usePrecomputedFlow:NO qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationQuality
            revision:VTFrameRateConversionConfigurationRevision1];
    if (!cfg) { NSLog(@"FRC config nil"); return 2; }
    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    if (fmt != kCVPixelFormatType_64RGBAHalf) NSLog(@"warn: VT fmt %@ != loaded RGhA", FourCCString(fmt));
    CVPixelBufferPoolRef pool = MakePool(cfg.destinationPixelBufferAttributes, w, h, kCVPixelFormatType_64RGBAHalf);
    VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
    NSError *err=nil; if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession: %@",err); return 2; }

    double sVT=0,sDup=0,sBlend=0; int cnt=0;
    NSLog(@"verify-interp: %ldx%ld, %lu GT frames @%.3ffps — predicting each odd frame from its two neighbors",
          (long)w,(long)h,(unsigned long)F.count, fps);
    for (NSUInteger k=1; k+1 < F.count; k+=2) {
        CVPixelBufferRef a=(__bridge CVPixelBufferRef)F[k-1], c=(__bridge CVPixelBufferRef)F[k+1], t=(__bridge CVPixelBufferRef)F[k];
        CVPixelBufferRef dst=PoolBuffer(pool);
        VTFrameProcessorFrame *sf=[[VTFrameProcessorFrame alloc] initWithBuffer:a presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *nf=[[VTFrameProcessorFrame alloc] initWithBuffer:c presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *of=[[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
        VTFrameRateConversionParameters *p=[[VTFrameRateConversionParameters alloc]
            initWithSourceFrame:sf nextFrame:nf opticalFlow:nil interpolationPhase:@[@0.5]
            submissionMode:VTFrameRateConversionParametersSubmissionModeRandom destinationFrames:@[of]];
        dispatch_semaphore_t s=dispatch_semaphore_create(0); __block NSError *pe=nil;
        [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ pe=_e; dispatch_semaphore_signal(s);} ];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER); if (pe) NSLog(@"proc err %@", pe);
        double vt=PSNRHalf(dst,t), dup=PSNRHalf(a,t), bl=PSNRBlendHalf(a,c,t);
        sVT+=vt; sDup+=dup; sBlend+=bl; cnt++;
        CVPixelBufferRelease(dst);
    }
    printf("\n=== INTERPOLATION PSNR (mean over %d interpolated frames, RGB, peak=1.0) ===\n", cnt);
    printf("  VideoToolbox interp : %.2f dB   <-- motion-compensated\n", sVT/cnt);
    printf("  linear blend (0.5)  : %.2f dB   (baseline: average of neighbors)\n", sBlend/cnt);
    printf("  duplicate previous  : %.2f dB   (baseline: no interpolation)\n", sDup/cnt);
    printf("  VT gain over blend  : %+.2f dB\n", sVT/cnt - sBlend/cnt);
    return 0;
}

// Mean gradient magnitude over RGB — a proxy for restored high-frequency detail/sharpness.
static double SharpnessHalf(CVPixelBufferRef a) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(a), h = CVPixelBufferGetHeight(a), r = CVPixelBufferGetBytesPerRow(a);
    const uint8_t *b = (const uint8_t *)CVPixelBufferGetBaseAddress(a);
    double sum = 0; unsigned long n = 0;
    for (size_t y = 0; y+1 < h; y++) {
        const __fp16 *row = (const __fp16 *)(b + y*r);
        const __fp16 *row1 = (const __fp16 *)(b + (y+1)*r);
        for (size_t x = 0; x+1 < w; x++) for (int c=0;c<3;c++){
            double dx = (double)(float)row[(x+1)*4+c] - (double)(float)row[x*4+c];
            double dy = (double)(float)row1[x*4+c]    - (double)(float)row[x*4+c];
            sum += sqrt(dx*dx + dy*dy); n++;
        }
    }
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    return sum / (n ?: 1);
}

static int cmd_verify_sr(NSString *lowPath, NSString *gtPath) API_AVAILABLE(macos(26.0)) {
    NSInteger lw,lh,gw,gh; double lfps,gfps;
    NSArray *L = LoadAllFrames(lowPath, &lw,&lh,&lfps);
    NSArray *G = LoadAllFrames(gtPath, &gw,&gh,&gfps);
    if (!L || !G) return 2;
    NSLog(@"verify-sr: low %ldx%ld (%lu f), gt %ldx%ld (%lu f)", (long)lw,(long)lh,(unsigned long)L.count,(long)gw,(long)gh,(unsigned long)G.count);
    if (gw != lw*4 || gh != lh*4) NSLog(@"warn: gt is not exactly 4x low (%ldx%ld vs %ldx%ld) — PSNR uses min dims", (long)gw,(long)gh,(long)(lw*4),(long)(lh*4));

    VTSuperResolutionScalerConfiguration *cfg =
        [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:lw frameHeight:lh scaleFactor:4
            inputType:VTSuperResolutionScalerConfigurationInputTypeVideo usePrecomputedFlow:NO
            qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
            revision:VTSuperResolutionScalerConfiguration.defaultRevision];
    if (!cfg) { NSLog(@"SR config nil"); return 2; }
    if (cfg.configurationModelStatus != VTSuperResolutionScalerConfigurationModelStatusReady) {
        NSLog(@"downloading SR model..."); dispatch_semaphore_t s=dispatch_semaphore_create(0); __block NSError *de=nil;
        [cfg downloadConfigurationModelWithCompletionHandler:^(NSError *e){ de=e; dispatch_semaphore_signal(s);} ];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER); if (de) { NSLog(@"dl fail %@", de); return 2; }
    }
    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    if (fmt != kCVPixelFormatType_64RGBAHalf) NSLog(@"warn: SR fmt %@", FourCCString(fmt));
    CVPixelBufferPoolRef srPool = MakePool(cfg.destinationPixelBufferAttributes, lw*4, lh*4, kCVPixelFormatType_64RGBAHalf);
    CVPixelBufferPoolRef biPool = MakePool(nil, lw*4, lh*4, kCVPixelFormatType_64RGBAHalf);
    CVPixelBufferPoolRef lowPool = MakePool(nil, lw, lh, kCVPixelFormatType_64RGBAHalf);
    VTFrameProcessor *proc=[[VTFrameProcessor alloc] init];
    NSError *err=nil; if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession %@",err); return 2; }

    NSUInteger n = MIN(L.count, G.count);
    double sSR=0, sBi=0, shSR=0, shBi=0, shGT=0, consSR=0; int cnt=0; CVPixelBufferRef prev=NULL, prevOut=NULL;
    for (NSUInteger i=0;i<n;i++){
        CVPixelBufferRef low=(__bridge CVPixelBufferRef)L[i], gt=(__bridge CVPixelBufferRef)G[i];
        CVPixelBufferRef dst=PoolBuffer(srPool);
        VTFrameProcessorFrame *sf=[[VTFrameProcessorFrame alloc] initWithBuffer:low presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *pf=prev?[[VTFrameProcessorFrame alloc] initWithBuffer:prev presentationTimeStamp:kCMTimeZero]:nil;
        VTFrameProcessorFrame *pof=prevOut?[[VTFrameProcessorFrame alloc] initWithBuffer:prevOut presentationTimeStamp:kCMTimeZero]:nil;
        VTFrameProcessorFrame *of=[[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
        VTSuperResolutionScalerParameters *p=[[VTSuperResolutionScalerParameters alloc]
            initWithSourceFrame:sf previousFrame:pf previousOutputFrame:pof opticalFlow:nil
            submissionMode:(i==0?VTSuperResolutionScalerParametersSubmissionModeRandom:VTSuperResolutionScalerParametersSubmissionModeSequential)
            destinationFrame:of];
        dispatch_semaphore_t s=dispatch_semaphore_create(0); __block NSError *pe=nil;
        [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ pe=_e; dispatch_semaphore_signal(s);} ];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER); if (pe) NSLog(@"proc err %@", pe);
        CVPixelBufferRef bi=BilinearUp(low, lw*4, lh*4, biPool);
        CVPixelBufferRef back=BilinearUp(dst, lw, lh, lowPool);   // SR output downscaled back to input size
        sSR+=PSNRHalf(dst,gt); sBi+=PSNRHalf(bi,gt);
        shSR+=SharpnessHalf(dst); shBi+=SharpnessHalf(bi); shGT+=SharpnessHalf(gt);
        consSR+=PSNRHalf(back, low);                              // content consistency vs the actual input
        cnt++;
        CVPixelBufferRelease(bi); CVPixelBufferRelease(back);
        if (prevOut) CVPixelBufferRelease(prevOut);
        prev=low; prevOut=dst; // dst kept for next iter temporal ref
    }
    if (prevOut) CVPixelBufferRelease(prevOut);
    printf("\n=== SUPER-RESOLUTION (mean over %d frames vs ground truth) ===\n", cnt);
    printf("  -- fidelity (PSNR vs GT, RGB, peak=1.0) --\n");
    printf("  VideoToolbox SR (4x): %.2f dB   bilinear 4x: %.2f dB   (gain %+.2f dB)\n", sSR/cnt, sBi/cnt, sSR/cnt-sBi/cnt);
    printf("  NOTE: ML SR trades PSNR for detail; lower-than-bilinear PSNR is the expected\n");
    printf("        perception-distortion behavior, not an error. See detail + consistency below.\n");
    printf("  -- restored detail (mean gradient magnitude; higher = sharper) --\n");
    printf("  SR: %.5f   bilinear: %.5f   ground-truth: %.5f\n", shSR/cnt, shBi/cnt, shGT/cnt);
    printf("  SR recovers %.0f%% of GT's high-freq detail vs bilinear's %.0f%%\n",
           100.0*(shSR/cnt)/(shGT/cnt), 100.0*(shBi/cnt)/(shGT/cnt));
    printf("  -- content consistency (downscale(SR) vs input, PSNR) --\n");
    printf("  %.2f dB   (high => SR is faithful to the source content, no color/geometry drift)\n", consSR/cnt);
    return 0;
}

// Copy all plane data from src into an existing dst buffer (same format/size).
static void CopyPlanesInto(CVPixelBufferRef src, CVPixelBufferRef dst) {
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    if (CVPixelBufferIsPlanar(src)) {
        for (size_t p = 0; p < CVPixelBufferGetPlaneCount(src); p++) {
            const uint8_t *s = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
            uint8_t *d = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
            size_t rs = CVPixelBufferGetBytesPerRowOfPlane(src, p), rd = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
            size_t ph = CVPixelBufferGetHeightOfPlane(src, p), rb = MIN(rs, rd);
            for (size_t y = 0; y < ph; y++) memcpy(d + y*rd, s + y*rs, rb);
        }
    } else {
        const uint8_t *s = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
        uint8_t *d = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
        size_t rs = CVPixelBufferGetBytesPerRow(src), rd = CVPixelBufferGetBytesPerRow(dst);
        size_t hh = CVPixelBufferGetHeight(src), rb = MIN(rs, rd);
        for (size_t y = 0; y < hh; y++) memcpy(d + y*rd, s + y*rs, rb);
    }
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(dst, 0);
}

// Generic deep copy preserving format/planes (for keeping prev frame without decoder aliasing).
static CVPixelBufferRef DeepCopyLike(CVPixelBufferRef src) {
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    NSDictionary *attr = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferRef dst = NULL;
    CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, (__bridge CFDictionaryRef)attr, &dst);
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    if (CVPixelBufferIsPlanar(src)) {
        for (size_t p = 0; p < CVPixelBufferGetPlaneCount(src); p++) {
            const uint8_t *s = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
            uint8_t *d = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(dst, p);
            size_t rs = CVPixelBufferGetBytesPerRowOfPlane(src, p), rd = CVPixelBufferGetBytesPerRowOfPlane(dst, p);
            size_t ph = CVPixelBufferGetHeightOfPlane(src, p), rb = MIN(rs, rd);
            for (size_t y = 0; y < ph; y++) memcpy(d + y*rd, s + y*rs, rb);
        }
    } else {
        const uint8_t *s = (const uint8_t *)CVPixelBufferGetBaseAddress(src);
        uint8_t *d = (uint8_t *)CVPixelBufferGetBaseAddress(dst);
        size_t rs = CVPixelBufferGetBytesPerRow(src), rd = CVPixelBufferGetBytesPerRow(dst), rb = MIN(rs, rd);
        for (size_t y = 0; y < h; y++) memcpy(d + y*rd, s + y*rs, rb);
    }
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(dst, 0);
    return dst;
}

// Benchmark VTLowLatencyFrameInterpolation per-frame latency (420v / NV12, 8-bit YUV).
static int cmd_ll_bench(NSString *inP) API_AVAILABLE(macos(26.0)) {
    if (!VTLowLatencyFrameInterpolationConfiguration.isSupported) { NSLog(@"LowLatency unsupported"); return 2; }
    SrcInfo si; if (!OpenSource(inP, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, &si)) return 2;
    NSInteger w = si.w, h = si.h;
    VTLowLatencyFrameInterpolationConfiguration *cfg =
        [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:w frameHeight:h numberOfInterpolatedFrames:1];
    if (!cfg) { NSLog(@"LL config nil %ldx%ld", (long)w,(long)h); return 2; }
    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    CVPixelBufferPoolRef dstPool = MakePool(cfg.destinationPixelBufferAttributes, w, h, fmt);
    VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
    NSError *err = nil;
    if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession: %@", err); return 2; }

    CVPixelBufferRef prev = NULL; int cnt = 0; double totns = 0;
    CMSampleBufferRef sample;
    while ((sample = [si.output copyNextSampleBuffer])) {
        CVPixelBufferRef cur = DeepCopyLike(CMSampleBufferGetImageBuffer(sample));
        CFRelease(sample);
        if (prev) {
            CVPixelBufferRef dst = PoolBuffer(dstPool);
            VTFrameProcessorFrame *sf = [[VTFrameProcessorFrame alloc] initWithBuffer:cur presentationTimeStamp:kCMTimeZero];
            VTFrameProcessorFrame *pf = [[VTFrameProcessorFrame alloc] initWithBuffer:prev presentationTimeStamp:kCMTimeZero];
            VTFrameProcessorFrame *of = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
            VTLowLatencyFrameInterpolationParameters *p = [[VTLowLatencyFrameInterpolationParameters alloc]
                initWithSourceFrame:sf previousFrame:pf interpolationPhase:@[@0.5] destinationFrames:@[of]];
            struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC_RAW, &t0);
            dispatch_semaphore_t s = dispatch_semaphore_create(0); __block NSError *pe = nil;
            [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ pe=_e; dispatch_semaphore_signal(s); }];
            dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
            clock_gettime(CLOCK_MONOTONIC_RAW, &t1);
            if (pe) NSLog(@"proc err: %@", pe);
            totns += (t1.tv_sec-t0.tv_sec)*1e9 + (t1.tv_nsec-t0.tv_nsec);
            cnt++;
            CVPixelBufferRelease(dst);
            CVPixelBufferRelease(prev);
        }
        prev = cur;
    }
    if (prev) CVPixelBufferRelease(prev);
    double avg = cnt ? totns/cnt/1e6 : 0;
    printf("LowLatency interp %ldx%ld: %d frames, avg %.1f ms/frame -> %.1f interp/s (need >=24 for 24->48)\n",
           (long)w,(long)h, cnt, avg, avg>0?1000.0/avg:0);
    return 0;
}

// Benchmark VTLowLatencySuperResolutionScaler (420v, fixed 2x, input <=960x960, no model/temporal).
static int cmd_ll_sr_bench(NSString *inP) API_AVAILABLE(macos(26.0)) {
    if (!VTLowLatencySuperResolutionScalerConfiguration.isSupported) { NSLog(@"LL-SR unsupported"); return 2; }
    SrcInfo si; if (!OpenSource(inP, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, &si)) return 2;
    NSInteger w = si.w, h = si.h;
    NSArray<NSNumber*> *sf = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:w frameHeight:h];
    if (sf.count == 0) { NSLog(@"LL-SR: no supported scale for %ldx%ld (max 960x960)", (long)w,(long)h); return 2; }
    float scale = sf.firstObject.floatValue;
    VTLowLatencySuperResolutionScalerConfiguration *cfg =
        [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:scale];
    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    NSInteger ow = (NSInteger)(w*scale), oh = (NSInteger)(h*scale);
    CVPixelBufferPoolRef srcPool = MakePool(cfg.sourcePixelBufferAttributes, w, h, fmt);
    CVPixelBufferPoolRef dstPool = MakePool(cfg.destinationPixelBufferAttributes, ow, oh, fmt);
    VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
    NSError *err = nil;
    if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession: %@", err); return 2; }
    int cnt = 0; double totns = 0; CMSampleBufferRef sample;
    while ((sample = [si.output copyNextSampleBuffer])) {
        CVPixelBufferRef cur = PoolBuffer(srcPool);            // source must match config's required attributes
        CopyPlanesInto(CMSampleBufferGetImageBuffer(sample), cur);
        CFRelease(sample);
        CVPixelBufferRef dst = PoolBuffer(dstPool);
        VTFrameProcessorFrame *sfm = [[VTFrameProcessorFrame alloc] initWithBuffer:cur presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *of = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
        VTLowLatencySuperResolutionScalerParameters *p = [[VTLowLatencySuperResolutionScalerParameters alloc]
            initWithSourceFrame:sfm destinationFrame:of];
        struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC_RAW, &t0);
        dispatch_semaphore_t s = dispatch_semaphore_create(0); __block NSError *pe = nil;
        [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ pe=_e; dispatch_semaphore_signal(s); }];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
        clock_gettime(CLOCK_MONOTONIC_RAW, &t1);
        if (pe) NSLog(@"proc err: %@", pe);
        totns += (t1.tv_sec-t0.tv_sec)*1e9 + (t1.tv_nsec-t0.tv_nsec);
        cnt++;
        CVPixelBufferRelease(cur); CVPixelBufferRelease(dst);
    }
    double avg = cnt ? totns/cnt/1e6 : 0;
    printf("LowLatency SR %ldx%ld -> %ldx%ld (%.1fx): %d frames, avg %.1f ms/frame -> %.1f fps\n",
           (long)w,(long)h,(long)ow,(long)oh, scale, cnt, avg, avg>0?1000.0/avg:0);
    return 0;
}

// ----- interp: 2x frame rate via VTFrameRateConversion -----
static int cmd_interp(NSString *inP, NSString *outP) API_AVAILABLE(macos(15.4)) {
    if (!VTFrameRateConversionConfiguration.isSupported) { NSLog(@"FRC unsupported"); return 2; }
    // We need source dimensions first to build config. Peek with a throwaway reader at 720p default fmt? Instead open source twice:
    SrcInfo probe; if (!OpenSource(inP, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, &probe)) return 2;
    NSInteger w = probe.w, h = probe.h; double fps = probe.fps;
    [probe.reader cancelReading];

    VTFrameRateConversionConfiguration *cfg =
        [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:w frameHeight:h
            usePrecomputedFlow:NO qualityPrioritization:VTFrameRateConversionConfigurationQualityPrioritizationQuality
            revision:VTFrameRateConversionConfigurationRevision1];
    if (!cfg) { NSLog(@"FRC config nil for %ldx%ld", (long)w,(long)h); return 2; }
    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    NSLog(@"interp %ldx%ld @%.3ffps -> %.3ffps, fmt=%@", (long)w,(long)h, fps, fps*2, FourCCString(fmt));

    SrcInfo si; if (!OpenSource(inP, fmt, &si)) return 2;
    CVPixelBufferPoolRef dstPool = MakePool(cfg.destinationPixelBufferAttributes, w, h, fmt);
    if (!dstPool) return 2;

    VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
    NSError *err = nil;
    if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession: %@", err); return 2; }

    Sink sk; if (!OpenSink(outP, w, h, &sk)) return 2;

    CVPixelBufferRef prev = NULL; int64_t outIdx = 0; int pairs = 0; BOOL first = YES;
    CMSampleBufferRef sample;
    while ((sample = [si.output copyNextSampleBuffer])) {
        CVPixelBufferRef cur = DeepCopyRGhA(CMSampleBufferGetImageBuffer(sample)); // owned, alias-safe
        CFRelease(sample);
        if (prev) {
            // write prev (original frame)
            AppendFrame(&sk, prev, outIdx++, fps*2);
            // interpolate one frame at 0.5 between prev(source) and cur(next)
            CVPixelBufferRef dst = PoolBuffer(dstPool);
            VTFrameProcessorFrame *src = [[VTFrameProcessorFrame alloc] initWithBuffer:prev presentationTimeStamp:kCMTimeZero];
            VTFrameProcessorFrame *nxt = [[VTFrameProcessorFrame alloc] initWithBuffer:cur presentationTimeStamp:kCMTimeZero];
            VTFrameProcessorFrame *out = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
            VTFrameRateConversionParameters *p =
                [[VTFrameRateConversionParameters alloc] initWithSourceFrame:src nextFrame:nxt opticalFlow:nil
                    interpolationPhase:@[@0.5]
                    submissionMode:(first ? VTFrameRateConversionParametersSubmissionModeRandom
                                          : VTFrameRateConversionParametersSubmissionModeSequential)
                    destinationFrames:@[out]];
            first = NO;
            dispatch_semaphore_t s = dispatch_semaphore_create(0);
            __block NSError *perr = nil;
            [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){
                perr = _e; dispatch_semaphore_signal(s); }];
            dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
            if (perr) { NSLog(@"process err: %@", perr); }
            AppendFrame(&sk, dst, outIdx++, fps*2);
            CVPixelBufferRelease(dst);
            CVPixelBufferRelease(prev);
            pairs++;
        }
        prev = cur;
    }
    if (prev) { AppendFrame(&sk, prev, outIdx++, fps*2); CVPixelBufferRelease(prev); }
    Finish(&sk);
    CVPixelBufferPoolRelease(dstPool);
    NSLog(@"done: %d interpolated frames, %lld output frames -> %@", pairs, outIdx, outP);
    return 0;
}

// ----- sr: super-resolution via VTSuperResolutionScaler -----
static int cmd_sr(NSString *inP, NSString *outP) API_AVAILABLE(macos(26.0)) {
    if (!VTSuperResolutionScalerConfiguration.isSupported) { NSLog(@"SR unsupported"); return 2; }
    SrcInfo probe; if (!OpenSource(inP, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, &probe)) return 2;
    NSInteger w = probe.w, h = probe.h; double fps = probe.fps;
    [probe.reader cancelReading];
    if (w > 1920 || h > 1080) { NSLog(@"SR source must be <=1920x1080, got %ldx%ld", (long)w,(long)h); return 2; }

    NSArray<NSNumber*> *sf = VTSuperResolutionScalerConfiguration.supportedScaleFactors;
    NSLog(@"supportedScaleFactors: %@", sf);
    NSInteger scale = sf.firstObject.integerValue; if (scale < 2) scale = 2;

    VTSuperResolutionScalerConfiguration *cfg =
        [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:scale
            inputType:VTSuperResolutionScalerConfigurationInputTypeVideo usePrecomputedFlow:NO
            qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
            revision:VTSuperResolutionScalerConfiguration.defaultRevision];
    if (!cfg) { NSLog(@"SR config nil (scale=%ld dims=%ldx%ld)", (long)scale,(long)w,(long)h); return 2; }

    if (cfg.configurationModelStatus != VTSuperResolutionScalerConfigurationModelStatusReady) {
        NSLog(@"SR model not ready (status=%ld) — downloading...", (long)cfg.configurationModelStatus);
        dispatch_semaphore_t s = dispatch_semaphore_create(0);
        __block NSError *derr = nil;
        [cfg downloadConfigurationModelWithCompletionHandler:^(NSError *e){ derr = e; dispatch_semaphore_signal(s); }];
        while (dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, 2*NSEC_PER_SEC))) {
            NSLog(@"  model download %.0f%%", cfg.configurationModelPercentageAvailable*100);
        }
        if (derr) { NSLog(@"model download failed: %@", derr); return 2; }
        NSLog(@"  model ready");
    }

    OSType fmt = cfg.frameSupportedPixelFormats.firstObject.unsignedIntValue;
    NSInteger ow = w*scale, oh = h*scale;
    NSLog(@"sr %ldx%ld -> %ldx%ld (x%ld), fmt=%@", (long)w,(long)h,(long)ow,(long)oh,(long)scale, FourCCString(fmt));

    SrcInfo si; if (!OpenSource(inP, fmt, &si)) return 2;
    CVPixelBufferPoolRef dstPool = MakePool(cfg.destinationPixelBufferAttributes, ow, oh, fmt);
    if (!dstPool) return 2;

    VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
    NSError *err = nil;
    if (![proc startSessionWithConfiguration:cfg error:&err]) { NSLog(@"startSession: %@", err); return 2; }

    Sink sk; if (!OpenSink(outP, ow, oh, &sk)) return 2;

    CVPixelBufferRef prev = NULL, prevOut = NULL; int64_t idx = 0; BOOL first = YES;
    CMSampleBufferRef sample;
    while ((sample = [si.output copyNextSampleBuffer])) {
        CVPixelBufferRef cur = DeepCopyRGhA(CMSampleBufferGetImageBuffer(sample)); // owned, alias-safe
        CFRelease(sample);
        CVPixelBufferRef dst = PoolBuffer(dstPool);
        VTFrameProcessorFrame *src = [[VTFrameProcessorFrame alloc] initWithBuffer:cur presentationTimeStamp:kCMTimeZero];
        VTFrameProcessorFrame *pf = prev ? [[VTFrameProcessorFrame alloc] initWithBuffer:prev presentationTimeStamp:kCMTimeZero] : nil;
        VTFrameProcessorFrame *pof = prevOut ? [[VTFrameProcessorFrame alloc] initWithBuffer:prevOut presentationTimeStamp:kCMTimeZero] : nil;
        VTFrameProcessorFrame *out = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
        VTSuperResolutionScalerParameters *p =
            [[VTSuperResolutionScalerParameters alloc] initWithSourceFrame:src previousFrame:pf previousOutputFrame:pof
                opticalFlow:nil
                submissionMode:(first ? VTSuperResolutionScalerParametersSubmissionModeRandom
                                      : VTSuperResolutionScalerParametersSubmissionModeSequential)
                destinationFrame:out];
        first = NO;
        dispatch_semaphore_t s = dispatch_semaphore_create(0);
        __block NSError *perr = nil;
        [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){
            perr = _e; dispatch_semaphore_signal(s); }];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
        if (perr) { NSLog(@"process err: %@", perr); }
        AppendFrame(&sk, dst, idx++, fps);
        if (prev) CVPixelBufferRelease(prev);
        if (prevOut) CVPixelBufferRelease(prevOut);
        prev = cur; prevOut = dst; // keep for next iteration
    }
    if (prev) CVPixelBufferRelease(prev);
    if (prevOut) CVPixelBufferRelease(prevOut);
    Finish(&sk);
    CVPixelBufferPoolRelease(dstPool);
    NSLog(@"done: %lld frames upscaled -> %@", idx, outP);
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: vtcli probe|interp|sr ...\n"); return 1; }
        NSString *cmd = [NSString stringWithUTF8String:argv[1]];
        if ([cmd isEqualToString:@"probe"]) return cmd_probe();
        if ([cmd isEqualToString:@"interp"] && argc >= 4) {
            if (@available(macOS 15.4, *)) return cmd_interp(@(argv[2]), @(argv[3]));
            fprintf(stderr, "needs macOS 15.4+\n"); return 2;
        }
        if ([cmd isEqualToString:@"sr"] && argc >= 4) {
            if (@available(macOS 26.0, *)) return cmd_sr(@(argv[2]), @(argv[3]));
            fprintf(stderr, "needs macOS 26.0+\n"); return 2;
        }
        if ([cmd isEqualToString:@"verify-interp"] && argc >= 3) {
            if (@available(macOS 15.4, *)) return cmd_verify_interp(@(argv[2]));
            fprintf(stderr, "needs macOS 15.4+\n"); return 2;
        }
        if ([cmd isEqualToString:@"ll-bench"] && argc >= 3) {
            if (@available(macOS 26.0, *)) return cmd_ll_bench(@(argv[2]));
            fprintf(stderr, "needs macOS 26.0+\n"); return 2;
        }
        if ([cmd isEqualToString:@"ll-sr-bench"] && argc >= 3) {
            if (@available(macOS 26.0, *)) return cmd_ll_sr_bench(@(argv[2]));
            fprintf(stderr, "needs macOS 26.0+\n"); return 2;
        }
        if ([cmd isEqualToString:@"verify-sr"] && argc >= 4) {
            if (@available(macOS 26.0, *)) return cmd_verify_sr(@(argv[2]), @(argv[3]));
            fprintf(stderr, "needs macOS 26.0+\n"); return 2;
        }
        fprintf(stderr, "bad args\n"); return 1;
    }
}
