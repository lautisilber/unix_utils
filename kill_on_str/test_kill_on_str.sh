#!/usr/bin/env bash
# test_kill_on_str.sh
#
# Test suite for kill_on_str.c (a filter: reads stdin, forwards to stdout
# unchanged, kills its process group on a pattern match; --help for usage).
#
# Usage:
#   ./test_kill_on_str.sh path/to/kill_on_str.c     (compiler: $CC, default cc)
#
# Builds the binary fresh, runs each test in its own process group
# (via isolate, a portable setsid) so a triggered kill(0, SIGTERM) only affects that test
# and not this test runner, and reports PASS/FAIL for each case.

set -u

SRC="${1:-kill_on_str.c}"
if [ ! -f "$SRC" ]; then
    echo "usage: $0 path/to/kill_on_str.c"
    exit 2
fi

WORKDIR=$(mktemp -d)
BIN="$WORKDIR/kill_on_str"
trap 'rm -rf "$WORKDIR"' EXIT

echo "Building $SRC ..."
if ! "${CC:-cc}" -Wall -Wextra -O2 -o "$BIN" "$SRC"; then
    echo "BUILD FAILED"
    exit 1
fi
echo "Build OK: $BIN"
echo

PASS=0
FAIL=0

# isolate cmd... - run cmd in a new session/process group and wait for it.
# Uses setsid(1) when available (Linux); macOS has none, so fall back to perl.
isolate() {
    if command -v setsid >/dev/null 2>&1; then
        setsid "$@"
    else
        perl -MPOSIX -e '
            my $pid = fork();
            die "fork: $!" unless defined $pid;
            if (!$pid) { POSIX::setsid(); exec @ARGV or die "exec: $!"; }
            waitpid($pid, 0);
            exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
        ' "$@"
    fi
}

# fail(msg) - record a failure with a message
fail() {
    echo "  FAIL: $1"
    FAIL=$((FAIL+1))
}
pass() {
    echo "  PASS"
    PASS=$((PASS+1))
}

# ---------------------------------------------------------------------
# Test 1: basic match - forwards everything up to and including the
# matching chunk, then kills the pipeline.
# ---------------------------------------------------------------------
test_basic_match() {
    echo "[1] basic match forwards data then kills"
    local out="$WORKDIR/t1.out"
    : > "$out"
    isolate bash -c "printf 'line1\nline2\nERROR: bad\nline4\n' | '$BIN' 'ERROR:' > '$out'" \
        2>"$WORKDIR/t1.err"
    sleep 0.2
    local expected=$'line1\nline2\nERROR: bad\nline4'
    local got
    got=$(cat "$out")
    if [ "$got" = "$expected" ]; then
        pass
    else
        fail "expected [$expected] got [$got]"
    fi
}

# ---------------------------------------------------------------------
# Test 2: no match at all - everything forwarded, exits 0.
# ---------------------------------------------------------------------
test_no_match() {
    echo "[2] no match: full passthrough, exit 0"
    local out="$WORKDIR/t2.out"
    printf 'line1\nline2\nline3\n' | "$BIN" "NEVERMATCH" > "$out"
    local status=$?
    local expected=$'line1\nline2\nline3'
    local got
    got=$(cat "$out")
    if [ "$got" = "$expected" ] && [ "$status" -eq 0 ]; then
        pass
    else
        fail "expected [$expected] exit0, got [$got] exit=$status"
    fi
}

# ---------------------------------------------------------------------
# Test 3: pattern split across two separate read() calls must still
# be detected (boundary matching).
# ---------------------------------------------------------------------
test_split_match() {
    echo "[3] pattern split across two reads is still caught"
    local out="$WORKDIR/t3.out"
    : > "$out"
    cat > "$WORKDIR/feed3.py" <<'PY'
import sys, time
sys.stdout.write("A" * 200 + "ERR")   # ends mid-pattern
sys.stdout.flush()
time.sleep(0.3)
sys.stdout.write("OR: real problem\nmore text\n")
sys.stdout.flush()
PY
    isolate bash -c "python3 '$WORKDIR/feed3.py' | '$BIN' 'ERROR:' > '$out'" \
        2>"$WORKDIR/t3.err"
    sleep 0.5
    if grep -q "ERROR: real problem" "$out" && grep -q "matched" "$WORKDIR/t3.err"; then
        pass
    else
        fail "expected match to be detected; stderr=[$(cat "$WORKDIR/t3.err")] out=[$(cat "$out")]"
    fi
}

