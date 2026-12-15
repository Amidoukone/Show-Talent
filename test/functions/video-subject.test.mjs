import test from 'node:test';
import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  videoSubjectUid,
  publicVideoAudience,
} = require('../../functions/lib/profile_access_sync.js');
const {publicProfileChanged} = require('../../functions/lib/public_profile_projection.js');
const {readOptimizationContext, optimizationCanProceed} = require('../../functions/lib/video_optimization_state.js');

test('optimization binds the author, subject and original submission timestamp', () => {
  const data = {uid:'club',playerUid:'player',createdAt:new Date('2026-11-01'),optimized:false,status:'processing'};
  const expected = readOptimizationContext(data);
  assert.equal(optimizationCanProceed({...data},expected),true);
  for (const change of [{uid:'other'},{playerUid:'other'},{createdAt:new Date('2026-11-02')}]) {
    assert.equal(optimizationCanProceed({...data,...change},expected),false);
  }
  assert.equal(readOptimizationContext(undefined),null);
  assert.equal(optimizationCanProceed(undefined,expected),false);
});

test('optimization cannot downgrade a finished submission', () => {
  const data = {uid:'player',status:'processing',optimized:false};
  const expected = readOptimizationContext(data);
  assert.equal(optimizationCanProceed({...data,status:'ready'},expected),false);
  assert.equal(optimizationCanProceed({...data,status:'under_review',optimized:true},expected),false);
  assert.equal(optimizationCanProceed({...data,status:'hidden'},expected),true);
});

test('the public audience respects account state, privacy and video consent', () => {
  const adult = {isMinorProfile:false};
  assert.equal(publicVideoAudience(adult,{}),true);
  for (const change of [{authDisabled:true},{estActif:false},{profilePublic:false},{isMinorProfile:true},
    {accountErasurePending:true},{managedPlayerArchived:true}]) {
    assert.equal(publicVideoAudience({...adult,...change},{}),false);
  }
  assert.equal(publicVideoAudience(adult,{playerConsentRequired:true,playerConsentAt:null}),false);
  const managed = {...adult, isManagedProfile: true};
  assert.equal(publicVideoAudience(managed, {}), false);
  assert.equal(publicVideoAudience({...managed, profileSubmittedAt: new Date()}, {}), true);
  assert.equal(publicVideoAudience(adult, {playerConsentRequired: true,
    playerConsentAt: new Date(), playerConsentDecision: 'refused'}), false);
  // Even without a submitted public profile, related videos need a sync.
  const unsubmitted = {...adult, profileSubmissionRequired: true};
  for (const change of [{authDisabled:true},{estActif:false},{profilePublic:false}]) {
    assert.equal(publicProfileChanged('player',unsubmitted,{...unsubmitted,...change}),true);
  }
});

/// Le sujet d'une video decide de son audience, pas l'auteur du depot.
///
/// Les deux coincidaient tant qu'un joueur etait seul a pouvoir deposer. Des
/// lors qu'un club depose une video *sur* un de ses joueurs, partir de
/// l'auteur donne la protection du club a une video de mineur, c'est-a-dire
/// aucune, et la video entre dans le fil public.
test('le joueur concerne prime sur l auteur du depot', () => {
  assert.equal(
    videoSubjectUid({uid: 'club-1', playerUid: 'player-1'}),
    'player-1',
  );
});

test('sans joueur concerne, l auteur est le sujet', () => {
  // Le cas majoritaire, et il reste inchange : un joueur qui depose sa propre
  // video est a la fois l'auteur et le sujet. La quasi totalite des videos
  // existantes ne portent pas playerUid, et elles doivent continuer de
  // fonctionner sans migration.
  assert.equal(videoSubjectUid({uid: 'player-1'}), 'player-1');
  assert.equal(videoSubjectUid({uid: 'player-1', playerUid: null}), 'player-1');
  assert.equal(videoSubjectUid({uid: 'player-1', playerUid: ''}), 'player-1');
  assert.equal(videoSubjectUid({uid: 'player-1', playerUid: 42}), 'player-1');
});

test('un document inutilisable ne designe personne', () => {
  // Mieux vaut ne rien synchroniser que de synchroniser sur le mauvais
  // compte : l'appelant s'arrete, la video garde son audience precedente.
  for (const raw of [undefined, {}, {uid: ''}, {uid: 42}, {playerUid: 7}]) {
    assert.equal(videoSubjectUid(raw), null);
  }
});


test('le callable de suppression accepte le joueur montre', () => {
  // La regle Firestore l autorise depuis e36d248, et le callable le refusait
  // encore a tout autre que l auteur : l interesse n avait aucun recours
  // contre une sequence qui le montre, alors que les deux fichiers sont deux
  // miroirs de la meme politique.
  const actions = readFileSync(
    new URL('../../functions/src/actions.ts', import.meta.url),
    'utf8',
  );
  const start = actions.indexOf('export const deleteVideo');
  const end = actions.indexOf('export const shareVideo', start);
  const body = actions.slice(start, end);

  assert.match(body, /videoSubjectUid\(data\)/);
  assert.match(body, /ownerId !== uid && subjectId !== uid/);
});
