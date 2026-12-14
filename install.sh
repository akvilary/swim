#!/bin/bash
set -eo pipefail

REPO="akvilary/swim"
LATEST_URL="https://api.github.com/repos/$REPO/releases/latest"

# Symbols Nerd Font, Mono variant — the icon glyphs behind the file
# explorer's Nerd Font tier. Pinned release + sha256: the pin makes every
# install reproducible, and the checksum catches a download that was
# corrupted or replaced. The font is user-scoped and no
# terminal configuration is touched — terminals that lack the glyphs
# in their main font pick this one up through their own fallback
# (fontconfig on Linux, CoreText on macOS; kitty prefers it
# automatically). A missing font never blocks the editor (fail-open:
# icons fall back through SWIM_ICONS).
FONT_VERSION="v3.5.1"
FONT_SHA256="01172f37db8543edb102e5cb5c64101c9f4686630804d49b419aa07b23a69996"
FONT_TARBALL="NerdFontsSymbolsOnly.tar.xz"
FONT_URL="https://github.com/ryanoasis/nerd-fonts/releases/download/${FONT_VERSION}/${FONT_TARBALL}"
FONT_FILE="SymbolsNerdFontMono-Regular.ttf"

NO_FONT=0
VERSION=""
# --local DIR is build.sh's door: the binary is built already, so only
# the placement is asked for — no download, no checksum, no font.
LOCAL=""
while [ $# -gt 0 ]; do
    case "$1" in
        --no-font) NO_FONT=1 ;;
        --local)
            if [ $# -lt 2 ]; then
                echo "Error: --local needs the directory that holds the binary" >&2
                exit 1
            fi
            LOCAL="$2"
            shift
            ;;
        *) VERSION="$1" ;;
    esac
    shift
done

# Fail-open by construction: every failure path warns and returns 0 —
# the font is an enhancement, and `set -e` above must not turn a
# network hiccup into a failed editor install.
install_font() {
    local dest
    case "$(uname -s)" in
        Darwin) dest="$HOME/Library/Fonts" ;;
        *) dest="$HOME/.local/share/fonts" ;;
    esac
    local marker="$dest/.swim-symbols-nerd-font-$FONT_VERSION"
    if [ -e "$marker" ]; then
        echo "Symbols Nerd Font Mono $FONT_VERSION already present"
        return 0
    fi
    echo "Installing Symbols Nerd Font Mono $FONT_VERSION (explorer icons; --no-font skips this)..."
    local tmp
    tmp=$(mktemp -d)
    if ! curl -fSL "$FONT_URL" -o "$tmp/$FONT_TARBALL"; then
        echo "Warning: font download failed (offline?) — swim works, icons fall back" >&2
        return 0
    fi
    local got
    if command -v sha256sum >/dev/null 2>&1; then
        got=$(sha256sum "$tmp/$FONT_TARBALL" | awk '{print $1}')
    else
        got=$(shasum -a 256 "$tmp/$FONT_TARBALL" | awk '{print $1}')
    fi
    if [ "$got" != "$FONT_SHA256" ]; then
        echo "Warning: font checksum mismatch — skipping the font, swim works without it" >&2
        return 0
    fi
    if ! tar xJf "$tmp/$FONT_TARBALL" -C "$tmp"; then
        echo "Warning: font archive did not unpack — skipping the font" >&2
        return 0
    fi
    mkdir -p "$dest"
    if ! cp "$tmp/$FONT_FILE" "$dest/"; then
        echo "Warning: could not copy the font into $dest — skipping" >&2
        return 0
    fi
    touch "$marker"
    if command -v fc-cache >/dev/null 2>&1; then
        fc-cache -f "$dest" >/dev/null 2>&1 || true
    fi
    rm -rf "$tmp"
    echo "Symbols Nerd Font Mono installed to $dest"
}

# --- the files: downloaded and verified, or built already --------------------

OS="$(uname -s)"
ARCH="$(uname -m)"

# Everything is downloaded into a directory of this run and verified
# before anything of it is installed: a fixed name under /tmp is
# everybody's to plant, and an archive nobody checked is whatever the
# network made of it.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ -n "$LOCAL" ]; then
    if [ ! -f "$LOCAL/swim" ]; then
        echo "Error: no binary at $LOCAL/swim" >&2
        exit 1
    fi
    stage="$LOCAL"
    VERSION="$("$stage/swim" --version 2>/dev/null | awk 'NR == 1 { print $2 }' || true)"
