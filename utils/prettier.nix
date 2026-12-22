{ fetchurl, makeWrapper, nodejs_24, runCommand }:

# The TypeScript generator records the formatter in its output provenance.
# Upgrade it deliberately with the npm pin, independently of Nixpkgs updates.
let
  version = "3.9.10";
  package = fetchurl {
    url = "https://registry.npmjs.org/prettier/-/prettier-${version}.tgz";
    hash = "sha512-skGHTH1Yb9QvaTC4hWnRTzEYtCpApF0UMBPz+t/0ZPzP8ihefo/btKd+QA7pUE0fEwA1SbS/NmhyEcstdXOIdA==";
  };
in
runCommand "prettier-${version}" {
  inherit version;
  nativeBuildInputs = [ makeWrapper ];
} ''
  mkdir -p "$out/lib/prettier"
  tar -xzf ${package} --strip-components=1 -C "$out/lib/prettier"
  makeWrapper ${nodejs_24}/bin/node "$out/bin/prettier" \
    --add-flags "$out/lib/prettier/bin/prettier.cjs"
''
