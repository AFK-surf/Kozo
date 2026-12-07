//// Block-level serialization, frontmatter updates and asset references.

import gleam/list
import gleam/option.{None, Some}
import gleam/string
import kozo/doc/markdown.{
  BulletItem, CheckItem, CodeBlock, Divider, Heading, Image, OrderedItem,
  Paragraph, Patch, Video,
}

const hash_a = "ab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3fab3f"

const hash_b = "c0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0de"

fn blocks(source: String) -> List(markdown.Block) {
  list.map(markdown.parse(source).blocks, fn(b) { b.block })
}

/// The source written for a block reads back as that block.
pub fn block_source_reads_back_test() {
  let cases = [
    Paragraph("Two\nlines with **marks**"),
    Heading(1, "标题"),
    Heading(6, ""),
    BulletItem(0, "bullet"),
    OrderedItem(0, 7, "seventh"),
    CheckItem(0, False, "todo"),
    CheckItem(0, True, "done\ncontinued"),
    markdown.Blockquote("quoted\n\nsecond paragraph"),
    CodeBlock("gleam", "let x = 1\n\nlet y = 2"),
    CodeBlock("", ""),
    CodeBlock("md", "```\ninner fence\n```"),
    Divider,
    Image("封面", "assets/ab/" <> hash_a <> ".png"),
    Video("", "assets/c0/" <> hash_b <> ".mp4"),
  ]
  use block <- list.each(cases)
  assert blocks(markdown.block_source(block) <> "\n") == [block]
}

pub fn nested_items_keep_their_depth_test() {
  let items = [
    OrderedItem(0, 1, "one"),
    BulletItem(1, "nested under a number"),
    CheckItem(2, True, "deeper"),
    BulletItem(0, "back out"),
  ]
  let source =
    list.map(items, fn(i) { markdown.block_source(i) <> "\n" })
    |> string.concat
  assert blocks(source) == items
}

pub fn replacing_a_block_moves_no_other_byte_test() {
  let source =
    "---\r\ntitle: T\r\nx-custom: keep\r\n---\r\n\r\n# Old\r\n\r\n\r\n| a | b |\r\n|---|---|\r\n\r\nlast"
  let doc = markdown.parse(source)
  let edited = markdown.replace_block(doc, 0, Heading(2, "New"))
  assert markdown.serialize(edited) == string.replace(source, "# Old", "## New")
  assert list.map(edited.blocks, fn(b) { b.block })
    == [Heading(2, "New"), markdown.RawBlock, Paragraph("last")]
  // The last block has no line ending, and gets none.
  let edited = markdown.replace_block(doc, 2, Paragraph("end"))
  assert markdown.serialize(edited) == string.replace(source, "last", "end")
  // Out of range, and a block with nothing to write, change nothing.
  assert markdown.replace_block(doc, 9, Divider) == doc
  assert markdown.replace_block(doc, 1, markdown.RawBlock) == doc
}

pub fn inserting_and_deleting_blocks_test() {
  let doc = markdown.parse("First.\nstill first\n\n- a\n- c\n")
  let doc = markdown.insert_block(doc, 2, BulletItem(0, "b"))
  assert markdown.serialize(doc) == "First.\nstill first\n\n- a\n- b\n- c\n"
  let doc = markdown.insert_block(doc, 4, Paragraph("Last."))
  assert markdown.serialize(doc)
    == "First.\nstill first\n\n- a\n- b\n- c\n\nLast.\n"
  let doc = markdown.insert_block(doc, 0, Heading(1, "Top"))
  assert list.map(doc.blocks, fn(b) { b.block })
    == [
      Heading(1, "Top"),
      Paragraph("First.\nstill first"),
      BulletItem(0, "a"),
      BulletItem(0, "b"),
      BulletItem(0, "c"),
      Paragraph("Last."),
    ]
  let doc = markdown.delete_block(doc, 1)
  assert markdown.serialize(doc) == "# Top\n\n- a\n- b\n- c\n\nLast.\n"
  // Appending to a file that does not end in a line ending.
  let doc = markdown.insert_block(markdown.parse("tail"), 1, Divider)
  assert list.map(doc.blocks, fn(b) { b.block }) == [Paragraph("tail"), Divider]
}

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
