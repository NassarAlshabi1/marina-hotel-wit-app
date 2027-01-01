-- ═══════════════════════════════════════════════════════════════
--  0022 — تحقق الليالي والتواريخ ومفاتيح اليوم الفندقي (طبقة D1)
--
--  المشكلة: قيم بأرقام عربية (٢٠٢٦-٠١-٠١) أو صيغة فاسدة في
--  hotel_day*/تواريخ الحجوزات والدفعات والليالي، وليالٍ عبثية
--  (calculated_nights = 999 / "abc" / سالب) وأسعار ليالٍ سالبة،
--  كانت تُقبل وتُخزَّن ثم تختفي من التقارير (مقارنات نصية
--  BETWEEN/substr) أو تفسد متوسطات الليالي بصمت.
--
--  الأساس تحقق التطبيق عند حدود sync push
--  (validatePushNightsAndDates في src/database.ts، يُستدعى من
--  validatePushOperation في src/sync.ts) برسالة validation_error
--  صريحة. هذا الترحيل طبقة D1 الثانية لأي كتابة تتجاوز sync
--  (ترحيل خام/إدراج مباشر).
--
--  لماذا مشغّلات لا CHECK؟ SQLite لا يدعم ALTER TABLE ADD CHECK؛
--  البديل إعادة بناء ستة جداول حية (bookings/booking_nights/
--  booking_price_adjustments/payments/hotel_day_ledger/
--  price_adjustments) بنسخ البيانات والفهارس — أي صف قائم فاسد
--  الصيغة كان سيُجهض النسخ في منتصف الترحيل ويعرّض بيانات
--  الإنتاج للخطر. المشغّلات BEFORE INSERT/UPDATE بـRAISE(ABORT)
--  مكافئة وظيفياً لقيود CHECK على الكتابات الجديدة:
--    * البيانات القائمة لا تُمسّ ولا يُعاد فحصها.
--    * UPDATE لا يُفحص إلا إذا تغيّرت القيمة المحروسة نفسها
--      (NEW IS NOT OLD) — صف قديم فاسد يبقى قابلاً لتعديل بقية
--      حقوله وحذفه، ويُرفض فقط إدخال فساد جديد.
--    * التثبيت الجديد يحصل على قيود CHECK مسماة مكافئة في
--      schema.sql (chk_*)؛ تطبيق هذا الملف فوقه غير ضار
--      (IF NOT EXISTS) لكنه زائد.
--  حد الليالي 0..366 = سنة كبيسة: إقامة واحدة أطول تُجدَّد
--  حجزاً جديداً، و999 ليلة فساد بيانات. adjustment في
--  booking_nights غير محروس بالإشارة (خصم سالب شرعي).
--
--  التطبيق: wrangler d1 execute --file (لا عبر نقطة migrate
--  الخام — مقسّم عباراتها لا يفهم أجسام المشغّلات).
--  التراجع: DROP TRIGGER IF EXISTS لكل trg_0022_* أدناه.
--  التحقق بعد التطبيق:
--    SELECT COUNT(*) FROM sqlite_master WHERE type='trigger'
--      AND name LIKE 'trg_0022_%';  -- 46
-- ═══════════════════════════════════════════════════════════════


CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_checkin_date_ins
BEFORE INSERT ON bookings
WHEN NOT (substr(NEW.checkin_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.checkin_date, 1, 10)) = substr(NEW.checkin_date, 1, 10) AND (length(NEW.checkin_date) = 10 OR substr(NEW.checkin_date, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.checkin_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_checkin_date_upd
BEFORE UPDATE ON bookings
WHEN NEW.checkin_date IS NOT OLD.checkin_date AND (NOT (substr(NEW.checkin_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.checkin_date, 1, 10)) = substr(NEW.checkin_date, 1, 10) AND (length(NEW.checkin_date) = 10 OR substr(NEW.checkin_date, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.checkin_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_checkout_date_ins
BEFORE INSERT ON bookings
WHEN NEW.checkout_date IS NOT NULL AND TRIM(NEW.checkout_date) <> '' AND NOT (substr(NEW.checkout_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.checkout_date, 1, 10)) = substr(NEW.checkout_date, 1, 10) AND (length(NEW.checkout_date) = 10 OR substr(NEW.checkout_date, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.checkout_date must be yyyy-MM-dd or ISO datetime with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_checkout_date_upd
BEFORE UPDATE ON bookings
WHEN NEW.checkout_date IS NOT OLD.checkout_date AND (NEW.checkout_date IS NOT NULL AND TRIM(NEW.checkout_date) <> '' AND NOT (substr(NEW.checkout_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.checkout_date, 1, 10)) = substr(NEW.checkout_date, 1, 10) AND (length(NEW.checkout_date) = 10 OR substr(NEW.checkout_date, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.checkout_date must be yyyy-MM-dd or ISO datetime with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_actual_checkout_ins
BEFORE INSERT ON bookings
WHEN NEW.actual_checkout IS NOT NULL AND TRIM(NEW.actual_checkout) <> '' AND NOT (substr(NEW.actual_checkout, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.actual_checkout, 1, 10)) = substr(NEW.actual_checkout, 1, 10) AND (length(NEW.actual_checkout) = 10 OR substr(NEW.actual_checkout, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.actual_checkout must be yyyy-MM-dd or ISO datetime with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_actual_checkout_upd
BEFORE UPDATE ON bookings
WHEN NEW.actual_checkout IS NOT OLD.actual_checkout AND (NEW.actual_checkout IS NOT NULL AND TRIM(NEW.actual_checkout) <> '' AND NOT (substr(NEW.actual_checkout, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.actual_checkout, 1, 10)) = substr(NEW.actual_checkout, 1, 10) AND (length(NEW.actual_checkout) = 10 OR substr(NEW.actual_checkout, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.actual_checkout must be yyyy-MM-dd or ISO datetime with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_expected_nights_ins
BEFORE INSERT ON bookings
WHEN typeof(NEW.expected_nights) <> 'integer' OR NEW.expected_nights < 0 OR NEW.expected_nights > 366
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.expected_nights must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_expected_nights_upd
BEFORE UPDATE ON bookings
WHEN NEW.expected_nights IS NOT OLD.expected_nights AND (typeof(NEW.expected_nights) <> 'integer' OR NEW.expected_nights < 0 OR NEW.expected_nights > 366)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.expected_nights must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_calculated_nights_ins
BEFORE INSERT ON bookings
WHEN typeof(NEW.calculated_nights) <> 'integer' OR NEW.calculated_nights < 0 OR NEW.calculated_nights > 366
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.calculated_nights must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_calculated_nights_upd
BEFORE UPDATE ON bookings
WHEN NEW.calculated_nights IS NOT OLD.calculated_nights AND (typeof(NEW.calculated_nights) <> 'integer' OR NEW.calculated_nights < 0 OR NEW.calculated_nights > 366)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.calculated_nights must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_total_nights_cached_ins
BEFORE INSERT ON bookings
WHEN typeof(NEW.total_nights_cached) <> 'integer' OR NEW.total_nights_cached < 0 OR NEW.total_nights_cached > 366
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.total_nights_cached must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_total_nights_cached_upd
BEFORE UPDATE ON bookings
WHEN NEW.total_nights_cached IS NOT OLD.total_nights_cached AND (typeof(NEW.total_nights_cached) <> 'integer' OR NEW.total_nights_cached < 0 OR NEW.total_nights_cached > 366)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.total_nights_cached must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_hotel_day_checkin_ins
BEFORE INSERT ON bookings
WHEN NEW.hotel_day_checkin IS NOT NULL AND TRIM(NEW.hotel_day_checkin) <> '' AND NOT (NEW.hotel_day_checkin GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_checkin) = NEW.hotel_day_checkin)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.hotel_day_checkin must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_hotel_day_checkin_upd
BEFORE UPDATE ON bookings
WHEN NEW.hotel_day_checkin IS NOT OLD.hotel_day_checkin AND (NEW.hotel_day_checkin IS NOT NULL AND TRIM(NEW.hotel_day_checkin) <> '' AND NOT (NEW.hotel_day_checkin GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_checkin) = NEW.hotel_day_checkin))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.hotel_day_checkin must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_hotel_day_checkout_ins
BEFORE INSERT ON bookings
WHEN NEW.hotel_day_checkout IS NOT NULL AND TRIM(NEW.hotel_day_checkout) <> '' AND NOT (NEW.hotel_day_checkout GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_checkout) = NEW.hotel_day_checkout)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.hotel_day_checkout must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_bookings_hotel_day_checkout_upd
BEFORE UPDATE ON bookings
WHEN NEW.hotel_day_checkout IS NOT OLD.hotel_day_checkout AND (NEW.hotel_day_checkout IS NOT NULL AND TRIM(NEW.hotel_day_checkout) <> '' AND NOT (NEW.hotel_day_checkout GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_checkout) = NEW.hotel_day_checkout))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: bookings.hotel_day_checkout must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_hotel_day_key_ins
BEFORE INSERT ON booking_nights
WHEN NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_hotel_day_key_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.hotel_day_key IS NOT OLD.hotel_day_key AND (NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_night_start_ins
BEFORE INSERT ON booking_nights
WHEN NOT (substr(NEW.night_start, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.night_start, 1, 10)) = substr(NEW.night_start, 1, 10) AND (length(NEW.night_start) = 10 OR substr(NEW.night_start, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.night_start must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_night_start_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.night_start IS NOT OLD.night_start AND (NOT (substr(NEW.night_start, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.night_start, 1, 10)) = substr(NEW.night_start, 1, 10) AND (length(NEW.night_start) = 10 OR substr(NEW.night_start, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.night_start must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_night_end_ins
BEFORE INSERT ON booking_nights
WHEN NOT (substr(NEW.night_end, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.night_end, 1, 10)) = substr(NEW.night_end, 1, 10) AND (length(NEW.night_end) = 10 OR substr(NEW.night_end, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.night_end must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_night_end_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.night_end IS NOT OLD.night_end AND (NOT (substr(NEW.night_end, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.night_end, 1, 10)) = substr(NEW.night_end, 1, 10) AND (length(NEW.night_end) = 10 OR substr(NEW.night_end, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.night_end must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_sequence_ins
BEFORE INSERT ON booking_nights
WHEN typeof(NEW.sequence) <> 'integer' OR NEW.sequence < 0 OR NEW.sequence > 366
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.sequence must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_sequence_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.sequence IS NOT OLD.sequence AND (typeof(NEW.sequence) <> 'integer' OR NEW.sequence < 0 OR NEW.sequence > 366)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.sequence must be an integer between 0 and 366 nights');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_nightly_rate_ins
BEFORE INSERT ON booking_nights
WHEN typeof(NEW.nightly_rate) NOT IN ('integer', 'real') OR NEW.nightly_rate < 0
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.nightly_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_nightly_rate_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.nightly_rate IS NOT OLD.nightly_rate AND (typeof(NEW.nightly_rate) NOT IN ('integer', 'real') OR NEW.nightly_rate < 0)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.nightly_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_base_rate_ins
BEFORE INSERT ON booking_nights
WHEN typeof(NEW.base_rate) NOT IN ('integer', 'real') OR NEW.base_rate < 0
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.base_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_base_rate_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.base_rate IS NOT OLD.base_rate AND (typeof(NEW.base_rate) NOT IN ('integer', 'real') OR NEW.base_rate < 0)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.base_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_final_rate_ins
BEFORE INSERT ON booking_nights
WHEN typeof(NEW.final_rate) NOT IN ('integer', 'real') OR NEW.final_rate < 0
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.final_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_nights_final_rate_upd
BEFORE UPDATE ON booking_nights
WHEN NEW.final_rate IS NOT OLD.final_rate AND (typeof(NEW.final_rate) NOT IN ('integer', 'real') OR NEW.final_rate < 0)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_nights.final_rate must be a non-negative number');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_effective_hotel_day_ins
BEFORE INSERT ON booking_price_adjustments
WHEN NOT (NEW.effective_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.effective_hotel_day) = NEW.effective_hotel_day)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.effective_hotel_day must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_effective_hotel_day_upd
BEFORE UPDATE ON booking_price_adjustments
WHEN NEW.effective_hotel_day IS NOT OLD.effective_hotel_day AND (NOT (NEW.effective_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.effective_hotel_day) = NEW.effective_hotel_day))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.effective_hotel_day must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_end_hotel_day_ins
BEFORE INSERT ON booking_price_adjustments
WHEN NEW.end_hotel_day IS NOT NULL AND TRIM(NEW.end_hotel_day) <> '' AND NOT (NEW.end_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.end_hotel_day) = NEW.end_hotel_day)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.end_hotel_day must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_end_hotel_day_upd
BEFORE UPDATE ON booking_price_adjustments
WHEN NEW.end_hotel_day IS NOT OLD.end_hotel_day AND (NEW.end_hotel_day IS NOT NULL AND TRIM(NEW.end_hotel_day) <> '' AND NOT (NEW.end_hotel_day GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.end_hotel_day) = NEW.end_hotel_day))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.end_hotel_day must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_hotel_day_key_ins
BEFORE INSERT ON booking_price_adjustments
WHEN NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_booking_price_adjustments_hotel_day_key_upd
BEFORE UPDATE ON booking_price_adjustments
WHEN NEW.hotel_day_key IS NOT OLD.hotel_day_key AND (NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: booking_price_adjustments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_payments_payment_date_ins
BEFORE INSERT ON payments
WHEN NOT (substr(NEW.payment_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.payment_date, 1, 10)) = substr(NEW.payment_date, 1, 10) AND (length(NEW.payment_date) = 10 OR substr(NEW.payment_date, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: payments.payment_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_payments_payment_date_upd
BEFORE UPDATE ON payments
WHEN NEW.payment_date IS NOT OLD.payment_date AND (NOT (substr(NEW.payment_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.payment_date, 1, 10)) = substr(NEW.payment_date, 1, 10) AND (length(NEW.payment_date) = 10 OR substr(NEW.payment_date, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: payments.payment_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_payments_hotel_day_key_ins
BEFORE INSERT ON payments
WHEN NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: payments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_payments_hotel_day_key_upd
BEFORE UPDATE ON payments
WHEN NEW.hotel_day_key IS NOT OLD.hotel_day_key AND (NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: payments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_hotel_day_ledger_hotel_day_key_ins
BEFORE INSERT ON hotel_day_ledger
WHEN NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: hotel_day_ledger.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_hotel_day_ledger_hotel_day_key_upd
BEFORE UPDATE ON hotel_day_ledger
WHEN NEW.hotel_day_key IS NOT OLD.hotel_day_key AND (NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: hotel_day_ledger.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_price_adjustments_effective_date_ins
BEFORE INSERT ON price_adjustments
WHEN NOT (substr(NEW.effective_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.effective_date, 1, 10)) = substr(NEW.effective_date, 1, 10) AND (length(NEW.effective_date) = 10 OR substr(NEW.effective_date, 11, 1) IN ('T', ' ')))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: price_adjustments.effective_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_price_adjustments_effective_date_upd
BEFORE UPDATE ON price_adjustments
WHEN NEW.effective_date IS NOT OLD.effective_date AND (NOT (substr(NEW.effective_date, 1, 10) GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(substr(NEW.effective_date, 1, 10)) = substr(NEW.effective_date, 1, 10) AND (length(NEW.effective_date) = 10 OR substr(NEW.effective_date, 11, 1) IN ('T', ' '))))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: price_adjustments.effective_date must be yyyy-MM-dd or ISO datetime with ASCII digits');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_price_adjustments_hotel_day_key_ins
BEFORE INSERT ON price_adjustments
WHEN NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key)
BEGIN
  SELECT RAISE(ABORT, 'validation_error: price_adjustments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;

CREATE TRIGGER IF NOT EXISTS trg_0022_price_adjustments_hotel_day_key_upd
BEFORE UPDATE ON price_adjustments
WHEN NEW.hotel_day_key IS NOT OLD.hotel_day_key AND (NEW.hotel_day_key IS NOT NULL AND TRIM(NEW.hotel_day_key) <> '' AND NOT (NEW.hotel_day_key GLOB '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]' AND date(NEW.hotel_day_key) = NEW.hotel_day_key))
BEGIN
  SELECT RAISE(ABORT, 'validation_error: price_adjustments.hotel_day_key must be a yyyy-MM-dd hotel day key with ASCII digits (or empty)');
END;
