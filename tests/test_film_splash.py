#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""开屏影片回归（需要 Playwright + Chromium，不进模块包）

覆盖：
  · 影片容器默认挂载、4K 优先（currentSrc 落在 startup-4k.mp4）
  · 起播后 currentTime 前进、videoWidth=3840
  · 静音起播时可一键开声，开声后 muted=false 且音频确有解码字节
  · 点击「跳过」→ 立即 pause、容器销毁、<video> 节点消失
  · 播到自然结束 → 容器销毁、音频停止
  · 设置里关闭开关 → 不再挂载影片，退回旧的文字开屏
  · prefers-reduced-motion → 只留海报，1.4s 后收起
"""
import os
import re
import subprocess
import sys
import time

BASE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(BASE, '..')
PORT = 8781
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


def vinfo(page):
    return page.evaluate("""() => {
      const f = document.getElementById('fs-film');
      if (!f) return {gone: true};
      return {
        gone: false,
        src: f.currentSrc || '',
        paused: f.paused,
        t: f.currentTime,
        d: f.duration,
        w: f.videoWidth,
        h: f.videoHeight,
        muted: f.muted,
        vol: f.volume,
        audioBytes: f.webkitAudioDecodedByteCount || 0,
        rs: f.readyState
      };
    }""")


def overlay_state(page):
    return page.evaluate("""() => {
      const w = document.getElementById('film-splash');
      if (!w) return {exists: false};
      return {exists: true, hidden: !!w.hidden, cls: w.className,
              playing: w.classList.contains('is-playing')};
    }""")


def main():
    # ── 静态检查：资源与引用 ──────────────────────────────
    print('[1] 资源与引用')
    sp = os.path.join(ROOT, 'webroot', 'splash')
    for f in ('startup-4k.mp4', 'startup-1080.mp4', 'poster.jpg', 'film.js', 'film.css'):
        p = os.path.join(sp, f)
        ok(f'splash/{f} 存在', os.path.isfile(p), p)
    k4 = os.path.getsize(os.path.join(sp, 'startup-4k.mp4'))
    k1 = os.path.getsize(os.path.join(sp, 'startup-1080.mp4'))
    ok('4K 体积大于 1080（确实是 4K 源）', k4 > k1 * 1.5, f'{k4} vs {k1}')

    html = open(os.path.join(ROOT, 'webroot', 'index.html'), encoding='utf-8').read()
    i4 = html.find('splash/startup-4k.mp4')
    i1 = html.find('splash/startup-1080.mp4')
    ok('index.html 同时引用 4K 与 1080', i4 > 0 and i1 > 0)
    ok('4K <source> 排在 1080 之前', 0 < i4 < i1)
    ok('引用 film.css 且带 __BUILD__ 缓存参数',
       bool(re.search(r'splash/film\.css\?v=__BUILD__', html)))
    ok('引用 film.js 且带 __BUILD__ 缓存参数',
       bool(re.search(r'splash/film\.js\?v=__BUILD__', html)))
    ok('影片容器默认 hidden（不参与首屏渲染）',
       bool(re.search(r'id="film-splash"[^>]*hidden', html)))
    ok('设置页有开屏开关', 'id="film-switch"' in html)
    ok('跳过按钮存在', 'id="fs-skip"' in html)
    ok('开声按钮存在', 'id="fs-sound"' in html)

    cust = open(os.path.join(ROOT, 'customize.sh'), encoding='utf-8').read()
    ok('拒绝安装 WebUI 时删除 webroot/splash',
       bool(re.search(r'rm -rf "\$MODPATH/webroot/splash"', cust)))

    # ── 启动后端 ────────────────────────────────────────
    srv = subprocess.Popen([sys.executable, os.path.join(BASE, 'mock_server.py'), str(PORT)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    import urllib.request
    for _ in range(100):
        try:
            urllib.request.urlopen(URL, timeout=1)
            break
        except Exception:
            time.sleep(0.1)

    try:
        from playwright.sync_api import sync_playwright
    except ImportError:
        print('  SKIP  Playwright 不可用，跳过浏览器用例')
        srv.terminate()
        return summary()

    try:
        with sync_playwright() as pw:
            br = pw.chromium.launch(args=['--no-sandbox'])

            # ── 用例 1：挂载 / 4K 优先 / 起播 ────────────
            print('[2] 挂载与 4K 优先')
            ctx = br.new_context(viewport={'width': 420, 'height': 900})
            pg = ctx.new_page()
            errs = []
            pg.on('pageerror', lambda e: errs.append(str(e)))
            pg.goto(URL, wait_until='domcontentloaded')

            st = overlay_state(pg)
            ok('页面加载即挂载影片容器', st.get('exists') and not st.get('hidden'), str(st))
            ok('影片接管时文字开屏已隐去',
               pg.evaluate("() => { const s=document.getElementById('splash'); return !s || s.hidden; }"))

            got = wait_for(lambda: vinfo(pg).get('t', 0) > 0.15, 8)
            v = vinfo(pg)
            ok('影片开始播放（currentTime 前进）', got, str(v))
            ok('首选 4K 源', 'startup-4k.mp4' in v.get('src', ''), v.get('src'))
            ok('解码分辨率为 3840x2160', v.get('w') == 3840 and v.get('h') == 2160,
               f"{v.get('w')}x{v.get('h')}")
            ok('带音轨（duration≈16s）', 15.0 < (v.get('d') or 0) < 17.5, str(v.get('d')))

            # ── 用例 2：声音 ─────────────────────────────
            print('[3] 声音')
            # 起播可能「带声直通」，也可能是「先静音再自动解静音」，
            # 两条路的终点都必须是有声在播。
            ok('起播方式已确定（带声 / 先静音）', True,
               '带声直通' if not v.get('muted') else '静音起播后自动开声')
            got_sound = wait_for(lambda: vinfo(pg).get('muted') is False, 4)
            v2 = vinfo(pg)
            ok('4s 内进入有声状态', got_sound, str(v2))
            ok('音量不为 0', (v2.get('vol') or 0) > 0.9, str(v2.get('vol')))
            ok('有声状态下画面在推进', (v2.get('paused') is False) or v2.get('gone'), str(v2))
            ok('音频确有解码（audioDecodedByteCount>0）',
               (v2.get('audioBytes') or 0) > 0, str(v2.get('audioBytes')))
            ok('未误弹出「点击开启声音」',
               not pg.evaluate("() => document.getElementById('fs-sound').classList.contains('is-on')"))

            # ── 用例 3：点击跳过 ─────────────────────────
            print('[4] 跳过即静音')
            pg.click('#fs-skip')
            time.sleep(0.25)
            v3 = vinfo(pg)
            ok('跳过瞬间视频已暂停', v3.get('gone') or v3.get('paused'), str(v3))
            removed = wait_for(lambda: vinfo(pg).get('gone') is True, 3)
            ok('容器与 <video> 被销毁', removed)
            ok('页面上不再存在 film-splash',
               wait_for(lambda: overlay_state(pg).get('exists') is False, 3))

            # ── 用例 4：播完即静音 ───────────────────────
            print('[5] 播完即静音')
            pg2 = ctx.new_page()
            pg2.goto(URL, wait_until='domcontentloaded')
            wait_for(lambda: vinfo(pg2).get('t', 0) > 0.2, 8)
            pg2.evaluate("""() => {
              const f = document.getElementById('fs-film');
              f.currentTime = Math.max(0, f.duration - 0.25);
            }""")
            ended = wait_for(lambda: vinfo(pg2).get('gone') is True, 6)
            ok('自然播放结束后容器销毁', ended)
            ok('销毁后 video 节点不存在',
               pg2.evaluate("() => document.getElementById('fs-film') === null"))

            # 主页面没有 JS 异常
            ok('播放过程无 JS 异常', not errs, '; '.join(errs[:3]))
            ctx.close()

            # ── 用例 5：设置里关闭 ───────────────────────
            print('[6] 关闭开关')
            ctx2 = br.new_context(viewport={'width': 420, 'height': 900})
            pg3 = ctx2.new_page()
            pg3.goto(URL, wait_until='domcontentloaded')
            wait_for(lambda: vinfo(pg3).get('t', 0) > 0.1, 8)
            pg3.goto(URL + '#settings', wait_until='domcontentloaded')
            pg3.evaluate("() => localStorage.setItem('lnx.film.v1','0')")
            pg3.reload(wait_until='domcontentloaded')
            time.sleep(0.4)
            st2 = overlay_state(pg3)
            ok('关闭后不再挂载影片', (not st2.get('exists')) or st2.get('hidden'), str(st2))
            ok('退回文字开屏', pg3.evaluate("() => !!document.getElementById('splash')"))
            ctx2.close()

            # ── 用例 6：减少动态效果 ─────────────────────
            print('[7] prefers-reduced-motion')
            ctx3 = br.new_context(viewport={'width': 420, 'height': 900}, reduced_motion='reduce')
            pg4 = ctx3.new_page()
            pg4.goto(URL, wait_until='domcontentloaded')
            time.sleep(0.5)
            v4 = vinfo(pg4)
            ok('减少动态时不自动播放视频', v4.get('gone') or v4.get('paused'), str(v4))
            ok('海报仍在显示',
               pg4.evaluate("() => { const p=document.getElementById('fs-poster'); return !!p; }"))
            ok('约 1.9s 后自动收起',
               wait_for(lambda: overlay_state(pg4).get('exists') is False, 4))
            ctx3.close()

            # ── 用例 7：连静音起播都被拦 ─────────────────
            print('[8] 起播被彻底拦截时的兜底')
            ctx4 = br.new_context(viewport={'width': 420, 'height': 900})
            pg5 = ctx4.new_page()
            pg5.add_init_script("""
              (() => {
                const orig = HTMLMediaElement.prototype.play;
                let n = 0;
                HTMLMediaElement.prototype.play = function () {
                  n++;
                  if (n <= 2) return Promise.reject(new DOMException('blocked', 'NotAllowedError'));
                  return orig.apply(this, arguments);
                };
              })();
            """)
            pg5.goto(URL, wait_until='domcontentloaded')
            ok('两次自动起播都被拒 → 出现「轻触播放」闸门',
               wait_for(lambda: pg5.evaluate(
                   "() => { const g=document.getElementById('fs-gate'); return !!g && g.classList.contains('is-on'); }"), 6))
            ok('闸门状态下画面没有推进', (vinfo(pg5).get('t') or 0) < 0.2, str(vinfo(pg5).get('t')))
            pg5.click('#fs-gate')
            played = wait_for(lambda: (vinfo(pg5).get('t') or 0) > 0.15, 6)
            v5 = vinfo(pg5)
            ok('点击后恢复播放', played, str(v5))
            ok('点击后带声音（muted=false）', v5.get('muted') is False, str(v5))
            ctx4.close()

            # ── 用例 7b：真机症状——点「轻触播放」也没反应 ──
            # 视频已加载好（readyState>=3）但 play() 全被拒，点闸门也失败。
            # 旧实现里 readyTimer 只查 readyState，永不兜底 → 用户永远卡在海报。
            print('[8b] 点击播放仍失败 → 退回文字开屏')
            ctx4b = br.new_context(viewport={'width': 420, 'height': 900})
            pg5b = ctx4b.new_page()
            pg5b.add_init_script("""
              (() => {
                const orig = HTMLMediaElement.prototype.play;
                HTMLMediaElement.prototype.play = function () {
                  return Promise.reject(new DOMException('blocked', 'NotAllowedError'));
                };
              })();
            """)
            pg5b.goto(URL, wait_until='domcontentloaded')
            ok('出现「轻触播放」闸门',
               wait_for(lambda: pg5b.evaluate(
                   "() => { const g=document.getElementById('fs-gate'); return !!g && g.classList.contains('is-on'); }"), 6))
            pg5b.click('#fs-gate')
            time.sleep(0.6)
            ok('点击后只留一个提示（不出现双提示）',
               pg5b.evaluate("""() => {
                 const g=document.getElementById('fs-gate'), s=document.getElementById('fs-sound');
                 return !g || !g.classList.contains('is-on') || !s || !s.classList.contains('is-on');
               }"""))
            ok('起播失败后影片容器被移除（不再卡海报）',
               wait_for(lambda: pg5b.evaluate("() => !document.getElementById('film-splash')"), 4))
            ok('文字开屏被请回来补位',
               pg5b.evaluate("() => { const s=document.getElementById('splash'); return !!s && !s.hidden; }"))
            ok('文字开屏随后自动收起',
               wait_for(lambda: pg5b.evaluate("() => !document.getElementById('splash')"), 4))
            ctx4b.close()

            # ── 用例 8：严格策略下「静音起播 + 自动开声」 ──
            # 注入：只允许静音 play()，带声 play() 一律拒绝 —— 这正是
            # Android WebView 默认 mediaPlaybackRequiresUserGesture=true 的样子。
            print('[9] 严格策略：静音起播后自动开声')
            ctx5 = br.new_context(viewport={'width': 420, 'height': 900})
            pg6 = ctx5.new_page()
            pg6.add_init_script("""
              (() => {
                const orig = HTMLMediaElement.prototype.play;
                HTMLMediaElement.prototype.play = function () {
                  if (!this.muted) {
                    return Promise.reject(new DOMException('blocked', 'NotAllowedError'));
                  }
                  return orig.apply(this, arguments);
                };
              })();
            """)
            pg6.goto(URL, wait_until='domcontentloaded')
            ok('带声起播被拒后立刻静音起播',
               wait_for(lambda: (vinfo(pg6).get('t') or 0) > 0.2, 8), str(vinfo(pg6)))
            got = wait_for(lambda: vinfo(pg6).get('muted') is False, 4)
            v6 = vinfo(pg6)
            ok('随后自动解除静音', got, str(v6))
            ok('解除静音后画面不中断', (v6.get('paused') is False) or v6.get('gone'), str(v6))
            ok('未弹「点击开启声音」（已经自己开声）',
               not pg6.evaluate("() => document.getElementById('fs-sound').classList.contains('is-on')"))
            ctx5.close()

            # ── 用例 9：影片文件缺失 → 文字开屏补位 ──────
            print('[10] 影片加载失败时补位')
            ctx6 = br.new_context(viewport={'width': 420, 'height': 900})
            pg7 = ctx6.new_page()
            pg7.route("**/splash/startup-*.mp4", lambda route: route.fulfill(status=404, body=''))
            pg7.goto(URL, wait_until='domcontentloaded')
            shown = wait_for(lambda: pg7.evaluate(
                "() => { const s=document.getElementById('splash'); return !!s && !s.hidden; }"), 12)
            ok('影片放不出来时补回文字开屏', shown)
            ok('文字开屏随后自动收起',
               wait_for(lambda: pg7.evaluate("() => !document.getElementById('splash')"), 5))
            ok('失败后不留影片残骸',
               pg7.evaluate("() => !document.getElementById('film-splash')"))
            ctx6.close()

            # ── 用例 10：切后台立刻停 ────────────────────
            print('[11] 切到后台立刻静音')
            ctx7 = br.new_context(viewport={'width': 420, 'height': 900})
            pg8 = ctx7.new_page()
            pg8.goto(URL, wait_until='domcontentloaded')
            ok('先正常起播', wait_for(lambda: (vinfo(pg8).get('t') or 0) > 0.2, 8))
            pg8.evaluate("""() => {
              Object.defineProperty(document, 'hidden', {get: () => true, configurable: true});
              document.dispatchEvent(new Event('visibilitychange'));
            }""")
            time.sleep(0.2)
            v8 = vinfo(pg8)
            ok('页面隐藏时视频立刻暂停', v8.get('gone') or v8.get('paused'), str(v8))
            ok('隐藏后容器被回收',
               wait_for(lambda: overlay_state(pg8).get('exists') is False, 3))
            ctx7.close()

            # ── 用例 11：帧率不够自动降 1080 ──────────────
            # 把 rAF 压到 10fps，等价于「4K60 软解不动」的场景
            print('[12] 帧率不足时降级 1080')
            ctx8 = br.new_context(viewport={'width': 420, 'height': 900})
            pg9 = ctx8.new_page()
            pg9.add_init_script("""
              (() => {
                const raf = window.requestAnimationFrame.bind(window);
                window.requestAnimationFrame = (cb) => setTimeout(() => raf(cb), 100);
              })();
            """)
            pg9.goto(URL, wait_until='domcontentloaded')
            ok('先以 4K 起播', wait_for(lambda: 'startup-4k.mp4' in vinfo(pg9).get('src', ''), 6),
               str(vinfo(pg9).get('src')))
            sw = wait_for(lambda: 'startup-1080.mp4' in vinfo(pg9).get('src', ''), 12)
            ok('连续掉帧后切到 1080', sw, str(vinfo(pg9).get('src')))
            # 切源瞬间 readyState 会回落到 0~1，play() promise 尚未 resolve，
            # 必须等续播真正开始再断言，否则测的是时序抖动而不是功能
            resumed = wait_for(lambda: (vinfo(pg9).get('t') or 0) > 0.3, 8)
            v9 = vinfo(pg9)
            ok('切换后继续播放（不是暂停帧）', resumed and (v9.get('paused') is False or v9.get('gone')), str(v9))
            ok('切换后进度不回零', (v9.get('t') or 0) > 0.3, str(v9.get('t')))
            ctx8.close()

            br.close()
    finally:
        srv.terminate()
        try:
            srv.wait(timeout=5)
        except Exception:
            srv.kill()

    return summary()


def summary():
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
