#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""v5.9.5 静音开屏回归。

核心：新路径 intro/ + 静音视频 + 无音频逻辑 + 失败立刻退回文字开屏。
"""
import os
import re
import subprocess
import sys
import time

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(BASE, '..')
PORT = 8797
URL = f'http://127.0.0.1:{PORT}/'

PASS = 0
FAIL = 0
FAILS = []


def ok(name, cond, extra=''):
    global PASS, FAIL
    if cond:
        PASS += 1
        print(f'  PASS  {name}')
    else:
        FAIL += 1
        FAILS.append(name)
        print(f'  FAIL  {name}  {extra}')


def wait_for(fn, timeout=8.0, step=0.1):
    end = time.time() + timeout
    while time.time() < end:
        if fn():
            return True
        time.sleep(step)
    return False


def st(pg):
    return pg.evaluate("""() => {
      const w = document.getElementById('intro-wrap');
      const f = document.getElementById('intro-film');
      const s = document.getElementById('splash');
      return {
        wrap: !!w,
        wrapHidden: w ? !!w.hidden : null,
        playing: w ? w.classList.contains('is-playing') : false,
        src: f ? (f.currentSrc || '') : '',
        t: f ? (f.currentTime || 0) : 0,
        paused: f ? f.paused : null,
        muted: f ? f.muted : null,
        w: f ? f.videoWidth : 0,
        splash: !!s,
        splashShown: s ? !s.hidden : false
      };
    }""")


def main():
    print('[1] 静态检查：路径隔离 / 静音 / 版本号')
    intro = os.path.join(ROOT, 'webroot', 'intro')
    for f in ('intro.js', 'intro.css', 'intro-4k.mp4', 'intro-1080.mp4', 'poster.jpg'):
        ok(f'intro/{f} 存在', os.path.isfile(os.path.join(intro, f)))

    html = open(os.path.join(ROOT, 'webroot', 'index.html'), encoding='utf-8').read()
    ok('引用 intro/intro.js', 'intro/intro.js?v=__BUILD__' in html)
    ok('引用 intro/intro.css', 'intro/intro.css?v=__BUILD__' in html)
    ok('已无旧 splash/film.js 引用', 'splash/film.js' not in html)
    ok('已无 fs-gate（轻触播放闸门）', 'fs-gate' not in html)
    ok('已无 fs-sound（点击开启声音）', 'fs-sound' not in html)
    ok('video 带 muted 属性', bool(re.search(r'id="intro-film"[^>]*muted', html)))
    ok('4K 源在 1080 之前',
       0 < html.find('intro-4k.mp4') < html.find('intro-1080.mp4'))

    js = open(os.path.join(intro, 'intro.js'), encoding='utf-8').read()
    ok('播放器无开声/闸门逻辑',
       'autoUnmute' not in js and 'showSound' not in js and 'showGate' not in js
       and '.muted = false' not in js)

    prop = open(os.path.join(ROOT, 'module.prop'), encoding='utf-8').read()
    ok('versionCode 已升到 5906', 'versionCode=5906' in prop)

    cust = open(os.path.join(ROOT, 'customize.sh'), encoding='utf-8').read()
    ok('装 WebUI 时清掉旧 splash 目录',
       bool(re.search(r'INSTALL_WEBUI" = "1"[^}]*rm -rf "\$MODPATH/webroot/splash"', cust, re.S)))

    srv = subprocess.Popen([sys.executable, os.path.join(BASE, 'mock_server.py'), str(PORT)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    import urllib.request
    for _ in range(100):
        try:
            urllib.request.urlopen(URL, timeout=1)
            break
        except Exception:
            time.sleep(0.1)

    from playwright.sync_api import sync_playwright
    try:
        with sync_playwright() as pw:
            br = pw.chromium.launch(args=['--no-sandbox'])

            print('[2] 正常播放')
            ctx = br.new_context(viewport={'width': 412, 'height': 915})
            pg = ctx.new_page()
            errs = []
            pg.on('pageerror', lambda e: errs.append(str(e)))
            pg.goto(URL, wait_until='domcontentloaded')
            s0 = st(pg)
            ok('开屏容器挂载', s0.get('wrap') and not s0.get('wrapHidden'), str(s0))
            ok('文字开屏让位', s0.get('splash') and not s0.get('splashShown'))
            got = wait_for(lambda: st(pg).get('t', 0) > 0.2, 8)
            s1 = st(pg)
            ok('影片开始播放', got, str(s1))
            ok('4K 优先', 'intro-4k.mp4' in s1.get('src', ''), s1.get('src'))
            ok('保持静音', s1.get('muted') is True, str(s1.get('muted')))
            ok('全屏播放标记已置', s1.get('playing') is True)
            ok('无「轻触播放」闸门',
               pg.evaluate("() => !document.getElementById('fs-gate')"))
            ok('无「点击开启声音」',
               pg.evaluate("() => !document.getElementById('fs-sound')"))
            ok('无 JS 异常', not errs, '; '.join(errs[:3]))

            print('[3] 跳过')
            pg.evaluate("() => document.getElementById('intro-skip').click()")
            ok('跳过后容器移除', wait_for(lambda: not st(pg).get('wrap'), 3))
            ok('跳过后 video 节点消失',
               pg.evaluate("() => !document.getElementById('intro-film')"))
            ctx.close()

            print('[4] 播完自动消失')
            ctx2 = br.new_context(viewport={'width': 412, 'height': 915})
            pg2 = ctx2.new_page()
            pg2.goto(URL, wait_until='domcontentloaded')
            wait_for(lambda: st(pg2).get('t', 0) > 0.2, 8)
            pg2.evaluate("""() => {
              const f = document.getElementById('intro-film');
              f.currentTime = Math.max(0, f.duration - 0.25);
            }""")
            ok('播完后容器移除', wait_for(lambda: not st(pg2).get('wrap'), 6))
            ctx2.close()

            print('[5] 起播失败立刻退回文字开屏（真机症状）')
            ctx3 = br.new_context(viewport={'width': 412, 'height': 915})
            pg3 = ctx3.new_page()
            pg3.add_init_script("""
              (() => {
                HTMLMediaElement.prototype.play = function () {
                  return Promise.reject(new DOMException('blocked','NotAllowedError'));
                };
              })();
            """)
            pg3.goto(URL, wait_until='domcontentloaded')
            ok('起播失败后 4s 内退回文字开屏',
               wait_for(lambda: st(pg3).get('splashShown'), 5), str(st(pg3)))
            ok('失败后影片容器移除', not st(pg3).get('wrap'))
            ok('文字开屏随后收起',
               wait_for(lambda: not st(pg3).get('splash'), 4))
            ctx3.close()

            print('[6] 4K 起不来换 1080')
            ctx4 = br.new_context(viewport={'width': 412, 'height': 915})
            pg4 = ctx4.new_page()
            pg4.add_init_script("""
              (() => {
                const orig = HTMLMediaElement.prototype.play;
                let first = true;
                HTMLMediaElement.prototype.play = function () {
                  if (this.currentSrc && this.currentSrc.indexOf('intro-4k') >= 0 && first) {
                    first = false;
                    return Promise.reject(new DOMException('decode','NotSupportedError'));
                  }
                  return orig.apply(this, arguments);
                };
              })();
            """)
            pg4.goto(URL, wait_until='domcontentloaded')
            sw = wait_for(lambda: 'intro-1080.mp4' in st(pg4).get('src', ''), 8)
            s4 = st(pg4)
            ok('4K 起播失败后切到 1080', sw, str(s4))
            ok('1080 继续播放', wait_for(lambda: st(pg4).get('t', 0) > 0.2, 8), str(st(pg4)))
            ok('始终静音', st(pg4).get('muted') is True)
            ctx4.close()

            print('[7] 开关关闭')
            ctx5 = br.new_context(viewport={'width': 412, 'height': 915})
            pg5 = ctx5.new_page()
            pg5.goto(URL, wait_until='domcontentloaded')
            pg5.evaluate("() => localStorage.setItem('lnx.intro.v1','0')")
            pg5.reload(wait_until='domcontentloaded')
            time.sleep(0.4)
            s5 = st(pg5)
            ok('关闭后不挂载影片', not s5.get('wrap') or s5.get('wrapHidden'), str(s5))
            ok('直接走文字开屏', s5.get('splashShown'))
            ctx5.close()

            br.close()
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except Exception:
            srv.kill()

    print()
    print(f'  合计 {PASS + FAIL} 项：通过 {PASS}，失败 {FAIL}')
    if FAIL:
        print('  失败项：')
        for f in FAILS:
            print('   - ' + f)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
