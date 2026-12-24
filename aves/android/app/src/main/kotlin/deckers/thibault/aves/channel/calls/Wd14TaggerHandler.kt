package deckers.thibault.aves.channel.calls

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Base64
import androidx.core.net.toUri
import deckers.thibault.aves.AiTaggingWorker
import deckers.thibault.aves.channel.streams.darttoplatform.ByteSink
import deckers.thibault.aves.decoding.ThumbnailFetcher
import deckers.thibault.aves.TaggingForegroundService
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile
import java.nio.FloatBuffer
import java.util.concurrent.CancellationException
import java.util.concurrent.Callable
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt
import org.json.JSONObject

/**
 * WD14 image tagger running on the phone.
 *
 * The 111 MB model and its 320 KB label table are downloaded once from a pinned
 * public model revision into app-private storage. After that, thumbnails are
 * decoded and scored locally; no image bytes are uploaded.
 *
 * WD ConvNeXt v3 QUInt8 is evaluated at 256x256: white-pad to a square,
 * resize to 256x256, RGB -> BGR, keep values in 0..255, and feed an NHWC
 * float tensor. The smaller input is about 9x faster than the old ViT model.
 *
 * Channel: `deckers.thibault/aves/wd14`
 *
 *   dir()                           -> String
 *   status()                        -> {installed, loaded, dir}
 *   load()                          -> {ok, dir, tags}
 *   infer({image, threshold, char}) -> {ok, characters, tags, ratings, ms}
 *   inferEntry({uri, mimeType...})  -> {ok, characters, tags, ratings, ms, fetchMs}
 *   inferBatch({entries: [...]})    -> {ok, cancelled, results: [...]}
 *   cancel()                        -> {ok}
 *   unload()                        -> {ok}
 */
