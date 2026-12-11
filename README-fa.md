# SIMBridge iOS — اپ نیتیو مستقیم (v2.0) + بیلد IPA بدون مک و بدون هزینه

## تغییر بزرگ v2.0 — «وب‌اپ پاک شد؛ دو اپ مستقیم به هم وصل‌اند»

از این نسخه **هیچ صفحه‌ی وبی در اپ آیفون نیست** (همان WKWebView تمام‌صفحه‌ی v1.x کامل حذف شد):

- **تمام UI نیتیو SwiftUI است**: پیام‌ها (چت + حباب‌های iOS)، Recents، Keypad iOS، Contacts، Settings — همه به سبک اپ بومی آیفون
- **اتصال مستقیم اپ ↔ اپ**: خودِ اپ کلاینت WebSocket است (`Bridge.swift`) — `ws://127.0.0.1:8443/ws` از روی تانل اثبات‌شده (Discovery + Tunnel دست‌نخورده ماند) به BridgeServer اندروید وصل می‌شود؛ پروتکل همان پروتکل 3.87 است (bootstrap/sms.in/call.*/contacts/OTP/DTMF/dev.ring…)
- **CallKit حالا از رویدادهای Bridge تغذیه می‌شود** — نه از اسکریپت تزریقی داخل صفحه
- **صدای تماس (فاز ۱ هیبرید)**: یک WKWebView نامرئی ۱×۱ پیکسل + `AudioEngine.html` داخل باندل، همان موتور صدای اثبات‌شده‌ی وب را اجرا می‌کند (PCM16@16k، jitter buffer، downsample×3). فاز ۲ بعداً AVAudioEngine خالص جایگزین می‌شود
- **همه‌ی قابلیت‌های 3.87 داخل اپ نیتیو**: چیپ کد بانکی OTP (لمس=کپی، ۱۲۰ ثانیه)، پد DTMF داخل صفحه تماس، Ring/Buzz اندروید، چیپ‌های Mobile data/Hotspot/SIM
- **Keepalive و صفحه‌های وضعیت اتصال (welcome/discovering/connecting/failed) عیناً همان‌های میدان-تأیید v1.x باقی‌اند**

### فایل‌های Swift (برای آپلود در ریپو)
- `Sources/App.swift` — هسته‌ی اتصال + swap به SwiftUI (بازنویسی کامل)
- `Sources/Bridge.swift` — کلاینت WS مستقیم + کل پروتکل (جدید)
- `Sources/Models.swift` — مدل‌های وایر (جدید)
- `Sources/Views.swift` — همه‌ی صفحه‌های SwiftUI (جدید)
- `Sources/AudioEngine.swift` + `Resources/AudioEngine.html` — موتور صدای فاز ۱ (جدید)
- `Sources/CallCenter.swift` — CallKit بریج‌محور (بازنویسی)
- `Sources/Discovery.swift`, `Sources/Tunnel.swift` — **بدون تغییر** (میدان-تأیید)

---

## مطالب زیر عیناً از v1.x معتبر است

این پروژه اپ بومی iOS است که SIMBridge را روی آیفون می‌آورد، با سه چیز که PWA هیچ‌وقت نداشت:

- **CallKit**: زنگ واقعی iOS با صفحه‌ی تماس بومی، حتی روی لاک‌اسکرین، دکمه‌های Answer/Decline بومی، رینگ‌تون دوتُنی کلاسیک روی **ولوم رینگ** (نه media)
- **Keepalive با background audio**: سوکت به اندروید ساعت‌ها زنده می‌ماند بدون APNs و بدون سرور اپل — پوش وب لازم نیست
- **تانل محلی TLS**: گواهی self-signed اندروید دیگر مشکل‌ساز نیست؛ اپ داخل خودش `127.0.0.1:8443` را به `simbridge.local:8443` پل می‌زند و صفحه خودش `ws://` را انتخاب می‌کند

UI تک‌منبع می‌ماند: هر تغییری در `iphone.html` اندروید، بلافاصله داخل اپ آیفون هم هست — فقط تغییرات بومی (CallKit و…) IPA جدید می‌خواهد.

---

## گام ۱ — ساخت ریپو و آپلود فایل‌ها (با وب، بدون git)

