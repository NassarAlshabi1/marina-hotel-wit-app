package com.marina.marina.presentation.common

import com.marina.marina.domain.util.CurrencyFormatter

enum class InputDigitPolicy {
    EnglishDigits {
        override fun normalize(raw: String): String = CurrencyFormatter.normalizeDigits(raw)
    },
    Raw {
        override fun normalize(raw: String): String = raw
    };

    abstract fun normalize(raw: String): String
}
