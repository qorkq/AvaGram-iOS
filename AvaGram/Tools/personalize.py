#!/usr/bin/env python3
"""Offline setup for the unsigned AvaGram iOS template. Never run this in CI."""
import argparse
import base64
import getpass
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import warnings
import zipfile


BASE = Path(__file__).resolve().parents[1]
KEY_FOLDER = BASE / "Local" / "Build" / "recipient"
PUBLIC_BUNDLE = "com.example.AvaGram"
LOCAL_BUNDLE = "com.example.AvaGram"
CALL_HOST = "calls.example.invalid"
PRODUCT = "Payload/Telegram.app/"
INFO = PRODUCT + "Info.plist"
TEMPLATE = "AvaGram-unsigned.ipa"
SERVER_PROOF_BUILD = 80214
LIVE_RULES_BUILD = 80231


class SetupError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SetupError(message)


def digest(source):
    check = hashlib.sha256()
    with source.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            check.update(chunk)
    return check.hexdigest()


def validate(api_id, api_hash, host, server_key=None, rules_key=None):
    require(isinstance(api_id, str) and re.fullmatch(r"[1-9][0-9]{0,9}", api_id)
            and 1 < int(api_id) < 2**31, "Проверьте API_ID приложения Telegram.")
    require(isinstance(api_hash, str) and re.fullmatch(r"[0-9A-Fa-f]{32}", api_hash)
            and api_hash != "0" * 32, "Проверьте API_HASH приложения Telegram.")
    require(isinstance(host, str) and len(host) <= 253 and "." in host and
            all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in host.split(".")),
            "Укажите только домен AvaCall без пути, схемы и порта.")
    result = {"AppId": int(api_id), "AppHash": api_hash, "CallHost": host}
    if server_key is not None:
        require(isinstance(server_key, str) and re.fullmatch(r"[a-zA-Z0-9_-]{43}", server_key)
                and base64.urlsafe_b64encode(base64.urlsafe_b64decode(server_key + "=")).decode().rstrip("=") == server_key,
                "Проверьте открытый ключ сервера AvaCall.")
        result["CallServerKey"] = server_key
    if rules_key is not None:
        require(isinstance(rules_key, str) and re.fullmatch(r"[a-zA-Z0-9+/]{43}=", rules_key)
                and base64.b64encode(base64.b64decode(rules_key, validate=True)).decode() == rules_key,
                "Проверьте открытый ключ обновлений AvaGram.")
        result["RulesPublicKey"] = rules_key
    return result


def server_key(folder):
    path = folder / "avacall.pub"
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 48,
            "Нужен файл avacall.pub с открытым ключом вашего сервера звонков.")
    return path.read_text(encoding="ascii").strip()


def ask():
    require(sys.stdin.isatty() and sys.stderr.isatty(), "Для ввода данных откройте Терминал на своём Mac.")
    print("Только API_ID и API_HASH приложения с my.telegram.org. Не вводите пароль или код входа.")
    print("Ввод скрыт. Вставляйте по одному значению и нажимайте Return.")
    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        api_id = getpass.getpass("API_ID → ").strip()
        api_hash = getpass.getpass("API_HASH → ").strip()
    return validate(api_id, api_hash, CALL_HOST)


def cms(folder, data, encrypt=False):
    key, cert = folder / "recipient.key", folder / "recipient.pem"
    require(key.is_file() and cert.is_file() and not key.is_symlink() and not cert.is_symlink()
            and (key.stat().st_mode & 0o077) == 0 and key.stat().st_uid == os.getuid(),
            "Не найден защищённый ключ этой сборки. Проверьте папку получателя.")
    paths = ["/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl",
             shutil.which("openssl")]
    tool = next((p for p in paths if p and os.access(p, os.X_OK)), None)
    require(tool, "Нужен OpenSSL с поддержкой CMS.")
    if encrypt:
        command = [tool, "cms", "-encrypt", "-binary", "-aes-256-gcm", "-outform", "DER", "-recip", cert,
                   "-keyopt", "rsa_padding_mode:oaep", "-keyopt", "rsa_oaep_md:sha256"]
    else:
        command = [tool, "cms", "-decrypt", "-binary", "-inform", "DER", "-recip", cert, "-inkey", key]
    result = subprocess.run(command, input=data, capture_output=True, timeout=120)
    require(result.returncode == 0 and result.stdout, "Ошибка проверки CMS. Проверьте файл, ключ и OpenSSL.")
    return result.stdout


