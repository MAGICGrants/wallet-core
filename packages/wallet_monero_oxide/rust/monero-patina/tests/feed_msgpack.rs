//! The feed's msgpack against its JSON: the shared vectors (`data/`), and
//! what a broken or hostile server could send instead.

#[path = "support/msgpack.rs"]
mod msgpack;

use monero_patina::feed::{parse, Format};
use serde_json::{json, Value};

/// A message as `format` reads it, as text to compare (`Event` has no
/// `PartialEq`).
fn read(format: Format, message: &[u8]) -> Result<String, String> {
  parse(format, message).map(|event| format!("{event:?}")).map_err(|e| e.to_string())
}

struct Vector {
  name: String,
  json: String,
  msgpack: Vec<u8>,
}

fn vectors() -> Vec<Vector> {
  let file: Value = serde_json::from_str(include_str!("data/vectors.json")).unwrap();
  let vector = |v: &Value| Vector {
    name: v["name"].as_str().unwrap().to_owned(),
    json: v["json"].as_str().unwrap().to_owned(),
    msgpack: msgpack::unhex(v["msgpack_hex"].as_str().unwrap()).unwrap(),
  };
  file["vectors"].as_array().unwrap().iter().map(vector).collect()
}

fn find(hay: &[u8], needle: &[u8]) -> usize {
  hay.windows(needle.len()).position(|w| w == needle).expect("in the message")
}

/// `message` (JSON) with the value at `pointer` set to `value`.
fn with(message: &str, pointer: &str, value: Value) -> String {
  let (kind, json) = message.split_once(':').unwrap();
  let mut body: Value = serde_json::from_str(json).unwrap();
  *body.pointer_mut(pointer).unwrap() = value;
  format!("{kind}:{body}")
}

/// `message` (JSON) in msgpack, with the value at `pointer` written as `raw`.
fn spliced(message: &str, pointer: &str, raw: &[u8]) -> Vec<u8> {
  let encoded = msgpack::message(&with(message, pointer, json!("SPLICE")));
  let at = find(&encoded, b"\xa6SPLICE");
  [&encoded[..at], raw, &encoded[at + 7..]].concat()
}

fn tx() -> Value {
  json!({
    "hash": "aa".repeat(32), "prefix_hash": "00".repeat(32), "timestamp": 1_795_629_600,
    "fee": 30_000, "unlock_time": 0, "mixin": 15, "height": 900, "payment_id": "0123456789abcdef",
    "coinbase": false, "mempool": false,
    "spends": [{"id": {"unified": 3}, "key_image": "dd".repeat(32)}],
    "receives": [{
      "amount": 5_000, "public_key": "bb".repeat(32), "index": 0,
      "id": {"legacy": {"amount": 0, "index": 7}}, "tx_pub_key": "cc".repeat(32),
      "rct": "ee".repeat(32), "recipient": {"maj_i": 0, "min_i": 3},
    }],
  })
}

fn history() -> String {
  let body = json!({
    "scanned_block_height": 1_000, "start_height": 100, "blockchain_height": 1_001,
    "lookahead": {"maj_i": 1, "min_i": 200}, "transactions": [tx()],
  });
  format!("tx_sync:{body}")
}

fn blocks() -> String {
  let body = json!({"scan_start": 1_000, "scan_end": 1_001, "blockchain_height": 1_001, "transactions": [tx()]});
  format!("blocks:{body}")
}

/// A pool payment, with an `id` (which monero-lws leaves out) so every field
/// of a receive is there.
fn mempool() -> String {
  let mut body = tx()["receives"][0].clone();
  for (key, value) in [
    ("hash", json!("ff".repeat(32))),
    ("prefix_hash", json!("00".repeat(32))),
    ("fee", json!(30_000)),
    ("unlock_time", json!(0)),
    ("payment_id", json!("9c".repeat(32))),
    ("mixin", json!(15)),
  ] {
    body[key] = value;
  }
  format!("mempool:{body}")
}

fn warning() -> String {
  r#"warning:{"msg": "Blockchain reorg", "code": 4, "counter": 0, "height": 990}"#.to_owned()
}

