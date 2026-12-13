#ifndef ROVE_H
#define ROVE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
  uint8_t *data;
  size_t len;
  int32_t status;
} RoveBuffer;

uint32_t rove_abi_version(void);
/* Borrow input for this call. Release returned bytes exactly once below. */
RoveBuffer rove_project_json(const uint8_t *data, size_t len);
void rove_free_buffer(uint8_t *data, size_t len);
uint32_t rove_client_open(void);
void rove_client_close(uint32_t handle);
RoveBuffer rove_client_apply(uint32_t handle, const uint8_t *data, size_t len);

#ifdef __cplusplus
}
#endif
#endif
