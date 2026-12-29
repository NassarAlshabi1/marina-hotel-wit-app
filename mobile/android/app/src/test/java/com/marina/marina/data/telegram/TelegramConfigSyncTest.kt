package com.marina.marina.data.telegram

import com.marina.marina.data.remote.CloudflareWorkerApi
import com.marina.marina.data.remote.WorkerTelegramConfigRequest
import com.marina.marina.data.remote.WorkerTelegramConfigResponse
import java.io.IOException
import java.lang.reflect.Proxy
import kotlinx.coroutines.runBlocking
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import retrofit2.Call
import retrofit2.Response

class TelegramConfigSyncTest {

    // قيم وهمية فقط لاختبار المنطق، ليست اعتمادات حقيقية.
    private val fakeCredentials = TelegramCredentials(
        botToken = "123456:ABC_def-123",
        chatId = "-1001234567890"
    )

    private class FakeStore : TelegramConfigLocalStore {
        var stored: TelegramCredentials? = null
        var pendingUpload = false
        var pendingDelete = false
        var clearSucceeds = true
        var dismissed = false
        val fetched = mutableMapOf<String, Boolean>()

        override fun credentials(): TelegramCredentials? = stored

        override fun hasFetchedConfig(accountId: String): Boolean =
            fetched.containsKey(accountId)

        override fun isServerConfigAbsent(accountId: String): Boolean =
            fetched[accountId] == true

        override fun markConfigFetched(
            accountId: String,
            serverAbsent: Boolean
        ): Boolean {
            fetched[accountId] = serverAbsent
            return true
        }

        override fun saveFromServer(
            credentials: TelegramCredentials,
            accountId: String
        ): TelegramSaveResult {
            stored = credentials
            pendingUpload = false
            pendingDelete = false
            fetched[accountId] = false
            return TelegramSaveResult.SAVED
        }

        override fun saveLocal(
            botToken: String,
            chatId: String,
            accountId: String?
        ): TelegramSaveResult {
            if (!TelegramCredentialValidator.isValidToken(botToken)) {
                return TelegramSaveResult.INVALID_TOKEN
            }
            if (!TelegramCredentialValidator.isValidChatId(chatId)) {
                return TelegramSaveResult.INVALID_CHAT_ID
            }
            stored = TelegramCredentials(botToken, chatId)
            pendingUpload = true
            pendingDelete = false
            if (!accountId.isNullOrBlank()) fetched[accountId] = false
            return TelegramSaveResult.SAVED
        }

        override fun hasPendingUpload(): Boolean = pendingUpload

        override fun markUploadCompleted(
            accountId: String,
            uploaded: TelegramCredentials
        ): Boolean {
            val current = stored ?: return false
            if (current.botToken != uploaded.botToken ||
                current.chatId != uploaded.chatId
            ) {
                return false
            }
            pendingUpload = false
            pendingDelete = false
            fetched[accountId] = false
            return true
        }

        override fun hasPendingDelete(): Boolean = pendingDelete

        override fun clearForPendingDelete(accountId: String): Boolean {
            if (!clearSucceeds) return false
            stored = null
            pendingUpload = false
            pendingDelete = true
            dismissed = true
            if (accountId.isNotBlank()) fetched[accountId] = false
            return true
        }

        override fun markDeleteCompleted(accountId: String): Boolean {
            if (stored != null) return false
            pendingDelete = false
            pendingUpload = false
            dismissed = true
            if (accountId.isNotBlank()) fetched[accountId] = true
            return true
        }

        override fun shouldPromptOnFirstRun(
            accountId: String,
            canManageTelegram: Boolean
        ): Boolean = !pendingDelete && TelegramPromptPolicy.shouldPrompt(
            canManageTelegram = canManageTelegram,
            fetchedForAccount = hasFetchedConfig(accountId),
            serverAbsent = isServerConfigAbsent(accountId),
            dismissed = dismissed,
            configured = isConfigured()
        )
    }