#[test]
fn every_vector_reads_as_its_json() {
  let vectors = vectors();
  assert_eq!(vectors.len(), 12);
  for v in &vectors {
    let json = read(Format::Json, v.json.as_bytes()).unwrap();
    assert!(!json.starts_with("Other"), "{}", v.name);
    assert_eq!(read(Format::Msgpack, &v.msgpack).as_ref(), Ok(&json), "{}", v.name);
    // Converted as the wallet's tests convert their messages, too.
    assert_eq!(read(Format::Msgpack, &msgpack::message(&v.json)), Ok(json), "{}", v.name);
  }
  // The widest encodings (uint64, map32, bin32, str32) read as the smallest.
  let by_name = |name: &str| vectors.iter().find(|v| v.name == name).unwrap().msgpack.clone();
  let (wide, minimal) = (by_name("tx_sync_full_wide"), by_name("tx_sync_full"));
  assert!(wide.len() > minimal.len());
  assert_eq!(read(Format::Msgpack, &wide), read(Format::Msgpack, &minimal));
  // The messages this file builds read in both formats too.
  for message in [history(), blocks(), mempool(), warning()] {
    let json = read(Format::Json, message.as_bytes()).unwrap();
    assert_eq!(read(Format::Msgpack, &msgpack::message(&message)), Ok(json));
  }
}

#[test]
fn a_vector_cut_short_anywhere_or_followed_by_anything_is_refused() {
  for v in vectors() {
    for cut in 0..v.msgpack.len() {
      assert!(parse(Format::Msgpack, &v.msgpack[..cut]).is_err(), "{} cut at {cut}", v.name);
    }
    for extra in [&[0x00][..], &[0xc0], &[0x80], &v.msgpack] {
      let error = read(Format::Msgpack, &[&v.msgpack[..], extra].concat()).unwrap_err();
      assert!(error.ends_with("bytes after the message"), "{}: {error}", v.name);
    }
  }
}

/// A case: what, the message, the field (a JSON pointer), its value in JSON,
/// in msgpack where JSON cannot say it, and whether (JSON, msgpack) read it.
type Case<'a> = (&'a str, String, &'a str, Value, Option<&'a [u8]>, (bool, bool));

