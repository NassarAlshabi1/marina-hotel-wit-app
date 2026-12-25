package com.marina.marina.di

import androidx.datastore.core.CorruptionException
import androidx.datastore.core.DataStore
import androidx.datastore.preferences.core.PreferenceDataStoreFactory
import androidx.datastore.preferences.core.Preferences
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.preferencesOf
import androidx.datastore.preferences.core.stringPreferencesKey
import java.io.File
import java.io.IOException
import java.nio.file.Files
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * فساد DataStore لا يقفل التطبيق: الملف الفاسد يُستبدل بتفضيلات
 * فارغة مسجّلة (افتراضيات أول تشغيل — لا جلسة ولا صلاحيات ولا
 * مدير افتراضي)، ويبقى المخزن قابلًا للكتابة بعدها، وأعطال قراءة
 * IOException تعود فارغة بينما تمر العيوب البرمجية كما هي.
 * Room/outbox خارج هذا المسار تمامًا فلا تُمس.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class DataStoreCorruptionTest {

    @Test
    fun handlerReturnsEmptyPreferencesAndReports() = runBlocking {
        val reported = mutableListOf<Pair<String, CorruptionException>>()
        val handler = safePreferencesCorruptionHandler("backup_settings") { name, error ->
            reported += name to error
        }
        val recovered = handler.handleCorruption(CorruptionException("truncated"))
        assertTrue(
            "الافتراضي فارغ تمامًا — لا مفاتيح جلسة/صلاحيات",
            recovered.asMap().isEmpty()
        )
        assertEquals(listOf("backup_settings"), reported.map { it.first })
        assertEquals("truncated", reported.single().second.message)
    }

    @Test
    fun corruptFileIsReplacedAndStoreUsableAgain() = runBlocking {
        val dir = Files.createTempDirectory("datastore-corruption").toFile()
        try {
            val file = File(dir, "blacklist_alerts.preferences_pb")
            file.writeBytes("not-a-protobuf{{{".toByteArray())
            val reported = mutableListOf<String>()
            val store = PreferenceDataStoreFactory.create(
                corruptionHandler = safePreferencesCorruptionHandler("blacklist_alerts") { name, _ ->
                    reported += name
                },
                produceFile = { file }
            )
            // الإقلاع: قراءة أولى لا ترمي وتعود فارغة، والفساد سُجّل.
            assertTrue(store.safePreferencesData("blacklist_alerts").first().asMap().isEmpty())
            assertEquals(listOf("blacklist_alerts"), reported)
            // الكتابة بعد الاستبدال تنجح وتُقرأ — المخزن تعافى فعليًا.
            val key = stringPreferencesKey("alerts_json_v2")
            store.edit { it[key] = "[]" }
            assertEquals("[]", store.data.first()[key])
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun ioReadFailureEmitsEmptyPreferencesAndReports() = runBlocking {
        val reported = mutableListOf<String>()
        val broken = fakeStore(flow { throw IOException("disk gone") })
        val recovered = broken.safePreferencesData("cf_d1_backup_settings") { name, _ ->
            reported += name
        }.first()
        assertTrue(recovered.asMap().isEmpty())
        assertEquals(listOf("cf_d1_backup_settings"), reported)
    }

    @Test
    fun ioFailureDoesNotEndLongCollectorLaterUpdatesArrive() = runBlocking {
        // عطل IO عابر ثم تعافٍ: المجمّع الطويل يرى الفارغ أولاً ثم
        // التحديث اللاحق، لا ينتهي التدفق عند أول خطأ.
        val key = stringPreferencesKey("alerts_json_v2")
        var attempts = 0
        val flaky = fakeStore(flow {
            attempts++
            if (attempts == 1) throw IOException("transient")
            emit(preferencesOf(key to "[1]"))
        })
        val seen = flaky.safePreferencesData("blacklist_alerts", retryDelayMillis = 0L) { _, _ -> }
            .take(2).toList()
        assertTrue(seen[0].asMap().isEmpty())
        assertEquals("[1]", seen[1][key])
        assertEquals(2, attempts)
    }

    @Test
    fun nonIoFailurePropagatesUnchanged() = runBlocking {
        val broken = fakeStore(flow { throw IllegalStateException("bug") })
        try {
            broken.safePreferencesData("marina_sync_prefs") { _, _ ->
                fail("لا تسجيل لعيب برمجي كأنه عطل قراءة")
            }.first()
            fail("العيب البرمجي يجب أن يمر لا أن يُخفى بافتراضيات")
        } catch (expected: IllegalStateException) {
            assertEquals("bug", expected.message)
        }
    }

    private fun fakeStore(dataFlow: Flow<Preferences>): DataStore<Preferences> =
        object : DataStore<Preferences> {
            override val data: Flow<Preferences> = dataFlow
            override suspend fun updateData(
                transform: suspend (t: Preferences) -> Preferences
            ): Preferences = error("unused")
        }
}
