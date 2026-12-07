# Shared specifications

## `markdown-golden/`

The contract between the Gleam (`server/src/kozo/doc/markdown.gleam`) and Pion
(`ui/packages/kozo_core`) Markdown code. Each case is `<name>.md` plus the block tree
expected from it, `<name>.blocks.json`. Both languages load every case in CI.

```text
{ "frontmatter": null | { id, title, font: string | null, tags: [string], raw },
  "blocks": [ { "type": ..., <fields>, "raw": string } ] }
```

| `type` | fields |
| --- | --- |
| `paragraph` | `text` |
| `heading` | `level` 1–6, `text` |
| `bullet_item` | `indent`, `text` |
| `ordered_item` | `indent`, `number`, `text` |
| `check_item` | `indent`, `checked`, `text` |
| `blockquote` | `text` (markers removed) |
| `code_block` | `lang` (`""` for none), `text` |
| `divider` | |
| `image`, `video` | `alt`, `src` |
| `raw_block` | |

- **Lossless**: `frontmatter.raw` followed by every block's `raw` is the file, byte for byte.
  `raw` includes the blank lines after a block; blank lines at the start of the body belong
  to the first block.
- **Closed**: these 11 types and fields are all there are. A construct without a type
  (tables, display math, HTML, setext headings, footnote and link definitions, indented
  code) is a `raw_block`.
- `text` is inline Markdown source with line endings normalised to `\n`. `indent` is the
  list nesting depth, from 0.
- An image alone on its line is an `image`, or a `video` when `src` ends in `.mp4`, `.m4v`,
  `.mov` or `.webm` (any case). Anywhere else it is part of the paragraph.
- Frontmatter interprets `id`, `title`, `font` (`sans`, `serif` or `mono`) and `tags`;
  anything else in it is only kept in `raw`.

Write the expected tree by hand from these rules; never copy it from a parser's output.
