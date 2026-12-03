// SPDX-License-Identifier: Apache-2.0
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../bootstrap/engine.dart';
import '../../bootstrap/settings.dart';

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
  String? _proxyPath;
  String? _aiMap;
  String? _healedPath,_healedProxy,_healNotice;
  bool _healEnabled=false;
  String? get _activePath=>_healEnabled?_healedPath:_path;
  String? get _activeProxy=>_healEnabled?_healedProxy:_proxyPath;
  Map<String,double> _aiRect={};
  static const _abpn=MethodChannel('colourstore/abpn');
  Map<String,Object?> get _skinOptions => _aiMap==null ? {'smooth':0.0} : {'smooth':0.0,'aiMap':_aiMap!,'aiStrength':_smooth,..._aiRect};
  Timer? _previewTimer;
  bool _rendering=false;
  int _revision=0,_renderedRevision=0,_photoEpoch=0;
  int _w=0,_h=0;
  double _smooth=0,_grain=0,_size=1,_radius=.22,_clean=0,_sharpen=0,_roughness=.5;
  int _tab=0;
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
    if(d!=null && !_busy && !_rendering) { d.delete(recursive:true).catchError((Object _) => d); }
    super.dispose();
  }

  Future<void> _pick({String? source}) async {
    if(_busy || _rendering) return;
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
      final engine=await ref.read(engineProvider.future);
      final proxy='${temp.path}/native-proxy.png';
      await engine.native.retouchOriginal(path,proxy,{'format':'png','proxyMaxSide':1000});
      final image=await _decode(proxy,preview:false);
      final w=image.width,h=image.height;
      if(!mounted) { image.dispose(); return; }
      final old=_dir, previousBefore=_before, previousAfter=_after;
      _previewTimer?.cancel();
      _photoEpoch++;
      setState((){_dir=temp;_path=path;_before=image;_after=null;_proxyPath=proxy;_w=w;_h=h;
        _aiMap=null;_aiRect={};_healedPath=null;_healedProxy=null;_healEnabled=false;_healNotice=null;_smooth=0;_clean=0;_sharpen=0;_grain=0;_size=1;_radius=.22;_roughness=.5;_x=.5;_y=.5;_tab=0;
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
  // Proxy and full-size export now call the same native retouch routine.
  // Scale-dependent grain and native-resolution inspection still need validation.
  void _schedulePreview({bool immediate=false}) {
    if(!mounted || _busy || _proxyPath==null || _revision==_renderedRevision || _rendering) return;
    if(!immediate && (_previewTimer?.isActive ?? false)) return;
    _previewTimer?.cancel();
    _previewTimer=Timer(immediate?Duration.zero:const Duration(milliseconds:90),_refreshPreview);
  }

  Future<void> _refreshPreview() async {
    final proxy=_activeProxy;
    if(!mounted || _busy || _rendering || proxy==null || _revision==_renderedRevision) return;
    final epoch=_photoEpoch, revision=_revision;
    final dir=_dir!;
    final output=File('${dir.path}/native-preview-$revision.png');
    final options=<String,dynamic>{
      ..._skinOptions,'clean':_clean,'sharpen':_sharpen,'roughness':_roughness,'grain':_grain,
      'grainSize':_size,'grainTarget':_target,'local':_local,
      'x':_x,'y':_y,'radius':_radius,'format':'png',
    };
    setState(()=>_rendering=true);
    ui.Image? result;
    bool failed=false;
    try {
      final engine=await ref.read(engineProvider.future);
      await engine.native.retouchOriginal(proxy,output.path,options);
      if(!mounted || epoch!=_photoEpoch) return;
      result=await _decode(output.path,preview:false);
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
      try {await output.delete();} on FileSystemException {}
      if(!mounted) {try {await dir.delete(recursive:true);} on FileSystemException {}}
      if(mounted) {
        setState(()=>_rendering=false);
        if(!failed || epoch!=_photoEpoch || revision!=_revision) _schedulePreview(immediate:true);
      }
    }
  }

  Future<void> _export({bool jpeg=false}) async {
    if(_path==null || _busy || _rendering) return;
    setState((){_busy=true;_error=null;});
    File? export;
    try {
      final platform=ref.read(platformApiProvider);
      final settings=await ref.read(settingsProvider.future);
        final engine=await ref.read(engineProvider.future);
        final name='Grains_Retouch_${DateTime.now().millisecondsSinceEpoch}.${jpeg?'jpg':'png'}';
        export=File('${_dir!.path}/$name');
        await engine.native.retouchOriginal(_activePath!,export.path,{
          ..._skinOptions,'clean':_clean,'sharpen':_sharpen,'roughness':_roughness,'grain':_grain,
          'grainSize':_size,'grainTarget':_target,'local':_local,
          'x':_x,'y':_y,'radius':_radius,'quality':100,
          'format':jpeg?'jpeg':'png','keepGps':settings.keepGps,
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
  Future<void> _prepareAI() async {
    if(!Platform.isAndroid || _proxyPath==null || _busy || _rendering) return;
    setState((){_busy=true;_error=null;});
    final dir=_dir!;
    final mapPath='${dir.path}/abpn-map.f32';
    try {
      final engine=await ref.read(engineProvider.future);
      final a=await engine.session.analyze(_proxyPath!);
      if(a.boxes.isEmpty || a.landmarks.isEmpty) throw StateError('No suitable face detected. Try a closer portrait.');
      final b=a.boxes.first;
      final rect=await _abpn.invokeMapMethod<String,dynamic>('prepare',{
        'input':_proxyPath!, 'output':mapPath,
        'box':b.toJson(), 'landmarks':a.landmarks.first,
      });
      if(rect==null || !await File(mapPath).exists()) throw StateError('No model result');
      final values=<String,double>{for(final k in ['aiX','aiY','aiW','aiH']) k:(rect[k] as num).toDouble()};
      if(!mounted)return;
      setState((){_aiMap=mapPath;_aiRect=values;_smooth=.4;_revision++;_original=false;});
    } catch(e) {
      if(mounted)setState(()=>_error='AI skin: $e');
    } finally {
      if(mounted){setState(()=>_busy=false);_schedulePreview(immediate:true);}
    }
  }
  Future<void> _heal() async {
    if(!Platform.isAndroid || _proxyPath==null || _path==null || _busy || _rendering) return;
    setState((){_busy=true;_error=null;_healNotice='Detecting blemishes locally…';});
    final dir=_dir!;
    final scratch=await dir.createTemp('heal-');
    try {
      final engine=await ref.read(engineProvider.future);
      final a=await engine.session.analyze(_proxyPath!);
      if(a.boxes.isEmpty || a.landmarks.isEmpty) throw StateError('No suitable face detected.');
      final full=await engine.session.analyze(_path!);
      final mask='${scratch.path}/mask.f32';
      final plan=await _abpn.invokeMapMethod<String,dynamic>('planHeal',{
        'input':_proxyPath!, 'output':mask, 'box':a.boxes.first.toJson(),
        'landmarks':a.landmarks.first, 'width':full.width,'height':full.height,
      });
      if(plan==null) throw StateError('No detection result');
      final tiles=(plan['tiles'] as List).map((v)=>Map<String,dynamic>.from(v as Map)).toList();
      if(tiles.isEmpty) {
        if(mounted)setState(()=>_healNotice='No confident blemishes detected in protected cheek areas.');
        return;
      }
      if(mounted)setState(()=>_healNotice='Preparing ${tiles.length} full-resolution AI healing patches…');
      for(var i=0;i<tiles.length;i++){
        final t=tiles[i], raw='${scratch.path}/raw-$i.rgb';
        t['raw']=raw;t['path']='${scratch.path}/delta-$i.i16';
        await engine.native.retouchOriginal(_path!,raw,{
          'format':'png','rawPatch':true,'inspectSide':576,
          'inspectX':((t['ox'] as num)+288)/(full.width-1),
          'inspectY':((t['oy'] as num)+288)/(full.height-1),
        });
      }
      final changed=await _abpn.invokeMethod<int>('healPatches',{
        'width':full.width,'height':full.height,'mask':mask,'rect':plan,'tiles':tiles,
      });
      if(changed==null || changed==0) {
        if(mounted)setState(()=>_healNotice='AI found no measurable corrections.');
        return;
      }
      final healed='${dir.path}/healed.png',proxy='${dir.path}/healed-proxy.png';
      final patches=[for(final t in tiles) {for(final key in ['x','y','w','h','path']) key:t[key]}];
      await engine.native.retouchOriginal(_path!,healed,{'format':'png','keepGps':true,'healPatches':patches});
      await engine.native.retouchOriginal(healed,proxy,{'format':'png','proxyMaxSide':1000});
      if(!mounted)return;
      setState((){_healedPath=healed;_healedProxy=proxy;_healEnabled=true;_revision++;_original=false;
        _healNotice='Healing applied · inspect at 100% and disable if any permanent marks change.';});
    } catch(e) {
      if(mounted)setState((){_error='AI healing: $e';_healNotice=null;});
    } finally {
      try {await scratch.delete(recursive:true);} on FileSystemException {}
      if(mounted){setState(()=>_busy=false);_schedulePreview(immediate:true);}
    }
  }
  Future<void> _inspect() async {
    if(_path==null || _busy || _rendering) return;
    final side=(MediaQuery.sizeOf(context).width*MediaQuery.devicePixelRatioOf(context)).floor().clamp(128,1024).toInt();
    final dpr=MediaQuery.devicePixelRatioOf(context);
    setState(()=>_busy=true);
    final base=_dir!.path;
    final before=File('$base/inspect-before.png'),after=File('$base/inspect-after.png');
    ui.Image? original,edited;
    try {
      final engine=await ref.read(engineProvider.future);
      final crop=<String,dynamic>{'format':'png','inspectSide':side,'inspectX':_x,'inspectY':_y};
      await engine.native.retouchOriginal(_path!,before.path,crop);
      await engine.native.retouchOriginal(_activePath!,after.path,{
        ...crop,..._skinOptions,'clean':_clean,'sharpen':_sharpen,'roughness':_roughness,
        'grain':_grain,'grainSize':_size,'grainTarget':_target,'local':_local,'x':_x,'y':_y,'radius':_radius,
      });
      final first=await _decode(before.path,preview:false);
      original=first;
      final second=await _decode(after.path,preview:false);
      edited=second;
      if(!mounted)return;
      bool showOriginal=false;
      await showDialog<void>(context:context,builder:(context)=>StatefulBuilder(builder:(context,setDialog)=>Dialog(
        backgroundColor:Colors.black,insetPadding:EdgeInsets.zero,
        child:Column(mainAxisSize:MainAxisSize.min,children:[
          const Padding(padding:EdgeInsets.all(12),child:Text('100% · full-resolution pixels')),
          Flexible(child:SingleChildScrollView(scrollDirection:Axis.horizontal,child:SingleChildScrollView(
            child:RawImage(image:showOriginal?first:second,width:first.width/dpr,height:first.height/dpr,fit:BoxFit.fill,filterQuality:FilterQuality.none),
          ))),
          Row(mainAxisAlignment:MainAxisAlignment.center,children:[
            TextButton(onPressed:()=>setDialog(()=>showOriginal=!showOriginal),child:Text(showOriginal?'Show edit':'Show original')),
            TextButton(onPressed:()=>Navigator.of(context).pop(),child:const Text('Close')),
          ]),
        ]),
      )));
    } catch(e) {
      if(mounted)setState(()=>_error='Inspection failed: $e');
    } finally {
      original?.dispose();edited?.dispose();
      for(final f in [before,after]){try{await f.delete();}on FileSystemException{}}
      if(mounted){setState(()=>_busy=false);_schedulePreview();}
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
    return PopScope(canPop:!_busy&&!_rendering,child:Scaffold(
      appBar:AppBar(title:const Text('grains.',style:TextStyle(fontFamily:'serif',fontSize:28)),actions:[
        IconButton(tooltip:'Open photo',onPressed:(_busy||_rendering)?null:_pick,icon:const Icon(Icons.add_photo_alternate_outlined)),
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
              onTapDown:_busy?null:(d)=>_change((){
                _x=(d.localPosition.dx/width).clamp(0.0,1.0).toDouble();
                _y=(d.localPosition.dy/height).clamp(0.0,1.0).toDouble();
              }),
              child:Stack(fit:StackFit.expand,children:[
                RawImage(image:_original?_before:(_after??_before),fit:BoxFit.fill),
              ]),
            )));
          })),
          Padding(padding:const EdgeInsets.symmetric(horizontal:16),child:Row(children:[
            TextButton(onPressed:_busy?null:()=>setState(()=>_original=!_original),child:Text(_original?'Show retouch':'Show original')),
            const Spacer(),
            if(_rendering && !_original) const SizedBox(width:14,height:14,child:CircularProgressIndicator(strokeWidth:1.5)),
            const SizedBox(width:8),
            Text(_original?'Original':_rendering?'Updating':'Preview'),
            TextButton(onPressed:(_busy||_rendering)?null:_inspect,child:const Text('100%')),
          ])),
          const Divider(height:1),
          Expanded(child:ListView(padding:const EdgeInsets.fromLTRB(16,8,16,8),children:[
            if(_error!=null) Text(_error!,style:TextStyle(color:Theme.of(context).colorScheme.error)),
            SegmentedButton<int>(segments:const [
              ButtonSegment(value:0,label:Text('Skin')),
              ButtonSegment(value:1,label:Text('Detail')),
              ButtonSegment(value:2,label:Text('Grain')),
            ],selected:{_tab},onSelectionChanged:_busy?null:(v)=>setState(()=>_tab=v.first)),
            const SizedBox(height:12),
            if(_tab==0)...[
              const Text('Experimental Alibaba AI · main face, cheek areas only. Inspect at 100% before saving.',style:TextStyle(fontSize:12,color:Colors.white70)),
              if(_aiMap==null) FilledButton(onPressed:(_busy||_rendering||!Platform.isAndroid)?null:_prepareAI,child:const Text('Analyse skin locally')),
              if(_aiMap!=null) _slider('AI skin strength',_smooth,(v)=>_smooth=v),
              const SizedBox(height:12),
              if(_healedPath==null) FilledButton.tonal(onPressed:(_busy||_rendering||!Platform.isAndroid)?null:_heal,child:const Text('Detect & heal blemishes')),
              if(_healedPath!=null) SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('AI blemish healing'),value:_healEnabled,onChanged:(_busy||_rendering)?null:(v)=>_change(()=>_healEnabled=v)),
              if(_healNotice!=null) Text(_healNotice!,style:const TextStyle(fontSize:12)),
              const Text('No whitening. Healing synthesises pixels only inside the detected mask. Makeup, jewellery and permanent mark protection require review.',style:TextStyle(fontSize:12,color:Colors.white70)),
            ],
            if(_tab==1)...[
              _slider('Colour noise',_clean,(v)=>_clean=v),
              _slider('Subtle sharpness',_sharpen,(v)=>_sharpen=v),
              const Text('Inspect at 100%. No generated facial detail.',style:TextStyle(fontSize:12,color:Colors.white70)),
            ],
            if(_tab==2)...[
              _slider('Amount',_grain,(v)=>_grain=v),
              _slider('Size',_size,(v)=>_size=v,min:.5,max:3,divisions:25),
              _slider('Roughness',_roughness,(v)=>_roughness=v),
              DropdownButton<int>(value:_target,isExpanded:true,onChanged:_busy?null:(v){if(v!=null)_change(()=>_target=v);},items:const [
                DropdownMenuItem(value:0,child:Text('Grain: balanced')),
                DropdownMenuItem(value:1,child:Text('Grain: shadows')),
                DropdownMenuItem(value:2,child:Text('Grain: midtones')),
                DropdownMenuItem(value:3,child:Text('Grain: highlights')),
              ]),
            ],
            Align(alignment:Alignment.centerRight,child:TextButton(onPressed:_busy?null:()=>_change((){
              _healEnabled=false;_smooth=0;_clean=0;_sharpen=0;_grain=0;_size=1;_roughness=.5;_target=0;
            }),child:const Text('Reset all'))),
          ])),
          const Divider(height:1),
          Padding(padding:const EdgeInsets.fromLTRB(16,8,16,8),child:Row(children:[
            Expanded(child:FilledButton(onPressed:(_busy||_rendering)?null:()=>_export(jpeg:true),child:const Text('Export JPEG'))),
            const SizedBox(width:8),
            Expanded(child:OutlinedButton(onPressed:(_busy||_rendering)?null:()=>_export(),child:const Text('Export PNG'))),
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
