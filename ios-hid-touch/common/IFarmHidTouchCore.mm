#import "IFarmHidTouchCore.h"

#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <atomic>
#include <cmath>
#include <cstring>
#include <mutex>
#include <string>

// ============================================================================
// Dynamic IOKit HID Private API bindings (không phụ thuộc private headers)
// CHÚ Ý ABI ARM64 (__LP64__): trên iOS 64-bit, IOHIDFloat BẮT BUỘC là double (64-bit)!
// ============================================================================
typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDService *IOHIDServiceRef;
typedef uint32_t IOHIDEventOptionBits;
typedef uint32_t IOHIDEventField;
#ifdef __LP64__
typedef double IOHIDFloat;
#else
typedef float IOHIDFloat;
#endif

typedef void (*IOHIDEventSystemClientEventCallback)(void *target,
                                                    void *refcon,
                                                    IOHIDServiceRef service,
                                                    IOHIDEventRef event);

typedef IOHIDEventSystemClientRef (*FnCreateClient)(CFAllocatorRef);
typedef void (*FnScheduleRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*FnUnscheduleRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*FnRegisterCallback)(IOHIDEventSystemClientRef, IOHIDEventSystemClientEventCallback, void *, void *);
typedef void (*FnUnregisterCallback)(IOHIDEventSystemClientRef, IOHIDEventSystemClientEventCallback, void *, void *);
typedef void (*FnDispatchEvent)(IOHIDEventSystemClientRef, IOHIDEventRef);

typedef IOHIDEventRef (*FnCreateDigitizerEvent)(CFAllocatorRef,
                                                uint64_t timeStamp,
                                                uint32_t transducer,
                                                uint32_t index,
                                                uint32_t identity,
                                                uint32_t eventMask,
                                                uint32_t buttonMask,
                                                IOHIDFloat x,
                                                IOHIDFloat y,
                                                IOHIDFloat z,
                                                IOHIDFloat tipPressure,
                                                IOHIDFloat barrelPressure,
                                                Boolean range,
                                                Boolean touch,
                                                IOHIDEventOptionBits options);

typedef IOHIDEventRef (*FnCreateDigitizerFingerEvent)(CFAllocatorRef,
                                                      uint64_t timeStamp,
                                                      uint32_t index,
                                                      uint32_t identity,
                                                      uint32_t eventMask,
                                                      IOHIDFloat x,
                                                      IOHIDFloat y,
                                                      IOHIDFloat z,
                                                      IOHIDFloat tipPressure,
                                                      IOHIDFloat twist,
                                                      Boolean range,
                                                      Boolean touch,
                                                      IOHIDEventOptionBits options);

typedef void (*FnAppendEvent)(IOHIDEventRef parent, IOHIDEventRef child);
typedef void (*FnSetIntVal)(IOHIDEventRef event, IOHIDEventField field, int value);
typedef void (*FnSetFloatVal)(IOHIDEventRef event, IOHIDEventField field, IOHIDFloat value);
typedef void (*FnSetSenderID)(IOHIDEventRef event, uint64_t senderID);
typedef uint32_t (*FnGetType)(IOHIDEventRef event);
typedef uint64_t (*FnGetSenderID)(IOHIDEventRef event);

struct IOKitHidApi {
    bool loaded = false;
    FnCreateClient createClient = nullptr;
    FnScheduleRunLoop scheduleRunLoop = nullptr;
    FnUnscheduleRunLoop unscheduleRunLoop = nullptr;
    FnRegisterCallback registerCallback = nullptr;
    FnUnregisterCallback unregisterCallback = nullptr;
    FnDispatchEvent dispatchEvent = nullptr;
    FnCreateDigitizerEvent createDigitizer = nullptr;
    FnCreateDigitizerFingerEvent createFinger = nullptr;
    FnAppendEvent appendEvent = nullptr;
    FnSetIntVal setIntVal = nullptr;
    FnSetFloatVal setFloatVal = nullptr;
    FnSetSenderID setSenderID = nullptr;
    FnGetType getType = nullptr;
    FnGetSenderID getSenderID = nullptr;

