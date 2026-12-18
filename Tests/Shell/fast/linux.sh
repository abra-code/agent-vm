#!/bin/bash
#
# Tests/Shell/fast/linux.sh - image create --linux: what is refused before anything is
# downloaded or booted (the choice of a source, the release, the Linux guest daemon, the
# account's name, the disk's size).

test_image_create_wants_one_source() {
    run_avm image create x --linux debian-13 --ipsw /nowhere.ipsw
    assert_status 64 || return 1
    assert_err_contains "give one of --ipsw (install macOS), --linux (a Linux cloud image) or --from (start from a ready image)" || return 1
    run_avm image create x --linux debian-13 --from dev --recipe r.json
    assert_status 64 || return 1
    assert_err_contains "give one of --ipsw" || return 1
}

test_cloud_image_needs_linux() {
    run_avm image create x --ipsw /nowhere.ipsw --cloud-image /nowhere.tar.xz
    assert_status 64 || return 1
    assert_err_contains "--cloud-image is a Linux cloud image: give --linux <release> with it" || return 1
}

test_linux_release_must_be_known() {
    run_avm image create x --linux nope
    assert_status 1 || return 1
    assert_err_contains "--linux nope: this agent-vm knows debian-13, ubuntu-26.04, fedora-45 (debian or ubuntu or fedora alone means its newest)" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
    assert_missing "$AGENT_VM_HOME/Cache" || return 1
}

# Without the Linux daemon nothing is downloaded and nothing is created; a Mac program in its
# place is no Linux daemon either.
test_linux_create_needs_the_linux_daemon() {
    run_avm image create x --linux debian-13 --guest-daemon /nonexistent/agent-vm-guest
    assert_status 1 || return 1
    assert_err_contains "the Linux guest daemon /nonexistent/agent-vm-guest is missing or not a Linux program" || return 1
    assert_err_contains "Scripts/build.sh builds it when the swift.org toolchain and its static Linux SDK are installed" || return 1
    run_avm image create x --linux debian --guest-daemon "$(/usr/bin/dirname "$AGENT_VM")/agent-vm-guest"
    assert_status 1 || return 1
    assert_err_contains "is missing or not a Linux program" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
    assert_missing "$AGENT_VM_HOME/Cache" || return 1
}

test_linux_create_checks_the_account_and_the_disk() {
    # Names a Linux system has for itself are not the box user's to take.
    run_avm image create x --linux debian-13 --user sudo
    assert_status 1 || return 1
    assert_err_contains "sudo is not a usable account name" || return 1
    run_avm image create x --linux debian-13 --user systemd-box
    assert_status 1 || return 1
    run_avm image create x --linux debian-13 --disk-gb 4
    assert_status 1 || return 1
    assert_err_contains "4 GB is too small; a Linux image needs at least 8 GB" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
}

# A recipe says which guest it is for (one that says nothing is for macOS), and one for the
# other guest is refused before anything is cloned, downloaded or booted.
test_a_recipe_for_the_other_guest_is_refused_before_anything_boots() {
    fake_linux_image deb
    fake_image dev
    local _recipes="$TESTS_DIR/../../Recipes"
    run_avm image create x --from deb --recipe "$_recipes/homebrew/recipe.json"
    assert_status 1 || return 1
    assert_err_contains "Recipes/homebrew/recipe.json: it is for macOS images, and image deb runs Linux" || return 1
    assert_err_contains '(a recipe for Linux images says "guest": "linux", one for both "guest": "any")' || return 1
    run_avm image create x --from dev --recipe "$_recipes/linux-node/recipe.json"
    assert_status 1 || return 1
    assert_err_contains "Recipes/linux-node/recipe.json: it is for Linux images, and image dev runs macOS" || return 1
    # The second of two is found too, and a new Linux image refuses a macOS recipe as well.
    run_avm image create x --from deb --recipe "$_recipes/linux-node/recipe.json" --recipe "$_recipes/node/recipe.json"
    assert_status 1 || return 1
    assert_err_contains "Recipes/node/recipe.json: it is for macOS images, and image deb runs Linux" || return 1
    run_avm image create x --linux debian-13 --recipe "$_recipes/homebrew/recipe.json"
    assert_status 1 || return 1
    assert_err_contains "Recipes/homebrew/recipe.json: it is for macOS images, and image x runs Linux" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
    assert_missing "$AGENT_VM_HOME/Cache" || return 1
    # recipe check says which guest each is for.
    run_avm recipe check "$_recipes/linux-node/recipe.json" "$_recipes/agent-clis/recipe.json" "$_recipes/node/recipe.json"
    assert_status 0 || return 1
    assert_out_contains "linux-node/recipe.json: ok (linux-node: for Linux, 3 steps, 1 update step, 3 checks)" || return 1
    assert_out_contains "agent-clis/recipe.json: ok (agent-clis: for any guest, " || return 1
    assert_out_contains "node/recipe.json: ok (node: for macOS, " || return 1
}

# A cloud image of one's own must exist and be an archive or a raw disk; it is looked at before
# an image is created.
test_a_cloud_image_of_ones_own_is_looked_at_first() {
    local _linux
    _linux="$(/usr/bin/dirname "$AGENT_VM")/linux/agent-vm-guest"
    if [ ! -x "$_linux" ]; then
        skip "this build has no linux/agent-vm-guest"
        return 0
    fi
    run_avm image create x --linux debian-13 --cloud-image "$SCRATCH/none.tar.xz"
    assert_status 1 || return 1
    assert_err_contains "--cloud-image $SCRATCH/none.tar.xz: no such file" || return 1
    printf 'not a disk\n' > "$SCRATCH/notes.tar.xz"
    run_avm image create x --linux debian-13 --cloud-image "$SCRATCH/notes.tar.xz"
    assert_status 1 || return 1
    assert_err_contains "it is neither an xz-compressed tar archive, a qcow2 disk image, nor a raw disk with a partition table" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
}

