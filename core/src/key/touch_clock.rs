//! Whether paw can tell if the next login will wait for a touch.
//!
//! A slot whose policy is "cached" (a YubiKey's CACHED) takes one touch for
//! every use within 15 seconds of the last one. Near the edge of that
//! window, and with a policy paw does not know, it cannot tell.

use std::time::{Duration, Instant};

use super::KeyTouch;

/// How long a cached touch lasts on a YubiKey.
const CACHE: Duration = Duration::from_secs(15);
/// How far from the edge of the window paw is sure: the time between two
/// uses as paw counts it is not quite the key's.
const MARGIN: Duration = Duration::from_secs(5);

/// The authentication slot's policy and when it last signed.
#[derive(Debug, Clone, Copy)]
pub(super) struct TouchClock {
    policy: KeyTouch,
    last_use: Option<Instant>,
}

impl TouchClock {
    pub(super) fn new(policy: KeyTouch) -> Self {
        Self { policy, last_use: None }
    }

    /// Records a use that succeeded at `at`.
    pub(super) fn used_at(&mut self, at: Instant) {
        self.last_use = Some(at);
    }

    /// Whether a use at `now` may or may not wait for a touch.
    pub(super) fn unsure_at(&self, now: Instant) -> bool {
        match self.policy {
            KeyTouch::Off | KeyTouch::EachUse => false,
            KeyTouch::Unknown => true,
            KeyTouch::Cached => self
                .last_use
                .is_some_and(|at| (CACHE - MARGIN..CACHE + MARGIN).contains(&now.saturating_duration_since(at))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_cached_touch_is_unsure_only_near_the_edge_of_its_window() {
        let now = Instant::now();
        let after = |clock: &TouchClock, secs| clock.unsure_at(now + Duration::from_secs(secs));
        let mut cached = TouchClock::new(KeyTouch::Cached);
        assert!(!after(&cached, 14), "never used: it waits for a touch");
        cached.used_at(now);
        assert_eq!([0, 9, 10, 14, 19, 20, 60].map(|secs| after(&cached, secs)), [false, false, true, true, true, false, false]);
    }

    #[test]
    fn any_other_policy_does_not_depend_on_the_last_use() {
        let now = Instant::now();
        for (policy, unsure) in [(KeyTouch::Off, false), (KeyTouch::EachUse, false), (KeyTouch::Unknown, true)] {
            let mut clock = TouchClock::new(policy);
            assert_eq!(clock.unsure_at(now), unsure, "{policy:?}");
            clock.used_at(now);
            assert_eq!(clock.unsure_at(now + Duration::from_secs(14)), unsure, "{policy:?}");
        }
    }
}
