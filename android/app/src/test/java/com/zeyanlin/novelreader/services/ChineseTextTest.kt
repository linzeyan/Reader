package com.zeyanlin.novelreader.services

import com.zeyanlin.novelreader.services.ChineseScript.Depth
import com.zeyanlin.novelreader.services.ChineseScript.Target
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Locale

/** The iOS `ChineseScriptTests`, plus OpenCC's own cases for the conversion they both run. */
class ChineseTextTest {
    /**
     * The cases OpenCC and SwiftyOpenCC test themselves against, at the options iOS uses.
     * Passing them is what says a paragraph reads the same on both platforms.
     */
    @Test
    fun convertsExactlyAsOpenCCDoes() {
        for ((case, target) in listOf("s2twp" to Target.TRADITIONAL, "tw2sp" to Target.SIMPLIFIED)) {
            assertEquals(case, resource("$case.ans"), ChineseText.phrased(resource("$case.in"), target))
        }
    }

    @Test
    fun offLeavesTheSitesScriptExactlyAsItArrived() {
        val mixed = "简体與正體混在一起"
        assertEquals(mixed, ChineseText.rendered(mixed, ChineseScript(Depth.OFF, Target.TRADITIONAL)))
    }

    @Test
    fun convertsInBothDirections() {
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            assertEquals("$depth", "簡體中文", ChineseText.rendered("简体中文", ChineseScript(depth, Target.TRADITIONAL)))
            assertEquals("$depth", "简体中文", ChineseText.rendered("簡體中文", ChineseScript(depth, Target.SIMPLIFIED)))
        }
    }

    /** What justifies the dictionaries: 斗 and 鬥 both simplified to 斗, and only a word says which. */
    @Test
    fun wordConversionKnowsWhatCharacterConversionCannot() {
        assertEquals("斗羅大陸", ChineseText.rendered("斗罗大陆", ChineseScript(Depth.PHRASES, Target.TRADITIONAL)))
        assertEquals("鬥羅大陸", ChineseText.rendered("斗罗大陆", ChineseScript(Depth.CHARACTERS, Target.TRADITIONAL)))
    }

    @Test
    fun wordConversionSwapsVocabularyBothWays() {
        assertEquals("滑鼠", ChineseText.rendered("鼠标", ChineseScript(Depth.PHRASES, Target.TRADITIONAL)))
        assertEquals("鼠标", ChineseText.rendered("滑鼠", ChineseScript(Depth.PHRASES, Target.SIMPLIFIED)))
    }

    /**
     * OpenCC's character table alone is mainland traditional, and the character tier is the
     * default: every 「為什麼」 and 「看著」 in a book came out 「爲什麼」 and 「看着」.
     */
    @Test
    fun characterConversionWritesTaiwansFormsBothWays() {
        val served = "为什么看着他吃饭，这里"
        val shown = "為什麼看著他吃飯，這裡"
        assertEquals(shown, ChineseText.rendered(served, ChineseScript(Depth.CHARACTERS, Target.TRADITIONAL)))
        assertEquals(served, ChineseText.rendered(shown, ChineseScript(Depth.CHARACTERS, Target.SIMPLIFIED)))
    }

    /** The iOS case of the same name: ICU swapped these for variants Taiwan does not write. */
    @Test
    fun keepsCharactersThatAreAlreadyTraditional() {
        val served = "破釜沉舟，彷徨，力挽狂澜，大汗淋漓，气势磅礴，坂本，喂！"
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            assertEquals(
                "$depth",
                "破釜沉舟，彷徨，力挽狂瀾，大汗淋漓，氣勢磅礴，坂本，喂！",
                ChineseText.rendered(served, ChineseScript(depth, Target.TRADITIONAL)),
            )
        }
    }

    /** The iOS case of the same name: 69shuba turns its text traditional a character at a time, and wrong. */
    @Test
    fun wordConversionRepairsTextASiteTurnedTraditionalOneCharacterAtATime() {
        val phrases = ChineseScript(Depth.PHRASES, Target.TRADITIONAL)
        assertEquals("他乾笑了一聲，遠征軍，地板上，天花板", ChineseText.rendered("他幹笑了一聲，遠徵軍，地闆上，天花闆", phrases))
        val correct = "在房間裡看著他，沈先生沉默了，乾隆皇帝，幹部們很乾淨，他的頭髮，後來皇后說，特徵，滑鼠"
        assertEquals(correct, ChineseText.rendered(correct, phrases))
    }

    /** The iOS case of the same name: words a reader reported, and the longer words around them that are right. */
    @Test
    fun fixesWordsBothTiersGetWrong() {
        val served = mapOf(
            "北斗七星" to "北斗七星", "北鬥七星" to "北斗七星",
            "步罡踏斗" to "步罡踏斗", "斗罡" to "斗罡", "跟斗云" to "跟斗雲", "筋斗云" to "筋斗雲",
            "只嫌" to "只嫌", "隻嫌" to "只嫌",
            "姓于的" to "姓于的", "姓余" to "姓余", "余华说" to "余華說",
            "征战" to "征戰", "南征北战" to "南征北戰", "镋" to "钂", "鎲" to "钂",
            "五脏" to "五臟", "五髒" to "五臟", "内脏" to "內臟", "脏腑" to "臟腑", "肾脏" to "腎臟",
            "南斗" to "南斗", "南斗星君" to "南斗星君", "斗宿" to "斗宿", "南鬥六星" to "南斗六星",
            "百姓于是" to "百姓於是", "其余华山弟子" to "其餘華山弟子",
        )
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            for ((text, expected) in served) {
                assertEquals("$depth: $text", expected, ChineseText.rendered(text, ChineseScript(depth, Target.TRADITIONAL)))
            }
        }
        assertEquals("南北鬥爭", ChineseText.corrected("南北鬥爭"))
        assertEquals("江南鬥法", ChineseText.corrected("江南鬥法"))
        assertEquals("北斗七星", ChineseText.rendered("北斗七星", ChineseScript(Depth.CHARACTERS, Target.SIMPLIFIED)))
    }

    /** The iOS fb20261211a: 「魁星踢斗」 read 「魁星踢鬥」, and the idiom rows of the table must each apply. */
    @Test
    fun regression_fb20261211a_setPhrasesKeepTheirCharacters() {
        val served = mapOf(
            "魁星踢斗" to "魁星踢斗", "魁星踢鬥" to "魁星踢斗",
            "外强中干" to "外強中乾", "斗酒只鸡" to "斗酒隻雞", "解铃还须系铃人" to "解鈴還須繫鈴人",
            "皇天后土" to "皇天后土", "削发披缁" to "削髮披緇", "干柴烈火" to "乾柴烈火",
        )
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            for ((text, expected) in served) {
                assertEquals("$depth: $text", expected, ChineseText.rendered(text, ChineseScript(depth, Target.TRADITIONAL)))
            }
        }
        val rows = resource("TWCorrections.txt").lines().filter { '\t' in it }.map { it.split('\t') }
        assertTrue(rows.size > 300)
        for ((key, value) in rows) assertEquals(key, value, ChineseText.corrected(key))
    }

    /** The iOS fb20261212a: a site's traditional text read 頭發, 隻要, 緻盲, 小醜, while 回頭發現 and 喉頭發乾 are right. */
    @Test
    fun regression_fb20261212a_fixesHairOnlyBlindingAndClown() {
        val served = mapOf(
            "她的頭發" to "她的頭髮", "隻要你願意" to "只要你願意", "緻盲效果" to "致盲效果", "像個小醜" to "像個小丑",
            "頭發花白" to "頭髮花白",
            "他回頭發現" to "他回頭發現", "喉頭發乾" to "喉頭發乾", "他點頭發誓" to "他點頭發誓",
            "裡頭發生了什麼" to "裡頭發生了什麼", "一樁小醜聞" to "一樁小醜聞",
        )
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            for ((text, expected) in served) {
                assertEquals("$depth: $text", expected, ChineseText.rendered(text, ChineseScript(depth, Target.TRADITIONAL)))
            }
        }
    }

    /** The iOS fb20261214a: the site writes every 致 as 緻 (導緻), so 緻 is folded back except in 精緻, 細緻, 緻密, 標緻. */
    @Test
    fun regression_fb20261214a_zhiIsOnlyFineInItsOwnWords() {
        val served = mapOf(
            "導緻失敗" to "導致失敗", "意見一緻" to "意見一致", "以緻於" to "以致於", "緻命一擊" to "致命一擊",
            "精緻的盒子" to "精緻的盒子", "細緻入微" to "細緻入微", "結構緻密" to "結構緻密", "長得標緻" to "長得標緻", "沿途景緻" to "沿途景致", "閒情逸緻" to "閒情逸致", "閒情逸致" to "閒情逸致",
        )
        for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
            for ((text, expected) in served) {
                assertEquals("$depth: $text", expected, ChineseText.rendered(text, ChineseScript(depth, Target.TRADITIONAL)))
            }
        }
    }

    /** One table for both apps, and every entry as long as what it replaces, or a reading position slides. */
    @Test
    fun correctionTableIsTheIOSOneAndKeepsLengths() {
        val shared = java.io.File("../../NovelReader/Services/TWCorrections.txt").readText()
        assertEquals(shared, resource("TWCorrections.txt"))
        for (line in shared.lines().filter { '\t' in it }) {
            val (key, value) = line.split('\t')
            assertEquals(line, key.length, value.length)
        }
    }

    @Test
    fun leavesTextWithNoChineseInItUntouched() {
        val english = "Chapter 17 — The Crossing"
        assertEquals(english, ChineseText.rendered(english, ChineseScript(Depth.PHRASES, Target.TRADITIONAL)))
    }

    /**
     * A reading position is a paragraph and an offset in it; a conversion that changed a
     * paragraph's length would slide every one after it. 「互联网」→「網際網路」 is the kind that
     * would, and must step down to characters instead.
     */
    @Test
    fun neverChangesHowLongAParagraphIs() {
        val paragraphs = listOf(
            "他抬头看了一眼头发花白的老人，忽然想起泰坦尼克号沉没那年的新闻报道。",
            "軟體工程師打開了滑鼠旁邊的筆記型電腦，螢幕上是一整頁的資訊。",
            "干了这碗酒，咱们后会有期——只是这面子，我实在挂不住。",
            "第十七章　渡口",
            "我们在用互联网。",
        )
        for (text in paragraphs) {
            for (depth in listOf(Depth.CHARACTERS, Depth.PHRASES)) {
                for (target in Target.entries) {
                    assertEquals("$depth/$target: $text", text.length, ChineseText.rendered(text, ChineseScript(depth, target)).length)
                }
            }
        }
        assertEquals("我們在用互聯網。", ChineseText.rendered("我们在用互联网。", ChineseScript(Depth.PHRASES, Target.TRADITIONAL)))
    }

    @Test
    fun aDeviceThatNeverChoseGetsTheScriptItsLanguageIsWrittenIn() {
        val cases = mapOf(
            "zh-Hant-TW" to Target.TRADITIONAL,
            "zh-TW" to Target.TRADITIONAL,
            "zh-HK" to Target.TRADITIONAL,
            "zh-Hans-CN" to Target.SIMPLIFIED,
            "zh-CN" to Target.SIMPLIFIED,
            "zh" to Target.SIMPLIFIED,
            "zh-Hant-CN" to Target.TRADITIONAL,
            "en-US" to Target.TRADITIONAL,
        )
        for ((tag, target) in cases) assertEquals(tag, target, ChineseScript.deviceDefault(Locale.forLanguageTag(tag)))
    }

    private fun resource(name: String) = javaClass.getResource("/opencc/$name")!!.readText()
}
