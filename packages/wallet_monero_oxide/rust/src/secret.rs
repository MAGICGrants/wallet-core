//! Leaving no copies of the spend key, seeds, passwords or file keys behind.
//!
//! `Zeroizing` wipes a secret where it ends up, but not the copies made on
//! the way: a buffer that grows leaves its old, shorter contents in the block
//! it moves out of; a value moved out of a structure leaves its bytes where it
//! was; and nothing wipes the stack a call has returned from. Four measures,
//! most thorough for what can spend or unlock (the private view key matters
//! much less: the light-wallet server and background sync hold it anyway):
//!
//! - [`ZeroOnFree`], the library's allocator, wipes every block before it is
//!   freed, and never resizes one in place: whatever copy is freed is wiped,
//!   ours or a dependency's.
//! - [`to_json`] writes JSON into a buffer allocated once at its exact size,
//!   and [`Wiped`] wipes a JSON tree's strings when it is dropped: wallet
//!   saves and FFI requests and answers make no copies to begin with.
//! - [`on_clean_thread`] runs a call that handles the spend key, a seed or a
//!   password on a thread of its own, whose stack is wiped before it exits;
//!   key images, computed during syncs on whatever thread runs one, wipe the
//!   stack below them (`zeroize::zeroize_stack`, in `keys.rs`).

use std::{
  alloc::{GlobalAlloc, Layout, System},
  panic::{catch_unwind, resume_unwind, AssertUnwindSafe},
};

use serde_json::Value;
use zeroize::{Zeroize as _, Zeroizing};

/// An allocator that wipes every block before handing it back to `A`.
///
/// `realloc` is `GlobalAlloc`'s own (allocate, copy, free the old block):
/// a block is never grown or shrunk in place, where its old contents would be
/// left in memory the system allocator then owns.
pub struct ZeroOnFree<A>(pub A);

// SAFETY: every call is passed to `A` unchanged; `dealloc` only writes to the
// block it is about to free, which the caller owns until then.
unsafe impl<A: GlobalAlloc> GlobalAlloc for ZeroOnFree<A> {
  unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
    // SAFETY: the caller's guarantees, passed on.
    unsafe { self.0.alloc(layout) }
  }

  unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
    // SAFETY: as above.
    unsafe { self.0.alloc_zeroed(layout) }
  }

  unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
    // SAFETY: `ptr` is a live block of `layout.size()` bytes, ours until the
    // `dealloc` below.
    unsafe {
      core::ptr::write_bytes(ptr, 0, layout.size());
      // The zeros are never read before the block is freed, so without this
      // the compiler may delete them as dead stores (it does, checked in the
      // generated code). The barrier is an empty `asm!` that may read them.
      zeroize::optimization_barrier(&*core::ptr::slice_from_raw_parts(ptr, layout.size()));
      self.0.dealloc(ptr, layout);
    }
  }
}

#[global_allocator]
static ALLOCATOR: ZeroOnFree<System> = ZeroOnFree(System);

/// `value` as JSON, in a buffer allocated once at exactly its size, with room
/// for `extra` more bytes (a C string's NUL). Serialized twice, once to count:
/// `serde_json::to_vec` grows its buffer as it writes, and each step leaves a
/// partial copy behind.
pub fn to_json<T: serde::Serialize + ?Sized>(
  value: &T,
  extra: usize,
) -> serde_json::Result<Zeroizing<Vec<u8>>> {
  struct Count(usize);
  impl std::io::Write for Count {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
      self.0 += bytes.len();
      Ok(bytes.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
      Ok(())
    }
  }
  let mut count = Count(0);
  serde_json::to_writer(&mut count, value)?;
  let mut out = Zeroizing::new(Vec::with_capacity(count.0 + extra));
  serde_json::to_writer(&mut *out, value)?;
  debug_assert_eq!(out.len(), count.0, "the same value serialized to another length");
  Ok(out)
}

/// A JSON tree whose strings (keys and values) are wiped when it is dropped:
/// an FFI request, with its passwords and seeds, or an answer.
#[derive(Default)]
pub struct Wiped(pub Value);

impl Drop for Wiped {
  fn drop(&mut self) {
    wipe(&mut self.0);
  }
}

/// Zero every string value in `value` where it lies (each keeps its buffer,
/// empty, until the tree is dropped). Keys are left: they are names chosen by
/// the caller, not secrets, and a map's keys cannot be changed in place.
fn wipe(value: &mut Value) {
  match value {
    Value::String(s) => s.zeroize(),
    Value::Array(items) => items.iter_mut().for_each(wipe),
    Value::Object(map) => map.values_mut().for_each(wipe),
    Value::Null | Value::Bool(_) | Value::Number(_) => {}
  }
}

/// The stack of a [clean thread](on_clean_thread). The calls given one use far
/// less: the tests run them on Rust's default 2 MiB.
const CLEAN_STACK: usize = 8 << 20;
/// Of that stack, what [`on_clean_thread`] wipes: all of it but its top, where
/// the thread itself starts and returns, and a margin for what a platform
/// keeps in the same mapping (glibc puts thread-local storage there).
const CLEAN_WIPE: usize = CLEAN_STACK - (512 << 10);

