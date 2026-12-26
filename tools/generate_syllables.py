"""Run python3 tools/generate_syllables.py PATH_TO_UCD with Unicode 18.0.0.

Inputs: https://www.unicode.org/Public/18.0.0/ucd/ (see UNICODE-LICENSE)
and the two IndicXCategory-Additional.txt files that Microsoft gave HarfBuzz, from
https://github.com/harfbuzz/harfbuzz/tree/15.2.0/src/ms-use, in the same directory.
The categories, their exceptions and the grammars follow HarfBuzz's shapers,
which record how fonts and Uniscribe treat these characters.
"""

import hashlib
import re
import sys
from pathlib import Path

out = Path(__file__).parent.parent / 'src'


def records(name, digest):
    data = (Path(sys.argv[1]) / name).read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f'Expected Unicode 18.0.0 {name}')
    for line in data.decode().splitlines():
        fields = line.partition('#')[0].strip()
        if fields and not fields.startswith('@'):
            yield [field.strip() for field in fields.split(';')]


def points(span):
    bounds = span.split('..')
    return range(int(bounds[0], 16), int(bounds[-1], 16) + 1)


# In the order of Category and Place in syllable.zig.
categories = ('other consonant vowel nukta virama nonjoiner joiner matra modifier accent placeholder '
              'dotted_circle register matra_post repha ra medial symbol stacked modifier_post '
              'vowel_above vowel_below vowel_before vowel_after robatic upper_sign final_sign '
              'asat medial_ha medial_ra medial_wa medial_ya tone selector medial_la '
              'inert subjoined virama_modifier stacker sakot reordering_killer number number_joiner '
              'nukta_above nukta_below medial_before medial_above medial_below medial_after '
              'modifier_before modifier_above modifier_below modifier_after '
              'final_above final_below final_after ending_above ending_below ending_after '
              'symbol_above symbol_below').split()
places = ('start reph pre_matra pre_base base after_main above before_sub below after_sub before_post '
          'post after_post modifier end').split()

syllabic = dict(
    Avagraha='symbol', Bindu='modifier', Brahmi_Joining_Number='placeholder', Cantillation_Mark='accent',
    Consonant='consonant', Consonant_Dead='consonant', Consonant_Final='medial', Consonant_Head_Letter='consonant',
    Consonant_Initial_Postfixed='consonant', Consonant_Killer='matra', Consonant_Medial='medial',
    Consonant_Placeholder='placeholder', Consonant_Preceding_Repha='repha', Consonant_Subjoined='medial',
    Consonant_Succeeding_Repha='medial', Consonant_With_Stacker='stacked', Gemination_Mark='modifier',
    Invisible_Stacker='virama', Joiner='joiner', Non_Joiner='nonjoiner', Nukta='nukta', Number='placeholder',
    Number_Joiner='placeholder', Pure_Killer='matra', Register_Shifter='register', Syllable_Modifier='modifier',
    Tone_Mark='nukta', Virama='virama', Visarga='modifier', Vowel='vowel', Vowel_Dependent='matra',
    Vowel_Independent='vowel')
# Split signs take the side of their last part.
sides = dict(
    Left='left', Top='top', Bottom='bottom', Right='right', Bottom_And_Right='right', Left_And_Right='right',
    Top_And_Bottom='bottom', Top_And_Bottom_And_Left='bottom', Top_And_Bottom_And_Right='right',
    Top_And_Left='top', Top_And_Left_And_Right='right', Top_And_Right='right')

exceptions = {cp: 'placeholder' for cp in (0x2015, 0x2022, *range(0x25fb, 0x25ff), 0x9fc, 0xc80, 0xd04)}
exceptions.update({cp: 'ra' for cp in (0x930, 0x9b0, 0x9f0, 0xa30, 0xab0, 0xb30, 0xbb0, 0xc30, 0xcb0, 0xd30)})
exceptions.update({cp: 'consonant' for cp in (0xa72, 0xa73)})
exceptions.update({cp: 'accent' for cp in (*range(0x1ce2, 0x1ce9), 0x1ced)})
exceptions.update({cp: 'symbol' for cp in (*range(0xa8f2, 0xa8f8), *range(0x1ce9, 0x1ced), *range(0x1cee, 0x1cf2))})
exceptions.update({0x953: 'modifier', 0x954: 'modifier', 0xa40: 'matra_post', 0xa51: 'matra', 0xafb: 'nukta',
                   0xb55: 'nukta', 0x25cc: 'dotted_circle'})