/// What each format makes of a field, side by side: where they differ, msgpack
/// takes only what monero-lws writes in it.
#[test]
fn a_field_takes_only_the_type_monero_lws_writes_in_it() {
  let float = [0xcb, 0x40, 0x14, 0, 0, 0, 0, 0, 0];
  let ext = [0xd4, 0x01, 0x05];
  let not_utf8 = [0xa2, 0xff, 0xfe];
  #[rustfmt::skip]
  let cases: &[Case<'_>] = &[
    // A count: JSON takes a numeric string, as the REST API sends some, and
    // reads a negative number as 0 (an int64 timestamp).
    ("numeric string", history(), "/transactions/0/fee", json!("30000"), None, (true, false)),
    ("negative", history(), "/transactions/0/fee", json!(-5), None, (true, false)),
    ("float", history(), "/transactions/0/fee", json!(5.0), Some(&float), (false, false)),
    ("ext", history(), "/transactions/0/fee", json!([]), Some(&ext), (false, false)),
    ("the largest amount", history(), "/transactions/0/receives/0/amount", json!(u64::MAX), None, (true, true)),
    ("u32 overflow", history(), "/transactions/0/receives/0/recipient/min_i", json!(1_u64 << 32), None, (false, false)),
    ("u16 overflow", warning(), "/code", json!(70_000), None, (false, false)),
    // A key or hash: JSON takes any string, which the wallet checks later.
    ("hash as a number", history(), "/transactions/0/hash", json!(5), None, (false, false)),
    ("1-byte hash", history(), "/transactions/0/hash", json!("aa"), None, (true, false)),
    ("hash as text", history(), "/transactions/0/hash", json!("a hash"), None, (true, false)),
    ("long payment ID", history(), "/transactions/0/payment_id", json!("00".repeat(32)), None, (true, true)),
    ("16-byte payment ID", history(), "/transactions/0/payment_id", json!("00".repeat(16)), None, (true, false)),
    ("33-byte key image", history(), "/transactions/0/spends/0/key_image", json!("dd".repeat(33)), None, (true, false)),
    // JSON's null is an absent optional field; msgpack never sends nil.
    ("nil mask", history(), "/transactions/0/receives/0/rct", Value::Null, Some(&[0xc0]), (true, false)),
    ("nil message", warning(), "/msg", Value::Null, Some(&[0xc0]), (false, false)),
    ("bool as integer", history(), "/transactions/0/coinbase", json!(1), None, (false, false)),
    ("message as number", warning(), "/msg", json!(5), None, (false, false)),
    // JSON's text is UTF-8 throughout, so it cannot say this.
    ("message not UTF-8", warning(), "/msg", json!(""), Some(&not_utf8), (true, false)),
    ("two output IDs", history(), "/transactions/0/receives/0/id", json!({"legacy": {"amount": 0, "index": 7}, "unified": 7}), None, (false, false)),
    ("no output ID", history(), "/transactions/0/receives/0/id", json!({}), None, (false, false)),
    ("another output ID", history(), "/transactions/0/receives/0/id", json!({"composite": 7}), None, (false, false)),
    ("transactions as a map", history(), "/transactions", json!({}), None, (false, false)),
    ("receive as an array", mempool(), "/amount", json!([5_000]), None, (false, false)),
    // An unknown field may hold anything, but a str must still be UTF-8.
    ("ext unknown", history(), "/transactions/0/prefix_hash", json!(null), Some(&ext), (true, true)),
    ("negative unknown", history(), "/transactions/0/mixin", json!(-5), None, (true, true)),
    ("unknown not UTF-8", history(), "/transactions/0/prefix_hash", json!(""), Some(&not_utf8), (true, false)),
  ];
  for (what, message, pointer, value, raw, verdicts) in cases {
    let json = with(message, pointer, value.clone());
    let msgpack = match raw {
      Some(raw) => spliced(message, pointer, raw),
      None => msgpack::message(&json),
    };
    let read =
      (parse(Format::Json, json.as_bytes()).is_ok(), parse(Format::Msgpack, &msgpack).is_ok());
    assert_eq!(read, *verdicts, "{what}");
  }
  // The error says where.
  let fee = msgpack::message(&with(&history(), "/transactions/0/fee", json!("30000")));
  assert_eq!(
    read(Format::Msgpack, &fee).unwrap_err(),
    "light-wallet feed sent an unreadable tx_sync: transactions: fee: expected an unsigned integer, \
     found a str"
  );
}

