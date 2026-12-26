# The fonts that the tests shape, as Debian 13 packages them. Tests check glyph
# IDs and patch some tables, so another release of a font would fail them. The
# snapshot archive keeps every version. Debian has no variable font with metrics
# that vary and no Znamenny notation, so those come from resvg's tests.
{ pkgs }:
let
  package =
    path: sha256:
    pkgs.fetchurl {
      name = "${builtins.replaceStrings [ "+" ] [ "-" ] (baseNameOf path)}.deb";
      url = "https://snapshot.debian.org/archive/debian/20261215T000000Z/pool/main/f/${path}_all.deb";
      inherit sha256;
    };
  resvg =
    name: sha256:
    pkgs.fetchurl {
      url = "https://raw.githubusercontent.com/linebender/resvg/v0.51.0/crates/resvg/tests/fonts/${name}";
      inherit sha256;
    };
in
pkgs.runCommand "test-fonts" { nativeBuildInputs = [ pkgs.dpkg ]; } ''
  for package in ${
    toString [
      (package "fonts-dejavu/fonts-dejavu-core_2.37-8" "86635b3d25b3655fc11cb3ecc3af59f0bf19643b02b94f2de48bd10253cdba12")
      (package "fonts-dejavu/fonts-dejavu-mono_2.37-8" "3003e98a5debfdeadc7040a7f715fe9fe6fb67f68deacf6049b54e30f07fc014")
      (package "fonts-freefont/fonts-freefont-ttf_20211204+svn4273-2" "50a67936694189a3609080f81afc14d49642dab37c1999328383fc7797174fdf")
      (package "fonts-jetbrains-mono/fonts-jetbrains-mono_2.304+ds-5" "a3b42e1de29a93d8e78ae14ea6898a4534af5838ce946234ec3d8c7ab8ac271d")
      (package "fonts-noto/fonts-noto-core_20201225-2" "97978d09b68445fcf85342b106cd2e812d7813e3d5626f9884a5f344c3a55973")
      (package "fonts-noto/fonts-noto-mono_20201225-2" "7636f002caeb4a4082f69e2d9b8eb89da6c50b9c67f55db84e68638049b06006")
      (package "fonts-noto-color-emoji/fonts-noto-color-emoji_2.051-0+deb13u1" "03141cd51c0e9ff8ad858fcf2d8234f8a00ae4d7a0872df43a71519359c54e8c")
    ]
  }; do
    dpkg-deb -x $package unpacked
  done
  mv unpacked/usr/share/fonts/truetype $out
  install -Dm644 ${resvg "RobotoFlex.subset.ttf" "724582eca27d1159d06bf62f5f9cb10322e6c2229db28850c42be79a4d8f496e"} \
    $out/roboto-flex/RobotoFlex.subset.ttf
  install -Dm644 ${resvg "NotoZnamennyMusicalNotation-Regular.ttf" "e19a2fe098969583ab92e7bdfa3968b883fa130ca1182a2bbba68772f70b2d91"} \
    $out/znamenny/NotoZnamennyMusicalNotation-Regular.ttf
''
