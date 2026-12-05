// enh_export: streams the BandStore of a finished job into the output file (ADR-0004). JPEG and
// PNG never hold the full image; WebP holds it as YUV/ARGB (encode.hpp). Any number of exports
// from one result, without processing again (FR-EXP-007). Metadata (ADR-0018): the source EXIF
// rewritten by metaio (GPS removed unless asked), the source ICC profile, the XMP AI marker.
//
// Strength (FR-ENH-005, ADR-0012): lerp(lanczos_up(input), sr, strength), applied here rather
// than in the SR stage so changing it needs no reprocessing. Below 1 the input must still exist;
// it is decoded whole (as in the job).
//
// Look (FR-LOOK-*, ADR-0012 amendment 0.8): after the strength blend, the look's colour matrix and
// its leaks (pipeline/look.hpp), so the thumbnail and every format carry it.
//
// output_json: {"format":"jpeg","quality":92,"lossless":false,"strength":1.0,
//               "look":{"id":"none","amount":1.0,"leaks":false},
//               "metadata":{"exif":true,"gps":false,"ai_marker":true,"creator_tool":"Refocal x"},
//               "thumbnail":{"path":"/abs/thumb.jpg","max_side":512,"quality":80}}
// (all optional; the values shown are the defaults, no thumbnail by default). format: jpeg |
// png | webp | rgba | heic; quality: JPEG and lossy WebP; lossless: WebP only. thumbnail: a JPEG of the
// exported pixels (strength applied), <= max_side px, without metadata, accumulated while the
// bands stream (the history preview, FR-HIST-001, PRIV-DATA-002); written before the output is
// renamed into place and removed if the export fails.
//
// HEIC (FR-EXP-002, ADR-0003 amendment) is encoded by the platform, in two calls around it:
// "rgba" writes the pixels as raw RGBA8 (alpha 255: HeifWriter keeps none), <= kHeicMaxPixels,
// with the thumbnail; the platform encodes that file; "heic" with "heif_input": <its path> then
// attaches the metadata to the encoded file (heif_meta: ICC, EXIF, XMP) and writes dst_path.
// SPDX-License-Identifier: Apache-2.0
#include <unistd.h>

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <new>
#include <cstring>
#include <memory>
#include <nlohmann/json.hpp>
#include <type_traits>

#include "enh.h"
#include "image/decode.hpp"
#include "image/encode.hpp"
#include "image/heif_meta.hpp"
#include "image/jpeg.hpp"
#include "image/metaio.hpp"
#include "image/ops.hpp"
#include "job/events.hpp"
#include "job/finish.hpp"
#include "job/job.hpp"
#include "job/session.hpp"
#include "pipeline/bandstore.hpp"
#include "pipeline/look.hpp"
#include "util/error.hpp"
#include "util/fs.hpp"
#include "util/log.hpp"
#include "util/size.hpp"

using namespace enh;

