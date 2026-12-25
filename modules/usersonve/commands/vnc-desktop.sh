#!/bin/bash

## @@@ vnc-desktop [DESKTOP]
## @en Add user x with a passwordless VNC desktop:0 (kiosk by default)
## &en Create a workspace with a passwordless VNC server as a remote desktop on port 5900.
## &en The default (none) is a kiosk session running /home/x/autostart.sh, which
## &en install-crossover and install-qlcplus set to their application.
## &en Other desktops: LXDE | awesome | i3 | lxqt | mate | openbox | ratpoison | xfce | xmonad | fluxbox
## &en Run ls /usr/share/xsessions to see available desktops after installation. GNOME is not supported.

## Kiosk provisioner: creates the fixed appliance user x and an UNAUTHENTICATED
## TigerVNC remote desktop on display :0 (securitytypes=none, firewall opened
## permanently), wired to the /home/x/autostart.sh contract that
## install-crossover / install-qlcplus later overwrite with their app.

## Guard: refuse to run outside the srvctl dispatcher (module-local exit code).
[[ $SRVCTL ]] || exit 4

ve_only
root_only

msg "We are on VE: $SC_ON_VE"

## Default is the bare kiosk session (the none.desktop xsession written below).
DESKTOP="none"

if [[ $ARG ]]
then
    DESKTOP="$ARG"
fi

## GNOME 50+ is Wayland-only (Fedora 43 dropped its X11 session), so TigerVNC
## cannot host it, and gnome-remote-desktop's VNC (TLS-only, type 18) is not
## usable with RealVNC Viewer / TigerVNC.
if [[ $DESKTOP == gnome* ]]
then
    err "GNOME is not supported: it has no X11 session for TigerVNC. Use 'vnc-desktop' (kiosk) or an X11 desktop (xfce, mate, lxqt, ...)."
    exit 22
fi

msg "Install $DESKTOP Desktop VNC for user x"

sc_install tigervnc-server
exif

msg "Create user x"
if ! id x &> /dev/null
then
    run adduser x
    exif "adduser x failed"
fi

## Remove what an earlier GNOME attempt of this command left behind: its
## relays and the GNOME session would hold port 5900 or display resources,
## and its vncserver.service is rewritten below anyway.
for u in vnc-tls-relay.service vnc-noauth-relay.service gnome-headless-session@x.service
do
    if [[ -e /etc/systemd/system/$u ]] || [[ -d /etc/systemd/system/$u.d ]] || systemctl is-active --quiet "$u"
    then
        msg "Remove GNOME leftover: $u"
        if [[ $u == *@* ]]
        then
            run systemctl stop "$u"
        else
            run systemctl disable --now "$u"
        fi
        rm -rf "/etc/systemd/system/$u" "/etc/systemd/system/$u.d"
    fi
done
rm -f /usr/local/libexec/vnc-tls-relay /usr/local/libexec/vnc-noauth-relay /usr/local/libexec/vnc-gnome-password
if [[ -f /home/x/.config/systemd/user/gnome-session.target.wants/gnome-remote-desktop-headless.service ]]
then
    rm -f /home/x/.config/systemd/user/gnome-session.target.wants/gnome-remote-desktop-headless.service
    run loginctl disable-linger x
fi

## Note: no VNC password is set up — access control is securitytypes=none in
## the .vnc/config written below (see the FIXME at the firewall opening).
mkdir -p /home/x/.vnc

## The "none" xsession: a bare kiosk session that just execs the autostart
## contract, so the VNC session works without any desktop environment.
mkdir -p /usr/share/xsessions
cat > /usr/share/xsessions/none.desktop << EOF
[Desktop Entry]
Type=Application
Name=Kiosk
Exec=/home/x/autostart.sh
Terminal=false
Comment=Custom
EOF

if [[ $DESKTOP != "none" ]]
then
    msg 'The appropriate full desktop group: dnf -y group install "Basic Desktop"'
    dnf group list --available '*desktop'
    msg '.. or the one from Available Environment Groups'

    ## its either a group, or a package
    dnf -y install "$DESKTOP"
fi

## FIXME(v4): securitytypes=none (in .vnc/config below) plus this permanently
## opened vnc-server firewall service = unauthenticated remote desktop;
## intentional kiosk design, but security-sensitive — must be a conscious
## decision in v4.
## Only where firewalld runs (it does not in every VE).
if firewall-cmd --state &> /dev/null
then
    run firewall-cmd --add-service=vnc-server --permanent
    run firewall-cmd --reload
fi


msg "Create VNC config"

cat > /home/x/.vnc/config << EOF
## To use a password, use
#securitytypes=vncauth