class Wd14TaggerHandler(private val context: Context) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "deckers.thibault/aves/wd14"

        private const val TAG = "Wd14TaggerHandler"
        private const val INPUT_SIZE = 256
        private const val MODEL_FILE = "wd_convnext_v3_q8_256_th18_20.onnx"
        private const val TAGS_FILE = "wd_convnext_v3_tags_th18_20.csv"
        private const val CATEGORY_CHARACTER = 4
        private const val CATEGORY_RATING = 9
        private const val MODEL_BYTES = 111140554L
        private const val MATCH_THRESHOLD = 0.50
        private const val DECISION_MARGIN = 0.03
        private const val CHAR_SIMILARITY_WEIGHT = 0.45
        private const val CHAR_CONFIDENCE_SCALE = 127.5
    }

    private data class EntryRequest(
        val uriText: String,
        val mimeType: String,
        val pageId: Int?,
        val dateModifiedMillis: Long,
        val rotationDegrees: Int,
        val isFlipped: Boolean,
        val targetPixels: Int,
        val threshold: Float,
        val characterThreshold: Float,
    )

    private data class FetchedThumbnail(
        val bitmap: Bitmap?,
        val ownsBitmap: Boolean,
        val fetchMs: Int,
        val error: String?,
    )

    private data class LearnedPrototype(
        val label: String,
        var positive: ByteArray? = null,
        var positiveCount: Int = 0,
        var positiveFullNorm: Double = 0.0,
        var positiveCharNorm: Double = 0.0,
        var negative: ByteArray? = null,
        var negativeCount: Int = 0,
        var negativeFullNorm: Double = 0.0,
        var negativeCharNorm: Double = 0.0,
    )

    private data class LearnedMatch(
        val positive: List<String>,
        val negative: List<String>,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()
    private val decodeExecutor = Executors.newSingleThreadExecutor()
    private val generation = AtomicLong(0)
    private val learningLock = Any()
    @Volatile
    private var learnedPrototypes: Map<String, LearnedPrototype>? = null

    private var environment: OrtEnvironment? = null
    @Volatile
    private var session: OrtSession? = null
    private var inputName: String? = null
    private var tagNames: List<String> = emptyList()
    private var characterIndices = IntArray(0)
    private var ratingIndices = IntArray(0)
    private var generalIndices = IntArray(0)
    private val pixelBuffer = IntArray(INPUT_SIZE * INPUT_SIZE)
    private val tensorBuffer = FloatArray(INPUT_SIZE * INPUT_SIZE * 3)
    private var scoreBuffer = FloatArray(0)
    private val squareBitmap = Bitmap.createBitmap(INPUT_SIZE, INPUT_SIZE, Bitmap.Config.ARGB_8888)
    private val squareCanvas = Canvas(squareBitmap)
    private val bitmapPaint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val destinationRect = RectF()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "dir" -> result.success(modelDir().absolutePath)
            "status" -> result.success(status())
            "cancel" -> {
                // Handled on the main thread so it takes effect even while the
                // inference executor is busy with the current image.
                cancelCurrentBatch()
                result.success(mapOf("ok" to true))
            }
            "load" -> run(result) { load() }
            "unload" -> run(result) {
                unload()
                mapOf<String, Any>("ok" to true)
            }
            "beginBackground" -> {
                try {
                    TaggingForegroundService.start(context)
                    // Do not claim the service is running until its
                    // onStartCommand has actually called startForeground.
                    mainHandler.postDelayed({
                        val error = TaggingForegroundService.lastError
                        if (TaggingForegroundService.isRunning && error == null) {
                            result.success(mapOf("ok" to true))
                        } else {
                            result.success(
                                mapOf(
                                    "ok" to false,
                                    "error" to (error ?: "后台服务未在限定时间内启动"),
                                ),
                            )
                        }
                    }, 350L)
                } catch (t: Throwable) {
                    Log.w(TAG, "failed to start tagging foreground service", t)
                    result.success(
                        mapOf(
                            "ok" to false,
                            "error" to (t.message ?: t.javaClass.simpleName),
                        ),
                    )
                }
            }
            "endBackground" -> {
                TaggingForegroundService.stop(context)
                result.success(mapOf("ok" to true))
            }
            "registerBackgroundCallback" -> {
                val callbackHandle = call.argument<Number>("callbackHandle")?.toLong()
                if (callbackHandle == null || callbackHandle == 0L) {
                    result.success(mapOf("ok" to false, "error" to "缺少后台回调入口"))
                } else {
                    context
                        .getSharedPreferences(AiTaggingWorker.SHARED_PREFERENCES_KEY, Context.MODE_PRIVATE)
                        .edit()
                        .putLong(AiTaggingWorker.PREF_CALLBACK_HANDLE_KEY, callbackHandle)
                        .apply()
                    result.success(mapOf("ok" to true))
                }
            }
            "startBackgroundTagging" -> {
                val jobPath = call.argument<String>("jobPath")
                val statusPath = call.argument<String>("statusPath")
                val jobId = call.argument<String>("jobId")
                if (jobPath.isNullOrBlank() || statusPath.isNullOrBlank() || jobId.isNullOrBlank()) {
                    result.success(mapOf("ok" to false, "error" to "缺少后台任务参数"))
                } else if (AiTaggingWorker.callbackHandle(context) == 0L) {
                    result.success(mapOf("ok" to false, "error" to "后台任务入口尚未注册"))
                } else {
                    try {
                        AiTaggingWorker.start(context, jobPath, statusPath, jobId)
                        result.success(mapOf("ok" to true))
                    } catch (t: Throwable) {
                        Log.w(TAG, "failed to enqueue AI tagging worker", t)
                        result.success(
                            mapOf(
                                "ok" to false,
                                "error" to (t.message ?: t.javaClass.simpleName),
                            ),
                        )
                    }
                }
            }
            "cancelBackgroundTagging" -> {
                try {
                    AiTaggingWorker.cancel(context)
                    result.success(mapOf("ok" to true))
                } catch (t: Throwable) {
                    Log.w(TAG, "failed to cancel AI tagging worker", t)
                    result.success(
                        mapOf(
                            "ok" to false,
                            "error" to (t.message ?: t.javaClass.simpleName),
                        ),
                    )
                }
            }
            "learnExample" -> run(result) { learnExample(call) }
            "learningStatus" -> run(result) { learningStatus() }
            "clearLearning" -> run(result) { clearLearning() }
            "infer" -> {
                val image = call.argument<ByteArray>("image")
                val threshold = call.argument<Double>("threshold") ?: 0.35
                val characterThreshold = call.argument<Double>("characterThreshold") ?: 0.5
                run(result) {
                    if (image == null || image.isEmpty()) {
                        mapOf("ok" to false, "error" to "图片为空")
                    } else {
                        infer(image, threshold.toFloat(), characterThreshold.toFloat())
                    }
                }
            }
            "inferEntry" -> run(result) { inferEntry(call) }
            "inferBatch" -> run(result) { inferBatch(call) }
            else -> result.notImplemented()
        }
    }

    private fun run(result: MethodChannel.Result, block: () -> Map<String, Any>) {
        executor.execute {
            val payload = try {
                block()
            } catch (t: Throwable) {
                Log.w(TAG, "call failed", t)
                mapOf<String, Any>("ok" to false, "error" to (t.message ?: t.javaClass.simpleName))
            }
            mainHandler.post { result.success(payload) }
        }
    }

    private fun modelDir(): File {
        val dir = File(context.filesDir, "wd14")
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    private fun status(): Map<String, Any> {
        val dir = modelDir()
        return mapOf(
            "installed" to (File(dir, MODEL_FILE).exists() && File(dir, TAGS_FILE).exists()),
            "loaded" to (session != null),
            "dir" to dir.absolutePath,
            "model" to MODEL_FILE,
            "tags" to TAGS_FILE,
        )
    }

    private fun load(): Map<String, Any> {
        val dir = modelDir()
        val modelFile = File(dir, MODEL_FILE)
        val tagsFile = File(dir, TAGS_FILE)
        if (!modelFile.exists()) {
            return mapOf("ok" to false, "error" to "缺少 $MODEL_FILE，请先下载手机端模型。")
        }
        if (!tagsFile.exists()) {
            return mapOf("ok" to false, "error" to "缺少 $TAGS_FILE，请先下载手机端模型。")
        }

        unload()
        if (!prepareModelFile(modelFile)) {
            return mapOf(
                "ok" to false,
                "error" to "模型文件不匹配，请删除后重新下载手机端模型。",
            )
        }

        val names = ArrayList<String>()
        val categories = ArrayList<Int>()
        tagsFile.bufferedReader(Charsets.UTF_8).useLines { lines ->
            val iterator = lines.iterator()
            if (!iterator.hasNext()) throw IllegalArgumentException("$TAGS_FILE 是空的")
            iterator.next() // header
            while (iterator.hasNext()) {
                val fields = parseCsvLine(iterator.next())
                if (fields.size < 3) continue
                names.add(fields[1])
                categories.add(fields[2].toIntOrNull() ?: 0)
            }
        }
        if (names.isEmpty()) {
            return mapOf("ok" to false, "error" to "$TAGS_FILE 没有标签。")
        }

        val ortEnvironment = OrtEnvironment.getEnvironment()
        // Four workers keep nearly the same throughput as eight on big.LITTLE
        // phones while avoiding all-core saturation and sustained heat. Turning
        // off ORT spinning also stops idle worker threads from busy-waiting
        // between images and while thumbnails are being decoded.
        val threads = max(1, min(4, Runtime.getRuntime().availableProcessors()))
        val options = OrtSession.SessionOptions().apply {
            addConfigEntry("session.intra_op.allow_spinning", "0")
            addConfigEntry("session.inter_op.allow_spinning", "0")
            setIntraOpNumThreads(threads)
            setInterOpNumThreads(1)
            setExecutionMode(OrtSession.SessionOptions.ExecutionMode.SEQUENTIAL)
            setMemoryPatternOptimization(true)
            setCPUArenaAllocator(true)
            setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
        }
        val loadedSession = try {
            ortEnvironment.createSession(modelFile.absolutePath, options)
        } finally {
            options.close()
        }
        val backend = "CPU×${threads}线程（节能）"
        val loadedInput = loadedSession.inputNames.firstOrNull()
            ?: throw IllegalArgumentException("模型没有输入。")
        val loadedOutput = loadedSession.outputNames.firstOrNull()
            ?: throw IllegalArgumentException("模型没有输出。")

        environment = ortEnvironment
        session = loadedSession
        inputName = loadedInput
        tagNames = names
        characterIndices = categories.indices
            .filter { categories[it] == CATEGORY_CHARACTER }
            .toIntArray()
        ratingIndices = categories.indices
            .filter { categories[it] == CATEGORY_RATING }
            .toIntArray()
        generalIndices = categories.indices
            .filter { categories[it] != CATEGORY_CHARACTER && categories[it] != CATEGORY_RATING }
            .toIntArray()
        // Prototype norms depend on the character column set; recompute them
        // against the freshly loaded label table before the next match.
        learnedPrototypes = null

        Log.i(TAG, "WD14 loaded: tags=${tagNames.size}, backend=$backend, input=$loadedInput, output=$loadedOutput")
        return mapOf(
            "ok" to true,
            "dir" to dir.absolutePath,
            "tags" to tagNames.size,
            "backend" to backend,
        )
    }

    // The bundled 10870-class model is already exported at 256x256, so no
    // runtime protobuf patching is needed. A size check rejects partial or
    // stale downloads before ONNX Runtime tries to load them.
    private fun prepareModelFile(file: File): Boolean = file.length() == MODEL_BYTES

    fun cancelCurrentBatch() {
        generation.incrementAndGet()
    }

    /** Releases native resources held by a headless background worker. */
    fun dispose() {
        cancelCurrentBatch()
        unload()
        executor.shutdownNow()
        decodeExecutor.shutdownNow()
    }

    private fun unload() {
        try {
            session?.close()
        } catch (t: Throwable) {
            Log.w(TAG, "close failed", t)
        }
        session = null
        inputName = null
        tagNames = emptyList()
        characterIndices = IntArray(0)
        ratingIndices = IntArray(0)
        generalIndices = IntArray(0)
        learnedPrototypes = null
    }

    private fun parseEntryRequest(
        args: Map<*, *>,
        defaultThreshold: Float,
        defaultCharacterThreshold: Float,
    ): EntryRequest {
        val uriText = args["uri"] as? String
            ?: throw IllegalArgumentException("缺少图片地址")
        val mimeType = args["mimeType"] as? String
            ?: throw IllegalArgumentException("缺少图片类型")
        val pageId = (args["pageId"] as? Number)?.toInt()
        val dateModifiedMillis = (args["dateModifiedMillis"] as? Number)?.toLong() ?: 0L
        val rotationDegrees = (args["rotationDegrees"] as? Number)?.toInt() ?: 0
        val isFlipped = args["isFlipped"] as? Boolean ?: false
        val targetPixels = ((args["targetPixels"] as? Number)?.toInt() ?: INPUT_SIZE).coerceAtLeast(64)
        val threshold = (args["threshold"] as? Number)?.toFloat() ?: defaultThreshold
        val characterThreshold = (args["characterThreshold"] as? Number)?.toFloat() ?: defaultCharacterThreshold
        return EntryRequest(
            uriText = uriText,
            mimeType = mimeType,
            pageId = pageId,
            dateModifiedMillis = dateModifiedMillis,
            rotationDegrees = rotationDegrees,
            isFlipped = isFlipped,
            targetPixels = targetPixels,
            threshold = threshold,
            characterThreshold = characterThreshold,
        )
    }

    private fun fetchThumbnail(request: EntryRequest): FetchedThumbnail {
        val density = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        val extentDip = request.targetPixels.toDouble() / density
        val fetcher = ThumbnailFetcher(
            context = context,
            uri = request.uriText.toUri(),
            pageId = request.pageId,
            decoded = false,
            mimeType = request.mimeType,
            dateModifiedMillis = request.dateModifiedMillis,
            rotationDegrees = request.rotationDegrees,
            isFlipped = request.isFlipped,
            widthDip = extentDip,
            heightDip = extentDip,
            videoMethods = null,
            result = object : ByteSink {
                override fun streamBytes(inputStream: InputStream): Boolean = false
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
                    Log.w(TAG, "thumbnail error: $errorCode $errorMessage")
                }
            },
        )

        val fetchStarted = System.nanoTime()
        var bitmap: Bitmap? = null
        var ownsBitmap = false
        var lastError: String? = null
        fun tryFetch(owned: Boolean, fetch: () -> Bitmap?): Boolean {
            return try {
                val loaded = fetch()
                if (loaded != null) {
                    bitmap = loaded
                    ownsBitmap = owned
                    true
                } else {
                    false
                }
            } catch (t: Throwable) {
                lastError = t.message ?: t.javaClass.simpleName
                Log.w(TAG, "thumbnail fetch failed", t)
                false
            }
        }

        if (!tryFetch(true) { fetcher.getByDecoding() } &&
            !tryFetch(false) { fetcher.getByGlide() } &&
            !(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && tryFetch(false) { fetcher.getByResolver() }) &&
            !tryFetch(false) { fetcher.getByMediaStore() }
        ) {
            val fetchMs = ((System.nanoTime() - fetchStarted) / 1_000_000L).toInt()
            return FetchedThumbnail(
                bitmap = null,
                ownsBitmap = false,
                fetchMs = fetchMs,
                error = "无法获取缩略图${lastError?.let { "：$it" } ?: ""}",
            )
        }
        val fetchMs = ((System.nanoTime() - fetchStarted) / 1_000_000L).toInt()
        val loadedBitmap = bitmap
        if (loadedBitmap == null) {
            return FetchedThumbnail(
                bitmap = null,
                ownsBitmap = false,
                fetchMs = fetchMs,
                error = "无法获取缩略图",
            )
        }
        return FetchedThumbnail(
            bitmap = loadedBitmap,
            ownsBitmap = ownsBitmap,
            fetchMs = fetchMs,
            error = null,
        )
    }

    private fun inferRequest(request: EntryRequest): Map<String, Any> {
        val fetched = fetchThumbnail(request)
        val error = fetched.error
        val bitmap = fetched.bitmap
        if (error != null || bitmap == null) {
            return mapOf("ok" to false, "error" to (error ?: "无法获取缩略图"))
        }
        return try {
            val result = infer(bitmap, request.threshold, request.characterThreshold)
            if (result["ok"] == true) result + ("fetchMs" to fetched.fetchMs) else result
        } finally {
            if (fetched.ownsBitmap && !bitmap.isRecycled) bitmap.recycle()
        }
    }

    private fun inferEntry(call: MethodCall): Map<String, Any> {
        if (session == null) {
            return mapOf("ok" to false, "error" to "WD14 模型还没有加载")
        }
        val args = call.arguments as? Map<*, *>
            ?: return mapOf("ok" to false, "error" to "缺少图片参数")
        return try {
            inferRequest(parseEntryRequest(args, 0.35f, 0.5f))
        } catch (t: Throwable) {
            Log.w(TAG, "single entry failed", t)
            mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName))
        }
    }

    private fun inferBatch(call: MethodCall): Map<String, Any> {
        if (session == null) {
            return mapOf("ok" to false, "error" to "WD14 模型还没有加载")
        }
        val rawEntries = call.argument<List<*>>("entries")
            ?: return mapOf("ok" to false, "error" to "缺少批量图片列表")
        if (rawEntries.isEmpty()) {
            return mapOf(
                "ok" to true,
                "cancelled" to false,
                "results" to emptyList<Map<String, Any>>(),
            )
        }
        val defaultThreshold = (call.argument<Double>("threshold") ?: 0.35).toFloat()
        val defaultCharacterThreshold = (call.argument<Double>("characterThreshold") ?: 0.5).toFloat()
        val learningEnabled = call.argument<Boolean>("learning") == true
        val batchGeneration = generation.incrementAndGet()
        fun isCancelled() = generation.get() != batchGeneration

        val requests = arrayOfNulls<EntryRequest>(rawEntries.size)
        val parseErrors = arrayOfNulls<String>(rawEntries.size)
        val futures = arrayOfNulls<Future<FetchedThumbnail>>(rawEntries.size)
        for (index in rawEntries.indices) {
            if (isCancelled()) {
                parseErrors[index] = "已停止"
                continue
            }
            val raw = rawEntries[index]
            if (raw !is Map<*, *>) {
                parseErrors[index] = "无效的图片参数"
                continue
            }
            try {
                val request = parseEntryRequest(raw, defaultThreshold, defaultCharacterThreshold)
                requests[index] = request
                // Queue thumbnail fetches immediately so decoding the next image
                // overlaps ONNX inference of the current image.
                futures[index] = decodeExecutor.submit(Callable {
                    val fetched = fetchThumbnail(request)
                    if (isCancelled()) {
                        val bitmap = fetched.bitmap
                        if (fetched.ownsBitmap && bitmap != null && !bitmap.isRecycled) {
                            bitmap.recycle()
                        }
                        FetchedThumbnail(null, false, fetched.fetchMs, "已停止")
                    } else {
                        fetched
                    }
                })
            } catch (t: Throwable) {
                parseErrors[index] = t.message ?: t.javaClass.simpleName
            }
        }

        val results = ArrayList<Map<String, Any>>(rawEntries.size)
        var cancelled = false
        try {
            for (index in rawEntries.indices) {
                if (isCancelled()) {
                    cancelled = true
                    break
                }
                val request = requests[index]
                if (request == null) {
                    if (parseErrors[index] == "已停止") {
                        cancelled = true
                        break
                    }
                    results.add(mapOf("ok" to false, "error" to (parseErrors[index] ?: "无效的图片参数")))
                    continue
                }
                val future = futures[index]
                val fetched = if (future == null) {
                    FetchedThumbnail(null, false, 0, "无法读取缩略图")
                } else {
                    awaitThumbnail(future, batchGeneration) ?: run {
                        cancelled = true
                        break
                    }
                }
                val bitmap = fetched.bitmap
                if (bitmap == null) {
                    results.add(mapOf("ok" to false, "error" to (fetched.error ?: "无法获取缩略图")))
                    continue
                }
                val result = try {
                    val inferred = infer(
                        bitmap,
                        request.threshold,
                        request.characterThreshold,
                        learningEnabled,
                    )
                    if (inferred["ok"] == true) inferred + ("fetchMs" to fetched.fetchMs) else inferred
                } catch (t: Throwable) {
                    Log.w(TAG, "batch item inference failed", t)
                    mapOf("ok" to false, "error" to (t.message ?: t.javaClass.simpleName))
                } finally {
                    if (fetched.ownsBitmap && !bitmap.isRecycled) bitmap.recycle()
                }
                results.add(result)
            }
        } finally {
            // Recycle any bitmaps that were prefetched but not consumed after an
            // abort. A running decode task recycles its own bitmap when the
            // generation is superseded; queued tasks are cancelled here.
            for (future in futures) {
                if (future == null || future.isCancelled) continue
                if (!future.isDone) {
                    future.cancel(true)
                    continue
                }
                try {
                    val fetched = future.get()
                    val bitmap = fetched.bitmap
                    if (fetched.ownsBitmap && bitmap != null && !bitmap.isRecycled) bitmap.recycle()
                } catch (_: Throwable) {
                    // Best-effort cleanup only.
                }
            }
        }
        return mapOf("ok" to true, "cancelled" to cancelled, "results" to results)
    }

    private fun awaitThumbnail(
        future: Future<FetchedThumbnail>,
        batchGeneration: Long,
    ): FetchedThumbnail? {
        while (true) {
            if (generation.get() != batchGeneration) return null
            try {
                return future.get(50, TimeUnit.MILLISECONDS)
            } catch (_: TimeoutException) {
                continue
            } catch (_: CancellationException) {
                return null
            } catch (t: ExecutionException) {
                val cause = t.cause ?: t
                Log.w(TAG, "thumbnail task failed", cause)
                return FetchedThumbnail(
                    bitmap = null,
                    ownsBitmap = false,
                    fetchMs = 0,
                    error = "无法获取缩略图：${cause.message ?: cause.javaClass.simpleName}",
                )
            } catch (t: Throwable) {
                Log.w(TAG, "thumbnail wait failed", t)
                return FetchedThumbnail(
                    bitmap = null,
                    ownsBitmap = false,
                    fetchMs = 0,
                    error = "无法获取缩略图：${t.message ?: t.javaClass.simpleName}",
                )
            }
        }
    }

    private fun infer(imageBytes: ByteArray, threshold: Float, characterThreshold: Float): Map<String, Any> {
        val options = BitmapFactory.Options().apply {
            inPreferredConfig = Bitmap.Config.ARGB_8888
            inScaled = false
            inDensity = 0
            inTargetDensity = 0
        }
        val decoded = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, options)
            ?: throw IllegalArgumentException("无法解码图片")
        return try {
            infer(decoded, threshold, characterThreshold)
        } finally {
            decoded.recycle()
        }
    }

    private fun scoreBitmap(decoded: Bitmap): FloatArray {
        val currentSession = session ?: throw IllegalStateException("WD14 模型还没有加载")
        val currentEnvironment = environment ?: throw IllegalStateException("ONNX 环境未初始化")
        val currentInputName = inputName ?: throw IllegalStateException("模型输入名未知")
        val tensorData = preprocess(decoded)
        val shape = longArrayOf(1, INPUT_SIZE.toLong(), INPUT_SIZE.toLong(), 3)
        OnnxTensor.createTensor(currentEnvironment, FloatBuffer.wrap(tensorData), shape).use { tensor ->
            currentSession.run(mapOf(currentInputName to tensor)).use { output ->
                val value = output[0]
                if (value !is OnnxTensor) throw IllegalStateException("模型输出类型不正确")
                val buffer = value.floatBuffer
                if (scoreBuffer.size != buffer.remaining()) {
                    scoreBuffer = FloatArray(buffer.remaining())
                }
                val scores = scoreBuffer
                buffer.get(scores)
                if (scores.size != tagNames.size) {
                    throw IllegalStateException(
                        "模型输出 ${scores.size} 个值，与标签表 ${tagNames.size} 个不一致",
                    )
                }
                return scores
            }
        }
    }

    private fun infer(
        decoded: Bitmap,
        threshold: Float,
        characterThreshold: Float,
        learningEnabled: Boolean = false,
    ): Map<String, Any> {
        val started = System.nanoTime()
        val scores = scoreBitmap(decoded)
        val characters = ArrayList<Map<String, Any>>()
        val general = ArrayList<Map<String, Any>>()
        val ratings = LinkedHashMap<String, Double>()
        for (index in characterIndices) {
            val score = scores[index]
            if (score >= characterThreshold) {
                characters.add(entry(tagNames[index], score))
            }
        }
        for (index in ratingIndices) {
            ratings[tagNames[index]] = scores[index].toDouble()
        }
        for (index in generalIndices) {
            val score = scores[index]
            if (score >= threshold) {
                general.add(entry(tagNames[index], score))
            }
        }
        characters.sortByDescending { it["score"] as Double }
        general.sortByDescending { it["score"] as Double }
        val learned = if (learningEnabled) {
            matchLearned(scores)
        } else {
            LearnedMatch(emptyList(), emptyList())
        }
        return mapOf(
            "ok" to true,
            "characters" to characters,
            "tags" to general,
            "ratings" to ratings,
            "learned" to learned.positive,
            "suppressed" to learned.negative,
            "ms" to ((System.nanoTime() - started) / 1_000_000L),
        )
    }

    private fun learnExample(call: MethodCall): Map<String, Any> {
        val args = call.arguments as? Map<*, *>
            ?: return mapOf("ok" to false, "error" to "缺少学习参数")
        val label = (args["label"] as? String)?.trim().orEmpty()
        if (label.isEmpty()) return mapOf("ok" to false, "error" to "缺少标签名")
        val positive = args["positive"] as? Boolean ?: true
        val entryRaw = args["entry"] as? Map<*, *>
            ?: return mapOf("ok" to false, "error" to "缺少图片参数")
        if (session == null) return mapOf("ok" to false, "error" to "WD14 模型还没有加载")
        val request = parseEntryRequest(entryRaw, 0.35f, 0.5f)
        val fetched = fetchThumbnail(request)
        val bitmap = fetched.bitmap
        if (bitmap == null) {
            return mapOf("ok" to false, "error" to (fetched.error ?: "无法获取缩略图"))
        }
        val vector = try {
            quantizeScores(scoreBitmap(bitmap))
        } finally {
            if (fetched.ownsBitmap && !bitmap.isRecycled) bitmap.recycle()
        }
        synchronized(learningLock) {
            val map = loadLearnedPrototypes().toMutableMap()
            val prototype = map[label] ?: LearnedPrototype(label)
            if (positive) {
                prototype.positiveCount = max(1, prototype.positiveCount + 1)
                prototype.positive = mergeCentroid(prototype.positive, prototype.positiveCount - 1, vector)
                prototype.positiveFullNorm = vectorNorm(prototype.positive!!)
                prototype.positiveCharNorm = characterVectorNorm(prototype.positive!!)
            } else {
                prototype.negativeCount = max(1, prototype.negativeCount + 1)
                prototype.negative = mergeCentroid(prototype.negative, prototype.negativeCount - 1, vector)
                prototype.negativeFullNorm = vectorNorm(prototype.negative!!)
                prototype.negativeCharNorm = characterVectorNorm(prototype.negative!!)
            }
            map[label] = prototype
            saveLearnedPrototypes(map)
            learnedPrototypes = map
            return mapOf(
                "ok" to true,
                "label" to label,
                "positive" to prototype.positiveCount,
                "negative" to prototype.negativeCount,
                "sampleBytes" to vector.size,
            )
        }
    }

    private fun learningStatus(): Map<String, Any> {
        val labels = loadLearnedPrototypes().values
            .sortedBy { it.label }
            .map {
                mapOf(
                    "label" to it.label,
                    "positive" to it.positiveCount,
                    "negative" to it.negativeCount,
                )
            }
        return mapOf("ok" to true, "labels" to labels)
    }

    private fun clearLearning(): Map<String, Any> {
        synchronized(learningLock) {
            File(modelDir(), "learning.json").delete()
            learnedPrototypes = emptyMap()
        }
        return mapOf("ok" to true)
    }

    private fun loadLearnedPrototypes(): Map<String, LearnedPrototype> {
        learnedPrototypes?.let { return it }
        val file = File(modelDir(), "learning.json")
        if (!file.exists()) {
            learnedPrototypes = emptyMap()
            return emptyMap()
        }
        return try {
            if (!isCurrentLearningFile(file)) {
                // v1 stored up to 32 full vectors per label, which consumed a
                // lot of RAM and CPU. Its similarity scoring could not match
                // unseen characters anyway, so drop it and start clean.
                Log.i(TAG, "discarding legacy learning data")
                file.delete()
                learnedPrototypes = emptyMap()
                return emptyMap()
            }
            val root = JSONObject(file.readText(Charsets.UTF_8))
            val labels = root.optJSONObject("labels") ?: JSONObject()
            val result = LinkedHashMap<String, LearnedPrototype>()
            val keys = labels.keys()
            while (keys.hasNext()) {
                val label = keys.next()
                val obj = labels.optJSONObject(label) ?: continue
                val prototype = LearnedPrototype(label)
                val positive = decodeVector(obj.optString("positive", ""))
                val negative = decodeVector(obj.optString("negative", ""))
                if (positive != null) {
                    prototype.positive = positive
                    prototype.positiveCount = max(1, obj.optInt("positiveCount", 1))
                    prototype.positiveFullNorm = vectorNorm(positive)
                    prototype.positiveCharNorm = characterVectorNorm(positive)
                }
                if (negative != null) {
                    prototype.negative = negative
                    prototype.negativeCount = max(1, obj.optInt("negativeCount", 1))
                    prototype.negativeFullNorm = vectorNorm(negative)
                    prototype.negativeCharNorm = characterVectorNorm(negative)
                }
                if (prototype.positive != null || prototype.negative != null) {
                    result[label] = prototype
                }
            }
            learnedPrototypes = result
            result
        } catch (t: Throwable) {
            Log.w(TAG, "failed to load learned prototypes", t)
            learnedPrototypes = emptyMap()
            emptyMap()
        }
    }

    private fun isCurrentLearningFile(file: File): Boolean {
        if (file.length() <= 0L || file.length() > 64L * 1024L * 1024L) return false
        return try {
            RandomAccessFile(file, "r").use { raf ->
                val length = min(raf.length(), 128L).toInt()
                val buffer = ByteArray(length)
                raf.readFully(buffer)
                val head = String(buffer, Charsets.UTF_8)
                Regex("\"version\"\\s*:\\s*2").containsMatchIn(head)
            }
        } catch (_: Throwable) {
            false
        }
    }

    private fun saveLearnedPrototypes(prototypes: Map<String, LearnedPrototype>) {
        val labels = JSONObject()
        for ((label, prototype) in prototypes) {
            val obj = JSONObject()
            prototype.positive?.let {
                obj.put("positive", Base64.encodeToString(it, Base64.NO_WRAP))
                obj.put("positiveCount", prototype.positiveCount)
            }
            prototype.negative?.let {
                obj.put("negative", Base64.encodeToString(it, Base64.NO_WRAP))
                obj.put("negativeCount", prototype.negativeCount)
            }
            labels.put(label, obj)
        }
        // Write the version marker first explicitly so legacy files can be
        // rejected by inspecting a small prefix without loading a huge JSON
        // body into memory.
        val body = "{\"version\":2,\"labels\":${labels.toString()}}"
        File(modelDir(), "learning.json").writeText(body, Charsets.UTF_8)
    }

    private fun decodeVector(encoded: String): ByteArray? {
        if (encoded.isEmpty()) return null
        return try {
            val vector = Base64.decode(encoded, Base64.NO_WRAP)
            if (vector.isNotEmpty()) vector else null
        } catch (_: Throwable) {
            null
        }
    }

    private fun mergeCentroid(existing: ByteArray?, previousCount: Int, sample: ByteArray): ByteArray {
        if (existing == null || previousCount <= 0 || existing.size != sample.size) {
            return sample.copyOf()
        }
        val total = previousCount + 1L
        val merged = ByteArray(sample.size)
        for (index in sample.indices) {
            val sum = (existing[index].toLong() and 0xffL) * previousCount +
                (sample[index].toLong() and 0xffL)
            merged[index] = ((sum + total / 2) / total).toInt().coerceIn(0, 255).toByte()
        }
        return merged
    }

    private fun matchLearned(scores: FloatArray): LearnedMatch {
        val prototypes = loadLearnedPrototypes()
        if (prototypes.isEmpty()) return LearnedMatch(emptyList(), emptyList())
        val current = quantizeScores(scores)
        val currentFullNorm = vectorNorm(current)
        if (currentFullNorm <= 0.0) return LearnedMatch(emptyList(), emptyList())
        val currentCharNorm = characterVectorNorm(current)
        val positive = ArrayList<String>()
        val negative = ArrayList<String>()
        for ((label, prototype) in prototypes) {
            val positiveScore = prototype.positive?.let {
                prototypeSimilarity(
                    current,
                    currentFullNorm,
                    currentCharNorm,
                    it,
                    prototype.positiveFullNorm,
                    prototype.positiveCharNorm,
                )
            } ?: -1.0
            val negativeScore = prototype.negative?.let {
                prototypeSimilarity(
                    current,
                    currentFullNorm,
                    currentCharNorm,
                    it,
                    prototype.negativeFullNorm,
                    prototype.negativeCharNorm,
                )
            } ?: -1.0
            if (negativeScore >= MATCH_THRESHOLD && negativeScore >= positiveScore - DECISION_MARGIN) {
                negative.add(label)
            } else if (positiveScore >= MATCH_THRESHOLD && positiveScore > negativeScore + DECISION_MARGIN) {
                positive.add(label)
            }
        }
        return LearnedMatch(positive, negative)
    }

    /**
     * Blends overall tag similarity with character-only similarity when the
     * WD14 output has a confident character signal. For characters absent from
     * the WD14 label table the character scores are near zero, so the score
     * falls back to overall similarity which can still recognise them by
     * appearance. Thresholds were calibrated on real same/different-character
     * illustrations: at 0.50, one example recognised 24/24 held-out images
     * while no wrong label crossed the threshold; two examples raised the
     * smallest true score from 0.482 to 0.610.
     */
    private fun prototypeSimilarity(
        current: ByteArray,
        currentFullNorm: Double,
        currentCharNorm: Double,
        prototype: ByteArray,
        prototypeFullNorm: Double,
        prototypeCharNorm: Double,
    ): Double {
        if (current.size != prototype.size || prototypeFullNorm <= 0.0) return 0.0
        var dotFull = 0.0
        for (index in current.indices) {
            dotFull += (current[index].toInt() and 0xff) * (prototype[index].toInt() and 0xff)
        }
        val fullCos = dotFull / (currentFullNorm * prototypeFullNorm)
        val charConfidence = if (currentCharNorm > 0.0 && prototypeCharNorm > 0.0) {
            min(1.0, min(currentCharNorm, prototypeCharNorm) / CHAR_CONFIDENCE_SCALE)
        } else {
            0.0
        }
        if (charConfidence <= 0.0) return fullCos
        var dotChar = 0.0
        for (index in characterIndices) {
            dotChar += (current[index].toInt() and 0xff) * (prototype[index].toInt() and 0xff)
        }
        val charCos = dotChar / (currentCharNorm * prototypeCharNorm)
        val weight = CHAR_SIMILARITY_WEIGHT * charConfidence
        return fullCos * (1.0 - weight) + charCos * weight
    }

    private fun quantizeScores(scores: FloatArray): ByteArray {
        val vector = ByteArray(scores.size)
        for (index in scores.indices) {
            vector[index] = (scores[index].coerceIn(0f, 1f) * 255f).roundToInt().toByte()
        }
        return vector
    }

    private fun vectorNorm(vector: ByteArray): Double {
        var sum = 0.0
        for (value in vector) {
            val x = value.toInt() and 0xff
            sum += x * x
        }
        return sqrt(sum)
    }

    private fun characterVectorNorm(vector: ByteArray): Double {
        var sum = 0.0
        for (index in characterIndices) {
            val x = vector[index].toInt() and 0xff
            sum += x * x
        }
        return sqrt(sum)
    }

    private fun entry(key: String, score: Float): Map<String, Any> =
        mapOf("key" to key, "score" to score.toDouble())

    private fun preprocess(imageBytes: ByteArray): FloatArray {
        val options = BitmapFactory.Options().apply {
            inPreferredConfig = Bitmap.Config.ARGB_8888
            inScaled = false
            inDensity = 0
            inTargetDensity = 0
        }
        val decoded = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size, options)
            ?: throw IllegalArgumentException("无法解码图片")
        return try {
            preprocess(decoded)
        } finally {
            decoded.recycle()
        }
    }

    private fun preprocess(decoded: Bitmap): FloatArray {
        val scale = min(
            INPUT_SIZE.toFloat() / decoded.width,
            INPUT_SIZE.toFloat() / decoded.height,
        )
        val drawnWidth = decoded.width * scale
        val drawnHeight = decoded.height * scale
        val left = (INPUT_SIZE - drawnWidth) / 2f
        val top = (INPUT_SIZE - drawnHeight) / 2f
        destinationRect.set(left, top, left + drawnWidth, top + drawnHeight)
        squareCanvas.drawColor(Color.WHITE)
        squareCanvas.drawBitmap(decoded, null, destinationRect, bitmapPaint)

        squareBitmap.getPixels(pixelBuffer, 0, INPUT_SIZE, 0, 0, INPUT_SIZE, INPUT_SIZE)
        var cursor = 0
        for (pixel in pixelBuffer) {
            val alpha = (pixel ushr 24) and 0xff
            if (alpha == 0xff) {
                // Opaque thumbnails avoid blend arithmetic on the hot path.
                tensorBuffer[cursor++] = (pixel and 0xff).toFloat()
                tensorBuffer[cursor++] = ((pixel shr 8) and 0xff).toFloat()
                tensorBuffer[cursor++] = ((pixel shr 16) and 0xff).toFloat()
            } else {
                val inverseAlpha = 255 - alpha
                tensorBuffer[cursor++] = (((pixel and 0xff) * alpha + 255 * inverseAlpha) / 255).toFloat()
                tensorBuffer[cursor++] = ((((pixel shr 8) and 0xff) * alpha + 255 * inverseAlpha) / 255).toFloat()
                tensorBuffer[cursor++] = ((((pixel shr 16) and 0xff) * alpha + 255 * inverseAlpha) / 255).toFloat()
            }
            // WD14 v1.4 was trained on BGR pixels, not RGB.
        }
        return tensorBuffer
    }

    /** Minimal RFC 4180 field splitter for the quoted names in the WD14 CSV. */
    private fun parseCsvLine(line: String): List<String> {
        val fields = ArrayList<String>()
        val current = StringBuilder()
        var quoted = false
        var index = 0
        while (index < line.length) {
            val ch = line[index]
            when {
                ch == '"' && quoted && index + 1 < line.length && line[index + 1] == '"' -> {
                    current.append('"')
                    index++
                }
                ch == '"' -> quoted = !quoted
                ch == ',' && !quoted -> {
                    fields.add(current.toString())
                    current.setLength(0)
                }
                else -> current.append(ch)
            }
            index++
        }
        fields.add(current.toString())
        return fields
    }
}
