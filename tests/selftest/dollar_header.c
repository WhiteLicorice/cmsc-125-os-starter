/* SPDX-License-Identifier: MIT
 *
 * Self-test fixture: a case with a case-local header whose name holds a dollar.
 *
 * The compiler escapes the dollar as "$$" in its dependency list. A second
 * readable file named "dollar$$name.h" sits beside the real header as a
 * decoy. The self-test changes only the real header, runs the old image with
 * --no-build, and expects "stale-build". The identity must use the dependency
 * path the compiler reports.
 */
#include "assert.h"
#include "dollar$name.h"

void ktest_main(void) {
    ktest_begin("dollar_header");
    KTEST_ASSERT(DOLLAR_VALUE);
    ktest_end("dollar_header");
}
