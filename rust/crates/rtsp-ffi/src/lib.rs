use rtsp_core::ABI_VERSION;

#[unsafe(no_mangle)]
pub extern "C" fn rtsp_abi_version() -> u32 {
    ABI_VERSION
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exports_abi_version_one() {
        assert_eq!(rtsp_abi_version(), 1);
    }
}
