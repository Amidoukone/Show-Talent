import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const {
  isAbandonedProcessingSession,
  isPendingReviewVideo,
  ABANDONED_PROCESSING_MINUTES,
} = require('../../functions/lib/upload_session.js');

function timestamp(msAgo) {
  const ms = Date.now() - msAgo;
  return { toMillis: () => ms };
}

/// Un depot que `finalizeUpload` n'a jamais atteint (reseau coupe, appli
/// tuee en cours de transfert) reste sur status "processing" pour toujours.
/// Recette staging, 2026-11-25 : un seul de ces fantomes a suffi, avec
/// MAX_CONCURRENT_VIDEO_UPLOADS=1, a bloquer tout nouveau depot pour ce
/// joueur -- pour lui-meme comme pour son club.
test('un depot "processing" tres ancien est abandonne', () => {
  const freshMs = (ABANDONED_PROCESSING_MINUTES - 1) * 60 * 1000;
  const staleMs = (ABANDONED_PROCESSING_MINUTES + 1) * 60 * 1000;

  assert.equal(
    isAbandonedProcessingSession({ status: 'processing', createdAt: timestamp(freshMs) }),
    false,
    'un depot encore dans sa fenetre normale ne doit pas etre traite comme un fantome',
  );
  assert.equal(
    isAbandonedProcessingSession({ status: 'processing', createdAt: timestamp(staleMs) }),
    true,
  );
});

test("un statut autre que 'processing' n'est jamais abandonne", () => {
  for (const status of ['ready', 'under_review', 'hidden', undefined]) {
    assert.equal(
      isAbandonedProcessingSession({ status, createdAt: timestamp(10 * 24 * 60 * 60 * 1000) }),
      false,
    );
  }
});

test('createdAt absent se traite en echec ouvert (jamais en blocage)', () => {
  // timestampToMillis renvoie 0 sur une valeur manquante : Date.now() - 0 est
  // enorme, donc le depot est traite comme abandonne plutot que comme bloquant
  // indefiniment un compte sur une lecture incomplete.
  assert.equal(
    isAbandonedProcessingSession({ status: 'processing' }),
    true,
  );
});

/// Le joueur qui refuse une video deposee par son club ne doit plus jamais
/// revoir ce fantome compter contre son plafond d'uploads en cours -- le
/// document reste (piece d'un eventuel litige), mais il arrete de bloquer.
test('une video refusee par le joueur ne compte plus comme en revue', () => {
  const fresh = {
    status: 'processing',
    createdAt: timestamp(60 * 1000),
    playerConsentDecision: 'refused',
  };
  assert.equal(isPendingReviewVideo(fresh), false);
});

test('un depot abandonne ne compte plus comme en revue', () => {
  const stale = {
    status: 'processing',
    createdAt: timestamp((ABANDONED_PROCESSING_MINUTES + 5) * 60 * 1000),
  };
  assert.equal(isPendingReviewVideo(stale), false);
});

test('un depot recent et non refuse compte toujours comme en revue', () => {
  const fresh = { status: 'processing', createdAt: timestamp(60 * 1000) };
  assert.equal(isPendingReviewVideo(fresh), true);
});
