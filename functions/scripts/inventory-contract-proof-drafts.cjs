// Build Functions first. Defaults to a read-only inventory using ADC.
"use strict";
const {parseArgs} = require("node:util");
const {initializeApp} = require("firebase-admin/app");
const {getStorage} = require("firebase-admin/storage");

async function main() {
  const {values} = parseArgs({options: {
    project: {type: "string"}, bucket: {type: "string"},
    enqueue: {type: "boolean", default: false},
  }});
  if (!values.project || !values.bucket) throw Error("Specify --project and --bucket");
  const app = initializeApp({projectId: values.project, storageBucket: values.bucket});
  const bucket = getStorage(app).bucket();
  if (![values.project + ".appspot.com", values.project + ".firebasestorage.app"].includes(bucket.name)) {
    throw Error("Expected the default storage bucket for the selected Firebase project.");
  }
  const {trackContractProofDraft} = require("../lib/contract_proof_actions");
  const counts = {submitted: 0, tracked: 0, unsubmitted: 0};
  for await (const file of bucket.getFilesStream({prefix: "identityDocuments/"})) {
    if (!file.name.includes("/contractProofs/")) continue;
    const result = await trackContractProofDraft(bucket.name, file.name,
      new Date(file.metadata.timeCreated), values.enqueue);
    if (result !== "ignored") counts[result]++;
  }
  console.log(JSON.stringify({project: values.project, bucket: bucket.name, ...counts}));
}
main().catch(error => { console.error("Inventory failed", error.code || error.message); process.exitCode = 1; });
