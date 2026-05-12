package com.antigravity.kz_sonic_pro

import android.app.*
import android.content.Intent
import android.os.IBinder
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.media.app.NotificationCompat as MediaNotificationCompat
import android.media.audiofx.AudioEffect
import android.util.Log

import android.content.pm.ServiceInfo

class AudioService : Service() {
    companion object {
        const val CHANNEL_ID = "KZ_SONIC_SERVICE"
        const val NOTIFICATION_ID = 101
        const val ACTION_TOGGLE = "com.antigravity.kz_sonic_pro.TOGGLE"
        var isRunning = true // Iniciamos activo por defecto
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_TOGGLE) {
            isRunning = !isRunning
            AudioEngine.toggleAll(isRunning)
            
            val broadcastIntent = Intent("com.antigravity.kz_sonic_pro.UPDATE_STATE")
            broadcastIntent.putExtra("enabled", isRunning)
            sendBroadcast(broadcastIntent)
        }

        // Para Android 14+ es OBLIGATORIO pasar el tipo de servicio aquí también
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIFICATION_ID, buildNotification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        } else {
            startForeground(NOTIFICATION_ID, buildNotification())
        }
        return START_STICKY
    }

    private fun buildNotification(): Notification {
        val toggleIntent = Intent(this, AudioService::class.java).apply {
            action = ACTION_TOGGLE
        }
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
                NotificationManager.IMPORTANCE_HIGH // Subimos a HIGH para que sea visible
            ).apply {
                description = "Controles del motor de audio KZ Sonic Pro"
                setShowBadge(false)
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }
}
