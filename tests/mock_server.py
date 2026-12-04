#!/usr/bin/env python3
"""LuciferNexus WebUI 离线预览后端（仅供回归测试，不打包进模块）

模拟 ctl.sh 的关键子命令，用来在真实浏览器里跑交互回归：
  status / feat-list / batteryunlock status / feat on|off batteryunlock
"""
import os
import sys
from flask import Flask, request, send_from_directory

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'webroot')
app = Flask(__name__, static_folder=None)

DEFAULT = {
    'xiaomi': 1,      # 1=米系 0=非米系
    'baa': 0,         # 解容开关
    'supported': 1,   # 本机是否有 BAA 服务
    'override': 0,    # 覆盖文件是否就位
    'pids': 0,        # BAA 进程数
}
STATE = dict(DEFAULT)


def status_out():
    return "\n".join([
        "PID:12345", "UP:3600", "EBPF:1:1",
        "SOC:SM8750", "SOC_ID:sm8750", "SOC_NAME:骁龙 8 Elite",
        "SOC_CLUSTERS:2+6",
        "DEEP_SUPPORT:1", f"IS_XIAOMI:{STATE['xiaomi']}",
        "BRAND:Redmi", "MODEL:24117RK2CC", "MARKET:REDMI K90",
        "HYPEROS:OS4.0.6.0",
        f"BAA_SUPPORT:{STATE['supported']}",
        "ABI:arm64-v8a", "PRESENT:0-7", "CONF:applist.conf",
        "MODULE_VERSION:5.9.0", "MODULE_CODE:5900",
        "CPU:0:1200000:4320000", "CPU:1:1200000:4320000",
        "CPU:2:900000:3400000", "CPU:3:900000:3400000",
        "CPU:4:600000:2600000", "CPU:5:600000:2600000",
    ])


def feat_list():
    items = {
        'nexus-core': 'enabled', 'scene': 'enabled', 'mvt': 'enabled',
        'nexus-cache': 'enabled', 'dex2oat': 'enabled', 'vulkan': 'enabled',
        'gamefreq': 'disabled', 'gamefps': 'enabled',
        'batteryunlock': 'enabled' if STATE['baa'] else 'disabled',
        'cloudcontrol': 'disabled',
    }
    return "\n".join(f"{k}={v}" for k, v in items.items())


def batteryunlock_status():
    active = 1 if (STATE['baa'] and STATE['override'] and STATE['pids'] == 0) else 0
    return "\n".join([
        f"XIAOMI:{STATE['xiaomi']}",
        f"SUPPORTED:{STATE['supported']}",
        f"ENABLED:{STATE['baa']}",
        f"OVERRIDE:{STATE['override']}",
        f"ACTIVE:{active}",
        "BIN:/vendor/bin/hw/vendor.xiaomi.hardware.batteryantiaging-service" if STATE['supported'] else "BIN:无",
        "RC:/vendor/etc/init/vendor.xiaomi.hardware.batteryantiaging-service.rc" if STATE['supported'] else "RC:无",
        f"PIDS:{'1234' if STATE['pids'] else '无'}",
        "DATA:1",
        "BACKUP:1" if STATE['baa'] else "0",
        "DANGER:1",
    ])


@app.post('/api/exec')
def api_exec():
    cmd = (request.get_json(force=True, silent=True) or {}).get('cmd', '')
    if 'selftest' in cmd:
        out = "BRIDGE:ok\nPATHS:ok\nROOT:ok"
    elif 'batteryunlock status' in cmd:
        out = batteryunlock_status()
    elif 'batteryunlock off' in cmd:
        STATE['baa'] = 0
        STATE['override'] = 0
        out = 'OK:off'
    elif 'batteryunlock backup' in cmd:
        out = 'OK:backup'
    elif 'feat-list' in cmd:
        out = feat_list()
    elif 'feat on batteryunlock' in cmd:
        if not STATE['supported']:
            out = 'ERR:NO_BAA'
        else:
            STATE['baa'] = 1
            STATE['override'] = 1
            STATE['pids'] = 0
            out = 'OK:电池解容已启用'
    elif 'feat off batteryunlock' in cmd:
        STATE['baa'] = 0
        STATE['override'] = 0
        out = 'OK:电池解容已关闭'
    elif cmd.strip().endswith(' status'):
        out = status_out()
    elif 'paths' in cmd:
        out = "DATA:/data/adb/LuciferNexus"
    elif 'logs' in cmd:
        out = "[12:00:00] [OK] mock log line"
    else:
        out = "OK"
    return out, 200, {'Content-Type': 'text/plain; charset=utf-8'}


@app.get('/api/reset')
def reset():
    STATE.update(DEFAULT)
    return {'ok': True, **STATE}


@app.get('/api/xiaomi/<int:v>')
def set_xiaomi(v):
    STATE['xiaomi'] = v
    return {'ok': True, 'xiaomi': v}


@app.get('/api/baa/<int:v>')
def set_baa(v):
    """v=1 有 BAA 服务；v=0 模拟没有 BAA 的机型"""
    STATE['supported'] = v
    return {'ok': True, 'supported': v}


@app.get('/')
def index():
    return send_from_directory(ROOT, 'index.html')


@app.get('/<path:fn>')
def static_file(fn):
    return send_from_directory(ROOT, fn)


if __name__ == '__main__':
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8765
    app.run(host='127.0.0.1', port=port, debug=False)
