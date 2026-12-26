# The HarfBuzz that the tests compare with. Versions disagree about some text,
# and nixpkgs is behind. One file includes the whole library, without its
# optional parts.
{ pkgs }:
pkgs.stdenv.mkDerivation rec {
  pname = "harfbuzz-reference";
  version = "15.2.0";
  src = pkgs.fetchurl {
    url = "https://github.com/harfbuzz/harfbuzz/releases/download/${version}/harfbuzz-${version}.tar.xz";
    sha256 = "e2ec49090744383cdbe7df808c1cedaafba06a97be8dc4211fe546ba585f12cb";
  };
  dontConfigure = true;
  buildPhase = ''
    $CXX -O2 -DNDEBUG -DHAVE_PTHREAD -std=c++17 -fno-exceptions -fno-rtti \
      -fno-threadsafe-statics -fPIC -c src/harfbuzz.cc -o harfbuzz.o
    $AR rcs libharfbuzz.a harfbuzz.o
  '';
  installPhase = ''
    install -D libharfbuzz.a $out/lib/libharfbuzz.a
    mkdir $out/lib/pkgconfig
    cat > $out/lib/pkgconfig/harfbuzz.pc <<EOF
    Name: harfbuzz
    Description: HarfBuzz for reference tests
    Version: ${version}
    Libs: -L$out/lib -lharfbuzz
    EOF
  '';
}
