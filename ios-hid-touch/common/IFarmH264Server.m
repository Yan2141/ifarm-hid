#import "IFarmH264Server.h"
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Accelerate/Accelerate.h>
#import <objc/message.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <dlfcn.h>
#import <errno.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

typedef void (*CARenderServerRenderDisplayFn)(kern_return_t, CFStringRef, IOSurfaceRef, int, int);
typedef IOSurfaceRef (*IFarmIOSurfaceCreateFn)(CFDictionaryRef properties);
typedef id (*IFarmMsgId0)(id, SEL);
typedef void (*IFarmMsgVoid0)(id, SEL);
typedef void (*IFarmMsgVoidId)(id, SEL, id);
typedef void (*IFarmMsgVoidSize)(id, SEL, CGSize);
typedef void (*IFarmMsgVoidTime)(id, SEL, CMTime);
typedef void (*IFarmMsgVoidUInt)(id, SEL, unsigned int);
typedef void (*IFarmMsgVoidBool)(id, SEL, BOOL);
typedef id (*IFarmMsgIdId)(id, SEL, id);
typedef id (*IFarmMsgIdSizeTime)(id, SEL, CGSize, CMTime);

static const uint8_t kAnnexBStartCode[4] = { 0x00, 0x00, 0x00, 0x01 };
static const uint8_t kAnnexBAud[6] = { 0x00, 0x00, 0x00, 0x01, 0x09, 0xF0 };

@interface IFarmH264Server () {
  _Atomic int _activeClientCount;
  _Atomic BOOL _figEncodeInFlight;
}
@property (nonatomic, assign) int listenFd;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *clientFds;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t encodeQueue;
@property (nonatomic, strong) dispatch_source_t frameTimer;
@property (nonatomic, assign) VTCompressionSessionRef vtSession;
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@property (nonatomic, assign) int vtWidth;
@property (nonatomic, assign) int vtHeight;
@property (nonatomic, assign) int captureWidth;
@property (nonatomic, assign) int captureHeight;
@property (nonatomic, assign) IOSurfaceRef captureSurface;
@property (nonatomic, assign) CVPixelBufferRef capturePixelBuffer;
@property (nonatomic, assign) CVPixelBufferRef lastFigPixelBuffer;
@property (nonatomic, assign) void *vimageTempBuf;
@property (nonatomic, assign) size_t vimageTempSize;
@property (nonatomic, assign) NSInteger fps;
@property (nonatomic, assign) NSInteger bitrateBps;
@property (nonatomic, assign) int64_t frameIndex;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL needForceKeyFrame;
@property (nonatomic, assign) BOOL loggedFirstCaptureErr;
@property (nonatomic, assign) BOOL loggedFirstFrame;
@property (nonatomic, assign) BOOL loggedVtOutputErr;
@property (nonatomic, assign) BOOL disableRenderServer;
@property (nonatomic, assign) BOOL confirmedRenderServer;
@property (nonatomic, assign) int blankSurfaceStreak;
@property (nonatomic, assign) CFTimeInterval lastRenderRetryAt;
@property (nonatomic, assign) CFTimeInterval lastVtRecreateAt;
@property (nonatomic, assign) CFTimeInterval lastEncodedFrameAt;
@property (nonatomic, strong) id figCaptureController;
@property (nonatomic, assign) BOOL figCaptureAttempted;
@property (nonatomic, assign) BOOL figConfirmed;
@property (nonatomic, assign) BOOL disableFigCapture;
@property (nonatomic, assign) CFTimeInterval figStartedAt;
@property (nonatomic, assign) CFTimeInterval lastFigFrameAt;
@property (nonatomic, assign) int64_t figFrameCount;
@property (nonatomic, strong) NSData *cachedSpsPps;
@property (nonatomic, assign) CARenderServerRenderDisplayFn renderDisplayFn;
@property (nonatomic, assign) IFarmIOSurfaceCreateFn ioSurfaceCreateFn;
@end

static void IFarmVTOutputCallback(void *outputCallbackRefCon,
                                  void *sourceFrameRefCon,
                                  OSStatus status,
                                  VTEncodeInfoFlags infoFlags,
                                  CMSampleBufferRef sampleBuffer);

@implementation IFarmH264Server

+ (instancetype)sharedServer {
  static IFarmH264Server *instance = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    instance = [[IFarmH264Server alloc] init];
  });
  return instance;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _listenFd = -1;
    _clientFds = [NSMutableArray array];
    dispatch_queue_attr_t netAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    dispatch_queue_attr_t encAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    _netQueue = dispatch_queue_create("com.ifarm.h264.net", netAttr);
    _encodeQueue = dispatch_queue_create("com.ifarm.h264.encode", encAttr);
    void *qc = dlopen("/System/Library/Frameworks/QuartzCore.framework/QuartzCore", RTLD_LAZY);
    if (qc) {
      _renderDisplayFn = (CARenderServerRenderDisplayFn)dlsym(qc, "CARenderServerRenderDisplay");
    }
    void *iosurf = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
    if (iosurf) {
      _ioSurfaceCreateFn = (IFarmIOSurfaceCreateFn)dlsym(iosurf, "IOSurfaceCreate");
    }
    dlopen("/System/Library/Frameworks/MediaToolbox.framework/MediaToolbox", RTLD_LAZY);
    const char *disableFig = getenv("IFARM_DISABLE_FIG_CAPTURE");
    if (disableFig && strcmp(disableFig, "1") == 0) {
      _disableFigCapture = YES;
    }
  }
  return self;
}

