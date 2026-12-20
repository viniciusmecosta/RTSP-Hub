use std::sync::Mutex;

use rtsp_core::Engine;

pub(crate) const MAX_ENGINES: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Handle {
    index: usize,
    generation: u32,
}

impl Handle {
    pub(crate) fn decode(raw: u64) -> Option<Self> {
        let low = u32::try_from(raw & u64::from(u32::MAX)).ok()?;
        let generation = u32::try_from(raw >> 32).ok()?;
        let index = usize::try_from(low.checked_sub(1)?).ok()?;
        if index >= MAX_ENGINES || generation == 0 {
            return None;
        }
        Some(Self { index, generation })
    }

    pub(crate) fn raw(self) -> u64 {
        (u64::from(self.generation) << 32) | (self.index as u64 + 1)
    }
}

#[derive(Debug)]
enum Instance {
    Idle(Box<Engine>),
    Busy,
    Poisoned,
}

#[derive(Debug)]
enum Slot {
    Vacant { generation: u32 },
    Occupied { generation: u32, instance: Instance },
    Retired,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Refusal {
    Unknown,
    Busy,
    Poisoned,
    Full,
    Unavailable,
}

#[derive(Debug)]
pub(crate) struct Registry {
    slots: [Slot; MAX_ENGINES],
}

impl Registry {
    pub(crate) const fn new() -> Self {
        Self {
            slots: [const { Slot::Vacant { generation: 1 } }; MAX_ENGINES],
        }
    }

    fn insert(&mut self, engine: Box<Engine>) -> Result<Handle, Refusal> {
        let (index, slot) = self
            .slots
            .iter_mut()
            .enumerate()
            .find(|(_, slot)| matches!(slot, Slot::Vacant { .. }))
            .ok_or(Refusal::Full)?;
        let Slot::Vacant { generation } = *slot else {
            return Err(Refusal::Full);
        };
        *slot = Slot::Occupied {
            generation,
            instance: Instance::Idle(engine),
        };
        Ok(Handle { index, generation })
    }

    fn instance(&mut self, handle: Handle) -> Result<&mut Instance, Refusal> {
        match &mut self.slots[handle.index] {
            Slot::Occupied {
                generation,
                instance,
            } if *generation == handle.generation => Ok(instance),
            _ => Err(Refusal::Unknown),
        }
    }

    fn checkout(&mut self, handle: Handle) -> Result<Box<Engine>, Refusal> {
        let instance = self.instance(handle)?;
        match core::mem::replace(instance, Instance::Busy) {
            Instance::Idle(engine) => Ok(engine),
            Instance::Busy => Err(Refusal::Busy),
            Instance::Poisoned => {
                *instance = Instance::Poisoned;
                Err(Refusal::Poisoned)
            }
        }
    }

    fn checkin(&mut self, handle: Handle, engine: Option<Box<Engine>>) {
        if let Ok(instance) = self.instance(handle) {
            *instance = engine.map_or(Instance::Poisoned, Instance::Idle);
        }
    }

    fn remove(&mut self, handle: Handle) -> Result<Option<Box<Engine>>, Refusal> {
        let instance = self.instance(handle)?;
        if matches!(instance, Instance::Busy) {
            return Err(Refusal::Busy);
        }
        let released = match core::mem::replace(instance, Instance::Poisoned) {
            Instance::Idle(engine) => Some(engine),
            Instance::Busy | Instance::Poisoned => None,
        };
        self.slots[handle.index] = match handle.generation.checked_add(1) {
            Some(generation) => Slot::Vacant { generation },
            None => Slot::Retired,
        };
        Ok(released)
    }
}

static REGISTRY: Mutex<Registry> = Mutex::new(Registry::new());

fn with<T>(action: impl FnOnce(&mut Registry) -> Result<T, Refusal>) -> Result<T, Refusal> {
    let mut registry = REGISTRY.lock().map_err(|_| Refusal::Unavailable)?;
    action(&mut registry)
}

pub(crate) fn insert(engine: Box<Engine>) -> Result<Handle, Refusal> {
    with(|registry| registry.insert(engine))
}

pub(crate) fn checkout(handle: Handle) -> Result<Box<Engine>, Refusal> {
    with(|registry| registry.checkout(handle))
}

pub(crate) fn checkin(handle: Handle, engine: Option<Box<Engine>>) {
    let _ = with(|registry| {
        registry.checkin(handle, engine);
        Ok(())
    });
}

pub(crate) fn remove(handle: Handle) -> Result<(), Refusal> {
    let released = with(|registry| registry.remove(handle))?;
    drop(released);
    Ok(())
}

#[cfg(test)]
mod tests {
    use rtsp_core::{Engine, EngineConfig};

    use super::*;

    fn engine() -> Box<Engine> {
        Box::new(Engine::new(EngineConfig::new(1)).expect("engine"))
    }

    #[test]
    fn retires_a_slot_whose_generation_is_exhausted() {
        let mut registry = Registry::new();
        registry.slots = [const { Slot::Retired }; MAX_ENGINES];
        registry.slots[3] = Slot::Vacant {
            generation: u32::MAX,
        };
        let handle = registry.insert(engine()).expect("insert");
        assert_eq!(handle.raw(), (u64::from(u32::MAX) << 32) | 4);
        registry.remove(handle).expect("remove");
        assert!(matches!(registry.slots[3], Slot::Retired));
        assert_eq!(registry.insert(engine()), Err(Refusal::Full));
        assert_eq!(registry.checkout(handle).err(), Some(Refusal::Unknown));
    }

    #[test]
    fn rejects_handles_outside_the_table() {
        assert_eq!(Handle::decode(0), None);
        assert_eq!(Handle::decode(1), None);
        assert_eq!(Handle::decode((1 << 32) | (MAX_ENGINES as u64 + 1)), None);
        let handle = Handle::decode((7 << 32) | MAX_ENGINES as u64).expect("handle");
        assert_eq!(handle.raw(), (7 << 32) | MAX_ENGINES as u64);
    }
}
