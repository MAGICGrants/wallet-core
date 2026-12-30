//! PBKDF2-HMAC-SHA256 for wallet-core's own encrypted files (its
//! `WalletFileCrypto`: the seed store and the per-coin caches), so that the
//! apps need no second native crypto library for one function. This crate's
//! wallet file does not use it; that is Argon2id's (`file.rs`).
//!
//! The output is PBKDF2 as RFC 8018 defines it. It must never change: files
//! users already have only open with the key it gives.

use sha2::Sha256;

use crate::secret::on_clean_thread;

/// Fill `out` with the key derived from `password` and `salt`.
///
/// On a [clean thread](on_clean_thread): the password's HMAC state, which is as
/// good as the password, and the key pass over the stack.
pub fn pbkdf2_sha256(password: &[u8], salt: &[u8], iterations: u32, out: &mut [u8]) {
  on_clean_thread(|| pbkdf2::pbkdf2_hmac::<Sha256>(password, salt, iterations, out));
}

#[cfg(test)]
mod tests {
  use super::*;

  fn derive(password: &str, salt: &str, iterations: u32, length: usize) -> String {
    let mut out = vec![0; length];
    pbkdf2_sha256(password.as_bytes(), salt.as_bytes(), iterations, &mut out);
    hex::encode(out)
  }

  /// The published PBKDF2-HMAC-SHA256 answers to RFC 6070's inputs, and RFC
  /// 7914's (section 11).
  #[test]
  fn matches_the_published_vectors() {
    assert_eq!(
      derive("password", "salt", 1, 32),
      "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b"
    );
    assert_eq!(
      derive("password", "salt", 4096, 32),
      "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a"
    );
    assert_eq!(
      derive("passwordPASSWORDpassword", "saltSALTsaltSALTsaltSALTsaltSALTsalt", 4096, 40),
      "348c89dbcbd32b2f32d814b8116e84cf2b17347ebc1800181c4e2a1fb8dd53e1c635518c7dac47e9"
    );
    assert_eq!(
      derive("passwd", "salt", 1, 64),
      "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc\
       49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783"
    );
  }
}
