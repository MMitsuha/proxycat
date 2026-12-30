#ifndef PROXYCAT_CORE_H
#define PROXYCAT_CORE_H
#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct { uint8_t *data; size_t len; } PcBytes;
// The operation name is NUL-terminated. Payload and response are UTF-8 JSON.
// Nonzero status returns a UTF-8 error instead. Free every result exactly once.
int32_t pc_call(const char *op, const uint8_t *payload, size_t len, PcBytes *out);
void pc_bytes_free(PcBytes result);

// Ingress is copied before return. The output bytes live for the duration of
// the callback. A different generation can never receive a previous run's IP.
typedef void (*PcWritePacket)(uint64_t generation, const uint8_t *packet, size_t len);
int32_t pc_start_flow(uint64_t generation, PcWritePacket write_ip, PcBytes *out);
bool pc_ingest(uint64_t generation, const uint8_t *packet, size_t len);
void pc_stop(void);

#ifdef __cplusplus
}
#endif
#endif