# ---------------------------------------------------------------------
# Test 4: false positive regression. A long first read followed by a
# short second read must NOT let stale bytes from the first read
# combine with the second read to form a phantom match. Also exercises
# a needle whose "poisoned prefix" (needle with last byte incremented)
# would coincide with real stream data if that trick were used.
# ---------------------------------------------------------------------
test_no_false_positive_on_short_second_read() {
    echo "[4] no false positive: short read after long read, needle=BBA"
    local out="$WORKDIR/t4.out"
    : > "$out"
    cat > "$WORKDIR/feed4.py" <<'PY'
import sys, time
sys.stdout.write("A" * 200 + "\n")
sys.stdout.flush()
time.sleep(0.3)
sys.stdout.write("BB")          # no trailing newline - short 2nd read
sys.stdout.flush()
time.sleep(0.3)
sys.stdout.write("\nCCC\n")
sys.stdout.flush()
PY
    # The live stream is: 200 A's, newline, "BB", newline, "CCC", newline.
    # It never contains the substring "BBA" anywhere.
    isolate bash -c "python3 '$WORKDIR/feed4.py' | '$BIN' 'BBA' > '$out'" \
        2>"$WORKDIR/t4.err"
    sleep 0.7
    local expected_bytes=208   # 201 + 2 + 1 + 3 + 1
    local got_bytes
    got_bytes=$(wc -c < "$out" | tr -d ' ')
    if [ "$got_bytes" -eq "$expected_bytes" ] && ! grep -q "matched" "$WORKDIR/t4.err"; then
        pass
    else
        fail "expected full $expected_bytes-byte passthrough with no match; got $got_bytes bytes, stderr=[$(cat "$WORKDIR/t4.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 5: match occurs at the very start of the very first chunk.
# ---------------------------------------------------------------------
test_match_at_start() {
    echo "[5] match at the very start of the stream"
    local out="$WORKDIR/t5.out"
    : > "$out"
    isolate bash -c "printf 'ERROR: right away' | '$BIN' 'ERROR:' > '$out'" \
        2>"$WORKDIR/t5.err"
    sleep 0.2
    if grep -q "ERROR: right away" "$out" && grep -q "matched" "$WORKDIR/t5.err"; then
        pass
    else
        fail "expected immediate match; out=[$(cat "$out")] stderr=[$(cat "$WORKDIR/t5.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 6: single-character needle (edge case for needle_len - 1 == 0).
# ---------------------------------------------------------------------
test_single_char_needle() {
    echo "[6] single-character needle"
    local out="$WORKDIR/t6.out"
    : > "$out"
    isolate bash -c "printf 'hello X world' | '$BIN' 'X' > '$out'" \
        2>"$WORKDIR/t6.err"
    sleep 0.2
    if grep -q "hello X world" "$out" && grep -q "matched" "$WORKDIR/t6.err"; then
        pass
    else
        fail "expected match on single-char needle; out=[$(cat "$out")] stderr=[$(cat "$WORKDIR/t6.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 7: multi-chunk clean run (several small delayed writes, no
# match anywhere) - everything should be forwarded, exit 0.
# ---------------------------------------------------------------------
test_multi_chunk_clean() {
    echo "[7] multiple clean chunks, no match, exit 0"
    local out="$WORKDIR/t7.out"
    : > "$out"
    python3 -c "
import sys, time
for i in range(5):
    sys.stdout.write('chunk %d clean data no bad words here\n' % i)
    sys.stdout.flush()
    time.sleep(0.05)
" | "$BIN" "NEVERMATCH" > "$out"
    local status=$?
    local lines
    lines=$(wc -l < "$out" | tr -d ' ')
    if [ "$lines" -eq 5 ] && [ "$status" -eq 0 ]; then
        pass
    else
        fail "expected 5 lines forwarded, exit 0; got $lines lines, exit=$status"
    fi
}

# ---------------------------------------------------------------------
# Test 8: empty pattern argument should be rejected.
# ---------------------------------------------------------------------
test_empty_pattern_rejected() {
    echo "[8] empty pattern is rejected"
    echo "x" | "$BIN" "" > /dev/null 2>"$WORKDIR/t8.err"
    local status=$?
    if [ "$status" -eq 2 ]; then
        pass
    else
        fail "expected exit 2 for empty pattern, got $status"
    fi
}

# ---------------------------------------------------------------------
# Test 9: the whole pipeline is killed, not just the filter: a producer
# that would otherwise sleep for 30s must die promptly.
# ---------------------------------------------------------------------
test_kills_whole_pipeline() {
    echo "[9] match kills the entire pipeline promptly"
    local out="$WORKDIR/t9.out"
    : > "$out"
    local start=$SECONDS
    isolate bash -c "(printf 'hi X\n'; sleep 30) | '$BIN' 'X' | cat > '$out'" \
        2>"$WORKDIR/t9.err"
    local elapsed=$((SECONDS-start))
    if [ "$elapsed" -lt 10 ] && grep -q "hi X" "$out" && grep -q "matched" "$WORKDIR/t9.err"; then
        pass
    else
        fail "expected prompt kill with data forwarded; took ${elapsed}s out=[$(cat "$out")]"
    fi
}

# ---------------------------------------------------------------------
# Test 10: needle spanning three separate reads (each shorter than it).
# ---------------------------------------------------------------------
test_split_three_reads() {
    echo "[10] pattern spanning three reads is caught"
    local out="$WORKDIR/t10.out"
    : > "$out"
    isolate bash -c "(printf 'AB'; sleep 0.2; printf 'CD'; sleep 0.2; printf 'EF'; sleep 30) | '$BIN' 'BCDE' > '$out'" \
        2>"$WORKDIR/t10.err"
    if [ "$(cat "$out")" = "ABCDEF" ] && grep -q "matched" "$WORKDIR/t10.err"; then
        pass
    else
        fail "out=[$(cat "$out")] stderr=[$(cat "$WORKDIR/t10.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 11: partial prefix followed by a mismatch, then the real match.
# ---------------------------------------------------------------------
test_partial_prefix_restart() {
    echo "[11] partial prefix then real match"
    local out="$WORKDIR/t11.out"
    : > "$out"
    isolate bash -c "(printf 'ABC'; sleep 0.2; printf 'ABCD'; sleep 30) | '$BIN' 'ABCD' > '$out'" \
        2>"$WORKDIR/t11.err"
    if [ "$(cat "$out")" = "ABCABCD" ] && grep -q "matched" "$WORKDIR/t11.err"; then
        pass
    else
        fail "out=[$(cat "$out")] stderr=[$(cat "$WORKDIR/t11.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 12: needle straddling a read boundary at the buffer size. The
# feeder writes exactly BUFFER_SIZE (65536) bytes ending mid-needle,
# pauses so the filter sees them as one full read, then writes the rest.
# Every split point of the needle is tried, plus a 4096-byte boundary.
# ---------------------------------------------------------------------
test_buffer_boundary() {
    echo "[12] match straddling the 65536-byte read boundary"
    local in="$WORKDIR/t12.in" out="$WORKDIR/t12.out" bad=0 size k
    cat > "$WORKDIR/feed12.py" <<'PY'
import sys, time
size, k = int(sys.argv[1]), int(sys.argv[2])
n = b"NEEDLE"
sys.stdout.buffer.write(b"a" * (size - k) + n[:k])
sys.stdout.buffer.flush()
time.sleep(0.2)
sys.stdout.buffer.write(n[k:] + b"b" * 50)
sys.stdout.buffer.flush()
time.sleep(30)
PY
    for size in 65536 4096; do
        for k in 1 2 3 4 5; do
            python3 -c "
import sys
n = b'NEEDLE'
sys.stdout.buffer.write(b'a' * ($size - $k) + n[:$k] + n[$k:] + b'b' * 50)" > "$in"
            : > "$out"
            isolate bash -c "python3 '$WORKDIR/feed12.py' $size $k | '$BIN' 'NEEDLE' > '$out'" \
                2>"$WORKDIR/t12.err"
            if ! cmp -s "$in" "$out" || ! grep -q "matched" "$WORKDIR/t12.err"; then
                bad=1
                echo "    size $size split $k: wrote $(wc -c < "$out" | tr -d ' ') of $(wc -c < "$in" | tr -d ' ') bytes"
            fi
        done
    done
    if [ "$bad" -eq 0 ]; then pass; else fail "boundary match missed or output truncated"; fi
}

# ---------------------------------------------------------------------
# Test 13: binary data (NULs, high bytes) with a high-byte needle.
# ---------------------------------------------------------------------
test_binary() {
    echo "[13] binary data and high-byte needle"
    local out="$WORKDIR/t13.out"
    : > "$out"
    isolate bash -c "(printf 'a\0b\377\376c'; sleep 30) | '$BIN' \$'\\xff\\xfe' > '$out'" \
        2>"$WORKDIR/t13.err"
    if [ "$(od -An -tx1 "$out" | tr -d ' \n')" = "610062fffe63" ] && [[ "$(cat "$WORKDIR/t13.err")" == *matched* ]]; then
        pass
    else
        fail "out=[$(od -An -tx1 "$out")] stderr=[$(cat "$WORKDIR/t13.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 14: large clean stream (5 MB of random bytes) passes through
# byte-for-byte with exit 0.
# ---------------------------------------------------------------------
test_large_passthrough() {
    echo "[14] 5MB random passthrough is byte-identical"
    local in="$WORKDIR/t14.in" out="$WORKDIR/t14.out"
    head -c 5000000 /dev/urandom > "$in"
    "$BIN" "NEVER_IN_RANDOM_DATA_XYZ" < "$in" > "$out"
    local status=$?
    if cmp -s "$in" "$out" && [ "$status" -eq 0 ]; then
        pass
    else
        fail "output differs from input or exit=$status"
    fi
}

# ---------------------------------------------------------------------
# Test 15: pattern truncated by EOF must not match.
# ---------------------------------------------------------------------
test_truncated_at_eof() {
    echo "[15] pattern cut off by EOF does not match"
    printf 'ERRO' | "$BIN" "ERROR" > "$WORKDIR/t15.out" 2>"$WORKDIR/t15.err"
    local status=$?
    if [ "$status" -eq 0 ] && ! grep -q "matched" "$WORKDIR/t15.err"; then
        pass
    else
        fail "exit=$status stderr=[$(cat "$WORKDIR/t15.err")]"
    fi
}

# ---------------------------------------------------------------------
# Test 16: pattern is literal, not a regex.
# ---------------------------------------------------------------------
test_literal_pattern() {
    echo "[16] pattern is matched literally"
    printf 'axb' | "$BIN" "a.b" > /dev/null 2>"$WORKDIR/t16a.err"
    local s1=$?
    local out="$WORKDIR/t16.out"
    isolate bash -c "(printf 'a.*b'; sleep 30) | '$BIN' '.*' > '$out'" 2>"$WORKDIR/t16b.err"
    if [ "$s1" -eq 0 ] && ! grep -q "matched" "$WORKDIR/t16a.err" && grep -q "matched" "$WORKDIR/t16b.err"; then
        pass
    else
        fail "'.' acted as wildcard or literal '.*' missed"
    fi
}

# ---------------------------------------------------------------------
# Test 17: wrong argument counts are rejected with exit 2.
# ---------------------------------------------------------------------
test_bad_args() {
    echo "[17] missing/extra arguments rejected"
    echo x | "$BIN" > /dev/null 2>&1;      local s1=$?
    echo x | "$BIN" a b > /dev/null 2>&1;  local s2=$?
    if [ "$s1" -eq 2 ] && [ "$s2" -eq 2 ]; then
        pass
    else
        fail "expected exit 2 for both, got $s1 and $s2"
    fi
}

# ---------------------------------------------------------------------
# Test 18: downstream closing early must not hang or crash the filter.
# ---------------------------------------------------------------------
test_downstream_closes() {
    echo "[18] downstream exits early: filter exits instead of hanging"
    local start=$SECONDS
    isolate bash -c "yes | '$BIN' 'NEVER_MATCHES_XYZ' | head -1 > /dev/null" 2>/dev/null
    local elapsed=$((SECONDS-start))
    if [ "$elapsed" -lt 10 ]; then
        pass
    else
        fail "took ${elapsed}s (hung?)"
    fi
}

# ---------------------------------------------------------------------
# Test 19: under job control (as in an interactive shell) only the
# pipeline dies; the shell survives and sees 143 (SIGTERM) statuses.
# ---------------------------------------------------------------------
test_job_control() {
    echo "[19] with job control the shell survives, pipeline gets SIGTERM"
    local out="$WORKDIR/t19.out"
    isolate bash -c "set -m; (echo hi; sleep 30) | '$BIN' 'hi' | cat > /dev/null; echo \"alive \${PIPESTATUS[*]}\" > '$out'" \
        2>/dev/null
    if [ "$(cat "$out" 2>/dev/null)" = "alive 143 143 143" ]; then
        pass
    else
        fail "got [$(cat "$out" 2>/dev/null)]"
    fi
}

# ---------------------------------------------------------------------
# Test 20: --help prints usage and tips to stdout and exits 0.
# ---------------------------------------------------------------------
test_help() {
    echo "[20] --help / -h print usage and tips, exit 0"
    local out1 out2
    out1=$("$BIN" --help 2>/dev/null); local s1=$?
    out2=$("$BIN" -h 2>/dev/null);     local s2=$?
    if [ "$s1" -eq 0 ] && [ "$s2" -eq 0 ] && [ "$out1" = "$out2" ] \
       && [[ "$out1" == *usage:* ]] && [[ "$out1" == *"2>&1"* ]] && [[ "$out1" == *script* ]] \
       && [[ "$out1" == *"set -m"* ]]; then
        pass
    else
        fail "s1=$s1 s2=$s2 out=[$out1]"
    fi
}

# ---------------------------------------------------------------------
# Test 21: a non-blocking stdout that is full (EAGAIN) must be waited out,
# not treated as an error that would kill the pipeline. The reader is slow
# on purpose so the pipe fills up; 3MB must arrive intact.
# ---------------------------------------------------------------------
test_nonblocking_stdout() {
    echo "[21] non-blocking stdout: EAGAIN is waited out, nothing lost"
    if ! command -v python3 >/dev/null 2>&1; then
        echo "  SKIP (python3 not available)"; return
    fi
    local res
    res=$(python3 - "$BIN" <<'PY'
import os, subprocess, sys, threading, time
r, w = os.pipe()
os.set_blocking(w, False)           # O_NONBLOCK lives on the open file description,
p = subprocess.Popen([sys.argv[1], "NEVER_IN_DATA"], stdin=subprocess.PIPE, stdout=w)  # so the tool sees it too
os.close(w)
data = b"x" * 3_000_000
threading.Thread(target=lambda: (p.stdin.write(data), p.stdin.close()), daemon=True).start()
got = 0
while True:
    chunk = os.read(r, 4096)
    if not chunk:
        break
    got += len(chunk)
    if got < 400_000:
        time.sleep(0.001)           # slow reader, so the pipe fills and write() hits EAGAIN
print(got, p.wait())
PY
)
    if [ "$res" = "3000000 0" ]; then pass; else fail "got [$res] (expected [3000000 0])"; fi
}

test_basic_match
test_no_match
test_split_match
test_no_false_positive_on_short_second_read
test_match_at_start
test_single_char_needle
test_multi_chunk_clean
test_empty_pattern_rejected
test_kills_whole_pipeline
test_split_three_reads
test_partial_prefix_restart
test_buffer_boundary
test_binary
test_large_passthrough
test_truncated_at_eof
test_literal_pattern
test_bad_args
test_downstream_closes
test_job_control
test_help
test_nonblocking_stdout

echo
echo "===================="
echo "PASS: $PASS  FAIL: $FAIL"
echo "===================="
[ "$FAIL" -eq 0 ]
