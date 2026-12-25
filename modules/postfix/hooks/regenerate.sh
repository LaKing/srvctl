#!/bin/bash

##
##   modules/postfix/hooks/regenerate.sh — refresh the relay map.
##
##   Runs via 'run_hook regenerate' from 'sc regenerate' and from the
##   container-creating commands (add-ve, add-ve-user, add-network-ve,
##   add-codepad). Rewrites /etc/postfix/relaydomains from the datastore
##   and postmaps it (libs/postfixlib.sh), updates the postfix of mail_ve
##   targets (libs/mailvelib.sh), delivers each running container's own
##   certificate to its postfix and dovecot (mailcert.js), removes DKIM signing from the amavis
##   reinjection and SMTP AUTH without a backend, orders amavisd after
##   network-online.target (libs/postfixlib.sh), then restarts the host
##   postfix.service (libs/systemdlib.sh).
##

## FIXME(v4): low — full restart (not reload) on every regenerate drops
## in-flight SMTP connections even when only the relaydomains map changed;
## and a failed restart aborts the whole invoking command via run_hook's
## exif (see libs/systemdlib.sh).

regenerate_etc_postfix_relaydomains

## Targets of the container field mail_ve accept the handed-over domains. A
## failing target is reported, not fatal: it must not stop the host postfix
## restart below or the hooks of later modules.
regenerate_mail_ves || ntc "mail_ve: see the errors above; the next regenerate retries"

## Refresh the SMTP TLS cert on every regenerate so a renewed host/wildcard cert
## reaches postfix WITHOUT a full update-install (previously it was installed
## only at update-install, so renewals never propagated to mail). Idempotent —
## re-copies the same bytes when unchanged. Guarded so it is a no-op where the
## certificates module or /etc/postfix is absent.
if command -v install_service_hostcertificate > /dev/null 2>&1 && [[ -d /etc/postfix ]]
then
    install_service_hostcertificate /etc/postfix
fi

## Each running container's own certificate to its postfix and dovecot
## (mailcert.js, one Node pass; reloads only what changed). haproxy's
## regenerate hook, earlier in module order, has run regenerate_certificates.
## Problems are reported, never fatal to regenerate.
/bin/node "$SC_INSTALL_DIR/modules/postfix/mailcert.js" || ntc "mail certificates: see the errors above; the next regenerate retries"

## No DKIM signing on the amavis reinjection (libs/postfixlib.sh). Before the
## restart below, which loads the changed master.cf.
regenerate_reinjection_milters

## SMTP AUTH off where its backend is missing (libs/postfixlib.sh)
regenerate_smtp_auth

## amavisd waits for the network at boot (libs/postfixlib.sh)
regenerate_amavisd_ordering

restart_postfix
