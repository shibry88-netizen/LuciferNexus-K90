/* ══════════════════════════════════════════════════════════
   LuciferNexus v3 — 界面逻辑
   所有 shell 逻辑集中在 scripts/ui/ctl.sh，
   此处只发短命令，避免 WebUI 桥截断长命令 / heredoc。
   ══════════════════════════════════════════════════════════ */
(function () {
  'use strict';

  var MODDIR = '/data/adb/modules/LuciferNexus';
  var CTL = 'sh "' + MODDIR + '/scripts/ui/ctl.sh"';
  var LS_THEME = 'lnx.theme.v3';
  var LS_RATE = 'lnx.rate.v3';

  function $(id) { return document.getElementById(id); }
  function qsa(sel, root) { return Array.prototype.slice.call((root || document).querySelectorAll(sel)); }
  function setText(el, v) { if (el && v !== undefined && v !== null) el.textContent = v; }

  // ro.soc.model 返回型号串，展示时换成人能读的平台名；未收录的原样显示
  function socName(s) {
    if (!s) return '';
    var k = String(s).toUpperCase();
    if (k.indexOf('SM8750') === 0) return '骁龙 8 Elite';
    if (k.indexOf('SM8650') === 0) return '骁龙 8 Gen 3';
    if (k.indexOf('SM8550') === 0) return '骁龙 8 Gen 2';
    if (k.indexOf('SM8475') === 0) return '骁龙 8+ Gen 1';
    if (k.indexOf('SM8450') === 0) return '骁龙 8 Gen 1';
    return s;
  }

  var toastTimer = null;
  function toast(msg) {
    var t = $('toast');
    if (!t) return;
    t.textContent = msg;
    t.classList.add('is-show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { t.classList.remove('is-show'); }, 2400);
  }

  function fmtUptime(sec) {
    sec = Math.max(0, Math.floor(sec || 0));
    if (!sec) return '--';
    var d = Math.floor(sec / 86400);
    var h = Math.floor((sec % 86400) / 3600);
    var m = Math.floor((sec % 3600) / 60);
    var s = sec % 60;
    if (d > 0) return d + ' 天 ' + h + ' 时';
    if (h > 0) return h + ' 时 ' + m + ' 分';
    if (m > 0) return m + ' 分';
    return s + ' 秒';
  }

  function num(v, fallback) {
    var n = parseFloat(v);
    return isFinite(n) ? n : (fallback === undefined ? 0 : fallback);
  }

  /* ─────────── shell 执行桥 ─────────── */
  // KernelSU / Magisk WebUI 的桥对命令长度与 heredoc 敏感，
  // 因此这里只发送极短的单行命令（< 120 字符）。
  var _queue = [];
  var _running = 0;
  var _MAX_CONC = 2;      // 桥多为串行，2 足够且不互相阻塞
  var _seq = 0;
  var EXEC_TIMEOUT = 12000;

  function rawExec(cmd, timeout) {
    return new Promise(function (resolve) {
      var settled = false;
      var timer = setTimeout(function () { done(124, '', 'timeout'); }, timeout || EXEC_TIMEOUT);

      function done(code, out, err) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve({ code: code || 0, out: out || '', err: err || '' });
      }

      try {
        // KernelSU 新版 webui 桥
        if (window.webui && typeof window.webui.exec === 'function') {
          window.webui.exec(cmd, function (c, o, e) { done(c, o, e); });
          return;
        }
        // KernelSU ksu 桥
        if (typeof ksu !== 'undefined' && ksu && typeof ksu.exec === 'function') {
          var cb = 'lnxcb' + (++_seq);
          window[cb] = function (errno, stdout, stderr) {
            delete window[cb];
            done(errno, stdout, stderr);
          };
          try {
            var ret = ksu.exec(cmd, '{}', cb);
            // 少数实现同步返回结果而不触发回调
            if (typeof ret === 'string') done(0, ret, '');
            else if (ret && ret.then) {
              ret.then(function (x) { done(x && x.errno, x && x.stdout, x && x.stderr); });
            }
          } catch (e1) {
            // 不支持三参数签名 → 退回同步取值
            try {
              var r = ksu.exec(cmd);
              if (typeof r === 'string') { done(0, r, ''); return; }
              if (r && typeof r === 'object') { done(r.errno, r.stdout, r.stderr); return; }
            } catch (e2) { /* 交给超时 */ }
          }
          return;
        }
        // Magisk su 桥
        if (typeof su !== 'undefined' && su && typeof su.exec === 'function') {
          su.exec(cmd, function (o, e) { e ? done(1, '', e) : done(0, o, ''); });
          return;
        }
        // 浏览器预览兜底
        fetch('/api/exec', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ cmd: cmd })
        }).then(function (r) { return r.text(); })
          .then(function (t) { done(0, t, ''); })
          .catch(function () { done(1, '', 'no-bridge'); });
      } catch (err) {
        done(1, '', String(err));
      }
    });
  }

  function pump() {
    // 写操作（urgent）走独立通道：详情页的 status 要遍历游戏目录，慢的时候
    // 会占满普通槽位，保存/切换命令就会排队到 12s 超时，看起来像「点了没反应」。
    var task = null, i;
    for (i = 0; i < _queue.length; i++) {
      if (_queue[i].urgent) { task = _queue.splice(i, 1)[0]; break; }
    }
    if (!task) {
      if (_running >= _MAX_CONC || !_queue.length) return;
      task = _queue.shift();
    }
    _running++;
    rawExec(task.cmd, task.timeout).then(function (res) {
      _running--;
      task.resolve(res);
      pump();
    });
    pump();
  }

  function exec(cmd, urgent, timeout) {
    return new Promise(function (resolve) {
      var task = { cmd: cmd, resolve: resolve, urgent: !!urgent, timeout: timeout };
      if (urgent) _queue.unshift(task); else _queue.push(task);
      pump();
    });
  }

  // 调用 ctl.sh
  function ctl(args, urgent, timeout) {
    return exec(CTL + ' ' + args, urgent, timeout);
  }

  /* ─────────── 解析 KEY:VALUE ─────────── */
  function parseKV(out) {
    var map = { __cpus: [] };
    (out || '').split('\n').forEach(function (line) {
      line = line.replace(/\r$/, '');
      var i = line.indexOf(':');
      if (i <= 0) return;
      var k = line.slice(0, i).toUpperCase();
      var v = line.slice(i + 1);
      if (k === 'CPU') {
        var s = v.split(':');
        map.__cpus.push({ idx: num(s[0]), cur: num(s[1]), max: num(s[2]) });
        return;
      }
      if (map[k] === undefined) map[k] = v;
    });
    return map;
  }

  /* ─────────── 主题 ─────────── */
  var mql = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;

  function resolveTheme(mode) {
    if (mode === 'auto') return (mql && mql.matches) ? 'dark' : 'light';
    return mode === 'dark' ? 'dark' : 'light';
  }

  function applyTheme(mode) {
    var real = resolveTheme(mode);
    document.documentElement.setAttribute('data-theme', real);
    var meta = document.querySelector('meta[name="theme-color"]');
    if (meta) meta.setAttribute('content', real === 'dark' ? '#0A0D13' : '#F1F3F6');
    var btn = $('theme-btn');
    if (btn) {
      btn.innerHTML = real === 'dark'
        ? '<svg viewBox="0 0 24 24" fill="none" aria-hidden="true"><path d="M20.5 14.2A8.6 8.6 0 1 1 9.8 3.5a7 7 0 0 0 10.7 10.7Z" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/></svg>'
        : '<svg viewBox="0 0 24 24" fill="none" aria-hidden="true"><circle cx="12" cy="12" r="4.2" stroke="currentColor" stroke-width="1.6"/><path d="M12 3v2M12 19v2M3 12h2M19 12h2M5.6 5.6l1.4 1.4M17 17l1.4 1.4M18.4 5.6 17 7M7 17l-1.4 1.4" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/></svg>';
    }
    qsa('#theme-seg button').forEach(function (b) {
      b.classList.toggle('is-active', b.getAttribute('data-theme-set') === mode);
    });
    try { localStorage.setItem(LS_THEME, mode); } catch (e) {}
  }

  function loadTheme() {
    // 默认暗色：这套界面按工业仪表盘的暗底设计，浅色为备选
    var mode = 'dark';
    try { mode = localStorage.getItem(LS_THEME) || 'dark'; } catch (e) {}
    if (mode !== 'light' && mode !== 'dark' && mode !== 'auto') mode = 'dark';
    applyTheme(mode);
    return mode;
  }

  /* ─────────── 状态 ─────────── */
  var state = {
    page: 'home',
    pid: '',
    uptimeBase: 0,
    uptimeAt: 0,
    rate: 3000,
    features: {},
    logCat: '',
    detailId: '',
    bridge: 'unknown',   // unknown | ok | fail
    busy: false,
    fpsTpl: '',
    fpsFull: false,
    isXiaomi: true,      // 默认放行，只有明确读到 IS_XIAOMI:0 才锁
    deepSupport: true,
    sceneSupport: true,  // Scene 配置只有 8 Elite 一套
    baaSupported: true,  // 本机是否部署了 BAA 抗老化服务
    boostOn: false,      // 极限充电加速（dtbo）当前是否已写入
    boostInfo: null,     // 极限充电加速的机型/参数信息（status 返回）
    dexRunning: false,   // dex2oat 已安装应用优化是否在运行
    dexScope: 'third',   // dex2oat 优化范围：third | all
    deviceLabel: ''
  };

  var PAGE_LOADERS = {
    home: refreshHome,
    power: refreshPower,
    features: loadFeatures,
    logs: refreshLog,
    settings: function () { loadPaths(); },
    detail: loadDetail
  };

  /* ─────────── 配置路径 ─────────── */
  function loadPaths() {
    var el = $('conf-path');
    if (!el) return Promise.resolve();
    return ctl('paths').then(function (r) {
      var map = {};
      (r.out || '').split('\n').forEach(function (l) {
        var i = l.indexOf(':');
        if (i > 0) map[l.slice(0, i).trim()] = l.slice(i + 1).trim();
      });
      if (map.DATA) el.textContent = map.DATA + '/config';
    });
  }

  function go(page) {
    state.page = page;
    qsa('.page').forEach(function (p) {
      p.classList.toggle('is-active', p.getAttribute('data-page') === page);
    });
    qsa('.dock-item').forEach(function (b) {
      b.classList.toggle('is-active', b.getAttribute('data-nav') === page);
    });
    var loader = PAGE_LOADERS[page];
    if (loader) loader();
    var vp = $('viewport');
    if (vp) vp.scrollTop = 0;
  }

  /* ─────────── 概览 ─────────── */
  function renderCpu(map) {
    var box = $('cpu-list');
    if (!box) return;
    var list = (map.__cpus || []).slice().sort(function (a, b) { return a.idx - b.idx; });
    if (!list.length) {
      if (!box.querySelector('.cpu-empty')) box.innerHTML = '<div class="cpu-empty">暂无频率数据</div>';
      return;
    }
    if (box.querySelectorAll('.cpu-row').length !== list.length) {
      var html = '';
      for (var k = 0; k < list.length; k++) {
        html += '<div class="cpu-row">' +
                  '<span class="cpu-name">C' + k + '</span>' +
                  '<div class="cpu-track"><div class="cpu-bar" style="transform:scaleX(0)"></div></div>' +
                  '<span class="cpu-freq">--</span>' +
                '</div>';
      }
      box.innerHTML = html;
    }
    var rows = box.querySelectorAll('.cpu-row');
    for (var j = 0; j < list.length && j < rows.length; j++) {
      var ratio = list[j].max > 0 ? Math.min(1, list[j].cur / list[j].max) : 0;
      var bar = rows[j].querySelector('.cpu-bar');
      var freq = rows[j].querySelector('.cpu-freq');
      if (bar) bar.style.transform = 'scaleX(' + ratio.toFixed(3) + ')';
      if (freq) freq.textContent = list[j].cur > 0 ? (list[j].cur / 1000000).toFixed(2) + ' GHz' : '休眠';
    }
  }

  function coreCount(present) {
    if (!present) return '';
    var m = present.match(/^(\d+)-(\d+)$/);
    if (m) return (parseInt(m[2], 10) - parseInt(m[1], 10) + 1) + ' 核';
    return present.split(',').length + ' 核';
  }

  function setEnginePill(ok, label) {
    var pill = $('engine-pill');
    if (pill) {
      pill.setAttribute('data-state', ok ? 'on' : 'off');
      setText($('engine-pill-text'), label);
    }
  }

  function refreshHome() {
    if (state.busy) return;
    state.busy = true;
    return ctl('status').then(function (r) {
      state.busy = false;
      var out = r.out || '';
      if (!out.trim()) {
        // 无输出：若自检已判定桥不可用才提示，否则静默等待（桥注入可能有延迟）
        if (state.bridge === 'fail') {
          setEnginePill(false, '未连接');
          setText($('hero-state'), '未连接到模块');
          setText($('hero-note'), 'WebUI 未能读取模块状态，请在设置页运行自检');
        }
        return;
      }
      state.bridge = 'ok';

      var m = parseKV(out);
      var running = /^\d+$/.test((m.PID || '').trim());
      state.pid = running ? m.PID.trim() : '';
      state.uptimeBase = running ? num(m.UP) : 0;
      state.uptimeAt = Date.now();

      var hero = $('hero-card');
      if (hero) hero.setAttribute('data-state', running ? 'on' : 'off');
      setEnginePill(true, running ? '运行中' : '未运行');
      setText($('hero-engine'), running ? 'RUN' : 'IDLE');
      setText($('hero-state'), running ? '引擎已就绪' : '引擎未运行');
      setText($('hero-note'), running
        ? '线程亲和性与优先级策略持续生效'
        : '点击下方按钮启动调度引擎');
      setText($('m-pid'), running ? state.pid : '--');
      setText($('m-uptime'), running ? fmtUptime(state.uptimeBase) : '--');
      var eb = (m.EBPF || '0:0').split(':');
      var ebAvail = num(eb[0]) === 1, ebOn = num(eb[1]) === 1;
      setText($('m-ebpf'), ebAvail ? (ebOn ? '已加载' : '待命') : '未启用');

      var btn = $('btn-toggle-engine');
      if (btn) {
        btn.disabled = false;
        btn.textContent = running ? '停用引擎' : '启动引擎';
        btn.classList.toggle('is-danger', running);
      }

      var dev = m.MARKET || m.MODEL || m.BRAND || '--';
      state.deviceLabel = dev;
      if (m.IS_XIAOMI === '0') state.isXiaomi = false;
      else if (m.IS_XIAOMI === '1') state.isXiaomi = true;
      state.deepSupport = m.DEEP_SUPPORT !== '0';
      state.sceneSupport = m.SCENE_SUPPORT !== '0';
      state.baaSupported = m.BAA_SUPPORT !== '0';
      if (m.SOC_NAME) setText($('brand-sub'), m.SOC_NAME + ' · 调度核心');
      setText($('i-device'), dev);
      setText($('i-soc'), m.SOC || '--');
      setText($('i-arch'), m.ABI || '--');
      setText($('i-cores'), coreCount(m.PRESENT) || '--');
      setText($('brand-sub'), (m.SOC ? socName(m.SOC) + ' · ' : '') + '调度核心');
      setText($('about-device'), dev);
      // 版本取自 module.prop，升级后自动跟随，不再写死
      var mver = m.MODULE_VERSION ? 'v' + m.MODULE_VERSION : 'v--';
      setText($('about-ver'), m.SOC ? mver + ' · ' + socName(m.SOC) : mver);

      renderCpu(m);
    }, function () {
      state.busy = false;
    });
  }

  // 运行时长本地递增，避免频繁请求
  setInterval(function () {
    if (state.page !== 'home' || !state.uptimeBase) return;
    var elapsed = (Date.now() - state.uptimeAt) / 1000;
    setText($('m-uptime'), fmtUptime(state.uptimeBase + elapsed));
  }, 1000);

  /* ─────────── 启停 ─────────── */
  function toggleEngine() {
    var btn = $('btn-toggle-engine');
    var running = !!state.pid;
    if (btn) { btn.disabled = true; btn.textContent = running ? '停用中…' : '启动中…'; }
    var act = running ? 'stop' : 'start';
    ctl(act, true).then(function (r) {
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) {
        toast(running ? '引擎已停用' : '引擎已启动');
      } else {
        toast(out.replace(/^ERR:/, '') || '操作无响应');
      }
      setTimeout(refreshHome, 700);
    });
  }

  /* ─────────── 充电页 ─────────── */
  // USB 充电协议枚举（高通 pmic 常见 real_type 取值）
  var PROTO_NAME = {
    SDP: 'USB 标准口', DCP: 'DCP 5V', OCP: 'OCP', CDP: 'CDP',
    PD: 'USB PD', PD_DRP: 'USB PD', PD_PPS: 'PD PPS', PPS: 'PD PPS',
    HVDCP: 'QC 高压', HVDCP2: 'QC 2.0', HVDCP3: 'QC 3.0',
    HVDCP_3: 'QC 3.0', HVDCP_3P5: 'QC 3.0+', HVDCP_2: 'QC 2.0',
    QC2: 'QC 2.0', QC3: 'QC 3.0', FLOAT: '非标充电器', USB_FLOAT: '非标充电器',
    ACA: 'ACA 配件', APPLE_BRICK_ID: 'Apple 2.4A', WIRELESS: '无线充电',
    USB: 'USB 已连接', Unknown: '未知', None: '无'
  };

  function protoLabel(t) {
    var k = String(t || '').trim();
    if (!k) return '未连接';
    if (PROTO_NAME[k]) return PROTO_NAME[k];
    var up = k.toUpperCase();
    if (PROTO_NAME[up]) return PROTO_NAME[up];
    return k;
  }

  function refreshPower() {
    return ctl('charge status').then(function (r) {
      if (!r.out) return;
      var m = kv(r.out);

      var status = (m.S || '').trim();
      var level = num(m.L, -1);
      var cur = Math.abs(num(m.C));
      var vol = num(m.V);
      var temp = num(m.T);
      var full = num(m.F);

      // 单位归一：µA/µV 与 mA/mV 混用
      var curA = cur > 100000 ? cur / 1e6 : (cur > 0 ? cur / 1000 : 0);
      var volV = vol > 100000 ? vol / 1e6 : (vol > 1000 ? vol / 1000 : vol);
      var tempC = temp > 200 ? temp / 10 : temp;
      var watt = curA * volV;

      var charging = (status === 'Charging' || status === 'Full');
      var connected = (m.USB_ON === '1') || (!!status && status !== 'Discharging' && status !== 'Unknown');

      var pct = level >= 0 ? Math.min(100, level) : 0;
      setText($('bat-pct'), level >= 0 ? String(Math.round(pct)) : '--');
      var barFill = $('bat-bar-fill');
      if (barFill) barFill.style.width = pct + '%';

      var stateEl = $('bat-state');
      if (stateEl) {
        var label = status === 'Charging' ? '正在充电'
          : status === 'Full' ? '已充满'
          : status === 'Discharging' ? '放电中'
          : status === 'Not charging' ? '未充电'
          : (status || '未连接');
        stateEl.textContent = label;
        stateEl.classList.toggle('is-charging', charging);
      }
      setText($('bat-sub'), charging && watt > 0.1
        ? '当前约 ' + watt.toFixed(1) + ' W 输入'
        : (connected ? '已连接电源，未处于充电状态' : '当前使用电池供电'));

      setText($('m-watt'), watt > 0.05 ? watt.toFixed(1) : '--');
      setText($('m-current'), curA > 0 ? (curA >= 1 ? curA.toFixed(2) : Math.round(curA * 1000) + 'm') : '--');
      setText($('m-voltage'), volV > 0 ? volV.toFixed(2) : '--');
      setText($('m-temp'), tempC > 0 ? tempC.toFixed(1) : '--');

      /* —— 协议识别：优先直接读节点，读不到才退化为功率推断 —— */
      var rt = (m.USB_TYPE || '').trim();
      if (rt === '-') rt = '';
      var rtSrc = (m.USB_TYPE_SRC || '').trim();
      var rtNode = (m.USB_TYPE_NODE || '').trim();
      var pd = (m.PD || '').trim();
      var vmax = num(m.VMAX, 0);
      var imax = num(m.IMAX, 0);
      var limitW = (vmax > 0 && imax > 0) ? (vmax / 1e6) * (imax / 1e6) : 0;
      var ver = (m.VER || '').trim();
      var badge = $('chg-proto');
      var detail = $('chg-proto-detail');
      var name = rt ? protoLabel(rt) : '未连接';
      var bstate = '0';
      var dtext = '插入充电器后读取握手结果';

      if (connected) {
        if (rt && rtSrc === 'direct') {
          bstate = '1';
          dtext = '直读 ' + (rtNode || 'usb/real_type');
          if (limitW > 0) {
            dtext += ' · 合同 ' + (vmax / 1e6).toFixed(0) + 'V/' + (imax / 1e6).toFixed(1) + 'A，上限 ' + limitW.toFixed(0) + 'W';
          }
          if (/^(SDP|CDP)$/i.test(rt)) {
            bstate = 'warn';
            dtext = '标准 USB 数据口（' + rt.toUpperCase() + '）· 电流受 500mA～1.5A 限制';
          } else if (/FLOAT/i.test(rt)) {
            bstate = 'warn';
            dtext = '非标充电器（FLOAT）· 未完成协议握手';
          } else if (/^(DCP|OCP)$/i.test(rt)) {
            bstate = 'warn';
            dtext = 'BC1.2 普通充电器 · 无高压协商';
          }
        } else if (watt > 20) {
          /* 没有协议节点时才允许推断，并且必须标明是推断 */
          name = '快充 · 推断';
          bstate = 'warn';
          dtext = '无协议节点 · 仅按 ' + watt.toFixed(1) + 'W 推断';
        } else if (watt > 0.5) {
          bstate = 'warn';
          dtext = '仅 ' + watt.toFixed(1) + 'W · 未进入快充，检查线材、充电器与接口';
        } else {
          dtext = '已连接但未取电，可能处于旁路或限流状态';
        }
        /* 第三方适配器在小米机型上的典型特征：PD 已协商但私有认证未通过 */
        if (pd === '1' && ver === '0' && /PD|PPS/i.test(rt)) {
          dtext += ' · 私有认证未通过，功率被压在 27W 档';
        }
      }
      if (badge) {
        badge.textContent = connected ? name : '未连接';
        badge.setAttribute('data-on', bstate);
      }
      if (detail) detail.textContent = dtext;

      setText($('chg-usb'), m.USB_ON === '1' ? '已连接' : (connected ? '未知' : '未连接'));
      setText($('chg-pd'), pd === '1' ? '已协商' : (pd === '0' ? '未协商' : '--'));

      var ccv = (m.CC || '').trim();
      var ccEl = $('chg-cc');
      if (ccEl) {
        ccEl.textContent = ccv === 'cc1' ? '正插 · CC1'
          : ccv === 'cc2' ? '反插 · CC2'
          : ccv === 'none' ? '未检测'
          : (connected ? '未上报' : '--');
        ccEl.title = (m.CC_RAW && m.CC_RAW !== '-')
          ? ('原始值 ' + m.CC_RAW + ' @ ' + (m.CC_SRC || '-'))
          : '内核未导出 CC 方向节点，可在下方“导出充电节点”查看完整清单';
      }

      var limEl = $('chg-limit');
      if (limEl) {
        limEl.textContent = limitW > 0
          ? (vmax / 1e6).toFixed(0) + 'V·' + (imax / 1e6).toFixed(1) + 'A·' + limitW.toFixed(0) + 'W'
          : '--';
      }
      setText($('chg-ver'), ver === '1' ? '已通过' : (ver === '0' ? '未通过' : '--'));
      setText($('chg-xm'), m.XM === '1' ? '可用' : '缺失');

      if (full > 0) {
        var mAh = full > 100000 ? Math.round(full / 1000) : Math.round(full);
        setText($('bat-capacity'), mAh + ' mAh');
      } else {
        setText($('bat-capacity'), '--');
      }

      var gearEl = $('gear-value');
      if (gearEl) gearEl.textContent = (m.GEAR && /^\d+$/.test(m.GEAR)) ? m.GEAR : '—';

      var fsw = $('fast-switch');
      if (fsw && !fsw.dataset.busy) fsw.checked = (m.FAST || '0').trim() === '1';

      var sw = $('bypass-switch');
      if (sw && !sw.dataset.busy) sw.checked = (m.BP || '0').trim() === '1';

      refreshChargeBoost();
    });
  }

  function toggleFastCharge(on) {
    var sw = $('fast-switch');
    if (sw) sw.dataset.busy = '1';
    ctl('charge fast ' + (on ? 'on' : 'off'), true).then(function (r) {
      if (sw) delete sw.dataset.busy;
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) {
        toast(on ? '亮屏快充已开启（已解除温控降档）' : '亮屏快充已关闭（交回官方温控）');
      } else if (out.indexOf('no-xm-node') >= 0) {
        toast('本机没有厂商充电节点，无法使用该功能');
        if (sw) sw.checked = !on;
      } else {
        toast(out.replace(/^ERR:/, '') || '操作失败');
        if (sw) sw.checked = !on;
      }
      setTimeout(refreshPower, 700);
    });
  }

  function stepGear(delta) {
    var el = $('gear-value');
    var cur = el && /^\d+$/.test(el.textContent) ? parseInt(el.textContent, 10) : null;
    if (cur === null) { toast('未读取到厂商档位节点'); return; }
    var next = cur + delta;
    if (next < 0) next = 0;
    if (next > 40) next = 40;
    if (next === cur) return;
    ctl('charge gear ' + next, true).then(function (r) {
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) {
        if (el) el.textContent = String(next);
        toast('档位已设为 ' + next + (next > cur ? '（更保守）' : '（更放开）'));
      } else {
        toast(out.indexOf('node-reject') >= 0 ? '节点拒绝了该值' : '设置失败');
      }
    });
  }

  function probeCharge() {
    var box = $('chg-probe-out');
    if (box) { box.textContent = '读取中…'; box.classList.add('is-show'); }
    return ctl('charge probe', true).then(function (r) {
      var out = (r.out || '').trim();
      if (box) {
        box.textContent = out || '（未读取到任何充电节点）';
        box.classList.add('is-show');
      }
      var mf = out.match(/FILE=(.+)/);
      toast(out ? (mf ? '已导出：' + mf[1] : '节点已导出') : '未读取到节点');
    });
  }

  /* ─────────── 极限充电加速（dtbo，危险功能）─────────── */
  function renderChargeBoost(m) {
    var btn = $('chg-boost-btn');
    var sub = $('chg-boost-state');
    if (!btn || !sub) return;
    if ((m.SUPPORTED || '0') === '0') {
      state.boostOn = false;
      state.boostInfo = null;
      btn.disabled = true;
      btn.textContent = '不支持';
      btn.classList.remove('is-on');
      sub.textContent = '仅支持小米/红米骁龙 SM8750/8850/8950/8975 机型，当前机型不可用';
      return;
    }
    var st = (m.STATE || 'none').trim();
    var locked = (m.LOCKED || '0') === '1';
    var pend = (m.PENDING || '0') === '1';
    var name = (m.MODEL || '本机').trim();
    var mx = (m.MX || '20500').trim();
    var mi = (m.MI || '').trim();
    var gen = (m.GEN || '0') === '1';
    state.boostInfo = { name: name, mx: mx, mi: mi, gen: gen, soc: (m.SOC || '').trim() };
    var cur = (m.I && m.I !== '-')
      ? (m.I + 'mA / ' + (m.T && m.T !== '-' ? m.T + '℃' : '--') + ' / 关机 ' + (m.V || '--') + 'mV')
      : '';
    if (locked && st !== 'mod' && !(st === 'stock' && pend)) {
      state.boostOn = false;
      btn.disabled = true;
      btn.textContent = '已锁定';
      btn.classList.remove('is-on');
      sub.textContent = 'Bootloader 已锁定，改写 dtbo 会导致无法开机，已禁用（需先解锁 BL）';
      return;
    }
    btn.disabled = false;
    if (st === 'mod') {
      state.boostOn = true;
      btn.textContent = '还原';
      btn.classList.add('is-on');
      sub.textContent = pend
        ? ('已写入 dtbo' + (cur ? '（' + cur + '）' : '') + '，重启后生效')
        : ('已生效' + (cur ? '：' + cur : ''));
    } else if (st === 'changed') {
      state.boostOn = false;
      btn.textContent = '开启';
      btn.classList.remove('is-on');
      sub.textContent = '检测到 dtbo 已被系统更新或其它工具还原，可重新写入';
    } else if (st === 'stock' && pend) {
      state.boostOn = false;
      btn.textContent = '开启';
      btn.classList.remove('is-on');
      sub.textContent = '已还原原厂 dtbo，重启后生效';
    } else {
      state.boostOn = false;
      btn.textContent = '开启';
      btn.classList.remove('is-on');
      sub.textContent = '改写 dtbo 充电参数表（' + name + (gen ? ' · 通用模式' : '') + '：' + mx + 'mA / 55℃ / 关机 2800mV）';
    }
  }

  function refreshChargeBoost() {
    if (!$('chg-boost-btn')) return Promise.resolve();
    return ctl('charge boost status').then(function (r) {
      if (r.out) renderChargeBoost(kv(r.out));
    });
  }

  function openChargeBoostConfirm() {
    var bi = state.boostInfo || {};
    var name = bi.name || '本机';
    var mx = bi.mx || '20500';
    var mi = bi.mi || '';
    var gen = !!bi.gen;
    var spec = '快充电流 ' + mx + 'mA' + (mi ? '（原厂约 ' + mi + 'mA）' : '') + '、断充温度 55℃、关机电压 2800mV';
    dangerConfirm({
      title: '极限充电加速（改写 dtbo 分区）',
      body: '此功能融合 Xiaomi-charge-boost 的 dtbo 改写：把充电参数写入本机 dtbo 分区（' + spec + '），写入后需要重启才生效。当前机型：' + name + (gen ? '（未收录机型，通用逐项比对模式）' : '') + '。',
      list:
        '<li><b>直接改写 dtbo 分区</b>：属于系统级分区修改并重算 AVB 哈希；写入异常可能导致无法开机（bootloop），极端情况需线刷官方包救砖。</li>' +
        '<li><b>超过原厂充电规格</b>：快充电流提到 ' + mx + 'mA' + (mi ? '（原厂约 ' + mi + 'mA）' : '') + '、断充温度由 48℃ 放到 55℃，机身与电池发热明显增加，长期使用会加速电池老化，存在过热风险。</li>' +
        '<li><b>降低关机电压</b>：关机阈值降到 2800mV（原厂约 2850~3050mV），电池放电更深，可能影响电池寿命。</li>' +
        '<li><b>系统更新会使修改失效</b>：OTA 或刷机覆盖 dtbo 后参数丢失，模块记录可能与分区不一致而提示异常。</li>' +
        '<li><b>必须已解锁 Bootloader</b>：BL 锁定时本功能会直接拒绝执行（改写 dtbo 无法重算 vbmeta 签名，会导致无法开机）。</li>' +
        '<li><b>仅适配小米/红米骁龙 SM8750/8850/8950/8975 机型</b>；未收录机型走通用逐项比对，只写与已收录原厂值吻合的项。</li>'
    }, function () {
      toast('正在写入 dtbo，请勿断电…');
      ctl('charge boost on', true, 60000).then(function (r) {
        var out = (r.out || '').trim();
        if (/^OK/.test(out)) toast('已写入 dtbo，重启后生效');
        else toast('开启失败：' + (out.replace(/^ERR:/, '') || '未知错误'));
        refreshChargeBoost();
        setTimeout(refreshPower, 500);
      });
    });
  }

  function restoreChargeBoost() {
    toast('正在还原原厂 dtbo…');
    ctl('charge boost off', true, 60000).then(function (r) {
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) toast('已还原原厂 dtbo，重启后生效');
      else toast('还原失败：' + (out.replace(/^ERR:/, '') || '未知错误'));
      refreshChargeBoost();
      setTimeout(refreshPower, 500);
    });
  }

  function toggleBypass(on) {
    var sw = $('bypass-switch');
    if (sw) sw.dataset.busy = '1';
    ctl('bypass ' + (on ? 'on' : 'off'), true).then(function (r) {
      if (sw) delete sw.dataset.busy;
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) toast(on ? '旁路供电已开启' : '旁路供电已关闭');
      else {
        toast(out.replace(/^ERR:/, '') || '操作失败');
        if (sw) sw.checked = !on;
      }
      setTimeout(refreshPower, 800);
    });
  }

  /* ─────────── 功能模块 ─────────── */
  var FEATURE_META = {
    'nexus-core': { name: '线程调度', desc: '核心亲和性与线程优先级调度', tag: '核心',
               icon: '<path d="M4 7h6M14 7h6M4 17h6M14 17h6" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/><circle cx="12" cy="7" r="2.2" stroke="currentColor" stroke-width="1.6"/><circle cx="9" cy="17" r="2.2" stroke="currentColor" stroke-width="1.6"/>' },
    scene:   { name: 'Scene 调度', desc: '场景化性能策略接管', tag: '场景',
               icon: '<path d="M4 18V9M9.3 18V5M14.6 18v-6M20 18v-9" stroke="currentColor" stroke-width="1.8" stroke-linecap="round"/>' },
    mvt:     { name: '动态温控', desc: '按温度动态调整频率与充电', tag: '温控',
               icon: '<path d="M12 3.5v9" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/><circle cx="12" cy="16" r="4.2" stroke="currentColor" stroke-width="1.7"/>' },
    'nexus-cache': { name: '缓存感知', desc: '依据缓存层级优化任务放置', tag: '缓存',
               icon: '<rect x="4" y="4" width="16" height="16" rx="3.5" stroke="currentColor" stroke-width="1.6"/><path d="M4 9.5h16M9.5 4v16" stroke="currentColor" stroke-width="1.4" opacity=".6"/>' },
    dex2oat: { name: 'dex2oat 微调', desc: '编译参数优化，加快应用冷启动', tag: '编译',
               icon: '<path d="m9 8-4 4 4 4M15 8l4 4-4 4" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>' },
    vulkan:  { name: 'Vulkan 渲染', desc: '图形驱动渲染路径增强', tag: '图形',
               icon: '<path d="m12 3 8 4.6v9.8L12 21l-8-4.6V7.6L12 3Z" stroke="currentColor" stroke-width="1.6" stroke-linejoin="round"/><path d="m12 9.4 3.4 2v4L12 17.4l-3.4-2v-4L12 9.4Z" stroke="currentColor" stroke-width="1.3" opacity=".65"/>' }
  };

  var FEATURE_ORDER = ['nexus-core', 'scene', 'mvt', 'nexus-cache', 'dex2oat', 'vulkan', 'gamefreq', 'gamefps', 'batteryunlock', 'cloudcontrol'];

  FEATURE_META['cloudcontrol'] = {
    name: '云控治理', desc: '冻结小米云端下发的性能策略，避免锁帧与限频', tag: '系统',
    icon: '<path d="M7.4 18.2a4.2 4.2 0 0 1-.6-8.4 5.6 5.6 0 0 1 10.8-1.2 4.8 4.8 0 0 1-.4 9.6H7.4Z" stroke="currentColor" stroke-width="1.55" stroke-linejoin="round"/><path d="M9.2 14.4h5.6" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/><path d="M12 11.6v5.6" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/>'
  };

  FEATURE_META['gamefreq'] = {
    name: '游戏定频', desc: '进入游戏后把 CPU / GPU 锁在用户选定档位', tag: '频率',
    icon: '<path d="M12 20.5a8.5 8.5 0 1 1 8.5-8.5" stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/><path d="M12 12l4.2-4.2" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"/><circle cx="12" cy="12" r="1.9" fill="currentColor"/><path d="M18.5 6.5 21 4" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/>'
  };

  FEATURE_META['gamefps'] = {
    name: '游戏帧率', desc: '整机伪装机型解锁帧率白名单', tag: '游戏',
    icon: '<path d="M4 16.5V9.8c0-.9.7-1.6 1.6-1.6h2.1c.5 0 1-.2 1.3-.6l1.4-1.6c.4-.4.9-.6 1.4-.6h3.4c.5 0 1 .2 1.4.6l1.4 1.6c.3.4.8.6 1.3.6h2.1c.9 0 1.6.7 1.6 1.6v6.7c0 .9-.7 1.6-1.6 1.6H5.6c-.9 0-1.6-.7-1.6-1.6Z" stroke="currentColor" stroke-width="1.5"/><circle cx="12" cy="13.2" r="3.1" stroke="currentColor" stroke-width="1.5"/><path d="M17.6 10.6h.01" stroke="currentColor" stroke-width="2" stroke-linecap="round"/>'
  };

  FEATURE_META['batteryunlock'] = {
    name: '电池解容', desc: '禁用 BAA 老化降压，让系统重新认回被策略压住的容量', tag: '危险',
    danger: true, xiaomiOnly: true,
    icon: '<rect x="3" y="7" width="15" height="10" rx="2.6" stroke="currentColor" stroke-width="1.5"/><path d="M20 10.5v3" stroke="currentColor" stroke-width="2" stroke-linecap="round"/><path d="M8.2 10.2v3.6" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"/><path d="m11.4 9.4 2.6 5.2M14 9.4l-2.6 5.2" stroke="currentColor" stroke-width="1.4" stroke-linecap="round"/>'
  };

  /* ─────────── 危险功能确认（5 秒倒计时，灰→蓝）─────────── */
  // 规格：打开前必须弹提示；确认按钮前 5 秒为灰色禁用，倒计时结束转蓝才可点。
  function dangerConfirm(opt, onOk) {
    var root = $('modal-root');
    if (!root) {
      if (window.confirm(opt.title + '\n' + opt.body)) onOk();
      return;
    }
    root.innerHTML =
      '<div class="modal-mask" id="dmask">' +
        '<div class="modal-card is-danger" role="dialog" aria-modal="true" aria-labelledby="dm-title">' +
          '<div class="modal-badge">危险功能</div>' +
          '<h3 id="dm-title">' + opt.title + '</h3>' +
          '<p>' + opt.body + '</p>' +
          (opt.list ? '<ul class="modal-list">' + opt.list + '</ul>' : '') +
          '<p class="modal-warn">后果自负 · 请确认你已了解上述风险</p>' +
          '<div class="modal-actions">' +
            '<button class="btn btn-ghost" id="dm-cancel">取消</button>' +
            '<button class="btn btn-danger-solid is-locked" id="dm-ok" disabled>请等待 5 秒</button>' +
          '</div>' +
        '</div>' +
      '</div>';
    root.setAttribute('aria-hidden', 'false');

    var ok = $('dm-ok'), cancel = $('dm-cancel'), mask = $('dmask');
    var left = 5;
    var timer = setInterval(function () {
      left--;
      if (left > 0) { ok.textContent = '请等待 ' + left + ' 秒'; return; }
      clearInterval(timer);
      ok.disabled = false;
      ok.classList.remove('is-locked');
      ok.classList.add('is-ready');     // 灰 → 蓝，此刻才可点
      ok.textContent = '确定开启';
    }, 1000);

    function close() {
      clearInterval(timer);
      root.innerHTML = '';
      root.setAttribute('aria-hidden', 'true');
    }
    cancel.addEventListener('click', close);
    mask.addEventListener('click', function (e) { if (e.target === mask) close(); });
    ok.addEventListener('click', function () {
      if (ok.disabled) return;
      close();
      onOk();
    });
  }

  /* ─────────── 电池解容详情页 ─────────── */
  function buSupportText(m) {
    if (m.SUPPORTED !== '1') return '本机未检测到 BAA 服务';
    if (m.ENABLED === '1' && m.ACTIVE === '1') return '已生效';
    if (m.ENABLED === '1') return '已配置，重启后生效';
    return '未启用';
  }

  function renderBatteryUnlock() {
    var meta = FEATURE_META['batteryunlock'];

    ctl('batteryunlock status').then(function (r) {
      var m = kv(r.out || '');
      var xiaomi = m.XIAOMI !== '0';
      var sup = m.SUPPORTED === '1';
      var on = m.ENABLED === '1';
      var ov = m.OVERRIDE === '1';
      var act = m.ACTIVE === '1';
      var pids = (m.PIDS || '无');
      var hasData = m.DATA === '1';
      var hasBak = m.BACKUP === '1';

      var note;
      if (!xiaomi) note = '当前设备不是小米/红米/POCO，本功能在 shell 层已硬禁用。';
      else if (!sup) note = '本机没有部署 BAA 抗老化服务，不存在老化降压，无需解容。';
      else if (!on) note = '开启后需完整重启（关机再开机）才生效，系统软重启/仅重启界面无效；生效后充电截止电压回到出厂未降压值。';
      else if (act) note = 'BAA 已停止且覆盖文件就位，当前处于解容状态。';
      else note = '覆盖文件已创建，但服务仍在运行。需完整重启（关机再开机）才会彻底阻断，软重启无效。';

      var actRow = on
        ? rowHtml('bu-restore', '恢复原厂策略', '移除覆盖文件并还原学习数据，重启后 BAA 重新接管')
        : rowHtml('bu-backup', '备份学习数据', '把 BAA 当前的电芯参数存一份，便于回滚');

      var html = heroHtml(meta.icon, '电池解容', 'BAA 老化降压禁用 · 危险操作') +
        '<div class="danger-banner"><b>危险功能</b><span>禁用后电池失去厂商老化降压保护。长期高温满电会加速衰减，极端情况有鼓包风险。使用后果自负。</span></div>' +
        cardHtml('当前状态',
          specRow('解容开关', buSupportText(m), on) +
          specRow('BAA 服务', sup ? '已检测到' : '不存在') +
          specRow('覆盖文件', ov ? '已就位' : '未创建') +
          specRow('运行进程', pids === '无' ? '未运行' : pids) +
          specRow('学习数据', hasData ? '存在' : '已清空') +
          specRow('数据备份', hasBak ? '已备份' : '无') +
          specRow('程序路径', m.BIN || '--'),
          note) +
        cardHtml('原理',
          '<div class="dcard-note">小米的 BAA 抗老化服务会在循环次数上升、SOH 下降后，按预置策略下调充电截止电压（FvDown）。这就是「标称 7100mAh、系统只认 6800mAh」的来源。' +
          '本功能让该服务不再启动，充电电压回到出厂未降压值。</div>' +
          '<div class="row-hint">它不会让衰减的电芯变新，只释放被策略压住的那部分。电池真实 SOH 不变。</div>') +
        cardHtml('动作', actRow);

      detailShell(meta, html);
      $('detail-switch-wrap').style.display = (xiaomi && sup) ? '' : 'none';
      bindBatteryUnlockActions(m, on);
    }, function () {
      detailShell(meta, '<div class="dcard"><div class="dcard-note">读取解容状态超时，请稍后重试。</div></div>');
    });
  }

  function bindBatteryUnlockActions(m, on) {
    var restore = $('bu-restore');
    if (restore) restore.addEventListener('click', function () {
      ctl('batteryunlock off', true).then(function (r) {
        var ok = /^OK/.test((r.out || '').trim());
        toast(ok ? '已恢复原厂策略，重启后 BAA 重新接管' : '恢复失败');
        if (ok) { state.features['batteryunlock'] = 'disabled'; }
        loadFeatures();
        setTimeout(function () { if (state.detailId === 'batteryunlock') renderBatteryUnlock(); }, 500);
      });
    });

    var bak = $('bu-backup');
    if (bak) bak.addEventListener('click', function () {
      ctl('batteryunlock backup', true).then(function (r) {
        toast(/^OK/.test((r.out || '').trim()) ? '学习数据已备份' : '备份失败');
        renderBatteryUnlock();
      });
    });
  }

  /* ─────────── 功能详情二级页 ─────────── */
  function kv(out) {
    var map = {};
    (out || '').split('\n').forEach(function (l) {
      l = l.replace(/\r$/, '');
      var i = l.indexOf(':');
      if (i > 0 && map[l.slice(0, i)] === undefined) map[l.slice(0, i)] = l.slice(i + 1);
    });
    return map;
  }

  function detailShell(meta, bodyHtml) {
    // meta 里没有 id 字段，必须用 state.detailId 兜底；否则开关永远读 undefined
    // 落到默认值 enabled，表现为「详情页开关恒为开启、点一下反被当成关闭」。
    var fid = meta.id || state.detailId;
    $('detail-eyebrow').textContent = meta.eyebrow || 'Module';
    $('detail-title').textContent = meta.name;
    var sw = $('detail-switch');
    sw.checked = (state.features[fid] || 'enabled') === 'enabled';
    sw.disabled = (state.features[fid] || 'enabled') === 'uninstalled';
    $('detail-switch-wrap').style.display = meta.noSwitch ? 'none' : '';
    $('detail-body').innerHTML = bodyHtml;
  }

  function heroHtml(icon, title, sub) {
    return '<div class="detail-hero"><div class="detail-hero-icon"><svg viewBox="0 0 24 24" fill="none">' +
      icon + '</svg></div><div class="detail-hero-text"><b>' + title + '</b><span>' + sub + '</span></div></div>';
  }

  function cardHtml(title, inner, note) {
    return '<div class="dcard"><div class="dcard-h">' + title + '</div>' + inner +
      (note ? '<div class="dcard-note">' + note + '</div>' : '') + '</div>';
  }

  function rowHtml(id, title, sub, action) {
    return '<button class="drow" id="' + id + '"><div class="drow-t">' + title +
      (sub ? '<div class="drow-s">' + sub + '</div>' : '') +
      '</div><div class="drow-a">' + (action || '›') + '</div></button>';
  }

  function specRow(k, v, accent) {
    return '<div class="spec-row"><span class="spec-k">' + k +
      '</span><span class="spec-v' + (accent ? ' is-accent' : '') + '">' + v + '</span></div>';
  }

  /* —— 线程调度 —— */
  function renderCoreDetail() {
    var meta = FEATURE_META['nexus-core'];
    ctl('conf-info').then(function (r) {
      var m = kv(r.out);
      var html = heroHtml(meta.icon, 'Nexus Core', '按线程类型与缓存层级分配 CPU 亲和性') +
        cardHtml('当前线程配置',
          specRow('配置文件', m.NAME || 'applist.conf') +
          specRow('规则条数', (m.LINES || '0') + ' 条', true) +
          specRow('配置路径', '外部目录 /config'),
          '配置存放在 /data/adb/LuciferNexus/config，覆盖安装不会被清空。') +
        cardHtml('操作',
          rowHtml('d-core-start', '启动引擎', '立即拉起调度进程') +
          rowHtml('d-core-stop', '停止引擎', '停止调度并释放线程绑定') +
          rowHtml('d-core-reload', '重载配置', '重新读取线程配置文件'));
      detailShell(meta, html);
      bindCoreActions();
    });
  }

  function bindCoreActions() {
    function act(cmd, okText) {
      toast('执行中…');
      ctl(cmd, true).then(function (r) {
        toast(/^OK/.test((r.out || '').trim()) ? okText : ((r.out || '').replace(/^ERR:/, '') || '执行失败'));
        setTimeout(refreshHome, 900);
      });
    }
    var b;
    if ((b = $('d-core-start'))) b.onclick = function () { act('start', '引擎已启动'); };
    if ((b = $('d-core-stop'))) b.onclick = function () { act('stop', '引擎已停止'); };
    if ((b = $('d-core-reload'))) b.onclick = function () { act('restart', '配置已重载'); };
  }

  /* —— Scene 调度 —— */
  function renderSceneDetail() {
    var meta = FEATURE_META['scene'];
    ctl('scene').then(function (r) {
      var m = kv(r.out);
      var cur = m.MODE || 'hp';
      var html = heroHtml(meta.icon, 'Scene 场景调度', '当前生效：' + (m.ACTIVE || '未同步')) +
        cardHtml('调度模式',
          '<div class="opt2" id="scene-opt">' +
            '<button data-scene="hp" class="' + (cur === 'hp' ? 'is-on' : '') + '">高性能<small>优先帧率与响应</small></button>' +
            '<button data-scene="lp" class="' + (cur === 'lp' ? 'is-on' : '') + '">低功耗<small>优先续航与温控</small></button>' +
          '</div>',
          '切换后需重启模块生效。Scene 配置仅保留骁龙 8 Elite（SM8750）版本。');
      detailShell(meta, html);
      qsa('#scene-opt button').forEach(function (b) {
        b.onclick = function () {
          ctl('scene set ' + b.getAttribute('data-scene'), true).then(function (r) {
            if (/^OK/.test((r.out || '').trim())) {
              qsa('#scene-opt button').forEach(function (x) { x.classList.remove('is-on'); });
              b.classList.add('is-on');
              toast('Scene 模式已切换，重启模块后生效');
            } else toast('切换失败');
          });
        };
      });
    });
  }

  /* —— 动态温控：四档 —— */
  var PROFILE_DESC = {
    eco:     '限制 CPU 与 GPU 上限，收紧温度墙到 40℃，优先续航与低温。',
    balance: '日常推荐。CPU 上限 75~80%，GPU 70%，温度墙 44℃。',
    perf:    'CPU 与 GPU 全放开，温度墙放宽到 48℃，游戏与重载场景更跟手。',
    max:     '全部解锁并关闭温度墙，GPU 锁定最高频。发热明显，仅建议插电或散热背夹使用。'
  };
  var PROFILE_LABEL = { eco: '省电', balance: '平衡', perf: '高性能', max: '极致' };

  function renderMvtDetail() {
    var meta = FEATURE_META['mvt'];
    ctl('thermal').then(function (r) {
      var m = kv(r.out);
      var cur = m.PROFILE || 'balance';
      var opts = '';
      ['eco', 'balance', 'perf', 'max'].forEach(function (p) {
        opts += '<button data-prof="' + p + '" class="' + (cur === p ? 'is-on' : '') + '">' +
          PROFILE_LABEL[p] + '</button>';
      });
      // 解析 OPT:<序号>:<档位>:<名称>:<cpu%>:<gpu%>:<温度墙> 多行
      var specs = '';
      (r.out || '').split('\n').forEach(function (line) {
        var mm = line.match(/^OPT:(\d+):([a-z]+):([^:]+):([^:]+):([^:]+):([^:]+)/);
        if (!mm || mm[2] !== cur) return;
        var cpu = mm[4].split('/');
        specs = specRow('CPU 小核 / 大核上限', cpu[0] + '% / ' + cpu[1] + '%') +
                specRow('GPU 频率上限', mm[5] + '%') +
                specRow('温度墙', mm[6] === '0' ? '不限制' : mm[6] + '℃', true);
      });
      // 实际生效频率
      var live = '';
      var pols = [];
      Object.keys(m).forEach(function (k) {
        if (/^POL\d+$/.test(k)) pols.push(m[k]);
      });
      pols.forEach(function (v, i) {
        var seg = v.split(':');
        if (!seg[1]) return;
        live += specRow('CPU 簇 ' + i, (Number(seg[1]) / 1000).toFixed(0) + ' MHz');
      });
      if (m.GPU) live += specRow('GPU 上限', (Number(m.GPU) / 1000000).toFixed(0) + ' MHz', true);

      var html = heroHtml(meta.icon, '四档性能策略', '当前：' + (PROFILE_LABEL[cur] || '平衡')) +
        cardHtml('选择档位', '<div class="seg" id="prof-seg">' + opts + '</div>' +
          '<div class="seg-hint" id="prof-hint">' + PROFILE_DESC[cur] + '</div>') +
        cardHtml('档位规格', specs) +
        (live ? cardHtml('当前实际生效', live) : '') +
        cardHtml('操作', rowHtml('d-mvt-restart', '重启温控服务', '档位切换后若未生效可尝试'));
      detailShell(meta, html);
      qsa('#prof-seg button').forEach(function (b) {
        b.onclick = function () {
          var p = b.getAttribute('data-prof');
          if (p === cur) return;
          toast('正在切换到「' + PROFILE_LABEL[p] + '」…');
          ctl('thermal set ' + p, true).then(function (r) {
            if (/^PROFILE|^OK/.test((r.out || '').trim())) {
              qsa('#prof-seg button').forEach(function (x) { x.classList.remove('is-on'); });
              b.classList.add('is-on');
              $('prof-hint').textContent = PROFILE_DESC[p];
              toast('已切换为「' + PROFILE_LABEL[p] + '」，立即生效');
              setTimeout(renderMvtDetail, 1600);
            } else toast('切换失败');
          });
        };
      });
      var rb = $('d-mvt-restart');
      if (rb) rb.onclick = function () {
        ctl('mvt-restart', true).then(function () { toast('温控服务已重启'); setTimeout(renderMvtDetail, 1200); });
      };
    });
  }

  /* —— 缓存感知 —— */
  function renderCacheDetail() {
    var meta = FEATURE_META['nexus-cache'];
    detailShell(meta,
      heroHtml(meta.icon, 'Nexus Cache', '依据缓存层级优化任务放置') +
      cardHtml('工作方式',
        specRow('调度依据', 'L3 缓存拓扑') +
        specRow('作用对象', '后台与轻负载线程') +
        specRow('默认状态', '随模块启动'),
        '该功能为二进制守护进程，无额外可调参数。关闭后需重启模块才能彻底退出。') +
      cardHtml('操作', rowHtml('d-cache-restart', '重启缓存守护', '重新拉起 nexus-cache 进程')));
    var b = $('d-cache-restart');
    if (b) b.onclick = function () {
      ctl('feat off nexus-cache', true).then(function () {
        setTimeout(function () {
          ctl('feat on nexus-cache', true).then(function () { toast('缓存守护已重启'); });
        }, 700);
      });
    };
  }

  /* —— dex2oat —— */
  var DEX_MODES = [
    { id: 'speed-profile', name: '按热点编译', sub: '默认，平衡启动速度与空间' },
    { id: 'speed', name: '全量编译', sub: '启动最快，占用空间更大' },
    { id: 'everything', name: '全部编译', sub: '最激进，首次开机耗时明显' },
    { id: 'verify', name: '仅校验', sub: '最省空间，启动略慢' }
  ];
  var dexPollTimer = null;

  function stopDexPoll() {
    if (dexPollTimer) { clearInterval(dexPollTimer); dexPollTimer = null; }
  }

  function dexNum(v) {
    var n = parseInt(v, 10);
    return isNaN(n) ? 0 : n;
  }

  function dexDur(sec) {
    sec = Math.max(0, Math.floor(sec || 0));
    var m = Math.floor(sec / 60), s = sec % 60;
    return m > 0 ? (m + ' 分 ' + s + ' 秒') : (s + ' 秒');
  }

  function dexTime(ts) {
    ts = dexNum(ts);
    if (!ts) return '';
    var d = new Date(ts * 1000);
    function p(n) { return n < 10 ? '0' + n : '' + n; }
    return p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  function renderDexRun(m) {
    var box = $('dex-run-box'), btn = $('dex-run-btn');
    if (!box || !btn) return;
    var running = (m.RUNNING || '0') === '1';
    var total = dexNum(m.TOTAL), done = dexNum(m.DONE), ok = dexNum(m.OK), fail = dexNum(m.FAIL);
    if (running) {
      var pct = total > 0 ? Math.min(100, Math.round(done * 100 / total)) : 0;
      var cur = m.CURRENT || '';
      var elapsed = Math.floor(Date.now() / 1000) - dexNum(m.START);
      box.innerHTML =
        '<div class="dex-prog"><div class="dex-prog-fill" style="width:' + pct + '%"></div></div>' +
        '<div class="dex-prog-text">正在优化 ' + (cur || '准备中') + '（' + done + '/' + (total || '?') + '）</div>' +
        '<div class="dex-prog-sub">成功 ' + ok + ' · 失败 ' + fail + ' · 已用时 ' + dexDur(elapsed) + '</div>';
      btn.textContent = '停止优化';
      btn.classList.remove('btn-primary');
      btn.classList.add('btn-ghost');
    } else {
      btn.textContent = '开始优化已安装应用';
      btn.classList.add('btn-primary');
      btn.classList.remove('btn-ghost');
      if (m.FINISH && total > 0) {
        var head = m.STOPPED === '1' ? '已手动停止' : (m.STOPPED === '2' ? '任务被中断' : '上次完成');
        box.innerHTML = '<div class="dex-prog-text">' + head + '：成功 ' + ok + ' · 失败 ' + fail +
          ' · 共 ' + total + ' 个 · 用时 ' + dexDur(dexNum(m.FINISH) - dexNum(m.START)) +
          (dexTime(m.FINISH) ? '（' + dexTime(m.FINISH) + '）' : '') + '</div>';
      } else {
        box.innerHTML = '';
      }
    }
  }

  function startDexPoll() {
    stopDexPoll();
    function tick() {
      if (state.page !== 'detail' || state.detailId !== 'dex2oat' || !$('dex-run-box')) { stopDexPoll(); return; }
      ctl('dex compile status').then(function (r) {
        var m = kv(r.out || '');
        var was = !!state.dexRunning;
        state.dexRunning = m.RUNNING === '1';
        renderDexRun(m);
        if (was && !state.dexRunning) toast(m.STOPPED === '1' ? '已停止优化' : '优化完成');
        if (!state.dexRunning) stopDexPoll();
      });
    }
    dexPollTimer = setInterval(tick, 1500);
  }

  function renderDexDetail() {
    var meta = FEATURE_META['dex2oat'];
    stopDexPoll();
    ctl('dex').then(function (r) {
      var m = kv(r.out);
      var cur = m.MODE || 'speed-profile';
      var btns = DEX_MODES.map(function (o) {
        return '<button data-dex="' + o.id + '" class="' + (cur === o.id ? 'is-on' : '') + '">' +
          o.name + '<small>' + o.sub + '</small></button>';
      }).join('');
      state.dexScope = state.dexScope || 'third';
      var scopeBtns =
        '<button data-scope="third" class="' + (state.dexScope === 'third' ? 'is-on' : '') + '">第三方应用<small>约 ' +
          (m.APPS_THIRD || '--') + ' 个，耗时更短</small></button>' +
        '<button data-scope="all" class="' + (state.dexScope === 'all' ? 'is-on' : '') + '">全部应用<small>约 ' +
          (m.APPS_ALL || '--') + ' 个，含系统应用</small></button>';
      detailShell(meta,
        heroHtml(meta.icon, 'dex2oat 编译优化', '调整应用安装与运行期的编译策略') +
        '<div class="dcard"><div class="dcard-h">编译模式</div><div class="opt2" id="dex-opt">' +
        btns + '</div><div class="dcard-note">切换后立即写入系统属性，对新安装的应用生效。</div></div>' +
        '<div class="dcard"><div class="dcard-h">优化已安装应用</div><div class="opt2" id="dex-scope">' +
        scopeBtns + '</div>' +
        '<button class="btn btn-primary dex-run-btn" id="dex-run-btn" type="button">开始优化已安装应用</button>' +
        '<div id="dex-run-box"></div>' +
        '<div class="dcard-note">按上方当前编译模式对已安装应用立即重新编译（dex2oat），完成后启动更快；' +
        '耗时数分钟，建议插电并保持散热，期间可正常使用。</div></div>');
      qsa('#dex-scope button').forEach(function (b) {
        b.onclick = function () {
          if (state.dexRunning) { toast('优化进行中，无法切换范围'); return; }
          state.dexScope = b.getAttribute('data-scope');
          qsa('#dex-scope button').forEach(function (x) { x.classList.toggle('is-on', x === b); });
        };
      });
      qsa('#dex-opt button').forEach(function (b) {
        b.onclick = function () {
          if (state.dexRunning) { toast('优化进行中，无法切换编译模式'); return; }
          ctl('dex set ' + b.getAttribute('data-dex'), true).then(function (r2) {
            if (/^OK/.test((r2.out || '').trim())) {
              cur = b.getAttribute('data-dex');
              qsa('#dex-opt button').forEach(function (x) { x.classList.remove('is-on'); });
              b.classList.add('is-on');
              toast('编译模式已切换');
            } else toast('切换失败');
          });
        };
      });
      var runBtn = $('dex-run-btn');
      if (runBtn) runBtn.onclick = function () {
        if (state.dexRunning) {
          ctl('dex compile stop', true).then(function () { toast('正在停止，当前应用完成后退出'); });
          return;
        }
        if (cur === 'verify') { toast('仅校验模式不会优化，请先切换到按热点/全量编译'); return; }
        ctl('dex compile start ' + state.dexScope, true, 20000).then(function (r2) {
          var out = (r2.out || '').trim();
          if (out.indexOf('ERR:busy') >= 0) { toast('已有优化任务在运行'); state.dexRunning = true; startDexPoll(); return; }
          if (out.indexOf('ERR:verify') >= 0) { toast('仅校验模式不会优化，请先切换编译模式'); return; }
          if (/^OK/.test(out)) {
            toast('已开始优化，可切到后台等待');
            state.dexRunning = true;
            renderDexRun({ RUNNING: '1', TOTAL: '0', DONE: '0', OK: '0', FAIL: '0', CURRENT: '', START: String(Math.floor(Date.now() / 1000)) });
            startDexPoll();
          } else toast('启动失败');
        });
      };
      ctl('dex compile status').then(function (r3) {
        var sm = kv(r3.out || '');
        state.dexRunning = sm.RUNNING === '1';
        renderDexRun(sm);
        if (state.dexRunning) startDexPoll();
      });
    });
  }

  /* —— Vulkan —— */
  function renderVulkanDetail() {
    var meta = FEATURE_META['vulkan'];
    detailShell(meta,
      heroHtml(meta.icon, 'Vulkan 渲染', 'HWUI 渲染后端切换为 skiavk') +
      cardHtml('当前版本',
        specRow('Vulkan API', '1.4', true) +
        specRow('渲染后端', 'skiavk') +
        specRow('要求', 'Android 15 (SDK 35) 及以上'),
        'Vulkan 1.4 是 Khronos 现行最新版本，Android 16 起新机强制支持。' +
        '开启后系统 UI 与应用绘制走 Vulkan 路径，降低驱动层开销。') +
      cardHtml('已启用特性',
        specRow('动态渲染', 'enable_dynamic_rendering') +
        specRow('同步 2', 'synchronization2') +
        specRow('描述符索引', 'descriptor_indexing') +
        specRow('纹理缓存', '88 MB') +
        specRow('图层缓存', '64 MB')));
  }

  /* —— 云控治理 —— */
  function renderCloudDetail() {
    var meta = FEATURE_META['cloudcontrol'];
    ctl('cloud status').then(function (r) {
      var m = kv(r.out);
      var frozen = (m.FROZEN || '0').trim() === '1';
      var prop = (m.PROP || '').trim();
      var dbOk = (m.DB_OK || '0').trim() === '1';
      var dbKb = parseInt(m.DB_KB || '0', 10) || 0;
      var dbMt = (m.DB_MTIME || '-').trim();
      var jp = (m.JOYOSE_PID || '0').trim();
      var dev = (m.DEVICE || '').trim();
      var known = (m.DEVICE_KNOWN || '0').trim() === '1';

      var devText = dev && dev !== '未知'
        ? dev + (known ? '（K90 系列，云端有下发）' : '')
        : '未识别';

      var dbText = dbOk
        ? (dbKb >= 1024 ? (dbKb / 1024).toFixed(1) + ' MB' : dbKb + ' KB') + ' · ' + dbMt
        : '未生成';

      var html = heroHtml(meta.icon, '云控治理',
          frozen ? '已冻结 · 云端策略不再覆盖本地设置'
                 : '正常拉取 · 可能被下发限频策略') +
        cardHtml('云端状态',
          specRow('冻结属性', prop === '（未设置）' ? '未设置（等同允许拉取）' : prop,
                  frozen) +
          specRow('Joyose', jp !== '0' ? '运行中 · PID ' + jp : '未运行') +
          specRow('云控数据库', dbText) +
          specRow('设备代号', devText, known && !frozen),
          '云控配置缓存在 /data/data/com.xiaomi.joyose/databases/teg_config.db，' +
          'Joyose 每次拉取前会读 persist.sys.sc_allow_conn，为 0 时跳过云端连接。') +
        cardHtml('治理',
          rowSwitch('d-cc-freeze', '冻结云控拉取',
            '阻止 Joyose 从云端覆盖策略（保留计步、伪基站防护等本地功能）', frozen) +
          '<div class="freq-empty" style="margin-top:10px">' +
          (frozen
            ? '已冻结。重启 Joyose 后生效；本地已有的策略仍会执行，只是不会再被云端更新。'
            : '未冻结。云控可能按机型下发温度降帧表、屏幕驱动层帧率锁与大核基线，' +
              '表现为「温度不高却掉帧」「游戏内设 120 帧仍锁 90」。') + '</div>') +
        cardHtml('云控通常限制什么',
          '<div class="cc-list">' +
          '<div class="cc-item"><b>屏幕驱动层帧率锁</b><span>novatek_gex_fps_limit，' +
          '按包名锁帧，游戏内怎么调都无效</span></div>' +
          '<div class="cc-item"><b>温度降帧表</b><span>dynamic_fps_global，' +
          '43℃ 锁 90 帧、45℃ 锁 60 帧这类温度-帧率对照</span></div>' +
          '<div class="cc-item"><b>大核基线</b><span>migt，游戏场景下大核只跑约 1.0GHz</span></div>' +
          '<div class="cc-item"><b>PID 温控</b><span>PID_M / PID_T，超阈值逐级降帧</span></div>' +
          '</div>',
          '这些是策略性限频，与电池温度无关——30℃ 也可能被锁在最低档。') +
        cardHtml('操作',
          rowHtml('d-cc-probe', '导出诊断', '属性、组件、数据库、进程一次看全') +
          rowHtml('d-cc-refresh', '刷新状态', '重新读取属性与数据库'));

      detailShell(meta, html);
      bindCloudActions();
    });
  }

  function bindCloudActions() {
    var sw = $('d-cc-freeze');
    if (sw) sw.querySelector('input').onchange = function (e) {
      var on = e.target.checked;
      e.target.disabled = true;
      ctl('cloud set enabled ' + (on ? '1' : '0'), true).then(function (r) {
        e.target.disabled = false;
        var out = (r.out || '').trim();
        var ok = /^OK/.test(out);
        toast(ok ? (on ? '已冻结云控拉取' : '已恢复云控拉取') : (out.replace(/^ERR:/, '') || '操作失败'));
        if (!ok) { e.target.checked = !on; return; }
        if (state.features) state.features['cloudcontrol'] = on ? 'enabled' : 'disabled';
        loadFeatures();
        setTimeout(function () { if (state.detailId === 'cloudcontrol') renderCloudDetail(); }, 700);
      });
    };

    var pb = $('d-cc-probe');
    if (pb) pb.onclick = function () {
      ctl('cloud probe').then(function (r) {
        var box = $('cc-probe-out');
        if (!box) {
          box = document.createElement('pre');
          box.id = 'cc-probe-out';
          box.className = 'probe-out is-show';
          $('detail-body').appendChild(box);
        }
        box.textContent = (r.out || '（空）').trim();
        box.classList.add('is-show');
        toast('诊断已导出');
      });
    };

    var rf = $('d-cc-refresh');
    if (rf) rf.onclick = function () {
      renderCloudDetail();
      toast('已刷新');
    };
  }

  /* —— 游戏定频 —— */
  // CPU 的 cpufreq 节点单位是 kHz，GPU 的 devfreq 节点单位是 Hz，不能共用除数
  function cpuLabel(v) {
    var n = parseFloat(v);
    if (!isFinite(n) || n <= 0) return '--';
    return (n / 1e6).toFixed(2) + ' GHz';
  }
  function gpuLabel(v) {
    var n = parseFloat(v);
    if (!isFinite(n) || n <= 0) return '--';
    return (n / 1e9).toFixed(2) + ' GHz';
  }

  function renderGameFreqDetail() {
    var meta = FEATURE_META['gamefreq'];
    ctl('freq status').then(function (r) {
      var m = kv(r.out);
      var prof = (m.PROF || 'perf').trim();
      var lock = (m.LOCK || '0').trim() === '1';
      var enabled = (m.ENABLED || '0').trim() === '1';
      var auto = (m.AUTO || '1').trim() === '1';
      var manual = (m.MANUAL || '0').trim() === '1';
      var mode = (m.MODE || 'idle').trim();
      var temp = parseFloat(m.TEMP || '0');
      if (temp > 200) temp = temp / 10;
      var limit = (m.LIMIT || '46').trim();

      // CPU 各簇上限
      var caps = [];
      var cpus = [];
      (r.out || '').split('\n').forEach(function (l) {
        l = l.replace(/\r$/, '');
        if (l.indexOf('CPU:') === 0) {
          var a = l.split(':');
          cpus.push({ max: a[3], min: a[2], cur: a[4] || '' });
        }
      });
      cpus.forEach(function (c) { caps.push(cpuLabel(c.max)); });
      var cpuText = caps.length ? caps.join(' / ') : '--';

      var gpuTop = gpuLabel(m.GPU_TOP);
      var glv = (m.GPU_LVL || '').split(':');
      var gpuCurHz = gpuLabel(m.GPU_HZ);
      var gpuLvlText = glv.length === 2
        ? glv[0] + ' / ' + glv[1] + ' · ' + (m.GPU_NUM || '?') + ' 档' +
          (gpuCurHz !== '--' ? ' · ' + gpuCurHz : '')
        : '--';
      var modeText = mode === 'game' ? '游戏中 · 已锁定'
        : mode === 'manual' ? '手动常驻'
        : '待机';

      // 温控天花板：mvt_thermal 会把档位上限投递过来，定频取两者较小值。
      // 这里把「被温控压住」显式说出来，否则用户会以为档位按钮失灵。
      var PROF_PCT = { eco: [55, 50, 40], balance: [75, 70, 65], perf: [90, 88, 85], max: [100, 100, 100] };
      var base = PROF_PCT[prof] || PROF_PCT.perf;
      var capP = parseInt(m.CAP_PRIME || '0', 10) || 0;
      var capG = parseInt(m.CAP_GPU || '0', 10) || 0;
      var capped = capP > 0 && capP < base[0];
      var capText = capped
        ? capP + '% / GPU ' + (capG || '--') + '%'
        : '未介入';

      var profBtns = [
        ['eco', '省电', '50~55%'],
        ['balance', '平衡', '70~75%'],
        ['perf', '性能', '88~90%'],
        ['max', '极致', '100%']
      ].map(function (p) {
        return '<button data-prof="' + p[0] + '" class="' + (prof === p[0] ? 'is-on' : '') + '">' +
          p[1] + '<small>' + p[2] + '</small></button>';
      }).join('');

      var apps = (m.APPS || '').split(',').filter(function (x) { return x.trim(); });
      var chips = apps.length ? apps.map(function (a) {
        return '<span class="freq-chip"><span>' + a.trim() + '</span>' +
          '<button data-del="' + a.trim() + '" aria-label="移除">×</button></span>';
      }).join('') : '<div class="freq-empty">还没有白名单。进入游戏后点「添加当前应用」，下次启动该游戏会自动按选定档位锁定。</div>';

      var html = heroHtml(meta.icon, '游戏定频',
          enabled ? (modeText + ' · ' + (m.PROF_NAME || '性能') + (lock ? ' · 锁死' : '') +
                    (capped ? ' · 温控限 ' + capP + '%' : ''))
                  : '未启用') +
        cardHtml('档位',
          '<div class="opt4" id="fq-prof">' + profBtns + '</div>' +
          '<div style="height:10px"></div>' +
          specRow('CPU 上限', cpuText, true) +
          specRow('GPU 硬件上限', gpuTop) +
          specRow('GPU 档位', gpuLvlText) +
          specRow('温控上限', capText, capped) +
          specRow('电池温度', temp > 0 ? temp.toFixed(1) + ' ℃' : '--'),
          '「CPU 上限」按簇显示，8 Elite 是 2×4.32G + 6×3.53G，没有小核；' +
          '档位百分比作用在每簇各自的最高频上，不会把超大核当小核砍。' +
          'GPU 档位 0 为满频、数字越大越低。动态温控开启时会投递一个更低的百分比作为天花板，' +
          '两者取小执行，不会互相抢写节点。') +
        cardHtml('锁定方式',
          rowSwitch('d-fq-lock', '锁死频率', '下限=上限，频率不再随负载浮动（发热明显上升）', lock) +
          rowSwitch('d-fq-auto', '进入游戏自动锁定', '检测到白名单应用运行时按当前档位接管', auto) +
          rowSwitch('d-fq-manual', '手动常驻锁定', '不看游戏，开机即锁定直到手动关闭', manual)) +
        cardHtml('游戏白名单',
          '<button class="drow" id="d-fq-add"><div class="drow-t">添加当前前台应用' +
          '<div class="drow-s">先进游戏，再回来点这里</div></div><div class="drow-a">›</div></button>' +
          '<div class="freq-apps" id="fq-apps">' + chips + '</div>') +
        cardHtml('温度保护',
          '<button class="drow" id="d-fq-temp"><div class="drow-t">温度阈值' +
          '<div class="drow-s">超过即自动降到省电档并解除锁死，回落 4℃ 后恢复</div></div>' +
          '<div class="drow-a">' + limit + ' ℃</div></button>' +
          '<div class="freq-empty">动态温控同时开着的话，它按自己的档位算出的上限会作为天花板，' +
          '两者取较低值执行——不存在「谁最后写谁赢」的来回覆盖。</div>') +
        cardHtml('操作',
          rowHtml('d-fq-apply', '立即应用', '按当前档位写入 CPU / GPU 节点') +
          rowHtml('d-fq-restore', '恢复默认频率', '归还系统原始上下限') +
          rowHtml('d-fq-probe', '导出节点能力', '查看各簇频表与 GPU 档位表'));

      detailShell(meta, html);
      bindFreqActions();
    });
  }

  function rowSwitch(id, title, sub, on) {
    return '<div class="row-item" id="' + id + '"><div class="row-main">' +
      '<div class="row-title">' + title + '</div><div class="row-sub">' + sub + '</div></div>' +
      '<label class="switch"><input type="checkbox" ' + (on ? 'checked' : '') + '>' +
      '<span class="switch-track"><span class="switch-knob"></span></span></label></div>';
  }

  function bindFreqActions() {
    function refresh() { setTimeout(function () { if (state.detailId === 'gamefreq') renderGameFreqDetail(); }, 600); }
    function set(k, v, msg) {
      return ctl('freq set ' + k + ' ' + v, true).then(function (r) {
        var out = (r.out || '').trim();
        toast(/^OK/.test(out) ? (msg || '已保存') : (out.replace(/^ERR:/, '') || '写入失败'));
        refresh();
      });
    }

    qsa('#fq-prof button').forEach(function (b) {
      b.onclick = function () { set('profile', b.getAttribute('data-prof'), '档位已切换'); };
    });

    var lockRow = $('d-fq-lock'), autoRow = $('d-fq-auto'), manRow = $('d-fq-manual');
    if (lockRow) lockRow.querySelector('input').onchange = function (e) {
      set('lock', e.target.checked ? '1' : '0', e.target.checked ? '已锁死频率' : '已解除锁死');
    };
    if (autoRow) autoRow.querySelector('input').onchange = function (e) {
      set('auto_game', e.target.checked ? '1' : '0');
    };
    if (manRow) manRow.querySelector('input').onchange = function (e) {
      set('manual', e.target.checked ? '1' : '0', e.target.checked ? '已常驻锁定' : '已取消常驻');
    };

    var addBtn = $('d-fq-add');
    if (addBtn) addBtn.onclick = function () {
      addBtn.disabled = true;
      ctl('freq front').then(function (r) {
        addBtn.disabled = false;
        var pkg = ((r.out || '').match(/PKG:([^\s]+)/) || [])[1];
        if (!pkg) { toast('读不到前台应用，请先在游戏界面再回来'); return; }
        ctl('freq app-add ' + pkg, true).then(function (r2) {
          var o = (r2.out || '').trim();
          toast(/^OK/.test(o) ? ('已添加 ' + pkg) : (o.replace(/^ERR:/, '') || '添加失败'));
          refresh();
        });
      });
    };

    qsa('#fq-apps button[data-del]').forEach(function (b) {
      b.onclick = function () {
        var pkg = b.getAttribute('data-del');
        ctl('freq app-del ' + pkg, true).then(function () { toast('已移除'); refresh(); });
      };
    });

    var tBtn = $('d-fq-temp');
    if (tBtn) tBtn.onclick = function () {
      var seq = ['44', '46', '48', '50'];
      var cur = tBtn.querySelector('.drow-a').textContent.replace(/[^\d]/g, '');
      var i = seq.indexOf(cur);
      var next = seq[(i + 1 + seq.length) % seq.length];
      set('temp_limit', next, '温度阈值 ' + next + '℃');
    };

    var ap = $('d-fq-apply');
    if (ap) ap.onclick = function () {
      ctl('freq apply', true).then(function (r) {
        toast(/^OK/.test((r.out || '').trim()) ? '已应用' : '应用失败');
        refresh();
      });
    };
    var rs = $('d-fq-restore');
    if (rs) rs.onclick = function () {
      ctl('freq restore', true).then(function () { toast('已恢复默认频率'); refresh(); });
    };
    var pb = $('d-fq-probe');
    if (pb) pb.onclick = function () {
      ctl('freq probe').then(function (r) {
        var box = $('fq-probe-out');
        if (!box) {
          box = document.createElement('pre');
          box.id = 'fq-probe-out';
          box.className = 'probe-out is-show';
          $('detail-body').appendChild(box);
        }
        box.textContent = (r.out || '（空）').trim();
        box.classList.add('is-show');
        toast('节点能力已导出');
      });
    };
  }

  /* —— 游戏帧率 —— */
  function hesc(x) {
    return String(x == null ? '' : x)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;')
      .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  // 中文字段走 base64 传给 shell，避开空格与引号被 sh -c 拆开
  function b64enc(x) {
    x = x || '';
    try {
      if (window.TextEncoder) {
        var bytes = new TextEncoder().encode(x);
        var bin = '';
        for (var i = 0; i < bytes.length; i++) bin += String.fromCharCode(bytes[i]);
        return btoa(bin);
      }
      return btoa(unescape(encodeURIComponent(x)));
    } catch (e) { return ''; }
  }

  function sheetForm(title, fields, hint, onSubmit) {
    var old = document.getElementById('lnx-sheet');
    if (old && old.parentNode) old.parentNode.removeChild(old);

    var mask = document.createElement('div');
    mask.className = 'sheet-mask';
    mask.id = 'lnx-sheet';

    var inner = fields.map(function (f) {
      if (f.type === 'seg') {
        var btns = f.options.map(function (o) {
          var on = String(o.value) === String(f.value);
          return '<button type="button" data-val="' + hesc(o.value) + '"' +
            (on ? ' class="is-on"' : '') + '>' + hesc(o.label) + '</button>';
        }).join('');
        return '<div class="sheet-field"><span class="sheet-label">' + hesc(f.label) + '</span>' +
          '<div class="opt2 sheet-seg" data-key="' + hesc(f.key) + '">' + btns + '</div></div>';
      }
      return '<label class="sheet-field"><span class="sheet-label">' + hesc(f.label) +
        (f.required ? '<i>*</i>' : '') + '</span>' +
        '<input type="text" data-key="' + hesc(f.key) + '" value="' + hesc(f.value || '') +
        '" placeholder="' + hesc(f.ph || '') + '" autocomplete="off" spellcheck="false"></label>';
    }).join('');

    mask.innerHTML = '<div class="sheet-panel">' +
      '<div class="sheet-h"><b>' + hesc(title) + '</b>' +
      '<button type="button" class="sheet-x">✕</button></div>' +
      '<div class="sheet-body">' + inner +
      (hint ? '<div class="sheet-hint">' + hint + '</div>' : '') + '</div>' +
      '<div class="sheet-f"><button type="button" class="sheet-cancel">取消</button>' +
      '<button type="button" class="sheet-ok">保存</button></div></div>';
    document.body.appendChild(mask);
    setTimeout(function () { mask.classList.add('show'); }, 10);

    function close() {
      mask.classList.remove('show');
      setTimeout(function () {
        if (mask.parentNode) mask.parentNode.removeChild(mask);
      }, 220);
    }

    mask.querySelector('.sheet-x').onclick = close;
    mask.querySelector('.sheet-cancel').onclick = close;
    mask.addEventListener('click', function (e) { if (e.target === mask) close(); });

    qsa('.sheet-seg', mask).forEach(function (seg) {
      qsa('button', seg).forEach(function (b) {
        b.onclick = function () {
          qsa('button', seg).forEach(function (x) { x.classList.remove('is-on'); });
          b.classList.add('is-on');
        };
      });
    });

    var okBtn = mask.querySelector('.sheet-ok');
    function submit() {
      if (okBtn.disabled) return;
      var vals = {};
      qsa('input[data-key]', mask).forEach(function (i) {
        vals[i.getAttribute('data-key')] = i.value.trim();
      });
      qsa('.sheet-seg', mask).forEach(function (seg) {
        var on = seg.querySelector('.is-on');
        vals[seg.getAttribute('data-key')] = on ? on.getAttribute('data-val') : '';
      });
      for (var k = 0; k < fields.length; k++) {
        if (fields[k].required && !vals[fields[k].key]) {
          toast('请填写' + fields[k].label);
          var inp = mask.querySelector('input[data-key="' + fields[k].key + '"]');
          if (inp) inp.focus();
          return;
        }
      }
      // 防连点：提交后短暂锁住，避免同一条命令重复入队
      okBtn.disabled = true;
      setTimeout(function () { okBtn.disabled = false; }, 1200);
      onSubmit(vals, close);
    }
    okBtn.onclick = submit;

    // 软键盘弹出时按钮可能被挡住/首击只收键盘，回车也能直接提交
    qsa('input[data-key]', mask).forEach(function (inp) {
      inp.addEventListener('keydown', function (e) {
        if (e.key === 'Enter' || e.keyCode === 13) { e.preventDefault(); submit(); }
      });
    });

    var first = mask.querySelector('input');
    if (first) setTimeout(function () { first.focus(); }, 280);
  }

  // 模板行：id|label|group|risk|model|device|brand|full_default|note
  function parseTplList(out) {
    var list = [];
    (out || '').split('\n').forEach(function (l) {
      l = l.replace(/\r$/, '');
      if (!l || l.indexOf('|') < 0) return;
      var p = l.split('|');
      if (p.length < 8 || !p[0]) return;
      list.push({
        id: p[0], label: p[1] || p[0], group: p[2] || '', risk: p[3] || 'high',
        model: p[4] || '', device: p[5] || '', brand: p[6] || '',
        full: p[7] === '1', note: p[8] || ''
      });
    });
    return list;
  }

  function renderGameFpsDetail() {
    var meta = FEATURE_META['gamefps'];
    ctl('gamefps get').then(function (r) {
      var m = kv(r.out);
      var spoof = m.SPOOF_CFG === '1';
      var active = m.SPOOF_ACTIVE === '1';
      var propOn = m.SPOOF_PROP === '1';
      var needReboot = m.SPOOF_NEED_REBOOT === '1';
      var mode = 'global';
      var modelNow = m.MODEL || '未知';
      var curTpl = m.SPOOF_TPL || '';
      var curFull = m.SPOOF_FULL === '1';
      var stateText;
      if (!spoof) stateText = '未开启';
      else if (mode === 'app') stateText = active ? '已生效 · 仅游戏进程' : '待应用';
      else if (needReboot) stateText = '已写入 · 重启后生效';
      else if (active) stateText = '已生效';
      else stateText = propOn ? '未生效 · 请检查日志' : '待写入';

      ctl('gamefps templates').then(function (tr) {
        var tpls = parseTplList(tr.out);
        if (!tpls.length) {
          detailShell(meta, heroHtml(meta.icon, '游戏帧率解锁', '当前机型：' + modelNow) +
            cardHtml('机型模板', '<div class="dcard-note">未找到模板文件，请重装模块后再试。</div>'));
          return;
        }

        // 内置同品牌模板排前面，自定义模板其次，跨品牌电竞机型最后
        tpls.sort(function (a, b) {
          function w(t) {
            if (t.group === 'custom') return 1;
            return t.risk === 'low' ? 0 : 2;
          }
          return w(a) - w(b);
        });
        // 优先沿用本次会话里选中的模板（新建/切换后重渲染不被已保存配置覆盖）
        var pick = null;
        if (state.fpsTpl) tpls.forEach(function (t) { if (t.id === state.fpsTpl) pick = t; });
        if (!pick) tpls.forEach(function (t) { if (t.id === curTpl) pick = t; });
        if (!pick) pick = tpls[0];
        if (state.fpsTpl !== pick.id) {
          // 换模板：同一模板沿用已保存的开关，否则用模板建议值
          state.fpsTpl = pick.id;
          state.fpsFull = pick.id === curTpl ? curFull : pick.full;
        } else if (pick.id === curTpl) {
          // 同一模板重渲染：以已落盘的配置为准，别把用户刚点的开关覆盖掉
          state.fpsFull = curFull;
        }

        function tplOf(id) {
          var t = null;
          tpls.forEach(function (x) { if (x.id === id) t = x; });
          return t;
        }

        function tplCards() {
          var html = tpls.map(function (t) {
            var on = t.id === state.fpsTpl;
            var tag = t.risk === 'low'
              ? '<span class="tpl-tag low">同品牌</span>'
              : '<span class="tpl-tag high">跨品牌</span>';
            return '<button class="tpl-card' + (on ? ' is-on' : '') + '" data-tpl="' + hesc(t.id) + '">' +
              tag +
              '<b>' + hesc(t.label) + '</b>' +
              '<small>' + hesc(t.model) + '</small>' +
            '</button>';
          }).join('');
          html += '<button class="tpl-card tpl-add" id="fps-tpl-add">' +
            '<b>＋ 自定义</b><small>填入机型参数</small></button>';
          return html;
        }

        function targetRows() {
          var t = tplOf(state.fpsTpl);
          if (!t) return '';
          var applied = spoof && state.fpsTpl === curTpl;
          var appliedText = applied
            ? (mode === 'app' ? (active ? '已生效' : '待应用')
              : (needReboot ? '已应用 · 等待重启' : '已生效'))
            : '未应用 · 当前生效 ' + (m.SPOOF_TPL_LABEL || curTpl);
          var rows = specRow('目标机型', hesc(t.label), true) +
            specRow('型号 / 代号', hesc(t.model) + (t.device ? ' / ' + hesc(t.device) : '')) +
            specRow('品牌 / 厂商', hesc(t.brand) || '保持真机') +
            specRow('完整伪装', state.fpsFull ? '开 · 品牌与厂商一起改' : '关 · 保留真机品牌');
          if (spoof) rows += specRow('选择状态', appliedText, applied);
          return '<div class="tpl-target-box">' + rows + '</div>';
        }

        function pkgBox() {
          // per-app 已移除，包名白名单不再参与伪装
          return '';
        }

        function paint() {
          var row = $('fps-tpl-row');
          if (row) row.innerHTML = tplCards();
          var box = $('fps-target');
          if (box) box.innerHTML = targetRows();
          var fo = $('fps-full-opt');
          if (fo) {
            qsa('button', fo).forEach(function (b) {
              b.classList.toggle('is-on', b.getAttribute('data-full') === (state.fpsFull ? '1' : '0'));
              b.onclick = function () {
                var want = b.getAttribute('data-full') === '1';
                if (want === !!state.fpsFull) return;
                var prev = state.fpsFull;
                state.fpsFull = want;
                paint();
                // 选中的就是已保存模板时立刻落盘；换模板预览不污染已保存配置
                if (state.fpsTpl !== curTpl) return;
                ctl('gamefps full ' + (want ? '1' : '0'), true).then(function (res) {
                  if (/^OK/.test((res.out || '').trim())) return;
                  state.fpsFull = prev;
                  paint();
                  toast('保存失败，请查看日志');
                });
              };
            });
          }
          qsa('#fps-tpl-row .tpl-card').forEach(function (b) {
            if (b.id === 'fps-tpl-add') return;
            b.onclick = function () {
              var id = b.getAttribute('data-tpl');
              var t = tplOf(id);
              if (!t) return;
              state.fpsTpl = id;
              state.fpsFull = t.full;
              paint();
            };
          });
          // 删除入口只对自定义模板显示，放在卡片最底部，避免夹在两组分段中间
          var delBox = $('fps-del-box');
          if (delBox) {
            var ct = tplOf(state.fpsTpl);
            delBox.innerHTML = (ct && ct.group === 'custom')
              ? '<button class="tpl-remove" id="fps-tpl-del">删除这个自定义模板</button>' : '';
            var delBtn = $('fps-tpl-del');
            if (delBtn) delBtn.onclick = function () {
              var id = state.fpsTpl;
              var lb = (tplOf(id) || {}).label || id;
              if (!confirm('删除自定义模板「' + lb + '」？')) return;
              ctl('gamefps tpl-del ' + id, true).then(function (res) {
                var out = (res.out || '').trim();
                if (/^OK/.test(out)) {
                  toast('已删除模板');
                  state.fpsTpl = '';
                  setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 500);
                } else {
                  toast('删除失败');
                }
              });
            };
          }
          var add = $('fps-tpl-add');
          if (add) add.onclick = openTplForm;
          // 选中卡片横向居中，避免默认模板排在第三张时被裁掉（只动横向，不跳页）
          var rowEl = $('fps-tpl-row');
          var on = rowEl && rowEl.querySelector('.tpl-card.is-on');
          if (rowEl && on) {
            rowEl.scrollLeft = on.offsetLeft - (rowEl.clientWidth - on.offsetWidth) / 2;
          }
        }

        function openTplForm() {
          var id = 'c' + Date.now().toString(36);
          sheetForm('新建机型模板', [
            { key: 'label', label: '显示名称', ph: '例如 REDMAGIC 10 Pro', required: true },
            { key: 'model', label: '型号 ro.product.model', ph: '例如 NX789J', required: true },
            { key: 'device', label: '设备代号 ro.product.device', ph: '例如 nx789j' },
            { key: 'brand', label: '品牌 ro.product.brand', ph: '例如 nubia' },
            { key: 'manufacturer', label: '厂商 ro.product.manufacturer', ph: '留空沿用品牌' },
            { key: 'marketname', label: '市场名（可选）', ph: '例如 REDMAGIC 10 Pro' },
            { key: 'risk', label: '风险标记', type: 'seg', value: 'high', options: [
              { value: 'low', label: '同品牌' }, { value: 'high', label: '跨品牌' }
            ] }
          ], '型号与代号要成对填写：只改型号、代号仍是真机时，部分游戏会判为不一致继续锁帧。保存后直接选中即可应用。',
          function (v, close) {
            var cmd = 'gamefps tpl-save id=' + id +
              ' label=' + b64enc(v.label) + ' model=' + b64enc(v.model) +
              ' device=' + b64enc(v.device) + ' brand=' + b64enc(v.brand) +
              ' manufacturer=' + b64enc(v.manufacturer) + ' marketname=' + b64enc(v.marketname) +
              ' risk=' + v.risk + ' full=' + (v.risk === 'high' ? '1' : '0');
            ctl(cmd, true).then(function (res) {
              var out = (res.out || '').trim();
              if (/^OK/.test(out)) {
                close();
                toast('模板已保存');
                state.fpsTpl = id;
                setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 500);
              } else {
                var why = out.replace(/^ERR:/, '').split('\n')[0];
                toast('保存失败：' + (why.slice(0, 40) || ('code ' + res.code)));
              }
            });
          });
        }

        function openPkgForm() {
          sheetForm('添加游戏', [
            { key: 'pkg', label: '应用包名', ph: 'com.xxx.yyy', required: true }
          ], '包名可在应用信息里查看。系统会自动覆盖该应用的子进程（包名:remote）。',
          function (v, close) {
            var p = (v.pkg || '').replace(/\s/g, '');
            if (!/^[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)+$/.test(p)) {
              toast('包名格式不对，应为 com.xxx.yyy');
              return;
            }
            // 先收起表单：后面的写入哪怕慢，也不会让用户觉得「点了没反应」
            close();
            ctl('gamefps pkgs add ' + p, true).then(function (res) {
              var out = (res.out || '').trim();
              if (/^OK/.test(out)) {
                toast(out.indexOf('OK:exists') === 0 ? '这个包名已经在列表里' : '已添加 ' + p);
                setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 400);
              } else {
                var why = out.replace(/^ERR:/, '').split('\n')[0];
                toast('添加失败：' + (why || ('code ' + res.code)));
              }
            });
          });
        }

        function setMode(next) {
          if (next === mode) return;
          var tip = next === 'app'
            ? '切到「仅游戏内」？会撤掉整机的机型伪装，只对白名单游戏生效。'
            : '切到「整机生效」？重启后全系统都会读到伪装后的机型。';
          if (!confirm(tip)) return;
          ctl('gamefps mode ' + next, true).then(function (res) {
            var out = (res.out || '').trim();
            if (/^OK/.test(out)) {
              toast(next === 'app' ? '已切到仅游戏内生效' : '已切到整机生效');
              setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 600);
            } else {
              toast('切换失败：' + out.replace(/^ERR:/, '').slice(0, 50));
            }
          });
        }

        // per-app 已移除：只保留整机模式，这里展示为静态说明而非可切换项
        var modeSeg = '<div class="dcard-sub">生效范围</div>' +
          '<div class="dcard-note">整机生效 · 写入 system.prop，重启后全系统生效。' +
          'per-app 依赖 Zygisk 注入，会在进程内留下匿名可执行映射而被检测，已移除。</div>' +
          '<div id="fps-del-box"></div>';

        var html = heroHtml(meta.icon, '游戏帧率解锁',
            '当前机型：' + modelNow + (active ? (mode === 'app' ? ' · 游戏内伪装' : ' · 伪装中') : '')) +
          cardHtml('解锁方式',
            specRow('系统刷新率', (m.REFRESH || '120') + ' Hz', true) +
            specRow('游戏配置文件', (m.INI_COUNT || '0') + ' 个已改写') +
            specRow('游戏进程', m.GAME_RUNNING === '1' ? '运行中' : '未运行') +
            specRow('伪装状态', stateText, active),
            '锁定系统高刷；改写和平精英的帧率配置，把各画质档上限拉到 120。' +
            '游戏首次启动后配置文件才会生成，若显示 0 个请先开一局再点「立即应用」。') +
          cardHtml('机型伪装',
            specRow('当前机型', modelNow) +
            '<div class="tpl-row" id="fps-tpl-row"></div>' +
            '<div id="fps-target"></div>' +
            '<div class="opt2 tpl-full" id="fps-full-opt">' +
              '<button data-full="0">仅改机型<small>保留品牌，风险较小</small></button>' +
              '<button data-full="1">完整伪装<small>品牌 / 厂商一起改</small></button>' +
            '</div>' + modeSeg,
            '游戏按机型白名单开放帧率，读的是进程启动那一刻的 Build 字段。' +
            '整机生效：开机由管理器注入 system.prop，重启后非游戏应用同样读到伪装机型。' +
            '跨品牌模板会连品牌与厂商一起改，云服务 / 相机 / 支付可能识别为其他机型；' +
            '指纹保持真机不变，关闭伪装即可还原。') +
          cardHtml('操作',
            rowHtml('d-fps-apply-tpl', '应用所选模板',
              '写入 system.prop，重启后生效') +
            rowHtml('d-reboot', '重启设备', spoof && needReboot ? '让伪装机型生效' : '重启以应用系统属性') +
            rowHtml('d-fps-off-tpl', '关闭伪装', '移除伪装配置并还原真机属性') +
            rowHtml('d-fps-apply', '立即应用帧率配置', '锁定刷新率并改写游戏配置') +
            rowHtml('d-fps-restore', '还原帧率配置', '恢复系统刷新率与游戏配置'));

        detailShell(meta, html);
        paint();

        var applyTpl = $('d-fps-apply-tpl');
        if (applyTpl) applyTpl.onclick = function () {
          if (applyTpl.disabled) return;
          var t = tplOf(state.fpsTpl);
          var tip = t && t.risk === 'high' && !state.fpsFull
            ? '当前是跨品牌模板，未开完整伪装时 model 与品牌会不一致，游戏仍可能锁帧。继续？'
            : '写入机型伪装？需要重启一次才对游戏生效。';
          if (!confirm(tip)) return;
          applyTpl.disabled = true;
          ctl('gamefps spoof on ' + state.fpsTpl + ' ' + (state.fpsFull ? '1' : '0'), true).then(function (res) {
            applyTpl.disabled = false;
            var out = (res.out || '').trim();
            if (/^OK/.test(out)) {
              toast('已写入 ' + (t ? t.label : state.fpsTpl) + '，重启后生效');
              setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 700);
            } else {
              toast('写入失败：' + out.replace(/^ERR:/, '').slice(0, 60));
            }
          });
        };

        var offTpl = $('d-fps-off-tpl');
        if (offTpl) offTpl.onclick = function () {
          if (offTpl.disabled) return;
          if (!confirm('关闭机型伪装？整机模式重启后恢复真机型号。')) return;
          offTpl.disabled = true;
          ctl('gamefps spoof off', true).then(function (res) {
            offTpl.disabled = false;
            if (/^OK/.test((res.out || '').trim())) {
              toast('已关闭伪装');
              setTimeout(function () { if (state.detailId === 'gamefps') renderGameFpsDetail(); }, 700);
            } else {
              toast('关闭失败，请查看日志');
            }
          });
        };

        var rb = $('d-reboot');
        if (rb) rb.onclick = function () {
          if (!confirm('重启设备以应用机型伪装？')) return;
          ctl('reboot', true).then(function () { toast('设备将在 2 秒后重启'); });
        };

        var a = $('d-fps-apply');
        if (a) a.onclick = function () {
          ctl('gamefps apply', true).then(function () { toast('已应用'); setTimeout(renderGameFpsDetail, 900); });
        };
        var c = $('d-fps-restore');
        if (c) c.onclick = function () {
          ctl('gamefps off', true).then(function () { toast('已还原'); setTimeout(renderGameFpsDetail, 900); });
        };
      });
    });
  }

  var DETAIL_RENDER = {
    'nexus-core': renderCoreDetail,
    scene: renderSceneDetail,
    mvt: renderMvtDetail,
    'nexus-cache': renderCacheDetail,
    dex2oat: renderDexDetail,
    vulkan: renderVulkanDetail,
    gamefps: renderGameFpsDetail,
    gamefreq: renderGameFreqDetail,
    cloudcontrol: renderCloudDetail,
    batteryunlock: renderBatteryUnlock
  };

  function openDetail(id) {
    state.detailId = id;
    go('detail');
  }

  function closeDetail() {
    go('features');
  }

  function loadDetail() {
    var id = state.detailId;
    var fn = DETAIL_RENDER[id];
    if (!fn) { closeDetail(); return; }
    var body = $('detail-body');
    if (body) body.innerHTML = '<div class="skeleton-row"></div><div class="skeleton-row"></div>';
    fn();
    // 开关状态与功能页保持一致
    var sw = $('detail-switch');
    if (sw) sw.checked = (state.features[id] || 'enabled') === 'enabled';
  }

  function loadFeatures() {
    return ctl('feat-list').then(function (r) {
      var map = {};
      (r.out || '').split('\n').forEach(function (line) {
        var m = line.trim().match(/^([a-z0-9_-]+)=(enabled|disabled|uninstalled)$/i);
        if (m) map[m[1].toLowerCase()] = m[2].toLowerCase();
      });
      state.features = map;
      renderFeatures(map);
    });
  }

  function renderFeatures(map) {
    var box = $('feature-list');
    if (!box) return;
    if (!Object.keys(map).length) {
      box.innerHTML = '<div class="cpu-empty">未能读取功能状态，请检查模块是否已激活</div>';
      return;
    }
    var html = '';
    // 未收录平台：写频类功能已在 service 层跳过，界面明确告知，避免"看着开了其实没生效"
    if (!state.deepSupport) {
      html += '<div class="plat-warn">当前平台未收录，写频类功能（定频 / 温控上限）已自动降级，仅保留只读展示。</div>';
    }
    FEATURE_ORDER.forEach(function (id) {
      var meta = FEATURE_META[id];
      if (!meta) return;
      var st = map[id] || 'enabled';
      var on = st === 'enabled';
      var sceneLocked = (id === 'scene') && !state.sceneSupport;
      var baaLocked = (id === 'batteryunlock') && !state.baaSupported;
      var locked = (!!meta.xiaomiOnly && !state.isXiaomi) || sceneLocked || baaLocked;
      var tagText = sceneLocked ? '本平台不支持'
        : (baaLocked ? '本机无 BAA'
        : (locked ? '设备不支持'
        : (meta.danger ? '危险'
        : (st === 'uninstalled' ? '已卸载' : (on ? meta.tag : '已停用')))));
      html += '' +
        '<div class="feature-item' + (on ? '' : ' is-off') + (locked ? ' is-locked' : '') +
          (meta.danger ? ' is-danger-row' : '') + '" data-feature="' + id + '">' +
          '<div class="feature-icon"><svg viewBox="0 0 24 24" fill="none">' + meta.icon + '</svg></div>' +
          '<div class="feature-body">' +
            '<div class="feature-name">' + meta.name +
              '<span class="feature-tag' + (on ? '' : ' is-off') + '">' + tagText + '</span>' +
            '</div>' +
            '<div class="feature-desc">' + meta.desc + '</div>' +
          '</div>' +
          '<label class="switch"><input type="checkbox" data-toggle="' + id + '"' + (on ? ' checked' : '') +
            (st === 'uninstalled' || locked ? ' disabled' : '') + '><span class="switch-track"><span class="switch-knob"></span></span></label>' +
        '</div>';
    });
    box.innerHTML = html;

    qsa('input[data-toggle]', box).forEach(function (inp) {
      inp.addEventListener('change', function () {
        onFeatureToggle(inp.getAttribute('data-toggle'), inp.checked, inp);
      });
    });

    // 点击行（非开关）进入详情设置页
    qsa('.feature-item', box).forEach(function (item) {
      item.addEventListener('click', function (e) {
        if (e.target.closest('.switch')) return;
        var fid = item.getAttribute('data-feature');
        var fm = FEATURE_META[fid];
        if (fm && fm.xiaomiOnly && !state.isXiaomi) { toast('小米设备专属功能，当前设备不可用'); return; }
        if (fid === 'scene' && !state.sceneSupport) { toast('当前平台没有 Scene 配置，仅骁龙 8 Elite 可用'); return; }
        if (fid === 'batteryunlock' && !state.baaSupported) { toast('本机没有 BAA 服务，不存在老化降压，无需解容'); return; }
        openDetail(fid);
      });
    });
  }

  function onFeatureToggle(id, enable, inp) {
    var item = inp.closest('.feature-item');
    var meta = FEATURE_META[id] || { name: id };

    if (id === 'batteryunlock') {
      if (!state.isXiaomi) { inp.checked = false; toast('小米设备专属功能，当前设备不可用'); return; }
      if (!enable) {
        inp.disabled = true;
        ctl('feat off batteryunlock', true, 30000).then(function (r) {
          inp.disabled = false;
          var ok = /^OK/.test((r.out || '').trim());
          var msg = (r.out || '').replace(/^ERR:/, '').trim();
          // 「已关闭但学习数据没还原」是部分成功：功能确实关了，
          // 开关必须留在"关"，否则和真实状态相反。只需把备份保留的事告诉用户。
          var partial = !ok && msg.indexOf('解容已关闭') >= 0;
          if (ok || partial) {
            state.features[id] = 'disabled';
            if (item) item.classList.add('is-off');
            toast(ok ? '电池解容已关闭，重启后 BAA 重新接管' : msg);
          } else {
            inp.checked = true;
            toast(msg || '操作失败');
          }
        });
        return;
      }
      // 开启是危险动作：先回滚 UI，确认通过后才真正下发
      inp.checked = false;
      dangerConfirm({
        title: '开启电池解容？',
        body: '该功能会阻止小米 BAA 电池抗老化服务启动，让充电截止电压回到出厂未降压值。',
        list: '<li>禁用后电池失去厂商的老化降压保护，衰减会加快</li>' +
              '<li>长期高温满电存在鼓包风险，夏天边充边玩尤其明显</li>' +
              '<li>只释放被策略压住的容量，不会让已衰减的电芯变新</li>' +
              '<li>可随时关闭；卸载模块会自动恢复</li>'
      }, function () {
        inp.disabled = true;
        ctl('feat on batteryunlock', true, 45000).then(function (r) {
          inp.disabled = false;
          var ok = /^OK/.test((r.out || '').trim());
          if (ok) {
            state.features[id] = 'enabled';
            inp.checked = true;
            if (item) item.classList.remove('is-off');
            toast('电池解容已开启，需完整重启（关机再开机）生效，软重启无效');
          } else {
            inp.checked = false;
            var msg = (r.out || '').replace(/^ERR:/, '');
            toast(msg === 'NO_BAA' ? '本机没有 BAA 服务，无需解容' : (msg || '开启失败'));
          }
        });
      });
      return;
    }
    if (id === 'cloudcontrol') {
      inp.disabled = true;
      ctl('cloud set enabled ' + (enable ? '1' : '0'), true).then(function (r) {
        inp.disabled = false;
        var ok = /^OK/.test((r.out || '').trim());
        if (item) item.classList.toggle('is-off', !enable);
        toast(ok ? (meta.name + (enable ? ' 已启用' : ' 已停用')) : '操作失败');
        if (ok && state.features) state.features[id] = enable ? 'enabled' : 'disabled';
        if (!ok) inp.checked = !enable;
      });
      return;
    }
    if (id === 'gamefreq') {
      inp.disabled = true;
      ctl('freq set enabled ' + (enable ? '1' : '0'), true).then(function (r) {
        inp.disabled = false;
        var ok = /^OK/.test((r.out || '').trim());
        if (item) item.classList.toggle('is-off', !enable);
        toast(ok ? (meta.name + (enable ? ' 已启用' : ' 已停用')) : '操作失败');
        if (ok && state.features) state.features[id] = enable ? 'enabled' : 'disabled';
        if (!ok) inp.checked = !enable;
      });
      return;
    }
    if (id === 'gamefps') {
      inp.disabled = true;
      ctl('gamefps ' + (enable ? 'on' : 'off'), true).then(function (r) {
        inp.disabled = false;
        var out = (r.out || '').trim();
        var ok = /^OK/.test(out);
        if (item) item.classList.toggle('is-off', !enable);
        toast(ok ? (meta.name + (enable ? ' 已启用' : ' 已停用'))
                 : ('操作失败' + (out ? '：' + out.replace(/^ERR:/, '').slice(0, 40) : '')));
        if (ok && state.features) state.features[id] = enable ? 'enabled' : 'disabled';
        // 失败必须回滚开关，否则界面看着已关、刷新后又变回开启，表现就是"关不掉"
        if (!ok) {
          inp.checked = !enable;
          if (item) item.classList.toggle('is-off', enable);
        }
      }, function () {
        inp.disabled = false;
        inp.checked = !enable;
        if (item) item.classList.toggle('is-off', enable);
        toast('操作超时，请重试');
      });
      return;
    }
    if (item) item.classList.toggle('is-off', !enable);
    inp.disabled = true;
    ctl('feat ' + (enable ? 'on' : 'off') + ' ' + id, true).then(function (r) {
      inp.disabled = false;
      var out = (r.out || '').trim();
      if (/^OK/.test(out)) {
        toast(meta.name + (enable ? ' 已启用' : ' 已停用'));
        if (state.features) state.features[id] = enable ? 'enabled' : 'disabled';
        var tag = item && item.querySelector('.feature-tag');
        if (tag) {
          tag.textContent = enable ? (meta.tag || '已启用') : '已停用';
          tag.classList.toggle('is-off', !enable);
        }
        if (id === 'nexus-core') setTimeout(refreshHome, 900);
      } else {
        toast(out.replace(/^ERR:/, '') || '操作失败');
        inp.checked = !enable;
        if (item) item.classList.toggle('is-off', enable);
      }
    }, function () {
      inp.disabled = false;
    });
  }

  /* ─────────── 日志 ─────────── */
  // 日志里可能出现引擎代号，展示层统一品牌化
  function brandText(s) {
    return String(s)
      .replace(/alkipt/gi, 'nexus-core')
      .replace(/alkitro/gi, 'nexus-cache')
      .replace(/nexus-core-ebpf\.o/gi, '\u0001')
      .replace(/nexus-core/gi, 'Nexus Core')
      .replace(/nexus-cache/gi, 'Nexus Cache')
      .replace(/\u0001/g, 'nexus-core-ebpf.o');
  }

  var LOG_LABEL = { service: '服务', core: '调度', 'nexus-cache': '缓存', scene: '场景', mvt_thermal: '温控', uiboost: '流畅', charge: '充电', module: '模块' };

  function logLabel(name) {
    var k = String(name).toLowerCase();
    if (LOG_LABEL[k]) return LOG_LABEL[k];
    return name;
  }

  function ensureLogTabs() {
    var row = $('log-tabs');
    if (!row || row.dataset.ready === '1') return Promise.resolve();
    return ctl('logs-list').then(function (r) {
      var files = (r.out || '').split('\n').map(function (s) { return s.trim(); }).filter(Boolean);
      if (!files.length) {
        row.innerHTML = '<button class="chip is-active" data-log="service">service</button>';
        row.dataset.ready = '1';
        state.logCat = 'service';
        return;
      }
      var prefer = ['service', 'core', 'charge', 'scene', 'mvt_thermal', 'uiboost', 'module'];
      files.sort(function (a, b) {
        var ia = prefer.indexOf(a), ib = prefer.indexOf(b);
        return (ia < 0 ? 99 : ia) - (ib < 0 ? 99 : ib);
      });
      row.innerHTML = files.map(function (f) {
        return '<button class="chip" data-log="' + f + '">' + logLabel(f) + '</button>';
      }).join('');
      row.dataset.ready = '1';
      state.logCat = files[0];
      qsa('.chip', row).forEach(function (c) {
        c.classList.toggle('is-active', c.getAttribute('data-log') === state.logCat);
      });
    });
  }

  function refreshLog() {
    return ensureLogTabs().then(function () {
      var cat = state.logCat || 'service';
      qsa('#log-tabs .chip').forEach(function (c) {
        c.classList.toggle('is-active', c.getAttribute('data-log') === cat);
      });
      var pre = $('log-content');
      if (!pre) return;
      return ctl('logs ' + cat).then(function (r) {
        var text = brandText((r.out || '').trim());
        pre.textContent = text || '（该分类暂无日志）';
        var box = pre.parentElement;
        if (box) box.scrollTop = box.scrollHeight;
      });
    });
  }

  function clearLog() {
    var cat = state.logCat || 'service';
    ctl('logs-clear ' + cat, true).then(function () {
      toast('已清空 ' + cat + ' 日志');
      refreshLog();
    });
  }

  /* ─────────── 模块操作 ─────────── */
  function restartModule() {
    toast('正在重启模块服务…');
    ctl('restart', true).then(function (r) {
      var out = (r.out || '').trim();
      toast(/^OK/.test(out) ? '服务已重启' : (out.replace(/^ERR:/, '') || '重启指令已发出'));
      setTimeout(refreshHome, 1200);
    });
  }

  function reloadConfig() {
    exec('sh "' + MODDIR + '/action.sh" reload all', true).then(function (r) {
      toast((r.out || '').trim() || '配置已重载');
    });
  }

  /* ─────────── 自检 ─────────── */
  function runSelfTest() {
    var box = $('selftest-out');
    if (box) { box.textContent = '检测中…'; box.classList.add('is-show'); }
    return ctl('selftest', true).then(function (r) {
      var out = (r.out || '').trim();
      if (!out) {
        if (box) box.textContent = '× WebUI 执行桥无响应\n· 命令未返回任何内容\n· 请确认模块已激活并重启管理器后重试';
        state.bridge = 'fail';
        toast('执行桥无响应');
        return;
      }
      state.bridge = 'ok';
      var lines = out.split('\n').filter(Boolean).map(function (l) {
        var i = l.indexOf(':');
        var k = l.slice(0, i), v = l.slice(i + 1);
        var name = {
          BRIDGE: '执行桥', MODDIR: '模块目录', PATH: '模块路径', CTL: '控制脚本',
          ACTION: 'action.sh', ENGINE: '引擎文件', CONF: '调度配置',
          MVT: '温控脚本', LOGDIR: '日志目录', STATE: '功能状态',
          EXTDIR: '外部配置目录', SNAP: '原始快照', ROOT: '运行权限'
        }[k] || k;
        var okFlag = (v === '1' || v === 'ok' || (k === 'ROOT' && v === '0'));
        var mark = (v === '0' && k !== 'ROOT') ? '×' : (okFlag ? '✓' : '·');
        return mark + ' ' + name + '：' + v;
      });
      if (box) box.textContent = lines.join('\n');
    });
  }

  /* ─────────── 诊断包 ─────────── */
  function runBugreport() {
    var box = $('selftest-out');
    if (box) { box.textContent = '正在打包日志与设备信息…'; box.classList.add('is-show'); }
    toast('正在打包…');
    return ctl('bugreport', true).then(function (r) {
      var out = (r.out || '').trim();
      if (out.indexOf('OK:') === 0) {
        var p = out.slice(3);
        if (box) box.textContent = '✓ 诊断包已导出\n' + p;
        toast('已保存到 Download');
      } else {
        if (box) box.textContent = '× 导出失败\n' + (out || '执行桥无响应');
        toast('导出失败');
      }
    });
  }

  /* ─────────── 还原系统参数（两次点击确认） ─────────── */
  var _restoreArmed = 0;
  function runRestore() {
    var now = Date.now();
    if (now - _restoreArmed > 4000) {
      _restoreArmed = now;
      toast('再次点击以确认还原');
      return;
    }
    _restoreArmed = 0;
    toast('正在还原…');
    return ctl('restore', true).then(function (r) {
      var out = (r.out || '').trim();
      if (out.indexOf('OK:restored:') === 0) {
        toast('已还原 ' + out.split(':')[2] + ' 项参数');
      } else {
        toast(out.replace(/^ERR:/, '') || '还原失败');
      }
      refreshHome();
    });
  }

  /* ─────────── 轮询 ─────────── */
  var pollTimer = null;
  function schedulePolling() {
    if (pollTimer) clearInterval(pollTimer);
    pollTimer = setInterval(function () {
      if (document.hidden) return;
      if (state.page === 'home') refreshHome();
      else if (state.page === 'power') refreshPower();
    }, state.rate);
  }

  /* ─────────── 事件绑定 ─────────── */
  function bind() {
    qsa('.dock-item').forEach(function (b) {
      b.addEventListener('click', function () { go(b.getAttribute('data-nav')); });
    });

    var tb = $('theme-btn');
    if (tb) tb.addEventListener('click', function () {
      var cur = document.documentElement.getAttribute('data-theme');
      applyTheme(cur === 'dark' ? 'light' : 'dark');
    });

    qsa('#theme-seg button').forEach(function (b) {
      b.addEventListener('click', function () { applyTheme(b.getAttribute('data-theme-set')); });
    });

    qsa('#rate-seg button').forEach(function (b) {
      b.addEventListener('click', function () {
        state.rate = num(b.getAttribute('data-rate'), 3000);
        try { localStorage.setItem(LS_RATE, String(state.rate)); } catch (e) {}
        qsa('#rate-seg button').forEach(function (x) { x.classList.toggle('is-active', x === b); });
        schedulePolling();
        toast('刷新频率 ' + (state.rate / 1000) + ' 秒');
      });
    });

    // 开屏影片开关：只影响下次启动，本次已在播的不打断
    var fsw = $('film-switch');
    if (fsw) {
      if (window.LNIntro) fsw.checked = LNIntro.enabled();
      fsw.addEventListener('change', function () {
        var on = !!fsw.checked;
        if (window.LNIntro) LNIntro.setEnabled(on);
        toast(on ? '开屏影片已开启，下次打开生效' : '开屏影片已关闭，下次打开不再播放');
      });
    }

    // 功能详情二级页
    var back = $('detail-back');
    if (back) back.addEventListener('click', closeDetail);
    var dsw = $('detail-switch');
    if (dsw) dsw.addEventListener('change', function () {
      var id = state.detailId;
      if (!id) return;
      var meta = FEATURE_META[id] || { name: id };
      if (id === 'batteryunlock') {
        if (!state.isXiaomi) { dsw.checked = false; toast('小米设备专属功能，当前设备不可用'); return; }
        if (!dsw.checked) {
          dsw.disabled = true;
          ctl('feat off batteryunlock', true, 30000).then(function (r) {
            dsw.disabled = false;
            var ok = /^OK/.test((r.out || '').trim());
            var msg = (r.out || '').replace(/^ERR:/, '').trim();
            // 同主列表：部分成功也按"已关闭"渲染，不能把开关拨回开启态
            var partial = !ok && msg.indexOf('解容已关闭') >= 0;
            if (ok || partial) {
              state.features[id] = 'disabled';
              dsw.checked = false;
              toast(ok ? '电池解容已关闭，重启后 BAA 重新接管' : msg);
              loadFeatures();
              setTimeout(function () { if (state.detailId === 'batteryunlock') renderBatteryUnlock(); }, 600);
            } else {
              dsw.checked = true;
              toast(msg || '关闭失败');
            }
          }, function () {
            dsw.disabled = false;
            dsw.checked = true;
            toast('操作超时');
          });
          return;
        }
        dsw.checked = false;
        dangerConfirm({
          title: '开启电池解容？',
          body: '该功能会阻止小米 BAA 电池抗老化服务启动，让充电截止电压回到出厂未降压值。',
          list: '<li>禁用后电池失去厂商的老化降压保护，衰减会加快</li>' +
                '<li>长期高温满电存在鼓包风险，夏天边充边玩尤其明显</li>' +
                '<li>只释放被策略压住的容量，不会让已衰减的电芯变新</li>' +
                '<li>可随时关闭；卸载模块会自动恢复</li>'
        }, function () {
          ctl('feat on batteryunlock', true, 45000).then(function (r) {
            if (/^OK/.test((r.out || '').trim())) {
              state.features[id] = 'enabled';
              dsw.checked = true;
              toast('电池解容已开启，需完整重启（关机再开机）生效，软重启无效');
              loadFeatures();
              setTimeout(function () { if (state.detailId === 'batteryunlock') renderBatteryUnlock(); }, 600);
            } else {
              dsw.checked = false;
              var msg = (r.out || '').replace(/^ERR:/, '');
              toast(msg === 'NO_BAA' ? '本机没有 BAA 服务，无需解容' : (msg || '开启失败'));
            }
          });
        });
        return;
      }
      if (id === 'cloudcontrol') {
        ctl('cloud set enabled ' + (dsw.checked ? '1' : '0'), true).then(function (r) {
          if (/^OK/.test((r.out || '').trim())) {
            state.features[id] = dsw.checked ? 'enabled' : 'disabled';
            toast(meta.name + (dsw.checked ? ' 已启用' : ' 已停用'));
            loadFeatures();
            setTimeout(function () { if (state.detailId === 'cloudcontrol') renderCloudDetail(); }, 700);
          } else { toast('操作失败'); dsw.checked = !dsw.checked; }
        });
        return;
      }
      if (id === 'gamefreq') {
        ctl('freq set enabled ' + (dsw.checked ? '1' : '0'), true).then(function (r) {
          if (/^OK/.test((r.out || '').trim())) {
            state.features[id] = dsw.checked ? 'enabled' : 'disabled';
            toast(meta.name + (dsw.checked ? ' 已启用' : ' 已停用'));
            loadFeatures();
            setTimeout(function () { if (state.detailId === 'gamefreq') renderGameFreqDetail(); }, 700);
          } else { toast('操作失败'); dsw.checked = !dsw.checked; }
        });
        return;
      }
      if (id === 'gamefps') {
        ctl('gamefps ' + (dsw.checked ? 'on' : 'off'), true).then(function (r) {
          if (/^OK/.test((r.out || '').trim())) {
            state.features[id] = dsw.checked ? 'enabled' : 'disabled';
            toast(meta.name + (dsw.checked ? ' 已启用' : ' 已停用'));
            loadFeatures();
          } else { toast('操作失败'); dsw.checked = !dsw.checked; }
        });
        return;
      }
      ctl('feat ' + (dsw.checked ? 'on' : 'off') + ' ' + id, true).then(function (r) {
        if (/^OK/.test((r.out || '').trim())) {
          state.features[id] = dsw.checked ? 'enabled' : 'disabled';
          toast(meta.name + (dsw.checked ? ' 已启用' : ' 已停用'));
          loadFeatures();
          if (id === 'nexus-core') setTimeout(refreshHome, 900);
        } else { toast('操作失败'); dsw.checked = !dsw.checked; }
      });
    });

    var toggleBtn = $('btn-toggle-engine');
    if (toggleBtn) toggleBtn.addEventListener('click', toggleEngine);

    var r1 = $('btn-restart-module');
    if (r1) r1.addEventListener('click', restartModule);
    var r2 = $('btn-restart-2');
    if (r2) r2.addEventListener('click', restartModule);
    var rl = $('btn-reload');
    if (rl) rl.addEventListener('click', reloadConfig);
    var st = $('btn-selftest');
    if (st) st.addEventListener('click', runSelfTest);
    var br = $('btn-bugreport');
    if (br) br.addEventListener('click', runBugreport);
    var rs = $('btn-restore');
    if (rs) rs.addEventListener('click', runRestore);

    var bp = $('bypass-switch');
    if (bp) bp.addEventListener('change', function () { toggleBypass(bp.checked); });

    var fs = $('fast-switch');
    if (fs) fs.addEventListener('change', function () { toggleFastCharge(fs.checked); });

    var gm = $('gear-minus');
    if (gm) gm.addEventListener('click', function () { stepGear(-1); });
    var gp = $('gear-plus');
    if (gp) gp.addEventListener('click', function () { stepGear(1); });

    var pb = $('chg-probe-btn');
    if (pb) pb.addEventListener('click', probeCharge);

    var cbb = $('chg-boost-btn');
    if (cbb) cbb.addEventListener('click', function () {
      if (state.boostOn) restoreChargeBoost();
      else openChargeBoostConfirm();
    });

    var logTabs = $('log-tabs');
    if (logTabs) logTabs.addEventListener('click', function (e) {
      var chip = e.target.closest('.chip');
      if (!chip) return;
      state.logCat = chip.getAttribute('data-log');
      qsa('.chip', logTabs).forEach(function (c) { c.classList.toggle('is-active', c === chip); });
      refreshLog();
    });

    var lr = $('btn-log-refresh');
    if (lr) lr.addEventListener('click', refreshLog);
    var lc = $('btn-log-clear');
    if (lc) lc.addEventListener('click', clearLog);

    if (mql) {
      var onChange = function () {
        var saved = 'light';
        try { saved = localStorage.getItem(LS_THEME) || 'light'; } catch (e) {}
        if (saved === 'auto') applyTheme('auto');
      };
      if (mql.addEventListener) mql.addEventListener('change', onChange);
      else if (mql.addListener) mql.addListener(onChange);
    }

    document.addEventListener('visibilitychange', function () {
      if (!document.hidden && (state.page === 'home' || state.page === 'power')) {
        PAGE_LOADERS[state.page]();
      }
    });
  }

  /* ─────────── 开屏 ─────────── */
  // 静音播 4K 影片；起不来换 1080，再不行退回原来的 3 秒文字开屏。
  // 影片侧的收尾由 intro/intro.js 负责，这里只决定「谁上场」和出错补位。
  function startSplash() {
    var old = $('splash');
    if (window.LNIntro && LNIntro.enabled()) {
      var mounted = false;
      try {
        mounted = LNIntro.start({
          onDone: function (reason) {
            if (reason === 'fail' || reason === 'error' || reason === 'timeout') {
              // 影片放不出来 / 起播被拦死 / 手势也起不来：把文字开屏请回来顶一下
              runSplash(1600);
            } else if (old && old.parentNode) {
              // 正常跳过 / 播完：文字开屏用完即弃，不留在 DOM 里
              old.parentNode.removeChild(old);
            }
          }
        });
      } catch (e) {
        mounted = false;
      }
      if (mounted) {
        // 先留着（hidden），影片失败时还要靠它补位
        if (old) old.hidden = true;
        return;
      }
    }
    runSplash();
  }

  // hold 省略时按 reduced-motion 取 0.5s / 3s；补位时传更短的值。
  function runSplash(hold) {
    var el = $('splash');
    if (!el) return;
    el.hidden = false;
    var reduce = false;
    try { reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches; } catch (e) {}
    var wait = num(hold, 0) || (reduce ? 500 : 3000);

    function dismiss() {
      if (!el || el.classList.contains('is-out')) return;
      el.classList.add('is-out');
      setTimeout(function () {
        if (el && el.parentNode) el.parentNode.removeChild(el);
      }, 560);
    }

    setTimeout(dismiss, wait);
  }

  // 首屏前先取一次 status：机型名与能力位要尽早就位，
  // 否则「平台未收录」「解容」这些依赖能力位的块会先按默认值闪一下。
  // 这段原先长在文字开屏里，换成影片开屏后它不会执行，故独立出来。
  function primeStatus() {
    ctl('status').then(function (r) {
      var m = parseKV(r.out || '');
      var dev = (m.MARKET || m.MODEL || '').trim();
      var hello = $('splash-hello');
      if (dev && hello) hello.textContent = '欢迎尊贵的 ' + dev + ' 用户使用本模块';
      if (m.IS_XIAOMI === '0') state.isXiaomi = false;
      else if (m.IS_XIAOMI === '1') state.isXiaomi = true;
      state.deepSupport = m.DEEP_SUPPORT !== '0';
      state.sceneSupport = m.SCENE_SUPPORT !== '0';
      state.baaSupported = m.BAA_SUPPORT !== '0';
      state.deviceLabel = dev || state.deviceLabel;
    }, function () {});
  }

  /* ─────────── 启动 ─────────── */
  function boot() {
    startSplash();
    primeStatus();
    loadTheme();

    var savedRate = 3000;
    try { savedRate = num(localStorage.getItem(LS_RATE), 3000); } catch (e) {}
    if (savedRate !== 2000 && savedRate !== 3000 && savedRate !== 5000) savedRate = 3000;
    state.rate = savedRate;
    qsa('#rate-seg button').forEach(function (b) {
      b.classList.toggle('is-active', num(b.getAttribute('data-rate')) === savedRate);
    });

    bind();
    go('home');
    schedulePolling();

    // 首屏探测执行桥（管理器注入桥偶有延迟，失败重试一次）
    probeBridge(0);
  }

  function probeBridge(attempt) {
    return ctl('selftest', true).then(function (r) {
      if ((r.out || '').indexOf('BRIDGE:ok') >= 0) {
        state.bridge = 'ok';
        refreshHome();
        return true;
      }
      if (attempt < 2) {
        return new Promise(function (res) {
          setTimeout(function () { res(probeBridge(attempt + 1)); }, 1200);
        });
      }
      state.bridge = 'fail';
      setEnginePill(false, '未连接');
      setText($('hero-state'), '未连接到模块');
      setText($('hero-note'), 'WebUI 执行桥不可用，请在设置页运行自检');
      var b = $('btn-toggle-engine');
      if (b) b.disabled = true;
      return false;
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
