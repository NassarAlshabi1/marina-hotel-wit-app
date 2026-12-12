-- Read-only checks for schema/data effects in migrations 0017 and 0018.
-- This file must only contain SELECT statements: the review workflow never applies migrations.
SELECT
  '0017 guest_infos.entry_date column present (1=yes)' AS check_name,
  COUNT(*) AS result
FROM pragma_table_info('guest_infos')
WHERE name = 'entry_date'
UNION ALL
SELECT
  '0018 app_settings table present (1=yes)',
  COUNT(*)
FROM sqlite_master
WHERE type = 'table' AND name = 'app_settings'
UNION ALL
SELECT
  '0018 employees rows still needing employee_id repair',
  COUNT(*)
FROM employees
WHERE (employee_id IS NULL OR employee_id = '')
  AND employee_i_d IS NOT NULL
  AND employee_i_d != ''
UNION ALL
SELECT
  '0018 audit_logs rows still needing action repair',
  COUNT(*)
FROM audit_logs
WHERE (action IS NULL OR action = '')
  AND operation_type IS NOT NULL
  AND operation_type != '';
