#!/bin/bash
# Regenerate the source files that some MiBench packages' own build steps create (configure,
# makefile rules, small generator programs), for a static riscv64 musl target.
#
# The non-spec workspace builds MiBench without those build steps, one compiler call per
# source (config/mibench.toml), so the files they would create are committed in this branch.
# This script recreates them, to check that the committed ones are still right (for example
# after a musl update) or to replace them. It changes only those files.
#
# Usage, from the repository root:
#   CC="<riscv64 C compiler command>" RUN="<command that runs a riscv64 program>" \
#       ./generate-riscv64.sh [package ...]
#
#   CC         compiles and links a static riscv64 musl program; may be several words. Use a
#              vanilla toolchain, e.g. "nscc van-stock" in the non-spec workspace: configure
#              runs the test programs it compiles, and non-spec (pb) programs cannot run on
#              the host. The files describe riscv64 and musl, not the compiler, so they serve
#              every toolchain with the same musl.
#   RUN        runs a riscv64 program in the current directory, e.g. "sim --fast" (gem5) or
#              "qemu-riscv64"; ghostscript's genarch must run on the target to describe it
#   HOSTCC     host C compiler, for build-time tools that run on the host (default: cc)
#   CONFIG_SUB a config.sub that knows riscv64, for sphinx (default: /usr/share/misc/config.sub)
#
# Packages: mad tiff ghostscript ispell rsynth sphinx (default: all). Each is copied to a
# temporary directory and built there as its own build system would; then every .c and .h
# file that is new or different in the copy is copied back into the tree, and listed.
set -euo pipefail

