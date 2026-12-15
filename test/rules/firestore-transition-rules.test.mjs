import {readFileSync} from "node:fs";
import {resolve} from "node:path";
import {initializeTestEnvironment, assertFails, assertSucceeds} from
  "@firebase/rules-unit-testing";
import {doc, getDoc, setDoc, updateDoc, deleteDoc, serverTimestamp} from "firebase/firestore";

const env = await initializeTestEnvironment({
  projectId: "demo-adfoot",
  firestore: {
    host: "127.0.0.1", port: 8080,
    rules: readFileSync(resolve("firestore.transition.rules"), "utf8"),
  },
});
try {
  await env.withSecurityRulesDisabled(async (context) => {
    const db = context.firestore();
    await setDoc(doc(db, "users", "club"), {role: "club", authDisabled: false});
    await setDoc(doc(db, "config", "opportunity_privacy"), {enabled: true});
    for (const kind of ["events", "offres"]) {
      const owner = kind === "events" ? "organisateur" : "recruteur";
      await setDoc(doc(db, kind, "private"), {
        [owner]: {uid: "club"}, privateParticipation: true, participantCount: 1,
      });
    }
    for (const uid of ["alice", "bob"]) {
      await setDoc(doc(db, "users", uid), {
        nom: uid, role: "joueur", estActif: true, authDisabled: false, isMinorProfile: uid === "bob",
      });
      await setDoc(doc(db, "public_profiles", uid), {
        nom: uid, role: "joueur", profilePublic: true,
      });
    }
    await setDoc(doc(db, "users", "alice", "following", "bob"), {
      followerUid: "alice", followingUid: "bob", active: true,
    });
    await setDoc(doc(db, "conversations", "alice_bob"), {
      utilisateurIds: ["alice", "bob"],
    });
  });
  const alice = env.authenticatedContext("alice").firestore();
  const bob = env.authenticatedContext("bob").firestore();
  const outsider = env.authenticatedContext("outsider").firestore();
  const club = env.authenticatedContext("club").firestore();
  for (const kind of ["events", "offres"]) {
    const owner = kind === "events" ? "organisateur" : "recruteur";
    const roster = kind === "events" ? "participants" : "candidats";
    const payload = {[owner]: {uid: "club"}, statut: kind === "events" ? "ouvert" : "ouverte"};
    const fresh = doc(club, kind, "new");
    await assertFails(setDoc(fresh, {...payload, privateParticipation: true}));
    await assertFails(setDoc(fresh, {...payload, [roster]: [{uid: "alice"}]}));
    await assertSucceeds(setDoc(fresh, {...payload, [roster]: []}));
    const join = (db, uid) => updateDoc(doc(db, kind, "new"), {[roster]: [{uid}]});
    await assertFails(join(bob, "bob"));
    await updateDoc(fresh, {dateFin: new Date(0)});
    await assertFails(join(alice, "alice"));
    await updateDoc(fresh, {dateFin: new Date(Date.now() + 3600000)});
    if (kind === "events") {
      await updateDoc(fresh, {capacity: "0"});
      await assertFails(join(alice, "alice"));
      await updateDoc(fresh, {capacity: "1", estPublic: false});
      await assertFails(join(alice, "alice"));
      await updateDoc(fresh, {estPublic: true});
    }
    await env.withSecurityRulesDisabled(async (context) => {
      const block = doc(context.firestore(), "blocks", "club_alice");
      await setDoc(block, {blockerUid: "club", blockedUid: "alice"});
      await assertFails(join(alice, "alice"));
      await deleteDoc(block);
    });
    await assertSucceeds(join(alice, "alice"));
    const ref = doc(club, kind, "private");
    await assertSucceeds(updateDoc(ref, {titre: "Camp"}));
    for (const patch of [{participantCount: 5}, {privateParticipation: false},
      {[owner]: {uid: "bob"}}, {[roster]: [{uid: "alice"}]}, {viewedBy: ["alice"]}]) {
      await assertFails(updateDoc(ref, patch));
    }
  }

  // Old clients continue to read users; new clients read projections/edges.
  await assertSucceeds(getDoc(doc(alice, "users", "bob")));
  await assertSucceeds(getDoc(doc(alice, "public_profiles", "bob")));
  await assertSucceeds(getDoc(doc(alice, "users", "alice", "following", "bob")));
  await assertFails(getDoc(doc(bob, "users", "alice", "following", "bob")));
  await assertFails(getDoc(doc(outsider, "public_profiles", "bob")));
  await assertFails(setDoc(doc(alice, "public_profiles", "alice"), {nom: "forged"}));

  // Blocking is directional and only its owner can remove it.
  await assertSucceeds(setDoc(doc(alice, "blocks", "alice_bob"), {
    blockerUid: "alice", blockedUid: "bob", createdAt: serverTimestamp(),
  }));
  await assertFails(setDoc(doc(bob, "conversations", "alice_bob", "messages", "blocked"), {
    expediteurId: "bob", destinataireId: "alice", contenu: "hello",
  }));
  await assertFails(deleteDoc(doc(bob, "blocks", "alice_bob")));
  await assertSucceeds(deleteDoc(doc(alice, "blocks", "alice_bob")));
  await assertSucceeds(setDoc(doc(bob, "conversations", "alice_bob", "messages", "after"), {
    expediteurId: "bob", destinataireId: "alice", contenu: "hello",
  }));
  console.log("Transition rules: profiles, blocks and opportunity participation passed");
} finally {
  await env.cleanup();
}
