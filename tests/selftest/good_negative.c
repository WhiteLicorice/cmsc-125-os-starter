/* SPDX-License-Identifier: MIT
 *
 * Self-test fixture: an intended negative fault.
 *
 * The case records completion before its declared fault. The controller must
 * accept the panic only after it validates that completion record.
 */
#include "assert.h"
#include "kernel.h"

paddr_t alloc_pages(uint32_t n);
extern char __free_ram[], __free_ram_end[];

void ktest_main(void) {
    ktest_begin("good_negative");
    KTEST_ASSERT(PAGE_SIZE == 4096);
    ktest_end("good_negative");

    /* One page more than the whole free region holds, at any region size. The
     * count check must stop the kernel without touching the page past the
     * end. */
    alloc_pages((__free_ram_end - __free_ram) / PAGE_SIZE + 1);
}
