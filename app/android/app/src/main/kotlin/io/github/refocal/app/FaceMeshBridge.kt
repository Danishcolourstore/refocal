// SPDX-License-Identifier: Apache-2.0
package io.github.refocal.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Paint
import android.os.Handler
import android.os.Looper
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.facelandmarker.FaceLandmarker
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.atan2
import kotlin.math.hypot
import kotlin.math.max

/**
 * 478 face landmarks per face for Grains finishing, on the phone (MediaPipe Face Landmarker,
 * Apache-2.0). Same method as the Mac Retouch Lab: the core's face boxes, an upright 640 px crop
 * per face, a second pass re-centred on the first pass's pupils, and the face accepted only when
 * both passes agree. Nothing leaves the device.
 */
object FaceMeshBridge {
    private const val TARGET = 640
    private val FACE_OVAL = intArrayOf(10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379,
        378, 400, 377, 152, 148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21, 54, 103, 67, 109)
    private const val RIGHT_IRIS = 468
    private const val LEFT_IRIS = 473
    private val worker = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())
    private var landmarker: FaceLandmarker? = null

    fun register(engine: FlutterEngine, context: Context) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "colourstore/facemesh").setMethodCallHandler { call, result ->
            if (call.method != "landmarks") { result.notImplemented(); return@setMethodCallHandler }
            val args = call.arguments as? Map<*, *>
            if (args == null) { result.error("FACEMESH", "Missing arguments", null); return@setMethodCallHandler }
            worker.execute {
                try {
                    val answer = landmarks(context, args)
                    ui.post { result.success(answer) }
                } catch (e: Exception) {
                    ui.post { result.error("FACEMESH", e.message ?: "Face analysis failed", null) }
                } catch (e: OutOfMemoryError) {
                    ui.post { result.error("FACEMESH", "Not enough memory for face analysis", null) }
                }
            }
        }
    }

    private fun model(context: Context): FaceLandmarker {
        landmarker?.let { return it }
        val bytes = context.assets.open("grains/face_landmarker.task").use { it.readBytes() }
        val buf = ByteBuffer.allocateDirect(bytes.size).order(ByteOrder.nativeOrder()).apply { put(bytes); rewind() }
        val options = FaceLandmarker.FaceLandmarkerOptions.builder()
            .setBaseOptions(BaseOptions.builder().setModelAssetBuffer(buf).build())
            .setRunningMode(RunningMode.IMAGE)
            .setNumFaces(1)
            .setMinFaceDetectionConfidence(0.35f)
            .setMinFacePresenceConfidence(0.35f)
            .setMinTrackingConfidence(0.35f)
            .build()
        return FaceLandmarker.createFromOptions(context, options).also { landmarker = it }
    }

    private class Pts(val x: FloatArray, val y: FloatArray) {
        fun dist(i: Int, o: Pts, j: Int = i) = hypot(x[i] - o.x[j], y[i] - o.y[j])
        fun ptp(idx: IntArray): Float {
            var x0 = Float.MAX_VALUE; var x1 = -Float.MAX_VALUE; var y0 = Float.MAX_VALUE; var y1 = -Float.MAX_VALUE
            for (i in idx) { x0 = minOf(x0, x[i]); x1 = maxOf(x1, x[i]); y0 = minOf(y0, y[i]); y1 = maxOf(y1, y[i]) }
            return max(x1 - x0, y1 - y0)
        }
        // Eye distance, but never less than face height / 2.9 (profiles), as analysis.Face.iod.
        fun iod() = max(hypot(x[RIGHT_IRIS] - x[LEFT_IRIS], y[RIGHT_IRIS] - y[LEFT_IRIS]),
            hypot(x[10] - x[152], y[10] - y[152]) / 2.9f)
    }

    private fun meshAt(lm: FaceLandmarker, bmp: Bitmap, cx: Float, cy: Float, angle: Float, side: Float): Pts? {
        val k = TARGET / max(side, 1f)
        // cv2.getRotationMatrix2D(center, angle, k) + translation: centre -> (0.5, 0.42) of the crop
        val m = Matrix().apply {
            postTranslate(-cx, -cy)
            postRotate(-angle)
            postScale(k, k)
            postTranslate(TARGET * 0.5f, TARGET * 0.42f)
        }
        val crop = Bitmap.createBitmap(TARGET, TARGET, Bitmap.Config.ARGB_8888)
        Canvas(crop).drawBitmap(bmp, m, Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG))
        val res = lm.detect(BitmapImageBuilder(crop).build())
        crop.recycle()
        val faces = res.faceLandmarks()
        if (faces.isEmpty() || faces[0].size < 478) return null
        val src = FloatArray(478 * 2)
        for (i in 0 until 478) { src[2 * i] = faces[0][i].x() * TARGET; src[2 * i + 1] = faces[0][i].y() * TARGET }
        val inv = Matrix()
        if (!m.invert(inv)) return null
        inv.mapPoints(src)
        return Pts(FloatArray(478) { src[2 * it] }, FloatArray(478) { src[2 * it + 1] })
    }

    private fun upright(p: Pts): Triple<Float, Float, Float> {
        var ax = p.x[RIGHT_IRIS]; var ay = p.y[RIGHT_IRIS]; var bx = p.x[LEFT_IRIS]; var by = p.y[LEFT_IRIS]
        if (ax > bx) { val tx = ax; val ty = ay; ax = bx; ay = by; bx = tx; by = ty }
        return Triple((ax + bx) / 2, (ay + by) / 2, Math.toDegrees(atan2((by - ay).toDouble(), (bx - ax).toDouble())).toFloat())
    }

    private fun meshOnBox(lm: FaceLandmarker, bmp: Bitmap, box: List<Double>, eyes: List<Double>?): Pts? {
        val x0 = box[0].toFloat(); val y0 = box[1].toFloat(); val bw = box[2].toFloat(); val bh = box[3].toFloat()
        val x1 = x0 + bw; val y1 = y0 + bh
        val side = 2.4f * max(bw, bh)
        val starts = ArrayList<Triple<Float, Float, Float>>()
        if (eyes != null && eyes.size >= 4) {
            var e1x = eyes[0].toFloat(); var e1y = eyes[1].toFloat(); var e2x = eyes[2].toFloat(); var e2y = eyes[3].toFloat()
            if (e1x > e2x) { val tx = e1x; val ty = e1y; e1x = e2x; e1y = e2y; e2x = tx; e2y = ty }
            val d = hypot(e2x - e1x, e2y - e1y)
            if (d > 0.2f * bw && d < 0.8f * bw)
                starts.add(Triple((e1x + e2x) / 2, (e1y + e2y) / 2,
                    Math.toDegrees(atan2((e2y - e1y).toDouble(), (e2x - e1x).toDouble())).toFloat()))
        }
        starts.add(Triple((x0 + x1) / 2, y0 + 0.42f * bh, 0f))
        for ((cx, cy, a) in starts) {
            val p1 = meshAt(lm, bmp, cx, cy, a, side) ?: continue
            val (mx, my, ang) = upright(p1)
            val span = p1.ptp(FACE_OVAL)
            val p2 = meshAt(lm, bmp, mx, my, ang, max(2f * span, 1f)) ?: continue
            val iod = p2.iod()
            if (iod < 8) continue
            val agree = maxOf(p1.dist(RIGHT_IRIS, p2), p1.dist(LEFT_IRIS, p2), p1.dist(1, p2))
            val nx = p2.x[1]; val ny = p2.y[1]
            val inside = nx > x0 - 0.25f * bw && nx < x1 + 0.25f * bw && ny > y0 - 0.25f * bh && ny < y1 + 0.25f * bh
            val ratio = p2.ptp(FACE_OVAL) / max(bw, bh)
            if (agree < 0.25f * max(iod, 0.25f * bw) && inside && ratio > 0.25f && ratio < 2.5f) return p2
        }
        return null
    }

    private fun landmarks(context: Context, args: Map<*, *>): List<List<Double>> {
        val input = args["input"] as String
        val boxes = (args["boxes"] as List<*>).map { b -> (b as List<*>).map { (it as Number).toDouble() } }
        val eyes = (args["eyes"] as? List<*>)?.map { e -> (e as List<*>).map { (it as Number).toDouble() } }
        val bmp = BitmapFactory.decodeFile(input, BitmapFactory.Options().apply { inPreferredConfig = Bitmap.Config.ARGB_8888 })
            ?: throw IllegalArgumentException("Cannot read photo")
        try {
            val lm = model(context)
            val w = bmp.width.toFloat(); val h = bmp.height.toFloat()
            val order = boxes.indices.sortedByDescending { boxes[it][2] * boxes[it][3] }
            val accepted = ArrayList<Pts>()
            for (i in order.take(30)) {
                val p = meshOnBox(lm, bmp, boxes[i], eyes?.getOrNull(i)) ?: continue
                if (accepted.any { g -> hypot(p.x[1] - g.x[1], p.y[1] - g.y[1]) < 0.6f * max(p.iod(), g.iod()) }) continue
                accepted.add(p)
            }
            return accepted.map { p -> List(956) { j -> if (j % 2 == 0) (p.x[j / 2] / w).toDouble() else (p.y[j / 2] / h).toDouble() } }
        } finally {
            bmp.recycle()
        }
    }
}
