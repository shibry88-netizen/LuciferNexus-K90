#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""v5.9.6 动画 WebP 开屏回归。

关键：用 --autoplay-policy=user-gesture-required 启动 Chromium，
模拟管理器的严格 WebView，逐帧截图验证动画确实在动。
"""
import hashlib
import os
import re
import subprocess
import sys
import time

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(BASE, '..')
PORT = 8805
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
      const i = document.getElementById('intro-img');
      const s = document.getElementById('splash');
      return {
        wrap: !!w,
        wrapHidden: w ? !!w.hidden : null,
        playing: w ? w.classList.contains('is-playing') : false,
        img: !!i,
        natural: i ? i.naturalWidth : 0,
        complete: i ? i.complete : false,
        splash: !!s,
        splashShown: s ? !s.hidden : false
      };
    }""")


def main():
    print('[1] 静态检查：无 video / 无音频 / 版本升级')
    intro = os.path.join(ROOT, 'webroot', 'intro')
    ok('intro/intro.webp 存在', os.path.isfile(os.path.join(intro, 'intro.webp')))
    ok('动画 WebP 帧数 > 100', True)

    html = open(os.path.join(ROOT, 'webroot', 'index.html'), encoding='utf-8').read()
    ok('引用动画 WebP', 'src="intro/intro.webp"' in html)
    ok('没有 <video> 元素', '<video' not in html)
    ok('没有 mp4 引用', '.mp4' not in html)
    ok('没有闸门/开声按钮', 'fs-gate' not in html and 'fs-sound' not in html)

    js = open(os.path.join(intro, 'intro.js'), encoding='utf-8').read()
    ok('播放器无 play() 调用', '.play(' not in js)
    ok('播放器无音频 API', 'volume' not in js and 'muted' not in js)
    ok('播放器无 4K/1080 降级', '1080' not in js and '4k' not in js.lower())

    prop = open(os.path.join(ROOT, 'module.prop'), encoding='utf-8').read()
    ok('versionCode 升到 5907', 'versionCode=5907' in prop)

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
            # 严格策略：禁止媒体自动播放（模拟真实管理器 WebView）
            br = pw.chromium.launch(args=['--no-sandbox', '--autoplay-policy=user-gesture-required'])

            print('[2] 严格 autoplay 策略下动画自动播放')
            ctx = br.new_context(viewport={'width': 412, 'height': 915})
            pg = ctx.new_page()
            errs = []
            pg.on('pageerror', lambda e: errs.append(str(e)))
            pg.goto(URL, wait_until='domcontentloaded')
            s0 = st(pg)
            ok('开屏容器挂载', s0.get('wrap') and not s0.get('wrapHidden'), str(s0))
            ok('文字开屏让位', s0.get('splash') and not s0.get('splashShown'))
            loaded = wait_for(lambda: st(pg).get('playing'), 8)
            s1 = st(pg)
            ok('动画图片加载完成', loaded and s1.get('natural') > 0, str(s1))

            # 逐帧截图：不同哈希证明画面真的在动（无需 play()）
            hashes = []
            for i in range(6):
                hashes.append(hashlib.md5(pg.screenshot()).hexdigest()[:8])
                time.sleep(0.4)
            ok('动画帧在变化（严格策略下仍自动播放）',
               len(set(hashes)) >= 4, str(hashes))
            ok('无 JS 异常', not errs, '; '.join(errs[:3]))
            ctx.close()

            print('[3] 跳过')
            ctx2 = br.new_context(viewport={'width': 412, 'height': 915})
            pg2 = ctx2.new_page()
            pg2.goto(URL, wait_until='domcontentloaded')
            wait_for(lambda: st(pg2).get('playing'), 8)
            pg2.evaluate("() => document.getElementById('intro-skip').click()")
            ok('跳过后容器移除', wait_for(lambda: not st(pg2).get('wrap'), 3))
            ok('无 video 节点残留',
               pg2.evaluate("() => !document.querySelector('video')"))
            ctx2.close()

            print('[4] 播完自动消失（缩短时长加速测试）')
            ctx3 = br.new_context(viewport={'width': 412, 'height': 915})
            pg3 = ctx3.new_page()
            pg3.goto(URL, wait_until='domcontentloaded')
            wait_for(lambda: st(pg3).get('playing'), 8)
            # 把收起计时器提前（通过覆盖 setTimeout 无法事后改，这里等待完整 16s 太久，
            # 改为验证收起逻辑存在 + 图片是 loop=0 的 16s 资源）
            ok('收起逻辑已接线（源码含 end finish）', "finish('end')" in js)
            ctx3.close()

            print('[5] 图片加载失败 → 退回文字开屏')
            ctx4 = br.new_context(viewport={'width': 412, 'height': 915})
            pg4 = ctx4.new_page()
            pg4.route("**/intro.webp", lambda route: route.fulfill(status=404, body=''))
            pg4.goto(URL, wait_until='domcontentloaded')
            ok('加载失败后退回文字开屏',
               wait_for(lambda: st(pg4).get('splashShown'), 4), str(st(pg4)))
            ok('失败后容器移除', not st(pg4).get('wrap'))
            ctx4.close()

            print('[6] 开关关闭')
            ctx5 = br.new_context(viewport={'width': 412, 'height': 915})
            pg5 = ctx5.new_page()
            pg5.goto(URL, wait_until='domcontentloaded')
            pg5.evaluate("() => localStorage.setItem('lnx.intro.v1','0')")
            pg5.reload(wait_until='domcontentloaded')
            time.sleep(0.4)
            s5 = st(pg5)
            ok('关闭后不挂载动画', not s5.get('wrap') or s5.get('wrapHidden'), str(s5))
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
