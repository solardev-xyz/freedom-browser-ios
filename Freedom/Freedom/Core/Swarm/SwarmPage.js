/**
 * `window.swarm`, for a page's own world.
 *
 * freedom-core serves it (its design 0015), and reads JavaScript's own types
 * in what a page sends. JSON and WebKit's messages lose those: `undefined`,
 * `-0`, a hole in an array, a BigInt, bytes. So this writes them out, one
 * object per value, and reads the engine's answers back from the same form.
 *
 * Whose request it is, the app knows by itself. Nothing here says it.
 */
(function () {
  const parse = JSON.parse;
  const waiting = new Map();
  const listeners = { connect: [], disconnect: [], message: [] };
  // Anywhere, so that no document takes an answer that is another's.
  let lastID = Math.floor(Math.random() * 2 ** 52);

  // As much as a request may hold, as on desktop.
  const MAX_VALUES = 10000;
  const MAX_DEPTH = 32;
  const MAX_BYTES = 1024 * 1024;
  const PAYLOADS = {
    swarm_publishData: [10485760, 'Payload exceeds maximum size of 10485760 bytes'],
    swarm_writeFeedEntry: [10485760, 'Payload exceeds maximum size of 10485760 bytes'],
    swarm_publishFiles: [52428800, 'Total size exceeds maximum of 52428800 bytes'],
  };
  // Where a method reads bytes. All others are refused there.
  const DATA_METHODS = new Set([
    'swarm_publishData', 'swarm_publishChunk', 'swarm_writeSingleOwnerChunk', 'swarm_publishSingleOwnerChunk',
    'swarm_writeFeedEntry', 'swarm_sendPss', 'swarm_sendGsoc',
  ]);
  // Bytes that go with the request, each and together. More stays here until
  // the engine asks for it.
  const INLINE = 64 * 1024;
  const INLINE_TOTAL = 256 * 1024;

  function failure(code, message, data) {
    const error = new Error(message);
    error.code = code;
    if (data !== undefined) error.data = data;
    return error;
  }

  const invalid = () => failure(-32602, 'Invalid parameters');
  const tooMuch = () => failure(-32005, 'Limit exceeded');

  function base64(bytes) {
    if (typeof bytes.toBase64 === 'function') return bytes.toBase64();
    const pieces = [];
    for (let at = 0; at < bytes.length; at += 0x8000) {
      pieces.push(String.fromCharCode.apply(null, bytes.subarray(at, at + 0x8000)));
    }
    return btoa(pieces.join(''));
  }

  // What a method may read as bytes, and what the page had them in.
  function bytesOf(value) {
    if (value instanceof Uint8Array) return { bytes: value, kind: 'Uint8Array' };
    if (value instanceof ArrayBuffer) return { bytes: new Uint8Array(value), kind: 'ArrayBuffer' };
    if (value !== null && typeof value === 'object' && value.type === 'Buffer' && Array.isArray(value.data)) {
      return { bytes: Uint8Array.from(value.data), kind: 'BufferJSON' };
    }
    return null;
  }

  function write(method, params) {
    const [most, message] = PAYLOADS[method] || [MAX_BYTES, null];
    const parts = [];
    let values = 0;
    let size = 0;
    let inline = 0;

    const count = (bytes) => {
      size += bytes;
      if (size <= most + (message ? 65536 : 0)) return;
      if (message) throw failure(-32602, message, { reason: 'payload_too_large', limit: most, actual: size });
      throw tooMuch();
    };
    const readsBytes = (path) => {
      if (path.length === 1 && path[0] === 'data' && DATA_METHODS.has(method)) return 'or text';
      return method === 'swarm_publishFiles' && path.length === 3 && path[0] === 'files' && path[2] === 'bytes';
    };

    const one = (value, path) => {
      values += 1;
      if (values > MAX_VALUES || path.length > MAX_DEPTH) throw tooMuch();
      const reads = readsBytes(path);
      const isText = typeof value === 'string';
      const data = reads === 'or text' && isText
        ? { bytes: new TextEncoder().encode(value) }
        : bytesOf(value);
      if (data && (reads || data.kind !== 'BufferJSON')) {
        const length = data.bytes.length;
        count(length);
        const tag = isText ? { string_bytes: length } : { bytes: length, kind: data.kind };
        if (!reads) {
          if (length > INLINE) throw invalid();
          return { bytes_elsewhere: length, kind: data.kind, base64: base64(data.bytes) };
        }
        if (length <= INLINE && inline + length <= INLINE_TOTAL) {
          inline += length;
          return { ...tag, base64: base64(data.bytes) };
        }
        parts.push(data.bytes);
        return { ...tag, part: parts.length - 1 };
      }
      switch (typeof value) {
        case 'string':
          count(value.length);
          return { string: value };
        case 'number': return { number: Object.is(value, -0) ? '-0' : String(value) };
        case 'bigint':
          if (BigInt.asIntN(257, value) !== value) throw invalid();
          return { bigint: String(value) };
        case 'boolean': return { boolean: value };
        case 'undefined': return { undefined: true };
        case 'object': break;
        default: throw invalid();
      }
      if (value === null) return { null: true };
      if (Array.isArray(value)) {
        if (values + value.length > MAX_VALUES) throw tooMuch();
        const items = [];
        for (let i = 0; i < value.length; i += 1) {
          items.push(Object.hasOwn(value, i) ? one(value[i], [...path, i]) : { hole: true });
        }
        return { array: items };
      }
      const kind = Object.getPrototypeOf(value);
      if (kind !== null && kind !== Object.prototype) throw invalid();
      return {
        object: Object.keys(value).map((name) => {
          count(name.length);
          return [name, one(value[name], [...path, name])];
        }),
      };
    };

    // A copy, as WebKit's own messages make one: a getter runs once, a
    // class's object is a plain one, a function is refused.
    let copy;
    try {
      copy = structuredClone(params);
    } catch (_) {
      throw invalid();
    }
    const typed = JSON.stringify(one(copy, []));
    // One message holds it all but the parts, which are the copy's.
    if (typed.length > 900 * 1024) throw tooMuch();
    return { typed, parts };
  }

  function read(typed) {
    const tag = Object.keys(typed)[0];
    const content = typed[tag];
    switch (tag) {
      case 'string': case 'boolean': return content;
      case 'number': return Number(content);
      case 'bigint': return BigInt(content);
      case 'null': return null;
      case 'array': {
        const array = new Array(content.length);
        content.forEach((item, i) => { if (item.hole !== true) array[i] = read(item); });
        return array;
      }
      case 'object': {
        const object = {};
        for (const [name, value] of content) {
          Object.defineProperty(object, name, {
            value: read(value), enumerable: true, writable: true, configurable: true,
          });
        }
        return object;
      }
      default: return undefined;
    }
  }

  function request(method, params) {
    return new Promise((resolve, reject) => {
      if (typeof method !== 'string' || !method) {
        throw failure(-32602, 'method is required', { reason: 'invalid_params' });
      }
      const { typed, parts } = write(method, params === undefined || params === null ? {} : params);
      lastID += 1;
      waiting.set(lastID, { resolve, reject, parts });
      try {
        window.webkit.messageHandlers.freedomSwarm.postMessage({ type: 'request', id: lastID, method, params: typed });
      } catch (_) {
        waiting.delete(lastID);
        throw failure(-32603, 'Internal error');
      }
    });
  }

  const provider = {
    isFreedomBrowser: true,
    // The app answers every request, and one that runs too long.
    request(asked) { return request(asked && asked.method, asked && asked.params); },
    on(event, listener) { if (listeners[event]) listeners[event].push(listener); return this; },
    addListener(event, listener) { return this.on(event, listener); },
    removeListener(event, listener) {
      const at = listeners[event] ? listeners[event].indexOf(listener) : -1;
      if (at >= 0) listeners[event].splice(at, 1);
      return this;
    },
    removeAllListeners(event) {
      for (const name of event === undefined ? Object.keys(listeners) : [event]) {
        if (listeners[name]) listeners[name] = [];
      }
      return this;
    },
  };
  for (const name of [
    'requestAccess', 'getCapabilities', 'publishData', 'publishFiles', 'getUploadStatus', 'createFeed', 'updateFeed',
    'writeFeedEntry', 'readFeedEntry', 'listFeeds', 'publishChunk', 'publishSingleOwnerChunk', 'readChunk', 'readData',
    'writeSingleOwnerChunk', 'readSingleOwnerChunk', 'getSigningIdentity', 'getEncryptionKey', 'deriveSharedSecrets',
    'getMessagingIdentity', 'subscribe', 'unsubscribe', 'sendPss', 'sendGsoc', 'openAct',
  ]) {
    provider[name] = (params) => request(`swarm_${name}`, params);
  }
  window.swarm = provider;

  // The app's side calls these.
  window.__freedomSwarm = {
    // JSON: `result` in the typed form, or `error` as the page gets it.
    answer(id, json) {
      const asked = waiting.get(id);
      if (!asked) return;
      waiting.delete(id);
      const { result, error } = parse(json);
      if (error) asked.reject(failure(error.code, error.message, error.data));
      else asked.resolve(read(result));
    },
    // Some of the bytes beside a request that waits for its answer.
    piece(id, part, from, count) {
      const asked = waiting.get(id);
      return asked && asked.parts[part] ? base64(asked.parts[part].subarray(from, from + count)) : null;
    },
    tell(event, json) {
      const data = parse(json);
      for (const listener of [...(listeners[event] || [])]) {
        try { listener(data); } catch (_) { /* The page's own. */ }
      }
    },
  };

  // Back from where WebKit keeps the pages one has left. The app has let go
  // of what this one was waiting for.
  window.addEventListener('pageshow', (event) => {
    if (!event.persisted) return;
    for (const asked of waiting.values()) asked.reject(failure(-32603, 'Request timed out'));
    waiting.clear();
  });
})();
