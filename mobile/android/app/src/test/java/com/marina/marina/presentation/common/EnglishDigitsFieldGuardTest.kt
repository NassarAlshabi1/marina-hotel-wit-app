package com.marina.marina.presentation.common

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/**
 * قرار المالك 2027-01-02: كل حقل إدخال يفرض الأرقام الإنجليزية. يُضمن ذلك
 * بالبناء: [MarinaOutlinedTextField] هو حقل الإدخال الوحيد، وهذا الحارس
 * يفشل البناء إذا استُدعي Material3 `OutlinedTextField`/`TextField`/
 * `BasicTextField` خارجه — فلا يُضاف حقل يتحايل على القاعدة.
 */
class EnglishDigitsFieldGuardTest {

    private val wrapper = "com/marina/marina/presentation/common/MarinaOutlinedTextField.kt"
    private val forbidden = listOf("OutlinedTextField(", "TextField(", "BasicTextField(")

    private fun sourceRoot(): File {
        var dir = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(5) {
            val candidate = File(dir, "src/main/kotlin/com/marina")
            if (candidate.isDirectory) return File(dir, "src/main/kotlin")
            dir = dir.parentFile ?: return@repeat
        }
        fail("source root not found from ${System.getProperty("user.dir")}")
        throw IllegalStateException()
    }

    private fun uses(raw: String, call: String): Boolean =
        Regex("(?<![A-Za-z0-9_.])${Regex.escape(call)}").containsMatchIn(raw)

    @Test
    fun noMaterialTextFieldIsCalledOutsideTheWrapper() {
        val offenders = sourceRoot().walkTopDown().filter { it.extension == "kt" }
            .filter { it.relativeTo(sourceRoot()).path.replace(File.separatorChar, '/') != wrapper }
            .flatMap { f -> forbidden.filter { uses(f.readText(), it) }.map { "${f.name}: $it" } }
            .toList()
        assertEquals("حقول تتجاوز MarinaOutlinedTextField", emptyList<String>(), offenders)
    }

    @Test
    fun wrapperRoutesEveryChangeThroughTheDigitPolicy() {
        val text = File(sourceRoot(), wrapper).readText()
        assertTrue(text.contains("onValueChange = { raw -> onValueChange(digitPolicy.normalize(raw)) }"))
        assertTrue("حارس يسري على غير للحقول", text.contains("InputDigitPolicy.EnglishDigits"))
    }

    @Test
    fun englishDigitsPolicyMapsAllTwentyNonAsciiDigitsAndNothingElse() {
        assertEquals("0123456789 0123456789 a.b", InputDigitPolicy.EnglishDigits.normalize("٠١٢٣٤٥٦٧٨٩ ۰۱۲۳۴۵۶۷۸۹ a.b"))
        assertEquals("", InputDigitPolicy.EnglishDigits.normalize(""))
        assertEquals("abc", InputDigitPolicy.EnglishDigits.normalize("abc"))
    }

    @Test
    fun rawPolicyIsByteExact() {
        assertEquals("p@ss٠١٢", InputDigitPolicy.Raw.normalize("p@ss٠١٢"))
    }
}
