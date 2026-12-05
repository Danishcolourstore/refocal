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
  static const _facemesh=MethodChannel('colourstore/facemesh');
  // Grains finishing: the Mac Retouch Lab engine, every face, run natively in preview and export.
  static const _finishDefaults=<String,double>{'intensity':1,'blemish':.85,'smoothing':.20,'texture':.50,
    'even_tone':.45,'even_colour':.35,'dodge_burn':.45,'under_eye':.45,'shine':.45};
  List<List<double>>? _faces;
  bool _finish=false,_keepMoles=true;
  Map<String,double> _fs=Map.of(_finishDefaults);
  Map<String,Object?> get _finishOptions => (_finish && (_faces?.isNotEmpty ?? false)) ? {'finish':{
    'faces':_faces,'settings':{for(final e in _fs.entries) e.key:e.value*100,'keep_moles':_keepMoles}}} : const {};
  Map<String,Object?> get _skinOptions => _aiMap==null ? {'smooth':0.0,..._finishOptions} : {'smooth':0.0,'aiMap':_aiMap!,'aiStrength':_smooth,..._aiRect,..._finishOptions};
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
        _aiMap=null;_aiRect={};_faces=null;_finish=false;_keepMoles=true;_fs=Map.of(_finishDefaults);_healedPath=null;_healedProxy=null;_healEnabled=false;_healNotice=null;_smooth=0;_clean=0;_sharpen=0;_grain=0;_size=1;_radius=.22;_roughness=.5;_x=.5;_y=.5;_tab=0;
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
  Future<void> _findFaces() async {
    if(!Platform.isAndroid || _path==null || _busy || _rendering) return;
    setState((){_busy=true;_error=null;});
    final dir=_dir!;
    final proxy='${dir.path}/faces-2048.png';
    try {
      final engine=await ref.read(engineProvider.future);
      await engine.native.retouchOriginal(_path!,proxy,{'format':'png','proxyMaxSide':2048});
      final a=await engine.session.analyze(proxy);
      final faces=a.boxes.isEmpty ? <List<double>>[] : (await _facemesh.invokeListMethod<Object?>('landmarks',{
        'input':proxy,'boxes':[for(final b in a.boxes) b.toJson()],'eyes':a.landmarks,
      }) ?? const []).map((f)=>(f as List).map((v)=>(v as num).toDouble()).toList()).toList();
      if(!mounted) return;
      if(faces.isEmpty) { setState(()=>_error='No face found to retouch.'); return; }
      setState((){_faces=faces;_finish=true;_revision++;_original=false;});
    } catch(e) {
      if(mounted) setState(()=>_error='Face analysis: $e');
    } finally {
      try {await File(proxy).delete();} on FileSystemException {}
      if(mounted){setState(()=>_busy=false);_schedulePreview(immediate:true);}
    }
  }
  Widget _finishSlider(String label,String key) => _slider(label,_fs[key]!,(v)=>_fs[key]=v);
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
              const Text('Natural retouching for every face. Skin colour is locked; eyes, lips and jewellery are protected. Inspect at 100% before saving.',style:TextStyle(fontSize:12,color:Colors.white70)),
              const SizedBox(height:8),
              if(_faces==null) FilledButton(onPressed:(_busy||_rendering||!Platform.isAndroid)?null:_findFaces,child:const Text('Retouch faces')),
              if(_faces!=null)...[
                SwitchListTile(contentPadding:EdgeInsets.zero,title:Text('Retouch · ${_faces!.length} ${_faces!.length==1?'face':'faces'}'),value:_finish,onChanged:(_busy||_rendering)?null:(v)=>_change(()=>_finish=v)),
                if(_finish)...[
                  _finishSlider('Overall','intensity'),
                  _finishSlider('Blemishes','blemish'),
                  _finishSlider('Smoothing','smoothing'),
                  _finishSlider('Texture (50 = original)','texture'),
                  _finishSlider('Even tone','even_tone'),
                  _finishSlider('Even colour','even_colour'),
                  _finishSlider('Dodge & burn','dodge_burn'),
                  _finishSlider('Under-eye','under_eye'),
                  _finishSlider('Shine','shine'),
                  SwitchListTile(contentPadding:EdgeInsets.zero,title:const Text('Keep moles and beauty marks'),value:_keepMoles,onChanged:(_busy||_rendering)?null:(v)=>_change(()=>_keepMoles=v)),
                ],
              ],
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
              _healEnabled=false;_fs=Map.of(_finishDefaults);_keepMoles=true;_smooth=0;_clean=0;_sharpen=0;_grain=0;_size=1;_roughness=.5;_target=0;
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
