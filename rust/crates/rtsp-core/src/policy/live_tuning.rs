use super::error::PolicyError;

pub fn properties(protocol_whitelist: &[&str]) -> Result<Vec<(&'static str, String)>, PolicyError> {
    if protocol_whitelist.is_empty() {
        return Err(PolicyError::EmptyProtocolWhitelist);
    }
    if protocol_whitelist
        .iter()
        .any(|name| name.is_empty() || name.contains([',', '[', ']']))
    {
        return Err(PolicyError::InvalidProtocol);
    }
    Ok(vec![
        ("cache", "no".to_owned()),
        ("cache-on-disk", "no".to_owned()),
        ("cache-pause", "no".to_owned()),
        ("untimed", "yes".to_owned()),
        ("framedrop", "vo".to_owned()),
        ("vd-lavc-fast", "yes".to_owned()),
        ("vd-lavc-skiploopfilter", "all".to_owned()),
        ("video-latency-hacks", "yes".to_owned()),
        ("rtsp-transport", "tcp".to_owned()),
        ("demuxer-lavf-analyzeduration", "1".to_owned()),
        ("demuxer-readahead-secs", "0.2".to_owned()),
        (
            "demuxer-lavf-o",
            format!(
                "strict=experimental,protocol_whitelist=[{}]",
                protocol_whitelist.join(",")
            ),
        ),
    ])
}

pub fn hwdec_override(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|trimmed| !trimmed.is_empty())
}

pub fn software_video(value: Option<&str>) -> bool {
    value.map(str::trim) == Some("1")
}
