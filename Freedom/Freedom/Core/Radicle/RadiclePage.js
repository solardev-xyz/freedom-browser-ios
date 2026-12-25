/**
 * `window.radicle`, for a page's own world, as the desktop's
 * `webview-preload.js` has it.
 *
 * It only acts: a page reads repositories under `rad://` addresses. Whose
 * request it is, the app knows by itself, and it answers every one.
 */
(function () {
  const parse = JSON.parse;
  const waiting = new Map();
  const listeners = { connect: [], disconnect: [], seedStatus: [] };
  // Anywhere, so that no document takes an answer that is another's.
  let lastID = Math.floor(Math.random() * 2 ** 52);

  function failure({ code, message, data }) {
    const error = new Error(message);
    error.code = code;
    if (data !== undefined) error.data = data;
    return error;
  }

  function send(method, asked) {
    return new Promise((resolve, reject) => {
      let params;
      try {
        params = JSON.stringify(asked || {});
      } catch (_) { /* Below. */ }
      if (typeof method !== 'string' || typeof params !== 'string') {
        throw failure({ code: -32602, message: 'Invalid parameters' });
      }
      lastID += 1;
      waiting.set(lastID, { resolve, reject });
      try {
        window.webkit.messageHandlers.freedomRadicle.postMessage({ id: lastID, method, params });
      } catch (_) {
        waiting.delete(lastID);
        throw failure({ code: -32603, message: 'Internal error' });
      }
    });
  }

  window.radicle = {
    isFreedomBrowser: true,
    request(asked) { return send(asked && asked.method, asked && asked.params); },
    requestAccess() { return send('radicle_requestAccess'); },
    disconnect() { return send('radicle_disconnect'); },
    getCapabilities() { return send('radicle_getCapabilities'); },
    getNodeStatus() { return send('radicle_getNodeStatus'); },
    listSeededRepos() { return send('radicle_listSeededRepos'); },
    seed(params) { return send('radicle_seed', params); },
    unseed(params) { return send('radicle_unseed', params); },
    sync(params) { return send('radicle_sync', params); },
    getSeedStatus(params) { return send('radicle_getSeedStatus', params); },
    getIdentity() { return send('radicle_getIdentity'); },
    createIssue(params) { return send('radicle_createIssue', params); },
    commentIssue(params) { return send('radicle_commentIssue', params); },
    editIssueState(params) { return send('radicle_editIssueState', params); },
    commentPatch(params) { return send('radicle_commentPatch', params); },
    on(event, listener) { if (listeners[event]) listeners[event].push(listener); return this; },
    removeListener(event, listener) {
      const at = listeners[event] ? listeners[event].indexOf(listener) : -1;
      if (at >= 0) listeners[event].splice(at, 1);
      return this;
    },
    removeAllListeners(event) {
      if (event && listeners[event]) listeners[event] = [];
      return this;
    },
  };

  // The app's side calls these, with JSON.
  window.__freedomRadicle = {
    answer(id, json) {
      const asked = waiting.get(id);
      if (!asked) return;
      waiting.delete(id);
      const { result, error } = parse(json);
      if (error) asked.reject(failure(error));
      else asked.resolve(result);
    },
    tell(event, json) {
      const data = parse(json);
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
})();