extern "C" enh_status enh_export(enh_session* s, const char* job_dir, const char* output_json,
                                 const char* dst_path, char** out_json) {
  if (!s || !job_dir || !output_json || !dst_path) return ENH_E_INVALID;
  std::string tmp = std::string(dst_path) + ".part";
  std::string thumb_path, thumb_tmp;
  bool thumb_written = false;  // renamed into place: removed too if the export fails after it
  auto drop_thumbnail = [&] {
    if (!thumb_tmp.empty()) ::unlink(thumb_tmp.c_str());
    if (thumb_written) ::unlink(thumb_path.c_str());
  };
  try {
    auto res = nlohmann::json::parse(fs::read_text(fs::join(job_dir, kResultFile)), nullptr, false);
    if (res.is_discarded() || res.value("schema", 0) != 1) fail(ENH_E_INVALID, "job has no result");
    auto opt = nlohmann::json::parse(output_json, nullptr, false);
    if (opt.is_discarded() || !opt.is_object()) fail(ENH_E_INVALID, "bad output_json");
    const std::string format = opt.value("format", "jpeg");
    const int quality = opt.value("quality", 92);
    const bool lossless = opt.value("lossless", false);
    const double strength = opt.value("strength", 1.0);
    if (format != "jpeg" && format != "png" && format != "webp" && format != "rgba" &&
        format != "heic") {
      fail(ENH_E_INVALID, "unsupported format");
    }
    if (quality < 1 || quality > 100) fail(ENH_E_INVALID, "bad quality");
    if (lossless && format != "webp") fail(ENH_E_INVALID, "lossless is for webp");
    if (!(strength >= 0 && strength <= 1)) fail(ENH_E_INVALID, "strength must be 0..1");
    Look look;
    if (opt.contains("look")) {
      const auto& l = opt["look"];
      if (!l.is_object()) fail(ENH_E_INVALID, "bad look");
      look.id = l.value("id", look.id);
      look.amount = l.value("amount", look.amount);
      look.leaks = l.value("leaks", look.leaks);
    }
    const LookMatrix look_m = look_matrix(look.id, look.amount);  // validates both

    const int w = res.at("width").get<int>(), h = res.at("height").get<int>();
    const auto rows = res.at("band_rows").get<std::vector<int>>();
    const auto md = opt.value("metadata", nlohmann::json::object());
    if (!md.is_object()) fail(ENH_E_INVALID, "bad metadata options");
    int thumb_max = 0, thumb_quality = 0;
    if (opt.contains("thumbnail")) {
      const auto& t = opt["thumbnail"];
      if (!t.is_object() || !t.contains("path") || !t["path"].is_string()) {
        fail(ENH_E_INVALID, "thumbnail needs a path");
      }
      thumb_max = t.value("max_side", 512);
      thumb_quality = t.value("quality", 80);
      if (thumb_max < 16 || thumb_max > 4096) fail(ENH_E_INVALID, "bad thumbnail max_side");
      if (thumb_quality < 1 || thumb_quality > 100) fail(ENH_E_INVALID, "bad thumbnail quality");
      thumb_path = t["path"].get<std::string>();
      thumb_tmp = thumb_path + ".part";
    }

    OutputMeta meta;
    const std::string exif_path = fs::join(job_dir, kSourceExifFile);
    if (md.value("exif", true) && fs::exists(exif_path)) {
      const auto src = fs::read_all(exif_path);
      meta.exif = exif_rewrite(src.data(), src.size(), {w, h, md.value("gps", false)});
    }
    const std::string icc_path = fs::join(job_dir, kSourceIccFile);
    if (fs::exists(icc_path)) meta.icc = fs::read_all(icc_path);  // ADR-0013: always carried
    if (md.value("ai_marker", true)) {
      meta.xmp = ai_marker_xmp(md.value("creator_tool", std::string("Refocal ") + enh_version()));
    }
    nlohmann::json written = {
        {"exif", !meta.exif.empty()}, {"icc", !meta.icc.empty()}, {"ai_marker", !meta.xmp.empty()}};

    if (format == "heic") {
      const std::string src = opt.value("heif_input", std::string());
      if (src.empty()) fail(ENH_E_INVALID, "heic needs heif_input");
      if (thumb_max) fail(ENH_E_INVALID, "the thumbnail comes with the rgba export");
      if (fs::file_size(src) > int64_t(kHeifMaxBytes)) fail(ENH_E_LIMIT, "heif too large");
      const auto out = heif_attach_meta(fs::read_all(src), meta);
      fs::write_atomic(dst_path, out.data(), out.size(), false);
      if (out_json) {
        const std::string d = dump_json({{"path", dst_path},
                                         {"format", format},
                                         {"width", w},
                                         {"height", h},
                                         {"bytes", out.size()},
                                         {"strength", strength},
                                         {"metadata", written}});
        *out_json = static_cast<char*>(std::malloc(d.size() + 1));
        if (!*out_json) return ENH_E_OOM;
        std::memcpy(*out_json, d.c_str(), d.size() + 1);
      }
      return ENH_OK;
    }
    if (format == "rgba" && double(w) * h > kHeicMaxPixels) fail(ENH_E_LIMIT, "too large for HEIC");
    if (format == "rgba") written = {{"exif", false}, {"icc", false}, {"ai_marker", false}};

    // Base of the strength blend: the oriented input, resampled to the result size.
    Rgb8 src;
    std::unique_ptr<LanczosResampler> base;
    if (strength < 1) {
      const auto req = parse_job_request(fs::read_text(fs::join(job_dir, kRequestFile)));
      if (!fs::exists(req.input)) fail(ENH_E_IO, "the original photo is gone");
      ImageInfo info;
      src = apply_orientation(decode_image(req.input, &info), info.orientation);
      base = std::make_unique<LanczosResampler>(src, w, h);
    }

    // FR-IMP-007: PNG and WebP get the input's alpha back, Lanczos-scaled to the result size
    // (kept as three equal channels for the resampler); JPEG stays on white.
    std::unique_ptr<LanczosResampler> alpha_up;
    Rgb8 alpha3;
    if ((format == "png" || format == "webp") && res.contains("alpha")) {
      const auto& a = res["alpha"];
      const int aw = a.at("width").get<int>(), ah = a.at("height").get<int>();
      const auto raw = fs::read_all(fs::join(job_dir, kAlphaFile));
      if (raw.size() != sz(aw) * sz(ah)) fail(ENH_E_INVALID, "alpha file does not match");
      alpha3.w = aw;
      alpha3.h = ah;
      alpha3.px.resize(raw.size() * 3);
      for (size_t i = 0; i < raw.size(); ++i)
        alpha3.px[i * 3] = alpha3.px[i * 3 + 1] = alpha3.px[i * 3 + 2] = raw[i];
      alpha_up = std::make_unique<LanczosResampler>(alpha3, w, h);
    }
    written["alpha"] = alpha_up != nullptr;

    const bool look_color = look.id != "none" && look.amount > 0;
    std::unique_ptr<LeakOverlay> leaks;
    if (look.leaks) leaks = std::make_unique<LeakOverlay>(w, h);

    PreviewAccumulator thumb;
    if (thumb_max) thumb.init(w, h, thumb_max);

    BandStore store(job_dir);
    auto pump = [&](auto& writer) {
      std::vector<uint8_t> buf, lo, a3, alpha;
      int y = 0;
      for (size_t b = 0; b < rows.size(); ++b) {
        const size_t n = sz(rows[b]) * sz(w) * 3;
        store.read_band(int(b), buf, n);
        if (base) {
          lo.resize(n);
          base->rows(y, rows[b], lo.data());
          blend(lo.data(), buf.data(), n, float(strength), buf.data());
        }
        if (look_color) apply_look(look_m, buf.data(), sz(rows[b]) * sz(w));
        if (leaks) leaks->blend_rows(y, rows[b], buf.data());
        if constexpr (std::is_same_v<std::decay_t<decltype(writer)>, JpegWriter> ||
                      std::is_same_v<std::decay_t<decltype(writer)>, RgbaWriter>) {
          writer.write_rows(buf.data(), rows[b]);  // no alpha
        } else {
          if (alpha_up) {
            const size_t px = sz(rows[b]) * sz(w);
            a3.resize(px * 3);
            alpha.resize(px);
            alpha_up->rows(y, rows[b], a3.data());
            for (size_t i = 0; i < px; ++i) alpha[i] = a3[i * 3];
          }
          writer.write_rows(buf.data(), rows[b], alpha_up ? alpha.data() : nullptr);
        }
        if (thumb_max) thumb.add_rows(buf.data(), y, rows[b]);
        y += rows[b];
      }
      if (y != h) fail(ENH_E_INTERNAL, "band rows do not add up");
      writer.finish();
    };
    if (format == "jpeg") {
      JpegWriter jw(tmp, w, h, quality, &meta);
      pump(jw);
    } else if (format == "png") {
      PngWriter pw(tmp, w, h, &meta, alpha_up != nullptr);
      pump(pw);
    } else if (format == "webp") {
      WebpWriter ww(tmp, w, h, quality, lossless, &meta, alpha_up != nullptr);
      pump(ww);
    } else {
      RgbaWriter rw(tmp, w, h);
      pump(rw);
    }
    Rgb8 tn;
    if (thumb_max) {
      tn = thumb.finish();
      jpeg_encode(thumb_tmp, tn, thumb_quality);
      if (::rename(thumb_tmp.c_str(), thumb_path.c_str()) != 0) fail(ENH_E_IO, "rename failed");
      thumb_written = true;
    }
    if (::rename(tmp.c_str(), dst_path) != 0) fail(ENH_E_IO, "rename failed");
    if (out_json) {
      nlohmann::json r = {{"path", dst_path},
                          {"format", format},
                          {"width", w},
                          {"height", h},
                          {"bytes", fs::file_size(dst_path)},
                          {"strength", strength},
                          {"look", look.active()},
                          {"metadata", written}};
      if (thumb_max) r["thumbnail"] = {{"path", thumb_path}, {"width", tn.w}, {"height", tn.h}};
      std::string d = dump_json(r);
      *out_json = static_cast<char*>(std::malloc(d.size() + 1));
      if (!*out_json) return ENH_E_OOM;
      std::memcpy(*out_json, d.c_str(), d.size() + 1);
    }
    return ENH_OK;
  } catch (const nlohmann::json::exception& e) {
    ::unlink(tmp.c_str());
    drop_thumbnail();
    ENH_LOGW("export: %s", e.what());
    return ENH_E_INVALID;
  } catch (const Error& e) {
    ::unlink(tmp.c_str());
    drop_thumbnail();
    ENH_LOGW("export: %s", e.what());
    return e.status();
  } catch (const std::exception& e) {
    ::unlink(tmp.c_str());
    drop_thumbnail();
    ENH_LOGE("export: %s", e.what());
    return ENH_E_INTERNAL;
  }
}


