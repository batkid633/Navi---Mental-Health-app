// Real client CAS/tombstone checks against demo emulators, never production.
const {createRequire} = require('node:module');
const {readFileSync} = require('node:fs');
const {resolve} = require('node:path');
const localRequire = createRequire(resolve(process.env.NAVI_FIREBASE_TEST_MODULES));
const {initializeTestEnvironment, assertSucceeds, assertFails} = localRequire('@firebase/rules-unit-testing');
const {doc, getDoc, setDoc, deleteDoc, writeBatch, Timestamp, serverTimestamp} = localRequire('firebase/firestore');
const {ref, uploadBytes, getBytes} = localRequire('firebase/storage');
(async () => {
  const env = await initializeTestEnvironment({
    projectId: 'demo-navi-security',
    firestore: {host: '127.0.0.1', port: 8086, rules: readFileSync('firestore.rules', 'utf8')},
    storage: {host: '127.0.0.1', port: 9199, rules: readFileSync('storage.rules', 'utf8')},
  });
  try {
    const a = env.authenticatedContext('synthetic-sync-rules');
    const b = env.authenticatedContext('synthetic-sync-other');
    const db = a.firestore();
    const path = 'users/synthetic-sync-rules/journal_entries/journal_fixture';
    const marker = 'users/synthetic-sync-rules/sync_tombstones/journal_entries__journal_fixture';
    const v1 = Timestamp.fromMillis(1760000000000);
    const v2 = Timestamp.fromMillis(1760000000001);
    const v3 = Timestamp.fromMillis(1760000000002);
    const encrypted = {schemaVersion: 1, encryption: {algorithm: 'aes-256-gcm',
      nonce: 'synthetic', ciphertext: 'synthetic', mac: 'synthetic'}};
    const record = {...encrypted, date: v1, updatedAt: v1, baseUpdatedAt: null};
    await assertSucceeds(setDoc(doc(db, path), record));
    await assertFails(getDoc(doc(b.firestore(), path)));
    await assertSucceeds(setDoc(doc(db, path), {...record, baseUpdatedAt: v1, updatedAt: v2}));
    await assertFails(setDoc(doc(db, path), {...record, baseUpdatedAt: v1, updatedAt: v3}));
    await assertFails(setDoc(doc(db, path), {...encrypted, date: v1, updatedAt: v3}));
    await assertFails(deleteDoc(doc(db, path)));
    const deletion = writeBatch(db);
    deletion.set(doc(db, marker), {kind: 'journal_entries', entryId: 'journal_fixture', deletedAt: serverTimestamp()});
    deletion.delete(doc(db, path));
    await assertSucceeds(deletion.commit());
    await assertFails(setDoc(doc(db, path), {...record, updatedAt: v3}));
    await assertFails(deleteDoc(doc(db, marker)));
    await assertFails(setDoc(doc(db, marker), {kind: 'journal_entries', entryId: 'journal_fixture', deletedAt: serverTimestamp()}));
    await assertFails(getDoc(doc(db, '_backend_account_state/synthetic-sync-rules')));
    await assertFails(setDoc(doc(db, '_backend_account_state/synthetic-sync-rules'), {status: 'active'}));
    const audio = ref(a.storage(), 'users/synthetic-sync-rules/audio/audio_fixture/blob.enc');
    const metadata = {contentType: 'application/octet-stream', customMetadata: {encryption: 'aes-256-gcm', schemaVersion: '1'}};
    await assertSucceeds(uploadBytes(audio, new Uint8Array([1, 2, 3]), metadata));
    await assertFails(uploadBytes(audio, new Uint8Array([1, 2, 3]), {contentType: 'audio/wav'}));
    await env.withSecurityRulesDisabled(async (admin) => {
      await setDoc(doc(admin.firestore(), '_backend_account_state/synthetic-sync-rules'), {status: 'deleting'});
    });
    await assertFails(setDoc(doc(db, path + '_new'), record));
    await assertFails(uploadBytes(audio, new Uint8Array([4]), metadata));
    await env.withSecurityRulesDisabled(async (admin) => {
      await setDoc(doc(admin.firestore(), path), record);
      await setDoc(doc(admin.firestore(), '_backend_account_state/synthetic-sync-rules'), {status: 'deleted'});
    });
    await assertFails(getDoc(doc(db, path)));
    await assertFails(getBytes(audio));
    console.log('Synthetic version, tombstone, lifecycle and storage boundaries passed.');
  } finally { await env.cleanup(); }
})().catch(error => {console.error(error); process.exitCode = 1;});
