# الملفات غير المستخدمة (dead-files) — تدقيق dart-sentinel

**التاريخ:** 2026-12-01 • **الأداة:** dart_sentinel 0.6.2 • **عدد الملفات:** 99 ملفاً

هذه قائمة الملفات التي **لا يمكن الوصول إليها من أي نقطة دخول** (ملفات `lib/main*.dart`) وفق رسم الاستيراد الثابت الذي تبنيه الأداة. أي ملف هنا لا يستورده (مباشرة أو عبر سلسلة) أي ملف حي، وبالتالي لا يمكن أن يُبنى أو يُعرض في التطبيق كما هو.

> ⚠️ **قرار الإبقاء/الحذف مسؤولية المالك.** قبل حذف أي ملف:
> 1. تأكد أنه لا يُفتح عبر مسار ديناميكي (string routes) أو reflection.
> 2. راجع تاريخه في git — بعض هذه الملفات شاشات قديمة استُبدلت بأخرى.
> 3. حذف الملفات غير المستخدمة يقلل حجم التطبيق ويحسّن قاعدة البيانات الأساسية للـ ratchet (كل ملف غير مستخدم يحمل معه مئات المشاكل المحتسبة في التقرير).

> **ملحق الجولة الخامسة (2026-12-02):** حذف 61 رمزاً غير مستخدم (unused-code) جعل 4 ملفات أخرى تفقد آخر مدخل لها وصارت غير قابلة للوصول أيضاً (dead-files 99→103 في تقرير الأداة):
> - `lib/services/repositories/shift_notes_repository.dart`
> - `lib/services/salary_advance_installments_service.dart`
> - `lib/services/secondary_appwrite_service.dart`
> - `lib/services/secondary_backup_service.dart`
>
> حاولنا حذفها، فكشف المحلل أن مراجعها الوحيدة تأتي من ملفات ميتة هي نفسها (عنقود ميت متشابك)، فأُعيدت الأربعة. تفكيك العنقود الكامل (الملفات الميتة الأصلية + هذه الأربعة معاً) قرار المالك.

## الخلاصة حسب المجموعة

| المجموعة | عدد الملفات | أبرز الملفات |
| --- | --- | --- |
| providers | 6 | `core_service_providers.dart`, `realtime_rooms_provider.dart`, `realtime_sync_state.dart` |
| services | 51 | `advanced_query_builder.dart`, `app_users_backup_inputs.dart`, `appwrite_schema_verifier.dart` |
| widgets | 4 | `enhanced_sync_button.dart`, `shimmer_loading.dart`, `smart_sync_widgets.dart` |
| components | 6 | `app_bottom_nav_shell.dart`, `form_input.dart`, `loading.dart` |
| data | 1 | `load_state.dart` |
| models | 2 | `enhanced_payment_models.dart`, `enhanced_reports.dart` |
| repositories | 1 | `room_repository.dart` |
| screens/finance | 1 | `payments_list_screen.dart` |
| screens/rooms | 2 | `rooms_dashboard.dart`, `rooms_main_screen.dart` |
| screens/settings | 16 | `auto_sync_engine_monitor_screen.dart`, `google_drive_tab.dart`, `data_protection_screen.dart` |
| scripts | 2 | `add_booking_price_adjustments_to_appwrite.dart`, `add_discount_fields_to_appwrite.dart` |
| utils | 7 | `bounded_async_map.dart`, `circular_buffer_logger.dart`, `constants.dart` |

## القائمة الكاملة

### providers (6 ملفاً)

- `lib/providers/core_service_providers.dart`
- `lib/providers/realtime_rooms_provider.dart`
- `lib/providers/realtime_sync_state.dart`
- `lib/providers/settings_provider.dart`
- `lib/providers/sync_dashboard_data.dart`
- `lib/providers/sync_providers.dart`

### services (51 ملفاً)

