#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# The QEMU test controller.
#
# It builds one test kernel per boot, boots it under QEMU, reads the
# machine-readable records from the serial log, and prints a verdict. ABOUT.md
# documents the record grammar, the idle contract, and the diagnostic
# locations.
#
# Usage:
#   tests/run-tests.sh --stage N [--no-build]
#   tests/run-tests.sh --case NAME --source PATH --assertions M
#                      [--boots B] [--fault PATTERN] [--input PATH] [--no-build]
#
# The controller builds first, every time, unless the caller passes --no-build.
# The self-test that detects a stale image uses --no-build.
#
# The verdict comes from tests/parse-log.awk, which reads the whole transcript.
# The controller stops QEMU and reports a failed identity, build, or launch.

set -u

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
build="$root/build"
logs="$build/logs"
lock=""
heartbeat_pid=""

usage() {
    echo "usage: tests/run-tests.sh --stage N [--no-build]" >&2
    echo "       tests/run-tests.sh --case NAME --source PATH --assertions M" >&2
    echo "                              [--boots B] [--fault PATTERN] [--input PATH]" >&2
    echo "                              [--no-build]" >&2
}

# A help request must not touch another run's files. Answer it before the
# per-run directories and the cleanup trap exist.
for arg in "$@"; do
    case "$arg" in
        -h|--help)
            usage
            exit 0
            ;;
    esac
done

# Each invocation gets its own image directory, so one run cannot delete
# another run's case image. The run removes that directory when it exits.
mkdir -p "$build"
tmp="$(mktemp -d "$build/tmp.XXXXXX")"
# The Unix socket limit is 108 bytes, so the console socket uses a short path
# under TMPDIR.
sock_dir="$(mktemp -d "${TMPDIR:-/tmp}/ktest.XXXXXX")"

QEMU="${QEMU:-qemu-system-riscv32}"
# Ubuntu 24.04's QEMU ships no riscv32 OpenSBI image. The repository carries
# the firmware, and this line names it.
BIOS="$root/firmware/opensbi-riscv32-generic-fw_dynamic.bin"
# The public deadline is twenty seconds of elapsed time.
DEADLINE="${KTEST_DEADLINE:-20}"
POLL="${KTEST_POLL:-0.1}"
# After a panic, wait this long for more output before the boot ends.
SETTLE="${KTEST_SETTLE:-1}"
# A live lock holder whose heartbeat is this many seconds old is not a suite
# run. The holder refreshes the heartbeat every five seconds.
LOCK_STALE_AFTER="${KTEST_LOCK_STALE_AFTER:-120}"

# now_s prints the current time in seconds, with a fraction when the host date
# supports it. The deadline and the settle window compare these values in awk.
now_s() {
    local t
    t="$(date +%s.%N 2>/dev/null)"
    case "$t" in
        ''|*[!0-9.]*|*.*.*) date +%s ;;
        *.*) printf '%s' "$t" ;;
        *) date +%s ;;
    esac
}

# elapsed NOW START LIMIT is true when NOW minus START reaches LIMIT seconds.
elapsed() {
    awk -v now="$1" -v start="$2" -v limit="$3" \
        'BEGIN { exit !(now - start >= limit) }'
}

# valid_boots N is true for a positive integer. A count of zero or a
# non-number runs no boot, so the case would report a pass it never earned.
valid_boots() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    [ "$1" -gt 0 ]
}

stage=""
case_name=""
case_src=""
case_asserts=""
case_boots="1"
case_fault=""
case_input=""
do_build=1
total=0
failed=0
qemu_pids=""
client_pids=""
# run_boot sets these for the boot it just finished: whether QEMU stopped on its
# own, and its exit status.
boot_self_exited=0
boot_status=0

