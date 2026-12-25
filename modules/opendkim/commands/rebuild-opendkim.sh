#!/bin/bash

## @@@ rebuild-opendkim [force]
## @en Rebuild Fedora's opendkim with the Lua fix, so the DKIM signing policy can load
## &en Fedora's opendkim aborts at config load whenever a SetupPolicyScript is set (Lua 5.4+),
## &en so with the srvctl signing policy opendkim does not run and mail goes out unsigned.
## &en This command builds opendkim from this host's own Fedora source rpm with
## &en modules/opendkim/conf/opendkim-lua54-setglobal-pop.patch, installs it (Release *.srvctl1),
## &en checks the config and restarts opendkim. Build dependencies stay installed.
## &en Nothing is done when the installed opendkim already loads Lua scripts; 'force' rebuilds anyway.
## &en Run it again after a Fedora opendkim update or a host upgrade.

## run only with srvctl
[[ $SRVCTL ]] || exit 4

root_only

if opendkim_lua_probe && [[ $ARG != force ]]
then
    msg "$(rpm -q opendkim) loads Lua policy scripts; nothing to do ('force' rebuilds anyway)"
    systemctl is-active --quiet opendkim.service || restart_opendkim
    exit_0
fi

rebuild_opendkim
exif "rebuild-opendkim failed"
