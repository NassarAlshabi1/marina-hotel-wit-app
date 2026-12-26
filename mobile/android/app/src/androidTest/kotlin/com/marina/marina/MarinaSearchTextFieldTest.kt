package com.marina.marina

import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.height
import com.marina.marina.ui.components.MarinaSearchTextField
import com.marina.marina.ui.theme.MarinaTheme
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test

/** Regression: 48dp fixed height clipped the bottom of Cairo search text. */
class MarinaSearchTextFieldTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun searchFieldKeepsFullArabicTextHeight() {
        composeRule.setContent {
            MarinaTheme {
                MarinaSearchTextField(
                    value = "",
                    onValueChange = {},
                    placeholder = "ابحث بالوصف أو النوع أو الموظف أو المبلغ...",
                    modifier = Modifier.testTag("expenses-search")
                )
            }
        }

        composeRule.onNodeWithText("ابحث بالوصف أو النوع أو الموظف أو المبلغ...")
            .assertIsDisplayed()
        val height = composeRule.onNodeWithTag("expenses-search")
            .getBoundsInRoot()
            .height
        assertTrue("search field height was $height, expected at least 56dp", height.value >= 56f)
        // أيقونة البحث دلالية، وزر المسح لا يظهر بلا نص.
        composeRule.onNodeWithContentDescription("بحث").assertIsDisplayed()
        composeRule.onNodeWithContentDescription("مسح البحث").assertDoesNotExist()
    }

    @Test
    fun clearButtonAppearsWithTextAndClears() {
        var value = "ديزل"
        composeRule.setContent {
            MarinaTheme {
                MarinaSearchTextField(
                    value = value,
                    onValueChange = { value = it },
                    placeholder = "ابحث..."
                )
            }
        }
        composeRule.onNodeWithContentDescription("مسح البحث")
            .assertIsDisplayed()
            .performClick()
        assertTrue("clear should empty the query, was '$value'", value.isEmpty())
    }
}
