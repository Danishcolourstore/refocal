// Internal helpers shared by the retouch core. Mirrors retouch_lab/engine/{filters,analysis,settings}.py.
#pragma once

#include <cmath>
#include <vector>

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include "cs_retouch/retouch.hpp"

namespace cs::retouch {

// ---- Python/NumPy semantics ------------------------------------------------------------
// int(round(x)) in Python rounds half to even; so does np.round.
inline int pyround(double x) { return static_cast<int>(std::nearbyint(x)); }
inline int pyint(double x) { return static_cast<int>(x); }   // int(x): truncation
inline double px(double iod, double k, double lo = 0.6) { return std::max(lo, k * iod); }

double median(std::vector<float> v);
double percentile(std::vector<float> v, double q);   // NumPy 'linear'
double robust_std(const std::vector<float>& v);
std::vector<float> masked_values(const cv::Mat& img1, const cv::Mat& mask8);   // img[mask]
double sum(const cv::Mat& m);                                                  // all channels

// ---- filters.py ------------------------------------------------------------------------
cv::Mat gauss(const cv::Mat& img, double sigma);
cv::Mat masked_gauss(const cv::Mat& img, const cv::Mat& weight, double sigma, double eps = 1e-4);
cv::Mat guided_filter(const cv::Mat& guide, const cv::Mat& src, double radius, double eps = 1e-3);
cv::Mat luminance(const cv::Mat& rgb);
cv::Mat rgb_to_lab(const cv::Mat& rgb);
cv::Mat lab_to_rgb(const cv::Mat& lab);
cv::Mat feather(const cv::Mat& mask, double sigma);
cv::Mat dilate_r(const cv::Mat& mask, double r);
cv::Mat erode_r(const cv::Mat& mask, double r);
cv::Mat ellipse_kernel(int size);
cv::Mat clip01(const cv::Mat& m);
cv::Mat clip(const cv::Mat& m, double lo, double hi);
cv::Mat blur101(const cv::Mat& m, double sigma);   // cv2.GaussianBlur(x, (0,0), s) default border
cv::Mat channel(const cv::Mat& m, int c);
cv::Mat expand3(const cv::Mat& m1);                 // x[..., None] broadcast to 3 channels
cv::Mat expand2(const cv::Mat& m1);

// ---- analysis.py landmark topology ------------------------------------------------------
extern const std::vector<int> FACE_OVAL, JAW, RIGHT_EYE, LEFT_EYE, RIGHT_LOWER_LID, LEFT_LOWER_LID,
    RIGHT_BROW, LEFT_BROW, LIPS_OUTER, NOSTRILS, NOSE_BASE, SKIN_SAMPLES, INNER_LIPS,
    RIGHT_IRIS_RING, LEFT_IRIS_RING;
bool is_forehead_top(int idx);
constexpr int RIGHT_IRIS = 468, LEFT_IRIS = 473;

std::vector<cv::Point2f> pts(const Face& f, const std::vector<int>& idx);
std::vector<cv::Point> round_pts(const std::vector<cv::Point2f>& p);
std::vector<cv::Point2f> expand_pts(const std::vector<cv::Point2f>& p, float k);
void fill_poly(cv::Mat& m, const std::vector<cv::Point2f>& p, double val = 1.0);

// ---- settings.py constants ---------------------------------------------------------------
namespace K {
constexpr double PORE_SIGMA = 0.0030, FINE_SIGMA = 0.0110, BLOTCH_SIGMA = 0.0800, COLOUR_SIGMA = 0.1500;
constexpr double SPOT_SMALL = 0.0025, SPOT_LARGE = 0.0350, SPOT_MIN_R = 0.0040, SPOT_MAX_R = 0.0450;
constexpr double SHINE_SIGMA = 0.0200, UNDER_EYE_DEPTH = 0.34;
}  // namespace K

// ---- masks.py -----------------------------------------------------------------------------
struct FaceMasks {
  cv::Mat skin, protect;     // CV_32F 0..1
  cv::Vec3d skin_lab_median;
  cv::Mat skin_raw, face_area, neck_area;
};
cv::Rect face_roi(const Face& f, int w, int h);
FaceMasks build_masks(const cv::Mat& roi, const Face& face, const std::vector<Face>& others);

// ---- layers.py / features.py ----------------------------------------------------------------
cv::Mat lock_mean(const cv::Mat& dy, const cv::Mat& m);

// AI results reused between preview and export for the same face (abpn._cached_run).
struct AiCache {
  struct Entry { cv::Mat out; int side; };
  std::map<std::pair<int, int>, Entry> items;   // (face index, model) -> output
};
constexpr int kAbpnMinFaceSide = 220;   // full-resolution crop side below which the AI adds nothing visible

struct FullRes {            // the full-resolution photo and this ROI's offset in the scaled image
  const cv::Mat* rgb = nullptr;
  int ox = 0, oy = 0;
};
std::map<std::string, cv::Mat> build_face_layers(const cv::Mat& roi, const Face& face, const FaceMasks& masks,
                                                 bool keep_moles, const AiRunner& ai,
                                                 std::vector<cv::Vec3d>* spots_out, double scale = 1.0,
                                                 FullRes full = {}, AiCache* cache = nullptr, int face_index = -1);
void heal_disc(cv::Mat& img, double x, double y, double r);
void apply_protect(cv::Mat& out, const cv::Mat& base, const std::vector<cv::Vec3d>& discs, double scale,
                   int ox, int oy);

// ---- abpn.py ---------------------------------------------------------------------------------
cv::Rect abpn_crop_box(const Face& f);
cv::Mat abpn_skin_layer(const cv::Mat& crop, const AiRunner& ai, AiCache* cache = nullptr, int key = -1);
cv::Mat abpn_blemish_map(const cv::Mat& crop, const AiRunner& ai, AiCache* cache = nullptr, int key = -1);

}  // namespace cs::retouch
