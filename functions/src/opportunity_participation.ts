/* eslint-disable linebreak-style */
/* eslint-disable require-jsdoc */
/* eslint-disable max-len */
import {accountUnavailable} from "./account_access";
import {onCall, HttpsError} from "firebase-functions/v2/https";
import {onDocumentCreated, onDocumentDeleted} from "firebase-functions/v2/firestore";
import {FieldPath, Timestamp} from "firebase-admin/firestore";
import {onSchedule} from "firebase-functions/v2/scheduler";
import {db, fieldValue} from "./firebase";
import {isSafeDocumentId, isActiveAdminProfile, isPrivilegedClaims} from "./admin_account_support";
import {resolveCallableAuth} from "./callable_auth";
import {MOBILE_CALLABLE_OPTIONS, LOW_CPU_REGION_OPTIONS} from "./function_runtime";

type Row = Record<string, unknown>;
type Kind = "offres" | "events";
const definition = {
  offres: {owner: "recruteur", views: "vues", open: "ouverte",
    legacy: ["candidats", "participants", "applications"]},
  events: {owner: "organisateur", views: "views", open: "ouvert",
    legacy: ["participants", "inscrits", "candidats"]},
} as const;

function safeRow(uid: string, source: Row) {
  return {uid, nom: typeof source.nom === "string" ? source.nom : "",
    role: "joueur", photoProfil: typeof source.photoProfil === "string" ? source.photoProfil : ""};
}

function consistentRoster(members: Row[], count: unknown): boolean {
  if (members.length !== count) return false;
  const seen = new Set<string>();
  for (const row of members) {
    const uid = row?.uid;
    if (typeof uid !== "string" || !isSafeDocumentId(uid) || uid.trim() !== uid || seen.has(uid)) return false;
    seen.add(uid);
  }
  return true;
}

function relations(parent: FirebaseFirestore.DocumentSnapshot, snap: FirebaseFirestore.DocumentSnapshot) {
  const current = matchesGeneration(parent, snap);
  return {
    members: current && Array.isArray(snap.get("members")) ? snap.get("members") as Row[] : [],
    viewedBy: current && Array.isArray(snap.get("viewedBy")) ? snap.get("viewedBy") as string[] : [],
  };
}

// Keep the historical list for deduplication. New viewer IDs do not grow
// the roster document. A late delete must only remove its own generation.
function viewSet(parent: FirebaseFirestore.DocumentSnapshot) {
  const stamp = parent.createTime!;
  return parent.ref.collection("participation_views").doc(stamp.seconds + "_" + stamp.nanoseconds);
}

function matchesGeneration(parent: FirebaseFirestore.DocumentSnapshot, state: FirebaseFirestore.DocumentSnapshot) {
  const stamp = state.get("parentCreatedAt");
  return stamp instanceof Timestamp && parent.createTime?.isEqual(stamp) === true;
}

