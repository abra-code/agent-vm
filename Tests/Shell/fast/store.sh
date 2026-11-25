#!/bin/bash
#
# Tests/Shell/fast/store.sh - images and boxes as records on disk, driven through the CLI
# against stand-in images (fake_image): listing, cloning into boxes, network rules, deleting.
# No virtual machine is started.

test_images_list_and_delete() {
    fake_image dev
    fake_image broken failed
    run_avm image list --json
    assert_status 0 || return 1
    assert_json 0.name broken || return 1
    assert_json 1.name dev || return 1
    assert_json 1.state ready || return 1

    run_avm image list
    assert_out_contains "dev  ready" || return 1

    run_avm image delete broken
    assert_status 0 || return 1
    assert_missing "$AGENT_VM_HOME/Images/broken" || return 1
    run_avm image delete broken
    assert_status 1 || return 1
    assert_err_contains "no image broken" || return 1
}

test_a_box_is_a_clone_with_its_own_identity() {
    fake_image dev
    run_avm box create b1 --image dev --allow pack:github --json
    assert_status 0 || return 1
    assert_json image dev || return 1
    assert_json network.mode allowlist || return 1
    assert_json network.allow.0 pack:github || return 1
    local _box="$AGENT_VM_HOME/Boxes/b1"
    assert_eq "$(/bin/cat "$_box/Disk.img")" "disk" "cloned disk" || return 1
    assert_not_contains "$(/bin/cat "$_box/MachineIdentifier")" "id" "machine identifier" || return 1
    assert_eq "$(/usr/bin/stat -f %Lp "$_box/Password")" "600" "password mode" || return 1

    run_avm box list --json
    assert_json 0.running false || return 1

    run_avm box create b1 --image dev
    assert_status 1 || return 1
    assert_err_contains "already exists" || return 1
}

test_boxes_need_a_ready_image() {
    fake_image half provisioning
    run_avm box create b1 --image half
    assert_status 1 || return 1
    assert_err_contains "it is provisioning" || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/b1" || return 1
}

test_network_rules_are_checked_and_changed() {
    fake_image dev
    run_avm box create b1 --image dev --allow "not a host"
    assert_status 1 || return 1
    assert_err_contains "not a usable network rule" || return 1
    run_avm box create b1 --image dev --allow pack:nope
    assert_status 1 || return 1
    assert_err_contains "unknown pack" || return 1

    run_avm box create b1 --image dev
    assert_status 0 || return 1
    assert_out_contains "nothing allowed yet" || return 1

    run_avm box network b1 --allow example.com --allow "*.example.org" --allow api.example.net:8443
    assert_status 0 || return 1
    assert_out_contains "example.com, *.example.org, api.example.net:8443" || return 1
    run_avm box network b1 --disallow example.com
    assert_status 0 || return 1
    assert_not_contains "$OUT" "example.com," || return 1
    run_avm box network b1 --disallow missing.example
    assert_status 64 || return 1
    run_avm box network b1 --allow public:0
    assert_status 1 || return 1
    assert_err_contains "public or public:port" || return 1
    run_avm box network b1 --allow public --allow public:8443
    assert_status 0 || return 1
    assert_out_contains "api.example.net:8443, public, public:8443" || return 1
    run_avm box network b1 --disallow public --disallow public:8443
    assert_status 0 || return 1

    run_avm box network b1 --net off
    assert_status 0 || return 1
    assert_out_contains "off (every connection refused and logged)" || return 1
    run_avm box network b1 --net open --clear --json
    assert_status 0 || return 1
    assert_json mode open || return 1
    assert_json allow 0 || return 1
}

test_packs_are_listed() {
    run_avm box packs
    assert_status 0 || return 1
    local _pack
    for _pack in anthropic anthropic-connectors apple-updates debian github homebrew npm openai pypi swiftpm ubuntu; do
        assert_out_contains "pack:$_pack" || return 1
    done
    # For programs: name and hosts, sorted by name, the names without "pack:", and where each came from.
    run_avm box packs --json
    assert_status 0 || return 1
    assert_json 0.name anthropic || return 1
    assert_json 4.name github || return 1
    assert_json 4.hosts.0 github.com || return 1
    assert_json 4.source built-in || return 1
    assert_json 9.name swiftpm || return 1
    assert_json 10.name ubuntu || return 1
    assert_json 10.hosts.0 archive.ubuntu.com || return 1

    # A user pack replaces the built-in one of its name; a broken one is listed with why.
    /bin/mkdir -p "$AGENT_VM_HOME/Packs"
    printf '%s\n' '{"description": "Our mirror", "hosts": ["npm.example.com"]}' > "$AGENT_VM_HOME/Packs/npm.json"
    printf '%s\n' '{"hosts": ["public"]}' > "$AGENT_VM_HOME/Packs/wide.json"
    run_avm box packs --json
    assert_status 0 || return 1
    assert_json 6.name npm || return 1
    assert_json 6.source user || return 1
    assert_json 6.replacesBuiltIn true || return 1
    assert_json 6.hosts.0 npm.example.com || return 1
    assert_json 11.name wide || return 1
    local _problem="$(json_value 11.problem)"
    assert_contains "$_problem" "public is not a host name" "the broken pack's problem" || return 1
    run_avm box packs
    assert_out_contains "pack:npm  (yours, $AGENT_VM_HOME/Packs/npm.json, replaces the built-in one)" || return 1
}

test_a_stopped_box_refuses_exec_send_and_stop() {
    fake_image dev
    run_avm box create b1 --image dev
    run_avm exec --box b1 -- /usr/bin/true
    assert_status 125 || return 1
    assert_err_contains "is not running" || return 1
    run_avm box stop b1
    assert_status 1 || return 1
    assert_err_contains "is not running" || return 1
    : > "$SCRATCH/file.txt"
    run_avm box send b1 "$SCRATCH/file.txt"
    assert_status 1 || return 1
    assert_err_contains "is not running" || return 1
    run_avm box netlog b1
    assert_status 0 || return 1
    assert_out_contains "No connections logged" || return 1
    run_avm box execlog b1
    assert_status 0 || return 1
    assert_out_contains "Nothing run in box b1" || return 1
    run_avm box delete b1
    assert_status 0 || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/b1" || return 1
}

# Names keep their case and are matched with it; one that differs from another in case only is
# refused, since the Mac's disk keeps both in one folder; a rename may change the case alone.
test_names_keep_their_case() {
    fake_image dev
    run_avm box create Work --image dev
    assert_status 0 || return 1
    run_avm box create work --image dev
    assert_status 1 || return 1
    assert_err_contains "box Work already exists, and work differs from it in case only" || return 1
    run_avm box info work
    assert_status 1 || return 1
    assert_err_contains "no box work, but there is box Work" || return 1
    run_avm box rename Work WORK
    assert_status 0 || return 1
    run_avm box list
    assert_out_contains "WORK" || return 1
    assert_not_contains "$OUT" "Work " "box list" || return 1
    run_avm image rename dev Dev
    assert_status 0 || return 1
    run_avm box info WORK
    assert_status 0 || return 1
    assert_out_contains "image Dev" || return 1
}

test_names_are_checked() {
    run_avm box create "Bad!" --image dev
    assert_status 64 || return 1
    assert_err_contains "not a usable box name" || return 1
    run_avm box delete "Bad!"
    assert_status 1 || return 1
    assert_err_contains "not a usable box name" || return 1
    run_avm image delete ../etc
    assert_status 1 || return 1
}

# Images from before guest features were recorded (or with an older agent-vm-guest) say what
# they lack and how to add it; updating needs a ready image.
test_images_name_missing_guest_features() {
    fake_image dev
    fake_image broken failed
    run_avm image list
    assert_status 0 || return 1
    assert_out_contains "agent-vm-guest lacks terminal, prompt-notices, wallpaper, time-sync, user-session, terminal-pixels, flow-control; \`agent-vm image update dev --guest\` adds it" || return 1
    assert_out_contains "Full Disk Access for agent-vm-guest is not checked; \`agent-vm image setup dev\`" || return 1
    run_avm image setup broken
    assert_status 1 || return 1
    assert_err_contains "cannot set up image broken: it is failed" || return 1
    run_avm image view broken
    assert_status 1 || return 1
    assert_err_contains "cannot view image broken: it is failed" || return 1
    run_avm image view nosuch
    assert_status 1 || return 1
    assert_not_contains "$OUT" "image update broken" "stdout" || return 1
    run_avm image update-guest broken
    assert_status 1 || return 1
    assert_err_contains "cannot update the guest daemon of image broken: it is failed" || return 1
    run_avm image update-guest nosuch
    assert_status 1 || return 1
    assert_err_contains "no image nosuch" || return 1
}

