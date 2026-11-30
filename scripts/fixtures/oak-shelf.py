"""Exercise the shipping shelf layout without a simulator runtime."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess

root = Path(__file__).resolve().parents[2]
source = (root / 'Native/Library/LibraryScreen.swift').read_text()
start = source.index('private enum OakShelfLayout {')
end = source.index('\n}', start) + 2
with TemporaryDirectory() as tmp:
    script = Path(tmp) / 'main.swift'
    script.write_text('import Foundation\n' + source[start:end] + '''
for (width, expected) in [(320,2), (480,2), (481,3), (700,3), (701,4), (1024,4)] {
  let columns = OakShelfLayout.columns(for: CGFloat(width))
  precondition(columns == expected)
  let bays = OakShelfLayout.bays(count: 7, columns: columns)
  precondition(bays.flatMap(Array.init) == Array(0..<7))
  precondition(bays.dropLast().allSatisfy { $0.count == columns })
}
precondition(OakShelfLayout.bays(count: 0, columns: 2).isEmpty)
print("PASS: oak shelf responsive columns, ordered rows, partial and empty collection")
''')
    subprocess.run(['swift', str(script)], check=True)
