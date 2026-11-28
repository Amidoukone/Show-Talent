// Run from functions/ with an explicit bucket and Application Default Credentials.
// The default mode only counts affected objects. Never log tokens or filenames.
"use strict";

const {parseArgs} = require("node:util");
const {initializeApp} = require("firebase-admin/app");
const {getStorage} = require("firebase-admin/storage");

async function reviewPrivateDocuments(bucket, apply = false) {
  const counts = {scanned: 0, needsUpdate: 0, updated: 0, failed: 0};
  for (const prefix of ["identityDocuments/", "clubAgreements/"]) {
    for await (const file of bucket.getFilesStream({prefix})) {
      if (!/^identityDocuments\/[^/]+\/contractProofs\/[^/]+$/.test(file.name) &&
          !/^clubAgreements\/[^/]+\/[^/]+$/.test(file.name)) continue;
      counts.scanned++;
      try {
        const [meta] = await file.getMetadata();
        const hasToken = Boolean(meta.metadata?.firebaseStorageDownloadTokens);
        if (!hasToken && meta.cacheControl === "private, no-store") continue;
        counts.needsUpdate++;
        if (!apply) continue;
        if (!meta.generation || !meta.metageneration) throw Error("Missing version");
        await file.setMetadata({
          cacheControl: "private, no-store",
          ...(hasToken ? {metadata: {firebaseStorageDownloadTokens: null}} : {}),
        }, {ifGenerationMatch: meta.generation, ifMetagenerationMatch: meta.metageneration});
        const [verified] = await file.getMetadata();
        if (verified.cacheControl !== "private, no-store" ||
            verified.metadata?.firebaseStorageDownloadTokens) {
          throw Object.assign(Error("Private metadata change was not effective"),
            {code: "metadata-verification-failed"});
        }
        counts.updated++;
      } catch (error) {
        counts.failed++;
        console.error("Private document metadata unavailable", {code: error.code ?? "unknown"});
      }
    }
  }
  return counts;
}

module.exports = {reviewPrivateDocuments};

if (require.main === module) {
  const {values} = parseArgs({options: {
    bucket: {type: "string"}, apply: {type: "boolean", default: false},
  }});
  if (!values.bucket || !/^[a-z0-9][a-z0-9.-]+$/.test(values.bucket)) {
    throw Error("Pass the target bucket explicitly with --bucket <name>.");
  }
  const app = initializeApp({storageBucket: values.bucket});
  reviewPrivateDocuments(getStorage(app).bucket(), values.apply).then((counts) => {
    console.log(JSON.stringify({bucket: values.bucket, apply: values.apply, ...counts}));
    if (counts.failed) process.exitCode = 1;
  }).catch((error) => {
    console.error("Private document inventory failed", {code: error.code ?? "unknown"});
    process.exitCode = 1;
  });
}
