/* 首屏外壳缓存（Service Worker）
   目标：从主屏图标启动时，首页 HTML 与静态资源直接由本地缓存出图（几十毫秒），
   不再等网关那 380ms；断网也能看到界面。

   刻意只做「缓存」这一件事，不做校验逻辑：
   1. 只拦首页 `/` 和 /static/、/icon-*.png；抬头管理 / 授权管理 / 登录页一律放行给网络，
      数据页永远看到最新内容。
   2. 登录态、账号是否换了、版本是否升了，由页面加载后的 nav.js 自检（/api/auth/me），
      不匹配就清缓存重载。放在页面里做是因为它生命周期完整，不会因为 SW 被回收而中断。
   3. 退出登录时页面 postMessage('logout')，本地缓存立刻清空。 */
var SC = new URL(self.location.href).searchParams.get('sharecode');
var Q = SC ? '?sharecode=' + encodeURIComponent(SC) : '';
var CACHE = 'wb-shell-v1';
// 安装时主动取一次首页（已登录才有 200，未登录会被 302 到登录页，那就不缓存）。
// 静态资源不预列清单：列表写死版本号容易和 ?v= 对不上，交给 fetch 命中时自然缓存。
var PAGE = '/' + Q;

self.addEventListener('install', function (e) {
  e.waitUntil((async function () {
    try {
      var r = await fetch(PAGE, { credentials: 'same-origin', cache: 'no-cache' });
      if (r && r.ok && new URL(r.url).pathname === '/') {
        var c = await caches.open(CACHE);
        await c.put(PAGE, r.clone());
      }
    } catch (err) {}
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', function (e) {
  e.waitUntil((async function () {
    var keys = await caches.keys();
    await Promise.all(keys.filter(function (k) {
      return k.indexOf('wb-shell-') === 0 && k !== CACHE;
    }).map(function (k) { return caches.delete(k); }));
    await self.clients.claim();
  })());
});

self.addEventListener('message', function (e) {
  if (e.data === 'logout') caches.delete(CACHE);
});

self.addEventListener('fetch', function (e) {
  var req = e.request;
  if (req.method !== 'GET') return;
  var url = new URL(req.url);
  if (url.origin !== self.location.origin) return;

  var isPage = req.mode === 'navigate' && /^\/(?:index\.html)?$/.test(url.pathname);
  var isStatic = url.pathname.indexOf('/static/') === 0 || /^\/icon-\d+\.png$/.test(url.pathname);
  if (!isPage && !isStatic) return;

  // 首页走「网络优先，弱网回退缓存」：
  // 以前是缓存优先，容器休眠/唤醒慢时页面会一直停在旧版（日志里的版本号对不上），
  // 自检请求又常常跟着超时，于是永远刷不到新版。改成先向网络要，1.5 秒拿不到再用缓存壳，
  // 后台继续补拉并写回缓存——有网永远是新版，没网/极慢也照样能打开。
  if (isPage) {
    var work = (async function () {
      var cache = await caches.open(CACHE);
      var net = fetch(req, { credentials: 'same-origin' }).catch(function () { return null; });
      var slow = new Promise(function (r) { setTimeout(function () { r(null); }, 1500); });
      var res = await Promise.race([net, slow]);
      if (res && res.ok && new URL(res.url).pathname === url.pathname) {
        try { await cache.put(req, res.clone()); } catch (err) {}
        return res;
      }
      var hit = await cache.match(req);
      // 网络慢：先把旧壳给用户，网速恢复后把新壳写回缓存，下次打开就是新版
      net.then(function (r) {
        if (r && r.ok && new URL(r.url).pathname === url.pathname) cache.put(req, r.clone()).catch(function () {});
      }).catch(function () {});
      if (hit) return hit;
      return (res || (await fetch(req, { credentials: 'same-origin' })));
    })();
    e.respondWith(work);
    e.waitUntil(work.then(function () {}, function () {}));
    return;
  }

  // 静态资源保持缓存优先：文件名不变、内容不变，命中即秒开。
  // 关键：respondWith 与 waitUntil 用同一个 promise，且写缓存要 await。
  // 之前「返回响应后再写缓存」在 WebKit 下会被判为事件已结束，偶发导航挂起。
  var work = (async function () {
    var cache = await caches.open(CACHE);
    var hit = await cache.match(req);
    if (hit) return hit;
    var res = await fetch(req, { credentials: 'same-origin' });
    // 只缓存「命中同一路径的 200」：被 302 到登录页的响应绝不写进缓存
    if (res && res.ok && new URL(res.url).pathname === url.pathname) {
      await cache.put(req, res.clone());
    }
    return res;
  })();
  e.respondWith(work);
  e.waitUntil(work.then(function () {}, function () {}));
});