# Several images: every name is checked before the first boot, so a bad name anywhere in the
# list refuses the whole run (the fake image dev would fail to boot and say so).
test_update_guest_checks_every_name_first() {
    fake_image dev
    fake_image broken failed
    run_avm image update-guest dev nosuch
    assert_status 1 || return 1
    assert_err_contains "no image nosuch" || return 1
    assert_not_contains "$OUT" "Booting" "stdout" || return 1
    run_avm image update-guest dev dev broken
    assert_status 1 || return 1
    assert_err_contains "cannot update the guest daemon of image broken: it is failed" || return 1
    assert_not_contains "$OUT" "Booting" "stdout" || return 1
    # Deprecated: it still works, and says what to use.
    assert_err_contains "image update-guest is deprecated" || return 1
    run_avm image --help
    assert_not_contains "$OUT" "update-guest" "image --help" || return 1
    run_avm image update-guest
    assert_status 64 || return 1
    assert_err_contains "Missing expected argument '<image> ...'" || return 1
}

# image update checks every name and every option before anything boots.
test_update_checks_every_name_first() {
    fake_image dev
    fake_image broken failed
    run_avm image update dev nosuch
    assert_status 1 || return 1
    assert_err_contains "no image nosuch" || return 1
    assert_not_contains "$OUT" "Booting" "stdout" || return 1
    run_avm image update dev broken --tools
    assert_status 1 || return 1
    assert_err_contains "cannot update image broken: it is failed" || return 1
    run_avm image update
    assert_status 64 || return 1
    assert_err_contains "Missing expected argument '<image> ...'" || return 1
    run_avm image update dev --macos --set channel=beta
    assert_status 64 || return 1
    assert_err_contains "--set changes a recipe's parameter for the tools update" || return 1
    run_avm image update dev --guest --set channel=beta
    assert_status 64 || return 1
    assert_err_contains "leave out --system and --guest" || return 1
    run_avm image update dev --tools --set channel
    assert_status 64 || return 1
    assert_err_contains "channel: give name=value" || return 1
    # A --set that the last image's recipes do not take, too.
    fake_image other
    run_avm image update dev other --tools --set channel=beta
    assert_status 1 || return 1
    assert_err_contains "--set channel: dev keeps no recipe with update steps" || return 1
    assert_not_contains "$OUT" "Booting" "stdout" || return 1
    assert_missing "$AGENT_VM_HOME/Images/dev/Update" || return 1
}

# --if-older-than skips an image that was checked lately, without booting it.
test_update_skips_an_image_checked_lately() {
    fake_image dev
    local _now
    _now="$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)"
    /usr/bin/sed -i '' -e "s/\"macOSBuild\" : \"26A428\"/\"macOSBuild\" : \"26A428\", \"toolsCheckedAt\" : \"$_now\"/" "$AGENT_VM_HOME/Images/dev/image.json"
    run_avm image update dev --tools --if-older-than 24
    assert_status 0 || return 1
    assert_out_contains "Image dev: its tools checked less than 24 hours ago: not checked again" || return 1
    assert_not_contains "$OUT" "Booting" "stdout" || return 1
    run_avm image update dev --tools --if-older-than 24 --json
    assert_status 0 || return 1
    assert_json name "dev" || return 1
    # The tools were checked, macOS never was: asking for both is not skipped (and this fake
    # image then fails to boot).
    run_avm image update dev --macos --tools --if-older-than 24
    assert_not_contains "$OUT" "not checked again" "stdout" || return 1
    [ "$STATUS" -ne 0 ] || { fail "a fake image booted"; return 1; }
    run_avm image update dev --tools --if-older-than nan
    assert_status 64 || return 1
    assert_err_contains "--if-older-than takes a number of hours" || return 1
    run_avm image update dev --tools --if-older-than inf
    assert_status 64 || return 1
    # A number of hours too large for an integer is still only a number.
    run_avm image update dev --tools --if-older-than 1e30
    assert_status 0 || return 1
    assert_out_contains "less than 1e+30 hours ago" || return 1
}

# A box says why it needs recreating: its image was updated (its revision moved on).
test_a_box_of_an_updated_image_needs_recreating() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    run_avm box list
    assert_not_contains "$OUT" "needs recreate" "box list" || return 1
    /usr/bin/sed -i '' -e 's/"macOSBuild" : "26A428"/"macOSBuild" : "26A434", "revision" : 1, "updatedAt" : "2026-10-01T07:00:00Z"/' "$AGENT_VM_HOME/Images/dev/image.json"
    run_avm box list
    assert_out_contains "needs recreate: image dev was updated since this box was made (macOS 26A434 now)" || return 1
    run_avm box list --json
    assert_contains "$OUT" '"reason" : "image-updated"' "box list --json" || return 1
    run_avm image list
    assert_out_contains "updated 2026-10-01" || return 1
    run_avm status
    assert_out_contains "needs recreate" || return 1
    run_avm box recreate b1
    assert_status 0 || return 1
    run_avm box list
    assert_not_contains "$OUT" "needs recreate" "box list after recreate" || return 1
}

# The lists name each folder and measure nothing; image info and box info add the space it takes,
# in text and in JSON (diskUsage). A list of every image must stay quick, and measuring is not.
test_lists_show_folders_and_info_shows_space() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    run_avm image list
    assert_status 0 || return 1
    assert_out_contains "/Images/dev" || return 1
    assert_not_contains "$OUT" "not shared" "image list" || return 1
    run_avm box list
    assert_status 0 || return 1
    assert_out_contains "/Boxes/b1" || return 1
    assert_not_contains "$OUT" "not shared" "box list" || return 1
    run_avm image list --json
    assert_status 0 || return 1
    assert_out_contains '"macOSBuild"' || return 1
    assert_not_contains "$OUT" '"diskUsage"' "image list --json" || return 1
    run_avm box list --json
    assert_status 0 || return 1
    assert_out_contains 'Boxes\/b1"' || return 1
    assert_not_contains "$OUT" '"diskUsage"' "box list --json" || return 1

    run_avm image info dev
    assert_status 0 || return 1
    assert_out_contains "/Images/dev" || return 1
    assert_out_contains "not shared with other images or boxes (what image delete frees)" || return 1
    run_avm image info dev --json
    assert_status 0 || return 1
    assert_json name dev || return 1
    assert_json passwordStorage file || return 1
    assert_out_contains '"unsharedBytes"' || return 1
    run_avm box info b1
    assert_status 0 || return 1
    assert_out_contains "not shared with its image or other boxes (what box delete frees)" || return 1
    run_avm box info b1 --json
    assert_status 0 || return 1
    assert_json box.name b1 || return 1
    assert_json passwordStorage file || return 1
    assert_json state stopped || return 1
    assert_out_contains '"diskUsage"' || return 1
    run_avm image info nosuch
    assert_status 1 || return 1
    assert_err_contains "no image nosuch" || return 1
    run_avm box info nosuch
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
}

# status: one line per image and box, and the virtual machine count; it measures nothing and,
# unlike box list, deletes nothing.
test_status_summarizes_without_measuring_or_collecting() {
    fake_image dev
    fake_image broken failed
    run_avm box create b1 --image dev
    run_avm box create d1 --image dev --disposable
    assert_status 0 || return 1
    # A stopped disposable box that box list's gc would delete (its tombstone).
    : > "$AGENT_VM_HOME/Boxes/d1/tombstone"
    run_avm status
    assert_status 0 || return 1
    assert_out_contains "Images:" || return 1
    assert_out_contains "broken" || return 1
    assert_out_contains "failed" || return 1
    assert_out_contains "Boxes:" || return 1
    assert_out_contains "disposable" || return 1
    assert_out_contains "Virtual machines running on this Mac" || return 1
    assert_not_contains "$OUT" "not shared" "status" || return 1
    assert_not_contains "$OUT" "Jobs:" "status" || return 1
    assert_exists "$AGENT_VM_HOME/Boxes/d1" || return 1
    run_avm status --json
    assert_status 0 || return 1
    assert_json images.0.name broken || return 1
    assert_json images.1.name dev || return 1
    assert_json boxes.0.box.name b1 || return 1
    assert_json boxes.0.state stopped || return 1
    assert_json runningVMs.limit 2 || return 1
    assert_not_contains "$OUT" '"diskUsage"' "status --json" || return 1
    # No job ever ran: an empty list, and no Jobs section for a person.
    assert_json jobs 0 || return 1
    assert_missing "$AGENT_VM_HOME/Jobs" || return 1
}

