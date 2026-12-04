#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "../common/IFarmHidTouchCore.h"

#include <arpa/inet.h>
#include <ifaddrs.h>

static NSString *localWifiIpAddress(void) {
    NSString *result = @"127.0.0.1";
    struct ifaddrs *interfaces = NULL;
    if (getifaddrs(&interfaces) == 0) {
        for (struct ifaddrs *ifa = interfaces; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            NSString *name = [NSString stringWithUTF8String:ifa->ifa_name];
            if ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"]) {
                char ipBuf[INET_ADDRSTRLEN] = {0};
                struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
                if (inet_ntop(AF_INET, &sin->sin_addr, ipBuf, sizeof(ipBuf))) {
                    result = [NSString stringWithUTF8String:ipBuf];
                    break;
                }
            }
        }
        freeifaddrs(interfaces);
    }
    return result;
}

// Tạo file WAV im lặng 1 giây (8kHz mono 8-bit) trong RAM để giữ nền ổn định cho daemon cổng 6000
static NSData *createSilentWavData(void) {
    const uint32_t sampleRate = 8000;
    const uint32_t numSamples = sampleRate;
    const uint32_t dataSize = numSamples;
    const uint32_t fileSize = 36 + dataSize;

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataSize];
    uint8_t header[44] = {
        'R','I','F','F',
        (uint8_t)(fileSize & 0xFF), (uint8_t)((fileSize >> 8) & 0xFF), (uint8_t)((fileSize >> 16) & 0xFF), (uint8_t)((fileSize >> 24) & 0xFF),
        'W','A','V','E',
        'f','m','t',' ',
        16,0,0,0,
        1,0,        // PCM
        1,0,        // Mono
        (uint8_t)(sampleRate & 0xFF), (uint8_t)((sampleRate >> 8) & 0xFF), 0, 0,
        (uint8_t)(sampleRate & 0xFF), (uint8_t)((sampleRate >> 8) & 0xFF), 0, 0,
        1,0,        // Block align
        8,0,        // Bits per sample
        'd','a','t','a',
        (uint8_t)(dataSize & 0xFF), (uint8_t)((dataSize >> 8) & 0xFF), (uint8_t)((dataSize >> 16) & 0xFF), (uint8_t)((dataSize >> 24) & 0xFF)
    };
    [wav appendBytes:header length:44];
    NSMutableData *silence = [NSMutableData dataWithLength:dataSize];
    memset(silence.mutableBytes, 0x80, dataSize); // 0x80 = silent center for unsigned 8-bit PCM
    [wav appendData:silence];
    return wav;
}

@interface IFarmTouchViewController : UIViewController
@end