    void ensureLoaded() {
        if (loaded) return;
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (!handle) {
            handle = RTLD_DEFAULT;
        }
        createClient      = (FnCreateClient)dlsym(handle, "IOHIDEventSystemClientCreate");
        scheduleRunLoop   = (FnScheduleRunLoop)dlsym(handle, "IOHIDEventSystemClientScheduleWithRunLoop");
        unscheduleRunLoop = (FnUnscheduleRunLoop)dlsym(handle, "IOHIDEventSystemClientUnscheduleWithRunLoop");
        registerCallback  = (FnRegisterCallback)dlsym(handle, "IOHIDEventSystemClientRegisterEventCallback");
        unregisterCallback= (FnUnregisterCallback)dlsym(handle, "IOHIDEventSystemClientUnregisterEventCallback");
        dispatchEvent     = (FnDispatchEvent)dlsym(handle, "IOHIDEventSystemClientDispatchEvent");
        createDigitizer   = (FnCreateDigitizerEvent)dlsym(handle, "IOHIDEventCreateDigitizerEvent");
        createFinger      = (FnCreateDigitizerFingerEvent)dlsym(handle, "IOHIDEventCreateDigitizerFingerEvent");
        appendEvent       = (FnAppendEvent)dlsym(handle, "IOHIDEventAppendEvent");
        setIntVal         = (FnSetIntVal)dlsym(handle, "IOHIDEventSetIntegerValue");
        setFloatVal       = (FnSetFloatVal)dlsym(handle, "IOHIDEventSetFloatValue");
        setSenderID       = (FnSetSenderID)dlsym(handle, "IOHIDEventSetSenderID");
        getType           = (FnGetType)dlsym(handle, "IOHIDEventGetType");
        getSenderID       = (FnGetSenderID)dlsym(handle, "IOHIDEventGetSenderID");

        loaded = (createClient && dispatchEvent && createDigitizer && createFinger &&
                  appendEvent && setIntVal && setFloatVal && setSenderID);
    }
};

static IOKitHidApi g_hid;

static constexpr uint32_t kIOHIDEventTypeDigitizer = 11;
static constexpr int kMaxFingers = 20;
static constexpr int kTouchUp = 0;
static constexpr int kTouchDown = 1;
static constexpr int kTouchMove = 2;
static constexpr int kTouchDataLen = 13;
static constexpr uint64_t kFallbackSenderID = 0x8000000817319372ULL;

struct FingerState {
    bool active = false;
    int phase = kTouchUp;
    float x = 0.0f;
    float y = 0.0f;
};

static std::atomic<uint64_t> g_senderID{0};
static std::atomic<bool> g_hasRealSenderID{false};
static IOHIDEventSystemClientRef g_dispatchClient = nullptr;
static IOHIDEventSystemClientRef g_monitorClient = nullptr;
static CFRunLoopRef g_monitorRunLoop = nullptr;
static std::mutex g_touchMutex;
static FingerState g_fingers[kMaxFingers];

static NSString *senderIdCachePath(void) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *base = paths.firstObject ?: @"/tmp";
    return [base stringByAppendingPathComponent:@"ifarm_hid_senderid.plist"];
}

static NSInteger kernelBootTime(void) {
    struct timeval boottime;
    size_t size = sizeof(boottime);
    int mib[2] = { CTL_KERN, KERN_BOOTTIME };
    if (sysctl(mib, 2, &boottime, &size, nullptr, 0) != 0 || boottime.tv_sec == 0) {
        return 0;
    }
    return (NSInteger)boottime.tv_sec;
}

static bool isValidHardwareDigitizerSenderID(uint64_t sid) {
    // IOKit RegistryEntryID của màn hình cảm ứng thật trên iOS luôn nằm trong dải 0x100000000..0x1FFFFFFFF (33-bit).
    // Loại bỏ hoàn toàn senderID tạm thời của XCTest/WDA (dạng 0x1573CB0200001, 0x115353BF00004 -> > 0x1FFFFFFFF)
    // vì các ID tạm đó bị backboardd từ chối ("unknown senderID / non-digitizer sender") ngay sau khi kết thúc thao tác!
    return (sid >= 0x100000000ULL && sid <= 0x1FFFFFFFFULL);
}

