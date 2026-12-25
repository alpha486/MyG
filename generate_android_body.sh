#!/usr/bin/env bash
# ==============================================================================
# Generatore Progetto Android Studio - Fase 2 (Modulo 2: Il Corpo in Kotlin)
# Target: Google Pixel 10 Pro (Android 16/17) - SYSTEM_ALERT_WINDOW 100% Offline
# ==============================================================================
set -e

mkdir -p android-body/app/src/main/java/com/pixelpet/omino/model \
  android-body/app/src/main/java/com/pixelpet/omino/context \
  android-body/app/src/main/java/com/pixelpet/omino/net \
  android-body/app/src/main/java/com/pixelpet/omino/render \
  android-body/app/src/main/java/com/pixelpet/omino/service \
  android-body/app/src/main/res/xml

cat << 'EOF_SETTINGS' > android-body/settings.gradle.kts
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = "OminoDigitaleBody"
include(":app")
EOF_SETTINGS

cat << 'EOF_ROOT_GRADLE' > android-body/build.gradle.kts
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}
EOF_ROOT_GRADLE

cat << 'EOF_GRADLE_PROPS' > android-body/gradle.properties
org.gradle.jvmargs=-Xmx2048m -Dfile.encoding=UTF-8
android.useAndroidX=true
android.nonTransitiveRClass=true
kotlin.code.style=official
EOF_GRADLE_PROPS

cat << 'EOF_PROGUARD' > android-body/app/proguard-rules.pro
-dontwarn okhttp3.**
-dontwarn okio.**
EOF_PROGUARD

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/service/OverlayPetService.kt
package com.pixelpet.omino.service

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Canvas
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.view.Choreographer
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.WindowManager
import androidx.core.app.NotificationCompat
import com.pixelpet.omino.MainActivity
import com.pixelpet.omino.context.DeviceContextMonitor
import com.pixelpet.omino.model.BrainState
import com.pixelpet.omino.net.LocalBrainWsClient
import com.pixelpet.omino.render.VectorOminoRenderer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlin.math.hypot
import kotlin.math.roundToInt

class OverlayPetService : Service(), Choreographer.FrameCallback {

