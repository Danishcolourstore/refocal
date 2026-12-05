// Colour Store shared retouch core.
//
// C++ port of the Retouch Lab Python engine (reference/retouch_lab_v1_1), which is the
// photographic reference: every function here mirrors one function there, with the same
// constants, so results can be checked against it (tools/retouch_parity.py).
//
// The core does image maths only. The platform supplies:
//   - face landmarks (MediaPipe Face Mesh / Face Landmarker, 478 points per face)
//   - optionally, an AI runner for the two ABPN networks (ONNX Runtime on every platform)
// Images are float32 RGB 0..1 (CV_32FC3) in the file's own colour space.
#pragma once

#include <array>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include <opencv2/core.hpp>

namespace cs::retouch {

constexpr int kLandmarks = 478;
struct AiCache;

struct Face {
  std::vector<cv::Point2f> lm;   // kLandmarks points, image pixels
  float score = 1.f;
  double iod() const;            // distance between the two iris centres
  Face scaled(double s) const;
  Face shifted(double dx, double dy) const;
};

// Runs one of the two ABPN networks. Input is NHWC-ordered H x W x 3 float32 in [-1, 1]
// (512x512 for the generator, 768x768 for the detector). Returns the raw network output:
// generator -> 512x512x3 blend layer (0.5 = no change); detector -> 768x768x1 logits.
enum class AiModel { Generator = 0, Detector = 1 };
using AiRunner = std::function<cv::Mat(AiModel, const cv::Mat&)>;

// Region of the image a face's retouching can touch (masks.face_roi).
cv::Rect face_region(const Face& f, int w, int h);

// Layer order of the compositor (same as settings.LAYERS).
extern const std::array<const char*, 13> kLayerNames;

struct Settings {
  double global_intensity = 100;
  double blemish = 85, even_tone = 45, even_colour = 35, dodge_burn = 45, smoothing = 20;
  double texture = 50;  // 50 = original
  double under_eye = 45, shine = 45, ai_skin = 60, teeth = 30, eyes = 25, neck_match = 40;
  bool use_ai = true;
  bool keep_moles = true;
  std::vector<cv::Vec3d> heals;     // manual heal spots: x, y, r in full-res pixels
  std::vector<cv::Vec3d> protects;  // manual protect discs: x, y, r in full-res pixels
  double weight(const std::string& layer) const;
};

struct FaceLayers {
  cv::Rect box;                              // in the image at this scale
  std::map<std::string, cv::Mat> layers;     // CV_16FC1 (luminance) or CV_16FC3 deltas
  cv::Mat skin;                              // CV_16FC1
  std::vector<cv::Vec3d> spots;              // detected blemishes, image coords
};

struct LayerSet {
  double scale = 1.0;
  cv::Size size;
  cv::Mat base;                              // CV_32FC3 at this scale
  std::vector<FaceLayers> faces;
  bool keep_moles = true;
};

class RetouchJob {
 public:
  RetouchJob(cv::Mat rgb, std::vector<Face> faces, int preview_edge = 2048, AiRunner ai = nullptr);
  double preview_scale() const { return preview_scale_; }
  const std::vector<Face>& faces() const { return faces_; }
  const LayerSet& prepare(double scale, bool keep_moles = true);
  cv::Mat render(const Settings& s, double scale, const cv::Rect* region = nullptr);
  cv::Mat render_full(const Settings& s) { return render(s, 1.0); }
  cv::Mat overlay(double scale, bool keep_moles = true);
  std::vector<cv::Vec3d> spots(double scale, bool keep_moles = true);
  void drop(double scale);                   // free a cached layer set (memory on mobile)

 private:
  cv::Mat base(double scale) const;
  void apply_manual(cv::Mat& out, const Settings& s, const LayerSet& ls, int ox, int oy) const;
  cv::Mat rgb_;
  std::vector<Face> faces_;
  double preview_scale_;
  AiRunner ai_;
  std::shared_ptr<AiCache> ai_cache_;
  std::map<long long, std::unique_ptr<LayerSet>> sets_;
};

}  // namespace cs::retouch
