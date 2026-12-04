// Port of retouch_lab/engine/layers.py, features.py and abpn.py.
// Every layer is a full-strength correction ("delta") that the compositor adds, scaled by its slider.
// No pixel is invented by a neural network: frequency separation, healing, local tone/colour maths.
#include <algorithm>

#include "internal.hpp"

namespace cs::retouch {

namespace {
cv::Mat f32(const cv::Mat& m8) {
  cv::Mat o;
  m8.convertTo(o, CV_32F, 1.0 / 255.0);
  return o;
}

double mean_masked3(const cv::Mat& img3, const cv::Mat& mk) {
  // (img.mean(axis=2) * mk).sum() / max(mk.sum(), 1)
  double num = 0, den = 0;
  for (int y = 0; y < img3.rows; ++y) {
    const cv::Vec3f* p = img3.ptr<cv::Vec3f>(y);
    const float* m = mk.ptr<float>(y);
    for (int x = 0; x < img3.cols; ++x) {
      const float mean = (p[x][0] + p[x][1] + p[x][2]) / 3.0f;
      num += mean * m[x];
      den += m[x];
    }
  }
  return num / std::max(den, 1.0);
}

cv::Mat lab_delta(const cv::Mat& lab, const cv::Mat& dL, const cv::Mat& da, const cv::Mat& db) {
  std::vector<cv::Mat> ch;
  cv::split(lab, ch);
  if (!dL.empty()) ch[0] = ch[0] + dL;
  if (!da.empty()) ch[1] = ch[1] + da;
  if (!db.empty()) ch[2] = ch[2] + db;
  cv::Mat nw;
  cv::merge(ch, nw);
  return lab_to_rgb(nw) - lab_to_rgb(lab);
}

cv::Mat lab_delta_ab(const cv::Mat& lab, const cv::Mat& dab2) {
  std::vector<cv::Mat> d;
  cv::split(dab2, d);
  return lab_delta(lab, cv::Mat(), d[0], d[1]);
}

cv::Mat ab_of(const cv::Mat& lab) {
  cv::Mat ab;
  int from_to[] = {1, 0, 2, 1};
  ab.create(lab.size(), CV_32FC2);
  cv::mixChannels(&lab, 1, &ab, 1, from_to, 2);
  return ab;
}

cv::Mat zeros_like(const cv::Mat& m) { return cv::Mat::zeros(m.size(), m.type()); }

cv::Mat poly_mask(cv::Size shape, const std::vector<cv::Point2f>& p, float expand = 1.0f) {
  cv::Mat m = cv::Mat::zeros(shape, CV_32F);
  fill_poly(m, expand == 1.0f ? p : expand_pts(p, expand));
  return m;
}
}  // namespace

cv::Mat lock_mean(const cv::Mat& dy, const cv::Mat& m) {
  const double sm = cv::sum(m)[0];
  if (sm < 1) return dy;
  const double c = cv::sum(dy.mul(m))[0] / sm;
  const double mm = cv::sum(m.mul(m))[0];
  return dy - (c * (sm / std::max(mm, 1e-6))) * m;
}

// ---------------------------------------------------------------------------------------- bands
static std::map<std::string, cv::Mat> luminance_layers(const cv::Mat& Y, const cv::Mat& m, double iod) {
  cv::Mat g_p = gauss(Y, px(iod, K::PORE_SIGMA)), g_f = gauss(Y, px(iod, K::FINE_SIGMA)),
          g_b = gauss(Y, px(iod, K::BLOTCH_SIGMA, 2.0));
  cv::Mat pores = Y - g_p, fine = g_p - g_f, blotch = g_f - g_b;
  const double t = std::max(1e-3, 1.3 * robust_std(masked_values(blotch, m > 0.5)));
  cv::Mat compressed(blotch.size(), CV_32F);
  for (int y = 0; y < blotch.rows; ++y)
    for (int x = 0; x < blotch.cols; ++x)
      compressed.at<float>(y, x) = float(t * std::tanh(blotch.at<float>(y, x) / t));
  std::map<std::string, cv::Mat> out;
  out["texture"] = 0.5f * pores.mul(m);
  out["smoothing"] = lock_mean(-0.65f * fine.mul(m), m);
  out["even_tone"] = lock_mean(-0.70f * blotch.mul(m), m);
  out["dodge_burn"] = lock_mean((compressed - blotch).mul(m) * 1.2f, m);
  return out;
}

static cv::Mat even_colour_layer(const cv::Mat& lab, const cv::Mat& m, double iod) {
  cv::Mat ab = ab_of(lab);
  cv::Mat local = gauss(ab, px(iod, K::FINE_SIGMA));
  cv::Mat w = f32(m > 0.3).mul(m);
  cv::Mat ref = masked_gauss(ab, w, px(iod, K::COLOUR_SIGMA, 2.0));
  cv::Mat d = (ref - local).mul(expand2(m)) * 0.85f;
  d = clip(d, -12, 12);
  std::vector<cv::Mat> dc;
  cv::split(d, dc);
  for (auto& c : dc) c = lock_mean(c, m);
  return lab_delta(lab, cv::Mat(), dc[0], dc[1]);
}

// ------------------------------------------------------------------------------------ blemishes
static cv::Mat blemish_layer(const cv::Mat& rgb, const cv::Mat& Y, const cv::Mat& lab, const cv::Mat& m,
                             double iod, bool keep_moles, const cv::Mat& ai_prob,
                             std::vector<cv::Vec3d>* found_out, int max_spots = 250) {
  const int H = Y.rows, W = Y.cols;
  cv::Mat band = gauss(Y, px(iod, K::SPOT_SMALL, 0.5)) - gauss(Y, px(iod, K::SPOT_LARGE, 1.5));
  cv::Mat core;
  cv::erode(m > 0.65, core, ellipse_kernel(2 * pyint(0.06 * iod) + 1));
  core = core > 0;
  if (cv::countNonZero(core) < 50) return cv::Mat::zeros(rgb.size(), CV_32FC3);
  const double sd = robust_std(masked_values(band, core));
  cv::Mat dark = band < -std::max(0.018, 4.5 * sd);
  cv::Mat a = channel(lab, 1);
  cv::Mat ra = gauss(a, px(iod, K::SPOT_SMALL, 0.5)) - masked_gauss(a, f32(core), px(iod, K::SPOT_LARGE, 1.5));
  const double sda = robust_std(masked_values(ra, core));
  cv::Mat red = (ra > std::max(5.0, 4.5 * sda)) & (band < 0.5 * sd);
  cv::Mat cand = (dark | red) & core;
  const bool use_ai = !ai_prob.empty();
  if (use_ai) {
    cv::Mat classic;
    cv::dilate(cand, classic, ellipse_kernel(2 * std::max(1, pyint(0.01 * iod)) + 1));
    cand = (ai_prob >= 0.4) & core & ~(classic > 0);
  }
  cand = cand > 0;
  cv::Mat cand01;
  cand.convertTo(cand01, CV_8U, 1.0 / 255.0);
  cv::Mat lbl, stats, cent;
  const int n = cv::connectedComponentsWithStats(cand01, lbl, stats, cent, 8);
  const double rmin = px(iod, K::SPOT_MIN_R * 1.4, 0.8), rmax = px(iod, K::SPOT_MAX_R, 2.0);
  const double amin = CV_PI * rmin * rmin * 0.5, amax = CV_PI * rmax * rmax;
  cv::Mat lf = gauss(Y, px(iod, 0.03, 1.0));
  // np.gradient: central differences inside, one-sided at the edges
  cv::Mat grad(lf.size(), CV_32F);
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) {
      float gy, gx;
      if (H < 2) gy = 0;
      else if (y == 0) gy = lf.at<float>(1, x) - lf.at<float>(0, x);
      else if (y == H - 1) gy = lf.at<float>(H - 1, x) - lf.at<float>(H - 2, x);
      else gy = (lf.at<float>(y + 1, x) - lf.at<float>(y - 1, x)) / 2.0f;
      if (W < 2) gx = 0;
      else if (x == 0) gx = lf.at<float>(y, 1) - lf.at<float>(y, 0);
      else if (x == W - 1) gx = lf.at<float>(y, W - 1) - lf.at<float>(y, W - 2);
      else gx = (lf.at<float>(y, x + 1) - lf.at<float>(y, x - 1)) / 2.0f;
      grad.at<float>(y, x) = std::hypot(gx, gy);
    }
  const double g_ref = median(masked_values(grad, core)) + 1e-6;

