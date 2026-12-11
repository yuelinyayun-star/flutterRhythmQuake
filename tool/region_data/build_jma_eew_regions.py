"""Index the existing JMA EEW forecast polygons without simplifying any rings."""

import json
from pathlib import Path

from build_region_assets import _build_polygon_features


def main():
    source = Path("assets/maps/jp.eew.topo.json")
    topology = json.loads(source.read_text(encoding="utf-8"))
    sx, sy = topology["transform"]["scale"]
    tx, ty = topology["transform"]["translate"]
    arcs = []
    for arc in topology["arcs"]:
        x = y = 0
        points = []
        for dx, dy in arc:
            x += dx
            y += dy
            points.append((x * sx + tx, y * sy + ty))
        arcs.append(points)

    def ring(refs):
        points = []
        for index in refs:
            segment = arcs[index] if index >= 0 else arcs[~index][::-1]
            if points and points[-1] != segment[0]:
                raise ValueError("Unconnected JMA forecast arcs")
            points.extend(segment[1:] if points else segment)
        if points[0] != points[-1]:
            raise ValueError("Unclosed JMA forecast ring")
        return points

    features = []
    for geometry in topology["objects"]["region"]["geometries"]:
        kind = geometry["type"]
        polygons = geometry["arcs"]
        if kind == "Polygon":
            polygons = [polygons]
        elif kind != "MultiPolygon":
            raise ValueError(f"Unexpected JMA forecast geometry: {kind}")
        features.append({
            "name": geometry["properties"]["name"],
            "geometry": {
                "type": "MultiPolygon",
                "coordinates": [[ring(refs) for refs in polygon] for polygon in polygons],
            },
        })
    _build_polygon_features(
        features,
        Path("assets/regions/jma_eew_regions.bin"),
        lambda feature: feature["name"],
        double_precision=True,
    )


if __name__ == "__main__":
    main()
