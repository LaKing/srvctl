#!/bin/bash

##
##   modules/opendkim/libs/rebuildlib.sh — rebuild Fedora's opendkim with the
##   Lua stack fix (commands/rebuild-opendkim.sh).
##
##   Fedora's 0001-support-for-lua-5.3.patch turns '== 502' into '>= 502' in
##   opendkim-lua.c but leaves the 'lua_pop(l, 1)' that only the luaL_register
##   branch needs. On Lua >= 5.2 'lua_setglobal' already left the stack empty,
##   so the pop goes below the stack base; Lua 5.4 and 5.5 'lua_settop' then
##   try to close stack[0] as a to-be-closed variable and abort. Every
##   SetupPolicyScript (and screen/stats/final script) therefore kills opendkim
##   at config load, whatever the script says. Upstream 'develop' moved the pop
##   into the '#else' branch; conf/opendkim-lua54-setglobal-pop.patch does the
##   same for the four hooks. Seen on fc40 (Lua 5.4) and fc45 (Lua 5.5).
##   Lua 5.5 has a second fault: its lua_dump ends with an empty write (NULL, 0),
##   which dkimf_lua_writer asserts against. The patch returns before the assert.
##
##   The package is built on the host from its own Fedora source rpm, so the
##   result matches the host's release; the Release gets '.srvctl2', which
##   sorts above Fedora's same build. Raise the number whenever
##   the patch changes, or dnf keeps the installed build. A later Fedora update with a higher
##   Release replaces it: opendkim_lua_probe tells whether that one is fixed.
##

## run only with srvctl
[[ $SRVCTL ]] || exit 4

## opendkim_lua_probe: 0 when opendkim can load a SetupPolicyScript. Runs only
## the config check (-n) on a throwaway config, so nothing is started; the
## broken build exits 134 (SIGABRT).
function opendkim_lua_probe {
    local dir rc
    dir="$(mktemp -d)"
    echo 'odkim.verify(ctx)' > "$dir/probe.lua"
    printf 'Socket inet:18891@127.0.0.1\nSetupPolicyScript %s/probe.lua\n' "$dir" > "$dir/probe.conf"
    ## in a subshell, so bash's "Aborted (core dumped)" report goes to /dev/null too
    ("${SC_OPENDKIM_BIN:-opendkim}" -n -x "$dir/probe.conf") > /dev/null 2>&1
    rc=$?
    rm -rf "$dir"
    return "$rc"
}

## opendkim_patch_spec <spec> <patch file name>: add the patch after the last
## PatchN line and mark the Release. Relies on %autosetup applying every PatchN.
function opendkim_patch_spec {
    local spec="$1" name="$2"
    grep -q '^%autosetup' "$spec" || { err "opendkim.spec has no %autosetup: the patch would not be applied"; return 1; }
    awk -v p="Patch90: $name" '{ l[NR] = $0; if ($0 ~ /^Patch[0-9]*:/) last = NR }
        END { for (i = 1; i <= NR; i++) { print l[i]; if (i == last) print p } }' "$spec" > "$spec.new" && mv "$spec.new" "$spec"
    sed -i -E 's/^(Release:[[:space:]]*.*%\{\?dist\})[[:space:]]*$/\1.srvctl2/' "$spec"
    grep -q "^Patch90: $name\$" "$spec" || { err "could not add Patch90 to opendkim.spec"; return 1; }
    grep -q '^Release:.*%{?dist}\.srvctl2$' "$spec" || { err "could not mark the Release in opendkim.spec"; return 1; }
}

## rebuild_opendkim: download, patch, build and install; then restart opendkim
## if the live config loads. The work directory is removed in every case.
function rebuild_opendkim {
    local patch="$SC_INSTALL_DIR/modules/opendkim/conf/opendkim-lua54-setglobal-pop.patch"
    local work spec f n ok=1
    local -a rpms=()
    work="$(mktemp -d /var/tmp/srvctl-opendkim.XXXXXX)"
    (
        set -e
        msg "rebuild-opendkim: build tools and source rpm in $work"
        dnf -y -q install rpm-build dnf-plugins-core
        dnf -q download --source --destdir "$work" opendkim
        rpm -i --define "_topdir $work" "$work"/opendkim-*.src.rpm
    ) || { err "rebuild-opendkim: could not fetch the source rpm"; rm -rf "$work"; return 1; }

    spec="$work/SPECS/opendkim.spec"
    cp "$patch" "$work/SOURCES/"
    opendkim_patch_spec "$spec" "$(basename "$patch")" || { rm -rf "$work"; return 1; }

    msg "rebuild-opendkim: build dependencies and rpmbuild"
    if dnf -y -q builddep "$spec" && rpmbuild --define "_topdir $work" --define 'debug_package %{nil}' --nocheck -bb "$spec" > "$work/build.log" 2>&1
    then
        ## upgrade only the subpackages that are installed now
        for f in "$work"/RPMS/*/*.rpm
        do
            n="$(rpm -qp --qf '%{NAME}' "$f" 2> /dev/null)"
            rpm -q "$n" > /dev/null 2>&1 && rpms+=("$f")
        done
        if (( ${#rpms[@]} )) && dnf -y -q install "${rpms[@]}"
        then
            ok=0
        else
            err "rebuild-opendkim: installing the built packages failed"
        fi
    else
        err "rebuild-opendkim: build failed; last lines of the log:"
        tail -20 "$work/build.log" >&2
    fi
    rm -rf "$work"
    (( ok == 0 )) || return 1

    msg "rebuild-opendkim: installed $(rpm -q opendkim)"
    opendkim_lua_probe || { err "rebuild-opendkim: the new build still cannot load a Lua script"; return 1; }
    opendkim -n -x /etc/opendkim.conf || { err "rebuild-opendkim: /etc/opendkim.conf does not load; opendkim not restarted"; return 1; }
    restart_opendkim
}
