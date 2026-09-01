package com.antigravity.kz_sonic_pro

import android.content.ComponentName
import android.content.Context
import java.util.*
import android.util.Log
import android.media.MediaMetadata
import android.media.audiofx.*
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.os.Build
import android.os.Bundle
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibrationAttributes
import android.os.VibratorManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import android.content.Intent
import android.net.Uri
import android.provider.Settings

class MainActivity : FlutterActivity() {
    private val METADATA_CHANNEL = "com.antigravity.kz_sonic_pro/music_metadata"
    private val SETTINGS_CHANNEL = "com.antigravity.kz_sonic_pro/settings"
    private val AUDIO_CHANNEL = "com.antigravity.kz_sonic_pro/audio"
    private val VISUALIZER_CHANNEL = "com.antigravity.kz_sonic_pro/visualizer"
    
    private var eventSink: EventChannel.EventSink? = null
    private var visualizerSink: EventChannel.EventSink? = null
    private var isMasterEnabled = true
    private var visualizer: Visualizer? = null
    private var currentController: MediaController? = null

    private val controllerCallback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) {
            sendMetadataUpdate(currentController)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Log.e("KZ_MAIN", "=== MAIN ACTIVITY ONCREATE ===")
        try {
            val file = java.io.File(cacheDir, "main_activity_check.txt")
            file.appendText("onCreate called at ${java.util.Date()}\n")
        } catch (e: Exception) {
            Log.e("KZ_MAIN", "Error writing check file: ${e.message}")
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val logFile = java.io.File(cacheDir, "main_activity_check.txt")
        try {
            logFile.appendText("configureFlutterEngine start at ${java.util.Date()}\n")
        } catch (e: Exception) {}

        try {
            // Dar contexto al AudioEngine para que pueda persistir ajustes en SharedPreferences
            AudioEngine.setContext(this)
            try { logFile.appendText("AudioEngine context set successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("AudioEngine context set failed: ${e.message}\n") } catch (ex: Exception) {}
        }

        try {
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SETTINGS_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openNotificationSettings" -> {
                    startActivity(Intent("android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS"))
                    result.success(true)
                }
                "requestBatteryOptimization" -> {
                    try {
                        val intent = Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                        intent.data = android.net.Uri.parse("package:$packageName")
                        startActivity(intent)
                        result.success(true)
                    } catch (e: Exception) {
                        result.success(false)
                    }
                }
                "requestAutoStart" -> {
                    // ─── AUTO-START PARA MÚLTIPLES ROMs ─────────────────────────────────
                    // Cada fabricante tiene su propio gestor de apps en segundo plano.
                    // Se intentan en orden de probabilidad; si falla, se cae al siguiente.
                    val romIntents = listOf(
                        // Transsion (Infinix, Tecno, itel) — dispositivo del usuario
                        android.content.ComponentName("com.transsion.phonemanager", "com.transsion.phonemanager.autostart.AutoStartActivity"),
                        // Infinix alternativo
                        android.content.ComponentName("com.infinix.phonemanager", "com.infinix.phonemanager.autostart.AutoStartActivity"),
                        // Samsung (One UI) — Optimización de batería
                        android.content.ComponentName("com.samsung.android.lool", "com.samsung.android.lool.ui.SleepingAppsActivity"),
                        // Samsung alternativo
                        android.content.ComponentName("com.samsung.android.sm.ui.battery", "com.samsung.android.sm.ui.battery.BatteryActivity"),
                        // Xiaomi / MIUI — Autostart
                        android.content.ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
                        // Xiaomi alternativo
                        android.content.ComponentName("com.miui.securitycenter", "com.miui.securitycenter.MainActivity"),
                        // OPPO (ColorOS)
                        android.content.ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
                        // OPPO alternativo
                        android.content.ComponentName("com.coloros.oppoguardelf", "com.coloros.powermanager.powersaver.PowerUsageModelActivity"),
                        // Realme (basado en ColorOS)
                        android.content.ComponentName("com.realme.safecenter", "com.realme.safecenter.permission.startup.StartupAppListActivity"),
                        // Vivo (FuntouchOS / OriginOS)
                        android.content.ComponentName("com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"),
                        // Vivo alternativo
                        android.content.ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
                        // Huawei / Honor (EMUI / HarmonyOS)
                        android.content.ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
                        // Huawei alternativo
                        android.content.ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"),
                        // OnePlus (OxygenOS / ColorOS)
                        android.content.ComponentName("com.oneplus.security", "com.oneplus.security.chainlaunch.view.ChainLaunchAppListActivity"),
                        // Asus (ZenUI / ROG UI)
                        android.content.ComponentName("com.asus.mobilemanager", "com.asus.mobilemanager.MainActivity"),
                        // Asus ROG
                        android.content.ComponentName("com.asus.mobilemanager", "com.asus.mobilemanager.autostart.AutostartSettings"),
                        // Sony (XperiOS)
                        android.content.ComponentName("com.sonymobile.cta", "com.sonymobile.cta.SomcCTAMainActivity"),
                        // Lenovo (ZUI)
                        android.content.ComponentName("com.lenovo.security", "com.lenovo.security.purebackground.PureBackgroundActivity"),
                        // Meizu (Flyme)
                        android.content.ComponentName("com.meizu.safe", "com.meizu.safe.permission.SmartPermissionActivity"),
                        // Nokia (Android One / HMD)
                        android.content.ComponentName("com.evenwell.powersaving.g3", "com.evenwell.powersaving.g3.exception.PowerSaverExceptionActivity"),
                    )

                    var launched = false
                    for (component in romIntents) {
                        try {
                            val intent = Intent().apply { this.component = component }
                            val pm = packageManager
                            val resolveInfo = pm.resolveActivity(intent, 0)
                            if (resolveInfo != null) {
                                startActivity(intent)
                                launched = true
                                Log.d("KZ_MAIN", "Auto-start abierto: ${component.packageName}")
                                break
                            }
                        } catch (e: Exception) {
                            // Continuar con el siguiente intent
                        }
                    }

                    if (!launched) {
                        // Fallback universal: Configuración de detalles de la app
                        try {
                            val fallback = Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                            fallback.data = android.net.Uri.parse("package:$packageName")
                            startActivity(fallback)
                            launched = true
                        } catch (e: Exception) {
                            Log.w("KZ_MAIN", "No se pudo abrir configuración de app: ${e.message}")
                        }
                    }
                    result.success(launched)
                }
                "requestNotificationPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 101)
                    }
                    result.success(true)
                }
                "checkNotificationPermission" -> {
                    val packageName = packageName
                    val flat = Settings.Secure.getString(contentResolver, "enabled_notification_listeners")
                    val enabled = flat != null && flat.contains(packageName)
                    result.success(enabled)
                }
                else -> result.notImplemented()
            }
        }
        try { logFile.appendText("SETTINGS_CHANNEL registered successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("SETTINGS_CHANNEL registration failed: ${e.message}\n") } catch (ex: Exception) {}
        }

        try {
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "initEffects" -> {
                    val sessionId = call.argument<Int>("sessionId") ?: 0
                    val isMaster = call.argument<Boolean>("isMasterEnabled") ?: true
                    this@MainActivity.isMasterEnabled = isMaster
                    AudioEngine.isMasterEnabled = isMaster
                    if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 1001)
                    }
                    AudioEngine.initEffects(sessionId)
                    AudioEngine.toggleAll(isMaster)
                    setupVisualizer(sessionId)
                    result.success(true)
                }
                "update_eq" -> {
                    val bands = call.argument<List<Double>>("bands") ?: List(10) { 0.0 }
                    val bass = call.argument<Double>("bass") ?: 0.0
                    val limiterGain = call.argument<Double>("loudness") ?: 0.0
                    val virtualStrength = call.argument<Double>("virtualizer") ?: 0.0
                    val balance = call.argument<Double>("balance") ?: 0.0
                    val nightMode = call.argument<Boolean>("nightMode") ?: false
                    val reverbPreset = call.argument<Int>("reverbPreset") ?: 0
                    AudioEngine.updateDynamics(bands, bass, limiterGain, virtualStrength, balance, nightMode, reverbPreset)
                    result.success(true)
                }
                "updateMastering" -> {
                    val bands = call.argument<List<Double>>("bands") ?: emptyList()
                    val bass = call.argument<Double>("bass") ?: 0.0
                    val limiterGain = call.argument<Double>("limiterGain") ?: 0.0
                    val virtualizer = call.argument<Double>("virtualizer") ?: 0.0
                    val balance = call.argument<Double>("balance") ?: 0.0
                    val nightMode = call.argument<Boolean>("nightMode") ?: false
                    val reverbPreset = call.argument<Int>("reverbPreset") ?: 0
                    val isAncEnabled = call.argument<Boolean>("isAncEnabled") ?: true
                    AudioEngine.updateDynamics(bands, bass, limiterGain, virtualizer, balance, nightMode, reverbPreset, isAncEnabled)
                    result.success(true)
                }
                "openBatterySettings" -> {
                    val intent = Intent()
                    intent.action = Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                    intent.data = Uri.parse("package:$packageName")
                    startActivity(intent)
                    result.success(true)
                }
                "updateTransparency" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    AudioEngine.isTransparencyEnabled = enabled
                    result.success(true)
                }
                "updateAnc" -> {
                    // BUG FIX: Canal directo para activar/desactivar ANC
                    // sin depender de que isTransparencyEnabled esté activo.
                    val enabled = call.argument<Boolean>("enabled") ?: true
                    AudioEngine.isAncEnabled = enabled
                    AudioEngine.updateAncState(enabled && AudioEngine.isMasterEnabled)
                    result.success(true)
                }
                "setBand" -> {
                    val band = call.argument<Int>("band") ?: 0
                    val level = call.argument<Int>("level") ?: 0
                    AudioEngine.equalizer?.setBandLevel(band.toShort(), level.toShort())
                    result.success(true)
                }
                "setBassBoost" -> {
                    val strength = call.argument<Int>("strength") ?: 0
                    AudioEngine.bassBoost?.setStrength(strength.toShort())
                    result.success(true)
                }
                "setVirtualizer" -> {
                    val strength = call.argument<Int>("strength") ?: 0
                    AudioEngine.virtualizer?.setStrength(strength.toShort())
                    result.success(true)
                }
                "setLoudness" -> {
                    val gain = call.argument<Int>("gain") ?: 0
                    AudioEngine.loudness?.setTargetGain(gain)
                    result.success(true)
                }
                "toggleMaster" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: true
                    isMasterEnabled = enabled
                    AudioEngine.toggleAll(enabled)
                    if (!enabled) visualizer?.enabled = false
                    else if (visualizerSink != null) setupVisualizer(AudioEngine.lastSessionId)
                    result.success(true)
                }
                "setReverb" -> {
                    val preset = call.argument<Int>("preset") ?: 0
                    AudioEngine.reverb?.preset = preset.toShort()
                    result.success(true)
                }
                "toggleEffects" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: true
                    isMasterEnabled = enabled // CORRECCIÓN: Sincronizar el keep-alive para evitar re-encendidos automáticos
                    AudioEngine.toggleAll(enabled)
                    result.success(true)
                }
                "startService" -> {
                    val serviceIntent = Intent(this@MainActivity, AudioService::class.java)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(serviceIntent)
                    } else {
                        startService(serviceIntent)
                    }
                    result.success(true)
                }
                "play" -> {
                    currentController?.transportControls?.play()
                    result.success(true)
                }
                "pause" -> {
                    currentController?.transportControls?.pause()
                    result.success(true)
                }
                "skipNext" -> {
                    currentController?.transportControls?.skipToNext()
                    result.success(true)
                }
                "skipPrevious" -> {
                    currentController?.transportControls?.skipToPrevious()
                    result.success(true)
                }
                "toggleSpatialAudio" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: false
                    val wasEnabled = AudioEngine.isSpatialAudioEnabled
                    AudioEngine.isSpatialAudioEnabled = enabled
                    if (wasEnabled != enabled) {
                        // BUG FIX: Reinicializar efectos completos para cambiar mono↔estéreo
                        // restartKeepAliveStream solo no es suficiente — DynamicsProcessing
                        // también necesita ser re-creado con el número correcto de canales.
                        AudioEngine.softReinit()
                        Log.d("KZ_MAIN", "Audio Espacial 3D -> ${if (enabled) "ESTÉREO" else "MONO"}. Motor re-inicializado.")
                    } else {
                        AudioEngine.restartKeepAliveStream()
                    }
                    result.success(true)
                }
                "vibrate" -> {
                    try {
                        val duration = call.argument<Int>("duration")?.toLong() ?: 50L
                        val amplitude = call.argument<Int>("amplitude") ?: VibrationEffect.DEFAULT_AMPLITUDE

                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            // API 31+ (Android 12+): Usar VibratorManager para acceso al vibrador correcto
                            val vibratorManager = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                            val vibrator = vibratorManager.defaultVibrator
                            val effect = VibrationEffect.createOneShot(duration, amplitude)
                            val attrs = VibrationAttributes.Builder()
                                .setUsage(VibrationAttributes.USAGE_MEDIA) // Clasificar como vibración de media
                                .build()
                            vibrator.vibrate(effect, attrs)
                        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            // API 26-30: Vibrator clásico con VibrationEffect
                            @Suppress("DEPRECATION")
                            val vibrator = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                            vibrator.vibrate(VibrationEffect.createOneShot(duration, amplitude))
                        } else {
                            // Fallback legacy
                            @Suppress("DEPRECATION")
                            val vibrator = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                            @Suppress("DEPRECATION")
                            vibrator.vibrate(duration)
                        }
                        result.success(true)
                    } catch (e: Exception) {
                        Log.e("KZ_MAIN", "Error al vibrar: ${e.message}")
                        result.error("VIBRATE_ERROR", e.message, null)
                    }
                }
                else -> result.notImplemented()
            }
        }
        try { logFile.appendText("AUDIO_CHANNEL registered successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("AUDIO_CHANNEL registration failed: ${e.message}\n") } catch (ex: Exception) {}
        }

        try {
            EventChannel(flutterEngine.dartExecutor.binaryMessenger, METADATA_CHANNEL).setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                        eventSink = events
                        setupMediaListener()
                    }
                    override fun onCancel(arguments: Any?) { eventSink = null }
                }
            )
            try { logFile.appendText("METADATA_CHANNEL registered successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("METADATA_CHANNEL registration failed: ${e.message}\n") } catch (ex: Exception) {}
        }

        try {
            EventChannel(flutterEngine.dartExecutor.binaryMessenger, VISUALIZER_CHANNEL).setStreamHandler(
                object : EventChannel.StreamHandler {
                    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                        visualizerSink = events
                        setupVisualizer(AudioEngine.lastSessionId)
                    }
                    override fun onCancel(arguments: Any?) {
                        visualizer?.enabled = false
                        visualizer?.release()
                        visualizer = null
                        visualizerSink = null
                    }
                }
            )
            try { logFile.appendText("VISUALIZER_CHANNEL registered successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("VISUALIZER_CHANNEL registration failed: ${e.message}\n") } catch (ex: Exception) {}
        }

        // El servicio maestro ahora se inicia desde Flutter (vía 'startService') 
        // DESPUÉS de que el usuario concede el permiso de micrófono, 
        // para evitar SecurityException en Android 14+.

        // Iniciar Receptor de Estado
        try {
            setupStateReceiver()
            try { logFile.appendText("setupStateReceiver executed successfully\n") } catch (e: Exception) {}
        } catch (e: Exception) {
            try { logFile.appendText("setupStateReceiver execution failed: ${e.message}\n") } catch (ex: Exception) {}
        }
        
        try { logFile.appendText("configureFlutterEngine completed successfully\n") } catch (e: Exception) {}
    }

    override fun onDestroy() {
        super.onDestroy()
        visualizer?.release()
        visualizer = null
        currentController?.unregisterCallback(controllerCallback)
    }

    private fun setupStateReceiver() {
        val filter = android.content.IntentFilter("com.antigravity.kz_sonic_pro.UPDATE_STATE")
        val receiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val enabled = intent?.getBooleanExtra("enabled", true) ?: true
                this@MainActivity.isMasterEnabled = enabled
                AudioEngine.toggleAll(enabled)
                if (!enabled) visualizer?.enabled = false
                else if (visualizerSink != null) setupVisualizer(AudioEngine.lastSessionId)
                
                MethodChannel(flutterEngine!!.dartExecutor.binaryMessenger, AUDIO_CHANNEL)
                    .invokeMethod("onStateChanged", mapOf("enabled" to enabled))
            }
        }
        
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(receiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
    }




    private fun setupMediaListener() {
        val manager = getSystemService(Context.MEDIA_SESSION_SERVICE) as MediaSessionManager
        val componentName = ComponentName(this, NotificationListener::class.java)

        try {
            val controllers = manager.getActiveSessions(componentName)
            // Omitir nuestra propia sesión de reproducción virtual para no romper la detección de género
            val externalController = controllers.firstOrNull { it.packageName != packageName }
            updateActiveController(externalController)

            manager.addOnActiveSessionsChangedListener({ updatedControllers ->
                val updatedExternal = updatedControllers?.firstOrNull { it.packageName != packageName }
                updateActiveController(updatedExternal)
            }, componentName)
        } catch (e: Exception) {}
    }

    private fun updateActiveController(newController: MediaController?) {
        currentController?.unregisterCallback(controllerCallback)
        currentController = newController
        currentController?.registerCallback(controllerCallback)
        sendMetadataUpdate(currentController)
    }

    private fun sendMetadataUpdate(controller: MediaController?) {
        val metadata = controller?.metadata
        if (metadata == null) {
            android.util.Log.w("KZ_ENGINE", "Metadata es nula para el controlador actual")
            return
        }

        val title = metadata.getString(MediaMetadata.METADATA_KEY_TITLE) ?: "Esperando música..."
        val artist = metadata.getString(MediaMetadata.METADATA_KEY_ARTIST) ?: "Artista desconocido"
        val genre = metadata.getString(MediaMetadata.METADATA_KEY_GENRE) ?: ""
        
        // Intentamos obtener la imagen de varias fuentes posibles
        var artBitmap = metadata.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART) 
                      ?: metadata.getBitmap(MediaMetadata.METADATA_KEY_ART)

        fun dispatch(bitmap: android.graphics.Bitmap?) {
            var artBytes: ByteArray? = null
            bitmap?.let {
                val stream = java.io.ByteArrayOutputStream()
                it.compress(android.graphics.Bitmap.CompressFormat.JPEG, 60, stream)
                artBytes = stream.toByteArray()
            }

            val data = mapOf(
                "title" to title,
                "artist" to artist,
                "genre" to genre,
                "packageName" to (controller.packageName ?: ""),
                "artBytes" to artBytes
            )
            runOnUiThread { 
                android.util.Log.d("KZ_ENGINE", "Enviando actualización: $title - Art: ${artBytes != null}")
                eventSink?.success(data) 
            }
        }

        if (artBitmap == null) {
            // Si no hay imagen, esperamos 500ms y reintentamos una vez (útil para Spotify/YT)
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                val retryMetadata = controller.metadata
                val retryBitmap = retryMetadata?.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
                                ?: retryMetadata?.getBitmap(MediaMetadata.METADATA_KEY_ART)
                dispatch(retryBitmap)
            }, 800)
        } else {
            dispatch(artBitmap)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1001 && grantResults.isNotEmpty() && grantResults[0] == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            android.util.Log.d("KZ_ENGINE", "Permiso concedido, iniciando visualizador...")
            setupVisualizer(AudioEngine.lastSessionId)
        }
    }

    // No alterar el visualizador ni reiniciar efectos en onPause/onResume
    // para que AudioFlinger mantenga el flujo continuo de audio sin cortes al bloquear la pantalla.

    private fun setupVisualizer(sessionId: Int = 0) {
        try {
            visualizer?.release()
            visualizer = null

            visualizer = Visualizer(sessionId).apply {
                captureSize = Visualizer.getCaptureSizeRange()[1]
                setDataCaptureListener(object : Visualizer.OnDataCaptureListener {
                    override fun onWaveFormDataCapture(v: Visualizer?, waveform: ByteArray?, samplingRate: Int) {}
                    override fun onFftDataCapture(v: Visualizer?, fft: ByteArray?, samplingRate: Int) {
                        if (fft != null && visualizerSink != null) {
                            runOnUiThread {
                                try {
                                    visualizerSink?.success(fft)
                                } catch (_: Exception) {}
                            }
                        }
                    }
                }, Visualizer.getMaxCaptureRate() / 2, false, true)
                enabled = true
            }
            Log.d("KZ_ENGINE", "Visualizador inicializado con éxito")
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error al iniciar Visualizador: ${e.message}")
        }
    }
}

class NotificationListener : android.service.notification.NotificationListenerService()