# Ubuntu is a release this agent-vm knows, by its name and by the distribution's alone: the
# command gets as far as looking at the file.
test_linux_ubuntu_is_a_known_release() {
    local _linux
    _linux="$(/usr/bin/dirname "$AGENT_VM")/linux/agent-vm-guest"
    if [ ! -x "$_linux" ]; then
        skip "this build has no linux/agent-vm-guest"
        return 0
    fi
    local _release
    for _release in ubuntu-26.04 ubuntu; do
        run_avm image create x --linux "$_release" --cloud-image "$SCRATCH/none.img"
        assert_status 1 || return 1
        assert_err_contains "--cloud-image $SCRATCH/none.img: no such file" || return 1
    done
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
}

# A qcow2 file that needs what agent-vm does not read is refused by its header, with what it
# needs, before an image is created: here a version 2 file that names a backing file.
test_cloud_image_of_the_wrong_kind_is_refused() {
    local _linux
    _linux="$(/usr/bin/dirname "$AGENT_VM")/linux/agent-vm-guest"
    if [ ! -x "$_linux" ]; then
        skip "this build has no linux/agent-vm-guest"
        return 0
    fi
    printf 'QFI\373\0\0\0\2\0\0\0\0\0\0\1\0' > "$SCRATCH/backed.img"
    /usr/bin/head -c 200 /dev/zero >> "$SCRATCH/backed.img"
    run_avm image create x --linux ubuntu-26.04 --cloud-image "$SCRATCH/backed.img"
    assert_status 1 || return 1
    assert_err_contains "backed.img is not a disk image agent-vm can read: it needs a backing file" || return 1
    assert_missing "$AGENT_VM_HOME/Images/x" || return 1
}

# box sudo on boxes that do not run: a macOS box is refused; a stopped Linux box says off, is
# refused `on` (the rule is written into a running box), and `off` changes nothing in it.
test_box_sudo_on_stopped_and_macos_boxes() {
    fake_image mac
    run_avm box create m --image mac
    assert_status 0 || return 1
    run_avm box sudo m
    assert_status 64 || return 1
    assert_err_contains "box m is a macOS box" || return 1
    run_avm box list --json
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r '.[0] | has("sudo")')" "false" "a macOS box's sudo key" || return 1

    fake_linux_image deb
    fake_linux_box work deb
    run_avm box sudo work off --keep
    assert_status 64 || return 1
    assert_err_contains "--keep applies to on" || return 1
    run_avm box sudo work
    assert_status 0 || return 1
    assert_eq "$OUT" "Box work: sudo is off." "status" || return 1
    run_avm box sudo work on
    assert_status 1 || return 1
    assert_err_contains "work" || return 1
    run_avm box sudo work off
    assert_status 0 || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/work/events.jsonl" || return 1
    assert_eq "$(/usr/bin/jq -r '.formatVersion' "$AGENT_VM_HOME/Boxes/work/box.json")" "3" "the record's format" || return 1
    run_avm box sudo work --json
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -c '.sudo')" '{"hadRoot":false,"image":false,"keep":false,"on":false}' "--json" || return 1
}

# A record that says sudo is on: kept across restarts it is on in a stopped box too, for one
# run it is not; either way the box had root, which `off` does not take back.
test_box_sudo_as_the_record_says() {
    fake_linux_image deb
    fake_linux_box work deb
    local _record="$AGENT_VM_HOME/Boxes/work/box.json"
    /usr/bin/jq '.formatVersion = 4 | .hadRoot = true | .sudo = {"since": "2026-12-18T10:00:00Z", "keep": true}' "$_record" > "$SCRATCH/box.json" || { fail "jq"; return 1; }
    /bin/mv "$SCRATCH/box.json" "$_record"
    run_avm box list
    assert_status 0 || return 1
    assert_out_contains "network open  sudo" || return 1
    assert_out_contains "sudo without a password for agent since" || return 1
    assert_out_contains "kept across restarts (\`agent-vm box sudo work off\` takes it away)" || return 1
    run_avm box status work --json
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -c '[.sudo.on, .sudo.keep, .sudo.hadRoot, .box.hadRoot]')" '[true,true,true,true]' "status --json" || return 1
    # For one run: off in a stopped box, which goes at its next start.
    /usr/bin/jq '.sudo.keep = null' "$_record" > "$SCRATCH/box.json" && /bin/mv "$SCRATCH/box.json" "$_record"
    run_avm box sudo work
    assert_eq "$OUT" $'Box work: sudo is off; the rule from its last run goes when it starts.\n  It had root through box sudo: what a program left then may still be there; `agent-vm box recreate work` makes it clean.' "status" || return 1
    run_avm box sudo work off
    assert_status 0 || return 1
    assert_eq "$(/usr/bin/jq -c '[.formatVersion, .hadRoot, has("sudo")]' "$_record")" '[4,true,false]' "the record after off" || return 1
    assert_contains "$(/bin/cat "$AGENT_VM_HOME/Boxes/work/events.jsonl")" '"event":"sudo"' "the events" || return 1
    run_avm box list
    assert_out_contains "network open  had root" || return 1
    assert_out_contains "had root through box sudo" || return 1
}