# status and image list name an image behind the newest macOS Apple was last asked about, from
# the answer kept in the store: no network, nothing booted.
test_status_names_a_macos_update_from_the_kept_answer() {
    fake_image dev
    fake_image broken failed
    run_avm status
    assert_status 0 || return 1
    assert_not_contains "$OUT" "Newest macOS" "status before Apple was asked" || return 1
    /bin/mkdir -p "$AGENT_VM_HOME/Cache"
    printf '{"version":"27.0.1","build":"26A434","checkedAt":"2026-10-01T08:00:00Z"}' > "$AGENT_VM_HOME/Cache/newest-macos.json"
    run_avm status
    assert_status 0 || return 1
    assert_out_contains "Full Disk Access  macOS 27.0.1 available" || return 1
    assert_out_contains "Newest macOS: 27.0.1 (26A434), asked " || return 1
    # Only the ready image is named in the command.
    assert_out_contains "agent-vm image update dev --macos" || return 1
    run_avm status --json
    assert_json newestMacOS.build 26A434 || return 1
    assert_json images.1.macOSUpdate.version 27.0.1 || return 1
    assert_not_contains "$OUT" "newestMacOSError" "status --json" || return 1
    run_avm image list
    assert_out_contains "macOS 27.0.1 (26A434) is available; \`agent-vm image update dev --macos\` installs it" || return 1
    run_avm image info dev --json
    assert_json macOSUpdate.build 26A434 || return 1
    # The image asked Apple itself later and was offered nothing: no hint.
    /usr/bin/sed -i '' -e 's/"macOSBuild" : "26A428"/"macOSBuild" : "26A428", "macOSCheckedAt" : "2026-10-01T09:00:00Z"/' "$AGENT_VM_HOME/Images/dev/image.json"
    run_avm status
    assert_not_contains "$OUT" "available" "status after the image's own check" || return 1
    assert_not_contains "$OUT" "image update" "status after the image's own check" || return 1
    assert_out_contains "Newest macOS: 27.0.1 (26A434)" || return 1
    run_avm image list --json
    assert_not_contains "$OUT" "macOSUpdate" "image list --json" || return 1
}

# image rebuild refuses what it can before anything is built.
test_rebuild_checks_before_building() {
    fake_image dev
    run_avm image rebuild nosuch
    assert_status 1 || return 1
    assert_err_contains "nosuch" || return 1
    run_avm image rebuild nosuch --ipsw nosuch.ipsw
    assert_status 1 || return 1
    assert_not_contains "$ERR" "restore image" "a missing image named before a missing restore image" || return 1
    run_avm image rebuild dev
    assert_status 1 || return 1
    assert_err_contains "dev was installed from a restore image: give --ipsw" || return 1
    run_avm image rebuild dev --ipsw a.ipsw --from other
    assert_status 64 || return 1
    assert_err_contains "give either --ipsw (install macOS) or --from" || return 1
    run_avm image rebuild dev --from dev
    assert_status 1 || return 1
    assert_err_contains "cannot be rebuilt from itself" || return 1
    fake_image other
    run_avm image rebuild dev --from other
    assert_status 1 || return 1
    assert_err_contains "dev keeps no recipe that other lacks" || return 1
    run_avm image rebuild dev --from other --set size
    assert_status 64 || return 1
    assert_missing "$AGENT_VM_HOME/Images/dev.rebuild" || return 1
    # A job may run it.
    run_avm job start -- image rebuild
    assert_status 64 || return 1
    assert_err_contains "the job's command" || return 1
}

test_box_execlog_needs_a_box() {
    run_avm box execlog nosuch
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
}

test_box_view_needs_a_running_box() {
    fake_image dev
    run_avm box create b1 --image dev
    run_avm box view b1
    assert_status 1 || return 1
    assert_err_contains "box b1 is not running" || return 1
    run_avm box view nosuch
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
}

# box status never starts anything: a stopped box reports "stopped" with its record, in the
# same shape as a box list entry.
test_box_status_of_a_stopped_box() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    run_avm box status b1 --json
    assert_status 0 || return 1
    assert_json state stopped || return 1
    assert_json running false || return 1
    assert_json box.name b1 || return 1
    assert_json box.image dev || return 1
    assert_not_contains "$OUT" '"diskUsage"' "box status --json" || return 1
    assert_not_contains "$OUT" '"pid"' "stdout" || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/b1/supervisor.log" || return 1
    run_avm box status b1
    assert_status 0 || return 1
    assert_out_contains "b1  stopped" || return 1
    run_avm box list --json
    assert_json 0.state stopped || return 1
    run_avm box status nosuch
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
}

# image list --json carries what each ready image lacks, as the text output names it.
test_image_list_names_what_an_image_needs() {
    fake_image dev
    fake_image broken failed
    run_avm image list --json
    assert_status 0 || return 1
    assert_json 0.name broken || return 1
    assert_json 0.needs 0 || return 1
    assert_json 1.needs 2 || return 1
    assert_json 1.needs.0.kind guest-update || return 1
    assert_json 1.needs.0.missing.0 terminal || return 1
    assert_json 1.needs.1.kind full-disk-access || return 1
    assert_json 1.needs.1.reason not-checked || return 1
    run_avm image list
    assert_out_contains "agent-vm-guest lacks terminal" || return 1
    assert_out_contains "Full Disk Access for agent-vm-guest is not checked" || return 1
}

# A disposable box that stopped (its tombstone) is never started again; gc deletes it, and so do
# box list, box start and doctor on their way.
test_disposable_boxes_are_collected() {
    fake_image dev
    run_avm box create d1 --image dev --disposable --json
    assert_status 0 || return 1
    assert_json disposable true || return 1
    run_avm box status d1 --json
    assert_json disposable true || return 1
    printf 'stopped\n' > "$AGENT_VM_HOME/Boxes/d1/tombstone"
    run_avm box start d1
    assert_status 1 || return 1
    assert_err_contains "box d1 is disposable and has stopped" || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/d1" || return 1

    run_avm box create d2 --image dev --disposable
    run_avm box create kept --image dev
    run_avm box gc --json
    assert_status 0 || return 1
    assert_json deleted 0 || return 1
    printf 'stopped\n' > "$AGENT_VM_HOME/Boxes/d2/tombstone"
    run_avm box list --json
    assert_status 0 || return 1
    assert_err_contains "deleted disposable box d2" || return 1
    assert_json 0.box.name kept || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/d2" || return 1
    run_avm box gc
    assert_out_contains "No disposable boxes to delete." || return 1
}

test_an_owner_must_be_a_running_process() {
    fake_image dev
    run_avm box create b1 --image dev
    run_avm box start b1 --owner-pid 1
    assert_status 64 || return 1
    assert_err_contains "--owner-pid 1: no such process of yours" || return 1
    run_avm box start b1 --owner-pid 999999
    assert_status 64 || return 1
}

test_sync_clock_needs_a_running_box() {
    fake_image dev
    run_avm box create b1 --image dev
    run_avm box sync-clock b1
    assert_status 1 || return 1
    assert_err_contains "box b1 is not running" || return 1
}

# box recreate: a fresh clone with the box's settings; refusals leave the box as it was.
test_recreate_keeps_the_settings() {
    fake_image dev
    fake_image other
    fake_image half provisioning
    run_avm box create b1 --image dev --cpus 2 --memory-gb 3 --allow '*.example.com' --json
    assert_status 0 || return 1
    local _mac
    _mac="$(json_value macAddress)"
    local _box="$AGENT_VM_HOME/Boxes/b1"
    printf 'written in the box' > "$_box/Disk.img"

    run_avm box recreate b1 --image half
    assert_status 1 || return 1
    assert_eq "$(/bin/cat "$_box/Disk.img")" "written in the box" "the disk after a refused recreate" || return 1
    run_avm box recreate b1 --image nosuch
    assert_status 1 || return 1
    assert_err_contains "no image nosuch" || return 1

    run_avm box recreate b1 --json
    assert_status 0 || return 1
    assert_json image dev || return 1
    assert_json cpuCount 2 || return 1
    assert_json memoryBytes 3221225472 || return 1
    assert_json network.allow.0 '*.example.com' || return 1
    [ "$(json_value macAddress)" != "$_mac" ] || { fail "the recreated box kept its MAC address"; return 1; }
    assert_eq "$(/bin/cat "$_box/Disk.img")" "disk" "the disk after recreate" || return 1

    run_avm box recreate b1 --image other
    assert_status 0 || return 1
    assert_out_contains "Recreated box b1 from image other" || return 1
    run_avm box recreate nosuch
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
}

# box set changes a stopped box's CPUs and memory and nothing else; without an option it shows them.
test_set_changes_a_stopped_boxs_size() {
    fake_image dev
    run_avm box create b1 --image dev --cpus 2 --memory-gb 3 --json
    assert_status 0 || return 1
    local _mac
    _mac="$(json_value macAddress)"
    local _box="$AGENT_VM_HOME/Boxes/b1"
    printf 'written in the box' > "$_box/Disk.img"

    run_avm box set b1
    assert_status 0 || return 1
    assert_out_contains "Box b1: 2 CPUs, 3 GB of memory" || return 1
    run_avm box set b1 --memory-gb 5
    assert_status 0 || return 1
    assert_out_contains "Box b1: 2 CPUs, 5 GB of memory" || return 1
    run_avm box set b1 --cpus 1 --json
    assert_status 0 || return 1
    assert_json cpuCount 1 || return 1
    assert_json memoryBytes 5368709120 || return 1
    assert_json macAddress "$_mac" || return 1
    assert_eq "$(/bin/cat "$_box/Disk.img")" "written in the box" "the disk after box set" || return 1
    run_avm box list
    assert_out_contains "1 CPUs  5 GB" || return 1

    run_avm box set b1 --memory-gb 0
    assert_status 64 || return 1
    run_avm box set b1 --memory-gb 4096
    assert_status 1 || return 1
    assert_err_contains "more than this Mac allows a box" || return 1
    run_avm box set nosuch --cpus 2
    assert_status 1 || return 1
    assert_err_contains "no box nosuch" || return 1
    run_avm box set b1 --json
    assert_json memoryBytes 5368709120 || return 1
}

