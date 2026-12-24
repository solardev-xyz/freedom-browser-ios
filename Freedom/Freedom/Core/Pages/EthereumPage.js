/**
 * `window.ethereum`, for a page's own world, as the desktop's
 * `webview-preload-ethereum-inject.js` has it.
 *
 * A function of what the wallet is called (EIP-6963), which the app calls.
 * Whose request it is, the app knows by itself, and it answers every one.
 */
(function (info) {
  const parse = JSON.parse;
  const waiting = new Map();
  const listeners = { connect: [], disconnect: [], chainChanged: [], accountsChanged: [], message: [] };
  const state = { chainId: null, accounts: [], isConnected: false };
  // Anywhere, so that no document takes an answer that is another's.
  let lastID = Math.floor(Math.random() * 2 ** 52);

  function failure({ code, message, data }) {
    const error = new Error(message);
    error.code = code;
    if (data !== undefined) error.data = data;
    return error;
  }

  // JSON has no bytes. An array of numbers in their place would be signed as
  // something else.
  function plain(_, value) {
    if (value instanceof ArrayBuffer || ArrayBuffer.isView(value)) throw new TypeError('bytes');
    return value;
  }

  const provider = {
    // Pages from before EIP-6963 look for this one.
    isMetaMask: true,
    isFreedomBrowser: true,
    get chainId() { return state.chainId; },
    get selectedAddress() { return state.accounts[0] || null; },
    get networkVersion() { return state.chainId ? String(parseInt(state.chainId, 16)) : null; },
    isConnected() { return state.isConnected; },
    request(asked) {
      return new Promise((resolve, reject) => {
        const method = asked && asked.method;
        let params;
        try {
          params = JSON.stringify((asked && asked.params) || [], plain);
        } catch (_) { /* Below. */ }
        if (typeof method !== 'string' || typeof params !== 'string') {
          throw failure({ code: -32602, message: 'Invalid parameters' });
        }
        lastID += 1;
        waiting.set(lastID, { method, resolve, reject });
        try {
          window.webkit.messageHandlers.freedomEthereum.postMessage({ id: lastID, method, params });
        } catch (_) {
          waiting.delete(lastID);
          throw failure({ code: -32603, message: 'Internal error' });
        }
      });
    },
    on(event, listener) { if (listeners[event]) listeners[event].push(listener); return this; },
    addListener(event, listener) { return this.on(event, listener); },
    removeListener(event, listener) {
      const at = listeners[event] ? listeners[event].indexOf(listener) : -1;
      if (at >= 0) listeners[event].splice(at, 1);
      return this;
    },
    removeAllListeners(event) {
      if (event && listeners[event]) listeners[event] = [];
      return this;
    },
    enable() { return this.request({ method: 'eth_requestAccounts' }); },
    send(asked, more) {
      if (typeof asked === 'string') return this.request({ method: asked, params: more });
      if (typeof more === 'function') return this.sendAsync(asked, more);
      return this.request(asked);
    },
    sendAsync(asked, done) {
      this.request(asked).then(
        (result) => done(null, { id: asked.id, jsonrpc: '2.0', result }),
        (error) => done(error, null),
      );
    },
  };
  window.ethereum = provider;

  // The app's side calls these, with JSON.
  window.__freedomEthereum = {
    answer(id, json) {
      const asked = waiting.get(id);
      if (!asked) return;
      waiting.delete(id);
      const { result, error } = parse(json);
      if (error) return asked.reject(failure(error));
      // A site that is connected already hears of no change on its next page.
      if (asked.method === 'eth_chainId') state.chainId = result;
      if (asked.method === 'eth_requestAccounts' || asked.method === 'eth_accounts') {
        state.accounts = [...result];
        state.isConnected = result.length > 0;
      }
      asked.resolve(result);
    },
    tell(event, json) {
      const data = parse(json);
      if (event === 'accountsChanged') state.accounts = data;
      if (event === 'chainChanged') state.chainId = data;
      if (event === 'connect') {
        state.isConnected = true;
        state.chainId = data.chainId;
      }
      for (const listener of [...listeners[event]]) {
        try { listener(data); } catch (_) { /* The page's own. */ }
      }
    },
  };

  // Back from where WebKit keeps the pages one has left. The app has let go
  // of what this one was waiting for.
  window.addEventListener('pageshow', (event) => {
    if (!event.persisted) return;
    for (const asked of waiting.values()) asked.reject(failure({ code: -32603, message: 'Request timed out' }));
    waiting.clear();
  });

  const detail = Object.freeze({ info: Object.freeze(info), provider });
  const announce = () => window.dispatchEvent(new CustomEvent('eip6963:announceProvider', { detail }));
  window.addEventListener('eip6963:requestProvider', announce);
  announce();
  // Some older pages wait for this one.
  window.dispatchEvent(new Event('ethereum#initialized'));
})
