mod json;
mod registry;
mod wire;

#[cfg(test)]
mod tests;

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::{ptr, slice};

use rtsp_core::{ABI_VERSION, Engine, EngineError};

use crate::json::WireError;
use crate::registry::{Handle, Refusal};
use crate::wire::MAX_BYTES;

#[repr(i32)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Ok = 0,
    Version = 1,
    Format = 2,
    Limit = 3,
    InvalidId = 4,
    Capacity = 5,
    Internal = 6,
    Busy = 7,
}

impl From<WireError> for Status {
    fn from(error: WireError) -> Self {
        match error {
            WireError::Version => Self::Version,
            WireError::Format => Self::Format,
            WireError::Limit => Self::Limit,
        }
    }
}

impl From<Refusal> for Status {
    fn from(refusal: Refusal) -> Self {
        match refusal {
            Refusal::Unknown => Self::InvalidId,
            Refusal::Busy => Self::Busy,
            Refusal::Full => Self::Limit,
            Refusal::Poisoned | Refusal::Unavailable => Self::Internal,
        }
    }
}

impl From<EngineError> for Status {
    fn from(error: EngineError) -> Self {
        match error {
            EngineError::UnsupportedVersion { .. } => Self::Version,
            EngineError::ZeroTimeout
            | EngineError::TooManyEvents { .. }
            | EngineError::TooManySlots { .. }
            | EngineError::InvalidSlot { .. } => Self::Limit,
            EngineError::EpochMismatch { .. }
            | EngineError::StaleSequence { .. }
            | EngineError::ClockRegression { .. } => Self::Format,
            _ => Self::Internal,
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct Region {
    start: usize,
    end: usize,
}

impl Region {
    fn of<T>(pointer: *const T, bytes: usize) -> Option<Self> {
        let start = pointer.addr();
        Some(Self {
            start,
            end: start.checked_add(bytes)?,
        })
    }

    fn overlaps(self, other: Self) -> bool {
        self.start < self.end
            && other.start < other.end
            && self.start < other.end
            && other.start < self.end
    }
}

fn disjoint(regions: &[Option<Region>]) -> bool {
    let Some(regions) = regions.iter().copied().collect::<Option<Vec<_>>>() else {
        return false;
    };
    regions.iter().enumerate().all(|(index, region)| {
        regions[index + 1..]
            .iter()
            .all(|other| !region.overlaps(*other))
    })
}

fn code(status: Status) -> i32 {
    status as i32
}

#[unsafe(no_mangle)]
pub extern "C" fn rtsp_abi_version() -> u32 {
    ABI_VERSION
}

fn create(config: &[u8]) -> Result<Handle, Status> {
    #[cfg(test)]
    tests::hook();
    let config = wire::decode_config(config)?;
    let engine = Engine::new(config)?;
    Ok(registry::insert(Box::new(engine))?)
}

#[unsafe(no_mangle)]
#[expect(clippy::missing_safety_doc)]
pub unsafe extern "C" fn rtsp_create(config_ptr: *const u8, len: u32, out_id: *mut u64) -> i32 {
    if out_id.is_null() || !out_id.is_aligned() || config_ptr.is_null() {
        return code(Status::Format);
    }
    let len = len as usize;
    if !disjoint(&[
        Region::of(config_ptr, len),
        Region::of(out_id, size_of::<u64>()),
    ]) {
        return code(Status::Format);
    }
    unsafe { out_id.write(0) };
    if len > MAX_BYTES {
        return code(Status::Limit);
    }
    let config = unsafe { slice::from_raw_parts(config_ptr, len) };
    match catch_unwind(AssertUnwindSafe(|| create(config))) {
        Ok(Ok(handle)) => {
            unsafe { out_id.write(handle.raw()) };
            code(Status::Ok)
        }
        Ok(Err(status)) => code(status),
        Err(_) => code(Status::Internal),
    }
}

type Prepared = (Box<Engine>, Vec<u8>);

fn prepare(engine: &Engine, input: &[u8]) -> Result<Prepared, Status> {
    #[cfg(test)]
    tests::hook();
    let batch = wire::decode_batch(input)?;
    let sequence = batch.sequence;
    let mut candidate = Box::new(engine.clone());
    let output = candidate.step(batch)?;
    let bytes = wire::encode_output(sequence, &output)?;
    Ok((candidate, bytes))
}

#[unsafe(no_mangle)]
#[expect(clippy::missing_safety_doc)]
pub unsafe extern "C" fn rtsp_step(
    id: u64,
    input_ptr: *const u8,
    len: u32,
    output_ptr: *mut u8,
    capacity: u32,
    written_ptr: *mut u32,
) -> i32 {
    if written_ptr.is_null() || !written_ptr.is_aligned() || input_ptr.is_null() {
        return code(Status::Format);
    }
    let len = len as usize;
    let capacity = capacity as usize;
    if output_ptr.is_null() && capacity > 0 {
        return code(Status::Format);
    }
    if !disjoint(&[
        Region::of(input_ptr, len),
        Region::of(output_ptr, capacity),
        Region::of(written_ptr, size_of::<u32>()),
    ]) {
        return code(Status::Format);
    }
    unsafe { written_ptr.write(0) };
    if len > MAX_BYTES {
        return code(Status::Limit);
    }
    let Some(handle) = Handle::decode(id) else {
        return code(Status::InvalidId);
    };
    let engine = match registry::checkout(handle) {
        Ok(engine) => engine,
        Err(refusal) => return code(refusal.into()),
    };
    let input = unsafe { slice::from_raw_parts(input_ptr, len) };
    let (status, kept) = match catch_unwind(AssertUnwindSafe(|| prepare(&engine, input))) {
        Err(_) => {
            registry::checkin(handle, None);
            drop(engine);
            return code(Status::Internal);
        }
        Ok(Err(status)) => (status, engine),
        Ok(Ok((candidate, bytes))) => {
            let Ok(size) = u32::try_from(bytes.len()) else {
                registry::checkin(handle, Some(engine));
                return code(Status::Limit);
            };
            unsafe { written_ptr.write(size) };
            if bytes.len() > capacity {
                (Status::Capacity, engine)
            } else {
                unsafe { ptr::copy_nonoverlapping(bytes.as_ptr(), output_ptr, bytes.len()) };
                (Status::Ok, candidate)
            }
        }
    };
    registry::checkin(handle, Some(kept));
    code(status)
}

#[unsafe(no_mangle)]
pub extern "C" fn rtsp_destroy(id: u64) -> i32 {
    let Some(handle) = Handle::decode(id) else {
        return code(Status::InvalidId);
    };
    match catch_unwind(|| registry::remove(handle)) {
        Ok(Ok(())) => code(Status::Ok),
        Ok(Err(refusal)) => code(refusal.into()),
        Err(_) => code(Status::Internal),
    }
}