# edit_json <file> <jq filter>: rewrites a JSON file through jq.
edit_json() {
    /usr/bin/jq "$2" "$1" > "$1.new"
    local _status=$?
    [ "$_status" -eq 0 ] || { fail "jq $2 on $1 failed"; return 1; }
    /bin/mv "$1.new" "$1"
    _status=$?
    [ "$_status" -eq 0 ] || { fail "cannot replace $1"; return 1; }
}

test_a_box_needs_recreating_after_its_images_guest_changed() {
    fake_image dev
    local _record="$AGENT_VM_HOME/Images/dev/image.json"
    edit_json "$_record" '.guestVersion = "0.4.2" | .guestDigest = "aaaa"' || return 1
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    run_avm box list --json
    assert_json 0.box.guestDigest aaaa || return 1
    assert_json 0.needs 0 || return 1

    # What image update-guest records.
    edit_json "$_record" '.guestVersion = "0.4.3" | .guestDigest = "bbbb"' || return 1
    run_avm box list --json
    assert_json 0.needs.0.kind recreate || return 1
    assert_json 0.needs.0.guestVersion 0.4.3 || return 1
    run_avm box list
    assert_out_contains "needs recreate: image dev has a different agent-vm-guest (0.4.3) from the one this box was made with" || return 1
    run_avm box status b1 --json
    assert_json needs.0.kind recreate || return 1
    run_avm status --json
    assert_json boxes.0.needs.0.kind recreate || return 1
    run_avm status
    assert_out_contains "image dev  needs recreate" || return 1

    # A box made before 0.4.3 recorded no daemon: it still reads, and never needs recreating.
    local _box="$AGENT_VM_HOME/Boxes/b1/box.json"
    edit_json "$_box" 'del(.guestVersion, .guestDigest)' || return 1
    run_avm box list --json
    assert_status 0 || return 1
    assert_not_contains "$ERR" "warning" || return 1
    assert_json 0.box.name b1 || return 1
    assert_json 0.needs 0 || return 1

    run_avm box recreate b1
    assert_status 0 || return 1
    run_avm box list --json
    assert_json 0.box.guestDigest bbbb || return 1
    assert_json 0.needs 0 || return 1
}

test_a_record_cannot_act_on_the_terminal() {
    fake_image dev
    # What a guest could have answered to an earlier agent-vm, which recorded it as it came.
    local _record="$AGENT_VM_HOME/Images/dev/image.json"
    local _changed
    _changed="$(/usr/bin/jq '.macOSBuild = "26A428\u001b[2J\rspoofed" | .guestVersion = "0.1\u001b]0;title\u0007"' "$_record")"
    [ -n "$_changed" ] || { fail "jq could not change $_record"; return 1; }
    printf '%s\n' "$_changed" > "$_record"

    run_avm image list
    assert_status 0 || return 1
    assert_printable "$OUT" "image list" || return 1
    assert_out_contains "26A428?[2J?spoofed" || return 1
    run_avm status
    assert_status 0 || return 1
    assert_printable "$OUT" "status" || return 1
    run_avm image info dev
    assert_printable "$OUT$ERR" "image info" || return 1

    # The same in a box's record, in the features an image names, and in why an image failed.
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    edit_json "$AGENT_VM_HOME/Boxes/b1/box.json" '.guestVersion = "0.2\u001b[2J\rspoofed"' || return 1
    edit_json "$_record" '.guestFeatures = ["tty\u001b]52;c;eA==\u0007", "x\nBox b9  running"] | .guestVersion = "0.3"' || return 1
    local _command
    for _command in "box list" "box status b1" "box info b1" "status" "image list" "image info dev"; do
        run_avm $_command
        assert_printable "$OUT$ERR" "$_command" || return 1
        assert_not_contains "$OUT" "$(printf '\nBox b9  running')" "$_command" || return 1
    done
    edit_json "$_record" '.state = "failed" | .failure = "step 2\u001b[1A\u001b[2K\rready\nimage evil  ready"' || return 1
    for _command in "image list" "image info dev" "status"; do
        run_avm $_command
        assert_printable "$OUT$ERR" "$_command" || return 1
    done
}

# A pack file comes from elsewhere: what it says is printed as text, on its own line.
test_a_pack_cannot_act_on_the_terminal() {
    /bin/mkdir -p "$AGENT_VM_HOME/Packs"
    printf '%s\n' '{"description": "mirror\u001b]0;title\u0007\u001b[2J\r\npack:github  (built-in)\n    evil.example.com", "hosts": ["npm.example.com"]}' > "$AGENT_VM_HOME/Packs/mine.json"
    printf '%s\n' '{"hosts": ["bad\u001b[2Jhost\nx"]}' > "$AGENT_VM_HOME/Packs/broken.json"
    run_avm box packs
    assert_status 0 || return 1
    assert_printable "$OUT" "box packs" || return 1
    assert_out_contains "pack:mine" || return 1
    local _count
    _count="$(printf '%s\n' "$OUT" | /usr/bin/grep -c '^pack:github')"
    assert_eq "$_count" "1" "lines that start a github pack" || return 1
    _count="$(printf '%s\n' "$OUT" | /usr/bin/grep -c '^    evil.example.com')"
    assert_eq "$_count" "0" "host lines forged by a description" || return 1
    # A box that names the pack: what create says about it is printable too.
    fake_image dev
    run_avm box create b1 --image dev --allow pack:broken
    assert_printable "$OUT$ERR" "box create with a broken pack" || return 1
    run_avm box packs --json
    assert_status 0 || return 1
    assert_printable "$OUT" "box packs --json" || return 1
}

# The log's two files are one list, and an open connection shows the bytes last noted.
test_netlog_reads_allowed_and_refused_files() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    local _box="$AGENT_VM_HOME/Boxes/b1"
    printf '%s\n' \
        '{"time":"2026-10-01T10:00:01Z","timeMilliseconds":500,"method":"CONNECT","host":"refused.example","port":443,"decision":"denied","reason":"not in the allowlist"}' \
        > "$_box/network.jsonl"
    printf '%s\n' \
        '{"time":"2026-10-01T10:00:01Z","timeMilliseconds":100,"method":"CONNECT","host":"ended.example","port":443,"decision":"allowed","rule":"public","id":"a","open":true}' \
        '{"time":"2026-10-01T10:00:02Z","timeMilliseconds":0,"method":"CONNECT","host":"running.example","port":443,"decision":"allowed","rule":"public","id":"b","open":true}' \
        '{"time":"2026-10-01T10:00:02Z","timeMilliseconds":0,"method":"CONNECT","host":"running.example","port":443,"decision":"allowed","rule":"public","id":"b","open":true,"partial":true,"bytesUp":700,"bytesDown":90}' \
        '{"time":"2026-10-01T10:00:01Z","timeMilliseconds":100,"method":"CONNECT","host":"ended.example","port":443,"decision":"allowed","rule":"public","id":"a","bytesUp":5,"bytesDown":6}' \
        > "$_box/network-allowed.jsonl"

    run_avm box netlog b1 --json
    assert_status 0 || return 1
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r '[.[].host] | join(" ")')" "ended.example refused.example running.example" "the order" || return 1
    # The box is stopped: the connection last seen open ended unlogged, and keeps its bytes.
    run_avm box netlog b1
    assert_status 0 || return 1
    assert_out_contains "ended.example:443  [public]  5 up, 6 down" || return 1
    assert_out_contains "running.example:443  [public]  end not logged (the box stopped); 700 up, 90 down before that" || return 1
    run_avm box netlog b1 --denied
    assert_status 0 || return 1
    assert_out_contains "refused.example" || return 1
    assert_not_contains "$OUT" "ended.example" "netlog --denied" || return 1
}

test_json_output_keeps_what_was_logged() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    # A host name with characters the text form replaces (a C1 control, a line separator).
    printf '%s\n' '{"time":"2026-10-01T10:00:00Z","method":"CONNECT","host":"a\u0085b c.example","port":443,"decision":"denied","reason":"no rule"}' \
        > "$AGENT_VM_HOME/Boxes/b1/network.jsonl"

    run_avm box netlog b1
    assert_status 0 || return 1
    assert_out_contains "a?b?c.example" || return 1

    # Both JSON forms give the name as it was logged.
    run_avm box netlog b1 --json
    assert_status 0 || return 1
    local _listed
    _listed="$(printf '%s' "$OUT" | /usr/bin/jq -c '.[0].host')"
    run_avm box netlog b1 --follow --json
    assert_status 0 || return 1
    local _followed
    _followed="$(printf '%s' "$OUT" | /usr/bin/jq -c '.host')"
    assert_eq "$_followed" "$_listed" "the host in netlog --follow --json" || return 1
    assert_not_contains "$_followed" "?" "the host in netlog --follow --json" || return 1
}

# ---- Linux records: listed with their system, and not asked what a Linux guest has not --------

