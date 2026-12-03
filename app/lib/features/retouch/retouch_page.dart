// SPDX-License-Identifier: Apache-2.0
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../bootstrap/engine.dart';
import '../../bootstrap/settings.dart';
import 'retouch_engine.dart';

class RetouchPage extends ConsumerStatefulWidget {
  const RetouchPage({super.key, this.input});
  final String? input;
  @override
  ConsumerState<RetouchPage> createState()=>_RetouchPageState();
}

class _RetouchPageState extends ConsumerState<RetouchPage> {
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
  void initState() {
    super.initState();
    if(widget.input != null) WidgetsBinding.instance.addPostFrameCallback((_) {
      if(mounted) _pick(source:widget.input);
    });
  }

  @override
  void dispose() {
    final d=_dir;
    if(d!=null && !_busy) { d.delete(recursive:true).catchError((Object _) => d); }
    super.dispose();
  }

  Future<void> _pick({String? source}) async {
    setState((){_busy=true;_error=null;});
    Directory? temp;
    try {
      final platform=ref.read(platformApiProvider);
      final dirs=await platform.getDirs();
      temp=await Directory(dirs.cache).createTemp('refine-retouch-');
      final String path;
      if(source != null) {
        path=(await File(source).copy('${temp.path}/source_image')).path;
      } else {
        final picked=await platform.pickImages(temp.path,1);
        if(picked.images.isEmpty) return;
        path=picked.images.first.path;
      }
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
      if(w*h>100000000) throw StateError('Retouch currently supports photos up to 100 MP.');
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

  Future<void> _process({required bool save, bool jpeg=false}) async {
    if(_path==null || _busy) return;
    setState((){_busy=true;_error=null;});
    File? export;
    try {
      final platform=ref.read(platformApiProvider);
      if(save) {
        final settings=await ref.read(settingsProvider.future);
        final engine=await ref.read(engineProvider.future);
        final name='Grains_Retouch_${DateTime.now().millisecondsSinceEpoch}.${jpeg?'jpg':'png'}';
        export=File('${_dir!.path}/$name');
        await engine.native.retouchOriginal(_path!,export.path,{
          'smooth':_smooth,'dodge':_dodge,'texture':_texture,'grain':_grain,
          'grainSize':_size,'grainTarget':_target,'local':_local,
          'x':_x,'y':_y,'radius':_radius,'quality':100,
          'format':jpeg?'jpeg':'png','keepGps':settings.keepGps,'aiMarker':settings.aiMarker,
        });
        if(!mounted) return;
        final uri=await platform.saveToFile(export.path,name,jpeg?'image/jpeg':'image/png');
        if(mounted && uri!=null) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Full-size retouched copy saved')));
      } else {
        final png=await _render(true);
        if(mounted) setState((){_after=png;_dirty=false;_original=false;});
      }
    } catch(e) {
      if(mounted) setState(()=>_error='Processing failed: $e');
    } finally {
      if(export!=null) {try {await export.delete();} on FileSystemException {}}
      if(mounted) setState(()=>_busy=false);
    }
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
      appBar:AppBar(title:const Text('grains.',style:TextStyle(fontFamily:'serif',fontSize:28)),actions:[
        IconButton(tooltip:'Open photo',onPressed:_busy?null:_pick,icon:const Icon(Icons.add_photo_alternate_outlined)),
      ]),
      body:ListView(padding:const EdgeInsets.all(16),children:[
        if(_busy) const LinearProgressIndicator(),
        if(_error!=null) Padding(padding:const EdgeInsets.all(8),child:Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error))),
        if(_before==null) ...[
          const SizedBox(height:50),
          const Text('Import a photograph to retouch',textAlign:TextAlign.center),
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
          if(_local) _slider('Area radius',_radius,(v)=>_radius=v,min:.05,max:.8),
          const Divider(),
          const Text('RETOUCH',style:TextStyle(letterSpacing:2,fontWeight:FontWeight.w600)),
          _slider('Skin tone',_smooth,(v)=>_smooth=v),
          _slider('Dodge & burn',_dodge,(v)=>_dodge=v,min:-1,max:1),
          const Divider(),
          const Text('TEXTURE',style:TextStyle(letterSpacing:2,fontWeight:FontWeight.w600)),
          _slider('Texture',_texture,(v)=>_texture=v,min:-1,max:1),
          _slider('Film grain',_grain,(v)=>_grain=v),
          _slider('Grain size',_size,(v)=>_size=v,min:.5,max:3,divisions:25),
          DropdownButton<int>(value:_target,isExpanded:true,onChanged:_busy?null:(v){if(v!=null)_change(()=>_target=v);},items:const [
            DropdownMenuItem(value:0,child:Text('Grain: balanced')),
            DropdownMenuItem(value:1,child:Text('Grain: shadows')),
            DropdownMenuItem(value:2,child:Text('Grain: midtones')),
            DropdownMenuItem(value:3,child:Text('Grain: highlights')),
          ]),
          FilledButton(onPressed:_busy?null:()=>_process(save:false),child:const Text('Update preview')),
          FilledButton(onPressed:_busy?null:()=>_process(save:true,jpeg:true),child:const Text('Export JPEG · 100 quality')),
          OutlinedButton(onPressed:_busy?null:()=>_process(save:true),child:const Text('Export lossless PNG')),
          const Text('Original-size export · up to 100 MP, subject to device memory. Source ICC and supported EXIF retained when present. Preview is reduced only for display.'),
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
      Paint()..color=const Color(0xCCFFFFFF)..style=PaintingStyle.stroke..strokeWidth=1);
  }
  @override
  bool shouldRepaint(covariant _AreaPainter oldDelegate)=>x!=oldDelegate.x||y!=oldDelegate.y||radius!=oldDelegate.radius;
}
