# خريطة AppFlowy External AI
المصدر C:\Users\windows10\AppFlowy-AI-0153 على external-ai. الأصل fe132f35d1b3456de09032b6ed925ece7b0d678c. نسخة التشغيل E:\Programs\AppFlowy\AppFlowy مستقلة. لا تستبدلها قبل اختبار نسخة معزولة.
## سجل 2026-12-20 — Codex + agy
- فشل العزل حتى بعد تغيير cwd. سجل sandbox.2026-12-20.log يثبت رفض WRITE_DAC على مجلد التثبيت. نجح PowerShell بموافقة محددة. افتح مشروع السورس وحده واختبر Get-Location وgit status بدون تصعيد قبل إعلان الإصلاح.
- Jev ASK ثم موافقة المالك للمراجعة والتوثيق والتجربة. ALLOW لاستبعاد المخرجات ونقطة الرجوع. Graphify extract exit 0، 25540 عقدة و50196 علاقة. استعلام ExternalAIController OpenCodeAgentSdkBridge أعاد 106 عناصر. لم تتغير مصادر التطبيق.
- Git reverse apply --check للـPatch وdiff --check نجحا. نسخة 0.15.3 مستجيبة، app.so أقدم من التعديل وhelper غائب. Node mocks 12/12 exit 0. لا توجد نتيجة Flutter أو SDK حقيقي.
- afreview20 خرج 1 بعد 1200 ثانية. final.txt محفوظ 19:49:52 قبل الإغلاق 19:54:05، لا result.json، فشل إنهاء الشجرة 128. راجع %USERPROFILE%\.codex\codex-background\runs\afreview20. لم تظهر عملية agy لاحقاً. relay.mjs يحسب hash-object لكل ملف ظاهر. 1717 ملف Graphify، 12 في 8.47 ثانية. عامل تأخير مرجح، السبب الحصري غير مثبت.
- استبعاد /graphify-out/ من Git خفض ملفات الرسم الظاهرة للصفر. رفضت الواجهة --timeout ضمن relayArgs قبل الإطلاق. نجح afcheck21 على مقتطف واحد بلا أوامر خلال 55 ثانية، exit 0 وreadOnlyViolation=false. gemini-4-neon-high high --read-only --print-timeout 2m وrelayTimeoutSeconds=240. لا تعمم الوقت على بناء كامل. عند انقطاع الانتظار أعد delegate_wait بنفس المعرف، لا تعاود تشغيل مهمة مغلقة.
## نطاق الكود والأدلة
- frontend/appflowy_flutter/lib/workspace/presentation/settings/pages/setting_ai_view/ يضيف ExternalAISetting في settings_ai_view.dart:38 وlocal_settings_ai_view.dart:31 فقط. لا ربط بالمحرر. docs/windows-external-ai.md:71.
- tools/external_ai_opencode_helper/opencode_agent_helper.mjs:249-265 يفحص تحميل SDK قبل إنشاء العميل. workflow ينسخ mjs فقط. لا ملفات pb.dart أو freezed.dart متتبعة. فشل CI غير مثبت حتى تشغيله.
## ترتيب التنفيذ ومعايير القبول
1. Codex يختبر طرفية مشروع السورس ويفحص نظافة Git والرسم. agy يراجع توليد ملفات Flutter ومتطلبات Windows في مهمة منفصلة. Codex يثبت نجاح analyze وDart tests على checkout نظيف.
2. agy يفصل فحص المكتبة عن الاتصال، ثم يثبت اعتماد SDK والتغليف بمهمة مستقلة. Codex يختبر غياب المكتبة وفشل إنشاء الجلسة والإلغاء وتنظيف العمليات دون fallback.
3. agy يعالج تنقيح الأخطاء ومسارات HTTPS وSSE بمهام صغيرة. Codex يختبر Dart مباشرة مع خادم محاكاة ومفتاح وهمي، إلغاء و429 وتحويلات ومقاطع UTF-8.
4. agy يربط خدمة مشتركة في نطاق مساحة العمل ثم Ask AI ثم Writer كل على حدة. Codex يتحقق من التفعيل الصريح وعدم تسريب بيانات بين المساحات وبقاء Ollama وCloud عند التعطيل.
5. Codex يراجع كل فرق ويصحح ويشغل node --test tools/external_ai_opencode_helper/test/external_ai.test.mjs وFlutter واختبار Windows مع بيانات معزولة. اعتماد اختبار حي محدود والتثبيت منفصلان. احفظ بصمة البناء والنسخة الاحتياطية قبل التبديل.
- Sparse checkout أخفى .gitignore. اكتشف diff فقدان قواعد النسخة الأولى قبل الحفظ. استعيدت 44 سطراً وطوبقت بالترتيب مع HEAD وأضيف استبعاد الرسم فقط. لا تعتمد على غياب ملف من القرص لإثبات غيابه في Git.
