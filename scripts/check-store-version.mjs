import {readFileSync} from 'node:fs';
import {resolve, dirname} from 'node:path';
import {fileURLToPath, pathToFileURL} from 'node:url';

export function checkStoreVersion(pubspec, baseline, platforms = ['android', 'ios']) {
  const match = /^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$/m.exec(pubspec);
  if (!match) throw new Error('Expected an explicit version and build in pubspec.yaml.');
  const [, version, rawBuild] = match;
  const build = Number(rawBuild);
  const compare = (left, right) => {
    const l = left.split('.').map(Number);
    const r = right.split('.').map(Number);
    for (let i = 0; i < 3; i++) if (l[i] !== r[i]) return l[i] - r[i];
    return 0;
  };
  for (const platform of platforms) {
    const previous = baseline[platform];
    if (!previous || !Number.isSafeInteger(previous.build) || !/^\d+\.\d+\.\d+$/.test(previous.version)) {
      throw new Error('Invalid published baseline: ' + platform);
    }
    if (build <= previous.build || compare(version, previous.version) <= 0) {
      throw new Error(`${platform}: ${version}+${build} must exceed published ${previous.version}+${previous.build}.`);
    }
  }
  return {version, build, platforms};
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
  const args = process.argv.slice(2);
  if (args.length && !(args.length === 2 && args[0] === '--platform' && ['android', 'ios'].includes(args[1]))) throw new Error('Use --platform android|ios or no arguments.');
  const result = checkStoreVersion(
    readFileSync(resolve(root, 'pubspec.yaml'), 'utf8'),
    JSON.parse(readFileSync(resolve(root, 'config/store-release-baseline.json'), 'utf8')),
    args.length ? [args[1]] : undefined,
  );
  console.log(`Store version check passed: ${result.version}+${result.build} (${result.platforms.join(', ')}).`);
}