1. با VPN وارد **github.com** شو → **New repository**
2. نام: `simbridge-ios` — Visibility: **Public** (رایگان بودن رانر مک فقط برای ریپوی عمومی است) → **Create repository**
3. در صفحه‌ی ریپو: **Add file → Upload files** → کل محتویات پوشه‌ی `iosapp` را drag&drop کن:
   - `project.yml`
   - پوشه‌ی `Sources/` (سه فایل Swift)
   - پوشه‌ی `Resources/` (دو فایل wav)
4. فایل workflow را جدا بساز (آپلود پوشه‌های مخفی گاهی اذیت می‌کند): **Add file → Create new file** → در فیلد نام دقیقاً بنویس:
   ```
   .github/workflows/ios-build.yml
   ```
   (بعد از تایپ `/` گیت‌هاب خودش پوشه می‌سازد) → محتوای فایل `ios-build.yml` را paste کن
5. پایین صفحه: **Commit changes** — همان لحظه بیلد شروع می‌شود (یا از تب **Actions → iOS unsigned build → Run workflow** دستی اجرا کن)

## گام ۲ — دانلود IPA

1. تب **Actions** → روی آخرین run کلیک کن
2. اگر سبز شد: پایین صفحه در بخش **Artifacts** فایل **SIMBridge-iOS-unsigned-ipa** را دانلود کن → آن را به گوشی بفرست (Files / iCloud Drive / AirDrop)
3. اگر **قرمز** شد: روی run کلیک کن → مرحله‌ی fail شده → لاگش را کپی و برای من بفرست تا تعمیر کنم (بیلد اول معمولاً یک دور تعمیر کوچک می‌خواهد)

## گام ۳ — نصب SideStore روی iOS 27.2.1 (بدون کامپیوتر، مسیر siboot)

> فقط از منابع رسمی: `sideinstaller.net` و ریپوی `FrizzleM/SideInstaller`. کپی‌ها می‌توانند اپل‌آیدی را بدزدند.

1. با **اکانت اصلی** خودت از اپ‌استور دو اپ رایگان را نصب کن: **a-Shell mini** و **LocalDevVPN**
2. **Developer Mode** را روشن کن: Settings › Privacy & Security › Developer Mode → ری‌استارت
3. **LocalDevVPN** را باز کن → Connect (وقتی می‌پرسد Allow را بزن) — این VPN فقط یک لوپ محلی است و باتری نمی‌سوزاند
4. **a-Shell mini** را باز کن و طبق صفحه‌ی رسمی sideinstaller.net دستور `siboot` را اجرا کن → اپ **SideInstaller** نصب می‌شود
5. اولین اجرا: جفت‌سازی روی خود گوشی (کد ۶ رقمی + پسورد) — طبق راهنمای خود SideInstaller
6. در SideInstaller با **اکانت امضای جدیدت** لاگین کن → **Install SideStore** (یا SideStore + LiveContainer اگر جا کم آمدی)
7. اکانت را Trust کن: Settings › General › VPN & Device Management → Trust
8. SideStore را باز کن، با همان اکانت لاگین کن، و در My Apps روی شمارنده‌ی **7 DAYS** تپ کن تا اولین تمدید انجام شود

## گام ۴ — امضا و نصب SIMBridge

1. LocalDevVPN باید **وصل** باشد
2. SideStore → **My Apps** → دکمه‌ی **+** → فایل `SIMBridge-iOS-unsigned.ipa` را از Files انتخاب کن → صبر کن تا امضا و نصب شود
3. اگر پرسید revoke/new certificate → **Refresh Now / Yes**

## گام ۵ — استفاده از اپ SIMBridge

1. اپ را باز کن → کادر pairing: **آدرس QR یا فقط توکن** را بده (مثل `https://simbridge.local:8443/?t=GKF5RFRZ`) → Save & Connect
2. آیفون باید به **هات‌اسپات اندروید** وصل باشد (همان توپولوژی twinimy)
3. تماس ورودی → صفحه‌ی تماس بومی iOS + رینگ بلند روی ولوم رینگ → Answer/Decline بومی؛ Answer → همان جواب‌دادن صفحه‌ی خودمان
4. هر وقت خواستی تنظیم اتصال را عوض کنی: **گوشی را تکان بده (Shake)** → کادر تنظیمات
5. در تماس، ولوم **Voice Call** را max نگه دار (قانون همیشگی ما)

## قانون ۷ روز و تمدید

