import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:share_plus/share_plus.dart' as share;

class UpscalePage extends StatefulWidget {
  const UpscalePage({super.key});
  @override
  State<UpscalePage> createState()=>_UpscalePageState();
}
class _UpscalePageState extends State<UpscalePage> {
  Directory? _dir;
  File? _input,_output;
  int _scale=2;
  bool _busy=false,_original=false;
  String? _error,_dimensions;
  Future<void> _pick() async {
    setState((){_busy=true;_error=null;});
    Directory? temp;
    try {
      final selected=await ImagePicker().pickImage(source:ImageSource.gallery,requestFullMetadata:false);
      if(selected==null)return;
      temp=await Directory.systemTemp.createTemp('refine-upscale-');
      final file=await File(selected.path).copy('${temp.path}/source');
      if(!mounted)return;
      final old=_dir;
      setState((){_dir=temp;_input=file;_output=null;_dimensions=null;_original=false;});
      temp=null;
      if(old!=null){try{await old.delete(recursive:true);}on FileSystemException{}}
    }catch(e){if(mounted)setState(()=>_error='$e');}
    finally{if(temp!=null){try{await temp.delete(recursive:true);}on FileSystemException{}}if(mounted)setState(()=>_busy=false);}
  }
  Future<void> _run() async {
    if(_input==null||_busy)return;
    setState((){_busy=true;_error=null;_output=null;_dimensions=null;});
    final out=File('${_dir!.path}/REFINE_${_scale}x_${DateTime.now().millisecondsSinceEpoch}.png');
    try {
      final size=await const MethodChannel('com.colourstore.refine/native').invokeMapMethod<String,dynamic>('upscale',{'input':_input!.path,'output':out.path,'scale':_scale});
      if(size==null||!await out.exists())throw StateError('No AI output produced');
      if(mounted)setState((){_output=out;_dimensions='${size['width']} × ${size['height']}';_original=false;});
    }catch(e){if(mounted)setState(()=>_error='$e');try{await out.delete();}on FileSystemException{}}
    finally{if(mounted)setState(()=>_busy=false);}
  }
  Future<void> _export() async {
    final f=_output;if(f==null||_busy)return;
    setState(()=>_busy=true);
    try{
      final box=context.findRenderObject() as RenderBox?;
      await share.SharePlus.instance.share(share.ShareParams(files:[share.XFile(f.path,mimeType:'image/png')],sharePositionOrigin:box==null?const Rect.fromLTWH(0,0,1,1):box.localToGlobal(Offset.zero)&box.size));
    }catch(e){if(mounted)setState(()=>_error='$e');}
    finally{if(mounted)setState(()=>_busy=false);}
  }
  @override
  void dispose(){
    final dir=_dir;if(dir!=null&&!_busy){dir.delete(recursive:true).catchError((Object _)=>dir);}
    super.dispose();
  }
  @override
  Widget build(BuildContext context){
    final photo=_original?_input:(_output??_input);
    return PopScope(canPop:!_busy,child:Scaffold(
      appBar:AppBar(title:const Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[Text('REFINE',style:TextStyle(letterSpacing:5,fontWeight:FontWeight.w700,fontSize:22)),Text('BY COLOUR STORE',style:TextStyle(letterSpacing:1.1,fontSize:9,color:Color(0xFFB7B7B7)))])),
      body:ListView(padding:const EdgeInsets.all(20),children:[
        const Text('ENHANCE',style:TextStyle(letterSpacing:3,fontSize:13)),
        const SizedBox(height:8),
        const Text('AI Upscale',style:TextStyle(fontSize:28,fontWeight:FontWeight.w500)),
        const Text('Real-ESRGAN · Core ML · On-device'),
        const SizedBox(height:18),
        if(_busy)const LinearProgressIndicator(),
        if(_error!=null)Padding(padding:const EdgeInsets.symmetric(vertical:12),child:Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error))),
        if(photo!=null)Container(height:300,color:const Color(0xFF171717),child:InteractiveViewer(child:Image.file(photo,fit:BoxFit.contain,cacheWidth:1400,key:ValueKey(photo.path)))),
        if(_output!=null)Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[Text(_dimensions??''),TextButton(onPressed:_busy?null:()=>setState(()=>_original=!_original),child:Text(_original?'Show enhanced':'Show original'))]),
        const SizedBox(height:16),
        OutlinedButton.icon(onPressed:_busy?null:_pick,icon:const Icon(Icons.add_photo_alternate_outlined),label:Text(_input==null?'Choose photo':'Change photo')),
        const SizedBox(height:16),
        SegmentedButton<int>(segments:const [ButtonSegment(value:2,label:Text('2×')),ButtonSegment(value:4,label:Text('4×'))],selected:{_scale},onSelectionChanged:_busy?null:(v)=>setState(()=>_scale=v.single)),
        const SizedBox(height:16),
        FilledButton(onPressed:_busy||_input==null?null:_run,child:const Text('Enhance photo')),
        if(_output!=null)OutlinedButton(onPressed:_busy?null:_export,child:const Text('Export PNG')),
        const SizedBox(height:16),
        const Text('Experimental: photos up to 1 MP. 2× uses 4× AI inference followed by downsampling. AI may invent detail. PNG output uses sRGB and does not retain original metadata.'),
      ]),
    ));
  }
}