export const opportunityParticipation = onCall(MOBILE_CALLABLE_OPTIONS, async (request) => {
  const {uid, token} = await resolveCallableAuth(request);
  const {kind, ids, action} = request.data ?? {};
  if (kind !== "offres" && kind !== "events") throw new HttpsError("invalid-argument", "Type invalide.");
  if (!Array.isArray(ids) || !ids.length || ids.length > 50 ||
    !ids.every((id) => typeof id === "string" && isSafeDocumentId(id)) ||
    !["read", "join", "leave", "view", "select", "unselect"].includes(action) || (action !== "read" && ids.length !== 1)) {
    throw new HttpsError("invalid-argument", "Operation invalide.");
  }
  const selecting = action === "select" || action === "unselect";
  const memberUid = selecting ? request.data.participantUid : uid;
  if (selecting && (kind !== "events" || typeof memberUid !== "string" || !isSafeDocumentId(memberUid) || memberUid === uid)) {
    throw new HttpsError("invalid-argument", "Joueur invalide.");
  }
  const joining = action === "join" || action === "select";
  const spec = definition[kind as Kind];
  return db.runTransaction(async (tx) => {
    const caller = (await tx.get(db.collection("users").doc(uid))).data();
    if (!caller || accountUnavailable(caller)) throw new HttpsError("permission-denied", "Compte inactif.");
    const refs = [...new Set<string>(ids)].map((id) => db.collection(kind).doc(id));
    const parents = action === "read" ? await tx.getAll(...refs, {fieldMask: [
      "privateParticipation", "participantCount", "organisateur", "organisateurUid",
      "owner", "author", "ownerUid", "authorUid",
      "recruteur", "recruteurUid", "club", "clubUid", "userId",
    ]}) : await tx.getAll(...refs);
    const stateRefs = refs.map((ref) => ref.collection("participation_state").doc("relations"));
    const states = await tx.getAll(...stateRefs, {fieldMask: [
      "parentCreatedAt", action === "view" ? "viewedBy" : "members",
    ]});
    // Older clients expect a failed call for an incomplete roster. New clients
    // distinguish an unavailable entry (null) from a valid empty list.
    const partial = action === "read" && request.data.allowPartial === true;
    const result: Record<string, Row[] | null> = Object.create(null);
    for (const [index, parent] of parents.entries()) {
      if (partial) result[parent.id] = null;
      if (!parent.exists && action === "read") continue;
      if (parent.get("privateParticipation") !== true) {
        if (partial) continue;
        throw new HttpsError("failed-precondition", "Rechargez cette opportunité.");
      }
      const record = parent.data() ?? {};
      const legacyOwner = record.owner ?? record.author ?? (kind === "events" ? record.recruteur : record.club);
      const owner = record[spec.owner]?.uid ?? legacyOwner?.uid ?? record[spec.owner + "Uid"] ??
        record.ownerUid ?? record.authorUid ?? (kind === "events" ? record.recruteurUid : record.clubUid ?? record.userId);
      const selectionOnly = (record.estPublic ?? record.isPublic ?? record.public) === false;
      const state = states[index];
      // An unavailable roster must not be rendered as an empty one.
      if (!matchesGeneration(parent, state) ||
          !Array.isArray(state.get(action === "view" ? "viewedBy" : "members"))) {
        if (partial) continue;
        throw new HttpsError("failed-precondition", "Participations indisponibles.");
      }
      const {members, viewedBy} = relations(parent, state);
      // Compare the full roster and counter in one transaction, before scoping
      // the response to the caller. Views do not fetch the roster.
      if (action !== "view" && !consistentRoster(members, record.participantCount)) {
        if (partial) continue;
        throw new HttpsError("failed-precondition", "Participations indisponibles.");
      }
      if (action === "read") {
        const visible = uid === owner || (isActiveAdminProfile(caller) && isPrivilegedClaims(token)) ?
          members : members.filter((row) => row.uid === uid);
        result[parent.id] = visible.map((row) => safeRow(row.uid as string, row));
        continue;
      }
      if (selecting && (uid !== owner || !selectionOnly)) {
        throw new HttpsError("permission-denied", "Sélection réservée à l’organisateur.");
      }
      if (!selecting && uid === owner) {
        if (action === "view") continue;
        throw new HttpsError("permission-denied", "Action réservée aux joueurs.");
      }
      if (action === "view") {
        if (!viewedBy.includes(uid)) {
          const viewer = viewSet(parent).collection("viewers").doc(uid);
          if ((await tx.get(viewer)).exists) continue;
          tx.create(viewer, {viewed: true});
          tx.update(parent.ref, {[spec.views]: fieldValue.increment(1)});
        }
        continue;
      }
      const present = members.some((row) => row.uid === memberUid);
      if (joining === present) continue;
      const status = parent.get("statut") ?? parent.get("status");
      if (parent.get("archivedAt") != null || (status !== spec.open && status !== "open")) throw new HttpsError("failed-precondition", "Inscriptions closes.");
      let next: Row[];
      if (joining) {
        const member = selecting ? (await tx.get(db.collection("users").doc(memberUid))).data() : caller;
        if (!member || accountUnavailable(member) ||
            member.role !== "joueur" || member.isMinorProfile !== false) {
          throw new HttpsError("permission-denied", "Inscription réservée aux joueurs majeurs.");
        }
        const deadline = parent.get("dateFin") ?? parent.get("endDate") ??
          parent.get("expirationDate") ?? parent.get("expiresAt");
        const end = deadline instanceof Timestamp ? deadline.toMillis() :
          typeof deadline === "number" ? deadline : typeof deadline === "string" ? Date.parse(deadline) : NaN;
        if (deadline != null && (!Number.isFinite(end) || end <= Date.now())) {
          throw new HttpsError("failed-precondition", "Inscriptions closes.");
        }
        if (kind === "events") {
          const raw = record.capaciteMax ?? record.capacity ?? record.maxParticipants;
          const capacity = typeof raw === "number" ? Math.trunc(raw) :
            typeof raw === "string" && /^[+-]?\d+$/.test(raw) ? Number(raw) : NaN;
          if ((!selecting && selectionOnly) ||
            (raw != null && (!Number.isFinite(capacity) || members.length >= capacity))) {
            throw new HttpsError("failed-precondition", "Inscription indisponible.");
          }
        }
        if (typeof owner !== "string" || !isSafeDocumentId(owner)) {
          throw new HttpsError("failed-precondition", "Organisateur indisponible.");
        }
        const [publisher, ...blocks] = await tx.getAll(db.collection("users").doc(owner),
          db.collection("blocks").doc(memberUid + "_" + owner),
          db.collection("blocks").doc(owner + "_" + memberUid));
        if (accountUnavailable(publisher.data())) throw new HttpsError("failed-precondition", "Organisateur indisponible.");
        if (blocks.some((snap) => snap.exists)) throw new HttpsError("permission-denied", "Action indisponible.");
        next = [...members, safeRow(memberUid, member)];
      } else {
        // An organizer can still remove a player whose account has since closed.
        next = members.filter((row) => row.uid !== memberUid);
      }
      tx.update(state.ref, {members: next});
      tx.update(parent.ref, {participantCount: next.length, lastUpdated: fieldValue.serverTimestamp()});
    }
    return result;
  });
});