static void saveSenderIdToCache(uint64_t sid) {
    if (!isValidHardwareDigitizerSenderID(sid)) return;
    NSInteger bootTime = kernelBootTime();
    if (bootTime == 0) return;
    NSDictionary *dict = @{
        @"bootTime": @(bootTime),
        @"senderID": @(sid)
    };
    [dict writeToFile:senderIdCachePath() atomically:YES];
}

static uint64_t loadCachedSenderId(void) {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:senderIdCachePath()];
    if (!dict) return 0;
    NSInteger savedBoot = [dict[@"bootTime"] integerValue];
    NSInteger curBoot = kernelBootTime();
    uint64_t sid = [dict[@"senderID"] unsignedLongLongValue];
    if (curBoot != 0 && labs(savedBoot - curBoot) <= 3 && isValidHardwareDigitizerSenderID(sid)) {
        return sid;
    }
    // Tự xóa cache cũ/nhiễm senderID tạm
    [[NSFileManager defaultManager] removeItemAtPath:senderIdCachePath() error:nil];
    return 0;
}

static void hidMonitorCallback(void *target, void *refcon, IOHIDServiceRef service, IOHIDEventRef event) {
    (void)target;
    (void)refcon;
    (void)service;
    if (!event || !g_hid.getType || !g_hid.getSenderID) return;
    if (g_hid.getType(event) != kIOHIDEventTypeDigitizer) return;

    uint64_t sid = g_hid.getSenderID(event);
    if (isValidHardwareDigitizerSenderID(sid)) {
        bool wasReal = g_hasRealSenderID.exchange(true);
        g_senderID.store(sid);
        if (!wasReal) {
            saveSenderIdToCache(sid);
            NSLog(@"[iFarmHID] Captured real hardware digitizer senderID: 0x%llX", (unsigned long long)sid);
            if (g_monitorClient && g_monitorRunLoop && g_hid.unregisterCallback && g_hid.unscheduleRunLoop) {
                g_hid.unregisterCallback(g_monitorClient, hidMonitorCallback, nullptr, nullptr);
                g_hid.unscheduleRunLoop(g_monitorClient, g_monitorRunLoop, kCFRunLoopDefaultMode);
            }
        }
    }
}

static int parseFixedInt(const char *s, int len) {
    int val = 0;
    for (int i = 0; i < len; ++i) {
        if (s[i] < '0' || s[i] > '9') return -1;
        val = val * 10 + (s[i] - '0');
    }
    return val;
}

// ============================================================================
// IFarmHidTouchServer Implementation
// ============================================================================
@interface IFarmHidTouchServer ()
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign, readwrite) uint16_t port;
@property (nonatomic, assign, readwrite) CGSize nativeScreenSize;
@property (nonatomic, assign, readwrite) NSUInteger connectedClients;
@property (nonatomic, assign, readwrite) NSUInteger totalEventsDispatched;
@property (nonatomic, copy, readwrite) NSString *statusText;
@end

@implementation IFarmHidTouchServer {
    int _listenFd;
    dispatch_queue_t _acceptQueue;
    dispatch_queue_t _clientQueue;
}

+ (instancetype)sharedServer {
    static IFarmHidTouchServer *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[IFarmHidTouchServer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFd = -1;
        _port = 6000;
        _acceptQueue = dispatch_queue_create("com.ifarm.hidtouch.accept", DISPATCH_QUEUE_SERIAL);
        _clientQueue = dispatch_queue_create("com.ifarm.hidtouch.clients", DISPATCH_QUEUE_CONCURRENT);
        _statusText = @"Chưa khởi động";
        [self refreshScreenMetrics];
    }
    return self;
}

- (uint64_t)senderID {
    return g_senderID.load();
}

- (BOOL)hasRealSenderID {
    return g_hasRealSenderID.load() ? YES : NO;
}

