# Baseline Profile — مارينا Kotlin

## ما هو موجود الآن

- `app/src/main/baseline-prof.txt`: قواعد يدوية آمنة لمسار البدء الحقيقي
  (MarinaApp ← AutoSyncEngine/BlacklistAlertService، وMainActivity ←
  Theme/AuthViewModel/NavGraph/Login/Dashboard)، بصيغة HRF القياسية.
  AGP/R8 يعيد كتابة القواعد إلى الأسماء المُعتمة عند بناء الإصدار،
  وقواعد مكتبات Compose/AndroidX تأتي من المكتبات نفسها وتُدمج تلقائيًا.
- `androidx.profileinstaller:profileinstaller:1.3.1` في كل النسخ:
  يثبّت الملف عند أول تشغيل على الأجهزة التي لا تجمّعه ART عند التثبيت
  (minSdk عندنا 26).
- مهمة Gradle ‏`verifyBaselineProfile` مربوطة بـ`assembleRelease`
  (و`assembleBenchmark` و`check`): تتحقق قبل كل إصدار في CI القائم —
  دون workflow جديد — أن كل قاعدة ما تزال تطابق فئة/دالة موجودة في
  المصادر، فإعادة تسمية فئة بدء أو نقلها تُفشل البناء بدل أن تتوقف
  القاعدة عن المطابقة بصمت. منطقها في
  `tools/verify_baseline_profile.py` واختباراتها بجانبه
  (`python3 -m unittest discover -s mobile/android/tools -v`).
  تتطلب `python3` في PATH (موجود في مشغّلات CI).

## إعادة التوليد من مسار بدء حقيقي

القواعد اليدوية نقطة بداية؛ التوليد الحقيقي يلتقط كل ما يُلمس فعلًا
عند البدء. المولّد جاهز في
`macrobenchmark/.../BaselineProfileGenerator.kt` بنفس حرّاس
`EntryStartupBenchmark` (محاكي معزول أوفلاين، بلا اعتمادات ولا كتابات
مالية، وينتظر شاشة الدخول `marina_login_screen`).

شروط لا تُختصر:

1. التوليد من نسخة **غير مُعتمة** فقط (`nonMinifiedRelease` المضافة
   لهذا الغرض). قواعد ملتقطة من نسخة `benchmark` المُصغّرة تسمّي فئات
   أعاد R8 تسميتها، فتتوقف عن المطابقة بصمت — لا تنسخها أبدًا.
2. جهاز Android 13+ (API 33) أو Android 9+ (API 28) بجذر؛ المحاكي
   الحالي في CI ‏(API 34) يفي بالشرط الأول.
3. قبل النسخ: تأكد أن أسماء الفئات في الملف المولّد مقروءة غير مُعتمة،
   ثم شغّل `verifyBaselineProfile` واختبارات الأداة.

الأوامر (من `mobile/android`، والمحاكي يعمل):

```bash
./gradlew -PenableMacrobenchmark :app:assembleNonMinifiedRelease \
  :macrobenchmark:assembleNonMinifiedRelease
adb install -r ../build/app/outputs/apk/nonMinifiedRelease/app-nonMinifiedRelease.apk
adb install -r ../build/macrobenchmark/outputs/apk/nonMinifiedRelease/macrobenchmark-nonMinifiedRelease.apk
adb shell am instrument -w -e marina.offlineVerified true \
  -e class com.marina.marina.macrobenchmark.BaselineProfileGenerator \
  com.a.a.macrobenchmark/androidx.test.runner.AndroidJUnitRunner
# المخرجات في additionalTestOutputDir على الجهاز:
adb pull /sdcard/Android/media/com.a.a.macrobenchmark/additional_test_output/ ./baseline-out/
```

انسخ `BaselineProfile-baseline-prof.txt` المولّد إلى
`app/src/main/baseline-prof.txt` (و`BaselineProfile-startup-prof.txt`
إلى `app/src/main/startup-prof.txt` إن وُجد)، ثم تحقق وبنِ إصدارًا.

## القياس قبل أي ادعاء سرعة

لا يُدّعى تحسّن دون رقم من بناء إصدار على جهاز: قارن في
`EntryStartupBenchmark` بين `CompilationMode.None()` و
`CompilationMode.Partial(BaselineProfileMode.Require)` على نفس
المحاكي/الجهاز. إن لم يكن الثاني أسرع، فالملف غير مثبّت أو لا يغطي
مسار البدء فعليًا.
