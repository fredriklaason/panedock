#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
fixture=.build/PaneDockFixture
swiftc -parse-as-library Tests/Fixture.swift Sources/PaneDock/{Windows,TileMenu}.swift -o "$fixture"
dir=$(mktemp -d)
"$fixture" A "$dir" & a=$!
trap 'kill "$a" "${b:-$a}" 2>/dev/null || true; wait 2>/dev/null || true; rm -rf "$dir"' EXIT
sleep .6
"$fixture" B "$dir" & b=$!
sleep .6
check() {
    local actual
    for _ in {1..10}; do
        if actual=$("$fixture" check "$dir" "$1" "$2"); then echo "$actual"; return 0; fi
        sleep .08
    done
    echo "Expected $1 $2, got $actual"; return 1
}
select_window() {
    local group=${1:0:1}
    printf '%s' "$1" > "$dir/request"
    mv "$dir/request" "$dir/select$group"
    for _ in {1..80}; do
        [[ -e "$dir/select$group" ]] || break
        sleep .025
    done
    [[ ! -e "$dir/select$group" && $(cat "$dir/result$group") == ok ]] || { cat "$dir/result$group"; exit 1; }
    "$fixture" activate "$dir" "$2"
}
echo "Front to back, then keyboard focus"
check B,A2,A1 B
select_window A1 "$a"
check A1,B,A2 A1
select_window B "$b"
check B,A1,A2 B
select_window A2 "$a"
check A2,B,A1 A2
select_window A1 "$a"
check A1,A2,B A1
select_window B "$b"
check B,A1,A2 B
printf A2 > "$dir/minimizeA"
sleep 0.65
check B,A1 B
select_window A2 "$a"
check A2,B,A1 A2

printf A1 > "$dir/request"
mv "$dir/request" "$dir/closeA"
for _ in {1..80}; do
    [[ -e "$dir/closedA" ]] && break
    sleep .025
done
[[ $(cat "$dir/closedA") == ok ]] || { cat "$dir/closedA"; exit 1; }
check A2,B A2
"$fixture" quit "$dir" "$b"
check A2 A2
echo "Closed A1 only, rejected its stale action and quit B"
