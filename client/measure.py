#!/usr/bin/env python3
"""Измерить короткие и длительные загрузки через профили vless_lab.py без системного прокси и TUN."""
import argparse
import csv
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import random
import re
import secrets
import socket
import subprocess
import tempfile
import time
from urllib.parse import urlsplit

from vless_lab import ipv4, require, single_profile


def load_profile(path):
    try:
        profile = json.loads(path.read_bytes())
        node = profile["proxies"][0]
        expected = single_profile(node)
        p = expected["proxies"][0]
        kind = "domain"
        if node["server"] != p["servername"]:
            p["server"] = ipv4(node["server"])
            kind = "ip"
        fp = node.get("client-fingerprint", "default")
        require(fp in ("default", "chrome", "safari"), "Неизвестный отпечаток.")
        if fp != "default":
            p["client-fingerprint"] = fp
        # Не запускать файл с добавленными правилами, слушателями или внешними подписками.
        require(json.dumps(profile, sort_keys=True) == json.dumps(expected, sort_keys=True)
                and path.stem == f"{p['network']}-{kind}-{fp}", "Профиль изменён.")
        return expected
    except (ValueError, KeyError, TypeError, IndexError, AttributeError) as exc:
        raise ValueError("Нужна папка только с исходными результатами vless_lab.py.") from exc


def test_host(address):
    url = urlsplit(address)
    size_query = (url.hostname == "speed.cloudflare.com" and url.path == "/__down"
                  and re.fullmatch(r"bytes=[1-9][0-9]*", url.query))
    require(url.scheme == "https" and url.hostname and url.username is None and (not url.query or size_query)
            and not url.fragment and not url.hostname.endswith(".invalid"), "Укажите открытый HTTPS-файл без токенов.")
    return url.hostname


def download(url, size, rate, auth):
    args = ["curl", "-q", "--proxy", "socks5h://127.0.0.1:17893", "--proxy-user", auth,
            "--noproxy", "unused.invalid", "--silent", "--fail", "--http1.1",
            "--connect-timeout", "12", "--max-time", "180", "--speed-time", "20",
            "--speed-limit", "512", "--output", os.devnull, "--write-out",
            "%{http_code},%{size_download},%{time_starttransfer},%{time_total}"]
    if rate:
        args += ["--limit-rate", str(rate)]
    result = subprocess.run([*args, "--url", url], capture_output=True, text=True, timeout=190)
    fields = result.stdout.split(",")
    code, received, first, total = fields if len(fields) == 4 else ["000", "0", "", ""]
    return dict(curl=result.returncode, http=code, bytes=received, expected=size, first_s=first, total_s=total,
                ok=result.returncode == 0 and code == "200" and received == str(size))


def run_profile(args, profile):
    # Отдельный процесс, каталог и одноразовый пароль на локальном SOCKS для каждого прогона.
    auth = "lab:" + secrets.token_hex(16)
    with tempfile.TemporaryDirectory(prefix="wired-core-") as directory:
        config = Path(directory) / "config.yaml"
        config.write_text(json.dumps(dict(profile, authentication=[auth])), encoding="utf-8")
        cmd = [args.core, "-d", directory, "-f", str(config)]
        check = subprocess.run([*cmd, "-t"], capture_output=True, timeout=15)
        require(check.returncode == 0, "Mihomo отклонил профиль.")
        with socket.socket() as test:
            test.bind(("127.0.0.1", 17893))
        proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(100):
                require(proc.poll() is None, "Mihomo завершился при запуске.")
                try:
                    with socket.create_connection(("127.0.0.1", 17893), timeout=0.1):
                        break
                except OSError:
                    time.sleep(0.1)
            else:
                raise ValueError("Mihomo не открыл порт 17893.")
            for step in ("cold", "warm", "sustained", "after"):
                url, size, rate = ((args.large, args.large_bytes, args.rate) if step == "sustained"
                                   else (args.small, args.small_bytes, 0))
                utc = datetime.now(timezone.utc).isoformat()
                result = download(url, size, rate, auth)
                require(proc.poll() is None, "Mihomo завершился во время проверки.")
                yield dict(utc=utc, step=step, rate=rate, **result)
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def measure(args):
    require(not any(k.upper().startswith("CLASH_") and v for k, v in os.environ.items()),
            "Запустите утилиту без переменных CLASH_*.")
    host = test_host(args.small)
    require(host == test_host(args.large), "Используйте один хост для обеих загрузок.")
    require(0 < args.small_bytes < args.large_bytes and args.large_bytes >= 1048576 and args.rate >= 0,
            "Проверьте размеры и скорость. Большой файл должен быть от 1 МиБ.")
    require(not args.rate or args.large_bytes / args.rate <= 150, "Загрузка не укладывается в лимит 180 с.")
    profiles = [(f.stem, load_profile(f)) for f in args.folder.glob("*.yaml")
                if not args.only or f.stem in args.only]
    if args.only:
        require({name for name, _ in profiles} == set(args.only), "Не все выбранные профили найдены.")
    require(profiles, "Нет файлов *.yaml.")
    require(all(host not in (p["proxies"][0]["server"], p["proxies"][0]["servername"]) for _, p in profiles),
            "Нужен тестовый хост, отличный от входа VLESS.")
    subprocess.run([args.core, "-v"], check=True, timeout=10)
    path = args.folder / datetime.now(timezone.utc).strftime("results-%Y%m%d-%H%M%S-%f.csv")
    print(path, flush=True)
    ok = True
    with path.open("x", encoding="utf-8", newline="") as out:
        writer = csv.DictWriter(out, fieldnames="round profile utc step rate curl http bytes expected first_s total_s ok".split())
        writer.writeheader()
        for number in range(1, args.rounds + 1):
            random.shuffle(profiles)
            for name, profile in profiles:
                for row in run_profile(args, profile):
                    writer.writerow(dict(round=number, profile=name, **row))
                    out.flush()
                    print(number, name, row["step"], row["ok"], row["bytes"], row["total_s"], flush=True)
                    ok &= row["ok"]
    return 0 if ok else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--core", default="mihomo")
    parser.add_argument("--only", nargs="+", help="проверить только выбранные профили, имена без .yaml")
    parser.add_argument("--small", required=True, help="URL малого файла")
    parser.add_argument("--large", required=True, help="URL большого файла")
    parser.add_argument("--small-bytes", type=int, default=32768)
    parser.add_argument("--large-bytes", type=int, default=8388608)
    parser.add_argument("--rate", type=int, default=131072, help="байт/с для большой загрузки, 0 без ограничения")
    parser.add_argument("--rounds", type=int, choices=range(1, 11), default=1)
    args = parser.parse_args()
    try:
        return measure(args)
    except (ValueError, OSError, subprocess.SubprocessError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    raise SystemExit(main())
