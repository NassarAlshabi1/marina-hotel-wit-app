package com.marina.marina

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.marina.marina.ui.components.MarinaElevatedButton
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test

/**
 * First Compose UI test (audit item 20). Uses only the already-declared
 * androidTestImplementation ui-test-junit4 + debug ui-test-manifest;
 * no new dependency. Runs under connectedAndroidTest / assembleDebugAndroidTest.
 */
class MarinaElevatedButtonTest {

    @get:Rule
    val composeRule = createComposeRule()

    @Test
    fun labelIsDisplayedAndClickFiresOnce() {
        var clicks = 0
        composeRule.setContent {
            MaterialTheme {
                MarinaElevatedButton(onClick = { clicks++ }) {
                    Text("حفظ")
                }
            }
        }
        composeRule.onNodeWithText("حفظ")
            .assertIsDisplayed()
            .assertIsEnabled()
            .performClick()
        assertEquals(1, clicks)
    }

    @Test
    fun disabledButtonDoesNotFire() {
        var clicks = 0
        composeRule.setContent {
            MaterialTheme {
                MarinaElevatedButton(onClick = { clicks++ }, enabled = false) {
                    Text("حفظ")
                }
            }
        }
        composeRule.onNodeWithText("حفظ")
            .assertIsDisplayed()
            .assertIsNotEnabled()
            .performClick()
        assertEquals(0, clicks)
    }
}
