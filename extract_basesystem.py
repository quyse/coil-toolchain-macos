#!/usr/bin/env python3
"""
Extract x86_64BaseSystem.dmg directly from macOS InstallAssistant.pkg
(XAR -> SharedSupport.dmg HFS+ -> MobileAsset ZIP -> BXDIFF50 -> pbzx -> BaseSystem.dmg)
"""
import hashlib
import lzma
import plistlib
import struct
import sys
import xml.etree.ElementTree as ET
import zipfile
import zlib


class VirtDisk:
    def __init__(self, f, chunks):
        self.f = f
        self.chunks = chunks
        self.pos = 0
        self.size = max(s + l for s, l, _, _ in chunks)

    def seekable(self):
        return True

    def seek(self, off, whence=0):
        if whence == 0:
            self.pos = off
        elif whence == 1:
            self.pos += off
        elif whence == 2:
            self.pos = self.size + off
        return self.pos

    def tell(self):
        return self.pos

    def read(self, n=-1):
        if n < 0:
            n = self.size - self.pos
        out = bytearray()
        while n > 0 and self.pos < self.size:
            found = False
            for s, l, t, co in self.chunks:
                if s <= self.pos < s + l:
                    take = min(n, s + l - self.pos)
                    if t == 0:
                        out.extend(b"\x00" * take)
                    else:
                        self.f.seek(co + (self.pos - s))
                        out.extend(self.f.read(take))
                    self.pos += take
                    n -= take
                    found = True
                    break
            if not found:
                take = min(n, 4096)
                out.extend(b"\x00" * take)
                self.pos += take
                n -= take
        return bytes(out)


class SliceFile:
    def __init__(self, base, start, size):
        self.base = base
        self.start = start
        self.size = size
        self.pos = 0

    def seekable(self):
        return True

    def seek(self, off, whence=0):
        if whence == 0:
            self.pos = off
        elif whence == 1:
            self.pos += off
        elif whence == 2:
            self.pos = self.size + off
        return self.pos

    def tell(self):
        return self.pos

    def read(self, n=-1):
        if n < 0:
            n = self.size - self.pos
        n = min(n, self.size - self.pos)
        if n <= 0:
            return b""
        self.base.seek(self.start + self.pos)
        d = self.base.read(n)
        self.pos += len(d)
        return d


def find_shared_support_in_xar(f):
    f.seek(0)
    magic, hdr_size, ver, toc_comp_len, toc_uncomp_len, csum = struct.unpack(">4sHHQQI", f.read(28))
    assert magic == b"xar!", f"Not a XAR file: {magic!r}"
    f.seek(hdr_size)
    toc_xml = zlib.decompress(f.read(toc_comp_len))
    root = ET.fromstring(toc_xml)
    heap_start = hdr_size + toc_comp_len
    for file_el in root.findall(".//file"):
        name_el = file_el.find("name")
        if name_el is not None and name_el.text == "SharedSupport.dmg":
            data_el = file_el.find("data")
            enc = data_el.find("encoding").attrib.get("style", "")
            assert enc == "application/octet-stream", f"Unexpected SharedSupport.dmg encoding: {enc}"
            offset = int(data_el.find("offset").text)
            length = int(data_el.find("length").text)
            return heap_start + offset, length
    raise RuntimeError("SharedSupport.dmg not found in XAR TOC")


def open_shared_support_hfs(f, dmg_start, dmg_size):
    f.seek(dmg_start + dmg_size - 512)
    koly = f.read(512)
    assert koly[:4] == b"koly", f"Not a UDIF DMG: {koly[:4]!r}"
    xml_off, xml_len = struct.unpack(">QQ", koly[216:232])
    f.seek(dmg_start + xml_off)
    pl = plistlib.loads(f.read(xml_len))
    chunks = []
    for item in pl["resource-fork"]["blkx"]:
        if "Apple_HFS" not in item["Name"]:
            continue
        data = item["Data"]
        num_chunks = struct.unpack(">I", data[200:204])[0]
        for i in range(num_chunks):
            off = 204 + i * 40
            ctype, _, sec_off, sec_cnt, comp_off, comp_len = struct.unpack(">IIQQQQ", data[off:off + 40])
            if ctype in (0, 1):
                chunks.append((sec_off * 512, sec_cnt * 512, ctype, dmg_start + comp_off))
            elif ctype not in (2, 0xFFFFFFFF):
                raise RuntimeError(f"Unsupported DMG chunk type {hex(ctype)} in SharedSupport.dmg")
    return VirtDisk(f, chunks)


