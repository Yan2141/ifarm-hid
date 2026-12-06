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
#import <unistd.h>

typedef void (*CARenderServerRenderDisplayFn)(kern_return_t, CFStringRef, IOSurfaceRef, int, int);
typedef IOSurfaceRef (*IFarmIOSurfaceCreateFn)(CFDictionaryRef properties);

static const uint8_t kAnnexBStartCode[4] = { 0x00, 0x00, 0x00, 0x01 };
static const uint8_t kAnnexBAud[6] = { 0x00, 0x00, 0x00, 0x01, 0x09, 0xF0 };

@interface IFarmH264Server () {
  _Atomic int _activeClientCount;
}
@property (nonatomic, assign) int listenFd;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *clientFds;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t encodeQueue;
@property (nonatomic, strong) dispatch_source_t frameTimer;
@property (nonatomic, assign) VTCompressionSessionRef vtSession;
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@property (nonatomic, assign) int captureWidth;
@property (nonatomic, assign) int captureHeight;
@property (nonatomic, assign) IOSurfaceRef captureSurface;
@property (nonatomic, assign) CVPixelBufferRef capturePixelBuffer;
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
  }
  return self;
}

- (BOOL)startWithPort:(uint16_t)port fps:(NSInteger)fps maxWidth:(NSInteger)maxWidth bitrateBps:(NSInteger)bitrateBps {
  if (self.running) return YES;
  self.fps = fps > 0 ? fps : 30;
  self.bitrateBps = bitrateBps > 0 ? bitrateBps : 3200000;

  CGRect bounds = [UIScreen mainScreen].bounds;
  CGFloat scale = [UIScreen mainScreen].scale;
  int capW = MAX(256, (int)llround(bounds.size.width * scale));
  int capH = MAX(256, (int)llround(bounds.size.height * scale));
  capW = MAX(256, (capW / 2) * 2);
  capH = MAX(256, (capH / 2) * 2);
  self.captureWidth = capW;
  self.captureHeight = capH;

  // Giữ độ phân giải gốc cho màn <= 768px (như iPhone 7 750x1334) để VideoToolbox encode thẳng từ IOSurface không tốn CPU scale
  CGFloat aspect = (CGFloat)capH / (CGFloat)MAX(1, capW);
  int effMaxW = (maxWidth > 0) ? (int)maxWidth : 720;
  if (capW <= 768 && effMaxW <= 768) {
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

- (void)setupVideoToolbox {
  if (self.vtSession) {
    VTCompressionSessionInvalidate(self.vtSession);
    CFRelease(self.vtSession);
    self.vtSession = NULL;
  }

  NSDictionary *srcAttrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
    (id)kCVPixelBufferWidthKey: @(self.width),
    (id)kCVPixelBufferHeightKey: @(self.height),
    (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
    (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES
  };
  OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault,
                                           self.width,
                                           self.height,
                                           kCMVideoCodecType_H264,
                                           NULL,
                                           (__bridge CFDictionaryRef)srcAttrs,
                                           NULL,
                                           IFarmVTOutputCallback,
                                           (__bridge void *)self,
                                           &_vtSession);
  if (st != noErr || !self.vtSession) {
    NSLog(@"[IFarmH264Server] VTCompressionSessionCreate failed status=%d", (int)st);
    return;
  }

  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
  int expFps = (int)self.fps;
  CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &expFps);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum);
  CFRelease(fpsNum);

  int maxKeyInterval = (int)(self.fps * 2);
  CFNumberRef keyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &maxKeyInterval);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyNum);
  CFRelease(keyNum);

  double keyDur = 2.0;
  CFNumberRef keyDurNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &keyDur);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyDurNum);
  CFRelease(keyDurNum);

  int bitrate = (int)self.bitrateBps;
  CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitrate);
  VTSessionSetProperty(self.vtSession, kVTCompressionPropertyKey_AverageBitRate, brNum);
  CFRelease(brNum);

  VTCompressionSessionPrepareToEncodeFrames(self.vtSession);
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
  CVPixelBufferPoolRef pool = self.vtSession ? VTCompressionSessionGetPixelBufferPool(self.vtSession) : NULL;
  if (pool) {
    CVReturn pr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
    if (pr == kCVReturnSuccess && pb) return pb;
    pb = NULL;
  }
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

- (void)captureAndEncodeFrame {
  if (!self.running) return;

  // Kiểm tra client bằng atomic (không bao giờ dispatch_sync vào netQueue gây nghẽn encodeQueue khi TCP gửi chậm)
  if (atomic_load(&_activeClientCount) <= 0) return;

  if (!self.vtSession) {
    [self setupVideoToolbox];
    if (!self.vtSession) return;
    self.needForceKeyFrame = YES;
  }

  CVPixelBufferRef pixelBuffer = NULL;
  CVReturn cr = kCVReturnError;
  const BOOL needsScale = (self.captureWidth != self.width || self.captureHeight != self.height);

  // Nếu trước đó CARenderServer bị tạm tắt do màn hình đen lúc khởi động -> thử bật lại mỗi 3 giây
  BOOL probingRenderServer = NO;
  if (self.disableRenderServer && self.renderDisplayFn) {
    const CFTimeInterval now = CFAbsoluteTimeGetCurrent();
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
      NSLog(@"[IFarmH264Server] VT session invalidated (%d), recreating...", (int)encSt);
      [self setupVideoToolbox];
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
  if (frameProps) CFRelease(frameProps);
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
