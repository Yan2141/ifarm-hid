#import "IFarmHidTouchCore.h"

#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <objc/message.h>
#include <sys/socket.h>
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
typedef IOHIDEventSystemClientRef (*FnCreateClientWithType)(CFAllocatorRef, int32_t type, CFDictionaryRef attrs);
typedef void (*FnSetMatching)(IOHIDEventSystemClientRef, CFDictionaryRef);
typedef CFArrayRef (*FnCopyServices)(IOHIDEventSystemClientRef);
typedef CFTypeRef (*FnServiceGetRegistryID)(IOHIDServiceRef);
typedef CFTypeRef (*FnServiceCopyProperty)(IOHIDServiceRef, CFStringRef);
typedef Boolean (*FnServiceConformsTo)(IOHIDServiceRef, uint32_t usagePage, uint32_t usage);
typedef void (*FnScheduleRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*FnUnscheduleRunLoop)(IOHIDEventSystemClientRef, CFRunLoopRef, CFStringRef);
typedef void (*FnRegisterCallback)(IOHIDEventSystemClientRef, IOHIDEventSystemClientEventCallback, void *, void *);
typedef void (*FnUnregisterCallback)(IOHIDEventSystemClientRef, IOHIDEventSystemClientEventCallback, void *, void *);
typedef void (*FnDispatchEvent)(IOHIDEventSystemClientRef, IOHIDEventRef);

