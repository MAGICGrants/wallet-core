//! A Monero wallet backend for wallet-core on
//! [monero-oxide](https://github.com/monero-oxide/monero-oxide), in place of
//! monero_c (wallet2 and LWSF).
//!
//! Proof of concept. The design notes, what is kept from monero-oxide and
//! what is not done yet, are in the package README.
//!
//! The C surface is [`moxw_call`], which takes a JSON request and returns a
//! JSON answer, [`moxw_free`], which wipes and frees that answer,
//! [`moxw_set_notify_port`] for change notices, and two that write a key into
//! the caller's buffer, [`moxw_pbkdf2_sha256`] and [`moxw_polyseed_key`]. Calls
//! that may block, on the network or a key derivation, are made from a Dart
//! background isolate.

#![deny(unsafe_op_in_unsafe_fn)]

mod api;
mod background;
mod contents;
mod error;
mod feed;
mod file;
mod files;
mod http;
mod kdf;
mod keys;
mod legacy;
mod lws_sync;
mod migrate;
mod node;
mod notify;
mod secret;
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
  let fixed = |text: &str| CString::new(text).expect("no NUL");
  catch_unwind(AssertUnwindSafe(|| {
    if request.is_null() {
      return fixed(r#"{"err":"null request"}"#);
    }
    // SAFETY: the caller promises a valid C string.
    let request = unsafe { CStr::from_ptr(request) };
    match request.to_str() {
      Ok(text) => api::handle_c(text),
      Err(_) => fixed(r#"{"err":"request is not UTF-8"}"#),
    }
  }))
  .unwrap_or_else(|_| fixed(r#"{"err":"internal error (panic) in the monero-oxide backend"}"#))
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

/// PBKDF2-HMAC-SHA256: derive `out_len` bytes from a password and a salt into
/// `out`. Returns 0, or nonzero with `out` untouched when it cannot (no
/// iterations asked for, a null pointer with a length, a panic).
///
/// Not a [`moxw_call`] method because the key would come back as a JSON
/// string, which Dart can never wipe. The caller wipes its own buffers.
///
/// # Safety
///
/// `password` and `salt` must be readable for their lengths, and `out`
/// writable for `out_len` and overlapping neither. Each may be null when its
/// length is 0.
#[no_mangle]
pub unsafe extern "C" fn moxw_pbkdf2_sha256(
  password: *const u8,
  password_len: usize,
  salt: *const u8,
  salt_len: usize,
  iterations: u32,
  out: *mut u8,
  out_len: usize,
) -> i32 {
  let missing = |null: bool, len: usize| null && len != 0;
  if iterations == 0 ||
    missing(password.is_null(), password_len) ||
    missing(salt.is_null(), salt_len) ||
    missing(out.is_null(), out_len)
  {
    return 1;
  }
  if out_len == 0 {
    return 0;
  }
  // SAFETY: not null, and the caller promises they are readable.
  let bytes = |ptr: *const u8, len: usize| match len {
    0 => &[][..],
    _ => unsafe { std::slice::from_raw_parts(ptr, len) },
  };
  let (password, salt) = (bytes(password, password_len), bytes(salt, salt_len));
  // SAFETY: not null, and the caller promises it is writable and ours alone.
  let out = unsafe { std::slice::from_raw_parts_mut(out, out_len) };
  match catch_unwind(AssertUnwindSafe(|| kdf::pbkdf2_sha256(password, salt, iterations, out))) {
    Ok(()) => 0,
    Err(_) => 2,
  }
}

/// The 64-byte Monero key of a Polyseed ([`seed::polyseed_key_64`]) into `out`.
/// Returns 0, or nonzero with `out` untouched when `phrase` is not one (or a
/// pointer is null, or on a panic).
///
/// Its own function for the same reason as [`moxw_pbkdf2_sha256`].
///
/// # Safety
///
/// `phrase` must be readable for `phrase_len` bytes, and `out` writable for 64,
/// not overlapping it.
#[no_mangle]
pub unsafe extern "C" fn moxw_polyseed_key(
  phrase: *const u8,
  phrase_len: usize,
  out: *mut u8,
) -> i32 {
  if phrase.is_null() || out.is_null() {
    return 1;
  }
  // SAFETY: not null, and the caller promises it is readable.
  let phrase = unsafe { std::slice::from_raw_parts(phrase, phrase_len) };
  let key = catch_unwind(|| {
    secret::on_clean_thread(|| {
      let phrase = std::str::from_utf8(phrase).ok()?;
      seed::decode_polyseed(phrase, "").ok().map(|seed| seed::polyseed_key_64(&seed))
    })
  });
  match key {
    Ok(Some(key)) => {
      // SAFETY: not null, and the caller promises it is writable and ours alone.
      unsafe { std::ptr::copy_nonoverlapping(key.as_ptr(), out, key.len()) };
      0
    }
    Ok(None) => 1,
    Err(_) => 2,
  }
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
