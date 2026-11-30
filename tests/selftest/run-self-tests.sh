#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# The controller self-tests.
#
# Each self-test gives the controller an input with a known result and checks
# that result. The syscall, allocator, and idle checks run only when the tree
# holds shell.c. The two persistence checks also need a stage 4 file,
# disk/hello.txt, so a tree with shell.c and no disk files skips them too.
#
# Run with: make test-harness

set -u

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
ctrl="$root/tests/run-tests.sh"

# These checks pass a CC command with arguments. A bare "clang" selects the
# system compiler. On macOS, that compiler has no RISC-V target. The checks use
# the caller's CC value.
base_cc="${CC:-clang}"
# The fixture compilers delegate their real compile to this compiler.
export KTEST_BASE_CC="$base_cc"

# Match the controller's own 20-second deadline. A shorter bound reports a
# healthy guest as a hang when QEMU starts slowly, and the product would accept
# that boot. A real hang still stops at this bound with the same verdict.
export KTEST_DEADLINE="${KTEST_DEADLINE:-20}"
export KTEST_POLL="${KTEST_POLL:-0.1}"

# The noisy QEMU stand-in delegates to the real emulator. It carries the
# caller's QEMU value, as the compiler fixtures carry CC.
export KTEST_BASE_QEMU="${QEMU:-qemu-system-riscv32}"

# The controller removes its own image directory under build/ on every exit
# path. Keep these backups outside build/.
harness_tmp="$(mktemp -d)"
kernel_src="$root/kernel.c"
kernel_bak="$harness_tmp/kernel.c"
stale_src="$root/tests/selftest/stale_case.c"
stale_bak="$harness_tmp/stale_case.c"
header_src="$root/tests/selftest/header_case.h"
header_bak="$harness_tmp/header_case.h"
linker_src="$root/kernel.ld"
linker_bak="$harness_tmp/kernel.ld"
space_header_src="$root/tests/selftest/header with spaces.h"
space_header_bak="$harness_tmp/header with spaces.h"
probe_src="$root/tests/selftest/stale_probe.c"
probe_bak="$harness_tmp/stale_probe.c"
dollar_hdr="$root/tests/selftest/dollar\$name.h"
dollar_bak="$harness_tmp/dollar_hdr"
manifest_src="$root/tests/manifest.tsv"
manifest_bak="$harness_tmp/manifest.tsv"

kernel_mutated=0
stale_mutated=0
header_mutated=0
linker_mutated=0
space_header_mutated=0
probe_mutated=0
dollar_mutated=0
manifest_mutated=0
ran=0
failures=0

