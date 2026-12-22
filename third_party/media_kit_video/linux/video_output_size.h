#ifndef LINUX_VIDEO_OUTPUT_SIZE_H_
#define LINUX_VIDEO_OUTPUT_SIZE_H_

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <limits>

struct VideoOutputSize {
  int64_t width = 0;
  int64_t height = 0;

  bool operator==(const VideoOutputSize& other) const {
    return width == other.width && height == other.height;
  }
  bool operator!=(const VideoOutputSize& other) const {
    return !(*this == other);
  }
};

struct SoftwareRenderTarget {
  int32_t size[2];
  size_t stride;
};

struct VideoOutParamsFormats {
  int node_map;
  int int64;
};

inline VideoOutputSize OrientDisplaySize(int64_t dw,
                                         int64_t dh,
                                         int64_t rotate) {
  if (rotate == 0 || rotate == 180) {
    return {dw, dh};
  }
  return {dh, dw};
}

inline uint64_t PackVideoOutputSize(VideoOutputSize size) {
  constexpr int64_t kLimit = std::numeric_limits<uint32_t>::max();
  const auto width = static_cast<uint64_t>(std::clamp<int64_t>(size.width, 0, kLimit));
  const auto height =
      static_cast<uint64_t>(std::clamp<int64_t>(size.height, 0, kLimit));
  return (width << 32) | height;
}

inline VideoOutputSize UnpackVideoOutputSize(uint64_t packed) {
  return {static_cast<int64_t>(packed >> 32),
          static_cast<int64_t>(packed & 0xffffffffull)};
}

inline SoftwareRenderTarget MakeSoftwareRenderTarget(VideoOutputSize size) {
  return {{static_cast<int32_t>(size.width), static_cast<int32_t>(size.height)},
          static_cast<size_t>(size.width) * 4};
}

namespace video_output_size_detail {

inline int64_t NearestEven(int64_t numerator, int64_t denominator) {
  return (numerator + denominator) / (2 * denominator) * 2;
}

}

inline VideoOutputSize FitSoftwareSize(VideoOutputSize size,
                                       int64_t max_width,
                                       int64_t max_height) {
  constexpr int64_t kLimit = std::numeric_limits<int32_t>::max();
  if (size.width < 1 || size.height < 1 || max_width < 1 || max_height < 1) {
    return {};
  }
  const int64_t width = (std::min)(size.width, kLimit);
  const int64_t height = (std::min)(size.height, kLimit);
  max_width = (std::min)(max_width, kLimit);
  max_height = (std::min)(max_height, kLimit);
  if (width <= max_width && height <= max_height) {
    return {width, height};
  }
  if (width * max_height >= height * max_width) {
    const int64_t scaled = video_output_size_detail::NearestEven(
        height * max_width, width);
    return {max_width, (std::min)(max_height, (std::max<int64_t>)(1, scaled))};
  }
  const int64_t scaled =
      video_output_size_detail::NearestEven(width * max_height, height);
  return {(std::min)(max_width, (std::max<int64_t>)(1, scaled)), max_height};
}

template <typename Node, typename GetNode, typename FreeNode>
VideoOutputSize QueryDisplaySize(const VideoOutParamsFormats& formats,
                                 GetNode&& get_node,
                                 FreeNode&& free_node) {
  Node node{};
  if (get_node(&node) < 0) {
    return {};
  }
  VideoOutputSize size;
  if (node.format == formats.node_map && node.u.list != nullptr) {
    int64_t dw = 0, dh = 0, rotate = 0;
    for (int32_t i = 0; i < node.u.list->num; i++) {
      const char* key = node.u.list->keys[i];
      const auto& value = node.u.list->values[i];
      if (value.format != formats.int64) {
        continue;
      }
      if (std::strcmp(key, "dw") == 0) {
        dw = value.u.int64;
      } else if (std::strcmp(key, "dh") == 0) {
        dh = value.u.int64;
      } else if (std::strcmp(key, "rotate") == 0) {
        rotate = value.u.int64;
      }
    }
    size = OrientDisplaySize((std::max<int64_t>)(0, dw),
                             (std::max<int64_t>)(0, dh), rotate);
  }
  free_node(&node);
  return size;
}

template <typename Query>
VideoOutputSize ResolveVideoOutputSize(uint64_t fixed,
                                       bool software,
                                       int64_t max_width,
                                       int64_t max_height,
                                       Query&& query) {
  const VideoOutputSize size = UnpackVideoOutputSize(fixed);
  if (size.width != 0) {
    return size;
  }
  VideoOutputSize natural = query();
  if (software) {
    natural = FitSoftwareSize(natural, max_width, max_height);
  }
  return natural;
}

#endif
