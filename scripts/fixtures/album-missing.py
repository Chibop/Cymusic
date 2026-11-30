"""Exercise the shipping row merge without a storefront, media-library permission or signing."""
import pathlib, subprocess, tempfile
root = pathlib.Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory() as tmp:
    path = pathlib.Path(tmp)/'main.swift'
    path.write_text((root/'Native/App/Song.swift').read_text()+'\n'+(root/'Native/Library/AlbumCatalog.swift').read_text().split('actor AlbumCatalog {')[0]+'''
let local = Song(id:"apple-library:1", title:"First", artist:"Singer", platform:"apple-library", album:"Record", albumArtist:"")
var missing = local; missing.id = "apple-library:2"; missing.title = "Second"
var extra = local; extra.id = "imported"; extra.title = "Bonus"
precondition(AlbumCatalogKey("Record", "Singer")!.contains(local))
let rows = AlbumCatalogRow.merge(local:[local,extra], catalog:[local,missing])
precondition(rows.filter { !$0.owned }.map(\\.song.id) == [missing.id]); precondition(rows.filter(\\.owned).map(\\.song.id) == [local.id,extra.id])
precondition(AlbumCatalogRow.merge(local:[extra], catalog:[local,missing]).allSatisfy(\\.owned))
print("PASS: blank album artist, partial local match, missing row, local bonus, unrelated release")
'''); subprocess.run(['swift',str(path)],check=True)
