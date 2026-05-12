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
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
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
    
    private var lastSessionId: Int = 0
    private var equalizer: Equalizer? = null
    private var bassBoost: BassBoost? = null

    private val controllerCallback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) {
            sendMetadataUpdate(currentController)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SETTINGS_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openNotificationSettings" -> {
                    startActivity(Intent("android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS"))
                    result.success(true)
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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "initEffects" -> {
                    val sessionId = call.argument<Int>("sessionId") ?: 0
                    if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
                        requestPermissions(arrayOf(android.Manifest.permission.RECORD_AUDIO), 1001)
                    }
                    AudioEngine.initEffects(sessionId)
                    setupVisualizer(sessionId)
                    result.success(true)
                }
                "updateMastering" -> {
                    val bands = call.argument<List<Double>>("bands") ?: emptyList()
                    val bass = call.argument<Double>("bass") ?: 0.0
                    val limiterGain = call.argument<Double>("limiterGain") ?: 0.0
                    val virtualizer = call.argument<Double>("virtualizer") ?: 0.0
                    AudioEngine.updateDynamics(bands, bass, limiterGain, virtualizer)
                    result.success(true)
                }
                "openBatterySettings" -> {
                    val intent = Intent()
                    intent.action = Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                    intent.data = Uri.parse("package:$packageName")
                    startActivity(intent)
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
                    else if (visualizerSink != null) setupVisualizer(lastSessionId)
                    result.success(true)
                }
                "setReverb" -> {
                    val preset = call.argument<Int>("preset") ?: 0
                    AudioEngine.reverb?.preset = preset.toShort()
                    result.success(true)
                }
                "toggleEffects" -> {
                    val enabled = call.argument<Boolean>("enabled") ?: true
                    AudioEngine.toggleAll(enabled)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, METADATA_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                    setupMediaListener()
                }
                override fun onCancel(arguments: Any?) { eventSink = null }
            }
        )

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, VISUALIZER_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    visualizerSink = events
                    setupVisualizer(lastSessionId)
                }
                override fun onCancel(arguments: Any?) {
                    visualizer?.enabled = false
                    visualizer?.release()
                    visualizer = null
                    visualizerSink = null
                }
            }
        )

        // Iniciar Servicio Maestro de Audio
        val serviceIntent = Intent(this, AudioService::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            startForegroundService(serviceIntent)
        } else {
            startService(serviceIntent)
        }

        // Iniciar Receptor de Estado
        setupStateReceiver()

        // Motor de Persistencia (Keep-Alive) para Infinix
        Timer().scheduleAtFixedRate(object : TimerTask() {
            override fun run() {
                if (this@MainActivity.isMasterEnabled) {
                    runOnUiThread {
                        // Forzar reaplicación si el sistema los apagó
                        if (equalizer?.enabled == false) equalizer?.enabled = true
                        if (bassBoost?.enabled == false) bassBoost?.enabled = true
                    }
                }
            }
        }, 5000, 5000)
    }

    private fun setupStateReceiver() {
        val filter = android.content.IntentFilter("com.antigravity.kz_sonic_pro.UPDATE_STATE")
        val receiver = object : android.content.BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                val enabled = intent?.getBooleanExtra("enabled", true) ?: true
                this@MainActivity.isMasterEnabled = enabled
                AudioEngine.toggleAll(enabled)
                if (!enabled) visualizer?.enabled = false
                else if (visualizerSink != null) setupVisualizer(lastSessionId)
                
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
            updateActiveController(controllers.firstOrNull())

            manager.addOnActiveSessionsChangedListener({ updatedControllers ->
                updateActiveController(updatedControllers?.firstOrNull())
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
            setupVisualizer(lastSessionId)
        }
    }

    private fun setupVisualizer(sessionId: Int = 0) {
        try {
            visualizer?.release()
            visualizer = null
            
            // Usamos un bloque de control para evitar cierres inesperados
            visualizer = Visualizer(sessionId).apply {
                captureSize = Visualizer.getCaptureSizeRange()[1]
                setDataCaptureListener(object : Visualizer.OnDataCaptureListener {
                    override fun onWaveFormDataCapture(v: Visualizer?, waveform: ByteArray?, samplingRate: Int) {}
                    override fun onFftDataCapture(v: Visualizer?, fft: ByteArray?, samplingRate: Int) {
                        runOnUiThread { visualizerSink?.success(fft) }
                    }
                }, Visualizer.getMaxCaptureRate() / 2, false, true)
                enabled = true
            }
            android.util.Log.d("KZ_ENGINE", "Visualizador inicializado con éxito")
        } catch (e: Exception) {
            android.util.Log.e("KZ_ENGINE", "Error al iniciar Visualizador: ${e.message}")
        }
    }


}

class NotificationListener : android.service.notification.NotificationListenerService()