  struct Spot { int i, x, y, w, h, area; double contrast; };
  std::vector<Spot> spots;
  for (int i = 1; i < n; ++i) {
    const int x = stats.at<int>(i, cv::CC_STAT_LEFT), y = stats.at<int>(i, cv::CC_STAT_TOP);
    const int w = stats.at<int>(i, cv::CC_STAT_WIDTH), h = stats.at<int>(i, cv::CC_STAT_HEIGHT);
    const int area = stats.at<int>(i, cv::CC_STAT_AREA);
    if (area < amin || area > amax) continue;
    if (area / double(w * h) < 0.3 || double(std::max(w, h)) / std::max(1, std::min(w, h)) > 3.2) continue;
    const int cx = pyint(cent.at<double>(i, 0)), cy = pyint(cent.at<double>(i, 1));
    if (!use_ai && grad.at<float>(cy, cx) > 3.0 * g_ref) continue;
    float acc = 0;
    int cnt = 0;
    for (int yy = y; yy < y + h; ++yy)
      for (int xx = x; xx < x + w; ++xx)
        if (lbl.at<int>(yy, xx) == i) { acc += band.at<float>(yy, xx); ++cnt; }
    const double contrast = acc / float(cnt);
    if (keep_moles && contrast < -0.09) continue;
    spots.push_back({i, x, y, w, h, area, contrast});
  }
  std::stable_sort(spots.begin(), spots.end(), [](const Spot& p, const Spot& q) { return p.contrast < q.contrast; });
  if (int(spots.size()) > max_spots) spots.resize(max_spots);

