import UIKit
import XCTest
@testable import NovelReader

final class ChineseScriptTests: XCTestCase {
    private func script(_ depth: ChineseScript.Depth, _ target: ChineseScript.Target) -> ChineseScript {
        ChineseScript(depth: depth, target: target)
    }

    // MARK: - The three tiers

    func testOffLeavesTheSiteSScriptExactlyAsItArrived() {
        let mixed = "简体與正體混在一起"
        XCTAssertEqual(ChineseText.rendered(mixed, in: .off), mixed)
    }

    func testConvertsInBothDirections() {
        for depth in [ChineseScript.Depth.characters, .phrases] {
            XCTAssertEqual(
                ChineseText.rendered("简体中文", in: script(depth, .traditional)), "簡體中文",
                "\(depth) should reach traditional"
            )
            XCTAssertEqual(
                ChineseText.rendered("簡體中文", in: script(depth, .simplified)), "简体中文",
                "\(depth) should reach simplified"
            )
        }
    }

    /// What justifies loading a few megabytes of dictionaries. 斗 and 鬥 both simplified
    /// to 斗, and a character map has to pick one for every 斗 it meets — so the novel
    /// 「斗羅大陸」 becomes 「鬥羅大陸」 on its own title page. Only a converter that reads
    /// the word knows this one is not a fight.
    func testWordConversionKnowsWhatCharacterConversionCannot() {
        XCTAssertEqual(ChineseText.rendered("斗罗大陆", in: script(.phrases, .traditional)), "斗羅大陸")
        XCTAssertEqual(
            ChineseText.rendered("斗罗大陆", in: script(.characters, .traditional)), "鬥羅大陸",
            "if ICU had learned words, this tier would no longer be worth its dictionaries"
        )
    }

    /// The other half of the tier: it renders vocabulary rather than transliterating it,
    /// in whichever direction the reader is going.
    func testWordConversionSwapsVocabularyBothWays() {
        XCTAssertEqual(ChineseText.rendered("鼠标", in: script(.phrases, .traditional)), "滑鼠")
        XCTAssertEqual(ChineseText.rendered("滑鼠", in: script(.phrases, .simplified)), "鼠标")
    }

    /// ICU swaps a few characters that are already traditional for a variant Taiwan does
    /// not write — 「破釜沉舟」 read 「破釜沈舟」 on the default tier. Keeping them must not
    /// cost the words around them, which is what the last case is for: 头发 is only
    /// 「頭髮」 because ICU still reads it as a word.
    func testKeepsCharactersThatAreAlreadyTraditional() {
        let cases = [
            "破釜沉舟": "破釜沉舟",
            "彷徨": "彷徨",
            "力挽狂澜": "力挽狂瀾",
            "大汗淋漓，气势磅礴": "大汗淋漓，氣勢磅礴",
            "坂本": "坂本",
            "喂！你在哪里？": "喂！你在哪裡？",
            "他沉默地看着她的头发": "他沉默地看著她的頭髮"
        ]
        for depth in [ChineseScript.Depth.characters, .phrases] {
            for (served, expected) in cases {
                XCTAssertEqual(
                    ChineseText.rendered(served, in: script(depth, .traditional)), expected,
                    "\(depth)"
                )
            }
        }
    }

    /// 69shuba turns its simplified text traditional in the browser, one character at a
    /// time, so a chapter can arrive traditional and wrong — and a conversion *to*
    /// traditional has nothing to do to a character that already is. The word tier is the
    /// one that can tell 乾 from 幹, so it is the one that reads such text again; and doing
    /// so must not cost correct traditional anything a reader would call a change.
    func testWordConversionRepairsTextASiteTurnedTraditionalOneCharacterAtATime() {
        let repaired = [
            "他幹笑了一聲": "他乾笑了一聲",
            "遠徵軍": "遠征軍",
            "地闆上": "地板上",
            "天花闆": "天花板",
        ]
        for (served, expected) in repaired {
            XCTAssertEqual(ChineseText.rendered(served, in: script(.phrases, .traditional)), expected)
        }
        for correct in ["在房間裡看著他", "沈先生沉默了", "乾隆皇帝", "幹部們很乾淨", "他的頭髮", "後來皇后說", "特徵", "滑鼠"] {
            XCTAssertEqual(ChineseText.rendered(correct, in: script(.phrases, .traditional)), correct)
        }
    }

