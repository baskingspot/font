# Design

Why the package works the way it does. The code started in Framezero, a GUI toolkit in Zig.

## Match HarfBuzz

Use HarfBuzz as the reference for shaping. Versions disagree about some text,
so match one of them, 15.2.0, everywhere. The dev shell builds it, because few
distributions ship it, and the tests refuse an older one. In exchange, everyone
compares with the same glyphs. Take the test fonts from Debian 13 at fixed hashes, since
tests name glyph IDs and patch tables. A test never skips because a font or the
library is missing: that would pass without checking anything.

Shape one run with one face. The caller decides which face draws what, because
that takes line layout, emoji and the user's desktop into account. Glyph 0 marks
what the face lacks. Painting stays outside too, so the package needs no rasterizer.

Take graphemes, scripts, mirrored characters, mark composition and joining types from
the [text package](https://github.com/baskingspot/text), so that all of them follow
one Unicode release.

Pass an allocator to each call that allocates, and store none, as with `std.ArrayList`.

## Shape text

Share character mapping, horizontal metrics and OpenType layout between
TrueType and supported CFF1 and CFF2 faces. Shape simple left-to-right runs,
Arabic, Syriac, Hebrew, Thai, Lao, nine Indian scripts, Khmer and Burmese in Zig,
and 59 scripts from Sinhala to Tibetan in [one engine](../../src/universal.zig).
About 70 others count as [plain](../../src/script.zig): their letters
need no reordering or joining, so the font's default features are enough. They
include Korean syllables, Bopomofo, Cherokee, Inuktitut, Tifinagh, Yi, Braille
and, from right to left, Thaana. HarfBuzz has no engine of its own for most of
them either. The rest stay refused, because we could not compare them with
HarfBuzz or they need more code.

Keep graphemes together when assigning scripts. Apply joining and layout of
right-to-left letters in logical order, then emit visual order. Compare glyphs,
clusters, advances and offsets against HarfBuzz.

Run every GSUB and GPOS rule through [one matcher](../../src/matcher.zig).
It decides what each lookup skips and applies nested lookups at any glyph
of a match. Special cases for the rules that common fonts use were faster to
prove correct one at a time, but refused text in whichever font came next.
Each glyph carries 16 bytes: its class, the letters of a ligature that it
holds or belongs to, which features apply to it, and its place in a syllable.
That is enough to put a mark on its own letter of a ligature without a separate
pass per script. Indian scripts use four of those bytes. Keeping them apart
would save other text half a percent of its time, but every rule that inserts or
moves a glyph would have to update two buffers.
Substitute in a gap buffer, so a rule that adds or removes glyphs moves no more
than the glyphs it passes.

Shape right-to-left runs of only punctuation and symbols in visual order.
Fonts write those rules for the order they appear in, whichever way the
surrounding text runs, and HarfBuzz does the same. Hebrew and Arabic runs
stay in logical order, including the punctuation inside them.
Swap a mirrored character for its counterpart, or keep it if the font lacks the
counterpart. Fonts can bring mirror images for characters without one, such as
"√". Apply those rules only to the characters we didn't swap ourselves. Keep
all 438 pairs of Unicode in 3.5 KB. With a short list of our own, an arrow or
a circled number between Hebrew words became a box.

Compose and split letters with marks in every supported script as HarfBuzz
does. File names from macOS and some keyboards store marks apart. Order up to
32 marks before composition and substitution, and reject longer stacks. If the
font lacks a composite, draw the letter and its marks, but split off only marks
that the font has. Glyphs that a substitution makes from a letter keep its byte
offset. The Unicode tables come from `text`. This avoids rewriting application
text or maintaining a second offset map.
Take apart the characters that composition never makes too, such as the ohm sign,
the tone mark U+0340 and Hebrew letters with points, as HarfBuzz does. Text from
elsewhere holds them, and a font often has only what they stand for. `text` gives
no single step for these, so derive it from the composed form. A character with a
variation selector stays as it is.
Let symbols and punctuation hold marks, come apart and combine as letters do.
Notations such as Znamenny consist of symbols with marks, and "=" with a stroke
is the same text as "≠".
Hang a mark that has no letter at the start of a line from a dotted circle, so that
it is not a box. A mark after a hidden control has a letter before that control.
Leave it there without a circle, so that a font with GPOS can still place it on the
letter. Without GPOS, defer it to another font.

Join Syriac letters with [the code for Arabic](../../src/arabic.zig). Its
letter alaph takes three more forms, depending on the letter before it and the
end of the word. Refuse a Syriac run with an abbreviation mark or an Arabic one
with an enclosing sign if the font splits it into parts to stretch over the
letters. We draw no stretched signs, and found none in ordinary text.

Order Hebrew and Arabic marks the way fonts expect, which differs from Unicode's
own order: dagesh before vowels, shadda before vowels, and hamza next to its
letter. Split the Thai and Lao vowel am into a circle and a letter, and put the
circle under the tone marks before it. Refuse marked Hebrew, Arabic, Thai or Lao
when the font has no positions for it, instead of placing marks by their ink.
Of 87 Hebrew fonts we checked, 82 have those positions. Refuse
marked Hebrew without a `mark` feature and Thai without Thai rules too: HarfBuzz
swaps in precomposed or private characters there, which only old fonts need.

Shape Devanagari, Bengali, Gurmukhi, Gujarati, Odia, Tamil, Telugu, Kannada and
Malayalam in [one engine](../../src/indic.zig). Fonts for them expect the
glyphs of a syllable in another order than the text, so split the run into
syllables, reorder each before its letters join, and again after. The rules of
OpenType leave much of this open, so follow HarfBuzz, which studied what
Windows does. Give a sign without a letter a dotted circle. Fonts carry rules
under an old and a new script tag that expect the virama in different places.
Prefer the new one and support both.

[Generate](../../tools/generate_syllables.py) the categories of characters and
a state machine for each syllable grammar from Unicode's data. The tables take
30 KiB. Matching then takes one step per character, and the grammar stays
readable in one place. Refuse a syllable of more than 127 glyphs, because
reordering takes quadratic time and no word needs one.

Refuse these scripts in a font that treats them like Latin, or that only has
rules for the Universal Shaping Engine (tags such as `dev3`). None of the 445
fonts we checked needs either. Turn ligatures from `liga` off here, as HarfBuzz
does, even if a style asks for them. Marks keep the widths that the font
gives them here and in Khmer. In other scripts they take no width.

Khmer and Burmese use the same syllables, stages and dotted circles, but each has
a short order of its own. Refuse Burmese in fonts that know only the older tag
`mymr`, because HarfBuzz leaves their glyphs in the order of the text. We found one,
Tharlon.

Tibetan, Javanese, Mongolian, N'Ko, Adlam, Sinhala and 60 other scripts share
[one engine](../../src/universal.zig), written after HarfBuzz's version of
Microsoft's Universal Shaping Engine. It has one syllable grammar for all of
them, so one more script costs a name in two lists and some table entries.
Separate code for each would be longer in total. Tifinagh, Tai Le and five others
have no syllables to reorder, so a font without rules of its own for them can still
draw them like Latin. Letters that join take their
form from the code for Arabic. HarfBuzz corrects Unicode's categories with
[data from Microsoft](../../SYLLABLES-LICENSE), and so do we. Draw Mongolian
in horizontal rows from left to right, as browsers do by default. Columns would
need vertical layout.

Take a script into this engine only if it matches HarfBuzz without code of its
own. Brahmi, Khojki, Khudawadi, Modi, Takri and Tirhuta need a list of vowels that
look like others, as we have for Devanagari. Tai Tham fonts that we found have
no rules for the script, so HarfBuzz would leave its signs in the order of the
text. Khitan Small Script has a filler that we don't map. We found no font for
Dives Akuru.

Open fonts that also carry Graphite or Apple rules, and use their OpenType
rules. HarfBuzz prefers the others by default, so fonts such as Padauk, Khmer
and Scheherazade can look slightly different here. We accept that instead of
adding two more rule engines for 29 of about 5,000 font files. Pass over such a
font for Arabic, Syriac, Hebrew, Thai, Lao and the scripts that reorder
syllables when its OpenType rules don't name the script. Letters would come out
in the wrong order or without their joined forms, and another font can draw
them right. Latin and other simple scripts lose only refinements such as
ligatures and kerning. Ignore the tracking in Apple's `trak` too. HarfBuzz reads
it from fonts that also have `STAT`, but takes it for 12 points at every size if
the app names none. That spacing would be wrong at most sizes.

Hide the characters that Unicode calls default ignorables: joiners, soft
hyphens, directional marks and isolates, and variation selectors. Like
HarfBuzz, let a substitution rule match one, as an emoji font does with a
joiner, and otherwise look past it. A non-joiner and, in Arabic, a joiner
still stop ligatures. Kerning and marks look past all of them. Draw what is
left as a space without a width. A ligature owns the hidden characters inside
it, so they add no caret stops there.

Give a space that the font lacks the width of its kind, such as a fifth of an
em for a thin space.

Resolve anchors after kerning. With GPOS, keep the placement of unattached
marks but zero their advance. Without GPOS or GSUB, use static TrueType glyph
bounds for marks above and below (combining classes 230 and 220). Defer
unsupported classes on this path and deeper stacks rather than guessing at
placement.

Don't cap subtables per lookup. Noto CJK's composition lookup has 268, and
some fonts kern with more than 256 in one stage, so charge each one visited
against the run's work budget instead. Test regional forms against the selected
collection member, since members can share outlines but map the same character
to different glyphs.

Skip rules that a run can't start. Code fonts select over a hundred contextual
lookups, most of which start on a few symbols. When preparing a plan, record in
24 bytes per lookup and per subtable which glyphs can start it. Test the whole
run against each lookup, then each glyph, before reading any rule. This costs one
pass over the font's coverage tables per script and direction. Each face keeps
its last eight plans, because one line can alternate between that many:
Japanese alone uses kanji, two kana, Latin and digits. A damaged subtable fails
only the runs with a glyph that reaches it.

Let a run turn a font's optional features on or off and name its language, for
example to stop code ligatures, line up digits or draw Serbian letters. A
setting covers the whole run and wins over our defaults, except that contextual
alternates never apply to the parts of a Korean syllable, as in HarfBuzz. A plan
keeps its own copy of the settings, so another style takes another of the face's
eight plans.
Accept 16 settings per run. More is an error, because dropping some would draw
the wrong forms. The default style uses the font's default language and costs
one comparison per run. Find language names in a
[table](../../src/language.zig) of every two-letter code and of the longer
ones that fonts rename. Leave picking the language to the caller.

Resolve feature variations once, when opening an instance. The first range
that holds the coordinates replaces whole features. Many variable fonts,
including Cascadia Code, use this even at the default weight. Run `rvrn`
before every other GSUB feature, as HarfBuzz does, so ligatures see the
replaced glyphs. A range with an unknown condition never matches, but damaged
ranges reject the font at open.

Apply GPOS to Hebrew only if the table names the Hebrew script, as HarfBuzz
does. Other scripts fall back to the default rules. When GPOS is skipped,
or is absent or without kerning, apply the pairs of the `kern` table. Only read
its plain list of pairs, the one kind that Windows supports. Every such table we
found uses it.

Bound substitution and positioning at 65,536 units of work per run plus 2,048
per glyph each. Reject the run once a position sums past 2^28, because a font
can repeat one lookup thousands of times within that work.
JetBrains Mono takes about 100 units per glyph of ordinary text. Display fonts
such as Kablammo take up to 3,000 for a short run, and the Urdu font Gulzar
tries thousands of rules on a word of two letters. The fixed part covers both.
Noto Sans Duployan draws "=" with over 90 glyphs and is the only font we found
that needs more. In 30,000 damaged copies of 20 fonts, the slowest run of 200
bytes took 11 ms in a checked build. Nested lookups go 32 deep, and one rule
tracks up to 64 glyphs, as in HarfBuzz.

When a run exhausts a limit, treat it as unsupported so callers
can try another face or escape the text. Printable ASCII is what they escape
to, so shape it from nominal glyphs instead. It loses ligatures and kerning,
but every label can still be drawn without a second retry in each caller.

Opening a face doesn't read every rule, so damage can surface in the middle of
a paragraph. Refuse only the run that reaches it, as if the font didn't
support that text. The caller loses the diagnosis, but one bad font in the
list can't take down a layout that another font can draw. A missing rule list
or a class without rules is not damage: HarfBuzz reads both as no rules.

Resolve the same named instance and axis overrides for shaping and painting.
Apply HVAR advances after substitution. Process mark attachments in lookup
order, then resolve offsets using final horizontal advances. Round the distance
between two variable anchors once. Leave advances and anchors alone when every
axis is at its default, even if the caller names those values.
Cache up to 128 region weights per store and compute the rest for each delta,
so a font with more regions pays in time instead of every font in memory.
Refuse stores with more than 16,384 axis ranges. Apply MVAR line metric deltas
before scaling and rounding, including at the default instance.

Give the line, underline, strikeout, letter heights and script offsets in font
units too, unrounded, because SVG scales and transforms text after layout. A
value that the font lacks is null, and the caller picks a fallback, since formats
disagree about those. Read the variations of these metrics on request, so that
opening a face costs no more and damage there costs only these metrics.

## Read outlines

Accept uniform reciprocal-em matrices for CFF1 and CFF2. Validate up to 32
font dictionaries at open and select local subroutines by glyph ID. Reject
per-dictionary matrices. Draw unhinted Type 2 flex as two cubics. Bound call
depth and expanded work. Resolve CFF2 blends across axes once per instance, for
up to 511 regions, the most its operand stack can hold. Each glyph can name
the data set whose regions it uses.

Apply `gvar` deltas to the original TrueType contours
and to component translations before applying transforms. Point attachments
ignore component deltas and align the transformed child to a previously
assembled point. A varied left phantom moves the pen origin, as in HarfBuzz.
Fonts without `gvar` keep their default outlines. Reuse the static outline walk
and keep deltas and moved components in the unused part of its scratch.

Read every format through one `font.Outlines`, and return font units instead of
masks or raster commands. SVG text strokes outlines and bends them along paths,
so it needs them before a rasterizer does. `font` therefore does not import
`raster`. Hand out points first and segments second: painting snaps, thickens
and maps the points in place without a copy, and only the segment iterator
knows how each format joins them.

Bound the work a glyph may cost, not the features it may use. Limits on
points, tuples and regions rejected letters in fonts such as Splash, Roboto Flex
and Google Sans Flex. Charge each glyph for the points its tuples move (4,194,304) and the
steps its CFF program runs (262,144) instead, and stop growing the point list at 262,144.
Google Sans Flex stays under a sixteenth of the tuple limit. A damaged font then fails in
bounded time and memory.
