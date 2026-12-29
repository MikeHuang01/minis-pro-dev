//
//  AOJITSettingsView.swift
//  MinisApp
//
//  [T-ios-aojit] AOJIT: ahead-of-time compiled JIT translations for the Shell
//  Container. The ARM64 JIT's translations of a few guest programs were
//  recorded and assembled into the app (deps/aot, libish_aot.a); with the
//  switch on, the kernel runs that native code instead of emulating those
//  programs instruction by instruction. On by default.
//

import SwiftUI

/// The recorded build of a guest module: the AOT image linked into the app.
struct AOJITBuild: Equatable {
    /// Image file in deps/aot.
    let file: String
    /// NT_GNU_BUILD_ID of the recorded file. A file with this build-id runs
    /// fully from the image.
    let buildId: String
    /// Package the recorded file comes from.
    let package: String
    /// [T-aojit-pillow] The real file the build was recorded from, when it is
    /// not the image's `module` path: shared libraries are reached through a
    /// soname link (libz.so.1 -> libz.so.1.3.1) whose target changes with the
    /// version, and the runtime reports hits under the real path.
    var path: String? = nil
}

/// A guest module with an AOT image linked into the app. Keep in sync with
/// deps/aot/README.md.
///
/// [T-aojit-family] One image per module. The runtime (deps/ish
/// feat/aot-family-match) also lets an image serve OTHER versions of its
/// module: blocks whose code did not change are found by content and run from
/// the image, the rest is emulated. So the recorded build runs at full speed
/// and any version whose file name matches `family` gets part of the gain,
/// instead of carrying one image per version.
struct AOJITImage: Identifiable, Equatable {
    /// Short name shown as the row title.
    let name: String
    /// Guest module the image is matched against (the stable name for a
    /// shared library, e.g. its soname link).
    let module: String
    /// Programs in the Shell Container that run through that module.
    let binaries: String
    /// The build the image was recorded from.
    let build: AOJITBuild
    /// fnmatch() pattern over file names this image also serves (the image's
    /// own family pattern, written by gen.py: libz.so.1.3.1 -> "libz.so.1*").
    let family: String
    /// `apk add` spec that installs `build`, for modules the user installs
    /// themselves. nil for core packages bundled with the rootfs (musl,
    /// busybox, zlib, OpenSSL): their bundled builds are no longer in the
    /// repository, and other versions are served by family matching.
    let apkSpec: String?
    /// [T-aojit-restore] Plan B for core packages, only offered when the
    /// installed file is not in the image's family at all: put these packages
    /// back to the build bundled with the app, from the original signed Alpine
    /// packages in the app bundle (AOJITRestore/, run by restore.sh with a
    /// rollback download, a dry run and a rollback on failure).
    let restorePackages: [String]
    /// What the core package does, for the restore warning. Plain `String`:
    /// it is concatenated into the warning text, and a `LocalizedStringKey`
    /// cannot take part in string concatenation.
    let coreRole: String?
    /// Which commands get faster.
    let affects: LocalizedStringKey

    var id: String { module }
    /// Where the runtime reports the recorded build.
    var recordedPath: String { build.path ?? module }
    /// Whether this build actually links the recorded image. Kept in sync
    /// from the recording fragment by scripts/r10_sync_aojit_catalog.py.
    /// A row without a built-in image must never claim AOJIT acceleration.
    var isBuiltIn: Bool { AOJITImage.builtInImageFiles.contains(build.file) }
    /// Image files linked into this build (the recorder's catalog fragment).
    static let builtInImageFiles: Set<String> = ["aot_busybox_1.37.0-r8.S", "aot_libcrypto_3.3.2-r4.S", "aot_libjpeg_3.0.4-r0.S", "aot_libssl_3.3.2-r4.S", "aot_libwebp_1.4.0-r0.S", "aot_musl_1.2.5-r8.S", "aot_nodejs_22.23.5-r0.S", "aot_numpy_2.1.3-r0.S", "aot_pcre2_10.43-r1.S", "aot_pillow_11.0.0-r0.S", "aot_py_binascii_3.12.16-r0.S", "aot_py_blake2_3.12.16-r0.S", "aot_py_datetime_3.12.16-r0.S", "aot_py_hashlib_3.12.16-r0.S", "aot_py_json_3.12.16-r0.S", "aot_py_math_3.12.16-r0.S", "aot_py_select_3.12.16-r0.S", "aot_py_socket_3.12.16-r0.S", "aot_py_struct_3.12.16-r0.S", "aot_py_zlib_3.12.16-r0.S", "aot_python3_3.12.16-r0.S", "aot_scp_9.9_p2-r1.S", "aot_sqlite_3.48.0-r4.S", "aot_ssh_9.9_p2-r1.S", "aot_zlib_1.3.1-r2.S"]

    /// Whether a module file name belongs to this image's family.
    func servesFamily(_ fileName: String) -> Bool {
        fnmatch(family, fileName, 0) == 0
    }