typedef CFMutableDictionaryRef (*FnIOServiceMatching)(const char *name);
typedef kern_return_t (*FnIOServiceGetMatchingServices)(mach_port_t masterPort, CFDictionaryRef matching, uint32_t *existing);
typedef uint32_t (*FnIOIteratorNext)(uint32_t iterator);
typedef kern_return_t (*FnIOObjectRelease)(uint32_t object);
typedef kern_return_t (*FnIORegistryEntryGetRegistryEntryID)(uint32_t entry, uint64_t *entryID);
typedef CFTypeRef (*FnIORegistryEntryCreateCFProperty)(uint32_t entry, CFStringRef key, CFAllocatorRef allocator, uint32_t options);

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
    FnCreateClientWithType createClientWithType = nullptr;
    FnSetMatching setMatching = nullptr;
    FnCopyServices copyServices = nullptr;
    FnServiceGetRegistryID serviceGetRegistryID = nullptr;
    FnServiceCopyProperty serviceCopyProperty = nullptr;
    FnServiceConformsTo serviceConformsTo = nullptr;
    FnScheduleRunLoop scheduleRunLoop = nullptr;
    FnUnscheduleRunLoop unscheduleRunLoop = nullptr;
    FnRegisterCallback registerCallback = nullptr;
    FnUnregisterCallback unregisterCallback = nullptr;
    FnDispatchEvent dispatchEvent = nullptr;
    FnIOServiceMatching ioServiceMatching = nullptr;
    FnIOServiceGetMatchingServices ioServiceGetMatchingServices = nullptr;
    FnIOIteratorNext ioIteratorNext = nullptr;
    FnIOObjectRelease ioObjectRelease = nullptr;
    FnIORegistryEntryGetRegistryEntryID ioRegEntryGetID = nullptr;
    FnIORegistryEntryCreateCFProperty ioRegEntryCreateProp = nullptr;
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
        createClient         = (FnCreateClient)dlsym(handle, "IOHIDEventSystemClientCreate");
        createClientWithType = (FnCreateClientWithType)dlsym(handle, "IOHIDEventSystemClientCreateWithType");
        setMatching          = (FnSetMatching)dlsym(handle, "IOHIDEventSystemClientSetMatching");
        copyServices         = (FnCopyServices)dlsym(handle, "IOHIDEventSystemClientCopyServices");
        serviceGetRegistryID = (FnServiceGetRegistryID)dlsym(handle, "IOHIDServiceClientGetRegistryID");
        serviceCopyProperty  = (FnServiceCopyProperty)dlsym(handle, "IOHIDServiceClientCopyProperty");
        serviceConformsTo    = (FnServiceConformsTo)dlsym(handle, "IOHIDServiceClientConformsTo");
        scheduleRunLoop      = (FnScheduleRunLoop)dlsym(handle, "IOHIDEventSystemClientScheduleWithRunLoop");
        unscheduleRunLoop    = (FnUnscheduleRunLoop)dlsym(handle, "IOHIDEventSystemClientUnscheduleWithRunLoop");
        registerCallback     = (FnRegisterCallback)dlsym(handle, "IOHIDEventSystemClientRegisterEventCallback");
        unregisterCallback   = (FnUnregisterCallback)dlsym(handle, "IOHIDEventSystemClientUnregisterEventCallback");
        dispatchEvent        = (FnDispatchEvent)dlsym(handle, "IOHIDEventSystemClientDispatchEvent");

        ioServiceMatching            = (FnIOServiceMatching)dlsym(handle, "IOServiceMatching");
        ioServiceGetMatchingServices = (FnIOServiceGetMatchingServices)dlsym(handle, "IOServiceGetMatchingServices");
        ioIteratorNext               = (FnIOIteratorNext)dlsym(handle, "IOIteratorNext");
        ioObjectRelease              = (FnIOObjectRelease)dlsym(handle, "IOObjectRelease");
        ioRegEntryGetID              = (FnIORegistryEntryGetRegistryEntryID)dlsym(handle, "IORegistryEntryGetRegistryEntryID");
        ioRegEntryCreateProp         = (FnIORegistryEntryCreateCFProperty)dlsym(handle, "IORegistryEntryCreateCFProperty");

        createDigitizer      = (FnCreateDigitizerEvent)dlsym(handle, "IOHIDEventCreateDigitizerEvent");
        createFinger         = (FnCreateDigitizerFingerEvent)dlsym(handle, "IOHIDEventCreateDigitizerFingerEvent");
        appendEvent          = (FnAppendEvent)dlsym(handle, "IOHIDEventAppendEvent");
        setIntVal            = (FnSetIntVal)dlsym(handle, "IOHIDEventSetIntegerValue");
        setFloatVal          = (FnSetFloatVal)dlsym(handle, "IOHIDEventSetFloatValue");
        setSenderID          = (FnSetSenderID)dlsym(handle, "IOHIDEventSetSenderID");
        getType              = (FnGetType)dlsym(handle, "IOHIDEventGetType");
        getSenderID          = (FnGetSenderID)dlsym(handle, "IOHIDEventGetSenderID");

        loaded = ((createClient || createClientWithType) && dispatchEvent && createDigitizer &&
                  createFinger && appendEvent && setIntVal && setFloatVal && setSenderID);
    }
};

static IOKitHidApi g_hid;

static constexpr uint32_t kIOHIDEventTypeDigitizer = 11;
static constexpr int32_t kIOHIDEventSystemClientTypeMonitor = 1;
static constexpr uint32_t kHIDPage_Digitizer = 0x0D;
static constexpr uint32_t kHIDUsage_Dig_TouchScreen = 0x04;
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
static std::atomic<uint64_t> g_lastDiscoverNs{0};
static IOHIDEventSystemClientRef g_dispatchClient = nullptr;
static IOHIDEventSystemClientRef g_monitorClient = nullptr;
static CFRunLoopRef g_monitorRunLoop = nullptr;
static std::mutex g_touchMutex;
static FingerState g_fingers[kMaxFingers];

static bool isValidHardwareDigitizerSenderID(uint64_t sid) {
    // IOKit RegistryEntryID của màn hình cảm ứng thật trên iOS luôn nằm trong dải 0x100000000..0x1FFFFFFFF (33-bit).
    // Loại bỏ hoàn toàn senderID tạm thời của XCTest/WDA (dạng 0x1573CB0200001, 0x8000000817319372 -> > 0x1FFFFFFFF)
    // vì các ID tạm đó bị backboardd từ chối ("unknown senderID / non-digitizer sender")!
    return (sid >= 0x100000000ULL && sid <= 0x1FFFFFFFFULL);
}

