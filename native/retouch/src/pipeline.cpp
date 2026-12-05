// Port of retouch_lab/engine/pipeline.py and settings.py: build layers once, mix them by slider value.
// The original pixels are never modified; output size always equals input size.
#include "internal.hpp"

namespace cs::retouch {

const std::array<const char*, 13> kLayerNames = {"blemish", "blemish_ai", "ai_skin", "even_tone", "even_colour",
                                                 "dodge_burn", "smoothing", "texture", "under_eye", "shine",
                                                 "teeth", "eyes", "neck_match"};

double Settings::weight(const std::string& layer) const {
  if (layer == "texture") return (texture - 50.0) / 50.0;
  if (layer == "blemish_ai") return use_ai ? blemish / 100.0 : 0.0;
  if (layer == "ai_skin") return use_ai ? ai_skin / 100.0 : 0.0;
  const std::map<std::string, double> v = {{"blemish", blemish},     {"even_tone", even_tone},
                                           {"even_colour", even_colour}, {"dodge_burn", dodge_burn},
                                           {"smoothing", smoothing}, {"under_eye", under_eye},
                                           {"shine", shine},         {"teeth", teeth},
                                           {"eyes", eyes},           {"neck_match", neck_match}};
  const auto it = v.find(layer);
  return it == v.end() ? 0.0 : it->second / 100.0;
}

RetouchJob::RetouchJob(cv::Mat rgb, std::vector<Face> faces, int preview_edge, AiRunner ai)
    : rgb_(std::move(rgb)), faces_(std::move(faces)), ai_(std::move(ai)), ai_cache_(std::make_shared<AiCache>()) {
  CV_Assert(rgb_.type() == CV_32FC3);
  preview_scale_ = std::min(1.0, double(preview_edge) / std::max(rgb_.rows, rgb_.cols));
}

cv::Mat RetouchJob::base(double scale) const {
  if (scale >= 1.0) return rgb_;
  cv::Mat out;
  const int w = std::max(1, pyround(rgb_.cols * scale)), h = std::max(1, pyround(rgb_.rows * scale));
  cv::resize(rgb_, out, cv::Size(w, h), 0, 0, cv::INTER_AREA);
  return out;
}

static long long key_of(double scale) { return static_cast<long long>(std::llround(scale * 1e6)); }

const LayerSet& RetouchJob::prepare(double scale, bool keep_moles) {
  const long long key = key_of(scale);
  auto it = sets_.find(key);
  if (it != sets_.end() && it->second->keep_moles == keep_moles) return *it->second;
  auto ls = std::make_unique<LayerSet>();
  ls->scale = scale;
  ls->base = base(scale);
  ls->keep_moles = keep_moles;
  const int w = ls->base.cols, h = ls->base.rows;
  ls->size = cv::Size(w, h);
  const double sx = double(w) / rgb_.cols;
  std::vector<Face> scaled;
  for (const auto& f : faces_) scaled.push_back(f.scaled(sx));
  for (size_t n = 0; n < faces_.size(); ++n) {
    const Face& f = scaled[n];
    if (f.iod() < 10) continue;
    const cv::Rect box = face_roi(f, w, h);
    if (box.width < 8 || box.height < 8) continue;
    const cv::Mat roi = ls->base(box);
    const Face fl = f.shifted(box.x, box.y);
    std::vector<Face> others;
    for (size_t j = 0; j < scaled.size(); ++j)
      if (j != n) others.push_back(scaled[j].shifted(box.x, box.y));
    const FaceMasks masks = build_masks(roi, fl, others);
    FaceLayers fls;
    fls.box = box;
    std::vector<cv::Vec3d> spots;
    fls.layers = build_face_layers(roi, fl, masks, keep_moles, ai_, &spots, sx, FullRes{&rgb_, box.x, box.y},
                                   ai_cache_.get(), int(n));
    masks.skin.convertTo(fls.skin, CV_16F);
    for (const auto& s : spots) fls.spots.push_back({s[0] + box.x, s[1] + box.y, s[2]});
    ls->faces.push_back(std::move(fls));
  }
  auto& ref = sets_[key];
  ref = std::move(ls);
  return *ref;
}

void RetouchJob::drop(double scale) { sets_.erase(key_of(scale)); }

cv::Mat RetouchJob::render(const Settings& s, double scale, const cv::Rect* region) {
  const LayerSet& ls = prepare(scale, s.keep_moles);
  const double g = s.global_intensity / 100.0;
  const cv::Rect R = region ? *region : cv::Rect(0, 0, ls.base.cols, ls.base.rows);
  cv::Mat out = ls.base(R).clone();
  for (const auto& fl : ls.faces) {
    const cv::Rect I = fl.box & R;
    if (I.empty()) continue;
    const cv::Rect src(I.x - fl.box.x, I.y - fl.box.y, I.width, I.height);
    const cv::Rect dst(I.x - R.x, I.y - R.y, I.width, I.height);
    cv::Mat acc = cv::Mat::zeros(I.size(), CV_32FC3);
    for (const char* name : kLayerNames) {
      const double wgt = s.weight(name) * g;
      const auto it = fl.layers.find(name);
      if (wgt == 0 || it == fl.layers.end()) continue;
      cv::Mat d;
      it->second(src).convertTo(d, CV_32F);
      if (d.channels() == 1) d = expand3(d);
      acc += static_cast<float>(wgt) * d;
    }
    out(dst) += acc;
  }
  out = clip01(out);
  apply_manual(out, s, ls, R.x, R.y);
  return out;
}

void RetouchJob::apply_manual(cv::Mat& out, const Settings& s, const LayerSet& ls, int ox, int oy) const {
  const double sc = double(ls.base.cols) / rgb_.cols;
  const int H = out.rows, W = out.cols;
  for (const auto& h : s.heals) {
    const double xs = h[0] * sc - ox, ys = h[1] * sc - oy, rs = h[2] * sc;
    if (-3 * rs < xs && xs < W + 3 * rs && -3 * rs < ys && ys < H + 3 * rs) heal_disc(out, xs, ys, rs);
  }
  if (!s.protects.empty()) {
    const cv::Mat b = ls.base(cv::Rect(ox, oy, W, H));
    apply_protect(out, b, s.protects, sc, ox, oy);
  }
  out = clip01(out);
}

cv::Mat RetouchJob::overlay(double scale, bool keep_moles) {
  const LayerSet& ls = prepare(scale, keep_moles);
  cv::Mat mask = cv::Mat::zeros(ls.base.size(), CV_32F);
  for (const auto& fl : ls.faces) {
    cv::Mat sk;
    fl.skin.convertTo(sk, CV_32F);
    cv::Mat r = mask(fl.box);
    cv::max(r, sk, r);
  }
  return mask;
}

std::vector<cv::Vec3d> RetouchJob::spots(double scale, bool keep_moles) {
  const LayerSet& ls = prepare(scale, keep_moles);
  std::vector<cv::Vec3d> out;
  for (const auto& fl : ls.faces) out.insert(out.end(), fl.spots.begin(), fl.spots.end());
  return out;
}

}  // namespace cs::retouch
