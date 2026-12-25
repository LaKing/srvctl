#!/bin/bash
#
# modules/postfix/selftest/mailcert.test.sh — each container's own
# certificate to its postfix and dovecot (mailcert.js over pkilib.js), run as
# the regenerate hook runs it: the real entry point, a fixture datastore and
# clusters.json, a fixture /srv and a stub systemctl. Never the live /srv.
#
#  a. an admin wildcard (*.d250.hu for container foo.d250.hu) is refused;
#  b. m1r0.de holding *.m1r0.de while mail.m1r0.de exists is refused; so is
#     a wildcard covering a dotless container or a datastore host;
#  c. an in-scope wildcard (*.mail.m1r0.de) is delivered to postfix and
#     dovecot: key 0600 owned like the rootfs, fullchain only in certs/,
#     the sha256 recorded on the host, both services reloaded;
#  d. a tenant's own valid certificate is preserved;
#  e. stale carried files (expired, self-signed) are replaced;
#  f. a stopped container, one without postfix/dovecot, one without an
#     eligible certificate and one without the dovecot tree are skipped
#     (no directory created) and the pass exits 0;
#  g. a second regenerate touches no file and reloads nothing;
#  h. a renewed certificate replaces what srvctl delivered before;
#  i. a FIFO at the key: the certificate is not touched; a certs/ symlink
#     out of the rootfs: nothing outside is written; both reported.
# Offline: openssl and node only.
#
# Run: bash modules/postfix/selftest/mailcert.test.sh

set -u
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
MAILCERT="$REPO/modules/postfix/mailcert.js"