static bool cfTypeToUint64(CFTypeRef val, uint64_t *outVal) {
    if (!val || CFGetTypeID(val) != CFNumberGetTypeID()) return false;
    int64_t signedVal = 0;
    if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &signedVal) && signedVal > 0) {
        *outVal = (uint64_t)signedVal;
        return true;
    }
    return false;
}

static uint64_t queryDigitizerFromHidClient(IOHIDEventSystemClientRef client) {
    if (!client || !g_hid.copyServices || !g_hid.serviceGetRegistryID) return 0;
    CFArrayRef svcs = g_hid.copyServices(client);
    if (!svcs) return 0;

    uint64_t bestSid = 0;
    int bestScore = 0;
    const CFIndex count = CFArrayGetCount(svcs);
    for (CFIndex i = 0; i < count; ++i) {
        IOHIDServiceRef svc = (IOHIDServiceRef)CFArrayGetValueAtIndex(svcs, i);
        if (!svc) continue;

        CFTypeRef regObj = g_hid.serviceGetRegistryID(svc);
        uint64_t sid = 0;
        if (!cfTypeToUint64(regObj, &sid) || !isValidHardwareDigitizerSenderID(sid)) continue;

        bool isTouchScreen = (g_hid.serviceConformsTo &&
                              g_hid.serviceConformsTo(svc, kHIDPage_Digitizer, kHIDUsage_Dig_TouchScreen));
        uint64_t usagePage = 0, usage = 0, builtIn = 0;
        if (g_hid.serviceCopyProperty) {
            CFTypeRef pUp = g_hid.serviceCopyProperty(svc, CFSTR("PrimaryUsagePage"));
            cfTypeToUint64(pUp, &usagePage);
            if (pUp) CFRelease(pUp);

            CFTypeRef pU = g_hid.serviceCopyProperty(svc, CFSTR("PrimaryUsage"));
            cfTypeToUint64(pU, &usage);
            if (pU) CFRelease(pU);

            CFTypeRef pBi = g_hid.serviceCopyProperty(svc, CFSTR("Built-In"));
            if (pBi && CFGetTypeID(pBi) == CFBooleanGetTypeID()) {
                builtIn = CFBooleanGetValue((CFBooleanRef)pBi) ? 1 : 0;
            } else {
                cfTypeToUint64(pBi, &builtIn);
            }
            if (pBi) CFRelease(pBi);
        }

        if (!isTouchScreen && usagePage != kHIDPage_Digitizer) continue;

        int score = 10;
        if (usagePage == kHIDPage_Digitizer && usage == kHIDUsage_Dig_TouchScreen) score += 20;
        if (isTouchScreen) score += 20;
        if (builtIn) score += 40;
        if (score > bestScore) {
            bestScore = score;
            bestSid = sid;
        }
    }
    CFRelease(svcs);
    return bestSid;
}