// The public document and the private state change in one transaction. A
// migration retry sees the marker and cannot overwrite newer registrations.
export async function migrateOpportunity(ref: FirebaseFirestore.DocumentReference, kind: Kind) {
  const spec = definition[kind];
  await db.runTransaction(async (tx) => {
    const control = await tx.get(rollout());
    const enabled = control.get("enabled") === true;
    const cursor = control.get(kind + "Cursor");
    if (!enabled && control.get(kind + "Complete") !== true &&
        (typeof cursor !== "string" || Buffer.compare(Buffer.from(ref.id), Buffer.from(cursor)) > 0)) return;
    const parent = await tx.get(ref);
    if (!parent.exists || parent.get("privateParticipation") === true) return;
    if (!enabled) {
      // A creation behind the checkpoint must be visited when the scan resumes.
      tx.update(control.ref, {[kind + "Cursor"]: null, [kind + "Complete"]: false});
      return;
    }
    const rosterKey = spec.legacy.find((key) => parent.get(key) != null);
    const rows = rosterKey && parent.get(rosterKey);
    const byUid = new Map<string, Row>();
    for (const row of Array.isArray(rows) ? rows : []) {
      if (row && typeof row.uid === "string" && isSafeDocumentId(row.uid)) {
        byUid.set(row.uid, safeRow(row.uid, row));
      }
    }
    const viewers = new Set<string>(Array.isArray(parent.get("viewedBy")) ?
      parent.get("viewedBy").filter((v: unknown) => typeof v === "string" && isSafeDocumentId(v)) : []);
    const uids = [...new Set([...byUid.keys(), ...viewers])];
    const erased = new Set<string>();
    for (let i = 0; i < uids.length; i += 100) {
      const batch = uids.slice(i, i + 100);
      const marks = await tx.getAll(...batch.map((u) => db.collection("account_deletion_pending").doc(u)),
        {fieldMask: ["state"]});
      const profiles = await tx.getAll(...batch.map((u) => db.collection("users").doc(u)),
        {fieldMask: ["nom", "photoProfil", "accountErasurePending"]});
      for (const profile of profiles) {
        if (!profile.exists || profile.get("accountErasurePending") === true) erased.add(profile.id);
        else if (byUid.has(profile.id)) byUid.set(profile.id, safeRow(profile.id, profile.data()!));
      }
      for (const mark of marks) if (mark.get("state") === "completed") erased.add(mark.id);
    }
    for (const id of erased) byUid.delete(id);
    tx.set(ref.collection("participation_state").doc("relations"), {members: [...byUid.values()],
      viewedBy: [...viewers].filter((id) => !erased.has(id)), parentCreatedAt: parent.createTime});
    const patch: Row = {privateParticipation: true, participantCount: byUid.size, viewedBy: fieldValue.delete()};
    for (const key of spec.legacy) patch[key] = fieldValue.delete();
    tx.update(ref, patch);
  });
}

