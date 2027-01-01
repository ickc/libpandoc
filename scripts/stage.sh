#!/usr/bin/env bash
# Stage the built library into a self-contained prefix:
#
#   $1/include/libpandoc.h
#   $1/lib/libpandoc.so.1          (libpandoc.1.dylib on macOS; bin/pandoc.dll
#                                   and lib/pandoc.lib, its import library,
#                                   with lib/pandoc.def on Windows)
#   $1/lib/libpandoc.so            (.dylib: a link to it, for the compiler)
#   $1/lib/libpandoc/              (Linux, macOS: the Haskell shared libraries
#                                   libpandoc needs; its RPATH points here)
#   $1/share/libpandoc/api-version.json  (written by the smoke test)
#   $1/share/libpandoc/examples/smoke.c
#   $1/lib/pkgconfig/libpandoc.pc  (Linux, macOS; relative to itself)
#   $1/COPYING.md                  (libpandoc's licence, the GPL; and
#   $1/THIRD-PARTY-NOTICES          what it is built from, written next by
#                                   build.sh: scripts/notices.py)
#
# On Linux, the Haskell packages are linked into libpandoc.so itself
# (scripts/merge-link.sh), except GHC's non-reinstallable libraries (base,
# ghc-internal, template-haskell, ..., ~11), which come only non-PIC and stay
# shared. On macOS all of them are linked in, GHC's own included, leaving
# only GHC's libffi. Either way the shared ones are copied next to it with
# relative RPATHs. On Windows the DLL is standalone.
#
# The number in the library's name (its soname, its install name) is the C
# interface's MAJOR: a program linked with it finds only a library whose
# interface it knows.
set -euo pipefail

out=$1
mkdir -p "$out/include" "$out/lib" "$out/share/libpandoc/examples"
out=$(cd "$out" && pwd)
cp include/libpandoc.h "$out/include/"
cp COPYING.md "$out/"
cp test/smoke.c "$out/share/libpandoc/examples/"

# pkg-config, relocatable (${pcfiledir}): `pkg-config --cflags --libs libpandoc`
if [[ "$(uname -s)" == Linux || "$(uname -s)" == Darwin ]]; then
	mkdir -p "$out/lib/pkgconfig"
	# the C interface's version (pkg-config --atleast-version=1.14), not the
	# cabal package's; pandoc's is in the description
	version=$(awk '/#define LIBPANDOC_ABI_VERSION_MAJOR/ {M=$3} /#define LIBPANDOC_ABI_VERSION_MINOR/ {m=$3} END {print M "." m}' include/libpandoc.h)
	major=${version%%.*}
	cat >"$out/lib/pkgconfig/libpandoc.pc" <<-EOF
	prefix=\${pcfiledir}/../..
	libdir=\${prefix}/lib
	includedir=\${prefix}/include

	Name: libpandoc
	Description: pandoc ${PANDOC_VERSION:-} as a C library
	Version: ${version}
	Libs: -L\${libdir} -lpandoc
	Cflags: -I\${includedir}
	EOF
fi