# Khmer
exceptions[0x179a] = 'ra'
exceptions[0x17d9] = 'placeholder'
exceptions.update({cp: 'robatic' for cp in (0x17c9, 0x17ca, 0x17cc)})
exceptions.update({cp: 'upper_sign' for cp in (0x17c6, 0x17cb, *range(0x17cd, 0x17d2))})
exceptions.update({cp: 'final_sign' for cp in (0x17c7, 0x17c8, 0x17d3, 0x17dd)})
# Burmese
exceptions.update({cp: 'ra' for cp in (0x1004, 0x101b, 0x105a)})
exceptions.update({cp: 'accent' for cp in (0x1032, 0x1036)})
exceptions.update({cp: 'medial_wa' for cp in (0x103d, 0x1082)})
exceptions.update({cp: 'medial_ya' for cp in (0x103b, 0x105e, 0x105f)})
exceptions.update({cp: 'tone' for cp in (0x1063, 0x1064, *range(0x1069, 0x106e), 0xaa7b)})
exceptions.update({cp: 'modifier' for cp in (0x1038, *range(0x1087, 0x108e), 0x108f, *range(0x109a, 0x109d))})
exceptions.update({cp: 'selector' for cp in range(0xfe00, 0xfe10)})
exceptions.update({0x103a: 'asat', 0x103c: 'medial_ra', 0x103e: 'medial_ha', 0x104a: 'placeholder',
                   0x104e: 'consonant', 0x1060: 'medial_la'})

blocks = ('Basic Latin', 'Latin-1 Supplement', 'Devanagari', 'Bengali', 'Gurmukhi', 'Gujarati', 'Oriya', 'Tamil',
          'Telugu', 'Kannada', 'Malayalam', 'Vedic Extensions', 'General Punctuation',
          'Superscripts and Subscripts', 'Devanagari Extended', 'Khmer', 'Myanmar', 'Myanmar Extended-A',
          'Myanmar Extended-B', 'Myanmar Extended-C', 'Devanagari Extended-A', 'Bengali Supplement')

# Where the parts of a vowel sign go, by the side they appear on.
right = dict(Devanagari='after_sub', Bengali='after_post', Gurmukhi='after_post', Gujarati='after_post',
             Oriya='after_post', Tamil='after_post', Malayalam='after_post')
top = dict(Gurmukhi='after_post', Oriya='after_main', Telugu='before_sub', Kannada='before_sub')
bottom = dict(Gurmukhi='after_post', Gujarati='after_post', Tamil='after_post', Malayalam='after_post',
              Telugu='before_sub', Kannada='before_sub')


def matra_place(cp, side, block):
    if side == 'right' and block == 'Telugu':
        return 'before_sub' if cp <= 0xc42 else 'after_sub'
    if side == 'right' and block == 'Kannada':
        return 'before_sub' if cp < 0xcc3 or cp > 0xcd6 else 'after_sub'
    table = dict(left={}, right=right, top=top, bottom=bottom)[side]
    return 'pre_matra' if side == 'left' else table.get(block, 'after_sub')


def place(cp, category, side, block):
    if cp == 0xb01:
        return 'before_sub'
    if cp == 0xa51:
        return 'below'
    if category in ('consonant', 'stacked', 'ra', 'medial', 'vowel', 'placeholder', 'dotted_circle'):
        return 'base'
    if category in ('matra', 'matra_post'):
        return matra_place(cp, side, block)
    if category in ('modifier', 'modifier_post', 'accent', 'symbol'):
        return 'modifier'
    if category in ('register', 'virama') and side:
        return dict(left='pre_base', top='above', bottom='below', right='post')[side]
    return 'end'


