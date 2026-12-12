#!/usr/bin/env python3
"""HTTPS mock of an OpenAI-compatible streaming chat endpoint that breaks
connections on a schedule - for the malloc-diagnostics runs (FEAT-261030-03).

The crash these runs look for is in BoringSSL's teardown of a TLS flow that
failed (nw_endpoint_flow_failed_with_error -> boringssl_session_destroy ->
SSL_free). So the mock speaks real TLS (a throwaway CA, see --ca-dir), keeps
HTTP/1.1 connections alive the way a relay does, and fails them in the ways
the field logs show:

  ok          a normal SSE reply; the connection stays open for reuse
  idle_close  a normal reply, then the server closes the idle connection
              after --idle-close seconds (the next reuse finds it dead: the
              stale-pool url-1005 of the field logs)
  reset_head  TCP RST before the response head          (-1005 before head)
  reset_mid   head and two chunks, then TCP RST          (-1005 mid-stream)
  close_mid   head and a chunk, then a clean TLS close without the last
              chunk                                     (truncated stream)
  stall_reset nothing for --stall seconds, then RST      (a slow failure)
  tls_abort   (per connection) RST in the middle of the TLS handshake

--schedule is a comma list cycled per request (tls_abort per new
connection). Every request and what was done to it is printed as one line.

Run: mock_tls_llm.py --port 18443 --ca-dir /tmp/x [--schedule ok,reset_mid,...]
It prints the CA path; add it to the Simulator with
`xcrun simctl keychain <udid> add-root-cert <ca.pem>`. Any API key is accepted.
"""
import argparse, itertools, json, os, socket, ssl, struct, subprocess, sys, threading, time

LOCK = threading.Lock()
COUNTS = {}


def log(msg):
    with LOCK:
        print(time.strftime("%H:%M:%S ") + msg, flush=True)


def tally(kind):
    with LOCK:
        COUNTS[kind] = COUNTS.get(kind, 0) + 1