def save_config(folder, settings):
    encrypted = cms(folder, json.dumps(settings).encode(), encrypt=True)
    require(json.loads(cms(folder, encrypted)) == settings, "Ошибка проверки локальных данных.")
    with tempfile.NamedTemporaryFile(dir=folder, delete=False) as stream:
        stream.write(encrypted)
        path = Path(stream.name)
    try:
        path.replace(folder / "telegram.cms")
    finally:
        path.unlink(missing_ok=True)


def read_config(folder):
    config = folder / "telegram.cms"
    require(config.is_file() and not config.is_symlink() and config.stat().st_size <= 8192
            and config.stat().st_uid == os.getuid() and config.stat().st_mode & 0o077 == 0,
            "Сначала укажите параметры Telegram на этом Mac.")
    settings = json.loads(cms(folder, config.read_bytes()))
    require(isinstance(settings, dict), "Не удалось прочитать локальные данные.")
    return validate(str(settings.get("AppId")), settings.get("AppHash"), settings.get("CallHost"))


def verify_template(source, checksum):
    line = checksum.read_text(encoding="ascii").strip()
    require(re.fullmatch(r"[0-9a-f]{64}  AvaGram-unsigned\.ipa", line)
            and source.is_file() and 0 < source.stat().st_size < 512 * 1024**2 and digest(source) == line[:64],
            "Контрольная сумма шаблона не совпала.")
    with zipfile.ZipFile(source) as ipa:
        members = ipa.infolist()
        names = {entry.filename for entry in members}
        require(0 < len(names) == len(members) <= 25000 and sum(f.file_size for f in members) <= 1024**3,
                "Повторяющиеся пути или неверный размер IPA.")
        seen = set()
        for f in members:
            name = f.filename
            parts = name.rstrip("/").split("/")
            normalized = name.rstrip("/").casefold()
            require(normalized not in seen and "\\" not in name and "\0" not in name
                    and not set(parts).intersection({"", ".", ".."}) and f.orig_filename == name
                    and (name in ("Payload/", PRODUCT) or name.startswith(PRODUCT))
                    and not stat.S_ISLNK(f.external_attr >> 16) and not f.flag_bits & 1
                    and f.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
                    "Недопустимый путь или формат элемента IPA.")
            seen.add(normalized)
        require(not any(f.startswith((PRODUCT + "PlugIns/", PRODUCT + "_CodeSignature/"))
                        or f.endswith((".mobileprovision", ".p8", ".p12", ".key")) for f in names),
                "Ожидается неподписанная сборка без расширений и профилей.")
        require(INFO in names and ipa.getinfo(INFO).file_size < 1048576 and PRODUCT + "Telegram" in names
                and PRODUCT + "Frameworks/LiveKitWebRTC.framework/LiveKitWebRTC" in names
                and ipa.testzip() is None, "Неполная сборка iPhone.")
        info = plistlib.loads(ipa.read(INFO))
        require(isinstance(info, dict) and info.get("CFBundleIdentifier") == PUBLIC_BUNDLE and
                info.get("CFBundleDisplayName") == "AvaGram" and info.get("CFBundleExecutable") == "Telegram"
                and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"] and "AvaGramLocal" not in info
                and re.fullmatch(r"[0-9]{1,9}", str(info.get("CFBundleVersion", ""))),
                "Для настройки нужна оригинальная сборка AvaGram с тестовыми параметрами.")
        return info


def rewrite_ids(value, bundle):
    if isinstance(value, str) and (value == PUBLIC_BUNDLE or value.startswith(PUBLIC_BUNDLE + ".")):
        return bundle + value[len(PUBLIC_BUNDLE):]
    if isinstance(value, list):
        return [rewrite_ids(v, bundle) for v in value]
    if isinstance(value, dict):
        return {k: rewrite_ids(v, bundle) for k, v in value.items()}
    return value


