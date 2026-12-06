/**
 * Argon2id off the page's thread, so a password check doesn't freeze the
 * page (0.2 s on a laptop, over a second on a slow phone). Started by
 * LazyLoader.argon2id; one hash per message.
 */
/* global hashwasm */
importScripts('./hash-wasm/argon2.umd.min.js');

self.onmessage = async (event) => {
  const { id, options } = event.data;
  try {
    const out = await hashwasm.argon2id(Object.assign({}, options, {
      outputType: 'binary',
    }));
    self.postMessage({ id, out }, [out.buffer]);
  } catch (error) {
    self.postMessage({ id, error: String(error) });
  }
};
