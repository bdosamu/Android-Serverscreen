package com.serverscreen

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.os.Binder
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.preference.PreferenceManager
import android.util.Log
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetSocketAddress
import java.net.Socket
import java.net.SocketException

/**
 * Foreground Service that maintains a persistent TCP connection to the server daemon
 * via adb reverse (127.0.0.1:54321). Parses binary frames and updates ConsoleView.
 */
class ConsoleService : Service() {

    companion object {
        const val TAG = "ConsoleService"
        const val NOTIFICATION_ID = 1
        const val CHANNEL_ID = "serverscreen_channel"
        const val PORT = 54321
        const val HEARTBEAT_INTERVAL_MS = 10000 // 10 seconds
        const val RECONNECT_BASE_DELAY_MS = 1000
        const val RECONNECT_MAX_DELAY_MS = 30000
    }

    private var socket: Socket? = null
    private var inputStream: DataInputStream? = null
    private var outputStream: DataOutputStream? = null
    private var readerThread: Thread? = null
    private var heartbeatThread: Thread? = null
    private var reconnectThread: Thread? = null
    private var isRunning = false
    private var reconnectDelay = RECONNECT_BASE_DELAY_MS
    private val handler = Handler(Looper.getMainLooper())
    private var consoleView: ConsoleView? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        startForeground(NOTIFICATION_ID, createNotification())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!isRunning) {
            isRunning = true
            startConnectionLoop()
            startHeartbeat()
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder = LocalBinder()

    inner class LocalBinder : Binder() {
        val service: ConsoleService = this@ConsoleService
    }

    override fun onDestroy() {
        isRunning = false
        closeSocket()
        readerThread?.interrupt()
        heartbeatThread?.interrupt()
        reconnectThread?.interrupt()
        handler.removeCallbacksAndMessages(null)
        stopForeground(true)
        super.onDestroy()
    }

    fun setConsoleView(view: ConsoleView) {
        consoleView = view
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "ServerScreen Console",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Persistent connection to server console via ADB"
                setShowBadge(false)
            }
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(channel)
        }
    }

    private fun createNotification(): Notification {
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getActivity(this, 0, intent, flags)

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        return builder
            .setContentTitle(getString(R.string.service_notification_title))
            .setContentText(getString(R.string.service_notification_text))
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }

    private fun startConnectionLoop() {
        reconnectThread = Thread {
            while (isRunning) {
                if (socket == null || socket!!.isClosed || !socket!!.isConnected) {
                    connect()
                }
                Thread.sleep(reconnectDelay.toLong())
            }
        }.apply {
            name = "ConsoleService-Reconnect"
            start()
        }
    }

    private fun connect() {
        closeSocket()
        try {
            socket = Socket()
            // The daemon only sends frames when the console changes, so an
            // idle console would otherwise trigger read timeouts and reconnect
            // loops. Disable the read timeout; heartbeat PING/PONG keeps the
            // adb reverse tunnel alive and EOF/reset detects a dead link.
            socket!!.soTimeout = 0
            socket!!.connect(InetSocketAddress("127.0.0.1", PORT), 5000)
            inputStream = DataInputStream(socket!!.getInputStream())
            outputStream = DataOutputStream(socket!!.getOutputStream())

            Log.i(TAG, "Connected to daemon")
            reconnectDelay = RECONNECT_BASE_DELAY_MS // Reset on success

            // Start reader thread
            readerThread = Thread {
                readLoop()
            }.apply {
                name = "ConsoleService-Reader"
                start()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Connection failed: ${e.message}")
            closeSocket()
            reconnectDelay = minOf(reconnectDelay * 2, RECONNECT_MAX_DELAY_MS)
        }
    }

    private fun closeSocket() {
        try {
            inputStream?.close()
            outputStream?.close()
            socket?.close()
        } catch (e: Exception) {
            // Ignore
        }
        inputStream = null
        outputStream = null
        socket = null
    }

    private fun readLoop() {
        inputStream?.let { dis ->
            try {
                while (isRunning && !Thread.interrupted()) {
                    val frameType = dis.readByte().toInt() and 0xFF
                    when (frameType) {
                        0x01 -> readFullFrame(dis)
                        0x02 -> readDiffFrame(dis)
                        0x03 -> sendPong() // PING
                        0x04 -> { /* PONG - ignore */ }
                        0xFF -> readErrorFrame(dis)
                        else -> {
                            Log.w(TAG, "Unknown frame type: 0x${frameType.toString(16)}")
                            // Try to resync by reading rest of stream? For now, break.
                            throw SocketException("Unknown frame type")
                        }
                    }
                }
            } catch (e: Exception) {
                if (isRunning) {
                    Log.w(TAG, "Read error: ${e.javaClass.simpleName}: ${e.message}", e)
                    handler.post { closeSocket() } // Trigger reconnect
                }
            }
        }
    }

    /**
     * Protocol integers are little-endian, but DataInputStream's
     * readUnsignedShort() is big-endian. Read 16-bit values explicitly.
     */
    private fun readU16LE(dis: DataInputStream): Int {
        val lo = dis.readUnsignedByte()
        val hi = dis.readUnsignedByte()
        return lo or (hi shl 8)
    }

    private fun readFullFrame(dis: DataInputStream) {
        val rows = readU16LE(dis)
        val cols = readU16LE(dis)
        val cursorRow = readU16LE(dis)
        val cursorCol = readU16LE(dis)
        val cellCount = rows * cols
        val data = ByteArray(cellCount * 4)
        dis.readFully(data)

        handler.post {
            consoleView?.setFullFrame(rows, cols, cursorRow, cursorCol, data)
        }
    }

    private fun readDiffFrame(dis: DataInputStream) {
        val count = readU16LE(dis)
        val diffData = ByteArray(count * 8)
        dis.readFully(diffData)
        val cursorRow = readU16LE(dis)
        val cursorCol = readU16LE(dis)

        handler.post {
            consoleView?.applyDiff(count, diffData, cursorRow, cursorCol)
        }
    }

    private fun readErrorFrame(dis: DataInputStream) {
        val len = readU16LE(dis)
        val msgBytes = ByteArray(len)
        dis.readFully(msgBytes)
        val msg = String(msgBytes, java.nio.charset.StandardCharsets.UTF_8)
        Log.e(TAG, "Daemon error: $msg")
    }

    private fun sendPong() {
        try {
            outputStream?.apply {
                writeByte(0x04) // PONG
                flush()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to send PONG: ${e.message}")
        }
    }

    private fun startHeartbeat() {
        heartbeatThread = Thread {
            while (isRunning) {
                Thread.sleep(HEARTBEAT_INTERVAL_MS.toLong())
                if (isRunning) {
                    sendPing()
                }
            }
        }.apply {
            name = "ConsoleService-Heartbeat"
            start()
        }
    }

    private fun sendPing() {
        try {
            outputStream?.apply {
                writeByte(0x03) // PING
                flush()
            }
        } catch (e: Exception) {
            Log.w(TAG, "Failed to send PING: ${e.message}")
            handler.post { closeSocket() }
        }
    }
}