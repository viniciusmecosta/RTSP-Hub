#ifndef VIDEO_OUTPUT_SIZE_H_
#define VIDEO_OUTPUT_SIZE_H_

#include <algorithm>
#include <cstddef>
#include <cstdint>

struct VideoOutputSize {
  int64_t width;
  int64_t height;

  bool operator==(const VideoOutputSize& other) const {
    return width == other.width && height == other.height;
  }
};

inline VideoOutputSize OrientVideoOutputSize(int64_t dw,
                                             int64_t dh,
                                             int64_t rotate) {
  if (rotate == 0 || rotate == 180) {
    return {dw, dh};
  }
  return {dh, dw};
}

inline VideoOutputSize FitSoftwareVideoOutputSize(VideoOutputSize size,
                                                  int64_t long_side,
                                                  int64_t short_side) {
  constexpr int64_t kMaxDimension = 1 << 16;
  if (size.width < 1 || size.height < 1 || long_side < 1 || short_side < 1) {
    return {0, 0};
  }
  const auto width = (std::min)(size.width, kMaxDimension);
  const auto height = (std::min)(size.height, kMaxDimension);
  const auto max_width = width >= height ? long_side : short_side;
  const auto max_height = width >= height ? short_side : long_side;
  if (width <= max_width && height <= max_height) {
    return {width, height};
  }
  if (width * max_height >= height * max_width) {
    return {max_width,
            (std::max<int64_t>)(1, (height * max_width + width / 2) / width)};
  }
  return {(std::max<int64_t>)(1, (width * max_height + height / 2) / height),
          max_height};
}

inline size_t SoftwareVideoOutputStride(VideoOutputSize size) {
  return static_cast<size_t>(size.width) * 4;
}

inline bool SoftwareVideoOutputFits(VideoOutputSize size, size_t buffer_size) {
  if (size.width < 1 || size.height < 1) {
    return false;
  }
  return SoftwareVideoOutputStride(size) <=
         buffer_size / static_cast<size_t>(size.height);
}

#endif  // VIDEO_OUTPUT_SIZE_H_
