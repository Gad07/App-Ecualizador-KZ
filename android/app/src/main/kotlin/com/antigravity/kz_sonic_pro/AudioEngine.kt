package com.antigravity.kz_sonic_pro

import android.util.Log
import android.os.Build
import android.content.Context
import android.content.SharedPreferences
import android.media.audiofx.*
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder

object AudioEngine {
    var dynamicsProcessing: DynamicsProcessing? = null
    var equalizer: Equalizer? = null
    var bassBoost: BassBoost? = null
    var virtualizer: Virtualizer? = null
    var loudness: LoudnessEnhancer? = null
    var reverb: PresetReverb? = null

    // ANC independiente en sesión global (no requiere transparencia activa)
    private var ancNoiseSuppressor: NoiseSuppressor? = null
    private var ancAudioRecord: AudioRecord? = null

    var lastSessionId: Int = 0
    var isMasterEnabled = true
    var isTransparencyEnabled = false
    var isAncEnabled = true
    var isSpatialAudioEnabled = false
    private var transparencyThread: Thread? = null
    private var isThreadRunning = false
    private var keepAliveTrack: AudioTrack? = null
    private var keepAliveThread: Thread? = null

    // ═══════════════════════════════════════════════════════════════════
    // FLAG ATÓMICO para evitar race condition en restartKeepAliveStream
    // ═══════════════════════════════════════════════════════════════════
    @Volatile private var isKeepAliveRunning = false
    @Volatile private var isRestarting = false

    // Mutex para softReinit — evita reinicializaciones simultáneas
    private val reinitLock = Any()

    // Últimos parámetros aplicados
    private var lastBands: List<Double> = List(10) { 0.0 }
    private var lastBass: Double = 0.0
    private var lastLimiterGain: Double = 0.0
    private var lastVirtualStrength: Double = 0.0
    private var lastBalance: Double = 0.0
    private var lastNightMode: Boolean = false
    private var lastReverbPreset: Int = 0
    private var lastIsAncEnabled: Boolean = true
    private var hasSettingsBeenApplied = false

