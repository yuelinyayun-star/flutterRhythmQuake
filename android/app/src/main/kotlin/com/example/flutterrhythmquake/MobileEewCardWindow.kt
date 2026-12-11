package com.example.flutterrhythmquake

import android.animation.Animator
import android.animation.ArgbEvaluator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.app.Activity
import android.app.ActivityOptions
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.hardware.display.DisplayManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.Layout
import android.text.StaticLayout
import android.text.TextPaint
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Display
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.VelocityTracker
import android.view.WindowManager
import android.view.animation.Interpolator
import android.view.animation.LinearInterpolator
import android.view.animation.OvershootInterpolator
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlin.math.abs
import kotlin.math.roundToInt

internal class MobileEewCardWindow(
    activity: Activity,
    messenger: BinaryMessenger,
) {
    private val app = activity.applicationContext
    private val channel = MethodChannel(messenger, "flutterrhythmquake/mobile_eew_card")
    private val context by lazy {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val display = app.getSystemService(DisplayManager::class.java)
                .getDisplay(Display.DEFAULT_DISPLAY)
            app.createDisplayContext(display)
                .createWindowContext(WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY, null)
        } else {
            app
        }
    }
    private val windows by lazy { context.getSystemService(WindowManager::class.java) }
    private var card: Card? = null
    private var displayedId: Long? = null
    private var dismissedId: Long? = null
    private var dismissing = false
    private val mainHandler = Handler(Looper.getMainLooper())
    private var activityResumed = false
    private var pendingOpenId: Long? = null
    private var openGeneration = 0L

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "requestPermission" -> {
                        if (!Settings.canDrawOverlays(app)) {
                            activity.startActivity(Intent(
                                Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                                Uri.parse("package:${app.packageName}"),
                            ))
                        }
                    }
                    "presentEewCard" -> present(call.arguments as Map<*, *>)
                    "closeEewCard" -> close()
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                result.success(null)
            } catch (error: RuntimeException) {
                result.error("mobile_eew_card_window", error.message, null)
            }
        }
    }

    private fun dp(value: Int) = (value * context.resources.displayMetrics.density).roundToInt()
    private val maxPullReveal: Float get() = dp(88).toFloat()
    private val cardBase = 0xF0121318.toInt()
    private val mainText = Color.WHITE
    private val secondaryText = 0xFF94A3B8.toInt()
    private val easeOut = PathInterpolator(0.18f, 0.8f, 0.28f, 1f)
    private val easeIn = PathInterpolator(0.4f, 0f, 0.9f, 1f)
    private val colors = ArgbEvaluator()

    private fun present(frame: Map<*, *>) {
        val id = (frame["popupId"] as Number).toLong()
        if (id == dismissedId) return
        if (!Settings.canDrawOverlays(app)) {
            removeCard()
            return
        }
        // Invalidate the outgoing card before installing a replacement. In
        // particular a late close animation must never remove a newly shown ID.
        if (dismissing) removeCard()
        val existing = card
        val content = existing ?: Card()
        val entering = displayedId != id
        if (entering) {
            content.clearGesture?.invoke()
            pendingOpenId = null
            ++openGeneration
            content.cancelPose()
            content.cancelReveal()
            content.reveal = 0f
            content.hasPullRoom = false
            content.setGrabber(0f)
        }
        // HTML .phone-stage p-4 (sm:p-6) and .card-ios w-full max-w-[420px].
        val displayWidth = context.resources.displayMetrics.widthPixels
        val large = displayWidth >= dp(640)
        val stageInset = dp(if (large) 24 else 16)
        val faceWidth = minOf(dp(420), displayWidth - 2 * stageInset).coerceAtLeast(dp(1))
        val width = faceWidth + 2 * content.shadowSide
        content.bind(frame, entering)
        content.measureAt(faceWidth, large)
        displayedId = id

        if (existing == null) {
            bindGestures(content)
            content.pose = Pose(-dp(36).toFloat(), 0.86f, 0.82f, 0f)
            val params = WindowManager.LayoutParams(
                width, content.windowHeight, WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
                y = stageInset
                title = "RhythmQuake EEW card"
            }
            windows.addView(content.root, params)
            card = content
        } else {
            updateWindow(content, width)
        }
        if (entering) {
            content.pose = Pose(-dp(36).toFloat(), 0.86f, 0.82f, 0f)
            val start = content.pose
            val peak = Pose(dp(4).toFloat(), 1.012f, 1.015f, 1f)
            content.animatePose(440, LinearInterpolator()) { fraction ->
                if (fraction < 0.64f) {
                    start.mix(peak, easeOut.getInterpolation(fraction / 0.64f))
                } else {
                    peak.mix(Pose(), easeOut.getInterpolation((fraction - 0.64f) / 0.36f))
                }
            }
        }
    }

    private fun updateWindow(content: Card, width: Int? = null) {
        if (card !== content) return
        val params = content.root.layoutParams as WindowManager.LayoutParams
        val nextWidth = width ?: params.width
        if (params.width == nextWidth && params.height == content.windowHeight) return
        params.width = nextWidth
        params.height = content.windowHeight
        windows.updateViewLayout(content.root, params)
    }

    private fun setPullRoom(content: Card, enabled: Boolean) {
        if (card !== content || content.hasPullRoom == enabled) return
        content.hasPullRoom = enabled
        updateWindow(content)
    }

    private fun springBack(content: Card) {
        content.cancelReveal()
        if (content.reveal > 0f) {
            val start = content.reveal
            val grabberStart = content.grabberProgress
            val animation = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 320
                interpolator = easeOut
                addUpdateListener {
                    val progress = it.animatedValue as Float
                    content.reveal = start * (1f - progress)
                    content.setGrabber(grabberStart * (1f - progress))
                }
                addListener(object : AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: Animator) {
                        if (content.revealAnimation !== animation) return
                        content.revealAnimation = null
                        setPullRoom(content, false)
                    }
                })
            }
            content.revealAnimation = animation
            animation.start()
        } else {
            content.setGrabber(0f)
            setPullRoom(content, false)
        }
        val start = content.pose
        val settle = OvershootInterpolator(0.62f)
        content.animatePose(285, LinearInterpolator()) { progress ->
            val spring = settle.getInterpolation(progress)
            start.mix(Pose(), spring).copy(alpha = lerp(start.alpha, 1f, easeOut.getInterpolation(progress)))
        }
    }

    private fun bindGestures(content: Card) {
        val view = content.cardView
        val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        val fastSwipe = dp(900)
        val deliberatePull = maxOf(dp(56), touchSlop * 3)
        val fastPull = dp(650)
        var startX = 0f
        var startY = 0f
        var touchId: Long? = null
        var axis = 0 // undecided, upward, downward, rejected
        var ticked = false
        var velocity: VelocityTracker? = null

        fun clear() {
            velocity?.recycle()
            velocity = null
            view.isPressed = false
            touchId = null
        }

        fun track(event: MotionEvent) {
            val tracker = velocity ?: return
            val sample = MotionEvent.obtain(event)
            sample.offsetLocation(event.rawX - event.x, event.rawY - event.y)
            tracker.addMovement(sample)
            sample.recycle()
        }

        view.setOnClickListener { openApp(content) }
        view.setOnTouchListener { _, event ->
            val dx = event.rawX - startX
            val dy = event.rawY - startY
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    clear()
                    if (!dismissing && pendingOpenId == null && displayedId != null) {
                        content.cancelPose()
                        content.cancelReveal()
                        content.reveal = 0f
                        content.setGrabber(0f)
                        setPullRoom(content, false)
                        startX = event.rawX
                        startY = event.rawY
                        touchId = displayedId
                        axis = 0
                        ticked = false
                        velocity = VelocityTracker.obtain()
                        track(event)
                        view.isPressed = true
                        content.animateTo(Pose(scaleX = 0.985f, scaleY = 0.985f), 90, easeOut)
                    }
                }
                MotionEvent.ACTION_MOVE -> if (touchId != null && touchId == displayedId) {
                    track(event)
                    if (axis == 0 && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                        axis = if (abs(dy) > abs(dx)) { if (dy < 0) 1 else 2 } else 3
                        view.isPressed = false
                        content.cancelPose()
                        if (axis == 2) {
                            content.pose = Pose()
                            setPullRoom(content, true)
                        }
                        if (axis == 3) springBack(content)
                    }
                    if (axis == 1) {
                        val translation = dy.coerceIn(-content.containerHeight.toFloat(), 0f)
                        val progress = (-translation / dp(105)).coerceIn(0f, 1f)
                        val scale = lerp(1f, 0.92f, progress)
                        content.pose = Pose(translation, scale, scale, lerp(1f, 0.52f, progress))
                    }
                    if (axis == 2) {
                        val travel = (dy - touchSlop).coerceAtLeast(0f)
                        content.reveal = (travel * 0.96f / (1f + travel / dp(620)))
                            .coerceIn(0f, maxPullReveal)
                        val arm = ((dy - deliberatePull + dp(14)) / dp(14)).coerceIn(0f, 1f)
                        content.setGrabber(arm)
                        if (!ticked && dy >= deliberatePull) {
                            ticked = true
                            view.performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
                        }
                        // A full pull commits on MOVE, not after the user lifts.
                        if (content.reveal >= maxPullReveal && dy > abs(dx)) {
                            clear()
                            openApp(content)
                        }
                    }
                }
                MotionEvent.ACTION_POINTER_DOWN, MotionEvent.ACTION_CANCEL -> {
                    if (touchId != null && touchId == displayedId) springBack(content)
                    clear()
                }
                MotionEvent.ACTION_UP -> {
                    val same = touchId != null && touchId == displayedId && !dismissing
                    track(event)
                    velocity?.computeCurrentVelocity(1000)
                    val speed = velocity?.yVelocity ?: 0f
                    val close = same && axis == 1 && -dy > abs(dx) &&
                        (-dy >= dp(40) || (-dy >= dp(16) && speed <= -fastSwipe))
                    val open = same && axis == 2 && dy > abs(dx) &&
                        (dy >= deliberatePull || (dy >= maxOf(touchSlop * 2, dp(28)) && speed >= fastPull))
                    val tap = same && axis == 0 && abs(dx) <= touchSlop && abs(dy) <= touchSlop
                    clear()
                    when {
                        close -> dismiss()
                        open -> openApp(content)
                        tap -> view.performClick()
                        same -> springBack(content)
                    }
                }
            }
            true
        }
        content.clearGesture = { clear() }
    }

    private fun openApp(content: Card) {
        val id = displayedId ?: return
        if (card !== content || dismissing || pendingOpenId != null) return
        pendingOpenId = id
        val generation = ++openGeneration
        content.cancelReveal()
        content.animateTo(content.pose.copy(scaleX = 1.04f, scaleY = 1.04f, alpha = 0.66f), 105, easeOut) {
            if (card === content && displayedId == id && pendingOpenId == id && openGeneration == generation) {
                launchApp(content, id, generation)
            }
        }
    }

    private fun launchApp(content: Card, id: Long, generation: Long) {
        if (activityResumed) {
            finishOpen()
            return
        }
        try {
            val launch = app.packageManager.getLaunchIntentForPackage(app.packageName)
                ?: error("RhythmQuake launch intent unavailable")
            val source = content.cardView
            val options = ActivityOptions.makeClipRevealAnimation(source, 0, 0, source.width, source.height)
            app.startActivity(
                launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
                options.toBundle(),
            )
            // Background launch can be denied silently. Confirm through Activity resume.
            mainHandler.postDelayed({
                if (openGeneration == generation && pendingOpenId == id && card === content) {
                    pendingOpenId = null
                    springBack(content)
                }
            }, 3000)
        } catch (error: RuntimeException) {
            pendingOpenId = null
            springBack(content)
            Log.w("MobileEewCard", "Unable to open RhythmQuake from the popup", error)
        }
    }

    fun setActivityResumed(resumed: Boolean) {
        activityResumed = resumed
        if (resumed) finishOpen()
    }

    private fun finishOpen() {
        val id = pendingOpenId ?: return
        if (displayedId != id) return
        pendingOpenId = null
        dismissedId = id
        val content = card ?: return
        dismissing = true
        content.clearGesture?.invoke()
        content.animateTo(content.pose.copy(scaleX = 1.045f, scaleY = 1.045f, alpha = 0f), 155, easeOut) {
            if (card === content && displayedId == id) {
                removeCard()
                channel.invokeMethod("dismissEewCard", id)
            }
        }
    }

    private fun dismiss() {
        val id = displayedId ?: return
        if (dismissing) return
        dismissedId = id
        val content = card ?: run {
            displayedId = null
            channel.invokeMethod("dismissEewCard", id)
            return
        }
        dismissing = true
        content.clearGesture?.invoke()
        pendingOpenId = null
        content.cancelReveal()
        channel.invokeMethod("dismissEewCard", id)
        val offscreen = maxOf(dp(120), content.containerHeight)
        content.animateTo(Pose(-offscreen.toFloat(), 0.82f, 0.78f, 0f), 230, easeIn) {
            if (card === content && displayedId == id) removeCard()
        }
    }

    private fun close() {
        val content = card ?: return
        if (dismissing) return
        dismissing = true
        pendingOpenId = null
        content.clearGesture?.invoke()
        content.cancelReveal()
        val finish = Pose(content.pose.y - dp(12), 0.95f, 0.95f, 0f)
        content.animateTo(finish, 220, PathInterpolator(0.4f, 0f, 0.2f, 1f)) {
            if (card === content) removeCard()
        }
    }

    private fun removeCard() {
        val content = card
        card = null
        displayedId = null
        pendingOpenId = null
        ++openGeneration
        dismissing = false
        if (content == null) return
        content.clearGesture?.invoke()
        content.disposeVisuals()
        windows.removeViewImmediate(content.root)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        removeCard()
    }

    private data class Pose(val y: Float = 0f, val scaleX: Float = 1f, val scaleY: Float = 1f, val alpha: Float = 1f) {
        fun mix(to: Pose, t: Float) = Pose(
            lerp(y, to.y, t), lerp(scaleX, to.scaleX, t),
            lerp(scaleY, to.scaleY, t), lerp(alpha, to.alpha, t),
        )
    }

    private companion object {
        fun lerp(start: Float, end: Float, t: Float) = start + (end - start) * t
        val clockPattern = Regex("^([0-9]+):([0-5][0-9])$")
    }


    private fun panel(fill: Int, stroke: Int, radius: Int) = GradientDrawable().apply {
        setColor(fill)
        cornerRadius = dp(radius).toFloat()
        if (Color.alpha(stroke) > 0) setStroke(dp(1), stroke)
    }

    private fun label(size: Int, bold: Boolean = false, lines: Int = 1, numeric: Boolean = false) =
        TextView(context).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, size.toFloat())
            setTextColor(if (bold) mainText else secondaryText)
            typeface = Typeface.create("sans-serif", if (bold) Typeface.BOLD else Typeface.NORMAL)
            includeFontPadding = false
            maxLines = lines
            ellipsize = TextUtils.TruncateAt.END
            if (numeric) fontFeatureSettings = "'tnum' 1"
        }

    private fun fitLabel(
        maxSp: Int, minSp: Int, lines: Int, bold: Boolean, numeric: Boolean = false,
        lineRatio: Float = 1.5f,
    ) = PrototypeText(maxSp, minSp, lines, bold, numeric, lineRatio)

    private inner class PrototypeText(
        initialSp: Int, private val minSp: Int, private val lines: Int, bold: Boolean, numeric: Boolean,
        private val lineRatio: Float,
    ) : TextView(context) {
            private var maxSp = initialSp

            fun setPrototypeSize(value: Int) {
                if (maxSp == value) return
                maxSp = value
                setTextSize(TypedValue.COMPLEX_UNIT_SP, value.toFloat())
            }

            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val width = (MeasureSpec.getSize(widthMeasureSpec) - compoundPaddingLeft - compoundPaddingRight)
                    .coerceAtLeast(1)
                if (MeasureSpec.getMode(widthMeasureSpec) != MeasureSpec.UNSPECIFIED && text.isNotEmpty()) {
                    val height = if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.UNSPECIFIED) {
                        Int.MAX_VALUE
                    } else {
                        (MeasureSpec.getSize(heightMeasureSpec) - compoundPaddingTop - compoundPaddingBottom)
                            .coerceAtLeast(1)
                    }
                    val measurePaint = TextPaint(paint)
                    fun fits(size: Int): Boolean {
                        measurePaint.textSize = TypedValue.applyDimension(
                            TypedValue.COMPLEX_UNIT_SP, size.toFloat(), resources.displayMetrics,
                        )
                        if (lines == 1 && ('\n' in text ||
                            measurePaint.measureText(text, 0, text.length) > width)
                        ) return false
                        // No ellipsis during fitting: lastLineEnd alone would report
                        // false success for already ellipsized titles and place names.
                        val builder = StaticLayout.Builder.obtain(text, 0, text.length, measurePaint, width)
                            .setIncludePad(false)
                            .setMaxLines(lines)
                            .setEllipsize(TextUtils.TruncateAt.END)
                            .setEllipsizedWidth(width)
                            .setLineSpacing(measurePaint.textSize * lineRatio - measurePaint.fontMetricsInt.let {
                                (it.descent - it.ascent).toFloat()
                            }, 1f)
                            .setBreakStrategy(breakStrategy)
                            .setHyphenationFrequency(hyphenationFrequency)
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                            builder.setUseLineSpacingFromFallbacks(isFallbackLineSpacing)
                        }
                        val probe = builder.build()
                        return probe.lineCount in 1..lines && probe.height <= height &&
                            probe.getLineEnd(probe.lineCount - 1) == text.length &&
                            (0 until probe.lineCount).all { probe.getEllipsisCount(it) == 0 &&
                                probe.getLineWidth(it) <= width + 0.5f }
                    }
                    var low = minSp
                    var high = maxSp
                    var chosen = minSp
                    while (low <= high) {
                        val mid = (low + high) / 2
                        if (fits(mid)) {
                            chosen = mid
                            low = mid + 1
                        } else {
                            high = mid - 1
                        }
                    }
                    fun measureAt(size: Int) {
                        val pixels = TypedValue.applyDimension(
                            TypedValue.COMPLEX_UNIT_SP, size.toFloat(), resources.displayMetrics,
                        )
                        if (textSize != pixels) setTextSize(TypedValue.COMPLEX_UNIT_SP, size.toFloat())
                        val metrics = paint.fontMetricsInt
                        val extra = pixels * lineRatio - (metrics.descent - metrics.ascent)
                        if (lineSpacingExtra != extra) setLineSpacing(extra, 1f)
                        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
                    }
                    measureAt(chosen)
                    // Validate against TextView's own layout too: its final
                    // width after LinearLayout weights can differ from a probe.
                    while (chosen > minSp) {
                        val actual = layout ?: break
                        val end = actual.lineCount - 1
                        val textRoom = measuredHeight - compoundPaddingTop - compoundPaddingBottom
                        if (end >= 0 && actual.lineCount <= lines && actual.height <= textRoom &&
                            actual.getLineEnd(end) == text.length &&
                            (0..end).none { actual.getEllipsisCount(it) > 0 }
                        ) break
                        measureAt(--chosen)
                    }
                    return
                }
                super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            }
        init {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, initialSp.toFloat())
            typeface = Typeface.create("sans-serif", if (bold) Typeface.BOLD else Typeface.NORMAL)
            setTextColor(if (bold) mainText else secondaryText)
            includeFontPadding = false
            maxLines = lines
            breakStrategy = Layout.BREAK_STRATEGY_SIMPLE
            ellipsize = TextUtils.TruncateAt.END
            if (numeric) fontFeatureSettings = "'tnum' 1"
        }
    }

    private fun TextView.bindText(value: String): Boolean {
        if (text.toString() == value) return false
        text = value
        return true
    }

    private fun column() = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private fun row() = LinearLayout(context).apply { gravity = Gravity.CENTER_VERTICAL }
    private fun lp(w: Int, h: Int = -2, weight: Float = 0f) = LinearLayout.LayoutParams(w, h, weight)

    private fun blend(from: Int, to: Int, fraction: Float) = colors.evaluate(fraction, from, to) as Int

    private fun accessibleInk(accent: Int, on: Int, contrast: Double = 4.5): Int {
        val opaque = accent or 0xFF000000.toInt()
        val backgroundLuma = Color.luminance(on)
        fun ratio(foreground: Int): Double {
            val f = Color.luminance(foreground)
            return ((maxOf(f, backgroundLuma) + 0.05) / (minOf(f, backgroundLuma) + 0.05))
        }
        if (ratio(opaque) >= contrast) return opaque
        for (step in 1..16) {
            val bright = blend(opaque, mainText, step / 16f)
            if (ratio(bright) >= contrast) return bright
        }
        return mainText
    }

    private data class Tint(val top: Int, val bottom: Int, val stroke: Int, val label: Int, val value: Int) {
        fun mix(to: Tint, float: Float, blend: (Int, Int, Float) -> Int) = Tint(
            blend(top, to.top, float), blend(bottom, to.bottom, float),
            blend(stroke, to.stroke, float), blend(label, to.label, float), blend(value, to.value, float),
        )
    }

    private inner class Card {
        // The transparent shadow surround is not part of the HTML face width.
        val shadowSide = dp(6)
        private val shadowBottom = dp(14)
        private var measuredWidth = 0
        private var layoutKey: List<String>? = null
        private var measuredKey: List<String>? = null
        var containerHeight = 0
            private set
        var clearGesture: (() -> Unit)? = null
        var hasPullRoom = false
        val windowHeight: Int get() = containerHeight + shadowBottom +
            if (hasPullRoom) maxPullReveal.roundToInt() else 0
        var revealAnimation: ValueAnimator? = null
        private var poseAnimation: ValueAnimator? = null
        private var tintAnimation: ValueAnimator? = null
        private var countdownColor: ValueAnimator? = null
        var reveal = 0f
            set(value) {
                field = value
                applyHeight()
            }
        var pose = Pose()
            set(value) {
                field = value
                cardView.pivotX = cardView.width * 0.5f
                cardView.pivotY = 0f
                cardView.translationY = value.y
                cardView.scaleX = value.scaleX
                cardView.scaleY = value.scaleY
                cardView.alpha = value.alpha.coerceIn(0f, 1f)
            }

        fun measureAt(faceWidth: Int, large: Boolean) {
            place.setPrototypeSize(if (large) 23 else 21)
            countdown.setPrototypeSize(if (large) 30 else 28)
            if (measuredWidth == faceWidth && measuredKey == layoutKey && containerHeight > 0) return
            measuredWidth = faceWidth
            measuredKey = layoutKey
            cardView.measure(
                View.MeasureSpec.makeMeasureSpec(faceWidth, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
            )
            containerHeight = cardView.measuredHeight
            applyHeight()
        }

        private fun applyHeight() {
            val height = containerHeight + reveal.roundToInt()
            val params = cardView.layoutParams
            if (height > 0 && params.height != height) {
                params.height = height
                cardView.layoutParams = params
            }
        }

        fun cancelReveal() {
            val animation = revealAnimation
            revealAnimation = null
            animation?.cancel()
        }

        fun cancelPose() {
            val animation = poseAnimation
            poseAnimation = null
            animation?.cancel()
        }

        fun animateTo(target: Pose, duration: Long, curve: Interpolator, end: () -> Unit = {}) {
            val start = pose
            animatePose(duration, curve, end) { start.mix(target, it) }
        }

        fun animatePose(
            timeMs: Long, curve: Interpolator, end: () -> Unit = {}, poseAt: (Float) -> Pose,
        ) {
            cancelPose()
            val next = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = timeMs
                interpolator = curve
                addUpdateListener { pose = poseAt(it.animatedValue as Float) }
                addListener(object : AnimatorListenerAdapter() {
                    override fun onAnimationEnd(animation: Animator) {
                        if (poseAnimation !== animation) return
                        poseAnimation = null
                        end()
                    }
                })
            }
            poseAnimation = next
            next.start()
        }

        private val title = fitLabel(12, 8, 2, true).apply { setTextColor(0xFFE2E8F0.toInt()) }
        private val otherAlerts = label(10, true, numeric = true).apply {
            visibility = View.GONE
            setPadding(dp(6), dp(3), dp(6), dp(3))
            background = panel(0x1FFFFFFF, Color.TRANSPARENT, 8)
        }
        private val eventTime = label(10, numeric = true).apply { gravity = Gravity.END }
        private val place = fitLabel(21, 8, 2, true, lineRatio = 1.375f)
        private val magnitude = metaLabel()
        private val depth = metaLabel()
        private val sasmexType = metaLabel()
        private val sasmexSeverity = metaLabel()
        private val special = fitLabel(13, 7, 3, false, true).apply { gravity = Gravity.CENTER_VERTICAL }
        private val maximumLabel = fitLabel(12, 8, 2, false).apply { setTextColor(0xFFCBD5E1.toInt()) }
        private val maximum = fitLabel(24, 11, 1, true, true, 1f).apply { gravity = Gravity.END }
        private val localLabel = fitLabel(12, 8, 2, false)
        private val local = fitLabel(24, 11, 1, true, true, 1f).apply {
            gravity = Gravity.END
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) typeface = Typeface.create(typeface, 800, false)
        }
        private val countdown = fitLabel(28, 15, 1, true, true, 1f).apply { gravity = Gravity.END }
        private val quakeParameters = parameterPair(magnitude, depth)
        private val sasmexParameters = parameterPair(sasmexType, sasmexSeverity)
        private val parameterBlock = column().apply {
            addView(quakeParameters, lp(-1))
            addView(sasmexParameters, lp(-1))
            addView(special, lp(-1))
        }
        private val localBox = metric(localLabel, local)
        private val maximumBox = metric(maximumLabel, maximum).apply {
            background = panel(0x0FFFFFFF, 0x14FFFFFF, 16)
        }
        private val grabber = View(context).apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }
        var grabberProgress = 0f
            private set
        private val headerRow = row().apply {
            addView(title, lp(0, weight = 1f).apply { marginEnd = dp(8) })
            addView(otherAlerts, lp(-2).apply { marginEnd = dp(7) })
            addView(eventTime, lp(-2))
        }
        private val hero = row().apply {
            addView(column().apply {
                addView(place, lp(-1))
                addView(parameterBlock, lp(-1).apply { topMargin = dp(4) })
            }, lp(0, weight = 1f).apply { marginEnd = dp(12) })
            // HTML: left min-w-0 flex-1; right shrink-0 and intrinsic width.
            addView(row().apply {
                addView(View(context).apply { setBackgroundColor(0x1AFFFFFF) }, lp(dp(1), -1))
                addView(column().apply {
                    gravity = Gravity.END
                    addView(label(10).apply { text = "S波倒计时" }, lp(-2))
                    addView(countdown, lp(-2).apply { topMargin = dp(4) })
                }, lp(-2).apply { marginStart = dp(14) })
            }, lp(-2))
        }
        private val metricRow = row().apply {
            addView(localBox, lp(0, -1, 1f).apply { marginEnd = dp(8) })
            addView(maximumBox, lp(0, -1, 1f))
        }
        val cardView = FrameLayout(context).apply {
            background = panel(cardBase, 0x21FFFFFF, 24)
            clipToOutline = true
            elevation = dp(13).toFloat()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                outlineAmbientShadowColor = 0x9C000000.toInt()
                outlineSpotShadowColor = 0xC0000000.toInt()
            }
            addView(column().apply {
                // HTML px-4 pt-3.5 pb-2.5, hero mt-2.5, tiles mt-3,
                // grabber mt-2.5. No fixed face height or section heights.
                setPadding(dp(16), dp(14), dp(16), dp(10))
                addView(headerRow, lp(-1))
                addView(View(context), lp(-1, dp(10), 0.26f))
                addView(hero, lp(-1))
                addView(View(context), lp(-1, dp(12), 0.44f))
                addView(metricRow, lp(-1))
                addView(View(context), lp(-1, dp(10), 0.30f))
                addView(grabber, lp(dp(36), dp(4)).apply { gravity = Gravity.CENTER_HORIZONTAL })
            }, FrameLayout.LayoutParams(-1, -1))
            addOnLayoutChangeListener { _, left, _, right, _, oldLeft, _, oldRight, _ ->
                if (right - left != oldRight - oldLeft) pivotX = (right - left) * 0.5f
            }
        }
        val root = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
            setPadding(shadowSide, 0, shadowSide, shadowBottom)
            addView(cardView, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))
        }

        private fun metaLabel() = fitLabel(13, 8, 2, false, true).apply {
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        }

        private fun parameterPair(first: TextView, second: TextView) = object : LinearLayout(context) {
            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                val hasPair = first.visibility == View.VISIBLE && second.visibility == View.VISIBLE
                val gap = if (hasPair) dp(10) else 0
                val width = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(1)
                val firstCap = if (hasPair) (width - gap).coerceAtLeast(2) / 2 else width
                val secondCap = if (hasPair) (width - gap - firstCap).coerceAtLeast(1) else width
                if (first.maxWidth != firstCap) first.maxWidth = firstCap
                if (second.maxWidth != secondCap) second.maxWidth = secondCap
                getChildAt(1).visibility = if (hasPair) View.VISIBLE else View.GONE
                super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            }
        }.apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(first, lp(-2))
            addView(View(context), lp(dp(10), 1))
            addView(second, lp(-2))
        }

        private fun metric(name: TextView, number: TextView) = row().apply {
            setPadding(dp(14), dp(10), dp(14), dp(10))
            addView(name, lp(0, weight = 1f).apply { marginEnd = dp(8) })
            addView(number, lp(-2))
        }

        fun setGrabber(strength: Float) {
            val progress = strength.coerceIn(0f, 1f)
            if (progress == grabberProgress && grabber.background != null) return
            grabberProgress = progress
            val width = lerp(dp(36).toFloat(), dp(52).toFloat(), progress).roundToInt()
            if (grabber.layoutParams.width != width) {
                grabber.layoutParams = grabber.layoutParams.apply { this.width = width }
            }
            grabber.background = panel(blend(0x38FFFFFF, 0xB8FFFFFF.toInt(), progress), Color.TRANSPARENT, 6)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                grabber.outlineAmbientShadowColor = 0x59FFFFFF
                grabber.outlineSpotShadowColor = 0x59FFFFFF
                grabber.elevation = dp(4) * progress
            }
        }

        private val neutralTint = Tint(0x0FFFFFFF, 0x0FFFFFFF, 0x14FFFFFF, 0xFFCBD5E1.toInt(), secondaryText)
        private var tintNow = neutralTint
        private var tintTarget: Tint? = null
        private var countdownTarget = mainText
        private val tintBackground = GradientDrawable(GradientDrawable.Orientation.TL_BR, intArrayOf(0, 0))
            .apply { cornerRadius = dp(16).toFloat() }

        private fun localTint(value: String, accent: Int): Tint {
            val hsv = FloatArray(3)
            Color.colorToHSV(accent, hsv)
            if (value.isBlank() || value == "—" || value == "--" ||
                hsv[1] < 0.12f || Color.alpha(accent) == 0
            ) return neutralTint
            val dark = cardBase or 0xFF000000.toInt()
            val opaque = accent or 0xFF000000.toInt()
            val strongest = blend(dark, opaque, 0.28f)
            val textInk = if (Color.luminance(opaque) > 0.45f) accessibleInk(opaque, strongest) else mainText
            return Tint(
                (opaque and 0x00FFFFFF) or 0x47000000,
                (opaque and 0x00FFFFFF) or 0x24000000,
                (opaque and 0x00FFFFFF) or 0x73000000,
                0xE6FFFFFF.toInt(),
                textInk,
            )
        }

        private fun paintTint(tint: Tint) {
            tintNow = tint
            tintBackground.colors = intArrayOf(tint.top, tint.bottom)
            tintBackground.setStroke(dp(1), tint.stroke)
            if (localBox.background !== tintBackground) localBox.background = tintBackground
            localLabel.setTextColor(tint.label)
            local.setTextColor(tint.value)
        }

        private fun updateTint(next: Tint, entering: Boolean) {
            if (!entering && next == tintTarget) return
            tintAnimation?.cancel()
            tintTarget = next
            if (entering) {
                tintAnimation = null
                paintTint(next)
                return
            }
            val start = tintNow
            tintAnimation = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 280
                interpolator = easeOut
                addUpdateListener { paintTint(start.mix(next, it.animatedValue as Float, ::blend)) }
                start()
            }
        }

        private fun animateDigit(view: TextView, entering: Boolean, changed: Boolean) {
            if (!entering && !changed) return
            view.animate().cancel()
            view.translationY = if (!entering && changed) dp(6).toFloat() else 0f
            view.scaleX = if (!entering && changed) 0.96f else 1f
            view.scaleY = view.scaleX
            view.alpha = if (!entering && changed) 0.65f else 1f
            if (!entering && changed) {
                view.animate().translationY(0f).scaleX(1f).scaleY(1f).alpha(1f)
                    .setDuration(245).setInterpolator(easeOut).start()
            }
        }

        private fun updateCountdown(value: String, entering: Boolean) {
            val match = clockPattern.matchEntire(value)
            val seconds = if (match?.groupValues?.get(1)?.toLongOrNull() == 0L) {
                match?.groupValues?.get(2)?.toInt()
            } else null
            val target = if (seconds != null && seconds <= 10) 0xFFFBBF24.toInt() else mainText
            val changed = countdown.bindText(value)
            if (entering || target != countdownTarget) {
                countdownColor?.cancel()
                countdownTarget = target
                if (entering) {
                    countdownColor = null
                    countdown.setTextColor(target)
                } else {
                    val start = countdown.currentTextColor
                    countdownColor = ValueAnimator.ofFloat(0f, 1f).apply {
                        duration = 280
                        interpolator = easeOut
                        addUpdateListener { countdown.setTextColor(blend(start, target, it.animatedValue as Float)) }
                        start()
                    }
                }
            }
            if (changed || entering) {
                countdown.animate().cancel()
                val pulse = changed && !entering && seconds != null && seconds <= 5
                countdown.scaleX = if (pulse) 1.05f else 1f
                countdown.scaleY = countdown.scaleX
                if (pulse) countdown.animate().scaleX(1f).scaleY(1f).setDuration(230).setInterpolator(easeOut).start()
            }
        }

        fun bind(frame: Map<*, *>, entering: Boolean) {
            fun field(key: String) = frame[key] as? String ?: ""
            val otherCount = (frame["otherCount"] as? Number)?.toInt() ?: 0
            val other = if (otherCount > 0) "另有 $otherCount 条" else ""
            val maxText = field("maximum")
            val localText = field("local")
            val time = field("time")
            val titleText = field("title")
            val placeText = field("place")
            val magnitudeText = field("magnitude")
            val depthText = field("depth")
            val typeText = field("sasmexType")
            val severityText = field("sasmexSeverity")
            val specialText = field("parameters")
            val maximumLabelText = field("maximumLabel")
            val localLabelText = field("localLabel")
            val countdownText = field("countdown")
            val countdownShape = if (clockPattern.matches(countdownText)) {
                "0".repeat(countdownText.length)
            } else countdownText
            layoutKey = listOf(
                titleText, other, time, placeText, magnitudeText, depthText, typeText,
                severityText, specialText, maximumLabelText, maxText, localLabelText, localText, countdownShape,
            )
            title.bindText(titleText)
            otherAlerts.bindText(other)
            eventTime.bindText(time)
            otherAlerts.visibility = if (other.isEmpty()) View.GONE else View.VISIBLE
            eventTime.visibility = if (time.isEmpty()) View.GONE else View.VISIBLE
            place.bindText(placeText)
            place.visibility = if (placeText.isEmpty()) View.GONE else View.VISIBLE
            magnitude.bindText(magnitudeText)
            depth.bindText(depthText)
            sasmexType.bindText(typeText)
            sasmexSeverity.bindText(severityText)
            special.bindText(specialText)
            magnitude.visibility = if (magnitudeText.isEmpty()) View.GONE else View.VISIBLE
            depth.visibility = if (depthText.isEmpty()) View.GONE else View.VISIBLE
            sasmexType.visibility = if (typeText.isEmpty()) View.GONE else View.VISIBLE
            sasmexSeverity.visibility = if (severityText.isEmpty()) View.GONE else View.VISIBLE
            quakeParameters.visibility = if (magnitudeText.isEmpty() && depthText.isEmpty()) View.GONE else View.VISIBLE
            sasmexParameters.visibility = if (typeText.isEmpty() && severityText.isEmpty()) View.GONE else View.VISIBLE
            special.visibility = if (specialText.isEmpty()) View.GONE else View.VISIBLE
            parameterBlock.visibility = if (
                quakeParameters.visibility == View.GONE && sasmexParameters.visibility == View.GONE &&
                special.visibility == View.GONE
            ) View.GONE else View.VISIBLE
            maximumLabel.bindText(maximumLabelText)
            localLabel.bindText(localLabelText)
            val localChanged = local.bindText(localText)
            val maxChanged = maximum.bindText(maxText)
            // Keep the bulletin frame unchanged. The HTML iOS card does not
            // paint the neutral maximum metric with the bulletin's accent.
            val localAccent = (frame["localAccent"] as Number).toInt()
            updateTint(localTint(localText, localAccent), entering)
            setGrabber(grabberProgress)
            animateDigit(local, entering, localChanged)
            animateDigit(maximum, entering, maxChanged)
            updateCountdown(countdownText, entering)
        }

        fun disposeVisuals() {
            cancelPose()
            cancelReveal()
            tintAnimation?.cancel()
            countdownColor?.cancel()
            local.animate().cancel()
            maximum.animate().cancel()
            countdown.animate().cancel()
        }
    }
}

