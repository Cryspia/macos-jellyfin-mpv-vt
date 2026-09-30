// vsvt — VapourSynth (VSAPI4) plugin bridging to Apple VideoToolbox VTFrameProcessor.
//
// vt.Interp(clip, factor=2) — increases frame rate by `factor` using VTFrameRateConversion
// (macOS 15.4+). Original frames pass through untouched (bit-exact); only the synthesized
// in-between frames are produced by VideoToolbox.
//
// Input must be planar RGB float: RGBH (16-bit half, preferred — matches VT's RGhA exactly)
// or RGBS (32-bit float). Convert in the .vpy with e.g. core.resize.Bicubic(format=vs.RGBH,...).
//
// Build: ./build.sh

#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#include <atomic>
#include "VapourSynth4.h"
#include "VSHelper4.h"

// ---- CVPixelBuffer helpers (IOSurface-backed RGhA, the only format VTFrameRateConversion accepts) ----
static CVPixelBufferPoolRef MakePoolRGhA(NSDictionary *attrs, int w, int h) {
    NSMutableDictionary *a = [attrs mutableCopy] ?: [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    a[(id)kCVPixelBufferPixelFormatTypeKey] = @(kCVPixelFormatType_64RGBAHalf);
    a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)a, &pool);
    return pool;
}
static CVPixelBufferRef PoolBuf(CVPixelBufferPoolRef pool) {
    CVPixelBufferRef pb = NULL;
    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    return pb;
}
// Pool of a specific pixel format (used for LowLatency SR's 420v / NV12 buffers).
static CVPixelBufferPoolRef MakePoolFmt(NSDictionary *attrs, int w, int h, OSType fmt) {
    NSMutableDictionary *a = [attrs mutableCopy] ?: [NSMutableDictionary dictionary];
    a[(id)kCVPixelBufferWidthKey] = @(w);
    a[(id)kCVPixelBufferHeightKey] = @(h);
    a[(id)kCVPixelBufferPixelFormatTypeKey] = @(fmt);
    a[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    CVPixelBufferPoolRef pool = NULL;
    CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)a, &pool);
    return pool;
}

// VS YUV420P8 (planar Y,U,V) <-> NV12 / 420v (Y plane + interleaved CbCr). Raw value copy (no color math).
static void PackVS420toNV12(const VSAPI *vsapi, const VSFrame *f, CVPixelBufferRef pb) {
    int yw = vsapi->getFrameWidth(f,0), yh = vsapi->getFrameHeight(f,0);
    int cw = vsapi->getFrameWidth(f,1), ch = vsapi->getFrameHeight(f,1);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *yd = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb,0); size_t yds = CVPixelBufferGetBytesPerRowOfPlane(pb,0);
    uint8_t *uvd = (uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb,1); size_t uvds = CVPixelBufferGetBytesPerRowOfPlane(pb,1);
    const uint8_t *ys = vsapi->getReadPtr(f,0); ptrdiff_t yss = vsapi->getStride(f,0);
    const uint8_t *us = vsapi->getReadPtr(f,1); ptrdiff_t uss = vsapi->getStride(f,1);
    const uint8_t *vs = vsapi->getReadPtr(f,2); ptrdiff_t vss = vsapi->getStride(f,2);
    for (int y = 0; y < yh; y++) memcpy(yd + (size_t)y*yds, ys + (size_t)y*yss, yw);
    for (int y = 0; y < ch; y++) {
        uint8_t *row = uvd + (size_t)y*uvds; const uint8_t *ur = us + (size_t)y*uss, *vr = vs + (size_t)y*vss;
        for (int x = 0; x < cw; x++) { row[2*x] = ur[x]; row[2*x+1] = vr[x]; }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}
