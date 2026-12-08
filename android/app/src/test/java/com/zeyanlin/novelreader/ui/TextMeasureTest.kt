package com.zeyanlin.novelreader.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TextMeasureTest {
    @Test
    fun aPhoneKeepsTheTwentyPointMarginItAlwaysHad() {
        assertEquals(20f, TextMeasure.margin(360f, 19f), 0.001f)
    }

    @Test
    fun aTabletSetsAtMostThirtySixCharactersAcrossAndCentresThem() {
        val margin = TextMeasure.margin(1280f, 19f)
        assertEquals(1280f - 2 * margin, 19f * 36, 0.001f)
    }

    @Test
    fun theCapFollowsTheFontSoACharacterCountIsHeldNotAWidth() {
        assertTrue(TextMeasure.margin(1280f, 32f) < TextMeasure.margin(1280f, 13f))
        assertEquals(13f * 36, 1280f - 2 * TextMeasure.margin(1280f, 13f), 0.001f)
    }

    @Test
    fun aLargeTypeSizeOnAPhoneNeverShrinksTheMarginBelowTwenty() {
        assertEquals(20f, TextMeasure.margin(360f, 40f), 0.001f)
    }

    @Test
    fun anUnsetFontSizeFallsBackToTheFullWidth() {
        assertEquals(20f, TextMeasure.margin(1280f, 0f), 0.001f)
    }
}