    companion object {
        private const val CHANNEL_ID = "omino_digitale_overlay_channel"
        private const val NOTIFICATION_ID = 1010
        private const val FLING_REJECT_VELOCITY_PX_PER_SEC = 2200f
        const val ACTION_STOP_SERVICE = "com.pixelpet.omino.STOP_OVERLAY"
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var windowManager: WindowManager
    private lateinit var layoutParams: WindowManager.LayoutParams
    private lateinit var petView: OverlayPetView
    private lateinit var contextMonitor: DeviceContextMonitor
    private lateinit var wsClient: LocalBrainWsClient

    private val mainHandler = Handler(Looper.getMainLooper())
    private var currentState = BrainState()
    private var showStatsHud = false
    private var isScreenInteractive = true
    private var isLoopRunning = false
    private var isDragging = false

    private var phaseRad = 0f
    private var posXFloat = 180f
    private var walkDirection = 1
    private var lastFrameNanos = 0L

    private val sleepTickRunnable = object : Runnable {
        override fun run() {
            if (!isScreenInteractive || currentState.azione != "dormi") return
            phaseRad += 0.22f
            petView.invalidate()
            mainHandler.postDelayed(this, 166L) // ~6 fps in modalità sonno profondo
        }
    }

    override fun onCreate() {
        super.onCreate()
        startOverlayForegroundNotification()

        windowManager = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        val density = resources.displayMetrics.density
        val boxW = (230 * density).roundToInt()
        val boxH = (200 * density).roundToInt()

        layoutParams = WindowManager.LayoutParams(
            boxW,
            boxH,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = 180
            y = (resources.displayMetrics.heightPixels * 0.62f).roundToInt()
        }
        posXFloat = layoutParams.x.toFloat()

        petView = OverlayPetView(this, VectorOminoRenderer(density))
        windowManager.addView(petView, layoutParams)

        wsClient = LocalBrainWsClient(serviceScope) { newState ->
            currentState = newState
            syncFrameGovernor()
            petView.invalidate()
        }

        contextMonitor = DeviceContextMonitor(
            context = this,
            onContextSignal = { eventName ->
                wsClient.sendInteraction(contextMonitor.buildEvent(eventName))
            },
            onScreenInteractiveChanged = { interactive ->
                isScreenInteractive = interactive
                wsClient.setScreenInteractive(interactive)
                syncFrameGovernor()
            }
        )

        contextMonitor.start()
        wsClient.connect()
        syncFrameGovernor()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP_SERVICE) {
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    private fun syncFrameGovernor() {
        mainHandler.removeCallbacks(sleepTickRunnable)
        if (!isScreenInteractive) {
            if (isLoopRunning) {
                Choreographer.getInstance().removeFrameCallback(this)
                isLoopRunning = false
            }
            return
        }

        if (currentState.azione == "dormi" && !isDragging) {
            if (isLoopRunning) {
                Choreographer.getInstance().removeFrameCallback(this)
                isLoopRunning = false
            }
            mainHandler.post(sleepTickRunnable)
        } else if (!isLoopRunning) {
            lastFrameNanos = System.nanoTime()
            isLoopRunning = true
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    override fun doFrame(frameTimeNanos: Long) {
        if (!isLoopRunning || !isScreenInteractive) return

        val dtSec = ((frameTimeNanos - lastFrameNanos).coerceIn(1_000_000L, 50_000_000L)) / 1_000_000_000f
        lastFrameNanos = frameTimeNanos
        phaseRad += dtSec * 3.2f

        if (!isDragging && currentState.azione == "cammina") {
            val screenW = resources.displayMetrics.widthPixels
            val maxX = (screenW - layoutParams.width).coerceAtLeast(20)
            val speedPxPerSec = 52f * resources.displayMetrics.density

            posXFloat += walkDirection * speedPxPerSec * dtSec
            if (posXFloat >= maxX) {
                posXFloat = maxX.toFloat()
                walkDirection = -1
            } else if (posXFloat <= 0f) {
                posXFloat = 0f
                walkDirection = 1
            }

            val nextIntX = posXFloat.roundToInt()
            if (nextIntX != layoutParams.x) {
                layoutParams.x = nextIntX
                windowManager.updateViewLayout(petView, layoutParams)
            }
        }

        petView.invalidate()
        Choreographer.getInstance().postFrameCallback(this)
    }

    private fun startOverlayForegroundNotification() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Omino Digitale Overlay",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Mantiene attivo lo Screen Pet offline sopra le altre applicazioni"
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)

        val openIntent = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE
        )
        val stopIntent = PendingIntent.getService(
            this, 1,
            Intent(this, OverlayPetService::class.java).apply { action = ACTION_STOP_SERVICE },
            PendingIntent.FLAG_IMMUTABLE
        )

        val notification: Notification = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_compass)
            .setContentTitle("Omino Digitale attivo (Offline)")
            .setContentText("Connesso in locale a 127.0.0.1:8765")
            .setContentIntent(openIntent)
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "Chiudi", stopIntent)
            .setOngoing(true)
            .build()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        isLoopRunning = false
        Choreographer.getInstance().removeFrameCallback(this)
        mainHandler.removeCallbacksAndMessages(null)
        contextMonitor.stop()
        wsClient.disconnect()
        if (::petView.isInitialized) {
            try { windowManager.removeView(petView) } catch (_: Exception) {}
        }
        serviceScope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private inner class OverlayPetView(
        ctx: Context,
        private val renderer: VectorOminoRenderer
    ) : View(ctx) {

        private var dragStartX = 0
        private var dragStartY = 0
        private var touchDownRawX = 0f
        private var touchDownRawY = 0f
        private var movedSignificantly = false
        private var velocityTracker: VelocityTracker? = null

        private val gestureDetector = GestureDetector(
            ctx,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: MotionEvent): Boolean = true

                override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                    wsClient.sendInteraction(
                        contextMonitor.buildEvent(evento = "single_tap", ricompensa = 1.0f)
                    )
                    return true
                }

