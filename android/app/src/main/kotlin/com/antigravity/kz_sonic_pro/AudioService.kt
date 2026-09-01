package com.antigravity.kz_sonic_pro

import android.app.*
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.IBinder
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.media.app.NotificationCompat as MediaNotificationCompat
import android.media.audiofx.AudioEffect
import android.util.Log
import android.content.pm.ServiceInfo
import android.media.session.MediaSession
import android.media.session.PlaybackState

class AudioService : Service() {
    companion object {
        const val CHANNEL_ID = "KZ_SONIC_SERVICE"
        const val NOTIFICATION_ID = 101
        const val ACTION_TOGGLE = "com.antigravity.kz_sonic_pro.TOGGLE"
        var isRunning = true
    }

    // ═══════════════════════════════════════════════════════════════════
    // BUG FIX: HandlerThread en vez de java.util.Timer
    // HandlerThread no es freezado por el cgroup del kernel en modo doze.
    // java.util.Timer usa un hilo normal que SÍ puede ser congelado en
    // dispositivos MediaTek/Infinix con Android 12+.
    // ═══════════════════════════════════════════════════════════════════
    private var handlerThread: HandlerThread? = null
    private var keepAliveHandler: Handler? = null
    private val HEALTH_CHECK_INTERVAL_MS = 2_000L  // Verificar cada 2 segundos
    private val WAKELOCK_RENEW_INTERVAL_MS = 9 * 60 * 1000L // Renovar WakeLock cada 9 min
    private val WAKELOCK_TIMEOUT_MS = 10 * 60 * 1000L       // Timeout de 10 min por seguridad

    private var mediaSession: MediaSession? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var audioSessionReceiver: BroadcastReceiver? = null
    private var screenReceiver: BroadcastReceiver? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()

        // ═══════════════════════════════════════════════════════════════
        // 0. BATTERY OPTIMIZATION WHITELIST — LA MÁS IMPORTANTE
        // Sin esto, todos los demás mecanismos fallan en Infinix/MIUI/Samsung.
        // El OS puede ignorar el WakeLock y matar el proceso si NO está en whitelist.
        // Solicitamos el permiso directamente desde el Service (no requiere UI).
        // ═══════════════════════════════════════════════════════════════
        requestBatteryOptimizationWhitelist()

        // ═══════════════════════════════════════════════════════════════
        // 1. WAKE LOCK CON TIMEOUT RENOVABLE
        // ═══════════════════════════════════════════════════════════════
        acquireWakeLockWithTimeout()

