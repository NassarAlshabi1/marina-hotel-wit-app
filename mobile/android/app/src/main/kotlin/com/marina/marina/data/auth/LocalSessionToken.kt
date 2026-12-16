package com.marina.marina.data.auth

/**
 * توكنات جلسة محلية (ليست JWT خادمية): الحساب المدمج الثابت
 * ([LocalAdminAuth.LOCAL_ADMIN_TOKEN] كما هو بلا تغيير) وحسابات
 * `app_users` التي تدخل محلياً بلا شبكة.
 *
 * مسارات المزامنة/الواقع الفوري يجب ألا ترسل هذه التوكنات Bearer
 * للـWorker (401 حتمي) — [isLocal] هو الفحص الموحّد لذلك، والمزامنة
 * تسجّل دخولها الخدمي الكسول كما تفعل اليوم مع الحساب المدمج.
 */
object LocalSessionToken {

    private const val APP_USER_PREFIX = "local:app-user:"

    /** توكن جلسة حساب `app_users` بهوية UUID (لا id رقمي). */
    fun forAppUser(localUuid: String): String = APP_USER_PREFIX + localUuid

    fun isAppUserToken(token: String?): Boolean =
        token?.startsWith(APP_USER_PREFIX) == true && token.length > APP_USER_PREFIX.length

    /** أي توكن محلي: مدمج ثابت أو حساب app_users. */
    fun isLocal(token: String?): Boolean =
        LocalAdminAuth.isLocalAdminToken(token) || isAppUserToken(token)
}
