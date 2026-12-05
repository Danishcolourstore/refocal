// Port of retouch_lab/engine/filters.py plus NumPy-compatible statistics and landmark helpers.
#include <algorithm>
#include <numeric>

#include "internal.hpp"

namespace cs::retouch {

// ---- statistics --------------------------------------------------------------------------
double median(std::vector<float> v) {
  if (v.empty()) return std::nan("");
  const size_t n = v.size(), h = n / 2;
  std::nth_element(v.begin(), v.begin() + h, v.end());
  const float hi = v[h];
  if (n % 2) return hi;
  const float lo = *std::max_element(v.begin(), v.begin() + h);
  return static_cast<float>((lo + hi) * 0.5f);
}

double percentile(std::vector<float> v, double q) {
  if (v.empty()) return std::nan("");
  const double idx = q / 100.0 * double(v.size() - 1);
  const size_t lo = static_cast<size_t>(std::floor(idx));
  const size_t hi = std::min(lo + 1, v.size() - 1);
  std::nth_element(v.begin(), v.begin() + lo, v.end());
  const double a = v[lo];
  double b = a;
  if (hi != lo) b = *std::min_element(v.begin() + lo + 1, v.end());
  const double t = idx - double(lo);
  // numpy _lerp
  return t >= 0.5 ? b - (b - a) * (1.0 - t) : a + (b - a) * t;
}

double robust_std(const std::vector<float>& v) {
  if (v.empty()) return 0.0;
  const float med = static_cast<float>(median(v));
  std::vector<float> d(v.size());
  for (size_t i = 0; i < v.size(); ++i) d[i] = std::fabs(v[i] - med);
  return 1.4826 * median(std::move(d));
}

std::vector<float> masked_values(const cv::Mat& img, const cv::Mat& mask8) {
  CV_Assert(img.type() == CV_32F && mask8.type() == CV_8U && img.size() == mask8.size());
  std::vector<float> out;
  for (int y = 0; y < img.rows; ++y) {
    const float* p = img.ptr<float>(y);
    const uint8_t* m = mask8.ptr<uint8_t>(y);
    for (int x = 0; x < img.cols; ++x)
      if (m[x]) out.push_back(p[x]);
  }
  return out;
}

double sum(const cv::Mat& m) {
  const cv::Scalar s = cv::sum(m);
  return s[0] + s[1] + s[2] + s[3];
}

// ---- filters -----------------------------------------------------------------------------
cv::Mat gauss(const cv::Mat& img, double sigma) {
  if (sigma <= 0.3) return img.clone();
  const int h = img.rows, w = img.cols;
  cv::Mat out;
  if (sigma <= 6.0) {
    cv::GaussianBlur(img, out, cv::Size(0, 0), sigma, 0, cv::BORDER_REFLECT);
    return out;
  }
  const double f = sigma / 3.0;
  const int sw = std::max(4, pyround(w / f)), sh = std::max(4, pyround(h / f));
  cv::Mat small;
  cv::resize(img, small, cv::Size(sw, sh), 0, 0, cv::INTER_AREA);
  const double real_f = double(w) / sw;
  cv::GaussianBlur(small, small, cv::Size(0, 0), sigma / real_f, 0, cv::BORDER_REFLECT);
  cv::resize(small, out, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
  return out;
}

cv::Mat masked_gauss(const cv::Mat& img, const cv::Mat& weight, double sigma, double eps) {
  cv::Mat num, den;
  if (img.channels() > 1) {
    cv::Mat wn;
    std::vector<cv::Mat> ws(img.channels(), weight);
    cv::merge(ws, wn);
    num = gauss(img.mul(wn), sigma);
    cv::Mat d1 = cv::max(gauss(weight, sigma), eps);
    std::vector<cv::Mat> ds(img.channels(), d1);
    cv::merge(ds, den);
  } else {
    num = gauss(img.mul(weight), sigma);
    den = cv::max(gauss(weight, sigma), eps);
  }
  cv::Mat out;
  cv::divide(num, den, out);
  return out;
}

static cv::Mat box(const cv::Mat& img, int r) {
  cv::Mat out;
  cv::boxFilter(img, out, -1, cv::Size(2 * r + 1, 2 * r + 1), cv::Point(-1, -1), true, cv::BORDER_REFLECT);
  return out;
}

cv::Mat guided_filter(const cv::Mat& guide, const cv::Mat& src, double radius, double eps) {
  const int h = guide.rows, w = guide.cols;
  const int subsample = std::max(1, pyint(radius / 4));
  cv::Mat gs, ss;
  if (subsample > 1) {
    cv::resize(guide, gs, cv::Size(std::max(2, w / subsample), std::max(2, h / subsample)), 0, 0, cv::INTER_AREA);
    cv::resize(src, ss, gs.size(), 0, 0, cv::INTER_AREA);
  } else {
    gs = guide;
    ss = src;
  }
  const int r = std::max(1, pyround(radius / subsample));
  cv::Mat mean_i = box(gs, r), mean_p = box(ss, r);
  cv::Mat corr_ip = box(gs.mul(ss), r);
  cv::Mat var_i = box(gs.mul(gs), r) - mean_i.mul(mean_i);
  cv::Mat a;
  cv::divide(corr_ip - mean_i.mul(mean_p), var_i + eps, a);
  cv::Mat b = mean_p - a.mul(mean_i);
  cv::Mat mean_a = box(a, r), mean_b = box(b, r);
  if (subsample > 1) {
    cv::resize(mean_a, mean_a, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
    cv::resize(mean_b, mean_b, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
  }
  return mean_a.mul(guide) + mean_b;
}

cv::Mat luminance(const cv::Mat& rgb) {
  CV_Assert(rgb.type() == CV_32FC3);
  cv::Mat y(rgb.size(), CV_32F);
  for (int r = 0; r < rgb.rows; ++r) {
    const cv::Vec3f* p = rgb.ptr<cv::Vec3f>(r);
    float* o = y.ptr<float>(r);
    for (int c = 0; c < rgb.cols; ++c) o[c] = (0.2126f * p[c][0] + 0.7152f * p[c][1]) + 0.0722f * p[c][2];
  }
  return y;
}

cv::Mat clip(const cv::Mat& m, double lo, double hi) {
  cv::Mat o;
  cv::max(m, cv::Scalar::all(lo), o);   // all channels (a bare double would only reach channel 0)
  cv::min(o, cv::Scalar::all(hi), o);
  return o;
}
cv::Mat clip01(const cv::Mat& m) { return clip(m, 0.0, 1.0); }

cv::Mat rgb_to_lab(const cv::Mat& rgb) {
  cv::Mat lab;
  cv::cvtColor(clip01(rgb), lab, cv::COLOR_RGB2Lab);
  return lab;
}

cv::Mat lab_to_rgb(const cv::Mat& lab) {
  cv::Mat rgb;
  cv::cvtColor(lab, rgb, cv::COLOR_Lab2RGB);
  return rgb;
}

cv::Mat feather(const cv::Mat& mask, double sigma) { return clip01(gauss(mask, sigma)); }

cv::Mat ellipse_kernel(int size) { return cv::getStructuringElement(cv::MORPH_ELLIPSE, cv::Size(size, size)); }

cv::Mat dilate_r(const cv::Mat& mask, double r) {
  const int k = std::max(1, pyround(r));
  cv::Mat out;
  cv::dilate(mask, out, ellipse_kernel(2 * k + 1));
  return out;
}

cv::Mat erode_r(const cv::Mat& mask, double r) {
  const int k = std::max(1, pyround(r));
  cv::Mat out;
  cv::erode(mask, out, ellipse_kernel(2 * k + 1));
  return out;
}

cv::Mat blur101(const cv::Mat& m, double sigma) {
  cv::Mat out;
  cv::GaussianBlur(m, out, cv::Size(0, 0), sigma);
  return out;
}

cv::Mat channel(const cv::Mat& m, int c) {
  cv::Mat out;
  cv::extractChannel(m, out, c);
  return out;
}

cv::Mat expand3(const cv::Mat& m1) {
  cv::Mat out;
  cv::merge(std::vector<cv::Mat>{m1, m1, m1}, out);
  return out;
}

cv::Mat expand2(const cv::Mat& m1) {
  cv::Mat out;
  cv::merge(std::vector<cv::Mat>{m1, m1}, out);
  return out;
}

// ---- landmarks ----------------------------------------------------------------------------
const std::vector<int> FACE_OVAL = {10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379, 378,
                                    400, 377, 152, 148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21,
                                    54, 103, 67, 109};
const std::vector<int> JAW = {454, 323, 361, 288, 397, 365, 379, 378, 400, 377, 152,
                              148, 176, 149, 150, 136, 172, 58, 132, 93, 234};
const std::vector<int> RIGHT_EYE = {33, 7, 163, 144, 145, 153, 154, 155, 133, 173, 157, 158, 159, 160, 161, 246};
const std::vector<int> LEFT_EYE = {263, 249, 390, 373, 374, 380, 381, 382, 362, 398, 384, 385, 386, 387, 388, 466};
const std::vector<int> RIGHT_LOWER_LID = {33, 7, 163, 144, 145, 153, 154, 155, 133};
const std::vector<int> LEFT_LOWER_LID = {362, 382, 381, 380, 374, 373, 390, 249, 263};
const std::vector<int> RIGHT_BROW = {70, 63, 105, 66, 107, 55, 65, 52, 53, 46};
const std::vector<int> LEFT_BROW = {300, 293, 334, 296, 336, 285, 295, 282, 283, 276};
const std::vector<int> LIPS_OUTER = {61, 146, 91, 181, 84, 17, 314, 405, 321, 375,
                                     291, 409, 270, 269, 267, 0, 37, 39, 40, 185};
const std::vector<int> NOSTRILS = {64, 98, 240, 294, 327, 460, 79, 309};
const std::vector<int> NOSE_BASE = {98, 97, 2, 326, 327, 294, 278, 48, 64, 240, 460};
const std::vector<int> SKIN_SAMPLES = {205, 50, 187, 123, 425, 280, 411, 352, 151, 108, 337, 199, 200, 4};
const std::vector<int> INNER_LIPS = {78, 191, 80, 81, 82, 13, 312, 311, 310, 415,
                                     308, 324, 318, 402, 317, 14, 87, 178, 88, 95};
const std::vector<int> RIGHT_IRIS_RING = {469, 470, 471, 472};
const std::vector<int> LEFT_IRIS_RING = {474, 475, 476, 477};

bool is_forehead_top(int idx) {
  static const int t[] = {10, 338, 297, 332, 284, 109, 67, 103, 54, 21, 251, 162};
  return std::find(std::begin(t), std::end(t), idx) != std::end(t);
}

double Face::iod() const {
  // Eye distance, but never less than face height / 2.9: in profiles and turned heads the
  // eyes look close together and every size based on them would come out too small.
  const float dx = lm[RIGHT_IRIS].x - lm[LEFT_IRIS].x, dy = lm[RIGHT_IRIS].y - lm[LEFT_IRIS].y;
  const float hx = lm[10].x - lm[152].x, hy = lm[10].y - lm[152].y;
  return std::max(double(std::sqrt(dx * dx + dy * dy)), double(std::sqrt(hx * hx + hy * hy)) / 2.9);
}

Face Face::scaled(double s) const {
  Face f = *this;
  const float fs = static_cast<float>(s);
  for (auto& p : f.lm) p *= fs;
  return f;
}

Face Face::shifted(double dx, double dy) const {
  Face f = *this;
  const cv::Point2f d(static_cast<float>(dx), static_cast<float>(dy));
  for (auto& p : f.lm) p -= d;
  return f;
}

std::vector<cv::Point2f> pts(const Face& f, const std::vector<int>& idx) {
  std::vector<cv::Point2f> out;
  out.reserve(idx.size());
  for (int i : idx) out.push_back(f.lm[i]);
  return out;
}

std::vector<cv::Point> round_pts(const std::vector<cv::Point2f>& p) {
  std::vector<cv::Point> out;
  out.reserve(p.size());
  for (const auto& q : p) out.emplace_back(pyround(q.x), pyround(q.y));
  return out;
}

std::vector<cv::Point2f> expand_pts(const std::vector<cv::Point2f>& p, float k) {
  cv::Point2f c(0, 0);
  for (const auto& q : p) c += q;
  c *= 1.0f / float(p.size());
  std::vector<cv::Point2f> out;
  for (const auto& q : p) out.push_back(c + (q - c) * k);
  return out;
}

void fill_poly(cv::Mat& m, const std::vector<cv::Point2f>& p, double val) {
  std::vector<std::vector<cv::Point>> polys{round_pts(p)};
  cv::fillPoly(m, polys, cv::Scalar::all(val));
}

}  // namespace cs::retouch
