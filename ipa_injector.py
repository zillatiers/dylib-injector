#!/usr/bin/env python3
"""ipa_injector.py

Self-contained iOS .ipa dylib injector.

What it does:
  - Unzips an .ipa.
  - Finds Payload/*.app/<CFBundleExecutable>.
  - Adds an LC_LOAD_DYLIB (or LC_LOAD_WEAK_DYLIB) Mach-O load command to
    every architecture slice in the executable, using existing header slack.
  - Copies a .dylib into the .app bundle (default: Frameworks/).
  - Removes stale _CodeSignature/SC_Info.
  - Re-zips an .ipa.
  - Optional macOS re-signing with codesign (--sign-identity).

No third-party Python packages are required.

Pure-Python injection does not create an Apple signature. Re-sign the output
on macOS with codesign, ldid, or zsign before installation.
"""

from __future__ import annotations

import argparse
import os
import plistlib
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple

# Mach-O magic values. Numeric values as interpreted with matching endianness.
MH_MAGIC = 0xFEEDFACE
MH_CIGAM = 0xCEFAEDFE
MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE

MACH_MAGICS = {MH_MAGIC, MH_CIGAM, MH_MAGIC_64, MH_CIGAM_64}
MACH64_MAGICS = {MH_MAGIC_64, MH_CIGAM_64}

FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
FAT_CIGAM_64 = 0xBFBAFECA
FAT_MAGICS = {FAT_MAGIC, FAT_CIGAM, FAT_MAGIC_64, FAT_CIGAM_64}
FAT64_MAGICS = {FAT_MAGIC_64, FAT_CIGAM_64}
FAT_CIGAM_MAGICS = {FAT_CIGAM, FAT_CIGAM_64}

# Load commands.
LC_SEGMENT = 0x01
LC_SYMTAB = 0x02
LC_DYSYMTAB = 0x0B
LC_LOAD_DYLIB = 0x0C
LC_ID_DYLIB = 0x0D
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x18
LC_LOAD_UPWARD_DYLIB = 0x80000023

DYLIB_COMMAND_SIZE = 24
ALIGN = 8
VERSION_1_0_0 = 0x00010000


class InjectorError(Exception):
    """Raised for malformed IPAs, Mach-O files, or injection failure."""


def _read_u32(buf: bytes, off: int, endian: str) -> int:
    if off < 0 or off + 4 > len(buf):
        raise InjectorError(f"short read at offset {off}")
    return struct.unpack_from(endian + "I", buf, off)[0]


def _read_u64(buf: bytes, off: int, endian: str) -> int:
    if off < 0 or off + 8 > len(buf):
        raise InjectorError(f"short read at offset {off}")
    return struct.unpack_from(endian + "Q", buf, off)[0]


def _pack_u32_into(buf: bytearray, off: int, value: int, endian: str) -> None:
    struct.pack_into(endian + "I", buf, off, value & 0xFFFFFFFF)


def _macho_magic(buf: bytes, base: int = 0) -> Tuple[str, int, bool]:
    if len(buf) - base < 4:
        raise InjectorError("file too short to be Mach-O")
    le = _read_u32(buf, base, "<")
    be = _read_u32(buf, base, ">")
    if le in (MH_MAGIC, MH_MAGIC_64):
        return "<", le, le in MACH64_MAGICS
    if le in (MH_CIGAM, MH_CIGAM_64):
        return ">", le, le in MACH64_MAGICS
    if be in (MH_MAGIC, MH_MAGIC_64):
        return ">", be, be in MACH64_MAGICS
    if be in (MH_CIGAM, MH_CIGAM_64):
        return "<", be, be in MACH64_MAGICS
    raise InjectorError("not a Mach-O object")


def _fat_magic(buf: bytes) -> Optional[int]:
    if len(buf) < 8:
        return None
    magic_be = struct.unpack_from(">I", buf, 0)[0]
    if magic_be in FAT_MAGICS:
        return magic_be
    magic_le = struct.unpack_from("<I", buf, 0)[0]
    if magic_le in FAT_MAGICS:
        return magic_le
    return None


