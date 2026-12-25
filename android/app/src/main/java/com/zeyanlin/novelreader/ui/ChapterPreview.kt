package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.style.LineHeightStyle
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.zeyanlin.novelreader.App
import com.zeyanlin.novelreader.data.Book
import com.zeyanlin.novelreader.data.Chapter
import com.zeyanlin.novelreader.describe
import com.zeyanlin.novelreader.services.ArticleBlock
import com.zeyanlin.novelreader.services.ChineseText
import com.zeyanlin.novelreader.services.ComicPages
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlinx.coroutines.CancellationException
import java.io.File

private sealed interface Preview {
    class Prose(val pieces: List<String>) : Preview

    /** Each block a stored picture or its text. */
    class Illustrated(val blocks: List<Pair<Picture?, String>>) : Preview

    class Pages(val pages: List<ComicPages.Page>) : Preview

    class Failed(val message: String) : Preview
}

private const val EMPTY = "這一章沒有內容。"

private suspend fun App.preview(book: Book, chapter: Chapter): Preview {
    val script = reader.chineseScript
    if (book.kind == SiteRule.Kind.COMIC) {
        return comicPages(book, chapter).takeIf { it.isNotEmpty() }?.let { Preview.Pages(it) } ?: Preview.Failed(EMPTY)
    }
    if (book.kind == SiteRule.Kind.FEED) {
        val blocks = library.articleBlocks(chapter.id)?.let { ArticleBlock.decode(it) }.orEmpty().map { block ->
            val image = block.image
            val file = image?.file
            val picture = if (file != null && (image.width ?: 0) > 0 && (image.height ?: 0) > 0) {
                Picture(feeds.imageFile(chapter.id, file), image.width!!, image.height!!)
            } else {
                null
            }
            picture to ChineseText.rendered(block.plainText, script)
        }
        if (blocks.any { it.first != null }) return Preview.Illustrated(blocks.filter { it.first != null || it.second.isNotBlank() })
    }
    val paragraphs = paragraphs(book, chapter)
    if (paragraphs.all { it.isBlank() }) return Preview.Failed(EMPTY)
    return Preview.Prose(paragraphs.chunked(100) { it.joinToString("\n") })
}

/** A long press on a catalog row: the whole chapter, whatever it is made of, read without moving the reading position. */
@Composable
fun ChapterPreviewDialog(book: Book, chapter: Chapter, onDismiss: () -> Unit) {
    // On black whatever the page underneath, as the comic reader is.
    if (book.kind == SiteRule.Kind.COMIC) {
        IosTheme(dark = true) { PreviewDialog(book, chapter, Color.Black, onDismiss) }
    } else {
        PreviewDialog(book, chapter, LocalPalette.current.card, onDismiss)
    }
}

@Composable
private fun PreviewDialog(book: Book, chapter: Chapter, background: Color, onDismiss: () -> Unit) {
    val app = app()
    val p = LocalPalette.current
    val script = app.reader.chineseScript
    val preview by produceState<Preview?>(null, chapter.id) {
        value = try {
            app.preview(book, chapter)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Preview.Failed(describe(e))
        }
    }
    val maxHeight = (LocalConfiguration.current.screenHeightDp * 0.7f).dp
    val prose = Type.subheadline.copy(lineHeight = 26.sp)
    Dialog(onDismiss, DialogProperties(usePlatformDefaultWidth = false)) {
        Column(Modifier.width(340.dp).heightIn(max = maxHeight).clip(RoundedCornerShape(34.dp)).background(background)) {
            Text(
                remember(chapter.title, script) { ChineseText.rendered(chapter.title, script) },
                style = Type.headline, color = p.label, modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 20.dp, bottom = 14.dp),
            )
            Box(Modifier.weight(1f, fill = false).fillMaxWidth().heightIn(min = 120.dp), contentAlignment = Alignment.TopStart) {
                when (val shown = preview) {
                    is Preview.Prose -> SelectionContainer {
                        var laidOut by remember { mutableIntStateOf(1) }
                        LaunchedEffect(shown) {
                            while (laidOut < shown.pieces.size) {
                                withFrameNanos {}
                                laidOut++
                            }
                        }
                        Column(Modifier.verticalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, bottom = 20.dp)) {
                            shown.pieces.take(laidOut).forEachIndexed { index, piece ->
                                Text(
                                    remember(piece, script) { ChineseText.rendered(piece, script) },
                                    style = prose.copy(
                                        lineHeightStyle = LineHeightStyle(
                                            LineHeightStyle.Alignment.Proportional,
                                            if (index == 0) LineHeightStyle.Trim.FirstLineTop else LineHeightStyle.Trim.None,
                                        ),
                                    ),
                                    color = p.label, modifier = Modifier.fillMaxWidth(),
                                )
                            }
                        }
                    }
                    is Preview.Illustrated -> LazyColumn(
                        contentPadding = PaddingValues(start = 20.dp, end = 20.dp, bottom = 20.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        items(shown.blocks) { (picture, text) ->
                            if (picture != null) {
                                Box(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) { ArticlePicture(picture, 300.dp, maxHeight) }
                            } else {
                                Text(text, style = prose, color = p.label)
                            }
                        }
                    }
                    is Preview.Pages -> {
                        val ratios = remember { HashMap<File, Float>() }
                        LazyColumn { items(shown.pages, key = { it.index }) { ComicPageView(it, chapter.url, ratios, Modifier) } }
                    }
                    is Preview.Failed -> Text(
                        shown.message, style = Type.footnote, color = p.secondary, textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth().align(Alignment.Center).padding(start = 20.dp, end = 20.dp, bottom = 20.dp),
                    )
                    null -> Spinner(Modifier.align(Alignment.Center))
                }
            }
        }
    }
}
