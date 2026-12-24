// Argon2id for the unlock page, off the main thread: the page stays responsive,
// and the service worker never sees a password. A dedicated worker, one
// derivation per message.
//
//   page -> worker  { id, password: Uint8Array (NFC UTF-8), salt: Uint8Array, m, t, p }
//   worker -> page  { id, ok: true, key: Uint8Array (32 bytes) }
//                   { id, ok: false, error: string }
//
// The parameters are checked against the reader bounds again here, so a page
// that was fooled cannot make the worker allocate more than they allow.
importScripts('core.js', 'argon2.umd.min.js');

(function () {
  'use strict';
  const core = self.PrivateAppCore;
  const argon2 = core.argon2idWith(self.hashwasm);

  self.onmessage = async (e) => {
    const { id, password, salt, m, t, p } = e.data || {};
    try {
      core.checkArgon2Params({ m, t, p });
      if (!(password instanceof Uint8Array) || password.length === 0) throw new Error('a password is at least one character');
      if (!(salt instanceof Uint8Array) || salt.length < core.ARGON2_BOUNDS.saltBytes[0] || salt.length > core.ARGON2_BOUNDS.saltBytes[1]) {
        throw new Error('a slot salt is 16 to 64 bytes');
      }
      const key = new Uint8Array(await argon2({ password, salt, m, t, p }));
      password.fill(0);
      self.postMessage({ id, ok: true, key }, [key.buffer]);
    } catch (err) {
      self.postMessage({ id, ok: false, error: String((err && err.message) || err) });
    }
  };
})();
