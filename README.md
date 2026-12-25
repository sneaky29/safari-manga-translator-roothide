# SafariMangaTranslator (RootHide `arm64e` & Rootless)

Tweak `.deb` dành cho **iPad / iPhone đã Jailbreak (iPadOS / iOS 15.0 – 16.x+)** — thiết kế tối ưu cho **iPad Pro 2020 (A12Z) iOS 16.0 Jailbreak RootHide**, giúp **dịch truyện tranh (Manhwa Hàn, Manga Nhật, Manhua Trung, Comic Anh) sang Tiếng Việt trực tiếp trên trình duyệt Safari**.

### 🚀 Nguồn Sileo cập nhật Online tự động (1 chạm)
- **Trang thêm nguồn 1 chạm trên iPad:** [https://sneaky29.github.io/safari-manga-translator-roothide/](https://sneaky29.github.io/safari-manga-translator-roothide/)
- **URL nguồn APT Sileo / Zebra:** `https://sneaky29.github.io/safari-manga-translator-roothide/`
- Chỉ cần thêm nguồn 1 lần duy nhất — mỗi khi nâng cấp tính năng mới trên repo, mở **Sileo** sẽ tự báo bản cập nhật mới (**Upgrade**) ngay!

---

## ✨ Tính năng nổi bật

1. **Xóa chữ gốc thông minh (Morphological Harmonic Inpainting bằng C thuần)**
   - Tự nhận diện màu nền bóng thoại trắng, bảng hiệu đen/nâu tối hoặc nền chuyển sắc để xóa sạch chữ gốc mà **không làm lẹm viền bóng thoại** và không để lại ô chữ nhật thô.
   - Tự đảo màu chữ + viền chữ (`Chữ trắng viền đen` trên bảng tối, `Chữ đen viền trắng` trong bóng thoại sáng).
2. **Font truyện tranh Tiếng Việt nhúng trực tiếp trong bộ nhớ (`Mali-Bold`)**
   - Hiển thị đầy đủ 100% dấu Tiếng Việt (`Ấ, Ệ, Ữ, Ổ...`), không bị lỗi rớt font về Arial/Helvetica, không cần chép file font ra ngoài nên **không bao giờ xung đột Sandbox của Safari trên RootHide**.
3. **2 chế độ đọc mượt trên Safari**
   - **⚡ Vừa lướt vừa dịch (Real-time Scroll)**: Tự động dịch trước các trang truyện nằm dưới màn hình `~2200px` trong lúc bạn đang đọc ở trên — lướt tới đâu có Tiếng Việt sẵn tới đó. Nhấn giữ nút tròn màu cam `0.5 giây` để bật/tắt nhanh!
   - **📥 Dịch sẵn cả chap (Batch Pre-translate)**: Tự mở khóa toàn bộ ảnh lazy-load của chap hiện tại, hiện thanh tiến trình ở đáy màn hình (`⏳ Đang dịch sẵn: 12/40 ảnh...` → `✅ Đã dịch xong — Đọc tiếp`), dịch xong lưu vào bộ nhớ đệm để đọc liền mạch từ đầu tới cuối.
   - **👁️ Chuyển đổi Ảnh gốc ↔ Ảnh đã dịch tức thì (0ms)**.
4. **Vượt mọi chặn CORS / Hotlink / Cloudflare**
   - Tải ảnh trực tiếp từ tầng Native Objective-C bên trong `MobileSafari` kèm Cookie (`cf_clearance`) và `Referer` của tab đang mở; hỗ trợ cả ảnh `.webp`, `blob:`, `<canvas>` và tự cắt lát (tiling) các dải ảnh Webtoon dài (`720x8000px`) để OCR không bị mờ chữ.
5. **3 Chế độ Nhận diện & Dịch thuật linh hoạt**
   - **⚡ Hybrid (Khuyên dùng)**: Chip Neural Engine A12Z (`Apple Vision iOS 16`) lấy tọa độ khung chữ siêu tốc (~80ms) + **Gemini Flash AI** dịch hội thoại truyện tranh tự nhiên, đúng xưng hô ngữ cảnh.
   - **👁️ Gemini Vision 100%**: Gửi ảnh cho Gemini Multimodal định vị bóng thoại + dịch (chuyên trị **Manga Nhật chữ dọc** và chữ cách điệu).
   - **🆓 Miễn phí 100% không cần API Key**: Dùng ngay sau khi cài `.deb` (`Apple Vision OCR` + `Google Dịch`), không cần đăng ký key.

---

## 📲 Hướng dẫn cài đặt trên iPad Pro 2020 (iOS 16.0 RootHide)

1. Vào mục **Releases** (hoặc **Actions → Artifacts**) của kho chứa này trên Safari iPad, tải file:
   - **`com.sneaky29.safarimangatranslator_1.0.0_roothide_iphoneos-arm64e.deb`**
2. Nhấn **Chia sẻ (Share) → Mở bằng Sileo (hoặc Zebra)** → nhấn **Get / Queue → Confirm** để cài đặt.
3. **Lưu ý quan trọng tùy công cụ RootHide bạn đang dùng:**
   - Nếu dùng **Dopamine-roothide**: Chỉ cần vuốt đóng hoàn toàn app **Safari** rồi mở lại (hoặc nhấn *Restart SpringBoard*). Nếu bạn có cài **Choicy**, hãy chắc chắn không tắt Tweak Injection của Safari.
   - Nếu dùng **RootHide Bootstrap (+ Serotonin)**: Mở app **Bootstrap → App List → tìm `Safari` và gạt BẬT (ON)** để cho phép tiêm tweak vào Safari, sau đó đóng Safari mở lại.
4. Mở bất kỳ trang web đọc truyện nào trên Safari → **Nút tròn màu cam (`文/A`)** sẽ xuất hiện ở góc phải bên dưới màn hình (có thể kéo thả tới vị trí bất kỳ).

---

## 🔑 Cách bật dịch AI tự nhiên bằng Gemini miễn phí (Tùy chọn)

Ngay khi mới cài, Tweak chạy sẵn ở chế độ **🆓 Miễn phí** nên bấm dịch được luôn. Để câu thoại mượt mà chuẩn văn phong nhóm dịch truyện:
1. Vào [Google AI Studio](https://aistudio.google.com/apikey) tạo 1 `API Key` miễn phí.
2. Trên Safari, chạm nút cam → **⚙️ Cài đặt AI & Font chữ**:
   - Chọn nguồn: **⚡ Hybrid: Chip Apple OCR + Gemini AI** (hoặc **👁️ Gemini Vision 100%** nếu đọc Manga Nhật chữ dọc).
   - Dán API Key vào ô → bấm **Test** để kiểm tra → bấm **Lưu cài đặt**.
   - Key được lưu toàn cục trong `MobileSafari`, nên các trang như NewToki đổi tên miền liên tục vẫn giữ nguyên cấu hình!

---

## 🛠️ Tự biên dịch thủ công

```bash
# Với roothide/theos trên macOS (Xcode toolchain):
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```
