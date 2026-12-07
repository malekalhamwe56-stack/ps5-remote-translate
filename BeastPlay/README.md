# BeastPlay — النسخة الأولية (MVP)

تطبيق iPhone للـ PS5 Remote Play على نظارة VITURE Beast، مبني على مكتبة [chiaki-ng](https://github.com/streetpea/chiaki-ng) (الـ commit `43728af`)، مع تصحيح ألوان RGB على صورة النظارة.

غير تابع ولا معتمد من Sony أو VITURE. chiaki-ng تطبيق غير رسمي لبروتوكول Remote Play.

## حالة الميزات

| الميزة | الحالة |
|---|---|
| ربط PS5 (عنوان IP + Account ID + رمز) | مكتوبة، لم تُجرّب مع جهاز حقيقي |
| جلب Account ID بتسجيل الدخول داخل التطبيق (طريقة chiaki-ng غير الرسمية، لا تعتمدها Sony؛ لا تُحفظ كلمة المرور ولا الرموز) | مكتوبة، لم تُجرّب |
| حفظ Account ID في Keychain مع زر لمسحه | مكتوب، لم يُترجَم بعد |
| تعديل الألوان وزيادة الحدة وتكبير Catmull-Rom (ليس ذكاءً اصطناعياً) | مكتوب، لم يُجرّب على الآيفون |\n| نمط معايرة للانحراف اللوني (ضبط يدوي، لا قياس آلي) | مكتوب، لم يُجرّب على النظارة |\n| تقرير ما يدعمه الجهاز من تكبير ذكي وتوليد إطارات (لا يشغّلها) | مكتوب، لم يُجرّب |\n| سجل تشخيص محلي لآخر محاولة، يُنسخ ويُمسح من التطبيق | مكتوب، لم يُجرّب على الآيفون |
| إيقاظ الجهاز من وضع الراحة | حزمة الإيقاظ مختبرة محلياً، لم تُجرّب مع جهاز |
| بث فيديو 720p/1080p ‏H.264/HEVC | محلّل الفيديو مختبر، فك الترميز والعرض لم يُجرّبا على iPhone |
| صوت | مخزن الصوت مختبر، التشغيل لم يُجرّب |
| يد تحكم (DualSense وغيرها) | مكتوبة، لم تُجرّب |
| عرض على النظارة + تصحيح RGB | الشيدر من BeastCAPoC، لم يُجرّب على النظارة |
| الترجمة، 2D→3D، التكبير الذكي، ملفات الألعاب | غير منفذة بعد |
| توليد إطارات 60 ← 120 بنموذج Apple (VTLowLatencyFrameInterpolation) | تجريبي، مطفي افتراضياً، لم يُجرَّب على الجهاز |
| اختيار معدل البت: تلقائي أو 30 أو 50 Mbps | لم يُجرَّب مع PS5 |
| معالجة 4K بمكبّر MetalFX ثم تصغير للشاشة (ليست دقة 4K معروضة) | تجريبي، مطفي افتراضياً، لم يُجرَّب |
| اللعب عبر الإنترنت (خارج البيت)، HDR، المايك، اهتزاز اليد، أزرار على الشاشة | غير منفذة بعد |

## التشغيل بدون كمبيوتر

البناء يتم على GitHub Actions (‏`xcode-27`)، والتثبيت عبر TestFlight.

1. **App Store Connect** ← Apps ← ‏+ ← New App. اختر Bundle ID فريداً (سجّله أولاً من developer.apple.com ← Identifiers).
2. **App Store Connect** ← Users and Access ← Integrations ← App Store Connect API: أنشئ مفتاحاً بصلاحية Admin ونزّل ملف `.p8` (ينزل مرة واحدة).
3. في هذا المستودع: Settings ← Secrets and variables ← Actions، وأضف:
   - `ASC_KEY_P8`: محتوى ملف ‎.p8 كاملاً، أو ترميز Base64 للملف (من تطبيق Shortcuts: ‏Select File ثم Base64 Encode ثم Copy to Clipboard)
   - `ASC_KEY_ID`
   - `ASC_ISSUER_ID`
   - `APPLE_TEAM_ID`
   - `BUNDLE_ID`
4. تبويب Actions ← آخر تشغيل ← **Re-run all jobs**.
5. بعد انتهاء المعالجة في TestFlight، أجب عن سؤال التشفير (Export Compliance) — التطبيق يستخدم تشفير OpenSSL — ثم ثبّت من تطبيق TestFlight.

لا ترسل مفتاح `.p8` في أي محادثة؛ ضعه في Secrets فقط.

## أول تجربة

1. iPhone وPS5 على نفس الشبكة.
2. على PS5: Settings ← System ← Remote Play، فعّله، ثم Link Device.
3. في التطبيق: عنوان IP للـ PS5، والـ Account ID، ورمز الربط.
4. وصّل يد تحكم بالـ iPhone، ثم النظارة بمنفذ USB-C، واضغط «اتصل».

## الرخصة

AGPL v3 مع استثناء OpenSSL (ملف `LICENSE`). إذا وزّعت التطبيق على غيرك (حتى عبر TestFlight) يجب أن توفر لهم الكود المصدري. توافق هذه الرخصة مع شروط App Store العامة مسألة قانونية يجب حسمها قبل أي نشر عام.

## البناء والاختبار

```sh
scripts/build-ios.sh                       # على macOS: كل المكتبات الأصلية
xcodegen generate                          # ثم افتح BeastPlay.xcodeproj
Core/tests/run.sh /path/to/chiaki-ng       # على Linux: اختبارات النواة
```

`App/Shaders/ChromaShader.metal` منسوخ دون تعديل من مشروع BeastCAPoC.
