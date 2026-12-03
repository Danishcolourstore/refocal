// SPDX-License-Identifier: Apache-2.0
package io.github.refocal.app

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.tensorflow.lite.Interpreter
import org.tensorflow.lite.DataType
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.util.concurrent.Executors
import kotlin.math.*

/** Research-only, single-face ABPN blend-map inference. No face synthesis, cloud
 *  call or image upload. YuNet is run by the existing core before this bridge.
 *  A conservative cheek geometry gate is NOT semantic skin segmentation. */
object AbpnBridge {
    private const val SIDE = 512
    private const val SHA = "c50b14b594f5136bccbf35ff11ea20c075f681ad4d088ecbc24466cdab52b043"
    private val worker = Executors.newSingleThreadExecutor()
    private val ui = Handler(Looper.getMainLooper())

    fun register(engine: FlutterEngine, context: Context) {
        MethodChannel(engine.dartExecutor.binaryMessenger, "colourstore/abpn").setMethodCallHandler { call, result ->
            if (call.method != "prepare") { result.notImplemented(); return@setMethodCallHandler }
            val args = call.arguments as? Map<*, *>
            if (args == null) { result.error("ABPN", "Missing arguments", null); return@setMethodCallHandler }
            worker.execute {
                try {
                    val answer = prepare(context, args)
                    ui.post { result.success(answer) }
                } catch (e: Exception) {
                    ui.post { result.error("ABPN", e.message ?: "Inference failed", null) }
                } catch (e: OutOfMemoryError) {
                    ui.post { result.error("ABPN", "Not enough memory for local inference", null) }
                } catch (e: LinkageError) {
                    ui.post { result.error("ABPN", "LiteRT runtime unavailable: " + e.message, null) }
                }
            }
        }
    }

    private fun prepare(context: Context, args: Map<*, *>): Map<String, Double> {
        val input = args["input"] as String
        val output = args["output"] as String
        val box = (args["box"] as List<*>).map { (it as Number).toDouble() }
        val lm = (args["landmarks"] as List<*>).map { (it as Number).toDouble() }
        require(box.size == 4 && lm.size == 10 && (box + lm).all { it.isFinite() })
        val (bx, by, bw, bh) = box
        require(min(bw, bh) >= 100.0) { "Choose a closer portrait (face at least 100 px in preview)." }
        val bitmap = BitmapFactory.decodeFile(input) ?: error("Cannot decode preview")
        try {
            val x0 = floor(bx - bw*.12).toInt().coerceIn(0, bitmap.width-1)
            val y0 = floor(by - bh*.12).toInt().coerceIn(0, bitmap.height-1)
            val x1 = ceil(bx+bw*1.12).toInt().coerceIn(x0+1, bitmap.width)
            val y1 = ceil(by+bh*1.12).toInt().coerceIn(y0+1, bitmap.height)
            val cw = x1-x0; val ch = y1-y0
            require(lm.indices.all { i -> if (i%2==0) lm[i] in bx..(bx+bw) else lm[i] in by..(by+bh) }) { "Face landmarks incomplete; no edit applied." }
            val eyes = listOf(Pair(lm[0],lm[1]), Pair(lm[2],lm[3])).sortedBy { it.first }
            val mouths = listOf(Pair(lm[6],lm[7]),Pair(lm[8],lm[9])).sortedBy { it.first }
            require(eyes[1].first-eyes[0].first > bw*.20 && abs(eyes[1].second-eyes[0].second)<bh*.20 &&
                    mouths[0].second > eyes[0].second+bh*.10 && mouths[1].second > eyes[1].second+bh*.10) {
                "Face angle not supported by the experimental cheek mask."
            }
            val crop = Bitmap.createBitmap(bitmap,x0,y0,cw,ch)
            val resized = Bitmap.createScaledBitmap(crop,SIDE,SIDE,true)
            val pixels = IntArray(SIDE*SIDE)
            try { resized.getPixels(pixels,0,SIDE,0,0,SIDE,SIDE) }
            finally { if(resized !== crop && resized !== bitmap) resized.recycle(); if(crop !== bitmap) crop.recycle() }
            val bytes = context.assets.open("grains/skin-smooth-512-gpu.tflite").use { it.readBytes() }
            val actual = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
            require(actual == SHA) { "ABPN weights failed checksum." }
            val model = ByteBuffer.allocateDirect(bytes.size).order(ByteOrder.nativeOrder()).apply { put(bytes); rewind() }
            val inp = ByteBuffer.allocateDirect(SIDE*SIDE*3*4).order(ByteOrder.nativeOrder())
            for (p in pixels) { inp.putFloat(((p shr 16) and 255)/255f); inp.putFloat(((p shr 8) and 255)/255f); inp.putFloat((p and 255)/255f) }
            inp.rewind()
            val out = ByteBuffer.allocateDirect(SIDE*SIDE*3*4).order(ByteOrder.nativeOrder())
            Interpreter(model, Interpreter.Options().setNumThreads(4)).use { i ->
                i.allocateTensors()
                require(i.getInputTensor(0).shape().contentEquals(intArrayOf(1,SIDE,SIDE,3)) &&
                    i.getOutputTensor(0).shape().contentEquals(intArrayOf(1,SIDE,SIDE,3)) &&
                    i.getInputTensor(0).dataType()==DataType.FLOAT32 && i.getOutputTensor(0).dataType()==DataType.FLOAT32) { "Unexpected model tensors" }
                i.run(inp,out)
            }
            out.rewind()
            val map = ByteBuffer.allocate(SIDE*SIDE*3*4).order(ByteOrder.LITTLE_ENDIAN)
            // Restrict to two feathered cheek regions using the actual landmark positions.
            // Excludes forehead, lips, eyes, nose center and outer face by design; no
            // guarantee for facial hair or jewellery. Reject uncertain geometry above.
            val centers = (0..1).map { k ->
                val direction = if(k==0) -1.0 else 1.0
                Pair((eyes[k].first+mouths[k].first)*.5 + direction*bw*.09,
                     eyes[k].second + (mouths[k].second-eyes[k].second)*.58)
            }
            var nonNeutral = 0
            for (y in 0 until SIDE) for (x in 0 until SIDE) {
                val px = x0+(x+.5)*cw/SIDE; val py = y0+(y+.5)*ch/SIDE
                var weight = 0.0
                for (k in 0..1) {
                    val dx=(px-centers[k].first)/(bw*.15)
                    val dy=(py-centers[k].second)/(bh*.15)
                    val t=(1.0-dx*dx-dy*dy).coerceIn(0.0,1.0)
                    weight=max(weight,t*t*(3-2*t))
                }
                for(c in 0..2) {
                    val v=out.getFloat()
                    require(v.isFinite() && v>=-0.01f && v<=1.01f) { "Invalid model output" }
                    val blend=(.5+(v.coerceIn(0f,1f)-.5)*weight).toFloat()
                    if(abs(blend-.5f)>1e-4f) nonNeutral++
                    map.putFloat(blend)
                }
            }
            require(nonNeutral>0) { "No usable AI correction in selected face." }
            val file=File(output)
            val tmp=File(output+".part")
            try { tmp.writeBytes(map.array()); check(tmp.renameTo(file)) { "Cannot save correction map" } }
            finally { tmp.delete() }
            return mapOf("aiX" to x0.toDouble()/bitmap.width,"aiY" to y0.toDouble()/bitmap.height,
                         "aiW" to cw.toDouble()/bitmap.width,"aiH" to ch.toDouble()/bitmap.height)
        } finally { bitmap.recycle() }
    }
}