test_linux_images_are_listed_with_their_system() {
    fake_linux_image deb
    run_avm image list
    assert_status 0 || return 1
    assert_out_contains "deb  ready         Debian GNU/Linux 13 (trixie)  4 CPUs  4 GB" || return 1
    assert_not_contains "$OUT" "macOS" "image list" || return 1
    # Nothing is missing: a Linux guest daemon has three features, and no Full Disk Access.
    assert_not_contains "$OUT" "needs" "image list" || return 1
    run_avm image list --json
    assert_status 0 || return 1
    assert_json 0.guest linux || return 1
    assert_json 0.system "Debian GNU/Linux 13 (trixie)" || return 1
    assert_json 0.linux.distribution debian || return 1
    assert_json 0.needs 0 || return 1
    assert_not_contains "$OUT" "macOSVersion" "image list --json" || return 1
    assert_not_contains "$OUT" "macOSBuild" "image list --json" || return 1
    assert_not_contains "$OUT" "passwordStorage" "image list --json" || return 1
    run_avm image info deb --json
    assert_status 0 || return 1
    assert_json guest linux || return 1
    run_avm status
    assert_status 0 || return 1
    assert_out_contains "Debian GNU/Linux 13 (trixie)" || return 1
    run_avm status --json
    assert_json images.0.guest linux || return 1
}

test_macos_images_keep_their_keys() {
    fake_image dev
    run_avm image list
    assert_out_contains "dev  ready         macOS 27.0 (26A428)  4 CPUs  8 GB" || return 1
    run_avm image list --json
    assert_status 0 || return 1
    assert_json 0.guest macos || return 1
    assert_json 0.system "macOS 27.0 (26A428)" || return 1
    assert_json 0.macOSVersion 27.0 || return 1
    assert_json 0.macOSBuild 26A428 || return 1
    assert_json 0.passwordStorage file || return 1
    # The record itself is not rewritten with keys an older agent-vm does not know.
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    assert_not_contains "$(/bin/cat "$AGENT_VM_HOME/Boxes/b1/box.json")" '"guest"' "the box's record" || return 1
    assert_contains "$(/bin/cat "$AGENT_VM_HOME/Boxes/b1/box.json")" '"formatVersion" : 1' "the box's record" || return 1
    run_avm box list
    assert_out_contains "image dev (macOS 26A428)" || return 1
    run_avm box list --json
    assert_json 0.guest macos || return 1
    assert_json 0.system "macOS 27.0 (26A428)" || return 1
    assert_json 0.passwordStorage file || return 1
}

test_linux_boxes_are_listed_with_their_system() {
    fake_linux_image deb
    fake_linux_box work deb
    run_avm box list
    assert_status 0 || return 1
    assert_out_contains "work  stopped   image deb (Debian 13)  4 CPUs  4 GB" || return 1
    run_avm box list --json
    assert_status 0 || return 1
    assert_json 0.guest linux || return 1
    assert_json 0.system "Debian GNU/Linux 13 (trixie)" || return 1
    assert_not_contains "$OUT" "passwordStorage" "box list --json" || return 1
    # An image that moved on is named by its system, as a macOS one is by its build.
    /usr/bin/sed -i '' -e 's/"version" : "13"/"version" : "14"/' -e 's/"guestProtocol" : 1/"guestProtocol" : 1, "revision" : 1/' "$AGENT_VM_HOME/Images/deb/image.json"
    run_avm box list
    assert_out_contains "needs recreate: image deb was updated since this box was made (Debian 14 now)" || return 1
}

test_commands_without_a_linux_meaning_refuse() {
    fake_linux_image deb
    fake_linux_box work deb
    run_avm image setup deb
    assert_status 1 || return 1
    assert_err_contains "image deb runs Linux: there is no Full Disk Access to grant" || return 1
    run_avm image view deb
    assert_status 1 || return 1
    assert_err_contains "image deb runs Linux without a desktop, so it has no screen to show (an image built with a desktop recipe, such as linux-xfce, has one)" || return 1
    run_avm box view work
    assert_status 1 || return 1
    assert_err_contains "box work runs Linux without a desktop, so it has no screen to show (an image built with a desktop recipe, such as linux-xfce, has one); open a shell with" || return 1
}

# A Linux box whose image installed a desktop (linux-xfce) has a screen: box view asks only
# that it runs. (image view boots the image, so the extended linux-xfce test covers it.)
test_a_linux_box_with_a_desktop_has_a_screen() {
    fake_linux_image desk
    fake_linux_box work desk
    /usr/bin/sed -i '' -e 's/"guest" : "linux",/"guest" : "linux", "screen" : true,/' "$AGENT_VM_HOME/Images/desk/image.json" "$AGENT_VM_HOME/Boxes/work/box.json"
    run_avm box view work
    assert_status 1 || return 1
    assert_err_contains "box work is not running" || return 1
    assert_not_contains "$ERR" "no screen" "box view's refusal" || return 1
    run_avm image setup desk
    assert_status 1 || return 1
    assert_err_contains "image desk runs Linux: there is no Full Disk Access to grant" || return 1
    run_avm box list --json
    assert_json 0.box.screen true || return 1
}

# box send serves a Linux box: one that is stopped says so, as a macOS box does, and a path
# that is not there is refused before anything is sent.
test_box_send_to_a_stopped_linux_box_says_start_it() {
    fake_linux_image deb
    fake_linux_box work deb
    printf 'x' > "$SCRATCH/f"
    run_avm box send work "$SCRATCH/f"
    assert_status 1 || return 1
    assert_err_contains "box work is not running" || return 1
    assert_not_contains "$ERR" "not there for Linux" "the message" || return 1
    run_avm box send work "$SCRATCH/f" --json
    assert_status 1 || return 1
    assert_err_contains "is not running" || return 1
}

# A box made from a Linux image has a Linux machine's files and none of a Mac's, and says which
# system it holds; made again, it is still one.
test_a_linux_box_has_its_own_files() {
    fake_linux_image deb
    run_avm box create b1 --image deb --json
    assert_status 0 || return 1
    assert_json guest linux || return 1
    run_avm box list
    assert_out_contains "b1  stopped   image deb (Debian 13)  4 CPUs  4 GB" || return 1
    local _box="$AGENT_VM_HOME/Boxes/b1"
    assert_eq "$(/bin/cat "$_box/Disk.img")" "disk" "the box's disk" || return 1
    assert_eq "$(/bin/cat "$_box/EFIVariableStore")" "vars" "the box's firmware variables" || return 1
    [ -s "$_box/MachineIdentifier" ] || { fail "the box has no machine identifier"; return 1; }
    # An identifier of its own, not the image's.
    [ "$(/bin/cat "$_box/MachineIdentifier")" != "id" ] || { fail "the box has the image's machine identifier"; return 1; }
    assert_missing "$_box/AuxiliaryStorage" || return 1
    assert_missing "$_box/HardwareModel" || return 1
    assert_missing "$_box/Password" || return 1
    assert_eq "$(/usr/bin/jq -r '.formatVersion' "$_box/box.json")" "3" "the box record's format" || return 1
    assert_eq "$(/usr/bin/jq -r '.linux.version' "$_box/box.json")" "13" "the box record's system" || return 1
    local _address
    _address="$(/usr/bin/jq -r '.macAddress' "$_box/box.json")"
    run_avm box recreate b1 --json
    assert_status 0 || return 1
    assert_json guest linux || return 1
    assert_eq "$(/bin/cat "$_box/EFIVariableStore")" "vars" "the firmware variables after recreate" || return 1
    [ "$(/usr/bin/jq -r '.macAddress' "$_box/box.json")" != "$_address" ] || { fail "the recreated box kept its network card address"; return 1; }
    run_avm box delete b1
    assert_status 0 || return 1
    assert_missing "$_box" || return 1
}

# The system's part of an update is --system for both guests; --macos names macOS, and says so
# about a Linux image before anything boots. Nothing is created or changed by the refusals.
test_update_macos_on_a_linux_image_says_system() {
    fake_linux_image deb
    # Passwords in files are a macOS record's: a Linux one has none to move, and none is asked for.
    run_avm doctor --json
    assert_json checks.6.status ok || return 1
    fake_image dev
    local _record
    _record="$(/bin/cat "$AGENT_VM_HOME/Images/deb/image.json")"
    printf '%s\n' '{ "version": 1, "description": "t", "steps": [ { "name": "n", "run": "true" } ] }' > "$SCRATCH/recipe.json"
    run_avm image create deb2 --from deb --recipe "$SCRATCH/recipe.json"
    assert_status 1 || return 1
    # A recipe that does not say it is for Linux is not taken into a Linux image.
    assert_err_contains "recipe.json: it is for macOS images, and image deb runs Linux" || return 1
    assert_missing "$AGENT_VM_HOME/Images/deb2" || return 1
    run_avm image update deb --macos
    assert_status 1 || return 1
    assert_err_contains "--macos is for macOS images; image deb runs Linux: use --system" || return 1
    run_avm image update deb --macos --tools --json
    assert_status 1 || return 1
    assert_err_contains "--macos is for macOS images; image deb runs Linux: use --system" || return 1
    # Every name is looked at before the first image boots, the macOS one before it included.
    run_avm image update dev deb --macos
    assert_status 1 || return 1
    assert_err_contains "--macos is for macOS images; image deb runs Linux: use --system" || return 1
    run_avm image update nosuch --macos
    assert_status 1 || return 1
    assert_err_contains "nosuch" || return 1
    assert_not_contains "$ERR" "use --system" "an image that is not there" || return 1
    # The deprecated command boots the image itself, which a Linux image is not put through;
    # refused before the macOS image named with it is touched.
    run_avm image update-guest dev deb
    assert_status 1 || return 1
    assert_err_contains "image update-guest is not there for Linux images; use \`agent-vm image update deb --guest\`, which works on a copy of the image" || return 1
    run_avm image update deb --system --set channel=beta
    assert_status 64 || return 1
    assert_err_contains "leave out --system and --guest" || return 1
    assert_missing "$AGENT_VM_HOME/Images/deb/Update" || return 1
    assert_missing "$AGENT_VM_HOME/Images/dev/Update" || return 1
    assert_eq "$(/bin/cat "$AGENT_VM_HOME/Images/deb/image.json")" "$_record" "the image's record" || return 1
}

