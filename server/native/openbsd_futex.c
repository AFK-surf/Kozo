#include <stdint.h>
#include <time.h>
#include <sys/futex.h>

// OpenBSD 8.0 can match a wake to a different process at the same virtual
// address (sys/kern/sys_futex.c before 1.27). Two copies of the same non-PIE
// executable have their static locks at exactly the same addresses.
//
// The direct futex calls linked into Kozo come from the Rust runtime and
// synchronize threads within one process. Keep both ends private. LLD's
// --wrap leaves calls inside shared libraries and our file locks alone.
extern __typeof__(futex) __real_futex;

int __wrap_futex(volatile uint32_t *addr, int op, int val,
                 const struct timespec *timeout, volatile uint32_t *addr2)
{
    return __real_futex(addr, op | FUTEX_PRIVATE_FLAG, val, timeout, addr2);
}