def _iter_fat_archs(buf: bytes, magic: int) -> List[Tuple[int, int]]:
    """Return (slice_offset, slice_size) for each fat architecture."""
    endian = "<" if magic in FAT_CIGAM_MAGICS else ">"
    nfat_arch = struct.unpack_from(endian + "I", buf, 4)[0]
    is_fat64 = magic in FAT64_MAGICS
    record_size = 32 if is_fat64 else 20
    header_size = 8
    archs: List[Tuple[int, int]] = []

    if header_size + nfat_arch * record_size > len(buf):
        raise InjectorError("truncated fat header")

    for i in range(nfat_arch):
        off = header_size + i * record_size
        # cputype, cpusubtype, offset, size, align, [reserved]
        if is_fat64:
            offset = struct.unpack_from(endian + "Q", buf, off + 8)[0]
            size = struct.unpack_from(endian + "Q", buf, off + 16)[0]
        else:
            offset = struct.unpack_from(endian + "I", buf, off + 8)[0]
            size = struct.unpack_from(endian + "I", buf, off + 12)[0]
        if offset + size > len(buf):
            raise InjectorError("fat arch slice out of range")
        archs.append((offset, size))

    return archs


def _build_dylib_command(load_path: str, weak: bool, endian: str) -> bytes:
    name = load_path.encode("utf-8") + b"\x00"
    cmdsize = DYLIB_COMMAND_SIZE + len(name)
    cmdsize = (cmdsize + (ALIGN - 1)) & ~(ALIGN - 1)
    cmd = LC_LOAD_WEAK_DYLIB if weak else LC_LOAD_DYLIB

    out = bytearray(cmdsize)
    _pack_u32_into(out, 0, cmd, endian)
    _pack_u32_into(out, 4, cmdsize, endian)
    _pack_u32_into(out, 8, DYLIB_COMMAND_SIZE, endian)  # name offset in command
    _pack_u32_into(out, 12, 0, endian)  # timestamp
    _pack_u32_into(out, 16, VERSION_1_0_0, endian)  # current_version
    _pack_u32_into(out, 20, VERSION_1_0_0, endian)  # compatibility_version
    out[DYLIB_COMMAND_SIZE : DYLIB_COMMAND_SIZE + len(name)] = name
    return bytes(out)


def _first_data_offset_thin(
    buf: bytes,
    base: int,
    slice_len: int,
    endian: str,
    is64: bool,
    header_size: int,
    ncmds: int,
    sizeofcmds: int,
) -> int:
    first = slice_len
    cmds_start = base + header_size
    cmd_off = cmds_start
    cmds_end = cmds_start + sizeofcmds

    for _ in range(ncmds):
        if cmd_off + 8 > len(buf):
            raise InjectorError("truncated load commands")
        cmd = _read_u32(buf, cmd_off, endian)
        cmdsize = _read_u32(buf, cmd_off + 4, endian)
        if cmdsize < 8 or cmd_off + cmdsize > cmds_end:
            raise InjectorError("invalid load command size")
        if cmdsize % 4 != 0:
            raise InjectorError("load command size not 4-byte aligned")

        if cmd == LC_SEGMENT or cmd == LC_SEGMENT_64:
            seg64 = cmd == LC_SEGMENT_64
            if is64 != seg64:
                # LC_SEGMENT vs LC_SEGMENT_64 must match binary width.
                raise InjectorError("segment load command width mismatch")

            if seg64:
                if cmdsize < 72:
                    raise InjectorError("truncated LC_SEGMENT_64")
                seg_fileoff = _read_u64(buf, cmd_off + 40, endian)
                seg_filesize = _read_u64(buf, cmd_off + 48, endian)
                nsects = _read_u32(buf, cmd_off + 64, endian)
                sect_start = cmd_off + 72
                sect_size = 80
                sect_offset_field = 48
                sect_size_field = 40
            else:
                if cmdsize < 56:
                    raise InjectorError("truncated LC_SEGMENT")
                seg_fileoff = _read_u32(buf, cmd_off + 32, endian)
                seg_filesize = _read_u32(buf, cmd_off + 36, endian)
                nsects = _read_u32(buf, cmd_off + 48, endian)
                sect_start = cmd_off + 56
                sect_size = 68
                sect_offset_field = 40
                sect_size_field = 36

            if seg_fileoff != 0 and seg_filesize != 0:
                first = min(first, seg_fileoff)

            expected = sect_start + nsects * sect_size
            if expected > cmd_off + cmdsize:
                raise InjectorError("truncated section table")
            if expected > len(buf):
                raise InjectorError("section table out of range")

            for s in range(nsects):
                s_off = sect_start + s * sect_size
                section_offset = _read_u32(buf, s_off + sect_offset_field, endian)
                section_size = _read_u32(buf, s_off + sect_size_field, endian)
                # Skip S_ZEROFILL/S_GB_ZEROFILL-ish empty or offset-0 sections.
                if section_offset != 0 and section_size != 0:
                    first = min(first, section_offset)

        cmd_off += cmdsize

    return first


