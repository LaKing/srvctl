"use strict";

/*
 * srvctl postfix module — mailcert.js
 *
 * Lives in the module root, not libs/: commonlib.sh sources every file under
 * every module's libs directory as a bash library, and this file is Node.
 *
 * One pass over the containers of this host, run by hooks/regenerate.sh
 * after haproxy's regenerate_certificates has refreshed the datastore
 * certificates. A running container C gets its own certificate at its
 * postfix default paths (etc/pki/tls/private/postfix.key,
 * etc/pki/tls/certs/postfix.pem) and, where dovecot is installed, its
 * dovecot default paths (etc/pki/dovecot/private/dovecot.pem,
 * etc/pki/dovecot/certs/dovecot.pem).
 *
 * Eligible is the bundle in $SC_DATASTORE_DIR/cert/wildcard/<C>.pem or
 * $SC_DATASTORE_DIR/cert/<C>.pem (the later-expiring one when both are) that
 * is valid now, not self-signed, carries the certificate that issued its
 * leaf, holds the leaf's private key, and whose SANs are all DNS names equal
 * to C or below it, one of them C itself, none covering another container
 * or a datastore host.
 *
 * An existing file is replaced only when its certificate is self-signed or
 * expired (the build-time placeholder), or when its bytes are what srvctl
 * delivered there before: the sha256 of every delivered file is recorded in
 * $SC_MAILCERT_STATE_DIR/<C>.json before the file is written. Anything else
 * (a tenant's own certificate) is left alone. Unchanged bytes are not
 * rewritten; postfix / dovecot are reloaded in the container only when a
 * file of theirs changed. Rootfs files are read as text through pkilib's
 * no-follow walk, which never creates a directory there.
 *
 * Never fails regenerate: per-container problems are reported and skipped.
 *
 * Environment: SC_DATASTORE_DIR, SC_COMPANY_DOMAIN, SC_SRV_ROOT (/srv),
 * SC_MAILCERT_STATE_DIR (/var/srvctl3/mailcert).
 */

const fs = require("fs");
const path = require("path");
const crypto = require("crypto");
const childProcess = require("child_process");
const pkilib = require("../letsencrypt/pkilib.js");
const bundlelib = require("../letsencrypt/bundlelib.js");

const TARGETS = [
    { service: "postfix", tree: "tls", key: "postfix.key", cert: "postfix.pem" },
    { service: "dovecot", tree: "dovecot", key: "dovecot.pem", cert: "dovecot.pem" },
];
const KEY = /-----BEGIN ((?:RSA |EC )?PRIVATE KEY)-----[\s\S]+?-----END \1-----/;
const KEEP_SHAS = 3;

function sha256(data) {
    return crypto.createHash("sha256").update(data).digest("hex");
}

function normalizeName(name) {
    return String(name || "").trim().toLowerCase().replace(/\.$/, "");
}

// datastore/lib.js normalize_container_domain: a dotless name (also after
// a mail. prefix) lives under the company domain.
function containerDomain(name, cdn) {
    name = normalizeName(name);
    if (!cdn) return name;
    const base = name.indexOf("mail.") === 0 ? name.slice(5) : name;
    return base.indexOf(".") < 0 ? name + "." + normalizeName(cdn) : name;
}

function x509s(text) {
    return bundlelib.certificateBlocks(text).map(function (block) {
        return new crypto.X509Certificate(block);
    });
}

function selfSigned(x509) {
    try {
        return x509.checkIssued(x509) && x509.verify(x509.publicKey);
    } catch (error) {
        return false;
    }
}

// true when the leaf of a carried file is a placeholder to replace: it
// verifies with its own key, or it has expired. Unparseable text is not stale.
function stale(text, now) {
    let leaf;
    try {
        leaf = x509s(text || "")[0];
    } catch (error) {
        return false;
    }
    if (!leaf) return false;
    return selfSigned(leaf) || Date.parse(leaf.validTo) < now;
}

// a DNS name or *.name covers host
function covers(san, host) {
    if (san === host) return true;
    if (san.indexOf("*.") !== 0) return false;
    const dot = host.indexOf(".");
    return dot > 0 && host.slice(dot + 1) === san.slice(2);
}

