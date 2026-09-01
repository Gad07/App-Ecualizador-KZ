package com.antigravity.kz_sonic_pro

import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.work.*
import java.util.concurrent.TimeUnit

/**
 * WatchdogWorker — Proceso de WorkManager que verifica si AudioService está vivo
 * y lo resucita si fue matado por el sistema operativo.
 *
 * WorkManager corre en un PROCESO SEPARADO del app process principal.
 * Esto significa que SOBREVIVE cuando Android mata el proceso de la app.
 * Es la última línea de defensa contra OEMs agresivos como Infinix/Transsion.
 *
 * Programado para correr cada 15 minutos (mínimo garantizado por WorkManager).
 */
class WatchdogWorker(appContext: Context, params: WorkerParameters) :
    CoroutineWorker(appContext, params) {

    companion object {
        private const val TAG = "KZ_WATCHDOG"
        private const val WORK_TAG = "kz_sonic_watchdog"

        /**
         * Programa el watchdog para ejecutarse periódicamente.
         * Llamar desde MainActivity.onCreate() y desde AudioService.onCreate().
         */
        fun schedule(context: Context) {
            val constraints = Constraints.Builder()
                .setRequiresBatteryNotLow(false) // Correr incluso con batería baja
                .setRequiresCharging(false)       // Correr con o sin carga
                .build()

            val workRequest = PeriodicWorkRequestBuilder<WatchdogWorker>(
                15, TimeUnit.MINUTES, // Mínimo de WorkManager — no se puede bajar
                5, TimeUnit.MINUTES   // Flex window
            )
                .setConstraints(constraints)
                .addTag(WORK_TAG)
                .setBackoffCriteria(BackoffPolicy.LINEAR, 1, TimeUnit.MINUTES)
                .build()

            WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                WORK_TAG,
                ExistingPeriodicWorkPolicy.UPDATE, // No duplicar si ya está programado
                workRequest
            )
            Log.d(TAG, "Watchdog periódico programado (cada ~15 minutos)")
        }

        /**
         * Dispara una ejecución INMEDIATA del watchdog (one-shot urgente).
         * Usar cuando el servicio detecta que algo está mal.
         */
        fun scheduleOneShot(context: Context, delaySeconds: Long = 5) {
            val workRequest = OneTimeWorkRequestBuilder<WatchdogWorker>()
                .setInitialDelay(delaySeconds, TimeUnit.SECONDS)
                .addTag("${WORK_TAG}_oneshot")
                .build()

            WorkManager.getInstance(context).enqueue(workRequest)
            Log.d(TAG, "Watchdog one-shot programado (delay=${delaySeconds}s)")
        }

        /** Cancela todos los watchdogs programados */
        fun cancel(context: Context) {
            WorkManager.getInstance(context).cancelAllWorkByTag(WORK_TAG)
            WorkManager.getInstance(context).cancelAllWorkByTag("${WORK_TAG}_oneshot")
        }
    }

    override suspend fun doWork(): Result {
        return try {
            val isServiceRunning = isAudioServiceRunning()
            Log.d(TAG, "Watchdog ejecutado. AudioService corriendo: $isServiceRunning")

            if (!isServiceRunning) {
                Log.w(TAG, "AudioService NO está corriendo. Resucitando...")
                restartAudioService()
                Log.d(TAG, "Orden de resurrección enviada")
            } else {
                Log.d(TAG, "AudioService OK — no se requiere acción")
            }

            Result.success()
        } catch (e: Exception) {
            Log.e(TAG, "Error en WatchdogWorker: ${e.message}")
            Result.retry()
        }
    }

    private fun isAudioServiceRunning(): Boolean {
        return try {
            val manager = applicationContext.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
            @Suppress("DEPRECATION")
            val runningServices = manager.getRunningServices(Int.MAX_VALUE)
            runningServices.any { service ->
                service.service.className == AudioService::class.java.name
            }
        } catch (e: Exception) {
            Log.w(TAG, "No se pudo verificar el estado del servicio: ${e.message}")
            // En caso de duda, asumir que no está corriendo y reiniciar
            false
        }
    }

    private fun restartAudioService() {
        try {
            val intent = Intent(applicationContext, AudioService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                applicationContext.startForegroundService(intent)
            } else {
                applicationContext.startService(intent)
            }
        } catch (e: Exception) {
            Log.e(TAG, "No se pudo reiniciar AudioService: ${e.message}")
        }
    }
}
