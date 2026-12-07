//// The words of a text for full-text search, the same for what is indexed
//// and what is asked (`kozo_index_ffi`):
////
//// - letters and digits (any alphabet) make words, in lower case;
//// - a run of CJK characters (Han, kana, Hangul) is indexed as its adjacent
////   pairs and its single characters (`纸与字` → `纸与 与字 纸 与 字`), and a
////   query asks for its pairs (or the one character of a run of one);
//// - everything else separates words.
////
//// No dictionary and no C: the words are joined by spaces and contain
//// nothing a search engine splits on or reads as syntax, so Upstash's
//// `SEARCH.*` (Tantivy) and RediSearch's `FT.*` see the same terms.

/// The words of the first `max_bytes` bytes of `text`, joined by spaces.
@external(erlang, "kozo_index_ffi", "index_words")
pub fn index_words(text: String, max_bytes: Int) -> String

/// The words a query asks for, each once, in order.
@external(erlang, "kozo_index_ffi", "query_words")
pub fn query_words(text: String) -> List(String)

/// At most `max_bytes` bytes of `text`, never cutting a character.
@external(erlang, "kozo_index_ffi", "utf8_prefix")
pub fn utf8_prefix(text: String, max_bytes: Int) -> String

/// At most `max_bytes` bytes of words joined by spaces, cut after a whole
/// word.
@external(erlang, "kozo_index_ffi", "cap_words")
pub fn cap_words(words: String, max_bytes: Int) -> String