def _inject_thin_macho(
    data: bytes,
    load_path: str,
    weak: bool = False,
    slice_len: Optional[int] = None,
) -> bytes:
    """Inject LC_LOAD_DYLIB into one thin Mach-O slice using header slack."""
    endian, _magic, is64 = _macho_magic(data, 0)
    header_size = 32 if is64 else 28
    if len(data) < header_size:
        raise InjectorError("truncated Mach-O header")

    ncmds = _read_u32(data, 16, endian)
    sizeofcmds = _read_u32(data, 20, endian)
    cmds_start = header_size
    cmds_end = cmds_start + sizeofcmds
    if cmds_end > len(data):
        raise InjectorError("load commands extend past end of file")

    actual_slice_len = len(data) if slice_len is None else slice_len
    first_data = _first_data_offset_thin(
        data, 0, actual_slice_len, endian, is64, header_size, ncmds, sizeofcmds
    )

    command = _build_dylib_command(load_path, weak, endian)
    new_cmdsize = len(command)
    used = header_size + sizeofcmds
    available = first_data - used
    if available < new_cmdsize:
        raise InjectorError(
            f"no header slack for LC_LOAD_DYLIB ({available} bytes free, {new_cmdsize} needed); "
            "rebuild the Mach-O with more header padding or use optool/insert_dylib/LIEF first"
        )

    out = bytearray(data)
    insert_at = cmds_end
    # Overwrite existing zero padding; do not shift file data or break offsets.
    out[insert_at : insert_at + new_cmdsize] = command
    _pack_u32_into(out, 16, ncmds + 1, endian)
    _pack_u32_into(out, 20, sizeofcmds + new_cmdsize, endian)
    return bytes(out)


def inject_dylib_macho(data: bytes, load_path: str, weak: bool = False) -> bytes:
    """Inject LC_LOAD_DYLIB into thin or fat Mach-O data. Returns same-length bytes."""
    fat_magic = _fat_magic(data)
    if fat_magic is not None:
        archs = _iter_fat_archs(data, fat_magic)
        if not archs:
            raise InjectorError("fat Mach-O has no architectures")
        out = bytearray(data)
        for offset, size in archs:
            slice_bytes = bytes(out[offset : offset + size])
            injected = _inject_thin_macho(slice_bytes, load_path, weak=weak, slice_len=size)
            if len(injected) != size:
                raise InjectorError("internal error: slice size changed")
            out[offset : offset + size] = injected
        return bytes(out)

    return _inject_thin_macho(data, load_path, weak=weak)


def _safe_zip_name(name: str) -> bool:
    if not name or name.startswith("/") or name.startswith("\\"):
        return False
    parts = name.replace("\\", "/").split("/")
    return ".." not in parts


def _find_app_root_zip(zin: zipfile.ZipFile) -> str:
    names = zin.namelist()
    infos = [n for n in names if _safe_zip_name(n) and n.endswith("/Info.plist")]
    payload_infos = [
        n
        for n in infos
        if n.startswith("Payload/")
        and n.count("/") == 2
        and ".app/" in n
    ]
    candidates = payload_infos or [n for n in infos if ".app/" in n]
    if not candidates:
        raise InjectorError("no Payload/*.app/Info.plist found in IPA")
    info_name = sorted(candidates, key=len)[0]
    app_root = info_name.rsplit("/", 1)[0] + "/"
    return app_root