- (BOOL)startWithPort:(uint16_t)port fps:(NSInteger)fps maxWidth:(NSInteger)maxWidth bitrateBps:(NSInteger)bitrateBps {
  if (self.running) return YES;
  self.fps = fps > 0 ? fps : 30;
  self.bitrateBps = bitrateBps > 0 ? bitrateBps : 3200000;

  // Dùng nativeBounds (pixel vật lý thực của LCD, vd 6s+/7+/8+ là 1080x1920 thay vì 1242x2208 ảo)
  // và luôn giữ chiều dọc (capW <= capH) để khớp với CARenderServerRenderDisplay.
  CGRect nativeBounds = [UIScreen mainScreen].nativeBounds;
  CGFloat rawW = nativeBounds.size.width;
  CGFloat rawH = nativeBounds.size.height;
  if (rawW <= 0 || rawH <= 0) {
    CGRect bounds = [UIScreen mainScreen].bounds;
    CGFloat scale = [UIScreen mainScreen].scale;
    rawW = bounds.size.width * scale;
    rawH = bounds.size.height * scale;
  }
  int capW = MAX(256, (int)llround(MIN(rawW, rawH)));
  int capH = MAX(256, (int)llround(MAX(rawW, rawH)));
  capW = MAX(256, (capW / 2) * 2);
  capH = MAX(256, (capH / 2) * 2);
  self.captureWidth = capW;
  self.captureHeight = capH;

  // Giữ độ phân giải gốc phần cứng cho toàn bộ iPhone (<= 1290px: 6s/7/8 750px, Plus 1080px, X-14 1125-1284px)
  // khi maxWidth mặc định (>= 720) để VideoToolbox encode thẳng từ IOSurface với 0% CPU scale (bỏ vImageScale_ARGB8888).
  CGFloat aspect = (CGFloat)capH / (CGFloat)MAX(1, capW);
  int effMaxW = (maxWidth > 0) ? (int)maxWidth : 750;
  if (capW <= 1290 && effMaxW >= 720 && effMaxW <= 1290) {
    effMaxW = capW;
  }
  int targetW = MIN(effMaxW, capW);
  targetW = MAX(256, (targetW == capW) ? ((targetW / 2) * 2) : ((targetW / 16) * 16));
  int targetH = (targetW == capW) ? capH : MAX(256, (int)(llround((double)targetW * aspect / 2.0) * 2));
  self.width = targetW;
  self.height = targetH;

  uint16_t listenPort = port > 0 ? port : 9101;
  int fd = socket(AF_INET6, SOCK_STREAM, 0);
  int yes = 1;
  int bound = -1;
  if (fd >= 0) {
    int no = 0;
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &no, sizeof(no));
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in6 addr6;
    memset(&addr6, 0, sizeof(addr6));
    addr6.sin6_family = AF_INET6;
    addr6.sin6_port = htons(listenPort);
    addr6.sin6_addr = in6addr_any;
    bound = bind(fd, (struct sockaddr *)&addr6, sizeof(addr6));
    if (bound != 0) {
      close(fd);
      fd = -1;
    }
  }
  if (fd < 0) {
    fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
      NSLog(@"[IFarmH264Server] socket() failed errno=%d", errno);
      return NO;
    }
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(listenPort);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    bound = bind(fd, (struct sockaddr *)&addr, sizeof(addr));
  }

  if (bound != 0 || listen(fd, 8) != 0) {
    NSLog(@"[IFarmH264Server] bind/listen failed on port %u errno=%d", listenPort, errno);
    close(fd);
    return NO;
  }
  NSLog(@"[IFarmH264Server] Listening on port %u (capture=%dx%d -> encode=%dx%d @ %ldfps) renderFn=%p ioCreate=%p",
        listenPort, self.captureWidth, self.captureHeight, self.width, self.height, (long)self.fps, self.renderDisplayFn, self.ioSurfaceCreateFn);

  self.listenFd = fd;
  self.running = YES;
  [self startAcceptLoop];
  [self startCaptureTimer];
  return YES;
}

- (void)requestKeyFrame {
  self.needForceKeyFrame = YES;
}

- (void)setupVideoToolboxForWidth:(int)encW height:(int)encH {
  if (encW <= 0 || encH <= 0) {
    encW = self.width;
    encH = self.height;
  }
  if (self.vtSession) {
    VTCompressionSessionInvalidate(self.vtSession);
    CFRelease(self.vtSession);
    self.vtSession = NULL;
  }
  self.vtWidth = 0;
  self.vtHeight = 0;

  // Để sourceImageBufferAttributes = NULL để VideoToolbox nhận trực tiếp cả NV12 (420v từ FigScreenCaptureController)
  // lẫn 32BGRA (từ CARenderServerRenderDisplay / XCUIScreen) mà không tốn bước chuyển màu CPU.
  OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault,
                                           encW,
                                           encH,
                                           kCMVideoCodecType_H264,
                                           NULL,
                                           NULL,
                                           NULL,
                                           IFarmVTOutputCallback,
                                           (__bridge void *)self,
                                           &_vtSession);
  if (st != noErr || !self.vtSession) {
    NSLog(@"[IFarmH264Server] VTCompressionSessionCreate (%dx%d) failed status=%d", encW, encH, (int)st);
    return;
  }
  self.vtWidth = encW;
  self.vtHeight = encH;

  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  int expFps = (int)self.fps;
  CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &expFps);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum);
  CFRelease(fpsNum);

  int maxKeyInterval = (int)(self.fps * 3);
  CFNumberRef keyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &maxKeyInterval);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyNum);
  CFRelease(keyNum);

  double keyDur = 3.0;
  CFNumberRef keyDurNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &keyDur);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyDurNum);
  CFRelease(keyDurNum);

  int bitrate = (int)self.bitrateBps;
  CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitrate);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_AverageBitRate, brNum);
  CFRelease(brNum);

  // Giới hạn đỉnh burst DataRateLimits (~1.25x average bitrate / 1 giây) để VideoToolbox không dồn IDR quá lớn (~200KB) gây khựng USB/Wi-Fi
  int peakBytesPerSec = MAX(65536, (int)((double)bitrate / 8.0 * 1.25));
  NSArray *rateLimits = @[ @(peakBytesPerSec), @(1.0) ];
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)rateLimits);

  VTCompressionSessionPrepareToEncodeFrames(self.vtSession);
  self.needForceKeyFrame = YES;
}

