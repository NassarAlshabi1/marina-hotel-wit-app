package com.marina.marina.presentation.aichat

import androidx.compose.material3.MaterialTheme

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import com.marina.marina.presentation.common.MarinaOutlinedTextField
import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.foundation.text.selection.SelectionContainer
import kotlinx.coroutines.launch
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.hilt.navigation.compose.hiltViewModel
import com.marina.marina.domain.model.ChatMessage
import com.marina.marina.ui.components.marinaTouchTarget
import com.marina.marina.ui.components.MarinaFab
import com.marina.marina.ui.theme.AppColors
import com.marina.marina.ui.theme.AppTypography
import com.marina.marina.ui.theme.MarinaTheme
import com.marina.marina.components.MarinaTopAppBar
import com.marina.marina.components.SidebarMenuButton
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

private val chatTimeFormat = SimpleDateFormat("HH:mm", Locale.US).apply { timeZone = java.util.TimeZone.getTimeZone("Asia/Aden") }

@Composable
fun AIChatScreen(
    viewModel: AIChatViewModel = hiltViewModel()
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    var input by remember { mutableStateOf("") }
    val listState = rememberLazyListState()
    val clipboard = LocalClipboardManager.current
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()

    // Auto-scroll to the latest message.
    LaunchedEffect(state.messages.size, state.isThinking) {
        if (state.messages.isNotEmpty()) {
            listState.animateScrollToItem(state.messages.size - 1)
        }
    }

    MarinaTheme {
        Scaffold(
            containerColor = AppColors.BackgroundColor,
            snackbarHost = { SnackbarHost(snackbarHostState) },
            topBar = {
                MarinaTopAppBar(
                    title = { Text("مساعد Cloudflare AI", style = AppTypography.titleLarge) },
                    navigationIcon = { SidebarMenuButton() },
                    actions = {
                        TextButton(onClick = viewModel::clearChat) {
                            Text("مسح", color = AppColors.DangerColor, fontSize = 13.sp)
                        }
                    },
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = AppColors.SurfaceColor,
                        titleContentColor = AppColors.TextPrimary
                    )
                )
            },
            bottomBar = {
                Column(modifier = Modifier.padding(12.dp)) {
                    // Quick suggestion chips (Flutter parity).
                    if (state.messages.size <= 1) {
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp)
                        ) {
                            state.suggestions.take(2).forEach { suggestion ->
                                AssistChip(
                                    onClick = { viewModel.send(suggestion) },
                                    label = { Text(suggestion, fontSize = 11.sp) }
                                )
                            }
                        }
                        Row(
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier.fillMaxWidth().padding(bottom = 8.dp)
                        ) {
                            state.suggestions.drop(2).forEach { suggestion ->
                                AssistChip(
                                    onClick = { viewModel.send(suggestion) },
                                    label = { Text(suggestion, fontSize = 11.sp) }
                                )
                            }
                        }
                    }

                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(AppColors.SurfaceColor, RoundedCornerShape(24.dp))
                            .padding(horizontal = 8.dp, vertical = 4.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        MarinaOutlinedTextField(
                            value = input,
                            onValueChange = { input = it },
                            modifier = Modifier.weight(1f),
                            placeholder = { Text("اكتب طلبك بالعربية...") },
                            maxLines = 3,
                            shape = RoundedCornerShape(20.dp),
                            colors = OutlinedTextFieldDefaults.colors(
                                unfocusedBorderColor = Color.Transparent,
                                focusedBorderColor = Color.Transparent
                            )
                        )
                        MarinaFab(
                            onClick = {
                                viewModel.send(input)
                                input = ""
                            },
                            contentDescription = "إرسال الرسالة",
                            enabled = input.isNotBlank() && !state.isThinking
                        ) {
                            Text("➤", style = MaterialTheme.typography.bodyLarge)
                        }
                    }
                }
            }
        ) { padding ->
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .padding(horizontal = 16.dp),
                verticalArrangement = Arrangement.spacedBy(10.dp),
                contentPadding = PaddingValues(vertical = 12.dp)
            ) {
                items(state.messages, key = { it.id }) { message ->
                    ChatBubble(
                        message = message,
                        canConfirmWrites = state.canConfirmWrites,
                        actionsEnabled = !state.isThinking,
                        onConfirm = { viewModel.confirmPlan(message.id) },
                        onCancel = { viewModel.cancelPlan(message.id) },
                        onCopy = {
                            clipboard.setText(AnnotatedString(message.text))
                            scope.launch {
                                snackbarHostState.showSnackbar(
                                    if (message.isFromUser) "تم نسخ الرسالة" else "تم نسخ الرد"
                                )
                            }
                        }
                    )
                }
                if (state.isThinking) {
                    item(key = "thinking") {
                        ThinkingBubble()
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatBubble(
    message: ChatMessage,
    canConfirmWrites: Boolean,
    actionsEnabled: Boolean,
    onConfirm: () -> Unit,
    onCancel: () -> Unit,
    onCopy: () -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = if (message.isFromUser) Arrangement.Start else Arrangement.End
    ) {
        Column(
            horizontalAlignment = if (message.isFromUser) Alignment.Start else Alignment.End,
            modifier = Modifier.widthIn(max = 300.dp)
        ) {
            Box(
                modifier = Modifier
                    .background(
                        if (message.isFromUser) AppColors.PrimaryColor else AppColors.SurfaceColor,
                        RoundedCornerShape(
                            topStart = 16.dp,
                            topEnd = 16.dp,
                            bottomStart = if (message.isFromUser) 4.dp else 16.dp,
                            bottomEnd = if (message.isFromUser) 16.dp else 4.dp
                        )
                    )
                    .padding(12.dp)
            ) {
                Column {
                    SelectionContainer {
                        Text(
                            message.text,
                            style = AppTypography.bodyMedium,
                            color = if (message.isFromUser) Color.White else AppColors.TextPrimary
                        )
                    }
                    if (message.planJson != null) {
                        Spacer(modifier = Modifier.height(10.dp))
                        if (canConfirmWrites) {
                            Text(
                                "هذه عملية كتابة. راجعها ثم اختر:",
                                style = AppTypography.bodySmall,
                                fontWeight = FontWeight.Bold,
                                color = AppColors.TextPrimary
                            )
                            Spacer(modifier = Modifier.height(6.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                Button(
                                    onClick = onConfirm,
                                    enabled = actionsEnabled,
                                    colors = ButtonDefaults.buttonColors(
                                        containerColor = AppColors.PrimaryActionColor,
                                        contentColor = Color.White
                                    ),
                                    shape = RoundedCornerShape(12.dp)
                                ) {
                                    Text("تأكيد التنفيذ", color = Color.White)
                                }
                                OutlinedButton(
                                    onClick = onCancel,
                                    enabled = actionsEnabled,
                                    shape = RoundedCornerShape(12.dp)
                                ) {
                                    Text("إلغاء")
                                }
                            }
                        } else {
                            Text(
                                "صلاحية المدير مطلوبة لتنفيذ هذه العملية.",
                                style = AppTypography.bodySmall,
                                fontWeight = FontWeight.Bold,
                                color = AppColors.DangerColor
                            )
                        }
                    }
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    chatTimeFormat.format(Date(message.timestamp)),
                    style = AppTypography.labelSmall,
                    color = AppColors.TextSecondary,
                    modifier = Modifier.padding(horizontal = 4.dp)
                )
                TextButton(
                    onClick = onCopy,
                    modifier = Modifier.marinaTouchTarget()
                ) {
                    Text(if (message.isFromUser) "نسخ الرسالة" else "نسخ الرد")
                }
            }
        }
    }
}

@Composable
private fun ThinkingBubble() {
    Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
        Box(
            modifier = Modifier
                .background(AppColors.SurfaceColor, RoundedCornerShape(16.dp))
                .padding(12.dp)
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("Cloudflare AI يفكر", style = AppTypography.bodySmall, color = AppColors.TextSecondary)
                repeat(3) { index ->
                    Box(
                        modifier = Modifier
                            .size(5.dp)
                            .alpha(0.4f + index * 0.25f)
                            .background(AppColors.TextSecondary, CircleShape)
                    )
                }
            }
        }
    }
}
