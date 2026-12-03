import {readFileSync} from 'node:fs';
import {assertFails, assertSucceeds, initializeTestEnvironment} from '@firebase/rules-unit-testing';
import {deleteDoc, doc, getDoc, serverTimestamp, setDoc, updateDoc} from 'firebase/firestore';

const env = await initializeTestEnvironment({
  projectId: 'demo-foreseeme',
  firestore: {rules: readFileSync(new URL('../firestore.rules', import.meta.url), 'utf8')},
});

try {
  const serverCollections = ['alertDeliveries', 'alertWorkerLeases', 'systemUpdatePublications'];
  const announcement = 'userAlerts/alice/items/system-update:known';
  await env.withSecurityRulesDisabled(async (context) => {
    const db = context.firestore();
    for (const collection of serverCollections) {
      await setDoc(doc(db, collection, 'known'), {uid: 'alice', state: 'retry_scheduled'});
    }
    await setDoc(doc(db, announcement), {
      category: 'system_update', title: 'Test update', body: 'Test description',
      deepLink: '/home', createdAt: serverTimestamp(), read: false,
    });
  });
  const now = Math.floor(Date.now() / 1000);
  const contexts = [
    env.authenticatedContext('alice', {email_verified: true}),
    env.authenticatedContext('bob', {email_verified: true}),
    env.authenticatedContext('pretend', {email_verified: true, admin: true}),
    env.authenticatedContext('operator', {admin: true, admin_mfa: true, admin_mfa_at: now, auth_time: now}),
    env.unauthenticatedContext(),
  ];
  for (const [index, context] of contexts.entries()) {
    const db = context.firestore();
    for (const collection of serverCollections) {
      const target = doc(db, collection, 'known');
      await assertFails(getDoc(target));
      await assertFails(setDoc(doc(db, collection, 'new'), {state: 'queued'}));
      await assertFails(updateDoc(target, {state: 'sent'}));
      await assertFails(deleteDoc(target));
    }
    const item = doc(db, announcement);
    if (index === 0) {
      await assertSucceeds(getDoc(item));
      await assertSucceeds(updateDoc(item, {read: true, readAt: serverTimestamp()}));
    } else {
      await assertFails(getDoc(item));
      await assertFails(updateDoc(item, {read: true, readAt: serverTimestamp()}));
    }
    await assertFails(updateDoc(item, {title: 'Edited'}));
    await assertFails(deleteDoc(item));
    await assertFails(setDoc(doc(db, 'userAlerts/alice/items/system-update:client'), {
      category: 'system_update', title: 'Untrusted',
    }));
  }
  console.log('85 delivery, lease and system-update rule checks passed, 0 failed');
} finally {
  await env.cleanup();
}
