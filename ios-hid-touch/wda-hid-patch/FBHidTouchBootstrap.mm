#import "../common/IFarmHidTouchCore.h"
#import <Foundation/Foundation.h>

// Tự động khởi động HID Touch Server cổng 6000 ngay khi WebDriverAgentLib.framework được nạp.
// Nhờ dùng -Wl,-force_load trên libIFarmHidTouch.a, không cần sửa bất kỳ file gốc nào của Appium WDA.
__attribute__((constructor))
static void IFarmWdaHidAutoStart(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uint16_t port = 6000;
        const char *envPort = getenv("IFARM_HID_PORT");
        if (envPort && envPort[0] != '\0') {
            int parsed = atoi(envPort);
            if (parsed >= 1024 && parsed <= 65535) {
                port = (uint16_t)parsed;
            }
        }

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            BOOL ok = [[IFarmHidTouchServer sharedServer] startOnPort:port];
            NSLog(@"[iFarmWDA-HID] Auto-start HID Touch on port %u -> %@", port, ok ? @"OK" : @"FALLBACK_WDA");
        });
    });
}
