Vendored from https://github.com/Vidvox/hap at commit d847f6bbd3be88575dd4ef33a877243780e3be76 (2024-07-25): source/hap.c, source/hap.h. License: BSD-2-Clause, see LICENSE.

## Local changes

Upstream has no fix for these (checked 2026-11-18: no commit to `source/hap.c` after `c7abb0c` of 2022-05-06, no
open pull request); the B265 changes are marked `local, B265` in a comment in `hap.c`, the B562 casts carry no marker.

- B265 (2026-11-18): bounds checks for frames from a file. `hap_read_section_header` compares by subtraction, so a
  section length of 0xFFFFFFF8 or more no longer wraps the header sum; `hap_decode_header_complex_instructions`
  refuses an empty chunk table; `hap_decode_single_texture` refuses a chunk whose offset or size reaches outside the
  frame data. Each returns `HapResult_Bad_Frame`. Valid frames decode byte for byte as before
  (`HAPFrameBoundsTests`).

- B562 (2026-12-02): eleven explicit casts where upstream passes a `size_t` or `unsigned long` to a `uint32_t` or `unsigned int` parameter (`hap_write_section_header`, `hap_write_4_byte_uint`, `hap_read_section_header`, `hap_get_section_at_index`); the values are section lengths and frame sizes, 32-bit fields in the HAP format, so each cast names the type the value already became. Silences `-Wshorten-64-to-32`, which the Swift 6.4 toolchain's build system turns on for C targets; nothing else changes.

To carry the patches over a re-vendor: `git diff fdc30e40^ fdc30e40 -- Sources/CHap/hap.c` is the B265 change and
`git diff ad7206bc^ ad7206bc -- Sources/CHap/hap.c` the B562 casts; apply both to the new upstream `hap.c` with `git apply`,
then run `swift test --filter HAPFrameBoundsTests`.