def personalize(source, checksum, directory, settings, bundle=LOCAL_BUNDLE):
    require(re.fullmatch(r"[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+)+", bundle) and len(bundle) <= 155,
            "Некорректный идентификатор приложения.")
    valid = validate(str(settings.get("AppId")), settings.get("AppHash"), settings.get("CallHost"), settings.get("CallServerKey"), settings.get("RulesPublicKey"))
    info = rewrite_ids(verify_template(source, checksum), bundle)
    info["AvaGramLocal"] = valid
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = directory / ("AvaGram-" + str(info["CFBundleVersion"]) + ".ipa")
    require(not target.exists() and not target.is_symlink(), "Итоговый файл уже существует. Выберите другую папку.")
    with tempfile.TemporaryDirectory(dir=directory, prefix=".AvaGram-") as work:
        temporary = Path(work) / "device.ipa"
        with zipfile.ZipFile(source) as original, zipfile.ZipFile(temporary, "x") as result:
            for entry in original.infolist():
                if entry.filename == INFO:
                    result.writestr(entry, plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
                else:
                    with original.open(entry, "r") as src, result.open(entry, "w") as dst:
                        shutil.copyfileobj(src, dst, length=1024 * 1024)
        temporary.chmod(0o600)
        with zipfile.ZipFile(temporary) as result, zipfile.ZipFile(source) as original:
            require(result.testzip() is None and plistlib.loads(result.read(INFO)) == info
                    and result.namelist() == original.namelist(), "Повторная проверка IPA не прошла.")
            for entry in original.infolist():
                if entry.filename != INFO:
                    current = result.getinfo(entry.filename)
                    require((entry.file_size, entry.CRC, entry.external_attr) ==
                            (current.file_size, current.CRC, current.external_attr), "Изменилось содержимое приложения.")
        os.link(temporary, target)
    return target


def main():
    os.umask(0o077)
    require(not any(os.environ.get(k) for k in ("CI", "GITHUB_ACTIONS", "CM_BUILD_ID")),
            "Локальные данные нельзя указывать в облачной сборке.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--keys", type=Path, default=KEY_FOLDER)
    parser.add_argument("--save", action="store_true", help="Enter local Telegram parameters securely")
    parser.add_argument("--check", action="store_true", help="Check local configuration without printing it")
    parser.add_argument("--artifact", type=Path, help="Local iPhone-template directory")
    parser.add_argument("--verify-only", action="store_true", help="Validate the template without reading Telegram settings")
    parser.add_argument("--output", type=Path, default=Path.home() / "Downloads")
    parser.add_argument("--bundle", default=LOCAL_BUNDLE)
    parser.add_argument("--call-host")
    args = parser.parse_args()
    require(sum([args.save, args.check, bool(args.artifact)]) == 1, "Выберите одно действие.")
    require(not args.verify_only or args.artifact, "Для проверки шаблона укажите --artifact.")
    if args.save:
        save_config(args.keys, ask())
        print("Параметры Telegram проверены по формату и сохранены в зашифрованном виде на этом Mac.")
        return
    if args.check:
        read_config(args.keys)
        print("Формат локальной конфигурации верен. Сетевой вход не выполнялся.")
        return
    encrypted = args.artifact / "device.cms"
    require(encrypted.is_file() and not encrypted.is_symlink() and encrypted.stat().st_size < 512 * 1024**2,
            "Проверьте путь к артефакту iPhone-template.")
    sums = args.artifact / "output" / "SHA256SUMS"
    if not sums.exists():
        sums = args.artifact / "SHA256SUMS"
    with tempfile.TemporaryDirectory() as temporary:
        source = Path(temporary) / TEMPLATE
        source.write_bytes(cms(args.keys, encrypted.read_bytes()))
        info = verify_template(source, sums)
        if args.verify_only:
            print("Шаблон iPhone проверен. Сборка", info["CFBundleVersion"], "·", source.stat().st_size, "байт.")
            print("Параметры Telegram не использовались. IPA для установки не создавался.")
            return
        settings = read_config(args.keys) if (args.keys / "telegram.cms").exists() else ask()
        if args.call_host is not None:
            settings["CallHost"] = args.call_host
        # Template 80214 introduced the server challenge. A short Swift literal
        # can be inlined by the compiler, so use the verified build number.
        if int(info["CFBundleVersion"]) >= SERVER_PROOF_BUILD:
            settings["CallServerKey"] = server_key(args.keys)
        rules_key = args.keys / "avarules.pub"
        if int(info["CFBundleVersion"]) >= LIVE_RULES_BUILD and rules_key.exists():
            require(rules_key.is_file() and not rules_key.is_symlink() and rules_key.stat().st_size <= 48,
                    "Проверьте файл avarules.pub.")
            settings["RulesPublicKey"] = rules_key.read_text(encoding="ascii").strip()
        result = personalize(source, sums, args.output, settings, args.bundle)
    print("Проверенный IPA для подписи:", result)
    print("SHA-256", digest(result))


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        sys.exit("Отменено. IPA не изменён.")
    except (SetupError, getpass.GetPassWarning) as error:
        sys.exit(str(error))
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException, subprocess.SubprocessError):
        sys.exit("Ошибка локальной проверки файлов. Проверьте доступ, целостность архива и свободное место.")
