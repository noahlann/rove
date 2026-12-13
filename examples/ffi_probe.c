#include "rove.h"
#include <stdio.h>
#include <string.h>

int main(void) {
  const char *batch =
      "{\"snapshot\":{\"id\":\"ffi-probe\",\"machine_id\":\"local\","
      "\"project\":\"rove\",\"agent\":\"fixture\",\"runtime_epoch\":\"epoch-1\","
      "\"last_seq\":\"0\",\"phase\":\"running\",\"pending\":null,"
      "\"capabilities\":{\"prompt\":false,\"steer\":false,\"approve\":false,"
      "\"answer\":false,\"interrupt\":false,\"terminal\":false,\"attach\":false,\"resume\":false},"
      "\"output\":{\"chunks\":[],\"bytes\":0}},"
      "\"events\":[{\"sequence\":\"1\",\"session_id\":\"ffi-probe\","
      "\"runtime_epoch\":\"epoch-1\",\"recorded_at_ms\":0,"
      "\"payload\":{\"type\":\"output_delta\",\"text\":\"hello \\u4e16\\u754c\"}}]}";
  if (rove_abi_version() != 1) {
    fputs("Unsupported Rove ABI\n", stderr);
    return 1;
  }
  RoveBuffer output = rove_project_json((const uint8_t *)batch, strlen(batch));
  int status = output.status;
  fwrite(output.data, 1, output.len, status ? stderr : stdout);
  fputc('\n', status ? stderr : stdout);
  rove_free_buffer(output.data, output.len);
  return status ? 1 : 0;
}
