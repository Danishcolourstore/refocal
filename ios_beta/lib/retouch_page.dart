// SPDX-License-Identifier: Apache-2.0
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:share_plus/share_plus.dart' as share;
import 'retouch_engine.dart';

class RetouchPage extends StatefulWidget {
  const RetouchPage({super.key});
  @override
  State<RetouchPage> createState()=>_RetouchPageState();
}

class _RetouchPageState extends State<RetouchPage> {
  String? _path;
  Directory? _dir;
  Uint8List? _before,_after;
  int _w=0,_h=0;
  double _smooth=0,_dodge=0,_texture=0,_grain=0,_size=1,_radius=.22;
  double _x=.5,_y=.5;
  int _target=0;
  bool _local=true,_original=false,_busy=false,_dirty=false;
  String? _error;

  @override
  void dispose() {
    final d=_dir;
    if(d!=null && !_busy) { d.delete(recursive:true).catchError((Object _) => d); }
    super.dispose();
  }

  Future<void> _pick() async {
    setState((){_busy=true;_error=null;});
    Directory? temp;
    try {
      final picked=await ImagePicker().pickImage(source:ImageSource.gallery,requestFullMetadata:false);
      if(picked==null) return;
      temp=await Directory.systemTemp.createTemp('refine-retouch-');
      final path=await File(picked.path).copy('${temp.path}/input_image').then((f)=>f.path);
      final image=await _decode(path,preview:true);
      late final Uint8List bytes;
      final w=image.width,h=image.height;
      try { bytes=await _png(image); } finally { image.dispose(); }
      if(!mounted) return;
      final old=_dir;
      setState((){_dir=temp;_path=path;_before=bytes;_after=bytes;_w=w;_h=h;
        _smooth=0;_dodge=0;_texture=0;_grain=0;_size=1;_radius=.22;_x=.5;_y=.5;
        _target=0;_local=true;_original=false;_dirty=false;});
      temp=null;
      if(old!=null) { try { await old.delete(recursive:true); } on FileSystemException { } }
    } catch(e) {
      if(mounted) setState(()=>_error='Could not open photo: $e');
    } finally {
      if(temp!=null) { try { await temp.delete(recursive:true); } on FileSystemException { } }
      if(mounted) setState(()=>_busy=false);
    }
  }

  Future<ui.Image> _decode(String path,{required bool preview}) async {
    final buffer=await ui.ImmutableBuffer.fromFilePath(path);
    ui.ImageDescriptor? desc;
    ui.Codec? codec;
    try {
      desc=await ui.ImageDescriptor.encoded(buffer);
      final w=desc.width,h=desc.height;
      if(w*h>12000000) throw StateError('This test version supports photos up to 12 megapixels.');
      final ratio=preview ? math.min(1.0,1400/math.max(w,h)) : 1.0;
      codec=await desc.instantiateCodec(targetWidth:math.max(1,(w*ratio).round()),targetHeight:math.max(1,(h*ratio).round()));
      return (await codec.getNextFrame()).image;
    } finally {codec?.dispose();desc?.dispose();buffer.dispose();}
  }

  Future<Uint8List> _png(ui.Image image) async {
    final data=await image.toByteData(format:ui.ImageByteFormat.png);
    if(data==null) throw StateError('PNG encoding failed');
    return data.buffer.asUint8List(data.offsetInBytes,data.lengthInBytes);
  }

  Future<Uint8List> _render(bool preview) async {
    final image=await _decode(_path!,preview:preview);
    final w=image.width,h=image.height;
    late final Uint8List rgba;
    try {
      final data=await image.toByteData(format:ui.ImageByteFormat.rawRgba);
      if(data==null) throw StateError('Pixel decoding failed');
      rgba=data.buffer.asUint8List(data.offsetInBytes,data.lengthInBytes);
    } finally { image.dispose(); }
    final pixels=await compute(refineRetouch, (rgba:rgba,width:w,height:h,
      smooth:_smooth,dodge:_dodge,texture:_texture,grain:_grain,grainSize:_size,
      grainTarget:_target,local:_local,x:_x,y:_y,radius:_radius));
    final buffer=await ui.ImmutableBuffer.fromUint8List(pixels);
    ui.ImageDescriptor? desc;
    ui.Codec? codec;
    try {
      desc=ui.ImageDescriptor.raw(buffer,width:w,height:h,pixelFormat:ui.PixelFormat.rgba8888);
      codec=await desc.instantiateCodec();
      final result=(await codec.getNextFrame()).image;
      try {return await _png(result);} finally {result.dispose();}
    } finally {codec?.dispose();desc?.dispose();buffer.dispose();}
  }

