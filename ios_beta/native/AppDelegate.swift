import Flutter
import UIKit
import CoreML
import Vision
import ImageIO
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let worker = DispatchQueue(label: "com.colourstore.refine.processing", qos: .userInitiated)
  private let upscaler = RefineUpscaler()
  override func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
  func didInitializeImplicitFlutterEngine(_ bridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: bridge.pluginRegistry)
    guard let registrar = bridge.pluginRegistry.registrar(forPlugin: "RefineNative") else { return }
    let channel = FlutterMethodChannel(name: "com.colourstore.refine/native", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code:"engine",message:"Engine unavailable",details:nil));return }
      switch call.method {
      case "faces":
        guard let bytes = call.arguments as? FlutterStandardTypedData else { result(FlutterError(code:"input",message:"Invalid preview",details:nil));return }
        self.worker.async {
          do {
            let request = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(data:bytes.data,orientation:.up).perform([request])
            let faces = (request.results ?? []).map(\.boundingBox).sorted { $0.width*$0.height > $1.width*$1.height }
            let regions = faces.map { ["x":Double($0.minX),"y":Double(1-$0.maxY),"w":Double($0.width),"h":Double($0.height)] }
            DispatchQueue.main.async { result(regions) }
          } catch { DispatchQueue.main.async { result(FlutterError(code:"vision",message:error.localizedDescription,details:nil)) } }
        }
      case "upscale":
        guard let args = call.arguments as? [String:Any], let path = args["input"] as? String,
              let output = args["output"] as? String, let scale = args["scale"] as? Int, [2,4].contains(scale) else {
          result(FlutterError(code:"input",message:"Invalid upscale request",details:nil));return
        }
        self.worker.async {
          do {
            let size = try self.upscaler.run(input:URL(fileURLWithPath:path), output:URL(fileURLWithPath:output), scale:scale)
            DispatchQueue.main.async { result(["width":size.0,"height":size.1]) }
          } catch { DispatchQueue.main.async { result(FlutterError(code:"upscale",message:error.localizedDescription,details:nil)) } }
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }
}

private struct RefineFailure: LocalizedError {
  let message: String
  init(_ message:String) { self.message=message }
  var errorDescription:String? {message}
}

