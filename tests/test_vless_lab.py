"""Регрессии генератора и измерений. Никаких внешних запросов."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "client"))
import measure
import vless_lab as lab


DOMAIN = "vpn.example.com"
IP = "192.0.2.9"
BASE = dict(name="vless-ws", type="vless", server=DOMAIN, servername=DOMAIN,
            uuid="11111111-2222-4333-8444-555555555555", port=443, tls=True, udp=True,
            network="ws", **{"skip-cert-verify": False,
                             "ws-opts": {"path": "/test", "headers": {"Host": DOMAIN}}})


def source(*nodes):
    return json.dumps({"proxies": nodes, "dns": {"enable": True},
                       "proxy-groups": [{"name": "WIRED", "type": "fallback"}],
                       "tun": {"enable": True}, "rules": ["MATCH,DIRECT"]})


class ProfileTest(unittest.TestCase):
    def test_ws(self):
        result = lab.variants(source(BASE, {"type": "mieru", "password": "do-not-copy"}), ip=IP)
        self.assertEqual(len(result), 4)
        cfg = result["ws-domain-default.yaml"]
        self.assertEqual(cfg["rules"], ["MATCH,LAB"])
        self.assertFalse({"dns", "tun", "proxy-groups"} & cfg.keys())
        self.assertNotIn("do-not-copy", json.dumps(cfg))
        self.assertEqual(len(cfg["proxies"]), 1)
        p = cfg["proxies"][0]
        self.assertEqual(p, dict(BASE, name="LAB"))
        self.assertEqual(result["ws-ip-default.yaml"]["proxies"][0], dict(p, server=IP))
        self.assertEqual(result["ws-domain-chrome.yaml"]["proxies"][0], dict(p, **{"client-fingerprint": "chrome"}))

    def test_grpc_mixed_fingerprints(self):
        domain = dict(BASE, network="grpc", **{"grpc-opts": {"grpc-service-name": "0012"}})
        del domain["ws-opts"]
        pinned = dict(domain, server=IP, name="vless-cf-1", **{"client-fingerprint": "safari"})
        result = lab.variants(source(pinned, domain), ip="first")
        self.assertEqual(len(result), 5)
        self.assertEqual(result["grpc-ip-safari.yaml"]["proxies"][0], dict(pinned, name="LAB"))
        self.assertEqual(result["grpc-domain-default.yaml"]["proxies"][0], dict(domain, name="LAB"))

    def test_xhttp(self):
        node = dict(BASE, network="xhttp", **{"xhttp-opts": {"host": DOMAIN, "mode": "auto", "path": "/test"}})
        del node["ws-opts"]
        p = lab.variants(source(node), ip=IP)["xhttp-ip-default.yaml"]["proxies"][0]
        self.assertEqual(p, dict(node, name="LAB", server=IP, alpn=["h2"]))

    def test_ambiguity_and_missing_ip(self):
        other = dict(BASE, name="other")
        with self.assertRaises(ValueError):
            lab.variants(source(BASE, other))
        self.assertEqual(len(lab.variants(source(BASE, other), name="other")), 2)
        for ip in ("first", "invalid", "192.0.2.999", "::1"):
            with self.assertRaises(ValueError):
                lab.variants(source(BASE), ip=ip)

    def test_invalid_input(self):
        for changes in ({"tls": False}, {"skip-cert-verify": True}, {"servername": "other.example.com"},
                        {"ws-opts": {}}, {"port": 80}, {"uuid": "broken"}, {"reality-opts": {"x": "y"}}):
            with self.assertRaises(ValueError):
                lab.variants(source(dict(BASE, **changes)), name="vless-ws")
        with self.assertRaisesRegex(ValueError, "^Ошибка чтения YAML"):
            lab.variants("proxies: [incomplete")

    def test_read_only_and_no_overwrite(self):
        with tempfile.TemporaryDirectory() as root:
            original = Path(root) / "clash.yaml"
            original.write_bytes(source(BASE).encode())
            configs = lab.variants(original.read_bytes())
            folder = lab.write_profiles(configs, Path(root) / "lab")
            with self.assertRaises(FileExistsError):
                lab.write_profiles(configs, folder)
            self.assertEqual(original.read_bytes(), source(BASE).encode())
            for path in folder.glob("*.yaml"):
                self.assertEqual(measure.load_profile(path), configs[path.name])
                path.write_text(json.dumps(dict(configs[path.name], tun={"enable": True})))
                with self.assertRaises(ValueError):
                    measure.load_profile(path)

    def test_no_project_secrets(self):
        with self.assertRaises(ValueError):
            lab.write_profiles({}, Path(__file__).parent / "unused")

    @patch("measure.subprocess.run")
    def test_download(self, run):
        for rc, status, size, ok in [(0, 200, 4096, True), (28, 200, 4096, False),
                                     (0, 302, 4096, False), (0, 200, 1024, False)]:
            run.return_value.returncode = rc
            run.return_value.stdout = f"{status},{size},0.1,1.0"
            result = measure.download("https://test.example/file", 4096, 0, "test")
            self.assertEqual(result["ok"], ok)
            cmd = run.call_args.args[0]
            self.assertIn("socks5h://127.0.0.1:17893", cmd)
            self.assertNotIn("-k", cmd)
            self.assertNotIn("--insecure", cmd)

    def test_target(self):
        self.assertEqual(measure.test_host("https://speed.cloudflare.com/__down?bytes=32768"), "speed.cloudflare.com")
        for url in ("http://test.example", "https://a@b.example/x", "https://test.example/?token=x"):
            with self.assertRaises(ValueError):
                measure.test_host(url)


if __name__ == "__main__":
    unittest.main()