    private class FakeGateway(
        fetchResults: List<TelegramConfigGatewayResult>,
        uploadResults: List<TelegramConfigGatewayResult> = emptyList(),
        deleteResults: List<TelegramConfigGatewayResult> = emptyList()
    ) : TelegramConfigGateway {
        private val fetchQueue = ArrayDeque(fetchResults)
        private val uploadQueue = ArrayDeque(uploadResults)
        private val deleteQueue = ArrayDeque(deleteResults)
        var fetchCount = 0
        var uploadCount = 0
        var deleteCount = 0
        var lastUploaded: TelegramCredentials? = null
        var onDelete: (() -> Unit)? = null

        override suspend fun fetch(): TelegramConfigGatewayResult {
            fetchCount++
            return fetchQueue.removeFirst()
        }

        override suspend fun upload(
            credentials: TelegramCredentials
        ): TelegramConfigGatewayResult {
            uploadCount++
            lastUploaded = credentials
            return uploadQueue.removeFirst()
        }

        override suspend fun delete(): TelegramConfigGatewayResult {
            deleteCount++
            onDelete?.invoke()
            return deleteQueue.removeFirst()
        }
    }

    @Test
    fun `employee fetches once and config then works locally`() = runBlocking {
        val store = FakeStore()
        val gateway = FakeGateway(
            listOf(TelegramConfigGatewayResult.Configured(fakeCredentials))
        )
        val coordinator = TelegramConfigSyncCoordinator(store, gateway)
        val employee = telegramAccountId("employee-uuid", "employee")

        assertEquals(
            TelegramConfigFetchOutcome.CONFIGURED_FROM_SERVER,
            coordinator.ensureFetchedOnce(employee, canManageConfig = false)
        )
        assertTrue(store.isConfigured())
        assertFalse(store.shouldPromptOnFirstRun(employee, canManageTelegram = false))

        // مرة واحدة لهذا الحساب: لا GET ثانٍ.
        assertEquals(
            TelegramConfigFetchOutcome.LOCAL_PRESENT,
            coordinator.ensureFetchedOnce(employee, canManageConfig = false)
        )
        assertEquals(1, gateway.fetchCount)

        // حساب آخر على التثبيت نفسه لا يجلب فوق إعداد محلي قائم.
        val admin = telegramAccountId(null, "admin")
        assertEquals(
            TelegramConfigFetchOutcome.LOCAL_PRESENT,
            coordinator.ensureFetchedOnce(admin, canManageConfig = true)
        )
        assertEquals(1, gateway.fetchCount)
        assertTrue(store.hasFetchedConfig(admin))
    }

