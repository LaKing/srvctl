// modules/haproxy/selftest/webve.test.mjs — web_ve (set-ve-web-ve) moves the
// server line of a VE's http, https and port<N> backends (8080, 8443, codepad
// 9000-9002, 9200) to the target, with the target's ports (and codepad port
// eligibility evaluated on the target); backend names (the ACL targets) stay
// the VE's, and an unknown target falls back to the VE itself. Rendered from
// the real haproxy.js functions (vm slices, as wellknown.test.mjs does).
// Run: node modules/haproxy/selftest/webve.test.mjs

import assert from "node:assert/strict";
import fs from "node:fs";
import vm from "node:vm";

const src = fs.readFileSync(new URL("../haproxy.js", import.meta.url), "utf8");
const slice = (from, to) => {
    const a = src.indexOf(from);
    const b = src.indexOf(to, a);
    assert.ok(a >= 0 && b > a, "slice " + from);
    return src.slice(a, b);
};

const codepad_ports = [9000, 9001, 9002, 24678];
const containers = {
    "site.example": { web_ve: "host.example" },
    "host.example": { http_port: 8081, https_port: 8443, _codepad: true },
    "plain.example": {},
    "oldcp.example": { web_ve: "plain.example", _codepad: true },
    "lost.example": { web_ve: "gone.example" },
};
const ctx = {
    br: "\n",
    containers,
    datastore: { container_http_port: (c) => containers[c].http_port || 80, container_https_port: (c) => containers[c].https_port || 443 },
    basicauth_rule: () => "",
    is_codepad_port: (n) => codepad_ports.includes(n),
    codepad_port_allowed: (c) => Boolean(containers[c] && containers[c]._codepad),
    acl: (p, h, n) => "\n    use_backend " + p + ":" + h + " if { hdr(host) -i " + h + ":" + n + " }",
    subacl: (p, h, n) => "\n    use_backend " + p + ":" + h + " if { hdr(host) -m end ." + h + ":" + n + " }",
    Object,
};
vm.runInNewContext(slice("function get_frontend_port(", "\nvar cfg = "), ctx);

const http = ctx.get_backends_for_http();
const https = ctx.get_backends_for_https();
assert.match(http, /backend http:site\.example\n {4}server http:site\.example host\.example:8081\n/, "http goes to the target with its port");
assert.match(https, /backend https:site\.example\n {4}server https:site\.example host\.example:8443 ssl/, "https goes to the target with its port");
assert.match(http, /server http:host\.example host\.example:8081\n/, "the target keeps its own backend");
assert.match(http, /server http:lost\.example lost\.example:80\n/, "unknown target falls back to the VE");
assert.match(https, /server https:lost\.example lost\.example:443 ssl/, "unknown target falls back to the VE (https)");

const p8443 = ctx.get_backends_for_port(8443, true);
assert.match(p8443, /backend port8443:site\.example\n {4}server port8443:site\.example host\.example:8443 ssl verify none alpn h2,http\/1\.1\n/, "8443 follows web_ve");
assert.match(p8443, /backend port8443:lost\.example\n {4}server port8443:lost\.example lost\.example:8443 ssl/, "8443 falls back to the VE for unknown target");

const p8080 = ctx.get_backends_for_port(8080, false);
assert.match(p8080, /backend port8080:site\.example\n {4}server port8080:site\.example host\.example:8080\n/, "8080 follows web_ve");

const p9200 = ctx.get_backends_for_port(9200, false);
assert.match(p9200, /backend port9200:site\.example\n {4}server port9200:site\.example host\.example:9200\n/, "9200 follows web_ve");

for (const cp of [9000, 9001, 9002]) {
    const fe = ctx.get_frontend_port(cp, true);
    const be = ctx.get_backends_for_port(cp, true);
    assert.match(fe, new RegExp(`use_backend port${cp}:site\\.example if \\{ hdr\\(host\\) -i site\\.example:${cp} \\}`), `codepad ${cp} frontend follows web_ve target eligibility`);
    assert.match(be, new RegExp(`backend port${cp}:site\\.example\\n {4}server port${cp}:site\\.example host\\.example:${cp} ssl verify none\\n`), `codepad ${cp} backend follows web_ve`);
    assert.doesNotMatch(fe, new RegExp(`port${cp}:oldcp\\.example`), `codepad ${cp} frontend omitted when web_ve target is not codepad`);
    assert.doesNotMatch(be, new RegExp(`port${cp}:oldcp\\.example`), `codepad ${cp} backend omitted when web_ve target is not codepad`);
}

// A domain-only record (retire-ve) routes exactly as before its retirement.
ctx.containers["site.example"].domain_only = true;
assert.equal(ctx.get_backends_for_http(), http, "domain-only: http backends unchanged");
assert.equal(ctx.get_backends_for_https(), https, "domain-only: https backends unchanged");
assert.equal(ctx.get_backends_for_port(8443, true), p8443, "domain-only: 8443 backends unchanged");
delete ctx.containers["site.example"].domain_only;

console.log("webve.test: passed");
