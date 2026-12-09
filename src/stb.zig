// SPDX-License-Identifier: LGPL-2.1-or-later WITH Simple-Library-Usage-exception
//! stb_image's JPEG decoder (third_party/stb), for what zigimg refuses. A module
//! of its own so that a program drawing PDF pages and ebooks links it once.

pub extern fn stbi_load_from_memory(buffer: [*]const u8, len: c_int, x: *c_int, y: *c_int, comp: *c_int, req_comp: c_int) ?[*]u8;
pub extern fn stbi_image_free(data: *anyopaque) void;
/// Set to 1 to get a CMYK JPEG's four channels as they are. A global.
pub extern var stbi_jpeg_raw_cmyk: c_int;