                override fun onDoubleTap(e: MotionEvent): Boolean {
                    showStatsHud = !showStatsHud
                    invalidate()
                    wsClient.sendInteraction(
                        contextMonitor.buildEvent(evento = "double_tap", ricompensa = 0.35f)
                    )
                    return true
                }
            }
        )

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            renderer.draw(canvas, width, height, phaseRad, walkDirection, currentState, showStatsHud)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(event: MotionEvent): Boolean {
            gestureDetector.onTouchEvent(event)

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    dragStartX = this@OverlayPetService.layoutParams.x
                    dragStartY = this@OverlayPetService.layoutParams.y
                    touchDownRawX = event.rawX
                    touchDownRawY = event.rawY
                    movedSignificantly = false
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(event) }
                    return true
                }

                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(event)
                    val dx = event.rawX - touchDownRawX
                    val dy = event.rawY - touchDownRawY
                    if (hypot(dx, dy) > 12f) {
                        movedSignificantly = true
                        isDragging = true
                        syncFrameGovernor()
                        this@OverlayPetService.layoutParams.x = (dragStartX + dx).roundToInt()
                        this@OverlayPetService.layoutParams.y = (dragStartY + dy).roundToInt()
                        posXFloat = this@OverlayPetService.layoutParams.x.toFloat()
                        windowManager.updateViewLayout(this, this@OverlayPetService.layoutParams)
                    }
                    return true
                }

                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.addMovement(event)
                    velocityTracker?.computeCurrentVelocity(1000)
                    val speed = hypot(velocityTracker?.xVelocity ?: 0f, velocityTracker?.yVelocity ?: 0f)
                    velocityTracker?.recycle()
                    velocityTracker = null

                    if (movedSignificantly) {
                        isDragging = false
                        syncFrameGovernor()
                        if (speed >= FLING_REJECT_VELOCITY_PX_PER_SEC) {
                            wsClient.sendInteraction(
                                contextMonitor.buildEvent(evento = "drag_reject", ricompensa = -1.0f)
                            )
                        } else {
                            wsClient.sendInteraction(
                                contextMonitor.buildEvent(evento = "drag_move", ricompensa = -0.15f)
                            )
                        }
                    }
                    return true
                }
            }
            return super.onTouchEvent(event)
        }
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/render/VectorOminoRenderer.kt
package com.pixelpet.omino.render

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import com.pixelpet.omino.model.BrainState
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

class VectorOminoRenderer(private val density: Float) {

    private fun dp(value: Float): Float = value * density