static uint64_t queryDigitizerFromIORegistry(void) {
    if (!g_hid.ioServiceMatching || !g_hid.ioServiceGetMatchingServices ||
        !g_hid.ioIteratorNext || !g_hid.ioObjectRelease || !g_hid.ioRegEntryGetID) {
        return 0;
    }

    const char *classes[] = {
        "IOHIDEventService",
        "IOHIDInterface",
        "AppleMultitouchN1SPI",
        "AppleMultitouchSPI",
        "AppleMultitouchDevice"
    };
    uint64_t bestSid = 0;
    int bestScore = 0;

    for (size_t cIdx = 0; cIdx < sizeof(classes) / sizeof(classes[0]); ++cIdx) {
        CFMutableDictionaryRef match = g_hid.ioServiceMatching(classes[cIdx]);
        if (!match) continue;
        uint32_t iter = 0;
        if (g_hid.ioServiceGetMatchingServices(0 /*kIOMasterPortDefault*/, match, &iter) != 0) {
            continue;
        }
        const bool isHidLayer = (cIdx <= 1);
        uint32_t obj = 0;
        while ((obj = g_hid.ioIteratorNext(iter)) != 0) {
            uint64_t sid = 0;
            if (g_hid.ioRegEntryGetID(obj, &sid) == 0 && isValidHardwareDigitizerSenderID(sid)) {
                int score = isHidLayer ? 15 : 5;
                bool matchedDigitizer = !isHidLayer;
                if (g_hid.ioRegEntryCreateProp) {
                    CFTypeRef pUp = g_hid.ioRegEntryCreateProp(obj, CFSTR("PrimaryUsagePage"), kCFAllocatorDefault, 0);
                    uint64_t up = 0;
                    if (cfTypeToUint64(pUp, &up) && up == kHIDPage_Digitizer) {
                        matchedDigitizer = true;
                        score += 20;
                    }
                    if (pUp) CFRelease(pUp);

                    CFTypeRef pU = g_hid.ioRegEntryCreateProp(obj, CFSTR("PrimaryUsage"), kCFAllocatorDefault, 0);
                    uint64_t u = 0;
                    if (cfTypeToUint64(pU, &u) && u == kHIDUsage_Dig_TouchScreen) {
                        score += 20;
                    }
                    if (pU) CFRelease(pU);

                    CFTypeRef pBi = g_hid.ioRegEntryCreateProp(obj, CFSTR("Built-In"), kCFAllocatorDefault, 0);
                    if (pBi) {
                        if (CFGetTypeID(pBi) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)pBi)) {
                            score += 40;
                        }
                        CFRelease(pBi);
                    }
                }
                if (matchedDigitizer && score > bestScore) {
                    bestScore = score;
                    bestSid = sid;
                }
            }
            g_hid.ioObjectRelease(obj);
        }
        g_hid.ioObjectRelease(iter);
        if (bestScore >= 70) break;
    }
    return bestSid;
}

static uint64_t refreshLiveDigitizerSenderID(IOHIDEventSystemClientRef preferredClient) {
    uint64_t sid = queryDigitizerFromHidClient(preferredClient);
    if (sid == 0 && g_monitorClient && g_monitorClient != preferredClient) {
        sid = queryDigitizerFromHidClient(g_monitorClient);
    }
    if (sid == 0 && g_dispatchClient && g_dispatchClient != preferredClient) {
        sid = queryDigitizerFromHidClient(g_dispatchClient);
    }
    if (sid == 0) {
        sid = queryDigitizerFromIORegistry();
    }
    if (isValidHardwareDigitizerSenderID(sid)) {
        const uint64_t prev = g_senderID.exchange(sid);
        const bool wasReal = g_hasRealSenderID.exchange(true);
        if (!wasReal || prev != sid) {
            NSLog(@"[iFarmHID] Discovered live hardware digitizer senderID: 0x%llX (prev 0x%llX)",
                  (unsigned long long)sid, (unsigned long long)prev);
        }
    }
    return sid;
}

static id ifarmGetSpringBoardServer(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework/AccessibilityUtilities", RTLD_LAZY);
    });
    Class cls = NSClassFromString(@"AXSpringBoardServer");
    if (!cls) return nil;
    SEL selServer = NSSelectorFromString(@"server");
    if ([cls respondsToSelector:selServer]) {
        return ((id (*)(id, SEL))objc_msgSend)((id)cls, selServer);
    }
    SEL selShared = NSSelectorFromString(@"sharedInstance");
    if ([cls respondsToSelector:selShared]) {
        return ((id (*)(id, SEL))objc_msgSend)((id)cls, selShared);
    }
    return nil;
}

