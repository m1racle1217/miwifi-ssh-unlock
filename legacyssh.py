# -*- coding: utf-8 -*-
"""
legacyssh.py — 用 paramiko 连接老固件的小米路由器（dropbear 2017.75，只有 ssh-rsa 主机密钥）。

新版 paramiko（>= 3.x）默认不再接受 ssh-rsa(SHA-1) 主机密钥，会报
“Incompatible ssh peer (no acceptable host key)”。这里通过子类把它加回去。
路由器固件一般也没有 sftp-server，所以上传/下载用 cat 走 exec 通道，而不是 SFTP。
"""
import logging
import socket

logging.getLogger('paramiko').setLevel(logging.CRITICAL)

try:
    import paramiko
    from cryptography.hazmat.primitives import hashes
except ImportError:  # 未安装 paramiko：本模块不可用，调用方自行退化
    paramiko = None

if paramiko is not None:
    class LegacyRSAKey(paramiko.RSAKey):
        HASHES = dict(paramiko.RSAKey.HASHES, **{'ssh-rsa': hashes.SHA1})

    class LegacyTransport(paramiko.Transport):
        _preferred_keys = ('ssh-rsa',) + paramiko.Transport._preferred_keys
        _key_info = dict(paramiko.Transport._key_info, **{'ssh-rsa': LegacyRSAKey})


def connect(host, port, user, pw, timeout=15):
    """返回已认证的 paramiko Transport；鉴权失败抛 AuthenticationException。需要 paramiko。"""
    if paramiko is None:
        raise ImportError('paramiko')
    sock = socket.create_connection((host, port), timeout=timeout)
    t = LegacyTransport(sock)
    t.banner_timeout = timeout
    t.auth_timeout = timeout
    t.start_client(timeout=timeout)
    t.auth_password(user, pw)
    return t


def run(t, cmd, stdin_data=None, timeout=120):
    """执行命令，返回 (退出码, 合并了 stderr 的 stdout 文本)。"""
    ch = t.open_session(timeout=15)
    ch.settimeout(timeout)
    ch.set_combine_stderr(True)
    ch.exec_command(cmd)
    if stdin_data is not None:
        ch.sendall(stdin_data if isinstance(stdin_data, bytes) else stdin_data.encode())
    ch.shutdown_write()
    out = b''
    while True:
        try:
            data = ch.recv(65536)
        except Exception as e:  # socket.timeout
            out += ('\n[legacyssh] 读取超时(%ss): %s\n' % (timeout, e)).encode()
            break
        if not data:
            break
        out += data
    rc = ch.recv_exit_status()
    ch.close()
    return rc, out.decode('utf-8', 'replace')


def _quote(p):
    return "'" + p.replace("'", "'\\''") + "'"


def put(t, local, remote, timeout=120, mode=0o755, text=False):
    """上传：本地文件 → 远端（经 exec 通道 cat），并用 wc -c 校验大小。text=True 时把 CRLF 换成 LF。"""
    data = open(local, 'rb').read()
    if text:
        data = data.replace(b'\r\n', b'\n')
    rc, out = run(t, 'cat > %s && chmod %o %s' % (_quote(remote), mode, _quote(remote)), data, timeout)
    if rc != 0:
        return False
    rc, out = run(t, 'wc -c < %s' % _quote(remote), None, timeout)
    return rc == 0 and out.strip() == str(len(data))


def get(t, remote, local, timeout=120):
    """下载：远端 → 本地文件（经 exec 通道 cat）。"""
    ch = t.open_session(timeout=15)
    ch.settimeout(timeout)
    ch.exec_command('cat ' + _quote(remote))
    buf = b''
    while True:
        data = ch.recv(65536)
        if not data:
            break
        buf += data
    rc = ch.recv_exit_status()
    ch.close()
    if rc != 0:
        return False
    with open(local, 'wb') as f:
        f.write(buf)
    return True
