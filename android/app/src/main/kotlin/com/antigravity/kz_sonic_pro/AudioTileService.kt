package com.antigravity.kz_sonic_pro

import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.util.Log

class AudioTileService : TileService() {

    override fun onStartListening() {
        super.onStartListening()
        updateTileState()
    }

    override fun onClick() {
        super.onClick()
        
        // Toggle the engine state
        val isCurrentlyEnabled = AudioEngine.isMasterEnabled
        val newState = !isCurrentlyEnabled
        
        AudioEngine.toggleAll(newState)
        AudioService.isRunning = newState
        
        // Broadcast the update to the app
        val broadcastIntent = Intent("com.antigravity.kz_sonic_pro.UPDATE_STATE")
        broadcastIntent.putExtra("enabled", newState)
        sendBroadcast(broadcastIntent)
        
        updateTileState()
    }

    private fun updateTileState() {
        val tile = qsTile
        if (tile != null) {
            if (AudioEngine.isMasterEnabled) {
                tile.state = Tile.STATE_ACTIVE
                tile.label = "KZ Sonic (On)"
            } else {
                tile.state = Tile.STATE_INACTIVE
                tile.label = "KZ Sonic (Off)"
            }
            tile.updateTile()
        }
    }
}
