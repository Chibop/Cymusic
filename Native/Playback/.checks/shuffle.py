"""Build the iOS playback controller for Mac Catalyst and exercise real AVPlayer transitions."""
from pathlib import Path
import platform, subprocess, tempfile, wave

here = Path(__file__).resolve().parent
native = here.parents[1]
with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    library = (native / 'Library/LibraryScreen.swift').read_text()
    parser = library.split('enum ShelfLyrics {', 1)[1].split('\n}', 1)[0]
    (work / 'Shelf.swift').write_text('import Foundation\nenum ShelfLyrics {' + parser + '\n}')
    (work / 'ShuffleChecks.swift').write_text((here / 'ShuffleChecks.swiftfixture').read_text())
    audio = work / 'test.wav'
    with wave.open(str(audio), 'wb') as out:
        out.setparams((1, 2, 16000, 0, 'NONE', ''))
        out.writeframes(bytes(2 * 16000 * 2))
    sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    exe = work / 'check'
    subprocess.run(['xcrun', 'swiftc', '-sdk', sdk, '-F', sdk + '/System/iOSSupport/System/Library/Frameworks',
                    '-I', sdk + '/System/iOSSupport/usr/include', '-target', platform.machine() + '-apple-ios16.4-macabi',
                    native / 'App/Song.swift', native / 'Playback/Playback.swift', native / 'Playback/PlaybackMedia.swift',
                    native / 'Playback/LyricVersions.swift', work / 'Shelf.swift', work / 'ShuffleChecks.swift', '-o', exe], check=True)
    subprocess.run([exe, audio], check=True)