    @Test
    fun `server absent prompts admin only after that account fetches`() =
        runBlocking {
            val store = FakeStore()
            val gateway = FakeGateway(
                listOf(
                    TelegramConfigGatewayResult.Absent,
                    TelegramConfigGatewayResult.Absent
                )
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val employee = telegramAccountId("employee-uuid", "employee")
            val admin = telegramAccountId(null, "admin")

            assertEquals(
                TelegramConfigFetchOutcome.SERVER_ABSENT,
                coordinator.ensureFetchedOnce(employee, canManageConfig = false)
            )
            assertFalse(store.shouldPromptOnFirstRun(employee, canManageTelegram = false))
            // المدير حساب مختلف: لا حوار قبل جلبه هو مرة واحدة.
            assertFalse(store.shouldPromptOnFirstRun(admin, canManageTelegram = true))

            assertEquals(
                TelegramConfigFetchOutcome.SERVER_ABSENT,
                coordinator.ensureFetchedOnce(admin, canManageConfig = true)
            )
            assertTrue(store.shouldPromptOnFirstRun(admin, canManageTelegram = true))
            assertFalse(store.shouldPromptOnFirstRun(admin, canManageTelegram = false))

            // لا جلب متكرر بعد إتمام أي حساب.
            assertEquals(
                TelegramConfigFetchOutcome.SERVER_ABSENT,
                coordinator.ensureFetchedOnce(admin, canManageConfig = true)
            )
            assertEquals(2, gateway.fetchCount)
        }

    @Test
    fun `failure and unavailable do not mark completion and retry later`() =
        runBlocking {
            val store = FakeStore()
            val gateway = FakeGateway(
                listOf(
                    TelegramConfigGatewayResult.Failure,
                    TelegramConfigGatewayResult.Unavailable,
                    TelegramConfigGatewayResult.Configured(fakeCredentials)
                )
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val employee = telegramAccountId("employee-uuid", "employee")

            assertEquals(
                TelegramConfigFetchOutcome.RETRYABLE_FAILURE,
                coordinator.ensureFetchedOnce(employee, canManageConfig = false)
            )
            assertFalse(store.hasFetchedConfig(employee))
            assertFalse(store.shouldPromptOnFirstRun(employee, canManageTelegram = true))

            assertEquals(
                TelegramConfigFetchOutcome.UNAVAILABLE,
                coordinator.ensureFetchedOnce(employee, canManageConfig = false)
            )
            assertFalse(store.hasFetchedConfig(employee))

            assertEquals(
                TelegramConfigFetchOutcome.CONFIGURED_FROM_SERVER,
                coordinator.ensureFetchedOnce(employee, canManageConfig = false)
            )
            assertTrue(store.hasFetchedConfig(employee))
            assertEquals(3, gateway.fetchCount)
        }

    @Test
    fun `only admin saves and uploads pending config`() = runBlocking {
        val store = FakeStore()
        val gateway = FakeGateway(
            fetchResults = emptyList(),
            uploadResults = listOf(
                TelegramConfigGatewayResult.Configured(fakeCredentials)
            )
        )
        val coordinator = TelegramConfigSyncCoordinator(store, gateway)
        val employee = telegramAccountId("employee-uuid", "employee")
        val admin = telegramAccountId(null, "admin")

        assertNull(
            coordinator.saveLocalAsManager(
                employee,
                canManageConfig = false,
                botToken = fakeCredentials.botToken,
                chatId = fakeCredentials.chatId
            )
        )
        assertFalse(store.isConfigured())

        assertEquals(
            TelegramSaveResult.SAVED,
            coordinator.saveLocalAsManager(
                admin,
                canManageConfig = true,
                botToken = fakeCredentials.botToken,
                chatId = fakeCredentials.chatId
            )
        )
        assertTrue(store.hasPendingUpload())

        // الموظف يستعمل المحلي ولا يرفعه ولا يعدّله.
        assertEquals(
            TelegramConfigFetchOutcome.LOCAL_PRESENT,
            coordinator.ensureFetchedOnce(employee, canManageConfig = false)
        )
        assertEquals(0, gateway.uploadCount)
        assertEquals(
            TelegramConfigUploadOutcome.NOT_MANAGER,
            coordinator.uploadPendingAsManager(employee, canManageConfig = false)
        )
        assertEquals(0, gateway.uploadCount)

        assertEquals(
            TelegramConfigFetchOutcome.PENDING_UPLOAD_UPLOADED,
            coordinator.ensureFetchedOnce(admin, canManageConfig = true)
        )
        assertEquals(1, gateway.uploadCount)
        assertEquals(fakeCredentials.botToken, gateway.lastUploaded?.botToken)
        assertFalse(store.hasPendingUpload())
    }

    @Test
    fun `upload unavailable keeps pending for later admin retry`() =
        runBlocking {
            val store = FakeStore()
            val gateway = FakeGateway(
                fetchResults = emptyList(),
                uploadResults = listOf(
                    TelegramConfigGatewayResult.Unavailable,
                    TelegramConfigGatewayResult.Configured(fakeCredentials)
                )
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val admin = telegramAccountId(null, "admin")
            coordinator.saveLocalAsManager(
                admin,
                canManageConfig = true,
                botToken = fakeCredentials.botToken,
                chatId = fakeCredentials.chatId
            )

            assertEquals(
                TelegramConfigUploadOutcome.UNAVAILABLE,
                coordinator.uploadPendingAsManager(admin, canManageConfig = true)
            )
            assertTrue(store.hasPendingUpload())
            assertTrue(store.isConfigured())

            assertEquals(
                TelegramConfigUploadOutcome.UPLOADED,
                coordinator.uploadPendingAsManager(admin, canManageConfig = true)
            )
            assertFalse(store.hasPendingUpload())
        }

    @Test
    fun `manager delete clears locally before server delete confirms`() =
        runBlocking {
            val store = FakeStore()
            store.stored = fakeCredentials
            val gateway = FakeGateway(
                fetchResults = emptyList(),
                deleteResults = listOf(TelegramConfigGatewayResult.Absent)
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val manager = telegramAccountId(null, "manager")
            var localClearedCallback = false
            // لحظة إرسال DELETE: المحلي مُسح والتعليق قائم أصلًا.
            gateway.onDelete = {
                assertFalse(store.isConfigured())
                assertTrue(store.hasPendingDelete())
                assertTrue(localClearedCallback)
            }

            assertEquals(
                TelegramConfigDeleteOutcome.DELETED,
                coordinator.deleteAsManager(
                    manager,
                    canManageConfig = true,
                    onLocalCleared = { localClearedCallback = true }
                )
            )
            assertEquals(1, gateway.deleteCount)
            assertFalse(store.isConfigured())
            assertFalse(store.hasPendingDelete())
            assertTrue(store.isServerConfigAbsent(manager))
            assertFalse(store.shouldPromptOnFirstRun(manager, canManageTelegram = true))
        }

    @Test
    fun `failed delete stays pending and is never refetched or revived`() =
        runBlocking {
            val store = FakeStore()
            store.stored = fakeCredentials
            val gateway = FakeGateway(
                // لو جُلب أثناء التعليق لعاد هذا الإعداد محليًا.
                fetchResults = listOf(
                    TelegramConfigGatewayResult.Configured(fakeCredentials)
                ),
                deleteResults = listOf(
                    TelegramConfigGatewayResult.Failure,
                    TelegramConfigGatewayResult.Unavailable,
                    TelegramConfigGatewayResult.Absent
                )
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val manager = telegramAccountId(null, "manager")
            val employee = telegramAccountId("employee-uuid", "employee")

            assertEquals(
                TelegramConfigDeleteOutcome.PENDING_DELETE,
                coordinator.deleteAsManager(manager, canManageConfig = true)
            )
            assertFalse(store.isConfigured())
            assertTrue(store.hasPendingDelete())

            // الموظف لا يُكمل الحذف ولا يجلب فوقه.
            assertEquals(
                TelegramConfigFetchOutcome.PENDING_DELETE,
                coordinator.ensureFetchedOnce(employee, canManageConfig = false)
            )
            assertEquals(0, gateway.fetchCount)
            assertEquals(1, gateway.deleteCount)
            assertFalse(store.isConfigured())

            // 503 عند إعادة المدير: يبقى معلّقًا بلا جلب.
            assertEquals(
                TelegramConfigFetchOutcome.UNAVAILABLE,
                coordinator.ensureFetchedOnce(manager, canManageConfig = true)
            )
            assertTrue(store.hasPendingDelete())
            assertEquals(0, gateway.fetchCount)
            assertFalse(store.isConfigured())

            // نجاح لاحق يغلق التعليق ويعلّم غياب الخادم.
            assertEquals(
                TelegramConfigFetchOutcome.SERVER_ABSENT,
                coordinator.ensureFetchedOnce(manager, canManageConfig = true)
            )
            assertFalse(store.hasPendingDelete())
            assertTrue(store.isServerConfigAbsent(manager))
            assertEquals(0, gateway.fetchCount)
            assertFalse(store.isConfigured())
            assertFalse(store.shouldPromptOnFirstRun(manager, canManageTelegram = true))
        }

    @Test
    fun `employee cannot delete and local clear failure sends nothing`() =
        runBlocking {
            val store = FakeStore()
            store.stored = fakeCredentials
            val gateway = FakeGateway(fetchResults = emptyList())
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val employee = telegramAccountId("employee-uuid", "employee")
            val manager = telegramAccountId(null, "manager")

            assertEquals(
                TelegramConfigDeleteOutcome.NOT_MANAGER,
                coordinator.deleteAsManager(employee, canManageConfig = false)
            )
            assertTrue(store.isConfigured())
            assertFalse(store.hasPendingDelete())
            assertEquals(0, gateway.deleteCount)

            store.clearSucceeds = false
            assertEquals(
                TelegramConfigDeleteOutcome.LOCAL_CLEAR_FAILED,
                coordinator.deleteAsManager(manager, canManageConfig = true)
            )
            assertTrue(store.isConfigured())
            assertEquals(0, gateway.deleteCount)
        }

    @Test
    fun `new manager save supersedes pending delete and uploads`() =
        runBlocking {
            val store = FakeStore()
            store.stored = fakeCredentials
            val gateway = FakeGateway(
                fetchResults = emptyList(),
                uploadResults = listOf(
                    TelegramConfigGatewayResult.Configured(fakeCredentials)
                ),
                deleteResults = listOf(TelegramConfigGatewayResult.Failure)
            )
            val coordinator = TelegramConfigSyncCoordinator(store, gateway)
            val manager = telegramAccountId(null, "manager")

            assertEquals(
                TelegramConfigDeleteOutcome.PENDING_DELETE,
                coordinator.deleteAsManager(manager, canManageConfig = true)
            )
            assertEquals(
                TelegramSaveResult.SAVED,
                coordinator.saveLocalAsManager(
                    manager,
                    canManageConfig = true,
                    botToken = fakeCredentials.botToken,
                    chatId = fakeCredentials.chatId
                )
            )
            assertFalse(store.hasPendingDelete())
            assertTrue(store.hasPendingUpload())
            assertEquals(
                TelegramConfigFetchOutcome.PENDING_UPLOAD_UPLOADED,
                coordinator.ensureFetchedOnce(manager, canManageConfig = true)
            )
            assertEquals(1, gateway.deleteCount)
            assertEquals(1, gateway.uploadCount)
            assertTrue(store.isConfigured())
        }

    @Test
    fun `upload is blocked while delete is pending`() = runBlocking {
        val store = FakeStore()
        store.stored = fakeCredentials
        store.pendingDelete = true
        val gateway = FakeGateway(fetchResults = emptyList())
        val coordinator = TelegramConfigSyncCoordinator(store, gateway)
        val manager = telegramAccountId(null, "manager")

        assertEquals(
            TelegramConfigUploadOutcome.PENDING_DELETE,
            coordinator.uploadPendingAsManager(manager, canManageConfig = true)
        )
        assertEquals(0, gateway.uploadCount)
    }

    @Test
    fun `account marker keys do not contain raw identity`() {
        val account = telegramAccountId("employee-uuid", "employee")
        val key = TelegramSettingsStore.fetchMarkerKey(account)

        assertFalse(key.contains("employee"))
        assertFalse(key.contains("uuid"))
        assertTrue(key.startsWith("telegram_config_fetched_"))
        assertEquals(
            "username:admin",
            telegramAccountId(null, " Admin ")
        )
        assertEquals(
            "cloud:employee-uuid",
            telegramAccountId(" employee-uuid ", "ignored")
        )
    }

    @Test
    fun `worker dto toString is redacted`() {
        val request = WorkerTelegramConfigRequest(
            botToken = fakeCredentials.botToken,
            chatId = fakeCredentials.chatId
        )
        val response = WorkerTelegramConfigResponse(
            configured = true,
            botToken = fakeCredentials.botToken,
            chatId = fakeCredentials.chatId
        )

        assertFalse(request.toString().contains("ABC"))
        assertFalse(request.toString().contains("100123"))
        assertFalse(response.toString().contains("ABC"))
        assertFalse(response.toString().contains("100123"))
    }

    @Test
    fun `gateway maps 503 to unavailable and network error to failure`() =
        runBlocking {
            val unavailable = WorkerTelegramConfigGateway(
                api = fakeApi {
                    callOf(
                        Response.error(
                            503,
                            "{}".toResponseBody("application/json".toMediaType())
                        )
                    )
                },
                ensureLoggedIn = { true }
            )
            assertEquals(
                TelegramConfigGatewayResult.Unavailable,
                unavailable.fetch()
            )
            assertEquals(
                TelegramConfigGatewayResult.Unavailable,
                unavailable.upload(fakeCredentials)
            )
            assertEquals(
                TelegramConfigGatewayResult.Unavailable,
                unavailable.delete()
            )

            val failing = WorkerTelegramConfigGateway(
                api = fakeApi { throw IOException("offline") },
                ensureLoggedIn = { true }
            )
            assertEquals(
                TelegramConfigGatewayResult.Failure,
                failing.fetch()
            )
            assertEquals(
                TelegramConfigGatewayResult.Failure,
                failing.delete()
            )

            // 403 خادمي (دور غير admin/manager): فشل يبقي
            // الحذف معلّقًا عند المنسّق، لا نجاح ولا إحياء.
            val forbidden = WorkerTelegramConfigGateway(
                api = fakeApi { method ->
                    assertEquals("deleteTelegramConfig", method)
                    callOf(
                        Response.error(
                            403,
                            "{}".toResponseBody("application/json".toMediaType())
                        )
                    )
                },
                ensureLoggedIn = { true }
            )
            assertEquals(
                TelegramConfigGatewayResult.Failure,
                forbidden.delete()
            )
        }

    @Test
    fun `gateway parses configured and absent contract`() = runBlocking {
        val configured = WorkerTelegramConfigGateway(
            api = fakeApi {
                callOf(
                    Response.success(
                        WorkerTelegramConfigResponse(
                            configured = true,
                            botToken = fakeCredentials.botToken,
                            chatId = fakeCredentials.chatId
                        )
                    )
                )
            },
            ensureLoggedIn = { true }
        )
        val result = configured.fetch()
        assertTrue(result is TelegramConfigGatewayResult.Configured)
        assertEquals(
            fakeCredentials.botToken,
            (result as TelegramConfigGatewayResult.Configured).credentials.botToken
        )
        assertFalse(result.toString().contains("ABC"))

        val absent = WorkerTelegramConfigGateway(
            api = fakeApi {
                callOf(
                    Response.success(
                        WorkerTelegramConfigResponse(configured = false)
                    )
                )
            },
            ensureLoggedIn = { true }
        )
        assertEquals(TelegramConfigGatewayResult.Absent, absent.fetch())
        // عقد DELETE: ‏200 `{configured:false}` = تأكيد الحذف.
        assertEquals(TelegramConfigGatewayResult.Absent, absent.delete())
    }

    private fun fakeApi(
        handler: (method: String) -> Call<*>
    ): CloudflareWorkerApi = Proxy.newProxyInstance(
        CloudflareWorkerApi::class.java.classLoader,
        arrayOf(CloudflareWorkerApi::class.java)
    ) { _, method, _ ->
        handler(method.name)
    } as CloudflareWorkerApi

    @Suppress("UNCHECKED_CAST")
    private fun callOf(
        response: Response<WorkerTelegramConfigResponse>
    ): Call<WorkerTelegramConfigResponse> = Proxy.newProxyInstance(
        Call::class.java.classLoader,
        arrayOf(Call::class.java)
    ) { proxy, method, _ ->
        when (method.name) {
            "execute" -> response
            "isExecuted" -> false
            "isCanceled" -> false
            "clone" -> proxy
            else -> null
        }
    } as Call<WorkerTelegramConfigResponse>
}