- (void)refreshScreenMetrics {
    __block CGSize sz = CGSizeMake(750, 1334);
    auto readScreen = ^{
        CGRect nb = [UIScreen mainScreen].nativeBounds;
        CGFloat w = MIN(nb.size.width, nb.size.height);
        CGFloat h = MAX(nb.size.width, nb.size.height);
        if (w >= 200 && h >= 200) {
            sz = CGSizeMake(w, h);
        }
    };
    if ([NSThread isMainThread]) {
        readScreen();
    } else {
        dispatch_sync(dispatch_get_main_queue(), readScreen);
    }
    self.nativeScreenSize = sz;
}

- (void)startSenderIdMonitor {
    uint64_t cached = loadCachedSenderId();
    if (cached != 0) {
        g_senderID.store(cached);
        g_hasRealSenderID.store(true);
        NSLog(@"[iFarmHID] Loaded cached senderID: 0x%llX", (unsigned long long)cached);
        return;
    }

    if (!g_hid.createClient || !g_hid.scheduleRunLoop || !g_hid.registerCallback) return;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        g_monitorClient = g_hid.createClient(kCFAllocatorDefault);
        if (!g_monitorClient) return;
        g_monitorRunLoop = CFRunLoopGetCurrent();
        g_hid.scheduleRunLoop(g_monitorClient, g_monitorRunLoop, kCFRunLoopDefaultMode);
        g_hid.registerCallback(g_monitorClient, hidMonitorCallback, nullptr, nullptr);
        CFRunLoopRun();
    });
}

- (BOOL)startOnPort:(uint16_t)port {
    if (self.running) return YES;

    g_hid.ensureLoaded();
    if (!g_hid.loaded) {
        self.statusText = @"Lỗi: Không nạp được IOKit HID API";
        NSLog(@"[iFarmHID] Failed to load IOKit HID symbols");
        return NO;
    }

    if (!g_dispatchClient) {
        g_dispatchClient = g_hid.createClient(kCFAllocatorDefault);
    }
    if (!g_dispatchClient) {
        self.statusText = @"Lỗi: Thiếu quyền HID (cần cài qua TrollStore)";
        NSLog(@"[iFarmHID] IOHIDEventSystemClientCreate returned NULL");
        return NO;
    }

    [self refreshScreenMetrics];
    [self startSenderIdMonitor];

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        self.statusText = @"Lỗi tạo TCP socket";
        return NO;
    }

    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
#ifdef SO_NOSIGPIPE
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &opt, sizeof(opt));
#endif

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(port);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        self.statusText = [NSString stringWithFormat:@"Cổng %u đang bận", port];
        NSLog(@"[iFarmHID] bind(%u) failed: %d", port, errno);
        return NO;
    }

    if (listen(fd, 16) < 0) {
        close(fd);
        self.statusText = [NSString stringWithFormat:@"Lỗi listen cổng %u", port];
        return NO;
    }

    _listenFd = fd;
    self.port = port;
    self.running = YES;
    self.statusText = [NSString stringWithFormat:@"Đang chạy cổng %u (%dx%d)",
                       port,
                       (int)self.nativeScreenSize.width,
                       (int)self.nativeScreenSize.height];
    NSLog(@"[iFarmHID] Listening on TCP port %u (screen %.0fx%.0f)",
          port, self.nativeScreenSize.width, self.nativeScreenSize.height);

    dispatch_async(_acceptQueue, ^{
        while (self.running && self->_listenFd >= 0) {
            struct sockaddr_in caddr;
            socklen_t clen = sizeof(caddr);
            int cfd = accept(self->_listenFd, (struct sockaddr *)&caddr, &clen);
            if (cfd < 0) {
                if (!self.running) break;
                usleep(20000);
                continue;
            }
            int one = 1;
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef SO_NOSIGPIPE
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
            dispatch_async(self->_clientQueue, ^{
                [self handleClientFd:cfd];
            });
        }
    });

    return YES;
}

- (void)stop {
    self.running = NO;
    if (_listenFd >= 0) {
        shutdown(_listenFd, SHUT_RDWR);
        close(_listenFd);
        _listenFd = -1;
    }
    self.statusText = @"Đã dừng";
}

