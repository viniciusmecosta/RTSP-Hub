#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamKind {
    Main,
    Sub,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResourceMode {
    Quality,
    Light,
    Other,
}

impl ResourceMode {
    pub fn from_config(value: &str) -> Self {
        match value {
            "quality" => Self::Quality,
            "light" => Self::Light,
            _ => Self::Other,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DefaultStreamMode {
    Auto,
    Main,
    Sub,
}

impl DefaultStreamMode {
    pub fn from_config(value: &str) -> Self {
        match value {
            "main" => Self::Main,
            "sub" => Self::Sub,
            _ => Self::Auto,
        }
    }
}

pub fn use_main_stream(
    resource_mode: ResourceMode,
    default_stream_mode: DefaultStreamMode,
    manual_choice: Option<StreamKind>,
    focused: bool,
    has_sub_stream: bool,
    upgrade_focused_stream: bool,
) -> StreamKind {
    if !has_sub_stream {
        return StreamKind::Main;
    }
    if let Some(choice) = manual_choice {
        return choice;
    }
    if focused && upgrade_focused_stream {
        return StreamKind::Main;
    }
    match default_stream_mode {
        DefaultStreamMode::Main => StreamKind::Main,
        DefaultStreamMode::Sub => StreamKind::Sub,
        DefaultStreamMode::Auto if resource_mode == ResourceMode::Quality => StreamKind::Main,
        DefaultStreamMode::Auto => StreamKind::Sub,
    }
}

pub fn upgrades_focused_stream(resource_mode: ResourceMode, desktop: bool) -> bool {
    !desktop || resource_mode != ResourceMode::Light
}
