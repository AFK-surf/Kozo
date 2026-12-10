//// The parser against `markdown_reference` (the parser before it read lines
//// by bytes): for every generated document, the same tree, the same name and
//// the same source back.

import gleam/int
import gleam/list
import gleam/string
import kozo/doc/markdown
import kozo/markdown_reference as reference
import kozo/media/transfer

/// Lines a document is made of: every block start, and what sits at the edge
/// of each byte-level shortcut (whitespace that is not ASCII, combining marks
/// after a space or a mark, CR without LF, a prepended character).
const pieces = [
  "", " ", "\t", "  \t ", "\u{00A0}", "\u{0085}", "\u{2028}", "\u{200E}",
  " \u{0301}", "\u{0301}", "plain words here", "Some words of a paragraph,",
  "word", "x\r", "a\rb", "\r", "\u{000B}\u{000C}", "# Title", "## Sub ##",
  "###### six", "####### seven", "#nospace", "# ", "#", "---", "- - -", "***",
  "___", "* * *", "--", "-- -", "---\u{0301}", "- \u{0301}- -", "\u{0600} ---",
  "-\t-\t-", "--*", "===", "=", "= =", "-", " - ", "==\u{0301}", "- item",
  "* item", "+ item", "-item", "- [ ] todo", "- [x] done", "- [X] Done",
  "  - nested", "    - deep", "\t- tabbed", "1. one", "2) two", "10. ten",
  "1234567890. long", "1.", "1. ", "a. no", "- ", "> quote", ">quote",
  "  > indented", "> > nested", "```", "```lang extra", "````", "``` x`y", "~~~",
  "~~~~ tilde", "    code", "\tcode", "![alt](a.png)",
  "![v](assets/ab/clip.MP4)", "![x](a b.png)", " ![a](b.png) ", "![a](b.png) t",
  "![](\u{0301})", "[ref]: http://example.com", "[not a ref]", "$$", "$$ x $$",
  "<!-- note", "end -->", "<!-- one -->", "<div>", "</div>", "<https://e.com>",
  "<a href=x>", "<-x>", "<", "| a | b |", "|---|:-:|", "| - |", "a | b",
  "--- | ---", "|\u{0301}-|", "**bold** _em_ `code` [link](to)", "*unclosed",
  "`unclosed", "[unclosed", "![unclosed", "]( (", "~~strike~~", "日本語の段落",
  "😀 emoji 👍🏽", "🇯🇵🇺🇸", "e\u{0301}", "# head \u{0600}", "## \u{0600}",
  "``` lang\u{0600}", "- item\u{0600}", "\u{0600}", "1. x\u{0600}",
  "> q\u{0600}", "  ", "    ", "        deep text",
  // Chinese and the whitespace that is not ASCII, at either end and inside.
  "中文段落，写在一行里。", "中文开头的一行 with English", "English 然后中文。", "全角标点结尾：", "“弯引号”",
  "——破折号开头", "　全角空格开头", "全角空格结尾　", "中\u{3000}间", "- 中文列表项", "1. 第一项", "> 中文引用",
  "# 中文标题 #", "| 列一 | 列二 |", "|---|---|", "![图](图片.png)", "中文\u{0085}",
  "\u{0085}中文", "中文\u{200E}", "\u{200F}中文", "中文\u{2028}", "\u{2029}中文",
  "中\u{2028}文", "\u{2028}", "\u{2029} ", " \u{200E}", "\u{0085}---",
  "---\u{0085}", "- - -\u{2028}", "表情👍", "家庭👨\u{200D}👩\u{200D}👧", "👨\u{200D}",
  "旗🇨🇳", "a\u{200D}", "中\u{0301}",
]

/// A small linear congruential generator: the same documents every run.
fn next(seed: Int) -> Int {
  { seed * 1_103_515_245 + 12_345 } % 2_147_483_648
}

fn pick(seed: Int, from: List(a)) -> #(a, Int) {
  let seed = next(seed)
  let assert Ok(item) =
    list.drop(from, { seed / 65_536 } % list.length(from)) |> list.first
  #(item, seed)
}

fn document(seed: Int, lines: Int, done: List(String)) -> #(String, Int) {
  case lines {
    0 -> #(string.concat(list.reverse(done)), seed)
    _ -> {
      let #(piece, seed) = pick(seed, pieces)
      let #(indent, seed) = pick(seed, ["", "", "", " ", "  ", "   ", "\t"])
      let #(ending, seed) = pick(seed, ["\n", "\n", "\n", "\r\n", "\n\n"])
      let #(tail, seed) =
        pick(seed, [
          "", "", "", " ", "\t", " x", "\u{0301}", "。", "　", "\u{0085}",
          "\u{2028} ", " \u{200F}", "中",
        ])
      document(seed, lines - 1, [indent <> piece <> tail <> ending, ..done])
    }
  }
}

