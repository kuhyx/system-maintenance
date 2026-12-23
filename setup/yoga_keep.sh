#!/bin/bash

# ============================================================================
# Runs on the new PC as root, sent there by `setup/yoga_keep.py <name>`:
# from then on the main PC gets in for good, and nobody types a line again.
#
#   bash -s -- <user> <home network> <public key>
#
#   - one line in ~/.ssh/authorized_keys, good from the home network only
#   - /etc/sudoers.d/zz-main-pc-access: sudo with no password for that user
#   - sshd stays on, with keys only when the door was what turned it on
# The door's own undo.sh still takes the one-time door out (its key, its sudo
# rule, the lid rule, its timer), but it no longer turns sshd off.
#
# To end this access, on the new PC: sudo /var/lib/main-pc-access/undo.sh
# ============================================================================

set -euo pipefail

readonly ROOT="${KEEP_ROOT:-}" # tests
readonly DOOR_UNDO="$ROOT/var/lib/yoga-door/undo.sh"
readonly DOOR_CONF="$ROOT/etc/ssh/sshd_config.d/10-yoga-door.conf"
readonly STATE="$ROOT/var/lib/main-pc-access"
readonly SUDOERS="$ROOT/etc/sudoers.d/zz-main-pc-access"
readonly SSHD_CONF="$ROOT/etc/ssh/sshd_config.d/10-main-pc-access.conf"

die() {
    printf 'yoga-keep: %s\n' "$*" >&2
    exit 1
}

# write_undo <home> <sshd was: on|off>
write_undo() {
    install -d -m 700 "$STATE"
    cat >"$STATE/undo.sh" <<EOF
#!/bin/bash
# Ends the lasting access of the main PC to this PC. Run as root.
main() {
    rm -f '$SUDOERS'
    [[ ! -f '$1/.ssh/authorized_keys' ]] || sed -i '/ main-pc-access\$/d' '$1/.ssh/authorized_keys'
    if [[ '$2' == off ]]; then
        rm -f '$SSHD_CONF'
        systemctl disable --now sshd.service 2>/dev/null
    fi
    rm -rf '$STATE'
    echo "yoga-keep: the main PC has no access to this PC any more"
}
main
EOF
    chmod 700 "$STATE/undo.sh"
}

main() {
    local user="$1" net="$2" pubkey="$3" home keys was=on
    [[ "$net" =~ ^[0-9.]+/[0-9]+$ ]] || die "not a network: $net"
    [[ "$pubkey" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+$ ]] || die "not a public key"
    home="${KEEP_HOME:-$(getent passwd "$user" | cut -d: -f6)}"
    [[ -d "$home" ]] || die "the user $user has no home folder"
    keys="$home/.ssh/authorized_keys"

    # How sshd was before the door. A second run knows it from the first one.
    ! grep -qF "[[ 'off' == off ]]" "$DOOR_UNDO" 2>/dev/null || was=off
    [[ -x "$STATE/undo.sh" ]] || write_undo "$home" "$was"

    printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$user" >"$SUDOERS.new" # a name with a dot is not read by sudo
    chmod 440 "$SUDOERS.new"
    visudo -cf "$SUDOERS.new" >/dev/null || die "visudo refused the sudo rule"
    mv "$SUDOERS.new" "$SUDOERS"

    touch "$keys"
    sed -i '/ main-pc-access$/d' "$keys"
    printf 'from="%s" %s main-pc-access\n' "$net" "$pubkey" >>"$keys"
    chown "$user:" "$keys"
    chmod 600 "$keys"

    [[ ! -f "$DOOR_CONF" ]] || mv "$DOOR_CONF" "$SSHD_CONF"
    [[ ! -f "$DOOR_UNDO" ]] || sed -i "s/\[\[ 'off' == off \]\]/[[ 'on' == off ]]/" "$DOOR_UNDO"
    systemctl enable --now sshd.service
    echo "yoga-keep: the main PC may log in as $user from $net for good"
}

main "$@"
