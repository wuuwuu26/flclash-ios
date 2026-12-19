// C ABI of the statically linked Concord core (concord/bins/ios). The extension and the
// Runner both link libconcord_ios.a; the Runner uses it for the in-app core.
#ifndef CONCORD_FFI_H
#define CONCORD_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Starts the core once per process. 0 when it runs, -1 when it could not start.
int32_t concord_start(void);

typedef bool (*ConcordDeliver)(void *context, const uint8_t *data, size_t len);
typedef void (*ConcordRelease)(void *context);

// Opens a JSON-RPC session whose messages are delivered on a core thread.
uint64_t concord_open_callback(ConcordDeliver deliver, void *context,
                               ConcordRelease release);
// Copies one complete JSON-RPC message onto a session. 1 when the session exists.
int32_t concord_send(uint64_t session, const uint8_t *data, size_t len);
void concord_close(uint64_t session);

// A packet channel the NetworkExtension pumps packets through. `tun.start` names the
// handle as {"source": {"kind": "channel", "handle": H}}.
uint64_t concord_ios_packet_channel_open(void);
int32_t concord_ios_packet_write(uint64_t handle, const uint8_t *data, size_t len);
int32_t concord_ios_packet_read(uint64_t handle, uint8_t *buf, size_t cap);
void concord_ios_packet_channel_close(uint64_t handle);
// The descriptor the extension polls for packets the stack wrote, or -1.
int32_t concord_ios_packet_channel_wake_fd(uint64_t handle);
// Copies the last start failure's message into buffer, returning its length.
size_t concord_ios_last_error(uint8_t *buffer, size_t capacity);

#ifdef __cplusplus
}
#endif

#endif /* CONCORD_FFI_H */
