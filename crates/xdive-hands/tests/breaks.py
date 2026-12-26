"""Takes one protection out at a time, in a copy, and checks that its test notices. A test that can't fail proves nothing.

    python3 tests/breaks.py                 all that apply to this system
    python3 tests/breaks.py undo "a stop"   only those with one of these in their name

A row: what is broken, the file, the text, what it becomes, the test that has to fail, and where it can be noticed: on which system, in a cgroup or a process group."""

import os, shutil, subprocess, sys, tempfile

DOOR, YES, WORK, QUEUE, PERSON = "door", "yes", "work", "queue", "person"
FILES, KEPT, DISK, PROGRAMS, UNIX, LINUX, MAC = "files", "kept", "disk/unix", "programs", "family/unix", "family/linux", "family/mac"

ROWS = [
    # The 13 of the second review.
    ("the stop key wakes nobody", DOOR, "if inner.upgrade().is_some_and(", "if inner.upgrade().filter(|_| false).is_some_and(", "door::the_owners_own_side_asks_without_a_yes_and_stops_like_anybody"),
    ("the stop key waits for the door's own thread", DOOR, "let news = self.turns.stop_everyone();", "self.turns.stop_everyone();\n        let news = false;", "door::the_stop_key_never_waits_for_who_was_stopped_before"),
    ("a stop key held down takes a thread each time", DOOR, "if !news || thread::", "if thread::", "door::the_stop_key_never_waits_for_who_was_stopped_before"),
    ("what a stop key left is left", DOOR, "PATIENCE).is_empty()) {\n                ender.unpark();", "PATIENCE).is_empty()) {\n                let _ = &ender;", "door::the_stop_key_never_waits_for_who_was_stopped_before"),
    ("the stop key pressed twice at one moment is two firsts", YES, "SeqCst) < self.yes.load(SeqCst)", "SeqCst) + 1 < self.next()", "lib::of_all_who_stop_everyone_at_the_same_moment_one_is_the_first"),
    ("no room for the stop key's thread", DOOR, "spawn(act).is_err() {", "spawn(act).is_err() && false {", "storm::a_stop_needs_no_room_for_one_more_thread", "linux"),
    ("a call that ends takes no yes back", DOOR, "given.take_back();", "", "door::a_yes_for_a_call_ends_with_that_call_and_so_does_its_work"),
    ("numbers are not remembered", YES, "|| !seen.numbers.insert(number)", "", "door::an_ask_runs_once"),
    ("children are not followed", UNIX, ".or(of(&self.inside, running.parent))", "", "programs::a_child_is_known_by_its_parent", "linux", "group"),
    ("a change does not notice another", FILES, "if made_from.is_some() &&", "if false && made_from.is_some() &&", "files::a_change_does_not_land_on_somebody_elses"),
    ("nobody looks at what came out of a swap", FILES, "&& Looks::at(&new.0)? != now", "&& false", "files::a_save_by_the_owner_is_never_lost"),
    ("half a file is open to all", DISK, ".mode(0o600)", "", "files::a_half_file_is_for_nobody_else_to_read"),
    ("only the calendar clock counts", YES, "self.by.map_or(clock,", "None::<Instant>.map_or(clock,", "lib::turning_the_clock_back_gives_nobody_longer"),
    ("what ended is never forgotten", PROGRAMS, "if seen.is_empty() &&", "if false && seen.is_empty() &&", "programs::nothing_is_left_of_a_program_that_ended"),
    ("a stop does not wait for a step", WORK, "lock(&self.step), wait, |step| *step)", "lock(&self.step), wait, |_| false)", "door::a_stop_waits_for_what_is_just_landing"),
    ("a step begins after a stop", WORK, "self.go_on()?;\n        *step = true;", "*step = true;", "door::nothing_lands_after_a_stop"),
    ("the mark is never read", UNIX, "Some(running) => match look::mark(pid) {", "Some(running) => match Some(None::<String>) {", "programs::a_program_that_leaves_its_group_is_found_and_ended"),
    ("undo gives no permissions back", FILES, "made_from: None, like: old,", "made_from: None, like: None,", "files::permissions_and_notes_stay"),
    # Its findings, by number.
    ("1 an odd name hides a program", LINUX, 'String::from_utf8_lossy(&fs::read(format!("{at}/stat")).ok()?).into_owned()', 'fs::read_to_string(format!("{at}/stat")).ok()?', "programs::a_program_cannot_hide_behind_an_odd_name_or_a_dead_first_thread", "linux"),
    ("1 a dead first thread hides a program", LINUX, "'Z' | 'X' if number(20)? > 1 => Is::Running,", "", "programs::a_program_cannot_hide_behind_an_odd_name_or_a_dead_first_thread", "linux"),
    ("2 the end of what is typed presses Enter too", PROGRAMS, "    use std::os::fd::BorrowedFd;", "    if true { return master.take_writer().map_err(std::io::Error::other); }\n    use std::os::fd::BorrowedFd;", "programs::the_end_of_what_is_typed_presses_no_enter"),
    ("3 unsigned bytes reach a program", DOOR, ".filter(|work| work.fed)", "", "programs::bytes_that_nobody_signed_reach_no_program"),
    ("3 a file is not what was signed", FILES, "if promised.is_some_and(", "if false && promised.is_some_and(", "files::a_file_goes_in_and_out_in_pieces"),
    ("4 anybody can undo", FILES, "ask.from.as_ref().is_none_or(", "true || ask.from.as_ref().is_none_or(", "files::undo_is_for_whoever_changed_it_and_the_rules_see_its_path"),
    ("5 page names are guessable", PERSON, "SystemRandom::new().fill(&mut bytes)", "Ok::<(), ()>(())", "door::an_old_ask_is_worth_nothing_after_a_restart_a_stop_or_a_new_yes"),
    ("5 a closed page still works", DOOR, "book.pages.remove(name)", "None::<Arc<Page>>", "door::a_closed_page_is_dead_and_what_it_waited_for_stops"),
    ("6 rules see the path as it was spelled", FILES, "        let path = self.place(&path)?;\n", "        self.place(&path)?;\n        let path = PathBuf::from(path);\n", "files::a_rule_sees_the_real_path_however_it_is_spelled"),
    ("6 the path is not looked at again", FILES, "if now != Path::new(path)", "if false && now != Path::new(path)", "files::what_the_rules_were_told_is_what_is_touched"),
    ("7 a hand that breaks takes the stop key along", DOOR, "catch_unwind(AssertUnwindSafe(|| act(&**hand)))", "Ok::<_, ()>(act(&**hand))", "door::a_hand_that_breaks_in_a_stop_does_not_break_the_stop_key"),
    ("8 a stop waits for a start that hangs", WORK, "let wait = until.saturating_duration_since(Instant::now());", "let wait = Duration::from_secs(60);", "door::a_start_that_hangs_holds_up_no_stop"),
    ("8 a stop doesn't come back for what was just starting", DOOR, "if begun {", "if false && begun {", "door::a_stop_tells_the_hand_again_after_a_step"),
    ("9 a stop can't find what the rules look at", DOOR, "book.works.insert((page.guest.name.clone(), ask.number), Arc::downgrade(&work));", "", "door::whatever_is_stopped_while_the_rules_are_asked_never_starts"),
    ("10 a program's memory is a file", FILES, "if of_a_program(&real)", "if false && of_a_program(&real)", "files::nobody_reads_the_doors_own_memory", "linux"),
    ("12 the oldest goes, whoever's it is", KEPT, "self.each.values().max_by_key(|(bytes, _)| *bytes)?.1.first().copied()", "self.all.keys().next().copied()", "files::nobody_pushes_out_what_somebody_else_has_kept"),
    ("13 undo loses what can't be kept", FILES, "if must_keep &&", "if false && must_keep &&", "files::undo_never_loses_what_was_made_since"),
    ("14 a file locked meanwhile is replaced", FILES, "        if now.is_some() {\n            may_write(path)?;\n        }\n", "", "files::a_file_that_appears_or_is_locked_meanwhile_is_left_alone"),
    ("14 a file that appears is replaced", DISK, "match rename(new, path, ONLY_NEW) {", "match fs::rename(new, path) {", "lib::a_new_file_takes_no_others_place"),
    ("15 undo numbers come again", KEPT, "let number = book.last + 1;", "let number = book.all.keys().last().map_or(0, |number| *number) + 1;", "files::an_undo_number_never_comes_to_mean_another_file"),
    ("16 a mark counts for anybody", UNIX, ".or(mark.filter(|_| look::orphan(&running)))", ".or(mark)", "programs::a_mark_on_somebody_elses_program_counts_for_nothing"),
    ("17 programs get each other's pipes", UNIX, "look::hold_nothing(&mut command);", "", "programs::programs_hold_nothing_of_each_other", "darwin"),
    ("18 empty pieces cost nothing", QUEUE, "let bytes = bytes.max(EACH);", "", "lib::empty_pieces_fill_a_line_too"),
    ("20 another ask takes the owner's yes", YES, "if waits.signed != digest", "if false && waits.signed != digest", "door::only_the_very_ask_that_waited_comes_through_after_the_owner_was_asked"),
    ("22 an ended program has no age", LINUX, "stat(pid).map(|(running, _)| running.born)", "one(pid).map(|running| running.born)", "lib::it_is_known_when_a_program_was_born_after_it_ended", "linux"),
    ("22 an ended program has no age", MAC, "ask::<Unique>(pid, UNIQUE, 1)", "ask::<Unique>(pid, UNIQUE, 0)", "lib::it_is_known_when_a_program_was_born_after_it_ended", "darwin"),
    ("23 a left-over is in the way", FILES, "                Err(e) if e.kind() == ErrorKind::AlreadyExists => {}\n", "", "files::a_half_file_of_a_crash_is_in_nobodys_way"),
    ("25 a new file runs as its owner", DISK, "{ !RUNS_AS & 0o7777 }", "{ 0o7777 }", "files::a_new_file_never_runs_as_its_owner"),
    ("29 pages without end", DOOR, ".count() >= MOST", ".count() >= usize::MAX", "door::nobody_fills_the_memory_with_pages"),
    ("29 keys without end", YES, "if brought.inside.len() >= MOST", "if brought.inside.len() >= usize::MAX", "person::nobody_fills_the_memory_with_keys"),
    ("30 old versions without end", FILES, "self.kept.trim();", "", "files::old_versions_outlive_a_restart_and_stay_under_the_limit"),
    ("a guest's second try is the owner's yes", YES, "self.yes.as_ref().is_some_and(|end| !end.left().is_zero()) && self.why", "self.why", "door::only_the_very_ask_that_waited_comes_through_after_the_owner_was_asked"),
    ("a hand's wish to ask is not heard", DOOR, "rule.into_iter().chain(ask_first.filter(|_| !page.given.yes.asks_nothing)).collect()", "{ let _ = ask_first; rule.into_iter().collect() }", "door::a_hand_can_want_the_owner_asked_whatever_the_rules_say"),
    ("\"do anything\" passes over nothing", DOOR, "ask_first.filter(|_| !page.given.yes.asks_nothing)", "ask_first", "door::a_hand_can_want_the_owner_asked_whatever_the_rules_say"),
    ("the owner is asked about themselves", DOOR, "if ask.from.is_some() && !whys", "if !whys", "door::a_hand_can_want_the_owner_asked_whatever_the_rules_say"),
    ("a yes is for any reason", YES, "self.why == why && ", "", "door::a_yes_is_for_the_question_the_owner_saw"),
    # The third review, by number.
    ("R1 a stop closes what a program writes to", PROGRAMS, "Ok(got) => drop(work.say(Out::Bytes(name, piece[..got].to_vec()))),", "Ok(got) => if work.say(Out::Bytes(name, piece[..got].to_vec())).is_err() { return None },", "programs::a_stop_is_no_reason_for_the_next_step"),
    ("R1 a stop closes what a program reads", PROGRAMS, "Err(_) => return Some(to),", "Err(_) => return None,", "programs::a_stop_is_no_reason_for_the_next_step"),
    ("R1 a cgroup is ended while it moves", UNIX, "fences().for_each(Fence::freeze);", "", "programs::a_stop_is_no_reason_for_anybody_who_waits_for_another", "cgroup"),
    ("R1 a cgroup stays frozen", UNIX, "fences().for_each(Fence::thaw);", "", "programs::a_program_cannot_hide_behind_an_odd_name_or_a_dead_first_thread", "cgroup"),
    ("R2 nobody is held still", UNIX, "if self.end && unsafe", "if false && self.end && unsafe", "programs::a_stop_is_no_reason_for_anybody_who_waits_for_another", "linux", "group"),
    ("one that is just becoming another program is a stranger", UNIX, "asked.remove(&pid);", "others.push((running, None));\n                            continue;", "programs::no_look_takes_one_that_is_becoming_another_for_a_stranger", "group"),
    ("Linux: one without its code yet has no mark", LINUX, "if no_code_yet(pid) || !refused && to == 0 && memory != 0 {", "if false && no_code_yet(pid) {", "lib::one_that_is_becoming_another_is_never_said_to_have_no_mark", "linux"),
    ("Linux: a moment without anything means no mark", LINUX, "!text.is_empty() && to.checked_sub", "to != 0 && to.checked_sub", "lib::one_that_is_becoming_another_is_never_said_to_have_no_mark", "linux"),
    ("Linux: only the first thread is asked", LINUX, "if memory == 0 && threads > 1 {", "if memory == 0 && threads > 1 {\n            return Some(None);\n        }\n        if false {", "lib::one_that_is_becoming_another_is_never_said_to_have_no_mark", "linux"),
    ("Linux: one without any threads has ended", LINUX, "if number(20) != Some(0) || looks == 100 {", "if true {", "lib::one_that_is_becoming_another_has_not_ended_and_does_not_stand_still", "linux"),
    ("Linux: one without a standing thread stands still", LINUX, "all.contains(['T', 't']) || one(pid).is_none()", "true", "lib::one_that_is_becoming_another_has_not_ended_and_does_not_stand_still", "linux"),
    ("Linux: one that nothing is told about is somebody else's", LINUX, 'line.strip_prefix("Uid:")).is_some_and(', 'line.strip_prefix("Uid:")).is_none_or(', "lib::one_that_nothing_is_told_about_is_not_somebody_elses", "linux"),
    ("Mac: a refusal means no mark", MAC, "if told.is_none() && !ending(pid)", "if false && !ending(pid)", "lib::one_that_is_becoming_another_is_never_said_to_have_no_mark", "darwin"),
    ("Mac: one without a parent that became another is the owner's", MAC, "ending(running.parent)) || ours()", "ending(running.parent)) || false && ours()", "programs::one_that_ran_away_and_then_became_another_is_ended", "darwin"),
    ("R2 one that ended while it was looked at was a stranger", UNIX, "missed |= mark.is_none() && look::ending(pid);", "", "programs::one_that_is_always_somebody_else_is_ended", "linux", "group"),
    ("R2 a stop gives up without room for a thread", DOOR, "while begin().is_err() &&", "while begin().is_err() && false &&", "storm::a_stop_needs_no_room_for_one_more_thread", "linux"),
    ("R2 a search ends before it has seen all", UNIX, "(fewer || begun.elapsed() < longest)", "begun.elapsed() < Duration::from_millis(60)", "storm::a_storm_of_programs_holds_up_no_stop", "linux", "group"),
    ("R2 one that becomes another is told once", UNIX, " && unsafe { libc::kill(*pid, libc::SIGSTOP) } == 0", "", "programs::a_child_is_known_by_its_parent", "darwin"),
    ("R2 a stop waits for the system", DOOR, "heard.recv_timeout(until.saturating_duration_since(Instant::now()))", "heard.recv()", "door::a_system_that_does_not_answer_holds_up_no_stop"),
    ("R2 the door's thread looks once", DOOR, "if left.is_empty() {\n                    break next;", "if true {\n                    break next;", "door::the_door_goes_on_until_nothing_is_left"),
    ("R3 a yes is for whatever is touched", YES, " && self.touches == *touches", "", "door::a_yes_is_for_the_question_the_owner_saw"),
    ("R3 a yes to one ask waits for ever", YES, "is_some_and(|end| !end.left().is_zero())", "is_some()", "lib::a_yes_to_one_ask_is_worth_a_minute"),
    ("R3 the owner's yes is for any question", YES, ".filter(|waits| waits.why == why)", "", "door::a_yes_is_for_the_question_the_owner_saw"),
    ("R4 one lock for every path", FILES, ".entry(path.into())", ".entry(PathBuf::new())", "lib::a_disk_that_hangs_holds_up_no_other_path"),
    ("R5 all are added up each time", KEPT, "book.total > self.limit", "book.all.values().map(|one| one.bytes).sum::<u64>() > self.limit", "files::many_old_versions_hold_up_nobody"),
    ("R6 a folder is told as it was spelled", PROGRAMS, "let name = real.to_str()", "let name = folder.to_str()", "programs::a_program_starts_in_the_folder_the_rules_were_told"),
    ("R6 nobody looks at the folder again", PROGRAMS, "if self.folder(Some(told))? != told {", "if false {", "programs::a_program_starts_in_the_folder_the_rules_were_told"),
    ("R9 what was opened is not asked where it is", FILES, "if disk::real(opened).map_err(failed(path))? != path {", "if false && disk::real(opened).is_err() {", "files::nothing_of_a_closed_place_comes_out_while_a_folder_turns", "linux"),
    ("R9 a folder is listed by its name", FILES, "fs::read_dir(disk::way(&folder, &path).map_err(failed(&path))?)", "fs::read_dir(disk::way(&folder, &path).map(|_| path.clone()).map_err(failed(&path))?)", "files::nothing_of_a_closed_place_comes_out_while_a_folder_turns", "linux"),
    ("R10 new permissions are not noticed", FILES, "rights: [about.mode(), about.uid(), about.gid()],", "rights: [0; 3],", "files::what_the_owner_makes_private_stays_private"),
    ("R12 what grows is not measured again", KEPT, "One { bytes: old.len() + EACH, ..one }", "One { bytes: one.bytes.max(old.len().min(1)), ..one }", "files::what_grows_after_it_was_kept_counts_too"),
    ("R13 the owner's name is empty", DOOR, "self.name.clone(), Arc::default()", "String::new(), Arc::default()", "door::nobody_reaches_the_owners_own_asks"),
    # Who is who, and who brought whom.
    ("parts run into each other", PERSON, "text.extend((part.len() as u32).to_be_bytes());", "", "person::a_page_and_a_mac_sign_what_this_checks"),
    ("the signature is not looked at", DOOR, "if !(self.checks.proof)(", "if false && !(self.checks.proof)(", "person::an_ask_is_done_only_as_it_was_signed"),
    ("`brings` and `leaves` are the same", DOOR, 'signed(guest, "leaves",', 'signed(guest, "brings",', "person::a_friend_reloads_while_their_ai_works_and_then_takes_it_back"),
    ("one who was brought brings others", DOOR, "if guest != given.yes.guest ||", "if", "person::nobody_comes_with_a_friend_who_did_not_say_so"),
    ("who was taken back goes on", YES, "out.store(true, SeqCst);", "", "person::a_friend_reloads_while_their_ai_works_and_then_takes_it_back"),
    ("an old page brings somebody back", YES, "if page.born <", "if false && page.born <", "person::after_leaving_only_a_newer_page_brings_them_back"),
    ("one the owner stopped is brought back", YES, "if stopped(key) {", "if false && stopped(key) {", "person::one_the_owner_stopped_stays_out_until_a_new_yes"),
    ("a stop loses whose child one was", UNIX, "family.signal(libc::SIGSTOP)", "family.signal(libc::SIGKILL)", "programs::a_child_is_known_by_its_parent", "linux", "group"),
]


