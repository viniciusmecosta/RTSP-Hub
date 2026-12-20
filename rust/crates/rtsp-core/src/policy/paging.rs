#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PagePreference {
    All,
    Automatic,
    Fixed(u32),
}

impl PagePreference {
    pub const fn from_raw(raw: i32) -> Self {
        match raw {
            -1 => Self::All,
            1 | 2 | 4 | 6 | 9 | 16 => Self::Fixed(raw as u32),
            _ => Self::Automatic,
        }
    }
}

const AUTOMATIC_TELEVISION_PAGE: u32 = 4;

pub fn page_size(camera_count: u32, preference: PagePreference, television: bool) -> u32 {
    let count = camera_count.max(1);
    match preference {
        PagePreference::All => count,
        PagePreference::Automatic if !television => count,
        PagePreference::Automatic => AUTOMATIC_TELEVISION_PAGE.clamp(1, count),
        PagePreference::Fixed(size) => size.clamp(1, count),
    }
}
