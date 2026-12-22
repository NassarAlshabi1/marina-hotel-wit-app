package com.marina.marina

import android.content.Context
import android.content.pm.PackageManager
import androidx.test.core.app.ApplicationProvider
import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.di.EncryptedSharedPreferencesManager
import com.marina.marina.di.SecretValueCodec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.xmlpull.v1.XmlPullParser
import retrofit2.http.Header
import retrofit2.http.Query

/**
 * رجوع تدقيق 2026-12-20 بنود 3/4/12/24: cleartext ممنوع، قاعدة
 * البيانات وDataStore خارج Auto Backup ونقل الجهاز، READ_CONTACTS
 * معلن والأذونات الميتة محذوفة، مساعد Cloudflare بلا مفتاح على الجهاز،
 * وتراجع Keystore للصريح يختم علم صحة بدل الصمت.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class SecurityConfigAuditTest {

    private val context: Context get() = ApplicationProvider.getApplicationContext()

    private fun excludes(xmlRes: Int): List<Pair<String?, String?>> {
        val parser = context.resources.getXml(xmlRes)
        val result = mutableListOf<Pair<String?, String?>>()
        var event = parser.eventType
        while (event != XmlPullParser.END_DOCUMENT) {
            if (event == XmlPullParser.START_TAG && parser.name == "exclude") {
                result += parser.getAttributeValue(null, "domain") to
                    parser.getAttributeValue(null, "path")
            }
            event = parser.next()
        }
        return result
    }

    @Test
    fun backupRulesExcludeDatabaseAndDataStore() {
        for (res in listOf(com.a.a.R.xml.backup_rules, com.a.a.R.xml.data_extraction_rules)) {
            val excluded = excludes(res)
            assertTrue(excluded.contains("database" to "marina_hotel.db"))
            assertTrue(excluded.contains("database" to "marina_hotel.db-wal"))
            assertTrue(
                excluded.contains(
                    "file" to "datastore/marina_sync_prefs.preferences_pb"
                )
            )
            assertTrue(excluded.contains("sharedpref" to "marina_secure_prefs.xml"))
        }
        // data_extraction_rules: الاستبعادات في cloud-backup وdevice-transfer معًا.
        assertTrue(excludes(com.a.a.R.xml.data_extraction_rules).size >= 24)
    }

    @Test
    fun networkSecurityConfigForbidsCleartext() {
        val parser = context.resources.getXml(com.a.a.R.xml.network_security_config)
        var event = parser.eventType
        var sawBaseConfig = false
        while (event != XmlPullParser.END_DOCUMENT) {
            if (event == XmlPullParser.START_TAG) {
                assertFalse(
                    "لا domain-config يسمح بـcleartext",
                    parser.getAttributeValue(null, "cleartextTrafficPermitted") == "true"
                )
                if (parser.name == "base-config") {
                    sawBaseConfig = true
                    assertEquals(
                        "false",
                        parser.getAttributeValue(null, "cleartextTrafficPermitted")
                    )
                }
            }
            event = parser.next()
        }
        assertTrue(sawBaseConfig)
    }

    @Test
    fun manifestDeclaresContactsAndDropsDeadPermissions() {
        val info = context.packageManager.getPackageInfo(
            context.packageName, PackageManager.GET_PERMISSIONS
        )
        val permissions = info.requestedPermissions?.toList().orEmpty()
        assertTrue(permissions.contains("android.permission.READ_CONTACTS"))
        assertTrue(permissions.contains("android.permission.POST_NOTIFICATIONS"))
        assertFalse(permissions.contains("android.permission.ACCESS_WIFI_STATE"))
        assertFalse(permissions.contains("android.permission.READ_EXTERNAL_STORAGE"))
    }

    @Test
    fun aiAssistantUsesWorkerEndpointWithoutDeviceApiKey() {
        // مساعد Cloudflare: نقطة الـWorker نفسها، بلا ترويسة مفتاح
        // API على الجهاز (أُلغي مفتاح Gemini) وبلا معاملات رابط.
        val method = CloudflareWorkerApi::class.java.methods.single { it.name == "aiQuery" }
        val post = method.annotations.filterIsInstance<retrofit2.http.POST>().single()
        assertEquals("/api/ai/query", post.value)
        val annotations = method.parameterAnnotations.flatMap { it.toList() }
        assertFalse(annotations.any { it is Header })
        assertFalse(annotations.any { it is Query })
        assertFalse("cf_d1_api_token" in EncryptedSharedPreferencesManager.SECRET_KEYS)
    }

    @Test
    fun plaintextFallbackSetsKeystoreHealthFlag() {
        context.getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
            .edit().clear().commit()
        val manager = EncryptedSharedPreferencesManager(context)
        assertEquals(0L, manager.plaintextFallbackAtMs)
        manager.saveString("cf_d1_api_token", "synthetic-key")
        if (manager.isKeystoreAvailable()) {
            // Keystore يعمل: القيمة مشفرة ولا علم تراجع.
            val raw = context
                .getSharedPreferences("marina_secure_prefs", Context.MODE_PRIVATE)
                .getString("cf_d1_api_token", null)
            assertTrue(raw != null && SecretValueCodec.isEncrypted(raw))
            assertEquals(0L, manager.plaintextFallbackAtMs)
        } else {
            // لا Keystore (بيئة اختبار/عطل): صريح لكن مختوم بعلم صحة.
            assertTrue(manager.plaintextFallbackAtMs > 0L)
            assertTrue(manager.keystoreDegraded)
            assertEquals("synthetic-key", manager.getString("cf_d1_api_token"))
        }
    }
}
