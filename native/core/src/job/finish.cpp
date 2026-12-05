// SPDX-License-Identifier: Apache-2.0
// Grains finishing: applies the shared retouch core (native/retouch, port of Colour Store's
// Retouch Lab) to the decoded photo inside enh_grains_retouch, so preview, 100% inspection and
// full-size export all run the same code and keep the file's ICC profile and EXIF.
#include "job/finish.hpp"

#include <algorithm>
#include <cmath>
#include <memory>
#include <mutex>
#include <string>

#include <opencv2/core.hpp>

#include "cs_retouch/retouch.hpp"

namespace enh::finish {
namespace {
namespace rt = cs::retouch;

struct Cached {
  std::string key;
  cv::Rect crop;
  std::unique_ptr<rt::RetouchJob> job;
};
std::mutex g_mu;
Cached g_cache;   // one photo at a time: the layers of the last photo stay ready for slider moves

double num(const nlohmann::json& s, const char* k, double def) {
  if (!s.contains(k)) return def;
  const double v = s.at(k).get<double>();
  if (!std::isfinite(v) || v < 0 || v > 100) throw std::invalid_argument("bad finish setting");
  return v;
}
}  // namespace

bool requested(const nlohmann::json& p) { return p.contains("finish") && p.at("finish").is_object(); }

void apply(const nlohmann::json& p, const std::string& input, int w, int h, const PixelFn& px) {
  const auto& f = p.at("finish");
  const auto& list = f.at("faces");
  if (!list.is_array() || list.size() > 30) throw std::invalid_argument("bad finish faces");
  std::vector<rt::Face> faces;
  std::string key = input + "|" + std::to_string(w) + "x" + std::to_string(h);
  for (const auto& j : list) {
    if (!j.is_array() || j.size() != size_t(2 * rt::kLandmarks)) throw std::invalid_argument("bad finish landmarks");
    rt::Face fc;
    fc.lm.resize(rt::kLandmarks);
    for (int i = 0; i < rt::kLandmarks; ++i) {
      const double x = j[2 * i].get<double>(), y = j[2 * i + 1].get<double>();
      if (!std::isfinite(x) || !std::isfinite(y) || x < -0.5 || x > 1.5 || y < -0.5 || y > 1.5)
        throw std::invalid_argument("bad finish landmark");
      fc.lm[i] = cv::Point2f(float(x * w), float(y * h));
    }
    key += "|" + std::to_string(fc.lm[1].x) + "," + std::to_string(fc.lm[1].y);
    faces.push_back(std::move(fc));
  }
  if (faces.empty()) return;
  const auto& s = f.contains("settings") ? f.at("settings") : nlohmann::json::object();
  rt::Settings st;
  st.global_intensity = num(s, "intensity", st.global_intensity);
  st.blemish = num(s, "blemish", st.blemish);
  st.even_tone = num(s, "even_tone", st.even_tone);
  st.even_colour = num(s, "even_colour", st.even_colour);
  st.dodge_burn = num(s, "dodge_burn", st.dodge_burn);
  st.smoothing = num(s, "smoothing", st.smoothing);
  st.texture = num(s, "texture", st.texture);
  st.under_eye = num(s, "under_eye", st.under_eye);
  st.shine = num(s, "shine", st.shine);
  st.teeth = num(s, "teeth", st.teeth);
  st.eyes = num(s, "eyes", st.eyes);
  st.neck_match = num(s, "neck_match", st.neck_match);
  st.use_ai = false;   // the AI layers run on the Mac; Android adds them in a later release
  st.keep_moles = s.value("keep_moles", true);
  if (st.global_intensity <= 0) return;

  // Only the faces' regions are decoded to float: a 33 MP photo would need 400 MB otherwise.
  cv::Rect crop;
  for (const auto& fc : faces) {
    if (fc.iod() < 10) continue;
    const cv::Rect r = rt::face_region(fc, w, h);
    crop = crop.area() ? (crop | r) : r;
  }
  if (crop.width < 8 || crop.height < 8) return;
  key += "|" + std::to_string(crop.x) + "," + std::to_string(crop.y) + "," + std::to_string(crop.width) + "," +
         std::to_string(crop.height) + (st.keep_moles ? "|m" : "|-");

  std::lock_guard<std::mutex> lock(g_mu);
  if (g_cache.key != key || !g_cache.job) {
    g_cache.job.reset();
    cv::Mat rgb(crop.height, crop.width, CV_32FC3);
    for (int y = 0; y < crop.height; ++y) {
      auto* row = rgb.ptr<cv::Vec3f>(y);
      for (int x = 0; x < crop.width; ++x) {
        const uint8_t* q = px(crop.x + x, crop.y + y);
        row[x] = cv::Vec3f(q[0] / 255.f, q[1] / 255.f, q[2] / 255.f);
      }
    }
    std::vector<rt::Face> local;
    for (const auto& fc : faces) local.push_back(fc.shifted(crop.x, crop.y));   // shifted() moves the origin to (x, y)
    g_cache.job = std::make_unique<rt::RetouchJob>(rgb, local, 1 << 30, nullptr);
    g_cache.key = key;
    g_cache.crop = crop;
  }
  const cv::Mat out = g_cache.job->render(st, 1.0);
  for (int y = 0; y < crop.height; ++y) {
    const auto* row = out.ptr<cv::Vec3f>(y);
    for (int x = 0; x < crop.width; ++x) {
      uint8_t* q = px(crop.x + x, crop.y + y);
      for (int c = 0; c < 3; ++c)
        q[c] = uint8_t(std::clamp(std::lround(double(row[x][c]) * 255.0), 0L, 255L));
    }
  }
}

void release() {
  std::lock_guard<std::mutex> lock(g_mu);
  g_cache = Cached{};
}

}  // namespace enh::finish