restore() {
    if [ "$kernel_mutated" -eq 1 ] && [ -f "$kernel_bak" ]; then
        cp "$kernel_bak" "$kernel_src"
        kernel_mutated=0
    fi
    if [ "$stale_mutated" -eq 1 ] && [ -f "$stale_bak" ]; then
        cp "$stale_bak" "$stale_src"
        stale_mutated=0
    fi
    if [ "$header_mutated" -eq 1 ] && [ -f "$header_bak" ]; then
        cp "$header_bak" "$header_src"
        header_mutated=0
    fi
    if [ "$linker_mutated" -eq 1 ] && [ -f "$linker_bak" ]; then
        cp "$linker_bak" "$linker_src"
        linker_mutated=0
    fi
    if [ "$space_header_mutated" -eq 1 ] && [ -f "$space_header_bak" ]; then
        cp "$space_header_bak" "$space_header_src"
        space_header_mutated=0
    fi
    if [ "$probe_mutated" -eq 1 ] && [ -f "$probe_bak" ]; then
        cp "$probe_bak" "$probe_src"
        probe_mutated=0
    fi
    if [ "$dollar_mutated" -eq 1 ] && [ -f "$dollar_bak" ]; then
        cp "$dollar_bak" "$dollar_hdr"
        dollar_mutated=0
    fi
    if [ "$manifest_mutated" -eq 1 ] && [ -f "$manifest_bak" ]; then
        cp "$manifest_bak" "$manifest_src"
        manifest_mutated=0
    fi
    rm -rf "$harness_tmp"
    rm -rf "$root/probe-build"
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# has_disk_sources is true when disk/ holds at least one .txt file. The
# controller builds the test image from those files, and a stage 4 case needs
# one.
has_disk_sources() {
    local f
    for f in "$root"/disk/*.txt; do
        if [ -f "$f" ]; then return 0; fi
    done
    return 1
}

# has_persistence_seed is true when disk/hello.txt exists. The stage 4
# persistence checks read that file and its fixed contents, so another .txt
# file is not a seed. Without it the script skips the checks, and the skip line
# names the file.
has_persistence_seed() {
    [ -f "$root/disk/hello.txt" ]
}

# verdict_line prints the verdict from the controller output on stdin.
verdict_line() {
    grep -o 'KTEST VERDICT case=[^ ]* result=[^ ]* reason=[^ ]*' | tail -n1
}

verdict_of() {
    local out
    out="$(bash "$ctrl" "$@" 2>&1)"
    printf '%s\n' "$out" | verdict_line
}

# verdict_cc CC ARGS... runs the controller with CC set for the controller and
# every process it starts.
#
# The CC assignment must reach the controller's make calls and every child
# build. GNU make passes a command-line variable such as CC=... to each sub-make
# through MAKEFLAGS. A MAKEFLAGS assignment outranks the environment. Without
# clearing MAKEFLAGS, "make CC=... test-harness" would pass the outer CC to the
# controller and skip the fixture. Place the assignment before bash.
verdict_cc() {
    local cc=$1
    shift
    local out
    out="$(env -u MAKEFLAGS -u MAKEOVERRIDES -u MFLAGS CC="$cc" \
        bash "$ctrl" "$@" 2>&1)"
    printf '%s\n' "$out" | verdict_line
}

# verdict_qemu QEMU ARGS... runs the controller with QEMU set for the controller
# and every process it starts. It carries the same rules as verdict_cc.
verdict_qemu() {
    local qemu=$1
    shift
    local out
    out="$(env -u MAKEFLAGS -u MAKEOVERRIDES -u MFLAGS QEMU="$qemu" \
        KTEST_RESET_IMAGE="$root/build/test-disk.tar" \
        bash "$ctrl" "$@" 2>&1)"
    printf '%s\n' "$out" | verdict_line
}

# report LABEL CASE EXPECTED_VERDICT GOT
# LABEL identifies the check. CASE identifies the controller verdict it expects.
report() {
    local label=$1 case=$2 want=$3 got=$4
    if [ "$got" = "KTEST VERDICT case=$case result=$want" ]; then
        printf 'self-test %-24s %s\n' "$label" "$got"
    else
        printf 'self-test %-24s FAILED\n' "$label"
        printf '    expected KTEST VERDICT case=%s result=%s\n' "$case" "$want"
        printf '    got      %s\n' "${got:-<no verdict>}"
        failures=$((failures + 1))
    fi
}

# check LABEL EXPECTED_VERDICT CONTROLLER_ARGS...
check() {
    local label=$1 want=$2 got
    shift 2
    ran=$((ran + 1))
    got="$(verdict_of "$@")"
    report "$label" "$label" "$want" "$got"
}

echo "controller self-tests"
echo "deadline ${KTEST_DEADLINE}s"

check bad_hang "fail reason=hang" \
    --case bad_hang --source tests/selftest/bad_hang.c --assertions 0

# A QEMU that fails to start leaves an empty serial log and one line on its
# own standard error. That is not a hang, and the controller must say so.
launch_failed_check() {
    local got wrapper="$harness_tmp/launch-fail-qemu.sh"
    ran=$((ran + 1))
    cp "$root/tests/selftest/launch-fail-qemu.sh" "$wrapper"
    chmod +x "$wrapper"
    got="$(verdict_qemu "$wrapper" --case bad_hang \
        --source tests/selftest/bad_hang.c --assertions 0)"
    report launch_failed bad_hang "fail reason=launch-failed" "$got"
}
launch_failed_check

# A QEMU that leaves with status 0 did not fail to start, so the reason is
# the guest's own.
exit_zero_check() {
    local got wrapper="$harness_tmp/exit-zero-qemu.sh"
    ran=$((ran + 1))
    cp "$root/tests/selftest/exit-zero-qemu.sh" "$wrapper"
    chmod +x "$wrapper"
    got="$(verdict_qemu "$wrapper" --case bad_hang \
        --source tests/selftest/bad_hang.c --assertions 0)"
    report exit_zero bad_hang "fail reason=hang" "$got"
}
exit_zero_check

# A QEMU that warns and then runs says nothing about the guest. The run's own
# verdict must stand.
noisy_qemu_check() {
    local got wrapper="$harness_tmp/noisy-qemu.sh"
    ran=$((ran + 1))
    cp "$root/tests/selftest/noisy-qemu.sh" "$wrapper"
    chmod +x "$wrapper"
    got="$(verdict_qemu "$wrapper" --case bad_hang \
        --source tests/selftest/bad_hang.c --assertions 0)"
    report noisy_qemu bad_hang "fail reason=hang" "$got"
}
noisy_qemu_check

# A kernel that stops before it prints the build record leaves the same empty
# transcript as a QEMU that never started. The controller stops this one
# itself, so the reason is a hang, and not a launch failure.
pre_build_hang_check() {
    local got
    ran=$((ran + 1))
    cp "$kernel_src" "$kernel_bak"
    kernel_mutated=1
    awk '{ if (!done && $0 ~ /ktest_build\(\);/) {
               print "    for (;;) __asm__ __volatile__(\"wfi\");";
               done = 1
           }
           print }' "$kernel_bak" > "$harness_tmp/kernel.c.hang"
    cp "$harness_tmp/kernel.c.hang" "$kernel_src"
    got="$(verdict_of --case bad_hang --source tests/selftest/bad_hang.c \
        --assertions 0)"
    cp "$kernel_bak" "$kernel_src"
    kernel_mutated=0
    report no_build_hang bad_hang "fail reason=hang" "$got"
}
pre_build_hang_check

check bad_no_completion "fail reason=no-completion" \
    --case bad_no_completion --source tests/selftest/bad_no_completion.c --assertions 1

check bad_wrong_count "fail reason=wrong-assertion-count" \
    --case bad_wrong_count --source tests/selftest/bad_wrong_count.c --assertions 2

check bad_unrelated_panic "fail reason=unrelated-panic" \
    --case bad_unrelated_panic --source tests/selftest/bad_unrelated_panic.c --assertions 1

# The transcript structure.
check bad_forged_end "fail reason=duplicate-record" \
    --case bad_forged_end --source tests/selftest/bad_forged_end.c --assertions 1

check bad_foreign_case "fail reason=wrong-case" \
    --case bad_foreign_case --source tests/selftest/bad_foreign_case.c --assertions 1

check bad_embedded_records "fail reason=out-of-order-record" \
    --case bad_embedded_records --source tests/selftest/bad_embedded_records.c --assertions 1

check bad_record_after_panic "fail reason=out-of-order-record" \
    --case bad_record_after_panic \
    --source tests/selftest/bad_record_after_panic.c --assertions 1 \
    --fault "declared probe fault"

# The idle contract and the negative-fault ordering.
check bad_idle_substring "fail reason=unrelated-panic" \
    --case bad_idle_substring --source tests/selftest/bad_idle_substring.c --assertions 1

check bad_idle_before_end "fail reason=out-of-order-record" \
    --case bad_idle_before_end --source tests/selftest/bad_idle_before_end.c --assertions 1

check bad_end_then_panic "fail reason=unrelated-panic" \
    --case bad_end_then_panic --source tests/selftest/bad_end_then_panic.c --assertions 1

check bad_hang_after_end "fail reason=no-idle" \
    --case bad_hang_after_end --source tests/selftest/bad_hang_after_end.c --assertions 1

check bad_fault_after_failed_assert "fail reason=assertion-failed" \
    --case bad_fault_after_failed_assert \
    --source tests/selftest/bad_fault_after_failed_assert.c --assertions 1 \
    --fault "declared probe fault"

# A declared fault after console text. The panic starts partway through the
# line, so the controller must still read its message.
check good_prefixed_fault "pass reason=ok" \
    --case good_prefixed_fault --source tests/selftest/good_prefixed_fault.c \
    --assertions 1 --fault "declared probe fault"

# The passing run that builds the image the stale check reuses.
check stale_probe "pass reason=ok" \
    --case stale_probe --source tests/selftest/stale_probe.c --assertions 1

# This test changes a kernel source. It runs the old image without rebuilding
# and expects "stale-build".
stale_check() {
    local got
    ran=$((ran + 1))
    cp "$kernel_src" "$kernel_bak"
    kernel_mutated=1
    printf '\n/* harness: stale probe */\n' >> "$kernel_src"
    got="$(verdict_of --case stale_probe --source tests/selftest/stale_probe.c \
        --assertions 1 --no-build)"
    cp "$kernel_bak" "$kernel_src"
    kernel_mutated=0
    report bad_stale_build stale_probe "fail reason=stale-build" "$got"
}
stale_check

# This test changes a case source. It runs the old image without rebuilding
# and expects "stale-build".
stale_case_check() {
    local got
    ran=$((ran + 1))
    cp "$stale_src" "$stale_bak"
    stale_mutated=1
    verdict_of --case stale_case --source tests/selftest/stale_case.c \
        --assertions 1 >/dev/null
    sed 's/KTEST_ASSERT(true)/KTEST_ASSERT(false)/' "$stale_bak" > "$stale_src"
    got="$(verdict_of --case stale_case --source tests/selftest/stale_case.c \
        --assertions 1 --no-build)"
    cp "$stale_bak" "$stale_src"
    stale_mutated=0
    report bad_stale_case stale_case "fail reason=stale-build" "$got"
}
stale_case_check

# This test changes a case-local header and runs the old image without
# rebuilding. The identity covers every header the compiler reads.
header_check() {
    local got
    ran=$((ran + 1))
    cp "$header_src" "$header_bak"
    header_mutated=1
    verdict_of --case header_case --source tests/selftest/header_case.c \
        --assertions 1 >/dev/null
    sed 's/CASE_VALUE 1/CASE_VALUE 0/' "$header_bak" > "$header_src"
    got="$(verdict_of --case header_case --source tests/selftest/header_case.c \
        --assertions 1 --no-build)"
    cp "$header_bak" "$header_src"
    header_mutated=0
    report bad_stale_header header_case "fail reason=stale-build" "$got"
}
header_check

# This test changes kernel.ld and runs the old image without rebuilding.
# The identity includes the linker script and the compiler dependencies.
linker_check() {
    local got
    ran=$((ran + 1))
    cp "$linker_src" "$linker_bak"
    linker_mutated=1
    verdict_of --case stale_probe --source tests/selftest/stale_probe.c \
        --assertions 1 >/dev/null
    printf '\n/* harness: stale linker */\n' >> "$linker_src"
    got="$(verdict_of --case stale_probe --source tests/selftest/stale_probe.c \
        --assertions 1 --no-build)"
    cp "$linker_bak" "$linker_src"
    linker_mutated=0
    report bad_stale_linker stale_probe "fail reason=stale-build" "$got"
}
linker_check

# The normal stale check, with no --no-build. Build a passing case, then select
# an older failing source under the same case name. The controller rebuilds, so
# the failing source runs and the case fails its assertion.
normal_stale_check() {
    local got fail_src="$harness_tmp/stale_probe_fail.c"
    ran=$((ran + 1))
    verdict_of --case stale_probe --source tests/selftest/stale_probe.c \
        --assertions 1 >/dev/null
    sed 's/KTEST_ASSERT(true)/KTEST_ASSERT(false)/' \
        "$root/tests/selftest/stale_probe.c" > "$fail_src"
    touch -t 200001010000 "$fail_src"
    got="$(verdict_of --case stale_probe --source "$fail_src" --assertions 1)"
    report bad_stale_normal stale_probe "fail reason=assertion-failed" "$got"
}
normal_stale_check

# A stale case-local header whose name holds a space. The compiler escapes the
# space in its dependency list, so the identity must parse the escaped name.
space_header_check() {
    local got
    ran=$((ran + 1))
    cp "$space_header_src" "$space_header_bak"
    space_header_mutated=1
    verdict_of --case space_header --source tests/selftest/space_header.c \
        --assertions 1 >/dev/null
    sed 's/SPACE_HEADER_VALUE 1/SPACE_HEADER_VALUE 0/' \
        "$space_header_bak" > "$space_header_src"
    got="$(verdict_of --case space_header --source tests/selftest/space_header.c \
        --assertions 1 --no-build)"
    cp "$space_header_bak" "$space_header_src"
    space_header_mutated=0
    report bad_stale_space_header space_header "fail reason=stale-build" "$got"
}
space_header_check

# A real -MF in CC. The compiler writes its rules to the caller's file, so the
# identity must own its output file. The identity stays correct on the build
# path and on the --no-build path.
mf_redirect_check() {
    local got sink="$harness_tmp/mf.d"
    cp "$probe_src" "$probe_bak"
    probe_mutated=1
    ran=$((ran + 1))
    got="$(verdict_cc "$base_cc -MF $sink" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1)"
    report mf_redirect_probe stale_probe "pass reason=ok" "$got"
    ran=$((ran + 1))
    sed 's/KTEST_ASSERT(true)/KTEST_ASSERT(false)/' "$probe_bak" > "$probe_src"
    got="$(verdict_cc "$base_cc -MF $sink" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1 --no-build)"
    report mf_redirect_stale stale_probe "fail reason=stale-build" "$got"
    ran=$((ran + 1))
    got="$(verdict_cc "$base_cc -MF $sink" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1)"
    report mf_redirect_normal stale_probe "fail reason=assertion-failed" "$got"
    cp "$probe_bak" "$probe_src"
    probe_mutated=0
}
mf_redirect_check

# A compiler that exits zero and lists no dependencies. The identity must fail
# on both the build path and the --no-build path. It must never accept an empty
# list.
empty_deps_check() {
    local got wrapper="$harness_tmp/empty-deps-clang"
    cp "$root/tests/selftest/empty-deps-clang" "$wrapper"
    chmod +x "$wrapper"
    ran=$((ran + 1))
    got="$(verdict_cc "$wrapper" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1)"
    report bad_empty_deps stale_probe "fail reason=build-identity" "$got"
    ran=$((ran + 1))
    got="$(verdict_cc "$wrapper" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1 --no-build)"
    report bad_empty_deps_nobuild stale_probe "fail reason=build-identity" "$got"
}
empty_deps_check

# A case-local header whose name holds a dollar. The compiler escapes the
# dollar as "$$". A readable decoy with the doubled name sits beside the
# real header. Only the real header changes, so the identity must detect it.
dollar_header_check() {
    local got
    cp "$dollar_hdr" "$dollar_bak"
    dollar_mutated=1
    ran=$((ran + 1))
    verdict_of --case dollar_header --source tests/selftest/dollar_header.c \
        --assertions 1 >/dev/null
    sed 's/DOLLAR_VALUE 1/DOLLAR_VALUE 0/' "$dollar_bak" > "$dollar_hdr"
    got="$(verdict_of --case dollar_header \
        --source tests/selftest/dollar_header.c --assertions 1 --no-build)"
    cp "$dollar_bak" "$dollar_hdr"
    dollar_mutated=0
    report bad_stale_dollar_header dollar_header "fail reason=stale-build" "$got"
}
dollar_header_check

# A BUILD override reaches the kernel recipe without a named goal. The recipe
# must stop the build when its identity is empty.
guard_check() {
    local wrapper="$harness_tmp/no-deps-clang" out rc
    cp "$root/tests/selftest/no-deps-clang" "$wrapper"
    chmod +x "$wrapper"
    ran=$((ran + 1))
    out="$(make -C "$root" BUILD=probe-build probe-build/kernel.elf \
        CC="$wrapper" 2>&1)"
    rc=$?
    rm -rf "$root/probe-build"
    if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'build identity is empty'; then
        printf 'self-test %-24s %s\n' bad_build_override "exit $rc, identity error printed"
    else
        printf 'self-test %-24s FAILED\n' bad_build_override
        printf '    expected a non-zero exit with the identity error\n'
        printf '    got      exit %s: %s\n' "$rc" "$out"
        failures=$((failures + 1))
    fi
}
guard_check

# Two panic events on one line. The printed prefix precedes the real panic on
# the same line, so the parser must count both.
check real_second_panic "fail reason=multiple-panics" \
    --case real_second_panic --source tests/selftest/real_second_panic.c \
    --assertions 1 --fault "declared probe fault"

# Two panic events on separate lines.
check bad_two_panics "fail reason=multiple-panics" \
    --case bad_two_panics --source tests/selftest/bad_two_panics.c \
    --assertions 1 --fault "declared probe fault"

# The bare PANIC token without the file and line fields is ordinary output.
check ordinary_panic "pass reason=ok" \
    --case ordinary_panic --source tests/selftest/ordinary_panic.c --assertions 1

# A real PANIC after a #line with a colon in the file name. The file field may
# hold a colon, so the controller must still find the declared fault and pass.
check colon_panic "pass reason=ok" \
    --case colon_panic --source tests/selftest/colon_panic.c \
    --assertions 1 --fault "declared probe fault"

# A compiler command that carries an argument. The identity must run it the way
# make does, so the build and the identity both succeed. A later assertion
# change with --no-build must still fail the identity.
cc_args_check() {
    local got
    cp "$probe_src" "$probe_bak"
    probe_mutated=1
    ran=$((ran + 1))
    got="$(verdict_cc "$base_cc -Qunused-arguments" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1)"
    report cc_args_probe stale_probe "pass reason=ok" "$got"
    ran=$((ran + 1))
    sed 's/KTEST_ASSERT(true)/KTEST_ASSERT(false)/' "$probe_bak" > "$probe_src"
    got="$(verdict_cc "$base_cc -Qunused-arguments" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1 --no-build)"
    cp "$probe_bak" "$probe_src"
    probe_mutated=0
    report cc_args_stale stale_probe "fail reason=stale-build" "$got"
}
cc_args_check

# A dependency scan that fails while the compilation succeeds. The controller
# must stop with the diagnostic and never compare a partial identity.
deps_scan_check() {
    local got wrapper="$harness_tmp/no-deps-clang"
    ran=$((ran + 1))
    cp "$root/tests/selftest/no-deps-clang" "$wrapper"
    chmod +x "$wrapper"
    got="$(verdict_cc "$wrapper" --case stale_probe \
        --source tests/selftest/stale_probe.c --assertions 1)"
    report bad_deps_scan stale_probe "fail reason=build-identity" "$got"
}
deps_scan_check

# This check runs a fixture with a compiler command that includes an argument. The
# fixture must split KTEST_BASE_CC the way the controller does: plain words
# with globbing off. The fixture keeps its own arguments separate.
# A quoted value would select one program path, so compilation would fail to start.
fixture_cc_args_check() {
    local fixture="$harness_tmp/no-deps-clang" src="$harness_tmp/fixture-args.c"
    local obj="$harness_tmp/fixture-args.o" out rc
    cp "$root/tests/selftest/no-deps-clang" "$fixture"
    chmod +x "$fixture"
    printf 'int fixture_args_probe;\n' > "$src"
    ran=$((ran + 1))
    out="$(KTEST_BASE_CC="$base_cc -Qunused-arguments" \
        "$fixture" -c "$src" -o "$obj" 2>&1)"
    rc=$?
    if [ "$rc" -eq 0 ] && [ -f "$obj" ]; then
        printf 'self-test %-24s %s\n' fixture_cc_args "exit 0, compiled through KTEST_BASE_CC"
    else
        printf 'self-test %-24s FAILED\n' fixture_cc_args
        printf '    expected the fixture to compile through KTEST_BASE_CC\n'
        printf '    got      exit %s: %s\n' "$rc" "$out"
        failures=$((failures + 1))
    fi
}
fixture_cc_args_check

# manifest_check LABEL ROW WANT_STATUS WANT_TEXT CONTROLLER_ARGS...
# ROW replaces the manifest for one controller run, and printf expands its
# escapes. The check wants that exit status and that text in the output.
manifest_check() {
    local label=$1 row=$2 want_rc=$3 want_text=$4 out rc
    shift 4
    ran=$((ran + 1))
    cp "$manifest_src" "$manifest_bak"
    manifest_mutated=1
    printf '%b' "$row" > "$manifest_src"
    out="$(bash "$ctrl" "$@" 2>&1)"
    rc=$?
    cp "$manifest_bak" "$manifest_src"
    manifest_mutated=0
    if [ "$rc" -eq "$want_rc" ] && printf '%s\n' "$out" | grep -qF -e "$want_text"; then
        printf 'self-test %-24s %s\n' "$label" "exit $rc, $want_text"
    else
        printf 'self-test %-24s FAILED\n' "$label"
        printf '    expected exit %s with: %s\n' "$want_rc" "$want_text"
        printf '    got      exit %s: %s\n' "$rc" "$out"
        failures=$((failures + 1))
    fi
}

# An editor can save the last row with no final newline. That row must run.
manifest_check manifest_no_newline \
    'ordinary_panic\t1\ttests/selftest/ordinary_panic.c\t1\t1\t-\t-' \
    0 'result: pass (1 cases)' --stage 1
# A row with spaces for tabs must stop the run. It must never skip in silence.
manifest_check manifest_spaces \
    'ordinary_panic 1 tests/selftest/ordinary_panic.c 1 1 - -\n' \
    2 'needs tab-separated fields' --stage 1
manifest_check manifest_one_space \
    'ordinary_panic\t1 tests/selftest/ordinary_panic.c\t1\t1\t-\t-\n' \
    2 'needs tab-separated fields' --stage 1

if [ -f "$root/shell.c" ]; then
    check bad_negative_no_completion "fail reason=no-completion" \
        --case bad_negative_no_completion \
        --source tests/selftest/bad_negative_no_completion.c --assertions 1 \
        --fault "unexpected syscall a3=00000063"

    check good_negative "pass reason=ok" \
        --case good_negative --source tests/selftest/good_negative.c \
        --assertions 1 --fault "out of memory"

    # The same panic from the other cause: a count whose byte size wraps.
    check good_wrap_negative "pass reason=ok" \
        --case good_wrap_negative \
        --source tests/selftest/good_wrap_negative.c \
        --assertions 1 --fault "out of memory"

    # The idle panic follows console text on the same line.
    check idle_after_text "pass reason=ok" \
        --case idle_after_text --source tests/selftest/idle_after_text.c --assertions 1

    # Console input through the production path.
    check getchar_probe "pass reason=ok" \
        --case getchar_probe --source tests/selftest/getchar_probe.c \
        --assertions 1 --input tests/selftest/getchar_probe.input

    check bad_getchar "fail reason=no-completion" \
        --case bad_getchar --source tests/selftest/bad_getchar.c \
        --assertions 1 --input tests/selftest/missing.input

    # The two persistence checks read disk/hello.txt from the image. They are
    # a stage 4 requirement. A tree that has shell.c and no disk/hello.txt is
    # the Lab 3 state. It carries no file to persist, so the script skips the
    # checks there. Skipping beats running them and failing. A tree with another
    # disk/*.txt has a disk but not this seed, so the persistence checks skip
    # and the disk-rule checks stay off.
    if has_persistence_seed; then
        check good_persistence "pass reason=ok" \
            --case good_persistence --source tests/selftest/good_persistence.c \
            --assertions 2 --boots 2

        # The disk does not survive the reboot, so the persistence case must fail.
        persistence_reset_check() {
            local got wrapper="$harness_tmp/reset-disk-qemu.py"
            ran=$((ran + 1))
            cp "$root/tests/selftest/reset-disk-qemu.py" "$wrapper"
            chmod +x "$wrapper"
            got="$(verdict_qemu "$wrapper" --case good_persistence \
                --source tests/selftest/good_persistence.c --assertions 2 --boots 2)"
            report bad_persistence_reset good_persistence "fail reason=assertion-failed" "$got"
        }
        persistence_reset_check
    else
        echo "skip    good_persistence   (needs the stage 4 file, disk/hello.txt)"
        echo "skip    bad_persistence_reset (needs the stage 4 file, disk/hello.txt)"

        # The Lab 3 state: shell.c is present and disk/ holds no .txt file.
        # The selected stage alone decides what runs. A stage 3 case must boot
        # and pass here, and stage 4 must stop with the clear disk error. Both
        # paths are cheap: the stage 4 run exits before it boots a case, and
        # the stage 3 run boots one case. This pins the rule that a stage 4
        # requirement never fails a stage 3 tree.
        stage3_disk_check() {
            local got out rc
            ran=$((ran + 1))
            got="$(verdict_of --case stage3_user_app \
                --source tests/cases/stage3_user_app.c --assertions 4)"
            report disk_stage3_passes stage3_user_app "pass reason=ok" "$got"

            ran=$((ran + 1))
            out="$(bash "$ctrl" --stage 4 2>&1)"
            rc=$?
            if [ "$rc" -eq 2 ] && \
                printf '%s\n' "$out" | grep -q 'cannot build the test disk image'; then
                printf 'self-test %-24s %s\n' disk_stage4_errors \
                    "exit $rc, missing-disk error printed"
            else
                printf 'self-test %-24s FAILED\n' disk_stage4_errors
                printf '    expected exit 2 with the missing-disk error\n'
                printf '    got      exit %s: %s\n' "$rc" "$out"
                failures=$((failures + 1))
            fi

            # A single stage 4 case needs the disk files too, also when its row
            # is the last one and has no final newline.
            manifest_check disk_stage4_last_row \
                'stage4_fs\t4\ttests/cases/stage4_fs.c\t6\t1\t-\t-' \
                2 'cannot build the test disk image' \
                --case stage4_fs --source tests/cases/stage4_fs.c --assertions 6
        }
        if ! has_disk_sources; then stage3_disk_check; fi
    fi
else
    echo "skip    bad_negative_no_completion (runs once shell.c exists, Lab 3)"
    echo "skip    good_negative      (runs once shell.c exists, Lab 3)"
    echo "skip    good_wrap_negative (runs once shell.c exists, Lab 3)"
    echo "skip    idle_after_text    (runs once shell.c exists, Lab 3)"
    echo "skip    good_persistence   (runs once shell.c exists and disk/hello.txt is present, Lab 4)"
    echo "skip    getchar_probe      (runs once shell.c exists, Lab 3)"
    echo "skip    bad_getchar        (runs once shell.c exists, Lab 3)"
    echo "skip    bad_persistence_reset (runs once shell.c exists and disk/hello.txt is present, Lab 4)"
fi

echo
if [ "$failures" -eq 0 ]; then
    echo "self-tests: pass ($ran checks)"
    exit 0
fi
echo "self-tests: fail ($failures of $ran checks)"
exit 1