block_of = {}
for span, name in records('Blocks.txt', 'a58f8d322f3c5e254f9f97b1cbf76a454a7e02de6ac35619a5e4f27aaabfd553'):
    if name in blocks:
        block_of.update(dict.fromkeys(points(span), name))
syllabic_of = {}
for span, value in records('IndicSyllabicCategory.txt',
                           'a2b3aacf6b3e7bad4ca351ef985d9543825e20280ff280c25f646d9bc4ce304c'):
    syllabic_of.update(dict.fromkeys(points(span), value))
side_of = {}
for span, value in records('IndicPositionalCategory.txt',
                           'c9ad44d267c317ee0e1ec66cbd4d15033c2964f905d11fc8905915f9a5a9ae52'):
    if value in sides:
        side_of.update(dict.fromkeys(points(span), sides[value]))
unicode_data = {}
for code, _, category, ccc, _, mapping, *_ in records(
        'UnicodeData.txt', '0736451de439ae7baf1425136617da495e09ee5afbe6e394374db7009ea08950'):
    unicode_data[int(code, 16)] = category, int(ccc), mapping

script_of = {}
for span, script in records('Scripts.txt', '0071fd81b6aeae25f6e8bce8efec3066a6476a91b49bdb2f52dc76e817862a6a'):
    script_of.update(dict.fromkeys(points(span), script))
excluded = set()
for span, prop, *_ in records('DerivedNormalizationProps.txt',
                              '98ac7f67d985fe781e317f6182e885e94cabb0c314769e6dd73e48b226931ccd'):
    if prop == 'Full_Composition_Exclusion':
        excluded.update(points(span))

# The Universal Shaping Engine covers the scripts of universal.zig. Their text
# can hold characters of every script.
universal_scripts = (
    'Adlam Ahom Balinese Batak Bhaiksuki Buginese Buhid Chakma Cham Chorasmian Common Dogra Duployan '
    'Elymaic Grantha Gunjala_Gondi Hanifi_Rohingya Hanunoo Inherited Javanese Kaithi Kawi Kayah_Li '
    'Kharoshthi Lepcha Limbu Mahajani Makasar Mandaic Manichaean Marchen Masaram_Gondi Medefaidrin '
    'Meetei_Mayek Miao Mongolian Multani Nag_Mundari Nandinagari Newa Nko Nyiakeng_Puachue_Hmong '
    'Old_Sogdian Old_Uyghur Pahawh_Hmong Phags_Pa Psalter_Pahlavi Rejang Saurashtra Sharada Siddham '
    'Sinhala Sogdian Soyombo Sundanese Syloti_Nagri Tagalog Tagbanwa Tai_Le Tai_Viet Tangsa Tibetan '
    'Tifinagh Toto Vithkuqi Wancho Yezidi Zanabazar_Square').split()
universal_syllabic = dict(syllabic_of)
universal_side = {}
for span, value in records('IndicPositionalCategory.txt',
                           'c9ad44d267c317ee0e1ec66cbd4d15033c2964f905d11fc8905915f9a5a9ae52'):
    universal_side.update(dict.fromkeys(points(span), value))
for table, name, digest in (
        (universal_syllabic, 'IndicSyllabicCategory-Additional.txt',
         'b9472e3e72d5fba8cb3f2e0578e73012aaae786db25779de0f1a5a5ab69b84a6'),
        (universal_side, 'IndicPositionalCategory-Additional.txt',
         '2baa1c1efe5a5f108c304b1e27d0d97864c806764eb2b0a1bd91db80ae26b5b8')):
    for span, value in records(name, digest):
        table.update(dict.fromkeys(points(span), value))
