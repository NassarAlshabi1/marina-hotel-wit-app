-- ═══════════════════════════════════════════════════════════════
--  0021 — فهارس استعلامات السحب (مراجعة UUID والمزامنة 2026-12-30)
--
--  سحب الدلتا يرتّب كل جدول بـ(updated_at ASC, local_uuid ASC) ويصفّي
--  بالقُبور (deleted_at IS NULL / IS NOT NULL)، ولم يكن لأي من الشرطين
--  فهرس مساند:
--    * فهرس مركّب (updated_at, local_uuid) على كل جدول متزامن: يدعم
--      الترتيب وكسر التعادل بالمفتاح بدل فرج في الذاكرة.
--    * فهرس deleted_at على الجداول الأربعة عشر التي كانت تفتقده
--      (البقية لديها idx_<table>_deleted من schema.sql الأصلي).
--  كل العبارات IF NOT EXISTS: آمنة على نشر قائم وعلى تثبيت جديد
--  (schema.sql يحمل العبارات نفسها).
-- ═══════════════════════════════════════════════════════════════

CREATE INDEX IF NOT EXISTS idx_rooms_updated_uuid ON rooms(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_bookings_updated_uuid ON bookings(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_payments_updated_uuid ON payments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_expenses_updated_uuid ON expenses(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_employees_updated_uuid ON employees(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_debts_updated_uuid ON debts(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_notes_updated_uuid ON booking_notes(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_nights_updated_uuid ON booking_nights(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_booking_price_adjustments_updated_uuid ON booking_price_adjustments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_guest_infos_updated_uuid ON guest_infos(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_hotel_day_ledger_updated_uuid ON hotel_day_ledger(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_shift_notes_updated_uuid ON shift_notes(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_cash_transactions_updated_uuid ON cash_transactions(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_updated_uuid ON salary_cycles(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_payments_updated_uuid ON salary_payments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_updated_uuid ON salary_withdrawals(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_salary_carry_over_logs_updated_uuid ON salary_carry_over_logs(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_price_adjustments_updated_uuid ON price_adjustments(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_audit_logs_updated_uuid ON audit_logs(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_payment_voids_updated_uuid ON payment_voids(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_inventory_items_updated_uuid ON inventory_items(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_inventory_transactions_updated_uuid ON inventory_transactions(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_app_users_updated_uuid ON app_users(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_devices_updated_uuid ON devices(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_blacklist_updated_uuid ON blacklist(updated_at, local_uuid);
CREATE INDEX IF NOT EXISTS idx_custom_list_items_updated_uuid ON custom_list_items(updated_at, local_uuid);

CREATE INDEX IF NOT EXISTS idx_booking_notes_deleted ON booking_notes(deleted_at);
CREATE INDEX IF NOT EXISTS idx_booking_nights_deleted ON booking_nights(deleted_at);
CREATE INDEX IF NOT EXISTS idx_booking_price_adjustments_deleted ON booking_price_adjustments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_guest_infos_deleted ON guest_infos(deleted_at);
CREATE INDEX IF NOT EXISTS idx_hotel_day_ledger_deleted ON hotel_day_ledger(deleted_at);
CREATE INDEX IF NOT EXISTS idx_shift_notes_deleted ON shift_notes(deleted_at);
CREATE INDEX IF NOT EXISTS idx_cash_transactions_deleted ON cash_transactions(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_cycles_deleted ON salary_cycles(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_payments_deleted ON salary_payments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_withdrawals_deleted ON salary_withdrawals(deleted_at);
CREATE INDEX IF NOT EXISTS idx_salary_carry_over_logs_deleted ON salary_carry_over_logs(deleted_at);
CREATE INDEX IF NOT EXISTS idx_price_adjustments_deleted ON price_adjustments(deleted_at);
CREATE INDEX IF NOT EXISTS idx_audit_logs_deleted ON audit_logs(deleted_at);
CREATE INDEX IF NOT EXISTS idx_payment_voids_deleted ON payment_voids(deleted_at);