: "${CC:?set CC to the riscv64 compiler command}"
: "${RUN:?set RUN to the command that runs a riscv64 program}"
HOSTCC=${HOSTCC:-cc}
CONFIG_SUB=${CONFIG_SUB:-/usr/share/misc/config.sub}
ROOT=$(pwd)
[ -d "$ROOT/consumer" ] && [ -d "$ROOT/office" ] || { echo "run from the MiBench repository root" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The compiler as one program, for build systems that want a single path (tiff's configure).
# -std=gnu89 and -fcommon as config/mibench.toml compiles every source.
mkdir "$WORK/bin"
printf '#!/bin/sh\nexec %s -std=gnu89 -fcommon "$@"\n' "$CC" > "$WORK/bin/gcc"
chmod +x "$WORK/bin/gcc"
for name in cc clang; do ln -s gcc "$WORK/bin/$name"; done
W=$WORK/bin/gcc
HOSTPATH=$PATH

# configure runs the programs it compiles (here through the kernel's binfmt_misc and
# qemu-riscv64). When one cannot run, old autoconf silently takes built-in defaults instead
# (libmad: sizeof(long) 4, not 8), so stop unless a program from CC runs and is riscv64.
printf '#include <stdio.h>\nint main(void) { printf("%%d\\n", (int)sizeof(long)); return 0; }\n' > "$WORK/probe.c"
if ! "$W" -o "$WORK/probe" "$WORK/probe.c" \
        || [ "$(od -An -tx1 -j18 -N1 "$WORK/probe" | tr -d ' ')" != f3 ] \
        || [ "$("$WORK/probe" 2>/dev/null)" != 8 ]; then  # ELF machine 0xf3 is RISC-V
    echo "a program built with CC ($CC) is not a riscv64 program that runs here, so configure would guess;" \
         "use a vanilla riscv64 toolchain and a host that runs riscv64 programs (qemu-user binfmt)" >&2
    exit 1
fi
export PATH="$WORK/bin:$PATH" CC="$W" CPP="$W -E -Qunused-arguments"
# Old autoconf: take "$CC -E" as the preprocessor even when it warns, and believe that a
# cross-compiled C library has the ANSI headers (musl does).
export ac_cv_prog_CPP="$W -E -Qunused-arguments" ac_cv_header_stdc=yes
# CC on the make command line, so a Makefile's own CC does not win; never rerun autotools.
MAKEVARS=(CC="$W" LD="$W" ACLOCAL=: AUTOCONF=: AUTOMAKE=: AUTOHEADER=:)

host() { env PATH="$HOSTPATH" "$@"; }  # a host tool, without the riscv64 compiler on PATH

fail() {  # package name: stop, keeping the temporary directory and the package's log
    echo "$1: generation failed; see $WORK/$1.log" >&2
    trap - EXIT
    exit 1
}

copy_back() {  # package directory: copy new and changed .c/.h files from its build copy
    local package=$1 file
    (cd "$WORK/$package" && find . \( -type f -o -type l \) \( -name '*.c' -o -name '*.h' \) \
        ! -name 'conftest*' | sort) | while read -r file; do
        file=${file#./}
        if [ ! -e "$ROOT/$package/$file" ] || ! cmp -s "$WORK/$package/$file" "$ROOT/$package/$file"; then
            mkdir -p "$(dirname "$ROOT/$package/$file")"
            cp -L "$WORK/$package/$file" "$ROOT/$package/$file"
            echo "  $package/$file"
        fi
    done
}

prepare() {  # package directory: a fresh copy to build in, without shipped objects
    mkdir -p "$(dirname "$WORK/$1")"
    cp -r "$ROOT/$1" "$WORK/$1"
    find "$WORK/$1" \( -name '*.o' -o -name '*.a' -o -name '*.lo' -o -name '*.la' \) -type f -delete
    echo "$1:"
}

mad() {  # configure writes three config.h; libmad's make assembles mad.h
    local p=consumer/mad/mad-0.14.2b
    prepare $p
    # ac_cv_prog_gcc=no: libmad's configure adds GCC-only optimisation flags when it sees GCC.
    (cd "$WORK/$p" && ac_cv_prog_gcc=no ./configure && make -C libmad "${MAKEVARS[@]}" mad.h) > "$WORK/mad.log" 2>&1 || fail mad
    copy_back $p
}

tiff() {  # configure writes port.h; two host programs write version.h and tif_fax3sm.c
    local p=consumer/tiff-v3.5.4
    prepare $p
    (cd "$WORK/$p" && CCOMPILER=$W ./configure --noninteractive \
        && cd libtiff && host "$HOSTCC" -o mkversion mkversion.c && host "$HOSTCC" -o mkg3states mkg3states.c \
        && make "${MAKEVARS[@]}" version.h tif_fax3sm.c) > "$WORK/tiff.log" 2>&1 || fail tiff
    # port.h's header comment records when and with which compiler path it was made; drop those
    # two lines, so regenerating gives the same file.
    sed -i -e '/^ \* DATE:/d' -e '/^ \* CCOMPILER:/d' "$WORK/$p/libtiff/port.h"
    copy_back $p
}

ghostscript() {  # genarch writes arch.h on the target; the makefile writes the configuration
    # headers, and copies sources into src/ to compile them (gconf.c to gconfig.c, jpeg-6a and
    # zlib sources and headers), deleting the copies after.
    local p=office/ghostscript/src
    prepare $p
    # The makefile builds its host tools with the target compiler (CCAUX=$(CC)); build them for
    # the host first. Then run it with no compiling or linking (CC=: LD=:), so only its copy and
    # generation steps take effect, RM_=: so the copies stay, and -o arch.h so it keeps ours.
    (cd "$WORK/$p" \
        && for tool in echogs genconf; do host "$HOSTCC" -std=gnu89 -o $tool $tool.c; done \
        && "$W" -o genarch.riscv64 genarch.c && $RUN ./genarch.riscv64 arch.h \
        && rm genarch.riscv64 \
        && make -o arch.h CC=: LD=: RM_=: ACLOCAL=: AUTOCONF=: AUTOMAKE=: AUTOHEADER=: gs) \
        > "$WORK/ghostscript.log" 2>&1 || fail ghostscript
    copy_back $p
}

ispell() {  # the makefile writes config.h (from local.h and config.X) and msgs.h
    local p=office/ispell
    prepare $p
    (cd "$WORK/$p" && make "${MAKEVARS[@]}" config.h msgs.h) > "$WORK/ispell.log" 2>&1 || fail ispell
    copy_back $p
}

rsynth() {  # configure writes config.h and links the audio code to hplay.c
    local p=office/rsynth
    prepare $p
    # Its config.sub (1.1) knows neither riscv64 nor x86_64; configure only runs it on --host,
    # which is canonical already, so one that echoes its argument is enough.
    printf '#!/bin/sh\necho "$1"\n' > "$WORK/$p/config.sub"
    # linuxplay.c includes <sys/soundcard.h>, which musl forwards to the kernel's; define the two
    # requests it uses, with musl's _IO and _IOWR, instead of using the host's kernel headers.
    mkdir -p "$WORK/$p/.kernel-headers/linux"
    printf "#include <sys/ioctl.h>\n#define SNDCTL_DSP_SYNC _IO('P', 1)\n#define SNDCTL_DSP_SPEED _IOWR('P', 2, int)\n" \
        > "$WORK/$p/.kernel-headers/linux/soundcard.h"
    (cd "$WORK/$p" && CPPFLAGS="-idirafter $WORK/$p/.kernel-headers" \
        ./configure --host=riscv64-unknown-linux-musl --without-x) > "$WORK/rsynth.log" 2>&1 || fail rsynth
    copy_back $p
}

sphinx() {  # configure writes config.h and include/ad.h
    local p=office/sphinx c
    prepare $p
    for c in $(find "$WORK/$p" -name config.sub); do cp "$CONFIG_SUB" "$c"; done
    (cd "$WORK/$p" && ./configure --build="$(host "$HOSTCC" -dumpmachine)" \
        --host=riscv64-unknown-linux-musl) > "$WORK/sphinx.log" 2>&1 || fail sphinx
    copy_back $p
}

for package in "${@:-mad tiff ghostscript ispell rsynth sphinx}"; do
    for name in $package; do
        case $name in
            mad|tiff|ghostscript|ispell|rsynth|sphinx) $name ;;
            *) echo "unknown package $name" >&2; exit 1 ;;
        esac
    done
done