        // ═══════════════════════════════════════════════════════════════
        // 2. MEDIA SESSION VIRTUAL — Registrarse como reproductor activo
        // ═══════════════════════════════════════════════════════════════
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            try {
                mediaSession = MediaSession(this, "KZSonicProMediaSession").apply {
                    val metadata = android.media.MediaMetadata.Builder()
                        .putString(android.media.MediaMetadata.METADATA_KEY_TITLE, "KZ Sonic Pro")
                        .putString(android.media.MediaMetadata.METADATA_KEY_ARTIST, "DSP Audio Engine")
                        .build()
                    setMetadata(metadata)
                    isActive = false // NO competir por foco de audio con reproductores externos
                }
                Log.d("KZ_SERVICE", "MediaSession pasiva inicializada")
            } catch (e: Exception) {
                Log.e("KZ_SERVICE", "Falla al crear MediaSession: ${e.message}")
            }
        }

        // ═══════════════════════════════════════════════════════════════
        // 3. AUDIO SESSION LISTENER
        // ═══════════════════════════════════════════════════════════════
        audioSessionReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val action = intent?.action ?: return
                val packageName = intent.getStringExtra("android.media.extra.PACKAGE_NAME") ?: "desconocido"
                val sessionId = intent.getIntExtra(AudioEffect.EXTRA_AUDIO_SESSION, 0)
                when (action) {
                    AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION -> {
                        Log.d("KZ_SERVICE", "Sesión de audio detectada de $packageName (id=$sessionId) — manteniendo flujo continuo")
                    }
                    AudioEffect.ACTION_CLOSE_AUDIO_EFFECT_CONTROL_SESSION -> {
                        Log.d("KZ_SERVICE", "Sesión de audio cerrada por $packageName")
                    }
                }
            }
        }

        val filter = IntentFilter().apply {
            addAction(AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION)
            addAction(AudioEffect.ACTION_CLOSE_AUDIO_EFFECT_CONTROL_SESSION)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(audioSessionReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            registerReceiver(audioSessionReceiver, filter)
        }
        Log.d("KZ_SERVICE", "Audio Session Listener registrado")

        // ═══════════════════════════════════════════════════════════════
        // 4. SCREEN ON/OFF LISTENER
        // ═══════════════════════════════════════════════════════════════
        screenReceiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (!isRunning || !AudioEngine.isMasterEnabled) return
                when (intent?.action) {
                    Intent.ACTION_SCREEN_OFF -> {
                        Log.d("KZ_SERVICE", "Pantalla APAGADA — manteniendo efectos continuos sin reinicio")
                        renewWakeLock()
                    }
                    Intent.ACTION_SCREEN_ON -> {
                        Log.d("KZ_SERVICE", "Pantalla ENCENDIDA — manteniendo sesión activa")
                    }
                }
            }
        }
        val screenFilter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
        }
        registerReceiver(screenReceiver, screenFilter)
        Log.d("KZ_SERVICE", "Screen On/Off Listener registrado")

        // ═══════════════════════════════════════════════════════════════
        // 5. HANDLER THREAD DE RESURRECCIÓN (REEMPLAZA java.util.Timer)
        //    HandlerThread tiene su propio Looper que Android NO freezea
        //    en cgroup porque está asociado al proceso del Service FGS.
        // ═══════════════════════════════════════════════════════════════
        startHandlerThread()

        // ═══════════════════════════════════════════════════════════════
        // 6. AUTO-INICIALIZACIÓN
        // ═══════════════════════════════════════════════════════════════
        autoInitializeEngine()
    }

    private fun acquireWakeLockWithTimeout() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "KZSonicPro::AudioServiceWakeLock"
            )
            // Adquirir con timeout de 10 minutos — será renovado antes de que expire
            wakeLock?.acquire(WAKELOCK_TIMEOUT_MS)
            Log.d("KZ_SERVICE", "WakeLock adquirido (timeout=${WAKELOCK_TIMEOUT_MS / 60000}min)")
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error adquiriendo WakeLock: ${e.message}")
        }
    }

    private fun renewWakeLock() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            wakeLock = powerManager.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "KZSonicPro::AudioServiceWakeLock"
            )
            wakeLock?.acquire(WAKELOCK_TIMEOUT_MS)
            Log.d("KZ_SERVICE", "WakeLock renovado")
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error renovando WakeLock: ${e.message}")
        }
    }

    /**
     * Solicita la exclusión de optimización de batería.
     * Esta es LA MEDIDA MÁS IMPORTANTE para sobrevivir en Infinix/MIUI/Samsung.
     * Sin esta whitelist, Android puede ignorar el WakeLock y matar el proceso
     * aunque sea un Foreground Service.
     */
    private fun requestBatteryOptimizationWhitelist() {
        try {
            val powerManager = getSystemService(Context.POWER_SERVICE) as PowerManager
            val packageName = packageName
            if (!powerManager.isIgnoringBatteryOptimizations(packageName)) {
                val intent = Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = android.net.Uri.parse("package:$packageName")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                try {
                    startActivity(intent)
                    Log.d("KZ_SERVICE", "Solicitando exclusión de optimización de batería")
                } catch (e: Exception) {
                    Log.w("KZ_SERVICE", "No se pudo abrir diálogo de batería (normal en algunos OEM): ${e.message}")
                }
            } else {
                Log.d("KZ_SERVICE", "App YA está en whitelist de batería ✓")
            }
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error en requestBatteryOptimizationWhitelist: ${e.message}")
        }
    }

    private fun startHandlerThread() {
        handlerThread?.quitSafely()
        handlerThread = HandlerThread("KZSonicHealthCheck", android.os.Process.THREAD_PRIORITY_BACKGROUND).also {
            it.start()
            keepAliveHandler = Handler(it.looper)
        }
        scheduleHealthCheck()
        scheduleWakeLockRenewal()
        Log.d("KZ_SERVICE", "HandlerThread de salud iniciado")

        // ── WorkManager Watchdog ─────────────────────────────────────────────
        // Proceso independiente que sobrevive aunque Android mate este proceso.
        // Si el AudioService es matado, WorkManager lo resucita ~15min después.
        try {
            WatchdogWorker.schedule(this)
            Log.d("KZ_SERVICE", "WatchdogWorker periódico programado desde AudioService")
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error programando WatchdogWorker: ${e.message}")
        }
    }


    private val healthCheckRunnable = object : Runnable {
        override fun run() {
            // Pasivo: no enviar comandos al chip de sonido para no interrumpir el audio en reproducción
            keepAliveHandler?.postDelayed(this, 30_000L)
        }
    }

    private val wakeLockRenewalRunnable = object : Runnable {
        override fun run() {
            if (isRunning) {
                renewWakeLock()
                if (handlerThread?.isAlive == true) {
                    scheduleWakeLockRenewal()
                }
            }
        }
    }

    private fun scheduleHealthCheck() {
        keepAliveHandler?.postDelayed(healthCheckRunnable, HEALTH_CHECK_INTERVAL_MS)
    }

    private fun scheduleWakeLockRenewal() {
        keepAliveHandler?.postDelayed(wakeLockRenewalRunnable, WAKELOCK_RENEW_INTERVAL_MS)
    }

    private fun autoInitializeEngine() {
        if (AudioEngine.dynamicsProcessing != null) {
            Log.d("KZ_SERVICE", "Motor ya inicializado, no se requiere auto-init")
            return
        }
        Log.d("KZ_SERVICE", "Auto-inicializando motor de audio...")
        val hasSettings = AudioEngine.loadSettingsFromDisk(this)
        AudioEngine.initEffects(0)
        if (hasSettings) {
            AudioEngine.reapplyLastSettings()
            Log.d("KZ_SERVICE", "Motor auto-inicializado con ajustes guardados")
        } else {
            Log.d("KZ_SERVICE", "Motor auto-inicializado con valores por defecto")
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_TOGGLE) {
            isRunning = !isRunning
            AudioEngine.toggleAll(isRunning)
            val broadcastIntent = Intent("com.antigravity.kz_sonic_pro.UPDATE_STATE")
            broadcastIntent.putExtra("enabled", isRunning)
            sendBroadcast(broadcastIntent)
        }

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID, buildNotification(),
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                )
            } else {
                startForeground(NOTIFICATION_ID, buildNotification())
            }
            Log.d("KZ_SERVICE", "Foreground Service iniciado exitosamente (mediaPlayback)")
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error al iniciar FGS", e)
        }
        return START_STICKY
    }

    // ═══════════════════════════════════════════════════════════════════
    // AUTO-REINICIO MEJORADO:
    // BUG FIX: setExactAndAllowWhileIdle asegura que el AlarmManager
    // despierte el dispositivo incluso en modo doze (Android 6+).
    // El antiguo AlarmManager.set() es diferido indefinidamente en doze.
    // ═══════════════════════════════════════════════════════════════════
    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.w("KZ_SERVICE", "App removida de recientes. Programando auto-reinicio exacto...")
        val restartIntent = Intent(applicationContext, AudioService::class.java)
        val pendingIntent = PendingIntent.getService(
            applicationContext, 1, restartIntent,
            PendingIntent.FLAG_ONE_SHOT or PendingIntent.FLAG_IMMUTABLE
        )
        val alarmManager = getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val triggerAt = SystemClock.elapsedRealtime() + 1500L

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                // setExactAndAllowWhileIdle: Se ejecuta incluso en modo Doze
                alarmManager.setExactAndAllowWhileIdle(
                    AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pendingIntent
                )
            } else {
                alarmManager.setExact(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pendingIntent)
            }
            Log.d("KZ_SERVICE", "Auto-reinicio exacto programado en 1.5s")
        } catch (e: SecurityException) {
            // En Android 12+ puede requerir SCHEDULE_EXACT_ALARM si el usuario lo deniega
            Log.w("KZ_SERVICE", "No se pudo programar alarma exacta (SecurityException). Fallback a alarma normal.")
            alarmManager.set(AlarmManager.ELAPSED_REALTIME_WAKEUP, triggerAt, pendingIntent)
        } catch (e: Exception) {
            Log.e("KZ_SERVICE", "Error al programar auto-reinicio: ${e.message}")
        }

        super.onTaskRemoved(rootIntent)
    }

    private fun buildNotification(): Notification {
        val toggleIntent = Intent(this, AudioService::class.java).apply { action = ACTION_TOGGLE }
        val pendingToggle = PendingIntent.getService(this, 0, toggleIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

        val mainIntent = Intent(this, MainActivity::class.java)
        val pendingMain = PendingIntent.getActivity(this, 0, mainIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)

        val statusText = if (isRunning) "ENGINEER: ACTIVO" else "ENGINEER: EN ESPERA"
        val actionText = if (isRunning) "DESACTIVAR" else "ACTIVAR"

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("KZ Sonic Pro Engine")
            .setContentText(statusText)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentIntent(pendingMain)
            .setOngoing(true)
            .addAction(android.R.drawable.ic_media_play, actionText, pendingToggle)
            .setStyle(MediaNotificationCompat.MediaStyle().setShowActionsInCompactView(0))
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .build()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID, "KZ Sonic Background Engine",
                NotificationManager.IMPORTANCE_HIGH
            ).apply {
                description = "Controles del motor de audio KZ Sonic Pro"
                setShowBadge(false)
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }

    override fun onDestroy() {
        // Detener HandlerThread limpiamente
        keepAliveHandler?.removeCallbacks(healthCheckRunnable)
        keepAliveHandler?.removeCallbacks(wakeLockRenewalRunnable)
        handlerThread?.quitSafely()
        handlerThread = null
        keepAliveHandler = null

        try { audioSessionReceiver?.let { unregisterReceiver(it) } } catch (_: Exception) {}
        audioSessionReceiver = null

        try { screenReceiver?.let { unregisterReceiver(it) } } catch (_: Exception) {}
        screenReceiver = null

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
            mediaSession?.isActive = false
            mediaSession?.release()
            mediaSession = null
        }

        if (wakeLock?.isHeld == true) {
            wakeLock?.release()
            Log.d("KZ_SERVICE", "WakeLock liberado")
        }
        wakeLock = null

        super.onDestroy()
    }
}
