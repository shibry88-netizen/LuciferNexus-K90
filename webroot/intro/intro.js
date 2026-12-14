/* 开屏动画（v5.9.6 · 动画 WebP 版）
   · 用 <img> 播 animated WebP —— 图片动画不受 WebView 的
     mediaPlaybackRequiresUserGesture 限制，无需 play()，必定自动播。
   · 没有音频、没有闸门、没有降级逻辑，能出错的地方全部删掉。
   · 只负责：定时收起、跳过、图片加载失败时退回文字开屏。 */
(function (win, doc) {
  'use strict';

  var LS_KEY = 'lnx.intro.v1';

  function $(id) { return doc.getElementById(id); }

  function enabled() {
    var v = '1';
    try { v = win.localStorage.getItem(LS_KEY) || '1'; } catch (e) {}
    return v !== '0';
  }

  function setEnabled(on) {
    try { win.localStorage.setItem(LS_KEY, on ? '1' : '0'); } catch (e) {}
  }

  function start(opts) {
    opts = opts || {};
    var wrap = $('intro-wrap');
    var img = $('intro-img');
    if (!wrap || !img) return false;
    wrap.hidden = false;

    var skip = $('intro-skip');
    var done_ = false;
    var hideTimer = 0;
    var loadTimer = 0;

    function finish(reason) {
      if (done_) return;
      done_ = true;
      clearTimeout(hideTimer);
      clearTimeout(loadTimer);
      wrap.classList.add('is-out');
      win.setTimeout(function () {
        if (wrap.parentNode) wrap.parentNode.removeChild(wrap);
        if (typeof opts.onDone === 'function') {
          try { opts.onDone(reason); } catch (e) {}
        }
      }, 380);
    }

    function onReady() {
      if (done_) return;
      clearTimeout(loadTimer);
      wrap.classList.add('is-playing');
      if (skip) skip.classList.add('is-on');
      // 16s 动画播完自然收起；留 0.3s 余量给最后一帧
      hideTimer = win.setTimeout(function () { finish('end'); }, 16300);
    }

    if (skip) skip.addEventListener('click', function (e) {
      if (e) { e.preventDefault(); e.stopPropagation(); }
      finish('skip');
    });

    // 图片加载失败 → 立刻退回文字开屏，绝不卡住
    img.addEventListener('error', function () { finish('fail'); });
    if (img.complete) {
      // 脚本执行时图片可能已加载完（也可能已失败），按结果直接判定
      if (img.naturalWidth > 0) onReady();
      else finish('fail');
    } else {
      img.addEventListener('load', onReady, { once: true });
      loadTimer = win.setTimeout(function () {
        if (!done_ && !(img.naturalWidth > 0)) finish('fail');
      }, 6000);
    }

    return true;
  }

  win.LNIntro = { start: start, enabled: enabled, setEnabled: setEnabled };
})(window, document);