universal_syllabic.update(dict.fromkeys(range(0x1ce2, 0x1ce9), 'Cantillation_Mark'))
universal_syllabic.update(dict.fromkeys((0xf18, 0xf19, 0xf3e, 0xf3f), 'Vowel_Dependent'))
universal_syllabic[0x1ced] = 'Tone_Mark'
universal_side.update(dict.fromkeys((0x11302, 0x11303, 0x114c1), 'Top'))
joined = set()
for code, _, kind, _ in records('ArabicShaping.txt',
                                '8ccde4ebd070500a68e8bcb9d5514522fb0bebe57b9ebad3ff925b8e1e669f83'):
    if kind in 'CDLR':
        joined.add(int(code, 16))
ignorable = set()
for span, prop, *_ in records('DerivedCoreProperties.txt',
                              '09c928886a178fcafd93c29e4bd59073a058e5a100b716d425cb563ab50f68c9'):
    if prop == 'Default_Ignorable_Code_Point':
        ignorable.update(points(span))

universal_categories = dict(
    Bindu='modifier', Brahmi_Joining_Number='number', Cantillation_Mark='modifier', Consonant='consonant',
    Consonant_Final='final', Consonant_Final_Modifier='ending', Consonant_Head_Letter='consonant',
    Consonant_Initial_Postfixed='medial', Consonant_Killer='nukta', Consonant_Medial='medial',
    Consonant_Placeholder='placeholder', Consonant_Preceding_Repha='repha', Consonant_Prefixed='repha',
    Consonant_Subjoined='subjoined', Consonant_Succeeding_Repha='final', Consonant_With_Stacker='stacked',
    Gemination_Mark='nukta', Hieroglyph_Mark_End='inert', Invisible_Stacker='stacker', Joiner='joiner', Non_Joiner='nonjoiner',
    Nukta='nukta', Number='consonant', Number_Joiner='number_joiner', Pure_Killer='vowel',
    Register_Shifter='modifier', Reordering_Killer='reordering_killer', Syllable_Modifier='ending',
    Symbol_Modifier='symbol', Tone_Letter='consonant', Tone_Mark='modifier', Virama='virama',
    Visarga='modifier', Vowel='vowel', Vowel_Dependent='vowel', Vowel_Independent='consonant')
# Where signs of these categories go, by the first word of their side.
universal_sides = dict(
    final=dict(Top='above', Bottom='below', Right='after'),
    ending=dict(Top='above', Bottom='below', Not_Applicable='after'),
    medial=dict(Top='above', Bottom='below', Right='after', Left='before', Top_And_Bottom_And_Left='before'),
    nukta=dict(Top='above', Bottom='below', Overstruck='below'),
    vowel=dict(Top='above', Bottom='below', Overstruck='below', Right='after', Left='before',
               Top_And_Left='before', Top_And_Left_And_Right='before'),
    modifier=dict(Top='above', Bottom='below', Overstruck='below', Right='after', Left='before'),
    symbol=dict(Top='above', Bottom='below'))


def universal_category(cp):
    general = unicode_data[cp][0] if cp in unicode_data else 'Cn'
    value = universal_syllabic.get(cp, 'Other')
    if value != 'Joiner' and cp in joined:
        return 'consonant'
    if cp in ignorable and general.startswith('M'):
        return 'joiner'
    if general == 'Lo' and value in ('Avagraha', 'Bindu', 'Consonant_Final', 'Consonant_Medial',
                                     'Consonant_Subjoined', 'Vowel', 'Vowel_Dependent'):
        return 'consonant'
    if cp in (0xdca, 0x1a60):
        return {0xdca: 'virama_modifier', 0x1a60: 'sakot'}[cp]
    # A space holds no signs, unless it can stand in for a letter.
    if general == 'Zs' and value != 'Consonant_Placeholder':
        return 'inert'
    category = universal_categories.get(value)
    if category is None:
        # Fillers of Hangul and shorthand controls look like letters to fonts.
        filler = cp in (0x115f, 0x1160, 0x3164, 0xffa0, *range(0x1bca0, 0x1bca4))
        return 'inert' if value == 'Other' and cp in ignorable and not filler else 'other'
    if category in universal_sides:
        side = universal_side.get(cp, 'Not_Applicable')
        found = universal_sides[category]
        category += '_' + (found.get(side) or found[side.partition('_')[0]])
    return category