  cv::Mat work = rgb.clone();
  const double sig_t = px(iod, K::PORE_SIGMA * 1.2, 0.7);
  for (const auto& sp : spots) {
    const double r = std::sqrt(sp.area / CV_PI);
    const double grow = 0.6 * r + px(iod, 0.002, 0.7);
    const int pad = int(std::ceil(3.2 * r + grow + 3));
    const int x0 = std::max(0, sp.x - pad), y0 = std::max(0, sp.y - pad);
    const int x1 = std::min(W, sp.x + sp.w + pad), y1 = std::min(H, sp.y + sp.h + pad);
    const cv::Rect R(x0, y0, x1 - x0, y1 - y0);
    cv::Mat comp = lbl(R) == sp.i;
    comp.convertTo(comp, CV_8U, 1.0 / 255.0);
    const int k = std::max(1, pyround(grow));
    cv::Mat mk8;
    cv::dilate(comp, mk8, ellipse_kernel(2 * k + 1));
    cv::Mat mk;
    mk8.convertTo(mk, CV_32F);
    cv::Mat ms = clip(blur101(mk, std::max(0.6, 0.35 * r)) * 1.25, 0, 1);
    cv::Mat P = work(R).clone();
    cv::Mat LF = blur101(P, sig_t);
    cv::Mat HF = P - LF;
    cv::Mat valid = 1.0f - mk;
    cv::Mat fill;
    cv::divide(blur101(LF.mul(expand3(valid)), std::max(1.0, r)),
               expand3(cv::max(blur101(valid, std::max(1.0, r)), 1e-4)), fill);
    const cv::Mat* best_src = nullptr;
    cv::Rect best;
    double best_cost = 1e9;
    const double dist = 2.6 * r + grow;
    const double target_tone = mean_masked3(fill, mk);
    const double mk_sum = std::max(cv::sum(mk)[0], 1.0);
    for (int j = 0; j < 8; ++j) {
      const double ang = 2 * CV_PI * j / 8.0;
      const int dx = pyround(std::cos(ang) * dist), dy = pyround(std::sin(ang) * dist);
      const cv::Rect S(x0 + dx, y0 + dy, R.width, R.height);
      if (S.x < 0 || S.y < 0 || S.x + S.width > W || S.y + S.height > H) continue;
      if (cv::sum(m(S).mul(mk))[0] / mk_sum < 0.85) continue;
      cv::Mat c32;
      cand01(S).convertTo(c32, CV_32F);
      if (cv::sum(c32.mul(mk))[0] > 0) continue;
      const double tone = mean_masked3(blur101(work(S), sig_t), mk);
      const double cost = std::fabs(tone - target_tone);
      if (cost < best_cost) { best = S; best_cost = cost; best_src = &work; }
    }
    cv::Mat HF_src;
    if (best_src) {
      cv::Mat src = work(best).clone();
      HF_src = src - blur101(src, sig_t);
    } else {
      HF_src = HF * 0.6f;
    }
    cv::Mat m3 = expand3(ms), inv = cv::Scalar::all(1.0) - m3;
    cv::Mat res = LF.mul(inv) + fill.mul(m3) + HF.mul(inv) + HF_src.mul(m3);
    res.copyTo(work(R));
    if (found_out) found_out->push_back({cent.at<double>(sp.i, 0), cent.at<double>(sp.i, 1), r});
  }
  return work - rgb;
}

