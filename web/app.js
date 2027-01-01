/* 东哥影视 iPadOS 1:1 复刻 —— 前端业务逻辑 v2
 * 所有加密 API 请求由 main.m 的 DGAPI 原生模块完成（AES/RSA/MD5 精确复刻 ze/e.smali）。
 */
(function () {
  'use strict';

  var seq = 1, pending = {};
  var HOST = 'https://api.anctjd.com';
  // 播放 CDN 的 Referer 校验：绝不能用 API 域名当 Referer，否则 vd.wmvbo.com
  // 会 302 到无 DNS 的 app.wanglaoshi.xn--fiqs8s/hls2/index.m3u8。
  // 启动时从 showMap.referer 取服务端下发值；取不到就留空（空 Referer 实测 200）。
  var PLAY_REFERER = '';
  var TOKEN = '';
  var TOKEN_ID = '';
  var OLD_KEY = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ012345';
  // v6: 设备号由 main.m 按每台 iPad 首次安装独立生成并持久化（复刻 Android xf/o.c），
  // 此处仅作占位，handleDeviceAuth 会用真实 32 位十六进制 deviceId 覆盖。
  var NEW_KEY = '__native_device_key__';
  var NAV = [], TABS = [], curTab = 1, curNav = 'home';
  var pageStack = [];

  window.__dgResp = function (id, str) {
    var f = pending[id];
    if (!f) return;
    delete pending[id];
    try { f(JSON.parse(str)); } catch (e) { f({ code: -4, msg: 'parse', data: {} }); }
  };

  function api(path, params, opt) {
    opt = opt || {};
    return new Promise(function (resolve) {
      var id = String(seq++);
      var timer = setTimeout(function () {
        if (pending[id]) { delete pending[id]; resolve({ code: -9, msg: 'timeout', data: {} }); }
      }, 22000);
      pending[id] = function (j) { clearTimeout(timer); resolve(j); };
      var norm = {};
      Object.keys(params || {}).forEach(function (k) {
        if (params[k] !== undefined && params[k] !== null) norm[k] = String(params[k]);
      });
      var msg = { op: 'api', id: id, path: path, params: norm, host: opt.host || HOST };
      // 只传字符串 token，避免 WKWebView 把 null 转成 NSNull 导致签名里出现 <null>
      if (typeof opt.token === 'string') msg.token = opt.token;
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tboxBridge) {
        window.webkit.messageHandlers.tboxBridge.postMessage(msg);
      } else {
        fetch('/api', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(msg)
        }).then(function (r) { return r.json(); })
          .then(function (j) { if (pending[id]) pending[id](j); })
          .catch(function (e) { if (pending[id]) pending[id]({ code: -8, msg: String(e), data: {} }); });
      }
    });
  }

  function bridge(op, extra) {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tboxBridge) {
      var m = Object.assign({ op: op }, extra || {});
      window.webkit.messageHandlers.tboxBridge.postMessage(m);
    }
  }

  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }
  function $(id) { return document.getElementById(id); }
  var __lastHandled = 0;
  function markHandled() { __lastHandled = Date.now(); }
  /* 仅用于记录「JS 自己已经处理过点击」，不参与事件分发 */
  document.addEventListener('click', markHandled, true);
  function toast(msg) {
    var old = document.querySelector('.toast');
    if (old) old.remove();
    var d = document.createElement('div');
    d.className = 'toast'; d.textContent = msg;
    document.body.appendChild(d);
    setTimeout(function () { if (d.parentNode) d.remove(); }, 2400);
  }
  /* 内联 onclick 参数转义，避免破坏 HTML 属性 */
  function jsq(s) {
    return String(s == null ? '' : s).replace(/\\/g, '\\\\').replace(/'/g, "\\'");
  }
  function img(u, cls) {
    return '<img class="' + (cls || '') + '" src="' + esc(u || '') + '" onerror="this.style.opacity=\'0.15\'">';
  }
  function card(v, sub) {
    var title = v.c_name || v.vod_name || v.name || v.vod_title || '';
    var pic = v.c_pic || v.vod_pic || v.pic || '';
    var score = v.vod_douban_score || v.vod_scroe || v.vod_score || '';
    var badge = (v.new_continue || v.vod_continu || '');
    if (!badge || badge === '0' || /^全0集/.test(badge)) badge = '';
    var s = sub || v.cf_name || v.new_continue || v.vod_year || '';
    if (s === '0' || /^全0集/.test(s)) s = v.vod_year || '';
    var vid = v.vod_id || v.id || '';
    return '<div class="card" data-vod="' + esc(vid) + '" onclick="__tapVod(\'' + jsq(vid) + '\')">' +
      '<div class="poster">' + img(pic) +
      (score && score !== '0' ? '<span class="score">' + esc(score) + '</span>' : '') +
      (badge && !sub ? '<span class="badge">' + esc(badge).slice(0, 10) + '</span>' : '') +
      '</div><div class="name">' + esc(title) + '</div>' +
      (s ? '<div class="sub">' + esc(s) + '</div>' : '') + '</div>';
  }
  function rowsHtml(rows) {
    return (rows || []).map(function (s) {
      return '<div class="section"><div class="section-head"><div class="section-title">' +
        esc(s.type || '') + '</div></div>' +
        '<div class="row">' + (s.list || []).map(function (v) { return card(v); }).join('') + '</div></div>';
    }).join('');
  }
  function failHtml(msg, retryId) {
    return '<div class="empty">' + esc(msg || '加载失败') +
      (retryId ? '<br><br><button class="qbtn" id="' + esc(retryId) +
        '" onclick="__retryCur()">点击重试</button>' : '') + '</div>';
  }

  /* 不依赖 Element.closest，兼容 iOS 13 WKWebView */
  function ancestor(el, test) {
    var n = el;
    while (n && n !== document) {
      if (n.nodeType === 1 && test(n)) return n;
      n = n.parentNode;
    }
    return null;
  }
  function hasAttr(attr) {
    return function (n) { return n.hasAttribute(attr); };
  }
  function hasClass(cls) {
    return function (n) { return n.classList && n.classList.contains(cls); };
  }

  /* ---------- 启动与登录 ---------- */
  async function boot() {
    var t0 = Date.now();
    try {
      var li = await api('App/Authentication/Device/signIn',
        { old_key: OLD_KEY, new_key: NEW_KEY });
      if (li && li.code === 200 && li.data && li.data.token) {
        TOKEN = li.data.token;
        TOKEN_ID = li.data.token_id || '';
      }
    } catch (e) {}

    try {
      var mapR = await api('App/Resource/Config/showMap',
        { deviceId: 'ipad-replica', ip: '', code: 'GZ0001' }, { token: TOKEN });
      if (mapR && mapR.code === 200 && mapR.data &&
          typeof mapR.data.referer === 'string' && mapR.data.referer.length) {
        PLAY_REFERER = mapR.data.referer;
      }
    } catch (e) {}

    var navR = await api('App/Resource/Config/getNav', {}, { token: TOKEN });
    if (navR && navR.code === 200 && Array.isArray(navR.data)) NAV = navR.data;
    if (!NAV.length) NAV = [
      { title: '首页', type: 'home' }, { title: '阅读', type: 'read' },
      { title: 'AI剧场', type: 'ai_drama' }, { title: '游戏', type: 'game' },
      { title: '体育', type: 'sport' }, { title: '发现', type: 'discover' },
      { title: '我的', type: 'my' }
    ];

    var pidR = await api('App/Index/indexPid', { pid_type: 1 }, { token: TOKEN });
    if (pidR && pidR.code === 200 && Array.isArray(pidR.data)) TABS = pidR.data;
    if (!TABS.length) TABS = [
      { pid: 1, name: '热门', type: 'recommend' },
      { pid: 3, name: '电影', type: 'video' },
      { pid: 4, name: '国产剧', type: 'video' },
      { pid: 5, name: '动漫', type: 'video' }
    ];

    renderBottom();
    var wait = Math.max(0, 1500 - (Date.now() - t0));
    setTimeout(function () {
      $('splash').classList.add('hidden');
      $('app').classList.remove('hidden');
      showHome();
    }, wait);
  }

  function renderBottom() {
    var h = '';
    NAV.forEach(function (n) {
      h += '<div class="nav-item' + (n.type === curNav ? ' active' : '') + '" data-nav="' + esc(n.type) +
        '" onclick="__tapNav(\'' + jsq(n.type) + '\')">' +
        (n.ico_normal ? img(n.ico_active || n.ico_normal) : '') +
        '<span>' + esc(n.title) + '</span></div>';
    });
    $('bottom').innerHTML = h;
  }

  /* ---------- 首页 / 分类 ---------- */
  function renderTabs() {
    var h = '';
    TABS.forEach(function (t) {
      var pid = t.pid != null ? t.pid : 1;
      h += '<div class="tab' + (Number(pid) === Number(curTab) ? ' active' : '') + '" data-pid="' + esc(pid) +
        '" data-type="' + esc(t.type || '') + '" onclick="__tapTab(' + Number(pid) + ')">' + esc(t.name) + '</div>';
    });
    $('tabs').innerHTML = h;
  }

  function showHome() {
    curNav = 'home';
    renderBottom();
    $('topbar').classList.remove('hidden');
    $('tabs').classList.remove('hidden');
    renderTabs();
    loadTab(curTab);
  }

  async function loadTab(pid) {
    pid = Number(pid);
    curTab = pid;
    var el = $('main');
    el.innerHTML = '<div class="loading"><span class="spinner"></span>加载中…</div>';
    el.scrollTop = 0;
    var tab = TABS.filter(function (t) { return Number(t.pid) === pid; })[0] || {};
    if (tab.type === 'oneLive' && tab.extra) {
      el.innerHTML = '<div class="empty">直播频道：' + esc(tab.extra) + '</div>';
      return;
    }

    var h = '';
    if (pid === 1) {
      var bR = await api('App/IndexList/choiceList', { pid: 1 }, { token: TOKEN });
      var banners = (bR && bR.code === 200 && bR.data && bR.data.list) || [];
      if (banners.length) {
        h += '<div class="banner">' + banners.slice(0, 8).map(function (v) {
          return '<div class="banner-item" data-vod="' + esc(v.vod_id) +
            '" onclick="__tapVod(\'' + jsq(v.vod_id) + '\')">' +
            img(v.c_pic || v.vod_pic) + '<div class="cap">' + esc(v.c_name || v.vod_name) + '</div></div>';
        }).join('') + '</div><div class="banner-dots">' +
          banners.slice(0, 8).map(function (_, i) { return '<span class="dot' + (i === 0 ? ' on' : '') + '"></span>'; }).join('') + '</div>';
      }
    }

    // 所有分类统一先走 App/IndexList/index（与热门一致），失败再尝试 indexList
    var r = await api('App/IndexList/index', { pid: pid }, { token: TOKEN });
    var rows = (r && r.code === 200 && r.data && Array.isArray(r.data.list)) ? r.data.list : [];
    if (rows.length) {
      h += rowsHtml(rows);
    } else {
      var r2 = await api('App/IndexList/indexList', { pid: pid, page: 1 }, { token: TOKEN });
      var list = (r2 && r2.code === 200 && r2.data && Array.isArray(r2.data.list)) ? r2.data.list : [];
      if (list.length) {
        h += '<div class="section"><div class="section-head"><div class="section-title">' +
          esc(tab.name || '全部影片') + '</div><div class="section-more">共 ' +
          esc(r2.data.total || list.length) + ' 部</div></div></div>' +
          '<div class="grid">' + list.map(function (v) { return card(v); }).join('') + '</div>';
      } else {
        h += failHtml('「' + (tab.name || '该分类') + '」加载失败：' +
          ((r && r.msg) || (r2 && r2.msg) || '暂无数据'), 'retryTab');
      }
    }
    el.innerHTML = h;
    var rb = $('retryTab');
    if (rb) rb.addEventListener('click', function () { loadTab(pid); });
  }

  /* ---------- 频道页 ---------- */
  async function showChannel(nav) {
    curNav = nav.type;
    renderBottom();
    $('tabs').classList.add('hidden');
    $('main').innerHTML = '<div class="loading"><span class="spinner"></span>加载中…</div>';
    if (nav.type === 'my') { showMy(); return; }
    var title = nav.title || '频道';
    var path = '', params = {};
    switch (nav.type) {
      case 'discover': path = 'App/NewDiscover/getIndex'; break;
      case 'read': path = 'ant_read/top-menu-icon/index'; break;
      case 'ai_drama': path = 'App/IndexList/indexList'; params = { pid: 81515, page: 1 }; break;
      case 'sport': path = 'App/IndexList/indexList'; params = { pid: 16, page: 1 }; break;
      case 'game': path = 'App/IndexList/indexList'; params = { pid: 24, page: 1 }; break;
      default: break;
    }
    var h = '<div class="section"><div class="section-head"><div class="section-title">' + esc(title) + '</div></div></div>';
    if (path) {
      var r = await api(path, params, { token: TOKEN });
      var list = [];
      if (r && r.code === 200) {
        if (Array.isArray(r.data)) list = r.data;
        else if (r.data && Array.isArray(r.data.list)) list = r.data.list;
      }
      var cards = list.filter(function (v) { return v.vod_id || v.c_pic || v.vod_pic; });
      if (cards.length) {
        h += '<div class="grid">' + cards.map(function (v) { return card(v); }).join('') + '</div>';
      } else {
        h += '<div class="empty">' + esc(title) + '频道暂未开放数据</div>';
      }
    } else {
      h += '<div class="empty">' + esc(title) + '频道暂未开放数据</div>';
    }
    $('main').innerHTML = h;
  }

  async function showMy() {
    var h = '<div class="section"><div class="section-head"><div class="section-title">观看历史</div></div></div>' +
      '<div id="histBox" class="loading"><span class="spinner"></span>加载中…</div>' +
      '<div class="section"><div class="section-head"><div class="section-title">我的收藏</div></div></div>' +
      '<div id="favBox" class="loading"><span class="spinner"></span>加载中…</div>' +
      '<div class="section"><div class="section-title">关于</div><div class="desc">东哥影视 3.0.6.3.1 · iPadOS 复刻版</div></div>';
    $('main').innerHTML = h;
    var hr = await api('App/UserHistory/index', { page: 1, limit: 30 }, { token: TOKEN });
    var hl = (hr && hr.code === 200 && hr.data && hr.data.list) || [];
    $('histBox').innerHTML = hl.length
      ? hl.map(function (v) {
          return '<div class="hist-item" data-vod="' + esc(v.vod_id) +
            '" onclick="__tapVod(\'' + jsq(v.vod_id) + '\')">' +
            img(v.vod_pic || v.pic) + '<div class="hi"><b>' + esc(v.vod_name || v.play_title || '') +
            '</b><span>' + esc(v.play_title || '') + ' · ' + esc(v.add_time || '') + '</span></div></div>';
        }).join('')
      : '<div class="empty">暂无观看记录</div>';
    var fr = await api('App/UserCollect/newIndex', { t_id: '', page: 1, pageSize: 30 }, { token: TOKEN });
    var fd = (fr && fr.code === 200 && fr.data) || {};
    var fl = [].concat.apply([], Object.keys(fd).map(function (k) { return Array.isArray(fd[k]) ? fd[k] : []; }));
    $('favBox').innerHTML = fl.length
      ? '<div class="row">' + fl.map(function (v) { return card(v); }).join('') + '</div>'
      : '<div class="empty">暂无收藏</div>';
  }

  /* ---------- 二级页面栈 ---------- */
  function openPage(title, html) {
    var d = document.createElement('div');
    d.className = 'page';
    d.innerHTML = '<div class="page-head"><button class="back">‹</button><div class="page-title">' +
      esc(title) + '</div></div><div class="page-body">' + html + '</div>';
    document.body.appendChild(d);
    pageStack.push(d);
    d.querySelector('.back').addEventListener('click', closePage);
    return d;
  }
  function closePage() {
    var d = pageStack.pop();
    if (d) d.remove();
  }

  /* ---------- 搜索 ---------- */
  async function showSearch() {
    var d = openPage('搜索', '<div class="search-box"><input placeholder="输入影片名称" id="kwInput">' +
      '<button id="kwGo">搜索</button></div><div class="chips" id="hotChips">热搜加载中…</div>' +
      '<div id="searchBox"></div>');
    var r = await api('App/Index/getSearchInfo', {}, { token: TOKEN });
    var words = [];
    if (r && r.code === 200 && r.data && Array.isArray(r.data['0'])) {
      words = r.data['0'].map(function (x) { return x.vod_name; });
    }
    $('hotChips').innerHTML = words.map(function (w) {
      return '<span class="chip" data-kw="' + esc(w) + '">' + esc(w) + '</span>';
    }).join('');
    function doSearch(kw) {
      if (!kw) return;
      $('kwInput').value = kw;
      $('searchBox').innerHTML = '<div class="loading"><span class="spinner"></span>搜索中…</div>';
      api('App/Index/findMoreVod', { keywords: kw, order_val: 1, search_type: 1 }, { token: TOKEN })
        .then(function (res) {
          var list = (res && res.code === 200 && res.data && res.data.list) || [];
          $('searchBox').innerHTML = list.length
            ? '<div class="grid">' + list.map(function (v) { return card(v); }).join('') + '</div>'
            : '<div class="empty">没有找到相关影片</div>';
        });
    }
    $('kwGo').addEventListener('click', function () { doSearch($('kwInput').value.trim()); });
    $('kwInput').addEventListener('keydown', function (e) { if (e.key === 'Enter') doSearch($('kwInput').value.trim()); });
    d.querySelectorAll('.chip').forEach(function (c) {
      c.addEventListener('click', function () { doSearch(c.getAttribute('data-kw')); });
    });
  }

  /* ---------- 详情与播放 ----------
   * v8: 精确复刻 Android 播放链路（PlayerActivity.j7 / PlayerModel.Y）：
   *   App/Resource/Vod/showOne {d_id} -> vurl_clouds[].id
   *   App/Resource/Vurl/show {vurl_cloud_id, vod_d_id} -> list[].id 才是真实 vurl_id
   *   App/Resource/VurlDetail/showOne {vod_id,domain_type,vurl_id,resolution,type} -> 真实 m3u8
   * 之前把 d_id 当作 vurl_id 直接查 Vod/vurlDetail，取到的是另一部片子的资源，导致内容错位。
   */
  function parseParam(p) {
    var m = {};
    String(p || '').split('&').forEach(function (kv) {
      var i = kv.indexOf('=');
      if (i > 0) m[kv.slice(0, i)] = kv.slice(i + 1);
    });
    return m;
  }
  var VURL_ITEMS = [];
  var VURL_SELECTED = 0;
  var ACTIVE_URLS = [];
  var ACTIVE_URL = null;

  async function showDetail(vodId) {
    vodId = String(vodId || '');
    if (!vodId) return;
    var d = openPage('影片详情', '<div class="loading"><span class="spinner"></span>加载中…</div>');
    var bodyEl = d.querySelector('.page-body');
    var t = String(Math.floor(Date.now() / 1000));
    var r = await api('App/IndexPlay/playInfo',
      { vod_id: vodId, token: TOKEN, token_id: TOKEN_ID, mobile_time: t },
      { token: TOKEN });
    if (pageStack.indexOf(d) < 0) return;
    if (!r || r.code !== 200 || !r.data || !r.data.vodInfo) {
      bodyEl.innerHTML = failHtml('详情加载失败：' + ((r && r.msg) || '请重试'), 'retryDetail');
      $('retryDetail').addEventListener('click', function () {
        pageStack = pageStack.filter(function (x) { return x !== d; });
        d.remove();
        showDetail(vodId);
      });
      return;
    }
    var v = r.data.vodInfo;
    var tags = Array.isArray(v.videoTag) ? v.videoTag : [];
    var cont = v.new_continue || v.vod_continu || '';
    if (cont === '0') cont = '';
    var body = '<div class="detail-hero">' + img(v.vod_pic || v.pic, 'poster') +
      '<div class="detail-info"><h1>' + esc(v.vod_name || '') + '</h1>' +
      '<div class="meta">评分 ' + esc(v.vod_scroe || '—') + ' · ' + esc(v.vod_year || '') +
      ' · ' + esc(v.vod_area || '') + (cont ? '<br>' + esc(cont) : '') +
      '<br>导演：' + esc(v.vod_director || '—') + '</div>' +
      (tags.length ? '<div class="tags">' + tags.map(function (x) { return '<span class="tag">' + esc(x) + '</span>'; }).join('') + '</div>' : '') +
      '</div></div>' +
      '<div class="desc"><b>主演：</b>' + esc(v.vod_actor || '') + '<br><br><b>简介：</b>' +
      esc(v.vod_use_content || '暂无简介') + '</div>' +
      '<div class="btn-row"><button class="btn primary" id="playBtn">▶ 立即播放</button>' +
      '<button class="btn secondary" id="favBtn2">☆ 收藏</button></div>' +
      '<div id="episodeBox" class="episode-box"></div>' +
      '<div id="qualityBox" class="quality-row"></div>';
    var recs = r.data.recommendVod || [];
    if (recs.length) {
      body += '<div class="section"><div class="section-title">相关推荐</div></div>' +
        '<div class="row">' + recs.map(function (x) { return card(x); }).join('') + '</div>';
    }
    bodyEl.innerHTML = body;

    /* 1) 取线路云 ID（Android: App/Resource/Vod/showOne） */
    var cloudId = '';
    var soR = await api('App/Resource/Vod/showOne', { d_id: vodId }, { token: TOKEN });
    if (pageStack.indexOf(d) < 0) return;
    var clouds = (soR && soR.code === 200 && soR.data && Array.isArray(soR.data.vurl_clouds))
      ? soR.data.vurl_clouds : [];
    var mainCloud = clouds.filter(function (c) { return String(c.state || '').toUpperCase() === 'MAIN'; })[0] || clouds[0];
    if (mainCloud && mainCloud.id != null) cloudId = String(mainCloud.id);

    /* 2) 取真实剧集/版本列表，每项 id 才是 vurl_id（Android: App/Resource/Vurl/show） */
    var vlist = [];
    if (cloudId) {
      var vshow = await api('App/Resource/Vurl/show',
        { vurl_cloud_id: cloudId, vod_d_id: vodId }, { token: TOKEN });
      if (pageStack.indexOf(d) < 0) return;
      vlist = (vshow && vshow.code === 200 && vshow.data && Array.isArray(vshow.data.list))
        ? vshow.data.list : [];
    }
    VURL_ITEMS = vlist.map(function (it) {
      var res = it.default_resolution || '1080';
      var playObj = it.play && (it.play[res] || it.play['1080'] || it.play['720']);
      var p = (playObj && playObj.param) || it.default_param || '';
      var m = parseParam(p);
      if (!m.vurl_id && it.id != null) m.vurl_id = String(it.id);
      if (!m.vod_d_id) m.vod_d_id = vodId;
      if (!m.domain_type) m.domain_type = '8';
      if (!m.resolution) m.resolution = String(res);
      if (!m.type) m.type = 'play';
      return {
        id: String(it.id || ''),
        title: it.title || '',
        param: m,
        vip: String(it.pay_playable || '1') === '0'
      };
    }).filter(function (x) { return !!x.param.vurl_id; });
    VURL_SELECTED = 0;
    ACTIVE_URLS = [];
    ACTIVE_URL = null;

    var ebox = $('episodeBox'), qbox = $('qualityBox');
    if (VURL_ITEMS.length) {
      var multi = VURL_ITEMS.length > 1;
      ebox.innerHTML = (multi ? '<div class="section-title">' +
        (VURL_ITEMS.length > 6 ? '选集' : '版本 / 分集') + '</div>' : '') +
        '<div class="episode-grid">' + VURL_ITEMS.map(function (it, i) {
          return '<button class="epbtn' + (i === 0 ? ' on' : '') + (it.vip ? ' vip' : '') +
            '" data-ei="' + i + '" onclick="__tapItem(' + i + ')">' +
            esc(it.title || ('第' + (i + 1) + '项')) + '</button>';
        }).join('') + '</div>';
    } else {
      ebox.innerHTML = '<div class="empty">暂无可用片源，请点右上角刷新后重试</div>';
    }

    window.__tapItem = function (i) {
      markHandled();
      if (pageStack.indexOf(d) < 0) return;
      selectItem(Number(i));
    };
    async function selectItem(i) {
      var it = VURL_ITEMS[i];
      if (!it) return;
      VURL_SELECTED = i;
      var btns = ebox.querySelectorAll('.epbtn');
      for (var k = 0; k < btns.length; k++) {
        btns[k].classList.toggle('on', Number(btns[k].getAttribute('data-ei')) === i);
      }
      qbox.innerHTML = '<div class="loading"><span class="spinner"></span>获取播放地址…</div>';
      var p = it.param;
      /* 3) 与 Android PlayerActivity.j7 等价：用 param 里的真实 vurl_id 取流 */
      var so = await api('App/Resource/VurlDetail/showOne', {
        vod_id: p.vod_d_id, domain_type: p.domain_type, vurl_id: p.vurl_id,
        resolution: p.resolution, type: p.type
      }, { token: TOKEN });
      if (pageStack.indexOf(d) < 0) return;
      ACTIVE_URLS = [];
      if (so && so.code === 200 && so.data && typeof so.data === 'object' && so.data.url) {
        ACTIVE_URLS = [{
          url: so.data.url,
          name: (so.data.resolution || p.resolution) + 'P',
          resolution: so.data.resolution || p.resolution
        }];
      }
      if (!ACTIVE_URLS.length) {
        /* 等价备用：按真实 vurl_id 调 App/Resource/Vod/vurlDetail */
        var qR = await api('App/Resource/Vod/vurlDetail', { vurl_id: p.vurl_id }, { token: TOKEN });
        if (pageStack.indexOf(d) < 0) return;
        ACTIVE_URLS = (qR && qR.code === 200 && Array.isArray(qR.data)) ? qR.data : [];
      }
      ACTIVE_URL = ACTIVE_URLS.length ? ACTIVE_URLS[0] : null;
      if (!ACTIVE_URL || !ACTIVE_URL.url) {
        qbox.innerHTML = '<div class="empty">' + esc((so && so.msg) || '暂无可播放地址') + '</div>';
        return;
      }
      qbox.innerHTML = ACTIVE_URLS.map(function (u, j) {
        return '<button class="qbtn' + (j === 0 ? ' on' : '') + '" data-i="' + j +
          '" onclick="__tapQuality(' + j + ')">' + esc(u.name || u.resolution) + '</button>';
      }).join('');
    }
    window.__tapQuality = function (j) {
      markHandled();
      var btns = qbox.querySelectorAll('.qbtn');
      for (var k = 0; k < btns.length; k++) {
        btns[k].classList.toggle('on', Number(btns[k].getAttribute('data-i')) === j);
      }
      ACTIVE_URL = ACTIVE_URLS[Number(j)] || null;
    };
    if (VURL_ITEMS.length) selectItem(0);

    $('playBtn').addEventListener('click', function () {
      var it = VURL_ITEMS[VURL_SELECTED] || {};
      if (!ACTIVE_URL || !ACTIVE_URL.url) { toast('暂无可播放地址'); return; }
      var title = (v.vod_name || '') + (it.title ? ' · ' + it.title : '') +
        (ACTIVE_URLS.length > 1 ? ' · ' + (ACTIVE_URL.name || ACTIVE_URL.resolution) : '');
      bridge('playvideo', {
        url: ACTIVE_URL.url, vodId: vodId, vurlId: it.param.vurl_id || vodId,
        title: title, referer: PLAY_REFERER, ua: 'okhttp/3.15', rate: 1
      });
      api('App/UserHistory/add', {
        token: TOKEN, token_id: TOKEN_ID, vod_id: vodId,
        play_title: title, play_url: ACTIVE_URL.url, totaltime: '0', nowtime: '0', episode: it.title || ''
      }, { token: TOKEN });
    });
    $('favBtn2').addEventListener('click', function () {
      api('App/UserCollect/add', { token: TOKEN, token_id: TOKEN_ID, vod_id: vodId }, { token: TOKEN })
        .then(function (res) {
          if (res && res.code === 200) { $('favBtn2').textContent = '★ 已收藏'; toast('已加入收藏'); }
          else toast((res && res.msg) || '收藏失败');
        });
    });
  }

  /* ---------- 内联 onclick 入口 ---------- */
  window.__tapVod = function (id) {
    markHandled();
    toast('正在打开…');
    showDetail(id);
  };
  window.__tapTab = function (pid) {
    markHandled();
    var allTabs = $('tabs').querySelectorAll('.tab');
    for (var i = 0; i < allTabs.length; i++) {
      if (Number(allTabs[i].getAttribute('data-pid')) === Number(pid)) allTabs[i].classList.add('active');
      else allTabs[i].classList.remove('active');
    }
    loadTab(Number(pid));
  };
  window.__retryCur = function () { markHandled(); loadTab(curTab); };
  window.__tapNav = function (type) {
    markHandled();
    var n = NAV.filter(function (x) { return x.type === type; })[0] || { type: type };
    if (n.type === 'home') showHome();
    else showChannel(n);
  };

  /* 原生 UITapGestureRecognizer 命中兜底：
   * iOS 13 WKWebView 在嵌套滚动容器里可能吞掉 touch→click，
   * 原生把手势坐标传进来，用 getBoundingClientRect 命中最近的可交互元素，
   * 再直接 .click() 触发内联 onclick / addEventListener，绕开触摸分发。 */
  var TAP_SELECTOR = '[data-vod],[data-pid],[data-nav],[data-ei],[data-i],.qbtn,.epbtn,.chip,.btn,.back,.icon-btn,.refresh-btn,.section-more,#searchBtn,#brandBtn,#retryTab';
  window.__nativeTap = function (x, y) {
    if (Date.now() - __lastHandled < 500) return 'skip';
    var nodes = document.querySelectorAll(TAP_SELECTOR);
    var best = null, bestArea = 1e18;
    for (var i = 0; i < nodes.length; i++) {
      var n = nodes[i], r = n.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) continue;
      if (x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) {
        var area = r.width * r.height;
        if (area < bestArea) { bestArea = area; best = n; }
      }
    }
    if (!best) return 'miss';
    markHandled();
    var tag = best.getAttribute('data-vod') || best.getAttribute('data-pid') ||
              best.getAttribute('data-nav') || best.className || best.id || 'el';
    bridge('log', { msg: 'nativeTap hit ' + tag + ' area=' + Math.round(bestArea) });
    best.click();
    return 'hit:' + tag;
  };

  function refreshCurrent() {
    markHandled();
    toast('正在刷新…');
    if (curNav === 'home') loadTab(curTab);
    else if (curNav === 'my') showMy();
    else {
      var n = NAV.filter(function (x) { return x.type === curNav; })[0] || { type: curNav };
      showChannel(n);
    }
  }
  window.__refresh = refreshCurrent;

  $('brandBtn').addEventListener('click', showHome);
  $('searchBtn').addEventListener('click', showSearch);
  $('historyBtn').addEventListener('click', function () { showMy(); setTimeout(function () { if ($('histBox')) $('histBox').scrollIntoView(); }, 400); });
  $('favBtn').addEventListener('click', function () { showMy(); setTimeout(function () { if ($('favBox')) $('favBox').scrollIntoView(); }, 400); });
  $('refreshBtn').addEventListener('click', refreshCurrent);

  /* ---------- 主内容区下拉刷新 ---------- */
  function setupPullRefresh() {
    var main = $('main');
    var startY = 0, pulling = false, activated = false, tip = null;
    function showTip(txt) {
      if (!tip) {
        tip = document.createElement('div');
        tip.className = 'refresh-tip';
        main.parentNode.insertBefore(tip, main);
      }
      tip.textContent = txt;
      tip.classList.add('show');
    }
    function hideTip() {
      if (tip) { tip.classList.remove('show'); }
    }
    main.addEventListener('touchstart', function (e) {
      if (main.scrollTop > 2 || !e.touches || e.touches.length !== 1) return;
      startY = e.touches[0].clientY;
      pulling = true; activated = false;
    }, { passive: true });
    main.addEventListener('touchmove', function (e) {
      if (!pulling || !e.touches || e.touches.length !== 1) return;
      var dy = e.touches[0].clientY - startY;
      if (dy > 55 && main.scrollTop <= 2) {
        if (!activated) { activated = true; showTip('松开立即刷新'); }
      } else if (activated && dy < 30) {
        activated = false; hideTip();
      }
    }, { passive: true });
    main.addEventListener('touchend', function () {
      if (!pulling) return;
      pulling = false;
      if (activated) {
        activated = false;
        showTip('正在刷新…');
        refreshCurrent();
        setTimeout(hideTip, 900);
      } else hideTip();
    }, { passive: true });
  }
  setupPullRefresh();

  window.__tbNativeError = function (m) { toast('播放失败：' + m); };
  window.__tbNativeClosed = function () {};
  window.__tbNativeEnded = function () {};

  boot().then(function () {
    var q = new URLSearchParams(location.search);
    if (q.get('vod')) showDetail(q.get('vod'));
    else if (q.get('search')) showSearch();
    else if (q.get('tab')) loadTab(Number(q.get('tab')));
  });
})();
