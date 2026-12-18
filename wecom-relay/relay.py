#!/usr/bin/env python3
"""企业微信自建应用 <-> Muse 中转服务（仅标准库 + 系统 openssl 做 AES）。

跑在 Raiden 自己的 ECS 上（nginx 反代 HTTPS），职责只有三件：
1. 接企业微信回调（验签 + 解密），把消息存进 inbox.jsonl（按 MsgId 去重）。
2. 给 Muse 留一个带口令的取信接口：GET /api/inbox?since=<unix_ts>
3. 给 Muse 留一个带口令的发信接口：POST /api/send {"touser": "...", "content": "..."}
   内部走企业微信 gettoken + message/send，access_token 缓存在内存。

所有密钥只从环境变量读，不落代码、不进日志。
需要的环境变量见同目录 .env.example。
"""
import base64
import hashlib
import hmac
import json
import os
import struct
import subprocess
import threading
import time
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CORP_ID = os.environ.get("WECOM_CORP_ID", "")
SECRET = os.environ.get("WECOM_SECRET", "")
AGENT_ID = int(os.environ.get("WECOM_AGENT_ID", "0") or 0)
TOKEN = os.environ.get("WECOM_TOKEN", "")
AES_KEY_B64 = os.environ.get("WECOM_ENCODING_AES_KEY", "")
API_TOKEN = os.environ.get("RELAY_API_TOKEN", "")
INBOX = os.environ.get("RELAY_INBOX", os.path.join(os.path.dirname(__file__), "inbox.jsonl"))
PORT = int(os.environ.get("RELAY_PORT", "8765"))

_lock = threading.Lock()
_token_cache = {"value": "", "expires": 0.0}


# ---------- 企业微信加解密 ----------
def _aes_key() -> bytes:
    key = base64.b64decode(AES_KEY_B64 + "=")
    if len(key) != 32:
        raise ValueError("EncodingAESKey 解码后不是 32 字节")
    return key


def _openssl_aes(data: bytes, decrypt: bool) -> bytes:
    key = _aes_key()
    cmd = ["openssl", "enc", "-aes-256-cbc", "-d" if decrypt else "-e",
           "-K", key.hex(), "-iv", key[:16].hex(), "-nopad"]
    p = subprocess.run(cmd, input=data, capture_output=True, timeout=10)
    if p.returncode != 0:
        raise ValueError("openssl AES 失败")
    return p.stdout


def decrypt_msg(encrypt_b64: str) -> str:
    plain = _openssl_aes(base64.b64decode(encrypt_b64), decrypt=True)
    pad = plain[-1]
    if not 1 <= pad <= 32:
        raise ValueError("PKCS7 填充异常")
    plain = plain[:-pad]
    msg_len = struct.unpack(">I", plain[16:20])[0]
    msg = plain[20:20 + msg_len]
    receive_id = plain[20 + msg_len:].decode()
    if CORP_ID and receive_id != CORP_ID:
        raise ValueError("CorpID 不匹配")
    return msg.decode()


def encrypt_msg(msg: str) -> str:
    """仅供自测/被动回复时用。"""
    body = os.urandom(16) + struct.pack(">I", len(msg.encode())) + msg.encode() + CORP_ID.encode()
    pad = 32 - (len(body) % 32)
    body += bytes([pad]) * pad
    return base64.b64encode(_openssl_aes(body, decrypt=False)).decode()


def signature(timestamp: str, nonce: str, encrypt: str) -> str:
    parts = sorted([TOKEN, timestamp, nonce, encrypt])
    return hashlib.sha1("".join(parts).encode()).hexdigest()


def check_signature(params: dict, encrypt: str) -> bool:
    expected = signature(params.get("timestamp", [""])[0],
                         params.get("nonce", [""])[0], encrypt)
    return hmac.compare_digest(expected, params.get("msg_signature", [""])[0])


# ---------- 企业微信发信 ----------
def access_token() -> str:
    now = time.time()
    if _token_cache["value"] and now < _token_cache["expires"] - 300:
        return _token_cache["value"]
    qs = urllib.parse.urlencode({"corpid": CORP_ID, "corpsecret": SECRET})
    with urllib.request.urlopen(f"https://qyapi.weixin.qq.com/cgi-bin/gettoken?{qs}", timeout=10) as r:
        data = json.load(r)
    if data.get("errcode") != 0:
        raise RuntimeError(f"gettoken 失败 errcode={data.get('errcode')}")
    _token_cache["value"] = data["access_token"]
    _token_cache["expires"] = now + int(data.get("expires_in", 7200))
    return _token_cache["value"]