- `lib/services/advanced_query_builder.dart`
- `lib/services/app_users_backup_inputs.dart`
- `lib/services/appwrite_schema_verifier.dart`
- `lib/services/auto_backup_database_helper.dart`
- `lib/services/batch/batch_operations_service.dart`
- `lib/services/batch_operations_service.dart`
- `lib/services/cache/layered_cache_service.dart`
- `lib/services/conflict_manager.dart`
- `lib/services/connection_state_manager.dart`
- `lib/services/database_fixer.dart`
- `lib/services/database_health_checker.dart`
- `lib/services/database_health_monitor.dart`
- `lib/services/database_health_triggers.dart`
- `lib/services/export_service.dart`
- `lib/services/google_drive_sync_service.dart`
- `lib/services/guest_entry_date_backfill_service.dart`
- `lib/services/guest_payment_calculation_service.dart`
- `lib/services/hotel_time_engine.dart`
- `lib/services/hybrid_logical_clock.dart`
- `lib/services/migrations/add_outbox_processing_status_migration.dart`
- `lib/services/migrations/recalculate_booking_nights.dart`
- `lib/services/migrations/run_recalculate_nights.dart`
- `lib/services/monitoring/sync_monitoring_system.dart`
- `lib/services/optimistic_lock_manager.dart`
- `lib/services/optimization/db_performance_optimizer.dart`
- `lib/services/optimization/optimized_queries.dart`
- `lib/services/realtime_sync_notifier.dart`
- `lib/services/repositories/employee_financial_report_repository.dart`
- `lib/services/repositories/sync_trigger_mixin.dart`
- `lib/services/safe_database_operations.dart`
- `lib/services/salary_legacy_mirror_audit_tool.dart`
- `lib/services/seeder.dart`
- `lib/services/smart_google_drive_sync.dart`
- `lib/services/sync/adapters/sync_adapter.dart`
- `lib/services/sync/core/sync_orchestrator.dart`
- `lib/services/sync/device_registrar.dart`
- `lib/services/sync/models/sync_result.dart`
- `lib/services/sync/models/sync_state.dart`
- `lib/services/sync/sync_timers.dart`
- `lib/services/sync_core/appwrite_error_helper.dart`
- `lib/services/sync_core/conflict_detector.dart`
- `lib/services/sync_core/conflict_resolver.dart`
- `lib/services/sync_core/smart_conflict_resolver.dart`
- `lib/services/sync_error_recovery.dart`
- `lib/services/sync_helpers.dart`
- `lib/services/sync_performance_settings.dart`
- `lib/services/sync_safety_layer.dart`
- `lib/services/telegram/telegram_services.dart`
- `lib/services/unified_sync_scheduler.dart`
- `lib/services/vector_clock_helper.dart`
- `lib/services/whatsapp_settings_sync.dart`

### widgets (4 ملفاً)

- `lib/widgets/enhanced_sync_button.dart`
- `lib/widgets/shimmer_loading.dart`
- `lib/widgets/smart_sync_widgets.dart`
- `lib/widgets/sync/sync_indicator.dart`

### components (6 ملفاً)

- `lib/components/app_bottom_nav_shell.dart`
- `lib/components/widgets/form_input.dart`
- `lib/components/widgets/loading.dart`
- `lib/components/widgets/payment_widgets.dart`
- `lib/components/widgets/primary_button.dart`
- `lib/components/widgets/room_widgets.dart`

### data (1 ملفاً)

- `lib/data/load_state.dart`

### models (2 ملفاً)

- `lib/models/enhanced_payment_models.dart`
- `lib/models/enhanced_reports.dart`

### repositories (1 ملفاً)

- `lib/repositories/room_repository.dart`

### screens/finance (1 ملفاً)

- `lib/screens/finance/payments_list_screen.dart`

### screens/rooms (2 ملفاً)

- `lib/screens/rooms/rooms_dashboard.dart`
- `lib/screens/rooms/rooms_main_screen.dart`

### screens/settings (16 ملفاً)

- `lib/screens/settings/auto_sync_engine_monitor_screen.dart`
- `lib/screens/settings/backup/tabs/google_drive_tab.dart`
- `lib/screens/settings/data_protection_screen.dart`
- `lib/screens/settings/database_fixer_screen.dart`
- `lib/screens/settings/error_center_screen.dart`
- `lib/screens/settings/guest_entry_date_backfill_screen.dart`
- `lib/screens/settings/logs/unified_logs_screen.dart`
- `lib/screens/settings/restore_fix_screen.dart`
- `lib/screens/settings/schema_comparison_screen.dart`
- `lib/screens/settings/secondary_appwrite_settings_screen.dart`
- `lib/screens/settings/server_id_fixer_screen.dart`
- `lib/screens/settings/smart_sync_settings_screen.dart`
- `lib/screens/settings/sync_debug_logs_screen.dart`
- `lib/screens/settings/sync_history_screen.dart`
- `lib/screens/settings/sync_performance_settings_screen.dart`
- `lib/screens/settings/whatsapp_settings_screen.dart`

### scripts (2 ملفاً)

- `lib/scripts/add_booking_price_adjustments_to_appwrite.dart`
- `lib/scripts/add_discount_fields_to_appwrite.dart`

### utils (7 ملفاً)

- `lib/utils/bounded_async_map.dart`
- `lib/utils/circular_buffer_logger.dart`
- `lib/utils/constants.dart`
- `lib/utils/enhanced_pdf_helper.dart`
- `lib/utils/field_mapper.dart`
- `lib/utils/message_templates.dart`
- `lib/utils/schema_verification_button.dart`

---

## التوصية

1. **الشاشات غير المستخدمة** (أكبر مجموعة): إما حذفها نهائياً أو ربطها بقائمة الإعدادات إن كانت ميزات مقصودة لم تُوصل بعد.
2. **الـ providers غير المستخدمة**: غالباً مرتبطة بالشاشات أعلاه — تُحذف معها.
3. **الخدمات غير المستخدمة**: بعضها يحمل منطق مزامنة قديماً حُذفت واجهاته وبقي الملف.
4. بعد الحذف شغّل `dart_sentinel --save-baseline` لتحديث خط الأساس وسترى انخفاضاً كبيراً في العدد الإجمالي للمشاكل.
