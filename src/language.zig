//! OpenType names for languages. Fonts use them to choose, for example, Serbian
//! forms of Cyrillic letters or Traditional forms of Chinese characters.

const std = @import("std");
const testing = std.testing;

const Tag = @import("layout.zig").Tag;

/// The language system tags to look for in a font, best first.
pub const Language = struct {
    tags: [3]Tag,

    const none: Tag = @splat(0);
    pub const empty: Language = .{ .tags = @splat(none) };

    /// Take a language as in BCP 47 or a POSIX locale, such as "sr", "zh-Hant-HK"
    /// or "pt_BR.UTF-8". Unknown ones use the font's defaults.
    pub fn parse(name: []const u8) Language {
        var buffer: [64]u8 = undefined;
        var len: usize = 0;
        for (name[0..@min(name.len, buffer.len)]) |byte| {
            buffer[len] = switch (byte) {
                'a'...'z', '0'...'9', '-' => byte,
                'A'...'Z' => std.ascii.toLower(byte),
                '_' => '-',
                else => break,
            };
            len += 1;
        }
        return find(buffer[0..len]);
    }

    pub fn slice(self: *const Language) []const Tag {
        for (self.tags, 0..) |tag, i| if (tag[0] == 0) return self.tags[0..i];
        return &self.tags;
    }
};

fn of(comptime tags: []const *const Tag) Language {
    var result: Language = .empty;
    for (tags, 0..) |tag, i| result.tags[i] = tag.*;
    return result;
}

fn find(name: []const u8) Language {
    var parts = std.mem.splitScalar(u8, name, '-');
    const code = parts.first();
    if (has(parts, "fonipa")) return of(&.{"IPPH"});
    if (has(parts, "fonnapa")) return of(&.{"APPH"});
    if (has(parts, "polyton")) return of(&.{"PGR "});
    const cantonese = std.mem.eql(u8, code, "yue");
    if (cantonese or std.mem.eql(u8, code, "zh") or std.mem.eql(u8, code, "cmn")) {
        if (has(parts, "hans")) return of(&.{"ZHS "});
        if (has(parts, "hk")) return of(&.{"ZHH "});
        if (has(parts, "mo")) return of(&.{ "ZHTM", "ZHH " });
        if (has(parts, "hant") or has(parts, "tw")) return of(&.{"ZHT "});
        return if (cantonese) of(&.{"ZHH "}) else of(&.{"ZHS "});
    }
    if (std.mem.eql(u8, code, "ro") and has(parts, "md")) return of(&.{ "MOL ", "ROM " });
    if (code.len != 2 and code.len != 3) return .empty;
    var result: Language = .empty;
    var count: usize = 0;
    var rest: []const u8 = rows;
    while (rest.len != 0) : (rest = rest[7..]) {
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, rest[0..3], " "), code)) continue;
        result.tags[count] = rest[3..7].*;
        count += 1;
    }
    // Most three-letter codes are their own tag.
    if (count == 0 and code.len == 3) {
        for (result.tags[0][0..3], code) |*letter, byte| letter.* = std.ascii.toUpper(byte);
        result.tags[0][3] = ' ';
    }
    return result;
}

fn has(parts: std.mem.SplitIterator(u8, .scalar), wanted: []const u8) bool {
    var rest = parts;
    while (rest.next()) |part| if (std.mem.eql(u8, part, wanted)) return true;
    return false;
}