    private val bodyPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val limbPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
    }
    private val orbitPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = dp(1.6f)
    }
    private val visorPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.parseColor("#0F172A")
    }
    private val eyePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        strokeWidth = dp(2.0f)
        color = Color.parseColor("#F8FAFC")
    }
    private val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(38, 15, 23, 42)
    }
    private val cardBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
        color = Color.argb(242, 15, 23, 42)
    }
    private val cardStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = dp(1f)
        color = Color.parseColor("#334155")
    }
    private val titleTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#F8FAFC")
        textSize = dp(11f)
        isFakeBoldText = true
    }
    private val metaTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.parseColor("#CBD5E1")
        textSize = dp(10f)
    }

    private val tempRect = RectF()
    private val visorRect = RectF()
    private val hudRect = RectF()
    private val tierHsv = floatArrayOf(0f, 0.76f, 0.90f)

    private fun resolveStageColor(state: BrainState): Int {
        if (state.azione == "avvisa") return 0xFFD97706.toInt()
        return when (state.livelloEvoluzione) {
            1 -> 0xFF0284C7.toInt()
            2 -> 0xFF0369A1.toInt()
            3 -> 0xFF0D9488.toInt()
            4 -> 0xFF2563EB.toInt()
            5 -> 0xFF1D4ED8.toInt()
            else -> {
                tierHsv[0] = ((state.livelloEvoluzione - 6) * 37f + 252f) % 360f
                Color.HSVToColor(tierHsv)
            }
        }
    }

    fun draw(
        canvas: Canvas,
        width: Int,
        height: Int,
        phaseRad: Float,
        facingDir: Int,
        state: BrainState,
        showStatsHud: Boolean
    ) {
        val cx = width * 0.5f
        val groundY = height - dp(16f)

        val bobY = when (state.azione) {
            "cammina" -> -abs(sin(phaseRad * 2.4f)) * dp(6f)
            "esulta" -> -abs(sin(phaseRad * 4.2f)) * dp(15f)
            "avvisa" -> sin(phaseRad * 7.5f) * dp(3f)
            "dormi" -> sin(phaseRad * 0.9f) * dp(1.5f) + dp(4f)
            else -> sin(phaseRad * 1.8f) * dp(3f)
        }

        val cy = groundY - dp(28f) + bobY
        val primaryColor = resolveStageColor(state)

        tempRect.set(cx - dp(18f), groundY - dp(3f), cx + dp(18f), groundY + dp(4f))
        canvas.drawOval(tempRect, shadowPaint)

        val totalNodes = state.loopsEseguiti.coerceAtLeast(3)
        if (state.livelloEvoluzione >= 4) {
            orbitPaint.color = primaryColor
            orbitPaint.alpha = 125
            canvas.save()
            canvas.translate(cx, cy - dp(2f))
            canvas.rotate((phaseRad * 28f) % 360f)
            tempRect.set(-dp(31f), -dp(12f), dp(31f), dp(12f))
            canvas.drawOval(tempRect, orbitPaint)

            bodyPaint.color = primaryColor
            val innerNodes = totalNodes.coerceAtMost(12)
            val innerNodeRadius = if (innerNodes > 10) dp(1.8f) else dp(2.2f)
            for (i in 0 until innerNodes) {
                val ang = (i.toFloat() / innerNodes.toFloat()) * (Math.PI.toFloat() * 2f)
                canvas.drawCircle(cos(ang) * dp(31f), sin(ang) * dp(12f), innerNodeRadius, bodyPaint)
            }
            canvas.restore()
        }

        if (state.livelloEvoluzione >= 5 || totalNodes > 12) {
            val secondRingColor = 0xFF38BDF8.toInt()
            orbitPaint.color = secondRingColor
            orbitPaint.alpha = 105
            canvas.save()
            canvas.translate(cx, cy - dp(2f))
            canvas.rotate((-phaseRad * 20f) % 360f)
            tempRect.set(-dp(36f), -dp(15f), dp(36f), dp(15f))
            canvas.drawOval(tempRect, orbitPaint)

            if (totalNodes > 12) {
                bodyPaint.color = secondRingColor
                val outerNodes = (totalNodes - 12).coerceAtMost(12)
                for (i in 0 until outerNodes) {
                    val ang = (i.toFloat() / outerNodes.toFloat()) * (Math.PI.toFloat() * 2f)
                    canvas.drawCircle(cos(ang) * dp(36f), sin(ang) * dp(15f), dp(1.8f), bodyPaint)
                }
            }
            canvas.restore()
        }

        if (state.livelloEvoluzione >= 6 || totalNodes > 24) {
            val tier = (state.livelloEvoluzione - 5).coerceAtLeast(1)
            val singularitySpeed = 14f + (tier % 7) * 2.5f
            orbitPaint.color = primaryColor
            orbitPaint.alpha = 90
            canvas.save()
            canvas.translate(cx, cy - dp(2f))
            canvas.rotate(((phaseRad * singularitySpeed) + 38f) % 360f)
            tempRect.set(-dp(41f), -dp(18f), dp(41f), dp(18f))
            canvas.drawOval(tempRect, orbitPaint)

            val extraNodes = if (totalNodes > 24) (totalNodes - 24).coerceAtMost(16) else tier.coerceAtMost(8)
            bodyPaint.color = primaryColor
            for (i in 0 until extraNodes) {
                val ang = (i.toFloat() / extraNodes.toFloat()) * (Math.PI.toFloat() * 2f)
                canvas.drawCircle(cos(ang) * dp(41f), sin(ang) * dp(18f), dp(1.6f), bodyPaint)
            }
            canvas.restore()
        }

        if (state.livelloEvoluzione >= 2) {
            val stride = if (state.azione == "cammina") sin(phaseRad * 2.4f) * dp(7f) else 0f
            limbPaint.color = Color.parseColor("#0F172A")
            limbPaint.strokeWidth = dp(3.2f)
            canvas.drawLine(cx - dp(8f), cy + dp(13f), cx - dp(9f) + stride, groundY - dp(2f), limbPaint)
            canvas.drawLine(cx + dp(8f), cy + dp(13f), cx + dp(9f) - stride, groundY - dp(2f), limbPaint)
        }

        if (state.livelloEvoluzione >= 3) {
            val armLift = if (state.azione == "esulta") -dp(13f) else sin(phaseRad * 2.0f) * dp(4f)
            limbPaint.color = primaryColor
            limbPaint.strokeWidth = dp(3.0f)
            canvas.drawLine(cx - dp(18f), cy, cx - dp(27f), cy + dp(6f) + armLift, limbPaint)
            canvas.drawLine(cx + dp(18f), cy, cx + dp(27f), cy + dp(6f) + armLift, limbPaint)
        }

        bodyPaint.color = primaryColor
        bodyPaint.alpha = 255
        if (state.livelloEvoluzione == 1) {
            canvas.drawCircle(cx, cy + dp(4f), dp(18f), bodyPaint)
        } else {
            tempRect.set(cx - dp(19f), cy - dp(16f), cx + dp(19f), cy + dp(17f))
            canvas.drawRoundRect(tempRect, dp(13f), dp(13f), bodyPaint)
        }

        limbPaint.color = primaryColor
        limbPaint.strokeWidth = dp(2.2f)
        canvas.drawLine(cx - dp(6f), cy - dp(15f), cx - dp(10f), cy - dp(24f), limbPaint)
        canvas.drawLine(cx + dp(6f), cy - dp(15f), cx + dp(10f), cy - dp(24f), limbPaint)
        canvas.drawCircle(cx - dp(10f), cy - dp(25f), dp(2.6f), bodyPaint)
        canvas.drawCircle(cx + dp(10f), cy - dp(25f), dp(2.6f), bodyPaint)

        visorRect.set(cx - dp(13f), cy - dp(9f), cx + dp(13f), cy + dp(5f))
        canvas.drawRoundRect(visorRect, dp(6f), dp(6f), visorPaint)

        if (state.azione == "dormi" || state.statoEmotivo == "assonnato") {
            eyePaint.style = Paint.Style.STROKE
            eyePaint.color = Color.parseColor("#CBD5E1")
            canvas.drawLine(cx - dp(9f), cy - dp(2f), cx - dp(3f), cy - dp(2f), eyePaint)
            canvas.drawLine(cx + dp(3f), cy - dp(2f), cx + dp(9f), cy - dp(2f), eyePaint)
        } else if (state.statoEmotivo == "felice" || state.azione == "esulta") {
            eyePaint.style = Paint.Style.STROKE
            eyePaint.color = Color.parseColor("#F8FAFC")
            tempRect.set(cx - dp(9f), cy - dp(5f), cx - dp(3f), cy + dp(1f))
            canvas.drawArc(tempRect, 180f, 180f, false, eyePaint)
            tempRect.set(cx + dp(3f), cy - dp(5f), cx + dp(9f), cy + dp(1f))
            canvas.drawArc(tempRect, 180f, 180f, false, eyePaint)
        } else {
            eyePaint.style = Paint.Style.FILL
            eyePaint.color = if (state.azione == "avvisa") Color.parseColor("#FBBF24") else Color.parseColor("#F8FAFC")
            val gaze = facingDir * dp(1.3f)
            canvas.drawCircle(cx - dp(6f) + gaze, cy - dp(2f), dp(2.5f), eyePaint)
            canvas.drawCircle(cx + dp(6f) + gaze, cy - dp(2f), dp(2.5f), eyePaint)
        }

        if (showStatsHud) {
            hudRect.set(dp(6f), dp(6f), width - dp(6f), dp(82f))
            canvas.drawRoundRect(hudRect, dp(10f), dp(10f), cardBgPaint)
            canvas.drawRoundRect(hudRect, dp(10f), dp(10f), cardStrokePaint)

            val rawTitle = "Lv.${state.livelloEvoluzione} ${state.nomeEvoluzione} · ${state.azione}"
            val safeTitle = if (rawTitle.length > 34) rawTitle.take(32) + "…" else rawTitle
            val allowedCap = state.maxLoopsConsentiti.coerceAtLeast(state.loopsEseguiti)

            canvas.drawText(safeTitle, dp(14f), dp(24f), titleTextPaint)
            canvas.drawText("IQ: ${"%.1f".format(state.livelloIntelligenza)} | Loop ACT: ${state.loopsEseguiti}/$allowedCap (max 24)", dp(14f), dp(44f), metaTextPaint)
            canvas.drawText("Loss EMA: ${"%.3f".format(state.lossEma)}  |  Step: ${state.stepApprendimento}", dp(14f), dp(62f), metaTextPaint)
        } else if (state.azione == "avvisa" || state.azione == "commenta" || state.azione == "esulta") {
            val shortMsg = if (state.messaggio.length > 28) state.messaggio.take(26) + "…" else state.messaggio
            val textWidth = metaTextPaint.measureText(shortMsg) + dp(16f)
            val left = (cx - textWidth * 0.5f).coerceIn(dp(4f), (width - textWidth - dp(4f)).coerceAtLeast(dp(4f)))
            val top = (cy - dp(50f)).coerceAtLeast(dp(6f))
            hudRect.set(left, top, (left + textWidth).coerceAtMost(width - dp(4f)), top + dp(22f))
            canvas.drawRoundRect(hudRect, dp(7f), dp(7f), cardBgPaint)
            canvas.drawText(shortMsg, left + dp(8f), top + dp(15f), metaTextPaint)
        }
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/net/LocalBrainWsClient.kt
package com.pixelpet.omino.net

import com.pixelpet.omino.model.BrainState
import com.pixelpet.omino.model.InteractionEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

class LocalBrainWsClient(
    private val scope: CoroutineScope,
    private val onStateReceived: (BrainState) -> Unit
) {
    companion object {
        private const val WS_URL = "ws://127.0.0.1:8765/ws"
        private const val HTTP_INTERACT_URL = "http://127.0.0.1:8765/interact"
        private val JSON_MEDIA = "application/json; charset=utf-8".toMediaType()
    }

    private val client = OkHttpClient.Builder()
        .connectTimeout(3, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(45, TimeUnit.SECONDS)
        .build()

    private var webSocket: WebSocket? = null
    private val isConnected = AtomicBoolean(false)
    private val isStopped = AtomicBoolean(false)
    private var screenInteractive = true
    private var reconnectJob: Job? = null
    private var backoffMs = 1500L

    fun connect() {
        isStopped.set(false)
        openSocket()
    }

    fun setScreenInteractive(interactive: Boolean) {
        screenInteractive = interactive
        if (interactive && !isConnected.get() && !isStopped.get()) {
            backoffMs = 1500L
            openSocket()
        }
    }

    private fun openSocket() {
        if (isStopped.get() || isConnected.get()) return
        reconnectJob?.cancel()

        val request = Request.Builder().url(WS_URL).build()
        webSocket = client.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                isConnected.set(true)
                backoffMs = 1500L
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                try {
                    val state = BrainState.fromJson(text, connected = true)
                    scope.launch(Dispatchers.Main.immediate) { onStateReceived(state) }
                } catch (_: Exception) {}
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                handleDisconnect()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                handleDisconnect()
            }
        })
    }

    private fun handleDisconnect() {
        isConnected.set(false)
        if (isStopped.get() || !screenInteractive) return

        reconnectJob?.cancel()
        reconnectJob = scope.launch(Dispatchers.IO) {
            delay(backoffMs)
            backoffMs = (backoffMs * 2).coerceAtMost(15_000L)
            if (!isStopped.get() && screenInteractive) openSocket()
        }
    }

    fun sendInteraction(event: InteractionEvent) {
        val jsonPayload = event.toJsonString()
        val ws = webSocket
        if (isConnected.get() && ws != null && ws.send(jsonPayload)) return

        scope.launch(Dispatchers.IO) {
            try {
                val req = Request.Builder()
                    .url(HTTP_INTERACT_URL)
                    .post(jsonPayload.toRequestBody(JSON_MEDIA))
                    .build()
                client.newCall(req).execute().use { resp ->
                    val bodyStr = resp.body?.string()
                    if (resp.isSuccessful && !bodyStr.isNullOrBlank()) {
                        val parsed = BrainState.fromJson(bodyStr, connected = true)
                        scope.launch(Dispatchers.Main.immediate) { onStateReceived(parsed) }
                    }
                }
            } catch (_: Exception) {}
        }
    }

    fun disconnect() {
        isStopped.set(true)
        reconnectJob?.cancel()
        webSocket?.close(1000, "Overlay closed")
        webSocket = null
        isConnected.set(false)
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/context/DeviceContextMonitor.kt
package com.pixelpet.omino.context

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.PowerManager
import com.pixelpet.omino.model.InteractionEvent
import java.util.Calendar

class DeviceContextMonitor(
    private val context: Context,
    private val onContextSignal: (evento: String) -> Unit,
    private val onScreenInteractiveChanged: (isInteractive: Boolean) -> Unit
) {
    private var registered = false

    private val systemReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_POWER_CONNECTED,
                Intent.ACTION_POWER_DISCONNECTED -> onContextSignal("charging_changed")
                Intent.ACTION_BATTERY_LOW -> onContextSignal("low_battery")
                Intent.ACTION_SCREEN_OFF -> onScreenInteractiveChanged(false)
                Intent.ACTION_SCREEN_ON -> onScreenInteractiveChanged(true)
            }
        }
    }

    fun start() {
        if (registered) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_POWER_CONNECTED)
            addAction(Intent.ACTION_POWER_DISCONNECTED)
            addAction(Intent.ACTION_BATTERY_LOW)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
        }
        context.registerReceiver(systemReceiver, filter)
        registered = true

        val pm = context.getSystemService(Context.POWER_SERVICE) as PowerManager
        onScreenInteractiveChanged(pm.isInteractive)
    }

    fun stop() {
        if (!registered) return
        try { context.unregisterReceiver(systemReceiver) } catch (_: IllegalArgumentException) {}
        registered = false
    }

    fun buildEvent(evento: String, ricompensa: Float? = null): InteractionEvent {
        val calendar = Calendar.getInstance()
        val hour = calendar.get(Calendar.HOUR_OF_DAY)
        val minute = calendar.get(Calendar.MINUTE)

        val battIntent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = battIntent?.getIntExtra(BatteryManager.EXTRA_LEVEL, 85) ?: 85
        val scale = battIntent?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val batteryPct = ((level.toFloat() / scale.coerceAtLeast(1).toFloat()) * 100f).coerceIn(0f, 100f)

        val status = battIntent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL

        return InteractionEvent(
            evento = evento,
            ricompensa = ricompensa,
            ora = hour,
            minuti = minute,
            batteria = batteryPct,
            inRicarica = isCharging
        )
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/model/BrainModels.kt
package com.pixelpet.omino.model

import org.json.JSONObject

data class InteractionEvent(
    val evento: String,
    val ricompensa: Float? = null,
    val ora: Int,
    val minuti: Int,
    val batteria: Float,
    val inRicarica: Boolean
) {
    fun toJsonString(): String {
        val obj = JSONObject()
        obj.put("evento", evento)
        if (ricompensa != null) obj.put("ricompensa", ricompensa.toDouble())
        obj.put("ora", ora)
        obj.put("minuti", minuti)
        obj.put("batteria", batteria.toDouble())
        obj.put("in_ricarica", inRicarica)
        return obj.toString()
    }
}

data class BrainState(
    val azione: String = "cammina",
    val statoEmotivo: String = "curioso",
    val livelloIntelligenza: Float = 10.0f,
    val livelloEvoluzione: Int = 1,
    val nomeEvoluzione: String = "Spora Neurale",
    val loopsEseguiti: Int = 3,
    val maxLoopsConsentiti: Int = 4,
    val lossEma: Float = 1.65f,
    val stepApprendimento: Int = 0,
    val messaggio: String = "In attesa di Termux (127.0.0.1:8765)...",
    val isConnected: Boolean = false
) {
    companion object {
        fun fromJson(rawJson: String, connected: Boolean = true): BrainState {
            val obj = JSONObject(rawJson)
            val evolLvl = obj.optInt("livello_evoluzione", 1).coerceAtLeast(1)
            val emotion = obj.optString("stato_emotivo", "curioso")
            val loops = obj.optInt("loops_eseguiti", 3).coerceAtLeast(3)
            val defaultAllowed = (3 + evolLvl).coerceAtMost(24).coerceAtLeast(loops)
            val allowedLoops = obj.optInt("max_loops_consentiti", defaultAllowed).coerceAtLeast(loops)
            return BrainState(
                azione = obj.optString("azione", "cammina"),
                statoEmotivo = emotion,
                livelloIntelligenza = obj.optDouble("livello_intelligenza", 10.0).toFloat(),
                livelloEvoluzione = evolLvl,
                nomeEvoluzione = obj.optString("nome_evoluzione", "Spora Neurale"),
                loopsEseguiti = loops,
                maxLoopsConsentiti = allowedLoops,
                lossEma = obj.optDouble("loss_ema", 1.65).toFloat(),
                stepApprendimento = obj.optInt("step_apprendimento", 0),
                messaggio = obj.optString("messaggio", "Stato $emotion (Lv.$evolLvl)"),
                isConnected = connected
            )
        }
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/java/com/pixelpet/omino/MainActivity.kt
package com.pixelpet.omino

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.view.Gravity
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.pixelpet.omino.service.OverlayPetService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.HttpURLConnection
import java.net.URL

class MainActivity : AppCompatActivity() {

    private lateinit var statusView: TextView

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requestNotificationPermissionIfNeeded()

        val density = resources.displayMetrics.density
        val pad = (24 * density).toInt()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad * 2, pad, pad)
            setBackgroundColor(Color.parseColor("#F8FAFC"))
        }

        val title = TextView(this).apply {
            text = "Omino Digitale · Pixel 10 Pro"
            textSize = 22f
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(Color.parseColor("#0F172A"))
        }

        val subtitle = TextView(this).apply {
            text = "Screen Pet Evolutivo 100% Offline (Looped Transformer su Termux 127.0.0.1:8765)"
            textSize = 13f
            setTextColor(Color.parseColor("#475569"))
            setPadding(0, (6 * density).toInt(), 0, (20 * density).toInt())
        }

        statusView = TextView(this).apply {
            text = "Verifica stato sistema..."
            textSize = 13f
            typeface = Typeface.MONOSPACE
            setTextColor(Color.parseColor("#0F172A"))
            setBackgroundColor(Color.parseColor("#E2E8F0"))
            setPadding(pad / 2, pad / 2, pad / 2, pad / 2)
        }

        val btnGrantOverlay = Button(this).apply {
            text = "1. Abilita Permesso Sovraimpressione"
            setOnClickListener { openOverlayPermissionSettings() }
        }
        val btnStartPet = Button(this).apply {
            text = "2. Avvia Omino Digitale in Overlay"
            setOnClickListener { startOverlayPet() }
        }
        val btnPingBrain = Button(this).apply {
            text = "Verifica Connessione Termux (127.0.0.1:8765)"
            setOnClickListener { refreshDiagnostics() }
        }
        val btnStopPet = Button(this).apply {
            text = "Ferma Servizio Overlay"
            setOnClickListener {
                stopService(Intent(this@MainActivity, OverlayPetService::class.java))
                refreshDiagnostics()
            }
        }

        val spacerParams = LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT,
            LinearLayout.LayoutParams.WRAP_CONTENT
        ).apply {
            topMargin = (12 * density).toInt()
            gravity = Gravity.CENTER_HORIZONTAL
        }

        root.addView(title)
        root.addView(subtitle)
        root.addView(statusView)
        root.addView(btnGrantOverlay, spacerParams)
        root.addView(btnStartPet, spacerParams)
        root.addView(btnPingBrain, spacerParams)
        root.addView(btnStopPet, spacerParams)

        setContentView(root)
    }

    override fun onResume() {
        super.onResume()
        refreshDiagnostics()
    }

    private fun openOverlayPermissionSettings() {
        if (!Settings.canDrawOverlays(this)) {
            startActivity(
                Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))
            )
        } else {
            refreshDiagnostics()
        }
    }

    private fun startOverlayPet() {
        if (!Settings.canDrawOverlays(this)) {
            openOverlayPermissionSettings()
            return
        }
        ContextCompat.startForegroundService(this, Intent(this, OverlayPetService::class.java))
        refreshDiagnostics()
    }

    private fun requestNotificationPermissionIfNeeded() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED
            ) {
                ActivityCompat.requestPermissions(
                    this, arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001
                )
            }
        }
    }

    private fun refreshDiagnostics() {
        val hasOverlay = Settings.canDrawOverlays(this)
        lifecycleScope.launch {
            val brainStatus = withContext(Dispatchers.IO) {
                try {
                    val conn = (URL("http://127.0.0.1:8765/state").openConnection() as HttpURLConnection).apply {
                        connectTimeout = 1200
                        readTimeout = 1200
                        requestMethod = "GET"
                    }
                    val ok = conn.responseCode == 200
                    conn.disconnect()
                    if (ok) "ATTIVO (127.0.0.1:8765)" else "HTTP ${conn.responseCode}"
                } catch (_: Exception) {
                    "NON AVVIATO (Avvia python server.py su Termux)"
                }
            }
            statusView.text = "Permesso Overlay : ${if (hasOverlay) "CONCESSO" else "MANCANTE"}\nCervello Termux  : $brainStatus"
        }
    }
}
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/AndroidManifest.xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.SYSTEM_ALERT_WINDOW" />
    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_SPECIAL_USE" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />

    <application
        android:allowBackup="true"
        android:label="Omino Digitale"
        android:networkSecurityConfig="@xml/network_security_config"
        android:supportsRtl="true"
        android:theme="@style/Theme.AppCompat.DayNight.NoActionBar">

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTop">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>

        <service
            android:name=".service.OverlayPetService"
            android:enabled="true"
            android:exported="false"
            android:foregroundServiceType="specialUse">
            <property
                android:name="android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE"
                android:value="Screen_Pet_Interactive_Local_Neural_Overlay" />
        </service>

    </application>
</manifest>
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/src/main/res/xml/network_security_config.xml
<?xml version="1.0" encoding="utf-8"?>
<network-security-config>
    <base-config cleartextTrafficPermitted="false" />
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
        <domain includeSubdomains="false">localhost</domain>
    </domain-config>
</network-security-config>
EOF_ANDROID_FILE

cat << 'EOF_ANDROID_FILE' > android-body/app/build.gradle.kts
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.pixelpet.omino"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.pixelpet.omino"
        minSdk = 31
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0-offline"
    }

    buildTypes {
        release {
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
}
EOF_ANDROID_FILE

echo "Progetto Android Kotlin generato in ./android-body"
echo "Aprilo in Android Studio e installa sul Pixel 10 Pro con Run / adb install."
