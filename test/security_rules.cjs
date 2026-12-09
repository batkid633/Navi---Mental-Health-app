// Synthetic demo-project emulators only; never use production Firebase.
const { createRequire } = require('node:module');
const { readFileSync } = require('node:fs');
const { resolve } = require('node:path');
const modules = process.env.NAVI_FIREBASE_TEST_MODULES;
if (!modules) throw new Error('Set NAVI_FIREBASE_TEST_MODULES to the isolated test package.json');
const localRequire = createRequire(resolve(modules));
const { initializeTestEnvironment, assertSucceeds, assertFails } = localRequire('@firebase/rules-unit-testing');
const { doc, setDoc, getDoc } = localRequire('firebase/firestore');
const { ref, uploadBytes, getBytes, deleteObject } = localRequire('firebase/storage');

(async () => {
  const env = await initializeTestEnvironment({
    projectId: 'demo-navi-security',
    firestore: {host: '127.0.0.1', port: 8086, rules: readFileSync('firestore.rules', 'utf8')},
    storage: {host: '127.0.0.1', port: 9199, rules: readFileSync('storage.rules', 'utf8')},
  });
  try {
    const a = env.authenticatedContext('synthetic-a');
    const b = env.authenticatedContext('synthetic-b');
    const anonymous = env.unauthenticatedContext();
    const manifest = 'users/synthetic-a/profile/account_cloud_key';
    await assertFails(setDoc(doc(a.firestore(), manifest), {format: 'navi-account-cloud-key-v1', key: 'synthetic'}));
    await assertSucceeds(setDoc(doc(a.firestore(), manifest), {
      format: 'navi-account-key-fingerprints-v2', algorithm: 'aes-256-gcm', fingerprints: ['synthetic-public-id'],
    }));
    await assertFails(setDoc(doc(a.firestore(), manifest), {
      format: 'navi-account-key-fingerprints-v2', algorithm: 'aes-256-gcm', fingerprints: ['synthetic'], keyring: ['synthetic'],
    }));
    await assertFails(getDoc(doc(b.firestore(), manifest)));
    await assertFails(getDoc(doc(anonymous.firestore(), manifest)));
    const tokens = 'users/synthetic-a/wearable_connections/whoop';
    await env.withSecurityRulesDisabled(async (admin) => {
      await setDoc(doc(admin.firestore(), tokens), {tokens: {access_token: 'synthetic-only'}});
    });
    await assertFails(getDoc(doc(a.firestore(), tokens)));
    await assertFails(setDoc(doc(a.firestore(), tokens), {tokens: {}}));

    const allowance = '_navi_llm_budget/2026-01';
    for (const context of [a, b, anonymous]) {
      await assertFails(getDoc(doc(context.firestore(), allowance)));
      await assertFails(setDoc(doc(context.firestore(), allowance), {calls: 0}));
    }

    const path = 'users/synthetic-a/audio/synthetic/blob.enc';
    const metadata = {contentType: 'application/octet-stream', customMetadata: {encryption: 'aes-256-gcm', schemaVersion: '1'}};
    const bytes = new Uint8Array([1, 2, 3, 4]);
    await assertSucceeds(uploadBytes(ref(a.storage(), path), bytes, metadata));
    await assertSucceeds(getBytes(ref(a.storage(), path)));
    await assertFails(getBytes(ref(b.storage(), path)));
    await assertFails(getBytes(ref(anonymous.storage(), path)));
    await assertFails(uploadBytes(ref(b.storage(), path), bytes, metadata));
    await assertFails(uploadBytes(ref(a.storage(), path), bytes, {contentType: 'application/octet-stream'}));
    await assertSucceeds(deleteObject(ref(a.storage(), path)));
    console.log('20 synthetic Firestore/Storage security assertions passed.');
  } finally { await env.cleanup(); }
})().catch((error) => { console.error(error); process.exitCode = 1; });
