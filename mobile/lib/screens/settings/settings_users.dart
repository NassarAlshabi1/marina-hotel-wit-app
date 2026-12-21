import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../components/app_scaffold.dart';
import '../../providers/auth_provider.dart';
import '../../services/auth_local_store.dart';
import '../../services/permission_catalog.dart';
import '../../utils/snackbar_helper.dart';

class SettingsUsersScreen extends ConsumerStatefulWidget {
  const SettingsUsersScreen({super.key});

  @override
  ConsumerState<SettingsUsersScreen> createState() =>
      _SettingsUsersScreenState();
}

class _SettingsUsersScreenState extends ConsumerState<SettingsUsersScreen> {
  final _store = AuthLocalStore();
  late Future<List<_UserAccountSummary>> _accountsFuture;

  @override
  void initState() {
    super.initState();
    _accountsFuture = _loadAccounts();
  }

  Future<List<_UserAccountSummary>> _loadAccounts() async {
    final raw = await _store.getAllAccountsDetailed();
    return raw.map(_UserAccountSummary.fromMap).toList();
  }

  void _refreshAccounts() {
    setState(() {
      _accountsFuture = _loadAccounts();
    });
  }

  @override
  Widget build(BuildContext context) {
    final auth = ref.watch(authProvider);
    final isAdmin = auth.currentUser?.isAdmin ?? false;

    // عرض رسالة قطع الجلسة
    if (auth.sessionInvalidated) {
      return AppScaffold(
        title: 'إدارة المستخدمين',
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.wifi_off, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              const Text(
                'تم تغيير بيانات الدخول من جهاز آخر',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                auth.error ?? 'يرجى تسجيل الدخول مجدداً',
                style: const TextStyle(color: Colors.grey),
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    // ✅ (2026-09-17) إعادة تصميم مدمجة واحترافية: شريط هوية المستخدم
    // الحالي بعنوان أصغر (15px) وبطاقات صلاحيات مضغوطة — نفس المنطق
    // والبيانات تماماً (بلا أي بيانات وهمية).
    return AppScaffold(
      title: 'إدارة المستخدمين والصلاحيات',
      titleFontSize: 15,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
        children: [
          // ── المستخدم الحالي ──
          Card(
            elevation: 0,
            margin: EdgeInsets.zero,
            color: Theme.of(context).colorScheme.primaryContainer.withValues(
              alpha: 0.35,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 17,
                    backgroundColor: Theme.of(
                      context,
                    ).colorScheme.primary,
                    foregroundColor: Theme.of(context).colorScheme.onPrimary,
                    child: Text(
                      _initials(
                        auth.currentUser?.name ?? auth.currentUser?.username,
                      ),
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          auth.currentUser?.name ?? 'غير معروف',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          isAdmin
                              ? 'مدير النظام — هذا الحساب'
                              : (auth.currentUser?.userType ?? ''),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Theme.of(context).hintColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isAdmin)
                    const Icon(Icons.verified, size: 18, color: Colors.blue)
                  else
                    const Icon(Icons.person, size: 18, color: Colors.grey),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (!isAdmin)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amber),
              ),
              child: const Row(
                children: [
                  Icon(Icons.lock, color: Colors.amber),
                  SizedBox(width: 8),
                  Expanded(child: Text('هذه الصفحة مخصصة للمسؤول فقط')),
                ],
              ),
            )
          else ...[
            // ── رأس قسم الصلاحيات + زر إضافة مدمج ──
            Row(
              children: [
                const Icon(
                  Icons.admin_panel_settings,
                  size: 18,
                  color: Colors.blue,
                ),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    'صلاحيات المستخدمين',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: _openAddUserDialog,
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                  ),
                  icon: const Icon(Icons.person_add_alt, size: 16),
                  label: const Text(
                    'إضافة',
                    style: TextStyle(fontSize: 12.5),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            FutureBuilder<List<_UserAccountSummary>>(
              future: _accountsFuture,
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Padding(
                    padding: EdgeInsets.all(16),
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                if (snapshot.hasError) {
                  return Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      children: [
                        const Icon(
                          Icons.cloud_off,
                          size: 36,
                          color: Colors.grey,
                        ),
                        const SizedBox(height: 8),
                        const Text('تعذر تحميل المستخدمين'),
                        const SizedBox(height: 4),
                        TextButton.icon(
                          onPressed: _refreshAccounts,
                          icon: const Icon(Icons.refresh, size: 16),
                          label: const Text('إعادة المحاولة'),
                        ),
                      ],
                    ),
                  );
                }
                final accounts = snapshot.data ?? [];
                if (accounts.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 24),
                    child: Column(
                      children: [
                        Icon(
                          Icons.group_add,
                          size: 40,
                          color: Colors.grey.shade400,
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          'لا يوجد مستخدمون بعد',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'اضغط «إضافة» بالأعلى لإنشاء أول مستخدم',
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).hintColor,
                          ),
                        ),
                      ],
                    ),
                  );
                }
                return Column(
                  children: accounts
                      .map(
                        (account) => UserPermissionsCard(
                          key: ValueKey(account.username),
                          username: account.username,
                          displayName: account.displayName,
                          userType: account.userType,
                          isFixedAccount: account.isFixed,
                          isActive: account.isActive,
                          isLocked: account.isLocked,
                          isCloudUser: account.isCloud,
                          docId: account.docId,
                          onDeleted: _refreshAccounts,
                          onUpdated: _refreshAccounts,
                        ),
                      )
                      .toList(),
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _openAddUserDialog() async {
    final formKey = GlobalKey<FormState>();
    final usernameCtrl = TextEditingController();
    final passwordCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    final fullNameCtrl = TextEditingController();
    String userType = 'employee';
    final selectedPerms = <String>{'dashboard'};
    String? localError;
    bool saving = false;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              title: const Text('إضافة مستخدم جديد'),
              content: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TextFormField(
                        controller: fullNameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'الاسم الكامل',
                        ),
                        validator: (value) =>
                            (value == null || value.trim().isEmpty)
                            ? 'الاسم مطلوب'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: usernameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'اسم المستخدم',
                        ),
                        validator: (value) =>
                            (value == null || value.trim().isEmpty)
                            ? 'اسم المستخدم مطلوب'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: passwordCtrl,
                        decoration: const InputDecoration(
                          labelText: 'كلمة المرور',
                        ),
                        obscureText: true,
                        validator: (value) =>
                            (value == null || value.length < 4)
                            ? 'أدخل 4 أرقام/رموز على الأقل'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: confirmCtrl,
                        decoration: const InputDecoration(
                          labelText: 'تأكيد كلمة المرور',
                        ),
                        obscureText: true,
                        validator: (value) => value != passwordCtrl.text
                            ? 'كلمتا المرور غير متطابقتين'
                            : null,
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        initialValue: userType,
                        decoration: const InputDecoration(
                          labelText: 'نوع المستخدم',
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'employee',
                            child: Text('موظف'),
                          ),
                          DropdownMenuItem(
                            value: 'supervisor',
                            child: Text('مشرف'),
                          ),
                          DropdownMenuItem(
                            value: 'accountant',
                            child: Text('محاسب'),
                          ),
                          DropdownMenuItem(
                            value: 'manager',
                            child: Text('مدير'),
                          ),
                        ],
                        onChanged: (value) {
                          if (value != null) {
                            setStateDialog(() => userType = value);
                          }
                        },
                      ),
                      const SizedBox(height: 16),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          'الصلاحيات',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      const SizedBox(height: 8),
                      _PermissionModuleEditor(
                        permissions: selectedPerms.toList(),
                        onChanged: (next) => setStateDialog(() {
                          selectedPerms
                            ..clear()
                            ..addAll(next);
                        }),
                      ),
                      if (localError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            localError!,
                            style: const TextStyle(color: Colors.red),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(dialogContext),
                  child: const Text('إلغاء'),
                ),
                ElevatedButton(
                  onPressed: saving
                      ? null
                      : () async {
                          if (!formKey.currentState!.validate()) {
                            return;
                          }
                          if (selectedPerms.isEmpty) {
                            setStateDialog(
                              () => localError = 'اختر صلاحية واحدة على الأقل',
                            );
                            return;
                          }
                          setStateDialog(() {
                            saving = true;
                            localError = null;
                          });
                          try {
                            await ref
                                .read(authProvider.notifier)
                                .addUser(
                                  username: usernameCtrl.text.trim(),
                                  password: passwordCtrl.text,
                                  fullName: fullNameCtrl.text.trim(),
                                  userType: userType,
                                  permissions: selectedPerms.toList(),
                                );
                            if (mounted && context.mounted) {
                              Navigator.pop(dialogContext);
                              SnackBarHelper.showSuccess(
                                context,
                                'تم إضافة المستخدم بنجاح',
                              );
                              _refreshAccounts();
                            }
                          } catch (e) {
                            setStateDialog(() {
                              saving = false;
                              localError = e.toString().replaceAll(
                                'Exception: ',
                                '',
                              );
                            });
                          }
                        },
                  child: saving
                      ? const SizedBox(
                          height: 18,
                          width: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Text('حفظ'),
                ),
              ],
            );
          },
        );
      },
    );

    usernameCtrl.dispose();
    passwordCtrl.dispose();
    confirmCtrl.dispose();
    fullNameCtrl.dispose();
  }
}