static void UnpackNV12toVS420(const VSAPI *vsapi, CVPixelBufferRef pb, VSFrame *f) {
    int yw = vsapi->getFrameWidth(f,0), yh = vsapi->getFrameHeight(f,0);
    int cw = vsapi->getFrameWidth(f,1), ch = vsapi->getFrameHeight(f,1);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *yd = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb,0); size_t yds = CVPixelBufferGetBytesPerRowOfPlane(pb,0);
    const uint8_t *uvd = (const uint8_t*)CVPixelBufferGetBaseAddressOfPlane(pb,1); size_t uvds = CVPixelBufferGetBytesPerRowOfPlane(pb,1);
    uint8_t *ys = vsapi->getWritePtr(f,0); ptrdiff_t yss = vsapi->getStride(f,0);
    uint8_t *us = vsapi->getWritePtr(f,1); ptrdiff_t uss = vsapi->getStride(f,1);
    uint8_t *vs = vsapi->getWritePtr(f,2); ptrdiff_t vss = vsapi->getStride(f,2);
    for (int y = 0; y < yh; y++) memcpy(ys + (size_t)y*yss, yd + (size_t)y*yds, yw);
    for (int y = 0; y < ch; y++) {
        const uint8_t *row = uvd + (size_t)y*uvds; uint8_t *ur = us + (size_t)y*uss, *vr = vs + (size_t)y*vss;
        for (int x = 0; x < cw; x++) { ur[x] = row[2*x]; vr[x] = row[2*x+1]; }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

// ---- VS planar RGB (half or float) <-> packed RGhA (RGBA half) ----
// VapourSynth RGB plane order is R=0, G=1, B=2.
static void PackVStoRGhA(const VSAPI *vsapi, const VSFrame *f, CVPixelBufferRef pb) {
    int w = vsapi->getFrameWidth(f, 0), h = vsapi->getFrameHeight(f, 0);
    const VSVideoFormat *fmt = vsapi->getVideoFrameFormat(f);
    bool half = (fmt->bytesPerSample == 2);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *db = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
    size_t ds = CVPixelBufferGetBytesPerRow(pb);
    const uint8_t *p0 = vsapi->getReadPtr(f,0), *p1 = vsapi->getReadPtr(f,1), *p2 = vsapi->getReadPtr(f,2);
    ptrdiff_t s0 = vsapi->getStride(f,0), s1 = vsapi->getStride(f,1), s2 = vsapi->getStride(f,2);
    for (int y = 0; y < h; y++) {
        __fp16 *o = (__fp16 *)(db + (size_t)y*ds);
        if (half) {
            const __fp16 *r=(const __fp16*)(p0+y*s0), *g=(const __fp16*)(p1+y*s1), *b=(const __fp16*)(p2+y*s2);
            for (int x=0;x<w;x++){ o[x*4]=r[x]; o[x*4+1]=g[x]; o[x*4+2]=b[x]; o[x*4+3]=(__fp16)1.0f; }
        } else {
            const float *r=(const float*)(p0+y*s0), *g=(const float*)(p1+y*s1), *b=(const float*)(p2+y*s2);
            for (int x=0;x<w;x++){ o[x*4]=(__fp16)r[x]; o[x*4+1]=(__fp16)g[x]; o[x*4+2]=(__fp16)b[x]; o[x*4+3]=(__fp16)1.0f; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}
static void UnpackRGhAtoVS(const VSAPI *vsapi, CVPixelBufferRef pb, VSFrame *f) {
    int w = vsapi->getFrameWidth(f, 0), h = vsapi->getFrameHeight(f, 0);
    const VSVideoFormat *fmt = vsapi->getVideoFrameFormat(f);
    bool half = (fmt->bytesPerSample == 2);
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *sb = (const uint8_t *)CVPixelBufferGetBaseAddress(pb);
    size_t ss = CVPixelBufferGetBytesPerRow(pb);
    uint8_t *p0 = vsapi->getWritePtr(f,0), *p1 = vsapi->getWritePtr(f,1), *p2 = vsapi->getWritePtr(f,2);
    ptrdiff_t s0 = vsapi->getStride(f,0), s1 = vsapi->getStride(f,1), s2 = vsapi->getStride(f,2);
    for (int y = 0; y < h; y++) {
        const __fp16 *i = (const __fp16 *)(sb + (size_t)y*ss);
        if (half) {
            __fp16 *r=(__fp16*)(p0+y*s0), *g=(__fp16*)(p1+y*s1), *b=(__fp16*)(p2+y*s2);
            for (int x=0;x<w;x++){ r[x]=i[x*4]; g[x]=i[x*4+1]; b[x]=i[x*4+2]; }
        } else {
            float *r=(float*)(p0+y*s0), *g=(float*)(p1+y*s1), *b=(float*)(p2+y*s2);
            for (int x=0;x<w;x++){ r[x]=(float)i[x*4]; g[x]=(float)i[x*4+1]; b[x]=(float)i[x*4+2]; }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
}

// ---- VT session wrapper (one per filter instance) ----
API_AVAILABLE(macos(15.4))
@interface VTInterp : NSObject
- (instancetype)initWithWidth:(int)w height:(int)h engines:(int)nEngines quality:(int)q err:(NSString **)err;
- (CVPixelBufferRef)newSrcBuffer;
- (CVPixelBufferRef)interpFrom:(CVPixelBufferRef)a to:(CVPixelBufferRef)b phase:(float)ph;
- (void)tally:(BOOL)ok;
@end

@implementation VTInterp {
    NSMutableArray<VTFrameProcessor *> *_procs;   // pool of independent sessions for concurrency
    NSMutableArray<NSLock *> *_locks;             // one lock per session (sessions aren't reentrant)
    int _nEngines;
    std::atomic<unsigned> _rr;
    CVPixelBufferPoolRef _srcPool, _dstPool;
    std::atomic<long> _nVT, _nFail;
    std::atomic<long long> _vtNanos;
    std::atomic<long long> _firstNs, _lastNs;
}
- (void)tally:(BOOL)ok { if (ok) _nVT.fetch_add(1); else _nFail.fetch_add(1); }
- (instancetype)initWithWidth:(int)w height:(int)h engines:(int)nEngines quality:(int)q err:(NSString **)err {
    if (!(self = [super init])) return nil;
    if (nEngines < 1) nEngines = 1;
    _nEngines = nEngines;
    if (!VTFrameRateConversionConfiguration.isSupported) { *err = @"VTFrameRateConversion unsupported"; return nil; }
    VTFrameRateConversionConfiguration *cfg =
        [[VTFrameRateConversionConfiguration alloc] initWithFrameWidth:w frameHeight:h
            usePrecomputedFlow:NO qualityPrioritization:(q ? VTFrameRateConversionConfigurationQualityPrioritizationQuality
                                                           : VTFrameRateConversionConfigurationQualityPrioritizationNormal)
            revision:VTFrameRateConversionConfiguration.defaultRevision];
    if (!cfg) { *err = [NSString stringWithFormat:@"VT config nil for %dx%d (dims out of range?)", w, h]; return nil; }
    _procs = [NSMutableArray array];
    _locks = [NSMutableArray array];
    for (int i = 0; i < _nEngines; i++) {
        VTFrameProcessor *proc = [[VTFrameProcessor alloc] init];
        NSError *e = nil;
        if (![proc startSessionWithConfiguration:cfg error:&e]) { *err = e.description ?: @"startSession failed"; return nil; }
        [_procs addObject:proc];
        [_locks addObject:[NSLock new]];
    }
    _srcPool = MakePoolRGhA(cfg.sourcePixelBufferAttributes, w, h);
    _dstPool = MakePoolRGhA(cfg.destinationPixelBufferAttributes, w, h);
    if (!_srcPool || !_dstPool) { *err = @"pixel buffer pool create failed"; return nil; }
    return self;
}
- (CVPixelBufferRef)newSrcBuffer { return PoolBuf(_srcPool); }
- (CVPixelBufferRef)interpFrom:(CVPixelBufferRef)a to:(CVPixelBufferRef)b phase:(float)ph {
    CVPixelBufferRef dst = PoolBuf(_dstPool);
    VTFrameProcessorFrame *sf = [[VTFrameProcessorFrame alloc] initWithBuffer:a presentationTimeStamp:kCMTimeZero];
    VTFrameProcessorFrame *nf = [[VTFrameProcessorFrame alloc] initWithBuffer:b presentationTimeStamp:kCMTimeZero];
    VTFrameProcessorFrame *of = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
    VTFrameRateConversionParameters *p = [[VTFrameRateConversionParameters alloc]
        initWithSourceFrame:sf nextFrame:nf opticalFlow:nil interpolationPhase:@[@(ph)]
        submissionMode:VTFrameRateConversionParametersSubmissionModeRandom destinationFrames:@[of]];
    unsigned idx = _rr.fetch_add(1) % (unsigned)_nEngines;   // round-robin across sessions
    NSLock *lk = _locks[idx];
    VTFrameProcessor *proc = _procs[idx];
    struct timespec t0, t1;
    [lk lock];   // each session is serial, but different sessions run concurrently
    clock_gettime(CLOCK_MONOTONIC_RAW, &t0);   // time pure compute, excluding lock-wait
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ dispatch_semaphore_signal(s); }];
    dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
    clock_gettime(CLOCK_MONOTONIC_RAW, &t1);
    [lk unlock];
    long long n0 = t0.tv_sec*1000000000LL + t0.tv_nsec, n1 = t1.tv_sec*1000000000LL + t1.tv_nsec;
    _vtNanos.fetch_add(n1 - n0);
    long long zero = 0; _firstNs.compare_exchange_strong(zero, n0);   // first call only
    long long cur = _lastNs.load(); while (n1 > cur && !_lastNs.compare_exchange_weak(cur, n1)) {}
    return dst;
}
- (void)dealloc {
    long n = _nVT.load();
    double avgms = n ? (double)_vtNanos.load() / n / 1e6 : 0;
    double wallS = (_lastNs.load() - _firstNs.load()) / 1e9;
    double tput = wallS > 0 ? n / wallS : 0;   // true concurrent interp/s across all engines
    NSLog(@"[vsvt] interps=%ld fallbacks=%ld engines=%d  latency=%.1f ms/frame  concurrent throughput=%.1f interp/s (need >=24 for 24->48 realtime)",
          n, _nFail.load(), _nEngines, avgms, tput);
    if (_srcPool) CVPixelBufferPoolRelease(_srcPool);
    if (_dstPool) CVPixelBufferPoolRelease(_dstPool);
}
@end

// ---- VT super-resolution session wrapper (macOS 26+, fixed 4x, input <=1920x1080) ----
API_AVAILABLE(macos(26.0))
@interface VTSuperRes : NSObject
- (instancetype)initWithWidth:(int)w height:(int)h scale:(int)scale err:(NSString **)err;
- (CVPixelBufferRef)newSrcBuffer;
- (CVPixelBufferRef)upscale:(CVPixelBufferRef)src;
@end

@implementation VTSuperRes {
    VTFrameProcessor *_proc;
    CVPixelBufferPoolRef _srcPool, _dstPool;
    NSLock *_lock;
    std::atomic<long> _n;
    std::atomic<long long> _vtNanos, _firstNs, _lastNs;
}
- (instancetype)initWithWidth:(int)w height:(int)h scale:(int)scale err:(NSString **)err {
    if (!(self = [super init])) return nil;
    _lock = [NSLock new];
    if (!VTSuperResolutionScalerConfiguration.isSupported) { *err = @"VTSuperResolutionScaler unsupported"; return nil; }
    VTSuperResolutionScalerConfiguration *cfg =
        [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:scale
            inputType:VTSuperResolutionScalerConfigurationInputTypeVideo usePrecomputedFlow:NO
            qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
            revision:VTSuperResolutionScalerConfiguration.defaultRevision];
    if (!cfg) { *err = [NSString stringWithFormat:@"SR config nil (input %dx%d must be <=1920x1080 and scale=%d must be supported)", w, h, scale]; return nil; }
    if (cfg.configurationModelStatus != VTSuperResolutionScalerConfigurationModelStatusReady) {
        NSLog(@"[vsvt] downloading super-resolution model (one-time)...");
        dispatch_semaphore_t s = dispatch_semaphore_create(0); __block NSError *de = nil;
        [cfg downloadConfigurationModelWithCompletionHandler:^(NSError *e){ de = e; dispatch_semaphore_signal(s); }];
        dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
        if (de) { *err = de.description ?: @"SR model download failed"; return nil; }
        NSLog(@"[vsvt] super-resolution model ready");
    }
    _proc = [[VTFrameProcessor alloc] init];
    NSError *e = nil;
    if (![_proc startSessionWithConfiguration:cfg error:&e]) { *err = e.description ?: @"SR startSession failed"; return nil; }
    _srcPool = MakePoolRGhA(cfg.sourcePixelBufferAttributes, w, h);
    _dstPool = MakePoolRGhA(cfg.destinationPixelBufferAttributes, w*scale, h*scale);
    if (!_srcPool || !_dstPool) { *err = @"SR pixel buffer pool create failed"; return nil; }
    return self;
}
- (CVPixelBufferRef)newSrcBuffer { return PoolBuf(_srcPool); }
- (CVPixelBufferRef)upscale:(CVPixelBufferRef)src {
    CVPixelBufferRef dst = PoolBuf(_dstPool);
    VTFrameProcessorFrame *sf = [[VTFrameProcessorFrame alloc] initWithBuffer:src presentationTimeStamp:kCMTimeZero];
    VTFrameProcessorFrame *of = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
    // Per-frame independent SR (no temporal context) — keeps the VS filter parallel-safe.
    VTSuperResolutionScalerParameters *p = [[VTSuperResolutionScalerParameters alloc]
        initWithSourceFrame:sf previousFrame:nil previousOutputFrame:nil opticalFlow:nil
        submissionMode:VTSuperResolutionScalerParametersSubmissionModeRandom destinationFrame:of];
    struct timespec t0, t1;
    [_lock lock];
    clock_gettime(CLOCK_MONOTONIC_RAW, &t0);   // pure compute, excluding lock-wait
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [_proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ dispatch_semaphore_signal(s); }];
    dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
    clock_gettime(CLOCK_MONOTONIC_RAW, &t1);
    [_lock unlock];
    long long n0 = t0.tv_sec*1000000000LL+t0.tv_nsec, n1 = t1.tv_sec*1000000000LL+t1.tv_nsec;
    _n.fetch_add(1); _vtNanos.fetch_add(n1-n0);
    long long zero=0; _firstNs.compare_exchange_strong(zero, n0);
    long long cur=_lastNs.load(); while (n1>cur && !_lastNs.compare_exchange_weak(cur, n1)) {}
    return dst;
}
- (void)dealloc {
    long n = _n.load(); double avgms = n ? (double)_vtNanos.load()/n/1e6 : 0;
    double wallS = (_lastNs.load()-_firstNs.load())/1e9, tput = wallS>0 ? n/wallS : 0;
    NSLog(@"[vsvt] SR frames=%ld  latency=%.1f ms/frame  throughput=%.1f frames/s", n, avgms, tput);
    if (_srcPool) CVPixelBufferPoolRelease(_srcPool);
    if (_dstPool) CVPixelBufferPoolRelease(_dstPool);
}
@end

// ---- LowLatency super-resolution (macOS 26+, fixed 2x, input <=960x960, 420v 8-bit, no model/temporal) ----
API_AVAILABLE(macos(26.0))
@interface VTSuperResLL : NSObject
- (instancetype)initWithWidth:(int)w height:(int)h err:(NSString **)err;
- (CVPixelBufferRef)newSrcBuffer;
- (CVPixelBufferRef)upscale:(CVPixelBufferRef)src;
@property (nonatomic, readonly) int scale;
@end

@implementation VTSuperResLL {
    VTFrameProcessor *_proc;
    CVPixelBufferPoolRef _srcPool, _dstPool;
    NSLock *_lock;
    int _scale;
    std::atomic<long> _n;
    std::atomic<long long> _vtNanos, _firstNs, _lastNs;
}
- (instancetype)initWithWidth:(int)w height:(int)h err:(NSString **)err {
    if (!(self = [super init])) return nil;
    _lock = [NSLock new];
    if (!VTLowLatencySuperResolutionScalerConfiguration.isSupported) { *err = @"VTLowLatencySuperResolutionScaler unsupported"; return nil; }
    NSArray<NSNumber*> *sf = [VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:w frameHeight:h];
    // macOS 27 may advertise more scale factors. This filter promises exactly 2x.
    if (![sf containsObject:@2.0f]) { *err = [NSString stringWithFormat:@"LowLatency SR: 2x unsupported for %dx%d", w, h]; return nil; }
    float scale = 2.0f; _scale = 2;
    VTLowLatencySuperResolutionScalerConfiguration *cfg =
        [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:w frameHeight:h scaleFactor:scale];
    _proc = [[VTFrameProcessor alloc] init];
    NSError *e = nil;
    if (![_proc startSessionWithConfiguration:cfg error:&e]) { *err = e.description ?: @"LL-SR startSession failed"; return nil; }
    // PackVS420toNV12 requires NV12, irrespective of the SDK's format ordering.
    OSType fmt = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    if (![cfg.frameSupportedPixelFormats containsObject:@(fmt)]) { *err = @"LL-SR does not support NV12 input"; return nil; }
    _srcPool = MakePoolFmt(cfg.sourcePixelBufferAttributes, w, h, fmt);          // source MUST come from this pool
    _dstPool = MakePoolFmt(cfg.destinationPixelBufferAttributes, (int)(w*scale), (int)(h*scale), fmt);
    if (!_srcPool || !_dstPool) { *err = @"LL-SR pool create failed"; return nil; }
    return self;
}
- (int)scale { return _scale; }
- (CVPixelBufferRef)newSrcBuffer { return PoolBuf(_srcPool); }
- (CVPixelBufferRef)upscale:(CVPixelBufferRef)src {
    CVPixelBufferRef dst = PoolBuf(_dstPool);
    VTFrameProcessorFrame *sf = [[VTFrameProcessorFrame alloc] initWithBuffer:src presentationTimeStamp:kCMTimeZero];
    VTFrameProcessorFrame *of = [[VTFrameProcessorFrame alloc] initWithBuffer:dst presentationTimeStamp:kCMTimeZero];
    VTLowLatencySuperResolutionScalerParameters *p = [[VTLowLatencySuperResolutionScalerParameters alloc]
        initWithSourceFrame:sf destinationFrame:of];
    struct timespec t0, t1;
    [_lock lock];
    clock_gettime(CLOCK_MONOTONIC_RAW, &t0);
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    [_proc processWithParameters:p completionHandler:^(id<VTFrameProcessorParameters> _p, NSError *_e){ dispatch_semaphore_signal(s); }];
    dispatch_semaphore_wait(s, DISPATCH_TIME_FOREVER);
    clock_gettime(CLOCK_MONOTONIC_RAW, &t1);
    [_lock unlock];
    long long n0 = t0.tv_sec*1000000000LL+t0.tv_nsec, n1 = t1.tv_sec*1000000000LL+t1.tv_nsec;
    _n.fetch_add(1); _vtNanos.fetch_add(n1-n0);
    long long zero=0; _firstNs.compare_exchange_strong(zero, n0);
    long long cur=_lastNs.load(); while (n1>cur && !_lastNs.compare_exchange_weak(cur, n1)) {}
    return dst;
}
- (void)dealloc {
    long n = _n.load(); double avgms = n ? (double)_vtNanos.load()/n/1e6 : 0;
    double wallS = (_lastNs.load()-_firstNs.load())/1e9, tput = wallS>0 ? n/wallS : 0;
    NSLog(@"[vsvt] SR-LL frames=%ld scale=%dx  latency=%.2f ms/frame  throughput=%.1f frames/s", n, _scale, avgms, tput);
    if (_srcPool) CVPixelBufferPoolRelease(_srcPool);
    if (_dstPool) CVPixelBufferPoolRelease(_dstPool);
}
@end

// ---- VS filter ----
typedef struct {
    VSNode *node;
    VSVideoInfo vi;
    int srcNumFrames;
    int factor;
    void *vt;   // CFBridgingRetain'd VTInterp
} InterpData;

typedef struct {
    VSNode *node;
    VSVideoInfo vi;
    void *vt;   // CFBridgingRetain'd VTSuperRes
} SRData;

typedef struct {
    VSNode *node;
    VSVideoInfo vi;
    void *vt;   // CFBridgingRetain'd VTSuperResLL
} SRLLData;

// Halve each output frame's duration relative to its source, so total playback time is preserved
// while the frame count multiplies. Derived from the source frame's own _Duration props, so it
// works even when the source node fps is unknown (mpv's video_in reports fpsNum=0).
static void SetHalvedDuration(const VSAPI *vsapi, const VSFrame *src, VSFrame *out, int factor) {
    const VSMap *sp = vsapi->getFramePropertiesRO(src);
    int e1 = 0, e2 = 0;
    int64_t dn = vsapi->mapGetInt(sp, "_DurationNum", 0, &e1);
    int64_t dd = vsapi->mapGetInt(sp, "_DurationDen", 0, &e2);
    if (e1 || e2 || dn <= 0 || dd <= 0) return;
    dd *= factor;
    vsh::reduceRational(&dn, &dd);
    VSMap *op = vsapi->getFramePropertiesRW(out);
    vsapi->mapSetInt(op, "_DurationNum", dn, maReplace);
    vsapi->mapSetInt(op, "_DurationDen", dd, maReplace);
}

static const VSFrame *VS_CC interpGetFrame(int n, int activationReason, void *instanceData,
        void **frameData, VSFrameContext *frameCtx, VSCore *core, const VSAPI *vsapi) {
    InterpData *d = (InterpData *)instanceData;
    int f = d->factor;
    int base = n / f;
    int phase = n % f;

    if (activationReason == arInitial) {
        vsapi->requestFrameFilter(base, d->node, frameCtx);
        if (phase != 0 && base + 1 < d->srcNumFrames)
            vsapi->requestFrameFilter(base + 1, d->node, frameCtx);
        return NULL;
    }
    if (activationReason != arAllFramesReady) return NULL;

    const VSFrame *src = vsapi->getFrameFilter(base, d->node, frameCtx);
    if (phase == 0 || base + 1 >= d->srcNumFrames) {
        VSFrame *out = vsapi->copyFrame(src, core);   // pixels bit-exact; only props change
        SetHalvedDuration(vsapi, src, out, d->factor);
        vsapi->freeFrame(src);
        return out;
    }

    const VSFrame *next = vsapi->getFrameFilter(base + 1, d->node, frameCtx);
    if (!next) {   // requested frame beyond real stream end — output the source frame
        VSFrame *out = vsapi->copyFrame(src, core);
        SetHalvedDuration(vsapi, src, out, d->factor);
        vsapi->freeFrame(src);
        return out;
    }
    if (@available(macOS 15.4, *)) {
        VTInterp *vt = (__bridge VTInterp *)d->vt;
        CVPixelBufferRef a = [vt newSrcBuffer], b = [vt newSrcBuffer];
        if (a && b) {
            PackVStoRGhA(vsapi, src, a);
            PackVStoRGhA(vsapi, next, b);
            CVPixelBufferRef db = [vt interpFrom:a to:b phase:(float)phase / (float)f];
            const VSVideoFormat *vf = vsapi->getVideoFrameFormat(src);
            VSFrame *dst = vsapi->newVideoFrame(vf, d->vi.width, d->vi.height, src, core);
            UnpackRGhAtoVS(vsapi, db, dst);
            SetHalvedDuration(vsapi, src, dst, d->factor);
            CVPixelBufferRelease(a); CVPixelBufferRelease(b); CVPixelBufferRelease(db);
            vsapi->freeFrame(src); vsapi->freeFrame(next);
            [vt tally:YES];
            return dst;
        }
        if (a) CVPixelBufferRelease(a);
        if (b) CVPixelBufferRelease(b);
        [vt tally:NO];
    }
    // fallback: duplicate the base frame
    VSFrame *dup = vsapi->copyFrame(src, core);
    SetHalvedDuration(vsapi, src, dup, d->factor);
    vsapi->freeFrame(src); vsapi->freeFrame(next);
    return dup;
}

static void VS_CC interpFree(void *instanceData, VSCore *core, const VSAPI *vsapi) {
    InterpData *d = (InterpData *)instanceData;
    vsapi->freeNode(d->node);
    if (d->vt) CFBridgingRelease(d->vt);
    free(d);
}

static void VS_CC createInterp(const VSMap *in, VSMap *out, void *userData,
        VSCore *core, const VSAPI *vsapi) {
    InterpData *d = (InterpData *)calloc(1, sizeof(InterpData));
    int err = 0;
    d->node = vsapi->mapGetNode(in, "clip", 0, &err);
    const VSVideoInfo *vi = vsapi->getVideoInfo(d->node);
    int64_t factor = vsapi->mapGetInt(in, "factor", 0, &err); if (err) factor = 2;
    int eerr = 0;   // engines default 1: extra sessions don't help (VT is ANE/GPU-bound, measured)
    int64_t engines = vsapi->mapGetInt(in, "engines", 0, &eerr); if (eerr) engines = 1;
    int qerr = 0;   // quality: 0=Normal (faster, default), 1=Quality
    int64_t quality = vsapi->mapGetInt(in, "quality", 0, &qerr); if (qerr) quality = 0;

    NSString *cfgErr = nil;
    if (factor < 2) cfgErr = @"factor must be >= 2";
    else if (vi->format.colorFamily != cfRGB || vi->format.sampleType != stFloat)
        cfgErr = @"input must be planar RGB float (RGBH or RGBS); convert with resize first";
    // Note: fps/length may be unknown (mpv's video_in: fpsNum=0, numFrames=huge sentinel) — allowed.

    if (!cfgErr) {
        if (@available(macOS 15.4, *)) {
            VTInterp *vt = [[VTInterp alloc] initWithWidth:vi->width height:vi->height engines:(int)engines quality:(int)quality err:&cfgErr];
            if (vt) d->vt = (void *)CFBridgingRetain(vt);
        } else {
            cfgErr = @"needs macOS 15.4+";
        }
    }
    if (cfgErr) {
        vsapi->mapSetError(out, [[@"vt.Interp: " stringByAppendingString:cfgErr] UTF8String]);
        vsapi->freeNode(d->node); free(d);
        return;
    }

    d->factor = (int)factor;
    d->srcNumFrames = vi->numFrames;
    d->vi = *vi;
    if (vi->fpsNum > 0) {   // known fps: scale node fps too (standalone/vspipe path)
        d->vi.fpsNum = vi->fpsNum * factor;
        vsh::reduceRational(&d->vi.fpsNum, &d->vi.fpsDen);
    }                       // else leave fpsNum=0; mpv times via per-frame _Duration props
    if (vi->numFrames > 0 && vi->numFrames < (0x7FFFFFFF - 1) / (int)factor)
        d->vi.numFrames = (vi->numFrames - 1) * (int)factor + 1;
    // else keep the (huge) sentinel length unchanged — streaming source, mpv stops at real EOF

    VSFilterDependency deps[] = {{d->node, rpGeneral}};
    vsapi->createVideoFilter(out, "Interp", &d->vi, interpGetFrame, interpFree,
                             fmParallelRequests, deps, 1, d, core);
}

// ---- SuperRes filter ----
static const VSFrame *VS_CC srGetFrame(int n, int activationReason, void *instanceData,
        void **frameData, VSFrameContext *frameCtx, VSCore *core, const VSAPI *vsapi) {
    SRData *d = (SRData *)instanceData;
    if (activationReason == arInitial) { vsapi->requestFrameFilter(n, d->node, frameCtx); return NULL; }
    if (activationReason != arAllFramesReady) return NULL;
    const VSFrame *src = vsapi->getFrameFilter(n, d->node, frameCtx);
    if (@available(macOS 26.0, *)) {
        VTSuperRes *vt = (__bridge VTSuperRes *)d->vt;
        CVPixelBufferRef a = [vt newSrcBuffer];
        if (a) {
            PackVStoRGhA(vsapi, src, a);
            CVPixelBufferRef db = [vt upscale:a];
            const VSVideoFormat *vf = vsapi->getVideoFrameFormat(src);
            VSFrame *dst = vsapi->newVideoFrame(vf, d->vi.width, d->vi.height, src, core);
            UnpackRGhAtoVS(vsapi, db, dst);
            CVPixelBufferRelease(a); CVPixelBufferRelease(db);
            vsapi->freeFrame(src);
            return dst;
        }
    }
    vsapi->setFilterError("vt.SuperRes: buffer allocation failed", frameCtx);
    vsapi->freeFrame(src);
    return NULL;
}

static void VS_CC srFree(void *instanceData, VSCore *core, const VSAPI *vsapi) {
    SRData *d = (SRData *)instanceData;
    vsapi->freeNode(d->node);
    if (d->vt) CFBridgingRelease(d->vt);
    free(d);
}

static void VS_CC createSuperRes(const VSMap *in, VSMap *out, void *userData,
        VSCore *core, const VSAPI *vsapi) {
    SRData *d = (SRData *)calloc(1, sizeof(SRData));
    int err = 0;
    d->node = vsapi->mapGetNode(in, "clip", 0, &err);
    const VSVideoInfo *vi = vsapi->getVideoInfo(d->node);
    int serr = 0;
    int64_t scale = vsapi->mapGetInt(in, "scale", 0, &serr); if (serr) scale = 4;

    NSString *cfgErr = nil;
    if (vi->format.colorFamily != cfRGB || vi->format.sampleType != stFloat)
        cfgErr = @"input must be planar RGB float (RGBH or RGBS); convert with resize first";
    else if (vi->width > 1920 || vi->height > 1080)
        cfgErr = [NSString stringWithFormat:@"super-resolution input must be <=1920x1080 (got %dx%d); downscale first", vi->width, vi->height];

    if (!cfgErr) {
        if (@available(macOS 26.0, *)) {
            VTSuperRes *vt = [[VTSuperRes alloc] initWithWidth:vi->width height:vi->height scale:(int)scale err:&cfgErr];
            if (vt) d->vt = (void *)CFBridgingRetain(vt);
        } else {
            cfgErr = @"super-resolution needs macOS 26.0+";
        }
    }
    if (cfgErr) {
        vsapi->mapSetError(out, [[@"vt.SuperRes: " stringByAppendingString:cfgErr] UTF8String]);
        vsapi->freeNode(d->node); free(d);
        return;
    }

    d->vi = *vi;
    d->vi.width = vi->width * (int)scale;
    d->vi.height = vi->height * (int)scale;   // fps and numFrames unchanged (spatial only)

    VSFilterDependency deps[] = {{d->node, rpStrictSpatial}};
    vsapi->createVideoFilter(out, "SuperRes", &d->vi, srGetFrame, srFree,
                             fmParallel, deps, 1, d, core);
}

// ---- LowLatency SuperRes filter ----
static const VSFrame *VS_CC srllGetFrame(int n, int activationReason, void *instanceData,
        void **frameData, VSFrameContext *frameCtx, VSCore *core, const VSAPI *vsapi) {
    SRLLData *d = (SRLLData *)instanceData;
    if (activationReason == arInitial) { vsapi->requestFrameFilter(n, d->node, frameCtx); return NULL; }
    if (activationReason != arAllFramesReady) return NULL;
    const VSFrame *src = vsapi->getFrameFilter(n, d->node, frameCtx);
    if (@available(macOS 26.0, *)) {
        VTSuperResLL *vt = (__bridge VTSuperResLL *)d->vt;
        CVPixelBufferRef a = [vt newSrcBuffer];
        if (a) {
            PackVS420toNV12(vsapi, src, a);
            CVPixelBufferRef db = [vt upscale:a];
            const VSVideoFormat *vf = vsapi->getVideoFrameFormat(src);
            VSFrame *dst = vsapi->newVideoFrame(vf, d->vi.width, d->vi.height, src, core);
            UnpackNV12toVS420(vsapi, db, dst);
            CVPixelBufferRelease(a); CVPixelBufferRelease(db);
            vsapi->freeFrame(src);
            return dst;
        }
    }
    vsapi->setFilterError("vt.SuperResLL: buffer allocation failed", frameCtx);
    vsapi->freeFrame(src);
    return NULL;
}

static void VS_CC srllFree(void *instanceData, VSCore *core, const VSAPI *vsapi) {
    SRLLData *d = (SRLLData *)instanceData;
    vsapi->freeNode(d->node);
    if (d->vt) CFBridgingRelease(d->vt);
    free(d);
}

static void VS_CC createSuperResLL(const VSMap *in, VSMap *out, void *userData,
        VSCore *core, const VSAPI *vsapi) {
    SRLLData *d = (SRLLData *)calloc(1, sizeof(SRLLData));
    int err = 0;
    d->node = vsapi->mapGetNode(in, "clip", 0, &err);
    const VSVideoInfo *vi = vsapi->getVideoInfo(d->node);
    NSString *cfgErr = nil;
    if (vi->format.colorFamily != cfYUV || vi->format.sampleType != stInteger ||
        vi->format.bitsPerSample != 8 || vi->format.subSamplingW != 1 || vi->format.subSamplingH != 1)
        cfgErr = @"input must be YUV420P8 (8-bit 4:2:0); convert with resize first";
    if (!cfgErr) {
        if (@available(macOS 26.0, *)) {
            VTSuperResLL *vt = [[VTSuperResLL alloc] initWithWidth:vi->width height:vi->height err:&cfgErr];
            if (vt) {
                d->vt = (void *)CFBridgingRetain(vt);
                d->vi = *vi;
                d->vi.width = vi->width * vt.scale;
                d->vi.height = vi->height * vt.scale;   // fps/numFrames unchanged
            }
        } else {
            cfgErr = @"needs macOS 26.0+";
        }
    }
    if (cfgErr) {
        vsapi->mapSetError(out, [[@"vt.SuperResLL: " stringByAppendingString:cfgErr] UTF8String]);
        vsapi->freeNode(d->node); free(d);
        return;
    }
    VSFilterDependency deps[] = {{d->node, rpStrictSpatial}};
    vsapi->createVideoFilter(out, "SuperResLL", &d->vi, srllGetFrame, srllFree, fmParallel, deps, 1, d, core);
}

VS_EXTERNAL_API(void) VapourSynthPluginInit2(VSPlugin *plugin, const VSPLUGINAPI *vspapi) {
    vspapi->configPlugin("com.cryspia.vsvt", "vt",
        "Apple VideoToolbox frame processor bridge",
        VS_MAKE_VERSION(0, 2), VAPOURSYNTH_API_VERSION, 0, plugin);
    vspapi->registerFunction("Interp",
        "clip:vnode;factor:int:opt;engines:int:opt;quality:int:opt;",
        "clip:vnode;",
        createInterp, NULL, plugin);
    vspapi->registerFunction("SuperRes",
        "clip:vnode;scale:int:opt;",
        "clip:vnode;",
        createSuperRes, NULL, plugin);
    vspapi->registerFunction("SuperResLL",
        "clip:vnode;",
        "clip:vnode;",
        createSuperResLL, NULL, plugin);
}
