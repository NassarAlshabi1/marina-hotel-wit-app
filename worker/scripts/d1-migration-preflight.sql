-- Read-only check for migration 0017_guest_infos_entry_date.sql.
-- This file is used only by the D1 review workflow and must remain SELECT-only.
SELECT
  '0017 guest_infos.entry_date column present (1=yes)' AS check_name,
  COUNT(*) AS result
FROM pragma_table_info('guest_infos')
WHERE name = 'entry_date';