    /// Words a reader reported wrong in a book: neither OpenCC nor ICU can tell 斗 from 鬥 or
    /// a surname 于 from 於 without them, and a site that converted for us may already have
    /// picked the wrong one. The second half is what the table must not take: the same
    /// characters inside a longer word that is right as it is.
    func test_regression_fb20261207a_fixesWordsBothTiersGetWrong() {
        let served = [
            "北斗七星": "北斗七星", "北鬥七星": "北斗七星",
            "步罡踏斗": "步罡踏斗", "斗罡": "斗罡", "跟斗云": "跟斗雲", "筋斗云": "筋斗雲",
            "只嫌": "只嫌", "隻嫌": "只嫌",
            "姓于的": "姓于的", "姓余": "姓余", "余华说": "余華說",
            "征战": "征戰", "南征北战": "南征北戰", "镋": "钂", "鎲": "钂",
            "五脏": "五臟", "五髒": "五臟", "内脏": "內臟", "脏腑": "臟腑", "肾脏": "腎臟",
            "南斗": "南斗", "南斗星君": "南斗星君", "斗宿": "斗宿", "南鬥六星": "南斗六星",
            "百姓于是": "百姓於是", "其余华山弟子": "其餘華山弟子",
        ]
        for depth in [ChineseScript.Depth.characters, .phrases] {
            for (text, expected) in served {
                XCTAssertEqual(ChineseText.rendered(text, in: script(depth, .traditional)), expected, "\(depth)")
            }
        }
        XCTAssertEqual(ChineseText.corrected("江南鬥法"), "江南鬥法")
        XCTAssertEqual(ChineseText.corrected("南北鬥爭"), "南北鬥爭")
        XCTAssertEqual(ChineseText.rendered("北斗七星", in: script(.characters, .simplified)), "北斗七星")
    }

    // fb20261211a: 「魁星踢斗」 read 「魁星踢鬥」 in 1.11.2. Fixing set phrases one report at a
    // time leaves every other idiom with 斗/于/征/只/干/发 in it wrong, so the table now
    // carries the sayings from idiom lists, and each of its rows must actually apply.
    func test_regression_fb20261211a_setPhrasesKeepTheirCharacters() {
        let served = [
            "魁星踢斗": "魁星踢斗", "魁星踢鬥": "魁星踢斗",
            "外强中干": "外強中乾", "斗酒只鸡": "斗酒隻雞", "解铃还须系铃人": "解鈴還須繫鈴人",
            "皇天后土": "皇天后土", "削发披缁": "削髮披緇", "干柴烈火": "乾柴烈火",
        ]
        for depth in [ChineseScript.Depth.characters, .phrases] {
            for (text, expected) in served {
                XCTAssertEqual(ChineseText.rendered(text, in: script(depth, .traditional)), expected, "\(depth)")
            }
        }
        let url = Bundle.main.url(forResource: "TWCorrections", withExtension: "txt")!
        let rows = try! String(contentsOf: url, encoding: .utf8).split(separator: "\n")
            .map { $0.split(separator: "\t").map(String.init) }.filter { $0.count == 2 }
        XCTAssertGreaterThan(rows.count, 300)
        for row in rows {
            XCTAssertEqual(ChineseText.corrected(row[0]), row[1])
        }
    }

    // fb20261212a: after 1.11.3 a site's traditional text still read 頭發, 隻要, 緻盲, 小醜.
    // 頭發 is also 頭 followed by a word starting with 發, so the second half must survive.
    func test_regression_fb20261212a_fixesHairOnlyBlindingAndClown() {
        let served = [
            "她的頭發": "她的頭髮", "隻要你願意": "只要你願意", "緻盲效果": "致盲效果", "像個小醜": "像個小丑",
            "頭發花白": "頭髮花白",
            "他回頭發現": "他回頭發現", "喉頭發乾": "喉頭發乾", "他點頭發誓": "他點頭發誓",
            "裡頭發生了什麼": "裡頭發生了什麼", "一樁小醜聞": "一樁小醜聞",
        ]
        for depth in [ChineseScript.Depth.characters, .phrases] {
            for (text, expected) in served {
                XCTAssertEqual(ChineseText.rendered(text, in: script(depth, .traditional)), expected, "\(depth)")
            }
        }
    }