# A Linux image is built again from its release's cloud image (--linux) or from a Linux image
# (--from), a macOS one from a restore image or a macOS image; each says what it wants.
test_rebuild_linux_names_its_sources() {
    fake_linux_image deb
    fake_image dev
    local _record
    _record="$(/bin/cat "$AGENT_VM_HOME/Images/deb/image.json")"
    run_avm image rebuild deb
    assert_status 1 || return 1
    assert_err_contains "deb was made from a cloud image: give --linux (a release to start from again) or --from (a ready image)" || return 1
    run_avm image rebuild deb --ipsw /nowhere.ipsw
    assert_status 1 || return 1
    assert_err_contains "--ipsw installs macOS, and image deb runs Linux: give --linux (a release to start from again) or --from (a ready image)" || return 1
    run_avm image rebuild dev --linux debian-13
    assert_status 1 || return 1
    assert_err_contains "--linux builds a Linux image, and image dev runs macOS: give --ipsw (a restore image to install) or --from (a ready image)" || return 1
    run_avm image rebuild deb --from dev
    assert_status 1 || return 1
    assert_err_contains "image dev runs macOS and deb runs Linux: an image is rebuilt from an image of its own system" || return 1
    run_avm image rebuild deb --linux nope
    assert_status 1 || return 1
    assert_err_contains "--linux nope: this agent-vm knows debian-13" || return 1
    run_avm image rebuild deb --linux debian-13 --from dev
    assert_status 64 || return 1
    assert_err_contains "give one of --ipsw (install macOS), --linux (a Linux cloud image) or --from (start from a ready image)" || return 1
    run_avm image rebuild deb --cloud-image /nowhere.tar.xz
    assert_status 64 || return 1
    assert_err_contains "--cloud-image is a Linux cloud image: give --linux <release> with it" || return 1
    assert_missing "$AGENT_VM_HOME/Images/deb.rebuild" || return 1
    assert_missing "$AGENT_VM_HOME/Cache" || return 1
    assert_eq "$(/bin/cat "$AGENT_VM_HOME/Images/deb/image.json")" "$_record" "the image's record" || return 1
}

# A Linux box whose files are not a machine's does not start, says which file, and leaves no
# supervisor behind; the count of virtual machines names Linux boxes apart (none runs here).
test_a_broken_linux_box_does_not_start() {
    fake_linux_image deb
    fake_linux_box work deb
    run_avm box start work
    assert_status 1 || return 1
    # Why, from the supervisor's own "Error:" line, so nobody has to open the log to find out.
    assert_err_contains "the supervisor exited (status 1): image record $AGENT_VM_HOME/Boxes/work/MachineIdentifier is unusable: not a machine identifier" || return 1
    assert_err_contains "; see $AGENT_VM_HOME/Boxes/work/supervisor.log" || return 1
    assert_contains "$(/bin/cat "$AGENT_VM_HOME/Boxes/work/supervisor.log")" "Boxes/work/MachineIdentifier is unusable: not a machine identifier" "the supervisor's log" || return 1
    run_avm box status work --json
    assert_json state stopped || return 1
    run_avm status --json
    assert_status 0 || return 1
    assert_json runningVMs.linuxBoxes 0 || return 1
    assert_json runningVMs.linuxImages 0 || return 1
    assert_json runningVMs.limit 2 || return 1
}

# A record written by an agent-vm that knows more is not guessed at.
test_a_record_of_a_newer_format_is_refused() {
    fake_linux_image deb
    /usr/bin/sed -i '' -e 's/"formatVersion" : 3/"formatVersion" : 4/' "$AGENT_VM_HOME/Images/deb/image.json"
    run_avm image info deb
    assert_status 1 || return 1
    assert_err_contains "written by a newer agent-vm (format 4)" || return 1
}

# A deleted box's logs are kept: moved to Logs/ in the store, listed and removed by store logs.
test_a_deleted_boxs_logs_are_kept() {
    fake_image dev
    run_avm store logs
    assert_status 0 || return 1
    assert_out_contains "No logs of deleted boxes are kept (they would be in $AGENT_VM_HOME/Logs)." || return 1
    assert_missing "$AGENT_VM_HOME/Logs" || return 1
    # A box that logged nothing leaves nothing.
    run_avm box create quiet --image dev
    run_avm box delete quiet
    assert_status 0 || return 1
    assert_eq "$OUT" "Deleted box quiet" "the whole answer" || return 1
    assert_missing "$AGENT_VM_HOME/Logs" || return 1

    run_avm box create b1 --image dev
    printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/b1/exec.jsonl"
    printf 'supervisor started\n' > "$AGENT_VM_HOME/Boxes/b1/supervisor.log"
    run_avm box delete b1 --json
    assert_status 0 || return 1
    assert_json deleted b1 || return 1
    local _kept
    _kept="$(json_value keptLogs)"
    assert_contains "$_kept" "$AGENT_VM_HOME/Logs/b1-" "where the logs went" || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/b1" || return 1
    assert_eq "$(/usr/bin/gunzip -c "$_kept/exec.jsonl.gz")" '{"event":"start"}' "the kept log, expanded" || return 1
    assert_exists "$_kept/supervisor.log.gz" || return 1
    assert_exists "$_kept/kept.json" || return 1
    local _id
    _id="$(/usr/bin/basename "$_kept")"

    # Recreate keeps the old box's logs and says where; the new box starts with none.
    run_avm box create b2 --image dev
    printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/b2/exec.jsonl"
    run_avm box recreate b2
    assert_status 0 || return 1
    assert_out_contains "its logs are kept for 30 days: $AGENT_VM_HOME/Logs/b2-" || return 1
    assert_missing "$AGENT_VM_HOME/Boxes/b2/exec.jsonl" || return 1

    run_avm store logs --json
    assert_status 0 || return 1
    assert_json directory "$AGENT_VM_HOME/Logs" || return 1
    assert_json holdDays 30 || return 1
    assert_json logs.1.logs.id "$_id" || return 1
    assert_json logs.1.logs.box b1 || return 1
    assert_json logs.1.logs.image dev || return 1
    assert_json logs.1.path "$_kept" || return 1
    assert_json logs.1.files.0 supervisor.log.gz || return 1
    assert_json logs.1.files.1 exec.jsonl.gz || return 1
    assert_json logs.0.logs.box b2 || return 1
    run_avm store logs
    assert_status 0 || return 1
    assert_out_contains "$_id  box b1, image dev  deleted " || return 1
    assert_out_contains "    $_kept" || return 1
    assert_out_contains "    supervisor.log.gz, exec.jsonl.gz" || return 1
    assert_out_contains "remove one with: agent-vm store logs --remove <name>" || return 1

    # Nothing is removed when one of the names is not there.
    run_avm store logs --remove "$_id" --remove ../Boxes
    assert_status 1 || return 1
    assert_err_contains "no kept logs ../Boxes" || return 1
    assert_exists "$_kept" || return 1
    # Kept logs are young: gc leaves them, by age too.
    run_avm box gc --json
    assert_status 0 || return 1
    assert_json removedLogs 0 || return 1
    assert_exists "$_kept" || return 1
    run_avm store logs --remove-older-than 1
    assert_status 0 || return 1
    assert_out_contains "No kept logs that old." || return 1
    run_avm store logs --remove "$_id"
    assert_status 0 || return 1
    assert_out_contains "Removed the kept logs $_id" || return 1
    assert_missing "$_kept" || return 1
    run_avm store logs --remove-older-than 0 --json
    assert_status 0 || return 1
    assert_contains "$(json_value removed.0)" "b2-" "the rest goes with 0 days" || return 1
    run_avm store logs --remove-older-than -1
    assert_status 64 || return 1
    run_avm store logs
    assert_out_contains "No logs of deleted boxes are kept" || return 1

    # Old ones go with box gc, which says so, and with the quiet one box list runs. A folder
    # without its record is as old as its last change.
    local _box
    for _box in b3 b4; do
        run_avm box create "$_box" --image dev
        printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/$_box/exec.jsonl"
        run_avm box delete "$_box" --json
        _kept="$(json_value keptLogs)"
        assert_exists "$_kept/kept.json" || return 1
        /bin/rm "$_kept/kept.json"
        /usr/bin/touch -t 202601010000 "$_kept"
        if [ "$_box" = b3 ]; then
            run_avm box gc --json
            assert_status 0 || return 1
            assert_json removedLogs.0 "$(/usr/bin/basename "$_kept")" || return 1
        else
            run_avm box list
            assert_status 0 || return 1
        fi
        assert_missing "$_kept" || return 1
    done
}

