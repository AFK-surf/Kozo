//// `kozo_lock`, which replaced `global:trans` for the control plane's and the
//// documents' per-key locks: one holder per key, first come first served,
//// released at exit; a holder asking again is refused; no `kernel` needed.

pub fn a_holder_asking_again_is_refused_test() {
  assert reentrant()
}

pub fn exclusive_and_first_come_first_served_test() {
  assert exclusive_fifo()
}

pub fn a_holder_that_dies_releases_test() {
  assert holder_crash_releases()
}

pub fn a_raise_releases_and_propagates_test() {
  assert raise_releases()
}

pub fn a_waiter_that_dies_is_dropped_test() {
  assert waiter_crash_dropped()
}

pub fn keys_are_independent_test() {
  assert keys_independent()
}

@external(erlang, "kozo_lock_test_ffi", "reentrant")
fn reentrant() -> Bool

@external(erlang, "kozo_lock_test_ffi", "exclusive_fifo")
fn exclusive_fifo() -> Bool

@external(erlang, "kozo_lock_test_ffi", "holder_crash_releases")
fn holder_crash_releases() -> Bool

@external(erlang, "kozo_lock_test_ffi", "raise_releases")
fn raise_releases() -> Bool

@external(erlang, "kozo_lock_test_ffi", "waiter_crash_dropped")
fn waiter_crash_dropped() -> Bool

@external(erlang, "kozo_lock_test_ffi", "keys_independent")
fn keys_independent() -> Bool
