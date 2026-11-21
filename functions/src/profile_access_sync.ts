/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */

import {isDeepStrictEqual} from "node:util";
import {onDocumentWritten} from "firebase-functions/v2/firestore";
import {db} from "./firebase";
import {LOW_CPU_REGION_OPTIONS} from "./function_runtime";

/**
 * Le compte dont la protection decide de l'audience d'une video.
 *
 * Le joueur concerne, et non l'auteur du depot. Les deux coincidaient tant
 * qu'un joueur etait seul a pouvoir deposer ; des lors qu'un club depose une
 * video *sur* un de ses joueurs, partir de l'auteur donne la protection du
 * club a une video de mineur, c'est-a-dire aucune, et la video entre dans le
 * fil public.
 *
 * Le repli sur l'auteur est le cas normal et reste majoritaire : un joueur qui
 * depose sa propre video est a la fois l'auteur et le sujet.
 *
 * @param {FirebaseFirestore.DocumentData} video Document video.
 * @return {string|null} uid du sujet, ou null si le document est inutilisable.
 */
export function videoSubjectUid(
  video: FirebaseFirestore.DocumentData | undefined,
): string | null {
  const playerUid = video?.playerUid;
  if (typeof playerUid === "string" && playerUid) return playerUid;
  const uid = video?.uid;
  if (typeof uid === "string" && uid) return uid;
  return null;
}

/**
 * Public audience shared by profile writes, moderation and video triggers.
 * @param {FirebaseFirestore.DocumentData|undefined} profile Subject profile.
 * @param {FirebaseFirestore.DocumentData} video Video document.
 * @return {boolean} Whether the video may enter the public audience.
 */
export function publicVideoAudience(
  profile: FirebaseFirestore.DocumentData | undefined,
  video: FirebaseFirestore.DocumentData,
): boolean {
  return profile?.isMinorProfile === false &&
    profile.authDisabled !== true && profile.estActif !== false &&
    profile.profilePublic !== false &&
    !(video.playerConsentRequired === true && video.playerConsentAt == null);
}

// List rules cannot look up an unknown document owner. These server-maintained
// fields let queries prove their audience before Firestore reads any results.
export async function readProfileAccess(
  tx: FirebaseFirestore.Transaction,
  uid: string,
) {
  // Deux requetes, parce qu'une video concernant ce compte peut avoir ete
  // deposee par son club. Ne lire que `uid` laisserait les videos deposees
  // par un club hors de la resynchronisation : le jour ou un joueur devient
  // mineur ou perd son consentement, sa propre video serait masquee et celle
  // de son club resterait visible.
  const [authored, featured] = await Promise.all([
    tx.get(db.collection("videos").where("uid", "==", uid)),
    tx.get(db.collection("videos").where("playerUid", "==", uid)),
  ]);
  const byId = new Map<string, FirebaseFirestore.QueryDocumentSnapshot>();
  for (const doc of [...authored.docs, ...featured.docs]) {
    byId.set(doc.id, doc);
  }
  const videos = {docs: [...byId.values()]};
  const conversations = await tx.get(db.collection("conversations")
    .where("utilisateurIds", "array-contains", uid));
  const peerIds = new Set<string>();
  for (const doc of conversations.docs) {
    for (const id of doc.data().utilisateurIds ?? []) {
      if (typeof id === "string" && id !== uid) peerIds.add(id);
    }
  }
  const peers = peerIds.size ? await tx.getAll(
    ...[...peerIds].map((id) => db.collection("users").doc(id)),
  ) : [];
  return {videos, conversations, peers};
}

export function writeProfileAccess(
  tx: FirebaseFirestore.Transaction,
  uid: string,
  profile: FirebaseFirestore.DocumentData,
  related: Awaited<ReturnType<typeof readProfileAccess>>,
) {
  for (const doc of related.videos.docs) {
    // Un profil club ne decide jamais de l'audience de ses joueurs.
    if (videoSubjectUid(doc.data()) !== uid) continue;
    const publicFeedVisible = publicVideoAudience(profile, doc.data());
    if (doc.data().publicFeedVisible !== publicFeedVisible) {
      tx.update(doc.ref, {publicFeedVisible});
    }
  }
  const adults = new Set(related.peers.filter((peer) =>
    peer.exists && peer.data()?.isMinorProfile === false,
  ).map((peer) => peer.id));
  if (profile.isMinorProfile === false) adults.add(uid);
  for (const doc of related.conversations.docs) {
    const ids = doc.data().utilisateurIds;
    const readableBy = Array.isArray(ids) && ids.length === 2 &&
      ids.every((id) => adults.has(id)) ? ids : [];
    if (!isDeepStrictEqual(doc.data().readableBy, readableBy)) {
      tx.update(doc.ref, {readableBy});
    }
  }
}

export const syncVideoAudience = onDocumentWritten(
  {...LOW_CPU_REGION_OPTIONS, document: "videos/{videoId}"},
  async (event) => {
    if (!event.data?.after.exists) return;
    const ref = db.collection("videos").doc(event.params.videoId);
    await db.runTransaction(async (tx) => {
      const video = await tx.get(ref);
      if (!video.exists) return;
      // Le sujet, pas l'auteur : voir videoSubjectUid. Une video de mineur
      // deposee par son club entrait sinon dans le fil public, le club
      // n'etant jamais mineur.
      const subjectUid = videoSubjectUid(video.data());
      if (!subjectUid) return;
      const owner = await tx.get(db.collection("users").doc(subjectUid));
      const publicFeedVisible = publicVideoAudience(
        owner.data(), video.data()!,
      );
      if (video.data()?.publicFeedVisible !== publicFeedVisible) {
        tx.update(ref, {publicFeedVisible});
      }
    });
  },
);