def _clean_dest_dir(dest_dir: str) -> str:
    d = dest_dir.strip().strip("/").replace("\\", "/")
    if d in ("", "."):
        return ""
    if d.startswith("/") or d.startswith("..") or "/../" in d or d == "..":
        raise InjectorError(f"unsafe destination directory: {dest_dir!r}")
    return d


def _is_stale_signature(name: str, app_root: str, keep_signature: bool) -> bool:
    if keep_signature:
        return False
    if name == app_root + "_CodeSignature" or name.startswith(app_root + "_CodeSignature/"):
        return True
    if name == app_root + "SC_Info" or name.startswith(app_root + "SC_Info/"):
        return True
    return False


def _zip_info_copy(src: zipfile.ZipInfo, filename: Optional[str] = None) -> zipfile.ZipInfo:
    dst = zipfile.ZipInfo(filename or src.filename, date_time=src.date_time)
    dst.compress_type = src.compress_type
    dst.comment = src.comment
    dst.extra = src.extra
    dst.internal_attr = src.internal_attr
    dst.external_attr = src.external_attr
    dst.create_system = src.create_system
    dst.create_version = src.create_version
    dst.extract_version = src.extract_version
    dst.flag_bits = src.flag_bits
    return dst


def inject_ipa(
    input_ipa: os.PathLike[str] | str,
    dylib_source: Optional[os.PathLike[str] | str],
    output_ipa: os.PathLike[str] | str,
    *,
    load_path: Optional[str] = None,
    dest_dir: str = "Frameworks",
    dest_name: Optional[str] = None,
    weak: bool = False,
    copy_dylib: bool = True,
    keep_signature: bool = False,
) -> Dict[str, str]:
    input_ipa = str(input_ipa)
    output_ipa = str(output_ipa)
    dest_dir_clean = _clean_dest_dir(dest_dir)

    dylib_bytes: Optional[bytes] = None
    if copy_dylib:
        if dylib_source is None:
            raise InjectorError("dylib source is required unless copy_dylib=False")
        source_path = Path(dylib_source)
        if not source_path.is_file():
            raise InjectorError(f"dylib not found: {source_path}")
        dylib_bytes = source_path.read_bytes()
        source_name = source_path.name
    else:
        source_name = os.path.basename(str(dylib_source or "injected.dylib")) or "injected.dylib"

    target_name = dest_name or source_name
    if target_name.startswith("/") or ".." in target_name.replace("\\", "/").split("/"):
        raise InjectorError(f"unsafe dylib name: {target_name!r}")

    with zipfile.ZipFile(input_ipa, "r") as zin:
        app_root = _find_app_root_zip(zin)
        info_name = app_root + "Info.plist"
        try:
            info_data = zin.read(info_name)
        except KeyError as e:
            raise InjectorError(f"missing {info_name}") from e

        try:
            info_plist = plistlib.loads(info_data)
        except Exception as e:
            raise InjectorError(f"cannot parse {info_name}: {e}") from e

        executable_name = info_plist.get("CFBundleExecutable")
        if not isinstance(executable_name, str) or not executable_name:
            raise InjectorError("Info.plist has no CFBundleExecutable")
        if executable_name.startswith("/") or ".." in executable_name.split("/"):
            raise InjectorError(f"unsafe CFBundleExecutable: {executable_name!r}")

        exe_zip_name = app_root + executable_name
        try:
            original_exe = zin.read(exe_zip_name)
        except KeyError as e:
            raise InjectorError(f"missing executable {exe_zip_name}") from e

        if copy_dylib:
            rel_dest = (dest_dir_clean + "/" + target_name) if dest_dir_clean else target_name
            target_zip_name = app_root + rel_dest
            effective_load_path = load_path or (
                "@executable_path/" + rel_dest
            )
        else:
            rel_dest = ""
            target_zip_name = ""
            if load_path is None:
                if str(dylib_source).startswith("@"):
                    effective_load_path = str(dylib_source)
                else:
                    rel = (dest_dir_clean + "/" + target_name) if dest_dir_clean else target_name
                    effective_load_path = "@executable_path/" + rel
            else:
                effective_load_path = load_path

        injected_exe = inject_dylib_macho(original_exe, effective_load_path, weak=weak)

        infos = zin.infolist()
        names = {i.filename for i in infos}

        output_parent = Path(output_ipa).parent
        output_parent.mkdir(parents=True, exist_ok=True)

        with zipfile.ZipFile(output_ipa, "w", compression=zipfile.ZIP_DEFLATED) as zout:
            for info in infos:
                name = info.filename
                if not _safe_zip_name(name):
                    raise InjectorError(f"unsafe zip entry name: {name!r}")
                if _is_stale_signature(name, app_root, keep_signature):
                    continue
                if copy_dylib and name == target_zip_name:
                    continue
                if name == exe_zip_name:
                    data = injected_exe
                    out_info = _zip_info_copy(info)
                    # Preserve executable bit, force owner rwx + group/other rx.
                    mode = (info.external_attr >> 16) & 0o7777
                    out_info.external_attr = ((mode | 0o755) & 0o7777 | 0o100000) << 16
                    zout.writestr(out_info, data, compress_type=info.compress_type)
                    continue
                if name.endswith("/"):
                    out_info = _zip_info_copy(info)
                    zout.writestr(out_info, b"", compress_type=info.compress_type)
                    continue
                with zin.open(info, "r") as src:
                    data = src.read()
                out_info = _zip_info_copy(info)
                zout.writestr(out_info, data, compress_type=info.compress_type)

            if copy_dylib:
                assert dylib_bytes is not None
                di = zipfile.ZipInfo(target_zip_name)
                di.date_time = (1980, 1, 1, 0, 0, 0)
                di.compress_type = zipfile.ZIP_DEFLATED
                di.create_system = 3
                di.external_attr = 0o100755 << 16
                zout.writestr(di, dylib_bytes)

    return {
        "app_root": app_root,
        "executable": exe_zip_name,
        "load_path": effective_load_path,
        "dylib_target": target_zip_name,
        "output_ipa": output_ipa,
    }


