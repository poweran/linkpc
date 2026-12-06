package net.linkpc.client

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build
import androidx.core.app.NotificationCompat

class InstallResultReceiver : BroadcastReceiver() {
    companion object {
        const val UPDATE_CHANNEL_ID = "linkpc_updates"
        const val UPDATE_NOTIFICATION_ID = 2053

        @Volatile
        private var resultListener: ((Int, String?) -> Unit)? = null

        fun setResultListener(listener: ((Int, String?) -> Unit)?) {
            resultListener = listener
        }

        fun cancelUpdateNotification(context: Context) {
            try {
                val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                nm?.cancel(UPDATE_NOTIFICATION_ID)
            } catch (_: Exception) {}
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_MY_PACKAGE_REPLACED) {
            VpnEvents.log("Update", "Приложение успешно обновлено до новой версии")
            reopenOrNotifyApp(context)
            return
        }

        val status = intent.getIntExtra(
            PackageInstaller.EXTRA_STATUS,
            PackageInstaller.STATUS_FAILURE
        )
        val message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)

        when (status) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                val confirmIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                if (confirmIntent != null) {
                    confirmIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    try {
                        context.startActivity(confirmIntent)
                    } catch (e: Exception) {
                        VpnEvents.log(
                            "Update",
                            "Не удалось открыть системное окно установки: ${e.message}",
                            level = "error"
                        )
                    }
                }
            }
            PackageInstaller.STATUS_SUCCESS -> {
                VpnEvents.log("Update", "Приложение успешно обновлено")
                resultListener?.invoke(status, message)
                reopenOrNotifyApp(context)
            }
            PackageInstaller.STATUS_FAILURE_ABORTED -> {
                VpnEvents.log("Update", "Установка обновления отменена", level = "warn")
                resultListener?.invoke(status, message)
            }
            else -> {
                VpnEvents.log(
                    "Update",
                    "Ошибка установки APK (status=$status): ${message ?: "неизвестная ошибка"}",
                    level = "error"
                )
                resultListener?.invoke(status, message)
            }
        }
    }

    private fun reopenOrNotifyApp(context: Context) {
        val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName)
            ?: Intent(context, MainActivity::class.java)
        launchIntent.addFlags(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
        )

        showUpdatedNotification(context, launchIntent)

        try {
            context.startActivity(launchIntent)
        } catch (_: Exception) {
            // Android 10+ may block background Activity launch; notification remains as tap-to-open fallback
        }
    }

    private fun showUpdatedNotification(context: Context, launchIntent: Intent) {
        try {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val channel = NotificationChannel(
                    UPDATE_CHANNEL_ID,
                    "Обновления linkpc",
                    NotificationManager.IMPORTANCE_HIGH
                ).apply {
                    description = "Уведомления о завершении обновления приложения"
                }
                nm.createNotificationChannel(channel)
            }

            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0)
            val contentIntent = PendingIntent.getActivity(
                context,
                UPDATE_NOTIFICATION_ID,
                launchIntent,
                pendingFlags
            )

            val icon = context.applicationInfo.icon
            val smallIcon = if (icon != 0) icon else android.R.drawable.sym_def_app_icon

            val notification = NotificationCompat.Builder(context, UPDATE_CHANNEL_ID)
                .setSmallIcon(smallIcon)
                .setContentTitle("linkpc обновлён")
                .setContentText("Нажмите, чтобы открыть приложение")
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(contentIntent)
                .build()

            nm.notify(UPDATE_NOTIFICATION_ID, notification)
        } catch (_: Exception) {}
    }
}
