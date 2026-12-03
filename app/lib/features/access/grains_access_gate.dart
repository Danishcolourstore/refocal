import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:refocal_platform/refocal_platform.dart';

/// Release gate: no personal account and no photo data sent. A random installation
/// secret is kept in app-private storage, and a successful check grants at most 24h.
class GrainsAccessGate extends StatefulWidget {
  const GrainsAccessGate({super.key, required this.child});
  final Widget child;
  @override
  State<GrainsAccessGate> createState() => _GrainsAccessGateState();
}

class _GrainsAccessGateState extends State<GrainsAccessGate> with WidgetsBindingObserver {
  static const _base = String.fromEnvironment('GRAINS_LICENSE_URL',
    defaultValue:'https://colourstorepresets.com/wp-json/grains/v1');
  final _code = TextEditingController();
  File? _file;
  String? _token;
  bool _activated=false,_allowed=false,_busy=false,_ready=false;
  int _checked=0,_until=0;
  Timer? _timer;
  String _message='Enter the activation code from Colour Store.';
  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
  bool get _cached => _activated && _now>=_checked && _now<_until && _until-_checked<=86400;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialize());
    _timer=Timer.periodic(const Duration(minutes:10),(_)=>unawaited(_verify()));
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if(state==AppLifecycleState.resumed) unawaited(_verify());
  }
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _code.dispose();
    super.dispose();
  }
  Future<void> _initialize() async {
    try {
      final dirs=await RefocalPlatformApi().getDirs();
      _file=File('${dirs.support}/grains-access.json');
      if(await _file!.exists()) {
        final saved=jsonDecode(await _file!.readAsString()) as Map<String,dynamic>;
        final token=saved['token'];
        if(token is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(token)) {
          _token=token;
          _activated=saved['activated']==true;
          _checked=saved['checked'] as int? ?? 0;
          _until=saved['until'] as int? ?? 0;
        }
      }
      if(_token==null) {
        final random=Random.secure();
        _token=List.generate(32,(_)=>random.nextInt(256).toRadixString(16).padLeft(2,'0')).join();
        await _persist();
      }
      if(mounted) setState(()=>_ready=true);
      if(_activated) await _verify();
    } catch(_) {
      if(mounted) setState((){_ready=true;_message='Cannot initialize access. Reopen Grains.';});
    }
  }
  Future<void> _persist() async {
    final file=_file!;
    await file.parent.create(recursive:true);
    final temp=File('${file.path}.part');
    await temp.writeAsString(jsonEncode({'token':_token,'activated':_activated,'checked':_checked,'until':_until}),flush:true);
    await temp.rename(file.path);
  }
  Future<void> _verify() async {
    if(!_ready || !_activated || _busy || !mounted) return;
    if(!_cached && _allowed) setState(()=>_allowed=false);
    await _request();
  }
  Future<void> _request({String? code}) async {
    if(_busy || _token==null || !mounted) return;
    setState(()=>_busy=true);
    final client=HttpClient()..connectionTimeout=const Duration(seconds:8);
    try {
      final uri=Uri.parse('$_base/${code==null?'check':'activate'}');
      if(uri.scheme!='https') throw StateError('HTTPS required');
      final req=await client.postUrl(uri).timeout(const Duration(seconds:10));
      req.followRedirects=false;
      req.headers.contentType=ContentType.json;
      req.write(jsonEncode({'token':_token,'platform':Platform.operatingSystem,if(code!=null)'code':code}));
      final res=await req.close().timeout(const Duration(seconds:12));
      final body=await res.transform(utf8.decoder).join().timeout(const Duration(seconds:12));
      if(res.statusCode==403) {
        _until=0;
        if(mounted) setState((){_allowed=false;_message=_activated?'Access not approved. Contact Colour Store to reactivate this installation.':'Invalid or already-used code. Ask Colour Store for a valid code.';});
        await _persist();
        return;
      }
      if(res.statusCode==429) {
        if(mounted) setState(()=>_message='Too many attempts. Try again later.');
        return;
      }
      if(res.statusCode!=200) throw StateError('Activation service unavailable');
      final data=jsonDecode(body) as Map<String,dynamic>;
      final lease=data['lease_seconds'];
      if(data['active']!=true || lease is! int || lease<=0 || lease>86400) throw StateError('Invalid licence response');
      _activated=true;
      _checked=_now;
      _until=_checked+lease;
      await _persist();
      if(mounted) setState((){_allowed=true;_message='Access approved';});
    } catch(_) {
      if(mounted) setState(() {
        _allowed=_cached;
        _message=_allowed?'Access approved':'Connect to the internet to verify Grains access.';
      });
    } finally {
      client.close(force:true);
      if(mounted) setState(()=>_busy=false);
    }
  }
  void _activate() {
    final code=_code.text.trim().toUpperCase();
    if(!RegExp(r'^CS-[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{8}$').hasMatch(code)) {
      setState(()=>_message='Enter a code in the format CS-XXXXXXXX.');
      return;
    }
    unawaited(_request(code:code));
  }
  @override
  Widget build(BuildContext context) {
    if(_allowed) return widget.child;
    return MaterialApp(
      theme:ThemeData.dark().copyWith(scaffoldBackgroundColor:Colors.black),
      home:Scaffold(body:SafeArea(child:Center(child:SingleChildScrollView(
        padding:const EdgeInsets.all(28),
        child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:420),child:Column(
          crossAxisAlignment:CrossAxisAlignment.stretch,
          mainAxisSize:MainAxisSize.min,
          children:[
            const Text('COLOUR STORE',textAlign:TextAlign.center,style:TextStyle(letterSpacing:4,fontSize:11)),
            const SizedBox(height:8),
            const Text('grains.',textAlign:TextAlign.center,style:TextStyle(fontFamily:'serif',fontSize:64,color:Colors.white)),
            const SizedBox(height:32),
            const Text('Activate your studio',textAlign:TextAlign.center,style:TextStyle(fontSize:22,fontWeight:FontWeight.w600)),
            const SizedBox(height:12),
            Text(_message,textAlign:TextAlign.center),
            const SizedBox(height:24),
            TextField(controller:_code,enabled:_ready&&!_busy&&!_activated,textCapitalization:TextCapitalization.characters,
              autocorrect:false,enableSuggestions:false,decoration:const InputDecoration(border:OutlineInputBorder(),hintText:'CS-XXXXXXXX')),
            const SizedBox(height:16),
            FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.white,foregroundColor:Colors.black,minimumSize:const Size(0,52)),
              onPressed:!_ready||_busy||_activated||_token==null?null:_activate,child:Text(_busy?'Checking…':'Activate')),
            if(_activated) TextButton(onPressed:_busy?null:_verify,child:const Text('Check access again')),
            const SizedBox(height:8),
            const Text('Licence verification uses internet. Photo processing stays on your device.',textAlign:TextAlign.center,style:TextStyle(fontSize:12)),
          ],
        )),
      )))),
    );
  }
}
