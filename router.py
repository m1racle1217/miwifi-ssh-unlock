#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
router.py — 在已解锁的小米路由器上执行命令 / 投递脚本 / 上传下载（SSH 密码认证，非交互）。

  python router.py "uname -a"                         执行一条命令
  python router.py --script router/persist.sh         本地脚本上传到 /tmp 后执行（自动 CRLF→LF，执行完删除）
  python router.py --script router/ota_off.sh -- status   脚本参数写在 -- 之后（自动做 shell 转义）
  python router.py --script router/x.sh --with router/a.sh:/远程/a.sh   先传附属文件再执行脚本（--with 可重复）
  python router.py --put 本地文件 /tmp/远端路径        上传
  python router.py --get /tmp/远端路径 本地文件        下载
  python router.py --check                           只验证 SSH 登录

密码来源：--password > 环境变量 MIWIFI_ROOT_PW > 交互式输入。
其它选项：--ip（默认 192.168.31.1）--user（默认 root）--port（默认 22）--timeout 秒（默认 120）

SSH 后端：优先 paramiko（pip install paramiko），其次 ssh2-python，最后 系统 ssh + sshpass（仅执行）。
退出码：远端命令的退出码；254 鉴权失败；255 连接/传输失败。
"""
import argparse
import getpass
import os
import shlex
import socket
import sys
import time

if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')


class Backend:
    name = '?'

    def run(self, cmd, stdin_data=None, timeout=120):
        raise NotImplementedError

    def put(self, local, remote, timeout=120, text=False):
        raise NotImplementedError

    def get(self, remote, local, timeout=120):
        raise NotImplementedError


class ParamikoBackend(Backend):
    """paramiko，兼容老固件的 ssh-rsa 主机密钥（见 legacyssh.py）；上传下载走 exec 通道（固件无 sftp）。"""
    name = 'paramiko'

    def __init__(self, host, port, user, pw, timeout):
        import legacyssh
        self.t = legacyssh.connect(host, port, user, pw, 20)
        self.timeout = timeout

    def run(self, cmd, stdin_data=None, timeout=None):
        import legacyssh
        return legacyssh.run(self.t, cmd, stdin_data, timeout or self.timeout)

    def put(self, local, remote, timeout=None, text=False):
        import legacyssh
        # text=True（脚本）：把 CRLF 换成 LF；二进制文件原样上传
        return legacyssh.put(self.t, local, remote, timeout or self.timeout, text=text)

    def get(self, remote, local, timeout=None):
        import legacyssh
        return legacyssh.get(self.t, remote, local, timeout or self.timeout)

    def close(self):
        self.t.close()


class Ssh2Backend(Backend):
    name = 'ssh2-python'

    def __init__(self, host, port, user, pw, timeout):
        from ssh2.session import Session  # type: ignore
        self.sock = socket.create_connection((host, port), timeout=15)
        self.s = Session()
        self.s.handshake(self.sock)
        self.s.userauth_password(user, pw)
        self.timeout = timeout
        from ssh2.error_codes import LIBSSH2_ERROR_EAGAIN  # type: ignore
        self.EAGAIN = LIBSSH2_ERROR_EAGAIN

    def run(self, cmd, stdin_data=None, timeout=None):
        timeout = timeout or self.timeout
        ch = self.s.open_session()
        ch.execute(cmd)
        if stdin_data is not None:
            data = stdin_data if isinstance(stdin_data, bytes) else stdin_data.encode()
            off = 0
            while off < len(data):
                rc, n = ch.write(data[off:off + 32768])
                off += n
                if rc == self.EAGAIN and n == 0:
                    time.sleep(0.05)
            ch.send_eof()
        out = b''
        end = time.time() + timeout
        while True:
            n, data = ch.read()
            if n == 0 and not data:
                break
            if n == self.EAGAIN:
                if time.time() > end:
                    out += b'\n[router.py] read timeout\n'
                    break
                time.sleep(0.05)
                continue
            if n < 0:
                break
            out += data
        ch.close()
        try:
            ch.wait_closed()
        except Exception:
            pass
        return ch.get_exit_status(), out.decode('utf-8', 'replace')

    def put(self, local, remote, timeout=None, text=False):
        data = open(local, 'rb').read()
        if text:
            data = data.replace(b'\r\n', b'\n')
        st = os.stat(local)
        mode = 0o755
        ch = self.s.scp_send64(remote, mode, len(data), int(st.st_mtime), int(st.st_atime))
        off = 0
        while off < len(data):
            rc, n = ch.write(data[off:off + 32768])
            off += n
            if rc == self.EAGAIN and n == 0:
                time.sleep(0.05)
        ch.send_eof()
        ch.close()
        return True

    def get(self, remote, local, timeout=None):
        ch, fi = self.s.scp_recv2(remote)
        buf = b''
        while len(buf) < fi.size:
            n, data = ch.read()
            if n == self.EAGAIN:
                time.sleep(0.05)
                continue
            if n <= 0:
                break
            buf += data
        ch.close()
        with open(local, 'wb') as f:
            f.write(buf)
        return True

    def close(self):
        self.sock.close()


class SystemSshBackend(Backend):
    """没有 python 库时的兜底：系统 ssh + sshpass，只能执行命令。"""
    name = 'ssh+sshpass'

    def __init__(self, host, port, user, pw, timeout):
        import subprocess
        self.subprocess = subprocess
        self.args = ['sshpass', '-p', pw, 'ssh', '-p', str(port),
                     '-o', 'StrictHostKeyChecking=no', '-o', 'UserKnownHostsFile=/dev/null',
                     '-o', 'HostKeyAlgorithms=+ssh-rsa', '-o', 'PubkeyAcceptedAlgorithms=+ssh-rsa',
                     '-o', 'ConnectTimeout=15', '%s@%s' % (user, host)]
        self.timeout = timeout

    def run(self, cmd, stdin_data=None, timeout=None):
        r = self.subprocess.run(self.args + [cmd], input=stdin_data, capture_output=True,
                                timeout=timeout or self.timeout)
        return r.returncode, (r.stdout + r.stderr).decode('utf-8', 'replace')

    def close(self):
        pass


def connect(host, port, user, pw, timeout):
    errors = []
    for cls in (ParamikoBackend, Ssh2Backend):
        try:
            return cls(host, port, user, pw, timeout)
        except ImportError:
            continue
        except Exception as e:
            errors.append('%s: %s' % (cls.name, e))
            if 'Authentication' in type(e).__name__ or 'auth' in str(e).lower():
                break
    if os.name != 'nt' or shutil_which('sshpass'):
        try:
            return SystemSshBackend(host, port, user, pw, timeout)
        except Exception as e:
            errors.append('ssh+sshpass: %s' % e)
    msg = 'SSH 连接/鉴权失败：' + '; '.join(errors) if errors else '没有可用的 SSH 后端，请 pip install paramiko'
    print('[-] ' + msg, file=sys.stderr)
    sys.exit(254 if errors else 255)


def shutil_which(name):
    import shutil
    return shutil.which(name)


def main():
    # “--” 之后的内容全部作为脚本参数，不参与 argparse
    argv = sys.argv[1:]
    script_args = []
    if '--' in argv:
        i = argv.index('--')
        script_args = argv[i + 1:]
        argv = argv[:i]
    ap = argparse.ArgumentParser(description='小米路由器 SSH 执行助手')
    ap.add_argument('cmd', nargs='?', help='要执行的命令')
    ap.add_argument('--script', help='本地 sh 脚本，经 stdin 送到远端执行')
    ap.add_argument('--with', dest='with_files', action='append', default=[], metavar='LOCAL:REMOTE',
                    help='与 --script 搭配：先上传附属文件（可重复；自动 CRLF→LF），格式 本地路径:远程路径')
    ap.add_argument('--put', nargs=2, metavar=('LOCAL', 'REMOTE'))
    ap.add_argument('--get', nargs=2, metavar=('REMOTE', 'LOCAL'))
    ap.add_argument('--check', action='store_true')
    ap.add_argument('--ip', default=os.environ.get('MIWIFI_IP', '192.168.31.1'))
    ap.add_argument('--user', default='root')
    ap.add_argument('--port', type=int, default=22)
    ap.add_argument('--password', default=os.environ.get('MIWIFI_ROOT_PW'))
    ap.add_argument('--timeout', type=int, default=120)
    ap.add_argument('--quiet', action='store_true', help='不打印 [exit N] 提示')
    a = ap.parse_args(argv)

    pw = a.password
    if pw is None:
        try:
            pw = getpass.getpass('SSH %s@%s 密码: ' % (a.user, a.ip))
        except (EOFError, KeyboardInterrupt):
            print('\n[-] 没有拿到密码；请用 --password 或环境变量 MIWIFI_ROOT_PW', file=sys.stderr)
            return 1

    be = connect(a.ip, a.port, a.user, pw, a.timeout)
    rc = 0
    try:
        if a.check:
            rc, out = be.run('id -u && uname -a')
            print(out, end='')
            print('[+] SSH OK（后端 %s）' % be.name if rc == 0 else '[-] 命令失败')
            rc = 0 if rc == 0 else 1
        elif a.put:
            ok = be.put(a.put[0], a.put[1], a.timeout)
            print('[+] 上传完成 %s -> %s' % (a.put[0], a.put[1]) if ok else '[-] 上传失败')
            rc = 0 if ok else 255
        elif a.get:
            ok = be.get(a.get[0], a.get[1], a.timeout)
            print('[+] 下载完成 %s -> %s' % (a.get[0], a.get[1]) if ok else '[-] 下载失败')
            rc = 0 if ok else 255
        elif a.script:
            # 附属文件先传（文本模式，CRLF→LF）；任何一个失败就不执行脚本
            for pair in a.with_files:
                if ':' not in pair:
                    print('[-] --with 参数格式应为 本地路径:远程路径，收到 %s' % pair, file=sys.stderr)
                    rc = 2
                    break
                local, remote = pair.rsplit(':', 1)
                if not be.put(local, remote, a.timeout, text=True):
                    print('[-] 附属文件上传失败 %s' % pair, file=sys.stderr)
                    rc = 255
                    break
            if not rc:
                # 上传到 /tmp 再执行（而不是经 stdin 喂给 sh -s）：脚本里的 passwd/curl 等不会抢走 stdin
                remote = '/tmp/.miwifi_%s' % os.path.basename(a.script).replace('/', '_').replace(' ', '_')
                if not be.put(a.script, remote, a.timeout, text=True):
                    print('[-] 脚本上传失败', file=sys.stderr)
                    rc = 255
                else:
                    cmd = 'sh ' + shlex.quote(remote)
                    if script_args:
                        cmd += ' ' + ' '.join(shlex.quote(x) for x in script_args)
                    cmd += '; __rc=$?; rm -f %s; exit $__rc' % shlex.quote(remote)
                    rc, out = be.run(cmd, None, a.timeout)
                    sys.stdout.write(out)
                    if out and not out.endswith('\n'):
                        print()
        elif a.cmd:
            rc, out = be.run(a.cmd, None, a.timeout)
            sys.stdout.write(out)
            if out and not out.endswith('\n'):
                print()
        else:
            ap.print_help()
            rc = 1
    finally:
        be.close()
    if rc and not a.quiet:
        print('[exit %s]' % rc, file=sys.stderr)
    return rc


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
