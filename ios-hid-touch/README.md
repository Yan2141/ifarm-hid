# iFarm iOS HID Touch 1:1 (Cấu trúc ZXTouch IOHIDEvent → WDA & TrollStore)

Thư mục này triển khai **cả 2 cách** mang cảm ứng trực tiếp **1:1 60Hz (`touchDown` / `touchMove` / `touchUp`)** chuẩn `IOHIDEvent` (giao thức ZXTouch cổng `6000`) lên iPhone có **TrollStore** (không cần Jailbreak Dopamine) để hoạt động đồng bộ cùng **`iFarm-Qt`**.

---

## Cấu trúc thư mục

- `common/IFarmHidTouchCore.h`, `common/IFarmHidTouchCore.mm`
  - Lõi `IOHIDEvent` dùng chung cho cả 2 cách.
  - Tự nạp `IOKit` bằng `dlopen`/`dlsym` (biên dịch sạch trên mọi Xcode SDK mà không cần private headers).
  - Lắng nghe cổng TCP `6000` (`TCP_NODELAY`), tương thích 100% với `HidTouchClient` của `iFarm-Qt` và chuẩn ZXTouch (`TASK_PERFORM_TOUCH = 10`, `TASK_GET_DEVICE_INFO = 251`).
  - Tự bắt `senderID` thật của màn hình cảm ứng và lưu cache theo lần khởi động máy.
- **Cách B (Khuyên dùng) — `ifarm-touch-app/` → `iFarmTouch.tipa`**
  - App TrollStore siêu nhẹ (~150 KB), chạy song song với `wda.ipa` hiện tại.
  - Có giao diện hiển thị trạng thái cổng `6000`, `SenderID`, IP Wi-Fi, số client PC, nút Self-Test, và giữ chạy nền ổn định.
  - Build chỉ mất ~15 giây.
- **Cách A — `wda-hid-patch/` → `WDA-HID-TrollStore.tipa` & `WDA-HID-Unsigned.ipa`**
  - Nhúng thẳng `libIFarmHidTouch.a` vào `WebDriverAgentLib.framework` bằng `-Wl,-force_load` (không cần sửa mã nguồn gốc của Appium WDA).
  - Khi WDA khởi động, tự động mở đồng thời cả 3 cổng: `8100` (WDA), `9100` (MJPEG), `6000` (HID 1:1 60Hz).

---

## Cách Build ra file `.tipa`

### Cách 1: Tự động build miễn phí trên GitHub Actions (không cần máy Mac)
1. Tạo 1 repo mới trên GitHub (Private hay Public đều được) và push thư mục `I:\iFarm-Qt` (hoặc chỉ 2 thư mục `ios-hid-touch/` và `.github/`).
2. Vào tab **Actions** → chọn workflow **"Build iOS HID Touch (iFarmTouch + WDA-HID)"** → bấm **Run workflow**.
3. Sau ~1–4 phút, tải 2 gói Artifact về:
   - `iFarmTouch-TrollStore-tipa` → chứa **`iFarmTouch.tipa`** (Cách B)
   - `WDA-HID-TrollStore-packages` → chứa **`WDA-HID-TrollStore.tipa`** (Cách A) và `WDA-HID-Unsigned.ipa`

### Cách 2: Build trực tiếp trên máy Mac (có Xcode + Homebrew)
```bash
brew install ldid

# Cách B — iFarmTouch.tipa (~10 giây)
chmod +x ios-hid-touch/ifarm-touch-app/build-tipa.sh
./ios-hid-touch/ifarm-touch-app/build-tipa.sh

# Cách A — WDA-HID-TrollStore.tipa (~3 phút)
chmod +x ios-hid-touch/wda-hid-patch/build-wda-hid.sh
./ios-hid-touch/wda-hid-patch/build-wda-hid.sh
```
File đầu ra nằm trong `ios-hid-touch/dist/`.

---

## Cách cài lên iPhone có TrollStore & dùng với `iFarm-Qt`

1. Gửi file **`iFarmTouch.tipa`** (Cách B) hoặc **`WDA-HID-TrollStore.tipa`** (Cách A) sang iPhone (có thể dùng ngay tính năng **Truyền file Wi-Fi** trong `iFarm-Qt`!).
2. Mở bằng **TrollStore** → bấm **Install**.
3. **Với Cách B (`iFarmTouch.tipa`)**: mở app `iFarmTouch` 1 lần, chạm nhẹ 1 cái vào màn hình để app bắt `SenderID` thật, rồi bấm Home cho chạy nền. `wda.ipa` vẫn chạy bình thường.
4. **Với Cách A (`WDA-HID-TrollStore.tipa`)**: WDA chạy lên là tự mở luôn cổng `6000` (chạm tay 1 lần sau khi reboot máy để bắt `SenderID` thật).
5. Trên **`iFarm-Qt`**: mở màn hình lớn của iPhone → bấm vào nút **`● WDA`** (hoặc rút cắm lại cáp USB) → nút tự đổi sang **`● HID 1:1`** màu xanh lá! Từ lúc này mọi thao tác kéo giữ trên Cài đặt hay kéo lửng qua lại giữa 3 trang màn hình chính sẽ bám tay 1:1 ở 60Hz.
