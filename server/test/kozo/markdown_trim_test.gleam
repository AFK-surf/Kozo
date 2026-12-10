//// The byte-level trims and line tests of `kozo_doc_ffi` that the Markdown
//// parser uses are `gleam/string`'s, on the inputs where graphemes and OTP's
//// `string:trim` are least obvious: a change in OTP shows here.

import gleam/list
import gleam/string

const edges = [
  "", " ", " \t ", "\r\n", "x\r\n", " x ", "x\u{0600} ", " \u{0301}x",
  "\u{0085}x\u{0085}", "\u{2028}x\u{2028}", "\u{200E}x\u{200E}",
  "\u{3000}x\u{3000}", "\u{3000}", " 纸与字 ", "纸\u{3000}", "x 👩\u{200D}💻 ",
  "👩\u{200D}💻\u{200D} ",
]

pub fn byte_trims_are_gleams_test() {
  list.each(edges, fn(t) {
    assert trim(t) == string.trim(t)
    assert trim_start(t) == string.trim_start(t)
    assert trim_end(t) == string.trim_end(t)
    assert is_blank(t) == { string.trim(t) == "" }
  })
}

pub fn byte_rules_are_graphemes_test() {
  [
    "---", " - - -", "***", "_ _ _", "--", "-*-", "---x", "\t***\t",
    "- - -\u{0301}", "—--", "",
  ]
  |> list.each(fn(t) {
    assert case is_rule(t) {
      Ok(answer) -> answer == rule_by_graphemes(t)
      Error(_) -> True
    }
  })
}

/// `markdown.is_rule_by_graphemes`, which the parser falls back to.
fn rule_by_graphemes(text: String) -> Bool {
  let marks = string.replace(text, " ", "") |> string.replace("\t", "")
  list.any(["-", "*", "_"], fn(c) {
    string.length(marks) >= 3
    && list.all(string.to_graphemes(marks), fn(g) { g == c })
  })
}

@external(erlang, "kozo_doc_ffi", "trim")
fn trim(text: String) -> String

@external(erlang, "kozo_doc_ffi", "trim_start")
fn trim_start(text: String) -> String

@external(erlang, "kozo_doc_ffi", "trim_end")
fn trim_end(text: String) -> String

@external(erlang, "kozo_doc_ffi", "is_blank")
fn is_blank(text: String) -> Bool

@external(erlang, "kozo_doc_ffi", "is_rule")
fn is_rule(text: String) -> Result(Bool, Nil)