// Codes of three characters, then a tag of four. All two-letter codes, and the
// three-letter ones that some font names by another tag.
const rows =
    "aa AFR ab ABK af AFK ak AKA am AMH an ARG ar ARA as ASM av AVR ay AYM az AZE ba BSH be " ++
    "BEL bg BGR bi BIS " ++
    "bi CPP bm BMB bn BEN bo TIB br BRE bs BOS ca CAT ce CHE ch CHA co COS cr CRE crhCRT cs " ++
    "CSY cu CSL cv CHU " ++
    "cy WEL da DAN de DEU dv DIV dv DHV dz DZN ee EWE el ELL en ENG eo NTO es ESP et ETI eu " ++
    "EUQ fa FAR ff FUL " ++
    "fi FIN fj FJI fo FOS fr FRA fy FRI ga IRI ga IRT gaaGAD gd GAE gl GAL gn GUA gu GUJ " ++
    "gukGMZ gv MNX ha HAU " ++
    "he IWR hi HIN ho HMO ho CPP hr HRV ht HAI ht CPP hu HUN hy HYE0hy HYE hz HER ia INA id " ++
    "IND id MLY ie ILE " ++
    "ig IBO ii YIM ik IPK in IND in MLY io IDO is ISL it ITA iu INU iu INUKiw IWR ja JAN ji " ++
    "JII jv JAV jw JAV " ++
    "ka KAT kg KON0khaKSI ki KIK kj KUA kk KAZ kl GRN km KHM kn KAN ko KOR ko KOH koiKOP " ++
    "koiKOM kpvKOZ kpvKOM " ++
    "kr KNR ks KSH kshKSH0ku KUR kv KOM kw COR ky KIR la LAT ladJUD lb LTZ lg LUG li LIM ln " ++
    "LIN lo LAO lt LTH " ++
    "lu LUB lv LVI lzhZHT mg MLG mh MAH mi MRI mk MKD ml MAL ml MLR mn MNG mncMCH mnwMON " ++
    "mnwMONTmo MOL mo ROM " ++
    "mr MAR ms MLY mt MTS my BRM na NAU nb NOR nd NDB ne NEP ng NDG nl NLD nn NYN no NOR nr " ++
    "NDB nv NAV nv ATH " ++
    "ny CHI oc OCI oj OJB om ORO or ORI os OSS pa PAN pi PAL pl PLK ps PAS pt PTG qu QUZ rm " ++
    "RMS rn RUN ro ROM " ++
    "ru RUS rueRSY rw RUA sa SAN sahYAK sc SRD sd SND se NSM sg SGO sgwCHG sh BOS sh HRV sh " ++
    "SRB si SNH sjdKSM " ++
    "sjoSIB sk SKY sl SLV sm SMO smaSSM smjLSM smnISM smsSKS sn SNA0so SML sq SQI sr SRB ss " ++
    "SWZ st SOT su SUN " ++
    "sv SVE sw SWK ta TAM te TEL tg TAJ th THA ti TGY tk TKM tl TGL tn TNA to TGN tr TRK ts " ++
    "TSG tt TAT tw TWI " ++
    "tw AKA ty THT ug UYG uk UKR ur URD uz UZB ve VEN vi VIT vlsFLE vo VOL wa WLN wo WLF " ++
    "xalKLM xalTOD xh XHS " ++
    "xwoTOD yi JII yo YBA za ZHA zh ZHS zu ZUL ";

test "languages by BCP 47 name or locale, best tag first" {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "sr", "SRB " },         .{ "pt_BR.UTF-8", "PTG " }, .{ "TR", "TRK " },
        .{ "zh", "ZHS " },         .{ "zh-Hant-HK", "ZHH " },  .{ "zh_TW", "ZHT " },
        .{ "zh-Hans-HK", "ZHS " }, .{ "zh-MO", "ZHTMZHH " },   .{ "yue", "ZHH " },
        .{ "crh", "CRT " },        .{ "gag", "GAG " },         .{ "sh", "BOS HRV SRB " },
        .{ "ro-MD", "MOL ROM " },  .{ "en-fonipa", "IPPH" },   .{ "xx", "" },
        .{ "C", "" },              .{ "", "" },                .{ "hy", "HYE0HYE " },
    }) |case| {
        const name, const want = case;
        const language: Language = .parse(name);
        try testing.expectEqualStrings(want, @ptrCast(language.slice()));
    }
}
