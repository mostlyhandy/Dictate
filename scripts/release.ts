// Run from a trusted checkout, on the signing Mac. No uploads in rehearsal.
import { createHash, generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { strict as assert } from "node:assert";

const repo = "mostlyhandy/Dictate";
const remote = `https://github.com/${repo}.git`;
const account = "com.mostlyhandy.dictate";
const [mode, approvedDigest, ...extra] = Bun.argv.slice(2);
const rehearsal = mode === "rehearse";
const publish = mode === "publish";
assert(!extra.length && (publish ? /^[a-f0-9]{64}$/.test(approvedDigest ?? "") :
    !approvedDigest && (rehearsal || mode === "prepare")), "Use rehearse, prepare, or publish <tested ZIP SHA-256>");

function run(args: string[], input?: string, cwd = process.cwd(), env = process.env): string {
    const result = Bun.spawnSync(args, { cwd, env, stdin: input === undefined ? "ignore" : Buffer.from(input),
        stdout: "pipe", stderr: "inherit" });
    if (!result.success) throw new Error(`${args[0]} ${args[1]} failed`);
    return result.stdout.toString().trim();
}
const git = (...args: string[]) => run(["git", ...args]);
const plist = (file: string, key: string) => run(["plutil", "-extract", key, "raw", file]);
const hash = (path: string) => createHash("sha256").update(readFileSync(path)).digest("hex");
const version = plist("scripts/Info.plist", "CFBundleShortVersionString");
const build = plist("scripts/Info.plist", "CFBundleVersion");
assert(/^0\.0\.[1-9]\d*$/.test(version) && /^[1-9]\d{0,3}$/.test(build) && Number(build) > 1);
const section = readFileSync("CHANGELOG.md", "utf8").split(/^## /m)[1];
assert(section?.startsWith(version + "\n") && section.includes("Alpha"), "Update the alpha changelog first");
const notes = section.slice(version.length).trim();
const tag = `v${version}-alpha`;
const filename = `Dictate-${version}-arm64.zip`;
const prefix = `https://github.com/${repo}/releases/download/${tag}/`;
const head = rehearsal ? "" : git("rev-parse", "HEAD");
const feedRef = "refs/heads/updates";
let parent = "";
if (!rehearsal) {
    assert.equal(git("status", "--porcelain"), "", "Release from clean public main");
    assert.equal(git("branch", "--show-current"), "main");
    assert.equal(git("remote", "get-url", "origin"), remote);
    assert.equal(git("ls-remote", remote, "refs/heads/main").split("\t")[0], head);
    const tags = git("ls-remote", "--tags", remote, "refs/tags/v*");
    for (const match of tags.matchAll(/refs\/tags\/v0\.0\.(\d+)/g)) {
        assert(Number(match[1]) < Number(version.split(".")[2]), "Never replace or reuse a published version");
    }
    parent = git("ls-remote", remote, feedRef).split("\t")[0]!;
    assert(parent || !tags, "Prior release exists without a feed. Check release recovery first.");
}
mkdirSync("build", { recursive: true });
const root = rehearsal ? mkdtempSync(resolve("build/rehearsal-")) : resolve("build", tag);
if (!rehearsal && !publish) mkdirSync(root);
const source = rehearsal ? process.cwd() : root + "/source";
const output = root + "/assets";
const zip = output + "/" + filename;
const feed = output + "/appcast.xml";
function toolsPath(): string {
    const artifacts = source + "/.build/artifacts";
    const paths = readdirSync(artifacts).map(name => artifacts + "/" + name + "/Sparkle/bin/")
        .filter(path => existsSync(path + "generate_appcast"));
    assert.equal(paths.length, 1, "Expected one pinned Sparkle distribution");
    return paths[0]!;
}
const app = source + "/build/official/Dictate.app";
const receipt = root + "/receipt.json";
const keyArgs = ["--account", account];
let seed: string | undefined;
let publicKey: string;
if (!publish) {
    mkdirSync(output);
    if (!rehearsal) {
        run(["git", "clone", "--quiet", "--depth=1", "--branch", "main", remote, source]);
        assert.equal(run(["git", "rev-parse", "HEAD"], undefined, source), head);
        run(["swift", "test", "--disable-automatic-resolution", "--no-parallel"], undefined, source);
    }
    if (rehearsal) {
        // Only the disposable test key goes to Sparkle over stdin.
        const key = generateKeyPairSync("ed25519").privateKey.export({ format: "jwk" });
        seed = Buffer.from(key.d!, "base64url").toString("base64");
        publicKey = Buffer.from(key.x!, "base64url").toString("base64");
        keyArgs.splice(0, 2, "--ed-key-file", "-");
    } else {
        publicKey = run([toolsPath() + "generate_keys", ...keyArgs, "-p"]);
    }
    run(["scripts/build-app.sh", "--official"], undefined, source, { ...process.env, DICTATE_UPDATE_PUBLIC_KEY: publicKey });
    const info = app + "/Contents/Info.plist";
    assert.equal(plist(info, "CFBundleIdentifier"), account);
    assert.equal(plist(info, "CFBundleVersion"), build);
    assert.equal(plist(info, "CFBundleShortVersionString"), version);
    assert.equal(plist(info, "SUPublicEDKey"), publicKey);
    for (const flag of ["SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction"]) {
        assert.equal(plist(info, flag), "true");
    }
    for (const flag of ["SUEnableAutomaticChecks", "SUAutomaticallyUpdate", "SUSendProfileInfo", "SUAllowsPackageUpdates"]) {
        assert.equal(plist(info, flag), "false");
    }
    assert(run(["otool", "-L", app + "/Contents/MacOS/Dictate"]).includes("@rpath/Sparkle.framework/"));
    const archive = (path: string) => run(["ditto", "-c", "-k", "--keepParent", app, path]);
    if (!rehearsal) {
        const profile = process.env.DICTATE_NOTARY_PROFILE;
        assert(profile, "Set DICTATE_NOTARY_PROFILE to the existing notarytool Keychain profile name");
        const submission = root + "/submission.zip";
        archive(submission);
        run(["xcrun", "notarytool", "submit", submission, "--keychain-profile", profile, "--wait"]);
        run(["xcrun", "stapler", "staple", app]);
        run(["xcrun", "stapler", "validate", app]);
        run(["spctl", "--assess", "--type", "execute", app]);
    }
    archive(zip);
    writeFileSync(output + "/" + filename.replace(".zip", ".md"), notes);
    run([toolsPath() + "generate_appcast", ...keyArgs, "--embed-release-notes", "--download-url-prefix", prefix, output], seed);
} else {
    assert(existsSync(receipt), "Prepare and test this candidate first");
    const candidate = JSON.parse(readFileSync(receipt, "utf8"));
    assert.deepEqual(candidate, { head, parent, zip: approvedDigest, feed: hash(feed) });
    assert.equal(hash(zip), approvedDigest);
}

const verify = (file: string, ...signature: string[]) =>
    run([toolsPath() + "sign_update", ...keyArgs, "--verify", file, ...signature], seed);
if (parent) {
    git("fetch", "--no-tags", remote, feedRef);
    assert.equal(git("rev-parse", "FETCH_HEAD"), parent);
    const previous = root + "/previous.xml";
    writeFileSync(previous, Bun.spawnSync(["git", "show", parent + ":appcast.xml"]).stdout);
    verify(previous);
    const oldBuild = readFileSync(previous, "utf8").match(/<sparkle:version>(\d+)<\/sparkle:version>/)?.[1];
    assert(oldBuild && Number(oldBuild) < Number(build), "Increase the numeric build number");
}
verify(feed);
const xml = readFileSync(feed, "utf8");
assert(xml.includes(`<sparkle:bundleIdentifier>${account}</sparkle:bundleIdentifier>`));
assert(xml.includes(`<sparkle:version>${build}</sparkle:version>`));
assert(xml.includes(`url="${prefix}${filename}"`));
const signature = xml.match(/<enclosure\b[^>]*sparkle:edSignature="([^"]+)"/)?.[1];
assert(signature);
verify(zip, signature);
if (rehearsal) {
    const altered = root + "/altered.xml";
    writeFileSync(altered, xml.replace(filename, "changed.zip"));
    assert.throws(() => verify(altered), "Modified feed must fail verification");
    const damaged = root + "/damaged.zip";
    writeFileSync(damaged, readFileSync(zip).subarray(0, -1));
    assert.throws(() => verify(damaged, signature), "Modified archive must fail verification");
    console.log("Rehearsal passed. No notarization, tag or upload.", root);
} else if (!publish) {
    writeFileSync(receipt, JSON.stringify({ head, parent, zip: hash(zip), feed: hash(feed) }));
    console.log("Test on a clean Mac before authorizing publication.", zip, hash(zip));
} else {
    const blob = git("hash-object", "-w", feed);
    const tree = run(["git", "mktree"], `100644 blob ${blob}\tappcast.xml\n`);
    const commit = git("commit-tree", tree, ...(parent ? ["-p", parent] : []), "-m", "Publish " + tag);
    assert.equal(git("ls-remote", remote, "refs/heads/main").split("\t")[0], head);
    run(["gh", "release", "create", tag, zip, "--repo", repo, "--prerelease", "--target", head,
        "--title", "Dictate " + version + " Alpha", "--notes-file", "-"], notes);
    const download = root + "/published.zip";
    run(["curl", "--proto", "=https", "--proto-redir", "=https", "-fsSL", prefix + filename, "-o", download]);
    assert.equal(hash(download), approvedDigest);
    git("push", remote, commit + ":" + feedRef);
    assert.equal(git("ls-remote", remote, feedRef).split("\t")[0], commit);
    console.log("Published", tag);
}
