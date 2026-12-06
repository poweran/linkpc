package net.linkpc.client

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.os.Build

class InstallResultReceiver : BroadcastReceiver() {
    companion object {
        @Volatile
        private var resultListener: ((Int, String?) -> Unit)? = null

        fun setResultListener(listener: ((Int, String?) -> Unit)?) {
            resultListener = listener
        }
    }

    override fun onReceive(context: Context, intent: Intent) {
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
}