- امضای رایگان ۷ روزه است؛ SideStore با LocalDevVPN وصل + وای‌فای، پس‌زمینه‌ای خودش تمدید می‌کند
- اگر اپی منقضی شد (باز نمی‌شود): SideStore → Refresh All
- بعد از آپدیت بزرگ iOS یا ریست، pairing file تازه می‌خواهد → با SideInstaller دوباره جفت کن

## عیب‌یابی سریع

| مشکل | کار |
|---|---|
| Actions قرمز | لاگ را بفرست؛ معمولاً یک خط تعمیر است |
| «Maximum number of apps reached» | ۳ اپ = سقف اکانت رایگان؛ LiveContainer نصب کن یا یکی را حذف کن |
| خطای pairing در SideStore («no ipsec/IKEv2» یا UDID not found) | SideStore → Pairing File Management → لانگ‌پرس روی Remote Pairing → Set as Preferred → اپ را کامل ببند و باز کن |
| خطای `-80045` موقع لاگین | IP تمیزتر (VPN دیگر)، چند ساعت صبر؛ ریسک شناخته‌شده‌ی کانال لاگین اپل |
| زنگ نیامد | اپ را از مولتی‌تسکینگ نکش (بکشیدی تا باز شدن دستی زنگ نمی‌آید — keepalive فقط وقتی process زنده است کار می‌کند)؛ LocalDevVPN ربطی به زنگ ندارد، فقط برای تمدید است |
| صدا در تماس قطع/تغییر مسیر | اولین مورد تست میدانی ماست — بگو تا AudioSession را tune کنم |

## محدودیت‌های شناخته‌شده‌ی نسخه ۱

- Answer از لاک‌اسکرین → صدای تماس از مسیر وب (WebAudio داخل صفحه) جاری می‌شود؛ اگر CallKit جلسه‌ی صوتی را قاپید و صدا قطع شد، این همان باگ نسخه‌ی ۲ است که با tune کردن AudioSession حلش می‌کنیم — گزارش میدانی بده
- Wake از kill کامل اپ ممکن نیست (بدون APNs) — PWA فعلی با پوش وبش به‌عنوان پشتیبان سر جایش می‌ماند
- زنگ CallKit فقط وقتی صفحه زنده است و `armRing` اجرا می‌شود

## نسخه ۱.۱ — مدل کانکشن به سبک twinimy

- **اسکن QR با دوربین (یک‌بار برای همیشه):** از منوی ⚙ یا صفحه‌ی خوش‌آمد → Scan QR code → کدی که اپ اندروید نشان می‌دهد را بگیر. تایپ دستی همچنان به‌عنوان راه دوم هست.
- **کشف خودکار (mDNS):** اپ در هر باز شدن سرویس `simbridge._https._tcp` را روی شبکه پیدا می‌کند و به IP فعلی اندروید وصل می‌شود — دیگر مهم نیست IP گوشی عوض شده باشد. اگر mDNS جواب نداد، خودکار به `simbridge.local` یا IP ذخیره‌شده برمی‌گردد.
- **دیگر هیچ‌وقت صفحه‌ی سیاه نداریم:** هر حالت یک صفحه‌ی واقعی دارد — Looking for the Android phone… / Connecting… / Loading… / Can't reach the Android phone (با دلیل دقیق خطا + دکمه‌های Try again / Scan QR / Enter token).
- **دکمه‌ی ⚙ همیشه شناور:** بالای همه‌ی صفحه‌ها (حتی روی خطا) + تکان دادن گوشی هم کار می‌کند. منو: Scan QR / Connection settings / Connection log / Forget this phone.
- **Connection log:** همه‌ی قدم‌های اتصال با ساعت و دلیل هر شکست — قابل اشتراک‌گذاری (برای گزارش میدانی عالی است).
- **راهنمای مجوز Local Network:** اگر iOS اپ را از شبکه‌ی محلی محروم کرده باشد، کارت راهنما با مسیر دقیق Settings نشان داده می‌شود.
- **Forget:** پاک کردن توکن/جفت‌سازی مثل twinimy → برگشت به صفحه‌ی خوش‌آمد.

فایل‌های تغییرکرده: `Sources/App.swift`، `Sources/Tunnel.swift`، `Sources/Discovery.swift` (جدید)، `project.yml` (مجوز دوربین + NSBonjourServices + نسخه).