desktop="D250 Laboratories"
session=$DESKTOP
securitytypes=none
geometry=1920x1080

EOF

chown x:x /home/x/.vnc

msg "Create VNC user config"

cat > /etc/tigervnc/vncserver.users << EOF
#
# This file assigns users to specific VNC display numbers.
# The syntax is <display>=<username>. E.g.:
#
:0=x
EOF

dnf -y install xbindkeys

## Bind Ctrl+Alt+Del to the autostart contract (kiosk "restart the app" key).
echo '' > /home/x/.xbindkeysrc
echo '"/home/x/autostart.sh"' >> /home/x/.xbindkeysrc
echo '  Control + Alt + Delete' >> /home/x/.xbindkeysrc
chown x:x /home/x/.xbindkeysrc

## The kiosk autostart contract (also run by Ctrl+Alt+Del); install-crossover
## and install-qlcplus overwrite it with their application. An existing one
## (with an exec line) is kept; otherwise seed one that keeps the empty
## session open - a script that just exits would end the VNC session and make
## vncserver.service (Restart=always) restart every second.
if [[ -s /home/x/autostart.sh ]] && grep -q '^exec' /home/x/autostart.sh
then
    msg "Keeping the existing kiosk application in /home/x/autostart.sh"
else
    cat > /home/x/autostart.sh << 'EOF'
#!/bin/bash
## Written by 'srvctl vnc-desktop': an empty kiosk session; install-crossover
## or install-qlcplus replace it with their application.
pkill -u x -x xbindkeys
xbindkeys &
exec sleep infinity
EOF
fi

chmod +x /home/x/autostart.sh
chown x:x /home/x/autostart.sh

msg "Create vncserver.service"

## Forking unit around vncsession-start for display :0 (mapped to user x in
## vncserver.users above); the SELinuxContext is required for vnc_session_t.
cat > /etc/systemd/system/vncserver.service << EOF

[Install]
WantedBy = multi-user.target

[Unit]
Description=VNC-$DESKTOP-desktop
After=syslog.target network.target

[Service]
Type=forking
ExecStart=/usr/libexec/vncsession-start :0
PIDFile=/run/vncsession-:0.pid
SELinuxContext=system_u:system_r:vnc_session_t:s0
Restart=always
RestartSec=1s

EOF

msg "Start vncserver.service"

run systemctl daemon-reload
run systemctl enable vncserver
exif "enabling vncserver.service failed"
## Start from a clean display :0. x is the dedicated kiosk user, so all its
## processes belong to the VNC session (or to a leftover one, e.g. GNOME's
## Xwayland, which also used :0); without them, X lock files for :0 are stale
## and would make Xvnc :0 exit at once.
run systemctl stop vncserver
loginctl terminate-user x &> /dev/null
pkill -KILL -u x &> /dev/null
sleep 1
rm -f /tmp/.X0-lock /tmp/.X11-unix/X0
systemctl reset-failed vncserver &> /dev/null

run systemctl restart vncserver
exif "vncserver.service failed to start"

## The VNC server must answer on port 5900 with security type None (1).
for _ in 1 2 3 4 5 6 7 8 9 10
do
    ss -ltn 'sport = :5900' | grep -q LISTEN && break
    sleep 1
done
# shellcheck disable=SC2016 ## the inner script expands in the child bash
vnc_types="$(timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/5900
    head -c 12 <&3 > /dev/null
    printf "RFB 003.008\n" >&3
    n="$(head -c 1 <&3 | od -An -tu1)"
    (( n > 0 )) && head -c "$n" <&3 | od -An -tu1' 2> /dev/null | tr -s ' \n' ' ')"
if [[ " $vnc_types " != *" 1 "* ]]
then
    run systemctl status --no-pager vncserver
    run journalctl -u vncserver -n 30 --no-pager
    ## TigerVNC's own logs (vncsession, Xvnc and the session script)
    for f in /home/x/.local/state/tigervnc/*.log /home/x/.vnc/*.log /var/log/vncsession-:0.log
    do
        [[ -f $f ]] || continue
        msg "--- $f"
        tail -n 30 "$f"
    done
    err "The VNC server does not answer on port 5900 without a password (security types:${vnc_types:- none})."
    exit 1
fi
run systemctl status --no-pager vncserver

msg "VNC $DESKTOP Desktop installation complete: connect to $(hostname -I | awk '{print $1}'):5900 without a password. Control it with: sc vncserver restart|stop|status"
if [[ $DESKTOP == "none" ]]
then
    msg "Kiosk session: $(grep '^exec' /home/x/autostart.sh | tail -1) (from /home/x/autostart.sh)"
else
    msg "Available installed xsessions:"
    run ls /usr/share/xsessions
fi
