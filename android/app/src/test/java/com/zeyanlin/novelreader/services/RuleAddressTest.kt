package com.zeyanlin.novelreader.services

import com.zeyanlin.novelreader.network.SiteWebView
import com.zeyanlin.novelreader.network.WebFetcher
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * A rule is data somebody else wrote. A `javascript:` address in one ran in whatever page the web
 * view held, and that view holds the reader's cookies for every site they are signed in to.
 */
class RuleAddressTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val sites = File(System.getProperty("user.dir"), "../../../dev_docs/novel_reader/sites").canonicalFile

    private val honest: SiteRule by lazy {
        SiteRule.decode(File(sites, "czbooks.json").readText()).copy(
            urls = SiteRule.UrlTemplates("https://czbooks.net/n/{bookId}", "https://czbooks.net/n/{bookId}", "https://czbooks.net/n/{bookId}/{chapterId}"),
            search = SiteRule.Search(SiteRule.Search.Method.GET, "https://czbooks.net/s/{query}", "q", resultLinkSelector = "a"),
            signIn = SiteRule.SignIn("/login", "https://czbooks.net/login"),
        )
    }

    private fun variants(address: (String) -> String): Map<String, SiteRule> = mapOf(
        "urls.book" to honest.copy(urls = honest.urls.copy(book = address(honest.urls.book))),
        "urls.catalog" to honest.copy(urls = honest.urls.copy(catalog = address(honest.urls.catalog))),
        "urls.chapter" to honest.copy(urls = honest.urls.copy(chapter = address(honest.urls.chapter))),
        "search.url" to honest.copy(search = honest.search!!.copy(url = address(honest.search!!.url))),
        "signIn.url" to honest.copy(signIn = honest.signIn!!.copy(url = address(honest.signIn!!.url))),
    )

    private fun text(rule: SiteRule) = SiteRule.json.encodeToString(SiteRule.serializer(), rule)

    @Test
    fun regression_fb20261231a_aRuleWithAnAddressThatIsNotAPageIsRefused() {
        val store = SiteStore(folder.root)
        for (scheme in listOf("javascript", "JavaScript", "file", "data", "intent")) {
            for ((field, rule) in variants { it.replace("https:", "$scheme:") }) {
                val refusal = assertThrows("$field $scheme", SiteStore.ImportError::class.java) { store.import(text(rule)) }
                assertTrue("$field $scheme: ${refusal.message}", refusal.message!!.contains(field))
            }
        }
        for ((field, rule) in variants { it.removePrefix("https:") }) {
            assertThrows("$field without a scheme", SiteStore.ImportError::class.java) { store.import(text(rule)) }
        }
        assertTrue(store.rules.value.isEmpty())
        // Refused for the scheme alone: with a web one, each installs.
        for (scheme in listOf("http", "https", "HTTPS")) {
            for ((_, rule) in variants { it.replace("https:", "$scheme:") }) store.import(text(rule))
        }
        assertEquals(1, store.rules.value.size)
    }

    @Test
    fun everyRuleWeKeepStillImports() {
        val files = sites.listFiles { file -> file.extension == "json" }.orEmpty()
        assertTrue(files.isNotEmpty())
        val store = SiteStore(folder.root)
        files.forEach { store.import(it.readText()) }
        assertEquals(files.size, store.rules.value.size)
    }

    // Installed by a build that did not look: it stays where the reader can see and remove it,
    // and every use of it says why it does nothing.
    @Test
    fun regression_fb20261231a_anInstalledRuleWithSuchAnAddressIsListedButNotUsed() {
        for ((field, rule) in variants { it.replace("https:", "javascript:") }) {
            File(folder.root, "czbooks.json").writeText(text(rule))
            val installed = SiteStore(folder.root).rules.value.single()
            val fetcher = bare<WebFetcher>()
            val books = BookService(fetcher)
            val uses = mapOf<String, suspend () -> Unit>(
                "info" to { books.info(installed, "s6ojkc") },
                "catalog" to { books.catalog(installed, "s6ojkc") },
                "chapter" to { books.chapterParagraphs(installed, "https://czbooks.net/n/s6ojkc/1") },
                "pages" to { books.chapterImages(installed, "https://czbooks.net/n/s6ojkc/1", "1") },
                "search" to { SearchService(fetcher).search("a", installed) },
                "derive" to { SearchDeriver(fetcher).derive(installed, "a") },
            )
            for ((use, run) in uses) {
                val refusal = assertThrows("$field $use", SiteStore.ImportError::class.java) { runBlocking { run() } }
                assertTrue("$field $use: ${refusal.message}", refusal.message!!.contains(field))
            }
        }
    }

    // The engine's own loads never reach `shouldOverrideUrlLoading`, so the view itself is the last
    // place to say no. Reaching the real view is what android.jar answers "not mocked" to.
    @Test
    fun regression_fb20261231a_theWebViewLoadsNothingThatIsNotAPage() {
        var refused = 0
        val view = bare<SiteWebView>().apply { onRefusal = { refused++ } }
        fun reaches(load: () -> Unit) = runCatching(load).exceptionOrNull()?.message.orEmpty().contains("not mocked")

        val hostile = listOf("javascript:alert(1)", "JavaScript:alert(1)", " javascript:alert(1)", "file:///data/x", "data:text/html,x", "intent://x", "content://x", "")
        for ((n, address) in hostile.withIndex()) {
            assertTrue(address, !reaches { view.loadUrl(address) })
            assertTrue(address, !reaches { view.loadUrl(address, emptyMap()) })
            assertEquals(address, 2 * (n + 1), refused)
        }
        for (address in listOf("https://demo.test/", "HTTP://demo.test/", "about:blank")) {
            assertTrue(address, reaches { view.loadUrl(address) })
            assertTrue(address, reaches { view.loadUrl(address, emptyMap()) })
        }
        assertEquals(2 * hostile.size, refused)
    }

    /** An instance whose constructor never ran: a WebView cannot be built off a device. */
    private inline fun <reified T> bare(): T {
        val type = Class.forName("sun.misc.Unsafe")
        val unsafe = type.getDeclaredField("theUnsafe").apply { isAccessible = true }.get(null)
        return type.getMethod("allocateInstance", Class::class.java).invoke(unsafe, T::class.java) as T
    }
}
