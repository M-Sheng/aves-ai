package deckers.thibault.aves

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationChannelCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import deckers.thibault.aves.channel.calls.Wd14TaggerHandler
import deckers.thibault.aves.utils.FlutterUtils
import deckers.thibault.aves.utils.LogUtils
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Runs AI image classification in a headless Flutter engine owned by a
 * WorkManager foreground worker. The activity's Flutter engine can be paused
 * or even destroyed without interrupting the native ONNX loop.
 */
class AiTaggingWorker(
    context: Context,
    parameters: WorkerParameters,
) : CoroutineWorker(context, parameters) {
    companion object {
        private val LOG_TAG = LogUtils.createTag<AiTaggingWorker>()
        private const val WORK_NAME = "ai_tagging_work"
        private const val NOTIFICATION_CHANNEL = "ai_tagging_background"
        private const val NOTIFICATION_ID = 0x414A
        private const val BACKGROUND_CHANNEL = "deckers.thibault/aves/ai_tagging_service_background"

        const val SHARED_PREFERENCES_KEY = "ai_tagging_worker"
        const val PREF_CALLBACK_HANDLE_KEY = "callback_handle"
        const val KEY_JOB_PATH = "job_path"
        const val KEY_STATUS_PATH = "status_path"
        const val KEY_JOB_ID = "job_id"

        @Volatile
        private var activeWorker: AiTaggingWorker? = null

        private val pendingCancel = AtomicBoolean(false)

        fun callbackHandle(context: Context): Long = context
            .getSharedPreferences(SHARED_PREFERENCES_KEY, Context.MODE_PRIVATE)
            .getLong(PREF_CALLBACK_HANDLE_KEY, 0L)

        fun start(context: Context, jobPath: String, statusPath: String, jobId: String) {
            pendingCancel.set(false)
            val request = OneTimeWorkRequestBuilder<AiTaggingWorker>()
                .addTag("ai-job:$jobId")
                .setInputData(
                    workDataOf(
                        KEY_JOB_PATH to jobPath,
                        KEY_STATUS_PATH to statusPath,
                        KEY_JOB_ID to jobId,
                    ),
                )
                .build()
            WorkManager.getInstance(context).enqueueUniqueWork(
                WORK_NAME,
                ExistingWorkPolicy.REPLACE,
                request,
            )
        }

        // A replacement job uses the same unique work name but a different tag.
        fun queryState(context: Context, jobId: String, result: MethodChannel.Result) {
            try {
                val query = WorkManager.getInstance(context).getWorkInfosByTag("ai-job:$jobId")
                query.addListener({
                    try {
                        result.success(query.get().firstOrNull()?.state?.name ?: "MISSING")
                    } catch (e: Exception) {
                        result.error("work-query", e.message, null)
                    }
                }, androidx.core.content.ContextCompat.getMainExecutor(context))
            } catch (e: Exception) {
                result.error("work-query", e.message, null)
            }
        }

        fun cancel(context: Context) {
            pendingCancel.set(true)
            val worker = activeWorker
            if (worker != null) {
                worker.requestStop()
            } else {
                WorkManager.getInstance(context).cancelUniqueWork(WORK_NAME)
            }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val defaultScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val initialized = CompletableDeferred<Unit>()
    private val finished = CompletableDeferred<Map<String, Any?>>()
    private val stopSent = AtomicBoolean(false)

    private var environmentEngine: FlutterEngine? = null
    private var backgroundChannel: MethodChannel? = null
    private var taggerHandler: Wd14TaggerHandler? = null
    private var startArgs: Map<String, Any?>? = null
    private var statusPath: String = ""
    private var jobId: String = ""
    private var wakeLock: PowerManager.WakeLock? = null

    override suspend fun doWork(): Result {
        activeWorker = this
        acquireWakeLock()
        statusPath = inputData.getString(KEY_STATUS_PATH).orEmpty()
        jobId = inputData.getString(KEY_JOB_ID).orEmpty()
        val jobPath = inputData.getString(KEY_JOB_PATH).orEmpty()

        return try {
            createNotificationChannel()
            setForeground(createForegroundInfo("正在准备手机本地模型…"))
            writeNativeStatus("starting", "正在启动后台识别任务…")

            if (pendingCancel.get()) {
                writeNativeStatus("cancelled", "已停止")
                return Result.success()
            }
            if (jobPath.isEmpty() || statusPath.isEmpty()) {
                throw IllegalArgumentException("后台分类任务缺少文件路径")
            }
            if (callbackHandle(applicationContext) == 0L) {
                throw IllegalStateException("后台分类入口尚未注册，请重新打开 AI 打标签页面")
            }

            FlutterUtils.initFlutterEngine(
                applicationContext,
                SHARED_PREFERENCES_KEY,
                PREF_CALLBACK_HANDLE_KEY,
            ) {
                environmentEngine = it
            }
            if (environmentEngine == null) {
                throw IllegalStateException("无法启动后台 Flutter 引擎")
            }

            startArgs = mapOf(
                "jobPath" to jobPath,
                "statusPath" to statusPath,
                "jobId" to jobId,
            )
            initChannels()

            try {
                withTimeout(20_000L) { initialized.await() }
            } catch (e: TimeoutCancellationException) {
                throw IllegalStateException("后台 Flutter 引擎启动超时", e)
            }
            if (pendingCancel.get()) {
                requestStop()
            }

            val result = try {
                withTimeout(24L * 60L * 60L * 1000L) { finished.await() }
            } catch (e: TimeoutCancellationException) {
                throw IllegalStateException("后台分类任务超时", e)
            }
            if (result["ok"] == true) {
                Result.success()
            } else {
                Result.failure(workDataOf("error" to (result["error"]?.toString() ?: "后台分类失败")))
            }
        } catch (e: CancellationException) {
            requestStop()
            withContext(NonCancellable) {
                withTimeoutOrNull(3000L) { initialized.await() }
                withTimeoutOrNull(3000L) { finished.await() }
                if (!finished.isCompleted) {
                    writeNativeStatus("cancelled", "已停止")
                }
            }
            throw e
        } catch (t: Throwable) {
            Log.e(LOG_TAG, "AI tagging worker failed", t)
            writeNativeStatus("failed", t.message ?: t.javaClass.simpleName)
            Result.failure(workDataOf("error" to (t.message ?: t.javaClass.simpleName)))
        } finally {
            if (activeWorker === this) activeWorker = null
            disposeEngine()
            releaseWakeLock()
        }
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val powerManager = applicationContext
            .getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
        wakeLock = powerManager.newWakeLock(
            PowerManager.PARTIAL_WAKE_LOCK,
            "${applicationContext.packageName}:ai-tagging-worker",
        ).apply {
            setReferenceCounted(false)
            acquire(6L * 60L * 60L * 1000L)
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (t: Throwable) {
            Log.w(LOG_TAG, "failed to release wake lock", t)
        }
        wakeLock = null
    }

    private fun initChannels() {
        val engine = environmentEngine ?: throw IllegalStateException("Flutter 引擎未初始化")
        val messenger = engine.dartExecutor
        val handler = Wd14TaggerHandler(applicationContext)
        taggerHandler = handler
        MethodChannel(messenger, Wd14TaggerHandler.CHANNEL).setMethodCallHandler(handler)

        backgroundChannel = MethodChannel(messenger, BACKGROUND_CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "initialized" -> {
                        initialized.complete(Unit)
                        result.success(null)
                        val args = startArgs
                        if (args != null) {
                            mainHandler.post {
                                backgroundChannel?.invokeMethod("start", args)
                            }
                        }
                    }
                    "updateNotification" -> {
                        val message = call.argument<String>("message")
                        result.success(null)
                        if (!message.isNullOrBlank() && !isStopped) {
                            defaultScope.launch {
                                try {
                                    setForeground(createForegroundInfo(message))
                                } catch (t: Throwable) {
                                    Log.w(LOG_TAG, "failed to update foreground notification", t)
                                }
                            }
                        }
                    }
                    "finished" -> {
                        val raw = call.arguments
                        val map = if (raw is Map<*, *>) {
                            raw.entries.associate { it.key.toString() to it.value }
                        } else {
                            emptyMap()
                        }
                        finished.complete(map)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun requestStop() {
        if (!stopSent.compareAndSet(false, true)) return
        mainHandler.post {
            try {
                backgroundChannel?.invokeMethod("stop", null)
            } catch (t: Throwable) {
                Log.w(LOG_TAG, "failed to notify Dart background task", t)
            }
            try {
                taggerHandler?.cancelCurrentBatch()
            } catch (t: Throwable) {
                Log.w(LOG_TAG, "failed to cancel native inference", t)
            }
        }
    }

    private fun disposeEngine() {
        val handler = taggerHandler
        taggerHandler = null
        try {
            handler?.dispose()
        } catch (t: Throwable) {
            Log.w(LOG_TAG, "failed to dispose tagger handler", t)
        }
        backgroundChannel = null
        val engine = environmentEngine
        environmentEngine = null
        if (engine != null) {
            mainHandler.post {
                try {
                    engine.destroy()
                } catch (t: Throwable) {
                    Log.w(LOG_TAG, "failed to destroy background engine", t)
                }
            }
        }
    }

    private fun createNotificationChannel() {
        val channel = NotificationChannelCompat.Builder(
            NOTIFICATION_CHANNEL,
            NotificationManagerCompat.IMPORTANCE_LOW,
        )
            .setName("AI 后台人物分类")
            .setDescription("切到其他应用或锁屏时继续识别人物标签")
            .setShowBadge(false)
            .build()
        NotificationManagerCompat.from(applicationContext).createNotificationChannel(channel)
    }

    private fun createForegroundInfo(message: String): ForegroundInfo {
        val openFlags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val openIntent = PendingIntent.getActivity(
            applicationContext,
            0,
            Intent(applicationContext, MainActivity::class.java),
            openFlags,
        )
        val stopAction = NotificationCompat.Action.Builder(
            R.drawable.ic_outline_stop_24,
            "停止",
            WorkManager.getInstance(applicationContext).createCancelPendingIntent(id),
        ).build()
        val notification = NotificationCompat.Builder(applicationContext, NOTIFICATION_CHANNEL)
            .setContentTitle("Aves AI 正在后台打标签")
            .setContentText(message)
            .setSubText("切到其他应用也会继续")
            .setSmallIcon(R.drawable.ic_notification)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setContentIntent(openIntent)
            .addAction(stopAction)
            .build()
        return when {
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM -> ForegroundInfo(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING,
            )
            Build.VERSION.SDK_INT == Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> ForegroundInfo(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC,
            )
            else -> ForegroundInfo(NOTIFICATION_ID, notification)
        }
    }

    private fun writeNativeStatus(state: String, message: String?) {
        if (statusPath.isEmpty()) return
        try {
            val json = JSONObject()
                .put("jobId", jobId)
                .put("state", state)
                .put("done", 0)
                .put("total", 0)
                .put("tagged", 0)
                .put("empty", 0)
                .put("failed", 0)
                .put("message", message ?: "")
                .put("stats", "")
                .put("updatedAt", System.currentTimeMillis())
            val target = File(statusPath)
            target.parentFile?.mkdirs()
            val tmp = File("$statusPath.tmp")
            tmp.writeText(json.toString(), Charsets.UTF_8)
            if (target.exists()) target.delete()
            tmp.renameTo(target)
        } catch (t: Throwable) {
            Log.w(LOG_TAG, "failed to write native worker status", t)
        }
    }
}
