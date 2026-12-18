#!/usr/bin/env python3
"""本地自测：加解密往返 + 签名 + 回调全链路（假企业微信请求）。不连外网。"""
import base64
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

# 生成一把假的 43 位 EncodingAESKey
fake_key = base64.b64encode(os.urandom(32)).decode().rstrip("=")
assert len(fake_key) == 43
env = dict(os.environ,
           WECOM_CORP_ID="wwTESTCORP1234567", WECOM_SECRET="dummy",
           WECOM_AGENT_ID="1000002", WECOM_TOKEN="testtoken123",
           WECOM_ENCODING_AES_KEY=fake_key, RELAY_API_TOKEN="relay-test-token",
           RELAY_INBOX=os.path.join(tempfile.mkdtemp(), "inbox.jsonl"),
           RELAY_PORT="18765")
os.environ.update(env)
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import relay  # noqa: E402

# 1) 加解密往返
xml = ("<xml><ToUserName>wwTESTCORP1234567</ToUserName><FromUserName>raiden</FromUserName>"
       "<CreateTime>1797489000</CreateTime><MsgType>text</MsgType>"
       "<Content>将军，在吗</Content><MsgId>1234567890</MsgId><AgentID>1000002</AgentID></xml>")
enc = relay.encrypt_msg(xml)
assert relay.decrypt_msg(enc) == xml, "加解密往返失败"
print("✓ AES 加解密往返")

# 2) 起服务，模拟企业微信 GET 验证 + POST 推送
proc = subprocess.Popen([sys.executable, os.path.join(os.path.dirname(__file__), "relay.py")], env=env)
try:
    for _ in range(50):
        try:
            urllib.request.urlopen("http://127.0.0.1:18765/healthz", timeout=1)
            break
        except Exception:
            time.sleep(0.1)
    ts, nonce = "1797489000", "abc123"
    echo = relay.encrypt_msg("hello-echostr")
    sig = relay.signature(ts, nonce, echo)
    url = f"http://127.0.0.1:18765/wecom/callback?msg_signature={sig}&timestamp={ts}&nonce={nonce}&echostr={urllib.parse.quote(echo)}"
    assert urllib.request.urlopen(url).read().decode() == "hello-echostr"
    print("✓ 回调 URL 验证（echostr 解密回显）")

    sig = relay.signature(ts, nonce, enc)
    body = f"<xml><ToUserName>wwTESTCORP1234567</ToUserName><Encrypt>{enc}</Encrypt><AgentID>1000002</AgentID></xml>".encode()
    req = urllib.request.Request(
        f"http://127.0.0.1:18765/wecom/callback?msg_signature={sig}&timestamp={ts}&nonce={nonce}",
        data=body, headers={"Content-Type": "text/xml"})
    assert urllib.request.urlopen(req).read().decode() == "success"
    # 重发同一条（企业微信重试）应去重
    urllib.request.urlopen(req)
    print("✓ 消息回调接收 + 重试去重")

    req = urllib.request.Request("http://127.0.0.1:18765/api/inbox?since=0",
                                 headers={"Authorization": "Bearer relay-test-token"})
    msgs = json.load(urllib.request.urlopen(req))["messages"]
    assert len(msgs) == 1 and msgs[0]["content"] == "将军，在吗" and msgs[0]["from_user"] == "raiden"
    print("✓ Muse 取信接口（带口令）")

    try:
        urllib.request.urlopen("http://127.0.0.1:18765/api/inbox?since=0")
        raise AssertionError("无口令居然能取信")
    except urllib.error.HTTPError as e:
        assert e.code == 401
    print("✓ 无口令拒绝访问")
finally:
    proc.terminate()
print("全部通过")
