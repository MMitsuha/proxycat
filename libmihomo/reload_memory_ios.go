//go:build ios && cgo

package libmihomo

/*
#include <TargetConditionals.h>
#include <stdint.h>
#include <os/proc.h>

static int64_t reload_available_memory(void) {
#if TARGET_OS_SIMULATOR
	// Simulator has no device jetsam budget.
	return -1;
#else
	return (int64_t)os_proc_available_memory();
#endif
}
*/
import "C"

// readSystemHeadroom samples the extension's current dirty-memory allowance.
// A device reporting zero has exhausted its allowance.
func readSystemHeadroom() int64 {
	return int64(C.reload_available_memory())
}