// ---------------------------------------------------------------------------------------- shine
static cv::Mat shine_layer(const cv::Mat& rgb, const cv::Mat& Y, const cv::Mat& lab, const cv::Mat& m, double iod) {
  const cv::Mat core = m > 0.5;
  if (cv::countNonZero(core) < 50) return zeros_like(rgb);
  cv::Mat lf = gauss(Y, px(iod, K::SHINE_SIGMA));
  const auto lfc = masked_values(lf, core);
  const double ref = median(lfc), p90 = percentile(lfc, 92);
  const double thr = ref + 0.55 * (p90 - ref) + 0.015;
  cv::Mat excess = cv::max(lf - thr, 0.0);
  cv::Mat abg = gauss(ab_of(lab), px(iod, K::SHINE_SIGMA));
  cv::Mat a0 = channel(abg, 0), b0 = channel(abg, 1);
  cv::Mat chroma;
  cv::sqrt(a0.mul(a0) + b0.mul(b0), chroma);
  const double cmed = median(masked_values(chroma, core));
  cv::Mat specular = clip((cmed - chroma) / std::max(cmed, 1e-3) * 2.0 + 0.6, 0, 1);
  cv::Mat w = specular.mul(m);
  cv::Mat dy = -0.75f * excess.mul(w);
  const double am0 = median(masked_values(a0, core)), am1 = median(masked_values(b0, core));
  cv::Mat k = clip(excess / 0.08, 0, 1).mul(w) * 0.5f;
  cv::Mat da = (am0 - a0).mul(k), db = (am1 - b0).mul(k);
  cv::Mat d = lab_delta(lab, cv::Mat(), da, db);
  return d + expand3(dy);
}

// ------------------------------------------------------------------------------------ features
static cv::Mat crescents(const Face& face, cv::Size shape, double depth, double offset) {
  cv::Mat mask = cv::Mat::zeros(shape, CV_32F);
  for (const auto* lid : {&RIGHT_LOWER_LID, &LEFT_LOWER_LID}) {
    auto top = pts(face, *lid);
    for (auto& p : top) p.y += float(offset);
    const int n = int(top.size());
    std::vector<cv::Point2f> poly(top);
    for (int i = n - 1; i >= 0; --i) {
      const double lin = n > 1 ? CV_PI * i / double(n - 1) : 0.0;
      const double prof = std::pow(std::sin(lin), 0.6);
      poly.emplace_back(top[i].x, top[i].y + float(depth * (0.3 + 0.7 * prof)));
    }
    fill_poly(mask, poly);
  }
  return mask;
}

