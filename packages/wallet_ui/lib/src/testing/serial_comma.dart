/// A word of a string: letters, digits, apostrophes and hyphens. Placeholders
/// count as one word each ([_flattenPlaceholders]).
const _word = r"[\w'’-]+";

/// A comma, then one to three words, then "and" or "or": the end of a list of
/// three or more with no comma before its last item.
final _missingSerialComma = RegExp('($_word), ($_word(?: $_word){0,2}) (and|or) ($_word)');

/// English lists of three or more take a comma before their last "and" or
/// "or", the serial (Oxford) comma: "face, fingerprint, or passcode", never
/// "face, fingerprint or passcode" (wallet-core docs/strings.md).
///
/// The places in [text] that read as such a list without it, each as the
/// words around it ("face, fingerprint or passcode"). A clause after a comma
/// can read the same way ("on this PC, restart the PC and try again"); a test
/// that has looked at one allows it by these exact words.
///
/// A placeholder, or a whole plural or select block, counts as one word, so
/// "{payments …}, {contacts …} and {labels …}" is a list of three.
List<String> serialCommaMisses(String text) => [
  for (final match in _missingSerialComma.allMatches(_flattenPlaceholders(text))) match[0]!,
];

/// [serialCommaMisses] for each string in an ARB file's decoded [json], by
/// key; the `@` metadata entries are skipped. Keys with none are left out.
Map<String, List<String>> arbSerialCommaMisses(Map<String, Object?> json) => {
  for (final MapEntry(:key, :value) in json.entries)
    if (!key.startsWith('@') && value is String && serialCommaMisses(value).isNotEmpty)
      key: serialCommaMisses(value),
};

/// [text] with each top-level `{…}` replaced by the word "X".
String _flattenPlaceholders(String text) {
  final out = StringBuffer();
  var depth = 0;
  for (final char in text.split('')) {
    if (char == '{') {
      if (depth == 0) out.write('X');
      depth++;
    } else if (char == '}' && depth > 0) {
      depth--;
    } else if (depth == 0) {
      out.write(char);
    }
  }
  return out.toString();
}
