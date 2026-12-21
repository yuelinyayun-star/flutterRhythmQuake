import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';

const requireFrom = process.env.RQ_VECTOR_NODE_MODULES
  ? createRequire(path.join(path.resolve(process.env.RQ_VECTOR_NODE_MODULES), 'package.json'))
  : createRequire(import.meta.url);
const geojsonvtMod = requireFrom('geojson-vt');
const geojsonvt = geojsonvtMod.default ?? geojsonvtMod;
const { feature, transform } = requireFrom('topojson-client');
const vtpbf = requireFrom('vt-pbf');

const repoRoot = path.resolve(import.meta.dirname, '..', '..');
const kaDir = path.join(repoRoot, 'assets', 'maps', 'ka');
const outTilesDir = process.argv[2]
  ? path.resolve(process.argv[2])
  : path.join(repoRoot, 'tmp', 'vector_tile_tool', 'tiles_repro');

const inputs = [
  {
    name: 'medium.global.modified.topo.json',
    sha256: '95d0495902b6ca977b0f5cbb5e733ee8cc55c15ef2182dcf5509dec1c3b0e955',
  },
  {
    name: 'jp.pref.topo.json',
    sha256: '0a78934167d64f112a64393be3ed3a276c0584e3e56fc46ea3791049790bea0b',
  },
  {
    name: 'cn.province.topo.json',
    sha256: '4b64a2d342c1017b1b571a4e02c92bafac0e114e9f3c31860b1b1bba4dc56965',
  },
];

const extent = 4096;
const maximumZoom = 8;
const features = [];

for (const [dataset, input] of inputs.entries()) {
  const bytes = readFileSync(path.join(kaDir, input.name));
  const actualHash = createHash('sha256').update(bytes).digest('hex');
  if (actualHash !== input.sha256) {
    throw new Error(
      `SHA256 mismatch for ${input.name}: expected ${input.sha256}, got ${actualHash}`,
    );
  }
  const topology = JSON.parse(bytes.toString('utf8'));
  const polygons = feature(topology, topology.objects.region);
  for (const polygon of polygons.features) {
    const { type, coordinates } = polygon.geometry;
    for (const rings of type === 'Polygon' ? [coordinates] : coordinates) {
      features.push({
        type: 'Feature',
        geometry: { type: 'Polygon', coordinates: rings },
        properties: { dataset },
      });
    }
  }
  // Preserve deduplicated shared arcs per dataset so boundaries never double-stroke.
  const used = new Set();
  function collect(geometry) {
    if (geometry.type === 'GeometryCollection') {
      geometry.geometries.forEach(collect);
    } else {
      for (const index of geometry.arcs.flat(Infinity)) {
        used.add(index < 0 ? ~index : index);
      }
    }
  }
  collect(topology.objects.region);
  for (const index of [...used].sort((a, b) => a - b)) {
    const coordinates = topology.arcs[index].map(transform(topology.transform));
    if (coordinates.length < 2) continue;
    features.push({
      type: 'Feature',
      geometry: { type: 'LineString', coordinates },
      properties: { dataset },
    });
  }
}

const index = geojsonvt(
  { type: 'FeatureCollection', features },
  {
    extent,
    buffer: extent / 64,
    // 0.5 CSS px at native zoom; z8 stays unsimplified with zero feature dropping.
    tolerance: extent / 512,
    maxZoom: maximumZoom,
    indexMaxZoom: maximumZoom,
    indexMaxPoints: 0,
  },
);

rmSync(outTilesDir, { recursive: true, force: true });
let tileCount = 0;
let totalBytes = 0;

for (const { z, x, y } of index.tileCoords) {
  const tile = index.getTile(z, x, y);
  if (!tile || !tile.features.length) continue;
  const layers = {};
  for (const item of tile.features) {
    const name = `dataset${item.tags.dataset}_${item.type === 3 ? 'fill' : 'border'}`;
    const layer = (layers[name] ??= { features: [] });
    layer.features.push({ ...item, tags: {} });
  }
  const directory = path.join(outTilesDir, String(z), String(x));
  mkdirSync(directory, { recursive: true });
  const payload = vtpbf.fromGeojsonVt(layers, { version: 2, extent });
  writeFileSync(path.join(directory, `${y}.pbf`), payload);
  tileCount++;
  totalBytes += payload.length;
}

console.log(`Generated ${tileCount} MVT tiles (${totalBytes} bytes) into ${outTilesDir}`);
