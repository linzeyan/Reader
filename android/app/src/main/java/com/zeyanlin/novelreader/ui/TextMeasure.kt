package com.zeyanlin.novelreader.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

object TextMeasure {
    const val MIN_MARGIN = 20f
    const val MAX_CHARACTERS_PER_LINE = 36f

    fun margin(widthDp: Float, fontSizeDp: Float): Float {
        val full = maxOf(0f, widthDp - MIN_MARGIN * 2)
        val text = if (fontSizeDp > 0f) minOf(full, fontSizeDp * MAX_CHARACTERS_PER_LINE) else full
        return (widthDp - text) / 2
    }
}

@Composable
fun rememberTextMargin(style: TextStyle): Dp {
    val width = LocalConfiguration.current.screenWidthDp.toFloat()
    val size = style.fontSize.value * LocalConfiguration.current.fontScale
    return TextMeasure.margin(width, size).dp
}
