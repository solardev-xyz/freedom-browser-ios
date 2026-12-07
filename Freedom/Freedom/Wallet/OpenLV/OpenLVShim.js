/**
 * JS half of WebViewOpenLVEngine. Mirrors the desktop bridge page
 * (solardev-xyz/freedom-bridge, bridge.js) but forwards the browser's
 * JSON-RPC requests to native Swift over webkit.messageHandlers
 * instead of window.ethereum — the native side gates everything
 * through the wallet's approval sheets.
 *
 * Written against @openlv/session 0.2.0 (desktop's version since
 * freedom-browser 2a18e27e); openlv 0.1.0 changed the handshake, so an
 * older SDK can't pair with current desktop builds.
 *
 * Classic script, not a module: WKWebView refuses ES-module imports
 * from file:// pages (opaque origin + CORS), so the SDK is loaded as
 * the IIFE flavor (openlv.iife.js → window.OpenLV) by OpenLVShell.html
 * before this file.
 *
 * Wire surfaces:
 *  - shim → native: postMessage({type: 'ready' | 'status' | 'request', …})
 *    (parsed by OpenLVShimMessage.swift)
 *  - native → shim: window.__freedomOpenLV.__handleResponse(id, result, error)
 *    and .__handleEvent('start' | 'stop', data)
 *    (produced by BridgeReplyChannel.swift)
 */

(() => {
  // openlv 0.2.0 surface. No `mqtt` export any more: createSession
  // picks the signaling backend from the code's `p` itself.
  const { createSession, decodeConnectionURL, SessionStatus, webrtc } = window.OpenLV;

  // Same allowlist as the desktop bridge page — refused here at the
  // transport edge, independent of the native approval layer, so a
  // malicious QR can't turn the endpoint into a generic RPC proxy.
  const ALLOWED_METHODS = new Set([
    'eth_requestAccounts',
    'eth_accounts',
    'eth_chainId',
    'personal_sign',
    'eth_signTypedData_v4',
    'eth_sendTransaction',
    'wallet_switchEthereumChain',
    'wallet_addEthereumChain',
  ]);

  const post = (message) => window.webkit.messageHandlers.openlv.postMessage(message);

  const pending = new Map();
  let nextRequestId = 1;
  let session = null;
  // Disposer of the session's status subscription. Dropped before the
  // session closes, so a closing session's final 'disconnected' can't
  // land on the session that replaced it.
  let unsubscribeStatus = null;
  // Bumped by every start and stop: a createSession that resolves after
  // a newer start or a stop closes its own session instead of keeping it.
  let generation = 0;

  /**
   * The openlv session's incoming-request handler. Resolves to the
   * response envelope ({result} or {error: {code, message}}) that
   * session.send on the browser side unwraps.
   */
  function handleRequest(payload) {
    const { method, params } = payload || {};
    if (!ALLOWED_METHODS.has(method)) {
      return Promise.resolve({
        error: { code: -32601, message: 'Method not supported by this wallet endpoint' },
      });
    }
    const id = nextRequestId++;
    return new Promise((resolve) => {
      pending.set(id, resolve);
      post({ type: 'request', id, method, params: params ?? [] });
    });
  }

  async function start(uri) {
    stop();
    const mine = ++generation;
    try {
      const params = decodeConnectionURL(uri);
      if (params.p !== 'mqtt') {
        throw new Error(`Unsupported signaling protocol "${params.p}"`);
      }
      post({ type: 'status', status: 'connecting' });
      const created = await createSession(params, [webrtc()], handleRequest);
      if (mine !== generation) {
        Promise.resolve(created.close()).catch(() => {});
        return;
      }
      session = created;
      // `status` is an observable since openlv 0.2.0; subscribe replays
      // the current value. CONNECTED means the peer-to-peer link is up,
      // not just the signaling relay. DISCONNECTED is terminal: a
      // signaling error, no common transport, the SDK's 45 s link
      // deadline, or close(); `error` holds the reason when there is one.
      unsubscribeStatus = created.status.subscribe((status) => {
        if (status === SessionStatus.CONNECTED) {
          post({ type: 'status', status: 'connected' });
        } else if (status === SessionStatus.DISCONNECTED) {
          const reason = created.error.get();
          post(reason
            ? { type: 'status', status: 'disconnected', message: String(reason) }
            : { type: 'status', status: 'disconnected' });
        }
      });
      await created.connect();
    } catch (err) {
      if (mine !== generation) return;
      post({ type: 'status', status: 'failed', message: String(err?.message || err) });
    }
  }

  function stop() {
    generation++;
    if (unsubscribeStatus) {
      unsubscribeStatus();
      unsubscribeStatus = null;
    }
    if (!session) return;
    Promise.resolve(session.close()).catch(() => {});
    session = null;
  }

  window.__freedomOpenLV = {
    // Exposed for engine tests: same function the openlv session calls,
    // so tests can drive the full JS↔native round trip without a peer.
    request: handleRequest,

    __handleResponse(id, result, error) {
      const resolve = pending.get(id);
      if (!resolve) return;
      pending.delete(id);
      resolve(error ? { error } : { result });
    },

    __handleEvent(name, data) {
      if (name === 'start') start(data);
      if (name === 'stop') stop();
    },
  };

  post({ type: 'ready' });
})();