// Grains: full-resolution non-generative retouch. The decoded RGB source stays
// in memory, but luminance/blur scratch is bounded by one overlapping tile.
// Only one output band is held; JPEG and PNG are written directly to disk.
namespace {
std::vector<float> grains_blur(const std::vector<float>& src, int w, int h, int r) {
  std::vector<float> tmp(src.size()), out(src.size());
  const double count = 2.0 * r + 1.0;
  auto idx = [w](int x, int y) { return size_t(y) * size_t(w) + size_t(x); };
  for (int y = 0; y < h; ++y) {
    double sum = 0;
    for (int k = -r; k <= r; ++k) sum += src[idx(std::clamp(k, 0, w-1), y)];
    for (int x = 0; x < w; ++x) {
      tmp[idx(x,y)] = float(sum / count);
      sum += double(src[idx(std::min(w-1,x+r+1),y)]) -
             double(src[idx(std::max(0,x-r),y)]);
    }
  }
  for (int x = 0; x < w; ++x) {
    double sum = 0;
    for (int k = -r; k <= r; ++k) sum += tmp[idx(x,std::clamp(k,0,h-1))];
    for (int y = 0; y < h; ++y) {
      out[idx(x,y)] = float(sum / count);
      sum += double(tmp[idx(x,std::min(h-1,y+r+1))]) -
             double(tmp[idx(x,std::max(0,y-r))]);
    }
  }
  return out;
}
// Deterministic, smooth two-scale noise field, in global image coordinates.
double grains_sample(uint32_t x, uint32_t y, uint32_t salt) {
  uint32_t n=x*0x9e3779b1u ^ y*0x85ebca77u ^ salt;
  n^=n>>16; n*=0x7feb352du; n^=n>>15; n*=0x846ca68bu; n^=n>>16;
  return (double(n&255u)+double((n>>8)&255u)+double((n>>16)&255u)+double(n>>24)-510.0)/147.8;
}
double grains_field(double x,double y,double cell,uint32_t salt) {
  const double gx=x/cell, gy=y/cell;
  const auto ix=uint32_t(std::floor(gx)),iy=uint32_t(std::floor(gy));
  double u=gx-ix,v=gy-iy;
  u=u*u*(3-2*u); v=v*v*(3-2*v);
  const double a=grains_sample(ix,iy,salt), b=grains_sample(ix+1,iy,salt);
  const double c=grains_sample(ix,iy+1,salt), d=grains_sample(ix+1,iy+1,salt);
  return (a+(b-a)*u)*(1-v)+(c+(d-c)*u)*v;
}
}  // namespace

