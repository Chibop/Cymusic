"""Run the Settings manual-match pipeline without building the app or using a device."""
import json
import sys
from pathlib import Path
from subprocess import check_call, check_output
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[2]
engine = root / 'Native/SourcesEngine'
with TemporaryDirectory() as tmp:
    work = Path(tmp)
    exe, obj, audio, cover = (work/name for name in ['probe','runtime.o','test.mp3','cover.jpg'])
    check_call(['xcrun','clang','-fobjc-arc','-c','Runtime/CyMusicUserApiRuntime.m','-o',obj],cwd=engine)
    check_call(['xcrun','swiftc','-import-objc-header','Runtime/CyMusicUserApiRuntime.h','-framework','JavaScriptCore','-framework','Security',obj,
                '../App/LanguageSettings.swift','../App/Song.swift','Catalog.swift','PoolCatalog.swift','PoolMatcher.swift','ProviderSession.swift','DownloadTrace.swift','SourceEngine.swift',
                '../Library/AlbumCatalog.swift','../Library/ArtworkCatalog.swift','../Library/EmbeddedTagWriter.swift','../Library/TagScrapeScreen.swift',root/'scripts/fixtures/ManualTagProbe.swift','-o',exe],cwd=engine)
    ff = ['ffmpeg','-v','error']
    check_call([*ff,'-f','lavfi','-i','sine=duration=1','-id3v2_version','0',audio])
    check_call([*ff,'-f','lavfi','-i','color=blue:s=32x48','-frames:v','1',cover])
    pcm = [*ff,'-i',audio,'-map','0:a:0','-f','s32le','-']
    before = check_output(pcm)
    check_call([exe,audio,cover])
    if "--live" in sys.argv:
        check_call([exe,"--live"])
    assert check_output([*ff,'-i',audio,'-map','0:v:0','-c','copy','-f','image2pipe','-']) == cover.read_bytes()
    assert check_output(pcm) == before
    tags = json.loads(check_output(['ffprobe','-v','error','-show_format','-of','json',audio]))['format']['tags']
    assert (tags['title'],tags['artist'],tags['album']) == ('Song','Band','Album')
    print('PASS manual write, selected metadata, exact embedded JPEG, identical decoded PCM')
