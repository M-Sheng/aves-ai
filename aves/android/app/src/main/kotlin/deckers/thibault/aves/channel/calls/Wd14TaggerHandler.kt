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
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.FloatBuffer
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.min

/**
 * WD14 image tagger running on the phone.
 *
 * The 356 MB model and its 248 KB label table are downloaded once from a pinned
 * public model revision into app-private storage. After that, thumbnails are
 * decoded and scored locally; no image bytes are uploaded.
 *
 * Preprocessing intentionally matches `src/albumcat/tagger.py`:
 * white-pad to a square, resize to 448x448, RGB -> BGR, keep values in 0..255,
 * and feed an NHWC float tensor.
 *
 * Channel: `deckers.thibault/aves/wd14`
 *
 *   dir()                          -> String
 *   status()                       -> {installed, loaded, dir}
 *   load()                         -> {ok, dir, tags}
 *   infer({image, threshold, char})-> {ok, characters, tags, ratings, ms}
 *   unload()                       -> {ok}
 */
class Wd14TaggerHandler(private val context: Context) : MethodChannel.MethodCallHandler {

    companion object {
        const val CHANNEL = "deckers.thibault/aves/wd14"

        private const val TAG = "Wd14TaggerHandler"
        private const val INPUT_SIZE = 448
        private const val MODEL_FILE = "model.onnx"
        private const val TAGS_FILE = "selected_tags.csv"
        private const val CATEGORY_CHARACTER = 4
        private const val CATEGORY_RATING = 9
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor()

    private var environment: OrtEnvironment? = null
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
            "load" -> run(result) { load() }
            "unload" -> run(result) {
                unload()
                mapOf<String, Any>("ok" to true)
            }
            "infer" -> {
                val image = call.argument<ByteArray>("image")
                val threshold = call.argument<Double>("threshold") ?: 0.35
                val characterThreshold = call.argument<Double>("characterThreshold") ?: 0.5
                run(result) {
                    if (image == null || image.isEmpty()) {
                        mapOf("ok" to false, "error" to "缩略图为空")
                    } else {
                        infer(image, threshold.toFloat(), characterThreshold.toFloat())
                    }
                }
            }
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
            return mapOf("ok" to false, "error" to "缺少 $MODEL_FILE（请先联网下载模型）")
        }
        if (!tagsFile.exists()) {
            return mapOf("ok" to false, "error" to "缺少 $TAGS_FILE（请先联网下载模型）")
        }

