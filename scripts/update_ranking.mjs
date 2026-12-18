import admin from 'firebase-admin';

const serviceAccount = JSON.parse(process.env.FIREBASE_SERVICE_ACCOUNT);

admin.initializeApp({
  credential: admin.credential.cert(serviceAccount),
});

const db = admin.firestore();

async function main() {
  const snap = await db.collection('users').get();
  const entries = [];

  for (const doc of snap.docs) {
    if (!doc.id.startsWith('user_')) continue;
    const d = doc.data() || {};
    entries.push({
      id: doc.id,
      name: (d.name ?? 'Aluno/a').toString().trim(),
      xp: typeof d.xp === 'number' ? Math.trunc(d.xp) : parseInt(d.xp, 10) || 0,
      audience: typeof d.audience === 'number' ? d.audience : 11,
      ...(typeof d.capsuleTop === 'number' ? { capsuleTop: d.capsuleTop } : {}),
      ...(typeof d.capsuleBottom === 'number' ? { capsuleBottom: d.capsuleBottom } : {}),
    });
  }

  entries.sort((a, b) => b.xp - a.xp);

  await db.collection('ranking').doc('global').set({
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    entries,
  });

  console.log(`ranking/global atualizado com ${entries.length} entradas.`);
}

main().catch((err) => {
  console.error('Erro ao atualizar ranking:', err);
  process.exit(1);
});
