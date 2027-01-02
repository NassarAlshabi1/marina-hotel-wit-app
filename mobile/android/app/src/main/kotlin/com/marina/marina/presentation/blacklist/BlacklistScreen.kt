package com.marina.marina.presentation.blacklist

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.material3.Scaffold
import com.marina.marina.ui.components.MarinaPullToRefresh
import com.marina.marina.ui.components.MarinaFab
import com.marina.marina.ui.components.MarinaSnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.util.CurrencyFormatter
import com.marina.marina.domain.model.BlacklistEntry
import com.marina.marina.domain.util.BlacklistPrivacy

import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton
import com.marina.marina.ui.components.MarinaCard
import com.marina.marina.presentation.common.CollectUiEvents
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BlacklistScreen(
    viewModel: BlacklistViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val snackbar = remember { SnackbarHostState() }
    var showEditor by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf<BlacklistEntry?>(null) }
    var checkName by remember { mutableStateOf("") }
    var checkId by remember { mutableStateOf("") }
    var checkPhone by remember { mutableStateOf("") }

    CollectUiEvents(
        state = viewModel.state,
        queue = { it.events },
        consume = viewModel::consumeEvent
    ) { event ->
        snackbar.showSnackbar(event.text)
    }

    Scaffold(
        topBar = {
            MarinaTopAppBar(
                title = { Text("القائمة السوداء") },
                // وجهة جانبية عليا كسائر الأقسام: زر القائمة يفتح
                // الدرج على الهاتف (كان سهم رجوع وحده فلا مدخل
                // للقائمة إلا إيماءة الحافة)، والعودة للوحة بزر
                // النظام/إيماءته أو باختيارها من القائمة.
                navigationIcon = { SidebarMenuButton() }
            )
        },
        snackbarHost = { MarinaSnackbarHost(snackbar) },
        floatingActionButton = {
            MarinaFab(
                onClick = { editing = null; showEditor = true },
                contentDescription = "إضافة اسم إلى القائمة السوداء",
                enabled = state.canCreate
            ) {
                Icon(Icons.Default.Add, contentDescription = null)
            }
        }
    ) { padding ->
        Column(modifier = Modifier.fillMaxSize().padding(padding).padding(16.dp)) {
            // تنبيهات قائمة لنزلاء حاليين (فحص #2): إغلاق موثّق،
            // وحساس مخفي عن غير المدير/المشرف (فحص #7).
            if (state.activeAlerts.isNotEmpty()) {
                Text(
                    "تنبيهات قائمة (${state.activeAlerts.size})",
                    color = AppColors.TextPrimary
                )
                state.activeAlerts.forEach { alert ->
                    MarinaCard(
                        modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                        containerColor = AppColors.DangerContainerColor,
                        borderColor = AppColors.DangerColor
                    ) {
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(12.dp),
                            horizontalArrangement = Arrangement.SpaceBetween
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(
                                    "${alert.level.label} — ${alert.guestName} " +
                                        "(غرفة ${alert.roomNumber})",
                                    color = AppColors.TextPrimary
                                )
                                Text(
                                    "في القائمة: ${alert.blacklistEntry.name}",
                                    color = AppColors.TextPrimary
                                )
                                if (alert.matchSummary.isNotEmpty()) {
                                    Text(
                                        alert.matchSummary,
                                        color = AppColors.TextPrimary
                                    )
                                }
                                alert.blacklistEntry.nationality
                                    ?.takeIf { it.isNotBlank() }
                                    ?.let { Text("الجنسية: $it", color = AppColors.TextSecondary) }
                                BlacklistPrivacy.maskReason(
                                    alert.blacklistEntry.reason,
                                    state.canViewSensitive
                                )?.let {
                                    Text(it, color = AppColors.DangerColor)
                                }
                                BlacklistPrivacy.maskNotes(
                                    alert.blacklistEntry.notes,
                                    state.canViewSensitive
                                )?.let {
                                    Text("ملاحظات: $it", color = AppColors.TextSecondary)
                                }
                            }
                            TextButton(onClick = { viewModel.dismissAlert(alert) }) {
                                Text("إغلاق")
                            }
                        }
                    }
                }
                Spacer(modifier = Modifier.padding(top = 12.dp))
            }
            // فحص يدوي لنزيل بالاسم/الهوية/الهاتف (فحص #2).
            MarinaOutlinedTextField(
                value = checkName,
                onValueChange = { checkName = it },
                label = { Text("فحص يدوي: اسم النزيل") },
                modifier = Modifier.fillMaxWidth()
            )
            Row(
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                MarinaOutlinedTextField(
                    value = checkId,
                    onValueChange = { checkId = CurrencyFormatter.normalizeIdInput(it) },
                    label = { Text("الهوية (اختياري)") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii),
                    singleLine = true,
                    modifier = Modifier.weight(1f)
                )
                MarinaOutlinedTextField(
                    value = checkPhone,
                    onValueChange = { checkPhone = CurrencyFormatter.normalizePhoneInput(it) },
                    label = { Text("الهاتف (اختياري)") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone),
                    singleLine = true,
                    modifier = Modifier.weight(1f)
                )
                TextButton(
                    onClick = {
                        viewModel.checkGuest(checkName, checkId, checkPhone)
                    }
                ) { Text("فحص") }
            }
            if (state.checkPerformed) {
                if (state.checkResults.isEmpty()) {
                    Text(
                        "لا تطابق ذا دلالة",
                        color = AppColors.TextPrimary,
                        modifier = Modifier.padding(top = 8.dp)
                    )
                } else {
                    state.checkResults.forEach { (entry, result) ->
                        Text(
                            "${result.level.label} — ${entry.name}: " +
                                result.summary(),
                            color = AppColors.TextPrimary,
                            modifier = Modifier.padding(top = 4.dp)
                        )
                    }
                }
            }
            Spacer(modifier = Modifier.padding(top = 12.dp))
            MarinaSearchTextField(
                value = state.query,
                onValueChange = viewModel::setQuery,
                placeholder = "بحث بالاسم أو الهوية أو الهاتف..."
            )
            MarinaPullToRefresh(
                isRefreshing = state.isLoading && state.entries.isNotEmpty(),
                onRefresh = viewModel::refresh,
                modifier = Modifier.weight(1f)
            ) {
            if (state.isLoading && state.entries.isEmpty()) {
                CircularProgressIndicator(modifier = Modifier.padding(32.dp))
            } else if (state.entries.isEmpty()) {
                LazyColumn(modifier = Modifier.fillMaxSize()) {
                    item {
                        Text("لا توجد أسماء في القائمة السوداء", modifier = Modifier.padding(24.dp))
                    }
                }
            } else {
                LazyColumn(verticalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxSize().padding(top = 12.dp)) {
                    items(state.entries, key = { it.id }) { entry ->
                        MarinaCard(
                            modifier = Modifier.fillMaxWidth(),
                            containerColor = if (entry.active) AppColors.DangerContainerColor else AppColors.LightGray,
                            borderColor = if (entry.active) AppColors.DangerColor else AppColors.DividerColor
                        ) {
                            Row(modifier = Modifier.fillMaxWidth().padding(12.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(entry.name, color = AppColors.TextPrimary)
                                    Text(
                                        listOfNotNull(
                                            BlacklistPrivacy.maskNationalId(
                                                entry.nationalId,
                                                state.canViewSensitive
                                            ),
                                            BlacklistPrivacy.maskPhone(
                                                entry.phone,
                                                state.canViewSensitive
                                            )
                                        ).joinToString(" • "),
                                        color = AppColors.TextSecondary
                                    )
                                    entry.nationality?.takeIf { it.isNotBlank() }?.let {
                                        Text("الجنسية: $it", color = AppColors.TextSecondary)
                                    }
                                    BlacklistPrivacy.maskReason(
                                        entry.reason, state.canViewSensitive
                                    )?.let { Text(it, color = AppColors.DangerColor) }
                                    BlacklistPrivacy.maskNotes(
                                        entry.notes, state.canViewSensitive
                                    )?.let { Text("ملاحظات: $it", color = AppColors.TextSecondary) }
                                }
                                Row {
                                    IconButton(onClick = { viewModel.toggleActive(entry) }) {
                                        Icon(
                                            if (entry.active) Icons.Default.Block else Icons.Default.CheckCircle,
                                            contentDescription = "تفعيل/تعطيل"
                                        )
                                    }
                                    IconButton(onClick = { editing = entry; showEditor = true }) {
                                        Text("تعديل")
                                    }
                                    IconButton(onClick = { viewModel.delete(entry) }) {
                                        Icon(Icons.Default.Delete, contentDescription = "حذف")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            }
        }
    }

    if (showEditor) {
        BlacklistEditorDialog(
            initial = editing,
            onDismiss = { showEditor = false },
            onSave = { viewModel.save(it); showEditor = false }
        )
    }
}

@Composable
private fun BlacklistEditorDialog(
    initial: BlacklistEntry?,
    onDismiss: () -> Unit,
    onSave: (BlacklistEntry) -> Unit
) {
    var name by remember { mutableStateOf(initial?.name.orEmpty()) }
    var nationalId by remember { mutableStateOf(initial?.nationalId.orEmpty()) }
    var phone by remember { mutableStateOf(initial?.phone.orEmpty()) }
    var reason by remember { mutableStateOf(initial?.reason.orEmpty()) }
    var nationality by remember { mutableStateOf(initial?.nationality.orEmpty()) }
    var notes by remember { mutableStateOf(initial?.notes.orEmpty()) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (initial == null) "إضافة للقائمة السوداء" else "تعديل") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                MarinaOutlinedTextField(value = name, onValueChange = { name = it }, label = { Text("الاسم *") })
                MarinaOutlinedTextField(
                    value = nationalId,
                    onValueChange = { nationalId = CurrencyFormatter.normalizeIdInput(it) },
                    label = { Text("رقم الهوية") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii),
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = phone,
                    onValueChange = { phone = CurrencyFormatter.normalizePhoneInput(it) },
                    label = { Text("الهاتف") },
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Phone),
                    singleLine = true
                )
                MarinaOutlinedTextField(
                    value = nationality,
                    onValueChange = { nationality = it },
                    label = { Text("الجنسية") },
                    singleLine = true
                )
                MarinaOutlinedTextField(value = reason, onValueChange = { reason = it }, label = { Text("السبب") })
                MarinaOutlinedTextField(value = notes, onValueChange = { notes = it }, label = { Text("ملاحظات") })
            }
        },
        confirmButton = {
            TextButton(
                enabled = name.isNotBlank(),
                onClick = {
                    onSave(
                        (initial ?: BlacklistEntry()).copy(
                            name = name.trim(),
                            nationalId = nationalId.trim().ifBlank { null },
                            phone = phone.trim().ifBlank { null },
                            reason = reason.trim().ifBlank { null },
                            nationality = nationality.trim().ifBlank { null },
                            notes = notes.trim().ifBlank { null }
                        )
                    )
                }
            ) { Text("حفظ") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("إلغاء") } }
    )
}