extern "C" enh_status enh_grains_retouch(const char* input, const char* options_json,
                                         const char* dst) {
  if (!input || !options_json || !dst || std::string(input) == dst) return ENH_E_INVALID;
  const std::string tmp = std::string(dst) + ".part";
  try {
    const auto p = nlohmann::json::parse(options_json);
    if (!p.is_object()) fail(ENH_E_INVALID, "bad retouch options");
    auto range = [&](const char* k, double def, double lo, double hi) {
      const double v = p.value(k,def);
      if (!std::isfinite(v) || v < lo || v > hi) fail(ENH_E_INVALID,"bad retouch parameter");
      return v;
    };
    const double smooth=range("smooth",0,0,1), dodge=range("dodge",0,-1,1);
    const double texture=range("texture",0,-1,1), grain=range("grain",0,0,1);
    const double clean=range("clean",0,0,1), sharpen=range("sharpen",0,0,1);
    const double roughness=range("roughness",.5,0,1);
    const double aiStrength=range("aiStrength",0,0,1);
    const std::string aiPath=p.value("aiMap",std::string());
    constexpr int mapSide=512;
    std::vector<float> ai;
    const double aiX=range("aiX",0,0,1),aiY=range("aiY",0,0,1);
    const double aiW=range("aiW",1,.001,1),aiH=range("aiH",1,.001,1);
    if(aiStrength>0) {
      if(aiPath.empty() || aiX+aiW>1.000001 || aiY+aiH>1.000001)
        fail(ENH_E_INVALID,"missing or invalid ABPN map");
      ai.resize(size_t(mapSide)*mapSide*3);
      if(fs::file_size(aiPath)!=int64_t(ai.size()*sizeof(float)))
        fail(ENH_E_INVALID,"invalid ABPN map length");
      fs::read_exact(aiPath,ai.data(),ai.size()*sizeof(float));
      for(float v:ai) if(!std::isfinite(v)||v<0||v>1) fail(ENH_E_INVALID,"invalid ABPN map values");
    }
    const double grain_size=range("grainSize",1,.5,3), radius=range("radius",.22,.05,.8);
    const double mx=range("x",.5,0,1), my=range("y",.5,0,1);
    const bool local=p.value("local",true);
    const int target=p.value("grainTarget",0), quality=p.value("quality",100);
    const std::string format=p.value("format",std::string("png"));
    if (target<0 || target>3 || quality<60 || quality>100 ||
        (format!="png" && format!="jpeg")) fail(ENH_E_INVALID,"bad output settings");
    const auto header = probe_image(input);
    // Bound the remaining full decoded source allocation. Device testing must
    // establish lower practical limits on low-memory devices.
    if (double(header.w)*header.h > 100e6) fail(ENH_E_LIMIT,"retouch supports up to 100 MP");
    ImageInfo info;
    SourceMeta source_meta;
    Rgb8 src=decode_image(input,&info,&source_meta);
    if (!source_meta.alpha.empty()) fail(ENH_E_INVALID,"transparent input is not supported for retouch");
    const int o=info.orientation, w=o>=5?src.h:src.w, h=o>=5?src.w:src.h;
    struct HealPatch { int x,y,w,h; std::vector<int16_t> delta; };
    std::vector<HealPatch> healing;
    if(p.contains("healPatches")) {
      const auto& list=p.at("healPatches");
      if(!list.is_array() || list.size()>16) fail(ENH_E_INVALID,"bad heal patch list");
      for(const auto& j:list) {
        HealPatch t{j.at("x").get<int>(),j.at("y").get<int>(),j.at("w").get<int>(),j.at("h").get<int>(),{}};
        if(t.x<0 || t.y<0 || t.w<1 || t.h<1 || t.w>512 || t.h>512 || t.x>w-t.w || t.y>h-t.h)
          fail(ENH_E_INVALID,"bad heal patch bounds");
        for(const auto& a:healing)
          if(t.x<a.x+a.w && a.x<t.x+t.w && t.y<a.y+a.h && a.y<t.y+t.h)
            fail(ENH_E_INVALID,"overlapping heal patches");
        t.delta.resize(size_t(t.w)*size_t(t.h)*3);
        const auto path=j.at("path").get<std::string>();
        if(fs::file_size(path)!=int64_t(t.delta.size()*sizeof(int16_t))) fail(ENH_E_INVALID,"bad heal patch length");
        fs::read_exact(path,t.delta.data(),t.delta.size()*sizeof(int16_t));
        for(auto v:t.delta) if(v<-255 || v>255) fail(ENH_E_INVALID,"bad heal delta");
        healing.push_back(std::move(t));
      }
    }
    // Read oriented pixels without allocating a second full-resolution image.
    auto pixel=[&](int x,int y)->const uint8_t* {
      int sx=x,sy=y;
      switch(o) {
        case 2: sx=src.w-1-x; break;
        case 3: sx=src.w-1-x; sy=src.h-1-y; break;
        case 4: sy=src.h-1-y; break;
        case 5: sx=y; sy=x; break;
        case 6: sx=y; sy=src.h-1-x; break;
        case 7: sx=src.w-1-y; sy=src.h-1-x; break;
        case 8: sx=src.w-1-y; sy=x; break;
        default: break;
      }
      return src.row(sy)+size_t(sx)*3;
    };
    // Grains finishing (shared retouch core): faces are retouched in the decoded pixels, so every
    // later step (detail, grain, proxy, inspection, export) sees the same result.
    if(enh::finish::requested(p)) {
      try {
        enh::finish::apply(p,input,w,h,[&](int x,int y){ return const_cast<uint8_t*>(pixel(x,y)); });
      } catch(const std::invalid_argument& e) { fail(ENH_E_INVALID,e.what()); }
    }
    OutputMeta meta;
    meta.icc=std::move(source_meta.icc);
    if (!source_meta.exif.empty())
      meta.exif=exif_rewrite(source_meta.exif.data(),source_meta.exif.size(),
                            {w,h,p.value("keepGps",false)});
    // This retouch path is entirely non-generative. Do not add a synthetic-media marker.
    // A neutral native proxy retains the source ICC and applies orientation exactly once.
    const int proxy = p.value("proxyMaxSide", 0);
    if (proxy != 0) {
      if (proxy < 64 || proxy > 2048 || format != "png" ||
          smooth != 0 || dodge != 0 || texture != 0 || grain != 0 || clean != 0 || sharpen != 0 || aiStrength != 0 || !healing.empty())
        fail(ENH_E_INVALID, "invalid neutral preview proxy");
      Rgb8 preview;
      if (std::max(w,h) <= proxy) {
        preview.w=w; preview.h=h;
        preview.px.resize(size_t(w)*size_t(h)*3);
        for (int y=0;y<h;++y) for (int x=0;x<w;++x)
          std::memcpy(preview.row(y)+size_t(x)*3,pixel(x,y),3);
      } else {
        PreviewAccumulator acc;
        acc.init(w,h,proxy);
        std::vector<uint8_t> row(size_t(w)*3);
        for (int y=0;y<h;++y) {
          for (int x=0;x<w;++x) std::memcpy(row.data()+size_t(x)*3,pixel(x,y),3);
          acc.add_rows(row.data(),y,1);
        }
        preview=acc.finish();
      }
      if (!source_meta.exif.empty())
        meta.exif=exif_rewrite(source_meta.exif.data(),source_meta.exif.size(),
                              {preview.w,preview.h,false});
      PngWriter writer(tmp,preview.w,preview.h,&meta);
      writer.write_rows(preview.px.data(),preview.h);
      writer.finish();
      if (::rename(tmp.c_str(),dst)!=0) fail(ENH_E_IO,"preview rename failed");
      return ENH_OK;
    }
    // Inspection uses original coordinates, the export tile grid and identical halos.
    const int cropSide=p.value("inspectSide",0);
    if(cropSide<0 || cropSide>2048 || (cropSide>0 && format!="png"))
      fail(ENH_E_INVALID,"bad inspection size");
    const int ow=cropSide?std::min(w,cropSide):w, oh=cropSide?std::min(h,cropSide):h;
    const double ix=range("inspectX",.5,0,1), iy=range("inspectY",.5,0,1);
    const int ox=cropSide?std::clamp(int(std::lround(ix*(w-1)))-ow/2,0,w-ow):0;
    const int oy=cropSide?std::clamp(int(std::lround(iy*(h-1)))-oh/2,0,h-oh):0;
    if(p.value("rawPatch",false)) {
      if(cropSide!=576 || ow!=576 || oh!=576 || smooth!=0 || dodge!=0 || texture!=0 ||
         grain!=0 || clean!=0 || sharpen!=0 || aiStrength!=0 || !healing.empty())
        fail(ENH_E_INVALID,"invalid internal native crop");
      std::vector<uint8_t> raw(size_t(ow)*size_t(oh)*3);
      for(int y=0;y<oh;++y) for(int x=0;x<ow;++x)
        std::memcpy(raw.data()+(size_t(y)*size_t(ow)+size_t(x))*3,pixel(ox+x,oy+y),3);
      fs::write_atomic(dst,raw.data(),raw.size());
      return ENH_OK;
    }
    if(cropSide && !source_meta.exif.empty())
      meta.exif=exif_rewrite(source_meta.exif.data(),source_meta.exif.size(),{ow,oh,false});
    const int side=std::max(w,h);
    const int r1=std::max(1,int(std::lround(side/180.0)));
    const int r2=std::max(2,int(std::lround(side/70.0)));
    const int halo=(smooth!=0 || texture!=0)?r1+(smooth!=0?r2:0):0;
    const double cell=std::max(.7,grain_size*side/2800.0);
    const double mask_radius=std::max(1.0,radius*std::min(w,h));
    constexpr int tile=256, band=128;
    constexpr double pi=3.14159265358979323846;
    auto pump=[&](auto& writer) {
      for (int y0=(oy/band)*band; y0<oy+oh; y0+=band) {
        const int rows=std::min(band,h-y0);
        const int fromY=std::max(y0,oy),toY=std::min(y0+rows,oy+oh);
        std::vector<uint8_t> out(size_t(ow)*size_t(toY-fromY)*3);
        for (int x0=(ox/tile)*tile; x0<ox+ow; x0+=tile) {
          const int cols=std::min(tile,w-x0);
          const int ax=std::max(0,x0-halo), ay=std::max(0,y0-halo);
          const int tw=std::min(w,x0+cols+halo)-ax, th=std::min(h,y0+rows+halo)-ay;
          std::vector<float> luma, low, smoothed;
          auto idx=[&](int x,int y){return size_t(y-ay)*size_t(tw)+size_t(x-ax);};
          if (halo>0) {
            luma.resize(size_t(tw)*size_t(th));
            for(int y=ay;y<ay+th;++y) for(int x=ax;x<ax+tw;++x) {
              const auto* q=pixel(x,y);
              luma[idx(x,y)]=float(.2126*q[0]+.7152*q[1]+.0722*q[2]);
            }
            low=grains_blur(luma,tw,th,r1);
            if(smooth!=0) smoothed=grains_blur(low,tw,th,r2);
          }
          for(int y=fromY;y<toY;++y) for(int x=std::max(x0,ox);x<std::min(x0+cols,ox+ow);++x) {
            const auto* q=pixel(x,y);
            auto* d=out.data()+(size_t(y-fromY)*size_t(ow)+size_t(x-ox))*3;
            std::memcpy(d,q,3);
            double mask=1;
            if(local) {
              const double dist=std::hypot(x-mx*(w-1),y-my*(h-1))/mask_radius;
              const double t=std::clamp((1-dist)/.45,0.0,1.0);
              mask=t*t*(3-2*t);
            }
            for(const auto& a:healing) if(x>=a.x && x<a.x+a.w && y>=a.y && y<a.y+a.h) {
              const auto i=(size_t(y-a.y)*size_t(a.w)+size_t(x-a.x))*3;
              for(size_t c=0;c<3;++c) d[c]=uint8_t(std::clamp(int(q[c])+int(a.delta[i+c]),0,255));
              break;
            }
            if(smooth==0 && dodge==0 && texture==0 && grain==0 && clean==0 && sharpen==0 && aiStrength==0) continue;
            const size_t i=idx(x,y);
            const double l=halo>0?double(luma[i]):.2126*q[0]+.7152*q[1]+.0722*q[2];
            const double mid=std::sin(pi*l/255);
            const double edge=halo>0?1/(1+std::abs(l-low[i])/18):1;
            // Manual local middle-band refinement: conservative, bounded.
            const double s=smooth!=0?std::clamp((smoothed[i]-low[i])*smooth*edge*.5,-5.0,5.0):0;
            const double detail=texture!=0?std::clamp((l-low[i])*texture*.35,-4.0,4.0):0;
            double sharp=0,chroma[3]={0,0,0};
            if(clean>0 || sharpen>0) {
              double sumL=0,weight=0,chromaSum[3]={0,0,0},loL=l,hiL=l;
              for(int dy=-1;dy<=1;++dy) for(int dx=-1;dx<=1;++dx) {
                const auto* n=pixel(std::clamp(x+dx,0,w-1),std::clamp(y+dy,0,h-1));
                const double nl=.2126*n[0]+.7152*n[1]+.0722*n[2];
                const double wl=1/(1+std::abs(nl-l)/6);
                double dc=0;
                for(int c=0;c<3;++c) dc+=std::abs((n[c]-nl)-(q[c]-l));
                const double wc=wl/(1+dc/18);
                for(int c=0;c<3;++c) chromaSum[c]+=wc*(n[c]-nl);
                weight+=wc; sumL+=nl; loL=std::min(loL,nl); hiL=std::max(hiL,nl);
              }
              const double contrast=hiL-loL;
              const double protect=1-std::clamp((contrast-8)/25,0.0,1.0);
              for(int c=0;c<3;++c) chroma[c]=std::clamp((chromaSum[c]/weight-(q[c]-l))*clean*protect*.65,-5.0,5.0);
              const double gate=std::clamp((contrast-10)/25,0.0,1.0);
              sharp=std::clamp((l-sumL/9)*sharpen*gate*.35,-3.0,3.0);
              sharp=std::clamp(sharp,loL-l-1,hiL-l+1);
            }
            const double envelope=std::sin(pi*std::clamp(l/255,0.0,1.0));
            const double tone=target==1?envelope*(1-l/255):target==2?envelope*envelope:target==3?envelope*l/255:envelope;
            double noise=0;
            if(grain>0) {
              const double fine=grains_field(x+.5,y+.5,cell,0x48a21f9du);
              const double coarse=grains_field(x+.5,y+.5,cell*1.9,0x2b617ac3u);
              noise=grain*8*tone*((1-roughness*.6)*fine+roughness*.6*coarse);
            }
            double aiDelta=0;
            if(!ai.empty()) {
              const double u=((x+.5)/w-aiX)/aiW, v=((y+.5)/h-aiY)/aiH;
              if(u>=0 && u<1 && v>=0 && v<1) {
                const double gx=std::clamp(u*mapSide-.5,0.0,double(mapSide-1));
                const double gy=std::clamp(v*mapSide-.5,0.0,double(mapSide-1));
                const int mx0=int(gx),my0=int(gy),mx1=std::min(mx0+1,mapSide-1),my1=std::min(my0+1,mapSide-1);
                const double fx=gx-mx0,fy=gy-my0;
                const double weights[3]={.2126,.7152,.0722};
                for(int c=0;c<3;++c) {
                  auto at=[&](int a,int b){return double(ai[(size_t(b)*mapSide+a)*3+c]);};
                  const double mg=(at(mx0,my0)*(1-fx)+at(mx1,my0)*fx)*(1-fy)+(at(mx0,my1)*(1-fx)+at(mx1,my1)*fx)*fy;
                  const double z=q[c]/255.0;
                  // ABPN blend-layer curve, constrained to a common-channel shift.
                  // Keep original high-resolution texture; no generated face pixels.
                  aiDelta+=weights[c]*2*(mg-.5)*z*(1-z)*255;
                }
                aiDelta=std::clamp(aiDelta,-12.0,12.0)*aiStrength;
              }
            }
            const double delta=mask*(s+dodge*24*mid+detail)+sharp+noise+aiDelta;
            const double lo=-double(std::min({q[0],q[1],q[2]})),hi=255-double(std::max({q[0],q[1],q[2]}));
            const double shift=std::clamp(delta,lo,hi);
            for(int c=0;c<3;++c) d[c]=uint8_t(std::lround(std::clamp(d[c]+shift+chroma[c],0.0,255.0)));
          }
        }
        writer.write_rows(out.data(),toY-fromY);
      }
      writer.finish();
    };
    if(format=="jpeg") { JpegWriter writer(tmp,ow,oh,quality,&meta); pump(writer); }
    else { PngWriter writer(tmp,ow,oh,&meta); pump(writer); }
    if(::rename(tmp.c_str(),dst)!=0) fail(ENH_E_IO,"retouch rename failed");
    return ENH_OK;
  } catch(const Error& e) {
    ::unlink(tmp.c_str()); ENH_LOGW("grains retouch: %s",e.what()); return e.status();
  } catch(const std::bad_alloc&) {
    ::unlink(tmp.c_str()); return ENH_E_OOM;
  } catch(const std::exception& e) {
    ::unlink(tmp.c_str()); ENH_LOGW("grains retouch: %s",e.what()); return ENH_E_INTERNAL;
  }
}