- (void)setupVideoToolbox {
  [self setupVideoToolboxForWidth:self.width height:self.height];
}

// --- Đường 0 (Ưu tiên cao nhất): FigScreenCaptureController (MediaToolbox — lõi AirPlay / ReplayKit) ---
// Chụp sau bước trộn backboardd + mediaserverd nên giữ nguyên lớp video phần cứng 420v (YouTube Safari, TikTok, Facebook...)
- (void)startFigCaptureIfNeeded {
  if (self.disableFigCapture || self.figCaptureAttempted || self.figCaptureController) return;
  self.figCaptureAttempted = YES;

  Class ctrlCls = NSClassFromString(@"FigScreenCaptureController");
  if (!ctrlCls) {
    NSLog(@"[IFarmH264Server] FigScreenCaptureController class not found -> using CARenderServer/XCUIScreen");
    self.disableFigCapture = YES;
    return;
  }

  id ctrl = nil;
  const CGSize targetSize = CGSizeMake((CGFloat)self.width, (CGFloat)self.height);
  const CMTime minInterval = CMTimeMake(1, (int32_t)MAX(1, self.fps));

  // Cách 1 (iOS 15+): FigScreenCaptureConfiguration + screenCaptureControllerWithCaptureConfiguration:
  Class cfgCls = NSClassFromString(@"FigScreenCaptureConfiguration");
  SEL selWithCfg = NSSelectorFromString(@"screenCaptureControllerWithCaptureConfiguration:");
  if (cfgCls && [ctrlCls respondsToSelector:selWithCfg]) {
    id cfg = [[cfgCls alloc] init];
    if (cfg) {
      SEL selSize = NSSelectorFromString(@"setSize:");
      if ([cfg respondsToSelector:selSize]) {
        ((IFarmMsgVoidSize)objc_msgSend)(cfg, selSize, targetSize);
      }
      SEL selIntv = NSSelectorFromString(@"setMinFrameInterval:");
      if ([cfg respondsToSelector:selIntv]) {
        ((IFarmMsgVoidTime)objc_msgSend)(cfg, selIntv, minInterval);
      }
      SEL selFmt = NSSelectorFromString(@"setPixelFormat:");
      if ([cfg respondsToSelector:selFmt]) {
        ((IFarmMsgVoidUInt)objc_msgSend)(cfg, selFmt, (unsigned int)kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
      }
      SEL selPriv = NSSelectorFromString(@"setIncludePrivateContent:");
      if ([cfg respondsToSelector:selPriv]) {
        ((IFarmMsgVoidBool)objc_msgSend)(cfg, selPriv, YES);
      }
      SEL selDisp = NSSelectorFromString(@"setDisplayID:");
      if ([cfg respondsToSelector:selDisp]) {
        ((IFarmMsgVoidUInt)objc_msgSend)(cfg, selDisp, 0);
      }
      ctrl = ((IFarmMsgIdId)objc_msgSend)((id)ctrlCls, selWithCfg, cfg);
    }
  }

  // Cách 2 (iOS 12–16 fallback): screenCaptureControllerWithSize:minIntervalBetweenFrames:
  if (!ctrl) {
    SEL selWithSize = NSSelectorFromString(@"screenCaptureControllerWithSize:minIntervalBetweenFrames:");
    if ([ctrlCls respondsToSelector:selWithSize]) {
      ctrl = ((IFarmMsgIdSizeTime)objc_msgSend)((id)ctrlCls, selWithSize, targetSize, minInterval);
    }
  }

  if (!ctrl) {
    NSLog(@"[IFarmH264Server] FigScreenCaptureController init returned nil -> fallback CARenderServer");
    self.disableFigCapture = YES;
    return;
  }

  SEL selSetDel = NSSelectorFromString(@"setDelegate:");
  if ([ctrl respondsToSelector:selSetDel]) {
    ((IFarmMsgVoidId)objc_msgSend)(ctrl, selSetDel, self);
  }

  SEL selStart = NSSelectorFromString(@"startCapture");
  if (![ctrl respondsToSelector:selStart]) {
    NSLog(@"[IFarmH264Server] FigScreenCaptureController missing startCapture -> fallback CARenderServer");
    self.disableFigCapture = YES;
    return;
  }

  self.figCaptureController = ctrl;
  self.figStartedAt = CFAbsoluteTimeGetCurrent();
  self.figConfirmed = NO;
  self.figFrameCount = 0;
  ((IFarmMsgVoid0)objc_msgSend)(ctrl, selStart);
  NSLog(@"[IFarmH264Server] FigScreenCaptureController started (%dx%d @ %ldfps) — video overlay capture active",
        self.width, self.height, (long)self.fps);
}

- (void)stopFigCapture {
  id ctrl = self.figCaptureController;
  self.figCaptureController = nil;
  self.figConfirmed = NO;
  if (ctrl) {
    SEL selSetDel = NSSelectorFromString(@"setDelegate:");
    if ([ctrl respondsToSelector:selSetDel]) {
      ((IFarmMsgVoidId)objc_msgSend)(ctrl, selSetDel, nil);
    }
    SEL selStop = NSSelectorFromString(@"stopCapture");
    if ([ctrl respondsToSelector:selStop]) {
      ((IFarmMsgVoid0)objc_msgSend)(ctrl, selStop);
    }
  }
}

- (void)handleFigSampleBuffer:(CMSampleBufferRef)sampleBuffer {
  if (!self.running || self.disableFigCapture || !sampleBuffer) return;
  CVImageBufferRef imgBuf = CMSampleBufferGetImageBuffer(sampleBuffer);
  if (!imgBuf) return;

  // Giữ độ trễ < 1 frame: nếu encodeQueue đang bận khung trước thì bỏ khung trung gian
  BOOL expected = NO;
  if (!atomic_compare_exchange_strong(&_figEncodeInFlight, &expected, YES)) {
    return;
  }

  CFRetain(imgBuf);
  dispatch_async(self.encodeQueue, ^{
    if (self.running && !self.disableFigCapture) {
      if (self.lastFigPixelBuffer) {
        CFRelease(self.lastFigPixelBuffer);
      }
      CFRetain(imgBuf);
      self.lastFigPixelBuffer = imgBuf;

      const CFTimeInterval now = CFAbsoluteTimeGetCurrent();
      self.lastFigFrameAt = now;
      self.figFrameCount += 1;
      if (!self.figConfirmed) {
        self.figConfirmed = YES;
        self.needForceKeyFrame = YES;
        NSLog(@"[IFarmH264Server] FigScreenCaptureController first frame received (%zux%zu fmt=0x%x) -> switched to MediaToolbox capture!",
              CVPixelBufferGetWidth(imgBuf),
              CVPixelBufferGetHeight(imgBuf),
              (unsigned int)CVPixelBufferGetPixelFormatType(imgBuf));
      }

      if (atomic_load(&_activeClientCount) > 0) {
        [self encodePixelBuffer:imgBuf];
      }
    }
    CFRelease(imgBuf);
    atomic_store(&_figEncodeInFlight, NO);
  });
}

// Delegate callbacks của FigScreenCaptureFrameHandlerDelegate (iOS 14 / 15 / 16+)
- (void)screenCaptureController:(id)controller
         didReceiveSampleBuffer:(CMSampleBufferRef)sampleBuffer
                 transformFlags:(unsigned long long)transformFlags {
  (void)controller;
  (void)transformFlags;
  [self handleFigSampleBuffer:sampleBuffer];
}

- (void)screenCaptureController:(id)controller
         didReceiveSampleBuffer:(CMSampleBufferRef)sampleBuffer {
  (void)controller;
  [self handleFigSampleBuffer:sampleBuffer];
}

- (void)screenCaptureController:(id)controller didFailWithStatus:(int)status {
  (void)controller;
  NSLog(@"[IFarmH264Server] FigScreenCaptureController failed status=%d -> fallback CARenderServer/XCUIScreen", status);
  dispatch_async(self.encodeQueue, ^{
    self.disableFigCapture = YES;
    [self stopFigCapture];
  });
}

- (void)screenCaptureControllerWasPreempted:(id)controller {
  (void)controller;
  NSLog(@"[IFarmH264Server] FigScreenCaptureController preempted -> fallback CARenderServer/XCUIScreen");
  dispatch_async(self.encodeQueue, ^{
    self.disableFigCapture = YES;
    [self stopFigCapture];
  });
}

- (void)screenCaptureControllerMediaServicesWereReset:(id)controller {
  (void)controller;
  NSLog(@"[IFarmH264Server] MediaServices reset -> restarting FigScreenCaptureController");
  dispatch_async(self.encodeQueue, ^{
    [self stopFigCapture];
    self.figCaptureAttempted = NO;
    if (self.running && !self.disableFigCapture) {
      [self startFigCaptureIfNeeded];
    }
  });
}

- (void)startAcceptLoop {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    while (self.running && self.listenFd >= 0) {
      struct sockaddr_in cli;
      socklen_t len = sizeof(cli);
      int cfd = accept(self.listenFd, (struct sockaddr *)&cli, &len);
      if (cfd < 0) {
        if (!self.running) break;
        usleep(50000);
        continue;
      }
      int nodelay = 1;
      setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));
      int nosigpipe = 1;
      setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, sizeof(nosigpipe));
      struct timeval sndTv = { .tv_sec = 1, .tv_usec = 0 };
      setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, sizeof(sndTv));

      NSData *initSpsPps = self.cachedSpsPps;
      dispatch_async(self.netQueue, ^{
        if (initSpsPps.length > 0) {
          send(cfd, initSpsPps.bytes, initSpsPps.length, 0);
        }
        [self.clientFds addObject:@(cfd)];
        atomic_store(&_activeClientCount, (int)self.clientFds.count);
        self.needForceKeyFrame = YES;
      });
    }
  });
}

