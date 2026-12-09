#!/bin/sh
set -eu

root=$(CDPATH='' cd "$(dirname "$0")/../.." && pwd)
build="$root/.scratch/coverage-parser"
revision=10fe0054734eec83049514ea2e718b2a56acd0c9
case "$(uname -s)" in
	Darwin) extension=dylib; set -- -dynamiclib -Wl,-install_name,@rpath/tree-sitter-lua.dylib ;;
	Linux) extension=so; set -- -shared ;;
	*) printf '%s\n' "Unsupported operating system for the coverage parser" >&2; exit 1 ;;
esac

mkdir -p "$build"
stage=$(mktemp -d "$build/build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
trap 'exit 1' HUP INT TERM

curl --disable --fail --location --silent --show-error --max-time 60 \
	"https://codeload.github.com/tree-sitter-grammars/tree-sitter-lua/tar.gz/$revision" \
	--output "$stage/source.tar.gz"
tar -xzf "$stage/source.tar.gz" -C "$stage" --strip-components=1 "tree-sitter-lua-$revision/src"
"${CC:-cc}" "$@" -O2 -fPIC -I"$stage/src" "$stage/src/parser.c" "$stage/src/scanner.c" \
	-o "$stage/tree-sitter-lua.$extension"
mv -f "$stage/tree-sitter-lua.$extension" "$build/tree-sitter-lua.$extension"
printf '%s\n' "$build/tree-sitter-lua.$extension"
