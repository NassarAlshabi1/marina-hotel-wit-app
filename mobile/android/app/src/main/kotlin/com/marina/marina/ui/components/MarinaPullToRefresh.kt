package com.marina.marina.ui.components

import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.material3.pulltorefresh.rememberPullToRefreshState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier

/**
 * سحب-للتحديث موحد للقوائم الرئيسية. المحتوى يجب أن يكون قابلاً
 * للتمرير (LazyColumn/LazyVerticalGrid) حتى تصل إيماءة السحب،
 * بما في ذلك حالة الفراغ.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MarinaPullToRefresh(
    isRefreshing: Boolean,
    onRefresh: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit
) {
    PullToRefreshBox(
        isRefreshing = isRefreshing,
        onRefresh = onRefresh,
        state = rememberPullToRefreshState(),
        modifier = modifier
    ) {
        content()
    }
}