class _UserAccountSummary {
  const _UserAccountSummary({
    required this.username,
    required this.displayName,
    required this.userType,
    required this.isFixed,
    this.isActive = true,
    this.isLocked = false,
    this.isCloud = false,
    this.docId,
  });

  factory _UserAccountSummary.fromMap(Map<String, dynamic> map) {
    return _UserAccountSummary(
      username: map['username']?.toString() ?? '',
      displayName: (map['full_name'] ?? map['username'] ?? '').toString(),
      userType: (map['user_type'] ?? '').toString(),
      isFixed: map['is_fixed'] == true,
      isActive: map['is_active'] != false,
      isLocked: map['is_locked'] == true,
      isCloud: map['is_cloud'] == true,
      docId: map['doc_id']?.toString(),
    );
  }
  final String username;
  final String displayName;
  final String userType;
  final bool isFixed;
  final bool isActive;
  final bool isLocked;
  final bool isCloud;
  final String? docId;
}

class UserPermissionsCard extends ConsumerStatefulWidget {
  const UserPermissionsCard({
    required this.username,
    required this.displayName,
    required this.userType,
    required this.isFixedAccount,
    this.isActive = true,
    this.isLocked = false,
    super.key,
    this.isCloudUser = false,
    this.docId,
    this.onDeleted,
    this.onUpdated,
  });
  final String username;
  final String displayName;
  final String userType;
  final bool isFixedAccount;
  final bool isActive;
  final bool isLocked;
  final bool isCloudUser;
  final String? docId;
  final VoidCallback? onDeleted;
  final VoidCallback? onUpdated;