    static let catalog: [AOJITImage] = [
        AOJITImage(
            name: "musl",
            module: "/lib/ld-musl-aarch64.so.1",
            binaries: "/lib/ld-musl-aarch64.so.1 (musl libc)",
            build: AOJITBuild(file: "aot_musl_1.2.5-r8.S", buildId: "384940f9110e809da953d6fbabcb31d297c217b5", package: "musl 1.2.5-r8"),
            family: "ld-musl-aarch64.so.1*",
            apkSpec: nil,
            restorePackages: ["musl", "musl-utils"],
            coreRole: "musl is the C library that almost every installed program is linked against.",
            affects: "Every dynamically linked program: the C library under git, curl, apk, python3, node and most other commands."
        ),
        AOJITImage(
            name: "BusyBox",
            module: "/bin/busybox",
            binaries: "/bin/busybox, /bin/sh",
            build: AOJITBuild(file: "aot_busybox_1.37.0-r8.S", buildId: "2f8b429ec88eacccb94c8bb23ec060ab4a028ee8", package: "busybox 1.37.0-r8"),
            family: "busybox",
            apkSpec: nil,
            restorePackages: ["busybox", "busybox-binsh", "ssl_client"],
            coreRole: "BusyBox provides /bin/sh and the basic commands (ls, cp, grep, sed and more).",
            affects: "The shell and core tools: sh scripts and loops, ls, cat, grep, sed, awk, find, sort, xargs, tar, gzip and other BusyBox commands."
        ),
        AOJITImage(
            name: "Python",
            module: "/usr/lib/libpython3.12.so.1.0",
            binaries: "/usr/bin/python3, /usr/bin/pip",
            build: AOJITBuild(file: "aot_python3_3.12.16-r0.S", buildId: "2845aa4dc27db8f860cb82bb1e733fff26a1e111", package: "python3 3.12.16-r0"),
            family: "libpython3.12.so.1*",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "python3 and pip: Python scripts, python3 -c one-liners and pip commands."
        ),
        AOJITImage(
            name: "Node.js",
            module: "/usr/bin/node",
            binaries: "/usr/bin/node, /usr/bin/npm, /usr/bin/npx",
            build: AOJITBuild(file: "aot_nodejs_22.23.5-r0.S", buildId: "75fddd4ad61eb31ca5eb9917be4217eeebc889c6", package: "nodejs 22.23.5-r0"),
            family: "node",
            apkSpec: "nodejs=22.23.5-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "node, npm and npx: JavaScript scripts and Node-based CLI tools."
        ),
        // [T-aojit-pillow] The Pillow image stack (apk add py3-pillow).
        AOJITImage(
            name: "Pillow",
            module: "/usr/lib/python3.12/site-packages/PIL/_imaging.cpython-312-aarch64-linux-musl.so",
            binaries: "PIL._imaging (python3 -c \"from PIL import Image\")",
            build: AOJITBuild(file: "aot_pillow_11.0.0-r0.S", buildId: "4c527f1dd53c539fadb6e761f32fe1c97453f94e", package: "py3-pillow 11.0.0-r0"),
            family: "_imaging.cpython-312-aarch64-linux-musl.so",
            apkSpec: "py3-pillow=11.0.0-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Image processing with Pillow: opening and decoding images, resizing, filters such as blur and sharpen, and colour conversion."
        ),
        AOJITImage(
            name: "libwebp",
            module: "/usr/lib/libwebp.so.7",
            binaries: "/usr/lib/libwebp.so.7 (Pillow's WebP support)",
            build: AOJITBuild(file: "aot_libwebp_1.4.0-r0.S", buildId: "8ef75205b20db80a13c5a7cc73c4010bf5ee4d6f", package: "libwebp 1.4.0-r0", path: "/usr/lib/libwebp.so.7.1.9"),
            family: "libwebp.so.7*",
            apkSpec: "libwebp=1.4.0-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Saving and opening WebP images with Pillow. Much of libwebp is vector code that still runs emulated, so the gain is smaller."
        ),
        AOJITImage(
            name: "libjpeg-turbo",
            module: "/usr/lib/libjpeg.so.8",
            binaries: "/usr/lib/libjpeg.so.8 (Pillow's JPEG support)",
            build: AOJITBuild(file: "aot_libjpeg_3.0.4-r0.S", buildId: "18c1b17b04d907c6774bf76263b9fa42e9408db8", package: "libjpeg-turbo 3.0.4-r0", path: "/usr/lib/libjpeg.so.8.3.2"),
            family: "libjpeg.so.8*",
            apkSpec: "libjpeg-turbo=3.0.4-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Saving and opening JPEG images with Pillow. Much of libjpeg-turbo is vector code that still runs emulated, so the gain is smaller."
        ),
        // [T-aojit-family] numpy, from the ish-arm64 AOJIT set.
        AOJITImage(
            name: "NumPy",
            module: "/usr/lib/python3.12/site-packages/numpy/_core/_multiarray_umath.cpython-312-aarch64-linux-musl.so",
            binaries: "numpy._core._multiarray_umath (python3 -c \"import numpy\")",
            build: AOJITBuild(file: "aot_numpy_2.1.3-r0.S", buildId: "04b4971c8e52a43f5c0608f64d7b13207b8c1c3e", package: "py3-numpy 2.1.3-r0"),
            family: "_multiarray_umath.cpython-312-aarch64-linux-musl.so",
            apkSpec: "py3-numpy=2.1.3-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "NumPy array operations in Python: arithmetic on arrays, reductions such as sum and mean, sorting and indexing (also under pandas and matplotlib). Linear algebra runs in OpenBLAS, which has no image."
        ),
        AOJITImage(
            name: "zlib",
            module: "/usr/lib/libz.so.1",
            binaries: "/usr/lib/libz.so.1",
            // The bundled rootfs build: every fresh install has it exactly.
            build: AOJITBuild(file: "aot_zlib_1.3.1-r2.S", buildId: "0b23d104a896ab2e7e3a8144b70175fb3ce8cbd9", package: "zlib 1.3.1-r2", path: "/usr/lib/libz.so.1.3.1"),
            family: "libz.so.1*",
            apkSpec: nil,
            restorePackages: [],
            coreRole: nil,
            affects: "Compression: PNG images, Python's zlib and gzip modules, pip unpacking packages, and other programs that use zlib."
        ),
        // [T-aojit-net] Database, TLS and PCRE2 libraries.
        AOJITImage(
            name: "SQLite",
            module: "/usr/lib/libsqlite3.so.0",
            binaries: "/usr/lib/libsqlite3.so.0 (python3 sqlite3, node:sqlite)",
            build: AOJITBuild(file: "aot_sqlite_3.48.0-r4.S", buildId: "0cd2f33152f67d2b77c8468184bbe0cef1d7e7f2", package: "sqlite-libs 3.48.0-r4", path: "/usr/lib/libsqlite3.so.0.8.6"),
            family: "libsqlite3.so.0*",
            apkSpec: "sqlite-libs=3.48.0-r4",
            restorePackages: [],
            coreRole: nil,
            affects: "SQLite databases in Python (sqlite3), Node (node:sqlite) and other programs: inserts, indexed and range queries, full-text search and JSON functions."
        ),
        AOJITImage(
            name: "OpenSSL libcrypto",
            module: "/usr/lib/libcrypto.so.3",
            binaries: "/usr/lib/libcrypto.so.3 (python3 ssl/hashlib, curl, git, node)",
            // The bundled rootfs build (apk itself links it); upgraded
            // OpenSSL builds are served by family matching.
            build: AOJITBuild(file: "aot_libcrypto_3.3.2-r4.S", buildId: "1dcac613c1f6b724c56844356ad82a8c97ff401a", package: "libcrypto3 3.3.2-r4"),
            family: "libcrypto.so.3*",
            apkSpec: nil,
            restorePackages: [],
            coreRole: nil,
            affects: "HTTPS and cryptography: TLS handshakes, certificate checks and hashing (Python hashlib and ssl, curl, git, pip, node https). Bulk AES-GCM encryption gains little."
        ),
        AOJITImage(
            name: "OpenSSL libssl",
            module: "/usr/lib/libssl.so.3",
            binaries: "/usr/lib/libssl.so.3",
            build: AOJITBuild(file: "aot_libssl_3.3.2-r4.S", buildId: "d0b98a4924a7a7dcc3f3f31dc5645db6ffd4fd9c", package: "libssl3 3.3.2-r4"),
            family: "libssl.so.3*",
            apkSpec: nil,
            restorePackages: [],
            coreRole: nil,
            affects: "The TLS protocol layer of HTTPS connections, used together with libcrypto; most of the HTTPS gain comes from libcrypto."
        ),
        AOJITImage(
            name: "PCRE2",
            module: "/usr/lib/libpcre2-8.so.0",
            binaries: "/usr/lib/libpcre2-8.so.0 (git grep -P, grep -P, rg -P)",
            build: AOJITBuild(file: "aot_pcre2_10.43-r1.S", buildId: "670947d4acae16869d787c05238433d38333e1a1", package: "pcre2 10.43-r1", path: "/usr/lib/libpcre2-8.so.0.12.0"),
            family: "libpcre2-8.so.0*",
            apkSpec: "pcre2=10.43-r1",
            restorePackages: [],
            coreRole: nil,
            affects: "Only searches that ask for PCRE regular expressions explicitly: git grep -P, GNU grep -P and rg -P / --pcre2. ripgrep's default search does not use PCRE2 and does not benefit, and neither does jq (it uses another regex library)."
        ),
        // [T-aojit-batch2] SSH and Python's lib-dynload modules, picked from
        // the shell usage reports (ssh/scp and python3 -c are the most
        // frequent commands) and recorded by ish-arm64. ripgrep and _ssl were
        // recorded too but dropped after measuring on an iPhone 11: rg gained
        // ~5% for 22 MB, _ssl 1% (the handshake runs in libcrypto).
        AOJITImage(
            name: "OpenSSH ssh",
            module: "/usr/bin/ssh",
            binaries: "/usr/bin/ssh (also under scp, sftp, rsync and git over SSH)",
            build: AOJITBuild(file: "aot_ssh_9.9_p2-r1.S", buildId: "33af3e0eafe4766f4d33ae4eb16c8ea713be19e4", package: "openssh-client-default 9.9_p2-r1"),
            family: "ssh",
            apkSpec: "openssh-client-default=9.9_p2-r1",
            restorePackages: [],
            coreRole: nil,
            affects: "ssh logins and remote commands, and every tool that connects through ssh: scp, sftp, rsync and git over SSH. Each new connection's handshake gets faster; the encryption of the data itself runs in libcrypto."
        ),
        AOJITImage(
            name: "OpenSSH scp",
            module: "/usr/bin/scp",
            binaries: "/usr/bin/scp",
            build: AOJITBuild(file: "aot_scp_9.9_p2-r1.S", buildId: "cbc5234e3d96db92e8acd726e6743ec76b66e03d", package: "openssh-client-common 9.9_p2-r1"),
            family: "scp",
            apkSpec: "openssh-client-common=9.9_p2-r1",
            restorePackages: [],
            coreRole: nil,
            affects: "Copying files with scp. Most of the gain comes from the ssh connection scp opens, which has its own image."
        ),
        AOJITImage(
            name: "Python json",
            module: "/usr/lib/python3.12/lib-dynload/_json.cpython-312-aarch64-linux-musl.so",
            binaries: "_json (import json)",
            build: AOJITBuild(file: "aot_py_json_3.12.16-r0.S", buildId: "12cee56865fb4afcc00f1e63be9f36e948488bd2", package: "python3 3.12.16-r0"),
            family: "_json.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "json.loads and json.dumps in Python scripts and python3 -c one-liners."
        ),
        AOJITImage(
            name: "Python hashlib",
            module: "/usr/lib/python3.12/lib-dynload/_hashlib.cpython-312-aarch64-linux-musl.so",
            binaries: "_hashlib (import hashlib)",
            build: AOJITBuild(file: "aot_py_hashlib_3.12.16-r0.S", buildId: "04dff23fff61f99ac22c4108fc8f70568f143e9d", package: "python3 3.12.16-r0"),
            family: "_hashlib.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "hashlib digests such as sha256 and md5 in Python; the hashing itself runs in libcrypto."
        ),
        AOJITImage(
            name: "Python blake2",
            module: "/usr/lib/python3.12/lib-dynload/_blake2.cpython-312-aarch64-linux-musl.so",
            binaries: "_blake2 (hashlib.blake2b / blake2s)",
            build: AOJITBuild(file: "aot_py_blake2_3.12.16-r0.S", buildId: "03d10fff74925418d8c4906ca19770360950ed03", package: "python3 3.12.16-r0"),
            family: "_blake2.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "hashlib.blake2b and hashlib.blake2s in Python."
        ),
        AOJITImage(
            name: "Python struct",
            module: "/usr/lib/python3.12/lib-dynload/_struct.cpython-312-aarch64-linux-musl.so",
            binaries: "_struct (import struct)",
            build: AOJITBuild(file: "aot_py_struct_3.12.16-r0.S", buildId: "ecbcff3097cc4dd5979c23c48a984a2d0fd30140", package: "python3 3.12.16-r0"),
            family: "_struct.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "struct.pack and struct.unpack: reading and writing binary data in Python."
        ),
        AOJITImage(
            name: "Python datetime",
            module: "/usr/lib/python3.12/lib-dynload/_datetime.cpython-312-aarch64-linux-musl.so",
            binaries: "_datetime (import datetime)",
            build: AOJITBuild(file: "aot_py_datetime_3.12.16-r0.S", buildId: "fcd4442d8c5e41cb71112640a189e7c280db9377", package: "python3 3.12.16-r0"),
            family: "_datetime.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Date and time parsing, formatting and arithmetic with Python's datetime."
        ),
        AOJITImage(
            name: "Python binascii",
            module: "/usr/lib/python3.12/lib-dynload/binascii.cpython-312-aarch64-linux-musl.so",
            binaries: "binascii (import base64, binascii)",
            build: AOJITBuild(file: "aot_py_binascii_3.12.16-r0.S", buildId: "7072c03062e91be10b95a26d5a47b7b439b2d8a9", package: "python3 3.12.16-r0"),
            family: "binascii.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Base64, hex and CRC conversions in Python (base64 and binascii)."
        ),
        AOJITImage(
            name: "Python math",
            module: "/usr/lib/python3.12/lib-dynload/math.cpython-312-aarch64-linux-musl.so",
            binaries: "math (import math)",
            build: AOJITBuild(file: "aot_py_math_3.12.16-r0.S", buildId: "31ed699ffa119d5a25859a07b52c3d96770df3c7", package: "python3 3.12.16-r0"),
            family: "math.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Python's math module."
        ),
        AOJITImage(
            name: "Python zlib",
            module: "/usr/lib/python3.12/lib-dynload/zlib.cpython-312-aarch64-linux-musl.so",
            binaries: "zlib (import zlib, gzip, zipfile)",
            build: AOJITBuild(file: "aot_py_zlib_3.12.16-r0.S", buildId: "90b5288013235ec78c00dd519d77053f613995e3", package: "python3 3.12.16-r0"),
            family: "zlib.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Compression in Python (zlib, gzip, zipfile); the compression itself runs in libz."
        ),
        AOJITImage(
            name: "Python socket",
            module: "/usr/lib/python3.12/lib-dynload/_socket.cpython-312-aarch64-linux-musl.so",
            binaries: "_socket (import socket)",
            build: AOJITBuild(file: "aot_py_socket_3.12.16-r0.S", buildId: "f8ed76b8a5d6e84dac715cb934b26dc2caa28a88", package: "python3 3.12.16-r0"),
            family: "_socket.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Network connections in Python: sockets, urllib, http.client and requests."
        ),
        AOJITImage(
            name: "Python select",
            module: "/usr/lib/python3.12/lib-dynload/select.cpython-312-aarch64-linux-musl.so",
            binaries: "select (import select)",
            build: AOJITBuild(file: "aot_py_select_3.12.16-r0.S", buildId: "fd5415e308662b00a8e8426432c97de619fda99d", package: "python3 3.12.16-r0"),
            family: "select.cpython-312-aarch64-linux-musl.so",
            apkSpec: "python3=3.12.16-r0",
            restorePackages: [],
            coreRole: nil,
            affects: "Waiting on sockets and pipes in Python: subprocess, selectors and asyncio."
        ),
    ]
}

