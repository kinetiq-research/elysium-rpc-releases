"""Run with python3 tests/test_recovery.py. Only loopback test RPCs are used."""

import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import threading
import unittest


CHECKPOINTS = {
    36560790: "0x3cc47cdd6677806e013e455ab725c027323ce19cbb130d4466b4d94677d505c2",
    36723025: "0x0cddd8b2d612b5a4422fac1bd3aee47775ad078a7372424fc954a36001d0e79f",
}


class RPC(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        method = req["method"]
        case = self.path[1:]
        if case == "offline":
            self.send_error(503)
            return
        if method == "web3_clientVersion":
            result = "nitro/v0.2.1+00000000-linux" if case == "other-build" else "nitro/v0.2.1+4ed322b9-linux"
        elif method == "eth_chainId":
            result = hex(1 if case == "wrong" else 99801)
        elif method == "eth_blockNumber":
            heads = self.server.heads
            head = heads.get(case, 37466521 if case == "edge" else 37466526)
            if case == "behind":
                head = 36723100
            elif case != "stalled":
                head += 1
            heads[case] = head
            result = hex(head)
        elif method == "eth_getBlockByNumber":
            height = int(req["params"][0], 16)
            block_hash = CHECKPOINTS.get(height, f"0x{height:064x}")
            if case == str(height) or (case == "fork" and height not in CHECKPOINTS):
                block_hash = "0x" + "f" * 64
            result = None if case == "missing" else {"hash": block_hash}
        else:
            self.send_error(400)
            return
        self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode())


class Recovery(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = HTTPServer(("127.0.0.1", 0), RPC)
        cls.base = f"http://127.0.0.1:{cls.server.server_port}/"
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.addClassCleanup(cls.server.server_close)
        cls.addClassCleanup(cls.server.shutdown)

    def run_case(self, local, ref="reference", mode="verify", ok=False):
        self.server.heads = {}
        run = subprocess.run(
            ["bash", "recover.sh", mode, "--rpc", self.base + local,
             "--ref-rpc", self.base + ref, "--timeout", "2"],
            cwd=Path(__file__).resolve().parents[1], timeout=10,
            text=True, capture_output=True,
        )
        self.assertEqual(run.returncode, 0 if ok else 1, run.stderr)
        return run.stderr

    def test_diagnosis(self):
        for block, batch in [(36560790, 8624), (36723025, 8720)]:
            self.assertIn(f"Rewind to batch {batch}", self.run_case(str(block), mode="check", ok=True))

    def test_incomplete(self):
        for local, ref, message in [
            ("other-build", "reference", "expected v0.2.1+4ed322b9"),
            ("wrong", "reference", "confirm Elysium"),
            ("local", "offline", "reference chain"),
            ("local", "wrong", "reference chain"),
            ("local", "local", "independent"),
            ("36723025", "reference", "incorrect"),
            ("local", "missing", "reference block"),
            ("fork", "reference", "has hash"),
            ("behind", "reference", "timed out"),
            ("local", "behind", "timed out"),
            ("stalled", "reference", "timed out"),
            ("local", "stalled", "timed out"),
        ]:
            with self.subTest(local=local, ref=ref):
                self.assertIn(message, self.run_case(local, ref))

    def test_reconciled(self):
        self.assertIn("Verified:", self.run_case("local", ok=True))
        self.assertIn("Block 37466518 matches", self.run_case("local", "edge", ok=True))


if __name__ == "__main__":
    unittest.main()
