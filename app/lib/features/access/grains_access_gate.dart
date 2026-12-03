import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:refocal_platform/refocal_platform.dart';

class GrainsAccessGate extends StatefulWidget {
  const GrainsAccessGate({super.key, required this.child});
  final Widget child;
  @override
  State<GrainsAccessGate> createState() => _GrainsAccessGateState();
}
class _GrainsAccessGateState extends State<GrainsAccessGate> with WidgetsBindingObserver {
  static const _base=String.fromEnvironment('GRAINS_LICENSE_URL',
    defaultValue:'https://colourstorepresets.com/wp-json/grains/v2');
  final _phone=TextEditingController();
  File? _file;
  String? _token;
  String _status='unknown';
  bool _allowed=false,_busy=false,_ready=false;
  int _checked=0,_until=0;
  Timer? _timer;
  String _message='Enter your mobile number to request access.';
  int get _now=>DateTime.now().millisecondsSinceEpoch~/1000;
  bool get _cached=>_status=='active' && _now>=_checked && _now<_until && _until-_checked<=86400;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_initialize());
    _timer=Timer.periodic(const Duration(seconds:30),(_){
      if(!_allowed || !_cached || _now-_checked>=600) unawaited(_verify());
    });
  }
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if(state==AppLifecycleState.resumed) unawaited(_verify());
  }
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel(); _phone.dispose(); super.dispose();
  }
  Future<void> _initialize() async {
    try {
      final dirs=await RefocalPlatformApi().getDirs();
      _file=File('${dirs.support}/grains-request-v2.json');
      if(await _file!.exists()) {
        final saved=jsonDecode(await _file!.readAsString()) as Map<String,dynamic>;
        final t=saved['token'];
        if(t is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(t)) {
          _token=t; _status=saved['status'] as String? ?? 'unknown';
          _checked=saved['checked'] as int? ?? 0;
          _until=saved['until'] as int? ?? 0;
        }
      }
      if(_token==null) {
        final random=Random.secure();
        _token=List.generate(32,(_)=>random.nextInt(256).toRadixString(16).padLeft(2,'0')).join();
        await _persist();
      }
      if(!mounted) return;
      setState((){_ready=true;_allowed=_cached;});
      await _verify();
    } catch(_) {
      if(mounted) setState((){_ready=true;_message='Cannot initialize access. Reopen Grains.';});
    }
  }
  Future<void> _persist() async {
    final file=_file!;
    await file.parent.create(recursive:true);
    final temp=File('${file.path}.part');
    await temp.writeAsString(jsonEncode({'token':_token,'status':_status,'checked':_checked,'until':_until}),flush:true);
    await temp.rename(file.path);
  }
  Future<void> _verify() async {
    if(!_ready || _busy || _token==null || !mounted) return;
    if(!_cached && _allowed) setState(()=>_allowed=false);
    await _request();
  }
  Future<void> _request({String? phone}) async {
    if(_busy || _token==null || !mounted) return;
    setState(()=>_busy=true);
    final client=HttpClient()..connectionTimeout=const Duration(seconds:8);
    try {
      final uri=Uri.parse('$_base/${phone==null?'check':'request'}');
      if(uri.scheme!='https') throw StateError('HTTPS required');
      final req=await client.postUrl(uri).timeout(const Duration(seconds:10));
      req.followRedirects=false;
      req.headers.contentType=ContentType.json;
      req.write(jsonEncode({'token':_token,'platform':Platform.operatingSystem,if(phone!=null)'phone':phone}));
      final res=await req.close().timeout(const Duration(seconds:12));
      final body=await res.transform(utf8.decoder).join().timeout(const Duration(seconds:12));
      if(res.statusCode!=200) throw StateError('Service unavailable');
      final data=jsonDecode(body) as Map<String,dynamic>;
      final status=data['status']; final lease=data['lease_seconds'];
      if(!['unknown','pending','active','blocked','rejected','expired'].contains(status)
          || lease is! int || lease<0 || lease>86400 || (status=='active' && lease==0)) throw StateError('Invalid response');
      _status=status as String; _checked=_now; _until=_checked+lease;
      // Explicit denial clears the cache before any further network attempt.
      if(mounted) setState((){
        _allowed=_cached;
        _message=switch(_status){
          'pending'=>'Request received. Waiting for Colour Store approval.',
          'active'=>'Access approved.',
          'blocked'=>'Access disabled. Contact Colour Store.',
          'rejected'=>'Request not approved. Contact Colour Store.',
          'expired'=>'Access expired. Contact Colour Store.',
          _=>'Enter your mobile number to request access.',
        };
      });
      await _persist();
    } catch(_) {
      if(mounted) setState((){
        _allowed=_cached;
        _message=_allowed?'Access approved.':'Connect to the internet to check access. Try again.';
      });
    } finally {
      client.close(force:true);
      if(mounted) setState(()=>_busy=false);
    }
  }
  void _submit() {
    final phone=_phone.text.trim();
    if(!RegExp(r'^[6-9][0-9]{9}$').hasMatch(phone)) {
      setState(()=>_message='Enter a valid 10-digit Indian mobile number.');
      return;
    }
    unawaited(_request(phone:'+91$phone'));
  }
  @override
  Widget build(BuildContext context) {
    if(_allowed) return widget.child;
    return MaterialApp(
      theme:ThemeData.dark().copyWith(scaffoldBackgroundColor:Colors.black),
      home:Scaffold(body:SafeArea(child:Center(child:SingleChildScrollView(
        padding:const EdgeInsets.all(28),
        child:ConstrainedBox(constraints:const BoxConstraints(maxWidth:420),child:Column(
          crossAxisAlignment:CrossAxisAlignment.stretch,mainAxisSize:MainAxisSize.min,
          children:[
            const Text('COLOUR STORE',textAlign:TextAlign.center,style:TextStyle(letterSpacing:4,fontSize:11)),
            const SizedBox(height:8),
            const Text('grains.',textAlign:TextAlign.center,style:TextStyle(fontFamily:'serif',fontSize:64,color:Colors.white)),
            const SizedBox(height:32),
            Text(_status=='pending'?'Awaiting approval':'Private access',textAlign:TextAlign.center,style:const TextStyle(fontSize:22,fontWeight:FontWeight.w600)),
            const SizedBox(height:12),
            Text(_message,textAlign:TextAlign.center),
            const SizedBox(height:24),
            if(_status=='unknown') ...[
              TextField(controller:_phone,enabled:_ready&&!_busy,keyboardType:TextInputType.phone,
                inputFormatters:[FilteringTextInputFormatter.digitsOnly,LengthLimitingTextInputFormatter(10)],
                decoration:const InputDecoration(border:OutlineInputBorder(),prefixText:'+91 ',hintText:'Mobile number')),
              const SizedBox(height:12),
              FilledButton(style:FilledButton.styleFrom(backgroundColor:Colors.white,foregroundColor:Colors.black,minimumSize:const Size(0,52)),
                onPressed:!_ready||_busy||_token==null?null:_submit,child:Text(_busy?'Checking…':'Request access')),
            ] else TextButton(onPressed:_busy?null:_verify,child:Text(_busy?'Checking…':'Check approval')),
            const SizedBox(height:12),
            const Text('Your number and installation identifier are sent to Colour Store for access approval. Photos stay on your device. Mobile number is not verified by OTP.',textAlign:TextAlign.center,style:TextStyle(fontSize:12)),
          ],
        )),
      )))),
    );
  }
}
