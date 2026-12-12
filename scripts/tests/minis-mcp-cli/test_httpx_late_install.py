#!/usr/bin/env python3
"""[FIX-261027-11] httpx missing at start-up, installed later.

Run: python3 test_httpx_late_install.py   (stdlib unittest only)

A python3 installed with plain `apk add python3` has no pip, so the sh
wrapper could not install httpx and every HTTP MCP server failed with
"httpx unavailable". Worse, the long-lived daemon imported transport.http
once, so even after httpx was installed it kept failing until
`minis-mcp-cli shutdown`. These tests pin:

  * the transport (as the daemon holds it) picks httpx up on the next
    request once it appears on disk - no restart;
  * while it is missing, the error names the fix (`apk add py3-httpx`) and
    keeps the greppable "httpx unavailable" prefix and CONNECTION_ERROR code;
  * the sh wrapper installs with pip when there is one (as before), falls
    back to `apk add py3-httpx` when there is none or pip fails, and skips
    both when httpx is already importable;
  * on a fresh data directory, where /var/minis/mcp-servers (the log's
    directory) is not there yet, the install still runs, nothing says
    "can't create", and the wrapper does not create the directory (#380).

The package under test defaults to the iOS copy (MinisMac ships the same
default mount); set MINIS_MCP_CLI_DIR to test another copy. The real httpx
is hidden and replaced by a stub package, so nothing touches the network.
"""

import importlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest

_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..")
_MOUNT = os.path.join(_ROOT, "src", "ios", "default_mount", "usr", "local")
_PKG = os.path.abspath(os.environ.get("MINIS_MCP_CLI_DIR") or os.path.join(_MOUNT, "lib", "minis-mcp-cli"))
_WRAPPER = os.path.abspath(os.path.join(_MOUNT, "bin", "minis-mcp-cli"))

# A stand-in for httpx, "installed" by writing it into a sys.path directory.
_FAKE_HTTPX = textwrap.dedent('''
    import json
    __version__ = "0.28.0"
    calls = []

    class HTTPError(Exception):
        pass

    class TimeoutException(HTTPError):
        pass

    class _Response:
        status_code = 200
        headers = {"content-type": "application/json"}

        def __init__(self, body):
            self.text = json.dumps({"jsonrpc": "2.0", "id": body.get("id"), "result": {"ok": body["method"]}})

    def post(url, json=None, **kwargs):
        calls.append((url, json["method"]))
        return _Response(json)
''')


class LateInstallTests(unittest.TestCase):
    def setUp(self):
        self.site = tempfile.mkdtemp(prefix="httpx-site-")
        # An existing, empty sys.path entry, as site-packages is before the
        # install: the path finder caches its listing, so a later install is
        # only seen if the transport invalidates that cache.
        sys.path.insert(0, self.site)
        sys.path.insert(0, _PKG)
        for name in [m for m in sys.modules if m == "httpx" or m.startswith("httpx.") or m.startswith("transport")]:
            del sys.modules[name]
        sys.modules["httpx"] = None  # the real httpx on this machine is hidden
        self.http = importlib.import_module("transport.http")
        del sys.modules["httpx"]
        # Hide the real one from the path too, so only the stub can appear.
        self._saved_path = list(sys.path)
        sys.path[:] = [p for p in sys.path if p in (self.site, _PKG) or not _has_httpx(p)]

    def tearDown(self):
        sys.path[:] = [p for p in self._saved_path if p not in (self.site, _PKG)]
        for name in [m for m in sys.modules if m == "httpx" or m.startswith("transport")]:
            del sys.modules[name]
        shutil.rmtree(self.site, ignore_errors=True)

    def install_stub(self):
        os.makedirs(os.path.join(self.site, "httpx"))
        with open(os.path.join(self.site, "httpx", "__init__.py"), "w") as f:
            f.write(_FAKE_HTTPX)

    def transport(self):
        return self.http.HTTPTransport({"url": "https://mcp.example/mcp"}, "example")

    def test_missing_names_the_fix(self):
        self.assertIsNone(self.http.httpx)
        with self.assertRaises(self.http.MCPError) as ctx:
            self.transport()._post("tools/list")
        self.assertEqual(ctx.exception.code, "CONNECTION_ERROR")
        self.assertTrue(ctx.exception.message.startswith("httpx unavailable"))
        self.assertIn("apk add py3-httpx", ctx.exception.message)

    def test_daemon_picks_up_a_later_install(self):
        t = self.transport()  # created while httpx is missing, as in the daemon
        with self.assertRaises(self.http.MCPError):
            t._post("tools/list")
        self.install_stub()
        self.assertEqual(t._post("tools/list"), {"ok": "tools/list"})
        self.assertIsNotNone(self.http.httpx)
        self.assertEqual(self.http.httpx.calls, [("https://mcp.example/mcp", "tools/list")])
        # proxy_kwargs reads the same module global, so it sees the version now.
        self.assertEqual(self.http.proxy_kwargs("https://x/mcp", {"MINIS_MCP_PROXY": "http://p:1"}),
                         {"proxy": "http://p:1", "trust_env": False})

    def test_oauth_refresh_waits_for_httpx_too(self):
        t = self.transport()
        tokens = {"refresh_token": "r", "token_endpoint": "https://auth/token", "client_id": "c"}
        self.assertIsNone(t._oauth_refresh(tokens))


def _read(path):
    with open(path) as f:
        return f.read()


def _has_httpx(path):
    return os.path.isdir(os.path.join(path, "httpx"))