  Future<void> _process({required bool save}) async {
    if(_path==null || _busy) return;
    setState((){_busy=true;_error=null;});
    File? export;
    try {
      final png=await _render(!save);
      if(!mounted) return;
      if(save) {
        final name='REFINE_Retouch_${DateTime.now().millisecondsSinceEpoch}.png';
        export=File('${_dir!.path}/$name');
        await export.writeAsBytes(png,flush:true);
        final box=context.findRenderObject() as RenderBox?;
        await share.SharePlus.instance.share(share.ShareParams(
          files:[share.XFile(export.path,mimeType:'image/png')],
          sharePositionOrigin:box==null?const Rect.fromLTWH(0,0,1,1):box.localToGlobal(Offset.zero)&box.size,
        ));
        if(mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Export options closed')));
      } else {
        setState((){_after=png;_dirty=false;_original=false;});
      }
    } catch(e) {
      if(mounted) setState(()=>_error='Processing failed: $e');
    } finally {
      if(export!=null) {try {await export.delete();} on FileSystemException {}}
      if(mounted) setState(()=>_busy=false);
    }
  }
  Future<void> _findFace() async {
    if(_before==null || _busy) return;
    setState((){_busy=true;_error=null;});
    try {
      final faces=await const MethodChannel('com.colourstore.refine/native').invokeMethod<List<dynamic>>('faces',_before!);
      if(!mounted) return;
      if(faces==null || faces.isEmpty) {setState(()=>_error='No face found. Select an area manually.');return;}
      final f=Map<String,dynamic>.from(faces.first as Map);
      final x=(f['x'] as num).toDouble(), y=(f['y'] as num).toDouble();
      final w=(f['w'] as num).toDouble(), h=(f['h'] as num).toDouble();
      _change((){
        _local=true;
        _x=x+w/2;_y=y+h/2;
        _radius=(math.max(w*_w,h*_h)*.52/math.min(_w,_h)).clamp(.05,.8).toDouble();
      });
    } catch(e){if(mounted)setState(()=>_error='Face selection unavailable: $e');}
    finally {if(mounted)setState(()=>_busy=false);}
  }
  void _change(VoidCallback f) => setState((){f();_dirty=true;});
  Widget _slider(String label,double value,ValueChanged<double> update,{double min=0,double max=1,int divisions=100}) =>
    Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text('$label  ${(value*100).round()}'),
      Slider(value:value,min:min,max:max,divisions:divisions,onChanged:_busy?null:(v)=>_change(()=>update(v))),
    ]);
  @override
  Widget build(BuildContext context) {
    return PopScope(canPop:!_busy,child:Scaffold(
      appBar:AppBar(title:const Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[Text('REFINE',style:TextStyle(letterSpacing:5,fontWeight:FontWeight.w700,fontSize:22)),Text('BY COLOUR STORE',style:TextStyle(letterSpacing:1.1,fontSize:9,color:Color(0xFFB7B7B7)))]),actions:[
        IconButton(tooltip:'Open photo',onPressed:_busy?null:_pick,icon:const Icon(Icons.add_photo_alternate_outlined)),
      ]),
      body:ListView(padding:const EdgeInsets.all(16),children:[
        if(_busy) const LinearProgressIndicator(),
        if(_error!=null) Padding(padding:const EdgeInsets.all(8),child:Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error))),
        if(_before==null) ...[
          const SizedBox(height:50),
          const Text('Non-generative photo refinement',textAlign:TextAlign.center),
          const SizedBox(height:16),
          FilledButton(onPressed:_busy?null:_pick,child:const Text('Choose photo')),
        ] else ...[
          LayoutBuilder(builder:(context,c) {
            final aspect=_w/_h;
            final width=math.min(c.maxWidth,340*aspect);
            final height=width/aspect;
            return Center(child:SizedBox(width:width,height:height,child:GestureDetector(
              onTapDown:(!_local||_busy)?null:(d)=>_change((){
                _x=(d.localPosition.dx/width).clamp(0.0,1.0).toDouble();
                _y=(d.localPosition.dy/height).clamp(0.0,1.0).toDouble();
              }),
              child:Stack(fit:StackFit.expand,children:[
                Image.memory(_original?_before!:(_after??_before!),fit:BoxFit.fill,gaplessPlayback:true),
                if(_local && !_original) IgnorePointer(child:CustomPaint(painter:_AreaPainter(_x,_y,_radius))),
              ]),
            )));
          }),
          Row(mainAxisAlignment:MainAxisAlignment.spaceBetween,children:[
            TextButton(onPressed:_busy?null:()=>setState(()=>_original=!_original),child:Text(_original?'Show retouch':'Show original')),
            Text(_dirty?'Preview out of date':(_original?'Original':'Preview')),
          ]),
          SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('Selected area'),subtitle:const Text('Tap photo to move a feathered circle. Off applies globally.'),value:_local,onChanged:_busy?null:(v)=>_change(()=>_local=v)),
          OutlinedButton.icon(onPressed:_busy?null:_findFace,icon:const Icon(Icons.face_retouching_natural),label:const Text('Select largest face')),
          const Text('Face selection is a guide, not a skin mask. Adjust the circle to protect eyes, lips and hair.'),
          if(_local) _slider('Area radius',_radius,(v)=>_radius=v,min:.05,max:.8),
          const Divider(),
          const Text('RETOUCH',style:TextStyle(letterSpacing:2,fontWeight:FontWeight.w600)),
          _slider('Frequency separation — tone smoothing',_smooth,(v)=>_smooth=v),
          _slider('Dodge / burn',_dodge,(v)=>_dodge=v,min:-1,max:1),
          const Divider(),
          const Text('TEXTURE',style:TextStyle(letterSpacing:2,fontWeight:FontWeight.w600)),
          _slider('Microcontrast',_texture,(v)=>_texture=v,min:-1,max:1),
          _slider('Film grain',_grain,(v)=>_grain=v),
          _slider('Grain size',_size,(v)=>_size=v,min:.5,max:3,divisions:25),
          DropdownButton<int>(value:_target,isExpanded:true,onChanged:_busy?null:(v){if(v!=null)_change(()=>_target=v);},items:const [
            DropdownMenuItem(value:0,child:Text('Grain: balanced')),
            DropdownMenuItem(value:1,child:Text('Grain: shadows')),
            DropdownMenuItem(value:2,child:Text('Grain: midtones')),
            DropdownMenuItem(value:3,child:Text('Grain: highlights')),
          ]),
          FilledButton(onPressed:_busy?null:()=>_process(save:false),child:const Text('Update preview')),
          OutlinedButton(onPressed:_busy?null:()=>_process(save:true),child:const Text('Export full-resolution PNG')),
          const Text('Experimental: up to 12 MP; PNG does not preserve source metadata or ICC profile. Use a copy. Preview grain is approximate.'),
        ],
      ]),
    ));
  }
}

class _AreaPainter extends CustomPainter {
  const _AreaPainter(this.x,this.y,this.radius);
  final double x,y,radius;
  @override
  void paint(Canvas canvas,Size size) {
    canvas.drawCircle(Offset(x*size.width,y*size.height),radius*math.min(size.width,size.height),
      Paint()..color=const Color(0xCCD4C6AD)..style=PaintingStyle.stroke..strokeWidth=1);
  }
  @override
  bool shouldRepaint(covariant _AreaPainter oldDelegate)=>x!=oldDelegate.x||y!=oldDelegate.y||radius!=oldDelegate.radius;
}