  @override
  ConsumerState<UserPermissionsCard> createState() =>
      _UserPermissionsCardState();
}

class _UserPermissionsCardState extends ConsumerState<UserPermissionsCard> {
  List<String> _perms = [];
  bool _loading = true;
  bool _savingPermissions = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final store = AuthLocalStore();
    final p = await store.getPermissions(widget.username);
    if (!mounted) return;
    setState(() {
      _perms = List<String>.from(p);
      _loading = false;
    });
  }

  Future<void> _savePermissions(List<String> nextPermissions) async {
    if (_savingPermissions) return;
    final previous = List<String>.from(_perms);
    setState(() {
      _perms = List<String>.from(nextPermissions);
      _savingPermissions = true;
    });

    try {
      final saved = await ref
          .read(authProvider.notifier)
          .updateUserPermissions(widget.username, _perms);
      if (!mounted) return;
      if (!saved) {
        throw StateError('تعذر حفظ الصلاحيات في السحابة');
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _perms = previous);
      SnackBarHelper.showError(
        context,
        'تعذر حفظ صلاحيات ${widget.username}: '
        '${e.toString().replaceFirst('Exception: ', '')}',
      );
    } finally {
      if (mounted) {
        setState(() => _savingPermissions = false);
      }
    }
  }

  Future<void> _openEditDialog() async {
    final formKey = GlobalKey<FormState>();
    final fullNameCtrl = TextEditingController(text: widget.displayName);
    final passwordCtrl = TextEditingController();
    final confirmCtrl = TextEditingController();
    String userType = widget.userType;
    final selectedPerms = List<String>.from(_perms);
    String? localError;
    bool saving = false;
    bool deleteRequested = false;

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (ctx, setDialog) {
            return AlertDialog(
              title: Text('تعديل مستخدم: ${widget.username}'),
              content: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── معلومات أساسية ──
                      const Text(
                        'المعلومات الأساسية',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: fullNameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'الاسم الكامل',
                          prefixIcon: Icon(Icons.person),
                        ),
                        validator: (v) =>
                            (v == null || v.trim().isEmpty) ? 'مطلوب' : null,
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        initialValue: selectedPerms.contains('all')
                            ? 'admin'
                            : userType,
                        decoration: const InputDecoration(
                          labelText: 'نوع المستخدم',
                          prefixIcon: Icon(Icons.badge),
                        ),
                        items: const [
                          DropdownMenuItem(
                            value: 'admin',
                            child: Text('مدير (كل الصلاحيات)'),
                          ),
                          DropdownMenuItem(
                            value: 'manager',
                            child: Text('مدير فرعي'),
                          ),
                          DropdownMenuItem(
                            value: 'supervisor',
                            child: Text('مشرف'),
                          ),
                          DropdownMenuItem(
                            value: 'accountant',
                            child: Text('محاسب'),
                          ),
                          DropdownMenuItem(
                            value: 'employee',
                            child: Text('موظف'),
                          ),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            setDialog(() {
                              userType = v;
                              selectedPerms.remove('all');
                              if (v == 'admin') {
                                selectedPerms
                                  ..clear()
                                  ..addAll(AuthLocalStore.permissionKeys);
                              } else if (selectedPerms.isEmpty) {
                                selectedPerms.add('dashboard');
                              }
                            });
                          }
                        },
                      ),
                      const SizedBox(height: 16),

                      // ── تغيير كلمة المرور ──
                      const Text(
                        'تغيير كلمة المرور (اختياري)',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: passwordCtrl,
                        decoration: const InputDecoration(
                          labelText: 'كلمة المرور الجديدة',
                          prefixIcon: Icon(Icons.lock),
                          hintText: 'اتركه فارغاً لعدم التغيير',
                        ),
                        obscureText: true,
                        validator: (v) {
                          if (v != null && v.isNotEmpty && v.length < 4) {
                            return 'أدخل 4 أرقام/رموز على الأقل';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 12),
                      TextFormField(
                        controller: confirmCtrl,
                        decoration: const InputDecoration(
                          labelText: 'تأكيد كلمة المرور',
                          prefixIcon: Icon(Icons.lock_outline),
                        ),
                        obscureText: true,
                        validator: (v) {
                          if (passwordCtrl.text.isNotEmpty &&
                              passwordCtrl.text != v) {
                            return 'كلمتا المرور غير متطابقتين';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 16),

                      // ── الصلاحيات ──
                      if (userType != 'admin') ...[
                        const Text(
                          'الصلاحيات',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _PermissionModuleEditor(
                          permissions: selectedPerms.toList(),
                          onChanged: (next) => setDialog(() {
                            selectedPerms
                              ..clear()
                              ..addAll(next);
                          }),
                        ),
                      ],
                      const SizedBox(height: 12),

                      // ── تحذير / رسالة ──
                      if (passwordCtrl.text.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.orange.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: Colors.orange),
                          ),
                          child: const Row(
                            children: [
                              Icon(
                                Icons.warning_amber,
                                color: Colors.orange,
                                size: 16,
                              ),
                              SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  'سيتم قطع الجلسة على الأجهزة الأخرى عند حفظ كلمة المرور',
                                  style: TextStyle(
                                    color: Colors.orange,
                                    fontSize: 12,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (localError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            localError!,
                            style: const TextStyle(color: Colors.red),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              actions: [
                // حذف
                if (!widget.isFixedAccount)
                  TextButton.icon(
                    onPressed: deleteRequested
                        ? null
                        : () async {
                            setDialog(() => deleteRequested = true);
                          },
                    icon: const Icon(Icons.delete, color: Colors.red),
                    label: const Text(
                      'حذف',
                      style: TextStyle(color: Colors.red),
                    ),
                  ),
                if (deleteRequested) ...[
                  TextButton(
                    onPressed: () => setDialog(() => deleteRequested = false),
                    child: const Text('إلغاء الحذف'),
                  ),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.red,
                    ),
                    onPressed: () async {
                      setDialog(() => saving = true);
                      try {
                        if (widget.username ==
                            ref.read(authProvider).currentUser?.username) {
                          setDialog(() {
                            saving = false;
                            deleteRequested = false;
                            localError = 'لا يمكن حذف الحساب المستخدم حالياً';
                          });
                          return;
                        }
                        final success = widget.isCloudUser
                            ? widget.docId == null
                                  ? false
                                  : await ref
                                        .read(authProvider.notifier)
                                        .deleteCloudUser(
                                          docId: widget.docId!,
                                          username: widget.username,
                                        )
                            : await ref
                                  .read(authProvider.notifier)
                                  .deleteLocalUser(username: widget.username);
                        if (mounted && context.mounted && success) {
                          Navigator.pop(dialogContext);
                          widget.onDeleted?.call();
                          SnackBarHelper.showSuccess(
                            context,
                            'تم حذف المستخدم ${widget.username}',
                          );
                        } else if (mounted && context.mounted) {
                          // ✅ (2026-09-07) failure path صريح — سابقاً كانت
                          // success=false (docId مفقود أو فشل كتابة محلي
                          // يُبتلع داخل deleteCloudUser) تُبقي saving=true
                          // والأزرار معطلة بلا أي رسالة = حوار متجمد.
                          setDialog(() {
                            saving = false;
                            deleteRequested = false;
                            localError =
                                'فشل حذف المستخدم — تحقق من الاتصال '
                                'وأعد المحاولة';
                          });
                        }
                      } catch (e) {
                        setDialog(() {
                          saving = false;
                          deleteRequested = false;
                          localError = 'فشل الحذف: $e';
                        });
                      }
                    },
                    child: saving
                        ? const SizedBox(
                            height: 16,
                            width: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text('تأكيد الحذف'),
                  ),
                ] else ...[
                  TextButton(
                    onPressed: saving
                        ? null
                        : () => Navigator.pop(dialogContext),
                    child: const Text('إلغاء'),
                  ),
                  ElevatedButton(
                    onPressed: saving
                        ? null
                        : () async {
                            if (!formKey.currentState!.validate()) {
                              return;
                            }
                            if (selectedPerms.isEmpty) {
                              setDialog(
                                () =>
                                    localError = 'اختر صلاحية واحدة على الأقل',
                              );
                              return;
                            }
                            setDialog(() {
                              saving = true;
                              localError = null;
                            });
                            try {
                              final success = widget.isCloudUser
                                  ? widget.docId == null
                                        ? false
                                        : await ref
                                              .read(authProvider.notifier)
                                              .updateCloudUser(
                                                username: widget.username,
                                                docId: widget.docId!,
                                                newFullName: fullNameCtrl.text
                                                    .trim(),
                                                newPassword:
                                                    passwordCtrl.text.isNotEmpty
                                                    ? passwordCtrl.text
                                                    : null,
                                                newUserType: userType,
                                                newPermissions:
                                                    userType == 'admin'
                                                    ? AuthLocalStore
                                                          .permissionKeys
                                                    : selectedPerms,
                                              )
                                  : await ref
                                        .read(authProvider.notifier)
                                        .updateLocalUser(
                                          username: widget.username,
                                          newFullName: fullNameCtrl.text.trim(),
                                          newPassword:
                                              passwordCtrl.text.isNotEmpty
                                              ? passwordCtrl.text
                                              : null,
                                          newUserType: userType,
                                          newPermissions: userType == 'admin'
                                              ? AuthLocalStore.permissionKeys
                                              : selectedPerms,
                                        );
                              if (mounted && context.mounted && success) {
                                Navigator.pop(dialogContext);
                                widget.onUpdated?.call();
                                SnackBarHelper.showSuccess(
                                  context,
                                  passwordCtrl.text.isNotEmpty
                                      ? 'تم تحديث بيانات ${widget.username} — سيتم قطع الجلسة على الأجهزة الأخرى'
                                      : 'تم تحديث بيانات ${widget.username}',
                                );
                              } else {
                                setDialog(() {
                                  saving = false;
                                  localError = 'فشل التحديث — تحقق من الاتصال';
                                });
                              }
                            } catch (e) {
                              setDialog(() {
                                saving = false;
                                localError = e.toString();
                              });
                            }
                          },
                    child: saving
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('حفظ التغييرات'),
                  ),
                ],
              ],
            );
          },
        );
      },
    );

    fullNameCtrl.dispose();
    passwordCtrl.dispose();
    confirmCtrl.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isAdminUser =
        widget.username == 'admin' || widget.userType.toLowerCase() == 'admin';
    final hintColor = Theme.of(context).hintColor;

    // ✅ (2026-09-17) بطاقة مدمجة: رأس (صورة رمزية + هوية + شارات) ثم
    // فاصل ثم صلاحيات مضغوطة — نفس منطق التحميل/الحفظ حرفياً.
    return Card(
      elevation: 1,
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 15,
                  backgroundColor: Theme.of(
                    context,
                  ).colorScheme.primaryContainer,
                  foregroundColor: Theme.of(
                    context,
                  ).colorScheme.onPrimaryContainer,
                  child: Text(
                    _initials(widget.displayName),
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '@${widget.username}',
                        style: TextStyle(fontSize: 11.5, color: hintColor),
                      ),
                    ],
                  ),
                ),
                if (widget.isCloudUser)
                  const _MiniBadge(
                    icon: Icons.cloud_done_outlined,
                    label: 'سحابي',
                    color: Colors.blue,
                  ),
                _MiniBadge(
                  icon: widget.isLocked
                      ? Icons.lock
                      : widget.isActive
                      ? Icons.check_circle
                      : Icons.block,
                  label: widget.isLocked
                      ? 'مقفل'
                      : widget.isActive
                      ? 'نشط'
                      : 'معطل',
                  color: widget.isLocked
                      ? Colors.orange
                      : widget.isActive
                      ? Colors.green
                      : Colors.red,
                ),
                _MiniBadge(
                  label: widget.userType.isEmpty
                      ? 'مستخدم'
                      : _typeLabel(widget.userType),
                  color: Colors.blueGrey,
                ),
                if (widget.isFixedAccount)
                  const Padding(
                    padding: EdgeInsets.only(right: 4),
                    child: Icon(
                      Icons.push_pin,
                      size: 13,
                      color: Colors.grey,
                    ),
                  ),
                // زر التعديل للمستخدمين غير الثابتين
                if (!widget.isFixedAccount)
                  IconButton(
                    icon: const Icon(Icons.edit_outlined, size: 17),
                    tooltip: 'تعديل',
                    visualDensity: VisualDensity.compact,
                    onPressed: _openEditDialog,
                  ),
              ],
            ),
            const Divider(height: 14),
            if (_loading || _savingPermissions)
              const Padding(
                padding: EdgeInsets.all(8),
                child: SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else ...[
              _PermissionModuleEditor(
                // المدير: عرض الأقسام كاملة وممنوحة (معطّلة) كما كان.
                permissions: isAdminUser
                    ? AuthLocalStore.permissionKeys
                    : _perms,
                enabled: !isAdminUser && !_savingPermissions,
                onChanged: (next) => unawaited(_savePermissions(next)),
              ),
              if (!isAdminUser)
                Row(
                  children: [
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        textStyle: const TextStyle(fontSize: 11.5),
                      ),
                      onPressed: _savingPermissions
                          ? null
                          : () => _savePermissions([
                              ...AuthLocalStore.permissionKeys,
                              ...PermissionCatalog.specialKeys,
                            ]),
                      icon: const Icon(Icons.done_all, size: 14),
                      label: const Text('تحديد الكل'),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        foregroundColor: Colors.red.shade700,
                        textStyle: const TextStyle(fontSize: 11.5),
                      ),
                      onPressed: _savingPermissions
                          ? null
                          : () => _savePermissions(const <String>[]),
                      icon: const Icon(Icons.clear, size: 14),
                      label: const Text('إزالة الكل'),
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// ✅ (2026-09-30) محرر صلاحيات مجمّع حسب القسم — بديل العرض المسطح
/// (65 شريحة مختلطة بلا ترتيب): كل قسم صف مستقل بأيقونة + زر «الكل»
/// + 4 عمليات دقيقة. التخزين مطابق تماماً (نفس المفاتيح النصية —
/// مطبّعة عبر withModuleGranted/withOperationToggled) — بلا أي ترحيل.
/// يُستخدم في بطاقة المستخدم وحِواري الإضافة والتعديل معاً.
class _PermissionModuleEditor extends StatelessWidget {
  const _PermissionModuleEditor({
    required this.permissions,
    required this.onChanged,
    this.enabled = true,
  });

  /// قائمة المفاتيح الحالية (قديمة «rooms» أو دقيقة «rooms.view»).
  final List<String> permissions;
  final ValueChanged<List<String>> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        for (final module in AuthLocalStore.permissionKeys)
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest.withValues(
                alpha: 0.35,
              ),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      _moduleIcon(module),
                      size: 16,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _moduleLabel(module),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const Spacer(),
                    FilterChip(
                      label: const Text(
                        'الكل',
                        style: TextStyle(fontSize: 11),
                      ),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      selected: AuthLocalStore.moduleFullyGranted(
                        permissions,
                        module,
                      ),
                      onSelected: enabled
                          ? (v) => onChanged(
                              AuthLocalStore.withModuleGranted(
                                permissions,
                                module,
                                v,
                              ),
                            )
                          : null,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final action in AuthLocalStore.operationPermissionKeys)
                      FilterChip(
                        label: Text(
                          AuthLocalStore.operationLabel(action),
                          style: const TextStyle(fontSize: 11),
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        selected:
                            permissions.contains(module) ||
                            permissions.contains('$module.$action'),
                        onSelected: enabled
                            ? (v) => onChanged(
                                AuthLocalStore.withOperationToggled(
                                  permissions,
                                  module,
                                  action,
                                  v,
                                ),
                              )
                            : null,
                      ),
                    // عمليات خاصة حساسة (إلغاء دفعة/خصم/سداد/سلفة/
                    // إنجاز/مغادرة): منح صريح فقط — مفتاح القسم
                    // القديم وزر «الكل» لا يمنحانها، فتحديدها هنا
                    // بالمفتاح الصريح وحده.
                    for (final action
                        in PermissionCatalog.specialActions[module] ??
                            const <PermissionAction>[])
                      FilterChip(
                        label: Text(
                          action.label,
                          style: const TextStyle(fontSize: 11),
                        ),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        selected: permissions.contains(
                          '$module.${action.key}',
                        ),
                        onSelected: enabled
                            ? (v) => onChanged(
                                AuthLocalStore.withOperationToggled(
                                  permissions,
                                  module,
                                  action.key,
                                  v,
                                ),
                              )
                            : null,
                      ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }
}

/// أيقونة كل قسم (filled classics — أسماء مستقرة عبر إصدارات Flutter).
IconData _moduleIcon(String key) {
  switch (key) {
    case 'dashboard':
      return Icons.dashboard;
    case 'rooms':
      return Icons.hotel;
    case 'bookings':
      return Icons.book_online;
    case 'payments':
      return Icons.payments;
    case 'debts':
      return Icons.credit_card;
    case 'employees':
      return Icons.people;
    case 'expenses':
      return Icons.receipt_long;
    case 'finance':
      return Icons.account_balance;
    case 'reports':
      return Icons.assessment;
    case 'notes':
      return Icons.note;
    case 'information':
      return Icons.info;
    case 'settings':
      return Icons.settings;
    case 'inventory':
      return Icons.inventory_2;
    default:
      return Icons.key;
  }
}

/// شارة مدمجة (بديل Chip الأقل كثافة) — أيقونة اختيارية + نص 10.5px.
class _MiniBadge extends StatelessWidget {
  const _MiniBadge({required this.label, required this.color, this.icon});

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(left: 4),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 10.5, color: color),
            const SizedBox(width: 2),
          ],
          Text(
            label,
            style: TextStyle(fontSize: 10.5, color: color),
          ),
        ],
      ),
    );
  }
}

