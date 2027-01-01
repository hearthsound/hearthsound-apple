// SPDX-License-Identifier: MPL-2.0
// Waits until Apple has processed an uploaded build, then sets its "What to Test" text in TestFlight.
import { sign } from "node:crypto";

const BUNDLE_ID = "app.hearthsound.Hearthsound";
const LOCALE = "en-US";
const POLL_MS = 30_000;
const DEADLINE_MS = 45 * 60_000;
const { KEY, KEY_ID, ISSUER_ID, VERSION, BUILD, NOTES } = process.env;

/** A signed App Store Connect token that is valid for ten minutes. */
function token() {
  const encode = value => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const claims = { iss: ISSUER_ID, iat: now, exp: now + 600, aud: "appstoreconnect-v1" };
  const content = `${encode({ alg: "ES256", kid: KEY_ID, typ: "JWT" })}.${encode(claims)}`;
  const signature = sign("sha256", Buffer.from(content), { key: KEY, dsaEncoding: "ieee-p1363" });
  return `${content}.${signature.toString("base64url")}`;
}

const pause = () => new Promise(done => setTimeout(done, POLL_MS));

/**
 * Sends a request, and sends it again when the connection, Apple's servers or a rate limit failed for a moment.
 * A 404 is sent again too, because `buildUploads` answers that now and then for an app that exists.
 */
async function request(method, path, data) {
  for (let attempt = 1; ; attempt++) {
    try {
      return await send(method, path, data);
    } catch (error) {
      if (attempt === 5 || (error.status < 500 && error.status !== 429 && error.status !== 404)) throw error;
      console.log(error.message);
      await pause();
    }
  }
}

/** Sends one App Store Connect request and returns the `data` of its answer. Errors carry the HTTP status, if there was one. */
async function send(method, path, data) {
  const response = await fetch(`https://api.appstoreconnect.apple.com/v1/${path}`, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: data && JSON.stringify({ data }),
  });
  if (!response.ok) {
    const error = new Error(`${method} ${path.split("?")[0]}: ${response.status} ${await response.text()}`);
    throw Object.assign(error, { status: response.status });
  }
  return (await response.json()).data;
}

/** Waits for the uploaded build to become usable and returns its id. */
async function processedBuild(app) {
  const upload = new URLSearchParams({
    "filter[cfBundleShortVersionString]": VERSION,
    "filter[cfBundleVersion]": BUILD,
  });
  const query = new URLSearchParams({
    "filter[app]": app,
    "filter[preReleaseVersion.version]": VERSION,
    "filter[version]": BUILD,
    "filter[processingState]": "PROCESSING,FAILED,INVALID,VALID",
  });
  const deadline = Date.now() + DEADLINE_MS;
  while (Date.now() < deadline) {
    // A rejected upload may never become a build, so its own state is checked too. Only this one names the reasons.
    const [uploaded] = await request("GET", `apps/${app}/buildUploads?${upload}`);
    const result = uploaded?.attributes.state;
    if (result?.state === "FAILED") {
      const reasons = (result.errors ?? []).map(item => `${item.code}: ${item.description}`);
      throw new Error(`Apple rejected build ${BUILD}.\n${reasons.join("\n")}`);
    }
    const [build] = await request("GET", `builds?${query}`);
    const state = build?.attributes.processingState;
    if (state === "VALID") return build.id;
    if (state === "INVALID" || state === "FAILED") {
      throw new Error(`Apple rejected build ${BUILD}. The reason is in its email to the account holder.`);
    }
    console.log(`Build ${BUILD}: ${state ?? "not listed yet"}`);
    await pause();
  }
  throw new Error(`Apple has not finished build ${BUILD}. Look for an email from Apple, then run this job again.`);
}

/** Sets the text testers see for a build. */
async function setNotes(build) {
  const texts = await request("GET", `builds/${build}/betaBuildLocalizations`);
  const existing = texts.find(text => text.attributes.locale === LOCALE);
  const type = "betaBuildLocalizations";
  if (existing) {
    await request("PATCH", `${type}/${existing.id}`, { type, id: existing.id, attributes: { whatsNew: NOTES } });
  } else {
    const relationships = { build: { data: { type: "builds", id: build } } };
    await request("POST", type, { type, attributes: { locale: LOCALE, whatsNew: NOTES }, relationships });
  }
}

const apps = await request("GET", `apps?${new URLSearchParams({ "filter[bundleId]": BUNDLE_ID })}`);
const app = apps.find(item => item.attributes.bundleId === BUNDLE_ID);
if (!app) throw new Error(`App Store Connect has no app ${BUNDLE_ID}`);
await setNotes(await processedBuild(app.id));
console.log(`${VERSION} (${BUILD}) is on TestFlight`);