static cv::Mat under_eye_layer(const cv::Mat& rgb, const cv::Mat& Y, const cv::Mat& lab, const cv::Mat& skin_raw,
                               const Face& face) {
  const double iod = face.iod();
  const cv::Size shape = Y.size();
  cv::Mat eyes = cv::max(poly_mask(shape, pts(face, RIGHT_EYE)), poly_mask(shape, pts(face, LEFT_EYE)));
  cv::Mat lash = feather(dilate_r(eyes, px(iod, 0.028)), px(iod, 0.01));
  const double depth = 0.34 * iod;
  cv::Mat zone = crescents(face, shape, depth, 0.03 * iod);
  zone = feather(zone, px(iod, 0.045)).mul(1.0f - lash).mul(clip(skin_raw * 1.6, 0, 1));
  cv::Mat cheek = crescents(face, shape, 0.22 * iod, depth + 0.1 * iod).mul(f32(skin_raw > 0.5));
  if (cv::sum(zone)[0] < 5 || cv::sum(cheek)[0] < 5) return zeros_like(rgb);
  cv::Mat lf = gauss(Y, px(iod, 0.03));
  const cv::Mat cm = cheek > 0;
  const double ref = percentile(masked_values(lf, cm), 45);
  cv::Mat lift = clip(ref - lf, 0, 0.35).mul(zone);
  cv::Mat ab = gauss(ab_of(lab), px(iod, 0.035));
  cv::Mat a0 = channel(ab, 0), b0 = channel(ab, 1);
  const double ra = median(masked_values(a0, cm)), rb = median(masked_values(b0, cm));
  cv::Mat z8 = zone * 0.8f;
  cv::Mat d = lab_delta(lab, cv::Mat(), (float(ra) - a0).mul(z8), (float(rb) - b0).mul(z8));
  return d + expand3(lift);
}

static cv::Mat teeth_layer(const cv::Mat& rgb, const cv::Mat& lab, const Face& face) {
  const double iod = face.iod();
  const cv::Size shape = lab.size();
  cv::Mat mouth = poly_mask(shape, pts(face, INNER_LIPS));
  if (cv::sum(mouth)[0] < std::max(30.0, std::pow(0.05 * iod, 2))) return zeros_like(rgb);
  mouth = erode_r(mouth, px(iod, 0.006));
  cv::Mat L = channel(lab, 0), a = channel(lab, 1), b = channel(lab, 2);
  const cv::Mat inside = mouth > 0;
  if (cv::countNonZero(inside) < 20) return zeros_like(rgb);
  const double lthr = std::max(45.0, percentile(masked_values(L, inside), 45));
  cv::Mat teeth = f32(inside & (L > lthr) & (a < 14));
  cv::morphologyEx(teeth, teeth, cv::MORPH_OPEN, ellipse_kernel(3));
  teeth = feather(teeth, px(iod, 0.004)).mul(mouth);
  if (cv::sum(teeth)[0] < 10) return zeros_like(rgb);
  cv::Mat db = -0.65f * cv::max(b - 3.0, 0.0).mul(teeth);
  cv::Mat da = -0.35f * cv::max(a - 1.0, 0.0).mul(teeth);
  cv::Mat dL = clip((92.0 - L) * 0.22, 0, 6.0).mul(teeth);
  return lab_delta(lab, dL, da, db);
}

static cv::Mat eyes_layer(const cv::Mat& rgb, const cv::Mat& lab, const Face& face) {
  const double iod = face.iod();
  const cv::Size shape = lab.size();
  cv::Mat L = channel(lab, 0), a = channel(lab, 1), b = channel(lab, 2);
  cv::Mat dL = cv::Mat::zeros(shape, CV_32F), da = dL.clone(), db = dL.clone();
  struct E { const std::vector<int>* loop; int centre; const std::vector<int>* ring; };
  for (const E& e : {E{&RIGHT_EYE, RIGHT_IRIS, &RIGHT_IRIS_RING}, E{&LEFT_EYE, LEFT_IRIS, &LEFT_IRIS_RING}}) {
    cv::Mat eye = erode_r(poly_mask(shape, pts(face, *e.loop)), px(iod, 0.004));
    if (cv::sum(eye)[0] < 30) continue;
    const cv::Point2f c = face.lm[e.centre];
    float rs = 0;
    for (int i : *e.ring) {
      const cv::Point2f d = face.lm[i] - c;
      rs += std::sqrt(d.x * d.x + d.y * d.y);
    }
    const double r = rs / float(e.ring->size());
    if (r < 2) continue;
    cv::Mat iris = cv::Mat::zeros(shape, CV_32F);
    cv::circle(iris, cv::Point(pyround(c.x), pyround(c.y)), pyround(r * 1.08), cv::Scalar(1.0), -1);
    const cv::Mat inside = eye > 0;
    const double p40 = percentile(masked_values(L, inside), 40);
    cv::Mat sclera = f32(inside & (iris == 0) & (L > p40));
    sclera = feather(sclera, std::max(0.6, r * 0.08)).mul(eye);
    da += -0.55f * cv::max(a, 0.0).mul(sclera);
    db += -0.3f * cv::max(b, 0.0).mul(sclera);
    dL += clip((88.0 - L) * 0.2, 0, 5.0).mul(sclera);
    cv::Mat iris_in = feather(iris.mul(eye), std::max(0.6, r * 0.08)).mul(eye);
    cv::Mat detail = L - gauss(L, std::max(0.8, r * 0.18));
    dL += 0.6f * detail.mul(iris_in);
  }
  return lab_delta(lab, dL, da, db);
}

