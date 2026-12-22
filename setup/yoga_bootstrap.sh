#!/bin/bash

# ============================================================================
# What a new PC runs to let the main PC in. The door (setup/yoga_door.py)
# serves this file at /y with three values filled in: its own address, a
# public ssh key and a one-time number. On the new PC, as its own user:
#
#   curl <main PC>:7411/y | sudo bash -s <code>
#
# What it changes here, and what undo.sh puts back:
#   - installs sudo and openssh when they are missing (these two stay)
#   - turns sshd on; when it was off before, it takes keys only and undo
#     turns it off again
#   - adds one line to ~/.ssh/authorized_keys, good from the main PC only
#   - /etc/sudoers.d/zz-yoga-door: sudo with no password for that user
#   - yoga-door-awake.service: the PC stays awake with the lid shut
#   - yoga-door-undo.timer: runs undo.sh by itself after 24 hours of uptime
# Then it tells the door its user and its ssh host key, with a hash that
# proves it has the code (the code itself is not sent). The door answers
# with a proof of its own. With any other answer, or any failed step, this
# script puts everything back at once.
#
# The session on the main PC ends with: sudo /var/lib/yoga-door/undo.sh
# ============================================================================

set -euo pipefail

readonly DOOR='__DOOR__' PUBKEY='__PUBKEY__' NONCE='__NONCE__'
readonly STATE=/var/lib/yoga-door
readonly SUDOERS=/etc/sudoers.d/zz-yoga-door
readonly SSHD_CONF=/etc/ssh/sshd_config.d/10-yoga-door.conf
readonly UNITS=/etc/systemd/system

die() {
    printf 'yoga-door: %s\n' "$*" >&2
    exit 1
}