pass=0; fail=0
ok() { if [[ "$2" == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "  FAIL $1: got '$2' want '$3'"; fi; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$TMP" || exit 1

q() { "$@" > /dev/null 2>&1; }
stamp() { date -u -d "$1" +%Y%m%d%H%M%SZ; }
q openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -subj "/O=Selftest/CN=CA" -days 30
q openssl req -x509 -newkey rsa:2048 -nodes -keyout ca2.key -out ca2.crt -subj "/O=Tenant/CN=CA" -days 30

# leaf NAME CN SANS [NOT_BEFORE NOT_AFTER] — NAME.key, NAME.crt, NAME.pem (key + leaf + CA)
leaf() {
    local from="${4:-1 day ago}" to="${5:-30 days}" ca="${6:-ca}"
    q openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$2"
    printf 'subjectAltName=%s\n' "$3" > "$1.ext"
    q openssl x509 -req -in "$1.csr" -CA "$ca.crt" -CAkey "$ca.key" -CAcreateserial -out "$1.crt" -extfile "$1.ext" \
        -not_before "$(stamp "$from")" -not_after "$(stamp "$to")"
    cat "$1.crt" "$ca.crt" > "$1.chain"
    cat "$1.key" "$1.crt" "$ca.crt" > "$1.pem"
}
leaf admin "*.d250.hu" "DNS:*.d250.hu,DNS:d250.hu"
leaf m1r0 "m1r0.de" "DNS:m1r0.de,DNS:*.m1r0.de"
leaf mail "mail.m1r0.de" "DNS:mail.m1r0.de,DNS:*.mail.m1r0.de"
leaf mail2 "mail.m1r0.de" "DNS:mail.m1r0.de,DNS:*.mail.m1r0.de"
leaf cdn "cdn.test" "DNS:cdn.test,DNS:*.cdn.test"
leaf corp "corp.test" "DNS:corp.test,DNS:*.corp.test"
leaf tenant "tenant.test" "DNS:tenant.test"
leaf own "tenant.test" "DNS:tenant.test" "1 day ago" "30 days" ca2
leaf stale "stale.test" "DNS:stale.test"
leaf old "stale.test" "DNS:stale.test" "60 days ago" "2 days ago"
leaf self "self.test" "DNS:self.test"
leaf nopf "nopf.test" "DNS:nopf.test"
leaf nodove "nodove.test" "DNS:nodove.test"
leaf down "down.test" "DNS:down.test"
leaf fifo "fifo.test" "DNS:fifo.test"
leaf swap "swap.test" "DNS:swap.test"
q openssl req -x509 -newkey rsa:2048 -nodes -keyout ph.key -out ph.crt -subj "/CN=r2.d250.hu" -days 3650

W="$TMP/w"; ds="$W/ds"; srv="$W/srv"; bin="$W/bin"; state="$W/state"
mkdir -p "$ds/cert/wildcard" "$bin"
host="$(node -p 'require("os").hostname()')"
printf '{"c1":{"%s":{"host_ip":"192.0.2.1"},"r9.corp.test":{"host_ip":"192.0.2.9"}}}\n' "$host" > "$W/clusters.json"
echo '{}' > "$ds/users.json"
echo '{"foo.d250.hu":{},"m1r0.de":{},"mail.m1r0.de":{},"cdn.test":{},"foo":{},"corp.test":{},
  "tenant.test":{},"stale.test":{},"self.test":{},"nopf.test":{},"nodove.test":{},"down.test":{},
  "nocert.test":{},"fifo.test":{},"swap.test":{}}' > "$ds/containers.json"
cp admin.pem "$ds/cert/wildcard/foo.d250.hu.pem"
cp m1r0.pem "$ds/cert/wildcard/m1r0.de.pem"
cp mail.pem "$ds/cert/wildcard/mail.m1r0.de.pem"
cp cdn.pem "$ds/cert/wildcard/cdn.test.pem"
cp corp.pem "$ds/cert/corp.test.pem"
for c in tenant stale self nopf nodove down fifo swap; do cp "$c.pem" "$ds/cert/$c.test.pem"; done

RUNNING="foo.d250.hu m1r0.de mail.m1r0.de cdn.test foo corp.test tenant.test stale.test self.test nopf.test nodove.test nocert.test fifo.test swap.test"
cat > "$bin/systemctl" <<'SH'
#!/bin/bash
if [[ $1 == list-units ]]; then
    for c in $STUB_RUNNING; do printf 'srvctl-nspawn@%s.service loaded active running nspawn %s\n' "$c" "$c"; done
    exit 0
fi
echo "$*" >> "$STUB_LOG"
SH
chmod 755 "$bin/systemctl"

pf() { echo "$srv/$1/rootfs/etc/pki/tls"; }
dv() { echo "$srv/$1/rootfs/etc/pki/dovecot"; }
# container NAME [nopostfix] [nodovecot] — a rootfs as built: self-signed placeholders
container() {
    local r="$srv/$1/rootfs"
    mkdir -p "$r/etc/pki/tls/certs" "$r/etc/pki/tls/private"
    if [[ ${2:-} != nopostfix ]]; then
        mkdir -p "$r/etc/postfix"
        cp ph.crt "$r/etc/pki/tls/certs/postfix.pem"; cp ph.key "$r/etc/pki/tls/private/postfix.key"
        chmod 600 "$r/etc/pki/tls/private/postfix.key"
    fi
    if [[ ${3:-} != nodovecot ]]; then
        mkdir -p "$r/etc/dovecot" "$r/etc/pki/dovecot/certs" "$r/etc/pki/dovecot/private"
        cp ph.crt "$r/etc/pki/dovecot/certs/dovecot.pem"; cp ph.key "$r/etc/pki/dovecot/private/dovecot.pem"
    fi
}
for c in foo.d250.hu m1r0.de mail.m1r0.de cdn.test foo corp.test tenant.test stale.test self.test down.test nocert.test; do container "$c"; done
container nopf.test nopostfix nodovecot
container nodove.test "" nodovecot
cp own.chain "$(pf tenant.test)/certs/postfix.pem"; cp own.key "$(pf tenant.test)/private/postfix.key"
cp old.chain "$(pf stale.test)/certs/postfix.pem"; cp old.key "$(pf stale.test)/private/postfix.key"
q openssl req -x509 -newkey rsa:2048 -nodes -keyout "$(pf self.test)/private/postfix.key" -out "$(pf self.test)/certs/postfix.pem" -subj "/CN=self.test" -days 300

mc() {
    env PATH="$bin:$PATH" STUB_RUNNING="$RUNNING" STUB_LOG="$W/systemctl.log" SC_DATASTORE_DIR="$ds" \
        SRVCTL_SELFTEST=true SRVCTL_SELFTEST_CLUSTERS_FILE="$W/clusters.json" SRVCTL_SELFTEST_HOSTNAME="$host" \
        SC_COMPANY_DOMAIN=cdn.test SC_SRV_ROOT="$srv" SC_MAILCERT_STATE_DIR="$state" \
        timeout 60 node "$MAILCERT" 2>&1
}
same() { cmp -s "$1" "$2" && echo same || echo differs; }
snap() { find "$srv" "$state" -exec stat -c '%n %i %Y %Z %a %s' {} + | sort; }

: > "$W/systemctl.log"
out="$(mc)"; st=$?
ok "pass exits 0" "$st" "0"

# --- a. admin wildcard
ok "a: *.d250.hu refused for foo.d250.hu" "$(grep -c 'foo.d250.hu refused: wildcard/foo.d250.hu.pem: SAN \*.d250.hu is not under foo.d250.hu' <<< "$out")" "1"
ok "a: foo.d250.hu keeps its files" "$(same "$(pf foo.d250.hu)/certs/postfix.pem" ph.crt) $(same "$(dv foo.d250.hu)/certs/dovecot.pem" ph.crt)" "same same"

# --- b. a wildcard covering another container or a host
ok "b: *.m1r0.de refused while mail.m1r0.de exists" "$(grep -c 'm1r0.de refused: wildcard/m1r0.de.pem: SAN \*.m1r0.de covers mail.m1r0.de' <<< "$out")" "1"
ok "b: m1r0.de keeps its file" "$(same "$(pf m1r0.de)/certs/postfix.pem" ph.crt)" "same"
ok "b: *.cdn.test refused, dotless foo is foo.cdn.test" "$(grep -c 'cdn.test refused: .*covers foo.cdn.test' <<< "$out")" "1"
ok "b: *.corp.test refused, it covers host r9.corp.test" "$(grep -c 'corp.test refused: cert/corp.test.pem: .*covers r9.corp.test' <<< "$out")" "1"

# --- c. in-scope wildcard delivered
m="$(pf mail.m1r0.de)"; md="$(dv mail.m1r0.de)"
ok "c: postfix key and fullchain" "$(same "$m/private/postfix.key" mail.key) $(same "$m/certs/postfix.pem" mail.chain)" "same same"
ok "c: dovecot key and fullchain" "$(same "$md/private/dovecot.pem" mail.key) $(same "$md/certs/dovecot.pem" mail.chain)" "same same"
ok "c: key modes 0600, certs 0644" "$(stat -c %a "$m/private/postfix.key" "$md/private/dovecot.pem" "$m/certs/postfix.pem" | tr '\n' ' ')" "600 600 644 "
ok "c: key owned like the rootfs" "$(stat -c %u "$m/private/postfix.key")" "$(stat -c %u "$srv/mail.m1r0.de/rootfs")"
ok "c: no key in certs/" "$(grep -c 'PRIVATE KEY' "$m/certs/postfix.pem" "$md/certs/dovecot.pem" | tr '\n' ' ')" "$m/certs/postfix.pem:0 $md/certs/dovecot.pem:0 "
ok "c: sha256 recorded per target path" "$(node -e '
const s = require(process.argv[1]); const sha = (f) => require("crypto").createHash("sha256").update(require("fs").readFileSync(f)).digest("hex");
console.log([s["/etc/pki/tls/private/postfix.key"].includes(sha(process.argv[2])), s["/etc/pki/tls/certs/postfix.pem"].includes(sha(process.argv[3])),
  s["/etc/pki/dovecot/certs/dovecot.pem"].includes(sha(process.argv[3]))].join(" "));' "$state/mail.m1r0.de.json" "$TMP/mail.key" "$TMP/mail.chain")" "true true true"
ok "c: postfix and dovecot reloaded in mail.m1r0.de" "$(grep -c '^-M mail.m1r0.de try-reload-or-restart \(postfix\|dovecot\).service$' "$W/systemctl.log")" "2"

# --- d. tenant's own certificate preserved
ok "d: tenant's own postfix pair preserved" "$(same "$(pf tenant.test)/certs/postfix.pem" own.chain) $(same "$(pf tenant.test)/private/postfix.key" own.key)" "same same"
ok "d: tenant's stale dovecot placeholder still replaced" "$(same "$(dv tenant.test)/certs/dovecot.pem" tenant.chain)" "same"

# --- e. stale carried files replaced
ok "e: expired postfix.pem replaced" "$(same "$(pf stale.test)/certs/postfix.pem" stale.chain) $(same "$(pf stale.test)/private/postfix.key" stale.key)" "same same"
ok "e: self-signed postfix.pem replaced" "$(same "$(pf self.test)/certs/postfix.pem" self.chain) $(same "$(pf self.test)/private/postfix.key" self.key)" "same same"

# --- f. skips
ok "f: stopped container untouched" "$(same "$(pf down.test)/certs/postfix.pem" ph.crt)" "same"
ok "f: no postfix/dovecot: nothing written" "$(find "$(pf nopf.test)" -type f | grep -c .)" "0"
ok "f: no dovecot tree: postfix delivered, nothing created" "$(same "$(pf nodove.test)/certs/postfix.pem" nodove.chain) $([[ -e $srv/nodove.test/rootfs/etc/pki/dovecot ]] && echo created || echo absent)" "same absent"
ok "f: no eligible certificate untouched" "$(same "$(pf nocert.test)/certs/postfix.pem" ph.crt)" "same"
ok "f: summary line" "$(grep -c '1 stopped, 1 without postfix/dovecot' <<< "$out")" "1"
ok "f: no reload in skipped containers" "$(grep -c '\(down\|nopf\|nocert\|foo.d250\|tenant\.test try-reload-or-restart postfix\)' "$W/systemctl.log")" "0"

# --- g. second regenerate: nothing touched, nothing reloaded
before="$(snap)"; : > "$W/systemctl.log"
out="$(mc)"
ok "g: no file touched" "$(diff <(echo "$before") <(snap) > /dev/null && echo same || echo changed)" "same"
ok "g: nothing reloaded" "$(grep -c . "$W/systemctl.log")" "0"
ok "g: nothing delivered" "$(grep -c 'delivered to' <<< "$out")" "0"

# --- h. renewal replaces srvctl's earlier delivery
cp mail2.pem "$ds/cert/wildcard/mail.m1r0.de.pem"
out="$(mc)"
ok "h: renewed pair delivered" "$(same "$m/private/postfix.key" mail2.key) $(same "$m/certs/postfix.pem" mail2.chain) $(same "$md/certs/dovecot.pem" mail2.chain)" "same same same"
ok "h: reloaded once each" "$(grep -c '^-M mail.m1r0.de try-reload-or-restart' "$W/systemctl.log")" "2"

# --- i. FIFO key / symlinked certs/
container fifo.test; container swap.test
rm "$(pf fifo.test)/private/postfix.key"; mkfifo "$(pf fifo.test)/private/postfix.key"
mkdir -p "$W/outside"; cp ph.crt "$W/outside/postfix.pem"
rm -r "$(pf swap.test)/certs"; ln -s "$W/outside" "$(pf swap.test)/certs"
out="$(mc)"; st=$?
ok "i: errors make the pass exit 1 (the hook only reports it)" "$st" "1"
ok "i: FIFO key reported" "$(grep -c 'ERROR mail certificate postfix fifo.test: .*private/postfix.key ENOTREG' <<< "$out")" "1"
ok "i: certificate not touched after the key failed" "$(same "$(pf fifo.test)/certs/postfix.pem" ph.crt)" "same"
# O_NOFOLLOW|O_DIRECTORY on a symlink: ENOTDIR on Linux
ok "i: symlinked certs/ reported" "$(grep -c 'ERROR mail certificate postfix swap.test: .*\(ELOOP\|ENOTDIR\)' <<< "$out")" "1"
ok "i: outside directory unchanged" "$(ls "$W/outside") $(same "$W/outside/postfix.pem" ph.crt)" "postfix.pem same"

echo "mailcert.test.sh: $pass passed, $fail failed"
[[ $fail == 0 ]]
