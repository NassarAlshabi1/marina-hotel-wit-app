package com.marina.marina.presentation.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.TextButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.marina.marina.domain.model.PermissionCatalog

/**
 * محرر صلاحيات مضغوط — نظير `permission_matrix_editor.dart`: صف لكل
 * وحدة × رقائق عملياتها (الأربع الأساسية + الخاصة الحساسة إن وجدت،
 * كـ«إلغاء دفعة» و«خصم» للمدفوعات) + رقاقة «الكل» تمنح مفتاح الوحدة
 * القديم — و«الكل» لا تمنح العمليات الخاصة ضمنياً، رقائقها صريحة.
 * لا يملك منطق تخزين؛ يستدعي [onToggle] بكل تبديل والمستدعي
 * يقرر قواعده (صلاحية واحدة على الأقل في الحوارات، حفظ حي في
 * البطاقة، قراءة فقط للمدير/الثابت).
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun PermissionMatrixEditor(
    selected: Set<String>,
    onToggle: (key: String, value: Boolean) -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    /** تحديد كل مفاتيح المحرر دفعة واحدة (لا مفتاح all الضمني). */
    onSelectAll: (() -> Unit)? = null
) {
    Column(modifier = modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (onSelectAll != null) {
            val allSelected = PermissionCatalog.editorKeys.all { it in selected }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    "المحدد: ${PermissionCatalog.editorKeys.count { it in selected }} من ${PermissionCatalog.editorKeys.size}",
                    style = MaterialTheme.typography.bodySmall,
                    modifier = Modifier.weight(1f)
                )
                TextButton(
                    onClick = onSelectAll,
                    enabled = enabled && !allSelected
                ) {
                    Text(if (allSelected) "كل الصلاحيات محددة" else "تحديد كل الصلاحيات")
                }
            }
        }
        PermissionCatalog.modules.forEach { module ->
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = module.label,
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.width(92.dp).padding(end = 4.dp)
                )
                FlowRow(
                    modifier = Modifier.weight(1f),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    MiniChip(
                        label = "الكل",
                        selected = module.key in selected,
                        enabled = enabled,
                        onSelected = { onToggle(module.key, it) }
                    )
                    PermissionCatalog.actionsForModule(module.key).forEach { action ->
                        val key = "${module.key}.${action.key}"
                        MiniChip(
                            label = action.label,
                            selected = key in selected,
                            enabled = enabled,
                            onSelected = { onToggle(key, it) }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun MiniChip(
    label: String,
    selected: Boolean,
    enabled: Boolean,
    onSelected: (Boolean) -> Unit
) {
    FilterChip(
        selected = selected,
        onClick = { onSelected(!selected) },
        enabled = enabled,
        label = { Text(label, fontSize = 11.sp) }
    )
}