@implementation IFarmTouchViewController {
    UILabel *_badgeLabel;
    UILabel *_infoLabel;
    UILabel *_hintLabel;
    NSTimer *_refreshTimer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.95 green:0.96 blue:0.98 alpha:1.0];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor whiteColor];
    card.layer.cornerRadius = 14.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:0.88 alpha:1.0].CGColor;
    [self.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"iFarm HID Touch 1:1";
    title.font = [UIFont boldSystemFontOfSize:22.0];
    title.textColor = [UIColor colorWithRed:0.12 green:0.16 blue:0.23 alpha:1.0];
    title.textAlignment = NSTextAlignmentCenter;
    [card addSubview:title];

    _badgeLabel = [[UILabel alloc] init];
    _badgeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _badgeLabel.font = [UIFont boldSystemFontOfSize:14.0];
    _badgeLabel.textAlignment = NSTextAlignmentCenter;
    _badgeLabel.layer.cornerRadius = 8.0;
    _badgeLabel.clipsToBounds = YES;
    [card addSubview:_badgeLabel];

    _infoLabel = [[UILabel alloc] init];
    _infoLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _infoLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightRegular];
    _infoLabel.textColor = [UIColor colorWithRed:0.20 green:0.25 blue:0.33 alpha:1.0];
    _infoLabel.numberOfLines = 0;
    [card addSubview:_infoLabel];

    _hintLabel = [[UILabel alloc] init];
    _hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _hintLabel.font = [UIFont systemFontOfSize:12.5];
    _hintLabel.textColor = [UIColor colorWithRed:0.39 green:0.45 blue:0.55 alpha:1.0];
    _hintLabel.numberOfLines = 0;
    _hintLabel.text = @"• Chạy song song cùng WDA.\n• Hãy chạm tay 1 lần vào màn hình sau khi khởi động lại máy để tự nhận SenderID cảm ứng thật.\n• Có thể bấm Home để chạy nền; trên iFarm-Qt bấm nút '● WDA' để kết nối HID 1:1.";
    [card addSubview:_hintLabel];

    UIButton *testBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    testBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [testBtn setTitle:@"Kiểm tra chạm HID (Self-Test)" forState:UIControlStateNormal];
    testBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14.0];
    testBtn.backgroundColor = [UIColor colorWithRed:0.13 green:0.50 blue:0.94 alpha:1.0];
    [testBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    testBtn.layer.cornerRadius = 9.0;
    [testBtn addTarget:self action:@selector(onTestTap) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:testBtn];

    [NSLayoutConstraint activateConstraints:@[
        [card.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:20],
        [card.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-20],
        [card.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:22],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [_badgeLabel.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12],
        [_badgeLabel.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [_badgeLabel.widthAnchor constraintGreaterThanOrEqualToConstant:210],
        [_badgeLabel.heightAnchor constraintEqualToConstant:30],

        [_infoLabel.topAnchor constraintEqualToAnchor:_badgeLabel.bottomAnchor constant:18],
        [_infoLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [_infoLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [_hintLabel.topAnchor constraintEqualToAnchor:_infoLabel.bottomAnchor constant:16],
        [_hintLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [_hintLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],

        [testBtn.topAnchor constraintEqualToAnchor:_hintLabel.bottomAnchor constant:20],
        [testBtn.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [testBtn.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [testBtn.heightAnchor constraintEqualToConstant:42],
        [testBtn.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-22]
    ]];

    [self updateStats];
    _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                     target:self
                                                   selector:@selector(updateStats)
                                                   userInfo:nil
                                                    repeats:YES];
}

- (void)onTestTap {
    [[IFarmHidTouchServer sharedServer] performSelfTestTap];
    [self updateStats];
}

- (void)updateStats {
    IFarmHidTouchServer *srv = [IFarmHidTouchServer sharedServer];
    if (srv.running) {
        _badgeLabel.text = @"  ● ĐANG CHẠY CỔNG 6000 (60Hz)  ";
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.91 green:0.97 blue:0.93 alpha:1.0];
        _badgeLabel.textColor = [UIColor colorWithRed:0.09 green:0.63 blue:0.35 alpha:1.0];
    } else {
        _badgeLabel.text = [NSString stringWithFormat:@"  ● %@  ", srv.statusText];
        _badgeLabel.backgroundColor = [UIColor colorWithRed:0.99 green:0.92 blue:0.92 alpha:1.0];
        _badgeLabel.textColor = [UIColor colorWithRed:0.82 green:0.19 blue:0.31 alpha:1.0];
    }

    NSString *sidStr = srv.hasRealSenderID
        ? [NSString stringWithFormat:@"0x%llX (Thật)", (unsigned long long)srv.senderID]
        : @"Chờ chạm tay 1 lần...";

    _infoLabel.text = [NSString stringWithFormat:
        @"Giao thức : ZXTouch TCP (Port %u)\n"
        @"Địa chỉ IP: %@:%u\n"
        @"Màn hình  : %.0f x %.0f px\n"
        @"SenderID  : %@\n"
        @"Client PC : %lu kết nối\n"
        @"Sự kiện   : %lu chạm/kéo",
        srv.port,
        localWifiIpAddress(), srv.port,
        srv.nativeScreenSize.width, srv.nativeScreenSize.height,
        sidStr,
        (unsigned long)srv.connectedClients,
        (unsigned long)srv.totalEventsDispatched];
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) AVAudioPlayer *keepAlivePlayer;
@end

@implementation AppDelegate

- (void)startBackgroundKeepAlive {
    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&err];
    [session setActive:YES error:&err];

    NSData *wav = createSilentWavData();
    self.keepAlivePlayer = [[AVAudioPlayer alloc] initWithData:wav error:&err];
    self.keepAlivePlayer.numberOfLoops = -1;
    self.keepAlivePlayer.volume = 0.0f;
    [self.keepAlivePlayer prepareToPlay];
    [self.keepAlivePlayer play];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;

    [[IFarmHidTouchServer sharedServer] startOnPort:6000];
    [self startBackgroundKeepAlive];

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[IFarmTouchViewController alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