    fun initEffects(sessionId: Int) {
        lastSessionId = sessionId
        try {
            releaseEffects()
            startGhostAudioThread()

            val channelCount = 2 // SIEMPRE 2 canales (estéreo) para sincronizar fase entre L y R
            val dpAvailable = isDynamicsProcessingAvailable(sessionId)

            if (dpAvailable) {
                val builder = DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_TIME_RESOLUTION,
                    channelCount,
                    true, 10,  // PreEQ: Sí, 10 bandas
                    false, 0,  // MBC: No
                    false, 0,  // PostEQ: No
                    true       // Limiter: Sí
                )
                dynamicsProcessing = DynamicsProcessing(1000, sessionId, builder.build()).apply { enabled = true }
                Log.d("KZ_ENGINE", "DynamicsProcessing estéreo (2 canales, prioridad 1000) inicializado")
            } else {
                Log.w("KZ_ENGINE", "DynamicsProcessing no disponible. Usando Equalizer fallback (prioridad 1000).")
                try {
                    equalizer = Equalizer(1000, sessionId).apply {
                        enabled = true
                        usePreset(0)
                    }
                } catch (e: Exception) {
                    Log.e("KZ_ENGINE", "Error inicializando Equalizer fallback: ${e.message}")
                }
            }

            bassBoost = tryCreate { BassBoost(1000, sessionId).apply { enabled = true } }
            virtualizer = tryCreate { Virtualizer(1000, sessionId).apply { enabled = true } }
            loudness = tryCreate { LoudnessEnhancer(sessionId).apply { enabled = true } }
            reverb = tryCreate { PresetReverb(1000, sessionId).apply { enabled = true } }

            // Iniciar ANC independiente (sin depender de transparencia activa)
            initStandaloneAnc()

            startKeepAliveStream()
            Log.d("KZ_ENGINE", "AudioEngine inicializado en sesión $sessionId (ch=$channelCount, dp=$dpAvailable)")
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error Init: ${e.message}")
        }
    }

    fun releaseEffects() {
        isThreadRunning = false
        try { dynamicsProcessing?.release() } catch (_: Exception) {}
        dynamicsProcessing = null
        try { bassBoost?.release() } catch (_: Exception) {}
        bassBoost = null
        try { virtualizer?.release() } catch (_: Exception) {}
        virtualizer = null
        try { loudness?.release() } catch (_: Exception) {}
        loudness = null
        try { reverb?.release() } catch (_: Exception) {}
        reverb = null
        releaseStandaloneAnc()
        isKeepAliveRunning = false
        keepAliveThread?.interrupt()
        keepAliveThread = null
        try { keepAliveTrack?.stop() } catch (_: Exception) {}
        try { keepAliveTrack?.release() } catch (_: Exception) {}
        keepAliveTrack = null
    }

    /**
     * Re-inicialización suave con mutex — evita que el timer y el screen-receiver
     * llamen a softReinit() simultáneamente, lo que causaría doble inicialización.
     */
    fun softReinit() {
        synchronized(reinitLock) {
            try {
                val sessionId = lastSessionId
                val channelCount = 2

                try { dynamicsProcessing?.release() } catch (_: Exception) {}
                try { bassBoost?.release() } catch (_: Exception) {}
                try { virtualizer?.release() } catch (_: Exception) {}
                try { loudness?.release() } catch (_: Exception) {}
                try { reverb?.release() } catch (_: Exception) {}

                val builder = DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_TIME_RESOLUTION,
                    channelCount, true, 10, false, 0, false, 0, true
                )
                dynamicsProcessing = DynamicsProcessing(1000, sessionId, builder.build()).apply { enabled = true }
                bassBoost = tryCreate { BassBoost(1000, sessionId).apply { enabled = false } }
                virtualizer = tryCreate { Virtualizer(1000, sessionId).apply { enabled = false } }
                loudness = tryCreate { LoudnessEnhancer(sessionId).apply { enabled = false } }
                reverb = tryCreate { PresetReverb(1000, sessionId).apply { enabled = true } }

                // Re-sincronizar ANC
                updateAncState(lastIsAncEnabled && isMasterEnabled)

                reapplyLastSettings()
                Log.d("KZ_ENGINE", "Soft re-init completado (canales=$channelCount)")
            } catch (e: Exception) {
                Log.e("KZ_ENGINE", "Soft re-init falló, haciendo init completo: ${e.message}")
                initEffects(lastSessionId)
                reapplyLastSettings()
            }
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // ANC INDEPENDIENTE — No requiere transparencia activa
    // Usa NoiseSuppressor en una sesión de AudioRecord dedicada
    // ═══════════════════════════════════════════════════════════════════
    private fun initStandaloneAnc() {
        releaseStandaloneAnc()
        // No abrir AudioRecord en background a menos que la transparencia esté encendida
        // para evitar que Android 12+ congele el subsistema de audio por acceso al micrófono con pantalla bloqueada
    }

    private fun releaseStandaloneAnc() {
        try { ancNoiseSuppressor?.release() } catch (_: Exception) {}
        ancNoiseSuppressor = null
        try {
            ancAudioRecord?.stop()
            ancAudioRecord?.release()
        } catch (_: Exception) {}
        ancAudioRecord = null
    }

    fun updateAncState(enable: Boolean) {
        // Actualizar NoiseSuppressor del ANC independiente
        ancNoiseSuppressor?.let {
            it.enabled = enable
            Log.d("KZ_ENGINE", "ANC standalone -> enabled=$enable")
        }
        // También actualizar el NoiseSuppressor de transparencia si existe
        transparencyNoiseSuppressor?.let {
            it.enabled = enable
            Log.d("KZ_ENGINE", "ANC transparencia -> enabled=$enable")
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // KEEP ALIVE STREAM — Ahora con soporte ESTÉREO para Audio Espacial 3D
    // FIX: Race condition corregida con isRestarting flag
    // ═══════════════════════════════════════════════════════════════════
    private fun startKeepAliveStream() {
        // Desactivado: Crear un AudioTrack secundario en USAGE_MEDIA causaba conflictos
        // de concurrencia y duelos de foco de audio en MediaTek AudioPolicyManager
        // cuando Spotify o YouTube intentaban reproducir con la pantalla apagada.
        // El AudioService en modo Foreground Service + WakeLock es 100% suficiente.
        isKeepAliveRunning = false
        isRestarting = false
    }

    fun restartKeepAliveStream() {
        // No-op para mantener compatibilidad de llamada
        isKeepAliveRunning = false
        isRestarting = false
    }

    // ═══════════════════════════════════════════════════════════════════
    // HILO DE TRANSPARENCIA — Con ANC mejorado (soft-clip + EMA filter)
    // BUG FIX: ANC desacoplado, NoiseSuppressor accesible externamente
    // ═══════════════════════════════════════════════════════════════════
    private var noiseSuppressor: NoiseSuppressor? = null
    // Alias público para que updateAncState() pueda acceder al NoiseSuppressor de transparencia
    private var transparencyNoiseSuppressor: NoiseSuppressor?
        get() = noiseSuppressor
        set(value) { noiseSuppressor = value }

    private fun startGhostAudioThread() {
        if (isThreadRunning) return
        isThreadRunning = true
        transparencyThread = Thread {
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_AUDIO)

            val sampleRate = 44100
            val channelConfigIn = AudioFormat.CHANNEL_IN_MONO
            val channelConfigOut = AudioFormat.CHANNEL_OUT_MONO
            val audioFormat = AudioFormat.ENCODING_PCM_16BIT
            val minBufSize = AudioRecord.getMinBufferSize(sampleRate, channelConfigIn, audioFormat)
            val minBufSizeShorts = minBufSize / 2

            var audioRecord: AudioRecord? = null
            var audioTrack: AudioTrack? = null
            val buffer = ShortArray(minBufSizeShorts)

            // EMA (Exponential Moving Average) para estimación del ruido ambiente
            var noiseFloorEma = 500.0f  // Nivel inicial de ruido estimado
            val emaAlpha = 0.005f       // Alpha bajo = memoria larga = estimación estable

            fun releaseDevices() {
                try {
                    noiseSuppressor?.release()
                    noiseSuppressor = null
                } catch (_: Exception) {}
                try {
                    audioRecord?.stop()
                    audioRecord?.release()
                } catch (_: Exception) {}
                audioRecord = null
                try {
                    audioTrack?.stop()
                    audioTrack?.release()
                } catch (_: Exception) {}
                audioTrack = null
            }

            fun initDevices() {
                try {
                    releaseDevices()
                    if (isTransparencyEnabled && isMasterEnabled) {
                        audioRecord = AudioRecord(
                            MediaRecorder.AudioSource.MIC, sampleRate,
                            channelConfigIn, audioFormat, minBufSize * 4
                        )
                        audioTrack = AudioTrack(
                            AudioManager.STREAM_MUSIC, sampleRate,
                            channelConfigOut, audioFormat, minBufSize * 4, AudioTrack.MODE_STREAM
                        )
                        if (NoiseSuppressor.isAvailable() && audioRecord != null) {
                            noiseSuppressor = NoiseSuppressor.create(audioRecord!!.audioSessionId)
                            noiseSuppressor?.enabled = isAncEnabled && isMasterEnabled
                        }
                        Log.d("KZ_ENGINE", "Dispositivos de transparencia inicializados")
                    }
                } catch (e: Exception) {
                    Log.e("KZ_ENGINE", "Error inicializando transparencia: ${e.message}")
                }
            }

            try {
                while (isThreadRunning) {
                    if (isTransparencyEnabled && isMasterEnabled) {
                        if (audioRecord == null || audioTrack == null ||
                            audioRecord?.state != AudioRecord.STATE_INITIALIZED ||
                            audioTrack?.state != AudioTrack.STATE_INITIALIZED) {
                            initDevices()
                            Thread.sleep(1000)
                            continue
                        }

                        val rec = audioRecord ?: continue
                        val trk = audioTrack ?: continue

                        try {
                            if (rec.recordingState != AudioRecord.RECORDSTATE_RECORDING) rec.startRecording()
                            if (trk.playState != AudioTrack.PLAYSTATE_PLAYING) trk.play()

                            val read = rec.read(buffer, 0, buffer.size)
                            if (read > 0) {
                                for (i in 0 until read) {
                                    val raw = buffer[i].toFloat()

                                    // ─── ANC MEJORADO CON EMA ───────────────────────────────
                                    // 1. Actualizar estimación del ruido con EMA sobre valor absoluto
                                    val absRaw = Math.abs(raw)
                                    noiseFloorEma = emaAlpha * absRaw + (1f - emaAlpha) * noiseFloorEma

                                    var processed = if (isAncEnabled) {
                                        // 2. Calcular cuánto está por encima del ruido de fondo
                                        val signalAboveNoise = absRaw - noiseFloorEma * 1.5f
                                        if (signalAboveNoise > 0) {
                                            // Señal real por encima del ruido: amplificar suavemente
                                            val gain = 1.8f + (signalAboveNoise / (noiseFloorEma * 5f)).coerceIn(0f, 1.2f)
                                            raw * gain
                                        } else {
                                            // En el piso de ruido: atenuar significativamente
                                            raw * 0.15f
                                        }
                                    } else {
                                        // Sin ANC: solo amplificación limpia
                                        raw * 1.8f // BUG FIX: 3.5f era demasiado alto → saturación
                                    }

                                    // ─── SOFT CLIP (evita distorsión por saturación digital) ─
                                    // Usa tanh en vez de coerceIn para una saturación musical
                                    val normalized = processed / 32768f
                                    val softClipped = Math.tanh(normalized.toDouble()).toFloat()
                                    buffer[i] = (softClipped * 32767f).toInt().toShort()
                                }
                                trk.write(buffer, 0, read)
                            } else if (read == AudioRecord.ERROR_DEAD_OBJECT || read == AudioRecord.ERROR_INVALID_OPERATION) {
                                Log.e("KZ_ENGINE", "Falla de hardware de audio ($read). Recreando...")
                                initDevices()
                                Thread.sleep(500)
                            } else {
                                Thread.sleep(10)
                            }
                        } catch (e: Exception) {
                            Log.e("KZ_ENGINE", "Error en ciclo de transparencia: ${e.message}. Recreando...")
                            initDevices()
                            Thread.sleep(500)
                        }
                    } else {
                        if (audioRecord != null || audioTrack != null) {
                            Log.d("KZ_ENGINE", "Liberando hardware de transparencia")
                            releaseDevices()
                        }
                        Thread.sleep(1000)
                    }
                }
            } catch (e: Exception) {
                Log.e("KZ_ENGINE", "Error fatal en hilo de transparencia: ${e.message}")
            } finally {
                releaseDevices()
            }
        }
        transparencyThread?.start()
    }

    fun toggleAll(enabled: Boolean) {
        isMasterEnabled = enabled
        dynamicsProcessing?.enabled = enabled
        bassBoost?.enabled = enabled
        virtualizer?.enabled = enabled
        loudness?.enabled = enabled
        reverb?.enabled = enabled
        // Sincronizar ANC con el estado master
        updateAncState(isAncEnabled && enabled)
    }

    fun updateDynamics(bands: List<Double>, bass: Double, limiterGain: Double, virtualStrength: Double, balance: Double = 0.0, nightMode: Boolean = false, reverbPreset: Int = 0, isAncEnabled: Boolean = true) {
        lastBands = bands.toList()
        lastBass = bass
        lastLimiterGain = limiterGain
        lastVirtualStrength = virtualStrength
        lastBalance = balance
        lastNightMode = nightMode
        lastReverbPreset = reverbPreset
        lastIsAncEnabled = isAncEnabled
        hasSettingsBeenApplied = true

        saveSettingsToDisk()

        val dp = dynamicsProcessing ?: return
        try {
            AudioEngine.isAncEnabled = isAncEnabled
            val shouldEnable = isMasterEnabled

            // Reverb
            reverb?.apply {
                enabled = shouldEnable && reverbPreset > 0
                if (enabled) preset = reverbPreset.toShort()
            }

            // BUG FIX: ANC ahora se actualiza a través de updateAncState
            // que controla AMBOS: el NoiseSuppressor de transparencia Y el ANC standalone
            updateAncState(isAncEnabled && shouldEnable)

            val eqFrequencies = floatArrayOf(31f, 62f, 125f, 250f, 500f, 1000f, 2000f, 4000f, 8000f, 16000f)
            dp.enabled = shouldEnable
            if (shouldEnable) {
                // JNI NATIVO: Enviar coeficientes de ecualización a ambos canales
                for (ch in 0 until 2) {
                    for (i in 0 until 10) {
                        if (i < bands.size) {
                            val bandGain = bands[i].toFloat().coerceIn(-12.0f, 12.0f)
                            val eqBand = DynamicsProcessing.EqBand(true, eqFrequencies[i], bandGain)
                            dp.setPreEqBandByChannelIndex(ch, i, eqBand)
                        }
                    }

                    // Limitador estéreo transparente de estudio (evita saturación y retumbes)
                    val limiter = DynamicsProcessing.Limiter(
                        true, // inUse
                        true, // enabled
                        0,    // linkGroup
                        if (nightMode) 10.0f else 2.0f,
                        if (nightMode) 200.0f else 50.0f,
                        if (nightMode) 8.0f else 4.0f,
                        if (nightMode) -12.0f else -1.0f,
                        if (nightMode) 1.0f else 1.5f // Ganancia limpia y transparente sin inflar el sub-grave
                    )
                    dp.setLimiterByChannelIndex(ch, limiter)
                }
            }

            // Desactivar BassBoost y Loudness artificiales para eliminar el retumbe excesivo
            // Los graves ahora se controlan con total precisión y nitidez a través del ecualizador de 10 bandas
            bassBoost?.apply { enabled = false }
            loudness?.apply { enabled = false }
            virtualizer?.apply {
                enabled = shouldEnable && isSpatialAudioEnabled && virtualStrength > 0
                if (enabled) {
                    // Fuerza sutil para evitar cancelaciones de fase / efecto hueco
                    setStrength((virtualStrength * 2.0).toInt().coerceIn(0, 250).toShort())
                }
            }

            // Fallback Equalizer
            equalizer?.let { eq ->
                eq.enabled = shouldEnable
                if (shouldEnable) {
                    val numBands = eq.numberOfBands.toInt()
                    for (i in 0 until numBands) {
                        if (i < bands.size) {
                            val mb = (bands[i] * 100).toInt().coerceIn(
                                eq.bandLevelRange[0].toInt(),
                                eq.bandLevelRange[1].toInt()
                            ).toShort()
                            eq.setBandLevel(i.toShort(), mb)
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error Update: ${e.message}")
        }
    }

    fun reapplyLastSettings() {
        if (!hasSettingsBeenApplied) return
        Log.d("KZ_ENGINE", "Re-aplicando últimos parámetros de ecualización...")
        updateDynamics(lastBands, lastBass, lastLimiterGain, lastVirtualStrength, lastBalance, lastNightMode, lastReverbPreset, lastIsAncEnabled)
    }

    fun deepHealthCheck(): Boolean {
        // No intentar health check si hay un reinit en progreso
        if (isRestarting) return true
        try {
            if (dynamicsProcessing != null) {
                dynamicsProcessing?.getPreEqBandByChannelIndex(0, 0)?.gain
            } else if (equalizer != null) {
                equalizer?.getBandLevel(0.toShort())
            } else {
                // Ningún procesador está activo
                return false
            }
            // Efectos secundarios (opcionales)
            try { bassBoost?.roundedStrength } catch (_: Exception) {}
            try { loudness?.targetGain } catch (_: Exception) {}
            return true
        } catch (e: Exception) {
            Log.w("KZ_ENGINE", "Deep Health Check FALLÓ: ${e.message}")
            return false
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // PERSISTENCIA EN DISCO
    // ═══════════════════════════════════════════════════════════════════
    private var appContext: Context? = null

    fun setContext(ctx: Context) {
        appContext = ctx.applicationContext
    }

    private fun getPrefs(): SharedPreferences? {
        return appContext?.getSharedPreferences("kz_engine_state", Context.MODE_PRIVATE)
    }

    private fun saveSettingsToDisk() {
        try {
            getPrefs()?.edit()?.apply {
                putString("bands", lastBands.joinToString(","))
                putFloat("bass", lastBass.toFloat())
                putFloat("limiterGain", lastLimiterGain.toFloat())
                putFloat("virtualStrength", lastVirtualStrength.toFloat())
                putFloat("balance", lastBalance.toFloat())
                putBoolean("nightMode", lastNightMode)
                putInt("reverbPreset", lastReverbPreset)
                putBoolean("isAncEnabled", lastIsAncEnabled)
                putBoolean("isMasterEnabled", isMasterEnabled)
                putBoolean("isSpatialAudioEnabled", isSpatialAudioEnabled)
                putBoolean("hasSettings", true)
                apply()
            }
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error guardando ajustes en disco: ${e.message}")
        }
    }

    fun loadSettingsFromDisk(ctx: Context): Boolean {
        setContext(ctx)
        try {
            val prefs = getPrefs() ?: return false
            if (!prefs.getBoolean("hasSettings", false)) return false

            val bandsStr = prefs.getString("bands", null) ?: return false
            lastBands = bandsStr.split(",").map { it.toDouble() }
            lastBass = prefs.getFloat("bass", 0f).toDouble()
            lastLimiterGain = prefs.getFloat("limiterGain", 0f).toDouble()
            lastVirtualStrength = prefs.getFloat("virtualStrength", 0f).toDouble()
            lastBalance = prefs.getFloat("balance", 0f).toDouble()
            lastNightMode = prefs.getBoolean("nightMode", false)
            lastReverbPreset = prefs.getInt("reverbPreset", 0)
            lastIsAncEnabled = prefs.getBoolean("isAncEnabled", true)
            isMasterEnabled = prefs.getBoolean("isMasterEnabled", true)
            isSpatialAudioEnabled = prefs.getBoolean("isSpatialAudioEnabled", false)
            hasSettingsBeenApplied = true

            Log.d("KZ_ENGINE", "Ajustes cargados: master=$isMasterEnabled, spatial=$isSpatialAudioEnabled, bands=${lastBands.size}")
            return true
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error cargando ajustes desde disco: ${e.message}")
            return false
        }
    }

    private inline fun <T> tryCreate(creator: () -> T): T? {
        return try {
            creator()
        } catch (e: Exception) {
            Log.w("KZ_ENGINE", "Efecto secundario no disponible en este hardware: ${e.message}")
            null
        }
    }

    private fun isDynamicsProcessingAvailable(sessionId: Int): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return false
        return try {
            val testConfig = DynamicsProcessing.Config.Builder(
                DynamicsProcessing.VARIANT_FAVOR_TIME_RESOLUTION,
                1, true, 1, false, 0, false, 0, true
            ).build()
            val testDp = DynamicsProcessing(0, sessionId, testConfig)
            testDp.release()
            true
        } catch (e: Exception) {
            Log.w("KZ_ENGINE", "DynamicsProcessing no soportado por el hardware del SoC: ${e.message}")
            false
        }
    }
}
