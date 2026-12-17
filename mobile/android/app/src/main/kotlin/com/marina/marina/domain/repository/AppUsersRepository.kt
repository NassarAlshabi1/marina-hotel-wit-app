package com.marina.marina.domain.repository

import com.marina.marina.domain.model.AppUserAccount
import kotlinx.coroutines.flow.Flow

/** نتيجة محاولة دخول محلي بحساب `app_users` (قبل/بدل مسار Worker). */
sealed interface LocalAppUserAuth {
    /** نجاح: الحساب نشط وكلمة المرور مطابقة — جلسة محلية بصلاحياته الفعلية. */
    data class Success(val account: AppUserAccount) : LocalAppUserAuth

    /** لا حساب محلي بهذا الاسم — جرّب مسار Worker كما اليوم. */
    data object NotFound : LocalAppUserAuth

    /** الحساب موجود لكن كلمة المرور لا تطابق محلياً — جرّب Worker (قد يكون حسابه). */
    data object InvalidPassword : LocalAppUserAuth

    /** الحساب معطّل محلياً — يُرفض ولا يُجرَّب Worker باسم الحساب نفسه. */
    data object Disabled : LocalAppUserAuth
}

/**
 * مستخدمو التطبيق والصلاحيات فوق جدول `app_users` المتزامن أصلاً —
 * نظير قسم Dart `settings_users.dart`/`auth_local_store.dart`:
 * إنشاء/تعديل/حذف ناعم/تعطيل-تفعيل/مصفوفة صلاحيات حية الحفظ، كل
 * تغيير ذرّي مع outbox enqueue بهوية UUID، و`credentials_version`
 * يزيد عند تغيير كلمة المرور/النوع/الصلاحيات/التعطيل.
 *
 * الأخطاء [com.marina.marina.domain.model.AppUserException] برسائل
 * عربية جاهزة للعرض. [currentUsername] اسم حساب الجلسة الحالية
 * لحمايات «لا حذف/تعطيل/تخفيض الحساب الحالي وآخر مدير نشط».
 */
interface AppUsersRepository {

    /** كل الحسابات غير المحذوفة (بلا المدمج الثابت — تعرضه الواجهة بطاقة مقفلة). */
    fun observeAccounts(): Flow<List<AppUserAccount>>

    suspend fun create(
        fullName: String,
        username: String,
        password: String,
        confirmPassword: String,
        userType: String,
        permissions: Set<String>
    ): AppUserAccount

    /** تعديل حوار Dart: اسم/نوع/صلاحيات + كلمة مرور اختيارية (فارغة = بلا تغيير). */
    suspend fun update(
        localUuid: String,
        fullName: String,
        userType: String,
        permissions: Set<String>,
        newPassword: String,
        confirmPassword: String,
        currentUsername: String?
    ): AppUserAccount

    /** حفظ مصفوفة البطاقة الحية (تبديل واحد أو إزالة الكل لغير المدير). */
    suspend fun updatePermissions(
        localUuid: String,
        permissions: Set<String>,
        currentUsername: String?
    ): AppUserAccount

    suspend fun setActive(
        localUuid: String,
        active: Boolean,
        currentUsername: String?
    ): AppUserAccount

    /** حذف ناعم (tombstone) + outbox delete — لا حذف فيزيائي. */
    suspend fun delete(localUuid: String, currentUsername: String?)

    /**
     * دخول محلي بلا شبكة: حساب نشط غير محذوف بتحقق PBKDF2 (ونص صريح
     * legacy مع ترحيل hash عند النجاح كما في Dart)، وتحديث `last_login`.
     */
    suspend fun authenticate(username: String, password: String): LocalAppUserAuth

    /**
     * حساب حيّ بالـUUID لفحص استعادة الجلسة (وجود/نشاط/
     * credentials_version) — null إن غاب أو حُذف ناعماً. الهوية
     * UUID حصراً، لا id رقمي.
     */
    suspend fun accountByUuid(localUuid: String): AppUserAccount?
}