/// الأحرف الأولى من الاسم (آمن للعربية عبر حزم characters — مجموعة
/// الكتابة الأولى من أول كلمة).
String _initials(String? name) {
  final trimmed = name?.trim() ?? '';
  if (trimmed.isEmpty) return '؟';
  final firstWord = trimmed.split(RegExp(r'\s+')).first;
  final chars = firstWord.characters.toList();
  return chars.isEmpty ? '؟' : chars.first;
}

String _moduleLabel(String key) {
  switch (key) {
    case 'dashboard':
      return 'لوحة التحكم';
    case 'rooms':
      return 'الغرف';
    case 'bookings':
      return 'الحجوزات';
    case 'payments':
      return 'المدفوعات';
    case 'debts':
      return 'الديون';
    case 'employees':
      return 'الموظفون';
    case 'expenses':
      return 'المصروفات';
    case 'finance':
      return 'المالية';
    case 'reports':
      return 'التقارير';
    case 'notes':
      return 'الملاحظات';
    case 'information':
      return 'المعلومية';
    case 'settings':
      return 'الإعدادات';
    case 'inventory':
      return 'المخزون';
    default:
      return key;
  }
}

String _typeLabel(String type) {
  switch (type) {
    case 'admin':
      return 'مدير';
    case 'manager':
      return 'مدير فرعي';
    case 'supervisor':
      return 'مشرف';
    case 'accountant':
      return 'محاسب';
    case 'employee':
      return 'موظف';
    default:
      return type;
  }
}