fn front(seed: Int) -> #(String, Int) {
  pick(seed, [
    "",
    "",
    "",
    "---\ntitle: T\nfont: serif\ntags: [a, \"b\"]\n---\n\n",
    "---\r\ntitle: \"Q\"\r\n---\r\n",
    "---\nunclosed: yes\n",
  ])
}

fn documents(seed: Int, count: Int, done: List(String)) -> List(String) {
  case count {
    0 -> done
    _ -> {
      let #(head, seed) = front(seed)
      let #(size, seed) = pick(seed, [1, 2, 3, 5, 8, 13, 21, 40])
      let #(body, seed) = document(seed, size, [])
      // Sometimes without a final line ending.
      let #(cut, seed) = pick(seed, [0, 0, 1, 2])
      let text = string.drop_end(head <> body, cut)
      documents(seed, count - 1, [text, ..done])
    }
  }
}

fn agrees(source: String) -> Nil {
  let parsed = markdown.parse(source)
  assert parsed == reference.parse(source) as source
  assert markdown.serialize(parsed) == source as source
  assert markdown.name_of(parsed) == reference.name_of(parsed) as source
  // An import skips relinking a document without `![`: relinking it gives
  // it back as it is.
  case string.contains(source, "![") {
    True -> Nil
    False -> {
      let #(relinked, placed, warnings) =
        transfer.relink_blocks(source, fn(_) { Ok(Ok("assets/x")) })
      assert relinked == source && placed == [] && warnings == [] as source
    }
  }
}

pub fn generated_documents_parse_as_before_test() {
  list.each(documents(42, 3000, []), agrees)
}

/// Thematic-break marks with a space or a tab and then a code point that may
/// join what comes before it, after the first to the fourth mark: whether it
/// joins a mark once the whitespace is taken out decides the break.
pub fn marks_whitespace_and_joiners_parse_as_before_test() {
  use mark <- list.each(["-", "*", "_"])
  use gap <- list.each([" ", "\t", " \t", "\t ", "  ", ""])
  use joiner <- list.each([
    "\u{0301}",
    "\u{200D}",
    "\u{FE0F}",
    "中",
    "\u{0903}",
    "\u{0600}",
    "\u{00A0}",
  ])
  use before <- list.each([1, 2, 3, 4])
  let line =
    string.repeat(mark, before)
    <> gap
    <> joiner
    <> string.repeat(mark, 4 - before)
  agrees(line)
  agrees(string.join(string.split(line, ""), " "))
  agrees("x\n" <> line <> "\n")
}

/// Long lines and many of them: the first-words cut, every check that
/// decides by bytes, on lines far longer than the pieces above.
pub fn long_inputs_parse_as_before_test() {
  let words = string.repeat("word ", 400)
  [
    words,
    "  " <> words <> " \u{0301}",
    "**" <> words <> "](x) [" <> words,
    "[" <> string.repeat("a", 70) <> "](" <> words <> ")" <> words,
    string.repeat(" ", 70) <> "\u{0301}" <> words,
    "e" <> string.repeat("\u{0301}", 200) <> words,
    string.repeat("x", 61) <> string.repeat(" ", 300) <> "\n",
    string.repeat("x", 62) <> string.repeat(" ", 300) <> "y",
    string.repeat("x", 59) <> "\r" <> string.repeat(" ", 300) <> "y",
    string.repeat("🇯🇵", 100),
    string.repeat("- ", 300),
    string.repeat("| a ", 50) <> "\n" <> string.repeat("|---", 50) <> "\n",
    string.repeat("> " <> words <> "\n", 5),
    "```\n" <> string.repeat(words <> "\n", 5),
    int.to_string(123) <> ". " <> words,
    string.repeat("中文段落里的字，", 300),
    "　" <> string.repeat("中文", 300) <> "　",
    "\u{2028}" <> string.repeat("中文", 300) <> "\u{2029}",
    string.repeat("中", 59) <> string.repeat("\u{0085}", 50) <> "文",
    string.repeat("中", 61) <> string.repeat(" ", 300) <> "\u{2028}",
    string.repeat("👨\u{200D}👩\u{200D}👧", 80),
    string.repeat("- 中文列表项\n", 50),
    string.repeat("> 中文引用的一行\n", 50),
    // OTP's `string:trim(_, trailing)` takes the space after a prepended
    // character although the two are one grapheme; `trail` follows OTP.
    "x\u{0600} ",
    "x\u{0600}  ",
    "# x\u{0600} ",
    "- x\u{0600}  \n",
  ]
  |> list.each(agrees)
}
