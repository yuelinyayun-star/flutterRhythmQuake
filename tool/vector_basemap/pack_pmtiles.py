import gzip
import hashlib
import sys
from pathlib import Path

from pmtiles.reader import MmapSource, all_tiles
from pmtiles.tile import Compression, TileType, zxy_to_tileid
from pmtiles.writer import write


def main() -> None:
    repo_root = Path(__file__).resolve().parents[2]
    tiles_root = (
        Path(sys.argv[1]).resolve()
        if len(sys.argv) > 1
        else repo_root / "tmp" / "vector_tile_tool" / "tiles_repro"
    )
    target = (
        Path(sys.argv[2]).resolve()
        if len(sys.argv) > 2
        else repo_root / "assets" / "maps" / "ka" / "basemap.pmtiles"
    )

    entries = []
    for path in tiles_root.glob("*/*/*.pbf"):
        z, x, y = (
            int(part)
            for part in (path.parent.parent.name, path.parent.name, path.stem)
        )
        entries.append((zxy_to_tileid(z, x, y), z, x, y, path))
    entries.sort()
    if not entries:
        raise SystemExit(f"No MVT tiles found under {tiles_root}")

    target.parent.mkdir(parents=True, exist_ok=True)
    with write(target) as archive:
        for tile_id, _, _, _, path in entries:
            archive.write_tile(tile_id, gzip.compress(path.read_bytes(), mtime=0))
        archive.finalize(
            {
                "tile_type": TileType.MVT,
                "tile_compression": Compression.GZIP,
                "min_lon_e7": -1800000000,
                "max_lon_e7": 1800000000,
                "min_lat_e7": -850511287,
                "max_lat_e7": 850511287,
                "center_zoom": 4,
                "center_lon_e7": 1360000000,
                "center_lat_e7": 355000000,
            },
            {
                "name": "RhythmQuake KA vector basemap",
                "vector_layers": [
                    {"id": f"dataset{dataset}_{part}", "fields": {}}
                    for dataset in range(3)
                    for part in ("fill", "border")
                ],
            },
        )

    with target.open("rb") as result:
        expected = {(z, x, y): path for _, z, x, y, path in entries}
        for coordinate, payload in all_tiles(MmapSource(result)):
            assert gzip.decompress(payload) == expected.pop(coordinate).read_bytes()
        assert not expected

    digest = hashlib.sha256(target.read_bytes()).hexdigest()
    print(f"Validated {len(entries)} PMTiles entries, {target.stat().st_size} bytes, sha256={digest}")


if __name__ == "__main__":
    main()
