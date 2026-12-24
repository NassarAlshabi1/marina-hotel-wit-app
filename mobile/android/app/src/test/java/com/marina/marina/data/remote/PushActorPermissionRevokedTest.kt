package com.marina.marina.data.remote

import com.google.gson.Gson
import com.marina.marina.data.local.entity.OutboxEntity
import com.marina.marina.data.repository.OutboxRepository
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * عقد actor/سحب الصلاحية: كل عملية رفع تحمل منشئها من جلسة
 * app_users (محفوظاً وقت الإدراج)، وadmin المدمج بلا actor،
 * وpermission_revoked رفض دائم مرئي لا عابر.
 */
class PushActorPermissionRevokedTest {

    private val gson = Gson()

    private fun row(payload: Map<String, Any>) = OutboxEntity(
        entity = "rooms",
        op = "update",
        localUuid = "room-1",
        payload = gson.toJson(payload),
        clientTs = 1_700_000_000_000L,
        idempotencyKey = "rooms_update_room-1_random"
    )

    @Test
    fun `stored creator actor travels on operation not inside data`() {
        val operation = PushWireContract.buildOperation(
            row(
                mapOf(
                    "local_uuid" to "room-1",
                    "name" to "101",
                    PushWireContract.ACTOR_PAYLOAD_KEY to mapOf(
                        "appUserUuid" to "user-uuid-1",
                        "credentialsVersion" to 3
                    )
                )
            ),
            deviceId = "device-1",
            // جلسة إرسال مختلفة لا تعيد نسبة عملية منشئها محفوظ.
            fallbackActor = WorkerPushActor("other-user", 9)
        )

        assertEquals(WorkerPushActor("user-uuid-1", 3), operation.actor)
        assertFalse(operation.data.containsKey(PushWireContract.ACTOR_PAYLOAD_KEY))
        assertFalse(operation.data.containsKey("actor"))

        val json = workerWireGson().toJson(WorkerPushRequest(listOf(operation)))
        assertTrue(json.contains("\"actor\":{\"appUserUuid\":\"user-uuid-1\",\"credentialsVersion\":3}"))
    }

    @Test
    fun `legacy row without stored actor falls back to current session actor`() {
        val operation = PushWireContract.buildOperation(
            row(mapOf("local_uuid" to "room-1", "name" to "101")),
            deviceId = "device-1",
            fallbackActor = PushWireContract.actorOf("user-uuid-2", 5)
        )

        assertEquals(WorkerPushActor("user-uuid-2", 5), operation.actor)
    }

    @Test
    fun `built-in admin and missing session send no actor`() {
        // admin المدمج بلا cloudUserId وغياب جلسة بشرية: لا هوية مخترعة.
        assertNull(PushWireContract.actorOf(null, 0))
        assertNull(PushWireContract.actorOf("  ", 7))

        val operation = PushWireContract.buildOperation(
            row(mapOf("local_uuid" to "room-1", "name" to "101")),
            deviceId = "device-1",
            fallbackActor = PushWireContract.actorOf(null, 0)
        )

        assertNull(operation.actor)
        val json = workerWireGson().toJson(WorkerPushRequest(listOf(operation)))
        assertFalse(json.contains("\"actor\""))
    }

    @Test
    fun `malformed stored actor is dropped not invented`() {
        val operation = PushWireContract.buildOperation(
            row(
                mapOf(
                    "local_uuid" to "room-1",
                    PushWireContract.ACTOR_PAYLOAD_KEY to mapOf(
                        "appUserUuid" to "user-uuid-1"
                        // credentialsVersion غائبة: شكل ناقص لا يُخترع له رقم.
                    )
                )
            ),
            deviceId = "device-1"
        )

        assertNull(operation.actor)
        assertFalse(operation.data.containsKey(PushWireContract.ACTOR_PAYLOAD_KEY))
    }

    @Test
    fun `permission_revoked is permanent visible rejection not transient`() {
        assertTrue(OutboxRepository.isPermanentStatus("permission_revoked"))
        assertTrue(OutboxRepository.isPermissionRevokedStatus("permission_revoked"))
        assertFalse(OutboxRepository.isTransientOpStatus("permission_revoked"))
        assertFalse(OutboxRepository.isDuplicateStatus("permission_revoked"))

        val result = WorkerPushResult(
            idempotencyKey = "k", success = false, entity = "rooms",
            entityId = "room-1", error = "actor credentials revoked",
            skipped = false, status = "permission_revoked"
        )
        val errorText = OutboxRepository.permissionRevokedErrorText(result)
        assertTrue(errorText.startsWith("permission_revoked: "))
        assertTrue(errorText.contains("سُحبت صلاحية"))
        assertTrue(errorText.contains("إعادة المحاولة يدوياً"))
        assertTrue(errorText.contains("actor credentials revoked"))
    }
}