- (void)handleClientFd:(int)cfd {
    @synchronized (self) {
        self.connectedClients += 1;
    }

    std::string buf;
    char tmp[1024];
    while (self.running) {
        ssize_t n = recv(cfd, tmp, sizeof(tmp), 0);
        if (n <= 0) break;
        buf.append(tmp, (size_t)n);

        size_t pos = 0;
        while ((pos = buf.find('\n')) != std::string::npos) {
            std::string line = buf.substr(0, pos);
            buf.erase(0, pos + 1);
            while (!line.empty() && (line.back() == '\r' || line.back() == ' ')) {
                line.pop_back();
            }
            if (line.empty()) continue;

            std::string reply = [self processLine:line];
            if (!reply.empty()) {
                send(cfd, reply.data(), reply.size(), 0);
            }
        }
        if (buf.size() > 8192) {
            buf.clear();
        }
    }

    close(cfd);
    BOOL releaseAll = NO;
    @synchronized (self) {
        if (self.connectedClients > 0) self.connectedClients -= 1;
        releaseAll = (self.connectedClients == 0);
    }
    if (releaseAll) {
        [self releaseAllActiveFingers];
    }
}

- (void)releaseAllActiveFingers {
    for (int f = 1; f < kMaxFingers; ++f) {
        bool needUp = false;
        float fx = 0.0f, fy = 0.0f;
        {
            std::lock_guard<std::mutex> lock(g_touchMutex);
            if (g_fingers[f].active) {
                needUp = true;
                fx = g_fingers[f].x;
                fy = g_fingers[f].y;
            }
        }
        if (needUp) {
            char upPkt[32];
            snprintf(upPkt, sizeof(upPkt), "1010%02d%05d%05d",
                     f,
                     (int)llround(MAX(0.0f, fx) * 10.0f),
                     (int)llround(MAX(0.0f, fy) * 10.0f));
            [self processLine:std::string(upPkt)];
        }
    }
}

- (std::string)processLine:(const std::string &)line {
    if (line.size() < 2) return "";

    int taskId = parseFixedInt(line.c_str(), 2);
    const char *payload = line.c_str() + 2;
    size_t payloadLen = line.size() - 2;

    if (taskId == 10) {
        // TASK_PERFORM_TOUCH: <count:1>[<type:1><finger:2><x10:5><y10:5>]...
        if (payloadLen < 1 + kTouchDataLen) return "";
        int count = payload[0] - '0';
        if (count < 1 || count > 9) return "";
        if (payloadLen < (size_t)(1 + count * kTouchDataLen)) return "";

        [self dispatchRawTouchCount:count data:payload + 1];
        return "";
    }

    if (taskId == 25) {
        // TASK_GET_DEVICE_INFO
        int sub = (payloadLen >= 1) ? (payload[0] - '0') : 1;
        if (sub == 1) {
            char resp[96];
            snprintf(resp, sizeof(resp), "0;;%.6f;;%.6f\r\n",
                     (double)self.nativeScreenSize.width,
                     (double)self.nativeScreenSize.height);
            return std::string(resp);
        }
        if (sub == 2) {
            return "0;;1\r\n";
        }
        if (sub == 3) {
            CGFloat sc = [UIScreen mainScreen].scale;
            char resp[48];
            snprintf(resp, sizeof(resp), "0;;%.6f\r\n", (double)sc);
            return std::string(resp);
        }
        return "0;;iFarmHID\r\n";
    }

    if (taskId == 99) {
        return "0;;IFARM_HID_OK\r\n";
    }

    return "";
}

