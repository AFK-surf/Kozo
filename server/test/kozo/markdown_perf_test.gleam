//// The Markdown parser and a document write stay linear in the bytes they
//// are given, in work and in memory.  Work is counted in reductions, which a
//// busy CI runner does not change as it changes time: 4× the input may take
//// at most `max_work_growth`× the reductions (linear is 4, quadratic 16), and
//// each shape has a ceiling of reductions per byte (about twice what it
//// takes; the parser before it read lines by bytes took 3–1000× more on some).
//// The peak heap at 1 MiB, the input included, stays within a small multiple
//// of it (a line costs some 250 bytes of lists and slices, so short lines cost
//// more per byte).

import gleam/int
import gleam/list
import gleam/string
import kozo/doc/markdown
import kozo/doc_service_test as fixture
import kozo/storage/local_fs
import kozo/support
import kozo/sync/engine
import kozo/sync/model
import kozo/sync/state

@external(erlang, "kozo_perf_test_ffi", "measure")
fn measure(work: fn() -> a) -> #(Int, Int)

@external(erlang, "erlang", "byte_size")
fn byte_size(text: String) -> Int

const kib = 1024

/// Linear is 4; quadratic would be 16.
const max_work_growth = 6

type Shape {
  Shape(
    name: String,
    /// A document of about that many bytes.
    make: fn(Int) -> String,
    /// Reductions per 100 bytes at 1 MiB, at most.
    max_work: Int,
    /// Peak heap / input at 1 MiB, at most.
    max_heap: Int,
  )
}

fn shapes() -> List(Shape) {
  [
    Shape("paragraphs", repeat_to(paragraph(), _), 120, 8),
    Shape("one paragraph on one line", repeat_to("word ", _), 5, 4),
    Shape(
      "one paragraph of short lines",
      repeat_to("word word word word\n", _),
      1600,
      18,
    ),
    Shape(
      "a long code block",
      fn(n) { "```\n" <> repeat_to("let x = 1\n", n) },
      620,
      32,
    ),
    Shape("a table", repeat_to("| a | b | c |\n|---|---|---|\n", _), 300, 28),
    Shape("nested lists", nested_lists, 2500, 12),
    Shape("unclosed inline marks", repeat_to("*a `b [c _d ~e ![f ", _), 5, 4),
    Shape("quotes", repeat_to("> quoted line of words\n", _), 200, 18),
    // Chinese: lines that start and end with characters that are not ASCII.
    Shape(
      "中文段落",
      repeat_to(string.repeat("中文段落里的一句话，", 12) <> "\n\n", _),
      130,
      8,
    ),
    Shape(
      "中英混排",
      repeat_to(string.repeat("Kozo 是一个 writing app，", 10) <> "\n\n", _),
      170,
      8,
    ),
    Shape("中文单行长段落", repeat_to("中文的字", _), 5, 4),
    Shape("全角标点结尾的短行", repeat_to("这是一行短句。\n", _), 1500, 18),
    Shape("中文列表", repeat_to("- 列表里的一项：内容\n", _), 1700, 16),
    Shape("中文引用", repeat_to("> 引用里的一行话。\n", _), 200, 16),
    Shape("中文表格", repeat_to("| 列一 | 列二 | 列三 |\n|---|---|---|\n", _), 200, 20),
  ]
}

fn paragraph() -> String {
  string.repeat("Some words of a paragraph, ", 15) <> "\n\n"
}

fn repeat_to(piece: String, bytes: Int) -> String {
  string.repeat(piece, bytes / byte_size(piece) + 1)
}

/// Items nested 40 deep, again and again.
fn nested_lists(bytes: Int) -> String {
  let one =
    int.range(from: 0, to: 40, with: [], run: fn(acc, depth) {
      [
        string.repeat("  ", depth)
          <> "- item at depth "
          <> int.to_string(depth)
          <> "\n",
        ..acc
      ]
    })
    |> list.reverse
    |> string.concat
  repeat_to(one, bytes)
}

pub fn parse_is_linear_in_work_and_memory_test() {
  use shape <- list.each(shapes())
  let small = shape.make(256 * kib)
  let large = shape.make(1024 * kib)
  let #(small_work, _) = measure(fn() { markdown.parse(small) })
  let #(large_work, large_peak) = measure(fn() { markdown.parse(large) })
  // A few thousand reductions are fixed costs, not growth.
  let growth = large_work / int.max(small_work, 10_000)
  assert growth <= max_work_growth
    as {
      shape.name
      <> ": 4× the bytes took "
      <> int.to_string(growth)
      <> "× the reductions"
    }
  let per_100_bytes = large_work * 100 / byte_size(large)
  assert per_100_bytes <= shape.max_work
    as {
      shape.name
      <> ": "
      <> int.to_string(per_100_bytes)
      <> " reductions per 100 bytes"
    }
  let ratio = large_peak / byte_size(large)
  assert ratio <= shape.max_heap
    as {
      shape.name
      <> ": a peak heap of "
      <> int.to_string(ratio)
      <> "× the document"
    }
}

/// A whole synchronized publish (verify digest, store body, publish root) of 1 MiB: one paragraph on a
/// single line (the shape that cost 60× its size before), the same in
/// Chinese, and Chinese paragraphs.
pub fn writing_a_long_document_stays_small_test() {
  let assert Ok(storage) = local_fs.open(support.tmp_dir())
  let #(actor, _) = fixture.initialize(storage)
  use #(name, source) <- list.each([
    #("one line", repeat_to("word ", 1024 * kib)),
    #("一行中文", repeat_to("中文的字", 1024 * kib)),
    #("中文段落", repeat_to(string.repeat("中文段落里的一句话，", 12) <> "\n\n", 1024 * kib)),
  ])
  let view = fixture.current(storage, actor)
  let key = "publish_" <> int.to_string(state.cursor(view).seq)
  let batch =
    fixture.batch(view, key, [
      model.CreateDocument(
        key,
        fixture.workspace_root,
        name <> ".md",
        model.Inline(<<source:utf8>>),
        fixture.audience(view, 0),
      ),
    ])
  let #(_, peak) =
    measure(fn() { engine.push(storage, fixture.ws_id, actor, batch) })
  let reopened = fixture.current(storage, actor)
  assert state.body(reopened, key) == Ok(<<source:utf8>>)
  let ratio = peak / byte_size(source)
  assert ratio <= 6
    as {
      name <> ": a peak heap of " <> int.to_string(ratio) <> "× the document"
    }
}