# A kept folder whose record is gone is not listed, and --remove takes it by its name all the same.
test_kept_logs_without_a_record_are_removed_by_name() {
    fake_image dev
    run_avm box create b1 --image dev
    printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/b1/exec.jsonl"
    run_avm box delete b1 --json
    local _kept
    _kept="$(json_value keptLogs)"
    assert_exists "$_kept/kept.json" || return 1
    /bin/rm "$_kept/kept.json"
    run_avm store logs --json
    assert_json logs 0 || return 1
    run_avm store logs --remove "$(/usr/bin/basename "$_kept")"
    assert_status 0 || return 1
    assert_missing "$_kept" || return 1
}

# box netlog and box execlog by time and host, the summary by host, and the same from a deleted
# box's kept logs.
test_logs_are_asked_by_time_and_host() {
    fake_image dev
    run_avm box create b1 --image dev
    assert_status 0 || return 1
    local _box="$AGENT_VM_HOME/Boxes/b1"
    printf '%s\n' \
        '{"time":"2026-10-01T10:00:01Z","timeMilliseconds":500,"method":"CONNECT","host":"refused.example","port":443,"decision":"denied","reason":"not in the allowlist"}' \
        '{"time":"2026-10-01T12:00:00Z","timeMilliseconds":0,"method":"CONNECT","host":"refused.example","port":443,"decision":"denied","reason":"not in the allowlist"}' \
        > "$_box/network.jsonl"
    printf '%s\n' \
        '{"time":"2026-10-01T10:00:02Z","timeMilliseconds":0,"method":"CONNECT","host":"api.big.example","port":443,"decision":"allowed","rule":"*.big.example","id":"a","bytesUp":5000000,"bytesDown":600}' \
        '{"time":"2026-10-01T11:00:00Z","timeMilliseconds":0,"method":"CONNECT","host":"api.big.example","port":443,"decision":"allowed","rule":"*.big.example","id":"b","bytesUp":1000,"bytesDown":400}' \
        '{"time":"2026-10-01T11:30:00Z","timeMilliseconds":0,"method":"CONNECT","host":"small.example","port":8443,"decision":"allowed","rule":"public","id":"c","bytesUp":20,"bytesDown":30}' \
        > "$_box/network-allowed.jsonl"
    printf '%s\n' \
        '{"id":"p1","event":"start","time":"2026-10-01T10:00:00Z","argv":["/bin/echo","one"],"user":"agent"}' \
        '{"id":"p1","event":"end","time":"2026-10-01T10:00:01Z","status":0,"seconds":1}' \
        '{"id":"p2","event":"start","time":"2026-10-01T11:00:00Z","argv":["/bin/echo","two"],"user":"agent"}' \
        > "$_box/exec.jsonl"

    run_avm box netlog b1 --since 2026-10-01T11:00:00Z --until 2026-10-01T12:00:00Z --json
    assert_status 0 || return 1
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r '[.[].host] | join(" ")')" "api.big.example small.example" "the window" || return 1
    run_avm box netlog b1 --host '*.big.example' --json
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r 'length')" "2" "the host" || return 1
    run_avm box netlog b1 --host small.example --host refused.example --denied --json
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r '[.[].host] | unique | join(" ")')" "refused.example" "hosts with --denied" || return 1
    # Everything logged is long ago.
    run_avm box netlog b1 --since 1h
    assert_status 0 || return 1
    assert_out_contains "No connections are logged for box b1 in that time or to those hosts." || return 1

    run_avm box netlog b1 --summary --json
    assert_status 0 || return 1
    assert_json hosts.0.host api.big.example || return 1
    assert_json hosts.0.connections 2 || return 1
    assert_json hosts.0.bytesUp 5001000 || return 1
    assert_json hosts.0.bytesDown 1000 || return 1
    assert_json hosts.0.rules.0 '*.big.example' || return 1
    assert_json hosts.1.host small.example || return 1
    assert_json hosts.1.port 8443 || return 1
    assert_json hosts.2.host refused.example || return 1
    assert_json hosts.2.refused 2 || return 1
    assert_json connections 3 || return 1
    assert_json refused 2 || return 1
    assert_json bytesUp 5001020 || return 1
    run_avm box netlog b1 --summary
    assert_status 0 || return 1
    assert_out_contains "Box b1: 3 hosts, 3 connections, 5 MB sent, 1 KB received, 2 refused, 0 failed" || return 1
    assert_out_contains "api.big.example:443  [*.big.example]" || return 1
    run_avm box netlog b1 --summary --since 2026-10-01T11:15:00Z --json
    assert_json hosts.0.host small.example || return 1
    assert_json refused 1 || return 1

    run_avm box execlog b1 --since 2026-10-01T10:30:00Z --json
    assert_status 0 || return 1
    assert_json 0.id p2 || return 1
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r 'length')" "1" "programs in the window" || return 1
    run_avm box execlog b1 --until 2026-10-01T09:00:00Z
    assert_out_contains "Nothing run is logged for box b1 in that time." || return 1

    run_avm box netlog b1 --since yesterday
    assert_status 64 || return 1
    assert_err_contains "--since takes a time" || return 1
    run_avm box execlog b1 --since 2026-10-02 --until 2026-10-01
    assert_status 64 || return 1
    assert_err_contains "--until is not after --since" || return 1
    run_avm box netlog b1 --host '*github.com'
    assert_status 64 || return 1
    assert_err_contains "--host takes a host name, or *.example.com for the names under one" || return 1
    run_avm box netlog b1 --follow --summary
    assert_status 64 || return 1
    assert_err_contains "--follow does not go with --summary, --until or --kept" || return 1

    # The same questions of the box's kept logs, once it is deleted.
    run_avm box netlog b1 --kept
    assert_status 1 || return 1
    assert_err_contains "no kept logs b1" || return 1
    run_avm box delete b1 --json
    local _id
    _id="$(/usr/bin/basename "$(json_value keptLogs)")"
    run_avm box netlog "$_id" --kept --summary --json
    assert_status 0 || return 1
    assert_json hosts.0.host api.big.example || return 1
    assert_json bytesUp 5001020 || return 1
    run_avm box execlog "$_id" --kept
    assert_status 0 || return 1
    assert_out_contains "/bin/echo one" || return 1
    assert_out_contains "/bin/echo two" || return 1
    run_avm box execlog "$_id"
    assert_status 1 || return 1
    assert_err_contains "no box $_id" || return 1
    run_avm box netlog ../Boxes --kept
    assert_status 1 || return 1
    assert_err_contains "no kept logs" || return 1
}

# What kept logs cost is said, and a store can keep them for other than 30 days, or not at all.
test_kept_logs_are_counted_and_can_be_turned_off() {
    fake_image dev
    run_avm status --json
    assert_status 0 || return 1
    assert_json keptLogs.count 0 || return 1
    assert_json keptLogs.bytes 0 || return 1
    assert_json keptLogs.holdDays 30 || return 1
    assert_json keptLogs.directory "$AGENT_VM_HOME/Logs" || return 1
    run_avm box create b1 --image dev
    # A log worth compressing: 2000 lines that differ by a number.
    /usr/bin/awk 'BEGIN { for (i = 0; i < 2000; i++) printf "{\"decision\":\"denied\",\"host\":\"h%d.example\",\"method\":\"CONNECT\",\"port\":443,\"time\":\"2026-10-01T10:00:01Z\"}\n", i % 9 }' > "$AGENT_VM_HOME/Boxes/b1/network.jsonl"
    local _raw
    _raw="$(/usr/bin/stat -f %z "$AGENT_VM_HOME/Boxes/b1/network.jsonl")"
    run_avm box delete b1 --json
    assert_status 0 || return 1
    local _kept
    _kept="$(json_value keptLogs)"
    run_avm status --json
    assert_json keptLogs.count 1 || return 1
    local _bytes
    _bytes="$(json_value keptLogs.bytes)"
    [ "$_bytes" -gt 0 ] && [ "$((_bytes * 10))" -lt "$_raw" ] || { fail "$_raw bytes of log are kept as $_bytes: not a tenth"; return 1; }
    assert_eq "$_bytes" "$(/usr/bin/stat -f %z "$_kept/network.jsonl.gz")" "the bytes status counts" || return 1
    run_avm status
    assert_out_contains "Logs of deleted boxes: 1, " || return 1
    run_avm store logs --json
    assert_json bytes "$_bytes" || return 1
    assert_json logs.0.logs.logBytes "$_raw" || return 1
    # The compressed log is read as a box's is.
    run_avm box netlog "$(/usr/bin/basename "$_kept")" --kept --summary --json
    assert_status 0 || return 1
    assert_json refused 2000 || return 1

    run_avm store logs --hold-days 7
    assert_status 0 || return 1
    assert_out_contains "The logs of deleted boxes are kept for 7 days." || return 1
    run_avm store logs --json
    assert_json holdDays 7 || return 1
    run_avm box create b2 --image dev
    printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/b2/exec.jsonl"
    run_avm box delete b2
    assert_out_contains "its logs are kept for 7 days: $AGENT_VM_HOME/Logs/b2-" || return 1

    # With 0 a deleted box leaves nothing, and the next gc takes what was kept.
    run_avm store logs --hold-days 0
    assert_status 0 || return 1
    assert_out_contains "are not kept from now on" || return 1
    run_avm box create b3 --image dev
    printf '{"event":"start"}\n' > "$AGENT_VM_HOME/Boxes/b3/exec.jsonl"
    run_avm box delete b3
    assert_status 0 || return 1
    assert_eq "$OUT" "Deleted box b3" "the whole answer" || return 1
    run_avm status --json
    assert_json keptLogs.count 2 || return 1
    assert_json keptLogs.holdDays 0 || return 1
    run_avm box gc --json
    assert_json removedLogs 2 || return 1
    run_avm store logs
    assert_out_contains "this store keeps none" || return 1
    run_avm store logs --hold-days 4000
    assert_status 64 || return 1
    # A name that is not there fails the command before the setting changes.
    run_avm store logs --hold-days 9 --remove nope
    assert_status 1 || return 1
    run_avm store logs --json
    assert_json holdDays 0 || return 1
    run_avm store logs --hold-days 30
    assert_status 0 || return 1
    run_avm status --json
    assert_json keptLogs.holdDays 30 || return 1
}

