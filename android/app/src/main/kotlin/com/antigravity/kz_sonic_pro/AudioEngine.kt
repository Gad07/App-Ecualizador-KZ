package com.antigravity.kz_sonic_pro

import android.media.audiofx.*
import android.util.Log

object AudioEngine {
    var dynamicsProcessing: DynamicsProcessing? = null
    var equalizer: Equalizer? = null
    var bassBoost: BassBoost? = null
    var virtualizer: Virtualizer? = null
    var loudness: LoudnessEnhancer? = null
    var reverb: PresetReverb? = null
    
    var lastSessionId: Int = 0
    var isMasterEnabled = true

    fun initEffects(sessionId: Int) {
        lastSessionId = sessionId
        try {
            releaseEffects()
            val builder = DynamicsProcessing.Config.Builder(
                DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                1, true, 10, false, 0, true, 10, true
            )
            dynamicsProcessing = DynamicsProcessing(0, sessionId, builder.build()).apply { enabled = true }
            equalizer = Equalizer(0, sessionId).apply { enabled = true }
            bassBoost = BassBoost(0, sessionId).apply { enabled = true }
            virtualizer = Virtualizer(0, sessionId).apply { enabled = true }
            loudness = LoudnessEnhancer(sessionId).apply { enabled = true }
            reverb = PresetReverb(0, sessionId).apply { enabled = true }
            
            Log.d("KZ_ENGINE", "AudioEngine inicializado correctamente en sesión $sessionId")
        } catch (e: Exception) {
            Log.e("KZ_ENGINE", "Error Init: ${e.message}")
        }
    }

    fun releaseEffects() {
        dynamicsProcessing?.release(); dynamicsProcessing = null
        equalizer?.release(); equalizer = null
        bassBoost?.release(); bassBoost = null
        virtualizer?.release(); virtualizer = null
        loudness?.release(); loudness = null
        reverb?.release(); reverb = null
    }

    fun toggleAll(enabled: Boolean) {
        isMasterEnabled = enabled
        dynamicsProcessing?.enabled = enabled
        equalizer?.enabled = enabled
        bassBoost?.enabled = enabled
        virtualizer?.enabled = enabled
        loudness?.enabled = enabled
        reverb?.enabled = enabled
    }

    fun updateDynamics(bands: List<Double>, bass: Double, limiterGain: Double, virtualStrength: Double) {
        val dp = dynamicsProcessing ?: return
        try {
            val shouldEnable = isMasterEnabled
            
            for (i in 0 until 10) {
                if (i < bands.size) {
                    val presenceBoost = if (i >= 7 && limiterGain > 500) 5.0f else 0.0f
                    dp.getPreEqBandByChannelIndex(0, i).gain = bands[i].toFloat() + presenceBoost - 6.0f
                }
            }
            dp.enabled = shouldEnable
            
            val limiter = dp.getLimiterByChannelIndex(0)
            limiter.isEnabled = shouldEnable
            limiter.threshold = -4.0f
            limiter.ratio = if (limiterGain > 500) 10.0f else 2.5f
            limiter.attackTime = 0.1f
            limiter.releaseTime = 100.0f
            limiter.postGain = (limiterGain / 30.0f).toFloat() * (if (limiterGain > 500) 1.5f else 1.1f)
            
            bassBoost?.apply { enabled = shouldEnable; setStrength((bass * 6.5).toInt().coerceIn(0, 650).toShort()) }
            loudness?.apply { enabled = shouldEnable; setTargetGain(if (limiterGain > 500) 1200 else 400) }
            virtualizer?.apply { enabled = shouldEnable && virtualStrength > 0; setStrength((virtualStrength * 10.0).toInt().coerceIn(0, 1000).toShort()) }
        } catch (e: Exception) { 
            Log.e("KZ_ENGINE", "Error Update: ${e.message}") 
        }
    }
}