# Fonts expect some marks in another order than Unicode's.
universal_classes = {10: 22, 11: 15, 12: 16, 13: 17, 14: 23, 15: 18, 16: 19, 17: 20, 18: 21, 19: 14, 20: 24,
                     21: 12, 22: 25, 23: 13, 24: 10, 25: 11, 27: 28, 28: 29, 29: 30, 30: 31, 31: 32, 32: 33,
                     33: 27, 84: 4, 91: 5, 103: 3, 130: 132, 132: 131}
# Unicode has four composites whose parts combine, but which never split. One is
# excluded from composition, but not here.
whole = (0x931, 0x9dc, 0x9dd, 0xb94)
splits, combines = {}, {}
for cp, (general, _, mapping) in unicode_data.items():
    pair = tuple(int(x, 16) for x in mapping.split()) if not mapping.startswith('<') else ()
    covered = 0x900 <= cp < 0xe00 or cp == 0x1026 or script_of.get(cp) in universal_scripts
    if len(pair) != 2 or not covered:
        continue
    if cp not in whole:
        splits[cp] = pair
    if (cp not in excluded or cp == 0x9df) and not unicode_data[pair[0]][0].startswith('M') and (
            unicode_data[pair[1]][0].startswith('M')):
        combines[cp] = pair
# Unicode doesn't split these Khmer signs, but fonts draw their first part apart.
splits.update({cp: (0x17c1, cp) for cp in (0x17be, 0x17bf, 0x17c0, 0x17c4, 0x17c5)})
# Little-endian Composite in syllable.zig.
(out / 'syllable_splits.bin').write_bytes(b''.join(
    (cp | pair[0] << 21 | pair[1] << 42 | (cp in splits) << 63 | (cp in combines) << 64).to_bytes(9, 'little')
    for cp, pair in sorted((splits | combines).items())))
combining = {pair[1] for pair in combines.values()}

# Little-endian Property in syllable.zig. Keep only the transitions.
table = bytearray()
universal = bytearray()
previous = None
before = None
for cp in range(0x110000):
    block = block_of.get(cp)
    category = 'other'
    if cp in exceptions:
        category = exceptions[cp]
    elif block or cp == 0x25cc:
        # Letters that no syllable rule names stay 'other'.
        category = syllabic.get(syllabic_of.get(cp), 'other')
        if category == 'modifier' and cp not in side_of:
            category = 'modifier_post'
        if category == 'matra' and block.startswith(('Khmer', 'Myanmar')):
            category = dict(left='vowel_before', top='vowel_above', bottom='vowel_below', right='vowel_after')[side_of[cp]]
    general, ccc, _ = unicode_data.get(cp, ('Cn', 0, ''))
    word = (general[0] in 'LM' or general in ('Cf', 'Cn', 'Co')) << 20
    if cp > 0x25ff and not block and cp not in exceptions:
        value = places.index('end') << 6 | word
    else:
        # HarfBuzz orders the Telugu length marks before other marks.
        ccc = {84: 4, 91: 5}.get(ccc, ccc)
        value = (categories.index(category) | places.index(place(cp, category, side_of.get(cp), block)) << 6 |
                 ccc << 10 | general.startswith('M') << 18 | (general == 'Mn') << 19 |
                 word | (cp in combining) << 21 |
                 (cp in splits) << 22)
    if value != previous:
        table.extend((cp | value << 21).to_bytes(6, 'little'))
    previous = value
    value = places.index('end') << 6
    if script_of.get(cp, 'Common') in universal_scripts:
        _, ccc, _ = unicode_data.get(cp, ('Cn', 0, ''))
        # Tsa-phru stays next to its letter, and two others go last.
        ccc = {0xf39: 127, 0xfc6: 254, 0x1a60: 254}.get(cp, universal_classes.get(ccc, ccc))
        value |= (categories.index(universal_category(cp)) | ccc << 10 | general.startswith('M') << 18 |
                  (general == 'Mn') << 19 | (cp in combining) << 21 | (cp in splits) << 22)
    if value != before:
        universal.extend((cp | value << 21).to_bytes(6, 'little'))
    before = value