function cleanupRelations(kind: Kind) {
  return onDocumentDeleted({...LOW_CPU_REGION_OPTIONS, document: kind + "/{id}", retry: true}, async (event) => {
    const deleted = event.data;
    if (!deleted) return;
    const ref = deleted.ref.collection("participation_state").doc("relations");
    await db.runTransaction(async (tx) => {
      const state = await tx.get(ref);
      if (matchesGeneration(deleted, state)) tx.delete(ref);
    });
    if (deleted.get("privateParticipation") === true) {
      await db.recursiveDelete(viewSet(deleted).collection("viewers"));
    }
  });
}
export const cleanupOfferRelations = cleanupRelations("offres");
export const cleanupEventRelations = cleanupRelations("events");

export async function erasePrivateParticipation(parent: FirebaseFirestore.DocumentReference, uid: string) {
  const ref = parent.collection("participation_state").doc("relations");
  await db.runTransaction(async (tx) => {
    const [doc, state] = await tx.getAll(parent, ref);
    if (!doc.exists) return;
    tx.delete(viewSet(doc).collection("viewers").doc(uid));
    if (!matchesGeneration(doc, state)) return;
    const {members, viewedBy} = relations(doc, state);
    const filtered = members.filter((row) => row.uid !== uid);
    if (filtered.length !== members.length) {
      tx.update(ref, {members: filtered});
      tx.update(parent, {participantCount: filtered.length});
    }
    if (viewedBy.includes(uid)) tx.update(ref, {viewedBy: fieldValue.arrayRemove(uid)});
  });
}

const rollout = () => db.collection("config").doc("opportunity_privacy");
function migrateNew(kind: Kind) {
  return onDocumentCreated({...LOW_CPU_REGION_OPTIONS, document: kind + "/{id}", retry: true}, async (event) => {
    if (event.data) await migrateOpportunity(event.data.ref, kind);
  });
}
export const migrateNewOfferRelations = migrateNew("offres");
export const migrateNewEventRelations = migrateNew("events");

// Opt-in only after compatible mobile and portal releases have reached users.
export const migrateExistingOpportunityRelations = onSchedule(
  {...LOW_CPU_REGION_OPTIONS, schedule: "every 15 minutes", maxInstances: 1, timeoutSeconds: 300},
  async () => {
    for (const kind of ["offres", "events"] as const) {
      const control = await rollout().get();
      if (control.get("enabled") !== true || control.get(kind + "Complete") === true) continue;
      const cursor = control.get(kind + "Cursor");
      const query = db.collection(kind).orderBy(FieldPath.documentId()).limit(50).select("privateParticipation");
      const page = await (cursor ? query.startAfter(cursor) : query).get();
      for (const doc of page.docs) {
        if (doc.get("privateParticipation") !== true) await migrateOpportunity(doc.ref, kind);
      }
      await db.runTransaction(async (tx) => {
        const latest = await tx.get(control.ref);
        if (latest.updateTime?.isEqual(control.updateTime!) !== true) return;
        tx.update(control.ref, {[kind + "Complete"]: page.size < 50,
          [kind + "Cursor"]: page.docs[page.size - 1]?.id ?? cursor ?? null});
      });
    }
  },
);
