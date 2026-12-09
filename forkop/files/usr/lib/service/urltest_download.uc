let fs = require("fs");
let common = require("core.common");
let exec = require("core.exec");
let uci = require("core.uci");
let url = require("core.url");
let constants = require("singbox.constants");
let download_test = require("singbox.urltest_download");
let clash = require("singbox.clash_api");
let health = require("service.health");
let lock = require("service.lock");

const SAMPLE_BYTES = download_test.SAMPLE_BYTES;
const CONFIRM_IN_SECONDS = 10;
const RETRY_IN_SECONDS = 5;
const POLL_INTERVAL_MS = 1000;
// The timeout defines the "usable" bar together with SAMPLE_BYTES: 512 KiB in 10 s.
const PROBE_TIMEOUT_SECONDS = 10;
// curl exits once the timeout hits; the guard leaves a second for the process itself.
const PROBE_TIMEOUT_MS = (PROBE_TIMEOUT_SECONDS + 1) * 1000;
// A round runs in a short-lived process of its own: the heap it allocates is returned to the
// system on exit, while a long-lived worker never gives those pages back.
const ONESHOT_LOCK = "/var/run/forkop/download-check.lock";
const ONESHOT_MAX_MS = 12 * 60 * 1000;
// A round that found a faster candidate is due again in ten seconds; keep this process for it
// instead of paying the spawn delay and a fresh confirmation.
const ONESHOT_IDLE_WINDOW_MS = 15000;

function probe_command(member, test_url) {
    return [ "curl", "--disable", "--silent", "--globoff", "--max-time", "" + PROBE_TIMEOUT_SECONDS,
        "--max-filesize", "" + SAMPLE_BYTES, "--range", "0-" + (SAMPLE_BYTES - 1),
        "--location", "--max-redirs", "3", "--proto", "=http,https", "--proto-redir", "=http,https",
        "--proxy", "socks5h://" + constants.SERVICE_MIXED_INBOUND_ADDRESS + ":" + constants.WARP_CHECK_INBOUND_PORT,
        "--proxy-user", member.user + ":" + member.password, "--noproxy", "", "--output", "/dev/null",
        "--write-out", "%{http_code} %{size_download} %{speed_download}", "--", test_url ];
}

function measurement(tag, result) {
    let value = match(trim(result.output), /^([0-9]{3}) ([0-9]+) ([0-9]+)([.][0-9]+)?$/);
    let bytes = int(value?.[2] ?? 0);
    let http_status = int(value?.[1] ?? 0);
    let speed = result.status == 0 && (http_status == 200 || http_status == 206) && bytes == SAMPLE_BYTES
        ? int(value[3]) : 0;
    return { tag, bytes, http_status, exit_code: result.status, bytes_per_second: speed };
}

function choose(state, selected, preferred, measurements) {
    let current = measurements[selected];
    let best = current;
    for (let tag, sample in measurements)
        if (sample.bytes_per_second > (best?.bytes_per_second ?? 0))
            best = sample;

    let wanted = "";
    if (current == null || best == null) {
        state.candidate = "";
        return wanted;
    }
    if (current.bytes_per_second == 0) {
        state.candidate = "";
        return best.bytes_per_second > 0 ? best.tag : wanted;
    }
    if (best.bytes_per_second * 100 >= current.bytes_per_second * 125)
        wanted = best.tag;
    else if (preferred != selected && (measurements[preferred]?.bytes_per_second ?? 0) * 110 > current.bytes_per_second * 100)
        wanted = preferred;

    let confirmed = wanted != "" && state.candidate != "";
    state.candidate = wanted;
    return confirmed ? wanted : "";
}

function proxy(api, tag) {
    let response = clash.exchange(api, "GET", "/proxies/" + url.percent_encode(tag), { seconds: 2 });
    return response?.status == 200 ? common.parse_json(response.body) : null;
}

function select(api, selector, tag) {
    let response = clash.exchange(api, "PUT", "/proxies/" + url.percent_encode(selector), {
        seconds: 2, body: sprintf("%J", { name: tag })
    });
    return response?.status >= 200 && response?.status < 300;
}

function file_stamp(path) {
    let stat = fs.stat(path);
    return stat != null ? sprintf("%J", [ stat.inode, stat.mtime, stat.ctime, stat.size ]) : "";
}

function unchanged(paths, snapshot, plan) {
    return snapshot.plan == plan && file_stamp(snapshot.path) == snapshot.config &&
        file_stamp(paths.config) == snapshot.uci;
}