(out / 'syllables.bin').write_bytes(table)
(out / 'universal.bin').write_bytes(universal)

# One syllable per alternative, in order of preference. The last ones match what
# no other rule does.
kinds = ['none', 'consonant', 'vowel', 'standalone', 'symbol', 'broken', 'other']
indic = {
    'c': 'consonant | ra',
    'n': '(nonjoiner? register)? (nukta nukta?)?',
    'z': 'joiner | nonjoiner',
    'reph': 'ra virama | repha',
    'sm': 'modifier | modifier_post',
    'cn': 'c joiner? n?',
    'matra_group': 'z* (matra | sm? matra_post) nukta? virama?',
    'tail': '(z? sm sm? nonjoiner?)? accent*',
    'halant': 'z? virama (joiner nukta?)?',
    'end': 'halant | virama nonjoiner | matra_group*',
    'rest': '(halant cn)* medial? end tail',
}
indic_syllables = [
    ('consonant', '(repha | stacked)? cn rest'),
    ('vowel', 'reph? vowel n? (joiner | rest)'),
    ('standalone', '((repha | stacked)? placeholder | reph? dotted_circle) n? rest'),
    ('symbol', 'symbol nukta? tail'),
    ('other', 'modifier_post'),
    ('broken', 'reph? n? rest'),
]
khmer = {
    'c': 'consonant | ra | vowel',
    'z': 'joiner | nonjoiner',
    'cn': 'c (z? robatic)?',
    'signs': '(z* upper_sign)*',
    'vowels': 'vowel_before? signs vowel_below? signs (z? vowel_above)? signs vowel_after?',
    'rest': 'robatic? (virama cn)* (virama | signs vowels signs (virama c)? final_sign*)',
}
khmer_syllables = [
    ('consonant', '(cn | placeholder | dotted_circle) rest'),
    ('broken', 'rest'),
]
burmese = {
    'c': 'consonant | ra',
    'z': 'joiner | nonjoiner',
    'kinzi': 'ra asat virama',
    'dot': 'nukta asat?',
    'medials': 'medial_ya? asat? medial_ra? ((medial_wa medial_ha? medial_la? | medial_ha medial_la? | medial_la) asat?)?',
    'vowels': '(vowel_before selector?)* vowel_above* vowel_below* accent* dot?',
    'after': 'vowel_after medial_ha? medial_la? asat* vowel_above* accent* dot?',
    'end': 'modifier | modifier_post | tone accent* nukta? asat?',
    'rest': '(virama (c | vowel) selector?)* (virama | asat* medials vowels after* end* z?)',
}
burmese_syllables = [
    ('consonant', '(kinzi | stacked)? (c | vowel | placeholder | dotted_circle) selector? rest'),
    ('other', 'z | modifier_post'),
    ('broken', 'kinzi? selector? rest'),
]

# Leaves out the clusters of Egyptian hieroglyphs.
universal = {
    'h': 'virama | virama_modifier | stacker | sakot',
    'start': '(repha | stacked)? (consonant | placeholder)',
    'nuktas': 'nukta_above* nukta_below*',
    'letters': 'nuktas ((h consonant | subjoined) nuktas)*',
    'medials': 'medial_before? medial_above? medial_below? medial_after?',
    'vowels': 'vowel_before* vowel_above* vowel_below* vowel_after* | virama',
    'modifiers': 'virama_modifier? modifier_before* modifier_above* modifier_below* modifier_after*',
    'middle': 'letters medials vowels modifiers (sakot consonant)*',
    'finals': 'final_above* final_below* final_after*',
    'endings': 'ending_above* ending_below* | ending_after?',
    'rest': 'middle finals endings',
    'joined_numbers': 'number_joiner (number number_joiner)*',
    'numbers': 'number_joiner number (number_joiner number)*',
    'symbols': 'symbol_above symbol_above* symbol_below* | symbol_below symbol_below*',
    'stacks': 'letters (stacker | reordering_killer)',
    'tail': 'rest | middle sakot | symbols | stacks',
}
# Numbers join without a new order.
universal_syllables = [
    ('consonant', 'start (stacks | middle sakot | rest) nonjoiner?'),
    ('other', 'number (joined_numbers | numbers?) nonjoiner?'),
    ('symbol', '(other | placeholder) tail? nonjoiner?'),
    ('other', 'ending_after'),
    ('broken', 'repha? (tail | joined_numbers | numbers) nonjoiner?'),
    ('other', 'inert'),
]


