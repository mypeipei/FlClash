package com.follow.clash.plugins

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.provider.Settings
import androidx.core.content.ContextCompat.getSystemService
import androidx.core.content.pm.ShortcutInfoCompat
import androidx.core.content.pm.ShortcutManagerCompat
import androidx.core.graphics.drawable.IconCompat
import androidx.core.net.toUri
import com.follow.clash.R
import com.follow.clash.common.Components
import com.follow.clash.common.QuickAction
import com.follow.clash.common.quickIntent
import com.follow.clash.common.shortcutId
import io.flutter.embedding.engine.plugins.FlutterPlugin
import java.io.File
import java.io.IOException

internal fun parseShortcutLabels(arguments: Any?): Map<QuickAction, String>? {
    val map = arguments as? Map<*, *> ?: return null
    return QuickAction.entries.associateWith { action ->
        map[action.shortcutId] as? String ?: return null
    }
}

internal class AppSystemActions(
    private val application: Context,
    private val currentActivity: () -> Activity?,
) {
    var bootRestoreEnabled: Boolean
        get() = application.packageManager.getComponentEnabledSetting(Components.bootRestoreReceiver) ==
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED
        set(enabled) = application.packageManager.setComponentEnabledSetting(
            Components.bootRestoreReceiver,
            if (enabled) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            },
            PackageManager.DONT_KILL_APP,
        )

    fun openAppSettings(): Boolean {
        val activity = currentActivity() ?: return false
        return try {
            val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = "package:${application.packageName}".toUri()
            }
            activity.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun extractAsset(flutterAssets: FlutterPlugin.FlutterAssets, asset: String, path: String) {
        val partial = File("$path.part")
        val key = flutterAssets.getAssetFilePathByName(asset)
        application.assets.open(key).use { input ->
            partial.outputStream().use { output -> input.copyTo(output, 1 shl 16) }
        }
        if (!partial.renameTo(File(path))) {
            throw IOException("Unable to move $asset to $path")
        }
    }

    fun initShortcuts(labels: Map<QuickAction, String>) {
        val shortcuts = SHORTCUT_ORDER.mapIndexed { rank, action ->
            with(ShortcutInfoCompat.Builder(application, action.shortcutId)) {
                setShortLabel(labels.getValue(action))
                setIcon(IconCompat.createWithResource(application, action.shortcutIcon))
                setIntent(action.quickIntent)
                setRank(rank)
                build()
            }
        }
        ShortcutManagerCompat.setDynamicShortcuts(application, shortcuts)
    }

    @Suppress("DEPRECATION")
    fun updateExcludeFromRecents(value: Boolean?) {
        val taskId = currentActivity()?.taskId ?: return
        val am = getSystemService(application, ActivityManager::class.java)
        val task = am?.appTasks?.firstOrNull {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                it.taskInfo?.taskId == taskId
            } else {
                it.taskInfo?.id == taskId
            }
        }
        task?.setExcludeFromRecents(value ?: false)
    }

    // Plain circles, not adaptive icons: an adaptive shortcut icon takes the
    // launcher's own mask, which is a square on many devices.
    private val QuickAction.shortcutIcon: Int
        get() = when (this) {
            QuickAction.START -> R.drawable.ic_shortcut_start
            QuickAction.STOP -> R.drawable.ic_shortcut_stop
            QuickAction.TOGGLE -> R.drawable.ic_shortcut_toggle
        }

    private companion object {
        val SHORTCUT_ORDER = listOf(QuickAction.START, QuickAction.STOP, QuickAction.TOGGLE)
    }
}
