/* 页面跳转：点一下就进去
   1. 站内页面在本页空下来后静默预取（fetch 进浏览器 HTTP 缓存），点菜单时直接命中，不再等一个来回；
   2. 手指/鼠标刚落下就再补一次预取，命中率更高；
   3. 只有导航真的超过 140ms 才显示顶部细进度条，正常情况下用户看不到任何“加载中”。
   4. 注册 Service Worker：从桌面图标冷启动时首页直接由本地缓存出图，
      后台再校验账号/版本，真变了才重载（详见 static/sw.js）。 */
(function () {
  var done = {};

  function idle(fn) {
    if ('requestIdleCallback' in window) requestIdleCallback(fn, { timeout: 1500 });
    else setTimeout(fn, 800);
  }

  function prefetch(href) {
    if (!href || done[href]) return;
    if (href.indexOf(location.origin) !== 0) return;
    done[href] = 1;
    try {
      fetch(href, { credentials: 'same-origin', cache: 'default' }).catch(function () {
        done[href] = 0;
      });
    } catch (e) { done[href] = 0; }
  }

  function internal(a) {
    if (!a || a.target === '_blank' || a.hasAttribute('download')) return false;
    var href = a.getAttribute('href') || '';
    if (!href || href.charAt(0) === '#' || href.indexOf('javascript:') === 0) return false;
    return !(a.origin && a.origin !== location.origin);
  }

  function ready(fn) {
    if (document.readyState !== 'loading') fn();
    else document.addEventListener('DOMContentLoaded', fn);
  }

  // 自救开关：地址后加 ?nosw=1 会注销 Service Worker 并清空缓存。
  // 万一某台手机上缓存坏了（白屏 / 一直旧版），不用教用户去设置里清网站数据。
  if (/[?&]nosw=1(&|$)/.test(location.search) && 'serviceWorker' in navigator) {
    navigator.serviceWorker.getRegistrations().then(function (rs) {
      return Promise.all(rs.map(function (r) { return r.unregister(); }));
    }).then(function () {
      return caches.keys();
    }).then(function (ks) {
      return Promise.all(ks.map(function (k) { return caches.delete(k); }));
    }).then(function () {
      // 标记本次会话不再注册，否则跳转后新页面又会把 SW 装回去
      try { sessionStorage.setItem('wb-nosw', '1'); } catch (e) {}
      location.replace(location.href.replace(/[?&]nosw=1(&|$)/, function (m, t) { return t === '&' ? '?' : ''; }));
    })['catch'](function () {});
  }

  ready(function () {
    var bar = document.createElement('div');
    bar.className = 'nav-progress';
    document.body.appendChild(bar);

    var timer = 0;
    function start() {
      var m = document.getElementById('userMenu');
      if (m) m.classList.remove('show');
      if (timer) return;
      timer = setTimeout(function () {
        timer = 0;
        bar.classList.add('on');
      }, 200);
    }
    function clear() {
      if (timer) { clearTimeout(timer); timer = 0; }
      bar.classList.remove('on');
    }
    window.navStart = start;

    // 首屏铺完后，把站内链接挨个预取进缓存
    var links = [].slice.call(document.querySelectorAll('a[href]')).filter(internal);
    idle(function () {
      for (var i = 0; i < links.length; i++) prefetch(links[i].href);
    });

    // 手指按下 / 鼠标移入就补预取：比 click 更早
    ['pointerenter', 'pointerdown', 'touchstart'].forEach(function (t) {
      document.addEventListener(t, function (e) {
        var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (internal(a)) prefetch(a.href);
      }, { passive: true, capture: true });
    });

    // 捕获阶段监听：优先于页面内的其它 click 处理
    document.addEventListener('click', function (e) {
      var a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
      if (!internal(a)) return;
      start();
    }, true);

    // 从缓存返回（BFCache）/ 离开页面时清掉进度条，避免一直挂着
    window.addEventListener('pageshow', clear);
    window.addEventListener('pagehide', clear);

    // —— 首屏外壳缓存：桌面图标冷启动直接出缓存页面，不再等网关那 380ms ——
    var nosw = false;
    try { nosw = sessionStorage.getItem('wb-nosw') === '1'; } catch (e) {}
    if ('serviceWorker' in navigator && !nosw) {
      try {
        navigator.serviceWorker.register('/sw.js' + (location.search || ''), { scope: '/' }).catch(function () {});
      } catch (e) {}
    }

    // 缓存页面的自检：登录态失效 / 换了账号 / 版本升级了，任何一项对不上就清缓存重载。
    // 放在页面里做（而不是 SW 里），是因为页面生命周期完整，SW 随时可能被系统回收。
    var uidMeta = document.querySelector('meta[name="wb-uid"]');
    if (uidMeta) {
      var uid = uidMeta.getAttribute('content') || '';
      var bMeta = document.querySelector('meta[name="wb-build"]');
      var pageBuild = bMeta ? bMeta.getAttribute('content') : '';

      // 版本号兜底：以前打开过新版（localStorage 记着），这次拿到的页面却更旧，
      // 说明命中了旧缓存，直接刷新一次。容器冷启动时下面的接口可能 504，靠这层兜住。
      try {
        var seen = localStorage.getItem('wb-seen-build');
        var verNum = function (v) { return String(v || '').replace(/^v/i, '').split('.').map(function (n) { return parseInt(n, 10) || 0; }); };
        var older = function (a, b) {
          var x = verNum(a), y = verNum(b);
          for (var i = 0; i < Math.max(x.length, y.length); i++) {
            if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) < (y[i] || 0);
          }
          return false;
        };
        if (pageBuild) {
          if (seen && seen !== pageBuild && older(pageBuild, seen)) {
            var kk = 'wb-bump-' + pageBuild;
            if (!sessionStorage.getItem(kk)) {
              sessionStorage.setItem(kk, '1');
              localStorage.setItem('wb-seen-build', pageBuild);
              location.reload();
              return;
            }
          }
          localStorage.setItem('wb-seen-build', pageBuild);
        }
      } catch (e) {}

      // 接口一次没通就静默放弃，页面会一直停在旧版 —— 失败再试两次
      var checkMe = function (attempt) {
        fetch('/api/auth/me' + (location.search || ''), { credentials: 'same-origin', cache: 'no-store' })
          .then(function (r) {
            if (r.status === 401) { location.replace('/login' + (location.search || '')); return null; }
            return r.ok ? r.json() : null;
          })
          .then(function (d) {
            if (!d || !d.ok) return;
            var stale = (d.email && uid && d.email !== uid) || (d.build && pageBuild && d.build !== pageBuild);
            if (!stale) return;
            var k = 'wb-reset-at', last = +(sessionStorage.getItem(k) || 0);
            if (Date.now() - last < 5000) return;   // 5 秒内只重置一次，避免来回刷
            sessionStorage.setItem(k, Date.now());
            if (window.caches) {
              caches.keys().then(function (ks) {
                return Promise.all(ks.map(function (n) { return caches.delete(n); }));
              }).then(function () { location.reload(); })['catch'](function () { location.reload(); });
            } else location.reload();
          })
          ['catch'](function () {
            if (attempt < 2) setTimeout(function () { checkMe(attempt + 1); }, 1500);
          });
      };
      checkMe(0);
    }

    // 顶栏随滚动转实：子页面（抬头管理 / 授权管理）此前没做，滚动时列表会透到顶栏里
    var hdr = document.querySelector('.header');
    if (hdr) {
      var ticking = false;
      var sync = function () {
        hdr.classList.toggle('scrolled', window.scrollY > 8);
        ticking = false;
      };
      window.addEventListener('scroll', function () {
        if (!ticking) { ticking = true; requestAnimationFrame(sync); }
      }, { passive: true });
      sync();
    }
  });
})();