private final class RefineUpscaler {
  private var cached: MLModel?
  private func load() throws -> MLModel {
    if let cached = cached {return cached}
    guard let path = Bundle.main.url(forResource:"Frameworks",withExtension:nil) ?? Optional(Bundle.main.bundleURL.appendingPathComponent("Frameworks")) else {throw RefineFailure("App resources missing")}
    let root = path.appendingPathComponent("App.framework/flutter_assets/assets/models/RealESRGAN-x4plus.mlmodelc")
    guard FileManager.default.fileExists(atPath:root.path) else {throw RefineFailure("Verified Core ML model not bundled")}
    let cfg=MLModelConfiguration()
    cfg.computeUnits = .all
    let model=try MLModel(contentsOf:root,configuration:cfg)
    cached=model
    return model
  }
  private func read(_ a:MLMultiArray,_ index:Int)->Float {
    switch a.dataType {
    case .float16:return Float(a.dataPointer.assumingMemoryBound(to:Float16.self)[index])
    case .float32:return a.dataPointer.assumingMemoryBound(to:Float.self)[index]
    case .double:return Float(a.dataPointer.assumingMemoryBound(to:Double.self)[index])
    default:return .nan
    }
  }
  private func write(_ a:MLMultiArray,_ index:Int,_ value:Float) {
    switch a.dataType {
    case .float16:a.dataPointer.assumingMemoryBound(to:Float16.self)[index]=Float16(value)
    case .float32:a.dataPointer.assumingMemoryBound(to:Float.self)[index]=value
    case .double:a.dataPointer.assumingMemoryBound(to:Double.self)[index]=Double(value)
    default:break
    }
  }
  private func supported(_ a:MLMultiArrayDataType)->Bool {a == .float16 || a == .float32 || a == .double}
  private func rgb(_ image:CGImage)throws->[UInt8] {
    var pixels=[UInt8](repeating:0,count:image.width*image.height*4)
    let ok=pixels.withUnsafeMutableBytes { raw -> Bool in
      guard let space=CGColorSpace(name:CGColorSpace.sRGB),let ctx=CGContext(data:raw.baseAddress,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {return false}
      ctx.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
      return true
    }
    guard ok else {throw RefineFailure("Image decode failed")}
    return pixels
  }
  private func image(_ pixels:[UInt8],_ w:Int,_ h:Int)throws->CGImage {
    guard let space=CGColorSpace(name:CGColorSpace.sRGB),let provider=CGDataProvider(data:Data(pixels) as CFData),
          let img=CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,space:space,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else {throw RefineFailure("Output allocation failed")}
    return img
  }
  func run(input:URL,output:URL,scale:Int)throws->(Int,Int) {
    guard let source=CGImageSourceCreateWithURL(input as CFURL,nil),
          let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
          let pw=props[kCGImagePropertyPixelWidth] as? Int,let ph=props[kCGImagePropertyPixelHeight] as? Int,
          pw>0,ph>0,pw<=4096,ph<=4096,pw*ph<=1_000_000 else {throw RefineFailure("Initial AI upscale supports input up to 1 megapixel. Choose a small photo or crop.")}
    let opts:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(pw,ph)]
    guard let original=CGImageSourceCreateThumbnailAtIndex(source,0,opts as CFDictionary) else {throw RefineFailure("Unsupported image")}
    let w=original.width,h=original.height,ow=w*4,oh=h*4
    let pixels=try rgb(original)
    for i in stride(from:3,to:pixels.count,by:4) {if pixels[i] != 255 {throw RefineFailure("Transparent images are not supported in this beta")}}
    let model=try load()
    guard model.modelDescription.inputDescriptionsByName.count==1,
          let (name,desc)=model.modelDescription.inputDescriptionsByName.first,
          let con=desc.multiArrayConstraint,supported(con.dataType) else {throw RefineFailure("Unsupported model input")}
    let shape=con.shape.map(\.intValue)
    guard (shape.count==3 || shape.count==4),shape[shape.count-3]==3,(shape.count==3 || shape[0]==1) else {throw RefineFailure("Expected RGB CHW model")}
    let th=shape[shape.count-2],tw=shape[shape.count-1],pad=16
    guard tw>2*pad,th>2*pad,tw<=256,th<=256 else {throw RefineFailure("Unsupported model tile size")}
    let stepX=tw-2*pad,stepY=th-2*pad
    var dst=[UInt8](repeating:255,count:ow*oh*4)
    let inputArray=try MLMultiArray(shape:con.shape,dataType:con.dataType)
    let istr=inputArray.strides.map(\.intValue),rank=shape.count
    for y in stride(from:0,to:h,by:stepY) {
      for x in stride(from:0,to:w,by:stepX) {
        try autoreleasepool {
          for yy in 0..<th {for xx in 0..<tw {
            let sy=max(0,min(h-1,y+yy-pad)),sx=max(0,min(w-1,x+xx-pad))
            let pi=(sy*w+sx)*4
            for c in 0..<3 {
              write(inputArray,c*istr[rank-3]+yy*istr[rank-2]+xx*istr[rank-1],Float(pixels[pi+c])/255)
            }
          }}
          let features=try MLDictionaryFeatureProvider(dictionary:[name:inputArray])
          let prediction=try model.prediction(from:features)
          guard let outputName=prediction.featureNames.first, prediction.featureNames.count==1,
                let arr=prediction.featureValue(for:outputName)?.multiArrayValue,supported(arr.dataType) else {throw RefineFailure("Unsupported model output")}
          let sh=arr.shape.map(\.intValue),st=arr.strides.map(\.intValue),r=sh.count
          guard (r==3 || r==4),sh[r-3]==3,(r==3 || sh[0]==1),sh[r-2]==th*4,sh[r-1]==tw*4 else {throw RefineFailure("Model did not return true 4x RGB")}
          let cw=min(stepX,w-x)*4,ch=min(stepY,h-y)*4
          for yy in 0..<ch {for xx in 0..<cw {
            let di=((y*4+yy)*ow+x*4+xx)*4
            for c in 0..<3 {
              let v=read(arr,c*st[r-3]+(yy+pad*4)*st[r-2]+(xx+pad*4)*st[r-1])
              guard v.isFinite else {throw RefineFailure("Invalid model result")}
              dst[di+c]=UInt8((max(0,min(1,v))*255).rounded())
            }
          }}
        }
      }
    }
    var result=try image(dst,ow,oh)
    let fw=w*scale,fh=h*scale
    if scale==2 {
      guard let space=CGColorSpace(name:CGColorSpace.sRGB),let ctx=CGContext(data:nil,width:fw,height:fh,bitsPerComponent:8,bytesPerRow:fw*4,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {throw RefineFailure("Resize allocation failed")}
      ctx.interpolationQuality = .high
      ctx.draw(result,in:CGRect(x:0,y:0,width:fw,height:fh))
      guard let down=ctx.makeImage() else {throw RefineFailure("Resize failed")}
      result=down
    }
    guard let encoder=CGImageDestinationCreateWithURL(output as CFURL,UTType.png.identifier as CFString,1,nil) else {throw RefineFailure("Export failed")}
    CGImageDestinationAddImage(encoder,result,nil)
    guard CGImageDestinationFinalize(encoder) else {throw RefineFailure("PNG export failed")}
    return (fw,fh)
  }
}