class WrapperTests(unittest.TestCase):
    """Run the shipped sh wrapper against stub python3 / pip / apk."""

    log_dir_exists = True

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="mcp-wrapper-")
        self.bin = os.path.join(self.dir, "bin")
        os.makedirs(self.bin)
        self.marker = os.path.join(self.dir, "httpx-installed")
        self.calls = os.path.join(self.dir, "calls")
        self.log = (os.path.join(self.dir, "mcp-cli.log") if self.log_dir_exists
                    else os.path.join(self.dir, "missing", "mcp-servers", "mcp-cli.log"))
        with open(_WRAPPER) as f:
            src = f.read()
        # The log lives in the guest's /var/minis; point it at the temp dir
        # (the install commands append to it, and a failed redirect would
        # skip the command).
        self.assertEqual(src.count('LOG="/var/minis/mcp-servers/mcp-cli.log"'), 1)
        self.wrapper = os.path.join(self.dir, "minis-mcp-cli")
        with open(self.wrapper, "w") as f:
            f.write(src.replace('LOG="/var/minis/mcp-servers/mcp-cli.log"', 'LOG="%s"' % self.log))
        # python3: `-c "import httpx"` succeeds once the marker exists; the
        # final exec prints its arguments.
        self.stub("python3", """
            if [ "$1" = "-c" ]; then [ -f "%s" ]; exit $?; fi
            echo "MAIN $*"
        """ % self.marker)

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def stub(self, name, body):
        path = os.path.join(self.bin, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\necho \"%s $*\" >> \"%s\"\n" % (name, self.calls) + textwrap.dedent(body))
        os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)

    def run_wrapper(self):
        # Only the stubs and the few tools they and the wrapper use: the host's
        # own python3 / pip must not be found.
        tools = os.path.join(self.dir, "tools")
        if not os.path.isdir(tools):
            os.makedirs(tools)
            for name in ("date", "touch", "cat", "chmod", "sh"):
                found = shutil.which(name)
                if found:
                    os.symlink(found, os.path.join(tools, name))
        env = {"PATH": self.bin + ":" + tools, "HOME": self.dir}
        out = subprocess.run(["/bin/sh", self.wrapper, "tools", "deepwiki"], env=env,
                             capture_output=True, text=True, timeout=30)
        calls = _read(self.calls).splitlines() if os.path.exists(self.calls) else []
        return out, [c for c in calls if not c.startswith("python3")]

    def installs(self):
        return 'touch "%s"\n' % self.marker

    def test_no_pip_uses_apk(self):
        self.stub("apk", self.installs())
        out, calls = self.run_wrapper()
        self.assertEqual(calls, ["apk add --quiet py3-httpx"])
        self.assertTrue(os.path.exists(self.marker))
        self.assertIn("MAIN /usr/local/lib/minis-mcp-cli/main.py tools deepwiki", out.stdout)
        self.assertIn("trying apk add py3-httpx", _read(self.log))

    def test_pip_still_first(self):
        self.stub("pip", self.installs())
        self.stub("apk", self.installs())
        _, calls = self.run_wrapper()
        self.assertEqual(calls, ["pip install --quiet httpx"])

    def test_pip_failing_falls_back_to_apk(self):
        self.stub("pip", "exit 1\n")
        self.stub("apk", self.installs())
        _, calls = self.run_wrapper()
        self.assertEqual(calls, ["pip install --quiet httpx",
                                 "pip install --quiet --break-system-packages httpx",
                                 "apk add --quiet py3-httpx"])

    def test_already_there_installs_nothing(self):
        open(self.marker, "w").close()
        self.stub("pip", self.installs())
        self.stub("apk", self.installs())
        out, calls = self.run_wrapper()
        self.assertEqual(calls, [])
        self.assertIn("MAIN", out.stdout)


class FreshDataDirectoryTests(WrapperTests):
    """The same wrapper runs, with the log's directory missing."""

    log_dir_exists = False

    def test_no_pip_uses_apk(self):
        self.stub("apk", self.installs())
        out, calls = self.run_wrapper()
        self.assertEqual(calls, ["apk add --quiet py3-httpx"])
        self.assertTrue(os.path.exists(self.marker))
        self.assertNotIn("can't create", out.stderr)
        self.assertNotIn("No such file", out.stderr)
        self.assertEqual(out.stdout.strip(), "MAIN /usr/local/lib/minis-mcp-cli/main.py tools deepwiki")
        self.assertFalse(os.path.exists(os.path.dirname(self.log)))

    def test_pip_still_first(self):
        self.stub("pip", self.installs())
        out, calls = self.run_wrapper()
        self.assertEqual(calls, ["pip install --quiet httpx"])
        self.assertEqual(out.stderr, "")

    def test_pip_failing_falls_back_to_apk(self):
        self.stub("pip", "exit 1\n")
        self.stub("apk", self.installs())
        _, calls = self.run_wrapper()
        self.assertEqual(calls[-1], "apk add --quiet py3-httpx")

    def test_python3_missing_is_installed_too(self):
        # python3 itself absent: the wrapper's `apk add python3 py3-pip` must
        # run as well (it used the same redirect).
        os.remove(os.path.join(self.bin, "python3"))
        self.stub("apk", 'cat > "%s/python3" <<EOF2\n#!/bin/sh\nexit 0\nEOF2\nchmod +x "%s/python3"\n' % (self.bin, self.bin))
        out, calls = self.run_wrapper()
        self.assertEqual(calls[0], "apk add --quiet python3 py3-pip")
        self.assertNotIn("can't create", out.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