case "$(uname -s)" in
Linux)
	lib=$(find dist-newstyle -name 'libpandoc.so.*.*.*' -path '*/f/pandoc/*' | head -1)
	so=libpandoc.so.$major
	rm -f "$out"/lib/libpandoc.so*
	cp "$lib" "$out/lib/$so"
	ln -s "$so" "$out/lib/libpandoc.so"
	# Release builds carry no symbol table beyond the exports (as distribution
	# packages): 248 -> 178 MB. Before patchelf, which strip may undo.
	strip --strip-unneeded "$out/lib/$so"
	patchelf --set-soname "$so" "$out/lib/$so"
	rm -rf "$out/lib/libpandoc"
	mkdir -p "$out/lib/libpandoc"
	# every Haskell library it loads (and GHC's libffi), resolved by the loader
	ldd "$out/lib/$so" | awk '/=> \// {print $3}' |
		grep -E '/(libHS[^/]*|libffi[^/]*)$' | while read -r dep; do
		cp -L "$dep" "$out/lib/libpandoc/"
		chmod u+w "$out/lib/libpandoc/$(basename "$dep")"
		strip --strip-unneeded "$out/lib/libpandoc/$(basename "$dep")"
	done
	# RUNPATH isn't transitive: each library needs its own path to its
	# siblings and to lib/ (gmp, zlib: from conda, or the system)
	for dep in "$out"/lib/libpandoc/*.so*; do
		patchelf --set-rpath '$ORIGIN:$ORIGIN/..' "$dep"
	done
	patchelf --set-rpath '$ORIGIN/libpandoc:$ORIGIN' "$out/lib/$so"
	# the header's functions and nothing else (scripts/merge-link.sh)
	diff <(awk '/^EXPORTS/ {e = 1; next} e && NF {print $1}' libpandoc.def | sort) \
		<(nm -D --defined-only "$out/lib/$so" | awk '{print $NF}' | sort) >&2 || {
		echo "stage: $so exports other than libpandoc.def's" >&2
		exit 1
	}
	n=$(find "$out/lib/libpandoc" -name 'libHS*' | wc -l)
	echo "stage: $so needs $n Haskell shared libraries"
	if ((n > 20)); then
		echo "stage: expected the packages linked in (scripts/merge-link.sh)" >&2
		exit 1
	fi
	;;
Darwin)
	lib=$(find dist-newstyle -name 'libpandoc.dylib' -path '*/f/pandoc/*' | head -1)
	dylib=libpandoc.$major.dylib
	rm -f "$out"/lib/libpandoc*.dylib
	cp "$lib" "$out/lib/$dylib"
	ln -s "$dylib" "$out/lib/libpandoc.dylib"
	# no local symbols, as on Linux (re-signed below)
	strip -x "$out/lib/$dylib"
	install_name_tool -id "@rpath/$dylib" "$out/lib/$dylib"
	rm -rf "$out/lib/libpandoc"
	mkdir -p "$out/lib/libpandoc"
	shopt -s nullglob # it may need none
	# Every Haskell dylib that could be referenced, by name: GHC's boot
	# libraries use @loader_path-relative rpaths, which stop resolving once
	# copied, so references are looked up here instead. (macOS bash is 3.2:
	# no associative arrays.)
	index=$(mktemp)
	find "$(ghc --print-libdir)" "$(cabal path --store-dir)" dist-newstyle \
		-name 'lib*.dylib' >"$index" 2>/dev/null || true
	# Copy what libpandoc references, transitively (Haskell libraries, GHC's
	# libffi, and gmp), and point every reference at @rpath.
	todo=("$out/lib/$dylib")
	while ((${#todo[@]})); do
		f=${todo[0]}
		todo=("${todo[@]:1}")
		for dep in $(otool -L "$f" | tail -n +2 | awk '{print $1}' | grep -E 'libHS|libffi|libgmp' || true); do
			base=$(basename "$dep")
			# the system's own (e.g. /usr/lib/libffi.dylib, in the dyld cache)
			if [[ $dep == /usr/lib/* || $dep == /System/* ]]; then continue; fi
			if [[ $base == "$(basename "$f")" ]]; then continue; fi
			if [[ ! -e $out/lib/libpandoc/$base ]]; then
				if [[ $dep == /* ]]; then
					src=$dep
				else
					src=$(grep "/$base\$" "$index" | head -1 || true)
				fi
				if [[ -z $src || ! -e $src ]]; then
					echo "cannot find $dep, needed by $f" >&2
					exit 1
				fi
				cp -L "$src" "$out/lib/libpandoc/$base"
				chmod u+w "$out/lib/libpandoc/$base"
				install_name_tool -id "@rpath/$base" "$out/lib/libpandoc/$base" 2>/dev/null
				todo+=("$out/lib/libpandoc/$base")
			fi
			install_name_tool -change "$dep" "@rpath/$base" "$f" 2>/dev/null
		done
	done
	rm -f "$index"
	for f in "$out/lib/$dylib" "$out"/lib/libpandoc/*.dylib; do
		for r in $(otool -l "$f" | awk '/LC_RPATH/{getline; getline; print $2}'); do
			install_name_tool -delete_rpath "$r" "$f" 2>/dev/null
		done
	done
	install_name_tool -add_rpath @loader_path/libpandoc "$out/lib/$dylib" 2>/dev/null
	for f in "$out"/lib/libpandoc/*.dylib; do
		install_name_tool -add_rpath @loader_path "$f" 2>/dev/null
	done
	# modified binaries need re-signing on Apple Silicon
	codesign --force -s - "$out/lib/$dylib" "$out"/lib/libpandoc/*.dylib
	n=$(find "$out/lib/libpandoc" -name 'libHS*' | wc -l | tr -d ' ')
	echo "stage: $dylib needs $n Haskell shared libraries"
	if ((n > 0)); then
		echo "stage: expected the packages linked in (scripts/merge-link.sh)" >&2
		exit 1
	fi
	;;
MINGW* | MSYS* | CYGWIN*)
	mkdir -p "$out/bin"
	dll=$(find dist-newstyle -name 'pandoc.dll' -path '*/f/pandoc/*' | head -1)
	cp "$dll" "$out/bin/pandoc.dll"
	# the import library, for MSVC's linker and others, by GHC's own LLVM; and
	# the export list it is made from
	cp libpandoc.def "$out/lib/pandoc.def"
	"$(cygpath "$(ghc --print-libdir)")/../mingw/bin/llvm-dlltool" -m i386:x86-64 \
		-D pandoc.dll -d libpandoc.def -l "$out/lib/pandoc.lib"
	;;
esac
