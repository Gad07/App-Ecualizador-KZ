package com.antigravity.kz_sonic_pro

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log

/**
 * BootReceiver — Inicia AudioService en todos los escenarios de arranque:
 *   - Encendido normal (BOOT_COMPLETED)
 *   - Quickboot Huawei/HTC (QUICKBOOT_POWERON)
 *   - Reinicio sin apagar (REBOOT)
 *   - Tras actualización de la app (MY_PACKAGE_REPLACED)
 *   - Tras actualización del paquete (PACKAGE_REPLACED)
 *
 * También programa el WatchdogWorker para mantener el servicio vivo en OEMs
 * que matan procesos agresivamente (Infinix, MIUI, Samsung One UI, etc.)
 */
class BootReceiver : BroadcastReceiver() {

    companion object {
        private const val TAG = "KZ_BOOT"
    }

    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action ?: return
        Log.d(TAG, "BootReceiver disparado por: $action")

        val shouldStart = when (action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_REBOOT,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            "com.htc.intent.action.QUICKBOOT_POWERON" -> true
            else -> false
        }

        if (!shouldStart) return

        Log.d(TAG, "Iniciando AudioService tras: $action")
        startAudioService(context)

        // Programar watchdog periódico como seguro adicional
        try {
            WatchdogWorker.schedule(context)
            Log.d(TAG, "WatchdogWorker programado desde BootReceiver")
        } catch (e: Exception) {
            Log.e(TAG, "Error programando watchdog: ${e.message}")
        }
    }

    private fun startAudioService(context: Context) {
        try {
            val serviceIntent = Intent(context, AudioService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(serviceIntent)
            } else {
                context.startService(serviceIntent)
            }
            Log.d(TAG, "AudioService iniciado exitosamente")
        } catch (e: Exception) {
            Log.e(TAG, "Error iniciando AudioService: ${e.message}")
        }
    }
}