cleanup() {
    local status=$?
    local p
    for p in $client_pids; do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    client_pids=""
    for p in $qemu_pids; do
        kill "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    done
    qemu_pids=""
    rm -rf "$tmp"
    rm -rf "$sock_dir"
    if [ -n "$heartbeat_pid" ]; then
        kill "$heartbeat_pid" 2>/dev/null || true
        wait "$heartbeat_pid" 2>/dev/null || true
    fi
    if [ -n "$lock" ] && [ "$(cat "$lock/pid" 2>/dev/null)" = "$$" ]; then
        rm -f "$lock/pid" "$lock/beat"
        rmdir "$lock" 2>/dev/null || true
    fi
    exit "$status"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

print_verdict() {
    echo "KTEST VERDICT case=$1 result=$2 reason=$3"
}

# classify SERIAL_LOG NAME WANT_ASSERTIONS FAULT_PATTERN WANT_BUILD_ID
# Prints "ok" or one failure reason.
classify() {
    local slog=$1 name=$2 want=$3 fault=$4 want_id=$5
    awk -v want_case="$name" -v want_id="$want_id" -v want="$want" -v fault="$fault" \
        -f "$here/parse-log.awk" < <(tr -d '\r' < "$slog")
}

# run_boot NAME BOOT IMAGE INPUT
run_boot() {
    local name=$1 boot=$2 image=$3 input=$4
    local slog="$logs/$name.boot$boot.serial.log"
    local qlog="$logs/$name.boot$boot.qemu.log"
    local errlog="$logs/$name.boot$boot.qemu.err.log"
    local pid="" client="" sock="" p rest size last_size start t_now last_change
    local self_exited=0

    : > "$slog"

    local -a args=( -machine virt -bios "$BIOS" -display none -monitor none
                    --no-reboot -d guest_errors -D "$qlog" )
    if [ -n "$image" ]; then
        args+=( -drive "id=drive0,file=$image,format=raw,if=none"
                -device "virtio-blk-device,drive=drive0,bus=virtio-mmio-bus.0" )
    fi
    args+=( -kernel "$build/ktest/$name.boot$boot.elf" )

    if [ -n "$input" ] && [ "$input" != "-" ]; then
        # A socket chardev carries both directions. The client writes the
        # guest output to the serial log and sends the input fixture.
        mkdir -p "$tmp"
        sock="$sock_dir/$name.boot$boot.sock"
        rm -f "$sock"
        args+=( -chardev "socket,id=console,path=$sock,server=on,wait=on"
                -serial chardev:console )
    else
        args+=( -serial "file:$slog" )
    fi

    # QEMU's own message goes to a file of its own. A launch failure leaves no
    # serial output, so this file is the only evidence of the reason.
    : > "$errlog"
    "$QEMU" "${args[@]}" >/dev/null 2> "$errlog" &
    pid=$!
    qemu_pids="$qemu_pids $pid"

    if [ -n "$sock" ]; then
        local ipath="$input"
        case "$ipath" in
            /*) ;;
            *) ipath="$root/$input" ;;
        esac
        python3 "$here/serial-client.py" --socket "$sock" --log "$slog" \
            --input "$ipath" >/dev/null 2>&1 &
        client=$!
        client_pids="$client_pids $client"
    fi

    # Wait for a terminal record, a settled panic, the deadline, or QEMU
    # stopping by itself. The controller records whether QEMU stopped by itself,
    # because only QEMU decides that. A launch failure is a QEMU that exits
    # before the guest runs. A QEMU that the controller stops also writes a
    # termination line.
    start="$(now_s)"
    last_change="$start"
    last_size=-1
    while :; do
        if ! kill -0 "$pid" 2>/dev/null; then
            self_exited=1
            break
        fi
        t_now="$(now_s)"
        if elapsed "$t_now" "$start" "$DEADLINE"; then break; fi
        if grep -q '^KTEST IDLE' "$slog" 2>/dev/null; then break; fi
        size="$(wc -c < "$slog" 2>/dev/null || printf '0')"
        size="${size// /}"
        if [ "$size" != "$last_size" ]; then last_size="$size"; last_change="$t_now"; fi
        # A panic prefix, the same rule as tests/parse-log.awk: "PANIC: " then
        # a file field then ":<digits>: ". This only detects presence, so .*
        # matches the file field, which may hold a colon.
        if grep -qE 'PANIC: .*:[0-9]+: ' "$slog" 2>/dev/null; then
            if elapsed "$t_now" "$last_change" "$SETTLE"; then break; fi
        fi
        sleep "$POLL"
    done

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null
    boot_status=$?
    boot_self_exited=$self_exited
    rest=""
    for p in $qemu_pids; do
        [ "$p" = "$pid" ] || rest="$rest $p"
    done
    qemu_pids="$rest"

    if [ -n "$client" ]; then
        kill "$client" 2>/dev/null || true
        wait "$client" 2>/dev/null || true
        rest=""
        for p in $client_pids; do
            [ "$p" = "$client" ] || rest="$rest $p"
        done
        client_pids="$rest"
    fi
}

# run_case NAME SOURCE WANT_ASSERTIONS BOOTS FAULT INPUT
run_case() {
    local name=$1 src=$2 want=$3 boots=$4 fault=$5 input=$6
    local image="" want_id="" flags="" cc="" result="pass" reason="ok" b r

    total=$((total + 1))

    # A fresh copy of the pristine test image, shared by every boot of a
    # persistence case. The interactive image is a different file.
    if [ -f "$root/build/test-disk.tar" ]; then
        mkdir -p "$tmp"
        image="$tmp/$name.tar"
        cp "$root/build/test-disk.tar" "$image"
    fi

    b=1
    while [ "$b" -le "$boots" ]; do
        # Resolve the compiler and the flags, then compute the identity. A
        # failed or empty identity stops the case before any build or boot, so
        # the controller never compares a partial identity.
        if ! flags="$(make -C "$root" -s --no-print-directory print-test-flags \
                BOOT="$b" 2> "$logs/$name.boot$b.identity.log")"; then
            result="fail"
            reason="build-identity"
            echo "case $name: boot $b build-identity"
            sed 's/^/    /' "$logs/$name.boot$b.identity.log"
            b=$((b + 1))
            continue
        fi
        cc="$(make -C "$root" -s --no-print-directory print-test-cc 2>/dev/null)"
        # The scan appends its diagnostic to the flags query's identity log, so
        # the log holds the reason the identity is empty.
        want_id="$(cd "$root" && sh tests/build-id.sh "$src" "$flags" "$cc" \
            2>> "$logs/$name.boot$b.identity.log")" || want_id=""
        if [ -z "$want_id" ]; then
            result="fail"
            reason="build-identity"
            echo "case $name: boot $b build-identity"
            sed 's/^/    /' "$logs/$name.boot$b.identity.log"
            b=$((b + 1))
            continue
        fi

        if [ "$do_build" -eq 1 ]; then
            if ! make -C "$root" -s --no-print-directory \
                    "build/ktest/$name.boot$b.elf" \
                    CASE="$name" SRC="$src" BOOT="$b" \
                    > "$logs/$name.boot$b.build.log" 2>&1; then
                result="fail"
                reason="build-failed"
                echo "case $name: boot $b build-failed"
                tail -n 20 "$logs/$name.boot$b.build.log" | sed 's/^/    /'
                b=$((b + 1))
                continue
            fi
        fi

        run_boot "$name" "$b" "$image" "$input"
        r="$(classify "$logs/$name.boot$b.serial.log" "$name" "$want" "$fault" "$want_id")"
        # A launch failure is a QEMU that exited on its own, with a nonzero
        # status, before the guest wrote a byte. The text on standard error
        # never decides. A QEMU that the controller stops writes a termination
        # line there too. So does a QEMU that warns and then runs.
        if [ "$r" != "ok" ] && [ "$boot_self_exited" -eq 1 ] &&
            [ "$boot_status" -ne 0 ] &&
            [ ! -s "$logs/$name.boot$b.serial.log" ]; then
            r="launch-failed"
            echo "case $name: boot $b qemu: $(head -n 1 "$logs/$name.boot$b.qemu.err.log")"
        fi
        if [ "$r" != "ok" ]; then
            result="fail"
            reason="$r"
            echo "case $name: boot $b failed: $r"
        fi
        b=$((b + 1))
    done

    print_verdict "$name" "$result" "$reason"
    if [ "$result" = "fail" ]; then
        failed=$((failed + 1))
    fi
    return 0
}

while [ $# -gt 0 ]; do
    case "$1" in
        --stage)
            stage="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --case)
            case_name="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --source)
            case_src="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --assertions)
            case_asserts="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --boots)
            case_boots="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --fault)
            case_fault="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --input)
            case_input="${2:-}"
            shift
            if [ $# -gt 0 ]; then shift; fi
            ;;
        --no-build)
            do_build=0
            shift
            ;;
        *)
            echo "error: unknown argument: $1" >&2
            usage
            exit 2
            ;;
    esac
done

mkdir -p "$logs"

if ! valid_boots "$case_boots"; then
    echo "error: --boots needs a positive integer (got '$case_boots')" >&2
    exit 2
fi

# The runs share build outputs, so two at once can break each other's build.
# A directory lock works on Linux, macOS, and Windows. The holder writes its
# PID and a heartbeat inside. A waiter reclaims the lock of a dead holder, or
# of a live PID whose heartbeat is older than LOCK_STALE_AFTER. A reused PID
# or a foreign process is not a suite run. The reclaim renames the lock to a
# name unique to this waiter, so only one waiter can win it.
lock_path="$build/.suite-lock"
lock_grace=0
lock_said=0
while [ -z "$lock" ]; do
    if mkdir "$lock_path" 2>/dev/null; then
        printf '%s\n' "$$" > "$lock_path/pid"
        date +%s > "$lock_path/beat"
        (
            n=0
            while [ "$n" -lt 720 ]; do
                [ "$(cat "$lock_path/pid" 2>/dev/null)" = "$$" ] || break
                date +%s > "$lock_path/beat" 2>/dev/null || break
                sleep 5
                n=$((n + 1))
            done
        ) &
        heartbeat_pid=$!
        lock="$lock_path"
        break
    fi
    holder=""
    if [ -f "$lock_path/pid" ]; then
        holder="$(cat "$lock_path/pid" 2>/dev/null)"
    fi
    beat=""
    if [ -f "$lock_path/beat" ]; then
        beat="$(cat "$lock_path/beat" 2>/dev/null)"
    fi
    case "$beat" in
        ''|*[!0-9]*) beat=0 ;;
    esac
    now="$(date +%s)"
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
        if [ "$beat" -gt 0 ] && [ $((now - beat)) -le "$LOCK_STALE_AFTER" ]; then
            if [ "$lock_said" -eq 0 ]; then
                printf 'run-tests.sh: waiting for %s, held by PID %s\n' "$lock_path" "$holder" >&2
                lock_said=1
            fi
            lock_grace=0
            sleep 0.1
            continue
        fi
    fi
    if [ -z "$holder" ] || [ "$beat" -eq 0 ]; then
        # The holder may not have written its PID or heartbeat yet.
        if [ "$lock_grace" -lt 10 ]; then
            lock_grace=$((lock_grace + 1))
            sleep 0.1
            continue
        fi
    fi
    # The holder is dead, or its heartbeat is stale. Rename the lock to this
    # waiter's unique name, so only one waiter can reclaim it.
    now_holder="$(cat "$lock_path/pid" 2>/dev/null)"
    if [ "$now_holder" = "$holder" ]; then
        stale="$lock_path.stale.$$"
        if mv "$lock_path" "$stale" 2>/dev/null; then
            owner="$(cat "$stale/pid" 2>/dev/null)"
            if [ "$owner" = "$holder" ] || [ -z "$owner" ]; then
                rm -f "$stale/pid" "$stale/beat"
                rmdir "$stale" 2>/dev/null || true
            else
                # The lock got a new owner before the rename. Restore it.
                mv "$stale" "$lock_path" 2>/dev/null || true
            fi
        fi
    fi
    lock_grace=0
done

# has_disk_sources is true when disk/ holds at least one .txt file.
has_disk_sources() {
    local f
    for f in "$root"/disk/*.txt; do
        if [ -f "$f" ]; then return 0; fi
    done
    return 1
}

# runs_stage4 is true when this command executes at least one stage 4 case.
# That is the selected stage 4, or a single case whose manifest row says stage
# 4. The rule reads the same manifest that gives the case list. The two paths
# agree, so no stage 4 case ever runs without its disk files.
runs_stage4() {
    local name st
    if [ "${stage:-}" = "4" ]; then return 0; fi
    if [ -z "${case_name:-}" ]; then return 1; fi
    while IFS="$(printf '\t')" read -r name st _ _ _ _ _ ||
        [ -n "${name:-}" ]; do
        [ -n "${name:-}" ] || continue
        case "$name" in \#*) continue ;; esac
        if [ "$name" = "$case_name" ]; then
            [ "${st:-0}" = "4" ] && return 0
            return 1
        fi
    done < "$here/manifest.tsv"
    return 1
}

# A tree with shell.c boots QEMU with a drive attached. The controller builds
# the pristine test image before the first boot, so the drive has a file behind
# it. For a tree without shell.c, the controller builds no image.
#
# The disk files are a stage 4 requirement and no earlier stage needs them.
# Below stage 4 an absent disk/*.txt packs an empty image, so the drive still
# attaches and the boot works. Only the selected stage decides what runs, so a
# tree with shell.c and an empty disk/ passes every case at stage 3 or below.
# A run that reaches a stage 4 case requires the files, and stops with the
# clear error before it boots any case.
#
# The presence of shell.c selects the tree that carries the user-mode shell,
# exactly as it does in the Makefile.
if [ -f "$root/shell.c" ]; then
    if runs_stage4 && ! has_disk_sources; then
        echo "error: cannot build the test disk image in $root" >&2
        exit 2
    fi
    if ! make -C "$root" -s --no-print-directory build/test-disk.tar >/dev/null 2>&1; then
        echo "error: cannot build the test disk image in $root" >&2
        exit 2
    fi
fi

if [ -n "$stage" ]; then
    case "$stage" in
        1|2|3|4) ;;
        *)
            echo "error: STAGE must be 1, 2, 3, or 4 (got '$stage')" >&2
            exit 2
            ;;
    esac
    echo "stage: $stage"
    # read fails on a last row with no final newline, but it still fills name.
    while IFS="$(printf '\t')" read -r name st src want boots fault input ||
        [ -n "${name:-}" ]; do
        case "${name//[[:space:]]/}" in ''|\#*) continue ;; esac
        # A row with spaces for tabs leaves the stage or the assertion count
        # wrong or empty.
        case "$st" in [1-4]) ;; *) want="" ;; esac
        case "$want" in
            ''|*[!0-9]*)
                echo "error: the manifest row '$name' needs tab-separated fields, with a stage from 1 to 4 and a number of assertions" >&2
                exit 2
                ;;
        esac
        if [ "$st" -le "$stage" ]; then
            if ! valid_boots "${boots:-1}"; then
                echo "error: the boots field for $name needs a positive integer (got '${boots:-}')" >&2
                exit 2
            fi
            run_case "$name" "$src" "$want" "${boots:-1}" "${fault:--}" "${input:--}"
        fi
    done < "$here/manifest.tsv"
elif [ -n "$case_name" ]; then
    if [ -z "$case_src" ] || [ -z "$case_asserts" ]; then
        echo "error: --case also needs --source and --assertions" >&2
        exit 2
    fi
    run_case "$case_name" "$case_src" "$case_asserts" "${case_boots:-1}" "${case_fault:--}" "${case_input:--}"
else
    usage
    exit 2
fi

if [ "$failed" -eq 0 ]; then
    echo "result: pass ($total cases)"
    exit 0
fi
echo "result: fail ($failed of $total cases)"
exit 1