/// How the file in the container relates to the image.
enum AOJITModuleState: Equatable {
    case checking
    /// The recorded build: runs fully from the image.
    case matched(AOJITBuild)
    /// [T-aojit-family] Another version of the module (its file name is in
    /// the image's family): unchanged code runs from the image, the rest is
    /// emulated. `file` is the real file found, e.g. libz.so.1.3.2.
    case family(file: String)
    case notInstalled
    /// Not in the family at all: runs without AOJIT.
    case mismatch(found: String?)
}

/// Reads ELF build-ids straight from the rootfs data directory (host side,
/// no guest process), so the check works with the kernel idle.
enum AOJITModuleProbe {
    static func state(for image: AOJITImage) -> AOJITModuleState {
        let root = RootfsManager.shared.dataPath
        var path = image.module
        // [T-aojit-pillow] fakefs keeps a symlink as a small file holding its
        // target, so a soname link (libz.so.1 -> libz.so.1.3.1) is followed
        // here by hand.
        for _ in 0..<4 {
            let url = root.appendingPathComponent(String(path.dropFirst()))
            guard let handle = try? FileHandle(forReadingFrom: url) else { return .notInstalled }
            // Program headers and the note segment sit near the start of the file.
            let head = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
            try? handle.close()
            guard !head.isEmpty else { return .notInstalled }
            if let next = linkTarget(head, from: path) { path = next; continue }
            return match(buildId(inELF: head), file: (path as NSString).lastPathComponent, in: image)
        }
        return .mismatch(found: nil)
    }

    /// The target of a fakefs symlink stored as file content, resolved against
    /// the link's directory; nil for anything that is not such a link.
    static func linkTarget(_ d: Data, from path: String) -> String? {
        guard d.count < 1024, !d.starts(with: [0x7f, 0x45, 0x4c, 0x46]),
              let text = String(data: d, encoding: .utf8),
              !text.isEmpty, !text.contains("\0"), !text.contains("\n") else { return nil }
        if text.hasPrefix("/") { return text }
        let dir = (path as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent(text)
    }

    /// The runtime's rule (deps/ish jit.c): the recorded build-id first, else
    /// the family pattern over the module's file name.
    static func match(_ found: String?, file: String, in image: AOJITImage) -> AOJITModuleState {
        if let found, found == image.build.buildId { return .matched(image.build) }
        if image.servesFamily(file) { return .family(file: file) }
        return .mismatch(found: found)
    }

    /// NT_GNU_BUILD_ID from the PT_NOTE segments of a 64-bit little-endian ELF.
    static func buildId(inELF d: Data) -> String? {
        let b = [UInt8](d)
        guard b.count >= 64, b[0] == 0x7f, b[1] == 0x45, b[2] == 0x4c, b[3] == 0x46, b[4] == 2 else { return nil }
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 4 <= b.count ? (0..<4).reduce(0) { $0 | Int(b[o + $1]) << (8 * $1) } : 0 }
        func u64(_ o: Int) -> Int { o + 8 <= b.count ? (0..<8).reduce(0) { $0 | Int(b[o + $1]) << (8 * $1) } : 0 }
        let phoff = u64(0x20), phentsize = u16(0x36), phnum = u16(0x38)
        for i in 0..<phnum {
            let ph = phoff + i * phentsize
            guard u32(ph) == 4 else { continue }  // PT_NOTE
            var off = u64(ph + 8)
            let end = off + u64(ph + 32)
            while off + 12 <= min(end, b.count) {
                let namesz = u32(off), descsz = u32(off + 4), type = u32(off + 8)
                let desc = off + 12 + ((namesz + 3) & ~3)
                if type == 3, namesz == 4, desc + descsz <= b.count,
                   b[off + 12] == 0x47, b[off + 13] == 0x4e, b[off + 14] == 0x55 {  // "GNU"
                    return b[desc..<(desc + descsz)].map { String(format: "%02x", $0) }.joined()
                }
                off = desc + ((descsz + 3) & ~3)
            }
        }
        return nil
    }
}

