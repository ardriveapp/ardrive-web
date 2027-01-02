/**
 * Lazy Script Loader
 *
 * Loads JS scripts on-demand instead of at page load.
 * Scripts are loaded once and cached — subsequent calls return immediately.
 */
(function() {
  'use strict';

  const _loaded = {};
  const _loading = {};

  /**
   * Load a script by URL. Returns a Promise that resolves when loaded.
   * Subsequent calls for the same URL return immediately.
   */
  function loadScript(url) {
    if (_loaded[url]) return Promise.resolve();
    if (_loading[url]) return _loading[url];

    _loading[url] = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = url;
      script.onload = () => {
        _loaded[url] = true;
        delete _loading[url];
        resolve();
      };
      script.onerror = () => {
        delete _loading[url];
        reject(new Error('Failed to load: ' + url));
      };
      document.head.appendChild(script);
    });

    return _loading[url];
  }

  /**
   * Load a UMD script so that it sets its global. A UMD bundle registers
   * itself as an AMD module instead, setting no global, whenever require.js is
   * on the page, as it is in debug builds and under `flutter test`; clearing
   * define/require across the load forces the global branch.
   *
   * Loads can overlap (the EML bundles, PST, the wallet), so the real values
   * are saved by the first and put back by the last. When each saved its own
   * copy, the second saved the undefined the first had set, and the page was
   * left without them.
   */
  let _amdHidden = 0;
  let _savedDefine;
  let _savedRequire;

  async function loadGlobalScript(url) {
    if (_amdHidden++ === 0) {
      _savedDefine = window.define;
      _savedRequire = window.require;
      window.define = undefined;
      window.require = undefined;
    }
    try {
      await loadScript(url);
    } finally {
      if (--_amdHidden === 0) {
        window.define = _savedDefine;
        window.require = _savedRequire;
        _savedDefine = undefined;
        _savedRequire = undefined;
      }
    }
  }

  /**
   * Load an ES module by URL and expose its exports on window.
   */
  function loadModule(url, exportMap) {
    if (_loaded[url]) return Promise.resolve();
    if (_loading[url]) return _loading[url];

    _loading[url] = import(url).then((module) => {
      if (exportMap) {
        for (const [windowKey, moduleKey] of Object.entries(exportMap)) {
          const value = module[moduleKey] || module.default?.[moduleKey];
          if (value === undefined) {
            throw new Error('Missing export: ' + moduleKey + ' from ' + url);
          }
          window[windowKey] = value;
        }
      }
      _loaded[url] = true;
    }).catch((error) => {
      // Allow retry on next call
      throw error;
    }).finally(() => {
      delete _loading[url];
    });

    return _loading[url];
  }

  /**
   * Load Turbo SDK (17 MB) — only when uploads/payments are needed.
   */
  async function loadTurboSDK() {
    if (window.TurboSDKLoaded) return;

    await loadModule('./turbo-sdk.bundle.min.js', {
      'TurboFactory': 'TurboFactory',
      'ARToTokenAmount': 'ARToTokenAmount',
      'ARIOToTokenAmount': 'ARIOToTokenAmount',
      'ETHToTokenAmount': 'ETHToTokenAmount',
      'SOLToTokenAmount': 'SOLToTokenAmount',
      'POLToTokenAmount': 'POLToTokenAmount',
      'ArconnectSigner': 'ArconnectSigner',
      'InjectedEthereumSigner': 'InjectedEthereumSigner',
      'tokenToBaseMap': 'tokenToBaseMap',
    });

    window.TurboSDKLoaded = true;
    console.log('Turbo SDK lazy-loaded successfully');
  }

  /**
   * Load ARIO SDK (435 KB) — only when token balance/ARIO features needed.
   */
  async function loadArioSDK() {
    await loadScript('./js/ario_sdk.min.js');
    console.log('ARIO SDK lazy-loaded');
  }

  /**
   * Load EML parser (704 KB) — only when viewing .eml files.
   */
  async function loadEmlParser() {
    await loadGlobalScript('./js/js-base64.min.js');
    await loadGlobalScript('./js/eml-parse-js.min.js');
    await loadScript('./js/eml_parser.js');
    console.log('EML parser lazy-loaded');
  }

  /**
   * Load PST library (319 KB) — only when PST features accessed.
   */
  async function loadPst() {
    await loadGlobalScript('./js/pst.min.js');
    console.log('PST library lazy-loaded');
  }

  /**
   * Load Arweave wallet generator (693 KB) — only for wallet generation.
   * Must temporarily unset define/require to prevent CommonJS detection
   * conflict with dart2js/requirejs.
   */
  async function loadArweaveWallet() {
    if (window.ArweaveWallet) {
      console.log('Arweave wallet already loaded');
      return;
    }

    console.log('[LazyLoader] Loading arweave-wallet.js...');
    console.log('[LazyLoader] window.define exists:', typeof window.define !== 'undefined');
    console.log('[LazyLoader] window.require exists:', typeof window.require !== 'undefined');

    await loadGlobalScript('./js/arweave-wallet.js');

    if (window.ArweaveWallet) {
      console.log('[LazyLoader] ArweaveWallet loaded successfully, has generateJWKStringFromMnemonic:', typeof window.ArweaveWallet.generateJWKStringFromMnemonic);
    } else {
      console.error('[LazyLoader] FAILED: arweave-wallet.js loaded but window.ArweaveWallet is', typeof window.ArweaveWallet);
    }
  }

  /**
   * Load Argon2id (hash-wasm 4.12.0, 29 KB) — only to open or publish a
   * private page with a password. Sets window.hashwasm.
   */
  async function loadArgon2() {
    if (window.hashwasm && window.hashwasm.argon2id) return;
    await loadGlobalScript('./js/hash-wasm/argon2.umd.min.js');
  }

  /**
   * Argon2id (hash-wasm's options; the output is always bytes) in a worker,
   * so the page keeps drawing while it runs. Where a worker can't start (or
   * its script can't load), it runs on the page as before.
   */
  let _argon2Worker;
  let _argon2NextId = 0;
  const _argon2Pending = new Map();

  function _startArgon2Worker() {
    const worker = new Worker('./js/argon2_worker.js');
    worker.onmessage = (event) => {
      const { id, out, error } = event.data;
      const pending = _argon2Pending.get(id);
      if (!pending) return;
      _argon2Pending.delete(id);
      if (error) pending.reject(new Error(error));
      else pending.resolve(out);
    };
    worker.onerror = (event) => {
      // The worker is gone: what it held is run on the page.
      if (event && event.preventDefault) event.preventDefault();
      _argon2Worker = null;
      const stranded = Array.from(_argon2Pending.values());
      _argon2Pending.clear();
      for (const pending of stranded) pending.fallback();
    };
    return worker;
  }

  async function _argon2idOnPage(options) {
    await loadArgon2();
    return window.hashwasm.argon2id(Object.assign({}, options, {
      outputType: 'binary',
    }));
  }

  function argon2id(options) {
    if (typeof Worker === 'undefined' || _argon2Worker === null) {
      return _argon2idOnPage(options);
    }
    try {
      if (!_argon2Worker) _argon2Worker = _startArgon2Worker();
    } catch (_) {
      _argon2Worker = null;
      return _argon2idOnPage(options);
    }
    return new Promise((resolve, reject) => {
      const id = _argon2NextId++;
      _argon2Pending.set(id, {
        resolve,
        reject,
        fallback: () => _argon2idOnPage(options).then(resolve, reject),
      });
      _argon2Worker.postMessage({ id, options });
    });
  }

  window.LazyLoader = {
    loadScript,
    loadGlobalScript,
    loadModule,
    loadTurboSDK,
    loadArioSDK,
    loadEmlParser,
    loadPst,
    loadArweaveWallet,
    loadArgon2,
    argon2id,
  };
})();
