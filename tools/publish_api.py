#!/usr/bin/env python3
"""ARTNH 发布器 —— 通过 GitHub Git Data API 推送提交，二进制安全。

设计目标（2026-12-08 重构）：
  1. 一切文件按 base64 上传，文本与二进制同一路径，不再有"文本模式读图"的损坏。
  2. 支持新增 / 修改 / 删除 / 重命名。
  3. 推送成功后把远端 commit 对象在本地精确重建，使本地与远端历史始终同源，
     不会出现"下次 git push 被拒"的分叉。
  4. 全程可重试；只在确实失败时以非 0 退出。

用法（项目根目录）：
    python tools/publish_api.py                 # 用当前 HEAD 的提交信息
    python tools/publish_api.py "自定义提交信息"
    python tools/publish_api.py --dry-run       # 只打印将要上传什么

环境变量：
    GH_TOKEN   GitHub 令牌；缺省时尝试 `gh auth token`
"""
import base64
import calendar
import json
import os
import subprocess
import sys
import time
import urllib.request
from datetime import datetime

REPO = os.environ.get('ARTNH_REPO', 'ArtNh/artnh.cn')
BRANCH = os.environ.get('ARTNH_BRANCH', 'main')
API = f'https://api.github.com/repos/{REPO}'
C_OK, C_WARN, C_DIM, C_RST = '\033[32m', '\033[33m', '\033[2m', '\033[0m'


def say(msg=''):
    print(msg, flush=True)


def ok(msg):
    say(f'{C_OK}✔{C_RST} {msg}')


def warn(msg):
    say(f'{C_WARN}!{C_RST} {msg}')


def die(msg, code=1):
    say(f'\033[31m✘{C_RST} {msg}')
    sys.exit(code)


def git(args, input_bytes=None):
    return subprocess.run(['git'] + args, input=input_bytes, capture_output=True)


def get_token():
    token = os.environ.get('GH_TOKEN', '').strip()
    if token:
        return token
    try:
        out = subprocess.run(['gh', 'auth', 'token'], capture_output=True, text=True, timeout=20)
        token = out.stdout.strip()
        if token:
            return token
    except Exception:
        pass
    die('缺少 GH_TOKEN，且无法从 gh CLI 取到令牌')


def api(method, path, data=None, token=None, raw=False, tries=4):
    last = None
    for attempt in range(tries):
        try:
            body = json.dumps(data).encode('utf-8') if data is not None else None
            req = urllib.request.Request(API + path, data=body, method=method)
            req.add_header('Authorization', f'Bearer {token}')
            req.add_header('Accept', 'application/vnd.github+json')
            req.add_header('X-GitHub-Api-Version', '2022-11-28')
            if body is not None:
                req.add_header('Content-Type', 'application/json')
            with urllib.request.urlopen(req, timeout=90) as r:
                payload = r.read()
                return payload if raw else json.loads(payload.decode('utf-8'))
        except Exception as e:  # 网络抖动：退避重试
            last = e
            if attempt < tries - 1:
                warn(f'请求失败（{type(e).__name__}），{2 * (attempt + 1)}s 后重试')
                time.sleep(2 * (attempt + 1))
    die(f'{method} {path} 失败：{last}')


def parse_name_status(base, head):
    """返回 [(status, path)]，status 取 A/M/D/R 首字母；R/C 取新路径。"""
    r = git(['-c', 'core.quotepath=false', 'diff', '--name-status', '-z', base, head])
    raw = r.stdout
    if not raw:
        return []
    parts = [p.decode('utf-8', 'surrogateescape') for p in raw.split(b'\0')]
    parts = [p for p in parts if p != '']
    out, i = [], 0
    while i < len(parts):
        st = parts[i]
        i += 1
        if st[:1] in ('R', 'C'):
            if i + 1 >= len(parts):
                break
            old, new = parts[i], parts[i + 1]
            i += 2
            out.append((st[:1], new, old))
        else:
            if i >= len(parts):
                break
            out.append((st[:1], parts[i], None))
            i += 1
    return out