- (void)dispatchRawTouchCount:(int)count data:(const char *)data {
    if (!g_hid.loaded || !g_dispatchClient) return;

    const float sw = (float)MAX(1.0, self.nativeScreenSize.width);
    const float sh = (float)MAX(1.0, self.nativeScreenSize.height);
    const uint64_t ts = mach_absolute_time();

    std::lock_guard<std::mutex> lock(g_touchMutex);

    IOHIDEventRef parent = g_hid.createDigitizer(kCFAllocatorDefault,
                                                 ts,
                                                 3,  // kIOHIDDigitizerTransducerTypeHand
                                                 99,
                                                 1,
                                                 0,
                                                 0,
                                                 0.0, 0.0, 0.0,
                                                 0.0, 0.0,
                                                 false, false,
                                                 0);
    if (!parent) return;

    g_hid.setIntVal(parent, 0xb0019, 1); // kIOHIDEventFieldDigitizerIsDisplayIntegrated
    g_hid.setIntVal(parent, 0x4, 1);     // kIOHIDEventFieldIsBuiltIn (bắt buộc trên iOS!)

    auto appendFinger = [&](int type, int finger, double fx, double fy) {
        uint32_t eventMask = 2;
        Boolean touching = (type != kTouchUp);
        if (type == kTouchDown) {
            eventMask = 3; // Range | Touch
        } else if (type == kTouchMove) {
            eventMask = 4; // Position
        } else {
            eventMask = 2; // Touch Up
        }

        IOHIDEventRef child = g_hid.createFinger(kCFAllocatorDefault,
                                                 ts,
                                                 (uint32_t)finger,
                                                 3,
                                                 eventMask,
                                                 (IOHIDFloat)(fx / (double)sw),
                                                 (IOHIDFloat)(fy / (double)sh),
                                                 0.0,
                                                 0.0,
                                                 0.0,
                                                 touching,
                                                 touching,
                                                 0);
        if (child) {
            g_hid.setFloatVal(child, 0xb0014, 0.04); // Major radius
            g_hid.setFloatVal(child, 0xb0015, 0.04); // Minor radius
            g_hid.appendEvent(parent, child);
            CFRelease(child);
            return true;
        }
        return false;
    };

    bool included[kMaxFingers] = {};
    int activeCount = 0;
    for (int i = 0; i < count; ++i) {
        const char *item = data + i * kTouchDataLen;
        int type = item[0] - '0';
        int finger = parseFixedInt(item + 1, 2);
        int x10 = parseFixedInt(item + 3, 5);
        int y10 = parseFixedInt(item + 8, 5);
        if (finger < 1 || finger >= kMaxFingers || x10 < 0 || y10 < 0) continue;

        float fx = (float)x10 / 10.0f;
        float fy = (float)y10 / 10.0f;

        if (appendFinger(type, finger, fx, fy)) {
            activeCount++;
        }
        g_fingers[finger].phase = type;
        g_fingers[finger].x = fx;
        g_fingers[finger].y = fy;
        g_fingers[finger].active = (type != kTouchUp);
        included[finger] = true;
    }

    // Giữ trạng thái các ngón khác nếu đang cảm ứng đa điểm (chuẩn ZXTouch)
    for (int f = 1; f < kMaxFingers; ++f) {
        if (g_fingers[f].active && !included[f]) {
            if (appendFinger(g_fingers[f].phase, f, g_fingers[f].x, g_fingers[f].y)) {
                activeCount++;
            }
        }
    }

    if (activeCount > 0) {
        g_hid.setIntVal(parent, 0xb0007, 0x23);
        g_hid.setIntVal(parent, 0xb0008, 1);
        g_hid.setIntVal(parent, 0xb0009, 1);

        uint64_t sid = g_senderID.load();
        if (sid == 0) sid = kFallbackSenderID;
        g_hid.setSenderID(parent, sid);

        g_hid.dispatchEvent(g_dispatchClient, parent);
        self.totalEventsDispatched += 1;
    }

    CFRelease(parent);
}

- (void)performSelfTestTap {
    CGFloat cx = self.nativeScreenSize.width * 0.5;
    CGFloat cy = self.nativeScreenSize.height * 0.5;
    char downPkt[32], upPkt[32];
    snprintf(downPkt, sizeof(downPkt), "101101%05d%05d", (int)llround(cx * 10.0), (int)llround(cy * 10.0));
    snprintf(upPkt, sizeof(upPkt), "101001%05d%05d", (int)llround(cx * 10.0), (int)llround(cy * 10.0));

    std::string upLine(upPkt);
    [self processLine:std::string(downPkt)];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(40 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self processLine:upLine];
    });
}

@end
