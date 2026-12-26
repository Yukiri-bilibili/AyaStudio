/*!
 * ios-shim.js —— 让 Aya Studio（Qt/Emscripten WASM）在 iOS WebKit 上可用的运行时垫片
 *
 * 解决 4 个 WebKit 缺失能力：
 *   1. Pointer Lock：iOS/iPadOS 的 Safari 与 WKWebView 至今不支持 requestPointerLock，
 *      而 Aya Studio 的相机旋转（右键拖拽）完全依赖它。
 *   2. mouseevent.movementX/Y：WebKit 在锁定态下给不出可靠相对位移，引擎拿不到转视角的数据。
 *   3. 桌面输入档案：iPad 上默认被判成 mobile，UI 被缩放成手机版；键鼠场景需要桌面档。
 *   4. 触屏虚拟鼠标：没有外接鼠标时，用触摸模拟"移动光标 / 左右键 / 滚轮"。
 *
 * 另外附带：下载桥（把 Blob 下载交给原生 App 保存，iOS 上 <a download> 不会落盘）。
 *
 * 该文件既被原生 App 以 WKUserScript 注入，也被 web/serve.py 在返回 index.html 时注入，
 * 两条路径共用同一份代码，行为一致。
 */
(function () {
  'use strict';

  if (window.__ayaIOSInstalled) return;
  window.__ayaIOSInstalled = true;

  var UA = navigator.userAgent || '';
  var IS_IOS = /iPad|iPhone|iPod/.test(UA) ||
    (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  var IS_TOUCH = (navigator.maxTouchPoints || 0) > 0;
  var NATIVE = (window.webkit && window.webkit.messageHandlers &&
    window.webkit.messageHandlers.ayastudio) || null;

  function post(msg) {
    try { if (NATIVE) NATIVE.postMessage(msg); } catch (e) { /* 非原生环境忽略 */ }
  }

  function clamp(v, lo, hi) { return v < lo ? lo : (v > hi ? hi : v); }

  /* ---------------------------------------------------------------- *
   * 1. 桌面输入档案（必须在页面脚本之前改掉 matchMedia）
   * ---------------------------------------------------------------- */
  var params = new URLSearchParams(location.search);
  var DESKTOP = (function () {
    var p = params.get('desk');
    if (p === '1') return true;
    if (p === '0') return false;
    try {
      var s = localStorage.getItem('aya-ios-desktop');
      if (s === '1') return true;
      if (s === '0') return false;
    } catch (e) { /* 隐私模式 */ }
    // iPad 默认桌面档（大屏 + 键鼠），iPhone 保持页面自带的移动档
    return IS_IOS && IS_TOUCH && Math.min(screen.width, screen.height) >= 700;
  })();
  window.__ayaDesktopMode = DESKTOP;

  if (DESKTOP) {
    var nativeMatchMedia = window.matchMedia.bind(window);
    var fakeMQL = function (query, matches) {
      var listeners = [];
      var mql = {
        media: query,
        matches: matches,
        onchange: null,
        addEventListener: function (type, fn) { if (type === 'change' && fn) listeners.push(fn); },
        removeEventListener: function (type, fn) {
          var i = listeners.indexOf(fn);
          if (i >= 0) listeners.splice(i, 1);
        },
        addListener: function (fn) { if (fn) listeners.push(fn); },
        removeListener: function (fn) {
          var i = listeners.indexOf(fn);
          if (i >= 0) listeners.splice(i, 1);
        },
        dispatchEvent: function () { return true; }
      };
      return mql;
    };
    window.matchMedia = function (query) {
      if (typeof query === 'string') {
        if (/\(\s*any-pointer\s*:\s*coarse\s*\)/.test(query)) return fakeMQL(query, false);
        if (/\(\s*pointer\s*:\s*coarse\s*\)/.test(query)) return fakeMQL(query, false);
        if (/\(\s*any-hover\s*:\s*none\s*\)/.test(query)) return fakeMQL(query, false);
        if (/\(\s*hover\s*:\s*none\s*\)/.test(query)) return fakeMQL(query, false);
      }
      return nativeMatchMedia(query);
    };
    // 页面用 /iPad|iPhone|iPod|Mobile/ 嗅探 UA 决定是否走移动档，
    // 桌面档下把 iPad 伪装成 Mac（保留 WebKit/605.1.15，不影响特性检测）
    try {
      var rawUA = navigator.userAgent;
      var deskUA = rawUA.replace(/\(iPad;[^)]*\)/, '(Macintosh; Intel Mac OS X 10_15_7)');
      if (deskUA === rawUA) deskUA = rawUA.replace(/\siPad\b/, ' Macintosh');
      deskUA = deskUA.replace(/\sMobile\/[\w]+/, '');   // 页面用 /Mobile/ 判定手机，去掉
      if (deskUA !== rawUA) {
        Object.defineProperty(Navigator.prototype, 'userAgent', {
          configurable: true,
          get: function () { return deskUA; }
        });
      }
    } catch (e) { /* ignore */ }

    if (document.documentElement) {
      document.documentElement.classList.add('aya-desktop-profile');
    }
  }

  /* ---------------------------------------------------------------- *
   * 2. Pointer Lock 垫片 + movementX/Y 修正
   * ---------------------------------------------------------------- */
  var HAS_NATIVE_LOCK = typeof Element !== 'undefined' && 'requestPointerLock' in Element.prototype;
  var lockedEl = null;
  var lastX = 0, lastY = 0, hasLast = false;

  if (!HAS_NATIVE_LOCK) {
    // 2.1 让引擎读到的 movementX/Y 变成我们算出来的相对位移
    (function patchMovement() {
      var proto = MouseEvent.prototype;
      var rawX = Object.getOwnPropertyDescriptor(proto, 'movementX');
      var rawY = Object.getOwnPropertyDescriptor(proto, 'movementY');
      var define = function (prop, raw, axis) {
        try {
          Object.defineProperty(proto, prop, {
            configurable: true,
            enumerable: true,
            get: function () {
              if (this.__ayaMv) return this.__ayaMv[axis];
              if (raw && raw.get) {
                try {
                  var v = raw.get.call(this);
                  if (typeof v === 'number' && v !== 0) return v;
                } catch (e) { /* ignore */ }
              }
              return 0;
            },
            set: function () { /* 占位，避免赋值抛错 */ }
          });
        } catch (e) { /* 某些 WebKit 版本不允许重定义，降级为无相对位移 */ }
      };
      define('movementX', rawX, 0);
      define('movementY', rawY, 1);
    })();

    // 2.2 伪 pointerLockElement
    try {
      Object.defineProperty(document, 'pointerLockElement', {
        configurable: true,
        get: function () { return lockedEl; }
      });
    } catch (e) { /* ignore */ }

    // 2.3 位置跟踪：把绝对坐标换算成相对位移，挂在事件对象上供 getter 取用
    document.addEventListener('mousemove', function (e) {
      if (!lockedEl) { hasLast = false; return; }
      if (!hasLast) {
        lastX = e.clientX;
        lastY = e.clientY;
        hasLast = true;
      }
      if (!e.__ayaMv) {
        e.__ayaMv = [e.clientX - lastX, e.clientY - lastY];
      }
      lastX = e.clientX;
      lastY = e.clientY;
    }, true);

    Element.prototype.requestPointerLock = function () {
      var el = this;
      return new Promise(function (resolve) {
        lockedEl = el;
        hasLast = false;
        document.documentElement.classList.add('aya-pointer-locked');
        setTimeout(function () {
          try { document.dispatchEvent(new Event('pointerlockchange', { bubbles: true })); } catch (e) { /* ignore */ }
          resolve();
        }, 0);
      });
    };
    Element.prototype.webkitRequestPointerLock = Element.prototype.requestPointerLock;

    document.exitPointerLock = function () {
      if (!lockedEl) return;
      lockedEl = null;
      hasLast = false;
      document.documentElement.classList.remove('aya-pointer-locked');
      setTimeout(function () {
        try { document.dispatchEvent(new Event('pointerlockchange', { bubbles: true })); } catch (e) { /* ignore */ }
      }, 0);
    };
    document.webkitExitPointerLock = document.exitPointerLock;
  }

  /* ---------------------------------------------------------------- *
   * 3. 事件派发工具
   * ---------------------------------------------------------------- */
  var overlayRoot = null;

  function isOurs(el) {
    if (!el) return false;
    if (overlayRoot && (el === overlayRoot || overlayRoot.contains(el))) return true;
    return el.id === 'aya-ios-vmouse';
  }

  function targetAt(x, y) {
    var list = null;
    try { list = document.elementsFromPoint(x, y); } catch (e) { list = null; }
    if (list) {
      for (var i = 0; i < list.length; i++) {
        if (!isOurs(list[i])) return list[i];
      }
    }
    return document.querySelector('#screen canvas') || document.body;
  }

  function fireMouse(kind, x, y, opts) {
    opts = opts || {};
    var target = opts.target || targetAt(x, y);
    if (!target) return null;
    var button = opts.button || 0;
    var buttons = opts.buttons || 0;
    var shared = {
      bubbles: true,
      cancelable: true,
      composed: true,
      view: window,
      clientX: x,
      clientY: y,
      screenX: x,
      screenY: y,
      button: button,
      buttons: buttons,
      detail: kind === 'down' || kind === 'up' ? 1 : 0
    };
    if (window.PointerEvent) {
      try {
        target.dispatchEvent(new PointerEvent('pointer' + kind, Object.assign({}, shared, {
          pointerId: 1,
          pointerType: 'mouse',
          isPrimary: true,
          width: 1,
          height: 1,
          pressure: kind === 'up' ? 0 : 0.5
        })));
      } catch (e) { /* ignore */ }
    }
    var ev;
    try { ev = new MouseEvent('mouse' + kind, shared); } catch (e) { return null; }
    if (opts.movement) ev.__ayaMv = opts.movement;
    target.dispatchEvent(ev);
    return ev;
  }

  function fireWheel(deltaY, x, y) {
    var target = targetAt(x, y);
    var ev;
    try {
      ev = new WheelEvent('wheel', {
        bubbles: true,
        cancelable: true,
        composed: true,
        view: window,
        clientX: x,
        clientY: y,
        deltaX: 0,
        deltaY: deltaY,
        deltaMode: 0
      });
    } catch (e) { return; }
    target.dispatchEvent(ev);
  }

  /* ---------------------------------------------------------------- *
   * 4. 触摸虚拟鼠标（无外接鼠标时的键鼠替代）
   * ---------------------------------------------------------------- */
  var VM = (function () {
    var state = {
      enabled: false,
      x: Math.round(window.innerWidth / 2),
      y: Math.round(window.innerHeight / 2),
      rightHeld: false,
      sensitivity: 1.7
    };

    var shadow = null, layer = null, cursor = null, bar = null, rightBtn = null, modeBtn = null;
    var drag = null, dragTarget = null, lookMode = false;

    function build() {
      overlayRoot = document.createElement('div');
      overlayRoot.id = 'aya-ios-vmouse';
      overlayRoot.style.cssText = 'position:fixed;inset:0;z-index:2147483000;pointer-events:none;';
      shadow = overlayRoot.attachShadow({ mode: 'open' });
      shadow.innerHTML = [
        '<style>',
        ':host{all:initial}',
        '.layer{position:fixed;inset:0;pointer-events:auto;touch-action:none;background:transparent}',
        '.layer.off{display:none}',
        '.cursor{position:fixed;width:28px;height:28px;margin:-14px 0 0 -14px;border-radius:50%;',
        '  border:2px solid rgba(255,255,255,.92);box-shadow:0 0 0 1px rgba(0,0,0,.5),0 2px 10px rgba(0,0,0,.45);',
        '  pointer-events:none;display:none}',
        '.cursor:after{content:"";position:absolute;left:50%;top:50%;width:4px;height:4px;margin:-2px 0 0 -2px;',
        '  border-radius:50%;background:#fff}',
        '.bar{position:fixed;right:8px;top:50%;transform:translateY(-50%);display:flex;flex-direction:column;gap:8px;pointer-events:auto}',
        '.bar button{width:54px;height:54px;border-radius:15px;border:1px solid rgba(255,255,255,.2);',
        '  background:rgba(20,24,30,.74);color:#e9eef6;font:600 12px/1.15 -apple-system,system-ui,sans-serif;',
        '  -webkit-backdrop-filter:blur(14px);backdrop-filter:blur(14px);touch-action:none;user-select:none}',
        '.bar button.on{background:#2f7fe0;border-color:#8cc0ff;color:#fff}',
        '</style>',
        '<div class="layer off"></div>',
        '<div class="cursor"></div>',
        '<div class="bar">',
        '<button data-act="right">右键</button>',
        '<button data-act="up">滚轮↑</button>',
        '<button data-act="down">滚轮↓</button>',
        '<button data-act="mode">鼠标</button>',
        '</div>'
      ].join('');

      layer = shadow.querySelector('.layer');
      cursor = shadow.querySelector('.cursor');
      bar = shadow.querySelector('.bar');
      rightBtn = shadow.querySelector('[data-act="right"]');
      modeBtn = shadow.querySelector('[data-act="mode"]');

      layer.addEventListener('touchstart', onStart, { passive: false });
      layer.addEventListener('touchmove', onMove, { passive: false });
      layer.addEventListener('touchend', onEnd, { passive: false });
      layer.addEventListener('touchcancel', onCancel, { passive: false });
      // 桌面浏览器调试用（真机走 touch）
      layer.addEventListener('mousedown', onStart);
      layer.addEventListener('mousemove', onMove);
      layer.addEventListener('mouseup', onEnd);

      bar.addEventListener('touchstart', function (e) { e.stopPropagation(); }, { passive: false });
      // 注意：必须用冒泡阶段，捕获阶段会在按钮自身监听器之前把事件掐死
      shadow.addEventListener('click', function (e) { e.stopPropagation(); }, false);

      rightBtn.addEventListener('click', function () { setRight(!state.rightHeld); });
      modeBtn.addEventListener('click', function () { setEnabled(!state.enabled); });
      shadow.querySelector('[data-act="up"]').addEventListener('click', function () {
        fireWheel(-120, state.x, state.y);
      });
      shadow.querySelector('[data-act="down"]').addEventListener('click', function () {
        fireWheel(120, state.x, state.y);
      });

      document.body.appendChild(overlayRoot);
      moveCursor();
    }

    function moveCursor() {
      if (!cursor) return;
      cursor.style.left = state.x + 'px';
      cursor.style.top = state.y + 'px';
    }

    function paintEnabled() {
      if (!layer) return;
      layer.classList.toggle('off', !state.enabled);
      cursor.style.display = state.enabled ? 'block' : 'none';
      modeBtn.classList.toggle('on', state.enabled);
      modeBtn.textContent = state.enabled ? '鼠标' : '触摸';
      rightBtn.classList.toggle('on', state.rightHeld);
    }

    function point(e) {
      var t = (e.changedTouches && e.changedTouches[0]) || e;
      return { x: t.clientX, y: t.clientY };
    }

    function onStart(e) {
      if (!state.enabled) return;
      if (e.cancelable) e.preventDefault();
      e.stopPropagation();
      var p = point(e);
      var fingers = e.touches ? e.touches.length : 1;
      drag = { x: p.x, y: p.y, startX: p.x, startY: p.y, moved: 0, time: Date.now() };
      lookMode = fingers >= 2 || state.rightHeld;
      dragTarget = targetAt(state.x, state.y) || document.body;
      if (lookMode && !state.rightHeld) {
        // 双指拖 = 临时右键视角（不改变按钮状态）
        dragTarget = targetAt(state.x, state.y) || document.body;
        fireMouse('down', state.x, state.y, { button: 2, buttons: 2, target: dragTarget });
        drag.tempRight = true;
      }
    }

    function onMove(e) {
      if (!state.enabled || !drag) return;
      if (e.cancelable) e.preventDefault();
      e.stopPropagation();
      var p = point(e);
      var dx = p.x - drag.x;
      var dy = p.y - drag.y;
      drag.x = p.x;
      drag.y = p.y;
      drag.moved += Math.abs(dx) + Math.abs(dy);

      var look = state.rightHeld || lookMode;
      if (look) {
        // 视角模式：光标冻结在屏幕中心，只发相对位移
        fireMouse('move', state.x, state.y, {
          target: dragTarget,
          movement: [dx * state.sensitivity, dy * state.sensitivity]
        });
      } else {
        state.x = clamp(state.x + dx * state.sensitivity, 0, window.innerWidth - 1);
        state.y = clamp(state.y + dy * state.sensitivity, 0, window.innerHeight - 1);
        moveCursor();
        fireMouse('move', state.x, state.y, { target: dragTarget, movement: [0, 0] });
      }
    }

    function onEnd(e) {
      if (!drag) return;
      if (e.cancelable) e.preventDefault();
      e.stopPropagation();
      var tap = drag.moved < 12 && Date.now() - drag.time < 420;
      if (drag.tempRight) {
        fireMouse('up', state.x, state.y, { button: 2, buttons: 0, target: dragTarget });
      }
      if (tap && !state.rightHeld) {
        fireMouse('down', state.x, state.y, { button: 0, buttons: 1, target: dragTarget });
        fireMouse('up', state.x, state.y, { button: 0, buttons: 0, target: dragTarget });
        if (document.activeElement !== dragTarget && dragTarget.focus) {
          try { dragTarget.focus(); } catch (err) { /* ignore */ }
        }
      }
      drag = null;
      lookMode = false;
    }

    function onCancel() {
      if (drag && drag.tempRight) {
        fireMouse('up', state.x, state.y, { button: 2, buttons: 0, target: dragTarget });
      }
      drag = null;
      lookMode = false;
    }

    function setRight(on) {
      on = !!on;
      if (on === state.rightHeld) return;
      state.rightHeld = on;
      dragTarget = targetAt(state.x, state.y) || document.body;
      if (on) {
        fireMouse('down', state.x, state.y, { button: 2, buttons: 2, target: dragTarget });
      } else {
        fireMouse('up', state.x, state.y, { button: 2, buttons: 0, target: dragTarget });
      }
      paintEnabled();
    }

    function setEnabled(on) {
      state.enabled = !!on;
      if (!state.enabled && state.rightHeld) setRight(false);
      paintEnabled();
    }

    function mount() {
      if (overlayRoot) return;
      build();
      setEnabled(true);
    }

    return {
      state: state,
      mount: mount,
      setEnabled: setEnabled,
      toggle: function () { setEnabled(!state.enabled); },
      wheel: fireWheel
    };
  })();

  /* ---------------------------------------------------------------- *
   * 5. 下载桥：<a download> + blob: 在 iOS 不落盘，转交原生保存
   * ---------------------------------------------------------------- */
  (function patchDownload() {
    if (!NATIVE) return;
    var CHUNK = 512 * 1024; // 每片 512KB，base64 后约 700KB，避免单条 postMessage 过大
    var nativeClick = HTMLAnchorElement.prototype.click;

    HTMLAnchorElement.prototype.click = function () {
      var href = this.href || '';
      var name = this.getAttribute('download');
      var isBlob = href.indexOf('blob:') === 0;
      if (name && (isBlob || href.indexOf('data:') === 0)) {
        try {
          fetch(href)
            .then(function (r) { return r.blob(); })
            .then(function (blob) { return blob.arrayBuffer().then(function (buf) { return { blob: blob, buf: buf }; }); })
            .then(function (pack) { sendChunks(pack.buf, name, pack.blob.type || 'application/octet-stream'); })
            .catch(function (err) { post({ type: 'log', level: 'error', message: 'download bridge failed: ' + err }); });
          return;
        } catch (e) { /* 落回原生 click */ }
      }
      return nativeClick.call(this);
    };

    function sendChunks(buf, name, mime) {
      var total = Math.max(1, Math.ceil(buf.byteLength / CHUNK));
      var id = 'f' + Date.now().toString(36) + Math.random().toString(36).slice(2, 6);
      post({ type: 'fileStart', id: id, name: name, total: total, mime: mime, size: buf.byteLength });
      var index = 0;
      var pump = function () {
        if (index >= total) return;
        var start = index * CHUNK;
        var bytes = new Uint8Array(buf, start, Math.min(CHUNK, buf.byteLength - start));
        var binary = '';
        var step = 0x8000;
        for (var i = 0; i < bytes.length; i += step) {
          binary += String.fromCharCode.apply(null, bytes.subarray(i, Math.min(i + step, bytes.length)));
        }
        post({ type: 'fileChunk', id: id, index: index, data: btoa(binary) });
        index += 1;
        setTimeout(pump, 0);
      };
      pump();
    }
  })();

  /* ---------------------------------------------------------------- *
   * 6. 杂项：禁掉 iOS 双指缩放、长按菜单、橡皮筋滚动
   * ---------------------------------------------------------------- */
  (function guardGestures() {
    var stop = function (e) { if (e.cancelable) e.preventDefault(); };
    ['gesturestart', 'gesturechange', 'gestureend'].forEach(function (t) {
      document.addEventListener(t, stop, { passive: false });
    });
    document.addEventListener('contextmenu', stop, true);
    var style = document.createElement('style');
    style.textContent = [
      'html,body{overscroll-behavior:none;-webkit-touch-callout:none}',
      '@media (pointer:coarse){html{touch-action:manipulation}}',
      'html.aya-pointer-locked, html.aya-pointer-locked body{cursor:none}'
    ].join('\n');
    (document.head || document.documentElement).appendChild(style);
  })();

  /* ---------------------------------------------------------------- *
   * 7. 挂载 + 对外 API
   * ---------------------------------------------------------------- */
  function boot() {
    if (IS_TOUCH) VM.mount();
    window.dispatchEvent(new Event('aya-ios-ready'));
  }

  window.__ayaIOS = {
    desktop: DESKTOP,
    isIOS: IS_IOS,
    hasNativePointerLock: HAS_NATIVE_LOCK,
    vm: VM,
    setVirtualMouse: function (on) {
      if (!on) { if (!overlayRoot) return; VM.setEnabled(false); return; }
      VM.mount();
      VM.setEnabled(true);
    },
    setDesktopProfile: function (on) {
      try { localStorage.setItem('aya-ios-desktop', on ? '1' : '0'); } catch (e) { /* ignore */ }
      var url = new URL(location.href);
      url.searchParams.set('desk', on ? '1' : '0');
      location.replace(url.toString());
    },
    post: post
  };

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot, { once: true });
  } else {
    boot();
  }
})();