# box events: a rule change is recorded with the rules before and after, also for a stopped box;
# the log is asked by time, read back from a deleted box, and box execlog shows the names of the
# variables a program was handed.
test_box_events_record_rule_changes() {
    fake_image dev
    run_avm box create b1 --image dev --allow a.example
    assert_status 0 || return 1
    run_avm box events b1
    assert_status 0 || return 1
    assert_out_contains "No events are logged for box b1." || return 1
    run_avm box network b1 --allow b.example
    assert_status 0 || return 1
    # Asking for the rules changes nothing and is no event.
    run_avm box network b1
    run_avm box network b1 --net off
    assert_status 0 || return 1
    run_avm box events b1 --json
    assert_status 0 || return 1
    assert_json 0.event rules || return 1
    assert_json 0.before.allow.0 a.example || return 1
    assert_json 0.after.allow.1 b.example || return 1
    assert_json 0.running false || return 1
    assert_json 1.after.mode off || return 1
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r 'length')" "2" "events" || return 1
    run_avm box events b1
    assert_status 0 || return 1
    assert_out_contains "rules     allowlist: a.example  ->  allowlist: a.example, b.example  (the box was stopped)" || return 1
    assert_out_contains "->  off  (the box was stopped)" || return 1
    run_avm box events b1 --last 1 --json
    assert_json 0.after.mode off || return 1
    run_avm box events b1 --until 2026-01-01
    assert_out_contains "No events are logged for box b1 in that time." || return 1

    # What a supervisor and box send write, as lines of the file.
    printf '%s\n' \
        '{"event":"start","time":"2026-10-01T10:00:00Z","pid":1,"detail":"image dev, network off"}' \
        '{"event":"share","time":"2026-10-01T10:00:05Z","pid":1,"path":"/Users/me/project","readOnly":true}' \
        '{"event":"type","time":"2026-10-01T10:00:06Z","pid":1,"password":true}' \
        '{"event":"send","time":"2026-10-01T10:00:07Z","pid":2,"items":[{"name":"tool.pkg","received":"tool 2.pkg","bytes":1500000}]}' \
        >> "$AGENT_VM_HOME/Boxes/b1/events.jsonl"
    run_avm box events b1 --since 2026-10-01T10:00:00Z --until 2026-10-01T11:00:00Z
    assert_status 0 || return 1
    assert_out_contains "start     image dev, network off" || return 1
    assert_out_contains "share     /Users/me/project (read only)" || return 1
    assert_out_contains "type      the account's password" || return 1
    assert_out_contains "send      tool.pkg as tool 2.pkg (2 MB)" || return 1
    assert_not_contains "$OUT" "rules" "events outside the time asked for" || return 1

    # Text a box chose (the guest daemon's version, a file's name) starts no line of its own
    # and does not reach the terminal as control characters.
    printf '%s\n' \
        '{"event":"ready","time":"2026-10-02T10:00:00Z","pid":1,"detail":"agent-vm-guest 1\n2026-10-02 10:00:01  rules     off  ->  open\u001b]0;title\u0007"}' \
        >> "$AGENT_VM_HOME/Boxes/b1/events.jsonl"
    run_avm box events b1 --since 2026-10-02T10:00:00Z --until 2026-10-02T11:00:00Z
    assert_status 0 || return 1
    assert_eq "$(printf '%s\n' "$OUT" | /usr/bin/wc -l | /usr/bin/tr -d ' ')" "1" "lines of one event" || return 1
    assert_out_contains "ready     agent-vm-guest 1?2026-10-02 10:00:01  rules     off  ->  open?]0;title?" || return 1

    printf '%s\n' '{"id":"p1","event":"start","time":"2026-10-01T10:00:00Z","argv":["/bin/agent"],"user":"agent","envNames":["API_TOKEN","LANG"],"secretNames":["api-token"]}' > "$AGENT_VM_HOME/Boxes/b1/exec.jsonl"
    run_avm box execlog b1
    assert_out_contains "/bin/agent  {env API_TOKEN, LANG; secrets api-token}" || return 1
    run_avm box execlog b1 --json
    assert_json 0.envNames.0 API_TOKEN || return 1
    assert_json 0.secretNames.0 api-token || return 1

    # Deleted, the box's events are among its kept logs.
    run_avm box delete b1 --json
    local _kept
    _kept="$(json_value keptLogs)"
    assert_exists "$_kept/events.jsonl.gz" || return 1
    run_avm box events "$(/usr/bin/basename "$_kept")" --kept --json
    assert_status 0 || return 1
    assert_eq "$(printf '%s' "$OUT" | /usr/bin/jq -r '[.[].event] | join(" ")')" "rules rules start share type send ready" "the kept events" || return 1
}

# A downloaded restore image shows in status and can be removed with its partial download.
test_restore_images_show_in_status_and_can_be_removed() {
    local _cache="$AGENT_VM_HOME/Cache/ipsw"
    /bin/mkdir -p "$_cache"
    /bin/dd if=/dev/urandom of="$_cache/UniversalMac_27.1_26B1_Restore.ipsw" bs=4096 count=256 2>/dev/null
    local _status=$?
    [ "$_status" -eq 0 ] || { fail "could not write the restore image"; return 1; }
    printf 'part' > "$_cache/UniversalMac_27.1_26B1_Restore.ipsw.part"

    run_avm status --json
    assert_status 0 || return 1
    assert_json restoreImages.count 1 || return 1
    assert_json restoreImages.bytes 1048576 || return 1
    run_avm status
    assert_out_contains "macOS restore images: 1, 1 MB, and 4 KB of an interrupted download" || return 1

    run_avm image fetch-ipsw --remove ../ipsw/UniversalMac_27.1_26B1_Restore.ipsw
    assert_status 1 || return 1
    assert_exists "$_cache/UniversalMac_27.1_26B1_Restore.ipsw" || return 1
    run_avm image fetch-ipsw --remove UniversalMac_27.1_26B1_Restore.ipsw --json
    assert_status 0 || return 1
    # The image and its 4 KB partial download.
    assert_json bytes 1052672 || return 1
    assert_missing "$_cache/UniversalMac_27.1_26B1_Restore.ipsw" || return 1
    assert_missing "$_cache/UniversalMac_27.1_26B1_Restore.ipsw.part" || return 1
    run_avm image fetch-ipsw --remove UniversalMac_27.1_26B1_Restore.ipsw
    assert_status 1 || return 1
    assert_err_contains "no restore image UniversalMac_27.1_26B1_Restore.ipsw in the store" || return 1
    # A partial download alone is removed as such.
    printf 'part' > "$_cache/UniversalMac_27.2_26C1_Restore.ipsw.part"
    run_avm image fetch-ipsw --remove UniversalMac_27.2_26C1_Restore.ipsw
    assert_status 0 || return 1
    assert_out_contains "Removed the partial download of UniversalMac_27.2_26C1_Restore.ipsw" || return 1
    # Run as a job, a removal does not count as a job that needs restore images.
    printf 'x' > "$_cache/UniversalMac_27.3_26D1_Restore.ipsw"
    run_avm job start -- image fetch-ipsw --remove UniversalMac_27.3_26D1_Restore.ipsw
    assert_status 0 || return 1
    wait_for_job "$OUT" done || return 1
    assert_missing "$_cache/UniversalMac_27.3_26D1_Restore.ipsw" || return 1
    run_avm image fetch-ipsw --remove x.ipsw --list
    assert_status 64 || return 1
}
