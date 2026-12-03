import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:refocal/features/retouch/retouch_engine.dart';

void main() {
  RetouchInput input({double smooth=0,double dodge=0,double texture=0,double grain=0,bool local=false}) =>
    (rgba:Uint8List.fromList(List.generate(25*4,(i)=>i%4==3?255:80+(i~/4)%5*10+i%4*3)),
    width:5,height:5,smooth:smooth,dodge:dodge,texture:texture,grain:grain,
    grainSize:1,grainTarget:0,local:local,x:.5,y:.5,radius:.2);
  test('neutral settings return exact pixels',(){final p=input();expect(refineRetouch(p),p.rgba);});
  test('dodge changes brightness without changing channel differences',(){
    final p=input(dodge:.5);final out=refineRetouch(p);
    expect(out[0],greaterThan(p.rgba[0]));
    expect(out[1]-out[0],p.rgba[1]-p.rgba[0]);expect(out[3],255);
  });
  test('local mask protects pixels outside selected area',(){
    final p=input(dodge:1,local:true);final out=refineRetouch(p);
    expect(out[0],p.rgba[0]);expect(out[48],greaterThan(p.rgba[48]));
  });
  test('grain is deterministic',(){final p=input(grain:.8);expect(refineRetouch(p),refineRetouch(p));});
  test('smoothing keeps dimensions and alpha',(){final p=input(smooth:1);final out=refineRetouch(p);expect(out.length,p.rgba.length);for(var i=3;i<out.length;i+=4){expect(out[i],255);}});
}