def _make_ipa_from_dir(source_dir: os.PathLike[str] | str, output_ipa: os.PathLike[str] | str) -> None:
    source = Path(source_dir)
    output = Path(output_ipa)
    output.parent.mkdir(parents=True, exist_ok=True)

    entries: List[Path] = []
    for root, dirs, files in os.walk(source):
        dirs.sort()
        files.sort()
        root_path = Path(root)
        for d in dirs:
            entries.append(root_path / d)
        for f in files:
            entries.append(root_path / f)

    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as z:
        for path in entries:
            rel = path.relative_to(source).as_posix()
            st = path.lstat()
            zi = zipfile.ZipInfo(rel + ("/" if path.is_dir() and not path.is_symlink() else ""))
            zi.create_system = 3
            zi.external_attr = (stat.S_IMODE(st.st_mode) | (stat.S_IFMT(st.st_mode))) << 16
            if path.is_symlink():
                link_target = os.readlink(path)
                if isinstance(link_target, bytes):
                    data = link_target
                else:
                    data = link_target.encode("utf-8")
                zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                zi.compress_type = zipfile.ZIP_STORED
                z.writestr(zi, data)
            elif path.is_dir():
                zi.compress_type = zipfile.ZIP_STORED
                z.writestr(zi, b"")
            else:
                zi.compress_type = zipfile.ZIP_DEFLATED
                with open(path, "rb") as f:
                    z.writestr(zi, f.read())


def _find_app_root_disk(source_dir: Path) -> Path:
    payload = source_dir / "Payload"
    roots: List[Path] = []
    if payload.is_dir():
        roots.extend(p for p in payload.glob("*.app") if p.is_dir())
    if not roots:
        roots.extend(p.parent for p in source_dir.rglob("Info.plist") if p.parent.suffix == ".app")
    if not roots:
        raise InjectorError("no .app with Info.plist found after extraction")
    return sorted(roots, key=lambda p: len(str(p)))[0]