// { key, fullchain, notAfter } when text is a bundle C may receive, else
// { refused: reason }. others: normalized names of every other container and
// every datastore host.
function eligible(text, domain, others, now) {
    let certs;
    try {
        certs = x509s(text);
    } catch (error) {
        return { refused: "unparseable certificate" };
    }
    const leaf = certs[0];
    if (!leaf) return { refused: "no certificate" };
    if (Date.parse(leaf.validFrom) > now || Date.parse(leaf.validTo) <= now) return { refused: "not valid now" };
    if (selfSigned(leaf)) return { refused: "self-signed" };
    let chained = false;
    try {
        chained = certs.length > 1 && leaf.checkIssued(certs[1]) && leaf.verify(certs[1].publicKey);
    } catch (error) {
        chained = false;
    }
    if (!chained) return { refused: "no issuing chain" };
    const key = KEY.exec(text);
    let matches = false;
    try {
        matches = Boolean(key) && leaf.checkPrivateKey(crypto.createPrivateKey(key[0]));
    } catch (error) {
        matches = false;
    }
    if (!matches) return { refused: "private key does not match" };
    const entries = String(leaf.subjectAltName || "").split(",").map(function (s) { return s.trim(); }).filter(Boolean);
    if (!entries.length) return { refused: "no SAN" };
    const sans = [];
    for (const entry of entries) {
        if (!/^DNS:[A-Za-z0-9*._-]+$/.test(entry)) return { refused: "non-DNS SAN " + entry };
        sans.push(normalizeName(entry.slice(4)));
    }
    for (const san of sans) {
        if (san !== domain && !san.endsWith("." + domain)) return { refused: "SAN " + san + " is not under " + domain };
        if (san.indexOf("*", 1) >= 0 || (san.indexOf("*") === 0 && san.indexOf("*.") !== 0)) return { refused: "SAN " + san };
        const other = others.find(function (o) { return covers(san, o); });
        if (other) return { refused: "SAN " + san + " covers " + other };
    }
    if (sans.indexOf(domain) < 0) return { refused: "no SAN names " + domain };
    return {
        key: key[0] + "\n",
        fullchain: bundlelib.certificateBlocks(text).join(""),
        notAfter: Date.parse(leaf.validTo),
    };
}

// The bundle C receives, or { refused } with the reasons.
function choose(dsCertDir, name, domain, others, now) {
    let best = null;
    const reasons = [];
    [path.join(dsCertDir, "wildcard", name + ".pem"), path.join(dsCertDir, name + ".pem")].forEach(function (file) {
        let text;
        try {
            text = fs.readFileSync(file, "utf8");
        } catch (error) {
            return;
        }
        const r = eligible(text, domain, others, now);
        if (r.refused) reasons.push(path.basename(path.dirname(file)) + "/" + path.basename(file) + ": " + r.refused);
        else if (!best || r.notAfter > best.notAfter) best = r;
    });
    return best || { refused: reasons.join("; ") };
}

function readState(file) {
    try {
        const data = JSON.parse(fs.readFileSync(file, "utf8"));
        return data && typeof data === "object" && !Array.isArray(data) ? data : {};
    } catch (error) {
        return {};
    }
}

function writeState(file, data) {
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    const tmp = file + ".tmp." + process.pid;
    fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + "\n", { mode: 0o600 });
    fs.renameSync(tmp, file);
}

// The decide callback of pkilib.deliverPair for one target of container
// name: what to write, recording the delivered sha256 first.
function decider(target, bundle, state, stateFile, now) {
    const rel = {
        key: "/etc/pki/" + target.tree + "/private/" + target.key,
        cert: "/etc/pki/" + target.tree + "/certs/" + target.cert,
    };
    const bytes = { key: bundle.key, cert: bundle.fullchain };
    return function (current) {
        const ours = function (k) {
            return current[k] !== null && (state[rel[k]] || []).indexOf(sha256(current[k])) >= 0;
        };
        const placeholder = stale(current.cert, now);
        const certOk = current.cert === null || ours("cert") || placeholder;
        const keyOk = current.key === null || ours("key") || placeholder;
        if (!certOk || !keyOk) return null;
        const want = {
            key: current.key === bytes.key ? null : bytes.key,
            cert: current.cert === bytes.cert ? null : bytes.cert,
        };
        if (want.key === null && want.cert === null) return null;
        let changed = false;
        ["key", "cert"].forEach(function (k) {
            if (want[k] === null) return;
            const sha = sha256(want[k]);
            const list = (state[rel[k]] || []).filter(function (s) { return s !== sha; });
            list.push(sha);
            state[rel[k]] = list.slice(-KEEP_SHAS);
            changed = true;
        });
        if (changed) writeState(stateFile, state);
        return want;
    };
}