/// The package database and AOJIT image coverage answer different questions.
/// An APK may already be installed at a newer version while its ELF build-id
/// only has family (partial) coverage; additions-only `apk add` must not be
/// presented as a valid repair in that case.
enum AOJITPackageProbe {
    static func packageName(from spec: String) -> String {
        String(spec.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
    }

    static func installedVersions(in text: String) -> [String: String] {
        var result: [String: String] = [:]
        var package: String?
        var version: String?
        func commit() {
            if let package, let version { result[package] = version }
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("P:") {
                commit()
                package = String(line.dropFirst(2))
                version = nil
            } else if line.hasPrefix("V:") {
                version = String(line.dropFirst(2))
            }
        }
        commit()
        return result
    }

    static func installedVersions(root: URL = RootfsManager.shared.dataPath) -> [String: String] {
        let database = root.appendingPathComponent("lib/apk/db/installed")
        guard let text = try? String(contentsOf: database, encoding: .utf8) else { return [:] }
        return installedVersions(in: text)
    }
}

/// Per-module line of the runtime's report: images accepted / rejected and
/// blocks / AOT hits / of which moved (see jit_describe in deps/ish).
struct AOJITRuntimeStatus {
    struct Coverage: Equatable {
        var blocks = 0
        /// Blocks installed from an image.
        var hits = 0
        /// Of those, found by content in another version (family matching).
        var moved = 0
    }
    var rejected: Set<String> = []
    var accepted: Set<String> = []
    var hits: [String: Coverage] = [:]
    var abi: String?
    var imageCount: Int?
    var hasReport = false
    var awaitingTranslation = false
    var registered: Set<String> = []
    var registeredCount: Int?

    func isAccepted(_ image: AOJITImage) -> Bool {
        !awaitingTranslation && (imageCount ?? 0) > 0 && accepted.contains(image.recordedPath)
            && !rejected.contains(image.recordedPath)
    }

    /// Totals over every module file the image serves: the recorded file and
    /// any other version in its family (reported under its own real path).
    func coverage(for image: AOJITImage) -> Coverage? {
        let rows = hits.filter { $0.key == image.recordedPath || image.servesFamily(($0.key as NSString).lastPathComponent) }
        guard !rows.isEmpty else { return nil }
        return rows.values.reduce(into: Coverage()) { $0.blocks += $1.blocks; $0.hits += $1.hits; $0.moved += $1.moved }
    }

    init(report: String) {
        let lines = report.split(separator: "\n")
        if lines.first == "mode: pending initialization" {
            // Build 27 returned only the first line. Pending is never the same
            // as zero accepted images or a failed read. Count only complete lists.
            awaitingTranslation = true
            for raw in lines.dropFirst() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("registered images: ") {
                    registeredCount = Int(line.dropFirst("registered images: ".count))
                } else if line.hasPrefix("registered /") {
                    registered.insert(String(line.dropFirst("registered ".count)))
                }
            }
            if registeredCount != registered.count {
                registeredCount = nil
                registered.removeAll()
            }
            return
        }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if parts.first == "images:" {
                hasReport = true
                if parts.count >= 4, let count = Int(parts[1]), parts[2] == "in", parts[3] == "use," {
                    imageCount = count
                }
            }
            if let r = line.range(of: "(abi ") {
                abi = String(line[r.upperBound...].prefix { $0 != ")" })
            }
            if parts.count >= 2, parts[0] == "ok" { accepted.insert(parts[1]) }
            if parts.count >= 2, parts[0].hasPrefix("rejected") { rejected.insert(parts[1]) }
            // "/path   blocks / hits / moved" (moved: family runtimes; absent before)
            if parts.count >= 4, parts[0].hasPrefix("/"), parts[2] == "/",
               let blocks = Int(parts[1]), let hit = Int(parts[3]) {
                let moved = parts.count >= 6 && parts[4] == "/" ? Int(parts[5]) ?? 0 : 0
                hits[parts[0]] = Coverage(blocks: blocks, hits: hit, moved: moved)
            }
        }
    }
}

