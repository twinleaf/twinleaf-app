/* SPDX-License-Identifier: Apache-2.0 */

#ifndef TWINLEAF_CORE_H
#define TWINLEAF_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TwinleafRuntime TwinleafRuntime;

/* kind: 0 = JSON event, 1 = binary plot frame, 2 = binary typed event,
   3 = publish frame of a shared session (see tio-bridge/src/remote.rs). */
typedef void (*TwinleafEventCallback)(
    uint32_t kind,
    const uint8_t *data,
    size_t len,
    uintptr_t context
);

/* tag: 1 = bool, 2 = string, 3 = double, 4 = int, 5 = uint;
   any other value means no argument. Only the field matching the tag
   is read. */
typedef struct TwinleafRpcArg {
    uint8_t tag;
    uint8_t bool_value;
    int64_t int_value;
    uint64_t uint_value;
    double double_value;
    const char *string_value;
} TwinleafRpcArg;

TwinleafRuntime *twinleaf_runtime_create(TwinleafEventCallback callback, uintptr_t context);
void twinleaf_runtime_destroy(TwinleafRuntime *runtime);
/* Start (active != 0) or stop live device discovery. While active, the
   runtime pushes a deviceList event whenever the set of reachable devices
   changes; include_all also surfaces unrecognized serial ports. */
void twinleaf_runtime_set_discovery(
    TwinleafRuntime *runtime,
    uint8_t active,
    uint8_t include_all
);
void twinleaf_runtime_connect(
    TwinleafRuntime *runtime,
    const char *url,
    const char *route,
    const char *log_path
);
void twinleaf_runtime_open_log(TwinleafRuntime *runtime, const char *path);
/* format: 1 = HDF5, any other value = CSV. */
void twinleaf_runtime_export_log(
    TwinleafRuntime *runtime,
    const char *request_id,
    const char *source_path,
    const char *output_path,
    uint8_t format
);
void twinleaf_runtime_disconnect(TwinleafRuntime *runtime);
void twinleaf_runtime_check_upgrade(TwinleafRuntime *runtime);
void twinleaf_runtime_perform_upgrade(TwinleafRuntime *runtime, const char *route);
void twinleaf_runtime_set_logging(
    TwinleafRuntime *runtime,
    uint8_t enabled,
    const char *log_path
);
void twinleaf_runtime_set_playback(TwinleafRuntime *runtime, double position);
void twinleaf_runtime_copy_view_data(
    TwinleafRuntime *runtime,
    const char *request_id,
    size_t pane_id,
    uint8_t has_viewport_end,
    double viewport_end
);
/* json is a serialized ClientCommand (see tio-bridge). Returns false if the
   pointer is null or the payload does not parse as a known command. */
bool twinleaf_runtime_send_command_json(TwinleafRuntime *runtime, const char *json);
/* Whole packets, in wire form, of the shared session a remote session (the
   connectRemote command) is viewing. */
void twinleaf_runtime_remote_ingest(TwinleafRuntime *runtime, const uint8_t *data, size_t len);
void twinleaf_runtime_call_rpc(
    TwinleafRuntime *runtime,
    const char *request_id,
    const char *route,
    const char *name,
    const char *arg_json
);
void twinleaf_runtime_call_rpc_value(
    TwinleafRuntime *runtime,
    const char *request_id,
    const char *route,
    const char *name,
    const TwinleafRpcArg *arg
);

/* What an editor needs to know about the text of a signal graph, as JSON:
   how to colour it, what is wrong with it, the graph it describes and where
   each node is written. Needs no runtime. Offsets count UTF-16 code units.

   streams is what the session's sensors have to read, as the JSON of a list
   of {"route": "/0", "name": "field", "rate": 1000, "columns": [{"name":
   "x", "unit": "nT"}]}. A source then takes from its stream whatever it
   does not state, so `source a = field` checks. Null means there is no
   device to ask, and a source must state its own rate and channels.

   Free the result with twinleaf_string_free. Null if text is null or not
   UTF-8. */
char *twinleaf_spec_outline(const char *text, const char *streams);

/* The clients of the proxy this process hosts that are not this process, as
   the JSON of a list of {"name": "tio", "pid": 1234, "peer":
   "127.0.0.1:50000", "target": "default"}, where a field the client did not
   give is null. Null if this process hosts no proxy. Free the result with
   twinleaf_string_free. */
char *twinleaf_app_proxy_outside_clients(void);
void twinleaf_string_free(char *text);

#ifdef __cplusplus
}
#endif

#endif
