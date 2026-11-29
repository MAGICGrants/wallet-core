//! A Monero wallet backend for wallet-core on
//! [monero-oxide](https://github.com/monero-oxide/monero-oxide), in place of
//! monero_c (wallet2 and LWSF).
//!
//! Proof of concept. The design notes, what is kept from monero-oxide and
//! what is not done yet, are in the package README.
//!
//! The C surface is two functions: [`moxw_call`] takes a JSON request and
//! returns a JSON answer, and [`moxw_free`] wipes and frees that answer. Every
//! call is made from a Dart background isolate and may block on the network.

#![deny(unsafe_op_in_unsafe_fn)]

mod api;
mod background;
mod error;
mod feed;
mod file;
mod http;
mod keys;
mod lws_sync;
mod node;
mod notify;
mod send;
mod seed;
mod state;
#[cfg(test)]
mod test_support;
mod wallet;

use std::{
  ffi::{c_char, CStr, CString},
  panic::{catch_unwind, AssertUnwindSafe},
};

use zeroize::Zeroize as _;

/// The same JSON request handler, for Rust callers (tests and tools).
pub fn call(request: &str) -> String {
  api::handle(request)
}

/// Handle one JSON request; returns a JSON answer the caller must pass to
/// [`moxw_free`]. Never returns null.
///
/// # Safety
///
/// `request` must be a valid NUL-terminated string, readable for the call.
#[no_mangle]
pub unsafe extern "C" fn moxw_call(request: *const c_char) -> *mut c_char {
  let answer = catch_unwind(AssertUnwindSafe(|| {
    if request.is_null() {
      return r#"{"err":"null request"}"#.to_owned();
    }
    // SAFETY: the caller promises a valid C string.
    let request = unsafe { CStr::from_ptr(request) };
    match request.to_str() {
      Ok(text) => api::handle(text),
      Err(_) => r#"{"err":"request is not UTF-8"}"#.to_owned(),
    }
  }))
  .unwrap_or_else(|_| r#"{"err":"internal error (panic) in the monero-oxide backend"}"#.to_owned());
  // The JSON encoder escapes NUL, so this cannot fail; fall back regardless.
  CString::new(answer)
    .unwrap_or_else(|_| CString::new(r#"{"err":"answer contained NUL"}"#).expect("no NUL"))
    .into_raw()
}

/// Post wallet-change messages to `port` (a Dart `ReceivePort`'s native port)
/// through `post` (Dart's `NativeApi.postCObject`). Each message is the handle
/// of a wallet whose balance, history, heights or connection state changed.
/// Several ports may be registered (one per isolate that asks); a null `post`
/// removes `port`.
///
/// # Safety
///
/// `post`, when not null, must be Dart's `Dart_PostCObject` (or a function
/// with its signature and thread safety); it is called from any thread until
/// replaced.
#[no_mangle]
pub unsafe extern "C" fn moxw_set_notify_port(post: Option<notify::PostCObject>, port: i64) {
  notify::set_target(post, port);
}

/// Wipe and free an answer from [`moxw_call`]. Answers can hold keys and
/// seeds, so the bytes are zeroed before the memory is released.
///
/// # Safety
///
/// `answer` must be a pointer returned by [`moxw_call`], not yet freed, or null.
#[no_mangle]
pub unsafe extern "C" fn moxw_free(answer: *mut c_char) {
  if answer.is_null() {
    return;
  }
  // SAFETY: the caller promises this came from `CString::into_raw` above.
  let answer = unsafe { CString::from_raw(answer) };
  let mut bytes = answer.into_bytes();
  bytes.zeroize();
}
