#pragma once

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

// Lõi HID Touch 1:1 (60Hz) chuẩn giao thức ZXTouch cổng 6000.
// Dùng dlopen/dlsym IOKit để biên dịch sạch trên mọi phiên bản Xcode SDK mà không cần private headers.
@interface IFarmHidTouchServer : NSObject

+ (instancetype)sharedServer;

@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) uint64_t senderID;
@property (nonatomic, readonly) BOOL hasRealSenderID;
@property (nonatomic, readonly) CGSize nativeScreenSize;
@property (nonatomic, readonly) NSUInteger connectedClients;
@property (nonatomic, readonly) NSUInteger totalEventsDispatched;
@property (nonatomic, readonly, copy) NSString *statusText;

// Khởi động TCP server (mặc định cổng 6000) + tự động lắng nghe SenderID của màn hình cảm ứng
- (BOOL)startOnPort:(uint16_t)port;
- (void)stop;

// Gửi nhanh 1 cú tap tự kiểm tra ở giữa màn hình
- (void)performSelfTestTap;

@end

NS_ASSUME_NONNULL_END
