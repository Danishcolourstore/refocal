// Port of retouch_lab/engine/masks.py: skin and protection masks for one face.
#include "internal.hpp"

namespace cs::retouch {

cv::Rect face_roi(const Face& f, int w, int h) {
  const double iod = f.iod();
  const auto p = pts(f, FACE_OVAL);
  float xmin = p[0].x, xmax = p[0].x, ymin = p[0].y, ymax = p[0].y;
  for (const auto& q : p) {
    xmin = std::min(xmin, q.x); xmax = std::max(xmax, q.x);
    ymin = std::min(ymin, q.y); ymax = std::max(ymax, q.y);
  }
  const int x0 = pyint(std::max(0.0, xmin - 0.45 * iod));
  const int y0 = pyint(std::max(0.0, ymin - 0.55 * iod));
  const int x1 = pyint(std::min(double(w), xmax + 0.45 * iod));
  const int y1 = pyint(std::min(double(h), ymax + 1.40 * iod));
  return cv::Rect(x0, y0, x1 - x0, y1 - y0);
}

static cv::Mat gt(const cv::Mat& m, double t) { return m > t; }   // CV_8U 0/255

static cv::Mat f32(const cv::Mat& m8) {
  cv::Mat o;
  m8.convertTo(o, CV_32F, 1.0 / 255.0);
  return o;
}

cv::Rect face_region(const Face& f, int w, int h) { return face_roi(f, w, h); }

FaceMasks build_masks(const cv::Mat& roi, const Face& face, const std::vector<Face>& others) {
  const int H = roi.rows, W = roi.cols;
  const double iod_full = face.iod();
  const double s = std::min(1.0, 160.0 / iod_full);
  const int ws = std::max(8, pyround(W * s)), hs = std::max(8, pyround(H * s));
  cv::Mat small;
  if (s < 1) cv::resize(roi, small, cv::Size(ws, hs), 0, 0, cv::INTER_AREA);
  else small = roi;
  const Face f = face.scaled(s);
  const double iod = f.iod();
  const cv::Size sz(small.cols, small.rows);
  cv::Mat lab = rgb_to_lab(small);
  cv::Mat L = channel(lab, 0), a = channel(lab, 1), b = channel(lab, 2);

  // 1. Face region prior
  auto oval = pts(f, FACE_OVAL);
  for (size_t i = 0; i < FACE_OVAL.size(); ++i)
    if (is_forehead_top(FACE_OVAL[i])) oval[i].y = static_cast<float>(oval[i].y - 0.18 * iod);
  oval = expand_pts(oval, 1.03f);
  cv::Mat face_prior = cv::Mat::zeros(sz, CV_32F);
  fill_poly(face_prior, oval);
  const auto jaw = pts(f, JAW);
  const cv::Point2f eyes_mid = (f.lm[RIGHT_IRIS] + f.lm[LEFT_IRIS]) * 0.5f;
  cv::Point2f down = f.lm[152] - eyes_mid;
  down *= 1.0f / std::max(1e-6f, std::sqrt(down.dot(down)));
  std::vector<cv::Point2f> neck(jaw);
  for (auto it = jaw.rbegin(); it != jaw.rend(); ++it)
    neck.push_back(*it + down * static_cast<float>(1.0 * iod));
  cv::Mat neck_prior = cv::Mat::zeros(sz, CV_32F);
  fill_poly(neck_prior, neck);
  cv::Mat prior = cv::max(face_prior, 0.85f * neck_prior.mul(1.0f - face_prior));
  for (const auto& o : others) {
    const Face oo = o.scaled(s);
    cv::Mat excl = cv::Mat::zeros(sz, CV_32F);
    fill_poly(excl, expand_pts(pts(oo, FACE_OVAL), 1.12f));
    prior = prior.mul(1.0f - excl);
  }
  prior = feather(prior, 0.04 * iod);

  // 2. This person's skin colour
  cv::Mat sample = cv::Mat::zeros(sz, CV_8U);
  for (const auto& p : pts(f, SKIN_SAMPLES))
    cv::circle(sample, cv::Point(pyint(p.x), pyint(p.y)), std::max(1, pyint(0.07 * iod)), 1, -1);
  cv::Mat eyes_lips = cv::Mat::zeros(sz, CV_32F);
  for (const auto* loop : {&RIGHT_EYE, &LEFT_EYE, &LIPS_OUTER}) fill_poly(eyes_lips, pts(f, *loop));
  cv::Mat sel = (sample > 0) & (eyes_lips == 0);
  if (cv::countNonZero(sel) < 20) sel = face_prior > 0;
  // Beard, stubble, hair or deep shadow can sit on the sample points (profiles, bearded men).
  // Skin is the brighter part of the face: drop sample pixels far below the face's typical brightness.
  {
    const cv::Mat face_px = (face_prior > 0.5) & (eyes_lips == 0);
    if (cv::countNonZero(face_px) > 50) {
      const double ref = percentile(masked_values(L, face_px), 70);
      cv::Mat keep = sel & gt(L, ref - 22);
      if (cv::countNonZero(keep) >= 20) sel = keep;
      else sel = face_px & gt(L, ref - 22) & (L < ref + 15);
    }
  }
  const double mL = median(masked_values(L, sel)), ma = median(masked_values(a, sel)),
               mb = median(masked_values(b, sel));
  cv::Mat chroma;
  cv::sqrt(a.mul(a) + b.mul(b), chroma);
  const double cmed = median(masked_values(chroma, sel));
  cv::Mat hue(sz, CV_32F);
  for (int y = 0; y < sz.height; ++y)
    for (int x = 0; x < sz.width; ++x) hue.at<float>(y, x) = std::atan2(b.at<float>(y, x), a.at<float>(y, x));
  const auto hsel = masked_values(hue, sel);
  std::vector<float> sins, coss;
  for (float hh : hsel) { sins.push_back(std::sin(hh)); coss.push_back(std::cos(hh)); }
  const double mh = std::atan2(median(sins), median(coss));
  auto wrap = [](double d) { return std::atan2(std::sin(d), std::cos(d)); };
  cv::Mat dh(sz, CV_32F);
  for (int y = 0; y < sz.height; ++y)
    for (int x = 0; x < sz.width; ++x) dh.at<float>(y, x) = float(std::fabs(wrap(float(hue.at<float>(y, x) - mh))));
  std::vector<float> dsel;
  for (float hh : hsel) dsel.push_back(float(std::fabs(wrap(float(hh - mh)))));
  const double sh = std::max(7.0 * CV_PI / 180.0, 1.4826 * median(dsel) * 1.8);
  cv::Mat colour(sz, CV_32F);
  for (int y = 0; y < sz.height; ++y)
    for (int x = 0; x < sz.width; ++x) {
      const double q = dh.at<float>(y, x) / sh;
      colour.at<float>(y, x) = float(std::exp(-0.5 * q * q));
    }
  colour = colour.mul(clip((L - (mL - 38)) / 10.0, 0, 1));
  const cv::Mat ker15 = ellipse_kernel(2 * std::max(1, pyint(0.15 * iod)) + 1);
  cv::Mat er;
  cv::erode(face_prior, er, ker15);
  const cv::Mat core0 = er > 0.5;
  cv::Mat bright = clip((L - mL) / 18.0, 0, 1);
  cv::Mat floor_m(sz, CV_32F);
  for (int y = 0; y < sz.height; ++y)
    for (int x = 0; x < sz.width; ++x)
      floor_m.at<float>(y, x) = core0.at<uint8_t>(y, x)
                                    ? float(0.55 * cmed * (1 - 0.95 * bright.at<float>(y, x)))
                                    : float(0.55 * cmed);
  colour = colour.mul(clip((chroma - floor_m) / std::max(0.2 * cmed, 1.0), 0, 1));
  cv::Mat weak = clip(1.0 - chroma / std::max(0.4 * cmed, 1.0), 0, 1).mul(f32(core0)).mul(bright);
  colour = cv::max(colour, weak);
  const bool mono = cmed < 3.0;
  if (mono) {
    // Black-and-white photo: there is no hue to go on. Use the face shape plus a brightness
    // window around the skin; jewellery and hair are still caught by the texture rules below.
    colour = clip((L - (mL - 30)) / 10.0, 0, 1).mul(clip(((mL + 30) - L) / 10.0, 0, 1));
  }
  colour = blur101(colour, std::max(0.6, 0.01 * iod));
  cv::Mat skin = prior.mul(colour);

  // 3. Protection
  cv::Mat prot = cv::Mat::zeros(sz, CV_32F);
  for (const auto* loop : {&RIGHT_EYE, &LEFT_EYE}) fill_poly(prot, expand_pts(pts(f, *loop), 1.15f));
  prot = dilate_r(prot, 0.06 * iod);
  cv::Mat brows = cv::Mat::zeros(sz, CV_32F);
  for (const auto* loop : {&RIGHT_BROW, &LEFT_BROW}) {
    std::vector<cv::Point> hull;
    cv::convexHull(round_pts(pts(f, *loop)), hull);
    cv::fillConvexPoly(brows, hull, cv::Scalar(1.0));
  }
  prot = cv::max(prot, dilate_r(brows, 0.045 * iod));
  cv::Mat lips = cv::Mat::zeros(sz, CV_32F);
  fill_poly(lips, pts(f, LIPS_OUTER));
  prot = cv::max(prot, dilate_r(lips, 0.025 * iod));
  {
    std::vector<cv::Point> hull;
    cv::convexHull(round_pts(pts(f, NOSE_BASE)), hull);
    cv::Mat nose = cv::Mat::zeros(sz, CV_32F);
    cv::fillConvexPoly(nose, hull, cv::Scalar(1.0));
    prot = cv::max(prot, dilate_r(nose, 0.02 * iod));
  }
  for (const auto& p : pts(f, NOSTRILS))
    cv::circle(prot, cv::Point(pyint(p.x), pyint(p.y)), std::max(1, pyint(0.035 * iod)), cv::Scalar(1.0), -1);
  const cv::Mat inprior = prior > 0;
  cv::Mat vivid = (chroma > cmed + 18) & inprior;
  cv::Mat gold = (L > mL + 22) & (b > mb + 12) & inprior;
  cv::Mat lw = L / 100.0;
  cv::Mat hp = cv::abs(lw - blur101(lw, std::max(0.8, 0.02 * iod)));
  cv::Mat energy = blur101(hp, std::max(1.0, 0.03 * iod));
  const double e_ref = median(masked_values(energy, sel)) + 1e-4;
  const cv::Mat core = core0;   // same erosion of face_prior
  const cv::Mat outside = inprior & ~core, inside = inprior & core;
  cv::Mat busy = (outside & gt(energy, 3.5 * e_ref)) | (inside & gt(energy, 6.0 * e_ref));
  cv::Mat bright2 = (L > mL + 12) & (mono ? cv::Mat(sz, CV_8U, cv::Scalar(255)) : cv::Mat(chroma < 0.6 * cmed));
  // inside the face a smooth bright spot is skin shine, not a stone: needs strong fine detail
  cv::Mat pearl = bright2 & (outside | gt(energy, 4.5 * e_ref)) & inprior;
  cv::Mat jewel = f32(vivid | gold | pearl | busy);
  prot = cv::max(prot, dilate_r(jewel, 0.03 * iod));
  cv::Mat prot_soft = feather(prot, 0.012 * iod);

  cv::Mat skin_raw = skin.clone();
  skin = skin.mul(1.0f - prot_soft);

  // 4. Full resolution, snapped to edges
  cv::Mat skin_full, prot_full;
  if (s < 1) {
    cv::resize(skin, skin_full, cv::Size(W, H), 0, 0, cv::INTER_LINEAR);
    cv::resize(prot_soft, prot_full, cv::Size(W, H), 0, 0, cv::INTER_LINEAR);
  } else {
    skin_full = skin;
    prot_full = prot_soft;
  }
  const cv::Mat guide = luminance(roi);
  skin_full = guided_filter(guide, skin_full, std::max(2.0, 0.02 * iod_full), 2e-3);
  skin_full = clip01(skin_full).mul(1.0f - prot_full);
  skin_full.setTo(0, skin_full < 0.02);
  auto up = [&](const cv::Mat& x) {
    if (s >= 1) return x.clone();
    cv::Mat o;
    cv::resize(x, o, cv::Size(W, H), 0, 0, cv::INTER_LINEAR);
    return o;
  };
  FaceMasks fm;
  fm.skin = skin_full;
  fm.protect = prot_full;
  fm.skin_lab_median = {mL, ma, mb};
  fm.skin_raw = clip01(up(skin_raw));
  fm.face_area = up(feather(face_prior, 0.05 * iod));
  fm.neck_area = up(feather(neck_prior.mul(1.0f - face_prior), 0.05 * iod));
  return fm;
}

}  // namespace cs::retouch