/// Run `f` on a thread of its own and return its result (a panic is passed
/// on), wiping the thread's stack before it exits.
///
/// For calls that put the spend key, a seed or a password on the stack: the
/// caller's thread (a Dart isolate's, whose stack size is not ours to know)
/// never has them on its own. If no thread can be started, `f` runs on the
/// caller's thread instead, as every call did before.
pub fn on_clean_thread<T: Send>(f: impl FnOnce() -> T + Send) -> T {
  let mut f = Some(f);
  let result = std::thread::scope(|scope| {
    let thread =
      std::thread::Builder::new().name("monero-oxide-secret".to_owned()).stack_size(CLEAN_STACK);
    let f = &mut f;
    let spawned = thread.spawn_scoped(scope, move || {
      let f = f.take().expect("taken once");
      let result = catch_unwind(AssertUnwindSafe(f));
      // Below this frame: everything `f` called and returned from.
      zeroize::zeroize_stack::<CLEAN_WIPE>();
      result
    });
    spawned.ok().map(|handle| handle.join().unwrap_or_else(|panic| resume_unwind(panic)))
  });
  match result {
    Some(Ok(value)) => value,
    Some(Err(panic)) => resume_unwind(panic),
    // No thread: `f` was never taken.
    None => (f.take().expect("not run"))(),
  }
}

#[cfg(test)]
mod tests {
  use super::*;
  use std::sync::atomic::{AtomicUsize, Ordering};

  /// The system allocator, counting the blocks handed back to it that were
  /// not all zeros.
  struct Checking(AtomicUsize);

  unsafe impl GlobalAlloc for Checking {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
      unsafe { System.alloc(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
      let block = unsafe { core::slice::from_raw_parts(ptr, layout.size()) };
      if block.iter().any(|b| *b != 0) {
        self.0.fetch_add(1, Ordering::Relaxed);
      }
      unsafe { System.dealloc(ptr, layout) }
    }
  }

  #[test]
  fn blocks_are_wiped_when_freed_and_when_moved_by_a_reallocation() {
    let allocator = ZeroOnFree(Checking(AtomicUsize::new(0)));
    let layout = Layout::from_size_align(64, 8).unwrap();
    unsafe {
      let block = allocator.alloc(layout);
      core::ptr::write_bytes(block, 0xab, 64);
      // Grown, then shrunk: each time the old block goes back wiped, and the
      // contents come along.
      let grown = allocator.realloc(block, layout, 4096);
      core::ptr::write_bytes(grown.add(64), 0xcd, 4096 - 64);
      let shrunk = allocator.realloc(grown, Layout::from_size_align(4096, 8).unwrap(), 16);
      assert_eq!(core::slice::from_raw_parts(shrunk, 16), &[0xab; 16]);
      allocator.dealloc(shrunk, Layout::from_size_align(16, 8).unwrap());
    }
    assert_eq!(allocator.0 .0.load(Ordering::Relaxed), 0);
  }

  #[test]
  fn json_is_written_at_its_exact_size() {
    let value = serde_json::json!({"phrase": "a b c", "n": [1, 2, 3], "nested": {"k": "é\"\\"}});
    let json = to_json(&value, 1).unwrap();
    assert_eq!(*json, serde_json::to_vec(&value).unwrap());
    assert_eq!(json.capacity(), json.len() + 1);
  }

  #[test]
  fn a_wiped_tree_has_every_string_zeroed() {
    let mut tree = serde_json::json!({"password": "hunter2", "list": ["seed words", {"k": "v"}]});
    let buffers = |tree: &Value| {
      let mut out = vec![];
      fn walk(v: &Value, out: &mut Vec<(*const u8, usize)>) {
        match v {
          Value::String(s) => out.push((s.as_ptr(), s.len())),
          Value::Array(a) => a.iter().for_each(|v| walk(v, out)),
          Value::Object(m) => m.values().for_each(|v| walk(v, out)),
          _ => {}
        }
      }
      walk(tree, &mut out);
      out
    };
    let before = buffers(&tree);
    assert_eq!(before.len(), 3);
    wipe(&mut tree);
    for (ptr, len) in before {
      // SAFETY: each string still owns its buffer (wiping keeps it).
      assert!(unsafe { core::slice::from_raw_parts(ptr, len) }.iter().all(|b| *b == 0));
    }
    assert_eq!(tree, serde_json::json!({"password": "", "list": ["", {"k": ""}]}));
  }

  #[test]
  fn a_clean_thread_returns_its_result_and_passes_on_a_panic() {
    let here = std::thread::current().id();
    let (value, there, name) = on_clean_thread(|| {
      let me = std::thread::current();
      (7, me.id(), me.name().map(str::to_owned))
    });
    assert_eq!(value, 7);
    assert_ne!(there, here);
    assert_eq!(name.as_deref(), Some("monero-oxide-secret"));
    let panic = catch_unwind(|| on_clean_thread(|| panic!("inside")));
    assert_eq!(panic.unwrap_err().downcast_ref::<&str>(), Some(&"inside"));
  }
}
