# font: OpenType fonts in Zig: parsing, shaping, and glyph outlines, with no C. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests, with the comparison to HarfBuzz and the fonts of the dev shell; args pass to the runner")]
[group("test")]
test *ARGS:
    zig build test --summary all {{ ARGS }}

[doc("Run the benchmarks through testingx's Go benchmark engine (fast); args pass through: just bench --benchtime=250ms --filter=Shaper")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), baskingspot-lint, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src build.zig
    nix fmt
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test bench-smoke lint
