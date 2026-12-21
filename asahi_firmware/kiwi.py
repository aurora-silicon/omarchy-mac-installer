# SPDX-License-Identifier: MIT
"""Rebuild the installer's touchscreen HIDF from the selected FUD and local GpCD.

Follow AuroraFirmware/KiwiFirmware.swift. The trackpad encoder has different
length limits and a different representation of false.
"""
import base64
import re
import struct
import xml.etree.ElementTree as ET

from .bluetooth_cal import factory_fields
from .core import FWFile
from .img4 import IM4PError, img4p_extract


def require(condition):
    if not condition:
        raise IM4PError("Invalid touchscreen firmware or calibration")


def decode_plist(xml):
    """Resolve IDREFs to fully decoded values, including nested references."""
    require(len(xml) <= 16 << 20 and xml.isascii() and b"<!ENTITY" not in xml)
    ids = {}

    def decode(node, depth=0):
        require(depth <= 64)
        ref = node.get("IDREF")
        tag = node.tag
        if ref is not None:
            require(not len(node) and ref in ids and ids[ref][0] == tag)
            value = ids[ref][1]
        elif tag == "plist":
            require(len(node) == 1)
            value = decode(node[0], depth + 1)
        elif tag == "dict":
            require(len(node) % 2 == 0)
            value = {}
            for key, child in zip(node[::2], node[1::2]):
                require(key.tag == "key")
                name = decode(key, depth + 1)
                require(name not in value)
                value[name] = decode(child, depth + 1)
        elif tag == "array":
            value = [decode(child, depth + 1) for child in node]
        else:
            require(not len(node))
            text = node.text or ""
            if tag in ("key", "string"):
                value = text
            elif tag == "integer":
                text = text.strip()
                value = int(text, 16 if text.startswith("0x") else 10)
                require(0 <= value <= 0xffffffff)
            elif tag == "data":
                value = base64.b64decode("".join(text.split()), validate=True)
            else:
                require(tag in ("true", "false"))
                value = tag == "true"
        key = node.get("ID")
        if key is not None:
            require(key not in ids)
            ids[key] = tag, value
        return value

    return decode(ET.fromstring(xml))


def valid(record, blob):
    """Only substitute values that meet this restore image's property checks."""
    if not blob or len(blob) > record.get("MaxSize", 0):
        return False

    def word(offset, size):
        if 1 <= size <= 4 and offset + size <= len(blob):
            return int.from_bytes(blob[offset:offset + size], "little")
        return None

    checks = record.get("Validation", [])
    if isinstance(checks, dict):
        checks = [checks]
    if not isinstance(checks, list):
        return False
    for check in checks:
        if not isinstance(check, dict) or "Address" not in check or "Size" not in check:
            return False
        value = word(check["Address"], check["Size"])
        if value is None or value != check.get("Value", value):
            return False
        if "MinValue" in check and "MaxValue" in check:
            if not check["MinValue"] <= value <= check["MaxValue"]:
                return False
    if "Checksum" in record:
        checksum = record["Checksum"]
        size = checksum["PayloadSize"]
        if word(size["Offset"], size["Size"]) != len(blob) - checksum["FooterSize"]:
            return False
    return True


def hidf(records):
    blob = bytearray()
    interface = None

    def head(major, n):
        if n < 24:
            blob.append(major | n)
        elif n <= 0xff:
            blob.extend((major | 24, n))
        elif n <= 0xffff:
            blob.extend(struct.pack(">BH", major | 25, n))
        else:
            blob.extend(struct.pack(">BI", major | 26, n))

    def emit(value, depth=0):
        nonlocal interface
        require(depth <= 64 and len(blob) <= 64 << 20)
        if value is None:
            require(interface is None)
            interface = len(blob)
            blob.append(0)
        elif isinstance(value, bool):
            blob.append(0xf5 if value else 0xf4)
        elif isinstance(value, int):
            head(0, value)
        elif isinstance(value, dict):
            head(0xa0, len(value))
            for key, item in value.items():
                emit(key, depth + 1)
                emit(item, depth + 1)
        elif isinstance(value, list):
            head(0x80, len(value))
            for item in value:
                emit(item, depth + 1)
        elif isinstance(value, str):
            data = value.encode() + b"\0"
            head(0x60, len(data))
            blob.extend(data)
        else:
            # The loader needs four-byte aligned data, including long strings.
            require(isinstance(value, bytes))
            header = (struct.pack(">BH", 0x59, len(value)) if len(value) <= 0xffff
                      else struct.pack(">BI", 0x5a, len(value)))
            blob.extend(b"\xd3" * (-(len(blob) + len(header)) % 4))
            blob.extend(header)
            blob.extend(value)

    emit(records)
    require(interface is not None and len(blob) <= 64 << 20)
    return struct.pack("<4sIIII12x", b"HIDF", 1, 32, len(blob), interface) + blob


def convert(image, calibration):
    kind, xml = img4p_extract(image)
    require(kind == "tasf")
    personalities = decode_plist(xml.rstrip(b"\0"))
    require(isinstance(personalities, dict))
    # Self-test personalities are for factory tools.
    source, = [v for k, v in personalities.items() if "-" not in k]
    require(isinstance(source, list) and 0 < len(source) <= 4096)
    records = []
    for record in source:
        require(isinstance(record, dict))
        if record.get("Type") == "Property":
            require(type(record["Address"]) is int)
            if record["Address"] == 0:
                require(record.get("Requirement", {}).get("Type") is not True)
                continue
            blob = calibration.get(record.get("Tag"))
            if valid(record, blob):
                require("Payload" in record)
                record = dict(record, Payload=blob)
        elif record.get("Type") == "Config":
            config = record["Config"].copy()
            config["Interface Config"] = [
                entry if "HIDRecorder Descriptor" in entry else dict(entry, bInterfaceNumber=None)
                for entry in config["Interface Config"]
            ]
            record = dict(record, Config=config)
        records.append(record)
    return hidf(records)


def touchscreen_files(root):
    """The native fallback contains one selected identity and one Mac's cache."""
    # Select the machine alias, not a same-named file under Firmware/.
    images = [path for path in (root / "fud_firmware").glob("*/Ap,TouchASICFW.im4p")
              if re.fullmatch(r"[a-z][0-9]+[a-z]*", path.parent.name)]
    if not images:
        return []
    require(len(images) == 1)
    image = images[0]
    machine = image.parent.name
    require(image.is_file() and 0 < image.stat().st_size <= 64 << 20)
    records = list((root / "com.apple.factorydata").glob("GpCD-*"))
    require(len(records) <= 1)
    fields = {}
    try:
        if records:
            path = records[0]
            require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 32 << 20)
            fields = factory_fields(path.read_bytes(), "GpCD")
            require(fields)
        data = convert(image.read_bytes(), fields)
    except (ValueError, TypeError, KeyError, AttributeError, ET.ParseError) as error:
        raise IM4PError("Cannot rebuild touchscreen firmware from the fallback archive") from error
    name = f"apple/tpkiwifw-{machine}.bin"
    return [(name, FWFile(name, data))]
