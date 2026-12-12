# pdfrender-zig

Draws PDF pages into a pixel buffer. [pdf-zig](https://github.com/BearzRobotics/pdf-zig) reads the file; this draws what it
says. No cairo, GLib or GTK: paths are rasterized with z2d. LGPL-2.1-or-later with the Simple Library Usage exception (see Licence).

Started as a copy of [dkde](https://github.com/BearzRobotics/dkde)'s PDF renderer. Needs Zig 0.17.1.

```sh
zig fetch --save=pdfrender https://github.com/BearzRobotics/pdfrender-zig/releases/download/v0.3.0-rc.9/pdfrender-0.3.0-rc.9.tar.gz
```

A program that also imports pdf-zig itself should pin the same pdf-zig release as
`build.zig.zon` here, so that both get one module.

## Modules

| Module | What it is |
|---|---|
| `pdfrender` | `Document`, `pageSize`, `renderPage` / `renderPageWith`, `pageText`, `Diag`, `cff` |
| `canvas` | `Surface` and `Context`, with cairo's names for the part the renderer uses |
| `imgcodec` | image decoding (PNG, JPEG, GIF, ...) over `zigimg` |
| `zigimg` | the vendored, patched zigimg: take it from here to have one copy |
| `truetype` | glyph outlines and widths |
| `ebookrender` | ebook pages (only with `-Debook=true`) |
| `stb` | stb_image's JPEG decoder, shared by the two renderers |
| `openjpeg` | built-in OpenJPEG on Windows, empty elsewhere: for a program that builds `render.zig` itself (it needs this and `stb`) |

## One page into a buffer

`src/usage_test.zig` is the full example, run by `zig build test`:

```zig
const doc = try render.Document.openFromMemory(gpa, bytes); // or open(gpa, path)
defer doc.close();                                           // ...WithPassword for encrypted files
const size = render.pageSize(doc, 0).?;                      // points, rotation applied
const surface = canvas.Surface.imageCreate(.argb32, w, h);   // w = ceil(size.w * scale)
defer surface.destroy();
const cr = canvas.Context.create(surface);
defer cr.destroy();
cr.setSourceRgb(1, 1, 1);
cr.paint();
try render.renderPage(gpa, doc, 0, cr, scale, &diag);
```

The result is `surface.pixels`: `surface.w * surface.h` values, rows top down with no padding,
**premultiplied** `0xAARRGGBB` in a `u32` (bytes B, G, R, A on little-endian).

Annotations (highlights, notes, stamps, form field contents) are drawn with the page. A viewer
that draws them itself calls `renderPageWith(..., .{ .annotations = false })`.

With pdf-zig 0.14.0 (0.3.0-rc.7) nothing in the drawing changes; it only moves to that release.

With ebook-zig 0.1.0-rc.9 (0.3.0-rc.8) nothing in the drawing changes; it only moves to that release.

`ebookrender` 0.3.0-rc.9 has `Options.fill_pictures`: pictures are scaled up as well as down to fill the page, for comics (a page is one picture). Off by default; nothing else changes.

With pdf-zig 0.13.0 (0.3.0-rc.5) calibrated and ICC colours are converted as they say, and
layers follow the document's rules for viewing.

With pdf-zig 0.12.0 (0.3.0-rc.3) triangle-mesh shadings, transparency groups with soft masks and
clipping to text are drawn too. Groups are drawn into layers of their own, within a pixel budget
per page.

For a `.otf` file: `render.cff.tableOfSfnt` and `render.cff.Font.parse` give the outlines,
`truetype.Font.parseMetrics` the character map and widths.

## Fonts for text with no embedded font

Set `canvas.font_loader` before drawing, or such text is left out:

```zig
fn load(family: canvas.FontFamily, bold: bool, italic: bool) ?[]const u8 // TrueType bytes
canvas.font_loader = &load;
```

The bytes must stay valid. TrueType outlines only (an OpenType font with CFF outlines is not
read here). Liberation Sans, Serif and Mono are the usual choice on Linux.

## Global state, threads and forked children

* `canvas.font_loader` and `imgcodec.isolate_decoding` are plain globals: set them first.
* `imgcodec` decodes each image in a `fork`ed child of its own, because zigimg can panic on
  damaged files. In a child you already fork and can afford to lose, set
  `imgcodec.isolate_decoding = false`.
* `canvas` allocates with `std.heap.smp_allocator`, whatever allocator is passed to
  `renderPage`. Fork from a process that has not started threads using it, or the child can
  inherit a held lock.
* Draw on one thread at a time: one image fallback uses a C global (`stbi_jpeg_raw_cmyk`), and
  a `Document` is not locked.
* JPEG 2000 and JBIG2 images use the system's OpenJPEG and jbig2dec, loaded with `dlopen` at
  the first such image; a sandboxed child calls `render.preloadCodecs()` before it locks itself
  in. Without them the image is a pale box.
* On Windows there are no system copies: OpenJPEG is built into the program (module
  `openjpeg`; `-Dbundle-openjpeg=true` does the same elsewhere), and JBIG2 is left to pdf-zig's
  own decoder, which reads most of it. OpenJPEG is BSD-2-Clause: a program released with it built
  in must ship its copyright notice (the `LICENSE` file of that package).
* No memory or CPU limit is set here. A hostile file can ask for a lot: limit the child.

## Ebooks (0.3.0 release candidate)

```sh
zig fetch --save=pdfrender https://github.com/BearzRobotics/pdfrender-zig/releases/download/v0.3.0-rc.9/pdfrender-0.3.0-rc.9.tar.gz
```

The `ebookrender` module lays out and draws what [ebook-zig](https://github.com/BearzRobotics/ebook-zig)
reads (EPUB, MOBI, AZW3, FictionBook 2, DAISY text, and CBZ, CB7 and CBT comics; ebook-zig gives each comic page as a chapter with one picture). Ask for it with `-Debook=true`, or on the dependency:

```zig
const dep = b.dependency("pdfrender", .{ .target = target, .optimize = optimize, .ebook = true });
exe.root_module.addImport("ebookrender", dep.module("ebookrender"));
```

Import `ebook` from the same ebook-zig release as `build.zig.zon` here, so there is one module.

```zig
var blocks = try book.blocks(gpa, resource, &diag);               // one chapter, with its styles
var pages = try ebookrender.layout(gpa, cr, &book, &blocks, .{ .width = 480, .height = 720 });
pages.draw(cr, 0);                                                // paint the background first
```

Pictures are decoded when a page is drawn, so `draw` takes the layout by pointer, one thread at
a time. A page can also say what is under a point (`linkAt`, `offsetAt`), where to highlight a range
(`rects`) and which page holds a position (`pageOf`). Positions are byte offsets into
`blocks.text`, so they survive a change of page or type size. `src/ebook.zig` says what is not
done: no hyphenation, book fonts or real tables. Hebrew and Arabic lines run right to left;
shaping their letters and finding a font that has them is up to a `Shaper` the program gives in
`Options.shaper` (HarfBuzz, say). Without one the canvas's own text calls are used. Notes the book
hides are left off the pages; `blocks.note` finds one when its link is followed.

## Using cairo instead

`render.zig` imports `canvas` by name. A program with cairo can put its cairo bindings there:

```zig
const render = dep.module("pdfrender");
render.addImport("canvas", cairo_module); // replaces z2d's canvas
render.linkSystemLibrary("cairo", .{});
```

## Licence

This package's own code is LGPL-2.1-or-later with the Simple Library Usage exception (`LICENSE`):
a program may link it statically and be distributed under its own terms, provided each copy says
prominently that pdfrender-zig is used, and any copyright notices the program shows include
"Copyright (c) 2026 the pdfrender-zig authors". 0.3.0-rc.2 had a plain linking exception; releases
up to 0.3.0-rc.1 were GPL-2.0-or-later.

The exception covers this package only. What a program links with it keeps its own terms:

| Part | Licence |
|---|---|
| pdf-zig (needed) | LGPL-2.1-or-later with the Simple Library Usage exception, from 0.12.0: a program using it must say so prominently |
| ebook-zig (`ebookrender` only) | LGPL-2.1-or-later with a linking exception, from 0.1.0-rc.5 |
| z2d | MPL-2.0 |
| zigimg | MIT |
| stb_image | public domain or MIT |
| OpenJPEG (when built in) | BSD-2-Clause; ship its notice |
