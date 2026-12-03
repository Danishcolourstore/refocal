// SPDX-License-Identifier: Apache-2.0
package io.github.refocal.app

import android.content.Context
import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.nio.FloatBuffer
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
            if (call.method !in listOf("prepare", "planHeal", "healPatches")) { result.notImplemented(); return@setMethodCallHandler }
            val args = call.arguments as? Map<*, *>
            if (args == null) { result.error("ABPN", "Missing arguments", null); return@setMethodCallHandler }
            worker.execute {
                try {
                    val answer = if(call.method == "healPatches") healPatches(context,args) else prepare(context,args,call.method == "planHeal")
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

    private fun modelRun(context: Context, name: String, sha: String, pixels: IntArray,
                         side: Int, channels: Int, signed: Boolean = false): FloatArray {
        val bytes=context.assets.open("grains/"+name).use { it.readBytes() }
        val digest=MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it.toInt() and 255) }
        require(digest==sha) { "Model checksum failed: "+name }
        val model=ByteBuffer.allocateDirect(bytes.size).order(ByteOrder.nativeOrder()).apply { put(bytes); rewind() }
        val inp=ByteBuffer.allocateDirect(side*side*3*4).order(ByteOrder.nativeOrder())
        for(p in pixels) for(shift in listOf(16,8,0)) {
            val v=((p shr shift) and 255)/255f
            inp.putFloat(if(signed) v*2-1 else v)
        }
        inp.rewind()
        val out=ByteBuffer.allocateDirect(side*side*channels*4).order(ByteOrder.nativeOrder())
        Interpreter(model,Interpreter.Options().setNumThreads(4)).use { i ->
            i.allocateTensors()
            require(i.getInputTensor(0).shape().contentEquals(intArrayOf(1,side,side,3)) &&
                i.getOutputTensor(0).shape().contentEquals(intArrayOf(1,side,side,channels)) &&
                i.getInputTensor(0).dataType()==DataType.FLOAT32 && i.getOutputTensor(0).dataType()==DataType.FLOAT32) { "Unexpected model tensors: "+name }
            i.run(inp,out)
        }
        out.rewind()
        val values=FloatArray(side*side*channels) { out.getFloat().also { require(it.isFinite()) } }
        // Pinned MediaPipe multiclass tensor contains logits. Match its official
        // segmenter postprocessing with stable softmax across the six classes.
        if(name=="selfie_multiclass_256x256.tflite") {
            require(channels==6)
            for(i in 0 until side*side) {
                val start=i*channels
                var maxLogit=Double.NEGATIVE_INFINITY
                for(c in 0 until channels) maxLogit=max(maxLogit,values[start+c].toDouble())
                var sum=0.0
                for(c in 0 until channels) {
                    val e=exp(values[start+c].toDouble()-maxLogit)
                    values[start+c]=e.toFloat()
                    sum+=e
                }
                require(sum.isFinite() && sum>0)
                for(c in 0 until channels) values[start+c]=(values[start+c]/sum).toFloat()
            }
        }
        return values
    }

    private fun prepare(context: Context, args: Map<*, *>, detect: Boolean): Map<String, Any> {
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
            val side=if(detect) 768 else SIDE
            val segSide=256
            val segImage=Bitmap.createScaledBitmap(crop,segSide,segSide,true)
            val segPixels=IntArray(segSide*segSide)
            try { segImage.getPixels(segPixels,0,segSide,0,0,segSide,segSide) }
            finally { if(segImage !== crop && segImage !== bitmap) segImage.recycle() }
            val seg=modelRun(context,"selfie_multiclass_256x256.tflite",
                "c6748b1253a99067ef71f7e26ca71096cd449baefa8f101900ea23016507e0e0",segPixels,segSide,6,true)
            val resized = Bitmap.createScaledBitmap(crop,side,side,true)
            val pixels = IntArray(side*side)
            try { resized.getPixels(pixels,0,side,0,0,side,side) }
            finally { if(resized !== crop && resized !== bitmap) resized.recycle(); if(crop !== bitmap) crop.recycle() }
            val channels=if(detect) 1 else 3
            val values=modelRun(context,if(detect) "skin-blemish-768-gpu.tflite" else "skin-smooth-512-gpu.tflite",
                if(detect) "8dce541ec9c75fec40e85433832b4c781b9b7d7f23dfcbc93635bd222fdccfc5" else SHA,
                pixels,side,channels)
            val map = ByteBuffer.allocate(side*side*channels*4).order(ByteOrder.LITTLE_ENDIAN)
            // Restrict to two feathered cheek regions using the actual landmark positions.
            // Excludes forehead, lips, eyes, nose center and outer face by design; no
            // guarantee for facial hair or jewellery. Reject uncertain geometry above.
            val centers = (0..1).map { k ->
                val direction = if(k==0) -1.0 else 1.0
                Pair((eyes[k].first+mouths[k].first)*.5 + direction*bw*.09,
                     eyes[k].second + (mouths[k].second-eyes[k].second)*.58)
            }
            var nonNeutral = 0
            val activeTiles=linkedSetOf<Pair<Int,Int>>()
            val fullW=if(detect) (args["width"] as Number).toInt() else bitmap.width
            val fullH=if(detect) (args["height"] as Number).toInt() else bitmap.height
            require(!detect || (fullW>=576 && fullH>=576)) { "Healing needs at least 576 pixels on both sides." }
            for (y in 0 until side) for (x in 0 until side) {
                val px = x0+(x+.5)*cw/side; val py = y0+(y+.5)*ch/side
                var weight = 0.0
                for (k in 0..1) {
                    val dx=(px-centers[k].first)/(bw*.15)
                    val dy=(py-centers[k].second)/(bh*.15)
                    val t=(1.0-dx*dx-dy*dy).coerceIn(0.0,1.0)
                    weight=max(weight,t*t*(3-2*t))
                }
                val sx=(x*segSide/side).coerceIn(0,segSide-1)
                val sy=(y*segSide/side).coerceIn(0,segSide-1)
                val k=(sy*segSide+sx)*6
                val skin=seg[k+3].toDouble()
                val competing=(0..5).filter { it!=3 }.maxOf { seg[k+it] }.toDouble()
                // Require high-confidence face skin. Geometry deliberately excludes
                // forehead, eyelids, lips and the central nose; permanent marks can still be detected.
                weight*=if(skin>competing) ((skin-.60)/.30).coerceIn(0.0,1.0) else 0.0
                for(c in 0 until channels) {
                    val v=values[(y*side+x)*channels+c]
                    require(v>=-0.01f && v<=1.01f) { "Invalid model output" }
                    if(detect) {
                        val alpha=(if(v>=.5f) 1.0 else if(v>=.35f) v.toDouble() else 0.0)*weight
                        val a=if(alpha>=.10) alpha.toFloat() else 0f
                        map.putFloat(a)
                        if(a>0) {
                            val fx=(px/bitmap.width*fullW).toInt().coerceIn(0,fullW-1)
                            val fy=(py/bitmap.height*fullH).toInt().coerceIn(0,fullH-1)
                            // A 768-grid cell can straddle a native tile edge. Include adjacent
                            // intersecting tiles so the mask is not silently truncated.
                            val dx=ceil(cw.toDouble()/side/bitmap.width*fullW).toInt()
                            val dy=ceil(ch.toDouble()/side/bitmap.height*fullH).toInt()
                            for(ty in (fy-dy).coerceAtLeast(0)/512..(fy+dy).coerceAtMost(fullH-1)/512)
                                for(tx in (fx-dx).coerceAtLeast(0)/512..(fx+dx).coerceAtMost(fullW-1)/512)
                                    activeTiles.add(Pair(tx*512,ty*512))
                        }
                    } else {
                        val blend=(.5+(v.coerceIn(0f,1f)-.5)*weight).toFloat()
                        if(abs(blend-.5f)>1e-4f) nonNeutral++
                        map.putFloat(blend)
                    }
                }
            }
            if(!detect) require(nonNeutral>0) { "No usable AI correction in selected face." }
            require(activeTiles.size<=16) { "Too many native patches for this test build. Try a smaller portrait." }
            val file=File(output)
            val tmp=File(output+".part")
            try { tmp.writeBytes(map.array()); check(tmp.renameTo(file)) { "Cannot save correction map" } }
            finally { tmp.delete() }
            val result=mutableMapOf<String,Any>("aiX" to x0.toDouble()/bitmap.width,"aiY" to y0.toDouble()/bitmap.height,
                         "aiW" to cw.toDouble()/bitmap.width,"aiH" to ch.toDouble()/bitmap.height)
            if(detect) result["tiles"]=activeTiles.map { (x,y) ->
                mapOf("x" to x,"y" to y,"w" to min(512,fullW-x),"h" to min(512,fullH-y),
                    "ox" to (x-32).coerceIn(0,fullW-576),"oy" to (y-32).coerceIn(0,fullH-576))
            }
            return result
        } finally { bitmap.recycle() }
    }

    /** Original Alibaba RetouchingNet. Input is a true 576px native-resolution crop,
     * not an enlarged preview. Only masked RGB deltas in a non-overlapping tile
     * are returned to the native encoder; unmasked original pixels remain untouched. */
    private fun healPatches(context: Context,args: Map<*, *>): Int {
        val width=(args["width"] as Number).toInt()
        val height=(args["height"] as Number).toInt()
        val rect=args["rect"] as Map<*, *>
        fun coord(key: String)=(rect[key] as Number).toDouble()
        val ax=coord("aiX"); val ay=coord("aiY"); val aw=coord("aiW"); val ah=coord("aiH")
        require(aw>0 && ah>0 && width>=576 && height>=576)
        val maskBytes=File(args["mask"] as String).readBytes()
        require(maskBytes.size==768*768*4)
        val mb=ByteBuffer.wrap(maskBytes).order(ByteOrder.LITTLE_ENDIAN)
        val mask=FloatArray(768*768) { mb.getFloat().also { require(it.isFinite() && it in 0f..1f) } }
        fun alpha(x: Int,y: Int): Float {
            val u=((x+.5)/width-ax)/aw
            val v=((y+.5)/height-ay)/ah
            if(u<0 || u>=1 || v<0 || v>=1) return 0f
            return mask[(v*768).toInt()*768+(u*768).toInt()]
        }
        val tiles=args["tiles"] as List<*>
        require(tiles.size in 1..16)
        val asset="grains/abpn-inpaint.onnx"
        val modelFile=File(context.cacheDir,"grains-abpn-inpaint.onnx")
        val expected=context.assets.open(asset+".sha256").bufferedReader().use { it.readText().trim() }
        fun checksum(f: File): String {
            val md=MessageDigest.getInstance("SHA-256")
            f.inputStream().use { input -> val buffer=ByteArray(65536); while(true) { val n=input.read(buffer); if(n<0) break; md.update(buffer,0,n) } }
            return md.digest().joinToString("") { "%02x".format(it.toInt() and 255) }
        }
        if(!modelFile.exists() || checksum(modelFile)!=expected) {
            val tmp=File(modelFile.path+".part")
            try {
                context.assets.open(asset).use { input -> tmp.outputStream().use { output -> input.copyTo(output) } }
                require(checksum(tmp)==expected) { "Inpainting weights failed checksum." }
                check(tmp.renameTo(modelFile)) { "Cannot cache inpainting weights" }
            } finally { tmp.delete() }
        }
        val env=OrtEnvironment.getEnvironment()
        val side=576; val n=side*side
        var changed=0
        OrtSession.SessionOptions().use { options ->
            options.setIntraOpNumThreads(4)
            options.setInterOpNumThreads(1)
            env.createSession(modelFile.absolutePath,options).use { session ->
                for(item in tiles) {
                    val t=item as Map<*, *>
                    fun num(k: String)=(t[k] as Number).toInt()
                    val x=num("x"); val y=num("y"); val w=num("w"); val h=num("h"); val ox=num("ox"); val oy=num("oy")
                    require(w in 1..512 && h in 1..512 && x>=ox && y>=oy && x+w<=ox+side && y+h<=oy+side && x+w<=width && y+h<=height)
                    val source=File(t["raw"] as String).readBytes()
                    require(source.size==n*3)
                    val a=FloatArray(n) { i -> alpha(ox+i%side,oy+i/side) }
                    val keep=FloatArray(n) { 1-a[it] }
                    val image=FloatArray(n*3) { i -> (((source[(i%n)*3+i/n].toInt() and 255)/127.5f)-1)*keep[i%n] }
                    val delta=ByteBuffer.allocate(w*h*3*2).order(ByteOrder.LITTLE_ENDIAN)
                    OnnxTensor.createTensor(env,FloatBuffer.wrap(image),longArrayOf(1,3,576,576)).use { itImage ->
                        OnnxTensor.createTensor(env,FloatBuffer.wrap(keep),longArrayOf(1,1,576,576)).use { itMask ->
                            session.run(mapOf("image" to itImage,"mask" to itMask)).use { result ->
                                val out=result[0] as OnnxTensor
                                require(out.info.shape.contentEquals(longArrayOf(1,3,576,576))) { "Unexpected inpaint shape" }
                                val buf=out.floatBuffer
                                for(py in y until y+h) for(px in x until x+w) {
                                    val j=(py-oy)*side+px-ox
                                    for(c in 0..2) {
                                        val v=buf.get(c*n+j)
                                        require(v.isFinite() && v>=-1.01f && v<=1.01f) { "Invalid inpaint result" }
                                        val original=source[j*3+c].toInt() and 255
                                        val d=((v.coerceIn(-1f,1f)+1)*127.5f-original)*a[j]
                                        val q=d.roundToInt().coerceIn(-255,255)
                                        if(q!=0) changed++
                                        delta.putShort(q.toShort())
                                    }
                                }
                            }
                        }
                    }
                    val target=File(t["path"] as String)
                    val tmp=File(target.path+".part")
                    try { tmp.writeBytes(delta.array()); check(tmp.renameTo(target)) }
                    finally { tmp.delete() }
                }
            }
        }
        return changed
    }
}
