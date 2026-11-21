import {readFile} from 'node:fs/promises';

const pages = [
  ['termsUrl', 'terms.html'],
  ['termsUrlEn', 'terms.en.html'],
  ['privacyUrl', 'privacy-policy.html'],
  ['privacyUrlEn', 'privacy-policy.en.html'],
];

export async function assertLegalPublication(target, fetchPage = fetch) {
  for (const [key, name] of pages) {
    const url = target[key];
    const path = new URL('../site_pub/legal/' + name, import.meta.url);
    const expected = (await readFile(path, 'utf8')).replaceAll('\r\n', '\n');
    if (key.startsWith('termsUrl')) {
      const version = expected.match(/<p class="meta">Version ([^,\s<]+),/)?.[1];
      if (version !== target.requiredVersion) {
        throw new Error(`Gate version ${target.requiredVersion} differs from ${name} (${version}).`);
      }
    }
    const response = await fetchPage(url, {
      redirect: 'follow',
      headers: {'Cache-Control': 'no-cache'},
      signal: AbortSignal.timeout(30000),
    });
    if (response.status !== 200 ||
        (await response.text()).replaceAll('\r\n', '\n') !== expected) {
      throw new Error(`Refusing to arm: ${url} does not serve the release copy of ${name} (HTTP ${response.status}).`);
    }
  }
}
