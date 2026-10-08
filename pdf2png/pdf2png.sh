#!/usr/bin/env bash
#
# pdf2png.sh — Recursively convert PDF files to PNG.
# Each PNG is written next to its source PDF with the same base name.
#
# Uses sips on macOS and pdftoppm (poppler-utils) on Linux.
#
# Usage:
#   ./pdf2png.sh [-c] [-f] [-r DPI] [path]
#
# Options:
#   -c       Detect PDFs by content (via `file`) instead of by .pdf extension
#   -f       Overwrite existing PNG files (default: skip them)
#   -r DPI   Resolution for pdftoppm (Linux only, default: 150)
#   -h       Show this help
#
# path defaults to the current directory.
# Only the first page of each PDF is converted.

set -u

by_content=false
force=false
dpi=150

usage() {
    sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

die() {
    echo "Error: $*" >&2
    exit 1
}

while getopts ":cfr:h" opt; do
    case "$opt" in
        c) by_content=true ;;
        f) force=true ;;
        r) dpi="$OPTARG" ;;
        h) usage 0 ;;
        :) echo "Option -$OPTARG requires a value." >&2; usage 1 ;;
        *) echo "Unknown option: -$OPTARG" >&2; usage 1 ;;
    esac
done
shift $((OPTIND - 1))

[[ "$dpi" =~ ^[0-9]+$ ]] || die "DPI must be a positive number (got '$dpi')."

root="${1:-.}"
[[ -d "$root" ]] || die "'$root' is not a directory."

# --- Pick the conversion tool for this OS ----------------------------------

os="$(uname -s)"
case "$os" in
    Darwin)
        tool="sips"
        command -v sips >/dev/null 2>&1 \
            || die "sips not found. It ships with macOS, so your system may be unusual."
        ;;
    Linux)
        tool="pdftoppm"
        if ! command -v pdftoppm >/dev/null 2>&1; then
            hint="install the poppler-utils package"
            if   command -v apt-get >/dev/null 2>&1; then hint="sudo apt install poppler-utils"
            elif command -v dnf     >/dev/null 2>&1; then hint="sudo dnf install poppler-utils"
            elif command -v pacman  >/dev/null 2>&1; then hint="sudo pacman -S poppler"
            elif command -v zypper  >/dev/null 2>&1; then hint="sudo zypper install poppler-tools"
            elif command -v apk     >/dev/null 2>&1; then hint="sudo apk add poppler-utils"
            fi
            die "pdftoppm not found. Install it with: $hint"
        fi
        ;;
    *)
        die "Unsupported OS '$os'. This script supports macOS and Linux."
        ;;
esac

if [[ "$by_content" == true ]]; then
    command -v file >/dev/null 2>&1 || die "-c requires the 'file' command, which was not found."
fi

echo "Using $tool on $os"
echo

# --- Conversion -------------------------------------------------------------

converted=0
skipped=0
failed=0

convert() {
    local f="$1"
    local base="${f%.*}"
    local out="$base.png"

    if [[ -e "$out" && "$force" == false ]]; then
        echo "Skipped (exists): $out"
        ((skipped++))
        return
    fi

    local ok=false
    case "$tool" in
        sips)
            sips -s format png "$f" --out "$out" >/dev/null 2>&1 && ok=true
            ;;
        pdftoppm)
            # pdftoppm appends .png itself, so pass the name without an extension
            pdftoppm -png -r "$dpi" -singlefile "$f" "$base" >/dev/null 2>&1 && ok=true
            ;;
    esac

    if [[ "$ok" == true ]]; then
        echo "Converted: $f -> $out"
        ((converted++))
    else
        echo "Failed: $f" >&2
        ((failed++))
    fi
}

if [[ "$by_content" == true ]]; then
    while IFS= read -r -d '' f; do
        if file -b --mime-type "$f" | grep -q '^application/pdf$'; then
            convert "$f"
        fi
    done < <(find "$root" -type f -print0)
else
    while IFS= read -r -d '' f; do
        convert "$f"
    done < <(find "$root" -type f -iname '*.pdf' -print0)
fi

echo
echo "Done: $converted converted, $skipped skipped, $failed failed."
[[ $failed -eq 0 ]]
