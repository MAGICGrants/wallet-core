//! JSON to msgpack and back, for tests only, as lwsf's tests convert their
//! JSON fixtures (`tests/unit/backend.test.cpp`, `to_msgpack`): a string of
//! hex digits becomes a bin and any other a str, integers take their smallest
//! encoding, and keys are strs. JSON has no repeated keys, so neither does
//! what this writes.
//!
//! The wallet's feed tests (`rust/src/feed_tests.rs`) include this file by
//! path, for their server's msgpack.

#![allow(dead_code)]

use serde_json::Value;

/// A `<type>:<json>` message with its payload in msgpack. A message with no
/// type is kept as it is.
pub fn message(text: &str) -> Vec<u8> {
  let Some((kind, json)) = text.split_once(':') else { return text.as_bytes().to_vec() };
  let mut out = format!("{kind}:").into_bytes();
  write(&mut out, &serde_json::from_str(json).expect("a JSON payload"));
  out
}

pub fn from_json(value: &Value) -> Vec<u8> {
  let mut out = Vec::new();
  write(&mut out, value);
  out
}

fn write(out: &mut Vec<u8>, value: &Value) {
  match value {
    Value::Null => panic!("lwsf's conversion has no null"),
    Value::Bool(b) => out.push(if *b { 0xc3 } else { 0xc2 }),
    Value::Number(n) => match (n.as_u64(), n.as_i64()) {
      (Some(n), _) if n < 0x80 => out.push(n as u8),
      (Some(n), _) => sized(out, 0xcc, n),
      (None, Some(n)) if n >= -32 => out.push(n as u8),
      (None, Some(n)) => {
        // int8/16/32/64, the smallest that holds it.
        let mins: [i64; 3] = [i8::MIN.into(), i16::MIN.into(), i32::MIN.into()];
        let place = mins.iter().filter(|min| n < **min).count();
        out.push(0xd0 + place as u8);
        out.extend_from_slice(&n.to_be_bytes()[8 - (1 << place)..]);
      }
      _ => panic!("lwsf's conversion has no floats"),
    },
    Value::String(s) => match unhex(s) {
      Some(bytes) => {
        sized(out, 0xc4, bytes.len() as u64);
        out.extend_from_slice(&bytes);
      }
      None => str(out, s),
    },
    Value::Array(items) => {
      container(out, 0x90, 0xdc, items.len());
      items.iter().for_each(|item| write(out, item));
    }
    Value::Object(map) => {
      container(out, 0x80, 0xde, map.len());
      for (key, value) in map {
        str(out, key);
        write(out, value);
      }
    }
  }
}

/// `n` in the smallest of the four widths from `base` (uint8/16/32/64, or
/// bin8/16/32).
fn sized(out: &mut Vec<u8>, base: u8, n: u64) {
  let width = [0xff, 0xffff, 0xffff_ffff].iter().filter(|max| n > **max).count();
  out.push(base + width as u8);
  out.extend_from_slice(&n.to_be_bytes()[8 - (1 << width)..]);
}

fn str(out: &mut Vec<u8>, s: &str) {
  match s.len() {
    len @ 0..=31 => out.push(0xa0 | len as u8),
    len if len <= 0xff => out.extend_from_slice(&[0xd9, len as u8]),
    len if len <= 0xffff => {
      out.push(0xda);
      out.extend_from_slice(&(len as u16).to_be_bytes());
    }
    len => {
      out.push(0xdb);
      out.extend_from_slice(&(len as u32).to_be_bytes());
    }
  }
  out.extend_from_slice(s.as_bytes());
}

/// A fixarray or fixmap (`fix`), or the 16- or 32-bit form from `base`.
fn container(out: &mut Vec<u8>, fix: u8, base: u8, len: usize) {
  match len {
    0..=15 => out.push(fix | len as u8),
    len if len <= 0xffff => {
      out.push(base);
      out.extend_from_slice(&(len as u16).to_be_bytes());
    }
    len => {
      out.push(base + 1);
      out.extend_from_slice(&(len as u32).to_be_bytes());
    }
  }
}

/// As epee's `from_hex`: an even number of hex digits, none at all included.
pub fn unhex(s: &str) -> Option<Vec<u8>> {
  if !s.len().is_multiple_of(2) || !s.bytes().all(|c| c.is_ascii_hexdigit()) {
    return None;
  }
  (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok()).collect()
}

/// msgpack as JSON, a bin as its hex: what a client sent, to compare with
/// what it sends in JSON. Panics on what a login never holds.
pub fn to_json(bytes: &[u8]) -> Value {
  let mut rest = bytes;
  let value = read(&mut rest);
  assert!(rest.is_empty(), "bytes after the value");
  value
}

fn take<'a>(rest: &mut &'a [u8], len: usize) -> &'a [u8] {
  let (taken, left) = rest.split_at(len);
  *rest = left;
  taken
}

fn be(rest: &mut &[u8], len: usize) -> u64 {
  take(rest, len).iter().fold(0, |n, &b| (n << 8) | u64::from(b))
}

fn read(rest: &mut &[u8]) -> Value {
  let tag = take(rest, 1)[0];
  let text = |bytes: &[u8]| Value::String(String::from_utf8(bytes.to_vec()).expect("UTF-8"));
  match tag {
    0x00..=0x7f => Value::from(tag),
    0x80..=0x8f => map(rest, usize::from(tag & 0x0f)),
    0x90..=0x9f => (0..tag & 0x0f).map(|_| read(rest)).collect(),
    0xa0..=0xbf => text(take(rest, usize::from(tag & 0x1f))),
    0xc0 => Value::Null,
    0xc2 => Value::Bool(false),
    0xc3 => Value::Bool(true),
    0xc4..=0xc6 => {
      let len = be(rest, 1 << (tag - 0xc4)) as usize;
      Value::String(take(rest, len).iter().map(|b| format!("{b:02x}")).collect())
    }
    0xcc..=0xcf => Value::from(be(rest, 1 << (tag - 0xcc))),
    0xd9..=0xdb => {
      let len = be(rest, 1 << (tag - 0xd9)) as usize;
      text(take(rest, len))
    }
    0xdc | 0xdd => {
      let len = be(rest, 2 << (tag - 0xdc));
      (0..len).map(|_| read(rest)).collect()
    }
    0xde | 0xdf => {
      let len = be(rest, 2 << (tag - 0xde)) as usize;
      map(rest, len)
    }
    0xe0..=0xff => Value::from(tag as i8),
    _ => panic!("not in a login: {tag:#04x}"),
  }
}

fn map(rest: &mut &[u8], len: usize) -> Value {
  let entries = (0..len).map(|_| {
    let Value::String(key) = read(rest) else { panic!("a key that is not a str") };
    (key, read(rest))
  });
  Value::Object(entries.collect())
}