function switch_to(paths, round, test, wanted) {
    let owner = common.own_pid();
    if (!lock.acquire(paths.lock, owner))
        return false;
    let switched = false;
    try {
        let selected = proxy(round.api, test.tag);
        if (unchanged(paths, round.snapshot, fs.readfile(download_test.paths.plan)) &&
            fs.readfile(paths.config) == round.snapshot.saved_uci &&
            health.sing_box_service_running() && selected?.now == round.selected &&
            sprintf("%J", selected.all) == round.members) {
            switched = select(round.api, test.tag, wanted);
        }
    }
    catch (e) { /* Retry if the controller or service changes during the switch. */ }
    lock.release(paths.lock, owner);
    return switched;
}

function postpone(test, state, seconds, phase, fields) {
    state.round = null;
    state.next = common.monotonic_ms() + seconds * 1000;
    download_test.save_status(test, { phase, next_at: common.now_seconds() + seconds, ...fields });
}

function start_round(paths, test, state, plan) {
    uci.reset();
    let path = constants.config_path(uci.get_all("forkop", "settings"));
    let snapshot = { plan, path, config: file_stamp(path), uci: file_stamp(paths.config), saved_uci: fs.readfile(paths.config) };
    let api = clash.controller();
    let selected = proxy(api, test.tag);
    let probe = proxy(api, test.probe.tag);
    let tags = common.array_or_empty(selected?.all);
    let members = sprintf("%J", tags);
    if (selected?.type != "Selector" || probe?.type != "Selector" || members != sprintf("%J", probe.all) ||
        index(tags, selected.now) < 0 || length(tags) == 0 || tags[0] == "COMPATIBLE") {
        state.candidate = "";
        postpone(test, state, RETRY_IN_SECONDS, "unavailable", {});
        return;
    }
    if (state.selected != selected.now || state.members != members)
        state.candidate = "";
    state.selected = selected.now;
    state.members = members;
    // Rotate the starting member so it doesn't always get the cold connection.
    let offset = state.offset % length(tags);
    state.offset++;
    state.round = { api, snapshot, members, selected: selected.now, results: {},
        tags: [ ...slice(tags, offset), ...slice(tags, 0, offset) ], index: 0 };
}

function advance(paths, test, state) {
    let round = state.round;
    let tag = round.tags[round.index];
    download_test.save_status(test, { phase: "running", pid: common.own_pid(), selected: round.selected,
        done: round.index, total: length(round.tags), measuring: tag, measurements: values(round.results) });
    if (!select(round.api, test.probe.tag, tag)) {
        state.candidate = "";
        postpone(test, state, RETRY_IN_SECONDS, "unavailable", {});
        return;
    }
    let result = exec.combined(probe_command(test.probe, test.url), PROBE_TIMEOUT_MS);
    let plan = fs.readfile(download_test.paths.plan);
    if (!unchanged(paths, round.snapshot, plan) || lock.held(paths.lock)) {
        state.candidate = "";
        state.round = null;
        state.next = common.monotonic_ms();
        if (plan == round.snapshot.plan)
            download_test.save_status(test, { phase: "waiting" });
        return;
    }
    // A failure to reach the loopback listener isn't evidence against the selected node.
    if (result.status == 7 || result.status == 127) {
        state.candidate = "";
        postpone(test, state, RETRY_IN_SECONDS, "unavailable", { exit_code: result.status });
        return;
    }
    round.results[tag] = measurement(tag, result);
    if (++round.index < length(round.tags)) {
        state.next = common.monotonic_ms();
        return;
    }
    let preferred = test.preferred ?? json(round.members)[0];
    let wanted = choose(state, round.selected, preferred, round.results);
    let retry = false;
    if (wanted != "") {
        if (switch_to(paths, round, test, wanted)) {
            state.selected = wanted;
            state.candidate = "";
            exec.log("info", sprintf("URLTest '%s' switched server for section '%s' from '%s' (%d KiB/s) to '%s' (%d KiB/s)",
                test.tag, test.section, round.selected, int(round.results[round.selected].bytes_per_second / 1024),
                wanted, int(round.results[wanted].bytes_per_second / 1024)));
        }
        else {
            state.candidate = "";
            retry = true;
        }
    }
    let seconds = retry ? RETRY_IN_SECONDS : state.candidate != "" ? CONFIRM_IN_SECONDS : test.interval;
    postpone(test, state, seconds, "complete", { selected: state.selected, measurements: values(round.results),
        checked_at: common.now_seconds(), confirming: state.candidate });
}