#[test]
fn integers_read_the_same_in_any_width_and_unknown_fields_whatever_they_hold() {
  let expected = read(Format::Json, history().as_bytes());
  for raw in [
    &[0xcd, 0x75, 0x30][..],
    &[0xce, 0, 0, 0x75, 0x30],
    &[0xcf, 0, 0, 0, 0, 0, 0, 0x75, 0x30],
    &[0xd1, 0x75, 0x30],
    &[0xd2, 0, 0, 0x75, 0x30],
    &[0xd3, 0, 0, 0, 0, 0, 0, 0x75, 0x30],
  ] {
    let fee = spliced(&history(), "/transactions/0/fee", raw);
    assert_eq!(read(Format::Msgpack, &fee), expected, "{raw:02x?}");
  }
  for raw in [
    &[0xc0][..],
    &[0xcb, 0, 0, 0, 0, 0, 0, 0, 0],
    &[0xd8, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
    &[0xc7, 2, 1, 0, 0],
    &[0xf0],
    // {1: [1.5, nil], "k": {}}
    &[0x82, 0x01, 0x92, 0xca, 0x3f, 0xc0, 0, 0, 0xc0, 0xa1, b'k', 0x80],
  ] {
    let unknown = spliced(&history(), "/transactions/0/prefix_hash", raw);
    assert_eq!(read(Format::Msgpack, &unknown), expected, "{raw:02x?}");
  }
}

/// `message` with the field `field` of the map at `pointer` written twice:
/// whether each format reads it.
fn repeated(message: &str, pointer: &str, field: &str) -> (bool, bool) {
  let (kind, json) = message.split_once(':').unwrap();
  let mut body: Value = serde_json::from_str(json).unwrap();
  let map = body.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
  map.insert("REPEAT".to_owned(), map[field].clone());
  let text = format!("{kind}:{body}");
  let json = text.replace(r#""REPEAT""#, &format!(r#""{field}""#));
  let encoded = msgpack::message(&text);
  let at = find(&encoded, b"\xa6REPEAT");
  let key = [&[0xa0 | field.len() as u8][..], field.as_bytes()].concat();
  let msgpack = [&encoded[..at], &key, &encoded[at + 7..]].concat();
  (parse(Format::Json, json.as_bytes()).is_ok(), parse(Format::Msgpack, &msgpack).is_ok())
}

#[test]
fn a_repeated_field_is_refused_as_in_json_and_a_repeated_unknown_one_skipped() {
  let receive = ["amount", "public_key", "index", "id", "tx_pub_key", "rct", "recipient"];
  let tx = [
    "hash",
    "timestamp",
    "fee",
    "unlock_time",
    "height",
    "payment_id",
    "coinbase",
    "mempool",
    "spends",
    "receives",
  ];
  let maps: &[(String, &str, &[&str])] = &[
    (history(), "", &["scanned_block_height", "start_height", "blockchain_height", "transactions"]),
    (history(), "/transactions/0", &tx),
    (history(), "/transactions/0/receives/0", &receive),
    (history(), "/transactions/0/receives/0/id/legacy", &["amount", "index"]),
    (history(), "/transactions/0/receives/0/recipient", &["maj_i", "min_i"]),
    (history(), "/transactions/0/spends/0", &["key_image"]),
    (blocks(), "", &["scan_end", "blockchain_height", "transactions"]),
    (mempool(), "", &["hash", "fee", "unlock_time", "payment_id"]),
    (mempool(), "", &receive),
    (warning(), "", &["msg", "code", "height"]),
  ];
  for (message, pointer, fields) in maps {
    for field in *fields {
      assert_eq!(
        repeated(message, pointer, field),
        (false, false),
        "{message:.8} {pointer} {field}"
      );
    }
  }
  for (message, pointer, field) in [
    (history(), "", "lookahead"),
    (history(), "/transactions/0", "prefix_hash"),
    (blocks(), "", "scan_start"),
    (mempool(), "", "mixin"),
    (warning(), "", "counter"),
  ] {
    assert_eq!(repeated(&message, pointer, field), (true, true), "{message:.8} {pointer} {field}");
  }
}

#[test]
fn arrays_are_bounded_at_their_items_smallest_size_and_no_lower() {
  let key = "ab".repeat(32);
  let tx = json!({"hash": key});
  let receive = json!({"amount": 0, "index": 0, "public_key": key, "tx_pub_key": key});
  let spend = json!({"key_image": key});
  // The fewest bytes each can be written in, as the reader takes them to be.
  assert_eq!([&tx, &receive, &spend].map(|v| msgpack::from_json(v).len()), [40, 106, 45]);
  // Arrays of them, each the last thing in its message (keys are written in
  // order), so they fill exactly what is left.
  for (txs, array) in [
    (json!([tx, tx, tx]), &b"\xactransactions\x93"[..]),
    (json!([{"hash": key, "receives": [receive, receive]}]), b"\xa8receives\x92"),
    (json!([{"hash": key, "spends": [spend, spend, spend]}]), b"\xa6spends\x93"),
  ] {
    let body = json!({"blockchain_height": 1, "scanned_block_height": 1, "transactions": txs});
    let mut message = msgpack::message(&format!("tx_sync:{body}"));
    assert!(parse(Format::Msgpack, &message).is_ok(), "{txs}");
    // An item more than what is left can hold is refused at its length.
    let at = find(&message, array) + array.len() - 1;
    message[at] += 1;
    let error = read(Format::Msgpack, &message).unwrap_err();
    assert!(error.contains("a length of"), "{error}");
  }
}

#[test]
fn a_huge_declared_length_is_refused_before_anything_is_allocated() {
  let max = [0xff; 4];
  for (message, pointer, head) in [
    (history(), "/transactions", &[0xdd][..]),
    (history(), "/transactions/0/receives", &[0xdd]),
    (history(), "/transactions/0/spends", &[0xdd]),
    (history(), "/transactions/0/hash", &[0xc6]),
    (history(), "/transactions/0/prefix_hash", &[0xdf]),
    (history(), "/transactions/0/prefix_hash", &[0xc9]),
    (warning(), "/msg", &[0xdb]),
  ] {
    let raw = [head, &max[..], &[0; 64]].concat();
    let error = read(Format::Msgpack, &spliced(&message, pointer, &raw)).unwrap_err();
    assert!(error.contains("a length of 4294967295 with"), "{pointer} {head:02x?}: {error}");
  }
  let root = read(Format::Msgpack, b"blocks:\xdf\xff\xff\xff\xff\x00\x00").unwrap_err();
  assert!(root.ends_with("a length of 4294967295 with 2 bytes left"), "{root}");
}

/// Nesting is bounded in a skipped field too (serde_json skips one at any
/// depth, keeping a byte per level).
#[test]
fn nesting_is_bounded_in_unknown_fields_too() {
  // An unknown field of the history's transaction, three levels down.
  for (depth, reads) in [(90, true), (200, false), (100_000, false)] {
    let raw = [vec![0x91; depth], vec![0x00]].concat();
    let msgpack = spliced(&history(), "/transactions/0/prefix_hash", &raw);
    assert_eq!(parse(Format::Msgpack, &msgpack).is_ok(), reads, "{depth}");
    let nested = format!(r#""prefix_hash":{}0{},"x":"#, "[".repeat(depth), "]".repeat(depth));
    let json = history().replacen(r#""prefix_hash":"#, &nested, 1);
    assert!(parse(Format::Json, json.as_bytes()).is_ok(), "{depth}");
  }
  let deep = spliced(&history(), "/transactions/0/prefix_hash", &[0x91; 200]);
  let error = read(Format::Msgpack, &deep).unwrap_err();
  assert!(error.ends_with("transactions: prefix_hash: nested too deeply"), "{error}");
}

/// splitmix64: a small, deterministic source of test bytes.
struct Rng(u64);

impl Rng {
  fn next(&mut self) -> u64 {
    self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
    let z = (self.0 ^ (self.0 >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    let z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^ (z >> 31)
  }

  fn below(&mut self, n: usize) -> usize {
    (self.next() % n as u64) as usize
  }

  /// A byte: often one of msgpack's boundaries, otherwise any.
  fn byte(&mut self) -> u8 {
    const EDGES: [u8; 22] = [
      0x00, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc1, 0xc4, 0xc6, 0xc7, 0xc9, 0xcf,
      0xd0, 0xd3, 0xd8, 0xdb, 0xdd, 0xdf, 0xff,
    ];
    match self.below(2) {
      0 => EDGES[self.below(EDGES.len())],
      _ => self.next() as u8,
    }
  }
}

#[test]
fn random_and_mutated_messages_are_read_or_refused_never_a_panic() {
  let mut rng = Rng(0x6d73_6770_6163_6b21);
  let vectors = vectors();
  let mut still_read = 0;
  for _ in 0..20_000 {
    let mut message = vectors[rng.below(vectors.len())].msgpack.clone();
    for _ in 0..1 + rng.below(4) {
      let at = rng.below(message.len());
      match rng.below(4) {
        0 | 1 => message[at] = rng.byte(),
        2 => message.insert(at, rng.byte()),
        _ if message.len() > 1 => {
          message.remove(at);
        }
        _ => {}
      }
    }
    still_read += usize::from(parse(Format::Msgpack, &message).is_ok());
  }
  // Changed values often still read; changed structure seldom does.
  assert!((1..20_000).contains(&still_read), "{still_read}");

  for _ in 0..20_000 {
    let kind = ["tx_sync:", "blocks:", "mempool:", "warning:", "error:"][rng.below(5)];
    let mut message = kind.as_bytes().to_vec();
    let len = rng.below(48);
    message.extend((0..len).map(|_| rng.byte()));
    let _ = parse(Format::Msgpack, &message);
  }
}