class Machine:
    """Builds a nondeterministic machine from a grammar, then the smallest deterministic one."""

    def __init__(self, grammar, syllables):
        named = set(re.findall(r'\w+', ' '.join([*grammar.values(), *(rule for _, rule in syllables)])))
        # Later categories count as other.
        self.width = 1 + max(categories.index(name) for name in named - grammar.keys())
        self.grammar = grammar
        self.syllables = [*syllables, ('other', ' | '.join(categories[:self.width]))]
        self.edges, self.empty = [], []

    def state(self):
        self.edges.append([])
        self.empty.append([])
        return len(self.edges) - 1

    def choice(self, tokens, start):
        end = self.state()
        while True:
            at = start
            while tokens and tokens[0] not in ('|', ')'):
                at = self.item(tokens, at)
            self.empty[at].append(end)
            if not tokens or tokens[0] == ')':
                return end
            tokens.pop(0)

    def item(self, tokens, start):
        token = tokens.pop(0)
        first = self.state()
        self.empty[start].append(first)
        if token == '(':
            last = self.choice(tokens, first)
            tokens.pop(0)
        elif token in self.grammar:
            last = self.choice(re.findall(r'\w+|\S', self.grammar[token]), first)
        else:
            last = self.state()
            self.edges[first].append((categories.index(token), last))
        if tokens and tokens[0] in ('?', '*'):
            if tokens.pop(0) == '*':
                self.empty[last].append(first)
            end = self.state()
            self.empty[first].append(end)
            self.empty[last].append(end)
            return end
        return last

    def closure(self, states):
        todo, seen = list(states), set(states)
        while todo:
            for other in self.empty[todo.pop()]:
                if other not in seen:
                    seen.add(other)
                    todo.append(other)
        return frozenset(seen)

    def compile(self):
        root = self.state()
        ends = []
        for _, rule in self.syllables:
            first = self.state()
            self.empty[root].append(first)
            ends.append(self.choice(re.findall(r'\w+|\S', rule), first))
        sets = [self.closure([root])]
        rows = []
        for current in sets:
            row = []
            for category in range(self.width):
                found = self.closure({to for state in current for c, to in self.edges[state] if c == category})
                if found and found not in sets:
                    sets.append(found)
                row.append(sets.index(found) if found else -1)
            rows.append(row)
        accepts = [next((kinds.index(self.syllables[i][0]) for i, end in enumerate(ends) if end in current), 0)
                   for current in sets]
        # Merge the states that no input can tell apart.
        group = accepts
        while True:
            keys = [(group[i], *(-1 if to < 0 else group[to] for to in row)) for i, row in enumerate(rows)]
            order = {key: i for i, key in enumerate(dict.fromkeys(keys))}
            merged = [order[key] for key in keys]
            if len(set(merged)) == len(set(group)):
                break
            group = merged
        states = sorted(set(merged))
        # State zero is a dead end, and the machine starts in state one.
        table = bytearray(self.width + 1)
        for state in states:
            i = merged.index(state)
            table.extend([accepts[i], *(0 if to < 0 else merged[to] + 1 for to in rows[i])])
        return table


for name, *rules in ('indic', indic, indic_syllables), ('khmer', khmer, khmer_syllables), (
        'burmese', burmese, burmese_syllables), ('universal', universal, universal_syllables):
    (out / f'syllables_{name}.bin').write_bytes(Machine(*rules).compile())