        unload()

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
            return mapOf("ok" to false, "error" to "$TAGS_FILE 没有标签行")
        }

        val ortEnvironment = OrtEnvironment.getEnvironment()
        val (loadedSession, backend) = createSession(ortEnvironment, modelFile)
        val loadedInput = loadedSession.inputNames.firstOrNull()
            ?: throw IllegalArgumentException("模型没有输入")
        val loadedOutput = loadedSession.outputNames.firstOrNull()
            ?: throw IllegalArgumentException("模型没有输出")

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

        Log.i(TAG, "WD14 loaded: tags=${tagNames.size}, backend=$backend, input=$loadedInput, output=$loadedOutput")
        return mapOf(
            "ok" to true,
            "dir" to dir.absolutePath,
            "tags" to tagNames.size,
            "backend" to backend,
        )
    }

    private fun createSession(ortEnvironment: OrtEnvironment, modelFile: File): Pair<OrtSession, String> {
        val attempts = buildList {
            add("XNNPACK")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) add("NNAPI")
            add("CPU")
        }
        var lastError: Throwable? = null
        for (backend in attempts) {
            try {
                val loaded = createSessionForBackend(ortEnvironment, modelFile, backend)
                Log.i(TAG, "WD14 session created with $backend")
                return loaded to backend
            } catch (t: Throwable) {
                lastError = t
                Log.w(TAG, "$backend session unavailable; trying next backend", t)
            }
        }
        throw IllegalStateException("没有可用的 ONNX 执行后端", lastError)
    }

    private fun createSessionForBackend(
        ortEnvironment: OrtEnvironment,
        modelFile: File,
        backend: String,
    ): OrtSession {
        val options = OrtSession.SessionOptions()
        val cores = Runtime.getRuntime().availableProcessors()
        val threads = min(6, max(2, cores - 1))
        try {
            options.setIntraOpNumThreads(threads)
            options.setInterOpNumThreads(1)
            options.setMemoryPatternOptimization(true)
            options.setCPUArenaAllocator(true)
            options.setExecutionMode(OrtSession.SessionOptions.ExecutionMode.SEQUENTIAL)
            options.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
            when (backend) {
                "XNNPACK" -> options.addXnnpack(
                    mapOf("intra_op_num_threads" to threads.toString()),
                )
                "NNAPI" -> {
                    check(Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q)
                    options.addNnapi()
                }
            }
            return ortEnvironment.createSession(modelFile.absolutePath, options)
        } finally {
            try {
                options.close()
            } catch (t: Throwable) {
                Log.w(TAG, "session options close failed", t)
            }
        }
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
    }

    private fun infer(imageBytes: ByteArray, threshold: Float, characterThreshold: Float): Map<String, Any> {
        val currentSession = session ?: return mapOf("ok" to false, "error" to "WD14 模型还没加载")
        val currentEnvironment = environment ?: return mapOf("ok" to false, "error" to "ONNX 环境未初始化")
        val currentInputName = inputName ?: return mapOf("ok" to false, "error" to "模型输入名未知")

        val started = System.nanoTime()
        val tensorData = preprocess(imageBytes)
        val shape = longArrayOf(1, INPUT_SIZE.toLong(), INPUT_SIZE.toLong(), 3)

        OnnxTensor.createTensor(currentEnvironment, FloatBuffer.wrap(tensorData), shape).use { tensor ->
            currentSession.run(mapOf(currentInputName to tensor)).use { output ->
                val value = output[0]
                if (value !is OnnxTensor) {
                    return mapOf("ok" to false, "error" to "模型输出不是张量")
                }
                val buffer = value.floatBuffer
                if (scoreBuffer.size != buffer.remaining()) {
                    scoreBuffer = FloatArray(buffer.remaining())
                }
                val scores = scoreBuffer
                buffer.get(scores)
                if (scores.size != tagNames.size) {
                    return mapOf(
                        "ok" to false,
                        "error" to "模型输出 ${scores.size} 项，但标签表有 ${tagNames.size} 项",
                    )
                }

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

                return mapOf(
                    "ok" to true,
                    "characters" to characters,
                    "tags" to general,
                    "ratings" to ratings,
                    "ms" to ((System.nanoTime() - started) / 1_000_000L),
                )
            }
        }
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
            ?: throw IllegalArgumentException("无法解码缩略图")

        val scale = min(
            INPUT_SIZE.toFloat() / decoded.width,
            INPUT_SIZE.toFloat() / decoded.height,
        )
        val drawnWidth = decoded.width * scale
        val drawnHeight = decoded.height * scale
        val left = (INPUT_SIZE - drawnWidth) / 2f
        val top = (INPUT_SIZE - drawnHeight) / 2f
        destinationRect.set(left, top, left + drawnWidth, top + drawnHeight)
        try {
            squareCanvas.drawColor(Color.WHITE)
            squareCanvas.drawBitmap(decoded, null, destinationRect, bitmapPaint)
        } finally {
            decoded.recycle()
        }

        squareBitmap.getPixels(pixelBuffer, 0, INPUT_SIZE, 0, 0, INPUT_SIZE, INPUT_SIZE)
        var cursor = 0
        for (pixel in pixelBuffer) {
            val alpha = (pixel ushr 24) and 0xff
            if (alpha == 0xff) {
                // JPEG thumbnails are opaque, so avoid the blend arithmetic in the common path.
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