def find_mobile_asset_zip(vd):
    zip_start = None
    for s, l, t, _ in vd.chunks:
        if t == 1 and l >= 1024 * 1024:
            vd.seek(s)
            head = vd.read(min(4 * 1024 * 1024, l))
            p = head.find(b"PK\x03\x04")
            if p >= 0:
                zip_start = s + p
                break
    assert zip_start is not None, "Could not locate MobileAsset ZIP start in SharedSupport.dmg"

    last_big_end = max(s + l for s, l, t, _ in vd.chunks if t == 1 and l >= 1024 * 1024)
    scan_len = min(32 * 1024 * 1024, last_big_end - zip_start)
    vd.seek(last_big_end - scan_len)
    tail = vd.read(scan_len)
    e = tail.rfind(b"PK\x05\x06")
    assert e >= 0, "Could not locate MobileAsset ZIP EOCD in SharedSupport.dmg"
    comment_len = struct.unpack("<H", tail[e + 20:e + 22])[0]
    zip_end = (last_big_end - scan_len) + e + 22 + comment_len
    return SliceFile(vd, zip_start, zip_end - zip_start)


def extract_bxdiff50_pbzx(src, dst_path):
    hdr = src.read(60)
    magic = hdr[:8]
    assert magic == b"BXDIFF50", f"Expected BXDIFF50, got {magic!r}"
    src_size, dst_size, ctrl_len, extra_len = struct.unpack("<QQQQ", hdr[8:40])
    expected_sha1 = hdr[40:60]
    assert src_size == 0 and ctrl_len == 0, f"Unexpected non-empty diff: src_size={src_size}, ctrl_len={ctrl_len}"

    pbzx_magic = src.read(4)
    assert pbzx_magic == b"pbzx", f"Expected pbzx, got {pbzx_magic!r}"
    _flags = struct.unpack(">Q", src.read(8))[0]

    remaining = extra_len - 12
    sha1 = hashlib.sha1()
    written = 0
    with open(dst_path, "wb") as out:
        while remaining > 0:
            chunk_hdr = src.read(16)
            assert len(chunk_hdr) == 16, "Truncated pbzx chunk header"
            remaining -= 16
            uncomp_len, comp_len = struct.unpack(">QQ", chunk_hdr)
            data = src.read(comp_len)
            assert len(data) == comp_len, "Truncated pbzx chunk data"
            remaining -= comp_len
            if comp_len == uncomp_len and not data.startswith(b"\xfd7zXZ\x00"):
                chunk = data
            else:
                chunk = lzma.decompress(data)
            assert len(chunk) == uncomp_len, f"Chunk size mismatch: {len(chunk)} != {uncomp_len}"
            out.write(chunk)
            sha1.update(chunk)
            written += len(chunk)

    assert written == dst_size, f"Total size mismatch: {written} != {dst_size}"
    if sha1.digest() != expected_sha1:
        print(
            f"Note: SHA-1 header field ({expected_sha1.hex()}) != output SHA-1 ({sha1.hexdigest()})",
            file=sys.stderr,
        )
    print(f"Extracted {written} bytes to {dst_path}")


def main():
    pkg_path, out_path = sys.argv[1], sys.argv[2]
    with open(pkg_path, "rb") as f:
        dmg_start, dmg_size = find_shared_support_in_xar(f)
        vd = open_shared_support_hfs(f, dmg_start, dmg_size)
        zslice = find_mobile_asset_zip(vd)
        zf = zipfile.ZipFile(zslice)
        target = "AssetData/payloadv2/basesystem_patches/x86_64BaseSystem.dmg"
        info = zf.getinfo(target)
        assert info.compress_type == 0, f"Expected stored ZIP entry, got {info.compress_type}"
        zslice.seek(info.header_offset)
        lh = zslice.read(30)
        fn_len, ex_len = struct.unpack("<HH", lh[26:30])
        data_off = info.header_offset + 30 + fn_len + ex_len
        entry_slice = SliceFile(zslice, data_off, info.file_size)
        extract_bxdiff50_pbzx(entry_slice, out_path)


if __name__ == "__main__":
    main()
