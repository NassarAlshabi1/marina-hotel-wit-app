# Flutter analyze report — `refactor/performance-fixes-v2`

- SDK: Flutter 3.44.6 / Dart 3.12.2 (from `mobile/.fvmrc`)
- Command: `flutter analyze --no-pub`
- Initial result: **65 info-level diagnostics, 0 warnings, 0 errors**.
- Remediation: applied the 66 safe fixes offered by `dart fix --apply` (one fixed diagnostic was also suppressed by formatting/combined edits).
- Final result: **No issues found**.

## Initial diagnostics captured

```text
   info • Unnecessary use of parentheses. Try removing the parentheses • lib/screens/reports/salary_withdrawals_report_screen.dart:295:32 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/screens/settings/backup/tabs/cloudflare_d1_tab.dart:670:44 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/screens/settings/backup/widgets/restart_required_dialog.dart:27:26 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_legacy_realtime_sync.dart:230:45 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_legacy_realtime_sync.dart:263:49 • unnecessary_lambdas
   info • Unnecessary use of a null check ('!'). Try removing the null check • lib/services/cloudflare_sync_manager.dart:3213:64 • unnecessary_null_checks
   info • Unnecessary use of parentheses. Try removing the parentheses • lib/services/cloudflare_sync_manager.dart:4890:22 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:5235:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7239:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7287:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7296:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7338:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7401:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7409:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7417:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7423:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7431:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7439:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7472:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7480:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7488:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7496:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7504:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7512:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7520:16 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/cloudflare_sync_manager.dart:7560:18 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • lib/services/repositories/employee_financial_report_repository.dart:965:15 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/repositories/financial_integrity_repository.dart:295:34 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • lib/services/smart_sync_manager.dart:598:38 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • lib/services/unified_sync_orchestrator.dart:541:29 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • test/hotel_day_key_fix_service_test.dart:60:20 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/hotel_day_key_fix_service_test.dart:68:13 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/hotel_day_ticker_test.dart:59:14 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/pdf_report_templates_test.dart:97:9 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:91:16 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:129:16 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:353:16 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:452:16 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:493:16 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/performance/cloudflare_sync_perf_test.dart:509:31 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/restore_fix_service_test.dart:363:14 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/restore_fix_service_test.dart:385:13 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/restore_fix_service_test.dart:434:13 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/screens/cloudflare_settings_screen_test.dart:22:9 • unnecessary_lambdas
   info • Unnecessary 'await'. Try removing the 'await' • test/services/employee_uuid_gap_test.dart:36:12 • unnecessary_await_in_return
   info • Unnecessary use of parentheses. Try removing the parentheses • test/services/employee_uuid_gap_test.dart:36:18 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/services/payment_surplus_negotiated_rate_test.dart:249:11 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/status_utils_test.dart:31:17 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/backup_restore_test.dart:458:32 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/guest_infos_full_pull_display_chain_test.dart:116:30 • unnecessary_parenthesis
   info • Unnecessary use of a null check ('!'). Try removing the null check • test/unit/mirror_uuid_link_migration68_test.dart:498:65 • unnecessary_null_checks
   info • Unnecessary use of a null check ('!'). Try removing the null check • test/unit/mirror_uuid_link_migration68_test.dart:506:75 • unnecessary_null_checks
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/resumable_full_sync_test.dart:231:22 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/resumable_full_sync_test.dart:288:20 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave4_cleanup_tombstone_test.dart:105:33 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave4_cleanup_tombstone_test.dart:125:31 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave4_cleanup_tombstone_test.dart:149:31 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave4_cleanup_tombstone_test.dart:171:31 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave4_cleanup_tombstone_test.dart:247:31 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/sync_safety_wave5_final_test.dart:53:9 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/sync_safety_wave5_final_test.dart:188:11 • unnecessary_lambdas
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave5_final_test.dart:484:33 • unnecessary_parenthesis
   info • Unnecessary use of parentheses. Try removing the parentheses • test/unit/sync_safety_wave5_final_test.dart:510:33 • unnecessary_parenthesis
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/wave6b_evidence_pull_preservation_test.dart:589:9 • unnecessary_lambdas
   info • Closure should be a tearoff. Try using a tearoff rather than a closure • test/unit/wave6b_evidence_pull_preservation_test.dart:597:9 • unnecessary_lambdas
```

## Verification

The focused `test/services/checkout_deep_verification_test.dart` suite passed (8 tests). The repository-wide `flutter test --no-pub` run completed with 1,793 passing, 6 skipped, and 5 failing tests. All five failures were in `test/unit/employee_financial_accounts_test.dart` (salary entitlement/advance accounting), outside the checkout changes; they are preserved here rather than represented as a clean full-suite run.