private enum AOJITPackageRepair {
    // 参数仅来自固定目录规格和测试根目录；world 文件是现存包约束的权威依据。
    static let script = #"""
    set -u
    export LC_ALL=C
    exec 2>&1
    recorded=$1; testRoot=$2
    pkg=${recorded%%=*}; base=${recorded#*=}
    world=/etc/apk/world; db=/lib/apk/db/installed; cacheRoot=/var/cache
    # The second argument is empty in the application. The standalone test
    # executes this exact script in a private temporary root with a fake apk;
    # production requests cannot redirect package operations through UI data.
    if [ -n "$testRoot" ]; then
        case "$testRoot" in /*) ;; *) exit 20 ;; esac
        world="$testRoot/etc/apk/world"; db="$testRoot/lib/apk/db/installed"
        cacheRoot="$testRoot/var/cache"
        mkdir -p "${world%/*}" "${db%/*}" "$cacheRoot" || exit 20
    fi
    command -v apk >/dev/null && [ -r "$world" ] && [ -s "$db" ] || exit 20
    installed() {
        awk -v p="$pkg" '/^P:/ { n=substr($0,3) } /^V:/ && n==p { print substr($0,3); exit }' "$db"
    }
    have=$(installed) || exit 20
    if [ -n "$have" ]; then echo "$pkg=$have"; exit 21; fi
    # Never overwrite a real world entry, including tags, conflicts and ranges.
    pin=$(awk -v p="$pkg" '{for (i=1;i<=NF;i++) {n=$i; sub(/^!/,"",n); sub(/[@<=>~].*/,"",n); if(n==p) print $i}}' "$world") || exit 20
    if [ -n "$pin" ]; then echo "$pin"; exit 22; fi
    # 更新前只做已安装/约束的快速拒绝；用于防并发的基线必须在 apk update 后取。
    # Alpine 3.21 apk-tools 2.x: accept only a complete, numbered set of
    # additions, and require the requested package to occur exactly once.
    parse_plan() {
        printf '%s\n' "$1" | awk -v p="$pkg" '
        { sub(/\r$/, "") }
        /^\([0-9]+\/[0-9]+\) / {
            split(substr($1,2,length($1)-2),a,"/"); ++n
            if (ok || a[1]!=n || (n>1 && a[2]!=total) || NF!=4 || $2!="Installing" || seen[$3]++ || $4 !~ /^\([0-9][A-Za-z0-9.+_-]*\)$/) bad=1
            total=a[2]; version=substr($4,2,length($4)-2)
            if ($3==p) v=version
            print $3, version; next
        }
        /^OK:/ { ok=1; next }
        /^fetch / || /^$/ { next }
        { bad=1 }
        END { if (bad || !ok || !v || n!=total) exit 1; print "AOJIT-PLAN-OK", v, n }'
    }
    info_version() { printf '%s\n' "$1" | awk '$1=="AOJIT-PLAN-OK" {print $2; exit}'; }
    info_names() { printf '%s\n' "$1" | awk '$1!="AOJIT-PLAN-OK" && NF==2 {print $1"="$2}' | sort; }
    # [T-r11-aojit-plan-online] 规划阶段必须允许联网。apk-tools 2.14 的
    # --no-network 会把未缓存包标为不可用（commit.c 打印 masked in:
    # --no-network），而 $cache 是新建的空目录；所以下载前的 simulate
    # 带 --no-network 必然把 python3 及全部依赖判成 masked in（R10 图）。
    # apk update 后在线 --simulate 只求解并打印计划，不安装任何包；
    # 下载后的 live_plan 复核与最终 apk add 仍严格使用 --no-network。
    simulate() { apk add --simulate --cache-dir "$cache" --no-progress "$1" 2>&1; }
    unchanged() {
        current=$(sha256sum "$world" "$db") || return 1
        # [T-aojit-plan-diagnostics] Say WHICH file moved, not just that
        # something did. The UI previously showed only "the package plan or
        # installed database changed", which is unfalsifiable for the user and
        # for us: /etc/apk/world growing and /lib/apk/db/installed being
        # rewritten by an unrelated background install look identical from
        # outside. `sha256sum` output lists the two files separately, so a
        # field-wise compare names the one that differs.
        [ "$current" = "$snapshot" ] && return 0
        nowW=$(printf '%s\n' "$current" | awk 'NR==1{print $1}')
        nowD=$(printf '%s\n' "$current" | awk 'NR==2{print $1}')
        wasW=$(printf '%s\n' "$snapshot" | awk 'NR==1{print $1}')
        wasD=$(printf '%s\n' "$snapshot" | awk 'NR==2{print $1}')
        if [ "$nowW" != "$wasW" ]; then echo "AOJIT-CHANGED world"; fi
        if [ "$nowD" != "$wasD" ]; then echo "AOJIT-CHANGED installed-db"; fi
        return 1
    }
    requested=$recorded
    # Keep the real guest world and installed database in the solver. Only the
    # index and signed packages use a private, per-attempt cache directory.
    cache=$(mktemp -d "$cacheRoot/minis-aojit-index.XXXXXX") || exit 20
    trap 'exit 130' HUP INT TERM
    trap 'rm -rf "$cache"' EXIT
    apk update --cache-dir "$cache" --no-progress || exit 23
    # apk update 会触及 apk 状态；以刷新后的 world/db 为计划漂移基线。
    snapshot=$(sha256sum "$world" "$db") || exit 20
    if ! plan=$(simulate "$recorded"); then
        printf '%s\n' "$plan"
        unchanged || exit 27
        # 固定版本不可用时才探测同系列版本；下载后仍须通过离线完整计划校验。
        alt=$(simulate "$pkg") || { printf '%s\n' "$alt"; exit 23; }
        unchanged || exit 27
        parsed=$(parse_plan "$alt") || { printf '%s\n' "$alt"; exit 24; }
        version=$(info_version "$parsed")
        # Alpine versions may put a patch level after the numeric major.minor
        # (for example OpenSSH 9.9_p2-r0). Compare that numeric series only,
        # then accept the normal Alpine patch separators; splitting on `.` and
        # comparing the entire second field incorrectly treated 9.9_p2-r0 as
        # its own series and rejected 9.9_p2-r1.
        minor=$(printf '%s\n' "$base" | awk 'match($0, /^[0-9]+\.[0-9]+/) { print substr($0, RSTART, RLENGTH) }') || exit 20
        [ -n "$minor" ] || { echo "$pkg=$version"; exit 25; }
        case "$version" in "$minor".*|"$minor"_*|"$minor"-*) ;; *) echo "$pkg=$version"; exit 25 ;; esac
        [ "$version" != "$base" ] || exit 23
        # 记录仓库实际提供的同系列版本，最终成功信息会报告实际安装版本。
        echo "AOJIT-COMPATIBLE $pkg=$version"
        requested="$pkg=$version"
        plan=$alt
    fi
    parsed=$(parse_plan "$plan") || { printf '%s\n' "$plan"; exit 24; }
    unchanged || exit 27
    [ "$(info_version "$parsed")" = "${requested#*=}" ] || exit 24
    names=$(info_names "$parsed")
    # Download the solver-selected packages, then verify the staged package
    # set is precisely the plan. The final transaction is offline, preventing
    # 已下载的包仅按离线计划安装，防止仓库变化替换本次解算结果。
    umask 077
    backup=$(mktemp -d "$cacheRoot/minis-aojit-add.XXXXXX") || exit 20
    cp "$world" "$backup/world" && cp "$db" "$backup/installed" && printf '%s\n' "$parsed" > "$backup/plan" || exit 20
    echo "Backup: $backup"
    umask 022
    # [T-r11-aojit-fetch-out] apk fetch 的输出目录默认是当前工作目录，不是
    # --cache-dir；只有 --output/-o 才会把 .apk 写进指定目录（apk-tools
    # 2.14 app_fetch.c: outdir_fd defaults to AT_FDCWD）。R10 只加了
    # --cache-dir，包会落在 CWD，随后的离线校验仍会 masked in。这里同时给
    # --cache-dir（读私有索引）和 --output "$cache"（写包到同一 cache）。
    # --recursive 会按 world 求解并带上完整依赖图，因此下面的
    # --no-network simulate / add 都能直接从同一私有缓存读取。
    # apk fetch v2.14 resolves package names, not name=version specs. Fetch
    # the complete dependency graph by pure package name, then require the
    # cached offline plan to match the exact online plan before committing.
    safe_rc=0
    apk fetch --recursive --cache-dir "$cache" --output "$cache" --no-progress "$pkg" || safe_rc=30
    if [ "$safe_rc" -eq 0 ]; then
        unchanged || safe_rc=27
    fi
    if [ "$safe_rc" -eq 0 ]; then
        live_plan=$(apk add --simulate --cache-dir "$cache" --no-network --no-progress "$requested" 2>&1) || { printf '%s\n' "$live_plan"; safe_rc=30; }
    fi
    if [ "$safe_rc" -eq 0 ]; then
        live_parsed=$(parse_plan "$live_plan") || { printf '%s\n' "$live_plan"; safe_rc=24; }
    fi
    if [ "$safe_rc" -eq 0 ]; then
        [ "$(info_version "$live_parsed")" = "$(info_version "$parsed")" ] && [ "$(info_names "$live_parsed")" = "$names" ] || safe_rc=27
    fi
    if [ "$safe_rc" -eq 0 ]; then unchanged || safe_rc=27; fi
    if [ "$safe_rc" -eq 0 ]; then
        apk add --cache-dir "$cache" --no-network --no-progress "$requested" || safe_rc=28
    fi
    if [ "$safe_rc" -ne 0 ]; then
        # A failed safe commit may still have installed dependencies. Refuse
        # online fallback unless BOTH authoritative files are byte-identical.
        # Never fall back after any package/world/database mutation. `unchanged`
        # compares against the post-update snapshot, and backup copies are the
        # pre-transaction state; either mismatch blocks an online retry.
        unchanged || exit "$safe_rc"
        cmp -s "$world" "$backup/world" || exit "$safe_rc"
        cmp -s "$db" "$backup/installed" || exit "$safe_rc"
        echo "AOJIT-FALLBACK online add $pkg"
        apk add --no-progress "$pkg" || exit "$safe_rc"
        have=$(installed) || exit "$safe_rc"
        [ -n "$have" ] || exit "$safe_rc"
        echo "AOJIT-INSTALLED $pkg=$have"
        echo "AOJIT-FALLBACK-USED"
        exit 0
    fi
    have=$(installed) || exit 29
    [ "$have" = "${requested#*=}" ] || exit 29
    # The final package map must be exactly old + simulated, with no removed,
    # changed or extra packages. Do not infer success from apk exit 0 alone.
    awk 'FILENAME==ARGV[1] { if ($1!="AOJIT-PLAN-OK") expected[$1]=$2; next }
        /^P:/ { name=substr($0,3) }
        /^V:/ && FILENAME==ARGV[2] { if(name in expected) exit 1; expected[name]=substr($0,3) }
        /^V:/ && FILENAME==ARGV[3] { if(expected[name]!=substr($0,3)) exit 1; delete expected[name] }
        END { for (k in expected) exit 1 }' "$backup/plan" "$backup/installed" "$db" || exit 29
    awk -v wanted="$requested" 'FILENAME==ARGV[1] {for(i=1;i<=NF;i++) old[$i]++; next}
    {for(i=1;i<=NF;i++){if($i==wanted) added++; else old[$i]--}}
    END{if(added!=1)exit 1; for(k in old) if(old[k]!=0)exit 1}' "$backup/world" "$world" || exit 29
    echo "AOJIT-INSTALLED $pkg=$have"
    """#

    static func run(spec: String) -> (Int32, String) {
        // 规格来自固定目录；仓库诊断文本绝不拼进 guest 命令。
        let args = "set -- '\(spec)' ''\n"
        let result = ISHShellExecutor.executeCommandSync(args + script, timeout: 600, lineCallback: nil)
        let text = [result.output, result.errorOutput].filter { !$0.isEmpty }.joined(separator: "\n")
            .replacingOccurrences(of: "\r", with: "")
        return (result.error == .timeout ? -3 : result.exitCode, text)
    }

    /// [T-aojit-restore-bundled] Whether this build actually carries the .apk
    /// files restore.sh needs.
    ///
    /// `restore.sh` looks for `<src>/<pkg>-<version>.apk` next to itself and
    /// exits 10 when one is missing. Those files are matched by `.gitignore`'s
    /// `*.apk`, so they never reached the repository and none of the published
    /// TIPAs contain them — the directory ships with restore.sh alone. Rather
    /// than offering a button that is guaranteed to fail, the UI checks the
    /// files that this image needs and hides the action when any is absent.
    ///
    /// Checking the bundle directory listing is cheap and local; it does not
    /// touch the guest.
    static func bundledAPKsAvailable(for image: AOJITImage) -> Bool {
        guard !image.restorePackages.isEmpty,
              let dir = Bundle.main.url(forResource: "AOJITRestore", withExtension: nil),
              let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
        else { return false }
        let present = Set(names)
        return image.restorePackages.allSatisfy { pkg in
            present.contains { $0.hasPrefix(pkg + "-") && $0.hasSuffix(".apk") }
        }
    }
}

@MainActor
final class AOJITSettingsModel: ObservableObject {
    static let shared = AOJITSettingsModel()
    @Published var enabled: Bool = ISHKernel.isAOJITEnabled()
    @Published var states: [String: AOJITModuleState] = [:]
    @Published var runtime = AOJITRuntimeStatus(report: "")
    @Published private(set) var didRefresh = false
    @Published private(set) var refreshingRuntime = false
    /// [T-refresh-feedback] Bumped once per accepted "Awaiting first
    /// translation" refresh. The row's glyph answers every bump with one
    /// eased turn, so a status read that returns almost immediately still
    /// shows the tap was received instead of looking like a dead icon.
    @Published private(set) var runtimeRefreshToken = 0
    private var refreshGeneration: UInt64 = 0
    @Published var installedPackageVersions: [String: String] = [:]
    @Published var fixing: String?
    @Published var fixError: String?
    @Published var fixNotice: String?
    @Published var resultModule: String?

    func setEnabled(_ on: Bool) {
        ISHKernel.setAOJITEnabled(on)
        enabled = on
        if on { refresh() }
    }

    func refresh() {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        refreshingRuntime = false
        didRefresh = false
        states = [:]
        Task.detached(priority: .userInitiated) {
            let result = Dictionary(uniqueKeysWithValues: AOJITImage.catalog.map { ($0.id, AOJITModuleProbe.state(for: $0)) })
            let installedPackages = AOJITPackageProbe.installedVersions()
            let report = ISHKernel.aojitStatusReport()
            await MainActor.run {
                guard generation == self.refreshGeneration else { return }
                self.states = result
                self.installedPackageVersions = installedPackages
                self.runtime = AOJITRuntimeStatus(report: report)
                self.didRefresh = true
            }
        }
    }

    // Do not rescan packages or start the guest just to check if it has
    // reached its first translated block since this page opened.
    func refreshRuntime() {
        guard didRefresh, !refreshingRuntime, enabled else { return }
        refreshingRuntime = true
        runtimeRefreshToken &+= 1
        let generation = refreshGeneration
        Task { @MainActor in
            let report = await Task.detached(priority: .utility) { ISHKernel.aojitStatusReport() }.value
            guard generation == self.refreshGeneration else { return }
            self.refreshingRuntime = false
            self.runtime = AOJITRuntimeStatus(report: report)
        }
    }

    /// Install the build the image was recorded from with apk, then re-check.
    /// Only called from the confirmation dialog (AOJITSettingsSection).
    ///
    /// [T-aojit-autoboot] This used to refuse unless the kernel was already up
    /// ("The Shell Container is not running yet. Open the terminal once, then
    /// try again."). apk only exists inside the guest, so the precondition is
    /// real, but "open Rootfs Management and tap install" is not the terminal,
    /// so the user was told to go somewhere else and come back for every
    /// package. Now the button starts the kernel itself, shows that it is
    /// starting, and continues with the install once it is up.
    fileprivate func fix(_ image: AOJITImage) {
        guard let spec = image.apkSpec, fixing == nil else { return }
        resultModule = image.id
        fixError = nil
        fixNotice = nil
        guard !ISHKernel.shared.isBooted else {
            performFix(image, spec: spec)
            return
        }
        fixing = image.id
        KernelAutoBoot.ensureBooted(reason: "aojit-fix") { outcome in
            switch outcome {
            case .booted:
                self.performFix(image, spec: spec)
            case .maintenance:
                self.fixing = nil
                self.fixError = AppLocalized("Linux is not started in RootFS maintenance mode. Open Rootfs Management to finish maintenance or exit the mode.")
            case .failed(let message):
                self.fixing = nil
                self.fixError = AppLocalized("The Shell Container could not start: \(message)")
            }
        }
    }

    /// The install itself, split out so the boot-then-install path above and
    /// the already-booted path run exactly the same code.
    private func performFix(_ image: AOJITImage, spec: String) {
        fixing = image.id
        Task.detached(priority: .userInitiated) {
            let (code, output) = AOJITPackageRepair.run(spec: spec)
            let state = AOJITModuleProbe.state(for: image)
            let detail = String(output.suffix(1000))
            let backup = output.split(separator: "\n").first { $0.hasPrefix("Backup: ") }.map(String.init) ?? ""
            // [T-aojit-auto-compatible] The script may have installed the
            // repository's same-series build instead of the recorded pin. Name
            // what actually landed, not what was requested.
            let installed = output.split(separator: "\n")
                .first { $0.hasPrefix("AOJIT-INSTALLED ") }
                .flatMap { line -> String? in
                    guard let equal = line.firstIndex(of: "=") else { return nil }
                    return String(line[line.index(after: equal)...])
                }
            await MainActor.run {
                self.fixing = nil
                switch code {
                case 0:
                    let target = installed ?? image.build.package
                    let usedFallback = output.contains("AOJIT-FALLBACK-USED")
                    let compatibleInstall = AppLocalized("Installed \(target) using compatible online apk add; existing dependencies may have been upgraded. AOJIT matching still uses the installed version.")
                    switch state {
                    case .matched:
                        self.fixNotice = usedFallback
                            ? compatibleInstall
                            : AppLocalized("Installed \(target). The recorded build ID matches.")
                    case .family:
                        self.fixNotice = usedFallback
                            ? "\(compatibleInstall) \(AppLocalized("Partial AOJIT only; coverage depends on the code executed."))"
                            : AppLocalized("Installed \(target). Partial AOJIT only; coverage depends on the code executed.")
                    default: self.fixError = AppLocalized("apk installed \(target), but the AOJIT module could not be verified.\n\(backup)")
                    }
                case 20: self.fixError = AppLocalized("Cannot read the Alpine package database or prepare a backup. Installation stopped.\n\(detail)")
                case 21: self.fixError = AppLocalized("Already installed: \(detail). No package was replaced or downgraded. Check the AOJIT status above.")
                case 22: self.fixError = AppLocalized("Existing /etc/apk/world constraint: \(detail). Nothing was changed.")
                case 23: self.fixError = AppLocalized("The repository or dependencies could not satisfy the request. Nothing was installed.\n\(detail)")
                case 24: self.fixError = AppLocalized("The simulation was not a verified additions-only plan. No packages were changed.\n\(detail)")
                case 25: self.fixError = AppLocalized("The available version is outside the recorded major/minor series. Nothing was installed.\n\(detail)")
                // [T-aojit-plan-diagnostics] `detail` already carries whatever the script
                // printed. When the snapshot moved it now names the file
                // ("AOJIT-CHANGED world" / "AOJIT-CHANGED installed-db"), which
                // is the difference between "something changed, shrug" and a
                // cause the user can act on (another install running, or a
                // config change under /etc/apk).
                case 27: self.fixError = AppLocalized("The package plan or installed database changed. Nothing was installed. Check again.\n\(detail)")
                case 30: self.fixError = AppLocalized("Could not prepare the signed packages for offline installation. No packages were installed.\n\(detail)")
                case 28, 29, -3: self.fixError = AppLocalized("Installation timed out, failed or could not be verified. Check the package state before retrying. No automatic removal was attempted.\n\(backup)\n\(detail)")
                default: self.fixError = AppLocalized("apk add \(spec) failed: \(detail)")
                }
                self.refresh()
            }
        }
    }

    /// [T-aojit-restore] Plan B: put a core package (musl, busybox) back to
    /// the build bundled with the app. Only offered when the installed build
    /// matches none of the recorded images, and only called from the warning
    /// alert (AOJITSettingsSection). The work is done in the guest by
    /// AOJITRestore/restore.sh; see its header for the safety steps.
    func restore(_ image: AOJITImage) {
        guard !image.restorePackages.isEmpty, fixing == nil else { return }
        resultModule = image.id
        fixError = nil
        fixNotice = nil
        // [T-aojit-restore-bundled] The .apk files next to restore.sh are
        // excluded from git by `.gitignore`'s `*.apk`, so every published build
        // shipped only the script. restore.sh then exits 10 ("missing bundled
        // package") and this button could never work. Refuse up front with a
        // cause the user can act on instead of running a script that is certain
        // to fail; the row is also hidden in that case (see `canRestore`), so
        // this is the belt-and-braces path rather than the normal one.
        guard AOJITPackageRepair.bundledAPKsAvailable(for: image) else {
            fixError = AppLocalized("This build does not include the bundled packages for \(image.build.package), so it cannot restore them. Use “Fix” above to install from the repository instead.")
            return
        }
        guard !ISHKernel.shared.isBooted else {
            performRestore(image)
            return
        }
        // [T-aojit-autoboot] Same treatment as `fix`: bring the kernel up here
        // rather than sending the user to the terminal first.
        fixing = image.id
        KernelAutoBoot.ensureBooted(reason: "aojit-restore") { outcome in
            switch outcome {
            case .booted:
                self.performRestore(image)
            case .maintenance:
                self.fixing = nil
                self.fixError = AppLocalized("Linux is not started in RootFS maintenance mode. Open Rootfs Management to finish maintenance or exit the mode.")
            case .failed(let message):
                self.fixing = nil
                self.fixError = AppLocalized("The Shell Container could not start: \(message)")
            }
        }
    }

    /// The restore itself, once the kernel is up.
    private func performRestore(_ image: AOJITImage) {
        guard let bundled = Bundle.main.url(forResource: "AOJITRestore", withExtension: nil) else {
            fixError = AppLocalized("The bundled packages are missing from this build of the app.")
            return
        }
        fixing = image.id
        fixError = nil
        fixNotice = nil
        let target = image.build.package
        let packages = image.restorePackages.joined(separator: " ")
        Task.detached(priority: .userInitiated) {
            let stage = "/var/cache/minis-aojit/bundled"
            var code: Int32 = -1
            var output = ""
            do {
                try RootfsManager.shared.stageFiles(from: bundled, toLinuxDir: stage)
                // rm from inside the guest so meta.db drops the staged files too.
                let result = ISHShellExecutor.executeCommandSync(
                    "sh \(stage)/restore.sh \(stage) \(packages) 2>&1; rc=$?; rm -rf \(stage); exit $rc",
                    timeout: 900, lineCallback: nil)
                code = result.exitCode
                output = result.output
            } catch {
                output = error.localizedDescription
            }
            let tail = output.split(separator: "\n").suffix(3).joined(separator: "\n")
            await MainActor.run {
                self.fixing = nil
                switch code {
                case 0: self.fixNotice = AppLocalized("Restored \(target). Commands started from now on use AOJIT.")
                case 1: self.fixNotice = AppLocalized("\(target) is already installed.")
                case 11: self.fixError = AppLocalized("Nothing was changed: the installed build could not be downloaded as a rollback (offline, or the repository has another build). Try again online.")
                case 12: self.fixError = AppLocalized("Nothing was changed: the dry run would also change other packages.\n\(tail)")
                case 13: self.fixError = AppLocalized("The install failed and was rolled back to the previous build. Nothing else was changed.\n\(tail)")
                case 14: self.fixError = AppLocalized("The install and the rollback both failed. The previous packages are kept: run “apk add /var/cache/minis-aojit/rollback/*.apk” in the terminal.\n\(tail)")
                default: self.fixError = AppLocalized("Restoring \(target) failed: \(tail)")
                }
                self.refresh()
            }
        }
    }
}

/// Section shown in Rootfs Management (the Shell Container screen).
struct AOJITSettingsSection: View {
    @StateObject private var model = AOJITSettingsModel.shared
    /// The module whose Fix is waiting for the user to confirm it.
    @State private var pendingFix: AOJITImage?
    /// The core module whose restore is waiting for the user to confirm it.
    @State private var pendingRestore: AOJITImage?
    /// [T-list-onappear-once] Inside a List, iOS 14/15 re-fire onAppear every
    /// time the section scrolls back into view; the refresh then republished
    /// the model and the List re-laid out under the finger, snapping the
    /// scroll position back. Load once per page visit.
    @State private var didLoad = false

    var body: some View {
        sectionContent
            .onAppear {
                guard !didLoad else { return }
                didLoad = true
                if model.enabled { model.refresh() }
            }
            // [T-aojit-fix-confirm] Fix runs an additions-only `apk add` in the
            // user's container. Say what will be installed and let the user confirm;
            // replacing an installed package is not supported by this action.
            .compatConfirmationDialog(
                fixTitle,
                isPresented: fixPresented,
                titleVisibility: .visible,
                presenting: pendingFix,
                message: fixMessage,
                actions: fixActions
            )
            // [T-aojit-restore] Plan B for a core package: a warning, not a plain
            // confirmation. The destructive button is the only way to start it.
            .compatAlert(
                restoreTitle,
                isPresented: restorePresented,
                presenting: pendingRestore,
                message: restoreMessage,
                actions: restoreActions
            )
    }

    /// Only the images actually linked into this build are shown as modules.
    private var builtInImages: [AOJITImage] {
        AOJITImage.catalog.filter(\.isBuiltIn)
    }

    /// Catalog rows this build does not carry. They keep using runtime JIT.
    private var notBuiltInImages: [AOJITImage] {
        AOJITImage.catalog.filter { !$0.isBuiltIn }
    }

    // [T-ios14-typecheck] Split out of `body`: one Section header+footer+two
    // dialogs in a single expression made the iOS 14 type checker give up.
    private var sectionContent: some View {
        Section {
            Toggle(isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) })) {
                Label("AOJIT Optimization", systemImage: CompatSymbol.resolve("bolt.horizontal.circle"))
            }
            if model.enabled {
                if model.didRefresh, model.runtime.imageCount == nil {
                    let status = model.runtime.awaitingTranslation ? AppLocalized("Awaiting first translation") : AppLocalized("Unavailable")
                    Button { model.refreshRuntime() } label: {
                        HStack(spacing: 8) {
                            Text(status)
                                .font(.subheadline).foregroundColor(.secondary)
                            Spacer(minLength: 4)
                            // [T-refresh-feedback] The same glyph stays in
                            // place and turns once per accepted refresh; the
                            // row stays disabled while the status read is in
                            // flight, so a second tap cannot double-run it.
                            LinuxRefreshGlyph(token: model.runtimeRefreshToken)
                        }
                    }
                    .buttonStyle(LinuxActionStyle())
                    .listRowInsets(LinuxActionStyle.insets)
                    .accessibilityLabel(Text(AppLocalized("Refresh")))
                    .accessibilityValue(Text(status))
                    .disabled(model.refreshingRuntime || model.fixing != nil)
                }
                // [T-r11-aojit-list] Always show the module list. The R10
                // no-image card + plain tools checklist appeared before the
                // kernel was started and hid the useful per-module status.
                ForEach(builtInImages) { image in
                    row(image)
                }
                if !notBuiltInImages.isEmpty {
                    notBuiltInFooter
                }
            }
        } header: {
            Text("AOJIT")
        } footer: {
            footerContent
        }
    }

    /// A compact, honest note for catalog rows without a built-in image. They
    /// must never look "Ready" just because a matching file is installed.
    private var notBuiltInFooter: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Not built into this build")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
            Text(verbatim: notBuiltInImages.map(\.name).joined(separator: ", "))
                .font(.caption2)
                .foregroundColor(Color(UIColor.tertiaryLabel))
            Text(AppLocalized("These modules have no image in this build. They keep using runtime JIT; installing them does not enable AOJIT for them."))
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var footerContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.didRefresh, model.runtime.awaitingTranslation {
                if let count = model.runtime.registeredCount {
                    Text(String(format: AppLocalized("%lld AOJIT images registered. Runtime verification starts with the first translated Linux block."), Int64(count)))
                }
            } else if model.didRefresh, (model.runtime.imageCount ?? 0) > 0 {
                Text(AppLocalized("Runs JIT code recorded and compiled ahead of time for the libraries below, instead of emulating them instruction by instruction. Shell pipelines typically run 2–4× faster. Applies to commands started after switching."))
                // [T-aojit-family]
                Text(AppLocalized("Each library has one image, recorded from the build listed: that build runs at full speed. Other versions of the same library still run the code that did not change from the image and emulate the rest, so they get part of the gain."))
            } else if model.didRefresh, model.runtime.imageCount != 0 {
                Text(AppLocalized("AOJIT image availability could not be read."))
                    .font(.caption2).foregroundColor(.secondary)
            } else if !model.didRefresh {
                Text(AppLocalized("Checking AOJIT image availability…"))
                    .font(.caption2).foregroundColor(.secondary)
            }
            // Only the images actually linked into this build count as covered.
            if !model.enabled, !builtInImages.isEmpty {
                // Joined outside the interpolation: the nested string literal
                // inside `\(…)` made the iOS 14 checker give up.
                let covered = builtInImages.map(\.name).joined(separator: ", ")
                Text(verbatim: "Covers: " + covered)
            }
        }
    }

    private var fixTitle: String { pendingFix.map { AppLocalized("Install \($0.build.package)?") } ?? "" }

    private var fixPresented: Binding<Bool> {
        Binding(get: { pendingFix != nil }, set: { if !$0 { pendingFix = nil } })
    }

    private func fixMessage(_ image: AOJITImage) -> String {
        return AppLocalized("Simulate apk add \(image.apkSpec ?? "") first. Only new packages and dependencies are allowed. The requested version will be pinned in /etc/apk/world. Existing packages and constraints will not be replaced. Back up important data first.")
    }

    @CompatAlertBuilder
    private func fixActions(_ image: AOJITImage) -> [CompatAlertElement] {
        CompatAlertAction("Install \(image.build.package)") {
            model.fix(image)
        }
        CompatAlertAction("Cancel", role: .cancel) {
        }
    }

    private var restoreTitle: String {
        pendingRestore.map { AppLocalized("Restore \($0.build.package)?") } ?? ""
    }

    private var restorePresented: Binding<Bool> {
        Binding(get: { pendingRestore != nil }, set: { if !$0 { pendingRestore = nil } })
    }

    private func restoreMessage(_ image: AOJITImage) -> String {
        let role: String = image.coreRole ?? ""
        let detail: String = AppLocalized("This is a core system package: if it breaks, no program in the Shell Container can start. Minis first downloads the installed build for a rollback and does a dry run, stops without changing anything if other packages would be affected, and rolls back if the install fails. Back up files you cannot lose before continuing. The next apk upgrade may replace the restored build again.")
        return role + "\n\n" + detail
    }

    @CompatAlertBuilder
    private func restoreActions(_ image: AOJITImage) -> [CompatAlertElement] {
        CompatAlertAction("Restore", role: .destructive) {
            model.restore(image)
        }
        CompatAlertAction("Cancel", role: .cancel) {
        }
    }

    @ViewBuilder
    private func row(_ image: AOJITImage) -> some View {
        let state = model.states[image.id] ?? .checking
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                Text(verbatim: image.name).font(.subheadline.weight(.semibold))
                Spacer()
                stateBadge(image)
            }
            Text(image.binaries).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
            Text(image.affects).font(.caption).foregroundColor(.secondary)
            Text("Image recorded from \(image.build.package)").font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
            if model.didRefresh, model.runtime.isAccepted(image) {
                // [T-aojit-family] 仅当运行时确实报告存在镜像时才给出覆盖结论。
                switch state {
                case .matched:
                    Text("Full speed: this is the recorded build.").font(.caption2).foregroundColor(.secondary)
                case .family(let file):
                    Text("Another version is installed (\(file)): code unchanged since \(image.build.package) runs from the image, the rest is emulated.")
                        .font(.caption2).foregroundColor(.secondary)
                case .mismatch:
                    Text("The installed file is not a version this image can serve, so it runs without AOJIT.")
                        .font(.caption2).foregroundColor(.secondary)
                default:
                    EmptyView()
                }
            }
            if model.didRefresh, model.runtime.isAccepted(image),
               let c = model.runtime.coverage(for: image), c.blocks > 0 {
                Text("AOT coverage: \(Self.percent(c.hits, of: c.blocks)) of \(c.blocks) blocks").font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                if c.moved > 0 {
                    Text("\(c.moved) of them reused from another version by content").font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
            if let spec = image.apkSpec {
                let packageName = AOJITPackageProbe.packageName(from: spec)
                if let version = model.installedPackageVersions[packageName] {
                    Text(String(format: AppLocalized("Package %@ is already installed; Fix will not replace it."), version))
                        .font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
            // Plan B only when the installed file is not in the family at all.
            // [T-aojit-restore-bundled] …and only when this build actually has
            // the .apk files restore.sh needs. They are excluded from the
            // repository by `.gitignore`'s `*.apk`, so a release package ships
            // restore.sh alone; offering the button there produced a guaranteed
            // failure ("missing bundled package for musl", exit 10). Show the
            // reason instead of a control that cannot work.
            if model.didRefresh, model.runtime.isAccepted(image),
               !image.restorePackages.isEmpty, case .mismatch = state {
                if AOJITPackageRepair.bundledAPKsAvailable(for: image) {
                    Text("You can put back the build bundled with Minis.")
                        .font(.caption2).foregroundColor(.secondary)
                    CompatRoleButton(.destructive) {
                        pendingRestore = image
                    } label: {
                        if model.fixing == image.id {
                            HStack(spacing: 6) { ProgressView().compatControlSize(.small); Text("Restoring…") }
                        } else {
                            Text("Restore bundled \(image.build.package)")
                        }
                    }
                    .buttonStyle(Compat14BorderedButtonStyle())
                    .compatControlSize(.small)
                    .disabled(model.fixing != nil)
                } else {
                    Text("This build does not include the bundled packages, so the recorded build cannot be restored here. Use Fix above to install from the repository.")
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            if image.apkSpec != nil, needsFix(image) {
                Button {
                    pendingFix = image
                } label: {
                    if model.fixing == image.id {
                        // [T-aojit-autoboot] The first install now starts the
                        // Shell Container itself, so the wait can be a boot
                        // rather than an install. Say which one is running.
                        HStack(spacing: 6) {
                            ProgressView().compatControlSize(.small)
                            // Both branches go through AppLocalized: a ternary
                            // yields a plain `String`, and `Text(String)` is not
                            // a localization lookup — it would have shown the
                            // English literal in every language.
                            Text(ISHKernel.shared.isBooted
                                 ? AppLocalized("Installing…")
                                 : AppLocalized("Starting the Shell Container…"))
                        }
                    } else {
                        Text("Fix: install \(image.build.package)")
                    }
                }
                .buttonStyle(Compat14BorderedButtonStyle())
                .compatControlSize(.small)
                .disabled(model.fixing != nil)
            }
            if model.resultModule == image.id {
                if let error = model.fixError { Text(error).font(.caption).foregroundColor(.red) }
                if let notice = model.fixNotice { Text(notice).font(.caption).foregroundColor(.green) }
            }
        }
        .padding(.vertical, 2)
    }

    /// "87%", never "100%" unless every block hit, never "0%" if any did.
    static func percent(_ part: Int, of whole: Int) -> String {
        guard whole > 0 else { return "0%" }
        var p = Int((Double(part) / Double(whole) * 100).rounded())
        if part < whole { p = min(p, 99) }
        if part > 0 { p = max(p, 1) }
        return "\(p)%"
    }

    private func needsFix(_ image: AOJITImage) -> Bool {
        guard let spec = image.apkSpec,
              model.installedPackageVersions[AOJITPackageProbe.packageName(from: spec)] == nil else { return false }
        switch model.states[image.id] {
        // apk add is additions-only: if this package is already installed, its
        // recorded-version install cannot repair the image and must not be offered.
        case .notInstalled: return true
        default: return false
        }
    }

    @ViewBuilder
    private func stateBadge(_ image: AOJITImage) -> some View {
        if !model.didRefresh {
            ProgressView().compatControlSize(.mini)
        } else if model.runtime.rejected.contains(image.recordedPath) {
            badge("Rejected", color: .red)
        } else {
            switch model.states[image.id] ?? .checking {
            case .checking: ProgressView().compatControlSize(.mini)
            case .matched where model.runtime.awaitingTranslation,
                 .family where model.runtime.awaitingTranslation:
                // An old or truncated report cannot prove a missing registration.
                if model.runtime.registeredCount == nil {
                    badge("Waiting", color: .secondary)
                } else if model.runtime.registered.contains(image.recordedPath) {
                    badge("Registered", color: .blue)
                } else {
                    badge("Not registered", color: .secondary)
                }
            case .matched where !model.runtime.isAccepted(image),
                 .family where !model.runtime.isAccepted(image):
                badge("Inactive", color: .secondary)
            case .matched: badge("Ready", color: .green)
            case .family: badge("Partial", color: .blue)
            case .notInstalled: badge("Not installed", color: .secondary)
            case .mismatch: badge("No image", color: .orange)
            }
        }
    }

    private func badge(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}