def make_certs(ca_dir):
    """A CA and a localhost / 127.0.0.1 server certificate signed by it."""
    os.makedirs(ca_dir, exist_ok=True)
    ca_key, ca_pem = os.path.join(ca_dir, "ca.key"), os.path.join(ca_dir, "ca.pem")
    key, csr, crt = (os.path.join(ca_dir, n) for n in ("server.key", "server.csr", "server.pem"))
    ext = os.path.join(ca_dir, "server.ext")
    if os.path.exists(crt) and os.path.exists(ca_pem):
        return ca_pem, crt, key

    def run(*args):
        subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-keyout", ca_key, "-out", ca_pem,
        "-subj", "/CN=Minis malloc-diag test CA", "-addext", "basicConstraints=critical,CA:TRUE",
        "-addext", "keyUsage=critical,keyCertSign,cRLSign")
    run("openssl", "req", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", csr, "-subj", "/CN=localhost")
    with open(ext, "w") as f:
        f.write("basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\n"
                "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n")
    run("openssl", "x509", "-req", "-in", csr, "-CA", ca_pem, "-CAkey", ca_key, "-CAcreateserial", "-out", crt,
        "-days", "30", "-extfile", ext)
    return ca_pem, crt, key


def rst(sock):
    """Close with a TCP RST instead of a FIN."""
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    try:
        sock.close()
    except OSError:
        pass


def chunk(data):
    return b"%x\r\n%s\r\n" % (len(data), data)


def sse(obj):
    return chunk(b"data: " + json.dumps(obj).encode() + b"\n\n")


def delta(text, finish=None):
    return {"id": "chatcmpl-mock", "object": "chat.completion.chunk", "created": int(time.time()), "model": "mock",
            "choices": [{"index": 0, "delta": {"content": text} if text else {}, "finish_reason": finish}]}


HEAD = (b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n"
        b"Transfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n")


def read_request(tls):
    """(method, path, body) or None when the client closed."""
    buf = b""
    while b"\r\n\r\n" not in buf:
        data = tls.recv(65536)
        if not data:
            return None
        buf += data
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    method, path, _ = lines[0].split(" ", 2)
    length = 0
    for line in lines[1:]:
        k, _, v = line.partition(":")
        if k.strip().lower() == "content-length":
            length = int(v.strip())
    while len(rest) < length:
        data = tls.recv(65536)
        if not data:
            break
        rest += data
    return method, path, rest[:length]


class Server:
    def __init__(self, args, ctx):
        self.args = args
        self.ctx = ctx
        self.schedule = itertools.cycle([s.strip() for s in args.schedule.split(",") if s.strip()])
        self.req_no = 0
        self.conn_no = 0

    def next_mode(self):
        with LOCK:
            self.req_no += 1
            return self.req_no, next(self.schedule)

    def serve(self):
        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind(("127.0.0.1", self.args.port))
        ls.listen(64)
        log(f"listening on https://127.0.0.1:{self.args.port} schedule={self.args.schedule}")
        while True:
            raw, _ = ls.accept()
            threading.Thread(target=self.connection, args=(raw,), daemon=True).start()

    def connection(self, raw):
        with LOCK:
            self.conn_no += 1
            conn = self.conn_no
        if "tls_abort" in self.args.schedule and conn % self.args.tls_abort_every == 0:
            raw.recv(512)            # part of the ClientHello
            rst(raw)
            tally("tls_abort")
            log(f"conn={conn} tls_abort")
            return
        try:
            tls = self.ctx.wrap_socket(raw, server_side=True)
        except (ssl.SSLError, OSError) as e:
            log(f"conn={conn} handshake failed: {e}")
            rst(raw)
            return
        tls.settimeout(None)
        served = 0
        while True:
            try:
                req = read_request(tls)
            except (ssl.SSLError, OSError):
                req = None
            if req is None:
                log(f"conn={conn} closed by client after {served} request(s)")
                try:
                    tls.close()
                except OSError:
                    pass
                return
            method, path, body = req
            if method == "GET" and path.rstrip("/").endswith("/models"):
                payload = json.dumps({"object": "list", "data": [{"id": self.args.model, "object": "model"}]}).encode()
                tls.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s"
                            % (len(payload), payload))
                continue
            no, mode = self.next_mode()
            served += 1
            mode = "ok" if mode == "tls_abort" else mode
            tally(mode)
            log(f"conn={conn} req={no} {method} {path} reuse={served > 1} mode={mode}")
            if not self.respond(tls, raw, mode):
                return

    def respond(self, tls, raw, mode):
        """False when the connection is gone afterwards."""
        try:
            if mode == "reset_head":
                rst(raw)
                return False
            if mode == "stall_reset":
                time.sleep(self.args.stall)
                rst(raw)
                return False
            tls.sendall(HEAD)
            words = ["Mock", " reply", " for", " the", " malloc", " diagnostics", " run."]
            sent = 0
            for w in words:
                tls.sendall(sse(delta(w)))
                sent += 1
                time.sleep(0.05)
                if mode == "reset_mid" and sent == 2:
                    rst(raw)
                    return False
                if mode == "close_mid" and sent == 1:
                    tls.close()       # close_notify, no terminal chunk
                    return False
            tls.sendall(sse(delta("", "stop")))
            tls.sendall(chunk(b"data: [DONE]\n\n") + b"0\r\n\r\n")
            if mode == "idle_close":
                time.sleep(self.args.idle_close)
                tls.close()
                return False
            return True
        except (ssl.SSLError, OSError) as e:
            log(f"send failed: {e}")
            return False


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--port", type=int, default=18443)
    p.add_argument("--ca-dir", required=True)
    p.add_argument("--model", default="mock-malloc-diag")
    p.add_argument("--schedule", default="ok,idle_close,ok,reset_mid,ok,reset_head,ok,close_mid,ok,stall_reset,tls_abort")
    p.add_argument("--idle-close", type=float, default=2.0)
    p.add_argument("--stall", type=float, default=3.0)
    p.add_argument("--tls-abort-every", type=int, default=5, help="with tls_abort in the schedule: every Nth connection")
    args = p.parse_args()
    ca, crt, key = make_certs(args.ca_dir)
    print(f"CA: {ca}", flush=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(crt, key)
    ctx.set_alpn_protocols(["http/1.1"])
    server = Server(args, ctx)
    try:
        server.serve()
    except KeyboardInterrupt:
        pass
    finally:
        log("counts " + json.dumps(COUNTS, sort_keys=True))


if __name__ == "__main__":
    main()
