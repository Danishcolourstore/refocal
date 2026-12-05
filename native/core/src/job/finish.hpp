// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <cstdint>
#include <functional>
#include <string>

#include <nlohmann/json.hpp>

namespace enh::finish {
// Writable pointer to the RGB8 pixel at oriented coordinates (x, y).
using PixelFn = std::function<uint8_t*(int, int)>;
bool requested(const nlohmann::json& options);
// options["finish"] = {"faces": [[x0,y0,...] 478 points normalised to the oriented image], "settings": {...}}
void apply(const nlohmann::json& options, const std::string& input, int w, int h, const PixelFn& px);
void release();
}  // namespace enh::finish
