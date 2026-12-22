package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.zeyanlin.novelreader.data.Book
import com.zeyanlin.novelreader.data.Chapter
import com.zeyanlin.novelreader.describe
import com.zeyanlin.novelreader.services.ChineseText
import com.zeyanlin.novelreader.services.FeedService
import kotlinx.coroutines.CancellationException

/** A long press on a catalog row: the chapter's text, read without moving the reading position. */
@Composable
fun ChapterPreviewDialog(book: Book, chapter: Chapter, onOpen: () -> Unit, onDismiss: () -> Unit) {
    val app = app()
    val p = LocalPalette.current
    val clipboard = LocalClipboardManager.current
    val script = app.reader.chineseScript
    var text by remember(chapter.id) { mutableStateOf<String?>(null) }
    var failure by remember(chapter.id) { mutableStateOf<String?>(null) }
    LaunchedEffect(chapter.id) {
        try {
            val shown = app.paragraphs(book, chapter).joinToString("\n")
            if (shown.isBlank()) failure = "這一章沒有內容。" else text = ChineseText.rendered(shown, script)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            failure = describe(e)
        }
    }
    val maxHeight = (LocalConfiguration.current.screenHeightDp * 0.7f).dp
    Dialog(onDismiss, DialogProperties(usePlatformDefaultWidth = false)) {
        Column(
            Modifier.width(340.dp).heightIn(max = maxHeight).clip(RoundedCornerShape(34.dp)).background(p.card)
                .padding(20.dp),
        ) {
            Text(
                remember(chapter.title, script) { ChineseText.rendered(chapter.title, script) },
                style = Type.headline, color = p.label,
            )
            Spacer(Modifier.height(14.dp))
            Box(Modifier.weight(1f, fill = false).fillMaxWidth().heightIn(min = 120.dp), contentAlignment = Alignment.TopStart) {
                val body = text
                when {
                    body != null -> SelectionContainer {
                        Text(
                            body, style = Type.subheadline.copy(lineHeight = 26.sp), color = p.label,
                            modifier = Modifier.verticalScroll(rememberScrollState()),
                        )
                    }
                    failure != null -> Text(
                        failure!!, style = Type.footnote, color = p.secondary, textAlign = TextAlign.Center,
                        modifier = Modifier.fillMaxWidth().align(Alignment.Center),
                    )
                    else -> Spinner(Modifier.align(Alignment.Center))
                }
            }
            Spacer(Modifier.height(18.dp))
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                AlertButton("閱讀", Modifier.fillMaxWidth(), bold = true, onClick = onOpen)
                if (FeedService.isWeb(chapter.url)) {
                    AlertButton("拷貝連結", Modifier.fillMaxWidth(), bold = false) {
                        clipboard.setText(AnnotatedString(chapter.url))
                        onDismiss()
                    }
                }
            }
        }
    }
}