def rebuild_local_commit(cobj, tree_sha, parents, token):
    """按远端返回的字段在本地重建 commit 对象，命中则移动本地分支。"""
    a, c = cobj['author'], cobj['committer']
    e_a = calendar.timegm(datetime.strptime(a['date'], '%Y-%m-%dT%H:%M:%SZ').timetuple())
    e_c = calendar.timegm(datetime.strptime(c['date'], '%Y-%m-%dT%H:%M:%SZ').timetuple())
    target = cobj['sha']
    for tz in ('+0000', '+0800'):
        for trail in ('\n', ''):
            lines = [f'tree {tree_sha}'] + [f'parent {p}' for p in parents]
            lines.append(f"author {a['name']} <{a['email']}> {e_a} {tz}")
            lines.append(f"committer {c['name']} <{c['email']}> {e_c} {tz}")
            payload = ('\n'.join(lines) + '\n\n' + cobj['message'] + trail).encode('utf-8')
            r = git(['hash-object', '-w', '-t', 'commit', '--stdin'], payload)
            if r.stdout.decode().strip() == target:
                git(['update-ref', f'refs/heads/{BRANCH}', target])
                return True
    return False


def main():
    dry = '--dry-run' in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith('--')]

    token = get_token()
    local_head = git(['rev-parse', 'HEAD']).stdout.decode().strip()
    if not local_head:
        die('拿不到本地 HEAD')

    ref = api('GET', f'/git/ref/heads/{BRANCH}', token=token)
    remote_head = ref['object']['sha']
    say(f'{C_DIM}本地 {local_head[:8]} ／ 远端 {remote_head[:8]}{C_RST}')

    if local_head == remote_head:
        ok('远端已是最新，无需推送')
        return

    # 远端 commit 必须在本地存在，否则无法做文件级差异
    if git(['cat-file', '-e', remote_head]).returncode != 0:
        die(f'本地缺少远端提交 {remote_head[:8]}，历史已分叉，请先对齐')

    changes = parse_name_status(remote_head, local_head)
    if not changes:
        warn('两边内容一致（仅提交信息不同），不产生新提交')
        return

    say(f'  {C_DIM}变更 {len(changes)} 个文件{C_RST}')

    message = args[0] if args else git(['log', '-1', '--pretty=%B']).stdout.decode().strip()
    base_tree = api('GET', f'/git/commits/{remote_head}', token=token)['tree']['sha']

    entries = []
    for st, path, old in changes:
        if st == 'D':
            entries.append({'path': path, 'mode': '100644', 'type': 'blob', 'sha': None})
            say(f'    {C_DIM}删除{C_RST} {path}')
            continue
        full = os.path.join(os.getcwd(), path)
        if not os.path.exists(full):
            die(f'文件不存在：{path}')
        raw = open(full, 'rb').read()
        if dry:
            say(f'    {C_DIM}将上传{C_RST} {path} ({len(raw)}B)')
            continue
        b64 = base64.b64encode(raw).decode('ascii')
        blob = api('POST', '/git/blobs', {'content': b64, 'encoding': 'base64'}, token=token)
        entries.append({'path': path, 'mode': '100644', 'type': 'blob', 'sha': blob['sha']})
        say(f'    {C_DIM}上传{C_RST} {path} ({len(raw)}B) → {blob["sha"][:8]}')

    if dry:
        ok('预演结束，未提交')
        return

    tree = api('POST', '/git/trees', {'base_tree': base_tree, 'tree': entries}, token=token)
    commit = api('POST', '/git/commits', {
        'message': message, 'tree': tree['sha'], 'parents': [remote_head],
    }, token=token)
    patched = api('PATCH', f'/git/refs/heads/{BRANCH}', {'sha': commit['sha'], 'force': False}, token=token)
    if patched['object']['sha'] != commit['sha']:
        die('引用更新失败')
    ok(f'推送成功 → {commit["sha"][:8]}')

    info = api('GET', f'/git/commits/{commit["sha"]}', token=token)
    if rebuild_local_commit(info, tree['sha'], [remote_head], token):
        ok('本地历史已与远端对齐')
    else:
        warn('本地未能精确重建该提交，下次发布前请先对齐历史')


if __name__ == '__main__':
    main()
