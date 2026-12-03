// SPDX-License-Identifier: Apache-2.0
import 'dart:async';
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
  ui.Image? _before,_after;
  Uint8List? _previewPixels;
  Timer? _previewTimer;
  bool _rendering=false;
  int _revision=0,_renderedRevision=0,_photoEpoch=0;
  int _w=0,_h=0;
  double _smooth=0,_dodge=0,_texture=0,_grain=0,_size=1,_radius=.22;
  double _x=.5,_y=.5;
  int _target=0;
  bool _local=true,_original=false,_busy=false;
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
    _previewTimer?.cancel();
    _photoEpoch++;
    _before?.dispose();
    _after?.dispose();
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
      try {
        final data=await image.toByteData(format:ui.ImageByteFormat.rawRgba);
        if(data==null) throw StateError('Pixel decoding failed');
        bytes=data.buffer.asUint8List(data.offsetInBytes,data.lengthInBytes);
      } catch(_) { image.dispose(); rethrow; }
      if(!mounted) { image.dispose(); return; }
      final old=_dir, previousBefore=_before, previousAfter=_after;
      _previewTimer?.cancel();
      _photoEpoch++;
      setState((){_dir=temp;_path=path;_before=image;_after=null;_previewPixels=bytes;_w=w;_h=h;
        _smooth=0;_dodge=0;_texture=0;_grain=0;_size=1;_radius=.22;_x=.5;_y=.5;
        _target=0;_local=true;_original=false;_revision=0;_renderedRevision=0;});
      _disposeAfterFrame(previousBefore);
      _disposeAfterFrame(previousAfter);
      temp=null;
      if(old!=null) { try { await old.delete(recursive:true); } on FileSystemException { } }
    } catch(e) {
      if(mounted) setState(()=>_error='Could not open photo: $e');
    } finally {
      if(temp!=null) { try { await temp.delete(recursive:true); } on FileSystemException { } }
      if(mounted) { setState(()=>_busy=false); _schedulePreview(); }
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
      final ratio=preview ? math.min(1.0,1000/math.max(w,h)) : 1.0;
      codec=await desc.instantiateCodec(targetWidth:math.max(1,(w*ratio).round()),targetHeight:math.max(1,(h*ratio).round()));
      return (await codec.getNextFrame()).image;
    } finally {codec?.dispose();desc?.dispose();buffer.dispose();}
  }

  void _disposeAfterFrame(ui.Image? image) {
    if(image!=null) WidgetsBinding.instance.addPostFrameCallback((_)=>image.dispose());
  }

  // Coalesce rapid slider input. Never run two preview workers simultaneously.
  // Full-size exports continue to use the existing native engine.
  void _schedulePreview({bool immediate=false}) {
    if(!mounted || _busy || _previewPixels==null || _revision==_renderedRevision || _rendering) return;
    if(!immediate && (_previewTimer?.isActive ?? false)) return;
    _previewTimer?.cancel();
    _previewTimer=Timer(immediate?Duration.zero:const Duration(milliseconds:90),_refreshPreview);
  }

  Future<void> _refreshPreview() async {
    final rgba=_previewPixels;
    if(!mounted || _busy || _rendering || rgba==null || _revision==_renderedRevision) return;
    final epoch=_photoEpoch, revision=_revision, w=_w,h=_h;
    final input=(rgba:rgba,width:w,height:h,
      smooth:_smooth,dodge:_dodge,texture:_texture,grain:_grain,grainSize:_size,
      grainTarget:_target,local:_local,x:_x,y:_y,radius:_radius);
    setState(()=>_rendering=true);
    ui.Image? result;
    bool failed=false;
    try {
      final pixels=await compute(refineRetouch,input);
      if(!mounted || epoch!=_photoEpoch) return;
      final buffer=await ui.ImmutableBuffer.fromUint8List(pixels);
      ui.ImageDescriptor? desc;
      ui.Codec? codec;
      try {
        desc=ui.ImageDescriptor.raw(buffer,width:w,height:h,pixelFormat:ui.PixelFormat.rgba8888);
        codec=await desc.instantiateCodec();
        result=(await codec.getNextFrame()).image;
      } finally {codec?.dispose();desc?.dispose();buffer.dispose();}
      if(!mounted || epoch!=_photoEpoch) return;
      final previous=_after;
      setState((){_after=result;_renderedRevision=revision;_error=null;});
      result=null;
      _disposeAfterFrame(previous);
    } catch(e) {
      failed=true;
      if(mounted && epoch==_photoEpoch) setState(()=>_error='Preview failed: $e');
    } finally {
      result?.dispose();
      if(mounted) {
        setState(()=>_rendering=false);
        if(!failed || epoch!=_photoEpoch || revision!=_revision) _schedulePreview(immediate:true);
      }
    }
  }

  Future<void> _export({bool jpeg=false}) async {
    if(_path==null || _busy) return;
    setState((){_busy=true;_error=null;});
    File? export;
    try {
      final platform=ref.read(platformApiProvider);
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
    } catch(e) {
      if(mounted) setState(()=>_error='Processing failed: $e');
    } finally {
      if(export!=null) {try {await export.delete();} on FileSystemException {}}
      if(mounted) { setState(()=>_busy=false); _schedulePreview(); }
    }
  }
  void _change(VoidCallback f) {
    setState((){f();_revision++;_original=false;});
    _schedulePreview();
  }
  Widget _slider(String label,double value,ValueChanged<double> update,{double min=0,double max=1,int divisions=100}) =>
    Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Text('$label  ${(value*100).round()}'),
      Slider(value:value,min:min,max:max,divisions:divisions,onChanged:_busy?null:(v)=>_change(()=>update(v)),onChangeEnd:_busy?null:(_)=>_schedulePreview(immediate:true)),
    ]);
  @override
  Widget build(BuildContext context) {
    return PopScope(canPop:!_busy,child:Scaffold(
      appBar:AppBar(title:const Text('grains.',style:TextStyle(fontFamily:'serif',fontSize:28)),actions:[
        IconButton(tooltip:'Open photo',onPressed:_busy?null:_pick,icon:const Icon(Icons.add_photo_alternate_outlined)),
      ]),
      body:SafeArea(top:false,child:LayoutBuilder(builder:(context,limits) {
        if(_before==null) return ListView(padding:const EdgeInsets.all(16),children:[
          if(_busy) const LinearProgressIndicator(),
          if(_error!=null) Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error)),
          const SizedBox(height:50),
          const Text('Import a photograph to retouch',textAlign:TextAlign.center),
          const SizedBox(height:16),
          FilledButton(onPressed:_busy?null:_pick,child:const Text('Choose photo')),
        ]);
        final previewHeight=math.min(340.0,limits.maxHeight*.40);
        return Column(children:[
          if(_busy) const LinearProgressIndicator(),
          SizedBox(height:previewHeight,width:double.infinity,child:LayoutBuilder(builder:(context,c) {
            final aspect=_w/_h;
            final width=math.min(c.maxWidth,c.maxHeight*aspect);
            final height=width/aspect;
            return Center(child:SizedBox(width:width,height:height,child:GestureDetector(
              onTapDown:(!_local||_busy)?null:(d)=>_change((){
                _x=(d.localPosition.dx/width).clamp(0.0,1.0).toDouble();
                _y=(d.localPosition.dy/height).clamp(0.0,1.0).toDouble();
              }),
              child:Stack(fit:StackFit.expand,children:[
                RawImage(image:_original?_before:(_after??_before),fit:BoxFit.fill),
                if(_local && !_original) IgnorePointer(child:CustomPaint(painter:_AreaPainter(_x,_y,_radius))),
              ]),
            )));
          })),
          Padding(padding:const EdgeInsets.symmetric(horizontal:16),child:Row(children:[
            TextButton(onPressed:_busy?null:()=>setState(()=>_original=!_original),child:Text(_original?'Show retouch':'Show original')),
            const Spacer(),
            if(_rendering && !_original) const SizedBox(width:14,height:14,child:CircularProgressIndicator(strokeWidth:1.5)),
            const SizedBox(width:8),
            Text(_original?'Original':_rendering?'Updating':'Live preview'),
          ])),
          const Divider(height:1),
          Expanded(child:ListView(padding:const EdgeInsets.fromLTRB(16,8,16,8),children:[
            if(_error!=null) Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error)),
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
          ])),
          const Divider(height:1),
          Padding(padding:const EdgeInsets.fromLTRB(16,8,16,8),child:Row(children:[
            Expanded(child:FilledButton(onPressed:_busy?null:()=>_export(jpeg:true),child:const Text('Export JPEG'))),
            const SizedBox(width:8),
            Expanded(child:OutlinedButton(onPressed:_busy?null:()=>_export(),child:const Text('Export PNG'))),
          ])),
          const Padding(padding:EdgeInsets.only(bottom:8),child:Text('Original size · JPEG 100 · PNG lossless',style:TextStyle(fontSize:11))),
        ]);
      })),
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
