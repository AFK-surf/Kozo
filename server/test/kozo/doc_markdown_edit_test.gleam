//// Frontmatter updates, titles and asset references.

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/markdown.{Patch}

const hash_a = "ab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3f"

const hash_b = "c0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0de"

pub fn patching_frontmatter_keeps_foreign_lines_test() {
  let source =
    "---\n# a comment\naliases:\n  - kept verbatim\ntitle: Old\ncssclass:   wide  \ntags:\n  - block\n  - list\n---\n\nBody.\n"
  let doc =
    markdown.parse(source)
    |> markdown.patch_frontmatter(Patch(
      title: Some("新标题: 带冒号"),
      font: Some(markdown.Mono),
      tags: Some(["日记", "two words"]),
    ))
  assert markdown.serialize(doc)
    == "---\n# a comment\naliases:\n  - kept verbatim\ntitle: \"新标题: 带冒号\"\ncssclass:   wide  \ntags: [日记, two words]\nfont: mono\n---\n\nBody.\n"
  let assert Some(front) = doc.frontmatter
  assert front.id == None
  assert front.title == Some("新标题: 带冒号")
  assert front.font == Some(markdown.Mono)
  assert front.tags == ["日记", "two words"]
  // Nothing to set: nothing changes.
  assert markdown.patch_frontmatter(doc, markdown.no_patch) == doc
}

pub fn patching_creates_frontmatter_in_the_files_line_endings_test() {
  let only_font = Patch(..markdown.no_patch, font: Some(markdown.Serif))
  let doc =
    markdown.patch_frontmatter(markdown.parse("# T\r\n\r\nB\r\n"), only_font)
  assert markdown.serialize(doc)
    == "---\r\nfont: serif\r\n---\r\n\r\n# T\r\n\r\nB\r\n"
  let doc = markdown.patch_frontmatter(markdown.parse(""), only_font)
  assert markdown.serialize(doc) == "---\nfont: serif\n---\n"
  let assert Some(front) = doc.frontmatter
  assert front.font == Some(markdown.Serif)
  // Titles that YAML would misread are quoted and read back whole.
  use title <- list.each(["true", "42", "- dash", "#tag", "a: b", "x #y", "[x]"])
  let doc =
    markdown.patch_frontmatter(
      markdown.parse("body\n"),
      Patch(..markdown.no_patch, title: Some(title)),
    )
  let assert Some(front) = doc.frontmatter
  assert front.title == Some(title)
  assert string.ends_with(markdown.serialize(doc), "---\n\nbody\n")
}

pub fn title_comes_from_frontmatter_then_first_heading_test() {
  assert markdown.title_of(markdown.parse("---\ntitle: F\n---\n# H\n"))
    == Some("F")
  assert markdown.title_of(markdown.parse("intro\n\n## two\n\n# H\n"))
    == Some("H")
  assert markdown.title_of(markdown.parse("intro\n\n## two\n")) == None
  assert markdown.title_of(markdown.parse("just text\n")) == None
}

pub fn a_document_is_named_by_its_title_else_heading_else_first_words_test() {
  assert markdown.name_of(markdown.parse("---\ntitle: F\n---\n## H\n"))
    == Some("F")
  assert markdown.name_of(markdown.parse("intro\n\n## two\n")) == Some("two")
  assert markdown.name_of(markdown.parse("just text\n")) == Some("just text")
  assert markdown.name_of(markdown.parse(
      "**Bold** start with [a link](https://x.example) and `code`\nsecond line\n",
    ))
    == Some("Bold start with a link and code")
  let long = string.repeat("字", 80)
  assert markdown.name_of(markdown.parse(long <> "\n"))
    == Some(string.repeat("字", 60) <> "…")
  assert markdown.name_of(markdown.parse("---\n\n- item\n")) == None
  assert markdown.name_of(markdown.parse("")) == None
}

pub fn asset_refs_are_exactly_the_content_addressed_ones_test() {
  let source =
    "![a](assets/ab/"
    <> hash_a
    <> ".png)\n\ninline ![v](assets/c0/"
    <> hash_b
    <> ".WebM) and again assets/ab/"
    <> hash_a
    <> ".png\n\n"
    // Wrong directory, short hash, upper-case hash, no extension, other host.
    <> "![x](assets/zz/"
    <> hash_a
    <> ".png) ![x](assets/ab/ab3f.png) ![x](assets/AB/"
    <> string.uppercase(hash_a)
    <> ".png) assets/ab/"
    <> hash_a
    <> " ![](https://example.com/a.jpg)\n"
  assert markdown.asset_refs(source) == [#(hash_a, "png"), #(hash_b, "WebM")]
  assert markdown.asset_refs("no assets/ here") == []
}