else
    if [ -z "$VERSION" ]; then
        VERSION=$(curl -fsSL "$LATEST_URL" | grep '"tag_name"' | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
    fi

    if [ -z "$VERSION" ]; then
        echo "Error: could not determine latest version" >&2
        exit 1
    fi

    case "$OS" in
        Darwin) FILE="swim-${VERSION}-macos-universal.tar.gz" ;;
        Linux)
            case "$ARCH" in
                x86_64|amd64) FILE="swim-${VERSION}-linux-x86_64.tar.gz" ;;
                *) echo "Error: unsupported architecture $ARCH" >&2; exit 1 ;;
            esac
            # The prebuilt binary is built on Amazon Linux 2023 and needs glibc
            # 2.34 or newer (Ubuntu 22.04+, Debian 12+, RHEL 9+). On an older
            # distribution the shell says "version `GLIBC_2.34' not found":
            # build from source instead (build.sh).
            echo "Note: the prebuilt swim needs glibc 2.34 or newer; this system reports: $(ldd --version 2>/dev/null | head -n 1)"
            ;;
        *) echo "Error: unsupported OS $OS" >&2; exit 1 ;;
    esac

    URL="https://github.com/$REPO/releases/download/${VERSION}/${FILE}"

    echo "Downloading swim ${VERSION} for ${OS} ${ARCH}..."
    curl -fSL "$URL" -o "$tmp/$FILE"
    if ! curl -fsSL "$URL.sha256" -o "$tmp/$FILE.sha256"; then
        echo "Error: release ${VERSION} publishes no checksum for $FILE — refusing an unverified download" >&2
        exit 1
    fi

    # The published checksum carries the hash in its first field, whichever
    # tool wrote it (`sha256sum` on Linux, `shasum` on macOS).
    expected=$(awk 'NR == 1 { print $1 }' "$tmp/$FILE.sha256")
    if command -v sha256sum >/dev/null 2>&1; then
        got=$(sha256sum "$tmp/$FILE" | awk '{ print $1 }')
    else
        got=$(shasum -a 256 "$tmp/$FILE" | awk '{ print $1 }')
    fi
    if [ -z "$expected" ] || [ "$got" != "$expected" ]; then
        echo "Error: checksum mismatch for $FILE (expected $expected, got $got)" >&2
        exit 1
    fi

    tar xzf "$tmp/$FILE" -C "$tmp"
    stage="$tmp"
fi
[ -n "$VERSION" ] || VERSION="version unknown"

# --- where the files go -------------------------------------------------------

# The first `swim` in PATH — the file a shell runs for `swim`; nothing
# when there is none. A shell walks PATH in order and stops at the first
# executable, and so does this.
swim_in_path() {
    local dir IFS=:
    for dir in $PATH; do
        if [ -n "$dir" ] && [ -f "$dir/swim" ] && [ -x "$dir/swim" ]; then
            printf '%s\n' "$dir/swim"
            return 0
        fi
    done
    return 1
}

# Whether a file is this editor: `swim --version` answers "swim <version>".
is_swim() {
    local answer
    answer="$("$1" --version 2>/dev/null | head -n 1 || true)"
    case "$answer" in "swim "*) return 0 ;; esac
    return 1
}

# The file a path really names — through a symlink, to what it points at.
resolved() {
    readlink -f "$1" 2>/dev/null || printf '%s\n' "$1"
}

# Where the new version goes. No `swim` in PATH: the default prefix, or
# the DESTDIR given. An older swim the shell already runs: right WHERE THE
# OLD ONE IS. That is the file `swim` keeps resolving to, so the upgrade
# asks nothing of the shell — no PATH to reorder, no command cache to
# clear. (Installing to /usr/local/bin behind an older ~/.local/bin/swim
# left `swim` on the old version, and the installer said "installed".) A
# program named swim that is not this editor is left alone, and a DESTDIR
# given is honored as given; both are caught by the check below.
DEST="${DESTDIR:-/usr/local/bin}"
target_dir="$DEST"
existing="$(swim_in_path || true)"
if [ -z "${DESTDIR:-}" ] && [ -n "$existing" ] && is_swim "$existing"; then
    target_dir="$(dirname "$(resolved "$existing")")"
fi

# Root only where it is needed (build.sh's rule): a destination the
# current user can create or write — a user prefix given as DESTDIR —
# receives files of their own, not root's. A destination that is not
# there yet is judged by its nearest existing parent, the directory
# `mkdir -p` would create it under.
SUDO=
if [ ! -w "$target_dir" ]; then
    ancestor="$target_dir"
    while [ ! -d "$ancestor" ]; do ancestor="$(dirname "$ancestor")"; done
    if [ ! -w "$ancestor" ]; then
        SUDO=sudo
    fi
fi
$SUDO mkdir -p "$target_dir"
# `install` replaces the file (a new inode): a swim still running keeps
# the binary it started with — a plain cp into it would fail with ETXTBSY.
$SUDO install -m 0755 "$stage/swim" "$target_dir/swim"

# macOS 13-15 have no Swift 6.2's compatibility library in the system: it
# rides in the same archive and is installed beside the binary, where the
# binary looks for it. Every library the verified archive carries.
for lib in "$stage"/*.dylib; do
    [ -e "$lib" ] || continue
    $SUDO install -m 0644 "$lib" "$target_dir/"
done

installed="$target_dir/swim"
echo "swim ${VERSION} installed to $installed"

# The check the installer owes its user: what will `swim` run? The same
# lookup a shell makes, read again now that the files are in place.
first="$(swim_in_path || true)"
if [ -z "$first" ]; then
    echo "Note: $target_dir is not in your PATH — add it there to run swim:" >&2
    echo "  export PATH=\"$target_dir:\$PATH\"" >&2
elif [ "$first" -ef "$installed" ]; then
    if [ "$first" != "$installed" ]; then
        echo '`swim` in your PATH runs it through '"$first"
    fi
else
    echo 'Warning: `swim` in your PATH is NOT the one just installed.' >&2
    echo "  comes first: $first ($("$first" --version 2>/dev/null || echo 'not this editor'))" >&2
    echo "  installed:   $installed (swim ${VERSION})" >&2
    echo "Remove the first one, or put $target_dir before it in PATH; then run: hash -r   (zsh: rehash)" >&2
fi

if [ -z "$LOCAL" ] && [ "$NO_FONT" -ne 1 ]; then
    install_font
fi