    // fb20261214a: 導緻 — the site writes every 致 as 緻, so 緻 is folded back except in
    // the words that really are 緻.
    func test_regression_fb20261214a_zhiIsOnlyFineInItsOwnWords() {
        let served = [
            "導緻失敗": "導致失敗", "意見一緻": "意見一致", "以緻於": "以致於", "緻命一擊": "致命一擊",
            "精緻的盒子": "精緻的盒子", "細緻入微": "細緻入微", "結構緻密": "結構緻密", "長得標緻": "長得標緻", "沿途景緻": "沿途景致", "閒情逸緻": "閒情逸致", "閒情逸致": "閒情逸致",
        ]
        for depth in [ChineseScript.Depth.characters, .phrases] {
            for (text, expected) in served {
                XCTAssertEqual(ChineseText.rendered(text, in: script(depth, .traditional)), expected, "\(depth)")
            }
        }
    }

    func testLeavesTextWithNoChineseInItUntouched() {
        let english = "Chapter 17 — The Crossing"
        XCTAssertEqual(ChineseText.rendered(english, in: script(.phrases, .traditional)), english)
    }

    // MARK: - The guarantee marks depend on

    /// A highlight is stored as a paragraph index and a UTF-16 offset inside it. If a
    /// conversion ever changed a run's length, every mark after it would slide — so the
    /// converter is required to hand back the original rather than do that.
    func testNeverChangesHowLongAParagraphIs() {
        let paragraphs = [
            "他抬头看了一眼头发花白的老人，忽然想起泰坦尼克号沉没那年的新闻报道。",
            "軟體工程師打開了滑鼠旁邊的筆記型電腦，螢幕上是一整頁的資訊。",
            "干了这碗酒，咱们后会有期——只是这面子，我实在挂不住。",
            "第十七章　渡口"
        ]
        for text in paragraphs {
            for depth in [ChineseScript.Depth.characters, .phrases] {
                for target in ChineseScript.Target.allCases {
                    XCTAssertEqual(
                        ChineseText.rendered(text, in: script(depth, target)).utf16.count,
                        text.utf16.count,
                        "\(depth)/\(target) moved an offset in: \(text)"
                    )
                }
            }
        }
    }

    /// The end of the same guarantee: after the composer has run, the range it recorded
    /// for a paragraph still contains that paragraph and nothing else.
    func testParagraphRangesStillPointAtTheirParagraphAfterConverting() {
        let paragraphs = [
            "他抬头看了一眼头发花白的老人。",
            "老人手里还捏着半本斗罗大陆。"
        ]
        let text = ChapterText(
            title: "第十七章　渡口",
            paragraphs: paragraphs,
            typography: typography,
            script: script(.phrases, .traditional)
        )
        let composed = text.attributed.string as NSString
        XCTAssertEqual(text.paragraphRanges.count, paragraphs.count)
        for (index, range) in text.paragraphRanges.enumerated() {
            XCTAssertEqual(
                composed.substring(with: range).utf16.count,
                paragraphs[index].utf16.count,
                "paragraph \(index) is no longer the length its range says"
            )
        }
        XCTAssertTrue(
            composed.contains("斗羅大陸"),
            "the chapter should have been converted at all, and at the tier asked for"
        )
    }

    /// Converting a listing rewrites identifiers into characters no compiler has heard of.
    func testLeavesCodeListingsAlone() {
        let listing = ArticleBlock(kind: .code, runs: [InlineRun(text: "let 简体 = \"发\"")])
        XCTAssertEqual(listing.rendered(in: script(.phrases, .traditional)), listing)
    }

    // MARK: - The setting

    func testDefaultsToPerCharacterConversion() {
        let settings = ReaderSettings(defaults: scratchDefaults())
        XCTAssertEqual(settings.chineseScript.depth, .characters)
    }

    func testRemembersBothHalvesOfTheChoice() {
        let defaults = scratchDefaults()
        let first = ReaderSettings(defaults: defaults)
        first.chineseScript = script(.phrases, .simplified)

        let reopened = ReaderSettings(defaults: defaults)
        XCTAssertEqual(reopened.chineseScript, script(.phrases, .simplified))
    }

    // MARK: - Helpers

    private var typography: ReaderTypography {
        ReaderTypography(
            body: .systemFont(ofSize: 18), title: .systemFont(ofSize: 22),
            lineSpacing: 8, paragraphSpacing: 12, color: .black
        )
    }

    private func scratchDefaults() -> UserDefaults {
        let suite = "ChineseScriptTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return defaults
    }
}
