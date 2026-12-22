"""读取自有构建的 IPA/TIPA，报告分组和逐项字节。无解包写盘；不验证签名、权限或 AOT。"""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import plistlib
import re
import sys
import zipfile

FIXTURES = {'travel-planning-session.json', 'test-data-health.json', 'bashism_test_vectors.json'}


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def group(name, root, executable):
    if not name.startswith(root):
        return 'outside_app'
    rel = name[len(root):]
    if rel == executable:
        return 'main_including_aot'
    if rel.startswith('PlugIns/'):
        return 'extension/' + rel.split('/')[1]
    if rel.startswith('Frameworks/'):
        return 'framework/' + rel.split('/')[1]
    if rel.endswith('alpine-rootfs.zip'):
        return 'rootfs'
    if rel.endswith('.car'):
        return 'assets'
    if '.lproj/' in rel:
        return 'localization'
    return 'other_app_files'


def report(path):
    with zipfile.ZipFile(path) as z:
        entries = [item for item in z.infolist() if not item.is_dir()]
        names = {item.filename for item in entries}
        if len(names) != len(entries):
            raise ValueError('重复归档路径')
        plists = [n for n in names if re.fullmatch(r'Payload/[^/]+\.app/Info\.plist', n)]
        if len(plists) != 1:
            raise ValueError('需要恰好一个主程序 Info.plist')
        info_path = plists[0]
        if z.getinfo(info_path).file_size > 4 * 1024 * 1024:
            raise ValueError('主程序 Info.plist 过大')
        root = info_path[:-len('Info.plist')]
        info = plistlib.loads(z.read(info_path))
        exe = info.get('CFBundleExecutable')
        if not isinstance(exe, str) or not exe or root + exe not in names:
            raise ValueError('主程序可执行文件缺失')
        groups = defaultdict(lambda: {'raw': 0, 'compressed': 0, 'files': 0})
        rows = []
        for item in entries:
            kind = group(item.filename, root, exe)
            counts = groups[kind]
            counts['raw'] += item.file_size
            counts['compressed'] += item.compress_size
            counts['files'] += 1
            rows.append({'path': item.filename, 'group': kind, 'raw': item.file_size,
                         'compressed': item.compress_size})
    rows.sort(key=lambda row: (-row['compressed'], row['path']))
    raw = sum(r['raw'] for r in rows)
    zipped = sum(r['compressed'] for r in rows)
    size = path.stat().st_size
    return {'name': path.name, 'sha256': digest(path), 'bytes': size,
            'bundle': info.get('CFBundleIdentifier'), 'version': info.get('CFBundleShortVersionString'),
            'build': info.get('CFBundleVersion'), 'minimumOS': info.get('MinimumOSVersion'),
            'entry_bytes': raw, 'compressed_entry_bytes': zipped, 'zip_overhead_bytes': size - zipped,
            'app_bytes': raw - groups.get('outside_app', {}).get('raw', 0),
            'test_resource_candidates': sorted(n for n in names if n.rsplit('/', 1)[-1] in FIXTURES),
            'groups': dict(sorted(groups.items())), 'entries': rows}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archive', type=Path)
    parser.add_argument('--baseline', type=Path, help='可选：同口径旧包')
    opts = parser.parse_args()
    current = report(opts.archive)
    if opts.baseline:
        old = report(opts.baseline)
        current['baseline_sha256'] = old['sha256']
        current['changes_bytes'] = {k: current[k] - old[k] for k in ('bytes', 'entry_bytes', 'app_bytes')}
        current['group_changes'] = {g: {k: current['groups'].get(g, {}).get(k, 0)
                                         - old['groups'].get(g, {}).get(k, 0) for k in ('raw', 'compressed')}
                                    for g in sorted(set(current['groups']) | set(old['groups']))}
    print(json.dumps(current, indent=2, ensure_ascii=True))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException) as error:
        print(error, file=sys.stderr)
        raise SystemExit(1)
