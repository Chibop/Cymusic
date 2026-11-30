"""Run with python3 on macOS. Requires ffmpeg, ffprobe and the Swift SDK."""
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


def inspect(path):
    info = json.loads(run('ffprobe', '-v', 'error', '-select_streams', 'a:0',
                          '-show_packets', '-show_data_hash', 'sha256', '-show_streams',
                          '-show_format', '-of', 'json', path))
    stream, = info['streams']
    assert stream['codec_name'] == 'aac'
    return (stream['codec_name'], stream['profile'], stream['sample_rate'],
            [(p['pts'], p['duration'], p['size'], p['data_hash']) for p in info['packets']]), info['format'].get('tags', {})


with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    src, exe, art = d/'Probe.swift', d/'probe', d/'cover.png'
    src.write_text('''import Foundation
@main struct Probe {
    static func main() async {
        do {
            let args = CommandLine.arguments, url = URL(fileURLWithPath: args[1])
            if args[2] == "edit" {
                try await EmbeddedTagWriter.edit(file: url, changes: ["TITLE":"改正", "ALBUMARTIST":"Various", "TRACKNUMBER":"7", "DISCNUMBER":"2", "ARTIST":"New artist", "ALBUM":"New album"])
            } else if args[2] == "clear" {
                try await EmbeddedTagWriter.edit(file: url, changes: ["ALBUMARTIST":""])
            } else {
                print(try await EmbeddedTagWriter.write(file: url, cover: Data(contentsOf: URL(fileURLWithPath: args[2])), title: "Fallback", artist: "Artist", album: "Album"))
            }
        } catch { print(error.localizedDescription); exit(1) }
    }
}
''')
    simulator = os.environ.get('CY_TAG_SIMULATOR')
    compiler = ['xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-target', 'arm64-apple-ios18.0-simulator'] if simulator else ['swiftc']
    run(*compiler, ROOT/'Native/Library/EmbeddedTagWriter.swift', src, '-o', exe)
    invoke = ['xcrun', 'simctl', 'spawn', simulator, exe] if simulator else [exe]
    ff('-f', 'lavfi', '-i', 'color=blue:s=48x32', '-frames:v', '1', art)
    for layout, options in [('tail', []), ('faststart', ['-movflags', '+faststart']), ('ADTS', ['-f', 'adts', '-write_id3v2', '1'])]:
        path = d/('music.aac' if layout == 'ADTS' else 'music.m4a')
        ff('-f', 'lavfi', '-i', 'sine=duration=1', '-c:a', 'aac', '-metadata', 'comment=Keep me',
           '-metadata', 'track=3/10', '-metadata', 'disc=1/3', '-metadata', 'title=Original', *options, path)
        before, _ = inspect(path)
        def audio_hash():
            return hashlib.sha256(ff('-i', path, '-map', '0:a:0', '-c', 'copy', '-f', 'data', '-')).hexdigest()
        audio = audio_hash()
        assert run(*invoke, path, art).strip() == b'true'
        tagged = path.read_bytes()
        assert run(*invoke, path, art).strip() == b'false' and path.read_bytes() == tagged
        assert inspect(path)[1]['title'] == 'Original'
        run(*invoke, path, 'edit')
        tags = inspect(path)[1]
        assert tags['album_artist'] == 'Various' and tags['artist'] == 'New artist' and tags['album'] == 'New album', tags
        assert tags['track'] == ('7' if layout == 'ADTS' else '7/10') and tags['disc'] == ('2' if layout == 'ADTS' else '2/3'), tags
        run(*invoke, path, 'clear')
        after, tags = inspect(path)
        assert before == after and audio == audio_hash()
        assert tags['comment'] == 'Keep me' and tags['title'] == '改正' and 'album_artist' not in tags, tags
        assert ff('-i', path, '-map', '0:v:0', '-c', 'copy', '-f', 'image2pipe', '-') == art.read_bytes()
        print(layout, before[0], before[1], len(before[-1]), 'packets, before/after SHA256', audio, flush=True)
    for flags in [['-movflags', 'frag_keyframe+empty_moov'], ['-movflags', 'use_metadata_tags']]:
        path = d/'unsupported.mp4'
        ff('-f', 'lavfi', '-i', 'sine=duration=1', '-c:a', 'aac', '-metadata', 'title=Original', *flags, path)
        original = path.read_bytes()
        assert subprocess.run([*invoke, path, 'edit'], capture_output=True).returncode == 1
        assert path.read_bytes() == original
    print('Fragmented MP4 and mdta rejection preserved original bytes')