static cv::Mat neck_match_layer(const cv::Mat& rgb, const cv::Mat& lab, const cv::Mat& skin, const cv::Mat& face_area,
                                const cv::Mat& neck_area, double iod) {
  if (face_area.empty() || neck_area.empty()) return zeros_like(rgb);
  cv::Mat face_w = skin.mul(f32(face_area > 0.8));
  cv::Mat neck_w = skin.mul(neck_area);
  const double fs = cv::sum(face_w)[0], ns = cv::sum(neck_w)[0];
  if (fs < 200 || ns < 200) return zeros_like(rgb);
  cv::Mat lf = gauss(lab, px(iod, 0.08, 2.0));
  const double lo[3] = {-8, -6, -6}, hi[3] = {8, 6, 6};
  cv::Mat w = feather(neck_w, px(iod, 0.05));
  cv::Mat d[3];
  for (int i = 0; i < 3; ++i) {
    cv::Mat c = channel(lf, i);
    const double fm = cv::sum(c.mul(face_w))[0] / fs, nm = cv::sum(c.mul(neck_w))[0] / ns;
    const double di = std::clamp(fm - nm, lo[i], hi[i]) * 0.85;
    d[i] = float(di) * w;
  }
  return lab_delta(lab, d[0], d[1], d[2]);
}

// ---------------------------------------------------------------------------------- manual brushes
void heal_disc(cv::Mat& img, double x, double y, double r) {
  const int H = img.rows, W = img.cols;
  r = std::max(2.0, r);
  const int pad = int(std::ceil(3.4 * r + 4));
  const int x0 = pyint(std::max(0.0, x - pad)), y0 = pyint(std::max(0.0, y - pad));
  const int x1 = pyint(std::min(double(W), x + pad)), y1 = pyint(std::min(double(H), y + pad));
  if (x1 - x0 < 6 || y1 - y0 < 6) return;
  const cv::Rect R(x0, y0, x1 - x0, y1 - y0);
  cv::Mat P = img(R).clone();
  cv::Mat mk = cv::Mat::zeros(P.size(), CV_32F);
  cv::circle(mk, cv::Point(pyround(x - x0), pyround(y - y0)), pyround(r), cv::Scalar(1.0), -1);
  cv::Mat ms = clip(blur101(mk, std::max(0.6, 0.3 * r)) * 1.3, 0, 1);
  const double sig_t = std::max(0.8, r / 7.0);
  cv::Mat LF = blur101(P, sig_t), HF = P - LF;
  cv::Mat valid = 1.0f - mk;
  cv::Mat fill;
  cv::divide(blur101(LF.mul(expand3(valid)), r), expand3(cv::max(blur101(valid, r), 1e-4)), fill);
  const double target = mean_masked3(fill, mk);
  // texture of the ring around the spot: np.std(HF[mk == 0]) over all three channels
  double s1 = 0, s2 = 0;
  long cnt = 0;
  for (int yy = 0; yy < HF.rows; ++yy)
    for (int xx = 0; xx < HF.cols; ++xx)
      if (mk.at<float>(yy, xx) == 0)
        for (int c = 0; c < 3; ++c) { const double v = HF.at<cv::Vec3f>(yy, xx)[c]; s1 += v; s2 += v * v; ++cnt; }
  const double ring_std = cnt ? std::sqrt(std::max(0.0, s2 / cnt - (s1 / cnt) * (s1 / cnt))) : 0.0;
  cv::Rect best;
  bool have = false;
  double cost_best = 1e9;
  const double dist = 2.4 * r;
  for (int j = 0; j < 12; ++j) {
    const double ang = 2 * CV_PI * j / 12.0;
    const int dx = pyround(std::cos(ang) * dist), dy = pyround(std::sin(ang) * dist);
    const cv::Rect S(x0 + dx, y0 + dy, R.width, R.height);
    if (S.x < 0 || S.y < 0 || S.x + S.width > W || S.y + S.height > H) continue;
    cv::Mat src = img(S);
    cv::Mat slf = blur101(src, sig_t);
    const double tone = mean_masked3(slf, mk);
    cv::Mat hf = src - slf;
    double t1 = 0, t2 = 0;
    long tc = 0;
    for (int yy = 0; yy < hf.rows; ++yy)
      for (int xx = 0; xx < hf.cols; ++xx)
        if (mk.at<float>(yy, xx) > 0)
          for (int c = 0; c < 3; ++c) { const double v = hf.at<cv::Vec3f>(yy, xx)[c]; t1 += v; t2 += v * v; ++tc; }
    const double tex = tc ? std::sqrt(std::max(0.0, t2 / tc - (t1 / tc) * (t1 / tc))) : 0.0;
    const double cost = std::fabs(tone - target) + 0.5 * std::fabs(tex - ring_std);
    if (cost < cost_best) { best = S; cost_best = cost; have = true; }
  }
  cv::Mat HF_src;
  if (have) {
    cv::Mat src = img(best).clone();
    HF_src = src - blur101(src, sig_t);
  } else {
    HF_src = HF * 0.5f;
  }
  cv::Mat m3 = expand3(ms), inv = cv::Scalar::all(1.0) - m3;
  cv::Mat res = LF.mul(inv) + fill.mul(m3) + HF.mul(inv) + HF_src.mul(m3);
  res.copyTo(img(R));
}

