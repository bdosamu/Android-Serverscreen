package com.serverscreen

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.Typeface
import android.os.Build
import android.preference.PreferenceManager
import android.util.AttributeSet
import android.view.View
import kotlin.math.ceil

/**
 * Custom View that renders a terminal cell grid using Canvas.drawText.
 * Each cell = 1 character + foreground/background color.
 * No scrollback - only the visible screen is rendered.
 */
class ConsoleView(context: Context, attrs: AttributeSet) : View(context, attrs) {

    // /dev/vcsa stores VGA hardware-order palette indices (not ANSI order):
    // 0 black, 1 blue, 2 green, 3 cyan, 4 red, 5 magenta, 6 yellow/brown,
    // 7 light gray, 8 dark gray, 9 bright blue, 10 bright green,
    // 11 bright cyan, 12 bright red, 13 bright magenta, 14 yellow, 15 white.
    // The Linux kernel's ANSI -> VGA color_table maps e.g. ANSI 33 (yellow)
    // to index 6, and default foregrounds using VGA 14 to yellow.
    private val vgaPalette = intArrayOf(
        0xFF000000.toInt(), // 0: black
        0xFF4C7DFF.toInt(), // 1: blue
        0xFF22B455.toInt(), // 2: green
        0xFF16BFC0.toInt(), // 3: cyan
        0xFFF25555.toInt(), // 4: red
        0xFFD05BE0.toInt(), // 5: magenta
        0xFFE0A800.toInt(), // 6: brown/yellow
        0xFFD4D4D4.toInt(), // 7: light gray
        0xFF808080.toInt(), // 8: dark gray
        0xFF7CAEFF.toInt(), // 9: bright blue
        0xFF5CE08A.toInt(), // 10: bright green
        0xFF4CE8EE.toInt(), // 11: bright cyan
        0xFFFF7A7A.toInt(), // 12: bright red
        0xFFF58CE8.toInt(), // 13: bright magenta
        0xFFFFE066.toInt(), // 14: yellow
        0xFFFFFFFF.toInt()  // 15: white
    )

    // Amber monochrome theme, in VGA index order.
    private val amberPalette = intArrayOf(
        0xFF0A0700.toInt(), // 0: background
        0xFF6B4218.toInt(), // 1
        0xFF8A561E.toInt(), // 2
        0xFFA86A24.toInt(), // 3
        0xFF9A5E20.toInt(), // 4
        0xFFBE782A.toInt(), // 5
        0xFFD68E30.toInt(), // 6
        0xFFE2A64A.toInt(), // 7
        0xFF7A5A36.toInt(), // 8
        0xFFCC8C34.toInt(), // 9
        0xFFE8A63C.toInt(), // 10
        0xFFF2B450.toInt(), // 11
        0xFFF09A40.toInt(), // 12
        0xFFF6AE5C.toInt(), // 13
        0xFFFFC857.toInt(), // 14
        0xFFFFE9B8.toInt()  // 15
    )

    // High-contrast monochrome theme, in VGA index order.
    private val whitePalette = intArrayOf(
        0xFF000000.toInt(), // 0: background
        0xFF666666.toInt(), // 1
        0xFF808080.toInt(), // 2
        0xFF909090.toInt(), // 3
        0xFF7A7A7A.toInt(), // 4
        0xFF9A9A9A.toInt(), // 5
        0xFFADADAD.toInt(), // 6
        0xFFD9D9D9.toInt(), // 7
        0xFF8C8C8C.toInt(), // 8
        0xFFC4C4C4.toInt(), // 9
        0xFFD0D0D0.toInt(), // 10
        0xFFE4E4E4.toInt(), // 11
        0xFFB8B8B8.toInt(), // 12
        0xFFDDDDDD.toInt(), // 13
        0xFFF5F5F5.toInt(), // 14
        0xFFFFFFFF.toInt()  // 15: white
    )

    // Theme palettes (name -> 16 colors)
    private val themes = mapOf(
        "green" to vgaPalette,
        "amber" to amberPalette,
        "white" to whitePalette
    )

    // Cell grid state
    private var rows = 24
    private var cols = 80
    private var cursorRow = 0
    private var cursorCol = 0
    private var cells = IntArray(24 * 80) // packed: (char << 16) | (fg << 8) | bg

