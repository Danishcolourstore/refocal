// Python binding for the shared retouch core: lets the Mac app (and the parity tests) call the
// same C++ engine that Android uses.
#include <pybind11/functional.h>
#include <pybind11/numpy.h>
#include <pybind11/pybind11.h>
#include <pybind11/stl.h>

#include "cs_retouch/retouch.hpp"

namespace py = pybind11;
using namespace cs::retouch;

static cv::Mat to_mat(const py::array_t<float, py::array::c_style | py::array::forcecast>& a) {
  const auto info = a.request();
  const int h = int(info.shape[0]), w = int(info.shape[1]);
  const int c = info.ndim == 3 ? int(info.shape[2]) : 1;
  cv::Mat m(h, w, CV_32FC(c), info.ptr);
  return m.clone();
}

static py::array_t<float> to_np(const cv::Mat& m0) {
  cv::Mat m;
  m0.convertTo(m, CV_MAKETYPE(CV_32F, m0.channels()));
  if (!m.isContinuous()) m = m.clone();
  std::vector<py::ssize_t> shape = {m.rows, m.cols};
  if (m.channels() > 1) shape.push_back(m.channels());
  py::array_t<float> out(shape);
  std::memcpy(out.mutable_data(), m.ptr<float>(), m.total() * m.elemSize());
  return out;
}

static Settings to_settings(const py::dict& d) {
  Settings s;
  auto num = [&](const char* k, double& v) { if (d.contains(k)) v = d[k].cast<double>(); };
  num("global_intensity", s.global_intensity); num("blemish", s.blemish); num("even_tone", s.even_tone);
  num("even_colour", s.even_colour); num("dodge_burn", s.dodge_burn); num("smoothing", s.smoothing);
  num("texture", s.texture); num("under_eye", s.under_eye); num("shine", s.shine); num("ai_skin", s.ai_skin);
  num("teeth", s.teeth); num("eyes", s.eyes); num("neck_match", s.neck_match);
  if (d.contains("use_ai")) s.use_ai = d["use_ai"].cast<bool>();
  if (d.contains("keep_moles")) s.keep_moles = d["keep_moles"].cast<bool>();
  auto discs = [&](const char* k, std::vector<cv::Vec3d>& v) {
    if (!d.contains(k)) return;
    for (auto item : d[k].cast<py::list>()) {
      auto t = item.cast<std::vector<double>>();
      v.emplace_back(t.at(0), t.at(1), t.at(2));
    }
  };
  discs("heals", s.heals);
  discs("protects", s.protects);
  return s;
}

PYBIND11_MODULE(cs_retouch, m) {
  m.doc() = "Colour Store shared retouch core";
  py::class_<RetouchJob>(m, "RetouchJob")
      .def(py::init([](py::array_t<float, py::array::c_style | py::array::forcecast> rgb, py::list faces,
                       int preview_edge, py::object ai) {
             std::vector<Face> fs;
             for (auto item : faces) {
               auto t = item.cast<py::tuple>();
               auto lm = t[0].cast<py::array_t<float, py::array::c_style | py::array::forcecast>>();
               Face f;
               const float* p = lm.data();
               for (int i = 0; i < kLandmarks; ++i) f.lm.emplace_back(p[2 * i], p[2 * i + 1]);
               f.score = t[1].cast<float>();
               fs.push_back(std::move(f));
             }
             AiRunner runner;
             if (!ai.is_none()) {
               runner = [ai](AiModel model, const cv::Mat& x) {
                 py::gil_scoped_acquire g;
                 py::array_t<float> r = ai(int(model), to_np(x));
                 return to_mat(r);
               };
             }
             return std::make_unique<RetouchJob>(to_mat(rgb), fs, preview_edge, runner);
           }),
           py::arg("rgb"), py::arg("faces"), py::arg("preview_edge") = 2048, py::arg("ai") = py::none())
      .def_property_readonly("preview_scale", &RetouchJob::preview_scale)
      .def("prepare", [](RetouchJob& j, double scale, bool keep_moles) { j.prepare(scale, keep_moles); },
           py::arg("scale"), py::arg("keep_moles") = true)
      .def("render", [](RetouchJob& j, py::dict s, double scale, py::object region) {
             if (region.is_none()) return to_np(j.render(to_settings(s), scale));
             auto r = region.cast<std::vector<int>>();
             cv::Rect R(r[0], r[1], r[2] - r[0], r[3] - r[1]);
             return to_np(j.render(to_settings(s), scale, &R));
           }, py::arg("settings"), py::arg("scale"), py::arg("region") = py::none())
      .def("overlay", [](RetouchJob& j, double scale, bool km) { return to_np(j.overlay(scale, km)); },
           py::arg("scale"), py::arg("keep_moles") = true)
      .def("spots", [](RetouchJob& j, double scale, bool km) {
             std::vector<std::tuple<double, double, double>> out;
             for (const auto& s : j.spots(scale, km)) out.emplace_back(s[0], s[1], s[2]);
             return out;
           }, py::arg("scale"), py::arg("keep_moles") = true)
      .def("layers", [](RetouchJob& j, double scale, bool km) {
             const auto& ls = j.prepare(scale, km);
             py::list faces;
             for (const auto& fl : ls.faces) {
               py::dict d;
               for (const auto& [k, v] : fl.layers) d[py::str(k)] = to_np(v);
               d["skin"] = to_np(fl.skin);
               d["box"] = py::make_tuple(fl.box.x, fl.box.y, fl.box.x + fl.box.width, fl.box.y + fl.box.height);
               faces.append(d);
             }
             return faces;
           }, py::arg("scale"), py::arg("keep_moles") = true)
      .def("drop", &RetouchJob::drop);
}
