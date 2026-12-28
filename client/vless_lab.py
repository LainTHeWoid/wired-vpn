#!/usr/bin/env python3
"""Изолированные профили VLESS для Mihomo. Исходный YAML открывается только для чтения."""
import argparse
import ipaddress
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import uuid


def require(condition, message):
    if not condition:
        raise ValueError(message)


def ipv4(value):
    try:
        return str(ipaddress.IPv4Address(str(value)))
    except ValueError:
        raise ValueError("Нужен IPv4 из A-записи домена.") from None


def domain_node(source, name):
    """Брать параметры одного узла, не смешивать UUID и пути разных входов."""
    import yaml

    try:
        data = yaml.safe_load(source)
    except yaml.YAMLError:
        raise ValueError("Ошибка чтения YAML. Проверьте формат исходного профиля.") from None
    require(isinstance(data, dict) and isinstance(data.get("proxies"), list), "Нет списка proxies.")
    nodes = [p for p in data["proxies"] if isinstance(p, dict) and p.get("type") == "vless"]
    if name:
        matches = [p for p in nodes if p.get("name") == name]
    else:
        matches = [p for p in nodes if p.get("server") == p.get("servername")]
    require(len(matches) == 1, "Укажите ровно один узел VLESS через --node ИМЯ.")
    return matches[0], nodes


def single_profile(node):
    """Собрать заново по разрешённым полям. Не переносить TUN, DNS, правила и контроллер."""
    domain, tr = node.get("servername"), node.get("network")
    require(isinstance(domain, str) and len(domain) <= 253 and re.fullmatch(
        r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]", domain, re.I),
        "Нужен домен в servername.")
    require(node.get("port") == 443 and node.get("tls") is True
            and node.get("skip-cert-verify", False) is False, "Нужен TLS на 443 с проверкой сертификата.")
    require(tr in ("ws", "grpc", "xhttp"), "Поддерживаются WS, gRPC и XHTTP.")
    require(node.get("encryption", "none") == "none"
            and not any(node.get(k) for k in ("flow", "reality-opts", "ech-opts", "fingerprint")),
            "Нужен обычный профиль WIRED без дополнительных параметров безопасности.")
    try:
        uid = str(uuid.UUID(str(node.get("uuid"))))
    except ValueError:
        raise ValueError("Неверный UUID.") from None

    p = dict(name="LAB", type="vless", server=domain, port=443, uuid=uid, network=tr,
             tls=True, udp=True, servername=domain)
    p["skip-cert-verify"] = False
    opts = node.get(tr + "-opts")
    require(isinstance(opts, dict), "Нет параметров транспорта.")
    if tr == "grpc":
        service = opts.get("grpc-service-name")
        require(isinstance(service, str) and re.fullmatch(r"[A-Za-z0-9_.-]+", service),
                "Нужно имя службы gRPC без /Tun.")
        p["grpc-opts"] = {"grpc-service-name": service}
    else:
        path = opts.get("path")
        require(isinstance(path, str) and re.fullmatch(r"/[A-Za-z0-9/._~%-]+", path),
                "Нужен точный путь WIRED без параметров запроса.")
        if tr == "ws":
            headers = opts.get("headers")
            require(isinstance(headers, dict) and headers.get("Host") == domain, "Host WS и SNI различаются.")
            p["ws-opts"] = {"path": path, "headers": {"Host": domain}}
        else:
            require(opts.get("host") == domain and opts.get("mode") == "auto", "Нужен XHTTP WIRED в режиме auto.")
            p["alpn"] = ["h2"]
            p["xhttp-opts"] = {"path": path, "host": domain, "mode": "auto"}
    return {"mixed-port": 17893, "allow-lan": False, "mode": "rule", "ipv6": False,
            "log-level": "info", "proxies": [p], "rules": ["MATCH,LAB"]}


def variants(source, name=None, ip=None):
    selected, nodes = domain_node(source, name)
    base = single_profile(selected)
    p = base["proxies"][0]
    addresses = {"domain": p["servername"]}
    if ip == "first":
        candidates = [n for n in nodes if n.get("server") != p["servername"]
                      and n.get("servername") == p["servername"] and n.get("uuid") == p["uuid"]
                      and n.get("network") == p["network"] and single_profile(n) == base]
        require(candidates, "В профиле нет фиксированного IPv4 для этого входа. Укажите --ip IPv4.")
        ip = candidates[0].get("server")
    if ip is not None:
        addresses["ip"] = ipv4(ip)
    profiles = {}
    for kind, address in addresses.items():
        fps = ["default", "chrome"]
        if any(n.get("server") == address and n.get("client-fingerprint") == "safari"
               and n.get("uuid") == p["uuid"] and n.get("servername") == p["servername"]
               and n.get("network") == p["network"] and single_profile(n) == base for n in nodes):
            fps.append("safari")
        for fp in fps:
            proxy = dict(p, server=address)
            if fp != "default":
                proxy["client-fingerprint"] = fp
            profiles[f"{p['network']}-{kind}-{fp}.yaml"] = dict(base, proxies=[proxy])
    return profiles


def write_profiles(profiles, out):
    if out is None:
        out = Path(tempfile.mkdtemp(prefix="wired-lab-", dir=os.getenv("LOCALAPPDATA")))
    else:
        out = out.resolve()
        project = Path(__file__).resolve().parents[1]
        require(not out.is_relative_to(project), "Сохраните профили за пределами проекта.")
        out.mkdir(mode=0o700, exist_ok=False)
    for filename, data in profiles.items():
        # JSON также валиден как YAML. Создаём только новые файлы, без перезаписи.
        with (out / filename).open("x", encoding="utf-8", newline="\n") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", help="путь к локальному clash.yaml или - для stdin")
    parser.add_argument("--node", help="имя VLESS-узла, по умолчанию единственный узел с доменом")
    parser.add_argument("--ip", help="добавить пару с IPv4 из A-записи или first для первого IP в профиле")
    parser.add_argument("--out", type=Path, help="новая папка вне проекта (по умолчанию создаётся автоматически)")
    args = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read() if args.profile == "-" else Path(args.profile).read_bytes()
        profiles = variants(raw, args.node, args.ip)
        out = write_profiles(profiles, args.out)
    except ImportError:
        parser.error("Установите PyYAML командой python -m pip install PyYAML")
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    print(out)
    print(*profiles, sep="\n")


if __name__ == "__main__":
    main()
