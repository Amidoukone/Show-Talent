// Local fixtures only. Never contact a messaging service.
const assert = require('node:assert/strict');
const {mock} = require('node:test');
assert.equal(process.env.GCLOUD_PROJECT, 'demo-adfoot');
for (const key of ['FIRESTORE_EMULATOR_HOST','FIREBASE_STORAGE_EMULATOR_HOST']) {
  assert.match(process.env[key] || '', /^(127\.0\.0\.1|localhost):\d+$/);
}
const {db, messaging} = require('../../functions/lib/firebase');
assert.equal(db.projectId, 'demo-adfoot');
const {purgeAccountData} = require('../../functions/lib/admin_account_actions');
const {drainPushCampaigns,enqueueFanoutCampaign} = require('../../functions/lib/fanout_campaigns');
const calls = [];
mock.method(messaging,'sendEachForMulticast',async ({tokens}) => {
  calls.push(tokens.length);
  return {successCount:tokens.length, failureCount:0, responses:tokens.map(()=>({success:true}))};
});
async function main(){
  const uid = 'audit-club';
  const owner = db.doc('users/'+uid);
  const event = db.doc('events/audit-event');
  const campaign = db.doc('push_campaigns/event_audit-event');
  const receipt = db.doc('push_message_receipts/audit-thread/messages/audit-msg');
  await owner.set({uid,role:'club',isMinorProfile:false});
  await event.set({organisateur:{uid},statut:'ouvert'});
  await receipt.set({senderUid:uid,recipientUid:'audit-player',createdAt:new Date()});
  await enqueueFanoutCampaign({contextType:'event',contextData:event.id,senderUid:uid,title:'Test',body:'Test'});
  await purgeAccountData(uid);
  assert.equal((await owner.get()).exists,false);
  assert.equal((await event.get()).exists,false);
  console.log('AUDIT after purge', {receipt:(await receipt.get()).exists,campaign:(await campaign.get()).get('status')});
  await db.doc('public_profiles/audit-player').set({isMinorProfile:false,isSearchable:true});
  await db.doc('user_push_tokens/audit-player').set({token:'synthetic'});
  await drainPushCampaigns.run({});
  console.log('AUDIT simulated sends after purge',calls,(await campaign.get()).get('outcome'));
  await db.doc('user_push_tokens/audit-player').delete();
  await db.doc('users/owner').set({role:'club'});
  await db.doc('events/empty-audience').set({organisateur:{uid:'owner'},statut:'ouvert'});
  await enqueueFanoutCampaign({contextType:'event',contextData:'empty-audience',senderUid:'owner',title:'Test',body:'Test'});
  await drainPushCampaigns.run({});
  const row=(await db.doc('push_campaigns/event_empty-audience').get()).data();
  console.log('AUDIT no device',row.targeted,row.sent,row.failed,row.outcome);
  assert.equal(row.outcome,'no_targets');
  assert.equal(row.withoutDevices,1);
  assert.equal(row.targeted,0);
  assert.equal((await campaign.get()).exists,false);
  await db.doc('user_push_tokens/audit-player').set({token:'synthetic'});
  for (const reason of ['closed','recreated','suspended']) {
    const ref = db.doc('offres/'+reason);
    const data = {recruteur:{uid:'owner'},statut:'ouverte'};
    await ref.set(data);
    await enqueueFanoutCampaign({contextType:'offre',contextData:reason,senderUid:'owner',title:'Test',body:'Test'});
    if(reason==='closed') await ref.update({statut:'fermee'});
    if(reason==='recreated') {await ref.delete();await ref.set(data);}
    if(reason==='suspended') await db.doc('users/owner').update({authDisabled:true});
    await drainPushCampaigns.run({});
    assert.equal((await db.doc('push_campaigns/offre_'+reason).get()).get('status'),'cancelled');
  }
  assert.deepEqual({
    identifyingReceipt:(await receipt.get()).get('senderUid') === uid,
    sendsAfterPurge:calls.length,
    emptyMarkedDelivered:row.outcome === 'delivered',
  }, {identifyingReceipt:false, sendsAfterPurge:0, emptyMarkedDelivered:false});
}
main().catch(e=>{console.error(e);process.exitCode=1;}).finally(async()=>{mock.restoreAll();await db.terminate();});
