const replicaSetName = process.env.MONGO_REPLICA_SET || "rs0";
const databaseName = process.env.MONGO_DB || "auditoria_db";
const memberHosts = (process.env.MONGO_MEMBERS || "mongodb1,mongodb2,mongodb3")
  .split(",")
  .map((host) => host.trim())
  .filter(Boolean);
const rootUsername = process.env.MONGO_ROOT_USERNAME;
const rootPassword = process.env.MONGO_ROOT_PASSWORD;
const appUsername = process.env.MONGO_APP_USERNAME;
const appPassword = process.env.MONGO_APP_PASSWORD;
const monitorUsername = process.env.MONGO_MONITOR_USERNAME;
const monitorPassword = process.env.MONGO_MONITOR_PASSWORD;

if (!rootUsername || !rootPassword || !appUsername || !appPassword || !monitorUsername || !monitorPassword) {
  throw new Error("MongoDB bootstrap credentials are missing.");
}
if (memberHosts.length !== 3) {
  throw new Error("MongoDB replica set bootstrap requires exactly three member hosts.");
}

const admin = db.getSiblingDB("admin");
let authenticated = false;
try {
  authenticated = Boolean(admin.auth(rootUsername, rootPassword));
} catch (_) {
  authenticated = false;
}

let initialized = false;
try {
  initialized = admin.runCommand({ replSetGetStatus: 1 }).ok === 1;
} catch (_) {
  initialized = false;
}

if (!initialized) {
  if (authenticated) {
    throw new Error("MongoDB has credentials but no initialized replica set.");
  }

  const result = admin.runCommand({
    replSetInitiate: {
      _id: replicaSetName,
      members: memberHosts.map((host, index) => ({
        _id: index,
        host: `${host}:27017`,
        priority: index === 0 ? 2 : 1,
      })),
    },
  });
  if (result.ok !== 1) {
    throw new Error(`Could not initiate MongoDB replica set: ${result.errmsg}`);
  }
}

let deadline = Date.now() + 120000;
let isPrimary = false;
while (Date.now() < deadline) {
  try {
    isPrimary = admin.runCommand({ hello: 1 }).isWritablePrimary === true;
  } catch (_) {
    isPrimary = false;
  }
  if (isPrimary) break;
  sleep(1000);
}
if (!isPrimary) {
  throw new Error("MongoDB1 did not become primary within 120 seconds.");
}

if (!authenticated) {
  admin.createUser({
    user: rootUsername,
    pwd: rootPassword,
    roles: [{ role: "root", db: "admin" }],
  });
  authenticated = Boolean(admin.auth(rootUsername, rootPassword));
}
if (!authenticated) {
  throw new Error("Could not authenticate the MongoDB bootstrap administrator.");
}

const auditDatabase = db.getSiblingDB(databaseName);
if (!auditDatabase.getUser(appUsername)) {
  auditDatabase.createUser({
    user: appUsername,
    pwd: appPassword,
    roles: [{ role: "readWrite", db: databaseName }],
  });
}

if (admin.getUser(monitorUsername)) {
  admin.updateUser(monitorUsername, {
    pwd: monitorPassword,
    roles: [{ role: "clusterMonitor", db: "admin" }],
  });
} else {
  admin.createUser({
    user: monitorUsername,
    pwd: monitorPassword,
    roles: [{ role: "clusterMonitor", db: "admin" }],
  });
}

deadline = Date.now() + 300000;
let allMembersReady = false;
while (Date.now() < deadline) {
  const status = admin.runCommand({ replSetGetStatus: 1 });
  const members = status.members || [];
  allMembersReady =
    members.length === 3 &&
    members.filter((member) => member.stateStr === "PRIMARY").length === 1 &&
    members.filter((member) => member.stateStr === "SECONDARY").length === 2;
  if (allMembersReady) break;
  sleep(1000);
}
if (!allMembersReady) {
  throw new Error("MongoDB secondaries did not become ready within 300 seconds.");
}

print(`Replica set ${replicaSetName} initialized; all three members are ready.`);