- (void)startCaptureTimer {
  if (self.frameTimer) {
    dispatch_source_cancel(self.frameTimer);
    self.frameTimer = nil;
  }
  uint64_t intervalNs = (uint64_t)(NSEC_PER_SEC / MAX(1, self.fps));
  self.frameTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.encodeQueue);
  dispatch_source_set_timer(self.frameTimer, dispatch_time(DISPATCH_TIME_NOW, 0), intervalNs, MAX((uint64_t)500000, intervalNs / 20));
  __weak typeof(self) weakSelf = self;
  dispatch_source_set_event_handler(self.frameTimer, ^{
    [weakSelf captureAndEncodeFrame];
  });
  dispatch_resume(self.frameTimer);
}

static BOOL IFarmIsPixelBufferBlank(CVPixelBufferRef pb) {
  if (!pb) return YES;
  if (CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
    return NO;
  }
  const uint8_t *base = (const uint8_t *)CVPixelBufferGetBaseAddress(pb);
  const size_t w = CVPixelBufferGetWidth(pb);
  const size_t h = CVPixelBufferGetHeight(pb);
  const size_t bpr = CVPixelBufferGetBytesPerRow(pb);
  BOOL hasNonZero = NO;
  if (base && w > 8 && h > 8 && bpr >= w * 4) {
    for (int gy = 1; gy <= 5 && !hasNonZero; ++gy) {
      size_t y = (h * (size_t)gy) / 6;
      const uint32_t *row = (const uint32_t *)(base + y * bpr);
      for (int gx = 1; gx <= 5; ++gx) {
        size_t x = (w * (size_t)gx) / 6;
        if (row[x] != 0) {
          hasNonZero = YES;
          break;
        }
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
  return !hasNonZero;
}

- (CVPixelBufferRef)allocNonIoSurfacePixelBuffer {
  CVPixelBufferRef pb = NULL;
  NSDictionary *attrs = @{
    (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
    (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
  };
  CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault,
                                    self.width,
                                    self.height,
                                    kCVPixelFormatType_32BGRA,
                                    (__bridge CFDictionaryRef)attrs,
                                    &pb);
  if (cr == kCVReturnSuccess && pb) return pb;
  if (pb) CVPixelBufferRelease(pb);
  pb = NULL;
  cr = CVPixelBufferCreate(kCFAllocatorDefault, self.width, self.height, kCVPixelFormatType_32BGRA, NULL, &pb);
  if (cr == kCVReturnSuccess && pb) return pb;
  if (pb) CVPixelBufferRelease(pb);
  return NULL;
}

- (CVPixelBufferRef)createIOSurfaceBufferWithWidth:(int)w height:(int)h surfaceOut:(IOSurfaceRef *)surfaceOut {
  if (surfaceOut) *surfaceOut = NULL;
  if (w <= 0 || h <= 0) return NULL;

  if (self.ioSurfaceCreateFn) {
    const int paddedBpr = ((w * 4 + 63) & ~63);
    int bprs[2] = { paddedBpr, w * 4 };
    int attemptCount = (bprs[0] == bprs[1]) ? 1 : 2;
    for (int i = 0; i < attemptCount; i++) {
      int bytesPerRow = bprs[i];
      int allocSize = bytesPerRow * h;
      NSDictionary *ioAttrs = @{
        @"IOSurfaceWidth": @(w),
        @"IOSurfaceHeight": @(h),
        @"IOSurfaceBytesPerElement": @4,
        @"IOSurfaceBytesPerRow": @(bytesPerRow),
        @"IOSurfaceAllocSize": @(allocSize),
        @"IOSurfacePixelFormat": @((uint32_t)kCVPixelFormatType_32BGRA),
        @"IOSurfaceIsGlobal": @YES
      };
      IOSurfaceRef surface = self.ioSurfaceCreateFn((__bridge CFDictionaryRef)ioAttrs);
      if (surface) {
        CVPixelBufferRef pb = NULL;
        if (CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, NULL, &pb) == kCVReturnSuccess && pb) {
          if (surfaceOut) {
            *surfaceOut = surface; // caller owns this retain
          } else {
            CFRelease(surface);
          }
          return pb;
        }
        CFRelease(surface);
      }
    }
  }

  NSDictionary *pbAttrs = @{
    (id)kCVPixelBufferIOSurfacePropertiesKey: @{}
  };
  CVPixelBufferRef pb = NULL;
  if (CVPixelBufferCreate(kCFAllocatorDefault,
                          w,
                          h,
                          kCVPixelFormatType_32BGRA,
                          (__bridge CFDictionaryRef)pbAttrs,
                          &pb) == kCVReturnSuccess && pb) {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pb);
    if (surface) {
      if (surfaceOut) {
        CFRetain(surface);
        *surfaceOut = surface;
      }
      return pb;
    }
    CVPixelBufferRelease(pb);
  }
  return NULL;
}

- (BOOL)ensureCaptureSurface {
  if (self.captureSurface && self.capturePixelBuffer) {
    return YES;
  }
  if (self.capturePixelBuffer) {
    CVPixelBufferRelease(self.capturePixelBuffer);
    self.capturePixelBuffer = NULL;
  }
  if (self.captureSurface) {
    CFRelease(self.captureSurface);
    self.captureSurface = NULL;
  }
  IOSurfaceRef surf = NULL;
  CVPixelBufferRef pb = [self createIOSurfaceBufferWithWidth:self.captureWidth height:self.captureHeight surfaceOut:&surf];
  if (pb && surf) {
    self.capturePixelBuffer = pb;
    self.captureSurface = surf;
    return YES;
  }
  if (pb) CVPixelBufferRelease(pb);
  if (surf) CFRelease(surf);
  return NO;
}

- (CVPixelBufferRef)createScaledEncodeBufferFromCapture {
  CVPixelBufferRef srcPb = self.capturePixelBuffer;
  if (!srcPb) return NULL;
  CVPixelBufferRef dstPb = [self allocNonIoSurfacePixelBuffer];
  if (!dstPb) return NULL;

  if (CVPixelBufferLockBaseAddress(srcPb, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
    CVPixelBufferRelease(dstPb);
    return NULL;
  }
  if (CVPixelBufferLockBaseAddress(dstPb, 0) != kCVReturnSuccess) {
    CVPixelBufferUnlockBaseAddress(srcPb, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(dstPb);
    return NULL;
  }

  vImage_Buffer srcBuf = {
    .data = CVPixelBufferGetBaseAddress(srcPb),
    .height = (vImagePixelCount)CVPixelBufferGetHeight(srcPb),
    .width = (vImagePixelCount)CVPixelBufferGetWidth(srcPb),
    .rowBytes = CVPixelBufferGetBytesPerRow(srcPb)
  };
  vImage_Buffer dstBuf = {
    .data = CVPixelBufferGetBaseAddress(dstPb),
    .height = (vImagePixelCount)CVPixelBufferGetHeight(dstPb),
    .width = (vImagePixelCount)CVPixelBufferGetWidth(dstPb),
    .rowBytes = CVPixelBufferGetBytesPerRow(dstPb)
  };

  BOOL ok = NO;
  if (srcBuf.data && dstBuf.data) {
    const vImage_Flags flags = kvImageEdgeExtend;
    if (!self.vimageTempBuf) {
      vImage_Error needed = vImageScale_ARGB8888(&srcBuf, &dstBuf, NULL, flags | kvImageGetTempBufferSize);
      if (needed > 0) {
        self.vimageTempBuf = malloc((size_t)needed);
        self.vimageTempSize = self.vimageTempBuf ? (size_t)needed : 0;
      }
    }
    vImage_Error err = vImageScale_ARGB8888(&srcBuf, &dstBuf, self.vimageTempBuf, flags);
    ok = (err == kvImageNoError);
  }

  CVPixelBufferUnlockBaseAddress(dstPb, 0);
  CVPixelBufferUnlockBaseAddress(srcPb, kCVPixelBufferLock_ReadOnly);
  if (!ok) {
    CVPixelBufferRelease(dstPb);
    return NULL;
  }
  return dstPb;
}

- (void)encodePixelBuffer:(CVPixelBufferRef)pixelBuffer {
  if (!pixelBuffer || !self.running) return;
  const int pbW = (int)CVPixelBufferGetWidth(pixelBuffer);
  const int pbH = (int)CVPixelBufferGetHeight(pixelBuffer);
  if (pbW <= 0 || pbH <= 0) return;

  if (!self.vtSession || pbW != self.vtWidth || pbH != self.vtHeight) {
    [self setupVideoToolboxForWidth:pbW height:pbH];
    if (!self.vtSession) return;
  }

  CFDictionaryRef frameProps = NULL;
  if (self.needForceKeyFrame) {
    self.needForceKeyFrame = NO;
    const void *keys[] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
    const void *vals[] = { kCFBooleanTrue };
    frameProps = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                    &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  }

  CMTime pts = CMTimeMake(self.frameIndex++, (int32_t)self.fps);
  CMTime dur = CMTimeMake(1, (int32_t)self.fps);
  VTEncodeInfoFlags flags = 0;
  OSStatus encSt = VTCompressionSessionEncodeFrame(self.vtSession, pixelBuffer, pts, dur, frameProps, NULL, &flags);
  if (encSt == kVTInvalidSessionErr || encSt == -12911) {
    const CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - self.lastVtRecreateAt >= 0.5) {
      self.lastVtRecreateAt = now;
      NSLog(@"[IFarmH264Server] VT session invalidated (%d), recreating (%dx%d)...", (int)encSt, pbW, pbH);
      [self setupVideoToolboxForWidth:pbW height:pbH];
      if (self.vtSession) {
        const void *keys[] = { kVTEncodeFrameOptionKey_ForceKeyFrame };
        const void *vals[] = { kCFBooleanTrue };
        CFDictionaryRef retryProps = CFDictionaryCreate(kCFAllocatorDefault, keys, vals, 1,
                                                        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        encSt = VTCompressionSessionEncodeFrame(self.vtSession, pixelBuffer, pts, dur, retryProps, NULL, &flags);
        if (retryProps) CFRelease(retryProps);
        if (encSt != noErr) {
          NSLog(@"[IFarmH264Server] VT retry after recreate failed=%d", (int)encSt);
        } else {
          self.needForceKeyFrame = NO;
        }
      }
    }
  } else if (encSt != noErr && !self.loggedFirstCaptureErr) {
    self.loggedFirstCaptureErr = YES;
    NSLog(@"[IFarmH264Server] VTCompressionSessionEncodeFrame error=%d", (int)encSt);
  }
  if (encSt == noErr) {
    self.lastEncodedFrameAt = CFAbsoluteTimeGetCurrent();
  }
  if (frameProps) CFRelease(frameProps);
}

- (void)captureAndEncodeFrame {
  if (!self.running) return;

  // Kiểm tra client bằng atomic (không bao giờ dispatch_sync vào netQueue gây nghẽn encodeQueue khi TCP gửi chậm)
  if (atomic_load(&_activeClientCount) <= 0) return;

  const CFTimeInterval now = CFAbsoluteTimeGetCurrent();

  // Đường 0: FigScreenCaptureController (MediaToolbox) — lấy được cả lớp video 420v của YouTube Safari / TikTok!
  if (!self.disableFigCapture && !self.figCaptureAttempted) {
    [self startFigCaptureIfNeeded];
  }
  if (!self.disableFigCapture && self.figCaptureController) {
    if (self.figConfirmed) {
      // FigScreenCaptureController chỉ đẩy frame khi màn hình thay đổi -> gửi lại khung cuối làm keepalive/IDR khi màn hình tĩnh
      if (self.lastFigPixelBuffer && (self.needForceKeyFrame || (now - self.lastEncodedFrameAt >= 0.45))) {
        [self encodePixelBuffer:self.lastFigPixelBuffer];
      }
      return;
    }
    if (now - self.figStartedAt >= 2.5) {
      NSLog(@"[IFarmH264Server] FigScreenCaptureController produced 0 frames in 2.5s -> fallback CARenderServer/XCUIScreen");
      self.disableFigCapture = YES;
      [self stopFigCapture];
    }
  }

  CVPixelBufferRef pixelBuffer = NULL;
  CVReturn cr = kCVReturnError;
  const BOOL needsScale = (self.captureWidth != self.width || self.captureHeight != self.height);

  // Nếu trước đó CARenderServer bị tạm tắt do màn hình đen lúc khởi động -> thử bật lại mỗi 3 giây
  BOOL probingRenderServer = NO;
  if (self.disableRenderServer && self.renderDisplayFn) {
    if (now - self.lastRenderRetryAt >= 3.0) {
      self.lastRenderRetryAt = now;
      probingRenderServer = YES;
    }
  }

  // Đường 1: IOSurface + CARenderServerRenderDisplay ở đúng kích thước màn hình gốc (30fps phần cứng)
  if ((!self.disableRenderServer || probingRenderServer) && self.renderDisplayFn) {
    CVPixelBufferRef rawPb = NULL;
    IOSurfaceRef rawSurf = NULL;
    BOOL ownsRawPb = NO;

    if (needsScale) {
      if ([self ensureCaptureSurface]) {
        rawPb = self.capturePixelBuffer;
        rawSurf = self.captureSurface;
      }
    } else {
      rawPb = [self createIOSurfaceBufferWithWidth:self.width height:self.height surfaceOut:&rawSurf];
      ownsRawPb = (rawPb != NULL);
    }

    if (rawPb && rawSurf) {
      self.renderDisplayFn(0, CFSTR("LCD"), rawSurf, 0, 0);
      if (probingRenderServer) {
        if (!IFarmIsPixelBufferBlank(rawPb)) {
          self.disableRenderServer = NO;
          self.confirmedRenderServer = YES;
          self.blankSurfaceStreak = 0;
          NSLog(@"[IFarmH264Server] CARenderServer recovered -> back to 30fps hardware capture");
        }
      } else if (!self.confirmedRenderServer) {
        if (IFarmIsPixelBufferBlank(rawPb)) {
          self.blankSurfaceStreak += 1;
          if (self.blankSurfaceStreak >= 30) {
            self.disableRenderServer = YES;
            self.lastRenderRetryAt = CFAbsoluteTimeGetCurrent();
            NSLog(@"[IFarmH264Server] CARenderServer returned 30 blank frames, temporarily using XCUIScreen (will retry every 3s)");
          }
        } else {
          self.confirmedRenderServer = YES;
          self.blankSurfaceStreak = 0;
        }
      }
      if (!self.disableRenderServer) {
        if (needsScale) {
          pixelBuffer = [self createScaledEncodeBufferFromCapture];
        } else {
          pixelBuffer = rawPb;
          ownsRawPb = NO;
        }
        if (pixelBuffer) {
          cr = kCVReturnSuccess;
        }
      }
    }

    if (ownsRawPb && rawPb) {
      CVPixelBufferRelease(rawPb);
    }
    if (!needsScale && rawSurf) {
      CFRelease(rawSurf);
    }
  }

  // Đường 2: Fallback CoreVideo Pool / RAM PixelBuffer + XCUIScreen (giống AnyLink, không cần IOSurface khi bị -6662)
  if (cr != kCVReturnSuccess || !pixelBuffer) {
    if (!self.loggedFirstCaptureErr) {
      self.loggedFirstCaptureErr = YES;
      NSLog(@"[IFarmH264Server] IOSurface path unavailable (cr=%d), switching to CVPixelBufferPool+XCUIScreen", (int)cr);
    }
    pixelBuffer = [self allocNonIoSurfacePixelBuffer];
    if (pixelBuffer) {
      typedef id (*MsgSend0)(id, SEL);
      UIImage *shotImg = nil;
      Class xcCls = NSClassFromString(@"XCUIScreen");
      if (xcCls) {
        id scr = ((MsgSend0)objc_msgSend)((id)xcCls, NSSelectorFromString(@"mainScreen"));
        id shot = scr ? ((MsgSend0)objc_msgSend)(scr, NSSelectorFromString(@"screenshot")) : nil;
        shotImg = shot ? ((MsgSend0)objc_msgSend)(shot, NSSelectorFromString(@"image")) : nil;
      }
      BOOL copied = NO;
      if (shotImg && shotImg.CGImage &&
          CVPixelBufferLockBaseAddress(pixelBuffer, 0) == kCVReturnSuccess) {
        void *base = CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t bpr = CVPixelBufferGetBytesPerRow(pixelBuffer);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        if (base && bpr > 0 && cs) {
          CGContextRef ctx = CGBitmapContextCreate(base,
                                                   (size_t)self.width,
                                                   (size_t)self.height,
                                                   8,
                                                   bpr,
                                                   cs,
                                                   kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
          if (ctx) {
            CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
            CGContextDrawImage(ctx, CGRectMake(0, 0, self.width, self.height), shotImg.CGImage);
            CGContextRelease(ctx);
            copied = YES;
            cr = kCVReturnSuccess;
          }
        }
        if (cs) CGColorSpaceRelease(cs);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
      }
      if (!copied) {
        CVPixelBufferRelease(pixelBuffer);
        pixelBuffer = NULL;
      }
    }
  }

  if (cr != kCVReturnSuccess || !pixelBuffer) {
    return;
  }

  [self encodePixelBuffer:pixelBuffer];
  CVPixelBufferRelease(pixelBuffer);
}

- (void)broadcastAnnexB:(NSData *)data {
  if (!data.length) return;
  dispatch_async(self.netQueue, ^{
    NSMutableIndexSet *dead = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < self.clientFds.count; i++) {
      int fd = self.clientFds[i].intValue;
      const uint8_t *bytes = (const uint8_t *)data.bytes;
      size_t remaining = data.length;
      while (remaining > 0) {
        ssize_t sent = send(fd, bytes, remaining, 0);
        if (sent <= 0) {
          close(fd);
          [dead addIndex:i];
          break;
        }
        bytes += sent;
        remaining -= (size_t)sent;
      }
    }
    if (dead.count > 0) {
      [self.clientFds removeObjectsAtIndexes:dead];
      atomic_store(&_activeClientCount, (int)self.clientFds.count);
    }
  });
}

- (void)stop {
  self.running = NO;
  if (self.frameTimer) {
    dispatch_source_cancel(self.frameTimer);
    self.frameTimer = nil;
  }
  if (self.listenFd >= 0) {
    close(self.listenFd);
    self.listenFd = -1;
  }
  dispatch_sync(self.netQueue, ^{
    for (NSNumber *n in self.clientFds) close(n.intValue);
    [self.clientFds removeAllObjects];
    atomic_store(&_activeClientCount, 0);
  });
  dispatch_async(self.encodeQueue, ^{
    [self stopFigCapture];
    self.figCaptureAttempted = NO;
    self.vtWidth = 0;
    self.vtHeight = 0;
    self.lastEncodedFrameAt = 0;
    atomic_store(&_figEncodeInFlight, NO);
    if (self.lastFigPixelBuffer) {
      CFRelease(self.lastFigPixelBuffer);
      self.lastFigPixelBuffer = NULL;
    }
    if (self.capturePixelBuffer) {
      CVPixelBufferRelease(self.capturePixelBuffer);
      self.capturePixelBuffer = NULL;
    }
    if (self.captureSurface) {
      CFRelease(self.captureSurface);
      self.captureSurface = NULL;
    }
    if (self.vimageTempBuf) {
      free(self.vimageTempBuf);
      self.vimageTempBuf = NULL;
      self.vimageTempSize = 0;
    }
    if (self.vtSession) {
      VTCompressionSessionInvalidate(self.vtSession);
      CFRelease(self.vtSession);
      self.vtSession = NULL;
    }
  });
}

@end

static void IFarmVTOutputCallback(void *outputCallbackRefCon,
                                  void *sourceFrameRefCon,
                                  OSStatus status,
                                  VTEncodeInfoFlags infoFlags,
                                  CMSampleBufferRef sampleBuffer) {
  (void)sourceFrameRefCon;
  (void)infoFlags;
  IFarmH264Server *server = (__bridge IFarmH264Server *)outputCallbackRefCon;
  if (status != noErr || !sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
    if (status != noErr && !server.loggedVtOutputErr) {
      server.loggedVtOutputErr = YES;
      NSLog(@"[IFarmH264Server] VTOutputCallback error status=%d", (int)status);
    }
    return;
  }

  NSMutableData *annexB = [NSMutableData data];
  BOOL isKey = NO;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
  if (attachments && CFArrayGetCount(attachments) > 0) {
    CFDictionaryRef dict = CFArrayGetValueAtIndex(attachments, 0);
    isKey = !CFDictionaryContainsKey(dict, kCMSampleAttachmentKey_NotSync);
  }

  if (isKey) {
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
    size_t spsSize = 0, ppsSize = 0;
    const uint8_t *sps = NULL, *pps = NULL;
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, &sps, &spsSize, NULL, NULL) == noErr &&
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 1, &pps, &ppsSize, NULL, NULL) == noErr) {
      NSMutableData *spsPps = [NSMutableData data];
      [spsPps appendBytes:kAnnexBStartCode length:4];
      [spsPps appendBytes:sps length:spsSize];
      [spsPps appendBytes:kAnnexBStartCode length:4];
      [spsPps appendBytes:pps length:ppsSize];
      server.cachedSpsPps = spsPps;
      [annexB appendData:spsPps];
    }
  }

  CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
  size_t totalLen = 0;
  char *dataPtr = NULL;
  if (CMBlockBufferGetDataPointer(block, 0, NULL, &totalLen, &dataPtr) == kCMBlockBufferNoErr && dataPtr) {
    size_t offset = 0;
    while (offset + 4 <= totalLen) {
      uint32_t naluLen = 0;
      memcpy(&naluLen, dataPtr + offset, 4);
      naluLen = CFSwapInt32BigToHost(naluLen);
      offset += 4;
      if (offset + naluLen > totalLen) break;
      [annexB appendBytes:kAnnexBStartCode length:4];
      [annexB appendBytes:dataPtr + offset length:naluLen];
      offset += naluLen;
    }
  }

  if (annexB.length > 0) {
    // Gắn Access Unit Delimiter (AUD) cuối mỗi frame để phía PC decode & hiển thị ngay không phải chờ frame kế tiếp
    [annexB appendBytes:kAnnexBAud length:sizeof(kAnnexBAud)];
  }
  if (!server.loggedFirstFrame && annexB.length > 0) {
    server.loggedFirstFrame = YES;
    NSLog(@"[IFarmH264Server] First H264 output emitted: %lu bytes (key=%d)",
          (unsigned long)annexB.length, isKey);
  }
  [server broadcastAnnexB:annexB];
}