    // Paint objects (reused)
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        isDither = false
        isLinearText = true
    }
    private val bgPaint = Paint()
    private val cursorPaint = Paint()

    // Font metrics
    private var cellWidth = 0f
    private var cellHeight = 0f
    private var fontAscent = 0f
    private var fontDescent = 0f
    private var baseline = 0f
    private var viewWidth = 0
    private var viewHeight = 0
    private var configuredTextSizePx = 0f

    // Settings
    private var currentTheme = "green"
    private var vibrateOnBell = false
    private var showHostBackgrounds = false

    // Visible dirty rect for partial invalidation
    @Suppress("unused")
    private val dirtyRect = Rect()

    init {
        // Some OEM dark modes (MIUI/HyperOS Smart Dark) apply a "lighten"
        // color transform to views that draw text, which would turn the
        // console's black background white. Opt this canvas out entirely.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            setForceDarkAllowed(false)
        }
        textPaint.typeface = Typeface.MONOSPACE
        loadSettings()
        updateFontMetrics()
    }

    private fun loadSettings() {
        val prefs = PreferenceManager.getDefaultSharedPreferences(context)
        val fontSizeSp = prefs.getString("font_size", "14")?.toIntOrNull() ?: 14
        currentTheme = prefs.getString("theme", "green") ?: "green"
        vibrateOnBell = prefs.getBoolean("vibration", false)
        showHostBackgrounds = prefs.getBoolean("show_backgrounds", false)
        configuredTextSizePx = fontSizeSp.coerceAtLeast(1) * resources.displayMetrics.scaledDensity
    }

    fun applySettings() {
        loadSettings()
        updateFontMetrics()
        requestLayout()
        invalidate()
    }

    private fun updateFontMetrics() {
        val configured = if (configuredTextSizePx > 0f) configuredTextSizePx else 14f * resources.displayMetrics.scaledDensity
        textPaint.textSize = configured
        val configuredMetrics = textPaint.fontMetrics
        val naturalWidth = textPaint.measureText("W").coerceAtLeast(1f)
        val naturalHeight = (configuredMetrics.descent - configuredMetrics.ascent).coerceAtLeast(1f)

        if (viewWidth > 0 && viewHeight > 0 && rows > 0 && cols > 0) {
            cellWidth = viewWidth.toFloat() / cols
            cellHeight = viewHeight.toFloat() / rows
            // Scale the glyphs down when the host console has more rows/cols
            // than the configured font size can fit on screen.
            val maxByWidth = configured * cellWidth * 0.95f / naturalWidth
            val maxByHeight = configured * cellHeight * 0.95f / naturalHeight
            textPaint.textSize = minOf(configured, maxByWidth, maxByHeight).coerceAtLeast(1f)
        } else {
            cellWidth = naturalWidth * 1.2f
            cellHeight = naturalHeight * 1.2f
        }

        val fm = textPaint.fontMetrics
        fontAscent = fm.ascent
        fontDescent = fm.descent
        baseline = cellHeight * 0.5f - (fontAscent + fontDescent) * 0.5f
        cursorPaint.color = 0xFFFFFFFF.toInt()
        cursorPaint.style = Paint.Style.FILL
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val widthMode = MeasureSpec.getMode(widthMeasureSpec)
        val heightMode = MeasureSpec.getMode(heightMeasureSpec)
        val widthSize = MeasureSpec.getSize(widthMeasureSpec)
        val heightSize = MeasureSpec.getSize(heightMeasureSpec)

        val measuredWidth = if (widthMode == MeasureSpec.EXACTLY) widthSize else ceil(cols * cellWidth).toInt()
        val measuredHeight = if (heightMode == MeasureSpec.EXACTLY) heightSize else ceil(rows * cellHeight).toInt()

        setMeasuredDimension(measuredWidth, measuredHeight)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        viewWidth = w
        viewHeight = h
        // Recalculate cell metrics for the current rows/cols and view size.
        updateFontMetrics()
    }

    override fun onDraw(canvas: Canvas) {
        val palette = themes[currentTheme] ?: vgaPalette

        // Draw background for all cells first (faster than per-cell)
        canvas.drawColor(palette[0]) // Default background (black)

        // Draw each cell
        var index = 0
        for (r in 0 until rows) {
            val y = r * cellHeight
            for (c in 0 until cols) {
                val packed = cells[index]
                val ch = (packed shr 16) and 0xFFFF
                val fg = (packed shr 8) and 0xFF
                val bg = packed and 0xFF

                if (ch != 0 || bg != 0) {
                    val x = c * cellWidth
                    val fgIndex = fg and 0xF
                    val bgIndex = bg and 0x7
                    if (showHostBackgrounds) {
                        // Background sent by the server program
                        if (bgIndex != 0) {
                            bgPaint.color = palette[bgIndex]
                            canvas.drawRect(x, y, x + cellWidth, y + cellHeight, bgPaint)
                        }
                        // Foreground character
                        if (ch != 0) {
                            textPaint.color = palette[fgIndex]
                            canvas.drawText(ch.toChar().toString(), x, y + baseline, textPaint)
                        }
                    } else {
                        // Flat black background for readability. Programs often
                        // paint blue panels (htop/btop) or colored directory boxes
                        // (ls) for emphasis; keep only the text color. For
                        // reverse-video cells the fg is black on a colored bg,
                        // so use the bg color as the text color instead.
                        if (ch != 0) {
                            val colorIndex = if (fgIndex == 0 && bgIndex != 0) bgIndex else fgIndex
                            textPaint.color = palette[colorIndex]
                            canvas.drawText(ch.toChar().toString(), x, y + baseline, textPaint)
                        }
                    }
                }
                index++
            }
        }

        // Draw cursor (block)
        if (cursorRow < rows && cursorCol < cols) {
            val x = cursorCol * cellWidth
            val y = cursorRow * cellHeight
            val idx = cursorRow * cols + cursorCol
            val packed = cells[idx]
            val fgIndex = (packed shr 8) and 0xF
            val bgIndex = packed and 0x7
            val displayFg: Int
            val displayBg: Int
            if (showHostBackgrounds) {
                displayFg = palette[fgIndex]
                displayBg = palette[bgIndex]
            } else if (fgIndex == 0 && bgIndex != 0) {
                displayFg = palette[bgIndex]
                displayBg = palette[0]
            } else {
                displayFg = palette[fgIndex]
                displayBg = palette[0]
            }
            cursorPaint.color = displayFg // Use displayed fg color for cursor block
            canvas.drawRect(x, y, x + cellWidth, y + cellHeight, cursorPaint)
            // Draw character on top in displayed bg color
            val ch = (packed shr 16) and 0xFFFF
            if (ch != 0) {
                textPaint.color = displayBg
                canvas.drawText(ch.toChar().toString(), x, y + baseline, textPaint)
            }
        }
    }

    // Called from ConsoleService when a full frame arrives
    fun setFullFrame(newRows: Int, newCols: Int, newCursorRow: Int, newCursorCol: Int, data: ByteArray) {
        rows = newRows
        cols = newCols
        cursorRow = newCursorRow
        cursorCol = newCursorCol

        // The view keeps its screen size, so onSizeChanged won't fire when
        // the remote console dimensions change. Recompute here.
        updateFontMetrics()

        val newSize = rows * cols
        if (cells.size != newSize) {
            cells = IntArray(newSize)
        }

        // data format: 4 bytes per cell (char:2 LE, fg:1, bg:1)
        var offset = 0
        for (i in 0 until newSize) {
            if (offset + 3 < data.size) {
                val ch = (data[offset].toInt() and 0xFF) or ((data[offset + 1].toInt() and 0xFF) shl 8)
                val fg = data[offset + 2].toInt() and 0xFF
                val bg = data[offset + 3].toInt() and 0xFF
                cells[i] = (ch shl 16) or (fg shl 8) or bg
                offset += 4
            } else {
                cells[i] = 0
            }
        }

        post { requestLayout(); invalidate() }
    }

    // Called from ConsoleService when a diff frame arrives
    fun applyDiff(count: Int, diffData: ByteArray, newCursorRow: Int, newCursorCol: Int) {
        var offset = 0
        repeat(count) {
            if (offset + 7 < diffData.size) {
                val row = (diffData[offset].toInt() and 0xFF) or ((diffData[offset + 1].toInt() and 0xFF) shl 8)
                val col = (diffData[offset + 2].toInt() and 0xFF) or ((diffData[offset + 3].toInt() and 0xFF) shl 8)
                val ch = (diffData[offset + 4].toInt() and 0xFF) or ((diffData[offset + 5].toInt() and 0xFF) shl 8)
                val fg = diffData[offset + 6].toInt() and 0xFF
                val bg = diffData[offset + 7].toInt() and 0xFF

                if (row < rows && col < cols) {
                    cells[row * cols + col] = (ch shl 16) or (fg shl 8) or bg
                }
                offset += 8
            }
        }
        cursorRow = newCursorRow
        cursorCol = newCursorCol

        post { invalidate() }
    }

    fun triggerBell() {
        if (vibrateOnBell) {
            performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS)
        } else {
            post { invalidate() }
        }
    }
}