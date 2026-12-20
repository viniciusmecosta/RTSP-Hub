use super::error::PolicyError;

const MIN_SIDE: u32 = 64;
const COVERAGE_CUTOFF: f64 = 0.85;
const TOLERANCE: f64 = 0.1;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct RenderSize {
    width: u32,
    height: u32,
}

impl RenderSize {
    pub const fn new(width: u32, height: u32) -> Self {
        Self { width, height }
    }

    pub const fn width(self) -> u32 {
        self.width
    }

    pub const fn height(self) -> u32 {
        self.height
    }

    pub fn fit(
        video_width: u32,
        video_height: u32,
        box_width: f64,
        box_height: f64,
    ) -> Result<Option<Self>, PolicyError> {
        if video_width == 0 || video_height == 0 {
            return Err(PolicyError::ZeroDimension);
        }
        if !box_width.is_finite()
            || !box_height.is_finite()
            || box_width <= 0.0
            || box_height <= 0.0
        {
            return Err(PolicyError::InvalidBox);
        }
        let scale = (box_width / f64::from(video_width)).max(box_height / f64::from(video_height));
        if scale >= COVERAGE_CUTOFF {
            return Ok(None);
        }
        if video_width < MIN_SIDE || video_height < MIN_SIDE {
            return Err(PolicyError::VideoBelowMinimum);
        }
        Ok(Some(Self {
            width: scaled_side(video_width, scale),
            height: scaled_side(video_height, scale),
        }))
    }

    pub fn close_to(self, other: Option<Self>) -> bool {
        other.is_some_and(|other| {
            f64::from(self.width.abs_diff(other.width)) <= f64::from(self.width) * TOLERANCE
                && f64::from(self.height.abs_diff(other.height))
                    <= f64::from(self.height) * TOLERANCE
        })
    }
}

fn scaled_side(video_side: u32, scale: f64) -> u32 {
    let ceiled = (f64::from(video_side) * scale).ceil() as u64;
    let even = ceiled.saturating_add(1) & !1;
    even.clamp(u64::from(MIN_SIDE), u64::from(video_side)) as u32
}