void apply_protect(cv::Mat& out, const cv::Mat& base, const std::vector<cv::Vec3d>& discs, double scale, int ox,
                   int oy) {
  if (discs.empty()) return;
  cv::Mat m = cv::Mat::zeros(out.size(), CV_32F);
  double rmin = 1e18;
  for (const auto& d : discs) {
    cv::circle(m, cv::Point(pyround(d[0] * scale - ox), pyround(d[1] * scale - oy)),
               std::max(1, pyround(d[2] * scale)), cv::Scalar(1.0), -1);
    rmin = std::min(rmin, std::max(1.0, d[2] * scale));
  }
  m = clip(blur101(m, std::max(0.8, rmin * 0.35)), 0, 1);
  cv::Mat m3 = expand3(m);
  out = out.mul(cv::Scalar::all(1.0) - m3) + base.mul(m3);
}

// -------------------------------------------------------------------------------------------- ABPN
cv::Rect abpn_crop_box(const Face& f) {
  const auto p = pts(f, FACE_OVAL);
  float x1 = p[0].x, x2 = p[0].x, y1 = p[0].y, y2 = p[0].y;
  for (const auto& q : p) { x1 = std::min(x1, q.x); x2 = std::max(x2, q.x); y1 = std::min(y1, q.y); y2 = std::max(y2, q.y); }
  const double side = std::max(x2 - x1, y2 - y1) * 1.5;
  const double cx = (x1 + x2) / 2.0, cy = (y1 + y2) / 2.0;
  const int a = pyround(cx - side / 2), b = pyround(cy - side / 2);
  const int c = pyround(cx + side / 2), d = pyround(cy + side / 2);
  return cv::Rect(a, b, c - a, d - b);
}

static cv::Mat to_input(const cv::Mat& rgb01, int size) {
  cv::Mat small;
  cv::resize(rgb01, small, cv::Size(size, size), 0, 0, cv::INTER_AREA);
  return small * 2.0f - cv::Scalar::all(1.0);
}

static cv::Mat diffuse(int h, int w, double border_frac = 0.04) {
  const int by = std::max(1, pyint(h * border_frac)), bx = std::max(1, pyint(w * border_frac));
  cv::Mat out(h, w, CV_32F);
  for (int y = 0; y < h; ++y) {
    const double ry = std::clamp(std::min(y, h - 1 - y) / double(by), 0.0, 1.0);
    for (int x = 0; x < w; ++x) {
      const double rx = std::clamp(std::min(x, w - 1 - x) / double(bx), 0.0, 1.0);
      out.at<float>(y, x) = float(std::min(ry, rx));
    }
  }
  return out;
}

