const sourceConnection = new Mongo(process.env.MONGO_URI_RS0);
const targetConnection = new Mongo(process.env.MONGO_URI_RS1);
const databaseName = "auditoria_db";
const collectionName = "historial_transacciones";
const source = sourceConnection.getDB(databaseName).getCollection(collectionName);
const target = targetConnection.getDB(databaseName).getCollection(collectionName);

function partitionFor(transactionId) {
  let hash = 2166136261;
  for (const byte of Buffer.from(transactionId, "utf8")) {
    hash = Math.imul(hash ^ byte, 16777619) >>> 0;
  }
  return hash % 2;
}

function verifyPartition(collection, expectedPartition) {
  const cursor = collection.find({}, { transaccion_id: 1 });
  while (cursor.hasNext()) {
    const document = cursor.next();
    if (typeof document.transaccion_id !== "string" ||
        partitionFor(document.transaccion_id) !== expectedPartition) {
      throw new Error(`A document is stored on the wrong logical shard (${expectedPartition}).`);
    }
  }
}

try {
  source.createIndex({ transaccion_id: 1 });
  target.createIndex({ transaccion_id: 1 });
  verifyPartition(target, 1);
  const totalBefore = source.countDocuments({}) + target.countDocuments({});
  let lastId = null;
  let moved = 0;

  while (true) {
    const filter = lastId === null ? {} : { _id: { $gt: lastId } };
    const documents = source.find(filter).sort({ _id: 1 }).limit(250).toArray();
    if (documents.length === 0) break;
    lastId = documents[documents.length - 1]._id;

    const documentsToMove = documents.filter((document) => {
      if (!(document._id instanceof ObjectId) ||
          typeof document.transaccion_id !== "string" ||
          document.transaccion_id.length === 0) {
        throw new Error("A source audit document has an unsupported _id or missing transaccion_id.");
      }
      return partitionFor(document.transaccion_id) === 1;
    });

    for (const document of documentsToMove) {
      const existing = target.findOne({ _id: document._id });
      if (existing) {
        if (EJSON.stringify(existing, { relaxed: false }) !==
            EJSON.stringify(document, { relaxed: false })) {
          throw new Error(`Target shard already has different data for ${document._id}.`);
        }
      } else {
        target.insertOne(document);
      }
      const copied = target.findOne({ _id: document._id });
      if (!copied ||
          EJSON.stringify(copied, { relaxed: false }) !==
            EJSON.stringify(document, { relaxed: false })) {
        throw new Error(`Could not verify copied audit document ${document._id}.`);
      }
    }

    if (documentsToMove.length > 0) {
      const result = source.deleteMany({
        _id: { $in: documentsToMove.map((document) => document._id) },
      });
      if (result.deletedCount !== documentsToMove.length) {
        throw new Error("The source shard did not delete exactly the verified documents.");
      }
      moved += result.deletedCount;
    }
  }

  verifyPartition(source, 0);
  verifyPartition(target, 1);
  if (source.countDocuments({}) + target.countDocuments({}) !== totalBefore) {
    throw new Error("The logical shard migration changed the total audit document count.");
  }

  printjson({
    migratedToRs1: moved,
    rs0Documents: source.countDocuments({}),
    rs1Documents: target.countDocuments({}),
    totalDocuments: totalBefore,
    distributionVerified: true,
  });
} finally {
  sourceConnection.close();
  targetConnection.close();
}