# The user the main PC logs in as: who ran sudo, else the one user of this PC.
pick_user() {
    local user="${SUDO_USER:-}" users
    if [[ -z "$user" || "$user" == root ]]; then
        mapfile -t users < <(awk -F: '$3 >= 1000 && $3 < 60000 {print $1}' /etc/passwd)
        ((${#users[@]} == 1)) ||
            die "log in as your own user and run the line with sudo (root alone cannot tell which of ${#users[@]} users to set up)"
        user="${users[0]}"
    fi
    printf '%s' "$user"
}

# write_undo <home> <sshd was: on|off>
write_undo() {
    cat >"$STATE/undo.sh" <<EOF
#!/bin/bash
# Puts back what the door of the main PC changed on this PC. Run as root.
main() {
    rm -f '$SUDOERS' '$SUDOERS.new'
    [[ ! -f '$1/.ssh/authorized_keys' ]] || sed -i '/ yoga-door\$/d' '$1/.ssh/authorized_keys'
    systemctl disable --now yoga-door-undo.timer yoga-door-awake.service 2>/dev/null
    rm -f '$UNITS/yoga-door-undo.timer' '$UNITS/yoga-door-undo.service' '$UNITS/yoga-door-awake.service'
    systemctl daemon-reload
    if [[ '$2' == off ]]; then
        rm -f '$SSHD_CONF'
        systemctl disable --now sshd.service 2>/dev/null
    fi
    rm -rf '$STATE'
    echo "yoga-door: the door on this PC is closed"
}
main
EOF
    chmod 700 "$STATE/undo.sh"
}

# Any failure after undo.sh exists puts this PC back as it was.
on_exit() {
    (($1 == 0)) && return 0
    [[ ! -x "$STATE/undo.sh" ]] || bash "$STATE/undo.sh" >&2
}

# open_sshd <sshd was: on|off>
open_sshd() {
    command -v sshd >/dev/null || pacman -Sy --needed --noconfirm openssh >/dev/null
    ssh-keygen -A >/dev/null
    if [[ "$1" == off ]]; then
        mkdir -p "${SSHD_CONF%/*}"
        printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' >"$SSHD_CONF"
        systemctl enable sshd.service 2>/dev/null
        systemctl restart sshd.service
    else
        systemctl start sshd.service
    fi
}

# let_in <user> <home>: the door's key may log in, from the main PC only.
let_in() {
    local keys="$2/.ssh/authorized_keys" from=''
    [[ ! "${DOOR%%:*}" =~ ^[0-9.]+$ ]] || from="from=\"${DOOR%%:*}\" "
    install -d -m 700 -o "$1" -g "$(id -gn "$1")" "$2/.ssh"
    touch "$keys"
    sed -i '/ yoga-door$/d' "$keys"
    printf '%s%s yoga-door\n' "$from" "$PUBKEY" >>"$keys"
    chown "$1:" "$keys"
    chmod 600 "$keys"
}

# free_sudo <user>: sudo with no password. The name sorts last in sudoers.d,
# so no other file there can ask for the password again.
free_sudo() {
    command -v sudo >/dev/null || pacman -Sy --needed --noconfirm sudo >/dev/null
    # sudo skips a file with a dot in its name, so the unchecked one is inert.
    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$1" >"$SUDOERS.new"
    chmod 440 "$SUDOERS.new"
    visudo -cf "$SUDOERS.new" >/dev/null || die "visudo refused the sudo rule"
    mv "$SUDOERS.new" "$SUDOERS"
    sudo -u "$1" sudo -n true || die "sudo with no password does not work for $1"
}

write_units() {
    cat >"$UNITS/yoga-door-awake.service" <<EOF
[Unit]
Description=Keep this PC awake while the main PC sets it up (yoga-door)

[Service]
ExecStart=/usr/bin/systemd-inhibit --what=sleep:idle:handle-lid-switch --who=yoga-door --why="the main PC sets this PC up" /usr/bin/sleep infinity

[Install]
WantedBy=multi-user.target
EOF
    cat >"$UNITS/yoga-door-undo.service" <<EOF
[Unit]
Description=Close the door the main PC came in by (yoga-door)

[Service]
Type=oneshot
ExecStart=$STATE/undo.sh
EOF
    cat >"$UNITS/yoga-door-undo.timer" <<EOF
[Unit]
Description=Close the yoga-door after 24 hours of uptime

[Timer]
OnActiveSec=24h

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    systemctl enable --now yoga-door-awake.service yoga-door-undo.timer 2>/dev/null
}

# knock <code> <user>: tell the door who we are; it must prove it has the code too.
knock() {
    local hostkey mac want got
    hostkey="$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)"
    mac="$(printf '%s\n' "$1" "$NONCE" "$2" "$hostkey" | sha256sum | cut -d' ' -f1)"
    want="$(printf '%s\n' "$1" "$NONCE" ok | sha256sum | cut -d' ' -f1)"
    got="$(curl -sS --max-time 30 --data-urlencode "user=$2" --data-urlencode "hostkey=$hostkey" \
        --data-urlencode "nonce=$NONCE" --data-urlencode "mac=$mac" "http://$DOOR/hello")" || got="no answer"
    [[ "$got" == "$want" ]] || die "the main PC said: $got. This PC is as it was before."
}

main() {
    local code="${1:-}" user home was=off
    ((EUID == 0)) || die "run it with sudo: curl $DOOR/y | sudo bash -s <code>"
    [[ "$code" =~ ^[0-9]{6}$ ]] || die "the code is 6 digits: curl $DOOR/y | sudo bash -s <code>"
    [[ -f /etc/arch-release ]] || die "this PC does not run Arch Linux"
    [[ ! -d /run/archiso ]] || die "this is the Arch USB stick: install Arch first, then run the line on the new system"
    user="$(pick_user)"
    home="$(getent passwd "$user" | cut -d: -f6)"
    [[ -d "$home" ]] || die "the user $user has no home folder"
    # A second run starts from how this PC was before the first one.
    [[ ! -x "$STATE/undo.sh" ]] || bash "$STATE/undo.sh" >/dev/null
    ! systemctl is-enabled --quiet sshd.service 2>/dev/null || was=on
    install -d -m 700 "$STATE"
    write_undo "$home" "$was"
    trap 'on_exit $?' EXIT
    open_sshd "$was"
    let_in "$user" "$home"
    free_sudo "$user"
    write_units
    knock "$code" "$user"
    echo "yoga-door: the main PC is in as $user and sets this PC up now."
    echo "yoga-door: keep this PC on, on the charger and on the network. It closes the door when it is done."
}

# The whole file must arrive before anything runs: a cut download does nothing.
main "$@"
