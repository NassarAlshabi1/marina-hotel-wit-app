# إعداد Firebase لمارينا

## الحالة الحالية

- مشروع Firebase القائم: `aden-flutter`.
- Kotlin Android (`com.a.a`) وDart Android (`com.marina.marina`) لديهما
  `google-services.json` وملحق Google Services.
- Kotlin يستخدم Firebase Messaging وCrashlytics؛ Dart يستخدم Core وMessaging
  وCrashlytics وAnalytics وPerformance وRemote Config وRealtime Database وAI.
- استقبال FCM وتسجيل توكن الجهاز في Cloudflare D1 مهيآن في العميلين.
- Windows لا يستخدم FCM؛ يعتمد على Cloudflare Realtime والمزامنة اليدوية/الدورية.
- لا توجد أسرار Firebase في هذا الدليل. ملف `google-services.json` إعداد عميل
  عام، وليس بديلًا عن حماية قواعد Firebase أو حساب الخدمة.

## ما يحتاج إعدادًا في Firebase Console

1. تأكد أن تطبيقَي Android مسجلان منفصلين:
   - Kotlin: `com.a.a`
   - Dart: `com.marina.marina`
   لكل تطبيق App ID خاص به، ثم نزّل `google-services.json` الجديد وضعه في
   `mobile/android/app/` لكل فرع. لا تنسخ App ID واحدًا يدويًا بين الحزمتين.
2. أضف بصمات SHA-1 وSHA-256 لمفتاح الإصدار الحالي لكل تطبيق عند استخدام
   Firebase Auth أو App Check أو روابط/خدمات تتطلب بصمة. تغيير مفتاح التوقيع
   يتطلب إضافة البصمة الجديدة قبل الاعتماد عليها.
3. فعّل Cloud Messaging، وأرسل رسالة اختبار من Console إلى توكن جهاز حقيقي
   بعد تثبيت بناء حديث والموافقة على إذن الإشعارات.
4. فعّل Crashlytics وAnalytics وPerformance وRemote Config فقط للمنتجات
   المطلوبة فعليًا، وراجع إعدادات الاحتفاظ والخصوصية.
5. إن استُخدمت Realtime Database أو Firestore أو Storage، انشر قواعد أمان
   مغلقة افتراضيًا؛ لا تترك قواعد التطوير المفتوحة. مزامنة مارينا الأساسية تبقى
   Cloudflare Worker/D1، ولا تنقل بيانات الفندق إلى Firebase دون قرار مستقل.
6. لإرسال FCM من الخادم: أنشئ حساب خدمة بأقل صلاحية ممكنة، وخزّن مفتاحه
   كسر في Cloudflare Worker فقط. لا تضعه في Kotlin أو Dart أو GitHub أو
   `--dart-define` لبناء يصل إلى أجهزة الموظفين؛ أي سر داخل التطبيق يصل إلى
   مستخدم الجهاز ولو أُخفي من الواجهة.
7. أضف iOS أو Web أو Windows كتطبيقات Firebase مستقلة فقط عند الحاجة، مع
   `GoogleService-Info.plist` أو إعدادات Web الخاصة بها. Windows الحالي لا يحتاج
   FCM ولا ملف إعداد Firebase ليعمل.

## التحقق بعد الإعداد

- تثبيت نظيف وترقية فوق نسخة سابقة على جهاز Android حقيقي.
- قبول/رفض إذن الإشعارات، ثم رسالة foreground وbackground وterminated.
- التأكد أن توكن FCM سُجل للجهاز في D1 دون عرض قيمته في السجلات.
- إرسال إشارة `type=marina_sync` والتحقق من سحب دلتا دون فقد outbox أوفلاين.
- فتح Crashlytics بعد تشغيل تجريبي، والتحقق أن لا بيانات نزيل أو مبالغ تصل
  إلى Analytics/Crashlytics.
- اختبار Windows دون Firebase Messaging للتأكد أن الإقلاع والمزامنة لا يتأثران.

<!-- ci rerun: performance gate emulator timeout check 2026-12-25 -->
