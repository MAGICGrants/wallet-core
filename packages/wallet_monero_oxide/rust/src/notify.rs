//! Telling the app that a wallet changed, so it reads the wallet then rather
//! than on its next timer.
//!
//! The light-wallet feed delivers a payment within moments, but the app reads
//! balance and history on a 20-second timer. Without this, a pushed payment
//! waited for that timer.
//!
//! Each Dart isolate that wants them opens a `ReceivePort` and hands its native
//! port and Dart's `NativeApi.postCObject` over once
//! ([`crate::moxw_set_notify_port`]). A wallet whose visible state changed
//! posts its handle to every such port as an integer. There can be more than
//! one: a background sync may run Dart in a second isolate of the same
//! process. `Dart_PostCObject` may be called from any thread; a port that has
//! since closed answers false and is dropped.

use std::sync::Mutex;

/// `Dart_CObject` from `dart_native_api.h`: a 32-bit type tag, then a union.
/// The union is mirrored rather than padded by hand so that its alignment
/// follows the target's C rules, as the VM's does: the integer sits at offset
/// 8 on 64-bit and 32-bit ARM targets, but at 4 on 32-bit x86, where C aligns
/// 64-bit integers to 4. Only `as_int64` is written.
#[repr(C)]
pub struct DartCObject {
  ty: i32,
  value: DartCObjectValue,
}

#[repr(C)]
union DartCObjectValue {
  as_int64: i64,
  as_double: f64,
  /// The size of the largest member, `as_external_typed_data` (an enum, a
  /// length, a pointer, a peer, a callback): 5 words.
  as_largest: [usize; 5],
}

/// `Dart_CObject_kInt64`.
const DART_COBJECT_KINT64: i32 = 3;

/// `Dart_PostCObject`'s signature: post `message` to `port`; false when the
/// port is closed.
pub type PostCObject = unsafe extern "C" fn(port: i64, message: *mut DartCObject) -> bool;

static TARGETS: Mutex<Vec<(PostCObject, i64)>> = Mutex::new(Vec::new());

/// Add `port` as a place change messages go, or, with no `post`, stop sending
/// to it.
pub fn set_target(post: Option<PostCObject>, port: i64) {
  let mut targets = TARGETS.lock().unwrap_or_else(|p| p.into_inner());
  targets.retain(|(_, p)| *p != port);
  if let Some(post) = post {
    targets.push((post, port));
  }
}

/// Post `wallet` (its handle) to every registered port.
pub fn wallet_changed(wallet: u64) {
  let Ok(id) = i64::try_from(wallet) else { return };
  let mut targets = TARGETS.lock().unwrap_or_else(|p| p.into_inner());
  targets.retain(|(post, port)| {
    let mut message =
      DartCObject { ty: DART_COBJECT_KINT64, value: DartCObjectValue { as_int64: id } };
    // SAFETY: `post` is Dart's `Dart_PostCObject`, handed over through
    // `moxw_set_notify_port`; it copies the message before returning, so a
    // stack value is enough, and it is safe on any thread.
    unsafe { post(*port, &mut message) }
  });
}

#[cfg(test)]
pub(crate) mod tests {
  use super::*;
  use std::sync::atomic::{AtomicI64, Ordering};

  pub static POSTED: Mutex<Vec<(i64, i64)>> = Mutex::new(Vec::new());
  static LAST_TYPE: AtomicI64 = AtomicI64::new(-1);

  unsafe extern "C" fn record(port: i64, message: *mut DartCObject) -> bool {
    // SAFETY: called by `wallet_changed` with a valid message.
    let message = unsafe { &*message };
    LAST_TYPE.store(i64::from(message.ty), Ordering::SeqCst);
    // SAFETY: `wallet_changed` writes `as_int64`.
    POSTED.lock().unwrap().push((port, unsafe { message.value.as_int64 }));
    true
  }

  unsafe extern "C" fn closed(_port: i64, _message: *mut DartCObject) -> bool {
    false
  }

  /// Route messages to the recorder for the rest of the test binary.
  pub fn record_into_posted() {
    set_target(Some(record as PostCObject), 77);
  }

  #[test]
  fn a_change_posts_the_wallet_handle_as_an_int64() {
    #[cfg(target_pointer_width = "64")]
    {
      assert_eq!(std::mem::size_of::<DartCObject>(), 48, "the C struct's size on 64-bit");
      assert_eq!(std::mem::offset_of!(DartCObject, value), 8);
    }
    record_into_posted();
    wallet_changed(1234);
    assert!(POSTED.lock().unwrap().contains(&(77, 1234)));
    assert_eq!(LAST_TYPE.load(Ordering::SeqCst), i64::from(DART_COBJECT_KINT64));
  }

  #[test]
  fn a_closed_port_is_dropped_and_the_others_still_hear() {
    record_into_posted();
    set_target(Some(closed as PostCObject), 78);
    wallet_changed(4321);
    assert!(POSTED.lock().unwrap().contains(&(77, 4321)));
    assert!(
      !TARGETS.lock().unwrap().iter().any(|(_, p)| *p == 78),
      "dropped after answering false"
    );
  }
}