cv::Mat abpn_skin_layer(const cv::Mat& crop, const AiRunner& ai) {
  const int h = crop.rows, w = crop.cols;
  cv::Mat mg = clip(ai(AiModel::Generator, to_input(crop, 512)), 0, 1);
  cv::resize(mg, mg, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
  mg = (mg - cv::Scalar::all(0.5)).mul(expand3(diffuse(h, w))) + cv::Scalar::all(0.5);
  cv::Mat pred = (cv::Scalar::all(1.0) - 2.0f * mg).mul(crop).mul(crop) + (2.0f * mg).mul(crop);
  return pred - crop;
}

cv::Mat abpn_blemish_map(const cv::Mat& crop, const AiRunner& ai) {
  cv::Mat logits = ai(AiModel::Detector, to_input(crop, 768));
  cv::Mat prob;
  cv::exp(-logits, prob);
  prob = 1.0f / (1.0f + prob);
  cv::resize(prob, prob, crop.size(), 0, 0, cv::INTER_LINEAR);
  return prob;
}

// ------------------------------------------------------------------------------ all layers of a face
std::map<std::string, cv::Mat> build_face_layers(const cv::Mat& roi, const Face& face, const FaceMasks& masks,
                                                 bool keep_moles, const AiRunner& ai,
                                                 std::vector<cv::Vec3d>* spots_out) {
  const double iod = face.iod();
  const cv::Mat& m = masks.skin;
  cv::Mat Y = luminance(roi), lab = rgb_to_lab(roi);
  std::vector<cv::Vec3d> spots;
  cv::Mat bl = blemish_layer(roi, Y, lab, m, iod, keep_moles, cv::Mat(), &spots);
  cv::Mat healed = roi + bl;
  cv::Mat Yh = luminance(healed), labh = rgb_to_lab(healed);
  auto layers = luminance_layers(Yh, m, iod);
  layers["blemish"] = bl;
  layers["even_colour"] = even_colour_layer(labh, m, iod);
  layers["under_eye"] = under_eye_layer(healed, Yh, labh, masks.skin_raw.empty() ? m : masks.skin_raw, face);
  layers["teeth"] = teeth_layer(roi, lab, face);
  layers["eyes"] = eyes_layer(roi, lab, face);
  layers["neck_match"] = neck_match_layer(healed, labh, m, masks.face_area, masks.neck_area, iod);
  layers["shine"] = shine_layer(healed, Yh, labh, m, iod);
  if (ai) {
    const int H = roi.rows, W = roi.cols;
    cv::Rect cb = abpn_crop_box(face);
    const int cx0 = std::max(0, cb.x), cy0 = std::max(0, cb.y);
    const int cx1 = std::min(W, cb.x + cb.width), cy1 = std::min(H, cb.y + cb.height);
    if (cx1 - cx0 > 32 && cy1 - cy0 > 32) {
      const cv::Rect C(cx0, cy0, cx1 - cx0, cy1 - cy0);
      cv::Mat prob = cv::Mat::zeros(H, W, CV_32F);
      abpn_blemish_map(roi(C), ai).copyTo(prob(C));
      std::vector<cv::Vec3d> spots_ai;
      cv::Mat bl_ai = blemish_layer(roi, Y, lab, m, iod, keep_moles, prob, &spots_ai);
      layers["blemish_ai"] = bl_ai;
      spots.insert(spots.end(), spots_ai.begin(), spots_ai.end());
      cv::Mat healed_ai = roi + bl + bl_ai;
      cv::Mat d = cv::Mat::zeros(roi.size(), CV_32FC3);
      abpn_skin_layer(clip01(healed_ai(C)), ai).copyTo(d(C));
      d = d.mul(expand3(m));
      std::vector<cv::Mat> dc;
      cv::split(d, dc);
      for (auto& c : dc) c = lock_mean(c, m);
      cv::merge(dc, d);
      layers["ai_skin"] = d;
    }
  }
  for (auto& [k, v] : layers) v.convertTo(v, v.channels() == 1 ? CV_16FC1 : CV_16FC3);
  if (spots_out) *spots_out = spots;
  return layers;
}

}  // namespace cs::retouch
