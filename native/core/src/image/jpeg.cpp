// SPDX-License-Identifier: Apache-2.0
#include "image/jpeg.hpp"

#include <csetjmp>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <vector>

// clang-format off
#include <jpeglib.h>
// clang-format on

#include "image/metaio.hpp"
#include "util/error.hpp"
#include "util/size.hpp"

namespace enh {
namespace {

struct ErrMgr {
  jpeg_error_mgr pub;
  jmp_buf jb;
  char msg[JMSG_LENGTH_MAX];
};

void on_error(j_common_ptr c) {
  auto* e = reinterpret_cast<ErrMgr*>(c->err);
  (*c->err->format_message)(c, e->msg);
  // NOLINTNEXTLINE(cert-err52-cpp): libjpeg errors arrive only by longjmp
  longjmp(e->jb, 1);
}

void on_message(j_common_ptr) {}  // warnings (corrupt-but-decodable data) are not fatal

struct File {
  FILE* f = nullptr;
  explicit File(const std::string& path, const char* mode) : f(std::fopen(path.c_str(), mode)) {}
  ~File() {
    if (f) (void)std::fclose(f);  // read only
  }
  File(const File&) = delete;
  File& operator=(const File&) = delete;
  File(File&&) = delete;
  File& operator=(File&&) = delete;
};

// Shared decode prologue. Returns false (with msg) on libjpeg error.
struct Decoder {
  Decoder() = default;
  jpeg_decompress_struct cinfo{};
  ErrMgr err{};
  bool created = false;
  ~Decoder() {
    if (created) jpeg_destroy_decompress(&cinfo);
  }
  Decoder(const Decoder&) = delete;
  Decoder& operator=(const Decoder&) = delete;
  Decoder(Decoder&&) = delete;
  Decoder& operator=(Decoder&&) = delete;
};

int orientation_of(jpeg_decompress_struct& cinfo) {
  for (jpeg_saved_marker_ptr m = cinfo.marker_list; m; m = m->next) {
    if (m->marker == JPEG_APP0 + 1) {
      int o = exif_orientation(m->data, m->data_length);
      if (o != 1) return o;
    }
  }
  return 1;
}

// libjpeg's jcparam.c std_luminance_quant_tbl (ITU-T T.81 Annex K), natural order.
constexpr uint16_t kStdLuminance[64] = {
    16, 11, 10, 16, 24,  40,  51,  61,  12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,  24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99};

}  // namespace

int jpeg_quality_of_table(const uint16_t* table) {
  int best = 0;
  long best_err = -1;
  for (int q = 1; q <= 100; ++q) {
    // jpeg_quality_scaling + jpeg_add_quant_table with force_baseline.
    const long scale = q < 50 ? 5000 / q : 200 - 2 * q;
    long err = 0;
    for (int i = 0; i < 64; ++i) {
      long t = (kStdLuminance[i] * scale + 50) / 100;
      t = t < 1 ? 1 : (t > 255 ? 255 : t);
      err += std::labs(t - long(table[i]));
    }
    if (best_err < 0 || err < best_err) {
      best_err = err;
      best = q;
    }
  }
  return best;
}

static Rgb8 decode_impl(const std::string& path, JpegInfo* info, bool header_only,
                        SourceMeta* meta = nullptr) {
  File f(path, "rb");
  if (!f.f) fail(ENH_E_IO, "cannot open input");
  // Everything mutated after setjmp lives on the heap: after longjmp, automatic variables
  // changed since setjmp are indeterminate (d->created decides the cleanup).
  auto d = std::make_unique<Decoder>();
  d->cinfo.err = jpeg_std_error(&d->err.pub);
  d->err.pub.error_exit = on_error;
  d->err.pub.output_message = on_message;
  auto img = std::make_unique<Rgb8>();
  auto ji = std::make_unique<JpegInfo>();
  // NOLINTNEXTLINE(cert-err52-cpp): libjpeg errors arrive only by longjmp
  if (setjmp(d->err.jb)) fail(ENH_E_INVALID, std::string("JPEG decode failed: ") + d->err.msg);
  jpeg_create_decompress(&d->cinfo);
  d->created = true;
  jpeg_stdio_src(&d->cinfo, f.f);
  jpeg_save_markers(&d->cinfo, JPEG_APP0 + 1, 0xFFFF);
  if (meta) jpeg_save_markers(&d->cinfo, JPEG_APP0 + 2, 0xFFFF);  // ICC
  jpeg_read_header(&d->cinfo, TRUE);
  if (d->cinfo.jpeg_color_space == JCS_CMYK || d->cinfo.jpeg_color_space == JCS_YCCK) {
    fail(ENH_E_INVALID, "CMYK JPEG is not supported");
  }
  ji->w = int(d->cinfo.image_width);
  ji->h = int(d->cinfo.image_height);
  ji->components = d->cinfo.num_components;
  ji->full_chroma = ji->components == 3;
  for (int c = 0; c < ji->components; ++c) {
    ji->full_chroma = ji->full_chroma && d->cinfo.comp_info[c].h_samp_factor == 1 &&
                      d->cinfo.comp_info[c].v_samp_factor == 1;
  }
  ji->orientation = orientation_of(d->cinfo);
  if (const JQUANT_TBL* t = d->cinfo.quant_tbl_ptrs[0]) {
    uint16_t q[64];
    for (int i = 0; i < 64; ++i) q[i] = uint16_t(t->quantval[i]);
    ji->quality = jpeg_quality_of_table(q);
  }
  if (info) *info = *ji;
  if (header_only) return {};
  if (meta) {
    for (jpeg_saved_marker_ptr m = d->cinfo.marker_list; m; m = m->next) {
      if (m->marker == JPEG_APP0 + 1 && meta->exif.empty())
        meta->exif = exif_to_tiff(m->data, m->data_length);
    }
    JOCTET* icc = nullptr;
    unsigned int icc_len = 0;
    if (jpeg_read_icc_profile(&d->cinfo, &icc, &icc_len) && icc) {
      if (icc_len <= kMaxMetaBytes) meta->icc.assign(icc, icc + icc_len);
      std::free(icc);
    }
  }
  d->cinfo.out_color_space = JCS_RGB;
  jpeg_start_decompress(&d->cinfo);
  img->w = int(d->cinfo.output_width);
  img->h = int(d->cinfo.output_height);
  img->px.resize(sz(img->w) * sz(img->h) * 3);
  while (d->cinfo.output_scanline < d->cinfo.output_height) {
    JSAMPROW row = img->row(int(d->cinfo.output_scanline));
    jpeg_read_scanlines(&d->cinfo, &row, 1);
  }
  jpeg_finish_decompress(&d->cinfo);
  return std::move(*img);
}

JpegInfo jpeg_probe(const std::string& path) {
  JpegInfo ji;
  decode_impl(path, &ji, true);
  return ji;
}

Rgb8 jpeg_decode(const std::string& path, JpegInfo* info, SourceMeta* meta) {
  return decode_impl(path, info, false, meta);
}

struct JpegWriter::Impl {
  Impl() = default;
  jpeg_compress_struct cinfo{};
  ErrMgr err{};
  FILE* f = nullptr;
  bool created = false, finished = false;
  int w = 0;
  ~Impl() {
    if (created) jpeg_destroy_compress(&cinfo);
    if (f) (void)std::fclose(f);  // not finished: the output is abandoned
  }
  Impl(const Impl&) = delete;
  Impl& operator=(const Impl&) = delete;
  Impl(Impl&&) = delete;
  Impl& operator=(Impl&&) = delete;
};

JpegWriter::JpegWriter(const std::string& path, int w, int h, int quality, const OutputMeta* meta)
    : impl_(std::make_unique<Impl>()) {
  Impl& m = *impl_;
  m.f = std::fopen(path.c_str(), "wb");
  if (!m.f) fail(ENH_E_IO, "cannot create output");
  m.w = w;
  m.cinfo.err = jpeg_std_error(&m.err.pub);
  m.err.pub.error_exit = on_error;
  m.err.pub.output_message = on_message;
  // Marker payloads are built before setjmp: longjmp must not skip destructors.
  constexpr size_t kMaxMarker = 65533;
  std::vector<uint8_t> exif_seg, xmp_seg;
  if (meta && !meta->exif.empty() && meta->exif.size() + 6 <= kMaxMarker) {
    exif_seg = {'E', 'x', 'i', 'f', 0, 0};
    exif_seg.insert(exif_seg.end(), meta->exif.begin(), meta->exif.end());
  }
  const size_t ns = std::strlen(kXmpNamespace) + 1;  // includes the NUL
  if (meta && !meta->xmp.empty() && meta->xmp.size() + ns <= kMaxMarker) {
    xmp_seg.assign(kXmpNamespace, kXmpNamespace + ns);
    xmp_seg.insert(xmp_seg.end(), meta->xmp.begin(), meta->xmp.end());
  }
  // NOLINTNEXTLINE(cert-err52-cpp): libjpeg errors arrive only by longjmp
  if (setjmp(m.err.jb)) fail(ENH_E_IO, std::string("JPEG encode failed: ") + m.err.msg);
  jpeg_create_compress(&m.cinfo);
  m.created = true;
  jpeg_stdio_dest(&m.cinfo, m.f);
  m.cinfo.image_width = JDIMENSION(w);
  m.cinfo.image_height = JDIMENSION(h);
  m.cinfo.input_components = 3;
  m.cinfo.in_color_space = JCS_RGB;
  jpeg_set_defaults(&m.cinfo);
  jpeg_set_quality(&m.cinfo, quality, TRUE);
  // Grains professional export: retain full chroma detail at high quality.
  if (quality >= 95) {
    for (int c = 0; c < m.cinfo.num_components; ++c) {
      m.cinfo.comp_info[c].h_samp_factor = 1;
      m.cinfo.comp_info[c].v_samp_factor = 1;
    }
  }
  // No optimize_coding: two-pass Huffman keeps the coefficients of the whole image in memory
  // (~600 MB at 192 MP), which defeats streaming export from the BandStore.
  m.cinfo.optimize_coding = FALSE;
  // EXIF readers expect APP1 right after SOI; JFIF is redundant with it.
  if (!exif_seg.empty()) m.cinfo.write_JFIF_header = FALSE;
  jpeg_start_compress(&m.cinfo, TRUE);
  if (!exif_seg.empty())
    jpeg_write_marker(&m.cinfo, JPEG_APP0 + 1, exif_seg.data(), unsigned(exif_seg.size()));
  if (!xmp_seg.empty())
    jpeg_write_marker(&m.cinfo, JPEG_APP0 + 1, xmp_seg.data(), unsigned(xmp_seg.size()));
  if (meta && !meta->icc.empty())
    jpeg_write_icc_profile(&m.cinfo, meta->icc.data(), unsigned(meta->icc.size()));
}

JpegWriter::~JpegWriter() = default;

void JpegWriter::write_rows(const uint8_t* rgb, int rows) {
  Impl& m = *impl_;
  // NOLINTNEXTLINE(cert-err52-cpp): libjpeg errors arrive only by longjmp
  if (setjmp(m.err.jb)) fail(ENH_E_IO, std::string("JPEG encode failed: ") + m.err.msg);
  for (int i = 0; i < rows; ++i) {
    JSAMPROW r = const_cast<uint8_t*>(rgb + sz(i) * sz(m.w) * 3);
    jpeg_write_scanlines(&m.cinfo, &r, 1);
  }
}

void JpegWriter::finish() {
  Impl& m = *impl_;
  if (m.finished) return;
  // NOLINTNEXTLINE(cert-err52-cpp): libjpeg errors arrive only by longjmp
  if (setjmp(m.err.jb)) fail(ENH_E_IO, std::string("JPEG encode failed: ") + m.err.msg);
  jpeg_finish_compress(&m.cinfo);
  m.finished = true;
  const bool written = std::fflush(m.f) == 0 && !std::ferror(m.f);
  const bool closed = std::fclose(m.f) == 0;
  m.f = nullptr;
  if (!written || !closed) fail(ENH_E_IO, "JPEG write failed");
}

void jpeg_encode(const std::string& path, const Rgb8& img, int quality) {
  JpegWriter w(path, img.w, img.h, quality);
  w.write_rows(img.px.data(), img.h);
  w.finish();
}

}  // namespace enh
