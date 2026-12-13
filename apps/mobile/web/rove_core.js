"use strict";
let roveWasm;
let roveInitialization;
globalThis.roveCoreOpen = async () => {
  if (!roveWasm) {
    roveInitialization ??= (async () => {
    const response = await fetch(new URL("rove_core.wasm", document.baseURI));
    if (!response.ok) throw new Error("Rust client core unavailable");
    const module = await WebAssembly.instantiate(await response.arrayBuffer(), {});
    const exports = module.instance.exports;
    if (exports.rove_abi_version() !== 1) throw new Error("Rust client ABI mismatch");
    return exports;
    })();
    try { roveWasm = await roveInitialization; }
    catch (error) { roveInitialization = null; throw error; }
  }
  const handle = roveWasm.rove_client_open();
  if (!handle) throw new Error("Client capacity reached");
  return handle;
};
globalThis.roveCoreApply = (handle, input) => {
  const bytes = new TextEncoder().encode(input);
  if (bytes.length > 2097152) throw new Error("Client frame exceeds 2 MiB");
  const pointer = roveWasm.rove_alloc(bytes.length);
  if (!pointer) throw new Error("Client allocation failed");
  new Uint8Array(roveWasm.memory.buffer, pointer, bytes.length).set(bytes);
  roveWasm.rove_web_apply(handle, pointer, bytes.length);
  return new TextDecoder().decode(new Uint8Array(roveWasm.memory.buffer, roveWasm.rove_result_ptr(), roveWasm.rove_result_len()));
};
globalThis.roveCoreClose = handle => roveWasm?.rove_client_close(handle);
