// SPDX-License-Identifier: Apache-2.0
// REFINE experimental, non-generative luminance retouching.
import 'dart:math' as math;
import 'dart:typed_data';

typedef RetouchInput = ({
  Uint8List rgba, int width, int height, double smooth, double dodge,
  double texture, double grain, double grainSize, int grainTarget,
  bool local, double x, double y, double radius
});

double _clamp(double v, double lo, double hi) => v.clamp(lo, hi).toDouble();

// Separable box blur: O(pixels), independent of radius; clamped edges.
Float32List _blur(Float32List src, int w, int h, int r) {
  final tmp = Float32List(src.length), out = Float32List(src.length);
  final count = 2 * r + 1;
  for (var y = 0; y < h; y++) {
    final row = y * w;
    double sum = 0;
    for (var k = -r; k <= r; k++) {
      sum += src[row + k.clamp(0, w - 1).toInt()];
    }
    for (var x = 0; x < w; x++) {
      tmp[row + x] = sum / count;
      sum += src[row + (x+r+1).clamp(0,w-1).toInt()] -
          src[row + (x-r).clamp(0,w-1).toInt()];
    }
  }
  for (var x = 0; x < w; x++) {
    double sum = 0;
    for (var k = -r; k <= r; k++) {
      sum += tmp[k.clamp(0,h-1).toInt()*w+x];
    }
    for (var y = 0; y < h; y++) {
      out[y*w+x] = sum/count;
      sum += tmp[(y+r+1).clamp(0,h-1).toInt()*w+x] -
          tmp[(y-r).clamp(0,h-1).toInt()*w+x];
    }
  }
  return out;
}

double _noise(int x, int y) {
  var n = (x * 73856093 ^ y * 19349663 ^ 83492791) & 0xffffffff;
  n = ((n ^ (n >> 16)) * 1664525 + 1013904223) & 0xffffffff;
  n = ((n ^ (n >> 13)) * 1664525 + 1013904223) & 0xffffffff;
  return (n & 0xffff) / 32767.5 - 1;
}

// Only the low-frequency luminance band changes for smoothing. The original
// high-frequency residual stays intact unless the separate texture slider is used.
// Equal RGB offsets preserve channel differences when no clipping occurs.
Uint8List refineRetouch(RetouchInput p) {
  final w=p.width, h=p.height, n=w*h;
  if(w<1 || h<1 || n>12000000 || p.rgba.length!=n*4) {
    throw ArgumentError('Unsupported image size');
  }
  if(p.smooth==0 && p.dodge==0 && p.texture==0 && p.grain==0) {
    return Uint8List.fromList(p.rgba);
  }
  final luma=Float32List(n);
  for(var i=0;i<n;i++) {
    final j=i*4;
    luma[i]=.2126*p.rgba[j]+.7152*p.rgba[j+1]+.0722*p.rgba[j+2];
  }
  final side=math.max(w,h);
  final low=_blur(luma,w,h,math.max(1,(side/180).round()));
  final smoothLow=p.smooth==0 ? low : _blur(low,w,h,math.max(2,(side/70).round()));
  final out=Uint8List.fromList(p.rgba);
  final cell=math.max(1.0,p.grainSize*side/1600);
  final maskRadius=math.max(1.0,p.radius*math.min(w,h));
  for(var y=0;y<h;y++) {
    for(var x=0;x<w;x++) {
      final i=y*w+x,j=i*4;
      if(out[j+3]==0) continue;
      final l=luma[i];
      var mask=1.0;
      if(p.local) {
        final dx=x-p.x*(w-1),dy=y-p.y*(h-1);
        final distance=math.sqrt(dx*dx+dy*dy)/maskRadius;
        final t=_clamp((1-distance)/.45,0,1);
        mask=t*t*(3-2*t);
      }
      if(mask==0) continue;
      final mid=math.sin(math.pi*l/255);
      // Gate low-band correction at strong edges to reduce halos.
      final edge=1/(1+(l-low[i]).abs()/18);
      final smoothing=(smoothLow[i]-low[i])*p.smooth*edge;
      final dodge=p.dodge*24*mid;
      final texture=(l-low[i])*p.texture*.65;
      final tone= switch(p.grainTarget) {
        1 => 1-l/255,
        2 => mid,
        3 => l/255,
        _ => .35+.65*mid,
      };
      final grain=_noise((x/cell).floor(),(y/cell).floor())*p.grain*18*tone;
      final delta=mask*(smoothing+dodge+texture+grain);
      final lo=-math.min(out[j],math.min(out[j+1],out[j+2])).toDouble();
      final hi=255.0-math.max(out[j],math.max(out[j+1],out[j+2]));
      final shift=_clamp(delta,lo,hi).round();
      for(var c=0;c<3;c++) { out[j+c]=out[j+c]+shift; }
    }
  }
  return out;
}