def resign_ipa_macos(
    ipa_path: os.PathLike[str] | str,
    identity: str,
    *,
    entitlements: Optional[str] = None,
    provisioning_profile: Optional[str] = None,
) -> None:
    """Re-sign in place on macOS using codesign. Requires a valid identity."""
    if sys.platform != "darwin":
        raise InjectorError("--sign-identity requires macOS codesign")
    if shutil.which("codesign") is None:
        raise InjectorError("codesign not found")

    ipa_path = str(ipa_path)
    with tempfile.TemporaryDirectory(prefix="ipa-injector-") as td:
        tmp = Path(td)
        # ditto preserves symlinks, permissions, and resource metadata on macOS.
        subprocess.run(["ditto", "-x", "-k", ipa_path, str(tmp)], check=True)
        app = _find_app_root_disk(tmp)
        codesign_path = app / "_CodeSignature"
        if codesign_path.exists():
            shutil.rmtree(codesign_path, ignore_errors=True)
        if provisioning_profile:
            shutil.copy2(provisioning_profile, app / "embedded.mobileprovision")

        cmd = ["codesign", "--force", "--deep", "--sign", identity, str(app)]
        if entitlements:
            cmd.extend(["--entitlements", entitlements])
        subprocess.run(cmd, check=True)

        signed_out = tmp / "signed.ipa"
        _make_ipa_from_dir(tmp, signed_out)
        shutil.copy2(signed_out, ipa_path)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ipa_injector.py",
        description="Inject a dylib into an iOS .ipa (pure Python Mach-O LC_LOAD_DYLIB injector).",
    )
    parser.add_argument("input_ipa", help="source .ipa")
    parser.add_argument(
        "dylib",
        help="path to .dylib to inject; with --no-copy, a load path like @executable_path/Frameworks/foo.dylib",
    )
    parser.add_argument("output_ipa", help="output .ipa")

    parser.add_argument(
        "--load-path",
        default=None,
        help="Mach-O dylib install name/load path. Default: @executable_path/Frameworks/<dylib-name>",
    )
    parser.add_argument(
        "--dest-dir",
        default="Frameworks",
        help="directory inside .app to copy dylib into. Default: Frameworks. Use '' for .app root.",
    )
    parser.add_argument("--dest-name", default=None, help="rename dylib inside .app")
    parser.add_argument(
        "--weak",
        action="store_true",
        help="use LC_LOAD_WEAK_DYLIB instead of LC_LOAD_DYLIB",
    )
    parser.add_argument(
        "--no-copy",
        action="store_true",
        help="do not copy a dylib file; only add the load command",
    )
    parser.add_argument(
        "--keep-signature",
        action="store_true",
        help="do not remove stale _CodeSignature/SC_Info. Usually leave removed.",
    )

    # Optional macOS re-signing.
    parser.add_argument("--sign-identity", default=None, help="macOS codesign identity, e.g. 'Apple Development: ...'")
    parser.add_argument("--entitlements", default=None, help="entitlements plist for codesign")
    parser.add_argument("--provisioning-profile", default=None, help="embedded.mobileprovision to install before signing")

    args = parser.parse_args(argv)

    try:
        result = inject_ipa(
            args.input_ipa,
            args.dylib,
            args.output_ipa,
            load_path=args.load_path,
            dest_dir=args.dest_dir,
            dest_name=args.dest_name,
            weak=args.weak,
            copy_dylib=not args.no_copy,
            keep_signature=args.keep_signature,
        )
        if args.sign_identity:
            resign_ipa_macos(
                args.output_ipa,
                args.sign_identity,
                entitlements=args.entitlements,
                provisioning_profile=args.provisioning_profile,
            )
    except (InjectorError, zipfile.BadZipFile, OSError, subprocess.CalledProcessError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1

    print(f"app: {result['app_root']}")
    print(f"executable: {result['executable']}")
    print(f"load-path: {result['load_path']}")
    if result["dylib_target"]:
        print(f"dylib: {result['dylib_target']}")
    print(f"output: {result['output_ipa']}")
    if args.sign_identity:
        print(f"signed: {args.sign_identity}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