def send_text(touser: str, content: str) -> dict:
    body = json.dumps({"touser": touser, "msgtype": "text", "agentid": AGENT_ID,
                       "text": {"content": content}}, ensure_ascii=False).encode()
    req = urllib.request.Request(
        f"https://qyapi.weixin.qq.com/cgi-bin/message/send?access_token={access_token()}",
        data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)


# ---------- 收信箱 ----------
def store_message(xml_text: str) -> dict:
    root = ET.fromstring(xml_text)
    get = lambda tag: (root.findtext(tag) or "").strip()
    msg = {
        "received_at": int(time.time()),
        "from_user": get("FromUserName"),
        "msg_type": get("MsgType"),
        "content": get("Content"),
        "msg_id": get("MsgId"),
        "event": get("Event"),
        "create_time": get("CreateTime"),
    }
    with _lock:
        seen = set()
        if os.path.exists(INBOX):
            with open(INBOX, encoding="utf-8") as f:
                for line in f:
                    try:
                        seen.add(json.loads(line).get("msg_id"))
                    except json.JSONDecodeError:
                        pass
        if msg["msg_id"] and msg["msg_id"] in seen:
            return {"duplicate": True, **msg}
        with open(INBOX, "a", encoding="utf-8") as f:
            f.write(json.dumps(msg, ensure_ascii=False) + "\n")
    return msg


def read_inbox(since: int) -> list:
    out = []
    if os.path.exists(INBOX):
        with open(INBOX, encoding="utf-8") as f:
            for line in f:
                try:
                    m = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if m.get("received_at", 0) > since:
                    out.append(m)
    return out


# ---------- HTTP ----------
class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # 不记 query，避免口令进日志
        print(f"{self.command} {urllib.parse.urlparse(self.path).path} {args[1] if len(args) > 1 else ''}")

    def _send(self, code: int, body: str, ctype="text/plain; charset=utf-8"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _authed(self) -> bool:
        return bool(API_TOKEN) and hmac.compare_digest(
            self.headers.get("Authorization", ""), f"Bearer {API_TOKEN}")

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        params = urllib.parse.parse_qs(u.query)
        if u.path == "/healthz":
            return self._send(200, "ok")
        if u.path == "/wecom/callback":  # 企业微信保存回调配置时的 URL 验证
            echostr = params.get("echostr", [""])[0]
            if not check_signature(params, echostr):
                return self._send(403, "bad signature")
            try:
                return self._send(200, decrypt_msg(echostr))
            except Exception:
                return self._send(400, "decrypt failed")
        if u.path == "/api/inbox":
            if not self._authed():
                return self._send(401, "unauthorized")
            since = int(params.get("since", ["0"])[0] or 0)
            return self._send(200, json.dumps({"messages": read_inbox(since)},
                                              ensure_ascii=False), "application/json")
        return self._send(404, "not found")

    def do_POST(self):
        u = urllib.parse.urlparse(self.path)
        params = urllib.parse.parse_qs(u.query)
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        if u.path == "/wecom/callback":
            try:
                encrypt = ET.fromstring(raw).findtext("Encrypt") or ""
            except ET.ParseError:
                return self._send(400, "bad xml")
            if not check_signature(params, encrypt):
                return self._send(403, "bad signature")
            try:
                store_message(decrypt_msg(encrypt))
            except Exception:
                return self._send(400, "decrypt failed")
            return self._send(200, "success")  # 回复走 /api/send 异步发，不用被动回复
        if u.path == "/api/send":
            if not self._authed():
                return self._send(401, "unauthorized")
            try:
                payload = json.loads(raw or b"{}")
                result = send_text(payload["touser"], payload["content"])
            except Exception as e:
                return self._send(502, json.dumps({"error": str(e)}), "application/json")
            return self._send(200, json.dumps(result), "application/json")
        return self._send(404, "not found")


if __name__ == "__main__":
    missing = [n for n, v in [("WECOM_CORP_ID", CORP_ID), ("WECOM_SECRET", SECRET),
                              ("WECOM_TOKEN", TOKEN), ("WECOM_ENCODING_AES_KEY", AES_KEY_B64),
                              ("RELAY_API_TOKEN", API_TOKEN)] if not v]
    if missing or not AGENT_ID:
        raise SystemExit(f"缺少环境变量: {', '.join(missing + ([] if AGENT_ID else ['WECOM_AGENT_ID']))}")
    print(f"relay listening on 127.0.0.1:{PORT}")
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
