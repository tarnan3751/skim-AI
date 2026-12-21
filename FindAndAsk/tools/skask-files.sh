#!/bin/sh
#
#  skask-files.sh
#  Skim - Find and Ask
#
#  Prints the files listed in Find and Ask manifests that carry any of the
#  requested tags, one path per line, relative to the repository root.
#
#  Usage: skask-files.sh [-r repo-root] [-t tag1,tag2] [area ...]
#
#     -r  repository root (default: two levels above this script)
#     -t  comma-separated tags to match (default: pure,test)
#     area  manifest names without .txt (default: every manifest)
#
#  Example: skask-files.sh -t pure,test shared retrieval
#
#  Manifest format (FindAndAsk/DESIGN.md): "path tag tag ..." per line,
#  '#' starts a comment, "framework Name [weak]" lines are ignored here.
#  Plain POSIX sh + awk so it runs unchanged on macOS and Linux.

set -e

root=$(cd "$(dirname "$0")/../.." && pwd)
tags="pure,test"

while getopts "r:t:" opt; do
    case "$opt" in
        r) root=$OPTARG ;;
        t) tags=$OPTARG ;;
        *) echo "usage: $0 [-r repo-root] [-t tag1,tag2] [area ...]" >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

mdir="$root/FindAndAsk/manifests"
if [ ! -d "$mdir" ]; then
    echo "skask-files: no manifest directory at $mdir" >&2
    exit 1
fi

manifests=""
if [ $# -eq 0 ]; then
    for m in "$mdir"/*.txt; do
        [ -f "$m" ] && manifests="$manifests $m"
    done
else
    for area in "$@"; do
        m="$mdir/$area.txt"
        if [ ! -f "$m" ]; then
            echo "skask-files: no manifest for area '$area' ($m)" >&2
            exit 1
        fi
        manifests="$manifests $m"
    done
fi

[ -n "$manifests" ] || exit 0

# shellcheck disable=SC2086
awk -v tags="$tags" '
BEGIN { n = split(tags, want, ","); }
{
    sub(/\r$/, "");
    sub(/#.*/, "");
    if (NF < 2 || $1 == "framework") next;
    for (i = 2; i <= NF; i++)
        for (j = 1; j <= n; j++)
            if ($i == want[j]) {
                if (!($1 in seen)) { seen[$1] = 1; print $1; }
                next;
            }
}' $manifests
