#import "../common/IFarmHidTouchCore.h"
#import "../common/IFarmH264Server.h"
#import <Foundation/Foundation.h>
#include <stdlib.h>
#include <string.h>

static int parseEnvInt(const char *name, int fallback, int minVal, int maxVal) {
    const char *v = getenv(name);
    if (!v || v[0] == '\0') return fallback;
    int parsed = atoi(v);
    if (parsed < minVal || parsed > maxVal) return fallback;
    return parsed;
}

// Tự động khởi động cả HID Touch Server (6000) và H.264 Hardware Stream (9101) ngay khi WebDriverAgentLib.framework nạp.
// Nhờ dùng -Wl,-force_load trên libIFarmHidTouch.a, không cần sửa bất kỳ file gốc nào của Appium WDA.
__attribute__((constructor))
static void IFarmWdaHidAutoStart(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *alreadyBootstrapped = getenv("IFARM_WDA_BOOTSTRAPPED");
        if (alreadyBootstrapped && strcmp(alreadyBootstrapped, "1") == 0) {
            return;
        }
        setenv("IFARM_WDA_BOOTSTRAPPED", "1", 1);
        const uint16_t hidPort = (uint16_t)parseEnvInt("IFARM_HID_PORT", 6000, 1024, 65535);
        int h264PortVal = parseEnvInt("IFARM_H264_PORT", 0, 1024, 65535);
        if (h264PortVal == 0) {
            h264PortVal = parseEnvInt("H264_SERVER_PORT", 9101, 1024, 65535);
        }
        const uint16_t h264Port = (uint16_t)h264PortVal;
        const int h264Fps = parseEnvInt("IFARM_H264_FPS", 30, 5, 60);
        const int h264Width = parseEnvInt("IFARM_H264_WIDTH", 720, 256, 1440);
        const int h264Bitrate = parseEnvInt("IFARM_H264_BITRATE", 2200000, 200000, 12000000);
        const char *disableH264 = getenv("IFARM_DISABLE_H264");
        const BOOL startH264 = !(disableH264 && strcmp(disableH264, "1") == 0);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            BOOL hidOk = [[IFarmHidTouchServer sharedServer] startOnPort:hidPort];
            NSLog(@"[iFarmWDA-HID] Auto-start HID Touch on port %u -> %@", hidPort, hidOk ? @"OK" : @"FALLBACK_WDA");
            if (startH264) {
                BOOL h264Ok = [[IFarmH264Server sharedServer] startWithPort:h264Port
                                                                        fps:h264Fps
                                                                   maxWidth:h264Width
                                                                 bitrateBps:h264Bitrate];
                NSLog(@"[iFarmWDA-H264] Auto-start H264 VideoToolbox on port %u -> %@", h264Port, h264Ok ? @"OK" : @"FAILED");
            }
        });
    });
}
