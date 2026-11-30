"""Run on macOS with swiftc, ffmpeg and ffprobe on PATH."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def run(*args):
    return subprocess.check_output(args)


def ff(*args):
    return run('ffmpeg', '-v', 'error', '-y', *args)


def checksum(path):
    return hashlib.sha256(ff('-i', path, '-map', '0:a:0', '-f', 's32le', '-')).hexdigest()


with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    probe = d/'writer'
    simulator = os.environ.get('CY_TAG_SIMULATOR')
    compiler = ['xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-target', 'arm64-apple-ios18.0-simulator'] if simulator else ['swiftc']
    run(*compiler, ROOT/'Native/Library/EmbeddedTagWriter.swift', ROOT/'scripts/fixtures/EmbeddedTagProbe.swift', '-o', probe)
    invoke = ['xcrun', 'simctl', 'spawn', simulator, probe] if simulator else [probe]
    for ext in ['png', 'jpg']:
        ff('-f', 'lavfi', '-i', 'color=blue:s=32x48', '-frames:v', '1', d/f'cover.{ext}')
    junk = d/'invalid'
    junk.write_bytes(b'bad image')
    for name, fmt, flags, ext in [('id3v23', 'mp3', ['-id3v2_version', '3'], 'jpg'), ('id3v24', 'mp3', [], 'png'), ('bare', 'mp3', ['-id3v2_version', '0'], 'jpg'), ('flac', 'flac', [], 'png')]:
        path = d/f'{name}.download'
        cover = d/f'cover.{ext}'
        ff('-f', 'lavfi', '-i', 'sine=duration=1', '-metadata', 'title=Original', '-metadata', 'comment=Keep me', *flags, '-f', fmt, path)
        audio = checksum(path)
        original = path.read_bytes()
        assert subprocess.run([*invoke, path, junk], capture_output=True).returncode == 1
        assert path.read_bytes() == original
        assert run(*invoke, path, cover, 'race').strip() == b'1'
        result = path.read_bytes()
        assert run(*invoke, path, cover).strip() == b'false' and path.read_bytes() == result
        assert audio == checksum(path)
        assert ff('-i', path, '-map', '0:v:0', '-c', 'copy', '-f', 'image2pipe', '-') == cover.read_bytes()
        metadata = json.loads(run('ffprobe', '-v', 'error', '-show_format', '-of', 'json', path))['format']['tags']
        tags = {k.lower(): v for k, v in metadata.items()}
        assert tags['title'] == ('新标题' if name == 'bare' else 'Original') and tags['artist'] == '新歌手' and tags['album'] == '新专辑', tags
        if name != 'bare':
            assert tags['comment'] == 'Keep me'
        print(name, 'PASS', audio, flush=True)
    unsupported = d/'wrong.mp3'
    ff('-f', 'lavfi', '-i', 'sine=duration=1', '-f', 'ipod', unsupported)
    for data in [unsupported.read_bytes()[:20], b'fLaC\x80\x00\x00\x22short', b'ID3\x04\0\0\xff\xff\xff\xff']:
        unsupported.write_bytes(data)
        assert subprocess.run([*invoke, unsupported, cover], capture_output=True).returncode == 1 and unsupported.read_bytes() == data
    print('truncated M4A, malformed FLAC and ID3 unchanged PASS')