// Names of the running srvctl-nspawn@ instances, from one systemctl call.
function runningContainers() {
    const out = childProcess.execFileSync("systemctl",
        ["list-units", "--type=service", "--state=running", "--plain", "--no-legend", "--no-pager", "srvctl-nspawn@*"],
        { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
    const names = new Set();
    out.split("\n").forEach(function (line) {
        const m = /^\s*srvctl-nspawn@(\S+)\.service\s/.exec(line + " ");
        if (m) names.add(m[1].replace(/\\x([0-9a-fA-F]{2})/g, function (_, h) { return String.fromCharCode(parseInt(h, 16)); }));
    });
    return names;
}

function reload(name, service) {
    const r = childProcess.spawnSync("systemctl", ["-M", name, "try-reload-or-restart", service + ".service"],
        { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    return r.status === 0 ? null : String(r.stderr || r.error || "exit " + r.status).trim();
}

// containers, hosts: datastore maps, read once by the caller.
function run(opts) {
    const now = opts.now || Date.now();
    const cdn = opts.cdn || "";
    const log = opts.log || console.log;
    const names = Object.keys(opts.containers || {});
    const all = names.map(function (n) { return [n, containerDomain(n, cdn)]; });
    const hostNames = Object.keys(opts.hosts || {}).map(normalizeName).filter(Boolean);
    let running;
    try {
        running = runningContainers();
    } catch (error) {
        log("ERROR mail certificates: cannot list running containers: " + (error.message || error).split("\n")[0]);
        return 1;
    }
    let status = 0;
    const counts = { delivered: 0, unchanged: 0, stopped: 0, noservice: 0, ineligible: 0, kept: 0 };
    all.forEach(function (entry) {
        const name = entry[0], domain = entry[1];
        if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) return;
        try {
            if (!fs.lstatSync(path.join(opts.srvRoot, name, "rootfs")).isDirectory()) return;
        } catch (error) {
            return; // not on this host
        }
        if (!running.has(name)) { counts.stopped++; return; }
        const others = all.filter(function (e) { return e[0] !== name; }).map(function (e) { return e[1]; })
            .filter(function (o) { return o !== domain; }).concat(hostNames);
        const bundle = choose(opts.dsCertDir, name, domain, others, now);
        if (bundle.refused !== undefined) {
            counts.ineligible++;
            if (bundle.refused) log("mail certificate for " + name + " refused: " + bundle.refused);
            return;
        }
        const stateFile = path.join(opts.stateDir, name + ".json");
        const state = readState(stateFile);
        let present = 0;
        TARGETS.forEach(function (target) {
            let r;
            try {
                r = pkilib.deliverPair(opts.srvRoot, name, target, decider(target, bundle, state, stateFile, now));
            } catch (error) {
                r = { state: "error", written: [], errors: [{ file: stateFile, error: error.code || error.message }] };
            }
            if (r.state !== "absent") present++;
            r.errors.forEach(function (e) {
                status = 1;
                log("ERROR mail certificate " + target.service + " " + name + ": " + e.file + " " + e.error);
            });
            if (r.state === "kept" && r.errors.length === 0) {
                // nothing to write: unchanged, or a file srvctl leaves alone
                counts.unchanged++;
            }
            if (r.written.length) {
                counts.delivered++;
                log("mail certificate delivered to " + target.service + " of " + name + ": " + r.written.join(" "));
                const failed = reload(name, target.service);
                if (failed) {
                    status = 1;
                    log("ERROR reloading " + target.service + " in " + name + ": " + failed);
                }
            }
        });
        if (!present) counts.noservice++;
    });
    log("mail certificates: " + counts.delivered + " delivered, " + counts.unchanged + " left as they are, " +
        counts.ineligible + " containers without an eligible certificate, " + counts.stopped + " stopped, " +
        counts.noservice + " without postfix/dovecot");
    return status;
}

module.exports = { eligible, stale, covers, containerDomain, run };

if (require.main === module) {
    const datastore = require("../datastore/lib.js");
    const dsDir = process.env.SC_DATASTORE_DIR || "/var/srvctl3/datastore";
    const code = run({
        containers: datastore.containers,
        hosts: datastore.hosts,
        cdn: process.env.SC_COMPANY_DOMAIN || "",
        dsCertDir: path.join(dsDir, "cert"),
        srvRoot: process.env.SC_SRV_ROOT || "/srv",
        stateDir: process.env.SC_MAILCERT_STATE_DIR || "/var/srvctl3/mailcert",
    });
    process.exitCode = code;
}