static int ifarmQueryOrSetOrientationLock(int mode /* 0=unlock, 1=lock, 2=query */) {
    id srv = ifarmGetSpringBoardServer();
    if (!srv) return -1;
    SEL selIs = NSSelectorFromString(@"isOrientationLocked");
    SEL selSet = NSSelectorFromString(@"setOrientationLocked:");
    if (![srv respondsToSelector:selIs]) return -1;

    if (mode == 2) {
        BOOL cur = ((BOOL (*)(id, SEL))objc_msgSend)(srv, selIs);
        return cur ? 1 : 0;
    }
    if (![srv respondsToSelector:selSet]) return -1;
    BOOL want = (mode == 1);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(srv, selSet, want);
    usleep(35000);
    BOOL after = ((BOOL (*)(id, SEL))objc_msgSend)(srv, selIs);
    if (after != want) {
        NSLog(@"[iFarmHID] AXSpringBoardServer setOrientationLocked:%d denied (after=%d)", (int)want, (int)after);
        return -2;
    }
    return after ? 1 : 0;
}

static void hidMonitorCallback(void *target, void *refcon, IOHIDServiceRef service, IOHIDEventRef event) {
    (void)target;
    (void)refcon;
    (void)service;
    if (!event || !g_hid.getType || !g_hid.getSenderID) return;
    if (g_hid.getType(event) != kIOHIDEventTypeDigitizer) return;

    uint64_t sid = g_hid.getSenderID(event);
    if (isValidHardwareDigitizerSenderID(sid)) {
        const uint64_t prev = g_senderID.exchange(sid);
        const bool wasReal = g_hasRealSenderID.exchange(true);
        if (!wasReal || prev != sid) {
            NSLog(@"[iFarmHID] Live touch updated digitizer senderID: 0x%llX (prev 0x%llX)",
                  (unsigned long long)sid, (unsigned long long)prev);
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
    if (g_monitorClient) return;

    if (g_hid.createClientWithType) {
        g_monitorClient = g_hid.createClientWithType(kCFAllocatorDefault, kIOHIDEventSystemClientTypeMonitor, nullptr);
    }
    if (!g_monitorClient && g_hid.createClient) {
        g_monitorClient = g_hid.createClient(kCFAllocatorDefault);
    }
    if (g_monitorClient && g_hid.setMatching) {
        NSDictionary *match = @{ @"PrimaryUsagePage": @(kHIDPage_Digitizer) };
        g_hid.setMatching(g_monitorClient, (__bridge CFDictionaryRef)match);
    }

    // Dò ngay senderID phần cứng đang sống từ IOKit (không cần chạm tay lên màn hình, không dùng cache chết!)
    refreshLiveDigitizerSenderID(g_monitorClient ? g_monitorClient : g_dispatchClient);

    if (!g_monitorClient || !g_hid.scheduleRunLoop || !g_hid.registerCallback) return;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        g_monitorRunLoop = CFRunLoopGetCurrent();
        g_hid.scheduleRunLoop(g_monitorClient, g_monitorRunLoop, kCFRunLoopDefaultMode);
        g_hid.registerCallback(g_monitorClient, hidMonitorCallback, nullptr, nullptr);
        CFRunLoopRun();
    });
}