// One transfer per wakeup, including for large subscriptions, so the WARP worker can run
// its other checks on time. Manual requests take precedence over the normal schedule.
function check(paths, states) {
    let plan = download_test.cached_plan();
    if (plan.text == null)
        return {};
    let current = {};
    let job = null;
    let now = common.monotonic_ms();
    for (let i = 0; i < length(plan.tests); i++) {
        let test = plan.tests[i];
        let request_path = download_test.group_file(test.id, "request");
        if (request_path == null || test.probe == null)
            continue;
        let signature = plan.signatures[i];
        let previous = states[test.id];
        let state = previous?.signature == signature ? previous : { signature, next: 0, offset: 0 };
        current[test.id] = state;
        let manual = state.round == null && fs.stat(request_path) != null;
        if ((manual || now >= state.next) && (job == null ||
            (manual && !job.manual) || (manual == job.manual && state.next < job.state.next)))
            job = { test, state, manual, request_path };
    }
    if (job == null || lock.held(paths.lock) || !health.sing_box_service_running())
        return current;

    let state = job.state;
    if (state.round != null && !unchanged(paths, state.round.snapshot, plan.text)) {
        state.candidate = "";
        state.round = null;
    }
    if (state.round == null)
        start_round(paths, job.test, state, plan.text);
    if (job.manual)
        fs.unlink(job.request_path);
    if (state.round != null)
        advance(paths, job.test, state);
    return current;
}

function read_status(test) {
    let saved = common.read_json_file(download_test.group_file(test.id, "status"));
    if (saved?.group != test.tag || (saved?.phase == "running" && !common.pid_alive(saved.pid)))
        saved = { group: test.tag, phase: "waiting" };
    delete saved.pid;
    if (fs.stat(download_test.group_file(test.id, "request")) != null)
        saved.phase = "queued";
    return saved;
}

function active_routes(test) {
    if (!health.sing_box_service_running())
        return null;
    let api = clash.controller();
    let chain = [ test.section ];
    for (let i = 0; i < 6; i++) {
        let selected = proxy(api, chain[i]);
        if (selected == null && i == 0)
            return null;
        if (type(selected?.now) != "string" || selected.now == "" || index(chain, selected.now) >= 0)
            break;
        push(chain, selected.now);
    }
    let reply = clash.exchange(api, "GET", "/connections", { seconds: 3, decode: json });
    let connections = reply?.status == 200 && type(reply.value?.connections) == "array" ? {} : null;
    if (connections != null) {
        for (let connection in reply.value.connections) {
            let tags = common.array_or_empty(connection.chains);
            // Probe connections bypass the section, so only client flows are counted here.
            if (length(tags) > 0 && index(tags, test.section) >= 0) {
                let tag = tags[0];
                connections[tag] = (connections[tag] ?? 0) + 1;
            }
        }
    }
    return { selected: slice(chain, 1), connections };
}

function status(tag, view) {
    let test = download_test.planned_group(tag);
    let result = read_status(test);
    if (view != "measurements")
        result.routes = active_routes(test);
    return result;
}

function request(tag) {
    let test = download_test.planned_group(tag);
    if (!health.sing_box_service_running())
        die("Start Forkop to run download checks");
    let current = read_status(test);
    if (current.phase != "running" && current.phase != "queued" &&
        !lock.mark_request(download_test.group_file(test.id, "request"), "manual"))
        die("Failed to queue download checks");
    return read_status(test);
}

// The schedule comes back from the status files, so a fresh process does not start a round for
// a group whose interval has not passed yet.
function restore_states() {
    let plan = download_test.cached_plan();
    let states = {};
    if (plan.tests == null)
        return states;
    let now_ms = common.monotonic_ms();
    let now_s = common.now_seconds();
    for (let i = 0; i < length(plan.tests); i++) {
        let test = plan.tests[i];
        let saved = common.read_json_file(download_test.group_file(test.id, "status"));
        if (saved?.group != test.tag)
            continue;
        states[test.id] = { signature: plan.signatures[i],
            next: now_ms + max(0, int(saved.next_at ?? 0) - now_s) * 1000,
            offset: 0, candidate: common.as_string(saved.confirming ?? "") };
    }
    return states;
}

// Runs the rounds that are due, then returns: the memory of the round leaves with the process.
function run_due(paths) {
    let owner = "" + common.own_pid();
    if (!lock.acquire(ONESHOT_LOCK, owner))
        return 0;
    try {
        let states = restore_states();
        let deadline = common.monotonic_ms() + ONESHOT_MAX_MS;
        while (common.monotonic_ms() < deadline) {
            states = check(paths, states);
            let now = common.monotonic_ms();
            let more = false;
            for (let state in values(states)) {
                if (state.round != null || state.next - now <= ONESHOT_IDLE_WINDOW_MS) {
                    more = true;
                    break;
                }
            }
            if (!more)
                break;
            sleep(POLL_INTERVAL_MS);
        }
    }
    catch (e) {
        exec.log("warn", "Download check stopped: " + e.message);
    }
    lock.release(ONESHOT_LOCK, owner);
    return 0;
}

return { check, status, request, probe_command, measurement, choose, restore_states, run_due, POLL_INTERVAL_MS };