def main():
    here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    place = [line[3:].strip() for line in open("/proc/self/cgroup") if line.startswith("0::")] if sys.platform == "linux" else []
    cgroup = any(os.access(f"/sys/fs/cgroup{path}/cgroup.procs", os.W_OK) for path in place)
    wanted = [row for row in ROWS if {*row[5:]} <= {sys.platform, "cgroup" if cgroup else "group"} and any(word in row[0] for word in sys.argv[1:] or [""])]
    missed = 0
    with tempfile.TemporaryDirectory() as place:
        copy = os.path.join(place, "xdive-hands")
        shutil.copytree(here, copy, ignore=shutil.ignore_patterns("target"))
        # One folder for all of them, so that only what changed is built again.
        env = {**os.environ, "CARGO_TARGET_DIR": os.environ.get("CARGO_TARGET_DIR", os.path.join(here, "target")) + "/breaks"}
        for name, file, old, new, test, *_ in wanted:
            path = os.path.join(copy, "src", file + ".rs")
            with open(path) as source:
                whole = source.read()
            assert whole.count(old) == 1, f"{name}: its text is {whole.count(old)} times in {file}.rs"
            with open(path, "w") as source:
                source.write(whole.replace(old, new))
            where, only = test.split("::")
            cargo = ["cargo", "test", "--quiet", "--offline", *(["--lib"] if where == "lib" else ["--test", where])]
            built = subprocess.run([*cargo, "--no-run"], cwd=copy, env=env, capture_output=True, text=True)
            assert built.returncode == 0, f"{name}: it does not build\n{built.stderr}"
            try:
                ran = subprocess.run([*cargo, "--", only], cwd=copy, env=env, capture_output=True, text=True, timeout=120)
                assert "running 0 tests" not in ran.stdout, f"{name}: there is no test {test}"
                said = "missed" if ran.returncode == 0 else "noticed"
            except subprocess.TimeoutExpired:
                said = "noticed: the test never ended"
            missed += said == "missed"
            print(f"{said:8} {name} ({only})", flush=True)
            with open(path, "w") as source:
                source.write(whole)
    print(f"{len(wanted)} broken, {missed} missed")
    sys.exit(missed > 0)


main()