static void triggerChinaWlanAndLocalNetworkPermissionOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            // 1. Nạp CoreTelephony động và đọc CTCellularData.restrictedState để iOS mã Trung Quốc (CH/A)
            //    đăng ký app vào chính sách "Ứng dụng dùng WLAN & di động" ngay cả khi mạng LAN không có Internet.
            @try {
                dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_LAZY);
                Class ctCls = NSClassFromString(@"CTCellularData");
                if (ctCls) {
                    static id sCellularData = nil;
                    sCellularData = [[ctCls alloc] init];
                    SEL selState = NSSelectorFromString(@"restrictedState");
                    if (sCellularData && [sCellularData respondsToSelector:selState]) {
                        NSUInteger st = ((NSUInteger (*)(id, SEL))objc_msgSend)(sCellularData, selState);
                        NSLog(@"[iFarmHID] CTCellularData restrictedState=%lu", (unsigned long)st);
                    }
                }
            } @catch (NSException *ex) {
                (void)ex;
            }

            // 2. Dùng defaultSessionConfiguration (không dùng ephemeral) kết nối thẳng tới IP trực tiếp
            //    (không cần DNS/Internet trên mạng Wi-Fi nội bộ) + captive.apple.com để kích hoạt quyền WLAN & Local Network.
            @try {
                NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
                cfg.timeoutIntervalForRequest = 3.0;
                cfg.timeoutIntervalForResource = 4.0;
                cfg.allowsCellularAccess = YES;
                if (@available(iOS 13.0, *)) {
                    cfg.allowsConstrainedNetworkAccess = YES;
                    cfg.allowsExpensiveNetworkAccess = YES;
                }
                NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
                NSArray<NSString *> *probeUrls = @[
                    @"http://223.5.5.5/",
                    @"http://192.168.4.1/",
                    @"http://192.168.5.1/",
                    @"http://captive.apple.com/hotspot-detect.html"
                ];
                for (NSString *urlStr in probeUrls) {
                    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
                    req.HTTPMethod = @"HEAD";
                    req.cachePolicy = NSURLRequestReloadIgnoringLocalAndRemoteCacheData;
                    NSURLSessionDataTask *task = [sess dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                        (void)data; (void)resp; (void)err;
                    }];
                    [task resume];
                }
                [sess finishTasksAndInvalidate];
            } @catch (NSException *ex) {
                (void)ex;
            }

            // 3. Gửi 1 gói UDP mDNS nhỏ (224.0.0.251:5353) để kích hoạt quyền "Mạng cục bộ" (Local Network) trên iOS 14/15+.
            int ufd = socket(AF_INET, SOCK_DGRAM, 0);
            if (ufd >= 0) {
                struct sockaddr_in maddr;
                memset(&maddr, 0, sizeof(maddr));
                maddr.sin_family = AF_INET;
                maddr.sin_port = htons(5353);
                maddr.sin_addr.s_addr = htonl(0xE00000FB); // 224.0.0.251
                const uint8_t probeByte = 0;
                sendto(ufd, &probeByte, 1, 0, (struct sockaddr *)&maddr, sizeof(maddr));
                close(ufd);
            }
        });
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
        if (g_hid.createClient) {
            g_dispatchClient = g_hid.createClient(kCFAllocatorDefault);
        } else if (g_hid.createClientWithType) {
            g_dispatchClient = g_hid.createClientWithType(kCFAllocatorDefault, 3, nullptr);
        }
    }
    if (!g_dispatchClient) {
        self.statusText = @"Lỗi: Thiếu quyền HID (cần cài qua TrollStore)";
        NSLog(@"[iFarmHID] IOHIDEventSystemClientCreate returned NULL");
        return NO;
    }

    [self refreshScreenMetrics];
    [self startSenderIdMonitor];
    triggerChinaWlanAndLocalNetworkPermissionOnce();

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
    refreshLiveDigitizerSenderID(g_dispatchClient);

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

    if (taskId == 30) {
        // TASK_ORIENTATION_LOCK: 300=unlock, 301=lock, 302=query
        int mode = (payloadLen >= 1) ? (payload[0] - '0') : 2;
        if (mode < 0 || mode > 2) return "1;;INVALID_ARG\r\n";
        int res = ifarmQueryOrSetOrientationLock(mode);
        if (res < 0) {
            return (res == -2) ? "1;;DENIED\r\n" : "1;;UNSUPPORTED\r\n";
        }
        char resp[32];
        snprintf(resp, sizeof(resp), "0;;%d\r\n", res);
        return std::string(resp);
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
        if (sid == 0 || !g_hasRealSenderID.load()) {
            const uint64_t nowNs = mach_absolute_time();
            const uint64_t prevNs = g_lastDiscoverNs.load();
            // Rate-limit re-discovery tối đa ~1 lần/2s nếu lúc khởi động chưa tìm thấy digitizer
            if (prevNs == 0 || (nowNs - prevNs) > 48000000ULL) {
                g_lastDiscoverNs.store(nowNs);
                refreshLiveDigitizerSenderID(g_dispatchClient);
                sid = g_senderID.load();
            }
        }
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
